## Cache dependency assets addressed by the digest in the reviewed lock.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import cli.Duration
import cli.Env
import cli.File
import cli.Http
import cli.IOErr
import cli.Path
import http.Request
import DependencyManifest
import Run

DependencyCache := [].{
	Verified : { path : Path, bytes : List(U8) }
	Transfer : { url : Str, timeout_ms : U64 }

	## Verify an existing cache entry or download the locked GitHub release asset.
	fetch! : Path, DependencyManifest.Release => Try(Verified, Str)
	fetch! = |cache, entry| {
		url = release_url(entry.repository, entry.release, entry.asset)
		fetch_from!(cache, entry.locked, { url, timeout_ms: 60000 })
	}

	## Bounded transfer and cache publication. Release callers use fetch! to
	## derive the endpoint and timeout from the production policy.
	fetch_from! : Path, DependencyManifest.Locked, Transfer => Try(Verified, Str)
	fetch_from! = |cache, locked, transfer| {
		if !DependencyManifest.valid_sha256(locked.sha256) {
			return Err("invalid dependency digest")
		}
		if locked.size == 0 or locked.size > DependencyManifest.max_archive_bytes {
			return Err("invalid dependency archive size")
		}
		cache.create_all!() ? path_error
		path = cache.join("${locked.sha256}.tar")
		match path.type!() {
			Ok(IsFile) => {}
			Err(PathErr(NotFound, _)) => {
				bytes = download!(transfer, locked.size)?
				verify_digest!(bytes, locked.sha256)?
				publish!(cache, path, bytes)?
			}
			_ => return Err(archive_mismatch)
		}
		# Verify the actual cache entry, including a concurrent winner.
		bytes = read_verified!(path, locked)?
		Ok({ path, bytes })
	}

	## Read a regular file of exactly the locked length and verify these bytes.
	read_verified! : Path, DependencyManifest.Locked => Try(List(U8), Str)
	read_verified! = |path, locked| read_sized_verified!(path, { size: locked.size, sha256: locked.sha256 })

	## Reuse locked-size verification for another archive format.
	read_sized_verified! : Path, { size : U64, sha256 : Str } => Try(List(U8), Str)
	read_sized_verified! = |path, locked| {
		if path.is_file!() != Ok(True) or path.size_in_bytes!() != Ok(locked.size) {
			return Err(archive_mismatch)
		}
		reader = File.open_reader!(path) ? |_| archive_mismatch
		bytes = reader.read_exactly!(locked.size) ? |_| archive_mismatch
		match reader.read_up_to!(1) {
			Err(EndOfInput) => {}
			_ => return Err(archive_mismatch)
		}
		verify_digest!(bytes, locked.sha256)?
		if path.is_file!() != Ok(True) {
			return Err(archive_mismatch)
		}
		Ok(bytes)
	}

	## Hash buffered archive and member bytes with the same reader.
	sha256! : List(U8) => Try(Str, Str)
	sha256! = |bytes| {
		program = { program: "sha256sum", args: [] }
		output = Run.capture_input!(program, bytes) ? Run.describe
		match output.split_on(" ").first() {
			Ok(hash) if hash.to_utf8().len() == 64 => Ok(hash)
			_ => Err("could not read SHA-256 digest from sha256sum")
		}
	}
}

archive_mismatch : Str
archive_mismatch = "dependency archive differs from locked digest or size"

release_url : Str, Str, Str -> Str
release_url = |repository, release, asset| "https://github.com/${repository}/releases/download/${release}/${asset}"

download! : DependencyCache.Transfer, U64 => Try(List(U8), Str)
download! = |{ url, timeout_ms }, size| {
	request = Request.from_method(GET)
		.with_uri(url)
		.add_header("Accept-Encoding", "identity")
		.with_timeout(TimeoutMilliseconds(timeout_ms))
	response = Http.send_streaming!(request, { max_redirects: 10, idle_timeout: After(Duration.millis(timeout_ms)) }) ? |error|
		match error {
			InvalidUrl(_) => "invalid dependency download URL"
			HttpErr(cause) => download_error(cause)
			Interrupted => "dependency download interrupted"
		}

	status = response.status()
	if status < 200 or status >= 300 {
		return Err("dependency download returned HTTP ${status.to_str()}")
	}
	match response.content_length() {
		Known(length) if length > size => return Err("dependency download exceeds locked size")
		Known(length) if length < size => return Err("truncated dependency download")
		_ => {}
	}
	body = response.read_to_end!(MaxBytes(size)) ? |error|
		match error {
			ReadLimitExceeded(_) => "dependency download exceeds locked size"
			HttpErr(cause) => download_error(cause)
			Interrupted => "dependency download interrupted"
		}
	if body.len() != size {
		return Err("truncated dependency download")
	}
	Ok(body)
}

download_error : Http.TransportErr -> Str
download_error = |error|
	match error {
		Timeout => "dependency download timed out"
		NetworkError => "dependency download failed: network error"
		BadBody => "truncated dependency download"
		Other(bytes) => "dependency download failed: ${Str.from_utf8_lossy(bytes)}"
		RedirectLimitExceeded(_) => "dependency download exceeded the redirect limit"
		InvalidRedirectUrl(_) | AmbiguousRedirectLocation => "dependency download returned an invalid redirect"
		InsecureRedirect => "dependency download redirected from HTTPS to HTTP"
	}

verify_digest! : List(U8), Str => Try({}, Str)
verify_digest! = |bytes, expected| {
	actual = DependencyCache.sha256!(bytes)?
	if (actual == expected) Ok({}) else Err(archive_mismatch)
}

publish! : Path, Path, List(U8) => Try({}, Str)
publish! = |cache, path, bytes| {
	staging = Env.create_temp_dir_in!(cache, ".dependency-download-") ? |TempDirErr(cause)| "could not create dependency download staging directory. ${cause.to_str()}"
	result = write_and_link!(staging.join("archive.tar"), path, bytes)
	match (result, staging.delete_all!()) {
		(Ok({}), Ok(_)) => Ok({})
		(Err(message), Ok(_)) => Err(message)
		(Ok({}), Err(error)) => Err(cleanup_error("Dependency cache publication completed.", error))
		(Err(message), Err(error)) => Err(cleanup_error(message, error))
	}
}

write_and_link! : Path, Path, List(U8) => Try({}, Str)
write_and_link! = |pending, path, bytes| {
	File.with_writer!(pending, RequireNew, { create_permissions: OwnerOnly }, |writer| writer.write_bytes!(bytes)) ? |error|
		match error {
			PathErr(cause, location) => path_error(PathErr(cause, location))
			FileErr(cause) => "${pending.display()}: ${cause.to_str()}"
		}
	match pending.hard_link!(path) {
		Ok({}) | Err(PathErr(AlreadyExists, _)) => Ok({})
		Err(error) => Err(path_error(error))
	}
}

path_error : [PathErr(IOErr, Path)] -> Str
path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

cleanup_error : Str, [PathErr(IOErr, Path)] -> Str
cleanup_error = |message, PathErr(cause, path)|
	"${message} Could not remove dependency download staging directory ${path.display()}: ${cause.to_str()}"

## A dependency fetch uses its reviewed GitHub release and asset names.
expect release_url("owner/project", "deps-1", "interfaces.tar")
	== "https://github.com/owner/project/releases/download/deps-1/interfaces.tar"

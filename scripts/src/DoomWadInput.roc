package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import cli.Cmd
import cli.Duration
import cli.OsStr
import cli.Path
import DependencyCache
import DoomWad

## Verify the exact pinned Freedoom release ZIP and its Phase 1 IWAD.
DoomWadInput := [].{
	version = "0.13.0"
	filename = "freedoom-0.13.0.zip"
	url = "https://github.com/freedoom/freedoom/releases/download/v0.13.0/freedoom-0.13.0.zip"
	zip_sha256 = "3f9b264f3e3ce503b4fb7f6bdcb1f419d93c7b546f4df3e874dd878db9688f59"
	wad_sha256 = "7323bcc168c5a45ff10749b339960e98314740a734c30d4b9f3337001f9e703d"
	member : Str
	member = "freedoom-0.13.0/freedoom1.wad"
	zip_length = 24_143_781.U64
	wad_length = 28_795_076.U64

	offline! : Path => Try(DoomWad.Archive, Str)
	offline! = |archive| {
		bytes = DependencyCache.read_sized_verified!(archive, { size: zip_length, sha256: zip_sha256 }) ? |_| "Freedoom release ZIP checksum mismatch"
		decode_member!(bytes)
	}

	fetch! : Path => Try(DoomWad.Archive, Str)
	fetch! = |cache| {
		verified = DependencyCache.fetch_named!(cache, { filename, sha256: zip_sha256, length: Exact(zip_length) }, { url, timeout_ms: 60_000 })?
		decode_member!(verified.bytes)
	}
}

decode_member! : List(U8) => Try(DoomWad.Archive, Str)
decode_member! = |verified_zip| {
	# bsdtar supplies ZIP decompression only. The verified input bytes go
	# over stdin, and no archive entry is extracted to the filesystem.
	output = Cmd.new("bsdtar").args(["-xOf", "-", OsStr.from_str(DoomWadInput.member)]).stdin(Bytes(verified_zip))
		.timeout(Duration.seconds(60)).output_limit(MaxBytes(DoomWadInput.wad_length)).run!() ? |error| "could not decode Freedoom ZIP member: ${Str.inspect(error)}"
	if output.status != Exited(0) {
		return Err("could not decode Freedoom ZIP member: ${Str.from_utf8_lossy(output.stderr_bytes).trim()}")
	}
	bytes = output.stdout_bytes
	if bytes.len() != DoomWadInput.wad_length {
		return Err("Freedoom Phase 1 WAD checksum mismatch")
	}
	hash = DependencyCache.sha256!(bytes)?
	if hash != DoomWadInput.wad_sha256 {
		return Err("Freedoom Phase 1 WAD checksum mismatch")
	}
	DoomWad.read(bytes)
}

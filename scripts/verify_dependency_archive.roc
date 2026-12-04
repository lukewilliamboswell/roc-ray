#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.Env
import cli.IOErr
import cli.OsStr
import cli.Path
import src/DependencyArchive
import src/DependencyCache
import src/DependencyManifest
import src/DependencyTree
import src/Run

ArchiveSource : [LocalArchive(Path), ReleaseCache(Path)]

Verification : [
	Released({ lock : Path, identity : Str, source : ArchiveSource }),
	MacosInterfaceCandidate({ archive : Path, digest : Str, size : Str }),
]

## Verify a local dependency archive against its reviewed lock. With --output,
## publish the exact verified contents at a new directory. The materialize
## task can fetch the reviewed archive on a cache miss.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments {
		[separator, .. as rest] if separator == OsStr.from_str("--") => rest
		_ => arguments
	}
	match args {
		[mode, digest, size, archive, .. as options] if mode == "--macos-interface-candidate" => {
			output = match options {
				[] => Err(NoOutput)
				[flag, path] if flag == "--output" => Ok(Path.from_os_str(path))
				_ => return usage!()
			}
			run!(MacosInterfaceCandidate({ archive: Path.from_os_str(archive), digest: digest.display(), size: size.display() }), output)
		}
		[mode, ..] if mode == "--macos-interface-candidate" => usage!()
		[lock, artifact, archive] =>
			run!(Released({ lock: Path.from_os_str(lock), identity: artifact.display(), source: LocalArchive(Path.from_os_str(archive)) }), Err(NoOutput))
		[lock, artifact, archive, flag, output] if flag == "--output" =>
			run!(Released({ lock: Path.from_os_str(lock), identity: artifact.display(), source: LocalArchive(Path.from_os_str(archive)) }), Ok(Path.from_os_str(output)))
		[mode, lock, artifact, cache, output] if mode == "--materialize" =>
			run!(Released({ lock: Path.from_os_str(lock), identity: artifact.display(), source: ReleaseCache(Path.from_os_str(cache)) }), Ok(Path.from_os_str(output)))
		_ => usage!()
	}
}

usage! : () => Try({}, [Exit(I32)])
usage! = || Run.fail!({
	message: "usage: scripts/verify_dependency_archive.roc LOCK ARTIFACT ARCHIVE [--output DIRECTORY]\n       scripts/verify_dependency_archive.roc --materialize LOCK ARTIFACT CACHE DIRECTORY\n       scripts/verify_dependency_archive.roc --macos-interface-candidate SHA256 SIZE ARCHIVE [--output DIRECTORY]",
	code: 2,
})

run! : Verification, Try(Path, [NoOutput]) => Try({}, [Exit(I32)])
run! = |verification, output| {
	match verify_and_extract!(verification, output) {
		Ok(message) => {
			match Run.say!(message) {
				Ok({}) => Ok({})
				Err(cause) => Run.fail!({ message: Run.describe(cause), code: 1 })
			}
		}
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

verify_and_extract! : Verification, Try(Path, [NoOutput]) => Try(Str, Str)
verify_and_extract! = |verification, output| {
	destination = match output {
		Ok(path) => {
			absolute = path.absolute!() ? describe_path_error
			require_new_destination!(absolute)?
			Ok(absolute)
		}
		Err(NoOutput) => Err(NoOutput)
	}
	verified = match verification {
		Released({ lock, identity, source }) => verify!(lock, identity, source)?
		MacosInterfaceCandidate({ archive, digest, size }) => {
			locked = candidate_identity(digest, size)?
			if archive.type!() != Ok(IsFile) {
				return Err("expected a regular macOS interface candidate archive")
			}
			bytes = DependencyCache.read_verified!(archive, locked)?
			DependencyArchive.verify_contents!(bytes, locked)?
		}
	}
	match destination {
		Ok(path) => {
			extract!(verified, path)?
			Ok("Extracted dependency archive.")
		}
		Err(NoOutput) => Ok("Verified dependency archive.")
	}
}

# CI supplies this identity from the producer job's outputs. This candidate
# has no release URL, immutable lock, or published provenance yet.
candidate_identity : Str, Str -> Try(DependencyManifest.Locked, Str)
candidate_identity = |digest, size_text| {
	if !DependencyManifest.valid_sha256(digest) {
		return Err("invalid macOS interface candidate digest")
	}
	invalid_size = "invalid macOS interface candidate size"
	size = U64.from_str(size_text) ? |_| invalid_size
	if size == 0 or size > DependencyManifest.max_archive_bytes {
		return Err(invalid_size)
	}
	Ok({ name: "macos-interfaces", target: "macos-sysroot", sha256: digest, size })
}

verify! : Path, Str, ArchiveSource => Try(DependencyArchive.Checked, Str)
verify! = |lock, identity, source| {
	lock_text = lock.read_utf8!() ? |PathErr(cause, _)| Str.concat("could not read dependency lock. ", cause.to_str())
	entry = DependencyManifest.read_release(lock_text, identity)?

	# Use the exact verified bytes for the manifest and eventual output.
	bytes = match source {
		LocalArchive(path) => DependencyCache.read_verified!(path, entry.locked)?
		ReleaseCache(cache) => {
			verified = DependencyCache.fetch!(cache, entry)?
			verified.bytes
		}
	}

	DependencyArchive.verify_contents!(bytes, entry.locked)
}

extract! : DependencyArchive.Checked, Path => Try({}, Str)
extract! = |verified, destination| {
	parent = destination.parent() ? |_| "dependency extraction destination needs a parent directory"
	parent.create_all!() ? describe_path_error
	staging = Env.create_temp_dir_in!(parent, ".dependency-") ? |TempDirErr(cause)| Str.concat("could not create dependency staging directory. ", cause.to_str())
	pending = staging.join("contents")
	result = write_and_publish!(verified, pending, destination)
	match (result, staging.delete_all!()) {
		(Ok({}), Ok(_)) => Ok({})
		(Err(message), Ok(_)) => Err(message)
		(Ok({}), Err(error)) => Err(cleanup_error("Dependency archive was extracted.", error))
		(Err(message), Err(error)) => Err(cleanup_error(message, error))
	}
}

write_and_publish! : DependencyArchive.Checked, Path, Path => Try({}, Str)
write_and_publish! = |verified, pending, destination| {
	DependencyTree.write!(pending, DependencyArchive.files(verified))?

	# POSIX rename can replace an empty directory created by an unrelated
	# writer in the interval between this check and the rename.
	require_new_destination!(destination)?
	match pending.rename!(destination) {
		Ok({}) => Ok({})
		Err(error) => {
			# Every completed tree contains dependency.json. A concurrent
			# publisher's nonempty tree cannot be replaced by this rename.
			require_new_destination!(destination)?
			Err(describe_path_error(error))
		}
	}
}

require_new_destination! : Path => Try({}, Str)
require_new_destination! = |path| {
	match path.type!() {
		Err(PathErr(NotFound, _)) => Ok({})
		Ok(_) => Err("dependency extraction destination already exists")
		Err(error) => Err(describe_path_error(error))
	}
}

describe_path_error : [PathErr(IOErr, Path)] -> Str
describe_path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

cleanup_error : Str, [PathErr(IOErr, Path)] -> Str
cleanup_error = |message, PathErr(cause, path)|
	"${message} Could not remove dependency staging directory ${path.display()}: ${cause.to_str()}"

## A producer identity fixes the archive name and target before file admission.
expect {
	digest = Str.repeat("a", 64)
	candidate_identity(digest, "10240") == Ok({ name: "macos-interfaces", target: "macos-sysroot", sha256: digest, size: 10240 })
}

## Invalid producer digests and unbounded, empty or malformed sizes are refused.
expect {
	digest = Str.repeat("a", 64)
	{
		bad_digest: candidate_identity("abc", "10240"),
		large: candidate_identity(digest, "67108865"),
		empty: candidate_identity(digest, "0"),
		malformed: candidate_identity(digest, "bytes"),
	} == {
		bad_digest: Err("invalid macOS interface candidate digest"),
		large: Err("invalid macOS interface candidate size"),
		empty: Err("invalid macOS interface candidate size"),
		malformed: Err("invalid macOS interface candidate size"),
	}
}

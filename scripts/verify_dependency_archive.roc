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
		[lock, artifact, archive] =>
			run!({ lock, artifact, source: LocalArchive(Path.from_os_str(archive)) }, Err(NoOutput))
		[lock, artifact, archive, flag, output] if flag == OsStr.from_str("--output") =>
			run!({ lock, artifact, source: LocalArchive(Path.from_os_str(archive)) }, Ok(Path.from_os_str(output)))
		[mode, lock, artifact, cache, output] if mode == OsStr.from_str("--materialize") =>
			run!({ lock, artifact, source: ReleaseCache(Path.from_os_str(cache)) }, Ok(Path.from_os_str(output)))
		_ => Run.fail!({
			message: "usage: scripts/verify_dependency_archive.roc LOCK ARTIFACT ARCHIVE [--output DIRECTORY]\n       scripts/verify_dependency_archive.roc --materialize LOCK ARTIFACT CACHE DIRECTORY",
			code: 2,
		})
	}
}

run! : { lock : OsStr, artifact : OsStr, source : ArchiveSource }, Try(Path, [NoOutput]) => Try({}, [Exit(I32)])
run! = |{ lock, artifact, source }, output| {
	result = verify_and_extract!(Path.from_os_str(lock), artifact.display(), source, output)
	match result {
		Ok(message) => {
			match Run.say!(message) {
				Ok({}) => Ok({})
				Err(cause) => Run.fail!({ message: Run.describe(cause), code: 1 })
			}
		}
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

verify_and_extract! : Path, Str, ArchiveSource, Try(Path, [NoOutput]) => Try(Str, Str)
verify_and_extract! = |lock, identity, source, output| {
	destination = match output {
		Ok(path) => {
			absolute = path.absolute!() ? describe_path_error
			require_new_destination!(absolute)?
			Ok(absolute)
		}
		Err(NoOutput) => Err(NoOutput)
	}
	verified = verify!(lock, identity, source)?
	match destination {
		Ok(path) => {
			extract!(verified, path)?
			Ok("Extracted dependency archive.")
		}
		Err(NoOutput) => Ok("Verified dependency archive.")
	}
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

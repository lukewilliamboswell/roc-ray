#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.File
import cli.OsStr
import cli.Path
import src/DependencyManifest
import src/DependencyTar
import src/Run

## Verify the bytes of a local dependency archive against its reviewed lock.
## Check its manifest and every member without downloading or extracting files.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments {
		[separator, .. as rest] if separator == OsStr.from_str("--") => rest
		_ => arguments
	}
	match args {
		[lock, artifact, archive] => {
			match verify!(Path.from_os_str(lock), artifact.display(), Path.from_os_str(archive)) {
				Ok({}) => {
					match Run.say!("Verified dependency archive.") {
						Ok({}) => Ok({})
						Err(cause) => Run.fail!({ message: Run.describe(cause), code: 1 })
					}
				}
				Err(message) => Run.fail!({ message, code: 1 })
			}
		}
		_ => Run.fail!({ message: "usage: scripts/verify_dependency_archive.roc LOCK ARTIFACT ARCHIVE", code: 2 })
	}
}

verify! : Path, Str, Path => Try({}, Str)
verify! = |lock, identity, archive| {
	lock_text = lock.read_utf8!() ? |PathErr(cause, _)| Str.concat("could not read dependency lock. ", cause.to_str())
	entry = DependencyManifest.read_lock(lock_text, identity)?

	# Hash the buffered bytes and use the same bytes for the inventory and
	# member digests. A later reopen could read a different cache file.
	bytes = archive_bytes!(archive, entry.size)?
	actual = sha256!(bytes)?
	if actual != entry.sha256 {
		return Err("dependency archive differs from locked digest or size")
	}

	members = DependencyTar.inventory(bytes) ? describe_archive_error
	manifest = match members.get("dependency.json") {
		Ok(member) if member.size <= 1048576 => member
		_ => return Err("missing or oversized dependency manifest")
	}
	manifest_text = Str.from_utf8(bytes.drop_first(manifest.offset).take_first(manifest.size)) ? |_| "invalid dependency manifest"
	files = DependencyManifest.read_manifest(manifest_text, entry, members)?
	for (name, file) in files.to_list() {
		member = members.get(name) ? |_| "dependency file inventory differs from archive"
		digest = sha256!(bytes.drop_first(member.offset).take_first(member.size))?
		if digest != file.sha256 {
			return Err("dependency file digest mismatch")
		}
	}
	Ok({})
}

archive_bytes! : Path, U64 => Try(List(U8), Str)
archive_bytes! = |archive, size| {
	invalid = "dependency archive differs from locked digest or size"
	if archive.is_file!() != Ok(True) or archive.size_in_bytes!() != Ok(size) {
		return Err(invalid)
	}
	reader = File.open_reader!(archive) ? |_| invalid
	bytes = reader.read_exactly!(size) ? |_| invalid
	match reader.read_up_to!(1) {
		Err(EndOfInput) => Ok(bytes)
		_ => Err(invalid)
	}
}

sha256! : List(U8) => Try(Str, Str)
sha256! = |bytes| {
	program = { program: "sha256sum", args: [] }
	output = Run.capture_input!(program, bytes) ? Run.describe
	match output.split_on(" ").first() {
		Ok(hash) if hash.to_utf8().len() == 64 => Ok(hash)
		_ => Err("could not read SHA-256 digest from sha256sum")
	}
}

describe_archive_error : DependencyTar.ArchiveError -> Str
describe_archive_error = |error|
	match error {
		UnsafeMember => "unsafe or duplicate dependency archive member"
		InvalidHeader => "invalid dependency archive header"
		ExtractionLimits => "dependency archive exceeds extraction limits"
	}

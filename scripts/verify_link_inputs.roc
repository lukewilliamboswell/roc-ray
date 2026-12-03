#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.IOErr
import cli.OsStr
import cli.Path
import src/LinkInputArchive
import src/LinkInputManifest
import src/LinkInputSource
import src/Run

## Verify a checkout's producer inputs and its locally cached linker release.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments {
		[separator, .. as rest] if separator == OsStr.from_str("--") => rest
		_ => arguments
	}
	match args {
		[option, root] if option == OsStr.from_str("--fingerprint") => {
			match LinkInputSource.fingerprint!(Path.from_os_str(root)) {
				Ok(digest) => Run.say!(digest).map_err(|_| Exit(1))
				Err(message) => Run.fail!({ message, code: 1 })
			}
		}
		[root, lock, cache, .. as requested] => {
			paths = { root: Path.from_os_str(root), lock: Path.from_os_str(lock), cache: Path.from_os_str(cache) }
			match verify!(paths, requested.map(OsStr.display)) {
				Ok({}) => Ok({})
				Err(message) => Run.fail!({ message, code: 1 })
			}
		}
		_ => Run.fail!({ message: "usage: scripts/verify_link_inputs.roc ROOT LOCK CACHE [PROFILE ...]\n       scripts/verify_link_inputs.roc --fingerprint ROOT", code: 2 })
	}
}

verify! : { root : Path, lock : Path, cache : Path }, List(Str) => Try({}, Str)
verify! = |{ root, lock, cache }, requested| {
	all_profiles = LinkInputSource.profiles
	available = all_profiles.map(LinkInputSource.profile_name)
	json = lock.read_utf8!() ? describe_lock_error
	reviewed = LinkInputManifest.read_lock(json, available)?
	fingerprint = LinkInputSource.fingerprint!(root)?
	LinkInputArchive.check_fingerprint(reviewed, fingerprint)?
	manifest = cache.join("${reviewed.manifest_sha256}-${LinkInputManifest.release_manifest_name}")
	LinkInputArchive.verify_release!(manifest, reviewed)?

	var $selected = []
	for name in requested {
		profile = LinkInputSource.parse_profile(name)?
		$selected = $selected.append(profile)
	}
	profiles = if ($selected.is_empty()) all_profiles else $selected
	Run.say!("Verified linker-input producer fingerprint ${fingerprint}.") ? Run.describe
	for profile in profiles {
		name = LinkInputSource.profile_name(profile)
		asset = reviewed.assets.get(name) ? |_| "linker-input lock must select every profile exactly once"
		archive = cache.join("${asset.sha256}-${asset.asset}")
		checked = LinkInputArchive.verify_profile!(root, archive, profile, reviewed)?
		count = LinkInputArchive.member_count(checked)
		Run.say!("Verified ${name} (${count.to_str()} locked linker inputs).") ? Run.describe
	}
	Ok({})
}

describe_lock_error : [PathErr(IOErr, Path)] -> Str
describe_lock_error = |PathErr(cause, path)| {
	name = path.filename().map_ok(Path.display) ?? path.display()
	match cause {
		NotFound => "${name} is missing; linker inputs come from a published release. See dependencies/link-inputs/README.md"
		_ => "${path.display()}: ${cause.to_str()}"
	}
}

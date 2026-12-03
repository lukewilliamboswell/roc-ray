## Stage complete, checked profiles before merging them into an installation.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import cli.Env
import cli.File
import cli.IOErr
import cli.Path
import cli.System
import ArchivePath
import DependencyCache
import LinkInputArchive
import LinkInputFetch
import LinkInputManifest
import LinkInputSource

LinkInputInstall := [].{
	Source : [Locked({ lock : Path, cache : Path }), Candidate(Path)]
	Options : { root : Path, destination : Path, profiles : List(LinkInputSource.Profile), targets_only : Bool }

	## Install after checking every selected archive. Keep unrelated files,
	## including any host archives, in an existing destination.
	install! : Options, Source => Try({}, Str)
	install! = |options, source| {
		check_profiles(options.profiles)?
		profiles = LinkInputSource.profiles.map(LinkInputSource.profile_name)
		lock = match source {
			Locked({ lock: path, .. }) => read_lock!(options.root, path)?
			Candidate(directory) => read_candidate!(options.root, directory, profiles)?
		}
		staging = Env.create_temp_dir_with_prefix!(".roc-ray-link-inputs-") ? describe_temp_error
		result = install_staged!(options, source, lock, staging)
		cleanup!(staging, result)
	}

	## Use a configured cache or the standard per-user linker-input cache.
	cache! : () => Try(Path, Str)
	cache! = || {
		match Env.var!("ROC_RAY_LINK_INPUT_CACHE") {
			Ok(configured) if !configured.display().is_empty() => return Ok(Path.from_os_str(configured))
			Err(EnvErr(cause)) => return Err(cause.to_str())
			_ => {}
		}
		home_key = match System.target!().os() {
			Windows(_) => "USERPROFILE"
			_ => "HOME"
		}
		home = Env.var!(home_key) ? |_| "could not locate the linker-input cache. Set ROC_RAY_LINK_INPUT_CACHE"
		Ok(ArchivePath.join(Path.from_os_str(home), ".cache/roc-ray/link-inputs"))
	}

	## Match the reviewed lock to the checkout before obtaining locked assets.
	read_lock! : Path, Path => Try(LinkInputManifest.Lock, Str)
	read_lock! = |root, path| {
		profiles = LinkInputSource.profiles.map(LinkInputSource.profile_name)
		json = path.read_utf8!() ? describe_path_error
		lock = LinkInputManifest.read_lock(json, profiles)?
		fingerprint = LinkInputSource.fingerprint!(root)?
		LinkInputArchive.check_fingerprint(lock, fingerprint)?
		Ok(lock)
	}

	default_profiles : List(LinkInputSource.Profile)
	default_profiles = LinkInputSource.profiles.keep_if(|profile| profile != Wayland)
}

StagedFile : { name : Str, source : Path }

DirectoryAction : [Inspect, Create]

check_profiles : List(LinkInputSource.Profile) -> Try({}, Str)
check_profiles = |profiles| {
	targets_seen = profiles.fold(Set.empty(), |seen, profile| seen.insert(LinkInputSource.target(profile)))
	if targets_seen.len() == profiles.len() {
		Ok({})
	} else {
		Err("profiles sharing a Roc target cannot be installed together")
	}
}

read_candidate! : Path, Path, List(Str) => Try(LinkInputManifest.Lock, Str)
read_candidate! = |root, directory, profiles| {
	path = directory.join(LinkInputManifest.release_manifest_name)
	invalid = "candidate release manifest is missing, unsafe or oversized"
	if path.is_file!() != Ok(True) {
		return Err(invalid)
	}
	size = path.size_in_bytes!() ? |_| invalid
	if size == 0 or size > LinkInputManifest.max_manifest_bytes {
		return Err(invalid)
	}
	reader = File.open_reader!(path) ? |_| invalid
	bytes = reader.read_exactly!(size) ? |_| invalid
	match reader.read_up_to!(1) {
		Err(EndOfInput) => {}
		_ => return Err(invalid)
	}
	if path.is_file!() != Ok(True) {
		return Err(invalid)
	}
	digest = DependencyCache.sha256!(bytes)?
	text = Str.from_utf8(bytes) ? |_| "invalid linker-input candidate manifest"
	lock = LinkInputManifest.read_candidate(text, digest, profiles)?
	fingerprint = LinkInputSource.fingerprint!(root)?
	if lock.source.input_fingerprint != fingerprint {
		return Err("candidate was produced from different linker-input sources")
	}

	# Check that the candidate is complete without copying unused profiles.
	for (_, asset) in lock.assets.to_list() {
		file = directory.join(asset.asset)
		if file.is_file!() != Ok(True) {
			return Err("candidate archive is missing or unsafe: ${file.display()}")
		}
	}
	Ok(lock)
}

install_staged! : LinkInputInstall.Options, LinkInputInstall.Source, LinkInputManifest.Lock, Path => Try({}, Str)
install_staged! = |options, source, lock, stage| {
	destination = options.destination.absolute!() ? describe_path_error
	var $files = []
	for profile in options.profiles {
		name = LinkInputSource.profile_name(profile)
		asset = lock.assets.get(name) ? |_| "linker-input lock must select every profile exactly once"
		archive = match source {
			Locked({ cache, .. }) => LinkInputFetch.archive!(cache, lock, asset)?
			Candidate(directory) => directory.join(asset.asset)
		}
		checked = LinkInputArchive.verify_profile!(options.root, archive, profile, lock)?
		folder = stage.join(name)
		files = write_stage!(folder, checked, options.targets_only)?
		$files = $files.concat(files)
	}

	# Inspect the whole merge before changing the first destination file.
	for file in $files {
		inspect_path!(destination, file.name.split_on("/"), Inspect)?
	}
	if !$files.is_empty() {
		destination.create_all!() ? describe_path_error
	}
	for file in $files {
		inspect_path!(destination, file.name.split_on("/"), Create)?
		publish!(file.source, ArchivePath.join(destination, file.name))?
	}
	Ok({})
}

write_stage! : Path, LinkInputArchive.Checked, Bool => Try(List(StagedFile), Str)
write_stage! = |folder, checked, targets_only| {
	var $staged = []
	for (name, bytes) in LinkInputArchive.files(checked) {
		if !targets_only or name.starts_with("targets/") {
			path = ArchivePath.join(folder, name)
			parent = path.parent() ? |_| "linker-input stage file needs a parent directory"
			parent.create_all!() ? describe_path_error
			File.with_writer!(path, RequireNew, {}, |writer| writer.write_bytes!(bytes)) ? |error|
				match error {
					PathErr(cause, origin) => describe_path_error(PathErr(cause, origin))
					FileErr(cause) => "${path.display()}: ${cause.to_str()}"
				}
			$staged = $staged.append({ name, source: path })
		}
	}
	Ok($staged)
}

inspect_path! : Path, List(Str), DirectoryAction => Try({}, Str)
inspect_path! = |directory, components, action| {
	match directory.type!() {
		Ok(IsDir) => {}
		Err(PathErr(NotFound, _)) if action == Inspect => return Ok({})
		Err(PathErr(NotFound, _)) => {
			match directory.create_dir!() {
				Ok({}) => {}
				Err(PathErr(AlreadyExists, _)) => {
					if directory.is_dir!() != Ok(True) {
						return Err(unsafe_path(directory))
					}
				}
				Err(error) => return Err(describe_path_error(error))
			}
		}
		Ok(_) => return Err(unsafe_path(directory))
		Err(error) => return Err(describe_path_error(error))
	}
	match components {
		[name] => {
			path = directory.join(name)
			match path.type!() {
				Ok(IsFile) | Err(PathErr(NotFound, _)) => Ok({})
				Ok(_) => Err(unsafe_path(path))
				Err(error) => Err(describe_path_error(error))
			}
		}
		[child, .. as rest] => inspect_path!(directory.join(child), rest, action)
		[] => Err("linker-input destination member has no file name")
	}
}

publish! : Path, Path => Try({}, Str)
publish! = |source, target| {
	parent = target.parent() ? |_| "linker-input destination file needs a parent directory"
	private = Env.create_temp_dir_in!(parent, ".link-input-") ? describe_temp_error
	pending = private.join("contents")
	result = copy_and_replace!(source, pending, target)
	cleanup!(private, result)
}

copy_and_replace! : Path, Path, Path => Try({}, Str)
copy_and_replace! = |source, pending, target| {
	source.copy!(pending) ? |CopyErr({ error, .. })| "could not stage ${target.display()}: ${error.to_str()}"
	pending.rename!(target) ? |PathErr(cause, _)| "${target.display()}: ${cause.to_str()}"
	Ok({})
}

cleanup! : Path, Try({}, Str) => Try({}, Str)
cleanup! = |stage, result| {
	match stage.delete_all!() {
		Ok(_) => result
		Err(error) => {
			failure = "could not remove linker-input staging directory. ${describe_path_error(error)}"
			match result {
				Ok({}) => Err(failure)
				Err(message) => Err("${message}. ${failure}")
			}
		}
	}
}

unsafe_path : Path -> Str
unsafe_path = |path| "unsafe linker-input destination entry: ${path.display()}"

describe_path_error : [PathErr(IOErr, Path)] -> Str
describe_path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

describe_temp_error : [TempDirErr(IOErr)] -> Str
describe_temp_error = |TempDirErr(cause)| "could not create linker-input staging directory. ${cause.to_str()}"

## X11 and Wayland cannot be merged into one Roc target during installation.
expect check_profiles([X11, Wayland]) == Err("profiles sharing a Roc target cannot be installed together")

## The default selection keeps the native profiles distinct.
expect check_profiles(LinkInputInstall.default_profiles) == Ok({})

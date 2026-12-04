#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.OsStr
import cli.Path
import src/LinkInputAttestation
import src/LinkInputInstall
import src/LinkInputSource
import src/Run

## Install the reviewed profiles or explicitly admit an unpublished candidate.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments {
		[separator, .. as rest] if separator == OsStr.from_str("--") => rest
		_ => arguments
	}
	match args {
		[mode] if mode == OsStr.from_str("install-checkout") => {
			match LinkInputInstall.cache!() {
				Ok(cache) => run!(".", "platform", ["--targets-only"], Locked({ lock: Path.utf8("link-inputs.lock.json"), cache }))
				Err(message) => Run.fail!({ message, code: 1 })
			}
		}
		[mode, root, lock, cache, destination, .. as extras] if mode == OsStr.from_str("install") => {
			source = Locked({ lock: Path.from_os_str(lock), cache: Path.from_os_str(cache) })
			run!(root, destination, extras, source)
		}
		[mode, root, candidate, destination, .. as extras] if mode == OsStr.from_str("install-candidate") =>
			run!(root, destination, extras, Candidate(Path.from_os_str(candidate)))
		[mode, root, lock, cache] if mode == OsStr.from_str("verify-attestations") => {
			paths = { root: Path.from_os_str(root), lock: Path.from_os_str(lock), cache: Path.from_os_str(cache) }
			match LinkInputAttestation.verify!(paths) {
				Ok({}) => Ok({})
				Err(message) => Run.fail!({ message, code: 1 })
			}
		}
		_ => Run.fail!({
			message: "usage: scripts/install_link_inputs.roc install-checkout\n       scripts/install_link_inputs.roc install ROOT LOCK CACHE DESTINATION [--targets-only] [--profile PROFILE ...]\n       scripts/install_link_inputs.roc install-candidate ROOT CANDIDATE DESTINATION [--targets-only] [--profile PROFILE ...]\n       scripts/install_link_inputs.roc verify-attestations ROOT LOCK CACHE",
			code: 2,
		})
	}
}

run! : OsStr, OsStr, List(OsStr), LinkInputInstall.Source => Try({}, [Exit(I32)])
run! = |root, destination, arguments, source| {
	options = parse_options(arguments.map(OsStr.display)) ? |message| argument_error!(message)
	settings = { root: Path.from_os_str(root), destination: Path.from_os_str(destination), profiles: options.profiles, targets_only: options.targets_only }
	match LinkInputInstall.install!(settings, source) {
		Ok({}) => Run.say!("Installed verified linker inputs.").map_err(|_| Exit(1))
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

argument_error! : Str => [Exit(I32)]
argument_error! = |message| {
	_ = Run.fail!({ message, code: 2 })
	Exit(2)
}

parse_options : List(Str) -> Try({ profiles : List(LinkInputSource.Profile), targets_only : Bool }, Str)
parse_options = |arguments| {
	var $remaining = arguments
	var $profiles = []
	var $targets_only = False
	while !$remaining.is_empty() {
		match $remaining {
			["--targets-only", .. as rest] => {
				$targets_only = True
				$remaining = rest
			}
			["--profile", name, .. as rest] => {
				profile = LinkInputSource.parse_profile(name)?
				$profiles = $profiles.append(profile)
				$remaining = rest
			}
			["--profile"] => return Err("--profile requires a linker-input profile")
			[flag, ..] => return Err("unknown linker-input install option: ${flag}")
			[] => {}
		}
	}
	profiles = if ($profiles.is_empty()) LinkInputInstall.default_profiles else $profiles
	Ok({ profiles, targets_only: $targets_only })
}

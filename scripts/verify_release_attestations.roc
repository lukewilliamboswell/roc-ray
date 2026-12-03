#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import src/DependencyManifest
import src/Run

## Verify every locked archive against its GitHub build provenance.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: scripts/verify_release_attestations.roc LOCK --cache CACHE"
	match parse(args) {
		Ok(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Ok(Verify(lock, cache)) => {
			match verify!(Path.from_os_str(lock), Path.from_os_str(cache)) {
				Ok({}) => Ok({})
				Err(message) => Run.fail!({ message, code: 1 })
			}
		}
		Err(InvalidArguments) => Run.fail!({ message: usage, code: 2 })
	}
}

parse : List(OsStr) -> Try([Help, Verify(OsStr, OsStr)], [InvalidArguments])
parse = |args| {
	flag = OsStr.from_str("--cache")
	match args {
		[help] if help == OsStr.from_str("--help") or help == OsStr.from_str("-h") => Ok(Help)
		[lock, cache_flag, cache] if cache_flag == flag => Ok(Verify(lock, cache))
		[cache_flag, cache, lock] if cache_flag == flag => Ok(Verify(lock, cache))
		_ => Err(InvalidArguments)
	}
}

## A lock without a cache is a usage error, before any file is opened.
expect parse([OsStr.from_str("dependencies.lock.json")]) == Err(InvalidArguments)

verify! : Path, Path => Try({}, Str)
verify! = |lock, cache| {
	text = lock.read_utf8!() ? |PathErr(cause, _)| "could not read dependency lock ${lock.display()}. ${cause.to_str()}"
	entries = DependencyManifest.read_entries(text)?
	program = Env.program_name!() ? |_| "could not locate the dependency fetch helper"
	directory = Path.from_os_str(program).parent() ? |_| "could not locate the dependency fetch helper"
	helper = directory.join("dependency_artifacts.py")
	for entry in entries {
		# Fetch checks the digest and size before publishing the archive. Send the
		# same lock bytes so fetch and provenance use the same reviewed record.
		fetch_args = [helper.to_os_str()]
			.concat(["--lock", "-", "--artifact", entry.identity, "--fetch-only", "--cache"].map(OsStr.from_str))
			.append(cache.to_os_str())
		fetch = Cmd.new("python3").args(fetch_args).stdin(Bytes(text.to_utf8()))
		fetched = fetch.stdout(Inherit).stderr(Inherit).run!()
		require_success("dependency fetch for ${entry.identity}", fetched)?

		archive = cache.join("${entry.locked.sha256}.tar")
		provenance = [
			"--repo",
			entry.repository,
			"--signer-workflow",
			entry.signer_workflow,
			"--source-digest",
			entry.source_sha,
			"--source-ref",
			entry.source_ref,
		]
		args = [OsStr.from_str("attestation"), OsStr.from_str("verify"), archive.to_os_str()].concat(provenance.map(OsStr.from_str))
		attest = Cmd.new("gh").args(args).stdout(Inherit).stderr(Inherit).run!()
		require_success("gh attestation verify for ${entry.identity}", attest)?
	}
	Ok({})
}

require_success : Str, Try(Cmd.Output, [CmdErr(Cmd.Err), Interrupted]) -> Try({}, Str)
require_success = |name, result|
	match result {
		Err(CmdErr(cause)) => Err("could not run ${name}. ${cause.to_str()}")
		Err(Interrupted) => Err("${name} was interrupted")
		Ok(output) =>
			match output.status {
				Exited(0) => Ok({})
				Exited(code) => Err("${name} exited with code ${code.to_str()}")
				Signaled(signal) => Err("${name} was terminated by signal ${signal.to_str()}")
			}
	}

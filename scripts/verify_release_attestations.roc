#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.Cmd
import cli.OsStr
import cli.Path
import src/DependencyCache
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
	for entry in entries {
		verified = DependencyCache.fetch!(cache, entry)?
		archive = verified.path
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

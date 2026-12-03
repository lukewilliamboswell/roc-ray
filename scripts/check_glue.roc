#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.OsStr
import cli.Stderr
import cli.Stdout
import src/Glue

## Regenerate the host's Zig ABI with the compiler under test and compare it
## with the committed `src/roc_platform_abi.zig`. Run from the repository root.
##
## The compiler under test is `roc` on `PATH`, the latest nightly. Its glue
## specification comes from the source archive its nightly release attaches,
## checked against the release's SHA-256 digest; `--roc-repo DIR` reads it
## from a Roc checkout instead, for a compiler built from source.
##
##   scripts/check_glue.roc                    fail when the ABI differs
##   scripts/check_glue.roc -- --update           rewrite the committed ABI
##   scripts/check_glue.roc -- --roc-repo ../roc  take the glue spec from a checkout
##
## A difference with no change to `platform/` means the compiler changed the
## ABI: review it, regenerate, and release.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	options = match parse(args.map(OsStr.display), { update: Bool.False, roc_repo: "" }) {
		Ok(parsed) => parsed
		Err(BadArguments) => {
			_ = Stderr.line!("usage: scripts/check_glue.roc [--update] [--roc-repo DIR]")
			return Err(Exit(2))
		}
	}
	work = match capture!("mktemp", ["-d", "-t", "rocray_glue_XXXXXX"]) {
		Ok(output) => output.trim()
		Err(error) => return report_error!(error)
	}
	result = run!(options, work)
	_ = exit_code!("rm", ["-rf", work])
	match result {
		Ok({}) => Ok({})
		Err(error) => report_error!(error)
	}
}

ScriptError : [ScriptFailed, OutputNotUtf8(Str)]

report_error! : ScriptError => Try({}, [Exit(I32)])
report_error! = |error| {
	match error {
		ScriptFailed => {}
		OutputNotUtf8(program) => {
			_ = Stderr.line!("error: ${program} wrote invalid UTF-8 to stdout")
		}
	}
	Err(Exit(1))
}

Options : { update : Bool, roc_repo : Str }

parse : List(Str), Options -> Try(Options, [BadArguments])
parse = |args, options|
	match args {
		[] => Ok(options)
		["--", .. as rest] => parse(rest, options)
		["--update", .. as rest] => parse(rest, { ..options, update: Bool.True })
		["--roc-repo", repo, .. as rest] => parse(rest, { ..options, roc_repo: repo })
		_ => Err(BadArguments)
	}

## A missing source checkout after --roc-repo is invalid.
expect parse(["--roc-repo"], { update: Bool.False, roc_repo: "" }) == Err(BadArguments)

committed = "src/roc_platform_abi.zig"

run! : Options, Str => Try({}, ScriptError)
run! = |options, work| {
	roc = "roc"
	version = capture!(roc, ["version"])?.trim()
	say!("Compiler under test: ${version} (${roc})")?

	# Roc's glue command misreports a spec under a path component containing
	# `-` as missing, so the spec is unpacked without the archive's own
	# directory name.
	if options.roc_repo.is_empty() {
		tag = match Glue.nightly_tag(version) {
			Ok(found) => found
			Err(NotANightly) => return fail!("this compiler is not a nightly release; name its source with --roc-repo DIR")
		}
		fetch_source!(tag, work)?
	} else {
		# A nightly names its commit; a compiler built from source is taken
		# to be built from the checkout's HEAD.
		revision = match Glue.nightly_tag(version) {
			Ok(tag) => tag.split_on("-").last() ?? "HEAD"
			Err(NotANightly) => "HEAD"
		}
		commit = capture!("git", ["-C", options.roc_repo, "rev-parse", "--verify", "${revision}^{commit}"])?.trim()
		say!("Glue source: ${options.roc_repo} @ ${commit}")?
		succeed!("git", ["-C", options.roc_repo, "archive", "--format=tar", "--output=${work}/glue.tar", commit, "src/glue"])?
		succeed!("tar", ["-xf", "${work}/glue.tar", "-C", work])?
	}

	generated = "${work}/generated/roc_platform_abi.zig"
	succeed!("mkdir", ["${work}/generated"])?
	succeed!(roc, ["glue", "${work}/src/glue/src/ZigGlue.roc", "${work}/generated", "platform/main.roc"])?
	succeed!("zig", ["fmt", generated])?

	if options.update {
		succeed!("cp", [generated, committed])?
		say!("Updated ${committed}")
	} else {
		match exit_code!("git", ["diff", "--no-index", "--stat", "--exit-code", committed, generated]) {
			Ok(0) => say!("PASS ${committed} matches what ${version} generates")
			Ok(_) => {
				_ = exit_code!("git", ["--no-pager", "diff", "--no-index", committed, generated])
				fail!("${committed} differs from what ${version} generates. If this change did not touch platform/, the compiler changed the ABI: review the diff, run scripts/check_glue.roc -- --update, and release.")
			}
			Err(_) => fail!("could not run git diff")
		}
	}
}

## Download a nightly's source archive, check it against the digest in the
## release metadata, and unpack `src/glue` into `work`.
fetch_source! : Str, Str => Try({}, ScriptError)
fetch_source! = |tag, work| {
	asset = Glue.source_asset(tag)
	archive = "${work}/${asset}"
	say!("Glue source: roc-lang/nightlies ${tag} ${asset}")?
	digest = capture!("gh", ["api", "repos/roc-lang/nightlies/releases/tags/${tag}", "--jq", ".assets[] | select(.name == \"${asset}\") | .digest"])?
	expected = match Glue.sha256_of_digest(digest) {
		Ok(hex) => hex
		Err(NotSha256) => return fail!("release ${tag} records no SHA-256 digest for ${asset}")
	}
	succeed!("gh", ["release", "download", tag, "--repo", "roc-lang/nightlies", "--pattern", asset, "--dir", work])?
	actual = Glue.sha256_of_sum(capture!("sha256sum", [archive])?)
	if actual != expected {
		return fail!("${asset} has SHA-256 ${actual}, but the release records ${expected}")
	}
	succeed!("tar", ["-xzf", archive, "-C", work, "--strip-components=1", "${asset.drop_suffix(".tar.gz")}/src/glue"])
}

say! : Str => Try({}, [ScriptFailed])
say! = |message|
	match Stdout.line!(message) {
		Ok({}) => Ok({})
		Err(_) => Err(ScriptFailed)
	}

fail! : Str => Try(_, [ScriptFailed])
fail! = |message| {
	_ = Stderr.line!("error: ${message}")
	Err(ScriptFailed)
}

## Run a program with inherited output; a non-zero exit is an error.
succeed! : Str, List(Str) => Try({}, [ScriptFailed])
succeed! = |program, args|
	match exit_code!(program, args) {
		Ok(0) => Ok({})
		Ok(code) => fail!("${program} ${Str.join_with(args, " ")} exited with code ${code.to_str()}")
		Err(_) => fail!("could not run ${program}")
	}

## The standard output of a program that must exit 0.
capture! : Str, List(Str) => Try(Str, ScriptError)
capture! = |program, args|
	match Cmd.run!(OsStr.from_str(program), args.map(OsStr.from_str)) {
		Ok(output) =>
			match output.status {
				Exited(0) => decode_stdout(program, output.stdout_bytes)
				_ => fail!("${program} ${Str.join_with(args, " ")} failed: ${Str.from_utf8_lossy(output.stderr_bytes)}")
			}
		Err(_) => fail!("could not run ${program}")
	}

decode_stdout : Str, List(U8) -> Try(Str, [OutputNotUtf8(Str)])
decode_stdout = |program, bytes| Str.from_utf8(bytes).map_err(|_| OutputNotUtf8(program))

## A valid checksum line reaches the parser unchanged.
expect decode_stdout("sha256sum", "a340  roc-source.tar.gz\n".to_utf8()) == Ok("a340  roc-source.tar.gz\n")

## Invalid release metadata bytes retain the failing program in the error.
expect decode_stdout("gh", [0xFF]) == Err(OutputNotUtf8("gh"))

## Invalid checksum bytes also fail before the checksum parser sees them.
expect decode_stdout("sha256sum", [0xC3]) == Err(OutputNotUtf8("sha256sum"))

# Keep child output on the terminal and preserve its exit status for git diff.
exit_code! : Str, List(Str) => Try(I32, [ScriptFailed])
exit_code! = |program, args| {
	match Cmd.new(OsStr.from_str(program)).args(args.map(OsStr.from_str)).stdout(Inherit).stderr(Inherit).run!() {
		Ok(output) => match output.status {
			Exited(code) => Ok(code)
			Signaled(signal) => fail!("${program} terminated by signal ${signal.to_str()}")
		}
		Err(_) => fail!("could not run ${program}")
	}
}

#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.OsStr
import src/Glue
import src/Run

## Regenerate the host's Zig ABI with the compiler under test and compare it
## with the committed `src/roc_platform_abi.zig`. Run from the repository root.
##
## The compiler under test is `roc` on `PATH`. Its glue specification comes
## from the nightly's digest-checked source archive or from a named checkout.
##
##   scripts/check_glue.roc                         check the committed ABI
##   scripts/check_glue.roc -- --update             rewrite the committed ABI
##   scripts/check_glue.roc -- --roc-repo ../roc     use a checkout
##   scripts/check_glue.roc -- --update --dry-run   preview without writing
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	invocation = match Glue.parse(args.map(OsStr.display)) {
		Ok(parsed) => parsed
		Err(BadArguments) =>
			return Run.fail!({ message: "usage: scripts/check_glue.roc [--update] [--roc-repo DIR] [--dry-run]", code: 2 })
	}
	match run!(invocation) {
		Ok({}) => Ok({})
		Err(error) => Run.fail!({ message: "error: ${describe(error)}", code: 1 })
	}
}

ScriptError : [
	ProcessError(Run.Error),
	NightlySourceRequired(Str),
	InvalidNightlyVersion(Str),
	MissingTempDirectory,
	MissingReleaseDigest({ tag : Str, asset : Str }),
	InvalidArchiveChecksum(Str),
	DigestMismatch({ asset : Str, actual : Str, expected : Str }),
	MissingCheckoutCommit({ repo : Str, revision : Str }),
	AbiDiffers(Str),
]

describe : ScriptError -> Str
describe = |error|
	match error {
		ProcessError(cause) => Run.describe(cause)
		NightlySourceRequired(version) => "${version} does not name a nightly release. Use --roc-repo DIR to select its source."
		InvalidNightlyVersion(version) => "could not read the source commit from ${version}"
		MissingTempDirectory => "mktemp reported no directory for the generated glue"
		MissingReleaseDigest({ tag, asset }) => "release ${tag} records no SHA-256 digest for ${asset}"
		InvalidArchiveChecksum(asset) => "sha256sum did not report a SHA-256 digest for ${asset}"
		DigestMismatch({ asset, actual, expected }) => "${asset} has SHA-256 ${actual}, but the release records ${expected}"
		MissingCheckoutCommit({ repo, revision }) => "git did not report a commit for ${revision} in ${repo}"
		AbiDiffers(version) =>
			"${Glue.committed} differs from what ${version} generates. Review the diff and update it with scripts/check_glue.roc -- --update."
	}

run! : Glue.Invocation => Try({}, ScriptError)
run! = |{ options, mode }| {
	version = (Run.capture!({ program: "roc", args: ["version"] }) ? ProcessError).trim()
	planned = Glue.plan(options, version)?
	match mode {
		DryRun => {
			for step in planned {
				Run.say!(Glue.describe_step(step)) ? ProcessError
			}
			Ok({})
		}
		Execute => with_work_directory!(planned)
	}
}

with_work_directory! : List(Glue.Step) => Try({}, ScriptError)
with_work_directory! = |steps| {
	# The glue command expects the specification outside the archive's own
	# hyphenated directory name.
	work = (Run.capture!({ program: "mktemp", args: ["-d", "-t", "rocray_glue_XXXXXX"] }) ? ProcessError).trim()
	if (work.is_empty()) return Err(MissingTempDirectory)
	result = perform!(steps, work)
	removed = Run.succeed!({ program: "rm", args: ["-rf", "--", work] })
	match result {
		Err(error) => Err(error)
		Ok({}) => match removed {
			Ok({}) => Ok({})
			Err(cause) => Err(ProcessError(cause))
		}
	}
}

## The only runner for either check or update.
perform! : List(Glue.Step), Str => Try({}, ScriptError)
perform! = |steps, work| {
	generated = Glue.generated_path(work)
	for step in steps {
		match step {
			Announce(message) => Run.say!(message) ? ProcessError
			FetchNightly({ tag, asset }) => fetch_source!({ tag, asset, work })?
			ArchiveCheckout({ repo, revision }) => archive_checkout!({ repo, revision, work })?
			Generate => {
				output = "${work}/generated"
				Run.succeed!({ program: "mkdir", args: [output] }) ? ProcessError
				Run.succeed!({ program: "roc", args: ["glue", "${work}/src/glue/src/ZigGlue.roc", output, "platform/main.roc"] }) ? ProcessError
			}
			Format => Run.succeed!({ program: "zig", args: ["fmt", generated] }) ? ProcessError
			Compare(version) => compare_abi!({ generated, version })?
			Replace => {
				Run.succeed!({ program: "cp", args: [generated, Glue.committed] }) ? ProcessError
				Run.say!("Updated ${Glue.committed}") ? ProcessError
			}
		}
	}
	Ok({})
}

compare_abi! : { generated : Str, version : Str } => Try({}, ScriptError)
compare_abi! = |{ generated, version }| {
	command = { program: "git", args: ["diff", "--no-index", "--stat", "--exit-code", Glue.committed, generated] }
	code = Run.exit_code!(command) ? ProcessError
	match code {
		0 => match Run.say!("PASS ${Glue.committed} matches what ${version} generates") {
			Ok({}) => Ok({})
			Err(cause) => Err(ProcessError(cause))
		}
		1 => {
			diff = { program: "git", args: ["--no-pager", "diff", "--no-index", Glue.committed, generated] }
			diff_code = Run.exit_code!(diff) ? ProcessError
			match diff_code {
				0 | 1 => Err(AbiDiffers(version))
				_ => Err(ProcessError(CommandFailed({ command: diff, code: diff_code, stderr: [] })))
			}
		}
		_ => Err(ProcessError(CommandFailed({ command, code, stderr: [] })))
	}
}

archive_checkout! : { repo : Str, revision : Glue.Revision, work : Str } => Try({}, ScriptError)
archive_checkout! = |{ repo, revision, work }| {
	refname = Glue.revision_ref(revision)
	commit = (Run.capture!({ program: "git", args: ["-C", repo, "rev-parse", "--verify", "${refname}^{commit}"] }) ? ProcessError).trim()
	if (commit.is_empty()) return Err(MissingCheckoutCommit({ repo, revision: refname }))
	Run.say!("Glue source: ${repo} @ ${commit}") ? ProcessError
	archive = "${work}/glue.tar"
	Run.succeed!({ program: "git", args: ["-C", repo, "archive", "--format=tar", "--output=${archive}", commit, "src/glue"] }) ? ProcessError
	match Run.succeed!({ program: "tar", args: ["-xf", archive, "-C", work] }) {
		Ok({}) => Ok({})
		Err(cause) => Err(ProcessError(cause))
	}
}

## Extract only the glue specification after verifying the source archive.
fetch_source! : { tag : Str, asset : Str, work : Str } => Try({}, ScriptError)
fetch_source! = |{ tag, asset, work }| {
	archive = "${work}/${asset}"
	Run.say!("Glue source: roc-lang/nightlies ${tag} ${asset}") ? ProcessError
	digest = Run.capture!({
		program: "gh",
		args: ["api", "repos/roc-lang/nightlies/releases/tags/${tag}", "--jq", ".assets[] | select(.name == \"${asset}\") | .digest"],
	}) ? ProcessError
	expected = Glue.sha256_of_digest(digest) ? |_| MissingReleaseDigest({ tag, asset })
	Run.succeed!({ program: "gh", args: ["release", "download", tag, "--repo", "roc-lang/nightlies", "--pattern", asset, "--dir", work] }) ? ProcessError
	checksum = Run.capture!({ program: "sha256sum", args: [archive] }) ? ProcessError
	actual = Glue.sha256_of_sum(checksum) ? |_| InvalidArchiveChecksum(asset)
	if (actual != expected) return Err(DigestMismatch({ asset, actual, expected }))
	match Run.succeed!({ program: "tar", args: ["-xzf", archive, "-C", work, "--strip-components=1", "${asset.drop_suffix(".tar.gz")}/src/glue"] }) {
		Ok({}) => Ok({})
		Err(cause) => Err(ProcessError(cause))
	}
}

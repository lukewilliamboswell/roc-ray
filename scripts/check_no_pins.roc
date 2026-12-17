#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.IOErr
import cli.OsStr
import cli.Path
import src/Pins
import src/Run

## Fail when anything outside `scripts/` names a Roc compiler. Run from the
## repository root.
##
## The platform, its examples and its tests carry no `roc` header field and are
## tested with the latest nightly; the repository has no `.roc-version` and no
## `.github/roc-nightly.json`. Every script under `scripts/` runs on
## `roc-stable`, the compiler `Blueprint.roc` fetches: its first line is the
## `roc-stable` shebang, and a `roc` field, where a script has one, names that
## same compiler.
##
## It reads the files Git tracks or would add, and runs no compiler.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	if !args.is_empty() {
		return Run.fail!({ message: "usage: scripts/check_no_pins.roc", code: 2 })
	}
	match run!({}) {
		Ok({}) => Ok({})
		Err(error) => Run.fail!({ message: "error: ${describe(error)}", code: 1 })
	}
}

CheckError : [
	ProcessError(Run.Error),
	NoStableCompiler,
	CompilerPins(List(Pins.Problem)),
	FileLookupFailed(Str, IOErr),
	NotARegularFile(Str),
	ReadFailed(Str, IOErr),
]

describe : CheckError -> Str
describe = |error|
	match error {
		ProcessError(cause) => Run.describe(cause)
		NoStableCompiler => "roc-stable version did not report a version; run this check in a Blueprint environment that fetches roc-stable"
		CompilerPins(problems) => "compiler pins\n  ${Str.join_with(problems.map(Pins.describe), "\n  ")}"
		FileLookupFailed(path, cause) => "could not inspect ${path}. ${cause.to_str()}"
		NotARegularFile(path) => "expected a regular file at ${path}"
		ReadFailed(path, cause) => "could not read ${path}. ${cause.to_str()}"
	}

run! : {} => Try({}, CheckError)
run! = |{}| {
	# The scripts run on roc-stable; the one on PATH is what Blueprint.lock supplies.
	reported = Run.capture!({ program: "roc-stable", args: ["version"] }) ? ProcessError
	stable = match reported.trim() {
		"" => return Err(NoStableCompiler)
		text => text.drop_prefix("Roc compiler version ")
	}
	listing = Run.capture!({ program: "git", args: ["ls-files", "-z", "--cached", "--others", "--exclude-standard"] }) ? ProcessError
	paths = listing.split_on("\u(0)").keep_if(|path| !path.is_empty())

	var $problems = []
	var $checked = 0.U64
	for path in paths {
		retired_pin = Pins.is_retired_pin_file(path)
		if retired_pin or path.ends_with(".roc") {
			match look_up_file!(path)? {
				DeletedInWorkingTree => {}
				Present => {
					source = if retired_pin {
						RetiredFile
					} else {
						$checked = $checked + 1
						Contents(read!(path)?)
					}
					$problems = $problems.concat(Pins.problems({ path, source, stable }))
				}
			}
		}
	}

	if (!$problems.is_empty()) return Err(CompilerPins($problems))
	message = "PASS ${$checked.to_str()} Roc files. Only scripts/ names a compiler, and the scripts run on roc-stable ${stable}."
	match Run.say!(message) {
		Ok({}) => Ok({})
		Err(cause) => Err(ProcessError(cause))
	}
}

# A path Git lists can be deleted in the working tree and not yet staged.
look_up_file! : Str => Try([Present, DeletedInWorkingTree], [FileLookupFailed(Str, IOErr), NotARegularFile(Str)])
look_up_file! = |path| file_lookup(path, Path.type!(Path.unix(path)))

file_lookup : Str, Try([IsFile, IsDir, IsSymLink, IsOther], [PathErr(IOErr, Path)]) -> Try([Present, DeletedInWorkingTree], [FileLookupFailed(Str, IOErr), NotARegularFile(Str)])
file_lookup = |path, result|
	match result {
		Ok(IsFile) => Ok(Present)
		Ok(_) => Err(NotARegularFile(path))
		Err(PathErr(NotFound, _)) => Ok(DeletedInWorkingTree)
		Err(PathErr(cause, _)) => Err(FileLookupFailed(path, cause))
	}

## A regular Git-listed source must be checked.
expect file_lookup("source.roc", Ok(IsFile)) == Ok(Present)

## A missing worktree file can still appear in the Git index.
expect file_lookup("source.roc", Err(PathErr(NotFound, Path.unix("source.roc")))) == Ok(DeletedInWorkingTree)

## An inaccessible source fails with the underlying lookup error.
expect file_lookup("source.roc", Err(PathErr(PermissionDenied, Path.unix("source.roc")))) == Err(FileLookupFailed("source.roc", PermissionDenied))

## A Git-listed source replaced by a symlink is not treated as deleted.
expect file_lookup("source.roc", Ok(IsSymLink)) == Err(NotARegularFile("source.roc"))

read! : Str => Try(Str, [ReadFailed(Str, IOErr)])
read! = |path|
	match Path.read_utf8!(Path.unix(path)) {
		Ok(text) => Ok(text)
		Err(PathErr(cause, _)) => Err(ReadFailed(path, cause))
	}

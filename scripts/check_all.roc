#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.IOErr
import cli.OsStr
import cli.Path
import src/Run

## Everything `blueprint run check` checks, in order. Run from the repository
## root, inside the Blueprint environment.
##
##   1. no compiler pin outside `scripts/` (`scripts/check_no_pins.roc`);
##   2. the scripts: the tests of their pure modules under `scripts/src/`,
##      `roc-stable check` of each script, and `roc-stable fmt --check`;
##   3. the repository lints, `zig build lint`.
##
## `roc-stable` runs the scripts. Bare `roc`, the latest nightly, is what the
## platform and its examples are tested with, by `blueprint run test`.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	if !args.is_empty() {
		return Run.fail!({ message: "usage: scripts/check_all.roc", code: 2 })
	}
	match run!({}) {
		Ok({}) => Ok({})
		Err(error) => Run.fail!({ message: "error: ${describe(error)}", code: 1 })
	}
}

CheckError : [ProcessError(Run.Error), DirectoryLookupFailed({ path : Str, cause : IOErr })]

describe : CheckError -> Str
describe = |error|
	match error {
		ProcessError(cause) => Run.describe(cause)
		DirectoryLookupFailed({ path, cause }) => "could not list ${path}. ${cause.to_str()}"
	}

run! : {} => Try({}, CheckError)
run! = |{}| {
	Run.say!("\n== Compilers") ? ProcessError
	echo!({ program: "roc-stable", args: ["version"] })?

	Run.say!("\n== Compiler pins") ? ProcessError
	echo!({ program: "scripts/check_no_pins.roc", args: [] })?

	Run.say!("\n== Scripts") ? ProcessError
	for source in roc_files!("scripts/src")? {
		echo!({ program: "roc-stable", args: ["test", source] })?
	}
	for script in roc_files!("scripts")? {
		echo!({ program: "roc-stable", args: ["check", script] })?
	}
	echo!({ program: "roc-stable", args: ["fmt", "--check", "scripts"] })?

	Run.say!("\n== Lints") ? ProcessError
	echo!({ program: "zig", args: ["build", "lint"] })
}

## This entry point displays each command before running it.
echo! : Run.Command => Try({}, CheckError)
echo! = |command| {
	Run.say!("+ ${Run.show(command)}") ? ProcessError
	match Run.succeed!(command) {
		Ok({}) => Ok({})
		Err(cause) => Err(ProcessError(cause))
	}
}

# The `.roc` files directly inside `directory`, in a stable order.
roc_files! : Str => Try(List(Str), CheckError)
roc_files! = |directory|
	match Path.list!(Path.unix(directory)) {
		Ok(entries) => Ok(entries.map(Path.display).keep_if(|path| path.ends_with(".roc")).sort_with(by_name))
		Err(PathErr(cause, _)) => Err(DirectoryLookupFailed({ path: directory, cause }))
	}

# Byte order, so listings are the same on every file system.
by_name : Str, Str -> [Before, Same, After]
by_name = |a, b| by_bytes(a.to_utf8(), b.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |a, b|
	match (a, b) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as rest_a], [y, .. as rest_b]) => if (x < y) Before else if (x > y) After else by_bytes(rest_a, rest_b)
	}

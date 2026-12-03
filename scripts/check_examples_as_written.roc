#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.IOErr
import cli.OsStr
import cli.Path
import cli.System
import src/RocOptions
import src/Run

## Check each top-level example against its checked-in platform reference.
## Run from the repository root using the current compiler as `roc`.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	if !args.is_empty() {
		return Run.fail!({ message: "usage: scripts/check_examples_as_written.roc", code: 2 })
	}
	match check!({}) {
		Ok({}) => Ok({})
		Err(ProcessError(cause)) => Run.fail!({ message: Run.describe(cause), code: 1 })
		Err(PathError({ path, cause })) => Run.fail!({ message: "${path.display()}: ${cause.to_str()}", code: 1 })
	}
}

CheckError : [ProcessError(Run.Error), PathError({ path : Path, cause : IOErr })]

check! : {} => Try({}, CheckError)
check! = |{}| {
	host : RocOptions.Host
	host = match System.target!().os() {
		Windows(_) => Windows
		_ => Other
	}
	for source in examples!({})? {
		flags = match RocOptions.plan({ command: Check, source, host }) {
			UseDefaults => []
			CheckVersion(rule) => {
				version = Run.capture!({ program: "roc", args: ["version"] }) ? ProcessError
				RocOptions.args(CheckVersion(rule), version)
			}
		}
		args = ["check"].concat(flags).append(source)
		Run.succeed!({ program: "roc", args }) ? ProcessError
	}
	Ok({})
}

examples! : {} => Try(List(Str), CheckError)
examples! = |{}| {
	directories = Path.list!("examples") ? path_error
	var $sources = []
	for directory in directories {
		if directory.is_dir!() ? path_error {
			source = directory.join("main.roc")
			if source.exists!() ? path_error {
				$sources = $sources.append(source.display())
			}
		}
	}
	Ok($sources.sort_with(by_name))
}

path_error : [PathErr(IOErr, Path)] -> CheckError
path_error = |PathErr(cause, path)| PathError({ path, cause })

by_name : Str, Str -> [Before, Same, After]
by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([a, .. as rest_a], [b, .. as rest_b]) => if (a < b) Before else if (a > b) After else by_bytes(rest_a, rest_b)
	}

## The example check order follows path contents rather than directory order.
expect ["examples/top_down/main.roc", "examples/camera/main.roc"].sort_with(by_name)
	== ["examples/camera/main.roc", "examples/top_down/main.roc"]

#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.OsStr
import cli.Path
import src/PlatformSource
import src/Run

## Prepare the source tree used after local bundle construction fails.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	selected = match args {
		[separator, .. as rest] if separator.display() == "--" => rest
		_ => args
	}
	match selected {
		[root, destination] =>
			match stage!({ root: Path.from_os_str(root), destination: Path.from_os_str(destination) }) {
				Ok({}) => Ok({})
				Err(error) => Run.fail!({ message: describe(error), code: 2 })
			}
		_ => Run.fail!({ message: "usage: scripts/stage_platform_source.roc ROOT DESTINATION", code: 2 })
	}
}

StageError : [InvalidInterfacesEnvironment, SourceError(PlatformSource.Error)]

describe : StageError -> Str
describe = |error|
	match error {
		InvalidInterfacesEnvironment => "ROC_RAY_MACOS_INTERFACES_DIR is not valid text"
		SourceError(cause) => PlatformSource.describe(cause)
	}

stage! : { root : Path, destination : Path } => Try({}, StageError)
stage! = |{ root, destination }| {
	interfaces : PlatformSource.Interfaces
	interfaces = match Env.var_str!("ROC_RAY_MACOS_INTERFACES_DIR") {
		Ok("") | Err(VarNotFound(_)) => FromTargets
		Ok(value) => Override(Path.utf8(value))
		Err(_) => return Err(InvalidInterfacesEnvironment)
	}
	match PlatformSource.stage!({ root, destination, interfaces }) {
		Ok({}) => Ok({})
		Err(cause) => Err(SourceError(cause))
	}
}

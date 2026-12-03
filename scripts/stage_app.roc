#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.OsStr
import cli.Path
import src/AppStage
import src/Run

## Stage an application from its entrypoint and print the published entry path.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	arguments = match args {
		[separator, .. as rest] if separator == "--" => rest
		_ => args
	}
	match arguments {
		[entry, destination, mode, reference] if mode == "source" or mode == "bundle" => {
			profile = if (mode == "source") Source(Path.from_os_str(reference)) else Bundle(reference.display())
			match AppStage.stage!({ entry: Path.from_os_str(entry), destination: Path.from_os_str(destination), profile }) {
				Ok(path) => Run.say!(path.display()).map_err(|_| Exit(1))
				Err(error) => Run.fail!({ message: AppStage.describe(error), code: 1 })
			}
		}
		_ => Run.fail!({ message: "usage: stage_app.roc ENTRY DESTINATION source PLATFORM_MAIN | ENTRY DESTINATION bundle URL", code: 2 })
	}
}

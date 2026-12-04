## Locate checkout scripts when Roc runs them through a cached executable.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.Env
import cli.Path

ScriptLocation := [].{

	## Blueprint runs tasks from the checkout. When the executable identifies
	## the original script, also support direct calls from other directories.
	directory! : Str => Try(Path, [ScriptLocationUnavailable])
	directory! = |name|
		match source_directory!(name) {
			Ok(directory) => Ok(directory)
			Err(_) => Env.cwd!().map_ok(|cwd| cwd.join("scripts")).map_err(|_| ScriptLocationUnavailable)
		}

	source_directory! : Str => Try(Path, [ScriptLocationUnavailable])
	source_directory! = |name| {
		program = Env.program_name!() ? |_| ScriptLocationUnavailable
		file = Path.from_os_str(program).canonicalize!() ? |_| ScriptLocationUnavailable
		filename = file.filename() ? |_| ScriptLocationUnavailable
		directory = file.parent() ? |_| ScriptLocationUnavailable
		dirname = directory.filename() ? |_| ScriptLocationUnavailable
		if filename.display() == name and dirname.display() == "scripts" {
			Ok(directory)
		} else {
			Err(ScriptLocationUnavailable)
		}
	}
}

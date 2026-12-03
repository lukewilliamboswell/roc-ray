#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.IOErr
import cli.OsStr
import cli.Path
import cli.System
import src/BundleArtifact
import src/PlatformSource
import src/RocOptions
import src/Run

## Stage and build every example while the artifact supervisor owns the server.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	arguments = match args {
		[separator, .. as rest] if separator == "--" => rest
		_ => args
	}
	match arguments {
		[mode, root, scratch, compiler, url, optimize, name, .. as rest] if mode == "staged" => {
			names = [name].concat(rest).map(OsStr.display)
			if names.any(|item| !is_example_name(item)) {
				return Run.fail!({ message: "invalid example directory name", code: 2 })
			}
			run!({
				root: Path.from_os_str(root),
				scratch: Path.from_os_str(scratch),
				compiler,
				url: url.display(),
				optimize: optimize.display(),
				names,
			})
		}
		_ => Run.fail!({ message: "usage: test_bundle_artifact.roc staged ROOT SCRATCH COMPILER URL OPT EXAMPLE ...", code: 2 })
	}
}

Settings : { root : Path, scratch : Path, compiler : OsStr, url : Str, optimize : Str, names : List(Str) }

run! : Settings => Try({}, [Exit(I32)])
run! = |settings| match check_all!(settings) {
	Ok([]) => match Run.say!("Bundle test passed") {
		Ok({}) => Ok({})
		Err(error) => Run.fail!({ message: Run.describe(error), code: 1 })
	}
	Ok(failures) => {
		report = ["Bundle test failed:"].concat(failures.map(|name| "  - ${name}"))
		_ = Run.say!(Str.join_with(report, "\n"))
		Err(Exit(1))
	}
	Err(message) => Run.fail!({ message, code: 1 })
}

check_all! : Settings => Try(List(Str), Str)
check_all! = |{ root, scratch, compiler, url, optimize, names }| {
	examples = root.join("examples")
	staged = scratch.join("examples")
	os = System.target!().os()
	windows = match os {
		Windows(_) => Bool.True
		_ => Bool.False
	}
	host = if (windows) Windows else Other
	copy_tree!(examples, staged, host)?
	var $unchanged = Bool.False
	for name in names {
		source = staged.join(name).join("main.roc")
		text = source.read_utf8!() ? describe_path
		match BundleArtifact.rewrite({ source: text, url }) {
			Rewritten(rewritten) => {
				content = if (windows) rewritten.replace_each("\n", "\r\n") else rewritten
				source.write_utf8!(content) ? describe_path
			}
			MissingReference => {
				original = examples.join(name).join("main.roc").display()
				Run.say!("Skipping rewrite for ${original}: no platform reference") ? Run.describe
				$unchanged = Bool.True
			}
		}
	}
	if $unchanged {
		link_platform!(root.join("platform"), scratch.join("platform"), host)?
	}
	executable = if (windows) "main.exe" else "main"
	var $failures = []
	for name in names {
		original = examples.join(name).join("main.roc")
		dir = staged.join(name)
		Run.say!("Building: ${original.display()}") ? Run.describe
		plan = RocOptions.plan({ command: Build, source: original.display(), host })
		version = match plan {
			UseDefaults => ""
			CheckVersion(_) => version!(compiler)?
		}
		args = BundleArtifact.build_args({ optimize, plan, version })
		built_file = dir.join(executable)
		if built_file.is_file!() ? describe_path {
			built_file.delete!() ? describe_path
		}
		ran = Cmd.new(compiler).args(args.map(OsStr.from_str)).cwd(dir).inherit_stdio().run!()
		output = ran ? |error| describe_command_error({ program: compiler.display(), args }, error)
		wrote_executable = built_file.is_file!() ? describe_path
		if output.status != Exited(0) {
			$failures = $failures.append(name)
		} else if !wrote_executable {
			$failures = $failures.append("${name}: build did not write ${built_file.display()}")
		}
		if wrote_executable {
			built_file.delete!() ? describe_path
		}
	}
	Ok($failures)
}

copy_tree! : Path, Path, RocOptions.Host => Try({}, Str)
copy_tree! = |source, destination, host| match host {
	Windows => PlatformSource.copy_tree!(source, destination).map_err(PlatformSource.describe)
	_ => source.copy_dir!(destination).map_err(describe_copy)
}

link_platform! : Path, Path, RocOptions.Host => Try({}, Str)
link_platform! = |source, destination, host| {
	if source.is_dir!() ? describe_path {
		match host {
			Windows => copy_tree!(source, destination, host)
			_ => match source.symlink!(destination, Directory) {
				Ok({}) => Ok({})
				Err(_) => copy_tree!(source, destination, host)
			}
		}
	} else {
		Ok({})
	}
}

version! : OsStr => Try(Str, Str)
version! = |compiler| {
	command = { program: compiler.display(), args: ["version"] }
	output = Cmd.new(compiler).args(["version"]).stdin(Inherit).stderr(Inherit)
		.timeout(Duration.seconds(30)).output_limit(NoLimit).run!() ? |error| describe_command_error(command, error)
	match output.status {
		Exited(0) => Str.from_utf8(output.stdout_bytes).map_err(|_| Run.describe(OutputNotUtf8(command.program)))
		Exited(code) => Err(Run.describe(CommandFailed({ command, code, stderr: [] })))
		Signaled(signal) => Err(Run.describe(CommandSignaled({ command, signal, stderr: [] })))
	}
}

describe_command_error : Run.Command, [CmdErr(Cmd.Err), Interrupted] -> Str
describe_command_error = |command, error| match error {
	CmdErr(cause) => Run.describe(CouldNotRun(command, cause))
	Interrupted => Run.describe(CommandInterrupted(command))
}

describe_path : [PathErr(IOErr, Path)] -> Str
describe_path = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

describe_copy : [CopyErr({ operation : Str, source : Path, destination : Path, error : IOErr })] -> Str
describe_copy = |CopyErr({ operation, source, destination, error })|
	"${operation} ${source.display()} to ${destination.display()}: ${error.to_str()}"

is_example_name : Str -> Bool
is_example_name = |name|
	!name.is_empty() and name != "." and name != ".." and !name.contains("/") and !name.contains("\\")

## Names from the supervisor can address only one staged example directory.
expect ["hello_world", "", "..", "../escape", "a/b", "a\\b"].map(is_example_name)
	== [Bool.True, Bool.False, Bool.False, Bool.False, Bool.False, Bool.False]

#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.Env
import cli.IOErr
import cli.OsStr
import cli.Path
import src/RocOptions
import src/Run

usage = "usage: run-example.py [-h] [--skip-platform-build] [--platform-mode {auto,bundle,source}] example ..."

help = "Run a RocRay example against platform/main.roc.\n\nExample directory or entrypoint, e.g. examples/cave_climb.\nUse --skip-platform-build to reuse existing host libraries.\nChoose --platform-mode source (default), bundle or auto.\nArguments following the example are passed to the Roc application."

Options : { skip_build : Bool, mode : Str }

Invocation : [Help, Example({ options : Options, entry : OsStr, args : List(OsStr) })]

Error : [Usage(Str), Operational(Str), Interrupted]

main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	match run!(args) {
		Ok(0) => Ok({})
		Ok(code) => Err(Exit(code))
		Err(Usage(message)) => Run.fail!({ message: "${usage}\nrun-example.py: error: ${message}", code: 2 })
		Err(Operational(message)) => Run.fail!({ message: "error: ${message}", code: 1 })
		Err(Interrupted) => Err(Exit(130))
	}
}

run! : List(OsStr) => Try(I32, Error)
run! = |args| {
	match strip_separator(args) {
		[marker, plan_file, .. as user_args] if marker == "--prepare" =>
			prepare!(Path.from_os_str(plan_file), user_args)
		[marker, compiler, source_file, staged_file, .. as app_args] if marker == "--staged" => {
			source = Path.from_os_str(source_file)
			staged = Path.from_os_str(staged_file)
			# Build is the only option policy used by the examples runner.
			plan = RocOptions.plan({ command: Build, source: source.display(), host: Other })
			flags = match plan {
				UseDefaults => []
				CheckVersion(_) => RocOptions.args(plan, compiler_version!(compiler)?).map(OsStr.from_str)
			}
			base = [staged.to_os_str()].concat(flags).append("--max-transitive-mb=512")
			command_args = if (app_args.is_empty()) base else base.append("--").concat(app_args)
			cwd = source.parent() ? |_| Operational("example has no parent directory")
			execute!(Cmd.new(compiler).args(command_args).cwd(cwd), compiler.display())
		}
		_ => Err(Operational("invoke scripts/run-example.py to run an example"))
	}
}

prepare! : Path, List(OsStr) => Try(I32, Error)
prepare! = |plan_file, args| {
	invocation = parse_options(args, { skip_build: Bool.False, mode: "source" }, [])?
	match invocation {
		Help => {
			Run.say!("${usage}\n\n${help}") ? |cause| Operational(Run.describe(cause))
			Ok(0)
		}
		Example({ options, entry, args: app_args }) => {
			program = Env.program_name!() ? |_| Operational("could not locate scripts/run-example.roc")
			script = Path.from_os_str(program).canonicalize!() ? path_error
			scripts = script.parent() ? |_| Operational("could not locate scripts directory")
			root = scripts.parent() ? |_| Operational("could not locate repository root")
			source = select_example!(root, Path.from_os_str(entry))?
			if !options.skip_build {
				macos_interfaces = env_or!("ROC_RAY_MACOS_INTERFACES_DIR", "")?
				build_args = if (macos_interfaces == "") ["build"] else ["build", prefixed("-Dmacos-interfaces-path=", macos_interfaces)]
				code = execute!(Cmd.new("zig").args(build_args).cwd(root), "zig build")?
				if code != 0 {
					return Ok(code)
				}
			}
			# The ASCII header carries the mode, number of consumed arguments, and
			# path encoding. The supervisor reuses the original trailing argv.
			skipped = (args.len() - app_args.len()).to_str()
			path = match source.to_raw() {
				Utf8(text) => { encoding: "utf8", bytes: text.to_utf8() }
				UnixBytes(bytes) => { encoding: "native", bytes }
				WindowsU16s(units) => {
					bytes = units.fold([], |acc, unit| acc.append(unit.to_u8_wrap()).append((unit / 256).to_u8_wrap()))
					{ encoding: "utf16", bytes }
				}
			}
			header = "${options.mode}\n${skipped}\n${path.encoding}\n"
			plan_file.write_bytes!(header.to_utf8().concat(path.bytes)) ? path_error
			Ok(0)
		}
	}
}

parse_options : List(OsStr), Options, List(Str) -> Try(Invocation, Error)
parse_options = |args, options, unmatched| {
	match args {
		[] => Err(Usage("the following arguments are required: example"))
		[end] if end == "--" => Err(Usage("the following arguments are required: example"))
		[end, entry, .. as forwarded] if end == "--" =>
			parsed_example({ options, entry, args: strip_separator(forwarded) }, unmatched)
		[arg, .. as rest] => {
			text = arg.display()
			if !is_option(text) {
				return parsed_example({ options, entry: arg, args: strip_separator(strip_separator(rest)) }, unmatched)
			}
			{ name, inline } = match text.split_first("=") {
				Ok({ before, after }) => { name: before, inline: Some(after) }
				Err(_) => { name: text, inline: None }
			}
			match inline {
				None if text == "-h" or long_option("--help", name) => Ok(Help)
				Some(value) if name == "-h" or long_option("--help", name) => ignored_argument("-h/--help", value)
				None if text.starts_with("-h") => ignored_argument("-h/--help", text.drop_prefix("-h"))
				None if long_option("--skip-platform-build", name) => parse_options(rest, { mode: options.mode, skip_build: Bool.True }, unmatched)
				Some(value) if long_option("--skip-platform-build", name) => ignored_argument("--skip-platform-build", value)
				_ if long_option("--platform-mode", name) => match (inline, rest) {
					(Some(value), _) => parse_mode(value, rest, options, unmatched)
					(None, [value, .. as remaining]) if !is_option(value.display()) => parse_mode(value.display(), remaining, options, unmatched)
					_ => Err(Usage("argument --platform-mode: expected one argument"))
				}
				_ => parse_options(rest, options, unmatched.append(text))
			}
		}
	}
}

parsed_example : { options : Options, entry : OsStr, args : List(OsStr) }, List(Str) -> Try(Invocation, Error)
parsed_example = |example, unmatched| {
	if (unmatched.is_empty()) Ok(Example(example)) else Err(Usage("unrecognized arguments: ${Str.join_with(unmatched, " ")}"))
}

is_option : Str -> Bool
is_option = |word| {
	if word == "-" or !word.starts_with("-") {
		return Bool.False
	}
	# argparse treats a negative number as a positional value.
	match word.drop_prefix("-").split_on(".") {
		[integer] => integer.is_empty() or !integer.to_utf8().all(is_digit)
		[integer, fraction] => fraction.is_empty() or !integer.to_utf8().all(is_digit) or !fraction.to_utf8().all(is_digit)
		_ => Bool.True
	}
}

is_digit : U8 -> Bool
is_digit = |byte| byte >= '0' and byte <= '9'

parse_mode : Str, List(OsStr), Options, List(Str) -> Try(Invocation, Error)
parse_mode = |mode, rest, options, unmatched| {
	if ["auto", "bundle", "source"].contains(mode) {
		parse_options(rest, { skip_build: options.skip_build, mode }, unmatched)
	} else {
		Err(Usage("argument --platform-mode: invalid choice: '${mode}' (choose from auto, bundle, source)"))
	}
}

long_option : Str, Str -> Bool
long_option = |full, name| name != "--" and name.starts_with("--") and full.starts_with(name)

ignored_argument : Str, Str -> Try(Invocation, Error)
ignored_argument = |name, value| Err(Usage("argument ${name}: ignored explicit argument '${value}'"))

strip_separator : List(OsStr) -> List(OsStr)
strip_separator = |args| match args {
	[separator, .. as rest] if separator == "--" => rest
	_ => args
}

select_example! : Path, Path => Try(Path, Error)
select_example! = |root, entry| {
	cwd = Env.cwd!() ? |_| Operational("could not determine current directory")
	Env.set_cwd!(root) ? |_| Operational("could not enter repository root")
	absolute = resolve_example_path!(entry)
	Env.set_cwd!(cwd) ? |_| Operational("could not restore current directory")
	resolved = absolute?
	directory = match resolved.is_dir!() {
		Ok(value) => value
		Err(PathErr(NotADirectory, _)) => Bool.False
		Err(error) => return Err(path_error(error))
	}
	source = if (directory) resolved.join("main.roc") else resolved
	file = match source.canonicalize!() {
		Ok(target) => target.is_file!() ? path_error
		Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => Bool.False
		Err(error) => return Err(path_error(error))
	}
	if !file {
		return Err(Usage("example does not exist: ${source.display()}"))
	}
	examples = root.join("examples")
	ancestors : List(Path)
	ancestors = source.ancestors().collect()
	if !ancestors.contains(examples) {
		return Err(Usage("example must be inside ${examples.display()}"))
	}
	Ok(source)
}

resolve_example_path! : Path => Try(Path, Error)
resolve_example_path! = |entry| {
	match entry.canonicalize!() {
		Ok(resolved) => Ok(resolved)
		Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => {
			# A missing leaf still needs an absolute diagnostic with any existing
			# symlink prefixes resolved. Walk up to the first existing ancestor.
			match (entry.parent(), entry.filename()) {
				(Ok(parent), Ok(component)) => {
					prefix = resolve_example_path!(parent)?
					Ok(join_component(prefix, component))
				}
				_ => entry.absolute!().map_err(path_error)
			}
		}
		Err(error) => Err(path_error(error))
	}
}

join_component : Path, Path -> Path
join_component = |prefix, component| {
	# Keep raw filename code units when the platform returns a native path.
	match (prefix.to_raw(), component.to_raw()) {
		(UnixBytes(directory), UnixBytes(name)) =>
			Path.unix_bytes((if (directory.last() == Ok('/')) directory else directory.append('/')).concat(name))
		(WindowsU16s(directory), WindowsU16s(name)) =>
			Path.windows_u16s(directory.append('\\').concat(name))
		_ => prefix.join(component.display())
	}
}

path_error : [PathErr(IOErr, Path)] -> Error
path_error = |PathErr(cause, path)| Operational("${path.display()}. ${cause.to_str()}")

env_or! : OsStr, OsStr => Try(OsStr, Error)
env_or! = |name, fallback| match Env.var!(name) {
	Ok(value) => Ok(value)
	Err(VarNotFound(_)) => Ok(fallback)
	Err(EnvErr(cause)) => Err(Operational("${name.display()}. ${cause.to_str()}"))
}

prefixed : Str, OsStr -> OsStr
prefixed = |prefix, value| match value.to_raw() {
	Utf8(text) => OsStr.from_str("${prefix}${text}")
	UnixBytes(bytes) => OsStr.from_raw(UnixBytes(prefix.to_utf8().concat(bytes)))
	WindowsU16s(units) => OsStr.from_raw(WindowsU16s(prefix.to_utf8().map(U8.to_u16).concat(units)))
}

execute! : Cmd.Command, Str => Try(I32, Error)
execute! = |cmd, name| match cmd.inherit_stdio().run!() {
	Ok({ status: Exited(code), .. }) => Ok(code)
	Ok({ status: Signaled(signal), .. }) => Ok(0 - signal)
	Err(CmdErr(cause)) => Err(Operational("could not run ${name}. ${cause.to_str()}"))
	Err(Interrupted) => Err(Interrupted)
}

compiler_version! : OsStr => Try(Str, Error)
compiler_version! = |compiler| {
	program = compiler.display()
	command = { program, args: ["version"] }
	output = match Cmd.new(compiler).args(["version"]).stdin(Inherit).stderr(Inherit).timeout(Duration.seconds(30)).output_limit(NoLimit).run!() {
		Ok(value) => value
		Err(CmdErr(cause)) => return Err(Operational(Run.describe(CouldNotRun(command, cause))))
		Err(Interrupted) => return Err(Interrupted)
	}
	match output.status {
		Exited(0) => Str.from_utf8(output.stdout_bytes).map_err(|_| Operational(Run.describe(OutputNotUtf8(program))))
		Exited(code) => Err(Operational(Run.describe(CommandFailed({ command, code, stderr: [] }))))
		Signaled(signal) => Err(Operational(Run.describe(CommandSignaled({ command, signal, stderr: [] }))))
	}
}

## Runner options bind before the example, and the legacy separator is stripped.
expect {
	args = ["--skip-p", "--platform-m=auto", "examples/pong", "--", "--", "--platform-mode=source"].map(OsStr.from_str)
	parse_options(args, { skip_build: Bool.False, mode: "source" }, [])
		== Ok(Example({ options: { skip_build: Bool.True, mode: "auto" }, entry: "examples/pong", args: ["--platform-mode=source"] }))
}

## An end-of-options marker leaves a dash-prefixed path available for selection.
expect {
	args = ["--", "-path", "--", "--", "-h"].map(OsStr.from_str)
	parse_options(args, { skip_build: Bool.False, mode: "source" }, [])
		== Ok(Example({ options: { skip_build: Bool.False, mode: "source" }, entry: "-path", args: ["--", "-h"] }))
}

## A native Unix interface override is appended as a single lossless argument.
expect prefixed("-Dmacos-interfaces-path=", OsStr.unix_bytes([0xFF])).to_raw()
	== UnixBytes("-Dmacos-interfaces-path=".to_utf8().append(0xFF))

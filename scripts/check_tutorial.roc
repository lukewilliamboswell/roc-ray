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
import cli.Stderr
import cli.Stdout
import cli.System
import src/RocOptions
import src/Run
import src/Tutorial

## Format-check, check, test, build and headlessly run each tutorial app.
## Build the host libraries first. The platform staging helper retains the
## bundle-or-source policy shared by the current Python test drivers.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	invocation = match Tutorial.parse(args.map(OsStr.display)) {
		Ok(parsed) => parsed
		Err(BadArguments) => return Run.fail!({ message: usage, code: 2 })
	}
	match run!(invocation) {
		Ok(0) => Ok({})
		Ok(code) => Err(Exit(code))
		Err(error) => Run.fail!({ message: describe(error), code: failure_code(error) })
	}
}

usage = "usage: scripts/check_tutorial.roc [filter]"

staged_filename = "main.roc"

CheckError : [
	ScriptLocationUnavailable,
	CompilerEnvironmentInvalid,
	PathError({ path : Path, cause : IOErr }),
	NoMatchingTutorials(Str),
	NoPlatformReference(Str),
	ProcessError(Run.Error),
	InvalidCommandOutput(Str),
]

describe : CheckError -> Str
describe = |error|
	match error {
		ScriptLocationUnavailable => "error: could not locate scripts/check_tutorial.roc"
		CompilerEnvironmentInvalid => "error: ROC is not valid text"
		PathError({ path, cause }) => "error: ${path.display()}. ${cause.to_str()}"
		NoMatchingTutorials(filter) => "no tutorial files match ${Tutorial.filter_label(filter)}"
		NoPlatformReference(path) => "error: no platform reference to rewrite in ${path}"
		ProcessError(cause) => "error: ${Run.describe(cause)}"
		InvalidCommandOutput(program) => "error: ${program} wrote invalid UTF-8"
	}

failure_code : CheckError -> I32
failure_code = |error|
	match error {
		NoMatchingTutorials(_) | InvalidCommandOutput(_) => 1
		ProcessError(CommandInterrupted(_)) | ProcessError(OutputInterrupted) => 130
		_ => 2
	}

run! : Tutorial.Invocation => Try(I32, CheckError)
run! = |invocation|
	match invocation {
		Help => {
			Run.say!(usage) ? ProcessError
			Run.say!("Format-check, check, test, build and headlessly run every tutorial app. The optional filter matches filenames.") ? ProcessError
			Ok(0)
		}
		Check(filter) => {
			root = repository_root!()?
			names = tutorial_names!({ root, filter })?
			compiler = match Env.var_str!("ROC") {
				Ok(value) => value
				Err(VarNotFound(_)) => "roc"
				Err(_) => return Err(CompilerEnvironmentInvalid)
			}
			helper = root.join("scripts").join("tutorial_platform.py")
			command = { program: "python3", args: [helper.display(), compiler].concat(names) }
			run_supervisor!(command, root)
		}
		Staged({ compiler, scratch, platform_ref, names }) => {
			root = repository_root!()?
			check_staged!({ root, compiler, scratch, platform_ref, names })
		}
	}

run_supervisor! : Run.Command, Path => Try(I32, CheckError)
run_supervisor! = |command, root|
	match Cmd.new(OsStr.from_str(command.program)).args(command.args.map(OsStr.from_str)).cwd(root).inherit_stdio().run!() {
		Ok(output) => match output.status {
			Exited(code) => Ok(code)
			Signaled(signal) => Ok(128 + signal)
		}
		Err(CmdErr(cause)) => Err(ProcessError(CouldNotRun(command, cause)))
		Err(Interrupted) => Err(ProcessError(CommandInterrupted(command)))
	}

repository_root! : () => Try(Path, CheckError)
repository_root! = || {
	program = Env.program_name!() ? |_| ScriptLocationUnavailable
	program_path = Path.from_os_str(program)
	filename = program_path.filename() ? |_| ScriptLocationUnavailable
	script = program_path.canonicalize!() ? path_error
	scripts_dir = script.parent() ? |_| ScriptLocationUnavailable
	directory = scripts_dir.filename() ? |_| ScriptLocationUnavailable
	# Linux Roc can report its generated executable here, using the source
	# filename. Blueprint and the staging supervisor run from the checkout root.
	if filename.display() != "check_tutorial.roc" or directory.display() != "scripts" {
		return Env.cwd!().map_err(|_| ScriptLocationUnavailable)
	}
	root = scripts_dir.parent() ? |_| ScriptLocationUnavailable
	Ok(root)
}

tutorial_names! : { root : Path, filter : Str } => Try(List(Str), CheckError)
tutorial_names! = |{ root, filter }| {
	entries = root.join("docs").join("tutorial").list!() ? path_error
	names = entries.keep_oks(Path.filename).map(Path.display)
		.keep_if(|name| name.ends_with(".roc") and name.contains(filter))
		.sort_with(by_name)
	if (names.is_empty()) Err(NoMatchingTutorials(filter)) else Ok(names)
}

check_staged! : { root : Path, compiler : Str, scratch : Str, platform_ref : Str, names : List(Str) } => Try(I32, CheckError)
check_staged! = |{ root, compiler, scratch, platform_ref, names }| {
	target = System.target!()
	host : RocOptions.Host
	host = match target.os() {
		Windows(_) => Windows
		MacOS(_) if target.arch() == X64 => IntelMac
		_ => Other
	}
	executable_name = if (host == Windows) "main.exe" else "main"
	tutorials = root.join("docs").join("tutorial")
	var $failures = []
	var $version = UnknownVersion
	for name in names {
		source = { name, path: tutorials.join(name).display() }
		Stdout.write!("docs/tutorial/${name} ... ") ? output_error
		source_ok = run_commands!(Tutorial.source_commands(source, { compiler, root: root.display() }))?
		passed =
			if source_ok {
				staged_dir = tutorial_directory(scratch, name, host)
				staged_source = stage!(source, { directory: staged_dir, platform_ref, host })?
				plan = Tutorial.test_plan(source, host)
				flags = match plan {
					UseDefaults => []
					CheckVersion(_) => {
						version = match $version {
							KnownVersion(text) => text
							UnknownVersion => {
								text = compiler_version!({ program: compiler, args: ["version"] }, root)?
								$version = KnownVersion(text)
								text
							}
						}
						RocOptions.args(plan, version)
					}
				}
				build = build_location({ scratch, name, staged_source, root, host })
				staged = { directory: staged_dir.display(), build, executable: staged_dir.join(executable_name).display() }
				run_commands!(Tutorial.staged_commands(staged, { compiler, flags, root: root.display() }))?
			} else {
				Bool.False
			}
		if passed {
			Run.say!("ok") ? ProcessError
		} else {
			$failures = $failures.append(name)
		}
	}
	if !$failures.is_empty() {
		message = "\n${$failures.len().to_str()} tutorial file(s) failed: ${Str.join_with($failures, ", ")}"
		match Stderr.line!(message) {
			Ok({}) => Ok(1)
			Err(Interrupted) => Err(ProcessError(OutputInterrupted))
			Err(StderrErr(cause)) => Err(ProcessError(OutputFailed(cause)))
		}
	} else {
		Run.say!("\nAll ${names.len().to_str()} tutorial files check, test, build and run headless.") ? ProcessError
		Ok(0)
	}
}

tutorial_directory : Str, Str, RocOptions.Host -> Path
tutorial_directory = |scratch, name, host| {
	root = if (host == Windows) Path.windows(scratch) else Path.utf8(scratch)
	root.join("tutorial").join(name.drop_suffix(".roc"))
}

## A verbatim scratch path keeps native separators through the application path.
expect tutorial_directory("\\\\?\\C:\\Tutorial scratch", "smallest.roc", Windows).join("main.exe").display()
	== "\\\\?\\C:\\Tutorial scratch\\tutorial\\smallest\\main.exe"

build_location : { scratch : Str, name : Str, staged_source : Path, root : Path, host : RocOptions.Host } -> { cwd : Str, source : Str }
build_location = |{ scratch, name, staged_source, root, host }| {
	if host == Windows {
		# The Windows compiler can fail to resolve target inputs when its
		# app source argument uses the verbatim namespace. Keep the app relative
		# to scratch while retaining the exact native output path.
		relative = Path.windows("tutorial").join(name.drop_suffix(".roc")).join(staged_filename)
		{ cwd: scratch, source: relative.display() }
	} else {
		{ cwd: root.display(), source: staged_source.display() }
	}
}

## The Windows build uses a relative source from scratch and preserves verbatim paths elsewhere.
expect build_location({
	scratch: "\\\\?\\C:\\Tutorial scratch",
	name: "smallest.roc",
	staged_source: Path.windows("\\\\?\\C:\\Tutorial scratch\\tutorial\\smallest\\main.roc"),
	root: Path.windows("C:\\Tutorial checkout"),
	host: Windows,
}) == { cwd: "\\\\?\\C:\\Tutorial scratch", source: "tutorial\\smallest\\main.roc" }

stage! : Tutorial.Source, { directory : Path, platform_ref : Str, host : RocOptions.Host } => Try(Path, CheckError)
stage! = |tutorial, { directory, platform_ref, host }| {
	directory.create_all!() ? path_error
	source = Path.utf8(tutorial.path).read_utf8!() ? path_error
	rewritten = Tutorial.rewrite({ source, platform_ref }) ? |_| NoPlatformReference(tutorial.path)
	file = directory.join(staged_filename)
	content = if (host == Windows) rewritten.replace_each("\n", "\r\n") else rewritten
	file.write_utf8!(content) ? path_error
	Ok(file)
}

run_commands! : List(Tutorial.Command) => Try(Bool, CheckError)
run_commands! = |commands| {
	for command in commands {
		spec = { program: command.program, args: command.args }
		output = match Cmd.new(OsStr.from_str(command.program)).args(command.args.map(OsStr.from_str)).cwd(Path.utf8(command.cwd)).stdin(Inherit).output_limit(NoLimit).run!() {
			Ok(ran) => ran
			Err(CmdErr(cause)) => return Err(ProcessError(CouldNotRun(spec, cause)))
			Err(Interrupted) => return Err(ProcessError(CommandInterrupted(spec)))
		}
		missing : Try({}, Str)
		missing = match command.output {
			BuildOutput(path) if output.status == Exited(0) and !(Path.utf8(path).is_file!() ? path_error) => Err(path)
			_ => Ok({})
		}
		if output.status != Exited(0) or missing.is_err() {
			stdout = Str.from_utf8(output.stdout_bytes) ? |_| InvalidCommandOutput(command.program)
			stderr = Str.from_utf8(output.stderr_bytes) ? |_| InvalidCommandOutput(command.program)
			Run.say!("FAILED") ? ProcessError
			Run.say!("    $ ${Run.show(spec)}") ? ProcessError
			for line in Tutorial.failure_lines({ stdout, stderr }) {
				Run.say!(line) ? ProcessError
			}
			match missing {
				Err(path) => Run.say!("    build did not write ${path}") ? ProcessError
				Ok({}) => {}
			}
			return Ok(Bool.False)
		}
	}
	Ok(Bool.True)
}

compiler_version! : Run.Command, Path => Try(Str, CheckError)
compiler_version! = |command, root| {
	ran = Cmd.new(OsStr.from_str(command.program)).args(command.args.map(OsStr.from_str)).cwd(root).stdin(Inherit).timeout(Duration.seconds(30)).output_limit(NoLimit).run!()
	output = match ran {
		Ok(value) => value
		Err(CmdErr(cause)) => return Err(ProcessError(CouldNotRun(command, cause)))
		Err(Interrupted) => return Err(ProcessError(CommandInterrupted(command)))
	}
	match output.status {
		Exited(0) => Str.from_utf8(output.stdout_bytes).map_err(|_| InvalidCommandOutput(command.program))
		Exited(code) => Err(ProcessError(CommandFailed({ command, code, stderr: output.stderr_bytes })))
		Signaled(signal) => Err(ProcessError(CommandSignaled({ command, signal, stderr: output.stderr_bytes })))
	}
}

path_error : [PathErr(IOErr, Path)] -> CheckError
path_error = |PathErr(cause, path)| PathError({ cause, path })

output_error : [Interrupted, StdoutErr(IOErr)] -> CheckError
output_error = |error|
	match error {
		Interrupted => ProcessError(OutputInterrupted)
		StdoutErr(cause) => ProcessError(OutputFailed(cause))
	}

by_name : Str, Str -> [Before, Same, After]
by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([a, .. as rest_a], [b, .. as rest_b]) =>
			if (a < b) Before else if (a > b) After else by_bytes(rest_a, rest_b)
	}

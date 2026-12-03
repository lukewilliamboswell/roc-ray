#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.IOErr
import cli.Monotonic
import cli.OsStr
import cli.Path
import cli.Stdout
import cli.System
import src/ArchivePath
import src/ExamplesArchive
import src/RocOptions
import src/Run

## Admit the spec before opening the server, then check its unmodified files.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	arguments = match args {
		[separator, .. as rest] if separator == "--" => rest
		_ => args
	}
	result = match arguments {
		[phase, root, bundle] if phase == "admit" =>
			load!(Path.from_os_str(root), bundle.display()).map_ok(|_| Bool.True)
		[phase, root, bundle, local_url, bin, cache, compiler] if phase == "staged" =>
			run_suite!({
				root: Path.from_os_str(root),
				bundle: bundle.display(),
				local_url: local_url.display(),
				bin: Path.from_os_str(bin),
				cache: cache,
				compiler,
			})
		_ => return Run.fail!({ message: "usage: test_examples_archive.roc admit ROOT BUNDLE | staged ROOT BUNDLE URL BIN CACHE ROC", code: 2 })
	}
	match result {
		Ok(Bool.True) => Ok({})
		Ok(Bool.False) => Err(Exit(1))
		Err(message) => Run.fail!({ message: "error: ${message}", code: 1 })
	}
}

Settings : { root : Path, bundle : Str, local_url : Str, bin : Path, cache : OsStr, compiler : OsStr }

CommandResult : [TimedOut, Finished(Cmd.Output)]

Compilation : [Compiled, CompileFailed(Str)]

load! : Path, Str => Try(ExamplesArchive.Suite, Str)
load! = |root, bundle| {
	text = root.join("spec.json").read_utf8!() ? describe_path
	ExamplesArchive.parse(text, bundle).map_err(
		|error| match error {
			MalformedSpec => "invalid examples spec.json"
			ExpectedOneDependency => "the archive must name exactly one dependency"
			WrongBundle(url) => "the archive names ${url}, not the bundle ${bundle}"
		},
	)
}

run_suite! : Settings => Try(Bool, Str)
run_suite! = |settings| {
	suite = load!(settings.root, settings.bundle)?
	settings.bin.create_dir!() ? describe_path
	host = match System.target!().os() {
		Windows(_) => Windows
		MacOS(_) if System.target!().arch() == X64 => IntelMac
		_ => Other
	}
	var $failures = []
	var $index = 0.U64
	var $version = Unqueried
	for example in suite.apps {
		$index = $index + 1
		Run.say!("[${$index.to_str()}/${suite.apps.len().to_str()}] ${example.path}") ? Run.describe
		cwd = ArchivePath.join(settings.root, example.path).parent() ? |_| "example has no directory: ${example.path}"
		name = cwd.filename().map_ok(Path.display) ? |_| "example has no name: ${example.path}"
		executable = settings.bin.join(if (host == Windows) "${name}.exe" else name)
		wants_version = [Check, Build].any(|command| RocOptions.plan({ command, source: example.path, host }) != UseDefaults)
		version = if wants_version {
			match $version {
				Known(text) => text
				Unqueried => {
					text = compiler_version!(settings.compiler)?
					$version = Known(text)
					text
				}
			}
		} else {
			""
		}
		commands = ExamplesArchive.compile(
			example,
			{
				host,
				version,
				executable: executable.display(),
				dependency: suite.dependency,
				local_url: settings.local_url,
			},
		)
		compiled = compile!(settings, example.path, executable, commands)?
		match compiled {
			Compiled => {}
			CompileFailed(message) => {
				$failures = $failures.append(message)
			}
		}
		runtime_example = if (host == Windows) { ..example, run: example.run.map(|argument| suite_file(settings.root, argument)) } else example
		runtime = ExamplesArchive.runtime(runtime_example, { executable: executable.display(), suite: settings.root.display() })
		for item in example.cases {
			match item {
				Skip({ name: case_name, reason }) => {
					$failures = $failures.append("${example.path} [${case_name}]: skipped (${reason})")
				}
				Run(expected) if compiled == Compiled => {
					problems = run_case!(settings.cache, cwd, runtime, expected)?
					if !problems.is_empty() {
						$failures = $failures.append("${example.path} [${expected.name}]: ${Str.join_with(problems, "; ")}")
					}
				}
				Run(_) => {}
			}
		}
		if executable.is_file!() ? describe_path {
			executable.delete!() ? describe_path
		}
	}
	if $failures.is_empty() {
		Run.say!("\nThe ${suite.release} examples archive passes as published.") ? Run.describe
		Ok(Bool.True)
	} else {
		header = "\nFAILED: ${$failures.len().to_str()} of the archive's checks"
		Run.say!(Str.join_with([header].concat($failures.map(|failure| "  - ${failure}")), "\n")) ? Run.describe
		Ok(Bool.False)
	}
}

suite_file : Path, Str -> Str
suite_file = |root, argument|
	if (argument.starts_with("{suite}/")) ArchivePath.join(root, argument.drop_prefix("{suite}/")).display() else argument

## Standalone paths under the suite need native separators on verbatim Windows roots.
expect {
	root = Path.windows("\\\\?\\C:\\archive with spaces")
	["{suite}/examples/http_fetch/smoke.py", "{executable}", "--root={suite}"].map(|argument| suite_file(root, argument))
		== ["\\\\?\\C:\\archive with spaces\\examples\\http_fetch\\smoke.py", "{executable}", "--root={suite}"]
}

compile! : Settings, Str, Path, ExamplesArchive.Compile => Try(Compilation, Str)
compile! = |settings, path, executable, commands| {
	for (verb, argv) in [("check", commands.check), ("build", commands.build)] {
		result = run_command!({
			program: settings.compiler,
			args: argv,
			cwd: settings.root,
			cache: settings.cache,
			stdin: [],
			timeout: ExamplesArchive.compile_timeout_seconds,
		})?
		match result {
			Finished(output) if output.status == Exited(0) => {
				if verb == "build" and !(executable.is_file!() ? describe_path) {
					show_compiler_output!(output)?
					return Ok(CompileFailed("${path}: `build ${path}` did not write ${executable.display()}"))
				}
			}
			_ => {
				description = match result {
					TimedOut => "timed out"
					Finished(output) => {
						show_compiler_output!(output)?
						"exited with ${return_code(output.status).to_str()}"
					}
				}
				return Ok(CompileFailed("${path}: `${verb} ${path}` ${description}"))
			}
		}
	}
	Ok(Compiled)
}

show_compiler_output! : Cmd.Output => Try({}, Str)
show_compiler_output! = |output| {
	Stdout.write!(Str.from_utf8_lossy(output.stdout_bytes)) ? describe_stdout
	Stdout.write!(Str.from_utf8_lossy(output.stderr_bytes)) ? describe_stdout
	Ok({})
}

run_case! : OsStr, Path, List(Str), ExamplesArchive.Expectations => Try(List(Str), Str)
run_case! = |cache, cwd, command, expected| {
	match command {
		[program, .. as args] => {
			started = Monotonic.now!()
			result = run_command!({
				program: OsStr.from_str(program),
				args: args.concat(expected.args),
				cwd,
				cache,
				stdin: expected.stdin.to_utf8(),
				timeout: ExamplesArchive.case_timeout_seconds,
			})?
			elapsed = started.elapsed!().to_millis()
			output = match result {
				TimedOut => TimedOut
				Finished(ran) => Exited({
					code: return_code(ran.status),
					stdout: Str.from_utf8_lossy(ran.stdout_bytes),
					stderr: Str.from_utf8_lossy(ran.stderr_bytes),
				})
			}
			problems = ExamplesArchive.compare(expected, output)
			status = if (problems.is_empty()) "ok" else "FAILED"
			Run.say!("  ${expected.name}: ${status} (${elapsed.to_str()} ms)") ? Run.describe
			for problem in problems {
				Run.say!("    ${problem}") ? Run.describe
			}
			Ok(problems)
		}
		[] => Err("runtime command has no executable")
	}
}

run_command! : { program : OsStr, args : List(Str), cwd : Path, cache : OsStr, stdin : List(U8), timeout : U64 } => Try(CommandResult, Str)
run_command! = |{ program, args, cwd, cache, stdin, timeout }| {
	command = { program: program.display(), args }
	# Roc resolves downloaded packages through XDG_CACHE_HOME. ROC_CACHE_DIR
	# isolates the compiler artifacts separately.
	child = Cmd.new(program).args(args.map(OsStr.from_str)).cwd(cwd)
		.env("ROC_CACHE_DIR", cache).env("XDG_CACHE_HOME", cache)
		.stdin(Bytes(stdin)).timeout(Duration.seconds(timeout)).output_limit(NoLimit)
	match child.run!() {
		Ok(output) => Ok(Finished(output))
		Err(CmdErr(Cmd.Err.TimedOut(_))) => Ok(TimedOut)
		Err(CmdErr(cause)) => Err(Run.describe(CouldNotRun(command, cause)))
		Err(Interrupted) => Err(Run.describe(CommandInterrupted(command)))
	}
}

compiler_version! : OsStr => Try(Str, Str)
compiler_version! = |program| {
	command = { program: program.display(), args: ["version"] }
	result = Cmd.new(program).args(["version"]).stdin(Inherit).stderr(Inherit)
		.timeout(Duration.seconds(30)).output_limit(NoLimit).run!()
	match result {
		Ok({ status: Exited(0), stdout_bytes, .. }) =>
			Str.from_utf8(stdout_bytes).map_err(|_| Run.describe(OutputNotUtf8(command.program)))
		Ok(output) => Err(Run.describe(CommandFailed({ command, code: return_code(output.status), stderr: [] })))
		Err(CmdErr(cause)) => Err(Run.describe(CouldNotRun(command, cause)))
		Err(Interrupted) => Err(Run.describe(CommandInterrupted(command)))
	}
}

return_code : Cmd.ExitStatus -> I32
return_code = |status| match status {
	Exited(code) => code
	Signaled(signal) => 0 - signal
}

describe_stdout : [StdoutErr(IOErr), Interrupted] -> Str
describe_stdout = |error| match error {
	StdoutErr(cause) => Run.describe(OutputFailed(cause))
	Interrupted => Run.describe(OutputInterrupted)
}

describe_path : [PathErr(IOErr, Path)] -> Str
describe_path = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## Preserve the subprocess return-code convention for Unix signals.
expect [Exited(3), Signaled(15)].map(return_code) == [3, -15]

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
import src/ExampleRuntime
import src/Run

Manifest : {
	examples : List(ExampleRuntime.Example),
	python : Str,
	glob_helper : Str,
	verbose : Bool,
	frames : U64,
	timeout_seconds : F64,
	windowed : Try(ExampleRuntime.WindowSpec, [Missing]),
	dll_dir : Try(Str, [Missing]),
}

Output : [Completed(Cmd.Output), TimedOut(Cmd.PartialOutput)]

## Run the built examples while the Python caller owns staged files and signals.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	result = match args {
		[mode, manifest, report] if mode == "headless" or mode == "windowed" =>
			run!(mode.display(), Path.from_os_str(manifest), Path.from_os_str(report))
		_ => return Run.fail!({ message: "usage: test_example_runtime headless|windowed MANIFEST REPORT", code: 2 })
	}
	match result {
		Ok({}) => Ok({})
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

run! : Str, Path, Path => Try({}, Str)
run! = |mode, path, report| {
	text = path.read_utf8!() ? describe_path
	manifest : Manifest
	manifest = Json.parse(text) ? |_| "invalid runtime manifest"
	host = match System.target!().os() {
		Linux(_) => "linux"
		Windows(_) => "windows"
		_ => "darwin"
	}
	failures =
		if mode == "headless" {
			headless!(manifest, host)?
		} else {
			spec = manifest.windowed ? |_| "windowed runtime requires the test spec"
			windowed!(manifest, spec, host)?
		}
	report.write_utf8!(Json.to_str(failures)).map_err(describe_path)
}

headless! : Manifest, Str => Try(List(Str), Str)
headless! = |manifest, host| {
	Run.say!("\nRunning built examples headlessly (${manifest.frames.to_str()} frame(s))...") ? Run.describe
	var $failures = []
	for example in manifest.examples {
		Stdout.write!("  Running ${example.name}... ") ? describe_stdout
		label = "headless run ${example.name}"
		if !(is_file!(example.executable)?) {
			Run.say!("FAILED (missing executable)") ? Run.describe
			$failures = $failures.append("${label} (missing executable)")
		} else {
			args = ExampleRuntime.headless_args(example.name, manifest.frames)
			command = ExampleRuntime.command(example, { interpreter: manifest.python, host }, args)
			if manifest.verbose {
				Run.say!("  Running: ${Run.show(command)} (in ${example.cwd})") ? Run.describe
			}
			result = execute!(command, example.cwd, manifest.timeout_seconds, manifest.verbose)?
			ok = match result {
				Completed(output) => {
					passed = output.status == Exited(0)
					if !passed and !manifest.verbose {
						write_output!({ stdout_bytes: output.stdout_bytes, stderr_bytes: output.stderr_bytes })?
					}
					passed
				}
				TimedOut(output) => {
					seconds = manifest.timeout_seconds.round_to_u64_try() ?? 0
					Run.say!("\n${label}: timed out after ${seconds.to_str()}s: ${Run.show(command)}") ? Run.describe
					write_output!(output)?
					Bool.False
				}
			}
			if ok {
				Run.say!("ok") ? Run.describe
			} else {
				Run.say!("FAILED") ? Run.describe
				$failures = $failures.append(label)
			}
		}
	}
	Ok($failures)
}

windowed! : Manifest, ExampleRuntime.WindowSpec, Str => Try(List(Str), Str)
windowed! = |manifest, spec, host| {
	display = Env.var!("DISPLAY").map_ok(OsStr.display) ?? ""
	wayland = Env.var!("WAYLAND_DISPLAY").map_ok(OsStr.display) ?? ""
	if !ExampleRuntime.has_display(host, display, wayland) {
		Run.say!("\nSkipping windowed runtime (no DISPLAY or WAYLAND_DISPLAY; use xvfb-run)") ? Run.describe
		return Ok([])
	}
	match manifest.dll_dir {
		Ok(dir) => install_dlls!(manifest, dir, host)?
		Err(Missing) => {}
	}
	Run.say!("\nRunning built examples in a real hidden window...") ? Run.describe
	var $failures = []
	for example in manifest.examples {
		app_spec = spec.apps.find_first(|candidate| candidate.path == "examples/${example.name}") ? |_| "no windowed spec for ${example.name}"
		for details in app_spec.cases {
			label = "${example.name}/${details.name}"
			match ExampleRuntime.exclusion(app_spec, details, host) {
				Skip(reason) => Run.say!("  ${label}... SKIPPED (${reason})") ? Run.describe
				Run => {
					Stdout.write!("  ${label}... ") ? describe_stdout
					if !(is_file!(example.executable)?) {
						Run.say!("FAILED (missing executable)") ? Run.describe
						$failures = $failures.append("windowed run ${label} (missing executable)")
					} else {
						problems = check_case!(manifest, example, details, spec.defaults, host)?
						if problems.is_empty() {
							Run.say!("ok") ? Run.describe
						} else {
							Run.say!("FAILED (${Str.join_with(problems, "; ")})") ? Run.describe
							$failures = $failures.append("windowed run ${label}")
						}
					}
				}
			}
		}
	}
	Ok($failures)
}

check_case! : Manifest, ExampleRuntime.Example, ExampleRuntime.WindowCase, ExampleRuntime.Defaults, Str => Try(List(Str), Str)
check_case! = |manifest, example, details, defaults, host| {
	match details.expect_png {
		Ok(png) => {
			stale = glob!(manifest, example.cwd, png.glob, host)?
			for path in stale {
				path.delete!() ? describe_path
			}
		}
		Err(Missing) => {}
	}
	timeout = details.timeout_seconds ?? defaults.timeout_seconds
	command = ExampleRuntime.command(example, { interpreter: manifest.python, host }, ExampleRuntime.window_args(details, defaults))
	if manifest.verbose {
		Run.say!("    Running: ${Run.show(command)}") ? Run.describe
	}
	result = execute!(command, example.cwd, timeout, Bool.False)?
	output = match result {
		Completed(value) => value
		TimedOut(_) => return Ok(["timed out after ${timeout.to_str().drop_suffix(".0")}s"])
	}
	combined = decode(output.stdout_bytes).concat(decode(output.stderr_bytes))
	actual = case_code(output.status, host)
	diagnostics = ExampleRuntime.diagnostics({ expected: details.exit_code ?? defaults.exit_code, actual, contains: details.contains ?? [], output: combined })
	pictures = match details.expect_png {
		Ok(png) => check_pictures!(manifest, example.cwd, png, host)?
		Err(Missing) => []
	}
	problems = diagnostics.concat(pictures)
	if !problems.is_empty() and !manifest.verbose and !combined.is_empty() {
		Run.say!(combined) ? Run.describe
	}
	Ok(problems)
}

check_pictures! : Manifest, Str, ExampleRuntime.Png, Str => Try(List(Str), Str)
check_pictures! = |manifest, cwd, png, host| {
	found = glob!(manifest, cwd, png.glob, host)?
	latest = match found.last() {
		Ok(path) => path
		Err(_) => return Ok(["no file matched ${png.glob}"])
	}
	bytes = latest.read_bytes!() ? describe_path
	filename = latest.filename().map_ok(Path.display) ?? latest.display()
	problems = ExampleRuntime.png_problem(png, filename, bytes)
	for path in found {
		path.delete!() ? describe_path
	}
	Ok(problems)
}

install_dlls! : Manifest, Str, Str => Try({}, Str)
install_dlls! = |manifest, directory, host| {
	libraries = glob!(manifest, directory, "*.dll", host)?
	for library in libraries {
		name = library.filename().map_ok(Path.display) ? |_| "invalid runtime DLL filename"
		for example in manifest.examples {
			bin = runtime_path(example.executable, host).parent() ? |_| "runtime executable has no parent directory"
			library.copy!(bin.join(name)) ? |CopyErr({ error, .. })| "could not copy ${library.display()}: ${error.to_str()}"
		}
	}
	Ok({})
}

glob! : Manifest, Str, Str, Str => Try(List(Path), Str)
glob! = |manifest, directory, pattern, host| {
	output = Run.capture!({ program: manifest.python, args: [manifest.glob_helper, directory, pattern] }) ? Run.describe
	paths : List(Str)
	paths = Json.parse(output) ? |_| "invalid glob output"
	Ok(paths.map(|path| runtime_path(path, host)))
}

runtime_path : Str, Str -> Path
runtime_path = |path, host| if (host == "windows") Path.windows(path) else Path.utf8(path)

## The runtime glob and executable paths keep Windows filenames and parents.
expect {
	dll = runtime_path("C:\\Mesa libraries\\opengl32.dll", "windows")
	exe = runtime_path("\\\\?\\C:\\suite\\hello_world\\main.exe", "windows")
	name = dll.filename().map_ok(Path.display) ?? ""
	destination = exe.parent().map_ok(|dir| dir.join(name).display())
	destination == Ok("\\\\?\\C:\\suite\\hello_world\\opengl32.dll")
}

execute! : Run.Command, Str, F64, Bool => Try(Output, Str)
execute! = |command, cwd, timeout, stream| {
	nanos = (timeout * 1000000000).ceiling_to_u64_try() ? |_| "invalid runtime timeout"
	child = Cmd.new(OsStr.from_str(command.program)).args(command.args.map(OsStr.from_str))
		.cwd(Path.utf8(cwd)).stdin(Inherit).timeout(Duration.nanos(nanos)).output_limit(NoLimit)
	result = if (stream) child.inherit_stdio().run!() else child.run!()
	match result {
		Ok(output) => Ok(Completed(output))
		Err(CmdErr(Cmd.Err.TimedOut(output))) => Ok(TimedOut(output))
		Err(CmdErr(cause)) => Err(Run.describe(CouldNotRun(command, cause)))
		Err(Interrupted) => Err(Run.describe(CommandInterrupted(command)))
	}
}

case_code : Cmd.ExitStatus, Str -> I64
case_code = |status, host| match status {
	Exited(code) if host == "windows" and code < 0 => code.to_i64() + 4294967296
	Exited(code) => code.to_i64()
	Signaled(number) => 0 - number.to_i64()
}

is_file! : Str => Try(Bool, Str)
is_file! = |name| {
	path = Path.utf8(name)
	match path.canonicalize!() {
		Ok(file) => file.is_file!().map_err(describe_path)
		Err(PathErr(NotFound, _)) => Ok(Bool.False)
		Err(error) => Err(describe_path(error))
	}
}

decode : List(U8) -> Str
decode = |bytes| Str.from_utf8_lossy(bytes).replace_each("\r\n", "\n").replace_each("\r", "\n")

write_output! : Cmd.PartialOutput => Try({}, Str)
write_output! = |{ stdout_bytes, stderr_bytes }| {
	if !stdout_bytes.is_empty() {
		Run.say!(decode(stdout_bytes)) ? Run.describe
	}
	if !stderr_bytes.is_empty() {
		Stderr.line!(decode(stderr_bytes)) ? |error| match error {
			StderrErr(cause) => cause.to_str()
			Interrupted => Run.describe(OutputInterrupted)
		}
	}
	Ok({})
}

describe_stdout : [StdoutErr(IOErr), Interrupted] -> Str
describe_stdout = |error| match error {
	StdoutErr(cause) => Run.describe(OutputFailed(cause))
	Interrupted => Run.describe(OutputInterrupted)
}

describe_path : [PathErr(IOErr, Path)] -> Str
describe_path = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## Preserve Unix signals and Windows's unsigned native exception code.
expect [case_code(Signaled(15), "darwin"), case_code(Exited(3), "linux"), case_code(Exited(-1073741819), "windows")]
	== [-15, 3, 3221225477]

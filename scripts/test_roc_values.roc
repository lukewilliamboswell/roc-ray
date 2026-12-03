#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.IOErr
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import cli.System
import src/CompilerLanes
import src/RocOptions
import src/Run

Example : { name : Str, original : Str, cwd : Str, filename : Str }

Test : [Platform(Path, Str), Example(Example)]

Settings : { duration : Duration, verbose : Bool }

Phase : [
	Platform(Path, Path),
	Examples(CompilerLanes.Command, Path, Path, Try(Path, [NoReport])),
	Format(Path, Path),
	Native(Path),
	Elf(Path),
]

## Run compiler lanes over the source tree or the supervisor's staged apps.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments {
		[separator, .. as rest] if separator == "--" => rest
		_ => arguments
	}
	parsed = parse(args) ? |message| argument_error!(message)
	result = match parsed.phase {
		Platform(root, version) => compiler!(parsed.settings, version, { command: Test, heading: "Running platform value tests...", tests: platform_roots(root), report: Err(NoReport) })
		Examples(command, manifest, version, report) => examples!(parsed.settings, command, manifest, version, report)
		Format(root, manifest) => format!(parsed.settings, root, manifest)
		Native(root) => native!(parsed.settings, root)
		Elf(manifest) => elf!(parsed.settings, manifest)
	}
	match result {
		Ok(Bool.True) => Ok({})
		Ok(Bool.False) => Err(Exit(1))
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

parse : List(OsStr) -> Try({ phase : Phase, settings : Settings }, Str)
parse = |args| {
	{ phase, timeout: timeout_text, trace: trace_mode } = match args {
		[mode, root, version, timeout, trace] if mode == "platform" =>
			{ phase: Platform(Path.from_os_str(root), Path.from_os_str(version)), timeout, trace }
		[mode, manifest, version, timeout, trace] if mode == "examples" or mode == "check" => {
			command = if (mode == "check") Check else Test
			{ phase: Examples(command, Path.from_os_str(manifest), Path.from_os_str(version), Err(NoReport)), timeout, trace }
		}
		[mode, manifest, version, timeout, trace, opt, report] if mode == "build" =>
			{ phase: Examples(Build(opt.display()), Path.from_os_str(manifest), Path.from_os_str(version), Ok(Path.from_os_str(report))), timeout, trace }
		[mode, root, manifest, timeout, trace] if mode == "format" =>
			{ phase: Format(Path.from_os_str(root), Path.from_os_str(manifest)), timeout, trace }
		[mode, root, timeout, trace] if mode == "native" =>
			{ phase: Native(Path.from_os_str(root)), timeout, trace }
		[mode, manifest, timeout, trace] if mode == "elf" =>
			{ phase: Elf(Path.from_os_str(manifest)), timeout, trace }
		_ => return Err("usage: test_roc_values.roc platform ROOT | examples/check MANIFEST VERSION_FILE TIMEOUT_SECS TRACE\nbuild MANIFEST VERSION_FILE TIMEOUT_SECS TRACE OPT BUILT | format ROOT MANIFEST TIMEOUT_SECS TRACE\nnative ROOT TIMEOUT_SECS TRACE | elf BUILT TIMEOUT_SECS TRACE\nTRACE is quiet or verbose")
	}
	if trace_mode != "quiet" and trace_mode != "verbose" {
		return Err("trace must be quiet or verbose")
	}
	duration = parse_timeout(timeout_text.display())?
	Ok({ phase, settings: { duration, verbose: trace_mode == "verbose" } })
}

argument_error! : Str => [Exit(I32)]
argument_error! = |message| {
	_ = Run.fail!({ message, code: 2 })
	Exit(2)
}

platform_roots : Path -> List(Test)
platform_roots = |root| ["platform/main.roc", "platform/main-wayland.roc"].map(|path| Platform(root, path))

read_examples! : Path => Try(List(Example), Str)
read_examples! = |manifest| {
	text = manifest.read_utf8!() ? describe_path
	Json.parse(text).map_err(|_| "invalid staged example manifest")
}

examples! : Settings, CompilerLanes.Command, Path, Path, Try(Path, [NoReport]) => Try(Bool, Str)
examples! = |settings, command, manifest, version, report| {
	entries = read_examples!(manifest)?
	verb = command_name(command, False)
	compiler!(settings, version, { command, heading: "Running roc ${verb}...", tests: entries.map(|example| Example(example)), report })
}

compiler! : Settings, Path, { command : CompilerLanes.Command, heading : Str, tests : List(Test), report : Try(Path, [NoReport]) } => Try(Bool, Str)
compiler! = |settings, version_file, { command, heading, tests, report }| {
	target = System.target!()
	host = match target.os() {
		Windows(_) => Windows
		MacOS(_) if target.arch() == X64 => IntelMac
		_ => Other
	}
	phase = match command {
		Check => Check
		Test => Test
		Build(_) => Build
	}
	verb = command_name(command, False)
	progress = command_name(command, True)
	Run.say!("\n${heading}") ? Run.describe
	var $failures = []
	var $built = []
	for test in tests {
		{ source, cwd, name, label, filename, stream, limit } = match test {
			Platform(root, path) => {
				source: path,
				cwd: root,
				name: path,
				label: "platform values ${path}",
				filename: path,
				stream: True,
				limit: [],
			}
			Example(example) => {
				source: example.original,
				cwd: if (host == Windows) Path.windows(example.cwd) else Path.utf8(example.cwd),
				name: example.name,
				label: "${verb} ${example.name}",
				filename: example.filename,
				stream: settings.verbose,
				limit: CompilerLanes.example_limits,
			}
		}
		match test {
			Platform(_, _) => Run.say!("  Testing ${name}...") ? Run.describe
			Example(_) => Stdout.write!("  ${progress} ${name}... ") ? describe_stdout
		}
		plan = RocOptions.plan({ command: phase, source, host })
		flags = match plan {
			UseDefaults => []
			CheckVersion(_) => RocOptions.args(plan, read_version!(version_file)?)
		}
		args = CompilerLanes.arguments(command, flags, filename, limit)
		built_path = match command {
			Build(_) => Ok(cwd.join(CompilerLanes.executable_name(filename, host)))
			_ => Err(NoOutput)
		}
		ok = execute!(settings, { cwd, label, stream, command: { program: "roc", args }, built_path })?
		match test {
			Platform(_, _) => {
				if !ok {
					Run.say!("FAILED") ? Run.describe
					$failures = $failures.append(label)
				}
			}
			Example(example) => {
				if ok {
					Run.say!("ok") ? Run.describe
					if phase == Build {
						$built = $built.append(example)
					}
				} else {
					Run.say!("FAILED") ? Run.describe
					$failures = $failures.append("roc ${label}")
				}
			}
		}
	}
	match report {
		Ok(file) => file.write_utf8!(Json.to_str($built)) ? describe_path
		Err(NoReport) => {}
	}
	for failure in $failures {
		Run.say!("  - ${failure}") ? Run.describe
	}
	Ok($failures.is_empty())
}

command_name : CompilerLanes.Command, Bool -> Str
command_name = |command, progress|
	match command {
		Check => if (progress) "Checking" else "check"
		Test => if (progress) "Testing" else "test"
		Build(_) => if (progress) "Building" else "build"
	}

format! : Settings, Path, Path => Try(Bool, Str)
format! = |settings, root, manifest| {
	examples = read_examples!(manifest)?
	modules = roc_modules!(root.join("platform"))?.sort_with(CompilerLanes.by_name)
	platform_inputs = [{ name: "platform", paths: modules }]
	inputs = platform_inputs.concat(examples.map(|example| { name: example.name, paths: [example.original] }))
	Run.say!("\nRunning roc fmt --check...") ? Run.describe
	var $ok = True
	for { name, paths } in inputs {
		label = "fmt ${name}"
		Stdout.write!("  Formatting ${name}... ") ? describe_stdout
		command = { program: "roc", args: ["fmt", "--check"].concat(paths) }
		passed = execute!(settings, { cwd: root, label, stream: settings.verbose, command, built_path: Err(NoOutput) })?
		Run.say!(if (passed) "ok" else "FAILED") ? Run.describe
		$ok = $ok and passed
	}
	Ok($ok)
}

roc_modules! : Path => Try(List(Str), Str)
roc_modules! = |directory| {
	children = directory.list!() ? describe_path
	var $modules = []
	for item in children {
		match item.type!() ? describe_path {
			IsDir => {
				$modules = $modules.concat(roc_modules!(item)?)
			}
			_ if item.display().ends_with(".roc") => {
				$modules = $modules.append(item.display())
			}
			_ => {}
		}
	}
	Ok($modules)
}

native! : Settings, Path => Try(Bool, Str)
native! = |settings, root| {
	Run.say!("\nBuilding platform (zig build)...") ? Run.describe
	command = { program: "zig", args: ["build"] }
	passed = execute!(settings, { cwd: root, label: "zig build", stream: settings.verbose, command, built_path: Err(NoOutput) })?
	Run.say!(if (passed) "  ok" else "  FAILED") ? Run.describe
	Ok(passed)
}

elf! : Settings, Path => Try(Bool, Str)
elf! = |settings, manifest| {
	match System.target!().os() {
		Linux(_) => {}
		_ => return Ok(True)
	}
	built = read_examples!(manifest)?
	if built.is_empty() {
		return Ok(True)
	}
	Run.say!("\nChecking Linux PIE and the glibc baseline of built examples...") ? Run.describe
	var $failed = []
	for example in built {
		dir = Path.utf8(example.cwd)
		executable = CompilerLanes.executable_name(example.filename, Other)
		headers = readelf!(settings, dir, ["--file-header", "--dynamic", "-W", executable])?
		match CompilerLanes.pie(headers) {
			Ok({}) => {}
			Err(NotPie) => {
				$failed = $failed.append("Linux PIE: ${example.name} is not a position-independent executable")
			}
			Err(TextRelocations) => {
				$failed = $failed.append("Linux PIE: ${example.name} requires text relocations")
			}
		}
		symbols = readelf!(settings, dir, ["--dyn-syms", "-W", executable])?
		needed = CompilerLanes.glibc_238_symbols(symbols)
		if !needed.is_empty() {
			$failed = $failed.append("glibc baseline: ${example.name} needs glibc 2.38 for ${Str.join_with(needed, ", ")}")
		}
	}
	for message in $failed {
		Run.say!("  - ${message}") ? Run.describe
	}
	Ok($failed.is_empty())
}

readelf! : Settings, Path, List(Str) => Try(Str, Str)
readelf! = |settings, cwd, args| {
	command = { program: "readelf", args }
	result = Cmd.new("readelf").args(args.map(OsStr.from_str)).cwd(cwd).timeout(settings.duration).output_limit(NoLimit).run!()
	match result {
		Ok({ status: Exited(0), stdout_bytes, .. }) => Ok(normalize_newlines(Str.from_utf8_lossy(stdout_bytes)))
		Ok({ status: Exited(code), stderr_bytes, .. }) => Err(Run.describe(CommandFailed({ command, code, stderr: stderr_bytes })))
		Ok({ status: Signaled(signal), stderr_bytes, .. }) => Err(Run.describe(CommandSignaled({ command, signal, stderr: stderr_bytes })))
		Err(CmdErr(Cmd.Err.StartFailed(NotFound, _))) => Err("Linux PIE: readelf is required to inspect the built examples")
		Err(CmdErr(cause)) => Err(Run.describe(CouldNotRun(command, cause)))
		Err(Interrupted) => Err(Run.describe(CommandInterrupted(command)))
	}
}

execute! : Settings, { cwd : Path, label : Str, stream : Bool, command : Run.Command, built_path : Try(Path, [NoOutput]) } => Try(Bool, Str)
execute! = |settings, { cwd, label, stream, command, built_path }| {
	if settings.verbose {
		Run.say!("  Running: ${Run.show(command)} (in ${cwd.display()})") ? Run.describe
	}
	child = Cmd.new(OsStr.from_str(command.program)).args(command.args.map(OsStr.from_str)).cwd(cwd).stdin(Inherit)
		.timeout(settings.duration).output_limit(NoLimit)
	result = if (stream) child.inherit_stdio().run!() else child.run!()
	match result {
		Ok(output) => {
			artifact : Try({}, Path)
			artifact = match built_path {
				Ok(path) if output.status == Exited(0) and !(path.is_file!() ? describe_path) => Err(path)
				_ => Ok({})
			}
			success = output.status == Exited(0) and artifact.is_ok()
			if !success and !stream {
				report_output!({ stdout_bytes: output.stdout_bytes, stderr_bytes: output.stderr_bytes })?
			}
			match artifact {
				Err(path) => Run.say!("\n${label}: build did not write ${path.display()}") ? Run.describe
				Ok({}) => {}
			}
			Ok(success)
		}
		Err(CmdErr(Cmd.Err.TimedOut(output))) => {
			seconds = (settings.duration.to_nanos().to_f64() / 1000000000).round_to_u64_try() ?? 0
			Run.say!("\n${label}: timed out after ${seconds.to_str()}s: ${Run.show(command)}") ? Run.describe
			report_output!(output)?
			Ok(Bool.False)
		}
		Err(CmdErr(cause)) => Err(Run.describe(CouldNotRun(command, cause)))
		Err(Interrupted) => Err(Run.describe(CommandInterrupted(command)))
	}
}

read_version! : Path => Try(Str, Str)
read_version! = |file| {
	match file.read_utf8!() {
		Ok(version) => Ok(version)
		Err(PathErr(NotFound, _)) => {
			command = { program: "roc", args: ["version"] }
			result = Cmd.new("roc").args(["version"]).stdin(Inherit).stderr(Inherit)
				.timeout(Duration.seconds(30)).output_limit(NoLimit).run!()
			version = match result {
				Ok({ status: Exited(0), stdout_bytes, .. }) =>
					Str.from_utf8(stdout_bytes) ? |_| Run.describe(OutputNotUtf8(command.program))
				Ok({ status: Exited(code), .. }) =>
					return Err(Run.describe(CommandFailed({ command, code, stderr: [] })))
				Ok({ status: Signaled(signal), .. }) =>
					return Err(Run.describe(CommandSignaled({ command, signal, stderr: [] })))
				Err(CmdErr(cause)) => return Err(Run.describe(CouldNotRun(command, cause)))
				Err(Interrupted) => return Err(Run.describe(CommandInterrupted(command)))
			}
			file.write_utf8!(version) ? describe_path
			Ok(version)
		}
		Err(error) => Err(describe_path(error))
	}
}

report_output! : Cmd.PartialOutput => Try({}, Str)
report_output! = |{ stdout_bytes, stderr_bytes }| {
	if !stdout_bytes.is_empty() {
		Run.say!(normalize_newlines(Str.from_utf8_lossy(stdout_bytes))) ? Run.describe
	}
	if !stderr_bytes.is_empty() {
		Stderr.line!(normalize_newlines(Str.from_utf8_lossy(stderr_bytes))) ? |error| match error {
			StderrErr(cause) => cause.to_str()
			Interrupted => Run.describe(OutputInterrupted)
		}
	}
	Ok({})
}

normalize_newlines : Str -> Str
normalize_newlines = |text| text.replace_each("\r\n", "\n").replace_each("\r", "\n")

parse_timeout : Str -> Try(Duration, Str)
parse_timeout = |text| {
	seconds = F64.from_str(text) ? |_| "invalid ROC_RAY_TEST_TIMEOUT: ${text}"
	nanos = (seconds * 1000000000).ceiling_to_u64_try() ? |_| "invalid ROC_RAY_TEST_TIMEOUT: ${text}"
	Ok(Duration.nanos(nanos))
}

describe_stdout : [StdoutErr(IOErr), Interrupted] -> Str
describe_stdout = |error| match error {
	StdoutErr(cause) => Run.describe(OutputFailed(cause))
	Interrupted => Run.describe(OutputInterrupted)
}

describe_path : [PathErr(IOErr, Path)] -> Str
describe_path = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## The shared command deadline retains fractional seconds.
expect parse_timeout("0.125") == Ok(Duration.millis(125))

## Malformed timeout text is rejected before a test runs.
expect parse_timeout("soon") == Err("invalid ROC_RAY_TEST_TIMEOUT: soon")

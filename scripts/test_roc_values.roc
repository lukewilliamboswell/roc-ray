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
import src/RocOptions
import src/Run

Example : { name : Str, original : Str, cwd : Str, filename : Str }

Test : [Platform(Path, Str), Example(Example)]

Settings : { duration : Duration, verbose : Bool }

## Run either platform source roots or the examples already staged by all_tests.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments {
		[separator, .. as rest] if separator == "--" => rest
		_ => arguments
	}
	result = match args {
		[phase, input, version_file, timeout, trace] if trace == "quiet" or trace == "verbose" =>
			run!(phase.display(), Path.from_os_str(input), Path.from_os_str(version_file), timeout.display(), trace == "verbose")
		_ => return Run.fail!({ message: "usage: test_roc_values.roc platform ROOT | examples MANIFEST VERSION_FILE TIMEOUT_SECS quiet|verbose", code: 2 })
	}
	match result {
		Ok(Bool.True) => Ok({})
		Ok(Bool.False) => Err(Exit(1))
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

run! : Str, Path, Path, Str, Bool => Try(Bool, Str)
run! = |phase, input, version_file, timeout, verbose| {
	duration = parse_timeout(timeout)?
	target = System.target!()
	host = match target.os() {
		Windows(_) => Windows
		MacOS(_) if target.arch() == X64 => IntelMac
		_ => Other
	}
	settings = { duration, verbose }
	{ heading, tests } = match phase {
		"platform" => {
			heading: "Running platform value tests...",
			tests: ["platform/main.roc", "platform/main-wayland.roc"].map(|path| Platform(input, path)),
		}
		"examples" => {
			text = input.read_utf8!() ? describe_path
			examples : List(Example)
			examples = Json.parse(text) ? |_| "invalid staged value-test manifest"
			{ heading: "Running roc test...", tests: examples.map(|example| Example(example)) }
		}
		_ => return Err("unknown value-test phase: ${phase}")
	}
	Run.say!("\n${heading}") ? Run.describe
	var $failures = []
	for test in tests {
		{ source, cwd, name, label, filename, stream, limit } = match test {
			Platform(root, path) => {
				source: path,
				cwd: root,
				name: path,
				label: "platform values ${path}",
				filename: path,
				stream: Bool.True,
				limit: [],
			}
			Example(example) => {
				source: example.original,
				cwd: Path.utf8(example.cwd),
				name: example.name,
				label: "test ${example.name}",
				filename: example.filename,
				stream: verbose,
				limit: ["--max-transitive-mb=512"],
			}
		}
		match test {
			Platform(_, _) => Run.say!("  Testing ${name}...") ? Run.describe
			Example(_) => Stdout.write!("  Testing ${name}... ") ? describe_stdout
		}
		plan = RocOptions.plan({ command: Test, source, host })
		flags = match plan {
			UseDefaults => []
			CheckVersion(_) => RocOptions.args(plan, read_version!(version_file)?)
		}
		args = ["test"].concat(flags).append(filename).concat(limit)
		ok = execute!(settings, { cwd, label, stream, args })?
		match test {
			Platform(_, _) => {
				if !ok {
					Run.say!("FAILED") ? Run.describe
					$failures = $failures.append(label)
				}
			}
			Example(_) => {
				if ok {
					Run.say!("ok") ? Run.describe
				} else {
					Run.say!("FAILED") ? Run.describe
					$failures = $failures.append("roc ${label}")
				}
			}
		}
	}
	for failure in $failures {
		Run.say!("  - ${failure}") ? Run.describe
	}
	Ok($failures.is_empty())
}

execute! : Settings, { cwd : Path, label : Str, stream : Bool, args : List(Str) } => Try(Bool, Str)
execute! = |settings, { cwd, label, stream, args }| {
	command = { program: "roc", args }
	if settings.verbose {
		Run.say!("  Running: ${Run.show(command)} (in ${cwd.display()})") ? Run.describe
	}
	child = Cmd.new("roc").args(args.map(OsStr.from_str)).cwd(cwd).stdin(Inherit)
		.timeout(settings.duration).output_limit(NoLimit)
	result = if (stream) child.inherit_stdio().run!() else child.run!()
	match result {
		Ok(output) => {
			success = output.status == Exited(0)
			if !success and !stream {
				report_output!({ stdout_bytes: output.stdout_bytes, stderr_bytes: output.stderr_bytes })?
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

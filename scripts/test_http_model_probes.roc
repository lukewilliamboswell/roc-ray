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
import cli.System
import src/HttpClientProbe
import src/ModelAllocation
import src/ObservatoryMath
import src/ObservatoryPrivacy
import src/Run

## Build and run the probes while the caller owns their staging and HTTP server.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	answer = match args {
		[phase, kind, directory, filename, compiler, opt, timeout, trace] if phase == "build" =>
			build!({
				kind: kind.display(),
				directory: Path.from_os_str(directory),
				filename: filename.display(),
				compiler,
				opt: opt.display(),
				timeout: timeout.display(),
				verbose: trace == "verbose",
			})
		[phase, root, executable, config, report, trace] if phase == "http" =>
			http!({
				root: Path.from_os_str(root),
				executable,
				config: Path.from_os_str(config),
				report: Path.from_os_str(report),
				verbose: trace == "verbose",
			})
		[phase, root, executable, mode, frames, warmup] if phase == "model" =>
			model!({
				root: Path.from_os_str(root),
				executable,
				mode: mode.display(),
				frames: frames.display(),
				warmup: warmup.display(),
			})
		_ => return Run.fail!({ message: "usage: test_http_model_probes build|http|model …", code: 2 })
	}
	match answer {
		Ok(Bool.True) => Ok({})
		Ok(Bool.False) => Err(Exit(1))
		Err(reason) => Run.fail!({ message: "error: ${reason}", code: 1 })
	}
}

Build : { kind : Str, directory : Path, filename : Str, compiler : OsStr, opt : Str, timeout : Str, verbose : Bool }

build! : Build => Try(Bool, Str)
build! = |{ kind, directory, filename, compiler, opt, timeout, verbose }| {
	args = match kind {
		"http_fetch" => ["build", filename, "--max-transitive-mb=512"]
		"model_inplace" => ["build", "--opt=${opt}", filename, "--max-transitive-mb=512"]
		_ => return Err("unknown probe: ${kind}")
	}
	command = { program: compiler.display(), args }
	base = Cmd.new(compiler).args(args.map(OsStr.from_str)).cwd(directory).stdin(Inherit).output_limit(NoLimit)
	child =
		if kind == "model_inplace" {
			seconds = F64.from_str(timeout) ? |_| "invalid probe timeout"
			nanos = (seconds * 1000000000).ceiling_to_u64_try() ? |_| "invalid probe timeout"
			base.timeout(Duration.nanos(nanos))
		} else {
			base
		}
	if verbose and kind == "model_inplace" {
		Run.say!("  Running: ${Run.show(command)} (in ${directory.display()})") ? Run.describe
	}
	result = if (verbose) child.inherit_stdio().run!() else child.run!()
	ran = match result {
		Ok(running) => running
		Err(CmdErr(Cmd.Err.TimedOut(output))) => {
			seconds = F64.from_str(timeout) ? |_| "invalid probe timeout"
			label = ObservatoryMath.fixed(seconds, Whole)
			Run.say!("\nbuild model allocation probe: timed out after ${label}s: ${Run.show(command)}") ? Run.describe
			if !output.stdout_bytes.is_empty() {
				Run.say!(decode(output.stdout_bytes)) ? Run.describe
			}
			if !output.stderr_bytes.is_empty() {
				error_line!(decode(output.stderr_bytes))?
			}
			return Ok(Bool.False)
		}
		Err(error) => return Err(process_error(command, error))
	}
	if ran.status == Exited(0) {
		return Ok(Bool.True)
	}
	if !verbose {
		stdout = decode(ran.stdout_bytes)
		stderr = decode(ran.stderr_bytes)
		if kind == "http_fetch" {
			error_line!("${stdout}${stderr}")?
		} else {
			if !stdout.is_empty() {
				Run.say!(stdout) ? Run.describe
			}
			if !stderr.is_empty() {
				error_line!(stderr)?
			}
		}
	}
	Ok(Bool.False)
}

Http : { root : Path, executable : OsStr, config : Path, report : Path, verbose : Bool }

http! : Http => Try(Bool, Str)
http! = |{ root, executable, config, report, verbose }| {
	text = config.read_utf8!() ? path_error
	fixture : HttpClientProbe.Fixture
	fixture = Json.parse(text) ? |_| "invalid HTTP fixture manifest"
	var $failures = []
	for test in HttpClientProbe.cases(fixture) {
		command = { program: executable.display(), args: test.args }
		if verbose {
			Run.say!("  Running: ${Run.show(command)}") ? Run.describe
		}
		result = Cmd.new(executable).args(test.args.map(OsStr.from_str)).cwd(root).stdin(Inherit)
			.env("ROC_RAY_TRACE_TASKS", "1").timeout(Duration.seconds(120)).output_limit(NoLimit).run!()
		ran = result ? |error| process_error(command, error)
		output = decode(ran.stdout_bytes).concat(decode(ran.stderr_bytes))
		match HttpClientProbe.check(test, { code: return_code(ran.status, host_is_windows!()), output }) {
			Ok({}) => {}
			Err(failure) => {
				error_line!(output)?
				$failures = $failures.append(failure)
			}
		}
	}
	if $failures.is_empty() {
		leaks = ObservatoryPrivacy.leaks!(Path.utf8(fixture.capture), [fixture.token.to_utf8()]) ? |Failed(reason)| reason
		if !leaks.is_empty() {
			$failures = $failures.append("HTTP payload leaked into Observatory capture")
		}
	}
	report.write_utf8!(Json.to_str($failures)) ? path_error
	Ok($failures.is_empty())
}

Model : { root : Path, executable : OsStr, mode : Str, frames : Str, warmup : Str }

model! : Model => Try(Bool, Str)
model! = |{ root, executable, mode, frames, warmup }| {
	warmup_count = I64.from_str(warmup) ? |_| "invalid warmup count"
	frame_count = I64.from_str(frames) ? |_| "invalid frame count"
	if frame_count <= warmup_count {
		return Err("--frames must exceed --warmup")
	}
	mode_tag = match mode {
		"check" => Check
		"characterize" => Characterize
		"report" => Report
		_ => return Err("unknown allocation mode: ${mode}")
	}
	is_windows = host_is_windows!()
	measurement = { root, executable, frames: frame_count, warmup: warmup_count }
	if mode_tag == Report {
		Run.say!(ModelAllocation.report_heading) ? Run.describe
		for pattern in ModelAllocation.patterns {
			rows = measure!(measurement, pattern.name)?
			Run.say!(ModelAllocation.report_row(pattern, rows)) ? Run.describe
		}
		return Ok(Bool.True)
	}
	setting = measure!(measurement, "set")?
	appending = measure!(measurement, "append")?
	Run.say!(ModelAllocation.summary({ setting, appending })) ? Run.describe
	failures = ModelAllocation.check({ setting, appending, mode: mode_tag, windows: is_windows })
	for failure in failures {
		error_line!("FAILED: ${failure}")?
	}
	Ok(failures.is_empty())
}

measure! : { root : Path, executable : OsStr, frames : I64, warmup : I64 }, Str => Try(List(ModelAllocation.Row), Str)
measure! = |{ root, executable, frames, warmup }, pattern| {
	file = Path.from_os_str(executable)
	present = match file.canonicalize!() {
		Ok(resolved) => resolved.is_file!() ? path_error
		Err(PathErr(NotFound, _)) => Bool.False
		Err(error) => return Err(path_error(error))
	}
	if !present {
		return Err("missing ${file.display()}; run without --skip-build")
	}
	args = ["--host-headless", "--host-headless-frames=${frames.to_str()}"]
	command = { program: executable.display(), args }
	result = Cmd.new(executable).args(args.map(OsStr.from_str)).cwd(root).stdin(Inherit)
		.env("ROC_RAY_ALLOC_STATS", "1").env("ROC_RAY_MODEL_PATTERN", OsStr.from_str(pattern)).output_limit(NoLimit).run!()
	ran = result ? |error| process_error(command, error)
	stderr = decode(ran.stderr_bytes)
	if ran.status != Exited(0) {
		Stderr.write!(stderr) ? describe_stderr
		name = file.filename().map_ok(Path.display) ?? file.display()
		return Err("${name} (${pattern}) exited with ${return_code(ran.status, host_is_windows!()).to_str()}")
	}
	ModelAllocation.steady_rows(stderr, warmup).map_err(
		|error| match error {
			MissingRows => "no per-frame allocator lines for pattern ${pattern}; is the host built from this working tree?"
			TooFewSteadyFrames(count) => "only ${count.to_str()} steady-state frame(s) for pattern ${pattern}; raise --frames or lower --warmup"
			InvalidAllocatorRow => "invalid allocator row for pattern ${pattern}"
		},
	)
}

host_is_windows! : () => Bool

host_is_windows! = || match System.target!().os() {
	Windows(_) => Bool.True
	_ => Bool.False
}

return_code : Cmd.ExitStatus, Bool -> I64
return_code = |status, windows| match status {
	Exited(code) if windows and code < 0 => code.to_i64() + 4294967296
	Exited(code) => code.to_i64()
	Signaled(number) => 0 - number.to_i64()
}

decode : List(U8) -> Str
decode = |bytes| Str.from_utf8_lossy(bytes).replace_each("\r\n", "\n").replace_each("\r", "\n")

process_error : Run.Command, [CmdErr(Cmd.Err), Interrupted] -> Str
process_error = |command, error| match error {
	CmdErr(cause) => Run.describe(CouldNotRun(command, cause))
	Interrupted => Run.describe(CommandInterrupted(command))
}

error_line! : Str => Try({}, Str)
error_line! = |message| Stderr.line!(message).map_err(describe_stderr)

describe_stderr : [StderrErr(IOErr), Interrupted] -> Str
describe_stderr = |error| match error {
	StderrErr(cause) => cause.to_str()
	Interrupted => Run.describe(OutputInterrupted)
}

path_error : [PathErr(IOErr, Path)] -> Str
path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## Return codes preserve Unix signals and unsigned Windows exceptions.
expect [return_code(Exited(7), Bool.False), return_code(Signaled(15), Bool.False), return_code(Exited(-1073741819), Bool.True)] == [7, -15, 3221225477]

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
import src/GraphicalObservatory
import src/ObservatoryCapture
import src/Run

Manifest : {
	examples : List(ExampleRuntime.Example),
	python : Str,
	verbose : Bool,
	timeout_seconds : F64,
}

Error : [PathError(IOErr, Path), InvalidManifest, InvalidTimeout, LaunchError(Run.Error), OutputError(Run.Error), StdoutError(IOErr), StderrError(IOErr), Interrupted]

usage = "usage: scripts/probe_graphical_observatory.roc run MANIFEST REPORT | inspect CAPTURE"

## Check a built example's hidden-window evidence with the held runtime
## manifest. The outer caller owns the staged executables and report file.
##
##     blueprint run probe-graphical-observatory -- run runtime.json findings.json
##     blueprint run probe-graphical-observatory -- inspect graphical-observatory.rrstats
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args|
	match args {
		[mode, manifest, report] if mode == "run" =>
			match run!(Path.from_os_str(manifest), Path.from_os_str(report)) {
				Ok({}) => Ok({})
				Err(error) => Run.fail!({ message: describe(error), code: 1 })
			}
		[mode, capture] if mode == "inspect" => {
			problems = capture_failures!(Path.from_os_str(capture))
			if problems.is_empty() {
				Run.say!("Graphical Observatory probe: ok").map_err(|_| Exit(1))
			} else {
				Run.fail!({ message: Str.join_with(problems.prepend("Graphical Observatory probe: FAILED"), "\n"), code: 1 })
			}
		}
		[help] if help == "--help" or help == "-h" => Run.say!(usage).map_err(|_| Exit(1))
		_ => Run.fail!({ message: usage, code: 2 })
	}

run! : Path, Path => Try({}, Error)
run! = |path, report| {
	text = path.read_utf8!() ? path_error
	manifest : Manifest
	manifest = Json.parse(text) ? |_| InvalidManifest
	host = match System.target!().os() {
		Linux(_) => "linux"
		Windows(_) => "windows"
		_ => "darwin"
	}
	display = Env.var!("DISPLAY").map_ok(OsStr.display) ?? ""
	wayland = Env.var!("WAYLAND_DISPLAY").map_ok(OsStr.display) ?? ""
	findings = match GraphicalObservatory.select(manifest.examples) {
		Ok(example) if ExampleRuntime.has_display(host, display, wayland) => probe!({ manifest, example, host })?
		_ => []
	}
	report.write_utf8!(Json.to_str(findings)).map_err(path_error)
}

probe! : { manifest : Manifest, example : ExampleRuntime.Example, host : Str } => Try(List(Str), Error)
probe! = |{ manifest, example, host }| {
	executable = Path.utf8(example.executable).absolute!() ? path_error
	directory = executable.parent() ? |_| PathError(NotADirectory, executable)
	capture = directory.join("graphical-observatory.rrstats")
	_ = Stdout.write!("\nRunning graphical Observatory probe... ") ? stdout_error
	command = ExampleRuntime.command(example, { interpreter: manifest.python, host }, GraphicalObservatory.args(example.name, capture.display()))
	nanos = (manifest.timeout_seconds * 1_000_000_000.0).ceiling_to_u64_try() ? |_| InvalidTimeout
	config = Cmd.new(OsStr.from_str(command.program)).args(command.args.map(OsStr.from_str))
		.cwd(Path.utf8(example.cwd)).stdin(Inherit).timeout(Duration.nanos(nanos)).output_limit(NoLimit)
	result = if (manifest.verbose) config.inherit_stdio().run!() else config.run!()
	findings = match result {
		Ok(output) => {
			actual = match output.status {
				Exited(code) if host == "windows" and code < 0 => code.to_i64() + 4_294_967_296
				Exited(code) => code.to_i64()
				Signaled(signal) => -signal.to_i64()
			}
			if actual == 0 {
				capture_failures!(capture)
			} else {
				if !manifest.verbose {
					show_failed_output!({ stdout_bytes: output.stdout_bytes, stderr_bytes: output.stderr_bytes })?
				}
				detail = outcome!(capture)
				["run graphical Observatory probe (exit ${actual.to_str()}; ${detail})"]
			}
		}
		Err(CmdErr(Cmd.Err.TimedOut(output))) => {
			if !manifest.verbose {
				show_failed_output!(output)?
			}
			seconds = manifest.timeout_seconds.to_str().drop_suffix(".0")
			["run graphical Observatory probe (timed out after ${seconds}s)"]
		}
		Err(CmdErr(cause)) => return Err(LaunchError(CouldNotRun(command, cause)))
		Err(Interrupted) => return Err(LaunchError(CommandInterrupted(command)))
	}
	_ = Run.say!(if (findings.is_empty()) "ok" else "FAILED") ? OutputError
	Ok(findings)
}

capture_failures! : Path => List(Str)
capture_failures! = |capture|
	match check_capture!(capture) {
		Ok(problems) => problems
		Err(Failed(reason)) => ["query graphical Observatory capture: ${reason.drop_prefix("invalid capture schema: ")}"]
	}

check_capture! : Path => Try(List(Str), ObservatoryCapture.Error)
check_capture! = |capture| {
	path = existing_capture!(capture)?
	pairs : List({ key : Str, value : Str })
	pairs = ObservatoryCapture.query_finalized!(path, "SELECT key,value FROM metadata", Json.parse)?
	metadata = pairs.fold(Dict.empty(), |values, row| values.insert(row.key, row.value))
	facts : List(GraphicalObservatory.Fact)
	facts = ObservatoryCapture.query_finalized!(
		path,
		"SELECT name,count(*) AS count FROM gpu_facts WHERE name IN ('render_callback','begin_drawing','host_draw_submission','end_drawing_including_presentation_and_pacing') GROUP BY name ORDER BY name",
		Json.parse,
	)?
	totals : List(GraphicalObservatory.RenderTotals)
	totals = ObservatoryCapture.query_finalized!(
		path,
		"SELECT (SELECT coalesce(sum(duration_ns),0) FROM callback_summaries WHERE phase=2) AS callbacks, (SELECT coalesce(sum(render_callback_ns),0) FROM cycles) AS cycles, (SELECT coalesce(sum(duration_ns),0) FROM gpu_facts WHERE name='render_callback') AS backend",
		Json.parse,
	)?
	Ok(GraphicalObservatory.check({ metadata, facts, totals: totals.first().map_err(|_| MissingTotals) }))
}

outcome! : Path => Str
outcome! = |capture|
	match read_outcome!(capture) {
		Ok(detail) => detail
		Err(Failed(reason)) => "capture query failed: ${reason.drop_prefix("invalid capture schema: ")}"
	}

read_outcome! : Path => Try(Str, ObservatoryCapture.Error)
read_outcome! = |capture| {
	path = existing_capture!(capture)?
	rows : List({ value : Str })
	rows = ObservatoryCapture.query_finalized!(path, "SELECT value FROM metadata WHERE key='application_outcome' LIMIT 1", Json.parse)?
	callbacks : List(GraphicalObservatory.CallbackError)
	callbacks = ObservatoryCapture.query_finalized!(path, "SELECT cycle,phase,outcome FROM callback_summaries WHERE outcome<>0 ORDER BY id", Json.parse)?
	application = rows.first().map_ok(|row| row.value).map_err(|_| MissingOutcome)
	Ok(GraphicalObservatory.failed_run(application, callbacks))
}

existing_capture! : Path => Try(Path, ObservatoryCapture.Error)
existing_capture! = |capture|
	match capture.canonicalize!() {
		Ok(path) => Ok(path)
		Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => Err(Failed("unable to open database file"))
		Err(PathErr(cause, path)) => Err(Failed("${path.display()}: ${cause.to_str()}"))
	}

show_failed_output! : { stdout_bytes : List(U8), stderr_bytes : List(U8) } => Try({}, Error)
show_failed_output! = |output| {
	Stdout.line!(Str.from_utf8_lossy(output.stdout_bytes)) ? stdout_error
	Stderr.line!(Str.from_utf8_lossy(output.stderr_bytes)) ? |error|
		match error {
			StderrErr(cause) => StderrError(cause)
			Interrupted => Interrupted
		}
	Ok({})
}

stdout_error = |error|
	match error {
		StdoutErr(cause) => StdoutError(cause)
		Interrupted => Interrupted
	}

path_error = |PathErr(cause, path)| PathError(cause, path)

describe : Error -> Str
describe = |error|
	match error {
		PathError(cause, path) => "${path.display()}: ${cause.to_str()}"
		InvalidManifest => "invalid graphical Observatory runtime manifest"
		InvalidTimeout => "invalid graphical Observatory timeout"
		LaunchError(cause) | OutputError(cause) => Run.describe(cause)
		StdoutError(cause) | StderrError(cause) => cause.to_str()
		Interrupted => "writing the graphical Observatory report was interrupted"
	}

#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.Monotonic
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.System
import src/DoomPerformance
import src/Run

usage = "usage: test_doom_performance.roc [--frames COUNT] [--skip-build]"

Options : { frames : U64, skip_build : Bool }

## Measure the local E1M1 executable, building it against the existing host unless requested otherwise.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	arguments = args.map(OsStr.display)
	user_args = if (arguments.first() == Ok("--")) arguments.drop_first(1) else arguments
	match parse(user_args, { frames: 120, skip_build: False }) {
		Ok(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Ok(Measure(options)) => match run!(options) {
			Ok(0) => Ok({})
			Ok(status) => Err(Exit(status))
			Err(message) => Run.fail!({ message: "error: ${message}", code: 1 })
		}
		Err(message) => Run.fail!({ message: "${usage}\nerror: ${message}", code: 2 })
	}
}

parse : List(Str), Options -> Try([Help, Measure(Options)], Str)
parse = |args, options|
	match args {
		[] => Ok(Measure(options))
		["--help", ..] | ["-h", ..] => Ok(Help)
		["--skip-build", .. as rest] => parse(rest, { ..options, skip_build: True })
		["--frames", value, .. as rest] => frames(value, rest, options)
		["--frames"] => Err("--frames requires a count")
		[arg, .. as rest] if arg.starts_with("--frames=") => frames(arg.drop_prefix("--frames="), rest, options)
		[arg, ..] => Err("unrecognized argument ${arg}")
	}

frames : Str, List(Str), Options -> Try([Help, Measure(Options)], Str)
frames = |text, rest, options| {
	count = U64.from_str(text) ? |_| "--frames must be an integer of at least 3"
	if count < 3 {
		return Err("--frames must be an integer of at least 3")
	}
	parse(rest, { ..options, frames: count })
}

run! : Options => Try(I32, Str)
run! = |options| {
	program = Env.program_name!() ? |_| "could not locate the performance script"
	script = Path.from_os_str(program).canonicalize!() ? describe_path
	scripts = script.parent() ? |_| "could not locate the scripts directory"
	root = scripts.parent() ? |_| "could not locate the repository root"
	app_dir = root.join("examples").join("roc-doom-e1m1")
	binary = app_dir.join(
		match System.target!().os() {
			Windows(_) => "main.exe"
			_ => "main"
		},
	)
	if !options.skip_build {
		roc = Env.var!("ROC") ?? OsStr.from_str("roc")
		build = Cmd.new(roc).args(["build", "main.roc", "--max-transitive-mb=512"]).cwd(app_dir).inherit_stdio().run!() ? describe_command
		code = exit_status(build.status)
		if code != 0 {
			return Ok(code)
		}
	}
	command = Cmd.new(binary.to_os_str()).args(["--host-headless", OsStr.from_str("--host-headless-frames=${options.frames.to_str()}")])
		.cwd(app_dir).env("ROC_RAY_ALLOC_STATS", "1").output_limit(NoLimit)
	start = Monotonic.now!()
	result = command.run!() ? describe_command
	elapsed = start.elapsed!().to_nanos()
	stderr = Str.from_utf8_lossy(result.stderr_bytes)
	code = exit_status(result.status)
	if code != 0 {
		Stderr.write!(stderr) ? |_| "could not write Doom diagnostics"
		return Ok(code)
	}
	measurement = DoomPerformance.measure(stderr, options.frames, elapsed)?
	Run.say!(DoomPerformance.report(measurement)) ? Run.describe
	DoomPerformance.check(measurement)?
	Ok(0)
}

exit_status : [Exited(I32), Signaled(I32)] -> I32
exit_status = |status| match status {
	Exited(code) => code
	Signaled(signal) => 128 + signal
}

describe_command : [CmdErr(Cmd.Err), Interrupted] -> Str
describe_command = |error| Str.inspect(error)

describe_path = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## The gate needs two startup rows and at least one later row for the idle measurement.
expect parse(["--frames=2"], { frames: 120, skip_build: False }) == Err("--frames must be an integer of at least 3")

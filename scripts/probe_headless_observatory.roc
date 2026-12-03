#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.Env
import cli.Monotonic
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import src/HeadlessObservatory
import src/ObservatoryCapture
import src/PlatformSource
import src/ReleaseDocs
import src/Run

usage = "usage: scripts/probe_headless_observatory.roc [--verbose] | --capture PATH [--abrupt-capture PATH]"

## Build the two headless probes with the existing local host and check their
## captures, recorder startup ordering and abrupt-stop durability.
##
##     blueprint run probe-headless-observatory
##     blueprint run probe-headless-observatory -- --capture probe.rrstats
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	arguments = args.map(OsStr.display)
	parsed = ReleaseDocs.options(arguments.keep_if(|item| item != "--verbose"), ["--capture", "--abrupt-capture"])
	match parsed {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(reason)) => Run.fail!({ message: "${usage}\nerror: ${reason}", code: 2 })
		Ok(options) =>
			match options.get("--capture") {
				Ok(path) => {
					complete = capture_failures!(Path.utf8(path))
					abrupt = match options.get("--abrupt-capture") {
						Ok(interrupted) => abrupt_failures!(Path.utf8(interrupted), True)
						Err(_) => []
					}
					report!(complete.concat(abrupt))
				}
				Err(_) =>
					if options.contains("--abrupt-capture") {
						Run.fail!({ message: "${usage}\nerror: --abrupt-capture requires --capture", code: 2 })
					} else {
						result = run_probes!(arguments.contains("--verbose"))
						match result {
							Ok(problems) => report!(problems)
							Err(reason) => report!([reason])
						}
					}
			}
	}
}

report! : List(Str) => Try({}, [Exit(I32)])
report! = |problems|
	if problems.is_empty() {
		Run.say!("Observatory capture probe: ok").map_err(|_| Exit(1))
	} else {
		Run.fail!({ message: Str.join_with(problems.prepend("Observatory capture probe: FAILED"), "\n"), code: 1 })
	}

capture_failures! : Path => List(Str)
capture_failures! = |path|
	match HeadlessObservatory.check!(path) {
		Ok(problems) => problems
		Err(Failed(reason)) => ["query Observatory capture: ${reason.drop_prefix("invalid capture schema: ")}"]
	}

abrupt_failures! : Path, Bool => List(Str)
abrupt_failures! = |path, observed_commit|
	match HeadlessObservatory.abrupt!(path, observed_commit) {
		Ok(problems) => problems
		Err(Failed(reason)) => ["reopen abrupt Observatory capture: ${reason.drop_prefix("invalid capture schema: ")}"]
	}

run_probes! : Bool => Try(List(Str), Str)
run_probes! = |verbose| {
	root = Path.canonicalize!(".") ? path_error
	Env.with_temp_dir!(
		|scratch| {
			settings = settings!(root, scratch, verbose)?
			complete = run_complete!(settings)?
			abrupt = run_abrupt!(settings)?
			Ok(complete.concat(abrupt))
		},
	).map_err(
		|error|
			match error {
				TempDirErr(cause) => "could not stage Observatory probes: ${cause.to_str()}"
				CallbackErr(reason) => reason
				CleanupErr(cause, path) => "could not clean Observatory scratch ${path.display()}: ${cause.to_str()}"
				CallbackAndCleanupErr(reason, cause, path) => "${reason}\ncould not clean Observatory scratch ${path.display()}: ${cause.to_str()}"
			},
	)
}

Settings : { root : Path, scratch : Path, timeout : Duration, build_opt : Str, verbose : Bool }

settings! : Path, Path, Bool => Try(Settings, Str)
settings! = |root, scratch, verbose| {
	interfaces : PlatformSource.Interfaces
	interfaces = match Env.var_str!("ROC_RAY_MACOS_INTERFACES_DIR") {
		Ok("") | Err(VarNotFound(_)) => FromTargets
		Ok(value) => Override(Path.utf8(value))
		Err(_) => return Err("ROC_RAY_MACOS_INTERFACES_DIR is not valid text")
	}
	PlatformSource.stage!({ root, destination: scratch.join("platform"), interfaces }) ? PlatformSource.describe
	timeout_text = environment!("ROC_RAY_TEST_TIMEOUT", "1200")?
	seconds = F64.from_str(timeout_text) ? |_| "ROC_RAY_TEST_TIMEOUT must be a positive number of seconds"
	ms = (seconds * 1000.0).to_u64_try() ? |_| "ROC_RAY_TEST_TIMEOUT must be a positive number of seconds"
	if ms == 0 {
		return Err("ROC_RAY_TEST_TIMEOUT must be a positive number of seconds")
	}
	build_opt = environment!("ROC_BUILD_OPT", "dev")?
	Ok({ root, scratch, timeout: Duration.millis(ms), build_opt, verbose })
}

environment! : Str, Str => Try(Str, Str)
environment! = |name, fallback|
	match Env.var_str!(OsStr.from_str(name)) {
		Ok(value) => Ok(value)
		Err(VarNotFound(_)) => Ok(fallback)
		Err(_) => Err("${name} is not valid text")
	}

build! : Settings, Str, Str => Try({ dir : Path, binary : Path }, Str)
build! = |settings, fixture, description| {
	dir = settings.scratch.join("tests").join(fixture)
	dir.create_all!() ? path_error
	input = settings.root.join("tests").join(fixture).join("main.roc")
	Path.copy!(input, dir.join("main.roc")) ? |CopyErr(details)| details.error.to_str()
	command = Cmd.new("roc").args(["build", OsStr.from_str("--opt=${settings.build_opt}"), "main.roc", "--max-transitive-mb=512"]).cwd(dir).timeout(settings.timeout)
	result = command.run!() ? |error| "${description}: ${Str.inspect(error)}"
	_ = show_output!(result, settings.verbose or result.status != Exited(0))
	if result.status != Exited(0) {
		return Err(description)
	}
	Ok({ dir, binary: dir.join("main") })
}

launch : { dir : Path, binary : Path }, U64, Path -> Cmd.Command
launch = |{ dir, binary }, frames, capture|
	Cmd.new(binary.to_os_str())
		.args(["--host-headless", OsStr.from_str("--host-headless-frames=${frames.to_str()}"), OsStr.from_str("--host-stats-output=${capture.display()}")])
		.cwd(dir)

run_complete! : Settings => Try(List(Str), Str)
run_complete! = |settings| {
	probe = build!(settings, "observatory", "build Observatory probe")?
	capture = probe.dir.join("probe.rrstats")
	command = launch(probe, 8, capture).timeout(settings.timeout)
	run = command.args(["--host-stats-detail=standard", "--host-stats-buffer-mib=1", "--host-stats-max-mib=16"]).run!() ? |error| "run Observatory probe: ${Str.inspect(error)}"
	_ = show_output!(run, settings.verbose or run.status != Exited(0))
	if run.status != Exited(0) {
		return Err("run Observatory probe")
	}
	if !settings.verbose and Str.from_utf8_lossy(run.stderr_bytes).contains("[roc-ray-alloc]") {
		return Err("Observatory enabled allocation metering printed unsolicited diagnostics")
	}
	sentinel = probe.dir.join("observatory-init-ran")
	if !(sentinel.is_file!() ? path_error) {
		return Err("Observatory probe init sentinel was not created")
	}
	sentinel.delete!() ? path_error
	refused = launch(probe, 8, probe.dir.join("missing-parent").join("capture.rrstats")).timeout(settings.timeout).run!() ? |error| "Observatory unwritable output probe: ${Str.inspect(error)}"
	if refused.status == Exited(0) or (sentinel.exists!() ? path_error) {
		return Err("Observatory unwritable output did not fail before init")
	}
	before = capture.read_bytes!() ? path_error
	occupied = command.arg("--host-stats-detail=standard").run!() ? |error| "Observatory existing output probe: ${Str.inspect(error)}"
	after = capture.read_bytes!() ? path_error
	if occupied.status == Exited(0) or before != after or (sentinel.exists!() ? path_error) {
		return Err("Observatory existing output was not refused before init")
	}
	_ = race!(launch(probe, 8, probe.dir.join("race.rrstats")).arg("--host-stats-detail=summary").timeout(settings.timeout))?
	Ok(capture_failures!(capture))
}

race! : Cmd.Command => Try({}, Str)
race! = |command| {
	first = command.stdout(Capture).stderr(Capture).spawn!() ? |error| "could not start the Observatory race: ${Str.inspect(error)}"
	second = command.stdout(Capture).stderr(Capture).spawn!() ? |error| "could not start the Observatory race: ${Str.inspect(error)}"
	left = first.wait!() ? |error| "could not wait for the Observatory race: ${Str.inspect(error)}"
	right = second.wait!() ? |error| "could not wait for the Observatory race: ${Str.inspect(error)}"
	codes = [exit_code(left), exit_code(right)]
	if codes.sort() == [0, 1] {
		Ok({})
	} else {
		Err("Observatory exclusive-create race returned [${Str.join_with(codes.map(I32.to_str), ", ")}]")
	}
}

exit_code : Cmd.Output -> I32
exit_code = |output|
	match output.status {
		Exited(code) => code
		Signaled(signal) => -signal
	}

run_abrupt! : Settings => Try(List(Str), Str)
run_abrupt! = |settings| {
	probe = build!(settings, "observatory_abrupt", "build abrupt Observatory probe")?
	capture = probe.dir.join("abrupt.rrstats")
	command = launch(probe, 1_000_000_000, capture).arg("--host-stats-detail=summary")
	child = command.stdout(Null).stderr(Null).timeout(Duration.seconds(15)).spawn!() ? |error| "could not start abrupt Observatory probe: ${Str.inspect(error)}"
	start = Monotonic.now!()
	var $committed = False
	while start.elapsed!().to_millis() < 10_000 {
		match child.poll!() {
			Ok(Running) => {}
			Ok(Finished(_)) => break
			Err(error) => return Err("could not poll abrupt Observatory probe: ${Str.inspect(error)}")
		}
		rows : Try(List({ count : I64 }), ObservatoryCapture.Error)
		rows = ObservatoryCapture.query_live!(capture, "SELECT count(*) AS count FROM cycles", Json.parse)
		match rows {
			Ok([{ count }, ..]) if count > 0 => {
				$committed = True
				break
			}
			_ => {
				Duration.millis(10).sleep!() ? |_| "interrupted waiting for an Observatory commit"
			}
		}
	}
	child.kill!() ? |error| "could not stop abrupt Observatory probe: ${Str.inspect(error)}"
	_ = child.wait!() ? |error| "could not wait for abrupt Observatory probe: ${Str.inspect(error)}"
	Ok(abrupt_failures!(capture, $committed))
}

show_output! : Cmd.Output, Bool => {}
show_output! = |output, show| {
	if show {
		_ = Stdout.write!(Str.from_utf8_lossy(output.stdout_bytes))
		_ = Stderr.write!(Str.from_utf8_lossy(output.stderr_bytes))
	}
	{}
}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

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
import src/ApiDocsRepr
import src/IntegrationProbe
import src/ObservatoryPrivacy
import src/Run

Entry : { name : Str, source : Str }

Staged : { name : Str, directory : Str, filename : Str }

Settings : { root : Path, compiler : OsStr, opt : Str, duration : Duration, verbose : Bool }

Invocation : { cwd : Path, program : OsStr, label : Str, args : List(Str), duration : Duration }

Outcome : { code : I32, stdout : Str, stderr : Str }

## The parent serves packages and owns the staging directory and signal cleanup.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	result = match args {
		[mode, root, .. as names] if mode == "plan" => {
			entries = stage_plan!(Path.from_os_str(root), names.map(OsStr.display)) ? |reason| err!(reason)
			Run.say!(Json.to_str(entries)).map_err(|_| Exit(1))?
			return Ok({})
		}
		[mode, root, manifest, compiler, opt, timeout, trace] if mode == "run" and (trace == "verbose" or trace == "quiet") => {
			duration = timeout_arg(timeout.display()) ? |reason| err!(reason)
			settings = { root: Path.from_os_str(root), compiler, opt: opt.display(), duration, verbose: trace == "verbose" }
			run!(settings, Path.from_os_str(manifest))
		}
		_ => return Run.fail!({ message: "usage: test_integration_probes.roc plan ROOT [PROBE ...] | run ROOT STAGED_JSON COMPILER OPT TIMEOUT_SECS quiet|verbose", code: 2 })
	}
	match result {
		Ok([]) => Ok({})
		Ok(failures) => {
			for line in failures {
				Run.say!("  - ${line}").map_err(|_| Exit(1))?
			}
			Err(Exit(1))
		}
		Err(reason) => Run.fail!({ message: reason, code: 1 })
	}
}

err! : Str => [Exit(I32)]
err! = |reason| {
	_ = Run.fail!({ message: reason, code: 1 })
	Exit(1)
}

stage_plan! : Path, List(Str) => Try(List(Entry), Str)
stage_plan! = |root, requested| {
	probes = IntegrationProbe.select(requested)?
	var $entries = []
	for probe in probes {
		name = IntegrationProbe.plan(probe).name
		source = root.join("tests/${name}/main.roc")
		if source.is_file!() ? path_error {
			$entries = $entries.append({ name, source: source.display() })
		} else if probe == Capabilities or requested.contains(name) {
			return Err("integration probe is missing: ${source.display()}")
		}
	}
	Ok($entries)
}

run! : Settings, Path => Try(List(Str), Str)
run! = |settings, manifest| {
	text = manifest.read_utf8!() ? path_error
	staged : List(Staged)
	staged = Json.parse(text) ? |_| "invalid staged integration manifest"
	is_windows = match System.target!().os() {
		Windows(_) => True
		_ => False
	}
	var $failed = []
	for item in staged {
		probes = IntegrationProbe.select([item.name])?
		probe = probes.first() ? |_| "missing staged integration probe: ${item.name}"
		plan = IntegrationProbe.plan(probe)
		stage = Path.utf8(item.directory)
		executable = stage.join(if (is_windows) "main.exe" else "main").to_os_str()
		Stdout.write!("\nRunning ${plan.heading}... ") ? stdout_error
		build = {
			cwd: stage,
			program: settings.compiler,
			label: "build ${plan.label} probe",
			duration: settings.duration,
			args: ["build", "--opt=${settings.opt}", item.filename, "--max-transitive-mb=512"],
		}
		built = checked_run!(build, settings.verbose)?
		if !built {
			$failed = $failed.append(build.label)
			Run.say!("FAILED") ? Run.describe
		} else {
			result = run_cases!(settings, plan, stage, executable)?
			Path.from_os_str(executable).delete!() ? path_error
			Run.say!(if (result.is_empty()) "ok" else "FAILED") ? Run.describe
			$failed = $failed.concat(result)
		}
	}
	Ok($failed)
}

run_cases! : Settings, IntegrationProbe.Plan, Path, OsStr => Try(List(Str), Str)
run_cases! = |settings, plan, stage, executable| {
	command = { cwd: stage, program: executable, duration: settings.duration, label: "run ${plan.label} probe", args: [] }
	match plan.lane {
		Single({ cwd, frames, extra }) => {
			directory = if (cwd == Checkout) settings.root else stage
			check!({ ..command, cwd: directory, args: IntegrationProbe.headless(frames, extra) }, settings.verbose)
		}
		DesignatedFiles => {
			file = stage.join("dropped.txt")
			file.write_utf8!("dropped contents") ? path_error
			dropped = file.canonicalize!() ? path_error
			stage.join("named.txt").write_utf8!("named contents") ? path_error
			outcome = check!({ ..command, args: IntegrationProbe.headless(200, ["--host-drops=2:${dropped.display()}", "named.txt"]) }, settings.verbose)?
			Ok(if (outcome.is_empty()) [] else ["designation probe"])
		}
		Datagrams => {
			round_trip = check!({ ..command, label: "run udp probe (round trip)", args: IntegrationProbe.headless(300, []) }, settings.verbose)?
			deadline = check!({ ..command, label: "run udp probe (timeout)", args: IntegrationProbe.headless(300, ["--udp-expect-timeout"]) }, settings.verbose)?
			Ok(round_trip.concat(deadline))
		}
		TcpStreams => {
			round_trip = check!({ ..command, label: "run tcp probe (round trip)", args: IntegrationProbe.headless(300, []) }, settings.verbose)?
			deadline = check!({ ..command, label: "run tcp probe (timeout)", args: IntegrationProbe.headless(300, ["--tcp-expect-timeout"]) }, settings.verbose)?
			Ok(round_trip.concat(deadline))
		}
		Privacy({ frames, name, sentinel }) => {
			capture = stage.join("${name}-privacy.rrstats")
			args = IntegrationProbe.headless(frames, ["--host-stats-output=${capture.display()}", "--host-stats-detail=full"])
			failed = check!({ ..command, args }, settings.verbose)?
			if !failed.is_empty() {
				return Ok(failed)
			}
			leaks = ObservatoryPrivacy.leaks!(capture, [sentinel.to_utf8()]) ? |Failed(reason)| reason
			Ok(if (leaks.is_empty()) [] else ["${name} privacy leak: ${repr_list(leaks)}"])
		}
		CapabilityCases => capabilities!(command)
		CloseCases => close_requests!(command)
	}
}

capabilities! : Invocation => Try(List(Str), Str)
capabilities! = |command| {
	scoped = capability_case!(command, "scoped", "--probe=scoped")?
	var $errors = []
	if scoped.code != 0 {
		$errors = $errors.append("capability probe scoped: exit ${scoped.code.to_str()} ${scoped.stderr}")
	}
	if !scoped.stdout.contains("OWN_STDOUT_WRITTEN") {
		$errors = $errors.append("capability probe scoped: standard output was not written without a declaration")
	}
	sandbox = command.cwd.join("scoped")
	stub = follows_existing!(sandbox.join("stub.txt"))?
	declared = follows_existing!(sandbox.join("task.txt"))?
	if stub or !declared {
		$errors = $errors.append("capability probe scoped: a stub wrote, or a declared task write did not")
	}
	if follows_existing!(Path.utf8("/tmp/roc-ray-caps-must-not-exist.txt"))? {
		$errors = $errors.append("capability probe scoped: an out-of-scope write reached the disk")
	}
	for (facility, expected) in IntegrationProbe.undeclared {
		name = "undeclared-${facility}"
		seen = capability_case!(command, name, "--probe=${name}")?
		if seen.code == 0 or !expected.all(|marker| seen.stderr.contains(marker)) {
			$errors = $errors.append("capability probe undeclared ${facility}: expected a failure naming ${repr_list(expected)}, got exit ${seen.code.to_str()}: ${tail(seen.stderr)}")
		}
	}
	for (name, expected) in IntegrationProbe.startup_refusals {
		seen = capability_case!(command, name, "--probe=${name}")?
		if seen.code != 1 or !seen.stderr.contains(expected) or seen.stdout.contains("CAPABILITY_PROBE_INIT") {
			$errors = $errors.append("capability probe ${name}: startup was not refused: ${seen.code.to_str()} ${tail(seen.stderr)}")
		}
	}
	init_error = capability_case!(command, "init-error", "--probe=init-error")?
	if init_error.code == 0 or !init_error.stderr.contains("init! returned an error") or !init_error.stderr.contains("init failed on purpose") {
		$errors = $errors.append("capability probe init-error: the error was not reported: ${init_error.code.to_str()} ${tail(init_error.stderr)}")
	}
	crashed = capability_case!(command, "crash", "--probe-crash")?
	if crashed.code != 1 or !Str.concat(crashed.stdout, crashed.stderr).contains("CRASH_PAYLOAD_VISIBLE") {
		$errors = $errors.append("capability probe crash: the failure or its payload was lost")
	}
	Ok($errors)
}

capability_case! : Invocation, Str, Str => Try(Outcome, Str)
capability_case! = |command, name, argument| {
	cwd = command.cwd.join(name)
	cwd.create_dir!() ? path_error
	observe!({ ..command, cwd, label: "capability probe ${name}", duration: Duration.seconds(60), args: IntegrationProbe.headless(200, [argument]) })
}

close_requests! : Invocation => Try(List(Str), Str)
close_requests! = |invocation| {
	command = { ..invocation, duration: Duration.seconds(60) }
	var $errors = []
	pressed = observe!({ ..command, args: IntegrationProbe.headless(200, ["--host-close=3", "--mode=exit"]) })?
	pressed_cycles = cycle_lines(pressed.stdout)
	if pressed.code != 0 or pressed_cycles != ["cycle 0", "cycle 1", "cycle 2"] {
		$errors = $errors.append("close request probe exit: expected cycles 0-2 and exit 0, got exit ${pressed.code.to_str()}, ${repr_list(pressed_cycles)}: ${tail(pressed.stderr)}")
	}
	delivered = observe!({ ..command, args: IntegrationProbe.headless(200, ["--host-close=3,5", "--mode=deliver", "--host-keys=1:S", "--host-text=2:abc"]) })?
	if delivered.code != 0 {
		$errors = $errors.append("close request probe deliver: exit ${delivered.code.to_str()}: ${tail(delivered.stderr)}")
	}
	lines = lines_without_terminator(delivered.stdout)
	if !lines.contains("key S") or !lines.contains("text 3") {
		$errors = $errors.append("close request probe: a headless run ignored --host-keys or --host-text: ${repr_list(lines.take_first(12))}")
	}
	escape = observe!({ ..command, args: IntegrationProbe.headless(200, ["--mode=deliver", "--host-keys=2:ESCAPE~"]) })?
	escape_cycles = cycle_lines(escape.stdout)
	if escape.code != 0 or escape_cycles != ["cycle 0", "cycle 1"] {
		$errors = $errors.append("close request probe escape: expected the exit key to end a Deliver app before cycle 2, got exit ${escape.code.to_str()}, ${repr_list(escape_cycles.take_last(3))}: ${tail(escape.stderr)}")
	}
	malformed = observe!({ ..command, args: ["--host-headless", "--host-close=soon"] })?
	if malformed.code != 2 or !malformed.stderr.contains("--host-close") {
		$errors = $errors.append("close request probe: a malformed --host-close was not refused: ${malformed.code.to_str()}")
	}
	Ok($errors)
}

check! : Invocation, Bool => Try(List(Str), Str)
check! = |command, verbose| {
	ok = checked_run!(command, verbose)?
	Ok(if (ok) [] else [command.label])
}

checked_run! : Invocation, Bool => Try(Bool, Str)
checked_run! = |command, verbose| {
	if verbose {
		Run.say!("  Running: ${show(command)} (in ${command.cwd.display()})") ? Run.describe
	}
	child = Cmd.new(command.program).args(command.args.map(OsStr.from_str)).cwd(command.cwd).stdin(Inherit)
		.timeout(command.duration).output_limit(NoLimit)
	result = if (verbose) child.inherit_stdio().run!() else child.run!()
	match result {
		Ok(output) => {
			success = output.status == Exited(0)
			if !success {
				reason = match output.status {
					Exited(code) => "exited with code ${code.to_str()}"
					Signaled(signal) => "terminated by signal ${signal.to_str()}"
				}
				Run.say!("\n${command.label} ${reason}") ? Run.describe
				if !verbose {
					partial!({ stdout_bytes: output.stdout_bytes, stderr_bytes: output.stderr_bytes })?
				}
			}
			Ok(success)
		}
		Err(CmdErr(Cmd.Err.TimedOut(output))) => {
			Run.say!("\n${timeout_message(command)}") ? Run.describe
			partial!(output)?
			Ok(False)
		}
		Err(CmdErr(cause)) => Err(cause.to_str())
		Err(Interrupted) => Err("${command.label} was interrupted")
	}
}

observe! : Invocation => Try(Outcome, Str)
observe! = |command| {
	child = Cmd.new(command.program).args(command.args.map(OsStr.from_str)).cwd(command.cwd).stdin(Inherit)
		.timeout(command.duration).output_limit(NoLimit).run!()
	match child {
		Ok(output) => {
			code = match output.status {
				Exited(value) => value
				Signaled(signal) => 0 - signal
			}
			Ok({ code, stdout: normalize(output.stdout_bytes), stderr: normalize(output.stderr_bytes) })
		}
		Err(CmdErr(Cmd.Err.TimedOut(output))) => {
			partial!(output)?
			Err(timeout_message(command))
		}
		Err(CmdErr(cause)) => Err(cause.to_str())
		Err(Interrupted) => Err("${command.label} was interrupted")
	}
}

partial! : Cmd.PartialOutput => Try({}, Str)
partial! = |{ stdout_bytes, stderr_bytes }| {
	if !stdout_bytes.is_empty() {
		Run.say!(normalize(stdout_bytes)) ? Run.describe
	}
	if !stderr_bytes.is_empty() {
		Stderr.line!(normalize(stderr_bytes)) ? |error| match error {
			StderrErr(cause) => cause.to_str()
			Interrupted => Run.describe(OutputInterrupted)
		}
	}
	Ok({})
}

timeout_arg : Str -> Try(Duration, Str)
timeout_arg = |value| {
	seconds = F64.from_str(value) ? |_| "invalid ROC_RAY_TEST_TIMEOUT: ${value}"
	nanos = (seconds * 1000000000).ceiling_to_u64_try() ? |_| "invalid ROC_RAY_TEST_TIMEOUT: ${value}"
	Ok(Duration.nanos(nanos))
}

timeout_message : Invocation -> Str
timeout_message = |command| {
	seconds = (command.duration.to_nanos().to_f64() / 1000000000).round_to_u64_try() ?? 0
	"${command.label}: timed out after ${seconds.to_str()}s: ${show(command)}"
}

show : Invocation -> Str
show = |{ program, args, .. }| Run.show({ program: program.display(), args })

follows_existing! : Path => Try(Bool, Str)
follows_existing! = |path|
	match path.canonicalize!() {
		Ok(_) => Ok(True)
		Err(PathErr(NotFound, _)) => Ok(False)
		Err(error) => Err(path_error(error))
	}

normalize : List(U8) -> Str
normalize = |bytes| Str.from_utf8_lossy(bytes).replace_each("\r\n", "\n").replace_each("\r", "\n")

cycle_lines : Str -> List(Str)
cycle_lines = |text| lines_without_terminator(text).keep_if(|line| line.starts_with("cycle "))

lines_without_terminator : Str -> List(Str)
lines_without_terminator = |text| if (text.is_empty()) [] else text.drop_suffix("\n").split_on("\n")

tail : Str -> Str
tail = |text| Str.from_utf8_lossy(text.to_utf8().take_last(400))

repr_list : List(Str) -> Str
repr_list = |values| {
	ranges = ApiDocsRepr.nonprinting({})
	quoted = values.map(|text| ApiDocsRepr.prefix(ranges, { text, limit: text.to_utf8().len() }))
	"[${Str.join_with(quoted, ", ")}]"
}

stdout_error : [StdoutErr(IOErr), Interrupted] -> Str
stdout_error = |error| match error {
	StdoutErr(cause) => Run.describe(OutputFailed(cause))
	Interrupted => Run.describe(OutputInterrupted)
}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## Scripted input reports do not count as delivered cycles.
expect cycle_lines("cycle 0\nkey S\ncycle 1\ntext 3\n") == ["cycle 0", "cycle 1"]

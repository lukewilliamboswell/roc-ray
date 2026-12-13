app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Stdout
import rr.Assets
import rr.Capture
import rr.Files
import rr.Permission
import rr.Task
import rr.Tcp

## Declared permissions, probed from one app.
##
## The probe mode comes from argv, and so does the declaration set, through
## `init_for_args`: the same binary runs once with narrow declarations and
## once per facility with none, so the driver can tell a runtime refusal from
## a programmer error.
##
## - `--probe=scoped`: narrow declarations. Everything in scope succeeds or
##   fails for its own reasons; everything out of scope is `PermissionDenied`;
##   a path whose shape is refused is `PathInvalid`, whatever it would reach;
##   the app's own resources need no declaration.
## - `--probe=undeclared-FACILITY`: no declarations. The one effect named must
##   stop the app with a message naming the declaration to add.
## - `--probe=invalid-directory`, `--probe=escaping-output`: a malformed
##   config, which must stop startup before `init!` runs.
## - `--probe-crash`: a crash, whose payload is ordinary standard error.
Model : { work : Files.Dir }

Msg : [Checked(Bool)]

Verdict : [Passed, WrongResult, TimedOut]

## Encodes the verdict for the external probe runner.
exit_code : Verdict -> I64
exit_code = |verdict|
	match verdict {
		Passed => 0
		WrongResult => 3
		TimedOut => 4
	}

program = { init!, update!, render! }

declared_origin = "http://127.0.0.1:9"

declared_variable = "ROC_RAY_PROBE_DECLARED"

mode : List(Str) -> Str
mode = |args| {
	var $found = ""
	for arg in args {
		if Str.starts_with(arg, "--probe=") {
			$found = Str.drop_prefix(arg, "--probe=")
		}
	}
	$found
}

config : List(Str) -> App.Config
config = |args|
	match mode(args) {
		"scoped" =>
			{
				permissions: [
					HttpOrigin(declared_origin),
					UdpBind(40000),
					TcpListen(40010),
					TcpConnect({ host: "127.0.0.1", port: 40011 }),
					Command("git"),
					EnvVar(declared_variable),
					WorkingDirectory(ReadWrite),
				],
			}

		"invalid-directory" => { permissions: [Directory({ path: "../outside", mode: ReadOnly })] }
		"escaping-output" => { output_dir: "../outside" }
		"invalid-size" => { size: { width: 0, height: -5 } }
		_ => {}
	}

check_recording! : Capture.Writer => Try({}, [Failed(Str)])
check_recording! = |capture| {
	recording = Capture.recording({ path: "recording.gif" }) ?? crash "capabilities: invalid fixed recording properties"
	if capture.start!(recording) != Ok({}) {
		return Err(Failed("capture did not start"))
	}
	if capture.start!(recording) != Err(AlreadyRecording) {
		return Err(Failed("capture did not refuse a duplicate start"))
	}
	if capture.stop!() != Ok({}) {
		return Err(Failed("capture did not stop the original recording"))
	}
	if capture.stop!() != Err(NotRecording) {
		return Err(Failed("capture did not report that the recording had already stopped"))
	}
	Ok({})
}

denied : Try(a, [PermissionDenied, ..]) -> Bool
denied = |result| match result {
	Err(PermissionDenied) => Bool.True
	_ => Bool.False
}

## A path refused for its shape: `PathInvalid`, and never `PermissionDenied`,
## which would send the reader looking for a declaration to add.
invalid : Try(a, [PathInvalid, ..]) -> Bool
invalid = |result| match result {
	Err(PathInvalid) => Bool.True
	_ => Bool.False
}

init! : App.Init(Model, [Failed(Str), InitReportFailed(Stdout.WriteError)])
init! = App.init_for_args(
	config,
	|io| {
		match io.stdout().line!("CAPABILITY_PROBE_INIT") {
			Ok({}) => {}
			Err(error) => return Err(InitReportFailed(error))
		}
		args = io.read_args!()
		if args.contains("--probe-crash") {
			crash "CRASH_PAYLOAD_VISIBLE"
		}
		if !denied(Files.Dir.stub.write_text!({ path: "stub.txt", contents: "must never be written" })) {
			return Err(Failed("a stub handle wrote a file"))
		}
		if !denied(Tcp.Listener.stub.close!()) or !denied(Tcp.Connection.stub.read!({})) {
			return Err(Failed("a stub TCP handle was admitted"))
		}
		match mode(args) {
			"scoped" => scoped!(io)
			"undeclared-http" => undeclared!(denied(io.http().get_utf8!("http://127.0.0.1:1/")))
			"undeclared-udp" => undeclared!(denied(io.udp().bind!({ ip: "127.0.0.1", port: 0 })))
			"undeclared-tcp" => undeclared!(denied(io.tcp().listen!({ ip: "127.0.0.1", port: 0 })))
			"undeclared-command" => undeclared!(denied(io.commands().run!({ program: "roc-ray-caps-command-must-not-run" })))
			"undeclared-env" => undeclared!(denied(io.environment().read!("PATH")))
			"undeclared-clipboard-read" => undeclared!(denied(io.clipboard().read_text!()))
			"undeclared-clipboard-write" => undeclared!(denied(io.clipboard().set_text!("must never reach the clipboard")))
			"undeclared-files" => undeclared!(denied(io.files().open_working_directory_read!()))
			"init-error" => Err(Failed("init failed on purpose"))
			"undeclared-app-id" => undeclared!(denied(io.files().open_app_data!()))
			other => Err(Failed("unknown probe mode: ${other}"))
		}
	},
)

## An undeclared use stops the app inside the effect, so reaching here at all
## is the failure.
undeclared! : Bool => Try(Model, [Failed(Str)])
undeclared! = |_| Err(Failed("an undeclared effect returned instead of stopping the app"))

scoped! : App.Io => Try(Model, [Failed(Str)])
scoped! = |io| {
	# The app's own resources: no declaration, never refused.
	bundle = io.files().open_beside_executable!() ? |_| Failed("the bundle beside the executable did not open")
	own =
		io.stdout().line!("OWN_STDOUT_WRITTEN") == Ok({})
			and !denied(io.sqlite().open_memory!({}))
			and !denied(Assets.open!(bundle, IgnoreManifest))
	if !own {
		return Err(Failed("an app-scoped effect was refused"))
	}
	check_recording!(io.capture())?
	work = io.files().open_working_directory!() ? |_| Failed("the declared working directory did not open")
	# Declared facilities, targets outside their scopes: refused, nothing done.
	outside =
		denied(io.http().get_utf8!("http://127.0.0.1:1/"))
			and denied(io.udp().bind!({ ip: "127.0.0.1", port: 40001 }))
			and denied(io.tcp().listen!({ ip: "127.0.0.1", port: 40012 }))
			and denied(io.tcp().connect!({ host: "127.0.0.1", port: 40012 }))
			and denied(io.tcp().connect!({ host: "example.com", port: 40011 }))
			and denied(io.commands().run!({ program: "roc-ray-caps-command-must-not-run" }))
			and denied(io.environment().read!("PATH"))
			and denied(io.files().open_dir_read!("/etc"))
	if !outside {
		return Err(Failed("an out-of-scope effect was admitted"))
	}
	# A path whose shape is refused is `PathInvalid`, wherever it would lead:
	# a parent component, an absolute path given to a handle, and a declared
	# directory that climbs out with `..`.
	shapes =
		invalid(Files.RelativePath.from_str("../outside.txt"))
			and invalid(Files.RelativePath.from_str("/tmp/roc-ray-caps-must-not-exist.txt"))
			and invalid(io.files().open_dir_read!("../outside"))
	if !shapes {
		return Err(Failed("a refused path shape was not PathInvalid"))
	}
	# Inside the scopes: not refused, whatever else happens.
	inside =
		!denied(io.environment().read!(declared_variable))
			and !denied(io.udp().bind!({ ip: "127.0.0.1", port: 40000 }))
			and !denied(io.tcp().listen!({ ip: "127.0.0.1", port: 40010 }))
	if !inside {
		return Err(Failed("an in-scope effect was refused"))
	}
	Ok({ work: work })
}

check! : Files.Dir => Msg
check! = |files| {
	result = files.write_text!({ path: "task.txt", contents: "task authority" })
	Checked(result == Ok({}) and files.read_text!("task.txt") == Ok("task authority"))
}

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	if input.time.cycle_count == 0 {
		files = model.work
		Task.spawn!(input, || check!(files))
	}
	match verdict({ messages: input.messages, cycle: input.time.cycle_count }) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok(model)
	}
}

## Judges the task's reply and the deadline for receiving it.
verdict : { messages : List(Msg), cycle : U64 } -> Try(Verdict, [Pending])
verdict = |{ messages, cycle }|
	match messages.first() {
		Ok(Checked(passed)) => Ok(if (passed) Passed else WrongResult)
		Err(_) => if (cycle > 120) Ok(TimedOut) else Err(Pending)
	}

## The task's complete result passes.
expect verdict({ messages: [Checked(Bool.True)], cycle: 1 }) == Ok(Passed)

## An incorrect task result fails.
expect verdict({ messages: [Checked(Bool.False)], cycle: 1 }) == Ok(WrongResult)

## Reaching the deadline without a reply times out.
expect verdict({ messages: [], cycle: 120 + 1 }) == Ok(TimedOut)

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})

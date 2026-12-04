app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Task

## What the window's close button and the exit key do, under each
## `CloseRequest`.
##
## The driver scripts the close button with `--host-close` and keys with
## `--host-keys`, and picks the mode with an argument the config reads. The
## app prints `cycle N` for every cycle `update!` sees, `key S` for a scripted
## S, and `text N` for N typed codepoints, so the driver can tell where a run
## ended and what reached it.
##
## - `--mode=exit`, with `--host-close=3`: the default. The host ends the app
##   before cycle 3's `update!`, so the app never sees a request. A task it
##   started is cancelled rather than waited for. Reaching cycle 3, or seeing
##   a request, exits 3.
## - `--mode=deliver`, with `--host-close=3,5`: the window stays open. The
##   first request is noted and ignored, and the app carries on. The second
##   starts a save on a task, and the app exits 0 when the save's message
##   arrives -- provided each request was reported on exactly its own cycle.
##   A wrong report exits 3; a save that never answers exits 4.
## - `--mode=deliver` with `--host-keys=2:ESCAPE~` and no close request: the
##   exit key still ends the app directly, before cycle 2's `update!`, even
##   though the close button is delivered.
Mode : [ExitOnClose, DeliverClose]

Model : { mode : Mode, requests : List(U64) }

Msg : [Saved(U64), Forever]

Decision : [Wait, Save, Finish(Verdict)]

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

mode_of : List(Str) -> Mode
mode_of = |args| {
	var $mode = ExitOnClose
	for arg in args {
		if arg.starts_with("--mode=") {
			$mode = if (arg == "--mode=deliver") DeliverClose else ExitOnClose
		}
	}
	$mode
}

config : List(Str) -> App.Config
config = |args|
	match mode_of(args) {
		DeliverClose => { title: "close request", close_request: Deliver }
		ExitOnClose => { title: "close request" }
	}

## With no mode argument, the host acts on window close.
expect mode_of([]) == ExitOnClose

## The last mode argument takes precedence.
expect mode_of(["--mode=exit", "--mode=deliver"]) == DeliverClose

init! : App.Init(Model, [])
init! = App.init_for_args(config, |io| Ok({ mode: mode_of(io.read_args!()), requests: [] }))

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	cycle = input.time.cycle_count
	out = io.stdout()
	out.line!("cycle ${cycle.to_str()}") ? |_| Exit(exit_code(WrongResult))
	if input.devices.is_key_pressed(KeyS) {
		out.line!("key S") ? |_| Exit(exit_code(WrongResult))
	}
	typed = input.devices.text_input.count_utf8_bytes()
	if typed > 0 {
		out.line!("text ${typed.to_str()}") ? |_| Exit(exit_code(WrongResult))
	}
	requested = input.window.close_requested == Requested
	requests = if (requested) model.requests.append(cycle) else model.requests
	if model.mode == ExitOnClose and cycle == 0 {
		# Never answers: the host must cancel it at shutdown.
		Task.spawn!(
			input,
			|| {
				Task.sleep!(60_000)
				Forever
			},
		)
	}

	match decision(model.mode, { cycle, requests, requested, messages: input.messages }) {
		Wait => Ok({ ..model, requests })
		Save => {
			Task.spawn!(
				input,
				|| {
					Task.sleep!(50)
					Saved(cycle)
				},
			)
			Ok({ ..model, requests })
		}
		Finish(result) => Err(Exit(exit_code(result)))
	}
}

## Judges the close policy and schedules the save only on the second request.
decision : Mode, { cycle : U64, requests : List(U64), requested : Bool, messages : List(Msg) } -> Decision
decision = |mode, { cycle, requests, requested, messages }|
	match mode {
		ExitOnClose => if (cycle >= 3 or requested) Finish(WrongResult) else Wait
		DeliverClose =>
			if messages.any(|message| message == Saved(5)) {
				Finish(if (requests == [3, 5] and cycle > 5) Passed else WrongResult)
			} else if requested and requests == [3, 5] {
				Save
			} else if cycle > 150 {
				Finish(TimedOut)
			} else {
				Wait
			}
	}

## The default host policy closes before the app sees cycle three.
expect decision(ExitOnClose, { cycle: 3, requests: [], requested: Bool.False, messages: [] }) == Finish(WrongResult)

## The first delivered request allows the app to continue.
expect decision(DeliverClose, { cycle: 3, requests: [3], requested: Bool.True, messages: [] }) == Wait

## The second delivered request starts the save.
expect decision(DeliverClose, { cycle: 5, requests: [3, 5], requested: Bool.True, messages: [] }) == Save

## A save reply on a later cycle passes when both requests arrived on time.
expect decision(DeliverClose, { cycle: 6, requests: [3, 5], requested: Bool.False, messages: [Saved(5)] }) == Finish(Passed)

## A save reported on the same cycle fails the parking assertion.
expect decision(DeliverClose, { cycle: 5, requests: [3, 5], requested: Bool.True, messages: [Saved(5)] }) == Finish(WrongResult)

## A missing save reply times out.
expect decision(DeliverClose, { cycle: 151, requests: [3, 5], requested: Bool.False, messages: [] }) == Finish(TimedOut)

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})

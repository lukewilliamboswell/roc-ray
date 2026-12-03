app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Devices
import rr.Keys

## Does a scripted keyboard reach the app as ordinary keyboard input?
##
## A headless run only asserts an exit code, so an app whose scripted keys never
## arrive still passes the suite. This probe asserts on the values themselves.
## It installs a source on one cycle and checks what the next cycle was handed:
## exactly one `is_key_pressed` for a newly held key, a plain `is_key_down` while it
## stays held, `is_key_released` when the script lets go, and queued UTF-8 text
## delivered on one cycle and gone from the next.
##
## The one-cycle lag is the property, not an accident. The host samples input at
## the top of a cycle, so a source installed during `update!` is what the *next*
## cycle sees, exactly as `Mouse.set_source!` places the pointer.
##
## Exit codes: 0 every property held, 3 one did not, 4 the script never
## finished.
Model : { outcome : Outcome }

Outcome : [Pending, Passed, FailedWith(Str)]

Msg : []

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

## Cycles needed to observe key release and both text capacities.
scripted_cycles : U64
scripted_cycles = 5

## Typed text includes one-, two-, three-, and four-byte scalars.
typed : Str
typed = "INPUT_PAYLOAD_SECRET_178¢€🎮"

init! : App.Init(Model, [])
init! = App.init({ title: "virtual keys" }, |_io| Ok({ outcome: Pending }))

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, program_input, _io| {
	input = program_input.devices
	cycle = program_input.time.cycle_count

	outcome = check_cycle({ cycle, devices: input })

	script!(cycle)

	match verdict(outcome, cycle) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok({ ..model, outcome })
	}
}

## Converts a completed check or an expired deadline into the probe verdict.
verdict : Outcome, U64 -> Try(Verdict, [Pending])
verdict = |outcome, cycle|
	match outcome {
		Passed => Ok(Passed)
		FailedWith(_) => Ok(WrongResult)
		Pending => if (cycle >= scripted_cycles) Ok(TimedOut) else Err(Pending)
	}

## A verified outcome passes even on the last cycle.
expect verdict(Passed, 1) == Ok(Passed)

## A failed assertion returns the wrong-result verdict.
expect verdict(FailedWith("unexpected result"), 1) == Ok(WrongResult)

## An unresolved outcome times out past its deadline.
expect verdict(Pending, scripted_cycles) == Ok(TimedOut)

## Checks the current sample and marks the final scripted cycle complete.
check_cycle : { cycle : U64, devices : Devices.Snapshot } -> Outcome
check_cycle = |{ cycle, devices }|
	match check(cycle, devices) {
		Ok({}) => if (cycle + 1 >= scripted_cycles) Passed else Pending
		Err(reason) => FailedWith(reason)
	}

## Drive the keyboard for the cycle after this one.
script! : U64 => {}
script! = |cycle|
	if cycle == 0 {
		Keys.set_source!(Keys.holding([KeySpace]))
		Keys.set_text!(typed)
	} else if cycle == 1 {
		# Space stays held while a second key joins it, so one key's steady
		# `down` and another's fresh `pressed` are asserted on the same cycle.
		Keys.set_source!(Keys.holding([KeySpace, KeyLeftShift]))
	} else if cycle == 2 {
		Keys.set_source!(Hardware)
		Keys.set_text!("🎮".repeat(33))
	} else if cycle == 3 {
		Keys.set_text!("€".repeat(257))
	} else {
		{}
	}

## Everything the input must show on a given cycle of the script.
##
check : U64, Devices.Snapshot -> Try({}, Str)
check = |cycle, input|
	if cycle == 0 {
		# Nothing is scripted yet and a headless run has no hardware, so the
		# keyboard has to be silent rather than holding something left over.
		if input.is_key_down(KeySpace) {
			Err("cycle 0: space was down before anything was scripted")
		} else if !input.text_input.is_empty() {
			Err("cycle 0: text arrived before anything was typed")
		} else {
			Ok({})
		}
	} else if cycle == 1 {
		if !input.is_key_pressed(KeySpace) {
			Err("cycle 1: a newly held key produced no pressed edge")
		} else if !input.is_key_down(KeySpace) {
			Err("cycle 1: a held key was not down")
		} else if input.is_key_released(KeySpace) {
			Err("cycle 1: a held key reported a release")
		} else if input.text_input != typed {
			Err("cycle 1: typed text did not arrive as UTF-8")
		} else {
			Ok({})
		}
	} else if cycle == 2 {
		if input.is_key_pressed(KeySpace) {
			Err("cycle 2: a key held since the previous cycle pressed twice")
		} else if !input.is_key_down(KeySpace) {
			Err("cycle 2: a key still in the source stopped being down")
		} else if !input.is_key_pressed(KeyLeftShift) {
			Err("cycle 2: a key added to the source produced no pressed edge")
		} else if !input.text_input.is_empty() {
			Err("cycle 2: text was delivered twice")
		} else {
			Ok({})
		}
	} else if cycle == 4 {
		check_capacity(input, "€", 256, Overflowed)
	} else if !input.is_key_released(KeySpace) {
		Err("cycle 3: handing back to hardware produced no release edge")
	} else if !input.is_key_released(KeyLeftShift) {
		Err("cycle 3: the second key produced no release edge")
	} else if input.is_key_down(KeySpace) {
		Err("cycle 3: a released key was still down")
	} else {
		check_capacity(input, "🎮", 33, Complete)
	}

## Verify text and event limits independently on the same input interval.
check_capacity : Devices.Snapshot, Str, U64, Devices.Status -> Try({}, Str)
check_capacity = |input, scalar, count, status| {
	text_events = input.events.keep_if(
		|event| match event {
			Text(_) => True
			_ => False
		},
	)
	if input.text_input != scalar.repeat(32) {
		Err("the text prefix split or omitted a scalar")
	} else if input.text_input_status != Overflowed {
		Err("the text capacity was not reported")
	} else if text_events != List.repeat(Text(scalar), count) {
		Err("the ordered text events differ from the retained prefix")
	} else if input.events_status != status {
		Err("the ordered event capacity was not reported independently")
	} else {
		Ok({})
	}
}

## A silent keyboard passes before any text or keys are scripted.
expect check(0, Devices.none) == Ok({})

## Missing text is caught even with the correct key edge.
expect check(1, Devices.none.with_key_pressed(KeySpace)) != Ok({})

## The initial press and text arrive together.
expect check(1, Devices.none.with_key_pressed(KeySpace).with_text_input(typed)) == Ok({})

## Holding space must not repeat its press edge.
expect check(2, Devices.none.with_key_pressed(KeySpace).with_key_pressed(KeyLeftShift)) != Ok({})

## Space stays down while shift is pressed for the first time.
expect check(2, Devices.none.with_key_down(KeySpace).with_key_pressed(KeyLeftShift)) == Ok({})

## Overflowed text and complete events are separate outcomes.
expect {
	input = Devices.none.with_text_input("🎮".repeat(33)).with_events(List.repeat(Text("🎮"), 33))
	check_capacity(input, "🎮", 33, Complete) == Ok({})
}

## A missing event is caught even when the text prefix is correct.
expect check_capacity(Devices.none.with_text_input("🎮".repeat(33)), "🎮", 33, Complete) != Ok({})

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})

app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Task

## Does every task message survive the trip back into `update!`?
##
## A headless run only asserts an exit code, so an example whose messages never
## arrive still passes the suite. This probe asserts on the messages themselves:
## it spawns one task per `Msg` variant, plus one that parks first, and exits
## non-zero unless every one of them comes back with the right tag *and* the
## right payload.
##
## The `Msg` layouts below are the ones that used to fail. `Task.spawn!` without
## its `App.Input` witness leaves `msg` free at the call site, so each closure
## compiles at the single-tag type its own body implies while the host decodes
## the result as this `Msg` -- wrong tag, misread payload, or an abort in
## `roc_dealloc` when the misread variant holds a `Str` or a `List`. Deliberately
## no payload-less variant: a zero-sized one has nothing in it to corrupt.
Model : { received : U64, count : U64 }

## Every variant carries a payload, and one nests a union inside a union.
Msg : [Num(U64), Text(Str), Bytes(List(U8)), Nested(Try(Str, [Bad])), Child(ChildMsg)]

## A component's own message type, which never appears in a task closure's
## return position: `Task.spawn_with!` wraps it in `Child` on the way back.
## This is the shape that would break if the wrapper ran against the wrong
## `msg` -- the closure's type is `ChildMsg`, the host decodes `Msg`.
ChildMsg : [Loaded(Str), Ticked(U64)]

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

init! : App.Init(Model, [])
init! = App.init({ title: "task delivery" }, |_io| Ok({ received: 0, count: 0 }))

## What each spawned task is expected to answer, and the distinct power of two
## that stands for it. Eight tasks, so a correct run sums to 255 with a count of
## 8; any wrong tag or payload scores 0 and any duplicate perturbs the sum.
expected_total : U64
expected_total = 255

expected_count : U64
expected_count = 8

## The oracle. No catch-all: every branch compares the payload it was promised,
## so a message that arrives under the wrong tag scores nothing.
score : Msg -> U64
score = |msg|
	match msg {
		Num(n) =>
			if n == 77 {
				1
			} else if n == 1234 {
				32
			} else {
				0
			}

		Text(text) => if (text == "the quick brown fox") 2 else 0
		Bytes(bytes) => if (bytes == [1, 2, 3, 4, 5, 6, 7, 8]) 4 else 0
		Nested(Ok(text)) => if (text == "nested ok") 8 else 0
		Nested(Err(Bad)) => 16
		Child(Loaded(text)) => if (text == "child payload") 64 else 0
		Child(Ticked(n)) => if (n == 4242) 128 else 0
	}

## The immediate numeric message scores its bit.
expect score(Num(77)) == 1

## The parked numeric message scores a different bit.
expect score(Num(1234)) == 32

## An unrecognized numeric payload scores nothing.
expect score(Num(0)) == 0

## The exact text payload scores its bit.
expect score(Text("the quick brown fox")) == 2

## Unexpected text scores nothing.
expect score(Text("other")) == 0

## The complete byte list scores its bit.
expect score(Bytes([1, 2, 3, 4, 5, 6, 7, 8])) == 4

## An incomplete byte list scores nothing.
expect score(Bytes([1, 2, 3])) == 0

## The nested success checks its text payload.
expect score(Nested(Ok("nested ok"))) == 8

## A nested success with the wrong text scores nothing.
expect score(Nested(Ok("other"))) == 0

## The nested error scores its bit.
expect score(Nested(Err(Bad))) == 16

## A wrapped loaded message checks its text payload.
expect score(Child(Loaded("child payload"))) == 64

## A wrapped loaded message with the wrong text scores nothing.
expect score(Child(Loaded("other"))) == 0

## A wrapped tick checks its numeric payload.
expect score(Child(Ticked(4242))) == 128

## A wrapped tick with the wrong number scores nothing.
expect score(Child(Ticked(0))) == 0

## All eight expected messages add to the expected total.
expect 1 + 32 + 2 + 4 + 8 + 16 + 64 + 128 == expected_total

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	if input.time.cycle_count == 0 {
		Task.spawn!(input, || Num(77))
		Task.spawn!(input, || Text("the quick brown fox"))
		Task.spawn!(input, || Bytes([1, 2, 3, 4, 5, 6, 7, 8]))
		Task.spawn!(input, || Nested(Ok("nested ok")))
		Task.spawn!(input, || Nested(Err(Bad)))
		Task.spawn!(
			input,
			|| {
				Task.sleep!(50)
				Num(1234)
			},
		)

		# The wrapped pair. Each closure answers in `ChildMsg`, which is not
		# this app's `Msg` at all, and `Child` is what lifts it -- so a
		# `spawn_with!` that lost the wrapper, or applied it to the wrong
		# value, cannot score. One parks first, because the wrapper has to
		# survive a park and resume as well as a straight return.
		Task.spawn_with!(input, || Loaded("child payload"), |m| Child(m))
		Task.spawn_with!(
			input,
			|| {
				Task.sleep!(30)
				Ticked(4242)
			},
			|m| Child(m),
		)
	}

	received = List.fold(input.messages, model.received, |total, msg| total + score(msg))
	count = model.count + List.len(input.messages)

	next = { received, count }
	match verdict(next, input.time.cycle_count) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok(next)
	}
}

## Decides whether enough task messages arrived and matched their expected values.
verdict : Model, U64 -> Try(Verdict, [Pending])
verdict = |model, cycle|
	if model.count >= expected_count {
		Ok(if (model.count == expected_count and model.received == expected_total) Passed else WrongResult)
	} else if cycle > 120 {
		Ok(TimedOut)
	} else {
		Err(Pending)
	}

## A complete, correct set of messages passes.
expect verdict({ count: expected_count, received: expected_total }, 1) == Ok(Passed)

## A complete set with the wrong result fails.
expect verdict({ count: expected_count, received: 0 }, 1) == Ok(WrongResult)

## An incomplete set remains pending through the deadline and then times out.
expect verdict({ count: expected_count - 1, received: 0 }, 120 + 1) == Ok(TimedOut)

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})

app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Task
import rr.Udp
import rr.Permission

## Do datagrams make the round trip, from the right address, without stalling
## the frame?
##
## A headless run only asserts an exit code, so an app whose datagrams never
## arrive still passes the suite. This probe asserts on the values themselves.
## It binds two sockets on loopback ephemeral ports, sends `ping` from A to B
## and `pong` back from B to whatever address B says the ping came from, and
## exits non-zero unless both hops carried the right bytes *and* named the right
## sender. The reply deliberately goes to `from` rather than to A's known
## address: a receive that reported the wrong peer would still deliver the right
## bytes, and only this catches it.
##
## Each hop is also timed. A datagram sitting in the kernel is only seen when
## the frame loop polls the event loop, so a loop that polls when it feels
## like it rather than every frame carries the right bytes from the right
## sender several frames late. `max_delivery_cycles` is what a run has to stay
## inside, and both hops are measured against the cycle their task parked on.
##
## `--udp-expect-timeout` runs the other half: one socket, nothing sent, and a
## receive that must report `Timeout`. It also checks that several frames went
## by while that task was parked, which is what distinguishes a waiting effect
## that parked its task from one that blocked the frame loop.
##
## Exit codes: 0 every property held, 3 one did not, 4 nothing arrived in time.
##
## Usage:
##     --udp-expect-timeout        run the timeout half instead of the round trip
Model : {
	mode : Mode,
	socket_a : Udp.Socket,
	socket_b : Udp.Socket,

	## Cycle the parked receive was started on, for the park assertion.
	started_cycle : U64,
	state : State,
	outcome : Outcome,
}

Mode : [RoundTrip, ExpectTimeout]

## Where the exchange has got to.
State : [Idle, AwaitingPing, AwaitingPong, AwaitingTimeout]

Outcome : [Pending, Passed, FailedWith(Failure)]

Failure : [
	DidNotPark,
	UnexpectedReceive(Udp.ReceiveError),
	UnexpectedDatagram,
	ReceiveRejected(Udp.ReceiveError),
	EmptyBatch,
	LateBatch,
	ExtraDatagrams,
	WrongPing,
	WrongPong,
	WrongPeer(Udp.Address),
	SendRejected(Udp.SendError),
]

Decision : [ReplyTo(Udp.Address), Complete(Outcome)]

Exchange : { sender : Udp.Address, receiver : Udp.Address }

Msg : [
	Received(Udp.Address, List(Udp.Datagram), U64),
	ReceiveFailed(Udp.Address, Udp.ReceiveError, U64),
]

## Far longer than a loopback round trip at the headless pace, and long enough
## that the 200 ms timeout half has room to expire and be judged.
deadline_cycles : U64
deadline_cycles = 240

## The receive deadline for the timeout half. Short enough to expire well
## inside `deadline_cycles`, long enough that several frames must pass while
## the task is parked.
timeout_ms : U64
timeout_ms = 200

## The fewest frames that must be drawn while a task is parked in `receive!`.
##
## This is the assertion that the effect parks its task rather than blocking:
## a `receive!` that held the frame thread for its whole deadline would let no
## frame through at all, and the run would fail here rather than passing for
## the wrong reason.
min_parked_cycles : U64
min_parked_cycles = 3

## The most cycles that may pass between a task parking in `receive!` and the
## batch it received reaching `update!`.
##
## Both hops of the round trip send before the listening task has run, so the
## datagram is already in the kernel when the task parks on it: the pump the
## task parks in must see it, and the message must arrive on the next input.
## That is one cycle, and the slack above it is for a first frame that runs
## long. A frame loop that polls the event loop only when its scheduler
## happens to feel like it delivers this several cycles later, and this bound
## is what says so.
max_delivery_cycles : U64
max_delivery_cycles = 3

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
init! = App.init_for_args(
	|_args| { permissions: [UdpLoopback] },
	|io| {
		args = io.read_args!()
		mode = if (args.contains("--udp-expect-timeout")) ExpectTimeout else RoundTrip
		match (io.udp().bind!(loopback(0)), io.udp().bind!(loopback(0))) {
			(Ok(socket_a), Ok(socket_b)) => {
				verify_receive_admission!(socket_a, socket_b)?
				Ok({
					mode,
					socket_a,
					socket_b,
					started_cycle: 0,
					state: Idle,
					outcome: Pending,
				})
			}

			_ => Err(Exit(exit_code(WrongResult)))
		}
	},
)

## A loopback address with the given port. Port 0 asks for an ephemeral one.
loopback : U16 -> Udp.Address
loopback = |port| { ip: "127.0.0.1", port }

## Check refusals before work is admitted and both outcomes of a zero-time poll.
verify_receive_admission! : Udp.Socket, Udp.Socket => Try({}, [Exit(I64)])
verify_receive_admission! = |sender, receiver| {
	destination = receiver.local_address()
	if (Udp.Socket.stub.send!(destination, ping_bytes) != Err(PermissionDenied)) return Err(Exit(exit_code(WrongResult)))
	if (Udp.Socket.stub.receive!({}) != Err(PermissionDenied)) return Err(Exit(exit_code(WrongResult)))
	if (receiver.receive!({ max_datagrams: 0 }) != Err(InvalidMaxDatagrams(0))) return Err(Exit(exit_code(WrongResult)))
	if (receiver.receive!({ max_datagrams: 65 }) != Err(LimitExceedsMax({ requested: 65, max: 64 }))) return Err(Exit(exit_code(WrongResult)))

	poll : Udp.ReceiveConfig
	poll = { timeout: Milliseconds(0) }
	if (receiver.receive!(poll) != Err(Timeout)) return Err(Exit(exit_code(WrongResult)))
	sender.send!(destination, ping_bytes) ? |_| Exit(exit_code(WrongResult))
	# A successful send can return before the loopback packet reaches the
	# receiving queue. Give the kernel time between polls.
	expected = [{ from: sender.local_address(), bytes: expected_ping }]
	var $remaining = timeout_ms
	while $remaining > 0 {
		match receiver.receive!(poll) {
			Ok(datagrams) => return if (datagrams == expected) Ok({}) else Err(Exit(exit_code(WrongResult)))
			Err(Timeout) => Task.sleep!(1)
			Err(_) => return Err(Exit(exit_code(WrongResult)))
		}
		$remaining = $remaining - 1
	}
	Err(Exit(exit_code(WrongResult)))
}

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	cycle = input.time.cycle_count
	next = if model.state == Idle {
		start!(model, input)?
		{ ..model, started_cycle: cycle, state: pending_state(model.mode) }
	} else {
		model
	}
	exchange = { sender: next.socket_a.local_address(), receiver: next.socket_b.local_address() }
	var $next = next
	for message in input.messages {
		current = $next
		$next = match current.outcome {
			Pending =>
				match judge_message(current.mode, { message, exchange, cycle }) {
					ReplyTo(peer) => {
						# The reply must use the peer the receive operation reported.
						listen!(input, current.socket_a, cycle, WaitForever)
						match current.socket_b.send!(peer, pong_bytes) {
							Ok({}) => { ..current, state: AwaitingPong }
							Err(reason) => { ..current, outcome: FailedWith(SendRejected(reason)) }
						}
					}
					Complete(outcome) => { ..current, outcome }
				}
			_ => current
		}
	}

	match verdict(($next).outcome, cycle) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok($next)
	}
}

## Resolves completed observations before applying the cycle deadline.
verdict : Outcome, U64 -> Try(Verdict, [Pending])
verdict = |outcome, cycle|
	match outcome {
		Passed => Ok(Passed)
		FailedWith(_) => Ok(WrongResult)
		Pending => if (cycle > deadline_cycles) Ok(TimedOut) else Err(Pending)
	}

## A missing result times out after the cycle deadline.
expect verdict(Pending, deadline_cycles + 1) == Ok(TimedOut)

## A send refusal immediately fails the probe.
expect verdict(FailedWith(SendRejected(WouldBlock)), 1) == Ok(WrongResult)

## What the run is waiting for once its first task is in flight.
pending_state : Mode -> State
pending_state = |mode|
	match mode {
		RoundTrip => AwaitingPing
		ExpectTimeout => AwaitingTimeout
	}

## Start the exchange: park a listener, and for the round trip also send the
## ping that will wake it.
##
## The send is made from `update!` on purpose. It is not a waiting effect, so
## putting it in a task would prove nothing about where it is legal; sending it
## here is what shows a game can answer input with a datagram in the same frame.
start! : Model, App.Input(Msg) => Try({}, [Exit(I64)])
start! = |model, input| {
	cycle = input.time.cycle_count
	match model.mode {
		RoundTrip => {
			listen!(input, model.socket_b, cycle, WaitForever)
			# The packet waits in the kernel until the task reaches receive!.
			model.socket_a.send!(model.socket_b.local_address(), ping_bytes) ? |_| Exit(exit_code(WrongResult))
			Ok({})
		}
		ExpectTimeout => {
			listen!(input, model.socket_a, cycle, Milliseconds(timeout_ms))
			Ok({})
		}
	}
}

## Park one task on a socket, remembering which socket it was so the judgement
## can tell the two apart, and which cycle it started on so the park itself can
## be measured.
listen! : App.Input(Msg), Udp.Socket, U64, [Milliseconds(U64), WaitForever] => {}
listen! = |input, socket, cycle, timeout| {
	local = socket.local_address()
	Task.spawn!(
		input,
		|| match socket.receive!({ timeout, max_datagrams: 16 }) {
			Ok(datagrams) => Received(local, datagrams, cycle)
			Err(err) => ReceiveFailed(local, err, cycle)
		},
	)
}

## What is sent, and -- separately -- what must arrive.
##
## The two are deliberately not the same constant. An oracle that compared a
## received payload against the very expression that produced it would agree
## with any payload at all: change the bytes and both sides move together. The
## `expected_*` values are written out again so that they cannot.
ping_bytes : List(U8)
ping_bytes = "ping".to_utf8()

pong_bytes : List(U8)
pong_bytes = "pong".to_utf8()

expected_ping : List(U8)
expected_ping = [112, 105, 110, 103]

expected_pong : List(U8)
expected_pong = [112, 111, 110, 103]

## The ping oracle spells the intended wire payload.
expect expected_ping == "ping".to_utf8()

## The pong oracle spells the intended wire payload.
expect expected_pong == "pong".to_utf8()

## Checks the message and describes a reply without sending it.
judge_message : Mode, { message : Msg, exchange : Exchange, cycle : U64 } -> Decision
judge_message = |mode, { message, exchange, cycle }|
	match (mode, message) {
		(ExpectTimeout, ReceiveFailed(_, Timeout, started)) =>
			Complete(if (cycle >= started + min_parked_cycles) Passed else FailedWith(DidNotPark))
		(ExpectTimeout, ReceiveFailed(_, error, _)) => Complete(FailedWith(UnexpectedReceive(error)))
		(ExpectTimeout, Received(_, _, _)) => Complete(FailedWith(UnexpectedDatagram))
		(RoundTrip, ReceiveFailed(_, error, _)) => Complete(FailedWith(ReceiveRejected(error)))
		(RoundTrip, Received(local, datagrams, started)) =>
			match datagrams {
				[] => Complete(FailedWith(EmptyBatch))
				_ if cycle > started + max_delivery_cycles => Complete(FailedWith(LateBatch))
				[datagram] => judge_datagram(exchange, { local, datagram })
				_ => Complete(FailedWith(ExtraDatagrams))
			}
	}

## Checks the payload and peer of the ping or pong.
judge_datagram : Exchange, { local : Udp.Address, datagram : Udp.Datagram } -> Decision
judge_datagram = |exchange, { local, datagram }|
	if local == exchange.receiver {
		if datagram.bytes != expected_ping {
			Complete(FailedWith(WrongPing))
		} else if datagram.from != exchange.sender {
			Complete(FailedWith(WrongPeer(datagram.from)))
		} else {
			ReplyTo(datagram.from)
		}
	} else if datagram.bytes != expected_pong {
		Complete(FailedWith(WrongPong))
	} else if datagram.from != exchange.receiver {
		Complete(FailedWith(WrongPeer(datagram.from)))
	} else {
		Complete(Passed)
	}

test_exchange : Exchange
test_exchange = { sender: loopback(1), receiver: loopback(2) }

## A timely ping requests a reply to the received source address.
expect {
	ping = Received(test_exchange.receiver, [{ from: test_exchange.sender, bytes: expected_ping }], 0)
	judge_message(RoundTrip, { message: ping, exchange: test_exchange, cycle: 1 }) == ReplyTo(test_exchange.sender)
}

## A correct reply completes the round trip.
expect {
	pong = Received(test_exchange.sender, [{ from: test_exchange.receiver, bytes: expected_pong }], 1)
	judge_message(RoundTrip, { message: pong, exchange: test_exchange, cycle: 2 }) == Complete(Passed)
}

## A correct packet still fails if its task delivers it too late.
expect {
	pong = Received(test_exchange.sender, [{ from: test_exchange.receiver, bytes: expected_pong }], 1)
	judge_message(RoundTrip, { message: pong, exchange: test_exchange, cycle: 2 + max_delivery_cycles }) == Complete(FailedWith(LateBatch))
}

## A timeout passes only after several cycles have advanced.
expect {
	timeout = ReceiveFailed(test_exchange.sender, Timeout, 1)
	judge_message(ExpectTimeout, { message: timeout, exchange: test_exchange, cycle: 1 + min_parked_cycles }) == Complete(Passed)
}

## A timeout on its starting cycle means the receive blocked the frame thread.
expect {
	timeout = ReceiveFailed(test_exchange.sender, Timeout, 1)
	judge_message(ExpectTimeout, { message: timeout, exchange: test_exchange, cycle: 1 }) == Complete(FailedWith(DidNotPark))
}

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})

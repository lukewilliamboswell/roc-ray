app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Permission
import rr.Task
import rr.Tcp

## End-to-end TCP stream probe.
##
## Default mode verifies:
## - stub handle refusals and port/size bounds checks,
## - loopback listen, accept, and connect (both IPv4 and `"localhost"` DNS),
## - local/peer address symmetry,
## - zero-timeout polling on idle listener and connection,
## - fragmented writes reassembled by `read_exact!`,
## - half-close via `shutdown_write!` observed as `EndOfStream`,
## - `close!` called from `update!` waking a parked `read!` task with `Closed`,
##   followed by an idempotent second `close!`.
##
## `--tcp-expect-timeout` parks `accept!` for 200 ms on an idle listener and
## checks that `Timeout` is returned only after several frames have elapsed,
## proving the waiting effect parks its task rather than blocking the loop.
##
## Exit codes: 0 every property held, 3 one did not, 4 timed out.
Model : {
	mode : Mode,
	listener : Tcp.Listener,
	server_conn : [None, Connected(Tcp.Connection)],
	client_conn : [None, Connected(Tcp.Connection)],
	close_cycle : U64,
	server_done : Bool,
	client_done : Bool,
	localhost_accept_done : Bool,
	localhost_connect_done : Bool,
	state : State,
	outcome : Outcome,
}

Mode : [RoundTrip, ExpectTimeout]

State : [
	Idle,
	AwaitingTimeout,
	Connecting,
	CheckingBounds,
	Exchanging,
	WaitingToClose,
	ClosingParkedRead,
	CheckingLocalhost,
]

Outcome : [Pending, Passed, Failed(Str)]

Msg : [
	TimeoutAccept(Try(Tcp.Connection, Tcp.AcceptError), U64),
	ServerAccepted(Try(Tcp.Connection, Tcp.AcceptError)),
	ClientConnected(Try(Tcp.Connection, Tcp.ConnectError)),
	BoundsChecked(Bool),
	ServerExchanged(Bool),
	ClientExchanged(Bool),
	ParkedReadFinished(Try(Tcp.ReadChunk, Tcp.ReadError)),
	LocalhostAccepted(Bool),
	LocalhostConnected(Bool),
]

deadline_cycles : U64
deadline_cycles = 260

timeout_ms : U64
timeout_ms = 200

min_parked_cycles : U64
min_parked_cycles = 3

Verdict : [Passed, WrongResult, TimedOut]

exit_code : Verdict -> I64
exit_code = |result|
	match result {
		Passed => 0
		WrongResult => 3
		TimedOut => 4
	}

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init_for_args(
	|_args| { permissions: [TcpLoopback] },
	|io| {
		args = io.read_args!()
		mode = if (args.contains("--tcp-expect-timeout")) ExpectTimeout else RoundTrip
		listener = match io.tcp().listen!({ ip: "127.0.0.1", port: 0 }) {
			Ok(bound) => bound
			Err(reason) => return fail!(io, "listen! failed with ${Str.inspect(reason)}")
		}
		match verify_init_checks!(io.tcp(), listener) {
			Ok({}) => {}
			Err(reason) => return fail!(io, reason)
		}
		Ok({
			mode,
			listener,
			server_conn: None,
			client_conn: None,
			close_cycle: 0,
			server_done: Bool.False,
			client_done: Bool.False,
			localhost_accept_done: Bool.False,
			localhost_connect_done: Bool.False,
			state: Idle,
			outcome: Pending,
		})
	},
)

fail! : App.Io, Str => Try(Model, [Exit(I64)])
fail! = |io, reason| {
	_report = io.stderr().line!("TCP probe failed at ${reason}")
	Err(Exit(exit_code(WrongResult)))
}

verify_init_checks! : Tcp.Network, Tcp.Listener => Try({}, Str)
verify_init_checks! = |network, listener| {
	match Tcp.Listener.stub.accept!({}) {
		Err(PermissionDenied) => {}
		_ => return Err("stub listener accept!")
	}
	if (Tcp.Listener.stub.close!() != Err(PermissionDenied)) return Err("stub listener close!")
	if (Tcp.Connection.stub.read!({}) != Err(PermissionDenied)) return Err("stub read!")
	if (Tcp.Connection.stub.read_exact!({ count: 1 }) != Err(PermissionDenied)) return Err("stub read_exact!")
	if (Tcp.Connection.stub.write!([1]) != Err(PermissionDenied)) return Err("stub write!")
	if (Tcp.Connection.stub.shutdown_write!() != Err(PermissionDenied)) return Err("stub shutdown_write!")
	if (Tcp.Connection.stub.close!() != Err(PermissionDenied)) return Err("stub connection close!")
	match network.connect!({ host: "127.0.0.1", port: 0 }) {
		Err(InvalidPort(0)) => {}
		_ => return Err("connect! to port zero")
	}
	match listener.accept!({ timeout: Milliseconds(0) }) {
		Err(Timeout) => {}
		Err(reason) => return Err("idle accept! returned ${Str.inspect(reason)}")
		Ok(_) => return Err("idle accept! unexpectedly succeeded")
	}
	Ok({})
}

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	cycle = input.time.cycle_count
	var $next = model

	if ($next).state == Idle {
		$next = start_probe!($next, input, io, cycle)
	}

	if ($next).state == WaitingToClose and cycle >= ($next).close_cycle {
		match ($next).server_conn {
			Connected(conn) => {
				first = conn.close!()
				second = conn.close!()
				$next = if first == Ok({}) and second == Ok({}) {
					{ ..$next, state: ClosingParkedRead }
				} else {
					{ ..$next, outcome: Failed("close! was not idempotent") }
				}
			}
			None => {
				$next = { ..$next, outcome: Failed("missing server connection at close step") }
			}
		}
	}

	for message in input.messages {
		current = $next
		if current.outcome == Pending {
			$next = handle_message!(current, input, io, cycle, message)
		}
	}

	match ($next).outcome {
		Failed(reason) => return fail!(io, reason)
		_ => {}
	}
	match verdict(($next).outcome, cycle) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok($next)
	}
}

start_probe! : Model, App.Input(Msg), App.Io, U64 => Model
start_probe! = |model, input, io, cycle| {
	listener = model.listener
	match model.mode {
		ExpectTimeout => {
			Task.spawn!(input, || TimeoutAccept(listener.accept!({ timeout: Milliseconds(timeout_ms) }), cycle))
			{ ..model, state: AwaitingTimeout }
		}
		RoundTrip => {
			port = listener.local_address().port
			network = io.tcp()
			Task.spawn!(input, || ServerAccepted(listener.accept!({ timeout: Milliseconds(5_000) })))
			Task.spawn!(input, || ClientConnected(network.connect!({ host: "127.0.0.1", port, timeout: Milliseconds(5_000) })))
			{ ..model, state: Connecting }
		}
	}
}

handle_message! : Model, App.Input(Msg), App.Io, U64, Msg => Model
handle_message! = |model, input, io, cycle, message|
	match message {
		TimeoutAccept(result, started) =>
			match result {
				Err(Timeout) =>
					if cycle >= started + min_parked_cycles {
						{ ..model, outcome: Passed }
					} else {
						{ ..model, outcome: Failed("accept! timeout did not park across frames") }
					}
				_ => { ..model, outcome: Failed("expected Timeout from idle accept!") }
			}

		ServerAccepted(result) =>
			match result {
				Ok(conn) => maybe_start_bounds!({ ..model, server_conn: Connected(conn) }, input)
				Err(_) => { ..model, outcome: Failed("server accept! failed") }
			}

		ClientConnected(result) =>
			match result {
				Ok(conn) => maybe_start_bounds!({ ..model, client_conn: Connected(conn) }, input)
				Err(_) => { ..model, outcome: Failed("client connect! failed") }
			}

		BoundsChecked(ok) =>
			if !ok {
				{ ..model, outcome: Failed("connection bounds or zero-timeout poll failed") }
			} else {
				match (model.server_conn, model.client_conn) {
					(Connected(server), Connected(client)) => {
						Task.spawn!(input, || ServerExchanged(run_server_exchange!(server)))
						Task.spawn!(input, || ClientExchanged(run_client_exchange!(client)))
						{ ..model, state: Exchanging }
					}
					_ => { ..model, outcome: Failed("missing connections for exchange") }
				}
			}

		ServerExchanged(ok) =>
			if !ok {
				{ ..model, outcome: Failed("server exchange failed") }
			} else {
				maybe_start_close_wake!({ ..model, server_done: Bool.True }, input, cycle)
			}

		ClientExchanged(ok) =>
			if !ok {
				{ ..model, outcome: Failed("client exchange failed") }
			} else {
				maybe_start_close_wake!({ ..model, client_done: Bool.True }, input, cycle)
			}

		ParkedReadFinished(result) =>
			match result {
				Err(Closed) => {
					listener = model.listener
					port = listener.local_address().port
					network = io.tcp()
					Task.spawn!(input, || LocalhostAccepted(accept_and_close!(listener)))
					Task.spawn!(input, || LocalhostConnected(connect_localhost_and_close!(network, port)))
					{ ..model, state: CheckingLocalhost }
				}
				_ => { ..model, outcome: Failed("parked read! did not wake with Closed") }
			}

		LocalhostAccepted(ok) =>
			if !ok {
				{ ..model, outcome: Failed("localhost accept failed") }
			} else {
				finish_if_localhost_done!({ ..model, localhost_accept_done: Bool.True })
			}

		LocalhostConnected(ok) =>
			if !ok {
				{ ..model, outcome: Failed("localhost connect failed") }
			} else {
				finish_if_localhost_done!({ ..model, localhost_connect_done: Bool.True })
			}
	}

maybe_start_bounds! : Model, App.Input(Msg) => Model
maybe_start_bounds! = |model, input|
	match (model.server_conn, model.client_conn) {
		(Connected(server), Connected(client)) =>
			if server.peer_address() == client.local_address()
				and client.peer_address() == server.local_address() {
				Task.spawn!(input, || BoundsChecked(check_connection_bounds!(server)))
				{ ..model, state: CheckingBounds }
			} else {
				{ ..model, outcome: Failed("peer/local address mismatch") }
			}
		_ => model
	}

maybe_start_close_wake! : Model, App.Input(Msg), U64 => Model
maybe_start_close_wake! = |model, input, cycle|
	if model.server_done and model.client_done {
		match model.server_conn {
			Connected(server) => {
				Task.spawn!(input, || ParkedReadFinished(server.read!({ timeout: WaitForever })))
				{ ..model, state: WaitingToClose, close_cycle: cycle + 2 }
			}
			None => { ..model, outcome: Failed("missing server connection for close wake") }
		}
	} else {
		model
	}

finish_if_localhost_done! : Model => Model
finish_if_localhost_done! = |model|
	if model.localhost_accept_done and model.localhost_connect_done {
		first = model.listener.close!()
		second = model.listener.close!()
		if first == Ok({}) and second == Ok({}) {
			{ ..model, outcome: Passed }
		} else {
			{ ..model, outcome: Failed("listener close! was not idempotent") }
		}
	} else {
		model
	}

check_connection_bounds! : Tcp.Connection => Bool
check_connection_bounds! = |conn| {
	too_many_read = Tcp.max_read_bytes + 1
	too_many_write = Tcp.max_write_bytes + 1
	conn.read!({ max_bytes: 0 }) == Err(InvalidMaxBytes(0))
		and conn.read!({ max_bytes: too_many_read }) == Err(LimitExceedsMax({ requested: too_many_read, max: Tcp.max_read_bytes }))
		and conn.read_exact!({ count: 0 }) == Err(InvalidMaxBytes(0))
		and conn.write!(List.repeat(0, too_many_write)) == Err(TooLarge)
		and conn.read!({ timeout: Milliseconds(0) }) == Err(Timeout)
}

run_server_exchange! : Tcp.Connection => Bool
run_server_exchange! = |server| {
	match server.read_exact!({ count: 11, timeout: Milliseconds(5_000) }) {
		Ok(bytes) =>
			if bytes != expected_hello {
				Bool.False
			} else {
				server.write_str!("ok!") == Ok({}) and server.shutdown_write!() == Ok({})
			}
		Err(_) => Bool.False
	}
}

run_client_exchange! : Tcp.Connection => Bool
run_client_exchange! = |client| {
	if (client.write_str!("hel") != Ok({})) return Bool.False
	Task.sleep!(10)
	if (client.write_str!("lo ") != Ok({})) return Bool.False
	Task.sleep!(10)
	if (client.write!(world_bytes) != Ok({})) return Bool.False
	read_until_eof!(client, []) == Ok(expected_reply)
}

read_until_eof! : Tcp.Connection, List(U8) => Try(List(U8), Tcp.ReadError)
read_until_eof! = |conn, acc|
	match conn.read!({ timeout: Milliseconds(5_000), max_bytes: 64 })? {
		Bytes(chunk) => read_until_eof!(conn, acc.concat(chunk))
		EndOfStream => Ok(acc)
	}

accept_and_close! : Tcp.Listener => Bool
accept_and_close! = |listener|
	match listener.accept!({ timeout: Milliseconds(5_000) }) {
		Ok(conn) => conn.close!() == Ok({})
		Err(_) => Bool.False
	}

connect_localhost_and_close! : Tcp.Network, U16 => Bool
connect_localhost_and_close! = |network, port|
	match network.connect!({ host: "localhost", port, timeout: Milliseconds(5_000) }) {
		Ok(conn) => conn.close!() == Ok({})
		Err(_) => Bool.False
	}

world_bytes : List(U8)
world_bytes = "world".to_utf8()

expected_hello : List(U8)
expected_hello = [104, 101, 108, 108, 111, 32, 119, 111, 114, 108, 100]

expected_reply : List(U8)
expected_reply = [111, 107, 33]

verdict : Outcome, U64 -> Try(Verdict, [Pending])
verdict = |outcome, cycle|
	match outcome {
		Passed => Ok(Passed)
		Failed(_) => Ok(WrongResult)
		Pending => if (cycle > deadline_cycles) Ok(TimedOut) else Err(Pending)
	}

expect expected_hello == "hello world".to_utf8()
expect expected_reply == "ok!".to_utf8()
expect verdict(Passed, 1) == Ok(Passed)
expect verdict(Failed("x"), 1) == Ok(WrongResult)
expect verdict(Pending, deadline_cycles + 1) == Ok(TimedOut)

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})

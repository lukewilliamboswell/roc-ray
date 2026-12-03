## Non-blocking UDP sends and task-based batched receives.
##
## A socket is bound once and kept in the model. `bind!` and `send!` are legal
## in `init!`, `update!`, and tasks, and refused in `render!`, which draws.
## `receive!` waits: it is legal in `init!`, where it blocks startup, and in
## tasks, where it parks the task; it is refused in `update!` and `render!`.
##
## Send from `update!`; receive from a task:
##
## ```roc
## Msg : [Arrived(List(Udp.Datagram)), ReceiveFailed(Udp.ReceiveError)]
##
## update! = |model, input, io| {
##     socket = model.socket
##     if !model.listening {
##         Task.spawn!(
##             input,
##             || match socket.receive!({}) {
##                 Ok(datagrams) => Arrived(datagrams)
##                 Err(err) => ReceiveFailed(err)
##             },
##         )
##     }
##     dropped = match socket.send!(model.peer, position_bytes(input)) {
##         Ok({}) => model.dropped
##         Err(_) => model.dropped + 1
##     }
##     answered = !List.is_empty(input.messages)
##     Ok({ ..model, dropped, listening: !answered })
## }
## ```
##
## `receive!` parks until one datagram arrives, then drains an arrival-ordered
## bounded batch. Start the next receive task after that message arrives.
##
## The operating-system socket buffer retains datagrams between receives and
## may drop them silently on overflow. UDP does not guarantee delivery,
## ordering, or uniqueness.
##
## Framing, retransmission, serialization, discovery, and session state are the
## app's or a package's. This module moves bytes and nothing else.
##
## Endpoints use a validated IPv4 address. A dotted-quad literal is checked
## by the compiler, while runtime text is parsed by `Udp.Ip.from_str`.
##
## An app binds only the ports it declared with `UdpBind` and sends
## only to the peers it declared with `UdpPeer`; `UdpAny`
## lifts both limits. A port or peer outside the declarations is
## `PermissionDenied`, and using `Udp` with no UDP declaration at all stops the
## app as a programmer error. Declaring a peer also permits an ephemeral bind
## (port `0`). Ports below 1024 usually need operating-system privileges, and
## report `AccessRefused` when they are missing. Broadcast and multicast are not
## enabled.
import Resource
import Host

Udp := [].{

	## A validated dotted-quad IPv4 address.
	Ip :: U32.{

		## Parse four decimal octets, each between zero and 255.
		##
		## Multi-digit octets must start with a nonzero digit.
		from_str : Str -> Try(Ip, [InvalidAddress])
		from_str = |text|
			match text.split_on(".") {
				[a, b, c, d] => {
					first = parse_octet(a)?
					second = parse_octet(b)?
					third = parse_octet(c)?
					fourth = parse_octet(d)?
					Ok(Ip.(first.shl_wrap(24) + second.shl_wrap(16) + third.shl_wrap(8) + fourth))
				}
				_ => Err(InvalidAddress)
			}

		## Check a dotted-quad literal at compile time.
		from_quote : Str -> Try(Ip, [BadQuotedBytes(Str)])
		from_quote = |text| from_str(text).map_err(|_| BadQuotedBytes("Invalid dotted-quad IPv4 address: ${text}"))

		## Convert an IPv4 address to its canonical dotted quad.
		to_str : Ip -> Str
		to_str = |Ip.(word)| {
			octet = |shift| word.shr_zf_wrap(shift).to_u8_wrap().to_str()
			"${octet(24)}.${octet(16)}.${octet(8)}.${octet(0)}"
		}

		## Compare IPv4 addresses.
		is_eq : _

		## Hash an IPv4 address.
		to_hash : _
	}

	## An IPv4 endpoint, such as `{ ip: "127.0.0.1", port: 8000 }`.
	Address : { ip : Ip, port : U16 }

	## One received datagram, and the address it came from. Reply to `from`:
	##
	## ```roc
	## reply! : Udp.Socket, Udp.Datagram, List(U8) => Try({}, Udp.SendError)
	## reply! = |socket, datagram, bytes| socket.send!(datagram.from, bytes)
	## ```
	Datagram : { from : Address, bytes : List(U8) }

	## Per-receive options. Omit fields to use a one-second deadline and a
	## batch of up to sixty-four datagrams.
	##
	## `Milliseconds(0)` polls for already buffered traffic. `WaitForever`
	## keeps the task parked until a datagram arrives or shutdown cancels it.
	## `max_datagrams` accepts counts from one to sixty-four.
	ReceiveConfig := {
		timeout : [Milliseconds(U64), WaitForever] ?? Milliseconds(1000),
		max_datagrams : U32 ?? 64,
	}

	## One second and up to sixty-four datagrams.
	default_receive : ReceiveConfig
	default_receive = {}

	## Why a socket was not bound.
	##
	## `AddressInUse` is another socket already holding the port,
	## `AddressUnavailable` is an address that is not one of this machine's,
	## and `ResourceLimit` is this platform's own ceiling of eight open
	## sockets. `PermissionDenied` is a port the app did not declare, and
	## `AccessRefused` is the operating system refusing the bind.
	BindError : [AddressInUse, AddressUnavailable, AccessRefused, PermissionDenied, ResourceLimit, Unavailable]

	## Why a datagram was not handed to the kernel.
	##
	## `WouldBlock` is the send buffer being full: the datagram was not sent,
	## and the app is sending faster than the network link can transmit. `TooLarge` is a
	## payload over `max_datagram_bytes`, refused rather than truncated,
	## because a truncated datagram decodes into wrong data. None of these mean
	## the peer received anything. `PermissionDenied` is a peer the app did
	## not declare or a stub socket. `AccessRefused` is the operating system
	## refusing the send.
	SendError : [TooLarge, WouldBlock, Unreachable, AccessRefused, PermissionDenied, SendFailed, Unavailable]

	## Why a receive produced no datagrams.
	##
	## `Timeout` is the deadline expiring with nothing having arrived, which is
	## an ordinary quiet moment rather than a failure. `AlreadyReceiving` is a
	## second task trying to receive on a socket that already has one parked.
	## A resource-free socket returns `PermissionDenied`. `InvalidMaxDatagrams`
	## reports zero and `LimitExceedsMax` reports a request above sixty-four.
	ReceiveError : [
		AlreadyReceiving,
		InvalidMaxDatagrams(U32),
		LimitExceedsMax({ requested : U32, max : U32 }),
		PermissionDenied,
		ReceiveFailed,
		Timeout,
		Unavailable,
	]

	## The largest payload one datagram may hold: 65535 bytes of IPv4 packet
	## less the 20-byte IP header and the 8-byte UDP header. A send over this
	## is `TooLarge`.
	##
	## Sending anywhere near it is unwise on a real network, where anything
	## over the path MTU is fragmented and one lost fragment loses the whole
	## datagram. Real-time protocols stay under about 1200 bytes.
	max_datagram_bytes : U64
	max_datagram_bytes = 65507

	## An open datagram socket.
	##
	## The handle is reference counted: copy it freely, and when the last copy
	## goes -- out of the model, out of a task's captures, or at shutdown --
	## the socket is closed. There is nothing to remember to close.
	Socket :: { handle : Resource.Socket, local : Address }.{

		## The address this socket is actually bound to, including the port the
		## operating system chose when `bind!` was given `0`.
		local_address : Socket -> Address
		local_address = |Socket.(socket)| socket.local

		## Send one datagram. This does not wait for anything: the payload goes
		## to the operating system and the call is over, whether or not any
		## peer is listening. Nothing here reports that a datagram arrived,
		## because UDP does not.
		##
		## It is a queued effect: the datagram is handed whole to the kernel's
		## bounded send buffer and the call returns at once, with the sending
		## itself happening off the frame thread. `WouldBlock` is that queue's
		## saturation -- the buffer was full, so this datagram was not taken --
		## and it is a typed result rather than a wait or a silent drop.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		send! : Socket, Address, List(U8) => Try({}, SendError)
		send! = |Socket.(socket), { ip: Ip.(ip), port }, bytes| {
			result = Host.udp_send!({
				socket: socket.handle,
				ip,
				port,
				bytes,
			})
			match result {
				Ok({}) => Ok({})
				Err(AccessRefused) => Err(AccessRefused)
				Err(PermissionDenied) => Err(PermissionDenied)
				Err(SendFailed) => Err(SendFailed)
				Err(TooLarge) => Err(TooLarge)
				Err(Unavailable) => Err(Unavailable)
				Err(NoRoute) => Err(Unreachable)
				Err(WouldBlock) => Err(WouldBlock)
			}
		}

		## Wait for the first datagram, then drain a bounded batch.
		##
		## Parks until the first datagram arrives or `timeout` expires, then
		## returns it together with whatever else is already buffered, in
		## arrival order. The batch stops at `max_datagrams` or once it reaches
		## 256 KiB of payload. The last datagram may take it past that threshold.
		## `Err(Timeout)` means nothing arrived before the deadline.
		##
		## One receive at a time per socket: a second one while another task is
		## parked is `AlreadyReceiving`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		receive! : Socket, ReceiveConfig => Try(List(Datagram), ReceiveError)
		receive! = |Socket.(socket), config| {
			result = Host.udp_receive!({
				socket: socket.handle,
				timeout: config.timeout,
				max_datagrams: config.max_datagrams,
			})
			match result {
				Ok(batch) => Ok(decode_batch(batch.slices, batch.payload))
				Err(AlreadyReceiving) => Err(AlreadyReceiving)
				Err(InvalidMaxDatagrams(count)) => Err(InvalidMaxDatagrams(count))
				Err(LimitExceedsMax(limit)) => Err(LimitExceedsMax(limit))
				Err(PermissionDenied) => Err(PermissionDenied)
				Err(ReceiveFailed) => Err(ReceiveFailed)
				Err(Timeout) => Err(Timeout)
				Err(Unavailable) => Err(Unavailable)
			}
		}

		## Resource-free socket value for pure tests.
		##
		## Effects made through this resource-free value return `PermissionDenied`.
		## Use it to construct a model in a pure `expect`.
		stub : Socket
		stub = Socket.({ handle: Resource.Handle.stub({}), local: { ip: "0.0.0.0", port: 0 } })
	}

	## Opaque UDP authority supplied by App.Io, scoped by the app's declared
	## `UdpBind`, `UdpPeer`, `UdpLoopback`, and `UdpAny` entries.
	Network :: Resource.Authority.{

		## Private platform construction; no application can manufacture the argument.
		for_host : Resource.Authority -> Network
		for_host = |authority| Network.(authority)

		## Bind a socket to a local address.
		##
		## `{ ip: "0.0.0.0", port: 0 }` takes any interface and lets the operating
		## system choose the port; the returned socket's `local_address` reports
		## what it chose. Bind once, in `init!` or when the app decides to start
		## networking, and keep the socket in the model -- binding per frame would
		## exhaust the eight-socket ceiling and change the port every time.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		bind! : Network, Address => Try(Socket, BindError)
		bind! = |Network.(authority), address| perform_bind!(authority, address)

	}

}

## Rebuild the flat batch and give each datagram its own backing storage.
## A shared slice would keep the entire batch alive with any one message.
decode_batch : List(Host.UdpDatagramSlice), List(U8) -> List(Udp.Datagram)
decode_batch = |slices, payload|
	List.map(
		slices,
		|slice| {
			from: { ip: Udp.Ip.(slice.ip), port: slice.port },
			bytes: payload.sublist({ start: slice.start, len: slice.len }).release_excess_capacity(),
		},
	)

## Parse one canonical decimal octet.
parse_octet : Str -> Try(U32, [InvalidAddress])
parse_octet = |text| {
	bytes = text.to_utf8()
	match bytes {
		[] | ['0', _, ..] => Err(InvalidAddress)
		_ =>
			if bytes.len() <= 3 and bytes.all(|byte| byte >= '0' and byte <= '9') {
				U8.from_str(text).map_ok(U8.to_u32).map_err(|_| InvalidAddress)
			} else {
				Err(InvalidAddress)
			}
	}
}

## Loopback round-trips through the address formatter.
expect {
	ip = Udp.Ip.from_str("127.0.0.1")?
	ip.to_str() == "127.0.0.1"
}

## The unspecified IPv4 address round-trips.
expect {
	ip = Udp.Ip.from_str("0.0.0.0")?
	ip.to_str() == "0.0.0.0"
}

## The largest IPv4 word round-trips.
expect {
	ip = Udp.Ip.from_str("255.255.255.255")?
	ip.to_str() == "255.255.255.255"
}

## The address's octets keep their order.
expect {
	ip = Udp.Ip.from_str("192.168.1.1")?
	ip.to_str() == "192.168.1.1"
}

## Parsed and quoted addresses compare equally and share a hash.
expect {
	parsed = Udp.Ip.from_str("8.8.8.8")?
	quoted : Udp.Ip
	quoted = "8.8.8.8"
	actual =
		\\equal: ${Str.inspect(parsed == quoted)}
		\\lookup: ${Str.inspect(Dict.single(parsed, "found").get(quoted))}
	expected =
		\\equal: True
		\\lookup: Ok("found")
	actual == expected
}

## A hostname is rejected by the IPv4 parser.
expect Udp.Ip.from_str("localhost") == Err(InvalidAddress)

## IPv6 spellings are rejected by the IPv4 parser.
expect Udp.Ip.from_str("::1") == Err(InvalidAddress)

## An empty string has no IPv4 octets.
expect Udp.Ip.from_str("") == Err(InvalidAddress)

## An address must have all four octets.
expect Udp.Ip.from_str("127.0.0") == Err(InvalidAddress)

## Surplus octets are invalid.
expect Udp.Ip.from_str("127.0.0.1.1") == Err(InvalidAddress)

## An octet is required after the last dot.
expect Udp.Ip.from_str("127.0.0.") == Err(InvalidAddress)

## An octet must fit in eight bits.
expect Udp.Ip.from_str("256.0.0.1") == Err(InvalidAddress)

## Very long decimals fail before attempting a conversion.
expect Udp.Ip.from_str("127.0.0.99999999999999999999999") == Err(InvalidAddress)

## An octet is decimal digits only.
expect Udp.Ip.from_str("+1.0.0.1") == Err(InvalidAddress)

## Leading zeroes are rejected for multi-digit octets.
expect Udp.Ip.from_str("010.0.0.1") == Err(InvalidAddress)

## The quoted-literal hook reports what it could not parse.
expect {
	match Udp.Ip.from_quote("1.0.0.256") {
		Err(BadQuotedBytes(message)) => message.contains("1.0.0.256")
		Ok(_) => False
	}
}

## Each datagram in a batch keeps its own bytes and its own sender: a decode
## that shared one slice, or lost the address, would make every reply go to the
## wrong peer.
expect {
	batch = decode_batch(
		[
			{ ip: 0x7f000001, port: 5000, start: 0, len: 4 },
			{ ip: 0xc0a80102, port: 5001, start: 4, len: 3 },
		],
		Str.to_utf8("pingpon"),
	)
	batch
		== [
			{ from: { ip: "127.0.0.1", port: 5000 }, bytes: Str.to_utf8("ping") },
			{ from: { ip: "192.168.1.2", port: 5001 }, bytes: Str.to_utf8("pon") },
		]
}

## An empty host batch decodes to an empty list.
expect decode_batch([], []) == []

## Private authority-taking implementations.
perform_bind! : Resource.Authority, Udp.Address => Try(Udp.Socket, Udp.BindError)
perform_bind! = |authority, { ip: Udp.Ip.(ip), port }| {
	match Host.udp_bind!(authority, { ip, port }) {
		Ok(bound) => Ok(Udp.Socket.({ handle: bound.handle, local: { ip: Udp.Ip.(bound.ip), port: bound.port } }))
		Err(AddressInUse) => Err(AddressInUse)
		Err(AddressUnavailable) => Err(AddressUnavailable)
		Err(AccessRefused) => Err(AccessRefused)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(ResourceLimit) => Err(ResourceLimit)
		Err(Unavailable) => Err(Unavailable)
	}
}

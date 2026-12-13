## Task-based TCP stream listeners and connections.
##
## TCP moves ordered byte streams between two endpoints, for multiplayer
## lobbies, control protocols, and livecoding bridges. Framing, serialization,
## TLS, and session policy remain the app's or a package's; this module moves
## bytes and nothing else.
##
## `listen!`, `shutdown_write!`, and `close!` do not wait: they are legal in
## `init!`, `update!`, and tasks, and refused in `render!`. `connect!`,
## `accept!`, `read!`, `read_exact!`, `write!`, `write_with!`, `write_str!`,
## and `write_str_with!` wait: they are legal in `init!`, where they block
## startup, and in tasks, where they park the task, and refused in `update!`
## and `render!`.
##
## Open a listener or connect in `init!` or a task, keep handles in the model,
## and drive reads, writes, and accepts from tasks:
##
## ```roc
## Msg : [Accepted(Try(Tcp.Connection, Tcp.AcceptError)), Read(Try(Tcp.ReadChunk, Tcp.ReadError))]
##
## update! = |model, input, _io| {
##     listener = model.listener
##     if !model.accepting {
##         Task.spawn!(input, || Accepted(listener.accept!({})))
##     }
##     Ok({ ..model, accepting: Bool.True })
## }
## ```
##
## A connection is full-duplex: one task may park in `read!` or `read_exact!`
## while another task writes on the same connection. A second concurrent read
## on the same connection returns `AlreadyReading`, a second concurrent write
## returns `AlreadyWriting`, and a second concurrent accept on a listener
## returns `AlreadyAccepting`.
##
## Listeners and connections are reference-counted handles: when the last copy
## is dropped, the host closes the socket automatically. Call `close!` to tear
## down a listener or connection immediately and wake any task parked on it
## with `Closed`. Call `shutdown_write!` to half-close the write direction and
## signal `EndOfStream` to the peer while continuing to read.
##
## Endpoints use validated `Tcp.Ip` (IPv4 or IPv6) and `Tcp.Host` (an ASCII
## DNS name or an IP address) values. Quoted literals are checked at compile
## time; runtime text is parsed with `Tcp.Ip.from_str` and `Tcp.Host.from_str`.
##
## An app connects only to hosts and ports declared with `TcpConnect`, listens
## only on ports declared with `TcpListen`, or uses `TcpLoopback` for loopback
## traffic on this machine; `TcpAny` lifts those limits. A target outside the
## declarations returns `PermissionDenied` before any DNS lookup or socket call,
## and using `Tcp` with no TCP declaration at all stops the app as a programmer
## error.
import Host
import Resource

NativeIp : [Ipv4(U32), Ipv6({ hi : U64, lo : U64 })]

NativeHost : [Name(Str), Ip(NativeIp)]

Tcp := [].{

	## A validated IPv4 or IPv6 address.
	##
	## Quoted literals such as `"127.0.0.1"` and `"::1"` are checked at compile
	## time. Use `from_str` for runtime text and `to_str` for canonical display.
	Ip :: NativeIp.{

		## Parse a dotted-quad IPv4 address or an IPv6 address.
		##
		## IPv4 requires four decimal octets between 0 and 255 without leading
		## zeroes on multi-digit octets. IPv6 accepts eight 1-to-4-digit
		## hexadecimal groups with at most one `::` elision and no surrounding
		## brackets or zone identifiers.
		from_str : Str -> Try(Ip, [InvalidAddress])
		from_str = |text|
			if text.contains(":") {
				parse_ipv6(text).map_ok(|v6| Ip.(Ipv6(v6)))
			} else {
				parse_ipv4(text).map_ok(|v4| Ip.(Ipv4(v4)))
			}

		## Check an IPv4 or IPv6 literal at compile time.
		from_quote : Str -> Try(Ip, [BadQuotedBytes(Str)])
		from_quote = |text| from_str(text).map_err(|_| BadQuotedBytes("Invalid IP address: ${text}"))

		## Format an IP address in canonical dotted-quad IPv4 or RFC 5952
		## compressed lowercase IPv6 form.
		to_str : Ip -> Str
		to_str = |Ip.(value)|
			match value {
				Ipv4(word) => format_ipv4(word)
				Ipv6(v6) => format_ipv6(v6)
			}

		## Compare IP addresses.
		is_eq : _

		## Hash an IP address.
		to_hash : _
	}

	## A validated TCP connection target: an ASCII DNS name or an IP address.
	##
	## Quoted literals such as `"localhost"`, `"127.0.0.1"`, `"::1"`, and
	## `"lobby.example.com"` are checked at compile time. DNS names are
	## normalized to lowercase ASCII.
	Host :: NativeHost.{

		## Parse an IPv4 address, an IPv6 address, or an ASCII RFC 1123 DNS name.
		from_str : Str -> Try(Host, [InvalidHost])
		from_str = |text|
			match Ip.from_str(text) {
				Ok(Ip.(ip)) => Ok(Host.(Ip(ip)))
				Err(InvalidAddress) => validate_dns_name(text).map_ok(|name| Host.(Name(name)))
			}

		## Check a TCP host literal at compile time.
		from_quote : Str -> Try(Host, [BadQuotedBytes(Str)])
		from_quote = |text| from_str(text).map_err(|_| BadQuotedBytes("Invalid TCP host: ${text}"))

		## Wrap a validated IP address as a TCP host without re-parsing.
		from_ip : Ip -> Host
		from_ip = |Ip.(ip)| Host.(Ip(ip))

		## Format the host as its lowercase DNS name or canonical IP string.
		to_str : Host -> Str
		to_str = |Host.(value)|
			match value {
				Name(name) => name
				Ip(ip) => Ip.(ip).to_str()
			}

		## Compare TCP hosts.
		is_eq : _

		## Hash a TCP host.
		to_hash : _
	}

	## A bound or connected TCP endpoint, such as `{ ip: "127.0.0.1", port: 7000 }`.
	Address : { ip : Ip, port : U16 }

	## How long a waiting TCP effect may park before returning `Timeout`.
	##
	## `Milliseconds(0)` polls without parking on `accept!` and `read!`, and
	## expires immediately with `Timeout` on `connect!`, `read_exact!`, and
	## `write_with!`. `WaitForever` keeps the task parked until completion,
	## explicit close, or app shutdown.
	Timeout : [Milliseconds(U64), WaitForever]

	## Outbound connection options. Omit fields to use a five-second deadline
	## and `TCP_NODELAY` enabled.
	ConnectRequest := {
		host : Host,
		port : U16,
		timeout : Timeout ?? Milliseconds(5_000),
		nodelay : Bool ?? Bool.True,
	}

	## Per-accept options. Omit fields to use a one-second deadline and
	## `TCP_NODELAY` enabled.
	AcceptConfig := {
		timeout : Timeout ?? Milliseconds(1_000),
		nodelay : Bool ?? Bool.True,
	}

	## Per-read options. Omit fields to use a one-second deadline and a 64 KiB
	## read bound.
	##
	## `Milliseconds(0)` polls for already buffered bytes and returns `Timeout`
	## if none are available. `max_bytes` accepts counts from 1 to
	## `max_read_bytes`.
	ReadConfig := {
		timeout : Timeout ?? Milliseconds(1_000),
		max_bytes : U32 ?? 65_536,
	}

	## Exact-length read options. Omit `timeout` to use a five-second deadline.
	##
	## `count` accepts values from 1 to `max_read_bytes`.
	ReadExactConfig := {
		count : U32,
		timeout : Timeout ?? Milliseconds(5_000),
	}

	## Per-write options. Omit `timeout` to use a five-second deadline.
	WriteConfig := {
		timeout : Timeout ?? Milliseconds(5_000),
	}

	## The largest byte count one `read!` or `read_exact!` call may request:
	## 1 MiB. A request above this returns `LimitExceedsMax`.
	max_read_bytes : U32
	max_read_bytes = 1_048_576

	## The largest payload one `write!` call may submit: 1 MiB. A larger slice
	## returns `TooLarge` before reaching the socket.
	max_write_bytes : U64
	max_write_bytes = 1_048_576

	## One second and `TCP_NODELAY` enabled.
	default_accept : AcceptConfig
	default_accept = {}

	## One second and up to 64 KiB per read.
	default_read : ReadConfig
	default_read = {}

	## Five-second write deadline.
	default_write : WriteConfig
	default_write = {}

	## One bounded chunk read from a TCP stream, or a clean peer end-of-stream.
	ReadChunk : [Bytes(List(U8)), EndOfStream]

	## Why an outbound TCP connection did not succeed.
	##
	## `InvalidPort(0)` reports port zero before any host work. `PermissionDenied`
	## reports a host or port outside the app's TCP declarations, a resolved
	## non-loopback address under `TcpLoopback`, or a stub authority.
	## `HostNotFound` means DNS resolution found no usable address.
	## `ConnectionRefused` means the peer rejected the connection, `Unreachable`
	## means no network or host route existed, `Timeout` means the deadline
	## expired, and `ResourceLimit` means the 32-connection ceiling is full.
	ConnectError : [
		AccessRefused,
		AddressUnavailable,
		ConnectFailed,
		ConnectionRefused,
		ConnectionReset,
		HostNotFound,
		InvalidPort(U16),
		PermissionDenied,
		ResourceLimit,
		Timeout,
		Unavailable,
		Unreachable,
	]

	## Why a TCP listener was not bound.
	##
	## `AddressInUse` means another socket holds the port, `AddressUnavailable`
	## means the IP is not local to this machine, `ResourceLimit` means the
	## 8-listener ceiling is full, `PermissionDenied` means the address or port
	## was not declared, and `AccessRefused` means the operating system refused
	## the bind.
	ListenError : [
		AccessRefused,
		AddressInUse,
		AddressUnavailable,
		ListenFailed,
		PermissionDenied,
		ResourceLimit,
		Unavailable,
	]

	## Why `accept!` did not return a connection.
	##
	## `Timeout` means the deadline expired with no pending peer.
	## `AlreadyAccepting` means another task is already parked in `accept!` on
	## this listener. `Closed` means `close!` was called on the listener.
	## `ResourceLimit` means the 32-connection ceiling is full. A stub listener
	## returns `PermissionDenied`.
	AcceptError : [
		AcceptFailed,
		AlreadyAccepting,
		Closed,
		PermissionDenied,
		ResourceLimit,
		Timeout,
		Unavailable,
	]

	## Why `read!` produced no chunk.
	##
	## `Timeout` means the deadline expired before any byte arrived.
	## `AlreadyReading` means another task is already parked reading this
	## connection. `Busy` means the host's shared 16 MiB TCP read working
	## budget could not admit this request right now. `Closed` means `close!`
	## closed this connection. `InvalidMaxBytes(0)` reports zero and
	## `LimitExceedsMax` reports a bound above `max_read_bytes`. A stub
	## connection returns `PermissionDenied`.
	ReadError : [
		AlreadyReading,
		Busy,
		Closed,
		ConnectionReset,
		InvalidMaxBytes(U32),
		LimitExceedsMax({ requested : U32, max : U32 }),
		PermissionDenied,
		ReadFailed,
		Timeout,
		Unavailable,
	]

	## Why `read_exact!` did not fill the requested byte count.
	##
	## Carries the same causes as `ReadError` plus `UnexpectedEof` when the peer
	## ended the stream before all requested bytes arrived.
	ReadExactError : [
		AlreadyReading,
		Busy,
		Closed,
		ConnectionReset,
		InvalidMaxBytes(U32),
		LimitExceedsMax({ requested : U32, max : U32 }),
		PermissionDenied,
		ReadFailed,
		Timeout,
		Unavailable,
		UnexpectedEof,
	]

	## Why `write!` or `write_with!` did not finish writing the payload.
	##
	## `TooLarge` reports a payload above `max_write_bytes`. `AlreadyWriting`
	## means another task is already parked writing on this connection.
	## `BrokenPipe` means the write half was shut down or the peer closed its
	## receive side. `Closed` means `close!` closed this connection. A stub
	## connection returns `PermissionDenied`.
	WriteError : [
		AlreadyWriting,
		BrokenPipe,
		Closed,
		ConnectionReset,
		PermissionDenied,
		Timeout,
		TooLarge,
		Unavailable,
		WriteFailed,
	]

	## Why `shutdown_write!` could not half-close the write side.
	ShutdownError : [Closed, PermissionDenied, ShutdownFailed, Unavailable]

	## Why `close!` could not close the handle.
	CloseError : [PermissionDenied, Unavailable]

	## An open TCP stream connection.
	##
	## The handle is reference counted: copy it freely across the model and
	## tasks, and when the last copy is dropped the host closes the socket
	## automatically. Call `close!` when you want to close it immediately.
	Connection :: { handle : Resource.TcpConnection, local : Address, peer : Address }.{

		## The local endpoint bound for this connection.
		local_address : Connection -> Address
		local_address = |Connection.(conn)| conn.local

		## The remote peer endpoint of this connection.
		peer_address : Connection -> Address
		peer_address = |Connection.(conn)| conn.peer

		## Read up to `max_bytes` bytes from the stream, or `EndOfStream` when
		## the peer has closed its write half cleanly.
		##
		## Returns as soon as at least one byte is available; it does not wait
		## to fill `max_bytes`. Use `Milliseconds(0)` to poll already buffered
		## bytes without parking.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
		read! : Connection, ReadConfig => Try(ReadChunk, ReadError)
		read! = |Connection.(conn), config| {
			if (config.max_bytes == 0) return Err(InvalidMaxBytes(0))
			if (config.max_bytes > max_read_bytes) return Err(LimitExceedsMax({ requested: config.max_bytes, max: max_read_bytes }))
			perform_read!(conn.handle, config)
		}

		## Read exactly `count` bytes within one overall deadline.
		##
		## Loops across short reads until all `count` bytes arrive. If the peer
		## ends the stream before `count` bytes are received, returns
		## `UnexpectedEof`. `Milliseconds(0)` expires immediately with `Timeout`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
		read_exact! : Connection, ReadExactConfig => Try(List(U8), ReadExactError)
		read_exact! = |Connection.(conn), config| {
			if (config.count == 0) return Err(InvalidMaxBytes(0))
			if (config.count > max_read_bytes) return Err(LimitExceedsMax({ requested: config.count, max: max_read_bytes }))
			perform_read_exact!(conn.handle, config)
		}

		## Write all bytes using `default_write` (five-second deadline).
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
		write! : Connection, List(U8) => Try({}, WriteError)
		write! = |conn, bytes| conn.write_with!(default_write, bytes)

		## Write all bytes within the configured deadline.
		##
		## Loops across partial writes until the entire slice is handed to the
		## kernel or the deadline expires. Payloads above `max_write_bytes` are
		## refused with `TooLarge`. `Milliseconds(0)` expires immediately with
		## `Timeout`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
		write_with! : Connection, WriteConfig, List(U8) => Try({}, WriteError)
		write_with! = |Connection.(conn), config, bytes| {
			if (bytes.len() > max_write_bytes) return Err(TooLarge)
			perform_write!(conn.handle, config, bytes)
		}

		## Write UTF-8 text using `default_write`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
		write_str! : Connection, Str => Try({}, WriteError)
		write_str! = |conn, text| conn.write_str_with!(default_write, text)

		## Write UTF-8 text within the configured deadline.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
		write_str_with! : Connection, WriteConfig, Str => Try({}, WriteError)
		write_str_with! = |conn, config, text| conn.write_with!(config, text.to_utf8())

		## Half-close the write side of the connection, sending TCP FIN to the
		## peer while keeping the read side open.
		##
		## Calling `shutdown_write!` more than once on an open connection is
		## idempotent and returns `Ok({})`. Calling it after `close!` returns
		## `Closed`.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		shutdown_write! : Connection => Try({}, ShutdownError)
		shutdown_write! = |Connection.(conn)| perform_shutdown_write!(conn.handle)

		## Close the connection immediately and wake any parked `read!`,
		## `read_exact!`, or `write!` with `Closed`.
		##
		## Calling `close!` more than once is idempotent and returns `Ok({})`.
		## Dropping the last copy of the handle also closes the socket
		## automatically.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		close! : Connection => Try({}, CloseError)
		close! = |Connection.(conn)| perform_close!(conn.handle)

		## Resource-free connection value for pure tests.
		##
		## Effects made through this stub return `PermissionDenied`.
		stub : Connection
		stub = Connection.(
			{
				handle: Resource.Handle.stub({}),
				local: { ip: "0.0.0.0", port: 0 },
				peer: { ip: "0.0.0.0", port: 0 },
			},
		)
	}

	## An open TCP listening socket.
	##
	## The handle is reference counted: copy it freely, and when the last copy
	## is dropped the host closes the socket automatically. Call `close!` to
	## stop listening immediately and wake any parked `accept!` with `Closed`.
	Listener :: { handle : Resource.TcpListener, local : Address }.{

		## The local address this listener is bound to, including the port the
		## operating system chose when `listen!` was given port `0`.
		local_address : Listener -> Address
		local_address = |Listener.(listener)| listener.local

		## Wait for one incoming TCP connection.
		##
		## Parks until a peer connects or `timeout` expires. Use
		## `Milliseconds(0)` to poll without parking. Only one accept may run
		## at a time per listener; a second concurrent call returns
		## `AlreadyAccepting`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
		accept! : Listener, AcceptConfig => Try(Connection, AcceptError)
		accept! = |Listener.(listener), config| perform_accept!(listener.handle, config)

		## Close the listener immediately and wake any parked `accept!` with
		## `Closed`.
		##
		## Calling `close!` more than once is idempotent and returns `Ok({})`.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		close! : Listener => Try({}, CloseError)
		close! = |Listener.(listener)| perform_listener_close!(listener.handle)

		## Resource-free listener value for pure tests.
		##
		## Effects made through this stub return `PermissionDenied`.
		stub : Listener
		stub = Listener.(
			{
				handle: Resource.Handle.stub({}),
				local: { ip: "0.0.0.0", port: 0 },
			},
		)
	}

	## Opaque TCP authority supplied by `App.Io`, scoped by the app's declared
	## `TcpConnect`, `TcpListen`, `TcpLoopback`, and `TcpAny` entries.
	Network :: Resource.Authority.{

		## Private platform construction; no application can manufacture the argument.
		for_host : Resource.Authority -> Network
		for_host = |authority| Network.(authority)

		## Resolve a host if needed and open an outbound TCP connection.
		##
		## Checks declared permissions before any DNS lookup or socket call.
		## Port `0` returns `InvalidPort(0)`. `Milliseconds(0)` expires
		## immediately with `Timeout`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
		connect! : Network, ConnectRequest => Try(Connection, ConnectError)
		connect! = |Network.(authority), request| {
			if (request.port == 0) return Err(InvalidPort(0))
			perform_connect!(authority, request)
		}

		## Bind a TCP listener to a local IPv4 or IPv6 address.
		##
		## Pass port `0` (permitted under `TcpLoopback` or `TcpAny`) to let the
		## operating system choose an ephemeral port; read it back with
		## `listener.local_address()`.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		listen! : Network, Address => Try(Listener, ListenError)
		listen! = |Network.(authority), address| perform_listen!(authority, address)
	}
}

# --- Pure IPv4, IPv6, and DNS host parsing & formatting ----------------------

parse_ipv4 : Str -> Try(U32, [InvalidAddress])
parse_ipv4 = |text|
	match text.split_on(".") {
		[a, b, c, d] => {
			first = parse_octet(a)?
			second = parse_octet(b)?
			third = parse_octet(c)?
			fourth = parse_octet(d)?
			Ok(first.shl_wrap(24) + second.shl_wrap(16) + third.shl_wrap(8) + fourth)
		}
		_ => Err(InvalidAddress)
	}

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

format_ipv4 : U32 -> Str
format_ipv4 = |word| {
	octet = |shift| word.shr_zf_wrap(shift).to_u8_wrap().to_str()
	"${octet(24)}.${octet(16)}.${octet(8)}.${octet(0)}"
}

parse_ipv6 : Str -> Try({ hi : U64, lo : U64 }, [InvalidAddress])
parse_ipv6 = |text| {
	if (text.is_empty() or text.contains("[") or text.contains("]") or text.contains("%")) return Err(InvalidAddress)
	match text.split_on("::") {
		[single] => {
			groups = parse_ipv6_side(single)?
			if (groups.len() != 8) return Err(InvalidAddress)
			Ok(pack_ipv6_groups(groups))
		}
		[before, after] => {
			left = parse_ipv6_side(before)?
			right = parse_ipv6_side(after)?
			count = left.len() + right.len()
			if (count >= 8) return Err(InvalidAddress)
			full = left.concat(List.repeat(0, 8 - count)).concat(right)
			Ok(pack_ipv6_groups(full))
		}
		_ => Err(InvalidAddress)
	}
}

parse_ipv6_side : Str -> Try(List(U16), [InvalidAddress])
parse_ipv6_side = |raw|
	if raw.is_empty() {
		Ok([])
	} else {
		parse_hex_groups(raw.split_on(":"), [])
	}

parse_hex_groups : List(Str), List(U16) -> Try(List(U16), [InvalidAddress])
parse_hex_groups = |parts, out|
	match parts {
		[] => Ok(out)
		[first, .. as rest] => {
			bytes = first.to_utf8()
			if bytes.is_empty() or bytes.len() > 4 or !bytes.all(is_hex_byte) {
				Err(InvalidAddress)
			} else {
				value = List.fold(bytes, 0, |acc, byte| acc * 16 + U8.to_u16(hex_digit_value(byte)))
				parse_hex_groups(rest, out.append(value))
			}
		}
	}

is_hex_byte : U8 -> Bool
is_hex_byte = |byte|
	(byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f') or (byte >= 'A' and byte <= 'F')

hex_digit_value : U8 -> U8
hex_digit_value = |byte|
	if byte >= '0' and byte <= '9' {
		byte - '0'
	} else if byte >= 'a' and byte <= 'f' {
		byte - 'a' + 10
	} else {
		byte - 'A' + 10
	}

pack_ipv6_groups : List(U16) -> { hi : U64, lo : U64 }
pack_ipv6_groups = |groups| {
	at = |index| U16.to_u64(groups.get(index) ?? 0)
	hi = at(0).shl_wrap(48) + at(1).shl_wrap(32) + at(2).shl_wrap(16) + at(3)
	lo = at(4).shl_wrap(48) + at(5).shl_wrap(32) + at(6).shl_wrap(16) + at(7)
	{ hi, lo }
}

format_ipv6 : { hi : U64, lo : U64 } -> Str
format_ipv6 = |{ hi, lo }| {
	groups : List(U16)
	groups = [
		hi.shr_zf_wrap(48).to_u16_wrap(),
		hi.shr_zf_wrap(32).to_u16_wrap(),
		hi.shr_zf_wrap(16).to_u16_wrap(),
		hi.to_u16_wrap(),
		lo.shr_zf_wrap(48).to_u16_wrap(),
		lo.shr_zf_wrap(32).to_u16_wrap(),
		lo.shr_zf_wrap(16).to_u16_wrap(),
		lo.to_u16_wrap(),
	]

	# RFC 5952: compress the leftmost longest run of at least two zero groups.
	var $best_start = 8
	var $best_len = 0
	var $cur_start = 0
	var $cur_len = 0
	var $i = 0
	while $i < 8 {
		group = groups.get($i) ?? 0
		if group == 0 {
			if $cur_len == 0 {
				$cur_start = $i
			}
			$cur_len = $cur_len + 1
			if $cur_len > $best_len {
				$best_start = $cur_start
				$best_len = $cur_len
			}
		} else {
			$cur_len = 0
		}
		$i = $i + 1
	}

	if $best_len < 2 {
		Str.join_with(groups.map(format_hex_u16), ":")
	} else {
		left_groups = groups.sublist({ start: 0, len: $best_start }).map(format_hex_u16)
		right_start = $best_start + $best_len
		right_groups = groups.sublist({ start: right_start, len: 8 - right_start }).map(format_hex_u16)
		"${Str.join_with(left_groups, ":")}::${Str.join_with(right_groups, ":")}"
	}
}

format_hex_u16 : U16 -> Str
format_hex_u16 = |value|
	if value == 0 {
		"0"
	} else {
		var $digits = []
		for shift in [12, 8, 4, 0] {
			nibble = U16.to_u8_wrap(value.shr_zf_wrap(shift) % 16)
			if nibble != 0 or !$digits.is_empty() {
				ch = if (nibble < 10) '0' + nibble else 'a' + (nibble - 10)
				$digits = $digits.append(ch)
			}
		}
		Str.from_utf8_lossy($digits)
	}

validate_dns_name : Str -> Try(Str, [InvalidHost])
validate_dns_name = |raw| {
	bytes = raw.to_utf8()
	if bytes.is_empty() or bytes.len() > 253 {
		return Err(InvalidHost)
	}
	if bytes.any(|byte| byte > 0x7F) {
		return Err(InvalidHost)
	}
	# All-digits-and-dots spellings must be valid IPv4, never DNS hostnames.
	if bytes.all(|byte| (byte >= '0' and byte <= '9') or byte == '.') {
		return Err(InvalidHost)
	}
	lower = raw.with_ascii_lowercased()
	if lower.split_on(".").all(is_dns_label) {
		Ok(lower)
	} else {
		Err(InvalidHost)
	}
}

is_dns_label : Str -> Bool
is_dns_label = |label| {
	bytes = label.to_utf8()
	match (bytes.first(), bytes.last()) {
		(Ok(first), Ok(last)) =>
			bytes.len() <= 63
				and is_ascii_alphanumeric(first)
				and is_ascii_alphanumeric(last)
				and bytes.all(|byte| is_ascii_alphanumeric(byte) or byte == '-')
		_ => Bool.False
	}
}

is_ascii_alphanumeric : U8 -> Bool
is_ascii_alphanumeric = |byte|
	(byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9')

# --- Private host adapter implementations ------------------------------------

from_host_address : Host.TcpAddress -> Tcp.Address
from_host_address = |{ ip, port }| { ip: Tcp.Ip.(ip), port }

from_host_connected : Host.TcpConnected -> Tcp.Connection
from_host_connected = |connected|
	Tcp.Connection.(
		{
			handle: connected.handle,
			local: from_host_address(connected.local),
			peer: from_host_address(connected.peer),
		},
	)

perform_connect! : Resource.Authority, Tcp.ConnectRequest => Try(Tcp.Connection, Tcp.ConnectError)
perform_connect! = |authority, request| {
	Tcp.Host.(host) = request.host
	match Host.tcp_connect!(authority, { host, port: request.port, timeout: request.timeout, nodelay: request.nodelay }) {
		Ok(connected) => Ok(from_host_connected(connected))
		Err(AccessRefused) => Err(AccessRefused)
		Err(AddressUnavailable) => Err(AddressUnavailable)
		Err(ConnectFailed) => Err(ConnectFailed)
		Err(ConnectionRefused) => Err(ConnectionRefused)
		Err(ConnectionReset) => Err(ConnectionReset)
		Err(HostNotFound) => Err(HostNotFound)
		Err(InvalidPort(port)) => Err(InvalidPort(port))
		Err(NoRoute) => Err(Unreachable)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(ResourceLimit) => Err(ResourceLimit)
		Err(Timeout) => Err(Timeout)
		Err(Unavailable) => Err(Unavailable)
	}
}

perform_listen! : Resource.Authority, Tcp.Address => Try(Tcp.Listener, Tcp.ListenError)
perform_listen! = |authority, { ip: Tcp.Ip.(ip), port }|
	match Host.tcp_listen!(authority, { ip, port }) {
		Ok(bound) => Ok(Tcp.Listener.({ handle: bound.handle, local: from_host_address(bound.local) }))
		Err(AccessRefused) => Err(AccessRefused)
		Err(AddressInUse) => Err(AddressInUse)
		Err(AddressUnavailable) => Err(AddressUnavailable)
		Err(ListenFailed) => Err(ListenFailed)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(ResourceLimit) => Err(ResourceLimit)
		Err(Unavailable) => Err(Unavailable)
	}

perform_accept! : Resource.TcpListener, Tcp.AcceptConfig => Try(Tcp.Connection, Tcp.AcceptError)
perform_accept! = |listener, config|
	match Host.tcp_listener_accept!({ listener, timeout: config.timeout, nodelay: config.nodelay }) {
		Ok(connected) => Ok(from_host_connected(connected))
		Err(AcceptFailed) => Err(AcceptFailed)
		Err(AlreadyAccepting) => Err(AlreadyAccepting)
		Err(Closed) => Err(Closed)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(ResourceLimit) => Err(ResourceLimit)
		Err(Timeout) => Err(Timeout)
		Err(Unavailable) => Err(Unavailable)
	}

perform_listener_close! : Resource.TcpListener => Try({}, Tcp.CloseError)
perform_listener_close! = |listener|
	match Host.tcp_listener_close!(listener) {
		Ok({}) => Ok({})
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(Unavailable) => Err(Unavailable)
	}

perform_read! : Resource.TcpConnection, Tcp.ReadConfig => Try(Tcp.ReadChunk, Tcp.ReadError)
perform_read! = |connection, config|
	match Host.tcp_read!({ connection, timeout: config.timeout, max_bytes: config.max_bytes, exact: Bool.False }) {
		Ok(Bytes(bytes)) => Ok(Bytes(bytes))
		Ok(EndOfStream) => Ok(EndOfStream)
		Err(AlreadyReading) => Err(AlreadyReading)
		Err(Busy) => Err(Busy)
		Err(Closed) => Err(Closed)
		Err(ConnectionReset) => Err(ConnectionReset)
		Err(InvalidMaxBytes(count)) => Err(InvalidMaxBytes(count))
		Err(LimitExceedsMax(limit)) => Err(LimitExceedsMax(limit))
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(ReadFailed) => Err(ReadFailed)
		Err(Timeout) => Err(Timeout)
		Err(Unavailable) => Err(Unavailable)
		Err(UnexpectedEof) => Err(ReadFailed)
	}

perform_read_exact! : Resource.TcpConnection, Tcp.ReadExactConfig => Try(List(U8), Tcp.ReadExactError)
perform_read_exact! = |connection, config|
	match Host.tcp_read!({ connection, timeout: config.timeout, max_bytes: config.count, exact: Bool.True }) {
		Ok(Bytes(bytes)) => Ok(bytes)
		Ok(EndOfStream) => Err(UnexpectedEof)
		Err(AlreadyReading) => Err(AlreadyReading)
		Err(Busy) => Err(Busy)
		Err(Closed) => Err(Closed)
		Err(ConnectionReset) => Err(ConnectionReset)
		Err(InvalidMaxBytes(count)) => Err(InvalidMaxBytes(count))
		Err(LimitExceedsMax(limit)) => Err(LimitExceedsMax(limit))
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(ReadFailed) => Err(ReadFailed)
		Err(Timeout) => Err(Timeout)
		Err(Unavailable) => Err(Unavailable)
		Err(UnexpectedEof) => Err(UnexpectedEof)
	}

perform_write! : Resource.TcpConnection, Tcp.WriteConfig, List(U8) => Try({}, Tcp.WriteError)
perform_write! = |connection, config, bytes|
	match Host.tcp_write!({ connection, timeout: config.timeout, bytes }) {
		Ok({}) => Ok({})
		Err(AlreadyWriting) => Err(AlreadyWriting)
		Err(BrokenPipe) => Err(BrokenPipe)
		Err(Closed) => Err(Closed)
		Err(ConnectionReset) => Err(ConnectionReset)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(Timeout) => Err(Timeout)
		Err(TooLarge) => Err(TooLarge)
		Err(Unavailable) => Err(Unavailable)
		Err(WriteFailed) => Err(WriteFailed)
	}

perform_shutdown_write! : Resource.TcpConnection => Try({}, Tcp.ShutdownError)
perform_shutdown_write! = |connection|
	match Host.tcp_shutdown_write!(connection) {
		Ok({}) => Ok({})
		Err(Closed) => Err(Closed)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(ShutdownFailed) => Err(ShutdownFailed)
		Err(Unavailable) => Err(Unavailable)
	}

perform_close! : Resource.TcpConnection => Try({}, Tcp.CloseError)
perform_close! = |connection|
	match Host.tcp_close!(connection) {
		Ok({}) => Ok({})
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(Unavailable) => Err(Unavailable)
	}

# --- Pure unit tests ---------------------------------------------------------

## IPv4 loopback, unspecified, and maximum addresses round-trip.
expect {
	a = Tcp.Ip.from_str("127.0.0.1")?
	b = Tcp.Ip.from_str("0.0.0.0")?
	c = Tcp.Ip.from_str("255.255.255.255")?
	[a.to_str(), b.to_str(), c.to_str()] == ["127.0.0.1", "0.0.0.0", "255.255.255.255"]
}

## IPv6 addresses parse and format in RFC 5952 canonical lowercase form.
expect {
	cases = [
		("::", "::"),
		("::1", "::1"),
		("0:0:0:0:0:0:0:1", "::1"),
		("2001:0DB8:0000:0000:0000:0000:0000:0001", "2001:db8::1"),
		("2001:db8::", "2001:db8::"),
		("fe80::1", "fe80::1"),
		("2001:db8:0:1:1:1:1:1", "2001:db8:0:1:1:1:1:1"),
		("2001:0:0:1:0:0:0:1", "2001:0:0:1::1"),
		("2001:0:0:1:0:0:1:1", "2001::1:0:0:1:1"),
		("1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8"),
	]
	cases.all(
		|(input, expected)| match Tcp.Ip.from_str(input) {
			Ok(ip) => ip.to_str() == expected and Tcp.Ip.from_str(ip.to_str()) == Ok(ip)
			Err(_) => Bool.False
		},
	)
}

## Parsed and quoted IPv6 addresses compare equally and share a hash.
expect {
	parsed = Tcp.Ip.from_str("0:0:0:0:0:0:0:1")?
	quoted : Tcp.Ip
	quoted = "::1"
	parsed == quoted and Dict.single(parsed, "ok").get(quoted) == Ok("ok")
}

## Malformed IP addresses are rejected without silent repair.
expect [
	"",
	"localhost",
	"127.0.0",
	"127.0.0.1.1",
	"256.0.0.1",
	"010.0.0.1",
	"+1.0.0.1",
	"[::1]",
	"fe80::1%eth0",
	":::",
	"1::2::3",
	"1:2:3:4:5:6:7:8:9",
	"1:2:3:4:5:6:7:8::",
	":1::2",
	"1::2:",
	"12345::1",
	"gggg::1",
].all(|bad| Tcp.Ip.from_str(bad) == Err(InvalidAddress))

## Quoted IP validation reports the rejected spelling.
expect match Tcp.Ip.from_quote("256.0.0.1") {
	Err(BadQuotedBytes(message)) => message.contains("256.0.0.1")
	Ok(_) => Bool.False
}

## TCP hosts accept DNS names (normalized to lowercase), IPv4, and IPv6.
expect {
	dns = Tcp.Host.from_str("Lobby.Example.COM")?
	v4 = Tcp.Host.from_str("127.0.0.1")?
	v6 = Tcp.Host.from_str("0:0:0:0:0:0:0:1")?
	quoted : Tcp.Host
	quoted = "lobby.example.com"
	ip_wrapped = Tcp.Host.from_ip("::1")
	dns.to_str() == "lobby.example.com"
		and dns == quoted
		and Dict.single(dns, 1).get(quoted) == Ok(1)
		and v4.to_str() == "127.0.0.1"
		and v6 == ip_wrapped
		and v6.to_str() == "::1"
}

## Malformed hostnames, bracketed IPv6, and malformed IPv4 are rejected as TCP hosts.
expect [
	"",
	".example.com",
	"example.com.",
	"a..b",
	"-bad.example.com",
	"bad-.example.com",
	"has space.example",
	"has_underscore.example",
	"256.0.0.1",
	"010.0.0.1",
	"127.0.0",
	"[::1]",
	"http://example.com",
	"example.com:80",
	"café.example",
].all(|bad| Tcp.Host.from_str(bad) == Err(InvalidHost))

## Quoted host validation reports the rejected spelling.
expect match Tcp.Host.from_quote("bad host") {
	Err(BadQuotedBytes(message)) => message.contains("bad host")
	Ok(_) => Bool.False
}

## Stub handles carry neutral endpoints.
expect {
	Tcp.Connection.stub.local_address() == { ip: "0.0.0.0", port: 0 }
		and Tcp.Connection.stub.peer_address() == { ip: "0.0.0.0", port: 0 }
		and Tcp.Listener.stub.local_address() == { ip: "0.0.0.0", port: 0 }
}

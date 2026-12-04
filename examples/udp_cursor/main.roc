## Share mouse positions between two local instances. Run one with
## `--udp-port 7001 --udp-peer 7002` and the other with those ports reversed;
## Escape quits. With no arguments, one instance sends to itself.
##
## This example shows immediate UDP sends, a Task for receiving data that may
## wait, and Messages that carry received batches back to `update!`.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Color
import rr.Draw
import rr.Task
import rr.Text
import rr.Udp
import rr.Math

## State retained between updates: the socket and peer address, whether a
## receive Task is active, the latest local and peer pointers, send/receive
## counts, and prepared labels. This is enough to continue one receive at a
## time and draw the most recently reported positions.
Model : {
	socket : Udp.Socket,
	peer : Udp.Address,
	listener : Listener,

	## The peer's last known pointer, once one has arrived.
	peer_pointer : Try(Math.Vec2, [NothingYet]),
	received : U64,
	dropped : U64,

	## This instance's own pointer, kept so `render!` can draw the position
	## that was sent beside the one that arrived.
	pointer : Math.Vec2,
	title : Text.Prepared,
	subtitle : Text.Prepared,
	hint : Text.Prepared,
}

Listener : [ReadyToReceive, Receiving]

Msg : [Arrived(List(Udp.Datagram)), ReceiveFailed(Udp.ReceiveError)]

program = { init!, update!, render! }

init! : App.Init(Model, [FontUnavailable, ResourceLimit, BindFailed(Udp.BindError)])
init! = App.init_for_args(
	# Both instances, and a lone instance talking to itself, stay on this
	# machine, so loopback is all the network this example declares.
	|_args| {
		title: "RocRay UDP Cursor",
		frame_pacing: Capped(60),
		permissions: [UdpLoopback],
	},
	|io| {
		args = io.read_args!()
		font = Draw.read_builtin_font!()
		port = flag_port(args, { flag: "--udp-port", default_port: 0 })
		socket = io.udp().bind!({ ip: "127.0.0.1", port }) ? BindFailed
		local = socket.local_address()

		# With no `--udp-peer`, the peer is this instance itself. The datagrams
		# make a real round trip through the operating system, so a lone run
		# exercises the same code two instances would.
		peer_port = flag_port(args, { flag: "--udp-peer", default_port: local.port })
		Ok({
			socket,
			peer: { ip: "127.0.0.1", port: peer_port },
			listener: ReadyToReceive,
			peer_pointer: Err(NothingYet),
			received: 0,
			dropped: 0,
			pointer: { x: 0, y: 0 },
			title: Text.Run.{ content: "Two pointers, one socket", font, size: 26 }.prepare!()?,
			subtitle: Text.Run.{ content: "sending is an ordinary line of update!; receiving waits, so it lives in a task", font, size: 15 }.prepare!()?,
			hint: Text.Run.{ content: "--udp-port / --udp-peer  pair two instances        ESC  quit", font, size: 14, spacing: 2.0 }.prepare!()?,
		})
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	# One listener at a time. It answered this cycle, or has never run, so
	# start the next one; in between, datagrams wait in the operating system.
	socket = model.socket
	if model.listener == ReadyToReceive {
		Task.spawn!(
			input,
			|| match socket.receive!({}) {
				Ok(datagrams) => Arrived(datagrams)
				Err(err) => ReceiveFailed(err)
			},
		)
	}

	# Sending is not a waiting effect, so this is an ordinary line of `update!`
	# rather than another task. A full send buffer means this frame's position
	# never left, which for a position update is the right outcome: the next
	# frame carries a newer one anyway.
	pointer = Math.Vec2.{ x: input.devices.mouse.x, y: input.devices.mouse.y }
	dropped = match socket.send!(model.peer, encode(pointer)) {
		Ok({}) => model.dropped
		Err(_) => model.dropped + 1
	}

	next = List.fold(input.messages, { ..model, dropped }, apply_message)
	Ok({ ..next, listener: listener_after(input.messages), pointer })
}

listener_after : List(Msg) -> Listener
listener_after = |messages|
	match messages {
		[] => Receiving
		[_, ..] => ReadyToReceive
	}

## An outstanding receive keeps its slot.
expect listener_after([]) == Receiving

## A delivered result frees the receive slot for the next cycle.
expect listener_after([Arrived([])]) == ReadyToReceive

## Fold one delivered message into the model.
##
## Only the newest datagram in a batch is kept. A pointer is a state sample,
## not an event: three positions that arrived in one frame describe one
## pointer, and the last of them is where it is now.
apply_message : Model, Msg -> Model
apply_message = |model, message|
	match message {
		ReceiveFailed(_) => model
		Arrived(datagrams) =>
			match datagrams.last() {
				Err(_) => model
				Ok(datagram) =>
					match decode(datagram.bytes) {
						Err(_) => { ..model, received: model.received + datagrams.len() }
						Ok(pointer) => {
							..model,
							peer_pointer: Ok(pointer),
							received: model.received + datagrams.len(),
						}
					}
			}
	}

## Two big-endian `U16`s. Negative or off-screen coordinates clamp rather than
## wrap, so a pointer dragged off the window edge stops at it.
encode : Math.Vec2 -> List(U8)
encode = |pointer| {
	coordinate = |value| {
		clamped = F32.min(F32.max(value, 0), 65535)
		whole = F32.to_u64_try(clamped) ?? crash "udp_cursor.encode: clamped coordinate did not fit U64"
		U64.to_u16_wrap(whole)
	}
	x = coordinate(pointer.x)
	y = coordinate(pointer.y)
	[U16.to_u8_wrap(x / 256), U16.to_u8_wrap(x), U16.to_u8_wrap(y / 256), U16.to_u8_wrap(y)]
}

## The inverse. A payload that is not four bytes is not ours: the socket is
## reachable by anything on the machine, so a malformed datagram is ordinary
## input to be refused, not an error.
decode : List(U8) -> Try(Math.Vec2, [Malformed])
decode = |bytes|
	match bytes {
		[x_high, x_low, y_high, y_low] =>
			Ok({ x: U8.to_f32(x_high) * 256 + U8.to_f32(x_low), y: U8.to_f32(y_high) * 256 + U8.to_f32(y_low) })
		_ => Err(Malformed)
	}

## Round-trip the pointer at the origin.
expect decode(encode({ x: 0, y: 0 })) == Ok({ x: 0, y: 0 })

## Round-trip a typical pointer position.
expect decode(encode({ x: 640, y: 360 })) == Ok({ x: 640, y: 360 })

## Round-trip a pointer at the far edge of the window.
expect decode(encode({ x: 1919, y: 1079 })) == Ok({ x: 1919, y: 1079 })

## Sub-pixel positions truncate; the pointer is drawn on a whole pixel anyway.
expect decode(encode({ x: 12.75, y: 4.25 })) == Ok({ x: 12, y: 4 })

## Off-screen clamps instead of wrapping, so a pointer never jumps to the far side.
expect decode(encode({ x: -50, y: 999999 })) == Ok({ x: 0, y: 65535 })

## Refuse a truncated pointer.
expect decode([1, 2, 3]) == Err(Malformed)

## Refuse an empty datagram.
expect decode([]) == Err(Malformed)

## The last valid decimal argument following the named flag.
flag_port : List(Str), { flag : Str, default_port : U16 } -> U16
flag_port = |args, options|
	match args {
		[name, .. as rest] if name == options.flag =>
			match rest {
				[text, .. as following] =>
					match U16.from_str(text) {
						Ok(port) => flag_port(following, { ..options, default_port: port })
						Err(_) => flag_port(rest, options)
					}
				[] => options.default_port
			}
		[_, .. as rest] => flag_port(rest, options)
		[] => options.default_port
	}

## Read an explicit port.
expect flag_port(["--udp-port", "7001"], { flag: "--udp-port", default_port: 0 }) == 7001

## Use the default when the number exceeds the port range.
expect flag_port(["--udp-port", "70000"], { flag: "--udp-port", default_port: 0 }) == 0

## Use the default when the value contains a letter.
expect flag_port(["--udp-port", "x"], { flag: "--udp-port", default_port: 5 }) == 5

## Use the default when the flag has no value.
expect flag_port(["--udp-port"], { flag: "--udp-port", default_port: 5 }) == 5

## Use the default when the flag is absent.
expect flag_port([], { flag: "--udp-port", default_port: 5 }) == 5

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	size = frame.read_size!()
	frame.rectangle_gradient_v!({ x: 0, y: 0, width: size.width, height: size.height, color_top: bg_top, color_bottom: bg_bottom })
	draw_grid!(frame, size)

	# The peer's pointer first, so this instance's own crosshair stays on top
	# of it when the two overlap -- which is exactly what a lone run looks like.
	match model.peer_pointer {
		Err(NothingYet) => draw_searching!(frame, { size, received: model.received })
		Ok(pointer) => draw_pointer!(frame, { pointer, color: accent_peer, label: "peer", radius: 22 })
	}
	draw_pointer!(frame, { pointer: model.pointer, color: accent_local, label: "you", radius: 13 })

	model.title.draw!(frame, { position: { x: 44, y: 36 }, color: ink })
	model.subtitle.draw!(frame, { position: { x: 44, y: 72 }, color: muted })

	local = model.socket.local_address()
	frame.rounded_rectangle!({ x: 44, y: 112, width: 384, height: 96, radius: 0.12, segments: 8, style: Draw.filled_and_outlined({ fill: card, outline: card_edge, thickness: 1 }) })
	frame.text_at!({ position: { x: 64, y: 126 }, text: "bound", size: 13, color: faint })
	frame.text_at!({ position: { x: 64, y: 144 }, text: "${local.ip.to_str()}:${local.port.to_str()}", size: 17, color: accent_local })
	frame.text_at!({ position: { x: 232, y: 126 }, text: "peer", size: 13, color: faint })
	frame.text_at!({ position: { x: 232, y: 144 }, text: "${model.peer.ip.to_str()}:${model.peer.port.to_str()}", size: 17, color: accent_peer })
	frame.text_at!({ position: { x: 64, y: 178 }, text: "${U64.to_str(model.received)} received", size: 14, color: muted })
	frame.text_at!({ position: { x: 232, y: 178 }, text: "${U64.to_str(model.dropped)} not sent", size: 14, color: if (model.dropped == 0) muted else accent_bad })

	model.hint.draw!(frame, { position: { x: 44, y: size.height - 40 }, color: faint })
	Ok({})
}

## A faint square grid, so a pointer moving over it reads as motion rather than
## as a circle floating in the dark.
draw_grid! : Draw.Frame, Math.Size => {}
draw_grid! = |frame, size| {
	for index in 0.U64..<32 {
		offset = U64.to_f32(index) * 40
		if offset <= size.width {
			frame.line!({ start: { x: offset, y: 0 }, end: { x: offset, y: size.height }, stroke: Stroke({ color: grid, thickness: 1 }) })
		}
		if offset <= size.height {
			frame.line!({ start: { x: 0, y: offset }, end: { x: size.width, y: offset }, stroke: Stroke({ color: grid, thickness: 1 }) })
		}
	}
}

## One pointer: a soft glow, a ring, and a crosshair with its name.
draw_pointer! : Draw.Frame, { pointer : Math.Vec2, color : Color.Rgba, label : Str, radius : F32 } => {}
draw_pointer! = |frame, { pointer: at, color, label, radius }| {
	frame.circle_gradient!({ center: at, radius: radius * 2.6, color_inner: Color.with_alpha(color, 40), color_outer: Color.with_alpha(color, 0) })
	frame.circle!({ center: at, radius: radius, style: Draw.outlined(color, 2) })
	frame.line!({ start: { x: at.x - radius - 8, y: at.y }, end: { x: at.x - radius + 2, y: at.y }, stroke: Stroke({ color: color, thickness: 1.5 }) })
	frame.line!({ start: { x: at.x + radius - 2, y: at.y }, end: { x: at.x + radius + 8, y: at.y }, stroke: Stroke({ color: color, thickness: 1.5 }) })
	frame.text_at!({ position: { x: at.x + radius + 12, y: at.y - 8 }, text: label, size: 14, color: color })
}

## Nothing has arrived yet: a comet turning on the received count, so the
## waiting state is visibly alive rather than a line of grey text.
draw_searching! : Draw.Frame, { size : Math.Size, received : U64 } => {}
draw_searching! = |frame, { size, received }| {
	center = { x: size.width * 0.5, y: size.height * 0.55 }
	turn = U64.to_f32(received % 360) * 0.12
	frame.circle!({ center: center, radius: 26, style: Draw.outlined(Color.with_alpha(accent_peer, 50), 1.5) })
	List.for_each!(
		spinner_dots,
		|dot| {
			angle = turn - dot.lag
			frame.circle!({
				center: { x: center.x + 26 * F32.cos(angle), y: center.y + 26 * F32.sin(angle) },
				radius: dot.radius,
				style: Draw.filled(Color.with_alpha(accent_peer, dot.alpha)),
			})
		},
	)
	frame.text_at!({ position: { x: center.x - 78, y: center.y + 44 }, text: "waiting for the peer...", size: 15, color: muted })
}

spinner_dots : List({ lag : F32, radius : F32, alpha : U8 })
spinner_dots = [
	{ lag: 0, radius: 4.0, alpha: 255 },
	{ lag: 0.3, radius: 3.4, alpha: 190 },
	{ lag: 0.6, radius: 2.8, alpha: 135 },
	{ lag: 0.9, radius: 2.2, alpha: 85 },
	{ lag: 1.2, radius: 1.7, alpha: 45 },
]

bg_top = Color.from_hex_rgb(0x0b0e17)

bg_bottom = Color.from_hex_rgb(0x151b2a)

grid = Color.from_hex_rgba(0xffffff14)

card = Color.from_hex_rgb(0x171d2b)

card_edge = Color.from_hex_rgb(0x2a3348)

ink = Color.from_hex_rgb(0xe8ecf5)

muted = Color.from_hex_rgb(0x8a97b0)

faint = Color.from_hex_rgb(0x5c6880)

accent_local = Color.from_hex_rgb(0x6fb3e0)

accent_peer = Color.from_hex_rgb(0xf2c777)

accent_bad = Color.from_hex_rgb(0xef7d7d)

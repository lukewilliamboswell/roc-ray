## Displays an image dropped onto the window; press Escape to quit. This
## example shows one-time dropped-file input, tasks that read without pausing
## drawing, messages that return the bytes to `update!`, and texture creation.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Assets
import rr.Color
import rr.Draw
import rr.Devices
import rr.Files
import rr.Math
import rr.Task
import rr.Text

## The Model keeps the current status, decoded texture, overflow warning, and
## font and prepared title between updates. The dropped path itself is handled
## when it arrives; only information needed for later progress and drawing is
## retained.
Model : {
	font : Text.Font,
	title : Text.Prepared,
	subtitle : Text.Prepared,
	empty_hint : Text.Prepared,
	overflow_hint : Text.Prepared,
	footer : Text.Prepared,
	status : Status,
	image : [NoImage, Shown(Assets.Texture)],
	drop_status : Devices.Status,
}

## What the viewer is doing with the most recent drop.
DropProblem : [AccessDenied, ReadRefused(Files.ReadBytesError), Unrecognized, DecodeRefused([TextureLoadFailed, ResourceLimit])]

Status : [WaitingForDrop, Reading(Str), Showing({ path : Str, position : Math.Vec2 }), Refused({ path : Str, problem : DropProblem })]

Msg : [Opened({ path : Str, position : Math.Vec2, result : Try(List(U8), Files.ReadBytesError) })]

program = { init!, update!, render! }

window_size : { width : I32, height : I32 }
window_size = { width: 900, height: 620 }

window_height : F32
window_height = window_size.height.to_f32()

## Where the image goes. Everything else is a line of text above or below it.
canvas : Math.Rect
canvas = Math.rect(40, 120, window_size.width.to_f32() - 80, window_height - 200)

init! : App.Init(Model, [FontUnavailable, ResourceLimit])
init! = App.init(
	{
		title: "RocRay Drop Viewer",
		size: window_size,
		frame_pacing: Capped(120),
	},
	|_io| {
		font = Draw.read_builtin_font!()
		Ok({
			font,
			title: Text.Run.{ content: "Drop Viewer", font, size: 28 }.prepare!()?,
			subtitle: Text.Run.{ content: "A dropped file, read in a task and decoded into a texture", font, size: 15 }.prepare!()?,
			empty_hint: Text.Run.{ content: "Drop a PNG, JPEG, GIF, QOI or BMP file here", font, size: 18 }.prepare!()?,
			overflow_hint: Text.Run.{ content: "That drop carried more than 64 files; only the first 64 were delivered", font, size: 16 }.prepare!()?,
			footer: Text.Run.{ content: "Drag a file onto the window  |  ESC quits", font, size: 14 }.prepare!()?,
			status: WaitingForDrop,
			image: NoImage,
			drop_status: Complete,
		})
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	# One dropped path starts one read. If several files are dropped, the app
	# displays the result whose message arrives last.
	# The user dropping a file is what lets the app read it: `accept_drop!`
	# turns this cycle's dropped path into a handle on exactly that file,
	# with no permission declared. A path it refuses is reported, not dropped
	# on the floor, so the status never waits for a read that was not started.
	files = io.files()
	var $requested = model.status
	for drop in input.dropped {
		match files.accept_drop!(drop.path) {
			Ok(item) => {
				Task.spawn!(input, || Opened({ path: drop.path, position: Math.vec2(drop.position.x, drop.position.y), result: item.read_bytes!() }))
				$requested = Reading(drop.path)
			}
			Err(PermissionDenied) => {
				$requested = Refused({ path: drop.path, problem: AccessDenied })
			}
		}
	}
	requested = $requested

	# Decoding is a host-state change, so it belongs here rather than in the
	# task. `plan` decides what each message means without performing anything,
	# which is the part the expects below exercise.
	opened = List.fold(input.messages, { status: requested, decode: NoDecode }, apply_message)
	next = match opened.decode {
		NoDecode => { status: opened.status, image: model.image }
		Decode({ path, position, format, bytes }) =>
			match Assets.decode_texture!({ format, bytes }) {
				Ok(texture) => { status: Showing({ path, position }), image: Shown(texture) }
				Err(reason) => { status: Refused({ path, problem: DecodeRefused(reason) }), image: model.image }
			}
	}

	Ok({
		..model,
		status: next.status,
		image: next.image,
		drop_status: if input.dropped.is_empty() {
			model.drop_status
		} else {
			input.dropped_status
		},
	})
}

## Converts one delivered read into the next status and an optional decode.
Pending : { status : Status, decode : [NoDecode, Decode({ path : Str, position : Math.Vec2, format : Assets.ImageFormat, bytes : List(U8) })] }

apply_message : Pending, Msg -> Pending
apply_message = |pending, Opened({ path, position, result })|
	match result {
		Ok(bytes) =>
			match format_of(bytes) {
				Ok(format) => { status: pending.status, decode: Decode({ path, position, format, bytes }) }
				Err(Unrecognized) => { status: Refused({ path, problem: Unrecognized }), decode: NoDecode }
			}
		Err(reason) => { status: Refused({ path, problem: ReadRefused(reason) }), decode: NoDecode }
	}

describe_read : Files.ReadBytesError -> Str
describe_read = |reason|
	match reason {
		NotFound => "not found"
		PermissionDenied => "file access was not granted"
		PathInvalid => "the path was refused"
		ReadFailed => "could not be read"
		Busy => "the host was busy"
		Unavailable => "reads are unavailable"
		TooLarge => "larger than the host will read"
	}

## Select a decoder from the file signature. The path need not have an extension.
format_of : List(U8) -> Try(Assets.ImageFormat, [Unrecognized])
format_of = |bytes|
	match bytes {
		[0x89, 0x50, 0x4e, 0x47, ..] => Ok(Png)
		[0xff, 0xd8, 0xff, ..] => Ok(Jpeg)
		[0x47, 0x49, 0x46, ..] => Ok(Gif)
		[0x71, 0x6f, 0x69, 0x66, ..] => Ok(Qoi)
		[0x42, 0x4d, ..] => Ok(Bmp)
		_ => Err(Unrecognized)
	}

## A PNG starts with the PNG signature.
expect format_of([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a]) == Ok(Png)

## The JPEG marker selects the JPEG decoder.
expect format_of([0xff, 0xd8, 0xff, 0xe0]) == Ok(Jpeg)

## The GIF header selects a static image decode.
expect format_of([0x47, 0x49, 0x46]) == Ok(Gif)

## The four QOI bytes select that format.
expect format_of([0x71, 0x6f, 0x69, 0x66]) == Ok(Qoi)

## A bitmap starts with BM.
expect format_of([0x42, 0x4d]) == Ok(Bmp)

## Other bytes have no matching image format.
expect format_of([1, 2, 3, 4]) == Err(Unrecognized)

## A short file cannot be mistaken for a long signature.
expect format_of([0x89, 0x50]) == Err(Unrecognized)

## A successful read asks for a decode and leaves the status alone until the
## decode has happened, so the viewer never claims to be showing a file it has
## not decoded yet.
expect
	apply_message(
		{ status: Reading("/home/example/holiday.png"), decode: NoDecode },
		Opened({ path: "/home/example/holiday.png", position: { x: 10, y: 20 }, result: Ok([0x89, 0x50, 0x4e, 0x47]) }),
	)
		.status
		== Reading("/home/example/holiday.png")

## A failed read names the path so the user can identify the selected file.
expect
	apply_message(
		{ status: Reading("/home/example/gone.png"), decode: NoDecode },
		Opened({ path: "/home/example/gone.png", position: Math.zero, result: Err(NotFound) }),
	)
		.status
		== Refused({ path: "/home/example/gone.png", problem: ReadRefused(NotFound) })

## Reject unrecognized bytes before asking `Assets` to decode them.
expect
	apply_message(
		{ status: Reading("/home/example/notes.txt"), decode: NoDecode },
		Opened({ path: "/home/example/notes.txt", position: Math.zero, result: Ok([104, 101, 108, 108, 111]) }),
	)
		.status
		== Refused({ path: "/home/example/notes.txt", problem: Unrecognized })

## A later failed read clears an earlier pending decode in the same cycle.
expect {
	pending = apply_message(
		{ status: WaitingForDrop, decode: NoDecode },
		Opened({ path: "photo.png", position: Math.zero, result: Ok([0x89, 0x50, 0x4e, 0x47]) }),
	)
	latest = apply_message(pending, Opened({ path: "gone.png", position: Math.zero, result: Err(NotFound) }))
	{ status: latest.status, decode: latest.decode } == {
		status: Refused({ path: "gone.png", problem: ReadRefused(NotFound) }),
		decode: NoDecode,
	}
}

## The shared surface palette, so the frame, the status line and the hint all
## belong to one dark theme.
theme : { bg : Color.Rgba, panel : Color.Rgba, edge : Color.Rgba, ink : Color.Rgba, muted : Color.Rgba, faint : Color.Rgba, accent : Color.Rgba, ok : Color.Rgba, warn : Color.Rgba }
theme = {
	bg: Color.from_hex_rgb(0x0e1420),
	panel: Color.from_hex_rgb(0x141d2f),
	edge: Color.from_hex_rgb(0x25314b),
	ink: Color.from_hex_rgb(0xe6ecf5),
	muted: Color.from_hex_rgb(0x8fa0bd),
	faint: Color.from_hex_rgb(0x5c6b87),
	accent: Color.from_hex_rgb(0x4c8dff),
	ok: Color.from_hex_rgb(0x3ddc97),
	warn: Color.from_hex_rgb(0xf2a65a),
}

## The colour that says what the viewer is doing, without reading the words.
status_color : Status -> Color.Rgba
status_color = |status|
	match status {
		WaitingForDrop => theme.faint
		Reading(_) => theme.accent
		Showing(_) => theme.ok
		Refused(_) => theme.warn
	}

## Waiting uses the muted status color.
expect status_color(WaitingForDrop) == theme.faint

## A refused image uses the warning color.
expect status_color(Refused({ path: "x", problem: Unrecognized })) == theme.warn

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	frame.clear!(theme.bg)
	model.title.draw!(frame, { position: { x: 40, y: 34 }, color: theme.ink })
	model.subtitle.draw!(frame, { position: { x: 40, y: 70 }, color: theme.muted })

	# The drop target: a card first, an outline second, so an empty viewer still
	# looks like a place a file is meant to go.
	frame.rounded_rectangle!({ x: canvas.x, y: canvas.y, width: canvas.width, height: canvas.height, radius: 14, segments: 8, style: Draw.filled_and_outlined({ fill: theme.panel, outline: theme.edge, thickness: 2 }) })

	match model.image {
		NoImage =>
			model.empty_hint.draw!(frame, { position: { x: canvas.x + canvas.width / 2, y: canvas.y + canvas.height / 2 }, color: theme.faint, align: { vertical: Middle, horizontal: Center } })

		Shown(texture) =>
			frame.texture!({ texture, placement: Into(fit({ width: texture.width, height: texture.height }, canvas)) })
	}

	# A lit dot carries the state; the words carry the detail.
	frame.circle!({ center: { x: 47, y: 105 }, radius: 5, style: Draw.filled(status_color(model.status)) })
	frame.text_at!({ position: { x: 62, y: 96 }, text: describe(model.status), size: 17, color: theme.ink })
	if model.drop_status == Overflowed {
		model.overflow_hint.draw!(frame, { position: { x: 40, y: window_height - 74 }, color: theme.warn })
	} else {}
	model.footer.draw!(frame, { position: { x: 40, y: window_height - 44 }, color: theme.faint })
	Ok({})
}

describe : Status -> Str
describe = |status|
	match status {
		WaitingForDrop => "Nothing dropped yet"
		Reading(path) => "Reading ${path} ..."
		Showing({ path, position }) => "${path}, dropped at ${position.x.to_str()}, ${position.y.to_str()}"
		Refused({ path, problem }) => "${path}: ${describe_problem(problem)}"
	}

describe_problem : DropProblem -> Str
describe_problem = |problem|
	match problem {
		AccessDenied => "file access was not granted"
		ReadRefused(error) => describe_read(error)
		Unrecognized => "not an image this viewer knows"
		DecodeRefused(TextureLoadFailed) => "the decoder refused these bytes"
		DecodeRefused(ResourceLimit) => "the texture table is full"
	}

## The viewer identifies the idle state before a file arrives.
expect describe(WaitingForDrop) == "Nothing dropped yet"

## Fit an image inside the canvas without distorting it: one scale for both
## axes, and whatever is left over becomes margin.
fit : { width : F32, height : F32 }, Math.Rect -> Math.Rect
fit = |image, area| {
	scale = F32.min(area.width / image.width, area.height / image.height)
	width = image.width * scale
	height = image.height * scale
	Math.rect(area.x + (area.width - width) / 2, area.y + (area.height - height) / 2, width, height)
}

## A square image in a wide canvas is centred horizontally and fills it
## vertically.
expect fit({ width: 100, height: 100 }, Math.rect(0, 0, 400, 200)) == Math.rect(100, 0, 200, 200)

## Reads text, bytes, and file details while continuing to animate the window.
## Press Escape to quit. This example introduces tasks for work that may take
## time, messages that return task results to `update!`, and typed file errors.
##
## Files are read through a directory handle. The config declares the working
## directory, read-only, and `init!` opens it once and keeps the handle in the
## model; every read names a path beneath it. The two files it reads ship
## beside it, `greeting.txt` and its own `main.roc`, so run it from the
## directory that contains `examples/`.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Files
import rr.Task
import rr.Time
import rr.Color
import rr.Draw
import rr.Text
import rr.Math

## The Model is the app state kept between calls to `update!`. It stores each
## operation's progress or result, animation time, and prepared labels needed
## to draw the next frame.
Model : {
	repo : Files.ReadDir,
	small : ReadState,
	large : BytesState,
	meta : MetaState,
	elapsed : F32,
	title : Text.Prepared,
	subtitle : Text.Prepared,
	hint : Text.Prepared,
}

ReadState : [Waiting, Loaded(U64), Failed(ReadProblem)]

## The bytes are an ordinary Roc list. Keeping or discarding the list also
## keeps or releases its storage; no manual cleanup is needed.
BytesState : [Waiting, Held(List(U8)), Failed(ReadProblem)]

## File details (kind, size, and when it was last changed) are plain values,
## so the model keeps the line that describes them.
MetaState : [Waiting, Described(Files.Metadata), Failed(ReadProblem)]

ReadProblem : [TextRead(Files.ReadTextError), BytesRead(Files.ReadBytesError), StatRead(Files.MetadataError)]

Msg : [
	SmallReadFinished(Try(Str, Files.ReadTextError)),
	BytesReadFinished(Try(List(U8), Files.ReadBytesError)),
	MetadataFinished(Try(Files.Metadata, Files.MetadataError)),
]

small_path : Files.RelativePath
small_path = "examples/async_read/greeting.txt"

large_path : Files.RelativePath
large_path = "examples/async_read/main.roc"

program = { init!, update!, render! }

init! : App.Init(Model, [FontUnavailable, ResourceLimit, WorkingDirectoryFailed(Files.OpenError)])
init! = App.init(
	{
		title: "RocRay Async Read",
		size: { width: 880, height: 480 },
		frame_pacing: Capped(120),
		permissions: [WorkingDirectory(ReadOnly)],
	},
	|io| {
		repo = io.files().open_working_directory_read!() ? WorkingDirectoryFailed
		font = Draw.read_builtin_font!()
		Ok({
			repo,
			small: Waiting,
			large: Waiting,
			meta: Waiting,
			elapsed: 0,
			title: Text.Run.{ content: "Reading while the frame keeps moving", font, size: 26 }.prepare!()?,
			subtitle: Text.Run.{ content: "three tasks in flight, three Msg variants, one frame loop that never stalls", font, size: 15 }.prepare!()?,
			hint: Text.Run.{ content: "ESC  quit", font, size: 14, spacing: 2.0 }.prepare!()?,
		})
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	resolved = List.fold(input.messages, { small: model.small, large: model.large, meta: model.meta }, apply_message)
	if input.time.cycle_count == 0 {
		repo = model.repo
		Task.spawn!(input, || SmallReadFinished(repo.read_text!(small_path)))
		Task.spawn!(input, || BytesReadFinished(repo.read_bytes!(large_path)))
		Task.spawn!(input, || MetadataFinished(repo.stat!(At(small_path))))
	}

	Ok({ ..model, small: resolved.small, large: resolved.large, meta: resolved.meta, elapsed: model.elapsed + input.time.elapsed_seconds })
}

apply_message : { small : ReadState, large : BytesState, meta : MetaState }, Msg -> { small : ReadState, large : BytesState, meta : MetaState }
apply_message = |state, message|
	match message {
		SmallReadFinished(result) => { ..state, small: string_state(result) }
		BytesReadFinished(result) => { ..state, large: bytes_state(result) }
		MetadataFinished(result) => { ..state, meta: meta_state(result) }
	}

meta_state : Try(Files.Metadata, Files.MetadataError) -> MetaState
meta_state = |result|
	match result {
		Ok(meta) => Described(meta)
		Err(error) => Failed(StatRead(error))
	}

string_state : Try(Str, Files.ReadTextError) -> ReadState
string_state = |result|
	match result {
		Ok(contents) => Loaded(contents.count_utf8_bytes())
		Err(error) => Failed(TextRead(error))
	}

bytes_state : Try(List(U8), Files.ReadBytesError) -> BytesState
bytes_state = |result|
	match result {
		Ok(bytes) => Held(bytes)
		Err(error) => Failed(BytesRead(error))
	}

describe_kind : Files.EntryKind -> Str
describe_kind = |kind|
	match kind {
		File => "file"
		Dir => "directory"
		Other => "something else"
	}

describe_problem : ReadProblem -> Str
describe_problem = |problem|
	match problem {
		TextRead(NotFound) | BytesRead(NotFound) | StatRead(NotFound) => "not found"
		TextRead(PermissionDenied) | BytesRead(PermissionDenied) | StatRead(PermissionDenied) => "outside the directory handle"
		TextRead(PathInvalid) | BytesRead(PathInvalid) | StatRead(PathInvalid) => "path refused"
		TextRead(ReadFailed) | BytesRead(ReadFailed) => "read failed"
		TextRead(Busy) | BytesRead(Busy) => "host busy"
		TextRead(Unavailable) | BytesRead(Unavailable) => "reads unavailable"
		TextRead(TooLarge) => "too large to copy into a Str"
		BytesRead(TooLarge) => "larger than the host will read"
		TextRead(NotUtf8) => "not text"
		StatRead(AccessRefused) => "not allowed to look"
		StatRead(ReadFailed) => "stat failed"
		StatRead(Unavailable) => "stats unavailable"
	}

## Metadata reaches the presenter with its timestamp intact.
expect describe_meta(meta_state(Ok({ kind: File, size_bytes: 12, modified: Time.Timestamp.epoch })))
	== "file, 12 bytes, modified 1970-01-01T00:00:00Z"

## A missing file has the same outcome across read and stat effects.
expect describe_problem(StatRead(NotFound)) == describe_problem(TextRead(NotFound))

## Successful bytes remain in the model.
expect bytes_state(Ok([1, 2, 3])) == Held([1, 2, 3])

## The text limit is described in terms of the Str being built.
expect describe_string(string_state(Err(TooLarge))) == "too large to copy into a Str"

## A byte read reports its distinct host limit.
expect describe_bytes(bytes_state(Err(TooLarge))) == "larger than the host will read"

## Each read has its own Msg variant, so answers on one cycle update separate fields.
expect
	apply_message(
		apply_message({ small: Waiting, large: Waiting, meta: Waiting }, SmallReadFinished(Ok("hello"))),
		BytesReadFinished(Ok([1, 2])),
	)
		== { small: Loaded(5), large: Held([1, 2]), meta: Waiting }

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	size = draw_backdrop!(frame)
	model.title.draw!(frame, { position: { x: 44, y: 40 }, color: ink })
	model.subtitle.draw!(frame, { position: { x: 44, y: 76 }, color: muted })

	card_width = size.width - 88
	draw_row!(frame, { y: 128, width: card_width, accent: accent_read, label: "Files.read_text!", path: small_path.to_str(), phase: string_phase(model.small), value: describe_string(model.small), elapsed: model.elapsed })
	draw_row!(frame, { y: 216, width: card_width, accent: accent_bytes, label: "Files.read_bytes!", path: large_path.to_str(), phase: bytes_phase(model.large), value: describe_bytes(model.large), elapsed: model.elapsed })
	draw_row!(frame, { y: 304, width: card_width, accent: accent_meta, label: "Files.stat!", path: small_path.to_str(), phase: meta_phase(model.meta), value: describe_meta(model.meta), elapsed: model.elapsed })

	model.hint.draw!(frame, { position: { x: 44, y: size.height - 40 }, color: faint })
	Ok({})
}

## Background: one vertical gradient and one soft glow, so the cards sit on
## something with depth rather than on flat grey.
draw_backdrop! : Draw.Frame => Math.Size
draw_backdrop! = |frame| {
	size = frame.read_size!()
	frame.rectangle_gradient_v!({ x: 0, y: 0, width: size.width, height: size.height, color_top: bg_top, color_bottom: bg_bottom })
	frame.circle_gradient!({ center: { x: size.width * 0.5, y: -40 }, radius: size.height, color_inner: Color.from_hex_rgba(0x3a5f9c33), color_outer: Color.from_hex_rgba(0x00000000) })
	size
}

## One status card: accent bar, indicator, effect name, path, and answer.
draw_row! : Draw.Frame, { y : F32, width : F32, accent : Color.Rgba, label : Str, path : Str, phase : Phase, value : Str, elapsed : F32 } => {}
draw_row! = |frame, row| {
	frame.rounded_rectangle!({ x: 44, y: row.y, width: row.width, height: 72, radius: 0.18, segments: 8, style: Draw.filled_and_outlined({ fill: card, outline: card_edge, thickness: 1 }) })
	frame.rounded_rectangle!({ x: 44, y: row.y + 12, width: 4, height: 48, radius: 1, segments: 4, style: Draw.filled(row.accent) })
	draw_indicator!(frame, { center: { x: 86, y: row.y + 36 }, phase: row.phase, accent: row.accent, elapsed: row.elapsed })
	frame.text_at!({ position: { x: 116, y: row.y + 14 }, text: row.label, size: 17, color: ink })
	frame.text_at!({ position: { x: 116 + 172, y: row.y + 16 }, text: row.path, size: 14, color: faint })
	frame.text_at!({ position: { x: 116, y: row.y + 42 }, text: row.value, size: 15, color: phase_color(row.phase) })
}

## In flight: a comet of fading dots, driven by wall-clock elapsed time so a
## stalled frame loop would be obvious. Settled: a solid dot in a quiet ring.
draw_indicator! : Draw.Frame, { center : Math.Vec2, phase : Phase, accent : Color.Rgba, elapsed : F32 } => {}
draw_indicator! = |frame, { center, phase, accent, elapsed }|
	match phase {
		Pending =>
			List.for_each!(
				spinner_dots,
				|dot| {
					angle = elapsed * 3.6 - dot.lag
					frame.circle!({
						center: { x: center.x + 10 * F32.cos(angle), y: center.y + 10 * F32.sin(angle) },
						radius: dot.radius,
						style: Draw.filled(Color.with_alpha(accent, dot.alpha)),
					})
				},
			)

		Settled(color) => {
			frame.circle!({ center: Math.Vec2.{ x: center.x, y: center.y }, radius: 11, style: Draw.outlined(Color.with_alpha(color, 70), 1.5) })
			frame.circle!({ center: Math.Vec2.{ x: center.x, y: center.y }, radius: 5, style: Draw.filled(color) })
		}
	}

## Where a card has got to, as the renderer needs it: waiting, or finished
## well or badly. Derived from the state rather than stored beside it.
Phase : [Pending, Settled(Color.Rgba)]

string_phase : ReadState -> Phase
string_phase = |state|
	match state {
		Waiting => Pending
		Loaded(_) => Settled(accent_read)
		Failed(_) => Settled(accent_bad)
	}

bytes_phase : BytesState -> Phase
bytes_phase = |state|
	match state {
		Waiting => Pending
		Held(_) => Settled(accent_bytes)
		Failed(_) => Settled(accent_bad)
	}

meta_phase : MetaState -> Phase
meta_phase = |state|
	match state {
		Waiting => Pending
		Described(_) => Settled(accent_meta)
		Failed(_) => Settled(accent_bad)
	}

## A pending read uses the animated indicator.
expect string_phase(Waiting) == Pending

## A refused read uses the error color.
expect string_phase(Failed(TextRead(NotFound))) == Settled(accent_bad)

## Data held in the model uses the bytes accent.
expect bytes_phase(Held([1])) == Settled(accent_bytes)

## Grey while the task is in flight, then the colour the phase settled on.
phase_color : Phase -> Color.Rgba
phase_color = |phase|
	match phase {
		Pending => muted
		Settled(color) => color
	}

spinner_dots : List({ lag : F32, radius : F32, alpha : U8 })
spinner_dots = [
	{ lag: 0, radius: 3.4, alpha: 255 },
	{ lag: 0.34, radius: 2.9, alpha: 190 },
	{ lag: 0.68, radius: 2.4, alpha: 135 },
	{ lag: 1.02, radius: 1.9, alpha: 85 },
	{ lag: 1.36, radius: 1.5, alpha: 45 },
]

bg_top = Color.from_hex_rgb(0x0b0e17)

bg_bottom = Color.from_hex_rgb(0x151b2a)

card = Color.from_hex_rgb(0x171d2b)

card_edge = Color.from_hex_rgb(0x2a3348)

ink = Color.from_hex_rgb(0xe8ecf5)

muted = Color.from_hex_rgb(0x8a97b0)

faint = Color.from_hex_rgb(0x5c6880)

accent_read = Color.from_hex_rgb(0x7fd6a2)

accent_bytes = Color.from_hex_rgb(0x6fb3e0)

accent_meta = Color.from_hex_rgb(0xf2a97c)

accent_bad = Color.from_hex_rgb(0xef7d7d)

describe_string : ReadState -> Str
describe_string = |state|
	match state {
		Waiting => "reading..."
		Loaded(bytes) => "${U64.to_str(bytes)} bytes copied into a Str"
		Failed(reason) => describe_problem(reason)
	}

describe_bytes : BytesState -> Str
describe_bytes = |state|
	match state {
		Waiting => "reading..."
		Held(bytes) => "${bytes.len().to_str()} bytes kept in an ordinary List(U8)"
		Failed(reason) => describe_problem(reason)
	}

describe_meta : MetaState -> Str
describe_meta = |state|
	match state {
		Waiting => "asking..."
		Described(meta) => "${describe_kind(meta.kind)}, ${meta.size_bytes.to_str()} bytes, modified ${meta.modified.to_iso_8601()}"
		Failed(reason) => describe_problem(reason)
	}

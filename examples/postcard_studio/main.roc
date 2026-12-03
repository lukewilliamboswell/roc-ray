## Create a postcard, move the sun with the mouse, choose a colourway with
## 1-3, and press S to export `postcards/sunrise.png`. Escape quits. Run with
## `--record-demo` to write `examples/gallery/postcard_studio.gif` instead.
##
## This example shows how to draw a large composition into a render texture,
## display a scaled preview, and use a Task for an export that may take time.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Capture
import rr.Color
import rr.Devices
import rr.Draw
import rr.Math
import rr.Task
import rr.Text

## State retained between updates: prepared text and the large render texture,
## the selected colourway and sun position, export status, and whether the
## repeatable demo is running. Keeping the render texture here lets `render!`
## draw the same full-resolution postcard before showing its smaller preview.
Model : {
	## Prepared at the poster's size, because that is where they are drawn: the
	## window sees them through the same downscale as everything else.
	card : { title : Text.Prepared, subtitle : Text.Prepared },

	## Interface text, drawn on the window at window size, and deliberately not
	## part of the postcard.
	chrome : { help : Text.Prepared, idle : Text.Prepared, saving : Text.Prepared, saved : Text.Prepared, failed : Text.Prepared },
	poster : Draw.RenderTexture,
	theme : Colourway,
	sun : Math.Vec2,
	status : ExportStatus,
	mode : Mode,
}

Msg : [PostcardExported(Try({}, Capture.TextureExportError))]

Colourway := [Dawn, Twilight, Ocean].{
	is_eq : _
}

ExportStatus := [Idle, Saving, Saved, SaveFailed(Capture.TextureExportError)].{
	is_eq : _
}

Mode := [Interactive, RecordingDemo].{
	is_eq : _
}

program = { init!, update!, render! }

## The window, and the poster it is a view of. Everything drawn into the poster
## is in poster coordinates, so the two only meet where the target is blitted.
window_size : App.Dimensions
window_size = { width: 720, height: 480 }

poster_scale : I32
poster_scale = 2

poster_size : App.Dimensions
poster_size = { width: window_size.width * poster_scale, height: window_size.height * poster_scale }

## Recording mode. `--record-demo` hides the window, moves the sun and the
## colourway along `demo_sun` and `demo_theme` instead of following the mouse
## and keyboard, and writes a GIF for the README gallery into
## `examples/gallery/`. The recording stops itself after `demo_frames` frames,
## and `update!` exits when it has been written.
record_demo_flag = "--record-demo"

demo_frames = 125.U64

demo_recording : Capture.Recording
demo_recording =
	Capture.recording({
		path: "postcard_studio.gif",
		limit: Frames(demo_frames),
	}) ?? crash "postcard_studio: invalid fixed recording properties"

## Selects an interactive window that exports into `postcards/`, or a hidden
## one that records the demo into the gallery.
postcard_config : List(Str) -> App.Config
postcard_config = |args| {
	base : App.Config
	base =
		{
			title: "RocRay Postcard Studio",
			size: window_size,
			frame_pacing: Capped(120),
		}
	if (List.contains(args, record_demo_flag)) {
		..base,
		visibility: Hidden,
		output_dir: "examples/gallery",
	} else { ..base, output_dir: "postcards" }
}

## The demo's colourway on a given cycle: each of the three in turn.
demo_theme : U64 -> Colourway
demo_theme = |cycle| if (cycle < 42) Dawn else if (cycle < 84) Twilight else Ocean

## The demo's sun on a given cycle: an arc across the sky, dipping in the
## middle, repeated every `demo_frames` cycles.
demo_sun : U64 -> Math.Vec2
demo_sun = |cycle| {
	phase = U64.to_f32(cycle % demo_frames) / U64.to_f32(demo_frames)
	{ x: 110 + phase * 500, y: 145 + F32.abs(phase * 2 - 1) * 90 }
}

## `PermissionDenied` is in the error list only because `Capture.Writer.start!`
## can return it; the `io` that `init!` receives always has permission to record.
init! : App.Init(Model, [AlreadyRecording, FontUnavailable, PermissionDenied, ResourceLimit, RenderTextureLoadFailed])
init! = App.init_for_args(
	postcard_config,
	|io| {
		mode = if io.read_args!().contains(record_demo_flag) {
			io.capture().start!(demo_recording)?
			RecordingDemo
		} else {
			Interactive
		}

		font = Draw.read_builtin_font!()
		idle = Text.Run.{ content: "Ready to export ${poster_size.width.to_str()}x${poster_size.height.to_str()}", font, size: 14 }.prepare!()?
		Ok({
			card: {
				title: Text.Run.{ content: "POSTCARD STUDIO", font, size: 68 }.prepare!()?,
				subtitle: Text.Run.{ content: "Wish you were here", font, size: 40 }.prepare!()?,
			},
			chrome: {
				help: Text.Run.{ content: "Mouse moves the sun  |  1-3 colourway  |  S exports  |  ESC quits", font, size: 13 }.prepare!()?,
				idle,
				saving: Text.Run.{ content: "Exporting sunrise.png ...", font, size: 14 }.prepare!()?,
				saved: Text.Run.{ content: "Saved postcards/sunrise.png", font, size: 14 }.prepare!()?,
				failed: Text.Run.{ content: "Export failed", font, size: 14 }.prepare!()?,
			},
			poster: Draw.RenderTexture.load!(poster_size)?,
			theme: Dawn,
			sun: { x: 520, y: 170 },
			status: Idle,
			mode,
		})
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	devices = input.devices
	resolved_status = input.messages.fold(model.status, resolve_export)
	cycle = input.time.cycle_count
	theme = if (model.mode == RecordingDemo) demo_theme(cycle) else key_theme(model.theme, devices)

	save = devices.is_key_pressed(KeyS)
	sun = if (model.mode == RecordingDemo) demo_sun(cycle) else Math.Vec2.{ x: devices.mouse.x, y: devices.mouse.y }
	next = {
		..model,
		theme,
		sun,
		status: if (save) Saving else resolved_status,
	}

	if save {
		Task.spawn!(input, || PostcardExported(io.capture().screenshot_texture!(next.poster, "sunrise.png")))
	}

	if model.mode == RecordingDemo {
		input.capture.exit_when_finished()?
	}
	Ok(next)
}

key_theme : Colourway, Devices.Snapshot -> Colourway
key_theme = |current, devices|
	if (devices.is_key_pressed(Key1)) Dawn
	else if (devices.is_key_pressed(Key2)) Twilight
	else if (devices.is_key_pressed(Key3)) Ocean
	else current

resolve_export : ExportStatus, Msg -> ExportStatus
resolve_export = |_current, message|
	match message {
		PostcardExported(Ok(_)) => Saved
		PostcardExported(Err(error)) => SaveFailed(error)
	}

export_label : Model -> Text.Prepared
export_label = |model|
	match model.status {
		Idle => model.chrome.idle
		Saving => model.chrome.saving
		Saved => model.chrome.saved
		SaveFailed(_) => model.chrome.failed
	}

## The five colours needed to render one postcard colourway.
Palette := { sky_top : Color.Rgba, sky_bottom : Color.Rgba, sun : Color.Rgba, sea : Color.Rgba, ink : Color.Rgba }.{
	for_theme : Colourway -> Palette
	for_theme = |theme|
		match theme {
			Dawn => { sky_top: Color.from_hex_rgb(0x23395d), sky_bottom: Color.from_hex_rgb(0xf4a261), sun: Color.from_hex_rgb(0xffd166), sea: Color.from_hex_rgb(0x1d5b79), ink: Color.from_hex_rgb(0xfff4dd) }
			Twilight => { sky_top: Color.from_hex_rgb(0x512b58), sky_bottom: Color.from_hex_rgb(0xe07a5f), sun: Color.from_hex_rgb(0xf2cc8f), sea: Color.from_hex_rgb(0x3d405b), ink: Color.white }
			Ocean => { sky_top: Color.from_hex_rgb(0x0b525b), sky_bottom: Color.from_hex_rgb(0x56cfe1), sun: Color.from_hex_rgb(0xffe66d), sea: Color.from_hex_rgb(0x144552), ink: Color.from_hex_rgb(0xf7fff7) }
		}
}

render! : Model, Draw.Frame => Try({}, [Exit(I64), ScopeLimit, ScopeUnavailable])
render! = |model, frame| {
	colors = Palette.for_theme(model.theme)
	card = model.card
	window_width = window_size.width.to_f32()
	window_height = window_size.height.to_f32()
	poster_width = poster_size.width.to_f32()
	poster_height = poster_size.height.to_f32()
	scale = poster_scale.to_f32()
	waterline = 680

	# Everything the postcard is made of, drawn at the size it is exported at.
	# The mouse arrives in window coordinates, so it is the one value that has
	# to cross into poster space.
	frame.with_render_texture!(
		model.poster,
		|poster| {
			poster.rectangle_gradient_v!({ x: 0, y: 0, width: poster_width, height: waterline, color_top: colors.sky_top, color_bottom: colors.sky_bottom })
			poster.circle_gradient!({ center: { x: model.sun.x * scale, y: model.sun.y * scale }, radius: 156, color_inner: colors.sun, color_outer: Color.with_alpha(colors.sun, 0) })
			poster.rectangle!({ x: 0, y: waterline, width: poster_width, height: poster_height - waterline, style: Draw.filled(colors.sea) })

			# A few repeated strokes suggest moving water without needing an
			# image asset.
			for index in 0.U64..<8 {
				y = 716 + U64.to_f32(index) * 28
				x = if (index % 2 == 0) 100 else 184
				poster.line!({ start: { x, y }, end: { x: x + 1120, y }, stroke: Draw.stroke(Color.with_alpha(colors.ink, 65), 4) })
			}

			card.title.draw!(poster, { position: { x: 84, y: 80 }, color: colors.ink })
			card.subtitle.draw!(poster, { position: { x: 88, y: 172 }, color: Color.with_alpha(colors.ink, 210) })
			Ok({})
		},
	)?

	# The window is a view of the poster, not a second rendering of it: one
	# composition, shown small and exported large.
	frame.texture!({ texture: model.poster.texture(), source: Region(model.poster.source()), placement: Into(Math.rect(0, 0, window_width, window_height)) })

	# A scrim under the chrome, so the controls stay legible over any colourway
	# without a border cutting into the postcard itself.
	frame.rectangle!({ x: 0, y: window_height - 46, width: window_width, height: 46, style: Draw.filled(Color.with_alpha(Color.from_hex_rgb(0x0b1120), 205)) })
	frame.rectangle!({ x: 0, y: window_height - 46, width: window_width, height: 1, style: Draw.filled(Color.with_alpha(colors.ink, 60)) })

	chrome = model.chrome
	chrome.help.draw!(frame, { position: { x: 24, y: window_height - 23 }, color: Color.with_alpha(colors.ink, 170), align: { vertical: Middle, horizontal: Left } })
	export_label(model).draw!(frame, { position: { x: window_width - 24, y: window_height - 23 }, color: colors.ink, align: { vertical: Middle, horizontal: Right } })

	Ok({})
}

## The demo shows every colourway in order.
expect [0, 60, 120].map(demo_theme) == [Dawn, Twilight, Ocean]

## The demo sun starts low on the left.
expect demo_sun(0) == { x: 110, y: 235 }

## The second colourway key chooses twilight.
expect key_theme(Dawn, Devices.none.with_key_pressed(Key2)) == Twilight

## With no colourway key the current choice stays selected.
expect key_theme(Ocean, Devices.none) == Ocean

## The task's write failure reaches the model intact.
expect resolve_export(Saving, PostcardExported(Err(WriteFailed))) == SaveFailed(WriteFailed)

## A completed export changes the status to saved.
expect resolve_export(Saving, PostcardExported(Ok({}))) == Saved

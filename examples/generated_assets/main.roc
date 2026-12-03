## Pixel Workshop: a small pixel-painting app made entirely from generated
## graphics and sound.
##
## Drag to paint, press 1-4 to choose a colour, C to reset, and Escape to quit.
## Run with `--record-demo` to write `examples/gallery/generated_assets.gif`. This
## example shows generated assets, updating part of a texture, and keeping
## drawing data separate from the effects that upload pixels and play sound.
app [Model, program] {
	rr: platform "../../platform/main.roc",
}

import rr.App
import rr.Assets
import rr.Audio
import rr.Color
import rr.Capture
import rr.Draw
import rr.Devices
import rr.Math
import rr.Mouse
import rr.Text

PaintState := [Idle, Painted(U64)].{
	is_eq : _
}

## State kept between updates: the font, canvas pixels and texture, the selected
## colour and last painted cell, the generated sound, and the small amount of
## input and demo state needed for the next update. Prepared labels are kept so
## they do not need to be rebuilt every frame.
Model : {
	font : Text.Font,
	texture : Assets.Texture,
	pixels : List(Color.Rgba),
	paint_sound : Audio.Sound,
	palette : U64,
	last_cell : PaintState,
	mouse : Math.Vec2,
	mode : Mode,
	ui : { title : Text.Prepared, help : Text.Prepared, palette : Text.Prepared },
}

Mode : [Interactive, RecordingDemo({ frame : U64 })]

program = { init!, update!, render! }

grid_side = 16.U64

canvas_x = 72.F32

canvas_y = 72.F32

cell_size = 28.F32

canvas_size : F32
canvas_size = U64.to_f32(grid_side) * cell_size

canvas_bounds : Math.Rect
canvas_bounds = Math.rect(canvas_x, canvas_y, canvas_size, canvas_size)

## Recording mode. `--record-demo` hides the window, paints from `demo_input`
## instead of the mouse and keyboard, and writes a GIF for the README gallery
## into `examples/gallery/`. The recording stops itself after `demo_frames`
## frames, and `update!` exits when it has been written.
record_demo_flag = "--record-demo"

demo_frames = 100.U64

demo_recording : Capture.Recording
demo_recording =
	Capture.recording({
		path: "generated_assets.gif",
		limit: Frames(demo_frames),
	}) ?? crash "generated_assets: invalid fixed recording properties"

## Selects an interactive window or a hidden one that records the demo.
generated_assets_config : List(Str) -> App.Config
generated_assets_config = |args| {
	base : App.Config
	base = { title: "RocRay Pixel Workshop", frame_pacing: Capped(120) }
	if (List.contains(args, record_demo_flag)) {
		..base,
		visibility: Hidden,
		output_dir: "examples/gallery",
	} else base
}

## The brush is quiet next to the tone it is generated from. Named once, because
## every `Play` edit has to state it: a `Playback` carries volume, pitch, and pan
## together, so a stroke that names only its pitch would play at full volume.
paint_volume = 0.35.F32

palette_color : U64 -> Color.Rgba
palette_color = |index|
	match index {
		0 => Color.from_hex_rgb(0x17202a)
		1 => Color.from_hex_rgb(0x2f80ed)
		2 => Color.from_hex_rgb(0xf9c74f)
		_ => Color.from_hex_rgb(0xf94144)
	}

initial_pixels : List(Color.Rgba)
initial_pixels = List.map_with_index(
	List.repeat(Color.from_hex_rgb(0xf3f0e8), grid_side * grid_side),
	|_color, index| {
		row = index // grid_side
		col = index % grid_side
		if row == col or row + col == grid_side - 1 {
			Color.from_hex_rgb(0x2f80ed)
		} else if row >= 6 and row <= 9 and col >= 6 and col <= 9 {
			Color.from_hex_rgb(0xf9c74f)
		} else {
			Color.from_hex_rgb(0xf3f0e8)
		}
	},
)

## `PermissionDenied` is in the error list only because `Capture.Writer.start!`
## can return it; the `io` that `init!` receives always has permission to record.
init! : App.Init(Model, [AlreadyRecording, DurationOutOfRange(Audio.DurationError), FontUnavailable, NotMutable, PermissionDenied, PixelCountMismatch, ResourceLimit, SoundGenerationFailed, TextureGenerationFailed])
init! = App.init_for_args(
	generated_assets_config,
	|io| {
		mode = if io.read_args!().contains(record_demo_flag) {
			io.capture().start!(demo_recording)?
			RecordingDemo({ frame: 0 })
		} else {
			Interactive
		}

		font = Draw.read_builtin_font!()
		texture = Assets.generate_color_texture!({ width: 16, height: 16, color: Color.white })?
		Assets.update_texture!(texture, initial_pixels)?
		Assets.set_texture_filter!(texture, Point)
		Assets.set_texture_wrap!(texture, Clamp)
		paint_sound = Audio.generate_sound!({ frequency_hz: 520, duration_ms: 35 })?
		Ok({
			font,
			texture,
			pixels: initial_pixels,
			paint_sound,
			palette: 1,
			last_cell: Idle,
			mouse: { x: 0, y: 0 },
			mode,
			ui: {
				title: Text.Run.{ content: "Pixel Workshop", font, size: 26 }.prepare!()?,
				help: Text.Run.{ content: "Drag to paint  |  1-4 pick a colour  |  C restores the design  |  ESC quits", font, size: 14 }.prepare!()?,
				palette: Text.Run.{ content: "Palette", font, size: 22 }.prepare!()?,
			},
		})
	},
)

palette_from_input : U64, Devices.Snapshot -> U64
palette_from_input = |current, input|
	if (input.is_key_pressed(Key1)) 0 else if (input.is_key_pressed(Key2)) 1 else if (input.is_key_pressed(Key3)) 2 else if (input.is_key_pressed(Key4)) 3 else current

## Paints a deterministic ribbon through the editor's normal device-input
## path, changing colour as it crosses each quarter of the grid.
demo_input : U64 -> Devices.Snapshot
demo_input = |frame| {
	cell = frame % (grid_side * grid_side)
	row = cell // grid_side
	zigzag_col = cell % grid_side
	col = if (row % 2 == 0) zigzag_col else grid_side - 1 - zigzag_col
	point = {
		x: canvas_x + (U64.to_f32(col) + 0.5) * cell_size,
		y: canvas_y + (U64.to_f32(row) + 0.5) * cell_size,
	}
	palette_key = match (frame // 25) % 4 {
		0 => Key2
		1 => Key3
		2 => Key4
		_ => Key1
	}

	Devices.none
		.with_mouse_position(point)
		.with_mouse_button_down(Left)
		.with_key_pressed(palette_key)
}

cell_at : Math.Vec2 -> Try(U64, [Outside])
cell_at = |point| {
	if !(canvas_bounds.contains(point)) {
		Err(Outside)
	} else {
		column = F32.to_u64_try((point.x - canvas_x) / cell_size)
		row = F32.to_u64_try((point.y - canvas_y) / cell_size)
		match (column, row) {
			(Ok(col), Ok(line)) =>
				if (col < grid_side and line < grid_side) Ok(line * grid_side + col) else Err(Outside)
			_ => Err(Outside)
		}
	}
}

## A step of the editor: the canvas it produced, and the work that makes the
## canvas visible and audible.
##
## The pixels live in the model and on the GPU, so every branch that changes them
## has to emit the matching upload; returning both together is what keeps the
## two from drifting apart. The edits are data so the editor stays pure;
## `update!` performs them.
Edit : [
	Upload(List(Color.Rgba)),
	UploadRegion(Assets.Region),
	Play({ sound : Audio.Sound, playback : Audio.Playback }),
]

Edited : {
	model : Model,
	edits : List(Edit),
}

update_editor : Model, Devices.Snapshot -> Edited
update_editor = |model, input| {
	palette = palette_from_input(model.palette, input)
	base = { ..model, palette }

	if input.is_key_pressed(KeyC) {
		{
			model: { ..base, pixels: initial_pixels, last_cell: Idle },
			edits: [
				Upload(initial_pixels),
				paint(base.paint_sound, 0.7),
			],
		}
	} else if input.mouse.is_button_down(Left) {
		match cell_at(Math.Vec2.{ x: input.mouse.x, y: input.mouse.y }) {
			Err(_) => { model: { ..base, last_cell: Idle }, edits: [] }
			Ok(index) =>
				if base.last_cell == Painted(index) {
					{ model: base, edits: [] }
				} else {
					match base.pixels.set(index, palette_color(palette)) {
						Err(_) => { model: base, edits: [] }
						Ok(pixels) => {
							{
								model: { ..base, pixels, last_cell: Painted(index) },
								edits: [
									# One cell changed, so one cell is uploaded.
									# Re-uploading the whole canvas would send
									# 256 pixels to say something about one.
									UploadRegion({
										x: U64.to_i32_wrap(index % grid_side),
										y: U64.to_i32_wrap(index // grid_side),
										width: 1,
										height: 1,
										pixels: [palette_color(palette)],
									}),
									paint(base.paint_sound, 0.8 + U64.to_f32(palette) * 0.18),
								],
							}
						}
					}
				}
		}
	} else {
		{ model: { ..base, last_cell: Idle }, edits: [] }
	}
}

## One brush stroke, at the pitch this stroke chose.
##
## Each edit carries its sound and playback parameters to the effect.
paint : Audio.Sound, F32 -> Edit
paint = |sound, pitch|
	Play({ sound, playback: { volume: paint_volume, pitch } })

## The shared surface palette for the workshop's chrome. The four paint
## colours are the artwork; everything around them stays quiet.
theme : { bg : Color.Rgba, panel : Color.Rgba, edge : Color.Rgba, ink : Color.Rgba, muted : Color.Rgba, faint : Color.Rgba, accent : Color.Rgba }
theme = {
	bg: Color.from_hex_rgb(0x0e1420),
	panel: Color.from_hex_rgb(0x161f31),
	edge: Color.from_hex_rgb(0x25314b),
	ink: Color.from_hex_rgb(0xe6ecf5),
	muted: Color.from_hex_rgb(0x8fa0bd),
	faint: Color.from_hex_rgb(0x5c6b87),
	accent: Color.from_hex_rgb(0x4c8dff),
}

## Where one palette swatch sits, so the drawing and the hover test agree.
swatch_bounds : U64 -> Math.Rect
swatch_bounds = |index| Math.rect(610, 180 + U64.to_f32(index) * 70, 118, 50)

draw_swatch! : Draw.Frame, { font : Text.Font, index : U64, selected : U64, mouse : Math.Vec2 } => {}
draw_swatch! = |frame, { font, index, selected, mouse }| {
	bounds = swatch_bounds(index)
	chosen = index == selected
	hovered = bounds.contains(mouse)
	edge = if (chosen) Color.white else if (hovered) Color.with_alpha(Color.white, 150) else theme.edge
	# The selected swatch gets a lit ring outside it as well as a bright edge,
	# so which colour the brush carries survives a glance.
	if chosen {
		frame.rounded_rectangle!({ x: bounds.x - 5, y: bounds.y - 5, width: bounds.width + 10, height: bounds.height + 10, radius: 11, segments: 8, style: Draw.outlined(theme.accent, 2) })
	}
	frame.rounded_rectangle!({ x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height, radius: 8, segments: 8, style: Draw.filled_and_outlined({ fill: palette_color(index), outline: edge, thickness: if (chosen) 3 else 2 }) })
	Text.Run.{ content: U64.to_str(index + 1), font }
		.draw!(frame, { position: { x: 752, y: bounds.y + 25 }, color: if (chosen) theme.ink else theme.faint, align: { vertical: Middle, horizontal: Center } })
}

## Perform one edit. A mismatched upload is a programmer error -- the editor
## built pixels that do not fit the texture it also built -- so it stops the app
## rather than becoming a state the model has to carry.
perform_edit! : Assets.Texture, Edit => {}
perform_edit! = |texture, edit| {
	result =
		match edit {
			Upload(pixels) => Assets.update_texture!(texture, pixels)
			UploadRegion(region) => Assets.update_texture_region!(texture, region)
			Play({ sound, playback }) => {
				sound.play_with!(playback)
				Ok({})
			}
		}
	match result {
		Ok({}) => {}
		Err(error) => crash "generated_assets.perform_edit!: the editor could not upload pixels to its mutable texture (${Str.inspect(error)})"
	}
}

Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	devices = match model.mode {
		Interactive => input.devices
		RecordingDemo({ frame }) => demo_input(frame)
	}

	next = update_editor(model, devices)
	for edit in next.edits {
		perform_edit!(next.model.texture, edit)
	}

	mouse = Math.Vec2.{ x: devices.mouse.x, y: devices.mouse.y }
	# Headless runs have no native cursor.
	cursor = match cell_at(mouse) {
		Ok(_) => Crosshair
		Err(Outside) => Arrow
	}
	match Mouse.set_cursor!(cursor) {
		Ok({}) | Err(NotSupported) => {}
	}

	mode = match model.mode {
		Interactive => Interactive
		RecordingDemo({ frame }) => {
			input.capture.exit_when_finished()?
			RecordingDemo({ frame: frame + 1 })
		}
	}
	Ok({ ..next.model, mouse, mode })
}

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	ui = model.ui

	frame.clear!(theme.bg)
	ui.title.draw!(frame, { position: { x: canvas_x, y: 12 }, color: theme.ink })
	frame.text_at!({ position: { x: canvas_x, y: 42 }, text: "Canvas, palette and brush sound all generated at startup", size: 13, color: theme.muted })

	# A card under the canvas, so the pixel art sits on a surface instead of
	# floating on the background.
	frame.rounded_rectangle!({ x: canvas_bounds.x - 14, y: canvas_bounds.y - 14, width: canvas_bounds.width + 28, height: canvas_bounds.height + 28, radius: 12, segments: 8, style: Draw.filled_and_outlined({ fill: theme.panel, outline: theme.edge, thickness: 1 }) })
	frame.texture!({ texture: model.texture, placement: Into(canvas_bounds) })
	frame.rectangle!({ x: canvas_bounds.x - 2, y: canvas_bounds.y - 2, width: canvas_bounds.width + 4, height: canvas_bounds.height + 4, style: Draw.outlined(theme.edge, 2) })

	match cell_at(model.mouse) {
		Err(_) => {}
		Ok(index) => {
			col = index % grid_side
			row = index // grid_side
			frame.rectangle!({ x: canvas_x + U64.to_f32(col) * cell_size, y: canvas_y + U64.to_f32(row) * cell_size, width: cell_size, height: cell_size, style: Draw.outlined(Color.white, 2) })
		}
	}

	frame.rounded_rectangle!({ x: 594, y: 108, width: 150, height: 348, radius: 12, segments: 8, style: Draw.filled_and_outlined({ fill: theme.panel, outline: theme.edge, thickness: 1 }) })
	ui.palette.draw!(frame, { position: { x: 610, y: 126 }, color: theme.ink })
	draw_swatch!(frame, { font: model.font, index: 0, selected: model.palette, mouse: model.mouse })
	draw_swatch!(frame, { font: model.font, index: 1, selected: model.palette, mouse: model.mouse })
	draw_swatch!(frame, { font: model.font, index: 2, selected: model.palette, mouse: model.mouse })
	draw_swatch!(frame, { font: model.font, index: 3, selected: model.palette, mouse: model.mouse })
	ui.help.draw!(frame, { position: { x: canvas_x, y: 562 }, color: theme.faint })

	Ok({})
}

## Every swatch stays inside the palette panel, which is what makes the hover
## test against the same rectangle honest.
expect {
	report = { within_left: swatch_bounds(0).x >= 594, within_bottom: swatch_bounds(3).bottom() <= 456 }
	report == { within_left: Bool.True, within_bottom: Bool.True }
}

## Key 3 selects the third paint color.
expect palette_from_input(0, Devices.none.with_key_pressed(Key3)) == 2

## Without a key press the brush keeps its color.
expect palette_from_input(2, Devices.none) == 2

## The canvas maps the pointer to a cell index; anything off it is `Outside`,
## which is also what switches the cursor back to an arrow.
expect cell_at({ x: canvas_x + cell_size * 1.5, y: canvas_y + cell_size * 2.5 }) == Ok(2 * grid_side + 1)

## A point left of the canvas cannot paint.
expect cell_at({ x: canvas_x - 1, y: canvas_y }) == Err(Outside)

## The right border is outside the last paint cell.
expect cell_at({ x: canvas_x + canvas_size, y: canvas_y }) == Err(Outside)

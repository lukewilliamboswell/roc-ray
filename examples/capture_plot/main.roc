## Renders an animated bar chart to `captures/plot.webm`, then exits. The
## window stays hidden, but a display is still required; use `xvfb-run` on a
## machine without one. This example shows how to configure recording, advance
## animation by the same amount for every recorded frame, and track progress.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Capture
import rr.Color
import rr.Draw
import rr.Text
import rr.Math

## The Model keeps the animation time, completed-frame count, and prepared
## labels between updates. Each Input passed to `update!` includes recording
## progress, so the count reflects frames actually captured.
Model : {
	elapsed : F32,

	## Frames the host says it has written, straight from `input.capture`. The
	## progress bar is drawn from it, so the recording reports on itself.
	frames : U64,
	title : Text.Prepared,
	status : Text.Prepared,
}

program = { init!, update!, render! }

bar_count = 12.U64

## Frames recorded before the host finalizes the files and the app exits.
recorded_frames = 75.U64

## What to record, and how. `FixedStep` advances the app's clock by exactly
## one frame's worth per recorded frame, so the video plays at the right speed
## however long each frame took to encode.
plot_recording : Capture.Recording
plot_recording =
	Capture.recording({
		path: "plot.webm",
		format: WebM,
		limit: Frames(recorded_frames),
	}) ?? crash "capture_plot: invalid fixed recording properties"

## A hidden window whose captures go into `captures/`.
startup_config : App.Config
startup_config = {
	title: "RocRay Capture Plot",
	size: { width: 640, height: 360 },
	frame_pacing: Capped(60),
	visibility: Hidden,
	output_dir: "captures",
}

## A configuration can describe a recording but never starts one; `init!`
## starts it. `PermissionDenied` is in the error list only because
## `Capture.Writer.start!` can return it; the `io` that `init!` receives always
## has permission to record.
init! : App.Init(Model, [AlreadyRecording, FontUnavailable, PermissionDenied, ResourceLimit])
init! = App.init(
	startup_config,
	|io| {
		io.capture().start!(plot_recording)?

		font = Draw.read_builtin_font!()
		Ok({
			elapsed: 0,
			frames: 0,
			title: Text.Run.{ content: "Recording a plot", font, size: 24 }.prepare!()?,
			status: Text.Run.{ content: "captures/plot.webm", font, size: 14 }.prepare!()?,
		})
	},
)

## Elapsed time advances on the tick rather than inside the draw, so the plot
## is a pure function of the model when `render!` runs.
##
## Nothing here waits, so there is no task to spawn and no message to fold in.
## A recording's outcome arrives on `input.capture` instead: it is sampled like
## the devices and the clock, not asked for with an effect.
Msg : []

PlotProgress : { elapsed : F32, frames : U64 }

## Use the host progress sample. A headless run reports Idle and keeps running.
advance_plot : PlotProgress, { capture : Capture.Status, dt : F32 } -> Try(PlotProgress, [Exit(I64)])
advance_plot = |plot, { capture, dt }| {
	capture.exit_when_finished()?
	frames = match capture {
		Active(progress) => progress.frames
		_ => plot.frames
	}
	Ok({ elapsed: plot.elapsed + dt, frames })
}

## An idle host cycle still advances the plot.
expect advance_plot({ elapsed: 1, frames: 0 }, { capture: Idle, dt: 0.5 }) == Ok({ elapsed: 1.5, frames: 0 })

## An active recording uses the recorded frame count.
expect advance_plot({ elapsed: 1, frames: 0 }, { capture: Active({ frames: 3, dropped: 0 }), dt: 0.5 })
	== Ok({ elapsed: 1.5, frames: 3 })

## A finalized recording exits successfully.
expect advance_plot({ elapsed: 1, frames: 0 }, { capture: Finished({ frames: 3, bytes: 8 }), dt: 0.5 }) == Err(Exit(0))

## A failed encoder exits with a failure status.
expect advance_plot({ elapsed: 1, frames: 0 }, { capture: Failed({ frames: 0, reason: WriteFailed }), dt: 0.5 }) == Err(Exit(1))

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	next = advance_plot({ elapsed: model.elapsed, frames: model.frames }, { capture: input.capture, dt: input.time.elapsed_seconds })?
	Ok({ ..model, elapsed: next.elapsed, frames: next.frames })
}

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	size = frame.read_size!()
	frame.rectangle_gradient_v!({ x: 0, y: 0, width: size.width, height: size.height, color_top: bg_top, color_bottom: bg_bottom })

	model.title.draw!(frame, { position: { x: 32, y: 26 }, color: ink })

	# A recording indicator that reads at a glance in the finished file: the
	# dot pulses on the same fixed step the frames are captured on.
	pulse = 4 + 2 * F32.sin(model.elapsed * 6)
	frame.circle!({ center: { x: 38, y: 66 }, radius: pulse, style: Draw.filled(rec) })
	model.status.draw!(frame, { position: { x: 52, y: 58 }, color: muted })

	draw_progress!(frame, { x: size.width - 232, y: 34, width: 200, frames: model.frames })
	draw_bars!(frame, { elapsed: model.elapsed, size })
	Ok({})
}

## How much of the recording is written, as a bar and a count. `frames` comes
## from `input.capture`, so this is the host's number rather than a guess.
draw_progress! : Draw.Frame, { x : F32, y : F32, width : F32, frames : U64 } => {}
draw_progress! = |frame, at| {
	share = F32.min(U64.to_f32(at.frames) / U64.to_f32(recorded_frames), 1)
	frame.text_at!({ position: { x: at.x, y: at.y }, text: "${U64.to_str(at.frames)} / ${U64.to_str(recorded_frames)} frames", size: 13, color: muted })
	frame.rounded_rectangle!({ x: at.x, y: at.y + 22, width: at.width, height: 6, radius: 0.5, segments: 6, style: Draw.filled(track) })
	if share > 0 {
		frame.rounded_rectangle!({ x: at.x, y: at.y + 22, width: at.width * share, height: 6, radius: 0.5, segments: 6, style: Draw.filled(rec) })
	}
}

draw_bars! : Draw.Frame, { elapsed : F32, size : Math.Size } => {}
draw_bars! = |frame, { elapsed, size }| {
	baseline = size.height - 44

	# Four gridlines behind the bars, so the wave has something to be measured
	# against and a duplicated frame is easier to spot.
	for index in 1.U64..=4 {
		step = U64.to_f32(index) * 42
		frame.line!({ start: { x: 32, y: baseline - step }, end: { x: size.width - 32, y: baseline - step }, stroke: Stroke({ color: grid, thickness: 1 }) })
	}
	frame.line!({ start: { x: 32, y: baseline }, end: { x: size.width - 32, y: baseline }, stroke: Stroke({ color: axis, thickness: 1.5 }) })

	for index in 0.U64..<bar_count {
		offset = U64.to_f32(index)
		# A travelling wave, so every frame differs and a dropped or
		# duplicated frame is visible in the finished sequence.
		phase = elapsed * 2.2 + offset * 0.5
		height = 40 + 90 * (1 + F32.sin(phase)) / 2
		x = 40 + offset * 46
		top = baseline - height
		# The gradient runs the bar's own length rather than the
		# window's, so a tall bar is brighter than a short one.
		frame.rectangle_gradient_v!({ x: x, y: top, width: 34, height: height, color_top: bar_top, color_bottom: bar_bottom })
		frame.rectangle!({ x: x, y: top, width: 34, height: 3, style: Draw.filled(bar_cap) })
		frame.circle!({ center: { x: x + 17, y: top - 10 }, radius: 2.5, style: Draw.filled(Color.with_alpha(bar_cap, 150)) })
	}
}

bg_top = Color.from_hex_rgb(0x0b0e17)

bg_bottom = Color.from_hex_rgb(0x171f31)

ink = Color.from_hex_rgb(0xe8ecf5)

muted = Color.from_hex_rgb(0x8a97b0)

grid = Color.from_hex_rgba(0xffffff1a)

axis = Color.from_hex_rgb(0x39445c)

track = Color.from_hex_rgb(0x232c3f)

rec = Color.from_hex_rgb(0xef7d7d)

bar_top = Color.from_hex_rgb(0x7fd6d0)

bar_bottom = Color.from_hex_rgb(0x4667b4)

bar_cap = Color.from_hex_rgb(0xbdf0ea)

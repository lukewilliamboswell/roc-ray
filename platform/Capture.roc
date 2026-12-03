## Screenshots and recordings of the app's rendered output.
##
## Record the window framebuffer as a PNG sequence, GIF, or WebM. Recorded
## frames use the window dimensions. Export a `Draw.RenderTexture` for a still
## image at another size.
##
## Every path here is relative to the output directory set with
## `App.Config.output_dir`, and one that would escape it -- absolute,
## containing `..`, or passing through a symbolic link -- is refused rather
## than rewritten. Captures are the app's own output, so they need no declared
## permission; being confined to the output directory is what makes that
## safe.
##
## `start!` and `stop!` control recording. `screenshot!` writes a presented
## frame, and `screenshot_texture!` writes an offscreen render texture.
## Recording state is sampled into `input.capture` each cycle.
##
## `read_pixel!` and `read_region!` return pixels from the last presented frame
## or a render texture without writing a file. Both are refused in `render!`.
##
import Host
import Files
import Resource
import Color
import Draw

CaptureFormat := [Png, Gif, WebM].{
	is_eq : _
}

CaptureScale := [Full, Half, Quarter, Ratio({ numerator : U32, denominator : U32 })].{
	is_eq : _
}

CaptureTiming := [RealTime, FixedStep].{
	is_eq : _
}

CaptureCursor := [NoCursor, DrawCursor].{
	is_eq : _
}

CaptureQuality := [Fast, Balanced, Best].{
	is_eq : _
}

Capture := [].{

	## Container and codec written for a capture.
	##
	## `Png` writes a numbered still per captured frame. `Gif` and `WebM` each
	## write a single animated file, encoded incrementally as frames arrive --
	## so memory stays bounded by one frame and the length of a recording is
	## limited only by `limit` and by disk space.
	##
	## `CaptureFormat` in the signature is the module-private nominal this
	## aliases; `Capture.Format` is the name to write.
	Format : CaptureFormat

	## How far each captured frame is downscaled from the framebuffer.
	##
	## Scaling happens after rendering, so it shrinks the output file without
	## changing the window size or what the app draws. A ratio that would round
	## an axis to zero is clamped to one pixel.
	Scale : CaptureScale

	## Whether simulation time follows the wall clock or advances in exact steps.
	##
	## Reading back the framebuffer stalls the GPU, so a `RealTime` recording
	## bakes that stutter into the output and differs between runs. `FixedStep`
	## reports `1/fps` as the frame delta regardless of how long the frame
	## actually took, which is smooth and reproducible.
	Timing : CaptureTiming

	## Whether the host composites a pointer glyph into captured frames.
	##
	## The operating system cursor is not part of the framebuffer, so a
	## recording never shows a pointer unless something draws one.
	Cursor : CaptureCursor

	## How hard the encoder works to choose colours for each frame.
	##
	## This setting affects `Gif` and is ignored by `Png` and `WebM`.
	##
	## `Best` searches the full colour depth. `Balanced` is the default and
	## trades at most 16/255 channel error for faster encoding on flat-colour
	## frames. `Fast` uses a coarser palette and may show visible banding.
	Quality : CaptureQuality

	## The maximum number of frames handed to the encoder, or manual stop.
	## A zero-frame recording completes without capturing a frame.
	Limit : [Frames(U64), UntilStopped]

	## Record each frame, or one in every group of the given size.
	Keep : [EveryFrame, EveryNth(U32)]

	## Properties validated together by `recording`.
	RecordingProps := {
		path : Files.RelativePath,
		format : Format ?? Gif,
		fps : U32 ?? 25,
		limit : Limit ?? Frames(300),
		scale : Scale ?? Half,
		keep : Keep ?? EveryFrame,
		timing : Timing ?? FixedStep,
		cursor : Cursor ?? NoCursor,
		quality : Quality ?? Balanced,
	}.{
		is_eq : _
	}

	## A validated recording request.
	Recording :: RecordingProps.{
		is_eq : _
	}

	## Why a recording's properties cannot be used.
	RecordingError : [
		InvalidFps(U32),
		InvalidStride(U32),
		InvalidScale({ numerator : U32, denominator : U32 }),
	]

	## Validate a recording before requesting it from the host. The rate must
	## fit in a positive signed 32-bit integer. A custom scale must be positive
	## and no greater than one, and an explicit frame stride must be positive.
	recording : RecordingProps -> Try(Recording, RecordingError)
	recording = |props| {
		if props.fps == 0 or props.fps > 2147483647 {
			return Err(InvalidFps(props.fps))
		}
		stride = frame_stride(props.keep)
		if stride == 0 {
			return Err(InvalidStride(stride))
		}
		ratio = scale_ratio(props.scale)
		if ratio.numerator == 0 or ratio.denominator == 0 or ratio.numerator > ratio.denominator {
			return Err(InvalidScale(ratio))
		}
		Ok(Recording.(props))
	}

	## Live recording state, sampled onto every `App.Input` as `input.capture`.
	##
	## `Finished` remains observable after automatic finalization at the frame cap.
	Status := [
		Idle,
		Active({ frames : U64, dropped : U64 }),
		Finished({ frames : U64, bytes : U64 }),
		Failed({ frames : U64, reason : FailureReason }),
	].{
		is_eq : _

		## Exit a recording demo after a definitive result. Keep running while
		## it starts or records. A failed recording exits with code 1.
		exit_when_finished : Status -> Try({}, [Exit(I64)])
		exit_when_finished = |status|
			match status {
				Idle => Ok({})
				Active(_) => Ok({})
				Finished(_) => Err(Exit(0))
				Failed(_) => Err(Exit(1))
			}
	}

	## Why a recording is not running.
	##
	## `PathInvalid`, `PathEscapesOutputDir`, `AlreadyRecording`, and
	## `BudgetExceeded` reject a start request before anything is written. The
	## remaining reasons may stop an active recording.
	FailureReason : [
		PathInvalid,
		PathEscapesOutputDir,
		AlreadyRecording,
		BudgetExceeded,
		UnsupportedFormat,
		OutOfMemory,
		WriteFailed,
		EncodeFailed,
	]

	## Why a screenshot did not become a file.
	##
	## `PathInvalid` is a path the sandbox cannot even resolve: empty, absolute,
	## containing `..`, or holding a NUL byte. `PathEscapesOutputDir` is the
	## resolvable path that lands outside the output directory. Both are the
	## app's own string to fix.
	##
	## `Busy` is the host at its limit across every capture request at once, so
	## nothing was captured or written. It is about right now: the same
	## screenshot offered on a later frame may well be taken, which is what
	## separates it from `Unavailable`. `AlreadyPending` is narrower still --
	## this app's own previous screenshot is still waiting for its frame.
	##
	## `Unavailable` is the host having no capture facility to use at all --
	## the app is shutting down and the wait was cancelled before the frame
	## ended. It is not what a call from the wrong callback gets: that is a
	## programmer error and stops the app. See `screenshot!`.
	ScreenshotError : [PermissionDenied, PathInvalid, PathEscapesOutputDir, AlreadyPending, WriteFailed, Busy, Unavailable]

	## Why an offscreen export did not become a file.
	##
	## `TargetUnavailable` is a render target that no longer resolves to a host
	## resource -- a released one, or the `Draw.RenderTexture.stub` a pure test
	## holds. `BudgetExceeded` is an image too large for the host to hold at all,
	## so retrying will not help; `Busy` is one that would fit if other exports
	## were not still running, so a later frame may take it. `Unavailable` is the app
	## shutting down before the write started.
	TextureExportError : [
		PermissionDenied,
		PathInvalid,
		PathEscapesOutputDir,
		TargetUnavailable,
		BudgetExceeded,
		Busy,
		OutOfMemory,
		ReadbackFailed,
		WriteFailed,
		Unavailable,
	]

	## Where a pixel readback takes its pixels from.
	##
	## `Screen` is the last frame the host presented, which is the frame on
	## screen while `update!` runs, at the framebuffer's own size. `Target` is
	## an offscreen `Draw.RenderTexture`, holding whatever the last completed
	## `render!` drew into it, at the target's own size.
	Source : [Screen, Target(Draw.RenderTexture)]

	## A rectangle of pixels, in pixels right and down from the source's
	## top-left corner.
	Region : {
		x : I32,
		y : I32,
		width : I32,
		height : I32,
	}

	## Why a readback produced no pixels.
	##
	## RegionOutOfBounds means the requested point or rectangle is outside
	## the source. BudgetExceeded means a source or requested RGBA result
	## exceeds what a single readback can hold. Busy means other captures or
	## retained byte lists are holding capacity that can become available.
	## TargetUnavailable means the target handle no longer resolves.
	## ReadbackFailed means the driver could not return the pixels.
	## Unavailable means a headless run or a Screen read before the first
	## requested frame has been presented.
	PixelReadError : [RegionOutOfBounds, TargetUnavailable, BudgetExceeded, Busy, ReadbackFailed, Unavailable]

	## Read the colour of one pixel.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	##
	## This is the cheap read. A point needs no allocation and no delivery slot,
	## which a one-pixel `read_region!` would still take for the same four
	## bytes, so a colour picker should ask for a point.
	##
	## ```roc
	## picked = match Capture.read_pixel!(Screen, { x: 40, y: 24 }) {
	##     Ok(color) => color
	##     Err(_) => Color.black
	## }
	## ```
	##
	## Reading `Screen` costs one full framebuffer readback per frame for as
	## long as the app keeps reading: the host snapshots the frame it presents
	## so that a later `update!` has defined pixels to look at, and stops
	## snapshotting once a frame goes by with no read. Nothing is snapshotted
	## before the first read, so the first `Screen` read of a run -- and every
	## `Screen` read from `init!`, which runs before any frame -- is
	## `Unavailable`, and the next cycle's read is not.
	##
	## Reading `Target` costs one readback of the whole target per call, however
	## small the point, because that is what the graphics API will give. Read a
	## region once rather than a point many times.
	##
	## A headless run has no pixels of any kind and returns `Unavailable`, so an
	## app that reads pixels has to say what it does without them before it can
	## run under `--host-headless`.
	read_pixel! : Source, { x : I32, y : I32 } => Try(Color.Rgba, PixelReadError)
	read_pixel! = |source, point| {
		# closed error union to open error union
		match Host.capture_read_pixel!({ source: pixel_source(source), x: point.x, y: point.y }) {
			Ok(pixel) => Ok(Color.rgba(pixel.r, pixel.g, pixel.b, pixel.a))
			Err(BudgetExceeded) => Err(BudgetExceeded)
			Err(Busy) => Err(Busy)
			Err(ReadbackFailed) => Err(ReadbackFailed)
			Err(RegionOutOfBounds) => Err(RegionOutOfBounds)
			Err(TargetUnavailable) => Err(TargetUnavailable)
			Err(Unavailable) => Err(Unavailable)
		}
	}

	## Read a rectangle of a source as packed RGBA8 bytes.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	##
	## The bytes are row-major and top-down: four bytes per pixel in red,
	## green, blue, alpha order, `width` pixels per row, the source's topmost
	## requested row first. A `Screen` region is always opaque, because reading
	## the framebuffer forces alpha; a `Target` region keeps the alpha the app
	## drew.
	##
	## ```roc
	## strip = Capture.read_region!(Target(poster), { x: 0, y: 0, width: 64, height: 1 })?
	## ```
	##
	## The list is handed over rather than copied, so a large region costs no
	## second buffer -- and, like every other handed-over byte list, it occupies
	## one of a bounded number of delivery slots until the app drops it. A read
	## with no slot free is `Busy`.
	##
	## The bound is `Capture.max_readback_bytes`: a region above it is
	## `BudgetExceeded`. The
	## per-call and per-frame costs are the ones `read_pixel!` describes; this is
	## not a per-frame operation on a whole window.
	read_region! : Source, Region => Try(List(U8), PixelReadError)
	read_region! = |source, region| {
		result = Host.capture_read_region!({
			source: pixel_source(source),
			x: region.x,
			y: region.y,
			width: region.width,
			height: region.height,
		})
		# closed error union to open error union
		match result {
			Ok(bytes) => Ok(bytes)
			Err(BudgetExceeded) => Err(BudgetExceeded)
			Err(Busy) => Err(Busy)
			Err(ReadbackFailed) => Err(ReadbackFailed)
			Err(RegionOutOfBounds) => Err(RegionOutOfBounds)
			Err(TargetUnavailable) => Err(TargetUnavailable)
			Err(Unavailable) => Err(Unavailable)
		}
	}

	## Most RGBA bytes one `read_region!` may deliver: 128 mebibytes, which is
	## 8192 by 4096 pixels.
	##
	## `screenshot_texture!` draws on the same budget, for the same reason: each
	## holds one whole RGBA image in host memory while it works, so the two
	## cannot both be given the whole of it.
	max_readback_bytes : U64
	max_readback_bytes = 128 * 1024 * 1024

	## Refusals a start reports directly.
	StartError : [AlreadyRecording, PermissionDenied]

	## A stop can report an earlier recording failure or an error while
	## finalizing its file.
	StopError : [
		PermissionDenied,
		NotRecording,
		AlreadyRecording,
		BudgetExceeded,
		PathInvalid,
		PathEscapesOutputDir,
		UnsupportedFormat,
		OutOfMemory,
		WriteFailed,
		EncodeFailed,
	]

	## Opaque capture authority supplied by App.Io. Captures are the app's own
	## output, confined beneath its output directory, and need no declaration.
	Writer :: Resource.Authority.{

		## Private platform construction; no application can manufacture the argument.
		from_host : Resource.Authority -> Writer
		from_host = |authority| Writer.(authority)

		## Write one PNG of the app's rendered output.
		##
		## The framebuffer is read back at the end of the frame that asked -- after
		## the draw batch is flushed and before the buffers are swapped, so the
		## pixels are the ones just drawn -- and the PNG is encoded and written off
		## the frame thread. This call waits for that write, so it parks the task
		## until the file exists and returns the write's own outcome.
		##
		## Legal only in a task, where it parks the task; refused in `init!`,
		## `update!`, and `render!`. Every other waiting effect also works in
		## `init!`, where it blocks; a screenshot cannot, because what it waits for
		## is the end of a frame and `init!` runs before the frame loop has drawn
		## one. Spawn a task from `update!` instead -- on the first cycle if the
		## shot is meant to be of the first frame:
		##
		## ```roc
		## if input.time.cycle_count == 0 {
		##     Task.spawn!(input, || Shot(io.capture().screenshot!("frame0.png")))
		## }
		## ```
		##
		## A headless run has no framebuffer at all and returns `Ok({})` without
		## writing, so a screenshotting app still runs under `--host-headless`.
		##
		## Only one screenshot can be pending: asking for a second one while the
		## first is still waiting for its frame returns `AlreadyPending`.
		screenshot! : Writer, Files.RelativePath => Try({}, ScreenshotError)
		screenshot! = |Writer.(authority), path| perform_screenshot!(authority, path)

		## Write one PNG of what a render target holds, at the target's own size.
		##
		## This is how an app exports an image larger than its window: draw the
		## composition into a `Draw.RenderTexture` of the size the output needs and
		## export the target rather than the frame. Transparency survives, unlike a
		## `screenshot!`, whose framebuffer readback is always opaque.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`. Nothing here waits on the
		## frame loop, which is why `init!` is allowed where a `screenshot!` cannot
		## be -- but drawing into a target is only possible during `render!`, so a
		## target no `render!` has drawn into holds undefined pixels.
		##
		## The pixels are the ones the last completed `render!` left in the target,
		## so an app that draws its composition every frame exports what it last
		## showed. The path is resolved under the output directory exactly as
		## `screenshot!` resolves one.
		##
		## A headless run has no pixels to read and returns `Ok({})` without writing,
		## so an exporting app still runs under `--host-headless`.
		##
		## ```roc
		## Task.spawn!(input, || Exported(io.capture().screenshot_texture!(poster, "poster.png")))
		## ```
		screenshot_texture! : Writer, Draw.RenderTexture, Files.RelativePath => Try({}, TextureExportError)
		screenshot_texture! = |Writer.(authority), target, path| perform_screenshot_texture!(authority, target, path)

		## Begin recording.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		##
		## Frames accumulate until the recording hits its frame cap, `Capture.Writer.stop!`
		## is called, or the app exits -- all three finalize the file.
		##
		## A rejected start appears as `Failed` in `input.capture` on the next cycle.
		## This call returns `PermissionDenied` for invalid authority or
		## `AlreadyRecording` when it leaves an active recording running.
		start! : Writer, Recording => Try({}, StartError)
		start! = |Writer.(authority), request| perform_start!(authority, request)

		## Finish the current recording and write its file.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`. An encode and
		## a file write would otherwise land in the middle of drawing a frame.
		##
		## Stopping without a running recording returns `NotRecording`. A successful
		## stop reports the frame count and file size as `Finished` in the next input.
		stop! : Writer => Try({}, StopError)
		stop! = |Writer.(authority)| perform_stop!(authority)

	}

}

## A recording can choose its path and use the default settings.
expect Capture.recording({ path: "demo.gif" }).is_ok()

## Zero frames and manual stop produce different recording requests.
expect Capture.recording({ path: "demo.gif", limit: Frames(0) }) != Capture.recording({ path: "demo.gif", limit: UntilStopped })

## A zero recording rate is rejected.
expect Capture.recording({ path: "demo.gif", fps: 0 }) == Err(InvalidFps(0))

## A recording rate outside the encoder's signed range is rejected.
expect Capture.recording({ path: "demo.gif", fps: 2147483648 }) == Err(InvalidFps(2147483648))

## An explicit zero stride is rejected.
expect Capture.recording({ path: "demo.gif", keep: EveryNth(0) }) == Err(InvalidStride(0))

## A zero numerator is rejected.
expect Capture.recording({ path: "demo.gif", scale: Ratio({ numerator: 0, denominator: 4 }) }) == Err(InvalidScale({ numerator: 0, denominator: 4 }))

## A zero denominator is rejected.
expect Capture.recording({ path: "demo.gif", scale: Ratio({ numerator: 1, denominator: 0 }) }) == Err(InvalidScale({ numerator: 1, denominator: 0 }))

## An upscaling ratio is rejected.
expect Capture.recording({ path: "demo.gif", scale: Ratio({ numerator: 3, denominator: 2 }) }) == Err(InvalidScale({ numerator: 3, denominator: 2 }))

## An idle demo keeps running.
expect Capture.Status.exit_when_finished(Idle) == Ok({})

## An active demo keeps running.
expect Capture.Status.exit_when_finished(Active({ frames: 10, dropped: 0 })) == Ok({})

## A finished demo exits successfully.
expect Capture.Status.exit_when_finished(Finished({ frames: 150, bytes: 4096 })) == Err(Exit(0))

## A failed demo exits unsuccessfully.
expect Capture.Status.exit_when_finished(Failed({ frames: 5, reason: WriteFailed })) == Err(Exit(1))

## Different capture formats compare unequal.
expect CaptureFormat.is_eq(Png, Gif) == Bool.False

## Half and full scale compare unequal.
expect CaptureScale.is_eq(Half, Full) == Bool.False

## Ratio equality compares both values.
expect CaptureScale.is_eq(Ratio({ numerator: 1, denominator: 2 }), Ratio({ numerator: 1, denominator: 2 }))

## Ratios with different numerators compare unequal.
expect !CaptureScale.is_eq(Ratio({ numerator: 1, denominator: 2 }), Ratio({ numerator: 2, denominator: 2 }))

## Ratios with different denominators compare unequal.
expect !CaptureScale.is_eq(Ratio({ numerator: 1, denominator: 2 }), Ratio({ numerator: 1, denominator: 3 }))

## A named scale and a ratio remain distinct tags.
expect !CaptureScale.is_eq(Half, Ratio({ numerator: 1, denominator: 2 }))

## The two capture timing modes compare unequal.
expect !CaptureTiming.is_eq(RealTime, FixedStep)

## Cursor inclusion changes equality.
expect !CaptureCursor.is_eq(NoCursor, DrawCursor)

## Encoding quality changes equality.
expect !CaptureQuality.is_eq(Fast, Best)

pixel_source : Capture.Source -> Host.CapturePixelSource
pixel_source = |source|
	match source {
		Screen => Screen
		Target(target) => Target(target.for_host())
	}

## Private authority-taking implementations.
perform_screenshot! : Resource.Authority, Files.RelativePath => Try({}, Capture.ScreenshotError)
perform_screenshot! = |authority, path| {
	# closed error union to open error union
	match Host.capture_screenshot!(authority, path.to_str()) {
		Ok({}) => Ok({})
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(AlreadyPending) => Err(AlreadyPending)
		Err(Busy) => Err(Busy)
		Err(PathEscapesOutputDir) => Err(PathEscapesOutputDir)
		Err(PathInvalid) => Err(PathInvalid)
		Err(Unavailable) => Err(Unavailable)
		Err(WriteFailed) => Err(WriteFailed)
	}
}

perform_screenshot_texture! : Resource.Authority, Draw.RenderTexture, Files.RelativePath => Try({}, Capture.TextureExportError)
perform_screenshot_texture! = |authority, target, path| {
	# closed error union to open error union
	match Host.capture_screenshot_texture!(authority, { target: target.for_host(), path: path.to_str() }) {
		Ok({}) => Ok({})
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(BudgetExceeded) => Err(BudgetExceeded)
		Err(Busy) => Err(Busy)
		Err(OutOfMemory) => Err(OutOfMemory)
		Err(PathEscapesOutputDir) => Err(PathEscapesOutputDir)
		Err(PathInvalid) => Err(PathInvalid)
		Err(ReadbackFailed) => Err(ReadbackFailed)
		Err(TargetUnavailable) => Err(TargetUnavailable)
		Err(Unavailable) => Err(Unavailable)
		Err(WriteFailed) => Err(WriteFailed)
	}
}

frame_stride : Capture.Keep -> U32
frame_stride = |keep|
	match keep {
		EveryFrame => 1
		EveryNth(n) => n
	}

scale_ratio : Capture.Scale -> { numerator : U32, denominator : U32 }
scale_ratio = |scale|
	match scale {
		Full => { numerator: 1, denominator: 1 }
		Half => { numerator: 1, denominator: 2 }
		Quarter => { numerator: 1, denominator: 4 }
		Ratio(value) => value
	}

## Every frame advances the encoder.
expect frame_stride(EveryFrame) == 1

## A stride keeps the configured fraction of frames.
expect frame_stride(EveryNth(3)) == 3

## Full scale preserves both axes.
expect scale_ratio(Full) == { numerator: 1, denominator: 1 }

## Half scale divides both axes by two.
expect scale_ratio(Half) == { numerator: 1, denominator: 2 }

## Quarter scale divides both axes by four.
expect scale_ratio(Quarter) == { numerator: 1, denominator: 4 }

## Custom scaling passes both ratio components unchanged.
expect scale_ratio(Ratio({ numerator: 2, denominator: 3 })) == { numerator: 2, denominator: 3 }

perform_start! : Resource.Authority, Capture.Recording => Try({}, Capture.StartError)
perform_start! = |authority, Capture.Recording.(props)| {
	ratio = scale_ratio(props.scale)
	request : Host.CaptureStartRecording
	request = {
		path: props.path.to_str(),
		format: match props.format {
			Png => Png
			Gif => Gif
			WebM => WebM
		},
		fps: U32.to_i32_wrap(props.fps),
		limit: props.limit,
		scale_numerator: ratio.numerator,
		scale_denominator: ratio.denominator,
		every_nth: frame_stride(props.keep),
		timing: match props.timing {
			RealTime => RealTime
			FixedStep => FixedStep
		},
		cursor: match props.cursor {
			NoCursor => NoCursor
			DrawCursor => DrawCursor
		},
		quality: match props.quality {
			Fast => Fast
			Balanced => Balanced
			Best => Best
		},
	}
	match Host.capture_start_recording!(authority, request) {
		Ok({}) => Ok({})
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(AlreadyRecording) => Err(AlreadyRecording)
		# These refusals are latched for the next input.capture sample.
		Err(BudgetExceeded) => Ok({})
		Err(PathEscapesOutputDir) => Ok({})
		Err(PathInvalid) => Ok({})
		Err(UnsupportedFormat) => Ok({})
		Err(OutOfMemory) => Ok({})
		Err(WriteFailed) => Ok({})
		Err(EncodeFailed) => Ok({})
	}
}

perform_stop! : Resource.Authority => Try({}, Capture.StopError)
perform_stop! = |authority| {
	match Host.capture_stop_recording!(authority) {
		Ok(_) => Ok({})
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(NotRecording) => Err(NotRecording)
		Err(AlreadyRecording) => Err(AlreadyRecording)
		Err(BudgetExceeded) => Err(BudgetExceeded)
		Err(PathEscapesOutputDir) => Err(PathEscapesOutputDir)
		Err(PathInvalid) => Err(PathInvalid)
		Err(UnsupportedFormat) => Err(UnsupportedFormat)
		Err(OutOfMemory) => Err(OutOfMemory)
		Err(WriteFailed) => Err(WriteFailed)
		Err(EncodeFailed) => Err(EncodeFailed)
	}
}

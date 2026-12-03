## Exercises a full screenshot followed by a half-size PNG recording in a
## window that requests a multisampled default framebuffer.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Capture
import rr.Color
import rr.Draw
import rr.Task

Model : [ZeroFrameRecording, WaitingForScreenshot, Recording]

Msg : [ScreenshotFinished(Try({}, Capture.ScreenshotError))]

Verdict : [Passed, ScreenshotFailed, RecordingStartFailed, RecordingFailed, TimedOut, ZeroFrameRecordingFailed]

program = { init!, update!, render! }

recorded_frames = 2.U64

cycle_limit = 600.U64

exit_code : Verdict -> I64
exit_code = |verdict|
	match verdict {
		Passed => 0
		ScreenshotFailed => 1
		RecordingStartFailed => 2
		RecordingFailed => 3
		TimedOut => 4
		ZeroFrameRecordingFailed => 5
	}

recording =
	Capture.recording({
		path: "half.png",
		format: Png,
		limit: Frames(recorded_frames),
	}) ?? crash "msaa_capture: invalid fixed recording properties"

zero_frames =
	Capture.recording({
		path: "empty.gif",
		limit: Frames(0),
	}) ?? crash "msaa_capture: invalid zero-frame recording properties"

init! : App.Init(Model, [AlreadyRecording, PermissionDenied])
init! = App.init(
	{
		title: "RocRay MSAA Capture Probe",
		size: { width: 320, height: 240 },
		antialiasing: PreferMsaa4x,
		frame_pacing: Capped(120),
		output_dir: "captures",
	},
	|io| {
		io.capture().start!(zero_frames)?
		Ok(ZeroFrameRecording)
	},
)

next_action : Model, U64, List(Msg), Capture.Status -> [Wait, TakeScreenshot, StartRecording, End(Verdict)]
next_action = |model, cycle, messages, status|
	if cycle >= cycle_limit {
		End(TimedOut)
	} else {
		match model {
			ZeroFrameRecording =>
				match status {
					Finished({ frames: 0, bytes: 0 }) => TakeScreenshot
					_ => End(ZeroFrameRecordingFailed)
				}
			WaitingForScreenshot =>
				match List.first(messages) {
					Ok(ScreenshotFinished(Ok({}))) => StartRecording
					Ok(ScreenshotFinished(Err(_))) => End(ScreenshotFailed)
					Err(_) => Wait
				}
			Recording =>
				match status {
					Finished({ frames, bytes }) =>
						if frames == recorded_frames and bytes > 0 {
							End(Passed)
						} else {
							End(RecordingFailed)
						}
					Failed(_) => End(RecordingFailed)
					Idle | Active(_) => Wait
				}
		}
	}

## A zero-frame capture finishes without bytes before the screenshot is requested.
expect next_action(ZeroFrameRecording, 0, [], Finished({ frames: 0, bytes: 0 })) == TakeScreenshot

## A zero-frame capture that writes bytes fails the probe.
expect next_action(ZeroFrameRecording, 0, [], Finished({ frames: 0, bytes: 1 })) == End(ZeroFrameRecordingFailed)

## Wait for the screenshot message before opening the recording.
expect next_action(WaitingForScreenshot, 1, [], Idle) == Wait

## A successful screenshot opens the recording on a later frame.
expect next_action(WaitingForScreenshot, 2, [ScreenshotFinished(Ok({}))], Idle) == StartRecording

## A screenshot error fails the probe.
expect next_action(WaitingForScreenshot, 2, [ScreenshotFinished(Err(WriteFailed))], Idle) == End(ScreenshotFailed)

## A recording is successful after writing both frames.
expect next_action(Recording, 4, [], Finished({ frames: 2, bytes: 10 })) == End(Passed)

## A recording that produced no bytes fails even at the expected frame count.
expect next_action(Recording, 4, [], Finished({ frames: 2, bytes: 0 })) == End(RecordingFailed)

## A prematurely finished recording fails.
expect next_action(Recording, 4, [], Finished({ frames: 1, bytes: 10 })) == End(RecordingFailed)

## A failed recording ends the probe.
expect next_action(Recording, 4, [], Failed({ frames: 1, reason: WriteFailed })) == End(RecordingFailed)

## An idle recording has no final outcome.
expect next_action(Recording, 3, [], Idle) == Wait

## Active recording has no final outcome.
expect next_action(Recording, 3, [], Active({ frames: 1, dropped: 0 })) == Wait

## A missing result times out at the cycle limit.
expect next_action(Recording, cycle_limit, [], Idle) == End(TimedOut)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io|
	match next_action(model, input.time.cycle_count, input.messages, input.capture) {
		Wait => Ok(model)
		End(verdict) => Err(Exit(exit_code(verdict)))
		TakeScreenshot =>
			{
				Task.spawn!(input, || ScreenshotFinished(io.capture().screenshot!("screenshot.png")))
				Ok(WaitingForScreenshot)
			}
		StartRecording =>
		# The screenshot has finished, leaving a separate frame for GPU downscaling.
			match io.capture().start!(recording) {
				Ok({}) => Ok(Recording)
				Err(_) => Err(Exit(exit_code(RecordingStartFailed)))
			}
	}

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, frame| {
	frame.clear!(Color.black)
	frame.rectangle_gradient_v!({
		x: 32,
		y: 24,
		width: 256,
		height: 192,
		color_top: Color.red,
		color_bottom: Color.blue,
	})
	Ok({})
}

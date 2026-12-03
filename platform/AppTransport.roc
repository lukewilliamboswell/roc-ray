## Private decoding of the flat records the host reports each cycle.
## This module is intentionally absent from the package exposes list.
import Capture
import Devices
import Keys
import Mouse

AppTransport := [].{

	## Closed event transport. Packed key codes are validated by the native
	## sampler; resolve the logical key through Roc's key table.
	InputEvent : [
		KeyPressed(Keys.KeyCode),
		KeyReleased(Keys.KeyCode),
		ButtonPressed(Mouse.Button, { x : F32, y : F32 }),
		ButtonReleased(Mouse.Button, { x : F32, y : F32 }),
		Wheel({ x : F32, y : F32 }),
		Text(Str),
	]

	## Resolve key names while preserving every event's order and payload.
	input_event : InputEvent -> Devices.Event
	input_event = |event|
		match event {
			KeyPressed(code) => KeyPressed(code.to_key())
			KeyReleased(code) => KeyReleased(code.to_key())
			ButtonPressed(button, at) => ButtonPressed(button, at)
			ButtonReleased(button, at) => ButtonReleased(button, at)
			Wheel(offset) => Wheel(offset)
			Text(text) => Text(text)
		}

	## Flat capture status sampled for one `App.Input`.
	AppRawCaptureStatus : {
		status : U8,
		err : U8,
		frames : U64,
		dropped : U64,
		bytes : U64,
	}

	## Turn the host's flat recording record into the public union.
	capture_status : AppRawCaptureStatus -> Capture.Status
	capture_status = |raw|
		if raw.status == capture_status_active {
			Active({ frames: raw.frames, dropped: raw.dropped })
		}
		else if raw.status == capture_status_failed {
			Failed({ frames: raw.frames, reason: capture_failure(raw.err) })
		}
		else if raw.status == capture_status_finished {
			Finished({ frames: raw.frames, bytes: raw.bytes })
		}
		else {
			Idle
		}
}

## `status` code for a running recording. Mirrored in `src/capture.zig`.
capture_status_active : U8
capture_status_active = 1

## `status` code for a recording that stopped early. Mirrored in `src/capture.zig`.
capture_status_failed : U8
capture_status_failed = 2

## `status` code for a recording that ran to its end and wrote its file.
## Mirrored in `src/capture.zig`.
capture_status_finished : U8
capture_status_finished = 3

## Name every failure code a recording can latch -- a start the host refused as
## well as a running recording that stopped early.
capture_failure : U8 -> Capture.FailureReason
capture_failure = |code|
	match code {
		1 => PathInvalid
		2 => PathEscapesOutputDir
		3 => AlreadyRecording
		5 => UnsupportedFormat
		6 => BudgetExceeded
		7 => OutOfMemory
		8 => WriteFailed
		9 => EncodeFailed
		_ => Unknown
	}

## An invalid capture path decodes as PathInvalid.
expect capture_failure(1) == PathInvalid

## A capture path outside the output directory decodes as PathEscapesOutputDir.
expect capture_failure(2) == PathEscapesOutputDir

## An overlapping start decodes as AlreadyRecording.
expect capture_failure(3) == AlreadyRecording

## An unavailable encoder decodes as UnsupportedFormat.
expect capture_failure(5) == UnsupportedFormat

## An exceeded capture budget decodes as BudgetExceeded.
expect capture_failure(6) == BudgetExceeded

## A capture allocation failure decodes as OutOfMemory.
expect capture_failure(7) == OutOfMemory

## A capture output failure decodes as WriteFailed.
expect capture_failure(8) == WriteFailed

## A capture encoding failure decodes as EncodeFailed.
expect capture_failure(9) == EncodeFailed

## A zero failure code decodes as Unknown.
expect capture_failure(0) == Unknown

## An unassigned failure code decodes as Unknown.
expect capture_failure(99) == Unknown

## A failure code above the known range decodes as Unknown.
expect capture_failure(200) == Unknown

## Zero capture status decodes as Idle.
expect AppTransport.capture_status({ status: 0, err: 0, frames: 0, dropped: 0, bytes: 0 }) == Idle

## Active capture keeps the frame and drop counts.
expect AppTransport.capture_status({ status: 1, err: 0, frames: 12, dropped: 3, bytes: 0 })
	== Active({ frames: 12, dropped: 3 })

## A failed capture keeps its frame count and typed reason.
expect AppTransport.capture_status({ status: 2, err: 8, frames: 4, dropped: 0, bytes: 0 })
	== Failed({ frames: 4, reason: WriteFailed })

## A finished capture reports its frame and byte counts.
expect AppTransport.capture_status({ status: 3, err: 0, frames: 90, dropped: 1, bytes: 4096 })
	== Finished({ frames: 90, bytes: 4096 })

## An unnamed key press keeps the packed code's key identity.
expect {
	match Keys.from_code(7) {
		Ok(Unnamed(code)) => AppTransport.input_event(KeyPressed(code)) == KeyPressed(Unnamed(code))
		_ => False
	}
}

## An unnamed key release keeps the packed code's key identity.
expect {
	match Keys.from_code(7) {
		Ok(Unnamed(code)) => AppTransport.input_event(KeyReleased(code)) == KeyReleased(Unnamed(code))
		_ => False
	}
}

## A click retains its button and the position where it happened.
expect AppTransport.input_event(ButtonPressed(Forward, { x: 2, y: 3 })) == ButtonPressed(Forward, { x: 2, y: 3 })

## A release retains its button and the position where it happened.
expect AppTransport.input_event(ButtonReleased(Back, { x: 1, y: 2 })) == ButtonReleased(Back, { x: 1, y: 2 })

## A wheel event retains both offsets.
expect AppTransport.input_event(Wheel({ x: -0.5, y: 2 })) == Wheel({ x: -0.5, y: 2 })

## An ordered text event retains the UTF-8 scalar.
expect AppTransport.input_event(Text("€")) == Text("€")

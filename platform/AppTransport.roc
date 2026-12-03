## Private key event transport for one host cycle.
## This module is intentionally absent from the package exposes list.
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
}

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

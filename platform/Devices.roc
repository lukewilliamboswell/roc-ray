## One cycle of keyboard, text, mouse and gamepad input.
##
## `App.Input` contains the host's observation as `input.devices`. A snapshot is
## pure data and grants no device authority.
##
## Two kinds of information are in it, and each field says which it is. A
## *state sample* is the latest value at the cycle boundary: a held key, the
## pointer position, a gamepad axis. An *interval event* is something that
## happened since the previous input: a press, a release, a typed character,
## a wheel notch. On a desktop host the keyboard, mouse-button, wheel and text
## events are recorded from the window system's own event callbacks, so an
## event that reaches the process is in the next input or reported as an
## overflow, never silently lost, with a latency of at most one cycle.
## Gamepad buttons are the exception: raylib polls them with no callback, so
## their edges are sampled and a press-and-release between two polls is lost.
##
## The interval events come in two views. The packed bits behind
## `is_key_pressed`, `mouse.is_button_pressed` and friends are the *coalesced* view:
## at least one press, at least one release, per key or button. `events` is
## the *record*: every event in delivery order, with count, order across
## sources and the pointer position of every click preserved up to a stated
## capacity. Read the bits for simple held-or-pressed logic; read the list
## when order or count matters -- a double tap, a drag that ended and began
## again between inputs, text editing where a keystroke has to land between
## two characters.
##
## Tests can start from `Devices.none` and set only the relevant state with the
## `with_key_*` and `with_mouse_*` methods.
##
## ```roc
## Devices.none.with_key_pressed(KeySpace)
## ```
import Keys
import Mouse
import Gamepad
import DeviceState

Devices := [].{

	## Everything the host sampled from the input devices for one cycle.
	##
	## Reach for the methods rather than indexing the packed lists directly:
	## `input.is_key_pressed(KeyW)`, `input.mouse.position()`,
	## `input.gamepad(One)`.
	Snapshot := {
		## Packed per-key state, one byte per raylib key code. Each byte stores
		## a held bit, which is a state sample, and pressed and released bits,
		## which are interval events: set when at least one press (release) of
		## that key happened since the previous input. Several presses of one
		## key in one interval coalesce into one bit; the count and the order
		## are not retained. A key tapped between two cycles is therefore
		## pressed and released in one input and held in neither. Use the
		## `is_key_down`/`is_key_pressed`/`is_key_released` methods.
		keys : List(U8),

		## UTF-8 text typed since the previous input, in the order
		## typed. This is distinct from physical key state and respects the
		## active keyboard layout. At most 32 Unicode scalars are delivered
		## per input. Use the ordered `events` to relate text to key edges.
		text_input : Str,

		## `Overflowed` when additional Unicode scalars arrived past the
		## 32 retained in `text_input`.
		text_input_status : Status,

		## Every key edge, click, wheel notch and typed character since the
		## previous input, in the order the window system delivered them,
		## across all of those sources. This is the authoritative record the
		## packed bits and `text_input` summarize: where the bits coalesce two
		## taps into one, this holds both; where `text_input` is bounded at
		## 32, this holds text in order relative to the key edges around it;
		## a click includes the pointer position where it happened. At most 256
		## events per input; past that the rest are discarded and
		## `events_status` reports `Overflowed`, while the bits, the wheel sum and
		## `text_input` keep recording regardless, so the coalesced view is
		## complete even when the list is not. Gamepad buttons are sampled and
		## never appear here.
		events : List(Event),

		## `Overflowed` when additional events arrived past the 256
		## retained in `events`.
		events_status : Status,

		## Gamepad input sampled once per host-cycle input. The held bits and
		## axes are state samples; the pressed and released bits are derived by
		## comparing two samples, so a button pressed and released between two
		## cycles is not seen. The `gamepad` method returns a connected view.
		gamepads : Gamepad.Snapshot,

		## Mouse buttons, position, movement, and wheel for this input. Position
		## and the held bits are state samples at the cycle boundary; pressed
		## and released bits are interval events, coalesced per button like
		## keys; the wheel is the sum of every notch in the interval. Clicks in
		## one interval share the boundary position. Receivers are on
		## `Mouse.Snapshot`.
		mouse : Mouse.Snapshot,
	}.{

		## Whether a key is held at the cycle boundary.
		is_key_down : Snapshot, Keys.Key -> Bool
		is_key_down = |input, key| key_state(input.keys, key, DeviceState.held)

		## Whether a key was pressed at least once since the previous input. A
		## tap between cycles reports both a press and a release. The ordered
		## record of every press is in this snapshot's `events`.
		is_key_pressed : Snapshot, Keys.Key -> Bool
		is_key_pressed = |input, key| key_state(input.keys, key, DeviceState.pressed)

		## Whether a key was released at least once since the previous input.
		is_key_released : Snapshot, Keys.Key -> Bool
		is_key_released = |input, key| key_state(input.keys, key, DeviceState.released)

		## Resolve a gamepad slot in this input's sampled snapshot. The returned
		## pad is snapshot-scoped; query it now rather than retaining it in the
		## model.
		gamepad : Snapshot, Gamepad.Id -> [Connected(Gamepad.View), Disconnected]
		gamepad = |input, id| input.gamepads.lookup(id)

		## Say that one key is held, as `Devices.none.with_key_down(KeyW)`.
		##
		## Each `with_key_*` states the complete state of the key it names,
		## replacing whatever that key had. Different keys are independent
		## bytes, so these compose:
		## `Devices.none.with_key_pressed(KeySpace).with_key_down(KeyLeftShift)`.
		##
		## Only a snapshot with the host's packed list lengths can hold these.
		## Start from `Devices.none`.
		with_key_down : Snapshot, Keys.Key -> Snapshot
		with_key_down = |input, key| with_key_state(input, key, DeviceState.held)

		## Say that one key went down this cycle, as
		## `Devices.none.with_key_pressed(KeySpace)`.
		##
		## A key pressed this cycle is also held, which is how the host packs it,
		## so this satisfies `is_key_down` as well as `is_key_pressed`.
		with_key_pressed : Snapshot, Keys.Key -> Snapshot
		with_key_pressed = |input, key| with_key_state(input, key, U8.bitwise_or(DeviceState.held, DeviceState.pressed))

		## Say that one key came up this cycle, as
		## `Devices.none.with_key_released(KeySpace)`.
		##
		## A key released this cycle is no longer held, which is how the host
		## packs it, so `is_key_released` is true and `is_key_down` is false.
		with_key_released : Snapshot, Keys.Key -> Snapshot
		with_key_released = |input, key| with_key_state(input, key, DeviceState.released)

		## Place the pointer, as `Devices.none.with_mouse_position({ x: 40, y: 12 })`.
		with_mouse_position : Snapshot, { x : F32, y : F32 } -> Snapshot
		with_mouse_position = |input, pos| Snapshot.{
			..snapshot_fields(input),
			mouse: Mouse.Snapshot.{ ..mouse_fields(input.mouse), x: pos.x, y: pos.y },
		}

		## Say how far the pointer moved this cycle, which is what
		## `input.mouse.delta()` reports.
		with_mouse_delta : Snapshot, { x : F32, y : F32 } -> Snapshot
		with_mouse_delta = |input, delta| Snapshot.{
			..snapshot_fields(input),
			mouse: Mouse.Snapshot.{ ..mouse_fields(input.mouse), delta_x: delta.x, delta_y: delta.y },
		}

		## Say how far the wheel moved this cycle, which is what
		## `input.mouse.wheel_delta()` reports.
		##
		## `wheel` is set to the vertical movement, matching how the host samples
		## a one-dimensional wheel alongside the two-axis one.
		with_mouse_wheel : Snapshot, { x : F32, y : F32 } -> Snapshot
		with_mouse_wheel = |input, wheel| Snapshot.{
			..snapshot_fields(input),
			mouse: Mouse.Snapshot.{ ..mouse_fields(input.mouse), wheel_x: wheel.x, wheel_y: wheel.y },
		}

		## Say that one mouse button is held. The `with_mouse_button_*` family
		## states the complete state of the button it names, exactly as the
		## `with_key_*` family does.
		with_mouse_button_down : Snapshot, Mouse.Button -> Snapshot
		with_mouse_button_down = |input, button| with_mouse_button_state(input, button, DeviceState.held)

		## Say that one mouse button went down this cycle. A button pressed this
		## cycle is also held.
		with_mouse_button_pressed : Snapshot, Mouse.Button -> Snapshot
		with_mouse_button_pressed = |input, button| with_mouse_button_state(input, button, U8.bitwise_or(DeviceState.held, DeviceState.pressed))

		## Say that one mouse button came up this cycle. A button released this
		## cycle is no longer held.
		with_mouse_button_released : Snapshot, Mouse.Button -> Snapshot
		with_mouse_button_released = |input, button| with_mouse_button_state(input, button, DeviceState.released)

		## Set the interval's UTF-8 text. As with the host, only the first
		## 32 Unicode scalars are kept. The event record is set independently.
		with_text_input : Snapshot, Str -> Snapshot
		with_text_input = |input, text| {
			kept = text_prefix(text.to_utf8(), 0, 0)
			if kept >= text.count_utf8_bytes() {
				Snapshot.{ ..snapshot_fields(input), text_input: text, text_input_status: Complete }
			} else {
				prefix = text.drop_last_bytes(text.count_utf8_bytes() - kept) ?? crash "Devices.with_text_input: invalid UTF-8 boundary"
				Snapshot.{ ..snapshot_fields(input), text_input: prefix, text_input_status: Overflowed }
			}
		}

		## State whether typed text reached the interval's capacity.
		with_text_input_status : Snapshot, Status -> Snapshot
		with_text_input_status = |input, status| Snapshot.{ ..snapshot_fields(input), text_input_status: status }

		## Set the interval's ordered events. The first 256 are retained;
		## the status indicates whether the tail exceeded that capacity.
		with_events : Snapshot, List(Event) -> Snapshot
		with_events = |input, events| Snapshot.{
			..snapshot_fields(input),
			events: List.take_first(events, event_capacity),
			events_status: if (List.len(events) > event_capacity) Overflowed else Complete,
		}

		## State whether the event log reached the interval's capacity.
		with_events_status : Snapshot, Status -> Snapshot
		with_events_status = |input, status| Snapshot.{ ..snapshot_fields(input), events_status: status }
	}

	## Whether the interval delivered every item in a bounded input channel.
	Status : [Complete, Overflowed]

	## One input event, as the window system delivered it.
	##
	## `KeyPressed` and `KeyReleased` are physical key edges; auto-repeat is
	## not an event. `ButtonPressed` and `ButtonReleased` include the pointer
	## position where the click happened, in the same logical coordinates as
	## `mouse.position()`. `Wheel` is one scroll event's offsets, which
	## `mouse.wheel_delta()` sums. `Text` is one typed codepoint, following the
	## active keyboard layout, which is why it is separate from the key edge
	## that produced it.
	Event : [
		KeyPressed(Keys.Key),
		KeyReleased(Keys.Key),
		ButtonPressed(Mouse.Button, { x : F32, y : F32 }),
		ButtonReleased(Mouse.Button, { x : F32, y : F32 }),
		Wheel({ x : F32, y : F32 }),
		Text(Str),
	]

	## The neutral snapshot, with the host's packed list lengths.
	none : Snapshot
	none = {
		keys: List.repeat(0, DeviceState.key_count),
		text_input: "",
		text_input_status: Complete,
		events: [],
		events_status: Complete,
		gamepads: {
			connected: List.repeat(0, DeviceState.gamepad_count),
			buttons: List.repeat(0, DeviceState.gamepad_count * DeviceState.gamepad_button_count),
			axes: List.repeat(0, DeviceState.gamepad_count * DeviceState.gamepad_axis_count),
		},
		mouse: {
			buttons: List.repeat(0, DeviceState.mouse_button_count),
			wheel_x: 0,
			wheel_y: 0,
			delta_x: 0,
			delta_y: 0,
			x: 0,
			y: 0,
		},
	}

}

## The native recorder keeps at most this many events each interval.
event_capacity : U64
event_capacity = 256

## Maximum Unicode scalars in the interval's coalesced UTF-8 text.
text_input_capacity : U64
text_input_capacity = 32

## Find the end of the prefix without splitting a UTF-8 sequence.
## In a Str, every byte whose high bits are not 10 starts a scalar.
text_prefix : List(U8), U64, U64 -> U64
text_prefix = |bytes, index, count|
	match List.get(bytes, index) {
		Err(_) => index
		Ok(byte) if U8.bitwise_and(byte, 0xc0) == 0x80 => text_prefix(bytes, index + 1, count)
		Ok(_) if count == text_input_capacity => index
		Ok(_) => text_prefix(bytes, index + 1, count + 1)
	}

## Copy a nominal snapshot's fields into a record for updates by the test
## builders.
snapshot_fields : Devices.Snapshot -> {
	keys : List(U8),
	text_input : Str,
	text_input_status : Devices.Status,
	events : List(Devices.Event),
	events_status : Devices.Status,
	gamepads : Gamepad.Snapshot,
	mouse : Mouse.Snapshot,
}
snapshot_fields = |input| { keys: input.keys, text_input: input.text_input, text_input_status: input.text_input_status, events: input.events, events_status: input.events_status, gamepads: input.gamepads, mouse: input.mouse }

## The same, for the sampled mouse state nested inside it.
mouse_fields : Mouse.Snapshot -> {
	buttons : List(U8),
	wheel_x : F32,
	wheel_y : F32,
	delta_x : F32,
	delta_y : F32,
	x : F32,
	y : F32,
}
mouse_fields = |mouse| { buttons: mouse.buttons, wheel_x: mouse.wheel_x, wheel_y: mouse.wheel_y, delta_x: mouse.delta_x, delta_y: mouse.delta_y, x: mouse.x, y: mouse.y }

## Set a byte in a snapshot whose packed layout matches the host.
set_byte : List(U8), U64, U8 -> List(U8)
set_byte = |bytes, index, value|
	match List.set(bytes, index, value) {
		Ok(updated) => updated
		Err(_) => crash "Devices snapshot is missing a packed state slot. Start from Devices.none."
	}

## Read one packed state bit for a key.
key_state : List(U8), Keys.Key, U8 -> Bool
key_state = |states, key, mask|
	match List.get(states, Keys.key_code(key)) {
		Ok(state) => U8.bitwise_and(state, mask) != 0
		Err(_) => False
	}

## Replace one key's packed state byte.
with_key_state : Devices.Snapshot, Keys.Key, U8 -> Devices.Snapshot
with_key_state = |input, key, state| Devices.Snapshot.{
	..snapshot_fields(input),
	keys: set_byte(input.keys, Keys.key_code(key), state),
}

## Replace one mouse button's packed state byte.
with_mouse_button_state : Devices.Snapshot, Mouse.Button, U8 -> Devices.Snapshot
with_mouse_button_state = |input, button, state| Devices.Snapshot.{
	..snapshot_fields(input),
	mouse: Mouse.Snapshot.{
		..mouse_fields(input.mouse),
		buttons: set_byte(input.mouse.buttons, DeviceState.mouse_button_code(button), state),
	},
}

## Every mouse button, so the round-trip expects cover the whole table.
every_mouse_button : List(Mouse.Button)
every_mouse_button = [Left, Right, Middle, Side, Extra, Forward, Back]

## `none` holds exactly what the host samples, so a `List.set` into it lands.
expect List.len(Devices.none.keys) == DeviceState.key_count

## The neutral mouse has one state byte per button.
expect List.len(Devices.none.mouse.buttons) == DeviceState.mouse_button_count

## The neutral snapshot samples one connection per gamepad.
expect List.len(Devices.none.gamepads.connected) == DeviceState.gamepad_count

## The neutral snapshot samples every button on every gamepad.
expect List.len(Devices.none.gamepads.buttons) == DeviceState.gamepad_count * DeviceState.gamepad_button_count

## The neutral snapshot samples every axis on every gamepad.
expect List.len(Devices.none.gamepads.axes) == DeviceState.gamepad_count * DeviceState.gamepad_axis_count

## The key list is exactly long enough for the highest raylib key code, which is
## what pins its length to the host's rather than to a number written twice.
expect Keys.key_code(KeyKbMenu) == DeviceState.key_count - 1

## No key is held in a neutral snapshot.
expect !(Devices.none.is_key_down(KeyW))

## A neutral key records no press.
expect !(Devices.none.is_key_pressed(KeyEscape))

## A neutral key records no release.
expect !(Devices.none.is_key_released(KeySpace))

## The first neutral gamepad slot is disconnected.
expect match Devices.none.gamepad(One) {
	Disconnected => True
	Connected(_) => False
}

## The last neutral gamepad slot is disconnected.
expect match Devices.none.gamepad(Four) {
	Disconnected => True
	Connected(_) => False
}

## The neutral left mouse button is up.
expect !(Devices.none.mouse.is_button_down(Left))

## The neutral pointer starts at the origin.
expect Devices.none.mouse.position() == { x: 0, y: 0 }

## The neutral pointer has no movement.
expect Devices.none.mouse.delta() == { x: 0, y: 0 }

## The neutral wheel has no movement.
expect Devices.none.mouse.wheel_delta() == { x: 0, y: 0 }

## The decoder reads all three packed state bits.
expect {
	sample : Devices.Snapshot
	sample = Devices.Snapshot.{ ..snapshot_fields(Devices.none), keys: [7] }
	key = Keys.from_code(0) ?? crash "expected an unnamed key"

	actual =
		\\held: ${Str.inspect(sample.is_key_down(key))}
		\\pressed: ${Str.inspect(sample.is_key_pressed(key))}
		\\released: ${Str.inspect(sample.is_key_released(key))}

	expected =
		\\held: True
		\\pressed: True
		\\released: True

	actual == expected
}

## The round trip: what `with_key_pressed` packs is what `is_key_pressed` decodes.
## A pressed key is held too, and it is not released.
expect Devices.none.with_key_pressed(KeySpace).is_key_pressed(KeySpace)

## A fixture with a press also sets the held bit.
expect Devices.none.with_key_pressed(KeySpace).is_key_down(KeySpace)

## A fixture with a press leaves the released bit clear.
expect !(Devices.none.with_key_pressed(KeySpace).is_key_released(KeySpace))

## A held key is down without being new this cycle.
expect Devices.none.with_key_down(KeyW).is_key_down(KeyW)

## A fixture with a held key leaves the pressed bit clear.
expect !(Devices.none.with_key_down(KeyW).is_key_pressed(KeyW))

## A released key is no longer down, which is how the host packs it.
expect Devices.none.with_key_released(KeySpace).is_key_released(KeySpace)

## A fixture with a release clears the held bit.
expect !(Devices.none.with_key_released(KeySpace).is_key_down(KeySpace))

## One key is never reported as another, at either end of the code range.
expect !(Devices.none.with_key_pressed(KeySpace).is_key_pressed(KeyEscape))

## The last named key can be marked pressed.
expect Devices.none.with_key_pressed(KeyKbMenu).is_key_pressed(KeyKbMenu)

## A raw key can be marked pressed.
expect {
	key = Keys.from_code(0) ?? crash "expected an unnamed key"
	Devices.none.with_key_pressed(key).is_key_pressed(key)
}

## Keys are independent bytes, so the methods compose.
expect {
	input = Devices.none.with_key_pressed(KeyEscape).with_key_down(KeyLeftShift).with_key_released(KeyW)

	actual =
		\\escape pressed: ${Str.inspect(input.is_key_pressed(KeyEscape))}
		\\shift held: ${Str.inspect(input.is_key_down(KeyLeftShift))}
		\\W released: ${Str.inspect(input.is_key_released(KeyW))}

	expected =
		\\escape pressed: True
		\\shift held: True
		\\W released: True

	actual == expected
}

## Stating one key twice keeps the last statement rather than merging them.
expect !(Devices.none.with_key_pressed(KeyW).with_key_down(KeyW).is_key_pressed(KeyW))

## The same round trip for every mouse button, which is what proves this
## module's code table agrees with the decoder's.
expect List.all(every_mouse_button, |button| Devices.none.with_mouse_button_pressed(button).mouse.is_button_pressed(button))

## Each mouse button can be held in a test snapshot.
expect List.all(every_mouse_button, |button| Devices.none.with_mouse_button_down(button).mouse.is_button_down(button))

## Each mouse button can be released in a test snapshot.
expect List.all(every_mouse_button, |button| Devices.none.with_mouse_button_released(button).mouse.is_button_released(button))

## A fixture with a release also clears the held bit for every button.
expect List.all(every_mouse_button, |button| !(Devices.none.with_mouse_button_released(button).mouse.is_button_down(button)))

## And no button is reported as a different one.
expect !(Devices.none.with_mouse_button_pressed(Left).mouse.is_button_pressed(Right))

## The back and forward buttons have distinct state.
expect !(Devices.none.with_mouse_button_pressed(Back).mouse.is_button_pressed(Forward))

## A neutral snapshot has no ordered events.
expect Devices.none.events == []

## The ordered list preserves the sequence of edges.
expect Devices.none.with_events([KeyPressed(KeySpace), KeyReleased(KeySpace)]).events == [KeyPressed(KeySpace), KeyReleased(KeySpace)]

## Setting packed key state works alongside recorded events.
expect Devices.none.with_events([KeyPressed(KeyR)]).with_key_pressed(KeyR).is_key_pressed(KeyR)

## A neutral snapshot reports both channels complete.
expect { events: Devices.none.events_status, text: Devices.none.text_input_status } == { events: Complete, text: Complete }

## Exactly 256 events fit without overflow.
expect Devices.none.with_events(List.repeat(Text("€"), 256)).events_status == Complete

## Events past the limit are discarded with an overflow marker.
expect {
	items = List.repeat(Text("€"), 255)
	sample = Devices.none.with_events(List.concat(items, [Text("🎮"), Text("past the limit")]))
	{ length: List.len(sample.events), last: List.last(sample.events), status: sample.events_status }
		== { length: 256, last: Ok(Text("🎮")), status: Overflowed }
}

## Text uses the same scalar cap regardless of UTF-8 byte length.
expect {
	text = "🎮".repeat(32)
	sample = Devices.none.with_text_input(text)
	{ text: sample.text_input, status: sample.text_input_status } == { text, status: Complete }
}

## The 33rd scalar is discarded without splitting the last four-byte scalar.
expect {
	text = "🎮".repeat(32)
	sample = Devices.none.with_text_input("${text}a")
	{ text: sample.text_input, status: sample.text_input_status } == { text, status: Overflowed }
}

## Coalesced text capacity is independent of the event record.
expect {
	sample = Devices.none.with_events([Text("€")]).with_text_input("🎮".repeat(33))
	{ events: sample.events, events_status: sample.events_status, text_status: sample.text_input_status }
		== { events: [Text("€")], events_status: Complete, text_status: Overflowed }
}

## Text overflow preserves packed key state.
expect Devices.none.with_text_input_status(Overflowed).with_key_pressed(KeyR).is_key_pressed(KeyR)

## Pointer, movement, and wheel are ordinary scalars on the sample.
expect Devices.none.with_mouse_position({ x: 40, y: 12 }).mouse.position() == { x: 40, y: 12 }

## The test snapshot can state cursor movement.
expect Devices.none.with_mouse_delta({ x: 3, y: -4 }).mouse.delta() == { x: 3, y: -4 }

## The test snapshot can state wheel movement.
expect Devices.none.with_mouse_wheel({ x: 0, y: 2 }).mouse.wheel_delta() == { x: 0, y: 2 }

## Mouse methods compose with each other and with the key ones.
expect {
	input =
		Devices.none
			.with_mouse_position({ x: 300, y: 500 })
			.with_mouse_button_down(Left)
			.with_key_pressed(KeyR)

	actual =
		\\position: ${Str.inspect(input.mouse.position())}
		\\left held: ${Str.inspect(input.mouse.is_button_down(Left))}
		\\R pressed: ${Str.inspect(input.is_key_pressed(KeyR))}

	expected =
		\\position: { x: 300, y: 500 }
		\\left held: True
		\\R pressed: True

	actual == expected
}

## Fixture status can be stated explicitly when only the retained events are known.
expect Devices.none.with_events_status(Overflowed).events_status == Overflowed

## Fixture text status can be reset for the next interval.
expect Devices.none.with_text_input_status(Overflowed).with_text_input_status(Complete).text_input_status == Complete

## An interval with no typed text has an empty string.
expect Devices.none.text_input == ""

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

		## Unicode codepoints typed since the previous input, in the order
		## typed. This is distinct from physical key state and respects the
		## active keyboard layout. At most 32 codepoints are delivered per
		## input; a longer burst has the rest discarded and `text_input_overflow`
		## set. Order relative to the key edges of the same interval is not
		## defined.
		text_input : List(U32),

		## Whether more than 32 codepoints were typed in this interval, so
		## `text_input` is the first 32 of them rather than all. Clear means
		## nothing was lost.
		text_input_overflow : Bool,

		## Every key edge, click, wheel notch and typed character since the
		## previous input, in the order the window system delivered them,
		## across all of those sources. This is the authoritative record the
		## packed bits and `text_input` summarize: where the bits coalesce two
		## taps into one, this holds both; where `text_input` is bounded at
		## 32, this holds text in order relative to the key edges around it;
		## a click includes the pointer position where it happened. At most 256
		## events per input; past that the rest are discarded and
		## `events_overflow` is set, while the bits, the wheel sum and
		## `text_input` keep recording regardless, so the coalesced view is
		## complete even when the list is not. Gamepad buttons are sampled and
		## never appear here.
		events : List(Event),

		## Whether more than 256 events arrived in this interval, so `events`
		## is the first 256 of them rather than all. Clear means the list is
		## the whole interval.
		events_overflow : Bool,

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
		is_key_down = |input, key| key_state(input.keys, key, held)

		## Whether a key was pressed at least once since the previous input. A
		## tap between cycles reports both a press and a release. The ordered
		## record of every press is in this snapshot's `events`.
		is_key_pressed : Snapshot, Keys.Key -> Bool
		is_key_pressed = |input, key| key_state(input.keys, key, pressed)

		## Whether a key was released at least once since the previous input.
		is_key_released : Snapshot, Keys.Key -> Bool
		is_key_released = |input, key| key_state(input.keys, key, released)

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
		## Start from `Devices.none`, not `Devices.empty`.
		with_key_down : Snapshot, Keys.Key -> Snapshot
		with_key_down = |input, key| with_key_state(input, key, held)

		## Say that one key went down this cycle, as
		## `Devices.none.with_key_pressed(KeySpace)`.
		##
		## A key pressed this cycle is also held, which is how the host packs it,
		## so this satisfies `is_key_down` as well as `is_key_pressed`.
		with_key_pressed : Snapshot, Keys.Key -> Snapshot
		with_key_pressed = |input, key| with_key_state(input, key, U8.bitwise_or(held, pressed))

		## Say that one key came up this cycle, as
		## `Devices.none.with_key_released(KeySpace)`.
		##
		## A key released this cycle is no longer held, which is how the host
		## packs it, so `is_key_released` is true and `is_key_down` is false.
		with_key_released : Snapshot, Keys.Key -> Snapshot
		with_key_released = |input, key| with_key_state(input, key, released)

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
			mouse: Mouse.Snapshot.{ ..mouse_fields(input.mouse), wheel: wheel.y, wheel_x: wheel.x, wheel_y: wheel.y },
		}

		## Say that one mouse button is held. The `with_mouse_button_*` family
		## states the complete state of the button it names, exactly as the
		## `with_key_*` family does.
		with_mouse_button_down : Snapshot, Mouse.Button -> Snapshot
		with_mouse_button_down = |input, button| with_mouse_button_state(input, button, held)

		## Say that one mouse button went down this cycle. A button pressed this
		## cycle is also held.
		with_mouse_button_pressed : Snapshot, Mouse.Button -> Snapshot
		with_mouse_button_pressed = |input, button| with_mouse_button_state(input, button, U8.bitwise_or(held, pressed))

		## Say that one mouse button came up this cycle. A button released this
		## cycle is no longer held.
		with_mouse_button_released : Snapshot, Mouse.Button -> Snapshot
		with_mouse_button_released = |input, button| with_mouse_button_state(input, button, released)

		## Say that these codepoints were typed this cycle, in order, as
		## `Devices.none.with_text_input([72, 105])` for typing "Hi".
		##
		## As the host does, at most 32 codepoints are kept; a longer burst keeps
		## the first 32 and sets `text_input_overflow`. The key bits and the
		## event record are not derived from it: a test that wants them to
		## agree states them too, as the host would have.
		with_text_input : Snapshot, List(U32) -> Snapshot
		with_text_input = |input, codepoints| Snapshot.{
			..snapshot_fields(input),
			text_input: List.take_first(codepoints, text_input_capacity),
			text_input_overflow: List.len(codepoints) > text_input_capacity,
		}

		## Say whether typed text was cut at the interval's capacity, which is
		## what `text_input_overflow` reports.
		with_text_input_overflow : Snapshot, Bool -> Snapshot
		with_text_input_overflow = |input, overflow| Snapshot.{
			..snapshot_fields(input),
			text_input_overflow: overflow,
		}

		## State the interval's event record, as
		## `Devices.none.with_events([KeyPressed(KeySpace), KeyReleased(KeySpace)])`.
		##
		## The bits are not derived from it: a test that wants both views to
		## agree states both, as the host would have. Unlike the `with_key_*`
		## methods this works on `Devices.empty` too, since a list has no
		## fixed length to fit.
		with_events : Snapshot, List(Event) -> Snapshot
		with_events = |input, events| Snapshot.{
			..snapshot_fields(input),
			events: events,
		}

		## Say whether the event record was cut at its capacity, which is what
		## `events_overflow` reports.
		with_events_overflow : Snapshot, Bool -> Snapshot
		with_events_overflow = |input, overflow| Snapshot.{
			..snapshot_fields(input),
			events_overflow: overflow,
		}
	}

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
		Text(U32),
	]

	## A neutral snapshot with the host's own packed list lengths, for tests.
	##
	## `empty` and `none` return the same result for every query -- nothing held,
	## nothing typed, pointer at the origin, no gamepad connected. They differ in
	## what they are made of. `empty`'s packed lists are empty, which is all a
	## model seed needs and costs nothing. `none`'s are the lengths the host
	## actually samples: 349 key bytes, 7 mouse-button bytes, 4 gamepad
	## availability bytes, 4 x 18 gamepad button bytes, and 4 x 6 axes. That is
	## what makes it writable, so the `with_key_*` and `with_mouse_*` methods
	## have somewhere to put a bit.
	##
	## ```roc
	## devices = Devices.none.with_key_pressed(KeyEscape)
	## ```
	##
	## Seed a model with `empty`; build a test's input from `none`.
	none : Snapshot
	none = {
		keys: List.repeat(0, key_state_len),
		text_input: [],
		text_input_overflow: Bool.False,
		events: [],
		events_overflow: Bool.False,
		gamepads: {
			connected: List.repeat(0, gamepad_count),
			buttons: List.repeat(0, gamepad_count * gamepad_button_count),
			axes: List.repeat(0, gamepad_count * gamepad_axis_count),
		},
		mouse: {
			buttons: List.repeat(0, mouse_button_state_len),
			left: Bool.False,
			middle: Bool.False,
			right: Bool.False,
			wheel: 0,
			wheel_x: 0,
			wheel_y: 0,
			delta_x: 0,
			delta_y: 0,
			x: 0,
			y: 0,
		},
	}

	## A snapshot in which nothing is pressed, nothing was typed, the pointer is
	## at the origin, and no gamepad is connected.
	##
	## Use this to initialize models before the first device snapshot is sampled.
	## `Devices.none` is the same observation with the host's packed list lengths,
	## which is what a test that wants to say "SPACE was pressed" needs.
	empty : Snapshot
	empty = {
		keys: [],
		text_input: [],
		text_input_overflow: Bool.False,
		events: [],
		events_overflow: Bool.False,
		gamepads: {
			connected: [],
			buttons: [],
			axes: [],
		},
		mouse: {
			buttons: [],
			left: Bool.False,
			middle: Bool.False,
			right: Bool.False,
			wheel: 0,
			wheel_x: 0,
			wheel_y: 0,
			delta_x: 0,
			delta_y: 0,
			x: 0,
			y: 0,
		},
	}

	## The empty snapshot has no held key.
	expect !(Devices.empty.is_key_down(KeyW))

	## The empty snapshot reports no key press.
	expect !(Devices.empty.is_key_pressed(KeyEscape))

	## The empty snapshot reports no key release.
	expect !(Devices.empty.is_key_released(KeySpace))

	## An empty snapshot has no connected gamepad.
	expect match Devices.empty.gamepad(One) {
		Disconnected => True
		Connected(_) => False
	}

	## The empty mouse has no held left button.
	expect !(Devices.empty.mouse.is_button_down(Left))

	## The empty mouse records no left press.
	expect !(Devices.empty.mouse.is_button_pressed(Left))

	## The empty mouse records no right release.
	expect !(Devices.empty.mouse.is_button_released(Right))

	## The empty pointer starts at the origin.
	expect Devices.empty.mouse.position() == { x: 0, y: 0 }

	## The empty pointer has no movement.
	expect Devices.empty.mouse.delta() == { x: 0, y: 0 }

	## The empty wheel has no movement.
	expect Devices.empty.mouse.wheel_delta() == { x: 0, y: 0 }

	## The empty snapshot has no text.
	expect List.len(Devices.empty.text_input) == 0

	## The empty snapshot reports no text overflow.
	expect !(Devices.empty.text_input_overflow)

	## The empty snapshot has no device events.
	expect Devices.empty.events == []

	## The empty snapshot reports no event overflow.
	expect !(Devices.empty.events_overflow)
}

## Held bit in a packed key or mouse-button state byte.
## Mirrors `INPUT_HELD` in `src/roc_ffi.zig`.
held : U8
held = 1

## Pressed-this-cycle bit. Mirrors `INPUT_PRESSED` in `src/roc_ffi.zig`.
pressed : U8
pressed = 2

## Released-this-cycle bit. Mirrors `INPUT_RELEASED` in `src/roc_ffi.zig`.
released : U8
released = 4

## Packed key-state bytes the host samples, one per raylib key code 0-348.
## Mirrors `KEY_COUNT` in `src/roc_ffi.zig` and `DevicesFromHost` in `main.roc`.
key_state_len : U64
key_state_len = 349

## Packed mouse-button bytes, one per raylib mouse button code 0-6.
## Mirrors `MOUSE_BUTTON_COUNT` in `src/roc_ffi.zig`.
mouse_button_state_len : U64
mouse_button_state_len = 7

## Gamepad slots sampled per cycle. Mirrors `GAMEPAD_COUNT`.
gamepad_count : U64
gamepad_count = 4

## Packed button bytes per gamepad. Mirrors `GAMEPAD_BUTTON_COUNT`.
gamepad_button_count : U64
gamepad_button_count = 18

## Sampled axes per gamepad. Mirrors `GAMEPAD_AXIS_COUNT`.
gamepad_axis_count : U64
gamepad_axis_count = 6

## Copy a nominal snapshot's fields into a record for updates by the test
## builders.
snapshot_fields : Devices.Snapshot -> {
	keys : List(U8),
	text_input : List(U32),
	text_input_overflow : Bool,
	events : List(Devices.Event),
	events_overflow : Bool,
	gamepads : Gamepad.Snapshot,
	mouse : Mouse.Snapshot,
}
snapshot_fields = |input| { keys: input.keys, text_input: input.text_input, text_input_overflow: input.text_input_overflow, events: input.events, events_overflow: input.events_overflow, gamepads: input.gamepads, mouse: input.mouse }

## The same, for the sampled mouse state nested inside it.
mouse_fields : Mouse.Snapshot -> {
	buttons : List(U8),
	left : Bool,
	middle : Bool,
	right : Bool,
	wheel : F32,
	wheel_x : F32,
	wheel_y : F32,
	delta_x : F32,
	delta_y : F32,
	x : F32,
	y : F32,
}
mouse_fields = |mouse| { buttons: mouse.buttons, left: mouse.left, middle: mouse.middle, right: mouse.right, wheel: mouse.wheel, wheel_x: mouse.wheel_x, wheel_y: mouse.wheel_y, delta_x: mouse.delta_x, delta_y: mouse.delta_y, x: mouse.x, y: mouse.y }

## Write one packed state byte, leaving a list that is too short alone.
##
## A snapshot whose lists are shorter than the host's -- `Devices.empty`, whose
## lists are empty -- has nowhere to put the byte, so it comes back unchanged.
## That is why the methods document starting from `Devices.none`, and why the
## expects below check a decode rather than only an encode.
set_byte : List(U8), U64, U8 -> List(U8)
set_byte = |bytes, index, value|
	match List.set(bytes, index, value) {
		Ok(updated) => updated
		Err(_) => bytes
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

## Replace one mouse button's packed state byte, keeping the three convenience
## held flags in the mouse snapshot in sync.
##
## The host derives `left`, `middle`, and `right` from the held bit of buttons
## 0, 2, and 1, so a snapshot that set only the packed byte would disagree with
## itself in a way no real sample ever does.
with_mouse_button_state : Devices.Snapshot, Mouse.Button, U8 -> Devices.Snapshot
with_mouse_button_state = |input, button, state| {
	buttons = set_byte(input.mouse.buttons, mouse_button_code(button), state)
	Devices.Snapshot.{
		..snapshot_fields(input),
		mouse: Mouse.Snapshot.{
			..mouse_fields(input.mouse),
			buttons: buttons,
			left: button_held(buttons, 0),
			middle: button_held(buttons, 2),
			right: button_held(buttons, 1),
		},
	}
}

button_held : List(U8), U64 -> Bool
button_held = |buttons, index|
	match List.get(buttons, index) {
		Ok(state) => U8.bitwise_and(state, held) != 0
		Err(_) => Bool.False
	}

## raylib's mouse button code, which is the index into the packed byte list.
##
## The private input adapter decodes these codes. Its round-trip tests check
## the decoder against this module's snapshot constructors for every button.
mouse_button_code : Mouse.Button -> U64
mouse_button_code = |button|
	match button {
		Left => 0
		Right => 1
		Middle => 2
		Side => 3
		Extra => 4
		Forward => 5
		Back => 6
	}

## Every mouse button, so the round-trip expects cover the whole table.
every_mouse_button : List(Mouse.Button)
every_mouse_button = [Left, Right, Middle, Side, Extra, Forward, Back]

## `none` holds exactly what the host samples, so a `List.set` into it lands.
expect List.len(Devices.none.keys) == key_state_len

## The neutral mouse has one state byte per button.
expect List.len(Devices.none.mouse.buttons) == mouse_button_state_len

## The neutral snapshot samples one connection per gamepad.
expect List.len(Devices.none.gamepads.connected) == gamepad_count

## The neutral snapshot samples every button on every gamepad.
expect List.len(Devices.none.gamepads.buttons) == gamepad_count * gamepad_button_count

## The neutral snapshot samples every axis on every gamepad.
expect List.len(Devices.none.gamepads.axes) == gamepad_count * gamepad_axis_count

## The key list is exactly long enough for the highest raylib key code, which is
## what pins its length to the host's rather than to a number written twice.
expect Keys.key_code(KeyKbMenu) == key_state_len - 1

## A neutral snapshot returns the same result for every query as `empty` does.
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
	sample = Devices.Snapshot.{ ..snapshot_fields(Devices.empty), keys: [7] }
	key = Raw(0)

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
expect Devices.none.with_key_pressed(Raw(0)).is_key_pressed(Raw(0))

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

## The three convenience booleans follow the packed bytes, because the host
## derives them from exactly those bits.
expect Devices.none.with_mouse_button_down(Left).mouse.left

## Holding the right button sets the right convenience field.
expect Devices.none.with_mouse_button_down(Right).mouse.right

## Holding the middle button sets the middle convenience field.
expect Devices.none.with_mouse_button_down(Middle).mouse.middle

## Holding the left button leaves the right field false.
expect !(Devices.none.with_mouse_button_down(Left).mouse.right)

## Releasing the left button clears the left convenience field.
expect !(Devices.none.with_mouse_button_released(Left).mouse.left)

## Holding the side button leaves the left field false.
expect !(Devices.none.with_mouse_button_down(Side).mouse.left)

## The event record is stated directly, on either kind of snapshot.
expect Devices.none.events == []

## The ordered list preserves the sequence of edges.
expect Devices.none.with_events([KeyPressed(KeySpace), KeyReleased(KeySpace)]).events == [KeyPressed(KeySpace), KeyReleased(KeySpace)]

## An empty snapshot can be given a text event.
expect Devices.empty.with_events([Text(97)]).events == [Text(97)]

## Event overflow can be stated separately from events.
expect Devices.none.with_events_overflow(Bool.True).events_overflow

## Setting events preserves the overflow flag.
expect !(Devices.none.with_events([Wheel({ x: 0, y: 1 })]).events_overflow)

## Setting packed key state works alongside recorded events.
expect Devices.none.with_events([KeyPressed(KeyR)]).with_key_pressed(KeyR).is_key_pressed(KeyR)

## Text overflow is an ordinary flag on the sample, clear until stated.
expect !(Devices.none.text_input_overflow)

## Text overflow can be set explicitly.
expect Devices.none.with_text_input_overflow(Bool.True).text_input_overflow

## Typed codepoints are preserved in order.
expect Devices.none.with_text_input([72, 105]).text_input == [72, 105]

## Typing within capacity leaves the overflow flag clear.
expect !(Devices.none.with_text_input([72, 105]).text_input_overflow)

## Text beyond capacity is truncated.
expect Devices.none.with_text_input(List.repeat(97, 40)).text_input == List.repeat(97, 32)

## Text beyond capacity sets the overflow flag.
expect Devices.none.with_text_input(List.repeat(97, 40)).text_input_overflow

## The text overflow flag can be cleared.
expect !(Devices.none.with_text_input_overflow(Bool.True).with_text_input_overflow(Bool.False).text_input_overflow)

## Text overflow preserves packed key state.
expect Devices.none.with_text_input_overflow(Bool.True).with_key_pressed(KeyR).is_key_pressed(KeyR)

## Pointer, movement, and wheel are ordinary scalars on the sample.
expect Devices.none.with_mouse_position({ x: 40, y: 12 }).mouse.position() == { x: 40, y: 12 }

## The test snapshot can state cursor movement.
expect Devices.none.with_mouse_delta({ x: 3, y: -4 }).mouse.delta() == { x: 3, y: -4 }

## The test snapshot can state wheel movement.
expect Devices.none.with_mouse_wheel({ x: 0, y: 2 }).mouse.wheel_delta() == { x: 0, y: 2 }

## The vertical scalar agrees with the wheel movement.
expect Devices.none.with_mouse_wheel({ x: 0, y: 2 }).mouse.wheel == 2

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

## The most codepoints the host delivers in one input. Mirrored in the host.
text_input_capacity = 32.U64

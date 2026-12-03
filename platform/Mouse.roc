## Mouse helpers for `input.devices.mouse`.
##
## Pass `input.devices.mouse` directly to these helpers; there is nothing to
## construct, and the methods read the same either way:
## `input.devices.mouse.position()`.
##
import Host

MouseSnapshot := {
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
}.{
	button_down : MouseSnapshot, Mouse.Button -> Bool
	button_down = |mouse, button| Mouse.button_down(mouse, button)

	## Whether a button is currently up.
	button_up : MouseSnapshot, Mouse.Button -> Bool
	button_up = |mouse, button| Mouse.button_up(mouse, button)

	## Whether a button was pressed at least once since the previous input.
	## A click that began and ended between two cycles still counts.
	button_pressed : MouseSnapshot, Mouse.Button -> Bool
	button_pressed = |mouse, button| Mouse.button_pressed(mouse, button)

	## Whether a button was released at least once since the previous input.
	button_released : MouseSnapshot, Mouse.Button -> Bool
	button_released = |mouse, button| Mouse.button_released(mouse, button)

	## Current cursor position in logical drawing coordinates.
	position : MouseSnapshot -> { x : F32, y : F32 }
	position = |mouse| Mouse.position(mouse)

	## Cursor movement since the previous input.
	delta : MouseSnapshot -> { x : F32, y : F32 }
	delta = |mouse| Mouse.delta(mouse)

	## Horizontal and vertical wheel movement since the previous input,
	## every notch in the interval summed.
	wheel_delta : MouseSnapshot -> { x : F32, y : F32 }
	wheel_delta = |mouse| Mouse.wheel_delta(mouse)
}

Mouse := [].{

	## Mouse input for one cycle. Position, movement and the held bits are
	## samples at the cycle boundary; the pressed and released bits and the
	## wheel are events recorded since the previous input.
	Snapshot : MouseSnapshot

	## Native operating-system cursor shapes.
	Cursor := [
		Default,
		Arrow,
		IBeam,
		Crosshair,
		PointingHand,
		ResizeEastWest,
		ResizeNorthSouth,
		ResizeNorthwestSoutheast,
		ResizeNortheastSouthwest,
		ResizeAll,
		NotAllowed,
	].{

		## Compare two of these values.
		is_eq : _
	}

	## Current cursor position in logical drawing coordinates.
	position : { x : F32, y : F32, ..state } -> { x : F32, y : F32 }
	position = |mouse| { x: mouse.x, y: mouse.y }

	## Cursor movement since the previous input, sampled once by the host.
	delta : { delta_x : F32, delta_y : F32, ..state } -> { x : F32, y : F32 }
	delta = |mouse| { x: mouse.delta_x, y: mouse.delta_y }

	## Horizontal and vertical wheel movement since the previous input, every
	## notch in the interval summed.
	wheel_delta : { wheel_x : F32, wheel_y : F32, ..state } -> { x : F32, y : F32 }
	wheel_delta = |mouse| { x: mouse.wheel_x, y: mouse.wheel_y }

	## Standard mouse buttons sampled by the platform.
	Button := [Left, Right, Middle, Side, Extra, Forward, Back].{

		## Compare two of these values, so a `Devices.Event` can be compared
		## and a click can be matched against a remembered button.
		is_eq : _
	}

	## Pointer input comes from `Hardware` or from a `Virtual` sample of
	## position, buttons, and wheel movement. `Mouse.set_source!` selects the
	## source the host samples for the next cycle.
	Source := [Hardware, Virtual({ x : F32, y : F32, left : Bool, middle : Bool, right : Bool, wheel : F32 })]

	## A virtual pointer at a position, with no button held.
	virtual_at : { x : F32, y : F32 } -> Source
	virtual_at = |pos| Virtual({ x: pos.x, y: pos.y, left: Bool.False, middle: Bool.False, right: Bool.False, wheel: 0 })

	## A virtual pointer at a position with the left button held, so the next
	## input reports a press there.
	virtual_click_at : { x : F32, y : F32 } -> Source
	virtual_click_at = |pos| Virtual({ x: pos.x, y: pos.y, left: Bool.True, middle: Bool.False, right: Bool.False, wheel: 0 })

	## Check if a mouse button is currently held down.
	button_down : { buttons : List(U8), ..state }, Button -> Bool
	button_down = |mouse, button| button_state(mouse.buttons, button, 1)

	## Check if a mouse button is currently up.
	button_up : { buttons : List(U8), ..state }, Button -> Bool
	button_up = |mouse, button| !(button_down(mouse, button))

	## Check if a mouse button was pressed at least once since the previous
	## input. A click that began and ended between two cycles still counts.
	## Coalesced per button; the ordered record with every click and its
	## position is `Devices.Snapshot.events`.
	button_pressed : { buttons : List(U8), ..state }, Button -> Bool
	button_pressed = |mouse, button| button_state(mouse.buttons, button, 2)

	## Check if a mouse button was released at least once since the previous
	## input.
	button_released : { buttons : List(U8), ..state }, Button -> Bool
	button_released = |mouse, button| button_state(mouse.buttons, button, 4)

	## The left button has the expected native code.
	expect button_code(Left) == 0

	## The back button has the expected native code.
	expect button_code(Back) == 6

	## The pointing hand has the expected native cursor code.
	expect cursor_code(PointingHand) == 4

	## The decoder reads all three packed button bits.
	expect {
		buttons = [7]

		actual =
			\\held: ${Str.inspect(button_state(buttons, Left, 1))}
			\\pressed: ${Str.inspect(button_state(buttons, Left, 2))}
			\\released: ${Str.inspect(button_state(buttons, Left, 4))}

		expected =
			\\held: True
			\\pressed: True
			\\released: True

		actual == expected
	}

	## Receiver methods report cursor, wheel, and button state.
	expect {
		mouse : Snapshot
		mouse = { buttons: [7], left: True, middle: False, right: False, wheel: -2, wheel_x: 1, wheel_y: -2, delta_x: 3, delta_y: 4, x: 10, y: 20 }

		actual =
			\\position: ${Str.inspect(mouse.position())}
			\\movement: ${Str.inspect(mouse.delta())}
			\\wheel: ${Str.inspect(mouse.wheel_delta())}
			\\pressed: ${Str.inspect(mouse.button_pressed(Left))}

		expected =
			\\position: { x: 10, y: 20 }
			\\movement: { x: 3, y: 4 }
			\\wheel: { x: 1, y: -2 }
			\\pressed: True

		actual == expected
	}

	## Hand pointer input to a scripted source, or back to the hardware mouse.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	set_source! : Source => {}
	set_source! = |source|
		match source {
			Hardware => Host.capture_set_virtual_mouse!({ active: Bool.False, x: 0, y: 0, left: Bool.False, middle: Bool.False, right: Bool.False, wheel: 0 })
			Virtual(state) => Host.capture_set_virtual_mouse!({ active: Bool.True, x: state.x, y: state.y, left: state.left, middle: state.middle, right: state.right, wheel: state.wheel })
		}

	## Cursor visibility and capture policy, applied atomically as one tagged
	## operation by `Mouse.set_cursor_mode!`. A `Locked` choice remains desired
	## across focus loss and is reasserted by the native host on focus regain.
	CursorMode : [Visible, Hidden, Locked]

	## Flatten a cursor shape to the raylib code the host passes to
	## `SetMouseCursor`, the way `Keys.exit_key_code` flattens an exit key.
	##
	## Apps do not need this: `Mouse.set_cursor!(shape)` takes the shape
	## itself. The platform uses it to flatten the shape for the host without
	## keeping a second copy of the numbering.
	cursor_code : Cursor -> U8
	cursor_code = |cursor|
		match cursor {
			Default => 0
			Arrow => 1
			IBeam => 2
			Crosshair => 3
			PointingHand => 4
			ResizeEastWest => 5
			ResizeNorthSouth => 6
			ResizeNorthwestSoutheast => 7
			ResizeNortheastSouthwest => 8
			ResizeAll => 9
			NotAllowed => 10
		}

	## The default cursor has native code zero.
	expect Mouse.cursor_code(Default) == 0

	## The pointing hand maps to its native cursor code.
	expect Mouse.cursor_code(PointingHand) == 4

	## The prohibited cursor maps to its native cursor code.
	expect Mouse.cursor_code(NotAllowed) == 10

	## Flatten a cursor mode to the code the host applies. Apps take the tag
	## itself; the platform uses this for `Mouse.set_cursor_mode!`.
	cursor_mode_code : CursorMode -> U8
	cursor_mode_code = |mode|
		match mode {
			Visible => 0
			Hidden => 1
			Locked => 2
		}

	## Visible maps to cursor mode zero.
	expect Mouse.cursor_mode_code(Visible) == 0

	## Locked maps to its native cursor mode.
	expect Mouse.cursor_mode_code(Locked) == 2

	## Set the native cursor shape. A host without a cursor reports `NotSupported`.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	set_cursor! : Cursor => Try({}, [NotSupported])
	set_cursor! = |cursor| match Host.mouse_set_cursor!(cursor_code(cursor)) {
		Ok({}) => Ok({})
		Err(NotSupported) => Err(NotSupported)
	}

	## Set cursor visibility and capture, applied atomically as one operation.
	## `Locked` is retained across focus loss; the native host reasserts it after
	## sampling the focus-regain cycle's legitimate mouse delta. A host
	## without a cursor reports `NotSupported`.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	set_cursor_mode! : CursorMode => Try({}, [NotSupported])
	set_cursor_mode! = |mode| match Host.mouse_set_cursor_mode!(cursor_mode_code(mode)) {
		Ok({}) => Ok({})
		Err(NotSupported) => Err(NotSupported)
	}
}

button_code : Mouse.Button -> U64
button_code = |button|
	match button {
		Left => 0
		Right => 1
		Middle => 2
		Side => 3
		Extra => 4
		Forward => 5
		Back => 6
	}

button_state : List(U8), Mouse.Button, U8 -> Bool
button_state = |states, button, mask|
	match List.get(states, button_code(button)) {
		Ok(state) => U8.bitwise_and(state, mask) != 0
		Err(_) => False
	}

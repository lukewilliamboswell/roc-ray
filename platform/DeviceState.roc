## Packed input masks and layout shared by device queries and test snapshots.
## The native counts and bits are defined in src/roc_ffi.zig.
DeviceState := [].{
	held : U8
	held = 1

	pressed : U8
	pressed = 2

	released : U8
	released = 4

	key_count : U64
	key_count = 349

	mouse_button_count : U64
	mouse_button_count = 7

	gamepad_count : U64
	gamepad_count = 4

	gamepad_button_count : U64
	gamepad_button_count = 18

	gamepad_axis_count : U64
	gamepad_axis_count = 6

	## Standard mouse button tags shared by the packed-state decoder and events.
	MouseButton := [Left, Right, Middle, Side, Extra, Forward, Back].{

		## Compare two mouse buttons.
		is_eq : _

		## Hash the mouse button for use in a set or as a dictionary key.
		to_hash : _
	}

	mouse_button_code : MouseButton -> U64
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
}

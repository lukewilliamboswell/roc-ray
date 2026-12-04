## Display live keyboard, mouse, gamepad, text, window, and capture input.
##
## The window lists its controls. Q quits, because this app shows Escape as an
## ordinary key instead of letting it close the window. This example shows how
## each `Input` gives `update!` the latest device state and the ordered record
## of what the devices did, and how `update!` can change the clipboard, cursor,
## and window or read a pixel from the previous drawing. Every cycle with
## events also prints them to the terminal, in the order they happened.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.Draw
import rr.Text
import rr.Color
import rr.Devices
import rr.Window
import rr.Keys
import rr.Mouse
import rr.App
import rr.Capture
import rr.Stdout

## State kept between updates: accumulated typed text, clipboard feedback, the
## latest device snapshot, and the last colour read beneath the pointer. The
## font is retained for drawing each new snapshot.
Model : {
	font : Text.Font,
	chips : ChipLabels,

	## Text typed since the last clear, and what the clipboard last did with it.
	typed : Str,
	clipboard_status : Feedback,

	## The cycle this view describes. An input inspector's whole job is to show
	## the snapshot, so here the snapshot genuinely is the model.
	##
	## `init!` cannot supply one: `App.Io` is authority, and nothing has
	## been sampled before the first cycle. `Devices.none` is that "nothing" as a
	## value -- every list empty, the pointer at the origin, and every method
	## answering `False` rather than crashing.
	devices : Devices.Snapshot,

	## The colour the eyedropper last found under the pointer.
	picked : Picked,

	## The most recent cycle's event record, described.
	events_line : Str,
}

ChipLabels : {
	w : Text.Prepared,
	a : Text.Prepared,
	s : Text.Prepared,
	d : Text.Prepared,
	up : Text.Prepared,
	left : Text.Prepared,
	down : Text.Prepared,
	right : Text.Prepared,
	one : Text.Prepared,
	shift : Text.Prepared,
	ctrl : Text.Prepared,
	escape : Text.Prepared,
	space : Text.Prepared,
	mouse_down : Text.Prepared,
	mouse_up : Text.Prepared,
}

## What one screen readback under the pointer came back with.
##
## `Unavailable` is the ordinary state on the first cycle: `update!` runs
## before the frame loop has presented anything for the host to snapshot.
Picked : Try(Color.Rgba, Capture.PixelReadError)

program = { init!, update!, render! }

## Nothing here waits, so there is no task to spawn and no message to fold in.
## A clipboard read is an ordinary call whose result is folded into the same
## cycle that asked for it.
Msg : []

Feedback : [
	Idle,
	Copied,
	Pasted,
	Cleared,
	ExitKeyArmed,
	MinimumSuggested,
	CopyRefused(Window.ClipboardWriteError),
	PasteRefused(Window.ClipboardReadError),
	ExitKeyRefused(U64),
	MinimumRefused([InvalidMinimumSize(Window.MinimumSize), NotSupported]),
]

TextFeedback : { typed : Str, clipboard_status : Feedback }

Shortcut : [Copy, Paste, Clear, ArmExitKey, SuggestMinimum, NoShortcut]

CursorRequest : [KeepCursorMode, ChangeCursorMode(Mouse.CursorMode)]

init! : App.Init(Model, [FontUnavailable, ResourceLimit])
init! = App.init(
	{
		title: "RocRay Input Inspector",
		size: { width: 820, height: 700 },
		resizing: Resizable,
		# Without this raylib closes the window on Escape, so the Esc indicator
		# below could never light up. Q exits instead.
		exit_key: NoExitKey,
		frame_pacing: Capped(120),
		permissions: [ClipboardRead, ClipboardWrite],
	},
	|_io| {
		font = Draw.read_builtin_font!()
		Ok({
			font,
			chips: {
				w: Text.Run.{ content: "W", font, size: 17 }.prepare!()?,
				a: Text.Run.{ content: "A", font, size: 17 }.prepare!()?,
				s: Text.Run.{ content: "S", font, size: 17 }.prepare!()?,
				d: Text.Run.{ content: "D", font, size: 17 }.prepare!()?,
				up: Text.Run.{ content: "^", font, size: 17 }.prepare!()?,
				left: Text.Run.{ content: "<", font, size: 17 }.prepare!()?,
				down: Text.Run.{ content: "v", font, size: 17 }.prepare!()?,
				right: Text.Run.{ content: ">", font, size: 17 }.prepare!()?,
				one: Text.Run.{ content: "1", font, size: 17 }.prepare!()?,
				shift: Text.Run.{ content: "Shift", font, size: 17 }.prepare!()?,
				ctrl: Text.Run.{ content: "Ctrl", font, size: 17 }.prepare!()?,
				escape: Text.Run.{ content: "Esc", font, size: 17 }.prepare!()?,
				space: Text.Run.{ content: "Space", font, size: 17 }.prepare!()?,
				mouse_down: Text.Run.{ content: "Mouse down", font, size: 17 }.prepare!()?,
				mouse_up: Text.Run.{ content: "Mouse up", font, size: 17 }.prepare!()?,
			},
			typed: "",
			clipboard_status: Idle,
			devices: Devices.none,
			picked: Err(Unavailable),
			events_line: "events: none yet",
		})
	},
)

title : Str
title = "Input Inspector"

cursor_help_visibility : Str
cursor_help_visibility = "Cursor: H hide, J show"

cursor_help_locking : Str
cursor_help_locking = "K lock, L unlock"

clipboard_help : Str
clipboard_help = "Type, then Ctrl+C copies and Ctrl+V pastes | Ctrl+X clears"

window_help : Str
window_help = "Ctrl+E re-arms Esc as the exit key | Ctrl+M sets a 640x480 minimum"

## Keep printable ASCII for the inspector's font.
ascii_typed : Str -> Str
ascii_typed = |text| {
	bytes = text.to_utf8().keep_if(|byte| byte >= 32 and byte < 127)
	Str.from_utf8(bytes) ?? crash "input_inspector.ascii_typed: expected printable ASCII"
}

## Every host effect this app uses is an ordinary call. Reading the clipboard
## answers immediately -- the windowing backend hands over a pointer on the
## window's own thread -- so its result feeds the frame that asked for it and
## nothing has to be carried across a cycle boundary.
update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64), OutputFailed(Stdout.WriteError)])
update! = |model, input, io| {
	devices = input.devices

	typed_this_frame = if has_control(devices) {
		""
	} else {
		ascii_typed(devices.text_input)
	}
	buffered = "${model.typed}${typed_this_frame}"
	clipboard = apply_shortcut!(io, { shortcut: shortcut_for(devices), state: { typed: buffered, clipboard_status: model.clipboard_status } })
	update_cursor!(devices)

	# The eyedropper. One point of the frame the player is looking at, read
	# here rather than in `render!`, where reading the pixels this frame has
	# not finished drawing would be both a stall and a lie. A point costs no
	# allocation, which a one-pixel region would not manage, and the pointer
	# outside the window is `RegionOutOfBounds` rather than a nearby colour.
	pointer = devices.mouse.position()
	picked = Capture.read_pixel!(Screen, { x: F32.to_i32_wrap(pointer.x), y: F32.to_i32_wrap(pointer.y) })

	# The record, as opposed to the bits the chips show: every edge, click,
	# notch and character in the order it happened. A cycle with nothing in
	# it keeps the previous line on screen and prints nothing.
	events_line =
		if devices.events.is_empty() {
			model.events_line
		} else {
			line = describe_events(devices.events, devices.events_status)
			io.stdout().line!(line) ? OutputFailed
			line
		}

	if devices.is_key_pressed(KeyQ) {
		Err(Exit(0))
	} else {
		Ok({ font: model.font, chips: model.chips, typed: clipboard.typed, clipboard_status: clipboard.clipboard_status, devices: devices, picked: picked, events_line: events_line })
	}
}

has_control : Devices.Snapshot -> Bool
has_control = |devices| devices.is_key_down(KeyLeftControl) or devices.is_key_down(KeyRightControl)

## When several shortcuts arrive together, the clipboard keys take priority.
shortcut_for : Devices.Snapshot -> Shortcut
shortcut_for = |devices| {
	if !has_control(devices) {
		return NoShortcut
	}
	if devices.is_key_pressed(KeyC) {
		Copy
	} else if devices.is_key_pressed(KeyV) {
		Paste
	} else if devices.is_key_pressed(KeyX) {
		Clear
	} else if devices.is_key_pressed(KeyE) {
		ArmExitKey
	} else if devices.is_key_pressed(KeyM) {
		SuggestMinimum
	} else {
		NoShortcut
	}
}

## V alone remains ordinary text input.
expect shortcut_for(Devices.none.with_key_pressed(KeyV)) == NoShortcut

## Ctrl+V requests the current contents of the clipboard.
expect shortcut_for(Devices.none.with_key_down(KeyLeftControl).with_key_pressed(KeyV)) == Paste

## When copy and paste are pressed together, copy wins.
expect shortcut_for(Devices.none.with_key_down(KeyRightControl).with_key_pressed(KeyC).with_key_pressed(KeyV)) == Copy

apply_shortcut! : App.Io, { shortcut : Shortcut, state : TextFeedback } => TextFeedback
apply_shortcut! = |io, { shortcut, state }|
	match shortcut {
		Copy =>
			match io.clipboard().set_text!(state.typed) {
				Ok({}) => { ..state, clipboard_status: Copied }
				Err(error) => { ..state, clipboard_status: CopyRefused(error) }
			}
		Paste => apply_paste(state.typed, io.clipboard().read_text!())
		Clear => { typed: "", clipboard_status: Cleared }
		ArmExitKey =>
			match Keys.set_exit_key!(ExitKey(KeyEscape)) {
				Ok({}) => { ..state, clipboard_status: ExitKeyArmed }
				Err(InvalidExitKey(code)) => { ..state, clipboard_status: ExitKeyRefused(code) }
			}
		SuggestMinimum =>
			match Window.suggest_min_size!(minimum_size) {
				Ok({}) => { ..state, clipboard_status: MinimumSuggested }
				Err(error) => { ..state, clipboard_status: MinimumRefused(error) }
			}
		NoShortcut => state
	}

minimum_width : I32
minimum_width = 640

minimum_height : I32
minimum_height = 480

minimum_size : Window.MinimumSize
minimum_size = { width: AtLeast(minimum_width), height: AtLeast(minimum_height) }

cursor_for : Devices.Snapshot -> CursorRequest
cursor_for = |devices|
	if devices.is_key_pressed(KeyL) {
		ChangeCursorMode(Visible)
	} else if devices.is_key_pressed(KeyK) {
		ChangeCursorMode(Locked)
	} else if devices.is_key_pressed(KeyJ) {
		ChangeCursorMode(Visible)
	} else if devices.is_key_pressed(KeyH) {
		ChangeCursorMode(Hidden)
	} else {
		KeepCursorMode
	}

## Unlock wins if both lock keys are pressed.
expect cursor_for(Devices.none.with_key_pressed(KeyK).with_key_pressed(KeyL)) == ChangeCursorMode(Visible)

## No cursor key leaves the current mode alone.
expect cursor_for(Devices.none) == KeepCursorMode

## A headless run inspects the same input even without a native cursor.
update_cursor! : Devices.Snapshot => {}
update_cursor! = |devices| {
	match cursor_for(devices) {
		KeepCursorMode => {}
		ChangeCursorMode(mode) =>
			match Mouse.set_cursor_mode!(mode) {
				Ok({}) | Err(NotSupported) => {}
			}
	}
	match Mouse.set_cursor!(
		if devices.mouse.is_button_down(Left) {
			Crosshair
		} else {
			Arrow
		},
	) {
		Ok({}) | Err(NotSupported) => {}
	}
}

## One event as a short label, by code rather than name so the line stays
## one token per event: `KeyPressed(65)`, `ButtonReleased(Left at 12,34)`.
event_label : Devices.Event -> Str
event_label = |event|
	match event {
		KeyPressed(key) => "KeyPressed(${U64.to_str(Keys.key_code(key))})"
		KeyReleased(key) => "KeyReleased(${U64.to_str(Keys.key_code(key))})"
		ButtonPressed(button, at) => "ButtonPressed(${button_label(button)} at ${F32.to_str(at.x)},${F32.to_str(at.y)})"
		ButtonReleased(button, at) => "ButtonReleased(${button_label(button)} at ${F32.to_str(at.x)},${F32.to_str(at.y)})"
		Wheel(delta) => "Wheel(${F32.to_str(delta.x)},${F32.to_str(delta.y)})"
		Text(text) => "Text(${Str.inspect(text)})"
	}

button_label : Mouse.Button -> Str
button_label = |button|
	match button {
		Left => "Left"
		Right => "Right"
		Middle => "Middle"
		Side => "Side"
		Extra => "Extra"
		Forward => "Forward"
		Back => "Back"
	}

## The whole record on one line, in delivery order, with the overflow flag.
describe_events : List(Devices.Event), Devices.Status -> Str
describe_events = |events, status| {
	labels = Str.join_with(List.map(events, event_label), " ")
	if (status == Overflowed) "events: ${labels} (overflowed)" else "events: ${labels}"
}

## A key press records the platform key code.
expect event_label(KeyPressed(KeyA)) == "KeyPressed(65)"

## A mouse release includes its button and position.
expect event_label(ButtonReleased(Left, { x: 12, y: 34 })) == "ButtonReleased(Left at 12,34)"

## A wheel event shows both axes.
expect event_label(Wheel({ x: 0, y: 1 })) == "Wheel(0,1)"

## A text event displays the quoted text.
expect event_label(Text("h")) == "Text(\"h\")"

## The event line preserves arrival order.
expect describe_events([KeyPressed(KeyA), KeyReleased(KeyA), Text("h")], Complete) == "events: KeyPressed(65) KeyReleased(65) Text(\"h\")"

## An overflowed event list gets a suffix.
expect describe_events([Text("h")], Overflowed) == "events: Text(\"h\") (overflowed)"

## Say what the eyedropper found, or why it found nothing.
##
## Pure, so every branch is checkable without a window -- which matters here
## because most of them only ever appear on a machine that has one.
eyedropper_label : Picked -> Str
eyedropper_label = |picked|
	match picked {
		Ok(color) => "Under the pointer: rgba(${U8.to_str(color.r)}, ${U8.to_str(color.g)}, ${U8.to_str(color.b)}, ${U8.to_str(color.a)})"
		# The pointer is outside the window, which is an ordinary thing for it
		# to be while a button is held.
		Err(RegionOutOfBounds) => "Under the pointer: off screen"
		# Nothing has been presented yet, or this run has no framebuffer at all.
		Err(Unavailable) => "Under the pointer: no frame to read yet"
		Err(BudgetExceeded) => "Under the pointer: source exceeds the readback budget"
		Err(Busy) => "Under the pointer: host busy, try again"
		Err(TargetUnavailable) => "Under the pointer: no source"
		Err(ReadbackFailed) => "Under the pointer: readback failed"
	}

## A sampled pixel shows all four color components.
expect eyedropper_label(Ok(Color.rgba(1, 2, 3, 255))) == "Under the pointer: rgba(1, 2, 3, 255)"

## Invalid screen coordinates produce an off-screen label.
expect eyedropper_label(Err(RegionOutOfBounds)) == "Under the pointer: off screen"

## Before presentation the eyedropper reports the missing framebuffer.
expect eyedropper_label(Err(Unavailable)) == "Under the pointer: no frame to read yet"

## The swatch colour to draw for one reading. A failed read shows the same
## unlit fill every other inactive indicator here uses.
eyedropper_swatch : Picked -> Color.Rgba
eyedropper_swatch = |picked|
	match picked {
		Ok(color) => color
		Err(_) => theme.idle
	}

## A sampled color fills the swatch.
expect eyedropper_swatch(Ok(Color.rgba(9, 9, 9, 255))) == Color.rgba(9, 9, 9, 255)

## Busy readback uses the idle swatch.
expect eyedropper_swatch(Err(Busy)) == theme.idle

## Fold one clipboard read's outcome into the text field.
##
## A paste appends the text and retains the typed rejection when it fails.
apply_paste : Str, Try(Str, Window.ClipboardReadError) -> TextFeedback
apply_paste = |typed, result|
	match result {
		Ok(text) => { typed: "${typed}${text}", clipboard_status: Pasted }
		Err(error) => { typed, clipboard_status: PasteRefused(error) }
	}

describe_feedback : Feedback -> Str
describe_feedback = |status|
	match status {
		Idle => "clipboard idle"
		Copied => "copied to clipboard"
		Pasted => "pasted from clipboard"
		Cleared => "cleared"
		ExitKeyArmed => "Esc now exits again"
		MinimumSuggested => "window minimum suggested as ${minimum_width.to_str()}x${minimum_height.to_str()}"
		CopyRefused(PermissionDenied) | PasteRefused(PermissionDenied) => "clipboard access was not granted"
		CopyRefused(TooLarge) => "text is too large for the clipboard"
		CopyRefused(Unavailable) => "clipboard write is unavailable"
		PasteRefused(Unavailable) => "clipboard has no text"
		PasteRefused(TooLarge) => "clipboard holds too much text to paste"
		PasteRefused(Busy) => "host was busy -- press Ctrl+V again"
		ExitKeyRefused(code) => "exit key ${code.to_str()} is invalid"
		MinimumRefused(InvalidMinimumSize(_)) => "window minimum is invalid"
		MinimumRefused(NotSupported) => "window minimum is unavailable"
	}

## Repeated pastes append the text in order.
expect apply_paste(apply_paste("", Ok("first")).typed, Ok(" second")) == { typed: "first second", clipboard_status: Pasted }

## An empty or non-text clipboard keeps the current buffer.
expect apply_paste("kept", Err(Unavailable)) == { typed: "kept", clipboard_status: PasteRefused(Unavailable) }

## Clipboard size refusal is distinct from no usable clipboard content.
expect describe_feedback(PasteRefused(TooLarge)) == "clipboard holds too much text to paste"

## The shared surface palette. Every panel, label and indicator in the
## inspector reads from this one record, so the whole window keeps one theme.
theme : { bg : Color.Rgba, panel : Color.Rgba, edge : Color.Rgba, ink : Color.Rgba, muted : Color.Rgba, idle : Color.Rgba, idle_ink : Color.Rgba, active : Color.Rgba, active_ink : Color.Rgba }
theme = {
	bg: Color.from_hex_rgb(0x0e1420),
	panel: Color.from_hex_rgb(0x161f31),
	edge: Color.from_hex_rgb(0x25314b),
	ink: Color.from_hex_rgb(0xe6ecf5),
	muted: Color.from_hex_rgb(0x8fa0bd),
	idle: Color.from_hex_rgb(0x1e2942),
	idle_ink: Color.from_hex_rgb(0x7183a3),
	active: Color.from_hex_rgb(0x3ddc97),
	active_ink: Color.from_hex_rgb(0x08131f),
}

## A titled surface for one group of indicators.
panel! : Draw.Frame, Text.Font, { x : F32, y : F32, width : F32, height : F32, label : Str } => {}
panel! = |frame, font, cfg| {
	frame.rounded_rectangle!({ x: cfg.x, y: cfg.y, width: cfg.width, height: cfg.height, radius: 12, segments: 8, style: Draw.filled_and_outlined({ fill: theme.panel, outline: theme.edge, thickness: 1 }) })
	frame.text!({ position: { x: cfg.x + 18, y: cfg.y + 12 }, text: cfg.label, size: 14, spacing: Draw.default_spacing, color: theme.muted, font: Loaded(font) })
}

## One indicator chip, lit while the snapshot says its input is active.
chip! : Draw.Frame, Text.Prepared, { x : F32, y : F32, width : F32, on : Bool } => {}
chip! = |frame, label, cfg| {
	fill = if (cfg.on) theme.active else theme.idle
	edge = if (cfg.on) theme.active else theme.edge
	ink = if (cfg.on) theme.active_ink else theme.idle_ink
	frame.rounded_rectangle!({ x: cfg.x, y: cfg.y, width: cfg.width, height: 30, radius: 8, segments: 6, style: Draw.filled_and_outlined({ fill: fill, outline: edge, thickness: 1 }) })
	label.draw!(frame, { position: { x: cfg.x + cfg.width / 2, y: cfg.y + 15 }, color: ink, align: { vertical: Middle, horizontal: Center } })
}

## A small square light next to a label, for the signals that are on or off
## rather than named keys.
light! : Draw.Frame, Text.Font, { x : F32, y : F32, label : Str, on : Bool } => {}
light! = |frame, font, cfg| {
	frame.text!({ position: { x: cfg.x, y: cfg.y + 3 }, text: cfg.label, size: 16, spacing: Draw.default_spacing, color: theme.muted, font: Loaded(font) })
	fill = if (cfg.on) theme.active else theme.idle
	frame.rounded_rectangle!({ x: cfg.x + 130, y: cfg.y, width: 22, height: 22, radius: 6, segments: 6, style: Draw.filled_and_outlined({ fill: fill, outline: if (cfg.on) theme.active else theme.edge, thickness: 1 }) })
}

## A line of body text inside a panel.
line! : Draw.Frame, Text.Font, { x : F32, y : F32, text : Str, color : Color.Rgba } => {}
line! = |frame, font, cfg|
	frame.text!({ position: { x: cfg.x, y: cfg.y }, text: cfg.text, size: 16, spacing: Draw.default_spacing, color: cfg.color, font: Loaded(font) })

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	devices = model.devices
	font = model.font
	chips = model.chips

	w_down = devices.is_key_down(KeyW)
	a_down = devices.is_key_down(KeyA)
	s_down = devices.is_key_down(KeyS)
	d_down = devices.is_key_down(KeyD)
	up_down = devices.is_key_down(KeyUp)
	left_down = devices.is_key_down(KeyLeft)
	down_down = devices.is_key_down(KeyDown)
	right_down = devices.is_key_down(KeyRight)
	one_down = devices.is_key_down(Key1)
	shift_down = devices.is_key_down(KeyLeftShift) or devices.is_key_down(KeyRightShift)
	ctrl_down = devices.is_key_down(KeyLeftControl) or devices.is_key_down(KeyRightControl)
	escape_pressed = devices.is_key_pressed(KeyEscape)
	space_released = devices.is_key_released(KeySpace)
	mouse_left_pressed = devices.mouse.is_button_pressed(Left)
	mouse_left_released = devices.mouse.is_button_released(Left)
	mouse_position = devices.mouse.position()
	mouse_delta = devices.mouse.delta()
	wheel_delta = devices.mouse.wheel_delta()
	gamepad_input = match devices.gamepad(One) {
		Connected(pad) => { connected: Bool.True, left_stick: pad.left_stick(), action_pressed: pad.is_button_pressed(FaceDown) }
		Disconnected => { connected: Bool.False, left_stick: { x: 0, y: 0 }, action_pressed: Bool.False }
	}
	gamepad_connected = gamepad_input.connected
	left_stick = gamepad_input.left_stick
	gamepad_action_pressed = gamepad_input.action_pressed
	text_entered = !devices.text_input.is_empty()
	mouse_moved = mouse_delta.x != 0 or mouse_delta.y != 0
	wheel_moved = wheel_delta.x != 0 or wheel_delta.y != 0
	stick_moved = F32.abs(left_stick.x) > 0.1 or F32.abs(left_stick.y) > 0.1

	frame.clear!(theme.bg)
	frame.text!({ position: { x: 30, y: 26 }, text: title, size: 26, spacing: Draw.default_spacing, color: theme.ink, font: Loaded(font) })
	frame.text!({ position: { x: 30, y: 58 }, text: "Every field of one Devices.Snapshot, live; the bits as chips, the event record as a line", size: 15, spacing: Draw.default_spacing, color: theme.muted, font: Loaded(font) })

	panel!(frame, font, { x: 20, y: 84, width: 780, height: 258, label: "KEYS AND BUTTONS" })
	chip!(frame, chips.w, { x: 70, y: 126, width: 30, on: w_down })
	chip!(frame, chips.a, { x: 30, y: 161, width: 30, on: a_down })
	chip!(frame, chips.s, { x: 70, y: 161, width: 30, on: s_down })
	chip!(frame, chips.d, { x: 110, y: 161, width: 30, on: d_down })
	chip!(frame, chips.up, { x: 250, y: 126, width: 30, on: up_down })
	chip!(frame, chips.left, { x: 210, y: 161, width: 30, on: left_down })
	chip!(frame, chips.down, { x: 250, y: 161, width: 30, on: down_down })
	chip!(frame, chips.right, { x: 290, y: 161, width: 30, on: right_down })
	chip!(frame, chips.one, { x: 30, y: 246, width: 50, on: one_down })
	chip!(frame, chips.shift, { x: 90, y: 246, width: 80, on: shift_down })
	chip!(frame, chips.ctrl, { x: 180, y: 246, width: 70, on: ctrl_down })
	chip!(frame, chips.escape, { x: 260, y: 246, width: 80, on: escape_pressed })
	chip!(frame, chips.space, { x: 350, y: 246, width: 90, on: space_released })
	chip!(frame, chips.mouse_down, { x: 30, y: 296, width: 130, on: mouse_left_pressed })
	chip!(frame, chips.mouse_up, { x: 170, y: 296, width: 110, on: mouse_left_released })

	panel!(frame, font, { x: 20, y: 356, width: 780, height: 108, label: "SIGNALS" })
	light!(frame, font, { x: 30, y: 388, label: "Typed Unicode", on: text_entered })
	light!(frame, font, { x: 220, y: 388, label: "Mouse delta", on: mouse_moved })
	light!(frame, font, { x: 410, y: 388, label: "Wheel x/y", on: wheel_moved })
	light!(frame, font, { x: 30, y: 424, label: "Gamepad 1", on: gamepad_connected })
	light!(frame, font, { x: 220, y: 424, label: "Left stick", on: stick_moved })
	light!(frame, font, { x: 410, y: 424, label: "Face down", on: gamepad_action_pressed })
	line!(frame, font, { x: 600, y: 391, text: "Mouse ${F32.to_str(mouse_position.x)}, ${F32.to_str(mouse_position.y)}", color: theme.muted })
	frame.text!({ position: { x: 30, y: 446 }, text: model.events_line, size: 13, spacing: Draw.default_spacing, color: theme.ink, font: Loaded(font) })

	panel!(frame, font, { x: 20, y: 478, width: 780, height: 184, label: "HOST EFFECTS" })
	line!(frame, font, { x: 30, y: 510, text: cursor_help_visibility, color: theme.muted })
	line!(frame, font, { x: 250, y: 510, text: cursor_help_locking, color: theme.muted })
	line!(frame, font, { x: 30, y: 536, text: clipboard_help, color: theme.muted })
	line!(frame, font, { x: 30, y: 560, text: window_help, color: theme.muted })
	line!(frame, font, { x: 30, y: 586, text: "Buffer: ${model.typed}", color: theme.ink })
	line!(frame, font, { x: 30, y: 610, text: describe_feedback(model.clipboard_status), color: theme.muted })
	frame.rounded_rectangle!({ x: 30, y: 632, width: 22, height: 22, radius: 6, segments: 6, style: Draw.filled_and_outlined({ fill: eyedropper_swatch(model.picked), outline: theme.edge, thickness: 1 }) })
	line!(frame, font, { x: 62, y: 634, text: eyedropper_label(model.picked), color: theme.muted })

	frame.text!({ position: { x: 30, y: 676 }, text: "Q exits  |  Esc is a normal key  |  hold left mouse for a crosshair", size: 14, spacing: Draw.default_spacing, color: Color.from_hex_rgb(0x5c6b87), font: Loaded(font) })
	Ok({})
}

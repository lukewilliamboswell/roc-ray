## Camera World: a movable camera over a larger 2D world with a fixed
## on-screen HUD.
## Move with WASD or the arrow keys, zoom with the mouse wheel, rotate with
## Q/E, reset with R, and quit with Escape. This example demonstrates camera
## drawing and converting positions between world and screen coordinates.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Camera
import rr.Color
import rr.Draw
import rr.Devices
import rr.Math
import rr.Text

## The Model is the app state kept between updates: the player's world
## position, camera settings, latest pointer position, and prepared HUD text.
## Coordinate conversions are calculated while drawing, so they always use
## the camera being drawn with.
Model : {
	player : Math.Vec2,
	zoom : F32,
	rotation : F32,
	mouse : Math.Vec2,
	hud : { title : Text.Prepared, subtitle : Text.Prepared, help : Text.Prepared },
}

program = { init!, update!, render! }

screen_w = 800.F32

screen_h = 600.F32

world_left = -800.F32

world_right = 1600.F32

world_top = -600.F32

world_bottom = 1200.F32

init! : App.Init(Model, [FontUnavailable, ResourceLimit])
init! = App.init(
	{ title: "RocRay Camera World", frame_pacing: Capped(120) },
	|_io| {
		font = Draw.read_builtin_font!()
		Ok({
			player: { x: 400, y: 300 },
			zoom: 1,
			rotation: 0,
			mouse: { x: 0, y: 0 },
			hud: {
				title: Text.Run.{ content: "Camera world", font, size: 24 }.prepare!()?,
				subtitle: Text.Run.{ content: "world-space draw + screen-space HUD", font, size: 18 }.prepare!()?,
				help: Text.Run.{ content: "WASD move, wheel zoom, Q/E rotate, R reset, ESC quit", font, size: 14 }.prepare!()?,
			},
		})
	},
)

axis : Bool, Bool -> F32
axis = |negative, positive| if (negative) -1 else if (positive) 1 else 0

## Moves the player from the current keyboard state and elapsed time. Passing
## only these values keeps the movement rules easy to test separately.
move_player : Math.Vec2, Devices.Snapshot, F32 -> Math.Vec2
move_player = |player, devices, dt| {
	left = devices.is_key_down(KeyLeft) or devices.is_key_down(KeyA)
	right = devices.is_key_down(KeyRight) or devices.is_key_down(KeyD)
	up = devices.is_key_down(KeyUp) or devices.is_key_down(KeyW)
	down = devices.is_key_down(KeyDown) or devices.is_key_down(KeyS)

	speed = 360
	{
		x: Math.clamp(player.x + axis(left, right) * speed * dt, { min: world_left + 40, max: world_right - 40 }),
		y: Math.clamp(player.y + axis(up, down) * speed * dt, { min: world_top + 40, max: world_bottom - 40 }),
	}
}

Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	devices = input.devices
	# Seconds since the previous cycle, clamped so a stall (dragging the
	# window, a breakpoint) cannot throw the player across the world.
	dt = Math.clamp(input.time.elapsed_seconds, { min: 0, max: 0.25 })

	player = move_player(model.player, devices, dt)
	zoom = Math.clamp(model.zoom + devices.mouse.wheel_delta().y * 0.1, { min: 0.5, max: 2.5 })
	rotation_dir = axis(devices.is_key_down(KeyQ), devices.is_key_down(KeyE))
	rotation = if (devices.is_key_pressed(KeyR)) 0 else model.rotation + rotation_dir * 90 * dt

	Ok({ ..model, player, zoom, rotation, mouse: Math.Vec2.{ x: devices.mouse.x, y: devices.mouse.y } })
}

## Builds the camera and coordinate conversions from the latest Model. This
## avoids storing calculated values that could become inconsistent.
render! : Model, Draw.Frame => Try({}, [Exit(I64), NonFiniteCamera, ScopeLimit, ZeroZoom])
render! = |model, frame| {
	following = Camera.follow(model.player, { screen: { x: screen_w, y: screen_h }, zoom: model.zoom })?
	camera = following.with_rotation(model.rotation)?
	mouse_world = camera.screen_to_world(model.mouse)
	mouse_screen = camera.world_to_screen(mouse_world)
	view = camera_world_bounds(camera)

	frame.rectangle_gradient_v!({ x: 0, y: 0, width: screen_w, height: screen_h, color_top: Color.from_hex_rgb(0x101a24), color_bottom: Color.from_hex_rgb(0x060a0f) })
	frame.with_camera!(
		camera,
		|world_frame| {
			draw_world!(world_frame, model.player, mouse_world, view)
			Ok({})
		},
	)?
	# Drawn outside the camera scope: `world_to_screen` is what puts a
	# screen-space mark back on top of a world-space point.
	frame.circle!({ center: mouse_screen, radius: 7, style: Draw.outlined(Color.from_hex_rgb(0xffd166), 2) })
	frame.line!({ start: { x: mouse_screen.x - 14, y: mouse_screen.y }, end: { x: mouse_screen.x + 14, y: mouse_screen.y }, stroke: Draw.stroke(Color.with_alpha(Color.from_hex_rgb(0xffd166), 140), 1) })
	frame.line!({ start: { x: mouse_screen.x, y: mouse_screen.y - 14 }, end: { x: mouse_screen.x, y: mouse_screen.y + 14 }, stroke: Draw.stroke(Color.with_alpha(Color.from_hex_rgb(0xffd166), 140), 1) })
	draw_hud!(frame, model, mouse_world)

	Ok({})
}

camera_world_bounds : Camera.Camera2D -> Math.Rect
camera_world_bounds = |camera| {
	top_left = camera.screen_to_world({ x: 0, y: 0 })
	top_right = camera.screen_to_world({ x: screen_w, y: 0 })
	bottom_left = camera.screen_to_world({ x: 0, y: screen_h })
	bottom_right = camera.screen_to_world({ x: screen_w, y: screen_h })
	left = F32.min(F32.min(top_left.x, top_right.x), F32.min(bottom_left.x, bottom_right.x))
	right = F32.max(F32.max(top_left.x, top_right.x), F32.max(bottom_left.x, bottom_right.x))
	top = F32.min(F32.min(top_left.y, top_right.y), F32.min(bottom_left.y, bottom_right.y))
	bottom = F32.max(F32.max(top_left.y, top_right.y), F32.max(bottom_left.y, bottom_right.y))
	Math.rect(left, top, right - left, bottom - top)
}

draw_world! : Draw.Frame, Math.Vec2, Math.Vec2, Math.Rect => {}
draw_world! = |frame, player, mouse_world, view| {
	frame.rectangle!({ x: world_left, y: world_top, width: world_right - world_left, height: world_bottom - world_top, style: Draw.filled_and_outlined({ fill: Color.from_hex_rgb(0x16222b), outline: Color.with_alpha(Color.from_hex_rgb(0x5fa8d3), 90), thickness: 3 }) })
	draw_grid!(frame, view)

	landmark!(frame, { x: -320, y: -160, width: 360, height: 260 }, Color.from_hex_rgb(0x3b6f8f))
	landmark!(frame, { x: 280, y: 120, width: 520, height: 340 }, Color.from_hex_rgb(0x4c8f5f))
	landmark!(frame, { x: 860, y: -280, width: 420, height: 460 }, Color.from_hex_rgb(0x8f6540))

	axis_color = Color.with_alpha(Color.from_hex_rgb(0xffd166), 200)
	frame.line!({ start: { x: world_left, y: 0 }, end: { x: world_right, y: 0 }, stroke: Draw.stroke(axis_color, 3) })
	frame.line!({ start: { x: 0, y: world_top }, end: { x: 0, y: world_bottom }, stroke: Draw.stroke(axis_color, 3) })

	frame.circle!({ center: { x: player.x, y: player.y + 6 }, radius: 26, style: Draw.filled(Color.with_alpha(Color.black, 110)) })
	frame.circle!({ center: player, radius: 26, style: Draw.filled_and_outlined({ fill: Color.from_hex_rgb(0xef476f), outline: Color.white, thickness: 4 }) })
	frame.line!({ start: { x: player.x - 42, y: player.y }, end: { x: player.x + 42, y: player.y }, stroke: Draw.stroke(Color.white, 3) })
	frame.line!({ start: { x: player.x, y: player.y - 42 }, end: { x: player.x, y: player.y + 42 }, stroke: Draw.stroke(Color.white, 3) })
	frame.circle!({ center: mouse_world, radius: 10, style: Draw.outlined(Color.from_hex_rgb(0xffd166), 2) })
}

## A world landmark: a soft shadow, the slab, and a lighter cap so the world
## reads as depth rather than as three flat swatches.
landmark! : Draw.Frame, { x : F32, y : F32, width : F32, height : F32 }, Color.Rgba => {}
landmark! = |frame, rect, color| {
	frame.rectangle!({ x: rect.x + 10, y: rect.y + 14, width: rect.width, height: rect.height, style: Draw.filled(Color.with_alpha(Color.black, 90)) })
	frame.rectangle!({ x: rect.x, y: rect.y, width: rect.width, height: rect.height, style: Draw.filled(color) })
	frame.rectangle!({ x: rect.x, y: rect.y, width: rect.width, height: 10, style: Draw.filled(Color.with_alpha(Color.white, 45)) })
}

## Grid lines every 80 world units, skipping any the view cannot show.
draw_grid! : Draw.Frame, Math.Rect => {}
draw_grid! = |frame, view| {
	for x in (world_left..=world_right).step_by(80) {
		if x >= view.x and x <= view.x + view.width {
			frame.line!({ start: { x, y: world_top }, end: { x, y: world_bottom }, stroke: Draw.stroke(Color.with_alpha(Color.white, 55), 1) })
		}
	}
	for y in (world_top..=world_bottom).step_by(80) {
		if y >= view.y and y <= view.y + view.height {
			frame.line!({ start: { x: world_left, y }, end: { x: world_right, y }, stroke: Draw.stroke(Color.with_alpha(Color.white, 55), 1) })
		}
	}
}

draw_hud! : Draw.Frame, Model, Math.Vec2 => {}
draw_hud! = |frame, model, mouse_world| {
	hud = model.hud
	frame.rounded_rectangle!({ x: 16, y: 16, width: 340, height: 122, radius: 12, segments: 8, style: Draw.filled_and_outlined({ fill: Color.with_alpha(Color.from_hex_rgb(0x0b1219), 215), outline: Color.with_alpha(Color.white, 40), thickness: 1 }) })
	hud.title.draw!(frame, { position: { x: 32, y: 28 }, color: Color.white })
	hud.subtitle.draw!(frame, { position: { x: 32, y: 60 }, color: Color.from_hex_rgb(0x8fa3b8) })
	frame.line!({ start: { x: 32, y: 84 }, end: { x: 340, y: 84 }, stroke: Draw.stroke(Color.with_alpha(Color.white, 30), 1) })
	# Show the pointer coordinates in both spaces for direct comparison.
	frame.text_at!({ position: { x: 32, y: 92 }, text: "world ${coord(mouse_world.x)}, ${coord(mouse_world.y)}   zoom ${coord(model.zoom * 100)}%", size: 14, color: Color.from_hex_rgb(0xffd166) })
	hud.help.draw!(frame, { position: { x: 32, y: 114 }, color: Color.from_hex_rgb(0x8fa3b8) })
}

## Whole units, so the readout does not jitter its own width every frame.
coord : F32 -> Str
coord = |value| I32.to_str(F32.to_i32_wrap(value))

## The negative direction has unit magnitude.
expect axis(Bool.True, Bool.False) == -1

## Releasing both directions produces no movement.
expect axis(Bool.False, Bool.False) == 0

## Movement integrates over the seconds it is handed, and stops at the world
## edge rather than running off it.
expect move_player({ x: 0, y: 0 }, Devices.none.with_key_down(KeyD), 0.5) == { x: 180, y: 0 }

## The player stops at the right edge.
expect move_player({ x: world_right, y: 0 }, Devices.none.with_key_down(KeyD), 1) == { x: world_right - 40, y: 0 }

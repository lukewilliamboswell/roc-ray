## Pure camera settings for world-space drawing.
##
## Cameras are pure values passed to `Draw.Frame.with_camera!`; they hold no host
## resource.
##
## ```roc
## camera = Camera.centered(model.player, { screen: Math.vec2(800, 600) })?
## frame.with_camera!(camera, |world| {
##     world.circle!({ center: model.player, radius: 12, style: Draw.filled(Color.white) })
##     Ok({})
## })?
## ```
##
## Camera fields must be finite. A 2D camera requires nonzero zoom, and a
## perspective camera requires a vertical field of view between 0 and 180
## degrees, excluding the endpoints.
import Math

Camera := [].{

	## Target, screen offset, clockwise rotation in degrees, and zoom factor.
	Settings : {
		target : Math.Vec2,
		offset : Math.Vec2,
		rotation : F32,
		zoom : F32,
	}

	## Immutable camera value accepted by drawing and coordinate transforms.
	## `Draw.Camera2D` names this same type.
	##
	## The opaque representation preserves finite fields and nonzero zoom.
	Camera2D :: {
		target : Math.Vec2,
		offset : Math.Vec2,
		rotation : F32,
		zoom : F32,
	}.{

		## World-space point placed at the camera offset.
		target : Camera2D -> Math.Vec2
		target = |camera| camera.target

		## Logical screen-space offset of the target.
		offset : Camera2D -> Math.Vec2
		offset = |camera| camera.offset

		## Clockwise camera rotation in degrees.
		rotation : Camera2D -> F32
		rotation = |camera| camera.rotation

		## Non-zero camera zoom factor. Negative values intentionally mirror axes.
		zoom : Camera2D -> F32
		zoom = |camera| camera.zoom

		## Return a copy focused on a finite world-space point.
		with_target : Camera2D, Math.Vec2 -> Try(Camera2D, [NonFiniteCamera])
		with_target = |camera, new_target|
			if (vec_is_finite(new_target)) Ok({ ..camera, target: new_target }) else Err(NonFiniteCamera)

		## Return a copy with a finite logical screen-space offset.
		with_offset : Camera2D, Math.Vec2 -> Try(Camera2D, [NonFiniteCamera])
		with_offset = |camera, new_offset|
			if (vec_is_finite(new_offset)) Ok({ ..camera, offset: new_offset }) else Err(NonFiniteCamera)

		## Return a copy rotated by a finite angle in degrees clockwise.
		with_rotation : Camera2D, F32 -> Try(Camera2D, [NonFiniteCamera])
		with_rotation = |camera, new_rotation|
			if (F32.is_finite(new_rotation)) Ok({ ..camera, rotation: new_rotation }) else Err(NonFiniteCamera)

		## Return a copy zoomed by a finite nonzero factor.
		with_zoom : Camera2D, F32 -> Try(Camera2D, [NonFiniteCamera, ZeroZoom])
		with_zoom = |camera, new_zoom| {
			valid_zoom = validate_zoom(new_zoom)?
			Ok({ ..camera, zoom: valid_zoom })
		}

		## Clamp zoom to inclusive finite limits with a usable result.
		clamp_zoom : Camera2D, { min : F32, max : F32 } -> Try(Camera2D, [InvalidZoomLimits({ min : F32, max : F32 }), NonFiniteCamera, ZeroZoom])
		clamp_zoom = |camera, limits|
			if !(F32.is_finite(limits.min) and F32.is_finite(limits.max)) {
				Err(NonFiniteCamera)
			} else if limits.min > limits.max {
				Err(InvalidZoomLimits(limits))
			} else {
				camera.with_zoom(Math.clamp(camera.zoom, limits))
			}

		## Convert a world-space point to logical screen coordinates.
		## Rotation uses degrees, matching raylib and `Draw.Frame.with_camera!`.
		world_to_screen : Camera2D, Math.Vec2 -> Math.Vec2
		world_to_screen = |camera, world| {
			radians = camera.rotation * radians_per_degree
			cos_rotation = F32.cos(radians)
			sin_rotation = F32.sin(radians)
			relative = world.sub(camera.target)
			{
				x: (relative.x * cos_rotation - relative.y * sin_rotation) * camera.zoom + camera.offset.x,
				y: (relative.x * sin_rotation + relative.y * cos_rotation) * camera.zoom + camera.offset.y,
			}
		}

		## Convert logical screen coordinates back to world space.
		screen_to_world : Camera2D, Math.Vec2 -> Math.Vec2
		screen_to_world = |camera, screen| {
			radians = 0 - camera.rotation * radians_per_degree
			cos_rotation = F32.cos(radians)
			sin_rotation = F32.sin(radians)
			relative = screen.sub(camera.offset).scale(1 / camera.zoom)
			camera.target.add({
				x: relative.x * cos_rotation - relative.y * sin_rotation,
				y: relative.x * sin_rotation + relative.y * cos_rotation,
			})
		}

		## World-space axis-aligned bounds visible through this camera. This handles
		## non-centered offsets, rotation, and mirrored (negative) zoom.
		viewport : Camera2D, Math.Vec2 -> Math.Rect
		viewport = |camera, screen_size| {
			top_left = camera.screen_to_world(Math.zero)
			top_right = camera.screen_to_world({ x: screen_size.x, y: 0 })
			bottom_left = camera.screen_to_world({ x: 0, y: screen_size.y })
			bottom_right = camera.screen_to_world(screen_size)
			left = F32.min(F32.min(top_left.x, top_right.x), F32.min(bottom_left.x, bottom_right.x))
			top = F32.min(F32.min(top_left.y, top_right.y), F32.min(bottom_left.y, bottom_right.y))
			right = F32.max(F32.max(top_left.x, top_right.x), F32.max(bottom_left.x, bottom_right.x))
			bottom = F32.max(F32.max(top_left.y, top_right.y), F32.max(bottom_left.y, bottom_right.y))
			Math.rect(left, top, right - left, bottom - top)
		}
	}

	## Eye, focus, up direction, and vertical field of view for a perspective camera.
	PerspectiveSettings : {
		position : Math.Vec3,
		target : Math.Vec3,
		up : Math.Vec3,
		fovy : F32,
	}

	## A pure perspective camera accepted by `Draw.Frame.with_camera_3d!`.
	Camera3D :: {
		position : Math.Vec3,
		target : Math.Vec3,
		up : Math.Vec3,
		fovy : F32,
	}.{

		## The eye position in world space.
		position : Camera3D -> Math.Vec3
		position = |camera| camera.position

		## The point the camera faces.
		target : Camera3D -> Math.Vec3
		target = |camera| camera.target

		## The camera's up direction.
		up : Camera3D -> Math.Vec3
		up = |camera| camera.up

		## The vertical field of view in degrees.
		fovy : Camera3D -> F32
		fovy = |camera| camera.fovy
	}

	## Construct a perspective camera with finite vectors and a field of view
	## in the open interval from 0 to 180 degrees.
	perspective : PerspectiveSettings -> Try(Camera3D, [NonFiniteCamera, FovOutOfRange])
	perspective = |settings|
		if !(vec3_is_finite(settings.position) and vec3_is_finite(settings.target) and vec3_is_finite(settings.up) and F32.is_finite(settings.fovy)) {
			Err(NonFiniteCamera)
		} else if settings.fovy <= 0 or settings.fovy >= 180 {
			Err(FovOutOfRange)
		} else {
			Ok(Camera3D.(settings))
		}

	## Identity camera with no offset or rotation and unit zoom.
	default : Camera2D
	default = { target: Math.zero, offset: Math.zero, rotation: 0, zoom: 1 }

	## Construct a camera with finite settings and nonzero zoom.
	new : Settings -> Try(Camera2D, [NonFiniteCamera, ZeroZoom])
	new = |settings|
		if !(vec_is_finite(settings.target) and vec_is_finite(settings.offset) and F32.is_finite(settings.rotation)) {
			Err(NonFiniteCamera)
		} else {
			_ = validate_zoom(settings.zoom)?
			Ok(Camera2D.(settings))
		}

	## Place a finite target at the center of a finite screen with unit zoom.
	centered : Math.Vec2, { screen : Math.Vec2 } -> Try(Camera2D, [NonFiniteCamera])
	centered = |target_value, { screen }|
		if vec_is_finite(target_value) and vec_is_finite(screen) {
			Ok({ target: target_value, offset: screen.scale(0.5), rotation: 0, zoom: 1 })
		} else {
			Err(NonFiniteCamera)
		}

	## Center a finite target on the screen at the requested nonzero zoom.
	follow : Math.Vec2, { screen : Math.Vec2, zoom : F32 } -> Try(Camera2D, [NonFiniteCamera, ZeroZoom])
	follow = |target_value, config| {
		camera = Camera.centered(target_value, { screen: config.screen })?
		camera.with_zoom(config.zoom)
	}
}

radians_per_degree : F32
radians_per_degree = 0.017453292519943295

vec_is_finite : Math.Vec2 -> Bool
vec_is_finite = |vec| F32.is_finite(vec.x) and F32.is_finite(vec.y)

vec3_is_finite : Math.Vec3 -> Bool
vec3_is_finite = |vec| F32.is_finite(vec.x) and F32.is_finite(vec.y) and F32.is_finite(vec.z)

validate_zoom : F32 -> Try(F32, [NonFiniteCamera, ZeroZoom])
validate_zoom = |zoom|
	if !F32.is_finite(zoom) {
		Err(NonFiniteCamera)
	} else if zoom == 0 {
		Err(ZeroZoom)
	} else {
		Ok(zoom)
	}

test_screen : Math.Vec2
test_screen = { x: 800, y: 600 }

test_settings : Camera.Settings
test_settings = { target: { x: 10, y: -5 }, offset: { x: 320, y: 240 }, rotation: 37, zoom: 2.5 }

tiny_zoom : F32
tiny_zoom = 0.000001

## A centered camera offsets its target by half the screen dimensions.
expect {
	camera = Camera.centered({ x: 10, y: 20 }, { screen: test_screen })?
	camera.offset() == { x: 400, y: 300 }
}

## A following camera keeps the same screen offset with a custom zoom.
expect {
	camera = Camera.follow({ x: 100, y: 200 }, { screen: test_screen, zoom: 2 })?
	actual =
		\\offset: ${Str.inspect(camera.offset())}
		\\zoom: ${Str.inspect(camera.zoom())}
	expected =
		\\offset: ${Str.inspect({ x: 400.F32, y: 300.F32 })}
		\\zoom: ${Str.inspect(2.F32)}
	actual == expected
}

## Constructing a camera preserves every valid field.
expect {
	camera = Camera.new(test_settings)?
	actual =
		\\target: ${Str.inspect(camera.target() == test_settings.target)}
		\\offset: ${Str.inspect(camera.offset() == test_settings.offset)}
		\\rotation: ${Str.inspect(camera.rotation() == test_settings.rotation)}
		\\zoom: ${Str.inspect(camera.zoom() == test_settings.zoom)}
	expected =
		\\target: True
		\\offset: True
		\\rotation: True
		\\zoom: True
	actual == expected
}

## A camera keeps a finite target update.
expect (Camera.default.with_target({ x: 3, y: -4 })?).target() == { x: 3, y: -4 }

## A camera keeps a finite offset update.
expect (Camera.default.with_offset({ x: 3, y: -4 })?).offset() == { x: 3, y: -4 }

## A camera keeps finite angles beyond a full turn.
expect (Camera.default.with_rotation(720)?).rotation() == 720

## A camera keeps a finite nonzero zoom update.
expect (Camera.default.with_zoom(2.5)?).zoom() == 2.5

## A negative zoom preserves the requested axis mirror.
expect (Camera.default.with_zoom(-2)?).zoom() == -2

## An explicit negative zoom survives construction.
expect (Camera.new({ ..test_settings, zoom: -2 })?).zoom() == -2

## A tiny nonzero zoom is kept exactly.
expect (Camera.new({ ..test_settings, zoom: tiny_zoom })?).zoom() == tiny_zoom

## A zero zoom update is refused.
expect Camera.default.with_zoom(0).map_ok(|_| {}) == Err(ZeroZoom)

## A NaN zoom update is refused.
expect Camera.default.with_zoom(F32.nan).map_ok(|_| {}) == Err(NonFiniteCamera)

## A positive infinite zoom update is refused.
expect Camera.default.with_zoom(F32.infinity).map_ok(|_| {}) == Err(NonFiniteCamera)

## A negative infinite zoom update is refused.
expect Camera.default.with_zoom(0 - F32.infinity).map_ok(|_| {}) == Err(NonFiniteCamera)

## An explicit zero zoom is refused.
expect Camera.new({ ..test_settings, zoom: 0 }).map_ok(|_| {}) == Err(ZeroZoom)

## An explicit infinite zoom is refused.
expect Camera.new({ ..test_settings, zoom: F32.infinity }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A following camera refuses zero zoom.
expect Camera.follow({ x: 1, y: 2 }, { screen: test_screen, zoom: 0 }).map_ok(|_| {}) == Err(ZeroZoom)

## A following camera refuses NaN zoom.
expect Camera.follow({ x: 1, y: 2 }, { screen: test_screen, zoom: F32.nan }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A camera can clamp a valid zoom to a finite range.
expect (Camera.default.clamp_zoom({ min: 2, max: 4 })?).zoom() == 2

## A clamped zoom still must have an inverse.
expect Camera.default.clamp_zoom({ min: 0, max: 0 }).map_ok(|_| {}) == Err(ZeroZoom)

## A clamped zoom requires finite limits.
expect Camera.default.clamp_zoom({ min: 0, max: F32.infinity }).map_ok(|_| {}) == Err(NonFiniteCamera)

## Inverted limits are refused with both supplied bounds.
expect Camera.default.clamp_zoom({ min: 4, max: 2 }).map_ok(|_| {}) == Err(InvalidZoomLimits({ min: 4, max: 2 }))

## A non-finite target update is refused.
expect Camera.default.with_target({ x: F32.nan, y: 7 }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A non-finite offset update is refused.
expect Camera.default.with_offset({ x: 3, y: F32.infinity }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A NaN rotation update is refused.
expect Camera.default.with_rotation(F32.nan).map_ok(|_| {}) == Err(NonFiniteCamera)

## A negative infinite rotation update is refused.
expect Camera.default.with_rotation(0 - F32.infinity).map_ok(|_| {}) == Err(NonFiniteCamera)

## Non-finite position, offset, and rotation each refuse a constructor.
expect {
	actual =
		\\target: ${Str.inspect(Camera.new({ ..test_settings, target: { x: F32.nan, y: 7 } }).map_ok(|_| {}))}
		\\offset: ${Str.inspect(Camera.new({ ..test_settings, offset: { x: 3, y: F32.infinity } }).map_ok(|_| {}))}
		\\rotation: ${Str.inspect(Camera.new({ ..test_settings, rotation: F32.nan }).map_ok(|_| {}))}
	expected =
		\\target: Err(NonFiniteCamera)
		\\offset: Err(NonFiniteCamera)
		\\rotation: Err(NonFiniteCamera)
	actual == expected
}

## A centered camera refuses a target with a non-finite coordinate.
expect Camera.centered({ x: F32.nan, y: 20 }, { screen: test_screen }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A centered camera refuses a screen with a non-finite dimension.
expect Camera.centered(Math.zero, { screen: { x: 800, y: F32.infinity } }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A following camera refuses a non-finite target.
expect Camera.follow({ x: F32.infinity, y: 2 }, { screen: test_screen, zoom: 2 }).map_ok(|_| {}) == Err(NonFiniteCamera)

## The identity camera preserves world coordinates.
expect Camera.default.world_to_screen({ x: 12, y: 34 }) == { x: 12, y: 34 }

## The target of a centered camera lands at the center of the screen.
expect {
	target = { x: 10, y: 20 }
	camera = Camera.centered(target, { screen: test_screen })?
	camera.world_to_screen(target) == { x: 400, y: 300 }
}

## Rotation, zoom, and translation round-trip a world point to screen and back.
expect {
	camera = Camera.new(test_settings)?
	world = Math.vec2(42, 11)
	round_trip = camera.screen_to_world(camera.world_to_screen(world))
	actual =
		\\x within tolerance: ${Str.inspect(F32.abs(round_trip.x - world.x) < 0.001)}
		\\y within tolerance: ${Str.inspect(F32.abs(round_trip.y - world.y) < 0.001)}
	expected =
		\\x within tolerance: True
		\\y within tolerance: True
	actual == expected
}

## The identity camera sees the whole screen.
expect Camera.default.viewport({ x: 80, y: 40 }) == Math.rect(0, 0, 80, 40)

## The viewport accounts for camera zoom, offset, and target.
expect {
	camera = Camera.new({ target: { x: 100, y: 50 }, offset: { x: 20, y: 10 }, rotation: 0, zoom: 2 })?
	camera.viewport({ x: 80, y: 40 }) == Math.rect(90, 45, 40, 20)
}

## Viewport bounds stay normalized with negative zoom.
expect {
	camera = Camera.new({ target: Math.zero, offset: Math.zero, rotation: 0, zoom: -2 })?
	camera.viewport({ x: 80, y: 40 }) == Math.rect(-40, -20, 40, 20)
}

## A following camera centers the viewport on its target.
expect {
	camera = Camera.follow({ x: 100, y: 200 }, { screen: test_screen, zoom: 2 })?
	camera.viewport(test_screen) == Math.rect(-100, 50, 400, 300)
}

perspective_settings : Camera.PerspectiveSettings
perspective_settings = {
	position: { x: 1, y: 2, z: 3 },
	target: { x: 4, y: 3, z: 2 },
	up: { x: 0, y: 1, z: 0 },
	fovy: 74,
}

## A perspective camera preserves the eye, target, up direction, and field of view.
expect {
	camera = Camera.perspective(perspective_settings)?
	actual =
		\\position: ${Str.inspect(camera.position() == perspective_settings.position)}
		\\target: ${Str.inspect(camera.target() == perspective_settings.target)}
		\\up: ${Str.inspect(camera.up() == perspective_settings.up)}
		\\field of view: ${Str.inspect(camera.fovy() == perspective_settings.fovy)}
	expected =
		\\position: True
		\\target: True
		\\up: True
		\\field of view: True
	actual == expected
}

## A non-finite eye coordinate is refused.
expect Camera.perspective({ ..perspective_settings, position: { x: 1, y: 2, z: F32.nan } }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A non-finite target coordinate is refused.
expect Camera.perspective({ ..perspective_settings, target: { x: 4, y: F32.infinity, z: 2 } }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A non-finite up coordinate is refused.
expect Camera.perspective({ ..perspective_settings, up: { x: F32.nan, y: 1, z: 0 } }).map_ok(|_| {}) == Err(NonFiniteCamera)

## A non-finite field of view is refused.
expect Camera.perspective({ ..perspective_settings, fovy: F32.infinity }).map_ok(|_| {}) == Err(NonFiniteCamera)

## Zero degrees is outside the field-of-view interval.
expect Camera.perspective({ ..perspective_settings, fovy: 0 }).map_ok(|_| {}) == Err(FovOutOfRange)

## One hundred eighty degrees is outside the field-of-view interval.
expect Camera.perspective({ ..perspective_settings, fovy: 180 }).map_ok(|_| {}) == Err(FovOutOfRange)

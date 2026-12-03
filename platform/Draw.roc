## Immediate-mode 2D drawing, text, textures, cameras, and render effects.
##
## `render!` is handed a `Frame`, and everything drawn is drawn through it:
##
## ```roc
## render! = |model, frame| {
##     frame.clear!(Color.from_hex_rgb(0x0d1425))
##     frame.rectangle!({ x: 40, y: 40, width: 200, height: 90, style: Draw.filled(Color.white) })
##     frame.circle!({ center: model.pointer, radius: 18, style: Draw.outlined(Color.red, 3) })
##     Ok({})
## }
## ```
##
## `Frame` is render-scoped authority. Pass the callback's frame through draw
## helpers; do not retain it in the model. Nested camera, shader, scissor,
## render-texture, and blend scopes restore their outer state even when their
## callback returns `Err`.
##
## Every effect that takes a `Frame` is legal only in `render!`. Resource
## constructors `read_builtin_font!`, `font_from_bytes!`,
## `RenderTexture.load!` and `Shader.from_source!` allocate host resources from
## what the app already has, so they are
## legal in `init!`, `update!`, and tasks. The two
## that read files out of an asset store, `load_store_font!` and
## `Shader.from_store!`, wait instead: each is legal in `init!`, where it
## blocks startup, and in tasks, where it parks the task, and refused in
## `update!` and `render!`. Create long-lived resources in `init!` and retain
## them in the model.
##
## Most shapes support equivalent method and free-function forms, such as
## `frame.circle!(cfg)` and `Draw.circle!(frame, cfg)`.
##
## `Draw.text!` draws at an already-resolved top-left origin without a layout
## pass. Use `Text` for optional anchor alignment or prepared text.
import Resource

import Assets
import Camera
import Color
import Host
import Font
import Math
import Shader

TextureDrawConfig : {
	texture : Assets.Texture,
	source : Math.Rect,
	dest : Math.Rect,
	origin : Math.Vec2,
	rotation : F32,
	tint : Color.Rgba,
}

TextureInstanceConfig : {
	source : Math.Rect,
	dest : Math.Rect,
	origin : Math.Vec2,
	rotation : F32,
	tint : Color.Rgba,
}

TextureDrawOptions : {
	source : Math.Rect,
	source_set : Bool,
	dest : Math.Rect,
	dest_set : Bool,
	pos : Math.Vec2,
	origin : Math.Vec2,
	origin_set : Bool,
	origin_center : Bool,
	rotation : F32,
	scale : Math.Vec2,
	tint : Color.Rgba,
}

TextureDrawBuilder(field) := {
	value : field,
	apply : TextureDrawOptions -> TextureDrawOptions,
}.{

	default_options : TextureDrawOptions
	default_options = {
		source: Math.rect(0, 0, 0, 0),
		source_set: Bool.False,
		dest: Math.rect(0, 0, 0, 0),
		dest_set: Bool.False,
		pos: Math.zero,
		origin: Math.zero,
		origin_set: Bool.False,
		origin_center: Bool.False,
		rotation: 0,
		scale: { x: 1, y: 1 },
		tint: Color.white,
	}

	map2 : TextureDrawBuilder(a), TextureDrawBuilder(b), (a, b -> c) -> TextureDrawBuilder(c)
	map2 = |left, right, combine| {
		value: combine(left.value, right.value),
		apply: |options| (right.apply)((left.apply)(options)),
	}

	empty : TextureDrawBuilder({})
	empty = { value: {}, apply: |options| options }

	run : TextureDrawBuilder(a), Assets.Texture -> TextureDrawConfig
	run = |builder, texture| {
		options = (builder.apply)(TextureDrawBuilder.default_options)
		source_value = if (options.source_set) options.source else Math.rect(0, 0, texture.width, texture.height)

		dest_value = if options.dest_set {
			options.dest
		} else {
			{
				x: options.pos.x,
				y: options.pos.y,
				width: source_value.width * options.scale.x,
				height: source_value.height * options.scale.y,
			}
		}

		origin_value = if options.origin_set {
			options.origin
		} else if options.origin_center {
			{ x: dest_value.width * 0.5, y: dest_value.height * 0.5 }
		} else {
			Math.zero
		}

		{ texture, source: source_value, dest: dest_value, origin: origin_value, rotation: options.rotation, tint: options.tint }
	}

	pos : Math.Vec2 -> TextureDrawBuilder(Math.Vec2)
	pos = |value| {
		value,
		apply: |options| { ..options, pos: value },
	}

	source : Math.Rect -> TextureDrawBuilder(Math.Rect)
	source = |value| {
		value,
		apply: |options| { ..options, source: value, source_set: Bool.True },
	}

	dest : Math.Rect -> TextureDrawBuilder(Math.Rect)
	dest = |value| {
		value,
		apply: |options| { ..options, dest: value, dest_set: Bool.True },
	}

	origin : Math.Vec2 -> TextureDrawBuilder(Math.Vec2)
	origin = |value| {
		value,
		apply: |options| { ..options, origin: value, origin_set: Bool.True, origin_center: Bool.False },
	}

	origin_center : TextureDrawBuilder({})
	origin_center = {
		value: {},
		apply: |options| { ..options, origin_set: Bool.False, origin_center: Bool.True },
	}

	rotation : F32 -> TextureDrawBuilder(F32)
	rotation = |value| {
		value,
		apply: |options| { ..options, rotation: value },
	}

	scale : F32 -> TextureDrawBuilder(F32)
	scale = |value| {
		value,
		apply: |options| { ..options, scale: { x: value, y: value } },
	}

	scale_xy : Math.Vec2 -> TextureDrawBuilder(Math.Vec2)
	scale_xy = |value| {
		value,
		apply: |options| { ..options, scale: value },
	}

	tint : Color.Rgba -> TextureDrawBuilder(Color.Rgba)
	tint = |value| {
		value,
		apply: |options| { ..options, tint: value },
	}
}

vec_is_finite : Math.Vec2 -> Bool
vec_is_finite = |vec| F32.is_finite(vec.x) and F32.is_finite(vec.y)

corner_cross : Math.Vec2, Math.Vec2, Math.Vec2 -> F32
corner_cross = |a, b, c| (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)

crosses_have_one_sign : F32, F32, F32, F32 -> Bool
crosses_have_one_sign = |a, b, c, d| {
	all_positive = a > 0 and b > 0 and c > 0 and d > 0
	all_negative = a < 0 and b < 0 and c < 0 and d < 0
	all_positive or all_negative
}

DrawFrame :: Host.DrawFrame.{

	## Draw independent triangles. Every consecutive triple is one triangle.
	## An empty list is a no-op; a non-empty count not divisible by three is a
	## programmer error. Legal in `render!` only.
	triangles! : DrawFrame, Draw.TrianglePoints => {}
	triangles! = Draw.triangles!

	## Draw a triangle fan: the first point is the centre and later points form
	## its perimeter. Fewer than three points are a no-op. Legal in `render!` only.
	triangle_fan! : DrawFrame, Draw.TrianglePoints => {}
	triangle_fan! = Draw.triangle_fan!

	## Draw a triangle strip. Each point after the first two adds one triangle.
	## Fewer than three points are a no-op. Legal in `render!` only.
	triangle_strip! : DrawFrame, Draw.TrianglePoints => {}
	triangle_strip! = Draw.triangle_strip!

	## Draw an open polyline. `NoStroke` and fewer than two points are no-ops.
	## Curve flattening and dash splitting remain pure Roc policy. Legal in `render!` only.
	line_strip! : DrawFrame, Draw.LineStrip => {}
	line_strip! = Draw.line_strip!

	## Draw a filled and/or outlined circular sector. Angles are degrees and
	## `segments` must be at least three. Legal in `render!` only.
	circle_sector! : DrawFrame, Draw.CircleSector => {}
	circle_sector! = Draw.circle_sector!

	## Draw a filled and/or outlined axis-aligned ellipse. Legal in `render!` only.
	ellipse! : DrawFrame, Draw.Ellipse => {}
	ellipse! = Draw.ellipse!

	## Draw a filled and/or outlined annular sector. Angles are degrees and
	## `segments` must be at least three. Legal in `render!` only.
	ring! : DrawFrame, Draw.Ring => {}
	ring! = Draw.ring!

	## Clear the active drawing target to a solid color.
	##
	## Legal in `render!` only.
	clear! : DrawFrame, Color.Rgba => {}
	clear! = Draw.clear!

	## Draw a vertical rectangle gradient.
	##
	## Legal in `render!` only.
	rectangle_gradient_v! : DrawFrame, Draw.RectangleGradientV => {}
	rectangle_gradient_v! = Draw.rectangle_gradient_v!

	## Draw a horizontal rectangle gradient.
	##
	## Legal in `render!` only.
	rectangle_gradient_h! : DrawFrame, Draw.RectangleGradientH => {}
	rectangle_gradient_h! = Draw.rectangle_gradient_h!

	## Draw a radial circle gradient.
	##
	## Legal in `render!` only.
	circle_gradient! : DrawFrame, Draw.CircleGradient => {}
	circle_gradient! = Draw.circle_gradient!

	## Draw raylib's current frames-per-second counter.
	##
	## Legal in `render!` only.
	fps! : DrawFrame, Draw.Fps => {}
	fps! = Draw.fps!

	## Draw a filled and/or outlined axis-aligned rectangle.
	##
	## Legal in `render!` only.
	rectangle! : DrawFrame, Draw.Rectangle => {}
	rectangle! = Draw.rectangle!

	## Draw a filled and/or outlined rounded rectangle.
	##
	## Legal in `render!` only.
	rounded_rectangle! : DrawFrame, Draw.RoundedRectangle => {}
	rounded_rectangle! = Draw.rounded_rectangle!

	## Draw a filled and/or outlined circle.
	##
	## Legal in `render!` only.
	circle! : DrawFrame, Draw.Circle => {}
	circle! = Draw.circle!

	## Draw a stroked line segment. `NoStroke` performs no drawing.
	##
	## Legal in `render!` only.
	line! : DrawFrame, Draw.Line => {}
	line! = Draw.line!

	## Draw a filled and/or outlined triangle.
	##
	## Legal in `render!` only.
	triangle! : DrawFrame, Draw.Triangle => {}
	triangle! = Draw.triangle!

	## Draw a convex filled polygon and/or an ordered polygon outline. The host
	## triangulates the fill without allocating; fewer than three points do not
	## fill.
	##
	## Legal in `render!` only.
	convex_polygon! : DrawFrame, Draw.ConvexPolygon => {}
	convex_polygon! = Draw.convex_polygon!

	## Draw a texture with explicit source, destination, origin, rotation, and
	## tint.
	##
	## Legal in `render!` only.
	texture! : DrawFrame, Draw.TextureDraw => {}
	texture! = Draw.texture!

	## Draw one borrowed indexed batch of perspective-correct textured triangles.
	## The vertex and index list lengths explicitly bound all work in this call;
	## the host consumes both synchronously and retains no geometry. The index
	## count must be a multiple of three and every index must name a vertex.
	## Violating either condition is a programmer error.
	##
	## Legal in `render!` only. Normally called inside `with_camera_3d!`.
	textured_triangles_3d! : DrawFrame, Draw.TexturedTriangles3D => {}
	textured_triangles_3d! = Draw.textured_triangles_3d!

	## Draw many instances of one texture, in list order, with a single hosted
	## call.
	##
	## `texture!` crosses the Roc/host boundary once per sprite, and that crossing
	## is what caps how many sprites a frame can afford. This crosses once for the
	## whole batch and lets the host loop over it, so the cost per instance is the
	## `DrawTexturePro` call alone. Build the list from application state and pass
	## it straight through; an empty list does not cross at all.
	##
	## Legal in `render!` only.
	texture_instances! : DrawFrame, Draw.Texture, List(Draw.TextureInstance) => {}
	texture_instances! = Draw.texture_instances!

	## Project a texture onto a validated planar quad with exact homogeneous UV
	## interpolation. This remains one hosted call and preserves active shaders.
	##
	## Legal in `render!` only.
	projective_texture! : DrawFrame, Draw.ProjectiveTexture => {}
	projective_texture! = Draw.projective_texture!

	## Scope offscreen rendering so BeginTextureMode/EndTextureMode stay paired.
	## Callback errors are returned only after the native target has been
	## restored.
	##
	## Legal in `render!` only.
	with_render_texture! : DrawFrame, Draw.RenderTexture, (DrawFrame => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])) => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])
	with_render_texture! = Draw.with_render_texture!

	## Scope shader application and upload its complete uniform record before the
	## callback draws. Callback errors are returned only after the previous
	## shader and all of its uniform values have been restored.
	##
	## Legal in `render!` only.
	with_shader! : DrawFrame, Shader(uniforms), (DrawFrame => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])) => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])
	with_shader! = Draw.with_shader!

	## Scope one of raylib's built-in blend equations. Custom blend factors are
	## deliberately excluded until they can be represented without global state.
	##
	## Legal in `render!` only.
	with_blend_mode! : DrawFrame, Draw.BlendMode, (DrawFrame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_blend_mode! = Draw.with_blend_mode!

	## Draw the callback in world space using this camera.
	##
	## Legal in `render!` only.
	with_camera! : DrawFrame, Draw.Camera2D, (DrawFrame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_camera! = Draw.with_camera!

	## Draw the callback in 3D world space using a perspective camera. Depth
	## testing and depth writes are active until the callback returns.
	##
	## Legal in `render!` only.
	with_camera_3d! : DrawFrame, Draw.Camera3D, (DrawFrame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_camera_3d! = Draw.with_camera_3d!

	## Restrict callback drawing to screen-space `bounds`, and close the scissor
	## however the callback ends, error included.
	##
	## `bounds` is in the same logical coordinates as every other drawing call,
	## so it is a rectangle on the surface rather than in framebuffer pixels.
	##
	## Legal in `render!` only.
	with_scissor! : DrawFrame, Math.Rect, (DrawFrame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_scissor! = Draw.with_scissor!

	## Draw text using an explicit font, spacing, color, and resolved top-left
	## origin. This performs no measurement or alignment pass.
	##
	## Legal in `render!` only.
	text! : DrawFrame, Draw.Text => {}
	text! = Draw.text!

	## Draw top-left aligned text with the built-in font and default spacing.
	##
	## Legal in `render!` only.
	debug_text! : DrawFrame, Draw.DebugText => {}
	debug_text! = Draw.debug_text!

	## Draw simple top-left aligned text with the built-in font.
	##
	## Legal in `render!` only.
	text_at! : DrawFrame, Draw.SimpleText => {}
	text_at! = Draw.text_at!

	from_host : Host.DrawFrame -> DrawFrame
	from_host = |frame| DrawFrame.(frame)

	## How big the surface being drawn to right now is.
	##
	## Normally this is the window's logical drawing size -- the same value
	## `Window.Snapshot.size` reports, in the same coordinate space as mouse
	## input and every drawing call. Inside `with_render_texture!` it is the
	## render target's size instead, because that is what the callback's
	## coordinates are relative to.
	##
	## This is the size of the drawing surface, so it is `F32` where
	## `Window.Snapshot.size` is `I32`: it feeds rectangles, text anchors and
	## centre points directly, and a render target's dimensions are already `F32`
	## on `Texture`. `Window.Snapshot.size` stays `I32` because it is also the
	## thing `Window.suggest_size!` asks for.
	##
	## Reach for this when laying something out against the surface -- a HUD in a
	## corner, a title centred across the top. Layout decisions that `update!`
	## also has to make, such as which arrangement to use or what the pointer is
	## over, belong on `input.window` where the rest of application logic can see
	## them.
	##
	## Legal in `render!` only.
	size! : DrawFrame => Draw.FrameSize
	size! = |_frame| Host.draw_frame_size!()
}

Draw := [].{

	## Convert a structural RGBA value at an adapter boundary into roc-ray's color.
	from_rgba : { r : U8, g : U8, b : U8, a : U8 } -> Color.Rgba
	from_rgba = |value| Color.rgba(value.r, value.g, value.b, value.a)

	## Opaque, zero-sized authority the host supplies only while it runs
	## `render!`.
	##
	## Holding one is what makes a draw call expressible, so drawing cannot
	## happen in `init!` or `update!`. Roc does not enforce affine use or encode a
	## frame epoch, so do not retain a `Frame` in the model: pass the
	## callback's own frame down through helpers.
	Frame : DrawFrame

	## Dimensions of the surface `render!` is currently drawing to.
	FrameSize : {
		width : F32,
		height : F32,
	}

	## Host-owned GPU texture, the same type `Assets` loads and generates.
	##
	## Named here as well so drawing code can keep a texture in its model
	## without importing `Assets`; `Draw.Texture`, `Assets.Texture` and the
	## platform's `Texture` are one type, not three.
	Texture : Assets.Texture

	## Two-dimensional vector used by drawing records.
	Vector2 : Math.Vec2

	## Axis-aligned rectangle used by drawing records.
	Rect : Math.Rect

	## Pure 2D camera settings.
	Camera2D : Camera.Camera2D

	## Pure perspective camera settings.
	Camera3D : Camera.Camera3D

	## Three-dimensional vector used by 3D drawing records.
	Vector3 : Math.Vec3

	## One vertex in an immediate textured triangle batch.
	TexturedVertex3D : { position : Vector3, uv : Vector2, tint : Color.Rgba }

	## A borrowed indexed triangle batch. Every consecutive group of three indices
	## is one triangle. Indices must be in range and their count a multiple of three.
	TexturedTriangles3D : { texture : Texture, vertices : List(TexturedVertex3D), indices : List(U32) }

	## Optional shape fill.
	Fill : [NoFill, Fill(Color.Rgba)]

	## Optional shape outline with color and thickness.
	Stroke : [NoStroke, Stroke({ color : Color.Rgba, thickness : F32 })]

	## Combined fill and outline applied by shape helpers.
	ShapeStyle : {
		fill : Fill,
		stroke : Stroke,
	}

	## Axis-aligned rectangle and its style.
	Rectangle : {
		x : F32,
		y : F32,
		width : F32,
		height : F32,
		style : ShapeStyle,
	}

	## Rounded rectangle; radius and segment count control corner tessellation.
	RoundedRectangle : {
		x : F32,
		y : F32,
		width : F32,
		height : F32,
		radius : F32,
		segments : I32,
		style : ShapeStyle,
	}

	## Vertical rectangle gradient from top to bottom.
	RectangleGradientV : {
		x : F32,
		y : F32,
		width : F32,
		height : F32,
		color_top : Color.Rgba,
		color_bottom : Color.Rgba,
	}

	## Horizontal rectangle gradient from left to right.
	RectangleGradientH : {
		x : F32,
		y : F32,
		width : F32,
		height : F32,
		color_left : Color.Rgba,
		color_right : Color.Rgba,
	}

	## Circle and its style.
	Circle : {
		center : Vector2,
		radius : F32,
		style : ShapeStyle,
	}

	## Radial gradient from inner to outer color.
	CircleGradient : {
		center : Vector2,
		radius : F32,
		color_inner : Color.Rgba,
		color_outer : Color.Rgba,
	}

	## Line segment and stroke.
	Line : {
		start : Vector2,
		end : Vector2,
		stroke : Stroke,
	}

	## Triangle vertices and style.
	Triangle : {
		a : Vector2,
		b : Vector2,
		c : Vector2,
		style : ShapeStyle,
	}

	## A simple convex polygon. Points must be ordered around the boundary (clockwise
	## or counter-clockwise). Filled concave or self-intersecting polygons are not
	## supported; outlines accept any ordered point path.
	ConvexPolygon : {
		points : List(Vector2),
		style : ShapeStyle,
	}

	## Positions already assembled into a triangle topology, all drawn in one color.
	## `points` is not a path: contour, winding, and hole handling belong to the
	## pure Roc tessellator that produced this list.
	TrianglePoints : {
		points : List(Vector2),
		color : Color.Rgba,
	}

	## An ordered, open polyline. Each adjacent pair is drawn with `stroke`.
	LineStrip : {
		points : List(Vector2),
		stroke : Stroke,
	}

	## A circular sector from `start_angle` to `end_angle`, measured in degrees.
	CircleSector : {
		center : Vector2,
		radius : F32,
		start_angle : F32,
		end_angle : F32,
		segments : I32,
		style : ShapeStyle,
	}

	## An axis-aligned ellipse with independent horizontal and vertical radii.
	Ellipse : {
		center : Vector2,
		radius_x : F32,
		radius_y : F32,
		style : ShapeStyle,
	}

	## An annular sector from `start_angle` to `end_angle`, measured in degrees.
	Ring : {
		center : Vector2,
		inner_radius : F32,
		outer_radius : F32,
		start_angle : F32,
		end_angle : F32,
		segments : I32,
		style : ShapeStyle,
	}

	## Position, size, and color for the FPS counter.
	Fps : {
		pos : Vector2,
		size : F32,
		color : Color.Rgba,
	}

	## Text measurement result.
	TextSize : { width : F32, height : F32 }

	## Fully configured text draw at a resolved top-left origin.
	Text : {
		pos : Vector2,
		text : Str,
		size : F32,
		spacing : F32,
		color : Color.Rgba,
		font : Font,
	}

	## Built-in-font text intended for quick diagnostics.
	DebugText : {
		pos : Vector2,
		text : Str,
		size : F32,
		color : Color.Rgba,
	}

	## Built-in-font text with default spacing.
	SimpleText : {
		pos : Vector2,
		text : Str,
		size : F32,
		color : Color.Rgba,
	}

	## Font path and base pixel size.
	LoadFont : {
		path : Str,
		size : I32,
	}

	## Resolved texture draw configuration: which texture, which part of it,
	## where it goes, and how it is rotated and tinted.
	##
	## `TextureDrawConfig` in the signature is the module-private record this
	## aliases; `Draw.TextureDraw` is the name to write. Build one with
	## `texture_draw`, `texture_at`, or the `TextureDrawBuilder` combinators.
	TextureDraw : TextureDrawConfig

	## One instance of a batched texture draw. These are the fields of
	## `TextureDraw` minus the texture, which the batch supplies once.
	##
	## `TextureInstanceConfig` in the signature is the module-private record
	## this aliases; `Draw.TextureInstance` is the name to write.
	TextureInstance : TextureInstanceConfig

	## Four ordered corners of a projected planar surface.
	ProjectiveQuadCorners : {
		top_left : Math.Vec2,
		bottom_left : Math.Vec2,
		bottom_right : Math.Vec2,
		top_right : Math.Vec2,
	}

	## A finite, convex planar projection with a bounded homography. Construct it
	## with `ProjectiveQuad.from_corners`; the opaque representation holds the
	## homogeneous weights needed for exact perspective-correct interpolation.
	ProjectiveQuad :: {
		top_left : Math.Vec2,
		bottom_left : Math.Vec2,
		bottom_right : Math.Vec2,
		top_right : Math.Vec2,
		q_top_left : F32,
		q_bottom_left : F32,
		q_bottom_right : F32,
		q_top_right : F32,
	}.{

		## Validate four boundary-ordered corners and solve their projective weights.
		## A single homography cannot represent a concave, self-intersecting, or
		## horizon-crossing destination, so those states are rejected here.
		from_corners : ProjectiveQuadCorners -> Try(ProjectiveQuad, [NonFiniteQuad, DegenerateQuad, NonConvexQuad, ProjectiveHorizon])
		from_corners = |corners| {
			finite = vec_is_finite(corners.top_left)
				and vec_is_finite(corners.bottom_left)
				and vec_is_finite(corners.bottom_right)
				and vec_is_finite(corners.top_right)
			if !finite {
				Err(NonFiniteQuad)
			} else {
				cross_0 = corner_cross(corners.top_left, corners.bottom_left, corners.bottom_right)
				cross_1 = corner_cross(corners.bottom_left, corners.bottom_right, corners.top_right)
				cross_2 = corner_cross(corners.bottom_right, corners.top_right, corners.top_left)
				cross_3 = corner_cross(corners.top_right, corners.top_left, corners.bottom_left)
				if cross_0 == 0 or cross_1 == 0 or cross_2 == 0 or cross_3 == 0 {
					Err(DegenerateQuad)
				} else if !crosses_have_one_sign(cross_0, cross_1, cross_2, cross_3) {
					Err(NonConvexQuad)
				} else {
					dx_1 = corners.top_right.x - corners.bottom_right.x
					dx_2 = corners.bottom_left.x - corners.bottom_right.x
					dx_3 = corners.top_left.x - corners.top_right.x + corners.bottom_right.x - corners.bottom_left.x
					dy_1 = corners.top_right.y - corners.bottom_right.y
					dy_2 = corners.bottom_left.y - corners.bottom_right.y
					dy_3 = corners.top_left.y - corners.top_right.y + corners.bottom_right.y - corners.bottom_left.y
					denominator = dx_1 * dy_2 - dx_2 * dy_1
					if denominator == 0 {
						Err(DegenerateQuad)
					} else {
						projective_x = (dx_3 * dy_2 - dx_2 * dy_3) / denominator
						projective_y = (dx_1 * dy_3 - dx_3 * dy_1) / denominator
						q_top_left = 1
						q_top_right = 1 + projective_x
						q_bottom_left = 1 + projective_y
						q_bottom_right = 1 + projective_x + projective_y
						weights_finite = F32.is_finite(q_top_right) and F32.is_finite(q_bottom_left) and F32.is_finite(q_bottom_right)
						q_max = F32.max(q_top_left, F32.max(F32.abs(q_top_right), F32.max(F32.abs(q_bottom_left), F32.abs(q_bottom_right))))
						normalized_top_left = q_top_left / q_max
						normalized_top_right = q_top_right / q_max
						normalized_bottom_left = q_bottom_left / q_max
						normalized_bottom_right = q_bottom_right / q_max
						bounded = normalized_top_left > 0.000001
							and normalized_top_right > 0.000001
							and normalized_bottom_left > 0.000001
							and normalized_bottom_right > 0.000001
						if !weights_finite or !bounded {
							Err(ProjectiveHorizon)
						} else {
							Ok({
								top_left: corners.top_left,
								bottom_left: corners.bottom_left,
								bottom_right: corners.bottom_right,
								top_right: corners.top_right,
								q_top_left: normalized_top_left,
								q_bottom_left: normalized_bottom_left,
								q_bottom_right: normalized_bottom_right,
								q_top_right: normalized_top_right,
							})
						}
					}
				}
			}
		}

		## Project a unit-square coordinate onto the destination surface. This uses
		## the same homography as rendering and is useful for aligned overlays.
		project : ProjectiveQuad, Math.Vec2 -> Math.Vec2
		project = |quad, uv| {
			one_minus_u = 1 - uv.x
			one_minus_v = 1 - uv.y
			top_left_weight = one_minus_u * one_minus_v * quad.q_top_left
			top_right_weight = uv.x * one_minus_v * quad.q_top_right
			bottom_left_weight = one_minus_u * uv.y * quad.q_bottom_left
			bottom_right_weight = uv.x * uv.y * quad.q_bottom_right
			weight_sum = top_left_weight + top_right_weight + bottom_left_weight + bottom_right_weight
			{
				x: (quad.top_left.x * top_left_weight + quad.top_right.x * top_right_weight + quad.bottom_left.x * bottom_left_weight + quad.bottom_right.x * bottom_right_weight) / weight_sum,
				y: (quad.top_left.y * top_left_weight + quad.top_right.y * top_right_weight + quad.bottom_left.y * bottom_left_weight + quad.bottom_right.y * bottom_right_weight) / weight_sum,
			}
		}
	}

	## Texture and source region projected exactly onto a validated planar quad.
	ProjectiveTexture : {
		texture : Texture,
		source : Math.Rect,
		quad : ProjectiveQuad,
		tint : Color.Rgba,
	}

	## Host-owned framebuffer. Its texture-shaped box has a distinct host kind;
	## the host rejects ordinary textures before entering an offscreen scope.
	## Releasing the final reference unloads the framebuffer and both attachments.
	RenderTexture :: Host.TextureRenderTarget.{

		## Allocate an offscreen framebuffer.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		load! : RenderTextureSize => Try(RenderTexture, [RenderTextureLoadFailed, ResourceLimit])
		load! = |size|
			match Host.texture_load_render_target!(size) {
				# closed error union to open error union
				Ok(target) => Ok(RenderTexture.(target))
				Err(RenderTextureLoadFailed) => Err(RenderTextureLoadFailed)
				Err(ResourceLimit) => Err(ResourceLimit)
			}

		## Read-only view of this render target's color attachment.
		texture : RenderTexture -> Texture
		texture = |RenderTexture.(target)| target

		## Vertically inverted full-source rectangle for drawing the color attachment.
		source : RenderTexture -> Math.Rect
		source = |target| {
			view = target.texture()
			{ x: 0, y: 0, width: view.width, height: 0 - view.height }
		}

		## Resource-free render target for pure tests.
		##
		## The handle never resolves to a host resource, so entering a scope with
		## it is refused the way a released target is. Its color attachment is
		## `Texture.stub` with zero dimensions; copy it with the
		## dimensions
		## the test needs. Do not use it to test drawing, offscreen scopes, or
		## resource lifetime.
		stub : RenderTexture
		stub = RenderTexture.(Texture.stub)

		## Internal bridge for capture operations that use a render target.
		for_host : RenderTexture -> Host.TextureRenderTarget
		for_host = |RenderTexture.(target)| target
	}

	## Pixel dimensions for a new offscreen render target.
	RenderTextureSize : {
		width : I32,
		height : I32,
	}

	## Which font file format `FontBytes` holds. The bytes are decoded by
	## format rather than by sniffing them, so a mislabelled file fails to load
	## instead of loading as something else.
	FontFormat := [Ttf, Otf]

	## An authored font embedded with a compile-time file import, plus the pixel
	## size to rasterize its glyph atlas at. `size` is baked into the atlas, so
	## drawing at a much larger size scales that atlas up rather than
	## re-rasterizing; load the font again at the size you need instead.
	FontBytes : { format : FontFormat, bytes : List(U8), size : I32 }

	## Built-in blend equations with scoped application through `with_blend_mode!`.
	BlendMode : [
		Alpha,
		Additive,
		Multiplied,
		AddColors,
		SubtractColors,
		AlphaPremultiply,
	]

	## A scoped renderer could not be opened because its bounded native stack is
	## full or a transferred host resource no longer resolves.
	ScopeError : [ScopeLimit, ScopeUnavailable]

	## Conventional source-alpha compositing.
	alpha_blend : BlendMode
	alpha_blend = Alpha

	## Add source and destination colors, useful for light and glow effects.
	additive_blend : BlendMode
	additive_blend = Additive

	## Multiply source and destination colors.
	multiplied_blend : BlendMode
	multiplied_blend = Multiplied

	## Add source and destination color channels.
	add_colors_blend : BlendMode
	add_colors_blend = AddColors

	## Subtract source color channels from the destination.
	subtract_colors_blend : BlendMode
	subtract_colors_blend = SubtractColors

	## Alpha compositing for textures whose RGB channels are premultiplied.
	premultiplied_alpha_blend : BlendMode
	premultiplied_alpha_blend = AlphaPremultiply

	## Create a fill-only shape style.
	filled : Color.Rgba -> ShapeStyle
	filled = |color| { fill: Fill(color), stroke: NoStroke }

	## Create a stroke with color and thickness in logical pixels.
	stroke : Color.Rgba, F32 -> Stroke
	stroke = |color, thickness| Stroke({ color, thickness })

	## Create a stroke-only shape style.
	outlined : Color.Rgba, F32 -> ShapeStyle
	outlined = |color, thickness| { fill: NoFill, stroke: Draw.stroke(color, thickness) }

	## Create a shape style with both fill and outline.
	filled_and_outlined : Color.Rgba, Color.Rgba, F32 -> ShapeStyle
	filled_and_outlined = |fill, outline, thickness| { fill: Fill(fill), stroke: Draw.stroke(outline, thickness) }

	## Snapshot raylib's built-in font, metrics included.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	read_builtin_font! : () => Font
	read_builtin_font! = || Host.text_default_font!()

	## Default text glyph spacing in logical pixels.
	default_spacing : F32
	default_spacing = 1

	## Find the top-left position that centers measured text in a rectangle.
	center_in_rect : Rectangle, TextSize -> Vector2
	center_in_rect = |rect, size| {
		{
			x: rect.x + rect.width * 0.5 - size.width * 0.5,
			y: rect.y + rect.height * 0.5 - size.height * 0.5,
		}
	}

	## Clear the active drawing target to a solid color.
	##
	## Legal in `render!` only.
	clear! : Frame, Color.Rgba => {}
	clear! = |_frame, color| Host.draw_clear!(color)

	## Draw a vertical rectangle gradient.
	##
	## Legal in `render!` only.
	rectangle_gradient_v! : Frame, RectangleGradientV => {}
	rectangle_gradient_v! = |_frame, cfg| Host.draw_rectangle_gradient_v!(cfg)

	## Draw a horizontal rectangle gradient.
	##
	## Legal in `render!` only.
	rectangle_gradient_h! : Frame, RectangleGradientH => {}
	rectangle_gradient_h! = |_frame, cfg| Host.draw_rectangle_gradient_h!(cfg)

	## Draw a radial circle gradient.
	##
	## Legal in `render!` only.
	circle_gradient! : Frame, CircleGradient => {}
	circle_gradient! = |_frame, cfg| Host.draw_circle_gradient!(cfg)

	## Draw raylib's current frames-per-second counter.
	##
	## Legal in `render!` only.
	fps! : Frame, Fps => {}
	fps! = |_frame, cfg| Host.draw_fps!(cfg)

	## Draw a filled and/or outlined axis-aligned rectangle.
	##
	## Legal in `render!` only.
	rectangle! : Frame, Rectangle => {}
	rectangle! = |_frame, cfg| {
		match cfg.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_rectangle!({ x: cfg.x, y: cfg.y, width: cfg.width, height: cfg.height, color })
		}

		match cfg.style.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_rectangle_lines!({ x: cfg.x, y: cfg.y, width: cfg.width, height: cfg.height, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}
	}

	## Draw a filled and/or outlined rounded rectangle.
	##
	## Legal in `render!` only.
	rounded_rectangle! : Frame, RoundedRectangle => {}
	rounded_rectangle! = |_frame, cfg| {
		match cfg.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_rounded_rectangle!({ x: cfg.x, y: cfg.y, width: cfg.width, height: cfg.height, radius: cfg.radius, segments: cfg.segments, color })
		}

		match cfg.style.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_rounded_rectangle_lines!({ x: cfg.x, y: cfg.y, width: cfg.width, height: cfg.height, radius: cfg.radius, segments: cfg.segments, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}
	}

	## Draw a filled and/or outlined circle.
	##
	## Legal in `render!` only.
	circle! : Frame, Circle => {}
	circle! = |_frame, cfg| {
		match cfg.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_circle!({ center: cfg.center, radius: cfg.radius, color })
		}

		match cfg.style.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_circle_lines!({ center: cfg.center, radius: cfg.radius, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}
	}

	## Draw a stroked line segment. `NoStroke` performs no drawing.
	##
	## Legal in `render!` only.
	line! : Frame, Line => {}
	line! = |_frame, cfg|
		match cfg.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_line!({ start: cfg.start, end: cfg.end, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}

	## Draw a filled and/or outlined triangle.
	##
	## Legal in `render!` only.
	triangle! : Frame, Triangle => {}
	triangle! = |_frame, cfg| {
		match cfg.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_triangle!({ a: cfg.a, b: cfg.b, c: cfg.c, color })
		}

		match cfg.style.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_triangle_lines!({ a: cfg.a, b: cfg.b, c: cfg.c, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}
	}

	## Draw a convex filled polygon and/or an ordered polygon outline. The host
	## triangulates the fill without allocating; fewer than three points do not
	## fill.
	##
	## Legal in `render!` only.
	convex_polygon! : Frame, ConvexPolygon => {}
	convex_polygon! = |_frame, cfg| {
		match cfg.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_polygon!({ points: cfg.points, color })
		}

		match cfg.style.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_polygon_lines!({ points: cfg.points, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}
	}

	## Draw independent triangles. Every consecutive triple is one triangle.
	## An empty list is a no-op; a non-empty count not divisible by three is a
	## programmer error. Legal in `render!` only.
	triangles! : Frame, TrianglePoints => {}
	triangles! = |_frame, cfg| {
		if List.is_empty(cfg.points) {
			{}
		} else {
			Host.draw_triangles!(cfg)
		}
	}

	## Draw a triangle fan: the first point is the centre and later points form
	## its perimeter. Fewer than three points are a no-op. Legal in `render!` only.
	triangle_fan! : Frame, TrianglePoints => {}
	triangle_fan! = |_frame, cfg| {
		if List.len(cfg.points) < 3 {
			{}
		} else {
			Host.draw_triangle_fan!(cfg)
		}
	}

	## Draw a triangle strip. Each point after the first two adds one triangle.
	## Fewer than three points are a no-op. Legal in `render!` only.
	triangle_strip! : Frame, TrianglePoints => {}
	triangle_strip! = |_frame, cfg| {
		if List.len(cfg.points) < 3 {
			{}
		} else {
			Host.draw_triangle_strip!(cfg)
		}
	}

	## Draw an open polyline. `NoStroke` and fewer than two points are no-ops.
	## Curve flattening and dash splitting remain pure Roc policy. Legal in `render!` only.
	line_strip! : Frame, LineStrip => {}
	line_strip! = |_frame, cfg|
		match cfg.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) =>
				if List.len(cfg.points) < 2 {
					{}
				} else {
					Host.draw_line_strip!({ points: cfg.points, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
				}
		}

	## Draw a filled and/or outlined circular sector. Angles are degrees and
	## `segments` must be at least three. Legal in `render!` only.
	circle_sector! : Frame, CircleSector => {}
	circle_sector! = |_frame, cfg| {
		match cfg.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_circle_sector!({ center: cfg.center, radius: cfg.radius, start_angle: cfg.start_angle, end_angle: cfg.end_angle, segments: cfg.segments, color })
		}
		match cfg.style.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_circle_sector_lines!({ center: cfg.center, radius: cfg.radius, start_angle: cfg.start_angle, end_angle: cfg.end_angle, segments: cfg.segments, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}
	}

	## Draw a filled and/or outlined axis-aligned ellipse. Legal in `render!` only.
	ellipse! : Frame, Ellipse => {}
	ellipse! = |_frame, cfg| {
		match cfg.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_ellipse!({ center: cfg.center, radius_x: cfg.radius_x, radius_y: cfg.radius_y, color })
		}
		match cfg.style.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_ellipse_lines!({ center: cfg.center, radius_x: cfg.radius_x, radius_y: cfg.radius_y, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}
	}

	## Draw a filled and/or outlined annular sector. Angles are degrees and
	## `segments` must be at least three. Legal in `render!` only.
	ring! : Frame, Ring => {}
	ring! = |_frame, cfg| {
		match cfg.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_ring!({ center: cfg.center, inner_radius: cfg.inner_radius, outer_radius: cfg.outer_radius, start_angle: cfg.start_angle, end_angle: cfg.end_angle, segments: cfg.segments, color })
		}
		match cfg.style.stroke {
			NoStroke => {}
			Stroke(stroke_cfg) => Host.draw_ring_lines!({ center: cfg.center, inner_radius: cfg.inner_radius, outer_radius: cfg.outer_radius, start_angle: cfg.start_angle, end_angle: cfg.end_angle, segments: cfg.segments, color: stroke_cfg.color, thickness: stroke_cfg.thickness })
		}
	}

	## Load a font relative to an explicit asset store.
	##
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks
	## the task; refused in `update!` and `render!`. The file is read off the
	## frame thread and rasterized when the bytes are back. To load a font from
	## `update!`, use `font_from_bytes!` with bytes the app already holds.
	load_store_font! : Assets.Store, LoadFont => Try(Font, [PathInvalid, NotFound, ReadFailed, FontLoadFailed, ResourceLimit])
	load_store_font! = |store, cfg|
		match Host.text_load_store_font!({ store: store.for_host(), path: cfg.path, size: cfg.size }) {
			Ok(font) => Ok(font)
			Err(PathInvalid) => Err(PathInvalid)
			Err(NotFound) => Err(NotFound)
			Err(ReadFailed) => Err(ReadFailed)
			Err(FontLoadFailed) => Err(FontLoadFailed)
			Err(ResourceLimit) => Err(ResourceLimit)
		}

	## Decode an authored, compile-time embedded font.
	##
	## The bytes are borrowed while raylib copies and decodes them, so no extra
	## Roc payload-sized buffer is created. Legal in `init!`, `update!`, and
	## tasks; refused in `render!`.
	font_from_bytes! : FontBytes => Try(Font, [FontLoadFailed, ResourceLimit])
	font_from_bytes! = |cfg|
		match Host.text_load_font!({ format: font_format_code(cfg.format), bytes: cfg.bytes, size: cfg.size }) {
			Ok(font) => Ok(font)
			Err(FontLoadFailed) => Err(FontLoadFailed)
			Err(ResourceLimit) => Err(ResourceLimit)
		}

	## Create a draw configuration covering the whole texture at the origin.
	texture_draw : Texture -> TextureDraw
	texture_draw = |texture| TextureDrawBuilder.run(TextureDrawBuilder.empty, texture)

	## Create a draw configuration covering the whole texture at `pos`.
	texture_at : Texture, Math.Vec2 -> TextureDraw
	texture_at = |texture, pos| TextureDrawBuilder.run(TextureDrawBuilder.pos(pos), texture)

	## Draw a texture with explicit source, destination, origin, rotation, and
	## tint.
	##
	## Legal in `render!` only.
	texture! : Frame, TextureDraw => {}
	texture! = |_frame, cfg| {
		Host.draw_draw_texture!({
			texture: cfg.texture,
			source: cfg.source,
			dest: cfg.dest,
			origin: cfg.origin,
			rotation: cfg.rotation,
			tint: cfg.tint,
		})
	}

	## Draw one borrowed indexed batch of perspective-correct textured triangles.
	## The vertex and index list lengths explicitly bound all work in this call;
	## the host consumes both synchronously and retains no geometry. The index
	## count must be a multiple of three and every index must name a vertex.
	## Violating either condition is a programmer error.
	##
	## Legal in `render!` only. Normally called inside `with_camera_3d!`.
	textured_triangles_3d! : Frame, TexturedTriangles3D => {}
	textured_triangles_3d! = |_frame, cfg|
		if (List.len(cfg.indices) == 0) {} else Host.draw_draw_textured_triangles_3d!(cfg)

	## Draw many instances of one texture, in list order, with a single hosted
	## call.
	##
	## `texture!` crosses the Roc/host boundary once per sprite, and that crossing
	## is what caps how many sprites a frame can afford. This crosses once for the
	## whole batch and lets the host loop over it, so the cost per instance is the
	## `DrawTexturePro` call alone. Build the list from application state and pass
	## it straight through; an empty list does not cross at all.
	##
	## Legal in `render!` only.
	texture_instances! : Frame, Texture, List(TextureInstance) => {}
	texture_instances! = |_frame, texture, instances| {
		if List.len(instances) == 0 {
			{}
		} else {
			Host.draw_draw_texture_instances!({ texture, instances })
		}
	}

	## Project a texture onto a validated planar quad with exact homogeneous UV
	## interpolation. This remains one hosted call and preserves active shaders.
	##
	## Legal in `render!` only.
	projective_texture! : Frame, ProjectiveTexture => {}
	projective_texture! = |_frame, cfg| Host.draw_draw_texture_quad!({
		texture: cfg.texture,
		source: cfg.source,
		top_left: cfg.quad.top_left,
		bottom_left: cfg.quad.bottom_left,
		bottom_right: cfg.quad.bottom_right,
		top_right: cfg.quad.top_right,
		q_top_left: cfg.quad.q_top_left,
		q_bottom_left: cfg.quad.q_bottom_left,
		q_bottom_right: cfg.quad.q_bottom_right,
		q_top_right: cfg.quad.q_top_right,
		tint: cfg.tint,
	})

	## Scope offscreen rendering so BeginTextureMode/EndTextureMode stay paired.
	## Callback errors are returned only after the native target has been
	## restored.
	##
	## Legal in `render!` only.
	with_render_texture! : Frame, RenderTexture, (Frame => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])) => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])
	with_render_texture! = |frame, RenderTexture.(target), callback| {
		# closed error union to open error union. The scope is closed on every
		# path the callback can take, error included.
		match Host.draw_begin_render_texture!(target) {
			Ok({}) => {
				result = callback(frame)
				Host.draw_end_render_texture!()
				result
			}
			Err(ScopeLimit) => Err(ScopeLimit)
			Err(ScopeUnavailable) => Err(ScopeUnavailable)
		}
	}

	## Scope shader application and upload its complete uniform record before the
	## callback draws. Callback errors are returned only after the previous
	## shader and all of its uniform values have been restored.
	##
	## Legal in `render!` only.
	with_shader! : Frame, Shader(uniforms), (Frame => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])) => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])
	with_shader! = |frame, shader, callback| {
		values = shader.for_frame()
		# closed error union to open error union. The scope is closed on every
		# path the callback can take, error included.
		match Host.draw_begin_shader!(values.resource, values.values) {
			Ok({}) => {
				result = callback(frame)
				Host.draw_end_shader!()
				result
			}
			Err(ScopeLimit) => Err(ScopeLimit)
			Err(ScopeUnavailable) => Err(ScopeUnavailable)
		}
	}

	## Scope one of raylib's built-in blend equations. Custom blend factors are
	## deliberately excluded until they can be represented without global state.
	##
	## Legal in `render!` only.
	with_blend_mode! : Frame, BlendMode, (Frame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_blend_mode! = |frame, mode, callback| {
		# closed error union to open error union. The scope is closed on every
		# path the callback can take, error included. `blend_mode_code` only
		# ever produces a mode the backend accepts, so `ScopeUnavailable` here
		# means the platform disagreed with itself.
		match Host.draw_begin_blend!(blend_mode_code(mode)) {
			Ok({}) => {
				result = callback(frame)
				Host.draw_end_blend!()
				result
			}
			Err(ScopeLimit) => Err(ScopeLimit)
			Err(ScopeUnavailable) => crash "blend scope host invariant failed"
		}
	}

	## Draw the callback in world space using this camera.
	##
	## Legal in `render!` only.
	with_camera! : Frame, Camera2D, (Frame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_camera! = |frame, camera, callback| {
		# closed error union to open error union. The scope is closed on every
		# path the callback can take, error included.
		match Host.draw_begin_camera!(camera) {
			Ok({}) => {
				result = callback(frame)
				Host.draw_end_camera!()
				result
			}
			Err(ScopeLimit) => Err(ScopeLimit)
			Err(ScopeUnavailable) => crash "camera scope host invariant failed"
		}
	}

	## Draw the callback in 3D world space using a perspective camera. Depth
	## testing and depth writes are active until the callback returns.
	##
	## Legal in `render!` only.
	with_camera_3d! : Frame, Camera3D, (Frame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_camera_3d! = |frame, camera, callback| {
		match Host.draw_begin_camera_3d!(camera) {
			Ok(_) => {
				result = callback(frame)
				Host.draw_end_camera_3d!()
				result
			}
			Err(ScopeLimit) => Err(ScopeLimit)
			Err(ScopeUnavailable) => crash "3D camera scope host invariant failed"
		}
	}

	## Restrict callback drawing to screen-space `bounds`, and close the scissor
	## however the callback ends, error included.
	##
	## `bounds` is in the same logical coordinates as every other drawing call,
	## so it is a rectangle on the surface rather than in framebuffer pixels.
	##
	## Legal in `render!` only.
	with_scissor! : Frame, Math.Rect, (Frame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_scissor! = |frame, bounds, callback| {
		# Reconstruct the internal transport record at the hosted boundary. Keeping
		# this annotation explicit prevents the compiler from specializing the
		# extern with Math.Rect's public ability-bearing alias.
		scissor : Host.DrawScissor
		scissor = { x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height }
		# closed error union to open error union. The scope is closed on every
		# path the callback can take, error included.
		match Host.draw_begin_scissor!(scissor) {
			Ok({}) => {
				result = callback(frame)
				Host.draw_end_scissor!()
				result
			}
			Err(ScopeLimit) => Err(ScopeLimit)
			Err(ScopeUnavailable) => crash "scissor scope host invariant failed"
		}
	}

	## Draw text using an explicit font, spacing, color, and resolved top-left
	## origin. This performs no measurement or alignment pass.
	##
	## Legal in `render!` only.
	text! : Frame, Text => {}
	text! = |_frame, cfg|
		Host.draw_text!({
			pos: cfg.pos,
			text: cfg.text,
			size: cfg.size,
			spacing: cfg.spacing,
			color: cfg.color,
			font: cfg.font.handle,
		})

	## Draw top-left aligned text with the built-in font and default spacing.
	##
	## Legal in `render!` only.
	debug_text! : Frame, DebugText => {}
	debug_text! = |frame, cfg|
		Draw.text!(
			frame,
			{
				pos: cfg.pos,
				text: cfg.text,
				size: cfg.size,
				spacing: Draw.default_spacing,
				color: cfg.color,
				font: Font.stub,
			},
		)

	## Draw simple top-left aligned text with the built-in font.
	##
	## Legal in `render!` only.
	text_at! : Frame, SimpleText => {}
	text_at! = |frame, cfg|
		Draw.text!(
			frame,
			{
				pos: cfg.pos,
				text: cfg.text,
				size: cfg.size,
				spacing: Draw.default_spacing,
				color: cfg.color,
				font: Font.stub,
			},
		)

}

blend_mode_code : Draw.BlendMode -> U8
blend_mode_code = |mode|
	match mode {
		Alpha => 0
		Additive => 1
		Multiplied => 2
		AddColors => 3
		SubtractColors => 4
		AlphaPremultiply => 5
	}

font_format_code : Draw.FontFormat -> U8
font_format_code = |format|
	match format {
		Ttf => 0
		Otf => 1
	}

## Alpha blending marshals to the host's mode code.
expect blend_mode_code(Draw.alpha_blend) == 0

## Premultiplied alpha marshals to the host's mode code.
expect blend_mode_code(Draw.premultiplied_alpha_blend) == 5

## An axis-aligned quad projects its midpoint to the center.
expect match Draw.ProjectiveQuad.from_corners({
	top_left: { x: 0, y: 0 },
	bottom_left: { x: 0, y: 10 },
	bottom_right: { x: 20, y: 10 },
	top_right: { x: 20, y: 0 },
}) {
	Ok(quad) => quad.project({ x: 0.5, y: 0.5 }) == { x: 10, y: 5 }
	Err(_) => False
}

## A perspective quad projects its midpoint on both axes.
expect match Draw.ProjectiveQuad.from_corners({
	top_left: { x: 130, y: 90 },
	bottom_left: { x: 75, y: 525 },
	bottom_right: { x: 725, y: 475 },
	top_right: { x: 610, y: 155 },
}) {
	Ok(quad) => {
		center = quad.project({ x: 0.5, y: 0.5 })
		actual =
			\\x within tolerance: ${Str.inspect(F32.abs(center.x - 426.54004) < 0.001)}
			\\y within tolerance: ${Str.inspect(F32.abs(center.y - 281.87885) < 0.001)}
		expected =
			\\x within tolerance: True
			\\y within tolerance: True
		actual == expected
	}
	Err(_) => False
}

## A quad with a nonfinite corner is rejected.
expect match Draw.ProjectiveQuad.from_corners({
	top_left: { x: F32.nan, y: 0 },
	bottom_left: { x: 0, y: 10 },
	bottom_right: { x: 10, y: 10 },
	top_right: { x: 10, y: 0 },
}) {
	Err(NonFiniteQuad) => True
	_ => False
}

## Collinear corners form a degenerate quad.
expect match Draw.ProjectiveQuad.from_corners({
	top_left: { x: 0, y: 0 },
	bottom_left: { x: 1, y: 1 },
	bottom_right: { x: 2, y: 2 },
	top_right: { x: 3, y: 3 },
}) {
	Err(DegenerateQuad) => True
	_ => False
}

## A concave quad cannot define a projective transform.
expect match Draw.ProjectiveQuad.from_corners({
	top_left: { x: 0, y: 0 },
	bottom_left: { x: 0, y: 10 },
	bottom_right: { x: 3, y: 5 },
	top_right: { x: 10, y: 0 },
}) {
	Err(NonConvexQuad) => True
	_ => False
}

## A quad that crosses the projective horizon is rejected.
expect match Draw.ProjectiveQuad.from_corners({
	top_left: { x: 0, y: 0 },
	bottom_left: { x: 0, y: 10 },
	bottom_right: { x: 10, y: 10 },
	top_right: { x: 0.0000001, y: 0 },
}) {
	Err(ProjectiveHorizon) => True
	_ => False
}

## The resource-free stubs are pure values an app puts in a model to test its
## own `update!` from an `expect`. What they must never do is pass for a loaded
## resource, so what is checked here is that they are inert.
##
## A `Texture`, a `Shader`, and a `RenderTexture` each hold a `Box` and cannot be
## compared -- a type reaching a host-resource box does not support equality --
## so these read the ordinary data beside the handle instead.
expect Font.stub.metrics.base_size == 1

## The stub font has zero line spacing.
expect Font.stub.metrics.line_spacing == 0

## The stub font has one synthetic glyph.
expect List.len(Font.stub.metrics.glyphs) == 1

## The synthetic stub measures one advance per Unicode scalar.
expect Font.measure(Font.stub, { text: "", size: 20, spacing: 1 }) == { width: 0, height: 0 }

## Stub metrics advance once for each scalar in nonempty text.
expect Font.measure(Font.stub, { text: "inert", size: 20, spacing: 0 }) == { width: 100, height: 20 }

## A stub render target's colour attachment is the platform's
## `Texture.stub`, so it has no area and its vertically flipped source
## rectangle has none either.
expect Draw.RenderTexture.stub.texture().width == 0

## The stub render target has zero texture height.
expect Draw.RenderTexture.stub.texture().height == 0

## The stub render target has zero source width.
expect Draw.RenderTexture.stub.source().width == 0

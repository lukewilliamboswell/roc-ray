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
## constructors `read_builtin_font!`, `decode_font!`,
## `RenderTexture.load!` and `Shader.compile!` allocate host resources from
## what the app already has, so they are
## legal in `init!`, `update!`, and tasks. The two
## that read files out of an asset store, `load_store_font!` and
## `Shader.load!`, wait instead: each is legal in `init!`, where it
## blocks startup, and in tasks, where it parks the task, and refused in
## `update!` and `render!`. Create long-lived resources in `init!` and retain
## them in the model.
##
## `frame.text!` draws at an already-resolved top-left origin without a layout
## pass. Use `Text` for optional anchor alignment or prepared text.
import Resource

import Assets
import Files
import Camera
import Color
import Host
import Font
import Math
import Shader
import Texture

TextureInstanceConfig : {
	source : Math.Rect,
	dest : Math.Rect,
	origin : Math.Vec2,
	rotation : F32,
	tint : Color.Rgba,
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
	triangles! = |_frame, config| {
		if List.is_empty(config.points) {
			{}
		} else {
			Host.draw_triangles!(config)
		}
	}

	## Draw a triangle fan: the first point is the centre and later points form
	## its perimeter. Fewer than three points are a no-op. Legal in `render!` only.
	triangle_fan! : DrawFrame, Draw.TrianglePoints => {}
	triangle_fan! = |_frame, config| {
		if List.len(config.points) < 3 {
			{}
		} else {
			Host.draw_triangle_fan!(config)
		}
	}

	## Draw a triangle strip. Each point after the first two adds one triangle.
	## Fewer than three points are a no-op. Legal in `render!` only.
	triangle_strip! : DrawFrame, Draw.TrianglePoints => {}
	triangle_strip! = |_frame, config| {
		if List.len(config.points) < 3 {
			{}
		} else {
			Host.draw_triangle_strip!(config)
		}
	}

	## Draw an open polyline. `NoStroke` and fewer than two points are no-ops.
	## Curve flattening and dash splitting remain pure Roc policy. Legal in `render!` only.
	line_strip! : DrawFrame, Draw.LineStrip => {}
	line_strip! = |_frame, config|
		match config.stroke {
			NoStroke => {}
			Stroke(stroke_config) =>
				if List.len(config.points) < 2 {
					{}
				} else {
					Host.draw_line_strip!({ points: config.points, color: stroke_config.color, thickness: stroke_config.thickness })
				}
		}

	## Draw a filled and/or outlined circular sector. Angles are degrees and
	## `segments` must be at least three. Legal in `render!` only.
	circle_sector! : DrawFrame, Draw.CircleSector => {}
	circle_sector! = |_frame, config| {
		match config.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_circle_sector!({ center: config.center, radius: config.radius, start_angle: config.start_angle, end_angle: config.end_angle, segments: config.segments, color })
		}
		match config.style.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_circle_sector_lines!({ center: config.center, radius: config.radius, start_angle: config.start_angle, end_angle: config.end_angle, segments: config.segments, color: stroke_config.color, thickness: stroke_config.thickness })
		}
	}

	## Draw a filled and/or outlined axis-aligned ellipse. Legal in `render!` only.
	ellipse! : DrawFrame, Draw.Ellipse => {}
	ellipse! = |_frame, config| {
		match config.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_ellipse!({ center: config.center, radius_x: config.radius_x, radius_y: config.radius_y, color })
		}
		match config.style.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_ellipse_lines!({ center: config.center, radius_x: config.radius_x, radius_y: config.radius_y, color: stroke_config.color, thickness: stroke_config.thickness })
		}
	}

	## Draw a filled and/or outlined annular sector. Angles are degrees and
	## `segments` must be at least three. Legal in `render!` only.
	ring! : DrawFrame, Draw.Ring => {}
	ring! = |_frame, config| {
		match config.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_ring!({ center: config.center, inner_radius: config.inner_radius, outer_radius: config.outer_radius, start_angle: config.start_angle, end_angle: config.end_angle, segments: config.segments, color })
		}
		match config.style.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_ring_lines!({ center: config.center, inner_radius: config.inner_radius, outer_radius: config.outer_radius, start_angle: config.start_angle, end_angle: config.end_angle, segments: config.segments, color: stroke_config.color, thickness: stroke_config.thickness })
		}
	}

	## Clear the active drawing target to a solid color.
	##
	## Legal in `render!` only.
	clear! : DrawFrame, Color.Rgba => {}
	clear! = |_frame, color| Host.draw_clear!(color)

	## Draw a vertical rectangle gradient.
	##
	## Legal in `render!` only.
	rectangle_gradient_v! : DrawFrame, Draw.RectangleGradientV => {}
	rectangle_gradient_v! = |_frame, config| Host.draw_rectangle_gradient_v!(config)

	## Draw a horizontal rectangle gradient.
	##
	## Legal in `render!` only.
	rectangle_gradient_h! : DrawFrame, Draw.RectangleGradientH => {}
	rectangle_gradient_h! = |_frame, config| Host.draw_rectangle_gradient_h!(config)

	## Draw a radial circle gradient.
	##
	## Legal in `render!` only.
	circle_gradient! : DrawFrame, Draw.CircleGradient => {}
	circle_gradient! = |_frame, config| Host.draw_circle_gradient!(config)

	## Draw raylib's current frames-per-second counter.
	##
	## Legal in `render!` only.
	fps! : DrawFrame, Draw.Fps => {}
	fps! = |_frame, config| Host.draw_fps!(config)

	## Draw a filled and/or outlined axis-aligned rectangle.
	##
	## Legal in `render!` only.
	rectangle! : DrawFrame, Draw.Rectangle => {}
	rectangle! = |_frame, config| {
		match config.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_rectangle!({ x: config.x, y: config.y, width: config.width, height: config.height, color })
		}

		match config.style.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_rectangle_lines!({ x: config.x, y: config.y, width: config.width, height: config.height, color: stroke_config.color, thickness: stroke_config.thickness })
		}
	}

	## Draw a filled and/or outlined rounded rectangle.
	##
	## Legal in `render!` only.
	rounded_rectangle! : DrawFrame, Draw.RoundedRectangle => {}
	rounded_rectangle! = |_frame, config| {
		match config.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_rounded_rectangle!({ x: config.x, y: config.y, width: config.width, height: config.height, radius: config.radius, segments: config.segments, color })
		}

		match config.style.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_rounded_rectangle_lines!({ x: config.x, y: config.y, width: config.width, height: config.height, radius: config.radius, segments: config.segments, color: stroke_config.color, thickness: stroke_config.thickness })
		}
	}

	## Draw a filled and/or outlined circle.
	##
	## Legal in `render!` only.
	circle! : DrawFrame, Draw.Circle => {}
	circle! = |_frame, config| {
		match config.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_circle!({ center: config.center, radius: config.radius, color })
		}

		match config.style.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_circle_lines!({ center: config.center, radius: config.radius, color: stroke_config.color, thickness: stroke_config.thickness })
		}
	}

	## Draw a stroked line segment. `NoStroke` performs no drawing.
	##
	## Legal in `render!` only.
	line! : DrawFrame, Draw.Line => {}
	line! = |_frame, config|
		match config.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_line!({ start: config.start, end: config.end, color: stroke_config.color, thickness: stroke_config.thickness })
		}

	## Draw a filled and/or outlined triangle.
	##
	## Legal in `render!` only.
	triangle! : DrawFrame, Draw.Triangle => {}
	triangle! = |_frame, config| {
		match config.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_triangle!({ a: config.a, b: config.b, c: config.c, color })
		}

		match config.style.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_triangle_lines!({ a: config.a, b: config.b, c: config.c, color: stroke_config.color, thickness: stroke_config.thickness })
		}
	}

	## Draw a convex filled polygon and/or an ordered polygon outline. The host
	## triangulates the fill without allocating; fewer than three points do not
	## fill.
	##
	## Legal in `render!` only.
	convex_polygon! : DrawFrame, Draw.ConvexPolygon => {}
	convex_polygon! = |_frame, config| {
		match config.style.fill {
			NoFill => {}
			Fill(color) => Host.draw_polygon!({ points: config.points, color })
		}

		match config.style.stroke {
			NoStroke => {}
			Stroke(stroke_config) => Host.draw_polygon_lines!({ points: config.points, color: stroke_config.color, thickness: stroke_config.thickness })
		}
	}

	## Draw a texture with the supplied sampling and placement properties.
	## Legal in `render!` only.
	texture! : DrawFrame, Draw.TextureDraw => {}
	texture! = |_frame, props| {
		instance = texture_instance(props)
		Host.draw_texture!({
			texture: props.texture,
			source: instance.source,
			dest: instance.dest,
			origin: instance.origin,
			rotation: instance.rotation,
			tint: instance.tint,
		})
	}

	## Draw one borrowed indexed batch of perspective-correct textured triangles.
	## The vertex and index list lengths explicitly bound all work in this call;
	## the host consumes both synchronously and retains no geometry. The index
	## count must be a multiple of three and every index must name a vertex.
	## Violating either condition is a programmer error.
	##
	## Legal in `render!` only. Normally called inside `with_camera_3d!`.
	textured_triangles_3d! : DrawFrame, Draw.TexturedTriangles3D => {}
	textured_triangles_3d! = |_frame, config|
		if (List.len(config.indices) == 0) {} else Host.draw_textured_triangles_3d!(config)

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
	texture_instances! : DrawFrame, { texture : Draw.Texture, instances : List(Draw.TextureInstance) } => {}
	texture_instances! = |_frame, { texture, instances }| {
		if List.len(instances) == 0 {
			{}
		} else {
			Host.draw_texture_instances!({ texture, instances })
		}
	}

	## Project a texture onto a validated planar quad with exact homogeneous UV
	## interpolation. This remains one hosted call and preserves active shaders.
	##
	## Legal in `render!` only.
	projective_texture! : DrawFrame, Draw.ProjectiveTexture => {}
	projective_texture! = |_frame, config| Host.draw_texture_quad!({
		texture: config.texture,
		source: config.source,
		top_left: config.quad.top_left,
		bottom_left: config.quad.bottom_left,
		bottom_right: config.quad.bottom_right,
		top_right: config.quad.top_right,
		q_top_left: config.quad.q_top_left,
		q_bottom_left: config.quad.q_bottom_left,
		q_bottom_right: config.quad.q_bottom_right,
		q_top_right: config.quad.q_top_right,
		tint: config.tint,
	})

	## Scope offscreen rendering so BeginTextureMode/EndTextureMode stay paired.
	## Callback errors are returned only after the native target has been
	## restored.
	##
	## Legal in `render!` only.
	with_render_texture! : DrawFrame, Draw.RenderTexture, (DrawFrame => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])) => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])
	with_render_texture! = |frame, target, callback| {
		# closed error union to open error union. The scope is closed on every
		# path the callback can take, error included.
		match Host.draw_begin_render_texture!(target.for_host()) {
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
	with_shader! : DrawFrame, Shader(uniforms), (DrawFrame => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])) => Try(result, [ScopeLimit, ScopeUnavailable, ..errors])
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
	with_blend_mode! : DrawFrame, Draw.BlendMode, (DrawFrame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_blend_mode! = |frame, mode, callback| {
		# closed error union to open error union. The scope is closed on every
		# path the callback can take, error included. Every blend mode
		# belongs to the closed host transport type.
		match Host.draw_begin_blend!(mode) {
			Ok({}) => {
				result = callback(frame)
				Host.draw_end_blend!()
				result
			}
			Err(ScopeLimit) => Err(ScopeLimit)
			Err(ScopeUnavailable) => crash "Draw.Frame.with_blend_mode!: native host refused a supported blend mode"
		}
	}

	## Draw the callback in world space using this camera.
	##
	## Legal in `render!` only.
	with_camera! : DrawFrame, Draw.Camera2D, (DrawFrame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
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
			Err(ScopeUnavailable) => crash "Draw.Frame.with_camera!: native host could not open a 2D camera scope"
		}
	}

	## Draw the callback in 3D world space using a perspective camera. Depth
	## testing and depth writes are active until the callback returns.
	##
	## Legal in `render!` only.
	with_camera_3d! : DrawFrame, Draw.Camera3D, (DrawFrame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
	with_camera_3d! = |frame, camera, callback| {
		match Host.draw_begin_camera_3d!(camera) {
			Ok(_) => {
				result = callback(frame)
				Host.draw_end_camera_3d!()
				result
			}
			Err(ScopeLimit) => Err(ScopeLimit)
			Err(ScopeUnavailable) => crash "Draw.Frame.with_camera_3d!: native host could not open a 3D camera scope"
		}
	}

	## Restrict callback drawing to screen-space `bounds`, and close the scissor
	## however the callback ends, error included.
	##
	## `bounds` is in the same logical coordinates as every other drawing call,
	## so it is a rectangle on the surface rather than in framebuffer pixels.
	##
	## Legal in `render!` only.
	with_scissor! : DrawFrame, Math.Rect, (DrawFrame => Try(result, [ScopeLimit, ..errors])) => Try(result, [ScopeLimit, ..errors])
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
			Err(ScopeUnavailable) => crash "Draw.Frame.with_scissor!: native host could not open a scissor scope"
		}
	}

	## Draw text using an explicit font, spacing, color, and resolved top-left
	## origin. This performs no measurement or alignment pass.
	##
	## Legal in `render!` only.
	text! : DrawFrame, Draw.Text => {}
	text! = |_frame, config|
		Host.draw_text!({
			position: config.position,
			text: config.text,
			size: config.size,
			spacing: config.spacing,
			color: config.color,
			font: match config.font {
				BuiltIn => BuiltIn
				Loaded(font) => Loaded(font.handle)
			},
		})

	## Draw simple top-left aligned text with the built-in font.
	##
	## Legal in `render!` only.
	text_at! : DrawFrame, Draw.SimpleText => {}
	text_at! = |frame, config|
		frame.text!({
			position: config.position,
			text: config.text,
			size: config.size,
			spacing: Draw.default_spacing,
			color: config.color,
			font: BuiltIn,
		})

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
	read_size! : DrawFrame => Math.Size
	read_size! = |_frame| Host.draw_frame_size!()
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

	## Host-owned GPU texture, the same type `Assets` loads and generates.
	##
	## Named here as well so drawing code can keep a texture in its model
	## without importing `Assets`; `Draw.Texture`, `Assets.Texture` and the
	## platform's `Texture` are one type, not three.
	Texture : Assets.Texture

	## Axis-aligned rectangle used by drawing records.
	Rect : Math.Rect

	## Pure 2D camera settings.
	Camera2D : Camera.Camera2D

	## Pure perspective camera settings.
	Camera3D : Camera.Camera3D

	## Three-dimensional vector used by 3D drawing records.
	Vector3 : Math.Vec3

	## One vertex in an immediate textured triangle batch.
	TexturedVertex3D : { position : Vector3, uv : Math.Vec2, tint : Color.Rgba }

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
		center : Math.Vec2,
		radius : F32,
		style : ShapeStyle,
	}

	## Radial gradient from inner to outer color.
	CircleGradient : {
		center : Math.Vec2,
		radius : F32,
		color_inner : Color.Rgba,
		color_outer : Color.Rgba,
	}

	## Line segment and stroke.
	Line : {
		start : Math.Vec2,
		end : Math.Vec2,
		stroke : Stroke,
	}

	## Triangle vertices and style.
	Triangle : {
		a : Math.Vec2,
		b : Math.Vec2,
		c : Math.Vec2,
		style : ShapeStyle,
	}

	## A simple convex polygon. Points must be ordered around the boundary (clockwise
	## or counter-clockwise). Filled concave or self-intersecting polygons are not
	## supported; outlines accept any ordered point path.
	ConvexPolygon : {
		points : List(Math.Vec2),
		style : ShapeStyle,
	}

	## Positions already assembled into a triangle topology, all drawn in one color.
	## `points` is not a path: contour, winding, and hole handling belong to the
	## pure Roc tessellator that produced this list.
	TrianglePoints : {
		points : List(Math.Vec2),
		color : Color.Rgba,
	}

	## An ordered, open polyline. Each adjacent pair is drawn with `stroke`.
	LineStrip : {
		points : List(Math.Vec2),
		stroke : Stroke,
	}

	## A circular sector from `start_angle` to `end_angle`, measured in degrees.
	CircleSector : {
		center : Math.Vec2,
		radius : F32,
		start_angle : F32,
		end_angle : F32,
		segments : I32,
		style : ShapeStyle,
	}

	## An axis-aligned ellipse with independent horizontal and vertical radii.
	Ellipse : {
		center : Math.Vec2,
		radius_x : F32,
		radius_y : F32,
		style : ShapeStyle,
	}

	## An annular sector from `start_angle` to `end_angle`, measured in degrees.
	Ring : {
		center : Math.Vec2,
		inner_radius : F32,
		outer_radius : F32,
		start_angle : F32,
		end_angle : F32,
		segments : I32,
		style : ShapeStyle,
	}

	## Position, size, and color for the FPS counter.
	Fps : {
		position : Math.Vec2,
		size : F32,
		color : Color.Rgba,
	}

	## Fully configured text draw at a resolved top-left origin. Use `BuiltIn`
	## for the backend font or `Loaded(font)` for a live font handle.
	Text : {
		position : Math.Vec2,
		text : Str,
		size : F32,
		spacing : F32,
		color : Color.Rgba,
		font : [BuiltIn, Loaded(Font)],
	}

	## Built-in-font text with default spacing.
	SimpleText : {
		position : Math.Vec2,
		text : Str,
		size : F32,
		color : Color.Rgba,
	}

	## Font path, base pixel size, and the characters to bake beside printable
	## ASCII, as for `FontBytes`.
	LoadFont := {
		path : Files.RelativePath,
		size : I32,
		glyphs : Str ?? "",
	}

	## How to sample and place a texture. `At` places the origin at the given
	## position and sizes the destination from the source and scale. `Into`
	## gives the destination rectangle directly. Its size takes precedence over
	## scale. `Offset` is measured in destination units, like `Center`.
	TextureDraw := {
		texture : Assets.Texture,
		source : [WholeTexture, Region(Math.Rect)] ?? WholeTexture,
		placement : [At(Math.Vec2), Into(Math.Rect)] ?? At(Math.zero),
		scale : Math.Vec2 ?? { x: 1, y: 1 },
		origin : [TopLeft, Center, Offset(Math.Vec2)] ?? TopLeft,
		rotation : F32 ?? 0,
		tint : Color.Rgba ?? Color.white,
	}

	## One resolved instance of a batched texture draw. The batch supplies the
	## texture once and the host draws these rectangles in list order.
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
		texture = |target| target.for_host()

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

		## Unwrap a render target for a hosted effect.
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
	FontFormat : Host.DrawFontFormat

	## An authored font embedded with a compile-time file import, plus the pixel
	## size to rasterize its glyph atlas at. `size` is baked into the atlas, so
	## drawing at a much larger size scales that atlas up rather than
	## re-rasterizing; load the font again at the size you need instead.
	##
	## The atlas holds printable ASCII and each distinct character of `glyphs`,
	## such as `"°·é"`. Any other character, and one the font file lacks, draws
	## and measures as the fallback glyph. ASCII characters in `glyphs` add
	## nothing. Each code point is baked and drawn on its own, without shaping,
	## so write an accented letter in its precomposed form.
	FontBytes := { format : FontFormat, bytes : List(U8), size : I32, glyphs : Str ?? "" }

	## A rejected `glyphs` count, in distinct characters beyond ASCII, and the
	## maximum.
	GlyphCountError : { requested : U64, max : U64 }

	## The most distinct characters beyond ASCII that `glyphs` may hold. Each
	## baked glyph grows the atlas, which is rasterized synchronously, so this
	## bounds the memory and time one font load can take.
	max_font_glyphs : U64
	max_font_glyphs = 1024

	## Built-in blend equations with scoped application through `with_blend_mode!`.
	BlendMode : Host.DrawBlendMode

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
	filled_and_outlined : { fill : Color.Rgba, outline : Color.Rgba, thickness : F32 } -> ShapeStyle
	filled_and_outlined = |{ fill, outline, thickness }| { fill: Fill(fill), stroke: Draw.stroke(outline, thickness) }

	## Snapshot raylib's built-in font, metrics included.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	read_builtin_font! : () => Font
	read_builtin_font! = || Host.text_default_font!()

	## Default text glyph spacing in logical pixels.
	default_spacing : F32
	default_spacing = 1

	## Load a font relative to an explicit asset store.
	##
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks
	## the task; refused in `update!` and `render!`. The file is read off the
	## frame thread and rasterized when the bytes are back. To load a font from
	## `update!`, use `decode_font!` with bytes the app already holds. More
	## than `max_font_glyphs` characters beyond ASCII in `glyphs` returns
	## `GlyphsOutOfRange` before the file is read.
	load_store_font! : Assets.Store, LoadFont => Try(Font, [GlyphsOutOfRange(GlyphCountError), PathInvalid, NotFound, ReadFailed, FontLoadFailed, ResourceLimit])
	load_store_font! = |store, config| {
		glyph_count = extra_glyph_count(config.glyphs)
		if glyph_count > max_font_glyphs {
			return Err(GlyphsOutOfRange({ requested: glyph_count, max: max_font_glyphs }))
		}
		match Host.text_load_store_font!({ store: store.for_host(), path: config.path.to_str(), size: config.size, glyphs: config.glyphs }) {
			Ok(font) => Ok(font)
			Err(PathInvalid) => Err(PathInvalid)
			Err(NotFound) => Err(NotFound)
			Err(ReadFailed) => Err(ReadFailed)
			Err(FontLoadFailed) => Err(FontLoadFailed)
			Err(ResourceLimit) => Err(ResourceLimit)
		}
	}

	## Decode an authored, compile-time embedded font.
	##
	## The bytes are borrowed while raylib copies and decodes them, so no extra
	## Roc payload-sized buffer is created. Legal in `init!`, `update!`, and
	## tasks; refused in `render!`. More than `max_font_glyphs` characters
	## beyond ASCII in `glyphs` returns `GlyphsOutOfRange`.
	decode_font! : FontBytes => Try(Font, [GlyphsOutOfRange(GlyphCountError), FontLoadFailed, ResourceLimit])
	decode_font! = |config| {
		glyph_count = extra_glyph_count(config.glyphs)
		if glyph_count > max_font_glyphs {
			return Err(GlyphsOutOfRange({ requested: glyph_count, max: max_font_glyphs }))
		}
		match Host.text_load_font!({ format: config.format, bytes: config.bytes, size: config.size, glyphs: config.glyphs }) {
			Ok(font) => Ok(font)
			Err(FontLoadFailed) => Err(FontLoadFailed)
			Err(ResourceLimit) => Err(ResourceLimit)
		}
	}

}

## Count the distinct code points beyond ASCII. In UTF-8 each is a lead byte
## of 0xC0 or more followed by continuation bytes from 0x80 to 0xBF.
extra_glyph_count : Str -> U64
extra_glyph_count = |glyphs| {
	add = |seen, sequence| if (List.is_empty(sequence)) seen else seen.insert(sequence)
	start : { seen : Set(List(U8)), sequence : List(U8) }
	start = { seen: Set.empty(), sequence: [] }
	final = List.fold(
		Str.to_utf8(glyphs),
		start,
		|state, byte|
			if byte >= 0x80 and byte < 0xC0 {
				{ ..state, sequence: List.append(state.sequence, byte) }
			} else {
				{ seen: add(state.seen, state.sequence), sequence: if (byte >= 0xC0) [byte] else [] }
			},
	)
	add(final.seen, final.sequence).len()
}

## A font loads printable ASCII only unless `glyphs` is given.
expect {
	config : Draw.FontBytes
	config = { format: Ttf, bytes: [], size: 20 }
	config.glyphs == ""
}

## A store font loads printable ASCII only unless `glyphs` is given.
expect {
	config : Draw.LoadFont
	config = { path: Files.RelativePath.from_str("font.ttf") ?? crash "valid path", size: 20 }
	config.glyphs == ""
}

## ASCII, control characters included, adds no glyphs.
expect extra_glyph_count("abc ~\n\t") == 0

## Each character beyond ASCII counts once, whatever its encoded length.
expect extra_glyph_count("°·é中😀") == 5

## Repeats and the ASCII between them do not count.
expect extra_glyph_count("°a°·°\n·") == 2

## Characters that share a lead byte are told apart.
expect extra_glyph_count("éè") == 2

## Repeating one character any number of times counts once.
expect extra_glyph_count(Str.repeat("é", Draw.max_font_glyphs + 1)) == 1

texture_instance : Draw.TextureDraw -> TextureInstanceConfig
texture_instance = |props| {
	source = match props.source {
		WholeTexture => Math.rect(0, 0, props.texture.width, props.texture.height)
		Region(region) => region
	}
	dest = match props.placement {
		At(position) => Math.rect(position.x, position.y, source.width * props.scale.x, source.height * props.scale.y)
		Into(rect) => rect
	}
	origin = match props.origin {
		TopLeft => Math.zero
		Center => { x: dest.width * 0.5, y: dest.height * 0.5 }
		Offset(offset) => offset
	}
	{ source, dest, origin, rotation: props.rotation, tint: props.tint }
}

## Default texture drawing uses the entire texture at unit scale and top-left origin.
expect texture_instance({ texture: { ..Texture.stub, width: 10, height: 20 } }) == {
	source: Math.rect(0, 0, 10, 20),
	dest: Math.rect(0, 0, 10, 20),
	origin: Math.zero,
	rotation: 0,
	tint: Color.white,
}

## At sizes the destination from the region and scale, then centers its origin.
expect texture_instance({
	texture: Texture.stub,
	source: Region(Math.rect(2, 3, 4, 5)),
	placement: At({ x: 11, y: 13 }),
	scale: { x: 2, y: 3 },
	origin: Center,
	rotation: 90,
	tint: Color.red,
}) == {
	source: Math.rect(2, 3, 4, 5),
	dest: Math.rect(11, 13, 8, 15),
	origin: { x: 4, y: 7.5 },
	rotation: 90,
	tint: Color.red,
}

## Into uses the supplied destination and preserves flips and explicit origin.
expect texture_instance({
	texture: Texture.stub,
	source: Region(Math.rect(2, 3, 4, -5)),
	placement: Into(Math.rect(11, 13, 8, 15)),
	scale: { x: 2, y: 3 },
	origin: Offset({ x: 4, y: 6 }),
}) == {
	source: Math.rect(2, 3, 4, -5),
	dest: Math.rect(11, 13, 8, 15),
	origin: { x: 4, y: 6 },
	rotation: 0,
	tint: Color.white,
}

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

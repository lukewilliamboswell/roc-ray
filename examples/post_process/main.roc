## Draw a scene to a texture, then apply a shader that changes the finished
## image before it appears on screen.
##
## Press Escape to quit. This example shows drawing in stages, combining light
## additively, and changing a shader setting before using it.
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Assets
import rr.Color
import rr.Draw
import rr.Math
import rr.Shader
import rr.Text

## State kept between updates: the offscreen drawing target, typed shader,
## prepared labels, and elapsed animation time.
## These resources are created once and reused for every frame.
Model : {
	target : Draw.RenderTexture,
	shader : Shader({ time : F32 }),
	title : Text.Prepared,
	hint : Text.Prepared,
	seconds : F32,
}

program = { init!, update!, render! }

## The directory the shader is loaded from, relative to the directory you run
## the example from. The config declares it and `init!` opens it, so both read
## this one constant.
assets_dir = "assets"

init! : App.Init(Model, _)
init! = App.init(
	{
		title: "RocRay Post Process",
		size: { width: 800, height: 600 },
		permissions: [Directory({ path: assets_dir, mode: ReadOnly })],
	},
	|io| {
		# This source-tree example opens the asset directory it declared. A
		# packaged app opens `io.files().open_beside_executable!()`, which needs no
		# declaration.
		assets = Assets.open!(io.files().open_dir_read!(assets_dir)?, IgnoreManifest)?
		font = Draw.read_builtin_font!()
		target = Draw.RenderTexture.load!({ width: 800, height: 600 })?
		shader = Shader.load!(assets, Fragment("post_process.fs"), { time: 0 })?
		title = Text.Run.{ content: "offscreen + shader", font, size: 48 }.prepare!()?
		hint = Text.Run.{ content: "render texture -> additive blend -> fragment shader   (ESC quits)", font, size: 18 }.prepare!()?
		Ok({ target, shader, title, hint, seconds: 0 })
	},
)

## Nothing here waits, so there is no task to spawn and no message to fold in.
## The shader clock is the only state this example advances, and the input
## carries it, so `update!` reads it off the input and stores it. `render!`
## pairs that model value with the shader using pure `with_uniforms`; entering
## the scope uploads the complete record immediately before its draws.
Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io|
	Ok({ ..model, seconds: U64.to_f32(input.time.simulation_nanos) / 1_000_000_000 })

render! : Model, Draw.Frame => Try({}, [Exit(I64), ScopeLimit, ScopeUnavailable])
render! = |model, frame| {
	frame.with_render_texture!(
		model.target,
		|target_frame| {
			# `size!` follows the target, not the window: inside this scope it
			# is the 800x600 framebuffer these coordinates are relative to.
			offscreen = target_frame.read_size!()
			center = { x: offscreen.width * 0.5, y: offscreen.height * 0.62 }
			target_frame.rectangle_gradient_v!({ x: 0, y: 0, width: offscreen.width, height: offscreen.height, color_top: Color.from_hex_rgb(0x1a1140), color_bottom: Color.from_hex_rgb(0x060716) })
			model.title.draw!(target_frame, { position: { x: center.x, y: 96 }, color: Color.ray_white, align: { vertical: Middle, horizontal: Center } })
			model.hint.draw!(target_frame, { position: { x: center.x, y: 152 }, color: Color.from_hex_rgb(0x9d8fd0), align: { vertical: Middle, horizontal: Center } })
			target_frame.with_blend_mode!(
				Draw.additive_blend,
				|blend_frame| {
					# Three lobes on a shared orbit. Additive blending is what
					# turns their overlaps into the bright core in the middle.
					lobe!(blend_frame, { center, seconds: model.seconds, phase: 0, color: Color.from_hex_rgb(0x2f6bff) })
					lobe!(blend_frame, { center, seconds: model.seconds, phase: 2.0943952, color: Color.from_hex_rgb(0xff3366) })
					lobe!(blend_frame, { center, seconds: model.seconds, phase: 4.1887903, color: Color.from_hex_rgb(0x18d69b) })
					Ok({})
				},
			)?
			Ok({})
		},
	)?

	# Out here the same call answers for the window, which is what the offscreen
	# pass is being stretched across.
	window = frame.read_size!()
	target_draw : Draw.TextureDraw
	target_draw = {
		texture: model.target.texture(),
		source: Region(model.target.source()),
		placement: Into(Math.rect(0, 0, window.width, window.height)),
	}

	frame.clear!(Color.black)

	frame.with_shader!(
		model.shader.with_uniforms({ time: model.seconds }),
		|shader_frame| {
			shader_frame.texture!(target_draw)
			Ok({})
		},
	)?

	Ok({})
}

## One orbiting lobe, drawn as a soft radial gradient so the additive overlaps
## fall off smoothly instead of banding at a hard circle edge.
lobe! : Draw.Frame, { center : Math.Vec2, seconds : F32, phase : F32, color : Color.Rgba } => {}
lobe! = |frame, { center, seconds, phase, color }| {
	angle = seconds * 0.7 + phase
	pos = { x: center.x + 110 * F32.cos(angle), y: center.y + 70 * F32.sin(angle * 1.3) }
	frame.circle_gradient!({ center: pos, radius: 150, color_inner: Color.with_alpha(color, 170), color_outer: Color.with_alpha(color, 0) })
}

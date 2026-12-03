## Animate a fountain of 4,000 coloured sprites.
##
## Move the pointer to steer the fountain, hold Space for a wider spray, and
## press Escape to quit. Run with `--record-demo` to write
## `examples/gallery/particles.gif`.
## This example shows a frame-rate-independent particle update and drawing many
## copies of one texture in a single batch.
app [Model, program] {
	rr: platform "../../platform/main.roc",
}

import rr.App
import rr.Assets
import rr.Capture
import rr.Color
import rr.Draw
import rr.Math
import rr.Text
import rr.Trace

## State kept between updates: each particle's position and motion, the drawing
## instances made from those particles, the shared sprite and prepared label,
## and whether the deterministic recording mode is active.
Model : {
	sprite : Draw.Texture,
	particles : List(Particle),
	instances : List(Draw.TextureInstance),
	hud : Text.Prepared,
	mode : Mode,
}

## One particle. `seed` and `phase` are fixed per particle, so respawns are
## deterministic and the fountain looks the same on every run without needing a
## random source. Two independent values keep the launch angle uncorrelated from
## speed and lifetime, which is what stops the spray looking like a flower.
Particle := {
	pos : Math.Vec2,
	vel : Math.Vec2,
	life : F32,
	seed : F32,
	phase : F32,
	tint : Color.Rgba,
}.{

	## Advance this particle, respawning it at the emitter when its life ends.
	step : Particle, { emitter : Math.Vec2, spread : F32, dt : F32 } -> Particle
	step = |particle, { emitter, spread, dt }| {
		life = particle.life - dt
		if life > 0 {
			{
				..particle,
				pos: { x: particle.pos.x + particle.vel.x * dt, y: particle.pos.y + particle.vel.y * dt },
				vel: { x: particle.vel.x, y: particle.vel.y + 420 * dt },
				life,
			}
		} else {
			angle = particle.phase * 6.2831855
			speed = 90 + 150 * particle.seed
			{
				..particle,
				pos: emitter,
				vel: { x: F32.cos(angle) * speed * spread, y: F32.sin(angle) * speed - 210 },
				life: 1.1 + particle.seed * 1.7,
			}
		}
	}

	## Make the draw command used by the texture-instance batch.
	to_instance : Particle -> Draw.TextureInstance
	to_instance = |particle| {
		size = 3 + 6 * particle.seed
		{
			source: sprite_source,
			dest: Math.rect(particle.pos.x, particle.pos.y, size, size),
			origin: { x: size / 2, y: size / 2 },
			rotation: particle.life * 120,
			tint: particle.tint,
		}
	}
}

Msg : []

Mode := [Interactive, RecordingDemo].{
	is_eq : _
}

program = { init!, update!, render! }

particle_count = 4000.U64

## Recording mode. `--record-demo` hides the window, moves the fountain along
## `demo_emitter` instead of following the pointer, and writes a GIF for the
## README gallery into `examples/gallery/`. The recording stops itself after
## `demo_frames` frames, and `update!` exits when it has been written.
record_demo_flag = "--record-demo"

demo_frames = 125.U64

demo_recording : Capture.Recording
demo_recording =
	Capture.recording({
		path: "particles.gif",
		limit: Frames(demo_frames),
		scale: Quarter,
	}) ?? crash "particles: invalid fixed recording properties"

## Selects an interactive window or a hidden one that records the demo.
particles_config : List(Str) -> App.Config
particles_config = |args| {
	base : App.Config
	base = {
		title: "RocRay Particles",
		size: { width: 800, height: 600 },
		frame_pacing: Capped(120),
	}
	if (List.contains(args, record_demo_flag)) {
		..base,
		visibility: Hidden,
		output_dir: "examples/gallery",
	} else base
}

## Where the demo's fountain sits on a given cycle: a slow figure-of-eight
## across the top of the window.
demo_emitter : U64 -> Math.Vec2
demo_emitter = |cycle| {
	phase = U64.to_f32(cycle) * 0.055
	{ x: 400 + F32.sin(phase) * 170, y: 205 + F32.cos(phase * 0.7) * 45 }
}

sprite_source : Math.Rect
sprite_source = Math.rect(0, 0, 8, 8)

palette : U64 -> Color.Rgba
palette = |index|
	match index {
		0 => Color.from_hex_rgb(0xffd166)
		1 => Color.from_hex_rgb(0xef476f)
		2 => Color.from_hex_rgb(0x06d6a0)
		_ => Color.from_hex_rgb(0x118ab2)
	}

## Spread an index over 0..1 without a random source. The modulus is prime and
## the multiplier is coprime to it, so the map is injective for a particle count
## far below it: every particle gets its own value, and a different `salt` gives
## an independent one. `index % small` would instead collapse thousands of
## particles onto a handful of identical trajectories.
unit_hash : U64, U64 -> F32
unit_hash = |index, salt| U64.to_f32((index * (2_654_435_761 + salt * 40_503) + salt * 7919 + 1) % 65_521) / 65_521

initial_particles : List(Particle)
initial_particles = List.map_with_index(
	List.repeat({}, particle_count),
	|_unit, index| {
		seed = unit_hash(index, 0)
		{
			pos: Math.zero,
			vel: Math.zero,
			# Stagger the first respawn so the fountain fills instead of pulsing.
			life: seed * 2.8,
			seed: seed,
			phase: unit_hash(index, 1),
			tint: palette(index % 4),
		}
	},
)

## `PermissionDenied` is in the error list only because `Capture.Writer.start!`
## can return it; the `io` that `init!` receives always has permission to record.
init! : App.Init(Model, [AlreadyRecording, FontUnavailable, PermissionDenied, ResourceLimit, TextureGenerationFailed])
init! = App.init_for_args(
	particles_config,
	|io| {
		mode = if io.read_args!().contains(record_demo_flag) {
			io.capture().start!(demo_recording)?
			RecordingDemo
		} else {
			Interactive
		}

		sprite = Assets.generate_color_texture!({ width: 8, height: 8, color: Color.white })?
		font = Draw.read_builtin_font!()
		Ok({
			sprite: sprite,
			particles: initial_particles,
			instances: List.map(initial_particles, Particle.to_instance),
			hud: Text.Run.{ content: "4000 sprites, one draw call - Space widens the spray, ESC quits", font, size: 18 }.prepare!()?,
			mode,
		})
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	devices = input.devices
	# A long first cycle or a resize stall must not teleport the fountain.
	dt = Math.clamp(input.time.elapsed_seconds, { min: 0, max: 0.05 })
	spread = if (model.mode == RecordingDemo or devices.is_key_down(KeySpace)) 1.9 else 0.7
	pointer = Math.Vec2.{ x: devices.mouse.x, y: devices.mouse.y }
	emitter =
		if model.mode == RecordingDemo {
			demo_emitter(input.time.cycle_count)
		} else if pointer.x == 0 and pointer.y == 0 {
			{ x: I32.to_f32(input.window.size.width) / 2, y: I32.to_f32(input.window.size.height) / 3 }
		} else {
			pointer
		}

	step_zone = Trace.begin!("advance particles")
	particles = List.map(model.particles, |particle| particle.step({ emitter, spread, dt }))
	Trace.end!(step_zone)

	if model.mode == RecordingDemo {
		input.capture.exit_when_finished()?
	}

	instance_zone = Trace.begin!("prepare particle instances")
	instances = List.map(particles, Particle.to_instance)
	Trace.end!(instance_zone)
	Ok({ ..model, particles, instances })
}

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	frame.clear!(Color.from_hex_rgb(0x0d1425))
	frame.texture_instances!({ texture: model.sprite, instances: model.instances })
	model.hud.draw!(frame, { position: { x: 24, y: 24 }, color: Color.from_hex_rgb(0xa8b4cc) })

	Ok({})
}

## An expired particle returns to the emitter.
expect {
	particle : Particle
	particle = { pos: Math.zero, vel: Math.zero, life: 0.01, seed: 0.5, phase: 0.25, tint: Color.white }
	respawned = particle.step({ emitter: { x: 40, y: 60 }, spread: 1, dt: 0.02 })
	{ at: respawned.pos, has_life: respawned.life > 1 } == { at: Math.vec2(40, 60), has_life: Bool.True }
}

## A live particle moves and gains downward velocity.
expect {
	particle : Particle
	particle = { pos: { x: 10, y: 10 }, vel: { x: 100, y: 0 }, life: 1, seed: 0.5, phase: 0.25, tint: Color.white }
	moved = particle.step({ emitter: Math.zero, spread: 1, dt: 0.1 })
	{ position: moved.pos, vertical_speed: moved.vel.y } == { position: Math.vec2(20, 10), vertical_speed: 42 }
}

## A texture instance rotates around its center.
expect {
	particle : Particle
	particle = { pos: { x: 12, y: 34 }, vel: Math.zero, life: 0.5, seed: 0, phase: 0, tint: Color.white }
	instance = particle.to_instance()
	{ bounds: instance.dest, origin: instance.origin } == { bounds: Math.rect(12, 34, 3, 3), origin: Math.vec2(1.5, 1.5) }
}

## Neighbouring particles, the far end of the list, and the two salts all land
## on different values. That is what keeps 4000 sprites from collapsing onto a
## handful of shared trajectories.
expect {
	report = {
		adjacent: unit_hash(0, 0) != unit_hash(1, 0),
		next: unit_hash(1, 0) != unit_hash(2, 0),
		far: unit_hash(0, 0) != unit_hash(particle_count - 1, 0),
		salt: unit_hash(7, 0) != unit_hash(7, 1),
		second_salt: unit_hash(2000, 0) != unit_hash(2000, 1),
	}
	report == { adjacent: Bool.True, next: Bool.True, far: Bool.True, salt: Bool.True, second_salt: Bool.True }
}

## Every derived value stays inside the unit interval the trajectories assume.
expect List.all(
	List.map_with_index(List.repeat({}, particle_count), |_unit, index| unit_hash(index, 1)),
	|value| value >= 0 and value < 1,
)

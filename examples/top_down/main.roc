## Spark Run: collect every spark, avoid moving hazards, and reach the gate.
##
## Use WASD or Arrow keys to move, Space to dash or restart, and Escape to quit.
## Pass `--record-demo` to write `examples/gallery/top_down.gif`.
## With Roc nightly `nightly-2026-11-18-a520eed`, build with
## `roc build main.roc --specialize=yes` to avoid its unspecialized native
## lowering crash. The development backend and compilation cache stay enabled.
##
## File structure:
##
## - State (`Game.roc`): player, remaining sparks, score, lives, gate, and feedback
## - Controls (`main.roc`): movement, dash, restart, and repeatable demo route
## - Assets (`GameAssets.roc`): character and tile textures, font, sounds, and music
## - Level (`Level.roc`): Tiled map, spawn, exit, obstacles, hazards, and decorations
## - Gameplay (`Player.roc`, `Spark.roc`, `Hazard.roc`): movement, dash, collection, and damage bodies
## - Rendering (`Render.roc`): camera, arena layers, sprites, effects, HUD, and end states
## - Tests (`main.roc`): facing, collisions, collection, damage, escape, and dash events
app [Model, program] {
	rr: platform "../../platform/main.roc",
}

import rr.App
import rr.Capture
import rr.Color
import rr.Devices
import rr.Draw
import rr.Math
import rr.Tilemap
import Game
import GameAssets
import Hazard
import Level
import Player
import Render
import Spark

Mode : [Interactive, RecordingDemo({ frame : U64 })]

Model : { assets : GameAssets, level : Level, world : Game.World, mode : Mode }

Controls : Game.Controls

program = { init!, update!, render! }

collect_volume = 0.58.F32

hurt_volume = 0.55.F32

win_volume = 0.48.F32

lose_volume = 0.58.F32

gate_volume = 0.46.F32

dash_volume = 0.3.F32

sparkle_volume = 0.16.F32

music_won_volume = 0.08.F32

## Recording mode. `--record-demo` hides the window, plays the route in
## `demo_controls` instead of the keyboard, and writes a GIF for the README
## gallery into `examples/gallery/`. The recording stops itself after
## `demo_frames` frames, and `update!` exits when it has been written.
record_demo_flag = "--record-demo"

demo_frames = 150.U64

demo_recording : Capture.Recording
demo_recording =
	Capture.recording({
		path: "top_down.gif",
		limit: Frames(demo_frames),
		scale: Quarter,
	}) ?? crash "top_down: invalid fixed recording properties"

## Declares the one directory the game reads, then selects an interactive
## window or a hidden one that records the demo.
top_down_config : List(Str) -> App.Config
top_down_config = |args| {
	base : App.Config
	base = {
		title: "RocRay Spark Run",
		size: Render.window,
		frame_pacing: Capped(120),
		permissions: [Directory({ path: GameAssets.assets_dir, mode: ReadOnly })],
	}
	if (args.contains(record_demo_flag)) {
		..base,
		visibility: Hidden,
		output_dir: "examples/gallery",
	} else base
}

## Loads resources and level data before starting music and the first world.
init! : App.Init(Model, _)
init! = App.init_for_args(
	top_down_config,
	|io| {
		mode = mode_from_args(io.read_args!())
		match mode {
			Interactive => {}
			RecordingDemo(_) => io.capture().start!(demo_recording)?
		}

		assets = GameAssets.load!(io)?
		level = Level.load!(assets.store, assets.tiles)?
		assets.sounds.music.play!()
		Ok({ assets, level, world: Game.new(level), mode })
	},
)

## Converts two opposing keys into one signed movement axis.
axis : { negative : Bool, positive : Bool } -> F32
axis = |{ negative, positive }| if (negative) -1 else if (positive) 1 else 0

## Translates keyboard bindings into semantic Spark Run controls.
read_controls : Devices.Snapshot -> Controls
read_controls = |input| {
	left = input.is_key_down(KeyLeft) or input.is_key_down(KeyA)
	right = input.is_key_down(KeyRight) or input.is_key_down(KeyD)
	up = input.is_key_down(KeyUp) or input.is_key_down(KeyW)
	down = input.is_key_down(KeyDown) or input.is_key_down(KeyS)
	{
		move: { x: axis({ negative: left, positive: right }), y: axis({ negative: up, positive: down }) },
		dash_pressed: input.is_key_pressed(KeySpace),
		restart_pressed: input.is_key_pressed(KeySpace),
	}
}

## Produces the semantic controls for one frame of the gallery route.
demo_controls : U64 -> Controls
demo_controls = |frame| {
	move =
		if frame < 19 {
			{ x: 1, y: 1 }
		} else if frame < 38 {
			{ x: 0, y: -1 }
		} else if frame < 76 {
			{ x: 1, y: 0 }
		} else if frame < 108 {
			{ x: 1, y: 1 }
		} else {
			{ x: -1, y: 0 }
		}
	pressed = frame == 20 or frame == 43 or frame == 82 or frame == 116
	{ move, dash_pressed: pressed, restart_pressed: pressed }
}

## Converts a world x-coordinate into stereo pan across the level bounds.
pan_for_world_x : Level, F32 -> F32
pan_for_world_x = |level, x| Math.clamp((x - level.bounds.left()) / level.bounds.width * 2 - 1, { min: -1, max: 1 })

## Performs the audio or music effect requested by one pure gameplay event.
play_event! : Game.Event, { assets : GameAssets, level : Level, previous_world : Game.World, world : Game.World } => {}
play_event! = |event, { assets, level, previous_world, world }| {
	sounds = assets.sounds
	match event {
		DashStarted(pos) =>
			sounds.dash.play_with!({ volume: dash_volume, pan: pan_for_world_x(level, pos.x), pitch: 0.95 + U64.to_f32(previous_world.score) * 0.015 })
		SparkCollected(spark) => {
			sounds.collect.play_with!({ volume: collect_volume, pan: pan_for_world_x(level, spark.pos.x) })
			if world.score % 3 == 0 {
				sounds.sparkle.play_with!({ volume: sparkle_volume, pitch: 0.92 + U64.to_f32(world.score) * 0.045 })
			} else {
				{}
			}
		}
		GateOpened => sounds.gate.play_with!({ volume: gate_volume })
		Escaped => {
			sounds.music.set_volume!(music_won_volume)
			sounds.win.play_with!({ volume: win_volume })
		}
		Damaged(state) =>
			if state == GameOver {
				sounds.lose.play_with!({ volume: lose_volume })
			} else {
				sounds.hurt.play_with!({ volume: hurt_volume })
			}
		GameStarted => sounds.music.set_volume!(GameAssets.music_volume)
	}
}

## Selects the initial mode from the gallery option.
mode_from_args : List(Str) -> Mode
mode_from_args = |args| if (args.contains(record_demo_flag)) RecordingDemo({ frame: 0 }) else Interactive

## Reads interactive controls or advances to the next step in the gallery route.
controls_for_mode : Mode, Devices.Snapshot -> { controls : Controls, mode : Mode }
controls_for_mode = |mode, devices|
	match mode {
		Interactive => { controls: read_controls(devices), mode }
		RecordingDemo({ frame }) => { controls: demo_controls(frame), mode: RecordingDemo({ frame: frame + 1 }) }
	}

Msg : []

## Advances pure gameplay and performs its events. In recording mode it also
## exits once the recording is done. Escape needs no code here: the default exit key
## closes the window when it is pressed.
update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	{ controls, mode } = controls_for_mode(model.mode, input.devices)
	# Seconds since the previous cycle, clamped so a stall (dragging the
	# window, a breakpoint) cannot carry the player through a wall.
	dt = Math.clamp(input.time.elapsed_seconds, { min: 0, max: 0.25 })
	{ world, events } = Game.update(model.level, { world: model.world, controls, dt })
	for event in events {
		play_event!(event, { assets: model.assets, level: model.level, previous_world: model.world, world })
	}
	match mode {
		Interactive => {}
		RecordingDemo(_) => input.capture.exit_when_finished()?
	}
	Ok({ ..model, world, mode })
}

## Delegates the complete presentation frame to the rendering module.
render! : Model, Draw.Frame => Try({}, [Exit(I64), NonFiniteCamera, ScopeLimit, ZeroZoom])
render! = |model, frame| Render.draw!(frame, { assets: model.assets, level: model.level, world: model.world })

no_controls : Controls
no_controls = { move: { x: 0, y: 0 }, dash_pressed: Bool.False, restart_pressed: Bool.False }

test_level : Level
test_level = {
	tilemap: Tilemap.empty,
	spawn: { x: -560, y: -360 },
	exit_center: { x: 1185, y: 920 },
	exit_radius: 58,
	sparks: [Spark.{ id: 0, pos: { x: -430, y: -150 } }, Spark.{ id: 1, pos: { x: 100, y: 100 } }],
	spark_total: 2,
	obstacles: [],
	hazards: [Hazard.{ center: { x: -445, y: 165 }, span: 520, lane: Horizontal, offset: 0, radius: 30, color: Color.red }],
	decorations: [],
	bounds: Math.rect(-720, -520, 2176, 1664),
}

## The player collision circle uses the authored radius.
expect Player.new(test_level.spawn).circle().radius == Player.radius

## The player initially faces east, the positive x direction.
expect {
	player = Player.new(test_level.spawn)
	report = {
		faces_east: player.facing == East,
		direction_is_east: player.facing_direction() == { x: 1, y: 0 },
	}
	actual =
		\\faces east: ${Str.inspect(report.faces_east)}
		\\direction is east: ${Str.inspect(report.direction_is_east)}
	expected =
		\\faces east: True
		\\direction is east: True
	actual == expected
}

## Damage respawns the player at the level spawn.
expect Player.new({ x: 10, y: 20 }).damage_respawn(test_level.spawn).pos == test_level.spawn

## A horizontal hazard moves from the end of its lane to the center.
expect {
	hazard = Hazard.{ center: { x: 0, y: 0 }, span: 20, lane: Horizontal, offset: 0, radius: 5, color: Color.white }
	report = { at_start: hazard.pos(0) == { x: -10, y: 0 }, at_quarter: hazard.pos(0.25) == { x: 0, y: 0 } }
	actual =
		\\at start: ${Str.inspect(report.at_start)}
		\\at quarter: ${Str.inspect(report.at_quarter)}
	expected =
		\\at start: True
		\\at quarter: True
	actual == expected
}

## Touching a spark awards a point and emits that spark as a collection event.
expect {
	world = { ..Game.new(test_level), player: Player.new({ x: -430, y: -150 }) }
	outcome = Game.update(test_level, { world, controls: no_controls, dt: 0 })
	report = {
		score: outcome.world.score,
		collected: outcome.events == [SparkCollected(Spark.{ id: 0, pos: { x: -430, y: -150 } })],
	}
	actual =
		\\score: ${Str.inspect(report.score)}
		\\collected: ${Str.inspect(report.collected)}
	expected =
		\\score: 1
		\\collected: True
	actual == expected
}

## A hazard costs one life and reports damage with the resulting game state.
expect {
	world = { ..Game.new(test_level), player: Player.new({ x: -705, y: 165 }) }
	outcome = Game.update(test_level, { world, controls: no_controls, dt: 0 })
	report = { lives: outcome.world.lives, damaged: outcome.events == [Damaged(Playing)] }
	actual =
		\\lives: ${Str.inspect(report.lives)}
		\\damaged: ${Str.inspect(report.damaged)}
	expected =
		\\lives: 2
		\\damaged: True
	actual == expected
}

## A dash event names the position before the player moves.
expect {
	controls = { ..no_controls, move: { x: 1, y: 0 }, dash_pressed: Bool.True }
	outcome = Game.update(test_level, { world: Game.new(test_level), controls, dt: 0.01 })
	report = {
		dashing: outcome.world.player.is_dashing(),
		started_at_spawn: outcome.events == [DashStarted(test_level.spawn)],
	}
	actual =
		\\dashing: ${Str.inspect(report.dashing)}
		\\started at spawn: ${Str.inspect(report.started_at_spawn)}
	expected =
		\\dashing: True
		\\started at spawn: True
	actual == expected
}

## Dash, final collection, gate opening, and escape are ordered, and escape skips damage.
expect {
	exit_center = { x: -705, y: 165 }
	spark = Spark.{ id: 2, pos: exit_center }
	level = { ..test_level, spawn: exit_center, exit_center, sparks: [spark] }
	controls = { ..no_controls, dash_pressed: Bool.True }
	outcome = Game.update(level, { world: Game.new(level), controls, dt: 0 })
	report = {
		won: outcome.world.state == Won,
		lives: outcome.world.lives,
		events_in_order: outcome.events == [DashStarted(exit_center), SparkCollected(spark), GateOpened, Escaped],
	}
	actual =
		\\won: ${Str.inspect(report.won)}
		\\lives: ${Str.inspect(report.lives)}
		\\events in order: ${Str.inspect(report.events_in_order)}
	expected =
		\\won: True
		\\lives: 3
		\\events in order: True
	actual == expected
}

## The recording mode follows the gallery route and advances exactly one frame.
expect {
	step = controls_for_mode(RecordingDemo({ frame: 20 }), Devices.none)
	report = {
		dashes: step.controls.dash_pressed,
		frame_is_next: match step.mode {
			RecordingDemo({ frame }) => frame == 21
			Interactive => Bool.False
		},
	}
	actual =
		\\dashes: ${Str.inspect(report.dashes)}
		\\frame is next: ${Str.inspect(report.frame_is_next)}
	expected =
		\\dashes: True
		\\frame is next: True
	actual == expected
}

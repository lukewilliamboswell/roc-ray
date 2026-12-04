## Snake: grow by eating food without hitting the walls or your own body.
##
## Use Arrow keys or WASD to turn, Space to restart, and Escape to quit.
## File structure:
##
## - State (`Game.roc`): snake, food, score, fixed-step timing, and run state
## - Controls (`main.roc`): requested turn and restart
## - Assets (`GameAssets.roc`): sounds, font, and prepared interface text
## - App wiring (`main.roc`): reproducible random seed and event sounds
## - Rendering (`Render.roc`): board, HUD, snake, food, glow, and game over
## - Gameplay (`Snake.roc`, `Board.roc`): legal turns, growth, collisions, and food
## - Tests (`main.roc`, `Board.roc`, `Game.roc`): controls, turns, food placement, movement, eating, and crashes
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Audio
import rr.Devices
import rr.Draw
import rr.Math
import rr.Random
import Board
import GameAssets
import Game
import Render
import Snake

Model : { assets : GameAssets, world : Game.World, elapsed : F32 }

Controls : Game.Controls

program = { init!, update!, render! }

## Loads presentation assets and seeds the first reproducible Snake world.
init! : App.Init(Model, [DurationOutOfRange(Audio.DurationError), FontUnavailable, ResourceLimit, SoundGenerationFailed])
init! = App.init(
	{
		title: "RocRay Snake",
		size: Board.window,
		frame_pacing: Capped(120),
	},
	|io| {
		rng = Random.seed(U64.to_u32_wrap(io.read_entropy!()))
		Ok({ assets: GameAssets.load!()?, world: Game.new_world(rng), elapsed: 0 })
	},
)

## Translates keyboard bindings into a requested Snake turn and buttons.
read_controls : Devices.Snapshot -> Controls
read_controls = |devices| {
	requested_direction =
		if devices.is_key_pressed(KeyUp) or devices.is_key_pressed(KeyW) {
			Turn(Up)
		} else if devices.is_key_pressed(KeyDown) or devices.is_key_pressed(KeyS) {
			Turn(Down)
		} else if devices.is_key_pressed(KeyLeft) or devices.is_key_pressed(KeyA) {
			Turn(Left)
		} else if devices.is_key_pressed(KeyRight) or devices.is_key_pressed(KeyD) {
			Turn(Right)
		} else {
			KeepDirection
		}
	{ requested_direction, restart_pressed: devices.is_key_pressed(KeySpace) }
}

## Interprets one pure Snake event as its corresponding sound effect.
play_event! : GameAssets, Game.Event => {}
play_event! = |assets, event|
	match event {
		FoodEaten => assets.sounds.eat.play!()
		SnakeCrashed => assets.sounds.crash_sound.play!()
		GameStarted => assets.sounds.start.play!()
	}

Msg : []

## Advances pure rules and plays their events. Escape needs no code here:
## The default exit key ends the app when it is pressed.
update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	controls = read_controls(input.devices)
	# Seconds since the previous host cycle, clamped so a stall (dragging the
	# window, a breakpoint) cannot move the snake many cells in one jump.
	dt = Math.clamp(input.time.elapsed_seconds, { min: 0, max: 0.25 })
	{ world, events } = Game.update(model.world, { controls, dt })
	for event in events {
		play_event!(model.assets, event)
	}
	Ok({ ..model, world, elapsed: model.elapsed + dt })
}

## Delegates presentation of the retained world to the rendering module.
render! : Model, Draw.Frame => Try({}, [Exit(I64), ScopeLimit])
render! = |model, frame| Render.draw!(frame, { assets: model.assets, world: model.world, elapsed: model.elapsed })

## Pressing up requests a turn upward.
expect read_controls(Devices.none.with_key_pressed(KeyUp)).requested_direction == Turn(Up)

## The snake refuses a turn into its neck.
expect Snake.initial.request_turn(Left).pending_direction == Right

## The snake queues a perpendicular turn.
expect Snake.initial.request_turn(Up).pending_direction == Up

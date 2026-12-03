## Breakout: clear the brick wall before losing all three balls.
##
## Use A/D or Left/Right to move, Space to launch or restart, and Escape to
## quit. Pass `--record-demo` to write `examples/gallery/breakout.gif`.
## File structure:
##
## - State (`Game.roc`): ball, paddle, remaining bricks, score, lives, and match
## - Controls (`main.roc`): horizontal movement and launch/restart
## - Assets (`GameAssets.roc`): sounds, font, and prepared interface text
## - App wiring (`main.roc`): recording and event sounds
## - Rendering (`Render.roc`): cabinet, brick wall, HUD, bodies, and prompts
## - Gameplay (`Ball.roc`, `Paddle.roc`, `Bricks.roc`): motion and collisions
## - Tests (`main.roc`): key mapping, launch, wall bounce, and last life lost
app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Audio
import rr.Capture
import rr.Devices
import rr.Draw
import rr.Math
import GameAssets
import Ball
import Game
import Court
import Paddle
import Render

Mode : [Interactive, RecordingDemo({ frame : U64 })]

Model : {
	assets : GameAssets,
	world : Game.World,
	mode : Mode,
	elapsed : F32,
}

Controls : Game.Controls

program = { init!, update!, render! }

## Recording mode. `--record-demo` hides the window, plays the game from
## `demo_controls` instead of the keyboard, and writes a GIF for the README
## gallery into `examples/gallery/`. The recording stops itself after
## `demo_frames` frames, and `update!` exits when it has been written.
record_demo_flag = "--record-demo"

demo_frames = 150.U64

demo_recording : Capture.Recording
demo_recording =
	Capture.recording({
		path: "breakout.gif",
		limit: Frames(demo_frames),
	}) ?? crash "breakout: invalid fixed recording properties"

## Selects an interactive window or a hidden one that records the demo.
breakout_config : List(Str) -> App.Config
breakout_config = |args| {
	base : App.Config
	base = { title: "RocRay Breakout", size: Court.window, frame_pacing: Capped(120) }
	if (args.contains(record_demo_flag)) {
		..base,
		visibility: Hidden,
		output_dir: "examples/gallery",
	} else base
}

## Loads presentation assets and creates the first ready-to-launch world.
##
## `PermissionDenied` is in the error list only because `Capture.Writer.start!`
## can return it; the `io` that `init!` receives always has permission to record.
init! : App.Init(Model, [AlreadyRecording, DurationOutOfRange(Audio.DurationError), FontUnavailable, PermissionDenied, ResourceLimit, SoundGenerationFailed])
init! = App.init_for_args(
	breakout_config,
	|io| {
		mode = mode_from_args(io.read_args!())
		match mode {
			Interactive => {}
			RecordingDemo(_) => io.capture().start!(demo_recording)?
		}
		Ok({ assets: GameAssets.load!()?, world: Game.new_world(Paddle.initial), mode, elapsed: 0 })
	},
)

## Translates keyboard bindings into Breakout movement and button intentions.
read_controls : Devices.Snapshot -> Controls
read_controls = |devices| {
	left = devices.is_key_down(KeyLeft) or devices.is_key_down(KeyA)
	right = devices.is_key_down(KeyRight) or devices.is_key_down(KeyD)
	{
		move: if (left) Left else if (right) Right else Still,
		action_pressed: devices.is_key_pressed(KeySpace),
	}
}

## Converts demo ball tracking into the same semantic controls as a player.
demo_controls : Game.World -> Controls
demo_controls = |world| {
	paddle_center = world.paddle.rect().center().x
	delta = world.ball.pos.x - paddle_center
	{
		move: if (delta < -8) Left else if (delta > 8) Right else Still,
		action_pressed: match world.state {
			Playing => Bool.False
			_ => Bool.True
		},
	}
}

## Interprets one pure gameplay event as its corresponding sound effect.
play_event! : GameAssets, Game.Event => {}
play_event! = |assets, event|
	match event {
		GameStarted => assets.sounds.start.play!()
		WallHit => assets.sounds.wall.play!()
		PaddleHit => assets.sounds.paddle.play!()
		BrickHit(_) => assets.sounds.brick.play!()
		LifeLost(_) => assets.sounds.lose.play!()
		WallCleared => assets.sounds.start.play!()
	}

## Selects the initial mode from the gallery option.
mode_from_args : List(Str) -> Mode
mode_from_args = |args| if (args.contains(record_demo_flag)) RecordingDemo({ frame: 0 }) else Interactive

## Selects keyboard or demo controls and advances the recording frame count.
controls_for_mode : Mode, { world : Game.World, devices : Devices.Snapshot } -> { controls : Controls, mode : Mode }
controls_for_mode = |mode, { world, devices }|
	match mode {
		Interactive => { controls: read_controls(devices), mode }
		RecordingDemo({ frame }) => { controls: demo_controls(world), mode: RecordingDemo({ frame: frame + 1 }) }
	}

Msg : []

## Advances the world and plays its events. In recording mode it also exits
## once the recording is done. Escape needs no code here: the default exit key closes
## the window when it is pressed.
update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	# Seconds since the previous cycle, clamped so a stall (dragging the
	# window, a breakpoint) cannot carry the ball through a brick.
	dt = Math.clamp(input.time.elapsed_seconds, { min: 0, max: 0.25 })
	{ controls, mode } = controls_for_mode(model.mode, { world: model.world, devices: input.devices })
	{ world, events } = Game.update(model.world, { controls, dt })

	for event in events {
		play_event!(model.assets, event)
	}

	match mode {
		Interactive => {}
		RecordingDemo(_) => input.capture.exit_when_finished()?
	}
	Ok({ ..model, world, mode, elapsed: model.elapsed + dt })
}

## Delegates presentation of the retained world to the rendering module.
render! : Model, Draw.Frame => Try({}, [Exit(I64), ScopeLimit])
render! = |model, frame| {
	hint = match model.mode {
		Interactive => ShowHint
		RecordingDemo(_) => HideHint
	}
	Render.draw!(frame, { assets: model.assets, world: model.world, elapsed: model.elapsed, hint })
}

no_controls : Controls
no_controls = { move: Still, action_pressed: Bool.False }

## The left arrow requests leftward movement.
expect read_controls(Devices.none.with_key_down(KeyLeft)).move == Left

## Launch starts play and reports one game-start event.
expect {
	ready = Game.new_world(Paddle.initial)
	{ world, events } = Game.update(ready, { controls: { ..no_controls, action_pressed: Bool.True }, dt: 0 })
	actual =
		\\playing: ${Str.inspect(world.state == Playing)}
		\\game event: ${Str.inspect(events == [GameStarted])}
	expected =
		\\playing: True
		\\game event: True
	actual == expected
}

## A wall collision reverses the ball and reports a wall hit.
expect {
	playing = { ..Game.new_world(Paddle.initial), state: Playing }
	ball = { ..playing.ball, pos: { ..playing.ball.pos, x: Ball.radius }, velocity: { x: -100, y: -100 } }
	{ world, events } = Game.update({ ..playing, ball }, { controls: no_controls, dt: 0.1 })
	actual =
		\\ball moves right: ${Str.inspect(world.ball.velocity.x > 0)}
		\\wall event: ${Str.inspect(events == [WallHit])}
	expected =
		\\ball moves right: True
		\\wall event: True
	actual == expected
}

## Missing the ball on the last life ends the game and reports the lost life.
expect {
	playing = { ..Game.new_world(Paddle.initial), state: Playing, lives: 1 }
	ball = { ..playing.ball, pos: { ..playing.ball.pos, y: Court.height + Ball.radius + 2 } }
	{ world, events } = Game.update({ ..playing, ball }, { controls: no_controls, dt: 0 })
	actual =
		\\game over: ${Str.inspect(world.state == GameOver)}
		\\no lives: ${Str.inspect(world.lives == 0)}
		\\life lost event: ${Str.inspect(events == [LifeLost(GameOver)])}
	expected =
		\\game over: True
		\\no lives: True
		\\life lost event: True
	actual == expected
}

## The demo launches a ready ball and advances exactly one recording frame.
expect {
	step = controls_for_mode(RecordingDemo({ frame: 0 }), { world: Game.new_world(Paddle.initial), devices: Devices.none })
	frame = match step.mode {
		RecordingDemo(recording) => recording.frame
		Interactive => crash "The Breakout demo must stay in recording mode"
	}
	actual =
		\\launches: ${Str.inspect(step.controls.action_pressed)}
		\\frame: ${Str.inspect(frame)}
	expected =
		\\launches: True
		\\frame: 1
	actual == expected
}

## Pure Breakout state transitions and their significant gameplay events.
import rr.Math
import Ball
import Court
import Bricks
import Paddle

initial_lives = 3.U64

## `Game` is a namespace. `[]` is an empty tag union, so no `Game` value can
## ever exist; the type is here only so the block after it can hold the types
## and functions other modules use as `Game.World`, `Game.update`, and so on.
Game := [].{
	State := [Ready, Playing, Won, GameOver].{
		is_eq : _
	}

	Controls : {
		move : Paddle.Move,
		action_pressed : Bool,
	}

	World : {
		bricks : List(Bricks.Brick),
		paddle : Paddle,
		ball : Ball,
		score : U64,
		lives : U64,
		state : State,
	}

	Event := [GameStarted, WallHit, PaddleHit, BrickHit(Bricks.Brick), LifeLost(State), WallCleared].{
		is_eq : _
	}

	Outcome : { world : World, events : List(Event) }

	## Creates a ready-to-launch game around the paddle, with a fresh wall and three lives.
	new_world : Paddle -> World
	new_world = |paddle| {
		bricks: Bricks.fresh,
		paddle,
		ball: Ball.on(paddle.rect()),
		score: 0,
		lives: initial_lives,
		state: Ready,
	}

	## Advances the current match state and reports its significant occurrences.
	update : World, { controls : Controls, dt : F32 } -> Outcome
	update = |world, options|
		match world.state {
			Ready => update_ready(world, options)
			Playing => update_playing(world, options)
			Won => update_finished(world, options.controls)
			GameOver => update_finished(world, options.controls)
		}
}

## Respawns the ball above the paddle that will launch it.
respawn_ball : Game.World, Paddle -> Game.World
respawn_ball = |world, paddle| {
	..world,
	paddle,
	ball: Ball.on(paddle.rect()),
}

## Produces a single gameplay event only when its condition occurred.
event_when : Bool, Game.Event -> List(Game.Event)
event_when = |condition, event| if (condition) [event] else []

## Moves the waiting paddle and launches the attached ball on request.
update_ready : Game.World, { controls : Game.Controls, dt : F32 } -> Game.Outcome
update_ready = |world, { controls, dt }| {
	paddle = world.paddle.move({ direction: controls.move, dt })
	ready_world = respawn_ball(world, paddle)
	if (controls.action_pressed) { world: { ..ready_world, state: Playing }, events: [GameStarted] } else { world: ready_world, events: [] }
}

## Holds a finished match or replaces it with a fresh one on request.
update_finished : Game.World, Game.Controls -> Game.Outcome
update_finished = |world, controls|
	if (controls.action_pressed) { world: Game.new_world(Paddle.initial), events: [GameStarted] } else { world, events: [] }

## Moves the ball and resolves life, wall, paddle, and brick interactions.
update_playing : Game.World, { controls : Game.Controls, dt : F32 } -> Game.Outcome
update_playing = |world, { controls, dt }| {
	paddle = world.paddle.move({ direction: controls.move, dt })
	paddle_rect = paddle.rect()
	candidate_ball = world.ball.move(dt)
	lost_life = candidate_ball.pos.y - Ball.radius > Court.height

	if lost_life {
		next_lives = if (world.lives > 0) world.lives - 1 else 0
		next_state = if (world.lives <= 1) GameOver else Ready
		next_world = respawn_ball({ ..world, lives: next_lives, state: next_state }, paddle)
		{ world: next_world, events: [LifeLost(next_state)] }
	} else {
		hit_left = candidate_ball.pos.x - Ball.radius < 0
		hit_right = candidate_ball.pos.x + Ball.radius > Court.width
		hit_top = candidate_ball.pos.y - Ball.radius < Court.hud_line
		hit_wall = hit_left or hit_right or hit_top

		wall_ball : Ball
		wall_ball = Ball.{
			pos: {
				x: if (hit_left) Ball.radius else if (hit_right) Court.width - Ball.radius else candidate_ball.pos.x,
				y: if (hit_top) Court.hud_line + Ball.radius else candidate_ball.pos.y,
			},
			velocity: {
				x: if (hit_left or hit_right) world.ball.velocity.x * -1 else world.ball.velocity.x,
				y: if (hit_top) world.ball.velocity.y * -1 else world.ball.velocity.y,
			},
		}

		hit_paddle = wall_ball.velocity.y > 0 and wall_ball.circle().overlaps_rect(paddle_rect)
		paddle_ball = if (hit_paddle) paddle.bounce(wall_ball) else wall_ball

		hit_result = Bricks.find_hit(world.bricks, paddle_ball.circle())
		collision_events = event_when(hit_wall, WallHit).concat(event_when(hit_paddle, PaddleHit))

		match hit_result {
			Ok(hit_brick) => {
				remaining = Bricks.remove(world.bricks, hit_brick)
				cleared = remaining.is_empty()
				state = if (cleared) Won else Playing
				events = collision_events.concat([BrickHit(hit_brick)]).concat(event_when(cleared, WallCleared))
				{
					world: {
						..world,
						bricks: remaining,
						paddle,
						ball: { ..paddle_ball, velocity: { x: paddle_ball.velocity.x, y: paddle_ball.velocity.y * -1 } },
						score: world.score + Bricks.score,
						state,
					},
					events,
				}
			}
			Err(_) => { world: { ..world, paddle, ball: paddle_ball, state: Playing }, events: collision_events }
		}
	}
}

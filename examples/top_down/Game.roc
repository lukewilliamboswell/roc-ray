## Pure Spark Run world updates and their ordered gameplay events.
import rr.Math
import Level
import Player
import Spark

## `Game` is a namespace. `[]` is an empty tag union, so no `Game` value can
## ever exist; the type is here only so the block after it can hold the types
## and functions other modules use as `Game.World`, `Game.update`, and so on.
Game := [].{
	State := [Playing, Won, GameOver].{
		is_eq : _
	}
	Gate := [GateLocked, GateOpen].{
		is_eq : _

		## Reports whether every spark has unlocked the exit gate.
		is_open : Gate -> Bool
		is_open = |gate|
			match gate {
				GateLocked => Bool.False
				GateOpen => Bool.True
			}
	}
	Controls : { move : Math.Vec2, dash_pressed : Bool, restart_pressed : Bool }
	World : {
		player : Player,
		sparks : List(Spark),
		score : U64,
		lives : U64,
		phase : F32,
		shake : F32,
		flash : F32,
		burst_pos : Math.Vec2,
		burst_timer : F32,
		gate : Gate,
		gate_flash : F32,
		state : State,
	}
	Event := [DashStarted(Math.Vec2), SparkCollected(Spark), GateOpened, Escaped, Damaged(State), GameStarted].{
		is_eq : _
	}
	burst_duration = 0.36.F32

	## Creates a playing world from immutable level spawn data.
	new : Level -> World
	new = |level| {
		player: Player.new(level.spawn),
		sparks: level.sparks,
		score: 0,
		lives: 3,
		phase: 0,
		shake: 0,
		flash: 0,
		burst_pos: level.spawn,
		burst_timer: 0,
		gate: GateLocked,
		gate_flash: 0,
		state: Playing,
	}

	Outcome : { world : World, events : List(Event) }

	## Advances gameplay or restarts a finished run and returns ordered events.
	update : Level, { world : World, controls : Controls, dt : F32 } -> Outcome
	update = |level, { world, controls, dt }|
		match world.state {
			Playing => advance_world(level, { world, controls, dt })
			Won | GameOver => restart_if_requested(level, { world, controls })
		}
}

## Restarts a finished run when the semantic restart control is pressed.
restart_if_requested : Level, { world : Game.World, controls : Game.Controls } -> Game.Outcome
restart_if_requested = |level, { world, controls }|
	if (controls.restart_pressed) { world: Game.new(level), events: [GameStarted] } else { world, events: [] }

## Keeps a proposed player center inside the authored world bounds.
clamp_to_world : Level, Math.Vec2 -> Math.Vec2
clamp_to_world = |level, pos| {
	x: Math.clamp(pos.x, { min: level.bounds.left() + Player.radius, max: level.bounds.right() - Player.radius }),
	y: Math.clamp(pos.y, { min: level.bounds.top() + Player.radius, max: level.bounds.bottom() - Player.radius }),
}

## Reports whether a player circle touches an object or solid tile.
is_obstacle_hit : Level, Math.Circle -> Bool
is_obstacle_hit = |level, circle|
	level.obstacles.any(|obstacle| obstacle.is_hit_by(circle)) or level.tilemap.is_circle_touching_solid(circle)

## Moves the player at a chosen speed unless the destination is blocked.
move_player : Level, { position : Math.Vec2, direction : Math.Vec2, speed : F32, dt : F32 } -> Math.Vec2
move_player = |level, { position, direction, speed, dt }| {
	candidate = clamp_to_world(level, position.add(direction.normalize().scale(speed * dt)))
	if (is_obstacle_hit(level, Math.circle(candidate, Player.radius))) position else candidate
}

## Wraps the shared hazard phase into the unit interval.
wrap_unit : F32 -> F32
wrap_unit = |value| if (value >= 1) value - 1 else if (value < 0) value + 1 else value

## Counts a positive feedback timer down without crossing below zero.
tick_timer : F32, F32 -> F32
tick_timer = |timer, dt| if (timer <= dt) 0 else timer - dt

## Removes a touched spark, scores it, and opens the gate when it was last.
collect_spark : Game.World -> Game.Outcome
collect_spark = |world|
	match world.sparks.find_first(|spark| spark.is_hit_by(world.player.circle())) {
		Ok(spark) => {
			remaining = world.sparks.keep_if(|item| item.id != spark.id)
			next_gate = if (remaining.is_empty()) GateOpen else GateLocked
			gate_opened = next_gate == GateOpen and !(world.gate.is_open())
			{
				world: {
					..world,
					sparks: remaining,
					score: world.score + 1,
					shake: 0,
					flash: 0,
					burst_pos: spark.pos,
					burst_timer: Game.burst_duration,
					gate: next_gate,
					gate_flash: if (gate_opened) 1 else world.gate_flash,
					state: Playing,
				},
				events: if (gate_opened) [SparkCollected(spark), GateOpened] else [SparkCollected(spark)],
			}
		}
		Err(_) => { world, events: [] }
	}

## Applies hazard damage, respawn, lives, and game-over rules when vulnerable.
damage_if_needed : Level, Game.World -> Game.Outcome
damage_if_needed = |level, world| {
	if world.player.invulnerability <= 0 and level.hazards.any(|hazard| hazard.is_hit_by({ other: world.player.circle(), phase: world.phase })) {
		next_lives = if (world.lives > 0) world.lives - 1 else 0
		next_state = if (world.lives <= 1) GameOver else Playing
		{
			world: {
				..world,
				player: world.player.damage_respawn(level.spawn),
				lives: next_lives,
				shake: 10,
				flash: 0.28,
				burst_pos: world.player.pos,
				burst_timer: Game.burst_duration,
				state: next_state,
			},
			events: [Damaged(next_state)],
		}
	} else {
		{ world, events: [] }
	}
}

## Wins the run when the player touches the open exit.
escape_if_needed : Level, Game.World -> Game.Outcome
escape_if_needed = |level, world| {
	if world.gate.is_open() and world.player.circle().overlaps_circle(Math.circle(level.exit_center, level.exit_radius)) {
		{
			world: {
				..world,
				shake: 10,
				flash: 0,
				burst_pos: level.exit_center,
				burst_timer: Game.burst_duration,
				gate_flash: 1,
				state: Won,
			},
			events: [Escaped],
		}
	} else {
		{ world, events: [] }
	}
}

## Moves the player and advances shared hazard and feedback timing.
move_world : Level, { world : Game.World, controls : Game.Controls, dt : F32 } -> Game.Outcome
move_world = |level, { world, controls, dt }| {
	is_moving = controls.move.x != 0 or controls.move.y != 0
	dash = if (controls.dash_pressed and world.player.is_dash_ready()) Starting else if (world.player.is_dashing()) Continuing else Idle
	move_direction = if (dash != Idle and !is_moving) world.player.facing_direction() else controls.move
	speed = if (dash != Idle) Player.dash_speed else Player.speed
	position = move_player(level, { position: world.player.pos, direction: move_direction, speed, dt })
	player = world.player.step({ position, control_direction: controls.move, move_direction, dash, dt })
	hazard_speed = 0.15 + world.score.to_f32() * 0.012
	{
		world: {
			..world,
			player,
			phase: wrap_unit(world.phase + dt * hazard_speed),
			shake: Math.clamp(world.shake - dt * 36, { min: 0, max: 99 }),
			flash: tick_timer(world.flash, dt * 1.8),
			burst_timer: tick_timer(world.burst_timer, dt),
			gate_flash: tick_timer(world.gate_flash, dt * 1.15),
			state: Playing,
		},
		events: if (dash == Starting) [DashStarted(world.player.pos)] else [],
	}
}

## Applies each gameplay rule in event order. Escaping ends the step before damage.
advance_world : Level, { world : Game.World, controls : Game.Controls, dt : F32 } -> Game.Outcome
advance_world = |level, step| {
	moved = move_world(level, step)
	collected = collect_spark(moved.world)
	escaped = escape_if_needed(level, collected.world)
	damaged = if (escaped.world.state == Won) { world: escaped.world, events: [] } else damage_if_needed(level, escaped.world)
	{
		world: damaged.world,
		events: moved.events.concat(collected.events).concat(escaped.events).concat(damaged.events),
	}
}

## Pure Snake timing, state transitions, and gameplay events.
import rr.Random
import Board
import Snake

step_time = 0.115.F32

## `Game` is a namespace. `[]` is an empty tag union, so no `Game` value can
## ever exist; the type is here only so the block after it can hold the types
## and functions other modules use as `Game.World`, `Game.update`, and so on.
Game := [].{
	State := [Playing, GameOver].{
		is_eq : _
		encoder_for : _
		parser_for : _
	}
	RequestedDirection := [KeepDirection, Turn(Snake.Direction)].{
		is_eq : _
		encoder_for : _
		parser_for : _
	}
	Controls : { requested_direction : RequestedDirection, restart_pressed : Bool }
	World : { snake : Snake, food : Board.Cell, score : U64, accumulator : F32, state : State, rng : Random.State }
	Event := [FoodEaten, SnakeCrashed, GameStarted].{
		is_eq : _
		encoder_for : _
		parser_for : _
	}

	## Creates a playing world with a fresh snake and reproducibly placed food.
	new_world : Random.State -> World
	new_world = |rng| {
		spawned = Board.spawn_food(rng, Snake.initial.cells)
		{ snake: Snake.initial, food: spawned.cell, score: 0, accumulator: 0, state: Playing, rng: spawned.state }
	}

	## Creates the first world of a run from the entropy the run was given.
	start : U64 -> World
	start = |entropy| new_world(Random.seed(U64.to_u32_wrap(entropy)))

	Outcome : { world : World, events : List(Event) }

	## What one `update!` gives the rules: everything `update` decides from.
	Tick : { controls : Controls, dt : F32 }

	## What a world shows from outside, and the events of the update that
	## made it. `main.roc` records it after every update, and
	## `trace_model.roc` compares a recorded run against it.
	Seen : { state : State, score : U64, length : U64, head : Board.Cell, food : Board.Cell, events : List(Event) }

	seen : Outcome -> Seen
	seen = |{ world, events }| {
		state: world.state,
		score: world.score,
		length: world.snake.cells.len(),
		head: world.snake.head(),
		food: world.food,
		events,
	}

	## Advances the current Snake state and returns its ordered gameplay events.
	update : World, Tick -> Outcome
	update = |world, { controls, dt }|
		match world.state {
			Playing => update_playing(world, { controls, dt })
			GameOver => update_game_over(world, controls)
		}
}

## Applies a requested legal turn before the next simulation step.
apply_controls : Game.World, Game.Controls -> Game.World
apply_controls = |world, controls|
	match controls.requested_direction {
		KeepDirection => world
		Turn(direction) => { ..world, snake: world.snake.request_turn(direction) }
	}

## Moves the snake once and reports eating or crashing as gameplay events.
step_snake : Game.World -> Game.Outcome
step_snake = |world| {
	next = world.snake.next_head()
	ate = next == world.food
	crashed = !Board.is_inside(next) or world.snake.is_hitting_self({ next, growing: ate })
	if crashed {
		{ world: { ..world, accumulator: 0, state: GameOver }, events: [SnakeCrashed] }
	} else {
		snake = world.snake.advance({ next, growing: ate })
		if ate {
			spawned = Board.spawn_food(world.rng, snake.cells)
			{ world: { ..world, snake, food: spawned.cell, score: world.score + 1, rng: spawned.state }, events: [FoodEaten] }
		} else {
			{ world: { ..world, snake }, events: [] }
		}
	}
}

## Runs every fixed simulation step currently paid for by the accumulator.
advance_fixed_steps : Game.Outcome -> Game.Outcome
advance_fixed_steps = |{ world, events }| {
	if world.accumulator < step_time {
		{ world, events }
	} else {
		outcome = step_snake({ ..world, accumulator: world.accumulator - step_time })
		next = { ..outcome, events: events.concat(outcome.events) }
		match next.world.state {
			Playing => advance_fixed_steps(next)
			GameOver => next
		}
	}
}

## Advances playing rules by bounded elapsed time at a fixed movement rate.
update_playing : Game.World, { controls : Game.Controls, dt : F32 } -> Game.Outcome
update_playing = |world, { controls, dt }| {
	controlled = apply_controls(world, controls)
	advance_fixed_steps({ world: { ..controlled, accumulator: controlled.accumulator + dt }, events: [] })
}

## Holds a crashed world or starts a fresh run when restart is pressed.
update_game_over : Game.World, Game.Controls -> Game.Outcome
update_game_over = |world, controls|
	if (controls.restart_pressed) { world: Game.new_world(world.rng), events: [GameStarted] } else { world, events: [] }

no_controls : Game.Controls
no_controls = { requested_direction: KeepDirection, restart_pressed: Bool.False }

## An ordinary step moves the head and preserves length without an event.
expect {
	world = Game.new_world(Random.seed(1))
	{ world: next, events } = step_snake(world)
	actual =
		\\head advances: ${Str.inspect(next.snake.head() == { x: 13, y: 9 })}
		\\length remains three: ${Str.inspect(next.snake.cells.len() == 3)}
		\\no event: ${Str.inspect(events == [])}
	expected =
		\\head advances: True
		\\length remains three: True
		\\no event: True
	actual == expected
}

## Eating grows the snake, scores a point, and reports food eaten.
expect {
	world = { ..Game.new_world(Random.seed(1)), food: { x: 13, y: 9 } }
	{ world: next, events } = step_snake(world)
	actual =
		\\body grows: ${Str.inspect(next.snake.cells.len() == 4)}
		\\point scored: ${Str.inspect(next.score == 1)}
		\\food event: ${Str.inspect(events == [FoodEaten])}
	expected =
		\\body grows: True
		\\point scored: True
		\\food event: True
	actual == expected
}

## Entering the border ends the run and reports a crash.
expect {
	world = Game.new_world(Random.seed(1))
	snake : Snake
	snake = Snake.{ cells: [{ x: 24, y: 9 }], direction: world.snake.direction, pending_direction: world.snake.pending_direction }
	{ world: next, events } = step_snake({ ..world, snake })
	actual =
		\\game over: ${Str.inspect(next.state == GameOver)}
		\\crash event: ${Str.inspect(events == [SnakeCrashed])}
	expected =
		\\game over: True
		\\crash event: True
	actual == expected
}

## One update can advance two fixed steps.
expect {
	world = Game.new_world(Random.seed(1))
	{ world: next, .. } = Game.update(world, { controls: no_controls, dt: step_time * 2 })
	next.snake.head() == { x: 14, y: 9 }
}

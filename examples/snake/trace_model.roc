app [target] {
	star: platform "../../../roc-star/platform/main.roc",
	rr: "../../platform/pure.roc",
}

# A recorded Snake run, run again through the game's own rules.
#
#     roc test trace_model.roc
#     roc build --fuzz trace_model.roc --output=snake_trace
#     ./snake_trace validate CAPTURE.rrstats --query-file=queries/ticks.sql
#
# `main.roc` records what each `update!` gave `Game.update` and what the world
# looked like afterwards. This suite starts from the entropy the host recorded
# for the run, applies `Game.update` to each recorded tick, and requires the
# world it gets to look like the one the app recorded. The rules are about the
# game, and one is about what each `update!` cost.

import star.Fuzz
import star.Model
import Board
import Game
import Snake
import "recordings/eat_crash_restart.jsonl" as eat_crash_restart : List(U8)

## What a capture says happened: the entropy the host gave the run, the first
## world as the app saw it, then one tick for every `update!`.
Event : [
	Seeded(U64),
	Started(Game.Seen),
	Ticked({ tick : Game.Tick, seen : Game.Seen, update_ns : U64 }),
	Ended,
]

## The run so far. `world` is the app's own state, made by the app's own code.
State : [Unseeded, Seeded(Game.World), Playing({ world : Game.World, last : List(Game.Event) }), Over(Game.World)]

## The app's own `Game.update` is the machine's step.
advance : State, Event -> Try(State, Str)
advance = |state, event| match (state, event) {
	(Unseeded, Seeded(entropy)) => Ok(Seeded(Game.start(entropy)))
	(Seeded(world), Started(seen)) => same(Game.seen({ world, events: [] }), seen).map_ok(|_| Playing({ world, last: [] }))
	(Playing({ world, last: _ }), Ticked({ tick, seen, update_ns: _ })) => {
		outcome = Game.update(world, tick)
		same(Game.seen(outcome), seen).map_ok(|_| Playing({ world: outcome.world, last: outcome.events }))
	}
	(Playing({ world, last: _ }), Ended) => Ok(Over(world))
	(Unseeded, _) => Err("the run recorded this before its entropy")
	(Seeded(_), _) => Err("the run recorded this before its first world")
	(Playing(_), _) => Err("the run was seeded or started twice")
	(Over(_), _) => Err("the run has ended")
}

## The recorded world is the one the rules make from the recorded tick.
same : Game.Seen, Game.Seen -> Try({}, Str)
same = |computed, recorded| if (computed == recorded) Ok({}) else Err("Game.update gives ${Str.inspect(computed)}, and the app recorded ${Str.inspect(recorded)}")

world_of : State -> Try(Game.World, [NoWorld])
world_of = |state| match state {
	Unseeded => Err(NoWorld)
	Seeded(world) => Ok(world)
	Playing({ world, last: _ }) => Ok(world)
	Over(world) => Ok(world)
}

## True of a state with no world yet, and of a world that passes `check`.
holds : State, (Game.World -> Bool) -> Bool
holds = |state, check| match world_of(state) {
	Ok(world) => check(world)
	Err(NoWorld) => Bool.True
}

happened : State, Game.Event -> Bool
happened = |state, event| match state {
	Playing({ world: _, last }) => last.contains(event)
	_ => Bool.False
}

## One `update!` of a game that draws at 120 frames a second has 8.3 ms for
## everything. The rules are given a quarter of that.
update_budget_ns : U64
update_budget_ns = 2_000_000

rules : List(Model.Rule(State, Event, Bool))
rules = rules_within(update_budget_ns)

rules_within : U64 -> List(Model.Rule(State, Event, Bool))
rules_within = |budget_ns| [
	Model.always("the snake is on the board while the game is being played", |state| holds(state, |world| world.state == GameOver or world.snake.cells.all(Board.is_inside))),
	Model.always("the snake is three cells and one more for each point", |state| holds(state, |world| world.snake.cells.len() == 3 + world.score)),
	Model.always("the food is never under the snake", |state| holds(state, |world| !world.snake.cells.contains(world.food))),
	Model.always("the snake never overlaps itself", |state| holds(state, |world| distinct(world.snake.cells))),
	Model.step_always(
		"a finished game changes only when it is restarted",
		|{ before, event, after }| match (world_of(before), event, world_of(after)) {
			(Ok(was), Ticked({ tick, seen: _, update_ns: _ }), Ok(now)) => was.state == Playing or tick.controls.restart_pressed or (now.state == GameOver and now.score == was.score and now.food == was.food)
			_ => Bool.True
		},
	),
	Model.step_always(
		"one update moves the snake at most three cells",
		|{ before, event, after }| match (world_of(before), event, world_of(after)) {
			(Ok(was), Ticked({ tick, seen: _, update_ns: _ }), Ok(now)) => tick.controls.restart_pressed or was.state == GameOver or distance(was.snake.head(), now.snake.head()) <= 3
			_ => Bool.True
		},
	),
	Model.step_always(
		"an update fits its share of the frame",
		|{ before: _, event, after: _ }| match event {
			Ticked({ tick: _, seen: _, update_ns }) => update_ns <= budget_ns
			_ => Bool.True
		},
	),
	Model.sometimes("the snake eats", |state| happened(state, FoodEaten)),
	Model.sometimes("the snake crashes", |state| happened(state, SnakeCrashed)),
	Model.sometimes("a new game starts after a crash", |state| happened(state, GameStarted)),
]

distinct : List(Board.Cell) -> Bool
distinct = |cells| {
	var $seen = []
	for cell in cells {
		if $seen.contains(cell) {
			return Bool.False
		}
		$seen = $seen.append(cell)
	}
	Bool.True
}

distance : Board.Cell, Board.Cell -> I32
distance = |a, b| (a.x - b.x).abs() + (a.y - b.y).abs()

## A small world for a search: one seed, one simulation step a tick, every turn,
## and a restart once the game is over.
small_world : State -> List(Event)
small_world = |state| match state {
	Unseeded => [Seeded(7)]
	Seeded(world) => [Started(Game.seen({ world, events: [] }))]
	Playing({ world, last: _ }) => {
		turns : List(Game.RequestedDirection)
		turns = [KeepDirection, Turn(Up), Turn(Down), Turn(Left), Turn(Right)]
		ticks : List(Game.Tick)
		ticks = match world.state {
			Playing => turns.map(|requested_direction| { controls: { requested_direction, restart_pressed: Bool.False }, dt: 0.12 })
			GameOver => [{ controls: { requested_direction: KeepDirection, restart_pressed: Bool.True }, dt: 0.12 }]
		}
		ticks.map(|tick| Ticked({ tick, seen: Game.seen(Game.update(world, tick)), update_ns: 0 }))
	}
	Over(_) => []
}

machine : Model.Machine(State, Event)
machine = {
	init: Unseeded,
	enabled: small_world,
	step: |state, event| advance(state, event) ?? state,
	rules,
}

## Every game of up to eighteen updates from one seed: far enough for the
## snake to eat, to crash, and to start again. The search is bounded, because
## a game has no last state. The key is the state as text, which needs no
## hash from the game's types.
expect {
	report = Model.explore(machine, { depth: 20, key: |state| Str.inspect(state) })
	{ verdict: report.verdict, states: report.states, unreached: report.unreached } == { verdict: Holds(Bounded), states: 19543, unreached: [] }
}

## The columns `queries/ticks.sql` selects.
Row : { seq : U64, name : Str, payload : Str, update_ns : U64, lost : U64, payloads : Str }

## A capture's rows as events. Each `snake.tick` is followed by the
## `snake.world` of the same `update!`.
decode : List(U8) -> Try(List(Event), Str)
decode = |bytes| {
	rows : List(Row)
	rows = Model.json_lines(bytes)?
	Model.none_lost(rows, |row| row.lost)?
	first = rows.first().map_err(|_| "the capture has no Snake records")?
	if first.payloads != "full" {
		return Err("the capture was made with ${first.payloads} payloads, and this model needs full")
	}
	var $events = []
	var $pending = NoTick
	for row in rows {
		match (row.name, $pending) {
			("App.Io.read_entropy!", NoTick) => {
				entropy = U64.from_str(row.payload).map_err(|_| "row ${row.seq.to_str()}: the entropy is not a number: ${row.payload}")?
				$events = $events.append(Seeded(entropy))
			}
			("snake.started", NoTick) => {
				seen : Game.Seen
				seen = Model.json_text(row.payload).map_err(|problem| "row ${row.seq.to_str()}: ${problem}")?
				$events = $events.append(Started(seen))
			}
			("snake.tick", NoTick) => {
				tick : Game.Tick
				tick = Model.json_text(row.payload).map_err(|problem| "row ${row.seq.to_str()}: ${problem}")?
				$pending = Tick(tick)
			}
			("snake.world", Tick(tick)) => {
				seen : Game.Seen
				seen = Model.json_text(row.payload).map_err(|problem| "row ${row.seq.to_str()}: ${problem}")?
				$events = $events.append(Ticked({ tick, seen, update_ns: row.update_ns }))
				$pending = NoTick
			}
			("run.end", NoTick) => {
				if row.payload != "exit" {
					return Err("row ${row.seq.to_str()}: the run ended by ${row.payload}")
				}
				$events = $events.append(Ended)
			}
			(other, _) => {
				return Err("row ${row.seq.to_str()}: ${other} is out of place")
			}
		}
	}
	Ok($events)
}

checks = {
	allows: |state, event| advance(state, event).map_ok(|_| {}),
	finished: |state| match state {
		Over(_) => Bool.True
		_ => Bool.False
	},
}

verdict : List(U8) -> Try(Model.TraceVerdict(State, Event), Str)
verdict = |bytes| Ok(Model.check_trace(machine, checks, decode(bytes)?))

## A real headless run: the snake turns up, eats on its way to the wall and
## crashes into it, and the game restarts on Space.
expect verdict(eat_crash_restart).map_ok(|found| found.is_accepted()) == Ok(Bool.True)

## The same run said to start from other entropy: the first world the app
## recorded is not the one the rules make from that seed.
expect match decode(eat_crash_restart) {
	Ok(events) => match Model.check_trace(
		machine,
		checks,
		events.map(|event| match event {
			Seeded(entropy) => Seeded(entropy + 1)
			other => other
		}),
	) {
		Refused({ at: 1, event: _, state: _, why: _ }) => Bool.True
		_ => Bool.False
	}
	Err(_) => Bool.False
}

## The same run held to a microsecond an update: the cost rule names the first
## update that took longer, from the row that also carried what it decided.
expect match decode(eat_crash_restart) {
	Ok(events) => match Model.check_trace({ ..machine, rules: rules_within(1_000) }, checks, events) {
		Violated({ rule: "an update fits its share of the frame", at: 2, event: _, before: _, after: _ }) => Bool.True
		_ => Bool.False
	}
	Err(_) => Bool.False
}

target = Model.trace_target({
	name: "snake",
	machine,
	decode,
	allows: checks.allows,
	finished: checks.finished,
	examples: [Fuzz.saved({ name: "the snake eats, crashes, and starts again", revision: "1", bytes: eat_crash_restart })],
})

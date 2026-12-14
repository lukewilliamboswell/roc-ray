app [target] { star: platform "../../../roc-star/platform/main.roc" }

# The host's task lifecycle as a machine, searched in a small world and then
# used to check captures of real runs.
#
#     roc test task_lifecycle.roc
#     roc build --fuzz task_lifecycle.roc --output=task_lifecycle
#     ./task_lifecycle validate CAPTURE.rrstats --query-file=queries/task_lifecycle.sql
#
# `queries/task_lifecycle.sql` selects the rows of one capture, and each file
# under `recordings/` is one run as `validate` saved it. The rules are the
# invariants of `models/task_lifecycle.qnt`, stated over what a capture
# records at debug detail. `python3 scripts/check_traces.py` records the
# repository's own runs and checks each of them against this machine.

import star.Fuzz
import star.Model
import "recordings/tasks_message_delivered.recording" as message_delivered : List(U8)
import "recordings/tasks_cancelled_live.recording" as cancelled_live : List(U8)
import "recordings/tasks_messages_dropped.recording" as messages_dropped : List(U8)
import "recordings/tasks_cut_sleep_reported_success.recording" as cut_sleep_reported_success : List(U8)
import "recordings/tasks_queued_past_the_slots.recording" as queued_past_the_slots : List(U8)
import "recordings/tasks_command_cancelled.recording" as command_cancelled : List(U8)
import "recordings/tasks_live_close_button.recording" as live_close_button : List(U8)
import "recordings/tasks_crashed.recording" as crashed : List(U8)
import "recordings/tasks_killed.recording" as killed : List(U8)
import "recordings/tasks_standard_detail.recording" as standard_detail : List(U8)

## What the host records of its tasks, in the order it happened.
##
## A task is spawned, and queued when every slot is taken. The frame loop
## assigns queued tasks to free slots, oldest first. A task then starts, runs,
## parks in a waiting effect and resumes any number of times, and ends. Its
## message is staged for the next input and delivered inside that `update!`.
## Teardown cancels what is left, in the stage the task had reached. A run
## that crashes, or that the host gives up on, is `Stopped` where it stands:
## nothing is cancelled or joined, and nothing more is recorded.
##
## `Waited` is the end of one waiting effect called on a task, whichever
## effect it was. `TeardownBegan` says where in its cycle the frame loop
## stopped, because that decides what is left to cancel.
Event : [
	Spawned(U64),
	Queued(U64),
	Assigned(U64),
	Started(U64),
	RunBegan(U64),
	Parked(U64),
	Resumed(U64),
	Waited({ task : U64, effect : [Sleep, Other], outcome : WaitOutcome, asked_ms : U64, took_ns : U64 }),
	RunEnded(U64, [Finished, Cancelled]),
	Staged(U64),
	Delivered(U64),
	Dropped(U64),
	CancelledAt(U64, [Queued, Live, Finished]),
	TeardownBegan(Stop),
	SqliteInterrupted,
	ChildrenEnded,
	TasksJoined,
	Ended,
	Stopped,
]

## How a waiting effect ended. `Cancelled` is the effect's own report that the
## task it parked was being cancelled.
WaitOutcome : [Succeeded, Cancelled, Failed]

## Where the frame loop stopped, and whether the exit key stopped it.
##
## A cycle runs its tasks, stages their messages, and calls `update!`, which
## takes them. The loop stops `BetweenCycles` for a close request, a frame
## limit, an exit the app asked for, and for the exit key on a keyboard the
## window system delivers: raylib ends the loop for that key itself. It stops
## `BeforeUpdate` only for the exit key on a keyboard the host reads itself,
## which is a key script's or one the app set with `Keys.set_source!`: the
## host finds that key after the cycle's messages were staged. So a recording
## with dropped messages is one a script or a virtual keyboard drove.
Stop : { at : [Startup, BetweenCycles, BeforeUpdate, InUpdate, InRender], exit_key : Bool }

between_cycles : Stop
between_cycles = { at: BetweenCycles, exit_key: Bool.False }

before_update : Stop
before_update = { at: BeforeUpdate, exit_key: Bool.True }

## Where one task is. `Unplaced` is a task spawned and not yet queued or
## cancelled: the host does one of the two before anything else happens.
Phase : [Unplaced, Waiting, Ready, Starting, Running, Parked, Unwinding, Completed, Staged]

## Every task that is not yet delivered, dropped or cancelled, in the order
## spawned; the tasks whose messages wait, in the order they must move on; and
## how far teardown has come.
State : {
	open : List({ id : U64, phase : Phase }),
	newest : U64,
	completed : List(U64),
	staged : List(U64),
	teardown : Bool,
	sqlite_interrupted : Bool,
	children_ended : Bool,
	joined : Bool,
	ended : Bool,
}

start : State
start = {
	open: [],
	newest: 0,
	completed: [],
	staged: [],
	teardown: Bool.False,
	sqlite_interrupted: Bool.False,
	children_ended: Bool.False,
	joined: Bool.False,
	ended: Bool.False,
}

phase_of : State, U64 -> Try(Phase, [Unknown])
phase_of = |state, id| match state.open.find_first(|task| task.id == id) {
	Ok(task) => Ok(task.phase)
	Err(_) => Err(Unknown)
}

in_phase : State, Phase -> U64
in_phase = |state, phase| state.open.count_if(|task| task.phase == phase)

## The slots in use: every task assigned a stack that has not yet ended.
live : State -> U64
live = |state| state.open.count_if(|task| task.phase == Ready or task.phase == Starting or task.phase == Running or task.phase == Parked or task.phase == Unwinding)

## The host runs one task at a time, on the frame thread.
running : State -> U64
running = |state| state.open.count_if(|task| task.phase == Starting or task.phase == Running)

moved : State, U64, Phase -> State
moved = |state, id, phase| { ..state, open: state.open.map(|task| if (task.id == id) { id, phase } else task) }

gone : State, U64 -> State
gone = |state, id| { ..state, open: state.open.drop_if(|task| task.id == id) }

## A task moves from one of `from` to `to`, or the reason it may not.
step_phase : State, U64, List(Phase), Phase, Str -> Try(State, Str)
step_phase = |state, id, from, to, what| match phase_of(state, id) {
	Ok(phase) => if (from.contains(phase)) Ok(moved(state, id, to)) else Err("task ${id.to_str()} ${what} while ${Str.inspect(phase)}")
	Err(Unknown) => Err("task ${id.to_str()} ${what}, and no such task is open")
}

## Assign the `count` oldest waiting tasks to slots.
assigned : State, U64 -> State
assigned = |state, count| {
	var $left = count
	var $open = []
	for task in state.open {
		if task.phase == Waiting and $left > 0 {
			$left = $left - 1
			$open = $open.append({ id: task.id, phase: Ready })
		} else {
			$open = $open.append(task)
		}
	}
	{ ..state, open: $open }
}

## The state after `event`, or why the event may not happen in this state.
## It decides what one task may do next. What holds across tasks, and what a
## record's own numbers must show, is left to the rules.
advance : U64 -> (State, Event -> Try(State, Str))
advance = |limit| |state, event| {
	if state.ended {
		return Err("the run has ended")
	}
	match event {
		Spawned(id) =>
			if state.joined {
				Err("task ${id.to_str()} was spawned after the tasks were joined")
			} else if id != state.newest + 1 {
				Err("task ${id.to_str()} was spawned where task ${(state.newest + 1).to_str()} was due")
			} else {
				# With every slot taken, or with older tasks still waiting,
				# the host queues the task. During teardown it cancels it.
				placed = if (state.teardown or live(state) >= limit or in_phase(state, Waiting) > 0) Unplaced else Ready
				Ok({ ..state, newest: id, open: state.open.append({ id, phase: placed }) })
			}

		Queued(id) => if (state.teardown) Err("task ${id.to_str()} was queued during teardown") else step_phase(state, id, [Unplaced], Waiting, "was queued")
		Assigned(count) =>
			if state.teardown {
				# Teardown reports the queue slots of the tasks it cancelled.
				if (in_phase(state, Waiting) == 0) Ok(state) else Err("the queue was released with ${in_phase(state, Waiting).to_str()} task(s) still waiting")
			} else if count > in_phase(state, Waiting) {
				Err("${count.to_str()} task(s) left the queue, and ${in_phase(state, Waiting).to_str()} were waiting")
			} else {
				Ok(assigned(state, count))
			}

		Started(id) => if (state.teardown) Err("task ${id.to_str()} started during teardown") else step_phase(state, id, [Ready], Starting, "started")
		RunBegan(id) => step_phase(state, id, [Starting], Running, "began to run")
		Parked(id) => match phase_of(state, id) {
			Ok(Unwinding) => Ok(state)
			_ => step_phase(state, id, [Running], Parked, "parked")
		}

		Resumed(id) => match phase_of(state, id) {
			Ok(Unwinding) => Ok(state)
			_ => step_phase(state, id, [Parked], Running, "resumed")
		}

		Waited(wait) => match phase_of(state, wait.task) {
			Ok(Running) => Ok(state)
			Ok(Unwinding) => Ok(state)
			Ok(phase) => Err("a wait ended on task ${wait.task.to_str()} while ${Str.inspect(phase)}")
			Err(Unknown) => Err("a wait ended on task ${wait.task.to_str()}, and no such task is open")
		}

		RunEnded(id, Finished) => step_phase(state, id, [Running], Completed, "finished").map_ok(|next| { ..next, completed: next.completed.append(id) })
		RunEnded(id, Cancelled) => step_phase(state, id, [Unwinding], Unwinding, "ended cancelled").map_ok(|next| gone(next, id))
		Staged(id) => step_phase(state, id, [Completed], Staged, "was staged").map_ok(|next| { ..next, completed: next.completed.drop_if(|other| other == id), staged: next.staged.append(id) })
		Delivered(id) => step_phase(state, id, [Staged], Staged, "was delivered").map_ok(|next| { ..gone(next, id), staged: next.staged.drop_if(|other| other == id) })
		Dropped(id) =>
			if state.teardown {
				step_phase(state, id, [Staged], Staged, "was dropped").map_ok(|next| { ..gone(next, id), staged: next.staged.drop_if(|other| other == id) })
			} else {
				Err("task ${id.to_str()}'s message was dropped while the app was running")
			}

		CancelledAt(id, Queued) => step_phase(state, id, [Unplaced, Waiting, Ready], Ready, "was cancelled as queued").map_ok(|next| gone(next, id))
		CancelledAt(id, Live) => step_phase(state, id, [Parked], Unwinding, "was cancelled as live")
		CancelledAt(id, Finished) => step_phase(state, id, [Completed], Completed, "was cancelled as finished").map_ok(|next| { ..gone(next, id), completed: next.completed.drop_if(|other| other == id) })
		TeardownBegan(_) => if (state.teardown) Err("teardown began twice") else if (running(state) > 0) Err("teardown began while a task was running") else Ok({ ..state, teardown: Bool.True })
		SqliteInterrupted => Ok({ ..state, teardown: Bool.True, sqlite_interrupted: Bool.True })
		ChildrenEnded => Ok({ ..state, teardown: Bool.True, children_ended: Bool.True })
		TasksJoined => if (state.open.is_empty()) Ok({ ..state, teardown: Bool.True, joined: Bool.True }) else Err("the tasks were joined with ${Str.inspect(state.open)} still open")
		Ended => if (state.joined) Ok({ ..state, ended: Bool.True }) else Err("the run ended before the tasks were joined")
		Stopped => if (state.teardown) Err("the run stopped on a crash or an error after teardown began") else Ok({ ..state, ended: Bool.True })
	}
}

## No task spawned before `id` is still waiting to start.
oldest_unstarted : State, U64 -> Bool
oldest_unstarted = |state, id| !state.open.any(|task| task.id < id and (task.phase == Unplaced or task.phase == Waiting or task.phase == Ready))

## The invariants of `models/task_lifecycle.qnt` that a capture can show,
## three about the waiting effects, whose rows carry both an outcome and a
## cost, and two about where the frame loop may stop with messages staged.
rules : U64 -> List(Model.Rule(State, Event, Bool))
rules = |limit| [
	Model.always("live tasks never exceed the slots", |state| live(state) <= limit),
	Model.always("one task runs at a time", |state| running(state) <= 1),
	Model.always("one task unwinds at a time", |state| in_phase(state, Unwinding) <= 1),
	Model.step_always(
		"tasks start in the order they were spawned",
		|{ before, event, after: _ }| match event {
			Started(id) => oldest_unstarted(before, id)
			_ => Bool.True
		},
	),
	Model.step_always(
		"a task is queued only when no slot is free",
		|{ before, event, after: _ }| match event {
			Queued(_) => live(before) == limit or in_phase(before, Waiting) > 0
			_ => Bool.True
		},
	),
	Model.step_always(
		"tasks are assigned to free slots only",
		|{ before: _, event, after }| match event {
			Assigned(_) => live(after) <= limit
			_ => Bool.True
		},
	),
	Model.step_always(
		"messages are staged in the order their tasks finished",
		|{ before, event, after: _ }| match event {
			Staged(id) => before.completed.first() == Ok(id)
			_ => Bool.True
		},
	),
	Model.step_always(
		"messages are delivered in the order they were staged",
		|{ before, event, after: _ }| match event {
			Delivered(id) => before.staged.first() == Ok(id)
			_ => Bool.True
		},
	),
	Model.step_always(
		"no message is delivered once teardown has begun",
		|{ before, event, after: _ }| match event {
			Delivered(_) => !before.teardown
			_ => Bool.True
		},
	),
	Model.step_always(
		"nothing is cancelled before SQLite is interrupted and children are ended",
		|{ before, event, after: _ }| match event {
			CancelledAt(_, _) => before.sqlite_interrupted and before.children_ended
			_ => Bool.True
		},
	),
	Model.step_always(
		"children are ended after SQLite is interrupted",
		|{ before, event, after: _ }| match event {
			ChildrenEnded => before.sqlite_interrupted
			_ => Bool.True
		},
	),
	Model.step_always(
		"live tasks are cancelled after every task that never started",
		|{ before, event, after: _ }| match event {
			CancelledAt(_, Live) => in_phase(before, Waiting) == 0 and in_phase(before, Ready) == 0
			_ => Bool.True
		},
	),
	# `asked_ms` is the `millis` the app gave `Task.sleep!`, which is a value:
	# a recording that kept no values (a run its user drove, by default) has
	# zero here, and this rule then says nothing about it.
	Model.step_always(
		"a sleep that succeeds lasts as long as it was asked to",
		|{ before: _, event, after: _ }| match event {
			Waited({ task: _, effect: Sleep, outcome: Succeeded, asked_ms, took_ns }) => took_ns >= asked_ms * 1_000_000
			_ => Bool.True
		},
	),
	Model.step_always(
		"a wait reports cancelled only for a task being cancelled",
		|{ before, event, after: _ }| match event {
			Waited({ task, effect: _, outcome: Cancelled, asked_ms: _, took_ns: _ }) => phase_of(before, task) == Ok(Unwinding)
			_ => Bool.True
		},
	),
	Model.step_always(
		"a wait that ends for a task being cancelled reports cancelled",
		|{ before, event, after: _ }| match event {
			Waited({ task, effect: _, outcome, asked_ms: _, took_ns: _ }) => outcome == Cancelled or phase_of(before, task) != Ok(Unwinding)
			_ => Bool.True
		},
	),
	Model.step_always(
		"messages are still staged at teardown only when the loop stopped before update!",
		|{ before, event, after: _ }| match event {
			TeardownBegan(stop) => stop.at == BeforeUpdate or before.staged.is_empty()
			_ => Bool.True
		},
	),
	Model.step_always(
		"the loop stops before update! only for the exit key",
		|{ before: _, event, after: _ }| match event {
			TeardownBegan(stop) => stop.at != BeforeUpdate or stop.exit_key
			_ => Bool.True
		},
	),
	Model.sometimes("every slot is in use", |state| live(state) == limit),
	Model.sometimes("a task waits for a slot", |state| in_phase(state, Waiting) > 0),
	Model.step_sometimes(
		"a message is delivered",
		|{ before: _, event, after: _ }| match event {
			Delivered(_) => Bool.True
			_ => Bool.False
		},
	),
	Model.step_sometimes(
		"a live task is cancelled",
		|{ before: _, event, after: _ }| match event {
			CancelledAt(_, Live) => Bool.True
			_ => Bool.False
		},
	),
	Model.step_sometimes(
		"a finished task's message never reaches the app",
		|{ before: _, event, after: _ }| match event {
			Dropped(_) => Bool.True
			CancelledAt(_, Finished) => Bool.True
			_ => Bool.False
		},
	),
	Model.step_sometimes("the run ends with every task accounted for", |{ before: _, event, after }| event == Ended and after.ended),
]

## What the host can do next in a world of `tasks` tasks: the scheduler as
## `src/tasks.zig` implements it. The search checks this against the rules.
host_moves : U64, U64 -> (State -> List(Event))
host_moves = |limit, tasks| |state| {
	step = advance(limit)
	idle = running(state) == 0
	unplaced = state.open.keep_if(|task| task.phase == Unplaced)
	starting = state.open.keep_if(|task| task.phase == Starting)
	unwinding = in_phase(state, Unwinding) > 0
	candidates : List(Event)
	candidates =
		if !unplaced.is_empty() {
			# Spawning queues or cancels the new task before it returns.
			unplaced.map(|task| if (state.teardown) CancelledAt(task.id, Queued) else Queued(task.id))
		} else if !starting.is_empty() {
			starting.map(|task| RunBegan(task.id))
		} else if !state.teardown {
			var $events = []
			if state.newest < tasks {
				$events = $events.append(Spawned(state.newest + 1))
			}
			for task in state.open {
				match task.phase {
					Running => {
						$events = $events.concat([Parked(task.id), RunEnded(task.id, Finished), Waited({ task: task.id, effect: Sleep, outcome: Succeeded, asked_ms: 1, took_ns: 1_000_000 })])
					}
					Parked => {
						if idle {
							$events = $events.append(Resumed(task.id))
						}
					}
					Ready => {
						if idle and oldest_unstarted(state, task.id) {
							$events = $events.append(Started(task.id))
						}
					}
					_ => {}
				}
			}
			if idle {
				free = limit - live(state)
				waiting = in_phase(state, Waiting)
				if free > 0 and waiting > 0 {
					$events = $events.append(Assigned(if (waiting < free) waiting else free))
				}
				match state.completed.first() {
					Ok(id) => {
						$events = $events.append(Staged(id))
					}
					Err(_) => {}
				}
				match state.staged.first() {
					Ok(id) => {
						$events = $events.append(Delivered(id))
					}
					Err(_) => {}
				}
				# With messages staged, only the exit key found before
				# `update!` stops the loop. Every other stop is between cycles,
				# after `update!` took them.
				$events = $events.append(if (state.staged.is_empty()) TeardownBegan(between_cycles) else TeardownBegan(before_update))
			}
			$events
		} else if !state.sqlite_interrupted {
			# The staging buffer is released first, then workers are stopped.
			match state.staged.first() {
				Ok(id) => [Dropped(id)]
				Err(_) => [SqliteInterrupted]
			}
		} else if !state.children_ended {
			[ChildrenEnded]
		} else if unwinding {
			# The cancelled task runs to its end, and may wait and spawn as it
			# goes. Every wait it makes comes back cancelled.
			var $events = if (state.newest < tasks) [Spawned(state.newest + 1)] else []
			for task in state.open {
				if task.phase == Unwinding {
					$events = $events.concat([RunEnded(task.id, Cancelled), Waited({ task: task.id, effect: Sleep, outcome: Cancelled, asked_ms: 1, took_ns: 0 }), Waited({ task: task.id, effect: Other, outcome: Cancelled, asked_ms: 0, took_ns: 0 })])
				}
			}
			$events
		} else {
			match state.open.find_first(|task| task.phase == Waiting) {
				Ok(task) => [CancelledAt(task.id, Queued)]
				Err(_) => match state.open.find_first(|task| task.phase == Ready) {
					Ok(task) => [CancelledAt(task.id, Queued)]
					Err(_) => match state.open.find_first(|task| task.phase == Parked) {
						Ok(task) => [CancelledAt(task.id, Live)]
						Err(_) => match state.completed.first() {
							Ok(id) => [CancelledAt(id, Finished)]
							Err(_) => if (state.joined) [Ended] else [TasksJoined]
						}
					}
				}
			}
		}
	candidates.keep_if(|event| step(state, event).is_ok())
}

machine_of : U64, U64 -> Model.Machine(State, Event)
machine_of = |limit, tasks| {
	init: start,
	enabled: host_moves(limit, tasks),
	step: |state, event| advance(limit)(state, event) ?? state,
	rules: rules(limit),
}

## Every run of a host with two slots and three tasks, and of one with a
## single slot, where every later task waits.
expect Model.check(machine_of(2, 3), { depth: 60 }) == { verdict: Holds(Exhausted), states: 558, depth: 20 }

expect Model.check(machine_of(1, 3), { depth: 60 }) == { verdict: Holds(Exhausted), states: 283, depth: 20 }

## A scheduler that starts any ready task, where the host starts the oldest:
## the search names the rule it breaks, so the rule is not empty.
careless : Model.Machine(State, Event)
careless = {
	..machine_of(2, 3),
	enabled: |state| host_moves(2, 3)(state).concat(
		if (running(state) == 0 and !state.teardown) state.open.keep_if(|task| task.phase == Ready).map(|task| Started(task.id)) else [],
	),
}

expect Model.check(careless, { depth: 60 }).verdict == Violated({ rule: "tasks start in the order they were spawned", trace: [Spawned(1), Spawned(2), Started(2)] })

## The host itself: `max_live_tasks` in `src/tasks.zig`.
host_slots : U64
host_slots = 32

machine : Model.Machine(State, Event)
machine = machine_of(host_slots, 3)

## The columns `queries/task_lifecycle.sql` selects. Each is NULL on the
## records that do not carry it: `subject` on the teardown records and the
## end of the run, `task` on everything but the end of a waiting effect, and
## `amount` on a sleep whose recording kept no values.
Row : {
	seq : U64,
	phase : Str,
	name : Str,
	subject : Try(U64, [Null]),
	detail : Try(Str, [Null]),
	reason : Try(Str, [Null]),
	task : Try(U64, [Null]),
	dur_ns : Try(U64, [Null]),
	amount : Try(U64, [Null]),
}

## A capture's rows as events.
decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Event), Str)
decode = |{ meta: _, rows }| Model.map_rows(rows, event_of)

event_of : Row -> Try(Event, Str)
event_of = |row| {
	# The end of a waiting effect names the task it was called on. No other
	# row does.
	match row.task {
		Ok(task) => {
			outcome = match row.detail {
				Ok("success") => Succeeded
				Ok("cancelled") => Cancelled
				_ => Failed
			}
			return Ok(Waited({ task, effect: if (row.name == "Task.sleep!") Sleep else Other, outcome, asked_ms: row.amount ?? 0, took_ns: row.dur_ns ?? 0 }))
		}
		Err(Null) => {}
	}
	match (row.name, row.phase, row.subject, row.detail) {
		("task.spawned", _, Ok(id), _) => Ok(Spawned(id))
		("task.queued", _, Ok(id), _) => Ok(Queued(id))
		("queue.release", _, _, _) => Ok(Assigned(row.amount ?? 0))
		("task.started", _, Ok(id), _) => Ok(Started(id))
		("task.run", "begin", Ok(id), _) => Ok(RunBegan(id))
		("task.run", "end", Ok(id), Ok("finished")) => Ok(RunEnded(id, Finished))
		("task.run", "end", Ok(id), Ok("cancelled")) => Ok(RunEnded(id, Cancelled))
		("task.parked", _, Ok(id), _) => Ok(Parked(id))
		("task.resumed", _, Ok(id), _) => Ok(Resumed(id))
		("task.staged", _, Ok(id), _) => Ok(Staged(id))
		("task.delivered", _, Ok(id), _) => Ok(Delivered(id))
		("task.dropped", _, Ok(id), _) => Ok(Dropped(id))
		("task.cancelled", _, Ok(id), Ok("queued")) => Ok(CancelledAt(id, Queued))
		("task.cancelled", _, Ok(id), Ok("live")) => Ok(CancelledAt(id, Live))
		("task.cancelled", _, Ok(id), Ok("finished")) => Ok(CancelledAt(id, Finished))
		("teardown.begin", _, _, Ok(at)) => {
			exit_key = row.reason == Ok("exit_key")
			match at {
				"startup" => Ok(TeardownBegan({ at: Startup, exit_key }))
				"between_cycles" => Ok(TeardownBegan({ at: BetweenCycles, exit_key }))
				"before_update" => Ok(TeardownBegan({ at: BeforeUpdate, exit_key }))
				"update" => Ok(TeardownBegan({ at: InUpdate, exit_key }))
				"render" => Ok(TeardownBegan({ at: InRender, exit_key }))
				other => Err("the loop stopped at ${other}, which is no place this model knows (record ${row.seq.to_str()})")
			}
		}
		("teardown.sqlite_interrupted", _, _, _) => Ok(SqliteInterrupted)
		("teardown.children_ended", _, _, _) => Ok(ChildrenEnded)
		("teardown.tasks_joined", _, _, _) => Ok(TasksJoined)
		("run.end", _, _, Ok("exit")) => Ok(Ended)
		("run.end", _, _, Ok("crash")) => Ok(Stopped)
		("run.end", _, _, Ok("error")) => Ok(Stopped)
		_ => Err("not a task record this model knows: ${Str.inspect(row)}")
	}
}

expect event_of({ seq: 9, phase: "point", name: "task.spawned", subject: Ok(4), detail: Err(Null), reason: Err(Null), task: Err(Null), dur_ns: Err(Null), amount: Err(Null) }) == Ok(Spawned(4))

## A sleep whose recording kept no values has no `amount`, and the rule about
## how long a sleep lasts then has nothing to hold it to.
expect event_of({ seq: 9, phase: "end", name: "Task.sleep!", subject: Ok(7), detail: Ok("success"), reason: Err(Null), task: Ok(1), dur_ns: Ok(1_200_000_000), amount: Err(Null) }) == Ok(Waited({ task: 1, effect: Sleep, outcome: Succeeded, asked_ms: 0, took_ns: 1_200_000_000 }))

expect event_of({ seq: 9, phase: "end", name: "task.run", subject: Ok(4), detail: Ok("lost"), reason: Err(Null), task: Err(Null), dur_ns: Ok(5), amount: Err(Null) }).is_err()

## What a recording is checked with.
##
## `needs` lists the two settings the machine depends on. The names and
## payloads it reads are those of version 1 of the `trace` table. The host
## records a task's steps and the stages of its teardown at `debug` detail
## only: a recording made at any other level holds a task's run with no
## record of its spawn or start, which the machine would refuse as a host
## fault.
##
## The payload setting is not listed, because every rule but one reads
## columns and the host's own facts, which a capture keeps under every
## setting. The one is "a sleep that succeeds lasts as long as it was asked
## to": it needs the `millis` the app asked for, which is a value, and says
## nothing about a recording that kept none. `payload_encoding` is not listed
## either: it names the encoding of the values an app records, and this
## machine reads none.
config : Model.TraceTarget(State, Event, Row)
config = {
	name: "task lifecycle",
	machine,
	needs: [("trace_version", ["1"]), ("detail", ["debug"])],
	decode,
	allows: |state, event| advance(host_slots)(state, event).map_ok(|_| {}),
	finished: |state| state.ended,
}

checks = { allows: config.allows, finished: config.finished }

## A short run pinned as events: one task sleeps, and its message is delivered.
expect Model.check_trace(
	machine,
	checks,
	[Spawned(1), Started(1), RunBegan(1), Parked(1), Resumed(1), Waited({ task: 1, effect: Sleep, outcome: Succeeded, asked_ms: 5, took_ns: 5_100_000 }), RunEnded(1, Finished), Staged(1), Delivered(1), TeardownBegan(between_cycles), SqliteInterrupted, ChildrenEnded, TasksJoined, Ended],
).is_accepted()

## A sleep that was cut short and still reports success breaks a rule by name.
expect match Model.check_trace(
	machine,
	checks,
	[Spawned(1), Started(1), RunBegan(1), Parked(1), TeardownBegan(between_cycles), SqliteInterrupted, ChildrenEnded, CancelledAt(1, Live), Resumed(1), Waited({ task: 1, effect: Sleep, outcome: Succeeded, asked_ms: 1200, took_ns: 586_000_000 })],
) {
	Violated({ rule: "a sleep that succeeds lasts as long as it was asked to", at: 9, event: _, before: _, after: _ }) => Bool.True
	_ => Bool.False
}

## Any other waiting effect that ends for a cancelled task and does not say so
## breaks the rule every waiting effect shares.
expect match Model.check_trace(
	machine,
	checks,
	[Spawned(1), Started(1), RunBegan(1), Parked(1), TeardownBegan(between_cycles), SqliteInterrupted, ChildrenEnded, CancelledAt(1, Live), Resumed(1), Waited({ task: 1, effect: Other, outcome: Failed, asked_ms: 0, took_ns: 0 })],
) {
	Violated({ rule: "a wait that ends for a task being cancelled reports cancelled", at: 9, event: _, before: _, after: _ }) => Bool.True
	_ => Bool.False
}

## A loop that stopped between cycles has no message staged: `update!` took
## them. One that says so with a message staged breaks a rule by name.
expect match Model.check_trace(
	machine,
	checks,
	[Spawned(1), Started(1), RunBegan(1), RunEnded(1, Finished), Staged(1), TeardownBegan(between_cycles)],
) {
	Violated({ rule: "messages are still staged at teardown only when the loop stopped before update!", at: 5, event: _, before: _, after: _ }) => Bool.True
	_ => Bool.False
}

## Where a run that tore itself down ends: every task it spawned is accounted
## for, and every stage this machine follows has passed.
torn_down : U64 -> State
torn_down = |newest| { ..start, newest, teardown: Bool.True, sqlite_interrupted: Bool.True, children_ended: Bool.True, joined: Bool.True, ended: Bool.True }

## The verdict on a run that tore itself down after `newest` tasks and
## reached these goals and no others.
accepted : U64, List(Str) -> Model.TraceVerdict(State, Event)
accepted = |newest, reached| Accepted({ state: torn_down(newest), reached, unreached: Model.goals(machine).drop_if(|goal| reached.contains(goal)) })

## The recordings beside this file, each as `validate` saved it from a real
## run. `examples/task_sleep`: a message delivered, and a run that reached
## its frame limit with the task asleep.
expect Model.check_recording(config, message_delivered) == accepted(1, ["a message is delivered", "the run ends with every task accounted for"])

expect Model.check_recording(config, cancelled_live) == accepted(1, ["a live task is cancelled", "the run ends with every task accounted for"])

## `tests/task_delivery` ended by a scripted exit key one cycle after six
## tasks finished: their messages were staged, and the app never saw them.
expect Model.check_recording(config, messages_dropped) == accepted(8, ["a live task is cancelled", "a finished task's message never reaches the app", "the run ends with every task accounted for"])

## `tests/task_cap` spawns a hundred tasks in one `update!`, stopped here at
## its second frame: 32 run, 68 wait, and teardown cancels what is left.
expect Model.check_recording(config, queued_past_the_slots) == accepted(100, ["every slot is in use", "a task waits for a slot", "a message is delivered", "a live task is cancelled", "the run ends with every task accounted for"])

## `tests/cmd` stopped at its sixth frame, with its task waiting on a child
## process: the command, and each one the task goes on to ask for as it runs
## to its end, comes back cancelled.
expect Model.check_recording(config, command_cancelled) == accepted(1, ["a live task is cancelled", "the run ends with every task accounted for"])

## A run nothing drove: `examples/task_sleep` in a window, closed with its
## close button while the task slept.
expect Model.check_recording(config, live_close_button) == accepted(1, ["a live task is cancelled", "the run ends with every task accounted for"])

## `tests/trace_endings` crashing in `update!` with a task asleep: the run
## stops where it stands, and nothing is cancelled or joined.
expect Model.check_recording(config, crashed) == Accepted({ state: { ..start, newest: 1, open: [{ id: 1, phase: Parked }], ended: Bool.True }, reached: [], unreached: Model.goals(machine) })

## The same app killed from outside while it recorded. Its capture has no
## `run.end`, so the recording is not whole and the machine is not asked.
expect Model.check_recording(config, killed) == Incomplete({ lost: 0, ended: Bool.False })

## `examples/task_sleep` recorded at `standard` detail, where the host leaves
## out the steps between a task's run beginning and ending. Without `needs`
## the machine would refuse the run for a reason that is not the host's.
expect Model.check_recording(config, standard_detail) == Unreadable("the recording's detail is \"standard\", and this machine needs \"debug\"")

expect Model.check_recording({ ..config, needs: [] }, standard_detail) == Refused({ at: 0, event: RunBegan(1), state: start, why: "task 1 began to run, and no such task is open" })

## The frame-limit run as the host recorded it before `Task.sleep!` reported
## cancellation: a sleep of 1200 ms that ended after 586 ms as a success.
## No host makes this recording now, so its rows were converted by hand from
## the capture of the time.
expect {
	unwinding = { ..start, newest: 1, open: [{ id: 1, phase: Unwinding }], teardown: Bool.True, sqlite_interrupted: Bool.True, children_ended: Bool.True }
	Model.check_recording(config, cut_sleep_reported_success) == Violated({
		rule: "a sleep that succeeds lasts as long as it was asked to",
		at: 9,
		event: Waited({ task: 1, effect: Sleep, outcome: Succeeded, asked_ms: 1200, took_ns: 586_003_100 }),
		before: unwinding,
		after: unwinding,
	})
}

## `TARGET check` runs the accepted recordings, and grades the goals over
## them.
target = Model.trace_target({
	..config,
	examples: [
		Fuzz.saved({ name: "a task sleeps and its message is delivered", revision: "2", bytes: message_delivered }),
		Fuzz.saved({ name: "a sleeping task is cancelled at the frame limit", revision: "2", bytes: cancelled_live }),
		Fuzz.saved({ name: "the exit key drops six staged messages", revision: "2", bytes: messages_dropped }),
		Fuzz.saved({ name: "a hundred tasks queue for 32 slots", revision: "2", bytes: queued_past_the_slots }),
		Fuzz.saved({ name: "a command is cancelled at the frame limit", revision: "2", bytes: command_cancelled }),
		Fuzz.saved({ name: "a window is closed while a task sleeps", revision: "2", bytes: live_close_button }),
		Fuzz.saved({ name: "the app crashes with a task asleep", revision: "2", bytes: crashed }),
	],
})

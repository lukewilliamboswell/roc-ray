app [target] { star: platform "../../../roc-star/platform/main.roc" }

# The order the host takes itself apart in, as a machine: searched in both
# modes, then used to check captures of real runs.
#
#     roc test host_teardown.roc
#     roc build --fuzz host_teardown.roc --output=host_teardown
#     ./host_teardown validate CAPTURE.rrstats --query-file=queries/host_teardown.sql
#
# `queries/host_teardown.sql` selects the rows of one capture, and each file
# under `recordings/` is one run as `validate` saved it. The stages and
# their prerequisites are those of `models/host_teardown.qnt`, with the two
# differences `prerequisites` names. `python3 scripts/check_traces.py` records
# the repository's own runs and checks each of them against this machine.

import star.Fuzz
import star.Model
import "recordings/teardown_headless.recording" as headless_run : List(U8)
import "recordings/teardown_windowed.recording" as windowed_run : List(U8)
import "recordings/teardown_live_exit_key.recording" as live_run : List(U8)
import "recordings/teardown_crashed.recording" as crashed_run : List(U8)
import "recordings/teardown_killed.recording" as killed_run : List(U8)
import "recordings/teardown_standard_detail.recording" as standard_detail_run : List(U8)

## A run its user drives always has a window. Only the host's harness runs
## without one, and such a run says so in its first `spec.step` record. It
## has no capture, audio device or window to close, so the rules that order
## those three stages say nothing about it: a headless recording is no
## evidence for them, and a windowed one is needed.
Mode : [Windowed, Headless]

Stage : [
	HttpWithdrawn,
	TcpWithdrawn,
	SqliteInterrupted,
	ChildrenEnded,
	TasksJoined,
	WorkerReservationsReleased,
	CaptureFinalized,
	PcmDrained,
	ResourcesReleased,
	AudioClosed,
	WindowClosed,
	ConfigReleased,
	RetirementDrained,
	StdioDrained,
	ObservatoryClosed,
]

## Which statement of the order a machine checks: the Quint model's, or the
## order `src/host_native.zig` follows.
Source : [Quint, Host]

stages : List(Stage)
stages = [HttpWithdrawn, TcpWithdrawn, SqliteInterrupted, ChildrenEnded, TasksJoined, WorkerReservationsReleased, CaptureFinalized, PcmDrained, ResourcesReleased, AudioClosed, WindowClosed, ConfigReleased, RetirementDrained, StdioDrained, ObservatoryClosed]

## The stages a mode has. The Quint model gives a headless host no PCM stage.
## The host drains queued PCM blocks in both modes, because a headless run
## consumes them too.
applicable : Source, Mode -> List(Stage)
applicable = |source, mode| match (source, mode) {
	(_, Windowed) => stages
	(Quint, Headless) => stages.drop_if(|stage| stage == CaptureFinalized or stage == PcmDrained or stage == AudioClosed or stage == WindowClosed)
	(Host, Headless) => stages.drop_if(|stage| stage == CaptureFinalized or stage == AudioClosed or stage == WindowClosed)
}

## What must be retired before `stage`.
##
## The Quint model drains PCM after resources are released. The host drains it
## as the last step before it unloads the stream, which is inside the release
## of resources: the blocks are played from memory the stream owns. So for the
## host, PCM drains after the workers are gone and resources are released
## after PCM drains.
prerequisites : Source, Mode, Stage -> List(Stage)
prerequisites = |source, mode, stage| match stage {
	HttpWithdrawn => []
	TcpWithdrawn => []
	SqliteInterrupted => []
	ChildrenEnded => []
	TasksJoined => [HttpWithdrawn, TcpWithdrawn, SqliteInterrupted, ChildrenEnded]
	WorkerReservationsReleased => [TasksJoined]
	CaptureFinalized => [TasksJoined]
	PcmDrained => match (source, mode) {
		(Quint, _) => [ResourcesReleased]
		(Host, Windowed) => [WorkerReservationsReleased, CaptureFinalized]
		(Host, Headless) => [WorkerReservationsReleased]
	}
	ResourcesReleased => match (source, mode) {
		(Quint, Windowed) => [WorkerReservationsReleased, CaptureFinalized]
		(Quint, Headless) => [WorkerReservationsReleased]
		(Host, _) => [PcmDrained]
	}
	AudioClosed => match source {
		Quint => [PcmDrained]
		Host => [ResourcesReleased]
	}
	WindowClosed => [AudioClosed]
	ConfigReleased => if (mode == Windowed) [WindowClosed] else [ResourcesReleased]
	RetirementDrained => [ConfigReleased]
	StdioDrained => [RetirementDrained]
	ObservatoryClosed => [StdioDrained]
}

## `Stopped` is a run that crashed, or that the host gave up on: it ends
## where it stands, with no teardown at all.
Event : [Booted(Mode), Retired(Stage), Stopped]

## The mode, once the run says it, the stages retired, in `stages` order, and
## whether the run stopped without a teardown.
State : { mode : [NotBooted, Booted(Mode)], done : List(Stage), stopped : Bool }

retired : State, Stage -> State
retired = |state, stage| { ..state, done: stages.keep_if(|other| other == stage or state.done.contains(other)) }

## The state after `event`, or why the event cannot happen at all. The order
## of the stages is left to the rules, so a run that breaks it names the rule.
advance : Source -> (State, Event -> Try(State, Str))
advance = |source| |state, event| match (state.mode, event) {
	(NotBooted, Booted(mode)) => Ok({ ..state, mode: Booted(mode) })
	(Booted(_), Booted(_)) => Err("the host booted twice")
	(NotBooted, Retired(stage)) => Err("${Str.inspect(stage)} retired before the host booted")
	(NotBooted, Stopped) => Err("the run stopped before the host booted")
	(Booted(_), Stopped) => if (state.stopped) Err("the run stopped twice") else if (state.done.is_empty()) Ok({ ..state, stopped: Bool.True }) else Err("the run stopped on a crash or an error with ${Str.inspect(state.done)} already retired")
	(Booted(mode), Retired(stage)) =>
		if state.stopped {
			Err("${Str.inspect(stage)} retired after the run stopped on a crash or an error")
		} else if state.done.contains(stage) {
			Err("${Str.inspect(stage)} retired twice")
		} else if !applicable(source, mode).contains(stage) {
			Err("${Str.inspect(stage)} is not a stage of a ${Str.inspect(mode)} host")
		} else {
			Ok(retired(state, stage))
		}
}

ordered : Source, State -> Bool
ordered = |source, state| match state.mode {
	NotBooted => state.done.is_empty()
	Booted(mode) => state.done.all(|stage| prerequisites(source, mode, stage).all(|needed| state.done.contains(needed)))
}

complete : Source, State -> Bool
complete = |source, state| match state.mode {
	NotBooted => Bool.False
	Booted(mode) => state.done == applicable(source, mode)
}

## The invariants of `models/host_teardown.qnt`.
rules : Source -> List(Model.Rule(State, Event, Bool))
rules = |source| [
	Model.always("every retired stage has its prerequisites retired", |state| ordered(source, state)),
	Model.always("the observatory closes after every other stage", |state| !state.done.contains(ObservatoryClosed) or complete(source, state)),
	Model.sometimes("a windowed host is fully torn down", |state| state.mode == Booted(Windowed) and complete(source, state)),
	Model.sometimes("a headless host is fully torn down", |state| state.mode == Booted(Headless) and complete(source, state)),
	Model.sometimes("a run stops with no teardown", |state| state.stopped),
]

## Every order the prerequisites allow.
any_order : Source -> (State -> List(Event))
any_order = |source| |state| match state.mode {
	NotBooted => [Booted(Windowed), Booted(Headless)]
	Booted(mode) =>
		if state.stopped {
			[]
		} else {
			next = applicable(source, mode).keep_if(|stage| !state.done.contains(stage) and prerequisites(source, mode, stage).all(|needed| state.done.contains(needed))).map(|stage| Retired(stage))
			# A run can crash only before its teardown begins.
			if (state.done.is_empty()) next.append(Stopped) else next
		}
}

machine_of : Source -> Model.Machine(State, Event)
machine_of = |source| {
	init: { mode: NotBooted, done: [], stopped: Bool.False },
	enabled: any_order(source),
	step: |state, event| advance(source)(state, event) ?? state,
	rules: rules(source),
}

## Every teardown either statement of the order allows, in both modes.
expect Model.check(machine_of(Quint), { depth: 20 }).verdict == Holds(Exhausted)

expect Model.check(machine_of(Host), { depth: 20 }).verdict == Holds(Exhausted)

machine : Model.Machine(State, Event)
machine = machine_of(Host)

## The columns `queries/host_teardown.sql` selects. `ending` is how the run
## ended, and only its last record has one.
Row : { seq : U64, name : Str, ending : Try(Str, [Null]) }

## A capture's rows as events: the mode the run booted in, then each stage.
## `run.end` is the last record a recorder can make, so it stands for the
## observatory closing.
decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Event), Str)
decode = |{ meta: _, rows }| {
	# The harness records that a run has no window before its first cycle.
	# No key of `trace_meta` says it: `driver` is `spec` for a harness run
	# with a window as well.
	mode = if (rows.any(|row| row.name == "spec.step")) Headless else Windowed
	staged = Model.map_rows(rows.keep_if(|row| row.name != "spec.step"), event_of)?
	Ok([Booted(mode)].concat(staged))
}

event_of : Row -> Try(Event, Str)
event_of = |row| match (row.name, row.ending) {
	("teardown.http_withdrawn", _) => Ok(Retired(HttpWithdrawn))
	("teardown.tcp_withdrawn", _) => Ok(Retired(TcpWithdrawn))
	("teardown.sqlite_interrupted", _) => Ok(Retired(SqliteInterrupted))
	("teardown.children_ended", _) => Ok(Retired(ChildrenEnded))
	("teardown.tasks_joined", _) => Ok(Retired(TasksJoined))
	("teardown.worker_reservations_released", _) => Ok(Retired(WorkerReservationsReleased))
	("teardown.capture_finalized", _) => Ok(Retired(CaptureFinalized))
	("teardown.pcm_drained", _) => Ok(Retired(PcmDrained))
	("teardown.resources_released", _) => Ok(Retired(ResourcesReleased))
	("teardown.audio_closed", _) => Ok(Retired(AudioClosed))
	("teardown.window_closed", _) => Ok(Retired(WindowClosed))
	("teardown.config_released", _) => Ok(Retired(ConfigReleased))
	("teardown.retirement_drained", _) => Ok(Retired(RetirementDrained))
	("teardown.stdio_drained", _) => Ok(Retired(StdioDrained))
	("run.end", Ok("exit")) => Ok(Retired(ObservatoryClosed))
	("run.end", Ok("crash")) => Ok(Stopped)
	("run.end", Ok("error")) => Ok(Stopped)
	_ => Err("not a teardown record this model knows: ${Str.inspect(row)}")
}

expect decode({ meta: Dict.empty(), rows: [{ seq: 2, name: "spec.step", ending: Err(Null) }, { seq: 40, name: "run.end", ending: Ok("crash") }] }) == Ok([Booted(Headless), Stopped])

expect decode({ meta: Dict.empty(), rows: [{ seq: 40, name: "run.end", ending: Ok("interrupted") }] }) == Err("row 1: not a teardown record this model knows: { ending: Ok(\"interrupted\"), name: \"run.end\", seq: 40 }")

## What a recording is checked with, for either statement of the order.
##
## `needs` lists the two settings the machine depends on. The names it reads
## are those of version 1 of the `trace` table. The host records each stage
## of its teardown at `debug` detail only: a recording made at any other
## level holds `run.end` alone, which the machine would reject as a host that
## closed its observatory and retired nothing else. The payload settings are not
## listed: the machine reads names and the host's own `ending`, which a
## capture keeps under every setting.
config_of : Source -> Model.TraceTarget(State, Event, Row)
config_of = |source| {
	name: "host teardown",
	machine: machine_of(source),
	needs: [("trace_version", ["1"]), ("detail", ["debug"])],
	decode,
	allows: |state, event| advance(source)(state, event).map_ok(|_| {}),
	finished: |state| complete(source, state) or state.stopped,
}

config : Model.TraceTarget(State, Event, Row)
config = config_of(Host)

## The stages a host of each mode retires, as the state they leave.
torn_down : Mode -> State
torn_down = |mode| { mode: Booted(mode), done: applicable(Host, mode), stopped: Bool.False }

## The recordings beside this file, each as `validate` saved it from a real
## run. Two runs, one in each mode, follow the order the host states.
expect Model.check_recording(config, headless_run) == Accepted({ state: torn_down(Headless), reached: ["a headless host is fully torn down"], unreached: ["a windowed host is fully torn down", "a run stops with no teardown"] })

expect Model.check_recording(config, windowed_run) == Accepted({ state: torn_down(Windowed), reached: ["a windowed host is fully torn down"], unreached: ["a headless host is fully torn down", "a run stops with no teardown"] })

## A run nothing drove, ended by its user's exit key, gets the verdict of the
## windowed run the harness closed, with the same last state.
expect Model.check_recording(config, live_run) == Model.check_recording(config, windowed_run)

## A run that crashed has no teardown, and says so.
expect Model.check_recording(config, crashed_run) == Accepted({ state: { mode: Booted(Headless), done: [], stopped: Bool.True }, reached: ["a run stops with no teardown"], unreached: ["a windowed host is fully torn down", "a headless host is fully torn down"] })

## The same app killed from outside while it recorded. Its capture has no
## `run.end`, so the recording is not whole and the machine is not asked.
expect Model.check_recording(config, killed_run) == Incomplete({ lost: 0, ended: Bool.False })

## A run recorded at `standard` detail holds the end of the run and no stage.
## Without `needs` it would be a host that closed its observatory first.
expect Model.check_recording(config, standard_detail_run) == Unreadable("the recording's detail is \"standard\", and this machine needs \"debug\"")

expect Model.check_recording({ ..config, needs: [] }, standard_detail_run) == Violated({
	rule: "every retired stage has its prerequisites retired",
	at: 1,
	event: Retired(ObservatoryClosed),
	before: { mode: Booted(Headless), done: [], stopped: Bool.False },
	after: { mode: Booted(Headless), done: [ObservatoryClosed], stopped: Bool.False },
})

## The same runs against the Quint model's order. A headless host drains PCM,
## which the Quint model does not list for it, and a windowed host drains PCM
## before it has released its resources, where the Quint model says after.
expect Model.check_recording(config_of(Quint), headless_run) == Refused({
	at: 7,
	event: Retired(PcmDrained),
	state: { mode: Booted(Headless), done: [HttpWithdrawn, TcpWithdrawn, SqliteInterrupted, ChildrenEnded, TasksJoined, WorkerReservationsReleased], stopped: Bool.False },
	why: "PcmDrained is not a stage of a Headless host",
})

expect Model.check_recording(config_of(Quint), windowed_run) == Violated({
	rule: "every retired stage has its prerequisites retired",
	at: 8,
	event: Retired(PcmDrained),
	before: { mode: Booted(Windowed), done: [HttpWithdrawn, TcpWithdrawn, SqliteInterrupted, ChildrenEnded, TasksJoined, WorkerReservationsReleased, CaptureFinalized], stopped: Bool.False },
	after: { mode: Booted(Windowed), done: [HttpWithdrawn, TcpWithdrawn, SqliteInterrupted, ChildrenEnded, TasksJoined, WorkerReservationsReleased, CaptureFinalized, PcmDrained], stopped: Bool.False },
})

## `TARGET check` runs the accepted recordings, and grades the goals over
## them.
target = Model.trace_target({
	..config,
	examples: [
		Fuzz.saved({ name: "a headless run torn down at its frame limit", revision: "2", bytes: headless_run }),
		Fuzz.saved({ name: "a windowed run torn down on a close request", revision: "2", bytes: windowed_run }),
		Fuzz.saved({ name: "a run nothing drove, ended by the exit key", revision: "2", bytes: live_run }),
		Fuzz.saved({ name: "a run that crashed", revision: "2", bytes: crashed_run }),
	],
})

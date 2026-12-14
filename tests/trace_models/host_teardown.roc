app [target] { star: platform "../../../roc-star/platform/main.roc" }

# The order the host takes itself apart in, as a machine: searched in both
# modes, then used to check captures of real runs.
#
#     roc test host_teardown.roc
#     roc build --fuzz host_teardown.roc --output=host_teardown
#     ./host_teardown validate CAPTURE.rrstats --query-file=queries/host_teardown.sql
#
# `queries/host_teardown.sql` selects the rows of one capture. The stages and
# their prerequisites are those of `models/host_teardown.qnt`, with the two
# differences `prerequisites` names. `python3 scripts/check_traces.py` records
# the repository's own runs and checks each of them against this machine.

import star.Fuzz
import star.Model
import "recordings/teardown_headless.jsonl" as headless_run : List(U8)
import "recordings/teardown_windowed.jsonl" as windowed_run : List(U8)
import "recordings/teardown_live_exit_key.jsonl" as live_run : List(U8)
import "recordings/teardown_crashed.jsonl" as crashed_run : List(U8)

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

## The columns `queries/host_teardown.sql` selects.
Row : { seq : U64, name : Str, detail : Str, lost : U64, detail_level : Str }

## A capture's rows as events: the mode the run booted in, then each stage.
## `run.end` is the last record a recorder can make, so it stands for the
## observatory closing.
decode : List(U8) -> Try(List(Event), Str)
decode = |bytes| {
	rows : List(Row)
	rows = Model.json_lines(bytes)?
	Model.none_lost(rows, |row| row.lost)?
	first = rows.first().map_err(|_| "the capture has no teardown records")?
	if first.detail_level != "debug" {
		return Err("the capture was made at ${first.detail_level} detail, and this model needs debug")
	}
	# The harness records that a run has no window before its first cycle.
	mode = if (rows.any(|row| row.name == "spec.step")) Headless else Windowed
	staged = rows.keep_if(|row| row.name != "teardown.begin" and row.name != "spec.step").map_try(event_of)?
	Ok([Booted(mode)].concat(staged))
}

event_of : Row -> Try(Event, Str)
event_of = |row| if (row.name == "run.end" and (row.detail == "crash" or row.detail == "error")) Ok(Stopped) else stage_of(row).map_ok(|stage| Retired(stage))

stage_of : Row -> Try(Stage, Str)
stage_of = |row| match row.name {
	"teardown.http_withdrawn" => Ok(HttpWithdrawn)
	"teardown.tcp_withdrawn" => Ok(TcpWithdrawn)
	"teardown.sqlite_interrupted" => Ok(SqliteInterrupted)
	"teardown.children_ended" => Ok(ChildrenEnded)
	"teardown.tasks_joined" => Ok(TasksJoined)
	"teardown.worker_reservations_released" => Ok(WorkerReservationsReleased)
	"teardown.capture_finalized" => Ok(CaptureFinalized)
	"teardown.pcm_drained" => Ok(PcmDrained)
	"teardown.resources_released" => Ok(ResourcesReleased)
	"teardown.audio_closed" => Ok(AudioClosed)
	"teardown.window_closed" => Ok(WindowClosed)
	"teardown.config_released" => Ok(ConfigReleased)
	"teardown.retirement_drained" => Ok(RetirementDrained)
	"teardown.stdio_drained" => Ok(StdioDrained)
	"run.end" => if (row.detail == "exit") Ok(ObservatoryClosed) else Err("row ${row.seq.to_str()}: the run ended by ${row.detail}, which this model does not know")
	other => Err("row ${row.seq.to_str()}: unknown record ${other}")
}

checks_of = |source| {
	allows: |state, event| advance(source)(state, event).map_ok(|_| {}),
	finished: |state| complete(source, state) or state.stopped,
}

checks = checks_of(Host)

verdict : Source, List(U8) -> Try(Model.TraceVerdict(State, Event), Str)
verdict = |source, bytes| Ok(Model.check_trace(machine_of(source), checks_of(source), decode(bytes)?))

## Two real runs, one in each mode, follow the order the host states.
expect verdict(Host, headless_run).map_ok(|found| found.is_accepted()) == Ok(Bool.True)

expect verdict(Host, windowed_run).map_ok(|found| found.is_accepted()) == Ok(Bool.True)

## A run nothing drove, ended by its user's exit key, takes the same steps as
## the windowed run the harness closed.
expect verdict(Host, live_run).map_ok(|found| found.is_accepted()) == Ok(Bool.True)

expect decode(live_run) == decode(windowed_run)

## A run that crashed has no teardown, and says so.
expect decode(crashed_run) == Ok([Booted(Headless), Stopped])

expect verdict(Host, crashed_run).map_ok(|found| found.is_accepted()) == Ok(Bool.True)

## The same runs against the Quint model's order. A headless host drains PCM,
## which the Quint model does not list for it, and a windowed host drains PCM
## before it has released its resources, where the Quint model says after.
expect verdict(Quint, headless_run).map_ok(refusal) == Ok("PcmDrained is not a stage of a Headless host")

expect verdict(Quint, windowed_run).map_ok(broken_rule) == Ok("every retired stage has its prerequisites retired: Retired(PcmDrained)")

refusal : Model.TraceVerdict(State, Event) -> Str
refusal = |found| match found {
	Refused({ at: _, event: _, state: _, why }) => why
	_ => "not refused"
}

broken_rule : Model.TraceVerdict(State, Event) -> Str
broken_rule = |found| match found {
	Violated({ rule, at: _, event, before: _, after: _ }) => "${rule}: ${Str.inspect(event)}"
	_ => "no rule broken"
}

target = Model.trace_target({
	name: "host teardown",
	machine,
	decode,
	allows: checks.allows,
	finished: checks.finished,
	examples: [
		Fuzz.saved({ name: "a headless run torn down at its frame limit", revision: "1", bytes: headless_run }),
		Fuzz.saved({ name: "a windowed run torn down on a close request", revision: "1", bytes: windowed_run }),
		Fuzz.saved({ name: "a run nothing drove, ended by the exit key", revision: "1", bytes: live_run }),
		Fuzz.saved({ name: "a run that crashed", revision: "1", bytes: crashed_run }),
	],
})

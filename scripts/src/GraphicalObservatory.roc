import ApiDocsRepr
import ExampleRuntime
import ObservatoryMath

## Settings and evidence checks for the hidden-window Observatory probe.
GraphicalObservatory := [].{
	Fact : { name : Str, count : I64 }
	RenderTotals : { callbacks : I64, cycles : I64, backend : I64 }
	CallbackError : { cycle : I64, phase : I64, outcome : I64 }

	## Prefer the small drawing example without changing the caller's ordering.
	select : List(ExampleRuntime.Example) -> Try(ExampleRuntime.Example, [NoExamples])
	select = |examples|
		match examples.find_first(|example| example.name == "hello_world") {
			Ok(example) => Ok(example)
			Err(_) => examples.first().map_err(|_| NoExamples)
		}

	args : Str, Str -> List(Str)
	args = |name, capture| {
		limit = if (name == "http_fetch") "240" else "3"
		# A run with a frame limit keeps values and waits on a full buffer
		# unless told otherwise. This probe measures a user's own recording.
		["--host-hidden", "--host-frames=${limit}", "--host-stats-output=${capture}", "--host-stats-detail=full", "--host-stats-payloads=none", "--host-stats-full-buffer=drop"]
	}

	check : { metadata : Dict(Str, Str), facts : List(Fact), totals : Try(RenderTotals, [MissingTotals]) } -> List(Str)
	check = |{ metadata, facts, totals }| {
		profile = if (metadata.get("target_profile") == Ok("native-graphical")) [] else ["graphical Observatory target profile is not native-graphical"]
		backend = if (metadata.get("backend") == Ok("raylib_native")) [] else ["graphical Observatory backend is not raylib_native"]
		finalized =
			if (metadata.get("clean_shutdown") == Ok("1") and metadata.get("final_state") == Ok("complete")) [] else ["graphical Observatory capture is incomplete"]
		required = Set.from_list(["render_callback", "begin_drawing", "host_draw_submission", "end_drawing_including_presentation_and_pacing"])
		names = Set.from_list(facts.map(|fact| fact.name))
		backend_facts =
			if names == required and facts.all(|fact| fact.count > 0) {
				[]
			} else {
				ranges = ApiDocsRepr.nonprinting({})
				pairs = facts.map(|row| "${ObservatoryMath.quote(ranges, row.name)}: ${row.count.to_str()}")
				["graphical Observatory backend facts are incomplete: {${Str.join_with(pairs, ", ")}}"]
			}
		render_timing = match totals {
			Ok(row) if row.callbacks > 0 and row.callbacks == row.cycles and row.callbacks == row.backend => []
			Ok(row) => [duration_mismatch("(${row.callbacks.to_str()}, ${row.cycles.to_str()}, ${row.backend.to_str()})")]
			Err(MissingTotals) => [duration_mismatch("None")]
		}
		profile.concat(backend).concat(finalized).concat(backend_facts).concat(render_timing)
	}

	## Display only the stopped capture's host-owned outcome and callback facts.
	failed_run : Try(Str, [MissingOutcome]), List(CallbackError) -> Str
	failed_run = |outcome, callbacks| {
		rendered = match outcome {
			Ok(text) => {
				ranges = ApiDocsRepr.nonprinting({})
				"(${ObservatoryMath.quote(ranges, text)},)"
			}
			Err(MissingOutcome) => "None"
		}
		errors = callbacks.map(|row| "(${row.cycle.to_str()}, ${row.phase.to_str()}, ${row.outcome.to_str()})")
		"application_outcome=${rendered}, callback_errors=[${Str.join_with(errors, ", ")}]"
	}
}

duration_mismatch : Str -> Str
duration_mismatch = |values| "graphical Observatory render duration disagrees across callbacks, cycles, and backend facts: ${values}"

example : Str -> ExampleRuntime.Example
example = |name| { name, cwd: "/src/${name}", executable: "/stage/${name}/main" }

## Prefer Hello World even when an earlier built app is available.
expect GraphicalObservatory.select([example("http_fetch"), example("hello_world"), example("pong")]) == Ok(example("hello_world"))

## Without Hello World, use the first available app and skip an empty build list.
expect {
	fallback: GraphicalObservatory.select([example("pong"), example("http_fetch")]),
	empty: GraphicalObservatory.select([]),
} == { fallback: Ok(example("pong")), empty: Err(NoExamples) }

## Keep the HTTP fixture's longer run and the ordinary three-frame hidden run.
expect {
	ordinary: GraphicalObservatory.args("pong", "/stage/capture.rrstats"),
	http: GraphicalObservatory.args("http_fetch", "/stage/capture.rrstats"),
} == {
	ordinary: ["--host-hidden", "--host-frames=3", "--host-stats-output=/stage/capture.rrstats", "--host-stats-detail=full", "--host-stats-payloads=none", "--host-stats-full-buffer=drop"],
	http: ["--host-hidden", "--host-frames=240", "--host-stats-output=/stage/capture.rrstats", "--host-stats-detail=full", "--host-stats-payloads=none", "--host-stats-full-buffer=drop"],
}

## Report every missing contract condition in the probe's established order.
expect GraphicalObservatory.check({
	metadata: Dict.empty(),
	facts: [{ name: "render_callback", count: 1 }],
	totals: Ok({ callbacks: 4, cycles: 7, backend: 4 }),
}) == [
	"graphical Observatory target profile is not native-graphical",
	"graphical Observatory backend is not raylib_native",
	"graphical Observatory capture is incomplete",
	"graphical Observatory backend facts are incomplete: {'render_callback': 1}",
	"graphical Observatory render duration disagrees across callbacks, cycles, and backend facts: (4, 7, 4)",
]

## A failed child may leave callback errors without a terminal outcome.
expect GraphicalObservatory.failed_run(Err(MissingOutcome), [{ cycle: 3, phase: 2, outcome: 1 }]) == "application_outcome=None, callback_errors=[(3, 2, 1)]"

## A recorded application outcome uses the legacy one-element tuple.
expect GraphicalObservatory.failed_run(Ok("exit_code:7"), []) == "application_outcome=('exit_code:7',), callback_errors=[]"

## All four recorded phases and a positive matching render total pass.
expect {
	metadata = Dict.from_list([
		("target_profile", "native-graphical"),
		("backend", "raylib_native"),
		("clean_shutdown", "1"),
		("final_state", "complete"),
	])
	facts = [
		{ name: "render_callback", count: 3 },
		{ name: "begin_drawing", count: 3 },
		{ name: "host_draw_submission", count: 3 },
		{ name: "end_drawing_including_presentation_and_pacing", count: 3 },
	]
	{
		complete: GraphicalObservatory.check({ metadata, facts, totals: Ok({ callbacks: 18, cycles: 18, backend: 18 }) }),
		missing: GraphicalObservatory.check({ metadata, facts, totals: Err(MissingTotals) }),
	} == {
		complete: [],
		missing: ["graphical Observatory render duration disagrees across callbacks, cycles, and backend facts: None"],
	}
}

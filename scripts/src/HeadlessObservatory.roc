package [] { cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }

import cli.Path
import ApiDocsRepr
import ObservatoryCapture
import ObservatoryMath
import ObservatoryPrivacy

## Check the schema-v1 evidence recorded by the headless Observatory fixtures.
HeadlessObservatory := [].{
	check! : Path => Try(List(Str), ObservatoryCapture.Error)
	check! = |path| {
		ranges = ApiDocsRepr.nonprinting({})
		policy = evidence_policy!(path, ranges)?
		timing = evidence_timing!(path, ranges)?
		annotation = evidence_annotations!(path, ranges)?
		leaks = ObservatoryPrivacy.leaks!(path, secret_bytes)?
		privacy =
			if leaks.is_empty() {
				[]
			} else {
				["Observatory capture leaked private sentinels: ${repr_text_list(ranges, leaked_in_fixture_order(leaks))}"]
			}
		health = evidence_health!(path, ranges)?
		Ok(policy.concat(timing).concat(annotation).concat(privacy).concat(health))
	}

	abrupt! : Path, Bool => Try(List(Str), ObservatoryCapture.Error)
	abrupt! = |path, observed_commit| {
		metadata = read_metadata!(path)?
		cycles = count!(path, "SELECT count(*) AS count FROM cycles")?
		committed = if (!observed_commit or cycles == 0) ["abrupt Observatory capture has no recoverable committed prefix"] else []
		if metadata.get("clean_shutdown") == Ok("0") and metadata.get("final_state") == Ok("recording") {
			return Ok(committed)
		}
		ranges = ApiDocsRepr.nonprinting({})
		clean = repr_optional(ranges, metadata.get("clean_shutdown"))
		state = repr_optional(ranges, metadata.get("final_state"))
		Ok(committed.append("abrupt Observatory capture was not left explicitly unclean: ${clean}, ${state}"))
	}
}

Error : ObservatoryCapture.Error

read_metadata! : Path => Try(Dict(Str, Str), Error)
read_metadata! = |path| {
	rows : List({ key : Str, value : Str })
	rows = ObservatoryCapture.query_finalized!(path, "SELECT key,value FROM metadata", Json.parse)?
	Ok(rows.fold(Dict.empty(), |acc, row| acc.insert(row.key, row.value)))
}

count! : Path, Str => Try(I64, Error)
count! = |path, sql| {
	rows : List({ count : I64 })
	rows = ObservatoryCapture.query_finalized!(path, sql, Json.parse)?
	row = rows.first() ? |_| Failed("missing count in Observatory query")
	Ok(row.count)
}

evidence_policy! : Path, ApiDocsRepr.Nonprinting => Try(List(Str), Error)
evidence_policy! = |path, ranges| {
	metadata = read_metadata!(path)?
	required = [
		("schema_version", "1"),
		("requested_detail", "standard"),
		("effective_detail", "standard"),
		("clean_shutdown", "1"),
		("final_state", "complete"),
		("target_profile", "native-headless"),
		("backend", "headless_stub"),
		("app_name", "observatory"),
	]
	var $problems = required.keep_if(|(key, expected)| metadata.get(key) != Ok(expected)).map(|(key, expected)|
		"Observatory metadata ${key}: expected ${ObservatoryMath.quote(ranges, expected)}, got ${repr_optional(ranges, metadata.get(key))}")
	rows : List({ name : Str, status : Str })
	rows = ObservatoryCapture.query_finalized!(path, "SELECT name,status FROM measurement_status", Json.parse)?
	status = rows.fold(Dict.empty(), |acc, row| acc.insert(row.name, row.status))
	complete = ["cycle_summary", "annotations", "hosted_effects", "task_lifecycle", "resource_lifecycle", "queue_pressure", "draw_observations", "structural_latency", "backend_facts", "callback_summaries"]
	for measurement in complete {
		if status.get(measurement) != Ok("complete") {
			$problems = $problems.append("Observatory measurement ${measurement} is not complete: ${repr_optional(ranges, status.get(measurement))}")
		}
	}
	if status.get("allocation_lifecycle") != Ok("not_recorded") {
		$problems = $problems.append("Observatory standard capture did not identify allocation lifecycle as not recorded")
	}
	if status.get("gpu_timing") != Ok("unavailable") {
		$problems = $problems.append("Observatory did not identify GPU timing as unavailable")
	}
	context = [
		"host_os",
		"host_arch",
		"rocray_version",
		"roc_compiler_built_with",
		"executable_name",
		"app_name",
		"unavailable_sources",
		"chunk_bytes",
		"chunk_count",
		"summary_reserve",
		"transaction_chunks",
		"max_output_bytes",
		"clock_source",
		"clock_resolution_ns",
		"utc_origin_unix_ns",
	]
	for key in context {
		if (metadata.get(key) ?? "").is_empty() {
			$problems = $problems.append("Observatory metadata ${key} is missing or empty")
		}
	}
	unavailable = Set.from_list((metadata.get("unavailable_sources") ?? "").split_on(","))
	wanted = ["gpu_timing", "zio_worker_queue_timing", "writer_thread_cpu_time"]
	if !wanted.all(|source| unavailable.contains(source)) {
		$problems = $problems.append("Observatory unavailable_sources is incomplete: ${repr_text_list(ranges, sorted_text(unavailable.to_list()))}")
	}
	Ok($problems)
}

evidence_timing! : Path, ApiDocsRepr.Nonprinting => Try(List(Str), Error)
evidence_timing! = |path, ranges| {
	var $problems = []
	summary : List({ count : I64, first : Number, last : Number, minimum : Number })
	summary = ObservatoryCapture.query_finalized!(path, "SELECT count(*) AS count,min(cycle) AS first,max(cycle) AS last,min(duration_ns) AS minimum FROM cycles", Json.parse)?
	match summary.first() {
		Ok(row) =>
			if row.count < 2 or !is_integer(row.first, 0) or !nonnegative(row.minimum) {
				witness = tuple([row.count.to_str(), number(row.first), number(row.last), number(row.minimum)])
				$problems = $problems.append("Observatory cycle summaries are incomplete: ${witness}")
			}
		Err(_) => {
			$problems = $problems.append("Observatory cycle summaries are incomplete: None")
		}
	}
	presented = count!(path, "SELECT count(*) AS count FROM gpu_facts WHERE name='presentation_completed'")?
	nonzero = count!(path, "SELECT count(*) AS count FROM draw_summaries WHERE value_b<>0")?
	if presented != 0 or nonzero != 0 {
		$problems = $problems.append("headless Observatory capture claimed presentation: facts=${presented.to_str()}, draw_rows=${nonzero.to_str()}")
	}
	waited = count!(path, "SELECT count(*) AS count FROM hosted_effects WHERE name='Task.sleep!' AND external_ns IS NOT NULL AND external_ns>0")?
	if waited == 0 {
		$problems = $problems.append("Observatory did not persist a measured waiting-effect interval")
	}
	callbacks : List({ phase : I64 })
	callbacks = ObservatoryCapture.query_finalized!(path, "SELECT DISTINCT phase FROM callback_summaries ORDER BY phase", Json.parse)?
	phases = callbacks.map(|row| row.phase)
	if phases != [0, 1, 2] {
		witness = Str.join_with(phases.map(I64.to_str), ", ")
		$problems = $problems.append("Observatory callback phase coverage is incomplete: [${witness}]")
	}
	rows : List({ name : Str })
	rows = ObservatoryCapture.query_finalized!(path, "SELECT DISTINCT name FROM annotations", Json.parse)?
	actual = Set.from_list(rows.map(|row| row.name))
	labels = [
		"probe init",
		"probe startup wait",
		"probe update",
		"probe items",
		"load ratio",
		"probe render",
		"probe task wait",
		"probe task annotation",
		"cancel outer",
		"cancel inner",
	]
	missing = labels.keep_if(|label| !actual.contains(label))
	if !missing.is_empty() {
		$problems = $problems.append("Observatory annotations missing labels: ${repr_text_list(ranges, sorted_text(missing))}")
	}
	Ok($problems)
}

Scalar : { integer_value : Number, real_value : Number }

Zone : { wall_ns : I64, active_ns : I64, parked_ns : I64 }

Effect : { duration_ns : I64, external_ns : Number, validation_ns : Number, conversion_ns : Number, worker_ns : Number }

evidence_annotations! : Path, ApiDocsRepr.Nonprinting => Try(List(Str), Error)
evidence_annotations! = |path, ranges| {
	var $problems = []
	items : List(Scalar)
	items = ObservatoryCapture.query_finalized!(path, "SELECT integer_value,real_value FROM annotations WHERE name='probe items' LIMIT 1", Json.parse)?
	ratios : List(Scalar)
	ratios = ObservatoryCapture.query_finalized!(path, "SELECT integer_value,real_value FROM annotations WHERE name='load ratio' LIMIT 1", Json.parse)?
	integer_sample = items.first()
	real_sample = ratios.first()
	if !expected_scalar(integer_sample, Integer(7), Null) or !expected_scalar(real_sample, Null, Real(0.5)) {
		$problems = $problems.append("Observatory scalar NULL semantics are invalid: ${repr_scalar(integer_sample)}, ${repr_scalar(real_sample)}")
	}
	task = check_zone!(path, "probe task wait", "task")?
	$problems = $problems.concat(task)
	unnamed = count!(path, "SELECT count(*) AS count FROM annotations WHERE kind IN (1,2,5) AND integer_value IS NULL")?
	if unnamed != 0 {
		$problems = $problems.append("Observatory omitted ${unnamed.to_str()} Trace zone correlation ID(s)")
	}
	sleep : List(Effect)
	sleep = ObservatoryCapture.query_finalized!(
		path,
		"SELECT duration_ns,external_ns,validation_ns,conversion_ns,worker_ns FROM hosted_effects WHERE name='Task.sleep!' ORDER BY id LIMIT 1",
		Json.parse,
	)?
	match sleep.first() {
		Ok(row) => {
			witness = tuple([row.duration_ns.to_str(), number(row.external_ns), number(row.validation_ns), number(row.conversion_ns), number(row.worker_ns)])
			if !valid_external(row.external_ns, row.duration_ns) {
				$problems = $problems.append("Observatory sleep external interval is invalid: ${witness}")
			} else if !is_null(row.validation_ns) or !is_null(row.conversion_ns) or !is_null(row.worker_ns) {
				$problems = $problems.append("Observatory sleep invented unavailable sub-intervals: ${witness}")
			}
		}
		Err(_) => {
			$problems = $problems.append("Observatory sleep external interval is invalid: None")
		}
	}
	startup = check_zone!(path, "probe startup wait", "startup")?
	cancelled = check_cancellation!(path, ranges)?
	Ok($problems.concat(startup).concat(cancelled))
}

check_zone! : Path, Str, Str => Try(List(Str), Error)
check_zone! = |path, label, description| {
	zones : List(Zone)
	zones = ObservatoryCapture.query_finalized!(
		path,
		"SELECT wall_ns,active_ns,parked_ns FROM annotations WHERE name='${label}' AND kind=2 LIMIT 1",
		Json.parse,
	)?
	match zones.first() {
		Ok(row) =>
			if row.wall_ns.to_i128() == row.active_ns.to_i128() + row.parked_ns.to_i128() and row.parked_ns > 0 {
				Ok([])
			} else {
				witness = tuple([row.wall_ns.to_str(), row.active_ns.to_str(), row.parked_ns.to_str()])
				Ok(["Observatory ${description} wait zone timing is invalid: ${witness}"])
			}
		Err(_) => Ok(["Observatory ${description} wait zone timing is invalid: None"])
	}
}

check_cancellation! : Path, ApiDocsRepr.Nonprinting => Try(List(Str), Error)
check_cancellation! = |path, ranges| {
	aborted : List({ name : Str, timestamp_ns : I64 })
	aborted = ObservatoryCapture.query_finalized!(
		path,
		"SELECT name,timestamp_ns FROM annotations WHERE kind=5 AND name IN ('cancel inner','cancel outer') ORDER BY id",
		Json.parse,
	)?
	cancelled : List({ timestamp_ns : I64 })
	cancelled = ObservatoryCapture.query_finalized!(path, "SELECT timestamp_ns FROM task_events WHERE kind=7 AND name='live' ORDER BY id LIMIT 1", Json.parse)?
	witness = aborted.map(|row| tuple([ObservatoryMath.quote(ranges, row.name), row.timestamp_ns.to_str()]))
	seen = "[${Str.join_with(witness, ", ")}]"
	match aborted {
		[{ name: "cancel inner", .. }, { name: "cancel outer", timestamp_ns }] =>
			match cancelled.first() {
				Ok(row) if timestamp_ns <= row.timestamp_ns => Ok([])
				Ok(row) => Ok(["Observatory cancellation did not follow zone aborts: ${seen}, (${row.timestamp_ns.to_str()},)"])
				Err(_) => Ok(["Observatory cancellation did not follow zone aborts: ${seen}, None"])
			}
		_ => Ok(["Observatory zone abort order is invalid: ${seen}"])
	}
}

Health : {
	transactions : I64,
	checkpoints : I64,
	queue_high_water : I64,
	output_bytes : I64,
	omitted_events : I64,
	rows_written : I64,
	writer_failed : I64,
	output_limited : I64,
	writer_active_wall_ns : I64,
	writer_idle_wall_ns : I64,
	writer_cpu_ns : Number,
}

evidence_health! : Path, ApiDocsRepr.Nonprinting => Try(List(Str), Error)
evidence_health! = |path, ranges| {
	rows : List({ name : Str })
	rows = ObservatoryCapture.query_finalized!(path, "SELECT name FROM sqlite_master WHERE type='table'", Json.parse)?
	actual = Set.from_list(rows.map(|row| row.name))
	required = ["task_events", "hosted_effects", "queue_pressure", "resource_lifecycle", "structural_latency", "draw_summaries", "allocation_events", "callback_summaries"]
	missing = required.keep_if(|name| !actual.contains(name))
	existence = if (missing.is_empty()) [] else ["Observatory schema missing detail tables: ${repr_text_list(ranges, sorted_text(missing))}"]
	health : List(Health)
	health = ObservatoryCapture.query_finalized!(
		path,
		"SELECT transactions,checkpoints,queue_high_water,output_bytes,omitted_events,rows_written,writer_failed,output_limited,writer_active_wall_ns,writer_idle_wall_ns,writer_cpu_ns FROM recorder_health LIMIT 1",
		Json.parse,
	)?
	gaps = count!(path, "SELECT coalesce(sum(lost_count),0) AS count FROM recording_gaps")?
	match health.first() {
		Ok(row) => {
			report = match health_issue(row) {
				Ok({}) => existence
				Err(reason) => existence.append("Observatory recorder ${reason}: ${repr_health(row)}")
			}
			if (gaps == row.omitted_events) Ok(report) else Ok(report.append("Observatory gap total ${gaps.to_str()} disagrees with health omissions ${row.omitted_events.to_str()}"))
		}
		Err(_) => Ok(existence.append("Observatory recorder health is incomplete: None"))
	}
}

health_issue : Health -> Try({}, Str)
health_issue = |row| {
	if row.transactions < 1 or row.checkpoints < 1 or row.output_bytes <= 0 or row.rows_written < 1 {
		return Err("health is incomplete")
	}
	if row.writer_failed != 0 or row.output_limited != 0 {
		return Err("unexpectedly stopped early")
	}
	if row.writer_active_wall_ns < 0 or row.writer_idle_wall_ns < 0 or !is_null(row.writer_cpu_ns) {
		return Err("timing disclosure is invalid")
	}
	Ok({})
}

repr_health : Health -> Str
repr_health = |row| tuple([
	row.transactions.to_str(),
	row.checkpoints.to_str(),
	row.queue_high_water.to_str(),
	row.output_bytes.to_str(),
	row.omitted_events.to_str(),
	row.rows_written.to_str(),
	row.writer_failed.to_str(),
	row.output_limited.to_str(),
	row.writer_active_wall_ns.to_str(),
	row.writer_idle_wall_ns.to_str(),
	number(row.writer_cpu_ns),
])

Number := [Null, Integer(I64), Real(F64)].{
	parser_for : _
	parser_for = |encoding| |state|
		match Json.parse_null(encoding, state) {
			Ok(rest) => Ok({ value: Number.Null, rest })
			Err(_) =>
				match Json.parse_i64(encoding, state) {
					Ok(parsed) => Ok({ value: Number.Integer(parsed.value), rest: parsed.rest })
					Err(_) => Json.parse_f64(encoding, state).map_ok(|parsed| { value: Number.Real(parsed.value), rest: parsed.rest })
				}
		}
}

number : Number -> Str
number = |value|
	match value {
		Null => "None"
		Integer(n) => n.to_str()
		Real(n) => n.to_str()
	}

is_integer : Number, I64 -> Bool
is_integer = |value, wanted| match value {
	Integer(n) => n == wanted
	_ => False
}

is_null : Number -> Bool
is_null = |value| match value {
	Null => True
	_ => False
}

nonnegative : Number -> Bool
nonnegative = |value| match value {
	Integer(n) => n >= 0
	Real(n) => n >= 0.0
	Null => False
}

valid_external : Number, I64 -> Bool
valid_external = |value, duration| match value {
	Integer(n) => n > 0 and n <= duration
	Real(n) => n > 0.0 and n <= duration.to_f64()
	Null => False
}

expected_scalar : Try(Scalar, [ListWasEmpty]), Number, Number -> Bool
expected_scalar = |sample, integer, real|
	match sample {
		Ok(row) => same_number(row.integer_value, integer) and same_number(row.real_value, real)
		Err(_) => False
	}

same_number : Number, Number -> Bool
same_number = |a, b|
	match (a, b) {
		(Null, Null) => True
		(Integer(x), Integer(y)) => x == y
		(Real(x), Real(y)) => x == y
		(Integer(x), Real(y)) => x.to_f64() == y
		(Real(x), Integer(y)) => x == y.to_f64()
		_ => False
	}

repr_scalar : Try(Scalar, [ListWasEmpty]) -> Str
repr_scalar = |sample|
	match sample {
		Ok(row) => tuple([number(row.integer_value), number(row.real_value)])
		Err(_) => "None"
	}

repr_optional : ApiDocsRepr.Nonprinting, Try(Str, [KeyNotFound]) -> Str
repr_optional = |ranges, value|
	match value {
		Ok(text) => ObservatoryMath.quote(ranges, text)
		Err(_) => "None"
	}

repr_text_list : ApiDocsRepr.Nonprinting, List(Str) -> Str
repr_text_list = |ranges, values| "[${Str.join_with(values.map(|value| ObservatoryMath.quote(ranges, value)), ", ")}]"

tuple : List(Str) -> Str
tuple = |items| "(${Str.join_with(items, ", ")})"

sorted_text : List(Str) -> List(Str)
sorted_text = |text| text.sort_with(|a, b| compare_bytes(a.to_utf8(), b.to_utf8()))

compare_bytes : List(U8), List(U8) -> [Before, Same, After]
compare_bytes = |a, b|
	match (a, b) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else compare_bytes(xs, ys)
	}

secret_text = [
	"TASK_PAYLOAD_SECRET_178",
	"INPUT_PAYLOAD_SECRET_178",
	"FILE_PAYLOAD_SECRET_178",
	"HTTP_PAYLOAD_SECRET_178",
	"SQLITE_PAYLOAD_SECRET_178",
	"CMD_PAYLOAD_SECRET_178",
	"0x7fffdeadbeef178",
]

secret_bytes = secret_text.map(Str.to_utf8)

leaked_in_fixture_order : List(Str) -> List(Str)
leaked_in_fixture_order = |leaks| secret_text.keep_if(|sentinel| leaks.contains(sentinel))

## An unavailable scalar representation stays NULL rather than becoming zero.
expect {
	row : Try(Scalar, [InvalidJson(Str)])
	row = Json.parse("{\"integer_value\":null,\"real_value\":0.5}")
	match row {
		Ok(sample) =>
			expected_scalar(Ok(sample), Null, Real(0.5))
				and !expected_scalar(Ok(sample), Integer(0), Real(0.5))
				and repr_scalar(Ok(sample)) == "(None, 0.5)"
		Err(_) => False
	}
}

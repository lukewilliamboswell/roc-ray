package [] { cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }

import cli.Path
import ApiDocsRepr
import ObservatoryAnalyses
import ObservatoryCapture
import ObservatoryMath

## Read-only reports for finalized Observatory captures.
ObservatoryReport := [].{
	report! : Path, U64 => Try(Str, Error)
	report! = |path, limit| {
		capture = ObservatoryCapture.open!(path)?
		if !capture.tables.contains("cycles") {
			return Err(Failed("missing cycles table"))
		}
		_ = ObservatoryCapture.require_cycles(capture)?
		distribution = distribution!(capture)?
		slowest = cycles!(capture, limit)?
		callbacks = callbacks!(capture)?
		zones = zones!(capture)?
		analyses = ObservatoryAnalyses.lines!(capture)?
		health = health!(capture)?
		gaps = gaps!(capture)?
		schema = capture.metadata.get("schema_version") ?? "unknown"
		unavailable_sources = capture.metadata.get("unavailable_sources") ?? "none disclosed"
		heading = [
			"Observatory capture: ${path.display()}",
			"schema=${schema} detail=${meta(capture, "effective_detail")} cycles=${distribution.count.to_str()}",
			describe_environment(capture),
			"Unavailable sources: ${unavailable_sources}",
			latency_line(distribution),
			"Slowest cycles (top ${limit.to_str()}):",
		]
		lines = heading.concat(slowest).concat(callbacks).concat(zones).concat(analyses).append(health).concat(gaps)
		Ok(Str.join_with(lines, "\n"))
	}

	compare! : Path, Path => Try(Str, Error)
	compare! = |before, after| {
		first = ObservatoryCapture.open!(before)?
		_ = ObservatoryCapture.require_cycles(first)?
		old = distribution!(first)?
		second = ObservatoryCapture.open!(after)?
		_ = ObservatoryCapture.require_cycles(second)?
		new = distribution!(second)?
		old_configuration = configuration(first)
		new_configuration = configuration(second)
		if old_configuration != new_configuration {
			ranges = ApiDocsRepr.nonprinting({})
			earlier = repr_configuration(ranges, old_configuration)
			later = repr_configuration(ranges, new_configuration)
			return Err(Failed("captures use different target/backend/host/detail/recorder configurations; before=${earlier} after=${later}"))
		}
		median = delta(old.median, new.median)
		p95 = delta(old.p95, new.p95)
		p99 = delta(old.p99, new.p99)
		Ok("Before vs after: cycles=${old.count.to_str()}->${new.count.to_str()} median=${median} p95=${p95} p99=${p99}")
	}
}

Capture : ObservatoryCapture.Capture

Error : ObservatoryCapture.Error

Distribution : { count : U64, median : F64, p95 : F64, p99 : F64 }

distribution! : Capture => Try(Distribution, Error)
distribution! = |capture| {
	rows : List({ duration_ns : I64 })
	rows = ObservatoryCapture.query!(capture, "SELECT duration_ns FROM cycles", Json.parse)?
	values = rows.map(|row| row.duration_ns.to_i128())
	Ok({
		count: values.len(),
		median: ObservatoryMath.percentile(values, 0.5),
		p95: ObservatoryMath.percentile(values, 0.95),
		p99: ObservatoryMath.percentile(values, 0.99),
	})
}

latency_line : Distribution -> Str
latency_line = |stats| {
	if stats.count == 0 {
		return "Cycle latency: no cycle rows"
	}
	median = ObservatoryMath.millis(stats.median)
	p95 = ObservatoryMath.millis(stats.p95)
	p99 = ObservatoryMath.millis(stats.p99)
	"Cycle latency: median=${median}ms p95=${p95}ms p99=${p99}ms"
}

cycles! : Capture, U64 => Try(List(Str), Error)
cycles! = |capture, limit| {
	rows : List({ cycle : I64, duration_ns : I64, update_ns : I64, render_callback_ns : I64, task_executor_ns : I64, host_other_ns : I64 })
	rows = ObservatoryCapture.query!(
		capture,
		"SELECT cycle,duration_ns,update_ns,render_callback_ns,task_executor_ns,host_other_ns FROM cycles ORDER BY duration_ns DESC,cycle LIMIT ${limit.to_str()}",
		Json.parse,
	)?
	Ok(rows.map(|row|
		"  ${row.cycle.to_str()}: total=${ObservatoryMath.ms(row.duration_ns)}ms update=${ObservatoryMath.ms(row.update_ns)}ms render_callback=${ObservatoryMath.ms(row.render_callback_ns)}ms task_executor=${ObservatoryMath.ms(row.task_executor_ns)}ms host_other=${ObservatoryMath.ms(row.host_other_ns)}ms"))
}

callbacks! : Capture => Try(List(Str), Error)
callbacks! = |capture| {
	if !ObservatoryCapture.available(capture, "callback_summaries", "callback_summaries") {
		return Ok([])
	}
	rows : List({ name : Str, phase : I64, outcome : I64, count : I64, total : I64, maximum : I64 })
	rows = ObservatoryCapture.query!(
		capture,
		"SELECT coalesce(name,'') AS name,phase,outcome,count(*) AS count,sum(duration_ns) AS total,max(duration_ns) AS maximum FROM callback_summaries GROUP BY callback_summaries.name,phase,outcome ORDER BY count(*) DESC,callback_summaries.name,phase,outcome LIMIT 10",
		Json.parse,
	)?
	total = rows.fold(0.I128, |sum, row| sum + row.count.to_i128())
	lines = rows.map(
		|row| {
			name = if (row.name.is_empty()) "(unnamed)" else row.name
			"  ${name} phase=${row.phase.to_str()} outcome=${row.outcome.to_str()}: count=${row.count.to_str()} total=${ObservatoryMath.ms(row.total)}ms max=${ObservatoryMath.ms(row.maximum)}ms"
		},
	)
	Ok(lines.prepend("Callbacks: ${total.to_str()} callback(s) in displayed groups"))
}

zones! : Capture => Try(List(Str), Error)
zones! = |capture| {
	if !ObservatoryCapture.available(capture, "annotations", "annotations") {
		return Ok([])
	}
	rows : List({ name : Str, count : I64, wall : I64, active : I64, parked : I64, maximum : I64 })
	rows = ObservatoryCapture.query!(
		capture,
		"SELECT name,count(*) AS count,sum(wall_ns) AS wall,sum(active_ns) AS active,sum(parked_ns) AS parked,max(wall_ns) AS maximum FROM annotations WHERE kind=2 GROUP BY name ORDER BY sum(wall_ns) DESC,name LIMIT 10",
		Json.parse,
	)?
	total = rows.fold(0.I128, |sum, row| sum + row.count.to_i128())
	lines = rows.map(|row|
		"  ${row.name}: count=${row.count.to_str()} wall=${ObservatoryMath.ms(row.wall)}ms active=${ObservatoryMath.ms(row.active)}ms parked=${ObservatoryMath.ms(row.parked)}ms max=${ObservatoryMath.ms(row.maximum)}ms")
	Ok(lines.prepend("Zones: ${total.to_str()} completed zone(s)"))
}

health! : Capture => Try(Str, Error)
health! = |capture| {
	rows : List(
		{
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
			cpu_available : I64,
			cpu : I64,
		},
	)
	rows = ObservatoryCapture.query!(
		capture,
		"SELECT transactions,checkpoints,queue_high_water,output_bytes,omitted_events,rows_written,writer_failed,output_limited,writer_active_wall_ns,writer_idle_wall_ns,writer_cpu_ns IS NOT NULL AS cpu_available,coalesce(writer_cpu_ns,0) AS cpu FROM recorder_health WHERE id=1",
		Json.parse,
	)?
	match rows.first() {
		Ok(row) => {
			cpu = if (row.cpu_available == 0) "unavailable" else "${ObservatoryMath.ms(row.cpu)}ms"
			Ok("Recorder health: transactions=${row.transactions.to_str()} checkpoints=${row.checkpoints.to_str()} queue_high_water=${row.queue_high_water.to_str()} output_bytes=${row.output_bytes.to_str()} omissions=${row.omitted_events.to_str()} rows=${row.rows_written.to_str()} writer_failed=${row.writer_failed.to_str()} output_limited=${row.output_limited.to_str()} writer_active_wall=${ObservatoryMath.ms(row.writer_active_wall_ns)}ms writer_idle_wall=${ObservatoryMath.ms(row.writer_idle_wall_ns)}ms writer_cpu=${cpu}")
		}
		Err(_) => Ok("Recorder health: missing")
	}
}

gaps! : Capture => Try(List(Str), Error)
gaps! = |capture| {
	if !capture.tables.contains("recording_gaps") {
		return Ok([])
	}
	row : { count : I64 }
	row = ObservatoryCapture.query_one!(capture, "SELECT coalesce(sum(lost_count),0) AS count FROM recording_gaps", Json.parse)?
	Ok(["Recording gaps: ${row.count.to_str()} omitted event(s)"])
}

describe_environment : Capture -> Str
describe_environment = |capture|
	"Environment: RocRay=${meta(capture, "rocray_version")} Roc=${meta(capture, "roc_compiler_built_with")} target=${meta(capture, "target_profile")} backend=${meta(capture, "backend")} host=${meta(capture, "host_os")}/${meta(capture, "host_arch")} app=${meta(capture, "app_name")}"

meta : Capture, Str -> Str
meta = |capture, key| capture.metadata.get(key) ?? "unknown"

configuration : Capture -> List(Str)
configuration = |capture| {
	keys = ["app_name", "target_profile", "backend", "host_os", "host_arch", "effective_detail", "chunk_count", "summary_reserve", "max_output_bytes", "transaction_chunks"]
	keys.map(|key| meta(capture, key))
}

repr_configuration : ApiDocsRepr.Nonprinting, List(Str) -> Str
repr_configuration = |ranges, items| {
	quoted = items.map(|item| ObservatoryMath.quote(ranges, item))
	"(${Str.join_with(quoted, ", ")})"
}

delta : F64, F64 -> Str
delta = |old, new| {
	change = new - old
	sign = if (change < 0.0) "" else "+"
	"${ObservatoryMath.millis(old)}->${ObservatoryMath.millis(new)}ms delta=${sign}${ObservatoryMath.millis(change)}ms"
}

## A signed comparison retains the sign of a change that rounds to zero.
expect delta(1000.0, 600.0) == "0.001->0.001ms delta=-0.000ms"

## An equal distribution displays an explicit positive zero delta.
expect delta(500.0, 500.0) == "0.001->0.001ms delta=+0.000ms"

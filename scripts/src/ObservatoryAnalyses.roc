package [] { cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }

import ObservatoryCapture
import ObservatoryEvents
import ObservatoryMath

## Render the capture's demonstrated investigations in their reporting order.
ObservatoryAnalyses := [].{
	lines! : ObservatoryCapture.Capture => Try(List(Str), ObservatoryCapture.Error)
	lines! = |capture| {
		backend = backend!(capture)?
		marks = marks!(capture)?
		effects = effects!(capture)?
		allocation = allocation!(capture)?
		tasks = tasks!(capture)?
		queues = queues!(capture)?
		resources = resources!(capture)?
		latency = latency!(capture)?
		rendering = rendering!(capture)?
		["Demonstrated analyses:"].concat(backend).append(marks).concat(effects).concat(allocation).concat(tasks).append(queues).concat(resources).append(latency).append(rendering) |> Ok
	}
}

Capture : ObservatoryCapture.Capture

Error : ObservatoryCapture.Error

backend! : Capture => Try(List(Str), Error)
backend! = |capture| {
	if !ObservatoryCapture.available(capture, "gpu_facts", "backend_facts") {
		return Ok([
			"  Presentation budget: unavailable (gpu_facts absent)",
			"  Backend phases: unavailable (gpu_facts absent)",
		])
	}
	pacing : List({ name : Str, value_b : I64 })
	pacing = ObservatoryCapture.query!(capture, "SELECT name,value_b FROM gpu_facts WHERE kind=2 ORDER BY id LIMIT 1", Json.parse)?
	graphical : { supported : I64 }
	graphical = ObservatoryCapture.query_one!(capture, "SELECT EXISTS(SELECT 1 FROM gpu_facts WHERE kind=0 AND name='raylib_native') AS supported", Json.parse)?
	presentation = match pacing.first() {
		Ok({ name: "host_fps_cap", value_b }) if graphical.supported != 0 and value_b > 0 => {
			budget = 1_000_000_000.0 / value_b.to_f64()
			row : { count : I64 }
			row = ObservatoryCapture.query_one!(
				capture,
				"SELECT count(*) AS count FROM cycles c WHERE duration_ns>${budget.to_str()} AND EXISTS (SELECT 1 FROM gpu_facts p WHERE p.cycle=c.cycle AND p.kind=1 AND p.name='presentation_completed')",
				Json.parse,
			)?
			"${row.count.to_str()} cycle(s) over ${ObservatoryMath.millis(budget)}ms host cap"
		}
		_ => "unavailable (no enforceable numeric presentation budget recorded)"
	}
	phases : List({ name : Str, count : I64, total : I64, maximum : I64 })
	phases = ObservatoryCapture.query!(
		capture,
		"SELECT name,count(*) AS count,sum(duration_ns) AS total,max(duration_ns) AS maximum FROM gpu_facts WHERE kind BETWEEN 4 AND 7 GROUP BY name ORDER BY kind,name",
		Json.parse,
	)?
	details = phases.map(|row| "${row.name}: count=${row.count.to_str()} total=${ObservatoryMath.ms(row.total)}ms max=${ObservatoryMath.ms(row.maximum)}ms")
	Ok(["  Presentation budget: ${presentation}", "  Backend phases: ${joined(details, "unavailable (no phase facts)")}"])
}

marks! : Capture => Try(Str, Error)
marks! = |capture| {
	if !ObservatoryCapture.available(capture, "annotations", "annotations") {
		return Ok("  Marks around slow cycles: unavailable (annotations absent)")
	}
	rows : List({ cycle : I64, name : Str, timestamp_ns : I64 })
	rows = ObservatoryCapture.query!(
		capture,
		"SELECT a.cycle,a.name,a.timestamp_ns FROM annotations a WHERE a.kind=0 AND a.cycle IN (SELECT cycle FROM cycles ORDER BY duration_ns DESC LIMIT 10) ORDER BY a.timestamp_ns,a.id LIMIT 20",
		Json.parse,
	)?
	marks = rows.map(|row| "cycle=${row.cycle.to_str()} ${row.name}@${ObservatoryMath.ms(row.timestamp_ns)}ms")
	Ok("  Marks around slow cycles: ${joined(marks, "none")}")
}

Effect : { name : Str, duration_ns : I64, value_a : I64 }

effects! : Capture => Try(List(Str), Error)
effects! = |capture| {
	family = "hosted_effects"
	if !ObservatoryCapture.available(capture, family, family) {
		return Ok([ObservatoryCapture.unavailable(capture, family, "Effect tail/copy costs")])
	}
	rows : List(Effect)
	rows = ObservatoryCapture.query!(
		capture,
		"WITH ranked AS (SELECT name,max(duration_ns) AS maximum FROM hosted_effects GROUP BY name ORDER BY maximum DESC,name LIMIT 10) SELECT effects.name,effects.duration_ns,effects.value_a FROM hosted_effects effects JOIN ranked ON ranked.name=effects.name ORDER BY ranked.maximum DESC,ranked.name",
		Json.parse,
	)?
	groups = rows.fold(
		{ current: "", effects: [], lines: [] },
		|acc, row| {
			if acc.effects.is_empty() or row.name == acc.current {
				{ ..acc, current: row.name, effects: acc.effects.append(row) }
			} else {
				{ current: row.name, effects: [row], lines: acc.lines.append(effect_line(acc.current, acc.effects)) }
			}
		},
	)
	details = if (groups.effects.is_empty()) groups.lines else groups.lines.append(effect_line(groups.current, groups.effects))
	worker : { count : I64, worker : I64, external : I64 }
	worker = ObservatoryCapture.query_one!(
		capture,
		"SELECT count(*) AS count,coalesce(sum(worker_ns),0) AS worker,coalesce(sum(external_ns),0) AS external FROM hosted_effects WHERE worker_ns IS NOT NULL OR external_ns IS NOT NULL",
		Json.parse,
	)?
	intervals = if (worker.count == 0) "unavailable" else "count=${worker.count.to_str()} worker_total=${ObservatoryMath.ms(worker.worker)}ms external_total=${ObservatoryMath.ms(worker.external)}ms"
	Ok(["  Effect tail/copy costs: ${joined(details, "no events")}", "  Worker/external intervals: ${intervals}"])
}

effect_line : Str, List(Effect) -> Str
effect_line = |name, rows| {
	copied = rows.fold(0.I128, |total, row| total + row.value_a.to_i128())
	durations = rows.map(|row| row.duration_ns.to_i128())
	p95 = ObservatoryMath.millis(ObservatoryMath.percentile(durations, 0.95))
	maximum = ObservatoryMath.millis(ObservatoryMath.percentile(durations, 1.0))
	"${name}: count=${rows.len().to_str()} copied=${copied.to_str()}B p95=${p95}ms max=${maximum}ms"
}

allocation! : Capture => Try(List(Str), Error)
allocation! = |capture| {
	if !ObservatoryCapture.available(capture, "allocation_events", "allocation_lifecycle") {
		return Ok([ObservatoryCapture.unavailable(capture, "allocation_lifecycle", "Allocation lifetimes")])
	}
	rows : List(ObservatoryEvents.Allocation)
	rows = ObservatoryCapture.query!(capture, "SELECT subject_id,kind,timestamp_ns,bytes,prior_bytes,copied_bytes FROM allocation_events ORDER BY subject_id,timestamp_ns,id", Json.parse)?
	heavy : List({ cycle : I64, count : I64, amount : I64 })
	heavy = ObservatoryCapture.query!(
		capture,
		"SELECT cycle,count(*) AS count,coalesce(sum(CASE WHEN kind IN (0,2,3) THEN bytes ELSE 0 END),0) AS amount FROM allocation_events GROUP BY cycle ORDER BY 3 DESC,2 DESC,cycle LIMIT 10",
		Json.parse,
	)?
	cycles = heavy.map(|row| "cycle=${row.cycle.to_str()} events=${row.count.to_str()} allocated_or_resized=${row.amount.to_str()}B")
	Ok([ObservatoryEvents.allocation_line(rows), "  Allocation-heavy cycles: ${joined(cycles, "none")}"])
}

tasks! : Capture => Try(List(Str), Error)
tasks! = |capture| {
	if !ObservatoryCapture.available(capture, "task_events", "task_lifecycle") {
		return Ok([ObservatoryCapture.unavailable(capture, "task_lifecycle", "Task intervals")])
	}
	rows : List(ObservatoryEvents.Task)
	rows = ObservatoryCapture.query!(capture, "SELECT subject_id,kind,timestamp_ns FROM task_events ORDER BY subject_id,timestamp_ns,id", Json.parse)?
	Ok(ObservatoryEvents.task_lines(rows))
}

queues! : Capture => Try(Str, Error)
queues! = |capture| {
	if !ObservatoryCapture.available(capture, "queue_pressure", "queue_pressure") {
		return Ok(ObservatoryCapture.unavailable(capture, "queue_pressure", "Queue pressure"))
	}
	row : { saturation : I64, oldest : I64 }
	row = ObservatoryCapture.query_one!(capture, "SELECT coalesce(sum(kind=2),0) AS saturation,coalesce(max(duration_ns),0) AS oldest FROM queue_pressure", Json.parse)?
	Ok("  Queue pressure: saturations=${row.saturation.to_str()} oldest_age_max=${ObservatoryMath.ms(row.oldest)}ms")
}

resources! : Capture => Try(List(Str), Error)
resources! = |capture| {
	if !ObservatoryCapture.available(capture, "resource_lifecycle", "resource_lifecycle") {
		return Ok([ObservatoryCapture.unavailable(capture, "resource_lifecycle", "Resource destruction")])
	}
	destroyed : { count : I64, delay : I64 }
	destroyed = ObservatoryCapture.query_one!(
		capture,
		"SELECT count(*) AS count,coalesce(max(duration_ns),0) AS delay FROM resource_lifecycle WHERE kind=3",
		Json.parse,
	)?
	retained : { count : I64 }
	retained = ObservatoryCapture.query_one!(
		capture,
		"SELECT count(DISTINCT created.subject_id) AS count FROM resource_lifecycle created WHERE created.kind=0 AND NOT EXISTS (SELECT 1 FROM resource_lifecycle destroyed WHERE destroyed.subject_id=created.subject_id AND destroyed.kind=3)",
		Json.parse,
	)?
	Ok(["  Resource destruction: count=${destroyed.count.to_str()} delay_max=${ObservatoryMath.ms(destroyed.delay)}ms", "  Resources retained at shutdown: ${retained.count.to_str()}"])
}

latency! : Capture => Try(Str, Error)
latency! = |capture| {
	if !ObservatoryCapture.available(capture, "structural_latency", "structural_latency") {
		return Ok(ObservatoryCapture.unavailable(capture, "structural_latency", "Input-to-presentation"))
	}
	rows : List({ duration_ns : I64 })
	rows = ObservatoryCapture.query!(capture, "SELECT duration_ns FROM structural_latency WHERE name='input_to_presentation'", Json.parse)?
	values = rows.map(|row| row.duration_ns.to_i128())
	if !values.is_empty() {
		median = ObservatoryMath.millis(ObservatoryMath.percentile(values, 0.5))
		p95 = ObservatoryMath.millis(ObservatoryMath.percentile(values, 0.95))
		return Ok("  Input-to-presentation: count=${values.len().to_str()} median=${median}ms p95=${p95}ms")
	}
	upper : List({ duration_ns : I64 })
	upper = ObservatoryCapture.query!(capture, "SELECT duration_ns FROM structural_latency WHERE name='input_to_end_drawing_including_pacing'", Json.parse)?
	note = "  Input-to-presentation: unavailable (backend exposes only input-to-EndDrawing including pacing)"
	suffix = if upper.is_empty() {
		""
	} else {
		p95 = ObservatoryMath.millis(ObservatoryMath.percentile(upper.map(|row| row.duration_ns.to_i128()), 0.95))
		"; upper_bound_p95=${p95}ms"
	}
	Ok("${note}${suffix}")
}

rendering! : Capture => Try(Str, Error)
rendering! = |capture| {
	if !ObservatoryCapture.available(capture, "draw_summaries", "draw_observations") {
		return Ok(ObservatoryCapture.unavailable(capture, "draw_observations", "Rendering pressure"))
	}
	row : { count : I64, primary_count : I64, secondary_count : I64, total : I64 }
	row = ObservatoryCapture.query_one!(
		capture,
		"SELECT count(*) AS count,coalesce(sum(value_a),0) AS primary_count,coalesce(sum(value_b),0) AS secondary_count,coalesce(sum(duration_ns),0) AS total FROM draw_summaries WHERE name='public_draw_effects'",
		Json.parse,
	)?
	Ok("  Rendering pressure: events=${row.count.to_str()} primary_count=${row.primary_count.to_str()} secondary_count=${row.secondary_count.to_str()} total=${ObservatoryMath.ms(row.total)}ms")
}

joined : List(Str), Str -> Str
joined = |lines, fallback| if (lines.is_empty()) fallback else Str.join_with(lines, "; ")

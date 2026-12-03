import ObservatoryMath

## Sample statistics and Markdown rendering for the Observatory benchmark.
ObservatoryBenchmark := [].{
	modes : List(Str)
	modes = ["disabled", "summary", "standard", "full", "full_slow_writer"]

	Sample : {
		repetition : I64,
		order : U64,
		mode : Str,
		elapsed_ns : U64,
		frames : U64,
		cycles_per_second : F64,
		capture_bytes : U64,
		rows_written : I64,
		omitted_events : I64,
		drain_duration_ns : I64,
	}

	Summary : {
		samples : U64,
		median_wall_ns_per_cycle : F64,
		p95_wall_ns_per_cycle : F64,
		mad_wall_ns_per_cycle : F64,
		median_cycles_per_second : F64,
		median_capture_bytes_per_cycle : F64,
		median_rows_written : F64,
		median_omitted_events : F64,
		median_drain_duration_ns : F64,
		wall_ratio_to_disabled : F64,
	}

	summarize : List(Sample) -> Try(Dict(Str, Summary), [Failed(Str)])
	summarize = |samples| {
		disabled = samples.keep_if(|sample| sample.mode == "disabled")
		if disabled.is_empty() {
			return Err(Failed("no disabled benchmark samples"))
		}
		baseline = median(disabled.map(wall_per_cycle))
		if baseline <= 0.0 {
			return Err(Failed("disabled benchmark did not measure a positive wall duration"))
		}
		var $result = Dict.empty()
		for mode in modes {
			selected = samples.keep_if(|sample| sample.mode == mode)
			if selected.is_empty() {
				return Err(Failed("no benchmark samples for ${mode}"))
			}
			ordered = selected.map(wall_per_cycle).sort_with(order_float)
			count = ordered.len()
			middle = median_sorted(ordered)
			index = (95 * count + 99) / 100 - 1
			tail = ordered.get(index) ?? crash "Benchmark p95 index outside the sorted sample"
			summary = {
				samples: count,
				median_wall_ns_per_cycle: middle,
				p95_wall_ns_per_cycle: tail,
				mad_wall_ns_per_cycle: median(ordered.map(|value| F64.abs(value - middle))),
				median_cycles_per_second: median(selected.map(|sample| sample.cycles_per_second)),
				median_capture_bytes_per_cycle: median(selected.map(|sample| sample.capture_bytes.to_f64() / sample.frames.to_f64())),
				median_rows_written: median(selected.map(|sample| sample.rows_written.to_f64())),
				median_omitted_events: median(selected.map(|sample| sample.omitted_events.to_f64())),
				median_drain_duration_ns: median(selected.map(|sample| sample.drain_duration_ns.to_f64())),
				wall_ratio_to_disabled: middle / baseline,
			}
			$result = $result.insert(mode, summary)
		}
		Ok($result)
	}

	markdown : Dict(Str, Summary) -> Str
	markdown = |summary| {
		header = [
			"# RocRay Observatory benchmark",
			"",
			"Timing values are report-only. Semantic failures abort the run; machine-dependent ratios do not.",
			"",
			"| mode | samples | median ns/cycle | cycles/s | bytes/cycle | omitted | ratio to disabled |",
			"| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
		]
		lines = modes.keep_oks(
			|mode| {
				row = summary.get(mode)?
				elapsed = ObservatoryMath.fixed(row.median_wall_ns_per_cycle, One)
				rate = ObservatoryMath.fixed(row.median_cycles_per_second, One)
				bytes = ObservatoryMath.fixed(row.median_capture_bytes_per_cycle, One)
				omitted = ObservatoryMath.fixed(row.median_omitted_events, Whole)
				ratio = ObservatoryMath.fixed(row.wall_ratio_to_disabled, Three)
				Ok("| ${mode} | ${row.samples.to_str()} | ${elapsed} | ${rate} | ${bytes} | ${omitted} | ${ratio} |")
			},
		)
		Str.join_with(header.concat(lines).append(""), "\n")
	}
}

wall_per_cycle : ObservatoryBenchmark.Sample -> F64
wall_per_cycle = |sample| sample.elapsed_ns.to_f64() / sample.frames.to_f64()

median : List(F64) -> F64
median = |values| median_sorted(values.sort_with(order_float))

order_float : F64, F64 -> [Before, Same, After]
order_float = |a, b| if (a < b) Before else if (a > b) After else Same

median_sorted : List(F64) -> F64
median_sorted = |ordered| {
	count = ordered.len()
	mid = count / 2
	upper = ordered.get(mid) ?? crash "Benchmark median index outside the sorted sample"
	if count % 2 == 1 {
		upper
	} else {
		lower = ordered.get(mid - 1) ?? crash "Benchmark median index outside the sorted sample"
		(lower + upper) / 2.0
	}
}

fixture : Str, U64, U64 -> ObservatoryBenchmark.Sample
fixture = |mode, elapsed, bytes| {
	repetition: 0,
	order: 0,
	mode,
	elapsed_ns: elapsed,
	frames: 10,
	cycles_per_second: 10_000_000_000.0 / elapsed.to_f64(),
	capture_bytes: bytes,
	rows_written: 1,
	omitted_events: 0,
	drain_duration_ns: 0,
}

## The disabled baseline and measured byte rates use the same per-cycle denominators.
expect {
	samples = [fixture("disabled", 100, 0), fixture("summary", 120, 20), fixture("standard", 140, 30), fixture("full", 200, 50), fixture("full_slow_writer", 240, 60)]
	summary = ObservatoryBenchmark.summarize(samples)?
	disabled = summary.get("disabled")?
	full = summary.get("full")?
	standard = summary.get("standard")?
	disabled.median_wall_ns_per_cycle == 10.0 and full.wall_ratio_to_disabled == 2.0 and standard.median_capture_bytes_per_cycle == 3.0
}

## The report labels thresholds as report-only and keeps the established columns.
expect {
	summary = ObservatoryBenchmark.summarize(ObservatoryBenchmark.modes.map(|mode| fixture(mode, 100, 0)))?
	text = ObservatoryBenchmark.markdown(summary)
	text.contains("report-only") and text.contains("ratio to disabled") and text.contains("| full | 1 | 10.0 | 100000000.0 | 0.0 | 0 | 1.000 |")
}

## p95 selects the measured nearest rank, unlike the capture analyzer's interpolation.
expect {
	other = ObservatoryBenchmark.modes.keep_if(|mode| mode != "disabled").map(|mode| fixture(mode, 100, 0))
	summary = ObservatoryBenchmark.summarize(other.concat([fixture("disabled", 100, 0), fixture("disabled", 210, 0)]))?
	disabled = summary.get("disabled")?
	disabled.median_wall_ns_per_cycle == 15.5 and disabled.p95_wall_ns_per_cycle == 21.0 and disabled.mad_wall_ns_per_cycle == 5.5
}

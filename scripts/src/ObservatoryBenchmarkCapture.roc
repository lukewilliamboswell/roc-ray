package [] { cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }

import cli.Path
import ApiDocsRepr
import ObservatoryCapture
import ObservatoryMath

## Read the facts recorded by the benchmark's actual host process.
ObservatoryBenchmarkCapture := [].{
	Expected : { frames : U64, detail : Str, slow : Bool }
	Facts : { rows_written : I64, omitted_events : I64, drain_duration_ns : I64 }

	slow_writer_delay_ms : Str
	slow_writer_delay_ms = "25"

	facts! : Path, Expected => Try(Facts, ObservatoryCapture.Error)
	facts! = |path, expected| {
		pairs : List({ key : Str, value : Str })
		pairs = ObservatoryCapture.query_finalized!(path, "SELECT key,value FROM metadata", Json.parse)?
		metadata = pairs.fold(Dict.empty(), |dict, row| dict.insert(row.key, row.value))
		_ = validate_metadata(metadata, expected)?
		counts : List({ count : U64 })
		counts = ObservatoryCapture.query_finalized!(path, "SELECT count(*) AS count FROM cycles", Json.parse)?
		cycles = counts.first() ? |_| Failed("capture did not report a cycle count")
		_ = validate_cycles(cycles.count, expected)?
		rows : List({ rows_written : I64, omitted_events : I64 })
		rows = ObservatoryCapture.query_finalized!(path, "SELECT rows_written,omitted_events FROM recorder_health", Json.parse)?
		health = rows.first() ? |_| Failed("missing recorder health")
		drain_text = metadata.get("drain_duration_ns") ?? "0"
		drain = I64.from_str(drain_text.trim()) ? |_| Failed("invalid drain_duration_ns metadata")
		_ = validate_loss(metadata, health.omitted_events, expected.slow)?
		Ok({ rows_written: health.rows_written, omitted_events: health.omitted_events, drain_duration_ns: drain })
	}
}

validate_metadata : Dict(Str, Str), ObservatoryBenchmarkCapture.Expected -> Try({}, ObservatoryCapture.Error)
validate_metadata = |metadata, expected| {
	final = metadata.get("final_state")
	if metadata.get("clean_shutdown") != Ok("1") or final != Ok("complete") {
		shown = match final {
			Ok(text) => ObservatoryMath.quote(ApiDocsRepr.nonprinting({}), text)
			Err(_) => "None"
		}
		return Err(Failed("capture did not finalize cleanly: ${shown}"))
	}
	if metadata.get("requested_detail") != Ok(expected.detail) or metadata.get("effective_detail") != Ok(expected.detail) {
		return Err(Failed("capture detail does not match the benchmark mode"))
	}
	Ok({})
}

validate_cycles : U64, ObservatoryBenchmarkCapture.Expected -> Try({}, ObservatoryCapture.Error)
validate_cycles = |cycles, expected| {
	if !expected.slow and cycles != expected.frames {
		return Err(Failed("${expected.detail}: expected ${expected.frames.to_str()} cycles, recorded ${cycles.to_str()}"))
	}
	if expected.slow and (cycles == 0 or cycles > expected.frames) {
		return Err(Failed("slow-writer capture has invalid cycle count ${cycles.to_str()}"))
	}
	Ok({})
}

validate_loss : Dict(Str, Str), I64, Bool -> Try({}, ObservatoryCapture.Error)
validate_loss = |metadata, omitted, slow| {
	if slow {
		if metadata.get("benchmark_writer_delay_ms") != Ok(ObservatoryBenchmarkCapture.slow_writer_delay_ms) {
			return Err(Failed("slow-writer delay was not active in the recorder"))
		}
		if omitted == 0 {
			return Err(Failed("slow-writer run did not exercise bounded recorder loss"))
		}
	}
	Ok({})
}

## Expected loss still requires recorded frames and evidence that the recorder used the private delay.
expect {
	expected = { frames: 20, detail: "full", slow: True }
	metadata = Dict.empty().insert("benchmark_writer_delay_ms", "25")
	validate_loss(metadata, 7, True) == Ok({})
		and validate_loss(metadata, 0, True) == Err(Failed("slow-writer run did not exercise bounded recorder loss"))
		and validate_cycles(17, expected) == Ok({})
		and validate_cycles(0, expected) == Err(Failed("slow-writer capture has invalid cycle count 0"))
}

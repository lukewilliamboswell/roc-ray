import ObservatoryMath
import "AllocationProfiler.gdb" as debugger_template : Str

## Count the Roc allocation ABI and hosted entrypoints with the Linux debugger.
AllocationProfile := [].{
	ExitCode := [Reported(I128), Missing].{
		parser_for : _
		parser_for = |encoding| |state|
			match Json.parse_null(encoding, state) {
				Ok(rest) => Ok({ value: ExitCode.Missing, rest })
				Err(_) => Json.parse_i128(encoding, state).map_ok(|parsed| { value: ExitCode.Reported(parsed.value), rest: parsed.rest })
			}

		encoder_for : _
		encoder_for = |encoding| |status, state|
			match status {
				Missing => Json.encode_null(encoding, state)
				Reported(code) => Json.encode_i128(encoding, code, state)
			}
	}

	Stats : {
		render_calls : I128,
		alloc_calls : I128,
		alloc_bytes : I128,
		alloc_sizes : Dict(Str, I128),
		realloc_calls : I128,
		dealloc_calls : I128,
		unreadable_alloc_sizes : I128,
		host_calls : Dict(Str, I128),
		host_calls_total : I128,
		exit_code : ExitCode,
	}

	Steady : {
		measured_frames : I128,
		alloc_calls : I128,
		alloc_calls_per_frame : F64,
		alloc_bytes : I128,
		alloc_bytes_per_frame : F64,
		realloc_calls : I128,
		realloc_calls_per_frame : F64,
		dealloc_calls : I128,
		dealloc_calls_per_frame : F64,
		host_calls_total : I128,
		host_calls_total_per_frame : F64,
		alloc_sizes : Dict(Str, I128),
		host_calls : Dict(Str, I128),
		host_calls_per_frame : Dict(Str, F64),
	}

	Row : { example : Str, one_frame : Stats, many_frames : Stats, steady_state : Steady }

	size_register : Str -> Try(Str, [Unsupported(Str)])
	size_register = |machine|
		match lower_ascii(machine) {
			"x86_64" | "amd64" => Ok("$rdi")
			"aarch64" | "arm64" => Ok("$x0")
			unsupported => Err(Unsupported(unsupported))
		}

	hosted_symbols : Str -> List(Str)
	hosted_symbols = |symbols| {
		prefixes = [
			"roc_audio_",
			"roc_draw_",
			"roc_app_",
			"roc_keys_",
			"roc_random_",
			"roc_shader_",
			"roc_store_",
			"roc_text_",
			"roc_texture_",
			"roc_window_",
			"roc_mouse_",
			"roc_tilemap_",
		]
		found = symbols.split_on("\n").keep_oks(
			|line| {
				parts = line.replace_each("\t", " ").split_on(" ").keep_if(|part| !part.is_empty())
				symbol = parts.last()?.trim()
				if (prefixes.any(|prefix| symbol.starts_with(prefix))) Ok(symbol) else Err(OutOfBounds)
			},
		)
		Set.from_list(found).to_list().sort_with(by_name)
	}

	gdb_commands : { frames : U64, register : Str, symbols : List(Str) } -> Str
	gdb_commands = |{ frames, register, symbols }| {
		symbol_list = Str.join_with(symbols.map(Json.to_str), ", ")
		debugger_template.replace_each("@SIZE_REGISTER@", register).replace_each("@FRAMES@", frames.to_str()).replace_each("@HOST_SYMBOLS@", "[${symbol_list}]")
	}

	parse_run : { binary : Str, stdout : Str, stderr : Str } -> Try(Stats, [Failed(Str)])
	parse_run = |{ binary, stdout, stderr }| {
		line = stdout.split_on("\n").find_last(|candidate| candidate.starts_with(marker)) ? |_| {
			detail =
				if !stderr.trim().is_empty() {
					stderr.trim()
				} else if !stdout.trim().is_empty() {
					stdout.trim()
				} else {
					"no GDB output"
				}
			Failed("GDB did not produce allocation stats for ${binary}:\n${detail}")
		}
		stats : Stats
		stats = Json.parse(line.drop_prefix(marker).trim()) ? |_| Failed("GDB produced invalid allocation stats for ${binary}")
		_ =
			match stats.exit_code {
				Reported(0) => Ok({})
				Reported(code) => Err(Failed("${binary} exited with code ${code.to_str()}"))
				Missing => Err(Failed("${binary} exited with code None"))
			}?
		if stats.unreadable_alloc_sizes != 0 {
			return Err(Failed("could not read ${stats.unreadable_alloc_sizes.to_str()} allocation sizes while profiling ${binary}"))
		}
		Ok(stats)
	}

	subtract_startup : Stats, Stats -> Try(Steady, [Failed(Str)])
	subtract_startup = |one, many| {
		measured_frames = many.render_calls - one.render_calls
		if measured_frames <= 0 {
			return Err(Failed("profiler did not observe a positive render-frame delta"))
		}
		per_frame = |delta| divide(delta, measured_frames)
		alloc_calls = many.alloc_calls - one.alloc_calls
		alloc_bytes = many.alloc_bytes - one.alloc_bytes
		realloc_calls = many.realloc_calls - one.realloc_calls
		dealloc_calls = many.dealloc_calls - one.dealloc_calls
		host_calls_total = many.host_calls_total - one.host_calls_total
		host_calls = histogram_delta(one.host_calls, many.host_calls)
		rates = host_calls.to_list().map(|(symbol, count)| (symbol, per_frame(count))) |> Dict.from_list
		Ok({
			measured_frames,
			alloc_calls,
			alloc_calls_per_frame: per_frame(alloc_calls),
			alloc_bytes,
			alloc_bytes_per_frame: per_frame(alloc_bytes),
			realloc_calls,
			realloc_calls_per_frame: per_frame(realloc_calls),
			dealloc_calls,
			dealloc_calls_per_frame: per_frame(dealloc_calls),
			host_calls_total,
			host_calls_total_per_frame: per_frame(host_calls_total),
			alloc_sizes: histogram_delta(one.alloc_sizes, many.alloc_sizes),
			host_calls,
			host_calls_per_frame: rates,
		})
	}

	table : List(Row), Bool -> Str
	table = |rows, show_sizes| {
		header = [
			"Steady-state Roc allocation and hosted-call traffic (startup subtracted; normalized by observed render calls)",
			"${left("example", 16)} ${right("allocs/frame", 12)} ${right("bytes/frame", 12)} ${right("reallocs/frame", 15)} ${right("host calls/frame", 16)}",
		]
		Str.join_with(header.concat(rows.join_map(|row| row_lines(row, show_sizes))), "\n")
	}

	by_name : Str, Str -> [Before, Same, After]
	by_name = |a, b| compare_bytes(a.to_utf8(), b.to_utf8())
}

marker = "ROC_ALLOC_STATS "

lower_ascii : Str -> Str
lower_ascii = |value|
	Str.from_utf8_lossy(value.to_utf8().map(|byte| if (byte >= 'A' and byte <= 'Z') byte + 32 else byte))

histogram_delta : Dict(Str, I128), Dict(Str, I128) -> Dict(Str, I128)
histogram_delta = |one, many| {
	keys = Set.from_list(one.keys().concat(many.keys())).to_list()
	keys.fold(
		Dict.empty(),
		|acc, key| {
			change = (many.get(key) ?? 0) - (one.get(key) ?? 0)
			if (change == 0) acc else acc.insert(key, change)
		},
	)
}

divide : I128, I128 -> F64
divide = |count, frames| count.to_f64() / frames.to_f64()

row_lines : AllocationProfile.Row, Bool -> List(Str)
row_lines = |row, show_sizes| {
	steady = row.steady_state
	allocs = right(ObservatoryMath.fixed(steady.alloc_calls_per_frame, Three), 12)
	bytes = right(ObservatoryMath.fixed(steady.alloc_bytes_per_frame, One), 12)
	reallocs = right(ObservatoryMath.fixed(steady.realloc_calls_per_frame, Three), 15)
	host = right(ObservatoryMath.fixed(steady.host_calls_total_per_frame, Three), 16)
	main_line = "${left(row.example, 16)} ${allocs} ${bytes} ${reallocs} ${host}"
	if !show_sizes {
		return [main_line]
	}
	sizes = steady.alloc_sizes.to_list().sort_with(by_size).map(|(size, count)| "${size} B x ${shown_rate(count, steady.measured_frames)}/frame")
	host_histogram = steady.host_calls.to_list().sort_with(|(a, _), (b, _)| AllocationProfile.by_name(a, b)).map(|(symbol, count)| "${symbol} x ${shown_rate(count, steady.measured_frames)}/frame")
	[main_line, "  sizes: ${histogram_text(sizes)}", "  hosted: ${histogram_text(host_histogram)}"]
}

shown_rate : I128, I128 -> Str
shown_rate = |count, frames| ObservatoryMath.fixed(divide(count, frames), Three)

histogram_text : List(Str) -> Str
histogram_text = |values| if (values.is_empty()) "none" else Str.join_with(values, ", ")

by_size : (Str, I128), (Str, I128) -> [Before, Same, After]
by_size = |(a, _), (b, _)| {
	first = I128.from_str(a) ?? 0
	second = I128.from_str(b) ?? 0
	if (first < second) Before else if (first > second) After else AllocationProfile.by_name(a, b)
}

compare_bytes : List(U8), List(U8) -> [Before, Same, After]
compare_bytes = |a, b|
	match (a, b) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else compare_bytes(xs, ys)
	}

left : Str, U64 -> Str
left = |text, width| text.concat(padding(text, width))

right : Str, U64 -> Str
right = |text, width| padding(text, width).concat(text)

padding : Str, U64 -> Str
padding = |text, width| {
	length = text.to_utf8().count_if(|byte| byte.bitwise_and(0xC0) != 0x80)
	Str.join_with(List.repeat(" ", width.minus_saturated(length)), "")
}

## Match the debugger's register names and collect only the known hosted namespace.
expect AllocationProfile.size_register("AMD64") == Ok("$rdi") and AllocationProfile.size_register("aarch64") == Ok("$x0")

## Sort and deduplicate symbols, keeping the twelve measured families.
expect AllocationProfile.hosted_symbols("0000000a T roc_store_open\n0000000b T\troc_app_exit\n T roc_alloc\n T roc_store_open\n T roc_trace_begin\n") == ["roc_app_exit", "roc_store_open"]

## Use the final marker and report an unobserved inferior exit without treating it as success.
expect {
	stats = "{\"render_calls\":1,\"alloc_calls\":2,\"alloc_bytes\":4,\"alloc_sizes\":{},\"realloc_calls\":0,\"dealloc_calls\":0,\"unreadable_alloc_sizes\":0,\"host_calls\":{},\"host_calls_total\":0,\"exit_code\":null}"
	match AllocationProfile.parse_run({ binary: "main", stdout: "ROC_ALLOC_STATS {}\nROC_ALLOC_STATS ${stats}\n", stderr: "earlier log" }) {
		Err(Failed(reason)) => reason == "main exited with code None"
		Ok(_) => False
	}
}

## Normalize by the observed render delta, retain negative changes and drop matching buckets.
expect {
	start : AllocationProfile.Stats
	start = {
		render_calls: 1,
		alloc_calls: 4,
		alloc_bytes: 132,
		alloc_sizes: Dict.from_list([("2", 2), ("64", 2)]),
		realloc_calls: 3,
		dealloc_calls: 1,
		unreadable_alloc_sizes: 0,
		host_calls: Dict.from_list([("roc_app_args", 3), ("roc_draw_text", 5)]),
		host_calls_total: 8,
		exit_code: AllocationProfile.ExitCode.Reported(0),
	}
	finish = {
		..start,
		render_calls: 9,
		alloc_calls: 6,
		alloc_bytes: 1158,
		alloc_sizes: Dict.from_list([("2", 1), ("4", 1), ("64", 2), ("1024", 1)]),
		realloc_calls: 1,
		dealloc_calls: 5,
		host_calls: Dict.from_list([("roc_app_args", 3), ("roc_draw_text", 2), ("roc_tilemap_load", 9)]),
		host_calls_total: 14,
	}
	steady = AllocationProfile.subtract_startup(start, finish)?
	steady.measured_frames == 8
		and steady.alloc_calls_per_frame == 0.25
		and steady.alloc_sizes.get("2") == Ok(-1)
		and !steady.alloc_sizes.contains("64")
		and steady.realloc_calls_per_frame == -0.25
		and steady.host_calls_per_frame.get("roc_tilemap_load") == Ok(1.125)
		and !steady.host_calls.contains("roc_app_args")
}

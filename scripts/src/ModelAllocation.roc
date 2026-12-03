## Parse native allocator reports and check the model's steady-state allocation.
import ObservatoryMath

ModelAllocation := [].{
	Row : { cycle : U64, update_bytes : U64, update_allocs : U64 }
	Error : [MissingRows, TooFewSteadyFrames(U64), InvalidAllocatorRow]
	Mode : [Check, Characterize, Report]

	patterns = [
		{ name: "set", description: "List.set one element of the model's list" },
		{ name: "append", description: "grow a model list by one element a frame" },
		{ name: "noop", description: "return the model untouched (the frame's floor)" },
		{ name: "set_fallback", description: "as set, but the Err branch names model.points again" },
		{ name: "set_twice", description: "two chained List.set calls on the model's list" },
		{ name: "set_literal", description: "as set, rebuilding the record without ..model" },
		{ name: "local_set", description: "List.set a list built inside update, never in the model" },
		{ name: "local_boxed", description: "as local_set, through a Box round trip" },
	]

	## The legacy matcher ignores unrelated lines and excludes startup cycles.
	steady_rows : Str, I64 -> Try(List(Row), Error)
	steady_rows = |stderr, warmup| {
		rows = stderr.split_on("\n").keep_oks(parse_row)
		if rows.is_empty() {
			return Err(MissingRows)
		}
		steady = rows.keep_if(|row| row.cycle.to_i128() >= warmup.to_i128())
		if (steady.len() < 8) Err(TooFewSteadyFrames(steady.len())) else Ok(steady)
	}

	## Median of the update allocation, truncating a half-byte like the old report.
	bytes_per_frame : List(Row) -> U64
	bytes_per_frame = |rows| {
		{ lower, upper } = middle(rows.map(|row| row.update_bytes))
		lower + (upper - lower) // 2
	}

	## One description row from the complete allocation report.
	report_row : { name : Str, description : Str }, List(Row) -> Str
	report_row = |{ name, description }, rows| {
		bytes = bytes_per_frame(rows).to_str()
		middle_counts = middle(rows.map(|row| row.update_allocs))
		count = (middle_counts.lower.to_f64() / 2.0) + (middle_counts.upper.to_f64() / 2.0)
		allocs = ObservatoryMath.fixed(count, Whole)
		"${name}${spaces(14, name)} ${spaces(12, bytes)}${bytes} ${spaces(13, allocs)}${allocs}  ${description}"
	}

	report_heading = "pattern         bytes/frame  allocs/frame  description"

	summary : { setting : List(Row), appending : List(Row) } -> Str
	summary = |{ setting, appending }| {
		set_bytes = bytes_per_frame(setting)
		append_bytes = bytes_per_frame(appending)
		copies = set_bytes.to_f64() / copy_size.to_f64()
		# Keep the two decimal places shown by the standalone Python probe.
		cents = hundredths(copies)
		fraction = (cents % 100).to_str()
		digits = if (fraction.count_utf8_bytes() == 1) "0${fraction}" else fraction
		"steady-state update allocation: set=${set_bytes.to_str()} bytes/frame (${(cents // 100).to_str()}.${digits} copies of the list), append=${append_bytes.to_str()} bytes/frame"
	}

	check : { setting : List(Row), appending : List(Row), mode : Mode, windows : Bool } -> List(Str)
	check = |{ setting, appending, mode, windows }| match mode {
		Check => in_place("set", bytes_per_frame(setting)).concat(in_place("append", bytes_per_frame(appending)))
		Characterize => copies_once(bytes_per_frame(setting)).concat(append_growth(appending, windows))
		Report => []
	}
}

copy_size = 4_000_000.U64

parse_row : Str -> Try(ModelAllocation.Row, ModelAllocation.Error)
parse_row = |line|
	match line.trim().split_on(" ") {
		["[roc-ray-alloc]", cycle, allocated, allocations, frees, freed, update_bytes, update_allocs, ..] => {
			cycle_num = counter(cycle, "cycle=")?
			_ = counter(allocated, "alloc_bytes=")?
			_ = counter(allocations, "allocs=")?
			_ = counter(frees, "frees=")?
			_ = counter(freed, "free_bytes=")?
			bytes = counter(update_bytes, "update_bytes=")?
			# The legacy regex does not anchor the last counter to the end.
			if !update_allocs.starts_with("update_allocs=") {
				return Err(InvalidAllocatorRow)
			}
			final = update_allocs.drop_prefix("update_allocs=").to_utf8()
			digit_count = final.find_first_index(|byte| byte < '0' or byte > '9') ?? final.len()
			count = U64.from_str(Str.from_utf8_lossy(final.take_first(digit_count))) ? |_| InvalidAllocatorRow
			Ok({ cycle: cycle_num, update_bytes: bytes, update_allocs: count })
		}
		_ => Err(InvalidAllocatorRow)
	}

counter : Str, Str -> Try(U64, ModelAllocation.Error)
counter = |token, prefix| {
	if !token.starts_with(prefix) {
		return Err(InvalidAllocatorRow)
	}
	digits = token.drop_prefix(prefix)
	if digits.is_empty() or !digits.to_utf8().all(|digit| digit >= '0' and digit <= '9') {
		return Err(InvalidAllocatorRow)
	}
	U64.from_str(digits).map_err(|_| InvalidAllocatorRow)
}

middle : List(U64) -> { lower : U64, upper : U64 }
middle = |values| {
	if values.is_empty() {
		crash "ModelAllocation.middle: missing steady rows"
	}
	ordered = values.sort()
	# Only steady samples of at least eight rows reach measurement reporting.
	lower = ordered.get((ordered.len() - 1) // 2) ?? crash "ModelAllocation.middle: missing steady rows"
	upper = ordered.get(ordered.len() // 2) ?? crash "ModelAllocation.middle: missing steady rows"
	{ lower, upper }
}

# Inspect the binary64 value before decimal rounding so an intermediate
# multiplication by 100 cannot turn a near midpoint into an exact tie.
hundredths : F64 -> U128
hundredths = |copies| {
	bits = copies.to_bits()
	exponent = bits.shr_wrap(52).bitwise_and(0x7FF)
	if exponent == 0 {
		return 0
	}
	# An unsigned byte count divided by four million has exponent < 1075.
	shift = 1075 - exponent
	if shift >= 128 {
		return 0
	}
	significand = bits.bitwise_and(0x000F_FFFF_FFFF_FFFF).bitwise_or(0x0010_0000_0000_0000).to_u128()
	scaled = significand * 100
	whole = scaled.shr_wrap(shift.to_u8_wrap())
	half = (1.U128).shl_wrap((shift - 1).to_u8_wrap())
	remainder = scaled.bitwise_and(2 * half - 1)
	if (remainder > half or (remainder == half and whole % 2 == 1)) whole + 1 else whole
}

spaces : U64, Str -> Str
spaces = |width, text| Str.repeat(" ", width.minus_saturated(text.count_utf8_bytes()))

in_place : Str, U64 -> List(Str)
in_place = |pattern, measured|
	if measured > 16_384 {
		["${pattern}: ${measured.to_str()} bytes allocated per frame exceeds the in-place budget of 16384 bytes"]
	} else {
		[]
	}

copies_once : U64 -> List(Str)
copies_once = |measured|
	if measured > copy_size * 3 // 2 {
		["set: ${measured.to_str()} bytes per frame is more than one copy of the list (4000000); something now copies the model more than once a frame"]
	} else if measured < copy_size // 2 {
		["set: ${measured.to_str()} bytes per frame is less than one copy of the list (4000000); the model's collections are unique. This is the wanted outcome and the default mode checks it -- --characterize only describes the copying behaviour that preceded it"]
	} else {
		[]
	}

append_growth : List(ModelAllocation.Row), Bool -> List(Str)
append_growth = |rows, windows| {
	first = rows.first() ?? crash "ModelAllocation.append_growth: missing steady rows"
	last = rows.last() ?? crash "ModelAllocation.append_growth: missing steady rows"
	span = last.cycle.to_i128() - first.cycle.to_i128()
	growth = last.update_bytes.to_i128() - first.update_bytes.to_i128()
	expected = if (windows) 0 else span * 4
	if growth == expected {
		[]
	} else {
		["append: cost grew ${growth.to_str()} bytes over ${span.to_str()} frames, expected ${expected.to_str()} on this target. The append allocation pattern changed; recheck whether the model still incurs exactly one list copy per frame"]
	}
}

line = "[roc-ray-alloc] cycle=42 alloc_bytes=99 allocs=10 frees=2 free_bytes=44 update_bytes=13 update_allocs=5"

## Validate all numeric fields and preserve the legacy trailing-text match.
expect {
	{
		valid: parse_row("  ${line}suffix "),
		missing: parse_row("startup values"),
		bad_count: parse_row(line.replace_each("free_bytes=44", "free_bytes=x")),
	} == {
		valid: Ok({ cycle: 42, update_bytes: 13, update_allocs: 5 }),
		missing: Err(InvalidAllocatorRow),
		bad_count: Err(InvalidAllocatorRow),
	}
}

## An absent trace and an undersized post-warmup sample matter separately.
expect {
	{
		absent: ModelAllocation.steady_rows("header only", 10),
		warming: ModelAllocation.steady_rows(line, 43),
		exact: ModelAllocation.steady_rows(Str.repeat("${line}\n", 8), 42).map_ok(List.len),
	} == { absent: Err(MissingRows), warming: Err(TooFewSteadyFrames(0)), exact: Ok(8) }
}

## Medians of even samples truncate fractional update bytes.
expect ModelAllocation.bytes_per_frame([4, 12, 9, 8].map(|value| { cycle: 1, update_bytes: value, update_allocs: 1 })) == 8

## The in-place budget accepts the boundary and rejects one additional byte.
expect [16384, 16385].map(|size| in_place("set", size)) == [[], ["set: 16385 bytes allocated per frame exceeds the in-place budget of 16384 bytes"]]

## Characterization distinguishes the fixed list, one copy, and excess copies.
expect [1, 4000000, 6000001].map(|size| copies_once(size).is_empty()) == [Bool.False, Bool.True, Bool.False]

## Append growth is four bytes per cycle on Unix and constant on Windows.
expect {
	rows = [{ cycle: 10, update_bytes: 100, update_allocs: 1 }, { cycle: 17, update_bytes: 128, update_allocs: 1 }]
	{ unix: append_growth(rows, Bool.False), windows: append_growth(rows, Bool.True).is_empty() }
		== { unix: [], windows: Bool.False }
}

## Match Python's binary64 rounding on both sides of decimal half values.
expect [20_000.U64, 60_000, 100_000, 140_000, 180_000].map(|bytes| hundredths(bytes.to_f64() / copy_size.to_f64())) == [1, 1, 3, 4, 4]

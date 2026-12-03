## Check the E1M1 native headless performance budget using host allocation logs.
DoomPerformance := [].{
	Measurement : { maximum : U64, average : U64, idle : U64, rate : F64 }

	measure : Str, U64, U64 -> Try(Measurement, Str)
	measure = |stderr, frames, elapsed_ns| {
		if frames < 3 {
			return Err("at least 3 cycles are required to measure idle update")
		}
		if elapsed_ns == 0 {
			return Err("could not measure a positive elapsed duration")
		}
		rows = stderr.split_on("\n").keep_oks(row)
		count = rows.len()
		if count != frames {
			return Err("measured ${count.to_str()} cycles, expected ${frames.to_str()}")
		}
		maximum = rows.fold(0, |largest, sample| largest.max(sample.total))
		sum = rows.fold(0.U128, |total, sample| total + sample.total.to_u128())
		idle = rows.drop_first(2).fold(18_446_744_073_709_551_615.U64, |smallest, sample| smallest.min(sample.update))
		rate = count.to_f64() / (elapsed_ns.to_f64() / 1_000_000_000)
		Ok({ maximum, average: (sum / count.to_u128()).to_u64_wrap(), idle, rate })
	}

	report : Measurement -> Str
	report = |{ maximum, average, idle, rate }|
		"Doom native: ${one_decimal(rate)} cycles/s, max=${maximum.to_str()} B, average=${average.to_str()} B, idle-update=${idle.to_str()} B"

	check : Measurement -> Try({}, Str)
	check = |{ maximum, average, idle, rate }| {
		if maximum > 28 * 1024 * 1024 {
			return Err("cycle exceeds 29360128 byte bound")
		}
		if average > 16 * 1024 * 1024 {
			return Err("average exceeds 16777216 byte bound")
		}
		if idle > 1024 * 1024 {
			return Err("retained idle update exceeds 1048576 byte bound")
		}
		if rate < 30.0 {
			return Err("${one_decimal(rate)} cycles/s is below 30.0 headless floor")
		}
		Ok({})
	}
}

one_decimal : F64 -> Str
one_decimal = |rate| {
	tenths = (rate * 10).round_to_u64_try() ?? 18_446_744_073_709_551_615.U64
	whole = tenths / 10
	fraction = tenths % 10
	"${whole.to_str()}.${fraction.to_str()}"
}

row : Str -> Try({ total : U64, update : U64 }, [Invalid])
row = |line| {
	{ after: sample, .. } = line.split_first("[roc-ray-alloc] cycle=") ? |_| Invalid
	{ before: cycle, after: rest } = sample.split_first(" alloc_bytes=") ? |_| Invalid
	_ = integer(cycle)?
	{ before: total_text, after: details } = rest.split_first(" ") ? |_| Invalid
	{ after: update_text, .. } = details.split_first("update_bytes=") ? |_| Invalid
	total = integer(total_text)?
	update = integer(number_prefix(update_text))?
	Ok({ total, update })
}

number_prefix : Str -> Str
number_prefix = |text| {
	bytes = text.to_utf8()
	var $length = 0
	for byte in bytes {
		if !digit(byte) {
			break
		}
		$length = $length + 1
	}
	Str.from_utf8_lossy(bytes.take_first($length))
}

digit : U8 -> Bool
digit = |byte| byte >= 48 and byte <= 57

integer : Str -> Try(U64, [Invalid])
integer = |text| {
	if !text.to_utf8().all(digit) {
		return Err(Invalid)
	}
	U64.from_str(text).map_err(|_| Invalid)
}

## Warming cycles count toward peak and average, but not the retained idle sample.
expect {
	log = "[roc-ray-alloc] cycle=0 alloc_bytes=12 allocs=1 update_bytes=2\nnoise\n[roc-ray-alloc] cycle=1 alloc_bytes=18 allocs=1 update_bytes=1\n[roc-ray-alloc] cycle=2 alloc_bytes=5 allocs=1 update_bytes=4 update_allocs=1"
	DoomPerformance.measure(log, 3, 100_000_000) == Ok({ maximum: 18, average: 11, idle: 4, rate: 30.0 })
}

## Each budget has a distinct diagnostic, and equality is accepted.
expect {
	limit = { maximum: 29360128, average: 16777216, idle: 1048576, rate: 30.0 }
	[
		DoomPerformance.check(limit),
		DoomPerformance.check({ ..limit, maximum: 29360129 }),
		DoomPerformance.check({ ..limit, average: 16777217 }),
		DoomPerformance.check({ ..limit, idle: 1048577 }),
		DoomPerformance.check({ ..limit, rate: 29.875 }),
	] == [
		Ok({}),
		Err("cycle exceeds 29360128 byte bound"),
		Err("average exceeds 16777216 byte bound"),
		Err("retained idle update exceeds 1048576 byte bound"),
		Err("29.9 cycles/s is below 30.0 headless floor"),
	]
}

## Partial, non-decimal and unrelated diagnostics do not count as cycle rows.
expect DoomPerformance.measure("[roc-ray-alloc] cycle=0 alloc_bytes=3 update_bytes=x\n[roc-ray-alloc] cycle=-1 alloc_bytes=0 allocs=1 update_bytes=0", 3, 1) == Err("measured 0 cycles, expected 3")

import ObservatoryMath

## Reconstruct intervals from the recorder's subject-ordered event streams.
ObservatoryEvents := [].{
	Allocation : { subject_id : I64, kind : I64, timestamp_ns : I64, bytes : I64, prior_bytes : I64, copied_bytes : I64 }

	allocation_line : List(Allocation) -> Str
	allocation_line = |rows| {
		var $starts = Dict.empty()
		var $sizes = Dict.empty()
		var $lifetimes = []
		var $moves = 0.U64
		var $in_place = 0.U64
		var $copied = 0.I128
		var $live = 0.I128
		var $peak = 0.I128
		for event in rows {
			subject = event.subject_id
			size = event.bytes.to_i128()
			prior = event.prior_bytes.to_i128()
			match event.kind {
				0 => {
					if !$starts.contains(subject) {
						$starts = $starts.insert(subject, event.timestamp_ns)
					}
					$sizes = $sizes.insert(subject, size)
					$live = $live + size
				}
				2 | 3 => {
					if event.kind == 2 {
						$moves = $moves + 1
						$copied = $copied + event.copied_bytes.to_i128()
					} else {
						$in_place = $in_place + 1
					}
					$live = $live + size - ($sizes.get(subject) ?? prior)
					$sizes = $sizes.insert(subject, size)
				}
				1 =>
					match $starts.get(subject) {
						Ok(start) => {
							$lifetimes = $lifetimes.append(event.timestamp_ns.to_i128() - start.to_i128())
							$starts = $starts.remove(subject)
							$live = $live - ($sizes.get(subject) ?? prior)
							$sizes = $sizes.remove(subject)
						}
						Err(_) => {}
					}
				_ => {}
			}
			$peak = I128.max($peak, $live)
		}
		median = ObservatoryMath.millis(ObservatoryMath.percentile($lifetimes, 0.5))
		"  Allocation lifetimes: completed=${$lifetimes.len().to_str()} median=${median}ms realloc_moves=${$moves.to_str()} realloc_in_place=${$in_place.to_str()} copied=${$copied.to_str()}B live=${$live.to_str()}B peak=${$peak.to_str()}B survivors=${$starts.len().to_str()}"
	}

	Task : { subject_id : I64, kind : I64, timestamp_ns : I64 }

	task_lines : List(Task) -> List(Str)
	task_lines = |events| {
		var $started = Dict.empty()
		var $suspended = Dict.empty()
		var $completed = Dict.empty()
		var $active = []
		var $parked = []
		var $delivery = []
		for event in events {
			subject = event.subject_id
			time = event.timestamp_ns.to_i128()
			match event.kind {
				2 => {
					$started = $started.insert(subject, time)
				}
				3 | 5 => {
					($started, $active) = close_interval($started, $active, { subject, time })
					if event.kind == 3 {
						$suspended = $suspended.insert(subject, time)
					} else {
						$completed = $completed.insert(subject, time)
					}
				}
				4 => {
					($suspended, $parked) = close_interval($suspended, $parked, { subject, time })
					$started = $started.insert(subject, time)
				}
				6 => {
					($completed, $delivery) = close_interval($completed, $delivery, { subject, time })
				}
				_ => {}
			}
		}
		active = median_ms($active)
		parked = median_ms($parked)
		delivery = median_ms($delivery)
		longest = match $active.first() {
			Ok(first) => "${ObservatoryMath.millis($active.fold(first, I128.max).to_f64())}ms"
			Err(_) => "unavailable"
		}
		[
			"  Task intervals: active_median=${active}ms parked_median=${parked}ms delivery_median=${delivery}ms",
			"  Longest task turn: ${longest}",
		]
	}
}

close_interval : Dict(I64, I128), List(I128), { subject : I64, time : I128 } -> (Dict(I64, I128), List(I128))
close_interval = |starts, intervals, { subject, time }|
	match starts.get(subject) {
		Ok(start) => (starts.remove(subject), intervals.append(time - start))
		Err(_) => (starts, intervals)
	}

median_ms : List(I128) -> Str
median_ms = |values| ObservatoryMath.millis(ObservatoryMath.percentile(values, 0.5))

## Ignore unmatched end events and keep empty task samples distinct from a longest recorded turn.
expect ObservatoryEvents.task_lines([{ subject_id: 1, kind: 6, timestamp_ns: 200_000 }]) == [
	"  Task intervals: active_median=0.000ms parked_median=0.000ms delivery_median=0.000ms",
	"  Longest task turn: unavailable",
]

## Count both resize forms, retain the survivor and ignore a free with no start.
expect ObservatoryEvents.allocation_line([
	{ subject_id: 1, kind: 0, timestamp_ns: 0, bytes: 12, prior_bytes: 0, copied_bytes: 0 },
	{ subject_id: 1, kind: 3, timestamp_ns: 500_000, bytes: 24, prior_bytes: 12, copied_bytes: 0 },
	{ subject_id: 1, kind: 2, timestamp_ns: 1_000_000, bytes: 16, prior_bytes: 24, copied_bytes: 16 },
	{ subject_id: 1, kind: 1, timestamp_ns: 2_000_000, bytes: 16, prior_bytes: 16, copied_bytes: 0 },
	{ subject_id: 2, kind: 1, timestamp_ns: 0, bytes: 10, prior_bytes: 10, copied_bytes: 0 },
	{ subject_id: 3, kind: 0, timestamp_ns: 0, bytes: 7, prior_bytes: 0, copied_bytes: 0 },
]) == "  Allocation lifetimes: completed=1 median=2.000ms realloc_moves=1 realloc_in_place=1 copied=16B live=7B peak=24B survivors=1"

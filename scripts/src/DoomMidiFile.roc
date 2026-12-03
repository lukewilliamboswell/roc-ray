## Decode the Standard MIDI subset used by Freedoom's E1M1 procedural bank.
DoomMidiFile := [].{
	Message : [Tempo(U32), NoteOff(U8, U8), NoteOn(U8, U8, U8), Control(U8, U8, U8), Program(U8, U8), Bend(U8, U8, U8)]
	Event : { tick : U64, order : U64, message : Message }
	Timed : { sample : U64, message : Message }
	Song : { division : U64, events : List(Event) }

	## Keep original track and event order at equal ticks.
	parse : List(U8) -> Try(Song, Str)
	parse = |bytes| {
		if bytes.len() < 14 or bytes.take_first(4) != [77, 84, 104, 100] {
			return Err("music is not a standard MIDI file")
		}
		header_size = big_endian(bytes.drop_first(4).take_first(4))
		format = big_endian(bytes.drop_first(8).take_first(2))
		track_count = big_endian(bytes.drop_first(10).take_first(2))
		division = big_endian(bytes.drop_first(12).take_first(2))
		if header_size != 6 or format > 1 or division == 0 or division >= 32768 {
			return Err("renderer requires format 0/1 MIDI with metrical ticks")
		}
		var $offset = 14
		var $events = []
		var $tracks = 0
		while $tracks < track_count {
			header = window(bytes, $offset, 8) ? |_| "missing MIDI track header"
			if header.take_first(4) != [77, 84, 114, 107] {
				return Err("missing MIDI track header")
			}
			size = big_endian(header.drop_first(4))
			track = window(bytes, $offset + 8, size) ? |_| "truncated MIDI track"
			$events = $events.concat(decode_track(track, $events.len())?)
			$offset = $offset + 8 + size
			$tracks = $tracks + 1
		}
		if $offset != bytes.len() {
			return Err("trailing bytes after MIDI tracks")
		}
		Ok({ division, events: $events.sort_with(compare_events) })
	}

	## Retain fractional sample positions across both events and tempo changes.
	timeline : Song, U32 -> Try(List(Timed), Str)
	timeline = |{ division, events }, sample_rate| {
		if division == 0 {
			return Err("MIDI division must be positive")
		}
		denominator = division.to_u128() * 1_000_000
		var $numerator = 0.U128
		var $tempo = 500_000.U128
		var $tick = 0.U64
		var $timed = []
		for { tick, message, .. } in events {
			if tick < $tick {
				return Err("MIDI event ticks are out of order")
			}
			$numerator = $numerator + (tick - $tick).to_u128() * $tempo * sample_rate.to_u128()
			$tick = tick
			sample = ($numerator / denominator).to_u64_try() ? |_| "MIDI duration is too long"
			$timed = $timed.append({ sample, message })
			match message {
				Tempo(speed) => {
					$tempo = speed.to_u128()
				}
				_ => {}
			}
		}
		Ok($timed)
	}
}

window : List(U8), U64, U64 -> Try(List(U8), [Truncated])
window = |bytes, offset, size| {
	if offset > bytes.len() or size > bytes.len() - offset {
		Err(Truncated)
	} else {
		Ok(bytes.drop_first(offset).take_first(size))
	}
}

big_endian : List(U8) -> U64
big_endian = |bytes| bytes.fold(0, |value, byte| value * 256 + byte.to_u64())

decode_track : List(U8), U64 -> Try(List(DoomMidiFile.Event), Str)
decode_track = |track, order_start| {
	var $cursor = 0
	var $tick = 0
	var $running = Err(NoStatus)
	var $events = []
	while $cursor < track.len() {
		(delta, after_delta) = vlq(track, $cursor)?
		$tick = $tick + delta
		byte = track.get(after_delta) ? |_| "missing MIDI event status"
		(status, data_start) = if byte >= 128 {
			(byte, after_delta + 1)
		} else {
			($running ? |_| "MIDI running status used before a channel event", after_delta)
		}
		message = match status {
			0xFF => {
				kind = track.get(data_start) ? |_| "missing MIDI metadata type"
				(length, start) = vlq(track, data_start + 1)?
				payload = window(track, start, length) ? |_| "truncated MIDI metadata"
				$cursor = start + length
				if kind != 0x51 {
					None
				} else {
					if length != 3 {
						return Err("invalid MIDI tempo event")
					}
					Some(Tempo(big_endian(payload).to_u32_wrap()))
				}
			}
			0xF0 | 0xF7 => {
				(length, start) = vlq(track, data_start)?
				_ = window(track, start, length) ? |_| "truncated MIDI system-exclusive data"
				$cursor = start + length
				None
			}
			_ => {
				(event, next) = channel_event(track, data_start, status)?
				$running = Ok(status)
				$cursor = next
				Some(event)
			}
		}
		match message {
			Some(event) => {
				$events = $events.append({ tick: $tick, order: order_start + $events.len(), message: event })
			}
			None => {}
		}
	}
	Ok($events)
}

channel_event : List(U8), U64, U8 -> Try((DoomMidiFile.Message, U64), Str)
channel_event = |track, start, status| {
	kind = status.bitwise_and(0xF0)
	channel = status.bitwise_and(0x0F)
	width = match kind {
		0xC0 => 1
		0x80 | 0x90 | 0xB0 | 0xE0 => 2
		_ => {
			digits = "0123456789abcdef".to_utf8()
			hex = [digits.get((kind / 16).to_u64()) ?? 48, 48]
			return Err("unsupported MIDI channel event 0x${Str.from_utf8_lossy(hex)}")
		}
	}
	values = window(track, start, width) ? |_| "truncated MIDI channel event"
	if values.any(|value| value >= 128) {
		return Err("invalid MIDI channel data byte")
	}
	a = values.get(0) ?? 0
	b = values.get(1) ?? 0
	event = match kind {
		0x80 => NoteOff(channel, a)
		0x90 if b == 0 => NoteOff(channel, a)
		0x90 => NoteOn(channel, a, b)
		0xB0 => Control(channel, a, b)
		0xC0 => Program(channel, a)
		_ => Bend(channel, a, b)
	}
	Ok((event, start + width))
}

vlq : List(U8), U64 -> Try((U64, U64), Str)
vlq = |bytes, start| {
	var $value = 0
	var $cursor = start
	while $cursor < start + 4 {
		byte = bytes.get($cursor) ? |_| "truncated MIDI variable-length quantity"
		$cursor = $cursor + 1
		$value = $value * 128 + byte.bitwise_and(127).to_u64()
		if byte < 128 {
			return Ok(($value, $cursor))
		}
	}
	Err("MIDI variable-length quantity exceeds four bytes")
}

compare_events : DoomMidiFile.Event, DoomMidiFile.Event -> [Before, Same, After]
compare_events = |left, right| {
	if left.tick < right.tick or (left.tick == right.tick and left.order < right.order) {
		Before
	} else if left.tick > right.tick or left.order > right.order {
		After
	} else {
		Same
	}
}

## Delta quantities are limited to four bytes and distinguish overlong from missing data.
expect [
	vlq([0x7F], 0),
	vlq([0x81, 0x00], 0),
	vlq([0xFF, 0xFF, 0xFF, 0x7F], 0),
	vlq([0x81], 0),
	vlq([0x81, 0x80, 0x80, 0x80, 0x00], 0),
] == [
	Ok((127, 1)),
	Ok((128, 2)),
	Ok((268435455, 4)),
	Err("truncated MIDI variable-length quantity"),
	Err("MIDI variable-length quantity exceeds four bytes"),
]

## A track retains the preceding channel status across skipped metadata and SysEx.
expect decode_track(
	[
		0,
		0x90,
		60,
		99,
		0,
		0xFF,
		0x01,
		1,
		65,
		0,
		0xF0,
		1,
		5,
		12,
		60,
		0,
	],
	2,
) == Ok([
	{ tick: 0, order: 2, message: NoteOn(0, 60, 99) },
	{ tick: 12, order: 3, message: NoteOff(0, 60) },
])

## Accumulated fractional samples survive a tempo change and equal-tick events.
expect {
	events = [
		{ tick: 1, order: 0, message: Program(0, 29) },
		{ tick: 2, order: 1, message: Tempo(750000) },
		{ tick: 2, order: 2, message: NoteOn(0, 60, 120) },
		{ tick: 3, order: 3, message: NoteOff(0, 60) },
	]
	DoomMidiFile.timeline({ division: 3, events }, 10) == Ok([
		{ sample: 1, message: Program(0, 29) },
		{ sample: 3, message: Tempo(750000) },
		{ sample: 3, message: NoteOn(0, 60, 120) },
		{ sample: 5, message: NoteOff(0, 60) },
	])
}

## Equal ticks stay in source order even when a later track contains earlier ticks.
expect {
	file = [
		77,
		84,
		104,
		100,
		0,
		0,
		0,
		6,
		0,
		1,
		0,
		2,
		0,
		96,
		77,
		84,
		114,
		107,
		0,
		0,
		0,
		6,
		12,
		0xC0,
		29,
		0,
		0xC0,
		35,
		77,
		84,
		114,
		107,
		0,
		0,
		0,
		6,
		0,
		0xC0,
		38,
		12,
		0xC0,
		50,
	]
	DoomMidiFile.parse(file) == Ok({
		division: 96,
		events: [
			{ tick: 0, order: 2, message: Program(0, 38) },
			{ tick: 12, order: 0, message: Program(0, 29) },
			{ tick: 12, order: 1, message: Program(0, 35) },
			{ tick: 12, order: 3, message: Program(0, 50) },
		],
	})
}

## Malformed track payloads fail before they can produce a partial event.
expect [
	decode_track([0, 60, 99], 0),
	decode_track([0, 0x90, 60], 0),
	decode_track([0, 0xFF, 0x51, 2, 0, 0], 0),
	decode_track([0, 0xF0, 2, 1], 0),
] == [
	Err("MIDI running status used before a channel event"),
	Err("truncated MIDI channel event"),
	Err("invalid MIDI tempo event"),
	Err("truncated MIDI system-exclusive data"),
]

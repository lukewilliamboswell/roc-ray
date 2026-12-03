import DoomMidiFile

## Render the pinned E1M1 track to signed little-endian mono PCM.
DoomMidi := [].{
	Requirements : {
		programs : List({ midi_program : U64, program_index : U64, name : Str }),
		percussion : List({ midi_note : U64, name : Str }),
		renderer : Str,
		sample_rate : U32,
	}
	Output : { wav : List(U8), requirements : Requirements }

	render : List(U8) -> Try(Output, Str)
	render = |bytes| {
		song = DoomMidiFile.parse(bytes)?
		requirements = inventory(song.events)?
		timed = DoomMidiFile.timeline(song, sample_rate)?
		last = match timed.last() {
			Ok(event) => event.sample
			Err(_) => 0
		}
		# Both RIFF and the data chunk hold 32-bit byte lengths. RIFF includes
		# 36 bytes of headers plus two bytes per sample and the one-second tail.
		if last > (4_294_967_295 - 36) / 2 - sample_rate.to_u64() {
			return Err("MIDI duration exceeds the RIFF/WAV size limit")
		}
		count = last + sample_rate.to_u64()
		Ok({ wav: synthesize(timed, count), requirements })
	}
}

sample_rate = 11025.U32

program_names : List((U8, Str))
program_names = [
	(29, "Overdriven Guitar"),
	(35, "Fretless Bass"),
	(38, "Synth Bass 1"),
	(50, "Synth Strings 1"),
	(80, "Lead 1 (square)"),
	(81, "Lead 2 (sawtooth)"),
	(87, "Lead 8 (bass + lead)"),
	(100, "FX 5 (brightness)"),
]

drum_names : List((U8, Str))
drum_names = [
	(27, "High Q"),
	(29, "Scratch Push"),
	(30, "Scratch Pull"),
	(36, "Bass Drum 1"),
	(38, "Acoustic Snare"),
	(39, "Hand Clap"),
	(40, "Electric Snare"),
	(42, "Closed Hi-Hat"),
	(44, "Pedal Hi-Hat"),
	(46, "Open Hi-Hat"),
	(49, "Crash Cymbal 1"),
	(53, "Ride Bell"),
	(57, "Crash Cymbal 2"),
]

inventory : List(DoomMidiFile.Event) -> Try(DoomMidi.Requirements, Str)
inventory = |events| {
	var $programs = Set.empty()
	var $drums = Set.empty()
	for { message, .. } in events {
		match message {
			Program(_, program) => {
				$programs = $programs.insert(program)
			}
			NoteOn(9, note, _) => {
				$drums = $drums.insert(note)
			}
			_ => {}
		}
	}
	expected_programs = program_names.map(|(number, _)| number)
	expected_drums = drum_names.map(|(number, _)| number)
	programs = List.from_iter($programs.iter()).sort_with(compare_note)
	drums = List.from_iter($drums.iter()).sort_with(compare_note)
	unknown_programs = programs.keep_if(|program| program != 0 and program != 16 and !expected_programs.contains(program))
	unknown_drums = drums.keep_if(|note| !expected_drums.contains(note))
	if !unknown_programs.is_empty() or !unknown_drums.is_empty() {
		return Err("procedural bank lacks programs ${numbers(unknown_programs)} or percussion ${numbers(unknown_drums)}")
	}
	used = programs.keep_if(|program| expected_programs.contains(program))
	if used != expected_programs or drums != expected_drums {
		return Err("pinned E1M1 MIDI requirements changed: programs=${numbers(used)}, percussion=${numbers(drums)}")
	}
	Ok({
		programs: program_names.map(|(number, name)| { midi_program: number.to_u64() + 1, program_index: number.to_u64(), name }),
		percussion: drum_names.map(|(number, name)| { midi_note: number.to_u64(), name }),
		renderer: "project-authored deterministic integer oscillator bank",
		sample_rate,
	})
}

compare_note : U8, U8 -> [Before, Same, After]
compare_note = |left, right| if (left < right) Before else if (left > right) After else Same

numbers : List(U8) -> Str
numbers = |values| "[${Str.join_with(values.map(U8.to_str), ", ")}]"

Channel : { program : U8, volume : I64, bend : I64, sensitivity : I64, rpn_msb : U8, rpn_lsb : U8 }

Voice : { channel : U8, note : U8, velocity : I64, program : U8, phase : U32, age : I64, released : Bool }

State : { channels : List(Channel), voices : List(Voice) }

initial_channel : Channel
initial_channel = { program: 0, volume: 100, bend: 8192, sensitivity: 2, rpn_msb: 127, rpn_lsb: 127 }

synthesize : List(DoomMidiFile.Timed), U64 -> List(U8)
synthesize = |events, count| {
	var $state = { channels: List.repeat(initial_channel, 16), voices: [] }
	var $noise = 0x1234_5678.U32
	var $current = 0.U64
	var $next_event = 0.U64
	var $wav = wav_header(count.to_u32_wrap() * 2)
	while $current < count {
		var $due = events.get($next_event)
		while match $due {
			Ok(event) => event.sample <= $current
			Err(_) => False
		} {
			event = $due ?? crash "event cursor outside MIDI timeline"
			$state = play(event.message, $state)
			$next_event = $next_event + 1
			$due = events.get($next_event)
		}
		{ voices, noise, sample } = mix($state, $noise)
		$state = { ..$state, voices }
		$noise = noise
		pcm = sample.to_u16_wrap()
		$wav = $wav.append(pcm.to_u8_wrap()).append(pcm.shr_wrap(8).to_u8_wrap())
		$current = $current + 1
	}
	$wav
}

play : DoomMidiFile.Message, State -> State
play = |message, state| {
	match message {
		Tempo(_) => state
		NoteOff(channel, note) => {
			index = state.voices.find_first_index(|voice| voice.channel == channel and voice.note == note and !voice.released)
			match index {
				Ok(i) => {
					voice = state.voices.get(i) ?? crash "MIDI voice vanished"
					{ ..state, voices: replace(state.voices, i, { ..voice, released: True }) }
				}
				Err(_) => state
			}
		}
		NoteOn(channel, note, velocity) => {
			program = channel_at(state, channel).program
			voice = { channel, note, velocity: velocity.to_i64(), program, phase: 0, age: 0, released: False }
			{ ..state, voices: state.voices.append(voice) }
		}
		Program(channel, program) => {
			old = channel_at(state, channel)
			set_channel(state, channel, { ..old, program })
		}
		Bend(channel, low, high) => {
			old = channel_at(state, channel)
			set_channel(state, channel, { ..old, bend: low.to_i64() + high.to_i64() * 128 })
		}
		Control(channel, control, value) => {
			old = channel_at(state, channel)
			next = match control {
				7 => { ..old, volume: value.to_i64() }
				101 => { ..old, rpn_msb: value }
				100 => { ..old, rpn_lsb: value }
				6 if old.rpn_msb == 0 and old.rpn_lsb == 0 => { ..old, sensitivity: value.to_i64() }
				_ => old
			}
			set_channel(state, channel, next)
		}
	}
}

channel_at : State, U8 -> Channel
channel_at = |state, channel| state.channels.get(channel.to_u64()) ?? crash "MIDI channel index out of range"

set_channel : State, U8, Channel -> State
set_channel = |state, channel, update| { ..state, channels: replace(state.channels, channel.to_u64(), update) }

replace : List(item), U64, item -> List(item)
replace = |values, i, value| {
	{ list, .. } = values.replace(i, value) ?? crash "MIDI state index out of range"
	list
}

mix : State, U32 -> { voices : List(Voice), noise : U32, sample : I64 }
mix = |state, noise| {
	var $noise = noise
	var $sum = 0.I64
	var $retained = []
	for voice in state.voices {
		channel = channel_at(state, voice.channel)
		result = if voice.channel == 9 {
			percussion(voice, $noise)
		} else if voice.released {
			Err(Finished)
		} else {
			Ok(melodic(voice, channel, $noise))
		}
		match result {
			Ok(sample) => {
				$noise = sample.noise
				$sum = $sum + (sample.value * voice.velocity * channel.volume).div_floor_by(127 * 127)
				$retained = $retained.append({ ..voice, age: voice.age + 1, phase: sample.phase })
			}
			Err(Finished) => {}
		}
	}
	{ voices: $retained, noise: $noise, sample: $sum.div_floor_by(5).max(-32768).min(32767) }
}

Oscillator : { value : I64, phase : U32, noise : U32 }

percussion : Voice, U32 -> Try(Oscillator, [Finished])
percussion = |voice, noise| {
	duration = sample_rate.to_i64() * (if ([46, 49, 53, 57].contains(voice.note)) 5 else 2) / 10
	if voice.age >= duration {
		return Err(Finished)
	}
	next_noise = noise.times_wrap(1664525).plus_wrap(1013904223)
	tone = if (voice.note == 36) wave(35, voice.phase) else next_noise.shr_wrap(16).to_i64() - 32768
	increment = phase_increment(55, voice.note.to_f64() - 36)
	Ok({ value: (tone * (duration - voice.age)).div_floor_by(duration), phase: voice.phase.plus_wrap(increment), noise: next_noise })
}

melodic : Voice, Channel, U32 -> Oscillator
melodic = |voice, channel, noise| {
	semitone = (voice.note.to_i64() - 69).to_f64() + ((channel.bend - 8192).to_f64() / 8192) * channel.sensitivity.to_f64()
	phase = voice.phase.plus_wrap(phase_increment(440, semitone))
	tone = wave(voice.program, phase)
	{ value: (tone * voice.age.min(110)).div_floor_by(110), phase, noise }
}

phase_increment : F64, F64 -> U32
phase_increment = |base, semitone| {
	value = base * F64.pow(2, semitone / 12) * 4_294_967_296 / sample_rate.to_f64()
	whole = value.floor_to_u64_try() ?? crash "MIDI oscillator increment outside integer range"
	whole.to_u32_wrap()
}

wave : U8, U32 -> I64
wave = |program, phase| {
	unit = phase.shr_wrap(16).to_i64()
	match program {
		80 | 87 => if (unit < 32768) 24000 else -24000
		29 | 81 | 100 => unit - 32768
		35 | 38 => triangle(unit)
		_ => (triangle(unit) * 3).div_floor_by(4)
	}
}

triangle : I64 -> I64
triangle = |unit| (if (unit < 32768) unit else 65535 - unit) * 2 - 32768

wav_header : U32 -> List(U8)
wav_header = |byte_count|
	"RIFF".to_utf8().concat(le32(byte_count + 36))
		.concat("WAVEfmt ".to_utf8()).concat(le32(16))
		.concat([1, 0, 1, 0]).concat(le32(sample_rate)).concat(le32(sample_rate * 2))
		.concat([2, 0, 16, 0]).concat("data".to_utf8()).concat(le32(byte_count))

le32 : U32 -> List(U8)
le32 = |value| [value.to_u8_wrap(), value.shr_wrap(8).to_u8_wrap(), value.shr_wrap(16).to_u8_wrap(), value.shr_wrap(24).to_u8_wrap()]

## Negative triangle scaling rounds down, and the waveforms use the high phase word.
expect [wave(35, 0x8000_0000), wave(50, 0x0001_0000), wave(87, 0x7FFF_FFFF), wave(87, 0x8000_0000)] == [32766, -24575, 24000, -24000]

## An off event releases the first matching voice and leaves the retrigger live.
expect {
	state = { channels: List.repeat(initial_channel, 16), voices: [] }
	twice = play(NoteOn(0, 60, 120), play(NoteOn(0, 60, 99), state))
	released = play(NoteOff(0, 60), twice)
	released.voices.map(|voice| (voice.velocity, voice.released)) == [(99, True), (120, False)]
}

## An RPN data entry changes bend sensitivity only after selecting the pitch range.
expect {
	state = { channels: List.repeat(initial_channel, 16), voices: [] }
	unselected = play(Control(0, 6, 3), state)
	selected = play(Control(0, 100, 0), play(Control(0, 101, 0), state))
	set = play(Control(0, 6, 12), selected)
	[channel_at(unselected, 0).sensitivity, channel_at(set, 0).sensitivity] == [2, 12]
}

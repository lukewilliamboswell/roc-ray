import DoomMidi
import DoomWad

## Decode Doom DMX format-3 effects and render the pinned E1M1 music lump.
DoomWadAudio := [].{
	Wav : { bytes : List(U8), sample_rate : U64, sample_count : U64 }
	Sound : { name : Str, lump : Str, path : Str, source : List(U8), wav : Wav }
	Music : { midi : List(U8), rendered : DoomMidi.Output }

	sounds : DoomWad.Archive -> Try(List(Sound), Str)
	sounds = |wad| {
		var $output = []
		for (name, lump) in gameplay_sounds {
			source = DoomWad.last(wad, lump) ? |_| "required gameplay sound lump ${lump} (${name}) is missing"
			wav = sound_wav(source, lump)?
			path = "sounds/${name.replace_each("/", "_")}.wav"
			$output = $output.append({ name, lump, path, source, wav })
		}
		Ok($output)
	}

	music : DoomWad.Archive -> Try(Music, Str)
	music = |wad| {
		midi = DoomWad.last(wad, "D_E1M1") ? |_| "required music lump D_E1M1 is missing"
		if midi.take_first(4) != "MThd".to_utf8() {
			return Err("D_E1M1 is not a standard MIDI file")
		}
		rendered = DoomMidi.render(midi)?
		Ok({ midi, rendered })
	}

	## Keep every source sample, including the DMX padding left in the legacy asset.
	sound_wav : List(U8), Str -> Try(Wav, Str)
	sound_wav = |bytes, name| {
		if bytes.len() < 8 {
			return Err("sound lump ${name} is shorter than its DMX header")
		}
		encoding = DoomWad.u16(bytes, 0)
		sample_rate = DoomWad.u16(bytes, 2)
		sample_count = DoomWad.u32(bytes, 4)
		samples = bytes.drop_first(8)
		if encoding != 3 {
			return Err("sound lump ${name} has DMX encoding ${encoding.to_str()}, expected 3")
		}
		if sample_rate == 0 {
			return Err("sound lump ${name} has zero sample rate")
		}
		if sample_count != samples.len() {
			return Err("sound lump ${name} declares ${sample_count.to_str()} samples but contains ${samples.len().to_str()}")
		}
		if sample_count > 4_294_967_295 - 36 {
			return Err("sound lump ${name} exceeds the RIFF/WAV size limit")
		}
		wav = "RIFF".to_utf8().concat(le32(sample_count + 36)).concat("WAVEfmt ".to_utf8()).concat(le32(16))
			.concat([1, 0, 1, 0]).concat(le32(sample_rate)).concat(le32(sample_rate)).concat([1, 0, 8, 0])
			.concat("data".to_utf8()).concat(le32(sample_count)).concat(samples)
		Ok({ bytes: wav, sample_rate, sample_count })
	}
}

le32 : U64 -> List(U8)
le32 = |value| [value.to_u8_wrap(), value.shr_wrap(8).to_u8_wrap(), value.shr_wrap(16).to_u8_wrap(), value.shr_wrap(24).to_u8_wrap()]

gameplay_sounds : List((Str, Str))
gameplay_sounds = [
	("effect/barrel_explosion", "DSBAREXP"),
	("effect/imp_explosion", "DSFIRXPL"),
	("effect/imp_projectile", "DSFIRSHT"),
	("monster/former_human_active", "DSPOSACT"),
	("monster/former_human_attack", "DSPISTOL"),
	("monster/former_human_death_1", "DSPODTH1"),
	("monster/former_human_death_2", "DSPODTH2"),
	("monster/former_human_death_3", "DSPODTH3"),
	("monster/former_human_pain", "DSPOPAIN"),
	("monster/former_human_sight_1", "DSPOSIT1"),
	("monster/former_human_sight_2", "DSPOSIT2"),
	("monster/former_human_sight_3", "DSPOSIT3"),
	("monster/imp_active", "DSBGACT"),
	("monster/imp_death_1", "DSBGDTH1"),
	("monster/imp_death_2", "DSBGDTH2"),
	("monster/imp_melee", "DSCLAW"),
	("monster/imp_pain", "DSDMPAIN"),
	("monster/imp_ranged_attack", "DSFIRSHT"),
	("monster/imp_sight_1", "DSBGSIT1"),
	("monster/imp_sight_2", "DSBGSIT2"),
	("monster/shotgun_guy_active", "DSPOSACT"),
	("monster/shotgun_guy_attack", "DSSHOTGN"),
	("monster/shotgun_guy_death_1", "DSPODTH1"),
	("monster/shotgun_guy_death_2", "DSPODTH2"),
	("monster/shotgun_guy_death_3", "DSPODTH3"),
	("monster/shotgun_guy_pain", "DSPOPAIN"),
	("monster/shotgun_guy_sight_1", "DSPOSIT1"),
	("monster/shotgun_guy_sight_2", "DSPOSIT2"),
	("monster/shotgun_guy_sight_3", "DSPOSIT3"),
	("pickup/item", "DSITEMUP"),
	("pickup/key", "DSITEMUP"),
	("pickup/powerup", "DSGETPOW"),
	("pickup/weapon", "DSWPNUP"),
	("player/death", "DSPLDETH"),
	("player/death_high", "DSPDIEHI"),
	("player/no_way", "DSNOWAY"),
	("player/oof", "DSOOF"),
	("player/pain", "DSPLPAIN"),
	("weapon/pistol", "DSPISTOL"),
	("weapon/shotgun", "DSSHOTGN"),
	("weapon/shotgun_cock", "DSSGCOCK"),
	("world/blazing_door_close", "DSBDCLS"),
	("world/blazing_door_open", "DSBDOPN"),
	("world/door_close", "DSDORCLS"),
	("world/door_open", "DSDOROPN"),
	("world/platform_move", "DSSTNMOV"),
	("world/platform_start", "DSPSTART"),
	("world/platform_stop", "DSPSTOP"),
	("world/switch_off", "DSSWTCHX"),
	("world/switch_on", "DSSWTCHN"),
]

## A RIFF 8-bit effect preserves odd-sized sample counts and writes no implicit pad.
expect {
	data = [3, 0, 17, 43, 3, 0, 0, 0, 10, 20, 30]
	sound = DoomWadAudio.sound_wav(data, "TEST")?
	Ok({
		header: sound.bytes.take_first(12),
		samples: sound.bytes.drop_first(44),
		rate: sound.sample_rate,
		count: sound.sample_count,
	}) == Ok({ header: [82, 73, 70, 70, 39, 0, 0, 0, 87, 65, 86, 69], samples: [10, 20, 30], rate: 11025, count: 3 })
}

## Unsupported encodings, zero clocks and truncated payloads have distinct refusals.
expect [
	DoomWadAudio.sound_wav([3, 0], "TEST"),
	DoomWadAudio.sound_wav([2, 0, 17, 43, 0, 0, 0, 0], "TEST"),
	DoomWadAudio.sound_wav([3, 0, 0, 0, 0, 0, 0, 0], "TEST"),
	DoomWadAudio.sound_wav([3, 0, 17, 43, 3, 0, 0, 0, 10], "TEST"),
] == [
	Err("sound lump TEST is shorter than its DMX header"),
	Err("sound lump TEST has DMX encoding 2, expected 3"),
	Err("sound lump TEST has zero sample rate"),
	Err("sound lump TEST declares 3 samples but contains 1"),
]

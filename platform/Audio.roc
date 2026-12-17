## Short sound effects, streamed music, procedural tones, and app-generated PCM.
##
## Load or generate resources in `init!` and keep the opaque values in the
## model. Sound and music are distinct types, so they cannot be mixed by
## accident. Their final Roc reference automatically unloads the host resource.
##
## ```roc
## init! = App.init(
##     {},
##     |_io| Ok({ blip: Audio.generate_sound!({ frequency_hz: 440, duration_ms: 120 })? }),
## )
## ```
##
## ```roc
## if input.devices.is_key_pressed(KeySpace) {
##     model.blip.play_with!({ volume: 0.4 })
## }
## ```
##
## `load_sound!` and `load_music!` read from an `Assets.Store`, exactly as
## `Assets.load_texture!` does.
##
## `Sound` is decoded into memory for short effects. `Music` streams encoded
## bytes for long tracks and is advanced automatically each frame.
##
## The two loaders read the disk, so they wait: `load_sound!` and `load_music!`
## are legal in `init!`, where they block startup, and in tasks, where they
## park the task, and are refused in `update!` and `render!`. To start a track
## or a new effect after startup, call the loader inside `Task.spawn!` and keep
## the resource the task's message contains. `generate_sound!` creates a
## `Sound` from its properties in `init!`, `update!`, or a task. A duration
## outside 1 ms through `max_generated_ms` returns `DurationOutOfRange`.
##
## Playback controls change what the mixer is doing and are legal in
## `init!`, `update!`, and tasks, and refused in `render!`. The four queries
## that only read a scalar the device already has -- `Sound.read_playback_state!`,
## `Music.read_playback_state!`, `Music.read_length!`, and `Music.read_position!` -- are legal
## in any callback, `render!` included.
import Resource
import Host
import Assets
import Files

Audio := [].{

	## A host-owned stream of interleaved signed 16-bit stereo PCM.
	PcmStream :: Resource.PcmStream.{

		## Default input sample rate in frames per second.
		default_sample_rate : U32
		default_sample_rate = 48_000

		## Lowest accepted input sample rate in frames per second.
		min_sample_rate : U32
		min_sample_rate = 8_000

		## Highest accepted input sample rate in frames per second.
		max_sample_rate : U32
		max_sample_rate = 192_000

		## Stereo frames in one submission. A block contains twice as many samples.
		block_frames : U64
		block_frames = 512

		## Set the input sample rate in hertz for subsequent `submit!` blocks
		## without closing the stream. Blocks already queued finish at the rate
		## they were submitted with. Rates outside `min_sample_rate` through
		## `max_sample_rate` return `SampleRateOutOfRange`. A stub returns
		## `PermissionDenied`.
		##
		## Legal in `init!`, `update!`, and tasks. Refused in `render!`.
		set_sample_rate! : PcmStream, U32 => Try({}, PcmSampleRateError)
		set_sample_rate! = |PcmStream.(stream), sample_rate| {
			check_pcm_sample_rate(sample_rate)?
			match Host.audio_set_pcm_sample_rate!(stream, sample_rate) {
				Ok({}) => Ok({})
				Err(PermissionDenied) => Err(PermissionDenied)
				Err(SampleRateOutOfRange) => Err(SampleRateOutOfRange({ requested_hz: sample_rate, min_hz: PcmStream.min_sample_rate, max_hz: PcmStream.max_sample_rate }))
			}
		}

		## Queue exactly one block in left, right order at the stream's current
		## input sample rate. `Ok({})` means the mixer owns a copy. `QueueFull`
		## leaves the queue untouched and the app can try again.
		## `InvalidSampleCount` carries the supplied length. A stub returns
		## `PermissionDenied` for a well-formed block.
		##
		## The queue holds four blocks. Submitting never waits for the
		## device. The mixer resamples blocks to the output device rate and
		## plays silence when it runs out of samples. Submit as many blocks
		## per update as your simulation generates and the queue admits.
		## Legal in `init!`, `update!`, and tasks. Refused in `render!`.
		submit! : PcmStream, List(I16) => Try({}, PcmSubmitError)
		submit! = |PcmStream.(stream), samples|
			match check_pcm_sample_count(List.len(samples)) {
				Ok({}) => Host.audio_submit_pcm!(stream, samples)
				Err(problem) => Err(problem)
			}

		## Resource-free stream for pure tests.
		stub : PcmStream
		stub = PcmStream.(Resource.Handle.stub({}))
	}

	## Settings for opening an application PCM stream. Omitting `sample_rate`
	## uses `PcmStream.default_sample_rate` (48,000 Hz).
	PcmStreamConfig := {
		sample_rate : U32 ?? PcmStream.default_sample_rate,
	}

	## A rejected PCM sample rate, in hertz, and the host's accepted bounds.
	SampleRateError : { requested_hz : U32, min_hz : U32, max_hz : U32 }

	## Runtime outcomes when starting a PCM stream.
	PcmOpenError : [DeviceUnavailable, ResourceLimit, SampleRateOutOfRange(SampleRateError), StreamOpenFailed]

	## Refusals while changing a PCM stream's input sample rate.
	PcmSampleRateError : [PermissionDenied, SampleRateOutOfRange(SampleRateError)]

	## Refusals while submitting one PCM block.
	PcmSubmitError : [InvalidSampleCount(U64), PermissionDenied, QueueFull]

	## Starts the application's PCM stream. Legal only in `init!`. The host
	## admits one live stream and resamples submitted blocks from their input
	## sample rate to the mixer's output rate. Rates outside
	## `PcmStream.min_sample_rate` through `PcmStream.max_sample_rate` return
	## `SampleRateOutOfRange`. A headless host consumes one block per cycle
	## without producing sound. Dropping the last reference retires the stream;
	## the host gives accepted samples a bounded chance to drain.
	open_pcm_stream! : PcmStreamConfig => Try(PcmStream, PcmOpenError)
	open_pcm_stream! = |config| {
		check_pcm_sample_rate(config.sample_rate)?
		match Host.audio_open_pcm_stream!(config.sample_rate) {
			Ok(stream) => Ok(PcmStream.(stream))
			Err(DeviceUnavailable) => Err(DeviceUnavailable)
			Err(ResourceLimit) => Err(ResourceLimit)
			Err(SampleRateOutOfRange) => Err(SampleRateOutOfRange({ requested_hz: config.sample_rate, min_hz: PcmStream.min_sample_rate, max_hz: PcmStream.max_sample_rate }))
			Err(StreamOpenFailed) => Err(StreamOpenFailed)
		}
	}

	## Host-owned short sound effect. Use methods such as `sound.play!()`.
	##
	## A sound has no volume, pitch, or pan of its own that outlives a play.
	## raylib's are sticky per resource, and every play sets all three, so there
	## is nothing to set once and inherit -- see `Playback`.
	Sound :: Resource.Sound.{

		## Play this sound at its default volume, pitch, and pan.
		##
		## Legal in `init!`, `update!`, and tasks. Refused in `render!`.
		play! : Sound => {}
		play! = |sound| sound.play_with!({})

		## Set playback parameters for this play and start the sound.
		##
		## Volume saturates to 0 through 1, pitch to 0.05 through 8, and stereo
		## pan to -1 through 1.
		##
		## Legal in `init!`, `update!`, and tasks. Refused in `render!`.
		play_with! : Sound, Playback => {}
		play_with! = |Sound.(sound), playback|
			Host.audio_play_sound!({
				sound,
				volume: playback.volume,
				pitch: playback.pitch,
				pan: playback.pan,
			})

		## Stop playback and rewind to the beginning.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		stop! : Sound => {}
		stop! = |Sound.(sound)| Host.audio_stop_sound!(sound)

		## Pause playback at the current position.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		pause! : Sound => {}
		pause! = |Sound.(sound)| Host.audio_pause_sound!(sound)

		## Resume a paused sound.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		resume! : Sound => {}
		resume! = |Sound.(sound)| Host.audio_resume_sound!(sound)

		## Read the current playback state of this sound. `Unavailable` means
		## the handle no longer resolves or is a test stub.
		##
		## Legal in any callback, `render!` included.
		read_playback_state! : Sound => PlaybackState
		read_playback_state! = |Sound.(sound)| Host.audio_is_sound_playing!(sound)

		## Resource-free sound value for pure tests.
		##
		## The handle never resolves to a host resource, so every host path it
		## is passed to treats it as an invalid one: playing, stopping, pausing,
		## and resuming it are no-ops. `read_playback_state!` returns `Unavailable`.
		## Put it in a model to test the app's pure update logic from an
		## `expect`. Do not use it to test playback or resource lifetime.
		stub : Sound
		stub = Sound.(Resource.Handle.stub({}))
	}

	## Playback parameters for one play, applied together before playback starts.
	Playback := { volume : F32 ?? 1, pitch : F32 ?? 1, pan : F32 ?? 0 }

	## Current playback state. A headless host reports `Stopped` for a live
	## resource and `Unavailable` for a handle it cannot resolve.
	PlaybackState : Host.AudioPlaybackState

	## Host-owned streamed music. The platform updates active streams each frame.
	Music :: Resource.Music.{

		## Start or restart playback.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		play! : Music => {}
		play! = |Music.(music)| Host.audio_play_music!(music)

		## Stop playback and rewind.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		stop! : Music => {}
		stop! = |Music.(music)| Host.audio_stop_music!(music)

		## Pause at the current position.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		pause! : Music => {}
		pause! = |Music.(music)| Host.audio_pause_music!(music)

		## Resume paused playback.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		resume! : Music => {}
		resume! = |Music.(music)| Host.audio_resume_music!(music)

		## Set stream volume, which saturates to 0 through 1.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		set_volume! : Music, F32 => {}
		set_volume! = |Music.(music), volume| Host.audio_set_music_volume!(music, volume)

		## Set the stream pitch multiplier, which saturates to 0.05 through 8.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		set_pitch! : Music, F32 => {}
		set_pitch! = |Music.(music), pitch| Host.audio_set_music_pitch!(music, pitch)

		## Set stereo pan, which saturates to -1 through 1.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		set_pan! : Music, F32 => {}
		set_pan! = |Music.(music), pan| Host.audio_set_music_pan!(music, pan)

		## Enable or disable automatic looping.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		set_repeat! : Music, [Looping, Once] => {}
		set_repeat! = |Music.(music), repeat| Host.audio_set_music_repeat!(music, repeat)

		## Read the current playback state. `Unavailable` covers a released
		## or stub resource.
		##
		## Legal in any callback, `render!` included.
		read_playback_state! : Music => PlaybackState
		read_playback_state! = |Music.(music)| Host.audio_is_music_playing!(music)

		## Seek to seconds from the start. Negative values are clamped to zero.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		seek! : Music, F32 => {}
		seek! = |Music.(music), seconds| Host.audio_seek_music!(music, seconds)

		## Total stream length in seconds, or zero for an invalid resource.
		##
		## Legal in any callback, `render!` included.
		read_length! : Music => F32
		read_length! = |Music.(music)| Host.audio_music_length!(music)

		## Current playback position in seconds.
		##
		## Legal in any callback, `render!` included.
		read_position! : Music => F32
		read_position! = |Music.(music)| Host.audio_music_time_played!(music)

		## Resource-free music value for pure tests.
		##
		## The handle never resolves to a host resource, so every host path it
		## is passed to treats it as an invalid one: transport and mutation calls
		## are no-ops. `read_playback_state!` returns `Unavailable`, and
		## `read_length!` and `read_position!` return zero. Put it in a model to test the app's pure
		## update logic from an `expect`. Do not use it to test playback or
		## resource lifetime.
		stub : Music
		stub = Music.(Resource.Handle.stub({}))
	}

	## Procedural waveform used by `generate_sound!`.
	Waveform : Host.AudioWaveform

	## Properties for a generated sound. Frequency is in hertz and duration and
	## envelope times are in milliseconds. `GlideTo` sets the ending frequency.
	SoundProps := {
		frequency_hz : F32,
		duration_ms : I32,
		waveform : Waveform ?? Sine,
		glide : [Steady, GlideTo(F32)] ?? Steady,
		attack_ms : I32 ?? 5,
		decay_ms : I32 ?? 12,
		sustain : F32 ?? 0.8,
		release_ms : I32 ?? 8,
		volume : F32 ?? 0.55,
	}

	## A rejected duration, in milliseconds, and the host's maximum.
	DurationError : { requested_ms : I32, max_ms : I32 }

	## The generation request failed validation, the sound table was full,
	## or the device refused the samples.
	GenerateSoundError : [DurationOutOfRange(DurationError), ResourceLimit, SoundGenerationFailed]

	## The longest generated sound in milliseconds. Use `load_music!` for
	## audio that needs to stream from an encoded file.
	max_generated_ms : I32
	max_generated_ms = 5000

	## Generate a reusable procedural sound lasting 1 to `max_generated_ms`.
	##
	## An invalid duration returns `DurationOutOfRange`. `ResourceLimit`
	## means the sound table is full, and `SoundGenerationFailed` means the
	## audio device refused the samples.
	##
	## Legal in `init!`, `update!`, and tasks. Refused in `render!`.
	generate_sound! : SoundProps => Try(Sound, GenerateSoundError)
	generate_sound! = |props| {
		if !is_valid_duration(props.duration_ms) {
			return Err(DurationOutOfRange({ requested_ms: props.duration_ms, max_ms: max_generated_ms }))
		}
		match Host.audio_gen_sound!(to_host_sound(props)) {
			Ok(resource) => Ok(Sound.(resource))
			Err(SoundGenerationFailed) => Err(SoundGenerationFailed)
			Err(ResourceLimit) => Err(ResourceLimit)
		}
	}

	## Set global output volume for all sounds and music, which saturates to 0 through 1.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	set_master_volume! : F32 => {}
	set_master_volume! = |volume| Host.audio_set_master_volume!(volume)

	## Load a short sound effect from an asset store.
	##
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks
	## the task; refused in `update!` and `render!`. The file is read off the
	## frame thread and decoded onto the audio device when the bytes are back.
	## `PathInvalid`, `NotFound` and `ReadFailed` mean what they mean for
	## `Assets.load_texture!`; `SoundLoadFailed` is bytes raylib would not
	## decode. The format is taken from the extension, and `.wav`, `.ogg`,
	## `.mp3` and `.qoa` are the ones it reads; any other extension is
	## `SoundLoadFailed`.
	load_sound! : Assets.Store, Files.RelativePath => Try(Sound, [PathInvalid, NotFound, ReadFailed, SoundLoadFailed, ResourceLimit])
	load_sound! = |store, path| perform_load_sound!(store, path)

	## Load a streamed music file from an asset store. Keep the returned value
	## in the app model.
	##
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks
	## the task; refused in `update!` and `render!`. The file is read off the
	## frame thread and the host keeps those bytes for as long as the stream
	## exists, releasing them with the final reference to the `Music`.
	## `MusicLoadFailed` is bytes raylib would not decode; the format is taken
	## from the extension, and `.wav`, `.ogg`, `.mp3`, `.qoa`, `.xm` and
	## `.mod` are the ones it reads; any other extension is `MusicLoadFailed`.
	load_music! : Assets.Store, Files.RelativePath => Try(Music, [PathInvalid, NotFound, ReadFailed, MusicLoadFailed, ResourceLimit])
	load_music! = |store, path| perform_load_music!(store, path)

}

loaded_sound_from_resource : Try(Resource.Sound, Host.AudioLoadSoundError) -> Try(Audio.Sound, [PathInvalid, NotFound, ReadFailed, SoundLoadFailed, ResourceLimit])
loaded_sound_from_resource = |result|
	match result {
		# closed error union to open error union
		Ok(resource) => Ok(Audio.Sound.(resource))
		Err(PathInvalid) => Err(PathInvalid)
		Err(NotFound) => Err(NotFound)
		Err(ReadFailed) => Err(ReadFailed)
		Err(SoundLoadFailed) => Err(SoundLoadFailed)
		Err(ResourceLimit) => Err(ResourceLimit)
	}

music_from_resource : Try(Resource.Music, Host.AudioLoadMusicError) -> Try(Audio.Music, [PathInvalid, NotFound, ReadFailed, MusicLoadFailed, ResourceLimit])
music_from_resource = |result|
	match result {
		# closed error union to open error union
		Ok(resource) => Ok(Audio.Music.(resource))
		Err(PathInvalid) => Err(PathInvalid)
		Err(NotFound) => Err(NotFound)
		Err(ReadFailed) => Err(ReadFailed)
		Err(MusicLoadFailed) => Err(MusicLoadFailed)
		Err(ResourceLimit) => Err(ResourceLimit)
	}

is_valid_duration : I32 -> Bool
is_valid_duration = |duration| duration >= 1 and duration <= Audio.max_generated_ms

to_host_sound : Audio.SoundProps -> Host.AudioGenSound
to_host_sound = |props| {
	end_hz = match props.glide {
		Steady => props.frequency_hz
		GlideTo(frequency) => frequency
	}
	{
		waveform: props.waveform,
		freq_start: props.frequency_hz,
		freq_end: end_hz,
		ms: props.duration_ms,
		attack_ms: props.attack_ms,
		decay_ms: props.decay_ms,
		sustain: props.sustain,
		release_ms: props.release_ms,
		volume: props.volume,
	}
}

## Defaults generate a sustained sine tone at the given frequency.
expect to_host_sound({ frequency_hz: 440, duration_ms: 120 }) == {
	waveform: Sine,
	freq_start: 440,
	freq_end: 440,
	ms: 120,
	attack_ms: 5,
	decay_ms: 12,
	sustain: 0.8,
	release_ms: 8,
	volume: 0.55,
}

## A glide sends the other frequency to the synthesizer.
expect to_host_sound({ frequency_hz: 440, duration_ms: 120, glide: GlideTo(220) }).freq_end == 220

## All waveform choices reach the synthesizer unchanged.
expect {
	waveforms : List(Audio.Waveform)
	waveforms = [Sine, Square, Triangle, Saw, Noise]
	List.map(waveforms, |waveform| to_host_sound({ frequency_hz: 440, duration_ms: 120, waveform }).waveform) == waveforms
}

## One millisecond is the shortest generated sound.
expect is_valid_duration(1)

## The stated maximum is accepted.
expect is_valid_duration(Audio.max_generated_ms)

## Zero milliseconds is out of range.
expect !is_valid_duration(0)

## A duration past the maximum is out of range.
expect !is_valid_duration(Audio.max_generated_ms + 1)

## Private authority-taking implementations.
perform_load_sound! : Assets.Store, Files.RelativePath => Try(Audio.Sound, [PathInvalid, NotFound, ReadFailed, SoundLoadFailed, ResourceLimit])
perform_load_sound! = |store, path| loaded_sound_from_resource(Host.audio_load_sound!({ store: store.for_host(), path: path.to_str() }))

perform_load_music! : Assets.Store, Files.RelativePath => Try(Audio.Music, [PathInvalid, NotFound, ReadFailed, MusicLoadFailed, ResourceLimit])
perform_load_music! = |store, path| music_from_resource(Host.audio_load_music!({ store: store.for_host(), path: path.to_str() }))

check_pcm_sample_count : U64 -> Try({}, [InvalidSampleCount(U64)])
check_pcm_sample_count = |count|
	if (count == Audio.PcmStream.block_frames * 2) Ok({}) else Err(InvalidSampleCount(count))

check_pcm_sample_rate : U32 -> Try({}, [SampleRateOutOfRange(Audio.SampleRateError)])
check_pcm_sample_rate = |rate|
	if rate >= Audio.PcmStream.min_sample_rate and rate <= Audio.PcmStream.max_sample_rate {
		Ok({})
	} else {
		Err(SampleRateOutOfRange({ requested_hz: rate, min_hz: Audio.PcmStream.min_sample_rate, max_hz: Audio.PcmStream.max_sample_rate }))
	}

## Accepts only a whole block of interleaved samples.
expect check_pcm_sample_count(1024) == Ok({})

## Reports the supplied length without padding a short block.
expect check_pcm_sample_count(1023) == Err(InvalidSampleCount(1023))

## Accepts sample rates at both inclusive bounds and the default.
expect check_pcm_sample_rate(Audio.PcmStream.min_sample_rate) == Ok({})
expect check_pcm_sample_rate(Audio.PcmStream.default_sample_rate) == Ok({})
expect check_pcm_sample_rate(Audio.PcmStream.max_sample_rate) == Ok({})

## Rejects sample rates outside the accepted range with the requested value.
expect check_pcm_sample_rate(7_999) == Err(SampleRateOutOfRange({ requested_hz: 7_999, min_hz: 8_000, max_hz: 192_000 }))
expect check_pcm_sample_rate(192_001) == Err(SampleRateOutOfRange({ requested_hz: 192_001, min_hz: 8_000, max_hz: 192_000 }))

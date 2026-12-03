## Spark Run textures, font, music, and sound effects loaded at startup.
import rr.App
import rr.Assets
import rr.Audio
import rr.Draw
import rr.Files
import rr.Text

GameAssets := {
	characters : Draw.Texture,
	tiles : Draw.Texture,
	font : Text.Font,
	sounds : Sounds,

	## The asset store everything else came from, kept so the level can load
	## its map from the same place.
	store : Assets.Store,
}.{
	Sounds : {
		collect : Audio.Sound,
		hurt : Audio.Sound,
		win : Audio.Sound,
		lose : Audio.Sound,
		gate : Audio.Sound,
		dash : Audio.Sound,
		sparkle : Audio.Sound,
		music : Audio.Music,
	}

	## Where every file the game loads lives, relative to the directory you
	## run the game from. `main.roc` declares this same directory, read-only,
	## so the one constant keeps the declaration and the loader in step.
	assets_dir : Str
	assets_dir = "assets"

	music_volume = 0.13.F32

	LoadError : [
		PermissionDenied,
		PathInvalid,
		NotFound,
		NotADirectory,
		AccessRefused,
		OpenFailed,
		Unavailable,
		RootNotFound,
		RootNotDirectory,
		RootUnreadable,
		ManifestMissing,
		ManifestUnreadable,
		ManifestMalformed,
		AssetSetMismatch,
		SchemaMismatch,
		ContentVersionMismatch,
		ContentHashMismatch,
		ResourceLimit,
		ReadFailed,
		TextureLoadFailed,
		MusicLoadFailed,
		DurationOutOfRange(Audio.DurationError),
		SoundGenerationFailed,
	]

	## Loads every texture, font, sound, and music stream before the first frame.
	load! : App.Io => Try(GameAssets, LoadError)
	load! = |io| {
		store = Assets.open!(io.files().open_dir_read!(assets_dir)?, IgnoreManifest)?
		characters = Assets.load_texture!(store, "kenney-topdown/characters.png")?
		tiles = Assets.load_texture!(store, "kenney-topdown/tiles.png")?
		font = Draw.read_builtin_font!()
		sounds = load_sounds!(store)?
		Ok({ characters, tiles, font, sounds, store })
	}
}

collect_path : Files.RelativePath
collect_path = "kenney-audio/sfx/collect.ogg"

hurt_path : Files.RelativePath
hurt_path = "kenney-audio/sfx/hurt.ogg"

win_path : Files.RelativePath
win_path = "kenney-audio/sfx/win.ogg"

lose_path : Files.RelativePath
lose_path = "kenney-audio/sfx/lose.ogg"

gate_path : Files.RelativePath
gate_path = "kenney-audio/sfx/gate.ogg"

dash_path : Files.RelativePath
dash_path = "kenney-audio/sfx/dash.ogg"

music_path : Files.RelativePath
music_path = "kenney-audio/music/spark_loop.wav"

## Generates a compact fallback effect when an audio file cannot be loaded.
make_sound! : { waveform : Audio.Waveform, start_frequency : F32, end_frequency : F32, duration_ms : I32, volume : F32 } => Try(Audio.Sound, Audio.GenerateSoundError)
make_sound! = |{ waveform, start_frequency, end_frequency, duration_ms, volume }|
	Audio.generate_sound!({ waveform, frequency_hz: start_frequency, glide: GlideTo(end_frequency), duration_ms, attack_ms: 2, decay_ms: 24, sustain: 0.45, release_ms: 45, volume })

## Loads a sound file or retains its generated fallback.
load_sound_or! : Assets.Store, { path : Files.RelativePath, fallback : Audio.Sound } => Audio.Sound
load_sound_or! = |store, { path, fallback }|
	match Audio.load_sound!(store, path) {
		Ok(sound) => sound
		Err(_) => fallback
	}

## Loads the complete sound set and configures looping background music.
load_sounds! : Assets.Store => Try(GameAssets.Sounds, [PathInvalid, NotFound, ReadFailed, MusicLoadFailed, ResourceLimit, DurationOutOfRange(Audio.DurationError), SoundGenerationFailed])
load_sounds! = |store| {
	collect = load_sound_or!(store, { path: collect_path, fallback: make_sound!({ waveform: Sine, start_frequency: 880, end_frequency: 1160, duration_ms: 110, volume: 0.55 })? })
	hurt = load_sound_or!(store, { path: hurt_path, fallback: make_sound!({ waveform: Noise, start_frequency: 180, end_frequency: 70, duration_ms: 220, volume: 0.7 })? })
	win = load_sound_or!(store, { path: win_path, fallback: make_sound!({ waveform: Square, start_frequency: 640, end_frequency: 1280, duration_ms: 520, volume: 0.45 })? })
	lose = load_sound_or!(store, { path: lose_path, fallback: make_sound!({ waveform: Saw, start_frequency: 120, end_frequency: 45, duration_ms: 520, volume: 0.5 })? })
	gate = load_sound_or!(store, { path: gate_path, fallback: make_sound!({ waveform: Square, start_frequency: 220, end_frequency: 390, duration_ms: 240, volume: 0.45 })? })
	dash = load_sound_or!(store, { path: dash_path, fallback: make_sound!({ waveform: Noise, start_frequency: 520, end_frequency: 120, duration_ms: 130, volume: 0.38 })? })
	sparkle = make_sound!({ waveform: Sine, start_frequency: 980, end_frequency: 1620, duration_ms: 140, volume: 0.36 })?
	music = Audio.load_music!(store, music_path)?
	music.set_volume!(GameAssets.music_volume)
	music.set_repeat!(Looping)
	Ok({ collect, hurt, win, lose, gate, dash, sparkle, music })
}

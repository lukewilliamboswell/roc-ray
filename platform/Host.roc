## Private structural transport between Roc platform adapters and the native
## host.
##
## This module is the single catalogue of native hosted functions and the wire
## values they exchange. It is deliberately not an application API: public
## modules own application-facing validation, naming, composition, and phase
## documentation. A hosted declaration may carry a shared pure type or the
## same concrete outcome tags its public adapter exposes. `Host` is omitted from
## the platform exposes list; applications use the public adapters.
##
## Declarations are grouped into interfaces which contain, where applicable:
##
## 1. Opaque resource handles.
## 2. Structural record aliases for hosted arguments and results.
## 3. Hosted effectful functions.
##
## Records stay structural and unions use concrete, closed rows because `roc
## glue` generates the corresponding native layouts from these declarations.
##
## Interface glossary:
##
## Raylib-backed rendering and interaction interfaces:
##
## > `Texture` resource: loading, generation, updates, configuration, and render targets.
## > `Text` resource: font loading, glyph metrics, and text preparation.
## > `Shader` resource: loading, typed schema binding, and scoped value batches.
## > `Store` resource: confined asset directories.
## > `Mouse`: cursor shape, visibility, and capture effects.
## > `Audio`: host-owned sounds and music plus playback effects.
## > `Random`: operating-system entropy and the backend's ranged generator.
## > `Keys`: host keyboard policy such as the configured exit key.
## > `Window`: clipboard, window geometry, DPI scale, and monitor operations.
## > `Tilemap`: flattened TMX data and batched tile-layer drawing.
## > `Draw`: frame authority, render resources, scopes, and drawing primitives.
## > `Capture`: virtual input, recording, screenshots, and pixel readback.
##
## Host-service interfaces:
##
## > `App`: host authority, process inputs, and startup exit.
## > `Task`: sleeping, spawning, and delivery of one finished message.
## > `Time`: normalized wall-clock timestamps.
## > `Trace`: bounded diagnostic marks, zones, and numeric samples.
## > `Files`: bounded text and byte I/O, metadata, and directory listings.
## > `Http`: complete bounded requests and responses.
## > `Cmd`: bounded child-process execution and captured output.
## > `Stdio`: bounded queued writes to standard output and error.
## > `Udp`: bound sockets and bounded datagram send/receive batches.
## > `Tcp`: stream listeners and connections with bounded reads and writes.
## > `Sqlite`: connection and statement handles plus flattened query results.
##
## Platform resource values carry an opaque
## `Handle(resource)` that erases to a `Box(U64)` token resolved and
## lifetime-checked by the host, never exposing native addresses.
## Native pointers, backend objects, public unions, and application policy do
## not belong here.
import Resource
import Camera
import Color
import Font
import Math
import Texture

Host := [].{

	## Texture resource interface
	## Image format selects the decoder the host applies.
	ImageFormat : [Png, Jpeg, Bmp, Gif, Qoi]

	## Store-relative texture path.
	TextureLoadStore : { store : Resource.Store, path : Str }

	## Failures while reading and decoding a texture from an asset store.
	TextureLoadStoreError : [NotFound, PathInvalid, ReadFailed, ResourceLimit, TextureLoadFailed]

	## Failures while decoding a texture from encoded bytes.
	TextureLoadBytesError : [ResourceLimit, TextureLoadFailed]

	## Failures while generating a texture.
	TextureGenerateError : [ResourceLimit, TextureGenerationFailed]

	## Encoded texture bytes and format code.
	TextureBytes : { format : ImageFormat, bytes : List(U8) }

	## Solid-color texture parameters.
	TextureGenerateColor : { width : I32, height : I32, color : Color.Rgba }

	## Checkerboard texture parameters.
	TextureGenerateChecked : {
		width : I32,
		height : I32,
		checks_x : I32,
		checks_y : I32,
		color_a : Color.Rgba,
		color_b : Color.Rgba,
	}

	## Full texture update.
	TextureUpdate : { texture : Texture, pixels : List(Color.Rgba) }

	## Rectangular texture update.
	TextureUpdateRegion : {
		texture : Texture,
		x : I32,
		y : I32,
		width : I32,
		height : I32,
		pixels : List(Color.Rgba),
	}

	## Load a texture from an asset store.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	texture_load_store! : TextureLoadStore => Try(Texture, TextureLoadStoreError)

	## Load a texture from encoded bytes.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	texture_load_bytes! : TextureBytes => Try(Texture, TextureLoadBytesError)

	## Generate a solid-color texture.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	texture_generate_color! : TextureGenerateColor => Try(Texture, TextureGenerateError)

	## Generate a checkerboard texture.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	texture_generate_checked! : TextureGenerateChecked => Try(Texture, TextureGenerateError)

	## Failures while replacing a texture's pixels.
	##
	## `NotMutable` is a handle that is not an app-owned texture at all -- a
	## released one, a stub, or a render target, which the host writes only
	## through `render!`.
	TextureUpdateError : [NotMutable, PixelCountMismatch]

	## Failures while replacing pixels inside a texture rectangle.
	TextureUpdateRegionError : [NotMutable, PixelCountMismatch, RegionOutOfBounds]

	## Replace all texture pixels.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	texture_update! : TextureUpdate => Try({}, TextureUpdateError)

	## Replace pixels within a texture rectangle.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	texture_update_region! : TextureUpdateRegion => Try({}, TextureUpdateRegionError)

	## Texture scaling filters supported by the native backend.
	TextureFilter : [Point, Bilinear, Trilinear, Anisotropic4x, Anisotropic8x, Anisotropic16x]

	## Texture-coordinate behavior outside the normal 0-to-1 range.
	TextureWrap : [Repeat, Clamp, MirrorRepeat, MirrorClamp]

	## Set the texture scaling filter.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	texture_set_filter! : Texture, TextureFilter => {}

	## Set the texture wrapping mode.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	texture_set_wrap! : Texture, TextureWrap => {}

	## Texture used as a render target.
	TextureRenderTarget : Texture

	## Render-target dimensions.
	TextureRenderTargetSize : { width : I32, height : I32 }

	## Failures while loading a render target.
	TextureRenderTargetError : [ResourceLimit, RenderTextureLoadFailed]

	## Load a render target.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	texture_load_render_target! : TextureRenderTargetSize => Try(TextureRenderTarget, TextureRenderTargetError)

	## Text-preparation parameters.
	TextPrepare : { text : Str, size : F32, spacing : F32, font : Font.FontHandle }

	## Failures while preparing text.
	TextPrepareError : [ResourceLimit, FontUnavailable]

	## Prepared text and its measured size.
	TextPreparedResult : { prepared : Resource.Prepared, width : F32, height : F32 }

	## Declared file formats for decoding embedded font bytes.
	DrawFontFormat : [Ttf, Otf]

	## Font bytes, format, pixel size, and characters to bake beside printable ASCII.
	TextLoadFontBytes : { format : DrawFontFormat, bytes : List(U8), size : I32, glyphs : Str }

	## Store-relative font path, pixel size, and characters to bake beside printable ASCII.
	TextLoadStoreFont : { store : Resource.Store, path : Str, size : I32, glyphs : Str }

	## Failures while constructing a font from encoded bytes.
	TextLoadFontError : [FontLoadFailed, ResourceLimit]

	## Failures while reading and constructing a font from an asset store.
	TextLoadStoreFontError : [FontLoadFailed, NotFound, PathInvalid, ReadFailed, ResourceLimit]

	## Snapshot the built-in default font.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	text_default_font! : () => Font

	StartupDefaultFontError : [PermissionDenied, AssetPathInvalid, AssetNotFound, AssetReadFailed, FontLoadFailed, ResourceLimit]

	## Load the configured or built-in font during startup.
	## Legal only in `init!`.
	text_startup_default_font! : Resource.Authority => Try(Font, StartupDefaultFontError)

	## Load a font from encoded bytes.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	text_load_font! : TextLoadFontBytes => Try(Font, TextLoadFontError)

	## Load a font from an asset store.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	text_load_store_font! : TextLoadStoreFont => Try(Font, TextLoadStoreFontError)

	## Shape and measure text for repeated drawing.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	text_prepare! : TextPrepare => Try(TextPreparedResult, TextPrepareError)

	## Authored shader stages carrying GLSL source or a store-relative path.
	ShaderStages : [Fragment(Str), Vertex(Str), Both({ vertex : Str, fragment : Str })]

	ShaderLoadStore : { store : Resource.Store, stages : ShaderStages }

	ShaderUniformKind : [Float, Int, Bool, Vec2, Vec3, Vec4, Sampler2D]

	## One application uniform in a shader's closed record schema.
	## The uniform encoder in `Shader.roc` selects the transport kind.
	ShaderUniformSchema : { kind : ShaderUniformKind, name : Str }

	## Compiler workaround: current Roc nightly crashes on imported closed-union
	## constructors in Shader.roc; move these aliases there when fixed.
	shader_uniform_kind_float : ShaderUniformKind
	shader_uniform_kind_float = Float
	shader_uniform_kind_int : ShaderUniformKind
	shader_uniform_kind_int = Int
	shader_uniform_kind_bool : ShaderUniformKind
	shader_uniform_kind_bool = Bool
	shader_uniform_kind_vec2 : ShaderUniformKind
	shader_uniform_kind_vec2 = Vec2
	shader_uniform_kind_vec3 : ShaderUniformKind
	shader_uniform_kind_vec3 = Vec3
	shader_uniform_kind_vec4 : ShaderUniformKind
	shader_uniform_kind_vec4 = Vec4
	shader_uniform_kind_sampler2d : ShaderUniformKind
	shader_uniform_kind_sampler2d = Sampler2D

	## One application-uniform value in cached schema order. The variant is
	## already the transport-level type, so no unused payload lanes are carried.
	ShaderUniformValue := [
		Float(F32),
		Int(I32),
		Bool(Bool),
		Vec2({ x : F32, y : F32 }),
		Vec3({ x : F32, y : F32, z : F32 }),
		Vec4({ x : F32, y : F32, z : F32, w : F32 }),
		Sampler2D(Texture),
	]

	## Failures while compiling shader source strings.
	ShaderLoadSourceError : [ResourceLimit, ShaderLoadFailed]

	## Failures while reading and compiling shaders from an asset store.
	ShaderLoadStoreError : [NotFound, PathInvalid, ReadFailed, ResourceLimit, ShaderLoadFailed]

	## Load a shader from source strings.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	shader_load_source! : ShaderStages => Try(Resource.Shader, ShaderLoadSourceError)

	## Load a shader from an asset store.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	shader_load_store! : ShaderLoadStore => Try(Resource.Shader, ShaderLoadStoreError)

	## Failures while atomically binding a complete shader schema. Indices name
	## entries in the submitted schema; `actual` is an OpenGL type code and
	## `array_len` is zero only when no reflected type is available.
	ShaderBindError : [
		ResourceLimit,
		UniformNotFound(U8),
		UniformReflectionUnavailable,
		UniformTypeMismatch({ actual : U32, array_len : U32, index : U8 }),
	]

	## Validate and cache a shader's complete application-uniform schema.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	shader_bind_uniforms! : Resource.Shader, List(ShaderUniformSchema) => Try({}, ShaderBindError)

	## Permission declarations, as the host validates them at startup.

	## Whether a declared directory may be written.
	DirectoryMode : [ReadOnly, ReadWrite]

	## A declared directory and its mode.
	DirectoryDeclaration : { path : Str, mode : DirectoryMode }

	## A declared UDP peer: a dotted-quad IPv4 address and a port.
	UdpPeerDeclaration : { address : Str, port : U16 }

	## A declared TCP destination: a DNS name or IP literal and a port.
	TcpConnectDeclaration : { host : Str, port : U16 }

	## One `Permission`, with an `HttpOrigin` reduced to its origin string.
	PermissionDeclaration : [
		HttpOrigin(Str),
		HttpAny,
		UdpBind(U16),
		UdpPeer(UdpPeerDeclaration),
		UdpLoopback,
		UdpAny,
		TcpConnect(TcpConnectDeclaration),
		TcpListen(U16),
		TcpLoopback,
		TcpAny,
		Command(Str),
		CommandAny,
		EnvVar(Str),
		EnvAny,
		ClipboardRead,
		ClipboardWrite,
		WorkingDirectory(DirectoryMode),
		Directory(DirectoryDeclaration),
		FilesAny(DirectoryMode),
	]

	## Store resource interface
	## One file named beneath an asset store.
	StoreAsset : { store : Resource.Store, path : Str }

	## Content identity a store manifest must declare.
	StoreContent : [AnyContent, Sha256(Str)]

	## Asset-set identity and versions requested at store open.
	StoreManifest : { asset_set : Str, schema : U32, content_version : U32, content : StoreContent }

	## Manifest policy for opening a confined asset store.
	StoreOpen : [IgnoreManifest, RequireManifest(StoreManifest)]

	## Failures while opening and validating an asset store.
	StoreOpenError : [PermissionDenied, PathInvalid, AssetSetMismatch, ContentHashMismatch, ContentVersionMismatch, ManifestMalformed, ManifestMissing, ManifestUnreadable, ResourceLimit, RootNotDirectory, RootNotFound, RootUnreadable, SchemaMismatch]

	## Open a confined asset store.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	store_open! : Resource.Dir, StoreOpen => Try(Resource.Store, StoreOpenError)

	## Mouse interface
	## Cursor visibility and capture modes shared with the app.
	MouseCursorMode : [Visible, Hidden, Locked]

	## Apply cursor visibility and capture mode.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	mouse_set_cursor_mode! : MouseCursorMode => Try({}, [NotSupported])

	## Set the flattened native cursor shape.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	mouse_set_cursor! : U8 => Try({}, [NotSupported])

	## Trace interface
	## Record one instantaneous annotation.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	trace_mark! : Str => {}

	## Begin a nested zone and return its host-owned matching token.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	trace_begin! : Str => U64

	## End the zone named by a token returned from `trace_begin!`.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	trace_end! : U64 => {}

	## Record one application event: its name, and its value already encoded
	## as JSON text.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	trace_event! : Str, Str => {}

	## Units attached to Observatory samples.
	TraceUnit : [Bytes, Count, Nanoseconds, Microseconds, Milliseconds, Ratio]

	## Integer sample and its unit.
	TraceIntegerSampleArgs : { value : I64, unit : TraceUnit }

	## Floating-point sample and its unit.
	TraceFloatSampleArgs : { value : F64, unit : TraceUnit }

	## Record one signed integer sample.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	trace_sample_i64! : Str, TraceIntegerSampleArgs => {}

	## Record one floating-point sample.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	trace_sample_f64! : Str, TraceFloatSampleArgs => {}

	## Time interface
	## Normalized Unix timestamp. `seconds` uses floor division and `nanosecond`
	## is below 1,000,000,000, including before the epoch.
	TimeRawTimestamp : {
		seconds : I64,
		nanosecond : U32,
	}

	## Read the host's wall clock.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	time_now! : () => TimeRawTimestamp

	## Task interface
	## Park for at least this many milliseconds; block only during `init!`.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	task_sleep! : U64 => {}

	## Run an erased task closure on its own coroutine.
	## Legal in `update!` and in tasks; refused in `init!` and `render!`.
	task_spawn! : Box(() => msg) => {}

	## One finished task message awaiting delivery to `update!`.
	##
	## An erased thunk replaces `Box(msg)` because `roc glue` misclassifies that
	## box when `msg` is a `requires`-bound rigid. It emits the wrong list header
	## and no element release policy, causing invalid frees and leaks. An
	## `erased_callable` is classified correctly.
	##
	## Compiler path: `is_type_refcounted` in `src/glue/src/ZigGlue.roc`, fed by
	## `store.layoutContainsRefcounted` in `src/glue/glue.zig`.
	##
	## TODO(compiler): deliver `List(Box(msg))` directly once glue widens
	## `is_type_refcounted` the way the backends do, and emits a `decrefBox`
	## element policy for an erased box.
	TaskFinishedTask(msg) : {
		deliver : Box({} -> Box(msg)),
	}

	## Audio interface

	## Open the application PCM stream at the requested input sample rate. Legal only in `init!`.
	audio_open_pcm_stream! : U32 => Try(Resource.PcmStream, [DeviceUnavailable, ResourceLimit, SampleRateOutOfRange, StreamOpenFailed])

	## Change the input sample rate for subsequent PCM blocks. Legal in `init!`, `update!`, and tasks.
	audio_set_pcm_sample_rate! : Resource.PcmStream, U32 => Try({}, [PermissionDenied, SampleRateOutOfRange])

	## Queue one complete PCM block. Legal in `init!`, `update!`, and tasks.
	audio_submit_pcm! : Resource.PcmStream, List(I16) => Try({}, [InvalidSampleCount(U64), PermissionDenied, QueueFull])

	## Failures while generating a sound.
	AudioGenerateSoundError : [ResourceLimit, SoundGenerationFailed]

	## Failures while loading a sound.
	AudioLoadSoundError : [NotFound, PathInvalid, ReadFailed, ResourceLimit, SoundLoadFailed]

	## Failures while loading a music stream.
	AudioLoadMusicError : [MusicLoadFailed, NotFound, PathInvalid, ReadFailed, ResourceLimit]

	AudioWaveform : [Sine, Square, Triangle, Saw, Noise]
	AudioPlaybackState : [Playing, Stopped, Unavailable]

	## Parameters for a generated sound envelope.
	AudioGenSound : {
		waveform : AudioWaveform,
		freq_start : F32,
		freq_end : F32,
		ms : I32,
		attack_ms : I32,
		decay_ms : I32,
		sustain : F32,
		release_ms : I32,
		volume : F32,
	}

	## Generate a sound.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_gen_sound! : AudioGenSound => Try(Resource.Sound, AudioGenerateSoundError)

	## Load a sound from an asset store.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	audio_load_sound! : StoreAsset => Try(Resource.Sound, AudioLoadSoundError)

	## Load a music stream from an asset store.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	audio_load_music! : StoreAsset => Try(Resource.Music, AudioLoadMusicError)

	## Play a sound.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_play_sound! : { sound : Resource.Sound, volume : F32, pitch : F32, pan : F32 } => {}

	## Stop a sound.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_stop_sound! : Resource.Sound => {}

	## Pause a sound.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_pause_sound! : Resource.Sound => {}

	## Resume a paused sound.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_resume_sound! : Resource.Sound => {}

	## Report whether a sound is playing.
	## Legal in any callback, `render!` included.
	audio_is_sound_playing! : Resource.Sound => AudioPlaybackState

	## Start a music stream.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_play_music! : Resource.Music => {}

	## Stop a music stream.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_stop_music! : Resource.Music => {}

	## Pause a music stream.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_pause_music! : Resource.Music => {}

	## Resume a paused music stream.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_resume_music! : Resource.Music => {}

	## Set music volume; `1` is full volume.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_set_music_volume! : Resource.Music, F32 => {}

	## Set music pitch; `1` is the original pitch.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_set_music_pitch! : Resource.Music, F32 => {}

	## Set music pan. Zero is centered and values saturate to -1 through 1.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_set_music_pan! : Resource.Music, F32 => {}

	## Enable or disable music looping.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_set_music_repeat! : Resource.Music, [Looping, Once] => {}

	## Report whether a music stream is playing.
	## Legal in any callback, `render!` included.
	audio_is_music_playing! : Resource.Music => AudioPlaybackState

	## Seek to a position in seconds.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_seek_music! : Resource.Music, F32 => {}

	## Get music length in seconds.
	## Legal in any callback, `render!` included.
	audio_music_length! : Resource.Music => F32

	## Get elapsed music time in seconds.
	## Legal in any callback, `render!` included.
	audio_music_time_played! : Resource.Music => F32

	## Set master volume; `1` is full volume.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	audio_set_master_volume! : F32 => {}

	## Files interface
	## A root a directory handle may start from. `Declared` names a directory
	## the app's permissions must cover; the rest are the app's own.
	FilesRoot : [BesideExecutable, WorkingDirectory, Declared(Str), AppData, AppConfig, AppCache]

	## Failures while resolving a root. `PermissionDenied` is a root no
	## declaration covers; `PathInvalid` is a declared path whose shape no
	## `Directory` or `WorkingDirectory` declaration can cover, such as one
	## with a `..` component.
	FilesOpenError : [AccessRefused, NotADirectory, NotFound, OpenFailed, PathInvalid, PermissionDenied, Unavailable]

	## Root and access mode for opening a directory handle.
	FilesOpenRootArgs : { root : FilesRoot, mode : DirectoryMode }

	## Confined location beneath a directory handle.
	FilesPathArgs : { root : Str, path : Str }

	## One target relative to the handle's root.
	FilesTarget : [ThisDirectory, At(Str)]

	## Confined directory/file selection and its root.
	FilesTargetArgs : { root : Str, target : FilesTarget }

	## Confined location and byte limit for a whole-file read.
	FilesReadBytesArgs : { root : Str, path : Str, max_bytes : U64 }

	## Confined location and text to write.
	FilesWriteTextArgs : { root : Str, path : Str, contents : Str }

	## Confined location and bytes to write.
	FilesWriteBytesArgs : { root : Str, path : Str, contents : List(U8) }

	## File kind reported by a directory listing or stat.
	FilesEntryKind : [File, Dir, Other]

	## One name and its kind from a directory listing.
	FilesEntry : { kind : FilesEntryKind, name : Str }

	## A nonempty directory batch or stable end of enumeration.
	FilesCursorBatch : [Batch(List(FilesEntry)), End]

	## Resolve a root to the canonical absolute path a handle carries, creating
	## it when it is writable and the app's own, or declared writable.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	files_open_root! : Resource.Authority, FilesOpenRootArgs => Try(Str, FilesOpenError)

	## A path the user designated: dropped on the window this cycle, or named
	## as an application argument.
	FilesDesignation : [Drop(Str), Arg(Str)]

	## A designated path resolved to an absolute one, split into the directory
	## that holds it and its own name.
	FilesDesignated : { path : Str, parent : Str, name : Str }

	## Turn a designated path into the handle's parts, or refuse a path that was
	## not designated. Does no I/O.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	files_designate! : Resource.Authority, FilesDesignation => Try(FilesDesignated, [PermissionDenied])

	## Failures while reading a file as validated UTF-8.
	FilesReadTextError : [PermissionDenied, PathInvalid, Busy, NotFound, NotUtf8, ReadFailed, TooLarge, Unavailable]

	## Failures while reading a file as bytes.
	FilesReadBytesError : [PermissionDenied, PathInvalid, Busy, NotFound, ReadFailed, TooLarge, Unavailable, LimitExceedsMax({ requested : U64, max : U64 })]

	## Failures while listing one directory.
	FilesListError : [PermissionDenied, PathInvalid, Busy, InvalidName, NotADirectory, NotFound, ReadFailed, TooLarge, Unavailable]

	## One `stat`. Modification time uses the normalized `Time.Timestamp` parts.
	FilesMetadata : {
		kind : FilesEntryKind,
		size_bytes : U64,
		modified_seconds : I64,
		modified_nanosecond : U32,
	}

	## Failures while stating one path.
	FilesMetadataError : [AccessRefused, NotFound, PathInvalid, PermissionDenied, ReadFailed, Unavailable]

	## Read bounded, validated UTF-8.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	files_read_text! : Resource.Authority, FilesPathArgs => Try(Str, FilesReadTextError)

	## Stat one path beneath a root, without following a link.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	files_stat! : Resource.Authority, FilesTargetArgs => Try(FilesMetadata, FilesMetadataError)

	## Read bounded bytes without copying the payload.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	files_read_bytes! : Resource.Authority, FilesReadBytesArgs => Try(List(U8), FilesReadBytesError)

	## List one directory.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	files_list! : Resource.Authority, FilesTargetArgs => Try(List(FilesEntry), FilesListError)

	## Open a non-recursive directory enumeration beneath an existing grant.
	## Legal in `init!` and tasks.
	files_open_cursor! : Resource.Authority, FilesTargetArgs => Try(Resource.DirectoryCursor, [PermissionDenied, PathInvalid, Busy, NotADirectory, NotFound, ReadFailed, Unavailable])

	## Read one typed batch or report the end.
	## Legal in `init!` and tasks.
	files_cursor_next! : Resource.DirectoryCursor => Try(FilesCursorBatch, [PermissionDenied, Busy, InvalidName, ReadFailed, Unavailable])

	## Failures while replacing a whole file.
	##
	## A write fails for reasons a read cannot, so it has a union of its own
	## rather than sharing one with `files_read_bytes!`.
	FilesWriteError : [AccessRefused, NoSpace, NotFound, PathInvalid, PermissionDenied, Unavailable, WriteFailed]

	## Replace a file with UTF-8.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	files_write_text! : Resource.Authority, FilesWriteTextArgs => Try({}, FilesWriteError)

	## Replace a file with bytes; the same failures as a text write.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	files_write_bytes! : Resource.Authority, FilesWriteBytesArgs => Try({}, FilesWriteError)

	## Http interface
	## One ordered HTTP header.
	HttpHeaderPair : { name : Str, value : Str }

	## The methods std.http can send.
	HttpMethod : [CONNECT, DELETE, GET, HEAD, OPTIONS, PATCH, POST, PUT, TRACE]

	## Deadline for the entire exchange.
	HttpTimeout : [Milliseconds(U64), NoDeadline]

	## The canonical URI and byte limit for one request. A zero-byte limit
	## accepts an empty response body.
	HttpRequestToHost : {
		method : HttpMethod,
		headers : List(HttpHeaderPair),
		uri : Str,
		body : List(U8),
		timeout : HttpTimeout,
		max_response_bytes : U64,
	}

	## A complete response. Any HTTP status can accompany a complete reply.
	HttpResponseFromHost : {
		status : U16,
		headers : List(HttpHeaderPair),
		body : List(U8),
	}

	## Failures while running one HTTP exchange.
	HttpSendError : [
		BodyNotAllowed,
		Busy,
		InvalidHeader,
		LimitExceedsMax({ requested : U64, max : U64 }),
		MalformedResponse,
		NetworkError,
		Other(Str),
		OutOfMemory,
		PermissionDenied,
		ResponseTooLarge,
		Timeout,
		TlsFailure,
		Unavailable,
		UnsupportedUri,
	]

	## Send one request and wait for the whole response.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	http_send! : Resource.Authority, HttpRequestToHost => Try(HttpResponseFromHost, HttpSendError)

	## Cmd interface
	## One child-process environment variable.
	CmdEnvPair : { name : Str, value : Str }

	## Whether the child starts with a copy of the app environment.
	CmdEnvironment : [Inherit, Clear]

	## The child's working directory.
	CmdWorkingDir : [Inherit, Set(Str)]

	## A program, its inputs, and the requested run limits.
	CmdRunArgs : {
		program : Str,
		args : List(Str),
		envs : List(CmdEnvPair),
		environment : CmdEnvironment,
		working_dir : CmdWorkingDir,
		timeout_ms : U64,
		stdout_limit_bytes : U64,
		stderr_limit_bytes : U64,
	}

	## How a completed child stopped.
	CmdStatus : [Exited(I64), Signaled(I64)]

	## Byte streams captured before a deadline.
	CmdCaptured : { stdout : List(U8), stderr : List(U8) }

	## A completed child and both of its captured streams.
	CmdOutput : { status : CmdStatus, stdout : List(U8), stderr : List(U8) }

	## Failures while starting or waiting on a child process.
	CmdRunError : [
		AccessRefused,
		Busy,
		CommandNotFound,
		InvalidEnvName(Str),
		LimitExceedsMax({ requested : U64, max : U64 }),
		PermissionDenied,
		SpawnFailed,
		StderrLimitExceeded,
		StdoutLimitExceeded,
		Timeout(CmdCaptured),
		Unavailable,
	]

	## Start one child process and wait for it to finish.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	cmd_run! : Resource.Authority, CmdRunArgs => Try(CmdOutput, CmdRunError)

	## Stdio interface
	## Failures while queueing one atomic write.
	##
	## `TooLarge` is a payload past the whole ring and can never be queued;
	## `BufferFull` is one that does not fit right now.
	StdioWriteError : [PermissionDenied, BufferFull, TooLarge, Unavailable]

	## Destination queue for a write or line.
	StdioStream : [Stdout, Stderr]

	## Text write and destination.
	StdioTextArgs : { stream : StdioStream, text : Str }

	## Byte write and destination.
	StdioBytesArgs : { stream : StdioStream, bytes : List(U8) }

	## Queue UTF-8 atomically.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	stdio_write_text! : Resource.Authority, StdioTextArgs => Try({}, StdioWriteError)

	## Queue UTF-8 and a newline as one reservation.
	##
	## Host-side appending avoids a copy and prevents interleaved writes.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	stdio_write_line! : Resource.Authority, StdioTextArgs => Try({}, StdioWriteError)

	## Queue bytes atomically; the same failures as a text write.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	stdio_write_bytes! : Resource.Authority, StdioBytesArgs => Try({}, StdioWriteError)

	## Udp interface
	## Bind a host-order IPv4 word; port `0` requests an assigned port.
	UdpBindArgs : {
		ip : U32,
		port : U16,
	}

	## A bound socket and the address the kernel assigned it.
	UdpBound : {
		handle : Resource.Socket,
		ip : U32,
		port : U16,
	}

	## Failures while opening and binding a socket.
	UdpBindError : [AccessRefused, AddressInUse, AddressUnavailable, PermissionDenied, ResourceLimit, Unavailable]

	## One outgoing datagram. `ip` is a host-order IPv4 word.
	UdpSendArgs : {
		socket : Resource.Socket,
		ip : U32,
		port : U16,
		bytes : List(U8),
	}

	## Receive request with a typed deadline and an explicit batch limit.
	UdpReceiveArgs : {
		socket : Resource.Socket,
		timeout : [Milliseconds(U64), WaitForever],
		max_datagrams : U32,
	}

	## One datagram's source and range in the shared payload.
	UdpDatagramSlice : {
		ip : U32,
		port : U16,
		start : U64,
		len : U64,
	}

	## One received batch: the datagram ranges and the payload they index into.
	UdpBatch : {
		slices : List(UdpDatagramSlice),
		payload : List(U8),
	}

	## Failures while waiting for datagrams.
	UdpReceiveError : [
		AlreadyReceiving,
		InvalidMaxDatagrams(U32),
		LimitExceedsMax({ requested : U32, max : U32 }),
		PermissionDenied,
		ReceiveFailed,
		Timeout,
		Unavailable,
	]

	## Open and bind one IPv4 UDP socket.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	udp_bind! : Resource.Authority, UdpBindArgs => Try(UdpBound, UdpBindError)

	## Failures while handing one datagram to the kernel.
	## `NoRoute` is what `Udp` exposes as `Unreachable`; it is spelled
	## differently here because `roc glue` lowers a tag to a Zig enum member
	## and `unreachable` is a Zig keyword.
	UdpSendError : [AccessRefused, NoRoute, PermissionDenied, SendFailed, TooLarge, Unavailable, WouldBlock]

	## Send one datagram.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	udp_send! : UdpSendArgs => Try({}, UdpSendError)

	## Wait for at least one datagram, then drain what is already buffered.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	udp_receive! : UdpReceiveArgs => Try(UdpBatch, UdpReceiveError)

	## Tcp interface
	## One validated IPv4 or IPv6 address.
	## IPv4 uses a host-order word; IPv6 uses two big-endian 64-bit halves.
	TcpIp : [Ipv4(U32), Ipv6({ hi : U64, lo : U64 })]

	## One validated TCP connection target: an ASCII DNS name or an IP address.
	TcpHost : [Name(Str), Ip(TcpIp)]

	## One TCP socket endpoint.
	TcpAddress : { ip : TcpIp, port : U16 }

	## Deadline for a waiting TCP operation.
	TcpTimeout : [Milliseconds(U64), WaitForever]

	## Outbound connection parameters.
	TcpConnectArgs : {
		host : TcpHost,
		port : U16,
		timeout : TcpTimeout,
		nodelay : Bool,
	}

	## A connected stream and its local and peer addresses.
	TcpConnected : {
		handle : Resource.TcpConnection,
		local : TcpAddress,
		peer : TcpAddress,
	}

	## Failures while resolving or opening a TCP connection.
	## `NoRoute` is what `Tcp` exposes as `Unreachable`; it is spelled
	## differently here because `roc glue` lowers a tag to a Zig enum member
	## and `unreachable` is a Zig keyword.
	TcpConnectError : [
		AccessRefused,
		AddressUnavailable,
		ConnectFailed,
		ConnectionRefused,
		ConnectionReset,
		HostNotFound,
		InvalidPort(U16),
		NoRoute,
		PermissionDenied,
		ResourceLimit,
		Timeout,
		Unavailable,
	]

	## Bind a TCP listener to a local IP address; port `0` requests an assigned port.
	TcpListenArgs : {
		ip : TcpIp,
		port : U16,
	}

	## A bound listener and the address the kernel assigned it.
	TcpBound : {
		handle : Resource.TcpListener,
		local : TcpAddress,
	}

	## Failures while binding and listening on a TCP socket.
	TcpListenError : [
		AccessRefused,
		AddressInUse,
		AddressUnavailable,
		ListenFailed,
		PermissionDenied,
		ResourceLimit,
		Unavailable,
	]

	## Accept request with deadline and TCP_NODELAY preference.
	TcpAcceptArgs : {
		listener : Resource.TcpListener,
		timeout : TcpTimeout,
		nodelay : Bool,
	}

	## Failures while waiting for an incoming TCP connection.
	TcpAcceptError : [
		AcceptFailed,
		AlreadyAccepting,
		Closed,
		PermissionDenied,
		ResourceLimit,
		Timeout,
		Unavailable,
	]

	## Read request with deadline, byte bound, and exact-fill mode.
	TcpReadArgs : {
		connection : Resource.TcpConnection,
		timeout : TcpTimeout,
		max_bytes : U32,
		exact : Bool,
	}

	## One bounded chunk from a TCP stream, or a clean peer end-of-stream.
	TcpReadChunk : [Bytes(List(U8)), EndOfStream]

	## Failures while reading from a TCP connection.
	TcpReadError : [
		AlreadyReading,
		Busy,
		Closed,
		ConnectionReset,
		InvalidMaxBytes(U32),
		LimitExceedsMax({ requested : U32, max : U32 }),
		PermissionDenied,
		ReadFailed,
		Timeout,
		Unavailable,
		UnexpectedEof,
	]

	## Write request with deadline and complete byte payload.
	TcpWriteArgs : {
		connection : Resource.TcpConnection,
		timeout : TcpTimeout,
		bytes : List(U8),
	}

	## Failures while writing to a TCP connection.
	TcpWriteError : [
		AlreadyWriting,
		BrokenPipe,
		Closed,
		ConnectionReset,
		PermissionDenied,
		Timeout,
		TooLarge,
		Unavailable,
		WriteFailed,
	]

	## Failures while half-closing the write side of a TCP connection.
	TcpShutdownError : [Closed, PermissionDenied, ShutdownFailed, Unavailable]

	## Failures while explicitly closing a TCP connection or listener.
	TcpCloseError : [PermissionDenied, Unavailable]

	## Resolve and connect to a TCP endpoint.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	tcp_connect! : Resource.Authority, TcpConnectArgs => Try(TcpConnected, TcpConnectError)

	## Open and bind a TCP listener.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	tcp_listen! : Resource.Authority, TcpListenArgs => Try(TcpBound, TcpListenError)

	## Wait for an incoming TCP connection on a listener.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	tcp_listener_accept! : TcpAcceptArgs => Try(TcpConnected, TcpAcceptError)

	## Explicitly close a TCP listener.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	tcp_listener_close! : Resource.TcpListener => Try({}, TcpCloseError)

	## Read up to `max_bytes`, or exactly `max_bytes` when `exact` is true.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	tcp_read! : TcpReadArgs => Try(TcpReadChunk, TcpReadError)

	## Write all bytes to a TCP connection within its deadline.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	tcp_write! : TcpWriteArgs => Try({}, TcpWriteError)

	## Half-close the write half of a TCP connection idempotently.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	tcp_shutdown_write! : Resource.TcpConnection => Try({}, TcpShutdownError)

	## Explicitly close a TCP connection.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	tcp_close! : Resource.TcpConnection => Try({}, TcpCloseError)

	## App interface
	## Private application-lifetime authority supplied by the host.
	AppIo : Resource.Authority

	## Request shutdown at the end of the current host cycle. In `init!`,
	## the app still runs one host cycle first.
	## Legal in `init!`, `update!`, and tasks. Refused in `render!`.
	app_exit! : I64 => {}

	## Launcher arguments without reserved `--host-*` switches.
	## Legal only in `init!`.
	app_args! : () => List(Str)

	## Read an environment variable.
	## Legal only in `init!`.
	app_read_env! : Resource.Authority, Str => Try(Str, [PermissionDenied, NotFound])

	## Report the error a callback returned, other than `Exit`, before the host
	## stops. The adapter supplies the full diagnostic line.
	## Platform plumbing for the adapters in `main.roc`, not an app effect, so
	## legal in every phase.
	app_report_error! : Str => {}

	## Random interface
	## Draw from operating-system entropy.
	##
	## Falls back rather than failing; this seeds games, not cryptography.
	## Legal only in `init!`.
	random_entropy! : () => U64

	## Draw inclusively from `[min, max]` using the backend generator.
	## Legal only in `init!`.
	random_i32! : { min : I32, max : I32 } => I32

	## Keys interface
	## Validated native exit-key setting.
	ExitKeySetting : [NoExitKey, ExitKey(I32)]

	## Set or disable the exit key.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	keys_set_exit_key! : ExitKeySetting => {}

	## Window interface
	## Failures while reading the system clipboard as text.
	WindowClipboardError : [PermissionDenied, Busy, TooLarge, Unavailable]

	## Get clipboard text.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	window_read_clipboard! : Resource.Authority => Try(Str, WindowClipboardError)

	## Replace the clipboard with UTF-8 text.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	window_set_clipboard_text! : Resource.Authority, Str => Try({}, [PermissionDenied, TooLarge, Unavailable])

	## Suggest a logical size; `NotSupported` means a fixed-size target.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	window_suggest_size! : { width : I32, height : I32 } => Try({}, [NotSupported])

	WindowFrameCap : [Capped(I32), Uncapped]

	## Set the CPU-side frame cap where presentation is available.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	window_set_target_fps! : WindowFrameCap => Try({}, [NotSupported])

	WindowMinimumDimension : [Unconstrained, AtLeast(I32)]
	WindowMinimumSize : { width : WindowMinimumDimension, height : WindowMinimumDimension }

	## Suggest a minimum size where a window manager is available.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	window_suggest_min_size! : WindowMinimumSize => Try({}, [NotSupported])

	## Framebuffer-to-logical scale; invalid factors become `1`.
	## Legal in any callback, `render!` included.
	window_scale_dpi! : () => { x : F32, y : F32 }

	## One connected display, flattened from `Window.Monitor`.
	WindowMonitorInfo : {
		index : I32,
		name : Str,
		width : I32,
		height : I32,
		x : I32,
		y : I32,
		refresh_hz : I32,
	}

	## All currently connected displays in backend order.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	window_monitors! : () => List(WindowMonitorInfo)

	## Suggest a top-left position in virtual-desktop coordinates.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	window_suggest_position! : { x : I32, y : I32 } => {}

	## Suggest a monitor that is still in the backend enumeration.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	window_suggest_monitor! : I32 => Try({}, [MonitorUnavailable, NotSupported])

	## Tilemap interface
	TilemapPropertyValue : [Text(Str), Integer(I64), Number(F32), Flag(Bool)]

	TilemapProperty : { name : Str, value : TilemapPropertyValue }

	TilemapTileset : {
		first_gid : U64,
		name : Str,
		tile_width : F32,
		tile_height : F32,
		tile_count : U64,
		columns : U64,
		image_source : Str,
		image_width : F32,
		image_height : F32,
		property_start : U64,
		property_count : U64,
	}

	TilemapTileProperties : { gid : U64, property_start : U64, property_count : U64 }

	TilemapLayer : {
		name : Str,
		width : U64,
		height : U64,
		gid_start : U64,
		gid_count : U64,
		property_start : U64,
		property_count : U64,
		visible : Bool,
		opacity : F32,
	}

	TilemapPoint : { x : F32, y : F32 }

	TilemapObject : {
		id : U64,
		name : Str,
		type_name : Str,
		x : F32,
		y : F32,
		width : F32,
		height : F32,
		rotation : F32,
		shape : [Rectangle, Point, Ellipse, Polygon],
		point_start : U64,
		point_count : U64,
		property_start : U64,
		property_count : U64,
	}

	TilemapMap : {
		width : U64,
		height : U64,
		tile_width : F32,
		tile_height : F32,
		map_property_start : U64,
		map_property_count : U64,
		tilesets : List(TilemapTileset),
		tile_properties : List(TilemapTileProperties),
		layers : List(TilemapLayer),
		gids : List(U64),
		objects : List(TilemapObject),
		points : List(TilemapPoint),
		properties : List(TilemapProperty),
	}

	TilemapLayerRole : [Drawn, Solid, Hidden]

	TilemapDrawRole : [Drawn, Solid]

	TilemapLayerSelection : [All, WithRole(TilemapDrawRole), Only(U64)]

	TilemapRenderCells : { min_col : U64, min_row : U64, max_col : U64, max_row : U64 }

	TilemapDrawRange : [EntireMap, Cells(TilemapRenderCells)]

	## Layer metadata borrowed by one batched draw.
	TilemapRenderLayer : {
		width : U64,
		height : U64,
		gid_start : U64,
		gid_count : U64,
		visible : Bool,
		role : TilemapLayerRole,
	}

	## Resolved tileset whose list retains the texture during drawing.
	TilemapRenderTileset : {
		first_gid : U64,
		tile_width : F32,
		tile_height : F32,
		columns : U64,
		texture : Texture,
	}

	## Borrowed render plan whose lists are reused across draws.
	TilemapRenderRequest : {
		gids : List(U64),
		layers : List(TilemapRenderLayer),
		tilesets : List(TilemapRenderTileset),
		origin_x : F32,
		origin_y : F32,
		map_tile_width : F32,
		map_tile_height : F32,
		layers_selected : TilemapLayerSelection,
		within : TilemapDrawRange,
	}

	## Load a TMX map, and the tilesets it references, from an asset store.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	tilemap_load_tmx! : StoreAsset => Try(TilemapMap, [NotFound, ParseFailed, PathInvalid, ReadFailed, Unsupported])

	## Legal in `render!` only.
	tilemap_draw! : TilemapRenderRequest => {}

	## Sqlite interface

	## One SQLite value. The host validates text before constructing a string.
	SqliteValue : [Null, Integer(I64), Real(F64), String(Str), Bytes(List(U8))]

	## One named parameter binding.
	SqliteBinding : { name : Str, value : SqliteValue }

	## One failure SQLite itself reported.
	SqliteFailure : { code : I64, message : Str }

	## A connection limit request above the platform ceiling.
	SqliteLimit : { requested : U64, max : U64 }

	## Failures while opening a connection.
	SqliteOpenError : [LimitExceedsMax(SqliteLimit), PathInvalid, PermissionDenied, SqliteError(SqliteFailure), TooManyConnections, WorkerPoolFull]

	## Failures with nothing to report but the failure itself.
	SqliteStatusError : [PermissionDenied, SqliteError(SqliteFailure), WorkerPoolFull]

	## Failures while compiling one statement.
	SqlitePrepareError : [MultipleStatements, PermissionDenied, SqliteError(SqliteFailure), TooManyStatements, WorkerPoolFull]

	## Failures while running one statement to completion.
	SqliteQueryError : [
		ColumnNameNotUtf8(U64),
		MultipleStatements,
		PermissionDenied,
		ResultTooLarge,
		SqliteError(SqliteFailure),
		TextNotUtf8({ row : U64, column : U64 }),
		UnknownParameter(Str),
		WorkerPoolFull,
	]

	## A completed query with row-major cells and the column names in order.
	SqliteRows : {
		names : List(Str),
		row_count : U64,
		cells : List(SqliteValue),
		changes : I64,
		last_insert_rowid : I64,
	}

	## The directory and its confined relative database path, or a private
	## in-memory database.
	SqliteOpenTarget : [InMemory, OnDisk({ dir : Resource.Dir, path : Str })]

	## Open mode from the selected service method and optional configuration.
	SqliteMode : [ReadWriteCreate, ReadWrite, ReadOnly]

	## Parameters for opening or creating a database.
	SqliteOpenArgs : {
		authority : Resource.Authority,
		target : SqliteOpenTarget,
		mode : SqliteMode,
		busy_timeout_ms : U64,
		max_result_bytes : U64,
	}

	## Open or create a database.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	sqlite_open! : SqliteOpenArgs => Try(Resource.Db, SqliteOpenError)

	## Close early; final handle release remains the fallback.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	sqlite_close! : Resource.Db => Try({}, SqliteStatusError)

	## Compile one statement for reuse.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	sqlite_prepare! : Resource.Db, Str => Try(Resource.Stmt, SqlitePrepareError)

	## Bind and run a prepared statement to completion, then reset it.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	sqlite_run_stmt! : Resource.Stmt, List(SqliteBinding) => Try(SqliteRows, SqliteQueryError)

	## Prepare, bind, run, and finalize without retaining a statement.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	sqlite_run_once! : Resource.Db, Str, List(SqliteBinding) => Try(SqliteRows, SqliteQueryError)

	## Run a script without bindings or returned rows.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	sqlite_exec_script! : Resource.Db, Str => Try({}, SqliteStatusError)

	## Draw interface
	## Zero-sized frame authority minted by the adapter.
	DrawFrame : {}

	## Filled rectangle parameters.
	DrawRectangle : { x : F32, y : F32, width : F32, height : F32, color : Color.Rgba }

	## Scissor rectangle parameters.
	DrawScissor : { x : F32, y : F32, width : F32, height : F32 }

	## Rectangle-outline parameters.
	DrawRectangleLines : { x : F32, y : F32, width : F32, height : F32, color : Color.Rgba, thickness : F32 }

	## Rounded-rectangle parameters.
	DrawRoundedRectangle : { x : F32, y : F32, width : F32, height : F32, radius : F32, segments : I32, color : Color.Rgba }

	## Rounded-rectangle-outline parameters.
	DrawRoundedRectangleLines : { x : F32, y : F32, width : F32, height : F32, radius : F32, segments : I32, color : Color.Rgba, thickness : F32 }

	## Vertical-gradient rectangle parameters.
	DrawRectangleGradientV : { x : F32, y : F32, width : F32, height : F32, color_top : Color.Rgba, color_bottom : Color.Rgba }

	## Horizontal-gradient rectangle parameters.
	DrawRectangleGradientH : { x : F32, y : F32, width : F32, height : F32, color_left : Color.Rgba, color_right : Color.Rgba }

	## Filled-circle parameters.
	DrawCircle : { center : Math.Vec2, radius : F32, color : Color.Rgba }

	## Circle-outline parameters.
	DrawCircleLines : { center : Math.Vec2, radius : F32, color : Color.Rgba, thickness : F32 }

	## Gradient-circle parameters.
	DrawCircleGradient : { center : Math.Vec2, radius : F32, color_inner : Color.Rgba, color_outer : Color.Rgba }

	## Line parameters.
	DrawLine : { start : Math.Vec2, end : Math.Vec2, color : Color.Rgba, thickness : F32 }

	## Filled-triangle parameters.
	DrawTriangle : { a : Math.Vec2, b : Math.Vec2, c : Math.Vec2, color : Color.Rgba }

	## Triangle-outline parameters.
	DrawTriangleLines : { a : Math.Vec2, b : Math.Vec2, c : Math.Vec2, color : Color.Rgba, thickness : F32 }

	## Filled-polygon parameters.
	DrawPolygon : { points : List(Math.Vec2), color : Color.Rgba }

	## Polygon-outline parameters.
	DrawPolygonLines : { points : List(Math.Vec2), color : Color.Rgba, thickness : F32 }

	## Independent-triangle parameters.
	DrawTriangles : DrawPolygon

	## Triangle-fan parameters.
	DrawTriangleFan : DrawPolygon

	## Triangle-strip parameters.
	DrawTriangleStrip : DrawPolygon

	## Open-polyline parameters.
	DrawLineStrip : DrawPolygonLines

	## Filled circular-sector parameters.
	DrawCircleSector : { center : Math.Vec2, radius : F32, start_angle : F32, end_angle : F32, segments : I32, color : Color.Rgba }

	## Circular-sector outline parameters.
	DrawCircleSectorLines : { center : Math.Vec2, radius : F32, start_angle : F32, end_angle : F32, segments : I32, color : Color.Rgba, thickness : F32 }

	## Filled ellipse parameters.
	DrawEllipse : { center : Math.Vec2, radius_x : F32, radius_y : F32, color : Color.Rgba }

	## Ellipse-outline parameters.
	DrawEllipseLines : { center : Math.Vec2, radius_x : F32, radius_y : F32, color : Color.Rgba, thickness : F32 }

	## Filled annular-sector parameters.
	DrawRing : { center : Math.Vec2, inner_radius : F32, outer_radius : F32, start_angle : F32, end_angle : F32, segments : I32, color : Color.Rgba }

	## Annular-sector outline parameters.
	DrawRingLines : { center : Math.Vec2, inner_radius : F32, outer_radius : F32, start_angle : F32, end_angle : F32, segments : I32, color : Color.Rgba, thickness : F32 }

	## FPS-counter parameters.
	DrawFps : { position : Math.Vec2, size : F32, color : Color.Rgba }

	## Text-drawing parameters.
	DrawText : { position : Math.Vec2, text : Str, size : F32, spacing : F32, color : Color.Rgba, font : [BuiltIn, Loaded(Font.FontHandle)] }

	## Prepared-text drawing parameters.
	DrawPreparedTextDraw : { prepared : Resource.Prepared, position : Math.Vec2, color : Color.Rgba }

	## Current frame dimensions.
	DrawFrameSize : Math.Size

	## Textured-rectangle parameters.
	DrawTextureDraw : { texture : Texture, source : Math.Rect, dest : Math.Rect, origin : Math.Vec2, rotation : F32, tint : Color.Rgba }

	## One textured-rectangle instance.
	DrawTextureInstance : { source : Math.Rect, dest : Math.Rect, origin : Math.Vec2, rotation : F32, tint : Color.Rgba }

	## Borrowed instances sharing one texture and hosted call.
	DrawTextureInstances : { texture : Texture, instances : List(DrawTextureInstance) }

	## Arbitrary textured-quad parameters.
	DrawTextureQuad : { texture : Texture, source : Math.Rect, top_left : Math.Vec2, bottom_left : Math.Vec2, bottom_right : Math.Vec2, top_right : Math.Vec2, q_top_left : F32, q_bottom_left : F32, q_bottom_right : F32, q_top_right : F32, tint : Color.Rgba }

	## Failures while opening one drawing scope.
	##
	## `ScopeLimit` is the scope stack already at its bound. `ScopeUnavailable`
	## is a handle that no longer resolves, or a flattened argument outside
	## what the backend accepts; the scopes that take neither cannot produce
	## it, and say so where they are used.
	DrawScopeError : [ScopeLimit, ScopeUnavailable]

	## Begin perspective 3D drawing with a camera.
	## Legal in `render!` only.
	draw_begin_camera_3d! : Camera.Camera3D => Try({}, DrawScopeError)

	## End 3D camera drawing and restore any outer 3D camera.
	## Legal in `render!` only.
	draw_end_camera_3d! : () => {}

	DrawTexturedVertex3D : { position : Math.Vec3, uv : Math.Vec2, tint : Color.Rgba }
	DrawTexturedTriangles3D : { texture : Texture, vertices : List(DrawTexturedVertex3D), indices : List(U32) }

	## Draw an immediate indexed textured-triangle batch.
	## Legal in `render!` only.
	draw_textured_triangles_3d! : DrawTexturedTriangles3D => {}

	## Begin 2D drawing with a camera.
	## Legal in `render!` only.
	draw_begin_camera! : Camera.Camera2D => Try({}, DrawScopeError)

	## End 2D camera drawing.
	## Legal in `render!` only.
	draw_end_camera! : () => {}

	## Blend modes supported by the native backend.
	DrawBlendMode : [Alpha, Additive, Multiplied, AddColors, SubtractColors, AlphaPremultiply]

	## Begin a scoped blend mode.
	## Legal in `render!` only.
	draw_begin_blend! : DrawBlendMode => Try({}, DrawScopeError)

	## Restore alpha blending.
	## Legal in `render!` only.
	draw_end_blend! : () => {}

	## Begin drawing to a render target.
	## Legal in `render!` only.
	draw_begin_render_texture! : TextureRenderTarget => Try({}, DrawScopeError)

	## End render-target drawing.
	## Legal in `render!` only.
	draw_end_render_texture! : () => {}

	## Begin clipping to a screen rectangle.
	## Legal in `render!` only.
	draw_begin_scissor! : DrawScissor => Try({}, DrawScopeError)

	## End scissor clipping.
	## Legal in `render!` only.
	draw_end_scissor! : () => {}

	## Begin custom-shader drawing and upload its complete value record.
	## Legal in `render!` only.
	draw_begin_shader! : Resource.Shader, List(ShaderUniformValue) => Try({}, DrawScopeError)

	## Restore the default shader.
	## Legal in `render!` only.
	draw_end_shader! : () => {}

	## Draw a filled circle.
	## Legal in `render!` only.
	draw_circle! : DrawCircle => {}

	## Draw a gradient-filled circle.
	## Legal in `render!` only.
	draw_circle_gradient! : DrawCircleGradient => {}

	## Draw a circle outline.
	## Legal in `render!` only.
	draw_circle_lines! : DrawCircleLines => {}

	## Clear the current drawing target.
	## Legal in `render!` only.
	draw_clear! : Color.Rgba => {}

	## Draw the current FPS.
	## Legal in `render!` only.
	draw_fps! : DrawFps => {}

	## Draw a line.
	## Legal in `render!` only.
	draw_line! : DrawLine => {}

	## Draw prepared text.
	## Legal in `render!` only.
	draw_prepared_text! : DrawPreparedTextDraw => {}

	## Get the current frame dimensions.
	## Legal in `render!` only.
	draw_frame_size! : () => DrawFrameSize

	## Draw a filled polygon.
	## Legal in `render!` only.
	draw_polygon! : DrawPolygon => {}

	## Draw a polygon outline.
	## Legal in `render!` only.
	draw_polygon_lines! : DrawPolygonLines => {}

	## Draw independent triangles.
	## Legal in `render!` only.
	draw_triangles! : DrawTriangles => {}

	## Draw a triangle fan.
	## Legal in `render!` only.
	draw_triangle_fan! : DrawTriangleFan => {}

	## Draw a triangle strip.
	## Legal in `render!` only.
	draw_triangle_strip! : DrawTriangleStrip => {}

	## Draw an open polyline.
	## Legal in `render!` only.
	draw_line_strip! : DrawLineStrip => {}

	## Draw a filled circular sector.
	## Legal in `render!` only.
	draw_circle_sector! : DrawCircleSector => {}

	## Draw a circular-sector outline.
	## Legal in `render!` only.
	draw_circle_sector_lines! : DrawCircleSectorLines => {}

	## Draw a filled ellipse.
	## Legal in `render!` only.
	draw_ellipse! : DrawEllipse => {}

	## Draw an ellipse outline.
	## Legal in `render!` only.
	draw_ellipse_lines! : DrawEllipseLines => {}

	## Draw a filled annular sector.
	## Legal in `render!` only.
	draw_ring! : DrawRing => {}

	## Draw an annular-sector outline.
	## Legal in `render!` only.
	draw_ring_lines! : DrawRingLines => {}

	## Draw a filled rectangle.
	## Legal in `render!` only.
	draw_rectangle! : DrawRectangle => {}

	## Draw a horizontal-gradient rectangle.
	## Legal in `render!` only.
	draw_rectangle_gradient_h! : DrawRectangleGradientH => {}

	## Draw a vertical-gradient rectangle.
	## Legal in `render!` only.
	draw_rectangle_gradient_v! : DrawRectangleGradientV => {}

	## Draw a rectangle outline.
	## Legal in `render!` only.
	draw_rectangle_lines! : DrawRectangleLines => {}

	## Draw a filled rounded rectangle.
	## Legal in `render!` only.
	draw_rounded_rectangle! : DrawRoundedRectangle => {}

	## Draw a rounded-rectangle outline.
	## Legal in `render!` only.
	draw_rounded_rectangle_lines! : DrawRoundedRectangleLines => {}

	## Draw text with a font.
	## Legal in `render!` only.
	draw_text! : DrawText => {}

	## Draw part of a texture into a rectangle.
	## Legal in `render!` only.
	draw_texture! : DrawTextureDraw => {}

	## Draw a batch of texture instances.
	## Legal in `render!` only.
	draw_texture_instances! : DrawTextureInstances => {}

	## Draw part of a texture as an arbitrary quad.
	## Legal in `render!` only.
	draw_texture_quad! : DrawTextureQuad => {}

	## Draw a filled counter-clockwise triangle.
	## Legal in `render!` only.
	draw_triangle! : DrawTriangle => {}

	## Draw a counter-clockwise triangle outline.
	## Legal in `render!` only.
	draw_triangle_lines! : DrawTriangleLines => {}

	## Capture interface
	## Validated recording request.
	CaptureStartRecording : {
		path : Str,
		format : [Png, Gif, WebM],
		fps : I32,
		limit : [Frames(U64), UntilStopped],
		scale_numerator : U32,
		scale_denominator : U32,
		every_nth : U32,
		timing : [RealTime, FixedStep],
		cursor : [NoCursor, DrawCursor],
		quality : [Fast, Balanced, Best],
	}

	## A finalized recording: the frames it holds and the file's size.
	CaptureStopped : {
		frames : U64,
		bytes : U64,
	}

	## Failures while finalizing a running recording.
	CaptureStopError : [PermissionDenied, NotRecording, AlreadyRecording, BudgetExceeded, PathInvalid, PathEscapesOutputDir, UnsupportedFormat, OutOfMemory, WriteFailed, EncodeFailed]

	## Scripted pointer state; inactive returns control to hardware.
	CaptureVirtualMouse : [Hardware, Virtual({ x : F32, y : F32, held : List(U64), wheel : F32 })]

	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	capture_set_virtual_mouse! : CaptureVirtualMouse => {}

	## Scripted held keys; inactive returns control to hardware.
	##
	## The host derives edges between consecutive states.
	CaptureVirtualKeys : [Hardware, Virtual({ keys : List(U64) })]

	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	capture_set_virtual_keys! : CaptureVirtualKeys => {}

	## Queue UTF-8 text for one delivery on the next frame.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	capture_set_virtual_text! : Str => {}

	## Failures while arming a recording.
	CaptureStartError : [PermissionDenied, AlreadyRecording, BudgetExceeded, PathEscapesOutputDir, PathInvalid, UnsupportedFormat, OutOfMemory, WriteFailed, EncodeFailed]

	## Arm recording and latch its result for the next `Input`.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	capture_start_recording! : Resource.Authority, CaptureStartRecording => Try({}, CaptureStartError)

	## Finalize the running recording and write its file.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	capture_stop_recording! : Resource.Authority => Try(CaptureStopped, CaptureStopError)

	## Failures while writing one framebuffer as PNG.
	CaptureScreenshotError : [PermissionDenied, AlreadyPending, Busy, PathEscapesOutputDir, PathInvalid, Unavailable, WriteFailed]

	## Write the next framebuffer as PNG, parking until complete.
	## Legal only in a task, where it parks the task; refused in `init!`, `update!`, and `render!`.
	capture_screenshot! : Resource.Authority, Str => Try({}, CaptureScreenshotError)

	## A render target and output path.
	CaptureTextureShot : {
		target : TextureRenderTarget,
		path : Str,
	}

	## Failures while exporting one render target as PNG.
	CaptureTextureShotError : [PermissionDenied, BudgetExceeded, Busy, OutOfMemory, PathEscapesOutputDir, PathInvalid, ReadbackFailed, TargetUnavailable, Unavailable, WriteFailed]

	## Read back a target, then park while encoding and writing its PNG.
	## Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.
	capture_screenshot_texture! : Resource.Authority, CaptureTextureShot => Try({}, CaptureTextureShotError)

	## The last presented frame or a render target.
	CapturePixelSource : [Screen, Target(TextureRenderTarget)]

	## One RGBA pixel.
	CapturePixel : {
		r : U8,
		g : U8,
		b : U8,
		a : U8,
	}

	## Failures while reading pixels back from a source.
	CapturePixelError : [BudgetExceeded, Busy, ReadbackFailed, RegionOutOfBounds, TargetUnavailable, Unavailable]

	## A source-relative pixel coordinate.
	CapturePixelProbe : {
		source : CapturePixelSource,
		x : I32,
		y : I32,
	}

	## Read one pixel synchronously.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	capture_read_pixel! : CapturePixelProbe => Try(CapturePixel, CapturePixelError)

	## A source-relative pixel rectangle.
	CaptureRegionProbe : {
		source : CapturePixelSource,
		x : I32,
		y : I32,
		width : I32,
		height : I32,
	}

	## Read a rectangle of a source as row-major, top-down RGBA8 bytes.
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	capture_read_region! : CaptureRegionProbe => Try(List(U8), CapturePixelError)

}

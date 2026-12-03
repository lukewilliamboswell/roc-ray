## Application callbacks, startup configuration, and per-cycle input.
##
## An app provides three callbacks:
##
## ```roc
## program = { init!, update!, render! }
## ```
##
## `init!` runs once after host facilities are ready and returns the first
## model. Use `App.init` to pair a `Config` with the callback.
##
## `update!` runs once per host cycle. It receives the model and one
## `App.Input`, calls host effects directly, starts tasks, and returns the next
## model -- or `Err(Exit(code))` to stop the app.
##
## `render!` receives that model and a `Draw.Frame`, and draws. It cannot
## change the model or do host work of any other kind.
##
## Each effect documents its legal phases. Host-state effects are legal in
## `init!`, `update!`, and tasks. Drawing effects are legal only in `render!`.
## Waiting effects are legal in `init!`, where they block startup, and in tasks,
## where they park the task. `Capture.Writer.screenshot!` is task-only because it
## waits for a frame to finish.
##
## Calling an effect from a phase it does not permit is a programmer error, not
## a runtime outcome: it stops the app at once with a message naming the
## effect, the phase it was called from, and where it belongs.
##
## Work that waits belongs on a task.
## `Task.spawn!(input, || ...)`, from `update!` or from another task, gives the
## host an effectful closure to run on its own stack. When the closure returns,
## its value is delivered as a message on `input.messages` in a later cycle, in
## the order the tasks finished. A task cannot read or write the model, so its
## message is the only thing it can say. See `Task`.
##
## The app ends when `update!` returns `Err(Exit(code))`, when the exit key is
## pressed, or when the user closes the window. By default the host closes the
## window itself. An app with work to finish first -- a save, say -- chooses
## `App.Config.with_close_request(Deliver)`: the request then arrives as
## `input.window.close_requested`, the window stays open, and the app exits when
## it is ready, typically once the message of the task it started arrives.
##
## For pure tests, build input with `App.Input.for_tests({})` and its `with_*`
## methods. Host resource types provide inert `stub` values for constructing
## models; stubs cannot test loading or resource lifetime.
import Host
import Resource
import Sqlite
import Udp
import Stderr
import Stdout
import Cmd
import Http
import Permission
import Keys
import Mouse

# Explicit equality keeps comparisons through the public FramePacing alias
# compilable with the pinned Roc compiler; derived equality loops on that path.
AppFramePacing := [VSync, Capped(I32), Uncapped].{

	## Compare two of these values.
	is_eq : AppFramePacing, AppFramePacing -> Bool
	is_eq = |a, b| match (a, b) {
		(VSync, VSync) => Bool.True
		(Capped(left), Capped(right)) => left == right
		(Uncapped, Uncapped) => Bool.True
		_ => Bool.False
	}
}

AppRecording := [NoRecording, Record(Capture.Recording)].{

	## Compare two of these values.
	is_eq : _
}

import Devices
import Window
import Time
import Capture
import Files
import AppTransport
import Font

App := [].{

	## One file dropped onto the window, and where the pointer was when it
	## landed.
	##
	## The path is the one the window system reported, absolute on every
	## platform. It is an observation, not access: the user dropping the file
	## is what grants it, so turn the path into a handle with
	## `io.files().accept_drop!` in the `update!` that received it, then read
	## through the handle on a task:
	##
	## ```roc
	## match io.files().accept_drop!(drop.path) {
	##     Ok(item) => Task.spawn!(input, || Opened(item.read_bytes!()))
	##     Err(PermissionDenied) => {}
	## }
	## ```
	##
	## A path kept past that `update!` is only a string.
	##
	## `position` is the pointer position the host sampled for the cycle the
	## drop arrived on, in the same logical coordinates as
	## `input.devices.mouse.position()`, so an app that has more than one drop
	## target can tell which one the file landed on.
	Dropped : { path : Str, position : { x : F32, y : F32 } }

	## Everything the host observed for one cycle, handed to `update!`.
	##
	## `messages` contains every task message delivered for this cycle, in the
	## order the tasks finished. Independent tasks may finish in any order; the
	## order they were spawned in does not constrain it.
	## `capture` contains the recording status sampled for this cycle.
	##
	## `dropped` contains the files dropped onto the window since the previous
	## input, in the order the window system reported them. Like a key press it
	## is an interval event rather than a latest value: it is empty on almost
	## every cycle, and exactly one call to `update!` sees any given drop. At
	## most 64 paths are delivered per cycle; a single drop with more has
	## its extra paths discarded, and `dropped_overflow` says so.
	Input(msg) := {
		devices : Devices.Snapshot,
		window : Window.Snapshot,
		time : Time.Cycle,
		messages : List(msg),
		capture : Capture.Status,
		dropped : List(Dropped),
		dropped_overflow : Bool,
	}.{

		## Return the complete structural input for platform-independent libraries.
		fields : Input(msg) -> {
			devices : Devices.Snapshot,
			window : Window.Snapshot,
			time : Time.Cycle,
			messages : List(msg),
			capture : Capture.Status,
			dropped : List(Dropped),
			dropped_overflow : Bool,
		}
		fields = |input| { devices: input.devices, window: input.window, time: input.time, messages: input.messages, capture: input.capture, dropped: input.dropped, dropped_overflow: input.dropped_overflow }

		## Build an input by stating every sampled field at once.
		##
		## This is the from-scratch constructor; `for_tests` is the one to use
		## when only a field or two matters, since it supplies neutral values
		## for the rest.
		##
		## Pass a structural record written out here. Use `fields` when reading an
		## existing input and the `with_*` methods when changing one field.
		from_fields : {
			devices : Devices.Snapshot,
			window : Window.Snapshot,
			time : Time.Cycle,
			messages : List(msg),
			capture : Capture.Status,
			dropped : List(Dropped),
			dropped_overflow : Bool,
		} -> Input(msg)
		from_fields = |sampled| Input.(sampled)

		## A neutral input for testing an app's pure update logic from an `expect`.
		##
		## Nothing is pressed, the window is an ordinary focused
		## `default_test_size` nobody has asked to close, the clock reads zero on
		## its first cycle, no messages arrived, and nothing is recording.
		## Customize it with the `with_*` methods, which is what makes a test say
		## only the one thing it is about:
		##
		## ```roc
		## expect
		##     input = App.Input.for_tests({}).with_devices(Devices.none.with_key_pressed(KeySpace))
		##     decide(model, input) == Jump
		## ```
		##
		## Building the model this is called with is the other half: every host
		## resource an app can hold has a resource-free `stub`
		## (`Text.font_stub`, `Audio.Sound.stub`, `Text.Prepared.stub`,
		## `Assets.Texture.stub`, ...), so a `Model` full of assets can be written
		## down in a pure test.
		##
		## `update!` itself is effectful, and an `expect` cannot call it. Keep
		## the decisions in pure functions (how each message changes the model,
		## whether to quit, which tasks to start) and test those; `update!` is
		## the thin shell that carries them out.
		for_tests : {} -> Input(msg)
		for_tests = |{}|
			Input.(
				{
					devices: Devices.none,
					window: { size: App.default_test_size, focused: Bool.True, minimized: Bool.False, close_requested: Bool.False },
					time: Time.first_cycle,
					messages: [],
					capture: Idle,
					dropped: [],
					dropped_overflow: Bool.False,
				},
			)

		## Replace this input's sampled device snapshot. Build one from `Devices.none`.
		with_devices : Input(msg), Devices.Snapshot -> Input(msg)
		with_devices = |Input.(sampled), devices| Input.({ ..sampled, devices: devices })

		## Replace this input's sampled window geometry and visibility, and
		## whether the user asked the window to close:
		##
		## ```roc
		## closing = input.with_window({ ..input.window, close_requested: Bool.True })
		## ```
		with_window : Input(msg), Window.Snapshot -> Input(msg)
		with_window = |Input.(sampled), window| Input.({ ..sampled, window: window })

		## Replace this input's clock sample. Use it to drive a second cycle:
		## `input.with_time({ ..Time.first_cycle, cycle_count: 1 })`.
		with_time : Input(msg), Time.Cycle -> Input(msg)
		with_time = |Input.(sampled), time| Input.({ ..sampled, time: time })

		## Deliver task messages on this input, in the order the tasks finished.
		with_messages : Input(msg), List(msg) -> Input(msg)
		with_messages = |Input.(sampled), messages| Input.({ ..sampled, messages: messages })

		## Deliver one more task message on this input, after any already there.
		with_message : Input(msg), msg -> Input(msg)
		with_message = |Input.(sampled), message| Input.({ ..sampled, messages: List.append(sampled.messages, message) })

		## Replace this input's sampled recording status.
		with_capture : Input(msg), Capture.Status -> Input(msg)
		with_capture = |Input.(sampled), capture| Input.({ ..sampled, capture: capture })

		## Deliver files dropped onto the window on this input.
		with_dropped : Input(msg), List(Dropped) -> Input(msg)
		with_dropped = |Input.(sampled), dropped| Input.({ ..sampled, dropped: dropped })

		## Say that this cycle's drop carried more paths than the host delivers,
		## which is what `input.dropped_overflow` reports.
		with_dropped_overflow : Input(msg), Bool -> Input(msg)
		with_dropped_overflow = |Input.(sampled), overflowed| Input.({ ..sampled, dropped_overflow: overflowed })
	}

	## The window size `Input.for_tests` reports. Ordinary rather than special:
	## a test that depends on the size should say so with `with_window`.
	default_test_size : { width : I32, height : I32 }
	default_test_size = { width: 800, height: 600 }

	## Mutually exclusive frame pacing strategy: `VSync`, `Capped(fps)`, or
	## `Uncapped`. Config normalization maps a non-positive `Capped` value to
	## `Uncapped` before a `Config` can be created.
	##
	## The signature names the module-private nominal this is an alias of;
	## `App.FramePacing` is the name to write.
	FramePacing : AppFramePacing

	## Which key, if any, ends the app: `ExitKey(key)` or `NoExitKey`, which
	## disables the behaviour. The exit key ends the app directly, before
	## `update!` sees the press, whatever `CloseRequest` says, and a scripted
	## press (`--host-keys`, `Keys.set_source!`) does the same as a real one.
	##
	## This is `Keys.ExitKey`, re-exported. The signature renders as
	## `ExitKey : ExitKey` because the alias and the nominal share a name; they
	## are one type, and a value passes between the two spellings freely.
	ExitKey : Keys.ExitKey

	## What happens when the user asks the window to close, with its close
	## button or the system's quit command.
	##
	## - `Exit`, the default: the host closes the window and the app ends
	##   before the next `update!`. Live tasks are cancelled and their messages
	##   are never delivered.
	## - `Deliver`: the host keeps the window open and reports the request as
	##   `input.window.close_requested` on the next cycle. The app ends when
	##   `update!` returns `Err(Exit(code))`, so it can finish a save first.
	##
	## The exit key is separate from both; see `ExitKey`.
	CloseRequest : [Exit, Deliver]

	## Validated startup configuration. Its fields cannot be updated directly;
	## use its `with_*` methods so startup invariants are preserved.
	Config :: {
		title : Str,
		width : I32,
		height : I32,
		min_width : I32,
		min_height : I32,
		frame_pacing : AppFramePacing,
		resizable : Bool,
		fullscreen : Bool,
		msaa : Bool,
		cursor : Mouse.CursorMode,
		exit_key : Keys.ExitKey,
		close_request : CloseRequest,
		visible : Bool,
		output_dir : Str,
		recording : AppRecording,
		default_font : { path : Str, size : I32 },
		app_id : Str,
		permissions : List(Permission),
	}.{

		## Return a config with a different window title.
		with_title : Config, Str -> Config
		with_title = |cfg, value| { ..cfg, title: value }

		## Return a config with different initial logical dimensions. Each
		## non-positive dimension independently falls back to the 800x600 default.
		with_size : Config, { width : I32, height : I32 } -> Config
		with_size = |cfg, dims| {
			..cfg,
			width: normalize_dimension(dims.width, default_width),
			height: normalize_dimension(dims.height, default_height),
		}

		## Return a config with a minimum window size the user cannot shrink
		## past. Each negative dimension is clamped to `0`, which means "no
		## limit" in that axis. A minimum only takes effect on a resizable
		## window, so pair this with `with_resizable(Bool.True)`.
		with_min_size : Config, { width : I32, height : I32 } -> Config
		with_min_size = |cfg, dims| {
			..cfg,
			min_width: normalize_min_dimension(dims.width),
			min_height: normalize_min_dimension(dims.height),
		}

		## Return a config with a validated frame-pacing strategy.
		with_frame_pacing : Config, FramePacing -> Config
		with_frame_pacing = |cfg, value| { ..cfg, frame_pacing: normalize_pacing(value) }

		## Return a config with a different exit key. `NoExitKey` stops any key
		## from ending the app; the window's close button still works, as
		## `with_close_request` says.
		with_exit_key : Config, ExitKey -> Config
		with_exit_key = |cfg, value| { ..cfg, exit_key: value }

		## Choose what the window's close button does: `Exit` (the default)
		## ends the app, and `Deliver` reports the request to `update!` and
		## leaves ending the app to it.
		##
		## ```roc
		## config = App.default.with_close_request(Deliver)
		##
		## update! = |model, input, io| {
		##     if input.window.close_requested and !model.saving {
		##         saves = model.saves
		##         Task.spawn!(input, || Saved(saves.write_text!("save.json", encode(model))))
		##         Ok({ ..model, saving: Bool.True })
		##     } else if model.saving and List.len(input.messages) > 0 {
		##         Err(Exit(0))
		##     } else {
		##         Ok(model)
		##     }
		## }
		## ```
		##
		## Under `Deliver` an app that never exits cannot be closed with the
		## button, so return `Err(Exit(code))` once the request is handled.
		## `--host-close=CYCLE` makes a request on a given cycle in a
		## headless or hidden run, so a test can script it.
		##
		## The exit key is not a close request. Under either choice it ends the
		## app directly, before `update!` sees the press, so with the default
		## `ExitKey(KeyEscape)` Escape still quits a `Deliver` app without a
		## save. An app that must finish work on every way out also sets
		## `with_exit_key(NoExitKey)` and handles the key it wants in
		## `update!`.
		with_close_request : Config, CloseRequest -> Config
		with_close_request = |cfg, value| { ..cfg, close_request: value }

		## Return a config with a different initial cursor mode. `Locked` is
		## retained by the host and reasserted when the real window first gains or
		## later regains focus; the app does not need to repeat it from `init!`.
		with_cursor_mode : Config, Mouse.CursorMode -> Config
		with_cursor_mode = |cfg, value| { ..cfg, cursor: value }

		## Return a config that enables or disables native window resizing.
		with_resizable : Config, Bool -> Config
		with_resizable = |cfg, value| { ..cfg, resizable: value }

		## Return a config that starts in or out of fullscreen mode.
		with_fullscreen : Config, Bool -> Config
		with_fullscreen = |cfg, value| { ..cfg, fullscreen: value }

		## Return a config that asks for 4x multisample anti-aliasing (MSAA) on
		## the window, which smooths the stair-stepped edges of shapes and lines
		## drawn to it. It is off by default.
		##
		## The graphics driver decides: one that cannot multisample the window
		## may open it without, and the app runs the same either way. Only what
		## is drawn to the window is multisampled. A render texture is not, so
		## drawing scoped by `with_render_texture!` keeps hard edges.
		with_msaa : Config, Bool -> Config
		with_msaa = |cfg, value| { ..cfg, msaa: value }

		## Return a config whose window is shown or hidden at startup.
		##
		## A hidden window still renders on the GPU, so `Capture` works exactly
		## as it does with a visible one -- useful for rendering a chart or a
		## short clip to a file without a window appearing. This is not the same
		## as the host's `--host-headless` flag, which draws nothing at all, and it
		## still needs a display server (wrap it in `xvfb-run` on a machine
		## without one).
		with_visible : Config, Bool -> Config
		with_visible = |cfg, value| { ..cfg, visible: value }

		## Return a config whose captures are written under a different
		## directory, created on first use.
		##
		## Captures are the app's own output, so writing them needs no
		## permission; in exchange the directory is confined. It is relative to
		## the working directory and may not be absolute or contain `..`, and
		## the host refuses to start with one that does. Every `Capture` path
		## resolves beneath it, and one that would escape it is refused rather
		## than rewritten. An empty value means the working directory.
		with_output_dir : Config, Str -> Config
		with_output_dir = |cfg, value| { ..cfg, output_dir: value }

		## Store a recording description in the configuration. This is pure data;
		## start it explicitly with `io.capture().start!(recording)` in `init!`.
		with_recording : Config, Capture.Recording -> Config
		with_recording = |cfg, value| { ..cfg, recording: Record(value) }

		## Return a config with startup recording disabled.
		without_recording : Config -> Config
		without_recording = |cfg| { ..cfg, recording: NoRecording }

		## Load the startup default font from a working-directory-relative asset
		## path at the requested base pixel size. The path is validated and loaded
		## once before `Io.default_font!` returns it.
		##
		## Reading it needs a declared directory covering the path, such as
		## `Directory("assets", ReadOnly)`.
		with_default_font : Config, { path : Str, size : I32 } -> Config
		with_default_font = |cfg, value| { ..cfg, default_font: value }

		## Name the app for its private storage: the data, config, and cache
		## directories `Files` keeps for it under the user's home.
		##
		## Use a reverse-DNS style name the app will keep, such as
		## `"dev.example.pong"` -- 1 to 128 ASCII letters, digits, `.`, `-`, or
		## `_`. It becomes a directory name, so if you change it later, the app
		## can no longer find its saved data. An app that never touches private storage
		## does not need one.
		with_app_id : Config, Str -> Config
		with_app_id = |cfg, value| { ..cfg, app_id: value }

		## Declare access beyond the app's own resources: a network origin, a
		## directory, a program, an environment variable, the clipboard. The
		## declaration is the grant; see `Permission`.
		##
		## Call it once per declaration. Declarations accumulate, and a
		## duplicate is harmless.
		with_permission : Config, Permission -> Config
		with_permission = |cfg, value| { ..cfg, permissions: cfg.permissions.append(value) }

		## Declare several permissions at once, in order, as repeated
		## `with_permission` calls would:
		##
		## ```roc
		## App.default.with_permissions([HttpOrigin("https://api.example.com"), EnvVar("API_TOKEN")])
		## ```
		with_permissions : Config, List(Permission) -> Config
		with_permissions = |cfg, values| { ..cfg, permissions: cfg.permissions.concat(values) }

		## Inspect the window title.
		title : Config -> Str
		title = |cfg| cfg.title

		## Inspect the initial logical window dimensions.
		size : Config -> { width : I32, height : I32 }
		size = |cfg| { width: cfg.width, height: cfg.height }

		## Inspect the minimum window size. A `0` in either axis means the
		## window is unconstrained in that direction.
		min_size : Config -> { width : I32, height : I32 }
		min_size = |cfg| { width: cfg.min_width, height: cfg.min_height }

		## Inspect the selected frame-pacing strategy.
		frame_pacing : Config -> FramePacing
		frame_pacing = |cfg| cfg.frame_pacing

		## Inspect the selected initial cursor mode.
		cursor_mode : Config -> Mouse.CursorMode
		cursor_mode = |cfg| cfg.cursor

		## Inspect whether the window is natively resizable.
		resizable : Config -> Bool
		resizable = |cfg| cfg.resizable

		## Inspect whether the window starts fullscreen.
		fullscreen : Config -> Bool
		fullscreen = |cfg| cfg.fullscreen

		## Inspect whether the window asks for multisample anti-aliasing.
		msaa : Config -> Bool
		msaa = |cfg| cfg.msaa

		## Inspect the selected exit key.
		exit_key : Config -> ExitKey
		exit_key = |cfg| cfg.exit_key

		## Inspect what the window's close button does.
		close_request : Config -> CloseRequest
		close_request = |cfg| cfg.close_request

		## Inspect whether the window is shown at startup.
		visible : Config -> Bool
		visible = |cfg| cfg.visible

		## Inspect the directory captures are written under.
		output_dir : Config -> Str
		output_dir = |cfg| cfg.output_dir

		## Inspect whether the app records itself from startup.
		recording : Config -> [NoRecording, Record(Capture.Recording)]
		recording = |cfg| match cfg.recording {
			NoRecording => NoRecording
			Record(value) => Record(value)
		}

		## Inspect the configured startup default-font intent. An empty path means
		## the backend's built-in font.
		default_font : Config -> { path : Str, size : I32 }
		default_font = |cfg| cfg.default_font

		## Inspect the app id. Empty means none was declared.
		app_id : Config -> Str
		app_id = |cfg| cfg.app_id

		## Inspect the declared permissions, in declaration order.
		permissions : Config -> List(Permission)
		permissions = |cfg| cfg.permissions
	}

	## Application-lifetime authority supplied by the host to init! and update!.
	## Accessors are pure, allocation-free selections. Keep individual capabilities
	## in helpers and task closures; effects retain their documented phase rules.
	Io :: Resource.Authority.{

		## Private adapter construction. The argument cannot be manufactured by applications.
		for_host : Resource.Authority -> Io
		for_host = |authority| Io.(authority)

		## IO for pure tests. The stub grants no declared or application-scoped
		## authority. Effects that require such authority return `PermissionDenied`.
		stub : Io
		stub = Io.(Resource.Authority.stub)

		## Select files authority without performing an effect.
		files : Io -> Files.Access
		files = |Io.(authority)| Files.Access.for_host(authority)

		## Select http authority without performing an effect.
		http : Io -> Http.Client
		http = |Io.(authority)| Http.Client.for_host(authority)

		## Select commands authority without performing an effect.
		commands : Io -> Cmd.Runner
		commands = |Io.(authority)| Cmd.Runner.for_host(authority)

		## Select stdout authority without performing an effect.
		stdout : Io -> Stdout.Writer
		stdout = |Io.(authority)| Stdout.Writer.for_host(authority)

		## Select stderr authority without performing an effect.
		stderr : Io -> Stderr.Writer
		stderr = |Io.(authority)| Stderr.Writer.for_host(authority)

		## Select udp authority without performing an effect.
		udp : Io -> Udp.Network
		udp = |Io.(authority)| Udp.Network.for_host(authority)

		## Select sqlite authority without performing an effect.
		sqlite : Io -> Sqlite.Service
		sqlite = |Io.(authority)| Sqlite.Service.for_host(authority)

		## Select clipboard authority without performing an effect.
		clipboard : Io -> Window.Clipboard
		clipboard = |Io.(authority)| Window.Clipboard.for_host(authority)

		## Select capture authority without performing an effect.
		capture : Io -> Capture.Writer
		capture = |Io.(authority)| Capture.Writer.for_host(authority)

		## Select environment access.
		env : Io -> Environment
		env = |Io.(authority)| Environment.(authority)

		## Stop the application with the given exit code at the end of the
		## current host cycle.
		##
		## The call returns, the cycle finishes -- including its `render!` --
		## and then the host shuts down in the ordinary way: live tasks are
		## cancelled, and a message nobody has received yet is never delivered.
		## Called from `init!`, the app still runs one host cycle first.
		##
		## `update!` usually stops by returning `Err(Exit(code))`; this is the
		## spelling for `init!` and for a task. Legal in `init!`, `update!`, and
		## tasks; refused in `render!`.
		exit! : Io, I32 => {}
		exit! = |io, code| app_exit!(io, code)

		## Return the complete process argument list supplied by the launcher.
		##
		## The first element is `argv[0]`, followed by application-owned arguments
		## in order. The host removes its reserved `--host-*` switches before this
		## list reaches the app. The value is stable for the process lifetime.
		##
		## Legal only in `init!`. Keep what `update!` needs from it in the model.
		## `App.init_for_args` is the other way to read argv, before the window
		## exists.
		args! : Io => List(Str)
		args! = |io| app_args!(io)

		## Draw one number from the operating system's entropy source.
		##
		## This is the only thing in the platform that makes a run differ from the
		## last one by itself, and it is deliberately the app's decision:
		##
		## ```roc
		## seed = Random.seed(U64.to_u32_wrap(io.entropy!()))
		## ```
		##
		## Keep the returned `Random.State` in the model and draw with pure
		## `Random.Generator` values during `update!`, so the run is reproducible
		## from its seed. A run that must reproduce writes a constant seed instead
		## and never calls this; a run that should vary calls it once. Nothing else
		## about the platform is affected either way, because the generator's state
		## is the model's rather than the host's.
		##
		## The entropy is real in every mode, including headless: determinism comes
		## from an app choosing a fixed seed, not from the host quietly handing out
		## the same "random" number on every run.
		##
		## Legal only in `init!`.
		entropy! : Io => U64
		entropy! = |io| app_entropy!(io)

		## Get a varying startup number in the inclusive range `[min, max]`.
		##
		## Legal only in `init!`. `entropy!` is the one to seed a generator from:
		## it draws on the operating system rather than on the backend's own
		## generator, and it says what it is for. This remains for a one-off value
		## in a range, such as a jittered start position that nothing else depends
		## on.
		random_i32! : Io, I32, I32 => I32
		random_i32! = |io, min, max| app_random_i32!(io, min, max)

		## Suggest positive initial window dimensions to the window manager.
		##
		## Answers `Err(NotSupported)` on a target whose windows cannot be resized.
		## Call as `io.suggest_window_size!(size)`. Legal in `init!`, `update!`, and tasks; refused in `render!`.
		## A running app resizes itself with `Window.suggest_size!`, which makes
		## the same host call, and only this spelling can report a refusal.
		suggest_window_size! : Io, { width : I32, height : I32 } => Try({}, [InvalidSize, NotSupported])
		suggest_window_size! = |io, size| app_suggest_window_size!(io, size)

		## Suggest the smallest window size the user can drag the window down to.
		##
		## Each negative dimension is clamped to `0`, which leaves that axis
		## unconstrained. The minimum only applies to a resizable window, so pair it
		## with `App.default.with_resizable(Bool.True)`. Call as
		## `io.suggest_window_min_size!(size)`. Legal in `init!`, `update!`, and tasks; refused in `render!`.
		suggest_window_min_size! : Io, { width : I32, height : I32 } => {}
		suggest_window_min_size! = |io, size| app_suggest_window_min_size!(io, size)

		## Set raylib's CPU-side frame-rate cap.
		##
		## Values at or below zero render uncapped. This neither selects a software
		## renderer nor controls VSync. Call as `io.set_target_fps!(fps)`.
		## Legal in `init!`, `update!`, and tasks; refused in `render!`. A running app changes the cap with
		## `Window.set_target_fps!`.
		set_target_fps! : Io, I32 => {}
		set_target_fps! = |io, fps| app_set_target_fps!(io, fps)

		## Set which key ends the app, or `NoExitKey` to stop any key from
		## ending it.
		##
		## The exit key ends the app directly, before `update!` sees the press,
		## whatever `Config.with_close_request` chose; the window's close button
		## follows `with_close_request` and is unaffected by this. Call as
		## `io.set_exit_key!(NoExitKey)`. Legal in `init!`, `update!`, and
		## tasks; refused in `render!`.
		set_exit_key! : Io, ExitKey => {}
		set_exit_key! = |io, key| app_set_exit_key!(io, key)

		## Apply cursor visibility and capture atomically through one tagged
		## operation. Legal in `init!`, `update!`, and tasks; refused in `render!`. `Mouse.set_cursor_mode!` is the same
		## change from `update!` or a task.
		set_cursor_mode! : Io, Mouse.CursorMode => {}
		set_cursor_mode! = |io, mode| app_set_cursor_mode!(io, mode)

		## Set the native operating-system cursor shape. Legal in `init!`, `update!`, and tasks; refused in `render!`.
		## `Mouse.set_cursor!` is the same change from `update!` or a task.
		set_cursor! : Io, Mouse.Cursor => {}
		set_cursor! = |io, cursor| app_set_cursor!(io, cursor)

		## Return the configured startup font, or the backend's built-in font when
		## none was configured. A configured path is resolved from the process
		## working directory. The host loads it once; repeat calls return retained
		## aliases of the same resource. Legal only in `init!`.
		##
		## Reading a configured file needs a declared directory covering its path,
		## such as `WorkingDirectory(ReadOnly)`; calling this with no
		## file declaration at all stops the app with a message naming one.
		default_font! : Io => Try(Font, [PermissionDenied, AssetPathInvalid, AssetNotFound, AssetReadFailed, FontLoadFailed, ResourceLimit])
		default_font! = |io| app_default_font!(io)
	}

	## Opaque access to startup environment variables.
	Environment :: Resource.Authority.{

		## Read a variable. The name must be declared with `EnvVar`, or
		## covered by `EnvAny`; an undeclared name is `PermissionDenied`,
		## and reading with no environment declaration at all stops the app as a
		## programmer error. Legal only in `init!`.
		read! : Environment, Str => Try(Str, [NotFound, PermissionDenied])
		read! = |Environment.(authority), key| match Host.app_read_env!(authority, key) {
			Ok(value) => Ok(value)
			Err(NotFound) => Err(NotFound)
			Err(PermissionDenied) => Err(PermissionDenied)
		}
	}

	## Effectful startup callback run after the host has initialized raylib and
	## audio. Return `Ok(model)` to start the app, `Err(Exit(code))` to quit
	## before the first frame, or let other initialization errors propagate.
	InitCallback(model, errors) : Io => Try(model, [Exit(I64), ..errors])

	## Pure startup configuration chosen from the complete process argv before
	## the host creates its native window. This is where an app can opt into a
	## hidden recording mode based on its own command-line flags.
	ConfigForArgs : List(Str) -> Config

	## Startup configuration paired with an effectful model initializer.
	Init(model, errors) : {
		config : ConfigForArgs,
		run! : InitCallback(model, errors),
	}

	## Default 800x600 window configuration capped at 240 FPS.
	default : Config
	default = {
		title: "RocRay",
		width: default_width,
		height: default_height,
		min_width: 0,
		min_height: 0,
		frame_pacing: Capped(240),
		resizable: Bool.False,
		fullscreen: Bool.False,
		msaa: Bool.False,
		cursor: Visible,
		exit_key: ExitKey(KeyEscape),
		close_request: Exit,
		visible: Bool.True,
		output_dir: ".",
		recording: NoRecording,
		default_font: { path: "", size: 20 },
		app_id: "",
		permissions: [],
	}

	## Build initialization from a fixed startup configuration.
	init : Config, InitCallback(model, errors) -> Init(model, errors)
	init = |config, callback!| { config: |_args| config, run!: callback! }

	## Build initialization from an argv-aware startup configuration.
	init_for_args : ConfigForArgs, InitCallback(model, errors) -> Init(model, errors)
	init_for_args = |config_for_args, callback!| { config: config_for_args, run!: callback! }
}

default_width : I32
default_width = 800

default_height : I32
default_height = 600

normalize_pacing : AppFramePacing -> AppFramePacing
normalize_pacing = |value|
	match value {
		Capped(fps) => if (fps <= 0) Uncapped else value
		_ => value
	}

normalize_dimension : I32, I32 -> I32
normalize_dimension = |value, fallback| if (value > 0) value else fallback

## Unlike `normalize_dimension`, `0` is a meaningful minimum: raylib maps it to
## GLFW_DONT_CARE, leaving that axis unconstrained. Only negatives are clamped.
normalize_min_dimension : I32 -> I32
normalize_min_dimension = |value| if (value > 0) value else 0

## VSync can be selected explicitly.
expect App.default.with_frame_pacing(VSync).frame_pacing() == VSync

## A negative cap becomes uncapped.
expect App.default.with_frame_pacing(Capped(-5)).frame_pacing() == Uncapped

## The default cap is 240 frames per second.
expect App.default.frame_pacing() == Capped(240)

## Permission builders preserve declaration order.
expect App.default.with_permission(HttpAny).with_permissions([EnvVar("A"), ClipboardRead]).permissions() == [HttpAny, EnvVar("A"), ClipboardRead]

## The default configuration grants no additional permissions.
expect App.default.permissions() == []

## The default cap differs from a 60 FPS cap.
expect App.default.frame_pacing() != Capped(60)

## The default pacing differs from VSync.
expect App.default.frame_pacing() != VSync

## VSync differs from uncapped pacing.
expect App.default.with_frame_pacing(VSync).frame_pacing() != Uncapped

## Uncapped pacing differs from a 240 FPS cap.
expect App.default.with_frame_pacing(Uncapped).frame_pacing() != Capped(240)

## The cursor can start hidden.
expect App.default.with_cursor_mode(Hidden).cursor_mode() == Hidden

## A custom title replaces the default.
expect App.default.with_title("Test").title() == "Test"

## The default window is 800 by 600 logical pixels.
expect App.default.size() == { width: 800, height: 600 }

## A valid size replaces both dimensions.
expect App.default.with_size({ width: 320, height: 240 }).size() == { width: 320, height: 240 }

## Two invalid dimensions use the default size.
expect App.default.with_size({ width: 0, height: -5 }).size() == { width: 800, height: 600 }

## An invalid width uses the default width and preserves the valid height.
expect App.default.with_size({ width: -1, height: 720 }).size() == { width: 800, height: 720 }

## The default minimum leaves both dimensions unconstrained.
expect App.default.min_size() == { width: 0, height: 0 }

## A positive minimum constrains both dimensions.
expect App.default.with_min_size({ width: 400, height: 300 }).min_size() == { width: 400, height: 300 }

## Negative minima leave both dimensions unconstrained.
expect App.default.with_min_size({ width: -1, height: -20 }).min_size() == { width: 0, height: 0 }

## Escape is the default exit key.
expect App.default.exit_key() == ExitKey(KeyEscape)

## The exit key can be disabled.
expect App.default.with_exit_key(NoExitKey).exit_key() == NoExitKey

## Space differs from the default exit key.
expect App.default.exit_key() != ExitKey(KeySpace)

## The default exit key is enabled.
expect App.default.exit_key() != NoExitKey

## Disabling the exit key changes the default binding.
expect App.default.with_exit_key(NoExitKey).exit_key() != ExitKey(KeyEscape)

## A raw key code can identify the exit key.
expect App.default.with_exit_key(ExitKey(Raw(256))).exit_key() == ExitKey(Raw(256))

## Different raw exit key codes compare unequal.
expect App.default.with_exit_key(ExitKey(Raw(256))).exit_key() != ExitKey(Raw(257))

## A raw exit key and a named exit key compare unequal.
expect App.default.with_exit_key(ExitKey(Raw(256))).exit_key() != ExitKey(KeyEscape)

## The host handles close requests by default.
expect App.default.close_request() == Exit

## The application can receive close requests.
expect App.default.with_close_request(Deliver).close_request() == Deliver

## Delivering a close request keeps it distinct from Exit.
expect App.default.with_close_request(Deliver).close_request() != Exit

## The configuration can restore host handling of close requests.
expect App.default.with_close_request(Deliver).with_close_request(Exit).close_request() == Exit

## The window can be made resizable.
expect App.default.with_resizable(Bool.True).resizable()

## The window can start fullscreen.
expect App.default.with_fullscreen(Bool.True).fullscreen()

## The default window leaves MSAA off.
expect !(App.default.msaa())

## The window can ask for MSAA.
expect App.default.with_msaa(Bool.True).msaa()

## The default window is visible.
expect App.default.visible()

## The window can start hidden.
expect !(App.default.with_visible(Bool.False).visible())

## The default capture output directory is the working directory.
expect App.default.output_dir() == "."

## The capture output directory can be selected.
expect App.default.with_output_dir("captures").output_dir() == "captures"

## The default configuration describes no recording.
expect App.default.recording() == NoRecording

## The configuration can describe a recording.
expect App.default.with_recording(Capture.default).recording() == Record(Capture.default)

# --- Constructing a Input, so a pure test can exercise an app's update logic ------

## A component's model and message, so the recipe `Input.for_tests` documents is
## exercised here rather than only described. `counter_decide` is the pure core
## an app keeps behind its effectful `update!`: it applies the messages and
## decides what to do, and `update!` performs the decision.
CounterModel : { ticks : U64, quitting : Bool }

CounterMessage : [Tick]

CounterDecision : [Quit, Continue(CounterModel)]

fresh_counter : CounterModel
fresh_counter = { ticks: 0, quitting: Bool.False }

counter_decide : CounterModel, App.Input(CounterMessage) -> CounterDecision
counter_decide = |model, input| {
	ticked = List.fold(input.messages, model, |acc, _message| { ..acc, ticks: acc.ticks + 1 })
	if input.devices.key_pressed(KeyQ) {
		Quit
	} else {
		Continue(ticked)
	}
}

## The neutral input, named once so the assertions below read as differences
## from it rather than as a dozen separate constructions.
neutral_input : App.Input(CounterMessage)
neutral_input = App.Input.for_tests({})

## One dropped file, named once so the drop assertions below read as one idea.
## An absolute path is what the window system provides, and `Files` reads it
## as given.
dropped_png : App.Dropped
dropped_png = { path: "/home/user/pictures/holiday.png", position: { x: 120, y: 64 } }

## Every field of the neutral input, stated. A default nobody can see is a
## default nobody can rely on.
expect neutral_input.messages == []

## The neutral capture status is idle.
expect neutral_input.capture == Idle

## The neutral input has no dropped files.
expect neutral_input.dropped == []

## The neutral input has no drop overflow.
expect !(neutral_input.dropped_overflow)

## The neutral input uses the first cycle's timing.
expect neutral_input.time == Time.first_cycle

## The neutral window is focused, visible, and has no close request.
expect neutral_input.window == { size: { width: 800, height: 600 }, focused: Bool.True, minimized: Bool.False, close_requested: Bool.False }

## The neutral input records no Escape press.
expect !(neutral_input.devices.key_pressed(KeyEscape))

## The neutral input has no held left mouse button.
expect !(neutral_input.devices.mouse.button_down(Left))

## The neutral input has no gamepad in slot one.
expect match neutral_input.devices.gamepad(One) {
	Disconnected => True
	Connected(_) => False
}

## The neutral input is `Devices.none`, so it is writable: this is the property
## that makes "SPACE was pressed this input" expressible at all.
expect neutral_input.with_devices(Devices.none.with_key_pressed(KeySpace)).devices.key_pressed(KeySpace)

## Each `with_*` replaces one field and leaves the rest of the sample alone.
expect neutral_input.with_messages([Tick, Tick]).messages == [Tick, Tick]

## Appending messages preserves their order.
expect neutral_input.with_message(Tick).with_message(Tick).messages == [Tick, Tick]

## The time can be replaced with a later cycle.
expect neutral_input.with_time({ ..Time.first_cycle, cycle_count: 7, elapsed_seconds: 0.25 }).time.cycle_count == 7

## The window snapshot can be replaced with different geometry.
expect neutral_input.with_window({ size: { width: 320, height: 240 }, focused: Bool.False, minimized: Bool.True, close_requested: Bool.False }).window.size == { width: 320, height: 240 }

## A close request is expressible in a pure test, so the decision an app makes
## about it can be tested without a window.
expect neutral_input.with_window({ ..neutral_input.window, close_requested: Bool.True }).window.close_requested

## A close request preserves the rest of the window snapshot.
expect neutral_input.with_window({ ..neutral_input.window, close_requested: Bool.True }).window.size == App.default_test_size

## A test input can report an active recording.
expect neutral_input.with_capture(Active({ frames: 3, dropped: 0 })).capture == Active({ frames: 3, dropped: 0 })

## Replacing messages preserves the window snapshot.
expect neutral_input.with_messages([Tick]).window == neutral_input.window

## A test input can carry a dropped file.
expect neutral_input.with_dropped([dropped_png]).dropped == [dropped_png]

## Setting dropped files preserves the overflow flag.
expect neutral_input.with_dropped([dropped_png]).dropped_overflow == Bool.False

## A test input can mark dropped file overflow.
expect neutral_input.with_dropped_overflow(Bool.True).dropped_overflow

## Drop overflow can be set independently of dropped files.
expect neutral_input.with_dropped_overflow(Bool.True).dropped == []

## A finished capture preserves the cycle timing.
expect neutral_input.with_capture(Finished({ frames: 30, bytes: 4096 })).time == neutral_input.time

## `from_fields` states the whole sample at once, for a test that would rather
## write every field down than start from `for_tests` and override.
expect
	App.Input.from_fields({
		devices: Devices.none.with_key_pressed(KeyEscape),
		window: { size: { width: 320, height: 240 }, focused: Bool.False, minimized: Bool.True, close_requested: Bool.False },
		time: Time.first_cycle,
		messages: [Tick],
		capture: Idle,
		dropped: [],
		dropped_overflow: Bool.False,
	})
		.messages
		== [Tick]

## A drop is stated the same way, and `dropped_overflow` travels with it.
expect
	App.Input.from_fields({
		devices: Devices.none,
		window: { size: App.default_test_size, focused: Bool.True, minimized: Bool.False, close_requested: Bool.False },
		time: Time.first_cycle,
		messages: [],
		capture: Idle,
		dropped: [dropped_png],
		dropped_overflow: Bool.True,
	})
		.dropped
		== [dropped_png]

## Q decides to shut down. (Escape is the default exit key, which the host
## handles before `update!` sees it, so an app never checks it by hand.)
expect counter_decide(fresh_counter, neutral_input.with_devices(Devices.none.with_key_pressed(KeyQ))) == Quit

## An ordinary input lets the app continue.
expect counter_decide(fresh_counter, neutral_input) == Continue(fresh_counter)

## Delivered messages are applied in the order the input lists them.
expect counter_decide(fresh_counter, neutral_input.with_messages([Tick, Tick, Tick])) == Continue({ ticks: 3, quitting: Bool.False })

## Private IO implementations.
app_exit! : App.Io, I32 => {}
app_exit! = |_startup, code| Host.app_exit!(code)

app_args! : App.Io => List(Str)
app_args! = |_startup| Host.app_args!()

app_entropy! : App.Io => U64
app_entropy! = |_startup| Host.random_entropy!()

app_random_i32! : App.Io, I32, I32 => I32
app_random_i32! = |_startup, min, max| Host.random_i32!(min, max)

app_suggest_window_size! : App.Io, { width : I32, height : I32 } => Try({}, [InvalidSize, NotSupported])
app_suggest_window_size! = |_startup, size|
	if size.width <= 0 or size.height <= 0 {
		Err(InvalidSize)
	} else {
		match Host.window_suggest_size!(size) {
			Ok({}) => Ok({})
			Err(NotSupported) => Err(NotSupported)
		}
	}

app_suggest_window_min_size! : App.Io, { width : I32, height : I32 } => {}
app_suggest_window_min_size! = |_startup, size|
	Host.window_suggest_min_size!({
		width: if (size.width > 0) size.width else 0,
		height: if (size.height > 0) size.height else 0,
	})

app_set_target_fps! : App.Io, I32 => {}
app_set_target_fps! = |_startup, fps| Host.window_set_target_fps!(fps)

app_set_exit_key! : App.Io, App.ExitKey => {}
app_set_exit_key! = |_startup, key| Host.keys_set_exit_key!(Keys.exit_key_code(key))

app_set_cursor_mode! : App.Io, Mouse.CursorMode => {}
app_set_cursor_mode! = |_startup, mode| Host.mouse_set_cursor_mode!(Mouse.cursor_mode_code(mode))

app_set_cursor! : App.Io, Mouse.Cursor => {}
app_set_cursor! = |_startup, cursor| Host.mouse_set_cursor!(Mouse.cursor_code(cursor))

app_default_font! : App.Io => Try(Font, [PermissionDenied, AssetPathInvalid, AssetNotFound, AssetReadFailed, FontLoadFailed, ResourceLimit])
app_default_font! = |App.Io.(authority)|
	# closed error union to open error union
	match Host.text_startup_default_font!(authority) {
		Ok(font) => Ok(font)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(AssetPathInvalid) => Err(AssetPathInvalid)
		Err(AssetNotFound) => Err(AssetNotFound)
		Err(AssetReadFailed) => Err(AssetReadFailed)
		Err(FontLoadFailed) => Err(FontLoadFailed)
		Err(ResourceLimit) => Err(ResourceLimit)
	}

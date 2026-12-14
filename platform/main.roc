## RocRay is a platform for games, visualizations, and other frame-oriented
## Roc applications.
##
## An app provides `init!`, `update!`, and `render!`. `init!` creates the first
## model with `App.Io` authority. Each host cycle, `update!` receives that same
## authority and folds one `App.Input` into the next model;
## `render!` may then draw that model through a `Draw.Frame`.
##
## Select services with methods such as `io.files()` and `io.http()`. Reach
## beyond the app's own resources -- network origins, directories, programs,
## environment variables, the clipboard -- is declared in the startup config
## with `Permission`, and the declaration is the grant. Phase rules and
## resource bounds still apply.
##
## Host-state effects are legal in `init!`, `update!`, and tasks. Drawing is
## legal only in `render!`. Waiting effects are legal in `init!`, where they
## block startup, and in tasks, where they park the task. Each effect documents
## its exact phases. A phase violation stops the app as a programmer error.
##
## Start with `App`, then use `Draw`, `Devices`, `Assets`, `Audio`, and `Task`
## as needed. Complete examples are available in the repository.
##
## This app opens a window and draws a circle. The default exit key ends it when
## Escape is pressed, so it needs no quit logic of its own:
##
## ```roc
## app [Model, program] { rr: platform "../../platform/main.roc" }
##
## import rr.App
## import rr.Color
## import rr.Draw
##
## Model : { cycles : U64 }
##
## Msg : []
##
## program = { init!, update!, render! }
##
## init! : App.Init(Model, [])
## init! = App.init({ title: "Hello" }, |_io| Ok({ cycles: 0 }))
##
## update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
## update! = |model, _input, _io| Ok({ cycles: model.cycles + 1 })
##
## render! : Model, Draw.Frame => Try({}, [Exit(I64)])
## render! = |_model, frame| {
##     frame.clear!(Color.black)
##     frame.circle!({ center: { x: 400, y: 300 }, radius: 40, style: Draw.filled(Color.red) })
##     Ok({})
## }
## ```
##
platform ""
	requires {
		[Model : model, Msg : msg] for program : {
			init! : {
				config : List(Str) -> App.Config,
				run! : App.Io => Try(model, [Exit(I64), ..]),
			},
			update! : model, App.Input(msg), App.Io => Try(model, [Exit(I64), ..]),
			render! : model, Draw.Frame => Try({}, [Exit(I64), ..]),
		}
	}
	exposes [App, Assets, Audio, Camera, Capture, Cmd, Color, Devices, Draw, Files, Font, Gamepad, Http, Keys, Math, Mouse, Permission, Physics, Random, Shader, Sprite, Sqlite, Stderr, Stdout, Task, Tcp, Text, Texture, Tilemap, Time, Trace, Udp, Url, Window]
	packages {
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
		rand: "https://github.com/kili-ilo/roc-random/releases/download/0.9.3/HoULZB8QzktiNPYSe9myzy9JQzm1nMbjDPVWoA63QpVf.tar.zst",
	}
	provides {
		"app_config_for_host": app_config_for_host!,
		"drop_model_for_host": drop_model_for_host!,
		"init_for_host": init_for_host!,
		"render_for_host": render_for_host!,
		"run_task_for_host": run_task_for_host!,
		"update_for_host": update_for_host!,
	}
	hosted {
		"roc_app_args": Host.app_args!,
		"roc_app_exit": Host.app_exit!,
		"roc_app_read_env": Host.app_read_env!,
		"roc_app_report_error": Host.app_report_error!,
		"roc_audio_gen_sound_raw": Host.audio_gen_sound!,
		"roc_audio_is_music_playing_raw": Host.audio_is_music_playing!,
		"roc_audio_is_playing_raw": Host.audio_is_sound_playing!,
		"roc_audio_load_music_raw": Host.audio_load_music!,
		"roc_audio_load_sound_raw": Host.audio_load_sound!,
		"roc_audio_music_length_raw": Host.audio_music_length!,
		"roc_audio_music_time_played_raw": Host.audio_music_time_played!,
		"roc_audio_open_pcm_stream_raw": Host.audio_open_pcm_stream!,
		"roc_audio_pause_music_raw": Host.audio_pause_music!,
		"roc_audio_pause_raw": Host.audio_pause_sound!,
		"roc_audio_play_music_raw": Host.audio_play_music!,
		"roc_audio_play_raw": Host.audio_play_sound!,
		"roc_audio_resume_music_raw": Host.audio_resume_music!,
		"roc_audio_resume_raw": Host.audio_resume_sound!,
		"roc_audio_seek_music_raw": Host.audio_seek_music!,
		"roc_audio_set_master_volume_raw": Host.audio_set_master_volume!,
		"roc_audio_set_music_pan_raw": Host.audio_set_music_pan!,
		"roc_audio_set_music_pitch_raw": Host.audio_set_music_pitch!,
		"roc_audio_set_music_repeat_raw": Host.audio_set_music_repeat!,
		"roc_audio_set_music_volume_raw": Host.audio_set_music_volume!,
		"roc_audio_set_pcm_sample_rate_raw": Host.audio_set_pcm_sample_rate!,
		"roc_audio_stop_music_raw": Host.audio_stop_music!,
		"roc_audio_stop_raw": Host.audio_stop_sound!,
		"roc_audio_submit_pcm_raw": Host.audio_submit_pcm!,
		"roc_capture_read_pixel": Host.capture_read_pixel!,
		"roc_capture_read_region": Host.capture_read_region!,
		"roc_capture_screenshot": Host.capture_screenshot!,
		"roc_capture_screenshot_texture": Host.capture_screenshot_texture!,
		"roc_capture_set_virtual_keys": Host.capture_set_virtual_keys!,
		"roc_capture_set_virtual_mouse": Host.capture_set_virtual_mouse!,
		"roc_capture_set_virtual_text": Host.capture_set_virtual_text!,
		"roc_capture_start_recording": Host.capture_start_recording!,
		"roc_capture_stop_recording": Host.capture_stop_recording!,
		"roc_cmd_run": Host.cmd_run!,
		"roc_draw_begin_blend_raw": Host.draw_begin_blend!,
		"roc_draw_begin_camera": Host.draw_begin_camera!,
		"roc_draw_begin_camera_3d": Host.draw_begin_camera_3d!,
		"roc_draw_begin_render_texture_raw": Host.draw_begin_render_texture!,
		"roc_draw_begin_scissor_raw": Host.draw_begin_scissor!,
		"roc_draw_begin_shader_raw": Host.draw_begin_shader!,
		"roc_draw_circle_gradient": Host.draw_circle_gradient!,
		"roc_draw_circle_lines_raw": Host.draw_circle_lines!,
		"roc_draw_circle_raw": Host.draw_circle!,
		"roc_draw_circle_sector_lines_raw": Host.draw_circle_sector_lines!,
		"roc_draw_circle_sector_raw": Host.draw_circle_sector!,
		"roc_draw_clear": Host.draw_clear!,
		"roc_draw_ellipse_lines_raw": Host.draw_ellipse_lines!,
		"roc_draw_ellipse_raw": Host.draw_ellipse!,
		"roc_draw_end_blend_raw": Host.draw_end_blend!,
		"roc_draw_end_camera": Host.draw_end_camera!,
		"roc_draw_end_camera_3d": Host.draw_end_camera_3d!,
		"roc_draw_end_render_texture_raw": Host.draw_end_render_texture!,
		"roc_draw_end_scissor_raw": Host.draw_end_scissor!,
		"roc_draw_end_shader_raw": Host.draw_end_shader!,
		"roc_draw_fps": Host.draw_fps!,
		"roc_draw_frame_size": Host.draw_frame_size!,
		"roc_draw_line_raw": Host.draw_line!,
		"roc_draw_line_strip_raw": Host.draw_line_strip!,
		"roc_draw_polygon_lines_raw": Host.draw_polygon_lines!,
		"roc_draw_polygon_raw": Host.draw_polygon!,
		"roc_draw_prepared_text_raw": Host.draw_prepared_text!,
		"roc_draw_rectangle_gradient_h": Host.draw_rectangle_gradient_h!,
		"roc_draw_rectangle_gradient_v": Host.draw_rectangle_gradient_v!,
		"roc_draw_rectangle_lines_raw": Host.draw_rectangle_lines!,
		"roc_draw_rectangle_raw": Host.draw_rectangle!,
		"roc_draw_ring_lines_raw": Host.draw_ring_lines!,
		"roc_draw_ring_raw": Host.draw_ring!,
		"roc_draw_rounded_rectangle_lines_raw": Host.draw_rounded_rectangle_lines!,
		"roc_draw_rounded_rectangle_raw": Host.draw_rounded_rectangle!,
		"roc_draw_text_raw": Host.draw_text!,
		"roc_draw_texture_instances_raw": Host.draw_texture_instances!,
		"roc_draw_texture_quad_raw": Host.draw_texture_quad!,
		"roc_draw_texture_raw": Host.draw_texture!,
		"roc_draw_textured_triangles_3d_raw": Host.draw_textured_triangles_3d!,
		"roc_draw_triangle_fan_raw": Host.draw_triangle_fan!,
		"roc_draw_triangle_lines_raw": Host.draw_triangle_lines!,
		"roc_draw_triangle_raw": Host.draw_triangle!,
		"roc_draw_triangle_strip_raw": Host.draw_triangle_strip!,
		"roc_draw_triangles_raw": Host.draw_triangles!,
		"roc_files_cursor_next": Host.files_cursor_next!,
		"roc_files_designate": Host.files_designate!,
		"roc_files_list": Host.files_list!,
		"roc_files_open_cursor": Host.files_open_cursor!,
		"roc_files_open_root": Host.files_open_root!,
		"roc_files_read_bytes": Host.files_read_bytes!,
		"roc_files_read_text": Host.files_read_text!,
		"roc_files_stat": Host.files_stat!,
		"roc_files_write_bytes": Host.files_write_bytes!,
		"roc_files_write_text": Host.files_write_text!,
		"roc_http_send": Host.http_send!,
		"roc_keys_set_exit_key": Host.keys_set_exit_key!,
		"roc_mouse_set_cursor_mode_raw": Host.mouse_set_cursor_mode!,
		"roc_mouse_set_cursor_raw": Host.mouse_set_cursor!,
		"roc_random_entropy": Host.random_entropy!,
		"roc_random_i32": Host.random_i32!,
		"roc_shader_bind_uniforms_raw": Host.shader_bind_uniforms!,
		"roc_shader_load_source_raw": Host.shader_load_source!,
		"roc_shader_load_store_raw": Host.shader_load_store!,
		"roc_sqlite_close": Host.sqlite_close!,
		"roc_sqlite_exec_script": Host.sqlite_exec_script!,
		"roc_sqlite_open": Host.sqlite_open!,
		"roc_sqlite_prepare": Host.sqlite_prepare!,
		"roc_sqlite_run_once": Host.sqlite_run_once!,
		"roc_sqlite_run_stmt": Host.sqlite_run_stmt!,
		"roc_stdio_write_bytes": Host.stdio_write_bytes!,
		"roc_stdio_write_line": Host.stdio_write_line!,
		"roc_stdio_write_text": Host.stdio_write_text!,
		"roc_store_open_raw": Host.store_open!,
		"roc_task_sleep": Host.task_sleep!,
		"roc_task_spawn": Host.task_spawn!,
		"roc_tcp_close": Host.tcp_close!,
		"roc_tcp_connect": Host.tcp_connect!,
		"roc_tcp_listen": Host.tcp_listen!,
		"roc_tcp_listener_accept": Host.tcp_listener_accept!,
		"roc_tcp_listener_close": Host.tcp_listener_close!,
		"roc_tcp_read": Host.tcp_read!,
		"roc_tcp_shutdown_write": Host.tcp_shutdown_write!,
		"roc_tcp_write": Host.tcp_write!,
		"roc_text_default_font_raw": Host.text_default_font!,
		"roc_text_load_font_raw": Host.text_load_font!,
		"roc_text_load_store_font_raw": Host.text_load_store_font!,
		"roc_text_prepare_raw": Host.text_prepare!,
		"roc_text_startup_default_font_raw": Host.text_startup_default_font!,
		"roc_texture_generate_checked_raw": Host.texture_generate_checked!,
		"roc_texture_generate_color_raw": Host.texture_generate_color!,
		"roc_texture_load_bytes_raw": Host.texture_load_bytes!,
		"roc_texture_load_render_target_raw": Host.texture_load_render_target!,
		"roc_texture_load_store_raw": Host.texture_load_store!,
		"roc_texture_set_filter_raw": Host.texture_set_filter!,
		"roc_texture_set_wrap_raw": Host.texture_set_wrap!,
		"roc_texture_update_raw": Host.texture_update!,
		"roc_texture_update_region_raw": Host.texture_update_region!,
		"roc_tilemap_draw_raw": Host.tilemap_draw!,
		"roc_tilemap_load_tmx_raw": Host.tilemap_load_tmx!,
		"roc_time_now": Host.time_now!,
		"roc_trace_begin": Host.trace_begin!,
		"roc_trace_end": Host.trace_end!,
		"roc_trace_event": Host.trace_event!,
		"roc_trace_mark": Host.trace_mark!,
		"roc_trace_sample_f64": Host.trace_sample_f64!,
		"roc_trace_sample_i64": Host.trace_sample_i64!,
		"roc_udp_bind": Host.udp_bind!,
		"roc_udp_receive": Host.udp_receive!,
		"roc_udp_send": Host.udp_send!,
		"roc_window_monitors": Host.window_monitors!,
		"roc_window_read_clipboard": Host.window_read_clipboard!,
		"roc_window_scale_dpi": Host.window_scale_dpi!,
		"roc_window_set_clipboard_text": Host.window_set_clipboard_text!,
		"roc_window_set_target_fps": Host.window_set_target_fps!,
		"roc_window_suggest_min_size": Host.window_suggest_min_size!,
		"roc_window_suggest_monitor": Host.window_suggest_monitor!,
		"roc_window_suggest_position": Host.window_suggest_position!,
		"roc_window_suggest_size": Host.window_suggest_size!,
	}
	targets: {
		inputs_dir: "targets/",
		x64mac: { inputs: ["libhost.a", "libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a", app] },
		arm64mac: { inputs: ["libhost.a", "libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a", app] },
		x64v1glibc: { inputs: ["Scrt1.o", "crti.o", "libhost.a", "libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a", "libm.so", "libX11.so", app, "libc.so", "crtn.o"] },
		x64win: { inputs: ["host.lib", "raylib.lib", "msf_gif.lib", "vpx.lib", "sqlite3.lib", "gdi32.lib", "user32.lib", "winmm.lib", "opengl32.lib", "shell32.lib", "ws2_32.lib", "crypt32.lib", "shlwapi.lib", "bcryptprimitives.lib", app, "ucrtbase.lib", "kernel32.lib", "ntdll.lib"] },
	}

import Draw
import Font
import Texture
import Shader
import Host
import Text
import Color
import Devices
import Files
import Window
import Keys
import Mouse
import Gamepad
import Time
import Audio
import App
import AppConfig
import Capture
import Assets
import Math
import Camera
import Sprite
import Tilemap
import Physics
import AppTransport
import Random
import Task
import Trace
import Http
import Tcp
import Udp
import Url
import Stdout
import Stderr
import Sqlite
import Cmd
import Permission

## Private device transport for one cycle.
InputFromHost : {
	keys : List(U8), ## 349 packed state bytes, one per raylib key code 0-348
	text_input : Str, ## UTF-8 typed this interval, at most 32 Unicode scalars
	text_input_status : Devices.Status, ## whether more than 32 were typed and the rest discarded
	events : List(AppTransport.InputEvent), ## every event this interval in delivery order, at most 256
	events_status : Devices.Status, ## whether more than 256 arrived and the rest were discarded
	gamepads : {
		available : List(U8), ## 4 availability bytes
		buttons : List(U8), ## 4 * 18 packed button-state bytes
		axes : List(F32), ## 4 * 6 sampled axis values
	},
	mouse : {
		buttons : List(U8), ## 7 packed state bytes, one per raylib mouse button code 0-6
		wheel_x : F32,
		wheel_y : F32,
		delta_x : F32,
		delta_y : F32,
		x : F32,
		y : F32,
	},
}

## Internal type for the host boundary, carrying one cycle of observations.
##
## `window` and `time` travel in their public record types. The adapter
## reshapes the device sample. Recording status crosses as `Capture.Status`. Each
## finished task arrives as an erased thunk that Roc calls to recover its
## message before assembling `App.Input`.
##
## `dropped` is the cycle's file drops, already in the public `App.Dropped`
## shape, and `dropped_status` says whether the host discarded paths past its
## per-cycle cap.
InputFromHostCycle(msg) : {
	devices : InputFromHost,
	window : Window.Snapshot,
	time : Time.Cycle,
	task_results : List(Host.TaskFinishedTask(msg)),
	capture : Capture.Status,
	dropped : List(App.Dropped),
	dropped_status : Devices.Status,
}

app_config_for_host! : () => Try(AppConfig.HostConfig, I64)
app_config_for_host! = ||
	match AppConfig.to_host((program.init!.config)(Host.app_args!())) {
		Ok(config) => Ok(config)
		Err(error) => report_callback_error!("startup configuration", Str.inspect(error))
	}

## Reshape sampled input into the public `Devices.Snapshot` record.
##
## The adapter takes gamepad connectivity from `gamepads.available`, resolves
## event key names, and constructs the mouse snapshot.
input_from_raw : InputFromHost -> Devices.Snapshot
input_from_raw = |raw| {
	keys: raw.keys,
	text_input: raw.text_input,
	text_input_status: raw.text_input_status,
	events: List.map(raw.events, AppTransport.input_event),
	events_status: raw.events_status,
	gamepads: {
		connected: raw.gamepads.available,
		buttons: raw.gamepads.buttons,
		axes: raw.gamepads.axes,
	},
	mouse: Mouse.Snapshot.{ buttons: raw.mouse.buttons, wheel_x: raw.mouse.wheel_x, wheel_y: raw.mouse.wheel_y, delta_x: raw.mouse.delta_x, delta_y: raw.mouse.delta_y, x: raw.mouse.x, y: raw.mouse.y },
}

## Rebuild a public `App.Input` after unwrapping this cycle's task messages.
app_input_from_raw : InputFromHost, Window.Snapshot, Time.Cycle, Capture.Status, List(msg), List(App.Dropped), Devices.Status -> App.Input(msg)
app_input_from_raw = |devices, window, time, capture, messages, dropped, dropped_status| {
	devices: input_from_raw(devices),
	window,
	time,
	messages,
	capture,
	dropped,
	dropped_status,
}

## Run the app's startup callback with the platform's startup authority.
##
## No input, window, or timing observations have been sampled at this point.
init_for_host! : Host.AppIo => Try(Box(Model), I64)
init_for_host! = |authority|
	match (program.init!.run!)(App.Io.for_host(authority)) {
		Ok(model) => Ok(Box.box(model))
		Err(Exit(code)) => validated_exit!("init!", code)
		Err(other) => report_callback_error!("init!", Str.inspect(other))
	}

## Advance the model by one cycle.
##
## Called once per fresh host-cycle input, whether or not that cycle presents.
## `update!` is effectful: synchronous host effects run inline, in program
## order, and tasks reach the host through the `Task.spawn!` effect while this
## call is in progress. The separate `render_for_host!` callback is optional
## for the cycle and, when invoked, receives the model this one returns.
##
## Writing to a collection held in the model is an in-place write. The box
## arrives holding the model's only reference -- refcount 1 on entry -- and
## unboxing here consumes it, so `update!` runs with the model's lists uniquely
## referenced and mutates them rather than copying. `tests/model_inplace` holds
## that to under a hundred bytes per frame for a million-element `List(F32)`,
## under `scripts/test_model_allocation.py`.
update_for_host! : Box(Model), InputFromHostCycle(Msg), Host.AppIo => Try(Box(Model), I64)
update_for_host! = |boxed_model, { devices, window, time, task_results, capture, dropped, dropped_status }, authority| {
	messages = receive_task_results(task_results)
	input = app_input_from_raw(devices, window, time, capture, messages, dropped, dropped_status)
	model = Box.unbox(boxed_model)
	match (program.update!)(model, input, App.Io.for_host(authority)) {
		Ok(next) => Ok(Box.box(next))
		Err(Exit(code)) => validated_exit!("update!", code)
		Err(other) => report_callback_error!("update!", Str.inspect(other))
	}
}

## Run one task to completion on the host's coroutine and hand back its message.
##
## The host calls this from the task's own stack; a waiting effect inside the
## closure parks that stack and this call returns later, after the frame loop
## has gone around as many times as it needed to. This is the only place
## outside `main.roc`'s `requires` block where a task's message type is named,
## which is why every public spawn takes an `App.Input(msg)` witness.
##
## The message comes back wrapped in an erased thunk rather than as a
## `Box(Msg)`, to work around a `roc glue` defect that renders a
## `List(Box(msg))` with a one-word list header while every backend allocates
## and frees it with the two-word refcounted one. `Host.TaskFinishedTask` has
## the account.
run_task_for_host! : Box(() => Msg) => Box({} -> Box(Msg))
run_task_for_host! = |boxed| {
	run! = Box.unbox(boxed)
	message = Box.box(run!())
	Box.box(|{}| message)
}

## Unwrap every finished task's message, in the order the tasks completed.
##
## That order becomes `Input.messages`, so it is the order `update!` sees. The
## list is pre-sized and preserves it without intermediate result lists.
receive_task_results : List(Host.TaskFinishedTask(msg)) -> List(msg)
receive_task_results = |results| {
	var $messages = List.with_capacity(List.len(results))
	for result in results {
		deliver = Box.unbox(result.deliver)
		$messages = List.append($messages, Box.unbox(deliver({})))
	}
	$messages
}

## Optionally present the current model, then hand the same box back.
##
## Unboxing borrows rather than consumes, so the host's model reference is
## returned unchanged.
render_for_host! : Box(Model) => Try(Box(Model), I64)
render_for_host! = |boxed_model| {
	frame = Draw.Frame.from_host({})
	model = Box.unbox(boxed_model)
	match (program.render!)(model, frame) {
		Ok({}) => Ok(boxed_model)
		Err(Exit(code)) => validated_exit!("render!", code)
		Err(other) => report_callback_error!("render!", Str.inspect(other))
	}
}

## Stop the app over an error a callback returned, other than `Exit`, saying
## which callback and what the error was. Without this an app whose `init!`
## fails -- a store that would not open, a missing file -- closed with no word
## about why.
callback_error_exit_code : I64
callback_error_exit_code = -1

validated_exit! : Str, I64 => Try(a, I64)
validated_exit! = |callback, code|
	match I64.to_i32_try(code) {
		Ok(_) => Err(code)
		Err(_) => report_callback_error!(callback, Str.inspect(InvalidExitCode(code)))
	}

report_callback_error! : Str, Str => Try(a, I64)
report_callback_error! = |callback, error| {
	Host.app_report_error!("roc-ray: ${callback} returned an error: ${error}\n")
	Err(callback_error_exit_code)
}

## Drop the final boxed model at host shutdown.
##
## The host owns the model box returned by init!/render! and must release it.
## Box refcounting depends on the Model layout, which only the compiler knows.
## Roc therefore owns the unused argument and decrefs it at scope end.
## TODO: remove once roc glue emits box refcount helpers (roc#9536).
drop_model_for_host! : Box(Model) => {}
drop_model_for_host! = |_boxed_model| {}

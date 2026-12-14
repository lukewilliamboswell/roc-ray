//! Phase legality for native hosted operations.
const std = @import("std");

/// Which of the app's callbacks the host is currently inside.
///
/// Capabilities can be retained beyond the callback that produced them, so the
/// host validates each operation against the active callback phase.
pub const Phase = enum {
    /// Between callbacks: config, host bookkeeping, capture, shutdown.
    idle,
    /// Inside `init_for_host`, and inside the startup config callback.
    startup,
    /// Inside `update_for_host`, while the app's `update!` runs.
    update,
    /// Inside `render_for_host`.
    render,
    /// On a task coroutine, inside `run_task_for_host`.
    task,

    /// How the phase is named in a rejection, in the app's own vocabulary.
    pub fn label(self: Phase) []const u8 {
        return switch (self) {
            .idle => "outside any app callback",
            .startup => "init!",
            .update => "update!",
            .render => "render!",
            .task => "a task",
        };
    }
};

/// Callback phases in which an operation is valid.
pub const PhaseSet = std.EnumSet(Phase);

/// Policies distinguish why an effect is legal even when they share a phase set.
pub const Policy = enum {
    /// Startup facts and resources that open only during initialization.
    startup,
    /// Drawing, frame queries, and render-scope changes.
    render,
    /// State changes and bounded queues that return without waiting.
    update,
    /// Allocation or decoding from bytes the application already owns.
    /// A loader that opens a directory or reads a file uses `wait`.
    load,
    /// Work whose result is delivered on a later input.
    spawn,
    /// Queries that neither allocate nor perform I/O.
    constant_time,
    /// One-way annotations that may copy a bounded diagnostic payload.
    diagnostic,
    /// A waiting effect that parks a task or blocks startup.
    wait,
    /// Capture that first needs a presentation frame to finish.
    frame_wait,

    pub fn phases(self: Policy) PhaseSet {
        return switch (self) {
            .startup => PhaseSet.initOne(.startup),
            .render => PhaseSet.initOne(.render),
            .update, .load => PhaseSet.initMany(&.{ .startup, .update, .task }),
            .spawn => PhaseSet.initMany(&.{ .update, .task }),
            .constant_time, .diagnostic => PhaseSet.initMany(&.{ .startup, .update, .render, .task }),
            .wait => PhaseSet.initMany(&.{ .startup, .task }),
            // The frame cannot arrive while startup holds the frame thread.
            .frame_wait => PhaseSet.initOne(.task),
        };
    }

    pub fn suggestion(self: Policy) []const u8 {
        return switch (self) {
            .startup => " Call it in init! and keep what it returns in your model.",
            .update, .load => " It changes host state rather than drawing: call it from init!, update!, or a task, not from render!.",
            .render => " Drawing is only defined inside the frame scope the host opens around render!.",
            .spawn => " Deferred work answers on a later input: start it from update! or from another task.",
            .wait => " It waits: call it inside Task.spawn!, where it parks the task, or in init!, where it blocks.",
            .frame_wait => " It waits for the end of a frame, so it only works inside Task.spawn!: init! runs before the first frame is drawn.",
            .constant_time, .diagnostic => "",
        };
    }
};

/// The public diagnostic name and policy of one operation.
pub const Rule = struct {
    name: []const u8,
    policy: Policy,
};

fn rule(name: []const u8, policy: Policy) Rule {
    return .{ .name = name, .policy = policy };
}

/// Guard keys come from these fields. A new guard cannot refer to an unclassified operation.
const rules = .{
    .app_environment_read = rule("App.Environment.read!", .startup),
    .app_io_draw_random_i32 = rule("App.Io.draw_random_i32!", .startup),
    .app_io_exit = rule("App.Io.exit!", .update),
    .app_io_load_default_font = rule("App.Io.load_default_font!", .startup),
    .app_io_read_args = rule("App.Io.read_args!", .startup),
    .app_io_read_entropy = rule("App.Io.read_entropy!", .startup),
    .assets_decode_texture = rule("Assets.decode_texture!", .load),
    .assets_generate_checked_texture = rule("Assets.generate_checked_texture!", .load),
    .assets_generate_color_texture = rule("Assets.generate_color_texture!", .load),
    .assets_load_texture = rule("Assets.load_texture!", .wait),
    .assets_open = rule("Assets.open!", .wait),
    .assets_set_texture_filter = rule("Assets.set_texture_filter!", .update),
    .assets_set_texture_wrap = rule("Assets.set_texture_wrap!", .update),
    .assets_update_texture = rule("Assets.update_texture!", .update),
    .assets_update_texture_region = rule("Assets.update_texture_region!", .update),
    .audio_generate_sound = rule("Audio.generate_sound!", .load),
    .audio_open_pcm_stream = rule("Audio.open_pcm_stream!", .startup),
    .audio_set_pcm_sample_rate = rule("Audio.PcmStream.set_sample_rate!", .update),
    .audio_submit_pcm = rule("Audio.PcmStream.submit!", .update),
    .audio_load_music = rule("Audio.load_music!", .wait),
    .audio_load_sound = rule("Audio.load_sound!", .wait),
    .audio_music_pause = rule("Audio.Music.pause!", .update),
    .audio_music_play = rule("Audio.Music.play!", .update),
    .audio_music_read_length = rule("Audio.Music.read_length!", .constant_time),
    .audio_music_read_playback_state = rule("Audio.Music.read_playback_state!", .constant_time),
    .audio_music_read_position = rule("Audio.Music.read_position!", .constant_time),
    .audio_music_resume = rule("Audio.Music.resume!", .update),
    .audio_music_seek = rule("Audio.Music.seek!", .update),
    .audio_music_set_pan = rule("Audio.Music.set_pan!", .update),
    .audio_music_set_pitch = rule("Audio.Music.set_pitch!", .update),
    .audio_music_set_repeat = rule("Audio.Music.set_repeat!", .update),
    .audio_music_set_volume = rule("Audio.Music.set_volume!", .update),
    .audio_music_stop = rule("Audio.Music.stop!", .update),
    .audio_set_master_volume = rule("Audio.set_master_volume!", .update),
    .audio_sound_pause = rule("Audio.Sound.pause!", .update),
    .audio_sound_play = rule("Audio.Sound.play! or Audio.Sound.play_with!", .update),
    .audio_sound_read_playback_state = rule("Audio.Sound.read_playback_state!", .constant_time),
    .audio_sound_resume = rule("Audio.Sound.resume!", .update),
    .audio_sound_stop = rule("Audio.Sound.stop!", .update),
    .capture_read_pixel = rule("Capture.read_pixel!", .update),
    .capture_read_region = rule("Capture.read_region!", .update),
    .capture_writer_screenshot = rule("Capture.Writer.screenshot!", .frame_wait),
    .capture_writer_screenshot_texture = rule("Capture.Writer.screenshot_texture!", .wait),
    .capture_writer_start = rule("Capture.Writer.start!", .update),
    .capture_writer_stop = rule("Capture.Writer.stop!", .update),
    .cmd_runner_run = rule("Cmd.Runner.run!", .wait),
    .draw_circle = rule("Draw.circle!", .render),
    .draw_circle_gradient = rule("Draw.circle_gradient!", .render),
    .draw_circle_lines = rule("Draw.circle_lines!", .render),
    .draw_circle_sector = rule("Draw.circle_sector!", .render),
    .draw_clear = rule("Draw.clear!", .render),
    .draw_decode_font = rule("Draw.decode_font!", .load),
    .draw_ellipse = rule("Draw.ellipse!", .render),
    .draw_fps = rule("Draw.fps!", .render),
    .draw_frame_read_size = rule("Draw.Frame.read_size!", .render),
    .draw_line = rule("Draw.line!", .render),
    .draw_line_strip = rule("Draw.line_strip!", .render),
    .draw_load_store_font = rule("Draw.load_store_font!", .wait),
    .draw_polygon = rule("Draw.polygon!", .render),
    .draw_polygon_lines = rule("Draw.polygon_lines!", .render),
    .draw_projective_texture = rule("Draw.projective_texture!", .render),
    .draw_read_builtin_font = rule("Draw.read_builtin_font!", .load),
    .draw_rectangle = rule("Draw.rectangle!", .render),
    .draw_rectangle_gradient_h = rule("Draw.rectangle_gradient_h!", .render),
    .draw_rectangle_gradient_v = rule("Draw.rectangle_gradient_v!", .render),
    .draw_rectangle_lines = rule("Draw.rectangle_lines!", .render),
    .draw_render_texture_load = rule("Draw.RenderTexture.load!", .load),
    .draw_ring = rule("Draw.ring!", .render),
    .draw_rounded_rectangle = rule("Draw.rounded_rectangle!", .render),
    .draw_rounded_rectangle_lines = rule("Draw.rounded_rectangle_lines!", .render),
    .draw_text = rule("Draw.text!", .render),
    .draw_texture = rule("Draw.texture!", .render),
    .draw_texture_instances = rule("Draw.texture_instances!", .render),
    .draw_textured_triangles_3d = rule("Draw.textured_triangles_3d!", .render),
    .draw_triangle = rule("Draw.triangle!", .render),
    .draw_triangle_fan = rule("Draw.triangle_fan!", .render),
    .draw_triangle_lines = rule("Draw.triangle_lines!", .render),
    .draw_triangle_strip = rule("Draw.triangle_strip!", .render),
    .draw_triangles = rule("Draw.triangles!", .render),
    .draw_with_blend_mode = rule("Draw.with_blend_mode!", .render),
    .draw_with_camera = rule("Draw.with_camera!", .render),
    .draw_with_camera_3d = rule("Draw.with_camera_3d!", .render),
    .draw_with_render_texture = rule("Draw.with_render_texture!", .render),
    .draw_with_scissor = rule("Draw.with_scissor!", .render),
    .draw_with_shader = rule("Draw.with_shader!", .render),
    .files_access_accept_arg = rule("Files.Access.accept_arg!", .update),
    .files_access_accept_drop = rule("Files.Access.accept_drop!", .update),
    .files_access_open_app_cache = rule("Files.Access.open_app_cache!", .wait),
    .files_access_open_app_config = rule("Files.Access.open_app_config!", .wait),
    .files_access_open_app_data = rule("Files.Access.open_app_data!", .wait),
    .files_access_open_beside_executable = rule("Files.Access.open_beside_executable!", .wait),
    .files_access_open_dir = rule("Files.Access.open_dir!", .wait),
    .files_access_open_dir_read = rule("Files.Access.open_dir_read!", .wait),
    .files_access_open_working_directory = rule("Files.Access.open_working_directory!", .wait),
    .files_access_open_working_directory_read = rule("Files.Access.open_working_directory_read!", .wait),
    .files_dir_write_bytes = rule("Files.Dir.write_bytes!", .wait),
    .files_dir_write_text = rule("Files.Dir.write_text!", .wait),
    .files_directory_cursor_next = rule("Files.DirectoryCursor.next!", .wait),
    .files_read_bytes = rule("Files.ReadDir.read_bytes! / Files.ReadDir.read_bytes_with!", .wait),
    .files_read_dir_list = rule("Files.ReadDir.list!", .wait),
    .files_read_dir_open_cursor = rule("Files.ReadDir.open_cursor!", .wait),
    .files_read_dir_read_text = rule("Files.ReadDir.read_text!", .wait),
    .files_read_dir_stat = rule("Files.ReadDir.stat!", .wait),
    .http_client_send = rule("Http.Client.send!", .wait),
    .keys_set_exit_key = rule("Keys.set_exit_key!", .update),
    .keys_set_source = rule("Keys.set_source!", .update),
    .keys_set_text = rule("Keys.set_text!", .update),
    .mouse_set_cursor = rule("Mouse.set_cursor!", .update),
    .mouse_set_cursor_mode = rule("Mouse.set_cursor_mode!", .update),
    .mouse_set_source = rule("Mouse.set_source!", .update),
    .shader_bind_uniforms = rule("Shader.bind_uniforms!", .load),
    .shader_compile = rule("Shader.compile!", .load),
    .shader_load = rule("Shader.load!", .wait),
    .sqlite_database_close = rule("Sqlite.Database.close!", .wait),
    .sqlite_database_execute_script = rule("Sqlite.Database.execute_script!", .wait),
    .sqlite_database_prepare = rule("Sqlite.Database.prepare!", .wait),
    .sqlite_database_query = rule("Sqlite.Database.query!", .wait),
    .sqlite_open = rule("Sqlite.Service.open!, open_read!, or open_memory!", .wait),
    .sqlite_statement_query = rule("Sqlite.Statement.query!", .wait),
    .stderr_writer_line = rule("Stderr.Writer.line!", .update),
    .stderr_writer_write = rule("Stderr.Writer.write!", .update),
    .stderr_writer_write_bytes = rule("Stderr.Writer.write_bytes!", .update),
    .stdout_writer_line = rule("Stdout.Writer.line!", .update),
    .stdout_writer_write = rule("Stdout.Writer.write!", .update),
    .stdout_writer_write_bytes = rule("Stdout.Writer.write_bytes!", .update),
    .task_sleep = rule("Task.sleep!", .wait),
    .task_spawn = rule("Task.spawn!", .spawn),
    .tcp_connection_close = rule("Tcp.Connection.close!", .update),
    .tcp_connection_read = rule("Tcp.Connection.read! or Tcp.Connection.read_exact!", .wait),
    .tcp_connection_shutdown_write = rule("Tcp.Connection.shutdown_write!", .update),
    .tcp_connection_write = rule("Tcp.Connection.write! or Tcp.Connection.write_with!", .wait),
    .tcp_listener_accept = rule("Tcp.Listener.accept!", .wait),
    .tcp_listener_close = rule("Tcp.Listener.close!", .update),
    .tcp_network_connect = rule("Tcp.Network.connect!", .wait),
    .tcp_network_listen = rule("Tcp.Network.listen!", .update),
    .text_prepared_draw = rule("Text.Prepared.draw!", .render),
    .text_run_prepare = rule("Text.Run.prepare!", .load),
    .tilemap_draw = rule("Tilemap.draw!", .render),
    .tilemap_load_tmx = rule("Tilemap.load_tmx!", .wait),
    .time_now = rule("Time.now!", .update),
    .trace_begin = rule("Trace.begin!", .diagnostic),
    .trace_end = rule("Trace.end!", .diagnostic),
    .trace_event = rule("Trace.event!", .diagnostic),
    .trace_mark = rule("Trace.mark!", .diagnostic),
    .trace_sample_f64 = rule("Trace.sample_f64!", .diagnostic),
    .trace_sample_i64 = rule("Trace.sample_i64!", .diagnostic),
    .udp_bind = rule("Udp.bind!", .load),
    .udp_network_bind = rule("Udp.Network.bind!", .update),
    .udp_receive = rule("Udp.receive!", .wait),
    .udp_send = rule("Udp.send!", .update),
    .window_clipboard_read_text = rule("Window.Clipboard.read_text!", .update),
    .window_clipboard_set_text = rule("Window.Clipboard.set_text!", .update),
    .window_list_monitors = rule("Window.list_monitors!", .update),
    .window_read_scale = rule("Window.read_scale!", .constant_time),
    .window_set_target_fps = rule("Window.set_target_fps!", .update),
    .window_suggest_min_size = rule("Window.suggest_min_size!", .update),
    .window_suggest_monitor = rule("Window.suggest_monitor!", .update),
    .window_suggest_position = rule("Window.suggest_position!", .update),
    .window_suggest_size = rule("Window.suggest_size!", .update),
};

/// Typed guard key. Several hosted symbols may share one public effect.
pub const Operation = std.meta.FieldEnum(@TypeOf(rules));
const by_operation = build: {
    var index = std.EnumArray(Operation, Rule).initUndefined();
    for (std.enums.values(Operation)) |operation| {
        index.set(operation, @field(rules, @tagName(operation)));
    }
    break :build index;
};

/// Look up the rule selected by a hosted effect.
pub fn ruleFor(operation: Operation) Rule {
    return by_operation.get(operation);
}

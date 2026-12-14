///! Platform host for roc-ray using the raylib graphics library.
const std = @import("std");
const builtin = @import("builtin");

// Import generated platform ABI (use for hosted function arg/ret types)
const abi = @import("roc_platform_abi.zig");

// Import FFI conversion utilities
const ffi = @import("roc_ffi.zig");
const capture = @import("capture.zig");
const capture_vp8 = @import("capture_vp8.zig");
const gif_encoder = @import("gif_encoder.zig");
const zio = @import("zio");
const tasks_mod = @import("tasks.zig");
const host_resource = @import("host_resource.zig");
const png = @import("png.zig");
const tilemap_batch = @import("tilemap_batch.zig");
const tmx_loader = @import("tmx_loader.zig");
const http_effect = @import("http_effect.zig");
const tcp_effect = @import("tcp_effect.zig");
const udp_effect = @import("udp_effect.zig");
const sqlite_effect = @import("sqlite_effect.zig");
const stdio_effect = @import("stdio_effect.zig");
const cmd_effect = @import("cmd_effect.zig");
const confined_path = @import("confined_path.zig");
const directory_cursor = @import("directory_cursor.zig");
const permissions = @import("permissions.zig");
const effect_phase = @import("effect_phase.zig");
const observatory = @import("observatory.zig");
const build_metadata = @import("build_metadata");

// There is not yet an authoritative RocRay release version embedded by the
// build. Report that absence instead of borrowing unrelated package metadata.
const rocray_build_version = "unavailable";
// The platform names no compiler; a build records the nightly it was made for
// with `-Droc-compiler=<tag>`, and is otherwise `unavailable`.
const roc_compiler_built_with = build_metadata.roc_compiler_built_with;

// `hostedHttpSend` is the only thing that names `http_effect`, and the hosted
// exports are compiled out under `zig test` (see the `!builtin.is_test` gate
// below), so nothing would reference the module and its own tests would never
// be collected. Reference it here instead.
test {
    _ = http_effect;
    _ = tcp_effect;
    _ = sqlite_effect;
    _ = cmd_effect;
    _ = permissions;
    _ = confined_path;
    _ = directory_cursor;
    _ = @import("tcp_trace_conformance.zig");
    _ = @import("mbt_itf.zig");
}

// Import backend
const raylib = @import("backend_raylib.zig");

/// Keep zio's own debug chatter -- blocking-pool thread spawns, loop internals
/// -- out of an app's output. The host's own `ROC_RAY_TRACE_TASKS` lines are
/// unscoped `info` and are unaffected.
pub const std_options: std.Options = .{
    .log_scope_levels = &.{.{ .scope = .zio, .level = .warn }},
};

/// One executor, on the frame thread, and no task migration: work stealing
/// would be a way for Roc code to run on another thread, and nothing in the
/// host is safe for that. build.zig sets the same default for test roots.
pub const zio_options: zio.Options = .{ .scheduling = .single_executor };

// Type aliases
const RocBox = ffi.RocBox;
const RocResult = ffi.Try(ffi.RocBox, i64);
const InputSnapshot = ffi.InputSnapshot;
const WindowSnapshot = ffi.WindowSnapshot;
const RocHost = ffi.RocHost;
const Font = abi.Font;
const FontMetrics = abi.FontMetrics;
// read_env! returns Try(Str, [NotFound, ..]); the generated `abi.Try` (payload
// union of RocStr/err-ptr) is the correct 32-byte layout for it.
const Color = abi.ColorRgba;
const AppReadEnvResult = abi.HostApp_read_envResult;
const TilemapLoadTmxResult = abi.HostTilemap_load_tmxResult;
const AppConfig = abi.App_config_for_hostOk;

// One cycle of observations handed to update. Unions do not cross this
// boundary, so the recording state arrives as a flat record that Roc decodes.
const InputFromHost = abi.Update_for_hostArg1;
const UpdateResult = abi.Update_for_hostResult;
/// One finished task's message, wrapped in the erased thunk Roc calls to
/// unwrap it. The host only moves it; it never calls it.
const TaskResultEnvelope = abi.Update_for_hostArg1TaskResults;
const CaptureFromHost = @FieldType(abi.Update_for_hostArg1, "capture");
/// One file dropped onto the window, crossing as the public `App.Dropped`.
const DroppedFile = abi.Update_for_hostArg1Dropped;
const DroppedPosition = abi.Update_for_hostArg1DroppedPosition;
/// One event in the closed input transport union.
const InputEventRecord = abi.Update_for_hostArg1DevicesEvents;
const TilemapRawMap = abi.HostTilemap_load_tmxOk;
const TilemapRawLayer = abi.HostTilemap_load_tmxOkLayers;
const TilemapRawObject = abi.HostTilemap_load_tmxOkObjects;
const TilemapRawPoint = abi.HostTilemap_load_tmxOkPoints;
const TilemapRawProperty = abi.HostTilemap_load_tmxOkProperties;
const TilemapRawTileProperties = abi.HostTilemap_load_tmxOkTileProperties;
const TilemapRawTileset = abi.HostTilemap_load_tmxOkTilesets;
/// Store-loader results.  These remain separate from store-open errors so an
/// application can say whether its installation or one optional asset failed.
const MAX_ASSET_FILE_BYTES: usize = 128 * 1024 * 1024;
const MAX_ASSET_MANIFEST_BYTES: usize = 1024 * 1024;
/// The largest file `Audio.load_sound!` and `Audio.load_music!` will read. It
/// bounds host memory per resource, not per frame: a sound is decoded whole
/// onto the device, and a music stream holds its encoded bytes for as long as
/// it exists. A larger file fails to load rather than being read.
const MAX_AUDIO_FILE_BYTES: usize = 64 * 1024 * 1024;
/// raylib 6's initial textLineSpacing. roc-ray exposes no setter, so a metric
/// snapshot can retain this scalar instead of a host/global dependency.
const RAYLIB_DEFAULT_TEXT_LINE_SPACING: f32 = 2;
const SCOPE_OK: u8 = 0;
const SCOPE_UNAVAILABLE: u8 = 1;
const SCOPE_LIMIT: u8 = 2;
const TEXTURE_UPDATE_OK: u8 = 0;
const TEXTURE_UPDATE_PIXEL_COUNT: u8 = 1;
const TEXTURE_UPDATE_NOT_MUTABLE: u8 = 2;
const TEXTURE_UPDATE_OUT_OF_BOUNDS: u8 = 3;
// Value 4 was the obsolete upload-capacity refusal. A structurally valid
// upload is never refused for host capacity now; keeping the remaining codes
// stable avoids needless transport churn for the checkable errors.
// Glue shares the unit-success, single-NotSupported result across these effects.
const NotSupportedResult = abi.HostMouse_set_cursor_modeResult;
const MAX_FILE_READ_BYTES: usize = 64 * 1024 * 1024;
const FILE_READ_BYTE_BUDGET: usize = 512 * 1024 * 1024;
const HEADLESS_CLIPBOARD_CAPACITY: usize = 4096;
const MAX_CLIPBOARD_READ_BYTES: usize = 64 * 1024;

extern fn app_config_for_host() callconv(.c) abi.App_config_for_hostResult;
extern fn init_for_host(authority: u64) callconv(.c) RocResult;
extern fn update_for_host(arg0: RocBox, arg1: InputFromHost, authority: u64) callconv(.c) UpdateResult;
extern fn render_for_host(arg0: RocBox) callconv(.c) RocResult;
extern fn drop_model_for_host(arg0: RocBox) callconv(.c) void;
extern fn run_task_for_host(arg0: abi.RocErasedCallable) callconv(.c) abi.RocErasedCallable;

/// Read-error codes. Mirrored in `Files.roc`, `Window.roc` and `Capture.roc`.
///
/// `BUSY` and `UNAVAILABLE` are refusals rather than failures: the host declined
/// to start the work rather than running it on the frame thread.
const READ_ERR_NOT_FOUND: u8 = 1;
const READ_ERR_FAILED: u8 = 2;
const READ_ERR_BUSY: u8 = 3;
const READ_ERR_UNAVAILABLE: u8 = 4;
const READ_ERR_TOO_LARGE: u8 = 5;
/// The file's bytes are not valid UTF-8, so they cannot become a `Str`.
///
/// Only a small read can report this: it is the only read that produces a
/// string. A file read is delivered as bytes and needs no UTF-8 validation.
const READ_ERR_NOT_UTF8: u8 = 6;
/// The path exists but is not a directory, so it cannot be listed.
///
/// Only a listing can report this. It is kept distinct from `NOT_FOUND`
/// because an app walking a tree wants to tell "this entry has gone" apart
/// from "this entry is a file, read it instead".
const READ_ERR_NOT_A_DIRECTORY: u8 = 7;

/// The process may not write here. Mirrored in `Files.roc`.
///
/// Numbered past the read table rather than into it: a write shares
/// `NOT_FOUND`, `FAILED` and `UNAVAILABLE` with a read, and the two failures
/// only a write can have get codes of their own, so one code never means two
/// things across the boundary.
const WRITE_ERR_ACCESS_REFUSED: u8 = 8;
/// The filesystem is full or the process is over quota. Mirrored in `Files.roc`.
const WRITE_ERR_NO_SPACE: u8 = 9;
/// How many entries one listing may report, and how many bytes it may encode
/// them into.
///
/// A directory is not bounded by anything the host controls, so both ends are
/// capped and a listing past either is refused as `TooLarge` rather than
/// allocated. The encoded form is one kind byte, the name, and a NUL per
/// entry, so the byte cap is the one that binds on realistic trees and the
/// entry cap is what stops a directory of empty names.
const MAX_DIR_ENTRIES: usize = 8192;
const MAX_DIR_LISTING_BYTES: usize = 1024 * 1024;

/// Entry kinds in an encoded listing. Mirrored in `Files.roc`.
const DIR_ENTRY_FILE: u8 = 1;
const DIR_ENTRY_DIR: u8 = 2;

/// The most the host will copy into a Roc string in one operation.
///
/// Converting the bytes into a `Str` allocates and copies, which is why only
/// the reads that produce a string carry this limit: `Files.ReadDir.read_text!`
/// reports `TooLarge` above it, while `Files.ReadDir.read_bytes!` transfers its
/// allocation as an owning Roc byte list without copying and is bounded by the
/// much larger `MAX_FILE_READ_BYTES` instead.
const MAX_INLINE_READ_BYTES: usize = 64 * 1024;

/// How many host-owned file-byte allocations may be live at once.
///
/// These slots are shared by file reads, listings, and capture readbacks.
/// Each kind has its own per-result size limit. File reads additionally
/// account for payload bytes so an app can choose a larger file ceiling.
const MAX_LIVE_FILE_BYTE_LISTS: usize = 32;

/// Name a failed read in the app's vocabulary.
///
/// A file past the host's per-file ceiling is `TooLarge` rather than
/// `ReadFailed`: nothing went wrong, the host declined a read of that size, and
/// those are different things for an app deciding what to do next.
fn readErrorCode(err: anyerror) u8 {
    return switch (err) {
        error.Canceled => READ_ERR_UNAVAILABLE,
        error.FileNotFound => READ_ERR_NOT_FOUND,
        error.StreamTooLong => READ_ERR_TOO_LARGE,
        else => READ_ERR_FAILED,
    };
}

/// Name a failed listing in the app's vocabulary.
///
/// `NotDir` is separated out for the reason above; everything else a directory
/// open can fail with is a plain failure from the app's point of view.
fn listErrorCode(err: anyerror) u8 {
    return switch (err) {
        error.FileNotFound => READ_ERR_NOT_FOUND,
        error.NotDir => READ_ERR_NOT_A_DIRECTORY,
        else => READ_ERR_FAILED,
    };
}

/// Name a failed write in the app's vocabulary.
///
/// Only the failures an app can act on differently are separated: retry
/// somewhere else (`ACCESS_REFUSED`), free space (`NO_SPACE`), fix the path
/// (`NOT_FOUND`). Everything else is a plain failure, because an app cannot do
/// anything different about it.
fn writeErrorCode(err: anyerror) u8 {
    return switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName, error.NameTooLong => READ_ERR_NOT_FOUND,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => WRITE_ERR_ACCESS_REFUSED,
        error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => WRITE_ERR_NO_SPACE,
        else => READ_ERR_FAILED,
    };
}

/// Encode one directory's entries in a host-owned buffer.
///
/// The format is one entry after another, each a kind byte, the name, and a
/// NUL -- a name cannot contain a NUL on any platform this runs on, so the
/// terminator is unambiguous. The frame thread converts it to typed entries.
///
/// Returns the error code, or zero and the buffer through `out`.
fn encodeListingIn(base: std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, path: []const u8, out: *?[]u8) u8 {
    var dir = base.openDir(io, path, .{ .iterate = true }) catch |err| return listErrorCode(err);
    defer dir.close(io);

    var encoded: std.ArrayListUnmanaged(u8) = .empty;
    defer encoded.deinit(allocator);

    var entries: usize = 0;
    var walker = dir.iterate();
    while (walker.next(io) catch |err| return listErrorCode(err)) |entry| {
        entries += 1;
        if (entries > MAX_DIR_ENTRIES or encoded.items.len + entry.name.len + 2 > MAX_DIR_LISTING_BYTES)
            return READ_ERR_TOO_LARGE;
        const kind = @backingInt(directory_cursor.entryKind(entry.kind));
        encoded.append(allocator, kind) catch return READ_ERR_FAILED;
        encoded.appendSlice(allocator, entry.name) catch return READ_ERR_FAILED;
        encoded.append(allocator, 0) catch return READ_ERR_FAILED;
    }

    out.* = encoded.toOwnedSlice(allocator) catch return READ_ERR_FAILED;
    return 0;
}

fn writeWholeFile(io: std.Io, path: []const u8, bytes: []const u8) u8 {
    if (std.fs.path.dirname(path)) |parent| {
        std.Io.Dir.cwd().createDirPath(io, parent) catch return capture.err_write_failed;
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes }) catch return capture.err_write_failed;
    return capture.err_none;
}

/// The simulation clock this frame reported to Roc.
var last_frame_nanos: u64 = 0;

/// Real monotonic time at the start of this frame.
///
/// Separate from `last_frame_nanos` because a fixed-step recording makes the
/// simulation clock advance by an exact delta rather than by however long the
/// frame took. Waits are armed and expired against *this* one:
/// `Task.sleep!(1000)` means a second, and an app recording at a fixed step
/// has not asked for its timeouts to be re-scaled.
var last_wall_nanos: u64 = 0;

/// Start a fresh app lifetime.
///
/// Every previous lifetime must have released its byte-list reservations
/// before this point; resetting the count would let a stale reservation
/// collide with a new app.
fn beginAppLifetime() void {
    std.debug.assert(file_bytes_delivery_reservations.count == 0);
    std.debug.assert(file_bytes_delivery_reservations.in_flight_bytes == 0);
    std.debug.assert(file_bytes_delivery_reservations.retained_bytes == 0);
    trace_tracks = @as([TRACE_TRACK_CAPACITY]TraceTrack, @splat(.{}));
    task_trace_owners = @as([tasks_mod.max_live_tasks]TaskTraceOwner, @splat(.{}));
    task_runs = @as([tasks_mod.max_live_tasks]TaskRun, @splat(.{}));
    trace_span = 0;
    trace_cancelling_task = 0;
    trace_pending_delivery = &.{};
    trace_ending = "exit";
    trace_end_reason = "host_returned";
    trace_end_at = "startup";
    spec_keys_scripted = false;
    resource_correlations = @as([resource_correlation_capacity]ResourceCorrelation, @splat(.{}));
    observatory_next_resource_id = 1;
    active_trace_owner = 0;
    exit_requested = null;
}

/// One cycle's finished task messages, on their way to the next `update!`.
///
/// The list outlives a single cycle: tasks finish while `update!` is running,
/// and their messages are delivered on the following input rather than being
/// spliced into the one already built.
///
/// The backing allocation grows geometrically and is retained until shutdown,
/// so an idle frame has no allocation, ordinary frames reuse the same storage,
/// and a burst only pays while it establishes a larger high-water mark.
const TaskResultStaging = struct {
    items: std.ArrayListUnmanaged(TaskResultEnvelope) = .empty,
    /// The task each staged message came from, for the unified trace.
    ids: std.ArrayListUnmanaged(u64) = .empty,
    /// The ids of the list `take` returned last, which the `update!` it was
    /// built for records as delivered.
    taken_ids: std.ArrayListUnmanaged(u64) = .empty,
    high_water: usize = 0,
    oldest_at_ns: u64 = 0,

    fn count(self: *const TaskResultStaging) usize {
        return self.items.items.len;
    }

    /// Move one finished task's erased message thunk into the input being
    /// assembled. `deliver` is always an owned reference, taken from the task
    /// registry. No Roc call happens in Zig.
    fn append(self: *TaskResultStaging, roc_host: *RocHost, deliver: abi.RocErasedCallable) void {
        self.appendTask(roc_host, 0, deliver);
    }

    /// As `append`, naming the task the message came from.
    fn appendTask(self: *TaskResultStaging, roc_host: *RocHost, task_id: u64, deliver: abi.RocErasedCallable) void {
        std.debug.assert(deliver != null);
        self.items.ensureUnusedCapacity(allocatorFromHost(roc_host), 1) catch
            @panic("roc-ray: out of memory while staging a task result");
        self.ids.ensureUnusedCapacity(allocatorFromHost(roc_host), 1) catch
            @panic("roc-ray: out of memory while staging a task result");
        self.ids.appendAssumeCapacity(task_id);
        self.items.appendAssumeCapacity(.{ .deliver = deliver });
        self.high_water = @max(self.high_water, self.count());
        const observed_at = recordTaskStagingQueue(.reserve, 1, self.count(), self.high_water, self.oldest_at_ns);
        if (self.count() == 1) self.oldest_at_ns = observed_at;
    }

    /// Hand this input's task messages to Roc and empty the staging area.
    ///
    /// The returned list owns its thunks. Staging is cleared without releasing
    /// them, to avoid a double free; a task that finishes afterwards is staged
    /// again and delivered on the next input.
    fn take(self: *TaskResultStaging, roc_host: *RocHost) abi.RocList(TaskResultEnvelope) {
        const released = self.count();
        const list = if (self.count() == 0)
            abi.RocList(TaskResultEnvelope).empty()
        else
            abi.RocList(TaskResultEnvelope).fromSlice(self.items.items, roc_host);
        self.items.clearRetainingCapacity();
        // The `update!` this list is built for records one `task.delivered`
        // per id, inside its span.
        std.mem.swap(std.ArrayListUnmanaged(u64), &self.ids, &self.taken_ids);
        self.ids.clearRetainingCapacity();
        trace_pending_delivery = self.taken_ids.items;
        if (released != 0) _ = recordTaskStagingQueue(.release, released, 0, self.high_water, self.oldest_at_ns);
        self.oldest_at_ns = 0;
        return list;
    }

    /// Release messages staged but never delivered, such as a task that
    /// finished during the frame the app exited on.
    fn release(self: *TaskResultStaging, roc_host: *RocHost) void {
        const released = self.count();
        // Staged for an `update!` that never ran: the app does not see these.
        for (self.ids.items) |task_id| _ = traceInternal("task.dropped", task_id, "", .{});
        for (self.items.items) |item| item.decref(roc_host);
        self.items.deinit(allocatorFromHost(roc_host));
        self.items = .empty;
        self.ids.deinit(allocatorFromHost(roc_host));
        self.ids = .empty;
        // Taken for an `update!` that the run ended before calling.
        for (trace_pending_delivery) |task_id| _ = traceInternal("task.dropped", task_id, "", .{});
        self.taken_ids.deinit(allocatorFromHost(roc_host));
        self.taken_ids = .empty;
        trace_pending_delivery = &.{};
        if (released != 0) _ = recordTaskStagingQueue(.release, released, 0, self.high_water, self.oldest_at_ns);
        self.oldest_at_ns = 0;
    }
};

const TaskStagingQueueOperation = enum(u8) { reserve = 0, release = 1 };

fn taskStagingQueueEvent(operation: TaskStagingQueueOperation, amount: usize, current: usize, high_water: usize, oldest_at_ns: u64, now: u64) observatory.QueueEvent {
    return .{
        .cycle = observatory_cycle,
        .timestamp_ns = now,
        .kind = @backingInt(operation),
        .subject_id = high_water,
        // Zero deliberately means application-proportional: there is no
        // platform admission cap and therefore no saturation/refusal row.
        .parent_id = 0,
        .duration_ns = if (oldest_at_ns != 0) now -| oldest_at_ns else 0,
        .value_a = current,
        .value_b = amount,
        .name = "task staged messages",
    };
}

fn recordTaskStagingQueue(operation: TaskStagingQueueOperation, amount: usize, current: usize, high_water: usize, oldest_at_ns: u64) u64 {
    if (!observatory_task_detail) return 0;
    const now = traceNowNs();
    const session = active_observatory orelse return now;
    observatory_cycle_counts.queue +|= 1;
    var event = taskStagingQueueEvent(operation, amount, current, high_water, oldest_at_ns, now);
    event.seq = traceQueueOperation(operation, .task_staged, now, true, amount, current, 0);
    _ = session.recordQueue(event);
    return now;
}

const TRACE_HOST = false;
const DEFAULT_HEADLESS_FRAMES: u64 = 3;
const HEADLESS_FRAME_NANOS: u64 = 16_666_667;
const HEADLESS_FRAME_TIME: f32 = 1.0 / 60.0;
const HEADLESS_RESOURCE_SIZE: f32 = 64;
/// Global flag to track if dbg or expect_failed was called.
/// If set, program exits with non-zero code to prevent accidental publication.
var debug_or_expect_called: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Roc's symbol ABI calls runtime and hosted symbols directly, without passing
/// host context. Keep the active per-process helper context here for callbacks.
var active_roc_host: ?*RocHost = null;
var active_headless = false;
var active_mouse_cursor_code: u8 = 255;
var active_observatory: ?*observatory.Session = null;
var observatory_origin_ns: i96 = 0;
var observatory_cycle: u64 = 0;
var observatory_failure_reported: bool = false;
var observatory_task_detail: bool = false;
var observatory_full_detail: bool = false;
var observatory_draw_calls: u64 = 0;
const ObservatoryCycleCounts = struct { task: u64 = 0, effect: u64 = 0, resource: u64 = 0, queue: u64 = 0 };
var observatory_cycle_counts = ObservatoryCycleCounts{};
var observatory_next_input_id: u64 = 1;
var observatory_next_effect_id: u64 = 1;
var observatory_current_input_id: u64 = 0;
const task_finish_correlation_capacity: usize = 256;
const TaskFinishCorrelation = struct { id: u64 = 0, at_ns: u64 = 0 };
var task_finish_correlations = @as([task_finish_correlation_capacity]TaskFinishCorrelation, @splat(.{}));

fn rememberTaskFinish(id: u64, at_ns: u64) bool {
    for (&task_finish_correlations) |*slot| {
        if (slot.id == 0) {
            slot.* = .{ .id = id, .at_ns = at_ns };
            return true;
        }
    }
    return false;
}

fn takeTaskFinish(id: u64) ?u64 {
    for (&task_finish_correlations) |*slot| {
        if (slot.id == id) {
            const at_ns = slot.at_ns;
            slot.* = .{};
            return at_ns;
        }
    }
    return null;
}
var observatory_next_allocation_id: u64 = 1;
var observatory_next_resource_id: u64 = 1;

const resource_correlation_capacity: usize = 4096;
const ResourceCorrelation = struct { token: u64 = 0, id: u64 = 0 };
var resource_correlations = @as([resource_correlation_capacity]ResourceCorrelation, @splat(.{}));

fn resourceCorrelation(token: u64, create: bool) u64 {
    if (token == 0) return 0;
    for (&resource_correlations) |*entry| if (entry.token == token) return entry.id;
    if (!create) return 0;
    for (&resource_correlations) |*entry| if (entry.token == 0) {
        const id = observatory_next_resource_id;
        observatory_next_resource_id +|= 1;
        entry.* = .{ .token = token, .id = id };
        return id;
    };
    return 0;
}

fn forgetResourceCorrelation(token: u64) void {
    for (&resource_correlations) |*entry| if (entry.token == token) {
        entry.* = .{};
        return;
    };
}

test "resource correlations replace lifecycle tokens with bounded private IDs" {
    resource_correlations = @as([resource_correlation_capacity]ResourceCorrelation, @splat(.{}));
    observatory_next_resource_id = 1;
    defer {
        resource_correlations = @as([resource_correlation_capacity]ResourceCorrelation, @splat(.{}));
        observatory_next_resource_id = 1;
    }
    const first = resourceCorrelation(0xABCD_1234, true);
    try std.testing.expectEqual(@as(u64, 1), first);
    try std.testing.expectEqual(first, resourceCorrelation(0xABCD_1234, false));
    try std.testing.expectEqual(@as(u64, 2), resourceCorrelation(0xFFFF_0001, true));
    forgetResourceCorrelation(0xABCD_1234);
    try std.testing.expectEqual(@as(u64, 0), resourceCorrelation(0xABCD_1234, false));
}

const allocation_identity_capacity: usize = 4096;
const AllocationIdentity = struct { pointer: usize = 0, id: u64 = 0, bytes: usize = 0, state: enum(u8) { empty, live, tombstone } = .empty };
const AllocationIdentities = struct {
    slots: [allocation_identity_capacity]AllocationIdentity = @as([allocation_identity_capacity]AllocationIdentity, @splat(.{})),
    live: usize = 0,

    fn reset(self: *@This()) void {
        self.* = .{};
    }

    fn index(pointer: usize) usize {
        return (pointer *% 0x9E3779B97F4A7C15) % allocation_identity_capacity;
    }

    fn put(self: *@This(), pointer: usize, id: u64, bytes: usize) bool {
        if (pointer == 0 or self.live == allocation_identity_capacity) return false;
        var first_tombstone: ?usize = null;
        var probe: usize = 0;
        while (probe < allocation_identity_capacity) : (probe += 1) {
            const at = (index(pointer) + probe) % allocation_identity_capacity;
            switch (self.slots[at].state) {
                .empty => {
                    const target = first_tombstone orelse at;
                    self.slots[target] = .{ .pointer = pointer, .id = id, .bytes = bytes, .state = .live };
                    self.live += 1;
                    return true;
                },
                .tombstone => if (first_tombstone == null) {
                    first_tombstone = at;
                },
                .live => if (self.slots[at].pointer == pointer) {
                    self.slots[at].id = id;
                    self.slots[at].bytes = bytes;
                    return true;
                },
            }
        }
        if (first_tombstone) |at| {
            self.slots[at] = .{ .pointer = pointer, .id = id, .bytes = bytes, .state = .live };
            self.live += 1;
            return true;
        }
        return false;
    }

    fn take(self: *@This(), pointer: usize) ?AllocationIdentity {
        var probe: usize = 0;
        while (probe < allocation_identity_capacity) : (probe += 1) {
            const at = (index(pointer) + probe) % allocation_identity_capacity;
            switch (self.slots[at].state) {
                .empty => return null,
                .tombstone => {},
                .live => if (self.slots[at].pointer == pointer) {
                    const found = self.slots[at];
                    self.slots[at].state = .tombstone;
                    self.live -= 1;
                    return found;
                },
            }
        }
        return null;
    }

    fn get(self: *const @This(), pointer: usize) ?AllocationIdentity {
        var probe: usize = 0;
        while (probe < allocation_identity_capacity) : (probe += 1) {
            const at = (index(pointer) + probe) % allocation_identity_capacity;
            switch (self.slots[at].state) {
                .empty => return null,
                .tombstone => {},
                .live => if (self.slots[at].pointer == pointer) return self.slots[at],
            }
        }
        return null;
    }
};
var allocation_identities: AllocationIdentities = .{};
var allocation_realloc_id: u64 = 0;
var allocation_realloc_old_pointer: usize = 0;
var allocation_realloc_old_bytes: usize = 0;
var allocation_realloc_in_place: bool = false;

test "bounded allocation identities preserve live IDs across moves and frees" {
    var identities = AllocationIdentities{};
    try std.testing.expect(identities.put(0x1000, 7, 64));
    try std.testing.expectEqual(@as(usize, 1), identities.live);
    try std.testing.expectEqual(@as(u64, 7), identities.get(0x1000).?.id);

    // Realloc allocates the destination before freeing the source. Both slots
    // temporarily name the same private identity; removing the source leaves
    // one live allocation at the destination.
    try std.testing.expect(identities.put(0x2000, 7, 96));
    _ = identities.take(0x1000).?;
    try std.testing.expectEqual(@as(usize, 1), identities.live);
    const moved = identities.get(0x2000).?;
    try std.testing.expectEqual(@as(u64, 7), moved.id);
    try std.testing.expectEqual(@as(usize, 96), moved.bytes);
    try std.testing.expectEqual(@as(u64, 7), identities.take(0x2000).?.id);
    try std.testing.expectEqual(@as(usize, 0), identities.live);
}

test "allocation identity registry refuses saturation without overwriting live entries" {
    var identities = AllocationIdentities{};
    for (0..allocation_identity_capacity) |index| {
        try std.testing.expect(identities.put(0x1000 + index * 16, index + 1, index));
    }
    try std.testing.expectEqual(allocation_identity_capacity, identities.live);
    try std.testing.expect(!identities.put(0xFFFF_FFF0, 99_999, 1));
    try std.testing.expectEqual(@as(u64, 1), identities.get(0x1000).?.id);
}
var active_cursor_focus = CursorFocusState{};

/// Unit tests exercise host ownership in headless mode; native rendering has
/// its own opt-in graphical smoke target and must not leak GUI link dependencies.
inline fn headlessMode() bool {
    return builtin.is_test or active_headless;
}

const Phase = effect_phase.Phase;
const PhaseSet = effect_phase.PhaseSet;
const PhaseOperation = effect_phase.Operation;

/// The host-side hooks the task registry needs: Roc entry points and the
/// phase guard, kept here because `active_phase` is file-private.
const TaskHooks = struct {
    pub fn enterTaskPhase(task_id: u64) void {
        active_phase = .task;
        const owner = beginTraceOwner();
        rememberTaskTraceOwner(task_id, owner);
        // A task run is an entrypoint call: `run_task_for_host` on its own
        // stack. A task started inside `Task.spawn!` begins inside that
        // `update!` or task run, which is what its `span` then names.
        if (active_observatory != null) {
            const now = traceNowNs();
            const seq = traceAt(.summary, now, .begin, "task.run", trace_span, task_id, null, "");
            rememberTaskRun(task_id, seq, now);
            trace_span = seq;
        }
    }
    pub fn leaveTaskPhase(task_id: u64) void {
        if (active_observatory != null) {
            const run = takeTaskRun(task_id);
            const cancelled = trace_cancelling_task == task_id;
            if (cancelled) trace_cancelling_task = 0;
            const now = traceNowNs();
            last_task_run_end_seq = traceFactAt(.summary, now, .end, "task.run", run.seq, task_id, now -| run.started_ns, if (cancelled)
                "{\"outcome\":\"cancelled\"}"
            else
                "{\"outcome\":\"finished\"}");
        }
        trace_span = 0;
        forgetTaskTraceOwner(task_id);
        finishTraceOwner(active_trace_owner);
        active_trace_owner = 0;
        active_phase = .idle;
    }
    pub fn runTask(run: abi.RocErasedCallable) tasks_mod.TaskResult {
        return run_task_for_host(run);
    }
    pub fn dropResult(result: tasks_mod.TaskResult) void {
        abi.decrefErasedCallable(result, activeHost());
    }
};

const AppTasks = tasks_mod.Tasks(TaskHooks);

/// Stable schema-version-one `task_events.kind` codes. New lifecycle kinds append;
/// existing captures keep these meanings for read-only analysis tools.
const ObservatoryTaskKind = enum(u8) {
    spawned,
    queued,
    started,
    parked,
    resumed,
    finished,
    delivered,
    cancelled,
};

fn packedTaskCounters(counters: tasks_mod.ObserverCounters) u64 {
    return (@as(u64, @intCast(@min(counters.live, std.math.maxInt(u32)))) << 32) |
        @as(u64, @intCast(@min(counters.queued, std.math.maxInt(u32))));
}

/// Schema-version-one task rows use `value_a` for the kind-specific scalar
/// (tasks ahead, queued cycles, wait hint, or cancellation stage). `value_b`
/// packs live in its high 32 bits and queued in its low 32 bits. `parent_id`
/// stays zero until the scheduler supplies a real parent task identity.
fn observatoryTaskEvent(event: tasks_mod.ObserverEvent) observatory.TaskEvent {
    var detail = observatory.TaskEvent{
        .cycle = event.cycle,
        .timestamp_ns = event.timestamp_ns,
        .kind = undefined,
        .subject_id = event.task_id,
        .value_b = packedTaskCounters(event.counters),
    };
    switch (event.kind) {
        .spawned => detail.kind = @backingInt(ObservatoryTaskKind.spawned),
        .queued => |queued| {
            detail.kind = @backingInt(ObservatoryTaskKind.queued);
            detail.value_a = queued.tasks_ahead;
        },
        .started => |started| {
            detail.kind = @backingInt(ObservatoryTaskKind.started);
            detail.value_a = started.queued_cycles;
        },
        .parked => |parked| {
            detail.kind = @backingInt(ObservatoryTaskKind.parked);
            detail.value_a = parked.millis_hint;
            detail.name = parked.effect;
        },
        .resumed => |resumed| {
            detail.kind = @backingInt(ObservatoryTaskKind.resumed);
            detail.name = resumed.effect;
        },
        .finished => detail.kind = @backingInt(ObservatoryTaskKind.finished),
        .delivered => detail.kind = @backingInt(ObservatoryTaskKind.delivered),
        .cancelled => |stage| {
            detail.kind = @backingInt(ObservatoryTaskKind.cancelled);
            detail.value_a = @backingInt(stage);
            detail.name = @tagName(stage);
        },
    }
    return detail;
}

fn observatoryTaskNow(_: *anyopaque) u64 {
    return if (observatory_task_detail) traceNowNs() else 0;
}

/// The host-internal steps of the task registry, at debug detail. The run
/// itself is the `task.run` span, so `started` and `finished` add no row.
/// `delivered` is the registry handing a finished result to the frame loop's
/// staging area; the message reaches the app later, as `task.delivered`
/// inside an `update!` span, or never, as `task.dropped`.
fn traceTaskStep(event: tasks_mod.ObserverEvent) u64 {
    return switch (event.kind) {
        .spawned => traceInternal("task.spawned", event.task_id, "{{\"live\":{d},\"queued\":{d}}}", .{ event.counters.live, event.counters.queued }),
        .queued => |queued| traceInternal("task.queued", event.task_id, "{{\"ahead\":{d}}}", .{queued.tasks_ahead}),
        .parked => |parked| traceInternal("task.parked", event.task_id, "{{\"effect\":\"{s}\",\"millis\":{d}}}", .{ parked.effect, parked.millis_hint }),
        .resumed => |resumed| traceInternal("task.resumed", event.task_id, "{{\"effect\":\"{s}\"}}", .{resumed.effect}),
        .delivered => traceInternal("task.staged", event.task_id, "", .{}),
        .cancelled => |stage| traceInternal("task.cancelled", event.task_id, "{{\"stage\":\"{s}\"}}", .{@tagName(stage)}),
        .started => |started| traceInternal("task.started", event.task_id, "{{\"queued_cycles\":{d}}}", .{started.queued_cycles}),
        // The `end` of the task's run is the record of its finishing.
        .finished => last_task_run_end_seq,
    };
}

fn recordObservatoryTask(context: *anyopaque, event: tasks_mod.ObserverEvent) void {
    observatory_cycle_counts.task +|= 1;
    switch (event.kind) {
        .cancelled => |stage| if (stage == .live) {
            abortTaskTraceOwner(event.task_id, sessionFromContext(context));
            trace_cancelling_task = event.task_id;
        },
        else => {},
    }
    const trace_seq = traceTaskStep(event);
    if (!observatory_task_detail) return;
    switch (event.kind) {
        .finished => {
            if (!rememberTaskFinish(event.task_id, event.timestamp_ns)) sessionFromContext(context).noteLoss(.structural_latency, 1);
        },
        .delivered => if (takeTaskFinish(event.task_id)) |finished_ns| recordStructuralLatency(3, event.task_id, observatory_current_input_id, finished_ns, "task_finish_to_delivery"),
        else => {},
    }
    const session: *observatory.Session = @ptrCast(@alignCast(context));
    var detail = observatoryTaskEvent(event);
    switch (event.kind) {
        .delivered => detail.parent_id = observatory_current_input_id,
        // zone_abort rows were submitted synchronously just above. Sample the
        // cancellation row afterwards so cross-table timestamp comparison
        // preserves that causal ordering in an end-to-end capture.
        .cancelled => detail.timestamp_ns = traceNowNs(),
        else => {},
    }
    detail.seq = trace_seq;
    _ = session.recordTask(detail);
}

fn recordObservatoryTaskQueue(context: *anyopaque, event: tasks_mod.QueueObservation) void {
    if (!observatory_task_detail) return;
    observatory_cycle_counts.queue +|= 1;
    _ = sessionFromContext(context).recordQueue(.{
        .cycle = event.cycle,
        .timestamp_ns = event.timestamp_ns,
        .kind = @backingInt(event.operation),
        .subject_id = event.high_water,
        .parent_id = if (event.capacity) |capacity| capacity else 0,
        .duration_ns = if (event.oldest_at_ns != 0) event.timestamp_ns -| event.oldest_at_ns else 0,
        .value_a = event.current,
        .value_b = event.amount,
        .name = "task pending closures",
        .seq = traceQueueOperation(event.operation, .task_pending, event.timestamp_ns, true, event.amount, event.current, 0),
    });
}

test "task finish correlations are bounded private identities consumed once" {
    task_finish_correlations = @as([task_finish_correlation_capacity]TaskFinishCorrelation, @splat(.{}));
    defer task_finish_correlations = @as([task_finish_correlation_capacity]TaskFinishCorrelation, @splat(.{}));
    try std.testing.expect(rememberTaskFinish(41, 900));
    try std.testing.expectEqual(@as(u64, 900), takeTaskFinish(41).?);
    try std.testing.expect(takeTaskFinish(41) == null);
    for (0..task_finish_correlation_capacity) |index| try std.testing.expect(rememberTaskFinish(index + 1, index));
    try std.testing.expect(!rememberTaskFinish(9999, 1));
}

fn sessionFromContext(context: *anyopaque) *observatory.Session {
    return @ptrCast(@alignCast(context));
}

fn taskObserver(session: *observatory.Session) tasks_mod.Observer {
    return .{ .context = session, .now_ns = observatoryTaskNow, .on_event = recordObservatoryTask, .on_queue = recordObservatoryTaskQueue };
}

test "task observer adapter preserves identity timing kinds waits and bounded counters" {
    const base = tasks_mod.ObserverEvent{
        .task_id = 17,
        .cycle = 9,
        .timestamp_ns = 1234,
        .counters = .{ .live = 4, .queued = 6, .finished = 2, .delivered = 1 },
        .kind = .spawned,
    };
    const spawned = observatoryTaskEvent(base);
    try std.testing.expectEqual(@as(u8, 0), spawned.kind);
    try std.testing.expectEqual(@as(u64, 17), spawned.subject_id);
    try std.testing.expectEqual(@as(u64, 9), spawned.cycle);
    try std.testing.expectEqual(@as(u64, 1234), spawned.timestamp_ns);
    try std.testing.expectEqual((@as(u64, 4) << 32) | 6, spawned.value_b);
    try std.testing.expectEqual(@as(u64, 0), spawned.parent_id);

    var event = base;
    event.kind = .{ .queued = .{ .tasks_ahead = 11 } };
    const queued = observatoryTaskEvent(event);
    try std.testing.expectEqual(@as(u8, 1), queued.kind);
    try std.testing.expectEqual(@as(u64, 11), queued.value_a);
    event.kind = .{ .started = .{ .queued_cycles = 3 } };
    const started = observatoryTaskEvent(event);
    try std.testing.expectEqual(@as(u8, 2), started.kind);
    try std.testing.expectEqual(@as(u64, 3), started.value_a);

    event.kind = .{ .parked = .{ .effect = "sqlite.run", .millis_hint = 50 } };
    const parked = observatoryTaskEvent(event);
    try std.testing.expectEqual(@as(u8, 3), parked.kind);
    try std.testing.expectEqualStrings("sqlite.run", parked.name);
    try std.testing.expectEqual(@as(u64, 50), parked.value_a);
    event.kind = .{ .resumed = .{ .effect = "sqlite.run" } };
    const resumed = observatoryTaskEvent(event);
    try std.testing.expectEqual(@as(u8, 4), resumed.kind);
    try std.testing.expectEqualStrings("sqlite.run", resumed.name);

    event.kind = .finished;
    try std.testing.expectEqual(@as(u8, 5), observatoryTaskEvent(event).kind);
    event.kind = .delivered;
    try std.testing.expectEqual(@as(u8, 6), observatoryTaskEvent(event).kind);
    event.kind = .{ .cancelled = .live };
    const cancelled = observatoryTaskEvent(event);
    try std.testing.expectEqual(@as(u8, 7), cancelled.kind);
    try std.testing.expectEqual(@as(u64, @backingInt(tasks_mod.CancellationStage.live)), cancelled.value_a);
    try std.testing.expectEqualStrings("live", cancelled.name);
}

/// `Task.spawn!`: hand an erased `() => Msg` closure to the task runtime.
///
/// The registry owns the closure. It may run it immediately, start it on a
/// later pump, or release it at admission when shutdown has begun.
fn hostedTaskSpawn(run: abi.RocErasedCallable) callconv(.c) void {
    enforcePhase(.task_spawn);
    const effect = EffectScope.begin("Task.spawn!", 0);
    defer effect.end();
    // Spawning can hand control to the executor before it returns -- zio runs
    // a newly spawned coroutine as soon as its tick budget says to -- and a
    // task sets phases of its own while it runs, and clears them when it
    // parks. Restore ours, so a second `Task.spawn!` in the same `update!`
    // still sees `update`. Without this, spawning enough tasks in one call
    // makes the next spawn fail the phase guard.
    const scope = PhaseScope.enter(active_phase);
    defer scope.leave();
    AppTasks.spawnCurrent(activeHost(), run);
}

/// Stage every finished task's message for the next input.
fn stageTaskResults(app_tasks: *AppTasks, staging: *TaskResultStaging, roc_host: *RocHost) void {
    const finished = app_tasks.takeFinished();
    defer app_tasks.releaseTaken(finished);
    for (finished) |item| {
        // The recorder sees only its task identity and when the message became
        // eligible for a later Input, never the message or its layout.
        recordStructuralLatency(2, item.id, 0, traceNowNs(), "task_message_staged");
        staging.appendTask(roc_host, item.id, item.result);
    }
}

/// The phase a waiting effect must restore when its park returns.
///
/// The phase is saved and cleared across the park: the frame loop runs in
/// between and sets phases of its own, and the task must see `.task` again
/// when it resumes.
const WaitScope = struct {
    resumed: Phase,
    resumed_trace_owner: u32,
    resumed_span: u64,
    parked_started_ns: i96,

    fn enter() WaitScope {
        const scope = WaitScope{
            .resumed = active_phase,
            .resumed_trace_owner = active_trace_owner,
            .resumed_span = trace_span,
            .parked_started_ns = if (active_observatory != null) observatoryAwakeNs() else 0,
        };
        active_phase = .idle;
        active_trace_owner = 0;
        trace_span = 0;
        return scope;
    }

    fn leave(self: WaitScope) void {
        if (active_observatory != null and (self.resumed == .startup or self.resumed == .task) and self.resumed_trace_owner != 0) {
            chargeTraceParked(self.resumed_trace_owner, @intCast(@max(observatoryAwakeNs() - self.parked_started_ns, 0)));
        }
        active_phase = self.resumed;
        active_trace_owner = self.resumed_trace_owner;
        trace_span = self.resumed_span;
    }
};

/// The `std.Io` a waiting effect performs its work through.
///
/// On a task, zio parks the coroutine on the io_uring/kqueue/IOCP completion
/// and switches to the executor, which returns to the frame loop; a later pump
/// resumes the task and the call returns. In `init!` the frame loop is zio's
/// own main task, so the same call parks that task and runs the event loop
/// until the answer is in -- effectively blocking, which is what startup wants.
/// Without a runtime (unit tests, or a runtime that would not start) this is
/// the frame thread's ordinary blocking implementation.
fn waitingIo() std.Io {
    if (AppTasks.currentRuntime()) |rt| return rt.io();
    return mainThreadIo();
}

/// `Task.sleep!`: park the calling task, or block during `init!`.
fn hostedTaskSleep(millis: u64) callconv(.c) void {
    enforcePhase(.task_sleep);
    var effect = EffectScope.beginArgs("Task.sleep!", 0, ",\"millis\":{d}", .{millis});
    defer effect.end();
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("sleep", millis);
    const external_started = observatoryDetailMeasurementStart();
    zio.sleep(.fromMilliseconds(@intCast(millis))) catch |err| switch (err) {
        // Cancelled at shutdown: return at once so the task can run to its end.
        // The capture must not report a sleep cut short as one that succeeded.
        error.Canceled => effect.setOutcome(.cancelled),
    };
    effect.setExternalElapsed(external_started);
    AppTasks.observeResume(park, "sleep");
}

/// Run filesystem work beneath a handle's root on zio's blocking pool.
///
/// Every `Files` effect takes this path rather than the runtime's own file
/// backend: the confined walk opens a directory per path component, and
/// creating directories and files through that backend fails on Windows. The
/// pool parks the calling task the same way the event loop would, and the
/// worker sees only host-owned strings and bytes -- never a Roc value. Without
/// a runtime (unit tests) the work runs on the calling thread.
fn runBeneath(comptime label: []const u8, comptime work: anytype, args: anytype) @typeInfo(@TypeOf(work)).@"fn".return_type.? {
    return runBeneathWorker(label, work, args) catch @call(.auto, work, args);
}

fn runBeneathWorker(comptime label: []const u8, comptime work: anytype, args: anytype) error{ Busy, Unavailable }!@typeInfo(@TypeOf(work)).@"fn".return_type.? {
    const rt = AppTasks.currentRuntime() orelse
        return if (active_phase == .task) error.Unavailable else @call(.auto, work, args);
    var blocking = rt.spawnBlocking(work, args) catch |err| return switch (err) {
        error.RuntimeShutdown => error.Unavailable,
        else => error.Busy,
    };
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark(label, 0);
    defer AppTasks.observeResume(park, label);
    return blocking.join();
}

/// A handle that reaches nothing: a stub's empty root. Mirrored in
/// `Files.roc` as `PermissionDenied`, and numbered past the write table.
const READ_ERR_NOT_PERMITTED: u8 = 10;

/// A path whose shape, or a link it meets, is refused: not plainly relative,
/// a link on the way, or an existing link where a write would land. Mirrored
/// in `Files.roc` as `PathInvalid`.
const READ_ERR_PATH_INVALID: u8 = 11;
const READ_ERR_LIMIT_EXCEEDS_MAX: u8 = 12;

/// Name a confined-resolution failure, deferring to `base` for the
/// filesystem's own errors.
fn beneathErrorCode(err: anyerror, comptime base: fn (anyerror) u8) u8 {
    return switch (err) {
        error.PathInvalid => READ_ERR_PATH_INVALID,
        error.NotGranted => READ_ERR_NOT_PERMITTED,
        else => base(err),
    };
}

/// A finished read beneath a root: the bytes, or the code saying why not.
const BeneathRead = union(enum) { bytes: []u8, failed: u8 };

fn readBeneathBlocking(allocator: std.mem.Allocator, root: []const u8, path: []const u8, limit: usize) BeneathRead {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir = confined_path.openRoot(io, root, false) catch |err| return .{ .failed = beneathErrorCode(err, readErrorCode) };
    defer dir.close(io);
    const bytes = confined_path.readFileAlloc(io, dir, path, allocator, .limited(limit)) catch |err|
        return .{ .failed = beneathErrorCode(err, readErrorCode) };
    return .{ .bytes = bytes };
}

/// Read a whole file beneath a root, parked rather than blocking.
///
/// The text read stops one byte past the largest string the host will build.
/// A file of exactly the public limit succeeds, while one byte more is
/// `TooLarge`.
fn readBeneathWaiting(allocator: std.mem.Allocator, root: []const u8, path: []const u8, limit: usize) BeneathRead {
    return runBeneath("read", readBeneathBlocking, .{ allocator, root, path, limit });
}

/// Allocate from the file's reported length, growing only if the byte stream
/// outlives it. The read enforces the ceiling independently of that length:
/// the last one-byte probe distinguishes an exact fit from an oversized file.
/// Up to two buffers can coexist briefly during a grow or shrink.
fn readFileBytes(io: std.Io, file: std.Io.File, allocator: std.mem.Allocator, max_bytes: usize) ![]u8 {
    const initial_size = try file.length(io);
    if (initial_size > max_bytes) return error.StreamTooLong;
    var bytes = try allocator.alloc(u8, @intCast(initial_size));
    errdefer allocator.free(bytes);
    var file_reader = file.reader(io, &.{});
    const reader = &file_reader.interface;

    var used: usize = 0;
    while (true) {
        used += reader.readSliceShort(bytes[used..]) catch return file_reader.err orelse error.ReadFailed;
        if (used < bytes.len) return allocator.realloc(bytes, used);

        var extra: [1]u8 = undefined;
        if ((reader.readSliceShort(&extra) catch return file_reader.err orelse error.ReadFailed) == 0) return bytes;
        if (used == max_bytes) return error.StreamTooLong;

        const next_size = @min(max_bytes, @max(4096, bytes.len * 2));
        bytes = try allocator.realloc(bytes, next_size);
        bytes[used] = extra[0];
        used += 1;
    }
}

fn readFileBytesBlocking(allocator: std.mem.Allocator, root: []const u8, path: []const u8, max_bytes: usize) BeneathRead {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir = confined_path.openRoot(io, root, false) catch |err| return .{ .failed = beneathErrorCode(err, readErrorCode) };
    defer dir.close(io);
    const file = confined_path.openFile(io, dir, path) catch |err| return .{ .failed = beneathErrorCode(err, readErrorCode) };
    defer file.close(io);
    const bytes = readFileBytes(io, file, allocator, max_bytes) catch |err| return .{ .failed = readErrorCode(err) };
    return .{ .bytes = bytes };
}

fn listBeneathBlocking(allocator: std.mem.Allocator, root: []const u8, path: []const u8) BeneathRead {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var base = confined_path.openRoot(io, root, false) catch |err| return .{ .failed = beneathErrorCode(err, listErrorCode) };
    defer base.close(io);
    var dir = confined_path.openDir(io, base, path, .{}) catch |err| return .{ .failed = beneathErrorCode(err, listErrorCode) };
    defer dir.close(io);
    var encoded: ?[]u8 = null;
    const code = encodeListingIn(dir, io, allocator, ".", &encoded);
    return if (encoded) |bytes| .{ .bytes = bytes } else .{ .failed = if (code == 0) READ_ERR_FAILED else code };
}

fn statBeneathBlocking(allocator: std.mem.Allocator, root: []const u8, path: []const u8) StatOutcome {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir = confined_path.openRoot(io, root, false) catch |err| return statFailure(beneathErrorCode(err, statErrorCode));
    defer dir.close(io);
    return statBeneathIn(dir, io, path);
}

/// Stat beneath an already open root, so a test can point it at a temporary
/// tree.
fn statBeneathIn(dir: std.Io.Dir, io: std.Io, path: []const u8) StatOutcome {
    const stat = confined_path.statFile(io, dir, path) catch |err| return statFailure(beneathErrorCode(err, statErrorCode));
    return statOutcome(stat);
}

fn writeBeneathBlocking(allocator: std.mem.Allocator, root: []const u8, path: []const u8, bytes: []const u8) u8 {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir = confined_path.openRoot(io, root, false) catch |err| return beneathErrorCode(err, writeErrorCode);
    defer dir.close(io);
    return writeBeneathIn(dir, io, path, bytes);
}

/// Write beneath an already open root, so a test can point it at a temporary
/// tree.
fn writeBeneathIn(dir: std.Io.Dir, io: std.Io, path: []const u8, bytes: []const u8) u8 {
    confined_path.writeFile(io, dir, path, bytes) catch |err| return beneathErrorCode(err, writeErrorCode);
    return 0;
}

/// `Files.ReadDir.read_text!`: read a bounded UTF-8 file into a `Str`.
///
/// The whole file is copied into the string, so the ceiling is the small one:
/// this is the only read whose cost on the frame thread is proportional to the
/// file. A file that is not valid UTF-8 is reported rather than delivered,
/// because `RocStr.fromSlice` only copies and every later string operation on
/// an invalid one would be undefined.
/// Name a read code in `read_text!`'s vocabulary.
fn filesReadTextError(code: u8) abi.HostFiles_read_textErr {
    return switch (code) {
        READ_ERR_NOT_FOUND => .not_found,
        READ_ERR_BUSY => .busy,
        READ_ERR_UNAVAILABLE => .unavailable,
        READ_ERR_TOO_LARGE => .too_large,
        READ_ERR_NOT_UTF8 => .not_utf8,
        READ_ERR_NOT_PERMITTED => .permission_denied,
        READ_ERR_PATH_INVALID => .path_invalid,
        else => .read_failed,
    };
}

/// A refused outcome is the host declining or the app leaving; anything else
/// is the filesystem's answer.
fn filesOutcome(code: u8) observatory.EffectOutcome {
    return if (code == READ_ERR_BUSY or code == READ_ERR_UNAVAILABLE or code == READ_ERR_NOT_PERMITTED or code == READ_ERR_PATH_INVALID or code == READ_ERR_LIMIT_EXCEEDS_MAX) .refused else .runtime_error;
}

fn hostedFilesReadText(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr) callconv(.c) abi.HostFiles_read_textResult {
    const Result = abi.HostFiles_read_textResult;
    enforcePhase(.files_read_dir_read_text);
    var effect = EffectScope.begin("Files.ReadDir.read_text!", path_arg.asSlice().len);
    defer effect.end();
    defer root_arg.decref(roc_host);
    defer path_arg.decref(roc_host);

    const allocator = allocatorFromHost(roc_host);
    const external_started = observatoryDetailMeasurementStart();
    const bytes = switch (readBeneathWaiting(allocator, root_arg.asSlice(), path_arg.asSlice(), MAX_INLINE_READ_BYTES + 1)) {
        .failed => |code| {
            effect.setExternalElapsed(external_started);
            effect.setOutcome(filesOutcome(code));
            return abiTryErr(Result, filesReadTextError(code));
        },
        .bytes => |bytes| bytes,
    };
    effect.setExternalElapsed(external_started);
    defer allocator.free(bytes);

    const validation_started = observatoryDetailMeasurementStart();
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        effect.setValidationElapsed(validation_started);
        effect.setOutcome(.runtime_error);
        return abiTryErr(Result, filesReadTextError(READ_ERR_NOT_UTF8));
    }
    effect.setValidationElapsed(validation_started);
    effect.addCopiedBytes(bytes.len);
    effect.noteResult("result", bytes);
    const conversion_started = observatoryDetailMeasurementStart();
    const contents = abi.RocStr.fromSlice(bytes, roc_host);
    effect.setConversionElapsed(conversion_started);
    return abiTryOk(Result, contents);
}

fn exportedFilesReadText(root_arg: abi.RocStr, path_arg: abi.RocStr) callconv(.c) abi.HostFiles_read_textResult {
    return hostedFilesReadText(activeHost(), root_arg, path_arg);
}

/// `Files.ReadDir.read_bytes!`: read a bounded file without copying its payload.
///
/// The buffer the read filled is the buffer Roc gets: it moves into the typed
/// byte-list heap and out again as an owning seamless `List(U8)`, so a 16 MiB
/// file costs one allocation and no copy. A delivery slot is reserved before
/// any I/O starts, so a full heap answers `Busy` rather than reading a file and
/// discarding it.
/// Name a read code in `read_bytes!`'s vocabulary.
fn filesReadBytesError(code: u8, max_bytes: u64) abi.HostFiles_read_bytesErr {
    const Err = abi.HostFiles_read_bytesErr;
    return switch (code) {
        READ_ERR_NOT_FOUND => abiUnion(Err, .NotFound),
        READ_ERR_BUSY => abiUnion(Err, .Busy),
        READ_ERR_UNAVAILABLE => abiUnion(Err, .Unavailable),
        READ_ERR_TOO_LARGE => abiUnion(Err, .TooLarge),
        READ_ERR_LIMIT_EXCEEDS_MAX => abiUnionPayload(Err, .LimitExceedsMax, "limit_exceeds_max", abi.HostFiles_read_bytesErrLimitExceedsMax{
            .requested = max_bytes,
            .max = MAX_FILE_READ_BYTES,
        }),
        READ_ERR_NOT_PERMITTED => abiUnion(Err, .PermissionDenied),
        READ_ERR_PATH_INVALID => abiUnion(Err, .PathInvalid),
        else => abiUnion(Err, .ReadFailed),
    };
}

fn hostedFilesReadBytes(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr, max_bytes: u64) callconv(.c) abi.HostFiles_read_bytesResult {
    const Result = abi.HostFiles_read_bytesResult;
    enforcePhase(.files_read_bytes);
    var effect = EffectScope.begin("Files.ReadDir.read_bytes!", path_arg.asSlice().len);
    defer effect.end();
    defer root_arg.decref(roc_host);
    defer path_arg.decref(roc_host);
    const result = readByteListWaiting(roc_host, root_arg.asSlice(), path_arg.asSlice(), .{ .read = max_bytes });
    if (result.err != 0) {
        effect.setOutcome(filesOutcome(result.err));
        return abiTryErr(Result, filesReadBytesError(result.err, max_bytes));
    }
    effect.addOwnershipTransferBytes(result.bytes.items().len);
    effect.noteResult("result", result.bytes.items());
    return abiTryOk(Result, result.bytes);
}

fn exportedFilesReadBytes(root_arg: abi.RocStr, path_arg: abi.RocStr, max_bytes: u64) callconv(.c) abi.HostFiles_read_bytesResult {
    return hostedFilesReadBytes(activeHost(), root_arg, path_arg, max_bytes);
}

/// `Files.ReadDir.list!`: one directory's typed entries.
/// Name a read code in `list!`'s vocabulary.
///
/// A listing is the only one of the three that can be refused for not being a
/// directory, which is why it does not share `read_bytes!`'s union.
fn filesListError(code: u8) abi.HostFiles_listErr {
    return switch (code) {
        READ_ERR_NOT_FOUND => .not_found,
        READ_ERR_BUSY => .busy,
        READ_ERR_UNAVAILABLE => .unavailable,
        READ_ERR_TOO_LARGE => .too_large,
        READ_ERR_NOT_A_DIRECTORY => .not_adirectory,
        READ_ERR_NOT_PERMITTED => .permission_denied,
        READ_ERR_PATH_INVALID => .path_invalid,
        else => .read_failed,
    };
}

const FilesEntry = abi.HostFiles_listOk;
const FilesEntryList = abi.RocListWith(FilesEntry, true);
const FilesEntryKind = @FieldType(FilesEntry, "kind");

fn fileEntryKind(kind: directory_cursor.EntryKind) FilesEntryKind {
    return switch (kind) {
        .file => .file,
        .directory => .dir,
        .other => .other,
    };
}

// The worker and cursor keep their own packed bytes within their existing
// limits. Only valid typed entries allocated on the frame thread reach Roc.
const ListingIterator = struct {
    remaining: []const u8,

    fn next(self: *ListingIterator) error{ InvalidName, MalformedListing }!?struct { kind: FilesEntryKind, name: []const u8 } {
        if (self.remaining.len == 0) return null;
        const kind = std.enums.fromInt(directory_cursor.EntryKind, self.remaining[0]) orelse return error.MalformedListing;
        const rest = self.remaining[1..];
        const end = std.mem.indexOfScalar(u8, rest, 0) orelse return error.MalformedListing;
        if (end == 0) return error.MalformedListing;
        const name = rest[0..end];
        if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidName;
        self.remaining = rest[end + 1 ..];
        return .{ .kind = fileEntryKind(kind), .name = name };
    }
};

fn filesEntriesFromBytes(roc_host: *RocHost, packed_bytes: []const u8) !FilesEntryList {
    var iterator = ListingIterator{ .remaining = packed_bytes };
    var count: usize = 0;
    while (try iterator.next() != null) count += 1;
    if (count == 0) return .empty();

    const entries = FilesEntryList.allocate(count, roc_host);
    iterator = .{ .remaining = packed_bytes };
    for (entries.elements_ptr.?[0..count]) |*entry| {
        const next = (iterator.next() catch unreachable).?;
        entry.* = .{ .kind = next.kind, .name = abi.RocStr.fromSlice(next.name, roc_host) };
    }
    return entries;
}

test "typed listings preserve kinds and UTF-8 names and refuse malformed entries" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const entries = try filesEntriesFromBytes(&roc_host, "\x01file.txt\x00\x02dir-€\x00\x03other-with-a-name-long-enough-to-own-storage\x00");
    defer entries.deinit(&roc_host);
    try std.testing.expectEqual(@as(usize, 3), entries.len());
    try std.testing.expectEqual(.file, entries.items()[0].kind);
    try std.testing.expectEqualStrings("file.txt", entries.items()[0].name.asSlice());
    try std.testing.expectEqual(.dir, entries.items()[1].kind);
    try std.testing.expectEqualStrings("dir-€", entries.items()[1].name.asSlice());
    try std.testing.expectEqual(.other, entries.items()[2].kind);
    try std.testing.expectError(error.InvalidName, filesEntriesFromBytes(&roc_host, "\x01\xff\x00"));
    try std.testing.expectError(error.MalformedListing, filesEntriesFromBytes(&roc_host, "\x09unknown\x00"));
    try std.testing.expectError(error.MalformedListing, filesEntriesFromBytes(&roc_host, "\x01truncated"));
}

fn hostedFilesList(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr) callconv(.c) abi.HostFiles_listResult {
    const Result = abi.HostFiles_listResult;
    enforcePhase(.files_read_dir_list);
    var effect = EffectScope.begin("Files.ReadDir.list!", path_arg.asSlice().len);
    defer effect.end();
    defer root_arg.decref(roc_host);
    defer path_arg.decref(roc_host);
    const result = readByteListWaiting(roc_host, root_arg.asSlice(), path_arg.asSlice(), .list);
    if (result.err != 0) {
        effect.setOutcome(filesOutcome(result.err));
        return abiTryErr(Result, filesListError(result.err));
    }
    defer result.bytes.decref(roc_host);
    const entries = filesEntriesFromBytes(roc_host, result.bytes.items()) catch |err| {
        effect.setOutcome(.runtime_error);
        return abiTryErr(Result, @as(abi.HostFiles_listErr, switch (err) {
            error.InvalidName => .invalid_name,
            error.MalformedListing => .read_failed,
        }));
    };
    return abiTryOk(Result, entries);
}

fn exportedFilesList(root_arg: abi.RocStr, path_arg: abi.RocStr) callconv(.c) abi.HostFiles_listResult {
    return hostedFilesList(activeHost(), root_arg, path_arg);
}

/// A cursor effect may run inline during startup if there is no runtime.
/// A task never does filesystem work inline.
fn runDirectoryWork(
    comptime label: []const u8,
    comptime work: anytype,
    args: anytype,
) error{ Busy, Unavailable }!@typeInfo(@TypeOf(work)).@"fn".return_type.? {
    const in_task = active_phase == .task;
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark(label, 0);
    defer AppTasks.observeResume(park, label);
    const rt = AppTasks.currentRuntime() orelse {
        if (in_task) return error.Unavailable;
        return @call(.auto, work, args);
    };
    var blocking = rt.spawnBlocking(work, args) catch |err| return switch (err) {
        error.RuntimeShutdown => error.Unavailable,
        else => error.Busy,
    };
    return blocking.join();
}

const DirectoryCursorOpen = union(enum) {
    cursor: directory_cursor.Cursor,
    failed: abi.HostFiles_open_cursorErr,
};

fn openDirectoryCursorBlocking(allocator: std.mem.Allocator, root: []const u8, path: []const u8) DirectoryCursorOpen {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const cursor = directory_cursor.Cursor.open(threaded.io(), root, path) catch |err| return .{
        .failed = switch (err) {
            error.Canceled => .unavailable,
            else => switch (beneathErrorCode(err, listErrorCode)) {
                READ_ERR_NOT_FOUND => .not_found,
                READ_ERR_NOT_A_DIRECTORY => .not_adirectory,
                READ_ERR_NOT_PERMITTED => .permission_denied,
                READ_ERR_PATH_INVALID => .path_invalid,
                else => .read_failed,
            },
        },
    };
    return .{ .cursor = cursor };
}

fn openDirectoryCursor(
    allocator: std.mem.Allocator,
    root: []const u8,
    path: []const u8,
) abi.HostFiles_open_cursorResult {
    const Result = abi.HostFiles_open_cursorResult;
    // A cursor owns one descriptor. Reserve its slot before opening the path
    // and keep that slot charged until the last alias is dropped and retired.
    if (directory_cursor_heap.active() + directory_cursor_openings >= MAX_DIRECTORY_CURSORS) {
        return abiTryErr(Result, abi.HostFiles_open_cursorErr.busy);
    }
    directory_cursor_openings += 1;
    defer directory_cursor_openings -= 1;

    // A native worker may use these bytes after the frame resumes. Copy the
    // exact caller-provided path lengths, and retain them only while waiting.
    const owned_root = allocator.dupe(u8, root) catch return abiTryErr(Result, abi.HostFiles_open_cursorErr.busy);
    defer allocator.free(owned_root);
    const owned_path = allocator.dupe(u8, path) catch return abiTryErr(Result, abi.HostFiles_open_cursorErr.busy);
    defer allocator.free(owned_path);

    const opened = runDirectoryWork("open directory cursor", openDirectoryCursorBlocking, .{ allocator, owned_root, owned_path }) catch |err| {
        return abiTryErr(Result, @as(abi.HostFiles_open_cursorErr, switch (err) {
            error.Busy => .busy,
            error.Unavailable => .unavailable,
        }));
    };
    switch (opened) {
        .failed => |err| return abiTryErr(Result, err),
        .cursor => |opened_cursor| {
            const handle = directory_cursor_heap.insert(0, .{ .cursor = opened_cursor }) orelse {
                var cursor = opened_cursor;
                cursor.close(mainThreadIo());
                return abiTryErr(Result, abi.HostFiles_open_cursorErr.busy);
            };
            return abiTryOk(Result, handle);
        },
    }
}

fn hostedFilesOpenCursor(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr) abi.HostFiles_open_cursorResult {
    var effect = EffectScope.begin("Files.ReadDir.open_cursor!", path_arg.asSlice().len);
    defer effect.end();
    defer root_arg.decref(roc_host);
    defer path_arg.decref(roc_host);

    const result = openDirectoryCursor(allocatorFromHost(roc_host), root_arg.asSlice(), path_arg.asSlice());
    if (result.tag == .Err) effect.setOutcome(switch (result.payload_err()) {
        .busy, .unavailable, .path_invalid, .permission_denied => .refused,
        else => .runtime_error,
    });
    return result;
}

fn nextDirectoryCursorBlocking(allocator: std.mem.Allocator, resource: *DirectoryCursorResource) directory_cursor.Next {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    return resource.cursor.next(threaded.io(), &resource.batch);
}

fn exportedFilesCursorNext(handle: *u64) callconv(.c) abi.HostFiles_cursor_nextResult {
    const operation: PhaseOperation = .files_directory_cursor_next;
    const Result = abi.HostFiles_cursor_nextResult;
    const Err = abi.HostFiles_cursor_nextErr;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    var effect = EffectScope.begin(name, 0);
    defer effect.end();
    const host = activeHost();
    defer releaseResourceBox(host, handle);

    const resource = directory_cursor_heap.get(handle.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, Err.permission_denied);
    };
    if (resource.busy) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, Err.busy);
    }
    resource.busy = true;
    defer resource.busy = false;

    const outcome = resource.cursor.terminalResult() orelse runDirectoryWork(
        "next directory batch",
        nextDirectoryCursorBlocking,
        .{ allocatorFromHost(host), resource },
    ) catch |err| {
        effect.setOutcome(.refused);
        return abiTryErr(Result, @as(Err, switch (err) {
            error.Busy => .busy,
            error.Unavailable => .unavailable,
        }));
    };
    switch (outcome) {
        .entries => |used| {
            const entries = filesEntriesFromBytes(host, resource.batch[0..used]) catch |err| {
                effect.setOutcome(.runtime_error);
                return abiTryErr(Result, @as(Err, switch (err) {
                    error.InvalidName => .invalid_name,
                    error.MalformedListing => .read_failed,
                }));
            };
            effect.addCopiedBytes(used);
            return abiTryOk(Result, abiUnionPayload(abi.HostFiles_cursor_nextOk, .Batch, "batch", entries));
        },
        .end => return abiTryOk(Result, abiUnion(abi.HostFiles_cursor_nextOk, .End)),
        .invalid_name, .read_failed => {
            effect.setOutcome(.runtime_error);
            return abiTryErr(Result, if (outcome == .invalid_name) Err.invalid_name else Err.read_failed);
        },
        .unavailable => {
            effect.setOutcome(.refused);
            return abiTryErr(Result, Err.unavailable);
        },
    }
}

/// Name a failed stat in the app's vocabulary.
///
/// A stat can be refused for a reason a read cannot: a directory on the way to
/// the path may be one this process may not look inside, which is a permission
/// the app can ask the user about rather than a path it should fix.
fn statErrorCode(err: anyerror) u8 {
    return switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName, error.NameTooLong => READ_ERR_NOT_FOUND,
        error.AccessDenied, error.PermissionDenied => WRITE_ERR_ACCESS_REFUSED,
        error.Canceled => READ_ERR_UNAVAILABLE,
        else => READ_ERR_FAILED,
    };
}

/// A stat beneath a handle describes a link as Other without following it.
fn statEntryKind(kind: std.Io.File.Kind) FilesEntryKind {
    return fileEntryKind(directory_cursor.entryKind(kind));
}

/// A finished stat, before it is named in the app's vocabulary. `found` is
/// meaningful only when `err` is zero.
const StatOutcome = struct {
    err: u8,
    found: abi.HostFiles_statOk,
};

fn statFailure(code: u8) StatOutcome {
    return .{ .err = code, .found = std.mem.zeroes(abi.HostFiles_statOk) };
}

fn statOutcome(stat: std.Io.File.Stat) StatOutcome {
    const modified = timestampFromNanos(stat.mtime.nanoseconds);
    return .{
        .err = 0,
        .found = .{
            .kind = statEntryKind(stat.kind),
            .size_bytes = stat.size,
            .modified_seconds = modified.seconds,
            .modified_nanosecond = modified.nanosecond,
        },
    };
}

/// Name a stat code in `stat!`'s vocabulary.
fn filesMetadataError(code: u8) abi.HostFiles_statErr {
    return switch (code) {
        READ_ERR_NOT_FOUND => .not_found,
        READ_ERR_UNAVAILABLE => .unavailable,
        WRITE_ERR_ACCESS_REFUSED => .access_refused,
        READ_ERR_NOT_PERMITTED => .permission_denied,
        READ_ERR_PATH_INVALID => .path_invalid,
        else => .read_failed,
    };
}

/// `Files.ReadDir.stat!`: what one path is, how big it is, and when it changed.
fn hostedFilesMetadata(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr) callconv(.c) abi.HostFiles_statResult {
    const Result = abi.HostFiles_statResult;
    enforcePhase(.files_read_dir_stat);
    var effect = EffectScope.begin("Files.ReadDir.stat!", path_arg.asSlice().len);
    defer effect.end();
    defer root_arg.decref(roc_host);
    defer path_arg.decref(roc_host);
    const result = runBeneath("stat", statBeneathBlocking, .{ allocatorFromHost(roc_host), root_arg.asSlice(), path_arg.asSlice() });
    if (result.err != 0) {
        effect.setOutcome(filesOutcome(result.err));
        return abiTryErr(Result, filesMetadataError(result.err));
    }
    return abiTryOk(Result, result.found);
}

fn exportedFilesMetadata(root_arg: abi.RocStr, path_arg: abi.RocStr) callconv(.c) abi.HostFiles_statResult {
    return hostedFilesMetadata(activeHost(), root_arg, path_arg);
}

/// Replace a whole file beneath a root, parked rather than blocking. Missing
/// parent directories are created; an existing link at the path is refused.
fn writeFileWaiting(root: []const u8, path: []const u8, bytes: []const u8) u8 {
    return runBeneath("write", writeBeneathBlocking, .{ allocatorFromHost(activeHost()), root, path, bytes });
}

/// `Files.Dir.write_text!`: replace a file's contents with a UTF-8 string.
fn hostedFilesWriteTextCode(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr, contents_arg: abi.RocStr) u8 {
    enforcePhase(.files_dir_write_text);
    var effect = EffectScope.begin("Files.Dir.write_text!", path_arg.asSlice().len +| contents_arg.asSlice().len);
    defer effect.end();
    defer root_arg.decref(roc_host);
    defer path_arg.decref(roc_host);
    defer contents_arg.decref(roc_host);
    const result = writeFileWaiting(root_arg.asSlice(), path_arg.asSlice(), contents_arg.asSlice());
    if (result != 0) effect.setOutcome(filesOutcome(result));
    return result;
}

/// Name a write code in `Files`' vocabulary.
///
/// A write fails for reasons a read cannot, so it has a union of its own; the
/// codes it shares with a read are the same numbers, which is why they are
/// read out of the same table.
fn filesWriteResult(code: u8) abi.HostFiles_write_textResult {
    const Result = abi.HostFiles_write_textResult;
    const Union = abi.HostFiles_write_textErr;
    return switch (code) {
        0 => abiTryEmptyOk(Result),
        READ_ERR_NOT_FOUND => abiTryErr(Result, Union.not_found),
        READ_ERR_UNAVAILABLE => abiTryErr(Result, Union.unavailable),
        WRITE_ERR_ACCESS_REFUSED => abiTryErr(Result, Union.access_refused),
        WRITE_ERR_NO_SPACE => abiTryErr(Result, Union.no_space),
        READ_ERR_NOT_PERMITTED => abiTryErr(Result, Union.permission_denied),
        READ_ERR_PATH_INVALID => abiTryErr(Result, Union.path_invalid),
        else => abiTryErr(Result, Union.write_failed),
    };
}

fn hostedFilesWriteText(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr, contents_arg: abi.RocStr) callconv(.c) abi.HostFiles_write_textResult {
    return filesWriteResult(hostedFilesWriteTextCode(roc_host, root_arg, path_arg, contents_arg));
}

fn hostedFilesWriteBytes(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr, bytes_arg: abi.RocListWith(u8, false)) callconv(.c) abi.HostFiles_write_bytesResult {
    return filesWriteResult(hostedFilesWriteBytesCode(roc_host, root_arg, path_arg, bytes_arg));
}

fn exportedFilesWriteText(root_arg: abi.RocStr, path_arg: abi.RocStr, contents_arg: abi.RocStr) callconv(.c) abi.HostFiles_write_textResult {
    return hostedFilesWriteText(activeHost(), root_arg, path_arg, contents_arg);
}

/// `Files.Dir.write_bytes!`: replace a file's contents with the app's bytes.
fn hostedFilesWriteBytesCode(roc_host: *RocHost, root_arg: abi.RocStr, path_arg: abi.RocStr, bytes_arg: abi.RocListWith(u8, false)) u8 {
    enforcePhase(.files_dir_write_bytes);
    var effect = EffectScope.begin("Files.Dir.write_bytes!", path_arg.asSlice().len +| bytes_arg.items().len);
    defer effect.end();
    defer root_arg.decref(roc_host);
    defer path_arg.decref(roc_host);
    defer bytes_arg.decref(roc_host);
    const result = writeFileWaiting(root_arg.asSlice(), path_arg.asSlice(), bytes_arg.items());
    if (result != 0) effect.setOutcome(filesOutcome(result));
    return result;
}

fn exportedFilesWriteBytes(root_arg: abi.RocStr, path_arg: abi.RocStr, bytes_arg: abi.RocListWith(u8, false)) callconv(.c) abi.HostFiles_write_bytesResult {
    return hostedFilesWriteBytes(activeHost(), root_arg, path_arg, bytes_arg);
}

/// `Host.app_report_error!`: the platform adapter reporting that a callback
/// returned an error other than `Exit`, just before the app stops.
///
/// Printed straight to standard error rather than through the queued writer:
/// the app is about to end, and this is the one line that says why.
fn hostedAppReportError(line: abi.RocStr) callconv(.c) void {
    defer line.decref(activeHost());
    std.debug.print("{s}", .{line.asSlice()});
}

/// Where a directory handle may start, as `Files` asks for it.
const FilesRoot = @FieldType(abi.HostFiles_open_rootArg1, "root");

/// The effect name an open reports under, in the app's vocabulary.
fn filesRootOperation(root: *const FilesRoot, writable: bool) PhaseOperation {
    return switch (root.tag) {
        .AppData => .files_access_open_app_data,
        .AppConfig => .files_access_open_app_config,
        .AppCache => .files_access_open_app_cache,
        .BesideExecutable => .files_access_open_beside_executable,
        .WorkingDirectory => if (writable) .files_access_open_working_directory else .files_access_open_working_directory_read,
        .Declared => if (writable) .files_access_open_dir else .files_access_open_dir_read,
    };
}

/// A root resolved on a worker: the canonical absolute path, or why not.
const RootResolution = union(enum) { path: [:0]u8, failed: abi.HostFiles_open_rootErr };

/// The app's private storage kinds, which differ only in their base directory.
const AppStorage = enum { data, config, cache };

/// The per-user directory an app's private storage lives under, following each
/// system's convention: the XDG base directories, `~/Library` on macOS, and
/// `%APPDATA%` and `%LOCALAPPDATA%` on Windows. Owned by `allocator`.
fn appStorageBase(allocator: std.mem.Allocator, kind: AppStorage) ![]u8 {
    switch (builtin.os.tag) {
        .windows => {
            const variable = if (kind == .cache) "LOCALAPPDATA" else "APPDATA";
            return allocator.dupe(u8, hostGetEnv(variable) orelse return error.FileNotFound);
        },
        .macos => {
            const home = hostGetEnv("HOME") orelse return error.FileNotFound;
            const suffix = if (kind == .cache) "Library/Caches" else "Library/Application Support";
            return std.fs.path.join(allocator, &.{ home, suffix });
        },
        else => {
            const xdg = switch (kind) {
                .data => "XDG_DATA_HOME",
                .config => "XDG_CONFIG_HOME",
                .cache => "XDG_CACHE_HOME",
            };
            // The XDG specification ignores a relative value.
            if (hostGetEnv(xdg)) |value| if (std.fs.path.isAbsolute(value)) return allocator.dupe(u8, value);
            const home = hostGetEnv("HOME") orelse return error.FileNotFound;
            const suffix = switch (kind) {
                .data => ".local/share",
                .config => ".config",
                .cache => ".cache",
            };
            return std.fs.path.join(allocator, &.{ home, suffix });
        },
    }
}

fn openRootErrorCode(err: anyerror) abi.HostFiles_open_rootErr {
    return switch (err) {
        error.FileNotFound => .not_found,
        error.NotDir => .not_adirectory,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => .access_refused,
        error.Canceled => .unavailable,
        else => .open_failed,
    };
}

/// What a root names before it is canonicalized, and whether it may be made.
const RootRequest = struct {
    kind: enum { beside_executable, working_directory, declared, app_storage },
    storage: AppStorage = .data,
    /// The declared path, or the app id for private storage.
    text: []const u8 = "",
    create: bool = false,
    /// For a declared path, the directories whose declarations admit it,
    /// copied from the policy on the frame thread. The path is opened beneath
    /// one of them without following a link, because coverage was decided
    /// from the text alone. Unused when `FilesAny` admits the path.
    covers: [permissions.capacity][]const u8 = undefined,
    cover_count: usize = 0,
    confined: bool = false,
};

fn resolveRootBlocking(allocator: std.mem.Allocator, request: RootRequest) RootResolution {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const named = switch (request.kind) {
        .beside_executable => std.process.executableDirPathAlloc(io, allocator),
        .working_directory => std.process.currentPathAlloc(io, allocator),
        .declared => if (std.fs.path.isAbsolute(request.text))
            allocator.dupe(u8, request.text)
        else blk: {
            const cwd = std.process.currentPathAlloc(io, allocator) catch |err| break :blk err;
            defer allocator.free(cwd);
            break :blk std.fs.path.join(allocator, &.{ cwd, request.text });
        },
        .app_storage => blk: {
            const base = appStorageBase(allocator, request.storage) catch |err| break :blk err;
            defer allocator.free(base);
            break :blk std.fs.path.join(allocator, &.{ base, request.text });
        },
    } catch |err| return .{ .failed = openRootErrorCode(err) };
    defer allocator.free(named);
    if (request.kind == .declared and request.confined) return resolveDeclaredBlocking(io, allocator, &request);
    if (request.create) std.Io.Dir.cwd().createDirPath(io, named) catch |err| return .{ .failed = openRootErrorCode(err) };
    // Canonical, so a handle's root does not change meaning if the working
    // directory does, and so a directory is what it names.
    const canonical = std.Io.Dir.realPathFileAbsoluteAlloc(io, named, allocator) catch |err|
        return .{ .failed = openRootErrorCode(err) };
    var dir = std.Io.Dir.openDirAbsolute(io, canonical, .{}) catch |err| {
        allocator.free(canonical);
        return .{ .failed = openRootErrorCode(err) };
    };
    dir.close(io);
    return .{ .path = canonical };
}

/// Open a declared path beneath a directory whose declaration admits it: the
/// declared directory is canonicalized as named, and the rest of the path is
/// walked beneath it without following a link, creating directories only
/// there. A link on the way is `PathInvalid`, so a link inside a declared
/// directory cannot root a handle outside it.
fn resolveDeclaredBlocking(io: std.Io, allocator: std.mem.Allocator, request: *const RootRequest) RootResolution {
    var failure: ?abi.HostFiles_open_rootErr = null;
    for (request.covers[0..request.cover_count]) |root_text| {
        const resolution = resolveBeneathCover(io, allocator, request, root_text) catch |err| {
            if (failure == null) failure = switch (err) {
                error.PathInvalid => .path_invalid,
                else => openRootErrorCode(err),
            };
            continue;
        };
        return .{ .path = resolution };
    }
    return .{ .failed = failure orelse .permission_denied };
}

fn resolveBeneathCover(io: std.Io, allocator: std.mem.Allocator, request: *const RootRequest, root_text: []const u8) ![:0]u8 {
    const named_root = if (root_text.len == 0)
        try std.process.currentPathAlloc(io, allocator)
    else if (std.fs.path.isAbsolute(root_text))
        try allocator.dupe(u8, root_text)
    else blk: {
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        break :blk try std.fs.path.join(allocator, &.{ cwd, root_text });
    };
    defer allocator.free(named_root);
    if (request.create) try std.Io.Dir.cwd().createDirPath(io, named_root);
    const canonical_root = try std.Io.Dir.realPathFileAbsoluteAlloc(io, named_root, allocator);
    defer allocator.free(canonical_root);
    const rest = try permissions.remainderBeneath(allocator, root_text, request.text);
    defer allocator.free(rest);
    var root_dir = try std.Io.Dir.openDirAbsolute(io, canonical_root, .{});
    defer root_dir.close(io);
    var dir = try confined_path.openDir(io, root_dir, rest, .{ .create = request.create });
    dir.close(io);
    return if (rest.len == 0)
        allocator.dupeSentinel(u8, canonical_root, 0)
    else
        std.fs.path.joinZ(allocator, &.{ canonical_root, rest });
}

/// What a root names, read from the transported root in place: a declared
/// path short enough to live inside its `RocStr` is only valid where the root
/// itself is, so the slice must not come from a `payload_*()` copy.
fn filesRootRequest(root: *const FilesRoot, writable: bool) RootRequest {
    return switch (root.tag) {
        .BesideExecutable => .{ .kind = .beside_executable },
        .WorkingDirectory => .{ .kind = .working_directory },
        .Declared => blk: {
            var request: RootRequest = .{ .kind = .declared, .text = payloadIn(abi.RocStr, root).asSlice(), .create = writable };
            if (active_policy.coveringRoots(request.text, writable, &request.covers)) |covers| {
                request.cover_count = covers.len;
                request.confined = true;
            }
            break :blk request;
        },
        .AppData, .AppConfig, .AppCache => .{
            .kind = .app_storage,
            .storage = switch (root.tag) {
                .AppConfig => .config,
                .AppCache => .cache,
                else => .data,
            },
            .text = active_policy.appId() orelse unreachable,
            .create = true,
        },
    };
}

/// `Files.Access` roots: resolve where a handle starts. The capability
/// boundary has already checked the declaration; this names the directory,
/// creates it when the handle may write and the directory is the app's own or
/// declared writable, and canonicalizes it.
fn hostedFilesOpenRoot(roc_host: *RocHost, root: FilesRoot, writable: bool) callconv(.c) abi.HostFiles_open_rootResult {
    const Result = abi.HostFiles_open_rootResult;
    const phase_operation = filesRootOperation(&root, writable);
    enforcePhase(phase_operation);
    const operation = effect_phase.ruleFor(phase_operation).name;
    var effect = EffectScope.begin(operation, 0);
    defer effect.end();
    defer root.decref(roc_host);

    const request = filesRootRequest(&root, writable);
    const allocator = allocatorFromHost(roc_host);
    switch (runBeneath("open root", resolveRootBlocking, .{ allocator, request })) {
        .failed => |code| {
            effect.setOutcome(.runtime_error);
            return abiTryErr(Result, code);
        },
        .path => |path| {
            defer allocator.free(path);
            return abiTryOk(Result, abi.RocStr.fromSlice(path, roc_host));
        },
    }
}

/// Where a designated path came from, as `Files` sends it.
const FilesDesignation = @FieldType(abi.HostFiles_designateArgs, "arg1");

fn designationOperation(source: *const FilesDesignation) PhaseOperation {
    return switch (source.tag) {
        .Drop => .files_access_accept_drop,
        .Arg => .files_access_accept_arg,
    };
}

/// The path a designation carries, read in place for the reason
/// `filesRootRequest` gives.
fn designatedText(source: *const FilesDesignation) []const u8 {
    return payloadIn(abi.RocStr, source).asSlice();
}

/// Whether `arg` is byte-identical to an argument the app was launched with.
/// `argv[0]`, the program itself, is not something the operator designated.
fn isLaunchArgument(arg: []const u8) bool {
    if (active_app_args.len < 2) return false;
    for (active_app_args[1..]) |candidate| {
        if (std.mem.eql(u8, std.mem.span(candidate), arg)) return true;
    }
    return false;
}

/// `Files.Access.accept_drop!` and `from_arg!`: turn a designated path into
/// the parts of a `Files.Designated`.
///
/// Nothing is opened. A drop is admitted only if the host delivered that exact
/// path this cycle, and an argument only if it is byte-identical to one the app
/// was launched with; anything else is refused. A relative argument is
/// resolved against the working directory, so the handle does not change
/// meaning if a later effect changes what the working directory is.
fn hostedFilesDesignate(roc_host: *RocHost, source: FilesDesignation) callconv(.c) abi.HostFiles_designateResult {
    const Result = abi.HostFiles_designateResult;
    const phase_operation = designationOperation(&source);
    enforcePhase(phase_operation);
    const operation = effect_phase.ruleFor(phase_operation).name;
    var effect = EffectScope.begin(operation, 0);
    defer effect.end();
    defer source.decref(roc_host);

    const allocator = allocatorFromHost(roc_host);
    var owned: ?[]u8 = null;
    defer if (owned) |bytes| allocator.free(bytes);
    const path: []const u8 = switch (source.tag) {
        .Drop => blk: {
            const dropped = designatedText(&source);
            if (!std.fs.path.isAbsolute(dropped) or !current_drops.contains(dropped)) break :blk "";
            break :blk dropped;
        },
        .Arg => blk: {
            const arg = designatedText(&source);
            if (arg.len == 0 or !isLaunchArgument(arg)) break :blk "";
            if (std.fs.path.isAbsolute(arg)) break :blk arg;
            const cwd = std.process.currentPathAlloc(mainThreadIo(), allocator) catch break :blk "";
            defer allocator.free(cwd);
            owned = std.fs.path.join(allocator, &.{ cwd, arg }) catch break :blk "";
            break :blk owned.?;
        },
    };
    if (path.len == 0) {
        effect.setOutcome(.refused);
        return permissionDenied(Result);
    }
    const parent = std.fs.path.dirname(path) orelse path;
    return abiTryOk(Result, abi.HostFiles_designateOk{
        .path = abi.RocStr.fromSlice(path, roc_host),
        .parent = abi.RocStr.fromSlice(parent, roc_host),
        .name = abi.RocStr.fromSlice(std.fs.path.basename(path), roc_host),
    });
}

/// Capability boundary for files_designate!. A designation needs no
/// declaration -- the user choosing the item is the grant -- so what is checked
/// here is only that the authority is this lifetime's; the hosted function
/// checks that the path was designated.
fn capsExportedFilesDesignate(authority: u64, source: FilesDesignation) callconv(.c) abi.HostFiles_designateResult {
    const phase_operation = designationOperation(&source);
    enforcePhase(phase_operation);
    const name = effect_phase.ruleFor(phase_operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostFiles_designateResult, name, .{source});
    return hostedFilesDesignate(activeHost(), source);
}

/// A designation as the platform would send it.
fn testDesignation(comptime tag: @FieldType(FilesDesignation, "tag"), text: []const u8, roc_host: *RocHost) FilesDesignation {
    var source = std.mem.zeroes(FilesDesignation);
    source.tag = tag;
    @as(*abi.RocStr, @ptrCast(@alignCast(&source.payload))).* = abi.RocStr.fromSlice(text, roc_host);
    return source;
}

test "a designation admits only what the user designated, and only while it is current" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const previous_host = active_roc_host;
    active_roc_host = &roc_host;
    defer active_roc_host = previous_host;
    const empty: permissions.Policy = .{};
    beginIoLifetime(&empty);
    defer endIoLifetime();
    const phase = PhaseScope.enter(.update);
    defer phase.leave();
    const live = active_io_authority;

    const previous_script = active_drop_script;
    defer active_drop_script = previous_script;
    defer current_drops.reset();
    active_drop_script = "3:/tmp/dropped/one-with-a-long-enough-name.png,3:/tmp/two.png,4:/tmp/later.png";

    // Cycle 3 delivers two drops; either can become a handle, and the handle
    // names the directory that holds it and its own name.
    const dropped = scriptedDropsSnapshot(&roc_host, 3);
    try std.testing.expectEqual(@as(usize, 2), dropped.files.len());
    dropped.files.deinit(&roc_host);
    const accepted = capsExportedFilesDesignate(live, testDesignation(.Drop, "/tmp/dropped/one-with-a-long-enough-name.png", &roc_host));
    try std.testing.expectEqual(abi.HostFiles_designateResultTag.Ok, accepted.tag);
    const item = accepted.payload_ok();
    try std.testing.expectEqualStrings("/tmp/dropped", item.parent.asSlice());
    try std.testing.expectEqualStrings("one-with-a-long-enough-name.png", item.name.asSlice());
    item.decref(&roc_host);

    // A path the host did not deliver is only a string.
    try expectPermissionDenied(capsExportedFilesDesignate(live, testDesignation(.Drop, "/home/made/up/and-long-enough-to-allocate.png", &roc_host)));

    // The next cycle replaces the drops, so the earlier one is no longer current.
    const next = scriptedDropsSnapshot(&roc_host, 4);
    next.files.deinit(&roc_host);
    try expectPermissionDenied(capsExportedFilesDesignate(live, testDesignation(.Drop, "/tmp/dropped/one-with-a-long-enough-name.png", &roc_host)));

    // An argument is designated by being on the command line, byte for byte;
    // the program name is not something the operator designated.
    var argv = [_][*:0]u8{ @constCast("the-program"), @constCast("data-file-named-on-the-command-line.csv") };
    const previous_args = active_app_args;
    active_app_args = &argv;
    defer active_app_args = previous_args;
    const from_arg = capsExportedFilesDesignate(live, testDesignation(.Arg, "data-file-named-on-the-command-line.csv", &roc_host));
    try std.testing.expectEqual(abi.HostFiles_designateResultTag.Ok, from_arg.tag);
    const arg_item = from_arg.payload_ok();
    try std.testing.expect(std.fs.path.isAbsolute(arg_item.path.asSlice()));
    try std.testing.expectEqualStrings("data-file-named-on-the-command-line.csv", arg_item.name.asSlice());
    arg_item.decref(&roc_host);
    try expectPermissionDenied(capsExportedFilesDesignate(live, testDesignation(.Arg, "the-program", &roc_host)));
    try expectPermissionDenied(capsExportedFilesDesignate(live, testDesignation(.Arg, "not-on-the-command-line-at-all.csv", &roc_host)));

    // A stub authority designates nothing.
    try expectPermissionDenied(capsExportedFilesDesignate(0, testDesignation(.Arg, "data-file-named-on-the-command-line.csv", &roc_host)));
}

test "runtime options accept a drop script" {
    var argv = [_][*:0]u8{ @constCast("viewer"), @constCast("--host-drops=2:/tmp/a.png,2:/tmp/b.png") };
    const options = try parseRuntimeOptions(std.testing.allocator, argv.len, &argv);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("2:/tmp/a.png,2:/tmp/b.png", options.drop_script.?);
    try std.testing.expectEqual(@as(usize, 1), options.app_args.len);
}

/// The last app-id requirement that stopped the app, recorded in tests.
var last_missing_app_id: ?[]const u8 = null;

/// Private storage is keyed by the app id, so opening it without one is a
/// programmer error fixed by one line of config.
fn requireAppId(operation: []const u8) bool {
    if (active_policy.appId() != null) return true;
    last_missing_app_id = operation;
    if (comptime builtin.is_test) return false;
    std.debug.panic("roc-ray: {s} was called, but this app has no app id to keep its private storage under. Set the app id to AppId(\"dev.example.my-app\") in its startup config.", .{operation});
}

/// Split a wall-clock reading into the normalized parts `Time.Timestamp` holds.
///
/// The seconds are floored rather than truncated, so the fractional part is
/// always the nanoseconds elapsed within the instant's own second on both
/// sides of the epoch. A reading a signed 64-bit count of seconds cannot hold
/// saturates: no real clock reaches it, and an app is better served by an
/// instant at the end of time than by a wrapped one in the middle of it.
fn timestampFromNanos(nanos: i128) abi.HostTime_nowRetRecord {
    const whole = @divFloor(nanos, std.time.ns_per_s);
    const seconds = std.math.cast(i64, whole) orelse {
        return .{
            .seconds = if (whole < 0) std.math.minInt(i64) else std.math.maxInt(i64),
            .nanosecond = 0,
        };
    };
    return .{ .seconds = seconds, .nanosecond = @intCast(nanos - whole * std.time.ns_per_s) };
}

/// `Time.now!`: what time it is in the world.
///
/// Reading the clock changes nothing and waits for nothing, but it is refused
/// during `render!` all the same. Wall time is not the timeline this platform
/// paces: an animation driven from it would ignore the fixed step a capture
/// records under, and `render!` is handed the model rather than an input, so
/// the instant a frame draws is one the model already decided on.
/// The reading itself is `Clock.real`, which is settable and can jump when the
/// administrator or NTP moves it. That is what a calendar is; the timeline
/// that only moves forward is `input.time`, and the two are deliberately
/// different values. Reading a clock does not block, so this takes no
/// `WaitScope` and needs none of the parking machinery a waiting effect has.
fn hostedTimeNow() callconv(.c) abi.HostTime_nowRetRecord {
    enforcePhase(.time_now);
    var effect = EffectScope.begin("Time.now!", 0);
    defer effect.end();
    // The clock is a value that differs between runs: record what the app saw.
    const unix_nanos = std.Io.Clock.real.now(waitingIo()).nanoseconds;
    effect.note(",\"unix_ns\":{d}", .{unix_nanos});
    return timestampFromNanos(unix_nanos);
}

const StdioStream = @FieldType(abi.HostStdio_write_textArg1, "stream");

/// Host queue for a hosted standard stream tag.
fn streamRing(stream: StdioStream) u8 {
    return switch (stream) {
        .stdout => stdio_effect.stdout_index,
        .stderr => stdio_effect.stderr_index,
    };
}

/// Copy one payload into a stream's queue. See `src/stdio_effect.zig`.
///
/// `head` and `tail` are one payload in that order, so a line reserves its
/// text and its newline together and nothing another write queues can land
/// between them. The copy happens here, on the frame thread, while the Roc
/// value is still alive; the caller releases it as this returns.
fn queueStreamWrite(stream: StdioStream, head: []const u8, tail: []const u8) u8 {
    return stdio_effect.write(streamRing(stream), head, tail);
}

/// Name a queued-write code in `Stdout`'s and `Stderr`'s vocabulary.
/// Zig 0.17.1 ReleaseFast on arm64 macOS can lose the result bytes when it
/// inlines this two-byte `Try` into an export with a permission-refusal path.
noinline fn stdioWriteResult(comptime Result: type, code: u8) Result {
    const Union = @typeInfo(@TypeOf(Result.payload_err)).@"fn".return_type.?;
    return switch (code) {
        stdio_effect.OK => abiTryEmptyOk(Result),
        stdio_effect.ERR_TOO_LARGE => abiTryErr(Result, abiUnion(Union, .too_large)),
        stdio_effect.ERR_BUFFER_FULL => abiTryErr(Result, abiUnion(Union, .buffer_full)),
        stdio_effect.ERR_UNAVAILABLE => abiTryErr(Result, abiUnion(Union, .unavailable)),
        else => @panic("invalid stdio queue result"),
    };
}

/// `Stdout.Writer.write!` and `Stderr.Writer.write!`: the app's string, with nothing added.
fn hostedStdioWriteTextCode(roc_host: *RocHost, stream: StdioStream, text_arg: abi.RocStr) u8 {
    const operation: PhaseOperation = if (stream == .stdout) .stdout_writer_write else .stderr_writer_write;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    var effect = EffectScope.begin(name, text_arg.asSlice().len);
    defer effect.end();
    defer text_arg.decref(roc_host);
    effect.noteText("text", text_arg.asSlice());
    const result = queueStreamWrite(stream, text_arg.asSlice(), &.{});
    if (result != 0) effect.setOutcome(.refused);
    return result;
}

/// `Stdout.Writer.line!` and `Stderr.Writer.line!`: the app's string and one newline.
///
/// The newline is the host's byte rather than a copy of the app's string with
/// one appended, so a line costs no allocation and is queued as one payload.
fn hostedStdioWriteLineCode(roc_host: *RocHost, stream: StdioStream, text_arg: abi.RocStr) u8 {
    const operation: PhaseOperation = if (stream == .stdout) .stdout_writer_line else .stderr_writer_line;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    var effect = EffectScope.begin(name, text_arg.asSlice().len);
    defer effect.end();
    defer text_arg.decref(roc_host);
    effect.noteText("text", text_arg.asSlice());
    const result = queueStreamWrite(stream, text_arg.asSlice(), "\n");
    if (result != 0) effect.setOutcome(.refused);
    return result;
}

/// `Stdout.Writer.write_bytes!` and `Stderr.Writer.write_bytes!`: bytes, passed through.
fn hostedStdioWriteBytesCode(roc_host: *RocHost, stream: StdioStream, bytes_arg: abi.RocListWith(u8, false)) u8 {
    const operation: PhaseOperation = if (stream == .stdout) .stdout_writer_write_bytes else .stderr_writer_write_bytes;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    var effect = EffectScope.begin(name, bytes_arg.items().len);
    defer effect.end();
    defer bytes_arg.decref(roc_host);
    const result = queueStreamWrite(stream, bytes_arg.items(), &.{});
    if (result != 0) effect.setOutcome(.refused);
    return result;
}

/// `Capture.Writer.screenshot!`: one PNG of the frame the caller is waiting on.
///
/// The readback has to happen on the frame thread inside the drawing scope, so
/// the effect registers the request, parks the task, and is woken by
/// `serviceCaptureRequests` with the pixels. Encoding a 1080p PNG is tens of
/// milliseconds, so it runs on zio's blocking pool -- which parks the task
/// again rather than stalling the frame, and never touches Roc.
///
/// A task is the only place this works: waiting for the end of a frame from
/// `init!` would wait for a frame the frame loop has not started yet. This is the frame-wait policy.
/// Name a capture code in one `Capture` effect's vocabulary.
///
/// The three writers share this because they share the code table; each
/// union names only the failures its own effect can reach, and an arm it has
/// no variant for is not compiled for it.
fn captureWriteResult(comptime Result: type, code: u8) Result {
    const Union = @typeInfo(@TypeOf(Result.payload_err)).@"fn".return_type.?;
    if (code == capture.err_none) return abiTryEmptyOk(Result);
    inline for (.{
        .{ "path_invalid", capture.err_path_invalid },
        .{ "path_escapes_output_dir", capture.err_path_escapes },
        .{ "already_pending", capture.err_already_recording },
        .{ "already_recording", capture.err_already_recording },
        .{ "unsupported_format", capture.err_unsupported_format },
        .{ "budget_exceeded", capture.err_budget_exceeded },
        .{ "out_of_memory", capture.err_out_of_memory },
        .{ "busy", capture.err_busy },
        .{ "unavailable", capture.err_unavailable },
        .{ "readback_failed", capture.err_readback_failed },
        .{ "target_unavailable", capture.err_target_unavailable },
    }) |named| {
        if (comptime abiVariantName(Union, named[0]) != null) {
            if (code == named[1]) return abiTryErr(Result, abiUnionNamed(Union, named[0]));
        }
    }
    return abiTryErr(Result, abiUnionNamed(Union, "write_failed"));
}

fn hostedCaptureScreenshot(roc_host: *RocHost, path_arg: abi.RocStr) callconv(.c) abi.HostCapture_screenshotResult {
    return captureWriteResult(abi.HostCapture_screenshotResult, hostedCaptureScreenshotCode(roc_host, path_arg));
}

fn hostedCaptureScreenshotTexture(roc_host: *RocHost, args: abi.HostCapture_screenshot_textureArg1) callconv(.c) abi.HostCapture_screenshot_textureResult {
    return captureWriteResult(abi.HostCapture_screenshot_textureResult, hostedCaptureScreenshotTextureCode(roc_host, args));
}

fn hostedCaptureStartRecording(roc_host: *RocHost, args: abi.HostCapture_start_recordingArg1) callconv(.c) abi.HostCapture_start_recordingResult {
    return captureStartResult(hostedCaptureStartRecordingCode(roc_host, args));
}

/// Convert the start outcome outside the recording and permission branches.
/// Zig 0.17.1 needs this same boundary for `stdioWriteResult`.
noinline fn captureStartResult(code: u8) abi.HostCapture_start_recordingResult {
    const Result = abi.HostCapture_start_recordingResult;
    if (code == capture.err_none) return abiTryEmptyOk(Result);
    return abiTryErr(Result, captureRecordingError(abi.HostCapture_start_recordingErr, code));
}

fn hostedCaptureScreenshotCode(roc_host: *RocHost, path_arg: abi.RocStr) u8 {
    enforcePhase(.capture_writer_screenshot);
    var effect = EffectScope.begin("Capture.Writer.screenshot!", path_arg.asSlice().len);
    defer effect.end();
    defer path_arg.decref(roc_host);
    const path = path_arg.asSlice();

    const validation = capture.validateRelativePath(path);
    if (validation != capture.err_none) return validation;

    // No framebuffer to read, so the request is answered without writing a
    // file of zeroes. Headless runs exist to produce identical output twice.
    if (headlessMode()) return capture.err_none;

    // No runtime at all: a unit test, or a runtime that would not start. The
    // phase guard has already refused every callback but a task, and under
    // `zig test` it only records the violation, so this second check is what
    // keeps a test from parking on a frame loop that is not running.
    const rt = AppTasks.currentRuntime() orelse return capture.err_unavailable;
    if (active_phase != .task) return capture.err_unavailable;

    if (screenshot_wait != null or capture_screenshot_pending) {
        return capture.err_already_recording;
    }
    if (!storeCapturePath(&capture_screenshot_path, &capture_screenshot_path_len, path)) {
        return capture.err_path_invalid;
    }

    var resolved_storage: [capture.path_capacity]u8 = undefined;
    const resolved = confineCapturePath(&resolved_storage, path) orelse
        return capture.err_write_failed;
    var resolved_copy: [capture.path_capacity]u8 = undefined;
    @memcpy(resolved_copy[0..resolved.len], resolved);

    var wait = ScreenshotWait{};
    screenshot_wait = &wait;
    capture_screenshot_pending = true;

    {
        const scope = WaitScope.enter();
        defer scope.leave();
        const park = AppTasks.observePark("screenshot", 0);
        defer AppTasks.observeResume(park, "screenshot");
        wait.ready.wait() catch {
            // Cancelled at shutdown before the frame ended. Nothing was
            // captured, so there is nothing to free.
            screenshot_wait = null;
            capture_screenshot_pending = false;
            return capture.err_unavailable;
        };
    }
    screenshot_wait = null;
    if (wait.err != capture.err_none) return wait.err;
    effect.setDrawMetrics(@as(u64, wait.width) *| wait.height, @intCast(wait.pixels.len));

    const allocator = allocatorFromHost(roc_host);
    defer allocator.free(wait.pixels);

    const scope = WaitScope.enter();
    defer scope.leave();
    var blocking = rt.spawnBlocking(encodeAndWritePng, .{
        allocator,
        wait.pixels,
        wait.width,
        wait.height,
        resolved_copy[0..resolved.len],
    }) catch return capture.err_out_of_memory;
    return blocking.join();
}

/// Encode RGBA pixels as a PNG and write the file. Runs on zio's blocking
/// pool: plain Zig values in, an error code out, and no Roc call anywhere.
fn encodeAndWritePng(
    allocator: std.mem.Allocator,
    pixels: []const u8,
    width: u32,
    height: u32,
    path: []const u8,
) u8 {
    const encoded = png.encodeRgba(allocator, pixels, width, height) catch |err| return switch (err) {
        error.OutOfMemory => capture.err_out_of_memory,
        else => capture.err_write_failed,
    };
    defer allocator.free(encoded);
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    return writeWholeFile(threaded.io(), path, encoded);
}

fn exportedCaptureScreenshot(path_arg: abi.RocStr) callconv(.c) abi.HostCapture_screenshotResult {
    return hostedCaptureScreenshot(activeHost(), path_arg);
}

/// `Capture.Writer.screenshot_texture!`: one PNG of what a render target holds.
///
/// Unlike a screenshot this waits for nothing on the frame loop. The readback
/// needs the graphics context, which lives on this thread, and Roc only ever
/// runs on this thread -- so the pixels are taken synchronously, here, from
/// whatever the last completed `render!` left in the target. Only the encode
/// and the write park, on zio's blocking pool, which is why `init!` is a legal
/// place to call this and is not for `Capture.Writer.screenshot!`.
fn hostedCaptureScreenshotTextureCode(roc_host: *RocHost, args: abi.HostCapture_screenshot_textureArg1) u8 {
    enforcePhase(.capture_writer_screenshot_texture);
    var effect = EffectScope.begin("Capture.Writer.screenshot_texture!", 0);
    defer effect.end();
    defer args.path.decref(roc_host);
    const path = args.path.asSlice();

    var pixels: []u8 = &.{};
    var width: u32 = 0;
    var height: u32 = 0;
    var reserved: u64 = 0;

    // Everything that touches the graphics context or the target's reference,
    // in one scope: the box is released here, before anything parks, because
    // nothing after this point needs the resource.
    const readback = readback: {
        defer releaseResourceBox(roc_host, args.target.handle);

        const validation = capture.validateRelativePath(path);
        if (validation != capture.err_none) break :readback validation;

        // Resolved before the headless answer, so a released or `stub` target
        // is reported the same way whether or not there is a window.
        const resource = render_texture_heap.get(args.target.handle.*) orelse
            break :readback capture.err_target_unavailable;

        // A headless render target has no pixels at all -- every draw into it
        // was a no-op -- so there is nothing to write. Answering `Ok` with no
        // file is what `Capture.Writer.screenshot!` does for the same reason, and it
        // keeps an exporting app runnable under `--host-headless`.
        const target = switch (resource.*) {
            .headless => break :readback capture.err_none,
            .native => |native| native,
        };
        if (headlessMode()) break :readback capture.err_none;

        // The target's own dimensions, not the ones the Roc value carries: the
        // readback is sized by what the GPU actually holds.
        const admitted = still_budget.admit(
            @intCast(@max(target.texture.width, 0)),
            @intCast(@max(target.texture.height, 0)),
            &reserved,
        );
        if (admitted != capture.err_none) break :readback admitted;

        const image = raylib.readRenderTexture(target) orelse {
            still_budget.release(reserved);
            break :readback capture.err_readback_failed;
        };
        defer image.deinit();

        // Copied out of raylib's allocation so the encode can happen off this
        // thread while raylib's buffer is freed on it.
        const source = image.pixels();
        const copy = allocatorFromHost(roc_host).alloc(u8, source.len) catch {
            still_budget.release(reserved);
            break :readback capture.err_out_of_memory;
        };
        @memcpy(copy, source);
        pixels = copy;
        width = image.width();
        height = image.height();
        break :readback capture.err_none;
    };
    if (readback != capture.err_none) return readback;
    // Headless, or a unit test with no graphics context: admitted, read
    // nothing, wrote nothing.
    if (pixels.len == 0) return capture.err_none;
    effect.setDrawMetrics(@as(u64, width) *| height, @intCast(pixels.len));

    const allocator = allocatorFromHost(roc_host);
    defer allocator.free(pixels);
    defer still_budget.release(reserved);

    var resolved_storage: [capture.path_capacity]u8 = undefined;
    const resolved = confineCapturePath(&resolved_storage, path) orelse
        return capture.err_write_failed;

    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("export", 0);
    defer AppTasks.observeResume(park, "export");
    // No runtime means `init!` on a host whose task runtime never started, so
    // the encode happens inline the way a file write does there.
    const rt = AppTasks.currentRuntime() orelse
        return encodeAndWritePng(allocator, pixels, width, height, resolved);
    var blocking = rt.spawnBlocking(encodeAndWritePng, .{
        allocator,
        pixels,
        width,
        height,
        resolved,
    }) catch return capture.err_out_of_memory;
    return blocking.join();
}

fn exportedCaptureScreenshotTexture(args: abi.HostCapture_screenshot_textureArg1) callconv(.c) abi.HostCapture_screenshot_textureResult {
    return hostedCaptureScreenshotTexture(activeHost(), args);
}

/// The framebuffer the host last presented, kept so a later `update!` has
/// defined pixels to read.
///
/// The back buffer is not it: `EndDrawing` swaps the buffers, and after the
/// swap what a readback would find is driver-dependent rather than the frame
/// the player is looking at. So the frame loop copies the frame out while it
/// still owns it, in the same hook that services a screenshot, and a `Screen`
/// readback slices this instead of touching the GPU.
///
/// The allocator travels with the buffer, exactly as `FileBytesResource`'s
/// does, because the buffer outlives the call that made it and is freed from a
/// frame hook with no host argument to ask.
const ScreenSnapshot = struct {
    allocator: ?std.mem.Allocator = null,
    pixels: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    /// What this snapshot reserved from `still_budget`, returned when it goes.
    reserved: u64 = 0,
    /// The preceding presentation's result when it could not supply pixels.
    failure: u8 = capture.err_unavailable,
};
var screen_snapshot: ScreenSnapshot = .{};

/// Whether any `Screen` readback has run since the last frame ended.
///
/// This is what makes the snapshot cost proportional to use. An app that never
/// reads the screen never pays a readback; one that reads it pays one per
/// frame; one that stops reading stops paying after the next frame. The
/// consequence an app sees is that its very first `Screen` read has no
/// snapshot yet and is `Unavailable`.
var screen_snapshot_requested = false;

/// Admit a snapshot before the backend allocates its framebuffer image.
fn reserveScreenSnapshot(width: u32, height: u32) u64 {
    var reserved: u64 = 0;
    const status = still_budget.admit(width, height, &reserved);
    if (status != capture.err_none) {
        // Zero-sized screen geometry means there is no framebuffer.
        screen_snapshot.failure = if (status == capture.err_target_unavailable) capture.err_unavailable else status;
    }
    return reserved;
}

/// Retain a copy for the next cycle's reads. The backend owns the source
/// allocation and frees it as the current drawing scope closes.
fn storeScreenSnapshot(image: raylib.CaptureImage, reserved: u64) void {
    if (capture.stillCaptureBytes(image.width(), image.height()) != reserved) {
        still_budget.release(reserved);
        screen_snapshot.failure = capture.err_readback_failed;
        return;
    }
    const allocator = allocatorFromHost(activeHost());
    const source = image.pixels();
    const copy = allocator.alloc(u8, source.len) catch {
        still_budget.release(reserved);
        screen_snapshot.failure = capture.err_busy;
        return;
    };
    @memcpy(copy, source);
    screen_snapshot = .{
        .allocator = allocator,
        .pixels = copy,
        .width = image.width(),
        .height = image.height(),
        .reserved = reserved,
    };
}

/// Drop the snapshot and give its budget back.
fn releaseScreenSnapshot() void {
    if (screen_snapshot.allocator) |allocator| allocator.free(screen_snapshot.pixels);
    still_budget.release(screen_snapshot.reserved);
    screen_snapshot = .{};
}

/// Where one readback's pixels came from, and what it owes when it is done.
///
/// A `Screen` read borrows the snapshot the frame loop already holds, so it
/// owns nothing. A `Target` read has to pull the whole target off the GPU for
/// this call alone, so it carries both the backend image and the budget
/// reservation that admitted it.
const ReadbackPixels = struct {
    bytes: []const u8,
    width: u32,
    height: u32,
    image: ?raylib.CaptureImage = null,
    reserved: u64 = 0,

    fn deinit(self: ReadbackPixels) void {
        // Only a windowed run ever holds an image: without a graphics context
        // a target readback answers `Unavailable` instead of producing one.
        // Saying so here rather than only in the optional keeps the backend's
        // unloader out of a build that has no raylib to unload with, which is
        // what the unit-test host is.
        if (!headlessMode()) {
            if (self.image) |image| image.deinit();
        }
        still_budget.release(self.reserved);
    }
};

/// Resolve a readback source to pixels, or to the code saying why there are none.
///
/// Does not touch the source's render-target reference: both callers own that
/// for the whole call and release it on every path, so a refused read cannot
/// keep a target alive and a taken one cannot drop it early.
fn resolveReadbackSource(source: abi.ScreenOrTarget, err: *u8) ?ReadbackPixels {
    if (source.tag == .Screen) {
        // Every read re-arms the snapshot, including one that fails for want
        // of it: that is what makes the read after this one succeed.
        screen_snapshot_requested = true;
        if (screen_snapshot.pixels.len == 0) {
            err.* = screen_snapshot.failure;
            return null;
        }
        return .{
            .bytes = screen_snapshot.pixels,
            .width = screen_snapshot.width,
            .height = screen_snapshot.height,
        };
    }

    // Resolved before the headless answer, so a released target or the
    // `Draw.RenderTexture.stub` a pure test holds reads the same either way.
    const resource = render_texture_heap.get(source.payload_target().handle.*) orelse {
        err.* = capture.err_target_unavailable;
        return null;
    };
    const target = switch (resource.*) {
        // A headless target holds nothing: every draw into it was a no-op, so
        // there is no colour to invent for the app.
        .headless => {
            err.* = capture.err_unavailable;
            return null;
        },
        .native => |native| native,
    };
    if (headlessMode()) {
        err.* = capture.err_unavailable;
        return null;
    }

    // Budget the native source dimensions: the backend reads the whole
    // target even when the caller asks for one pixel.
    var reserved: u64 = 0;
    const admission = still_budget.admit(
        @intCast(@max(target.texture.width, 0)),
        @intCast(@max(target.texture.height, 0)),
        &reserved,
    );
    if (admission != capture.err_none) {
        err.* = admission;
        return null;
    }

    const image = raylib.readRenderTexture(target) orelse {
        still_budget.release(reserved);
        err.* = capture.err_readback_failed;
        return null;
    };
    return .{
        .bytes = image.pixels(),
        .width = image.width(),
        .height = image.height(),
        .image = image,
        .reserved = reserved,
    };
}

/// Name a readback code in `Capture`'s pixel vocabulary.
///
/// `read_pixel!` and `read_region!` fail for the same reasons and share one
/// union; only the payload of a success differs.
fn capturePixelError(code: u8) abi.HostCapture_read_pixelErr {
    return switch (code) {
        capture.err_busy => .busy,
        capture.err_budget_exceeded => .budget_exceeded,
        capture.err_unavailable => .unavailable,
        capture.err_target_unavailable => .target_unavailable,
        capture.err_region_out_of_bounds => .region_out_of_bounds,
        else => .readback_failed,
    };
}

fn captureReadFailure(comptime Result: type, effect: *EffectScope, err: u8) Result {
    effect.setOutcome(if (err == capture.err_readback_failed) .runtime_error else .refused);
    return abiTryErr(Result, capturePixelError(err));
}

/// `Capture.read_pixel!`: one pixel's colour, with nothing allocated to carry it.
///
/// Synchronous rather than waiting. The screen comes from a snapshot the host
/// already holds and a render target is read through the graphics context this
/// thread owns, so there is nothing here to park on.
fn hostedCaptureReadPixel(roc_host: *RocHost, args: abi.HostCapture_read_pixelArgs) abi.HostCapture_read_pixelResult {
    enforcePhase(.capture_read_pixel);
    var effect = EffectScope.begin("Capture.read_pixel!", 0);
    defer effect.end();
    defer if (args.source.tag == .Target) releaseResourceBox(roc_host, args.source.payload_target().handle);

    var err: u8 = capture.err_readback_failed;
    const pixels = resolveReadbackSource(args.source, &err) orelse return captureReadFailure(abi.HostCapture_read_pixelResult, &effect, err);
    defer pixels.deinit();

    const bounds = capture.validatePoint(args.x, args.y, pixels.width, pixels.height);
    if (bounds != capture.err_none) return captureReadFailure(abi.HostCapture_read_pixelResult, &effect, bounds);

    const channels = capture.pixelAt(pixels.bytes, pixels.width, args.x, args.y);
    effect.setDrawMetrics(1, 4);
    return abiTryOk(abi.HostCapture_read_pixelResult, abi.HostCapture_read_pixelOk{ .r = channels[0], .g = channels[1], .b = channels[2], .a = channels[3] });
}

fn exportedCaptureReadPixel(args: abi.HostCapture_read_pixelArgs) callconv(.c) abi.HostCapture_read_pixelResult {
    return hostedCaptureReadPixel(activeHost(), args);
}

/// `Capture.read_region!`: a rectangle of RGBA8 bytes, handed over rather than
/// copied.
///
/// The order of the checks is the point. A region no source could satisfy is
/// refused before anything is read, and a delivery slot is reserved before the
/// readback, so the expensive part never runs for a read that has nowhere to
/// put its answer -- the same admission `Files.ReadDir.read_bytes!` does before it
/// opens a path, and for the same reason.
fn hostedCaptureReadRegion(roc_host: *RocHost, args: abi.HostCapture_read_regionArgs) abi.HostCapture_read_regionResult {
    enforcePhase(.capture_read_region);
    var effect = EffectScope.begin("Capture.read_region!", 0);
    defer effect.end();
    defer if (args.source.tag == .Target) releaseResourceBox(roc_host, args.source.payload_target().handle);

    const region = capture.Region{ .x = args.x, .y = args.y, .width = args.width, .height = args.height };

    const bytes = capture.regionBytes(region) orelse
        return captureReadFailure(abi.HostCapture_read_regionResult, &effect, capture.err_region_out_of_bounds);
    if (region.x < 0 or region.y < 0)
        return captureReadFailure(abi.HostCapture_read_regionResult, &effect, capture.err_region_out_of_bounds);
    if (bytes > capture.max_readback_bytes)
        return captureReadFailure(abi.HostCapture_read_regionResult, &effect, capture.err_budget_exceeded);

    if (!file_bytes_delivery_reservations.reserve(0)) return captureReadFailure(abi.HostCapture_read_regionResult, &effect, capture.err_busy);
    defer file_bytes_delivery_reservations.release(0);

    var err: u8 = capture.err_readback_failed;
    const pixels = resolveReadbackSource(args.source, &err) orelse return captureReadFailure(abi.HostCapture_read_regionResult, &effect, err);
    defer pixels.deinit();

    const bounds = capture.validateRegion(region, pixels.width, pixels.height);
    if (bounds != capture.err_none) return captureReadFailure(abi.HostCapture_read_regionResult, &effect, bounds);

    const allocator = allocatorFromHost(roc_host);
    const copy = allocator.alloc(u8, @intCast(bytes)) catch
        return captureReadFailure(abi.HostCapture_read_regionResult, &effect, capture.err_busy);
    capture.copyRegion(copy, pixels.bytes, pixels.width, region);

    // The transfer itself, shared with every other handed-over byte list. Its
    // only refusal is a full heap, which is the same "no slot" this call
    // already reserved against and reports as `Busy`.
    const installed = installReadBytes(allocator, copy, 0);
    if (installed.err != 0) return captureReadFailure(abi.HostCapture_read_regionResult, &effect, capture.err_busy);
    effect.addOwnershipTransferBytes(@intCast(bytes));
    effect.setDrawMetrics(@as(u64, @intCast(args.width)) *| @as(u64, @intCast(args.height)), bytes);
    return abiTryOk(abi.HostCapture_read_regionResult, installed.bytes);
}

fn exportedCaptureReadRegion(args: abi.HostCapture_read_regionArgs) callconv(.c) abi.HostCapture_read_regionResult {
    return hostedCaptureReadRegion(activeHost(), args);
}

/// Which of the two byte-list producing waits to run. They share everything
/// after the syscall: the same admission, the same ownership transfer, and the
/// same list on the way out.
const ByteListWait = union(enum) { read: u64, list };

/// A finished byte-list wait, before it is named in the app's vocabulary.
///
/// The host keeps one internal code table for reads, listings, and stats
/// because they share the same failures; each hosted function translates it
/// into that effect's own closed error union on the way out.
const ByteListOutcome = struct {
    err: u8,
    bytes: abi.RocListWith(u8, false),

    fn failed(code: u8) ByteListOutcome {
        return .{ .err = code, .bytes = .empty() };
    }
};

fn readByteListWaiting(roc_host: *RocHost, root: []const u8, path: []const u8, kind: ByteListWait) ByteListOutcome {
    const reservation = switch (kind) {
        .list => 0,
        .read => |requested| bytes: {
            if (requested > MAX_FILE_READ_BYTES) return .failed(READ_ERR_LIMIT_EXCEEDS_MAX);
            // Cloned path data and up to two output buffers live on the worker.
            const path_bytes = std.math.add(usize, root.len, path.len) catch return .failed(READ_ERR_PATH_INVALID);
            const payload_bytes = @as(usize, @intCast(requested)) * 2;
            if (path_bytes > FILE_READ_BYTE_BUDGET - payload_bytes) return .failed(READ_ERR_PATH_INVALID);
            break :bytes path_bytes + payload_bytes;
        },
    };
    if (!file_bytes_delivery_reservations.reserve(reservation)) return .failed(READ_ERR_BUSY);
    defer file_bytes_delivery_reservations.release(reservation);

    const allocator = allocatorFromHost(roc_host);
    const outcome = switch (kind) {
        .read => |requested| result: {
            // The worker reads only host-owned bytes, including the path and
            // root. Even a Roc small string can point into an application stack.
            const owned_root = allocator.dupe(u8, root) catch return .failed(READ_ERR_BUSY);
            defer allocator.free(owned_root);
            const owned_path = allocator.dupe(u8, path) catch return .failed(READ_ERR_BUSY);
            defer allocator.free(owned_path);
            break :result runBeneathWorker("read", readFileBytesBlocking, .{ allocator, owned_root, owned_path, @as(usize, @intCast(requested)) }) catch |err|
                return .failed(switch (err) {
                    error.Busy => READ_ERR_BUSY,
                    error.Unavailable => READ_ERR_UNAVAILABLE,
                });
        },
        .list => result: {
            const owned_root = allocator.dupe(u8, root) catch return .failed(READ_ERR_BUSY);
            defer allocator.free(owned_root);
            const owned_path = allocator.dupe(u8, path) catch return .failed(READ_ERR_BUSY);
            defer allocator.free(owned_path);
            break :result runBeneathWorker("list", listBeneathBlocking, .{ allocator, owned_root, owned_path }) catch |err|
                return .failed(switch (err) {
                    error.Busy => READ_ERR_BUSY,
                    error.Unavailable => READ_ERR_UNAVAILABLE,
                });
        },
    };
    const bytes = switch (outcome) {
        .failed => |code| return .failed(code),
        .bytes => |bytes| bytes,
    };

    return installReadBytes(allocator, bytes, if (kind == .read) bytes.len else 0);
}

/// Move an owned buffer into a typed heap slot and hand it back as an owning
/// seamless `List(U8)`.
///
/// Its allocation pointer is the typed heap payload, one word after the slot
/// refcount, exactly where Roc list ARC expects it. The seamless tag prevents
/// reusing or resizing the backing allocation, but a unique List operation may
/// still mutate visible elements in place. Safety comes from the complete
/// transfer: the host never reads or shares these bytes afterwards, while
/// sublists retain the one allocation.
///
/// An empty read becomes the canonical empty list rather than occupying a slot,
/// and a full heap frees the buffer and reports `Busy` -- the read happened,
/// but there is nowhere to hand it over.
fn installReadBytes(allocator: std.mem.Allocator, bytes: []u8, charged_bytes: usize) ByteListOutcome {
    const empty = abi.RocListWith(u8, false).empty();
    if (bytes.len == 0) {
        allocator.free(bytes);
        return .{ .err = 0, .bytes = empty };
    }
    const resource = file_bytes_heap.insert(0, .{ .allocator = allocator, .bytes = bytes, .charged_bytes = charged_bytes }) orelse {
        allocator.free(bytes);
        return .failed(READ_ERR_BUSY);
    };
    file_bytes_delivery_reservations.retained_bytes += charged_bytes;
    return .{ .err = 0, .bytes = seamlessByteList(resource, bytes) };
}

/// `Http.Client.send!`: run one HTTP exchange, parking the task while it waits.
///
/// The phase handling mirrors `hostedTaskSleep`: the request parks this
/// coroutine, the frame loop runs in between and sets phases of its own, and
/// the task must see `.task` again when the response arrives.
fn hostedHttpSend(request: http_effect.Request) callconv(.c) abi.HostHttp_sendResult {
    const Result = abi.HostHttp_sendResult;
    const Union = abi.HostHttp_sendErr;
    enforcePhase(.http_client_send);
    var effect = EffectScope.begin("Http.Client.send!", 0);
    defer effect.end();
    const roc_host = activeHost();
    const resume_phase = active_phase;
    active_phase = .idle;
    defer active_phase = resume_phase;
    const external_started = observatoryMeasurementStart();
    const result = http_effect.send(roc_host, allocatorFromHost(roc_host), request, admitHttpHop);
    effect.setExternalElapsed(external_started);
    if (result == .received) {
        effect.note(",\"status\":{d}", .{result.received.status});
        effect.noteResult("body", result.received.body.items());
        return abiTryOk(Result, result.received);
    }

    const failure = result.failed;
    effect.setOutcome(switch (failure) {
        .busy, .limit_exceeds_max, .permission_denied, .unavailable => .refused,
        else => .runtime_error,
    });
    return abiTryErr(Result, switch (failure) {
        .body_not_allowed => abiUnion(Union, .BodyNotAllowed),
        .busy => abiUnion(Union, .Busy),
        .invalid_header => abiUnion(Union, .InvalidHeader),
        .limit_exceeds_max => |limit| abiUnionPayload(Union, .LimitExceedsMax, "limit_exceeds_max", limit),
        .malformed_response => abiUnion(Union, .MalformedResponse),
        .network_error => abiUnion(Union, .NetworkError),
        .other => |message| abiUnionPayload(Union, .Other, "other", abi.RocStr.fromSlice(message, roc_host)),
        .out_of_memory => abiUnion(Union, .OutOfMemory),
        .permission_denied => abiUnion(Union, .PermissionDenied),
        .response_too_large => abiUnion(Union, .ResponseTooLarge),
        .timeout => abiUnion(Union, .Timeout),
        .tls_failure => abiUnion(Union, .TlsFailure),
        .unavailable => abiUnion(Union, .Unavailable),
        .unsupported_uri => abiUnion(Union, .UnsupportedUri),
    });
}

/// This process's own environment, as `std.process.Environ`.
///
/// `Cmd.Runner.run!` needs it twice over: it is where a bare program name is resolved
/// against `PATH`, and it is what a child inherits unless the command replaces
/// it. `host_environ` is what `platform_main` captured off the process stack;
/// under `zig test` no `platform_main` ran, so the libc-linked test binary
/// reads the C runtime's own global instead of running the tests against an
/// empty environment.
fn hostProcessEnviron() std.process.Environ {
    if (comptime builtin.os.tag == .windows) return .{ .block = .global };
    if (host_environ.len != 0) {
        const entries: [*:null]const ?[*:0]const u8 = @ptrCast(host_environ.ptr);
        return .{ .block = .{ .slice = entries[0..host_environ.len :null] } };
    }
    if (comptime builtin.link_libc) {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const entries: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
        return .{ .block = .{ .slice = entries[0..count :null] } };
    }
    return .empty;
}

fn cmdRunFailure(reason: cmd_effect.Failure) abi.HostCmd_runResult {
    const Union = abi.HostCmd_runErr;
    return abiTryErr(abi.HostCmd_runResult, switch (reason) {
        .access_refused => abiUnion(Union, .AccessRefused),
        .command_not_found => abiUnion(Union, .CommandNotFound),
        .spawn_failed => abiUnion(Union, .SpawnFailed),
        .stderr_limit_exceeded => abiUnion(Union, .StderrLimitExceeded),
        .stdout_limit_exceeded => abiUnion(Union, .StdoutLimitExceeded),
        .unavailable => abiUnion(Union, .Unavailable),
    });
}

fn cmdRunTimeout(streams: abi.HostCmd_runErrTimeout) abi.HostCmd_runResult {
    return abiTryErr(abi.HostCmd_runResult, abiUnionPayload(abi.HostCmd_runErr, .Timeout, "timeout", streams));
}

/// Copy the command out of the Roc record into host-owned storage.
///
/// The copy is the point: the child runs on a blocking-pool worker, and a
/// worker may not read a Roc value. Everything it needs -- the program, the
/// arguments, the environment pairs, the working directory -- is duplicated
/// into an arena the frame thread owns and discards when the run returns.
fn copyCmdSpec(arena: std.mem.Allocator, args: abi.HostCmd_runArg1) ?cmd_effect.Spec {
    const program = arena.dupe(u8, args.program.asSlice()) catch return null;

    const arg_items = args.args.items();
    const copied_args = arena.alloc([]const u8, arg_items.len) catch return null;
    for (arg_items, copied_args) |item, *slot| {
        slot.* = arena.dupe(u8, item.asSlice()) catch return null;
    }

    const env_items = args.envs.items();
    const copied_envs = arena.alloc(cmd_effect.EnvPair, env_items.len) catch return null;
    for (env_items, copied_envs) |item, *slot| {
        slot.* = .{
            .name = arena.dupe(u8, item.name.asSlice()) catch return null,
            .value = arena.dupe(u8, item.value.asSlice()) catch return null,
        };
    }

    return .{
        .program = program,
        .args = copied_args,
        .envs = copied_envs,
        .environment = switch (args.environment) {
            .inherit => .inherit,
            .clear => .clear,
        },
        .working_dir = switch (args.working_dir.tag) {
            .Inherit => .inherit,
            .Set => .{ .set = arena.dupe(u8, args.working_dir.payload_set().asSlice()) catch return null },
        },
        .timeout_ms = args.timeout_ms,
        .stdout_limit_bytes = args.stdout_limit_bytes,
        .stderr_limit_bytes = args.stderr_limit_bytes,
    };
}

/// `Cmd.Runner.run!`: start one child process and park until it has finished.
///
/// A child slot is reserved before anything is copied or started, so a
/// terminal `Busy` means precisely that no process was created.
///
/// The child itself runs through `std.Io.Threaded` on zio's blocking pool
/// rather than through the runtime's own backend, for the same reason
/// `writeFileWaiting` does: process creation and reaping are what that backend
/// does not implement everywhere. The pool parks this coroutine the way the
/// event loop would, and the worker sees only the host-owned copy `copyCmdSpec`
/// made.
///
/// Both streams cross as ordinary copies rather than through the byte-list
/// transfer path. A run produces two payloads where that path hands over one
/// allocation per slot, and both are already bounded by limits the app stated.
fn hostedCmdRun(roc_host: *RocHost, args: abi.HostCmd_runArg1) callconv(.c) abi.HostCmd_runResult {
    const Result = abi.HostCmd_runResult;
    enforcePhase(.cmd_runner_run);
    var effect = EffectScope.begin("Cmd.Runner.run!", 0);
    defer effect.end();
    defer args.decref(roc_host);

    const requested = @max(args.stdout_limit_bytes, args.stderr_limit_bytes);
    if (requested > cmd_effect.max_output_bytes) {
        effect.setOutcome(.refused);
        const limit: abi.HostCmd_runErrLimitExceedsMax = .{ .requested = requested, .max = cmd_effect.max_output_bytes };
        return abiTryErr(Result, abiUnionPayload(abi.HostCmd_runErr, .LimitExceedsMax, "limit_exceeds_max", limit));
    }
    for (args.envs.items()) |pair| {
        if (!cmd_effect.validEnvName(pair.name.asSlice())) {
            effect.setOutcome(.refused);
            pair.name.incref(1);
            return abiTryErr(Result, abiUnionPayload(abi.HostCmd_runErr, .InvalidEnvName, "invalid_env_name", pair.name));
        }
    }
    if (args.timeout_ms == 0) {
        effect.setOutcome(.runtime_error);
        return cmdRunTimeout(.{ .stdout = .empty(), .stderr = .empty() });
    }
    if (!cmd_effect.reserve()) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, abiUnion(abi.HostCmd_runErr, .Busy));
    }
    defer cmd_effect.release();

    const allocator = allocatorFromHost(roc_host);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const spec = copyCmdSpec(arena_state.allocator(), args) orelse
        {
            effect.setOutcome(.runtime_error);
            return cmdRunFailure(.spawn_failed);
        };

    const environ = hostProcessEnviron();
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("cmd", spec.timeout_ms);
    defer AppTasks.observeResume(park, "cmd");

    const worker_allocator = std.heap.smp_allocator;
    const worker_started = observatoryMeasurementStart();
    const outcome = outcome: {
        // No runtime means `init!` on a host whose task runtime never started,
        // so the child runs inline the way a file write does there.
        const rt = AppTasks.currentRuntime() orelse
            break :outcome cmd_effect.run(worker_allocator, environ, spec);
        // A pool that would not take the work is reported rather than run
        // here: this is the frame thread, and a command may wait a deadline
        // the app chose to be as long as it likes.
        var blocking = rt.spawnBlocking(cmd_effect.run, .{ worker_allocator, environ, spec }) catch
            break :outcome cmd_effect.Outcome{ .failed = .spawn_failed };
        break :outcome blocking.join();
    };
    effect.setWorkerElapsed(worker_started);
    defer outcome.deinit(worker_allocator);
    switch (outcome) {
        .completed => |completion| {
            const Status = @FieldType(abi.HostCmd_runOk, "status");
            switch (completion.status) {
                .exited => |code| effect.note(",\"exited\":{d}", .{code}),
                .signaled => |signal| effect.note(",\"signaled\":{d}", .{signal}),
            }
            effect.noteResult("stdout", completion.streams.stdout);
            effect.noteResult("stderr", completion.streams.stderr);
            return abiTryOk(Result, abi.HostCmd_runOk{
                .status = switch (completion.status) {
                    .exited => |code| abiUnionPayload(Status, .Exited, "exited", code),
                    .signaled => |signal| abiUnionPayload(Status, .Signaled, "signaled", signal),
                },
                .stdout = abi.RocListWith(u8, false).fromSlice(completion.streams.stdout, roc_host),
                .stderr = abi.RocListWith(u8, false).fromSlice(completion.streams.stderr, roc_host),
            });
        },
        .timed_out => |streams| {
            effect.setOutcome(.runtime_error);
            return cmdRunTimeout(.{
                .stdout = abi.RocListWith(u8, false).fromSlice(streams.stdout, roc_host),
                .stderr = abi.RocListWith(u8, false).fromSlice(streams.stderr, roc_host),
            });
        },
        .failed => |reason| {
            effect.setOutcome(.runtime_error);
            return cmdRunFailure(reason);
        },
    }
}

fn exportedCmdRun(args: abi.HostCmd_runArg1) callconv(.c) abi.HostCmd_runResult {
    return hostedCmdRun(activeHost(), args);
}

/// `Udp.bind!`: open one IPv4 UDP socket and put it in the socket heap.
///
/// Binding does not wait for anything -- it makes a descriptor -- so this is an
/// ordinary effect rather than a waiting one, and an app can start networking
/// from `update!` when the player asks it to rather than having to spawn a task
/// for it. The one subtlety is that reaching the event loop to submit the bind
/// can hand a turn to the executor, which runs other tasks' Roc code; the
/// `PhaseScope` restore is what keeps the rest of this `update!` in the right
/// phase afterwards, exactly as `Task.spawn!` does.
fn hostedUdpBind(host: *RocHost, args: abi.HostUdp_bindArg1) callconv(.c) abi.HostUdp_bindResult {
    enforcePhase(.udp_bind);
    var effect = EffectScope.begin("Udp.bind!", @sizeOf(u32));
    defer effect.end();
    defer args.decref(host);
    const scope = PhaseScope.enter(active_phase);
    defer scope.leave();

    const socket = switch (udp_effect.bind(args.ip, args.port)) {
        .ok => |value| value,
        .err => |code| {
            effect.setOutcome(.runtime_error);
            return udpBindFailure(code);
        },
    };

    // The descriptor exists before its slot does, so a full heap closes it
    // again rather than leaking it. `insert` finishes its own heap's
    // outstanding destruction first, so a socket the app has already released
    // is reclaimed here; nothing reaches for the global retirement drain,
    // which would put a GPU or audio-device call inside this `update!`.
    const handle = udp_socket_heap.insert(0, socket) orelse {
        var rejected = socket;
        destroyUdpSocket(&rejected);
        effect.setOutcome(.refused);
        return udpBindFailure(udp_effect.ERR_RESOURCE_LIMIT);
    };
    return abiTryOk(abi.HostUdp_bindResult, abi.HostUdp_bindOk{
        .handle = handle,
        .ip = socket.local_ip,
        .port = socket.local_port,
    });
}

fn exportedUdpBind(args: abi.HostUdp_bindArg1) callconv(.c) abi.HostUdp_bindResult {
    return hostedUdpBind(activeHost(), args);
}

/// A bind that produced no socket, named in `Udp.bind!`'s vocabulary.
fn udpBindFailure(code: u8) abi.HostUdp_bindResult {
    const Union = abi.HostUdp_bindErr;
    return abiTryErr(abi.HostUdp_bindResult, switch (code) {
        udp_effect.ERR_RESOURCE_LIMIT => abiUnion(Union, .resource_limit),
        udp_effect.ERR_ADDRESS_IN_USE => abiUnion(Union, .address_in_use),
        udp_effect.ERR_ADDRESS_UNAVAILABLE => abiUnion(Union, .address_unavailable),
        udp_effect.ERR_ACCESS_REFUSED => abiUnion(Union, .access_refused),
        else => abiUnion(Union, .unavailable),
    });
}

/// `Udp.send!`: hand one datagram to the kernel, without waiting.
///
/// No `WaitScope` and no event loop: `udp_effect.send` issues the syscall
/// straight at the non-blocking descriptor. That is what makes this legal in
/// `update!` -- there is no park for the frame to pay for, and no window in
/// which another task's Roc code could run in the middle of an update.
fn hostedUdpSendCode(host: *RocHost, args: abi.HostUdp_sendArgs) u8 {
    enforcePhase(.udp_send);
    var effect = EffectScope.begin("Udp.send!", @sizeOf(u32) +| args.bytes.items().len);
    defer effect.end();
    defer args.decref(host);

    const validation_started = observatoryMeasurementStart();
    const socket = udp_socket_heap.get(args.socket.*) orelse {
        effect.setValidationElapsed(validation_started);
        effect.setOutcome(.refused);
        return if (args.socket.* == INVALID_RESOURCE_TOKEN) udp_effect.ERR_NOT_PERMITTED else udp_effect.ERR_UNAVAILABLE;
    };
    // A socket exists only because a declared bind admitted it, so UDP is
    // declared by now and a peer outside the declarations is a refusal.
    if (!admitDeclared("Udp.Socket.send!", .udp, active_policy.admitUdpPeer(args.ip, args.port))) {
        effect.setValidationElapsed(validation_started);
        effect.setOutcome(.refused);
        return udp_effect.ERR_NOT_PERMITTED;
    }
    effect.setValidationElapsed(validation_started);
    const external_started = observatoryMeasurementStart();
    const result = udp_effect.send(socket, args.ip, args.port, args.bytes.items());
    effect.setExternalElapsed(external_started);
    if (result != 0) effect.setOutcome(.runtime_error);
    return result;
}

/// Name a send code in `Udp`'s vocabulary.
///
/// `NoRoute` is what `Udp` exposes as `Unreachable`; the wire spells it
/// differently because `roc glue` lowers a tag to a Zig enum member and
/// `unreachable` is a Zig keyword.
fn udpSendResult(code: u8) abi.HostUdp_sendResult {
    const Result = abi.HostUdp_sendResult;
    const Union = abi.HostUdp_sendErr;
    return switch (code) {
        0 => abiTryEmptyOk(Result),
        udp_effect.ERR_UNAVAILABLE => abiTryErr(Result, Union.unavailable),
        udp_effect.ERR_ACCESS_REFUSED => abiTryErr(Result, Union.access_refused),
        udp_effect.ERR_NOT_PERMITTED => abiTryErr(Result, Union.permission_denied),
        udp_effect.ERR_TOO_LARGE => abiTryErr(Result, Union.too_large),
        udp_effect.ERR_WOULD_BLOCK => abiTryErr(Result, Union.would_block),
        udp_effect.ERR_UNREACHABLE => abiTryErr(Result, Union.no_route),
        else => abiTryErr(Result, Union.send_failed),
    };
}

fn hostedUdpSend(host: *RocHost, args: abi.HostUdp_sendArgs) callconv(.c) abi.HostUdp_sendResult {
    return udpSendResult(hostedUdpSendCode(host, args));
}

fn exportedUdpSend(args: abi.HostUdp_sendArgs) callconv(.c) abi.HostUdp_sendResult {
    return hostedUdpSend(activeHost(), args);
}

/// `Udp.receive!`: park until a datagram arrives, then deliver the batch.
///
/// The phase handling mirrors `hostedTaskSleep`: the receive parks this
/// coroutine, the frame loop runs in between and sets phases of its own, and
/// the task must see `.task` again when the datagrams arrive.
///
/// The batch is built in host memory first and copied into Roc values only
/// once it is complete, so a cancelled or failed receive cannot leave a
/// half-built Roc value behind.
fn hostedUdpReceive(host: *RocHost, args: abi.HostUdp_receiveArgs) callconv(.c) abi.HostUdp_receiveResult {
    const Result = abi.HostUdp_receiveResult;
    const Error = abi.HostUdp_receiveErr;
    enforcePhase(.udp_receive);
    var effect = EffectScope.begin("Udp.receive!", 0);
    defer effect.end();
    defer args.decref(host);

    const socket = udp_socket_heap.get(args.socket.*) orelse {
        effect.setOutcome(.refused);
        const code = if (args.socket.* == INVALID_RESOURCE_TOKEN) udp_effect.ERR_NOT_PERMITTED else udp_effect.ERR_UNAVAILABLE;
        return udpReceiveFailure(code);
    };

    if (args.max_datagrams == 0) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, abiUnionPayload(Error, .InvalidMaxDatagrams, "invalid_max_datagrams", args.max_datagrams));
    }
    const max = udp_effect.max_datagrams_per_batch;
    if (args.max_datagrams > max) {
        effect.setOutcome(.refused);
        const limit: abi.HostUdp_receiveErrLimitExceedsMax = .{ .requested = args.max_datagrams, .max = max };
        return abiTryErr(Result, abiUnionPayload(Error, .LimitExceedsMax, "limit_exceeds_max", limit));
    }
    const wait: struct { timeout: zio.Timeout, park_hint_ms: ?u64 } = switch (args.timeout.tag) {
        .Milliseconds => duration: {
            const ms = args.timeout.payload_milliseconds();
            break :duration .{ .timeout = .fromMilliseconds(ms), .park_hint_ms = if (ms == 0) null else ms };
        },
        .WaitForever => .{ .timeout = .none, .park_hint_ms = 0 },
    };

    const allocator = allocatorFromHost(host);
    var slices: std.ArrayList(udp_effect.Slice) = .empty;
    defer slices.deinit(allocator);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);

    const external_started = observatoryMeasurementStart();
    const outcome = outcome: {
        const scope = if (wait.park_hint_ms != null) WaitScope.enter() else null;
        defer if (scope) |parked| parked.leave();
        const park = if (wait.park_hint_ms) |ms| AppTasks.observePark("udp receive", ms) else null;
        defer if (park) |token| AppTasks.observeResume(token, "udp receive");

        break :outcome udp_effect.receive(socket, wait.timeout, args.max_datagrams, &slices, &payload, allocator);
    };
    effect.setExternalElapsed(external_started);

    const batch = switch (outcome) {
        .ok => |value| value,
        .err => |code| {
            effect.setOutcome(.runtime_error);
            return udpReceiveFailure(code);
        },
    };
    effect.note(",\"datagrams\":{d}", .{batch.slices.len});
    effect.noteResult("result", batch.payload);
    const conversion_started = observatoryMeasurementStart();
    const result = abiTryOk(abi.HostUdp_receiveResult, abi.HostUdp_receiveOk{
        .payload = abi.RocListWith(u8, false).fromSlice(batch.payload, host),
        .slices = udpRocSlices(host, batch.slices),
    });
    effect.setConversionElapsed(conversion_started);
    return result;
}

fn exportedUdpReceive(args: abi.HostUdp_receiveArgs) callconv(.c) abi.HostUdp_receiveResult {
    return hostedUdpReceive(activeHost(), args);
}

/// Name a receive failure without an attached limit.
fn udpReceiveFailure(code: u8) abi.HostUdp_receiveResult {
    const Union = abi.HostUdp_receiveErr;
    return abiTryErr(abi.HostUdp_receiveResult, switch (code) {
        udp_effect.ERR_TIMEOUT => abiUnion(Union, .Timeout),
        udp_effect.ERR_ALREADY_RECEIVING => abiUnion(Union, .AlreadyReceiving),
        udp_effect.ERR_NOT_PERMITTED => abiUnion(Union, .PermissionDenied),
        udp_effect.ERR_UNAVAILABLE => abiUnion(Union, .Unavailable),
        else => abiUnion(Union, .ReceiveFailed),
    });
}

/// Copy the batch index into the Roc list `Udp` decodes.
fn udpRocSlices(
    host: *RocHost,
    slices: []const udp_effect.Slice,
) abi.RocListWith(abi.HostUdp_receiveOkSlices, false) {
    if (slices.len == 0) return abi.RocListWith(abi.HostUdp_receiveOkSlices, false).empty();
    const list = abi.RocListWith(abi.HostUdp_receiveOkSlices, false).allocate(slices.len, host);
    const elements = list.elements_ptr.?;
    for (slices, 0..) |slice, index| {
        elements[index] = .{
            .ip = slice.ip,
            .port = slice.port,
            .start = slice.start,
            .len = slice.len,
        };
    }
    return list;
}

fn tcpPermissionIp(ip: abi.Ipv4OrIpv6) permissions.TcpIp {
    return switch (ip.tag) {
        .Ipv4 => .{ .ipv4 = ip.payload_ipv4() },
        .Ipv6 => blk: {
            const v6 = ip.payload_ipv6();
            break :blk permissions.TcpIp.fromIpv6Halves(v6.hi, v6.lo);
        },
    };
}

fn tcpPermissionHost(host: *const abi.IpOrName) permissions.TcpHost {
    return switch (host.tag) {
        .Ip => .{ .ip = tcpPermissionIp(host.payload_ip()) },
        .Name => .{ .name = payloadIn(abi.RocStr, host).asSlice() },
    };
}

fn tcpEffectIp(ip: abi.Ipv4OrIpv6) tcp_effect.Ip {
    return switch (ip.tag) {
        .Ipv4 => .{ .ipv4 = ip.payload_ipv4() },
        .Ipv6 => blk: {
            const v6 = ip.payload_ipv6();
            break :blk .{ .ipv6 = .{ .hi = v6.hi, .lo = v6.lo } };
        },
    };
}

fn tcpEffectHost(host: *const abi.IpOrName) tcp_effect.Host {
    return switch (host.tag) {
        .Ip => .{ .ip = tcpEffectIp(host.payload_ip()) },
        .Name => .{ .name = payloadIn(abi.RocStr, host).asSlice() },
    };
}

fn abiTcpIp(ip: tcp_effect.Ip) abi.Ipv4OrIpv6 {
    return switch (ip) {
        .ipv4 => |word| abiUnionPayload(abi.Ipv4OrIpv6, .Ipv4, "ipv4", word),
        .ipv6 => |v6| abiUnionPayload(abi.Ipv4OrIpv6, .Ipv6, "ipv6", abi.Ipv4OrIpv6Ipv6{ .hi = v6.hi, .lo = v6.lo }),
    };
}

fn abiTcpAddress(address: tcp_effect.Address) abi.HostTcp_listenOkLocal {
    return .{
        .ip = abiTcpIp(address.ip),
        .port = address.port,
    };
}

const TcpWaitTimeout = struct {
    timeout: zio.Timeout,
    park_hint_ms: ?u64,
};

fn tcpWaitTimeout(raw: abi.MillisecondsOrWaitForever) TcpWaitTimeout {
    return switch (raw.tag) {
        .Milliseconds => blk: {
            const ms = raw.payload_milliseconds();
            break :blk .{ .timeout = .fromMilliseconds(ms), .park_hint_ms = if (ms == 0) null else ms };
        },
        .WaitForever => .{ .timeout = .none, .park_hint_ms = 0 },
    };
}

fn hostedTcpConnect(host: *RocHost, args: abi.HostTcp_connectArg1, loopback_only: bool) abi.HostTcp_connectResult {
    const Result = abi.HostTcp_connectResult;
    const Err = abi.HostTcp_connectErr;
    var effect = EffectScope.begin("Tcp.Network.connect!", @sizeOf(u16));
    defer effect.end();
    defer args.decref(host);

    if (args.port == 0) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, abiUnionPayload(Err, .InvalidPort, "invalid_port", @as(u16, 0)));
    }

    const wait = tcpWaitTimeout(args.timeout);
    const target_host = tcpEffectHost(&args.host);

    const external_started = observatoryMeasurementStart();
    const outcome = outcome: {
        const scope = if (wait.park_hint_ms != null) WaitScope.enter() else null;
        defer if (scope) |parked| parked.leave();
        const park = if (wait.park_hint_ms) |ms| AppTasks.observePark("tcp connect", ms) else null;
        defer if (park) |token| AppTasks.observeResume(token, "tcp connect");

        break :outcome tcp_effect.connect(target_host, args.port, wait.timeout, args.nodelay, loopback_only);
    };
    effect.setExternalElapsed(external_started);

    const connection = switch (outcome) {
        .ok => |conn| conn,
        .err => |err| {
            effect.setOutcome(if (err == .permission_denied or err == .invalid_port) .refused else .runtime_error);
            return tcpConnectFailure(err);
        },
    };

    const handle = tcp_connection_heap.insert(0, connection) orelse {
        var rejected = connection;
        destroyTcpConnection(&rejected);
        effect.setOutcome(.refused);
        return tcpConnectFailure(.resource_limit);
    };

    return abiTryOk(Result, abi.HostTcp_connectOk{
        .handle = handle,
        .local = abiTcpAddress(connection.local),
        .peer = abiTcpAddress(connection.peer),
    });
}

fn tcpConnectFailure(err: tcp_effect.ConnectError) abi.HostTcp_connectResult {
    const Result = abi.HostTcp_connectResult;
    const Union = abi.HostTcp_connectErr;
    return abiTryErr(Result, switch (err) {
        .access_refused => abiUnion(Union, .AccessRefused),
        .address_unavailable => abiUnion(Union, .AddressUnavailable),
        .connect_failed => abiUnion(Union, .ConnectFailed),
        .connection_refused => abiUnion(Union, .ConnectionRefused),
        .connection_reset => abiUnion(Union, .ConnectionReset),
        .host_not_found => abiUnion(Union, .HostNotFound),
        .invalid_port => |port| abiUnionPayload(Union, .InvalidPort, "invalid_port", port),
        .no_route => abiUnion(Union, .NoRoute),
        .permission_denied => abiUnion(Union, .PermissionDenied),
        .resource_limit => abiUnion(Union, .ResourceLimit),
        .timeout => abiUnion(Union, .Timeout),
        .unavailable => abiUnion(Union, .Unavailable),
    });
}

fn hostedTcpListen(host: *RocHost, args: abi.HostTcp_listenArg1) abi.HostTcp_listenResult {
    const Result = abi.HostTcp_listenResult;
    const Union = abi.HostTcp_listenErr;
    var effect = EffectScope.begin("Tcp.Network.listen!", @sizeOf(u16));
    defer effect.end();
    defer args.decref(host);
    const scope = PhaseScope.enter(active_phase);
    defer scope.leave();

    const listener = switch (tcp_effect.listen(tcpEffectIp(args.ip), args.port)) {
        .ok => |value| value,
        .err => |err| {
            effect.setOutcome(.runtime_error);
            return abiTryErr(Result, switch (err) {
                .access_refused => Union.access_refused,
                .address_in_use => Union.address_in_use,
                .address_unavailable => Union.address_unavailable,
                .listen_failed => Union.listen_failed,
                .resource_limit => Union.resource_limit,
                .unavailable => Union.unavailable,
            });
        },
    };

    const handle = tcp_listener_heap.insert(0, listener) orelse {
        var rejected = listener;
        destroyTcpListener(&rejected);
        effect.setOutcome(.refused);
        return abiTryErr(Result, Union.resource_limit);
    };

    return abiTryOk(Result, abi.HostTcp_listenOk{
        .handle = handle,
        .local = abiTcpAddress(listener.local),
    });
}

fn hostedTcpListenerAccept(host: *RocHost, args: abi.HostTcp_listener_acceptArgs) callconv(.c) abi.HostTcp_listener_acceptResult {
    const Result = abi.HostTcp_listener_acceptResult;
    const Union = abi.HostTcp_listener_acceptErr;
    enforcePhase(.tcp_listener_accept);
    var effect = EffectScope.begin("Tcp.Listener.accept!", 0);
    defer effect.end();
    defer args.decref(host);

    const listener = tcp_listener_heap.get(args.listener.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, if (args.listener.* == INVALID_RESOURCE_TOKEN) Union.permission_denied else Union.unavailable);
    };

    const wait = tcpWaitTimeout(args.timeout);
    const external_started = observatoryMeasurementStart();
    const outcome = outcome: {
        const scope = if (wait.park_hint_ms != null) WaitScope.enter() else null;
        defer if (scope) |parked| parked.leave();
        const park = if (wait.park_hint_ms) |ms| AppTasks.observePark("tcp accept", ms) else null;
        defer if (park) |token| AppTasks.observeResume(token, "tcp accept");

        break :outcome tcp_effect.accept(listener, wait.timeout, args.nodelay);
    };
    effect.setExternalElapsed(external_started);

    const connection = switch (outcome) {
        .ok => |conn| conn,
        .err => |err| {
            effect.setOutcome(.runtime_error);
            return abiTryErr(Result, switch (err) {
                .accept_failed => Union.accept_failed,
                .already_accepting => Union.already_accepting,
                .closed => Union.closed,
                .resource_limit => Union.resource_limit,
                .timeout => Union.timeout,
                .unavailable => Union.unavailable,
            });
        },
    };

    const handle = tcp_connection_heap.insert(0, connection) orelse {
        var rejected = connection;
        destroyTcpConnection(&rejected);
        effect.setOutcome(.refused);
        return abiTryErr(Result, Union.resource_limit);
    };

    return abiTryOk(Result, abi.HostTcp_listener_acceptOk{
        .handle = handle,
        .local = abiTcpAddress(connection.local),
        .peer = abiTcpAddress(connection.peer),
    });
}

fn exportedTcpListenerAccept(args: abi.HostTcp_listener_acceptArgs) callconv(.c) abi.HostTcp_listener_acceptResult {
    return hostedTcpListenerAccept(activeHost(), args);
}

fn hostedTcpListenerClose(host: *RocHost, handle: *u64) callconv(.c) abi.HostTcp_closeResult {
    const Result = abi.HostTcp_closeResult;
    const Union = abi.HostTcp_closeErr;
    enforcePhase(.tcp_listener_close);
    var effect = EffectScope.begin("Tcp.Listener.close!", 0);
    defer effect.end();
    defer releaseResourceBox(host, handle);

    const listener = tcp_listener_heap.get(handle.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, if (handle.* == INVALID_RESOURCE_TOKEN) Union.permission_denied else Union.unavailable);
    };
    listener.closeNow();
    return abiTryEmptyOk(Result);
}

fn exportedTcpListenerClose(handle: *u64) callconv(.c) abi.HostTcp_closeResult {
    return hostedTcpListenerClose(activeHost(), handle);
}

fn hostedTcpRead(host: *RocHost, args: abi.HostTcp_readArgs) callconv(.c) abi.HostTcp_readResult {
    const Result = abi.HostTcp_readResult;
    const Err = abi.HostTcp_readErr;
    enforcePhase(.tcp_connection_read);
    var effect = EffectScope.begin("Tcp.Connection.read!", args.max_bytes);
    defer effect.end();
    defer args.decref(host);

    if (args.max_bytes == 0) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, abiUnionPayload(Err, .InvalidMaxBytes, "invalid_max_bytes", @as(u32, 0)));
    }
    if (args.max_bytes > tcp_effect.max_read_bytes) {
        effect.setOutcome(.refused);
        const limit: abi.HostTcp_readErrLimitExceedsMax = .{
            .requested = args.max_bytes,
            .max = tcp_effect.max_read_bytes,
        };
        return abiTryErr(Result, abiUnionPayload(Err, .LimitExceedsMax, "limit_exceeds_max", limit));
    }

    const connection = tcp_connection_heap.get(args.connection.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, if (args.connection.* == INVALID_RESOURCE_TOKEN) abiUnion(Err, .PermissionDenied) else abiUnion(Err, .Unavailable));
    };

    const wait = tcpWaitTimeout(args.timeout);
    const allocator = allocatorFromHost(host);
    const external_started = observatoryMeasurementStart();
    const outcome = outcome: {
        const scope = if (wait.park_hint_ms != null) WaitScope.enter() else null;
        defer if (scope) |parked| parked.leave();
        const park = if (wait.park_hint_ms) |ms| AppTasks.observePark("tcp read", ms) else null;
        defer if (park) |token| AppTasks.observeResume(token, "tcp read");

        break :outcome tcp_effect.read(connection, wait.timeout, args.max_bytes, args.exact, allocator);
    };
    effect.setExternalElapsed(external_started);

    const chunk = switch (outcome) {
        .ok => |value| value,
        .err => |err| {
            effect.setOutcome(.runtime_error);
            return tcpReadFailure(err);
        },
    };

    const conversion_started = observatoryMeasurementStart();
    const result = switch (chunk) {
        .bytes => |owned| blk: {
            defer owned.deinit(allocator);
            effect.noteResult("result", owned.slice());
            const list = abi.RocListWith(u8, false).fromSlice(owned.slice(), host);
            break :blk abiTryOk(Result, abiUnionPayload(abi.HostTcp_readOk, .Bytes, "bytes", list));
        },
        .end_of_stream => blk: {
            effect.note(",\"end_of_stream\":true", .{});
            break :blk abiTryOk(Result, abiUnion(abi.HostTcp_readOk, .EndOfStream));
        },
    };
    effect.setConversionElapsed(conversion_started);
    return result;
}

fn exportedTcpRead(args: abi.HostTcp_readArgs) callconv(.c) abi.HostTcp_readResult {
    return hostedTcpRead(activeHost(), args);
}

fn tcpReadFailure(err: tcp_effect.ReadError) abi.HostTcp_readResult {
    const Result = abi.HostTcp_readResult;
    const Union = abi.HostTcp_readErr;
    return abiTryErr(Result, switch (err) {
        .already_reading => abiUnion(Union, .AlreadyReading),
        .busy => abiUnion(Union, .Busy),
        .closed => abiUnion(Union, .Closed),
        .connection_reset => abiUnion(Union, .ConnectionReset),
        .invalid_max_bytes => |count| abiUnionPayload(Union, .InvalidMaxBytes, "invalid_max_bytes", count),
        .limit_exceeds_max => |limit| abiUnionPayload(Union, .LimitExceedsMax, "limit_exceeds_max", abi.HostTcp_readErrLimitExceedsMax{
            .requested = limit.requested,
            .max = limit.max,
        }),
        .read_failed => abiUnion(Union, .ReadFailed),
        .timeout => abiUnion(Union, .Timeout),
        .unavailable => abiUnion(Union, .Unavailable),
        .unexpected_eof => abiUnion(Union, .UnexpectedEof),
    });
}

fn hostedTcpWrite(host: *RocHost, args: abi.HostTcp_writeArgs) callconv(.c) abi.HostTcp_writeResult {
    const Result = abi.HostTcp_writeResult;
    const Union = abi.HostTcp_writeErr;
    enforcePhase(.tcp_connection_write);
    const bytes = args.bytes.items();
    var effect = EffectScope.begin("Tcp.Connection.write!", bytes.len);
    defer effect.end();
    defer args.decref(host);

    if (bytes.len > tcp_effect.max_write_bytes) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, Union.too_large);
    }

    const connection = tcp_connection_heap.get(args.connection.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, if (args.connection.* == INVALID_RESOURCE_TOKEN) Union.permission_denied else Union.unavailable);
    };

    const wait = tcpWaitTimeout(args.timeout);
    const external_started = observatoryMeasurementStart();
    const outcome = outcome: {
        const scope = if (wait.park_hint_ms != null) WaitScope.enter() else null;
        defer if (scope) |parked| parked.leave();
        const park = if (wait.park_hint_ms) |ms| AppTasks.observePark("tcp write", ms) else null;
        defer if (park) |token| AppTasks.observeResume(token, "tcp write");

        break :outcome tcp_effect.write(connection, wait.timeout, bytes);
    };
    effect.setExternalElapsed(external_started);

    return switch (outcome) {
        .ok => abiTryEmptyOk(Result),
        .err => |err| blk: {
            effect.setOutcome(.runtime_error);
            break :blk abiTryErr(Result, switch (err) {
                .already_writing => Union.already_writing,
                .broken_pipe => Union.broken_pipe,
                .closed => Union.closed,
                .connection_reset => Union.connection_reset,
                .timeout => Union.timeout,
                .too_large => Union.too_large,
                .unavailable => Union.unavailable,
                .write_failed => Union.write_failed,
            });
        },
    };
}

fn exportedTcpWrite(args: abi.HostTcp_writeArgs) callconv(.c) abi.HostTcp_writeResult {
    return hostedTcpWrite(activeHost(), args);
}

fn hostedTcpShutdownWrite(host: *RocHost, handle: *u64) callconv(.c) abi.HostTcp_shutdown_writeResult {
    const Result = abi.HostTcp_shutdown_writeResult;
    const Union = abi.HostTcp_shutdown_writeErr;
    enforcePhase(.tcp_connection_shutdown_write);
    var effect = EffectScope.begin("Tcp.Connection.shutdown_write!", 0);
    defer effect.end();
    defer releaseResourceBox(host, handle);

    const connection = tcp_connection_heap.get(handle.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, if (handle.* == INVALID_RESOURCE_TOKEN) Union.permission_denied else Union.unavailable);
    };

    return switch (tcp_effect.shutdownWrite(connection)) {
        .ok => abiTryEmptyOk(Result),
        .closed => blk: {
            effect.setOutcome(.runtime_error);
            break :blk abiTryErr(Result, Union.closed);
        },
        .shutdown_failed => blk: {
            effect.setOutcome(.runtime_error);
            break :blk abiTryErr(Result, Union.shutdown_failed);
        },
    };
}

fn exportedTcpShutdownWrite(handle: *u64) callconv(.c) abi.HostTcp_shutdown_writeResult {
    return hostedTcpShutdownWrite(activeHost(), handle);
}

fn hostedTcpClose(host: *RocHost, handle: *u64) callconv(.c) abi.HostTcp_closeResult {
    const Result = abi.HostTcp_closeResult;
    const Union = abi.HostTcp_closeErr;
    enforcePhase(.tcp_connection_close);
    var effect = EffectScope.begin("Tcp.Connection.close!", 0);
    defer effect.end();
    defer releaseResourceBox(host, handle);

    const connection = tcp_connection_heap.get(handle.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, if (handle.* == INVALID_RESOURCE_TOKEN) Union.permission_denied else Union.unavailable);
    };
    connection.closeNow();
    return abiTryEmptyOk(Result);
}

fn exportedTcpClose(handle: *u64) callconv(.c) abi.HostTcp_closeResult {
    return hostedTcpClose(activeHost(), handle);
}

/// Name a SQLite outcome in one effect's closed error union.
///
/// The host's own refusals are the negative `ERR_*` codes; anything else is a
/// code SQLite itself produced, and travels with the message it came with. A
/// union that has no variant for a host refusal cannot receive one, so those
/// arms are only compiled where they exist.
fn sqliteError(comptime Union: type, roc_host: *RocHost, err: i64, message: abi.RocStr) Union {
    const Names = @FieldType(Union, "tag");
    inline for (.{
        .{ "TooManyConnections", sqlite_effect.ERR_TOO_MANY_CONNECTIONS },
        .{ "TooManyStatements", sqlite_effect.ERR_TOO_MANY_STATEMENTS },
        .{ "MultipleStatements", sqlite_effect.ERR_MULTIPLE_STATEMENTS },
        .{ "ResultTooLarge", sqlite_effect.ERR_RESULT_TOO_LARGE },
        .{ "PathInvalid", sqlite_effect.ERR_PATH_INVALID },
        .{ "PermissionDenied", sqlite_effect.ERR_PERMISSION_DENIED },
        .{ "WorkerPoolFull", sqlite_effect.ERR_WORKER_POOL_FULL },
    }) |refusal| {
        if (comptime abiVariantName(Names, refusal[0]) != null) {
            if (err == refusal[1]) {
                message.decref(roc_host);
                return abiUnionNamed(Union, refusal[0]);
            }
        }
    }
    const failure: abi.HostSqlite_closeErrSqliteError = .{ .code = err, .message = message };
    return abiUnionPayload(Union, .SqliteError, "sqlite_error", failure);
}

fn sqliteEffectOutcome(err: i64) observatory.EffectOutcome {
    return switch (err) {
        sqlite_effect.ERR_TOO_MANY_CONNECTIONS,
        sqlite_effect.ERR_TOO_MANY_STATEMENTS,
        sqlite_effect.ERR_RESULT_TOO_LARGE,
        sqlite_effect.ERR_PATH_INVALID,
        sqlite_effect.ERR_PERMISSION_DENIED,
        sqlite_effect.ERR_WORKER_POOL_FULL,
        sqlite_effect.ERR_LIMIT_EXCEEDS_MAX,
        => .refused,
        else => .runtime_error,
    };
}

/// Hand one completed SQLite query across the seam.
fn sqliteQueryResult(
    roc_host: *RocHost,
    effect: *EffectScope,
    result: sqlite_effect.QueryOutcome,
) abi.HostSqlite_run_stmtResult {
    const Try = abi.HostSqlite_run_stmtResult;
    const Error = abi.HostSqlite_run_stmtErr;
    if (result.err != 0) {
        effect.setOutcome(sqliteEffectOutcome(result.err));
        const reason = switch (result.err) {
            sqlite_effect.ERR_COLUMN_NAME_NOT_UTF8 => column: {
                result.message.decref(roc_host);
                break :column abiUnionPayload(Error, .ColumnNameNotUtf8, "column_name_not_utf8", result.bad_text.column);
            },
            sqlite_effect.ERR_TEXT_NOT_UTF8 => text: {
                result.message.decref(roc_host);
                const location: abi.HostSqlite_run_stmtErrTextNotUtf8 = .{ .row = result.bad_text.row, .column = result.bad_text.column };
                break :text abiUnionPayload(Error, .TextNotUtf8, "text_not_utf8", location);
            },
            sqlite_effect.ERR_UNKNOWN_PARAMETER => abiUnionPayload(Error, .UnknownParameter, "unknown_parameter", result.message),
            else => sqliteError(Error, roc_host, result.err, result.message),
        };
        return abiTryErr(Try, reason);
    }
    result.message.decref(roc_host);
    return abiTryOk(Try, result.rows);
}

/// The `Sqlite` effects.
///
/// Each one waits: the query runs on zio's blocking pool and this coroutine
/// parks in `join()`, so the frame loop keeps running. The phase handling
/// mirrors `hostedHttpSend` -- the frame loop enters phases of its own while
/// this is parked, so the task must see its own phase again when the answer
/// arrives. Roc's own arguments are decref'd here; everything a worker reads
/// was copied out of them first.
fn sqliteExecution(phase: Phase) sqlite_effect.Execution {
    if (AppTasks.currentRuntime()) |runtime| return .{ .pool = runtime };
    return if (phase == .startup) .startup else .unavailable;
}

/// An on-disk database requires both the SQLite service and the scoped directory.
fn hostedSqliteOpen(args: abi.HostSqlite_openArgs) callconv(.c) abi.HostSqlite_openResult {
    const Result = abi.HostSqlite_openResult;
    const Error = abi.HostSqlite_openErr;
    const name = "Sqlite.Service.open!";
    enforcePhase(.sqlite_open);
    if (!authorityIsLive(args.authority)) return refuseEffect(Result, name, .{args});

    const disk = if (args.target.tag == .OnDisk) args.target.payload_on_disk() else null;
    const target: sqlite_effect.OpenTarget = if (disk) |*file| disk_target: {
        if (!authorityIsLive(file.dir.authority)) return refuseEffect(Result, name, .{args});
        break :disk_target .{ .disk = .{
            .root = file.dir.root.asSlice(),
            .prefix = file.dir.prefix.asSlice(),
            .path = file.path.asSlice(),
        } };
    } else .memory;
    const roc_host = activeHost();
    defer args.decref(roc_host);

    const mode: sqlite_effect.Mode = switch (args.mode) {
        .read_write_create => .read_write_create,
        .read_write => .read_write,
        .read_only => .read_only,
    };
    const path_len = if (disk) |*file| file.path.asSlice().len else 0;
    var effect = EffectScope.begin(name, path_len);
    defer effect.end();

    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("sqlite.open", 0);
    defer AppTasks.observeResume(park, "sqlite.open");
    const worker_started = observatoryMeasurementStart();
    const result = sqlite_effect.open(
        roc_host,
        sqliteExecution(scope.resumed),
        target,
        mode,
        args.busy_timeout_ms,
        args.max_result_bytes,
    );
    effect.setWorkerElapsed(worker_started);
    if (result.err != 0) {
        effect.setOutcome(sqliteEffectOutcome(result.err));
        if (result.limit) |limit| {
            result.message.decref(roc_host);
            return abiTryErr(Result, abiUnionPayload(Error, .LimitExceedsMax, "limit_exceeds_max", limit));
        }
        return abiTryErr(Result, sqliteError(Error, roc_host, result.err, result.message));
    }
    result.message.decref(roc_host);
    return abiTryOk(Result, result.db);
}

fn hostedSqliteClose(db_arg: *u64) callconv(.c) abi.HostSqlite_closeResult {
    const Result = abi.HostSqlite_closeResult;
    enforcePhase(.sqlite_database_close);
    var effect = EffectScope.begin("Sqlite.Database.close!", 0);
    defer effect.end();
    const roc_host = activeHost();
    defer releaseResourceBox(roc_host, db_arg);
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("sqlite.close", 0);
    defer AppTasks.observeResume(park, "sqlite.close");
    const worker_started = observatoryMeasurementStart();
    const result = sqlite_effect.close(roc_host, sqliteExecution(scope.resumed), db_arg);
    effect.setWorkerElapsed(worker_started);
    if (result.err != 0) {
        effect.setOutcome(sqliteEffectOutcome(result.err));
        return abiTryErr(Result, sqliteError(abi.HostSqlite_closeErr, roc_host, result.err, result.message));
    }
    result.message.decref(roc_host);
    return abiTryEmptyOk(Result);
}

fn hostedSqlitePrepare(db_arg: *u64, sql_arg: abi.RocStr) callconv(.c) abi.HostSqlite_prepareResult {
    const Result = abi.HostSqlite_prepareResult;
    enforcePhase(.sqlite_database_prepare);
    var effect = EffectScope.begin("Sqlite.Database.prepare!", sql_arg.asSlice().len);
    defer effect.end();
    const roc_host = activeHost();
    defer releaseResourceBox(roc_host, db_arg);
    defer sql_arg.decref(roc_host);
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("sqlite.prepare", 0);
    defer AppTasks.observeResume(park, "sqlite.prepare");
    const worker_started = observatoryMeasurementStart();
    const result = sqlite_effect.prepare(roc_host, sqliteExecution(scope.resumed), db_arg, sql_arg);
    effect.setWorkerElapsed(worker_started);
    if (result.err != 0) {
        effect.setOutcome(sqliteEffectOutcome(result.err));
        return abiTryErr(Result, sqliteError(abi.HostSqlite_prepareErr, roc_host, result.err, result.message));
    }
    result.message.decref(roc_host);
    return abiTryOk(Result, result.stmt);
}

fn hostedSqliteRunStmt(
    stmt_arg: *u64,
    bindings_arg: abi.RocList(abi.HostSqlite_run_stmtArg1),
) callconv(.c) abi.HostSqlite_run_stmtResult {
    enforcePhase(.sqlite_statement_query);
    var effect = EffectScope.begin("Sqlite.Statement.query!", 0);
    defer effect.end();
    const roc_host = activeHost();
    defer releaseResourceBox(roc_host, stmt_arg);
    defer abi.decrefListOf__AnonStruct_2782504baf739389(bindings_arg, roc_host);
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("sqlite.run", 0);
    defer AppTasks.observeResume(park, "sqlite.run");
    const worker_started = observatoryMeasurementStart();
    const result = sqlite_effect.runStmt(roc_host, sqliteExecution(scope.resumed), stmt_arg, bindings_arg);
    effect.setWorkerElapsed(worker_started);
    return sqliteQueryResult(roc_host, &effect, result);
}

fn hostedSqliteRunOnce(
    db_arg: *u64,
    sql_arg: abi.RocStr,
    bindings_arg: abi.RocList(abi.HostSqlite_run_stmtArg1),
) callconv(.c) abi.HostSqlite_run_onceResult {
    enforcePhase(.sqlite_database_query);
    var effect = EffectScope.begin("Sqlite.Database.query!", sql_arg.asSlice().len);
    defer effect.end();
    const roc_host = activeHost();
    defer releaseResourceBox(roc_host, db_arg);
    defer sql_arg.decref(roc_host);
    defer abi.decrefListOf__AnonStruct_2782504baf739389(bindings_arg, roc_host);
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("sqlite.run", 0);
    defer AppTasks.observeResume(park, "sqlite.run");
    const worker_started = observatoryMeasurementStart();
    const result = sqlite_effect.runOnce(roc_host, sqliteExecution(scope.resumed), db_arg, sql_arg, bindings_arg);
    effect.setWorkerElapsed(worker_started);
    return sqliteQueryResult(roc_host, &effect, result);
}

fn hostedSqliteExecScript(db_arg: *u64, sql_arg: abi.RocStr) callconv(.c) abi.HostSqlite_exec_scriptResult {
    const Result = abi.HostSqlite_exec_scriptResult;
    enforcePhase(.sqlite_database_execute_script);
    var effect = EffectScope.begin("Sqlite.Database.execute_script!", sql_arg.asSlice().len);
    defer effect.end();
    const roc_host = activeHost();
    defer releaseResourceBox(roc_host, db_arg);
    defer sql_arg.decref(roc_host);
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("sqlite.script", 0);
    defer AppTasks.observeResume(park, "sqlite.script");
    const worker_started = observatoryMeasurementStart();
    const result = sqlite_effect.execScript(roc_host, sqliteExecution(scope.resumed), db_arg, sql_arg);
    effect.setWorkerElapsed(worker_started);
    if (result.err != 0) {
        effect.setOutcome(sqliteEffectOutcome(result.err));
        return abiTryErr(Result, sqliteError(abi.HostSqlite_exec_scriptErr, roc_host, result.err, result.message));
    }
    result.message.decref(roc_host);
    return abiTryEmptyOk(Result);
}

var active_phase: Phase = .idle;

/// Enter a phase for one call, restoring the prior phase to preserve nesting.
const PhaseScope = struct {
    previous: Phase,
    previous_trace_owner: u32,
    trace_owner: u32,
    previous_span: u64,

    fn enter(phase: Phase) PhaseScope {
        const previous = active_phase;
        const previous_trace_owner = active_trace_owner;
        const trace_owner = if (previous == .idle and phase != .idle) beginTraceOwner() else active_trace_owner;
        const scope = PhaseScope{ .previous = previous, .previous_trace_owner = previous_trace_owner, .trace_owner = trace_owner, .previous_span = trace_span };
        active_phase = phase;
        return scope;
    }

    fn leave(self: PhaseScope) void {
        if (self.previous == .idle and self.trace_owner != 0) finishTraceOwner(self.trace_owner);
        active_phase = self.previous;
        active_trace_owner = self.previous_trace_owner;
        // A task started inside this call may have parked or finished and
        // cleared the span; the caller's records still belong to its call.
        trace_span = self.previous_span;
    }
};

/// The rejection a phase guard produced, recorded instead of aborting in tests.
const PhaseViolation = struct { operation: []const u8, allowed: PhaseSet, actual: Phase };
var last_phase_violation: ?PhaseViolation = null;

/// Name the phases an operation was allowed in, for a rejection message.
fn describePhases(allowed: PhaseSet, buffer: []u8) []const u8 {
    var written: usize = 0;
    var iterator = allowed.iterator();
    while (iterator.next()) |phase| {
        const separator = if (written == 0) "" else " or ";
        const printed = std.fmt.bufPrint(buffer[written..], "{s}{s}", .{ separator, phase.label() }) catch break;
        written += printed.len;
    }
    return buffer[0..written];
}

/// Refuse an operation reached from the wrong callback phase.
///
/// A blocking loader during a frame violates the frame-time contract, while a
/// draw outside `render!` reaches raylib outside its drawing scope. Both are
/// programming errors and abort in every non-test build.
///
/// Under `zig test` the violation is recorded rather than raised: the unit
/// tests call hosted effects directly, with no callback entered, and aborting
/// the runner would make the guard itself untestable.
fn enforcePhase(operation: PhaseOperation) void {
    const rule = effect_phase.ruleFor(operation);
    last_enforced_policy = rule.policy;
    const allowed = rule.policy.phases();
    if (allowed.contains(active_phase)) {
        // A draw summary counts accepted public Draw effects, including scope
        // changes and frame queries. It is a boundary-crossing summary, not a
        // claim about backend batches or GPU draw calls.
        if ((active_observatory != null or (builtin.is_test and observatory_task_detail)) and active_phase == .render and rule.policy == .render and std.mem.startsWith(u8, rule.name, "Draw.")) {
            observatory_draw_calls +|= 1;
        }
        return;
    }
    last_phase_violation = .{ .operation = rule.name, .allowed = allowed, .actual = active_phase };
    if (comptime builtin.is_test) return;
    var buffer: [160]u8 = undefined;
    var message_buffer: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&message_buffer, "roc-ray: {s} is only valid during {s}, but it was called during {s}.{s}", .{
        rule.name,
        describePhases(allowed, &buffer),
        active_phase.label(),
        rule.policy.suggestion(),
    }) catch "roc-ray: an effect was called during a phase that does not allow it";
    // Hosted effects run on the frame thread, which is the thread that stops
    // the recorder, so the recording can say how this run ended.
    traceAbruptEnd("error", null, "phase_violation", message);
    std.debug.panic("{s}", .{message});
}

test "every hosted operation accepts and refuses the phases of its policy" {
    const expected = std.EnumArray(effect_phase.Policy, []const Phase).init(.{
        .startup = &.{.startup},
        .render = &.{.render},
        .update = &.{ .startup, .update, .task },
        .load = &.{ .startup, .update, .task },
        .spawn = &.{ .update, .task },
        .constant_time = &.{ .startup, .update, .render, .task },
        .diagnostic = &.{ .startup, .update, .render, .task },
        .wait = &.{ .startup, .task },
        .frame_wait = &.{.task},
    });

    const previous_phase = active_phase;
    const previous_violation = last_phase_violation;
    const previous_draw_calls = observatory_draw_calls;
    defer {
        active_phase = previous_phase;
        last_phase_violation = previous_violation;
        observatory_draw_calls = previous_draw_calls;
    }

    for (std.enums.values(PhaseOperation)) |operation| {
        const rule = effect_phase.ruleFor(operation);
        const allowed = expected.get(rule.policy);
        for (std.enums.values(Phase)) |phase| {
            active_phase = phase;
            last_phase_violation = null;
            enforcePhase(operation);

            if (std.mem.indexOfScalar(Phase, allowed, phase) != null) {
                try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
            } else {
                const violation = last_phase_violation orelse return error.OperationWasNotRejected;
                try std.testing.expectEqualStrings(rule.name, violation.operation);
                try std.testing.expectEqual(phase, violation.actual);
                try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(allowed)));
            }
        }
    }
}

test "draw summary counts accepted public draw boundary calls only" {
    const previous = observatory_draw_calls;
    defer observatory_draw_calls = previous;
    const previous_detail = observatory_task_detail;
    defer observatory_task_detail = previous_detail;
    observatory_task_detail = true;
    observatory_draw_calls = 0;
    const phase = PhaseScope.enter(.render);
    defer phase.leave();

    enforcePhase(.draw_circle);
    const effect = EffectScope.begin("Draw.circle!", 0);
    defer effect.end();
    enforcePhase(.draw_frame_read_size);
    enforcePhase(.trace_mark);
    try std.testing.expectEqual(@as(u64, 2), observatory_draw_calls);
}

const TRACE_LABEL_MAX_BYTES: usize = 255;
const TRACE_ZONE_DEPTH: usize = 64;
const TRACE_TRACK_CAPACITY: usize = tasks_mod.max_live_tasks + 2;

const TraceZoneEntry = struct {
    token: u64,
    /// `seq` of this zone's `begin` record in `trace`, or zero.
    seq: u64 = 0,
    started_ns: u64,
    parked_ns: u64 = 0,
    label_len: u8,
    label: [TRACE_LABEL_MAX_BYTES]u8,
};
const TraceTrack = struct {
    owner: u32 = 0,
    depth: u8 = 0,
    cancelling: bool = false,
    zones: [TRACE_ZONE_DEPTH]TraceZoneEntry = undefined,
};
var trace_tracks: [TRACE_TRACK_CAPACITY]TraceTrack = @as([TRACE_TRACK_CAPACITY]TraceTrack, @splat(.{}));
var active_trace_owner: u32 = 0;
var next_trace_owner: u32 = 1;
var next_trace_token: u32 = 1;
var last_trace_violation: ?[]const u8 = null;
const TaskTraceOwner = struct { task_id: u64 = 0, owner: u32 = 0 };
var task_trace_owners: [tasks_mod.max_live_tasks]TaskTraceOwner = @as([tasks_mod.max_live_tasks]TaskTraceOwner, @splat(.{}));

/// The `begin` record of each live task's run, kept until its `end`.
const TaskRun = struct { task_id: u64 = 0, seq: u64 = 0, started_ns: u64 = 0 };
var task_runs: [tasks_mod.max_live_tasks]TaskRun = @as([tasks_mod.max_live_tasks]TaskRun, @splat(.{}));

fn rememberTaskRun(task_id: u64, seq: u64, started_ns: u64) void {
    for (&task_runs) |*entry| if (entry.task_id == 0) {
        entry.* = .{ .task_id = task_id, .seq = seq, .started_ns = started_ns };
        return;
    };
}

fn takeTaskRun(task_id: u64) TaskRun {
    for (&task_runs) |*entry| if (entry.task_id == task_id) {
        const run = entry.*;
        entry.* = .{};
        return run;
    };
    return .{};
}

fn rememberTaskTraceOwner(task_id: u64, owner: u32) void {
    if (task_id == 0) return;
    for (&task_trace_owners) |*entry| if (entry.task_id == 0) {
        entry.* = .{ .task_id = task_id, .owner = owner };
        return;
    };
    traceProgrammerError("no bounded task annotation owner slot is available");
}

fn forgetTaskTraceOwner(task_id: u64) void {
    for (&task_trace_owners) |*entry| if (entry.task_id == task_id) {
        entry.* = .{};
        return;
    };
}

fn abortTaskTraceOwner(task_id: u64, session: *observatory.Session) void {
    for (&task_trace_owners) |*mapping| {
        if (mapping.task_id != task_id) continue;
        const track = traceTrack(mapping.owner, false) orelse {
            mapping.* = .{};
            return;
        };
        const ended_ns = traceNowNs();
        while (track.depth != 0) {
            const entry = &track.zones[track.depth - 1];
            const durations = traceZoneDurations(entry.started_ns, entry.parked_ns, ended_ns);
            _ = session.recordAnnotation(.{
                .cycle = observatory_cycle,
                .timestamp_ns = ended_ns,
                .phase = @backingInt(Phase.task),
                .kind = .zone_abort,
                .name = entry.label[0..entry.label_len],
                .integer = @bitCast(entry.token),
                .wall_ns = durations.wall,
                .active_ns = durations.active,
                .parked_ns = durations.parked,
                .seq = traceZoneEnd(entry, ended_ns, durations, true),
            });
            track.depth -= 1;
        }
        // Keep the bounded track until cancellation has unwound the Roc task.
        // Cleanup may call `Trace.end!` for the zones just recorded as aborted;
        // those calls acknowledge cancellation rather than double-end a zone.
        track.cancelling = true;
        mapping.* = .{};
        return;
    }
}

fn traceProgrammerError(message: []const u8) void {
    last_trace_violation = message;
    if (!builtin.is_test) std.debug.panic("roc-ray: invalid Trace annotation: {s}", .{message});
}

fn beginTraceOwner() u32 {
    const owner = next_trace_owner;
    next_trace_owner +%= 1;
    if (next_trace_owner == 0) next_trace_owner = 1;
    active_trace_owner = owner;
    return owner;
}

fn traceTrack(owner: u32, create: bool) ?*TraceTrack {
    for (&trace_tracks) |*track| if (track.owner == owner) return track;
    if (!create) return null;
    for (&trace_tracks) |*track| {
        if (track.owner == 0) {
            track.owner = owner;
            track.depth = 0;
            track.cancelling = false;
            return track;
        }
    }
    traceProgrammerError("no bounded annotation track is available");
    return null;
}

fn finishTraceOwner(owner: u32) void {
    const track = traceTrack(owner, false) orelse return;
    if (track.depth != 0) traceProgrammerError("an annotation zone escaped its callback or task body");
    track.owner = 0;
    track.depth = 0;
    track.cancelling = false;
}

/// Charge one completed wait to every open zone for its callback/task owner.
/// Nested zones intentionally receive the same parked interval.
fn chargeTraceParked(owner: u32, duration_ns: u64) void {
    const track = traceTrack(owner, false) orelse return;
    for (track.zones[0..track.depth]) |*zone| zone.parked_ns +|= duration_ns;
}

fn traceZoneDurations(started_ns: u64, parked_ns: u64, ended_ns: u64) struct { wall: u64, active: u64, parked: u64 } {
    const wall = ended_ns -| started_ns;
    const parked = @min(parked_ns, wall);
    return .{ .wall = wall, .active = wall - parked, .parked = parked };
}

fn activeTraceZoneToken() u64 {
    const track = traceTrack(active_trace_owner, false) orelse return 0;
    if (track.depth == 0) return 0;
    return track.zones[track.depth - 1].token;
}

fn validateTraceLabel(label: abi.RocStr) bool {
    const bytes = label.asSlice();
    if (bytes.len > TRACE_LABEL_MAX_BYTES) {
        traceProgrammerError("annotation labels must be at most 255 UTF-8 bytes");
        return false;
    }
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        traceProgrammerError("annotation labels must be valid UTF-8");
        return false;
    }
    return true;
}

fn traceNowNs() u64 {
    if (observatory_origin_ns == 0) return 0;
    return @intCast(@max(std.Io.Clock.awake.now(mainThreadIo()).nanoseconds - observatory_origin_ns, 0));
}

var observatory_test_clock: ?*const fn () i96 = null;

fn observatoryAwakeNs() i96 {
    if (observatory_test_clock) |clock| return clock();
    return std.Io.Clock.awake.now(mainThreadIo()).nanoseconds;
}

/// Start an automatic Observatory interval only while a sink is installed.
/// This keeps the recorder's automatic clock sampling off every ordinary run.
fn observatoryMeasurementStart() i96 {
    if (active_observatory == null) return 0;
    return observatoryAwakeNs();
}

/// Start a high-volume sub-interval only when standard/full detail admits it.
fn observatoryDetailMeasurementStart() i96 {
    if (!observatory_task_detail) return 0;
    return observatoryMeasurementStart();
}

fn observatoryMeasurementElapsed(started_ns: i96) u64 {
    if (started_ns == 0 or active_observatory == null) return 0;
    return @intCast(@max(observatoryAwakeNs() - started_ns, 0));
}

/// Add one record the app made to the unified sequence, with `scope` set to
/// `app`. It carries the span of the entrypoint call that made it. App
/// records are kept at every detail level.
fn traceApp(timestamp_ns: u64, phase: observatory.TracePhase, name: []const u8, span: u64, duration_ns: ?u64, payload: []const u8) u64 {
    const session = active_observatory orelse return 0;
    return session.recordTrace(.{
        .level = .summary,
        .cycle = observatory_cycle,
        .timestamp_ns = timestamp_ns,
        .scope = .app,
        .phase = phase,
        .name = name,
        .span = span,
        .duration_ns = duration_ns,
        .payload = payload,
    });
}

const trace_unit_names = [_][]const u8{ "bytes", "count", "nanoseconds", "microseconds", "milliseconds", "ratio" };

/// Record a mark or a sample in `annotations`, and as an app `point` in
/// `trace` named by its label. Zones record their own `begin` and `end`.
fn traceEmit(kind: observatory.AnnotationKind, label: []const u8, integer: i64, real: f64, unit: u8) void {
    const session = active_observatory orelse return;
    const now = traceNowNs();
    var buffer: [96]u8 = undefined;
    var json = TraceJson.init(&buffer);
    if (trace_payloads_wanted) switch (kind) {
        .sample_i64 => json.print("{{\"value\":{d},\"unit\":\"{s}\"}}", .{ integer, trace_unit_names[unit] }),
        .sample_f64 => json.print("{{\"value\":{d},\"unit\":\"{s}\"}}", .{ real, trace_unit_names[unit] }),
        .mark, .zone_begin, .zone_end, .zone_abort => {},
    };
    const seq = switch (kind) {
        .mark, .sample_i64, .sample_f64 => traceApp(now, .point, label, trace_span, null, json.text()),
        .zone_begin, .zone_end, .zone_abort => 0,
    };
    _ = session.recordAnnotation(.{
        .cycle = observatory_cycle,
        .timestamp_ns = now,
        .phase = @backingInt(active_phase),
        .kind = kind,
        .name = label,
        .integer = integer,
        .real = real,
        .unit = unit,
        .seq = seq,
    });
}

/// The `end` record of a zone: its payload splits the wall time in `dur_ns`
/// into time running and time parked in waits.
fn traceZoneEnd(entry: *const TraceZoneEntry, ended_ns: u64, durations: anytype, aborted: bool) u64 {
    var buffer: [128]u8 = undefined;
    var json = TraceJson.init(&buffer);
    if (trace_payloads_wanted) json.print("{{\"active_ns\":{d},\"parked_ns\":{d}{s}}}", .{ durations.active, durations.parked, if (aborted) ",\"aborted\":true" else "" });
    return traceApp(ended_ns, .end, entry.label[0..entry.label_len], entry.seq, durations.wall, json.text());
}

fn observeHostResource(event: host_resource.Observation) u64 {
    observatory_cycle_counts.resource +|= 1;
    // Per-use volume is already represented by the cycle counter. Persist
    // only lifecycle and capacity transitions at standard/full detail.
    if (event.operation == .use) return 0;
    if (!observatory_task_detail) return 0;
    const now = traceNowNs();
    const session = active_observatory orelse return now;
    const private_id = switch (event.operation) {
        .create => resourceCorrelation(event.subject_id, true),
        .saturation => 0,
        .retire, .destroy, .use, .reuse => resourceCorrelation(event.subject_id, false),
    };
    if (event.subject_id != 0 and private_id == 0) {
        session.noteLoss(.resource_lifecycle, 1);
        return now;
    }
    _ = session.recordResource(.{
        .cycle = observatory_cycle,
        .timestamp_ns = now,
        .seq = switch (event.operation) {
            inline else => |operation| traceInternal("resource." ++ @tagName(operation), private_id, "{{\"kind\":\"{s}\",\"active\":{d},\"high_water\":{d}}}", .{ @tagName(event.kind), event.active, event.high_water }),
        },
        .kind = @backingInt(event.operation),
        .subject_id = private_id,
        .duration_ns = if (event.retired_at != 0) now -| event.retired_at else 0,
        .value_a = @intCast(event.active),
        .value_b = @intCast(event.high_water),
        .name = @tagName(event.kind),
    });
    if (event.operation == .destroy) forgetResourceCorrelation(event.subject_id);
    return now;
}

fn observeCommandQueue(event: cmd_effect.QueueObservation) u64 {
    observatory_cycle_counts.queue +|= 1;
    if (!observatory_task_detail) return 0;
    const now = traceNowNs();
    const session = active_observatory orelse return now;
    _ = session.recordQueue(.{
        .cycle = observatory_cycle,
        .timestamp_ns = now,
        .kind = @backingInt(event.operation),
        .subject_id = @intCast(event.high_water),
        .parent_id = @intCast(event.capacity),
        .duration_ns = if (event.oldest_at != 0) now -| event.oldest_at else 0,
        .value_a = @intCast(event.current),
        .value_b = @intCast(event.capacity),
        .seq = traceQueueOperation(event.operation, .cmd_children, now, event.operation != .release, 1, @intCast(event.current), @intCast(event.capacity)),
        .name = "cmd children",
        .producer = switch (event.operation) {
            .release => .host_worker,
            .reserve, .saturation => .frame_thread,
        },
    });
    return now;
}

fn observeCaptureQueue(event: capture.StillBudget.QueueObservation) u64 {
    observatory_cycle_counts.queue +|= 1;
    if (!observatory_task_detail) return 0;
    const now = traceNowNs();
    const session = active_observatory orelse return now;
    _ = session.recordQueue(.{
        .cycle = observatory_cycle,
        .timestamp_ns = now,
        .kind = @backingInt(event.operation),
        .subject_id = event.high_water,
        .parent_id = event.capacity,
        .duration_ns = if (event.oldest_at != 0) now -| event.oldest_at else 0,
        .value_a = event.current,
        .value_b = event.amount,
        .seq = traceQueueOperation(event.operation, .capture_still_bytes, now, event.operation != .release, event.amount, event.current, event.capacity),
        .name = "capture still bytes",
        .producer = switch (event.operation) {
            .release => .host_worker,
            .reserve, .saturation => .frame_thread,
        },
    });
    return now;
}

fn observeStdioQueue(event: stdio_effect.QueueObservation) void {
    observatory_cycle_counts.queue +|= 1;
    if (!observatory_task_detail) return;
    const session = active_observatory orelse return;
    const at: i96 = @intCast(event.timestamp_ns);
    _ = session.recordQueue(.{
        .cycle = observatory_cycle,
        .timestamp_ns = @intCast(@max(at - observatory_origin_ns, 0)),
        .kind = @backingInt(event.operation),
        .subject_id = event.high_water,
        .parent_id = event.capacity_bytes,
        .duration_ns = if (event.oldest_at_ns != 0) event.timestamp_ns -| event.oldest_at_ns else 0,
        .value_a = event.current,
        .value_b = event.amount,
        // The stream calls this observer while it holds its mutex, so the
        // sequence number is taken under the lock that guards the ring.
        .seq = traceQueueOperation(event.operation, if (event.stream == 0) .stdout else .stderr, @intCast(@max(at - observatory_origin_ns, 0)), event.operation != .release, event.amount, event.current, event.capacity_bytes),
        .name = if (event.stream == 0) "stdio stdout bytes" else "stdio stderr bytes",
        .producer = switch (event.operation) {
            .release => .host_worker,
            .reserve, .saturation => .frame_thread,
        },
    });
}

fn observeInputQueue(event: raylib.InputQueueObservation) u64 {
    observatory_cycle_counts.queue +|= 1;
    if (!observatory_task_detail) return 0;
    const now = traceNowNs();
    const session = active_observatory orelse return now;
    _ = session.recordQueue(.{
        .cycle = observatory_cycle,
        .timestamp_ns = now,
        .kind = @backingInt(event.operation),
        .subject_id = event.high_water,
        .parent_id = event.capacity,
        .duration_ns = if (event.oldest_at != 0) now -| event.oldest_at else 0,
        .value_a = event.current,
        .value_b = event.amount,
        .seq = traceQueueOperation(event.operation, switch (event.buffer) {
            .hardware_events => .input_hardware_events,
            .virtual_events => .input_virtual_events,
            .text_codepoints => .input_text_codepoints,
        }, now, true, event.amount, event.current, event.capacity),
        .name = switch (event.buffer) {
            .hardware_events => "input hardware events",
            .virtual_events => "input virtual events",
            .text_codepoints => "input text codepoints",
        },
    });
    return now;
}

/// Record a lossy interval overflow distinctly from queue saturation. The
/// source only exposes that at least one item was lost, not an invented count.
fn recordInputOverflow(name: []const u8, retained: usize) void {
    const session = active_observatory orelse return;
    if (!observatory_task_detail) return;
    _ = session.recordQueue(.{
        .cycle = observatory_cycle,
        .timestamp_ns = traceNowNs(),
        .kind = 3,
        .value_a = @intCast(retained),
        .value_b = 1,
        .name = name,
    });
}

/// `seq` of the `begin` record of the entrypoint call the frame thread is
/// inside, or zero between calls. It follows the code that is running: a
/// waiting effect clears it when its task parks and restores it on resume, so
/// a record always names the `init!`, `update!`, `render!`, or task run that
/// made it.
var trace_span: u64 = 0;
/// Whether host-internal steps are recorded (`--host-stats-detail=debug`).
var trace_debug_detail: bool = false;
/// Whether `trace.payload` is stored or hashed, so worth building.
var trace_payloads_wanted: bool = false;
/// What is kept of a value the app or its user supplied.
var trace_payload_setting: observatory.Payloads = .none;
/// How the run ended, reported by `run.end`: `exit` for an orderly end,
/// `error` for a run the host gave up on.
var trace_ending: []const u8 = "exit";
/// What brought the end about, reported by `teardown.begin` and `run.end`.
var trace_end_reason: []const u8 = "host_returned";
/// Where in its cycle the frame loop stopped. See `traceTeardownBegin`.
var trace_end_at: []const u8 = "startup";
/// The live task whose cancellation is unwinding, so its `task.run` end can
/// say it was cancelled.
var trace_cancelling_task: u64 = 0;
/// Whether the key script held or tapped a key on the previous cycle, so the
/// cycle that hands the keyboard back is recorded as a step too.
var spec_keys_scripted: bool = false;
/// Tasks whose messages the next `update!` receives, in delivery order.
var trace_pending_delivery: []const u64 = &.{};
/// `seq` of the `end` record of the entrypoint call that returned last, which
/// the matching `callback_summaries` row stores so the two join.
var last_entry_end_seq: u64 = 0;
/// `seq` of the `end` record of the task run that ended last.
var last_task_run_end_seq: u64 = 0;
/// Policy of the effect whose phase guard ran last. `EffectScope.begin`
/// follows every guard, and uses it to tell an effect that takes time from
/// one that returns at once.
var last_enforced_policy: effect_phase.Policy = .update;
/// Frame-thread scratch for the one large payload, an `update!` input.
var trace_input_scratch: [32 * 1024]u8 = undefined;

/// Bounded JSON text for one `trace.payload`. Overflow is never silent:
/// `text` then returns an object saying the payload did not fit.
const TraceJson = struct {
    buffer: []u8,
    len: usize = 0,
    overflow: bool = false,

    fn init(buffer: []u8) TraceJson {
        return .{ .buffer = buffer };
    }

    fn raw(self: *TraceJson, bytes: []const u8) void {
        if (self.overflow or bytes.len > self.buffer.len - self.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buffer[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
    }

    fn print(self: *TraceJson, comptime format: []const u8, args: anytype) void {
        if (self.overflow) return;
        const written = std.fmt.bufPrint(self.buffer[self.len..], format, args) catch {
            self.overflow = true;
            return;
        };
        self.len += written.len;
    }

    /// A JSON string. The bytes are UTF-8 from a `RocStr` or a host constant.
    fn string(self: *TraceJson, bytes: []const u8) void {
        self.raw("\"");
        var start: usize = 0;
        for (bytes, 0..) |byte, index| {
            if (byte >= 0x20 and byte != '"' and byte != '\\') continue;
            self.raw(bytes[start..index]);
            switch (byte) {
                '"' => self.raw("\\\""),
                '\\' => self.raw("\\\\"),
                '\n' => self.raw("\\n"),
                '\r' => self.raw("\\r"),
                '\t' => self.raw("\\t"),
                else => self.print("\\u{x:0>4}", .{byte}),
            }
            start = index + 1;
        }
        self.raw(bytes[start..]);
        self.raw("\"");
    }

    /// A finite number, or `null`: JSON has no NaN or infinity.
    fn float(self: *TraceJson, value: f64) void {
        if (std.math.isFinite(value)) self.print("{d}", .{value}) else self.raw("null");
    }

    fn text(self: *const TraceJson) []const u8 {
        return if (self.overflow) "{\"too_long\":true}" else self.buffer[0..self.len];
    }
};

test "trace payload JSON escapes text and reports overflow" {
    var buffer: [64]u8 = undefined;
    var json = TraceJson.init(&buffer);
    json.raw("{\"t\":");
    json.string("a\"b\\c\n\x01");
    json.raw(",\"f\":");
    json.float(1.5);
    json.raw(",\"n\":");
    json.float(std.math.nan(f64));
    json.raw("}");
    try std.testing.expectEqualStrings("{\"t\":\"a\\\"b\\\\c\\n\\u0001\",\"f\":1.5,\"n\":null}", json.text());

    var small: [8]u8 = undefined;
    var overflowing = TraceJson.init(&small);
    overflowing.string("far too long for eight bytes");
    try std.testing.expectEqualStrings("{\"too_long\":true}", overflowing.text());
}

/// Add one host record to the unified sequence, at the point of effect.
/// Returns its sequence number, or zero when nothing records it.
fn traceAt(
    level: observatory.TraceLevel,
    timestamp_ns: u64,
    phase: observatory.TracePhase,
    name: []const u8,
    span: u64,
    subject: u64,
    duration_ns: ?u64,
    payload: []const u8,
) u64 {
    return traceRecord(level, timestamp_ns, phase, name, span, subject, duration_ns, payload, false);
}

/// As `traceAt`, for a payload that states a fact about the host itself and
/// holds nothing the app or its user supplied: how a call ended, which queue
/// moved, why the run stopped. Such a payload is stored whatever the payload
/// setting, so a capture made with `none` can still be checked against a
/// model of the host.
fn traceFactAt(
    level: observatory.TraceLevel,
    timestamp_ns: u64,
    phase: observatory.TracePhase,
    name: []const u8,
    span: u64,
    subject: u64,
    duration_ns: ?u64,
    payload: []const u8,
) u64 {
    return traceRecord(level, timestamp_ns, phase, name, span, subject, duration_ns, payload, true);
}

fn traceRecord(
    level: observatory.TraceLevel,
    timestamp_ns: u64,
    phase: observatory.TracePhase,
    name: []const u8,
    span: u64,
    subject: u64,
    duration_ns: ?u64,
    payload: []const u8,
    keep_payload: bool,
) u64 {
    const session = active_observatory orelse return 0;
    return session.recordTrace(.{
        .level = level,
        .cycle = observatory_cycle,
        .timestamp_ns = timestamp_ns,
        .phase = phase,
        .name = name,
        .span = span,
        .subject = subject,
        .duration_ns = duration_ns,
        .payload = payload,
        .keep_payload = keep_payload,
    });
}

/// A host instant inside the current entrypoint call, if any.
fn tracePoint(level: observatory.TraceLevel, name: []const u8, subject: u64, payload: []const u8) u64 {
    if (active_observatory == null) return 0;
    return traceAt(level, traceNowNs(), .point, name, trace_span, subject, null, payload);
}

/// One host-internal step, recorded only at debug detail.
fn traceInternal(name: []const u8, subject: u64, comptime format: []const u8, args: anytype) u64 {
    if (!trace_debug_detail) return 0;
    var buffer: [256]u8 = undefined;
    var json = TraceJson.init(&buffer);
    if (format.len != 0) json.print(format, args);
    return traceFactAt(.debug, traceNowNs(), .point, name, trace_span, subject, null, json.text());
}

/// End the recording of a run that is about to stop on a Roc crash: write
/// `run.end`, then drain and finalize, so the capture is a complete account
/// of a run that crashed rather than one cut short. Roc code runs only on
/// the frame thread, which is the thread that stops the writer.
fn traceCrashEnd(message: []const u8) void {
    traceAbruptEnd("crash", 1, "roc_crashed", message);
}

/// End the recording of a run that stops here, with no teardown: `crash` for
/// a Roc crash the host caught, `error` for a run the host gives up on, such
/// as an effect called in a phase that does not allow it. The spans open at
/// this point stay open, which is how a reader tells this from an orderly
/// end. `exit_code` is null when the host does not choose the exit status:
/// it panics, and the operating system names the status of that.
fn traceAbruptEnd(comptime ending: []const u8, exit_code: ?u8, comptime reason: []const u8, message: []const u8) void {
    const session = active_observatory orelse return;
    var buffer: [512]u8 = undefined;
    var json = TraceJson.init(&buffer);
    json.raw("{\"ending\":\"" ++ ending ++ "\"");
    if (exit_code) |code| json.print(",\"exit_code\":{d}", .{code}) else json.raw(",\"exit_code\":null");
    json.raw(",\"reason\":\"" ++ reason ++ "\",\"message\":");
    json.string(message[0..@min(message.len, 300)]);
    json.raw("}");
    _ = session.recordTrace(.{ .level = .summary, .cycle = observatory_cycle, .timestamp_ns = traceNowNs(), .name = "run.end", .span = trace_span, .payload = json.text(), .keep_payload = true });
    active_observatory = null;
    session.setApplicationOutcome(ending);
    _ = session.stop();
}

/// The bounded facilities whose movements debug detail records. The number
/// is the record's `subject`, so a queue stays identifiable without payloads.
const TraceQueue = enum(u8) {
    stdout = 1,
    stderr = 2,
    task_pending = 3,
    task_staged = 4,
    cmd_children = 5,
    capture_still_bytes = 6,
    input_hardware_events = 7,
    input_virtual_events = 8,
    input_text_codepoints = 9,
};

/// One movement of a bounded queue: `reserve`, `release`, `saturation`, or
/// `overflow`. A host worker has no entrypoint call, so its records carry no
/// span; pass the time it sampled under its own lock.
fn traceQueue(comptime operation: []const u8, queue: TraceQueue, timestamp_ns: u64, on_frame_thread: bool, amount: u64, current: u64, capacity: u64) u64 {
    if (!trace_debug_detail) return 0;
    var buffer: [160]u8 = undefined;
    var json = TraceJson.init(&buffer);
    json.print("{{\"queue\":\"{s}\",\"amount\":{d},\"current\":{d},\"capacity\":{d}}}", .{ @tagName(queue), amount, current, capacity });
    return traceFactAt(.debug, timestamp_ns, .point, "queue." ++ operation, if (on_frame_thread) trace_span else 0, @backingInt(queue), null, json.text());
}

fn traceQueueOperation(operation: anytype, queue: TraceQueue, timestamp_ns: u64, on_frame_thread: bool, amount: u64, current: u64, capacity: u64) u64 {
    return switch (@backingInt(operation)) {
        0 => traceQueue("reserve", queue, timestamp_ns, on_frame_thread, amount, current, capacity),
        1 => traceQueue("release", queue, timestamp_ns, on_frame_thread, amount, current, capacity),
        else => traceQueue("saturation", queue, timestamp_ns, on_frame_thread, amount, current, capacity),
    };
}

/// One stage of host teardown, named as in `models/host_teardown.qnt`.
fn traceTeardown(comptime stage: []const u8) void {
    _ = traceInternal("teardown." ++ stage, 0, "", .{});
}

/// Stands for "raylib ended the loop" until the loop knows which of the close
/// button and the exit key it was. Compared by address, never recorded.
const window_ended_loop: []const u8 = "window";

/// The frame loop is stopping: what brought that about, and where in its
/// cycle it stops.
///
/// `at` is `startup` before the first cycle, `between_cycles` once a cycle is
/// whole and before the next one pumps its tasks, `before_update` after this
/// cycle's tasks ran and their messages were staged and before `update!` was
/// called, and `update` or `render` when that callback asked to exit. Messages
/// staged for an `update!` that is never called are dropped, which only a stop
/// at `before_update` can cause.
fn stopLoop(reason: []const u8, at: []const u8) void {
    trace_end_reason = reason;
    trace_end_at = at;
}

/// The first teardown record: why the frame loop stopped, and where.
fn traceTeardownBegin() void {
    _ = traceInternal("teardown.begin", 0, "{{\"reason\":\"{s}\",\"at\":\"{s}\"}}", .{ trace_end_reason, trace_end_at });
}

/// One thing the host's harness did to a run: a scripted key, text, drop or
/// close request, a frame limit reached, or the standing differences of a
/// headless run. A run its user drives has none of these.
///
/// The payload names the step and its arguments. It is the harness's own
/// script, not something the app or its user supplied, so it is kept whatever
/// the payload setting, and recorded at every detail level.
fn traceSpecStep(cycle: u64, comptime format: []const u8, args: anytype) void {
    if (active_observatory == null) return;
    var buffer: [512]u8 = undefined;
    var json = TraceJson.init(&buffer);
    json.print(format, args);
    traceSpecStepPayload(cycle, json.text());
}

fn traceSpecStepPayload(cycle: u64, payload: []const u8) void {
    const session = active_observatory orelse return;
    _ = session.recordTrace(.{ .level = .summary, .cycle = cycle, .timestamp_ns = traceNowNs(), .name = "spec.step", .span = trace_span, .payload = payload, .keep_payload = true });
}

/// A keyboard raylib does not watch pressed the exit key, and the host ends
/// the loop for it after this cycle's messages were staged. A hardware press
/// ends the loop between cycles instead, so under a key script this is a
/// step a run its user drives does not take, and is recorded as one. An
/// app's own `Keys.set_source!` takes the same path in any run; `at` on
/// `teardown.begin` records it there.
fn traceVirtualExitKey(options: RuntimeOptions, cycle: u64, staged: usize) void {
    if (options.key_script == null) return;
    traceSpecStep(cycle, "{{\"step\":\"exit_key\",\"cycle\":{d},\"key\":{d},\"staged\":{d}}}", .{ cycle, active_exit_key, staged });
}

/// One call of an app entrypoint: a `begin` record now, an `end` when it
/// returns. Records made in between carry this call's `seq` as their `span`.
const TraceEntry = struct {
    name: []const u8,
    subject: u64,
    seq: u64,
    previous_span: u64,
    started_ns: u64,

    fn enter(name: []const u8, subject: u64, payload: []const u8) TraceEntry {
        if (active_observatory == null) return .{ .name = name, .subject = subject, .seq = 0, .previous_span = trace_span, .started_ns = 0 };
        const now = traceNowNs();
        const seq = traceAt(.summary, now, .begin, name, trace_span, subject, null, payload);
        const entry = TraceEntry{ .name = name, .subject = subject, .seq = seq, .previous_span = trace_span, .started_ns = now };
        trace_span = seq;
        return entry;
    }

    /// Returns the `seq` of the `end` record.
    fn leave(self: TraceEntry, payload: []const u8) u64 {
        trace_span = self.previous_span;
        if (active_observatory == null or self.seq == 0) return 0;
        const now = traceNowNs();
        return traceFactAt(.summary, now, .end, self.name, self.seq, self.subject, now -| self.started_ns, payload);
    }
};

/// The result of an entrypoint call as an `end` payload.
fn traceOutcomePayload(buffer: []u8, failed: bool, code: i64, draws: ?u64) []const u8 {
    if (active_observatory == null) return "";
    var json = TraceJson.init(buffer);
    if (failed) json.print("{{\"outcome\":\"exit\",\"code\":{d}", .{code}) else json.raw("{\"outcome\":\"ok\"");
    if (draws) |count| json.print(",\"draws\":{d}", .{count});
    json.raw("}");
    return json.text();
}

/// What `update!` was given, as its `begin` payload: the values that differ
/// from run to run. The model and the task messages are Roc values the host
/// cannot read; `delivered` names the tasks whose messages arrive, in order.
fn traceUpdateInputPayload(input: *const InputFromHost) []const u8 {
    if (!trace_payloads_wanted) return "";
    var json = TraceJson.init(&trace_input_scratch);
    json.print("{{\"cycle\":{d},\"simulation_ns\":{d},\"monotonic_ns\":{d},\"elapsed_s\":", .{
        input.time.cycle_count,
        input.time.simulation_nanos,
        input.time.monotonic_nanos,
    });
    json.float(input.time.elapsed_seconds);
    json.print(",\"window\":{{\"w\":{d},\"h\":{d},\"focus\":\"{s}\",\"minimization\":\"{s}\",\"close\":\"{s}\"}}", .{
        input.window.size.width,
        input.window.size.height,
        @tagName(input.window.focus),
        @tagName(input.window.minimization),
        @tagName(input.window.close_requested),
    });
    // Each pair is a raylib key code and its packed state byte; keys at rest
    // are left out.
    json.raw(",\"keys\":[");
    var first = true;
    for (input.devices.keys.items(), 0..) |state, code| {
        if (state == 0) continue;
        json.print("{s}[{d},{d}]", .{ if (first) "" else ",", code, state });
        first = false;
    }
    json.raw("],\"text\":");
    json.string(input.devices.text_input.asSlice());
    json.raw(",\"mouse\":{\"x\":");
    json.float(input.devices.mouse.x);
    json.raw(",\"y\":");
    json.float(input.devices.mouse.y);
    json.raw(",\"wheel_y\":");
    json.float(input.devices.mouse.wheel_y);
    json.raw(",\"buttons\":[");
    first = true;
    for (input.devices.mouse.buttons.items(), 0..) |state, code| {
        if (state == 0) continue;
        json.print("{s}[{d},{d}]", .{ if (first) "" else ",", code, state });
        first = false;
    }
    json.print("]}},\"events\":{d},\"dropped\":{d},\"delivered\":[", .{ input.devices.events.len(), input.dropped.len() });
    for (trace_pending_delivery, 0..) |task_id, index| json.print("{s}{d}", .{ if (index == 0) "" else ",", task_id });
    json.raw("]}");
    return json.text();
}

/// Brackets one hosted call after its phase check. `copied_bytes` counts bytes
/// copied across the boundary when the entry point can know that exactly;
/// zero means none or not measured, never an inferred payload size.
const EffectScope = struct {
    name: []const u8,
    phase: Phase,
    started_ns: i96,
    effect_id: u64,
    correlation_id: u64,
    inbound_copied_bytes: u64,
    outbound_copied_bytes: u64 = 0,
    ownership_transfer_bytes: u64 = 0,
    validation_ns: ?u64 = null,
    conversion_ns: ?u64 = null,
    worker_ns: ?u64 = null,
    external_ns: ?u64 = null,
    outcome: observatory.EffectOutcome = .success,
    active: bool,
    items: u64 = 1,
    draw_bytes: u64 = 0,
    draw_metrics_set: bool = false,
    is_draw: bool = false,
    draw_kind: ?u8 = null,
    /// Whether this call is a row, or a `begin` and `end` pair, in `trace`.
    traced: bool = false,
    /// `seq` of the `begin` record of an effect that takes time, else zero.
    begin_seq: u64 = 0,
    /// Extra payload members, each written as `,"key":value`.
    note_len: u8 = 0,
    notes: [200]u8 = undefined,
    /// The task this call was made on, or zero outside a task.
    task_id: u64 = 0,
    /// Whether this is a waiting effect, which parks its task.
    waits: bool = false,
    /// What the call itself returned, when the task it parked was cancelled
    /// while it waited and `outcome` says `cancelled` instead.
    returned: ?observatory.EffectOutcome = null,

    fn begin(name: []const u8, inbound_copied_bytes: u64) EffectScope {
        return beginArgs(name, inbound_copied_bytes, "", .{});
    }

    /// As `begin`, with the call's arguments for its trace payload, written
    /// as `,"key":value` members. Use it for arguments that are not secret
    /// and that a model of the app or host needs.
    fn beginArgs(name: []const u8, inbound_copied_bytes: u64, comptime args_format: []const u8, args: anytype) EffectScope {
        const draw_kind = if (active_phase == .render) drawDetailKind(name) else null;
        const is_draw = draw_kind != null;
        if (active_observatory == null) {
            return .{ .name = name, .phase = active_phase, .started_ns = 0, .effect_id = 0, .correlation_id = 0, .inbound_copied_bytes = 0, .active = false, .is_draw = is_draw, .draw_kind = draw_kind };
        }
        if (!observatory_task_detail or (is_draw and !observatory_full_detail)) {
            // Summary needs only the scalar aggregate call count. It neither
            // assigns a detail identity nor samples the trace clock. Standard
            // treats draw calls the same way; their individual detail is full-only.
            return .{ .name = name, .phase = active_phase, .started_ns = 0, .effect_id = 0, .correlation_id = 0, .inbound_copied_bytes = 0, .active = true, .is_draw = is_draw, .draw_kind = draw_kind };
        }
        const effect_id = observatory_next_effect_id;
        observatory_next_effect_id +|= 1;
        var scope = EffectScope{ .name = name, .phase = active_phase, .started_ns = observatoryAwakeNs(), .effect_id = effect_id, .correlation_id = active_trace_owner, .inbound_copied_bytes = inbound_copied_bytes, .active = true, .is_draw = is_draw, .draw_kind = draw_kind, .traced = true };
        // An effect that waits, or that may run a task before it returns, is
        // a `begin` now and an `end` later: other records fall in between.
        // Every other effect returns at once and is one `point` at its end.
        const takes_time = switch (last_enforced_policy) {
            .wait, .frame_wait, .spawn => true,
            .startup, .render, .update, .load, .constant_time, .diagnostic => false,
        };
        scope.waits = last_enforced_policy == .wait or last_enforced_policy == .frame_wait;
        if (scope.waits and active_phase == .task) scope.task_id = AppTasks.executingTaskId();
        if (takes_time) {
            var buffer: [320]u8 = undefined;
            var json = TraceJson.init(&buffer);
            if (trace_payloads_wanted) {
                json.print("{{\"in_bytes\":{d}", .{inbound_copied_bytes});
                json.print(args_format, args);
                json.raw("}");
            }
            scope.begin_seq = traceAt(scope.traceLevel(), scope.traceTimestamp(scope.started_ns), .begin, name, trace_span, effect_id, null, json.text());
        } else if (trace_payloads_wanted) {
            scope.note(args_format, args);
        }
        return scope;
    }

    fn traceLevel(self: *const EffectScope) observatory.TraceLevel {
        return if (self.is_draw) .full else .standard;
    }

    fn traceTimestamp(_: *const EffectScope, awake_ns: i96) u64 {
        return @intCast(@max(awake_ns - observatory_origin_ns, 0));
    }

    /// Add result or argument members to this call's trace payload, written
    /// as `,"key":value`. Members that do not fit are left out whole.
    fn note(self: *EffectScope, comptime format: []const u8, args: anytype) void {
        if (!self.traced or !trace_payloads_wanted or format.len == 0) return;
        const written = std.fmt.bufPrint(self.notes[self.note_len..], format, args) catch return;
        self.note_len += @intCast(written.len);
    }

    /// Add one text member, JSON-escaped, to this call's trace payload.
    fn noteText(self: *EffectScope, comptime key: []const u8, text: []const u8) void {
        if (!self.traced or !trace_payloads_wanted) return;
        var json = TraceJson.init(self.notes[self.note_len..]);
        json.raw(",\"" ++ key ++ "\":");
        json.string(text);
        if (!json.overflow) self.note_len += @intCast(json.len);
    }

    /// Add what an effect returned that differs from run to run and is too
    /// large or too private to keep, such as a file's contents or bytes from
    /// the network: its length and a hash, as `"key":{"len":N,"hash":"..."}`.
    /// Two runs given the same bytes record the same length; the hash is
    /// keyed for one run, so it compares results within a recording.
    fn noteResult(self: *EffectScope, comptime key: []const u8, bytes: []const u8) void {
        if (!self.traced or !trace_payloads_wanted) return;
        const session = active_observatory orelse return;
        var hashed: [observatory.hashed_value_bytes]u8 = undefined;
        self.note(",\"" ++ key ++ "\":{s}", .{session.hashedValue(&hashed, bytes)});
    }

    /// A waiting effect that ends on a task being cancelled reports
    /// `cancelled`, whichever effect it is. The task still runs to its end,
    /// so the call returned something to it: an effect on the event loop
    /// comes back at once with an error, and work already handed to a worker
    /// thread is waited for and comes back with its own result. `returned`
    /// keeps that beside the outcome. `Task.sleep!` returns nothing, and
    /// reports `cancelled` itself.
    fn settleCancellation(self: *EffectScope) void {
        if (!self.waits or self.task_id == 0 or self.task_id != trace_cancelling_task) return;
        if (self.outcome == .cancelled) return;
        self.returned = self.outcome;
        self.outcome = .cancelled;
    }

    /// The `end` or `point` record of this call. Returns its `seq`.
    ///
    /// How the call ended is the host's own fact and is kept under every
    /// payload setting. The arguments and results the app or its user
    /// supplied follow the setting: kept, left out, or replaced as one value
    /// by their length and hash under `values`.
    fn traceEnd(self: *const EffectScope, ended_ns: i96) u64 {
        if (!self.traced) return 0;
        var buffer: [512]u8 = undefined;
        var json = TraceJson.init(&buffer);
        json.print("{{\"outcome\":\"{s}\"", .{@tagName(self.outcome)});
        if (self.returned) |own| json.print(",\"returned\":\"{s}\"", .{@tagName(own)});
        if (self.task_id != 0) json.print(",\"task\":{d}", .{self.task_id});
        if (trace_payloads_wanted) {
            var members_buffer: [320]u8 = undefined;
            var members = TraceJson.init(&members_buffer);
            if (self.begin_seq == 0 and self.inbound_copied_bytes != 0) members.print(",\"in_bytes\":{d}", .{self.inbound_copied_bytes});
            if (self.outbound_copied_bytes != 0) members.print(",\"out_bytes\":{d}", .{self.outbound_copied_bytes});
            members.raw(self.notes[0..self.note_len]);
            if (members.len != 0 and !members.overflow) switch (trace_payload_setting) {
                .none => {},
                .full => json.raw(members_buffer[0..members.len]),
                .hashed => if (active_observatory) |session| {
                    // The members as the object they would have been.
                    members_buffer[0] = '{';
                    members.raw("}");
                    var hashed: [observatory.hashed_value_bytes]u8 = undefined;
                    json.print(",\"values\":{s}", .{session.hashedValue(&hashed, members_buffer[0..members.len])});
                },
            };
        }
        json.raw("}");
        const duration: u64 = @intCast(@max(ended_ns - self.started_ns, 0));
        return if (self.begin_seq != 0)
            traceFactAt(self.traceLevel(), self.traceTimestamp(ended_ns), .end, self.name, self.begin_seq, self.effect_id, duration, json.text())
        else
            traceFactAt(self.traceLevel(), self.traceTimestamp(ended_ns), .point, self.name, trace_span, self.effect_id, duration, json.text());
    }

    fn setOutcome(self: *EffectScope, outcome: observatory.EffectOutcome) void {
        self.outcome = outcome;
    }

    fn addCopiedBytes(self: *EffectScope, bytes: usize) void {
        self.outbound_copied_bytes +|= bytes;
    }

    fn addOwnershipTransferBytes(self: *EffectScope, bytes: usize) void {
        self.ownership_transfer_bytes +|= bytes;
    }

    /// Attach full draw detail derived from boundary structure, never payload.
    fn setDrawMetrics(self: *EffectScope, items: u64, bytes: u64) void {
        self.items = items;
        self.draw_bytes = bytes;
        self.draw_metrics_set = true;
    }

    fn drawValues(self: EffectScope) struct { items: u64, bytes: u64 } {
        return .{
            .items = self.items,
            .bytes = if (self.draw_metrics_set) self.draw_bytes else self.inbound_copied_bytes +| self.outbound_copied_bytes,
        };
    }

    fn setValidationElapsed(self: *EffectScope, started_ns: i96) void {
        if (self.active) self.validation_ns = observatoryMeasurementElapsed(started_ns);
    }

    fn setConversionElapsed(self: *EffectScope, started_ns: i96) void {
        if (self.active) self.conversion_ns = observatoryMeasurementElapsed(started_ns);
    }

    fn setWorkerElapsed(self: *EffectScope, started_ns: i96) void {
        if (self.active) self.worker_ns = observatoryMeasurementElapsed(started_ns);
    }

    fn setExternalElapsed(self: *EffectScope, started_ns: i96) void {
        if (self.active) self.external_ns = observatoryMeasurementElapsed(started_ns);
    }

    fn end(ending: EffectScope) void {
        if (!ending.active) return;
        var self = ending;
        self.settleCancellation();
        observatory_cycle_counts.effect +|= 1;
        if (self.is_draw) {
            if (!observatory_full_detail) return;
            const kind = self.draw_kind.?;
            const session = active_observatory orelse return;
            const values = self.drawValues();
            const ended_ns = observatoryAwakeNs();
            _ = session.recordDraw(.{
                .cycle = observatory_cycle,
                .timestamp_ns = @intCast(@max(self.started_ns - observatory_origin_ns, 0)),
                .kind = kind,
                .duration_ns = @intCast(@max(ended_ns - self.started_ns, 0)),
                .value_a = values.items,
                .value_b = values.bytes,
                .name = self.name,
                .seq = self.traceEnd(ended_ns),
            });
            return;
        }
        if (!observatory_task_detail) return;
        const session = active_observatory orelse return;
        const ended_ns = observatoryAwakeNs();
        _ = session.recordEffect(.{
            .cycle = observatory_cycle,
            .timestamp_ns = @intCast(@max(self.started_ns - observatory_origin_ns, 0)),
            .kind = @backingInt(self.phase),
            .effect_id = self.effect_id,
            .correlation_id = self.correlation_id,
            .duration_ns = @intCast(@max(ended_ns - self.started_ns, 0)),
            .seq = self.traceEnd(ended_ns),
            .outcome = self.outcome,
            .inbound_copied_bytes = self.inbound_copied_bytes,
            .outbound_copied_bytes = self.outbound_copied_bytes,
            .ownership_transfer_bytes = self.ownership_transfer_bytes,
            .validation_ns = self.validation_ns,
            .conversion_ns = self.conversion_ns,
            .worker_ns = self.worker_ns,
            .external_ns = self.external_ns,
            .name = self.name,
        });
    }
};

fn drawByteCount(comptime Element: type, count: usize) u64 {
    return std.math.mul(u64, @intCast(count), @sizeOf(Element)) catch std.math.maxInt(u64);
}

/// Stable full-detail draw categories: primitive, batch, upload, state,
/// readback, and render-target change. Classification uses public effect names
/// only and never examines an application payload.
fn drawDetailKind(name: []const u8) ?u8 {
    if (std.mem.indexOf(u8, name, "read_region") != null or std.mem.indexOf(u8, name, "read_pixel") != null or std.mem.indexOf(u8, name, "screenshot") != null) return 4;
    if (std.mem.indexOf(u8, name, "with_render_texture") != null) return 5;
    if (std.mem.indexOf(u8, name, "instances") != null or std.mem.eql(u8, name, "Tilemap.draw!")) return 1;
    if (std.mem.indexOf(u8, name, "update_texture") != null or std.mem.indexOf(u8, name, "from_bytes") != null or std.mem.eql(u8, name, "Draw.decode_font!")) return 2;
    if (std.mem.indexOf(u8, name, "with_") != null or std.mem.indexOf(u8, name, "set_texture_") != null or std.mem.indexOf(u8, name, "clear!") != null) return 3;
    if (std.mem.startsWith(u8, name, "Draw.") or std.mem.startsWith(u8, name, "Text.Prepared.draw")) return 0;
    return null;
}

test "full draw detail names map to stable non-payload categories" {
    try std.testing.expectEqual(@as(?u8, 0), drawDetailKind("Draw.circle!"));
    try std.testing.expectEqual(@as(?u8, 1), drawDetailKind("Draw.texture_instances!"));
    try std.testing.expectEqual(@as(?u8, 2), drawDetailKind("Assets.update_texture!"));
    try std.testing.expectEqual(@as(?u8, 2), drawDetailKind("Draw.decode_font!"));
    try std.testing.expectEqual(@as(?u8, 3), drawDetailKind("Draw.with_shader!"));
    try std.testing.expectEqual(@as(?u8, 4), drawDetailKind("Capture.read_region!"));
    try std.testing.expectEqual(@as(?u8, 5), drawDetailKind("Draw.with_render_texture!"));
    try std.testing.expect(drawDetailKind("Http.Client.send!") == null);
    try std.testing.expectEqual(@as(u64, 12), drawByteCount(u32, 3));
    try std.testing.expectEqual(@as(u64, 4), drawByteCount(abi.ColorRgba, 1));

    var exact = EffectScope.begin("test", 99);
    exact.setDrawMetrics(6, 24);
    try std.testing.expectEqual(@as(u64, 6), exact.drawValues().items);
    try std.testing.expectEqual(@as(u64, 24), exact.drawValues().bytes);
    var fallback = EffectScope.begin("test", 9);
    fallback.inbound_copied_bytes = 9;
    fallback.outbound_copied_bytes = 3;
    try std.testing.expectEqual(@as(u64, 12), fallback.drawValues().bytes);
}

test "disabled and summary effect scopes do not read a clock" {
    const Clock = struct {
        var reads: usize = 0;
        fn now() i96 {
            reads += 1;
            return 1;
        }
    };
    const previous_clock = observatory_test_clock;
    const previous_observatory = active_observatory;
    const previous_detail = observatory_task_detail;
    defer {
        observatory_test_clock = previous_clock;
        active_observatory = previous_observatory;
        observatory_task_detail = previous_detail;
    }
    observatory_test_clock = Clock.now;
    active_observatory = null;
    observatory_task_detail = false;
    const allocations_before = alloc_meter.alloc_calls;
    const bytes_before = alloc_meter.alloc_bytes;
    var disabled = EffectScope.begin("test.disabled!", 4);
    try std.testing.expect(!disabled.active);
    disabled.addCopiedBytes(8);
    disabled.end();
    try std.testing.expectEqual(@as(i96, 0), observatoryMeasurementStart());
    try std.testing.expectEqual(@as(u64, 0), observatoryMeasurementElapsed(1));
    try std.testing.expectEqual(@as(usize, 0), Clock.reads);
    try std.testing.expectEqual(allocations_before, alloc_meter.alloc_calls);
    try std.testing.expectEqual(bytes_before, alloc_meter.alloc_bytes);
    active_observatory = @ptrFromInt(@alignOf(observatory.Session));
    var summary = EffectScope.begin("test.summary!", 4);
    try std.testing.expect(summary.active);
    try std.testing.expectEqual(@as(i96, 0), observatoryDetailMeasurementStart());
    summary.end();
    try std.testing.expectEqual(@as(usize, 0), Clock.reads);
    active_observatory = null;
    observatory_task_detail = false;
    try std.testing.expectEqual(@as(u64, 0), observatoryTaskNow(@ptrCast(&Clock.reads)));
}

fn hostedTraceMark(label: abi.RocStr) callconv(.c) void {
    defer label.decref(activeHost());
    enforcePhase(.trace_mark);
    if (!effect_phase.Policy.diagnostic.phases().contains(active_phase) or !validateTraceLabel(label)) return;
    traceEmit(.mark, label.asSlice(), 0, 0, 0);
}

fn hostedTraceBegin(label: abi.RocStr) callconv(.c) u64 {
    defer label.decref(activeHost());
    enforcePhase(.trace_begin);
    if (!effect_phase.Policy.diagnostic.phases().contains(active_phase) or !validateTraceLabel(label)) return 0;
    if (active_trace_owner == 0) {
        traceProgrammerError("Trace.begin! has no active callback or task owner");
        return 0;
    }
    const track = traceTrack(active_trace_owner, true) orelse return 0;
    if (track.depth == TRACE_ZONE_DEPTH) {
        traceProgrammerError("annotation zones may nest at most 64 deep");
        return 0;
    }
    const sequence = next_trace_token;
    next_trace_token +%= 1;
    if (next_trace_token == 0) next_trace_token = 1;
    const token = (@as(u64, active_trace_owner) << 32) | sequence;
    const entry = &track.zones[track.depth];
    entry.token = token;
    // Disabled annotations preserve the exact same structural stack without
    // paying for timestamps that cannot be observed or persisted.
    entry.started_ns = if (active_observatory != null) traceNowNs() else 0;
    entry.parked_ns = 0;
    entry.label_len = @intCast(label.asSlice().len);
    @memcpy(entry.label[0..entry.label_len], label.asSlice());
    track.depth += 1;
    entry.seq = 0;
    if (active_observatory) |recorder| {
        entry.seq = traceApp(entry.started_ns, .begin, label.asSlice(), trace_span, null, "");
        _ = recorder.recordAnnotation(.{
            .cycle = observatory_cycle,
            .timestamp_ns = entry.started_ns,
            .phase = @backingInt(active_phase),
            .kind = .zone_begin,
            .name = label.asSlice(),
            .integer = @bitCast(token),
            .seq = entry.seq,
        });
    }
    return token;
}

fn hostedTraceEnd(token: u64) callconv(.c) void {
    enforcePhase(.trace_end);
    if (!effect_phase.Policy.diagnostic.phases().contains(active_phase)) return;
    const owner: u32 = @truncate(token >> 32);
    if (owner == 0 or owner != active_trace_owner) {
        traceProgrammerError("annotation zone belongs to another callback or task");
        return;
    }
    const track = traceTrack(owner, false) orelse {
        traceProgrammerError("annotation zone is expired or already ended");
        return;
    };
    if (track.cancelling) return;
    if (track.depth == 0 or track.zones[track.depth - 1].token != token) {
        traceProgrammerError("annotation zones must end once in strict LIFO order");
        return;
    }
    const entry = &track.zones[track.depth - 1];
    const session = active_observatory;
    if (session) |recorder| {
        const ended_ns = traceNowNs();
        const durations = traceZoneDurations(entry.started_ns, entry.parked_ns, ended_ns);
        _ = recorder.recordAnnotation(.{
            .cycle = observatory_cycle,
            .timestamp_ns = ended_ns,
            .phase = @backingInt(active_phase),
            .kind = .zone_end,
            .name = entry.label[0..entry.label_len],
            .integer = @bitCast(token),
            .wall_ns = durations.wall,
            .active_ns = durations.active,
            .parked_ns = durations.parked,
            .seq = traceZoneEnd(entry, ended_ns, durations, false),
        });
    }
    track.depth -= 1;
}

/// `Trace.event!`: one record of the app's own, named by the app, whose
/// payload is the app's value as the platform encoded it to JSON.
///
/// The record is a `point` with `scope` set to `app` and the span of the
/// entrypoint call that made it. With no capture it does nothing, and the app
/// cannot tell the difference.
fn hostedTraceEvent(name: abi.RocStr, json: abi.RocStr) callconv(.c) void {
    defer name.decref(activeHost());
    defer json.decref(activeHost());
    enforcePhase(.trace_event);
    if (!effect_phase.Policy.diagnostic.phases().contains(active_phase) or !validateTraceLabel(name)) return;
    if (name.asSlice().len == 0) {
        traceProgrammerError("an event needs a name");
        return;
    }
    if (active_observatory == null) return;
    _ = traceApp(traceNowNs(), .point, name.asSlice(), trace_span, null, json.asSlice());
}

const TraceUnit = @FieldType(abi.HostTrace_sample_i64Arg1, "unit");

/// Observatory's persisted schema assigns its own codes to sample units.
fn traceUnitCode(unit: TraceUnit) u8 {
    return switch (unit) {
        .bytes => 0,
        .count => 1,
        .nanoseconds => 2,
        .microseconds => 3,
        .milliseconds => 4,
        .ratio => 5,
    };
}

fn hostedTraceSampleI64(label: abi.RocStr, sample: abi.HostTrace_sample_i64Arg1) callconv(.c) void {
    defer label.decref(activeHost());
    enforcePhase(.trace_sample_i64);
    if (!effect_phase.Policy.diagnostic.phases().contains(active_phase) or !validateTraceLabel(label)) return;
    traceEmit(.sample_i64, label.asSlice(), sample.value, 0, traceUnitCode(sample.unit));
}

fn hostedTraceSampleF64(label: abi.RocStr, sample: abi.HostTrace_sample_f64Arg1) callconv(.c) void {
    defer label.decref(activeHost());
    enforcePhase(.trace_sample_f64);
    if (!effect_phase.Policy.diagnostic.phases().contains(active_phase) or !validateTraceLabel(label) or !std.math.isFinite(sample.value)) {
        if (!std.math.isFinite(sample.value)) traceProgrammerError("floating-point annotation samples must be finite");
        return;
    }
    traceEmit(.sample_f64, label.asSlice(), 0, sample.value, traceUnitCode(sample.unit));
}

test "every Trace unit keeps its persisted Observatory code" {
    const units = [_]TraceUnit{ .bytes, .count, .nanoseconds, .microseconds, .milliseconds, .ratio };
    for (units, 0..) |unit, code| try std.testing.expectEqual(@as(u8, @intCast(code)), traceUnitCode(unit));
}

test "Trace annotations validate labels values and every callback phase" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    active_roc_host = &roc_host;
    defer active_roc_host = null;
    last_trace_violation = null;

    inline for (.{ Phase.startup, .update, .render, .task }) |phase| {
        const scope = PhaseScope.enter(phase);
        hostedTraceMark(abi.RocStr.fromSlice("mark", &roc_host));
        hostedTraceSampleI64(abi.RocStr.fromSlice("count", &roc_host), .{ .value = -1, .unit = .count });
        hostedTraceSampleF64(abi.RocStr.fromSlice("ratio", &roc_host), .{ .value = -0.5, .unit = .ratio });
        const zone = hostedTraceBegin(abi.RocStr.fromSlice("zone", &roc_host));
        try std.testing.expect(zone != 0);
        hostedTraceEnd(zone);
        scope.leave();
        try std.testing.expect(last_trace_violation == null);
    }

    const update = PhaseScope.enter(.update);
    hostedTraceSampleF64(abi.RocStr.fromSlice("nan", &roc_host), .{ .value = std.math.nan(f64), .unit = .bytes });
    try std.testing.expectEqualStrings("floating-point annotation samples must be finite", last_trace_violation.?);
    last_trace_violation = null;
    var long_label: [TRACE_LABEL_MAX_BYTES + 1]u8 = @splat('x');
    hostedTraceMark(abi.RocStr.fromSlice(&long_label, &roc_host));
    try std.testing.expectEqualStrings("annotation labels must be at most 255 UTF-8 bytes", last_trace_violation.?);
    update.leave();
}

test "disabled Trace zones and waits preserve structure without reading a clock" {
    const Clock = struct {
        var reads: usize = 0;
        fn now() i96 {
            reads += 1;
            return 1;
        }
    };
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const previous_host = active_roc_host;
    const previous_clock = observatory_test_clock;
    const previous_observatory = active_observatory;
    defer {
        active_roc_host = previous_host;
        observatory_test_clock = previous_clock;
        active_observatory = previous_observatory;
    }
    active_roc_host = &roc_host;
    observatory_test_clock = Clock.now;
    active_observatory = null;

    const task = PhaseScope.enter(.task);
    const zone = hostedTraceBegin(abi.RocStr.fromSlice("disabled", &roc_host));
    const wait = WaitScope.enter();
    wait.leave();
    hostedTraceEnd(zone);
    task.leave();
    try std.testing.expectEqual(@as(usize, 0), Clock.reads);
}

test "Trace zones are owner scoped strict LIFO handles" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    active_roc_host = &roc_host;
    defer active_roc_host = null;
    last_trace_violation = null;

    const update = PhaseScope.enter(.update);
    const parent = hostedTraceBegin(abi.RocStr.fromSlice("parent", &roc_host));
    const child = hostedTraceBegin(abi.RocStr.fromSlice("child", &roc_host));
    hostedTraceEnd(parent);
    try std.testing.expectEqualStrings("annotation zones must end once in strict LIFO order", last_trace_violation.?);
    last_trace_violation = null;
    hostedTraceEnd(child);
    hostedTraceEnd(parent);
    hostedTraceEnd(parent);
    try std.testing.expectEqualStrings("annotation zones must end once in strict LIFO order", last_trace_violation.?);
    last_trace_violation = null;
    update.leave();

    const render = PhaseScope.enter(.render);
    hostedTraceEnd(parent);
    try std.testing.expectEqualStrings("annotation zone belongs to another callback or task", last_trace_violation.?);
    render.leave();
}

test "Trace accepts exactly 64 nested zones and rejects the 65th" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    active_roc_host = &roc_host;
    defer active_roc_host = null;
    last_trace_violation = null;
    const task = PhaseScope.enter(.task);
    var handles: [TRACE_ZONE_DEPTH]u64 = undefined;
    for (&handles) |*handle| {
        handle.* = hostedTraceBegin(abi.RocStr.fromSlice("depth", &roc_host));
        try std.testing.expect(handle.* != 0);
    }
    try std.testing.expectEqual(@as(u64, 0), hostedTraceBegin(abi.RocStr.fromSlice("too deep", &roc_host)));
    try std.testing.expectEqualStrings("annotation zones may nest at most 64 deep", last_trace_violation.?);
    last_trace_violation = null;
    var index = handles.len;
    while (index != 0) {
        index -= 1;
        hostedTraceEnd(handles[index]);
    }
    task.leave();
    try std.testing.expect(last_trace_violation == null);
}

test "Trace copied handles double ends expiry and callback escape are diagnosed" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    active_roc_host = &roc_host;
    defer active_roc_host = null;
    last_trace_violation = null;

    const update = PhaseScope.enter(.update);
    const handle = hostedTraceBegin(abi.RocStr.fromSlice("copied", &roc_host));
    const copied = handle;
    hostedTraceEnd(handle);
    hostedTraceEnd(copied);
    try std.testing.expectEqualStrings("annotation zones must end once in strict LIFO order", last_trace_violation.?);
    last_trace_violation = null;
    update.leave();

    const render = PhaseScope.enter(.render);
    hostedTraceEnd(copied);
    try std.testing.expectEqualStrings("annotation zone belongs to another callback or task", last_trace_violation.?);
    last_trace_violation = null;
    _ = hostedTraceBegin(abi.RocStr.fromSlice("escape", &roc_host));
    render.leave();
    try std.testing.expectEqualStrings("an annotation zone escaped its callback or task body", last_trace_violation.?);
}

test "Trace end during cancellation acknowledges an already aborted zone" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    active_roc_host = &roc_host;
    defer active_roc_host = null;
    last_trace_violation = null;

    const task = PhaseScope.enter(.task);
    const handle = hostedTraceBegin(abi.RocStr.fromSlice("cancelled", &roc_host));
    const track = traceTrack(active_trace_owner, false).?;
    // `abortTaskTraceOwner` records and pops every zone before the coroutine
    // is cancelled. Model that completed synchronous step without requiring a
    // recorder, then exercise the Roc cleanup call made during stack unwind.
    track.depth = 0;
    track.cancelling = true;
    hostedTraceEnd(handle);
    try std.testing.expect(last_trace_violation == null);
    task.leave();
}

test "nested Trace zones accumulate every wait and derive complete durations while disabled" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    active_roc_host = &roc_host;
    defer active_roc_host = null;
    const previous_observatory = active_observatory;
    active_observatory = null;
    defer active_observatory = previous_observatory;
    last_trace_violation = null;

    const task = PhaseScope.enter(.task);
    const owner = active_trace_owner;
    const parent = hostedTraceBegin(abi.RocStr.fromSlice("parent waits", &roc_host));
    chargeTraceParked(owner, 5);
    const child = hostedTraceBegin(abi.RocStr.fromSlice("child waits", &roc_host));
    chargeTraceParked(owner, 7);
    chargeTraceParked(owner, 11);
    const track = traceTrack(owner, false).?;
    try std.testing.expectEqual(@as(u64, 23), track.zones[0].parked_ns);
    try std.testing.expectEqual(@as(u64, 18), track.zones[1].parked_ns);

    const durations = traceZoneDurations(100, 18, 150);
    try std.testing.expectEqual(@as(u64, 50), durations.wall);
    try std.testing.expectEqual(@as(u64, 32), durations.active);
    try std.testing.expectEqual(@as(u64, 18), durations.parked);
    hostedTraceEnd(child);
    hostedTraceEnd(parent);
    task.leave();
    try std.testing.expect(last_trace_violation == null);

    const update = PhaseScope.enter(.update);
    const update_zone = hostedTraceBegin(abi.RocStr.fromSlice("update", &roc_host));
    const wait = WaitScope.enter();
    wait.leave();
    try std.testing.expectEqual(@as(u64, 0), traceTrack(active_trace_owner, false).?.zones[0].parked_ns);
    hostedTraceEnd(update_zone);
    update.leave();
}

/// Recording policy and state for this process. See `capture.zig`.
var capture_session: capture.Session = .{};
/// Sandbox root every capture path is resolved beneath.
var capture_output_dir: [capture.path_capacity]u8 = undefined;
var capture_output_dir_len: usize = 0;
/// Output path of the active recording, copied out of the Roc-owned config.
var capture_recording_path: [capture.path_capacity]u8 = undefined;
var capture_recording_path_len: usize = 0;
/// A screenshot requested by Roc during this frame, serviced at frame end.
var capture_screenshot_path: [capture.path_capacity]u8 = undefined;
var capture_screenshot_path_len: usize = 0;
var capture_screenshot_pending: bool = false;
/// The task waiting for `Capture.Writer.screenshot!` to finish, and its answer.
///
/// One slot, because the host reads the framebuffer back once per frame and
/// keeps one pending path. A second concurrent screenshot is `AlreadyPending`
/// rather than silently replacing the first.
const ScreenshotWait = struct {
    /// Signalled by the frame loop once the readback has been handed to the
    /// waiting task, which then encodes and writes it.
    ready: zio.ResetEvent = .init,
    /// The captured pixels, owned by the waiting task once `ready` is set.
    pixels: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    /// Non-zero when the frame loop could not produce a readback at all.
    err: u8 = 0,
};
var screenshot_wait: ?*ScreenshotWait = null;
/// Readback memory held by `Capture.Writer.screenshot_texture!` calls in flight.
///
/// Several tasks can export at once -- nothing serializes them the way the
/// single end-of-frame readback serializes screenshots -- so this is what keeps
/// their combined footprint bounded. See `capture.StillBudget`.
var still_budget: capture.StillBudget = .{};
/// Frames written by the active recording, and their total size on disk.
var capture_recording_bytes: u64 = 0;
/// GIF encoder for the active recording, when its format is GIF.
var capture_gif: gif_encoder.Encoder = undefined;
var capture_gif_open: bool = false;
/// VP8/WebM encoder for the active recording, when its format is WebM.
var capture_webm: capture_vp8.Encoder = undefined;
var capture_webm_open: bool = false;
/// Render targets that shrink each frame on the GPU before it is read back.
///
/// Built on the first downscaled frame of a recording and kept for the rest of
/// it, so the per-frame cost is a blit and a readback rather than a
/// full-resolution allocation and a CPU resize. Released whenever a recording
/// ends -- see `closeCaptureSink` -- so an idle app holds no VRAM for it.
var capture_downscaler: ?raylib.CaptureDownscaler = null;
/// Latched when the GPU refuses the downscale chain, so the fallback is taken
/// once instead of retrying -- and failing -- on every captured frame.
var capture_downscale_unavailable: bool = false;
/// Scripted pointer state, replacing the hardware mouse while active.
///
/// Only what Roc is told changes; the real cursor is untouched, so a scripted
/// demo cannot run away with the user's pointer.
var virtual_mouse_active: bool = false;
var virtual_mouse_x: f32 = 0;
var virtual_mouse_y: f32 = 0;
var virtual_mouse_wheel: f32 = 0;
var virtual_mouse_buttons: [ffi.MOUSE_BUTTON_COUNT]bool = @splat(false);
/// Previous virtual position, so movement deltas match a real pointer's.
var virtual_mouse_last_x: f32 = 0;
var virtual_mouse_last_y: f32 = 0;
var virtual_mouse_has_last: bool = false;
/// Scripted keyboard state, replacing the hardware keyboard while active.
///
/// Held flags: the same derivation that runs over hardware runs over this
/// array, so pressed and released fall out of consecutive frames rather than
/// being described here. A tap that starts and ends inside one cycle is the
/// one thing a level cannot say, so a script records that as an edge instead
/// (`raylib.recordVirtualKeyEdge`), exactly as the window system's callbacks
/// do for hardware. Nothing about the real keyboard changes -- a key the user
/// is holding is simply not what Roc is told about.
var virtual_keys_active: bool = false;
var virtual_key_down: [ffi.KEY_COUNT]bool = @splat(false);
/// Scripted text queued for the next input, in the order it was entered.
///
/// The same bound as the hardware channel, and it overflows the same way: a
/// longer script loses its tail rather than spilling into the following
/// frame, and the input says so.
var virtual_text: [raylib.TEXT_INPUT_CAPACITY]u32 = @splat(0);
var virtual_text_len: usize = 0;
var virtual_text_overflowed: bool = false;
/// Nanoseconds of divergence introduced by fixed-step recordings.
///
/// Fixed-step recording reports exact `1/fps` deltas instead of raylib's
/// measured values. Carrying the difference keeps Roc's clock monotonic when a
/// recording starts or stops.
var capture_clock_offset_ns: i128 = 0;
var capture_clock_last_real_ns: u64 = 0;

var headless_screen_width: i32 = 800;
var headless_screen_height: i32 = 600;
/// A headless run reports a focused, non-minimized window. There is no window
/// to ask, and a constant keeps `--host-headless` output reproducible.
const HEADLESS_WINDOW_FOCUS: abi.FocusedOrUnfocused = .focused;
const HEADLESS_WINDOW_MINIMIZATION: abi.MinimizedOrNotMinimized = .not_minimized;
/// A headless run has no display to enumerate, so it answers with one virtual
/// monitor the size of the configured window. That keeps an app that places
/// itself on a monitor, or divides by the DPI scale, on the same code path in
/// CI as on a desktop, without inventing a geometry the run was never told
/// about.
const HEADLESS_MONITOR_NAME = "Headless";
const HEADLESS_MONITOR_REFRESH_HZ: i32 = 60;
/// The scale of an ordinary, non-HiDPI display: the headless answer, and the
/// stand-in for a factor the backend cannot state usefully.
const DEFAULT_WINDOW_SCALE: f32 = 1;
var headless_random_state: u32 = 0x4d595df4;
/// Headless runs never open a window, so there is no system clipboard to talk
/// to. Back the clipboard effects with a process-local buffer instead of a
/// no-op, so an example that round-trips the clipboard is still exercised by
/// the headless CI runs. Writes longer than the buffer are refused, leaving the
/// previous contents intact.
var headless_clipboard: [HEADLESS_CLIPBOARD_CAPACITY]u8 = undefined;
var headless_clipboard_len: usize = 0;
var headless_clipboard_set: bool = false;
var headless_render_texture_depth: u8 = 0;
var headless_shader_depth: u8 = 0;
var shader_value_upload_count: usize = 0;
const SCOPE_STACK_LIMIT: usize = 64;
var render_texture_leases: [SCOPE_STACK_LIMIT]?*u64 = @splat(null);
/// Scissors below this depth belong to the parent surface, not this target.
var render_texture_scissor_bases: [SCOPE_STACK_LIMIT]usize = @splat(0);
/// Dimensions of each open render-target scope, pushed and popped in step with
/// `render_texture_leases` so entry `n` describes lease `n`.
///
/// This is what makes `Draw.Frame.read_size!` answer for the *active* target rather
/// than always for the window: the top of the stack is the surface a draw call
/// would land on, and an empty stack means that surface is the window. The
/// numbers are the ones the `RenderTexture` carries -- the dimensions it was
/// loaded with -- so no raylib query is involved and a headless run reports the
/// same size a windowed one does.
var render_target_sizes: [SCOPE_STACK_LIMIT]abi.HostDraw_frame_size = @splat(.{ .height = 0, .width = 0 });
var headless_tilemap_draw_calls: usize = 0;
var headless_tilemap_tiles: usize = 0;
var headless_tilemap_last_quad: ?TilemapQuadProbe = null;
var headless_texture_instance_batches: usize = 0;
var headless_texture_instances: usize = 0;
var render_texture_lease_count: usize = 0;
var shader_leases: [SCOPE_STACK_LIMIT]?ShaderLease = @splat(null);
var shader_lease_count: usize = 0;
var blend_scopes: [SCOPE_STACK_LIMIT]raylib.BlendMode = undefined;
var blend_scope_count: usize = 0;
var camera_scopes: [SCOPE_STACK_LIMIT]abi.HostDraw_begin_cameraArgs = undefined;
var camera_scope_count: usize = 0;
var camera_3d_scopes: [SCOPE_STACK_LIMIT]abi.HostDraw_begin_camera_3dArgs = undefined;
var camera_3d_scope_count: usize = 0;
var headless_textured_triangle_batches: usize = 0;
var headless_textured_triangles: usize = 0;
var scissor_scopes: [SCOPE_STACK_LIMIT]abi.HostDraw_begin_scissorArgs = undefined;
var scissor_scope_count: usize = 0;

const INVALID_RESOURCE_TOKEN = std.math.maxInt(u64);

const DefaultFontBox = extern struct {
    refcount: isize = 0,
    token: u64 = 0,
};

var default_font_box: DefaultFontBox = .{};

const InvalidTextureBox = extern struct {
    refcount: isize = 0,
    payload: u64 = INVALID_RESOURCE_TOKEN,
};

var invalid_texture_box: InvalidTextureBox = .{};

const SoundResource = union(enum) {
    headless,
    native: raylib.Sound,
};

/// A native music stream and the encoded file it plays out of.
///
/// `LoadMusicStreamFromMemory` decodes lazily from the buffer it is handed
/// rather than copying it, so those bytes have to stay alive for as long as
/// the stream does. The slot owns them: the stream is unloaded first, then the
/// bytes are freed, and nothing outside the slot can reach either.
const NativeMusic = struct {
    stream: raylib.Music,
    encoded: []u8,
    allocator: std.mem.Allocator,
};

const MusicResource = union(enum) {
    headless,
    native: NativeMusic,
};

const FontResource = union(enum) {
    headless,
    native: raylib.Font,
};

const PreparedTextResource = struct {
    allocator: std.mem.Allocator,
    text: [:0]u8,
    font: ?raylib.Font,
    font_owner: ?*u64,
    size: f32,
    spacing: f32,
};

const TextureResource = union(enum) {
    headless: struct { width: i32, height: i32 },
    native: raylib.Texture,
};

const RenderTextureResource = union(enum) {
    headless,
    native: raylib.RenderTexture,
};

const MAX_SHADER_UNIFORMS: usize = 32;

const ShaderProgram = union(enum) {
    headless,
    native: raylib.Shader,
};

const ShaderBinding = struct {
    location: c_int,
    kind: u8,
};

const ShaderResource = struct {
    program: ShaderProgram,
    bindings: [MAX_SHADER_UNIFORMS]ShaderBinding = @splat(.{ .location = 0, .kind = 0 }),
    binding_count: u8 = 0,
};

fn headlessShaderResource() ShaderResource {
    return .{ .program = .headless };
}

fn nativeShaderResource(shader: raylib.Shader) ShaderResource {
    return .{ .program = .{ .native = shader } };
}

const ShaderLease = struct {
    shader: *u64,
    values: abi.RocList(abi.HostDraw_begin_shaderArg1),

    fn decref(self: @This(), host: *RocHost) void {
        abi.decrefBoxWith(@ptrCast(self.shader), @alignOf(u64), false, null, host);
        abi.decrefListOfHostShaderUniformValue(self.values, host);
    }
};

fn emptyShaderScope(shader: *u64) ShaderLease {
    return .{
        .shader = shader,
        .values = abi.RocList(abi.HostDraw_begin_shaderArg1).empty(),
    };
}

/// An opened root directory. Its `Dir` is the capability that makes asset
/// operations independent of later process-CWD changes. This first slice uses
/// normal OS path resolution inside the directory, so a symlink beneath the
/// root can still point outside it; public docs state that this is not a
/// sandbox/confinement boundary.
const StoreResource = struct {
    root: std.Io.Dir,
};

const TilemapQuadProbe = tilemap_batch.Quad;

fn destroySound(resource: *SoundResource) void {
    switch (resource.*) {
        .headless => {},
        .native => |sound| if (!builtin.is_test) raylib.unloadSound(sound),
    }
}

fn destroyMusic(resource: *MusicResource) void {
    switch (resource.*) {
        .headless => {},
        .native => |music| {
            if (!builtin.is_test) raylib.unloadMusic(music.stream);
            music.allocator.free(music.encoded);
        },
    }
}

fn destroyFont(resource: *FontResource) void {
    switch (resource.*) {
        .headless => {},
        .native => |font| if (!builtin.is_test) raylib.unloadFont(font),
    }
}

fn destroyPreparedText(resource: *PreparedTextResource) void {
    resource.allocator.free(resource.text.ptr[0 .. resource.text.len + 1]);
    if (resource.font_owner) |owner| releaseResourceBox(activeHost(), owner);
}

var texture_destroy_count: usize = 0;

fn destroyTexture(resource: *TextureResource) void {
    if (builtin.is_test) texture_destroy_count += 1;
    switch (resource.*) {
        .headless => {},
        .native => |texture| if (!builtin.is_test) raylib.unloadTexture(texture),
    }
}

fn destroyRenderTexture(resource: *RenderTextureResource) void {
    switch (resource.*) {
        .headless => {},
        .native => |target| if (!builtin.is_test) raylib.unloadRenderTexture(target),
    }
}

fn destroyShader(resource: *ShaderResource) void {
    switch (resource.program) {
        .headless => {},
        .native => |shader| if (!builtin.is_test) raylib.unloadShader(shader),
    }
}

fn destroyStore(resource: *StoreResource) void {
    resource.root.close(mainThreadIo());
}

/// Close the descriptor when the last Roc reference to a socket is gone.
///
/// This is the whole lifecycle: there is no `close!` effect, so dropping the
/// handle -- from the model, from a task closure, at shutdown -- is what closes
/// the socket. A task still parked in `receive` cannot reach here, because it
/// holds a reference of its own for as long as it is parked.
fn destroyUdpSocket(resource: *udp_effect.Socket) void {
    resource.inner.close();
}

fn destroyTcpListener(resource: *tcp_effect.Listener) void {
    resource.destroy();
}

fn destroyTcpConnection(resource: *tcp_effect.Connection) void {
    resource.destroy();
}

fn writeU64Token(payload: *u64, token: u64) void {
    payload.* = token;
}

fn readU64Token(payload: *const u64) u64 {
    return payload.*;
}

const pcm_stream = @import("pcm_stream.zig");
const PcmBackend = union(enum) { headless, native: raylib.AudioStream };
const PcmResource = struct {
    backend: PcmBackend,
    input_sample_rate: u32,
};
var pcm_queue: pcm_stream.Queue = .{};

fn fillPcmOutput(buffer: ?*anyopaque, frames: c_uint) callconv(.c) void {
    if (frames == 0) return;
    const samples: [*]align(1) i16 = @ptrCast(buffer.?);
    pcm_queue.consume(samples[0 .. @as(usize, frames) * pcm_stream.channels]);
}

fn destroyPcmStream(resource: *PcmResource) void {
    switch (resource.backend) {
        .headless => {},
        .native => |stream| if (!builtin.is_test) raylib.closePcmStream(stream),
    }
    pcm_queue = .{};
}

const PcmHeap = host_resource.HostResourceHeap(u64, PcmResource, 1, .pcm_stream, writeU64Token, readU64Token, destroyPcmStream);
var pcm_heap: PcmHeap = .{};

const SoundHeap = host_resource.HostResourceHeap(u64, SoundResource, 128, .sound, writeU64Token, readU64Token, destroySound);
const MusicHeap = host_resource.HostResourceHeap(u64, MusicResource, 16, .music, writeU64Token, readU64Token, destroyMusic);
const FontHeap = host_resource.HostResourceHeap(u64, FontResource, 32, .font, writeU64Token, readU64Token, destroyFont);
const TextureHeap = host_resource.HostResourceHeap(u64, TextureResource, 128, .texture, writeU64Token, readU64Token, destroyTexture);
const RenderTextureHeap = host_resource.HostResourceHeap(u64, RenderTextureResource, 32, .render_texture, writeU64Token, readU64Token, destroyRenderTexture);
const ShaderHeap = host_resource.HostResourceHeap(u64, ShaderResource, 32, .shader, writeU64Token, readU64Token, destroyShader);
const PreparedTextHeap = host_resource.HostResourceHeap(u64, PreparedTextResource, 256, .prepared_text, writeU64Token, readU64Token, destroyPreparedText);
const MAX_DIRECTORY_CURSORS = 16;

const DirectoryCursorResource = struct {
    cursor: directory_cursor.Cursor,
    batch: [directory_cursor.max_batch_bytes]u8 = undefined,
    // The Box held by the effect pins this slot. Only the admitted worker
    // accesses the cursor and batch until the frame thread joins it again.
    busy: bool = false,
};

fn destroyDirectoryCursor(resource: *DirectoryCursorResource) void {
    resource.cursor.close(mainThreadIo());
}

const DirectoryCursorHeap = host_resource.HostResourceHeap(
    u64,
    DirectoryCursorResource,
    MAX_DIRECTORY_CURSORS,
    .directory_cursor,
    writeU64Token,
    readU64Token,
    destroyDirectoryCursor,
);

const StoreHeap = host_resource.HostResourceHeap(u64, StoreResource, 16, .store, writeU64Token, readU64Token, destroyStore);

/// How many UDP sockets an app may hold open at once.
///
/// Small on purpose: a game binds one socket, or two when it also runs a
/// discovery or telemetry channel. Each slot carries its own 64 KiB receive
/// staging buffer, which is what the cap is really bounding, and a bind past
/// it is `ResourceLimit` rather than an unbounded descriptor count.
const MAX_LIVE_UDP_SOCKETS: usize = 8;

const UdpSocketHeap = host_resource.HostResourceHeap(u64, udp_effect.Socket, MAX_LIVE_UDP_SOCKETS, .udp_socket, writeU64Token, readU64Token, destroyUdpSocket);

const MAX_LIVE_TCP_LISTENERS: usize = 8;
const MAX_LIVE_TCP_CONNECTIONS: usize = 32;

const TcpListenerHeap = host_resource.HostResourceHeap(u64, tcp_effect.Listener, MAX_LIVE_TCP_LISTENERS, .tcp_listener, writeU64Token, readU64Token, destroyTcpListener);
const TcpConnectionHeap = host_resource.HostResourceHeap(u64, tcp_effect.Connection, MAX_LIVE_TCP_CONNECTIONS, .tcp_connection, writeU64Token, readU64Token, destroyTcpConnection);

/// Bytes a finished read handed over, and the allocator that owns them.
///
/// The allocator travels with the buffer rather than being assumed, because
/// the buffer outlives the call that made it: it is freed when Roc drops the
/// last reference to the list built on it, from `destroyFileBytes`, with no
/// read in progress to ask. Whoever allocated it is who frees it.
const FileBytesResource = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    charged_bytes: usize,
};

fn destroyFileBytes(resource: *FileBytesResource) void {
    resource.allocator.free(resource.bytes);
    file_bytes_delivery_reservations.retained_bytes -= resource.charged_bytes;
    resource.bytes = &.{};
}

/// Finished byte buffers live on Roc's refcount, just like all other host
/// resources. The payload itself is deliberately a word-sized token: a
/// seamless primitive `List` may use the payload address as its ARC allocation
/// pointer, while the token keeps the heap's usual structural validation.
const FileBytesHeap = host_resource.HostResourceHeap(u64, FileBytesResource, MAX_LIVE_FILE_BYTE_LISTS, .file_bytes, writeU64Token, readU64Token, destroyFileBytes);
var file_bytes_heap: FileBytesHeap = .{};

/// Make the sole heap reference for `resource` into the delivered byte list.
///
/// This has no payload allocation and no payload copy. `HostResourceHeap`
/// guarantees that its `u64` payload follows the slot refcount immediately, so
/// decrementing the list calls `nativeRocDealloc` with this slot base. The low
/// tag selects the seamless-list representation: it prevents reuse or resizing
/// the backing allocation, but does not prohibit unique in-window mutation.
/// The transfer is safe because the host never reads or shares `bytes` again.
fn seamlessByteList(resource: *u64, bytes: []u8) abi.RocListWith(u8, false) {
    std.debug.assert(bytes.len != 0);
    std.debug.assert((@intFromPtr(resource) & 1) == 0);
    return .{
        .elements_ptr = bytes.ptr,
        .length = bytes.len,
        .capacity_or_alloc_ptr = @intFromPtr(resource) | 1,
    };
}

/// Every producer reserves a slot before starting. File reads also reserve
/// their maximum in-flight allocation. Handing over the result swaps that
/// reservation for its actual backing length, which stays charged until
/// the ARC-owned allocation is freed. Listings and capture have separate
/// size ceilings and share the slot count.
const FileBytesDeliveryReservations = struct {
    count: usize = 0,
    in_flight_bytes: usize = 0,
    retained_bytes: usize = 0,

    fn reserve(self: *FileBytesDeliveryReservations, bytes: usize) bool {
        if (file_bytes_heap.active() + self.count >= MAX_LIVE_FILE_BYTE_LISTS) return false;
        if (bytes > FILE_READ_BYTE_BUDGET - self.in_flight_bytes - self.retained_bytes) return false;
        self.count += 1;
        self.in_flight_bytes += bytes;
        return true;
    }

    fn release(self: *FileBytesDeliveryReservations, bytes: usize) void {
        self.count -= 1;
        self.in_flight_bytes -= bytes;
    }

    /// The worker pool has stopped. No pending read can use its reservation.
    fn clearAfterWorkStops(self: *FileBytesDeliveryReservations) void {
        self.count = 0;
        self.in_flight_bytes = 0;
    }
};

var file_bytes_delivery_reservations = FileBytesDeliveryReservations{};

var sound_heap: SoundHeap = .{};
var music_heap: MusicHeap = .{};
var font_heap: FontHeap = .{};
const StartupFontConfig = struct {
    path: []const u8,
    size: i32,
};

/// Host-lifetime owner for a configured startup font, when present.
var startup_font_handle: ?*u64 = null;
var startup_font_config: ?StartupFontConfig = null;
var texture_heap: TextureHeap = .{};
var render_texture_heap: RenderTextureHeap = .{};
var shader_heap: ShaderHeap = .{};
var prepared_text_heap: PreparedTextHeap = .{};
var store_heap: StoreHeap = .{};
var directory_cursor_heap: DirectoryCursorHeap = .{};
var directory_cursor_openings: usize = 0;
var udp_socket_heap: UdpSocketHeap = .{};
var tcp_listener_heap: TcpListenerHeap = .{};
var tcp_connection_heap: TcpConnectionHeap = .{};

/// Every typed resource heap the host owns: what a Roc deallocation is offered
/// to, and what the kind-coverage check below reads.
const resource_heaps = .{
    &pcm_heap,
    &sound_heap,
    &music_heap,
    &font_heap,
    &texture_heap,
    &render_texture_heap,
    &shader_heap,
    &prepared_text_heap,
    &file_bytes_heap,
    &store_heap,
    &directory_cursor_heap,
    &udp_socket_heap,
    &tcp_listener_heap,
    &tcp_connection_heap,
    &sqlite_effect.stmt_heap,
    &sqlite_effect.db_heap,
};

comptime {
    // `Kind` is the only place a resource number is written down, and this is
    // what keeps that true in both directions: a kind nobody declares a heap
    // for, or two heaps declaring the same one, fails the build here.
    for (std.enums.values(host_resource.Kind)) |kind| {
        var heaps_with_kind: usize = 0;
        for (resource_heaps) |heap| {
            if (@TypeOf(heap.*).resource_kind == kind) heaps_with_kind += 1;
        }
        if (heaps_with_kind != 1) {
            @compileError("each host resource kind needs exactly one heap: " ++ @tagName(kind));
        }
    }
}

var prepared_text_prepare_calls: usize = 0;
var prepared_text_draw_calls: usize = 0;
var prepared_text_storage_allocations: usize = 0;

fn releaseResourceBox(host: *RocHost, handle: anytype) void {
    const Payload = @TypeOf(handle.*);
    abi.decrefBoxWith(@ptrCast(handle), @alignOf(Payload), false, null, host);
}

/// Captured `envp` for the process. On Linux the host runs with `-nostdlib`, so
/// glibc never populates an environ global; `platform_main` captures it from the
/// process stack. Other (libc-linked) targets read `std.c.environ` instead.
var host_environ: []const [*:0]u8 = &.{};

/// Look up an environment variable without `std.posix.getenv` (removed in 0.16).
/// Scans `host_environ`, which is captured once in `platform_main`.
fn hostGetEnv(key: []const u8) ?[]const u8 {
    if (comptime builtin.os.tag == .windows) {
        // Windows does not expose a stable `environ` pointer: the PEB-owned
        // block can move when the process environment changes. Copy the few
        // host options we query into process-lifetime storage instead.
        const environ: std.process.Environ = .{ .block = .global };
        return environ.getAlloc(std.heap.page_allocator, key) catch null;
    }
    for (host_environ) |entry| {
        if (matchEnvEntry(std.mem.span(entry), key)) |value| return value;
    }
    return null;
}

/// If `entry` is `KEY=VALUE` for the given `key`, return `VALUE`.
fn matchEnvEntry(entry: [:0]const u8, key: []const u8) ?[]const u8 {
    if (entry.len > key.len and entry[key.len] == '=' and std.mem.eql(u8, entry[0..key.len], key)) {
        return entry[key.len + 1 ..];
    }
    return null;
}

fn activeHost() *RocHost {
    return active_roc_host orelse {
        std.debug.print("roc-ray host called before RocHost was initialized\n", .{});
        std.process.exit(1);
    };
}

/// Custom dbg handler that sets flag and prints to stderr.
fn nativeDbg(_: *RocHost, bytes: [*]const u8, len: usize) callconv(.c) void {
    debug_or_expect_called.store(true, .release);
    const msg = bytes[0..len];
    std.debug.print("\x1b[36m[ROC DBG]\x1b[0m {s}\n", .{msg});
}

/// Custom expect handler that sets flag and prints to stderr.
fn nativeExpectFailed(_: *RocHost, bytes: [*]const u8, len: usize) callconv(.c) void {
    debug_or_expect_called.store(true, .release);
    const msg = bytes[0..len];
    std.debug.print("\x1b[33m[ROC EXPECT]\x1b[0m {s}\n", .{msg});
}

/// Crash handler - prints to stderr and exits.
fn nativeCrashed(_: *RocHost, bytes: [*]const u8, len: usize) callconv(.c) void {
    const msg = bytes[0..len];
    std.debug.print("\x1b[31m[ROC CRASHED]\x1b[0m {s}\n", .{msg});
    traceCrashEnd(msg);
    std.process.exit(1);
}

fn exportedRocAlloc(length: usize, alignment: usize) callconv(.c) ?*anyopaque {
    return abi.DefaultAllocators.rocAlloc(activeHost(), length, alignment);
}

fn nativeRocDealloc(host: *RocHost, ptr: *anyopaque, alignment: usize) callconv(.c) void {
    inline for (resource_heaps) |heap| {
        switch (heap.routeDealloc(ptr)) {
            .not_owned => {},
            .deallocated => return,
            .corrupt => {
                std.debug.print("invalid host resource deallocation at 0x{x}\n", .{@intFromPtr(ptr)});
                std.process.exit(1);
            },
        }
    }
    abi.DefaultAllocators.rocDealloc(host, ptr, alignment);
}

fn exportedRocDealloc(ptr: *anyopaque, alignment: usize) callconv(.c) void {
    nativeRocDealloc(activeHost(), ptr, alignment);
}

fn exportedRocRealloc(ptr: *anyopaque, new_length: usize, alignment: usize) callconv(.c) ?*anyopaque {
    if (observatory_full_detail) {
        const storage = @max(alignment, @alignOf(usize));
        allocation_realloc_old_pointer = @intFromPtr(ptr) - storage;
        if (allocation_identities.get(allocation_realloc_old_pointer)) |identity| {
            allocation_realloc_id = identity.id;
            allocation_realloc_old_bytes = identity.bytes;
        }
    }
    defer {
        allocation_realloc_id = 0;
        allocation_realloc_old_pointer = 0;
        allocation_realloc_old_bytes = 0;
        allocation_realloc_in_place = false;
    }
    return abi.DefaultAllocators.rocRealloc(activeHost(), ptr, new_length, alignment);
}

fn exportedRocDbg(bytes: [*]const u8, len: usize) callconv(.c) void {
    nativeDbg(activeHost(), bytes, len);
}

fn exportedRocExpectFailed(bytes: [*]const u8, len: usize) callconv(.c) void {
    nativeExpectFailed(activeHost(), bytes, len);
}

fn exportedRocCrashed(bytes: [*]const u8, len: usize) callconv(.c) void {
    nativeCrashed(activeHost(), bytes, len);
}

// OS-specific entry point handling (not exported during tests)
comptime {
    if (!builtin.is_test) {
        // Export main for all platforms (including WASM/emscripten)
        @export(&main, .{ .name = "main" });

        // Windows MinGW/MSVCRT compatibility: export __main stub
        if (builtin.os.tag == .windows) {
            @export(&__main, .{ .name = "__main" });
        }

        // The x64win process entry point that calls `main`.
        _ = @import("windows_crt.zig");
    }
}

// Windows MinGW/MSVCRT compatibility stub
// The C runtime on Windows calls __main from main for constructor initialization
fn __main() callconv(.c) void {}

// C compatible main for runtime
fn main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    return platform_main(@intCast(argc), argv);
}

const CSTRING_STACK_CAPACITY: usize = 1024;

const TempCString = struct {
    ptr: [*:0]const u8,
    heap: ?[]u8,
    allocator: std.mem.Allocator,

    fn deinit(self: *TempCString) void {
        if (self.heap) |buf| self.allocator.free(buf);
    }
};

const OptionalTempCString = struct {
    value: ?TempCString,

    fn init(allocator: std.mem.Allocator, stack: *[CSTRING_STACK_CAPACITY:0]u8, source: ?[]const u8) !OptionalTempCString {
        const bytes = source orelse return .{ .value = null };
        return .{ .value = try makeTempCString(allocator, stack, bytes) };
    }

    fn ptr(self: *const OptionalTempCString) ?[*:0]const u8 {
        return if (self.value) |value| value.ptr else null;
    }

    fn deinit(self: *OptionalTempCString) void {
        if (self.value) |*value| value.deinit();
    }
};

fn allocatorFromHost(host: *RocHost) std.mem.Allocator {
    const env: *abi.RocEnv = @ptrCast(@alignCast(host.env));
    return env.allocator;
}

/// The main thread's IO implementation.
///
/// Named for the thread rather than for being a default because it is
/// explicitly blocking: an effect that waits must use `waitingIo()`, the zio
/// runtime's, so it parks its coroutine and lets the frame loop run. Reaching
/// for this one there would stall the frame and would appear to work.
fn mainThreadIo() std.Io {
    if (comptime builtin.is_test) {
        return std.testing.io;
    } else {
        return std.Io.Threaded.global_single_threaded.io();
    }
}

/// Construct one payload-bearing `Try` emitted by Roc glue.
///
/// On 32-bit targets glue stores the payload as aligned bytes; on 64-bit it
/// emits an extern union. The generated payload accessor is the shared source
/// of truth for the value type on both layouts.
const AbiTryBranch = enum { ok, err };

fn abiTryPayload(
    comptime Result: type,
    comptime branch: AbiTryBranch,
    value: anytype,
) Result {
    comptime {
        if (!@hasField(Result, "tag") or !@hasField(Result, "payload"))
            @compileError("ABI Try result must have tag and payload fields");

        const Expected = switch (branch) {
            .ok => @typeInfo(@TypeOf(Result.payload_ok)).@"fn".return_type.?,
            .err => @typeInfo(@TypeOf(Result.payload_err)).@"fn".return_type.?,
        };
        if (@TypeOf(value) != Expected)
            @compileError("ABI Try payload does not match its generated accessor type");
    }

    var result: Result = undefined;
    result.tag = switch (branch) {
        .ok => .Ok,
        .err => .Err,
    };

    if (@sizeOf(usize) == 4) {
        const PayloadStorage = @FieldType(Result, "payload");
        comptime {
            if (@sizeOf(@TypeOf(value)) > @sizeOf(PayloadStorage))
                @compileError("ABI Try payload is larger than its generated storage");
            if (@alignOf(@TypeOf(value)) > @alignOf(PayloadStorage))
                @compileError("ABI Try payload is more aligned than its generated storage");
        }
        const payload: *@TypeOf(value) = @ptrCast(@alignCast(&result.payload));
        payload.* = value;
    } else {
        switch (branch) {
            .ok => result.payload.ok = value,
            .err => result.payload.err = value,
        }
    }
    return result;
}

/// A `Try` whose success carries nothing.
///
/// Glue emits no `payload_ok` accessor for a zero-sized success, so there is
/// no payload to write and `abiTryOk` has nothing to check against.
fn abiTryEmptyOk(comptime Result: type) Result {
    var result: Result = std.mem.zeroes(Result);
    result.tag = .Ok;
    return result;
}

/// One payloadless variant of a generated closed error union.
///
/// A union whose variants all carry nothing is generated as a plain `enum`,
/// and one with any payload as a tagged struct; this names a variant the same
/// way in both. The payload bytes of the struct form are zeroed rather than
/// left undefined so a value crossing the boundary never carries stale stack.
fn abiUnion(comptime Union: type, comptime variant: @TypeOf(.enum_literal)) Union {
    return abiUnionNamed(Union, @tagName(variant));
}

/// `abiUnion` for a variant named by a string rather than an enum literal.
fn abiUnionNamed(comptime Union: type, comptime variant: []const u8) Union {
    if (@typeInfo(Union) == .@"enum") return @field(Union, abiVariantName(Union, variant).?);
    const Tag = @FieldType(Union, "tag");
    var value: Union = std.mem.zeroes(Union);
    value.tag = @field(Tag, abiVariantName(Tag, variant).?);
    return value;
}

/// The member of `Enum` naming `variant`, or null when it has none.
///
/// Glue spells a payloadless union's members in snake_case and a tagged one's
/// in the Roc tag's own PascalCase, so a caller that names a variant one way
/// is matched against both rather than having to know which shape it got.
fn abiVariantName(comptime Enum: type, comptime variant: []const u8) ?[]const u8 {
    comptime {
        if (@hasField(Enum, variant)) return variant;
        var snake: [variant.len * 2]u8 = undefined;
        var len: usize = 0;
        for (variant, 0..) |char, index| {
            if (std.ascii.isUpper(char)) {
                if (index != 0) {
                    snake[len] = '_';
                    len += 1;
                }
                snake[len] = std.ascii.toLower(char);
            } else {
                snake[len] = char;
            }
            len += 1;
        }
        const final = snake[0..len].*;
        if (@hasField(Enum, &final)) return &final;
        return null;
    }
}

/// One payload-carrying variant of a generated closed error union.
///
/// Shaped like `abiTryPayload`: on 32-bit targets glue stores the payload as
/// aligned bytes, on 64-bit it emits an extern union, and the generated
/// `payload_<variant>` accessor is the shared source of truth for the type.
fn abiUnionPayload(
    comptime Union: type,
    comptime tag: @FieldType(Union, "tag"),
    comptime field: []const u8,
    value: anytype,
) Union {
    comptime {
        const accessor = "payload_" ++ field;
        const Expected = @typeInfo(@TypeOf(@field(Union, accessor))).@"fn".return_type.?;
        if (@TypeOf(value) != Expected)
            @compileError("ABI union payload does not match its generated accessor type");
    }

    var result: Union = undefined;
    result.tag = tag;
    if (@sizeOf(usize) == 4) {
        const PayloadStorage = @FieldType(Union, "payload");
        comptime {
            if (@sizeOf(@TypeOf(value)) > @sizeOf(PayloadStorage))
                @compileError("ABI union payload is larger than its generated storage");
            if (@alignOf(@TypeOf(value)) > @alignOf(PayloadStorage))
                @compileError("ABI union payload is more aligned than its generated storage");
        }
        const payload: *@TypeOf(value) = @ptrCast(@alignCast(&result.payload));
        payload.* = value;
    } else {
        @field(result.payload, field) = value;
    }
    return result;
}

fn abiTryOk(comptime Result: type, value: anytype) Result {
    return abiTryPayload(Result, .ok, value);
}

fn abiTryErr(comptime Result: type, err: anytype) Result {
    return abiTryPayload(Result, .err, err);
}

test "ABI Try constructors preserve typed success and error payloads" {
    const ok = abiTryOk(abi.HostFiles_read_textResult, abi.RocStr.empty());
    try std.testing.expectEqual(abi.HostFiles_read_textResultTag.Ok, ok.tag);
    try std.testing.expectEqualStrings("", ok.payload_ok().asSlice());

    const err = abiTryErr(abi.HostFiles_read_textResult, abi.HostFiles_read_textErr.not_found);
    try std.testing.expectEqual(abi.HostFiles_read_textResultTag.Err, err.tag);
    try std.testing.expectEqual(abi.HostFiles_read_textErr.not_found, err.payload_err());
}

fn tilemapLoadError(err: tmx_loader.LoadError) abi.HostTilemap_load_tmxErr {
    return switch (err) {
        error.NotFound => .not_found,
        error.PathInvalid => .path_invalid,
        error.ReadFailed => .read_failed,
        error.Unsupported => .unsupported,
        else => .parse_failed,
    };
}

test "tilemap load failures preserve each typed outcome" {
    try std.testing.expectEqual(abi.HostTilemap_load_tmxErr.not_found, tilemapLoadError(error.NotFound));
    try std.testing.expectEqual(abi.HostTilemap_load_tmxErr.read_failed, tilemapLoadError(error.ReadFailed));
    try std.testing.expectEqual(abi.HostTilemap_load_tmxErr.parse_failed, tilemapLoadError(error.ParseFailed));
    try std.testing.expectEqual(abi.HostTilemap_load_tmxErr.unsupported, tilemapLoadError(error.Unsupported));
}

fn convertTilemapRawMap(host: *RocHost, raw: tmx_loader.RawMap) TilemapRawMap {
    return .{
        .gids = abi.RocListWith(u64, false).fromSlice(raw.gids, host),
        .height = raw.height,
        .layers = convertTilemapLayers(host, raw.layers),
        .map_property_count = raw.map_property_count,
        .map_property_start = raw.map_property_start,
        .objects = convertTilemapObjects(host, raw.objects),
        .points = convertTilemapPoints(host, raw.points),
        .properties = convertTilemapProperties(host, raw.properties),
        .tile_properties = convertTilemapTileProperties(host, raw.tile_properties),
        .tilesets = convertTilemapTilesets(host, raw.tilesets),
        .width = raw.width,
        .tile_height = raw.tile_height,
        .tile_width = raw.tile_width,
    };
}

fn convertTilemapLayers(host: *RocHost, layers: []const tmx_loader.Layer) abi.RocListWith(TilemapRawLayer, true) {
    const list = abi.RocListWith(TilemapRawLayer, true).allocate(layers.len, host);
    if (list.elements_ptr) |elements| {
        for (layers, 0..) |layer, i| {
            elements[i] = .{
                .gid_count = layer.gid_count,
                .gid_start = layer.gid_start,
                .height = layer.height,
                .name = abi.RocStr.fromSlice(layer.name, host),
                .property_count = layer.property_count,
                .property_start = layer.property_start,
                .width = layer.width,
                .opacity = layer.opacity,
                .visible = layer.visible,
            };
        }
    }
    return list;
}

fn convertTilemapObjects(host: *RocHost, objects: []const tmx_loader.Object) abi.RocListWith(TilemapRawObject, true) {
    const list = abi.RocListWith(TilemapRawObject, true).allocate(objects.len, host);
    if (list.elements_ptr) |elements| {
        for (objects, 0..) |object, i| {
            elements[i] = .{
                .id = object.id,
                .name = abi.RocStr.fromSlice(object.name, host),
                .point_count = object.point_count,
                .point_start = object.point_start,
                .property_count = object.property_count,
                .property_start = object.property_start,
                .type_name = abi.RocStr.fromSlice(object.type_name, host),
                .height = object.height,
                .rotation = object.rotation,
                .width = object.width,
                .x = object.x,
                .y = object.y,
                .shape = switch (object.shape) {
                    .rectangle => .rectangle,
                    .point => .point,
                    .ellipse => .ellipse,
                    .polygon => .polygon,
                },
            };
        }
    }
    return list;
}

fn convertTilemapPoints(host: *RocHost, points: []const tmx_loader.Point) abi.RocListWith(TilemapRawPoint, false) {
    const list = abi.RocListWith(TilemapRawPoint, false).allocate(points.len, host);
    if (list.elements_ptr) |elements| {
        for (points, 0..) |point, i| {
            elements[i] = .{ .x = point.x, .y = point.y };
        }
    }
    return list;
}

fn convertTilemapProperties(host: *RocHost, properties: []const tmx_loader.Property) abi.RocListWith(TilemapRawProperty, true) {
    const list = abi.RocListWith(TilemapRawProperty, true).allocate(properties.len, host);
    if (list.elements_ptr) |elements| {
        for (properties, 0..) |property, i| {
            const Value = @FieldType(TilemapRawProperty, "value");
            elements[i] = .{
                .name = abi.RocStr.fromSlice(property.name, host),
                .value = switch (property.value) {
                    .text => |value| abiUnionPayload(Value, .Text, "text", abi.RocStr.fromSlice(value, host)),
                    .integer => |value| abiUnionPayload(Value, .Integer, "integer", value),
                    .number => |value| abiUnionPayload(Value, .Number, "number", value),
                    .flag => |value| abiUnionPayload(Value, .Flag, "flag", value),
                },
            };
        }
    }
    return list;
}

fn convertTilemapTileProperties(host: *RocHost, ranges: []const tmx_loader.TileProperties) abi.RocListWith(TilemapRawTileProperties, false) {
    const list = abi.RocListWith(TilemapRawTileProperties, false).allocate(ranges.len, host);
    if (list.elements_ptr) |elements| {
        for (ranges, 0..) |range, i| {
            elements[i] = .{
                .gid = range.gid,
                .property_count = range.property_count,
                .property_start = range.property_start,
            };
        }
    }
    return list;
}

fn convertTilemapTilesets(host: *RocHost, tilesets: []const tmx_loader.Tileset) abi.RocListWith(TilemapRawTileset, true) {
    const list = abi.RocListWith(TilemapRawTileset, true).allocate(tilesets.len, host);
    if (list.elements_ptr) |elements| {
        for (tilesets, 0..) |tileset, i| {
            elements[i] = .{
                .columns = tileset.columns,
                .first_gid = tileset.first_gid,
                .image_source = abi.RocStr.fromSlice(tileset.image_source, host),
                .name = abi.RocStr.fromSlice(tileset.name, host),
                .property_count = tileset.property_count,
                .property_start = tileset.property_start,
                .tile_count = tileset.tile_count,
                .image_height = tileset.image_height,
                .image_width = tileset.image_width,
                .tile_height = tileset.tile_height,
                .tile_width = tileset.tile_width,
            };
        }
    }
    return list;
}

fn makeTempCString(allocator: std.mem.Allocator, stack: *[CSTRING_STACK_CAPACITY:0]u8, bytes: []const u8) !TempCString {
    const c_len = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    const c_bytes = bytes[0..c_len];

    if (c_len < stack.len) {
        @memcpy(stack[0..c_len], c_bytes);
        stack[c_len] = 0;
        return .{ .ptr = stack[0..c_len :0].ptr, .heap = null, .allocator = allocator };
    }

    const heap = try allocator.alloc(u8, c_len + 1);
    @memcpy(heap[0..c_len], c_bytes);
    heap[c_len] = 0;

    return .{ .ptr = heap[0..c_len :0].ptr, .heap = heap, .allocator = allocator };
}

fn startupFrameCap(pacing: abi.AppFramePacing) c_int {
    return switch (pacing.tag) {
        .Capped => pacing.payload_capped(),
        .Uncapped, .VSync => 0,
    };
}

fn raylibExitKey(key: abi.ExitKeyOrNoExitKey) c_int {
    return switch (key.tag) {
        .ExitKey => key.payload_exit_key(),
        .NoExitKey => 0, // raylib's KEY_NULL
    };
}

fn nonNegativeCInt(value: i32) c_int {
    return if (value > 0) @as(c_int, @intCast(value)) else 0;
}

fn resetHeadlessRuntime(app_config: AppConfig) void {
    capture_session.reset();
    resetVirtualInput();

    capture_screenshot_pending = false;
    // The snapshot is freed before the budget is zeroed: a reset that only
    // forgot the reservation would leave the buffer behind for the next app
    // lifetime to read as if it were its own frame.
    releaseScreenSnapshot();
    screen_snapshot_requested = false;
    still_budget.reset();
    capture_screenshot_path_len = 0;
    capture_recording_path_len = 0;
    capture_output_dir_len = 0;
    capture_recording_bytes = 0;
    capture_clock_offset_ns = 0;
    capture_clock_last_real_ns = 0;
    headless_screen_width = app_config.width;
    headless_screen_height = app_config.height;
    headless_random_state = 0x4d595df4;
    headless_clipboard_len = 0;
    headless_clipboard_set = false;
    headless_render_texture_depth = 0;
    headless_shader_depth = 0;
    shader_value_upload_count = 0;
    render_texture_lease_count = 0;
    render_texture_scissor_bases = @splat(0);
    render_target_sizes = @splat(.{ .height = 0, .width = 0 });
    shader_lease_count = 0;
    blend_scope_count = 0;
    camera_scope_count = 0;
    camera_3d_scope_count = 0;
    headless_textured_triangle_batches = 0;
    headless_textured_triangles = 0;
    scissor_scope_count = 0;
    prepared_text_prepare_calls = 0;
    prepared_text_draw_calls = 0;
    prepared_text_storage_allocations = 0;
}

const FontMetric = abi.FontMetricsGlyphs;

/// The headless font is deliberately small but still proportional. It exercises
/// the pure snapshot path without pretending to have a GPU font resource.
const HEADLESS_GLYPHS = [_]FontMetric{
    .{ .advance_x = 1, .codepoint = '?', .height = 2, .offset_x = 0, .offset_y = 0, .width = 1 },
    .{ .advance_x = 2, .codepoint = 'W', .height = 2, .offset_x = 0, .offset_y = 0, .width = 2 },
    .{ .advance_x = 1, .codepoint = 'i', .height = 2, .offset_x = 0, .offset_y = 0, .width = 1 },
    .{ .advance_x = 1, .codepoint = 0xE9, .height = 2, .offset_x = 0, .offset_y = 0, .width = 1 },
};
const HEADLESS_FONT_BASE_SIZE: f32 = 2;

fn metricAdvance(glyph: FontMetric) f32 {
    return if (glyph.advance_x > 0) glyph.advance_x else glyph.width + glyph.offset_x;
}

fn glyphAdvance(glyphs: []const FontMetric, fallback_index: usize, codepoint: u32) f32 {
    for (glyphs) |glyph| {
        if (glyph.codepoint == codepoint) return metricAdvance(glyph);
    }
    return metricAdvance(glyphs[fallback_index]);
}

const DecodedCodepoint = struct {
    codepoint: u32,
    next: usize,
};

const TextMeasurement = struct {
    width: f32,
    height: f32,
};

/// Input originated as a Roc `Str`, so all non-NUL bytes form valid UTF-8.
fn decodeUtf8(text: []const u8, index: usize) DecodedCodepoint {
    const first: u32 = text[index];
    if (first < 0x80) return .{ .codepoint = first, .next = index + 1 };
    if (first < 0xE0) return .{
        .codepoint = (first - 0xC0) * 64 + @as(u32, text[index + 1]) - 0x80,
        .next = index + 2,
    };
    if (first < 0xF0) return .{
        .codepoint = (first - 0xE0) * 4096 + (@as(u32, text[index + 1]) - 0x80) * 64 + @as(u32, text[index + 2]) - 0x80,
        .next = index + 3,
    };
    return .{
        .codepoint = (first - 0xF0) * 262144 + (@as(u32, text[index + 1]) - 0x80) * 4096 + (@as(u32, text[index + 2]) - 0x80) * 64 + @as(u32, text[index + 3]) - 0x80,
        .next = index + 4,
    };
}

/// Match raylib 6's `MeasureTextEx` from a scalar metric snapshot.
fn measureTextWithMetrics(text: []const u8, glyphs: []const FontMetric, base_size: f32, fallback_index: usize, line_spacing: f32, size: f32, spacing: f32) TextMeasurement {
    if (text.len == 0 or text[0] == 0) return .{ .height = 0, .width = 0 };

    var index: usize = 0;
    var line_width: f32 = 0;
    var widest_width: f32 = 0;
    var line_codepoints: usize = 0;
    var widest_codepoints: usize = 0;
    var height = size;
    while (index < text.len and text[index] != 0) {
        const decoded = decodeUtf8(text, index);
        index = decoded.next;
        if (decoded.codepoint == '\n') {
            widest_width = @max(widest_width, line_width);
            widest_codepoints = @max(widest_codepoints, line_codepoints);
            line_width = 0;
            line_codepoints = 0;
            height += size + line_spacing;
        } else {
            line_width += glyphAdvance(glyphs, fallback_index, decoded.codepoint);
            line_codepoints += 1;
        }
    }
    const width = @max(widest_width, line_width) * (size / base_size) + (@as(f32, @floatFromInt(@max(widest_codepoints, line_codepoints))) - 1) * spacing;
    return .{ .height = height, .width = width };
}

/// Match raylib 6's `MeasureTextEx` for the scalar headless font.
fn headlessMeasureText(text: []const u8, size: f32, spacing: f32) TextMeasurement {
    return measureTextWithMetrics(
        text,
        &HEADLESS_GLYPHS,
        HEADLESS_FONT_BASE_SIZE,
        0,
        RAYLIB_DEFAULT_TEXT_LINE_SPACING,
        size,
        spacing,
    );
}

test "headless text measurement keeps raylib codepoint, newline, and NUL rules" {
    try std.testing.expectEqual(@as(c_int, 6), raylib.majorVersion());
    try std.testing.expectEqual(@as(f32, 2), RAYLIB_DEFAULT_TEXT_LINE_SPACING);

    const iii = headlessMeasureText("iii", 20, 1);
    try std.testing.expectEqual(@as(f32, 32), iii.width);
    try std.testing.expectEqual(@as(f32, 20), iii.height);

    const www = headlessMeasureText("WWW", 20, 1);
    try std.testing.expectEqual(@as(f32, 62), www.width);

    const multibyte = headlessMeasureText("\xC3\xA9", 20, 1);
    try std.testing.expectEqual(@as(f32, 10), multibyte.width);

    const newline = headlessMeasureText("i\nW", 20, 1);
    try std.testing.expectEqual(@as(f32, 20), newline.width);
    try std.testing.expectEqual(@as(f32, 42), newline.height);

    const fallback = headlessMeasureText("\xF0\x9F\x98\x80", 20, 1);
    try std.testing.expectEqual(@as(f32, 10), fallback.width);

    const nul_terminated = headlessMeasureText("i\x00W", 20, 1);
    try std.testing.expectEqual(@as(f32, 10), nul_terminated.width);
}

fn headlessRandomI32(min: i32, max: i32) i32 {
    if (max <= min) return min;

    headless_random_state = headless_random_state *% 1664525 +% 1013904223;
    const span_i64 = @as(i64, max) - @as(i64, min) + 1;
    const offset: i32 = @intCast(@as(u64, headless_random_state) % @as(u64, @intCast(span_i64)));
    return min + offset;
}

test "makeTempCString uses stack storage for small strings" {
    var stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
    var c_string = try makeTempCString(std.testing.allocator, &stack, "hello");
    defer c_string.deinit();

    try std.testing.expect(c_string.heap == null);
    try std.testing.expectEqualStrings("hello", std.mem.span(c_string.ptr));
}

test "makeTempCString allocates long strings" {
    var bytes: [CSTRING_STACK_CAPACITY + 10]u8 = undefined;
    @memset(&bytes, 'x');

    var stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
    var c_string = try makeTempCString(std.testing.allocator, &stack, bytes[0..]);
    defer c_string.deinit();

    try std.testing.expect(c_string.heap != null);
    try std.testing.expectEqual(@as(usize, CSTRING_STACK_CAPACITY + 10), std.mem.span(c_string.ptr).len);
}

test "makeTempCString stops at embedded nul" {
    var stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
    var c_string = try makeTempCString(std.testing.allocator, &stack, "before\x00after");
    defer c_string.deinit();

    try std.testing.expectEqualStrings("before", std.mem.span(c_string.ptr));
}

test "prepared text allocates long native bytes once and retains its loaded font" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), prepared_text_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), font_heap.active());
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    prepared_text_prepare_calls = 0;
    prepared_text_draw_calls = 0;
    prepared_text_storage_allocations = 0;
    var long_text: [CSTRING_STACK_CAPACITY + 128]u8 = undefined;
    @memset(&long_text, 'x');
    const font = storeFont(.headless).?;
    const result = hostedTextPrepareRaw(&roc_host, .{
        .font = font,
        .text = abi.RocStr.fromSlice(&long_text, &roc_host),
        .size = 18,
        .spacing = 1,
    });
    try std.testing.expectEqual(abi.HostText_prepareResultTag.Ok, result.tag);
    const prepared = result.payload_ok().prepared;
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), prepared_text_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), font_heap.active());
    const resource = prepared_text_heap.get(prepared.*).?;
    try std.testing.expectEqual(long_text.len, resource.text.len);
    try std.testing.expectEqual(@as(u8, 0), resource.text.ptr[resource.text.len]);

    for (0..10) |_| {
        abi.increfBox(@ptrCast(prepared), 1);
        hostedDrawPreparedTextRaw(&roc_host, .{
            .prepared = prepared,
            .position = .{ .x = 20, .y = 30 },
            .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        });
    }
    try std.testing.expectEqual(@as(usize, 1), prepared_text_prepare_calls);
    try std.testing.expectEqual(@as(usize, 1), prepared_text_storage_allocations);
    try std.testing.expectEqual(@as(usize, 10), prepared_text_draw_calls);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), prepared_text_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), font_heap.active());

    releaseResourceBox(&roc_host, prepared);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), prepared_text_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), font_heap.active());
}

test "prepared text rejects resource kind confusion and releases transferred owners" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const draw_shader = storeShader(headlessShaderResource()).?;
    hostedDrawPreparedTextRaw(&roc_host, .{
        .prepared = draw_shader,
        .position = .{ .x = 0, .y = 0 },
        .color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    });
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());

    const font_shader = storeShader(headlessShaderResource()).?;
    const result = hostedTextPrepareRaw(&roc_host, .{
        .font = font_shader,
        .text = abi.RocStr.empty(),
        .size = 16,
        .spacing = 1,
    });
    try std.testing.expectEqual(abi.HostText_prepareResultTag.Err, result.tag);
    try std.testing.expectEqual(abi.HostText_prepareErr.font_unavailable, result.payload_err());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), prepared_text_heap.active());
}

test "nested render and shader scopes lease last references until matching end" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const outer_target = storeRenderTexture(.headless).?;
    const inner_target = storeRenderTexture(.headless).?;
    const window_clip = abi.HostDraw_begin_scissorArgs{ .x = 1, .y = 2, .width = 30, .height = 40 };
    const target_clip = abi.HostDraw_begin_scissorArgs{ .x = 3, .y = 4, .width = 10, .height = 20 };
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginScissorRawCode(window_clip));
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginRenderTextureRawCode(.{ .handle = outer_target, .height = 90, .width = 160 }));
    try std.testing.expect(currentSurfaceScissor() == null);
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginScissorRawCode(target_clip));
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginRenderTextureRawCode(.{ .handle = inner_target, .height = 45, .width = 80 }));
    try std.testing.expect(currentSurfaceScissor() == null);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 2), render_texture_heap.active());
    try std.testing.expectEqual(@as(u8, 2), headless_render_texture_depth);
    hostedDrawEndRenderTextureRaw();
    try std.testing.expectEqual(target_clip.width, currentSurfaceScissor().?.width);
    hostedDrawEndScissorRaw();
    try std.testing.expect(currentSurfaceScissor() == null);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), render_texture_heap.active());
    hostedDrawEndRenderTextureRaw();
    try std.testing.expectEqual(window_clip.width, currentSurfaceScissor().?.width);
    hostedDrawEndScissorRaw();
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    try std.testing.expectEqual(@as(u8, 0), headless_render_texture_depth);

    const outer_shader = storeShader(headlessShaderResource()).?;
    const inner_shader = storeShader(headlessShaderResource()).?;
    shader_value_upload_count = 0;
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginShaderRawCode(emptyShaderScope(outer_shader)));
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginShaderRawCode(emptyShaderScope(inner_shader)));
    try std.testing.expectEqual(@as(usize, 2), shader_value_upload_count);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 2), shader_heap.active());
    try std.testing.expectEqual(@as(u8, 2), headless_shader_depth);
    hostedDrawEndShaderRaw();
    try std.testing.expectEqual(@as(usize, 3), shader_value_upload_count);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), shader_heap.active());
    hostedDrawEndShaderRaw();
    try std.testing.expectEqual(@as(usize, 3), shader_value_upload_count);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    try std.testing.expectEqual(@as(u8, 0), headless_shader_depth);

    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginBlendRawCode(.{ .arg0 = .additive }));
    try std.testing.expectEqual(@as(usize, 1), blend_scope_count);
    hostedDrawEndBlendRaw();
    try std.testing.expectEqual(@as(usize, 0), blend_scope_count);
}

test "nested value scopes restore outer state and report bounded saturation" {
    const outer_camera = abi.HostDraw_begin_cameraArgs{
        .target = .{ .x = 10, .y = 20 },
        .offset = .{ .x = 30, .y = 40 },
        .rotation = 5,
        .zoom = 2,
    };
    const inner_camera = abi.HostDraw_begin_cameraArgs{
        .target = .{ .x = 1, .y = 2 },
        .offset = .{ .x = 3, .y = 4 },
        .rotation = 15,
        .zoom = 0.5,
    };
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginCameraCode(outer_camera));
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginCameraCode(inner_camera));
    hostedDrawEndCamera();
    try std.testing.expectEqual(@as(usize, 1), camera_scope_count);
    try std.testing.expectEqual(outer_camera.zoom, camera_scopes[0].zoom);
    hostedDrawEndCamera();

    const outer_scissor = abi.HostDraw_begin_scissorArgs{ .x = 10, .y = 20, .width = 300, .height = 200 };
    const inner_scissor = abi.HostDraw_begin_scissorArgs{ .x = 30, .y = 40, .width = 50, .height = 60 };
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginScissorRawCode(outer_scissor));
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginScissorRawCode(inner_scissor));
    hostedDrawEndScissorRaw();
    try std.testing.expectEqual(@as(usize, 1), scissor_scope_count);
    try std.testing.expectEqual(outer_scissor.width, scissor_scopes[0].width);
    hostedDrawEndScissorRaw();

    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginBlendRawCode(.{ .arg0 = .multiplied }));
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginBlendRawCode(.{ .arg0 = .additive }));
    hostedDrawEndBlendRaw();
    try std.testing.expectEqual(@as(usize, 1), blend_scope_count);
    try std.testing.expectEqual(raylib.BlendMode.multiplied, blend_scopes[0]);
    hostedDrawEndBlendRaw();

    for (0..SCOPE_STACK_LIMIT) |_| try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginBlendRawCode(.{ .arg0 = .alpha }));
    try std.testing.expectEqual(SCOPE_LIMIT, hostedDrawBeginBlendRawCode(.{ .arg0 = .alpha }));
    for (0..SCOPE_STACK_LIMIT) |_| hostedDrawEndBlendRaw();
    try std.testing.expectEqual(@as(usize, 0), blend_scope_count);

    for (0..SCOPE_STACK_LIMIT) |_| try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginCameraCode(outer_camera));
    try std.testing.expectEqual(SCOPE_LIMIT, hostedDrawBeginCameraCode(inner_camera));
    for (0..SCOPE_STACK_LIMIT) |_| hostedDrawEndCamera();
    try std.testing.expectEqual(@as(usize, 0), camera_scope_count);

    for (0..SCOPE_STACK_LIMIT) |_| try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginScissorRawCode(outer_scissor));
    try std.testing.expectEqual(SCOPE_LIMIT, hostedDrawBeginScissorRawCode(inner_scissor));
    for (0..SCOPE_STACK_LIMIT) |_| hostedDrawEndScissorRaw();
    try std.testing.expectEqual(@as(usize, 0), scissor_scope_count);
}

test "3D camera scopes return typed saturation and restore the outer camera" {
    const phase = PhaseScope.enter(.render);
    defer phase.leave();
    defer camera_3d_scope_count = 0;
    const camera = abi.HostDraw_begin_camera_3dArgs{
        .position = .{ .x = 0, .y = 1, .z = 2 },
        .target = .{ .x = 0, .y = 0, .z = 0 },
        .up = .{ .x = 0, .y = 1, .z = 0 },
        .fovy = 60,
    };
    const inner = abi.HostDraw_begin_camera_3dArgs{ .position = camera.position, .target = camera.target, .up = camera.up, .fovy = 90 };
    const ResultTag = abi.HostDraw_begin_camera_3dResultTag;
    try std.testing.expectEqual(ResultTag.Ok, hostedDrawBeginCamera3D(camera).tag);
    try std.testing.expectEqual(ResultTag.Ok, hostedDrawBeginCamera3D(inner).tag);
    hostedDrawEndCamera3D();
    try std.testing.expectEqual(@as(usize, 1), camera_3d_scope_count);
    try std.testing.expectEqual(camera.fovy, camera_3d_scopes[0].fovy);
    for (1..SCOPE_STACK_LIMIT) |_| try std.testing.expectEqual(ResultTag.Ok, hostedDrawBeginCamera3D(inner).tag);
    const saturated = hostedDrawBeginCamera3D(inner);
    try std.testing.expectEqual(ResultTag.Err, saturated.tag);
    try std.testing.expectEqual(abi.HostDraw_begin_camera_3dErr.scope_limit, saturated.payload_err());
    try std.testing.expectEqual(SCOPE_STACK_LIMIT, camera_3d_scope_count);
    for (0..SCOPE_STACK_LIMIT) |_| hostedDrawEndCamera3D();
    try std.testing.expectEqual(@as(usize, 0), camera_3d_scope_count);
}

test "the frame reports the active render target, and the window again once it closes" {
    // This is the case a window size carried in the model gets silently wrong.
    // Inside a render texture the surface being drawn to is the target, so a
    // HUD laid out against the window lands somewhere else entirely -- and
    // nothing about the model says so.
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    const restore_width = headless_screen_width;
    const restore_height = headless_screen_height;
    last_phase_violation = null;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        headless_screen_width = restore_width;
        headless_screen_height = restore_height;
        last_phase_violation = null;
        active_headless = false;
        active_roc_host = null;
    }

    headless_screen_width = 1100;
    headless_screen_height = 760;

    const phase = PhaseScope.enter(.render);
    defer phase.leave();

    const window_size = hostedDrawFrameSizeRaw();
    try std.testing.expectEqual(@as(f32, 1100), window_size.width);
    try std.testing.expectEqual(@as(f32, 760), window_size.height);

    // Real heap-backed targets, taken and released exactly as a running app's
    // are. A zeroed stand-in would make the leases below no-ops and leave the
    // unwinding this test is about untested.
    const outer_target = storeRenderTexture(.headless).?;
    const inner_target = storeRenderTexture(.headless).?;

    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginRenderTextureRawCode(.{ .handle = outer_target, .height = 90, .width = 160 }));
    const outer_size = hostedDrawFrameSizeRaw();
    try std.testing.expectEqual(@as(f32, 160), outer_size.width);
    try std.testing.expectEqual(@as(f32, 90), outer_size.height);

    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginRenderTextureRawCode(.{ .handle = inner_target, .height = 45, .width = 80 }));
    const inner_size = hostedDrawFrameSizeRaw();
    try std.testing.expectEqual(@as(f32, 80), inner_size.width);
    try std.testing.expectEqual(@as(f32, 45), inner_size.height);

    // Closing the inner scope reveals the outer target, not the window: the
    // stack unwinds a level at a time, the same way the native target does.
    hostedDrawEndRenderTextureRaw();
    const reverted = hostedDrawFrameSizeRaw();
    try std.testing.expectEqual(@as(f32, 160), reverted.width);
    try std.testing.expectEqual(@as(f32, 90), reverted.height);

    hostedDrawEndRenderTextureRaw();
    const restored = hostedDrawFrameSizeRaw();
    try std.testing.expectEqual(@as(f32, 1100), restored.width);
    try std.testing.expectEqual(@as(f32, 760), restored.height);

    // The window is asked, not remembered, so a `Window.suggest_size!` called
    // from `update!` reaches the `render!` of the same cycle -- one cycle
    // sooner than a size sampled in `update!` could report it.
    headless_screen_width = 640;
    headless_screen_height = 480;
    const resized = hostedDrawFrameSizeRaw();
    try std.testing.expectEqual(@as(f32, 640), resized.width);
    try std.testing.expectEqual(@as(f32, 480), resized.height);

    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());

    // A refused scope draws nowhere new, so it must not report anywhere new.
    const saturating = storeRenderTexture(.headless).?;
    abi.increfBox(@ptrCast(saturating), SCOPE_STACK_LIMIT);
    for (0..SCOPE_STACK_LIMIT) |_| try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginRenderTextureRawCode(.{ .handle = saturating, .height = 16, .width = 16 }));
    try std.testing.expectEqual(SCOPE_LIMIT, hostedDrawBeginRenderTextureRawCode(.{ .handle = saturating, .height = 999, .width = 999 }));
    const saturated = hostedDrawFrameSizeRaw();
    try std.testing.expectEqual(@as(f32, 16), saturated.width);
    try std.testing.expectEqual(@as(f32, 16), saturated.height);
    for (0..SCOPE_STACK_LIMIT) |_| hostedDrawEndRenderTextureRaw();
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    try std.testing.expectEqual(@as(usize, 0), render_texture_lease_count);

    // Every read above was made from `render!`, which is the only phase that
    // admits one.
    try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
}

test "resource scopes report bounded saturation without leaking transferred owners" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const target = storeRenderTexture(.headless).?;
    abi.increfBox(@ptrCast(target), SCOPE_STACK_LIMIT);
    for (0..SCOPE_STACK_LIMIT) |_| try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginRenderTextureRawCode(.{ .handle = target, .height = 16, .width = 16 }));
    try std.testing.expectEqual(SCOPE_LIMIT, hostedDrawBeginRenderTextureRawCode(.{ .handle = target, .height = 16, .width = 16 }));
    for (0..SCOPE_STACK_LIMIT) |_| hostedDrawEndRenderTextureRaw();
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());

    const shader = storeShader(headlessShaderResource()).?;
    abi.increfBox(@ptrCast(shader), SCOPE_STACK_LIMIT);
    for (0..SCOPE_STACK_LIMIT) |_| try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginShaderRawCode(emptyShaderScope(shader)));
    try std.testing.expectEqual(SCOPE_LIMIT, hostedDrawBeginShaderRawCode(emptyShaderScope(shader)));
    for (0..SCOPE_STACK_LIMIT) |_| hostedDrawEndShaderRaw();
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
}

test "scope kind confusion fails and releases transferred owners" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const shader = storeShader(headlessShaderResource()).?;
    try std.testing.expectEqual(SCOPE_UNAVAILABLE, hostedDrawBeginRenderTextureRawCode(.{ .handle = @ptrCast(shader), .height = 16, .width = 16 }));
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    const target = storeRenderTexture(.headless).?;
    try std.testing.expectEqual(SCOPE_UNAVAILABLE, hostedDrawBeginShaderRawCode(emptyShaderScope(@ptrCast(target))));
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
}

test "invalid headless render target dimensions do not consume a heap slot" {
    active_headless = true;
    defer active_headless = false;
    const before = render_texture_heap.active();
    const target = hostedTextureLoadRenderTargetRaw(.{ .height = 0, .width = 160 });
    try std.testing.expectEqual(abi.HostTexture_load_render_targetResultTag.Err, target.tag);
    try std.testing.expectEqual(abi.HostTexture_load_render_targetErr.render_texture_load_failed, target.payload_err());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(before, render_texture_heap.active());
}

test "shader schema binding is atomic and accepts exactly thirty two fields" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }
    const phase = PhaseScope.enter(.startup);
    defer phase.leave();

    const shader = storeShader(headlessShaderResource()).?;
    var at_limit: [MAX_SHADER_UNIFORMS]abi.HostShader_bind_uniformsArg1 = undefined;
    const shader_kinds = [_]abi.BoolOrFloatOrIntOrSampler2DOrVec2OrVec3OrVec4{ .float, .int, .bool, .vec2, .vec3, .vec4, .sampler2d };
    for (&at_limit, 0..) |*entry, index| entry.* = .{
        .kind = shader_kinds[index % shader_kinds.len],
        .name = abi.RocStr.fromSlice("active", &roc_host),
    };
    const accepted = hostedShaderBindUniformsRaw(&roc_host, retainTestResourceBox(shader), abi.RocList(abi.HostShader_bind_uniformsArg1).fromSlice(&at_limit, &roc_host));
    try std.testing.expectEqual(abi.HostShader_bind_uniformsResultTag.Ok, accepted.tag);
    const resource = shader_heap.get(shader.*).?;
    try std.testing.expectEqual(@as(u8, MAX_SHADER_UNIFORMS), resource.binding_count);
    const original_last = resource.bindings[MAX_SHADER_UNIFORMS - 1];

    var over_limit: [MAX_SHADER_UNIFORMS + 1]abi.HostShader_bind_uniformsArg1 = undefined;
    for (&over_limit) |*entry| entry.* = .{ .kind = .float, .name = abi.RocStr.fromSlice("too_many", &roc_host) };
    const saturated = hostedShaderBindUniformsRaw(&roc_host, retainTestResourceBox(shader), abi.RocList(abi.HostShader_bind_uniformsArg1).fromSlice(&over_limit, &roc_host));
    try std.testing.expectEqual(abi.HostShader_bind_uniformsResultTag.Err, saturated.tag);
    try std.testing.expectEqual(abi.HostShader_bind_uniformsErrTag.ResourceLimit, saturated.payload_err().tag);
    try std.testing.expectEqual(@as(u8, MAX_SHADER_UNIFORMS), resource.binding_count);
    try std.testing.expectEqual(original_last.kind, resource.bindings[MAX_SHADER_UNIFORMS - 1].kind);

    const missing = abi.HostShader_bind_uniformsArg1{ .kind = .float, .name = abi.RocStr.empty() };
    const refused = hostedShaderBindUniformsRaw(&roc_host, retainTestResourceBox(shader), abi.RocList(abi.HostShader_bind_uniformsArg1).fromSlice(&.{missing}, &roc_host));
    try std.testing.expectEqual(abi.HostShader_bind_uniformsResultTag.Err, refused.tag);
    try std.testing.expectEqual(abi.HostShader_bind_uniformsErrTag.UniformNotFound, refused.payload_err().tag);
    try std.testing.expectEqual(@as(u8, 0), refused.payload_err().payload_uniform_not_found());
    try std.testing.expectEqual(@as(u8, MAX_SHADER_UNIFORMS), resource.binding_count);

    releaseResourceBox(&roc_host, shader);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
}

test "shader value batches validate every lane and retain texture owners through scope end" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }
    const phase = PhaseScope.enter(.render);
    defer phase.leave();

    const mismatched = storeShader(headlessShaderResource()).?;
    const mismatch_resource = shader_heap.get(mismatched.*).?;
    mismatch_resource.bindings[0] = .{ .kind = 0, .location = 0 };
    mismatch_resource.binding_count = 1;
    try std.testing.expectEqual(SCOPE_UNAVAILABLE, hostedDrawBeginShaderRawCode(emptyShaderScope(mismatched)));
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());

    const shader = storeShader(headlessShaderResource()).?;
    const resource = shader_heap.get(shader.*).?;
    for (0..8) |index| resource.bindings[index] = .{ .kind = @intCast(index), .location = @intCast(index) };
    resource.binding_count = 8;
    const texture = storeTexture(.{ .headless = .{ .width = 1, .height = 1 } }).?;
    const texture_value = abi.Texture{ .handle = texture, .height = 1, .width = 1 };
    const values = [_]abi.HostDraw_begin_shaderArg1{
        shaderFloatValue(1),
        shaderIntValue(2),
        shaderBoolValue(true),
        shaderVec2Value(2, 3),
        shaderVec3Value(4, 5, 6),
        shaderVec4Value(7, 8, 9, 10),
        shaderVec4Value(11, 12, 13, 14),
        shaderTextureValue(texture_value),
    };
    shader_value_upload_count = 0;
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginShaderRawCode(.{
        .shader = shader,
        .values = abi.RocList(abi.HostDraw_begin_shaderArg1).fromSlice(&values, &roc_host),
    }));
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), shader_heap.active());
    try std.testing.expectEqual(@as(usize, 1), texture_heap.active());
    try std.testing.expectEqual(@as(usize, 1), shader_value_upload_count);
    hostedDrawEndShaderRaw();
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());
}

test "last resource references remain live through owning host operations" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const sound = storeSound(.headless).?;
    hostedAudioPlay(.{ .sound = sound, .volume = 1, .pitch = 1, .pan = 0 });
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), sound_heap.active());

    const music = storeMusic(.headless).?;
    _ = hostedAudioMusicLength(music);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), music_heap.active());

    const texture = storeTexture(.{ .headless = .{ .width = 2, .height = 2 } }).?;
    hostedTextureSetFilterRaw(.{ .handle = texture, .height = 2, .width = 2 }, .bilinear);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());

    const shader = storeShader(headlessShaderResource()).?;
    const shader_resource = shader_heap.get(shader.*).?;
    shader_resource.bindings[0] = .{ .location = 0, .kind = 0 };
    shader_resource.binding_count = 1;
    const float_value = [_]abi.HostDraw_begin_shaderArg1{
        shaderFloatValue(1),
    };
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginShaderRawCode(.{
        .shader = shader,
        .values = abi.RocList(abi.HostDraw_begin_shaderArg1).fromSlice(&float_value, &roc_host),
    }));
    hostedDrawEndShaderRaw();
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());

    const sampler_shader = storeShader(headlessShaderResource()).?;
    const sampler_texture = storeTexture(.{ .headless = .{ .width = 1, .height = 1 } }).?;
    const sampler_resource = shader_heap.get(sampler_shader.*).?;
    sampler_resource.bindings[0] = .{ .location = 0, .kind = 7 };
    sampler_resource.binding_count = 1;
    const sampler_value = abi.Texture{ .handle = sampler_texture, .height = 1, .width = 1 };
    const texture_uniform = [_]abi.HostDraw_begin_shaderArg1{
        shaderTextureValue(sampler_value),
    };
    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginShaderRawCode(.{
        .shader = sampler_shader,
        .values = abi.RocList(abi.HostDraw_begin_shaderArg1).fromSlice(&texture_uniform, &roc_host),
    }));
    hostedDrawEndShaderRaw();
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());

    const target = storeRenderTexture(.headless).?;
    hostedDrawTextureRaw(.{
        .texture = .{ .handle = target, .height = 8, .width = 8 },
        .dest = .{ .height = 8, .width = 8, .x = 0, .y = 0 },
        .origin = .{ .x = 0, .y = 0 },
        .rotation = 0,
        .source = .{ .height = 8, .width = 8, .x = 0, .y = 0 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
}

test "copied shared texture destroys its native resource exactly once after the final reference" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const handle = storeTexture(.{ .headless = .{ .width = 7, .height = 5 } }).?;
    const original = abi.Texture{ .handle = handle, .height = 5, .width = 7 };
    const copied = original;
    copied.incref(1);
    const destroyed_before = texture_destroy_count;

    original.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), texture_heap.active());
    try std.testing.expectEqual(destroyed_before, texture_destroy_count);

    copied.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());
    try std.testing.expectEqual(destroyed_before + 1, texture_destroy_count);

    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(destroyed_before + 1, texture_destroy_count);
}

/// Allocate the real Roc box carried by a resource `stub` value.
///
/// The box is a genuine Roc allocation rather than a fake, so the host's
/// decref of it runs the same path it runs at runtime and the testing allocator
/// reports a leak or a double free either way.
fn allocateTestResourceStub(host: *RocHost) *u64 {
    const handle: *u64 = @ptrCast(@alignCast(abi.allocateBox(@sizeOf(u64), @alignOf(u64), false, host)));
    handle.* = INVALID_RESOURCE_TOKEN;
    return handle;
}

fn allocateTestTextureStub(host: *RocHost, width: f32, height: f32) abi.Texture {
    return .{ .handle = allocateTestResourceStub(host), .width = width, .height = height };
}

/// Take a second reference to a live host resource handle, the way a Roc value
/// copied into two effect calls would. Each hosted effect releases the handle
/// it was passed, so a test that calls two of them against one resource has to
/// hand each its own reference.
fn retainTestResourceBox(handle: *u64) *u64 {
    const refcount: *isize = @ptrFromInt(@intFromPtr(handle) - @sizeOf(isize));
    refcount.* += 1;
    return handle;
}

test "resource-free texture is safe across hosted operations and ordinary deallocation" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());

    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const destroyed_before = texture_destroy_count;
    try std.testing.expect(nativeTextureForToken(INVALID_RESOURCE_TOKEN) == null);

    {
        const scope = PhaseScope.enter(.render);
        defer scope.leave();

        hostedDrawTextureRaw(.{
            .texture = allocateTestTextureStub(&roc_host, 16, 8),
            .dest = .{ .height = 8, .width = 16, .x = 0, .y = 0 },
            .origin = .{ .x = 0, .y = 0 },
            .rotation = 0,
            .source = .{ .height = 8, .width = 16, .x = 0, .y = 0 },
            .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        });

        hostedDrawTextureQuadRaw(.{
            .texture = allocateTestTextureStub(&roc_host, 16, 8),
            .bottom_left = .{ .x = 0, .y = 8 },
            .bottom_right = .{ .x = 16, .y = 8 },
            .q_bottom_left = 1,
            .q_bottom_right = 1,
            .q_top_left = 1,
            .q_top_right = 1,
            .source = .{ .height = 8, .width = 16, .x = 0, .y = 0 },
            .top_left = .{ .x = 0, .y = 0 },
            .top_right = .{ .x = 16, .y = 0 },
            .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        });
    }

    {
        const scope = PhaseScope.enter(.update);
        defer scope.leave();

        hostedTextureSetFilterRaw(allocateTestTextureStub(&roc_host, 16, 8), .bilinear);
        hostedTextureSetWrapRaw(allocateTestTextureStub(&roc_host, 16, 8), .clamp);

        const whole_err = hostedTextureUpdateRawCode(&roc_host, .{
            .pixels = abi.RocListWith(Color, false).empty(),
            .texture = allocateTestTextureStub(&roc_host, 16, 8),
        });
        try std.testing.expectEqual(TEXTURE_UPDATE_NOT_MUTABLE, whole_err);

        const region_err = hostedTextureUpdateRegionRawCode(&roc_host, .{
            .pixels = abi.RocListWith(Color, false).empty(),
            .texture = allocateTestTextureStub(&roc_host, 16, 8),
            .height = 1,
            .width = 1,
            .x = 0,
            .y = 0,
        });
        try std.testing.expectEqual(TEXTURE_UPDATE_NOT_MUTABLE, region_err);
    }

    {
        const scope = PhaseScope.enter(.render);
        defer scope.leave();

        headless_tilemap_draw_calls = 0;
        headless_tilemap_tiles = 0;
        headless_tilemap_last_quad = null;
        const texture = allocateTestTextureStub(&roc_host, 16, 8);
        hostedTilemapDrawRaw(&roc_host, headlessTilemapRequest(&roc_host, texture.handle, .{ .tag = .All, .payload = undefined }, abiUnionPayload(abi.CellsOrEntireMap, .Cells, "cells", @as(abi.CellsOrEntireMapCells, .{ .min_col = 0, .min_row = 0, .max_col = 1, .max_row = 0 }))));
        try std.testing.expectEqual(@as(usize, 1), headless_tilemap_draw_calls);
        try std.testing.expectEqual(@as(usize, 0), headless_tilemap_tiles);
        try std.testing.expect(headless_tilemap_last_quad == null);
    }

    allocateTestTextureStub(&roc_host, 0, 0).decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());
    try std.testing.expectEqual(@as(usize, 0), texture_heap.retiredCount());
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.retiredCount());
    try std.testing.expectEqual(destroyed_before, texture_destroy_count);
}

test "resource-free draw handles are inert, and leave real resources alone" {
    // The Roc side publishes a `stub` for every resource an app can hold in its
    // model -- `Text.font_stub`, `Draw.Shader.stub`, `Draw.RenderTexture.stub`,
    // `Text.Prepared.stub`, `Assets.Store.stub` -- so that a pure test can write
    // a model down. Every resource stub carries the maximum U64 token. The host
    // resolves none of them, refuses the operations they reach, and releases
    // the box exactly once.
    //
    // A real resource of each kind is live throughout, and goes through the
    // same calls itself. Stub traffic must not disturb it, and the operations
    // must still consume exactly the reference they were handed -- which is
    // what a heap built out of zeroed memory could never show.
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), font_heap.active());
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    try std.testing.expectEqual(@as(usize, 0), prepared_text_heap.active());

    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    // Stub tokens resolve nowhere. This is the property every stub rests on,
    // and the reason `stub` can be a pure value at all.
    try std.testing.expect(font_heap.get(INVALID_RESOURCE_TOKEN) == null);
    try std.testing.expect(shader_heap.get(INVALID_RESOURCE_TOKEN) == null);
    try std.testing.expect(render_texture_heap.get(INVALID_RESOURCE_TOKEN) == null);
    try std.testing.expect(prepared_text_heap.get(INVALID_RESOURCE_TOKEN) == null);
    try std.testing.expect(store_heap.get(INVALID_RESOURCE_TOKEN) == null);

    const real_shader = storeShader(headlessShaderResource()).?;
    const real_target = storeRenderTexture(.headless).?;

    {
        const scope = PhaseScope.enter(.startup);
        defer scope.leave();

        // Preparing text with a stub font is refused rather than silently
        // prepared against the default font, and consumes no heap slot.
        const prepared = hostedTextPrepareRaw(&roc_host, .{
            .font = allocateTestResourceStub(&roc_host),
            .text = abi.RocStr.fromSlice("inert", &roc_host),
            .size = 16,
            .spacing = 1,
        });
        try std.testing.expectEqual(abi.HostText_prepareResultTag.Err, prepared.tag);
        try std.testing.expectEqual(abi.HostText_prepareErr.font_unavailable, prepared.payload_err());
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        try std.testing.expectEqual(@as(usize, 0), prepared_text_heap.active());

        // A uniform schema cannot be bound to a stub shader.
        const uniform_schema = abi.HostShader_bind_uniformsArg1{
            .kind = .float,
            .name = abi.RocStr.fromSlice("uTime", &roc_host),
        };
        const bound = hostedShaderBindUniformsRaw(&roc_host, allocateTestResourceStub(&roc_host), abi.RocList(abi.HostShader_bind_uniformsArg1).fromSlice(&.{uniform_schema}, &roc_host));
        try std.testing.expectEqual(abi.HostShader_bind_uniformsResultTag.Err, bound.tag);
        try std.testing.expectEqual(abi.HostShader_bind_uniformsErrTag.ResourceLimit, bound.payload_err().tag);

        // Every store-backed loader reports the read it could not make.
        const store_texture = hostedTextureLoadStoreRaw(&roc_host, .{
            .store = allocateTestResourceStub(&roc_host),
            .path = abi.RocStr.fromSlice("atlas.png", &roc_host),
        });
        try std.testing.expectEqual(abi.HostTexture_load_storeResultTag.Err, store_texture.tag);
        try std.testing.expectEqual(abi.HostTexture_load_storeErr.read_failed, store_texture.payload_err());

        const store_font = hostedTextLoadStoreFontRaw(&roc_host, .{
            .store = allocateTestResourceStub(&roc_host),
            .path = abi.RocStr.fromSlice("body.ttf", &roc_host),
            .glyphs = abi.RocStr.empty(),
            .size = 16,
        });
        try std.testing.expectEqual(abi.HostText_load_store_fontResultTag.Err, store_font.tag);
        try std.testing.expectEqual(abi.HostText_load_store_fontErr.read_failed, store_font.payload_err());

        const store_shader = hostedShaderLoadStoreRaw(&roc_host, .{
            .store = allocateTestResourceStub(&roc_host),
            .stages = abiUnionPayload(ShaderStages, .Fragment, "fragment", abi.RocStr.fromSlice("blur.fs", &roc_host)),
        });
        try std.testing.expectEqual(abi.HostShader_load_storeResultTag.Err, store_shader.tag);
        try std.testing.expectEqual(abi.HostShader_load_storeErr.read_failed, store_shader.payload_err());

        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        try std.testing.expectEqual(@as(usize, 0), font_heap.active());
        try std.testing.expectEqual(@as(usize, 0), texture_heap.active());
    }

    {
        const scope = PhaseScope.enter(.render);
        defer scope.leave();

        // A scope cannot be opened on a stub, and reports the same refusal a
        // released resource would. Nothing is leased, so there is no end call.
        try std.testing.expectEqual(SCOPE_UNAVAILABLE, hostedDrawBeginShaderRawCode(emptyShaderScope(allocateTestResourceStub(&roc_host))));
        try std.testing.expectEqual(@as(usize, 0), shader_lease_count);
        try std.testing.expectEqual(SCOPE_UNAVAILABLE, hostedDrawBeginRenderTextureRawCode(.{
            .handle = allocateTestResourceStub(&roc_host),
            .height = 90,
            .width = 160,
        }));
        try std.testing.expectEqual(@as(usize, 0), render_texture_lease_count);
        try std.testing.expectEqual(@as(u8, 0), headless_render_texture_depth);

        // Drawing stub prepared text is skipped, exactly as drawing a released
        // one is: no draw is counted and nothing faults.
        const draws_before = prepared_text_draw_calls;
        hostedDrawPreparedTextRaw(&roc_host, .{
            .prepared = allocateTestResourceStub(&roc_host),
            .position = .{ .x = 10, .y = 20 },
            .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        });
        try std.testing.expectEqual(draws_before, prepared_text_draw_calls);

        // The real shader and target still open their scopes, and still lease
        // the reference each call was given.
        for (0..3) |_| {
            abi.increfBox(@ptrCast(real_shader), 1);
            try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginShaderRawCode(emptyShaderScope(real_shader)));
        }
        try std.testing.expectEqual(@as(u8, 3), headless_shader_depth);
        for (0..3) |_| hostedDrawEndShaderRaw();
        try std.testing.expectEqual(@as(u8, 0), headless_shader_depth);

        abi.increfBox(@ptrCast(real_target), 1);
        try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginRenderTextureRawCode(.{ .handle = real_target, .height = 90, .width = 160 }));
        hostedDrawEndRenderTextureRaw();
    }

    // The stub traffic touched no slot, and the real resources are still there.
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), shader_heap.active());
    try std.testing.expectEqual(@as(usize, 1), render_texture_heap.active());
    try std.testing.expect(shader_heap.get(real_shader.*) != null);
    try std.testing.expect(render_texture_heap.get(real_target.*) != null);

    releaseResourceBox(&roc_host, real_shader);
    releaseResourceBox(&roc_host, real_target);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
}

test "resource-free audio handles are inert across every sound and music call" {
    // `Audio.Sound.stub` and `Audio.Music.stub` promise that a model built for
    // a pure test can be handed to the platform without playing anything. Every
    // transport call has to reach its unresolvable-handle branch and still
    // release the reference it was passed.
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), sound_heap.active());
    try std.testing.expectEqual(@as(usize, 0), music_heap.active());

    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    try std.testing.expect(sound_heap.get(INVALID_RESOURCE_TOKEN) == null);
    try std.testing.expect(music_heap.get(INVALID_RESOURCE_TOKEN) == null);

    const real_sound = storeSound(.headless).?;
    const real_music = storeMusic(.headless).?;

    {
        const scope = PhaseScope.enter(.update);
        defer scope.leave();

        hostedAudioPlay(.{ .sound = allocateTestResourceStub(&roc_host), .volume = 0.5, .pitch = 1.5, .pan = -0.25 });
        hostedAudioStop(allocateTestResourceStub(&roc_host));
        hostedAudioPause(allocateTestResourceStub(&roc_host));
        hostedAudioResume(allocateTestResourceStub(&roc_host));
        try std.testing.expectEqual(.unavailable, hostedAudioIsPlaying(allocateTestResourceStub(&roc_host)));

        hostedAudioPlayMusic(allocateTestResourceStub(&roc_host));
        hostedAudioStopMusic(allocateTestResourceStub(&roc_host));
        hostedAudioPauseMusic(allocateTestResourceStub(&roc_host));
        hostedAudioResumeMusic(allocateTestResourceStub(&roc_host));
        hostedAudioSetMusicVolume(allocateTestResourceStub(&roc_host), 0.5);
        hostedAudioSetMusicPitch(allocateTestResourceStub(&roc_host), 1.5);
        hostedAudioSetMusicPan(allocateTestResourceStub(&roc_host), -0.25);
        hostedAudioSetMusicRepeat(allocateTestResourceStub(&roc_host), .looping);
        hostedAudioSeekMusic(allocateTestResourceStub(&roc_host), 12.5);

        // A stream that does not exist has no length and has played nothing,
        // rather than reporting whatever the last real stream did.
        try std.testing.expectEqual(.unavailable, hostedAudioIsMusicPlaying(allocateTestResourceStub(&roc_host)));
        try std.testing.expectEqual(@as(f32, 0), hostedAudioMusicLength(allocateTestResourceStub(&roc_host)));
        try std.testing.expectEqual(@as(f32, 0), hostedAudioMusicTimePlayed(allocateTestResourceStub(&roc_host)));

        abi.increfBox(@ptrCast(real_sound), 1);
        try std.testing.expectEqual(.stopped, hostedAudioIsPlaying(real_sound));
        abi.increfBox(@ptrCast(real_music), 1);
        try std.testing.expectEqual(.stopped, hostedAudioIsMusicPlaying(real_music));

        // The real resources go through the same calls. Each consumes the
        // reference it was handed, so each call gets its own.
        for (0..4) |_| {
            abi.increfBox(@ptrCast(real_sound), 1);
            hostedAudioStop(real_sound);
            abi.increfBox(@ptrCast(real_music), 1);
            hostedAudioPauseMusic(real_music);
        }
    }

    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), sound_heap.active());
    try std.testing.expectEqual(@as(usize, 1), music_heap.active());
    try std.testing.expect(sound_heap.get(real_sound.*) != null);
    try std.testing.expect(music_heap.get(real_music.*) != null);

    releaseResourceBox(&roc_host, real_sound);
    releaseResourceBox(&roc_host, real_music);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), sound_heap.active());
    try std.testing.expectEqual(@as(usize, 0), music_heap.active());
}

fn headlessTilemapRequest(
    host: *RocHost,
    texture: *u64,
    selection: abi.AllOrOnlyOrWithRole,
    within: abi.CellsOrEntireMap,
) abi.HostTilemap_drawArgs {
    const gids = [_]u64{
        1,
        TILED_FLIP_HORIZONTAL | 1,
        0,
        2,
        0,
        1,
        1,
        1,
        1,
        1,
        1,
        1,
    };
    const layers = [_]abi.HostTilemap_drawArg0Layers{
        .{ .gid_count = 6, .gid_start = 0, .height = 2, .width = 3, .role = .drawn, .visible = true },
        .{ .gid_count = 6, .gid_start = 6, .height = 2, .width = 3, .role = .hidden, .visible = true },
    };
    const tilesets = [_]abi.HostTilemap_drawArg0Tilesets{
        .{
            .columns = 2,
            .first_gid = 1,
            .texture = .{ .handle = texture, .height = 16, .width = 16 },
            .tile_height = 8,
            .tile_width = 8,
        },
    };
    return .{
        .gids = abi.RocListWith(u64, false).fromSlice(&gids, host),
        .layers = abi.RocListWith(abi.HostTilemap_drawArg0Layers, false).fromSlice(&layers, host),
        .tilesets = abi.RocList(abi.HostTilemap_drawArg0Tilesets).fromSlice(&tilesets, host),
        .map_tile_height = 16,
        .map_tile_width = 16,
        .origin_x = 10,
        .origin_y = 20,
        .layers_selected = selection,
        .within = within,
    };
}

fn headlessTextureInstances(host: *RocHost, count: usize) abi.RocListWith(abi.HostDraw_texture_instancesArg0Instances, false) {
    const list = abi.RocListWith(abi.HostDraw_texture_instancesArg0Instances, false).allocate(count, host);
    const items = list.elements_ptr.?;
    for (0..count) |index| {
        const offset: f32 = @floatFromInt(index);
        items[index] = .{
            .source = .{ .x = 0, .y = 0, .width = 16, .height = 8 },
            .dest = .{ .x = offset * 16, .y = 0, .width = 16, .height = 8 },
            .origin = .{ .x = 0, .y = 0 },
            .rotation = 0,
            .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        };
    }
    return list;
}

test "one instance batch crosses once and releases its texture and list" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    headless_texture_instance_batches = 0;
    headless_texture_instances = 0;
    const phase = PhaseScope.enter(.render);
    defer {
        phase.leave();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const texture = storeTexture(.{ .headless = .{ .width = 16, .height = 8 } }).?;
    hostedDrawTextureInstancesRaw(&roc_host, .{
        .texture = .{ .handle = texture, .width = 16, .height = 8 },
        .instances = headlessTextureInstances(&roc_host, 4),
    });
    try std.testing.expectEqual(@as(usize, 1), headless_texture_instance_batches);
    try std.testing.expectEqual(@as(usize, 4), headless_texture_instances);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());

    // A handle of the wrong kind is the same failure an app sees after a
    // release: nothing is drawn, and both transferred references still go back.
    const shader = storeShader(headlessShaderResource()).?;
    hostedDrawTextureInstancesRaw(&roc_host, .{
        .texture = .{ .handle = shader, .width = 1, .height = 1 },
        .instances = headlessTextureInstances(&roc_host, 3),
    });
    try std.testing.expectEqual(@as(usize, 1), headless_texture_instance_batches);
    try std.testing.expectEqual(@as(usize, 4), headless_texture_instances);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
}

test "an instance batch called from update is rejected" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    const phase = PhaseScope.enter(.update);
    last_phase_violation = null;
    defer {
        last_phase_violation = null;
        phase.leave();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const texture = storeTexture(.{ .headless = .{ .width = 16, .height = 8 } }).?;
    hostedDrawTextureInstancesRaw(&roc_host, .{
        .texture = .{ .handle = texture, .width = 16, .height = 8 },
        .instances = headlessTextureInstances(&roc_host, 2),
    });

    const violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Draw.texture_instances!", violation.operation);
    try std.testing.expect(violation.allowed.eql(PhaseSet.initOne(.render)));
    try std.testing.expectEqual(Phase.update, violation.actual);
}

test "one tilemap host call draws a culled batch and releases texture owners" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    headless_tilemap_draw_calls = 0;
    headless_tilemap_tiles = 0;
    headless_tilemap_last_quad = null;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const texture = storeTexture(.{ .headless = .{ .width = 16, .height = 8 } }).?;
    hostedTilemapDrawRaw(&roc_host, headlessTilemapRequest(&roc_host, texture, .{ .tag = .All, .payload = undefined }, abiUnionPayload(abi.CellsOrEntireMap, .Cells, "cells", @as(abi.CellsOrEntireMapCells, .{ .min_col = 0, .min_row = 0, .max_col = 1, .max_row = 0 }))));

    try std.testing.expectEqual(@as(usize, 1), headless_tilemap_draw_calls);
    try std.testing.expectEqual(@as(usize, 2), headless_tilemap_tiles);
    const quad = headless_tilemap_last_quad.?;
    try std.testing.expectEqual(TILED_FLIP_HORIZONTAL | 1, quad.raw_gid);
    try std.testing.expectEqual(@as(f32, 42), quad.top_left.x);
    try std.testing.expectEqual(@as(f32, 26), quad.top_right.x);
    try std.testing.expectEqual(@as(f32, 20), quad.top_left.y);
    try std.testing.expectEqual(@as(f32, 36), quad.bottom_left.y);
    try std.testing.expectEqual(@as(f32, 0), quad.source.x);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());
}

test "role batching cannot select hidden layers but named selection can" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    headless_tilemap_tiles = 0;
    const rejected_texture = storeTexture(.{ .headless = .{ .width = 16, .height = 8 } }).?;
    hostedTilemapDrawRaw(&roc_host, headlessTilemapRequest(&roc_host, rejected_texture, abiUnionPayload(abi.AllOrOnlyOrWithRole, .WithRole, "with_role", abi.DrawnOrSolid.solid), .{ .tag = .EntireMap, .payload = undefined }));
    try std.testing.expectEqual(@as(usize, 0), headless_tilemap_tiles);

    const named_texture = storeTexture(.{ .headless = .{ .width = 16, .height = 8 } }).?;
    hostedTilemapDrawRaw(&roc_host, headlessTilemapRequest(&roc_host, named_texture, abiUnionPayload(abi.AllOrOnlyOrWithRole, .Only, "only", @as(u64, 1)), .{ .tag = .EntireMap, .payload = undefined }));
    try std.testing.expectEqual(@as(usize, 6), headless_tilemap_tiles);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());
}

test "render target textures report not mutable and release ownership" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const target = storeRenderTexture(.headless).?;
    const err = hostedTextureUpdateRawCode(&roc_host, .{
        .pixels = abi.RocListWith(Color, false).empty(),
        .texture = .{ .handle = target, .height = 4, .width = 4 },
    });
    try std.testing.expectEqual(TEXTURE_UPDATE_NOT_MUTABLE, err);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
}

test "every fixed resource heap reports capacity plus one as ResourceLimit" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    // Past the duration cap is refused before a slot is looked at, headless
    // or not, so a long sound is never quietly made shorter.
    var tone: abi.HostAudio_gen_soundArgs = .{
        .freq_start = 440,
        .freq_end = 440,
        .ms = raylib.MAX_GEN_SOUND_MS + 1,
        .attack_ms = 5,
        .decay_ms = 12,
        .sustain = 0.8,
        .release_ms = 8,
        .volume = 0.55,
        .waveform = .sine,
    };
    const too_long = hostedAudioGenSound(tone);
    try std.testing.expectEqual(abi.HostAudio_gen_soundResultTag.Err, too_long.tag);
    try std.testing.expectEqual(abi.HostAudio_gen_soundErr.sound_generation_failed, too_long.payload_err());

    var sounds: [128]*u64 = undefined;
    for (&sounds) |*sound| sound.* = storeSound(.headless).?;
    tone.ms = 20;
    const refused_tone = hostedAudioGenSound(tone);
    try std.testing.expectEqual(abi.HostAudio_gen_soundResultTag.Err, refused_tone.tag);
    try std.testing.expectEqual(abi.HostAudio_gen_soundErr.resource_limit, refused_tone.payload_err());
    for (sounds) |sound| releaseResourceBox(&roc_host, sound);

    var music: [16]*u64 = undefined;
    for (&music) |*item| item.* = storeMusic(.headless).?;
    const readme_store = openTestStore(&roc_host, ".");
    const refused_music = hostedAudioLoadMusic(&roc_host, .{ .store = readme_store, .path = abi.RocStr.fromSlice("README.md", &roc_host) });
    try std.testing.expectEqual(abi.HostAudio_load_musicResultTag.Err, refused_music.tag);
    try std.testing.expectEqual(abi.HostAudio_load_musicErr.resource_limit, refused_music.payload_err());
    for (music) |item| releaseResourceBox(&roc_host, item);

    var textures: [128]*u64 = undefined;
    for (&textures) |*texture| texture.* = storeTexture(.{ .headless = .{ .width = 1, .height = 1 } }).?;
    const generated_texture = hostedTextureGenerateColorRaw(.{
        .height = 1,
        .width = 1,
        .color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    });
    try std.testing.expectEqual(abi.HostTexture_generate_colorResultTag.Err, generated_texture.tag);
    try std.testing.expectEqual(abi.HostTexture_generate_colorErr.resource_limit, generated_texture.payload_err());
    for (textures) |texture| releaseResourceBox(&roc_host, texture);

    var targets: [32]*u64 = undefined;
    for (&targets) |*target| target.* = storeRenderTexture(.headless).?;
    const refused_target = hostedTextureLoadRenderTargetRaw(.{ .height = 1, .width = 1 });
    try std.testing.expectEqual(abi.HostTexture_load_render_targetResultTag.Err, refused_target.tag);
    try std.testing.expectEqual(abi.HostTexture_load_render_targetErr.resource_limit, refused_target.payload_err());
    for (targets) |target| releaseResourceBox(&roc_host, target);

    var shaders: [32]*u64 = undefined;
    for (&shaders) |*shader| shader.* = storeShader(headlessShaderResource()).?;
    const refused_shader = hostedShaderLoadSourceRaw(&roc_host, abiUnionPayload(ShaderStages, .Fragment, "fragment", abi.RocStr.fromSlice("shader", &roc_host)));
    try std.testing.expectEqual(abi.HostShader_load_sourceResultTag.Err, refused_shader.tag);
    try std.testing.expectEqual(abi.HostShader_load_sourceErr.resource_limit, refused_shader.payload_err());
    for (shaders) |shader| releaseResourceBox(&roc_host, shader);

    var fonts: [32]*u64 = undefined;
    for (&fonts) |*font| font.* = storeFont(.headless).?;
    const refused_font = hostedTextLoadFontRaw(&roc_host, .{
        .bytes = abi.RocListWith(u8, false).fromSlice("font", &roc_host),
        .glyphs = abi.RocStr.empty(),
        .format = .ttf,
        .size = 16,
    });
    try std.testing.expectEqual(abi.HostText_load_fontResultTag.Err, refused_font.tag);
    try std.testing.expectEqual(abi.HostText_load_fontErr.resource_limit, refused_font.payload_err());
    for (fonts) |font| releaseResourceBox(&roc_host, font);

    var prepared_texts: [256]*u64 = undefined;
    for (&prepared_texts) |*prepared| {
        const result = hostedTextPrepareRaw(&roc_host, .{
            .font = defaultFontHandle(),
            .text = abi.RocStr.empty(),
            .size = 16,
            .spacing = 1,
        });
        try std.testing.expectEqual(abi.HostText_prepareResultTag.Ok, result.tag);
        prepared.* = result.payload_ok().prepared;
    }
    const refused_text = hostedTextPrepareRaw(&roc_host, .{
        .font = defaultFontHandle(),
        .text = abi.RocStr.empty(),
        .size = 16,
        .spacing = 1,
    });
    try std.testing.expectEqual(abi.HostText_prepareResultTag.Err, refused_text.tag);
    try std.testing.expectEqual(abi.HostText_prepareErr.resource_limit, refused_text.payload_err());
    for (prepared_texts) |prepared| releaseResourceBox(&roc_host, prepared);

    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), sound_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), music_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), font_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), texture_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), prepared_text_heap.active());
}

fn storeFont(resource: FontResource) ?*u64 {
    return font_heap.insert(0, resource) orelse {
        var rejected = resource;
        destroyFont(&rejected);
        return null;
    };
}

fn defaultFontHandle() *u64 {
    return &default_font_box.token;
}

test "the built-in font is token zero and consumes no font heap slot" {
    try std.testing.expectEqual(@as(u64, 0), defaultFontHandle().*);
    try std.testing.expectEqual(@as(usize, 0), font_heap.active());
}

fn releaseStartupFontHandle(host: *RocHost) void {
    if (startup_font_handle) |handle| releaseResourceBox(host, handle);
    startup_font_handle = null;
}

fn configuredStartupFont(host: *RocHost) abi.HostText_startup_default_fontResult {
    const Result = abi.HostText_startup_default_fontResult;
    const Error = abi.HostText_startup_default_fontErr;
    enforcePhase(.app_io_load_default_font);
    const effect = EffectScope.begin("App.Io.load_default_font!", if (startup_font_config) |font| font.path.len else 0);
    defer effect.end();
    const config = startup_font_config orelse return abiTryOk(Result, completeFont(host, defaultFontHandle()));
    if (!isSafeStoreRelativePath(config.path)) return abiTryErr(Result, Error.asset_path_invalid);
    if (config.size <= 0) return abiTryErr(Result, Error.font_load_failed);

    if (startup_font_handle) |handle| {
        abi.increfBox(@ptrCast(handle), 1);
        return abiTryOk(Result, completeFont(host, handle));
    }

    const file_type = fontFileTypeFromPath(config.path) orelse return abiTryErr(Result, Error.font_load_failed);
    const allocator = allocatorFromHost(host);
    const bytes = std.Io.Dir.cwd().readFileAlloc(mainThreadIo(), config.path, allocator, .limited(MAX_ASSET_FILE_BYTES)) catch |err| {
        return abiTryErr(Result, switch (err) {
            error.FileNotFound => Error.asset_not_found,
            else => Error.asset_read_failed,
        });
    };
    defer allocator.free(bytes);

    const handle = if (headlessMode())
        storeFont(.headless)
    else blk: {
        const font = raylib.loadFontFromMemory(file_type, bytes, config.size, &.{}) orelse return abiTryErr(Result, Error.font_load_failed);
        break :blk storeFont(.{ .native = font });
    };
    const stored = handle orelse return abiTryErr(Result, Error.resource_limit);
    startup_font_handle = stored;
    abi.increfBox(@ptrCast(stored), 1);
    return abiTryOk(Result, completeFont(host, stored));
}

fn exportedTextStartupDefaultFontRaw() callconv(.c) abi.HostText_startup_default_fontResult {
    return configuredStartupFont(activeHost());
}

test "configured startup font loads once and returns retained aliases" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), font_heap.active());
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    startup_font_config = .{ .path = "examples/live_plot/assets/fonts/LiberationSans-Regular.ttf", .size = 24 };
    const phase = PhaseScope.enter(.startup);
    defer {
        phase.leave();
        font_heap.deinitAll();
        startup_font_handle = null;
        startup_font_config = null;
        active_headless = false;
        active_roc_host = null;
    }

    const first = configuredStartupFont(&roc_host);
    const second = configuredStartupFont(&roc_host);
    try std.testing.expectEqual(abi.HostText_startup_default_fontResultTag.Ok, first.tag);
    try std.testing.expectEqual(abi.HostText_startup_default_fontResultTag.Ok, second.tag);
    try std.testing.expectEqual(first.payload_ok().handle, second.payload_ok().handle);
    try std.testing.expectEqual(@as(usize, 1), font_heap.active());
    first.decref(&roc_host);
    second.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), font_heap.active());
}

fn storePreparedText(resource: PreparedTextResource) ?*u64 {
    return prepared_text_heap.insert(0, resource) orelse {
        var rejected = resource;
        destroyPreparedText(&rejected);
        return null;
    };
}

fn storeTexture(resource: TextureResource) ?*u64 {
    return texture_heap.insert(0, resource) orelse {
        var rejected = resource;
        destroyTexture(&rejected);
        return null;
    };
}

fn texturePixelCount(width: i32, height: i32) ?usize {
    if (width <= 0 or height <= 0) return null;
    return std.math.mul(usize, @intCast(width), @intCast(height)) catch null;
}

test "a structurally valid texture upload is not refused for host capacity" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    const scope = PhaseScope.enter(.update);
    defer {
        scope.leave();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    // This exceeds the former 4 MiB per-cycle budget. The command owns the
    // explicit payload already, so capacity must not turn it into a no-op.
    const width: i32 = 1025;
    const height: i32 = 1024;
    const pixels = try std.testing.allocator.alloc(Color, @as(usize, @intCast(width * height)));
    defer std.testing.allocator.free(pixels);
    @memset(pixels, .{ .r = 1, .g = 2, .b = 3, .a = 255 });
    const handle = storeTexture(.{ .headless = .{ .width = width, .height = height } }).?;
    const result = hostedTextureUpdateRawCode(&roc_host, .{
        .pixels = abi.RocListWith(Color, false).fromSlice(pixels, &roc_host),
        .texture = .{ .handle = handle, .height = @floatFromInt(height), .width = @floatFromInt(width) },
    });
    try std.testing.expectEqual(TEXTURE_UPDATE_OK, result);
}

test "texture pixel count validates dimensions" {
    try std.testing.expectEqual(@as(?usize, 16), texturePixelCount(4, 4));
    try std.testing.expectEqual(@as(?usize, null), texturePixelCount(0, 4));
    try std.testing.expectEqual(@as(?usize, null), texturePixelCount(4, -1));
}

test "texture updates validate native dimensions instead of public metadata" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    const scope = PhaseScope.enter(.update);
    defer {
        scope.leave();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const pixels = @as([6]Color, @splat(.{ .r = 1, .g = 2, .b = 3, .a = 255 }));
    const whole_handle = storeTexture(.{ .headless = .{ .width = 2, .height = 3 } }).?;
    const whole_err = hostedTextureUpdateRawCode(&roc_host, .{
        .pixels = abi.RocListWith(Color, false).fromSlice(&pixels, &roc_host),
        .texture = .{ .handle = whole_handle, .height = 99, .width = 99 },
    });
    try std.testing.expectEqual(TEXTURE_UPDATE_OK, whole_err);

    const region_handle = storeTexture(.{ .headless = .{ .width = 2, .height = 3 } }).?;
    const region_err = hostedTextureUpdateRegionRawCode(&roc_host, .{
        .pixels = abi.RocListWith(Color, false).fromSlice(pixels[0..2], &roc_host),
        .texture = .{ .handle = region_handle, .height = 99, .width = 99 },
        .height = 1,
        .width = 2,
        .x = 1,
        .y = 0,
    });
    try std.testing.expectEqual(TEXTURE_UPDATE_OUT_OF_BOUNDS, region_err);
}

const ImageFormat = @FieldType(abi.HostTexture_load_bytesArgs, "format");

fn imageFileType(format: ImageFormat) [*:0]const u8 {
    return switch (format) {
        .png => ".png",
        .jpeg => ".jpg",
        .bmp => ".bmp",
        .gif => ".gif",
        .qoi => ".qoi",
    };
}

fn fontFileType(format: @FieldType(abi.HostText_load_fontArgs, "format")) [*:0]const u8 {
    return switch (format) {
        .ttf => ".ttf",
        .otf => ".otf",
    };
}

/// Printable ASCII, the set raylib bakes when a font load names no codepoints.
const FONT_ASCII_FIRST: c_int = 32;
const FONT_ASCII_LAST: c_int = 126;
const FONT_ASCII_COUNT: usize = FONT_ASCII_LAST - FONT_ASCII_FIRST + 1;
/// `Draw.max_font_glyphs`: the Roc adapter refuses more before calling the host.
const MAX_FONT_GLYPHS: usize = 1024;

/// The codepoints a font load bakes for the `glyphs` the app named. ASCII in
/// `glyphs` adds nothing, so `glyphs` without a character beyond ASCII gives
/// no codepoints and raylib bakes its own printable-ASCII set. Otherwise the
/// result is printable ASCII followed by the distinct codepoints beyond ASCII
/// in ascending order. The caller frees the result.
fn fontCodepoints(allocator: std.mem.Allocator, glyphs: []const u8) error{ InvalidUtf8, TooManyGlyphs, OutOfMemory }![]const c_int {
    const view = std.unicode.Utf8View.init(glyphs) catch return error.InvalidUtf8;
    var codepoints: []c_int = &.{};
    errdefer allocator.free(codepoints);
    var count = FONT_ASCII_COUNT;
    var it = view.iterator();
    while (it.nextCodepoint()) |scalar| {
        if (scalar < 128) continue;
        const codepoint: c_int = scalar;
        if (codepoints.len == 0) {
            codepoints = try allocator.alloc(c_int, FONT_ASCII_COUNT + @min(glyphs.len, MAX_FONT_GLYPHS));
            for (codepoints[0..FONT_ASCII_COUNT], 0..) |*slot, offset| slot.* = FONT_ASCII_FIRST + @as(c_int, @intCast(offset));
        }
        const extras = codepoints[FONT_ASCII_COUNT..count];
        const at = std.sort.lowerBound(c_int, extras, codepoint, orderCodepoint);
        if (at < extras.len and extras[at] == codepoint) continue;
        if (count == codepoints.len) return error.TooManyGlyphs;
        std.mem.copyBackwards(c_int, codepoints[FONT_ASCII_COUNT + at + 1 .. count + 1], extras[at..]);
        codepoints[FONT_ASCII_COUNT + at] = codepoint;
        count += 1;
    }
    if (codepoints.len == 0) return &.{};
    return allocator.realloc(codepoints, count);
}

fn orderCodepoint(target: c_int, item: c_int) std.math.Order {
    return std.math.order(target, item);
}

test "font codepoints add distinct glyphs beyond ASCII to printable ASCII" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), (try fontCodepoints(allocator, "")).len);
    try std.testing.expectEqual(@as(usize, 0), (try fontCodepoints(allocator, "abc\n\t\x7f")).len);

    const baked = try fontCodepoints(allocator, "·°a°é\n");
    defer allocator.free(baked);
    try std.testing.expectEqual(FONT_ASCII_COUNT + 3, baked.len);
    try std.testing.expectEqual(FONT_ASCII_FIRST, baked[0]);
    try std.testing.expectEqual(FONT_ASCII_LAST, baked[FONT_ASCII_COUNT - 1]);
    try std.testing.expectEqualSlices(c_int, &.{ 0xB0, 0xB7, 0xE9 }, baked[FONT_ASCII_COUNT..]);

    try std.testing.expectError(error.InvalidUtf8, fontCodepoints(allocator, "\xff"));

    var many: [(MAX_FONT_GLYPHS + 1) * 3]u8 = undefined;
    var len: usize = 0;
    for (0..MAX_FONT_GLYPHS + 1) |index| {
        len += try std.unicode.utf8Encode(@intCast(0x4E00 + index), many[len..]);
    }
    try std.testing.expectError(error.TooManyGlyphs, fontCodepoints(allocator, many[0..len]));
    const at_cap = try fontCodepoints(allocator, many[0 .. len - 3]);
    defer allocator.free(at_cap);
    try std.testing.expectEqual(FONT_ASCII_COUNT + MAX_FONT_GLYPHS, at_cap.len);
}

/// Portable store-relative asset names use `/` regardless of host OS. We
/// reject backslashes too: accepting them would make a Windows-only traversal
/// spelling and would undermine the portable manifest namespace.
fn isSafeStoreRelativePath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null or std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

fn storeErrorDescription(err: abi.HostStore_openErr) []const u8 {
    return switch (err) {
        .permission_denied => "the handle the store was opened from reaches nothing",
        .path_invalid => "the store's directory meets a symbolic link beneath its handle",
        .root_not_found => "root directory was not found",
        .root_not_directory => "root is not a directory",
        .root_unreadable => "root directory is not readable",
        .manifest_missing => "required roc-assets.manifest was not found",
        .manifest_unreadable => "required roc-assets.manifest could not be read",
        .manifest_malformed => "roc-assets.manifest is malformed",
        .asset_set_mismatch => "manifest asset_set does not match",
        .schema_mismatch => "manifest schema does not match",
        .content_version_mismatch => "manifest content_version does not match",
        .content_hash_mismatch => "manifest content_sha256 does not match",
        .resource_limit => "asset-store resource limit reached",
    };
}

fn storeOpenError(error_value: anyerror) abi.HostStore_openErr {
    return switch (error_value) {
        error.PathInvalid => .path_invalid,
        error.NotGranted => .permission_denied,
        error.FileNotFound => .root_not_found,
        error.NotDir => .root_not_directory,
        error.OutOfMemory => .resource_limit,
        error.AccessDenied => .root_unreadable,
        else => .root_unreadable,
    };
}

/// Open the directory a `Files.ReadDir` names as a store: its root, then the
/// path beneath it, walked without following a link.
fn openStoreDirectoryIn(io: std.Io, root: []const u8, path: []const u8) !std.Io.Dir {
    var base = try confined_path.openRoot(io, root, false);
    defer base.close(io);
    return confined_path.openDir(io, base, path, .{});
}

/// The outcome of one directory open or one store-relative read, carried back
/// from a blocking worker as plain host data.
const StoreDirOpen = union(enum) { dir: std.Io.Dir, failed: anyerror };
const StoreDirRead = union(enum) { bytes: []u8, failed: anyerror };

/// Open a store root, and read a file beneath one, on zio's blocking pool.
///
/// These take the same path `writeFileWaiting` does rather than the runtime's
/// own file backend, for a reason of its own: a store keeps its directory
/// handle for the life of the store and closes it on the frame thread, so
/// handing that descriptor to the event loop for one read and to the blocking
/// implementation later would mix two ownership models over one fd. The pool
/// parks the calling task exactly as the event loop would, and the worker sees
/// only the host-owned directory, path and bytes -- never a Roc value.
fn openStoreDirectoryBlocking(allocator: std.mem.Allocator, root: []const u8, path: []const u8) StoreDirOpen {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const dir = openStoreDirectoryIn(threaded.io(), root, path) catch |err| return .{ .failed = err };
    return .{ .dir = dir };
}

fn openStoreDirectoryWaiting(allocator: std.mem.Allocator, root: []const u8, path: []const u8) StoreDirOpen {
    const owned = std.mem.concat(allocator, u8, &.{ root, path }) catch |err| return .{ .failed = err };
    defer allocator.free(owned);
    return runBeneath("store open", openStoreDirectoryBlocking, .{ allocator, owned[0..root.len], owned[root.len..] });
}

fn readDirFileBlocking(allocator: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, limit: usize) StoreDirRead {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const bytes = confined_path.readFileAlloc(threaded.io(), dir, path, allocator, .limited(limit)) catch |err| return .{ .failed = err };
    return .{ .bytes = bytes };
}

fn readDirFileWaiting(allocator: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, limit: usize) StoreDirRead {
    const scope = WaitScope.enter();
    defer scope.leave();
    const park = AppTasks.observePark("store read", 0);
    defer AppTasks.observeResume(park, "store read");
    const rt = AppTasks.currentRuntime() orelse return readDirFileBlocking(allocator, dir, path, limit);
    var blocking = rt.spawnBlocking(readDirFileBlocking, .{ allocator, dir, path, limit }) catch
        return readDirFileBlocking(allocator, dir, path, limit);
    return blocking.join();
}

const ParsedAssetManifest = struct {
    asset_set: ?[]const u8 = null,
    schema: ?u32 = null,
    content_version: ?u32 = null,
    content_hash: ?[]const u8 = null,
};

fn manifestValue(raw: []const u8) ?[]const u8 {
    const value = std.mem.trim(u8, raw, " \t\r");
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') return value[1 .. value.len - 1];
    return if (value.len == 0) null else value;
}

fn parseAssetManifest(bytes: []const u8) ?ParsedAssetManifest {
    var manifest = ParsedAssetManifest{};
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const equals_at = std.mem.indexOfScalar(u8, line, '=') orelse return null;
        const key = std.mem.trim(u8, line[0..equals_at], " \t");
        const value = manifestValue(line[equals_at + 1 ..]) orelse return null;
        if (std.mem.eql(u8, key, "asset_set")) {
            if (manifest.asset_set != null) return null;
            manifest.asset_set = value;
        } else if (std.mem.eql(u8, key, "schema")) {
            if (manifest.schema != null) return null;
            manifest.schema = std.fmt.parseInt(u32, value, 10) catch return null;
        } else if (std.mem.eql(u8, key, "content_version")) {
            if (manifest.content_version != null) return null;
            manifest.content_version = std.fmt.parseInt(u32, value, 10) catch return null;
        } else if (std.mem.eql(u8, key, "content_sha256")) {
            if (manifest.content_hash != null or !isSha256Hex(value)) return null;
            manifest.content_hash = value;
        }
    }
    return manifest;
}

fn isSha256Hex(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |byte| {
        const hex = (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f') or (byte >= 'A' and byte <= 'F');
        if (!hex) return false;
    }
    return true;
}

fn matchAssetManifest(manifest: ParsedAssetManifest, asset_set: []const u8, schema: u32, content_version: u32, expected_hash: ?[]const u8) ?abi.HostStore_openErr {
    if (manifest.asset_set == null or !std.mem.eql(u8, manifest.asset_set.?, asset_set)) return .asset_set_mismatch;
    if (manifest.schema == null or manifest.schema.? != schema) return .schema_mismatch;
    if (manifest.content_version == null or manifest.content_version.? != content_version) return .content_version_mismatch;
    if (expected_hash) |hash| {
        if (manifest.content_hash == null or !std.ascii.eqlIgnoreCase(manifest.content_hash.?, hash)) return .content_hash_mismatch;
    }
    return null;
}

const StoreOpen = @FieldType(abi.HostStore_openArgs, "arg1");

fn validateStoreManifest(allocator: std.mem.Allocator, root: *std.Io.Dir, args: StoreOpen) ?abi.HostStore_openErr {
    if (args.tag == .IgnoreManifest) return null;
    const expected = args.payload_require_manifest();
    const bytes = switch (readDirFileWaiting(allocator, root.*, "roc-assets.manifest", MAX_ASSET_MANIFEST_BYTES)) {
        .failed => |err| return switch (err) {
            error.FileNotFound => .manifest_missing,
            else => .manifest_unreadable,
        },
        .bytes => |value| value,
    };
    defer allocator.free(bytes);
    const manifest = parseAssetManifest(bytes) orelse return .manifest_malformed;
    const expected_hash: ?[]const u8 = switch (expected.content.tag) {
        .AnyContent => null,
        .Sha256 => payloadIn(abi.RocStr, &expected.content).asSlice(),
    };
    return matchAssetManifest(manifest, expected.asset_set.asSlice(), expected.schema, expected.content_version, expected_hash);
}

fn reportStoreOpenFailure(err: abi.HostStore_openErr, configured_root: []const u8, opened_root: ?*const std.Io.Dir) void {
    if (opened_root) |root| {
        var resolved: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (root.realPath(mainThreadIo(), &resolved)) |length| {
            std.debug.print("roc-ray: asset store startup validation failed ({s}) at resolved root \"{s}\"\n", .{ storeErrorDescription(err), resolved[0..length] });
            return;
        } else |_| {}
    }
    std.debug.print("roc-ray: asset store startup validation failed ({s}) at configured root \"{s}\"\n", .{ storeErrorDescription(err), configured_root });
}

test "asset store paths are portable and cannot lexically escape their root" {
    try std.testing.expect(isSafeStoreRelativePath("textures/floor.png"));
    try std.testing.expect(!isSafeStoreRelativePath(""));
    try std.testing.expect(!isSafeStoreRelativePath("/etc/passwd"));
    try std.testing.expect(!isSafeStoreRelativePath("textures/../secret.png"));
    try std.testing.expect(!isSafeStoreRelativePath("textures/./floor.png"));
    try std.testing.expect(!isSafeStoreRelativePath("textures//floor.png"));
    try std.testing.expect(!isSafeStoreRelativePath("textures/"));
    try std.testing.expect(!isSafeStoreRelativePath(".."));
    try std.testing.expect(!isSafeStoreRelativePath("textures\\floor.png"));
    try std.testing.expect(!isSafeStoreRelativePath("textures\x00floor.png"));
}

test "a store opens beneath a handle's root and refuses a link on the way" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "installed/assets");
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.writeFile(io, .{ .sub_path = "installed/assets/sentinel", .data = "not from CWD" });
    const root = try tmp.dir.realPathFileAlloc(io, "installed", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var store = try openStoreDirectoryIn(io, root, "assets");
    defer store.close(io);
    const bytes = try confined_path.readFileAlloc(io, store, "sentinel", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("not from CWD", bytes);

    if (builtin.os.tag == .windows) return;
    var installed = try tmp.dir.openDir(io, "installed", .{});
    defer installed.close(io);
    try installed.symLink(io, "../elsewhere", "linked", .{ .is_directory = true });
    try std.testing.expectError(error.PathInvalid, openStoreDirectoryIn(io, root, "linked"));
}

test "a declared directory roots a handle only beneath itself, never through a link" {
    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "declared/levels");
    try tmp.dir.createDirPath(io, "elsewhere");
    var declared_dir = try tmp.dir.openDir(io, "declared", .{});
    defer declared_dir.close(io);
    try declared_dir.symLink(io, "../elsewhere", "out", .{ .is_directory = true });
    const declared = try tmp.dir.realPathFileAlloc(io, "declared", allocator);
    defer allocator.free(declared);

    const previous = active_policy;
    defer active_policy = previous;
    active_policy = .{};
    try active_policy.add(.{ .directory = .{ .path = declared, .mode = .read_write } });

    const Case = struct { path: []const u8, create: bool };
    const resolve = struct {
        fn run(case: Case) RootResolution {
            var request: RootRequest = .{ .kind = .declared, .text = case.path, .create = case.create };
            const covers = active_policy.coveringRoots(case.path, case.create, &request.covers).?;
            request.cover_count = covers.len;
            request.confined = true;
            return resolveRootBlocking(std.testing.allocator, request);
        }
    }.run;

    // A real directory beneath the declaration opens, and a missing one is made there.
    const levels = try std.fs.path.join(allocator, &.{ declared, "levels" });
    defer allocator.free(levels);
    const opened = resolve(.{ .path = levels, .create = false });
    try std.testing.expect(opened == .path);
    allocator.free(opened.path);
    const fresh = try std.fs.path.join(allocator, &.{ declared, "saves/slot1" });
    defer allocator.free(fresh);
    const made = resolve(.{ .path = fresh, .create = true });
    try std.testing.expect(made == .path);
    allocator.free(made.path);

    // The declaration covers "declared/out" by its text, but the link leads
    // outside, so the handle is refused and nothing is made through it.
    const through = try std.fs.path.join(allocator, &.{ declared, "out" });
    defer allocator.free(through);
    try std.testing.expectEqual(RootResolution{ .failed = .path_invalid }, resolve(.{ .path = through, .create = false }));
    const beyond = try std.fs.path.join(allocator, &.{ declared, "out/new" });
    defer allocator.free(beyond);
    try std.testing.expectEqual(RootResolution{ .failed = .path_invalid }, resolve(.{ .path = beyond, .create = true }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "elsewhere/new", .{}));
}

test "asset manifests compare declared identity without walking loose files" {
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const manifest = parseAssetManifest(
        "asset_set = \"screwbot\"\n" ++
            "schema = 1\n" ++
            "content_version = 4\n" ++
            "content_sha256 = \"" ++ hash ++ "\"\n",
    ).?;
    try std.testing.expectEqual(null, matchAssetManifest(manifest, "screwbot", 1, 4, hash));
    try std.testing.expectEqual(null, matchAssetManifest(manifest, "screwbot", 1, 4, null));
    try std.testing.expectEqual(abi.HostStore_openErr.content_hash_mismatch, matchAssetManifest(manifest, "screwbot", 1, 4, "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"));
    try std.testing.expectEqual(abi.HostStore_openErr.schema_mismatch, matchAssetManifest(manifest, "screwbot", 2, 4, hash));
    try std.testing.expect(parseAssetManifest("asset_set = x\nschema = 1\ncontent_version = 4\ncontent_sha256 = invalid\n") == null);
}

test "asset store owns its directory capability through typed ARC" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "asset.txt", .data = "owned by store" });

    const store_dir = try tmp.parent_dir.openDir(std.testing.io, &tmp.sub_path, .{});
    var heap: StoreHeap = .{};
    const payload = heap.insert(0, .{ .root = store_dir }).?;
    const token = payload.*;
    const bytes = switch (readStoreAsset(std.testing.allocator, heap.get(token).?, "asset.txt")) {
        .bytes => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("owned by store", bytes);

    const base: *isize = @ptrFromInt(@intFromPtr(payload) - @sizeOf(isize));
    base.* = 0;
    try std.testing.expectEqual(host_resource.DeallocRoute.deallocated, heap.routeDealloc(base));
    try std.testing.expectEqual(@as(usize, 1), heap.retiredCount());
    try std.testing.expectEqual(@as(usize, 1), heap.drainRetired(1));
    try std.testing.expectEqual(@as(usize, 0), heap.active());
}

/// Store-open arguments for a root named relative to the test's working
/// directory, resolved to the absolute root a `Files.ReadDir` carries.
fn testStoreOpenArgs(host: *RocHost, root: []const u8, manifest: StoreOpen) abi.HostStore_openArgs {
    const cwd = std.process.currentPathAlloc(std.testing.io, std.testing.allocator) catch @panic("test cwd");
    defer std.testing.allocator.free(cwd);
    const absolute = std.fs.path.join(std.testing.allocator, &.{ cwd, root }) catch @panic("test path");
    defer std.testing.allocator.free(absolute);
    return .{
        .arg0 = .{
            .authority = active_io_authority,
            .root = abi.RocStr.fromSlice(absolute, host),
            .prefix = abi.RocStr.empty(),
        },
        .arg1 = manifest,
    };
}

fn testStoreManifest(host: *RocHost, expected_hash: ?[]const u8) StoreOpen {
    const Content = abi.AnyContentOrSha256;
    const content = if (expected_hash) |hash|
        abiUnionPayload(Content, .Sha256, "sha256", abi.RocStr.fromSlice(hash, host))
    else
        abiUnion(Content, .AnyContent);
    return abiUnionPayload(StoreOpen, .RequireManifest, "require_manifest", abi.IgnoreManifestOrRequireManifestRequireManifest{
        .asset_set = abi.RocStr.fromSlice("test-assets", host),
        .content_version = 1,
        .schema = 1,
        .content = content,
    });
}

test "store startup failures close an untransferred root and successful insertion transfers it once" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), store_heap.active());
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    const startup = PhaseScope.enter(.startup);
    defer startup.leave();
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        store_heap.deinitAll();
    }

    const missing = hostedStoreOpenRaw(&roc_host, testStoreOpenArgs(&roc_host, "does-not-exist", abiUnion(StoreOpen, .IgnoreManifest)));
    try std.testing.expectEqual(.Err, missing.tag);
    try std.testing.expectEqual(.root_not_found, missing.payload_err());
    try std.testing.expectEqual(@as(usize, 0), store_heap.active());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "roc-assets.manifest", .data = "not a manifest" });
    var root_path: [256]u8 = undefined;
    const relative_root = try std.fmt.bufPrint(&root_path, testing_tmp_prefix ++ "{s}", .{tmp.sub_path});
    const malformed = hostedStoreOpenRaw(&roc_host, testStoreOpenArgs(&roc_host, relative_root, testStoreManifest(&roc_host, null)));
    try std.testing.expectEqual(abi.HostStore_openResultTag.Err, malformed.tag);
    try std.testing.expectEqual(abi.HostStore_openErr.manifest_malformed, malformed.payload_err());
    // The root was opened to read the manifest, then explicitly closed rather
    // than leaking because this hosted function returns an ABI record.
    try std.testing.expectEqual(@as(usize, 0), store_heap.active());

    const digest_lower = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const digest_upper = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF";
    const exact_manifest = "asset_set=test-assets\nschema=1\ncontent_version=1\ncontent_sha256=" ++ digest_lower;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "roc-assets.manifest", .data = exact_manifest });
    const mismatch = hostedStoreOpenRaw(&roc_host, testStoreOpenArgs(&roc_host, relative_root, testStoreManifest(&roc_host, "0000000000000000000000000000000000000000000000000000000000000000")));
    try std.testing.expectEqual(.Err, mismatch.tag);
    try std.testing.expectEqual(.content_hash_mismatch, mismatch.payload_err());
    try std.testing.expectEqual(@as(usize, 0), store_heap.active());

    const opened = hostedStoreOpenRaw(&roc_host, testStoreOpenArgs(&roc_host, relative_root, testStoreManifest(&roc_host, digest_upper)));
    try std.testing.expectEqual(abi.HostStore_openResultTag.Ok, opened.tag);
    try std.testing.expectEqual(@as(usize, 1), store_heap.active());
    // This is the one transferred reference. Its final release retires, then
    // closes, exactly one directory resource.
    const base: *isize = @ptrFromInt(@intFromPtr(opened.payload_ok()) - @sizeOf(isize));
    base.* = 0;
    try std.testing.expectEqual(host_resource.DeallocRoute.deallocated, store_heap.routeDealloc(base));
    try std.testing.expectEqual(@as(usize, 1), store_heap.retiredCount());
    try std.testing.expectEqual(@as(usize, 1), store_heap.drainRetired(1));
    try std.testing.expectEqual(@as(usize, 0), store_heap.active());

    // A full heap must reject a newly opened root without retaining that extra
    // OS directory handle. The observable heap count stays at capacity.
    var held: [16]*u64 = undefined;
    for (&held) |*slot| {
        const dir = try tmp.parent_dir.openDir(std.testing.io, &tmp.sub_path, .{});
        slot.* = store_heap.insert(0, .{ .root = dir }).?;
    }
    const limited = hostedStoreOpenRaw(&roc_host, testStoreOpenArgs(&roc_host, relative_root, abiUnion(StoreOpen, .IgnoreManifest)));
    try std.testing.expectEqual(abi.HostStore_openResultTag.Err, limited.tag);
    try std.testing.expectEqual(abi.HostStore_openErr.resource_limit, limited.payload_err());
    try std.testing.expectEqual(@as(usize, 16), store_heap.active());
    store_heap.deinitAll();
    try std.testing.expectEqual(@as(usize, 0), store_heap.active());
}

test "opening a store and loading a texture from it wait rather than load" {
    // Both reach the filesystem, so both belong where waiting is defined: a
    // task, where they park it, or `init!`, where they block startup. Called
    // from `update!` they would put a disk read inside the frame, which is the
    // hole this guard closes.
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer {
        last_phase_violation = null;
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        store_heap.deinitAll();
        texture_heap.deinitAll();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "logo.png", .data = "not decoded in headless tests" });
    var root_path: [256]u8 = undefined;
    const relative_root = try std.fmt.bufPrint(&root_path, testing_tmp_prefix ++ "{s}", .{tmp.sub_path});

    {
        const update = PhaseScope.enter(.update);
        defer update.leave();
        last_phase_violation = null;
        _ = hostedStoreOpenRaw(&roc_host, testStoreOpenArgs(&roc_host, relative_root, abiUnion(StoreOpen, .IgnoreManifest)));
        const violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Assets.open!", violation.operation);
        try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .task })));
        try std.testing.expectEqual(Phase.update, violation.actual);
    }

    // A task is the other half of the waiting set, and the one an app reaches
    // for once startup is over: the same call there succeeds.
    const task = PhaseScope.enter(.task);
    defer task.leave();
    last_phase_violation = null;
    const opened = hostedStoreOpenRaw(&roc_host, testStoreOpenArgs(&roc_host, relative_root, abiUnion(StoreOpen, .IgnoreManifest)));
    try std.testing.expectEqual(abi.HostStore_openResultTag.Ok, opened.tag);
    try std.testing.expect(last_phase_violation == null);

    {
        const update = PhaseScope.enter(.update);
        defer update.leave();
        last_phase_violation = null;
        _ = hostedTextureLoadStoreRaw(&roc_host, .{
            .store = allocateTestResourceStub(&roc_host),
            .path = abi.RocStr.fromSlice("logo.png", &roc_host),
        });
        const violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Assets.load_texture!", violation.operation);
        try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .task })));
        try std.testing.expectEqual(Phase.update, violation.actual);
    }

    last_phase_violation = null;
    const loaded = hostedTextureLoadStoreRaw(&roc_host, .{
        .store = opened.payload_ok(),
        .path = abi.RocStr.fromSlice("logo.png", &roc_host),
    });
    try std.testing.expectEqual(abi.HostTexture_load_storeResultTag.Ok, loaded.tag);
    try std.testing.expect(last_phase_violation == null);
    loaded.payload_ok().decref(&roc_host);
}

fn byteListRefcount(list: abi.RocListWith(u8, false)) *isize {
    return @ptrFromInt(@intFromPtr(list.elements_ptr.?) - @sizeOf(isize));
}

test "embedded texture and font bytes are consumed exactly once" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    const startup = PhaseScope.enter(.startup);
    defer startup.leave();
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        texture_heap.deinitAll();
        font_heap.deinitAll();
    }

    const texture_bytes = abi.RocListWith(u8, false).fromSlice("not decoded in headless tests", &roc_host);
    texture_bytes.incref(1); // caller keeps one reference while host consumes one
    const texture_rc = byteListRefcount(texture_bytes);
    try std.testing.expectEqual(@as(isize, 2), texture_rc.*);
    const texture = hostedTextureLoadBytesRaw(&roc_host, .{ .bytes = texture_bytes, .format = .png });
    try std.testing.expectEqual(abi.HostTexture_load_bytesResultTag.Ok, texture.tag);
    try std.testing.expectEqual(@as(isize, 1), texture_rc.*);
    texture.payload_ok().decref(&roc_host);
    texture_bytes.decref(&roc_host);

    const bad_texture_bytes = abi.RocListWith(u8, false).fromSlice("owned backing storage", &roc_host);
    bad_texture_bytes.incref(1);
    const bad_texture_rc = byteListRefcount(bad_texture_bytes);
    var empty_texture_bytes = bad_texture_bytes;
    empty_texture_bytes.length = 0;
    const bad_texture = hostedTextureLoadBytesRaw(&roc_host, .{ .bytes = empty_texture_bytes, .format = .png });
    try std.testing.expectEqual(abi.HostTexture_load_bytesResultTag.Err, bad_texture.tag);
    try std.testing.expectEqual(abi.HostTexture_load_bytesErr.texture_load_failed, bad_texture.payload_err());
    try std.testing.expectEqual(@as(isize, 1), bad_texture_rc.*);
    bad_texture_bytes.decref(&roc_host);

    const font_bytes = abi.RocListWith(u8, false).fromSlice("not decoded in headless tests", &roc_host);
    font_bytes.incref(1);
    const font_rc = byteListRefcount(font_bytes);
    const font = hostedTextLoadFontRaw(&roc_host, .{ .bytes = font_bytes, .format = .ttf, .size = 16, .glyphs = abi.RocStr.empty() });
    try std.testing.expectEqual(abi.HostText_load_fontResultTag.Ok, font.tag);
    try std.testing.expectEqual(@as(isize, 1), font_rc.*);
    font.decref(&roc_host);
    font_bytes.decref(&roc_host);

    const bad_font_bytes = abi.RocListWith(u8, false).fromSlice("invalid size", &roc_host);
    bad_font_bytes.incref(1);
    const bad_font_rc = byteListRefcount(bad_font_bytes);
    const bad_font = hostedTextLoadFontRaw(&roc_host, .{ .bytes = bad_font_bytes, .format = .otf, .size = 0, .glyphs = abi.RocStr.empty() });
    try std.testing.expectEqual(abi.HostText_load_fontResultTag.Err, bad_font.tag);
    try std.testing.expectEqual(abi.HostText_load_fontErr.font_load_failed, bad_font.payload_err());
    try std.testing.expectEqual(@as(isize, 1), bad_font_rc.*);
    bad_font_bytes.decref(&roc_host);
}

/// `Assets.open!`: open the directory a handle names as a store and check its
/// manifest.
///
/// Opening a directory and reading a manifest are both filesystem work, so
/// this waits: it parks a task and blocks `init!`. The validation that follows
/// is pure and runs on the frame thread once the read has come back.
fn hostedStoreOpenRaw(host: *RocHost, request: abi.HostStore_openArgs) abi.HostStore_openResult {
    const Result = abi.HostStore_openResult;
    const Error = abi.HostStore_openErr;
    enforcePhase(.assets_open);
    const effect = EffectScope.begin("Assets.open!", 0);
    defer effect.end();
    const directory = request.arg0;
    const args = request.arg1;
    defer directory.decref(host);
    defer args.decref(host);
    const root_path = directory.root.asSlice();
    const allocator = allocatorFromHost(host);
    var root = switch (openStoreDirectoryWaiting(allocator, root_path, directory.prefix.asSlice())) {
        .failed => |err| {
            const open_error = storeOpenError(err);
            reportStoreOpenFailure(open_error, root_path, null);
            return abiTryErr(Result, open_error);
        },
        .dir => |dir| dir,
    };
    var root_transferred = false;
    defer if (!root_transferred) root.close(mainThreadIo());
    if (validateStoreManifest(allocator, &root, args)) |manifest_error| {
        reportStoreOpenFailure(manifest_error, root_path, &root);
        return abiTryErr(Result, manifest_error);
    }
    const stored = store_heap.insert(0, .{ .root = root }) orelse {
        reportStoreOpenFailure(Error.resource_limit, root_path, &root);
        return abiTryErr(Result, Error.resource_limit);
    };
    root_transferred = true;
    return abiTryOk(Result, stored);
}

const StoreRead = union(enum) { bytes: []u8, path_invalid, not_found, failed };

fn readStoreAsset(allocator: std.mem.Allocator, store: *StoreResource, path: []const u8) StoreRead {
    return readStoreAssetLimited(allocator, store, path, MAX_ASSET_FILE_BYTES);
}

/// Read one file out of a store, at most `limit` bytes. A path that would
/// leave the store, or that meets a link, is `path_invalid`.
fn readStoreAssetLimited(allocator: std.mem.Allocator, store: *StoreResource, path: []const u8, limit: usize) StoreRead {
    if (!isSafeStoreRelativePath(path)) return .path_invalid;
    return switch (readDirFileWaiting(allocator, store.root, path, limit)) {
        .failed => |err| switch (err) {
            error.FileNotFound => .not_found,
            error.PathInvalid => .path_invalid,
            else => .failed,
        },
        .bytes => |bytes| .{ .bytes = bytes },
    };
}

/// `Assets.load_texture!`: read an image out of a store and upload it.
///
/// The read waits -- it parks a task and blocks `init!` -- and the decode and
/// the GPU upload happen on the frame thread afterwards, with the bytes back
/// in hand.
fn hostedTextureLoadStoreRaw(host: *RocHost, args: abi.HostTexture_load_storeArgs) callconv(.c) abi.HostTexture_load_storeResult {
    const Result = abi.HostTexture_load_storeResult;
    const Error = abi.HostTexture_load_storeErr;
    enforcePhase(.assets_load_texture);
    const effect = EffectScope.begin("Assets.load_texture!", 0);
    defer effect.end();
    defer args.path.decref(host);
    defer releaseResourceBox(host, args.store);
    const store = store_heap.get(args.store.*) orelse return abiTryErr(Result, Error.read_failed);
    const allocator = allocatorFromHost(host);
    const source = readStoreAsset(allocator, store, args.path.asSlice());
    const bytes = switch (source) {
        .path_invalid => return abiTryErr(Result, Error.path_invalid),
        .not_found => return abiTryErr(Result, Error.not_found),
        .failed => return abiTryErr(Result, Error.read_failed),
        .bytes => |value| value,
    };
    defer allocator.free(bytes);
    if (headlessMode()) {
        const texture = storeTexture(.{ .headless = .{ .width = @intFromFloat(HEADLESS_RESOURCE_SIZE), .height = @intFromFloat(HEADLESS_RESOURCE_SIZE) } }) orelse
            return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, abi.Texture{ .handle = texture, .height = HEADLESS_RESOURCE_SIZE, .width = HEADLESS_RESOURCE_SIZE });
    }
    const file_type = imageFileTypeFromPath(args.path.asSlice()) orelse return abiTryErr(Result, Error.texture_load_failed);
    const texture = raylib.loadTextureFromMemory(file_type, bytes) orelse return abiTryErr(Result, Error.texture_load_failed);
    const stored = storeTexture(.{ .native = texture }) orelse
        return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, abi.Texture{ .handle = stored, .height = raylib.textureHeight(texture), .width = raylib.textureWidth(texture) });
}

test "only the image formats the bundled raylib decodes are offered" {
    try std.testing.expect(imageFileTypeFromPath("a.png") != null);
    try std.testing.expect(imageFileTypeFromPath("a.JPEG") != null);
    try std.testing.expect(imageFileTypeFromPath("a.qoi") != null);
    try std.testing.expect(imageFileTypeFromPath("a.tga") == null);
    try std.testing.expectEqualStrings(".png", std.mem.span(imageFileType(.png)));
    try std.testing.expectEqualStrings(".jpg", std.mem.span(imageFileType(.jpeg)));
    try std.testing.expectEqualStrings(".bmp", std.mem.span(imageFileType(.bmp)));
    try std.testing.expectEqualStrings(".gif", std.mem.span(imageFileType(.gif)));
    try std.testing.expectEqualStrings(".qoi", std.mem.span(imageFileType(.qoi)));
}

fn imageFileTypeFromPath(path: []const u8) ?[*:0]const u8 {
    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".png")) return imageFileType(.png);
    if (std.ascii.eqlIgnoreCase(extension, ".jpg") or std.ascii.eqlIgnoreCase(extension, ".jpeg")) return imageFileType(.jpeg);
    if (std.ascii.eqlIgnoreCase(extension, ".bmp")) return imageFileType(.bmp);
    if (std.ascii.eqlIgnoreCase(extension, ".gif")) return imageFileType(.gif);
    if (std.ascii.eqlIgnoreCase(extension, ".qoi")) return imageFileType(.qoi);
    return null;
}

fn exportedTextureLoadStoreRaw(args: abi.HostTexture_load_storeArgs) callconv(.c) abi.HostTexture_load_storeResult {
    return hostedTextureLoadStoreRaw(activeHost(), args);
}

fn hostedTextureLoadBytesRaw(host: *RocHost, args: abi.HostTexture_load_bytesArgs) callconv(.c) abi.HostTexture_load_bytesResult {
    const Result = abi.HostTexture_load_bytesResult;
    const Error = abi.HostTexture_load_bytesErr;
    enforcePhase(.assets_decode_texture);
    const effect = EffectScope.begin("Assets.decode_texture!", args.bytes.items().len);
    defer effect.end();
    defer args.bytes.decref(host);
    const bytes = args.bytes.items();
    if (bytes.len == 0) return abiTryErr(Result, Error.texture_load_failed);
    if (headlessMode()) {
        const texture = storeTexture(.{ .headless = .{ .width = @intFromFloat(HEADLESS_RESOURCE_SIZE), .height = @intFromFloat(HEADLESS_RESOURCE_SIZE) } }) orelse
            return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, abi.Texture{ .handle = texture, .height = HEADLESS_RESOURCE_SIZE, .width = HEADLESS_RESOURCE_SIZE });
    }
    const texture = raylib.loadTextureFromMemory(imageFileType(args.format), bytes) orelse return abiTryErr(Result, Error.texture_load_failed);
    const stored = storeTexture(.{ .native = texture }) orelse
        return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, abi.Texture{ .handle = stored, .height = raylib.textureHeight(texture), .width = raylib.textureWidth(texture) });
}

fn exportedTextureLoadBytesRaw(args: abi.HostTexture_load_bytesArgs) callconv(.c) abi.HostTexture_load_bytesResult {
    return hostedTextureLoadBytesRaw(activeHost(), args);
}

fn hostedTextureGenerateColorRaw(args: abi.HostTexture_generate_colorArgs) callconv(.c) abi.HostTexture_generate_colorResult {
    const Result = abi.HostTexture_generate_colorResult;
    const Error = abi.HostTexture_generate_colorErr;
    enforcePhase(.assets_generate_color_texture);
    const effect = EffectScope.begin("Assets.generate_color_texture!", 0);
    defer effect.end();
    if (args.width <= 0 or args.height <= 0) return abiTryErr(Result, Error.texture_generation_failed);
    if (headlessMode()) {
        const texture = storeTexture(.{ .headless = .{ .width = args.width, .height = args.height } }) orelse
            return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, abi.Texture{ .handle = texture, .height = @floatFromInt(args.height), .width = @floatFromInt(args.width) });
    }
    const texture = raylib.generateColorTexture(args.width, args.height, args.color) orelse return abiTryErr(Result, Error.texture_generation_failed);
    const stored = storeTexture(.{ .native = texture }) orelse
        return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, abi.Texture{ .handle = stored, .height = raylib.textureHeight(texture), .width = raylib.textureWidth(texture) });
}

fn hostedTextureGenerateCheckedRaw(args: abi.HostTexture_generate_checkedArgs) callconv(.c) abi.HostTexture_generate_checkedResult {
    const Result = abi.HostTexture_generate_checkedResult;
    const Error = abi.HostTexture_generate_checkedErr;
    enforcePhase(.assets_generate_checked_texture);
    const effect = EffectScope.begin("Assets.generate_checked_texture!", 0);
    defer effect.end();
    if (args.width <= 0 or args.height <= 0 or args.checks_x <= 0 or args.checks_y <= 0) return abiTryErr(Result, Error.texture_generation_failed);
    if (active_headless) {
        const texture = storeTexture(.{ .headless = .{ .width = args.width, .height = args.height } }) orelse
            return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, abi.Texture{ .handle = texture, .height = @floatFromInt(args.height), .width = @floatFromInt(args.width) });
    }
    const texture = raylib.generateCheckedTexture(args) orelse return abiTryErr(Result, Error.texture_generation_failed);
    const stored = storeTexture(.{ .native = texture }) orelse
        return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, abi.Texture{ .handle = stored, .height = raylib.textureHeight(texture), .width = raylib.textureWidth(texture) });
}

fn hostedTextureUpdateRawCode(host: *RocHost, args: abi.HostTexture_updateArgs) u8 {
    enforcePhase(.assets_update_texture);
    var effect = EffectScope.begin("Assets.update_texture!", drawByteCount(abi.ColorRgba, args.pixels.items().len));
    defer effect.end();
    defer args.pixels.decref(host);
    defer args.texture.decref(host);
    const token = args.texture.handle.*;
    if (render_texture_heap.get(token) != null) return TEXTURE_UPDATE_NOT_MUTABLE;
    const resource = texture_heap.get(token) orelse return TEXTURE_UPDATE_NOT_MUTABLE;
    const expected: usize = switch (resource.*) {
        .headless => |texture| texturePixelCount(texture.width, texture.height) orelse return TEXTURE_UPDATE_PIXEL_COUNT,
        .native => |texture| texturePixelCount(texture.width, texture.height) orelse return TEXTURE_UPDATE_PIXEL_COUNT,
    };
    if (args.pixels.len() != expected) return TEXTURE_UPDATE_PIXEL_COUNT;
    effect.setDrawMetrics(@intCast(args.pixels.len()), drawByteCount(abi.ColorRgba, args.pixels.items().len));
    switch (resource.*) {
        .headless => {},
        .native => |texture| if (!builtin.is_test) raylib.updateTexture(texture, args.pixels.items()),
    }
    return TEXTURE_UPDATE_OK;
}

/// Upload one rectangle of a texture.
///
/// The reason this exists rather than being a convenience: without it, changing
/// one pixel of an atlas means re-uploading the atlas. The call carries its
/// complete payload, so a structurally valid upload is performed rather than
/// silently refused for transient host capacity.
fn hostedTextureUpdateRegionRawCode(host: *RocHost, args: abi.HostTexture_update_regionArgs) u8 {
    enforcePhase(.assets_update_texture_region);
    var effect = EffectScope.begin("Assets.update_texture_region!", drawByteCount(abi.ColorRgba, args.pixels.items().len));
    defer effect.end();
    defer args.pixels.decref(host);
    defer args.texture.decref(host);

    if (args.width <= 0 or args.height <= 0 or args.x < 0 or args.y < 0) return TEXTURE_UPDATE_OUT_OF_BOUNDS;

    const token = args.texture.handle.*;
    if (render_texture_heap.get(token) != null) return TEXTURE_UPDATE_NOT_MUTABLE;
    const resource = texture_heap.get(token) orelse return TEXTURE_UPDATE_NOT_MUTABLE;

    const Size = struct { width: i64, height: i64 };
    const size: Size = switch (resource.*) {
        .headless => |texture| .{ .width = texture.width, .height = texture.height },
        .native => |texture| .{ .width = texture.width, .height = texture.height },
    };
    const right = @as(i64, args.x) + @as(i64, args.width);
    const bottom = @as(i64, args.y) + @as(i64, args.height);
    if (right > size.width or bottom > size.height) return TEXTURE_UPDATE_OUT_OF_BOUNDS;

    const covered = texturePixelCount(args.width, args.height) orelse
        return TEXTURE_UPDATE_PIXEL_COUNT;
    if (args.pixels.len() != covered) return TEXTURE_UPDATE_PIXEL_COUNT;
    effect.setDrawMetrics(@intCast(covered), drawByteCount(abi.ColorRgba, args.pixels.items().len));
    switch (resource.*) {
        .headless => {},
        .native => |texture| if (!builtin.is_test) raylib.updateTextureRegion(
            texture,
            .{ .x = args.x, .y = args.y, .width = args.width, .height = args.height },
            args.pixels.items(),
        ),
    }
    return TEXTURE_UPDATE_OK;
}

/// Name a whole-texture upload code in `Assets`' vocabulary.
///
/// A whole-texture upload covers the texture by definition, so its union has
/// no out-of-bounds variant to reach.
fn textureUpdateResult(code: u8) abi.HostTexture_updateResult {
    const Result = abi.HostTexture_updateResult;
    const Union = abi.HostTexture_updateErr;
    return switch (code) {
        TEXTURE_UPDATE_OK => abiTryEmptyOk(Result),
        TEXTURE_UPDATE_NOT_MUTABLE => abiTryErr(Result, Union.not_mutable),
        else => abiTryErr(Result, Union.pixel_count_mismatch),
    };
}

/// Name a region upload code in `Assets`' vocabulary.
fn textureUpdateRegionResult(code: u8) abi.HostTexture_update_regionResult {
    const Result = abi.HostTexture_update_regionResult;
    const Union = abi.HostTexture_update_regionErr;
    return switch (code) {
        TEXTURE_UPDATE_OK => abiTryEmptyOk(Result),
        TEXTURE_UPDATE_NOT_MUTABLE => abiTryErr(Result, Union.not_mutable),
        TEXTURE_UPDATE_OUT_OF_BOUNDS => abiTryErr(Result, Union.region_out_of_bounds),
        else => abiTryErr(Result, Union.pixel_count_mismatch),
    };
}

fn hostedTextureUpdateRaw(host: *RocHost, args: abi.HostTexture_updateArgs) callconv(.c) abi.HostTexture_updateResult {
    return textureUpdateResult(hostedTextureUpdateRawCode(host, args));
}

fn hostedTextureUpdateRegionRaw(host: *RocHost, args: abi.HostTexture_update_regionArgs) callconv(.c) abi.HostTexture_update_regionResult {
    return textureUpdateRegionResult(hostedTextureUpdateRegionRawCode(host, args));
}

fn exportedTextureUpdateRaw(args: abi.HostTexture_updateArgs) callconv(.c) abi.HostTexture_updateResult {
    return hostedTextureUpdateRaw(activeHost(), args);
}

fn exportedTextureUpdateRegionRaw(args: abi.HostTexture_update_regionArgs) callconv(.c) abi.HostTexture_update_regionResult {
    return hostedTextureUpdateRegionRaw(activeHost(), args);
}

fn hostedTextureSetFilterRaw(texture_owner: abi.Texture, filter: raylib.TextureFilter) callconv(.c) void {
    enforcePhase(.assets_set_texture_filter);
    const effect = EffectScope.begin("Assets.set_texture_filter!", 0);
    defer effect.end();
    defer texture_owner.decref(activeHost());
    if (builtin.is_test) return;
    const texture = nativeTextureForToken(texture_owner.handle.*) orelse return;
    raylib.setTextureFilter(texture, filter);
}

fn hostedTextureSetWrapRaw(texture_owner: abi.Texture, wrap: raylib.TextureWrap) callconv(.c) void {
    enforcePhase(.assets_set_texture_wrap);
    const effect = EffectScope.begin("Assets.set_texture_wrap!", 0);
    defer effect.end();
    defer texture_owner.decref(activeHost());
    if (builtin.is_test) return;
    const texture = nativeTextureForToken(texture_owner.handle.*) orelse return;
    raylib.setTextureWrap(texture, wrap);
}

fn storeRenderTexture(resource: RenderTextureResource) ?*u64 {
    return render_texture_heap.insert(0, resource) orelse {
        var rejected = resource;
        destroyRenderTexture(&rejected);
        return null;
    };
}

fn storeShader(resource: ShaderResource) ?*u64 {
    return shader_heap.insert(0, resource) orelse {
        var rejected = resource;
        destroyShader(&rejected);
        return null;
    };
}

fn hostedTextureLoadRenderTargetRaw(args: abi.HostTexture_load_render_targetArgs) callconv(.c) abi.HostTexture_load_render_targetResult {
    const Result = abi.HostTexture_load_render_targetResult;
    const Error = abi.HostTexture_load_render_targetErr;
    enforcePhase(.draw_render_texture_load);
    const effect = EffectScope.begin("Draw.RenderTexture.load!", 0);
    defer effect.end();
    if (args.width <= 0 or args.height <= 0) return abiTryErr(Result, Error.render_texture_load_failed);
    if (headlessMode()) {
        const target = storeRenderTexture(.headless) orelse
            return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, abi.Texture{ .handle = target, .height = @floatFromInt(args.height), .width = @floatFromInt(args.width) });
    }
    const target = raylib.loadRenderTexture(args.width, args.height) orelse
        return abiTryErr(Result, Error.render_texture_load_failed);
    const stored = storeRenderTexture(.{ .native = target }) orelse
        return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, abi.Texture{ .handle = stored, .height = @floatFromInt(args.height), .width = @floatFromInt(args.width) });
}

const ShaderStages = abi.BothOrFragmentOrVertex;

const ShaderStagePair = struct {
    vertex: ?[]const u8 = null,
    fragment: ?[]const u8 = null,

    fn fromAbi(stages: *const ShaderStages) ShaderStagePair {
        return switch (stages.tag) {
            .Fragment => .{ .fragment = payloadIn(abi.RocStr, stages).asSlice() },
            .Vertex => .{ .vertex = payloadIn(abi.RocStr, stages).asSlice() },
            .Both => blk: {
                const pair = payloadIn(abi.BothOrFragmentOrVertexBoth, stages);
                break :blk .{ .vertex = pair.vertex.asSlice(), .fragment = pair.fragment.asSlice() };
            },
        };
    }
};

fn compileShader(allocator: std.mem.Allocator, sources: ShaderStagePair) error{ ShaderLoadFailed, ResourceLimit, OutOfMemory }!*u64 {
    // Only an omitted stage selects the built-in GLSL. A NUL would truncate an authored stage.
    for ([_]?[]const u8{ sources.vertex, sources.fragment }) |source| {
        if (source) |bytes| {
            if (bytes.len == 0 or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.ShaderLoadFailed;
        }
    }
    if (headlessMode()) return storeShader(headlessShaderResource()) orelse error.ResourceLimit;

    var vertex_stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
    var fragment_stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
    var vertex = try OptionalTempCString.init(allocator, &vertex_stack, sources.vertex);
    defer vertex.deinit();
    var fragment = try OptionalTempCString.init(allocator, &fragment_stack, sources.fragment);
    defer fragment.deinit();
    const shader = raylib.loadShaderFromMemory(vertex.ptr(), fragment.ptr()) orelse return error.ShaderLoadFailed;
    return storeShader(nativeShaderResource(shader)) orelse error.ResourceLimit;
}

fn hostedShaderLoadSourceRaw(host: *RocHost, stages: ShaderStages) callconv(.c) abi.HostShader_load_sourceResult {
    const Result = abi.HostShader_load_sourceResult;
    const Error = abi.HostShader_load_sourceErr;
    enforcePhase(.shader_compile);
    defer stages.decref(host);
    const sources = ShaderStagePair.fromAbi(&stages);
    const vertex_size = if (sources.vertex) |bytes| bytes.len else 0;
    const fragment_size = if (sources.fragment) |bytes| bytes.len else 0;
    const effect = EffectScope.begin("Shader.compile!", vertex_size +| fragment_size);
    defer effect.end();
    const shader = compileShader(allocatorFromHost(host), sources) catch |failure| switch (failure) {
        error.ShaderLoadFailed, error.OutOfMemory => return abiTryErr(Result, Error.shader_load_failed),
        error.ResourceLimit => return abiTryErr(Result, Error.resource_limit),
    };
    return abiTryOk(Result, shader);
}

fn exportedShaderLoadSourceRaw(stages: ShaderStages) callconv(.c) abi.HostShader_load_sourceResult {
    return hostedShaderLoadSourceRaw(activeHost(), stages);
}

/// `Shader.load!` reads the selected files and compiles them on the frame thread.
/// Reading parks a task or blocks `init!` until the bytes are ready.
fn hostedShaderLoadStoreRaw(host: *RocHost, args: abi.HostShader_load_storeArgs) callconv(.c) abi.HostShader_load_storeResult {
    const Result = abi.HostShader_load_storeResult;
    const Error = abi.HostShader_load_storeErr;
    enforcePhase(.shader_load);
    const effect = EffectScope.begin("Shader.load!", 0);
    defer effect.end();
    defer args.stages.decref(host);
    defer releaseResourceBox(host, args.store);
    const paths = ShaderStagePair.fromAbi(&args.stages);
    const store = store_heap.get(args.store.*) orelse return abiTryErr(Result, Error.read_failed);
    const allocator = allocatorFromHost(host);

    const vertex_read = if (paths.vertex) |path| readStoreAsset(allocator, store, path) else null;
    const vertex_bytes = if (vertex_read) |result| switch (result) {
        .path_invalid => return abiTryErr(Result, Error.path_invalid),
        .not_found => return abiTryErr(Result, Error.not_found),
        .failed => return abiTryErr(Result, Error.read_failed),
        .bytes => |bytes| bytes,
    } else null;
    defer if (vertex_bytes) |bytes| allocator.free(bytes);

    const fragment_read = if (paths.fragment) |path| readStoreAsset(allocator, store, path) else null;
    const fragment_bytes = if (fragment_read) |result| switch (result) {
        .path_invalid => return abiTryErr(Result, Error.path_invalid),
        .not_found => return abiTryErr(Result, Error.not_found),
        .failed => return abiTryErr(Result, Error.read_failed),
        .bytes => |bytes| bytes,
    } else null;
    defer if (fragment_bytes) |bytes| allocator.free(bytes);

    const shader = compileShader(allocator, .{ .vertex = vertex_bytes, .fragment = fragment_bytes }) catch |failure| switch (failure) {
        error.ShaderLoadFailed => return abiTryErr(Result, Error.shader_load_failed),
        error.OutOfMemory => return abiTryErr(Result, Error.read_failed),
        error.ResourceLimit => return abiTryErr(Result, Error.resource_limit),
    };
    return abiTryOk(Result, shader);
}

fn exportedShaderLoadStoreRaw(args: abi.HostShader_load_storeArgs) callconv(.c) abi.HostShader_load_storeResult {
    return hostedShaderLoadStoreRaw(activeHost(), args);
}

const GL_FLOAT: u32 = 0x1406;
const GL_INT: u32 = 0x1404;
const GL_BOOL: u32 = 0x8B56;
const GL_FLOAT_VEC2: u32 = 0x8B50;
const GL_FLOAT_VEC3: u32 = 0x8B51;
const GL_FLOAT_VEC4: u32 = 0x8B52;
const GL_SAMPLER_2D: u32 = 0x8B5E;

fn shaderKindCode(kind: abi.BoolOrFloatOrIntOrSampler2DOrVec2OrVec3OrVec4) u8 {
    return switch (kind) {
        .float => 0,
        .int => 1,
        .bool => 2,
        .vec2 => 3,
        .vec3 => 4,
        .vec4 => 5,
        .sampler2d => 7,
    };
}

fn shaderKindGlType(kind: abi.BoolOrFloatOrIntOrSampler2DOrVec2OrVec3OrVec4) ?u32 {
    return switch (kind) {
        .float => GL_FLOAT,
        .int => GL_INT,
        .bool => GL_BOOL,
        .vec2 => GL_FLOAT_VEC2,
        .vec3 => GL_FLOAT_VEC3,
        .vec4 => GL_FLOAT_VEC4,
        .sampler2d => GL_SAMPLER_2D,
    };
}

fn shaderBindError(comptime variant: @TypeOf(.enum_literal), comptime field: []const u8, payload: anytype) abi.HostShader_bind_uniformsResult {
    const Result = abi.HostShader_bind_uniformsResult;
    const Union = abi.HostShader_bind_uniformsErr;
    return abiTryErr(Result, abiUnionPayload(Union, variant, field, payload));
}

fn hostedShaderBindUniformsRaw(host: *RocHost, shader_owner: *u64, schema_owner: abi.RocList(abi.HostShader_bind_uniformsArg1)) callconv(.c) abi.HostShader_bind_uniformsResult {
    const Result = abi.HostShader_bind_uniformsResult;
    const Union = abi.HostShader_bind_uniformsErr;
    const operation: PhaseOperation = .shader_bind_uniforms;
    enforcePhase(operation);
    const effect_name = effect_phase.ruleFor(operation).name;
    var payload_bytes: usize = 0;
    for (schema_owner.items()) |entry| payload_bytes +|= entry.name.asSlice().len;
    const effect = EffectScope.begin(effect_name, payload_bytes);
    defer effect.end();
    defer abi.decrefBoxWith(@ptrCast(shader_owner), @alignOf(u64), false, null, host);
    defer abi.decrefListOf__AnonStruct_a3e1a06b0ef2a409(schema_owner, host);

    const resource = shader_heap.get(shader_owner.*) orelse
        return abiTryErr(Result, abiUnion(Union, .ResourceLimit));
    const schema = schema_owner.items();
    if (schema.len > MAX_SHADER_UNIFORMS) return abiTryErr(Result, abiUnion(Union, .ResourceLimit));

    var bindings: [MAX_SHADER_UNIFORMS]ShaderBinding = @splat(.{ .location = 0, .kind = 0 });
    for (schema, 0..) |entry, index| {
        const name_slice = entry.name.asSlice();
        if (name_slice.len == 0) return shaderBindError(.UniformNotFound, "uniform_not_found", @as(u8, @intCast(index)));
        const expected_gl_type = shaderKindGlType(entry.kind) orelse
            return shaderBindError(.UniformTypeMismatch, "uniform_type_mismatch", abi.HostShader_bind_uniformsErrUniformTypeMismatch{
                .actual = 0,
                .array_len = 0,
                .index = @intCast(index),
            });

        bindings[index].kind = shaderKindCode(entry.kind);
        switch (resource.program) {
            .headless => bindings[index].location = @intCast(index),
            .native => |shader| {
                if (builtin.is_test) {
                    bindings[index].location = @intCast(index);
                    continue;
                }
                var name_stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
                var name = makeTempCString(allocatorFromHost(host), &name_stack, name_slice) catch
                    return abiTryErr(Result, abiUnion(Union, .UniformReflectionUnavailable));
                defer name.deinit();
                switch (raylib.reflectShaderUniform(shader, name.ptr)) {
                    .unavailable => return abiTryErr(Result, abiUnion(Union, .UniformReflectionUnavailable)),
                    .missing => return shaderBindError(.UniformNotFound, "uniform_not_found", @as(u8, @intCast(index))),
                    .found => |actual| {
                        if (actual.array_len != 1 or actual.gl_type != expected_gl_type) {
                            return shaderBindError(.UniformTypeMismatch, "uniform_type_mismatch", abi.HostShader_bind_uniformsErrUniformTypeMismatch{
                                .actual = actual.gl_type,
                                .array_len = actual.array_len,
                                .index = @intCast(index),
                            });
                        }
                        bindings[index].location = actual.location;
                    },
                }
            },
        }
    }

    // Schema binding is atomic: no part of the cached layout changes until
    // every name, type, array length, and capacity check has succeeded.
    resource.bindings = bindings;
    resource.binding_count = @intCast(schema.len);
    return abiTryEmptyOk(Result);
}

fn exportedShaderBindUniformsRaw(shader_owner: *u64, schema_owner: abi.RocList(abi.HostShader_bind_uniformsArg1)) callconv(.c) abi.HostShader_bind_uniformsResult {
    return hostedShaderBindUniformsRaw(activeHost(), shader_owner, schema_owner);
}

fn nativeTextureForToken(token: u64) ?raylib.Texture {
    if (texture_heap.get(token)) |resource| {
        return switch (resource.*) {
            .headless => null,
            .native => |texture| texture,
        };
    }
    if (render_texture_heap.get(token)) |resource| {
        return switch (resource.*) {
            .headless => null,
            .native => |target| raylib.renderTextureColor(target),
        };
    }
    return null;
}

const ShaderTexture = union(enum) {
    headless,
    native: raylib.Texture,
};

fn shaderTextureForToken(token: u64) ?ShaderTexture {
    if (texture_heap.get(token)) |resource| {
        return switch (resource.*) {
            .headless => .headless,
            .native => |texture| .{ .native = texture },
        };
    }
    if (render_texture_heap.get(token)) |resource| {
        return switch (resource.*) {
            .headless => .headless,
            .native => |target| .{ .native = raylib.renderTextureColor(target) },
        };
    }
    return null;
}

const PreparedShaderValues = struct {
    textures: [MAX_SHADER_UNIFORMS]raylib.Texture = undefined,
    texture_count: usize = 0,
};

fn shaderFloatValue(value: f32) abi.HostShaderUniformValue {
    return .{ .payload = .{ .float = value }, .tag = .Float };
}

fn shaderIntValue(value: i32) abi.HostShaderUniformValue {
    return .{ .payload = .{ .int = value }, .tag = .Int };
}

fn shaderBoolValue(value: bool) abi.HostShaderUniformValue {
    return .{ .payload = .{ .bool = value }, .tag = .Bool };
}

fn shaderVec2Value(x: f32, y: f32) abi.HostShaderUniformValue {
    return .{ .payload = .{ .vec2 = .{ .x = x, .y = y } }, .tag = .Vec2 };
}

fn shaderVec3Value(x: f32, y: f32, z: f32) abi.HostShaderUniformValue {
    return .{ .payload = .{ .vec3 = .{ .x = x, .y = y, .z = z } }, .tag = .Vec3 };
}

fn shaderVec4Value(x: f32, y: f32, z: f32, w: f32) abi.HostShaderUniformValue {
    return .{ .payload = .{ .vec4 = .{ .x = x, .y = y, .z = z, .w = w } }, .tag = .Vec4 };
}

fn shaderTextureValue(value: abi.Texture) abi.HostShaderUniformValue {
    return .{ .payload = .{ .sampler2d = value }, .tag = .Sampler2D };
}

fn prepareShaderValues(resource: *const ShaderResource, args: *const ShaderLease) ?PreparedShaderValues {
    var prepared = PreparedShaderValues{};
    const values = args.values.items();
    if (values.len != resource.binding_count) return null;
    for (resource.bindings[0..resource.binding_count], 0..) |binding, index| {
        const value = values[index];
        switch (binding.kind) {
            0 => if (value.tag != .Float) return null,
            1 => if (value.tag != .Int) return null,
            2 => if (value.tag != .Bool) return null,
            3 => if (value.tag != .Vec2) return null,
            4 => if (value.tag != .Vec3) return null,
            5 => if (value.tag != .Vec4) return null,
            6 => if (value.tag != .Vec4) return null,
            7 => if (value.tag != .Sampler2D) return null,
            else => return null,
        }
        if (binding.kind != 7) continue;
        const texture = value.payload_sampler2d();
        const resolved = shaderTextureForToken(texture.handle.*) orelse return null;
        switch (resource.program) {
            .headless => {},
            .native => switch (resolved) {
                .headless => return null,
                .native => |native| prepared.textures[index] = native,
            },
        }
        prepared.texture_count += 1;
    }
    return prepared;
}

fn uploadShaderValues(resource: *const ShaderResource, args: *const ShaderLease, prepared: *const PreparedShaderValues) void {
    shader_value_upload_count += 1;
    const shader = switch (resource.program) {
        .headless => return,
        .native => |shader| shader,
    };
    if (builtin.is_test) return;

    const values = args.values.items();
    for (resource.bindings[0..resource.binding_count], 0..) |binding, index| {
        const value = values[index];
        switch (binding.kind) {
            0 => {
                raylib.setShaderFloat(shader, binding.location, value.payload_float());
            },
            1 => {
                raylib.setShaderInt(shader, binding.location, value.payload_int());
            },
            2 => {
                raylib.setShaderInt(shader, binding.location, @intFromBool(value.payload_bool()));
            },
            3 => {
                const vector = value.payload_vec2();
                raylib.setShaderVec2(shader, binding.location, .{ vector.x, vector.y });
            },
            4 => {
                const vector = value.payload_vec3();
                raylib.setShaderVec3(shader, binding.location, .{ vector.x, vector.y, vector.z });
            },
            5 => {
                const vector = value.payload_vec4();
                raylib.setShaderVec4(shader, binding.location, .{ vector.x, vector.y, vector.z, vector.w });
            },
            6 => {
                const color = value.payload_vec4();
                raylib.setShaderVec4(shader, binding.location, .{ color.x, color.y, color.z, color.w });
            },
            7 => {
                raylib.setShaderTexture(shader, binding.location, prepared.textures[index]);
            },
            else => unreachable,
        }
    }
}

/// Name a scope code in `Draw`'s vocabulary.
///
/// Every `with_*!` scope shares one union: the two that cannot report
/// `ScopeUnavailable` simply never reach that arm, and say so where they are
/// used rather than by having a union of their own.
fn drawScopeResult(comptime Result: type, code: u8) Result {
    const Union = @typeInfo(@TypeOf(Result.payload_err)).@"fn".return_type.?;
    return switch (code) {
        SCOPE_OK => abiTryEmptyOk(Result),
        SCOPE_LIMIT => abiTryErr(Result, abiUnion(Union, .scope_limit)),
        else => abiTryErr(Result, abiUnion(Union, .scope_unavailable)),
    };
}

/// The top scissor applies only when it was opened on the current surface.
fn currentSurfaceScissor() ?abi.HostDraw_begin_scissorArgs {
    const base = if (render_texture_lease_count == 0) 0 else render_texture_scissor_bases[render_texture_lease_count - 1];
    return if (scissor_scope_count > base) scissor_scopes[scissor_scope_count - 1] else null;
}

fn hostedDrawBeginRenderTextureRawCode(args: abi.HostDraw_begin_render_textureArgs) u8 {
    enforcePhase(.draw_with_render_texture);
    const effect = EffectScope.begin("Draw.with_render_texture!", 0);
    defer effect.end();
    const host = activeHost();
    const owner = args.handle;
    if (render_texture_lease_count == SCOPE_STACK_LIMIT) {
        releaseResourceBox(host, owner);
        return SCOPE_LIMIT;
    }
    const resource = render_texture_heap.get(owner.*) orelse {
        releaseResourceBox(host, owner);
        return SCOPE_UNAVAILABLE;
    };
    if (!headlessMode() and currentSurfaceScissor() != null) raylib.endScissor();
    switch (resource.*) {
        .headless => headless_render_texture_depth +|= 1,
        .native => |target| if (!builtin.is_test) raylib.beginTextureMode(target),
    }
    render_texture_leases[render_texture_lease_count] = owner;
    render_target_sizes[render_texture_lease_count] = .{ .height = args.height, .width = args.width };
    render_texture_scissor_bases[render_texture_lease_count] = scissor_scope_count;
    render_texture_lease_count += 1;
    return SCOPE_OK;
}

fn hostedDrawBeginRenderTextureRaw(args: abi.HostDraw_begin_render_textureArgs) callconv(.c) abi.HostDraw_begin_render_textureResult {
    return drawScopeResult(abi.HostDraw_begin_render_textureResult, hostedDrawBeginRenderTextureRawCode(args));
}

fn hostedDrawEndRenderTextureRaw() callconv(.c) void {
    enforcePhase(.draw_with_render_texture);
    const effect = EffectScope.begin("Draw.with_render_texture!", 0);
    defer effect.end();
    if (render_texture_lease_count == 0) return;
    std.debug.assert(currentSurfaceScissor() == null);
    if (headlessMode()) headless_render_texture_depth -|= 1 else raylib.endTextureMode();
    render_texture_lease_count -= 1;
    render_texture_scissor_bases[render_texture_lease_count] = 0;
    const owner = render_texture_leases[render_texture_lease_count].?;
    render_texture_leases[render_texture_lease_count] = null;
    render_target_sizes[render_texture_lease_count] = .{ .height = 0, .width = 0 };
    if (!headlessMode() and render_texture_lease_count > 0) {
        const outer = render_texture_leases[render_texture_lease_count - 1].?;
        if (render_texture_heap.get(outer.*)) |resource| raylib.beginTextureMode(resource.native);
    }
    if (!headlessMode()) if (currentSurfaceScissor()) |scissor| {
        raylib.beginScissor(scissor.x, scissor.y, scissor.width, scissor.height);
    };
    releaseResourceBox(activeHost(), owner);
}

/// Report the size of the surface the frame is drawing to right now.
///
/// Inside `Draw.with_render_texture!` that is the innermost open target, so the
/// answer changes on the way in and reverts on the way out; with no target open
/// it is the window's logical drawing size. The window is asked here rather
/// than read off the input, so a `Window.suggest_size` applied during apply
/// phase is visible to the `render!` of the same cycle -- which is what
/// `Window.suggest_size` promises, and what a size carried in the model could not
/// deliver.
fn hostedDrawFrameSizeRaw() callconv(.c) abi.HostDraw_frame_size {
    enforcePhase(.draw_frame_read_size);
    const effect = EffectScope.begin("Draw.Frame.read_size!", 0);
    defer effect.end();
    if (render_texture_lease_count > 0) return render_target_sizes[render_texture_lease_count - 1];
    const window = windowState(false);
    return .{ .height = @floatFromInt(window.size.height), .width = @floatFromInt(window.size.width) };
}

fn hostedDrawBeginShaderRawCode(args: ShaderLease) u8 {
    enforcePhase(.draw_with_shader);
    var effect = EffectScope.begin(
        "Draw.with_shader!",
        args.values.items().len * @sizeOf(abi.HostDraw_begin_shaderArg1),
    );
    defer effect.end();
    const host = activeHost();
    if (shader_lease_count == SCOPE_STACK_LIMIT) {
        args.decref(host);
        return SCOPE_LIMIT;
    }
    const resource = shader_heap.get(args.shader.*) orelse {
        args.decref(host);
        return SCOPE_UNAVAILABLE;
    };
    const prepared = prepareShaderValues(resource, &args) orelse {
        args.decref(host);
        return SCOPE_UNAVAILABLE;
    };
    effect.setDrawMetrics(resource.binding_count, args.values.items().len * @sizeOf(abi.HostDraw_begin_shaderArg1));
    switch (resource.program) {
        .headless => headless_shader_depth +|= 1,
        .native => |shader| if (!builtin.is_test) raylib.beginShaderMode(shader),
    }
    uploadShaderValues(resource, &args, &prepared);
    shader_leases[shader_lease_count] = args;
    shader_lease_count += 1;
    return SCOPE_OK;
}

fn hostedDrawBeginShaderRaw(shader: *u64, values: abi.RocList(abi.HostDraw_begin_shaderArg1)) callconv(.c) abi.HostDraw_begin_shaderResult {
    return drawScopeResult(abi.HostDraw_begin_shaderResult, hostedDrawBeginShaderRawCode(.{ .shader = shader, .values = values }));
}

fn hostedDrawEndShaderRaw() callconv(.c) void {
    enforcePhase(.draw_with_shader);
    const effect = EffectScope.begin("Draw.with_shader!", 0);
    defer effect.end();
    if (shader_lease_count == 0) return;
    if (headlessMode()) headless_shader_depth -|= 1 else raylib.endShaderMode();
    shader_lease_count -= 1;
    const lease = shader_leases[shader_lease_count].?;
    shader_leases[shader_lease_count] = null;
    if (shader_lease_count > 0) {
        const outer = shader_leases[shader_lease_count - 1].?;
        if (shader_heap.get(outer.shader.*)) |resource| {
            const prepared = prepareShaderValues(resource, &outer) orelse unreachable;
            switch (resource.program) {
                .headless => {},
                .native => |shader| if (!builtin.is_test) raylib.beginShaderMode(shader),
            }
            uploadShaderValues(resource, &outer, &prepared);
        }
    }
    lease.decref(activeHost());
}

fn hostedDrawBeginBlendRawCode(args: abi.HostDraw_begin_blendArgs) u8 {
    enforcePhase(.draw_with_blend_mode);
    const effect = EffectScope.begin("Draw.with_blend_mode!", 0);
    defer effect.end();
    if (blend_scope_count == SCOPE_STACK_LIMIT) return SCOPE_LIMIT;
    if (!headlessMode()) raylib.beginBlendMode(args.arg0);
    blend_scopes[blend_scope_count] = args.arg0;
    blend_scope_count += 1;
    return SCOPE_OK;
}

fn hostedDrawBeginBlendRaw(args: abi.HostDraw_begin_blendArgs) callconv(.c) abi.HostDraw_begin_blendResult {
    return drawScopeResult(abi.HostDraw_begin_blendResult, hostedDrawBeginBlendRawCode(args));
}

fn hostedDrawEndBlendRaw() callconv(.c) void {
    enforcePhase(.draw_with_blend_mode);
    const effect = EffectScope.begin("Draw.with_blend_mode!", 0);
    defer effect.end();
    if (blend_scope_count == 0) return;
    if (!headlessMode()) raylib.endBlendMode();
    blend_scope_count -= 1;
    if (!headlessMode() and blend_scope_count > 0) raylib.beginBlendMode(blend_scopes[blend_scope_count - 1]);
}

/// Forward Roc scissor bounds to the raylib backend.
fn hostedDrawBeginScissorRawCode(args: abi.HostDraw_begin_scissorArgs) u8 {
    enforcePhase(.draw_with_scissor);
    const effect = EffectScope.begin("Draw.with_scissor!", 0);
    defer effect.end();
    if (scissor_scope_count == SCOPE_STACK_LIMIT) return SCOPE_LIMIT;
    if (!headlessMode()) raylib.beginScissor(args.x, args.y, args.width, args.height);
    scissor_scopes[scissor_scope_count] = args;
    scissor_scope_count += 1;
    return SCOPE_OK;
}

fn hostedDrawBeginScissorRaw(args: abi.HostDraw_begin_scissorArgs) callconv(.c) abi.HostDraw_begin_scissorResult {
    return drawScopeResult(abi.HostDraw_begin_scissorResult, hostedDrawBeginScissorRawCode(args));
}

/// End the scissor region opened by the Roc renderer.
fn hostedDrawEndScissorRaw() callconv(.c) void {
    enforcePhase(.draw_with_scissor);
    const effect = EffectScope.begin("Draw.with_scissor!", 0);
    defer effect.end();
    if (scissor_scope_count == 0) return;
    std.debug.assert(currentSurfaceScissor() != null);
    if (!headlessMode()) raylib.endScissor();
    scissor_scope_count -= 1;
    if (!headlessMode()) if (currentSurfaceScissor()) |outer| {
        raylib.beginScissor(outer.x, outer.y, outer.width, outer.height);
    };
}

fn hostedDrawBeginCameraCode(args: abi.HostDraw_begin_cameraArgs) u8 {
    enforcePhase(.draw_with_camera);
    const effect = EffectScope.begin("Draw.with_camera!", 0);
    defer effect.end();
    if (camera_scope_count == SCOPE_STACK_LIMIT) return SCOPE_LIMIT;
    if (!headlessMode()) raylib.beginMode2D(args);
    camera_scopes[camera_scope_count] = args;
    camera_scope_count += 1;
    return SCOPE_OK;
}

fn hostedDrawBeginCamera3DCode(args: abi.HostDraw_begin_camera_3dArgs) u8 {
    enforcePhase(.draw_with_camera_3d);
    const effect = EffectScope.begin("Draw.with_camera_3d!", 0);
    defer effect.end();
    if (camera_3d_scope_count == SCOPE_STACK_LIMIT) return SCOPE_LIMIT;
    if (!headlessMode()) raylib.beginMode3D(args);
    camera_3d_scopes[camera_3d_scope_count] = args;
    camera_3d_scope_count += 1;
    return SCOPE_OK;
}

fn hostedDrawBeginCamera3D(args: abi.HostDraw_begin_camera_3dArgs) callconv(.c) abi.HostDraw_begin_camera_3dResult {
    return drawScopeResult(abi.HostDraw_begin_camera_3dResult, hostedDrawBeginCamera3DCode(args));
}

fn hostedDrawBeginCamera(args: abi.HostDraw_begin_cameraArgs) callconv(.c) abi.HostDraw_begin_cameraResult {
    return drawScopeResult(abi.HostDraw_begin_cameraResult, hostedDrawBeginCameraCode(args));
}

fn hostedDrawCircleRaw(args: abi.HostDraw_circleArgs) callconv(.c) void {
    enforcePhase(.draw_circle);
    const effect = EffectScope.begin("Draw.circle!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawCircle(args);
}

fn hostedDrawCircleGradient(args: abi.HostDraw_circle_gradientArgs) callconv(.c) void {
    enforcePhase(.draw_circle_gradient);
    const effect = EffectScope.begin("Draw.circle_gradient!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawCircleGradient(args);
}

fn hostedDrawCircleLinesRaw(args: abi.HostDraw_circle_linesArgs) callconv(.c) void {
    enforcePhase(.draw_circle_lines);
    const effect = EffectScope.begin("Draw.circle_lines!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawCircleLines(args);
}

fn drawProgrammerError(comptime format: []const u8, values: anytype) void {
    std.debug.panic("roc-ray: " ++ format, values);
}

fn validatePoints(points: anytype) error{NonFinitePoint}!void {
    for (points) |point| {
        if (!std.math.isFinite(point.x) or !std.math.isFinite(point.y)) {
            return error.NonFinitePoint;
        }
    }
}

fn validateArc(center: anytype, inner_radius: f32, outer_radius: f32, start_angle: f32, end_angle: f32, segments: i32) error{InvalidArc}!void {
    if (!std.math.isFinite(center.x) or !std.math.isFinite(center.y) or !std.math.isFinite(inner_radius) or !std.math.isFinite(outer_radius) or !std.math.isFinite(start_angle) or !std.math.isFinite(end_angle) or inner_radius < 0 or outer_radius < inner_radius or segments < 3) {
        return error.InvalidArc;
    }
}

test "submitted chart geometry rejects nonfinite points and invalid arcs" {
    const point = abi.MathVec2{ .x = 0, .y = 0 };
    try validatePoints(&[_]abi.MathVec2{});
    try validatePoints(&[_]abi.MathVec2{point});
    try std.testing.expectError(error.NonFinitePoint, validatePoints(&[_]abi.MathVec2{.{ .x = std.math.nan(f32), .y = 0 }}));
    try std.testing.expectError(error.NonFinitePoint, validatePoints(&[_]abi.MathVec2{.{ .x = 0, .y = std.math.inf(f32) }}));
    try validateArc(point, 0, 0, 0, 360, 3);
    try validateArc(point, 2, 4, -90, 90, 16);
    try std.testing.expectError(error.InvalidArc, validateArc(point, -1, 4, 0, 90, 3));
    try std.testing.expectError(error.InvalidArc, validateArc(point, 5, 4, 0, 90, 3));
    try std.testing.expectError(error.InvalidArc, validateArc(point, 0, 4, 0, 90, 2));
    try std.testing.expectError(error.InvalidArc, validateArc(point, 0, std.math.inf(f32), 0, 90, 3));
    try std.testing.expectError(error.InvalidArc, validateArc(point, 0, 4, std.math.nan(f32), 90, 3));
}

fn hostedDrawCircleSectorRaw(args: abi.HostDraw_circle_sectorArgs) callconv(.c) void {
    enforcePhase(.draw_circle_sector);
    const effect = EffectScope.begin("Draw.circle_sector!", 0);
    defer effect.end();
    validateArc(args.center, 0, args.radius, args.start_angle, args.end_angle, args.segments) catch drawProgrammerError("Draw.circle_sector! requires finite coordinates and angles, non-negative ordered radii, and at least three segments", .{});
    if (active_headless) return;
    raylib.drawCircleSector(args);
}

fn hostedDrawCircleSectorLinesRaw(args: abi.HostDraw_circle_sector_linesArgs) callconv(.c) void {
    enforcePhase(.draw_circle_sector);
    const effect = EffectScope.begin("Draw.circle_sector!", 0);
    defer effect.end();
    validateArc(args.center, 0, args.radius, args.start_angle, args.end_angle, args.segments) catch drawProgrammerError("Draw.circle_sector! requires finite coordinates and angles, non-negative ordered radii, and at least three segments", .{});
    if (active_headless) return;
    raylib.drawCircleSectorLines(args);
}

fn hostedDrawEllipseRaw(args: abi.HostDraw_ellipseArgs) callconv(.c) void {
    enforcePhase(.draw_ellipse);
    const effect = EffectScope.begin("Draw.ellipse!", 0);
    defer effect.end();
    if (!std.math.isFinite(args.center.x) or !std.math.isFinite(args.center.y) or !std.math.isFinite(args.radius_x) or !std.math.isFinite(args.radius_y) or args.radius_x < 0 or args.radius_y < 0) drawProgrammerError("Draw.ellipse! requires finite coordinates and non-negative radii", .{});
    if (active_headless) return;
    raylib.drawEllipse(args);
}

fn hostedDrawEllipseLinesRaw(args: abi.HostDraw_ellipse_linesArgs) callconv(.c) void {
    enforcePhase(.draw_ellipse);
    const effect = EffectScope.begin("Draw.ellipse!", 0);
    defer effect.end();
    if (!std.math.isFinite(args.center.x) or !std.math.isFinite(args.center.y) or !std.math.isFinite(args.radius_x) or !std.math.isFinite(args.radius_y) or args.radius_x < 0 or args.radius_y < 0) drawProgrammerError("Draw.ellipse! requires finite coordinates and non-negative radii", .{});
    if (active_headless) return;
    raylib.drawEllipseLines(args);
}

fn hostedDrawRingRaw(args: abi.HostDraw_ringArgs) callconv(.c) void {
    enforcePhase(.draw_ring);
    const effect = EffectScope.begin("Draw.ring!", 0);
    defer effect.end();
    validateArc(args.center, args.inner_radius, args.outer_radius, args.start_angle, args.end_angle, args.segments) catch drawProgrammerError("Draw.ring! requires finite coordinates and angles, non-negative ordered radii, and at least three segments", .{});
    if (active_headless) return;
    raylib.drawRing(args);
}

fn hostedDrawRingLinesRaw(args: abi.HostDraw_ring_linesArgs) callconv(.c) void {
    enforcePhase(.draw_ring);
    const effect = EffectScope.begin("Draw.ring!", 0);
    defer effect.end();
    validateArc(args.center, args.inner_radius, args.outer_radius, args.start_angle, args.end_angle, args.segments) catch drawProgrammerError("Draw.ring! requires finite coordinates and angles, non-negative ordered radii, and at least three segments", .{});
    if (active_headless) return;
    raylib.drawRingLines(args);
}

fn hostedDrawClear(color: Color) callconv(.c) void {
    enforcePhase(.draw_clear);
    const effect = EffectScope.begin("Draw.clear!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.clearBackground(color);
}

fn hostedDrawEndCamera() callconv(.c) void {
    enforcePhase(.draw_with_camera);
    const effect = EffectScope.begin("Draw.with_camera!", 0);
    defer effect.end();
    if (camera_scope_count == 0) return;
    if (!headlessMode()) raylib.endMode2D();
    camera_scope_count -= 1;
    if (!headlessMode() and camera_scope_count > 0) raylib.beginMode2D(camera_scopes[camera_scope_count - 1]);
}

fn hostedDrawEndCamera3D() callconv(.c) void {
    enforcePhase(.draw_with_camera_3d);
    const effect = EffectScope.begin("Draw.with_camera_3d!", 0);
    defer effect.end();
    if (camera_3d_scope_count == 0) return;
    if (!headlessMode()) raylib.endMode3D();
    camera_3d_scope_count -= 1;
    if (!headlessMode() and camera_3d_scope_count > 0) raylib.beginMode3D(camera_3d_scopes[camera_3d_scope_count - 1]);
}

fn hostedDrawFps(args: abi.HostDraw_fpsArgs) callconv(.c) void {
    enforcePhase(.draw_fps);
    const effect = EffectScope.begin("Draw.fps!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawFps(args);
}

fn hostedDrawLineRaw(args: abi.HostDraw_lineArgs) callconv(.c) void {
    enforcePhase(.draw_line);
    const effect = EffectScope.begin("Draw.line!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawLine(args);
}

fn hostedDrawLineStripRaw(host: *RocHost, args: abi.HostDraw_line_stripArgs) callconv(.c) void {
    enforcePhase(.draw_line_strip);
    var effect = EffectScope.begin("Draw.line_strip!", 0);
    effect.setDrawMetrics(@intCast(args.points.len()), drawByteCount(abi.MathVec2, args.points.items().len));
    defer effect.end();
    defer args.decref(host);
    validatePoints(args.points.items()) catch drawProgrammerError("Draw.line_strip! requires finite point coordinates", .{});
    if (active_headless) return;
    raylib.drawLineStrip(args.points.items(), args.thickness, args.color);
}

fn exportedDrawLineStripRaw(args: abi.HostDraw_line_stripArgs) callconv(.c) void {
    hostedDrawLineStripRaw(activeHost(), args);
}

fn hostedDrawPolygonRaw(host: *RocHost, args: abi.HostDraw_polygonArgs) callconv(.c) void {
    enforcePhase(.draw_polygon);
    const effect = EffectScope.begin("Draw.polygon!", 0);
    defer effect.end();
    defer args.points.decref(host);
    if (active_headless) return;
    raylib.drawPolygon(args.points.items(), args.color);
}

fn exportedDrawPolygonRaw(args: abi.HostDraw_polygonArgs) callconv(.c) void {
    hostedDrawPolygonRaw(activeHost(), args);
}

fn hostedDrawPolygonLinesRaw(host: *RocHost, args: abi.HostDraw_polygon_linesArgs) callconv(.c) void {
    enforcePhase(.draw_polygon_lines);
    const effect = EffectScope.begin("Draw.polygon_lines!", 0);
    defer effect.end();
    defer args.points.decref(host);
    if (active_headless) return;
    raylib.drawPolygonLines(args.points.items(), args.thickness, args.color);
}

fn exportedDrawPolygonLinesRaw(args: abi.HostDraw_polygon_linesArgs) callconv(.c) void {
    hostedDrawPolygonLinesRaw(activeHost(), args);
}

fn hostedDrawTrianglesRaw(host: *RocHost, args: abi.HostDraw_trianglesArgs) callconv(.c) void {
    enforcePhase(.draw_triangles);
    var effect = EffectScope.begin("Draw.triangles!", 0);
    effect.setDrawMetrics(@intCast(args.points.len()), drawByteCount(abi.MathVec2, args.points.items().len));
    defer effect.end();
    defer args.decref(host);
    validatePoints(args.points.items()) catch drawProgrammerError("Draw.triangles! requires finite point coordinates", .{});
    if (args.points.len() != 0 and args.points.len() % 3 != 0) drawProgrammerError("Draw.triangles! requires a point count divisible by three", .{});
    if (active_headless) return;
    raylib.drawTriangles(args.points.items(), args.color);
}

fn exportedDrawTrianglesRaw(args: abi.HostDraw_trianglesArgs) callconv(.c) void {
    hostedDrawTrianglesRaw(activeHost(), args);
}

fn hostedDrawTriangleFanRaw(host: *RocHost, args: abi.HostDraw_triangle_fanArgs) callconv(.c) void {
    enforcePhase(.draw_triangle_fan);
    var effect = EffectScope.begin("Draw.triangle_fan!", 0);
    effect.setDrawMetrics(@intCast(args.points.len()), drawByteCount(abi.MathVec2, args.points.items().len));
    defer effect.end();
    defer args.decref(host);
    validatePoints(args.points.items()) catch drawProgrammerError("Draw.triangle_fan! requires finite point coordinates", .{});
    if (active_headless) return;
    raylib.drawTriangleFan(args.points.items(), args.color);
}

fn exportedDrawTriangleFanRaw(args: abi.HostDraw_triangle_fanArgs) callconv(.c) void {
    hostedDrawTriangleFanRaw(activeHost(), args);
}

fn hostedDrawTriangleStripRaw(host: *RocHost, args: abi.HostDraw_triangle_stripArgs) callconv(.c) void {
    enforcePhase(.draw_triangle_strip);
    var effect = EffectScope.begin("Draw.triangle_strip!", 0);
    effect.setDrawMetrics(@intCast(args.points.len()), drawByteCount(abi.MathVec2, args.points.items().len));
    defer effect.end();
    defer args.decref(host);
    validatePoints(args.points.items()) catch drawProgrammerError("Draw.triangle_strip! requires finite point coordinates", .{});
    if (active_headless) return;
    raylib.drawTriangleStrip(args.points.items(), args.color);
}

fn exportedDrawTriangleStripRaw(args: abi.HostDraw_triangle_stripArgs) callconv(.c) void {
    hostedDrawTriangleStripRaw(activeHost(), args);
}

fn hostedDrawRectangleRaw(args: abi.HostDraw_rectangleArgs) callconv(.c) void {
    enforcePhase(.draw_rectangle);
    const effect = EffectScope.begin("Draw.rectangle!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawRectangle(args);
}

fn hostedDrawRectangleLinesRaw(args: abi.HostDraw_rectangle_linesArgs) callconv(.c) void {
    enforcePhase(.draw_rectangle_lines);
    const effect = EffectScope.begin("Draw.rectangle_lines!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawRectangleLines(args);
}

fn hostedDrawRectangleGradientH(args: abi.HostDraw_rectangle_gradient_hArgs) callconv(.c) void {
    enforcePhase(.draw_rectangle_gradient_h);
    const effect = EffectScope.begin("Draw.rectangle_gradient_h!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawRectangleGradientH(args);
}

fn hostedDrawRectangleGradientV(args: abi.HostDraw_rectangle_gradient_vArgs) callconv(.c) void {
    enforcePhase(.draw_rectangle_gradient_v);
    const effect = EffectScope.begin("Draw.rectangle_gradient_v!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawRectangleGradientV(args);
}

fn hostedDrawRoundedRectangleRaw(args: abi.HostDraw_rounded_rectangleArgs) callconv(.c) void {
    enforcePhase(.draw_rounded_rectangle);
    const effect = EffectScope.begin("Draw.rounded_rectangle!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawRoundedRectangle(args);
}

fn hostedDrawRoundedRectangleLinesRaw(args: abi.HostDraw_rounded_rectangle_linesArgs) callconv(.c) void {
    enforcePhase(.draw_rounded_rectangle_lines);
    const effect = EffectScope.begin("Draw.rounded_rectangle_lines!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawRoundedRectangleLines(args);
}

fn hostedDrawTriangleRaw(args: abi.HostDraw_triangleArgs) callconv(.c) void {
    enforcePhase(.draw_triangle);
    const effect = EffectScope.begin("Draw.triangle!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawTriangle(args);
}

fn hostedDrawTriangleLinesRaw(args: abi.HostDraw_triangle_linesArgs) callconv(.c) void {
    enforcePhase(.draw_triangle_lines);
    const effect = EffectScope.begin("Draw.triangle_lines!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.drawTriangleLines(args);
}

fn hostedTextLoadFontRaw(host: *RocHost, args: abi.HostText_load_fontArgs) callconv(.c) abi.HostText_load_fontResult {
    const Result = abi.HostText_load_fontResult;
    const Error = abi.HostText_load_fontErr;
    enforcePhase(.draw_decode_font);
    const effect = EffectScope.begin("Draw.decode_font!", args.bytes.items().len);
    defer effect.end();
    defer args.bytes.decref(host);
    defer args.glyphs.decref(host);
    const bytes = args.bytes.items();
    const file_type = fontFileType(args.format);
    if (bytes.len == 0 or args.size <= 0) return abiTryErr(Result, Error.font_load_failed);
    const allocator = allocatorFromHost(host);
    const codepoints = fontCodepoints(allocator, args.glyphs.asSlice()) catch return abiTryErr(Result, Error.font_load_failed);
    defer allocator.free(codepoints);
    if (headlessMode()) {
        const font = storeFont(.headless) orelse return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, completeFont(host, font));
    }
    const font = raylib.loadFontFromMemory(file_type, bytes, args.size, codepoints) orelse return abiTryErr(Result, Error.font_load_failed);
    const stored = storeFont(.{ .native = font }) orelse return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, completeFont(host, stored));
}

fn exportedTextLoadFontRaw(args: abi.HostText_load_fontArgs) callconv(.c) abi.HostText_load_fontResult {
    return hostedTextLoadFontRaw(activeHost(), args);
}

/// `Draw.load_store_font!`: read a font file out of a store and rasterize it.
///
/// The read waits -- it parks a task and blocks `init!` -- and the rasterizing
/// happens on the frame thread with the bytes back in hand.
fn hostedTextLoadStoreFontRaw(host: *RocHost, args: abi.HostText_load_store_fontArgs) callconv(.c) abi.HostText_load_store_fontResult {
    const Result = abi.HostText_load_store_fontResult;
    const Error = abi.HostText_load_store_fontErr;
    enforcePhase(.draw_load_store_font);
    const effect = EffectScope.begin("Draw.load_store_font!", args.path.asSlice().len);
    defer effect.end();
    defer args.path.decref(host);
    defer args.glyphs.decref(host);
    defer releaseResourceBox(host, args.store);
    if (args.size <= 0) return abiTryErr(Result, Error.font_load_failed);
    const store = store_heap.get(args.store.*) orelse return abiTryErr(Result, Error.read_failed);
    const allocator = allocatorFromHost(host);
    const codepoints = fontCodepoints(allocator, args.glyphs.asSlice()) catch return abiTryErr(Result, Error.font_load_failed);
    defer allocator.free(codepoints);
    const source = readStoreAsset(allocator, store, args.path.asSlice());
    const bytes = switch (source) {
        .path_invalid => return abiTryErr(Result, Error.path_invalid),
        .not_found => return abiTryErr(Result, Error.not_found),
        .failed => return abiTryErr(Result, Error.read_failed),
        .bytes => |value| value,
    };
    defer allocator.free(bytes);
    if (headlessMode()) {
        const font = storeFont(.headless) orelse return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, completeFont(host, font));
    }
    const file_type = fontFileTypeFromPath(args.path.asSlice()) orelse return abiTryErr(Result, Error.font_load_failed);
    const font = raylib.loadFontFromMemory(file_type, bytes, args.size, codepoints) orelse return abiTryErr(Result, Error.font_load_failed);
    const stored = storeFont(.{ .native = font }) orelse return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, completeFont(host, stored));
}

fn fontFileTypeFromPath(path: []const u8) ?[*:0]const u8 {
    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".ttf")) return fontFileType(.ttf);
    if (std.ascii.eqlIgnoreCase(extension, ".otf")) return fontFileType(.otf);
    return null;
}

fn exportedTextLoadStoreFontRaw(args: abi.HostText_load_store_fontArgs) callconv(.c) abi.HostText_load_store_fontResult {
    return hostedTextLoadStoreFontRaw(activeHost(), args);
}

test "the store-backed font and shader loaders wait rather than load" {
    // Both read files out of a store, so both belong where waiting is defined.
    // The rasterizing and the shader compile that follow are frame-thread work
    // on bytes already in hand, which is why only the read moved.
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer {
        last_phase_violation = null;
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        store_heap.deinitAll();
        font_heap.deinitAll();
        shader_heap.deinitAll();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "body.ttf", .data = "not rasterized in headless tests" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blur.fs", .data = "not compiled in headless tests" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blur.vs", .data = "another authored shader stage" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.fs", .data = "" });
    var root_path: [256]u8 = undefined;
    const relative_root = try std.fmt.bufPrint(&root_path, testing_tmp_prefix ++ "{s}", .{tmp.sub_path});

    const startup = PhaseScope.enter(.startup);
    last_phase_violation = null;
    const opened = hostedStoreOpenRaw(&roc_host, testStoreOpenArgs(&roc_host, relative_root, abiUnion(StoreOpen, .IgnoreManifest)));
    try std.testing.expectEqual(abi.HostStore_openResultTag.Ok, opened.tag);
    startup.leave();

    {
        const update = PhaseScope.enter(.update);
        defer update.leave();
        last_phase_violation = null;
        _ = hostedTextLoadStoreFontRaw(&roc_host, .{
            .store = allocateTestResourceStub(&roc_host),
            .path = abi.RocStr.fromSlice("body.ttf", &roc_host),
            .glyphs = abi.RocStr.empty(),
            .size = 16,
        });
        const font_violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Draw.load_store_font!", font_violation.operation);
        try std.testing.expect(font_violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .task })));
        try std.testing.expectEqual(Phase.update, font_violation.actual);

        last_phase_violation = null;
        _ = hostedShaderLoadStoreRaw(&roc_host, .{
            .store = allocateTestResourceStub(&roc_host),
            .stages = abiUnionPayload(ShaderStages, .Fragment, "fragment", abi.RocStr.fromSlice("blur.fs", &roc_host)),
        });
        const shader_violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Shader.load!", shader_violation.operation);
        try std.testing.expect(shader_violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .task })));
        try std.testing.expectEqual(Phase.update, shader_violation.actual);

        last_phase_violation = null;
        const bound = hostedShaderBindUniformsRaw(&roc_host, allocateTestResourceStub(&roc_host), abi.RocList(abi.HostShader_bind_uniformsArg1).empty());
        try std.testing.expectEqual(abi.HostShader_bind_uniformsResultTag.Err, bound.tag);
        try std.testing.expectEqual(abi.HostShader_bind_uniformsErrTag.ResourceLimit, bound.payload_err().tag);
        try std.testing.expect(last_phase_violation == null);
    }

    {
        const render = PhaseScope.enter(.render);
        defer render.leave();
        last_phase_violation = null;
        _ = hostedShaderBindUniformsRaw(&roc_host, allocateTestResourceStub(&roc_host), abi.RocList(abi.HostShader_bind_uniformsArg1).empty());
        const violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Shader.bind_uniforms!", violation.operation);
        try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .update, .task })));
        try std.testing.expectEqual(Phase.render, violation.actual);
    }

    // On a task, where the read parks rather than holding the frame, the same
    // two calls answer with resources.
    const task = PhaseScope.enter(.task);
    defer task.leave();
    last_phase_violation = null;
    const font = hostedTextLoadStoreFontRaw(&roc_host, .{
        .store = retainTestResourceBox(opened.payload_ok()),
        .path = abi.RocStr.fromSlice("body.ttf", &roc_host),
        .glyphs = abi.RocStr.empty(),
        .size = 16,
    });
    try std.testing.expectEqual(abi.HostText_load_store_fontResultTag.Ok, font.tag);
    font.decref(&roc_host);

    const empty_file = hostedShaderLoadStoreRaw(&roc_host, .{
        .store = retainTestResourceBox(opened.payload_ok()),
        .stages = abiUnionPayload(ShaderStages, .Fragment, "fragment", abi.RocStr.fromSlice("empty.fs", &roc_host)),
    });
    try std.testing.expectEqual(abi.HostShader_load_storeResultTag.Err, empty_file.tag);
    try std.testing.expectEqual(abi.HostShader_load_storeErr.shader_load_failed, empty_file.payload_err());

    const shader = hostedShaderLoadStoreRaw(&roc_host, .{
        .store = opened.payload_ok(),
        .stages = abiUnionPayload(ShaderStages, .Both, "both", abi.BothOrFragmentOrVertexBoth{
            .vertex = abi.RocStr.fromSlice("blur.vs", &roc_host),
            .fragment = abi.RocStr.fromSlice("blur.fs", &roc_host),
        }),
    });
    try std.testing.expectEqual(abi.HostShader_load_storeResultTag.Ok, shader.tag);
    releaseResourceBox(&roc_host, shader.payload_ok());

    const invalid_sources = [_]ShaderStages{
        abiUnionPayload(ShaderStages, .Fragment, "fragment", abi.RocStr.empty()),
        abiUnionPayload(ShaderStages, .Vertex, "vertex", abi.RocStr.fromSlice("vertex\x00truncated", &roc_host)),
        abiUnionPayload(ShaderStages, .Both, "both", abi.BothOrFragmentOrVertexBoth{
            .vertex = abi.RocStr.empty(),
            .fragment = abi.RocStr.fromSlice("fragment", &roc_host),
        }),
    };
    for (invalid_sources) |stages| {
        const invalid = hostedShaderLoadSourceRaw(&roc_host, stages);
        try std.testing.expectEqual(abi.HostShader_load_sourceResultTag.Err, invalid.tag);
        try std.testing.expectEqual(abi.HostShader_load_sourceErr.shader_load_failed, invalid.payload_err());
    }

    const vertex_only = hostedShaderLoadSourceRaw(&roc_host, abiUnionPayload(ShaderStages, .Vertex, "vertex", abi.RocStr.fromSlice("non-empty vertex shader", &roc_host)));
    try std.testing.expectEqual(abi.HostShader_load_sourceResultTag.Ok, vertex_only.tag);
    releaseResourceBox(&roc_host, vertex_only.payload_ok());
    try std.testing.expect(last_phase_violation == null);
}

fn fontForHandle(handle: *u64) ?raylib.Font {
    if (headlessMode()) return null;
    if (handle.* == 0) return raylib.defaultFont();
    const resource = font_heap.get(handle.*) orelse return null;
    return switch (resource.*) {
        .headless => null,
        .native => |font| font,
    };
}

fn hostedTextDefaultFontRaw(host: *RocHost) callconv(.c) Font {
    enforcePhase(.draw_read_builtin_font);
    const effect = EffectScope.begin("Draw.read_builtin_font!", 0);
    defer effect.end();
    return completeFont(host, defaultFontHandle());
}

fn exportedTextDefaultFontRaw() callconv(.c) Font {
    return hostedTextDefaultFontRaw(activeHost());
}

fn headlessFontMetrics(host: *RocHost) FontMetrics {
    return .{
        .glyphs = abi.RocListWith(FontMetric, false).fromSlice(&HEADLESS_GLYPHS, host),
        .base_size = HEADLESS_FONT_BASE_SIZE,
        .fallback_index = 0,
        .line_spacing = RAYLIB_DEFAULT_TEXT_LINE_SPACING,
    };
}

fn glyphMetricLessThan(_: void, left: FontMetric, right: FontMetric) bool {
    return left.codepoint < right.codepoint;
}

/// Copy the scalar portion of a raylib font into ordinary Roc memory.
///
/// The source font remains entirely owned by FontHeap. The returned list has
/// primitive elements, so ordinary Roc ARC alone owns and drops this snapshot.
fn snapshotRaylibFontMetrics(host: *RocHost, font: raylib.Font) FontMetrics {
    const count = raylib.fontGlyphCount(font);
    if (count == 0) return headlessFontMetrics(host);

    const glyphs = abi.RocListWith(FontMetric, false).allocate(count, host);
    const elements = glyphs.elements_ptr.?[0..count];
    var fallback_codepoint: u32 = 0;
    for (elements, 0..) |*element, index| {
        const metric = raylib.fontGlyphMetric(font, index);
        element.* = .{
            .advance_x = metric.advance_x,
            .codepoint = metric.codepoint,
            .height = metric.height,
            .offset_x = metric.offset_x,
            .offset_y = metric.offset_y,
            .width = metric.width,
        };
        if (index == 0 or metric.codepoint == '?') fallback_codepoint = metric.codepoint;
    }
    std.sort.pdq(FontMetric, elements, {}, glyphMetricLessThan);
    var fallback_index: u64 = 0;
    for (elements, 0..) |metric, index| {
        if (metric.codepoint == fallback_codepoint) {
            fallback_index = @intCast(index);
            break;
        }
    }
    return .{
        .glyphs = glyphs,
        .base_size = raylib.fontBaseSize(font),
        .fallback_index = fallback_index,
        .line_spacing = RAYLIB_DEFAULT_TEXT_LINE_SPACING,
    };
}

fn completeFont(host: *RocHost, handle: *u64) Font {
    const metrics = if (headlessMode()) headlessFontMetrics(host) else snapshotRaylibFontMetrics(host, fontForHandle(handle).?);
    return .{ .handle = handle, .metrics = metrics };
}

test "complete fonts retain a resource alongside an owned scalar metric snapshot" {
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), font_heap.active());

    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    active_headless = true;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_roc_host = null;
    }

    const source = storeFont(.headless).?;
    const font = completeFont(&roc_host, source);
    const snapshot = font.metrics;

    try std.testing.expectEqual(@as(f32, 2), snapshot.base_size);
    try std.testing.expectEqual(RAYLIB_DEFAULT_TEXT_LINE_SPACING, snapshot.line_spacing);
    try std.testing.expectEqual(@as(u64, 0), snapshot.fallback_index);
    try std.testing.expectEqual(@as(usize, HEADLESS_GLYPHS.len), snapshot.glyphs.len());
    try std.testing.expect(snapshot.glyphs.hasOneRef());

    try std.testing.expectEqual(@as(usize, 1), font_heap.active());
    font.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), font_heap.active());
}

fn hostedTextPrepareRaw(host: *RocHost, args: abi.HostText_prepareArgs) callconv(.c) abi.HostText_prepareResult {
    const Result = abi.HostText_prepareResult;
    const Error = abi.HostText_prepareErr;
    enforcePhase(.text_run_prepare);
    const effect = EffectScope.begin("Text.Run.prepare!", args.text.asSlice().len);
    defer effect.end();
    defer args.text.decref(host);
    prepared_text_prepare_calls += 1;

    const font: ?raylib.Font = if (args.font.* == 0)
        if (headlessMode()) null else raylib.defaultFont()
    else if (font_heap.get(args.font.*)) |font_resource|
        switch (font_resource.*) {
            .headless => null,
            .native => |loaded| loaded,
        }
    else {
        releaseResourceBox(host, args.font);
        return abiTryErr(Result, Error.font_unavailable);
    };

    const text_slice = args.text.asSlice();
    const text_len = std.mem.indexOfScalar(u8, text_slice, 0) orelse text_slice.len;
    const allocator = allocatorFromHost(host);
    const allocation = allocator.alloc(u8, text_len + 1) catch {
        releaseResourceBox(host, args.font);
        return abiTryErr(Result, Error.resource_limit);
    };
    @memcpy(allocation[0..text_len], text_slice[0..text_len]);
    allocation[text_len] = 0;
    const text = allocation[0..text_len :0];
    prepared_text_storage_allocations += 1;

    const measured = if (headlessMode())
        headlessMeasureText(text, args.size, args.spacing)
    else blk: {
        const size = raylib.measureTextZ(text.ptr, font.?, args.size, args.spacing);
        break :blk TextMeasurement{ .height = size.y, .width = size.x };
    };

    const prepared = storePreparedText(.{
        .allocator = allocator,
        .text = text,
        .font = font,
        .font_owner = args.font,
        .size = args.size,
        .spacing = args.spacing,
    }) orelse return abiTryErr(Result, Error.resource_limit);

    return abiTryOk(Result, abi.HostText_prepareOk{ .prepared = prepared, .height = measured.height, .width = measured.width });
}

fn exportedTextPrepareRaw(args: abi.HostText_prepareArgs) callconv(.c) abi.HostText_prepareResult {
    return hostedTextPrepareRaw(activeHost(), args);
}

fn hostedDrawPreparedTextRaw(host: *RocHost, args: abi.HostDraw_prepared_textArgs) callconv(.c) void {
    enforcePhase(.text_prepared_draw);
    const effect = EffectScope.begin("Text.Prepared.draw!", 0);
    defer effect.end();
    defer releaseResourceBox(host, args.prepared);
    const resource = prepared_text_heap.get(args.prepared.*) orelse return;
    prepared_text_draw_calls += 1;
    if (headlessMode()) return;

    raylib.drawTextZ(
        resource.text.ptr,
        resource.font.?,
        .{ .x = args.position.x, .y = args.position.y },
        resource.size,
        resource.spacing,
        args.color,
    );
}

fn exportedDrawPreparedTextRaw(args: abi.HostDraw_prepared_textArgs) callconv(.c) void {
    hostedDrawPreparedTextRaw(activeHost(), args);
}

fn hostedDrawTextRaw(host: *RocHost, args: abi.HostDraw_textArgs) callconv(.c) void {
    enforcePhase(.draw_text);
    const effect = EffectScope.begin("Draw.text!", 0);
    defer effect.end();
    defer args.text.decref(host);
    defer args.font.decref(host);
    if (headlessMode()) return;

    const font = switch (args.font.tag) {
        .BuiltIn => raylib.defaultFont(),
        .Loaded => fontForHandle(args.font.payload_loaded()) orelse return,
    };

    const text_slice = args.text.asSlice();
    var stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
    var text = makeTempCString(allocatorFromHost(host), &stack, text_slice) catch return;
    defer text.deinit();

    raylib.drawTextZ(
        text.ptr,
        font,
        .{ .x = args.position.x, .y = args.position.y },
        args.size,
        args.spacing,
        args.color,
    );
}

fn exportedDrawTextRaw(args: abi.HostDraw_textArgs) callconv(.c) void {
    hostedDrawTextRaw(activeHost(), args);
}

fn hostedDrawTextureRaw(args: abi.HostDraw_textureArgs) callconv(.c) void {
    enforcePhase(.draw_texture);
    const effect = EffectScope.begin("Draw.texture!", 0);
    defer effect.end();
    defer args.texture.decref(activeHost());
    if (headlessMode()) return;
    const texture = nativeTextureForToken(args.texture.handle.*) orelse return;
    raylib.drawTexture(texture, args);
}

/// Draw a whole instance batch for one texture from a single hosted call.
///
/// Invalid or released handles behave exactly as `hostedDrawTextureRaw` does:
/// the batch is dropped silently after its references are released. An empty
/// list never reaches here, because Roc returns before crossing.
fn hostedDrawTextureInstancesRaw(host: *RocHost, args: abi.HostDraw_texture_instancesArgs) callconv(.c) void {
    enforcePhase(.draw_texture_instances);
    var effect = EffectScope.begin("Draw.texture_instances!", 0);
    effect.setDrawMetrics(
        @intCast(args.instances.len()),
        drawByteCount(abi.HostDraw_texture_instancesArg0Instances, args.instances.items().len),
    );
    defer effect.end();
    defer args.decref(host);
    if (headlessMode()) {
        // Headless still resolves the handle so a released texture is rejected
        // the same way it would be with a live GL context.
        if (texture_heap.get(args.texture.handle.*) != null or
            render_texture_heap.get(args.texture.handle.*) != null)
        {
            headless_texture_instance_batches += 1;
            headless_texture_instances += args.instances.len();
        }
        return;
    }
    const texture = nativeTextureForToken(args.texture.handle.*) orelse return;
    raylib.drawTextureInstances(texture, args.instances.items());
}

fn exportedDrawTextureInstancesRaw(args: abi.HostDraw_texture_instancesArgs) callconv(.c) void {
    hostedDrawTextureInstancesRaw(activeHost(), args);
}

fn texturedTriangleIndicesValid(vertex_count: usize, indices: []const u32) bool {
    if (indices.len % 3 != 0) return false;
    for (indices) |index| if (index >= vertex_count) return false;
    return true;
}

test "textured triangle indices require complete in-range triples" {
    try std.testing.expect(texturedTriangleIndicesValid(4, &.{ 0, 1, 2, 0, 2, 3 }));
    try std.testing.expect(!texturedTriangleIndicesValid(4, &.{ 0, 1 }));
    try std.testing.expect(!texturedTriangleIndicesValid(4, &.{ 0, 1, 4 }));
}

fn hostedDrawTexturedTriangles3DRaw(host: *RocHost, args: abi.HostDraw_textured_triangles_3dArgs) callconv(.c) void {
    enforcePhase(.draw_textured_triangles_3d);
    defer args.decref(host);
    const vertices = args.vertices.items();
    const indices = args.indices.items();
    const effect = EffectScope.begin(
        "Draw.textured_triangles_3d!",
        vertices.len *| @sizeOf(@typeInfo(@TypeOf(vertices)).pointer.child) +|
            indices.len *| @sizeOf(@typeInfo(@TypeOf(indices)).pointer.child),
    );
    defer effect.end();
    if (!texturedTriangleIndicesValid(vertices.len, indices)) {
        @panic("roc-ray: Draw.textured_triangles_3d! requires an index count divisible by three and every index in range");
    }
    if (headlessMode()) {
        if (texture_heap.get(args.texture.handle.*) != null or render_texture_heap.get(args.texture.handle.*) != null) {
            headless_textured_triangle_batches += 1;
            headless_textured_triangles += indices.len / 3;
        }
        return;
    }
    const texture = nativeTextureForToken(args.texture.handle.*) orelse return;
    raylib.drawTexturedTriangles3D(texture, vertices, indices);
}

fn exportedDrawTexturedTriangles3DRaw(args: abi.HostDraw_textured_triangles_3dArgs) callconv(.c) void {
    hostedDrawTexturedTriangles3DRaw(activeHost(), args);
}

fn hostedDrawTextureQuadRaw(args: abi.HostDraw_texture_quadArgs) callconv(.c) void {
    enforcePhase(.draw_projective_texture);
    const effect = EffectScope.begin("Draw.projective_texture!", 0);
    defer effect.end();
    defer args.texture.decref(activeHost());
    if (headlessMode()) return;
    const texture = nativeTextureForToken(args.texture.handle.*) orelse return;
    raylib.drawTextureQuad(texture, args);
}

/// Global flag for deferred exit request (exit after current frame completes)
var exit_requested: ?i64 = null;

/// Complete argv as seen by the Roc application. `platform_main` owns the
/// backing allocation and installs it before the configuration callback runs.
/// Host switches have already been removed, but argv[0] is deliberately kept.
var active_app_args: []const [*:0]u8 = &.{};

fn hostedArgs(roc_host: *RocHost) callconv(.c) abi.RocList(abi.RocStr) {
    enforcePhase(.app_io_read_args);
    const effect = EffectScope.begin("App.Io.read_args!", 0);
    defer effect.end();

    const result = abi.RocList(abi.RocStr).allocate(active_app_args.len, roc_host);
    if (result.elements_ptr) |items| {
        for (active_app_args, 0..) |arg, index| {
            const bytes = std.mem.span(arg);
            // Roc `Str` values must be UTF-8. Native argv is not guaranteed to
            // be, so preserve valid input and represent an invalid argument by
            // the standard replacement character rather than constructing an
            // invalid Roc string.
            items[index] = abi.RocStr.fromSlice(
                if (std.unicode.utf8ValidateSlice(bytes)) bytes else "\xEF\xBF\xBD",
                roc_host,
            );
        }
    }
    return result;
}

fn exportedArgs() callconv(.c) abi.RocList(abi.RocStr) {
    return hostedArgs(activeHost());
}

fn hostedAppReadEnvWindows(roc_host: *RocHost, key_arg: abi.RocStr) callconv(.c) AppReadEnvResult {
    enforcePhase(.app_environment_read);
    const effect = EffectScope.begin("App.Environment.read!", key_arg.asSlice().len);
    defer effect.end();
    // Windows doesn't link libc, so env var reading is not yet supported
    defer key_arg.decref(roc_host);
    return abiTryErr(AppReadEnvResult, abi.HostApp_read_envErr.not_found);
}

fn exportedAppReadEnvWindows(key_arg: abi.RocStr) callconv(.c) AppReadEnvResult {
    return hostedAppReadEnvWindows(activeHost(), key_arg);
}

fn hostedAppReadEnvPosix(roc_host: *RocHost, key_arg: abi.RocStr) callconv(.c) AppReadEnvResult {
    enforcePhase(.app_environment_read);
    const effect = EffectScope.begin("App.Environment.read!", key_arg.asSlice().len);
    defer effect.end();
    defer key_arg.decref(roc_host);

    const value = hostGetEnv(key_arg.asSlice()) orelse
        return abiTryErr(AppReadEnvResult, abi.HostApp_read_envErr.not_found);
    return abiTryOk(AppReadEnvResult, abi.RocStr.fromSlice(value, roc_host));
}

test "environment absence initializes the NotFound payload on both host paths" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const phase = PhaseScope.enter(.startup);
    defer phase.leave();
    const previous_environ = host_environ;
    host_environ = &.{};
    defer host_environ = previous_environ;

    // Exercise the Windows fallback even on POSIX CI. This long key also
    // verifies that both outcomes consume the transferred string allocation.
    inline for (.{ hostedAppReadEnvWindows, hostedAppReadEnvPosix }) |read_env| {
        const result = read_env(&roc_host, abi.RocStr.fromSlice("ROC_RAY_ABSENT_ENVIRONMENT_REGRESSION_PROBE", &roc_host));
        try std.testing.expectEqual(.Err, result.tag);
        try std.testing.expectEqual(abi.HostApp_read_envErr.not_found, result.payload_err());
    }
}

fn exportedAppReadEnvPosix(key_arg: abi.RocStr) callconv(.c) AppReadEnvResult {
    return hostedAppReadEnvPosix(activeHost(), key_arg);
}

/// Read one TMX or TSX file out of the store a map is loaded from, on the
/// waiting path.
///
/// The loader calls this once for the map and once more for every external
/// tileset the map references, so a map spread across several files parks the
/// task once per file and parses in between, on the frame thread, with each
/// file's bytes in hand. The loader resolves each reference within the store
/// before asking.
fn readTilemapFileWaiting(context: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) tmx_loader.LoadError![]u8 {
    const store: *StoreResource = @ptrCast(@alignCast(context.?));
    return switch (readStoreAssetLimited(allocator, store, path, tmx_loader.max_file_bytes)) {
        .path_invalid => error.PathInvalid,
        .not_found => error.NotFound,
        .failed => error.ReadFailed,
        .bytes => |bytes| bytes,
    };
}

/// `Tilemap.load_tmx!`: read a Tiled map out of a store and parse it into
/// flat records.
///
/// Every read waits -- parking a task, blocking `init!` -- and the XML parse
/// and the conversion into Roc values run on the frame thread between them.
fn hostedTilemapLoadTmxRaw(roc_host: *RocHost, args: abi.HostTilemap_load_tmxArgs) callconv(.c) TilemapLoadTmxResult {
    enforcePhase(.tilemap_load_tmx);
    const effect = EffectScope.begin("Tilemap.load_tmx!", args.path.asSlice().len);
    defer effect.end();
    defer args.path.decref(roc_host);
    defer releaseResourceBox(roc_host, args.store);

    const path = args.path.asSlice();
    const store = store_heap.get(args.store.*) orelse return abiTryErr(TilemapLoadTmxResult, abi.HostTilemap_load_tmxErr.read_failed);
    const reader = tmx_loader.FileReader{ .context = store, .read = readTilemapFileWaiting };
    var map = tmx_loader.load(allocatorFromHost(roc_host), reader, path) catch |err| {
        return abiTryErr(TilemapLoadTmxResult, tilemapLoadError(err));
    };
    defer map.deinit();

    return abiTryOk(TilemapLoadTmxResult, convertTilemapRawMap(roc_host, map.raw));
}

fn exportedTilemapLoadTmxRaw(args: abi.HostTilemap_load_tmxArgs) callconv(.c) TilemapLoadTmxResult {
    return hostedTilemapLoadTmxRaw(activeHost(), args);
}

const TILED_FLIP_HORIZONTAL = tilemap_batch.flip_horizontal;

fn releaseTilemapDrawArgs(host: *RocHost, args: abi.HostTilemap_drawArgs) void {
    args.gids.decref(host);
    args.layers.decref(host);
    if (args.tilesets.hasOneRef()) {
        for (args.tilesets.allocationItems()) |tileset| tileset.decref(host);
    }
    args.tilesets.decref(host);
}

fn tilemapTextureToken(tileset: abi.HostTilemap_drawArg0Tilesets) u64 {
    return tileset.texture.handle.*;
}

fn submitTilemapQuad(_: void, quad: TilemapQuadProbe) bool {
    if (headlessMode()) {
        if (texture_heap.get(quad.texture_token) == null) return false;
        headless_tilemap_last_quad = quad;
        return true;
    }
    const texture = nativeTextureForToken(quad.texture_token) orelse return false;
    raylib.drawTextureQuad(texture, .{
        .source = quad.source,
        .top_left = quad.top_left,
        .bottom_left = quad.bottom_left,
        .bottom_right = quad.bottom_right,
        .top_right = quad.top_right,
        .q_top_left = 1,
        .q_bottom_left = 1,
        .q_bottom_right = 1,
        .q_top_right = 1,
        .tint = Color{ .r = 255, .g = 255, .b = 255, .a = 255 },
    });
    return true;
}

fn hostedTilemapDrawRaw(host: *RocHost, args: abi.HostTilemap_drawArgs) callconv(.c) void {
    enforcePhase(.tilemap_draw);
    const effect = EffectScope.begin("Tilemap.draw!", 0);
    defer effect.end();
    defer releaseTilemapDrawArgs(host, args);
    if (headlessMode()) headless_tilemap_draw_calls += 1;
    const selection: tilemap_batch.LayerSelection = switch (args.layers_selected.tag) {
        .All => .all,
        .WithRole => .{ .with_role = args.layers_selected.payload_with_role() },
        .Only => .{ .only = args.layers_selected.payload_only() },
    };
    const within: ?tilemap_batch.CellRange = switch (args.within.tag) {
        .EntireMap => null,
        .Cells => args.within.payload_cells(),
    };
    const submitted = tilemap_batch.draw(.{
        .gids = args.gids.items(),
        .layers = args.layers.items(),
        .tilesets = args.tilesets.items(),
        .map_tile_height = args.map_tile_height,
        .map_tile_width = args.map_tile_width,
        .origin_x = args.origin_x,
        .origin_y = args.origin_y,
        .selection = selection,
        .within = within,
    }, {}, submitTilemapQuad, tilemapTextureToken);
    if (headlessMode()) headless_tilemap_tiles += submitted;
}

fn exportedTilemapDrawRaw(args: abi.HostTilemap_drawArgs) callconv(.c) void {
    hostedTilemapDrawRaw(activeHost(), args);
}

fn hostedExit(code: i64) callconv(.c) void {
    enforcePhase(.app_io_exit);
    const effect = EffectScope.begin("App.Io.exit!", 0);
    defer effect.end();
    exit_requested = code;
}

/// Suggest a new logical window size.
///
/// Native window managers may adjust or ignore the hint. A later input's
/// window snapshot, and the active frame size during presentation, report the
/// geometry the backend actually established. The headless semantic backend
/// honors the hint deterministically.
fn hostedSuggestWindowSize(args: abi.HostWindow_suggest_sizeArgs) callconv(.c) NotSupportedResult {
    enforcePhase(.window_suggest_size);
    const effect = EffectScope.begin("Window.suggest_size!", 0);
    defer effect.end();
    // `headlessMode()` rather than `active_headless`: it folds to true at
    // comptime under `zig test`, which keeps the raylib call out of the test
    // binary's link so the phase guard here is testable at all.
    if (headlessMode()) {
        headless_screen_width = args.width;
        headless_screen_height = args.height;
    } else {
        raylib.suggestWindowSize(args.width, args.height);
    }
    return .ok;
}

fn hostedSetTargetFps(pacing: abi.CappedOrUncapped) callconv(.c) NotSupportedResult {
    enforcePhase(.window_set_target_fps);
    var effect = EffectScope.begin("Window.set_target_fps!", 0);
    defer effect.end();
    if (headlessMode()) {
        effect.setOutcome(.refused);
        return .err;
    }
    raylib.setTargetFps(switch (pacing.tag) {
        .Capped => pacing.payload_capped(),
        .Uncapped => 0,
    });
    return .ok;
}

const MinimumDimension = @FieldType(abi.HostWindow_suggest_min_sizeArgs, "width");

fn nativeMinimumDimension(dimension: MinimumDimension) c_int {
    return switch (dimension.tag) {
        .AtLeast => dimension.payload_at_least(),
        .Unconstrained => 0, // raylib leaves this axis unconstrained
    };
}

fn hostedSuggestWindowMinSize(args: abi.HostWindow_suggest_min_sizeArgs) callconv(.c) NotSupportedResult {
    enforcePhase(.window_suggest_min_size);
    var effect = EffectScope.begin("Window.suggest_min_size!", 0);
    defer effect.end();
    if (headlessMode()) {
        effect.setOutcome(.refused);
        return .err;
    }
    raylib.suggestWindowMinSize(nativeMinimumDimension(args.width), nativeMinimumDimension(args.height));
    return .ok;
}

/// `Window.suggest_position!`: move the window's top-left corner.
///
/// Nothing is validated here. Every position is meaningful to some multi-monitor
/// desktop -- negative coordinates are ordinary on a display left of the primary
/// one -- and the window manager is the only thing that knows which are not.
fn hostedSuggestWindowPosition(args: abi.HostWindow_suggest_positionArgs) callconv(.c) void {
    enforcePhase(.window_suggest_position);
    const effect = EffectScope.begin("Window.suggest_position!", 0);
    defer effect.end();
    if (headlessMode()) return;
    raylib.suggestWindowPosition(args.x, args.y);
}

/// Pass a still-present monitor index to the window manager.
fn hostedSuggestWindowMonitor(monitor: i32) callconv(.c) abi.HostWindow_suggest_monitorResult {
    enforcePhase(.window_suggest_monitor);
    var effect = EffectScope.begin("Window.suggest_monitor!", 0);
    defer effect.end();
    if (headlessMode()) {
        effect.setOutcome(.refused);
        return .{ .tag = .Err, .payload = .{ .err = .not_supported } };
    }
    if (monitor < 0 or monitor >= raylib.getMonitorCount()) {
        effect.setOutcome(.refused);
        return .{ .tag = .Err, .payload = .{ .err = .monitor_unavailable } };
    }
    raylib.suggestWindowMonitor(monitor);
    return .{ .tag = .Ok, .payload = .{ .ok = .{} } };
}

/// A scale factor the app can safely divide by.
///
/// The windowing backend answers `0` for a window it has not finished creating,
/// and a fresh window on a display that has just been unplugged can answer with
/// a non-finite factor. Both would silently corrupt every size derived from
/// them, so they become `1`, the scale of an ordinary display.
fn usableScaleFactor(value: f32) f32 {
    if (!std.math.isFinite(value) or value <= 0) return DEFAULT_WINDOW_SCALE;
    return value;
}

/// A monitor coordinate as an integer, saturating rather than trapping.
///
/// The backend states monitor positions as floats even though they are whole
/// virtual-desktop pixels. A direct conversion is undefined for a value outside
/// `i32`, and the host must not be the thing that stops working because a
/// display driver answered strangely. The comparison widens to `f64` because
/// `i32`'s bounds are exactly representable there and not in `f32`.
fn monitorCoordinate(value: f32) i32 {
    if (std.math.isNan(value)) return 0;
    const widened: f64 = value;
    if (widened <= @as(f64, std.math.minInt(i32))) return std.math.minInt(i32);
    if (widened >= @as(f64, std.math.maxInt(i32))) return std.math.maxInt(i32);
    return @intFromFloat(widened);
}

/// `Window.read_scale!`: how many framebuffer pixels one logical unit is.
///
/// The backend already holds both factors, so this copies two floats and
/// allocates nothing -- which is why it is legal during `render!` too, where a
/// shader or a capture wants the pixel resolution of the surface it is on.
fn hostedWindowScaleDpi() callconv(.c) abi.HostWindow_scale_dpiRetRecord {
    enforcePhase(.window_read_scale);
    const effect = EffectScope.begin("Window.read_scale!", 0);
    defer effect.end();
    if (headlessMode()) return .{ .x = DEFAULT_WINDOW_SCALE, .y = DEFAULT_WINDOW_SCALE };
    const scale = raylib.getWindowScaleDpi();
    return .{ .x = usableScaleFactor(scale.x), .y = usableScaleFactor(scale.y) };
}

/// The one virtual monitor a headless run reports.
///
/// Sized from the configured window, so `--host-headless` output stays a
/// function of the app's own configuration rather than of the CI machine.
fn headlessMonitor(roc_host: *RocHost) abi.HostWindow_monitors {
    return .{
        .index = 0,
        .name = abi.RocStr.fromSlice(HEADLESS_MONITOR_NAME, roc_host),
        .width = headless_screen_width,
        .height = headless_screen_height,
        .x = 0,
        .y = 0,
        .refresh_hz = HEADLESS_MONITOR_REFRESH_HZ,
    };
}

/// One monitor as the windowing backend currently describes it.
///
/// The name pointer belongs to the backend: it is null for an index the backend
/// does not know, must never be freed, and is invalidated by the next backend
/// call -- so it is copied into a Roc `Str` here. Native monitor names are not
/// guaranteed to be UTF-8, and a Roc `Str` must be, so an invalid one becomes
/// the replacement character rather than an invalid string, exactly as argv
/// does.
fn nativeMonitor(roc_host: *RocHost, index: i32) abi.HostWindow_monitors {
    const monitor = nonNegativeCInt(index);
    const position = raylib.getMonitorPosition(monitor);
    const name = if (raylib.getMonitorName(monitor)) |pointer| std.mem.span(pointer) else "";
    return .{
        .index = index,
        .name = abi.RocStr.fromSlice(
            if (std.unicode.utf8ValidateSlice(name)) name else "\xEF\xBF\xBD",
            roc_host,
        ),
        .width = @intCast(raylib.getMonitorWidth(monitor)),
        .height = @intCast(raylib.getMonitorHeight(monitor)),
        .x = monitorCoordinate(position.x),
        .y = monitorCoordinate(position.y),
        .refresh_hz = @intCast(raylib.getMonitorRefreshRate(monitor)),
    };
}

/// `Window.list_monitors!`: every display the windowing backend can see.
///
/// The bound is the operating system's own monitor count: the backend is asked
/// how many there are, exactly that many entries are built, and the host retains
/// none of them -- the list belongs to Roc as soon as it is returned. Reading
/// them copies a name per monitor, so this is an ordinary state-changing-phase
/// effect rather than a `render!` query.
fn hostedMonitors(roc_host: *RocHost) callconv(.c) abi.RocList(abi.HostWindow_monitors) {
    enforcePhase(.window_list_monitors);
    const effect = EffectScope.begin("Window.list_monitors!", 0);
    defer effect.end();

    const count: usize = if (headlessMode()) 1 else @intCast(@max(raylib.getMonitorCount(), 0));
    if (count == 0) return abi.RocList(abi.HostWindow_monitors).empty();

    const list = abi.RocList(abi.HostWindow_monitors).allocate(count, roc_host);
    if (list.elements_ptr) |entries| {
        for (entries[0..count], 0..) |*entry, index| {
            entry.* = if (headlessMode())
                headlessMonitor(roc_host)
            else
                nativeMonitor(roc_host, @intCast(index));
        }
    }
    return list;
}

fn exportedMonitors() callconv(.c) abi.RocList(abi.HostWindow_monitors) {
    return hostedMonitors(activeHost());
}

fn hostedSetExitKey(setting: abi.ExitKeyOrNoExitKey) callconv(.c) void {
    enforcePhase(.keys_set_exit_key);
    const effect = EffectScope.begin("Keys.set_exit_key!", 0);
    defer effect.end();
    const key_code = raylibExitKey(setting);
    active_exit_key = key_code;
    if (headlessMode()) return;
    raylib.setExitKey(key_code);
}

/// The key that ends the app, as `App.Config.exit_key` and
/// `Keys.set_exit_key!` last set it; `0` (raylib's `KEY_NULL`) is none.
var active_exit_key: c_int = 0;

/// Whether this cycle's keyboard pressed the exit key, from a source raylib
/// does not watch.
///
/// raylib ends the loop itself for a hardware press, inside its own key
/// callback, before the cycle that would have delivered it. A scripted
/// keyboard -- `--host-keys`, or `Keys.set_source!` -- never reaches that
/// callback, and a headless run has no raylib window at all, so the host
/// honours the exit key for them here, at the same point: after the
/// keyboard is derived and before `update!` sees the press. The exit key
/// always ends the app directly, whatever `close_request` says.
fn exitKeyPressedBy(source: raylib.InputSource) bool {
    if (source != .virtual) return false;
    if (active_exit_key <= 0 or active_exit_key >= ffi.KEY_COUNT) return false;
    return raylib.getKeyState()[@intCast(active_exit_key)] & ffi.INPUT_PRESSED != 0;
}

test "a scripted exit key ends the app; a hardware one is raylib's to end" {
    defer resetVirtualInput();
    const previous = active_exit_key;
    defer active_exit_key = previous;
    active_exit_key = 256;

    applyVirtualKeys(true, &.{});
    raylib.recordVirtualKeyEdge(256, .press);
    raylib.recordVirtualKeyEdge(256, .release);
    raylib.updateKeyboardStateFrom(&virtual_key_down);
    try std.testing.expect(exitKeyPressedBy(.virtual));
    // raylib's own callback already ended the loop for a hardware press.
    try std.testing.expect(!exitKeyPressedBy(.hardware));

    // `NoExitKey` is no key at all.
    active_exit_key = 0;
    try std.testing.expect(!exitKeyPressedBy(.virtual));

    // Another key is not the exit key.
    active_exit_key = 'Q';
    try std.testing.expect(!exitKeyPressedBy(.virtual));
}

/// Copy a path into fixed host storage, returning false if it does not fit.
///
/// Capture paths outlive the Roc string they arrive in, so they cannot be
/// borrowed. `capture.validateRelativePath` has already bounded the length.
fn storeCapturePath(destination: []u8, length: *usize, path: []const u8) bool {
    if (path.len > destination.len) return false;
    @memcpy(destination[0..path.len], path);
    length.* = path.len;
    return true;
}

fn captureOutputDir() []const u8 {
    return capture_output_dir[0..capture_output_dir_len];
}

/// Resolve a validated request path under the output directory and create its
/// parent directories, so an app can record into `frames/run/` without first
/// having to make the directory itself.
fn prepareCapturePath(buffer: []u8, path: []const u8) ?[]const u8 {
    return confineCapturePath(buffer, path);
}

/// Join a validated capture path under the output directory and make sure it
/// stays there on disk.
///
/// Captures need no permission because they are confined: the output
/// directory was checked lexically at startup and the request path when it
/// arrived, and here every directory on the way is walked from the working
/// directory without following a link -- and created if it is missing -- and
/// an existing link at the name is refused. Returns the clean relative path,
/// `.` components dropped, in `buffer`.
fn confineCapturePath(buffer: []u8, path: []const u8) ?[]const u8 {
    var joined_storage: [capture.path_capacity]u8 = undefined;
    const joined = capture.joinOutputPath(&joined_storage, captureOutputDir(), path) orelse return null;
    var len: usize = 0;
    var parts = std.mem.tokenizeAny(u8, joined, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const separator: usize = if (len == 0) 0 else 1;
        if (len + separator + part.len > buffer.len) return null;
        if (separator == 1) buffer[len] = '/';
        len += separator;
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
    }
    const clean = buffer[0..len];
    const io = mainThreadIo();
    const parent = confined_path.openParent(io, std.Io.Dir.cwd(), clean, true) catch return null;
    defer parent.dir.close(io);
    if (parent.dir.statFile(io, parent.name, .{ .follow_symlinks = false })) |existing| {
        if (existing.kind == .sym_link) return null;
    } else |_| {}
    return clean;
}

/// Write one captured image to a validated path, returning a capture error code.
///
/// `bytes_out`, when given, receives the size of the file that was written --
/// the encoded size, not the pixel count, since that is what `Capture.Writer.stop!`
/// reports as the recording's size on disk.
fn writeCaptureImage(image: raylib.CaptureImage, path: []const u8, bytes_out: ?*u64) u8 {
    var path_storage: [capture.path_capacity]u8 = undefined;
    const resolved = prepareCapturePath(&path_storage, path) orelse return capture.err_write_failed;

    var c_stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
    const allocator = allocatorFromHost(activeHost());
    var c_path = makeTempCString(allocator, &c_stack, resolved) catch return capture.err_out_of_memory;
    defer c_path.deinit();

    if (!image.exportPng(c_path.ptr)) return capture.err_write_failed;

    if (bytes_out) |out| {
        const stat = std.Io.Dir.cwd().statFile(mainThreadIo(), resolved, .{}) catch {
            // The file is written; only its size is unknown.
            return capture.err_none;
        };
        out.* = stat.size;
    }
    return capture.err_none;
}

/// Build the numbered filename for one frame of a PNG-sequence recording.
///
/// `demo.png` yields `demo_00000.png`, keeping frames in lexicographic order
/// so any external encoder picks them up in the right sequence.
fn framePathForIndex(buffer: []u8, path: []const u8, index: u64) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.');
    const stem = if (dot) |at| path[0..at] else path;
    const extension = if (dot) |at| path[at..] else ".png";
    return std.fmt.bufPrint(buffer, "{s}_{d:0>5}{s}", .{ stem, index, extension }) catch null;
}

/// `Capture.Writer.start!`: begin a recording.
///
/// Refusals are latched in the session for the next `input.capture`. The return
/// code preserves the hosted ABI and supports direct tests.
fn hostedCaptureStartRecordingCode(roc_host: *RocHost, args: abi.HostCapture_start_recordingArg1) u8 {
    enforcePhase(.capture_writer_start);
    var effect = EffectScope.begin("Capture.Writer.start!", 0);
    defer effect.end();
    defer args.path.decref(roc_host);
    const result = startCaptureRecording(.{
        .path = args.path.asSlice(),
        .format = switch (args.format) {
            .png => capture.format_png,
            .gif => capture.format_gif,
            .web_m => capture.format_webm,
        },
        .fps = args.fps,
        .max_frames = switch (args.limit.tag) {
            .Frames => args.limit.payload_frames(),
            .UntilStopped => null,
        },
        .scale_numerator = args.scale_numerator,
        .scale_denominator = args.scale_denominator,
        .every_nth = args.every_nth,
        .timing = switch (args.timing) {
            .fixed_step => capture.timing_fixed_step,
            .real_time => capture.timing_real_time,
        },
        .cursor = switch (args.cursor) {
            .draw_cursor => capture.cursor_draw,
            .no_cursor => capture.cursor_none,
        },
        .quality = switch (args.quality) {
            .fast => .fast,
            .balanced => .balanced,
            .best => .best,
        },
    });
    if (result != capture.err_none) {
        effect.setOutcome(.refused);
        capture_session.refuse(result);
    }
    return result;
}

fn exportedCaptureStartRecording(args: abi.HostCapture_start_recordingArg1) callconv(.c) abi.HostCapture_start_recordingResult {
    return hostedCaptureStartRecording(activeHost(), args);
}

/// Validate a recording request and arm the session.
///
/// Called only through the authorized capture effect; a configuration is a
/// description and does not start recording by itself.
fn startCaptureRecording(request: capture.Request) u8 {
    // A recording that failed mid-run leaves its session latched and its sink
    // open, and retrying after observing `Failed` is the natural thing for an
    // app to do. Finalize the wreckage first: without this the old encoder's
    // file handle leaks, its partial file never gets a trailer, and starting a
    // different format would leave two sinks open with only the first ever
    // closed. An *active* recording is still refused by `Session.start`.
    if (capture_session.status == .failed) {
        _ = capture_session.stop();
        _ = closeCaptureSink(true);
    }

    const width: u32 = @intCast(@max(currentRenderWidth(), 1));
    const height: u32 = @intCast(@max(currentRenderHeight(), 1));

    const result = capture_session.start(request, width, height);
    if (result != capture.err_none) return result;

    // A new recording gets a fresh attempt at the GPU path: the previous
    // failure may have been about sizes this one does not ask for.
    capture_downscale_unavailable = false;

    if (!storeCapturePath(&capture_recording_path, &capture_recording_path_len, request.path)) {
        capture_session.abandon();
        return capture.err_path_invalid;
    }
    capture_recording_bytes = 0;

    // No image or video container is opened for a zero-frame recording.
    if (capture_session.reachedFrameCap()) {
        _ = capture_session.stop();
        return capture.err_none;
    }

    // A format that writes one container for the whole recording opens it now,
    // so a bad path or an unwritable directory is reported by `start!` rather
    // than surfacing frames later as a latched failure.
    if (!headlessMode()) {
        const opened = switch (capture_session.format) {
            capture.format_gif => openCaptureGif(),
            capture.format_webm => openCaptureWebm(),
            else => capture.err_none,
        };
        if (opened != capture.err_none) {
            capture_session.abandon();
            return opened;
        }
    }
    return capture.err_none;
}

/// Open the GIF container for the active recording.
fn openCaptureGif() u8 {
    var path_storage: [capture.path_capacity]u8 = undefined;
    const resolved = prepareCapturePath(
        &path_storage,
        capture_recording_path[0..capture_recording_path_len],
    ) orelse return capture.err_write_failed;

    gif_encoder.open(
        mainThreadIo(),
        &capture_gif,
        resolved,
        capture_session.width,
        capture_session.height,
        capture_session.fps,
        capture_session.quality,
    ) catch |err| return captureErrorCode(err);

    capture_gif_open = true;
    return capture.err_none;
}

/// Open the WebM container and VP8 encoder for the active recording.
fn openCaptureWebm() u8 {
    var path_storage: [capture.path_capacity]u8 = undefined;
    const resolved = prepareCapturePath(
        &path_storage,
        capture_recording_path[0..capture_recording_path_len],
    ) orelse return capture.err_write_failed;

    capture_vp8.open(
        mainThreadIo(),
        &capture_webm,
        resolved,
        capture_session.width,
        capture_session.height,
        capture_session.fps,
    ) catch |err| return vp8ErrorCode(err);

    capture_webm_open = true;
    return capture.err_none;
}

/// Map a VP8 encoder error onto the code Roc observes.
fn vp8ErrorCode(err: capture_vp8.Error) u8 {
    return switch (err) {
        capture_vp8.Error.WriteFailed => capture.err_write_failed,
        capture_vp8.Error.OutOfMemory => capture.err_out_of_memory,
        capture_vp8.Error.EncodeFailed => capture.err_encode_failed,
        // The previous encoder was never closed, so from the app's side a
        // recording is still in progress.
        capture_vp8.Error.AlreadyOpen => capture.err_already_recording,
    };
}

/// Map an encoder error onto the code Roc observes.
fn captureErrorCode(err: gif_encoder.Error) u8 {
    return switch (err) {
        gif_encoder.Error.WriteFailed => capture.err_write_failed,
        gif_encoder.Error.OutOfMemory => capture.err_out_of_memory,
        gif_encoder.Error.EncodeFailed => capture.err_encode_failed,
    };
}

/// Close the active recording's container, if it has one.
///
/// `finished` finalizes the file; otherwise it is abandoned mid-stream, which
/// still leaves the frames written so far readable by most decoders.
/// Close every open sink, reporting the first failure.
///
/// Both are checked rather than returning after the first: only one should ever
/// be open, but if that invariant were ever broken the other would otherwise be
/// left holding an unfinalized file and a live descriptor.
///
/// This is also where the GPU downscale targets go. Every way a recording can
/// end -- `Capture.Writer.stop!`, the frame cap, a failed session being restarted, and
/// shutdown -- funnels through here, and shutdown reaches it while the window
/// is still open, which releasing GPU memory requires.
fn closeCaptureSink(finished: bool) u8 {
    // Headless sessions have no encoder or GPU sink to finalize.
    if (headlessMode()) return capture.err_none;
    var result = capture.err_none;

    releaseCaptureDownscaler();

    if (capture_gif_open) {
        capture_gif_open = false;
        if (finished) {
            capture_gif.finish() catch |err| {
                result = captureErrorCode(err);
            };
            capture_recording_bytes = capture_gif.bytesWritten();
        } else {
            capture_gif.abort();
        }
    }

    if (capture_webm_open) {
        capture_webm_open = false;
        if (finished) {
            capture_webm.finish() catch |err| {
                if (result == capture.err_none) result = vp8ErrorCode(err);
            };
            capture_recording_bytes = capture_webm.bytesWritten();
        } else {
            capture_webm.abort();
        }
    }

    return result;
}

fn currentRenderWidth() i32 {
    if (headlessMode()) return headless_screen_width;
    return @intCast(raylib.getRenderWidth());
}

fn currentRenderHeight() i32 {
    if (headlessMode()) return headless_screen_height;
    return @intCast(raylib.getRenderHeight());
}

fn hostedCaptureSetVirtualMouse(host: *RocHost, args: abi.HostCapture_set_virtual_mouseArgs) void {
    enforcePhase(.mouse_set_source);
    const source = args.arg0;
    defer source.decref(host);
    const bytes = switch (source.tag) {
        .Hardware => 0,
        .Virtual => source.payload_virtual().held.len() * @sizeOf(u64),
    };
    const effect = EffectScope.begin("Mouse.set_source!", bytes);
    defer effect.end();
    if (source.tag == .Hardware) {
        virtual_mouse_active = false;
        virtual_mouse_has_last = false;
        virtual_mouse_buttons = @splat(false);
        virtual_mouse_wheel = 0;
        return;
    }

    const state = source.payload_virtual();
    virtual_mouse_active = true;
    virtual_mouse_x = state.x;
    virtual_mouse_y = state.y;
    virtual_mouse_wheel = state.wheel;
    // The sum is the field above; the event list gets the notch as well.
    if (state.wheel != 0) raylib.recordVirtualWheel(0, state.wheel);
    virtual_mouse_buttons = @splat(false);
    for (state.held.items()) |code| {
        if (code >= ffi.MOUSE_BUTTON_COUNT) @panic("invalid packed virtual mouse button");
        virtual_mouse_buttons[@intCast(code)] = true;
    }
}

fn exportedCaptureSetVirtualMouse(args: abi.HostCapture_set_virtual_mouseArgs) callconv(.c) void {
    hostedCaptureSetVirtualMouse(activeHost(), args);
}

/// Movement since the previous virtual position, zero on the first frame.
fn virtualMouseDelta() raylib.Vec2 {
    if (!virtual_mouse_has_last) return .{ .x = 0, .y = 0 };
    return .{
        .x = virtual_mouse_x - virtual_mouse_last_x,
        .y = virtual_mouse_y - virtual_mouse_last_y,
    };
}

/// Remember this frame's virtual position for the next frame's delta.
fn recordVirtualMousePosition() void {
    virtual_mouse_last_x = virtual_mouse_x;
    virtual_mouse_last_y = virtual_mouse_y;
    virtual_mouse_has_last = true;
}

/// Install the set of keys a scripted keyboard holds down, or release it.
///
/// A code the host has no slot for is dropped: `Keys.Key` admits a validated
/// raw code, and the packed state list is one byte per raylib key code, so a
/// code past the end names a key this backend cannot report either way.
fn applyVirtualKeys(active: bool, codes: []const u64) void {
    virtual_key_down = @splat(false);
    virtual_keys_active = active;
    if (!active) return;
    for (codes) |code| {
        if (code < ffi.KEY_COUNT) virtual_key_down[@intCast(code)] = true;
    }
}

/// Queue valid UTF-8 text while recording each scalar against both limits.
fn applyVirtualUtf8(text: []const u8) void {
    var chars = (std.unicode.Utf8View.initUnchecked(text)).iterator();
    var len: usize = 0;
    while (chars.nextCodepoint()) |codepoint| : (len += 1) {
        if (len < virtual_text.len) virtual_text[len] = codepoint;
        raylib.recordVirtualText(codepoint);
    }
    virtual_text_len = @min(len, virtual_text.len);
    virtual_text_overflowed = len > virtual_text.len;
}

/// Take the queued scripted text, or null when the frame's text is hardware's.
///
/// Taking rather than reading: text arrives on one frame and not the next, so
/// a script that queued nothing this frame hands the channel back rather than
/// repeating what it said last time.
fn takeVirtualText() ?raylib.TextInput {
    if (virtual_text_len == 0) return null;
    const queued = virtual_text[0..virtual_text_len];
    const overflowed = virtual_text_overflowed;
    virtual_text_len = 0;
    virtual_text_overflowed = false;
    return .{ .codepoints = queued, .overflowed = overflowed };
}

/// Forget every scripted input, so one app lifetime cannot inherit another's.
fn resetVirtualInput() void {
    virtual_mouse_active = false;
    virtual_mouse_has_last = false;
    virtual_mouse_buttons = @splat(false);
    virtual_mouse_wheel = 0;
    virtual_mouse_x = 0;
    virtual_mouse_y = 0;
    virtual_keys_active = false;
    virtual_key_down = @splat(false);
    virtual_text_len = 0;
    virtual_text_overflowed = false;
    raylib.clearKeyState();
    raylib.clearMouseButtonState();
    raylib.clearInputEvents();
}

fn hostedCaptureSetVirtualKeys(host: *RocHost, args: abi.HostCapture_set_virtual_keysArgs) callconv(.c) void {
    enforcePhase(.keys_set_source);
    const source = args.arg0;
    defer source.decref(host);
    const codes = if (source.tag == .Virtual) source.payload_virtual().keys.items() else &.{};
    const effect = EffectScope.begin("Keys.set_source!", codes.len * @sizeOf(u64));
    defer effect.end();
    applyVirtualKeys(source.tag == .Virtual, codes);
}

fn exportedCaptureSetVirtualKeys(args: abi.HostCapture_set_virtual_keysArgs) callconv(.c) void {
    hostedCaptureSetVirtualKeys(activeHost(), args);
}

fn hostedCaptureSetVirtualText(host: *RocHost, text: abi.RocStr) callconv(.c) void {
    enforcePhase(.keys_set_text);
    const effect = EffectScope.begin("Keys.set_text!", text.asSlice().len);
    defer effect.end();
    defer text.decref(host);
    applyVirtualUtf8(text.asSlice());
}

fn exportedCaptureSetVirtualText(text: abi.RocStr) callconv(.c) void {
    hostedCaptureSetVirtualText(activeHost(), text);
}

fn hostedCaptureStopRecording() callconv(.c) abi.HostCapture_stop_recordingResult {
    const Result = abi.HostCapture_stop_recordingResult;
    enforcePhase(.capture_writer_stop);
    var effect = EffectScope.begin("Capture.Writer.stop!", 0);
    defer effect.end();
    const frames = capture_session.captured_frames;
    const stop_result = capture_session.stop();
    if (stop_result == capture.err_not_recording) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, abi.HostCapture_stop_recordingErr.not_recording);
    }

    // Finalize even when the session already failed: the captured frames may
    // still be readable.
    const close_result = closeCaptureSink(true);
    const err = if (stop_result != capture.err_none) stop_result else close_result;
    if (err != capture.err_none) {
        effect.setOutcome(.runtime_error);
        capture_session.status = .failed;
        capture_session.failure = err;
        return abiTryErr(Result, captureRecordingError(abi.HostCapture_stop_recordingErr, err));
    }
    return abiTryOk(Result, abi.HostCapture_stop_recordingOk{ .frames = frames, .bytes = capture_recording_bytes });
}

/// The recording state sampled into every input.
///
/// Starting and stopping are effects called from `update!`, and a recording
/// can also end on its own -- at its frame cap, or on an encoder failure -- so
/// the input is where an app learns what happened without asking every frame.
/// The input carries one typed state and its fields.
fn captureStateForStep() CaptureFromHost {
    return switch (capture_session.status) {
        .idle => .{ .payload = undefined, .tag = .Idle },
        .active => abiUnionPayload(CaptureFromHost, .Active, "active", abi.CaptureStatusActive{
            .frames = capture_session.captured_frames,
            .dropped = capture_session.dropped_frames,
        }),
        .failed => abiUnionPayload(CaptureFromHost, .Failed, "failed", abi.CaptureStatusFailed{
            .frames = capture_session.captured_frames,
            .reason = captureFailureReason(capture_session.failure),
        }),
        .finished => abiUnionPayload(CaptureFromHost, .Finished, "finished", abi.CaptureStatusFinished{
            .frames = capture_session.captured_frames,
            .bytes = capture_recording_bytes,
        }),
    };
}

fn captureFailureReason(code: capture.Failure) @FieldType(abi.CaptureStatusFailed, "reason") {
    return captureRecordingError(@FieldType(abi.CaptureStatusFailed, "reason"), code);
}

fn captureRecordingError(comptime RecordingError: type, code: capture.Failure) RecordingError {
    return switch (code) {
        capture.err_already_recording => .already_recording,
        capture.err_budget_exceeded => .budget_exceeded,
        capture.err_encode_failed => .encode_failed,
        capture.err_out_of_memory => .out_of_memory,
        capture.err_path_escapes => .path_escapes_output_dir,
        capture.err_path_invalid => .path_invalid,
        capture.err_unsupported_format => .unsupported_format,
        capture.err_write_failed => .write_failed,
        else => @panic("invalid recording failure reason"),
    };
}

test "capture samples every state and carries each native recording failure" {
    const old_session = capture_session;
    const old_bytes = capture_recording_bytes;
    defer {
        capture_session = old_session;
        capture_recording_bytes = old_bytes;
    }
    capture_session = .{};
    try std.testing.expectEqual(.Idle, captureStateForStep().tag);

    capture_session.status = .active;
    capture_session.captured_frames = 12;
    capture_session.dropped_frames = 3;
    const active = captureStateForStep();
    try std.testing.expectEqual(.Active, active.tag);
    try std.testing.expectEqualDeep(abi.CaptureStatusActive{ .frames = 12, .dropped = 3 }, active.payload_active());

    capture_session.status = .failed;
    const Reason = @FieldType(abi.CaptureStatusFailed, "reason");
    const codes = [_]struct { code: capture.Failure, reason: Reason }{
        .{ .code = capture.err_already_recording, .reason = .already_recording },
        .{ .code = capture.err_budget_exceeded, .reason = .budget_exceeded },
        .{ .code = capture.err_encode_failed, .reason = .encode_failed },
        .{ .code = capture.err_out_of_memory, .reason = .out_of_memory },
        .{ .code = capture.err_path_escapes, .reason = .path_escapes_output_dir },
        .{ .code = capture.err_path_invalid, .reason = .path_invalid },
        .{ .code = capture.err_unsupported_format, .reason = .unsupported_format },
        .{ .code = capture.err_write_failed, .reason = .write_failed },
    };
    for (codes) |test_case| {
        capture_session.failure = test_case.code;
        const failed = captureStateForStep();
        try std.testing.expectEqual(.Failed, failed.tag);
        try std.testing.expectEqualDeep(abi.CaptureStatusFailed{
            .frames = 12,
            .reason = test_case.reason,
        }, failed.payload_failed());
    }

    capture_session.status = .finished;
    capture_recording_bytes = 4096;
    const finished = captureStateForStep();
    try std.testing.expectEqual(.Finished, finished.tag);
    try std.testing.expectEqualDeep(abi.CaptureStatusFinished{ .frames = 12, .bytes = 4096 }, finished.payload_finished());
}

test "a zero-frame recording neither opens a sink nor advances the capture counters" {
    const old_session = capture_session;
    const old_bytes = capture_recording_bytes;
    defer {
        capture_session = old_session;
        capture_recording_bytes = old_bytes;
    }
    capture_session = .{};
    capture_recording_bytes = 9;
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    for ([_]abi.GifOrPngOrWebM{ .png, .gif, .web_m }) |format| {
        const result = hostedCaptureStartRecording(&roc_host, .{
            .path = abi.RocStr.fromSlice("zero-frame-recording", &roc_host),
            .limit = abiUnionPayload(abi.FramesOrUntilStopped, .Frames, "frames", @as(u64, 0)),
            .format = format,
            .fps = 25,
            .scale_numerator = 1,
            .scale_denominator = 2,
            .every_nth = 3,
            .timing = .fixed_step,
            .cursor = .draw_cursor,
            .quality = .best,
        });
        try std.testing.expectEqual(.Ok, result.tag);
        try std.testing.expect(!capture_session.shouldCaptureFrame());
        try std.testing.expectEqual(@as(u64, 0), capture_session.source_frames);
        try std.testing.expectEqual(@as(u64, 0), capture_session.dropped_frames);
        try std.testing.expect(!capture_gif_open and !capture_webm_open);
        const finished = captureStateForStep();
        try std.testing.expectEqual(.Finished, finished.tag);
        try std.testing.expectEqualDeep(abi.CaptureStatusFinished{ .frames = 0, .bytes = 0 }, finished.payload_finished());
    }
}

test "stop reports the actual recording failure and preserves the sampled reason" {
    const old_session = capture_session;
    defer capture_session = old_session;
    capture_session = .{};
    const idle = hostedCaptureStopRecording();
    try std.testing.expectEqual(.Err, idle.tag);
    try std.testing.expectEqual(.not_recording, idle.payload_err());

    capture_session = .{ .status = .failed, .failure = capture.err_write_failed, .captured_frames = 3 };
    const failed = hostedCaptureStopRecording();
    try std.testing.expectEqual(.Err, failed.tag);
    try std.testing.expectEqual(.write_failed, failed.payload_err());
    const state = captureStateForStep();
    try std.testing.expectEqual(.Failed, state.tag);
    try std.testing.expectEqualDeep(abi.CaptureStatusFailed{ .frames = 3, .reason = .write_failed }, state.payload_failed());
}

/// Find the terminator without scanning arbitrary backend data. Stop at the
/// first NUL so the scan stays within the allocation even for short strings.
fn boundedClipboardText(text: [*:0]const u8) ?[]const u8 {
    for (0..MAX_CLIPBOARD_READ_BYTES + 1) |length| {
        if (text[length] == 0) return text[0..length];
    }
    return null;
}

/// Get clipboard text on the window's thread. The acquisition is the backend's
/// work. Once the pointer comes back, bound our scan and copy into Roc.
fn hostedReadClipboard(roc_host: *RocHost) callconv(.c) abi.HostWindow_read_clipboardResult {
    const Result = abi.HostWindow_read_clipboardResult;
    const Error = abi.HostWindow_read_clipboardErr;
    enforcePhase(.window_clipboard_read_text);
    var effect = EffectScope.begin("Window.Clipboard.read_text!", 0);
    defer effect.end();

    if (headlessMode()) {
        if (!headless_clipboard_set) return abiTryErr(Result, Error.unavailable);
        return abiTryOk(Result, abi.RocStr.fromSlice(headless_clipboard[0..headless_clipboard_len], roc_host));
    }

    // The backend owns the pointer and invalidates it on the next clipboard call.
    const text = raylib.getClipboardText() orelse return abiTryErr(Result, Error.unavailable);
    const contents = boundedClipboardText(text) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, Error.too_large);
    };
    return abiTryOk(Result, abi.RocStr.fromSlice(contents, roc_host));
}

fn exportedReadClipboard() callconv(.c) abi.HostWindow_read_clipboardResult {
    return hostedReadClipboard(activeHost());
}

fn hostedSetClipboardText(roc_host: *RocHost, text_arg: abi.RocStr) callconv(.c) abi.HostWindow_set_clipboard_textResult {
    const Result = abi.HostWindow_set_clipboard_textResult;
    const Error = abi.HostWindow_set_clipboard_textErr;
    enforcePhase(.window_clipboard_set_text);
    var effect = EffectScope.begin("Window.Clipboard.set_text!", text_arg.asSlice().len);
    defer effect.end();
    defer text_arg.decref(roc_host);

    const text_slice = text_arg.asSlice();

    if (headlessMode()) {
        if (text_slice.len > headless_clipboard.len) {
            effect.setOutcome(.refused);
            return abiTryErr(Result, Error.too_large);
        }
        @memcpy(headless_clipboard[0..text_slice.len], text_slice);
        headless_clipboard_len = text_slice.len;
        headless_clipboard_set = true;
    } else {
        var stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
        var text = makeTempCString(allocatorFromHost(roc_host), &stack, text_slice) catch {
            effect.setOutcome(.runtime_error);
            return abiTryErr(Result, Error.unavailable);
        };
        defer text.deinit();
        raylib.setClipboardText(text.ptr);
    }
    return abiTryEmptyOk(Result);
}

fn exportedSetClipboardText(text_arg: abi.RocStr) callconv(.c) abi.HostWindow_set_clipboard_textResult {
    return hostedSetClipboardText(activeHost(), text_arg);
}

const CursorMode = @FieldType(abi.HostMouse_set_cursor_modeArgs, "arg0");

const CursorFocusState = struct {
    desired: CursorMode = .visible,
    was_focused: bool = false,
};

const CursorFocusTransition = struct {
    state: CursorFocusState,
    reassert_lock: bool,
};

fn cursorFocusTransition(state: CursorFocusState, focused: bool, cursor_hidden: bool) CursorFocusTransition {
    return .{
        .state = .{ .desired = state.desired, .was_focused = focused },
        // A focus round trip that completes between two polls is invisible to
        // `was_focused`, and a window manager can drop the grab without any
        // focus change at all, so an authorized lock that is no longer in
        // effect is reasserted on whatever frame notices it.
        .reassert_lock = state.desired == .locked and focused and (!state.was_focused or !cursor_hidden),
    };
}

fn applyCursorMode(mode: CursorMode) void {
    switch (mode) {
        .visible => raylib.enableCursor(),
        .hidden => {
            raylib.enableCursor();
            raylib.hideCursor();
        },
        .locked => raylib.disableCursor(),
    }
}

fn serviceCursorFocus(focused: bool) void {
    const transition = cursorFocusTransition(active_cursor_focus, focused, raylib.isCursorHidden());
    active_cursor_focus = transition.state;
    if (transition.reassert_lock) applyCursorMode(.locked);
}

fn hostedMouseSetCursorMode(mode: CursorMode) callconv(.c) NotSupportedResult {
    enforcePhase(.mouse_set_cursor_mode);
    var effect = EffectScope.begin("Mouse.set_cursor_mode!", 0);
    defer effect.end();
    if (headlessMode()) {
        effect.setOutcome(.refused);
        return .err;
    }
    active_cursor_focus.desired = mode;
    applyCursorMode(mode);
    return .ok;
}

fn mouseCursorFromCode(code: u8) raylib.MouseCursor {
    if (code > @backingInt(raylib.MouseCursor.not_allowed)) return .default;
    return @fromBackingInt(@intCast(code));
}

fn hostedMouseSetCursorRaw(cursor: u8) callconv(.c) NotSupportedResult {
    enforcePhase(.mouse_set_cursor);
    var effect = EffectScope.begin("Mouse.set_cursor!", 0);
    defer effect.end();
    if (headlessMode()) {
        effect.setOutcome(.refused);
        return .err;
    }
    const next = mouseCursorFromCode(cursor);
    const next_code: u8 = @intCast(@backingInt(next));
    if (active_mouse_cursor_code != next_code) {
        raylib.setMouseCursor(next);
        active_mouse_cursor_code = next_code;
    }
    return .ok;
}

test "mouse cursor codes map invalid values to default" {
    try std.testing.expectEqual(raylib.MouseCursor.pointing_hand, mouseCursorFromCode(4));
    try std.testing.expectEqual(raylib.MouseCursor.default, mouseCursorFromCode(255));
}

test "locked cursor reasserts on first focus and every focus regain only" {
    var state = CursorFocusState{ .desired = .locked };
    var transition = cursorFocusTransition(state, false, false);
    try std.testing.expect(!transition.reassert_lock);
    state = transition.state;
    transition = cursorFocusTransition(state, true, false);
    try std.testing.expect(transition.reassert_lock);
    state = transition.state;
    transition = cursorFocusTransition(state, true, true);
    try std.testing.expect(!transition.reassert_lock);
    state = transition.state;
    transition = cursorFocusTransition(state, false, true);
    try std.testing.expect(!transition.reassert_lock);
    transition = cursorFocusTransition(transition.state, true, true);
    try std.testing.expect(transition.reassert_lock);
}

test "locked cursor reasserts when the grab is lost without a focus change" {
    // The window never reports losing focus, but the cursor came unhidden:
    // the lock is gone and has to be retaken rather than waiting for a focus
    // transition that will never arrive.
    const state = CursorFocusState{ .desired = .locked, .was_focused = true };
    try std.testing.expect(cursorFocusTransition(state, true, false).reassert_lock);
    try std.testing.expect(!cursorFocusTransition(state, true, true).reassert_lock);
    // An unfocused window is left alone; taking the grab back there would
    // steal the pointer from whatever the user switched to.
    try std.testing.expect(!cursorFocusTransition(state, false, false).reassert_lock);
}

test "visible and hidden cursor modes never request focus reassertion" {
    try std.testing.expect(!cursorFocusTransition(.{ .desired = .visible }, true, false).reassert_lock);
    try std.testing.expect(!cursorFocusTransition(.{ .desired = .hidden }, true, false).reassert_lock);
}

test "window minimums and exit keys clamp negatives to the no-op zero" {
    // 0 is meaningful in both: GLFW_DONT_CARE for a minimum dimension, and
    // KEY_NULL for the exit key. Negatives must land on it rather than wrap.
    try std.testing.expectEqual(@as(c_int, 0), nonNegativeCInt(0));
    try std.testing.expectEqual(@as(c_int, 0), nonNegativeCInt(-1));
    try std.testing.expectEqual(@as(c_int, 0), nonNegativeCInt(std.math.minInt(i32)));
    try std.testing.expectEqual(@as(c_int, 256), nonNegativeCInt(256));
    try std.testing.expectEqual(@as(c_int, 640), nonNegativeCInt(640));
}

test "clipboard scan accepts only a terminator at or before the byte limit" {
    try std.testing.expectEqualStrings("", boundedClipboardText("").?);
    try std.testing.expectEqualStrings("short", boundedClipboardText("short").?);

    const exact: [MAX_CLIPBOARD_READ_BYTES:0]u8 = @splat('x');
    try std.testing.expectEqualStrings(&exact, boundedClipboardText(&exact).?);

    const excessive: [MAX_CLIPBOARD_READ_BYTES + 1:0]u8 = @splat('x');
    try std.testing.expect(boundedClipboardText(&excessive) == null);
}

test "headless clipboard round-trips full text and refuses oversized writes" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    const previous_host = active_roc_host;
    active_roc_host = &roc_host;
    defer active_roc_host = previous_host;
    var policy: permissions.Policy = .{};
    try policy.add(.clipboard_read);
    try policy.add(.clipboard_write);
    beginIoLifetime(&policy);
    defer endIoLifetime();
    const phase = PhaseScope.enter(.update);
    defer phase.leave();
    defer {
        headless_clipboard_len = 0;
        headless_clipboard_set = false;
    }
    headless_clipboard_len = 0;
    headless_clipboard_set = false;

    const authority = active_io_authority;
    const before = capsExportedReadClipboard(authority);
    try std.testing.expectEqual(abi.HostWindow_read_clipboardResultTag.Err, before.tag);
    try std.testing.expectEqual(abi.HostWindow_read_clipboardErr.unavailable, before.payload_err());

    const full: [HEADLESS_CLIPBOARD_CAPACITY]u8 = @splat('a');
    const written = capsExportedSetClipboardText(authority, abi.RocStr.fromSlice(&full, &roc_host));
    try std.testing.expectEqual(abi.HostWindow_set_clipboard_textResultTag.Ok, written.tag);

    const stored = capsExportedReadClipboard(authority);
    try std.testing.expectEqual(abi.HostWindow_read_clipboardResultTag.Ok, stored.tag);
    defer stored.payload_ok().decref(&roc_host);
    try std.testing.expectEqualStrings(&full, stored.payload_ok().asSlice());

    const excessive: [HEADLESS_CLIPBOARD_CAPACITY + 1]u8 = @splat('b');
    const refused = capsExportedSetClipboardText(authority, abi.RocStr.fromSlice(&excessive, &roc_host));
    try std.testing.expectEqual(abi.HostWindow_set_clipboard_textResultTag.Err, refused.tag);
    try std.testing.expectEqual(abi.HostWindow_set_clipboard_textErr.too_large, refused.payload_err());

    const unchanged = capsExportedReadClipboard(authority);
    try std.testing.expectEqual(abi.HostWindow_read_clipboardResultTag.Ok, unchanged.tag);
    defer unchanged.payload_ok().decref(&roc_host);
    try std.testing.expectEqualStrings(&full, unchanged.payload_ok().asSlice());
}

/// `App.Io.read_entropy!`: one draw from the operating system's entropy.
///
/// The only thing in this host that makes a run differ from the last one by
/// itself. It answers with real entropy in headless runs too: an app that must
/// reproduce says so by writing a constant seed, and a host that quietly
/// handed out the same number every run would take that choice away instead of
/// making it. Obtaining it does not block, so this needs none of the parking
/// machinery a waiting effect has.
fn hostedEntropy() callconv(.c) u64 {
    enforcePhase(.app_io_read_entropy);
    var effect = EffectScope.begin("App.Io.read_entropy!", 0);
    defer effect.end();
    var bytes: [8]u8 = undefined;
    std.Io.random(waitingIo(), &bytes);
    const value = std.mem.readInt(u64, &bytes, .little);
    // Recorded so a run can be explained and replayed afterwards; use
    // `hashed` or `none` payloads when the seed must not be kept. A string,
    // because readers of JSON, SQLite among them, keep 64-bit integers
    // exactly only up to 2^63 - 1 or less.
    effect.note(",\"value\":\"{d}\"", .{value});
    return value;
}

fn hostedRandomI32(range: abi.HostRandom_i32Args) callconv(.c) i32 {
    enforcePhase(.app_io_draw_random_i32);
    var effect = EffectScope.beginArgs("App.Io.draw_random_i32!", 0, ",\"min\":{d},\"max\":{d}", .{ range.min, range.max });
    defer effect.end();
    // A random number differs between runs: record what the app was given.
    const value = if (headlessMode()) headlessRandomI32(range.min, range.max) else raylib.getRandomValue(range.min, range.max);
    effect.note(",\"value\":{d}", .{value});
    return value;
}

fn storeSound(resource: SoundResource) ?*u64 {
    return sound_heap.insert(0, resource) orelse {
        var rejected = resource;
        destroySound(&rejected);
        return null;
    };
}

fn storeMusic(resource: MusicResource) ?*u64 {
    return music_heap.insert(0, resource) orelse {
        var rejected = resource;
        destroyMusic(&rejected);
        return null;
    };
}

fn hostedAudioOpenPcmStream(sample_rate: u32) callconv(.c) abi.HostAudio_open_pcm_streamResult {
    const Result = abi.HostAudio_open_pcm_streamResult;
    const Error = abi.HostAudio_open_pcm_streamErr;
    enforcePhase(.audio_open_pcm_stream);
    var effect = EffectScope.begin("Audio.open_pcm_stream!", 0);
    defer effect.end();
    if (!pcm_stream.isValidSampleRate(sample_rate)) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, Error.sample_rate_out_of_range);
    }
    if (pcm_heap.active() != 0) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, Error.resource_limit);
    }
    const backend: PcmBackend = if (headlessMode()) .headless else native: {
        if (!raylib.isAudioDeviceReady()) {
            effect.setOutcome(.runtime_error);
            return abiTryErr(Result, Error.device_unavailable);
        }
        const stream = raylib.openPcmStream(pcm_stream.output_sample_rate, pcm_stream.channels, fillPcmOutput) orelse {
            effect.setOutcome(.runtime_error);
            return abiTryErr(Result, Error.stream_open_failed);
        };
        break :native .{ .native = stream };
    };
    const resource: PcmResource = .{ .backend = backend, .input_sample_rate = sample_rate };
    const handle = pcm_heap.insert(0, resource) orelse {
        var unused = resource;
        destroyPcmStream(&unused);
        effect.setOutcome(.refused);
        return abiTryErr(Result, Error.resource_limit);
    };
    return abiTryOk(Result, handle);
}

fn hostedAudioSetPcmSampleRate(host: *RocHost, args: abi.HostAudio_set_pcm_sample_rateArgs) abi.HostAudio_set_pcm_sample_rateResult {
    const Result = abi.HostAudio_set_pcm_sample_rateResult;
    const Error = abi.HostAudio_set_pcm_sample_rateErr;
    enforcePhase(.audio_set_pcm_sample_rate);
    var effect = EffectScope.begin("Audio.PcmStream.set_sample_rate!", 0);
    defer effect.end();
    defer releaseResourceBox(host, args.arg0);
    if (!pcm_stream.isValidSampleRate(args.arg1)) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, Error.sample_rate_out_of_range);
    }
    const resource = pcm_heap.get(args.arg0.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, Error.permission_denied);
    };
    resource.input_sample_rate = args.arg1;
    return abiTryEmptyOk(Result);
}

fn exportedAudioSetPcmSampleRate(handle: *u64, sample_rate: u32) callconv(.c) abi.HostAudio_set_pcm_sample_rateResult {
    return hostedAudioSetPcmSampleRate(activeHost(), .{ .arg0 = handle, .arg1 = sample_rate });
}

fn hostedAudioSubmitPcm(host: *RocHost, args: abi.HostAudio_submit_pcmArgs) abi.HostAudio_submit_pcmResult {
    const Result = abi.HostAudio_submit_pcmResult;
    const Error = abi.HostAudio_submit_pcmErr;
    enforcePhase(.audio_submit_pcm);
    const samples = args.arg1.items();
    var effect = EffectScope.begin("Audio.PcmStream.submit!", 0);
    defer effect.end();
    defer releaseResourceBox(host, args.arg0);
    defer args.arg1.decref(host);
    if (samples.len != pcm_stream.block_samples) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, abiUnionPayload(Error, .InvalidSampleCount, "invalid_sample_count", @as(u64, @intCast(samples.len))));
    }
    const resource = pcm_heap.get(args.arg0.*) orelse {
        effect.setOutcome(.refused);
        return abiTryErr(Result, abiUnion(Error, .PermissionDenied));
    };
    if (!pcm_queue.submit(samples[0..pcm_stream.block_samples], resource.input_sample_rate)) {
        effect.setOutcome(.refused);
        return abiTryErr(Result, abiUnion(Error, .QueueFull));
    }
    effect.inbound_copied_bytes = pcm_stream.block_samples * @sizeOf(i16);
    return abiTryEmptyOk(Result);
}

fn exportedAudioSubmitPcm(handle: *u64, samples: abi.RocListWith(i16, false)) callconv(.c) abi.HostAudio_submit_pcmResult {
    return hostedAudioSubmitPcm(activeHost(), .{ .arg0 = handle, .arg1 = samples });
}

fn hostedAudioGenSound(args: abi.HostAudio_gen_soundArgs) callconv(.c) abi.HostAudio_gen_soundResult {
    const Result = abi.HostAudio_gen_soundResult;
    const Error = abi.HostAudio_gen_soundErr;
    enforcePhase(.audio_generate_sound);
    const effect = EffectScope.begin("Audio.generate_sound!", 0);
    defer effect.end();
    if (args.ms < 1 or args.ms > raylib.MAX_GEN_SOUND_MS) return abiTryErr(Result, Error.sound_generation_failed);
    if (headlessMode()) {
        const sound = storeSound(.headless) orelse return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, sound);
    }
    const sound = raylib.genSound(args) orelse return abiTryErr(Result, Error.sound_generation_failed);
    const stored = storeSound(.{ .native = sound }) orelse return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, stored);
}

/// The extension raylib's in-memory audio decoders dispatch on.
///
/// The format is taken from the path rather than sniffed, which is how every
/// other loader in this host decides, and an extension raylib was not built
/// with fails here rather than inside a decoder that would not recognise the
/// bytes. Module music -- `.xm` and `.mod` -- streams but does not decode into
/// a `Sound`, so it is a music-only spelling.
fn audioFileTypeFromPath(path: []const u8, module_music: bool) ?[*:0]const u8 {
    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".wav")) return ".wav";
    if (std.ascii.eqlIgnoreCase(extension, ".ogg")) return ".ogg";
    if (std.ascii.eqlIgnoreCase(extension, ".mp3")) return ".mp3";
    if (std.ascii.eqlIgnoreCase(extension, ".qoa")) return ".qoa";
    if (module_music) {
        if (std.ascii.eqlIgnoreCase(extension, ".xm")) return ".xm";
        if (std.ascii.eqlIgnoreCase(extension, ".mod")) return ".mod";
    }
    return null;
}

/// `Audio.load_sound!`: read an audio file out of a store and decode it onto
/// the device.
///
/// The read waits -- it parks a task and blocks `init!` -- and the decode and
/// the upload run on the frame thread once the bytes are back. Nothing of the
/// file survives the call: `LoadSoundFromWave` copies the samples it needs.
fn hostedAudioLoadSound(host: *RocHost, args: abi.HostAudio_load_soundArgs) callconv(.c) abi.HostAudio_load_soundResult {
    const Result = abi.HostAudio_load_soundResult;
    const Error = abi.HostAudio_load_soundErr;
    enforcePhase(.audio_load_sound);
    const effect = EffectScope.begin("Audio.load_sound!", args.path.asSlice().len);
    defer effect.end();
    defer args.path.decref(host);
    defer releaseResourceBox(host, args.store);

    const path_slice = args.path.asSlice();
    const allocator = allocatorFromHost(host);
    const store = store_heap.get(args.store.*) orelse return abiTryErr(Result, Error.read_failed);
    const bytes = switch (readStoreAssetLimited(allocator, store, path_slice, MAX_AUDIO_FILE_BYTES + 1)) {
        .path_invalid => return abiTryErr(Result, Error.path_invalid),
        .not_found => return abiTryErr(Result, Error.not_found),
        .failed => return abiTryErr(Result, Error.read_failed),
        .bytes => |value| value,
    };
    defer allocator.free(bytes);

    if (headlessMode()) {
        const sound = storeSound(.headless) orelse return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, sound);
    }

    const file_type = audioFileTypeFromPath(path_slice, false) orelse
        return abiTryErr(Result, Error.sound_load_failed);
    const sound = raylib.loadSoundFromMemory(file_type, bytes) orelse return abiTryErr(Result, Error.sound_load_failed);
    const stored = storeSound(.{ .native = sound }) orelse return abiTryErr(Result, Error.resource_limit);
    return abiTryOk(Result, stored);
}

fn exportedAudioLoadSound(args: abi.HostAudio_load_soundArgs) callconv(.c) abi.HostAudio_load_soundResult {
    return hostedAudioLoadSound(activeHost(), args);
}

/// `Audio.load_music!`: read an audio file out of a store and open a stream
/// over it.
///
/// The read waits the same way `load_sound!` does, but the bytes are not
/// released afterwards: raylib's memory decoders read out of that buffer for
/// as long as the stream plays, so the slot takes ownership of it and frees it
/// only once the stream has been unloaded.
fn hostedAudioLoadMusic(host: *RocHost, args: abi.HostAudio_load_musicArgs) callconv(.c) abi.HostAudio_load_musicResult {
    const Result = abi.HostAudio_load_musicResult;
    const Error = abi.HostAudio_load_musicErr;
    enforcePhase(.audio_load_music);
    const effect = EffectScope.begin("Audio.load_music!", args.path.asSlice().len);
    defer effect.end();
    defer args.path.decref(host);
    defer releaseResourceBox(host, args.store);

    const path_slice = args.path.asSlice();
    const allocator = allocatorFromHost(host);
    const store = store_heap.get(args.store.*) orelse return abiTryErr(Result, Error.read_failed);
    const bytes = switch (readStoreAssetLimited(allocator, store, path_slice, MAX_AUDIO_FILE_BYTES + 1)) {
        .path_invalid => return abiTryErr(Result, Error.path_invalid),
        .not_found => return abiTryErr(Result, Error.not_found),
        .failed => return abiTryErr(Result, Error.read_failed),
        .bytes => |value| value,
    };
    var bytes_transferred = false;
    defer if (!bytes_transferred) allocator.free(bytes);

    if (headlessMode()) {
        const music = storeMusic(.headless) orelse return abiTryErr(Result, Error.resource_limit);
        return abiTryOk(Result, music);
    }

    const file_type = audioFileTypeFromPath(path_slice, true) orelse
        return abiTryErr(Result, Error.music_load_failed);
    const music = raylib.loadMusicFromMemory(file_type, bytes) orelse return abiTryErr(Result, Error.music_load_failed);
    const stored = storeMusic(.{ .native = .{ .stream = music, .encoded = bytes, .allocator = allocator } }) orelse {
        raylib.unloadMusic(music);
        return abiTryErr(Result, Error.resource_limit);
    };
    bytes_transferred = true;
    return abiTryOk(Result, stored);
}

fn exportedAudioLoadMusic(args: abi.HostAudio_load_musicArgs) callconv(.c) abi.HostAudio_load_musicResult {
    return hostedAudioLoadMusic(activeHost(), args);
}

test "the audio file loaders wait rather than load" {
    // A sound and a music stream both start with a file read, which is what
    // moved: `update!` can no longer reach one, and the decode that follows is
    // still frame-thread work on bytes already in hand.
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer {
        last_phase_violation = null;
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        sound_heap.deinitAll();
        music_heap.deinitAll();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blip.wav", .data = "not decoded in headless tests" });
    var root_path: [256]u8 = undefined;
    const relative_root = try std.fmt.bufPrint(&root_path, testing_tmp_prefix ++ "{s}", .{tmp.sub_path});

    {
        const update = PhaseScope.enter(.update);
        defer update.leave();
        last_phase_violation = null;
        _ = hostedAudioLoadSound(&roc_host, .{ .store = allocateTestResourceStub(&roc_host), .path = abi.RocStr.fromSlice("blip.wav", &roc_host) });
        const violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Audio.load_sound!", violation.operation);
        try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .task })));
        try std.testing.expectEqual(Phase.update, violation.actual);

        last_phase_violation = null;
        _ = hostedAudioLoadMusic(&roc_host, .{ .store = allocateTestResourceStub(&roc_host), .path = abi.RocStr.fromSlice("blip.wav", &roc_host) });
        const music_violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Audio.load_music!", music_violation.operation);
        try std.testing.expect(music_violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .task })));
    }

    // `init!` blocks for the read and a task parks for it; both answer.
    const startup = PhaseScope.enter(.startup);
    last_phase_violation = null;
    const sound = hostedAudioLoadSound(&roc_host, .{ .store = openTestStore(&roc_host, relative_root), .path = abi.RocStr.fromSlice("blip.wav", &roc_host) });
    try std.testing.expectEqual(abi.HostAudio_load_soundResultTag.Ok, sound.tag);
    startup.leave();

    const task = PhaseScope.enter(.task);
    defer task.leave();
    const music = hostedAudioLoadMusic(&roc_host, .{ .store = openTestStore(&roc_host, relative_root), .path = abi.RocStr.fromSlice("blip.wav", &roc_host) });
    try std.testing.expectEqual(abi.HostAudio_load_musicResultTag.Ok, music.tag);
    try std.testing.expect(last_phase_violation == null);

    // A path with nothing behind it is not found; one that leaves the store is
    // refused before anything is read.
    const missing = hostedAudioLoadSound(&roc_host, .{ .store = openTestStore(&roc_host, relative_root), .path = abi.RocStr.fromSlice("no-such-sound.wav", &roc_host) });
    try std.testing.expectEqual(abi.HostAudio_load_soundResultTag.Err, missing.tag);
    try std.testing.expectEqual(abi.HostAudio_load_soundErr.not_found, missing.payload_err());
    const escaping = hostedAudioLoadSound(&roc_host, .{ .store = openTestStore(&roc_host, relative_root), .path = abi.RocStr.fromSlice("../blip.wav", &roc_host) });
    try std.testing.expectEqual(abi.HostAudio_load_soundErr.path_invalid, escaping.payload_err());

    releaseResourceBox(&roc_host, sound.payload_ok());
    releaseResourceBox(&roc_host, music.payload_ok());
}

test "an extension raylib cannot decode is refused, and module music is music only" {
    try std.testing.expect(audioFileTypeFromPath("track.ogg", false) != null);
    try std.testing.expect(audioFileTypeFromPath("track.OGG", false) != null);
    try std.testing.expect(audioFileTypeFromPath("track.aiff", true) == null);
    // The bundled raylib has no FLAC decoder, so the extension is refused
    // here rather than advertised and failed inside the decoder.
    try std.testing.expect(audioFileTypeFromPath("track.flac", true) == null);
    try std.testing.expect(audioFileTypeFromPath("track", true) == null);
    // `.xm` and `.mod` stream but never decode into a `Sound`.
    try std.testing.expect(audioFileTypeFromPath("theme.xm", true) != null);
    try std.testing.expect(audioFileTypeFromPath("theme.xm", false) == null);
}

// The audio entry points below guard their `.native` arm with `builtin.is_test`
// rather than returning early, the way the scoped drawing operations do. The
// guard exists only to keep raylib's audio symbols out of the test link -- a
// unit test never reaches a `.native` resource, since everything it stores is
// `.headless` -- and keeping it inside the arm leaves the handle lookup itself
// running, which is the part worth testing: an unresolvable token has to reach
// the `orelse return` and still release the reference it was handed.
fn hostedAudioPlay(args: abi.HostAudio_play_soundArgs) callconv(.c) void {
    enforcePhase(.audio_sound_play);
    const effect = EffectScope.begin("Audio.Sound.play!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), args.sound);
    const resource = sound_heap.get(args.sound.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |sound| if (!builtin.is_test) {
            raylib.setSoundVolume(sound, args.volume);
            raylib.setSoundPitch(sound, args.pitch);
            raylib.setSoundPan(sound, args.pan);
            raylib.playSound(sound);
        },
    }
}

fn hostedAudioStop(handle: *u64) callconv(.c) void {
    enforcePhase(.audio_sound_stop);
    const effect = EffectScope.begin("Audio.Sound.stop!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = sound_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |sound| if (!builtin.is_test) raylib.stopSound(sound),
    }
}

fn hostedAudioPause(handle: *u64) callconv(.c) void {
    enforcePhase(.audio_sound_pause);
    const effect = EffectScope.begin("Audio.Sound.pause!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = sound_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |sound| if (!builtin.is_test) raylib.pauseSound(sound),
    }
}

fn hostedAudioResume(handle: *u64) callconv(.c) void {
    enforcePhase(.audio_sound_resume);
    const effect = EffectScope.begin("Audio.Sound.resume!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = sound_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |sound| if (!builtin.is_test) raylib.resumeSound(sound),
    }
}

fn hostedAudioIsPlaying(handle: *u64) callconv(.c) abi.PlayingOrStoppedOrUnavailable {
    enforcePhase(.audio_sound_read_playback_state);
    const effect = EffectScope.begin("Audio.Sound.read_playback_state!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = sound_heap.get(handle.*) orelse return .unavailable;
    return switch (resource.*) {
        .headless => .stopped,
        .native => |sound| if (!builtin.is_test and raylib.isSoundPlaying(sound)) .playing else .stopped,
    };
}

fn hostedAudioPlayMusic(handle: *u64) callconv(.c) void {
    enforcePhase(.audio_music_play);
    const effect = EffectScope.begin("Audio.Music.play!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |music| if (!builtin.is_test) raylib.playMusic(music.stream),
    }
}

fn hostedAudioStopMusic(handle: *u64) callconv(.c) void {
    enforcePhase(.audio_music_stop);
    const effect = EffectScope.begin("Audio.Music.stop!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |music| if (!builtin.is_test) raylib.stopMusic(music.stream),
    }
}

fn hostedAudioPauseMusic(handle: *u64) callconv(.c) void {
    enforcePhase(.audio_music_pause);
    const effect = EffectScope.begin("Audio.Music.pause!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |music| if (!builtin.is_test) raylib.pauseMusic(music.stream),
    }
}

fn hostedAudioResumeMusic(handle: *u64) callconv(.c) void {
    enforcePhase(.audio_music_resume);
    const effect = EffectScope.begin("Audio.Music.resume!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |music| if (!builtin.is_test) raylib.resumeMusic(music.stream),
    }
}

fn hostedAudioSetMusicVolume(handle: *u64, volume: f32) callconv(.c) void {
    enforcePhase(.audio_music_set_volume);
    const effect = EffectScope.begin("Audio.Music.set_volume!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |music| if (!builtin.is_test) raylib.setMusicVolume(music.stream, volume),
    }
}

fn hostedAudioSetMusicPitch(handle: *u64, pitch: f32) callconv(.c) void {
    enforcePhase(.audio_music_set_pitch);
    const effect = EffectScope.begin("Audio.Music.set_pitch!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |music| if (!builtin.is_test) raylib.setMusicPitch(music.stream, pitch),
    }
}

fn hostedAudioSetMusicPan(handle: *u64, pan: f32) callconv(.c) void {
    enforcePhase(.audio_music_set_pan);
    const effect = EffectScope.begin("Audio.Music.set_pan!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |music| if (!builtin.is_test) raylib.setMusicPan(music.stream, pan),
    }
}

fn hostedAudioSetMusicRepeat(handle: *u64, repeat: abi.LoopingOrOnce) callconv(.c) void {
    enforcePhase(.audio_music_set_repeat);
    const effect = EffectScope.begin("Audio.Music.set_repeat!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |*music| raylib.setMusicLooping(&music.stream, repeat == .looping),
    }
}

fn hostedAudioIsMusicPlaying(handle: *u64) callconv(.c) abi.PlayingOrStoppedOrUnavailable {
    enforcePhase(.audio_music_read_playback_state);
    const effect = EffectScope.begin("Audio.Music.read_playback_state!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return .unavailable;
    return switch (resource.*) {
        .headless => .stopped,
        .native => |music| if (!builtin.is_test and raylib.isMusicPlaying(music.stream)) .playing else .stopped,
    };
}

fn hostedAudioSeekMusic(handle: *u64, seconds: f32) callconv(.c) void {
    enforcePhase(.audio_music_seek);
    const effect = EffectScope.begin("Audio.Music.seek!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return;
    switch (resource.*) {
        .headless => {},
        .native => |music| if (!builtin.is_test) raylib.seekMusic(music.stream, seconds),
    }
}

fn hostedAudioMusicLength(handle: *u64) callconv(.c) f32 {
    enforcePhase(.audio_music_read_length);
    const effect = EffectScope.begin("Audio.Music.read_length!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return 0;
    return switch (resource.*) {
        .headless => 0,
        .native => |music| if (builtin.is_test) 0 else raylib.musicLength(music.stream),
    };
}

fn hostedAudioMusicTimePlayed(handle: *u64) callconv(.c) f32 {
    enforcePhase(.audio_music_read_position);
    const effect = EffectScope.begin("Audio.Music.read_position!", 0);
    defer effect.end();
    defer releaseResourceBox(activeHost(), handle);
    const resource = music_heap.get(handle.*) orelse return 0;
    return switch (resource.*) {
        .headless => 0,
        .native => |music| if (builtin.is_test) 0 else raylib.musicTimePlayed(music.stream),
    };
}

fn hostedAudioSetMasterVolume(volume: f32) callconv(.c) void {
    enforcePhase(.audio_set_master_volume);
    const effect = EffectScope.begin("Audio.set_master_volume!", 0);
    defer effect.end();
    if (active_headless) return;
    raylib.setMasterVolume(volume);
}

fn updateMusicResource(resource: *MusicResource) void {
    switch (resource.*) {
        .headless => {},
        .native => |*music| raylib.updateMusicStream(&music.stream),
    }
}

fn updateMusicStreams() void {
    music_heap.forEach(updateMusicResource);
}

fn deinitResources() void {
    // Frees this app lifetime's last framebuffer snapshot, if it kept one.
    releaseScreenSnapshot();
    screen_snapshot_requested = false;

    // The final model has been dropped, so everything it held is retired.
    // Release the configured startup-font cache now that no startup call can
    // ask for another alias. The built-in font uses static token zero and owns
    // no heap slot.
    releaseStartupFontHandle(activeHost());
    // Destroy it all before the assertions below, which are about whether Roc
    // *released* its handles rather than about when the host got round to the
    // driver calls. Shutdown drains the complete retirement queue.
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    // Frame retirement limits SQLite closes to one because a close can do
    // disk work. There is no next frame to drain the other connections here.
    _ = sqlite_effect.db_heap.drainRetired(std.math.maxInt(usize));

    // Roc should have released every handle by the time the final model is
    // dropped. Keep a shutdown drain for optimized builds, but catch lifecycle
    // regressions in the debug host used by the test suite.
    std.debug.assert(render_texture_lease_count == 0);
    std.debug.assert(shader_lease_count == 0);
    std.debug.assert(blend_scope_count == 0);
    std.debug.assert(camera_scope_count == 0);
    std.debug.assert(camera_3d_scope_count == 0);
    std.debug.assert(scissor_scope_count == 0);
    // App shutdown clears delivery promises, through `clearAfterWorkStops`,
    // before resource teardown. A non-zero value here would make the next app
    // lifetime under-admit reads.
    std.debug.assert(file_bytes_delivery_reservations.count == 0);
    std.debug.assert(cmd_effect.admittedCount() == 0);
    std.debug.assert(texture_heap.active() == 0);
    std.debug.assert(render_texture_heap.active() == 0);
    std.debug.assert(shader_heap.active() == 0);
    std.debug.assert(prepared_text_heap.active() == 0);
    std.debug.assert(font_heap.active() == 0);
    std.debug.assert(music_heap.active() == 0);
    std.debug.assert(sound_heap.active() == 0);
    std.debug.assert(file_bytes_heap.active() == 0);
    std.debug.assert(store_heap.active() == 0);
    std.debug.assert(directory_cursor_heap.active() == 0);
    std.debug.assert(directory_cursor_openings == 0);
    directory_cursor_heap.deinitAll();
    std.debug.assert(udp_socket_heap.active() == 0);
    udp_socket_heap.deinitAll();
    std.debug.assert(tcp_listener_heap.active() == 0);
    std.debug.assert(tcp_connection_heap.active() == 0);
    std.debug.assert(tcp_effect.reservedReadBytes() == 0);
    tcp_listener_heap.deinitAll();
    tcp_connection_heap.deinitAll();
    std.debug.assert(sqlite_effect.stmt_heap.active() == 0);
    std.debug.assert(sqlite_effect.db_heap.active() == 0);
    sqlite_effect.stmt_heap.deinitAll();
    sqlite_effect.db_heap.deinitAll();
    sqlite_effect.shutdown();
    file_bytes_heap.deinitAll();
    store_heap.deinitAll();
    shader_heap.deinitAll();
    prepared_text_heap.deinitAll();
    render_texture_heap.deinitAll();
    texture_heap.deinitAll();
    font_heap.deinitAll();
    startup_font_handle = null;
    std.debug.assert(pcm_heap.active() == pcm_heap.retiredCount());
    // Give the queued blocks to the mixer before unloading. At 8 kHz four
    // blocks span 256 ms, so 30 x 10 ms bounds drain without stranding them,
    // while a stopped or disconnected device still cannot hang shutdown.
    for (0..30) |_| {
        if (pcm_queue.isEmpty()) break;
        if (headlessMode()) {
            consumeHeadlessPcm();
        } else {
            raylib.waitForAudioDrain();
        }
    }
    traceTeardown("pcm_drained");
    pcm_heap.deinitAll();
    music_heap.deinitAll();
    sound_heap.deinitAll();
}

comptime {
    if (!builtin.is_test) {
        @export(&exportedRocAlloc, .{ .name = "roc_alloc" });
        @export(&exportedRocDealloc, .{ .name = "roc_dealloc" });
        @export(&exportedRocRealloc, .{ .name = "roc_realloc" });
        @export(&exportedRocDbg, .{ .name = "roc_dbg" });
        @export(&exportedRocExpectFailed, .{ .name = "roc_expect_failed" });
        @export(&exportedRocCrashed, .{ .name = "roc_crashed" });

        @export(&hostedSqliteOpen, .{ .name = "roc_sqlite_open" });
        @export(&hostedSqliteClose, .{ .name = "roc_sqlite_close" });
        @export(&hostedSqlitePrepare, .{ .name = "roc_sqlite_prepare" });
        @export(&hostedSqliteRunStmt, .{ .name = "roc_sqlite_run_stmt" });
        @export(&hostedSqliteRunOnce, .{ .name = "roc_sqlite_run_once" });
        @export(&hostedSqliteExecScript, .{ .name = "roc_sqlite_exec_script" });
        @export(&hostedTraceMark, .{ .name = "roc_trace_mark" });
        @export(&hostedTraceEvent, .{ .name = "roc_trace_event" });
        @export(&hostedTraceBegin, .{ .name = "roc_trace_begin" });
        @export(&hostedTraceEnd, .{ .name = "roc_trace_end" });
        @export(&hostedTraceSampleI64, .{ .name = "roc_trace_sample_i64" });
        @export(&hostedTraceSampleF64, .{ .name = "roc_trace_sample_f64" });

        @export(&capsExportedStoreOpenRaw, .{ .name = "roc_store_open_raw" });
        @export(&exportedTextureLoadStoreRaw, .{ .name = "roc_texture_load_store_raw" });
        @export(&exportedTextureLoadBytesRaw, .{ .name = "roc_texture_load_bytes_raw" });
        @export(&hostedTextureGenerateColorRaw, .{ .name = "roc_texture_generate_color_raw" });
        @export(&hostedTextureGenerateCheckedRaw, .{ .name = "roc_texture_generate_checked_raw" });
        @export(&exportedTextureUpdateRaw, .{ .name = "roc_texture_update_raw" });
        @export(&exportedTextureUpdateRegionRaw, .{ .name = "roc_texture_update_region_raw" });
        @export(&hostedTextureSetFilterRaw, .{ .name = "roc_texture_set_filter_raw" });
        @export(&hostedTextureSetWrapRaw, .{ .name = "roc_texture_set_wrap_raw" });
        @export(&hostedAudioOpenPcmStream, .{ .name = "roc_audio_open_pcm_stream_raw" });
        @export(&exportedAudioSetPcmSampleRate, .{ .name = "roc_audio_set_pcm_sample_rate_raw" });
        @export(&exportedAudioSubmitPcm, .{ .name = "roc_audio_submit_pcm_raw" });
        @export(&hostedAudioGenSound, .{ .name = "roc_audio_gen_sound_raw" });
        @export(&exportedAudioLoadMusic, .{ .name = "roc_audio_load_music_raw" });
        @export(&exportedAudioLoadSound, .{ .name = "roc_audio_load_sound_raw" });
        @export(&hostedAudioPauseMusic, .{ .name = "roc_audio_pause_music_raw" });
        @export(&hostedAudioPause, .{ .name = "roc_audio_pause_raw" });
        @export(&hostedAudioPlayMusic, .{ .name = "roc_audio_play_music_raw" });
        @export(&hostedAudioPlay, .{ .name = "roc_audio_play_raw" });
        @export(&hostedAudioResumeMusic, .{ .name = "roc_audio_resume_music_raw" });
        @export(&hostedAudioResume, .{ .name = "roc_audio_resume_raw" });
        @export(&hostedAudioIsMusicPlaying, .{ .name = "roc_audio_is_music_playing_raw" });
        @export(&hostedAudioIsPlaying, .{ .name = "roc_audio_is_playing_raw" });
        @export(&hostedAudioSeekMusic, .{ .name = "roc_audio_seek_music_raw" });
        @export(&hostedAudioMusicLength, .{ .name = "roc_audio_music_length_raw" });
        @export(&hostedAudioMusicTimePlayed, .{ .name = "roc_audio_music_time_played_raw" });
        @export(&hostedAudioSetMasterVolume, .{ .name = "roc_audio_set_master_volume_raw" });
        @export(&hostedAudioSetMusicRepeat, .{ .name = "roc_audio_set_music_repeat_raw" });
        @export(&hostedAudioSetMusicPan, .{ .name = "roc_audio_set_music_pan_raw" });
        @export(&hostedAudioSetMusicPitch, .{ .name = "roc_audio_set_music_pitch_raw" });
        @export(&hostedAudioSetMusicVolume, .{ .name = "roc_audio_set_music_volume_raw" });
        @export(&hostedAudioStopMusic, .{ .name = "roc_audio_stop_music_raw" });
        @export(&hostedAudioStop, .{ .name = "roc_audio_stop_raw" });
        @export(&hostedDrawBeginCamera, .{ .name = "roc_draw_begin_camera" });
        @export(&hostedDrawBeginCamera3D, .{ .name = "roc_draw_begin_camera_3d" });
        @export(&hostedDrawBeginBlendRaw, .{ .name = "roc_draw_begin_blend_raw" });
        @export(&hostedDrawBeginRenderTextureRaw, .{ .name = "roc_draw_begin_render_texture_raw" });
        @export(&hostedDrawBeginScissorRaw, .{ .name = "roc_draw_begin_scissor_raw" });
        @export(&hostedDrawBeginShaderRaw, .{ .name = "roc_draw_begin_shader_raw" });
        @export(&hostedDrawCircleGradient, .{ .name = "roc_draw_circle_gradient" });
        @export(&hostedDrawCircleLinesRaw, .{ .name = "roc_draw_circle_lines_raw" });
        @export(&hostedDrawCircleRaw, .{ .name = "roc_draw_circle_raw" });
        @export(&hostedDrawCircleSectorLinesRaw, .{ .name = "roc_draw_circle_sector_lines_raw" });
        @export(&hostedDrawCircleSectorRaw, .{ .name = "roc_draw_circle_sector_raw" });
        @export(&hostedDrawClear, .{ .name = "roc_draw_clear" });
        @export(&exportedDrawPreparedTextRaw, .{ .name = "roc_draw_prepared_text_raw" });
        @export(&hostedDrawTextureRaw, .{ .name = "roc_draw_texture_raw" });
        @export(&exportedDrawTextureInstancesRaw, .{ .name = "roc_draw_texture_instances_raw" });
        @export(&exportedDrawTexturedTriangles3DRaw, .{ .name = "roc_draw_textured_triangles_3d_raw" });
        @export(&hostedDrawTextureQuadRaw, .{ .name = "roc_draw_texture_quad_raw" });
        @export(&hostedDrawEllipseLinesRaw, .{ .name = "roc_draw_ellipse_lines_raw" });
        @export(&hostedDrawEllipseRaw, .{ .name = "roc_draw_ellipse_raw" });
        @export(&hostedDrawEndCamera, .{ .name = "roc_draw_end_camera" });
        @export(&hostedDrawEndCamera3D, .{ .name = "roc_draw_end_camera_3d" });
        @export(&hostedDrawEndBlendRaw, .{ .name = "roc_draw_end_blend_raw" });
        @export(&hostedDrawEndRenderTextureRaw, .{ .name = "roc_draw_end_render_texture_raw" });
        @export(&hostedDrawEndScissorRaw, .{ .name = "roc_draw_end_scissor_raw" });
        @export(&hostedDrawEndShaderRaw, .{ .name = "roc_draw_end_shader_raw" });
        @export(&hostedDrawFps, .{ .name = "roc_draw_fps" });
        @export(&exportedTextDefaultFontRaw, .{ .name = "roc_text_default_font_raw" });
        @export(&capsExportedTextStartupDefaultFontRaw, .{ .name = "roc_text_startup_default_font_raw" });
        @export(&hostedDrawFrameSizeRaw, .{ .name = "roc_draw_frame_size" });
        @export(&hostedDrawLineRaw, .{ .name = "roc_draw_line_raw" });
        @export(&exportedDrawLineStripRaw, .{ .name = "roc_draw_line_strip_raw" });
        @export(&exportedTextLoadFontRaw, .{ .name = "roc_text_load_font_raw" });
        @export(&exportedTextLoadStoreFontRaw, .{ .name = "roc_text_load_store_font_raw" });
        @export(&hostedTextureLoadRenderTargetRaw, .{ .name = "roc_texture_load_render_target_raw" });
        @export(&exportedShaderLoadSourceRaw, .{ .name = "roc_shader_load_source_raw" });
        @export(&exportedShaderLoadStoreRaw, .{ .name = "roc_shader_load_store_raw" });
        @export(&exportedShaderBindUniformsRaw, .{ .name = "roc_shader_bind_uniforms_raw" });
        @export(&exportedTextPrepareRaw, .{ .name = "roc_text_prepare_raw" });
        @export(&exportedDrawPolygonLinesRaw, .{ .name = "roc_draw_polygon_lines_raw" });
        @export(&exportedDrawPolygonRaw, .{ .name = "roc_draw_polygon_raw" });
        @export(&hostedDrawRectangleGradientH, .{ .name = "roc_draw_rectangle_gradient_h" });
        @export(&hostedDrawRectangleGradientV, .{ .name = "roc_draw_rectangle_gradient_v" });
        @export(&hostedDrawRectangleLinesRaw, .{ .name = "roc_draw_rectangle_lines_raw" });
        @export(&hostedDrawRectangleRaw, .{ .name = "roc_draw_rectangle_raw" });
        @export(&hostedDrawRoundedRectangleLinesRaw, .{ .name = "roc_draw_rounded_rectangle_lines_raw" });
        @export(&hostedDrawRoundedRectangleRaw, .{ .name = "roc_draw_rounded_rectangle_raw" });
        @export(&hostedDrawRingLinesRaw, .{ .name = "roc_draw_ring_lines_raw" });
        @export(&hostedDrawRingRaw, .{ .name = "roc_draw_ring_raw" });
        @export(&exportedDrawTextRaw, .{ .name = "roc_draw_text_raw" });
        @export(&hostedDrawTriangleLinesRaw, .{ .name = "roc_draw_triangle_lines_raw" });
        @export(&hostedDrawTriangleRaw, .{ .name = "roc_draw_triangle_raw" });
        @export(&exportedDrawTriangleFanRaw, .{ .name = "roc_draw_triangle_fan_raw" });
        @export(&exportedDrawTriangleStripRaw, .{ .name = "roc_draw_triangle_strip_raw" });
        @export(&exportedDrawTrianglesRaw, .{ .name = "roc_draw_triangles_raw" });
        @export(&exportedArgs, .{ .name = "roc_app_args" });
        @export(&hostedEntropy, .{ .name = "roc_random_entropy" });
        @export(&hostedExit, .{ .name = "roc_app_exit" });
        @export(&hostedTaskSleep, .{ .name = "roc_task_sleep" });
        @export(&hostedAppReportError, .{ .name = "roc_app_report_error" });
        @export(&capsExportedFilesOpenRoot, .{ .name = "roc_files_open_root" });
        @export(&capsExportedFilesDesignate, .{ .name = "roc_files_designate" });
        @export(&capsExportedFilesReadText, .{ .name = "roc_files_read_text" });
        @export(&capsExportedFilesReadBytes, .{ .name = "roc_files_read_bytes" });
        @export(&capsExportedFilesList, .{ .name = "roc_files_list" });
        @export(&capsExportedFilesOpenCursor, .{ .name = "roc_files_open_cursor" });
        @export(&exportedFilesCursorNext, .{ .name = "roc_files_cursor_next" });
        @export(&capsExportedFilesMetadata, .{ .name = "roc_files_stat" });
        @export(&capsExportedFilesWriteText, .{ .name = "roc_files_write_text" });
        @export(&capsExportedFilesWriteBytes, .{ .name = "roc_files_write_bytes" });
        @export(&hostedTaskSpawn, .{ .name = "roc_task_spawn" });
        @export(&capsExportedReadClipboard, .{ .name = "roc_window_read_clipboard" });
        @export(&hostedRandomI32, .{ .name = "roc_random_i32" });
        @export(if (builtin.os.tag == .windows) &capsExportedAppReadEnvWindows else &capsExportedAppReadEnvPosix, .{ .name = "roc_app_read_env" });

        @export(&capsExportedSetClipboardText, .{ .name = "roc_window_set_clipboard_text" });
        @export(&hostedSetExitKey, .{ .name = "roc_keys_set_exit_key" });
        @export(&capsExportedCaptureStartRecording, .{ .name = "roc_capture_start_recording" });
        @export(&exportedCaptureSetVirtualMouse, .{ .name = "roc_capture_set_virtual_mouse" });
        @export(&exportedCaptureSetVirtualKeys, .{ .name = "roc_capture_set_virtual_keys" });
        @export(&exportedCaptureSetVirtualText, .{ .name = "roc_capture_set_virtual_text" });
        @export(&capsHostedCaptureStopRecording, .{ .name = "roc_capture_stop_recording" });
        @export(&capsExportedCaptureScreenshot, .{ .name = "roc_capture_screenshot" });
        @export(&capsExportedCaptureScreenshotTexture, .{ .name = "roc_capture_screenshot_texture" });
        @export(&exportedCaptureReadPixel, .{ .name = "roc_capture_read_pixel" });
        @export(&exportedCaptureReadRegion, .{ .name = "roc_capture_read_region" });
        @export(&hostedSuggestWindowSize, .{ .name = "roc_window_suggest_size" });
        @export(&hostedSetTargetFps, .{ .name = "roc_window_set_target_fps" });
        @export(&hostedSuggestWindowMinSize, .{ .name = "roc_window_suggest_min_size" });
        @export(&hostedSuggestWindowPosition, .{ .name = "roc_window_suggest_position" });
        @export(&hostedSuggestWindowMonitor, .{ .name = "roc_window_suggest_monitor" });
        @export(&hostedWindowScaleDpi, .{ .name = "roc_window_scale_dpi" });
        @export(&exportedMonitors, .{ .name = "roc_window_monitors" });
        @export(&hostedMouseSetCursorMode, .{ .name = "roc_mouse_set_cursor_mode_raw" });
        @export(&hostedMouseSetCursorRaw, .{ .name = "roc_mouse_set_cursor_raw" });
        @export(&exportedTilemapDrawRaw, .{ .name = "roc_tilemap_draw_raw" });
        @export(&exportedTilemapLoadTmxRaw, .{ .name = "roc_tilemap_load_tmx_raw" });
        @export(&capsHostedHttpSend, .{ .name = "roc_http_send" });
        @export(&hostedTimeNow, .{ .name = "roc_time_now" });
        @export(&capsExportedStdioWriteText, .{ .name = "roc_stdio_write_text" });
        @export(&capsExportedStdioWriteLine, .{ .name = "roc_stdio_write_line" });
        @export(&capsExportedStdioWriteBytes, .{ .name = "roc_stdio_write_bytes" });
        @export(&capsExportedUdpBind, .{ .name = "roc_udp_bind" });
        @export(&exportedUdpSend, .{ .name = "roc_udp_send" });
        @export(&exportedUdpReceive, .{ .name = "roc_udp_receive" });
        @export(&capsExportedTcpConnect, .{ .name = "roc_tcp_connect" });
        @export(&capsExportedTcpListen, .{ .name = "roc_tcp_listen" });
        @export(&exportedTcpListenerAccept, .{ .name = "roc_tcp_listener_accept" });
        @export(&exportedTcpListenerClose, .{ .name = "roc_tcp_listener_close" });
        @export(&exportedTcpRead, .{ .name = "roc_tcp_read" });
        @export(&exportedTcpWrite, .{ .name = "roc_tcp_write" });
        @export(&exportedTcpShutdownWrite, .{ .name = "roc_tcp_shutdown_write" });
        @export(&exportedTcpClose, .{ .name = "roc_tcp_close" });
        @export(&capsExportedCmdRun, .{ .name = "roc_cmd_run" });
    }
}

const RuntimeOptions = struct {
    const StatsDetail = enum { summary, standard, full, debug };
    const StatsPayloads = enum { none, hashed, full };

    headless: bool = false,
    headless_frames: u64 = DEFAULT_HEADLESS_FRAMES,
    /// Cycles a windowed run is allowed before it exits by itself, or null for
    /// an ordinary run that ends when the window or the app says so. Test
    /// harness only: it bounds an unattended run, it is not an app-facing
    /// lifecycle.
    frames: ?u64 = null,
    /// Force the window hidden regardless of what `App.Config` asked for. The
    /// window, GL context, audio device and capture paths are all still real.
    hidden: bool = false,
    /// Scripted keyboard, in the `--host-keys` syntax below, or null to leave
    /// the keyboard to hardware (and to the app's own `Keys.set_source!`).
    key_script: ?[]const u8 = null,
    /// Scripted typed text, in the `--host-text` syntax below.
    text_script: ?[]const u8 = null,
    /// Scripted file drops, in the `--host-drops` syntax below.
    drop_script: ?[]const u8 = null,
    /// Cycles on which the user asks the window to close, in the
    /// `--host-close` syntax below: comma-separated cycle numbers.
    close_script: ?[]const u8 = null,
    debug_allocator: bool = false,
    record_stats: bool = false,
    stats_output: ?[]const u8 = null,
    stats_detail: StatsDetail = .standard,
    /// What `trace.payload` holds, when the command line says. See `payloads`.
    stats_payloads: ?StatsPayloads = null,
    /// Whether to wait for the writer when the recorder buffer is full,
    /// instead of dropping, when the command line says. See `waitWhenFull`.
    stats_wait: ?bool = null,
    stats_buffer_mib: u64 = DEFAULT_STATS_BUFFER_MIB,
    stats_max_mib: u64 = DEFAULT_STATS_MAX_MIB,
    help: bool = false,
    app_args: []const [*:0]u8 = &.{},
    app_args_allocation: ?[][*:0]u8 = null,

    fn deinit(self: RuntimeOptions, allocator: std.mem.Allocator) void {
        if (self.app_args_allocation) |allocation| allocator.free(allocation);
    }

    /// Whether the host's own harness drives this run: it has no window, or
    /// a frame limit, or scripted keys, text, drops or close requests. Such a
    /// run is recorded with `driver` `spec`, and each thing the harness does
    /// is a `spec.step` record. `--host-hidden` alone drives nothing.
    fn specDriven(self: RuntimeOptions) bool {
        return self.headless or self.frames != null or self.key_script != null or self.text_script != null or self.drop_script != null or self.close_script != null;
    }

    /// What `trace.payload` holds. A run a user drives keeps a capture free
    /// of what they typed and of the app's own values unless asked. A run the
    /// harness drives is given only the harness's own input, and is recorded
    /// to be checked, so it keeps values unless told otherwise.
    fn payloads(self: RuntimeOptions) StatsPayloads {
        return self.stats_payloads orelse if (self.specDriven()) .full else .none;
    }

    /// Whether a full recorder buffer holds the app until the writer catches
    /// up. A run the harness drives waits unless told otherwise, because a
    /// recording that lost a record cannot be checked.
    fn waitWhenFull(self: RuntimeOptions) bool {
        return self.stats_wait orelse self.specDriven();
    }
};

const InputState = struct {
    roc_host: *RocHost,
    keys: ffi.Keys,
    mouse_buttons: ffi.MouseButtons,
    gamepad_available: ffi.GamepadAvailability,
    gamepad_buttons: ffi.GamepadButtons,
    gamepad_axes: ffi.GamepadAxes,
    /// This cycle's ordered events, taken once alongside the packed bits and
    /// borrowed from the backend's scratch until `hostState` copies them out.
    events: raylib.InputEvents = .{ .events = &.{}, .overflowed = false },

    fn init(roc_host: *RocHost) InputState {
        return .{
            .roc_host = roc_host,
            .keys = ffi.Keys.init(roc_host),
            .mouse_buttons = ffi.MouseButtons.init(roc_host),
            .gamepad_available = ffi.GamepadAvailability.init(roc_host),
            .gamepad_buttons = ffi.GamepadButtons.init(roc_host),
            .gamepad_axes = ffi.GamepadAxes.init(roc_host),
        };
    }

    fn deinit(self: *InputState) void {
        self.gamepad_axes.decref();
        self.gamepad_buttons.decref();
        self.gamepad_available.decref();
        self.mouse_buttons.decref();
        self.keys.decref();
    }

    fn retainForRoc(self: *InputState) void {
        self.keys.incref();
        self.mouse_buttons.incref();
        self.gamepad_available.incref();
        self.gamepad_buttons.incref();
        self.gamepad_axes.incref();
    }

    fn hostState(
        self: *InputState,
        mouse_x: f32,
        mouse_y: f32,
        mouse_delta: raylib.Vec2,
        mouse_wheel: raylib.Vec2,
        text_input: raylib.TextInput,
    ) InputSnapshot {
        self.retainForRoc();
        // Fresh each cycle and transferred whole, like the dropped files:
        // Roc releases it with the input.
        const events = inputEventsSnapshot(self.roc_host, self.events);
        self.events = .{ .events = &.{}, .overflowed = false };
        return .{
            .keys = self.keys.list,
            .text_input = inputText(self.roc_host, text_input.codepoints),
            .text_input_status = inputStatus(text_input.overflowed),
            .events = events.list,
            .events_status = inputStatus(events.overflowed),
            .gamepads = .{
                .available = self.gamepad_available.list,
                .buttons = self.gamepad_buttons.list,
                .axes = self.gamepad_axes.list,
            },
            .mouse = .{
                .buttons = self.mouse_buttons.list,
                .wheel_x = mouse_wheel.x,
                .wheel_y = mouse_wheel.y,
                .delta_x = mouse_delta.x,
                .delta_y = mouse_delta.y,
                .x = mouse_x,
                .y = mouse_y,
            },
        };
    }

    /// Sample input for a windowed cycle. `text_source` says whether this
    /// cycle's text is scripted, which decides whose text events are taken.
    fn updateFromRaylib(self: *InputState, text_source: raylib.InputSource) void {
        // A scripted keyboard goes through the same derivation as hardware,
        // so pressed/released this interval behave identically for the app.
        if (virtual_keys_active) {
            raylib.updateKeyboardStateFrom(&virtual_key_down);
        } else {
            raylib.updateKeyboardState();
        }
        self.keys.update(raylib.getKeyState());

        // A scripted pointer goes through the same derivation as hardware,
        // so pressed/released this interval behave identically for the app.
        if (virtual_mouse_active) {
            raylib.updateMouseButtonStateFrom(&virtual_mouse_buttons, .{ .x = virtual_mouse_x, .y = virtual_mouse_y });
        } else {
            raylib.updateMouseButtonState();
        }
        self.mouse_buttons.update(raylib.getMouseButtonState());

        raylib.updateGamepadState();
        self.gamepad_available.update(raylib.getGamepadAvailability());
        self.gamepad_buttons.update(raylib.getGamepadButtonState());
        self.gamepad_axes.update(raylib.getGamepadAxes());

        // After both derivations, so a transition they logged is in this
        // cycle's list next to the bit it set.
        self.events = raylib.takeInputEvents(.{
            .keyboard = if (virtual_keys_active) .virtual else .hardware,
            .mouse = if (virtual_mouse_active) .virtual else .hardware,
            .text = text_source,
        });
    }

    /// Sample input for a headless cycle, where there is no hardware to ask.
    ///
    /// Only scripted input exists here, and it runs through the same edge
    /// detectors a windowed run uses, so a headless test sees the pressed and
    /// released bits real devices would have produced. With nothing scripted
    /// both arrays are all false, which is what no keyboard and no mouse look
    /// like -- so an app that scripts neither sees what it always saw.
    fn updateHeadless(self: *InputState, text_source: raylib.InputSource) void {
        raylib.updateKeyboardStateFrom(&virtual_key_down);
        self.keys.update(raylib.getKeyState());
        raylib.updateMouseButtonStateFrom(&virtual_mouse_buttons, .{ .x = virtual_mouse_x, .y = virtual_mouse_y });
        self.mouse_buttons.update(raylib.getMouseButtonState());
        self.events = raylib.takeInputEvents(.{ .keyboard = .virtual, .mouse = .virtual, .text = text_source });
    }
};

fn inputStatus(overflowed: bool) @FieldType(InputSnapshot, "events_status") {
    return if (overflowed) .overflowed else .complete;
}

fn encodeInputScalar(codepoint: u32, bytes: []u8) usize {
    const scalar = std.math.cast(u21, codepoint) orelse @panic("input supplied an invalid Unicode scalar");
    return std.unicode.utf8Encode(scalar, bytes) catch @panic("input supplied an invalid Unicode scalar");
}

fn inputText(roc_host: *RocHost, codepoints: []const u32) abi.RocStr {
    var bytes: [raylib.TEXT_INPUT_CAPACITY * 4]u8 = undefined;
    var len: usize = 0;
    for (codepoints) |codepoint| len += encodeInputScalar(codepoint, bytes[len..]);
    return abi.RocStr.fromSlice(bytes[0..len], roc_host);
}

fn inputMouseButton(code: usize) abi.DeviceStateMouseButton {
    return switch (code) {
        0 => .left,
        1 => .right,
        2 => .middle,
        3 => .side,
        4 => .extra,
        5 => .forward,
        6 => .back,
        else => @panic("invalid recorded mouse button"),
    };
}

fn inputEventForRoc(roc_host: *RocHost, event: raylib.InputEvent) InputEventRecord {
    const Payload = abi.Update_for_hostArg1DevicesEventsPayload;
    return switch (event) {
        .key_pressed => |code| abiUnionPayload(InputEventRecord, .KeyPressed, "key_pressed", code),
        .key_released => |code| abiUnionPayload(InputEventRecord, .KeyReleased, "key_released", code),
        .button_pressed => |click| abiUnionPayload(InputEventRecord, .ButtonPressed, "button_pressed", @FieldType(Payload, "button_pressed"){
            ._0 = inputMouseButton(click.button),
            ._1 = .{ .x = click.position.x, .y = click.position.y },
        }),
        .button_released => |click| abiUnionPayload(InputEventRecord, .ButtonReleased, "button_released", @FieldType(Payload, "button_released"){
            ._0 = inputMouseButton(click.button),
            ._1 = .{ .x = click.position.x, .y = click.position.y },
        }),
        .wheel => |wheel| abiUnionPayload(InputEventRecord, .Wheel, "wheel", @FieldType(Payload, "wheel"){ .x = wheel.x, .y = wheel.y }),
        .text => |codepoint| blk: {
            var bytes: [4]u8 = undefined;
            const len = encodeInputScalar(codepoint, &bytes);
            const text = abi.RocStr.fromSlice(bytes[0..len], roc_host);
            break :blk abiUnionPayload(InputEventRecord, .Text, "text", text);
        },
    };
}

/// One cycle's ordered input events on their way to `update!`.
///
/// `list` is owned; handing it to Roc transfers it, exactly as a cycle's
/// dropped files are transferred.
const InputEventsList = struct {
    list: abi.RocListWith(InputEventRecord, true),
    overflowed: bool,
};

/// Copy this cycle's events into a Roc list, in delivery order.
///
/// The backend's scratch is overwritten by the next recorded event, so the
/// records are copied out here rather than borrowed. The count is already
/// bounded by `raylib.INPUT_EVENT_CAPACITY`; `overflowed` is the backend's
/// word that something past it was discarded, carried through unchanged so
/// an app that got a full list can tell whether it was the whole interval.
fn inputEventsSnapshot(roc_host: *RocHost, events: raylib.InputEvents) InputEventsList {
    if (events.events.len == 0) return .{ .list = abi.RocListWith(InputEventRecord, true).empty(), .overflowed = events.overflowed };

    var buffer: [raylib.INPUT_EVENT_CAPACITY]InputEventRecord = undefined;
    for (events.events, buffer[0..events.events.len]) |record, *slot| {
        slot.* = inputEventForRoc(roc_host, record);
    }
    return .{
        .list = abi.RocListWith(InputEventRecord, true).fromSlice(buffer[0..events.events.len], roc_host),
        .overflowed = events.overflowed,
    };
}

test "a quiet cycle delivers no events and reports no overflow" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    const sampled = inputEventsSnapshot(&roc_host, .{ .events = &.{}, .overflowed = false });
    defer sampled.list.deinit(&roc_host);
    try std.testing.expectEqual(@as(usize, 0), sampled.list.len());
    try std.testing.expect(!sampled.overflowed);
}

test "events are copied out in order and the list is released with the input" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    const records = [_]raylib.InputEvent{
        .{ .key_pressed = 65 },
        .{ .button_pressed = .{ .button = 0, .position = .{ .x = 12.5, .y = 34 } } },
        .{ .text = 0x20ac },
    };
    const sampled = inputEventsSnapshot(&roc_host, .{ .events = &records, .overflowed = false });
    try std.testing.expectEqual(@as(usize, 3), sampled.list.len());
    const items = sampled.list.items();
    try std.testing.expectEqual(.KeyPressed, items[0].tag);
    try std.testing.expectEqual(@as(u64, 65), items[0].payload_key_pressed());
    try std.testing.expectEqual(@as(f32, 12.5), items[1].payload_button_pressed()._1.x);
    try std.testing.expectEqual(@as(f32, 34), items[1].payload_button_pressed()._1.y);
    try std.testing.expectEqualStrings("€", items[2].payload_text().asSlice());
    // The testing allocator is what checks the release: an unbalanced
    // refcount is a leak or a double free here, not a no-op.
    sampled.list.deinit(&roc_host);

    // Overflow travels with the interval that overflowed.
    const full = inputEventsSnapshot(&roc_host, .{ .events = &records, .overflowed = true });
    defer full.list.deinit(&roc_host);
    try std.testing.expect(full.overflowed);
    try std.testing.expectEqual(@as(usize, 3), full.list.len());
}

test "typed click and wheel payloads retain every native mouse button and both coordinates" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const buttons = [_]abi.DeviceStateMouseButton{ .left, .right, .middle, .side, .extra, .forward, .back };
    for (buttons, 0..) |button, code| {
        const pressed = inputEventForRoc(&roc_host, .{ .button_pressed = .{ .button = code, .position = .{ .x = -1, .y = 2 } } });
        try std.testing.expectEqual(.ButtonPressed, pressed.tag);
        try std.testing.expectEqual(button, pressed.payload_button_pressed()._0);
        const released = inputEventForRoc(&roc_host, .{ .button_released = .{ .button = code, .position = .{ .x = 3, .y = -4 } } });
        try std.testing.expectEqual(.ButtonReleased, released.tag);
        try std.testing.expectEqual(button, released.payload_button_released()._0);
        try std.testing.expectEqual(@as(f32, 3), released.payload_button_released()._1.x);
        try std.testing.expectEqual(@as(f32, -4), released.payload_button_released()._1.y);
    }
    const wheel = inputEventForRoc(&roc_host, .{ .wheel = .{ .x = 0.5, .y = -1.25 } });
    try std.testing.expectEqual(.Wheel, wheel.tag);
    try std.testing.expectEqual(@as(f32, 0.5), wheel.payload_wheel().x);
    try std.testing.expectEqual(@as(f32, -1.25), wheel.payload_wheel().y);
}

test "a scripted cycle's events reach the snapshot list in delivery order" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    var input = InputState.init(&roc_host);
    defer input.deinit();
    defer resetVirtualInput();

    // Tap Escape, then type "hi", then hold S from this cycle: the script
    // order is the delivery order.
    const options = RuntimeOptions{ .key_script = "3:ESCAPE~+S", .text_script = "3:hi" };
    applyInputScripts(options, 3);
    const scripted_text = takeVirtualText().?;
    input.updateHeadless(.virtual);
    const snapshot = input.hostState(0, 0, .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0 }, scripted_text);
    defer snapshot.decref(&roc_host);

    try std.testing.expectEqual(.complete, snapshot.events_status);
    try std.testing.expectEqual(@as(usize, 5), snapshot.events.len());
    const items = snapshot.events.items();
    try std.testing.expectEqual(.KeyPressed, items[0].tag); // KeyPressed(Escape)
    try std.testing.expectEqual(@as(u64, 256), items[0].payload_key_pressed());
    try std.testing.expectEqual(.KeyReleased, items[1].tag); // KeyReleased(Escape)
    try std.testing.expectEqual(.Text, items[2].tag); // Text('h')
    try std.testing.expectEqualStrings("h", items[2].payload_text().asSlice());
    try std.testing.expectEqualStrings("i", items[3].payload_text().asSlice());
    try std.testing.expectEqual(.KeyPressed, items[4].tag); // KeyPressed(S): the held set changed
    try std.testing.expectEqual(@as(u64, 'S'), items[4].payload_key_pressed());
    // And the bits agree with the list.
    try std.testing.expectEqual(ffi.INPUT_PRESSED | ffi.INPUT_RELEASED, input.keys.list.items()[256]);
    try std.testing.expectEqual(ffi.INPUT_HELD | ffi.INPUT_PRESSED, input.keys.list.items()['S']);
}

/// One cycle's file drops on their way to `update!`.
///
/// `files` owns its strings; handing it to Roc transfers them, exactly as a
/// cycle's task results are transferred.
const DroppedFiles = struct {
    files: abi.RocList(DroppedFile),
    overflowed: bool,
};

/// Copy this cycle's dropped paths into Roc values, latching the pointer.
///
/// The window system owns the path strings and frees them the moment the drop
/// is released, so each one is copied into a `RocStr` here rather than
/// borrowed. Every file in one drop gets the same position: the pointer was in
/// one place when the drop landed, and that is the position the app is told
/// about.
///
/// What is counted is paths, not bytes: at most `raylib.DROPPED_FILES_CAPACITY`
/// of them cross in a cycle. Past that the extra paths are discarded and
/// `overflowed` is set, so an app that received half a drop can say so rather
/// than believing it got all of it.
/// The paths delivered as drops on the current cycle.
///
/// A drop is the user choosing a file for the app, so the app may turn a
/// dropped path into a handle -- but only one the host actually delivered,
/// and only while it is current. Keeping this cycle's paths lets
/// `accept_drop!` admit exactly those and refuse a string the app made up or
/// kept from an earlier cycle. Bounded by the drop capacity and replaced every
/// cycle, so it never grows.
const DropRegistry = struct {
    paths: [raylib.DROPPED_FILES_CAPACITY][]u8 = undefined,
    len: usize = 0,

    fn reset(self: *DropRegistry) void {
        for (self.paths[0..self.len]) |path| std.heap.smp_allocator.free(path);
        self.len = 0;
    }

    fn record(self: *DropRegistry, path: []const u8) void {
        if (self.len == self.paths.len) return;
        // A path that cannot be kept is simply not acceptable later: the drop
        // is still delivered as an observation.
        const copy = std.heap.smp_allocator.dupe(u8, path) catch return;
        self.paths[self.len] = copy;
        self.len += 1;
    }

    fn contains(self: *const DropRegistry, path: []const u8) bool {
        for (self.paths[0..self.len]) |delivered| {
            if (std.mem.eql(u8, delivered, path)) return true;
        }
        return false;
    }
};

var current_drops: DropRegistry = .{};

/// A `--host-drops` script, set for one app lifetime.
var active_drop_script: ?[]const u8 = null;

/// This cycle's scripted drops, delivered exactly as dropped files are: the
/// same record, the same registry, the same capacity. A path may not contain a
/// comma, which separates entries.
fn scriptedDropsSnapshot(roc_host: *RocHost, cycle: u64) DroppedFiles {
    current_drops.reset();
    const spec = active_drop_script orelse return .{ .files = abi.RocList(DroppedFile).empty(), .overflowed = false };
    var buffer: [raylib.DROPPED_FILES_CAPACITY]DroppedFile = undefined;
    var delivered: usize = 0;
    var overflowed = false;
    var segments = std.mem.splitScalar(u8, spec, ',');
    while (segments.next()) |segment| {
        const colon = std.mem.indexOfScalar(u8, segment, ':') orelse continue;
        const at = std.fmt.parseUnsigned(u64, segment[0..colon], 10) catch continue;
        if (at != cycle) continue;
        if (delivered == buffer.len) {
            overflowed = true;
            continue;
        }
        const path = segment[colon + 1 ..];
        traceSpecText(cycle, "drop", "path", path);
        buffer[delivered] = .{ .path = abi.RocStr.fromSlice(path, roc_host), .position = .{ .x = 0, .y = 0 } };
        current_drops.record(path);
        delivered += 1;
    }
    if (delivered == 0) return .{ .files = abi.RocList(DroppedFile).empty(), .overflowed = overflowed };
    return .{ .files = abi.RocList(DroppedFile).fromSlice(buffer[0..delivered], roc_host), .overflowed = overflowed };
}

fn droppedFilesSnapshot(
    roc_host: *RocHost,
    paths: []const [*:0]const u8,
    position: DroppedPosition,
) DroppedFiles {
    current_drops.reset();
    const capacity = raylib.DROPPED_FILES_CAPACITY;
    const overflowed = paths.len > capacity;
    const delivered = @min(paths.len, capacity);
    if (delivered == 0) return .{ .files = abi.RocList(DroppedFile).empty(), .overflowed = overflowed };

    var buffer: [raylib.DROPPED_FILES_CAPACITY]DroppedFile = undefined;
    for (paths[0..delivered], buffer[0..delivered]) |path, *slot| {
        const span = std.mem.span(path);
        slot.* = .{
            .path = abi.RocStr.fromSlice(span, roc_host),
            .position = position,
        };
        current_drops.record(span);
    }
    return .{
        .files = abi.RocList(DroppedFile).fromSlice(buffer[0..delivered], roc_host),
        .overflowed = overflowed,
    };
}

test "an ordinary cycle drops nothing and reports no overflow" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    const sampled = droppedFilesSnapshot(&roc_host, &.{}, .{ .x = 0, .y = 0 });
    defer sampled.files.deinit(&roc_host);
    try std.testing.expectEqual(@as(usize, 0), sampled.files.len());
    try std.testing.expect(!sampled.overflowed);
}

test "dropped paths are copied out and the field clears on the next cycle" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    // The second path is long enough to be a heap RocStr rather than a small
    // one, so the copy is a real allocation the testing allocator checks.
    const long_path = "/home/example/pictures/a-rather-long-name-for-a-dropped-image.png";
    const paths = [_][*:0]const u8{ "/home/example/one.png", long_path };
    const sampled = droppedFilesSnapshot(&roc_host, &paths, .{ .x = 12.5, .y = 34 });
    try std.testing.expectEqual(@as(usize, 2), sampled.files.len());
    try std.testing.expect(!sampled.overflowed);
    const items = sampled.files.items();
    try std.testing.expectEqualStrings("/home/example/one.png", items[0].path.asSlice());
    try std.testing.expectEqualStrings(long_path, items[1].path.asSlice());
    try std.testing.expectEqual(@as(f32, 12.5), items[1].position.x);
    try std.testing.expectEqual(@as(f32, 34), items[1].position.y);
    sampled.files.deinit(&roc_host);

    // The list is built from this cycle's paths and nothing else, so the next
    // cycle clears it rather than repeating the drop `update!` already saw.
    const next = droppedFilesSnapshot(&roc_host, &.{}, .{ .x = 12.5, .y = 34 });
    defer next.files.deinit(&roc_host);
    try std.testing.expectEqual(@as(usize, 0), next.files.len());
    try std.testing.expect(!next.overflowed);
}

test "a drop past the per-cycle cap is reported rather than silently truncated" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    var paths: [raylib.DROPPED_FILES_CAPACITY + 3][*:0]const u8 = undefined;
    for (&paths) |*slot| slot.* = "/home/example/drop.png";

    const sampled = droppedFilesSnapshot(&roc_host, &paths, .{ .x = 0, .y = 0 });
    defer sampled.files.deinit(&roc_host);
    try std.testing.expectEqual(raylib.DROPPED_FILES_CAPACITY, sampled.files.len());
    try std.testing.expect(sampled.overflowed);

    // Exactly at the cap is not an overflow: the app was given the whole drop.
    const exact = droppedFilesSnapshot(&roc_host, paths[0..raylib.DROPPED_FILES_CAPACITY], .{ .x = 0, .y = 0 });
    defer exact.files.deinit(&roc_host);
    try std.testing.expectEqual(raylib.DROPPED_FILES_CAPACITY, exact.files.len());
    try std.testing.expect(!exact.overflowed);
}

/// Sample the window for one cycle: logical drawing size, focus, minimization.
/// Whether the user asked to close is the cycle's own interval event, taken by
/// the loop and passed in; `Draw.Frame.read_size!` has none and passes false.
///
/// A headless run never opens a window, so every field is a fixed constant
/// rather than a raylib query -- `--host-headless` output has to be reproducible run
/// to run, and asking a window that does not exist would not be.
fn windowState(close_requested: bool) WindowSnapshot {
    // `headlessMode()`, not `active_headless`: unit tests reach this through
    // `Draw.Frame.read_size!`, and the test binary does not link raylib.
    if (headlessMode()) {
        return .{
            .size = .{ .width = headless_screen_width, .height = headless_screen_height },
            .focus = HEADLESS_WINDOW_FOCUS,
            .minimization = HEADLESS_WINDOW_MINIMIZATION,
            .close_requested = if (close_requested) .requested else .no_request,
        };
    }
    return .{
        .size = .{ .width = raylib.getScreenWidth(), .height = raylib.getScreenHeight() },
        .focus = if (raylib.isWindowFocused()) .focused else .unfocused,
        .minimization = if (raylib.isWindowMinimized()) .minimized else .not_minimized,
        .close_requested = if (close_requested) .requested else .no_request,
    };
}

/// Whether a `--host-close` script asks the window to close on `cycle`.
///
/// The script is comma-separated cycle numbers, already validated by the
/// parser. It stands in for the user clicking the close button between the
/// previous cycle and this one, in a headless or hidden run.
fn scriptedCloseRequest(script: ?[]const u8, cycle: u64) bool {
    const text = script orelse return false;
    var entries = std.mem.splitScalar(u8, text, ',');
    while (entries.next()) |entry| {
        const at = std.fmt.parseUnsigned(u64, entry, 10) catch continue;
        if (at == cycle) return true;
    }
    return false;
}

/// Whether `script` is a `--host-close` script: one or more cycle numbers,
/// separated by commas.
fn validCloseScript(script: []const u8) bool {
    if (script.len == 0) return false;
    var entries = std.mem.splitScalar(u8, script, ',');
    while (entries.next()) |entry| {
        _ = std.fmt.parseUnsigned(u64, entry, 10) catch return false;
    }
    return true;
}

test "a close script names the cycles a request arrives on" {
    try std.testing.expect(validCloseScript("3"));
    try std.testing.expect(validCloseScript("3,7,40"));
    try std.testing.expect(!validCloseScript(""));
    try std.testing.expect(!validCloseScript("3,"));
    try std.testing.expect(!validCloseScript("three"));
    try std.testing.expect(!validCloseScript("-1"));
    try std.testing.expect(scriptedCloseRequest("3,7", 3));
    try std.testing.expect(scriptedCloseRequest("3,7", 7));
    try std.testing.expect(!scriptedCloseRequest("3,7", 4));
    try std.testing.expect(!scriptedCloseRequest(null, 3));
}

test "the sampled window carries the cycle's close request and nothing else changes" {
    const previous = active_headless;
    active_headless = true;
    defer active_headless = previous;
    const quiet = windowState(false);
    const asked = windowState(true);
    try std.testing.expectEqual(.no_request, quiet.close_requested);
    try std.testing.expectEqual(.requested, asked.close_requested);
    try std.testing.expectEqual(quiet.size.width, asked.size.width);
    try std.testing.expectEqual(.focused, quiet.focus);
    try std.testing.expectEqual(quiet.focus, asked.focus);
    try std.testing.expectEqual(.not_minimized, quiet.minimization);
    try std.testing.expectEqual(quiet.minimization, asked.minimization);
}

fn printUsage() void {
    std.debug.print(
        \\usage: app [--host-headless] [--host-headless-frames=N] [--host-frames=N]
        \\           [--host-hidden] [--host-keys=SCRIPT] [--host-text=SCRIPT]
        \\           [--host-drops=SCRIPT] [--host-close=CYCLE[,CYCLE...]]
        \\           [--host-debug-allocator] [--host-stats-record]
        \\           [--host-stats-output=PATH]
        \\           [--host-stats-detail=summary|standard|full|debug]
        \\           [--host-stats-buffer-mib=N] [--host-stats-max-mib=N]
        \\           [--host-stats-payloads=none|hashed|full]
        \\           [--host-stats-full-buffer=drop|wait]
        \\           [app arguments...]
        \\
        \\  --host-frames=N   exit after N cycles of a real windowed run
        \\  --host-hidden     open the real window hidden (needs a display server)
        \\  --host-keys=SCRIPT  hold keys on given cycles, e.g. "3:S,4:LEFT+X,10:32";
        \\                      a ~ suffix taps the key inside that cycle instead
        \\                      of holding it, e.g. "3:ESCAPE~"
        \\  --host-text=SCRIPT  deliver typed text on given cycles, e.g. "2:ab,3:c"
        \\  --host-drops=SCRIPT  drop files on given cycles, e.g. "2:/tmp/a.png,2:/tmp/b.png"
        \\  --host-close=CYCLES  ask the window to close on given cycles, e.g. "30" or
        \\                      "30,90", as the close button would
        \\  --host-stats-record  record host statistics to an .rrstats database
        \\  --host-stats-output=PATH  choose the recording path (also enables recording)
        \\  --host-stats-detail=LEVEL  summary, standard (default), full, or debug
        \\  --host-stats-payloads=MODE  what trace payloads hold: none, hashed, or
        \\                      full; none by default, full in a headless or
        \\                      scripted run
        \\  --host-stats-full-buffer=MODE  drop or wait when the recorder buffer is
        \\                      full; drop by default, wait in a headless or
        \\                      scripted run
        \\  --host-stats-buffer-mib=N  bounded recorder memory (default 32 MiB)
        \\  --host-stats-max-mib=N  maximum recording size (default 4096 MiB)
        \\
    , .{});
}

const DEFAULT_STATS_BUFFER_MIB: u64 = 32;
const DEFAULT_STATS_MAX_MIB: u64 = 4096;
/// Keep launch configuration from reserving an operator-sized address space by
/// mistake. The recorder will allocate this pool in full before `init!`.
const MAX_STATS_BUFFER_MIB: u64 = 4096;

fn parsePositiveMib(flag: []const u8, value: []const u8, maximum: ?u64) !u64 {
    const mib = std.fmt.parseUnsigned(u64, value, 10) catch {
        std.debug.print("invalid {s} value: {s}\n", .{ flag, value });
        return error.InvalidArgument;
    };
    if (mib == 0 or (maximum != null and mib > maximum.?)) {
        if (maximum) |limit| {
            std.debug.print("{s} must be between 1 and {d}\n", .{ flag, limit });
        } else {
            std.debug.print("{s} must be greater than zero\n", .{flag});
        }
        return error.InvalidArgument;
    }
    _ = std.math.mul(u64, mib, 1024 * 1024) catch {
        std.debug.print("{s} is too large\n", .{flag});
        return error.InvalidArgument;
    };
    return mib;
}

/// The most keys one scripted cycle may hold down at once.
const KEY_SCRIPT_CAPACITY = 8;

const ScriptError = error{InvalidScript};

/// Decode one `--host-keys` token into a raylib key code.
///
/// A single printable character stands for the key that types it in the
/// ASCII-aligned part of raylib's keymap (`S`, `7`, ` `), a decimal number is a
/// raw key code, and a bare name covers the few keys with no character
/// (`LEFT`, `RIGHT`, `UP`, `DOWN`, `SPACE`, `ENTER`, `ESCAPE`, `TAB`).
fn parseScriptedKey(token: []const u8) ScriptError!u64 {
    if (token.len == 0) return error.InvalidScript;
    if (token.len == 1) {
        const c = std.ascii.toUpper(token[0]);
        if (c < 32 or c > 126) return error.InvalidScript;
        return c;
    }
    const named = .{
        .{ "SPACE", 32 },
        .{ "ENTER", 257 },
        .{ "TAB", 258 },
        .{ "ESCAPE", 256 },
        .{ "BACKSPACE", 259 },
        .{ "RIGHT", 262 },
        .{ "LEFT", 263 },
        .{ "DOWN", 264 },
        .{ "UP", 265 },
    };
    inline for (named) |entry| {
        if (std.ascii.eqlIgnoreCase(token, entry[0])) return entry[1];
    }
    return std.fmt.parseUnsigned(u64, token, 10) catch error.InvalidScript;
}

/// The segment of a script that applies to `cycle`, or null when none does.
///
/// A script is `cycle:payload` segments separated by commas. Only the cycles a
/// script names are scripted; every other cycle is handed back to hardware, so
/// a held-then-released key is expressible.
fn scriptSegment(spec: []const u8, cycle: u64) ScriptError!?[]const u8 {
    var segments = std.mem.splitScalar(u8, spec, ',');
    var found: ?[]const u8 = null;
    while (segments.next()) |segment| {
        if (segment.len == 0) return error.InvalidScript;
        const colon = std.mem.indexOfScalar(u8, segment, ':') orelse return error.InvalidScript;
        const at = std.fmt.parseUnsigned(u64, segment[0..colon], 10) catch return error.InvalidScript;
        const payload = segment[colon + 1 ..];
        if (payload.len == 0) return error.InvalidScript;
        if (at == cycle) found = payload;
    }
    return found;
}

/// What a `--host-keys` script does on one cycle.
///
/// `held` keys are down for the whole cycle: pressed on the first cycle that
/// names them, released on the first that does not. `taps` are pressed and
/// released inside the cycle, so the input sees both edges and no hold -- the
/// hardware case of a key that went down and up between two polls, which is
/// what a level-per-cycle script could never express.
const ScriptedKeys = struct {
    held: []const u64,
    taps: []const u64,
};

/// Scratch for one cycle of a key script.
const ScriptedKeyBuffers = struct {
    held: [KEY_SCRIPT_CAPACITY]u64 = undefined,
    taps: [KEY_SCRIPT_CAPACITY]u64 = undefined,
};

/// The suffix that turns a held key into a tap: `S~`.
///
/// Chosen for being inert unquoted in every shell the sweep runs under: cmd
/// does nothing with a `~`, PowerShell expands one only as a whole token, and
/// bash and zsh tilde-expand only a word that starts with it. `^` was the
/// first choice and is cmd's escape character, so `3:A^+B^` reached the host
/// as `3:A+B` on Windows -- a held pair instead of two taps -- silently.
const TAP_SUFFIX = '~';

/// The keys a `--host-keys` script holds and taps on `cycle`, or null when it
/// scripts nothing there.
fn scriptedKeysAtCycle(spec: []const u8, cycle: u64, out: *ScriptedKeyBuffers) ScriptError!?ScriptedKeys {
    const payload = (try scriptSegment(spec, cycle)) orelse return null;
    var tokens = std.mem.splitScalar(u8, payload, '+');
    var held: usize = 0;
    var taps: usize = 0;
    while (tokens.next()) |token| {
        // A bare suffix taps nothing; it is a typo, not a key.
        if (token.len == 1 and token[0] == TAP_SUFFIX) return error.InvalidScript;
        if (token.len > 1 and token[token.len - 1] == TAP_SUFFIX) {
            if (taps == out.taps.len) return error.InvalidScript;
            out.taps[taps] = try parseScriptedKey(token[0 .. token.len - 1]);
            taps += 1;
        } else {
            if (held == out.held.len) return error.InvalidScript;
            out.held[held] = try parseScriptedKey(token);
            held += 1;
        }
    }
    return .{ .held = out.held[0..held], .taps = out.taps[0..taps] };
}

/// Validate a whole script without running it, so a typo fails at startup
/// rather than silently scripting nothing.
fn validateScript(spec: []const u8, keys: bool) ScriptError!void {
    var segments = std.mem.splitScalar(u8, spec, ',');
    while (segments.next()) |segment| {
        if (segment.len == 0) return error.InvalidScript;
        const colon = std.mem.indexOfScalar(u8, segment, ':') orelse return error.InvalidScript;
        const at = std.fmt.parseUnsigned(u64, segment[0..colon], 10) catch return error.InvalidScript;
        if (segment[colon + 1 ..].len == 0) return error.InvalidScript;
        if (keys) {
            var scratch = ScriptedKeyBuffers{};
            _ = try scriptedKeysAtCycle(spec, at, &scratch);
        } else if (!std.unicode.utf8ValidateSlice(segment[colon + 1 ..])) {
            return error.InvalidScript;
        }
    }
}

test "fuzz parser input: validated key scripts have bounded cycle output" {
    for ([_][]const u8{ "", "0:A+LEFT~", "3:S,4:LEFT+X", "5:SPACE,5:TAB~", "8:UP+" }) |spec| {
        try expectKeyScriptFuzzProperties(spec);
    }
    try std.testing.fuzz({}, fuzzKeyScript, .{});
}

fn fuzzKeyScript(_: void, smith: *std.testing.Smith) !void {
    var bytes: [192]u8 = undefined;
    const len = smith.sliceWeightedBytes(&bytes, &.{
        .rangeAtMost(u8, 0, 255, 1),
        .rangeAtMost(u8, '0', '9', 3),
        .rangeAtMost(u8, 'A', 'Z', 2),
        .value(u8, ':', 3),
        .value(u8, '+', 3),
        .value(u8, ',', 3),
        .value(u8, '~', 2),
    });
    try expectKeyScriptFuzzProperties(bytes[0..len]);
    var spec: [160]u8 = undefined;
    const first = smith.valueRangeAtMost(u64, 0, 255);
    const second = smith.valueRangeAtMost(u64, 0, 255);
    const structured = try std.fmt.bufPrint(&spec, "{d}:A+LEFT~,{d}:TAB~", .{ first, second });
    try expectKeyScriptFuzzProperties(structured);
}

fn expectKeyScriptFuzzProperties(spec: []const u8) !void {
    validateScript(spec, true) catch return;
    var segments = std.mem.splitScalar(u8, spec, ',');
    while (segments.next()) |segment| {
        const colon = std.mem.indexOfScalar(u8, segment, ':') orelse return error.MissingValidatedCycle;
        const at = try std.fmt.parseUnsigned(u64, segment[0..colon], 10);
        var buffers: ScriptedKeyBuffers = .{};
        const decoded = (try scriptedKeysAtCycle(spec, at, &buffers)) orelse return error.MissingValidatedCycle;
        try std.testing.expect(decoded.held.len <= KEY_SCRIPT_CAPACITY);
        try std.testing.expect(decoded.taps.len <= KEY_SCRIPT_CAPACITY);
        try std.testing.expect(decoded.held.len + decoded.taps.len != 0);
    }
}

/// Apply this cycle's scripted keyboard and typed text, if any are scripted.
///
/// Called immediately before the cycle samples input, so a scripted key goes
/// through exactly the same derivation as a hardware one: held keys as the
/// level, taps as edges recorded inside the interval.
fn applyInputScripts(options: RuntimeOptions, cycle: u64) void {
    if (options.key_script) |spec| {
        var buffers = ScriptedKeyBuffers{};
        const scripted = scriptedKeysAtCycle(spec, cycle, &buffers) catch null;
        if (scripted) |keys| {
            traceSpecKeys(cycle, keys.held, keys.taps);
            spec_keys_scripted = true;
            applyVirtualKeys(true, keys.held);
            for (keys.taps) |code| {
                raylib.recordVirtualKeyEdge(code, .press);
                raylib.recordVirtualKeyEdge(code, .release);
            }
        } else {
            // The cycle after a scripted one hands the keyboard back, which
            // releases whatever the script held: a step as well.
            if (spec_keys_scripted) traceSpecKeys(cycle, &.{}, &.{});
            spec_keys_scripted = false;
            applyVirtualKeys(false, &.{});
        }
    }
    if (options.text_script) |spec| {
        const typed = scriptSegment(spec, cycle) catch null;
        if (typed) |text| {
            traceSpecText(cycle, "text", "text", text);
            applyVirtualUtf8(text);
        }
    }
}

/// The key script's step for one cycle: the raylib codes it holds down and
/// the ones it presses and releases inside the cycle. Both empty is the
/// script letting go.
fn traceSpecKeys(cycle: u64, held: []const u64, taps: []const u64) void {
    if (active_observatory == null) return;
    var buffer: [512]u8 = undefined;
    var json = TraceJson.init(&buffer);
    json.print("{{\"step\":\"keys\",\"cycle\":{d},\"via\":\"virtual_keyboard\",\"held\":[", .{cycle});
    for (held, 0..) |code, index| json.print("{s}{d}", .{ if (index == 0) "" else ",", code });
    json.raw("],\"taps\":[");
    for (taps, 0..) |code, index| json.print("{s}{d}", .{ if (index == 0) "" else ",", code });
    json.raw("]}");
    traceSpecStepPayload(cycle, json.text());
}

/// A scripted step whose one argument is text: typed text, or a dropped path.
fn traceSpecText(cycle: u64, comptime step: []const u8, comptime key: []const u8, text: []const u8) void {
    if (active_observatory == null) return;
    var buffer: [1024]u8 = undefined;
    var json = TraceJson.init(&buffer);
    json.print("{{\"step\":\"" ++ step ++ "\",\"cycle\":{d},\"" ++ key ++ "\":", .{cycle});
    json.string(text);
    json.raw("}");
    traceSpecStepPayload(cycle, json.text());
}

test "a text script validates UTF-8 before input is sampled" {
    try validateScript("3:¢€🎮", false);
    try std.testing.expectError(error.InvalidScript, validateScript("3:\xff", false));
}

test "a key script holds only the cycles it names" {
    var buffers = ScriptedKeyBuffers{};
    const spec = "3:S,4:LEFT+x,10:32";

    try std.testing.expect((try scriptedKeysAtCycle(spec, 0, &buffers)) == null);
    try std.testing.expectEqualSlices(u64, &.{'S'}, (try scriptedKeysAtCycle(spec, 3, &buffers)).?.held);
    try std.testing.expectEqualSlices(u64, &.{ 263, 'X' }, (try scriptedKeysAtCycle(spec, 4, &buffers)).?.held);
    try std.testing.expectEqualSlices(u64, &.{32}, (try scriptedKeysAtCycle(spec, 10, &buffers)).?.held);
    try std.testing.expect((try scriptedKeysAtCycle(spec, 5, &buffers)) == null);
    for (0..11) |cycle| {
        if (try scriptedKeysAtCycle(spec, cycle, &buffers)) |keys| {
            try std.testing.expectEqual(@as(usize, 0), keys.taps.len);
        }
    }
}

test "a ~ suffix scripts a tap rather than a hold" {
    var buffers = ScriptedKeyBuffers{};
    const spec = "3:ESCAPE~,4:S~+a+SPACE~";

    const escape = (try scriptedKeysAtCycle(spec, 3, &buffers)).?;
    try std.testing.expectEqual(@as(usize, 0), escape.held.len);
    try std.testing.expectEqualSlices(u64, &.{256}, escape.taps);

    const mixed = (try scriptedKeysAtCycle(spec, 4, &buffers)).?;
    try std.testing.expectEqualSlices(u64, &.{'A'}, mixed.held);
    try std.testing.expectEqualSlices(u64, &.{ 'S', 32 }, mixed.taps);

    // A bare ~ is a tap of nothing, which is a typo rather than a key.
    try std.testing.expectError(error.InvalidScript, scriptedKeysAtCycle("1:~", 1, &buffers));
    try std.testing.expectError(error.InvalidScript, validateScript("1:S+~", true));
    try validateScript(spec, true);
}

test "a malformed script is rejected rather than scripting nothing" {
    var buffers = ScriptedKeyBuffers{};
    try std.testing.expectError(error.InvalidScript, scriptedKeysAtCycle("3", 3, &buffers));
    try std.testing.expectError(error.InvalidScript, scriptedKeysAtCycle("3:", 3, &buffers));
    try std.testing.expectError(error.InvalidScript, scriptedKeysAtCycle("x:S", 3, &buffers));
    try std.testing.expectError(error.InvalidScript, scriptedKeysAtCycle("3:NOPE", 3, &buffers));
    try std.testing.expectError(error.InvalidScript, scriptedKeysAtCycle("3:NOPE~", 3, &buffers));
    try std.testing.expectError(error.InvalidScript, validateScript("3:S,", true));
    try validateScript("1:ab,2:c", false);
}

test "a scripted tap lands inside one cycle as a press and a release" {
    defer resetVirtualInput();
    const escape = 256;
    const options = RuntimeOptions{ .key_script = "2:S,3:ESCAPE~,4:S" };

    // Cycle 1 is not scripted: hardware, with nothing recorded.
    applyInputScripts(options, 1);
    try std.testing.expect(!virtual_keys_active);

    // Cycle 2 holds S, which is a press on the level.
    applyInputScripts(options, 2);
    raylib.updateKeyboardStateFrom(&virtual_key_down);
    try std.testing.expectEqual(ffi.INPUT_HELD | ffi.INPUT_PRESSED, raylib.getKeyState()['S']);

    // Cycle 3 taps Escape: both edges, never held, and S is released by the
    // level in the same cycle. That is what an app quitting on
    // `is_key_pressed(KeyEscape)` sees when the key went down and up between two
    // polls.
    applyInputScripts(options, 3);
    try std.testing.expect(virtual_keys_active);
    raylib.updateKeyboardStateFrom(&virtual_key_down);
    try std.testing.expectEqual(ffi.INPUT_PRESSED | ffi.INPUT_RELEASED, raylib.getKeyState()[escape]);
    try std.testing.expectEqual(ffi.INPUT_RELEASED, raylib.getKeyState()['S']);

    // The tap was consumed with its cycle.
    applyInputScripts(options, 4);
    raylib.updateKeyboardStateFrom(&virtual_key_down);
    try std.testing.expectEqual(@as(u8, 0), raylib.getKeyState()[escape]);
    try std.testing.expectEqual(ffi.INPUT_HELD | ffi.INPUT_PRESSED, raylib.getKeyState()['S']);
}

fn parseRuntimeOptions(allocator: std.mem.Allocator, argc: usize, argv: [*][*:0]u8) !RuntimeOptions {
    var options = RuntimeOptions{};
    const app_args = try allocator.alloc([*:0]u8, argc);
    errdefer allocator.free(app_args);

    var app_arg_count: usize = 0;
    if (argc > 0) {
        app_args[app_arg_count] = argv[0];
        app_arg_count += 1;
    }

    var i: usize = 1;
    while (i < argc) : (i += 1) {
        const arg = std.mem.span(argv[i]);
        if (std.mem.eql(u8, arg, "--host-headless")) {
            options.headless = true;
        } else if (std.mem.startsWith(u8, arg, "--host-headless-frames=")) {
            options.headless = true;
            const value = arg["--host-headless-frames=".len..];
            const frames = std.fmt.parseUnsigned(u64, value, 10) catch {
                std.debug.print("invalid --host-headless-frames value: {s}\n", .{value});
                return error.InvalidArgument;
            };
            if (frames == 0) {
                std.debug.print("--host-headless-frames must be greater than zero\n", .{});
                return error.InvalidArgument;
            }
            options.headless_frames = frames;
        } else if (std.mem.startsWith(u8, arg, "--host-frames=")) {
            const value = arg["--host-frames=".len..];
            const frames = std.fmt.parseUnsigned(u64, value, 10) catch {
                std.debug.print("invalid --host-frames value: {s}\n", .{value});
                return error.InvalidArgument;
            };
            if (frames == 0) {
                std.debug.print("--host-frames must be greater than zero\n", .{});
                return error.InvalidArgument;
            }
            options.frames = frames;
        } else if (std.mem.eql(u8, arg, "--host-hidden")) {
            options.hidden = true;
        } else if (std.mem.startsWith(u8, arg, "--host-keys=")) {
            const value = arg["--host-keys=".len..];
            validateScript(value, true) catch {
                std.debug.print("invalid --host-keys script: {s}\n", .{value});
                return error.InvalidArgument;
            };
            options.key_script = value;
        } else if (std.mem.startsWith(u8, arg, "--host-text=")) {
            const value = arg["--host-text=".len..];
            validateScript(value, false) catch {
                std.debug.print("invalid --host-text script: {s}\n", .{value});
                return error.InvalidArgument;
            };
            options.text_script = value;
        } else if (std.mem.startsWith(u8, arg, "--host-drops=")) {
            const value = arg["--host-drops=".len..];
            validateScript(value, false) catch {
                std.debug.print("invalid --host-drops script: {s}\n", .{value});
                return error.InvalidArgument;
            };
            options.drop_script = value;
        } else if (std.mem.startsWith(u8, arg, "--host-close=")) {
            const value = arg["--host-close=".len..];
            if (!validCloseScript(value)) {
                std.debug.print("invalid --host-close cycles: {s}\n", .{value});
                return error.InvalidArgument;
            }
            options.close_script = value;
        } else if (std.mem.eql(u8, arg, "--host-debug-allocator")) {
            options.debug_allocator = true;
        } else if (std.mem.eql(u8, arg, "--host-stats-record")) {
            options.record_stats = true;
        } else if (std.mem.startsWith(u8, arg, "--host-stats-output=")) {
            const value = arg["--host-stats-output=".len..];
            if (value.len == 0) {
                std.debug.print("--host-stats-output requires a path\n", .{});
                return error.InvalidArgument;
            }
            options.stats_output = value;
            options.record_stats = true;
        } else if (std.mem.startsWith(u8, arg, "--host-stats-detail=")) {
            const value = arg["--host-stats-detail=".len..];
            options.stats_detail = if (std.mem.eql(u8, value, "summary"))
                .summary
            else if (std.mem.eql(u8, value, "standard"))
                .standard
            else if (std.mem.eql(u8, value, "full"))
                .full
            else if (std.mem.eql(u8, value, "debug"))
                .debug
            else {
                std.debug.print("invalid --host-stats-detail value: {s}\n", .{value});
                return error.InvalidArgument;
            };
        } else if (std.mem.startsWith(u8, arg, "--host-stats-payloads=")) {
            const value = arg["--host-stats-payloads=".len..];
            options.stats_payloads = std.meta.stringToEnum(RuntimeOptions.StatsPayloads, value) orelse {
                std.debug.print("invalid --host-stats-payloads value: {s}\n", .{value});
                return error.InvalidArgument;
            };
        } else if (std.mem.startsWith(u8, arg, "--host-stats-full-buffer=")) {
            const value = arg["--host-stats-full-buffer=".len..];
            options.stats_wait = if (std.mem.eql(u8, value, "wait"))
                true
            else if (std.mem.eql(u8, value, "drop"))
                false
            else {
                std.debug.print("invalid --host-stats-full-buffer value: {s}\n", .{value});
                return error.InvalidArgument;
            };
        } else if (std.mem.startsWith(u8, arg, "--host-stats-buffer-mib=")) {
            options.stats_buffer_mib = try parsePositiveMib(
                "--host-stats-buffer-mib",
                arg["--host-stats-buffer-mib=".len..],
                MAX_STATS_BUFFER_MIB,
            );
        } else if (std.mem.startsWith(u8, arg, "--host-stats-max-mib=")) {
            options.stats_max_mib = try parsePositiveMib(
                "--host-stats-max-mib",
                arg["--host-stats-max-mib=".len..],
                null,
            );
        } else if (std.mem.eql(u8, arg, "--host-help")) {
            options.help = true;
        } else if (std.mem.startsWith(u8, arg, "--host-")) {
            std.debug.print("unknown host argument: {s}\n", .{arg});
            return error.InvalidArgument;
        } else {
            app_args[app_arg_count] = argv[i];
            app_arg_count += 1;
        }
    }
    options.app_args = app_args[0..app_arg_count];
    options.app_args_allocation = app_args;
    return options;
}

test "runtime options reserve host switches and preserve complete app argv" {
    var argv = [_][*:0]u8{
        @constCast("breakout"),
        @constCast("--record-demo"),
        @constCast("--host-headless"),
        @constCast("--host-headless-frames=7"),
        @constCast("--headless"),
    };
    const options = try parseRuntimeOptions(std.testing.allocator, argv.len, &argv);
    defer options.deinit(std.testing.allocator);

    try std.testing.expect(options.headless);
    try std.testing.expectEqual(@as(u64, 7), options.headless_frames);
    try std.testing.expectEqual(@as(usize, 3), options.app_args.len);
    try std.testing.expectEqualStrings("breakout", std.mem.span(options.app_args[0]));
    try std.testing.expectEqualStrings("--record-demo", std.mem.span(options.app_args[1]));
    try std.testing.expectEqualStrings("--headless", std.mem.span(options.app_args[2]));
}

test "runtime options carry the windowed sweep switches" {
    var argv = [_][*:0]u8{
        @constCast("pong"),
        @constCast("--host-frames=30"),
        @constCast("--host-hidden"),
        @constCast("--host-keys=3:S"),
        @constCast("--host-text=4:ab"),
        @constCast("--host-close=9,12"),
    };
    const options = try parseRuntimeOptions(std.testing.allocator, argv.len, &argv);
    defer options.deinit(std.testing.allocator);

    try std.testing.expect(!options.headless);
    try std.testing.expectEqual(@as(?u64, 30), options.frames);
    try std.testing.expect(options.hidden);
    try std.testing.expectEqualStrings("3:S", options.key_script.?);
    try std.testing.expectEqualStrings("4:ab", options.text_script.?);
    try std.testing.expectEqualStrings("9,12", options.close_script.?);
    try std.testing.expectEqual(@as(usize, 1), options.app_args.len);
}

test "runtime options parse Observatory flags and defaults" {
    var defaults_argv = [_][*:0]u8{ @constCast("app"), @constCast("--host-stats-record") };
    const defaults = try parseRuntimeOptions(std.testing.allocator, defaults_argv.len, &defaults_argv);
    defer defaults.deinit(std.testing.allocator);
    try std.testing.expect(defaults.record_stats);
    try std.testing.expect(defaults.stats_output == null);
    try std.testing.expectEqual(RuntimeOptions.StatsDetail.standard, defaults.stats_detail);
    try std.testing.expectEqual(DEFAULT_STATS_BUFFER_MIB, defaults.stats_buffer_mib);
    try std.testing.expectEqual(DEFAULT_STATS_MAX_MIB, defaults.stats_max_mib);

    var argv = [_][*:0]u8{
        @constCast("app"),
        @constCast("--host-stats-output=captures/run.rrstats"),
        @constCast("--host-stats-detail=full"),
        @constCast("--host-stats-buffer-mib=64"),
        @constCast("--host-stats-max-mib=512"),
        @constCast("app-argument"),
    };
    const options = try parseRuntimeOptions(std.testing.allocator, argv.len, &argv);
    defer options.deinit(std.testing.allocator);
    try std.testing.expect(options.record_stats);
    try std.testing.expectEqualStrings("captures/run.rrstats", options.stats_output.?);
    try std.testing.expectEqual(RuntimeOptions.StatsDetail.full, options.stats_detail);
    try std.testing.expectEqual(@as(u64, 64), options.stats_buffer_mib);
    try std.testing.expectEqual(@as(u64, 512), options.stats_max_mib);
    try std.testing.expectEqual(@as(usize, 2), options.app_args.len);
    try std.testing.expectEqualStrings("app-argument", std.mem.span(options.app_args[1]));
}

test "a run its user drives keeps no values and drops on a full buffer, and a harness run does neither" {
    const Case = struct { argv: []const []const u8, spec: bool, payloads: RuntimeOptions.StatsPayloads, wait: bool };
    const cases = [_]Case{
        // A user's own run, and a hidden window alone, drive nothing.
        .{ .argv = &.{"--host-stats-record"}, .spec = false, .payloads = .none, .wait = false },
        .{ .argv = &.{ "--host-stats-record", "--host-hidden" }, .spec = false, .payloads = .none, .wait = false },
        .{ .argv = &.{ "--host-stats-record", "--host-stats-payloads=full", "--host-stats-full-buffer=wait" }, .spec = false, .payloads = .full, .wait = true },
        // Each thing the harness can do to a run makes it a harness run.
        .{ .argv = &.{ "--host-stats-record", "--host-headless" }, .spec = true, .payloads = .full, .wait = true },
        .{ .argv = &.{ "--host-stats-record", "--host-frames=3" }, .spec = true, .payloads = .full, .wait = true },
        .{ .argv = &.{ "--host-stats-record", "--host-keys=1:A" }, .spec = true, .payloads = .full, .wait = true },
        .{ .argv = &.{ "--host-stats-record", "--host-text=1:a" }, .spec = true, .payloads = .full, .wait = true },
        .{ .argv = &.{ "--host-stats-record", "--host-drops=1:a.txt" }, .spec = true, .payloads = .full, .wait = true },
        .{ .argv = &.{ "--host-stats-record", "--host-close=1" }, .spec = true, .payloads = .full, .wait = true },
        // What the command line says wins either way.
        .{ .argv = &.{ "--host-stats-record", "--host-headless", "--host-stats-payloads=none", "--host-stats-full-buffer=drop" }, .spec = true, .payloads = .none, .wait = false },
        .{ .argv = &.{ "--host-stats-record", "--host-headless", "--host-stats-payloads=hashed" }, .spec = true, .payloads = .hashed, .wait = true },
    };
    for (cases) |case| {
        var argv: [8][*:0]u8 = undefined;
        argv[0] = @constCast("app");
        var owned: [8][:0]u8 = undefined;
        for (case.argv, 0..) |arg, index| {
            owned[index] = try std.testing.allocator.dupeSentinel(u8, arg, 0);
            argv[index + 1] = owned[index].ptr;
        }
        defer for (owned[0..case.argv.len]) |arg| std.testing.allocator.free(arg);
        const options = try parseRuntimeOptions(std.testing.allocator, @intCast(case.argv.len + 1), &argv);
        defer options.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.spec, options.specDriven());
        try std.testing.expectEqual(case.payloads, options.payloads());
        try std.testing.expectEqual(case.wait, options.waitWhenFull());
    }
}

test "runtime options reject invalid Observatory configuration" {
    inline for (.{
        "--host-stats-output=",
        "--host-stats-detail=verbose",
        "--host-stats-buffer-mib=0",
        "--host-stats-buffer-mib=4097",
        "--host-stats-max-mib=0",
        "--host-stats-max-mib=nope",
    }) |bad_arg| {
        var argv = [_][*:0]u8{ @constCast("app"), @constCast(bad_arg) };
        try std.testing.expectError(error.InvalidArgument, parseRuntimeOptions(std.testing.allocator, argv.len, &argv));
    }
}

test "runtime options reject malformed reserved host switches" {
    var argv = [_][*:0]u8{ @constCast("app"), @constCast("--host-unknown") };
    try std.testing.expectError(error.InvalidArgument, parseRuntimeOptions(std.testing.allocator, argv.len, &argv));

    var zero_windowed = [_][*:0]u8{ @constCast("app"), @constCast("--host-frames=0") };
    try std.testing.expectError(error.InvalidArgument, parseRuntimeOptions(std.testing.allocator, zero_windowed.len, &zero_windowed));

    var bad_keys = [_][*:0]u8{ @constCast("app"), @constCast("--host-keys=3") };
    try std.testing.expectError(error.InvalidArgument, parseRuntimeOptions(std.testing.allocator, bad_keys.len, &bad_keys));

    var bad_close = [_][*:0]u8{ @constCast("app"), @constCast("--host-close=soon") };
    try std.testing.expectError(error.InvalidArgument, parseRuntimeOptions(std.testing.allocator, bad_close.len, &bad_close));

    var zero_frames = [_][*:0]u8{ @constCast("app"), @constCast("--host-headless-frames=0") };
    try std.testing.expectError(error.InvalidArgument, parseRuntimeOptions(std.testing.allocator, zero_frames.len, &zero_frames));
}

fn finalExitCode(exit_code: i32) c_int {
    if (debug_or_expect_called.load(.acquire) and exit_code == 0) return 1;
    return exit_code;
}

fn initExitCode(err_code: i64) c_int {
    const code: i32 = if (err_code == 0) 1 else @intCast(err_code);
    return finalExitCode(code);
}

fn dropFinalModel(boxed_model: RocBox) void {
    if (boxed_model) |model| {
        if (TRACE_HOST) std.log.debug("[HOST] Dropping final model box=0x{x}", .{@intFromPtr(model)});
        drop_model_for_host(model);
    }
}

/// Transfer the host's current model reference into a Roc entrypoint.
///
/// `update_for_host` and `render_for_host` both consume their Box argument even
/// when they return `Err`, so clear the host slot before the call. Only an `Ok`
/// result installs a new owned model reference. `update` runs once per frame,
/// so this applies once per call rather than once per frame.
fn takeModel(boxed_model: *RocBox) RocBox {
    const transferred = boxed_model.*;
    boxed_model.* = null;
    return transferred;
}

/// Render-specific name for the model ownership-transfer helper.
const takeModelForRender = takeModel;

/// Callback cardinality for one fresh input.
///
/// Every host cycle transitions exactly once. Presentation is an independent
/// backend scheduling choice and is therefore either omitted or invoked once.
const CycleCallbackSchedule = struct {
    updates: u8 = 1,
    presentations: u8,

    fn forInput(presentation_scheduled: bool) CycleCallbackSchedule {
        return .{ .presentations = if (presentation_scheduled) 1 else 0 };
    }
};

/// Advance the model once for one fresh input.
///
/// Presentation is scheduled independently afterward, so an omitted frame
/// never causes the host to repeat or skip this transition.
fn updateOnce(boxed_model: *RocBox, input: InputFromHost) UpdateResult {
    // `update!` calls host effects directly, and spawns tasks through the
    // `Task.spawn!` effect, all inside this scope.
    const entry = TraceEntry.enter("update", 0, traceUpdateInputPayload(&input));
    // The order the finished tasks' messages reach the app is one of the
    // values that differs between runs, so each delivery is its own record.
    for (trace_pending_delivery) |task_id| _ = tracePoint(.standard, "task.delivered", task_id, "");
    trace_pending_delivery = &.{};
    const phase = PhaseScope.enter(.update);
    // Off unless ROC_RAY_ALLOC_STATS asked for metering; one branch per frame.
    const metered = allocMeterMark();
    const result = update_for_host(takeModel(boxed_model), input, active_io_authority);
    allocMeterRecordUpdate(metered);
    phase.leave();
    var outcome: [64]u8 = undefined;
    last_entry_end_seq = entry.leave(traceOutcomePayload(&outcome, result.tag == .Err, if (result.tag == .Err) result.payload_err() else 0, null));
    return result;
}

/// Apply the validated startup output directory once the window exists.
fn configureCapture(app_config: AppConfig) void {
    capture_session.reset();
    resetVirtualInput();

    capture_screenshot_pending = false;
    // The snapshot is freed before the budget is zeroed: a reset that only
    // forgot the reservation would leave the buffer behind for the next app
    // lifetime to read as if it were its own frame.
    releaseScreenSnapshot();
    screen_snapshot_requested = false;
    still_budget.reset();
    capture_recording_bytes = 0;
    capture_clock_offset_ns = 0;
    capture_clock_last_real_ns = 0;

    const dir = app_config.output_dir.asSlice();
    if (!storeCapturePath(&capture_output_dir, &capture_output_dir_len, dir)) unreachable;
}

/// Finalize an unfinished recording at shutdown.
///
/// Reaching the frame cap, calling `Capture.Writer.stop!`, and simply exiting all have
/// to produce a complete file, so every exit path funnels through here.
fn finalizeCapture() void {
    if (capture_session.status == .idle or
        capture_session.status == .finished)
    {
        // A recording stopped through `Capture.stop` has already closed its
        // container; this only guards against a sink left open some other way.
        _ = closeCaptureSink(true);
        return;
    }
    const frames = capture_session.captured_frames;
    const result = capture_session.stop();
    const close_result = closeCaptureSink(true);
    if (result != capture.err_none) {
        std.log.err("recording stopped early after {d} frame(s) (capture error {d})", .{ frames, result });
    } else if (close_result != capture.err_none) {
        std.log.err("could not finalize the recording after {d} frame(s) (capture error {d})", .{ frames, close_result });
    }
}

/// Report a monotonic clock that accounts for fixed-step recording.
///
/// While fixed-stepping we advance by exactly one step per frame and accumulate
/// how far that has taken us from raylib's clock, so `timestamp_nanos` stays
/// consistent with the `frame_time` values Roc saw and never jumps backwards
/// when a recording starts or stops.
fn captureAdjustedClock(real_ns: u64, fixed_step: ?f32) u64 {
    if (fixed_step) |dt| {
        const step_ns: i128 = @intFromFloat(@as(f64, dt) * 1_000_000_000.0);
        const real_delta: i128 = @as(i128, real_ns) - @as(i128, capture_clock_last_real_ns);
        capture_clock_offset_ns += step_ns - real_delta;
    }
    capture_clock_last_real_ns = real_ns;
    const adjusted = @as(i128, real_ns) + capture_clock_offset_ns;
    if (adjusted < 0) return 0;
    return @intCast(adjusted);
}

/// Read back and write anything this frame asked to capture.
///
/// Called from inside the drawing scope, immediately before `endDrawing`:
/// `EndDrawing` swaps the buffers, and reading the framebuffer after the swap
/// returns driver-dependent contents rather than the frame just drawn.
///
/// A downscaled recording is read back through the GPU chain, at the size it
/// keeps. Everything else -- a screenshot, an unscaled recording, or a frame
/// that wants both, since a screenshot is always full resolution -- takes a
/// single full-resolution readback and serves both from it.
fn serviceCaptureRequests() void {
    const wants_screenshot = capture_screenshot_pending;
    const wants_frame = capture_session.isActive() and capture_session.shouldCaptureFrame();

    // A frame that no `Screen` readback asked about drops the snapshot: the
    // per-frame readback exists only while an app is still reading pixels.
    const wants_snapshot = screen_snapshot_requested;
    screen_snapshot_requested = false;
    releaseScreenSnapshot();
    var snapshot_reservation = if (wants_snapshot)
        reserveScreenSnapshot(
            @intCast(@max(raylib.getRenderWidth(), 0)),
            @intCast(@max(raylib.getRenderHeight(), 0)),
        )
    else
        0;
    defer if (snapshot_reservation != 0) still_budget.release(snapshot_reservation);
    const can_snapshot = snapshot_reservation != 0;

    if (!wants_screenshot and !wants_frame and !can_snapshot) return;

    capture_screenshot_pending = false;

    // The glyph goes into the frame that is about to be presented as well as
    // into the file. That is invisible for the hidden-window case this exists
    // for; a visible window shows it alongside the real cursor.
    if (wants_frame and capture_session.cursor == capture.cursor_draw) {
        drawCaptureCursorOverlay();
    }

    // A downscaled recording only ever keeps a fraction of the framebuffer, so
    // shrink it on the GPU and read back the finished size. A screenshot wants
    // full resolution, so a frame that has both falls through to the
    // full-resolution readback and the CPU resize below rather than reading
    // twice.
    if (wants_frame and !wants_screenshot and !can_snapshot) {
        if (captureScaledFrame()) |scaled| {
            var frame = scaled;
            defer frame.deinit();
            writeRecordingFrame(frame);
            finishRecordingAtFrameCap();
            return;
        }
    }

    var image = raylib.captureFramebuffer() orelse {
        // A snapshot that could not be taken must not leave the previous
        // frame's pixels behind for the app to read as if they were this one's.
        if (can_snapshot) screen_snapshot.failure = capture.err_readback_failed;
        if (wants_frame) capture_session.fail(capture.err_out_of_memory);
        if (wants_screenshot) {
            if (screenshot_wait) |wait| {
                wait.err = capture.err_out_of_memory;
                wait.ready.set();
            }
        }
        return;
    };
    defer image.deinit();

    if (can_snapshot) {
        storeScreenSnapshot(image, snapshot_reservation);
        snapshot_reservation = 0;
    }

    if (wants_screenshot) {
        if (screenshot_wait) |wait| handOverScreenshot(wait, image);
    }

    if (!wants_frame) return;

    if (capture_session.width != image.width() or capture_session.height != image.height()) {
        image.resize(capture_session.width, capture_session.height);
    }

    writeRecordingFrame(image);
    finishRecordingAtFrameCap();
}

/// Copy the readback out for the task parked on `Capture.Writer.screenshot!`.
///
/// The pixels are copied rather than moved because the readback buffer belongs
/// to the graphics backend, which frees it on this thread as soon as the
/// drawing scope closes. A memcpy is the price of the encode happening
/// somewhere other than the frame thread.
fn handOverScreenshot(wait: *ScreenshotWait, image: raylib.CaptureImage) void {
    const source = image.pixels();
    const pixels = allocatorFromHost(activeHost()).alloc(u8, source.len) catch {
        wait.err = capture.err_out_of_memory;
        wait.ready.set();
        return;
    };
    @memcpy(pixels, source);
    wait.pixels = pixels;
    wait.width = image.width();
    wait.height = image.height();
    wait.ready.set();
}

/// Hand one captured frame, already at the recording's size, to its sink.
///
/// Recording frames still encode on this thread. Unlike a screenshot they are
/// part of a metered stream with its own dropped-frame accounting, and ordering
/// between frames is load-bearing for the GIF and WebM sinks.
fn writeRecordingFrame(image: raylib.CaptureImage) void {
    switch (capture_session.format) {
        capture.format_png => writeRecordingFramePng(image),
        capture.format_gif => writeRecordingFrameGif(image),
        capture.format_webm => writeRecordingFrameWebm(image),
        // `start!` already rejects unknown formats, so reaching here would mean
        // a known one had no sink.
        else => capture_session.fail(capture.err_unsupported_format),
    }
}

/// Finalize a recording that has just written its last permitted frame.
///
/// Reaching the frame cap finalizes the file, which is what `Capture.Writer.start!`
/// and `App.Config.recording` both promise. Without this a capped recording stays
/// `Active` forever, counts every later frame as dropped, and only reaches disk
/// when the process exits.
fn finishRecordingAtFrameCap() void {
    if (!capture_session.isActive() or !capture_session.reachedFrameCap()) return;
    _ = capture_session.stop();
    const closed = closeCaptureSink(true);
    if (closed != capture.err_none) {
        capture_session.status = .failed;
        capture_session.failure = closed;
    }
}

/// Read this frame through the GPU downscale chain, at the recording's size.
///
/// Returns null whenever the full-resolution readback has to run instead: an
/// unscaled recording, a GPU that would not give us the render targets, a
/// framebuffer smaller than the recording asked for, or a readback that failed.
///
/// The chain is not exposed to the caller. Encoding a frame can reach the frame
/// cap, which finalizes the recording and releases the chain, so a borrowed
/// pointer to it would not survive the write it was fetched for.
fn captureScaledFrame() ?raylib.CaptureImage {
    const downscaler = activeCaptureDownscaler() orelse return null;
    if (downscaler.readFrame()) |scaled| return scaled;

    // The chain built but could not be read. Drop it and take the
    // full-resolution path for this frame and every later one, rather than
    // losing frames to a GPU problem we cannot diagnose here.
    releaseCaptureDownscaler();
    capture_downscale_unavailable = true;
    return null;
}

/// The GPU downscaler for the active recording, built or rebuilt on demand.
///
/// Returns null whenever the full-resolution readback is the right answer: an
/// unscaled recording, a GPU that would not give us the render targets, or a
/// framebuffer smaller than the recording asked for.
fn activeCaptureDownscaler() ?*raylib.CaptureDownscaler {
    if (capture_downscale_unavailable) return null;

    const plan = capture.planDownscale(
        @intCast(@max(currentRenderWidth(), 1)),
        @intCast(@max(currentRenderHeight(), 1)),
        capture_session.width,
        capture_session.height,
    ) orelse return null;

    if (capture_downscaler) |*existing| {
        if (existing.matches(plan)) return existing;
        // The window resized, or this is a second recording at a different
        // scale. Reusing the old targets would hand the encoder frames of the
        // wrong size, so rebuild rather than adapt.
        releaseCaptureDownscaler();
    }

    capture_downscaler = raylib.CaptureDownscaler.init(plan) orelse {
        capture_downscale_unavailable = true;
        return null;
    };
    return &capture_downscaler.?;
}

/// Release the downscale render targets, if any are held.
///
/// Requires a live GL context, so every caller has to run while the window is
/// still open.
fn releaseCaptureDownscaler() void {
    if (capture_downscaler) |*existing| existing.deinit();
    capture_downscaler = null;
}

/// Encode one frame into the open WebM file.
fn writeRecordingFrameWebm(image: raylib.CaptureImage) void {
    if (!capture_webm_open) {
        capture_session.fail(capture.err_encode_failed);
        return;
    }
    capture_webm.addFrame(image.pixels()) catch |err| {
        capture_session.fail(vp8ErrorCode(err));
        return;
    };
    capture_recording_bytes = capture_webm.bytesWritten();
}

/// Composite the pointer glyph for a recording that asked for one.
///
/// Uses the virtual pointer when one is active and the hardware pointer
/// otherwise, so a recording of real interaction also shows a cursor.
/// How many retired resources may be destroyed at the end of one frame.
///
/// Each destruction is a driver or audio-device call, so a model that dropped
/// two hundred textures in one transition would otherwise stall the frame it
/// happened to be dropped in. Sixteen is comfortably more than an app churns
/// per frame in steady state, and the rest simply waits for the next one.
const MAX_RESOURCE_RETIREMENTS_PER_FRAME: usize = 16;

/// Destroy resources whose last Roc reference has gone, up to a budget.
///
/// Called at frame end so pure `update` only retires references; GPU and audio
/// destruction remains in the effectful host loop.
fn drainRetiredResources() void {
    drainRetiredResourcesUpTo(MAX_RESOURCE_RETIREMENTS_PER_FRAME);
}

/// Destroy up to `limit` retired resources across every heap.
fn drainRetiredResourcesUpTo(limit: usize) void {
    var budget = limit;
    budget -= tcp_connection_heap.drainRetired(budget);
    budget -= tcp_listener_heap.drainRetired(budget);
    budget -= udp_socket_heap.drainRetired(budget);
    // Statements before connections: a connection whose statements are gone
    // closes outright instead of becoming a zombie that lingers a frame.
    budget -= sqlite_effect.stmt_heap.drainRetired(budget);
    // One connection per drain. Closing may checkpoint a WAL file, which is
    // real disk work, and this runs on the frame thread; `Sqlite.Database.close!` is
    // how an app pays a large one on a task instead.
    budget -= sqlite_effect.db_heap.drainRetired(@min(budget, 1));
    budget -= store_heap.drainRetired(budget);
    budget -= directory_cursor_heap.drainRetired(budget);
    budget -= file_bytes_heap.drainRetired(budget);
    budget -= prepared_text_heap.drainRetired(budget);
    budget -= shader_heap.drainRetired(budget);
    budget -= render_texture_heap.drainRetired(budget);
    budget -= texture_heap.drainRetired(budget);
    budget -= font_heap.drainRetired(budget);
    if (pcm_queue.isEmpty()) budget -= pcm_heap.drainRetired(budget);
    budget -= music_heap.drainRetired(budget);
    budget -= sound_heap.drainRetired(budget);
}

fn drawCaptureCursorOverlay() void {
    const position = if (virtual_mouse_active)
        raylib.Vec2{ .x = virtual_mouse_x, .y = virtual_mouse_y }
    else
        raylib.getMousePosition();
    const pressed = if (virtual_mouse_active)
        virtual_mouse_buttons[0]
    else
        raylib.getMouseButtonState()[0] & ffi.INPUT_HELD != 0;
    raylib.drawCaptureCursor(position.x, position.y, pressed, 1);
}

/// Write one frame of a PNG-sequence recording.
fn writeRecordingFramePng(image: raylib.CaptureImage) void {
    var frame_path: [capture.path_capacity]u8 = undefined;
    const path = framePathForIndex(
        &frame_path,
        capture_recording_path[0..capture_recording_path_len],
        capture_session.captured_frames - 1,
    ) orelse {
        capture_session.fail(capture.err_write_failed);
        return;
    };

    var written: u64 = 0;
    const result = writeCaptureImage(image, path, &written);
    if (result != capture.err_none) {
        capture_session.fail(result);
        return;
    }
    capture_recording_bytes +|= written;
}

/// Append one frame to the open GIF.
fn writeRecordingFrameGif(image: raylib.CaptureImage) void {
    if (!capture_gif_open) {
        capture_session.fail(capture.err_encode_failed);
        return;
    }
    capture_gif.addFrame(image.pixels()) catch |err| {
        capture_session.fail(captureErrorCode(err));
        return;
    };
    capture_recording_bytes = capture_gif.bytesWritten();
}

/// Call `render!` in the render phase.
///
/// Narrower than the drawing scope on purpose: capture services its requests
/// after `render!` returns and draws its own cursor overlay directly through
/// raylib, which is host business and not an app draw call.
fn callRender(boxed_model: RocBox) RocResult {
    const entry = TraceEntry.enter("render", 0, "");
    const phase = PhaseScope.enter(.render);
    const result = render_for_host(boxed_model);
    phase.leave();
    var outcome: [80]u8 = undefined;
    // Draw effects are individual rows only at full detail. At every level
    // this count says how many there were, so none is left out silently.
    last_entry_end_seq = entry.leave(traceOutcomePayload(&outcome, result.isErr(), if (result.isErr()) result.getErr() else 0, observatory_draw_calls));
    return result;
}

const BackendFrameTiming = struct {
    render_callback_started_ns: i96 = 0,
    render_callback_ns: u64 = 0,
    begin_drawing_ns: u64 = 0,
    host_submission_ns: u64 = 0,
    end_drawing_ns: u64 = 0,
};

var observatory_backend_timing: BackendFrameTiming = .{};

/// Run one Roc render call inside the host-owned raylib frame scope.
/// `defer` closes the frame for both `Ok` and `Err` results.
fn renderFrame(boxed_model: RocBox) RocResult {
    observatory_backend_timing = .{};
    if (active_headless) {
        const callback_start = observatoryMeasurementStart();
        observatory_backend_timing.render_callback_started_ns = callback_start;
        const result = callRender(boxed_model);
        observatory_backend_timing.render_callback_ns = observatoryMeasurementElapsed(callback_start);
        return result;
    }

    var started = observatoryMeasurementStart();
    raylib.beginDrawing();
    observatory_backend_timing.begin_drawing_ns = observatoryMeasurementElapsed(started);
    started = observatoryMeasurementStart();
    observatory_backend_timing.render_callback_started_ns = started;
    const result = callRender(boxed_model);
    observatory_backend_timing.render_callback_ns = observatoryMeasurementElapsed(started);
    started = observatoryMeasurementStart();
    serviceCaptureRequests();
    observatory_backend_timing.host_submission_ns = observatoryMeasurementElapsed(started);
    started = observatoryMeasurementStart();
    // raylib's EndDrawing performs submission, buffer swap, and any configured
    // frame wait as one opaque call. Timing it is honest; splitting it into
    // presentation and pacing would not be.
    raylib.endDrawing();
    observatory_backend_timing.end_drawing_ns = observatoryMeasurementElapsed(started);
    return result;
}

fn withDrawingScope(
    context: anytype,
    comptime begin_fn: anytype,
    comptime render_fn: anytype,
    comptime end_fn: anytype,
) @typeInfo(@TypeOf(render_fn)).@"fn".return_type.? {
    begin_fn(context);
    defer end_fn(context);
    return render_fn(context);
}

test "drawing scope ends after its render result is produced" {
    const Probe = struct {
        events: [3]u8 = undefined,
        count: usize = 0,

        fn record(self: *@This(), event: u8) void {
            self.events[self.count] = event;
            self.count += 1;
        }

        fn begin(self: *@This()) void {
            self.record(1);
        }

        fn render(self: *@This()) u8 {
            self.record(2);
            return 42;
        }

        fn end(self: *@This()) void {
            self.record(3);
        }
    };

    var probe = Probe{};
    const result = withDrawingScope(&probe, Probe.begin, Probe.render, Probe.end);

    try std.testing.expectEqual(@as(u8, 42), result);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, probe.events[0..probe.count]);
}

const VirtualMouse = @FieldType(abi.HostCapture_set_virtual_mouseArgs, "arg0");
const VirtualMouseState = @typeInfo(@TypeOf(VirtualMouse.payload_virtual)).@"fn".return_type.?;

fn setTestVirtualMouse(roc_host: *RocHost, state: VirtualMouseState) void {
    hostedCaptureSetVirtualMouse(roc_host, .{
        .arg0 = abiUnionPayload(VirtualMouse, .Virtual, "virtual", state),
    });
}

test "a virtual pointer derives movement deltas across frames" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    defer {
        virtual_mouse_active = false;
        virtual_mouse_has_last = false;
    }

    setTestVirtualMouse(&roc_host, .{
        .x = 100,
        .y = 50,
        .held = abi.RocListWith(u64, false).empty(),
        .wheel = 0,
    });
    // The first virtual frame has nothing to measure against, so it must not
    // report a jump from wherever the pointer happened to be before.
    try std.testing.expectEqual(@as(f32, 0), virtualMouseDelta().x);
    try std.testing.expectEqual(@as(f32, 0), virtualMouseDelta().y);
    recordVirtualMousePosition();

    setTestVirtualMouse(&roc_host, .{
        .x = 130,
        .y = 45,
        .held = abi.RocListWith(u64, false).empty(),
        .wheel = 0,
    });
    try std.testing.expectEqual(@as(f32, 30), virtualMouseDelta().x);
    try std.testing.expectEqual(@as(f32, -5), virtualMouseDelta().y);
}

test "releasing the virtual pointer clears its buttons and history" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    setTestVirtualMouse(&roc_host, .{
        .x = 10,
        .y = 10,
        .held = abi.RocListWith(u64, false).fromSlice(&.{ 0, 1, 6 }, &roc_host),
        .wheel = 2,
    });
    try std.testing.expect(virtual_mouse_active);
    try std.testing.expect(virtual_mouse_buttons[0]);
    // Index 1 is raylib's right button, 2 is middle.
    try std.testing.expect(virtual_mouse_buttons[1]);
    try std.testing.expect(!virtual_mouse_buttons[2]);
    try std.testing.expect(virtual_mouse_buttons[6]);
    recordVirtualMousePosition();

    hostedCaptureSetVirtualMouse(&roc_host, .{ .arg0 = .{ .tag = .Hardware, .payload = undefined } });
    try std.testing.expect(!virtual_mouse_active);
    try std.testing.expect(!virtual_mouse_has_last);
    try std.testing.expect(!virtual_mouse_buttons[0]);
    try std.testing.expectEqual(@as(f32, 0), virtual_mouse_wheel);
}

test "a virtual held key is pressed once and then merely down" {
    // raylib's KEY_SPACE. The packed state list is indexed by key code, so
    // this is both the code the app scripts and the slot it lands in.
    const space = 32;
    defer resetVirtualInput();

    applyVirtualKeys(true, &.{space});
    raylib.updateKeyboardStateFrom(&virtual_key_down);
    try std.testing.expectEqual(ffi.INPUT_HELD | ffi.INPUT_PRESSED, raylib.getKeyState()[space]);

    // Held across a second frame: still down, but no longer a press. An app
    // acting on `is_key_pressed` must act exactly once.
    raylib.updateKeyboardStateFrom(&virtual_key_down);
    try std.testing.expectEqual(ffi.INPUT_HELD, raylib.getKeyState()[space]);

    applyVirtualKeys(true, &.{});
    raylib.updateKeyboardStateFrom(&virtual_key_down);
    try std.testing.expectEqual(ffi.INPUT_RELEASED, raylib.getKeyState()[space]);

    raylib.updateKeyboardStateFrom(&virtual_key_down);
    try std.testing.expectEqual(@as(u8, 0), raylib.getKeyState()[space]);
}

test "releasing the virtual keyboard drops every held key" {
    defer resetVirtualInput();

    applyVirtualKeys(true, &.{ 32, 65 });
    try std.testing.expect(virtual_keys_active);
    try std.testing.expect(virtual_key_down[32]);
    try std.testing.expect(virtual_key_down[65]);

    applyVirtualKeys(false, &.{});
    try std.testing.expect(!virtual_keys_active);
    try std.testing.expect(!virtual_key_down[32]);
    try std.testing.expect(!virtual_key_down[65]);
}

test "a key code past the packed state list is dropped rather than written" {
    defer resetVirtualInput();

    applyVirtualKeys(true, &.{ffi.KEY_COUNT + 10});
    for (virtual_key_down) |down| try std.testing.expect(!down);
}

test "scripted text is delivered once and its overflow is reported" {
    defer resetVirtualInput();

    applyVirtualUtf8("hi");
    const short = takeVirtualText().?;
    try std.testing.expectEqualSlices(u32, &.{ 'h', 'i' }, short.codepoints);
    try std.testing.expect(!short.overflowed);
    // Gone on the next frame: real characters arrive once, not every frame
    // until something else is typed.
    try std.testing.expect(takeVirtualText() == null);

    var long: [raylib.TEXT_INPUT_CAPACITY + 4]u8 = @splat('x');
    long[0] = 'a';
    applyVirtualUtf8(&long);
    const delivered = takeVirtualText().?;
    try std.testing.expectEqual(raylib.TEXT_INPUT_CAPACITY, delivered.codepoints.len);
    try std.testing.expectEqual(@as(u32, 'a'), delivered.codepoints[0]);
    try std.testing.expect(delivered.overflowed);

    // Exactly the capacity is not an overflow: everything typed arrived.
    applyVirtualUtf8(long[0..raylib.TEXT_INPUT_CAPACITY]);
    try std.testing.expect(!takeVirtualText().?.overflowed);
}

test "taking a model for render clears the host-owned reference" {
    const model: *anyopaque = @ptrFromInt(@alignOf(usize));
    var boxed_model: RocBox = model;

    try std.testing.expectEqual(model, takeModelForRender(&boxed_model));
    try std.testing.expectEqual(null, boxed_model);
}

test "each update call takes the model afresh so one reference stays live" {
    // Every update call consumes its Box, so the host must take the model
    // afresh each time; reusing the slot would hand out a stale reference.
    var boxed_model: RocBox = @ptrFromInt(@alignOf(usize));

    var call: usize = 0;
    while (call < 4) : (call += 1) {
        const taken = takeModel(&boxed_model);
        try std.testing.expect(taken != null);
        try std.testing.expectEqual(null, boxed_model);
        boxed_model = taken;
    }

    try std.testing.expect(boxed_model != null);
}

var test_callback_drops: usize = 0;

fn testCallbackCall(
    roc_host: *RocHost,
    callback_capture: ?[*]u8,
    arg: ?[*]const u8,
    result: ?[*]u8,
    reuse: ?[*]u8,
    context: *?*const anyopaque,
) callconv(.c) void {
    _ = roc_host;
    _ = callback_capture;
    _ = arg;
    _ = result;
    _ = reuse;
    context.* = null;
    unreachable;
}

fn testCallbackDrop(callback_capture: ?[*]u8, roc_host: *RocHost) callconv(.c) void {
    _ = callback_capture;
    _ = roc_host;
    test_callback_drops += 1;
}

fn testCallback(roc_host: *RocHost) abi.RocErasedCallable {
    return abi.rocErasedCallableAllocate(roc_host, &testCallbackCall, &testCallbackDrop, 0);
}

test "finished task messages become one Roc list, and an idle input allocates none" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    var idle = TaskResultStaging{};
    const empty = idle.take(&roc_host);
    try std.testing.expectEqual(@as(usize, 0), empty.items().len);
    empty.decref(&roc_host);
    idle.release(&roc_host);

    var staging = TaskResultStaging{};
    staging.append(&roc_host, testCallback(&roc_host));
    staging.append(&roc_host, testCallback(&roc_host));
    try std.testing.expectEqual(@as(usize, 2), staging.count());

    // The list belongs to Roc after this, so the staging area must not free the
    // same thunks a second time -- and anything staged afterwards is a message
    // for the *next* input, not this one.
    const list = staging.take(&roc_host);
    try std.testing.expectEqual(@as(usize, 2), list.items().len);
    try std.testing.expectEqual(@as(usize, 0), staging.count());

    // Stands in for Roc consuming the input.
    test_callback_drops = 0;
    for (list.allocationItems()) |item| item.decref(&roc_host);
    list.decref(&roc_host);
    try std.testing.expectEqual(@as(usize, 2), test_callback_drops);

    staging.append(&roc_host, testCallback(&roc_host));
    try std.testing.expectEqual(@as(usize, 1), staging.count());
    staging.release(&roc_host);
}

test "task message staging pressure uses scalar occupancy and no platform cap" {
    const previous_cycle = observatory_cycle;
    defer observatory_cycle = previous_cycle;
    observatory_cycle = 19;
    const reserved = taskStagingQueueEvent(.reserve, 1, 4, 7, 100, 145);
    try std.testing.expectEqual(@as(u64, 19), reserved.cycle);
    try std.testing.expectEqual(@as(u8, 0), reserved.kind);
    try std.testing.expectEqual(@as(u64, 7), reserved.subject_id);
    try std.testing.expectEqual(@as(u64, 0), reserved.parent_id);
    try std.testing.expectEqual(@as(u64, 45), reserved.duration_ns);
    try std.testing.expectEqual(@as(u64, 4), reserved.value_a);
    try std.testing.expectEqual(@as(u64, 1), reserved.value_b);
    try std.testing.expectEqualStrings("task staged messages", reserved.name);

    const released = taskStagingQueueEvent(.release, 4, 0, 7, 100, 160);
    try std.testing.expectEqual(@as(u8, 1), released.kind);
    try std.testing.expectEqual(@as(u64, 4), released.value_b);
    try std.testing.expectEqual(@as(u64, 60), released.duration_ns);
}

test "a task message staged but never delivered is released at shutdown" {
    // The app exited on the frame a task finished on. Nothing carried the
    // message to Roc, so staging owns the only reference and has to drop it.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    var staging = TaskResultStaging{};
    staging.append(&roc_host, testCallback(&roc_host));
    test_callback_drops = 0;
    staging.release(&roc_host);
    try std.testing.expectEqual(@as(usize, 1), test_callback_drops);
    try std.testing.expectEqual(@as(usize, 0), staging.count());
}

/// A task body for the pump tests: an ordinary Zig thunk where the app would
/// have a Roc closure.
///
/// The pointer travels as the erased callable and comes back out of
/// `takeFinished` as the result, so these tests measure the scheduling and
/// nothing else -- no interpreter, no Roc values, no refcounts.
const TestTaskBody = struct {
    call: *const fn (*TestTaskBody) void,
    socket: *udp_effect.Socket,
    /// True once the coroutine has run at all, which is how a test tells
    /// "parked in the receive" from "never started".
    started: bool = false,
    err: u8 = 0,
    datagrams: usize = 0,
    bytes: [64]u8 = undefined,
    len: usize = 0,

    fn erased(self: *TestTaskBody) tasks_mod.TaskResult {
        return @ptrCast(self);
    }
};

/// Wait for one datagram, exactly as `hostedUdpReceive` does, and record it.
fn testTaskReceive(body: *TestTaskBody) void {
    body.started = true;
    var slices: std.ArrayList(udp_effect.Slice) = .empty;
    defer slices.deinit(std.testing.allocator);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(std.testing.allocator);

    switch (udp_effect.receive(body.socket, .fromMilliseconds(2000), 8, &slices, &payload, std.testing.allocator)) {
        .ok => |batch| {
            body.datagrams = batch.slices.len;
            if (batch.slices.len == 0) return;
            const first = batch.slices[0];
            body.len = @min(first.len, body.bytes.len);
            @memcpy(body.bytes[0..body.len], batch.payload[first.start..][0..body.len]);
        },
        .err => |code| body.err = code,
    }
}

/// The task registry with the Roc entry points replaced by `TestTaskBody`.
const TestTaskHooks = struct {
    pub fn enterTaskPhase(_: u64) void {
        active_phase = .task;
    }
    pub fn leaveTaskPhase(_: u64) void {
        active_phase = .idle;
    }
    pub fn runTask(run: abi.RocErasedCallable) tasks_mod.TaskResult {
        const body: *TestTaskBody = @ptrCast(@alignCast(run.?));
        body.call(body);
        return run;
    }
    pub fn dropResult(result: tasks_mod.TaskResult) void {
        // The test owns the body; nothing here allocated it.
        _ = result;
    }
};

const TestTasks = tasks_mod.Tasks(TestTaskHooks);

/// Two bound loopback sockets on ephemeral ports, for the pump tests.
const TestSocketPair = struct {
    sender: udp_effect.Socket,
    receiver: udp_effect.Socket,

    fn open() !TestSocketPair {
        const loopback: u32 = 0x7f000001;
        const sender = switch (udp_effect.bind(loopback, 0)) {
            .ok => |socket| socket,
            .err => |code| {
                std.debug.print("bind failed with code {d}\n", .{code});
                return error.BindFailed;
            },
        };
        var pair = TestSocketPair{ .sender = sender, .receiver = undefined };
        pair.receiver = switch (udp_effect.bind(loopback, 0)) {
            .ok => |socket| socket,
            .err => |code| {
                pair.sender.inner.close();
                std.debug.print("bind failed with code {d}\n", .{code});
                return error.BindFailed;
            },
        };
        return pair;
    }

    fn close(self: *TestSocketPair) void {
        self.sender.inner.close();
        self.receiver.inner.close();
    }

    /// Send one datagram and return once the kernel is holding it.
    ///
    /// The precondition the pump tests are about is "a datagram the kernel
    /// already has", not "a datagram handed to `sendto` a moment ago". The
    /// two coincide on Linux loopback and need not anywhere else: a stack
    /// that finishes delivery after `sendto` returns would leave the one
    /// pump under test polling an empty socket, and the test would be
    /// measuring the network stack rather than the scheduler. Waiting for
    /// readability is what makes the precondition established rather than
    /// assumed.
    fn ping(self: *TestSocketPair) !void {
        try std.testing.expectEqual(
            @as(u8, 0),
            udp_effect.send(&self.sender, self.receiver.local_ip, self.receiver.local_port, "ping"),
        );
        try self.waitReadable();
    }

    /// Block this thread until the receiver has a datagram to read.
    ///
    /// Deliberately `poll` rather than anything of zio's: the event loop is
    /// exactly what must not run here, because a pump is the only thing
    /// allowed to advance the task under test.
    fn waitReadable(self: *TestSocketPair) !void {
        var fds = [_]zio.os.net.pollfd{.{
            .fd = self.receiver.inner.handle,
            .events = zio.os.net.POLL.IN,
            .revents = 0,
        }};
        // A loopback datagram the kernel has already accepted, so anything
        // but "at once" means a broken machine. The deadline is here so a
        // broken one fails instead of hanging.
        const ready = zio.os.net.poll(&fds, 1000) catch |err| {
            std.debug.print("poll on the receiver failed: {s}\n", .{@errorName(err)});
            return error.PollFailed;
        };
        // Windows is the exception, and not a failure: a receive already
        // posted against the socket completes into its own buffer, so the
        // datagram can be gone from the socket before this thread ever sees
        // it readable. That is the precondition met and consumed, not
        // missed, and the assertions after the pump tell the two apart.
        if (ready == 0 and builtin.os.tag != .windows) return error.DatagramNeverArrived;
    }
};

test "one yield pump resumes a task whose datagram arrived since the last one" {
    // The regression this pins: a pump that only yields takes zio's fast path,
    // which spends a scheduling quantum without ever running the event loop
    // whenever nothing else is already runnable. The parked receive then sits
    // unpolled for as many frames as it takes the tick budget to run out, and
    // a datagram that was in the kernel the whole time is delivered several
    // cycles late. One pump per frame must be one poll per frame.
    var app_tasks = try TestTasks.init(std.testing.allocator, false);
    defer app_tasks.deinit();
    app_tasks.activate();

    var sockets = try TestSocketPair.open();
    defer sockets.close();

    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    var body = TestTaskBody{ .call = &testTaskReceive, .socket = &sockets.receiver };
    TestTasks.spawnCurrent(&roc_host, body.erased());

    // Frame one: the task starts and parks with nothing to receive.
    app_tasks.pump(1, .yield);
    try std.testing.expect(body.started);
    try std.testing.expectEqual(@as(usize, 1), app_tasks.liveCount());
    try std.testing.expectEqual(@as(usize, 0), app_tasks.finished.items.len);

    try sockets.ping();

    // Frame two, and the only pump under test. `ping` did not return until
    // the kernel had the datagram, so the pump starts with it there and the
    // task must resume and finish inside it. That the pump can only ever see
    // what the kernel already holds is the point: every turn it takes is a
    // non-blocking poll, because a frame must not wait on a peer.
    app_tasks.pump(2, .yield);

    const finished = app_tasks.takeFinished();
    defer app_tasks.releaseTaken(finished);
    try std.testing.expectEqual(@as(usize, 1), finished.len);
    try std.testing.expectEqual(@as(u8, 0), body.err);
    try std.testing.expectEqual(@as(usize, 1), body.datagrams);
    try std.testing.expectEqualStrings("ping", body.bytes[0..body.len]);
}

test "one yield pump finishes a task whose datagram was buffered before it parked" {
    // The same latency, reached the other way round: the datagram is already
    // in the kernel when the task first runs. Starting the coroutine, parking
    // it, polling, resuming it and finishing it all have to happen inside one
    // pump -- zio submits the receive to the event loop even when the bytes
    // are already there, so an unpolled pump leaves this parked too.
    var app_tasks = try TestTasks.init(std.testing.allocator, false);
    defer app_tasks.deinit();
    app_tasks.activate();

    var sockets = try TestSocketPair.open();
    defer sockets.close();

    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    try sockets.ping();

    var body = TestTaskBody{ .call = &testTaskReceive, .socket = &sockets.receiver };
    TestTasks.spawnCurrent(&roc_host, body.erased());

    app_tasks.pump(1, .yield);

    const finished = app_tasks.takeFinished();
    defer app_tasks.releaseTaken(finished);
    try std.testing.expectEqual(@as(usize, 1), finished.len);
    try std.testing.expectEqual(@as(u8, 0), body.err);
    try std.testing.expectEqual(@as(usize, 1), body.datagrams);
    try std.testing.expectEqualStrings("ping", body.bytes[0..body.len]);
}

test "a file that is not text is refused rather than made into a Str" {
    // `RocStr.fromSlice` only copies, so an invalid one would be built without
    // complaint and every later string operation on it would be undefined.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A lone continuation byte: short, well inside every limit, and not UTF-8.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "binary", .data = "\x80 not text" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "text", .data = "caf\u{e9}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty", .data = "" });

    const root = try tmpRootAlloc(&tmp);
    defer std.testing.allocator.free(root);

    const binary = hostedFilesReadText(&roc_host, abi.RocStr.fromSlice(root, &roc_host), abi.RocStr.fromSlice("binary", &roc_host));
    try std.testing.expectEqual(abi.HostFiles_read_textResultTag.Err, binary.tag);
    try std.testing.expectEqual(abi.HostFiles_read_textErr.not_utf8, binary.payload_err());

    const text = hostedFilesReadText(&roc_host, abi.RocStr.fromSlice(root, &roc_host), abi.RocStr.fromSlice("text", &roc_host));
    try std.testing.expectEqual(abi.HostFiles_read_textResultTag.Ok, text.tag);
    try std.testing.expectEqualStrings("caf\u{e9}", text.payload_ok().asSlice());
    text.payload_ok().decref(&roc_host);

    // The empty file is text too, and the shortest way to get it wrong.
    const empty = hostedFilesReadText(&roc_host, abi.RocStr.fromSlice(root, &roc_host), abi.RocStr.fromSlice("empty", &roc_host));
    try std.testing.expectEqual(abi.HostFiles_read_textResultTag.Ok, empty.tag);
    try std.testing.expectEqual(@as(usize, 0), empty.payload_ok().asSlice().len);
    empty.payload_ok().decref(&roc_host);
}

test "a read above the inline cap is refused rather than copied on the frame thread" {
    // Turning bytes into a `Str` copies the whole file on the frame thread.
    // Without the cap a 16 MiB text read costs a 16 MiB copy mid-frame, which
    // is most of what parking the read was supposed to buy. A file of exactly
    // the limit still succeeds; one byte more is `TooLarge`.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);

    const at_limit = try std.testing.allocator.alloc(u8, MAX_INLINE_READ_BYTES);
    defer std.testing.allocator.free(at_limit);
    @memset(at_limit, 'x');

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "at-limit", .data = at_limit });
    const over_limit = try std.testing.allocator.alloc(u8, MAX_INLINE_READ_BYTES + 1);
    defer std.testing.allocator.free(over_limit);
    @memset(over_limit, 'x');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "over", .data = over_limit });

    const root = try tmpRootAlloc(&tmp);
    defer std.testing.allocator.free(root);

    const fits = hostedFilesReadText(&roc_host, abi.RocStr.fromSlice(root, &roc_host), abi.RocStr.fromSlice("at-limit", &roc_host));
    try std.testing.expectEqual(abi.HostFiles_read_textResultTag.Ok, fits.tag);
    try std.testing.expectEqual(MAX_INLINE_READ_BYTES, fits.payload_ok().asSlice().len);
    fits.payload_ok().decref(&roc_host);

    const refused = hostedFilesReadText(&roc_host, abi.RocStr.fromSlice(root, &roc_host), abi.RocStr.fromSlice("over", &roc_host));
    // Nothing was copied: the answer is the refusal alone, with no payload.
    try std.testing.expectEqual(abi.HostFiles_read_textResultTag.Err, refused.tag);
    try std.testing.expectEqual(abi.HostFiles_read_textErr.too_large, refused.payload_err());
}

/// A `std.testing.tmpDir` as the canonical absolute root a `Files` handle
/// carries. Owned by `std.testing.allocator`.
fn tmpRootAlloc(tmp: *std.testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
}

/// Open a test directory as an asset store, returning the handle a loader
/// consumes. Call it from a phase where opening a store is legal.
fn openTestStore(roc_host: *RocHost, relative_root: []const u8) *u64 {
    const opened = hostedStoreOpenRaw(roc_host, testStoreOpenArgs(roc_host, relative_root, abiUnion(StoreOpen, .IgnoreManifest)));
    if (opened.tag != .Ok) @panic("test store did not open");
    return opened.payload_ok();
}

/// Where `std.testing.tmpDir` puts its directory, relative to the test's cwd.
///
/// The effects resolve paths against `cwd`, so a test file has to be named the
/// way they will look for it.
const testing_tmp_prefix = ".zig-cache/tmp/";

/// An allocator that reports how many bytes it was asked for.
///
/// It wraps a real allocator rather than standing in for one: the memory is
/// genuinely allocated and genuinely freed, so `std.testing.allocator`
/// underneath still fails a leak, and the count is of work that actually
/// happened. Installed as the Roc environment's allocator, it measures exactly
/// the thing the byte-list path claims not to do.
const CountingAllocator = struct {
    inner: std.mem.Allocator,
    allocated_bytes: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const result = self.inner.rawAlloc(len, alignment, ret_addr);
        if (result != null) self.allocated_bytes += len;
        return result;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.inner.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.inner.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

/// A `RocHost` whose frees route through the resource heaps, as the real one's do.
///
/// Without this a test that drops a seamless byte list would hand its typed
/// heap box to the general allocator rather than retiring its native buffer,
/// the retirement path being tested would never run at all.
fn routingTestHost(env: *abi.RocEnv) RocHost {
    var roc_host = abi.makeRocHost(env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    return roc_host;
}

test "the socket ceiling is a refusal an app can bind its way back out of" {
    // The one bound an app can actually reach. `Udp.bind!` past the ceiling has
    // to report `ResourceLimit` *and* leave no descriptor behind, and releasing
    // a socket has to make the slot usable again -- otherwise a game that
    // rebinds when the player changes port dies after eight attempts.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    const startup = PhaseScope.enter(.startup);
    defer startup.leave();
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        udp_socket_heap.deinitAll();
    }

    const rt = zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .enable_main_executor = true,
    }) catch return;
    defer rt.deinit();

    var handles: [MAX_LIVE_UDP_SOCKETS]*u64 = undefined;
    for (&handles) |*handle| {
        const bound = hostedUdpBind(&roc_host, .{ .ip = 0x7f000001, .port = 0 });
        try std.testing.expectEqual(abi.HostUdp_bindResultTag.Ok, bound.tag);
        handle.* = bound.payload_ok().handle;
    }
    try std.testing.expectEqual(MAX_LIVE_UDP_SOCKETS, udp_socket_heap.active());

    const refused = hostedUdpBind(&roc_host, .{ .ip = 0x7f000001, .port = 0 });
    try std.testing.expectEqual(abi.HostUdp_bindResultTag.Err, refused.tag);
    try std.testing.expectEqual(abi.HostUdp_bindErr.resource_limit, refused.payload_err());
    try std.testing.expectEqual(MAX_LIVE_UDP_SOCKETS, udp_socket_heap.active());

    // Release one. The slot is retired rather than free, so the next bind is
    // what finishes the destruction -- which is exactly the case that would
    // fail if `insert` did not drain its own heap first.
    const retired_token = handles[0].*;
    releaseResourceBox(&roc_host, handles[0]);
    const reused = hostedUdpBind(&roc_host, .{ .ip = 0x7f000001, .port = 0 });
    try std.testing.expectEqual(abi.HostUdp_bindResultTag.Ok, reused.tag);
    handles[0] = reused.payload_ok().handle;

    // A released token no longer resolves even after its slot is rebound.
    const stale = allocateTestResourceStub(&roc_host);
    stale.* = retired_token;
    const sent = hostedUdpSend(&roc_host, .{
        .socket = retainTestResourceBox(stale),
        .ip = reused.payload_ok().ip,
        .port = reused.payload_ok().port,
        .bytes = abi.RocListWith(u8, false).fromSlice("ping", &roc_host),
    });
    try std.testing.expectEqual(abi.HostUdp_sendResultTag.Err, sent.tag);
    try std.testing.expectEqual(abi.HostUdp_sendErr.unavailable, sent.payload_err());
    const received = hostedUdpReceive(&roc_host, .{
        .socket = stale,
        .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 0)),
        .max_datagrams = 1,
    });
    try std.testing.expectEqual(abi.HostUdp_receiveResultTag.Err, received.tag);
    try std.testing.expectEqual(abi.HostUdp_receiveErrTag.Unavailable, received.payload_err().tag);

    for (handles) |handle| releaseResourceBox(&roc_host, handle);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), udp_socket_heap.active());
}

test "completing a large read transfers the read's allocation without copying" {
    // The claim under test, stated as a measurement: finishing a read costs the
    // frame thread nothing proportional to the file. The result has only the
    // three-word List value, so the same number comes out for a 16 MiB file as
    // for a one-line one -- and, on the same instrument, the small-file path
    // costs the whole payload.
    const file_bytes: usize = 16 * 1024 * 1024;

    var counter = CountingAllocator{ .inner = std.testing.allocator };
    var roc_env = abi.RocEnv{ .allocator = counter.allocator(), .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        file_bytes_heap.deinitAll();
    }

    // Stands in for the buffer a parked read filled before it resumed. A
    // different allocator on purpose: the cost of installing it shows up in
    // `counter`, and filling it does not.
    const read_bytes = try std.testing.allocator.alloc(u8, file_bytes);
    @memset(read_bytes, 'z');
    const read_ptr = read_bytes.ptr;

    counter.allocated_bytes = 0;
    const large = installReadBytes(std.testing.allocator, read_bytes, 0);
    const large_cost = counter.allocated_bytes;

    try std.testing.expectEqual(@as(u8, 0), large.err);
    try std.testing.expectEqual(@as(usize, file_bytes), large.bytes.len());

    // Installed, not copied: the List reads the read's own allocation at the
    // same address, and has a tagged typed-heap allocation owner.
    try std.testing.expectEqual(read_ptr, large.bytes.elements_ptr.?);
    try std.testing.expect(large.bytes.isSeamlessSlice());

    // The same delivery for a file four million times smaller costs the frame
    // thread exactly the same, which is the property being claimed.
    const small_bytes = try std.testing.allocator.dupe(u8, "four bytes worth, near enough");
    counter.allocated_bytes = 0;
    const small = installReadBytes(std.testing.allocator, small_bytes, 0);
    try std.testing.expectEqual(large_cost, counter.allocated_bytes);

    // The control. `Files.ReadDir.read_text!` copies its whole payload through the Roc
    // allocator, so the number above is a result and not a broken meter.
    const inline_bytes = try std.testing.allocator.alloc(u8, MAX_INLINE_READ_BYTES);
    defer std.testing.allocator.free(inline_bytes);
    @memset(inline_bytes, 'a');
    counter.allocated_bytes = 0;
    const copied = abi.RocStr.fromSlice(inline_bytes, &roc_host);
    try std.testing.expect(counter.allocated_bytes >= MAX_INLINE_READ_BYTES);
    copied.decref(&roc_host);

    large.bytes.decref(&roc_host);
    small.bytes.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());
}

test "seamless byte lists retain their typed slot through List and Str ARC in every drop order" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        file_bytes_heap.deinitAll();
    }

    // Four independently-owned aliases exercise the two generated ARC paths:
    // a whole list, a sublist-shaped list, and a Str converted from the list.
    // The permutations are deliberately exhaustive because releasing the last
    // reference through either List or Str must route to the same typed heap.
    const Drop = enum { whole, alias, sublist, string };
    const orders = [_][4]Drop{
        .{ .whole, .alias, .sublist, .string },
        .{ .whole, .alias, .string, .sublist },
        .{ .whole, .sublist, .alias, .string },
        .{ .whole, .sublist, .string, .alias },
        .{ .whole, .string, .alias, .sublist },
        .{ .whole, .string, .sublist, .alias },
        .{ .alias, .whole, .sublist, .string },
        .{ .alias, .whole, .string, .sublist },
        .{ .alias, .sublist, .whole, .string },
        .{ .alias, .sublist, .string, .whole },
        .{ .alias, .string, .whole, .sublist },
        .{ .alias, .string, .sublist, .whole },
        .{ .sublist, .whole, .alias, .string },
        .{ .sublist, .whole, .string, .alias },
        .{ .sublist, .alias, .whole, .string },
        .{ .sublist, .alias, .string, .whole },
        .{ .sublist, .string, .whole, .alias },
        .{ .sublist, .string, .alias, .whole },
        .{ .string, .whole, .alias, .sublist },
        .{ .string, .whole, .sublist, .alias },
        .{ .string, .alias, .whole, .sublist },
        .{ .string, .alias, .sublist, .whole },
        .{ .string, .sublist, .whole, .alias },
        .{ .string, .sublist, .alias, .whole },
    };
    const payload = "seamless byte-list aliases keep this host allocation alive";

    for (orders) |order| {
        const owned = try std.testing.allocator.dupe(u8, payload);
        const installed = installReadBytes(std.testing.allocator, owned, 0);
        const whole = installed.bytes;

        // The read owns the first list reference. Give the three aliases below
        // their own references before it drops.
        whole.incref(3);
        try std.testing.expectEqual(owned.ptr, whole.elements_ptr.?);
        try std.testing.expect(whole.isSeamlessSlice());
        try std.testing.expectEqualStrings(payload, whole.items());
        try std.testing.expectEqual(@as(usize, 1), file_bytes_heap.active());

        // `List.sublist` produces this exact shape: visible bytes move while
        // the tagged allocation pointer remains the original backing resource.
        const sublist = abi.RocListWith(u8, false){
            .elements_ptr = whole.elements_ptr.? + 3,
            .length = whole.len() - 7,
            .capacity_or_alloc_ptr = whole.capacity_or_alloc_ptr,
        };
        try std.testing.expectEqualStrings(payload[3 .. payload.len - 4], sublist.items());

        const alias = whole;

        // `Str.from_utf8` validates first, increfs this backing allocation,
        // and returns this tagged-string representation. Build that exact
        // post-validation ownership shape here; the compiler builtin is
        // separately covered by its seamless-slice tests.
        const string = abi.RocStr{
            .bytes = @ptrCast(whole.elements_ptr.?),
            .capacity_or_alloc_ptr = whole.capacity_or_alloc_ptr,
            .length = whole.len(),
        };
        try std.testing.expect(string.isSeamlessSlice());
        try std.testing.expectEqualStrings(payload, string.asSlice());

        for (order, 0..) |drop, index| {
            switch (drop) {
                .whole => whole.decref(&roc_host),
                .alias => alias.decref(&roc_host),
                .sublist => sublist.decref(&roc_host),
                .string => string.decref(&roc_host),
            }
            if (index + 1 == order.len) {
                try std.testing.expectEqual(@as(usize, 1), file_bytes_heap.retiredCount());
            } else {
                try std.testing.expectEqual(@as(usize, 1), file_bytes_heap.active());
            }
        }
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());
    }
}

test "an empty file transfers to the canonical empty list without a resource slot" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        file_bytes_heap.deinitAll();
    }

    const owned = try std.testing.allocator.alloc(u8, 0);
    const installed = installReadBytes(std.testing.allocator, owned, 0);
    try std.testing.expect(installed.bytes.isEmpty());
    try std.testing.expect(!installed.bytes.isSeamlessSlice());

    // Canonical empties do not retain a typed resource slot.
    installed.bytes.decref(&roc_host);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.retiredCount());
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());
}

test "directory cursor tasks never fall back to inline filesystem work" {
    const task = PhaseScope.enter(.task);
    defer task.leave();
    const Work = struct {
        fn unexpected() void {
            @panic("directory worker call executed inline");
        }
    };
    try std.testing.expectError(error.Unavailable, runDirectoryWork("test directory cursor", Work.unexpected, .{}));
}

test "directory cursor capacity is reserved before opening and recovered on final release" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const startup = PhaseScope.enter(.startup);
    defer {
        startup.leave();
        directory_cursor_heap.deinitAll();
        active_roc_host = null;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootAlloc(&tmp);
    defer std.testing.allocator.free(root);

    var handles: [MAX_DIRECTORY_CURSORS]*u64 = undefined;
    for (&handles) |*handle| {
        const opened = openDirectoryCursor(std.testing.allocator, root, "");
        try std.testing.expectEqual(.Ok, opened.tag);
        handle.* = opened.payload_ok();
    }
    try std.testing.expectEqual(MAX_DIRECTORY_CURSORS, directory_cursor_heap.active());
    const full = openDirectoryCursor(std.testing.allocator, root, "missing");
    try std.testing.expectEqual(.Err, full.tag);
    try std.testing.expectEqual(.busy, full.payload_err());
    try std.testing.expectEqual(@as(usize, 0), directory_cursor_openings);

    const handle = handles[0];
    const resource = directory_cursor_heap.get(handle.*).?;
    resource.busy = true;
    abi.increfBox(@ptrCast(handle), 1);
    const concurrent = exportedFilesCursorNext(handle);
    try std.testing.expectEqual(.Err, concurrent.tag);
    try std.testing.expectEqual(.busy, concurrent.payload_err());
    try std.testing.expect(resource.cursor.terminalResult() == null);
    resource.busy = false;

    releaseResourceBox(&roc_host, handle);
    try std.testing.expectEqual(@as(usize, 1), directory_cursor_heap.drainRetired(1));
    const reopened = openDirectoryCursor(std.testing.allocator, root, "");
    try std.testing.expectEqual(.Ok, reopened.tag);
    handles[0] = reopened.payload_ok();

    for (handles) |held| releaseResourceBox(&roc_host, held);
    try std.testing.expectEqual(MAX_DIRECTORY_CURSORS, directory_cursor_heap.drainRetired(MAX_DIRECTORY_CURSORS));
    try std.testing.expectEqual(@as(usize, 0), directory_cursor_heap.active());
}

test "byte-list delivery reservations bound reads before they can start" {
    defer file_bytes_delivery_reservations.clearAfterWorkStops();
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());

    var reserved: usize = 0;
    while (reserved < MAX_LIVE_FILE_BYTE_LISTS) : (reserved += 1) {
        try std.testing.expect(file_bytes_delivery_reservations.reserve(0));
    }
    try std.testing.expectEqual(MAX_LIVE_FILE_BYTE_LISTS, file_bytes_delivery_reservations.count);
    try std.testing.expect(!file_bytes_delivery_reservations.reserve(0));

    while (file_bytes_delivery_reservations.count != 0) file_bytes_delivery_reservations.release(0);
}

test "a full byte-list heap refuses a read before it opens the path" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer {
        file_bytes_delivery_reservations.clearAfterWorkStops();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        file_bytes_heap.deinitAll();
    }

    // The reads are kept rather than released: dropping one is what frees its
    // bytes, so the heap only fills while the app is still holding.
    var held: [MAX_LIVE_FILE_BYTE_LISTS]abi.RocListWith(u8, false) = undefined;
    var filled: usize = 0;
    while (filled < MAX_LIVE_FILE_BYTE_LISTS) : (filled += 1) {
        const owned = try std.testing.allocator.dupe(u8, "held");
        const installed = installReadBytes(std.testing.allocator, owned, 0);
        try std.testing.expectEqual(@as(u8, 0), installed.err);
        held[filled] = installed.bytes;
    }
    try std.testing.expectEqual(MAX_LIVE_FILE_BYTE_LISTS, file_bytes_heap.active());

    // This must report `Busy`, not `NotFound`: admission happens before the
    // path is opened, so a doomed read never starts.
    const refused = readByteListWaiting(&roc_host, "/", "definitely-not-here.txt", .{ .read = 1024 });
    try std.testing.expectEqual(READ_ERR_BUSY, refused.err);
    try std.testing.expectEqual(@as(usize, 0), refused.bytes.len());
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);
    try std.testing.expectEqual(MAX_LIVE_FILE_BYTE_LISTS, file_bytes_heap.active());

    // Installation stays defensive for a caller that already owns bytes: the
    // buffer is freed rather than leaked when there is no slot for it.
    const doomed = try std.testing.allocator.dupe(u8, "no slot for this");
    const no_slot = installReadBytes(std.testing.allocator, doomed, 0);
    try std.testing.expectEqual(READ_ERR_BUSY, no_slot.err);
    try std.testing.expectEqual(@as(usize, 0), no_slot.bytes.len());
    try std.testing.expectEqual(MAX_LIVE_FILE_BYTE_LISTS, file_bytes_heap.active());

    for (held) |item| item.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());
}

test "file read limits include the entire file and retain the actual allocation" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer drainRetiredResourcesUpTo(std.math.maxInt(usize));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootAlloc(&tmp);
    defer std.testing.allocator.free(root);

    const rom_size = 32 * 1024 * 1024;
    {
        const rom = try tmp.dir.createFile(std.testing.io, "game.gba", .{});
        defer rom.close(std.testing.io);
        try rom.setLength(std.testing.io, rom_size);
    }

    try std.testing.expectEqual(READ_ERR_TOO_LARGE, readByteListWaiting(&roc_host, root, "game.gba", .{ .read = rom_size - 1 }).err);
    try std.testing.expectEqual(READ_ERR_LIMIT_EXCEEDS_MAX, readByteListWaiting(&roc_host, root, "game.gba", .{ .read = MAX_FILE_READ_BYTES + 1 }).err);
    const result = readByteListWaiting(&roc_host, root, "game.gba", .{ .read = rom_size });
    try std.testing.expectEqual(@as(u8, 0), result.err);
    try std.testing.expectEqual(@as(usize, rom_size), result.bytes.len());
    try std.testing.expectEqual(@as(u8, 0), result.bytes.items()[rom_size - 1]);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.in_flight_bytes);
    try std.testing.expectEqual(@as(usize, rom_size), file_bytes_delivery_reservations.retained_bytes);

    result.bytes.incref(1);
    result.bytes.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, rom_size), file_bytes_delivery_reservations.retained_bytes);

    const remaining = FILE_READ_BYTE_BUDGET - rom_size;
    try std.testing.expect(!file_bytes_delivery_reservations.reserve(remaining + 1));
    try std.testing.expect(file_bytes_delivery_reservations.reserve(remaining));
    try std.testing.expectEqual(READ_ERR_BUSY, readByteListWaiting(&roc_host, root, "game.gba", .{ .read = rom_size }).err);
    file_bytes_delivery_reservations.release(remaining);

    result.bytes.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.retained_bytes);
    try std.testing.expect(file_bytes_delivery_reservations.reserve(remaining + 1));
    file_bytes_delivery_reservations.release(remaining + 1);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty", .data = "" });
    const empty = readByteListWaiting(&roc_host, root, "empty", .{ .read = 0 });
    try std.testing.expectEqual(@as(u8, 0), empty.err);
    try std.testing.expect(empty.bytes.isEmpty());
    try std.testing.expectEqual(READ_ERR_TOO_LARGE, readByteListWaiting(&roc_host, root, "game.gba", .{ .read = 0 }).err);
}

test "a file read in a task without a worker never falls back to inline I/O" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    const prev = active_phase;
    active_phase = .task;
    defer active_phase = prev;

    // An inline read would return NotFound. A worker refusal must come first.
    const refused = readByteListWaiting(&roc_host, "/", "definitely-not-here.txt", .{ .read = 16 });
    try std.testing.expectEqual(READ_ERR_UNAVAILABLE, refused.err);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.in_flight_bytes);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.retained_bytes);
    try std.testing.expectEqual(Phase.task, active_phase);
}

test "a parked read delivers bytes and releases its reservation either way" {
    // The waiting path is the only read path now, and it must hand back bytes
    // rather than a string whether it succeeded or not -- and must not strand
    // its delivery reservation on the failure.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer {
        file_bytes_delivery_reservations.clearAfterWorkStops();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        file_bytes_heap.deinitAll();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const payload = "read on a coroutine, delivered as bytes";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bytes.txt", .data = payload });

    const root = try tmpRootAlloc(&tmp);
    defer std.testing.allocator.free(root);

    const read = readByteListWaiting(&roc_host, root, "bytes.txt", .{ .read = 1024 });
    try std.testing.expectEqual(@as(u8, 0), read.err);
    try std.testing.expectEqualStrings(payload, read.bytes.items());
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);

    const missing = readByteListWaiting(&roc_host, root, "definitely-not-here.txt", .{ .read = 1024 });
    try std.testing.expectEqual(READ_ERR_NOT_FOUND, missing.err);

    // A path that is not plainly relative is refused before anything is
    // opened, as a path problem rather than a missing grant.
    const escaping = readByteListWaiting(&roc_host, root, "../bytes.txt", .{ .read = 1024 });
    try std.testing.expectEqual(READ_ERR_PATH_INVALID, escaping.err);
    // A stub handle's empty root reaches nothing: that is the missing grant.
    const stub_read = readByteListWaiting(&roc_host, "", "bytes.txt", .{ .read = 1024 });
    try std.testing.expectEqual(READ_ERR_NOT_PERMITTED, stub_read.err);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);
    try std.testing.expectEqual(@as(usize, 0), missing.bytes.len());
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);

    // A listing rides the same path, and answers with the encoded entries.
    const listed = readByteListWaiting(&roc_host, root, "", .list);
    try std.testing.expectEqual(@as(u8, 0), listed.err);
    try std.testing.expectEqualStrings("bytes.txt", listed.bytes.items()[1 .. listed.bytes.len() - 1]);
    try std.testing.expectEqual(DIR_ENTRY_FILE, listed.bytes.items()[0]);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);

    read.bytes.decref(&roc_host);
    listed.bytes.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());
}

test "a screenshot path that escapes the output directory is refused, not rewritten" {
    // The sandbox check runs before anything else, so the refusal is reported
    // rather than a file appearing beside the example source. It also runs
    // before the effect needs a frame to capture, so this holds with no window.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    defer capture_screenshot_pending = false;

    try std.testing.expectEqual(
        capture.err_path_escapes,
        hostedCaptureScreenshotCode(&roc_host, abi.RocStr.fromSlice("../escaped.png", &roc_host)),
    );

    // A valid path gets past the sandbox. Tests run headless, where there is
    // no framebuffer to read, so the effect answers without writing a file of
    // zeroes rather than parking for a frame that cannot arrive.
    try std.testing.expectEqual(
        capture.err_none,
        hostedCaptureScreenshotCode(&roc_host, abi.RocStr.fromSlice("scene.png", &roc_host)),
    );
}

test "an offscreen export refuses an escaping path and releases the target either way" {
    // Same sandbox as a screenshot, checked before the target is even resolved,
    // so a refused path costs no readback. The target's reference is consumed
    // on every path, which is what the drained heap at the end shows.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    const target = storeRenderTexture(.headless).?;
    abi.increfBox(@ptrCast(target), 1);

    try std.testing.expectEqual(capture.err_path_escapes, hostedCaptureScreenshotTextureCode(&roc_host, .{
        .path = abi.RocStr.fromSlice("../escaped.png", &roc_host),
        .target = .{ .handle = target, .height = 8, .width = 16 },
    }));

    // A headless target has no pixels: every draw into it was a no-op, so the
    // export answers without writing a file of zeroes, exactly as a screenshot
    // does with no framebuffer.
    try std.testing.expectEqual(capture.err_none, hostedCaptureScreenshotTextureCode(&roc_host, .{
        .path = abi.RocStr.fromSlice("poster.png", &roc_host),
        .target = .{ .handle = target, .height = 8, .width = 16 },
    }));

    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    try std.testing.expectEqual(@as(u64, 0), still_budget.in_flight);
}

test "an offscreen export of a handle that resolves to nothing is unavailable" {
    // A released target, the `stub` a pure test holds, or a handle of the wrong
    // kind. Reported rather than fatal, because that is how every other
    // unresolved render-target handle is already reported -- and it is checked
    // before the headless answer, so an app sees the same outcome windowed.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    try std.testing.expectEqual(capture.err_target_unavailable, hostedCaptureScreenshotTextureCode(&roc_host, .{
        .path = abi.RocStr.fromSlice("poster.png", &roc_host),
        .target = .{ .handle = &invalid_texture_box.payload, .height = 0, .width = 0 },
    }));

    const shader = storeShader(headlessShaderResource()).?;
    try std.testing.expectEqual(capture.err_target_unavailable, hostedCaptureScreenshotTextureCode(&roc_host, .{
        .path = abi.RocStr.fromSlice("poster.png", &roc_host),
        .target = .{ .handle = @ptrCast(shader), .height = 8, .width = 16 },
    }));
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), shader_heap.active());
}

test "an offscreen export called from update! is rejected" {
    // It waits, so it belongs where waiting is defined: a task, or `init!`,
    // where it blocks. Unlike a screenshot it waits for nothing on the frame
    // loop, which is why `init!` is in the set at all.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.update);
    last_phase_violation = null;
    defer {
        last_phase_violation = null;
        phase.leave();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    const target = storeRenderTexture(.headless).?;
    _ = hostedCaptureScreenshotTextureCode(&roc_host, .{
        .path = abi.RocStr.fromSlice("poster.png", &roc_host),
        .target = .{ .handle = target, .height = 8, .width = 16 },
    });

    const violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Capture.Writer.screenshot_texture!", violation.operation);
    try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .task })));
    try std.testing.expectEqual(Phase.update, violation.actual);
}

test "phases restore what they interrupted rather than falling back to idle" {
    try std.testing.expectEqual(Phase.idle, active_phase);

    const startup = PhaseScope.enter(.startup);
    try std.testing.expectEqual(Phase.startup, active_phase);
    startup.leave();
    try std.testing.expectEqual(Phase.idle, active_phase);

    // A hosted effect runs inside the callback that called it, so a nested scope
    // has to land back in update and not in idle -- otherwise the phase after
    // a command would be wrong for the rest of the call.
    const update = PhaseScope.enter(.update);
    const nested = PhaseScope.enter(.render);
    try std.testing.expectEqual(Phase.render, active_phase);
    nested.leave();
    try std.testing.expectEqual(Phase.update, active_phase);
    update.leave();
    try std.testing.expectEqual(Phase.idle, active_phase);
}

test "each fresh input schedules one update and optional presentation" {
    const omitted = CycleCallbackSchedule.forInput(false);
    try std.testing.expectEqual(@as(u8, 1), omitted.updates);
    try std.testing.expectEqual(@as(u8, 0), omitted.presentations);

    const presented = CycleCallbackSchedule.forInput(true);
    try std.testing.expectEqual(@as(u8, 1), presented.updates);
    try std.testing.expectEqual(@as(u8, 1), presented.presentations);
}

/// Release everything `convertTilemapRawMap` allocated.
///
/// Only a test needs this: in a real build the record is returned into Roc,
/// which owns every list and string in it from then on.
fn releaseTilemapRawMap(host: *RocHost, map: TilemapRawMap) void {
    for (map.layers.allocationItems()) |layer| layer.name.decref(host);
    for (map.objects.allocationItems()) |object| {
        object.name.decref(host);
        object.type_name.decref(host);
    }
    for (map.properties.allocationItems()) |property| property.decref(host);
    for (map.tilesets.allocationItems()) |tileset| {
        tileset.image_source.decref(host);
        tileset.name.decref(host);
    }
    map.layers.decref(host);
    map.objects.decref(host);
    map.properties.decref(host);
    map.tilesets.decref(host);
    map.gids.decref(host);
    map.points.decref(host);
    map.tile_properties.decref(host);
}

test "loading a map from a frame or an update is rejected, and from a task is not" {
    // A map is one file read plus one more per external tileset, so it belongs
    // where waiting is defined. In a real build a refusal aborts and never
    // returns; under `zig test` the guard records instead, so what the test can
    // check is that it fired and named the right things.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    defer last_phase_violation = null;

    for ([_]Phase{ .render, .update }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;

        const result = hostedTilemapLoadTmxRaw(&roc_host, .{ .store = allocateTestResourceStub(&roc_host), .path = abi.RocStr.fromSlice("nothing.tmx", &roc_host) });
        try std.testing.expectEqual(abi.HostTilemap_load_tmxResultTag.Err, result.tag);

        const violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Tilemap.load_tmx!", violation.operation);
        try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .task })));
        try std.testing.expectEqual(phase, violation.actual);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tiles.tsx",
        .data =
        \\<tileset version="1.10" name="demo" tilewidth="16" tileheight="16" tilecount="4" columns="2">
        \\ <image source="images/tiles.png" width="32" height="32"/>
        \\</tileset>
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "map.tmx",
        .data =
        \\<map orientation="orthogonal" width="1" height="1" tilewidth="16" tileheight="16">
        \\ <tileset firstgid="5" source="tiles.tsx"/>
        \\ <layer name="Ground" width="1" height="1"><data encoding="csv">5</data></layer>
        \\</map>
        ,
    });
    var root_path: [256]u8 = undefined;
    const relative_root = try std.fmt.bufPrint(&root_path, testing_tmp_prefix ++ "{s}", .{tmp.sub_path});

    // On a task both reads park, and the parse in between still answers. Two
    // files, so this also covers the referenced tileset going through the same
    // waiting path rather than a blocking one.
    const task = PhaseScope.enter(.task);
    defer task.leave();
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        store_heap.deinitAll();
    }
    last_phase_violation = null;
    const loaded = hostedTilemapLoadTmxRaw(&roc_host, .{ .store = openTestStore(&roc_host, relative_root), .path = abi.RocStr.fromSlice("map.tmx", &roc_host) });
    try std.testing.expectEqual(abi.HostTilemap_load_tmxResultTag.Ok, loaded.tag);
    try std.testing.expect(last_phase_violation == null);
    releaseTilemapRawMap(&roc_host, loaded.payload_ok());
}

test "a drawing primitive called from update is rejected" {
    const phase = PhaseScope.enter(.update);
    defer phase.leave();
    last_phase_violation = null;
    defer last_phase_violation = null;
    defer blend_scope_count = 0;

    _ = hostedDrawBeginBlendRawCode(.{ .arg0 = .additive });

    const violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Draw.with_blend_mode!", violation.operation);
    try std.testing.expect(violation.allowed.eql(PhaseSet.initOne(.render)));
    try std.testing.expectEqual(Phase.update, violation.actual);
}

test "allocating a render texture during a frame is rejected" {
    // The review case this guard exists for: GPU allocation is not blocking
    // I/O, so "it does not block" was never the right test for what belongs
    // in a frame.
    const phase = PhaseScope.enter(.render);
    defer phase.leave();
    last_phase_violation = null;
    defer last_phase_violation = null;

    _ = hostedTextureLoadRenderTargetRaw(.{ .width = 0, .height = 0 });

    const violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Draw.RenderTexture.load!", violation.operation);
    try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .update, .task })));
}

test "asking how big the drawing surface is is refused outside the frame" {
    // The answer is only defined while a surface is open, and admitting the
    // read anywhere else would make it a back door for `update` to observe the
    // window outside the input.
    last_phase_violation = null;
    defer last_phase_violation = null;

    for ([_]Phase{ .idle, .startup, .update }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;
        _ = hostedDrawFrameSizeRaw();
        const violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqualStrings("Draw.Frame.read_size!", violation.operation);
        try std.testing.expect(violation.allowed.eql(PhaseSet.initOne(.render)));
        try std.testing.expectEqual(phase, violation.actual);
    }
}

test "an operation allowed in several phases is accepted in each of them" {
    last_phase_violation = null;
    defer last_phase_violation = null;

    for ([_]Phase{ .startup, .update }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        enforcePhase(.mouse_set_cursor);
        try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
    }

    // ...and rejected everywhere else, including the phase it is nearest to.
    for ([_]Phase{ .idle, .render }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;
        enforcePhase(.mouse_set_cursor);
        const violation = last_phase_violation orelse return error.OperationWasNotRejected;
        try std.testing.expectEqual(phase, violation.actual);
    }
}

test "uploading pixels is refused from render, and taken during update" {
    last_phase_violation = null;
    defer last_phase_violation = null;

    // An upload mutates a resource and may enter the graphics driver. It is
    // not drawing, and being allowed here is what let an app pay for a
    // full-texture upload in the middle of a frame it was already behind on.
    {
        const scope = PhaseScope.enter(.render);
        defer scope.leave();
        enforcePhase(.assets_update_texture);
        const violation = last_phase_violation orelse return error.UploadWasNotRejected;
        try std.testing.expectEqual(Phase.render, violation.actual);
    }

    // Startup and update both have authority to upload. Neither may turn a
    // structurally valid call into a capacity-based no-op.
    for ([_]Phase{ .startup, .update }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;
        enforcePhase(.assets_update_texture);
        try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
    }
}

test "window-size suggestions and frame-rate caps are taken during update" {
    // raylib resizes a live window and re-caps a running loop as readily as it
    // does before the first frame, so both effects are reachable from `update!`
    // and a task: an app can resize itself in response to its own layout, and
    // drop its frame cap while running. Headless keeps the calls off raylib
    // while still exercising the guard and the size bookkeeping.
    last_phase_violation = null;
    defer last_phase_violation = null;
    const restore_width = headless_screen_width;
    const restore_height = headless_screen_height;
    defer headless_screen_width = restore_width;
    defer headless_screen_height = restore_height;

    const fps = abiUnionPayload(abi.CappedOrUncapped, .Capped, "capped", @as(i32, 45));
    const width = abiUnionPayload(MinimumDimension, .AtLeast, "at_least", @as(i32, 160));
    const height = abiUnionNamed(MinimumDimension, "Unconstrained");
    try std.testing.expectEqual(@as(c_int, 160), nativeMinimumDimension(width));
    try std.testing.expectEqual(@as(c_int, 0), nativeMinimumDimension(height));
    const original_exit_key = active_exit_key;
    defer active_exit_key = original_exit_key;
    for ([_]Phase{ .startup, .update, .task }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;
        try std.testing.expectEqual(.ok, hostedSuggestWindowSize(.{ .width = 321, .height = 123 }));
        try std.testing.expectEqual(.err, hostedSuggestWindowMinSize(.{ .width = width, .height = height }));
        try std.testing.expectEqual(.err, hostedSetTargetFps(fps));
        try std.testing.expectEqual(.err, hostedMouseSetCursorRaw(4));
        try std.testing.expectEqual(.err, hostedMouseSetCursorMode(.locked));
        hostedSetExitKey(abiUnionPayload(abi.ExitKeyOrNoExitKey, .ExitKey, "exit_key", @as(i32, 256)));
        try std.testing.expectEqual(@as(c_int, 256), active_exit_key);
        try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
        try std.testing.expectEqual(@as(i32, 321), headless_screen_width);
        try std.testing.expectEqual(@as(i32, 123), headless_screen_height);
    }

    // Widening them stops at the frame: a resize mid-draw would move the
    // coordinate space the frame is already drawing into.
    const scope = PhaseScope.enter(.render);
    defer scope.leave();
    last_phase_violation = null;
    try std.testing.expectEqual(.err, hostedSetTargetFps(fps));
    const violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Window.set_target_fps!", violation.operation);
    try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .update, .task })));
}

test "the DPI scale answers in every callback and never with a factor to divide by" {
    last_phase_violation = null;
    defer last_phase_violation = null;

    // An app multiplies a window size by this to learn the resolution a capture
    // records at, and divides by it to go the other way. The backend answers 0
    // for a window it has not finished creating, so the factor that crosses has
    // to be one that survives both.
    try std.testing.expectEqual(@as(f32, 1), usableScaleFactor(0));
    try std.testing.expectEqual(@as(f32, 1), usableScaleFactor(-2));
    try std.testing.expectEqual(@as(f32, 1), usableScaleFactor(std.math.nan(f32)));
    try std.testing.expectEqual(@as(f32, 1), usableScaleFactor(std.math.inf(f32)));
    try std.testing.expectEqual(@as(f32, 2), usableScaleFactor(2));

    // Monitor positions arrive as floats and are used as whole pixels, so a
    // value no `i32` can hold has to saturate rather than trap the host.
    try std.testing.expectEqual(@as(i32, -1920), monitorCoordinate(-1920));
    try std.testing.expectEqual(@as(i32, 0), monitorCoordinate(std.math.nan(f32)));
    try std.testing.expectEqual(std.math.maxInt(i32), monitorCoordinate(std.math.inf(f32)));
    try std.testing.expectEqual(std.math.minInt(i32), monitorCoordinate(-std.math.inf(f32)));

    // Copying two floats the backend already holds is what makes this legal
    // mid-frame, where a shader or a capture is the thing that needs it.
    for ([_]Phase{ .startup, .update, .render, .task }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;
        const scale = hostedWindowScaleDpi();
        try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
        try std.testing.expectEqual(DEFAULT_WINDOW_SCALE, scale.x);
        try std.testing.expectEqual(DEFAULT_WINDOW_SCALE, scale.y);
    }
}

test "a headless run enumerates one monitor the size of its own window" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;

    last_phase_violation = null;
    defer last_phase_violation = null;
    const restore_width = headless_screen_width;
    const restore_height = headless_screen_height;
    defer headless_screen_width = restore_width;
    defer headless_screen_height = restore_height;
    headless_screen_width = 1280;
    headless_screen_height = 720;

    {
        const scope = PhaseScope.enter(.update);
        defer scope.leave();
        const monitors = hostedMonitors(&roc_host);
        defer {
            for (monitors.allocationItems()) |monitor| monitor.decref(&roc_host);
            monitors.decref(&roc_host);
        }

        try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
        try std.testing.expectEqual(@as(usize, 1), monitors.items().len);

        // Sized from the configured window rather than from the CI machine, so
        // an app that places itself on a monitor answers the same everywhere.
        const only = monitors.items()[0];
        try std.testing.expectEqual(@as(i32, 0), only.index);
        try std.testing.expectEqualStrings(HEADLESS_MONITOR_NAME, only.name.asSlice());
        try std.testing.expectEqual(@as(i32, 1280), only.width);
        try std.testing.expectEqual(@as(i32, 720), only.height);
        try std.testing.expectEqual(@as(i32, 0), only.x);
        try std.testing.expectEqual(@as(i32, 0), only.y);
        try std.testing.expectEqual(HEADLESS_MONITOR_REFRESH_HZ, only.refresh_hz);
    }

    // Enumerating allocates a list and copies a name per monitor, which is why
    // it stops at the frame while the scale factor above does not.
    const scope = PhaseScope.enter(.render);
    defer scope.leave();
    last_phase_violation = null;
    const refused = hostedMonitors(&roc_host);
    for (refused.allocationItems()) |monitor| monitor.decref(&roc_host);
    refused.decref(&roc_host);

    const violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Window.list_monitors!", violation.operation);
    try std.testing.expect(violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .update, .task })));
}

test "window placement suggestions are taken wherever host state changes" {
    last_phase_violation = null;
    defer last_phase_violation = null;

    // The test host has no window manager. A valid phase still admits the call
    // and the monitor suggestion reports that the backend cannot act on it.
    for ([_]Phase{ .startup, .update, .task }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;
        hostedSuggestWindowPosition(.{ .x = -1920, .y = 40 });
        const actual = hostedSuggestWindowMonitor(0);
        try std.testing.expectEqual(.Err, actual.tag);
        try std.testing.expectEqual(.not_supported, actual.payload_err());
        try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
    }

    // Moving the window mid-frame would move the surface being drawn into.
    const scope = PhaseScope.enter(.render);
    defer scope.leave();
    last_phase_violation = null;
    hostedSuggestWindowPosition(.{ .x = 0, .y = 0 });
    const position_violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Window.suggest_position!", position_violation.operation);
    try std.testing.expect(position_violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .update, .task })));

    last_phase_violation = null;
    _ = hostedSuggestWindowMonitor(0);
    const monitor_violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Window.suggest_monitor!", monitor_violation.operation);
    try std.testing.expect(monitor_violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .update, .task })));
}

test "a rejection names every phase the operation was allowed in" {
    var buffer: [160]u8 = undefined;
    try std.testing.expectEqualStrings(
        "init! or update! or a task",
        describePhases(PhaseSet.initMany(&.{ .startup, .update, .task }), &buffer),
    );
    try std.testing.expectEqualStrings("render!", describePhases(PhaseSet.initOne(.render), &buffer));
}

test "an operation called from its own phase is not rejected" {
    const phase = PhaseScope.enter(.render);
    defer phase.leave();
    last_phase_violation = null;
    defer last_phase_violation = null;
    defer blend_scope_count = 0;

    try std.testing.expectEqual(SCOPE_OK, hostedDrawBeginBlendRawCode(.{ .arg0 = .additive }));
    hostedDrawEndBlendRaw();
    try std.testing.expect(last_phase_violation == null);
}

/// Run the app's startup callback.
///
/// It takes no snapshot: `App.Io` is authority, not observation. Nothing
/// has been sampled when this runs, so there is nothing to hand over -- an app
/// seeds its model with `Devices.empty` and waits for the first `App.Input`.
fn initModel() RocResult {
    if (TRACE_HOST) std.log.debug("[HOST] Calling init_for_host...", .{});
    const entry = TraceEntry.enter("init", 0, "");
    const phase = PhaseScope.enter(.startup);
    const init_result = init_for_host(active_io_authority);
    phase.leave();
    var outcome: [64]u8 = undefined;
    last_entry_end_seq = entry.leave(traceOutcomePayload(&outcome, init_result.isErr(), if (init_result.isErr()) init_result.getErr() else 0, null));
    if (TRACE_HOST) std.log.debug("[HOST] init returned, tag={d}", .{@backingInt(init_result.tag)});
    return init_result;
}

/// Environment variable that turns per-frame Roc allocator metering on.
const ALLOC_STATS_ENV: []const u8 = "ROC_RAY_ALLOC_STATS";

/// Environment variable that logs every task's spawn, park, resume, and finish.
const TRACE_TASKS_ENV: []const u8 = "ROC_RAY_TRACE_TASKS";

/// Private performance-harness seam for exercising recorder backpressure.
const OBSERVATORY_BENCH_WRITER_DELAY_ENV: []const u8 = "ROC_RAY_OBSERVATORY_BENCH_WRITER_DELAY_MS";

fn observatoryBenchmarkWriterDelayMs(value: ?[]const u8) u32 {
    const text = value orelse return 0;
    const parsed = std.fmt.parseInt(u32, text, 10) catch return 0;
    return @min(parsed, 10_000);
}

/// Per-frame Roc allocator traffic, reported when `ROC_RAY_ALLOC_STATS=1`.
///
/// A frame that mutates a uniquely referenced collection in the model pays
/// nothing proportional to that collection; a frame that copies it pays for
/// every element. That difference is a number, and this is the instrument that
/// reads it. The meter wraps the allocator the Roc environment hands to
/// `roc_alloc`/`roc_realloc`/`roc_dealloc`, so every byte Roc asks for is
/// counted, and a phase mark attributes the `update` call's share separately
/// from the rest of the frame.
///
/// It wraps a real allocator rather than standing in for one, exactly like the
/// `CountingAllocator` used in the byte-delivery tests: the memory is genuinely
/// allocated and freed, so what is counted is work that actually happened.
///
/// Only allocations and frees are counted, which is all of them: Roc's
/// `roc_realloc` always takes a fresh block, copies, and frees the old one, so
/// growing a Roc collection is an alloc and a free here and never an in-place
/// resize. `resize`/`remap` are forwarded so host-side Zig containers still
/// work, and nothing Roc does reaches them.
///
/// Counters are plain integers, not atomics, and nothing needs them to be:
/// every Roc value is allocated and freed on the frame thread, tasks included,
/// because a task runs on its own coroutine stack on that same thread.
const AllocMeter = struct {
    inner: std.mem.Allocator,
    alloc_bytes: u64 = 0,
    alloc_calls: u64 = 0,
    free_bytes: u64 = 0,
    free_calls: u64 = 0,
    update_bytes: u64 = 0,
    update_calls: u64 = 0,
    live_bytes: u64 = 0,
    peak_live_bytes: u64 = 0,

    /// Counter snapshot used to attribute one call's allocations to a phase.
    const Mark = struct { bytes: u64, calls: u64 };

    fn allocator(self: *AllocMeter) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *AllocMeter = @ptrCast(@alignCast(context));
        const result = self.inner.rawAlloc(len, alignment, ret_addr);
        if (result != null) {
            self.alloc_bytes += len;
            self.alloc_calls += 1;
            self.live_bytes +|= len;
            self.peak_live_bytes = @max(self.peak_live_bytes, self.live_bytes);
            allocationAllocated(@intFromPtr(result.?), len);
        }
        return result;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *AllocMeter = @ptrCast(@alignCast(context));
        return self.inner.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *AllocMeter = @ptrCast(@alignCast(context));
        return self.inner.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *AllocMeter = @ptrCast(@alignCast(context));
        self.free_bytes += memory.len;
        self.free_calls += 1;
        self.live_bytes -|= memory.len;
        allocationFreed(@intFromPtr(memory.ptr), memory.len);
        self.inner.rawFree(memory, alignment, ret_addr);
    }

    fn mark(self: *const AllocMeter) Mark {
        return .{ .bytes = self.alloc_bytes, .calls = self.alloc_calls };
    }

    fn clearFrame(self: *AllocMeter) void {
        self.alloc_bytes = 0;
        self.alloc_calls = 0;
        self.free_bytes = 0;
        self.free_calls = 0;
        self.update_bytes = 0;
        self.update_calls = 0;
        self.peak_live_bytes = self.live_bytes;
    }
};

/// Storage for the frame-thread meter. Only read when `alloc_meter_enabled`.
var alloc_meter: AllocMeter = .{ .inner = undefined };
/// Whether `ROC_RAY_ALLOC_STATS` asked for metering on this run.
var alloc_meter_enabled: bool = false;
/// Whether allocation counters should also be printed to stderr.
///
/// Observatory needs the meter for its cycle summaries, but recording must
/// not silently turn on a high-volume diagnostic stream or perturb an
/// application's ordinary stderr behavior.
var alloc_meter_reporting_enabled: bool = false;

/// Wrap `inner` in the meter when the environment asks for it, else pass it
/// through untouched so an unmetered run keeps its original allocator vtable.
fn meteredAllocator(inner: std.mem.Allocator, record_stats: bool) std.mem.Allocator {
    const requested = hostGetEnv(ALLOC_STATS_ENV);
    const reporting = requested != null and requested.?.len != 0 and !std.mem.eql(u8, requested.?, "0");
    alloc_meter_enabled = false;
    alloc_meter_reporting_enabled = false;
    if (!record_stats and !reporting) return inner;
    alloc_meter = .{ .inner = inner };
    alloc_meter_enabled = true;
    alloc_meter_reporting_enabled = reporting;
    return alloc_meter.allocator();
}

/// Snapshot the meter before a phase whose allocations are attributed on their own.
fn allocMeterMark() AllocMeter.Mark {
    if (!alloc_meter_enabled) return .{ .bytes = 0, .calls = 0 };
    return alloc_meter.mark();
}

/// Attribute everything allocated since `since` to this frame's `update` call.
fn allocMeterRecordUpdate(since: AllocMeter.Mark) void {
    if (!alloc_meter_enabled) return;
    alloc_meter.update_bytes += alloc_meter.alloc_bytes - since.bytes;
    alloc_meter.update_calls += alloc_meter.alloc_calls - since.calls;
}

/// Report and clear everything allocated before the first frame, so the
/// per-frame lines are not polluted by config and `init!`.
fn reportStartupAllocStats() void {
    if (!alloc_meter_enabled) return;
    if (alloc_meter_reporting_enabled) {
        std.debug.print(
            "[roc-ray-alloc] startup alloc_bytes={d} allocs={d} frees={d} free_bytes={d}\n",
            .{ alloc_meter.alloc_bytes, alloc_meter.alloc_calls, alloc_meter.free_calls, alloc_meter.free_bytes },
        );
    }
    alloc_meter.clearFrame();
}

/// Report and clear one host cycle's metered traffic.
fn reportCycleAllocStats(cycle_index: u64) void {
    if (!alloc_meter_enabled) return;
    if (alloc_meter_reporting_enabled) {
        std.debug.print(
            "[roc-ray-alloc] cycle={d} alloc_bytes={d} allocs={d} frees={d} free_bytes={d} update_bytes={d} update_allocs={d}\n",
            .{
                cycle_index,
                alloc_meter.alloc_bytes,
                alloc_meter.alloc_calls,
                alloc_meter.free_calls,
                alloc_meter.free_bytes,
                alloc_meter.update_bytes,
                alloc_meter.update_calls,
            },
        );
    }
    alloc_meter.clearFrame();
}

fn formatObservatoryDefaultPath(allocator: std.mem.Allocator, raw_name: []const u8, seconds: u64, collision: u32) ![]u8 {
    const epoch = std.time.epoch.EpochSeconds{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_time = epoch.getDaySeconds();
    var sanitized: [128]u8 = undefined;
    var name_len: usize = 0;
    for (raw_name) |byte| {
        if (name_len == sanitized.len) break;
        const portable = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
        const replacement: u8 = if (portable) byte else '-';
        if (replacement == '-' and name_len != 0 and sanitized[name_len - 1] == '-') continue;
        sanitized[name_len] = replacement;
        name_len += 1;
    }
    if (name_len == 0) {
        @memcpy(sanitized[0..3], "app");
        name_len = 3;
    }

    const suffix = if (collision <= 1) "" else try std.fmt.allocPrint(allocator, "-{d}", .{collision});
    defer if (collision > 1) allocator.free(suffix);
    return std.fmt.allocPrint(
        allocator,
        "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z-{s}{s}.rrstats",
        .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1, day_time.getHoursIntoDay(), day_time.getMinutesIntoHour(), day_time.getSecondsIntoMinute(), sanitized[0..name_len], suffix },
    );
}

fn reserveObservatoryPath(allocator: std.mem.Allocator, options: RuntimeOptions) ![]u8 {
    const io = mainThreadIo();
    if (options.stats_output) |explicit| return allocator.dupe(u8, explicit);
    const wall_nanos = std.Io.Clock.real.now(mainThreadIo()).nanoseconds;
    const seconds: u64 = @intCast(@max(@divFloor(wall_nanos, std.time.ns_per_s), 0));
    const raw_name = if (options.app_args.len == 0) "app" else portableAppName(std.mem.span(options.app_args[0]));
    var collision: u32 = 1;
    while (true) : (collision += 1) {
        const path = try formatObservatoryDefaultPath(allocator, raw_name, seconds, collision);
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return path,
            else => {
                allocator.free(path);
                return err;
            },
        };
        allocator.free(path);
        continue;
    }
}

test "observatory default paths use UTC sanitation fallback and collision suffixes" {
    const allocator = std.testing.allocator;
    const first = try formatObservatoryDefaultPath(allocator, "my app?!", 0, 1);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("19700101T000000Z-my-app-.rrstats", first);
    const fallback = try formatObservatoryDefaultPath(allocator, "", 0, 1);
    defer allocator.free(fallback);
    try std.testing.expectEqualStrings("19700101T000000Z-app.rrstats", fallback);
    const second = try formatObservatoryDefaultPath(allocator, "app", 0, 2);
    defer allocator.free(second);
    try std.testing.expectEqualStrings("19700101T000000Z-app-2.rrstats", second);
    const third = try formatObservatoryDefaultPath(allocator, "app", 0, 3);
    defer allocator.free(third);
    try std.testing.expectEqualStrings("19700101T000000Z-app-3.rrstats", third);
}

const ObservatoryRecording = struct { session: observatory.Session, path: []u8 };

fn portableBaseName(path: []const u8) []const u8 {
    var start: usize = 0;
    for (path, 0..) |byte, index| {
        if (byte == '/' or byte == '\\') start = index + 1;
    }
    return if (start == path.len) "unavailable" else path[start..];
}

fn portableAppName(path: []const u8) []const u8 {
    const executable = portableBaseName(path);
    const generic = std.mem.eql(u8, executable, "main") or
        std.mem.eql(u8, executable, "main.exe") or
        std.mem.eql(u8, executable, "main.roc");
    if (!generic) return executable;

    const executable_start = path.len - executable.len;
    if (executable_start == 0) return executable;
    const parent = path[0 .. executable_start - 1];
    const parent_name = portableBaseName(parent);
    return if (std.mem.eql(u8, parent_name, "unavailable")) executable else parent_name;
}

fn startObservatory(allocator: std.mem.Allocator, options: RuntimeOptions) !ObservatoryRecording {
    const buffer_bytes = std.math.mul(u64, options.stats_buffer_mib, 1024 * 1024) catch return error.InvalidArgument;
    // Each retained chunk also has one free-list and one ready-queue index.
    // Count those arrays inside the operator-selected recorder memory bound.
    const retained_bytes_per_chunk = @sizeOf(observatory.Chunk) + 2 * @sizeOf(usize);
    const chunks: usize = @intCast(buffer_bytes / retained_bytes_per_chunk);
    const max_output_bytes = std.math.mul(u64, options.stats_max_mib, 1024 * 1024) catch return error.InvalidArgument;
    const executable_argument = if (options.app_args.len == 0) "unavailable" else std.mem.span(options.app_args[0]);
    const executable_name = portableBaseName(executable_argument);
    const io = mainThreadIo();
    const clock_resolution = std.Io.Clock.awake.resolution(io) catch std.Io.Duration{ .nanoseconds = 0 };
    const utc_origin = std.Io.Clock.real.now(io).nanoseconds;
    while (true) {
        const path = try reserveObservatoryPath(allocator, options);
        const session = observatory.Session.start(allocator, .{
            .path = path,
            .chunk_count = chunks,
            .summary_reserve = @min(chunks, 8),
            .max_output_bytes = max_output_bytes,
            .detail = switch (options.stats_detail) {
                .summary => .summary,
                .standard => .standard,
                .full => .full,
                .debug => .debug,
            },
            .payloads = switch (options.payloads()) {
                .none => .none,
                .hashed => .hashed,
                .full => .full,
            },
            .wait_when_full = options.waitWhenFull(),
            .driver = if (options.specDriven()) .spec else .live,
            .app_build = executableBuildHash(),
            .host_build = host_build_identity,
            .rocray_version = rocray_build_version,
            .roc_compiler_built_with = if (roc_compiler_built_with.len == 0) "unavailable" else roc_compiler_built_with,
            .target_profile = observatoryTargetProfile(options.headless),
            .backend = observatoryBackendName(options.headless),
            .executable_name = executable_name,
            .app_name = portableAppName(executable_argument),
            .clock_resolution_ns = @intCast(@max(clock_resolution.nanoseconds, 0)),
            .utc_origin_unix_ns = @intCast(@max(utc_origin, 0)),
            .benchmark_writer_delay_ms = observatoryBenchmarkWriterDelayMs(
                hostGetEnv(OBSERVATORY_BENCH_WRITER_DELAY_ENV),
            ),
        }) catch |err| {
            allocator.free(path);
            // Generated names promise collision suffixing even when another
            // process wins between our access check and exclusive creation.
            switch (err) {
                error.AlreadyExists => if (options.stats_output == null) continue else return err,
                else => return err,
            }
        };
        return .{ .session = session, .path = path };
    }
}

/// Identifies the host half of a recording: the RocRay version when a release
/// embeds one, the compiler it was built for, and the build mode.
const host_build_identity = "rocray " ++ rocray_build_version ++ "; roc " ++ (if (roc_compiler_built_with.len == 0) "unavailable" else roc_compiler_built_with) ++ "; " ++ @tagName(builtin.mode);

var executable_build_hash: [16]u8 = undefined;

/// A hash of the running executable, which links the app and the host into
/// one file, so one value identifies the build of both. `unavailable` when
/// the file cannot be read.
fn executableBuildHash() []const u8 {
    const io = mainThreadIo();
    const file = std.process.openExecutable(io, .{}) catch return "unavailable";
    defer file.close(io);
    var hasher = std.hash.Wyhash.init(0);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    while (true) {
        const bytes = reader.interface.peekGreedy(1) catch break;
        hasher.update(bytes);
        reader.interface.toss(bytes.len);
    }
    return std.fmt.bufPrint(&executable_build_hash, "{x:0>16}", .{hasher.final()}) catch "unavailable";
}

fn startObservatoryIfEnabled(allocator: std.mem.Allocator, options: RuntimeOptions) !?ObservatoryRecording {
    if (!options.record_stats) return null;
    return try startObservatory(allocator, options);
}

test "observatory executable metadata basename is portable" {
    try std.testing.expectEqualStrings("app", portableBaseName("/opt/games/app"));
    try std.testing.expectEqualStrings("app.exe", portableBaseName("C:\\games\\app.exe"));
    try std.testing.expectEqualStrings("app", portableBaseName("app"));
    try std.testing.expectEqualStrings("unavailable", portableBaseName("/"));
    try std.testing.expectEqualStrings("particles", portableAppName("/tmp/examples/particles/main.roc"));
    try std.testing.expectEqualStrings("particles", portableAppName("C:\\examples\\particles\\main.exe"));
    try std.testing.expectEqualStrings("particles", portableAppName("/opt/games/particles"));
    try std.testing.expectEqualStrings("main.roc", portableAppName("main.roc"));
}

test "disabled observatory path performs no recorder startup work" {
    var options = RuntimeOptions{};
    options.stats_output = "must-not-exist-disabled.rrstats";
    var allocations = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const before = active_observatory;
    try std.testing.expect(try startObservatoryIfEnabled(allocations.allocator(), options) == null);
    try std.testing.expectEqual(@as(usize, 0), allocations.allocations);
    try std.testing.expect(!allocations.has_induced_failure);
    try std.testing.expect(active_observatory == before);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, options.stats_output.?, .{}));
}

test "Observatory benchmark writer delay is bounded and opt in" {
    try std.testing.expectEqual(@as(u32, 0), observatoryBenchmarkWriterDelayMs(null));
    try std.testing.expectEqual(@as(u32, 0), observatoryBenchmarkWriterDelayMs("invalid"));
    try std.testing.expectEqual(@as(u32, 7), observatoryBenchmarkWriterDelayMs("7"));
    try std.testing.expectEqual(@as(u32, 10_000), observatoryBenchmarkWriterDelayMs("99999"));
}

fn recordObservatoryCycle(cycle: u64, started_ns: i96, update_ns: u64, render_ns: u64, task_ns: u64) void {
    const session = active_observatory orelse return;
    const duration_ns: u64 = @intCast(@max(observatoryAwakeNs() - started_ns, 0));
    const measured_ns = update_ns +| render_ns +| task_ns;
    _ = session.recordCycle(.{
        .cycle = cycle,
        .start_ns = @intCast(@max(started_ns - observatory_origin_ns, 0)),
        .duration_ns = duration_ns,
        .update_ns = update_ns,
        .render_callback_ns = render_ns,
        .task_executor_ns = task_ns,
        .host_other_ns = duration_ns -| measured_ns,
        .alloc_bytes = alloc_meter.alloc_bytes,
        .alloc_calls = alloc_meter.alloc_calls,
        .free_bytes = alloc_meter.free_bytes,
        .free_calls = alloc_meter.free_calls,
        .live_bytes = alloc_meter.live_bytes,
        .peak_live_bytes = alloc_meter.peak_live_bytes,
        .update_alloc_bytes = alloc_meter.update_bytes,
        .update_alloc_calls = alloc_meter.update_calls,
        .task_events = observatory_cycle_counts.task,
        .effect_calls = observatory_cycle_counts.effect,
        .draw_calls = observatory_draw_calls,
        .resource_events = observatory_cycle_counts.resource,
        .queue_events = observatory_cycle_counts.queue,
    });
    _ = session.flushGaps(cycle, traceNowNs());
    if (session.failed() and !observatory_failure_reported) {
        observatory_failure_reported = true;
        std.log.err("RocRay Observatory writer failed; recording stopped and the application will continue", .{});
    } else if (session.outputLimited() and !observatory_failure_reported) {
        observatory_failure_reported = true;
        std.log.err("RocRay Observatory reached its output limit; the application will continue", .{});
    }
}

/// Records automatic application callback time separately from hosted-effect
/// time. Cycles already summarize update!, render!, and task-pump duration;
/// init! has no enclosing host cycle, so it always receives its own row.
fn recordObservatoryCallback(
    phase: observatory.CallbackPhase,
    cycle: u64,
    started_ns: i96,
    duration_ns: u64,
    outcome: observatory.CallbackOutcome,
    name: []const u8,
) void {
    const session = active_observatory orelse return;
    _ = session.recordCallback(.{
        .cycle = cycle,
        .timestamp_ns = @intCast(@max(started_ns - observatory_origin_ns, 0)),
        .kind = @backingInt(phase),
        .duration_ns = duration_ns,
        .value_a = @backingInt(outcome),
        .name = name,
        .seq = last_entry_end_seq,
    });
}

fn recordObservatoryDrawSummary(presented: bool, render_ns: u64) void {
    const session = active_observatory orelse return;
    _ = session.recordDraw(.{
        .cycle = observatory_cycle,
        .timestamp_ns = traceNowNs(),
        .kind = 0,
        .duration_ns = render_ns,
        .value_a = observatory_draw_calls,
        .value_b = @intFromBool(presented),
        .name = "public_draw_effects",
    });
    _ = session.recordGpu(.{
        .cycle = observatory_cycle,
        .timestamp_ns = traceNowNs(),
        .kind = 1,
        // Host callback time only. This is deliberately not called GPU time.
        .duration_ns = render_ns,
        .value_a = @intFromBool(presented),
        .name = if (presented) "presentation_completed" else "presentation_not_completed",
    });
}

const BackendTimingFact = struct { kind: u8, duration: u64, name: []const u8 };

fn backendTimingFacts(timing: BackendFrameTiming, headless: bool) [4]BackendTimingFact {
    return if (headless)
        [_]BackendTimingFact{
            .{ .kind = 4, .duration = timing.render_callback_ns, .name = "render_callback" },
            .{ .kind = 5, .duration = 0, .name = "begin_drawing_unavailable_headless" },
            .{ .kind = 6, .duration = 0, .name = "host_draw_submission_omitted_headless" },
            .{ .kind = 7, .duration = 0, .name = "presentation_and_pacing_unavailable_headless" },
        }
    else
        [_]BackendTimingFact{
            .{ .kind = 4, .duration = timing.render_callback_ns, .name = "render_callback" },
            .{ .kind = 5, .duration = timing.begin_drawing_ns, .name = "begin_drawing" },
            .{ .kind = 6, .duration = timing.host_submission_ns, .name = "host_draw_submission" },
            .{ .kind = 7, .duration = timing.end_drawing_ns, .name = "end_drawing_including_presentation_and_pacing" },
        };
}

fn recordObservatoryBackendTiming(timing: BackendFrameTiming, headless: bool) void {
    const session = active_observatory orelse return;
    const facts = backendTimingFacts(timing, headless);
    for (facts) |fact| _ = session.recordGpu(.{
        .cycle = observatory_cycle,
        .timestamp_ns = traceNowNs(),
        .kind = fact.kind,
        .duration_ns = fact.duration,
        .name = fact.name,
    });
}

test "backend phase facts never split opaque presentation from pacing" {
    const timing = BackendFrameTiming{ .render_callback_ns = 1, .begin_drawing_ns = 2, .host_submission_ns = 3, .end_drawing_ns = 4 };
    const native = backendTimingFacts(timing, false);
    try std.testing.expectEqual(@as(u64, 1), native[0].duration);
    try std.testing.expectEqual(@as(u64, 4), native[3].duration);
    try std.testing.expectEqualStrings("end_drawing_including_presentation_and_pacing", native[3].name);
    const headless = backendTimingFacts(timing, true);
    try std.testing.expectEqual(@as(u64, 1), headless[0].duration);
    try std.testing.expectEqual(@as(u64, 0), headless[1].duration);
    try std.testing.expectEqual(@as(u64, 0), headless[2].duration);
    try std.testing.expectEqual(@as(u64, 0), headless[3].duration);
    try std.testing.expectEqualStrings("presentation_and_pacing_unavailable_headless", headless[3].name);
}

fn observatoryBackendName(headless: bool) []const u8 {
    return if (headless) "headless_stub" else "raylib_native";
}

fn observatoryTargetProfile(headless: bool) []const u8 {
    return if (headless) "native-headless" else "native-graphical";
}

fn observatoryPacingName(pacing: abi.AppFramePacingTag) []const u8 {
    return switch (pacing) {
        .VSync => "vsync_requested",
        .Capped => "host_fps_cap",
        .Uncapped => "uncapped",
    };
}

fn recordObservatoryBackendFacts(app_config: AppConfig, headless: bool) void {
    const session = active_observatory orelse return;
    _ = session.recordGpu(.{
        .cycle = 0,
        .timestamp_ns = traceNowNs(),
        .kind = 0,
        .value_a = @intFromBool(headless),
        .name = observatoryBackendName(headless),
    });
    _ = session.recordGpu(.{
        .cycle = 0,
        .timestamp_ns = traceNowNs(),
        .kind = 2,
        .value_a = @intFromBool(app_config.frame_pacing.tag == .VSync),
        .value_b = @intCast(startupFrameCap(app_config.frame_pacing)),
        .name = observatoryPacingName(app_config.frame_pacing.tag),
    });
    _ = session.recordGpu(.{
        .cycle = 0,
        .timestamp_ns = traceNowNs(),
        .kind = 3,
        .name = if (headless) "gpu_timing_unavailable_headless" else "gpu_timing_unavailable_raylib_no_nonstalling_query",
    });
    // Keep a missing query distinct from a driver granting zero samples.
    const samples = if (headless) null else raylib.defaultFramebufferSamples();
    _ = session.recordGpu(.{
        .cycle = 0,
        .timestamp_ns = traceNowNs(),
        .kind = 8,
        .value_a = if (app_config.antialiasing == .prefer_msaa4x) raylib.msaa_hint_samples else 0,
        .value_b = samples orelse 0,
        .name = if (samples != null) "default_framebuffer_samples" else "default_framebuffer_samples_unavailable",
    });
}

test "backend facts distinguish native headless and honest pacing profiles" {
    try std.testing.expectEqualStrings("native-graphical", observatoryTargetProfile(false));
    try std.testing.expectEqualStrings("native-headless", observatoryTargetProfile(true));
    try std.testing.expectEqualStrings("raylib_native", observatoryBackendName(false));
    try std.testing.expectEqualStrings("headless_stub", observatoryBackendName(true));
    try std.testing.expectEqualStrings("vsync_requested", observatoryPacingName(.VSync));
    try std.testing.expectEqualStrings("host_fps_cap", observatoryPacingName(.Capped));
    try std.testing.expectEqualStrings("uncapped", observatoryPacingName(.Uncapped));
}

fn recordStructuralLatency(kind: u8, subject_id: u64, parent_id: u64, started_ns: u64, name: []const u8) void {
    const session = active_observatory orelse return;
    if (!observatory_task_detail) return;
    const now = traceNowNs();
    _ = session.recordLatency(.{
        .cycle = observatory_cycle,
        .timestamp_ns = now,
        .kind = kind,
        .subject_id = subject_id,
        .parent_id = parent_id,
        .duration_ns = now -| started_ns,
        .name = name,
    });
}

fn recordAllocationEvent(kind: u8, id: u64, bytes: usize, prior_bytes: usize) void {
    const session = active_observatory orelse return;
    if (!observatory_full_detail) return;
    _ = session.recordAllocation(.{
        .cycle = observatory_cycle,
        .timestamp_ns = traceNowNs(),
        .kind = kind | (@as(u8, @backingInt(active_phase)) << 4),
        .subject_id = id,
        .parent_id = AppTasks.executingTaskId(),
        .duration_ns = activeTraceZoneToken(),
        .value_a = bytes,
        .value_b = prior_bytes,
        .name = switch (kind) {
            0 => "alloc",
            1 => "free",
            2 => "realloc_move",
            else => "realloc_in_place",
        },
    });
}

fn allocationAllocated(pointer: usize, bytes: usize) void {
    if (!observatory_full_detail) return;
    const moving = allocation_realloc_id != 0;
    const id = if (moving) allocation_realloc_id else observatory_next_allocation_id;
    if (!moving) observatory_next_allocation_id +|= 1;
    allocation_realloc_in_place = moving and pointer == allocation_realloc_old_pointer;
    if (!allocation_identities.put(pointer, id, bytes)) {
        if (active_observatory) |session| session.noteLoss(.allocation_lifecycle, 1);
        return;
    }
    recordAllocationEvent(if (!moving) 0 else if (allocation_realloc_in_place) 3 else 2, id, bytes, if (moving) allocation_realloc_old_bytes else 0);
}

fn allocationFreed(pointer: usize, bytes: usize) void {
    if (!observatory_full_detail) return;
    if (allocation_realloc_in_place and allocation_realloc_old_pointer == pointer) return;
    const identity = allocation_identities.take(pointer) orelse return;
    if (allocation_realloc_id == identity.id and allocation_realloc_old_pointer == pointer) return;
    recordAllocationEvent(1, identity.id, bytes, identity.bytes);
}

fn runNormalApp(roc_host: *RocHost, allocator: std.mem.Allocator, app_config: AppConfig, options: RuntimeOptions) c_int {
    beginAppLifetime();
    var title_stack: [CSTRING_STACK_CAPACITY:0]u8 = undefined;
    var window_title = makeTempCString(allocator, &title_stack, app_config.title.asSlice()) catch {
        std.log.err("failed to allocate app window title", .{});
        return 1;
    };
    defer window_title.deinit();

    var input = InputState.init(roc_host);
    defer input.deinit();

    raylib.setConfigFlags(raylib.windowConfigFlags(.{
        .resizable = app_config.resizing == .resizable,
        .fullscreen = app_config.display == .fullscreen,
        .prefer_msaa_4x = app_config.antialiasing == .prefer_msaa4x,
        .vsync = app_config.frame_pacing.tag == .VSync,
        .visible = app_config.visibility == .visible and !options.hidden,
    }));
    raylib.initWindow(
        app_config.width,
        app_config.height,
        window_title.ptr,
    );
    defer traceTeardown("window_closed");
    defer raylib.closeWindow();
    recordObservatoryBackendFacts(app_config, false);
    // Chained behind raylib's own callbacks, so it needs the window too. Every
    // key, button, wheel and character event between two polls is recorded
    // from here on; without the hook the host would be back to comparing two
    // levels, which loses whatever happened in between.
    if (!raylib.installInputEventCallbacks()) {
        std.log.warn("no GLFW window to record input events on; edges fall back to level sampling", .{});
    }
    // Both of these need a live window: InitWindow zeroes raylib's CORE state
    // and writes exitKey = KEY_ESCAPE, so an earlier SetExitKey is discarded,
    // and SetWindowMinSize needs the window handle.
    if (app_config.min_size.tag == .AtLeast) {
        const minimum = app_config.min_size.payload_at_least();
        raylib.suggestWindowMinSize(minimum.width, minimum.height);
    }
    active_exit_key = raylibExitKey(app_config.exit_key);
    raylib.setExitKey(active_exit_key);
    // Under `Deliver` the close button reports to `update!` instead of ending
    // the loop. The exit key is unaffected: raylib raises the close flag for
    // it directly, so it still ends the loop below.
    if (app_config.close_request == .deliver and !raylib.deliverCloseRequests()) {
        std.log.warn("no GLFW window to watch for close requests; the close button will end the app", .{});
    }
    raylib.setTargetFps(startupFrameCap(app_config.frame_pacing));
    const configured_cursor_mode = app_config.cursor_mode;
    active_cursor_focus = .{ .desired = configured_cursor_mode, .was_focused = false };
    applyCursorMode(configured_cursor_mode);
    active_mouse_cursor_code = 255;

    // Seed raylib's PRNG with a run-varying value. We avoid OS entropy APIs
    // (not uniformly available across our -nostdlib targets) and instead use
    // ASLR: the address of a live object differs run-to-run on PIE builds.
    raylib.setRandomSeed(@truncate(@intFromPtr(roc_host)));

    // Audio device must be ready before init! generates/plays any sounds.
    raylib.initAudioDevice();
    defer traceTeardown("audio_closed");
    defer raylib.closeAudioDevice();
    defer traceTeardown("resources_released");
    defer deinitResources();

    // Capture setup must follow InitWindow, because arming a recording sizes
    // its frames from the real framebuffer. Registered after closeWindow's
    // defer so LIFO ordering finalizes the file while the window still lives.
    configureCapture(app_config);
    defer traceTeardown("capture_finalized");
    defer finalizeCapture();

    // The task registry joins its workers before delivery reservations and
    // byte-list heap resources are torn down.
    defer traceTeardown("worker_reservations_released");
    defer file_bytes_delivery_reservations.clearAfterWorkStops();
    defer cmd_effect.clearAfterWorkStops();

    var app_tasks = AppTasks.init(allocator, hostGetEnv(TRACE_TASKS_ENV) != null) catch |err| {
        std.log.err("roc-ray: could not start the task runtime: {s}", .{@errorName(err)});
        trace_ending = "error";
        stopLoop("task_runtime_unavailable", "startup");
        return 1;
    };
    defer traceTeardown("tasks_joined");
    defer app_tasks.deinit();
    if (active_observatory) |session| {
        app_tasks.setObserver(taskObserver(session));
    }
    // Registered after the registry's own teardown, so LIFO runs it first:
    // a task parked in `Cmd.Runner.run!` cannot be cancelled out of a child it is
    // waiting on, so every child is ended before the runtime tries to join
    // the worker holding one.
    defer traceTeardown("children_ended");
    defer cmd_effect.killLiveChildren();
    defer traceTeardown("sqlite_interrupted");
    defer sqlite_effect.interruptAll();
    app_tasks.activate();
    // `Http.Client.send!` drives std.http.Client over the same runtime, so it needs
    // the same handle the task registry holds. Withdrawn before the registry
    // tears the runtime down, so a late send reports a stopped app instead of
    // reaching a dead event loop.
    if (app_tasks.rt) |rt| {
        http_effect.activate(rt, hostGetEnv(TRACE_TASKS_ENV) != null);
        tcp_effect.activate(rt, hostGetEnv(TRACE_TASKS_ENV) != null);
    }
    defer traceTeardown("http_withdrawn");
    defer http_effect.deactivate();
    defer traceTeardown("tcp_withdrawn");
    defer tcp_effect.deactivate();

    const init_started_ns = observatoryMeasurementStart();
    const init_result = initModel();
    const init_duration_ns = observatoryMeasurementElapsed(init_started_ns);
    recordObservatoryCallback(
        .init,
        0,
        init_started_ns,
        init_duration_ns,
        if (init_result.isErr()) .application_error else .success,
        "init!",
    );
    if (init_result.isErr()) {
        const err_code = init_result.getErr();
        if (TRACE_HOST) std.log.debug("[HOST] init returned Err({d})", .{err_code});
        stopLoop("init_exit", "startup");
        return initExitCode(err_code);
    }

    var boxed_model = init_result.getOk();
    var exit_code: i32 = 0;
    var cycle_count: u64 = 0;

    // Outlives the cycle: a task that finishes while `update!` is running
    // answers on the next input, so its message waits here in between.
    var staging = TaskResultStaging{};
    defer staging.release(roc_host);

    reportStartupAllocStats();
    // Until a `break` below says otherwise, the loop ends because raylib
    // ended it: the user closed the window or pressed the exit key.
    stopLoop(window_ended_loop, "between_cycles");
    while (!raylib.windowShouldClose()) {
        // A scripted request stands in for the close button. Under `Exit` it
        // ends the loop here, before this cycle's input, exactly where a real
        // click would have ended it; under `Deliver` it rides the input.
        const scripted_close = scriptedCloseRequest(options.close_script, cycle_count);
        if (scripted_close) traceSpecStep(cycle_count, "{{\"step\":\"close\",\"cycle\":{d},\"policy\":\"{s}\"}}", .{ cycle_count, @tagName(app_config.close_request) });
        if (scripted_close and app_config.close_request == .exit) {
            stopLoop("close_request", "between_cycles");
            break;
        }
        observatory_cycle = cycle_count;
        observatory_draw_calls = 0;
        observatory_cycle_counts = .{};
        const structural_input_id = observatory_next_input_id;
        observatory_current_input_id = structural_input_id;
        observatory_next_input_id +|= 1;
        const structural_input_ns = traceNowNs();
        const stats_cycle_start = observatoryMeasurementStart();
        var stats_task_ns: u64 = 0;
        var stats_update_ns: u64 = 0;
        var stats_render_ns: u64 = 0;
        app_tasks.pump(cycle_count, .yield);
        stats_task_ns +|= app_tasks.last_pump_ns;
        stageTaskResults(&app_tasks, &staging, roc_host);
        const callbacks = CycleCallbackSchedule.forInput(true);
        std.debug.assert(callbacks.updates == 1);
        // Sample raylib's monotonic clock (seconds since window init) at the
        // start of the frame and expose it as nanoseconds. frame_time is
        // raylib's own delta, forced to 0 on the first frame -- unless a
        // fixed-step recording is running, which substitutes an exact delta so
        // the captured animation is smooth and reproducible.
        const real_ns: u64 = @intFromFloat(raylib.getTime() * 1_000_000_000.0);
        const fixed_step = capture_session.fixedStepSeconds();
        const frame_time: f32 = if (cycle_count == 0) 0 else (fixed_step orelse raylib.getFrameTime());
        const now_ns: u64 = captureAdjustedClock(real_ns, fixed_step);
        updateMusicStreams();
        // Sampled before input so the cursor-focus service below sees this
        // cycle's focus; the close request is this cycle's interval event and
        // is filled in where it is taken, just before `update!`.
        var window = windowState(false);

        applyInputScripts(options, cycle_count);
        // Text is taken first, and either way: a scripted frame that left the
        // hardware characters behind would deliver them on the next one, and
        // which source the text came from decides whose text events the cycle
        // takes below.
        const typed_text = raylib.takeTextInput();
        const scripted_text = takeVirtualText();
        const text_input = scripted_text orelse typed_text;
        input.updateFromRaylib(if (scripted_text != null) .virtual else .hardware);
        // A hardware press of the exit key already ended the loop inside
        // raylib; a scripted one ends it here, before `update!` sees it.
        if (exitKeyPressedBy(if (virtual_keys_active) .virtual else .hardware)) {
            traceVirtualExitKey(options, cycle_count, staging.count());
            stopLoop("exit_key", "before_update");
            break;
        }
        const mouse_pos = if (virtual_mouse_active)
            raylib.Vec2{ .x = virtual_mouse_x, .y = virtual_mouse_y }
        else
            raylib.getMousePosition();
        const mouse_delta = if (virtual_mouse_active) virtualMouseDelta() else raylib.getMouseDelta();
        // Taken either way: notches turned while the pointer was scripted
        // would otherwise land on the cycle the app hands it back.
        const hardware_wheel = raylib.takeMouseWheelMove();
        // Preserve the delta raylib already sampled for this focus cycle, then
        // reassert an authorized lock. DisableCursor can warp the native cursor;
        // doing it after sampling avoids replacing real motion with that warp.
        serviceCursorFocus(window.focus == .focused);
        const mouse_wheel = if (virtual_mouse_active)
            raylib.Vec2{ .x = 0, .y = virtual_mouse_wheel }
        else
            hardware_wheel;
        if (virtual_mouse_active) {
            recordVirtualMousePosition();
            // A real wheel reports movement for one interval and then returns
            // to zero, so consume the scripted value rather than reporting it
            // again on every subsequent frame.
            virtual_mouse_wheel = 0;
        }
        const input_snapshot = input.hostState(
            mouse_pos.x,
            mouse_pos.y,
            mouse_delta,
            mouse_wheel,
            text_input,
        );
        if (text_input.overflowed and !raylib.recordedTextPressureAvailable()) recordInputOverflow("text input overflow", text_input.codepoints.len);
        // raylib owns the dropped paths only until they are released, so they
        // are copied into Roc strings first and handed back immediately. The
        // pointer position is this cycle's, which is where the drop landed.
        const dropped_paths = raylib.takeDroppedFiles();
        // A scripted drop stands in for a real one in a windowed test run.
        const dropped = if (dropped_paths.len == 0 and active_drop_script != null)
            scriptedDropsSnapshot(roc_host, cycle_count)
        else
            droppedFilesSnapshot(roc_host, dropped_paths, .{ .x = mouse_pos.x, .y = mouse_pos.y });
        if (dropped.overflowed) recordInputOverflow("dropped files overflow", dropped.files.len());
        raylib.releaseDroppedFiles();

        last_frame_nanos = now_ns;
        last_wall_nanos = real_ns;
        // One call, before the drawing scope opens. `update!` changes host
        // state directly and spawns tasks while it runs; drawing is refused by
        // the phase guard.
        const stats_update_start = observatoryMeasurementStart();
        recordStructuralLatency(0, structural_input_id, 0, structural_input_ns, "input_to_update");
        // Taken every cycle, so a request is reported on exactly one input.
        window.close_requested = if (raylib.takeCloseRequest() or scripted_close) .requested else .no_request;
        const update_result = updateOnce(&boxed_model, .{
            .devices = input_snapshot,
            .window = window,
            .time = .{
                .cycle_count = cycle_count,
                .simulation_nanos = now_ns,
                .monotonic_nanos = real_ns,
                .elapsed_seconds = frame_time,
            },
            .task_results = staging.take(roc_host),
            .capture = captureStateForStep(),
            .dropped = dropped.files,
            .dropped_status = inputStatus(dropped.overflowed),
        });
        stats_update_ns = observatoryMeasurementElapsed(stats_update_start);
        recordObservatoryCallback(
            .update,
            cycle_count,
            stats_update_start,
            stats_update_ns,
            if (update_result.tag == .Err) .application_error else .success,
            "update!",
        );
        if (update_result.tag == .Err) {
            exit_code = @intCast(update_result.payload_err());
            if (TRACE_HOST) std.log.debug("[HOST] update returned Err({d})", .{exit_code});
            stopLoop("update_exit", "update");
            recordObservatoryCycle(cycle_count, stats_cycle_start, stats_update_ns, stats_render_ns, stats_task_ns);
            recordObservatoryDrawSummary(false, 0);
            break;
        }
        boxed_model = update_result.payload_ok();
        // Newly spawned tasks run to their first park before the frame is
        // drawn, so their waiting overlaps rendering.
        app_tasks.pump(cycle_count, .yield);
        stats_task_ns +|= app_tasks.last_pump_ns;

        // This graphical backend schedules one optional presentation for every
        // cycle. A backend that omits it still calls update once for the fresh
        // input above; presentation is not another transition.
        if (callbacks.presentations == 1) {
            const render_result = renderFrame(takeModelForRender(&boxed_model));
            stats_render_ns = observatory_backend_timing.render_callback_ns;
            recordObservatoryCallback(
                .render,
                cycle_count,
                observatory_backend_timing.render_callback_started_ns,
                stats_render_ns,
                if (render_result.isErr()) .application_error else .success,
                "render!",
            );
            recordObservatoryBackendTiming(observatory_backend_timing, false);
            if (render_result.isErr()) {
                exit_code = @intCast(render_result.getErr());
                if (TRACE_HOST) std.log.debug("[HOST] render returned Err({d})", .{exit_code});
                stopLoop("render_exit", "render");
                recordObservatoryDrawSummary(false, stats_render_ns);
                recordObservatoryCycle(cycle_count, stats_cycle_start, stats_update_ns, stats_render_ns, stats_task_ns);
                break;
            }
            boxed_model = render_result.getOk();
            recordStructuralLatency(1, structural_input_id, 0, structural_input_ns, "input_to_end_drawing_including_pacing");
        }
        drainRetiredResources();
        recordObservatoryDrawSummary(callbacks.presentations == 1, stats_render_ns);
        recordObservatoryCycle(cycle_count, stats_cycle_start, stats_update_ns, stats_render_ns, stats_task_ns);
        reportCycleAllocStats(cycle_count);
        cycle_count += 1;

        if (exit_requested) |code| {
            exit_code = @intCast(code);
            stopLoop("app_exit", "between_cycles");
            break;
        }

        // A bounded unattended run ends itself once it has presented the
        // frames it was asked for, exactly as if the window had been closed.
        if (options.frames) |limit| {
            if (cycle_count >= limit) {
                traceSpecStep(cycle_count, "{{\"step\":\"frame_limit\",\"cycle\":{d},\"limit\":{d}}}", .{ cycle_count, limit });
                stopLoop("frame_limit", "between_cycles");
                break;
            }
        }
    }
    // raylib raises the same flag for the close button and for the exit key,
    // in the callback that received either, so neither reaches a cycle. The
    // key's press is still waiting in the edges no cycle sampled.
    if (trace_end_reason.ptr == window_ended_loop.ptr) {
        stopLoop(if (raylib.hardwareKeyPressPending(active_exit_key)) "exit_key" else "close_request", "between_cycles");
    }

    traceTeardownBegin();
    dropFinalModel(boxed_model);
    return finalExitCode(exit_code);
}

fn consumeHeadlessPcm() void {
    _ = pcm_queue.consumeBlock();
}

fn runHeadlessApp(roc_host: *RocHost, app_config: AppConfig, options: RuntimeOptions) c_int {
    const frames = options.headless_frames;
    beginAppLifetime();
    resetHeadlessRuntime(app_config);
    recordObservatoryBackendFacts(app_config, true);
    active_exit_key = raylibExitKey(app_config.exit_key);
    defer traceTeardown("resources_released");
    defer deinitResources();
    // A failed or early-exiting run must not poison the next app lifetime.
    defer traceTeardown("worker_reservations_released");
    defer file_bytes_delivery_reservations.clearAfterWorkStops();
    defer cmd_effect.clearAfterWorkStops();

    var input = InputState.init(roc_host);
    defer input.deinit();

    var app_tasks = AppTasks.init(allocatorFromHost(roc_host), hostGetEnv(TRACE_TASKS_ENV) != null) catch |err| {
        std.log.err("roc-ray: could not start the task runtime: {s}", .{@errorName(err)});
        trace_ending = "error";
        stopLoop("task_runtime_unavailable", "startup");
        return 1;
    };
    defer traceTeardown("tasks_joined");
    defer app_tasks.deinit();
    if (active_observatory) |session| {
        app_tasks.setObserver(taskObserver(session));
    }
    // Registered after the registry's own teardown, so LIFO runs it first:
    // a task parked in `Cmd.Runner.run!` cannot be cancelled out of a child it is
    // waiting on, so every child is ended before the runtime tries to join
    // the worker holding one.
    defer traceTeardown("children_ended");
    defer cmd_effect.killLiveChildren();
    defer traceTeardown("sqlite_interrupted");
    defer sqlite_effect.interruptAll();
    app_tasks.activate();
    // `Http.Client.send!` drives std.http.Client over the same runtime, so it needs
    // the same handle the task registry holds. Withdrawn before the registry
    // tears the runtime down, so a late send reports a stopped app instead of
    // reaching a dead event loop.
    if (app_tasks.rt) |rt| {
        http_effect.activate(rt, hostGetEnv(TRACE_TASKS_ENV) != null);
        tcp_effect.activate(rt, hostGetEnv(TRACE_TASKS_ENV) != null);
    }
    defer traceTeardown("http_withdrawn");
    defer http_effect.deactivate();
    defer traceTeardown("tcp_withdrawn");
    defer tcp_effect.deactivate();

    const init_started_ns = observatoryMeasurementStart();
    const init_result = initModel();
    const init_duration_ns = observatoryMeasurementElapsed(init_started_ns);
    recordObservatoryCallback(
        .init,
        0,
        init_started_ns,
        init_duration_ns,
        if (init_result.isErr()) .application_error else .success,
        "init!",
    );
    if (init_result.isErr()) {
        const err_code = init_result.getErr();
        if (TRACE_HOST) std.log.debug("[HOST] init returned Err({d})", .{err_code});
        stopLoop("init_exit", "startup");
        return initExitCode(err_code);
    }

    var boxed_model = init_result.getOk();
    var exit_code: i32 = 0;
    var cycle_count: u64 = 0;

    // Outlives the cycle: a task that finishes while `update!` is running
    // answers on the next input, so its message waits here in between.
    var staging = TaskResultStaging{};
    defer staging.release(roc_host);

    reportStartupAllocStats();
    // What a headless run does that a windowed one does not, said once: no
    // window, audio device or GPU; a clock that advances by one fixed step a
    // cycle whatever the real time; and cycles paced to that step only while
    // a task is live, because task timers are real time.
    traceSpecStep(0, "{{\"step\":\"headless\",\"cycle_ns\":{d},\"paced\":\"while_a_task_is_live\",\"frame_limit\":{d}}}", .{ HEADLESS_FRAME_NANOS, frames });
    stopLoop("frame_limit", "between_cycles");
    while (cycle_count < frames) : (cycle_count += 1) {
        // There is no window to close, so a `--host-close` script is the only
        // request there is: under `Exit` it ends the run before this cycle's
        // input, and under `Deliver` it rides the input.
        const close_requested = scriptedCloseRequest(options.close_script, cycle_count);
        if (close_requested) traceSpecStep(cycle_count, "{{\"step\":\"close\",\"cycle\":{d},\"policy\":\"{s}\"}}", .{ cycle_count, @tagName(app_config.close_request) });
        if (close_requested and app_config.close_request == .exit) {
            stopLoop("close_request", "between_cycles");
            break;
        }
        observatory_cycle = cycle_count;
        observatory_draw_calls = 0;
        observatory_cycle_counts = .{};
        const structural_input_id = observatory_next_input_id;
        observatory_current_input_id = structural_input_id;
        observatory_next_input_id +|= 1;
        const structural_input_ns = traceNowNs();
        const stats_cycle_start = observatoryMeasurementStart();
        var stats_task_ns: u64 = 0;
        var stats_update_ns: u64 = 0;
        var stats_render_ns: u64 = 0;
        // A headless run has no frame pacing and no real clock, but task
        // timers are real time. While a task is live, pace the cycle to the
        // simulated 60 Hz so "18 cycles later" means what it means windowed.
        app_tasks.pump(cycle_count, if (app_tasks.liveCount() != 0) .{ .sleep_ns = HEADLESS_FRAME_NANOS } else .yield);
        stats_task_ns +|= app_tasks.last_pump_ns;
        stageTaskResults(&app_tasks, &staging, roc_host);
        const callbacks = CycleCallbackSchedule.forInput(true);
        std.debug.assert(callbacks.updates == 1);
        const frame_time: f32 = if (cycle_count == 0) 0 else HEADLESS_FRAME_TIME;
        const timestamp_nanos = cycle_count * HEADLESS_FRAME_NANOS;
        // Scripted keys and text reach a headless run exactly as a windowed
        // one: there is no hardware here, so a script is the only keyboard.
        applyInputScripts(options, cycle_count);
        const scripted_text = takeVirtualText();
        const text_input = scripted_text orelse raylib.TextInput{ .codepoints = &.{}, .overflowed = false };
        input.updateHeadless(if (scripted_text != null) .virtual else .hardware);
        // Every keyboard here is scripted, so the host is the one to honour
        // the exit key, as it does for a script in a windowed run.
        if (exitKeyPressedBy(.virtual)) {
            traceVirtualExitKey(options, cycle_count, staging.count());
            stopLoop("exit_key", "before_update");
            break;
        }
        // A headless run has no pointer, so a scripted one is the only pointer
        // there is. Everything a windowed run derives from it -- position,
        // delta, the wheel's single frame of movement -- is derived here the
        // same way, and stays at the origin when nothing is scripted.
        const mouse_pos = if (virtual_mouse_active)
            raylib.Vec2{ .x = virtual_mouse_x, .y = virtual_mouse_y }
        else
            raylib.Vec2{ .x = 0, .y = 0 };
        const mouse_delta = if (virtual_mouse_active) virtualMouseDelta() else raylib.Vec2{ .x = 0, .y = 0 };
        const mouse_wheel = raylib.Vec2{ .x = 0, .y = virtual_mouse_wheel };
        if (virtual_mouse_active) {
            recordVirtualMousePosition();
            virtual_mouse_wheel = 0;
        }
        const input_snapshot = input.hostState(
            mouse_pos.x,
            mouse_pos.y,
            mouse_delta,
            mouse_wheel,
            text_input,
        );
        if (text_input.overflowed) recordInputOverflow("text input overflow", text_input.codepoints.len);

        last_frame_nanos = timestamp_nanos;
        // A headless run has no real clock to expose: it exists to produce the
        // same output twice, and a wall clock would be the one thing in the
        // input that differed between runs.
        last_wall_nanos = timestamp_nanos;
        // One call, before the drawing scope opens. `update!` changes host
        // state directly and spawns tasks while it runs; drawing is refused by
        // the phase guard.
        const stats_update_start = observatoryMeasurementStart();
        recordStructuralLatency(0, structural_input_id, 0, structural_input_ns, "input_to_update");
        const headless_dropped = scriptedDropsSnapshot(roc_host, cycle_count);
        const update_result = updateOnce(&boxed_model, .{
            .devices = input_snapshot,
            .window = windowState(close_requested),
            .time = .{
                .cycle_count = cycle_count,
                .simulation_nanos = timestamp_nanos,
                .monotonic_nanos = timestamp_nanos,
                .elapsed_seconds = frame_time,
            },
            .task_results = staging.take(roc_host),
            .capture = captureStateForStep(),
            // A headless run has no window to drop a file onto, so the only
            // drops are the reproducible ones a `--host-drops` script names.
            .dropped = headless_dropped.files,
            .dropped_status = inputStatus(headless_dropped.overflowed),
        });
        stats_update_ns = observatoryMeasurementElapsed(stats_update_start);
        recordObservatoryCallback(
            .update,
            cycle_count,
            stats_update_start,
            stats_update_ns,
            if (update_result.tag == .Err) .application_error else .success,
            "update!",
        );
        if (update_result.tag == .Err) {
            exit_code = @intCast(update_result.payload_err());
            if (TRACE_HOST) std.log.debug("[HOST] update returned Err({d})", .{exit_code});
            stopLoop("update_exit", "update");
            recordObservatoryCycle(cycle_count, stats_cycle_start, stats_update_ns, stats_render_ns, stats_task_ns);
            recordObservatoryDrawSummary(false, 0);
            break;
        }
        boxed_model = update_result.payload_ok();
        app_tasks.pump(cycle_count, .yield);
        stats_task_ns +|= app_tasks.last_pump_ns;

        // Headless examples run render! to cover semantic render and resource
        // paths, but the stub has no presentation surface.
        if (callbacks.presentations == 1) {
            const render_result = renderFrame(takeModelForRender(&boxed_model));
            stats_render_ns = observatory_backend_timing.render_callback_ns;
            recordObservatoryCallback(
                .render,
                cycle_count,
                observatory_backend_timing.render_callback_started_ns,
                stats_render_ns,
                if (render_result.isErr()) .application_error else .success,
                "render!",
            );
            recordObservatoryBackendTiming(observatory_backend_timing, true);
            if (render_result.isErr()) {
                exit_code = @intCast(render_result.getErr());
                if (TRACE_HOST) std.log.debug("[HOST] render returned Err({d})", .{exit_code});
                stopLoop("render_exit", "render");
                recordObservatoryDrawSummary(false, stats_render_ns);
                recordObservatoryCycle(cycle_count, stats_cycle_start, stats_update_ns, stats_render_ns, stats_task_ns);
                break;
            }
            boxed_model = render_result.getOk();
            // Headless render has no presentation boundary. The per-cycle GPU
            // facts above disclose that omission explicitly.
        }
        consumeHeadlessPcm();
        drainRetiredResources();
        recordObservatoryDrawSummary(false, stats_render_ns);
        recordObservatoryCycle(cycle_count, stats_cycle_start, stats_update_ns, stats_render_ns, stats_task_ns);
        reportCycleAllocStats(cycle_count);
        if (exit_requested) |code| {
            exit_code = @intCast(code);
            stopLoop("app_exit", "between_cycles");
            break;
        }
    }
    if (cycle_count >= frames) traceSpecStep(cycle_count, "{{\"step\":\"frame_limit\",\"cycle\":{d},\"limit\":{d}}}", .{ cycle_count, frames });

    traceTeardownBegin();
    dropFinalModel(boxed_model);
    return finalExitCode(exit_code);
}

/// Platform host entrypoint
fn platform_main(argc: usize, argv: [*][*:0]u8) c_int {
    const options = parseRuntimeOptions(std.heap.smp_allocator, argc, argv) catch {
        printUsage();
        return 2;
    };
    defer options.deinit(std.heap.smp_allocator);
    if (options.help) {
        printUsage();
        return 0;
    }

    // Capture envp on Linux. Roc links with -nostdlib, so glibc's
    // __libc_start_main (which normally initializes environ) doesn't run. We
    // manually extract envp from the stack where the kernel placed it:
    // [argc, argv..., NULL, envp..., NULL, auxv...]
    if (comptime builtin.os.tag == .linux) {
        const envp_ptr: [*][*:0]u8 = @ptrCast(argv + argc + 1);
        var envp_len: usize = 0;
        while (@intFromPtr(envp_ptr[envp_len]) != 0) : (envp_len += 1) {}
        host_environ = envp_ptr[0..envp_len];
    } else if (comptime builtin.os.tag != .windows) {
        // libc-linked targets (e.g. macOS): use the C runtime's environ global.
        var n: usize = 0;
        while (std.c.environ[n] != null) : (n += 1) {}
        host_environ = @as([*]const [*:0]u8, @ptrCast(std.c.environ))[0..n];
    }

    const use_debug_allocator = builtin.mode == .debug and options.debug_allocator;
    var debug_allocator: std.heap.DebugAllocator(.{}) = .{};
    defer if (use_debug_allocator) {
        if (debug_allocator.deinit() == .leak) std.log.warn("Memory leak detected", .{});
    };

    const allocator = if (use_debug_allocator)
        debug_allocator.allocator()
    else
        std.heap.smp_allocator;

    // The Roc runtime environment: allocator + I/O backend. We supply our own
    // dbg/expect/crashed handlers below, so the I/O backend (only used by the
    // generated DefaultHandlers) is left as a no-op freestanding implementation.
    // Metering is opt-in: with ROC_RAY_ALLOC_STATS unset this returns the same
    // allocator, so a normal run has no wrapper and no counters. Everything
    // Roc allocates runs on the frame thread, tasks included, so what is
    // counted here is all of it.
    var roc_env = abi.RocEnv{
        .allocator = meteredAllocator(allocator, options.record_stats),
        .roc_io = abi.RocIo.freestanding(),
    };

    // Create the host-internal helper context used by generated helpers.
    var roc_host = RocHost{
        .env = @ptrCast(&roc_env),
        .roc_alloc = &abi.DefaultAllocators.rocAlloc,
        .roc_dealloc = &nativeRocDealloc,
        .roc_realloc = &abi.DefaultAllocators.rocRealloc,
        .roc_dbg = &nativeDbg,
        .roc_expect_failed = &nativeExpectFailed,
        .roc_crashed = &nativeCrashed,
    };

    active_roc_host = &roc_host;
    active_headless = options.headless;
    active_app_args = options.app_args;
    active_drop_script = options.drop_script;
    exit_requested = null;
    debug_or_expect_called.store(false, .release);
    defer {
        // No frame loop here to end, so the retirement queue is drained by
        // hand -- and without a frame's budget, since there is no frame to
        // protect and anything left behind reads as a leak.
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_headless = false;
        active_app_args = &.{};
        active_drop_script = null;
        current_drops.reset();
        active_roc_host = null;
    }

    // Standard output and standard error are queued effects: a write copies
    // its payload into a host-owned ring and returns, and one host thread does
    // the blocking writing. Armed before the startup config callback, which is
    // the first Roc code to run, and drained by a `defer` registered here so it
    // outlives the app lifetime and every other teardown. That is what lets an
    // application print and then exit in the same `update!`.
    stdio_effect.activate(allocator, mainThreadIo(), .stdout(), .stderr());
    defer stdio_effect.shutdown();

    // Startup, not idle: reading an environment variable to decide the window
    // size is a reasonable thing for a config to do, and it works today. It is
    // still before `InitWindow`, so a texture load here would fail for its own
    // reasons rather than because the phase guard caught it.
    const config_phase = PhaseScope.enter(.startup);
    const configured = app_config_for_host();
    config_phase.leave();
    const app_config = switch (configured.tag) {
        .Ok => configured.payload_ok(),
        .Err => return 1, // The Roc adapter has already reported the typed error.
    };

    // What the app may reach is what its config declares. A malformed
    // declaration is a mistake in the app's source, found before `init!`
    // runs, so the app does not start rather than running with less reach
    // than its author wrote down.
    const startup_policy = std.heap.smp_allocator.create(permissions.Policy) catch {
        app_config.decref(&roc_host);
        std.debug.print("roc-ray: out of memory reading the app's permissions\n", .{});
        return 1;
    };
    defer std.heap.smp_allocator.destroy(startup_policy);
    policyFromConfig(&app_config, startup_policy) catch |err| {
        app_config.decref(&roc_host);
        const description = switch (err) {
            error.InvalidOutputDirectory => "the capture output directory must be relative, contain no '..', and no NUL",
            else => |permission_error| permissions.describe(@errorCast(permission_error)),
        };
        std.debug.print("roc-ray: the app's startup config is invalid: {s} ({s}).\n", .{ @errorName(err), description });
        return 1;
    };
    beginIoLifetime(startup_policy);
    defer endIoLifetime();
    startup_font_config = switch (app_config.default_font.tag) {
        .BuiltIn => null,
        .FontFile => font_file: {
            const font: *const abi.BuiltInOrFontFileFontFile = @ptrCast(@alignCast(&app_config.default_font.payload));
            break :font_file .{ .path = font.path.asSlice(), .size = font.size };
        },
    };
    defer startup_font_config = null;
    // The config's Roc strings stay borrowed by startup configuration until
    // the selected host lifetime finishes; `decref` then releases all of them.
    var app_config_released = false;
    defer if (!app_config_released) app_config.decref(&roc_host);

    var stats_recording = startObservatoryIfEnabled(allocator, options) catch |err| {
        std.log.err("Could not start RocRay Observatory recording: {s}", .{@errorName(err)});
        return 1;
    };
    if (stats_recording != null) {
        active_observatory = &stats_recording.?.session;
        observatory_origin_ns = observatoryAwakeNs();
        observatory_failure_reported = false;
        observatory_task_detail = options.stats_detail != .summary;
        observatory_full_detail = options.stats_detail == .full;
        trace_debug_detail = options.stats_detail == .debug;
        trace_payload_setting = switch (options.payloads()) {
            .none => .none,
            .hashed => .hashed,
            .full => .full,
        };
        trace_payloads_wanted = trace_payload_setting != .none;
        observatory_next_input_id = 1;
        observatory_next_effect_id = 1;
        observatory_current_input_id = 0;
        task_finish_correlations = @as([task_finish_correlation_capacity]TaskFinishCorrelation, @splat(.{}));
        observatory_next_allocation_id = 1;
        allocation_identities.reset();
    }
    host_resource.setObserver(if (active_observatory != null) observeHostResource else null);
    defer host_resource.setObserver(null);
    cmd_effect.setQueueObserver(if (active_observatory != null) observeCommandQueue else null);
    defer cmd_effect.setQueueObserver(null);
    still_budget.setObserver(if (active_observatory != null) observeCaptureQueue else null);
    defer still_budget.setObserver(null);
    stdio_effect.setObserver(if (active_observatory != null) observeStdioQueue else null);
    defer stdio_effect.setObserver(null);
    raylib.setInputQueueObserver(if (active_observatory != null) observeInputQueue else null);
    defer raylib.setInputQueueObserver(null);
    const app_exit_code = if (options.headless)
        runHeadlessApp(&roc_host, app_config, options)
    else
        runNormalApp(&roc_host, allocator, app_config, options);

    // Observatory remains active through host-owned teardown. This captures
    // the final Roc releases, deferred native destruction, and stdio queue
    // drain before end-of-stream instead of making an orderly recording look
    // as though those resources remained live at shutdown.
    app_config.decref(&roc_host);
    app_config_released = true;
    traceTeardown("config_released");
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    traceTeardown("retirement_drained");
    stdio_effect.shutdown();
    traceTeardown("stdio_drained");

    if (stats_recording) |*recording| {
        // The last record of the run. A capture without it was cut short.
        var end_buffer: [160]u8 = undefined;
        var end_json = TraceJson.init(&end_buffer);
        end_json.print("{{\"ending\":\"{s}\",\"exit_code\":{d},\"reason\":\"{s}\"}}", .{ trace_ending, app_exit_code, trace_end_reason });
        _ = recording.session.recordTrace(.{ .level = .summary, .cycle = observatory_cycle, .timestamp_ns = traceNowNs(), .name = "run.end", .payload = end_json.text(), .keep_payload = true });
        trace_debug_detail = false;
        trace_payloads_wanted = false;
        active_observatory = null;
        var outcome_buffer: [32]u8 = undefined;
        const outcome = std.fmt.bufPrint(&outcome_buffer, "exit_code:{d}", .{app_exit_code}) catch "exit_code:unknown";
        recording.session.setApplicationOutcome(outcome);
        const report = recording.session.stop();
        if (report.failed) {
            std.log.err("RocRay Observatory writer failed during final drain; partial recording: {s}", .{recording.path});
        }
        std.debug.print("RocRay Observatory recording: {s} ({s}, drain {d} ns, {d} omitted)\n", .{
            recording.path,
            if (report.complete) "complete" else if (report.output_limited) "output limit" else "incomplete",
            report.drain_duration_ns,
            report.omitted_events,
        });
        allocator.free(recording.path);
        observatory_origin_ns = 0;
        observatory_failure_reported = false;
        observatory_task_detail = false;
        observatory_full_detail = false;
        allocation_identities.reset();
    }
    return app_exit_code;
}

/// Decode one entry of an encoded listing, returning its kind, its name, and
/// where the next entry begins. Test-only mirror of the private transport decoder.
fn testNextEntry(encoded: []const u8, at: usize) ?struct { kind: u8, name: []const u8, next: usize } {
    if (at >= encoded.len) return null;
    const kind = encoded[at];
    const end = std.mem.indexOfScalarPos(u8, encoded, at + 1, 0) orelse return null;
    return .{ .kind = kind, .name = encoded[at + 1 .. end], .next = end + 1 };
}

fn testFindEntry(encoded: []const u8, name: []const u8) ?u8 {
    var at: usize = 0;
    while (testNextEntry(encoded, at)) |entry| : (at = entry.next) {
        if (std.mem.eql(u8, entry.name, name)) return entry.kind;
    }
    return null;
}

test "a listing encodes one kind byte and one NUL-terminated name per entry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alpha.txt", .data = "a" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "beta.txt", .data = "b" });
    try tmp.dir.createDirPath(std.testing.io, "nested");

    var encoded: ?[]u8 = null;
    try std.testing.expectEqual(@as(u8, 0), encodeListingIn(tmp.parent_dir, std.testing.io, std.testing.allocator, &tmp.sub_path, &encoded));
    const bytes = encoded.?;
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqual(DIR_ENTRY_FILE, testFindEntry(bytes, "alpha.txt").?);
    try std.testing.expectEqual(DIR_ENTRY_FILE, testFindEntry(bytes, "beta.txt").?);
    try std.testing.expectEqual(DIR_ENTRY_DIR, testFindEntry(bytes, "nested").?);
    try std.testing.expect(testFindEntry(bytes, "absent") == null);

    // Exactly three entries, and nothing trailing: the decoder stops when the
    // bytes run out rather than on a count it was told.
    var at: usize = 0;
    var seen: usize = 0;
    while (testNextEntry(bytes, at)) |entry| : (at = entry.next) seen += 1;
    try std.testing.expectEqual(@as(usize, 3), seen);
    try std.testing.expectEqual(bytes.len, at);
}

test "an empty directory lists as no bytes rather than as a failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var encoded: ?[]u8 = null;
    try std.testing.expectEqual(@as(u8, 0), encodeListingIn(tmp.parent_dir, std.testing.io, std.testing.allocator, &tmp.sub_path, &encoded));
    const bytes = encoded.?;
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), bytes.len);
}

test "listing names what went wrong: a missing path and a file are different" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "plain.txt", .data = "x" });

    var encoded: ?[]u8 = null;
    try std.testing.expectEqual(
        READ_ERR_NOT_FOUND,
        encodeListingIn(tmp.dir, std.testing.io, std.testing.allocator, "absent", &encoded),
    );
    try std.testing.expect(encoded == null);

    try std.testing.expectEqual(
        READ_ERR_NOT_A_DIRECTORY,
        encodeListingIn(tmp.dir, std.testing.io, std.testing.allocator, "plain.txt", &encoded),
    );
    try std.testing.expect(encoded == null);
}

test "a write creates the directories above it and replaces the whole file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectEqual(
        @as(u8, 0),
        writeBeneathIn(tmp.dir, std.testing.io, "saves/slot1/state.json", "the first contents"),
    );
    const first = try tmp.dir.readFileAlloc(std.testing.io, "saves/slot1/state.json", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings("the first contents", first);

    // Shorter than what is already there: a whole-file write has to shrink the
    // file rather than leave the tail of the previous contents behind.
    try std.testing.expectEqual(
        @as(u8, 0),
        writeBeneathIn(tmp.dir, std.testing.io, "saves/slot1/state.json", "second"),
    );
    const second = try tmp.dir.readFileAlloc(std.testing.io, "saves/slot1/state.json", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings("second", second);
}

test "a write whose parent is a file is refused by name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "plain.txt", .data = "x" });

    try std.testing.expectEqual(
        READ_ERR_NOT_FOUND,
        writeBeneathIn(tmp.dir, std.testing.io, "plain.txt/nested.txt", "x"),
    );
}

test "a refused path shape is PathInvalid in every Files union, and a stub root is PermissionDenied" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "elsewhere");
    try tmp.dir.symLink(std.testing.io, "elsewhere", "linked_dir", .{ .is_directory = true });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.txt", .data = "x" });
    try tmp.dir.symLink(std.testing.io, "target.txt", "linked_file", .{});

    // An existing link at the write target, a link on the way, and a path
    // that is not plainly relative are all the path's fault.
    try std.testing.expectEqual(READ_ERR_PATH_INVALID, writeBeneathIn(tmp.dir, std.testing.io, "linked_file", "clobber"));
    try std.testing.expectEqual(READ_ERR_PATH_INVALID, writeBeneathIn(tmp.dir, std.testing.io, "linked_dir/new.txt", "planted"));
    try std.testing.expectEqual(READ_ERR_PATH_INVALID, writeBeneathIn(tmp.dir, std.testing.io, "../up.txt", "x"));
    try std.testing.expectEqual(READ_ERR_PATH_INVALID, statBeneathIn(tmp.dir, std.testing.io, "linked_dir/x").err);

    // Each union names the two refusals apart.
    try std.testing.expectEqual(abi.HostFiles_read_textErr.path_invalid, filesReadTextError(READ_ERR_PATH_INVALID));
    try std.testing.expectEqual(abi.HostFiles_read_textErr.permission_denied, filesReadTextError(READ_ERR_NOT_PERMITTED));
    try std.testing.expectEqual(.PathInvalid, filesReadBytesError(READ_ERR_PATH_INVALID, 0).tag);
    try std.testing.expectEqual(abi.HostFiles_listErr.path_invalid, filesListError(READ_ERR_PATH_INVALID));
    try std.testing.expectEqual(abi.HostFiles_statErr.path_invalid, filesMetadataError(READ_ERR_PATH_INVALID));
    try expectPathInvalid(filesWriteResult(READ_ERR_PATH_INVALID));
    try expectPermissionDenied(filesWriteResult(READ_ERR_NOT_PERMITTED));
    try std.testing.expectEqual(READ_ERR_PATH_INVALID, beneathErrorCode(error.PathInvalid, readErrorCode));
    try std.testing.expectEqual(READ_ERR_NOT_PERMITTED, beneathErrorCode(error.NotGranted, readErrorCode));
    try std.testing.expectEqual(abi.HostStore_openErr.path_invalid, storeOpenError(error.PathInvalid));
    try std.testing.expectEqual(abi.HostStore_openErr.permission_denied, storeOpenError(error.NotGranted));
}

test "a write names the failures an app can act on differently" {
    try std.testing.expectEqual(READ_ERR_NOT_FOUND, writeErrorCode(error.FileNotFound));
    try std.testing.expectEqual(READ_ERR_NOT_FOUND, writeErrorCode(error.NotDir));
    try std.testing.expectEqual(WRITE_ERR_ACCESS_REFUSED, writeErrorCode(error.AccessDenied));
    try std.testing.expectEqual(WRITE_ERR_NO_SPACE, writeErrorCode(error.NoSpaceLeft));
    try std.testing.expectEqual(WRITE_ERR_NO_SPACE, writeErrorCode(error.DiskQuota));
    try std.testing.expectEqual(READ_ERR_FAILED, writeErrorCode(error.Unexpected));
}

test "a stat reports what a path is, how big it is, and when it changed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "twelve bytes" });
    try tmp.dir.createDirPath(std.testing.io, "assets");

    const file = statBeneathIn(tmp.dir, std.testing.io, "notes.txt");
    try std.testing.expectEqual(@as(u8, 0), file.err);
    try std.testing.expectEqual(.file, file.found.kind);
    try std.testing.expectEqual(@as(u64, "twelve bytes".len), file.found.size_bytes);

    // The modification time is wall-clock, so it is a plausible instant rather
    // than a counter starting at the app's own start. Anything after 2020 is
    // enough to catch a monotonic clock leaking in here by mistake.
    try std.testing.expect(file.found.modified_seconds > 1_577_836_800);
    try std.testing.expect(file.found.modified_nanosecond < 1_000_000_000);

    const dir = statBeneathIn(tmp.dir, std.testing.io, "assets");
    try std.testing.expectEqual(@as(u8, 0), dir.err);
    try std.testing.expectEqual(.dir, dir.found.kind);

    // A failed stat answers with the reason and zeroes, so an app cannot read
    // a size or a time out of an answer that has neither.
    const missing = statBeneathIn(tmp.dir, std.testing.io, "absent.txt");
    try std.testing.expectEqual(READ_ERR_NOT_FOUND, missing.err);
    try std.testing.expectEqual(@as(u64, 0), missing.found.size_bytes);
    try std.testing.expectEqual(@as(i64, 0), missing.found.modified_seconds);
}

test "a stat rewrites a modification a hot-reload loop can compare" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "shader.fs", .data = "one" });
    const before = statBeneathIn(tmp.dir, std.testing.io, "shader.fs");

    // Polling `modified` is the whole hot-reload story, so rewriting the file
    // has to move the instant an app is comparing against.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "shader.fs", .data = "two but longer" });
    const after = statBeneathIn(tmp.dir, std.testing.io, "shader.fs");

    try std.testing.expect(after.found.size_bytes > before.found.size_bytes);
    const moved = after.found.modified_seconds > before.found.modified_seconds or
        (after.found.modified_seconds == before.found.modified_seconds and after.found.modified_nanosecond >= before.found.modified_nanosecond);
    try std.testing.expect(moved);
}

test "a stat names the refusals apart from the failures" {
    try std.testing.expectEqual(READ_ERR_NOT_FOUND, statErrorCode(error.FileNotFound));
    try std.testing.expectEqual(READ_ERR_NOT_FOUND, statErrorCode(error.NotDir));
    try std.testing.expectEqual(WRITE_ERR_ACCESS_REFUSED, statErrorCode(error.AccessDenied));
    try std.testing.expectEqual(READ_ERR_UNAVAILABLE, statErrorCode(error.Canceled));
    try std.testing.expectEqual(READ_ERR_FAILED, statErrorCode(error.Unexpected));

    // A stat follows links, so what an app is told is the kind of the thing at
    // the end of the path and never `sym_link`.
    try std.testing.expectEqual(.file, statEntryKind(.file));
    try std.testing.expectEqual(.dir, statEntryKind(.directory));
    try std.testing.expectEqual(.other, statEntryKind(.named_pipe));
    try std.testing.expectEqual(.other, statEntryKind(.sym_link));
}

test "startup entropy varies, and is refused once the app is running" {
    last_phase_violation = null;
    defer last_phase_violation = null;

    {
        const scope = PhaseScope.enter(.startup);
        defer scope.leave();
        var drawn: [4]u64 = undefined;
        for (&drawn) |*slot| slot.* = hostedEntropy();
        try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);

        // Four identical draws would mean the host is handing out a constant
        // dressed as entropy, which is exactly the bug this effect exists to
        // fix: a headless run used to reseed from a fixed counter and call the
        // result random.
        var varied = false;
        for (drawn[1..]) |value| {
            if (value != drawn[0]) varied = true;
        }
        try std.testing.expect(varied);
    }

    // Seeding is a startup decision, kept in the model afterwards, so reaching
    // for fresh entropy mid-run is a mistake worth naming.
    const scope = PhaseScope.enter(.update);
    defer scope.leave();
    last_phase_violation = null;
    _ = hostedEntropy();
    const violation = last_phase_violation orelse return error.EntropyWasNotRejected;
    try std.testing.expectEqual(Phase.update, violation.actual);
}

test "a wall-clock reading is normalized on both sides of the epoch" {
    try std.testing.expectEqual(@as(i64, 0), timestampFromNanos(0).seconds);
    try std.testing.expectEqual(@as(u32, 0), timestampFromNanos(0).nanosecond);

    try std.testing.expectEqual(@as(i64, 1), timestampFromNanos(1_500_000_000).seconds);
    try std.testing.expectEqual(@as(u32, 500_000_000), timestampFromNanos(1_500_000_000).nanosecond);

    // One nanosecond before the epoch is the last nanosecond of 1969, not a
    // negative fraction of second zero. Truncating instead of flooring here
    // would make the two sides of 1970 disagree about what a second is.
    try std.testing.expectEqual(@as(i64, -1), timestampFromNanos(-1).seconds);
    try std.testing.expectEqual(@as(u32, 999_999_999), timestampFromNanos(-1).nanosecond);

    // No real clock reaches this, but a reading that cannot be represented
    // saturates rather than wrapping into the middle of history.
    const beyond = @as(i128, std.math.maxInt(i64)) * std.time.ns_per_s + std.time.ns_per_s;
    try std.testing.expectEqual(std.math.maxInt(i64), timestampFromNanos(beyond).seconds);
    try std.testing.expectEqual(std.math.minInt(i64), timestampFromNanos(-beyond).seconds);
}

test "reading the clock is refused while drawing" {
    last_phase_violation = null;
    defer last_phase_violation = null;

    // Not because it costs anything, but because a frame that reads the
    // calendar is a frame animating on a timeline the platform does not pace.
    const scope = PhaseScope.enter(.render);
    defer scope.leave();
    enforcePhase(.time_now);
    const violation = last_phase_violation orelse return error.ClockReadWasNotRejected;
    try std.testing.expectEqual(Phase.render, violation.actual);
}

/// A pipe standing in for the process's standard output, so a host test can
/// read back what the writer thread actually wrote. POSIX only; the tests that
/// use it skip elsewhere.
const StdioTestPipe = struct {
    read_end: std.Io.File,
    write_end: std.Io.File,

    fn open() !StdioTestPipe {
        const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{
            .read_end = .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .write_end = .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
        };
    }

    fn readExactly(self: *StdioTestPipe, out: []u8) !void {
        var filled: usize = 0;
        while (filled < out.len) {
            const got = try std.posix.read(self.read_end.handle, out[filled..]);
            if (got == 0) return error.EndOfStream;
            filled += got;
        }
    }
};

test "a stream payload past the whole queue is refused and still releases the string" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;

    const scope = PhaseScope.enter(.update);
    defer scope.leave();

    const oversized = try std.testing.allocator.alloc(u8, stdio_effect.ring_capacity + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'x');

    // Larger than the whole queue, so no amount of draining could ever make
    // room: `TooLarge` rather than `BufferFull`, and nothing is queued. The
    // string is still the host's to release -- the testing allocator fails
    // this test if the early return skips it.
    try std.testing.expectEqual(
        stdio_effect.ERR_TOO_LARGE,
        hostedStdioWriteTextCode(&roc_host, .stdout, abi.RocStr.fromSlice(oversized, &roc_host)),
    );

    // A line queues the newline with its text, so the longest string a line
    // can carry is one byte shorter than the longest `write!` can.
    try std.testing.expectEqual(
        stdio_effect.ERR_TOO_LARGE,
        hostedStdioWriteLineCode(&roc_host, .stdout, abi.RocStr.fromSlice(oversized[0..stdio_effect.ring_capacity], &roc_host)),
    );
}

test "writing to a stream is queued, so update! is allowed and render! is not" {
    last_phase_violation = null;
    defer last_phase_violation = null;

    // Drawing is the one phase a queued write is refused from: `render!` only
    // draws, and output it produced would not be part of the model that frame
    // came from.
    for ([_]Phase{ .render, .idle }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;
        enforcePhase(.stdout_writer_line);
        const violation = last_phase_violation orelse return error.StreamWriteWasNotRejected;
        try std.testing.expectEqual(phase, violation.actual);
    }

    // The queue is what makes `update!` legal: the call copies and returns,
    // and the writing happens on the host's own thread.
    for ([_]Phase{ .startup, .update, .task }) |phase| {
        const scope = PhaseScope.enter(phase);
        defer scope.leave();
        last_phase_violation = null;
        enforcePhase(.stdout_writer_line);
        try std.testing.expectEqual(@as(?PhaseViolation, null), last_phase_violation);
    }
}

test "a queued write with no drainer running is unavailable" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;

    const scope = PhaseScope.enter(.update);
    defer scope.leave();

    // No app lifetime, so no writer thread. Output that nothing will ever
    // drain is refused rather than accepted and forgotten.
    try std.testing.expectEqual(
        stdio_effect.ERR_UNAVAILABLE,
        hostedStdioWriteLineCode(&roc_host, .stdout, abi.RocStr.fromSlice("nobody home", &roc_host)),
    );
}

test "lines queued from update! reach the stream in order, and shutdown drains the rest" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    roc_host.roc_dealloc = &nativeRocDealloc;

    var pipe = try StdioTestPipe.open();
    defer std.Io.Threaded.closeFd(pipe.read_end.handle);

    stdio_effect.activate(std.testing.allocator, mainThreadIo(), pipe.write_end, pipe.write_end);

    {
        const scope = PhaseScope.enter(.update);
        defer scope.leave();

        var line: usize = 0;
        while (line < 16) : (line += 1) {
            var digits: [8]u8 = undefined;
            const text = std.fmt.bufPrint(&digits, "line {d}", .{line}) catch unreachable;
            try std.testing.expectEqual(
                @as(u8, 0),
                hostedStdioWriteLineCode(&roc_host, .stdout, abi.RocStr.fromSlice(text, &roc_host)),
            );
        }

        // Bytes go out as they are: no newline, no encoding check.
        const raw = [_]u8{ 'r', 'a', 'w', '\n' };
        try std.testing.expectEqual(
            @as(u8, 0),
            hostedStdioWriteBytesCode(&roc_host, .stdout, abi.RocListWith(u8, false).fromSlice(&raw, &roc_host)),
        );
    }

    // The app is over with output still queued -- the "print, then exit in the
    // same update!" case. Shutdown is what gets it out of the process.
    stdio_effect.shutdown();
    std.Io.Threaded.closeFd(pipe.write_end.handle);

    var expected: std.ArrayListUnmanaged(u8) = .empty;
    defer expected.deinit(std.testing.allocator);
    var line: usize = 0;
    while (line < 16) : (line += 1) {
        try expected.print(std.testing.allocator, "line {d}\n", .{line});
    }
    try expected.appendSlice(std.testing.allocator, "raw\n");

    const seen = try std.testing.allocator.alloc(u8, expected.items.len);
    defer std.testing.allocator.free(seen);
    try pipe.readExactly(seen);
    try std.testing.expectEqualStrings(expected.items, seen);
}

test "a directory past the entry cap is refused rather than allocated" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // One past the cap, so the refusal is the cap and not the loop ending.
    var made: usize = 0;
    while (made <= MAX_DIR_ENTRIES) : (made += 1) {
        var name: [24]u8 = undefined;
        const sub_path = std.fmt.bufPrint(&name, "{d}", .{made}) catch unreachable;
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = "" });
    }

    var encoded: ?[]u8 = null;
    try std.testing.expectEqual(
        READ_ERR_TOO_LARGE,
        encodeListingIn(tmp.parent_dir, std.testing.io, std.testing.allocator, &tmp.sub_path, &encoded),
    );
    try std.testing.expect(encoded == null);
}

/// Put a known framebuffer in place of the one a frame loop would have taken.
///
/// The snapshot is what a `Screen` readback reads, and a unit test has no
/// graphics context to fill it, so these tests install one directly. Every
/// pixel encodes its own coordinates, so a transposed or flipped read cannot
/// look right by accident.
fn installTestScreenSnapshot(width: u32, height: u32) !void {
    const pixels = try std.testing.allocator.alloc(u8, width * height * 4);
    for (0..height) |y| {
        for (0..width) |x| {
            const offset = (y * width + x) * 4;
            pixels[offset] = @intCast(x);
            pixels[offset + 1] = @intCast(y);
            pixels[offset + 2] = 7;
            pixels[offset + 3] = 255;
        }
    }
    releaseScreenSnapshot();
    screen_snapshot = .{
        .allocator = std.testing.allocator,
        .pixels = pixels,
        .width = width,
        .height = height,
        .reserved = 0,
    };
}

/// A readback source naming the screen.
fn screenReadbackSource() abi.ScreenOrTarget {
    return .{ .tag = .Screen, .payload = undefined };
}

test "a screen readback answers with the snapshot's own pixels, top-down" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.update);
    defer {
        phase.leave();
        releaseScreenSnapshot();
        screen_snapshot_requested = false;
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    try installTestScreenSnapshot(4, 3);

    const read = hostedCaptureReadPixel(&roc_host, .{ .source = screenReadbackSource(), .x = 2, .y = 1 });
    try std.testing.expectEqual(abi.HostCapture_read_pixelResultTag.Ok, read.tag);
    try std.testing.expectEqual(@as(u8, 2), read.payload_ok().r);
    try std.testing.expectEqual(@as(u8, 1), read.payload_ok().g);
    try std.testing.expectEqual(@as(u8, 7), read.payload_ok().b);
    try std.testing.expectEqual(@as(u8, 255), read.payload_ok().a);

    // The region and the point agree at the same coordinates, and the bytes
    // come back row-major from the topmost requested row.
    const region = hostedCaptureReadRegion(&roc_host, .{
        .source = screenReadbackSource(),
        .x = 1,
        .y = 1,
        .width = 2,
        .height = 2,
    });
    try std.testing.expectEqual(abi.HostCapture_read_regionResultTag.Ok, region.tag);
    try std.testing.expectEqualSlices(u8, &.{
        1, 1, 7, 255, 2, 1, 7, 255,
        1, 2, 7, 255, 2, 2, 7, 255,
    }, region.payload_ok().items());

    // The payload is handed over rather than copied, so it occupies a delivery
    // slot until the app drops it -- and releases the reservation either way.
    try std.testing.expect(region.payload_ok().isSeamlessSlice());
    try std.testing.expectEqual(@as(usize, 1), file_bytes_heap.active());
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);

    region.payload_ok().decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());
}

test "a readback outside its source is refused rather than clamped" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.update);
    defer {
        phase.leave();
        releaseScreenSnapshot();
        screen_snapshot_requested = false;
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    try installTestScreenSnapshot(4, 3);

    // Clamping would hand back a plausible colour from the wrong pixel, which
    // is precisely what a colour picker must not be given.
    for ([_][2]i32{ .{ 4, 0 }, .{ 0, 3 }, .{ -1, 0 }, .{ 0, -1 } }) |point| {
        const read = hostedCaptureReadPixel(&roc_host, .{
            .source = screenReadbackSource(),
            .x = point[0],
            .y = point[1],
        });
        try std.testing.expectEqual(abi.HostCapture_read_pixelResultTag.Err, read.tag);
        try std.testing.expectEqual(abi.HostCapture_read_pixelErr.region_out_of_bounds, read.payload_err());
    }

    for ([_]capture.Region{
        .{ .x = 1, .y = 0, .width = 4, .height = 3 },
        .{ .x = 0, .y = 1, .width = 4, .height = 3 },
        .{ .x = 0, .y = 0, .width = 0, .height = 1 },
        .{ .x = 0, .y = 0, .width = 1, .height = -1 },
    }) |region| {
        const read = hostedCaptureReadRegion(&roc_host, .{
            .source = screenReadbackSource(),
            .x = region.x,
            .y = region.y,
            .width = region.width,
            .height = region.height,
        });
        try std.testing.expectEqual(abi.HostCapture_read_regionResultTag.Err, read.tag);
        try std.testing.expectEqual(abi.HostCapture_read_regionErr.region_out_of_bounds, read.payload_err());
    }

    // A refused read leaves nothing behind: no delivery reservation, no slot,
    // and no budget.
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());
    try std.testing.expectEqual(@as(u64, 0), still_budget.in_flight);
}

test "a region past the readback cap never reaches a source" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.update);
    defer {
        phase.leave();
        releaseScreenSnapshot();
        screen_snapshot_requested = false;
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    // No snapshot at all, so a read that got as far as resolving the source
    // would report `Unavailable`. It must report the cap instead: the size is
    // refused before anything is read, because no later frame lifts it.
    const read = hostedCaptureReadRegion(&roc_host, .{
        .source = screenReadbackSource(),
        .x = 0,
        .y = 0,
        .width = 8192,
        .height = 4097,
    });
    try std.testing.expectEqual(abi.HostCapture_read_regionResultTag.Err, read.tag);
    try std.testing.expectEqual(abi.HostCapture_read_regionErr.budget_exceeded, read.payload_err());
    try std.testing.expect(!screen_snapshot_requested);
}

test "a screen readback with no presented frame is unavailable and arms the next one" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.startup);
    defer {
        phase.leave();
        releaseScreenSnapshot();
        screen_snapshot_requested = false;
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    screen_snapshot_requested = false;

    // `init!` runs before the frame loop has presented anything, and so does
    // the first `update!`. There is no colour to invent, and the ask is what
    // makes the following frame keep one.
    const read = hostedCaptureReadPixel(&roc_host, .{ .source = screenReadbackSource(), .x = 0, .y = 0 });
    try std.testing.expectEqual(abi.HostCapture_read_pixelResultTag.Err, read.tag);
    try std.testing.expectEqual(abi.HostCapture_read_pixelErr.unavailable, read.payload_err());
    try std.testing.expect(screen_snapshot_requested);

    const region = hostedCaptureReadRegion(&roc_host, .{
        .source = screenReadbackSource(),
        .x = 0,
        .y = 0,
        .width = 1,
        .height = 1,
    });
    try std.testing.expectEqual(abi.HostCapture_read_regionResultTag.Err, region.tag);
    try std.testing.expectEqual(abi.HostCapture_read_regionErr.unavailable, region.payload_err());
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);
}

test "screen readback distinguishes oversized sources from temporary capture pressure" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.update);
    defer {
        phase.leave();
        releaseScreenSnapshot();
        screen_snapshot_requested = false;
        still_budget.reset();
        active_roc_host = null;
    }

    try std.testing.expectEqual(@as(u64, 0), reserveScreenSnapshot(8192, 4097));
    const oversized = hostedCaptureReadPixel(&roc_host, .{ .source = screenReadbackSource(), .x = 0, .y = 0 });
    try std.testing.expectEqual(abi.HostCapture_read_pixelResultTag.Err, oversized.tag);
    try std.testing.expectEqual(abi.HostCapture_read_pixelErr.budget_exceeded, oversized.payload_err());

    var taken: u64 = 0;
    try std.testing.expectEqual(capture.err_none, still_budget.admit(8192, 4096, &taken));
    try std.testing.expectEqual(@as(u64, 0), reserveScreenSnapshot(4, 4));
    const busy = hostedCaptureReadPixel(&roc_host, .{ .source = screenReadbackSource(), .x = 0, .y = 0 });
    try std.testing.expectEqual(abi.HostCapture_read_pixelResultTag.Err, busy.tag);
    try std.testing.expectEqual(abi.HostCapture_read_pixelErr.busy, busy.payload_err());
    try std.testing.expect(screen_snapshot_requested);

    still_budget.release(taken);
    const admitted = reserveScreenSnapshot(4, 4);
    try std.testing.expectEqual(@as(u64, 64), admitted);
    still_budget.release(admitted);
}

test "a render-target readback reports what the handle resolves to" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.update);
    defer {
        phase.leave();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    // The `stub` a pure test holds, and a handle of the wrong kind: neither
    // names a live target, and both are runtime data rather than a crash.
    const stubbed = hostedCaptureReadPixel(&roc_host, .{
        .source = abiUnionPayload(abi.ScreenOrTarget, .Target, "target", abi.Texture{ .handle = &invalid_texture_box.payload, .height = 0, .width = 0 }),
        .x = 0,
        .y = 0,
    });
    try std.testing.expectEqual(abi.HostCapture_read_pixelResultTag.Err, stubbed.tag);
    try std.testing.expectEqual(abi.HostCapture_read_pixelErr.target_unavailable, stubbed.payload_err());

    // A headless target holds nothing: every draw into it was a no-op, so
    // there is no pixel to report, exactly as there is no file to export.
    const target = storeRenderTexture(.headless).?;
    const headless = hostedCaptureReadPixel(&roc_host, .{
        .source = abiUnionPayload(abi.ScreenOrTarget, .Target, "target", abi.Texture{ .handle = target, .height = 8, .width = 16 }),
        .x = 0,
        .y = 0,
    });
    try std.testing.expectEqual(abi.HostCapture_read_pixelResultTag.Err, headless.tag);
    try std.testing.expectEqual(abi.HostCapture_read_pixelErr.unavailable, headless.payload_err());

    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), render_texture_heap.active());
    try std.testing.expectEqual(@as(u64, 0), still_budget.in_flight);
    // The source's reference is consumed on every path, taken or refused.
    try std.testing.expect(!screen_snapshot_requested);
}

test "a full byte-list heap refuses a region read before it reads any pixels" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.update);
    defer {
        phase.leave();
        releaseScreenSnapshot();
        screen_snapshot_requested = false;
        file_bytes_delivery_reservations.clearAfterWorkStops();
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        file_bytes_heap.deinitAll();
        active_roc_host = null;
    }

    try installTestScreenSnapshot(4, 3);
    screen_snapshot_requested = false;

    var held: [MAX_LIVE_FILE_BYTE_LISTS]abi.RocListWith(u8, false) = undefined;
    var filled: usize = 0;
    while (filled < MAX_LIVE_FILE_BYTE_LISTS) : (filled += 1) {
        const owned = try std.testing.allocator.dupe(u8, "held");
        const installed = installReadBytes(std.testing.allocator, owned, 0);
        try std.testing.expectEqual(@as(u8, 0), installed.err);
        held[filled] = installed.bytes;
    }

    // `Busy` rather than a colour: the slot is reserved before the readback,
    // so a read with nowhere to deliver never pays for the pixels. The source
    // is never even resolved, which is what the unasked snapshot shows.
    const refused = hostedCaptureReadRegion(&roc_host, .{
        .source = screenReadbackSource(),
        .x = 0,
        .y = 0,
        .width = 2,
        .height = 2,
    });
    try std.testing.expectEqual(abi.HostCapture_read_regionResultTag.Err, refused.tag);
    try std.testing.expectEqual(abi.HostCapture_read_regionErr.busy, refused.payload_err());
    try std.testing.expect(!screen_snapshot_requested);
    try std.testing.expectEqual(@as(usize, 0), file_bytes_delivery_reservations.count);

    // A single pixel needs no slot, so the same moment still answers it.
    const point = hostedCaptureReadPixel(&roc_host, .{ .source = screenReadbackSource(), .x = 0, .y = 0 });
    try std.testing.expectEqual(abi.HostCapture_read_pixelResultTag.Ok, point.tag);

    for (held) |item| item.decref(&roc_host);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), file_bytes_heap.active());
}

test "a pixel readback called from render! is rejected" {
    // Drawing is what `render!` is for; a readback is a stall in the middle of
    // a frame, and the pixels it would find are the ones this frame has not
    // finished writing.
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    active_roc_host = &roc_host;
    const phase = PhaseScope.enter(.render);
    last_phase_violation = null;
    defer {
        last_phase_violation = null;
        phase.leave();
        screen_snapshot_requested = false;
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        active_roc_host = null;
    }

    _ = hostedCaptureReadPixel(&roc_host, .{ .source = screenReadbackSource(), .x = 0, .y = 0 });
    const point_violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Capture.read_pixel!", point_violation.operation);
    try std.testing.expect(point_violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .update, .task })));
    try std.testing.expectEqual(Phase.render, point_violation.actual);

    last_phase_violation = null;
    const region = hostedCaptureReadRegion(&roc_host, .{
        .source = screenReadbackSource(),
        .x = 0,
        .y = 0,
        .width = 1,
        .height = 1,
    });
    try std.testing.expectEqual(abi.HostCapture_read_regionResultTag.Err, region.tag);
    const region_violation = last_phase_violation orelse return error.OperationWasNotRejected;
    try std.testing.expectEqualStrings("Capture.read_region!", region_violation.operation);
    try std.testing.expect(region_violation.allowed.eql(PhaseSet.initMany(&.{ .startup, .update, .task })));
}

/// Authority owns no native resource. A private nominal scalar carries this
/// application-lifetime identity; copying/accessing it allocates nothing.
/// Zero denotes a test stub. The sequence prevents reuse across hosted lifetimes.
var io_generation: u64 = 0;
var active_io_authority: u64 = 0;

/// What this application declared in its startup `Config`, validated once
/// before `init!` and read-only afterwards. Workers that check a redirect read
/// it without synchronization for that reason.
var active_policy: permissions.Policy = .{};

fn beginIoLifetime(policy: *const permissions.Policy) void {
    io_generation = std.math.add(u64, io_generation, 1) catch @panic("IO authority generation exhausted");
    active_io_authority = io_generation;
    active_policy = policy.*;
}

fn endIoLifetime() void {
    active_io_authority = 0;
    active_policy = .{};
}

/// Whether `authority` is this lifetime's, rather than a test stub or one
/// captured from an earlier lifetime. Neither carries any declared scope.
fn authorityIsLive(authority: u64) bool {
    return authority != 0 and authority == active_io_authority;
}

/// The rejection an undeclared use produced, recorded instead of aborting in tests.
const UndeclaredUse = struct { operation: []const u8, facility: permissions.Facility };
var last_undeclared_use: ?UndeclaredUse = null;

/// Answer whether an effect may go ahead under the declared policy.
///
/// `out_of_scope` is a runtime outcome -- the target may be runtime data -- so
/// the caller refuses with `PermissionDenied`; `path_invalid` is refused too,
/// and a caller whose result can say so reports it as `PathInvalid` by
/// asking the policy first. `undeclared` is fixed by the
/// application's source, so it is a programmer error and stops the app with
/// the declaration that would permit the effect. Under `zig test` the
/// violation is recorded rather than raised, as `enforcePhase` does.
fn admitDeclared(operation: []const u8, facility: permissions.Facility, admission: permissions.Admission) bool {
    switch (admission) {
        .allow => return true,
        .out_of_scope, .path_invalid => return false,
        .undeclared => {
            last_undeclared_use = .{ .operation = operation, .facility = facility };
            if (comptime builtin.is_test) return false;
            std.debug.panic("roc-ray: {s} was called, but this app declares no permission for it. {s}", .{
                operation,
                permissions.fix(facility),
            });
        },
    }
}

/// Refuse a gated effect: record the refusal, release what the caller
/// transferred, and answer `PermissionDenied` in the effect's own result type.
fn refuseEffect(comptime Result: type, operation: []const u8, arguments: anytype) Result {
    var effect = EffectScope.begin(operation, 0);
    defer effect.end();
    effect.setOutcome(.refused);
    inline for (arguments) |argument| releaseDeniedArgument(argument);
    return permissionDenied(Result);
}

/// Refuse a gated effect over the shape of its path, as `refuseEffect` does,
/// but answering `PathInvalid`.
fn refusePathEffect(comptime Result: type, operation: []const u8, arguments: anytype) Result {
    var effect = EffectScope.begin(operation, 0);
    defer effect.end();
    effect.setOutcome(.refused);
    inline for (arguments) |argument| releaseDeniedArgument(argument);
    const Error = @typeInfo(@TypeOf(Result.payload_err)).@"fn".return_type.?;
    return abiTryErr(Result, abiUnionNamed(Error, "PathInvalid"));
}

/// Read one transported `Permission` as the policy's own declaration. The
/// slices borrow the config's strings, which outlive the call to `add`.
/// A tag union's payload in place, where the generated `payload_*` accessors
/// return a copy. A small `RocStr` keeps its bytes inside itself, so a slice
/// taken from such a copy dangles as soon as the copy goes out of scope.
fn payloadIn(comptime T: type, value: anytype) *const T {
    return @ptrCast(@alignCast(&value.payload));
}

fn declarationFromConfig(declaration: *const abi.App_config_for_hostOkPermissions) permissions.Declaration {
    return switch (declaration.tag) {
        .HttpOrigin => .{ .http_origin = payloadIn(abi.RocStr, declaration).asSlice() },
        .HttpAny => .http_any,
        .UdpBind => .{ .udp_bind = declaration.payload_udp_bind() },
        .UdpPeer => blk: {
            const peer = payloadIn(@TypeOf(declaration.payload_udp_peer()), declaration);
            break :blk .{ .udp_peer = .{ .address = peer.address.asSlice(), .port = peer.port } };
        },
        .UdpLoopback => .udp_loopback,
        .UdpAny => .udp_any,
        .TcpConnect => blk: {
            const target = payloadIn(@TypeOf(declaration.payload_tcp_connect()), declaration);
            break :blk .{ .tcp_connect = .{ .host = target.host.asSlice(), .port = target.port } };
        },
        .TcpListen => .{ .tcp_listen = declaration.payload_tcp_listen() },
        .TcpLoopback => .tcp_loopback,
        .TcpAny => .tcp_any,
        .Command => .{ .command = payloadIn(abi.RocStr, declaration).asSlice() },
        .CommandAny => .command_any,
        .EnvVar => .{ .env_var = payloadIn(abi.RocStr, declaration).asSlice() },
        .EnvAny => .env_any,
        .ClipboardRead => .clipboard_read,
        .ClipboardWrite => .clipboard_write,
        .WorkingDirectory => .{ .working_directory = directoryMode(declaration.payload_working_directory()) },
        .Directory => blk: {
            const directory = payloadIn(@TypeOf(declaration.payload_directory()), declaration);
            break :blk .{ .directory = .{ .path = directory.path.asSlice(), .mode = directoryMode(directory.mode) } };
        },
        .FilesAny => .{ .files_any = directoryMode(declaration.payload_files_any()) },
    };
}

fn directoryMode(mode: abi.ReadOnlyOrReadWrite) permissions.Mode {
    return switch (mode) {
        .read_only => .read_only,
        .read_write => .read_write,
    };
}

/// Build the policy from the startup config, or describe why it cannot be.
///
/// A malformed declaration is a programmer error in the app's source, found
/// before `init!` runs, so the caller refuses to start and names the entry.
fn policyFromConfig(config: *const AppConfig, policy: *permissions.Policy) (permissions.ValidationError || error{InvalidOutputDirectory})!void {
    policy.* = .{};
    if (config.app_id.tag == .AppId) try policy.setAppId(config.app_id.payload_app_id().asSlice());
    for (config.permissions.items()) |*declaration| try policy.add(declarationFromConfig(declaration));
    if (!capture.isSafeOutputDir(config.output_dir.asSlice())) return error.InvalidOutputDirectory;
}

/// Hosted calls consume their arguments even when admission is refused.
fn releaseDeniedArgument(value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"struct" => {
            if (@hasDecl(T, "decref")) {
                value.decref(activeHost());
            } else {
                inline for (@typeInfo(T).@"struct".field_names) |name| releaseDeniedArgument(@field(value, name));
            }
        },
        else => {},
    }
}

/// Admit a path-taking effect: live authority, then a declaration covering
/// the path in the needed mode.
fn admitPathEffect(operation: []const u8, authority: u64, path: []const u8, write: bool) bool {
    return authorityIsLive(authority) and admitDeclared(operation, .files, active_policy.admitPath(path, write));
}

// A `Files` handle carries its authority: the host minted its root through
// `files_open_root!`, which is where the declaration was checked. What is left
// here is that the authority is this lifetime's; the path beneath the root is
// checked again by the confined walk itself.

/// Capability boundary for files_open_root!: where declarations and the app
/// id are checked, before anything is resolved.
fn capsExportedFilesOpenRoot(authority: u64, args: abi.HostFiles_open_rootArg1) callconv(.c) abi.HostFiles_open_rootResult {
    const root = args.root;
    const writable = args.mode == .read_write;
    const phase_operation = filesRootOperation(&root, writable);
    enforcePhase(phase_operation);
    const name = effect_phase.ruleFor(phase_operation).name;
    const live = authorityIsLive(authority);
    // A declared path whose text no declaration can cover is the path's
    // fault, not the grant's, so it answers `PathInvalid` rather than
    // `PermissionDenied`. Only a live authority gets that far: a stub reaches
    // nothing, whatever the path says.
    if (live and root.tag == .Declared and
        active_policy.admitPath(payloadIn(abi.RocStr, &root).asSlice(), writable) == .path_invalid)
    {
        return refusePathEffect(abi.HostFiles_open_rootResult, name, .{args});
    }
    const admitted = live and switch (root.tag) {
        // The app's own bundle, never writable.
        .BesideExecutable => !writable,
        .AppData, .AppConfig, .AppCache => requireAppId(name),
        .WorkingDirectory => admitDeclared(name, .files, active_policy.admitWorkingDirectory(writable)),
        .Declared => admitDeclared(name, .files, active_policy.admitPath(payloadIn(abi.RocStr, &root).asSlice(), writable)),
    };
    if (!admitted) return refuseEffect(abi.HostFiles_open_rootResult, name, .{args});
    return hostedFilesOpenRoot(activeHost(), root, writable);
}

// A named target transfers its RocStr to the trusted implementation. The
// native confined walk already accepts an empty path for the root itself.
fn takeFileTarget(target: abi.AtOrThisDirectory) abi.RocStr {
    return switch (target.tag) {
        .At => target.payload_at(),
        .ThisDirectory => abi.RocStr.empty(),
    };
}

/// Capability boundary for files_read_text!; the implementation below it is trusted host code.
fn capsExportedFilesReadText(authority: u64, args: abi.HostFiles_read_textArg1) callconv(.c) abi.HostFiles_read_textResult {
    const operation: PhaseOperation = .files_read_dir_read_text;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostFiles_read_textResult, name, .{args});
    return exportedFilesReadText(args.root, args.path);
}

/// Capability boundary for files_read_bytes!; the implementation below it is trusted host code.
fn capsExportedFilesReadBytes(authority: u64, args: abi.HostFiles_read_bytesArg1) callconv(.c) abi.HostFiles_read_bytesResult {
    const name = "Files.ReadDir.read_bytes!";
    enforcePhase(.files_read_bytes);
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostFiles_read_bytesResult, name, .{args});
    return exportedFilesReadBytes(args.root, args.path, args.max_bytes);
}

/// Capability boundary for files_list!; the implementation below it is trusted host code.
fn capsExportedFilesList(authority: u64, args: abi.HostFiles_listArg1) callconv(.c) abi.HostFiles_listResult {
    const operation: PhaseOperation = .files_read_dir_list;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostFiles_listResult, name, .{args});
    return exportedFilesList(args.root, takeFileTarget(args.target));
}

/// Capability boundary for opening an enumeration through the directory grant.
fn capsExportedFilesOpenCursor(authority: u64, args: abi.HostFiles_open_cursorArg1) callconv(.c) abi.HostFiles_open_cursorResult {
    const operation: PhaseOperation = .files_read_dir_open_cursor;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostFiles_open_cursorResult, name, .{args});
    return hostedFilesOpenCursor(activeHost(), args.root, takeFileTarget(args.target));
}

/// Capability boundary for files_stat!; the implementation below it is trusted host code.
fn capsExportedFilesMetadata(authority: u64, args: abi.HostFiles_statArg1) callconv(.c) abi.HostFiles_statResult {
    const operation: PhaseOperation = .files_read_dir_stat;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostFiles_statResult, name, .{args});
    return exportedFilesMetadata(args.root, takeFileTarget(args.target));
}

/// Capability boundary for files_write_text!; the implementation below it is trusted host code.
fn capsExportedFilesWriteText(authority: u64, args: abi.HostFiles_write_textArg1) callconv(.c) abi.HostFiles_write_textResult {
    const operation: PhaseOperation = .files_dir_write_text;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostFiles_write_textResult, name, .{args});
    return exportedFilesWriteText(args.root, args.path, args.contents);
}

/// Capability boundary for files_write_bytes!; the implementation below it is trusted host code.
fn capsExportedFilesWriteBytes(authority: u64, args: abi.HostFiles_write_bytesArg1) callconv(.c) abi.HostFiles_write_bytesResult {
    const operation: PhaseOperation = .files_dir_write_bytes;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostFiles_write_bytesResult, name, .{args});
    return exportedFilesWriteBytes(args.root, args.path, args.contents);
}

/// Capability boundary for http_send!; the implementation below it is trusted host code.
///
/// The first request is checked here. A URL that does not parse is left for
/// the exchange to report as `UnsupportedUri`, but only once HTTP is declared, so
/// an undeclared use fails the same way whatever the URL. Every redirect hop
/// is checked again inside the exchange through `admitHttpHop`.
fn capsHostedHttpSend(authority: u64, request: http_effect.Request) callconv(.c) abi.HostHttp_sendResult {
    const operation: PhaseOperation = .http_client_send;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    const admission: permissions.Admission = if (std.Uri.parse(request.uri.asSlice())) |uri|
        active_policy.admitHttp(uri)
    else |_| if (active_policy.declares(.http)) .allow else .undeclared;
    if (!authorityIsLive(authority) or !admitDeclared(name, .http, admission)) return refuseEffect(abi.HostHttp_sendResult, name, .{request});
    return hostedHttpSend(request);
}

/// Redirect-hop check handed to the HTTP exchange. HTTP is already declared
/// by the time a hop exists, so the only answers are allow and refuse.
fn admitHttpHop(uri: std.Uri) bool {
    return active_policy.admitHttp(uri) == .allow;
}

/// Capability boundary for cmd_run!; the implementation below it is trusted host code.
fn capsExportedCmdRun(authority: u64, args: abi.HostCmd_runArg1) callconv(.c) abi.HostCmd_runResult {
    const operation: PhaseOperation = .cmd_runner_run;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority) or !admitDeclared(name, .command, active_policy.admitCommand(args.program.asSlice()))) {
        return refuseEffect(abi.HostCmd_runResult, name, .{args});
    }
    return exportedCmdRun(args);
}

// Standard output and error belong to every app: the only refusal is an
// authority that is not this lifetime's.

/// Capability boundary for stdio_write_line!; the implementation below it is trusted host code.
fn capsExportedStdioWriteLine(authority: u64, args: abi.HostStdio_write_lineArg1) callconv(.c) abi.HostStdio_write_lineResult {
    const operation: PhaseOperation = if (args.stream == .stdout) .stdout_writer_line else .stderr_writer_line;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostStdio_write_lineResult, name, .{args});
    return stdioWriteResult(abi.HostStdio_write_lineResult, hostedStdioWriteLineCode(activeHost(), args.stream, args.text));
}

/// Capability boundary for stdio_write_text!; the implementation below it is trusted host code.
fn capsExportedStdioWriteText(authority: u64, args: abi.HostStdio_write_textArg1) callconv(.c) abi.HostStdio_write_textResult {
    const operation: PhaseOperation = if (args.stream == .stdout) .stdout_writer_write else .stderr_writer_write;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostStdio_write_textResult, name, .{args});
    return stdioWriteResult(abi.HostStdio_write_textResult, hostedStdioWriteTextCode(activeHost(), args.stream, args.text));
}

/// Capability boundary for stdio_write_bytes!; the implementation below it is trusted host code.
fn capsExportedStdioWriteBytes(authority: u64, args: abi.HostStdio_write_bytesArg1) callconv(.c) abi.HostStdio_write_bytesResult {
    const operation: PhaseOperation = if (args.stream == .stdout) .stdout_writer_write_bytes else .stderr_writer_write_bytes;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostStdio_write_bytesResult, name, .{args});
    return stdioWriteResult(abi.HostStdio_write_bytesResult, hostedStdioWriteBytesCode(activeHost(), args.stream, args.bytes));
}

/// Capability boundary for udp_bind!; the implementation below it is trusted host code.
fn capsExportedUdpBind(authority: u64, args: abi.HostUdp_bindArg1) callconv(.c) abi.HostUdp_bindResult {
    const operation: PhaseOperation = .udp_network_bind;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    const admission = active_policy.admitUdpBind(args.ip, args.port);
    if (!authorityIsLive(authority) or !admitDeclared(name, .udp, admission)) {
        return refuseEffect(abi.HostUdp_bindResult, name, .{args});
    }
    return exportedUdpBind(args);
}

/// Capability boundary for tcp_connect!; the implementation below it is trusted host code.
fn capsExportedTcpConnect(authority: u64, args: abi.HostTcp_connectArg1) callconv(.c) abi.HostTcp_connectResult {
    const operation: PhaseOperation = .tcp_network_connect;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) {
        return refuseEffect(abi.HostTcp_connectResult, name, .{args});
    }
    const perm_host = tcpPermissionHost(&args.host);
    if (args.port == 0) {
        if (!admitDeclared(name, .tcp, if (active_policy.declares(.tcp)) .allow else .undeclared)) {
            return refuseEffect(abi.HostTcp_connectResult, name, .{args});
        }
        return hostedTcpConnect(activeHost(), args, false);
    }
    const admission = active_policy.admitTcpConnect(perm_host, args.port);
    if (!admitDeclared(name, .tcp, admission)) {
        return refuseEffect(abi.HostTcp_connectResult, name, .{args});
    }
    const loopback_only = active_policy.tcpConnectLoopbackOnly(perm_host, args.port);
    return hostedTcpConnect(activeHost(), args, loopback_only);
}

/// Capability boundary for tcp_listen!; the implementation below it is trusted host code.
fn capsExportedTcpListen(authority: u64, args: abi.HostTcp_listenArg1) callconv(.c) abi.HostTcp_listenResult {
    const operation: PhaseOperation = .tcp_network_listen;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    const admission = active_policy.admitTcpListen(tcpPermissionIp(args.ip), args.port);
    if (!authorityIsLive(authority) or !admitDeclared(name, .tcp, admission)) {
        return refuseEffect(abi.HostTcp_listenResult, name, .{args});
    }
    return hostedTcpListen(activeHost(), args);
}

/// Capability boundary for store_open!; the implementation below it is trusted host code.
///
/// A store is opened from a `Files.ReadDir`, which carries its authority.
fn capsExportedStoreOpenRaw(dir: abi.ResourceDir, args: StoreOpen) callconv(.c) abi.HostStore_openResult {
    const operation: PhaseOperation = .assets_open;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(dir.authority)) return refuseEffect(abi.HostStore_openResult, name, .{ dir, args });
    return hostedStoreOpenRaw(activeHost(), .{ .arg0 = dir, .arg1 = args });
}

/// Capability boundary for window_read_clipboard!; the implementation below it is trusted host code.
fn capsExportedReadClipboard(authority: u64) callconv(.c) abi.HostWindow_read_clipboardResult {
    const operation: PhaseOperation = .window_clipboard_read_text;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority) or !admitDeclared(name, .clipboard_read, active_policy.admitClipboard(false))) {
        return refuseEffect(abi.HostWindow_read_clipboardResult, name, .{});
    }
    return exportedReadClipboard();
}

/// Capability boundary for window_set_clipboard_text!; the implementation below it is trusted host code.
fn capsExportedSetClipboardText(authority: u64, text_arg: abi.RocStr) callconv(.c) abi.HostWindow_set_clipboard_textResult {
    const operation: PhaseOperation = .window_clipboard_set_text;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority) or !admitDeclared(name, .clipboard_write, active_policy.admitClipboard(true))) {
        return refuseEffect(abi.HostWindow_set_clipboard_textResult, name, .{text_arg});
    }
    return exportedSetClipboardText(text_arg);
}

// Captures are the app's own output, confined beneath the output directory
// the host validated at startup: the only refusal is an authority that is
// not this lifetime's.

/// Capability boundary for capture_screenshot!; the implementation below it is trusted host code.
fn capsExportedCaptureScreenshot(authority: u64, path_arg: abi.RocStr) callconv(.c) abi.HostCapture_screenshotResult {
    const operation: PhaseOperation = .capture_writer_screenshot;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostCapture_screenshotResult, name, .{path_arg});
    return exportedCaptureScreenshot(path_arg);
}

/// Capability boundary for capture_screenshot_texture!; the implementation below it is trusted host code.
fn capsExportedCaptureScreenshotTexture(authority: u64, args: abi.HostCapture_screenshot_textureArg1) callconv(.c) abi.HostCapture_screenshot_textureResult {
    const operation: PhaseOperation = .capture_writer_screenshot_texture;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostCapture_screenshot_textureResult, name, .{args});
    return exportedCaptureScreenshotTexture(args);
}

/// Capability boundary for capture_start_recording!; the implementation below it is trusted host code.
fn capsExportedCaptureStartRecording(authority: u64, args: abi.HostCapture_start_recordingArg1) callconv(.c) abi.HostCapture_start_recordingResult {
    const operation: PhaseOperation = .capture_writer_start;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostCapture_start_recordingResult, name, .{args});
    return exportedCaptureStartRecording(args);
}

/// Capability boundary for capture_stop_recording!; the implementation below it is trusted host code.
fn capsHostedCaptureStopRecording(authority: u64) callconv(.c) abi.HostCapture_stop_recordingResult {
    const operation: PhaseOperation = .capture_writer_stop;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostCapture_stop_recordingResult, name, .{});
    return hostedCaptureStopRecording();
}

/// Capability boundary for app_read_env!; the implementation below it is trusted host code.
fn capsExportedAppReadEnvWindows(authority: u64, key_arg: abi.RocStr) callconv(.c) AppReadEnvResult {
    const operation: PhaseOperation = .app_environment_read;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority) or !admitDeclared(name, .env, active_policy.admitEnv(key_arg.asSlice()))) {
        return refuseEffect(AppReadEnvResult, name, .{key_arg});
    }
    return exportedAppReadEnvWindows(key_arg);
}

/// Capability boundary for app_read_env!; the implementation below it is trusted host code.
fn capsExportedAppReadEnvPosix(authority: u64, key_arg: abi.RocStr) callconv(.c) AppReadEnvResult {
    const operation: PhaseOperation = .app_environment_read;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority) or !admitDeclared(name, .env, active_policy.admitEnv(key_arg.asSlice()))) {
        return refuseEffect(AppReadEnvResult, name, .{key_arg});
    }
    return exportedAppReadEnvPosix(key_arg);
}

/// Capability boundary for text_startup_default_font!; the implementation below it is trusted host code.
///
/// The built-in font needs nothing. A configured font file is read from the
/// working directory, so it needs that declared.
fn capsExportedTextStartupDefaultFontRaw(authority: u64) callconv(.c) abi.HostText_startup_default_fontResult {
    const operation: PhaseOperation = .app_io_load_default_font;
    enforcePhase(operation);
    const name = effect_phase.ruleFor(operation).name;
    if (!authorityIsLive(authority)) return refuseEffect(abi.HostText_startup_default_fontResult, name, .{});
    if (startup_font_config) |font| {
        // The loader reports a malformed path before checking its grant.
        if (isSafeStoreRelativePath(font.path) and !admitPathEffect(name, authority, font.path, false)) {
            return refuseEffect(abi.HostText_startup_default_fontResult, name, .{});
        }
    }
    return exportedTextStartupDefaultFontRaw();
}

fn permissionDenied(comptime Result: type) Result {
    if (@typeInfo(Result) == .@"enum") return .err;
    // An error union with `PermissionDenied` as its only tag carries no
    // payload: the `Err` tag alone is the refusal.
    if (!@hasDecl(Result, "payload_err")) {
        var result = std.mem.zeroes(Result);
        result.tag = .Err;
        return result;
    }
    const Error = @typeInfo(@TypeOf(Result.payload_err)).@"fn".return_type.?;
    if (@typeInfo(Error) == .@"enum") return abiTryErr(Result, @as(Error, .permission_denied));
    var err = std.mem.zeroes(Error);
    err.tag = .PermissionDenied;
    return abiTryErr(Result, err);
}

fn expectPathInvalid(result: anytype) !void {
    try std.testing.expectEqual(.Err, result.tag);
    const err = result.payload_err();
    if (@typeInfo(@TypeOf(err)) == .@"enum") {
        try std.testing.expectEqual(.path_invalid, err);
    } else {
        try std.testing.expectEqual(.PathInvalid, err.tag);
    }
}

fn expectPermissionDenied(result: anytype) !void {
    if (@typeInfo(@TypeOf(result)) == .@"enum") {
        try std.testing.expectEqual(.err, result);
    } else if (!@hasDecl(@TypeOf(result), "payload_err")) {
        try std.testing.expectEqual(.Err, result.tag);
    } else {
        try std.testing.expectEqual(.Err, result.tag);
        const err = result.payload_err();
        if (@typeInfo(@TypeOf(err)) == .@"enum") {
            try std.testing.expectEqual(.permission_denied, err);
        } else {
            try std.testing.expectEqual(.PermissionDenied, err.tag);
        }
    }
}

// A static resource reference is sufficient here: denial must release the
// transferred reference without looking up a backend resource or doing I/O.
var denied_test_resource = [_]u64{ 0, std.math.maxInt(u64) };
fn deniedTestArgument(comptime T: type) T {
    if (T == *u64) return &denied_test_resource[1];
    // A zeroed Roc string or list has a null data pointer, which no real
    // argument has; the empty value is what an app would actually send.
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "empty")) return T.empty();
    if (@typeInfo(T) == .@"struct") {
        var value: T = undefined;
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| @field(value, name) = deniedTestArgument(Field);
        return value;
    }
    return std.mem.zeroes(T);
}

test "io authority is fixed for one lifetime and never accepts a stub or stale identity" {
    const empty: permissions.Policy = .{};
    beginIoLifetime(&empty);
    const first = active_io_authority;
    try std.testing.expect(authorityIsLive(first));
    try std.testing.expect(!authorityIsLive(0));
    endIoLifetime();
    try std.testing.expect(!authorityIsLive(first));
    beginIoLifetime(&empty);
    defer endIoLifetime();
    try std.testing.expect(authorityIsLive(active_io_authority));
    try std.testing.expect(!authorityIsLive(first));
}

/// A policy that declares every facility as widely as it can be declared, so
/// a refusal under it can only come from the authority.
fn testPolicyDeclaringEverything() !permissions.Policy {
    var policy: permissions.Policy = .{};
    for ([_]permissions.Declaration{ .http_any, .udp_any, .tcp_any, .command_any, .env_any, .clipboard_read, .clipboard_write, .{ .files_any = .read_write } }) |declaration| {
        try policy.add(declaration);
    }
    return policy;
}

const long_test_text = "denied argument longer than the small string representation";

/// A `Files` root as the platform would send it; `text` is the declared path.
fn testFilesRoot(comptime tag: @FieldType(FilesRoot, "tag"), text: []const u8, roc_host: *RocHost) FilesRoot {
    var root = std.mem.zeroes(FilesRoot);
    root.tag = tag;
    if (tag == .Declared) @as(*abi.RocStr, @ptrCast(@alignCast(&root.payload))).* = abi.RocStr.fromSlice(text, roc_host);
    return root;
}

test "every gated entry point refuses a stub authority and consumes arguments" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const previous_host = active_roc_host;
    active_roc_host = &roc_host;
    defer active_roc_host = previous_host;
    const everything = try testPolicyDeclaringEverything();
    beginIoLifetime(&everything);
    defer endIoLifetime();
    const previous_font = startup_font_config;
    startup_font_config = .{ .path = "denied-font.ttf", .size = 20 };
    defer startup_font_config = previous_font;
    const phase = PhaseScope.enter(.startup);
    defer phase.leave();
    const stub: u64 = 0;
    try expectPermissionDenied(capsExportedFilesOpenRoot(stub, .{ .root = testFilesRoot(.Declared, long_test_text, &roc_host), .mode = .read_write }));
    try expectPermissionDenied(capsExportedFilesReadText(stub, .{ .root = abi.RocStr.fromSlice(long_test_text, &roc_host), .path = abi.RocStr.fromSlice(long_test_text, &roc_host) }));
    try expectPermissionDenied(capsExportedFilesReadBytes(stub, .{ .root = abi.RocStr.fromSlice(long_test_text, &roc_host), .path = abi.RocStr.fromSlice(long_test_text, &roc_host), .max_bytes = MAX_FILE_READ_BYTES }));
    try expectPermissionDenied(capsExportedFilesList(stub, .{ .root = abi.RocStr.fromSlice(long_test_text, &roc_host), .target = abiUnionPayload(abi.AtOrThisDirectory, .At, "at", abi.RocStr.fromSlice(long_test_text, &roc_host)) }));
    try expectPermissionDenied(capsExportedFilesMetadata(stub, .{ .root = abi.RocStr.fromSlice(long_test_text, &roc_host), .target = abiUnionPayload(abi.AtOrThisDirectory, .At, "at", abi.RocStr.fromSlice(long_test_text, &roc_host)) }));
    try expectPermissionDenied(capsExportedFilesWriteText(stub, .{ .root = abi.RocStr.fromSlice(long_test_text, &roc_host), .path = abi.RocStr.fromSlice(long_test_text, &roc_host), .contents = abi.RocStr.fromSlice(long_test_text, &roc_host) }));
    try expectPermissionDenied(capsExportedFilesWriteBytes(stub, .{ .root = abi.RocStr.fromSlice(long_test_text, &roc_host), .path = abi.RocStr.fromSlice("denied-long-file-name-never-opened", &roc_host), .contents = abi.RocListWith(u8, false).empty() }));
    try expectPermissionDenied(capsHostedHttpSend(stub, deniedTestArgument(http_effect.Request)));
    try expectPermissionDenied(capsExportedCmdRun(stub, deniedTestArgument(abi.HostCmd_runArg1)));
    try expectPermissionDenied(capsExportedStdioWriteLine(stub, .{ .stream = .stdout, .text = abi.RocStr.fromSlice(long_test_text, &roc_host) }));
    try expectPermissionDenied(capsExportedStdioWriteText(stub, .{ .stream = .stderr, .text = abi.RocStr.fromSlice(long_test_text, &roc_host) }));
    try expectPermissionDenied(capsExportedStdioWriteBytes(stub, .{ .stream = .stderr, .bytes = abi.RocListWith(u8, false).empty() }));
    try expectPermissionDenied(capsExportedUdpBind(stub, deniedTestArgument(abi.HostUdp_bindArg1)));
    var tcp_connect_stub = deniedTestArgument(abi.HostTcp_connectArg1);
    tcp_connect_stub.host = abiUnionPayload(abi.IpOrName, .Name, "name", abi.RocStr.fromSlice(long_test_text, &roc_host));
    tcp_connect_stub.port = 7000;
    try expectPermissionDenied(capsExportedTcpConnect(stub, tcp_connect_stub));
    try expectPermissionDenied(capsExportedTcpListen(stub, deniedTestArgument(abi.HostTcp_listenArg1)));
    var sqlite_args = deniedTestArgument(abi.HostSqlite_openArgs);
    sqlite_args.authority = stub;
    sqlite_args.target = abiUnionNamed(abi.InMemoryOrOnDisk, "InMemory");
    try expectPermissionDenied(hostedSqliteOpen(sqlite_args));
    const denied_directory: abi.ResourceDir = .{
        .authority = stub,
        .root = abi.RocStr.fromSlice(long_test_text, &roc_host),
        .prefix = abi.RocStr.fromSlice(long_test_text, &roc_host),
    };
    const sqlite_target = abiUnionPayload(abi.InMemoryOrOnDisk, .OnDisk, "on_disk", abi.InMemoryOrOnDiskOnDisk{
        .dir = denied_directory,
        .path = abi.RocStr.fromSlice(long_test_text, &roc_host),
    });
    sqlite_args.authority = active_io_authority;
    sqlite_args.target = sqlite_target;
    try expectPermissionDenied(hostedSqliteOpen(sqlite_args));
    const store_args = testStoreManifest(&roc_host, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef");
    try expectPermissionDenied(capsExportedStoreOpenRaw(deniedTestArgument(abi.ResourceDir), store_args));
    try expectPermissionDenied(capsExportedReadClipboard(stub));
    try expectPermissionDenied(capsExportedSetClipboardText(stub, abi.RocStr.fromSlice(long_test_text, &roc_host)));
    {
        const task = PhaseScope.enter(.task);
        defer task.leave();
        try expectPermissionDenied(capsExportedCaptureScreenshot(stub, abi.RocStr.fromSlice(long_test_text, &roc_host)));
    }
    try expectPermissionDenied(capsExportedCaptureScreenshotTexture(stub, deniedTestArgument(abi.HostCapture_screenshot_textureArg1)));
    try expectPermissionDenied(capsExportedCaptureStartRecording(stub, deniedTestArgument(abi.HostCapture_start_recordingArg1)));
    try expectPermissionDenied(capsHostedCaptureStopRecording(stub));
    if (builtin.os.tag == .windows) {
        try expectPermissionDenied(capsExportedAppReadEnvWindows(stub, abi.RocStr.fromSlice(long_test_text, &roc_host)));
    } else {
        try expectPermissionDenied(capsExportedAppReadEnvPosix(stub, abi.RocStr.fromSlice(long_test_text, &roc_host)));
    }
    try expectPermissionDenied(capsExportedTextStartupDefaultFontRaw(stub));
}

test "a target outside every declared scope is refused with PermissionDenied and consumes arguments" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const previous_host = active_roc_host;
    active_roc_host = &roc_host;
    defer active_roc_host = previous_host;
    var policy: permissions.Policy = .{};
    try policy.add(.{ .http_origin = "https://api.example.com" });
    try policy.add(.{ .udp_bind = 40000 });
    try policy.add(.{ .tcp_listen = 7000 });
    try policy.add(.{ .tcp_connect = .{ .host = "lobby.example.com", .port = 7001 } });
    try policy.add(.{ .command = "git" });
    try policy.add(.{ .env_var = "ROC_RAY_DECLARED" });
    try policy.add(.{ .working_directory = .read_only });
    beginIoLifetime(&policy);
    defer endIoLifetime();
    const previous_font = startup_font_config;
    startup_font_config = .{ .path = "../outside-font.ttf", .size = 20 };
    defer startup_font_config = previous_font;
    last_undeclared_use = null;
    const phase = PhaseScope.enter(.startup);
    defer phase.leave();
    const live = active_io_authority;
    const outside = "../outside-the-working-directory-and-long-enough";

    // A root outside every declaration is refused before anything is resolved.
    try expectPermissionDenied(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.Declared, "/etc/an-absolute-path-no-declaration-covers", &roc_host), .mode = .read_only }));
    // A `..` path is no declaration's to cover without `FilesAny`: that is
    // the path's shape, so it is `PathInvalid`, not `PermissionDenied`.
    try expectPathInvalid(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.Declared, outside, &roc_host), .mode = .read_only }));
    try expectPathInvalid(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.Declared, "/srv/data/../and-a-long-enough-escape", &roc_host), .mode = .read_write }));
    // A read-only declaration does not admit a writable handle, even beneath it.
    try expectPermissionDenied(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.WorkingDirectory, "", &roc_host), .mode = .read_write }));
    try expectPermissionDenied(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.Declared, "inside-but-read-only-and-long-enough", &roc_host), .mode = .read_write }));
    // The bundle beside the executable is never writable.
    try expectPermissionDenied(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.BesideExecutable, "", &roc_host), .mode = .read_write }));
    var request = deniedTestArgument(http_effect.Request);
    request.uri = abi.RocStr.fromSlice("https://elsewhere.example.com/not-the-declared-origin", &roc_host);
    try expectPermissionDenied(capsHostedHttpSend(live, request));
    var command = deniedTestArgument(abi.HostCmd_runArg1);
    command.program = abi.RocStr.fromSlice("an-undeclared-program-with-a-long-name", &roc_host);
    try expectPermissionDenied(capsExportedCmdRun(live, command));
    var bind = deniedTestArgument(abi.HostUdp_bindArg1);
    bind.ip = 0x7f000001;
    bind.port = 40001;
    try expectPermissionDenied(capsExportedUdpBind(live, bind));
    var tcp_listen_outside = deniedTestArgument(abi.HostTcp_listenArg1);
    tcp_listen_outside.ip = abiUnionPayload(abi.Ipv4OrIpv6, .Ipv4, "ipv4", @as(u32, 0x7f000001));
    tcp_listen_outside.port = 7001;
    try expectPermissionDenied(capsExportedTcpListen(live, tcp_listen_outside));
    var tcp_connect_outside = deniedTestArgument(abi.HostTcp_connectArg1);
    tcp_connect_outside.host = abiUnionPayload(abi.IpOrName, .Name, "name", abi.RocStr.fromSlice("outside.example.com.with.a.long.hostname", &roc_host));
    tcp_connect_outside.port = 7001;
    try expectPermissionDenied(capsExportedTcpConnect(live, tcp_connect_outside));
    if (builtin.os.tag == .windows) {
        try expectPermissionDenied(capsExportedAppReadEnvWindows(live, abi.RocStr.fromSlice("AN_UNDECLARED_VARIABLE_WITH_A_LONG_NAME", &roc_host)));
    } else {
        try expectPermissionDenied(capsExportedAppReadEnvPosix(live, abi.RocStr.fromSlice("AN_UNDECLARED_VARIABLE_WITH_A_LONG_NAME", &roc_host)));
    }
    // The configured font path climbs out with `..`, which is the path's
    // fault: the loader's own `AssetPathInvalid`, before any file is read.
    const font = capsExportedTextStartupDefaultFontRaw(live);
    try std.testing.expectEqual(.Err, font.tag);
    try std.testing.expectEqual(abi.HostText_startup_default_fontErr.asset_path_invalid, font.payload_err());
    // Every facility above was declared, so none of these was a programmer error.
    try std.testing.expect(last_undeclared_use == null);
}

test "using a facility the app never declared is a programmer error that names the facility" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const previous_host = active_roc_host;
    active_roc_host = &roc_host;
    defer active_roc_host = previous_host;
    const empty: permissions.Policy = .{};
    beginIoLifetime(&empty);
    defer endIoLifetime();
    const phase = PhaseScope.enter(.startup);
    defer phase.leave();
    const live = active_io_authority;
    defer last_undeclared_use = null;

    const Case = struct { facility: permissions.Facility, operation: []const u8 };
    const expectUndeclared = struct {
        fn check(expected: Case) !void {
            const use = last_undeclared_use orelse return error.TestExpectedUndeclaredUse;
            try std.testing.expectEqual(expected.facility, use.facility);
            try std.testing.expectEqualStrings(expected.operation, use.operation);
            last_undeclared_use = null;
        }
    }.check;

    try expectPermissionDenied(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.WorkingDirectory, "", &roc_host), .mode = .read_only }));
    try expectUndeclared(.{ .facility = .files, .operation = "Files.Access.open_working_directory_read!" });
    try expectPermissionDenied(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.Declared, long_test_text, &roc_host), .mode = .read_write }));
    try expectUndeclared(.{ .facility = .files, .operation = "Files.Access.open_dir!" });
    last_missing_app_id = null;
    defer last_missing_app_id = null;
    try expectPermissionDenied(capsExportedFilesOpenRoot(live, .{ .root = testFilesRoot(.AppData, "", &roc_host), .mode = .read_write }));
    try std.testing.expectEqualStrings("Files.Access.open_app_data!", last_missing_app_id.?);
    var request = deniedTestArgument(http_effect.Request);
    request.uri = abi.RocStr.fromSlice("not a url at all, but http is undeclared anyway", &roc_host);
    try expectPermissionDenied(capsHostedHttpSend(live, request));
    try expectUndeclared(.{ .facility = .http, .operation = "Http.Client.send!" });
    try expectPermissionDenied(capsExportedCmdRun(live, deniedTestArgument(abi.HostCmd_runArg1)));
    try expectUndeclared(.{ .facility = .command, .operation = "Cmd.Runner.run!" });
    try expectPermissionDenied(capsExportedUdpBind(live, deniedTestArgument(abi.HostUdp_bindArg1)));
    try expectUndeclared(.{ .facility = .udp, .operation = "Udp.Network.bind!" });
    var undeclared_tcp_connect = deniedTestArgument(abi.HostTcp_connectArg1);
    undeclared_tcp_connect.host = abiUnionPayload(abi.IpOrName, .Name, "name", abi.RocStr.fromSlice("undeclared.example.com.long.name", &roc_host));
    undeclared_tcp_connect.port = 7000;
    try expectPermissionDenied(capsExportedTcpConnect(live, undeclared_tcp_connect));
    try expectUndeclared(.{ .facility = .tcp, .operation = "Tcp.Network.connect!" });
    try expectPermissionDenied(capsExportedTcpListen(live, deniedTestArgument(abi.HostTcp_listenArg1)));
    try expectUndeclared(.{ .facility = .tcp, .operation = "Tcp.Network.listen!" });
    try expectPermissionDenied(capsExportedReadClipboard(live));
    try expectUndeclared(.{ .facility = .clipboard_read, .operation = "Window.Clipboard.read_text!" });
    try expectPermissionDenied(capsExportedSetClipboardText(live, abi.RocStr.fromSlice(long_test_text, &roc_host)));
    try expectUndeclared(.{ .facility = .clipboard_write, .operation = "Window.Clipboard.set_text!" });
    if (builtin.os.tag != .windows) {
        try expectPermissionDenied(capsExportedAppReadEnvPosix(live, abi.RocStr.fromSlice(long_test_text, &roc_host)));
        try expectUndeclared(.{ .facility = .env, .operation = "App.Environment.read!" });
    }
    // In-memory SQLite and a store beside the executable are the app's own.
    try std.testing.expect(last_undeclared_use == null);
}

/// Whether `slice` points into `container`'s own bytes.
///
/// A short `RocStr` keeps its bytes inside itself, so a slice read from a tag
/// payload in place points into the payload; one read from a `payload_*()`
/// copy points into a stack temporary that is gone by the next statement.
/// Debug builds tend to leave that stack alone, so a dangling slice still
/// reads correctly there and only goes wrong under ReleaseFast. Asking where
/// the slice points is what makes the test fail in every build mode.
fn sliceWithin(slice: []const u8, container: anytype) bool {
    const start = @intFromPtr(container);
    const end = start + @sizeOf(@TypeOf(container.*));
    const at = @intFromPtr(slice.ptr);
    return at >= start and at + slice.len <= end;
}

/// One transported declaration holding `text` in the payload's first `RocStr`.
fn testDeclaration(comptime tag: @FieldType(abi.App_config_for_hostOkPermissions, "tag"), text: []const u8, roc_host: *RocHost) abi.App_config_for_hostOkPermissions {
    var declaration = std.mem.zeroes(abi.App_config_for_hostOkPermissions);
    declaration.tag = tag;
    @as(*abi.RocStr, @ptrCast(@alignCast(&declaration.payload))).* = abi.RocStr.fromSlice(text, roc_host);
    return declaration;
}

test "short strings in tag payloads are read in place, in every build mode" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    const previous_host = active_roc_host;
    active_roc_host = &roc_host;
    defer active_roc_host = previous_host;

    // Every string below is short enough to live inside its `RocStr`.
    var declarations = [_]abi.App_config_for_hostOkPermissions{
        testDeclaration(.HttpOrigin, "http://a.test", &roc_host),
        testDeclaration(.Command, "git", &roc_host),
        testDeclaration(.EnvVar, "HOME", &roc_host),
        testDeclaration(.Directory, "saves", &roc_host),
        testDeclaration(.UdpPeer, "10.0.0.2", &roc_host),
        testDeclaration(.TcpConnect, "a.test", &roc_host),
    };
    @as(*@TypeOf(declarations[3].payload_directory()), @ptrCast(@alignCast(&declarations[3].payload))).mode = .read_write;
    @as(*@TypeOf(declarations[4].payload_udp_peer()), @ptrCast(@alignCast(&declarations[4].payload))).port = 9000;
    @as(*@TypeOf(declarations[5].payload_tcp_connect()), @ptrCast(@alignCast(&declarations[5].payload))).port = 7000;
    for (&declarations) |*declaration| {
        const text = @as(*const abi.RocStr, @ptrCast(@alignCast(&declaration.payload)));
        try std.testing.expect(text.isSmallStr());
    }

    // The declaration's slices point into the declaration itself.
    for (&declarations) |*declaration| {
        const text: []const u8 = switch (declarationFromConfig(declaration)) {
            .http_origin => |origin| origin,
            .command => |program| program,
            .env_var => |name| name,
            .directory => |directory| directory.path,
            .udp_peer => |peer| peer.address,
            .tcp_connect => |target| target.host,
            else => unreachable,
        };
        try std.testing.expect(sliceWithin(text, declaration));
    }

    // And the policy built from them holds the text they said.
    var config = deniedTestArgument(AppConfig);
    config.app_id = abiUnionNamed(abi.AppIdOrNoAppId, "NoAppId");
    config.output_dir = abi.RocStr.fromSlice(".", &roc_host);
    defer config.output_dir.decref(&roc_host);
    config.permissions = abi.RocList(abi.App_config_for_hostOkPermissions).fromSlice(&declarations, &roc_host);
    defer config.permissions.decref(&roc_host);
    var policy: permissions.Policy = .{};
    try policyFromConfig(&config, &policy);
    try std.testing.expectEqual(permissions.Admission.allow, policy.admitCommand("git"));
    try std.testing.expectEqual(permissions.Admission.allow, policy.admitEnv("HOME"));
    try std.testing.expectEqual(permissions.Admission.allow, policy.admitPath("saves/slot1", true));
    try std.testing.expectEqual(permissions.Admission.allow, policy.admitUdpPeer(permissions.parseIp4("10.0.0.2").?, 9000));
    try std.testing.expectEqual(permissions.Admission.allow, policy.admitTcpConnect(.{ .name = "a.test" }, 7000));

    // A files root and a designation carry their paths the same way.
    const root = testFilesRoot(.Declared, "saves", &roc_host);
    defer root.decref(&roc_host);
    try std.testing.expect(sliceWithin(filesRootRequest(&root, true).text, &root));

    const drop = testDesignation(.Drop, "/t/a.png", &roc_host);
    defer drop.decref(&roc_host);
    try std.testing.expect(sliceWithin(designatedText(&drop), &drop));
    const arg = testDesignation(.Arg, "a.csv", &roc_host);
    defer arg.decref(&roc_host);
    try std.testing.expect(sliceWithin(designatedText(&arg), &arg));
}

test "startup refuses an invalid declaration or an escaping output directory" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = abi.makeRocHost(&roc_env);
    var declaration = std.mem.zeroes(abi.App_config_for_hostOkPermissions);
    declaration.tag = .HttpOrigin;
    const origin = abi.RocStr.fromSlice("https://example.com/with/a/path", &roc_host);
    @as(*abi.RocStr, @ptrCast(@alignCast(&declaration.payload))).* = origin;
    defer origin.decref(&roc_host);
    var declarations = [_]abi.App_config_for_hostOkPermissions{declaration};
    var config = deniedTestArgument(AppConfig);
    config.app_id = abiUnionNamed(abi.AppIdOrNoAppId, "NoAppId");
    config.output_dir = abi.RocStr.fromSlice(".", &roc_host);
    defer config.output_dir.decref(&roc_host);
    config.permissions = abi.RocList(abi.App_config_for_hostOkPermissions).fromSlice(&declarations, &roc_host);
    defer config.permissions.decref(&roc_host);
    var policy: permissions.Policy = .{};
    try std.testing.expectError(error.InvalidOrigin, policyFromConfig(&config, &policy));

    var valid = deniedTestArgument(AppConfig);
    valid.app_id = abiUnionNamed(abi.AppIdOrNoAppId, "NoAppId");
    valid.output_dir = abi.RocStr.fromSlice(".", &roc_host);
    try policyFromConfig(&valid, &policy);
    valid.output_dir.decref(&roc_host);
    valid.output_dir = abi.RocStr.fromSlice("../outside", &roc_host);
    defer valid.output_dir.decref(&roc_host);
    try std.testing.expectError(error.InvalidOutputDirectory, policyFromConfig(&valid, &policy));
}

test "TCP phase enforcement distinguishes waiting operations from update-legal ones" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    const previous_host = active_roc_host;
    active_roc_host = &roc_host;
    defer active_roc_host = previous_host;
    const everything = try testPolicyDeclaringEverything();
    beginIoLifetime(&everything);
    defer endIoLifetime();
    defer last_phase_violation = null;

    // Waiting TCP effects must report a phase violation when called in `update!`.
    {
        const update = PhaseScope.enter(.update);
        defer update.leave();

        last_phase_violation = null;
        _ = capsExportedTcpConnect(0, deniedTestArgument(abi.HostTcp_connectArg1));
        try std.testing.expect(last_phase_violation != null);
        try std.testing.expectEqual(Phase.update, last_phase_violation.?.actual);

        last_phase_violation = null;
        const stub_listener = allocateTestResourceStub(&roc_host);
        _ = hostedTcpListenerAccept(&roc_host, .{
            .listener = stub_listener,
            .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 0)),
            .nodelay = true,
        });
        try std.testing.expect(last_phase_violation != null);

        last_phase_violation = null;
        const stub_conn_r = allocateTestResourceStub(&roc_host);
        _ = hostedTcpRead(&roc_host, .{
            .connection = stub_conn_r,
            .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 0)),
            .max_bytes = 64,
            .exact = false,
        });
        try std.testing.expect(last_phase_violation != null);

        last_phase_violation = null;
        const stub_conn_w = allocateTestResourceStub(&roc_host);
        _ = hostedTcpWrite(&roc_host, .{
            .connection = stub_conn_w,
            .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 0)),
            .bytes = abi.RocListWith(u8, false).empty(),
        });
        try std.testing.expect(last_phase_violation != null);

        // Non-waiting TCP effects (`listen!`, `close!`, `shutdown_write!`) are legal in `update!`.
        last_phase_violation = null;
        try expectPermissionDenied(capsExportedTcpListen(0, deniedTestArgument(abi.HostTcp_listenArg1)));
        try std.testing.expect(last_phase_violation == null);
        try expectPermissionDenied(hostedTcpListenerClose(&roc_host, allocateTestResourceStub(&roc_host)));
        try std.testing.expect(last_phase_violation == null);
        try expectPermissionDenied(hostedTcpShutdownWrite(&roc_host, allocateTestResourceStub(&roc_host)));
        try std.testing.expect(last_phase_violation == null);
        try expectPermissionDenied(hostedTcpClose(&roc_host, allocateTestResourceStub(&roc_host)));
        try std.testing.expect(last_phase_violation == null);
    }

    // All non-waiting TCP effects must be refused in `render!`.
    {
        const render = PhaseScope.enter(.render);
        defer render.leave();

        last_phase_violation = null;
        _ = capsExportedTcpListen(0, deniedTestArgument(abi.HostTcp_listenArg1));
        try std.testing.expect(last_phase_violation != null);
        try std.testing.expectEqual(Phase.render, last_phase_violation.?.actual);

        last_phase_violation = null;
        _ = hostedTcpListenerClose(&roc_host, allocateTestResourceStub(&roc_host));
        try std.testing.expect(last_phase_violation != null);

        last_phase_violation = null;
        _ = hostedTcpShutdownWrite(&roc_host, allocateTestResourceStub(&roc_host));
        try std.testing.expect(last_phase_violation != null);

        last_phase_violation = null;
        _ = hostedTcpClose(&roc_host, allocateTestResourceStub(&roc_host));
        try std.testing.expect(last_phase_violation != null);
    }
}

test "TCP stub handles return PermissionDenied and consume arguments cleanly" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    const startup = PhaseScope.enter(.startup);
    defer startup.leave();

    try expectPermissionDenied(hostedTcpListenerAccept(&roc_host, .{
        .listener = allocateTestResourceStub(&roc_host),
        .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 10)),
        .nodelay = true,
    }));
    try expectPermissionDenied(hostedTcpListenerClose(&roc_host, allocateTestResourceStub(&roc_host)));
    try expectPermissionDenied(hostedTcpRead(&roc_host, .{
        .connection = allocateTestResourceStub(&roc_host),
        .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 10)),
        .max_bytes = 64,
        .exact = false,
    }));
    try expectPermissionDenied(hostedTcpWrite(&roc_host, .{
        .connection = allocateTestResourceStub(&roc_host),
        .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 10)),
        .bytes = abi.RocListWith(u8, false).fromSlice("must-be-freed", &roc_host),
    }));
    try expectPermissionDenied(hostedTcpShutdownWrite(&roc_host, allocateTestResourceStub(&roc_host)));
    try expectPermissionDenied(hostedTcpClose(&roc_host, allocateTestResourceStub(&roc_host)));
}

test "TCP listener and connection heaps report ResourceLimit at saturation and reuse retired slots" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    const startup = PhaseScope.enter(.startup);
    defer startup.leave();
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        tcp_connection_heap.deinitAll();
        tcp_listener_heap.deinitAll();
    }

    const rt = zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .enable_main_executor = true,
    }) catch return;
    defer rt.deinit();
    tcp_effect.activate(rt, false);
    defer tcp_effect.deactivate();

    const loopback_ip = abiUnionPayload(abi.Ipv4OrIpv6, .Ipv4, "ipv4", @as(u32, 0x7f000001));
    var listeners: [MAX_LIVE_TCP_LISTENERS]*u64 = undefined;
    for (&listeners) |*handle| {
        const bound = hostedTcpListen(&roc_host, .{ .ip = loopback_ip, .port = 0 });
        try std.testing.expectEqual(abi.HostTcp_listenResultTag.Ok, bound.tag);
        handle.* = bound.payload_ok().handle;
    }
    try std.testing.expectEqual(MAX_LIVE_TCP_LISTENERS, tcp_listener_heap.active());

    const refused_listener = hostedTcpListen(&roc_host, .{ .ip = loopback_ip, .port = 0 });
    try std.testing.expectEqual(abi.HostTcp_listenResultTag.Err, refused_listener.tag);
    try std.testing.expectEqual(abi.HostTcp_listenErr.resource_limit, refused_listener.payload_err());

    // Releasing one listener lets the next listen reuse its retired slot.
    const retired_token = listeners[0].*;
    releaseResourceBox(&roc_host, listeners[0]);
    const reused = hostedTcpListen(&roc_host, .{ .ip = loopback_ip, .port = 0 });
    try std.testing.expectEqual(abi.HostTcp_listenResultTag.Ok, reused.tag);
    listeners[0] = reused.payload_ok().handle;
    const listen_port = reused.payload_ok().local.port;

    // Stale token no longer resolves.
    const stale = allocateTestResourceStub(&roc_host);
    stale.* = retired_token;
    const stale_close = hostedTcpListenerClose(&roc_host, stale);
    try std.testing.expectEqual(abi.HostTcp_closeResultTag.Err, stale_close.tag);
    try std.testing.expectEqual(abi.HostTcp_closeErr.unavailable, stale_close.payload_err());

    // Fill all 32 connection slots (16 loopback pairs = 32 connections).
    var conns: [MAX_LIVE_TCP_CONNECTIONS]*u64 = undefined;
    var count: usize = 0;
    while (count < MAX_LIVE_TCP_CONNECTIONS) : (count += 2) {
        const client = hostedTcpConnect(&roc_host, .{
            .host = abiUnionPayload(abi.IpOrName, .Ip, "ip", loopback_ip),
            .port = listen_port,
            .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 2000)),
            .nodelay = true,
        }, true);
        try std.testing.expectEqual(abi.HostTcp_connectResultTag.Ok, client.tag);
        conns[count] = client.payload_ok().handle;

        const server = hostedTcpListenerAccept(&roc_host, .{
            .listener = retainTestResourceBox(listeners[0]),
            .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 2000)),
            .nodelay = true,
        });
        try std.testing.expectEqual(abi.HostTcp_listener_acceptResultTag.Ok, server.tag);
        conns[count + 1] = server.payload_ok().handle;
    }
    try std.testing.expectEqual(MAX_LIVE_TCP_CONNECTIONS, tcp_connection_heap.active());

    // 33rd connection must be refused with ResourceLimit.
    const refused_conn = hostedTcpConnect(&roc_host, .{
        .host = abiUnionPayload(abi.IpOrName, .Ip, "ip", loopback_ip),
        .port = listen_port,
        .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 2000)),
        .nodelay = true,
    }, true);
    try std.testing.expectEqual(abi.HostTcp_connectResultTag.Err, refused_conn.tag);
    try std.testing.expectEqual(abi.HostTcp_connectErrTag.ResourceLimit, refused_conn.payload_err().tag);

    for (conns) |handle| releaseResourceBox(&roc_host, handle);
    for (listeners) |handle| releaseResourceBox(&roc_host, handle);
    drainRetiredResourcesUpTo(std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), tcp_connection_heap.active());
    try std.testing.expectEqual(@as(usize, 0), tcp_listener_heap.active());
}

test "shutdown cancellation wakes tasks parked in TCP accept and read with Unavailable" {
    var roc_env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var roc_host = routingTestHost(&roc_env);
    const previous_host = active_roc_host;
    active_roc_host = &roc_host;
    defer active_roc_host = previous_host;
    defer {
        drainRetiredResourcesUpTo(std.math.maxInt(usize));
        tcp_connection_heap.deinitAll();
        tcp_listener_heap.deinitAll();
    }

    const rt = zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .enable_main_executor = true,
    }) catch return;
    defer rt.deinit();
    tcp_effect.activate(rt, false);
    defer tcp_effect.deactivate();

    const startup = PhaseScope.enter(.startup);
    const loopback_ip = abiUnionPayload(abi.Ipv4OrIpv6, .Ipv4, "ipv4", @as(u32, 0x7f000001));
    const bound = hostedTcpListen(&roc_host, .{ .ip = loopback_ip, .port = 0 });
    try std.testing.expectEqual(abi.HostTcp_listenResultTag.Ok, bound.tag);
    const listener = bound.payload_ok().handle;
    const port = bound.payload_ok().local.port;
    defer releaseResourceBox(&roc_host, listener);

    const client = hostedTcpConnect(&roc_host, .{
        .host = abiUnionPayload(abi.IpOrName, .Ip, "ip", loopback_ip),
        .port = port,
        .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 2000)),
        .nodelay = true,
    }, true);
    try std.testing.expectEqual(abi.HostTcp_connectResultTag.Ok, client.tag);
    const client_handle = client.payload_ok().handle;
    defer releaseResourceBox(&roc_host, client_handle);

    const server = hostedTcpListenerAccept(&roc_host, .{
        .listener = retainTestResourceBox(listener),
        .timeout = abiUnionPayload(abi.MillisecondsOrWaitForever, .Milliseconds, "milliseconds", @as(u64, 2000)),
        .nodelay = true,
    });
    try std.testing.expectEqual(abi.HostTcp_listener_acceptResultTag.Ok, server.tag);
    const server_handle = server.payload_ok().handle;
    defer releaseResourceBox(&roc_host, server_handle);
    startup.leave();

    const AcceptWorker = struct {
        fn run(host: *RocHost, handle: *u64) !void {
            const task = PhaseScope.enter(.task);
            defer task.leave();
            const res = hostedTcpListenerAccept(host, .{
                .listener = handle,
                .timeout = abiUnion(abi.MillisecondsOrWaitForever, .WaitForever),
                .nodelay = true,
            });
            try std.testing.expectEqual(abi.HostTcp_listener_acceptResultTag.Err, res.tag);
            try std.testing.expectEqual(abi.HostTcp_listener_acceptErr.unavailable, res.payload_err());
        }
    };
    const ReadWorker = struct {
        fn run(host: *RocHost, handle: *u64) !void {
            const task = PhaseScope.enter(.task);
            defer task.leave();
            const res = hostedTcpRead(host, .{
                .connection = handle,
                .timeout = abiUnion(abi.MillisecondsOrWaitForever, .WaitForever),
                .max_bytes = 4096,
                .exact = false,
            });
            try std.testing.expectEqual(abi.HostTcp_readResultTag.Err, res.tag);
            try std.testing.expectEqual(abi.HostTcp_readErrTag.Unavailable, res.payload_err().tag);
        }
    };

    var accept_task = try rt.spawn(AcceptWorker.run, .{ &roc_host, retainTestResourceBox(listener) });
    var read_task = try rt.spawn(ReadWorker.run, .{ &roc_host, retainTestResourceBox(server_handle) });
    try rt.sleep(.fromMilliseconds(20));

    accept_task.cancel();
    read_task.cancel();
    try accept_task.join();
    try read_task.join();

    try std.testing.expectEqual(@as(usize, 0), tcp_effect.reservedReadBytes());
}

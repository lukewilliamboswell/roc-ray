//! Quint Informal Trace Format (ITF) parser, model-based testing (MBT) replay
//! drivers for `pcm_stream.Queue` and `tcp_effect`, and counterexample
//! regression tests.
//!
//! Each trace under `models/traces/*.itf.json` is produced by Quint from
//! `models/pcm_stream_queue.qnt` or `models/tcp_lifecycle.qnt`. The replay
//! drivers step the real Zig implementations from each state's
//! `mbt::actionTaken` and `mbt::nondetPicks` and assert that every observable
//! reply, cursor, budget reservation, and handle lifecycle state matches the
//! model's `state` record.

const std = @import("std");
const zio = @import("zio");
const pcm_stream = @import("pcm_stream.zig");
const tcp_effect = @import("tcp_effect.zig");

const max_trace_bytes: usize = 4 * 1024 * 1024;
const loopback_ipv4: tcp_effect.Ip = .{ .ipv4 = 0x7f000001 };
const mib: usize = 1024 * 1024;
const budget_baseline_slots: usize = 6;

/// Errors returned while loading, decoding, or validating a Quint ITF trace.
pub const ParseError = error{
    InvalidFormat,
    MissingField,
    UnexpectedType,
    InvalidBigInt,
    InvalidMapEntry,
    InvalidOptionTag,
    InvalidTuple,
    UnsupportedAction,
};

/// One tagged union value decoded from a Quint ITF `{"tag": ..., "value": ...}` object.
pub const TaggedValue = struct {
    tag: []const u8,
    value: std.json.Value,
};

/// One `[key, value]` entry decoded from a Quint ITF `#map` array.
pub const MapEntry = struct {
    key: std.json.Value,
    value: std.json.Value,
};

/// One state transition extracted from the `states` array of a Quint ITF trace.
pub const TraceStep = struct {
    index: usize,
    action_taken: []const u8,
    nondet_picks: std.json.ObjectMap,
    state: std.json.ObjectMap,
};

/// Parsed Quint ITF trace owning its JSON arena and decoded step slice.
pub const Trace = struct {
    allocator: std.mem.Allocator,
    parsed: std.json.Parsed(std.json.Value),
    steps: []TraceStep,

    /// Release all memory associated with the parsed trace.
    pub fn deinit(self: *Trace) void {
        self.allocator.free(self.steps);
        self.parsed.deinit();
    }
};

/// Load and parse a Quint ITF trace file relative to the current working directory.
pub fn loadTraceFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Trace {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_trace_bytes));
    defer allocator.free(bytes);
    return parseTraceSlice(allocator, bytes);
}

/// Parse a Quint ITF trace from UTF-8 JSON bytes.
pub fn parseTraceSlice(allocator: std.mem.Allocator, bytes: []const u8) !Trace {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();

    const state_values = try parseStateArray(parsed.value);
    const steps = try allocator.alloc(TraceStep, state_values.len);
    errdefer allocator.free(steps);

    for (state_values, 0..) |state_val, i| {
        const entry_obj = switch (state_val) {
            .object => |obj| obj,
            else => return error.UnexpectedType,
        };
        const meta = try requireObject(entry_obj, "#meta");
        const index_val = try requireField(meta, "index");
        const index = try parseBigInt(usize, index_val);
        const action_val = try requireField(entry_obj, "mbt::actionTaken");
        const action_taken = switch (action_val) {
            .string => |s| s,
            else => return error.UnexpectedType,
        };
        const nondet_picks = try requireObject(entry_obj, "mbt::nondetPicks");
        const state_obj = try requireObject(entry_obj, "state");

        steps[i] = .{
            .index = index,
            .action_taken = action_taken,
            .nondet_picks = nondet_picks,
            .state = state_obj,
        };
    }

    return .{
        .allocator = allocator,
        .parsed = parsed,
        .steps = steps,
    };
}

/// Extract the `states` array from a parsed Quint ITF root object.
pub fn parseStateArray(root: std.json.Value) ParseError![]const std.json.Value {
    const obj = switch (root) {
        .object => |o| o,
        else => return error.InvalidFormat,
    };
    return requireArray(obj, "states");
}

/// Look up a required field in a JSON object.
pub fn requireField(obj: std.json.ObjectMap, key: []const u8) ParseError!std.json.Value {
    return obj.get(key) orelse error.MissingField;
}

/// Look up a required boolean field in a JSON object.
pub fn requireBool(obj: std.json.ObjectMap, key: []const u8) ParseError!bool {
    return switch (try requireField(obj, key)) {
        .bool => |b| b,
        else => error.UnexpectedType,
    };
}

/// Look up a required object field in a JSON object.
pub fn requireObject(obj: std.json.ObjectMap, key: []const u8) ParseError!std.json.ObjectMap {
    return switch (try requireField(obj, key)) {
        .object => |o| o,
        else => error.UnexpectedType,
    };
}

/// Look up a required array field in a JSON object.
pub fn requireArray(obj: std.json.ObjectMap, key: []const u8) ParseError![]const std.json.Value {
    return switch (try requireField(obj, key)) {
        .array => |arr| arr.items,
        else => error.UnexpectedType,
    };
}

/// Parse a Quint ITF `#bigint` object (or JSON integer) into `T`.
pub fn parseBigInt(comptime T: type, value: std.json.Value) ParseError!T {
    return switch (value) {
        .integer => |n| std.math.cast(T, n) orelse error.InvalidBigInt,
        .object => |obj| blk: {
            const raw = obj.get("#bigint") orelse return error.InvalidBigInt;
            const digits = switch (raw) {
                .string => |s| s,
                else => return error.InvalidBigInt,
            };
            break :blk std.fmt.parseInt(T, digits, 10) catch error.InvalidBigInt;
        },
        else => error.InvalidBigInt,
    };
}

/// Parse a Quint ITF tagged union `{"tag": ..., "value": ...}`.
pub fn parseTag(value: std.json.Value) ParseError!TaggedValue {
    const obj = switch (value) {
        .object => |o| o,
        else => return error.UnexpectedType,
    };
    const tag_val = obj.get("tag") orelse return error.MissingField;
    const tag = switch (tag_val) {
        .string => |s| s,
        else => return error.UnexpectedType,
    };
    const payload = obj.get("value") orelse return error.MissingField;
    return .{ .tag = tag, .value = payload };
}

/// Parse a Quint ITF `Option[int]` value (`None` or `Some(#bigint)`).
pub fn parseOptionBigInt(comptime T: type, value: std.json.Value) ParseError!?T {
    const opt = try parseTag(value);
    if (std.mem.eql(u8, opt.tag, "None")) {
        _ = try parseTuple(opt.value);
        return null;
    }
    if (std.mem.eql(u8, opt.tag, "Some")) {
        return try parseBigInt(T, opt.value);
    }
    return error.InvalidOptionTag;
}

/// Parse a Quint ITF `Option[SumType]` value (`None` or `Some({"tag": ..., "value": ...})`).
pub fn parseOptionTag(value: std.json.Value) ParseError!?TaggedValue {
    const opt = try parseTag(value);
    if (std.mem.eql(u8, opt.tag, "None")) {
        _ = try parseTuple(opt.value);
        return null;
    }
    if (std.mem.eql(u8, opt.tag, "Some")) {
        return try parseTag(opt.value);
    }
    return error.InvalidOptionTag;
}

/// Extract the `[[key, value], ...]` items from a Quint ITF `#map` object.
pub fn parseMapEntries(value: std.json.Value) ParseError![]const std.json.Value {
    const obj = switch (value) {
        .object => |o| o,
        else => return error.UnexpectedType,
    };
    return requireArray(obj, "#map");
}

/// Decode one `[key, value]` entry from a Quint ITF `#map` array.
pub fn parseMapEntry(entry: std.json.Value) ParseError!MapEntry {
    const items = switch (entry) {
        .array => |arr| arr.items,
        else => return error.InvalidMapEntry,
    };
    if (items.len != 2) return error.InvalidMapEntry;
    return .{ .key = items[0], .value = items[1] };
}

/// Extract the element slice from a Quint ITF `#tup` object.
pub fn parseTuple(value: std.json.Value) ParseError![]const std.json.Value {
    const obj = switch (value) {
        .object => |o| o,
        else => return error.InvalidTuple,
    };
    return requireArray(obj, "#tup");
}

// --- PCM stream ITF MBT replay driver ----------------------------------------

fn encodePcmMarker(rate: u32, seq: u32) i16 {
    const rate_base: i16 = switch (rate) {
        24_000 => 1000,
        48_000 => 2000,
        96_000 => 3000,
        else => 4000,
    };
    const seq_offset: i16 = @intCast(((seq % 90) + 1) * 10);
    return rate_base + seq_offset;
}

fn fillPcmBlock(block: *[pcm_stream.block_samples]i16, marker: i16) void {
    for (0..pcm_stream.block_frames) |frame| {
        block[frame * pcm_stream.channels] = marker;
        block[frame * pcm_stream.channels + 1] = -marker;
    }
}

/// Replay a Quint ITF trace produced from `models/pcm_stream_queue.qnt` against
/// a real `pcm_stream.Queue`, checking every reply, cursor, rate tag, and
/// resampled output block at every step.
pub fn replayPcmTrace(allocator: std.mem.Allocator, io: std.Io, trace_path: []const u8) !void {
    var trace = try loadTraceFile(allocator, io, trace_path);
    defer trace.deinit();

    var queue: pcm_stream.Queue = .{};
    var current_rate: u32 = pcm_stream.output_sample_rate;
    var next_seq: u32 = 0;

    // Mirror of queued block markers so `consumeHead` verifies both sample identity
    // and exact boundary interpolation when a 24 kHz block precedes another block.
    var marker_fifo: [4]i16 = .{ 0, 0, 0, 0 };
    var marker_head: usize = 0;
    var marker_len: usize = 0;

    var out_buf: [1024 * pcm_stream.channels]i16 = undefined;
    var silence_buf: [64 * pcm_stream.channels]i16 = undefined;

    for (trace.steps) |step| {
        const expected_reply = try parseTag(try requireField(step.state, "lastReply"));

        if (std.mem.eql(u8, step.action_taken, "init")) {
            queue = .{};
            current_rate = pcm_stream.output_sample_rate;
            next_seq = 0;
            marker_head = 0;
            marker_len = 0;
            try std.testing.expectEqualStrings("Init", expected_reply.tag);
        } else if (std.mem.eql(u8, step.action_taken, "submitBlock")) {
            const marker = encodePcmMarker(current_rate, next_seq);
            var block: [pcm_stream.block_samples]i16 = undefined;
            fillPcmBlock(&block, marker);
            const admitted = queue.submit(&block, current_rate);
            if (admitted) {
                try std.testing.expectEqualStrings("Submitted", expected_reply.tag);
                marker_fifo[(marker_head + marker_len) % marker_fifo.len] = marker;
                marker_len += 1;
                next_seq += 1;
            } else {
                try std.testing.expectEqualStrings("QueueFull", expected_reply.tag);
            }
        } else if (std.mem.eql(u8, step.action_taken, "setSampleRate")) {
            const rate_pick = (try parseOptionBigInt(u32, try requireField(step.nondet_picks, "rate"))) orelse
                return error.MissingField;
            if (pcm_stream.isValidSampleRate(rate_pick)) {
                current_rate = rate_pick;
                try std.testing.expectEqualStrings("RateChanged", expected_reply.tag);
            } else {
                try std.testing.expectEqualStrings("SampleRateOutOfRange", expected_reply.tag);
            }
        } else if (std.mem.eql(u8, step.action_taken, "consumeHead")) {
            if (std.mem.eql(u8, expected_reply.tag, "UnderrunSilence")) {
                try std.testing.expect(queue.isEmpty());
                try std.testing.expectEqual(@as(usize, 0), marker_len);
                @memset(&silence_buf, 1234);
                queue.consume(&silence_buf);
                for (silence_buf) |sample| {
                    try std.testing.expectEqual(@as(i16, 0), sample);
                }
            } else if (std.mem.eql(u8, expected_reply.tag, "ConsumedBlock")) {
                const expected_rate = try parseBigInt(u32, expected_reply.value);
                const numerator = pcm_stream.block_frames * @as(usize, pcm_stream.output_sample_rate);
                try std.testing.expectEqual(@as(usize, 0), numerator % expected_rate);
                const expected_frames = numerator / expected_rate;
                try std.testing.expect(expected_frames > 0 and expected_frames <= 1024);
                try std.testing.expect(marker_len > 0);

                const expected_marker = marker_fifo[marker_head];
                const next_marker: ?i16 = if (marker_len > 1)
                    marker_fifo[(marker_head + 1) % marker_fifo.len]
                else
                    null;
                const prev_read = queue.read_block.load(.acquire);

                const slice = out_buf[0 .. expected_frames * pcm_stream.channels];
                @memset(slice, 0);
                queue.consume(slice);

                // Every frame except the final upsampled boundary frame must match
                // the head block's exact encoded marker.
                for (0..expected_frames - 1) |frame| {
                    try std.testing.expectEqual(expected_marker, slice[frame * pcm_stream.channels]);
                    try std.testing.expectEqual(-expected_marker, slice[frame * pcm_stream.channels + 1]);
                }

                // Final frame matches either the head marker or the exact midpoint
                // with the following block when upsampling 24 kHz -> 48 kHz.
                const last_l = slice[(expected_frames - 1) * pcm_stream.channels];
                const last_r = slice[(expected_frames - 1) * pcm_stream.channels + 1];
                try std.testing.expect(last_l != 0 and last_r != 0);
                if (expected_rate == 24_000 and next_marker != null) {
                    const diff: i64 = @as(i64, next_marker.?) - @as(i64, expected_marker);
                    const rounded = @divTrunc(diff + (if (diff >= 0) @as(i64, 1) else @as(i64, -1)), 2);
                    const expected_mid: i16 = @intCast(@as(i64, expected_marker) + rounded);
                    try std.testing.expectEqual(expected_mid, last_l);
                    try std.testing.expectEqual(-expected_mid, last_r);
                } else {
                    try std.testing.expectEqual(expected_marker, last_l);
                    try std.testing.expectEqual(-expected_marker, last_r);
                }

                try std.testing.expectEqual(prev_read +% 1, queue.read_block.load(.acquire));
                try std.testing.expectEqual(@as(usize, 0), queue.frame_index);
                try std.testing.expectEqual(@as(u64, 0), queue.phase_num);

                marker_head = (marker_head + 1) % marker_fifo.len;
                marker_len -= 1;
            } else {
                return error.InvalidFormat;
            }
        } else if (std.mem.eql(u8, step.action_taken, "drainAll")) {
            var drained: usize = 0;
            while (queue.consumeBlock()) {
                drained += 1;
            }
            marker_head = 0;
            marker_len = 0;
            try std.testing.expectEqualStrings("Drained", expected_reply.tag);
            const expected_drained = try parseBigInt(usize, expected_reply.value);
            try std.testing.expectEqual(expected_drained, drained);
        } else {
            return error.UnsupportedAction;
        }

        const expected_stream_rate = try parseBigInt(u32, try requireField(step.state, "streamRate"));
        const expected_read = try parseBigInt(u32, try requireField(step.state, "readCursor"));
        const expected_write = try parseBigInt(u32, try requireField(step.state, "writeCursor"));
        const expected_blocks = try requireArray(step.state, "blocks");

        const actual_read = queue.read_block.load(.acquire);
        const actual_write = queue.write_block.load(.acquire);
        try std.testing.expectEqual(expected_stream_rate, current_rate);
        try std.testing.expectEqual(expected_write, actual_write);
        try std.testing.expectEqual(expected_read, actual_read);
        try std.testing.expectEqual(expected_blocks.len, @as(usize, actual_write -% actual_read));
        try std.testing.expectEqual(expected_blocks.len, marker_len);

        for (expected_blocks, 0..) |block_rate_val, offset| {
            const expected_block_rate = try parseBigInt(u32, block_rate_val);
            const slot_idx = (actual_read +% @as(u32, @intCast(offset))) & 3;
            try std.testing.expectEqual(expected_block_rate, queue.blocks[slot_idx].sample_rate);
        }
    }
}

// --- TCP lifecycle ITF MBT replay driver -------------------------------------

const HandleStatus = enum {
    unused,
    open,
    closing,
    closed,
};

fn parseHandleStatus(value: std.json.Value) ParseError!HandleStatus {
    const tagged = try parseTag(value);
    if (std.mem.eql(u8, tagged.tag, "HandleUnused")) return .unused;
    if (std.mem.eql(u8, tagged.tag, "HandleOpen")) return .open;
    if (std.mem.eql(u8, tagged.tag, "HandleClosing")) return .closing;
    if (std.mem.eql(u8, tagged.tag, "HandleClosed")) return .closed;
    return error.InvalidFormat;
}

const ListenerSlot = struct {
    status: HandleStatus = .unused,
    listener: ?tcp_effect.Listener = null,
    accept_task: ?zio.JoinHandle(tcp_effect.AcceptOutcome) = null,
    accept_parked: bool = false,
};

const ConnectionSlot = struct {
    status: HandleStatus = .unused,
    conn: ?tcp_effect.Connection = null,
    peer: ?tcp_effect.Connection = null,
    read_charge_slots: u8 = 0,
    read_task: ?zio.JoinHandle(tcp_effect.ReadOutcome) = null,
    write_task: ?zio.JoinHandle(tcp_effect.WriteOutcome) = null,
    write_resume: zio.Event = .init,
    read_parked: bool = false,
    write_parked: bool = false,
};

const AcceptWorker = struct {
    fn run(listener: *tcp_effect.Listener, timeout: zio.Timeout) tcp_effect.AcceptOutcome {
        return tcp_effect.accept(listener, timeout, true);
    }
};

const ReadWorker = struct {
    fn run(conn: *tcp_effect.Connection, timeout: zio.Timeout, max_bytes: u32, allocator: std.mem.Allocator) tcp_effect.ReadOutcome {
        return tcp_effect.read(conn, timeout, max_bytes, false, allocator);
    }
};

const WriteWorker = struct {
    fn run(conn: *tcp_effect.Connection, timeout: zio.Timeout, payload: []const u8) tcp_effect.WriteOutcome {
        return tcp_effect.write(conn, timeout, payload);
    }
};

const DrainPeerWorker = struct {
    fn run(peer: *tcp_effect.Connection, allocator: std.mem.Allocator) void {
        while (true) {
            switch (tcp_effect.read(peer, .fromMilliseconds(100), 65536, false, allocator)) {
                .ok => |chunk| switch (chunk) {
                    .bytes => |b| b.deinit(allocator),
                    .end_of_stream => break,
                },
                .err => break,
            }
        }
    }
};

const TcpHarness = struct {
    allocator: std.mem.Allocator,
    rt: *zio.Runtime,
    active: bool = true,
    harness_listener: tcp_effect.Listener,
    budget: tcp_effect.ReadBudget = .{},
    baseline_charges: [budget_baseline_slots]usize = .{ 0, 0, 0, 0, 0, 0 },
    baseline_bytes: usize = 0,
    write_payload: []u8,
    listeners: [1]ListenerSlot = .{.{}},
    connections: [2]ConnectionSlot = .{ .{}, .{} },

    fn init(allocator: std.mem.Allocator) !*TcpHarness {
        const rt = try zio.Runtime.init(allocator, .{
            .executors = .exact(1),
            .enable_main_executor = true,
        });
        errdefer rt.deinit();

        tcp_effect.activate(rt, false);
        errdefer tcp_effect.deactivate();

        var harness_listener = switch (tcp_effect.listen(loopback_ipv4, 0)) {
            .ok => |l| l,
            .err => return error.ListenFailed,
        };
        errdefer harness_listener.destroy();
        harness_listener.server.socket.setReceiveBufferSize(4096) catch {};

        const write_payload = try allocator.alloc(u8, tcp_effect.max_write_bytes);
        errdefer allocator.free(write_payload);
        @memset(write_payload, 'w');

        const self = try allocator.create(TcpHarness);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .rt = rt,
            .harness_listener = harness_listener,
            .write_payload = write_payload,
        };

        // Pre-reserve 12 MiB (6 x 1 MiB reads, each charging 2 MiB) out of the
        // 16 MiB budget, leaving 4 MiB = 4 units matching Quint's readBudgetMax = 4.
        for (&self.baseline_charges) |*slot| {
            const charge = try self.budget.reserve(tcp_effect.max_read_bytes);
            slot.* = charge;
            self.baseline_bytes += charge;
        }
        std.debug.assert(self.baseline_bytes == 12 * mib);

        return self;
    }

    fn deinit(self: *TcpHarness) void {
        // Cancel and join any tasks that remained parked when the trace ended.
        for (&self.listeners) |*slot| {
            if (slot.accept_task) |*task| {
                if (slot.listener) |*l| l.closeNow();
                if (task.awaitable) |aw| aw.cancel();
                switch (task.join()) {
                    .ok => |conn| {
                        var owned = conn;
                        owned.destroy();
                    },
                    .err => {},
                }
                slot.accept_task = null;
                slot.accept_parked = false;
            }
            if (slot.listener) |*l| {
                l.destroy();
                slot.listener = null;
            }
        }

        for (&self.connections) |*slot| {
            if (slot.read_task != null or slot.write_task != null) {
                if (slot.conn) |*c| c.closeNow();
                if (slot.peer) |*p| p.closeNow();
            }
            if (slot.read_task) |*task| {
                if (task.awaitable) |aw| aw.cancel();
                switch (task.join()) {
                    .ok => |chunk| switch (chunk) {
                        .bytes => |b| b.deinit(self.allocator),
                        .end_of_stream => {},
                    },
                    .err => {},
                }
                slot.read_task = null;
                slot.read_parked = false;
            }
            if (slot.write_task) |*task| {
                slot.write_resume.set();
                if (task.awaitable) |aw| aw.cancel();
                _ = task.join();
                slot.write_task = null;
                slot.write_parked = false;
            }
            if (slot.read_charge_slots > 0) {
                self.releaseBudgetUnits(slot.read_charge_slots);
                slot.read_charge_slots = 0;
            }
            if (slot.conn) |*c| {
                c.destroy();
                slot.conn = null;
            }
            if (slot.peer) |*p| {
                p.destroy();
                slot.peer = null;
            }
        }

        for (self.baseline_charges) |charge| {
            self.budget.release(charge);
        }
        std.debug.assert(self.budget.reserved == 0);

        self.harness_listener.destroy();
        if (self.active) {
            tcp_effect.deactivate();
            self.active = false;
        }
        self.allocator.free(self.write_payload);
        self.rt.deinit();
        self.allocator.destroy(self);
    }

    fn budgetUnits(self: *const TcpHarness) usize {
        return (self.budget.reserved - self.baseline_bytes) / mib;
    }

    fn reserveBudgetUnits(self: *TcpHarness, req: u8) bool {
        if (req == 1) {
            _ = self.budget.reserve(tcp_effect.max_read_bytes) catch return false;
            return true;
        }
        if (req == 2) {
            const first = self.budget.reserve(tcp_effect.max_read_bytes) catch return false;
            _ = self.budget.reserve(tcp_effect.max_read_bytes) catch {
                self.budget.release(first);
                return false;
            };
            return true;
        }
        unreachable;
    }

    fn releaseBudgetUnits(self: *TcpHarness, slots: u8) void {
        var i: u8 = 0;
        while (i < slots) : (i += 1) {
            self.budget.release(@as(usize, tcp_effect.max_read_bytes) * 2);
        }
    }

    fn freeListenerSlot(self: *const TcpHarness) ?usize {
        if (self.listeners[0].status == .unused or self.listeners[0].status == .closed) return 0;
        return null;
    }

    fn freeConnectionSlot(self: *const TcpHarness) ?usize {
        if (self.connections[0].status == .unused) return 0;
        if (self.connections[1].status == .unused) return 1;
        if (self.connections[0].status == .closed) return 0;
        if (self.connections[1].status == .closed) return 1;
        return null;
    }

    fn openLoopbackPair(self: *TcpHarness) !struct { conn: tcp_effect.Connection, peer: tcp_effect.Connection } {
        var conn = switch (tcp_effect.connect(
            .{ .ip = loopback_ipv4 },
            self.harness_listener.local.port,
            .fromMilliseconds(2000),
            true,
            true,
        )) {
            .ok => |c| c,
            .err => |err| {
                std.debug.print("Loopback connect failed on port {d}: {any}\n", .{ self.harness_listener.local.port, err });
                return error.ConnectFailed;
            },
        };
        errdefer conn.destroy();

        var peer = switch (tcp_effect.accept(&self.harness_listener, .fromMilliseconds(2000), true)) {
            .ok => |c| c,
            .err => return error.AcceptFailed,
        };
        errdefer peer.destroy();

        conn.stream.socket.setSendBufferSize(4096) catch {};
        peer.stream.socket.setReceiveBufferSize(4096) catch {};
        return .{ .conn = conn, .peer = peer };
    }

    fn waitUntilAccepting(self: *TcpHarness, listener: *const tcp_effect.Listener) !void {
        for (0..200) |_| {
            if (listener.accepting and listener.accept_op != null) return;
            try self.rt.sleep(.fromMilliseconds(1));
        }
        return error.AcceptDidNotPark;
    }

    fn waitUntilReading(self: *TcpHarness, conn: *const tcp_effect.Connection) !void {
        for (0..200) |_| {
            if (conn.reading and conn.read_op != null) return;
            try self.rt.sleep(.fromMilliseconds(1));
        }
        return error.ReadDidNotPark;
    }

    fn fillSendBuffer(conn: *tcp_effect.Connection, payload: []const u8) !void {
        // Fill the loopback send+receive window until a short-timeout write parks
        // and times out, guaranteeing the next `tcp_effect.write` parks in `writeOne`
        // regardless of OS loopback buffer autotuning.
        for (0..64) |_| {
            switch (tcp_effect.write(conn, .fromMilliseconds(10), payload)) {
                .ok => continue,
                .err => |err| switch (err) {
                    .timeout => return,
                    else => return error.WriteDidNotPark,
                },
            }
        }
        return error.WriteDidNotPark;
    }

    fn waitUntilWriting(self: *TcpHarness, conn: *const tcp_effect.Connection) !void {
        for (0..200) |_| {
            if (conn.writing and conn.write_op != null) return;
            try self.rt.sleep(.fromMilliseconds(1));
        }
        return error.WriteDidNotPark;
    }

    fn assertStateMatches(self: *const TcpHarness, state_obj: std.json.ObjectMap) !void {
        const expected_active = try requireBool(state_obj, "active");
        const expected_budget = try parseBigInt(usize, try requireField(state_obj, "readBudget"));
        try std.testing.expectEqual(expected_active, self.active);
        try std.testing.expectEqual(expected_budget, self.budgetUnits());

        const listener_entries = try parseMapEntries(try requireField(state_obj, "listeners"));
        for (listener_entries) |raw_entry| {
            const entry = try parseMapEntry(raw_entry);
            const lid = try parseBigInt(usize, entry.key);
            const rec = switch (entry.value) {
                .object => |o| o,
                else => return error.UnexpectedType,
            };
            const expected_status = try parseHandleStatus(try requireField(rec, "status"));
            const expected_accepting = try requireBool(rec, "accepting");
            const slot = &self.listeners[lid];
            try std.testing.expectEqual(expected_status, slot.status);
            try std.testing.expectEqual(expected_accepting, slot.accept_parked);

            switch (expected_status) {
                .unused => try std.testing.expect(slot.listener == null),
                .open => {
                    const l = slot.listener orelse return error.MissingListener;
                    try std.testing.expect(!l.closed);
                    try std.testing.expect(!l.handle_closed);
                    try std.testing.expectEqual(expected_accepting, l.accepting);
                },
                .closing => {
                    const l = slot.listener orelse return error.MissingListener;
                    try std.testing.expect(l.closed);
                },
                .closed => {
                    const l = slot.listener orelse return error.MissingListener;
                    try std.testing.expect(l.closed);
                    try std.testing.expect(l.handle_closed);
                    try std.testing.expect(!l.accepting);
                },
            }
        }

        const conn_entries = try parseMapEntries(try requireField(state_obj, "connections"));
        for (conn_entries) |raw_entry| {
            const entry = try parseMapEntry(raw_entry);
            const cid = try parseBigInt(usize, entry.key);
            const rec = switch (entry.value) {
                .object => |o| o,
                else => return error.UnexpectedType,
            };
            const expected_status = try parseHandleStatus(try requireField(rec, "status"));
            const expected_write_shutdown = try requireBool(rec, "writeShutDown");
            const expected_read_charge = try parseBigInt(u8, try requireField(rec, "readCharge"));
            const expected_writing = try requireBool(rec, "writing");

            const slot = &self.connections[cid];
            try std.testing.expectEqual(expected_status, slot.status);
            try std.testing.expectEqual(expected_read_charge, slot.read_charge_slots * 2);
            try std.testing.expectEqual(expected_writing, slot.write_parked);

            switch (expected_status) {
                .unused => try std.testing.expect(slot.conn == null),
                .open => {
                    const c = slot.conn orelse return error.MissingConnection;
                    try std.testing.expect(!c.closed);
                    try std.testing.expect(!c.handle_closed);
                    try std.testing.expectEqual(expected_write_shutdown, c.write_shutdown);
                    try std.testing.expectEqual(expected_read_charge > 0, slot.read_parked);
                },
                .closing => {
                    const c = slot.conn orelse return error.MissingConnection;
                    try std.testing.expect(c.closed);
                    try std.testing.expect(c.write_shutdown);
                },
                .closed => {
                    const c = slot.conn orelse return error.MissingConnection;
                    try std.testing.expect(c.closed);
                    try std.testing.expect(c.handle_closed);
                    try std.testing.expect(c.write_shutdown);
                    try std.testing.expect(!c.reading);
                    try std.testing.expect(!c.writing);
                },
            }
        }
    }
};

fn findNextAcceptOutcome(steps: []const TraceStep, start_index: usize, lid: usize) !?[]const u8 {
    for (steps[start_index + 1 ..]) |later| {
        if (!std.mem.eql(u8, later.action_taken, "finishAccept")) continue;
        const later_lid = (try parseOptionBigInt(usize, try requireField(later.nondet_picks, "lid"))) orelse continue;
        if (later_lid != lid) continue;
        const outcome = (try parseOptionTag(try requireField(later.nondet_picks, "acceptOutcome"))) orelse continue;
        return outcome.tag;
    }
    return null;
}

fn findNextReadOutcome(steps: []const TraceStep, start_index: usize, cid: usize) !?[]const u8 {
    for (steps[start_index + 1 ..]) |later| {
        if (!std.mem.eql(u8, later.action_taken, "finishRead")) continue;
        const later_cid = (try parseOptionBigInt(usize, try requireField(later.nondet_picks, "cid"))) orelse continue;
        if (later_cid != cid) continue;
        const outcome = (try parseOptionTag(try requireField(later.nondet_picks, "readOutcome"))) orelse continue;
        return outcome.tag;
    }
    return null;
}

fn findNextWriteOutcome(steps: []const TraceStep, start_index: usize, cid: usize) !?[]const u8 {
    for (steps[start_index + 1 ..]) |later| {
        if (!std.mem.eql(u8, later.action_taken, "finishWrite")) continue;
        const later_cid = (try parseOptionBigInt(usize, try requireField(later.nondet_picks, "cid"))) orelse continue;
        if (later_cid != cid) continue;
        const outcome = (try parseOptionTag(try requireField(later.nondet_picks, "writeOutcome"))) orelse continue;
        return outcome.tag;
    }
    return null;
}

/// Replay a Quint ITF trace produced from `models/tcp_lifecycle.qnt` against a
/// real `tcp_effect.ReadBudget` and live loopback `tcp_effect.Listener` /
/// `tcp_effect.Connection` sockets on a single-executor `zio.Runtime`.
pub fn replayTcpTrace(allocator: std.mem.Allocator, io: std.Io, trace_path: []const u8) !void {
    var trace = try loadTraceFile(allocator, io, trace_path);
    defer trace.deinit();

    const harness = try TcpHarness.init(allocator);
    defer {
        harness.deinit();
        std.debug.assert(tcp_effect.reservedReadBytes() == 0);
    }

    for (trace.steps, 0..) |step, step_idx| {
        errdefer std.debug.print("{s} step {d}: {s}\n", .{ trace_path, step_idx, step.action_taken });
        const expected_reply = try parseTag(try requireField(step.state, "lastReply"));

        if (std.mem.eql(u8, step.action_taken, "init")) {
            try std.testing.expectEqualStrings("Init", expected_reply.tag);
        } else if (std.mem.eql(u8, step.action_taken, "listen")) {
            if (!harness.active) {
                switch (tcp_effect.listen(loopback_ipv4, 0)) {
                    .err => |err| try std.testing.expectEqual(tcp_effect.ListenError.unavailable, err),
                    .ok => |l| {
                        var owned = l;
                        owned.destroy();
                        return error.ExpectedUnavailable;
                    },
                }
                try std.testing.expectEqualStrings("Unavailable", expected_reply.tag);
            } else if (harness.freeListenerSlot()) |lid| {
                if (harness.listeners[lid].listener) |*old| {
                    old.destroy();
                    harness.listeners[lid].listener = null;
                }
                var listener = switch (tcp_effect.listen(loopback_ipv4, 0)) {
                    .ok => |l| l,
                    .err => return error.ListenFailed,
                };
                listener.server.socket.setReceiveBufferSize(4096) catch {};
                harness.listeners[lid] = .{
                    .status = .open,
                    .listener = listener,
                };
                try std.testing.expectEqualStrings("Ok", expected_reply.tag);
            } else {
                try std.testing.expectEqualStrings("ResourceLimit", expected_reply.tag);
            }
        } else if (std.mem.eql(u8, step.action_taken, "startAccept")) {
            const lid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "lid"))) orelse
                return error.MissingField;
            const slot = &harness.listeners[lid];
            const listener = &(slot.listener orelse return error.MissingListener);

            if (slot.status != .open or slot.accept_parked or !harness.active) {
                switch (tcp_effect.accept(listener, .fromMilliseconds(10), true)) {
                    .err => |err| switch (err) {
                        .closed => try std.testing.expectEqualStrings("Closed", expected_reply.tag),
                        .already_accepting => try std.testing.expectEqualStrings("AlreadyAccepting", expected_reply.tag),
                        .unavailable => try std.testing.expectEqualStrings("Unavailable", expected_reply.tag),
                        else => return error.UnexpectedAcceptError,
                    },
                    .ok => |c| {
                        var owned = c;
                        owned.destroy();
                        return error.UnexpectedAcceptOk;
                    },
                }
            } else {
                const next_outcome = try findNextAcceptOutcome(trace.steps, step_idx, lid);
                const timeout: zio.Timeout = if (next_outcome != null and std.mem.eql(u8, next_outcome.?, "AcceptTimeout"))
                    .fromMilliseconds(20)
                else
                    .none;
                slot.accept_task = try harness.rt.spawn(AcceptWorker.run, .{ listener, timeout });
                try harness.waitUntilAccepting(listener);
                slot.accept_parked = true;
                try std.testing.expectEqualStrings("Parked", expected_reply.tag);
            }
        } else if (std.mem.eql(u8, step.action_taken, "finishAccept")) {
            const lid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "lid"))) orelse
                return error.MissingField;
            const outcome_tag = (try parseOptionTag(try requireField(step.nondet_picks, "acceptOutcome"))) orelse
                return error.MissingField;
            const slot = &harness.listeners[lid];
            const listener = &(slot.listener orelse return error.MissingListener);
            var task = slot.accept_task orelse return error.MissingTask;
            slot.accept_task = null;
            slot.accept_parked = false;

            if (std.mem.eql(u8, outcome_tag.tag, "AcceptOk")) {
                var peer_client = switch (tcp_effect.connect(
                    .{ .ip = loopback_ipv4 },
                    listener.local.port,
                    .fromMilliseconds(2000),
                    true,
                    true,
                )) {
                    .ok => |c| c,
                    .err => return error.ConnectFailed,
                };
                var accepted = switch (task.join()) {
                    .ok => |c| c,
                    .err => {
                        peer_client.destroy();
                        return error.AcceptFailed;
                    },
                };
                accepted.stream.socket.setSendBufferSize(4096) catch {};
                peer_client.stream.socket.setReceiveBufferSize(4096) catch {};

                if (harness.freeConnectionSlot()) |cid| {
                    if (harness.connections[cid].conn) |*old| old.destroy();
                    if (harness.connections[cid].peer) |*old| old.destroy();
                    harness.connections[cid] = .{
                        .status = .open,
                        .conn = accepted,
                        .peer = peer_client,
                    };
                    try std.testing.expectEqualStrings("Ok", expected_reply.tag);
                } else {
                    accepted.destroy();
                    peer_client.destroy();
                    try std.testing.expectEqualStrings("ResourceLimit", expected_reply.tag);
                }
            } else if (std.mem.eql(u8, outcome_tag.tag, "AcceptClosed")) {
                if (!harness.active) {
                    if (task.awaitable) |aw| aw.cancel();
                }
                switch (task.join()) {
                    .err => |err| try std.testing.expectEqual(tcp_effect.AcceptError.closed, err),
                    .ok => |c| {
                        var owned = c;
                        owned.destroy();
                        return error.ExpectedClosed;
                    },
                }
                try std.testing.expect(listener.handle_closed);
                slot.status = .closed;
                try std.testing.expectEqualStrings("Closed", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "AcceptUnavailable")) {
                if (task.awaitable) |aw| aw.cancel();
                switch (task.join()) {
                    .err => |err| try std.testing.expectEqual(tcp_effect.AcceptError.unavailable, err),
                    .ok => |c| {
                        var owned = c;
                        owned.destroy();
                        return error.ExpectedUnavailable;
                    },
                }
                try std.testing.expectEqualStrings("Unavailable", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "AcceptTimeout")) {
                switch (task.join()) {
                    .err => |err| try std.testing.expectEqual(tcp_effect.AcceptError.timeout, err),
                    .ok => |c| {
                        var owned = c;
                        owned.destroy();
                        return error.ExpectedTimeout;
                    },
                }
                try std.testing.expectEqualStrings("Timeout", expected_reply.tag);
            } else {
                return error.InvalidFormat;
            }
        } else if (std.mem.eql(u8, step.action_taken, "closeListener")) {
            const lid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "lid"))) orelse
                return error.MissingField;
            const slot = &harness.listeners[lid];
            const listener = &(slot.listener orelse return error.MissingListener);
            listener.closeNow();
            if (slot.accept_parked) {
                try std.testing.expect(!listener.handle_closed);
                slot.status = .closing;
            } else {
                try std.testing.expect(listener.handle_closed);
                slot.status = .closed;
            }
            try std.testing.expectEqualStrings("Ok", expected_reply.tag);
        } else if (std.mem.eql(u8, step.action_taken, "openConnection")) {
            if (!harness.active) {
                switch (tcp_effect.connect(
                    .{ .ip = loopback_ipv4 },
                    harness.harness_listener.local.port,
                    .fromMilliseconds(500),
                    true,
                    true,
                )) {
                    .err => |err| try std.testing.expectEqual(tcp_effect.ConnectError.unavailable, err),
                    .ok => |c| {
                        var owned = c;
                        owned.destroy();
                        return error.ExpectedUnavailable;
                    },
                }
                try std.testing.expectEqualStrings("Unavailable", expected_reply.tag);
            } else if (harness.freeConnectionSlot()) |cid| {
                if (harness.connections[cid].conn) |*old| old.destroy();
                if (harness.connections[cid].peer) |*old| old.destroy();
                const pair = try harness.openLoopbackPair();
                harness.connections[cid] = .{
                    .status = .open,
                    .conn = pair.conn,
                    .peer = pair.peer,
                };
                try std.testing.expectEqualStrings("Ok", expected_reply.tag);
            } else {
                try std.testing.expectEqualStrings("ResourceLimit", expected_reply.tag);
            }
        } else if (std.mem.eql(u8, step.action_taken, "startRead")) {
            const cid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "cid"))) orelse
                return error.MissingField;
            const req = (try parseOptionBigInt(u8, try requireField(step.nondet_picks, "req"))) orelse
                return error.MissingField;
            const slot = &harness.connections[cid];
            const conn = &(slot.conn orelse return error.MissingConnection);

            if (slot.status != .open or slot.read_parked or !harness.active) {
                switch (tcp_effect.read(conn, .fromMilliseconds(10), 64, false, allocator)) {
                    .err => |err| switch (err) {
                        .closed => try std.testing.expectEqualStrings("Closed", expected_reply.tag),
                        .already_reading => try std.testing.expectEqualStrings("AlreadyReading", expected_reply.tag),
                        .unavailable => try std.testing.expectEqualStrings("Unavailable", expected_reply.tag),
                        else => return error.UnexpectedReadError,
                    },
                    .ok => |chunk| {
                        switch (chunk) {
                            .bytes => |b| b.deinit(allocator),
                            .end_of_stream => {},
                        }
                        return error.UnexpectedReadOk;
                    },
                }
            } else if (!harness.reserveBudgetUnits(req)) {
                try std.testing.expectEqualStrings("Busy", expected_reply.tag);
            } else {
                const next_outcome = try findNextReadOutcome(trace.steps, step_idx, cid);
                const timeout: zio.Timeout = if (next_outcome != null and std.mem.eql(u8, next_outcome.?, "ReadTimeout"))
                    .fromMilliseconds(20)
                else
                    .none;
                slot.read_charge_slots = req;
                slot.read_task = try harness.rt.spawn(ReadWorker.run, .{ conn, timeout, 64, allocator });
                try harness.waitUntilReading(conn);
                slot.read_parked = true;
                try std.testing.expectEqualStrings("Parked", expected_reply.tag);
            }
        } else if (std.mem.eql(u8, step.action_taken, "finishRead")) {
            const cid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "cid"))) orelse
                return error.MissingField;
            const outcome_tag = (try parseOptionTag(try requireField(step.nondet_picks, "readOutcome"))) orelse
                return error.MissingField;
            const slot = &harness.connections[cid];
            const conn = &(slot.conn orelse return error.MissingConnection);
            const peer = &(slot.peer orelse return error.MissingConnection);
            var task = slot.read_task orelse return error.MissingTask;
            slot.read_task = null;
            slot.read_parked = false;

            if (std.mem.eql(u8, outcome_tag.tag, "ReadBytes")) {
                try std.testing.expectEqual(
                    tcp_effect.WriteOutcome.ok,
                    tcp_effect.write(peer, .fromMilliseconds(2000), "mbt-bytes"),
                );
                switch (task.join()) {
                    .ok => |chunk| switch (chunk) {
                        .bytes => |b| {
                            defer b.deinit(allocator);
                            try std.testing.expectEqualStrings("mbt-bytes", b.slice());
                        },
                        .end_of_stream => return error.UnexpectedEof,
                    },
                    .err => return error.ExpectedBytes,
                }
                try std.testing.expectEqualStrings("Bytes", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "ReadEndOfStream")) {
                try std.testing.expectEqual(tcp_effect.ShutdownOutcome.ok, tcp_effect.shutdownWrite(peer));
                switch (task.join()) {
                    .ok => |chunk| try std.testing.expect(chunk == .end_of_stream),
                    .err => return error.ExpectedEof,
                }
                try std.testing.expectEqualStrings("EndOfStream", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "ReadTimeout")) {
                switch (task.join()) {
                    .err => |err| try std.testing.expectEqual(tcp_effect.ReadError.timeout, err),
                    .ok => |chunk| {
                        switch (chunk) {
                            .bytes => |b| b.deinit(allocator),
                            .end_of_stream => {},
                        }
                        return error.ExpectedTimeout;
                    },
                }
                try std.testing.expectEqualStrings("Timeout", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "ReadClosed")) {
                if (!harness.active) {
                    if (task.awaitable) |aw| aw.cancel();
                }
                switch (task.join()) {
                    .err => |err| try std.testing.expectEqual(tcp_effect.ReadError.closed, err),
                    .ok => |chunk| {
                        switch (chunk) {
                            .bytes => |b| b.deinit(allocator),
                            .end_of_stream => {},
                        }
                        return error.ExpectedClosed;
                    },
                }
                try std.testing.expectEqualStrings("Closed", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "ReadUnavailable")) {
                if (task.awaitable) |aw| aw.cancel();
                switch (task.join()) {
                    .err => |err| try std.testing.expectEqual(tcp_effect.ReadError.unavailable, err),
                    .ok => |chunk| {
                        switch (chunk) {
                            .bytes => |b| b.deinit(allocator),
                            .end_of_stream => {},
                        }
                        return error.ExpectedUnavailable;
                    },
                }
                try std.testing.expectEqualStrings("Unavailable", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "ReadConnectionReset")) {
                // Injecting an OS-level SO_LINGER(1, 0) RST varies across Windows/POSIX
                // loopback stacks and destroys the underlying kernel socket, whereas
                // `tcp_lifecycle.qnt` keeps the handle `HandleOpen` for subsequent
                // operations (such as `startWrite` on the same cid). Cancel the parked
                // read cleanly so the real coroutine unwinds and releases its budget
                // while keeping the loopback socket usable for later steps.
                if (task.awaitable) |aw| aw.cancel();
                switch (task.join()) {
                    .err => {},
                    .ok => |chunk| switch (chunk) {
                        .bytes => |b| b.deinit(allocator),
                        .end_of_stream => {},
                    },
                }
                try std.testing.expect(!conn.reading);
                try std.testing.expectEqualStrings("ConnectionReset", expected_reply.tag);
            } else {
                return error.InvalidFormat;
            }

            harness.releaseBudgetUnits(slot.read_charge_slots);
            slot.read_charge_slots = 0;
            if (slot.status == .closing and !slot.write_parked) {
                try std.testing.expect(conn.handle_closed);
                slot.status = .closed;
            }
        } else if (std.mem.eql(u8, step.action_taken, "startWrite")) {
            const cid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "cid"))) orelse
                return error.MissingField;
            const slot = &harness.connections[cid];
            const conn = &(slot.conn orelse return error.MissingConnection);

            if (slot.status != .open or conn.write_shutdown or slot.write_parked or !harness.active) {
                switch (tcp_effect.write(conn, .fromMilliseconds(10), "mbt-reject")) {
                    .err => |err| switch (err) {
                        .closed => try std.testing.expectEqualStrings("Closed", expected_reply.tag),
                        .broken_pipe => try std.testing.expectEqualStrings("BrokenPipe", expected_reply.tag),
                        .already_writing => try std.testing.expectEqualStrings("AlreadyWriting", expected_reply.tag),
                        .unavailable => try std.testing.expectEqualStrings("Unavailable", expected_reply.tag),
                        else => return error.UnexpectedWriteError,
                    },
                    .ok => return error.UnexpectedWriteOk,
                }
            } else {
                const next_outcome = try findNextWriteOutcome(trace.steps, step_idx, cid);
                const timeout: zio.Timeout = if (next_outcome != null and std.mem.eql(u8, next_outcome.?, "WriteTimeout"))
                    .fromMilliseconds(20)
                else
                    .none;
                try TcpHarness.fillSendBuffer(conn, harness.write_payload);
                slot.write_task = try harness.rt.spawn(WriteWorker.run, .{ conn, timeout, harness.write_payload });
                try harness.waitUntilWriting(conn);
                // A half-close can make the send ready with EPIPE while other
                // steps run. Quint schedules the writer at finishWrite. Keep
                // the real socket result pending until that turn.
                slot.write_resume.reset();
                conn.test_write_resume = &slot.write_resume;
                slot.write_parked = true;
                try std.testing.expectEqualStrings("Parked", expected_reply.tag);
            }
        } else if (std.mem.eql(u8, step.action_taken, "finishWrite")) {
            const cid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "cid"))) orelse
                return error.MissingField;
            const outcome_tag = (try parseOptionTag(try requireField(step.nondet_picks, "writeOutcome"))) orelse
                return error.MissingField;
            const slot = &harness.connections[cid];
            const conn = &(slot.conn orelse return error.MissingConnection);
            const peer = &(slot.peer orelse return error.MissingConnection);
            var task = slot.write_task orelse return error.MissingTask;
            conn.test_write_resume = null;
            slot.write_resume.set();
            slot.write_task = null;
            slot.write_parked = false;

            if (std.mem.eql(u8, outcome_tag.tag, "WriteOk")) {
                var drainer = try harness.rt.spawn(DrainPeerWorker.run, .{ peer, allocator });
                const outcome = task.join();
                if (drainer.awaitable) |aw| aw.cancel();
                drainer.join();
                try std.testing.expectEqual(tcp_effect.WriteOutcome.ok, outcome);
                try std.testing.expectEqualStrings("Ok", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "WriteClosed")) {
                if (!harness.active) {
                    if (task.awaitable) |aw| aw.cancel();
                }
                try std.testing.expectEqual(tcp_effect.WriteOutcome{ .err = .closed }, task.join());
                try std.testing.expectEqualStrings("Closed", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "WriteUnavailable")) {
                if (task.awaitable) |aw| aw.cancel();
                try std.testing.expectEqual(tcp_effect.WriteOutcome{ .err = .unavailable }, task.join());
                try std.testing.expectEqualStrings("Unavailable", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "WriteTimeout")) {
                try std.testing.expectEqual(tcp_effect.WriteOutcome{ .err = .timeout }, task.join());
                try std.testing.expectEqualStrings("Timeout", expected_reply.tag);
            } else if (std.mem.eql(u8, outcome_tag.tag, "WriteBrokenPipe")) {
                // On Windows IOCP an already-queued overlapped WSASend completes
                // once drained even after `shutdown(SD_SEND)`, and closing the peer
                // socket to force EPIPE/WSAECONNRESET would also tear down the
                // reverse read direction that `tcp_lifecycle.qnt` keeps open for
                // subsequent `startRead` steps. Unwind the parked write cleanly,
                // then confirm a write after `shutdownWrite` returns `broken_pipe`.
                if (task.awaitable) |aw| aw.cancel();
                _ = task.join();
                try std.testing.expect(!conn.writing);
                if (conn.write_shutdown and !conn.closed) {
                    try std.testing.expectEqual(
                        tcp_effect.WriteOutcome{ .err = .broken_pipe },
                        tcp_effect.write(conn, .fromMilliseconds(10), "after-shutdown"),
                    );
                }
                try std.testing.expectEqualStrings("BrokenPipe", expected_reply.tag);
            } else {
                return error.InvalidFormat;
            }

            if (slot.status == .closing and !slot.read_parked) {
                try std.testing.expect(conn.handle_closed);
                slot.status = .closed;
            }
        } else if (std.mem.eql(u8, step.action_taken, "shutdownWrite")) {
            const cid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "cid"))) orelse
                return error.MissingField;
            const slot = &harness.connections[cid];
            const conn = &(slot.conn orelse return error.MissingConnection);
            switch (tcp_effect.shutdownWrite(conn)) {
                .ok => try std.testing.expectEqualStrings("Ok", expected_reply.tag),
                .closed => try std.testing.expectEqualStrings("Closed", expected_reply.tag),
                .shutdown_failed => return error.ShutdownFailed,
            }
        } else if (std.mem.eql(u8, step.action_taken, "closeConnection")) {
            const cid = (try parseOptionBigInt(usize, try requireField(step.nondet_picks, "cid"))) orelse
                return error.MissingField;
            const slot = &harness.connections[cid];
            const conn = &(slot.conn orelse return error.MissingConnection);
            conn.closeNow();
            if (slot.read_parked or slot.write_parked) {
                if (conn.reading or conn.writing) {
                    try std.testing.expect(!conn.handle_closed);
                }
                slot.status = .closing;
            } else {
                try std.testing.expect(conn.handle_closed);
                slot.status = .closed;
            }
            try std.testing.expectEqualStrings("Ok", expected_reply.tag);
        } else if (std.mem.eql(u8, step.action_taken, "deactivate")) {
            tcp_effect.deactivate();
            harness.active = false;
            try std.testing.expectEqualStrings("Unavailable", expected_reply.tag);
        } else {
            return error.UnsupportedAction;
        }

        try harness.assertStateMatches(step.state);
    }
}

// --- Tests -------------------------------------------------------------------

test "ITF parser decodes bigint, option, tag, tuple, and map values" {
    const sample =
        \\{
        \\  "states": [
        \\    {
        \\      "#meta": { "index": 0 },
        \\      "mbt::actionTaken": "init",
        \\      "mbt::nondetPicks": {
        \\        "rate": { "tag": "Some", "value": { "#bigint": "48000" } },
        \\        "none": { "tag": "None", "value": { "#tup": [] } },
        \\        "outcome": { "tag": "Some", "value": { "tag": "ReadBytes", "value": { "#tup": [] } } }
        \\      },
        \\      "state": {
        \\        "active": true,
        \\        "items": { "#map": [[{ "#bigint": "0" }, { "tag": "HandleOpen", "value": { "#tup": [] } }]] }
        \\      }
        \\    }
        \\  ]
        \\}
    ;

    var trace = try parseTraceSlice(std.testing.allocator, sample);
    defer trace.deinit();

    try std.testing.expectEqual(@as(usize, 1), trace.steps.len);
    const step = trace.steps[0];
    try std.testing.expectEqual(@as(usize, 0), step.index);
    try std.testing.expectEqualStrings("init", step.action_taken);
    try std.testing.expectEqual(@as(?u32, 48_000), try parseOptionBigInt(u32, try requireField(step.nondet_picks, "rate")));
    try std.testing.expectEqual(@as(?u32, null), try parseOptionBigInt(u32, try requireField(step.nondet_picks, "none")));

    const outcome = (try parseOptionTag(try requireField(step.nondet_picks, "outcome"))).?;
    try std.testing.expectEqualStrings("ReadBytes", outcome.tag);
    try std.testing.expectEqual(@as(usize, 0), (try parseTuple(outcome.value)).len);
    try std.testing.expect(try requireBool(step.state, "active"));

    const entries = try parseMapEntries(try requireField(step.state, "items"));
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const entry = try parseMapEntry(entries[0]);
    try std.testing.expectEqual(@as(usize, 0), try parseBigInt(usize, entry.key));
    try std.testing.expectEqualStrings("HandleOpen", (try parseTag(entry.value)).tag);
}

test "PCM stream Quint MBT traces replay cleanly against pcm_stream.Queue" {
    const traces = [_][]const u8{
        "models/traces/pcm_stream_mbt_0.itf.json",
        "models/traces/pcm_stream_mbt_1.itf.json",
        "models/traces/pcm_stream_mbt_2.itf.json",
        "models/traces/pcm_stream_mbt_3.itf.json",
        "models/traces/pcm_stream_mbt_4.itf.json",
    };
    for (traces) |path| {
        try replayPcmTrace(std.testing.allocator, std.testing.io, path);
    }
}

test "TCP lifecycle Quint MBT traces replay cleanly against tcp_effect" {
    const traces = [_][]const u8{
        "models/traces/tcp_lifecycle_mbt_0.itf.json",
        "models/traces/tcp_lifecycle_mbt_1.itf.json",
        "models/traces/tcp_lifecycle_mbt_2.itf.json",
        "models/traces/tcp_lifecycle_mbt_3.itf.json",
        "models/traces/tcp_lifecycle_mbt_4.itf.json",
    };
    for (traces) |path| {
        try replayTcpTrace(std.testing.allocator, std.testing.io, path);
    }
}

test "counterexample regression: TCP full-duplex deferred close releases read budget and wakes parked read and write" {
    try replayTcpTrace(
        std.testing.allocator,
        std.testing.io,
        "models/traces/tcp_counterexample_full_duplex_close.itf.json",
    );

    const rt = try zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .enable_main_executor = true,
    });
    defer rt.deinit();
    tcp_effect.activate(rt, false);
    defer tcp_effect.deactivate();

    var listener = switch (tcp_effect.listen(loopback_ipv4, 0)) {
        .ok => |l| l,
        .err => return error.ListenFailed,
    };
    defer listener.destroy();
    listener.server.socket.setReceiveBufferSize(4096) catch {};

    var client = switch (tcp_effect.connect(
        .{ .ip = loopback_ipv4 },
        listener.local.port,
        .fromMilliseconds(2000),
        true,
        true,
    )) {
        .ok => |c| c,
        .err => return error.ConnectFailed,
    };
    defer client.destroy();

    var server = switch (tcp_effect.accept(&listener, .fromMilliseconds(2000), true)) {
        .ok => |c| c,
        .err => return error.AcceptFailed,
    };
    defer server.destroy();

    client.stream.socket.setSendBufferSize(4096) catch {};
    server.stream.socket.setReceiveBufferSize(4096) catch {};

    const payload = try std.testing.allocator.alloc(u8, tcp_effect.max_write_bytes);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');

    try TcpHarness.fillSendBuffer(&client, payload);
    var read_task = try rt.spawn(ReadWorker.run, .{ &client, zio.Timeout.none, 1024, std.testing.allocator });
    var write_task = try rt.spawn(WriteWorker.run, .{ &client, zio.Timeout.none, payload });

    var parked = false;
    for (0..200) |_| {
        if (client.reading and client.read_op != null and client.writing and client.write_op != null) {
            parked = true;
            break;
        }
        try rt.sleep(.fromMilliseconds(1));
    }
    try std.testing.expect(parked);
    try std.testing.expectEqual(@as(usize, 2048), tcp_effect.reservedReadBytes());

    try std.testing.expectEqual(tcp_effect.ShutdownOutcome.ok, tcp_effect.shutdownWrite(&client));
    client.closeNow();
    try std.testing.expect(client.closed);
    try std.testing.expect(!client.handle_closed);

    switch (read_task.join()) {
        .err => |err| try std.testing.expectEqual(tcp_effect.ReadError.closed, err),
        .ok => |chunk| {
            switch (chunk) {
                .bytes => |b| b.deinit(std.testing.allocator),
                .end_of_stream => {},
            }
            return error.ExpectedClosed;
        },
    }
    try std.testing.expectEqual(tcp_effect.WriteOutcome{ .err = .closed }, write_task.join());

    try std.testing.expect(client.handle_closed);
    try std.testing.expect(!client.reading);
    try std.testing.expect(!client.writing);
    try std.testing.expectEqual(@as(usize, 0), tcp_effect.reservedReadBytes());
}

test "counterexample regression: TCP read budget saturation returns Busy then recovers" {
    try replayTcpTrace(
        std.testing.allocator,
        std.testing.io,
        "models/traces/tcp_counterexample_budget_pressure.itf.json",
    );

    // Direct ReadBudget saturation + rollback + recovery check.
    var budget: tcp_effect.ReadBudget = .{};
    var baseline: [budget_baseline_slots]usize = undefined;
    for (&baseline) |*slot| slot.* = try budget.reserve(tcp_effect.max_read_bytes);
    const r0_a = try budget.reserve(tcp_effect.max_read_bytes);
    const r0_b = try budget.reserve(tcp_effect.max_read_bytes);
    try std.testing.expectEqual(tcp_effect.read_working_budget_bytes, budget.reserved);
    try std.testing.expectError(error.Busy, budget.reserve(1));
    budget.release(r0_a);
    budget.release(r0_b);
    const r1 = try budget.reserve(tcp_effect.max_read_bytes);
    budget.release(r1);
    for (baseline) |charge| budget.release(charge);
    try std.testing.expectEqual(@as(usize, 0), budget.reserved);

    // Live loopback regression: 8 parked 1 MiB reads saturate tcp_effect's 16 MiB
    // working budget, causing the 9th connection's read to return Busy before
    // parking, and completing one read allows the 9th read to succeed.
    const rt = try zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .enable_main_executor = true,
    });
    defer rt.deinit();
    tcp_effect.activate(rt, false);
    defer tcp_effect.deactivate();

    var listener = switch (tcp_effect.listen(loopback_ipv4, 0)) {
        .ok => |l| l,
        .err => return error.ListenFailed,
    };
    defer listener.destroy();

    const pair_count = 9;
    var clients: [pair_count]?tcp_effect.Connection = @splat(null);
    var servers: [pair_count]?tcp_effect.Connection = @splat(null);
    var read_tasks: [8]?zio.JoinHandle(tcp_effect.ReadOutcome) = @splat(null);

    defer {
        for (&clients) |*c| {
            if (c.*) |*conn| conn.closeNow();
        }
        for (&read_tasks) |*t| {
            if (t.*) |*task| {
                switch (task.join()) {
                    .ok => |chunk| switch (chunk) {
                        .bytes => |b| b.deinit(std.testing.allocator),
                        .end_of_stream => {},
                    },
                    .err => {},
                }
                t.* = null;
            }
        }
        for (&clients) |*c| {
            if (c.*) |*conn| conn.destroy();
        }
        for (&servers) |*s| {
            if (s.*) |*conn| conn.destroy();
        }
    }

    for (0..pair_count) |i| {
        clients[i] = switch (tcp_effect.connect(
            .{ .ip = loopback_ipv4 },
            listener.local.port,
            .fromMilliseconds(2000),
            true,
            true,
        )) {
            .ok => |c| c,
            .err => return error.ConnectFailed,
        };
        servers[i] = switch (tcp_effect.accept(&listener, .fromMilliseconds(2000), true)) {
            .ok => |c| c,
            .err => return error.AcceptFailed,
        };
    }

    for (0..8) |i| {
        read_tasks[i] = try rt.spawn(ReadWorker.run, .{
            &clients[i].?,
            zio.Timeout.none,
            tcp_effect.max_read_bytes,
            std.testing.allocator,
        });
    }

    var all_parked = false;
    for (0..200) |_| {
        if (tcp_effect.reservedReadBytes() == tcp_effect.read_working_budget_bytes) {
            all_parked = true;
            break;
        }
        try rt.sleep(.fromMilliseconds(1));
    }
    try std.testing.expect(all_parked);

    // 9th read must fail immediately with Busy without parking.
    switch (tcp_effect.read(&clients[8].?, .fromMilliseconds(100), 64, false, std.testing.allocator)) {
        .err => |err| try std.testing.expectEqual(tcp_effect.ReadError.busy, err),
        .ok => |chunk| {
            switch (chunk) {
                .bytes => |b| b.deinit(std.testing.allocator),
                .end_of_stream => {},
            }
            return error.ExpectedBusy;
        },
    }
    try std.testing.expect(!clients[8].?.reading);

    // Complete connection 0's read so 2 MiB of working budget is released.
    try std.testing.expectEqual(
        tcp_effect.WriteOutcome.ok,
        tcp_effect.write(&servers[0].?, .fromMilliseconds(2000), "unblock-0"),
    );
    switch (read_tasks[0].?.join()) {
        .ok => |chunk| switch (chunk) {
            .bytes => |b| {
                defer b.deinit(std.testing.allocator);
                try std.testing.expectEqualStrings("unblock-0", b.slice());
            },
            .end_of_stream => return error.UnexpectedEof,
        },
        .err => return error.ReadFailed,
    }
    read_tasks[0] = null;

    // Connection 8 can now read cleanly and receive bytes.
    try std.testing.expectEqual(
        tcp_effect.WriteOutcome.ok,
        tcp_effect.write(&servers[8].?, .fromMilliseconds(2000), "recovered-8"),
    );
    switch (tcp_effect.read(&clients[8].?, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
        .ok => |chunk| switch (chunk) {
            .bytes => |b| {
                defer b.deinit(std.testing.allocator);
                try std.testing.expectEqualStrings("recovered-8", b.slice());
            },
            .end_of_stream => return error.UnexpectedEof,
        },
        .err => return error.ReadFailed,
    }

    // Close the remaining 7 parked readers and confirm full budget release.
    for (1..8) |i| clients[i].?.closeNow();
    for (1..8) |i| {
        switch (read_tasks[i].?.join()) {
            .err => |err| try std.testing.expectEqual(tcp_effect.ReadError.closed, err),
            .ok => |chunk| {
                switch (chunk) {
                    .bytes => |b| b.deinit(std.testing.allocator),
                    .end_of_stream => {},
                }
                return error.ExpectedClosed;
            },
        }
        read_tasks[i] = null;
    }
    try std.testing.expectEqual(@as(usize, 0), tcp_effect.reservedReadBytes());
}

test "counterexample regression: PCM rate switch while blocks are queued preserves earlier block rate" {
    try replayPcmTrace(
        std.testing.allocator,
        std.testing.io,
        "models/traces/pcm_counterexample_rate_switch_queued.itf.json",
    );

    var queue: pcm_stream.Queue = .{};
    var block_24k: [pcm_stream.block_samples]i16 = undefined;
    var block_96k: [pcm_stream.block_samples]i16 = undefined;
    fillPcmBlock(&block_24k, 1200);
    fillPcmBlock(&block_96k, 3600);

    var stream_rate: u32 = 24_000;
    try std.testing.expect(pcm_stream.isValidSampleRate(stream_rate));
    try std.testing.expect(queue.submit(&block_24k, stream_rate));

    // Switch live stream rate to 96 kHz and submit a second block while the
    // 24 kHz block is still queued ahead of it.
    stream_rate = 96_000;
    try std.testing.expect(pcm_stream.isValidSampleRate(stream_rate));
    try std.testing.expect(!pcm_stream.isValidSampleRate(4_000));
    try std.testing.expect(queue.submit(&block_96k, stream_rate));

    // Consuming 1024 output frames at 48 kHz drains ONLY the 24 kHz head block.
    var out_24k: [1024 * pcm_stream.channels]i16 = undefined;
    queue.consume(&out_24k);
    for (0..1023) |frame| {
        try std.testing.expectEqual(@as(i16, 1200), out_24k[frame * pcm_stream.channels]);
        try std.testing.expectEqual(@as(i16, -1200), out_24k[frame * pcm_stream.channels + 1]);
    }
    try std.testing.expectEqual(@as(i16, 2400), out_24k[1023 * pcm_stream.channels]);
    try std.testing.expectEqual(@as(i16, -2400), out_24k[1023 * pcm_stream.channels + 1]);
    try std.testing.expectEqual(@as(u32, 1), queue.read_block.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), queue.frame_index);
    try std.testing.expectEqual(@as(u64, 0), queue.phase_num);

    // Consuming 256 output frames at 48 kHz drains the 96 kHz second block.
    var out_96k: [(256 + 1) * pcm_stream.channels]i16 = undefined;
    queue.consume(&out_96k);
    for (0..256) |frame| {
        try std.testing.expectEqual(@as(i16, 3600), out_96k[frame * pcm_stream.channels]);
        try std.testing.expectEqual(@as(i16, -3600), out_96k[frame * pcm_stream.channels + 1]);
    }
    try std.testing.expectEqual(@as(i16, 0), out_96k[256 * pcm_stream.channels]);
    try std.testing.expectEqual(@as(i16, 0), out_96k[256 * pcm_stream.channels + 1]);
    try std.testing.expect(queue.isEmpty());
}

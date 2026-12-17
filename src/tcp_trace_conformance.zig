//! Runtime trace conformance checkers for RocRay's TCP subsystem and host
//! teardown sequence.
//!
//! `expectTcpConformance` verifies the observable projection of
//! `models/tcp_lifecycle.qnt` against a recorded `tcp_effect.ObserverEvent`
//! slice: listener and connection state machines, full-duplex operation with
//! single-reader / single-writer / single-accepter exclusion, deferred fd
//! close across active I/O, exact read working-budget conservation, and
//! post-deactivation withdrawal.
//!
//! `expectTeardownConformance` verifies the prerequisite DAG of
//! `models/host_teardown.qnt` for both windowed and headless hosts.

const std = @import("std");
const zio = @import("zio");
const tcp_effect = @import("tcp_effect.zig");

const max_tracked_handles: usize = 256;

const HandleKind = enum {
    listener,
    connection,
};

const LifecycleState = enum {
    open,
    close_requested,
    closed,
};

const TrackedHandle = struct {
    id: u64,
    kind: HandleKind,
    state: LifecycleState,
    accepting: bool = false,
    reading: bool = false,
    read_charge: usize = 0,
    writing: bool = false,
    write_shutdown: bool = false,
};

fn findHandle(handles: []TrackedHandle, id: u64) ?*TrackedHandle {
    for (handles) |*handle| {
        if (handle.id == id) return handle;
    }
    return null;
}

/// Specific invariant violations detected by `expectTcpConformance`.
pub const TcpConformanceError = error{
    ReadBudgetExceeded,
    ReadBudgetMismatch,
    ReadBudgetLeaked,
    OpenedAfterDeactivate,
    StartedAfterDeactivate,
    InvalidHandleId,
    DuplicateHandleId,
    UnknownHandle,
    HandleKindMismatch,
    InvalidStateTransition,
    TooManyTrackedHandles,
    ConcurrentAcceptNotExcluded,
    AcceptRejectedWithoutActiveAccept,
    AcceptClosedOnOpenListener,
    AcceptUnavailableBeforeDeactivate,
    AcceptEndedWithoutStart,
    AcceptSucceededAfterClose,
    ClosedWhileAcceptActive,
    ConcurrentReadNotExcluded,
    InvalidReadCharge,
    ReadRejectedWithoutActiveRead,
    ReadBusyWithoutReservation,
    ReadClosedOnOpenConnection,
    ReadUnavailableBeforeDeactivate,
    ReadEndedWithoutStart,
    ReadSucceededAfterClose,
    ClosedWhileReadActive,
    ConcurrentWriteNotExcluded,
    WriteAfterShutdown,
    WriteSizeExceeded,
    WriteRejectedWithoutActiveWrite,
    WriteBrokenPipeWithoutShutdown,
    WriteClosedOnOpenConnection,
    WriteUnavailableBeforeDeactivate,
    WriteEndedWithoutStart,
    WriteSucceededAfterClose,
    ClosedWhileWriteActive,
    ShutdownSucceededAfterClose,
    ShutdownClosedOnOpenConnection,
    UnfinishedOperationAtTraceEnd,
};

/// Verify that a recorded TCP observer trace conforms to the lifecycle,
/// concurrency, deferred-close, budget-conservation, and deactivation
/// invariants modeled in `models/tcp_lifecycle.qnt`.
pub fn expectTcpConformance(events: []const tcp_effect.ObserverEvent) TcpConformanceError!void {
    var handles: [max_tracked_handles]TrackedHandle = undefined;
    var handle_count: usize = 0;
    var expected_reserved: usize = 0;
    var deactivated = false;

    for (events) |event| {
        if (event.reserved_bytes > tcp_effect.read_working_budget_bytes) {
            return error.ReadBudgetExceeded;
        }

        switch (event.kind) {
            .listener_opened => {
                if (deactivated) return error.OpenedAfterDeactivate;
                if (event.handle_id == 0) return error.InvalidHandleId;
                if (findHandle(handles[0..handle_count], event.handle_id) != null) return error.DuplicateHandleId;
                if (handle_count >= handles.len) return error.TooManyTrackedHandles;
                handles[handle_count] = .{
                    .id = event.handle_id,
                    .kind = .listener,
                    .state = .open,
                };
                handle_count += 1;
            },
            .listener_close_requested => {
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .listener) return error.HandleKindMismatch;
                if (handle.state != .open) return error.InvalidStateTransition;
                handle.state = .close_requested;
            },
            .listener_closed => {
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .listener) return error.HandleKindMismatch;
                if (handle.state != .close_requested) return error.InvalidStateTransition;
                if (handle.accepting) return error.ClosedWhileAcceptActive;
                handle.state = .closed;
            },
            .connection_opened => {
                if (deactivated) return error.OpenedAfterDeactivate;
                if (event.handle_id == 0) return error.InvalidHandleId;
                if (findHandle(handles[0..handle_count], event.handle_id) != null) return error.DuplicateHandleId;
                if (handle_count >= handles.len) return error.TooManyTrackedHandles;
                handles[handle_count] = .{
                    .id = event.handle_id,
                    .kind = .connection,
                    .state = .open,
                };
                handle_count += 1;
            },
            .connection_shutdown_write => |outcome| {
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .connection) return error.HandleKindMismatch;
                switch (outcome) {
                    .ok => {
                        if (handle.state != .open) return error.ShutdownSucceededAfterClose;
                        handle.write_shutdown = true;
                    },
                    .closed => {
                        if (handle.state == .open) return error.ShutdownClosedOnOpenConnection;
                    },
                    .shutdown_failed => {
                        if (handle.state != .open) return error.InvalidStateTransition;
                    },
                }
            },
            .connection_close_requested => {
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .connection) return error.HandleKindMismatch;
                if (handle.state != .open) return error.InvalidStateTransition;
                handle.state = .close_requested;
                handle.write_shutdown = true;
            },
            .connection_closed => {
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .connection) return error.HandleKindMismatch;
                if (handle.state != .close_requested) return error.InvalidStateTransition;
                if (handle.reading) return error.ClosedWhileReadActive;
                if (handle.writing) return error.ClosedWhileWriteActive;
                handle.state = .closed;
            },
            .accept_started => {
                if (deactivated) return error.StartedAfterDeactivate;
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .listener) return error.HandleKindMismatch;
                if (handle.state != .open) return error.InvalidStateTransition;
                if (handle.accepting) return error.ConcurrentAcceptNotExcluded;
                handle.accepting = true;
            },
            .accept_ended => |outcome| {
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .listener) return error.HandleKindMismatch;
                switch (outcome) {
                    .already_accepting => {
                        if (!handle.accepting) return error.AcceptRejectedWithoutActiveAccept;
                    },
                    .closed => {
                        if (handle.state == .open) return error.AcceptClosedOnOpenListener;
                        if (handle.accepting) handle.accepting = false;
                    },
                    .unavailable => {
                        if (handle.accepting) {
                            handle.accepting = false;
                        } else if (!deactivated) {
                            return error.AcceptUnavailableBeforeDeactivate;
                        }
                    },
                    .ok => {
                        if (!handle.accepting) return error.AcceptEndedWithoutStart;
                        if (handle.state != .open) return error.AcceptSucceededAfterClose;
                        handle.accepting = false;
                    },
                    .accept_failed, .resource_limit, .timeout => {
                        if (!handle.accepting) return error.AcceptEndedWithoutStart;
                        handle.accepting = false;
                    },
                }
            },
            .read_started => |info| {
                if (deactivated) return error.StartedAfterDeactivate;
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .connection) return error.HandleKindMismatch;
                if (handle.state != .open) return error.InvalidStateTransition;
                if (handle.reading) return error.ConcurrentReadNotExcluded;
                if (info.max_bytes == 0 or info.max_bytes > tcp_effect.max_read_bytes) return error.InvalidReadCharge;
                if (info.charge != @as(usize, info.max_bytes) * 2) return error.InvalidReadCharge;
                if (info.charge > tcp_effect.read_working_budget_bytes - expected_reserved) {
                    return error.ReadBudgetExceeded;
                }
                handle.reading = true;
                handle.read_charge = info.charge;
                expected_reserved += info.charge;
            },
            .read_ended => |outcome| {
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .connection) return error.HandleKindMismatch;
                switch (outcome) {
                    .already_reading => {
                        if (!handle.reading) return error.ReadRejectedWithoutActiveRead;
                    },
                    .invalid_max_bytes, .limit_exceeds_max => {},
                    .busy => {
                        if (handle.reading) return error.ConcurrentReadNotExcluded;
                        if (expected_reserved == 0) return error.ReadBusyWithoutReservation;
                    },
                    .closed => {
                        if (handle.state == .open) return error.ReadClosedOnOpenConnection;
                        if (handle.reading) {
                            // A call rejected after `closeNow` while an active read is still parked
                            // leaves the reserved budget unchanged; the active read unwinding drops it.
                            if (event.reserved_bytes == expected_reserved - handle.read_charge) {
                                expected_reserved -= handle.read_charge;
                                handle.reading = false;
                                handle.read_charge = 0;
                            } else if (event.reserved_bytes != expected_reserved) {
                                return error.ReadBudgetMismatch;
                            }
                        }
                    },
                    .unavailable => {
                        if (handle.reading) {
                            expected_reserved -= handle.read_charge;
                            handle.reading = false;
                            handle.read_charge = 0;
                        } else if (!deactivated) {
                            return error.ReadUnavailableBeforeDeactivate;
                        }
                    },
                    .bytes, .end_of_stream => {
                        if (!handle.reading) return error.ReadEndedWithoutStart;
                        if (handle.state != .open) return error.ReadSucceededAfterClose;
                        expected_reserved -= handle.read_charge;
                        handle.reading = false;
                        handle.read_charge = 0;
                    },
                    .connection_reset, .read_failed, .timeout, .unexpected_eof => {
                        if (!handle.reading) return error.ReadEndedWithoutStart;
                        expected_reserved -= handle.read_charge;
                        handle.reading = false;
                        handle.read_charge = 0;
                    },
                }
            },
            .write_started => |info| {
                if (deactivated) return error.StartedAfterDeactivate;
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .connection) return error.HandleKindMismatch;
                if (handle.state != .open) return error.InvalidStateTransition;
                if (handle.write_shutdown) return error.WriteAfterShutdown;
                if (handle.writing) return error.ConcurrentWriteNotExcluded;
                if (info.len > tcp_effect.max_write_bytes) return error.WriteSizeExceeded;
                handle.writing = true;
            },
            .write_ended => |outcome| {
                const handle = findHandle(handles[0..handle_count], event.handle_id) orelse return error.UnknownHandle;
                if (handle.kind != .connection) return error.HandleKindMismatch;
                switch (outcome) {
                    .already_writing => {
                        if (!handle.writing) return error.WriteRejectedWithoutActiveWrite;
                    },
                    .too_large => {},
                    .broken_pipe => {
                        if (handle.writing) {
                            handle.writing = false;
                        } else if (!handle.write_shutdown) {
                            return error.WriteBrokenPipeWithoutShutdown;
                        }
                    },
                    .closed => {
                        if (handle.state == .open) return error.WriteClosedOnOpenConnection;
                        if (handle.writing) handle.writing = false;
                    },
                    .unavailable => {
                        if (handle.writing) {
                            handle.writing = false;
                        } else if (!deactivated) {
                            return error.WriteUnavailableBeforeDeactivate;
                        }
                    },
                    .ok => {
                        if (!handle.writing) return error.WriteEndedWithoutStart;
                        if (handle.state != .open) return error.WriteSucceededAfterClose;
                        handle.writing = false;
                    },
                    .connection_reset, .timeout, .write_failed => {
                        if (!handle.writing) return error.WriteEndedWithoutStart;
                        handle.writing = false;
                    },
                }
            },
            .deactivated => {
                if (event.handle_id != 0) return error.InvalidHandleId;
                deactivated = true;
            },
        }

        if (event.reserved_bytes != expected_reserved) {
            return error.ReadBudgetMismatch;
        }
    }

    if (expected_reserved != 0) return error.ReadBudgetLeaked;
    for (handles[0..handle_count]) |handle| {
        if (handle.accepting or handle.reading or handle.writing or handle.read_charge != 0) {
            return error.UnfinishedOperationAtTraceEnd;
        }
    }
}

/// Host execution mode governing which teardown stages apply.
pub const TeardownMode = enum {
    windowed,
    headless,
};

/// Ordered stages of host shutdown matching `models/host_teardown.qnt`.
pub const TeardownStage = enum {
    http_withdrawn,
    tcp_withdrawn,
    sqlite_interrupted,
    children_ended,
    tasks_joined,
    worker_reservations_released,
    capture_finalized,
    resources_released,
    pcm_drained,
    audio_closed,
    window_closed,
    config_released,
    retirement_drained,
    stdio_drained,
    observatory_closed,
};

/// Specific DAG violations detected by `expectTeardownConformance`.
pub const TeardownConformanceError = error{
    InapplicableTeardownStage,
    DuplicateTeardownStage,
    TeardownPrerequisiteNotMet,
    ObservatoryClosedBeforeComplete,
};

const StageSet = std.EnumSet(TeardownStage);

fn applicableTeardownStages(mode: TeardownMode) StageSet {
    var set: StageSet = .full;
    if (mode == .headless) {
        set.remove(.capture_finalized);
        set.remove(.pcm_drained);
        set.remove(.audio_closed);
        set.remove(.window_closed);
    }
    return set;
}

fn teardownPrerequisites(mode: TeardownMode, stage: TeardownStage) StageSet {
    return switch (stage) {
        .http_withdrawn, .tcp_withdrawn, .sqlite_interrupted, .children_ended => .empty,
        .tasks_joined => StageSet.initMany(&.{
            .http_withdrawn,
            .tcp_withdrawn,
            .sqlite_interrupted,
            .children_ended,
        }),
        .worker_reservations_released, .capture_finalized => StageSet.initOne(.tasks_joined),
        .resources_released => switch (mode) {
            .windowed => StageSet.initMany(&.{ .worker_reservations_released, .capture_finalized }),
            .headless => StageSet.initOne(.worker_reservations_released),
        },
        .pcm_drained => StageSet.initOne(.resources_released),
        .audio_closed => StageSet.initOne(.pcm_drained),
        .window_closed => StageSet.initOne(.audio_closed),
        .config_released => switch (mode) {
            .windowed => StageSet.initOne(.window_closed),
            .headless => StageSet.initOne(.resources_released),
        },
        .retirement_drained => StageSet.initOne(.config_released),
        .stdio_drained => StageSet.initOne(.retirement_drained),
        .observatory_closed => StageSet.initOne(.stdio_drained),
    };
}

/// Verify that a recorded host teardown stage sequence satisfies the
/// prerequisite DAG, applicability rules, uniqueness, and final-close
/// completeness invariants of `models/host_teardown.qnt`.
pub fn expectTeardownConformance(mode: TeardownMode, stages: []const TeardownStage) TeardownConformanceError!void {
    const applicable = applicableTeardownStages(mode);
    var done: StageSet = .empty;

    for (stages) |stage| {
        if (!applicable.contains(stage)) return error.InapplicableTeardownStage;
        if (done.contains(stage)) return error.DuplicateTeardownStage;
        if (!teardownPrerequisites(mode, stage).subsetOf(done)) return error.TeardownPrerequisiteNotMet;
        done.insert(stage);
        if (stage == .observatory_closed and !done.eql(applicable)) {
            return error.ObservatoryClosedBeforeComplete;
        }
    }
}

// --- Conformance tests -------------------------------------------------------

const TraceCapture = struct {
    events: [1024]tcp_effect.ObserverEvent = undefined,
    len: usize = 0,
    overflowed: bool = false,

    fn onEvent(context: *anyopaque, event: tcp_effect.ObserverEvent) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.len < self.events.len) {
            self.events[self.len] = event;
            self.len += 1;
        } else {
            self.overflowed = true;
        }
    }

    fn observer(self: *@This()) tcp_effect.Observer {
        return .{ .context = self, .on_event = onEvent };
    }

    fn slice(self: *const @This()) []const tcp_effect.ObserverEvent {
        return self.events[0..self.len];
    }
};

fn testRuntime() !*zio.Runtime {
    return zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .enable_main_executor = true,
    });
}

fn openLoopbackPair(listener: *tcp_effect.Listener) !struct { client: tcp_effect.Connection, server: tcp_effect.Connection } {
    var client = switch (tcp_effect.connect(
        .{ .ip = .{ .ipv4 = 0x7f000001 } },
        listener.local.port,
        .fromMilliseconds(2000),
        true,
        true,
    )) {
        .ok => |c| c,
        .err => return error.ConnectFailed,
    };
    errdefer client.destroy();

    const server = switch (tcp_effect.accept(listener, .fromMilliseconds(2000), true)) {
        .ok => |c| c,
        .err => return error.AcceptFailed,
    };
    return .{ .client = client, .server = server };
}

test "TCP trace conformance: full-duplex read+write and duplicate op exclusions" {
    const rt = try testRuntime();
    defer rt.deinit();

    var capture: TraceCapture = .{};
    tcp_effect.setObserver(capture.observer());
    defer tcp_effect.setObserver(null);

    tcp_effect.activate(rt, false);
    {
        defer tcp_effect.deactivate();

        var listener = switch (tcp_effect.listen(.{ .ipv4 = 0x7f000001 }, 0)) {
            .ok => |l| l,
            .err => return error.ListenFailed,
        };
        defer listener.destroy();

        var pair = try openLoopbackPair(&listener);
        defer pair.client.destroy();
        defer pair.server.destroy();

        const ReaderTask = struct {
            fn run(conn: *tcp_effect.Connection) !void {
                const chunk = switch (tcp_effect.read(conn, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
                    .ok => |c| c,
                    .err => return error.ReadFailed,
                };
                defer chunk.bytes.deinit(std.testing.allocator);
                try std.testing.expectEqualStrings("reply", chunk.bytes.slice());
            }
        };

        const AccepterTask = struct {
            fn run(l: *tcp_effect.Listener) void {
                _ = tcp_effect.accept(l, .fromMilliseconds(150), true);
            }
        };

        const WriterState = struct {
            conn: *tcp_effect.Connection,
            stop: bool = false,
            chunk: [256 * 1024]u8 = @splat('w'),

            fn run(self: *@This()) void {
                for (0..256) |_| {
                    if (self.stop) break;
                    switch (tcp_effect.write(self.conn, .fromMilliseconds(2000), &self.chunk)) {
                        .ok => {},
                        .err => break,
                    }
                }
            }
        };

        var writer_state = WriterState{ .conn = &pair.client };
        var reader_task = try rt.spawn(ReaderTask.run, .{&pair.client});
        var accept_task = try rt.spawn(AccepterTask.run, .{&listener});
        var writer_task = try rt.spawn(WriterState.run, .{&writer_state});

        // Wait until the reader, accepter, and writer are all parked concurrently.
        var saw_parked_write = false;
        for (0..200) |_| {
            try rt.sleep(.fromMilliseconds(5));
            if (pair.client.reading and listener.accepting and pair.client.writing) {
                saw_parked_write = true;
                break;
            }
        }
        try std.testing.expect(pair.client.reading);
        try std.testing.expect(listener.accepting);
        try std.testing.expect(saw_parked_write);

        // Concurrent duplicates must all be rejected without clearing the active ops.
        switch (tcp_effect.read(&pair.client, .fromMilliseconds(100), 64, false, std.testing.allocator)) {
            .err => |e| try std.testing.expectEqual(tcp_effect.ReadError.already_reading, e),
            .ok => return error.ExpectedAlreadyReading,
        }
        switch (tcp_effect.write(&pair.client, .fromMilliseconds(100), "dup")) {
            .err => |e| try std.testing.expectEqual(tcp_effect.WriteError.already_writing, e),
            .ok => return error.ExpectedAlreadyWriting,
        }
        switch (tcp_effect.accept(&listener, .fromMilliseconds(100), true)) {
            .err => |e| try std.testing.expectEqual(tcp_effect.AcceptError.already_accepting, e),
            .ok => return error.ExpectedAlreadyAccepting,
        }

        // Unblock the parked writer by draining from the server and stopping the loop,
        // and unblock the parked client reader by sending a reply.
        writer_state.stop = true;
        try std.testing.expectEqual(tcp_effect.WriteOutcome.ok, tcp_effect.write(&pair.server, .fromMilliseconds(2000), "reply"));

        while (pair.client.writing) {
            switch (tcp_effect.read(&pair.server, .fromMilliseconds(50), 256 * 1024, false, std.testing.allocator)) {
                .ok => |chunk| switch (chunk) {
                    .bytes => |b| b.deinit(std.testing.allocator),
                    .end_of_stream => break,
                },
                .err => break,
            }
        }

        try reader_task.join();
        writer_task.join();
        accept_task.join();
    }

    try std.testing.expect(!capture.overflowed);
    var saw_already_reading = false;
    var saw_already_writing = false;
    var saw_already_accepting = false;
    for (capture.slice()) |event| {
        switch (event.kind) {
            .read_ended => |t| if (t == .already_reading) {
                saw_already_reading = true;
            },
            .write_ended => |t| if (t == .already_writing) {
                saw_already_writing = true;
            },
            .accept_ended => |t| if (t == .already_accepting) {
                saw_already_accepting = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_already_reading);
    try std.testing.expect(saw_already_writing);
    try std.testing.expect(saw_already_accepting);
    try expectTcpConformance(capture.slice());
}

test "TCP trace conformance: shutdownWrite idempotency, BrokenPipe, and post-close Closed" {
    const rt = try testRuntime();
    defer rt.deinit();

    var capture: TraceCapture = .{};
    tcp_effect.setObserver(capture.observer());
    defer tcp_effect.setObserver(null);

    tcp_effect.activate(rt, false);
    {
        defer tcp_effect.deactivate();

        var listener = switch (tcp_effect.listen(.{ .ipv4 = 0x7f000001 }, 0)) {
            .ok => |l| l,
            .err => return error.ListenFailed,
        };
        defer listener.destroy();

        var pair = try openLoopbackPair(&listener);
        defer pair.client.destroy();
        defer pair.server.destroy();

        try std.testing.expectEqual(tcp_effect.WriteOutcome.ok, tcp_effect.write(&pair.client, .fromMilliseconds(2000), "hello"));
        try std.testing.expectEqual(tcp_effect.ShutdownOutcome.ok, tcp_effect.shutdownWrite(&pair.client));
        try std.testing.expectEqual(tcp_effect.ShutdownOutcome.ok, tcp_effect.shutdownWrite(&pair.client));
        try std.testing.expectEqual(tcp_effect.WriteOutcome{ .err = .broken_pipe }, tcp_effect.write(&pair.client, .fromMilliseconds(2000), "late"));

        const first = switch (tcp_effect.read(&pair.server, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
            .ok => |chunk| chunk,
            .err => return error.ReadFailed,
        };
        defer first.bytes.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("hello", first.bytes.slice());

        const eof = switch (tcp_effect.read(&pair.server, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
            .ok => |chunk| chunk,
            .err => return error.ReadFailed,
        };
        try std.testing.expect(eof == .end_of_stream);

        pair.client.closeNow();
        try std.testing.expectEqual(tcp_effect.ShutdownOutcome.closed, tcp_effect.shutdownWrite(&pair.client));
        try std.testing.expectEqual(tcp_effect.WriteOutcome{ .err = .closed }, tcp_effect.write(&pair.client, .fromMilliseconds(100), "after-close"));
    }

    try std.testing.expect(!capture.overflowed);
    try expectTcpConformance(capture.slice());
}

test "TCP trace conformance: closeNow defers fd close while parked in accept, read, and write" {
    const rt = try testRuntime();
    defer rt.deinit();

    var capture: TraceCapture = .{};
    tcp_effect.setObserver(capture.observer());
    defer tcp_effect.setObserver(null);

    var listener_id: u64 = 0;
    var client_id: u64 = 0;

    tcp_effect.activate(rt, false);
    {
        defer tcp_effect.deactivate();

        var listener = switch (tcp_effect.listen(.{ .ipv4 = 0x7f000001 }, 0)) {
            .ok => |l| l,
            .err => return error.ListenFailed,
        };
        defer listener.destroy();
        listener_id = listener.id;

        var pair = try openLoopbackPair(&listener);
        defer pair.client.destroy();
        defer pair.server.destroy();
        client_id = pair.client.id;

        const ParkedAccept = struct {
            fn run(l: *tcp_effect.Listener) !void {
                switch (tcp_effect.accept(l, .none, true)) {
                    .err => |e| try std.testing.expectEqual(tcp_effect.AcceptError.closed, e),
                    .ok => return error.ExpectedClosed,
                }
            }
        };

        const ParkedRead = struct {
            fn run(conn: *tcp_effect.Connection) !void {
                switch (tcp_effect.read(conn, .none, 64, false, std.testing.allocator)) {
                    .err => |e| try std.testing.expectEqual(tcp_effect.ReadError.closed, e),
                    .ok => return error.ExpectedClosed,
                }
            }
        };

        const ParkedWrite = struct {
            conn: *tcp_effect.Connection,
            chunk: [256 * 1024]u8 = @splat('x'),
            got_closed: bool = false,

            fn run(self: *@This()) void {
                for (0..256) |_| {
                    switch (tcp_effect.write(self.conn, .none, &self.chunk)) {
                        .ok => {},
                        .err => |e| {
                            self.got_closed = (e == .closed);
                            break;
                        },
                    }
                }
            }
        };

        var write_state = ParkedWrite{ .conn = &pair.client };
        var accept_task = try rt.spawn(ParkedAccept.run, .{&listener});
        var read_task = try rt.spawn(ParkedRead.run, .{&pair.client});
        var write_task = try rt.spawn(ParkedWrite.run, .{&write_state});

        // Wait until accept, read, and write are all simultaneously parked.
        for (0..200) |_| {
            try rt.sleep(.fromMilliseconds(5));
            if (listener.accepting and pair.client.reading and pair.client.writing) break;
        }
        try std.testing.expect(listener.accepting);
        try std.testing.expect(pair.client.reading);
        try std.testing.expect(pair.client.writing);

        listener.closeNow();
        pair.client.closeNow();

        // Neither handle may be closed until every parked op unwinds.
        try std.testing.expect(!listener.handle_closed);
        try std.testing.expect(!pair.client.handle_closed);

        try accept_task.join();
        try read_task.join();
        write_task.join();

        try std.testing.expect(write_state.got_closed);
        try std.testing.expect(listener.handle_closed);
        try std.testing.expect(pair.client.handle_closed);

        // Subsequent accept/read/write on closed handles must report closed without starting.
        switch (tcp_effect.accept(&listener, .fromMilliseconds(10), true)) {
            .err => |e| try std.testing.expectEqual(tcp_effect.AcceptError.closed, e),
            .ok => return error.ExpectedClosed,
        }
        switch (tcp_effect.read(&pair.client, .fromMilliseconds(10), 16, false, std.testing.allocator)) {
            .err => |e| try std.testing.expectEqual(tcp_effect.ReadError.closed, e),
            .ok => return error.ExpectedClosed,
        }
    }

    try std.testing.expect(!capture.overflowed);
    var listener_close_req_idx: ?usize = null;
    var listener_closed_idx: ?usize = null;
    var client_close_req_idx: ?usize = null;
    var client_closed_idx: ?usize = null;
    for (capture.slice(), 0..) |event, i| {
        if (event.handle_id == listener_id) {
            if (event.kind == .listener_close_requested) listener_close_req_idx = i;
            if (event.kind == .listener_closed) listener_closed_idx = i;
        }
        if (event.handle_id == client_id) {
            if (event.kind == .connection_close_requested) client_close_req_idx = i;
            if (event.kind == .connection_closed) client_closed_idx = i;
        }
    }
    try std.testing.expect(listener_close_req_idx.? + 1 < listener_closed_idx.?);
    try std.testing.expect(client_close_req_idx.? + 2 < client_closed_idx.?);
    try expectTcpConformance(capture.slice());
}

test "TCP trace conformance: read working-budget saturation Busy and recovery" {
    const rt = try testRuntime();
    defer rt.deinit();

    var capture: TraceCapture = .{};
    tcp_effect.setObserver(capture.observer());
    defer tcp_effect.setObserver(null);

    tcp_effect.activate(rt, false);
    {
        defer tcp_effect.deactivate();

        var listener = switch (tcp_effect.listen(.{ .ipv4 = 0x7f000001 }, 0)) {
            .ok => |l| l,
            .err => return error.ListenFailed,
        };
        defer listener.destroy();

        const max_slots = tcp_effect.read_working_budget_bytes / (@as(usize, tcp_effect.max_read_bytes) * 2);
        var clients: [max_slots + 1]tcp_effect.Connection = undefined;
        var servers: [max_slots + 1]tcp_effect.Connection = undefined;
        var opened: usize = 0;
        defer {
            for (0..opened) |i| {
                clients[i].destroy();
                servers[i].destroy();
            }
        }
        for (0..max_slots + 1) |i| {
            const pair = try openLoopbackPair(&listener);
            clients[i] = pair.client;
            servers[i] = pair.server;
            opened += 1;
        }

        const MaxReadTask = struct {
            fn run(conn: *tcp_effect.Connection) void {
                switch (tcp_effect.read(conn, .none, tcp_effect.max_read_bytes, false, std.testing.allocator)) {
                    .ok => |chunk| switch (chunk) {
                        .bytes => |b| b.deinit(std.testing.allocator),
                        .end_of_stream => {},
                    },
                    .err => {},
                }
            }
        };

        var tasks: [max_slots]zio.JoinHandle(void) = undefined;
        for (0..max_slots) |i| {
            tasks[i] = try rt.spawn(MaxReadTask.run, .{&servers[i]});
        }

        for (0..100) |_| {
            try rt.sleep(.fromMilliseconds(2));
            if (tcp_effect.reservedReadBytes() == tcp_effect.read_working_budget_bytes) break;
        }
        try std.testing.expectEqual(tcp_effect.read_working_budget_bytes, tcp_effect.reservedReadBytes());

        // Budget is saturated: one more read must return Busy without reserving.
        switch (tcp_effect.read(&servers[max_slots], .fromMilliseconds(100), 1, false, std.testing.allocator)) {
            .err => |e| try std.testing.expectEqual(tcp_effect.ReadError.busy, e),
            .ok => return error.ExpectedBusy,
        }

        // Complete slot 0 so 2 MiB is freed, then verify recovery on the extra connection.
        try std.testing.expectEqual(tcp_effect.WriteOutcome.ok, tcp_effect.write(&clients[0], .fromMilliseconds(2000), "go"));
        tasks[0].join();

        try std.testing.expectEqual(tcp_effect.WriteOutcome.ok, tcp_effect.write(&clients[max_slots], .fromMilliseconds(2000), "recovered"));
        const recovered = switch (tcp_effect.read(&servers[max_slots], .fromMilliseconds(2000), tcp_effect.max_read_bytes, false, std.testing.allocator)) {
            .ok => |chunk| chunk,
            .err => return error.ReadFailed,
        };
        defer recovered.bytes.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("recovered", recovered.bytes.slice());

        // Close remaining parked servers so every task unwinds cleanly.
        for (1..max_slots) |i| servers[i].closeNow();
        for (1..max_slots) |i| tasks[i].join();
    }

    try std.testing.expect(!capture.overflowed);
    var saw_full_budget = false;
    var saw_busy = false;
    for (capture.slice()) |event| {
        if (event.reserved_bytes == tcp_effect.read_working_budget_bytes) saw_full_budget = true;
        switch (event.kind) {
            .read_ended => |t| if (t == .busy) {
                saw_busy = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_full_budget);
    try std.testing.expect(saw_busy);
    try expectTcpConformance(capture.slice());
}

test "TCP trace conformance: deactivate rejects late ops and unwinds parked tasks cleanly" {
    const rt = try testRuntime();
    defer rt.deinit();

    var capture: TraceCapture = .{};
    tcp_effect.setObserver(capture.observer());
    defer tcp_effect.setObserver(null);

    tcp_effect.activate(rt, false);
    {
        var listener = switch (tcp_effect.listen(.{ .ipv4 = 0x7f000001 }, 0)) {
            .ok => |l| l,
            .err => return error.ListenFailed,
        };
        defer listener.destroy();

        var pair = try openLoopbackPair(&listener);
        defer pair.client.destroy();
        defer pair.server.destroy();

        const ParkedAccept = struct {
            fn run(l: *tcp_effect.Listener) !void {
                switch (tcp_effect.accept(l, .none, true)) {
                    .err => |e| try std.testing.expectEqual(tcp_effect.AcceptError.unavailable, e),
                    .ok => return error.ExpectedUnavailable,
                }
            }
        };
        const ParkedRead = struct {
            fn run(conn: *tcp_effect.Connection) !void {
                switch (tcp_effect.read(conn, .none, 64, false, std.testing.allocator)) {
                    .err => |e| try std.testing.expectEqual(tcp_effect.ReadError.unavailable, e),
                    .ok => return error.ExpectedUnavailable,
                }
            }
        };

        var accept_task = try rt.spawn(ParkedAccept.run, .{&listener});
        var read_task = try rt.spawn(ParkedRead.run, .{&pair.server});
        for (0..100) |_| {
            try rt.sleep(.fromMilliseconds(2));
            if (listener.accepting and pair.server.reading) break;
        }
        try std.testing.expect(listener.accepting);
        try std.testing.expect(pair.server.reading);

        tcp_effect.deactivate();

        // New operations after deactivation must return unavailable without starting.
        switch (tcp_effect.listen(.{ .ipv4 = 0x7f000001 }, 0)) {
            .err => |e| try std.testing.expectEqual(tcp_effect.ListenError.unavailable, e),
            .ok => return error.ExpectedUnavailable,
        }
        switch (tcp_effect.connect(.{ .ip = .{ .ipv4 = 0x7f000001 } }, listener.local.port, .fromMilliseconds(100), true, true)) {
            .err => |e| try std.testing.expectEqual(tcp_effect.ConnectError.unavailable, e),
            .ok => return error.ExpectedUnavailable,
        }
        switch (tcp_effect.read(&pair.client, .fromMilliseconds(100), 16, false, std.testing.allocator)) {
            .err => |e| try std.testing.expectEqual(tcp_effect.ReadError.unavailable, e),
            .ok => return error.ExpectedUnavailable,
        }
        switch (tcp_effect.write(&pair.client, .fromMilliseconds(100), "x")) {
            .err => |e| try std.testing.expectEqual(tcp_effect.WriteError.unavailable, e),
            .ok => return error.ExpectedUnavailable,
        }

        // Cancel the parked tasks as host shutdown does when joining tasks.
        accept_task.cancel();
        read_task.cancel();
    }

    try std.testing.expect(!capture.overflowed);
    try expectTcpConformance(capture.slice());
}

test "expectTcpConformance rejects leaked read budget" {
    const unreleased = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .{ .read_started = .{ .max_bytes = 64, .exact = false, .charge = 128 } } },
        // Bug: read ended without releasing its 128-byte budget charge.
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .{ .read_ended = .bytes } },
    };
    try std.testing.expectError(error.ReadBudgetMismatch, expectTcpConformance(&unreleased));

    const dangling_read = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .{ .read_started = .{ .max_bytes = 64, .exact = false, .charge = 128 } } },
    };
    try std.testing.expectError(error.ReadBudgetLeaked, expectTcpConformance(&dangling_read));
}

test "expectTcpConformance rejects a second concurrent reader, writer, or accepter" {
    const concurrent_readers = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .{ .read_started = .{ .max_bytes = 64, .exact = false, .charge = 128 } } },
        .{ .handle_id = 1, .reserved_bytes = 256, .kind = .{ .read_started = .{ .max_bytes = 64, .exact = false, .charge = 128 } } },
    };
    try std.testing.expectError(error.ConcurrentReadNotExcluded, expectTcpConformance(&concurrent_readers));

    const concurrent_writers = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .write_started = .{ .len = 4 } } },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .write_started = .{ .len = 4 } } },
    };
    try std.testing.expectError(error.ConcurrentWriteNotExcluded, expectTcpConformance(&concurrent_writers));

    const concurrent_accepters = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .listener_opened },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .accept_started },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .accept_started },
    };
    try std.testing.expectError(error.ConcurrentAcceptNotExcluded, expectTcpConformance(&concurrent_accepters));
}

test "expectTcpConformance rejects premature close while read, write, or accept is active" {
    const premature_read_close = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .{ .read_started = .{ .max_bytes = 64, .exact = false, .charge = 128 } } },
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .connection_close_requested },
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .connection_closed },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .read_ended = .closed } },
    };
    try std.testing.expectError(error.ClosedWhileReadActive, expectTcpConformance(&premature_read_close));

    const premature_write_close = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .write_started = .{ .len = 16 } } },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_close_requested },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_closed },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .write_ended = .closed } },
    };
    try std.testing.expectError(error.ClosedWhileWriteActive, expectTcpConformance(&premature_write_close));

    const premature_accept_close = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .listener_opened },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .accept_started },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .listener_close_requested },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .listener_closed },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .accept_ended = .closed } },
    };
    try std.testing.expectError(error.ClosedWhileAcceptActive, expectTcpConformance(&premature_accept_close));
}

test "expectTcpConformance rejects post-shutdown write, post-close success, and post-deactivate start" {
    const write_after_shutdown = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .connection_shutdown_write = .ok } },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .write_started = .{ .len = 4 } } },
    };
    try std.testing.expectError(error.WriteAfterShutdown, expectTcpConformance(&write_after_shutdown));

    const read_ok_after_close = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .{ .read_started = .{ .max_bytes = 64, .exact = false, .charge = 128 } } },
        .{ .handle_id = 1, .reserved_bytes = 128, .kind = .connection_close_requested },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .read_ended = .bytes } },
    };
    try std.testing.expectError(error.ReadSucceededAfterClose, expectTcpConformance(&read_ok_after_close));

    const shutdown_ok_after_close = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_opened },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .connection_close_requested },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .{ .connection_shutdown_write = .ok } },
    };
    try std.testing.expectError(error.ShutdownSucceededAfterClose, expectTcpConformance(&shutdown_ok_after_close));

    const open_after_deactivate = [_]tcp_effect.ObserverEvent{
        .{ .handle_id = 0, .reserved_bytes = 0, .kind = .deactivated },
        .{ .handle_id = 1, .reserved_bytes = 0, .kind = .listener_opened },
    };
    try std.testing.expectError(error.OpenedAfterDeactivate, expectTcpConformance(&open_after_deactivate));
}

test "expectTeardownConformance accepts valid windowed and headless sequences" {
    const windowed = [_]TeardownStage{
        .http_withdrawn,
        .tcp_withdrawn,
        .sqlite_interrupted,
        .children_ended,
        .tasks_joined,
        .worker_reservations_released,
        .capture_finalized,
        .resources_released,
        .pcm_drained,
        .audio_closed,
        .window_closed,
        .config_released,
        .retirement_drained,
        .stdio_drained,
        .observatory_closed,
    };
    try expectTeardownConformance(.windowed, &windowed);

    // Independent stages commute: tcp before http, capture before worker reservations.
    const windowed_commuted = [_]TeardownStage{
        .children_ended,
        .tcp_withdrawn,
        .sqlite_interrupted,
        .http_withdrawn,
        .tasks_joined,
        .capture_finalized,
        .worker_reservations_released,
        .resources_released,
        .pcm_drained,
        .audio_closed,
        .window_closed,
        .config_released,
        .retirement_drained,
        .stdio_drained,
        .observatory_closed,
    };
    try expectTeardownConformance(.windowed, &windowed_commuted);

    const headless = [_]TeardownStage{
        .http_withdrawn,
        .tcp_withdrawn,
        .sqlite_interrupted,
        .children_ended,
        .tasks_joined,
        .worker_reservations_released,
        .resources_released,
        .config_released,
        .retirement_drained,
        .stdio_drained,
        .observatory_closed,
    };
    try expectTeardownConformance(.headless, &headless);
}

test "expectTeardownConformance rejects DAG, applicability, and duplicate violations" {
    // Joining tasks before withdrawing TCP must fail.
    const join_before_tcp = [_]TeardownStage{
        .http_withdrawn,
        .sqlite_interrupted,
        .children_ended,
        .tasks_joined,
    };
    try std.testing.expectError(error.TeardownPrerequisiteNotMet, expectTeardownConformance(.windowed, &join_before_tcp));
    try std.testing.expectError(error.TeardownPrerequisiteNotMet, expectTeardownConformance(.headless, &join_before_tcp));

    // Closing audio before draining PCM must fail.
    const audio_before_pcm = [_]TeardownStage{
        .http_withdrawn,
        .tcp_withdrawn,
        .sqlite_interrupted,
        .children_ended,
        .tasks_joined,
        .worker_reservations_released,
        .capture_finalized,
        .resources_released,
        .audio_closed,
    };
    try std.testing.expectError(error.TeardownPrerequisiteNotMet, expectTeardownConformance(.windowed, &audio_before_pcm));

    // Windowed-only stage in headless mode must fail.
    const pcm_in_headless = [_]TeardownStage{
        .http_withdrawn,
        .tcp_withdrawn,
        .sqlite_interrupted,
        .children_ended,
        .tasks_joined,
        .worker_reservations_released,
        .resources_released,
        .pcm_drained,
    };
    try std.testing.expectError(error.InapplicableTeardownStage, expectTeardownConformance(.headless, &pcm_in_headless));

    // Duplicate stages must fail.
    const duplicate = [_]TeardownStage{
        .http_withdrawn,
        .tcp_withdrawn,
        .tcp_withdrawn,
    };
    try std.testing.expectError(error.DuplicateTeardownStage, expectTeardownConformance(.headless, &duplicate));
}

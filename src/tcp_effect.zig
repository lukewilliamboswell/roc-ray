//! The `Tcp` effects: cooperative stream listeners and connections on the app's
//! single frame-thread `zio` runtime.
//!
//! `host_native.zig` owns the phase guard, the listener and connection heaps,
//! permission checks, and the Roc entry points; this file owns the socket work,
//! deadline isolation, and bounded read working budget. Nothing here touches
//! raylib.
//!
//! ## Cooperative scheduling and deadlines
//!
//! `listen`, `shutdownWrite`, and `closeNow` never park on peer traffic.
//! `connect`, `accept`, `read`, and `write` park the calling coroutine on zio's
//! event loop so the frame loop keeps drawing while I/O is in flight.
//!
//! Every waiting operation wraps its wait in `zio.AutoCancel`, so multi-step
//! loops (`connect` across DNS and candidate addresses, `read_exact`, `write`)
//! share one deadline and separate deadline expiry (`timeout`) from shutdown
//! cancellation (`unavailable`) without leaving a consumed timeout on the
//! coroutine.
//!
//! ## Bounds
//!
//! One read is bounded by `max_read_bytes` (1 MiB) and reserves twice its
//! requested limit in `read_working_budget_bytes` (16 MiB) before allocating or
//! parking, accounting for the host read buffer overlapping with the Roc list
//! allocation at delivery. One write is bounded by `max_write_bytes` (1 MiB).
//! Listeners use a kernel backlog of `listen_backlog` (128).

const std = @import("std");
const zio = @import("zio");
const is_test = @import("builtin").is_test;

/// Maximum byte count a single `read` or `read_exact` call may request: 1 MiB.
pub const max_read_bytes: u32 = 1024 * 1024;

/// Maximum byte count a single `write` call may submit: 1 MiB.
pub const max_write_bytes: usize = 1024 * 1024;

/// Shared working memory budget across all in-flight TCP reads: 16 MiB.
pub const read_working_budget_bytes: usize = 16 * 1024 * 1024;

/// Kernel listen queue depth for `Tcp.Network.listen!`.
pub const listen_backlog: u31 = 128;

/// An IPv4 (host-order word) or IPv6 (two big-endian 64-bit halves) address.
pub const Ip = union(enum) {
    ipv4: u32,
    ipv6: struct { hi: u64, lo: u64 },
};

/// A TCP connect destination: an ASCII DNS name or a validated IP address.
pub const Host = union(enum) {
    name: []const u8,
    ip: Ip,
};

/// A bound or connected TCP socket endpoint.
pub const Address = struct {
    ip: Ip,
    port: u16,
};

/// Bounded working-memory budget shared by all in-flight TCP reads.
pub const ReadBudget = struct {
    reserved: usize = 0,

    /// Reserve working memory for one read of up to `limit` bytes.
    /// Charges twice `limit` to cover the host read buffer and the Roc list copy.
    pub fn reserve(self: *ReadBudget, limit: u32) error{ LimitExceedsMax, Busy }!usize {
        if (limit > max_read_bytes) return error.LimitExceedsMax;
        const charge = @as(usize, limit) * 2;
        if (charge > read_working_budget_bytes - self.reserved) return error.Busy;
        self.reserved += charge;
        return charge;
    }

    /// Release a reservation previously returned by `reserve`.
    pub fn release(self: *ReadBudget, charge: usize) void {
        self.reserved -= charge;
    }
};

/// Scalar outcome tag reported for a completed `accept` call.
pub const AcceptOutcomeTag = enum {
    ok,
    accept_failed,
    already_accepting,
    closed,
    resource_limit,
    timeout,
    unavailable,
};

/// Scalar outcome tag reported for a completed `read` call.
pub const ReadOutcomeTag = enum {
    bytes,
    end_of_stream,
    already_reading,
    busy,
    closed,
    connection_reset,
    invalid_max_bytes,
    limit_exceeds_max,
    read_failed,
    timeout,
    unavailable,
    unexpected_eof,
};

/// Scalar outcome tag reported for a completed `write` call.
pub const WriteOutcomeTag = enum {
    ok,
    already_writing,
    broken_pipe,
    closed,
    connection_reset,
    timeout,
    too_large,
    unavailable,
    write_failed,
};

/// One scalar host-observed TCP lifecycle transition. No Roc value or pointer
/// to Roc memory ever crosses this interface.
pub const ObserverEvent = struct {
    handle_id: u64,
    reserved_bytes: usize,
    kind: Kind,

    /// Specific TCP lifecycle transition observed on the frame thread.
    pub const Kind = union(enum) {
        listener_opened,
        listener_close_requested,
        listener_closed,
        connection_opened,
        connection_shutdown_write: ShutdownOutcome,
        connection_close_requested,
        connection_closed,
        accept_started,
        accept_ended: AcceptOutcomeTag,
        read_started: struct { max_bytes: u32, exact: bool, charge: usize },
        read_ended: ReadOutcomeTag,
        write_started: struct { len: usize },
        write_ended: WriteOutcomeTag,
        deactivated,
    };
};

/// Optional synchronous observation of TCP lifecycle transitions on the frame
/// thread. Zero overhead when `null`.
pub const Observer = struct {
    context: *anyopaque,
    on_event: *const fn (context: *anyopaque, event: ObserverEvent) void,
};

// All accesses happen on the frame thread, including when tasks resume.
var read_budget: ReadBudget = .{};
var runtime: ?*zio.Runtime = null;
var trace: bool = false;
var next_handle_id: u64 = 1;
var observer: ?Observer = null;

/// Install or clear an optional synchronous observer for TCP lifecycle events.
pub fn setObserver(obs: ?Observer) void {
    observer = obs;
}

fn allocateHandleId() u64 {
    const id = next_handle_id;
    next_handle_id += 1;
    return id;
}

fn observe(handle_id: u64, kind: ObserverEvent.Kind) void {
    const obs = observer orelse return;
    obs.on_event(obs.context, .{
        .handle_id = handle_id,
        .reserved_bytes = read_budget.reserved,
        .kind = kind,
    });
}

/// Publish the zio runtime TCP effects run on. Called next to `http_effect.activate`.
pub fn activate(rt: *zio.Runtime, trace_tasks: bool) void {
    std.debug.assert(read_budget.reserved == 0);
    runtime = rt;
    trace = trace_tasks;
}

/// Withdraw the runtime at app shutdown so late calls return `unavailable`.
pub fn deactivate() void {
    runtime = null;
    observe(0, .deactivated);
}

/// Bytes currently reserved in the shared TCP read working budget.
pub fn reservedReadBytes() usize {
    return read_budget.reserved;
}

/// Convert a host-side TCP address to a `zio.net.IpAddress`.
pub fn toZioAddress(address: Address) zio.net.IpAddress {
    return switch (address.ip) {
        .ipv4 => |word| zio.net.IpAddress.initIp4(.{
            @truncate(word >> 24),
            @truncate(word >> 16),
            @truncate(word >> 8),
            @truncate(word),
        }, address.port),
        .ipv6 => |v6| blk: {
            var bytes: [16]u8 = undefined;
            std.mem.writeInt(u64, bytes[0..8], v6.hi, .big);
            std.mem.writeInt(u64, bytes[8..16], v6.lo, .big);
            break :blk zio.net.IpAddress.initIp6(bytes, address.port, 0, 0);
        },
    };
}

/// Decode a `zio.net.IpAddress` into a host-side TCP address.
pub fn fromZioAddress(address: zio.net.IpAddress) ?Address {
    return switch (address.getFamily()) {
        .ipv4 => blk: {
            const octets: [4]u8 = @bitCast(address.in.addr);
            const word = (@as(u32, octets[0]) << 24) |
                (@as(u32, octets[1]) << 16) |
                (@as(u32, octets[2]) << 8) |
                @as(u32, octets[3]);
            break :blk .{ .ip = .{ .ipv4 = word }, .port = address.getPort() };
        },
        .ipv6 => .{
            .ip = .{
                .ipv6 = .{
                    .hi = std.mem.readInt(u64, address.in6.addr[0..8], .big),
                    .lo = std.mem.readInt(u64, address.in6.addr[8..16], .big),
                },
            },
            .port = address.getPort(),
        },
    };
}

// kqueue and epoll keep socket registrations by descriptor across operations.
// On these backends NetClose unregisters and closes inline. Do not park the
// frame thread, or submit a stack completion to an asynchronous close backend.
fn closeSocket(handle: zio.os.net.fd_t) void {
    const rt = runtime orelse return zio.os.net.close(handle);
    const executor = &rt.main_executor;
    switch (zio.ev.backend) {
        .kqueue => {},
        .linux, .epoll => if (executor.loop.backend.engine != .epoll) return zio.os.net.close(handle),
        else => return zio.os.net.close(handle),
    }

    var done = false;
    var op = zio.ev.NetClose.init(handle);
    op.c.flags = .{ .defer_callback = false };
    op.c.userdata = &done;
    op.c.callback = struct {
        fn complete(_: *zio.ev.Loop, c: *zio.ev.Completion) void {
            const completed: *bool = @ptrCast(c.userdata.?);
            completed.* = true;
        }
    }.complete;
    executor.loopAdd(&op.c);
    if (!done) @panic("TCP close did not complete synchronously");
    op.getResult() catch unreachable;
}

fn localAddressOf(handle: zio.os.net.fd_t) ?Address {
    var raw: zio.net.Address = undefined;
    var len: zio.os.net.socklen_t = @sizeOf(zio.net.Address);
    zio.os.net.getsockname(handle, &raw.any, &len) catch return null;
    const addr = zio.net.Address.fromPosix(&raw.any, len);
    return switch (addr.getType()) {
        .ip => fromZioAddress(addr.ip),
        .unix => null,
    };
}

/// One open TCP listening socket.
pub const Listener = struct {
    id: u64 = 0,
    server: zio.net.Server,
    local: Address,
    accepting: bool = false,
    accept_op: ?*zio.ev.Completion = null,
    closed: bool = false,
    handle_closed: bool = false,

    /// Mark closed and wake any parked accept; defer fd close until active accept unwinds.
    pub fn closeNow(self: *Listener) void {
        const was_closed = self.closed;
        self.closed = true;
        if (!was_closed) observe(self.id, .listener_close_requested);
        if (self.handle_closed) return;
        if (!self.accepting) {
            closeSocket(self.server.socket.handle);
            self.handle_closed = true;
            observe(self.id, .listener_closed);
            return;
        }
        if (self.accept_op) |op| {
            if (runtime) |rt| rt.main_executor.loop.cancel(op);
        }
        zio.os.net.shutdown(self.server.socket.handle, .both) catch {};
    }

    /// Release the underlying OS socket during resource heap destruction.
    pub fn destroy(self: *Listener) void {
        const was_closed = self.closed;
        self.closed = true;
        if (!was_closed) observe(self.id, .listener_close_requested);
        if (!self.handle_closed) {
            closeSocket(self.server.socket.handle);
            self.handle_closed = true;
            observe(self.id, .listener_closed);
        }
    }

    fn finishDeferredClose(self: *Listener) void {
        if (self.closed and !self.accepting and !self.handle_closed) {
            closeSocket(self.server.socket.handle);
            self.handle_closed = true;
            observe(self.id, .listener_closed);
        }
    }
};

/// One open full-duplex TCP stream connection.
pub const Connection = struct {
    id: u64 = 0,
    stream: zio.net.Stream,
    local: Address,
    peer: Address,
    reading: bool = false,
    writing: bool = false,
    read_op: ?*zio.ev.Completion = null,
    write_op: ?*zio.ev.Completion = null,
    // Allow trace replay to schedule the writer's resumption after socket readiness.
    test_write_resume: if (is_test) ?*zio.Event else void = if (is_test) null else {},
    write_shutdown: bool = false,
    closed: bool = false,
    handle_closed: bool = false,

    /// Mark closed and wake any parked read or write; defer fd close until active I/O unwinds.
    pub fn closeNow(self: *Connection) void {
        const was_closed = self.closed;
        self.closed = true;
        self.write_shutdown = true;
        if (!was_closed) observe(self.id, .connection_close_requested);
        if (self.handle_closed) return;
        if (!self.reading and !self.writing) {
            closeSocket(self.stream.socket.handle);
            self.handle_closed = true;
            observe(self.id, .connection_closed);
            return;
        }
        if (runtime) |rt| {
            if (self.read_op) |op| rt.main_executor.loop.cancel(op);
            if (self.write_op) |op| rt.main_executor.loop.cancel(op);
        }
        zio.os.net.shutdown(self.stream.socket.handle, .both) catch {};
    }

    /// Release the underlying OS socket during resource heap destruction.
    pub fn destroy(self: *Connection) void {
        const was_closed = self.closed;
        self.closed = true;
        self.write_shutdown = true;
        if (!was_closed) observe(self.id, .connection_close_requested);
        if (!self.handle_closed) {
            closeSocket(self.stream.socket.handle);
            self.handle_closed = true;
            observe(self.id, .connection_closed);
        }
    }

    fn finishDeferredClose(self: *Connection) void {
        if (self.closed and !self.reading and !self.writing and !self.handle_closed) {
            closeSocket(self.stream.socket.handle);
            self.handle_closed = true;
            observe(self.id, .connection_closed);
        }
    }
};

/// Failure causes for `listen`.
pub const ListenError = enum {
    access_refused,
    address_in_use,
    address_unavailable,
    listen_failed,
    resource_limit,
    unavailable,
};

/// Outcome of `listen`.
pub const ListenOutcome = union(enum) {
    ok: Listener,
    err: ListenError,
};

/// Failure causes for `connect`.
pub const ConnectError = union(enum) {
    access_refused,
    address_unavailable,
    connect_failed,
    connection_refused,
    connection_reset,
    host_not_found,
    invalid_port: u16,
    no_route,
    permission_denied,
    resource_limit,
    timeout,
    unavailable,
};

/// Outcome of `connect`.
pub const ConnectOutcome = union(enum) {
    ok: Connection,
    err: ConnectError,
};

/// Failure causes for `accept`.
pub const AcceptError = enum {
    accept_failed,
    already_accepting,
    closed,
    resource_limit,
    timeout,
    unavailable,
};

/// Outcome of `accept`.
pub const AcceptOutcome = union(enum) {
    ok: Connection,
    err: AcceptError,
};

/// Owned read buffer returned by `read`; caller frees `buf` with the same allocator.
pub const ReadBytes = struct {
    buf: []u8,
    len: usize,

    /// Slice of valid bytes read into `buf`.
    pub fn slice(self: ReadBytes) []const u8 {
        return self.buf[0..self.len];
    }

    /// Free the backing allocation.
    pub fn deinit(self: ReadBytes, allocator: std.mem.Allocator) void {
        allocator.free(self.buf);
    }
};

/// Successful chunk returned by `read`.
pub const ReadChunk = union(enum) {
    bytes: ReadBytes,
    end_of_stream,
};

/// Failure causes for `read`.
pub const ReadError = union(enum) {
    already_reading,
    busy,
    closed,
    connection_reset,
    invalid_max_bytes: u32,
    limit_exceeds_max: struct { requested: u32, max: u32 },
    read_failed,
    timeout,
    unavailable,
    unexpected_eof,
};

/// Outcome of `read`.
pub const ReadOutcome = union(enum) {
    ok: ReadChunk,
    err: ReadError,
};

/// Failure causes for `write`.
pub const WriteError = enum {
    already_writing,
    broken_pipe,
    closed,
    connection_reset,
    timeout,
    too_large,
    unavailable,
    write_failed,
};

/// Outcome of `write`.
pub const WriteOutcome = union(enum) {
    ok,
    err: WriteError,
};

/// Outcome of `shutdownWrite`.
pub const ShutdownOutcome = enum {
    ok,
    closed,
    shutdown_failed,
};

/// Open and bind a TCP listening socket.
pub fn listen(ip: Ip, port: u16) ListenOutcome {
    if (runtime == null) return .{ .err = .unavailable };
    const target = toZioAddress(.{ .ip = ip, .port = port });
    const server = target.listen(.{
        .kernel_backlog = listen_backlog,
        .reuse_address = true,
    }) catch |err| return .{ .err = mapListenError(err) };

    const bound = fromZioAddress(server.socket.address.ip) orelse localAddressOf(server.socket.handle) orelse {
        closeSocket(server.socket.handle);
        return .{ .err = .listen_failed };
    };
    const id = allocateHandleId();
    observe(id, .listener_opened);
    return .{ .ok = .{ .id = id, .server = server, .local = bound } };
}

/// Resolve a hostname if needed and open an outbound TCP stream.
/// When `loopback_only` is true, every resolved DNS address must be loopback.
pub fn connect(
    host: Host,
    port: u16,
    timeout: zio.Timeout,
    nodelay: bool,
    loopback_only: bool,
) ConnectOutcome {
    if (port == 0) return .{ .err = .{ .invalid_port = 0 } };
    if (runtime == null) return .{ .err = .unavailable };
    if (isZeroTimeout(timeout)) return .{ .err = .timeout };

    if (trace) switch (host) {
        .name => |name| std.log.info("[TASK] tcp connect {s}:{d} parking", .{ name, port }),
        .ip => std.log.info("[TASK] tcp connect ip:{d} parking", .{port}),
    };

    var auto: zio.AutoCancel = .init;
    auto.set(timeout);
    const attempt = connectInner(host, port, nodelay, loopback_only);
    auto.clear();
    const timed_out = auto.check(error.Canceled);

    return switch (attempt) {
        .ok => |conn| blk: {
            observe(conn.id, .connection_opened);
            break :blk .{ .ok = conn };
        },
        .err => |err| switch (err) {
            .unavailable => .{ .err = if (timed_out) .timeout else .unavailable },
            else => .{ .err = if (timed_out) .timeout else err },
        },
    };
}

fn connectInner(host: Host, port: u16, nodelay: bool, loopback_only: bool) ConnectOutcome {
    switch (host) {
        .ip => |ip| {
            const target = toZioAddress(.{ .ip = ip, .port = port });
            if (loopback_only and !target.isLoopback()) return .{ .err = .permission_denied };
            const stream = target.connect(.{}) catch |err| return .{ .err = mapConnectError(err) };
            return finishConnectedStream(stream, target, nodelay);
        },
        .name => |name| {
            const hostname = zio.net.HostName.init(name) catch return .{ .err = .host_not_found };
            var storage: [32]zio.net.HostName.LookupResult = undefined;
            const count = hostname.lookup(&storage, .{ .port = port }) catch |err| return .{ .err = mapLookupError(err) };

            var last_err: ?anyerror = null;
            var saw_disallowed = false;
            for (storage[0..count]) |entry| {
                switch (entry) {
                    .address => |addr| {
                        if (loopback_only and !addr.isLoopback()) {
                            saw_disallowed = true;
                            continue;
                        }
                        const stream = addr.connect(.{}) catch |err| {
                            switch (err) {
                                error.Canceled => return .{ .err = .unavailable },
                                else => {
                                    last_err = err;
                                    continue;
                                },
                            }
                        };
                        return finishConnectedStream(stream, addr, nodelay);
                    },
                    .canonical_name => {},
                }
            }
            if (last_err) |err| return .{ .err = mapConnectError(err) };
            if (saw_disallowed) return .{ .err = .permission_denied };
            return .{ .err = .host_not_found };
        },
    }
}

fn finishConnectedStream(stream: zio.net.Stream, fallback_peer: zio.net.IpAddress, nodelay: bool) ConnectOutcome {
    if (!nodelay) stream.socket.setNoDelay(false) catch {};
    const peer = fromZioAddress(stream.socket.address.ip) orelse fromZioAddress(fallback_peer) orelse {
        closeSocket(stream.socket.handle);
        return .{ .err = .connect_failed };
    };
    const local = localAddressOf(stream.socket.handle) orelse {
        closeSocket(stream.socket.handle);
        return .{ .err = .connect_failed };
    };
    return .{ .ok = .{ .id = allocateHandleId(), .stream = stream, .local = local, .peer = peer } };
}

const PendingOp = struct {
    event: *zio.Event,
    slot: *?*zio.ev.Completion,
};

fn opCompleteCallback(_: *zio.ev.Loop, comp: *zio.ev.Completion) void {
    const pending: *PendingOp = @ptrCast(@alignCast(comp.userdata.?));
    pending.slot.* = null;
    pending.event.set();
}

fn waitCancelableOp(rt: *zio.Runtime, c: *zio.ev.Completion, slot: *?*zio.ev.Completion) zio.Cancelable!void {
    try zio.checkCancel();

    var done: zio.Event = .init;
    var pending: PendingOp = .{ .event = &done, .slot = slot };
    c.userdata = &pending;
    c.callback = opCompleteCallback;
    c.flags = .{ .defer_callback = false };

    slot.* = c;
    defer slot.* = null;

    rt.main_executor.loop.add(c);

    done.wait() catch |err| switch (err) {
        error.Canceled => {
            rt.main_executor.loop.cancel(c);
            zio.beginShield();
            defer zio.endShield();
            done.wait() catch unreachable;
            if (c.err) |io_err| {
                switch (io_err) {
                    error.Canceled => return error.Canceled,
                    else => {},
                }
            }
            zio.recancel();
            return;
        },
    };
}

fn acceptOne(rt: *zio.Runtime, listener: *Listener) !zio.net.Stream {
    while (true) {
        var peer_raw: zio.net.Address = undefined;
        var peer_len: zio.os.net.socklen_t = @sizeOf(zio.net.Address);
        var op = zio.ev.NetAccept.init(listener.server.socket.handle, &peer_raw.any, &peer_len);
        try waitCancelableOp(rt, &op.c, &listener.accept_op);
        const handle = op.getResult() catch |err| switch (err) {
            error.ConnectionAborted => {
                if (listener.closed) return error.Canceled;
                continue;
            },
            else => |e| return e,
        };
        const address: zio.net.Address = .fromPosix(&peer_raw.any, peer_len);
        if (address.getType() == .ip) zio.os.net.setNoDelay(handle, true) catch {};
        return .{ .socket = .{ .handle = handle, .address = address } };
    }
}

fn readOne(rt: *zio.Runtime, connection: *Connection, buf: []u8) !usize {
    var storage = [1]zio.os.iovec{zio.os.iovecFromSlice(buf)};
    var op = zio.ev.NetRecv.init(connection.stream.socket.handle, .{ .iovecs = &storage }, .{});
    try waitCancelableOp(rt, &op.c, &connection.read_op);
    return op.getResult();
}

fn writeOne(rt: *zio.Runtime, connection: *Connection, bytes: []const u8) !usize {
    var storage = [1]zio.os.iovec_const{zio.os.iovecConstFromSlice(bytes)};
    var op = zio.ev.NetSend.init(connection.stream.socket.handle, .{ .iovecs = &storage }, .{});
    try waitCancelableOp(rt, &op.c, &connection.write_op);
    if (is_test) {
        if (connection.test_write_resume) |resume_event| try resume_event.wait();
    }
    return op.getResult();
}

/// Accept one incoming connection from `listener`.
/// `Milliseconds(0)` performs a non-blocking poll without parking.
pub fn accept(listener: *Listener, timeout: zio.Timeout, nodelay: bool) AcceptOutcome {
    if (listener.closed) {
        observe(listener.id, .{ .accept_ended = .closed });
        return .{ .err = .closed };
    }
    if (listener.accepting) {
        observe(listener.id, .{ .accept_ended = .already_accepting });
        return .{ .err = .already_accepting };
    }
    const rt = runtime orelse {
        observe(listener.id, .{ .accept_ended = .unavailable });
        return .{ .err = .unavailable };
    };

    listener.accepting = true;
    observe(listener.id, .accept_started);

    const outcome = acceptActive(rt, listener, timeout, nodelay);
    listener.accepting = false;
    switch (outcome) {
        .ok => |conn| {
            observe(listener.id, .{ .accept_ended = .ok });
            observe(conn.id, .connection_opened);
        },
        .err => |err| observe(listener.id, .{ .accept_ended = acceptErrorTag(err) }),
    }
    listener.finishDeferredClose();
    return outcome;
}

fn acceptActive(rt: *zio.Runtime, listener: *Listener, timeout: zio.Timeout, nodelay: bool) AcceptOutcome {
    if (isZeroTimeout(timeout)) {
        return pollAccept(listener, nodelay);
    }

    var auto: zio.AutoCancel = .init;
    auto.set(timeout);
    const accepted = acceptOne(rt, listener);
    auto.clear();
    const timed_out = auto.check(error.Canceled);

    if (accepted) |stream| {
        if (listener.closed) {
            closeSocket(stream.socket.handle);
            return .{ .err = .closed };
        }
        if (!nodelay) stream.socket.setNoDelay(false) catch {};
        const peer = fromZioAddress(stream.socket.address.ip) orelse {
            closeSocket(stream.socket.handle);
            return .{ .err = .accept_failed };
        };
        const local = localAddressOf(stream.socket.handle) orelse listener.local;
        return .{ .ok = .{ .id = allocateHandleId(), .stream = stream, .local = local, .peer = peer } };
    } else |err| {
        if (listener.closed) return .{ .err = .closed };
        if (timed_out) return .{ .err = .timeout };
        return .{ .err = mapAcceptError(err) };
    }
}

fn pollAccept(listener: *Listener, nodelay: bool) AcceptOutcome {
    while (true) {
        var peer_raw: zio.net.Address = undefined;
        var peer_len: zio.os.net.socklen_t = @sizeOf(zio.net.Address);
        const fd = zio.os.net.accept(
            listener.server.socket.handle,
            &peer_raw.any,
            &peer_len,
            .{ .nonblocking = true },
        ) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            error.WouldBlock => return .{ .err = if (listener.closed) .closed else .timeout },
            else => return .{ .err = if (listener.closed) .closed else mapAcceptError(err) },
        };
        if (listener.closed) {
            closeSocket(fd);
            return .{ .err = .closed };
        }
        zio.os.net.setNoDelay(fd, nodelay) catch {};
        const addr = zio.net.Address.fromPosix(&peer_raw.any, peer_len);
        const peer = switch (addr.getType()) {
            .ip => fromZioAddress(addr.ip),
            .unix => null,
        } orelse {
            closeSocket(fd);
            return .{ .err = .accept_failed };
        };
        const local = localAddressOf(fd) orelse listener.local;
        return .{ .ok = .{
            .id = allocateHandleId(),
            .stream = .{ .socket = .{ .handle = fd, .address = addr } },
            .local = local,
            .peer = peer,
        } };
    }
}

/// Read up to `max_bytes` bytes (or exactly `max_bytes` when `exact` is true).
/// `Milliseconds(0)` polls without parking when `exact` is false, and expires
/// immediately with `timeout` when `exact` is true.
pub fn read(
    connection: *Connection,
    timeout: zio.Timeout,
    max_bytes: u32,
    exact: bool,
    allocator: std.mem.Allocator,
) ReadOutcome {
    if (max_bytes == 0) {
        observe(connection.id, .{ .read_ended = .invalid_max_bytes });
        return .{ .err = .{ .invalid_max_bytes = 0 } };
    }
    if (max_bytes > max_read_bytes) {
        observe(connection.id, .{ .read_ended = .limit_exceeds_max });
        return .{ .err = .{ .limit_exceeds_max = .{ .requested = max_bytes, .max = max_read_bytes } } };
    }
    if (connection.closed) {
        observe(connection.id, .{ .read_ended = .closed });
        return .{ .err = .closed };
    }
    if (connection.reading) {
        observe(connection.id, .{ .read_ended = .already_reading });
        return .{ .err = .already_reading };
    }
    const rt = runtime orelse {
        observe(connection.id, .{ .read_ended = .unavailable });
        return .{ .err = .unavailable };
    };

    const charge = read_budget.reserve(max_bytes) catch |err| switch (err) {
        error.LimitExceedsMax => {
            observe(connection.id, .{ .read_ended = .limit_exceeds_max });
            return .{ .err = .{ .limit_exceeds_max = .{ .requested = max_bytes, .max = max_read_bytes } } };
        },
        error.Busy => {
            observe(connection.id, .{ .read_ended = .busy });
            return .{ .err = .busy };
        },
    };

    connection.reading = true;
    observe(connection.id, .{ .read_started = .{
        .max_bytes = max_bytes,
        .exact = exact,
        .charge = charge,
    } });

    const outcome = readActive(rt, connection, timeout, max_bytes, exact, allocator);
    read_budget.release(charge);
    connection.reading = false;
    observe(connection.id, .{ .read_ended = readOutcomeTag(outcome) });
    connection.finishDeferredClose();
    return outcome;
}

fn readActive(
    rt: *zio.Runtime,
    connection: *Connection,
    timeout: zio.Timeout,
    max_bytes: u32,
    exact: bool,
    allocator: std.mem.Allocator,
) ReadOutcome {
    if (exact and isZeroTimeout(timeout)) return .{ .err = .timeout };

    const buf = allocator.alloc(u8, max_bytes) catch return .{ .err = .read_failed };

    if (!exact and isZeroTimeout(timeout)) {
        const n = pollRead(connection.stream.socket.handle, buf) catch |err| {
            allocator.free(buf);
            if (connection.closed) return .{ .err = .closed };
            return switch (err) {
                error.WouldBlock => .{ .err = .timeout },
                else => .{ .err = mapReadError(err) },
            };
        };
        if (connection.closed) {
            allocator.free(buf);
            return .{ .err = .closed };
        }
        if (n == 0) {
            allocator.free(buf);
            return .{ .ok = .end_of_stream };
        }
        return .{ .ok = .{ .bytes = .{ .buf = buf, .len = n } } };
    }

    var auto: zio.AutoCancel = .init;
    auto.set(timeout);

    if (!exact) {
        const outcome = readOne(rt, connection, buf);
        auto.clear();
        const timed_out = auto.check(error.Canceled);

        if (connection.closed) {
            allocator.free(buf);
            return .{ .err = .closed };
        }
        const n = outcome catch |err| {
            allocator.free(buf);
            if (timed_out) return .{ .err = .timeout };
            return .{ .err = mapReadError(err) };
        };
        if (n == 0) {
            allocator.free(buf);
            return .{ .ok = .end_of_stream };
        }
        return .{ .ok = .{ .bytes = .{ .buf = buf, .len = n } } };
    }

    var filled: usize = 0;
    var read_err: ?anyerror = null;
    var saw_eof = false;
    while (filled < max_bytes) {
        const n = readOne(rt, connection, buf[filled..]) catch |err| {
            read_err = err;
            break;
        };
        if (connection.closed) break;
        if (n == 0) {
            saw_eof = true;
            break;
        }
        filled += n;
    }
    auto.clear();
    const timed_out = auto.check(error.Canceled);

    if (connection.closed) {
        allocator.free(buf);
        return .{ .err = .closed };
    }
    if (read_err) |err| {
        allocator.free(buf);
        if (timed_out) return .{ .err = .timeout };
        return .{ .err = mapReadError(err) };
    }
    if (saw_eof) {
        allocator.free(buf);
        return .{ .err = .unexpected_eof };
    }
    return .{ .ok = .{ .bytes = .{ .buf = buf, .len = filled } } };
}

fn pollRead(handle: zio.os.net.fd_t, buf: []u8) !usize {
    var storage = [1]zio.os.iovec{zio.os.iovecFromSlice(buf)};
    return zio.os.net.recv(handle, &storage, .{ .dontwait = true });
}

/// Write every byte of `bytes` to `connection` within `timeout`.
/// `Milliseconds(0)` expires immediately with `timeout`.
pub fn write(connection: *Connection, timeout: zio.Timeout, bytes: []const u8) WriteOutcome {
    if (bytes.len > max_write_bytes) {
        observe(connection.id, .{ .write_ended = .too_large });
        return .{ .err = .too_large };
    }
    if (connection.closed) {
        observe(connection.id, .{ .write_ended = .closed });
        return .{ .err = .closed };
    }
    if (connection.write_shutdown) {
        observe(connection.id, .{ .write_ended = .broken_pipe });
        return .{ .err = .broken_pipe };
    }
    if (connection.writing) {
        observe(connection.id, .{ .write_ended = .already_writing });
        return .{ .err = .already_writing };
    }
    const rt = runtime orelse {
        observe(connection.id, .{ .write_ended = .unavailable });
        return .{ .err = .unavailable };
    };

    connection.writing = true;
    observe(connection.id, .{ .write_started = .{ .len = bytes.len } });

    const outcome = writeActive(rt, connection, timeout, bytes);
    connection.writing = false;
    observe(connection.id, .{ .write_ended = writeOutcomeTag(outcome) });
    connection.finishDeferredClose();
    return outcome;
}

fn writeActive(rt: *zio.Runtime, connection: *Connection, timeout: zio.Timeout, bytes: []const u8) WriteOutcome {
    if (isZeroTimeout(timeout)) return .{ .err = .timeout };
    if (bytes.len == 0) return .ok;

    var auto: zio.AutoCancel = .init;
    auto.set(timeout);

    var sent: usize = 0;
    var write_err: ?anyerror = null;
    while (sent < bytes.len) {
        const n = writeOne(rt, connection, bytes[sent..]) catch |err| {
            write_err = err;
            break;
        };
        if (connection.closed) break;
        if (n == 0) {
            write_err = error.BrokenPipe;
            break;
        }
        sent += n;
    }
    auto.clear();
    const timed_out = auto.check(error.Canceled);

    if (connection.closed) return .{ .err = .closed };
    if (write_err) |err| {
        if (timed_out) return .{ .err = .timeout };
        return .{ .err = mapWriteError(err) };
    }
    return .ok;
}

/// Half-close the write direction of `connection` idempotently.
pub fn shutdownWrite(connection: *Connection) ShutdownOutcome {
    if (connection.closed) {
        observe(connection.id, .{ .connection_shutdown_write = .closed });
        return .closed;
    }
    if (connection.write_shutdown) {
        observe(connection.id, .{ .connection_shutdown_write = .ok });
        return .ok;
    }
    zio.os.net.shutdown(connection.stream.socket.handle, .send) catch |err| switch (err) {
        error.SocketUnconnected => {},
        else => {
            observe(connection.id, .{ .connection_shutdown_write = .shutdown_failed });
            return .shutdown_failed;
        },
    };
    connection.write_shutdown = true;
    observe(connection.id, .{ .connection_shutdown_write = .ok });
    return .ok;
}

fn acceptErrorTag(err: AcceptError) AcceptOutcomeTag {
    return switch (err) {
        .accept_failed => .accept_failed,
        .already_accepting => .already_accepting,
        .closed => .closed,
        .resource_limit => .resource_limit,
        .timeout => .timeout,
        .unavailable => .unavailable,
    };
}

fn readOutcomeTag(outcome: ReadOutcome) ReadOutcomeTag {
    return switch (outcome) {
        .ok => |chunk| switch (chunk) {
            .bytes => .bytes,
            .end_of_stream => .end_of_stream,
        },
        .err => |err| switch (err) {
            .already_reading => .already_reading,
            .busy => .busy,
            .closed => .closed,
            .connection_reset => .connection_reset,
            .invalid_max_bytes => .invalid_max_bytes,
            .limit_exceeds_max => .limit_exceeds_max,
            .read_failed => .read_failed,
            .timeout => .timeout,
            .unavailable => .unavailable,
            .unexpected_eof => .unexpected_eof,
        },
    };
}

fn writeOutcomeTag(outcome: WriteOutcome) WriteOutcomeTag {
    return switch (outcome) {
        .ok => .ok,
        .err => |err| switch (err) {
            .already_writing => .already_writing,
            .broken_pipe => .broken_pipe,
            .closed => .closed,
            .connection_reset => .connection_reset,
            .timeout => .timeout,
            .too_large => .too_large,
            .unavailable => .unavailable,
            .write_failed => .write_failed,
        },
    };
}

fn isZeroTimeout(timeout: zio.Timeout) bool {
    return timeout == .duration and timeout.duration.toNanoseconds() == 0;
}

fn mapListenError(err: anyerror) ListenError {
    return switch (err) {
        error.AddressInUse => .address_in_use,
        error.AddressUnavailable, error.AddressNotAvailable => .address_unavailable,
        error.AccessDenied, error.PermissionDenied => .access_refused,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => .resource_limit,
        error.Canceled => .unavailable,
        else => .listen_failed,
    };
}

fn mapLookupError(err: anyerror) ConnectError {
    return switch (err) {
        error.Canceled => .unavailable,
        error.Timeout => .timeout,
        else => .host_not_found,
    };
}

fn mapConnectError(err: anyerror) ConnectError {
    return switch (err) {
        error.ConnectionRefused => .connection_refused,
        error.ConnectionResetByPeer, error.ConnectionAborted => .connection_reset,
        error.Timeout => .timeout,
        error.NetworkUnreachable, error.HostUnreachable, error.NetworkDown => .no_route,
        error.AccessDenied, error.PermissionDenied => .access_refused,
        error.AddressUnavailable, error.AddressNotAvailable => .address_unavailable,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => .resource_limit,
        error.UnknownHostName => .host_not_found,
        error.Canceled => .unavailable,
        else => .connect_failed,
    };
}

fn mapAcceptError(err: anyerror) AcceptError {
    return switch (err) {
        error.Timeout, error.WouldBlock => .timeout,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => .resource_limit,
        error.Canceled => .unavailable,
        else => .accept_failed,
    };
}

fn mapReadError(err: anyerror) ReadError {
    return switch (err) {
        error.Timeout, error.ConnectionTimedOut, error.WouldBlock => .timeout,
        error.ConnectionResetByPeer, error.ConnectionAborted => .connection_reset,
        error.SocketShutdown => .closed,
        error.Canceled => .unavailable,
        else => .read_failed,
    };
}

fn mapWriteError(err: anyerror) WriteError {
    return switch (err) {
        error.Timeout, error.ConnectionTimedOut, error.WouldBlock => .timeout,
        error.BrokenPipe => .broken_pipe,
        error.ConnectionResetByPeer, error.ConnectionAborted => .connection_reset,
        error.Canceled => .unavailable,
        else => .write_failed,
    };
}

// --- Unit tests --------------------------------------------------------------

fn testRuntime() !*zio.Runtime {
    return zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .enable_main_executor = true,
    });
}

test "IPv4 and IPv6 addresses survive conversion through zio and back" {
    const v4 = Address{ .ip = .{ .ipv4 = 0xc0a80102 }, .port = 7001 };
    const v4_back = fromZioAddress(toZioAddress(v4)).?;
    try std.testing.expectEqual(v4.port, v4_back.port);
    try std.testing.expectEqual(@as(u32, 0xc0a80102), v4_back.ip.ipv4);

    const v6 = Address{ .ip = .{ .ipv6 = .{ .hi = 0x20010db800000001, .lo = 0x0000000000000002 } }, .port = 8443 };
    const v6_back = fromZioAddress(toZioAddress(v6)).?;
    try std.testing.expectEqual(v6.port, v6_back.port);
    try std.testing.expectEqual(@as(u64, 0x20010db800000001), v6_back.ip.ipv6.hi);
    try std.testing.expectEqual(@as(u64, 0x0000000000000002), v6_back.ip.ipv6.lo);
}

test "ReadBudget rejects above max, reports Busy at saturation, and releases cleanly" {
    var budget: ReadBudget = .{};
    try std.testing.expectError(error.LimitExceedsMax, budget.reserve(max_read_bytes + 1));

    var charges: [8]usize = undefined;
    for (&charges) |*slot| {
        slot.* = try budget.reserve(max_read_bytes);
    }
    try std.testing.expectError(error.Busy, budget.reserve(1));

    budget.release(charges[0]);
    const replacement = try budget.reserve(max_read_bytes);
    budget.release(replacement);
    for (charges[1..]) |charge| budget.release(charge);
    try std.testing.expectEqual(@as(usize, 0), budget.reserved);
}

test "TCP reconnects after a closed socket's descriptor is reused" {
    const rt = try testRuntime();
    defer rt.deinit();
    activate(rt, false);
    defer deactivate();

    const ip: Ip = .{ .ipv4 = 0x7f000001 };
    var listener = switch (listen(ip, 0)) {
        .ok => |l| l,
        .err => return error.ListenFailed,
    };
    defer listener.destroy();

    for (0..4) |i| {
        var client = switch (connect(.{ .ip = ip }, listener.local.port, .fromMilliseconds(2000), true, true)) {
            .ok => |c| c,
            .err => return error.ConnectFailed,
        };
        defer client.destroy();
        var peer = switch (accept(&listener, .fromMilliseconds(2000), true)) {
            .ok => |c| c,
            .err => return error.AcceptFailed,
        };
        defer peer.destroy();
        if (i % 2 == 0) client.closeNow();
    }
}

test "TCP loopback echo, endpoints, and read_exact across fragmented writes" {
    const rt = try testRuntime();
    defer rt.deinit();
    activate(rt, false);
    defer deactivate();

    var listener = switch (listen(.{ .ipv4 = 0x7f000001 }, 0)) {
        .ok => |l| l,
        .err => |err| return std.testing.expectEqual(@as(?ListenError, null), err),
    };
    defer listener.destroy();
    try std.testing.expect(listener.local.port != 0);

    const Server = struct {
        fn run(l: *Listener) !void {
            var conn = switch (accept(l, .fromMilliseconds(2000), true)) {
                .ok => |c| c,
                .err => return error.AcceptFailed,
            };
            defer conn.destroy();

            // Read 9 bytes sent across 3 fragments using read_exact.
            const exact = switch (read(&conn, .fromMilliseconds(2000), 9, true, std.testing.allocator)) {
                .ok => |chunk| switch (chunk) {
                    .bytes => |b| b,
                    .end_of_stream => return error.UnexpectedEof,
                },
                .err => return error.ReadFailed,
            };
            defer exact.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("abcdefghi", exact.slice());

            switch (write(&conn, .fromMilliseconds(2000), "echo-ok")) {
                .ok => {},
                .err => return error.WriteFailed,
            }
        }
    };

    var server_task = try rt.spawn(Server.run, .{&listener});

    var client = switch (connect(.{ .ip = .{ .ipv4 = 0x7f000001 } }, listener.local.port, .fromMilliseconds(2000), true, true)) {
        .ok => |c| c,
        .err => return error.ConnectFailed,
    };
    defer client.destroy();
    try std.testing.expectEqual(listener.local.port, client.peer.port);
    try std.testing.expect(client.local.port != 0);

    for ([_][]const u8{ "abc", "def", "ghi" }) |part| {
        try std.testing.expectEqual(WriteOutcome.ok, write(&client, .fromMilliseconds(2000), part));
        try rt.sleep(.fromMilliseconds(5));
    }

    const reply = switch (read(&client, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
        .ok => |chunk| switch (chunk) {
            .bytes => |b| b,
            .end_of_stream => return error.UnexpectedEof,
        },
        .err => return error.ReadFailed,
    };
    defer reply.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("echo-ok", reply.slice());

    try server_task.join();
    try std.testing.expectEqual(@as(usize, 0), reservedReadBytes());
}

test "TCP half-close delivers EndOfStream while keeping the reverse direction open" {
    const rt = try testRuntime();
    defer rt.deinit();
    activate(rt, false);
    defer deactivate();

    var listener = switch (listen(.{ .ipv4 = 0x7f000001 }, 0)) {
        .ok => |l| l,
        .err => return error.ListenFailed,
    };
    defer listener.destroy();

    const Server = struct {
        fn run(l: *Listener) !void {
            var conn = switch (accept(l, .fromMilliseconds(2000), true)) {
                .ok => |c| c,
                .err => return error.AcceptFailed,
            };
            defer conn.destroy();

            const first = switch (read(&conn, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
                .ok => |chunk| switch (chunk) {
                    .bytes => |b| b,
                    .end_of_stream => return error.UnexpectedEof,
                },
                .err => return error.ReadFailed,
            };
            defer first.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("req", first.slice());

            const eof = switch (read(&conn, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
                .ok => |chunk| chunk,
                .err => return error.ReadFailed,
            };
            try std.testing.expect(eof == .end_of_stream);

            try std.testing.expectEqual(WriteOutcome.ok, write(&conn, .fromMilliseconds(2000), "resp"));
        }
    };

    var server_task = try rt.spawn(Server.run, .{&listener});

    var client = switch (connect(.{ .ip = .{ .ipv4 = 0x7f000001 } }, listener.local.port, .fromMilliseconds(2000), true, true)) {
        .ok => |c| c,
        .err => return error.ConnectFailed,
    };
    defer client.destroy();

    try std.testing.expectEqual(WriteOutcome.ok, write(&client, .fromMilliseconds(2000), "req"));
    try std.testing.expectEqual(ShutdownOutcome.ok, shutdownWrite(&client));
    // Idempotent second call succeeds.
    try std.testing.expectEqual(ShutdownOutcome.ok, shutdownWrite(&client));
    // Writing after shutdown_write reports broken_pipe.
    try std.testing.expectEqual(WriteOutcome{ .err = .broken_pipe }, write(&client, .fromMilliseconds(2000), "late"));

    const resp = switch (read(&client, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
        .ok => |chunk| switch (chunk) {
            .bytes => |b| b,
            .end_of_stream => return error.UnexpectedEof,
        },
        .err => return error.ReadFailed,
    };
    defer resp.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("resp", resp.slice());

    try server_task.join();
}

test "TCP Milliseconds(0) polls accept and read, and expires connect, write, and read_exact" {
    const rt = try testRuntime();
    defer rt.deinit();
    activate(rt, false);
    defer deactivate();

    var listener = switch (listen(.{ .ipv4 = 0x7f000001 }, 0)) {
        .ok => |l| l,
        .err => return error.ListenFailed,
    };
    defer listener.destroy();

    // Empty poll on accept returns timeout immediately.
    switch (accept(&listener, .fromMilliseconds(0), true)) {
        .err => |e| try std.testing.expectEqual(AcceptError.timeout, e),
        .ok => return error.UnexpectedAccept,
    }

    // Zero timeout on connect expires immediately.
    switch (connect(.{ .ip = .{ .ipv4 = 0x7f000001 } }, listener.local.port, .fromMilliseconds(0), true, true)) {
        .err => |e| try std.testing.expectEqual(ConnectError.timeout, e),
        .ok => return error.UnexpectedConnect,
    }

    var client = switch (connect(.{ .ip = .{ .ipv4 = 0x7f000001 } }, listener.local.port, .fromMilliseconds(2000), true, true)) {
        .ok => |c| c,
        .err => return error.ConnectFailed,
    };
    defer client.destroy();

    // Poll accept once the client is queued.
    var server: ?Connection = null;
    for (0..50) |_| {
        switch (accept(&listener, .fromMilliseconds(0), true)) {
            .ok => |c| {
                server = c;
                break;
            },
            .err => |e| switch (e) {
                .timeout => try rt.sleep(.fromMilliseconds(2)),
                else => return error.AcceptFailed,
            },
        }
    }
    var peer = server orelse return error.AcceptTimedOut;
    defer peer.destroy();

    // Empty poll on read returns timeout.
    switch (read(&peer, .fromMilliseconds(0), 64, false, std.testing.allocator)) {
        .err => |e| try std.testing.expectEqual(ReadError.timeout, e),
        .ok => return error.UnexpectedRead,
    }
    // Zero timeout on write and read_exact return timeout.
    try std.testing.expectEqual(WriteOutcome{ .err = .timeout }, write(&client, .fromMilliseconds(0), "hi"));
    switch (read(&peer, .fromMilliseconds(0), 2, true, std.testing.allocator)) {
        .err => |e| try std.testing.expectEqual(ReadError.timeout, e),
        .ok => return error.UnexpectedRead,
    }

    // Write and then poll read to confirm available bytes are delivered.
    try std.testing.expectEqual(WriteOutcome.ok, write(&client, .fromMilliseconds(2000), "hi"));
    var got = false;
    for (0..50) |_| {
        switch (read(&peer, .fromMilliseconds(0), 64, false, std.testing.allocator)) {
            .ok => |chunk| switch (chunk) {
                .bytes => |b| {
                    defer b.deinit(std.testing.allocator);
                    try std.testing.expectEqualStrings("hi", b.slice());
                    got = true;
                    break;
                },
                .end_of_stream => return error.UnexpectedEof,
            },
            .err => |e| switch (e) {
                .timeout => try rt.sleep(.fromMilliseconds(2)),
                else => return error.ReadFailed,
            },
        }
    }
    try std.testing.expect(got);
}

test "TCP read timeout does not poison the coroutine for subsequent I/O" {
    const rt = try testRuntime();
    defer rt.deinit();
    activate(rt, false);
    defer deactivate();

    var listener = switch (listen(.{ .ipv4 = 0x7f000001 }, 0)) {
        .ok => |l| l,
        .err => return error.ListenFailed,
    };
    defer listener.destroy();

    var client = switch (connect(.{ .ip = .{ .ipv4 = 0x7f000001 } }, listener.local.port, .fromMilliseconds(2000), true, true)) {
        .ok => |c| c,
        .err => return error.ConnectFailed,
    };
    defer client.destroy();

    var server = switch (accept(&listener, .fromMilliseconds(2000), true)) {
        .ok => |c| c,
        .err => return error.AcceptFailed,
    };
    defer server.destroy();

    switch (read(&server, .fromMilliseconds(30), 64, false, std.testing.allocator)) {
        .err => |e| try std.testing.expectEqual(ReadError.timeout, e),
        .ok => return error.UnexpectedRead,
    }

    // Coroutine must still be healthy after AutoCancel timeout.
    try std.testing.expectEqual(WriteOutcome.ok, write(&client, .fromMilliseconds(2000), "after-timeout"));
    const chunk = switch (read(&server, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
        .ok => |c| c,
        .err => return error.ReadFailed,
    };
    defer chunk.bytes.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("after-timeout", chunk.bytes.slice());
}

test "TCP connection is full-duplex and enforces single-reader, single-writer, and single-accepter flags" {
    const rt = try testRuntime();
    defer rt.deinit();
    activate(rt, false);
    defer deactivate();

    var listener = switch (listen(.{ .ipv4 = 0x7f000001 }, 0)) {
        .ok => |l| l,
        .err => return error.ListenFailed,
    };
    defer listener.destroy();

    var client = switch (connect(.{ .ip = .{ .ipv4 = 0x7f000001 } }, listener.local.port, .fromMilliseconds(2000), true, true)) {
        .ok => |c| c,
        .err => return error.ConnectFailed,
    };
    defer client.destroy();

    var server = switch (accept(&listener, .fromMilliseconds(2000), true)) {
        .ok => |c| c,
        .err => return error.AcceptFailed,
    };
    defer server.destroy();

    const ReaderTask = struct {
        fn run(conn: *Connection) !void {
            const chunk = switch (read(conn, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
                .ok => |c| c,
                .err => return error.ReadFailed,
            };
            defer chunk.bytes.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("from-server", chunk.bytes.slice());
        }
    };

    const AccepterTask = struct {
        fn run(l: *Listener) void {
            _ = accept(l, .fromMilliseconds(200), true);
        }
    };

    var reader_task = try rt.spawn(ReaderTask.run, .{&client});
    var accept_task = try rt.spawn(AccepterTask.run, .{&listener});
    try rt.sleep(.fromMilliseconds(15));

    // Duplicate read and accept are rejected while first tasks are parked.
    switch (read(&client, .fromMilliseconds(100), 64, false, std.testing.allocator)) {
        .err => |e| try std.testing.expectEqual(ReadError.already_reading, e),
        .ok => return error.ExpectedAlreadyReading,
    }
    switch (accept(&listener, .fromMilliseconds(100), true)) {
        .err => |e| try std.testing.expectEqual(AcceptError.already_accepting, e),
        .ok => return error.ExpectedAlreadyAccepting,
    }

    // Full-duplex: writing on `client` succeeds while `reader_task` is parked reading `client`.
    try std.testing.expectEqual(WriteOutcome.ok, write(&client, .fromMilliseconds(2000), "from-client"));
    const got = switch (read(&server, .fromMilliseconds(2000), 64, false, std.testing.allocator)) {
        .ok => |c| c,
        .err => return error.ReadFailed,
    };
    defer got.bytes.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("from-client", got.bytes.slice());

    // Now answer `client` so `reader_task` finishes cleanly.
    try std.testing.expectEqual(WriteOutcome.ok, write(&server, .fromMilliseconds(2000), "from-server"));
    try reader_task.join();
    accept_task.join();
}

test "closeNow wakes a parked read and a parked accept with Closed and defers fd close until unwind" {
    const rt = try testRuntime();
    defer rt.deinit();
    activate(rt, false);
    defer deactivate();

    var listener = switch (listen(.{ .ipv4 = 0x7f000001 }, 0)) {
        .ok => |l| l,
        .err => return error.ListenFailed,
    };
    defer listener.destroy();

    var client = switch (connect(.{ .ip = .{ .ipv4 = 0x7f000001 } }, listener.local.port, .fromMilliseconds(2000), true, true)) {
        .ok => |c| c,
        .err => return error.ConnectFailed,
    };
    defer client.destroy();

    var server = switch (accept(&listener, .fromMilliseconds(2000), true)) {
        .ok => |c| c,
        .err => return error.AcceptFailed,
    };
    defer server.destroy();

    const ParkedRead = struct {
        fn run(conn: *Connection) !void {
            switch (read(conn, .none, 64, false, std.testing.allocator)) {
                .err => |e| try std.testing.expectEqual(ReadError.closed, e),
                .ok => return error.ExpectedClosed,
            }
        }
    };
    const ParkedAccept = struct {
        fn run(l: *Listener) !void {
            switch (accept(l, .none, true)) {
                .err => |e| try std.testing.expectEqual(AcceptError.closed, e),
                .ok => return error.ExpectedClosed,
            }
        }
    };

    var read_task = try rt.spawn(ParkedRead.run, .{&server});
    var accept_task = try rt.spawn(ParkedAccept.run, .{&listener});
    try rt.sleep(.fromMilliseconds(20));

    // Close both while tasks are parked. Handles stay open until tasks unwind.
    server.closeNow();
    try std.testing.expect(server.closed);
    try std.testing.expect(!server.handle_closed);

    listener.closeNow();
    try std.testing.expect(listener.closed);
    try std.testing.expect(!listener.handle_closed);

    try read_task.join();
    try accept_task.join();

    // Deferred closes must have completed once the parked calls unwound.
    try std.testing.expect(server.handle_closed);
    try std.testing.expect(listener.handle_closed);
    try std.testing.expectEqual(@as(usize, 0), reservedReadBytes());
}

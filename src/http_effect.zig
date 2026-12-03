//! The `Http.Client.send!` effect: one HTTP exchange on the app's zio runtime.
//!
//! `std.http.Client` is handed `rt.io()`, so every socket wait it does parks
//! the calling coroutine instead of blocking the thread. Inside `Task.spawn!`
//! that means the frame loop keeps drawing while the request is in flight;
//! inside `init!` there is no other task to run, so the frame thread waits.
//! Either way the code here reads as if it were synchronous, which is the
//! point of running tasks on coroutines.
//!
//! `host_native.zig` owns the phase guard and the Roc entry point; this file
//! owns the exchange and the conversion between Roc values and Zig slices.
//! Nothing here touches raylib.
//!
//! ## Ownership
//!
//! `send` consumes the request record Roc hands it -- the ABI transfers owned
//! refcounted arguments to the hosted function -- and returns a response record
//! whose strings and lists Roc then owns. The response body has its own
//! bounded scratch buffer. The arena for the exchange and the body buffer are
//! released before the call returns, including on timeout or cancellation.
//!
//! ## Limits
//!
//! The timeout bounds the whole exchange through runWithDeadline. NoDeadline
//! leaves it without a timer, and a zero-duration deadline expires before
//! connecting. max_response_bytes bounds the decompressed body. A zero-byte
//! limit admits an empty body. Before connecting, reserve room for the cap and one
//! equally sized temporary buffer in the shared response budget. The second
//! buffer accounts for resizing and copying back into Roc. A response over its
//! limit fails the entire send.

const std = @import("std");
const zio = @import("zio");
const abi = @import("roc_platform_abi.zig");

/// The flattened request `Http` hands the host, as `roc glue` generated it.
pub const Request = abi.HostHttp_sendArg1;

/// The result owns the Roc values in a complete response. Open-ended error
/// text remains host-owned until the ABI adapter copies it to a Roc string.
pub const Response = union(enum) {
    received: abi.HostHttp_sendOk,
    failed: Failure,
};

/// Failures named by the exchange so the ABI adapter can report them exactly.
pub const Failure = union(enum) {
    body_not_allowed,
    busy,
    invalid_header,
    limit_exceeds_max: abi.HostHttp_sendErrLimitExceedsMax,
    malformed_response,
    network_error,
    other: []const u8,
    out_of_memory,
    permission_denied,
    response_too_large,
    timeout,
    tls_failure,
    unavailable,
    unsupported_uri,
};

/// One header on the wire, in the order the peer sent or expects it.
pub const HeaderPair = abi.HostHttp_sendOkHeaders;

/// A per-exchange cap for the decoded body and a shared cap for working
/// allocations. The task runtime independently bounds simultaneous exchanges.
const max_response_bytes = 64 * 1024 * 1024;
const response_working_budget_bytes = 256 * 1024 * 1024;

const ResponseBudget = struct {
    reserved: usize = 0,

    fn reserve(self: *ResponseBudget, limit: u64) error{ ResponseLimitUnsupported, Busy }!usize {
        if (limit > max_response_bytes) return error.ResponseLimitUnsupported;
        // A resize can overlap the old allocation and a completed exchange
        // can overlap the Roc result, so account for both at admission.
        const charge = @as(usize, @intCast(limit)) * 2;
        if (charge > response_working_budget_bytes - self.reserved) return error.Busy;
        self.reserved += charge;
        return charge;
    }

    fn release(self: *ResponseBudget, charge: usize) void {
        self.reserved -= charge;
    }
};

// All accesses are on the frame thread, including when tasks resume.
var response_budget: ResponseBudget = .{};

/// Redirects followed before the exchange gives up, as `std.http.Client`'s
/// own default did.
const max_redirects: u8 = 3;

/// Whether a redirect target may be followed. The host supplies its declared
/// origins; the exchange asks before connecting to every hop.
pub const AdmitHop = *const fn (uri: std.Uri) bool;

/// Room for the redirect chain's URIs. RFC 9110 suggests at least 8000 bytes
/// for a request line, and a redirect target is one URI out of that budget.
const redirect_buffer_bytes: usize = 8192;

/// Working buffer between the socket and the decompressor.
const transfer_buffer_bytes: usize = 16 * 1024;

/// Bytes of the body echoed into the task trace. Enough to recognise a JSON
/// payload or an error page, short enough not to bury the other trace lines.
const trace_body_preview_bytes: usize = 200;

/// The six headers `std.http.Client` emits itself. An app that sets one of
/// these has to override the default rather than append a second copy, so they
/// are routed to `RequestOptions.headers` instead of `extra_headers`.
const standard_header_names = [_][]const u8{
    "host",
    "authorization",
    "user-agent",
    "connection",
    "accept-encoding",
    "content-type",
};

/// The runtime whose `io` the client drives, published while an app runs.
///
/// A hosted symbol is a bare C function with no context argument, so the
/// runtime reaches this effect the same way the task registry reaches its own:
/// through a variable the frame loop sets on the way in and clears on the way
/// out. Null outside a running app, which `send` reports rather than crashing.
var runtime: ?*zio.Runtime = null;

/// Whether `ROC_RAY_TRACE_TASKS` asked for per-request trace lines.
var trace: bool = false;

/// Publish the runtime this effect sends on. Called by the frame loop next to
/// the task registry's own `activate`.
pub fn activate(rt: *zio.Runtime, trace_requests: bool) void {
    std.debug.assert(response_budget.reserved == 0);
    runtime = rt;
    trace = trace_requests;
}

/// Withdraw the runtime. A send after this reports that the app is not running
/// rather than reaching a torn-down event loop.
pub fn deactivate() void {
    runtime = null;
}

/// How an exchange ended, before it is turned into Roc values.
///
/// `Canceled` is the app shutting down mid-request and `Timeout` is the
/// deadline expiring; `runWithDeadline` is what tells the two apart, since by
/// the time `std.http` reports a failure it has usually lost the distinction.
const ExchangeError = error{
    Canceled,
    Timeout,
    OutOfMemory,
    ResponseTooLarge,
    MalformedResponse,
    NetworkFailure,
    UnsupportedUri,
    BodyNotAllowed,
    InvalidHeader,
    TlsFailure,
    RedirectNotPermitted,
};

/// One header, as plain Zig slices owned by the exchange arena.
const OutHeader = struct { name: []const u8, value: []const u8 };

/// Everything one exchange needs, and everything it produced.
///
/// The inputs and outputs travel together in one pointer rather than as a long
/// parameter list, so `run` and `runWithDeadline` pass the whole exchange
/// around by reference and fill in the output fields in place.
const Exchange = struct {
    arena: std.mem.Allocator,
    body_allocator: std.mem.Allocator,
    io: std.Io,
    method: std.http.Method,
    uri: std.Uri,
    /// Headers to append verbatim, already checked for wire-legal bytes.
    extra_headers: []const std.http.Header,
    /// Overrides for the headers `std.http.Client` would otherwise emit itself.
    standard_headers: std.http.Client.Request.Headers,
    /// Owned by the arena: `sendBodyComplete` writes through this buffer.
    body: []u8,
    max_response_bytes: usize,
    /// Asked before following each redirect.
    admit_hop: AdmitHop,

    status: u16 = 0,
    headers: []OutHeader = &.{},
    response_body: std.ArrayList(u8) = .empty,
};

/// Send one request and wait for the whole response.
///
/// Consumes args. Success transfers ownership of the Roc header list and body.
pub fn send(roc_host: *abi.RocHost, allocator: std.mem.Allocator, args: Request, admit_hop: AdmitHop) Response {
    defer args.decref(roc_host);

    const rt = runtime orelse return .{ .failed = .unavailable };
    const charge = response_budget.reserve(args.max_response_bytes) catch |err| return .{ .failed = switch (err) {
        error.Busy => .busy,
        error.ResponseLimitUnsupported => .{ .limit_exceeds_max = .{
            .requested = args.max_response_bytes,
            .max = max_response_bytes,
        } },
    } };
    defer response_budget.release(charge);

    const timeout: zio.Timeout = switch (args.timeout.tag) {
        .NoDeadline => .none,
        .Milliseconds => deadline: {
            const ms = args.timeout.payload_milliseconds();
            if (ms == 0) return .{ .failed = .timeout };
            break :deadline .fromMilliseconds(ms);
        },
    };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var exchange = prepare(arena, allocator, rt.io(), args, admit_hop) catch |err| return .{ .failed = describe(err) };
    defer exchange.response_body.deinit(allocator);

    if (trace) std.log.info("[TASK] http {s} {s} parking", .{
        @tagName(exchange.method),
        args.uri.asSlice(),
    });

    runWithDeadline(&exchange, timeout) catch |err| {
        if (trace) std.log.info("[TASK] http {s} failed: {s}", .{ @tagName(exchange.method), @errorName(err) });
        return .{ .failed = describe(err) };
    };

    if (trace) {
        std.log.info("[TASK] http {d} resumed with {d} byte body from {s}", .{
            exchange.status,
            exchange.response_body.items.len,
            args.uri.asSlice(),
        });
        tracePreview(exchange.response_body.items);
    }

    return .{ .received = .{
        .status = exchange.status,
        .headers = toRocHeaders(roc_host, exchange.headers),
        .body = abi.RocListWith(u8, false).fromSlice(exchange.response_body.items, roc_host),
    } };
}

/// Turn the Roc request into the Zig values the exchange runs on.
///
/// Every slice this produces is copied into the arena, so the Roc strings the
/// caller owns can be released the moment `send` returns whatever happens.
fn prepare(arena: std.mem.Allocator, body_allocator: std.mem.Allocator, io: std.Io, args: Request, admit_hop: AdmitHop) ExchangeError!Exchange {
    const method = nativeMethod(args.method);
    const uri = std.Uri.parse(try arena.dupe(u8, args.uri.asSlice())) catch return error.UnsupportedUri;

    const body = try arena.dupe(u8, args.body.items());
    if (body.len != 0 and !method.requestHasBody()) return error.BodyNotAllowed;

    var standard: std.http.Client.Request.Headers = .{};
    var extra: std.ArrayList(std.http.Header) = .empty;
    for (args.headers.items()) |pair| {
        const name = try arena.dupe(u8, pair.name.asSlice());
        const value = try arena.dupe(u8, pair.value.asSlice());
        try checkHeaderBytes(name, value);
        if (try overrideStandardHeader(&standard, name, value)) continue;
        try extra.append(arena, .{ .name = name, .value = value });
    }

    return .{
        .arena = arena,
        .body_allocator = body_allocator,
        .io = io,
        .method = method,
        .uri = uri,
        .extra_headers = extra.items,
        .standard_headers = standard,
        .body = body,
        .max_response_bytes = @intCast(args.max_response_bytes),
        .admit_hop = admit_hop,
    };
}

/// Run the exchange under a deadline, reporting `error.Timeout` when the
/// deadline is what ended it.
///
/// `zio.withTimeout` would be the scoped form of this, but it only recognises
/// its own timer when the wrapped call returns `error.Canceled`, and
/// `std.http`'s error sets do not carry one: a cancelled socket read surfaces
/// as `error.ReadFailed` several layers up, and the exchange then reports a
/// network failure for what was really a timeout. Arming `AutoCancel` by hand
/// lets the timer itself, rather than the error value, decide.
///
/// `check` also consumes the cancellation. Without that the task stays
/// cancelled and the *next* effect the app runs inside the same
/// `Task.spawn!` -- a retry, a sleep -- fails for no visible reason.
fn runWithDeadline(exchange: *Exchange, timeout: zio.Timeout) ExchangeError!void {
    var auto: zio.AutoCancel = .init;
    auto.set(timeout);
    const outcome = run(exchange);
    auto.clear();
    const timed_out = auto.check(error.Canceled);
    _ = outcome catch |err| return if (timed_out) error.Timeout else err;
}

/// Run the exchange to completion, filling in `exchange`'s output fields.
///
/// A fresh `std.http.Client` per send: it is the client that owns the
/// connection pool and the TLS trust store, and one that outlived the send
/// would have to be torn down from outside any coroutine, where its `io` calls
/// are not valid. The cost is a handshake per request, and on HTTPS a rescan
/// of the system certificate store.
///
/// Redirects are followed here rather than inside `std.http.Client`, because
/// every hop has to be checked against the origins the app declared before a
/// connection is made to it.
fn run(exchange: *Exchange) ExchangeError!void {
    var client: std.http.Client = .{ .allocator = exchange.arena, .io = exchange.io };
    defer client.deinit();

    var hops: u8 = 0;
    while (true) {
        var request = client.request(exchange.method, exchange.uri, .{
            // The client dies with this send, so there is nothing to pool into.
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = exchange.standard_headers,
            .extra_headers = exchange.extra_headers,
        }) catch |err| return translate(err);
        defer request.deinit();

        if (exchange.method.requestHasBody()) {
            request.sendBodyComplete(exchange.body) catch |err| return translate(err);
        } else {
            request.sendBodiless() catch |err| return translate(err);
        }

        const redirect_buffer = try exchange.arena.alloc(u8, redirect_buffer_bytes);
        var response = request.receiveHead(redirect_buffer) catch |err| return translate(err);
        if (try followRedirect(exchange, &response.head, &hops)) continue;

        exchange.status = @backingInt(response.head.status);

        // `readerDecompressing` invalidates the head's string pointers, so the
        // headers have to be copied out of it first.
        exchange.headers = try copyHeaders(exchange.arena, response.head);

        const transfer_buffer = try exchange.arena.alloc(u8, transfer_buffer_bytes);
        const decompress = try exchange.arena.create(std.http.Decompress);
        const decompress_buffer = try exchange.arena.alloc(u8, std.compress.flate.max_window_len);
        const reader = response.readerDecompressing(transfer_buffer, decompress, decompress_buffer);

        readBoundedBody(reader, exchange.body_allocator, &exchange.response_body, exchange.max_response_bytes) catch |err| switch (err) {
            error.ReadFailed => return translate(response.bodyErr() orelse error.ReadFailed),
            error.OutOfMemory, error.ResponseTooLarge => |e| return e,
        };
        return;
    }
}

/// Grow the decoded body without allocating more than its admitted capacity.
fn readBoundedBody(
    reader: *std.Io.Reader,
    allocator: std.mem.Allocator,
    body: *std.ArrayList(u8),
    limit: usize,
) (std.mem.Allocator.Error || std.Io.Reader.ShortError || error{ResponseTooLarge})!void {
    while (body.items.len < limit) {
        const capacity = @min(limit, @max(transfer_buffer_bytes, body.capacity * 2));
        try body.ensureTotalCapacityPrecise(allocator, capacity);
        const destination = body.unusedCapacitySlice();
        const read = try reader.readSliceShort(destination);
        body.items.len += read;
        if (read < destination.len) return;
    }

    // Exactly the requested limit is a complete response if nothing follows.
    var overflow: [1]u8 = undefined;
    if (try reader.readSliceShort(&overflow) != 0) return error.ResponseTooLarge;
}

/// Follow one redirect in place, or report that `head` is the final answer.
///
/// The target is checked with `admit_hop` before anything connects to it, and
/// an undeclared origin ends the exchange. Crossing to another origin drops
/// the credentials the app attached for the first one, and a `303`, or a
/// `301` or `302` answering a `POST`, turns the retry into a bodiless `GET`,
/// as `std.http.Client` itself does.
fn followRedirect(exchange: *Exchange, head: *const std.http.Client.Response.Head, hops: *u8) ExchangeError!bool {
    switch (head.status) {
        .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {},
        else => return false,
    }
    const location = head.location orelse return error.MalformedResponse;
    if (hops.* == max_redirects) return error.MalformedResponse;
    hops.* += 1;
    if (location.len > redirect_buffer_bytes) return error.MalformedResponse;

    // The resolved URI points into this buffer, so it lives in the arena for
    // the rest of the exchange.
    var aux = try exchange.arena.alloc(u8, redirect_buffer_bytes);
    @memcpy(aux[0..location.len], location);
    const next = exchange.uri.resolveInPlace(location.len, &aux) catch return error.MalformedResponse;
    if (!exchange.admit_hop(next)) return error.RedirectNotPermitted;

    if (!sameOrigin(exchange.uri, next)) {
        exchange.standard_headers.authorization = .default;
        exchange.extra_headers = try withoutCredentials(exchange.arena, exchange.extra_headers);
    }
    const becomes_get = switch (head.status) {
        .see_other => exchange.method != .HEAD,
        .moved_permanently, .found => exchange.method == .POST,
        else => false,
    };
    if (becomes_get) {
        exchange.method = .GET;
        exchange.body = &.{};
        exchange.standard_headers.content_type = .default;
    }
    exchange.uri = next;
    return true;
}

/// Whether two URIs share a scheme, host, and effective port.
fn sameOrigin(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    var a_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    var b_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const a_host = (a.host orelse return false).toRaw(&a_buffer) catch return false;
    const b_host = (b.host orelse return false).toRaw(&b_buffer) catch return false;
    if (!std.ascii.eqlIgnoreCase(a_host, b_host)) return false;
    return effectivePort(a) == effectivePort(b);
}

fn effectivePort(uri: std.Uri) u16 {
    return uri.port orelse @as(u16, if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80);
}

/// The app's extra headers minus the ones that carry credentials, for a hop to
/// an origin they were not written for.
fn withoutCredentials(arena: std.mem.Allocator, headers: []const std.http.Header) ExchangeError![]const std.http.Header {
    var kept: std.ArrayList(std.http.Header) = .empty;
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
        if (std.ascii.eqlIgnoreCase(header.name, "proxy-authorization")) continue;
        try kept.append(arena, header);
    }
    return kept.items;
}

test "a redirect keeps credentials only within one origin" {
    const base = try std.Uri.parse("https://api.example.com/a");
    try std.testing.expect(sameOrigin(base, try std.Uri.parse("https://API.example.com:443/b")));
    try std.testing.expect(!sameOrigin(base, try std.Uri.parse("http://api.example.com/b")));
    try std.testing.expect(!sameOrigin(base, try std.Uri.parse("https://cdn.example.com/b")));
    try std.testing.expect(!sameOrigin(base, try std.Uri.parse("https://api.example.com:8443/b")));

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const stripped = try withoutCredentials(arena_state.allocator(), &.{
        .{ .name = "Cookie", .value = "session=1" },
        .{ .name = "X-Trace", .value = "7" },
        .{ .name = "Proxy-Authorization", .value = "secret" },
    });
    try std.testing.expectEqual(@as(usize, 1), stripped.len);
    try std.testing.expectEqualStrings("X-Trace", stripped[0].name);
}

/// Copy the response's headers out of the head buffer before it is invalidated.
fn copyHeaders(arena: std.mem.Allocator, head: std.http.Client.Response.Head) ExchangeError![]OutHeader {
    var out: std.ArrayList(OutHeader) = .empty;
    var iterator = head.iterateHeaders();
    while (iterator.next()) |header| {
        try out.append(arena, .{
            .name = try arena.dupe(u8, header.name),
            .value = try arena.dupe(u8, header.value),
        });
    }
    return out.items;
}

/// Map the glue-checked method tag to the standard library's method.
fn nativeMethod(method: @FieldType(Request, "method")) std.http.Method {
    return switch (method) {
        .connect => .CONNECT,
        .delete => .DELETE,
        .get => .GET,
        .head => .HEAD,
        .options => .OPTIONS,
        .patch => .PATCH,
        .post => .POST,
        .put => .PUT,
        .trace => .TRACE,
    };
}

/// Refuse header bytes that would be a protocol violation on the wire.
///
/// `std.http.Client` asserts these in safety builds, which would abort the
/// process on an app's typo; checking here turns that into an error the app
/// can print.
fn checkHeaderBytes(name: []const u8, value: []const u8) ExchangeError!void {
    if (name.len == 0) return error.InvalidHeader;
    if (std.mem.indexOfScalar(u8, name, ':') != null) return error.InvalidHeader;
    for ([_][]const u8{ name, value }) |field| {
        if (std.mem.indexOfAny(u8, field, "\r\n") != null) return error.InvalidHeader;
    }
}

/// Route a header the client emits itself into its override slot.
///
/// Returns true when the header was consumed as an override, so the caller
/// does not also append it and produce two copies on the wire.
fn overrideStandardHeader(
    headers: *std.http.Client.Request.Headers,
    name: []const u8,
    value: []const u8,
) ExchangeError!bool {
    inline for (standard_header_names, 0..) |candidate, index| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) {
            const slot = switch (index) {
                0 => &headers.host,
                1 => &headers.authorization,
                2 => &headers.user_agent,
                3 => &headers.connection,
                4 => &headers.accept_encoding,
                5 => &headers.content_type,
                else => unreachable,
            };
            slot.* = .{ .override = value };
            return true;
        }
    }
    return false;
}

/// Fold one of `std.http`'s many error sets into this file's.
///
/// `error.Canceled` passes through unchanged: `runWithDeadline` needs to see it
/// to tell its own expired timer, through `AutoCancel.check`, from a shutdown.
fn translate(err: anyerror) ExchangeError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        error.UriHostTooLong,
        => error.UnsupportedUri,
        error.CertificateBundleLoadFailure,
        error.TlsInitializationFailed,
        => error.TlsFailure,
        error.HttpChunkInvalid,
        error.HttpHeadersInvalid,
        error.HttpHeadersOversize,
        error.HttpConnectionHeaderUnsupported,
        error.HttpContentEncodingUnsupported,
        error.HttpHeaderContinuationsUnsupported,
        error.HttpTransferEncodingUnsupported,
        error.HttpRedirectLocationMissing,
        error.HttpRedirectLocationOversize,
        error.HttpRedirectLocationInvalid,
        error.TooManyHttpRedirects,
        error.RedirectRequiresResend,
        error.InvalidContentLength,
        error.CompressionUnsupported,
        error.DecompressionFailure,
        => error.MalformedResponse,
        else => error.NetworkFailure,
    };
}

/// Only an unnamed failure needs to carry a diagnostic string.
fn describe(err: anyerror) Failure {
    return switch (err) {
        error.BodyNotAllowed => .body_not_allowed,
        error.Canceled => .unavailable,
        error.InvalidHeader => .invalid_header,
        error.MalformedResponse => .malformed_response,
        error.NetworkFailure => .network_error,
        error.OutOfMemory => .out_of_memory,
        error.RedirectNotPermitted => .permission_denied,
        error.ResponseTooLarge => .response_too_large,
        error.Timeout => .timeout,
        error.TlsFailure => .tls_failure,
        error.UnsupportedUri => .unsupported_uri,
        else => .{ .other = @errorName(err) },
    };
}

/// Copy the response's headers into a Roc list Roc then owns.
fn toRocHeaders(roc_host: *abi.RocHost, headers: []const OutHeader) abi.RocList(HeaderPair) {
    if (headers.len == 0) return abi.RocList(HeaderPair).empty();
    const list = abi.RocList(HeaderPair).allocate(headers.len, roc_host);
    const elements = list.elements_ptr.?;
    for (headers, 0..) |header, index| {
        elements[index] = .{
            .name = abi.RocStr.fromSlice(header.name, roc_host),
            .value = abi.RocStr.fromSlice(header.value, roc_host),
        };
    }
    return list;
}

/// Echo the start of the body into the trace, with control bytes escaped.
///
/// This is what makes an HTTP trace readable: without it a failing fetch shows
/// only a byte count, and the difference between an API's JSON and its error
/// page is invisible. `scripts/all_tests.py` also reads this line to check that
/// the body a local server served is the body the host received.
fn tracePreview(body: []const u8) void {
    const shown = body[0..@min(body.len, trace_body_preview_bytes)];
    var buffer: [trace_body_preview_bytes * 2]u8 = undefined;
    var written: usize = 0;
    for (shown) |byte| {
        if (std.ascii.isPrint(byte)) {
            buffer[written] = byte;
            written += 1;
        } else {
            if (written + 1 >= buffer.len) break;
            buffer[written] = ' ';
            written += 1;
        }
    }
    std.log.info("[TASK] http body: {s}{s}", .{
        buffer[0..written],
        if (body.len > shown.len) "..." else "",
    });
}

test "every hosted method maps to the corresponding native method" {
    try std.testing.expectEqual(std.http.Method.CONNECT, nativeMethod(.connect));
    try std.testing.expectEqual(std.http.Method.DELETE, nativeMethod(.delete));
    try std.testing.expectEqual(std.http.Method.GET, nativeMethod(.get));
    try std.testing.expectEqual(std.http.Method.HEAD, nativeMethod(.head));
    try std.testing.expectEqual(std.http.Method.OPTIONS, nativeMethod(.options));
    try std.testing.expectEqual(std.http.Method.PATCH, nativeMethod(.patch));
    try std.testing.expectEqual(std.http.Method.POST, nativeMethod(.post));
    try std.testing.expectEqual(std.http.Method.PUT, nativeMethod(.put));
    try std.testing.expectEqual(std.http.Method.TRACE, nativeMethod(.trace));
}

test "exchange failure kinds retain their typed cause" {
    try std.testing.expect(describe(error.UnsupportedUri) == .unsupported_uri);
    try std.testing.expect(describe(error.BodyNotAllowed) == .body_not_allowed);
    try std.testing.expect(describe(error.InvalidHeader) == .invalid_header);
    try std.testing.expect(describe(error.TlsFailure) == .tls_failure);
    try std.testing.expect(describe(error.OutOfMemory) == .out_of_memory);
    try std.testing.expectEqualStrings("ExampleDiagnostic", describe(error.ExampleDiagnostic).other);
}

test "header bytes that would break the wire format are refused" {
    try checkHeaderBytes("Accept", "application/json");
    try std.testing.expectError(error.InvalidHeader, checkHeaderBytes("", "x"));
    try std.testing.expectError(error.InvalidHeader, checkHeaderBytes("Bad:Name", "x"));
    try std.testing.expectError(error.InvalidHeader, checkHeaderBytes("X", "a\r\nInjected: y"));
}

test "a header the client emits itself becomes an override" {
    var headers: std.http.Client.Request.Headers = .{};
    try std.testing.expect(try overrideStandardHeader(&headers, "User-Agent", "roc-ray"));
    try std.testing.expectEqualStrings("roc-ray", headers.user_agent.override);
    try std.testing.expect(!try overrideStandardHeader(&headers, "Accept", "application/json"));
}

test "standard library errors map to exchange failures" {
    try std.testing.expectEqual(error.Canceled, translate(error.Canceled));
    try std.testing.expectEqual(error.MalformedResponse, translate(error.HttpHeadersInvalid));
    try std.testing.expectEqual(error.UnsupportedUri, translate(error.UnsupportedUriScheme));
    try std.testing.expectEqual(error.TlsFailure, translate(error.CertificateBundleLoadFailure));
    try std.testing.expectEqual(error.NetworkFailure, translate(error.ConnectionRefused));
}

test "HTTP response admission distinguishes saturation from an unsupported limit" {
    var budget: ResponseBudget = .{};
    try std.testing.expectError(error.ResponseLimitUnsupported, budget.reserve(max_response_bytes + 1));
    const first = try budget.reserve(max_response_bytes);
    const second = try budget.reserve(max_response_bytes);
    try std.testing.expectError(error.Busy, budget.reserve(1));
    try std.testing.expectEqual(@as(usize, 0), try budget.reserve(0));

    budget.release(first);
    const next = try budget.reserve(max_response_bytes);
    budget.release(second);
    budget.release(next);
    try std.testing.expectEqual(@as(usize, 0), budget.reserved);
}

test "HTTP body collection admits exact and empty limits and refuses excess bytes" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);

    var empty = std.Io.Reader.fixed("");
    try readBoundedBody(&empty, std.testing.allocator, &body, 0);
    try std.testing.expectEqual(@as(usize, 0), body.capacity);

    var unadmitted = std.Io.Reader.fixed("a");
    try std.testing.expectError(error.ResponseTooLarge, readBoundedBody(&unadmitted, std.testing.allocator, &body, 0));
    try std.testing.expectEqual(@as(usize, 0), body.capacity);

    var exact = std.Io.Reader.fixed("abc");
    try readBoundedBody(&exact, std.testing.allocator, &body, 3);
    try std.testing.expectEqualStrings("abc", body.items);
    try std.testing.expectEqual(@as(usize, 3), body.capacity);

    body.clearRetainingCapacity();
    var excessive = std.Io.Reader.fixed("abcd");
    try std.testing.expectError(error.ResponseTooLarge, readBoundedBody(&excessive, std.testing.allocator, &body, 3));
    try std.testing.expectEqual(@as(usize, 3), body.capacity);
}

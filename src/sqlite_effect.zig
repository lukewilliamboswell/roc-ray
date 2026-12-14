//! The `Sqlite` effects: connections, prepared statements, and one query at a
//! time per connection.
//!
//! `host_native.zig` owns the phase guard and the Roc entry points; this file
//! owns the connections, the statement heap, the encoding of a result, and the
//! blocking work. Nothing here touches raylib.
//!
//! ## Threads
//!
//! SQLite itself runs on zio's blocking pool, never on the frame thread. The
//! calling coroutine parks in `join()`, so inside `Task.spawn!` the frame loop
//! keeps drawing while a query runs, and inside `init!` the frame thread waits.
//! The worker sees only host-owned bytes: bindings and SQL are copied out of
//! their Roc values before the job is spawned, and rows are encoded into plain
//! host buffers that become Roc values back on the frame thread. No Roc
//! allocator is ever reachable from a worker.
//!
//! One connection admits one operation at a time, through its own mutex. A
//! second task asking the same connection for work waits for the first to
//! finish -- delayed, never refused -- which is also what makes `close!` safe
//! against a query already in flight.
//!
//! ## Shutdown
//!
//! zio's `cancel` on a blocking task only sets a flag, and `join()` shields the
//! wait, so a query already running cannot be cancelled by the runtime: without
//! help, shutdown would block until it finished. `interruptAll` is that help.
//! It calls `sqlite3_interrupt` on every connection with an operation in
//! flight, which is safe from another thread and makes the step loop return
//! `SQLITE_INTERRUPT` promptly. The worker unwinds, the task resumes on the
//! cancelled path, and its result is dropped.
//!
//! ## Limits
//!
//! Eight connections and sixty-four statements, both fixed-capacity typed ARC
//! heaps. One result may hold a million cells and, by default, sixteen
//! megabytes of text and blob payload; the payload cap belongs to the
//! connection and is set when it is opened. Both caps are refusals rather than
//! truncations, because a result cut short decodes into wrong data instead of
//! into an error.

const std = @import("std");
const zio = @import("zio");

const abi = @import("roc_platform_abi.zig");
const host_resource = @import("host_resource.zig");
const confined_path = @import("confined_path.zig");
const sqlite_library = @import("sqlite_library.zig");

const RocHost = abi.RocHost;

/// Connections open at once. A `Database` costs a file descriptor and a page cache,
/// so this is deliberately small; an app that wants more should share one.
pub const max_connections: usize = 8;

/// Prepared statements alive at once, across every connection.
pub const max_statements: usize = 64;

/// Calls admitted to the blocking pool, including those still queued there.
pub const max_worker_jobs: usize = max_connections;
var pending_worker_jobs: usize = 0;

/// Cells one query may return. Guards the `cells` list, which is the part of a
/// result proportional to rows times columns rather than to payload bytes.
pub const max_result_cells: u64 = 1_000_000;

/// Upper bound for text and blob bytes, regardless of the connection options.
pub const max_result_payload_bytes: u64 = 64 * 1024 * 1024;

/// SQLite result codes this file needs by name. From sqlite3.h, whose numbering
/// is a compatibility guarantee.
const SQLITE_OK: c_int = 0;
const SQLITE_INTERNAL: c_int = 2;
const SQLITE_NOMEM: c_int = 7;
const SQLITE_INTERRUPT: c_int = 9;
const SQLITE_CANTOPEN: c_int = 14;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_MISUSE: c_int = 21;

/// The five column types returned by SQLite.
const COLUMN_INTEGER: c_int = 1;
const COLUMN_FLOAT: c_int = 2;
const COLUMN_TEXT: c_int = 3;
const COLUMN_BLOB: c_int = 4;
const COLUMN_NULL: c_int = 5;

/// Refusals the host makes on its own behalf. Negative because SQLite's own
/// result codes never are, so one number never means two things across the
/// boundary. The hosted adapter turns these into tagged outcomes.
pub const ERR_TOO_MANY_CONNECTIONS: i64 = -1;

/// Every statement slot is taken.
pub const ERR_TOO_MANY_STATEMENTS: i64 = -2;

/// The result passed a cell or payload cap, and was discarded rather than cut.
pub const ERR_RESULT_TOO_LARGE: i64 = -3;

/// One query string held more than one statement.
pub const ERR_MULTIPLE_STATEMENTS: i64 = -4;

/// A database path was invalid for a confined lookup.
pub const ERR_PATH_INVALID: i64 = -5;

/// The supplied directory handle cannot reach a filesystem root.
pub const ERR_PERMISSION_DENIED: i64 = -6;

/// The SQLite worker admission limit is reached.
pub const ERR_WORKER_POOL_FULL: i64 = -7;

/// One connection option exceeds the platform ceiling.
pub const ERR_LIMIT_EXCEEDS_MAX: i64 = -8;

/// A binding named a parameter the statement does not have.
pub const ERR_UNKNOWN_PARAMETER: i64 = -9;

/// A TEXT cell did not contain valid UTF-8.
pub const ERR_TEXT_NOT_UTF8: i64 = -10;

/// A column name did not contain valid UTF-8.
pub const ERR_COLUMN_NAME_NOT_UTF8: i64 = -11;

const stub_token = std.math.maxInt(u64);

extern fn rocray_sqlite_open(path: [*:0]const u8, mode: c_int, busy_timeout_ms: c_int, out_db: *?*anyopaque) c_int;
extern fn rocray_sqlite_close(db: ?*anyopaque) c_int;

/// SQLite's own `sqlite3_limit`, declared directly: it takes and returns plain
/// integers, so it needs no header, and changing the shim would mean a new
/// locked linker-input release.
extern fn sqlite3_limit(db: ?*anyopaque, id: c_int, new_value: c_int) c_int;

/// `SQLITE_LIMIT_ATTACHED` from `sqlite3.h`.
const SQLITE_LIMIT_ATTACHED: c_int = 7;

extern fn sqlite3_progress_handler(
    db: ?*anyopaque,
    operations: c_int,
    callback: ?*const fn (?*anyopaque) callconv(.c) c_int,
    context: ?*anyopaque,
) void;
extern fn rocray_sqlite_interrupt(db: ?*anyopaque) void;
extern fn rocray_sqlite_errmsg(db: ?*anyopaque) ?[*:0]const u8;
extern fn rocray_sqlite_extended_errcode(db: ?*anyopaque) c_int;
extern fn rocray_sqlite_changes(db: ?*anyopaque) i64;
extern fn rocray_sqlite_last_insert_rowid(db: ?*anyopaque) i64;
extern fn rocray_sqlite_prepare(db: ?*anyopaque, sql: [*:0]const u8, out_stmt: *?*anyopaque, out_tail_used: *c_int) c_int;
extern fn rocray_sqlite_finalize(stmt: ?*anyopaque) c_int;
extern fn rocray_sqlite_reset(stmt: ?*anyopaque) c_int;
extern fn rocray_sqlite_clear_bindings(stmt: ?*anyopaque) c_int;
extern fn rocray_sqlite_bind_index(stmt: ?*anyopaque, name: [*:0]const u8) c_int;
extern fn rocray_sqlite_bind_null(stmt: ?*anyopaque, index: c_int) c_int;
extern fn rocray_sqlite_bind_int64(stmt: ?*anyopaque, index: c_int, value: i64) c_int;
extern fn rocray_sqlite_bind_double(stmt: ?*anyopaque, index: c_int, value: f64) c_int;
extern fn rocray_sqlite_bind_text(stmt: ?*anyopaque, index: c_int, bytes: [*]const u8, len: i64) c_int;
extern fn rocray_sqlite_bind_blob(stmt: ?*anyopaque, index: c_int, bytes: *const anyopaque, len: i64) c_int;
extern fn rocray_sqlite_step(stmt: ?*anyopaque) c_int;
extern fn rocray_sqlite_column_count(stmt: ?*anyopaque) c_int;
extern fn rocray_sqlite_column_name(stmt: ?*anyopaque, index: c_int) ?[*:0]const u8;
extern fn rocray_sqlite_column_type(stmt: ?*anyopaque, index: c_int) c_int;
extern fn rocray_sqlite_column_int64(stmt: ?*anyopaque, index: c_int) i64;
extern fn rocray_sqlite_column_double(stmt: ?*anyopaque, index: c_int) f64;
extern fn rocray_sqlite_column_blob(stmt: ?*anyopaque, index: c_int) ?*const anyopaque;
extern fn rocray_sqlite_column_text(stmt: ?*anyopaque, index: c_int) ?*const anyopaque;
extern fn rocray_sqlite_column_bytes(stmt: ?*anyopaque, index: c_int) c_int;
extern fn rocray_sqlite_exec(db: ?*anyopaque, sql: [*:0]const u8) c_int;

/// Admits one operation per connection at a time.
///
/// Not `std.Io.Mutex`: locking one needs an `Io`, and a worker on the blocking
/// pool is an ordinary OS thread outside any coroutine, with no business
/// touching zio's. Yield-spinning is the honest cost of that -- a second task
/// querying the same connection occupies a pool thread until the first
/// finishes. Contention on one connection is the uncommon case, the pool has
/// other threads, and the frame thread is never the one spinning.
///
/// It is needed even though serialized threading mode already serializes
/// SQLite's own state: two threads sharing one statement would still interleave
/// their bindings and steps into each other's results, and `sqlite3_close_v2`
/// must not run while another thread is inside `sqlite3_step`.
const ConnectionLock = struct {
    held: std.atomic.Value(bool) = .init(false),

    fn lock(self: *ConnectionLock) void {
        while (self.held.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *ConnectionLock) void {
        self.held.store(false, .release);
    }
};

/// One open connection.
///
/// `mutex` admits one operation at a time; `in_flight` is what shutdown reads
/// to decide whether this connection needs interrupting. `db` becomes null
/// after an explicit `close!`, so a later call through the same handle is a
/// misuse rather than a call into freed memory.
pub const DbResource = struct {
    db: ?*anyopaque,
    mutex: ConnectionLock,
    in_flight: bool,
    control: ConnectionLock = .{},
    max_result_bytes: u64,

    /// The operation lock has already been acquired. Publish a stable handle
    /// for shutdown to interrupt without waiting for the SQLite operation.
    fn beginOperation(self: *DbResource, result: *Result) ?*anyopaque {
        self.control.lock();
        defer self.control.unlock();
        if (shutting_down.load(.acquire)) {
            result.failWith(SQLITE_INTERRUPT, "SQLite is shutting down");
            return null;
        }
        const db = self.db orelse {
            result.failWith(SQLITE_MISUSE, "database handle is closed");
            return null;
        };
        self.in_flight = true;
        return db;
    }

    fn finishOperation(self: *DbResource) void {
        self.control.lock();
        defer self.control.unlock();
        self.in_flight = false;
    }
};

/// One prepared statement, and the connection it belongs to.
///
/// The token rather than a pointer: if the connection's slot has been reused
/// the generation will not match, so the statement resolves to nothing instead
/// of reaching a different database.
pub const StmtResource = struct {
    stmt: ?*anyopaque,
    db_token: u64,
    owner: ?struct { db: *u64, roc_host: *RocHost } = null,
};

fn writeU64Token(payload: *u64, token: u64) void {
    payload.* = token;
}

fn readU64Token(payload: *const u64) u64 {
    return payload.*;
}

fn destroyDb(resource: *DbResource) void {
    if (resource.db) |db| {
        _ = rocray_sqlite_close(db);
        resource.db = null;
    }
}

fn destroyStmt(resource: *StmtResource) void {
    if (resource.stmt) |stmt| {
        _ = rocray_sqlite_finalize(stmt);
        resource.stmt = null;
    }
    if (resource.owner) |owner| {
        abi.decrefBoxWith(@ptrCast(owner.db), @alignOf(u64), false, null, owner.roc_host);
        resource.owner = null;
    }
}

/// The connection heap's type. Its capacity is the connection bound.
pub const DbHeap = host_resource.HostResourceHeap(u64, DbResource, max_connections, .sqlite_db, writeU64Token, readU64Token, destroyDb);
/// The statement heap's type. Its capacity is the statement bound.
pub const StmtHeap = host_resource.HostResourceHeap(u64, StmtResource, max_statements, .sqlite_stmt, writeU64Token, readU64Token, destroyStmt);

/// Every open connection. Registered with `host_native.zig`'s dealloc routing,
/// retirement drain, and shutdown.
pub var db_heap: DbHeap = .{};

/// Every prepared statement, drained before connections so a connection does
/// not linger as a zombie waiting on one.
pub var stmt_heap: StmtHeap = .{};

/// Whether this effect holds SQLite (see `sqlite_library.zig`). Set by the
/// first connection, so the hold is taken once and not per connection.
var initialized: std.atomic.Value(bool) = .init(false);
/// Two workers can open their first connections at once. One takes the hold.
var initializing: ConnectionLock = .{};
var shutting_down: std.atomic.Value(bool) = .init(false);
var pending_opens: usize = 0;
var pending_prepares: usize = 0;

/// Bring SQLite up for the app's connections. Idempotent, and cheap after
/// the first call.
pub fn initialize() bool {
    if (initialized.load(.acquire)) return true;
    initializing.lock();
    defer initializing.unlock();
    if (initialized.load(.acquire)) return true;
    if (!sqlite_library.hold()) return false;
    initialized.store(true, .release);
    return true;
}

/// Give up the app's hold on SQLite, after every connection is closed.
///
/// This does not shut SQLite down while an Observatory recording still holds
/// it: the writer thread is inside SQLite until the recording ends, which is
/// after this.
pub fn shutdown() void {
    std.debug.assert(pending_opens == 0 and pending_prepares == 0 and pending_worker_jobs == 0);
    if (initialized.swap(false, .acq_rel)) sqlite_library.release();
    shutting_down.store(false, .release);
}

/// Interrupt every query still running, so shutdown does not wait on one.
///
/// Safe to call from the frame thread while workers are inside SQLite: this is
/// exactly the use `sqlite3_interrupt` is documented for, and serialized
/// threading mode is what makes it safe without further argument.
pub fn interruptAll() void {
    shutting_down.store(true, .release);
    const Interrupter = struct {
        fn call(resource: *DbResource) void {
            resource.control.lock();
            defer resource.control.unlock();
            if (resource.in_flight) {
                if (resource.db) |db| rocray_sqlite_interrupt(db);
            }
        }
    };
    db_heap.forEach(Interrupter.call);
}

const BindingValue = union(enum) {
    nil,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

/// One binding, copied out of Roc memory for a worker.
const BindingBytes = struct {
    name: [:0]const u8,
    value: BindingValue,
};

const ByteRange = struct {
    start: usize,
    len: usize,

    fn slice(self: ByteRange, bytes: []const u8) []const u8 {
        return bytes[self.start..][0..self.len];
    }
};

/// A worker-owned value. Offsets address validated text or arbitrary blob bytes.
const Cell = union(enum) {
    nil,
    integer: i64,
    real: f64,
    text: ByteRange,
    blob: ByteRange,
};

const TextLocation = struct { row: u64 = 0, column: u64 = 0 };

/// What a worker filled in, and what the frame thread turns into Roc values.
const Result = struct {
    allocator: std.mem.Allocator,
    err: i64 = 0,
    message: std.ArrayList(u8),
    names: std.ArrayList(ByteRange),
    name_bytes: std.ArrayList(u8),
    cells: std.ArrayList(Cell),
    payload: std.ArrayList(u8),
    bad_text: TextLocation = .{},
    row_count: u64 = 0,
    changes: i64 = 0,
    last_insert_rowid: i64 = 0,

    fn init(allocator: std.mem.Allocator) Result {
        return .{
            .allocator = allocator,
            .message = .empty,
            .names = .empty,
            .name_bytes = .empty,
            .cells = .empty,
            .payload = .empty,
        };
    }

    fn deinit(self: *Result) void {
        self.message.deinit(self.allocator);
        self.names.deinit(self.allocator);
        self.name_bytes.deinit(self.allocator);
        self.cells.deinit(self.allocator);
        self.payload.deinit(self.allocator);
    }

    /// Record a failure, discarding whatever partial rows were collected.
    ///
    /// Partial rows are dropped rather than delivered because a result cut
    /// short is wrong data, not an error an app can see.
    fn fail(self: *Result, code: i64, db: ?*anyopaque) void {
        self.err = code;
        self.names.clearRetainingCapacity();
        self.name_bytes.clearRetainingCapacity();
        self.cells.clearRetainingCapacity();
        self.payload.clearRetainingCapacity();
        self.row_count = 0;
        self.message.clearRetainingCapacity();
        if (db) |handle| {
            if (rocray_sqlite_errmsg(handle)) |text| {
                self.message.appendSlice(self.allocator, std.mem.span(text)) catch {};
            }
        }
    }

    fn failWith(self: *Result, code: i64, text: []const u8) void {
        self.err = code;
        self.names.clearRetainingCapacity();
        self.name_bytes.clearRetainingCapacity();
        self.cells.clearRetainingCapacity();
        self.payload.clearRetainingCapacity();
        self.row_count = 0;
        self.message.clearRetainingCapacity();
        self.message.appendSlice(self.allocator, text) catch {};
    }
};

/// Everything one blocking job needs, and everything it produced.
const Job = struct {
    resource: *DbResource,
    /// Set for `run_stmt!`: an already-compiled statement the job must not
    /// finalize, only reset.
    borrowed_stmt: ?*anyopaque,
    /// Set for `run_once!` and `exec_script!`: SQL the job compiles itself.
    sql: ?[:0]const u8,
    bindings: []const BindingBytes,
    script: bool,
    result: *Result,
};

/// Run one job on a blocking-pool thread.
fn runBlocking(job: *Job) void {
    const resource = job.resource;
    resource.mutex.lock();
    defer resource.mutex.unlock();

    const db = resource.beginOperation(job.result) orelse return;
    defer resource.finishOperation();

    if (job.script) {
        const sql = job.sql.?;
        if (rocray_sqlite_exec(db, sql.ptr) != SQLITE_OK) {
            job.result.fail(@intCast(rocray_sqlite_extended_errcode(db)), db);
        }
        return;
    }

    var owned_stmt: ?*anyopaque = null;
    defer if (owned_stmt) |stmt| {
        _ = rocray_sqlite_finalize(stmt);
    };

    const stmt = job.borrowed_stmt orelse blk: {
        const sql = job.sql.?;
        var compiled: ?*anyopaque = null;
        var tail_used: c_int = 0;
        if (rocray_sqlite_prepare(db, sql.ptr, &compiled, &tail_used) != SQLITE_OK) {
            job.result.fail(@intCast(rocray_sqlite_extended_errcode(db)), db);
            if (compiled) |partial| _ = rocray_sqlite_finalize(partial);
            return;
        }
        if (compiled == null) {
            // An empty or comment-only statement compiles to nothing. Treat it
            // as a query that returned no rows rather than as an error.
            return;
        }
        if (tail_used != 0) {
            _ = rocray_sqlite_finalize(compiled);
            job.result.failWith(ERR_MULTIPLE_STATEMENTS, "more than one statement in this query");
            return;
        }
        owned_stmt = compiled;
        break :blk compiled;
    };

    // A borrowed statement carries whatever the previous run left bound, so
    // clear it: a binding list that names fewer parameters this time must not
    // silently reuse the last run's values.
    if (job.borrowed_stmt != null) {
        _ = rocray_sqlite_clear_bindings(stmt);
        _ = rocray_sqlite_reset(stmt);
    }
    defer if (job.borrowed_stmt != null) {
        _ = rocray_sqlite_reset(stmt);
    };

    if (!bindAll(job, stmt, db)) return;
    collectRows(job, stmt, db);
}

/// Bind parameters by exact name before stepping the statement.
fn bindAll(job: *Job, stmt: ?*anyopaque, db: ?*anyopaque) bool {
    for (job.bindings) |binding| {
        const index = if (std.mem.indexOfScalar(u8, binding.name, 0) == null)
            rocray_sqlite_bind_index(stmt, binding.name.ptr)
        else
            0;
        if (index == 0) {
            job.result.failWith(ERR_UNKNOWN_PARAMETER, binding.name);
            return false;
        }
        const rc = switch (binding.value) {
            .nil => rocray_sqlite_bind_null(stmt, index),
            .integer => |value| rocray_sqlite_bind_int64(stmt, index, value),
            .real => |value| rocray_sqlite_bind_double(stmt, index, value),
            .text => |bytes| rocray_sqlite_bind_text(stmt, index, bytes.ptr, @intCast(bytes.len)),
            .blob => |bytes| if (bytes.len == 0)
                rocray_sqlite_bind_blob(stmt, index, @ptrCast(&empty_blob), 0)
            else
                rocray_sqlite_bind_blob(stmt, index, @ptrCast(bytes.ptr), @intCast(bytes.len)),
        };
        if (rc != SQLITE_OK) {
            job.result.fail(@intCast(rocray_sqlite_extended_errcode(db)), db);
            return false;
        }
    }
    return true;
}

/// A zero-length blob still needs a non-null pointer to bind.
var empty_blob: u8 = 0;

/// Step the statement to completion, encoding every row.
fn collectRows(job: *Job, stmt: ?*anyopaque, db: ?*anyopaque) void {
    const result = job.result;
    const ncols: usize = @intCast(@max(rocray_sqlite_column_count(stmt), 0));

    var wrote_names = false;
    while (true) {
        const rc = rocray_sqlite_step(stmt);
        if (rc == SQLITE_DONE) break;
        if (rc != SQLITE_ROW) {
            result.fail(@intCast(rocray_sqlite_extended_errcode(db)), db);
            return;
        }

        // Column names come from the first row rather than from the prepared
        // statement, so a query whose result set is empty carries no names and
        // costs nothing.
        if (!wrote_names) {
            var column: usize = 0;
            while (column < ncols) : (column += 1) {
                const name = rocray_sqlite_column_name(stmt, @intCast(column)) orelse {
                    result.failWith(SQLITE_NOMEM, "SQLite did not provide the column name");
                    return;
                };
                const text = std.mem.span(name);
                if (!std.unicode.utf8ValidateSlice(text)) {
                    result.bad_text.column = column;
                    result.failWith(ERR_COLUMN_NAME_NOT_UTF8, "");
                    return;
                }
                const start = result.name_bytes.items.len;
                result.name_bytes.appendSlice(result.allocator, text) catch return outOfMemory(result);
                result.names.append(result.allocator, .{ .start = start, .len = text.len }) catch return outOfMemory(result);
            }
            wrote_names = true;
        }

        if (result.cells.items.len + ncols > max_result_cells) {
            result.failWith(ERR_RESULT_TOO_LARGE, "query returned more cells than the platform will deliver");
            return;
        }

        var column: usize = 0;
        while (column < ncols) : (column += 1) {
            const cell = encodeCell(result, stmt, @intCast(column), job.resource.max_result_bytes) orelse return;
            result.cells.append(result.allocator, cell) catch return outOfMemory(result);
        }
        result.row_count += 1;
    }

    result.changes = rocray_sqlite_changes(db);
    result.last_insert_rowid = rocray_sqlite_last_insert_rowid(db);
}

/// Encode a column, validating text before retaining its bytes.
fn encodeCell(result: *Result, stmt: ?*anyopaque, column: c_int, max_payload: u64) ?Cell {
    const kind = rocray_sqlite_column_type(stmt, column);
    return switch (kind) {
        COLUMN_INTEGER => .{ .integer = rocray_sqlite_column_int64(stmt, column) },
        COLUMN_FLOAT => .{ .real = rocray_sqlite_column_double(stmt, column) },
        COLUMN_TEXT, COLUMN_BLOB => cell: {
            const raw = if (kind == COLUMN_TEXT)
                rocray_sqlite_column_text(stmt, column)
            else
                rocray_sqlite_column_blob(stmt, column);
            const size: usize = @intCast(@max(rocray_sqlite_column_bytes(stmt, column), 0));
            if (size > max_payload - result.payload.items.len) {
                result.failWith(ERR_RESULT_TOO_LARGE, "query returned more text and blob bytes than this connection will deliver");
                break :cell null;
            }
            const bytes = if (raw) |pointer| @as([*]const u8, @ptrCast(pointer))[0..size] else no_bytes: {
                if (size != 0 or kind == COLUMN_TEXT) {
                    result.failWith(SQLITE_NOMEM, "SQLite did not provide the cell bytes");
                    break :cell null;
                }
                // An empty SQLite BLOB is represented by a null pointer.
                break :no_bytes &.{};
            };
            if (kind == COLUMN_TEXT and !std.unicode.utf8ValidateSlice(bytes)) {
                result.bad_text = .{ .row = result.row_count, .column = @intCast(column) };
                result.failWith(ERR_TEXT_NOT_UTF8, "");
                break :cell null;
            }
            const range: ByteRange = .{ .start = result.payload.items.len, .len = size };
            result.payload.appendSlice(result.allocator, bytes) catch {
                outOfMemory(result);
                break :cell null;
            };
            break :cell if (kind == COLUMN_TEXT) .{ .text = range } else .{ .blob = range };
        },
        COLUMN_NULL => .nil,
        else => unknown: {
            result.failWith(SQLITE_INTERNAL, "SQLite returned an unknown column type");
            break :unknown null;
        },
    };
}

fn outOfMemory(result: *Result) void {
    result.failWith(ERR_RESULT_TOO_LARGE, "not enough memory to hold this result");
}

/// The allocator every worker buffer uses.
///
/// Deliberately not the Roc host's: that one may be wrapped in the allocation
/// meter, whose counters assume everything Roc allocates runs on the frame
/// thread. These buffers are host-owned, never become Roc allocations, and are
/// freed before the effect returns.
fn workerAllocator() std.mem.Allocator {
    return std.heap.smp_allocator;
}

/// Where waiting work can run for the current application phase.
pub const Execution = union(enum) {
    startup,
    pool: *zio.Runtime,
    unavailable,

    // Called only on the frame thread. Hold the slot until the worker has
    // joined, including during shutdown. No input copies outlive the slot.
    fn reserve(self: Execution) bool {
        if (self != .pool) return true;
        if (pending_worker_jobs == max_worker_jobs) return false;
        pending_worker_jobs += 1;
        return true;
    }

    fn release(self: Execution) void {
        if (self == .pool) pending_worker_jobs -= 1;
    }
};

fn dispatch(execution: Execution, comptime work: anytype, args: anytype, result: *Result) void {
    switch (execution) {
        .startup => @call(.auto, work, args),
        .unavailable => result.failWith(SQLITE_INTERRUPT, "SQLite worker runtime is unavailable"),
        .pool => |runtime| {
            var blocking = runtime.spawnBlocking(work, args) catch |err| {
                switch (err) {
                    error.RuntimeShutdown => result.failWith(SQLITE_INTERRUPT, "SQLite worker runtime is shutting down"),
                    else => result.failWith(SQLITE_NOMEM, "SQLite worker could not be allocated"),
                }
                return;
            };
            blocking.join();
        },
    }
}

/// The token handed back when there is no resource to hand back.
///
/// Roc still builds a `Database` or `Statement` from it and later drops it, so it needs a
/// refcount word in front like any other handle. Token zero decodes to nothing,
/// which is what makes every call through it a misuse rather than a wild
/// pointer.
const InvalidHandleBox = extern struct {
    refcount: isize = 0,
    token: u64 = 0,
};

var invalid_handle_box: InvalidHandleBox = .{};

fn invalidHandle() *u64 {
    return &invalid_handle_box.token;
}

/// Copy a Roc string into a NUL-terminated host buffer.
///
/// SQLite's C interface wants a terminator a `Str` does not carry, and the copy
/// also means the worker is not reading Roc memory while the frame thread runs.
fn dupeZ(allocator: std.mem.Allocator, text: abi.RocStr) ?[:0]const u8 {
    return allocator.dupeSentinel(u8, text.asSlice(), 0) catch null;
}

/// Copy every binding out of Roc memory, so a worker can read them.
fn copyBindings(
    allocator: std.mem.Allocator,
    list: abi.RocList(abi.HostSqlite_run_stmtArg1),
) ?[]BindingBytes {
    const items = list.items();
    const copied = allocator.alloc(BindingBytes, items.len) catch return null;
    var filled: usize = 0;
    for (items) |binding| {
        copied[filled] = copyBinding(allocator, binding) catch {
            freeBindings(allocator, copied[0..filled]);
            allocator.free(copied);
            return null;
        };
        filled += 1;
    }
    return copied;
}

fn copyBinding(allocator: std.mem.Allocator, binding: abi.HostSqlite_run_stmtArg1) !BindingBytes {
    const name = try allocator.dupeSentinel(u8, binding.name.asSlice(), 0);
    errdefer allocator.free(name);
    const value = binding.value;
    return .{
        .name = name,
        .value = switch (value.tag) {
            .Null => .nil,
            .Integer => .{ .integer = value.payload_integer() },
            .Real => .{ .real = value.payload_real() },
            .String => .{ .text = try allocator.dupe(u8, value.payload_string().asSlice()) },
            .Bytes => .{ .blob = try allocator.dupe(u8, value.payload_bytes().items()) },
        },
    };
}

fn freeBindings(allocator: std.mem.Allocator, bindings: []const BindingBytes) void {
    for (bindings) |binding| {
        allocator.free(binding.name);
        switch (binding.value) {
            .text, .blob => |bytes| allocator.free(bytes),
            else => {},
        }
    }
}

/// A finished operation with nothing to report but whether it failed.
///
/// SQLite's own result codes are what `err` carries, so the code stays numeric
/// here and `host_native` turns it into the effect's closed error union. The
/// host's own refusals use the negative `ERR_*` codes above, which SQLite
/// never produces.
pub const StatusOutcome = struct {
    err: i64,
    message: abi.RocStr,
};

/// A finished operation that opened a connection.
pub const OpenOutcome = struct {
    err: i64,
    message: abi.RocStr,
    db: *u64,
    limit: ?abi.HostSqlite_openErrLimitExceedsMax = null,
};

/// A finished operation that compiled a statement.
pub const PrepareOutcome = struct {
    err: i64,
    message: abi.RocStr,
    stmt: *u64,
};

/// A finished query. Roc allocations are made only after the worker joins.
pub const QueryOutcome = struct {
    err: i64,
    message: abi.RocStr,
    bad_text: TextLocation = .{},
    rows: abi.HostSqlite_run_stmtOk = .{
        .names = .empty(),
        .row_count = 0,
        .cells = .empty(),
        .changes = 0,
        .last_insert_rowid = 0,
    },
};

fn toRocQuery(roc_host: *RocHost, result: *const Result) QueryOutcome {
    if (result.err != 0) return .{
        .err = result.err,
        .message = abi.RocStr.fromSlice(result.message.items, roc_host),
        .bad_text = result.bad_text,
    };
    const names = abi.RocList(abi.RocStr).allocate(result.names.items.len, roc_host);
    for (result.names.items, 0..) |range, index| {
        names.elements_ptr.?[index] = abi.RocStr.fromSlice(range.slice(result.name_bytes.items), roc_host);
    }
    const cells = abi.RocList(abi.HostSqlite_run_stmtOkCells).allocate(result.cells.items.len, roc_host);
    for (result.cells.items, 0..) |cell, index| {
        const RocCell = abi.HostSqlite_run_stmtOkCells;
        cells.elements_ptr.?[index] = switch (cell) {
            .nil => abiValue(RocCell, .Null, "null", {}),
            .integer => |value| abiValue(RocCell, .Integer, "integer", value),
            .real => |value| abiValue(RocCell, .Real, "real", value),
            .text => |range| abiValue(RocCell, .String, "string", abi.RocStr.fromSlice(range.slice(result.payload.items), roc_host)),
            .blob => |range| abiValue(RocCell, .Bytes, "bytes", abi.RocListWith(u8, false).fromSlice(range.slice(result.payload.items), roc_host)),
        };
    }
    return .{
        .err = 0,
        .message = .empty(),
        .rows = .{
            .names = names,
            .row_count = result.row_count,
            .cells = cells,
            .changes = result.changes,
            .last_insert_rowid = result.last_insert_rowid,
        },
    };
}

/// Construct a value using the generated storage on both ABI widths.
fn abiValue(comptime T: type, comptime tag: abi.HostSqlite_run_stmtOkCellsTag, comptime field: []const u8, value: anytype) T {
    var result: T = std.mem.zeroes(T);
    result.tag = tag;
    if (@TypeOf(value) != void) {
        if (@sizeOf(usize) == 4) {
            const payload: *@TypeOf(value) = @ptrCast(@alignCast(&result.payload));
            payload.* = value;
        } else {
            @field(result.payload, field) = value;
        }
    }
    return result;
}

fn toRocStatus(roc_host: *RocHost, result: *const Result) StatusOutcome {
    return .{
        .err = result.err,
        .message = abi.RocStr.fromSlice(result.message.items, roc_host),
    };
}

fn immediateQuery(roc_host: *RocHost, code: i64, text: []const u8) QueryOutcome {
    return .{ .err = code, .message = abi.RocStr.fromSlice(text, roc_host) };
}

/// Open modes as understood by the locked SQLite C shim.
pub const Mode = enum(c_int) { read_write_create = 0, read_write = 1, read_only = 2 };

const memory_path = ":memory:";

fn stopIfShuttingDown(_: ?*anyopaque) callconv(.c) c_int {
    // An interrupt requested just before SQLite begins running a statement
    // has no effect on that statement. The progress hook covers that window.
    return @intFromBool(shutting_down.load(.acquire));
}

/// The frame thread borrows this target until `open` copies its paths.
pub const OpenTarget = union(enum) {
    memory,
    disk: struct { root: []const u8, prefix: []const u8, path: []const u8 },
};

const OpenJob = struct {
    const Target = union(enum) {
        memory,
        disk: struct { root: []const u8, path: []const u8 },
    };

    target: Target,
    mode: Mode,
    busy_timeout_ms: c_int,
    result: *Result,
    handle: ?*anyopaque = null,

    fn run(self: *OpenJob) void {
        const result = self.result;
        if (shutting_down.load(.acquire)) {
            result.failWith(SQLITE_INTERRUPT, "SQLite is shutting down");
            return;
        }
        if (!initialize()) {
            result.failWith(SQLITE_MISUSE, "SQLite could not be initialized");
            return;
        }

        const allocator = result.allocator;
        const path = self.resolve(allocator) catch |err| {
            switch (err) {
                error.PathInvalid => result.failWith(ERR_PATH_INVALID, "database path is not permitted beneath its directory"),
                error.NotGranted => result.failWith(ERR_PERMISSION_DENIED, "database directory handle has no authority"),
                else => result.failWith(SQLITE_CANTOPEN, "the directory for this database could not be opened"),
            }
            return;
        };
        defer allocator.free(path);

        var handle: ?*anyopaque = null;
        const rc = rocray_sqlite_open(path.ptr, @backingInt(self.mode), self.busy_timeout_ms, &handle);
        if (rc != SQLITE_OK) {
            result.fail(@intCast(rc), handle);
            if (handle) |failed| _ = rocray_sqlite_close(failed);
            return;
        }

        // SQLite opens one file beneath the granted root. ATTACH must never
        // extend that authority to another file.
        _ = sqlite3_limit(handle, SQLITE_LIMIT_ATTACHED, 0);
        sqlite3_progress_handler(handle, 1000, stopIfShuttingDown, null);
        self.handle = handle;
    }

    fn resolve(self: *const OpenJob, allocator: std.mem.Allocator) ![:0]u8 {
        const file = switch (self.target) {
            .memory => return allocator.dupeSentinel(u8, memory_path, 0),
            .disk => |file| file,
        };
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const dir = try confined_path.openRoot(io, file.root, false);
        defer dir.close(io);
        const create = self.mode == .read_write_create;
        const resolved = try confined_path.checkedPath(io, file.root, dir, file.path, create, allocator);
        defer allocator.free(resolved);
        return allocator.dupeSentinel(u8, resolved, 0);
    }
};

fn openFailure(roc_host: *RocHost, code: i64, message: []const u8) OpenOutcome {
    return .{ .err = code, .message = abi.RocStr.fromSlice(message, roc_host), .db = invalidHandle() };
}

fn openLimit(requested: u64, max: u64) OpenOutcome {
    return .{ .err = ERR_LIMIT_EXCEEDS_MAX, .message = .empty(), .db = invalidHandle(), .limit = .{ .requested = requested, .max = max } };
}

/// Open a connection within a reservation made before its filesystem work.
pub fn open(
    roc_host: *RocHost,
    execution: Execution,
    target: OpenTarget,
    mode: Mode,
    busy_timeout_ms: u64,
    max_result_bytes: u64,
) OpenOutcome {
    if (max_result_bytes > max_result_payload_bytes) {
        return openLimit(max_result_bytes, max_result_payload_bytes);
    }
    if (busy_timeout_ms > std.math.maxInt(c_int)) {
        return openLimit(busy_timeout_ms, std.math.maxInt(c_int));
    }
    if (db_heap.active() + pending_opens >= max_connections) {
        return openFailure(roc_host, ERR_TOO_MANY_CONNECTIONS, "too many open database connections");
    }
    if (!execution.reserve()) return openFailure(roc_host, ERR_WORKER_POOL_FULL, "");
    defer execution.release();
    pending_opens += 1;
    defer pending_opens -= 1;

    const allocator = workerAllocator();
    const owned: OpenJob.Target = switch (target) {
        .memory => .memory,
        .disk => |file| copied: {
            const root = allocator.dupe(u8, file.root) catch
                return openFailure(roc_host, SQLITE_NOMEM, "not enough memory to copy this database directory");
            const path = (if (file.prefix.len == 0)
                allocator.dupe(u8, file.path)
            else
                std.mem.concat(allocator, u8, &.{ file.prefix, "/", file.path })) catch {
                allocator.free(root);
                return openFailure(roc_host, SQLITE_NOMEM, "not enough memory to copy this database path");
            };
            break :copied .{ .disk = .{ .root = root, .path = path } };
        },
    };
    defer if (owned == .disk) {
        allocator.free(owned.disk.root);
        allocator.free(owned.disk.path);
    };

    var result = Result.init(allocator);
    defer result.deinit();
    var job = OpenJob{
        .target = owned,
        .mode = mode,
        .busy_timeout_ms = @intCast(busy_timeout_ms),
        .result = &result,
    };
    dispatch(execution, OpenJob.run, .{&job}, &result);
    if (result.err != 0) return openFailure(roc_host, result.err, result.message.items);

    const stored = db_heap.insert(0, .{
        .db = job.handle.?,
        .mutex = .{},
        .in_flight = false,
        .max_result_bytes = max_result_bytes,
    }) orelse unreachable; // reserved before dispatch
    return .{ .err = 0, .message = abi.RocStr.empty(), .db = stored };
}

/// Explicitly close a connection on a worker.
pub fn close(
    roc_host: *RocHost,
    execution: Execution,
    db_arg: *u64,
) StatusOutcome {
    if (db_arg.* == stub_token) return .{ .err = ERR_PERMISSION_DENIED, .message = .empty() };
    const resource = db_heap.get(db_arg.*) orelse return .{
        .err = SQLITE_MISUSE,
        .message = abi.RocStr.fromSlice("database handle is closed", roc_host),
    };

    if (!execution.reserve()) return .{ .err = ERR_WORKER_POOL_FULL, .message = .empty() };
    defer execution.release();
    var result = Result.init(workerAllocator());
    defer result.deinit();
    const Closer = struct {
        fn run(db_resource: *DbResource, outcome: *Result) void {
            db_resource.mutex.lock();
            defer db_resource.mutex.unlock();
            db_resource.control.lock();
            const db = db_resource.db;
            db_resource.db = null;
            db_resource.control.unlock();
            if (db) |handle| {
                const rc = rocray_sqlite_close(handle);
                if (rc != SQLITE_OK) outcome.err = @intCast(rc);
            }
        }
    };
    dispatch(execution, Closer.run, .{ resource, &result }, &result);
    return toRocStatus(roc_host, &result);
}

const PrepareJob = struct {
    resource: *DbResource,
    sql: [:0]const u8,
    result: *Result,
    statement: ?*anyopaque = null,

    fn run(self: *PrepareJob) void {
        const resource = self.resource;
        resource.mutex.lock();
        defer resource.mutex.unlock();
        const db = resource.beginOperation(self.result) orelse return;
        defer resource.finishOperation();

        var compiled: ?*anyopaque = null;
        var tail_used: c_int = 0;
        if (rocray_sqlite_prepare(db, self.sql.ptr, &compiled, &tail_used) != SQLITE_OK) {
            self.result.fail(@intCast(rocray_sqlite_extended_errcode(db)), db);
            if (compiled) |partial| _ = rocray_sqlite_finalize(partial);
            return;
        }
        if (tail_used != 0) {
            if (compiled) |extra| _ = rocray_sqlite_finalize(extra);
            self.result.failWith(ERR_MULTIPLE_STATEMENTS, "more than one statement in this query");
            return;
        }
        self.statement = compiled;
    }
};

fn prepareFailure(roc_host: *RocHost, code: i64, message: []const u8) PrepareOutcome {
    return .{ .err = code, .message = abi.RocStr.fromSlice(message, roc_host), .stmt = invalidHandle() };
}

/// Compile a statement on a worker within a reserved statement slot.
pub fn prepare(
    roc_host: *RocHost,
    execution: Execution,
    db_arg: *u64,
    sql_arg: abi.RocStr,
) PrepareOutcome {
    if (db_arg.* == stub_token) return prepareFailure(roc_host, ERR_PERMISSION_DENIED, "");
    const resource = db_heap.get(db_arg.*) orelse
        return prepareFailure(roc_host, SQLITE_MISUSE, "database handle is closed");
    if (stmt_heap.active() + pending_prepares >= max_statements) {
        return prepareFailure(roc_host, ERR_TOO_MANY_STATEMENTS, "too many prepared statements");
    }
    if (!execution.reserve()) return prepareFailure(roc_host, ERR_WORKER_POOL_FULL, "");
    defer execution.release();
    pending_prepares += 1;
    defer pending_prepares -= 1;

    const allocator = workerAllocator();
    const sql = dupeZ(allocator, sql_arg) orelse
        return prepareFailure(roc_host, SQLITE_NOMEM, "not enough memory to prepare this statement");
    defer allocator.free(sql);

    var result = Result.init(allocator);
    defer result.deinit();
    var job = PrepareJob{ .resource = resource, .sql = sql, .result = &result };
    dispatch(execution, PrepareJob.run, .{&job}, &result);
    if (result.err != 0) return prepareFailure(roc_host, result.err, result.message.items);

    // A statement can dispatch after the application drops its Db. Keep the
    // connection slot live while a statement can give its worker a pointer.
    abi.increfBox(@ptrCast(db_arg), 1);
    const stored = stmt_heap.insert(0, .{
        .stmt = job.statement,
        .db_token = db_arg.*,
        .owner = .{ .db = db_arg, .roc_host = roc_host },
    }) orelse unreachable; // reserved before dispatch
    return .{ .err = 0, .message = abi.RocStr.empty(), .stmt = stored };
}

/// `Statement.execute!` / `Statement.query!`: run an already-compiled statement.
pub fn runStmt(
    roc_host: *RocHost,
    execution: Execution,
    stmt_arg: *u64,
    bindings_arg: abi.RocList(abi.HostSqlite_run_stmtArg1),
) QueryOutcome {
    const allocator = workerAllocator();

    if (stmt_arg.* == stub_token) return immediateQuery(roc_host, ERR_PERMISSION_DENIED, "");
    const stmt_resource = stmt_heap.get(stmt_arg.*) orelse
        return immediateQuery(roc_host, @intCast(SQLITE_MISUSE), "statement handle is closed");
    const stmt = stmt_resource.stmt orelse
        return immediateQuery(roc_host, @intCast(SQLITE_MISUSE), "statement handle is closed");
    const resource = db_heap.get(stmt_resource.db_token) orelse
        return immediateQuery(roc_host, @intCast(SQLITE_MISUSE), "database handle is closed");

    if (!execution.reserve()) return immediateQuery(roc_host, ERR_WORKER_POOL_FULL, "");
    defer execution.release();
    const bindings = copyBindings(allocator, bindings_arg) orelse
        return immediateQuery(roc_host, @intCast(SQLITE_NOMEM), "not enough memory to bind this statement");
    defer {
        freeBindings(allocator, bindings);
        allocator.free(bindings);
    }

    var result = Result.init(allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = stmt,
        .sql = null,
        .bindings = bindings,
        .script = false,
        .result = &result,
    };
    dispatch(execution, runBlocking, .{&job}, &result);
    return toRocQuery(roc_host, &result);
}

/// `Database.execute!` / `Database.query!`: compile, run and finalize in one call.
pub fn runOnce(
    roc_host: *RocHost,
    execution: Execution,
    db_arg: *u64,
    sql_arg: abi.RocStr,
    bindings_arg: abi.RocList(abi.HostSqlite_run_stmtArg1),
) QueryOutcome {
    const allocator = workerAllocator();

    if (db_arg.* == stub_token) return immediateQuery(roc_host, ERR_PERMISSION_DENIED, "");
    const resource = db_heap.get(db_arg.*) orelse
        return immediateQuery(roc_host, @intCast(SQLITE_MISUSE), "database handle is closed");

    if (!execution.reserve()) return immediateQuery(roc_host, ERR_WORKER_POOL_FULL, "");
    defer execution.release();
    const sql = dupeZ(allocator, sql_arg) orelse
        return immediateQuery(roc_host, @intCast(SQLITE_NOMEM), "not enough memory to run this query");
    defer allocator.free(sql);

    const bindings = copyBindings(allocator, bindings_arg) orelse
        return immediateQuery(roc_host, @intCast(SQLITE_NOMEM), "not enough memory to bind this query");
    defer {
        freeBindings(allocator, bindings);
        allocator.free(bindings);
    }

    var result = Result.init(allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = sql,
        .bindings = bindings,
        .script = false,
        .result = &result,
    };
    dispatch(execution, runBlocking, .{&job}, &result);
    return toRocQuery(roc_host, &result);
}

/// `Database.execute_script!`: run every statement in a script.
pub fn execScript(
    roc_host: *RocHost,
    execution: Execution,
    db_arg: *u64,
    sql_arg: abi.RocStr,
) StatusOutcome {
    const allocator = workerAllocator();

    if (db_arg.* == stub_token) return .{ .err = ERR_PERMISSION_DENIED, .message = .empty() };
    const resource = db_heap.get(db_arg.*) orelse return .{
        .err = @intCast(SQLITE_MISUSE),
        .message = abi.RocStr.fromSlice("database handle is closed", roc_host),
    };

    if (!execution.reserve()) return .{ .err = ERR_WORKER_POOL_FULL, .message = .empty() };
    defer execution.release();
    const sql = dupeZ(allocator, sql_arg) orelse return .{
        .err = @intCast(SQLITE_NOMEM),
        .message = abi.RocStr.fromSlice("not enough memory to run this script", roc_host),
    };
    defer allocator.free(sql);

    var result = Result.init(allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = sql,
        .bindings = &.{},
        .script = true,
        .result = &result,
    };
    dispatch(execution, runBlocking, .{&job}, &result);
    return toRocStatus(roc_host, &result);
}

/// Open a scratch in-memory database for a test, straight through the heaps.
///
/// Real slots and a real SQLite, not a zeroed stand-in: a heap test built on
/// `std.mem.zeroes` makes every incref and decref a no-op, so it cannot fail
/// when a refcount is wrong, which is the only thing worth testing here.
fn testOpenMemory() !*u64 {
    try std.testing.expect(initialize());
    var handle: ?*anyopaque = null;
    try std.testing.expectEqual(SQLITE_OK, rocray_sqlite_open(":memory:", 0, 1000, &handle));
    return db_heap.insert(0, .{
        .db = handle,
        .mutex = .{},
        .in_flight = false,
        .max_result_bytes = 1024 * 1024,
    }) orelse return error.HeapFull;
}

fn testPrepare(db_token: u64, sql: [*:0]const u8) !*u64 {
    const resource = db_heap.get(db_token).?;
    var compiled: ?*anyopaque = null;
    var tail: c_int = 0;
    try std.testing.expectEqual(SQLITE_OK, rocray_sqlite_prepare(resource.db, sql, &compiled, &tail));
    return stmt_heap.insert(0, .{ .stmt = compiled, .db_token = db_token }) orelse return error.HeapFull;
}

test "a connection and its statement are destroyed in either release order" {
    defer {
        stmt_heap.deinitAll();
        db_heap.deinitAll();
    }

    // Statement released first, then the connection.
    {
        const db = try testOpenMemory();
        const stmt = try testPrepare(db.*, "SELECT 1");
        const stmt_resource = stmt_heap.get(stmt.*).?;
        const db_resource = db_heap.get(db.*).?;

        stmt_heap.deinitAll();
        try std.testing.expect(stmt_resource.stmt == null);
        try std.testing.expect(db_resource.db != null);

        db_heap.deinitAll();
        try std.testing.expect(db_resource.db == null);
    }

    // Connection released first. close_v2 leaves it a zombie until the
    // statement goes, so this must not crash and must still finalize.
    {
        const db = try testOpenMemory();
        const stmt = try testPrepare(db.*, "SELECT 1");
        const stmt_resource = stmt_heap.get(stmt.*).?;
        const db_resource = db_heap.get(db.*).?;

        db_heap.deinitAll();
        try std.testing.expect(db_resource.db == null);

        stmt_heap.deinitAll();
        try std.testing.expect(stmt_resource.stmt == null);
    }
}

test "a statement token does not resolve in the connection heap" {
    defer {
        stmt_heap.deinitAll();
        db_heap.deinitAll();
    }
    const db = try testOpenMemory();
    const stmt = try testPrepare(db.*, "SELECT 1");

    // Kinds 10 and 11 are distinct, so neither token is meaningful in the
    // other's heap even though both are plain u64s.
    try std.testing.expect(db_heap.get(stmt.*) == null);
    try std.testing.expect(stmt_heap.get(db.*) == null);
    try std.testing.expect(db_heap.get(0) == null);
    try std.testing.expect(stmt_heap.get(0) == null);
}

test "a released connection token stops resolving" {
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    const token = db.*;
    try std.testing.expect(db_heap.get(token) != null);
    db_heap.deinitAll();
    try std.testing.expect(db_heap.get(token) == null);
}

test "the connection heap saturates at its capacity" {
    defer db_heap.deinitAll();
    var opened: usize = 0;
    while (opened < max_connections) : (opened += 1) {
        _ = try testOpenMemory();
    }
    try std.testing.expectEqual(max_connections, db_heap.active());

    try std.testing.expect(initialize());
    var extra: ?*anyopaque = null;
    try std.testing.expectEqual(SQLITE_OK, rocray_sqlite_open(":memory:", 0, 1000, &extra));
    defer _ = rocray_sqlite_close(extra);
    try std.testing.expect(db_heap.insert(0, .{
        .db = extra,
        .mutex = .{},
        .in_flight = false,
        .max_result_bytes = 0,
    }) == null);
}

test "the statement heap saturates at its capacity" {
    defer {
        stmt_heap.deinitAll();
        db_heap.deinitAll();
    }
    const db = try testOpenMemory();
    var prepared: usize = 0;
    while (prepared < max_statements) : (prepared += 1) {
        _ = try testPrepare(db.*, "SELECT 1");
    }
    try std.testing.expectEqual(max_statements, stmt_heap.active());

    const resource = db_heap.get(db.*).?;
    var compiled: ?*anyopaque = null;
    var tail: c_int = 0;
    try std.testing.expectEqual(SQLITE_OK, rocray_sqlite_prepare(resource.db, "SELECT 1", &compiled, &tail));
    defer _ = rocray_sqlite_finalize(compiled);
    try std.testing.expect(stmt_heap.insert(0, .{ .stmt = compiled, .db_token = db.* }) == null);
}

test "a query encodes every column type into cells and one payload" {
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    const resource = db_heap.get(db.*).?;

    var setup = Result.init(std.testing.allocator);
    defer setup.deinit();
    var setup_job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = "CREATE TABLE t(i INTEGER, r REAL, s TEXT, b BLOB, n); INSERT INTO t VALUES (7, 1.5, 'hi', x'0102', NULL)",
        .bindings = &.{},
        .script = true,
        .result = &setup,
    };
    runBlocking(&setup_job);
    try std.testing.expectEqual(@as(i64, 0), setup.err);

    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = "SELECT i, r, s, b, n FROM t",
        .bindings = &.{},
        .script = false,
        .result = &result,
    };
    runBlocking(&job);

    try std.testing.expectEqual(@as(i64, 0), result.err);
    try std.testing.expectEqual(@as(u64, 1), result.row_count);
    try std.testing.expectEqual(@as(usize, 5), result.names.items.len);
    for (result.names.items, [_][]const u8{ "i", "r", "s", "b", "n" }) |name, expected| {
        try std.testing.expectEqualStrings(expected, name.slice(result.name_bytes.items));
    }
    try std.testing.expectEqual(@as(usize, 5), result.cells.items.len);

    try std.testing.expectEqual(Cell{ .integer = 7 }, result.cells.items[0]);
    try std.testing.expectEqual(Cell{ .real = 1.5 }, result.cells.items[1]);
    try std.testing.expectEqualStrings("hi", result.cells.items[2].text.slice(result.payload.items));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, result.cells.items[3].blob.slice(result.payload.items));
    try std.testing.expectEqual(Cell.nil, result.cells.items[4]);
}

test "malformed text rejects the complete result with its position" {
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    const resource = db_heap.get(db.*).?;
    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = "SELECT 1, 'valid' UNION ALL SELECT 2, CAST(x'ff' AS TEXT)",
        .bindings = &.{},
        .script = false,
        .result = &result,
    };
    runBlocking(&job);
    try std.testing.expectEqual(ERR_TEXT_NOT_UTF8, result.err);
    try std.testing.expectEqual(TextLocation{ .row = 1, .column = 1 }, result.bad_text);
    try std.testing.expectEqual(@as(usize, 0), result.cells.items.len);
}

test "worker saturation refuses an open and releases its capacity" {
    const runtime = try zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .enable_main_executor = true,
    });
    defer runtime.deinit();
    const execution: Execution = .{ .pool = runtime };
    var reserved: usize = 0;
    defer while (reserved > 0) : (reserved -= 1) execution.release();
    while (reserved < max_worker_jobs) : (reserved += 1) try std.testing.expect(execution.reserve());

    var env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.freestanding() };
    var host = abi.makeRocHost(&env);
    const refused = open(&host, execution, .memory, .read_write_create, 0, 0);
    defer refused.message.decref(&host);
    try std.testing.expectEqual(ERR_WORKER_POOL_FULL, refused.err);
    try std.testing.expectEqual(@as(usize, 0), pending_opens);

    execution.release();
    reserved -= 1;
    try std.testing.expect(execution.reserve());
    reserved += 1;
}

test "worker unavailability does not run a waiting SQLite operation inline" {
    const Operation = struct {
        fn run(called: *bool) void {
            called.* = true;
        }
    };
    var called = false;
    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    dispatch(.unavailable, Operation.run, .{&called}, &result);
    try std.testing.expect(!called);
    try std.testing.expectEqual(@as(i64, SQLITE_INTERRUPT), result.err);
}

test "a zero result limit permits only empty text and blob payloads" {
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    const resource = db_heap.get(db.*).?;
    resource.max_result_bytes = 0;
    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = "SELECT '', x'', 7",
        .bindings = &.{},
        .script = false,
        .result = &result,
    };
    runBlocking(&job);
    try std.testing.expectEqual(@as(i64, 0), result.err);
    try std.testing.expectEqual(@as(u64, 1), result.row_count);
    try std.testing.expectEqual(@as(usize, 0), result.payload.items.len);

    job.sql = "SELECT 'one byte would be too many'";
    runBlocking(&job);
    try std.testing.expectEqual(ERR_RESULT_TOO_LARGE, result.err);
    try std.testing.expectEqual(@as(u64, 0), result.row_count);
    try std.testing.expectEqual(@as(usize, 0), result.cells.items.len);
}

test "a payload cap refuses the result rather than truncating it" {
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    const resource = db_heap.get(db.*).?;
    // Room for the first row's text and not the second's.
    resource.max_result_bytes = 3;

    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = "SELECT 'aa' UNION ALL SELECT 'bbbb'",
        .bindings = &.{},
        .script = false,
        .result = &result,
    };
    runBlocking(&job);

    try std.testing.expectEqual(ERR_RESULT_TOO_LARGE, result.err);
    // Nothing partial survives: a result cut short would decode into wrong
    // data rather than into an error.
    try std.testing.expectEqual(@as(u64, 0), result.row_count);
    try std.testing.expectEqual(@as(usize, 0), result.cells.items.len);
    try std.testing.expectEqual(@as(usize, 0), result.payload.items.len);
}

test "a multi-statement query is refused rather than half run" {
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    const resource = db_heap.get(db.*).?;

    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = "SELECT 1; SELECT 2",
        .bindings = &.{},
        .script = false,
        .result = &result,
    };
    runBlocking(&job);
    try std.testing.expectEqual(ERR_MULTIPLE_STATEMENTS, result.err);
}

test "a binding that names no parameter is refused" {
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    const resource = db_heap.get(db.*).?;

    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    const bindings = [_]BindingBytes{.{
        .name = ":nope",
        .value = .{ .integer = 1 },
    }};
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = "SELECT :real_one",
        .bindings = &bindings,
        .script = false,
        .result = &result,
    };
    runBlocking(&job);
    // A typo in a parameter name reads as an empty result if it is ignored, so
    // it is an error instead.
    try std.testing.expectEqual(ERR_UNKNOWN_PARAMETER, result.err);
    try std.testing.expectEqualStrings(":nope", result.message.items);
}

test "a closed connection answers misuse rather than reaching freed memory" {
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    const resource = db_heap.get(db.*).?;
    _ = rocray_sqlite_close(resource.db);
    resource.db = null;

    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    var job = Job{
        .resource = resource,
        .borrowed_stmt = null,
        .sql = "SELECT 1",
        .bindings = &.{},
        .script = false,
        .result = &result,
    };
    runBlocking(&job);
    try std.testing.expectEqual(@as(i64, SQLITE_MISUSE), result.err);
}

test "shutdown refuses new SQLite work on an idle connection" {
    defer shutdown();
    defer db_heap.deinitAll();
    const db = try testOpenMemory();
    var result = Result.init(std.testing.allocator);
    defer result.deinit();
    var job = Job{
        .resource = db_heap.get(db.*).?,
        .borrowed_stmt = null,
        .sql = "SELECT 1",
        .bindings = &.{},
        .script = false,
        .result = &result,
    };

    interruptAll();
    runBlocking(&job);
    try std.testing.expectEqual(@as(i64, SQLITE_INTERRUPT), result.err);
    try std.testing.expectEqual(@as(u64, 0), result.row_count);
}

test "a prepared statement can be run twice with different bindings" {
    defer {
        stmt_heap.deinitAll();
        db_heap.deinitAll();
    }
    const db = try testOpenMemory();
    const resource = db_heap.get(db.*).?;
    const stmt = try testPrepare(db.*, "SELECT :n + 1 AS answer");
    const stmt_resource = stmt_heap.get(stmt.*).?;

    for ([_]i64{ 1, 41 }) |input| {
        var result = Result.init(std.testing.allocator);
        defer result.deinit();
        const bindings = [_]BindingBytes{.{
            .name = ":n",
            .value = .{ .integer = input },
        }};
        var job = Job{
            .resource = resource,
            .borrowed_stmt = stmt_resource.stmt,
            .sql = null,
            .bindings = &bindings,
            .script = false,
            .result = &result,
        };
        runBlocking(&job);
        try std.testing.expectEqual(@as(i64, 0), result.err);
        try std.testing.expectEqual(@as(u64, 1), result.row_count);
        try std.testing.expectEqual(input + 1, result.cells.items[0].integer);
    }
}

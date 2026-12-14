//! SQLite's process-wide state, and who in the host is using it.
//!
//! `sqlite3_shutdown` frees state every connection shares: the page cache,
//! the allocator and the mutexes. SQLite allows it only when no connection is
//! open and no other thread is inside the library, and a later call that
//! initializes SQLite again rebuilds that state under any thread still in it.
//!
//! The host has two users. The app's `Sqlite` effect opens connections on
//! worker threads and is torn down with the app's other resources. The
//! Observatory writer keeps its own connection on its own thread until the
//! recording ends, which is after that teardown, because teardown is
//! recorded. So neither may shut SQLite down for the other: each holds the
//! library for as long as it may call into it, and the state is released
//! when the last holder lets go.
//!
//! Nothing else in the host calls `sqlite3_initialize` or `sqlite3_shutdown`.

const std = @import("std");

extern fn rocray_sqlite_init() c_int;
extern fn rocray_sqlite_shutdown() void;

const SQLITE_OK: c_int = 0;

/// Guards `holders` and the two calls it decides. A holder takes it once when
/// it starts and once when it ends, so a yield-spin is enough, and it needs
/// no `Io`: a holder may be an OS thread outside any coroutine.
var guard: std.atomic.Value(bool) = .init(false);
var holders: usize = 0;

fn lock() void {
    while (guard.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
}

fn unlock() void {
    guard.store(false, .release);
}

/// Take a hold on SQLite, bringing it up for the first holder. False means
/// SQLite could not be initialized, and no hold was taken.
///
/// Pair every true result with one `release`, made after the holder's last
/// connection is closed and its last thread has left SQLite.
pub fn hold() bool {
    lock();
    defer unlock();
    if (holders == 0 and rocray_sqlite_init() != SQLITE_OK) return false;
    holders += 1;
    return true;
}

/// Give up one hold. The last one out releases SQLite's process-wide state.
pub fn release() void {
    lock();
    defer unlock();
    std.debug.assert(holders > 0);
    holders -= 1;
    if (holders == 0) rocray_sqlite_shutdown();
}

/// How many holds are out. For tests and assertions.
pub fn holderCount() usize {
    lock();
    defer unlock();
    return holders;
}

extern fn rocray_sqlite_open(path: [*:0]const u8, mode: c_int, busy_timeout_ms: c_int, out_db: *?*anyopaque) c_int;
extern fn rocray_sqlite_close(db: ?*anyopaque) c_int;
extern fn rocray_sqlite_exec(db: ?*anyopaque, sql: [*:0]const u8) c_int;

test "SQLite stays up until its last holder lets go" {
    const before = holderCount();
    try std.testing.expect(hold());
    try std.testing.expect(hold());
    try std.testing.expectEqual(before + 2, holderCount());

    // The second holder's connection outlives the first holder, as the
    // Observatory writer's outlives the app's connections.
    var db: ?*anyopaque = null;
    try std.testing.expectEqual(SQLITE_OK, rocray_sqlite_open(":memory:", 0, 0, &db));
    try std.testing.expectEqual(SQLITE_OK, rocray_sqlite_exec(db, "CREATE TABLE kept(value INTEGER); INSERT INTO kept VALUES (1);"));

    release();
    try std.testing.expectEqual(before + 1, holderCount());
    try std.testing.expectEqual(SQLITE_OK, rocray_sqlite_exec(db, "INSERT INTO kept SELECT value + 1 FROM kept; SELECT count(*) FROM kept;"));

    try std.testing.expectEqual(SQLITE_OK, rocray_sqlite_close(db));
    release();
    try std.testing.expectEqual(before, holderCount());
}

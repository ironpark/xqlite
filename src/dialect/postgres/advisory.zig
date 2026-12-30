//! PostgreSQL's advisory locks: pg_advisory_lock(), pg_try_advisory_lock()
//! and their _shared and _xact_ forms, pg_advisory_unlock(),
//! pg_advisory_unlock_shared() and pg_advisory_unlock_all(), of one bigint
//! or two integers; pg_locks shows them (catalog_views.zig).
//!
//! How often the session took each is peers.State's; which session has a
//! lock, and the waiting, is the server's (peers.Peers). A connection of
//! no server is alone: it is granted every lock at once.

const std = @import("std");
const timeout = @import("timeout.zig");
const int = @import("../../sql/sqlite_int.zig");
const typing = @import("../../sql/typing.zig");
const api = @import("../../vdbe/api.zig");
const aux = @import("../../vdbe/aux.zig");
const dfunc = @import("../func.zig");
const integer = @import("integer.zig");
const peers = @import("peers.zig");

const Mem = dfunc.Mem;
const Context = dfunc.Context;
const Ctx = typing.Ctx;
const Expr = int.Expr;
const Key = peers.Key;
const Mode = peers.Mode;

/// Not of a view while trusted_schema is off: a database read is not to
/// lock out the sessions of a server.
const options: dfunc.Options = .{ .unsafe = true };

const What = struct {
    kind: enum { lock, try_lock, unlock },
    mode: Mode,
    owner: peers.State.Owner = .session,
};

/// Each of one bigint and of two integers.
const locks = [_]struct { [:0]const u8, What }{
    .{ "pg_advisory_lock", .{ .kind = .lock, .mode = .exclusive } },
    .{ "pg_advisory_lock_shared", .{ .kind = .lock, .mode = .shared } },
    .{ "pg_try_advisory_lock", .{ .kind = .try_lock, .mode = .exclusive } },
    .{ "pg_try_advisory_lock_shared", .{ .kind = .try_lock, .mode = .shared } },
    .{ "pg_advisory_xact_lock", .{ .kind = .lock, .mode = .exclusive, .owner = .transaction } },
    .{ "pg_advisory_xact_lock_shared", .{ .kind = .lock, .mode = .shared, .owner = .transaction } },
    .{ "pg_try_advisory_xact_lock", .{ .kind = .try_lock, .mode = .exclusive, .owner = .transaction } },
    .{ "pg_try_advisory_xact_lock_shared", .{ .kind = .try_lock, .mode = .shared, .owner = .transaction } },
    .{ "pg_advisory_unlock", .{ .kind = .unlock, .mode = .exclusive } },
    .{ "pg_advisory_unlock_shared", .{ .kind = .unlock, .mode = .shared } },
};

pub const functions = blk: {
    var defs: []const int.FuncDef = &.{};
    for (locks) |l| defs = defs ++ dfunc.overloads(l[0], &.{ 1, 2 }, options, dfunc.bind(lockFunc, .{l[1]}));
    break :blk defs[0..defs.len].* ++ [_]int.FuncDef{
        dfunc.scalar("pg_advisory_unlock_all", 0, options, unlockAllFunc),
        dfunc.scalar("xq_pg_locks", 0, .{ .unsafe = true, .direct_only = true }, locksFunc),
    };
};

/// The types of the results (typing.zig).
pub fn resultType(name: []const u8) ?typing.Ret {
    if (std.mem.eql(u8, name, "pg_advisory_unlock_all")) return .{ .named = "void" };
    for (locks) |l| if (std.mem.eql(u8, name, l[0])) return .{ .named = if (l[1].kind == .lock) "void" else "boolean" };
    return null;
}

/// PostgreSQL's choice of the function by its arguments, for call `e` of
/// `name` (overload.zig): one that is a bigint, or two that are integers;
/// a parameter of no type is one and a string read as one. Null: another
/// function.
pub fn call(c: *Ctx, e: *Expr, name: []const u8, items: []int.ExprListItem) typing.Error!?bool {
    for (locks) |l| {
        if (std.mem.eql(u8, name, l[0])) break;
    } else return null;
    // (Another number of arguments did not resolve.)
    if (items.len != 1 and items.len != 2) return false;
    const want: integer.Width = if (items.len == 1) .int8 else .int4;
    var changed = false;
    for (items) |*item| changed = try integer.typeArgument(c, e, item, want) or changed;
    return changed;
}

fn lockFunc(ctx: *Context, argv: []*Mem, what: What) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const db = api.contextDbHandle(ctx);
    const key: Key = if (argv.len == 1)
        .ofBigint(integer.argument(ctx, argv[0], .int8) orelse return)
    else
        .ofPair(@intCast(integer.argument(ctx, argv[0], .int4) orelse return), @intCast(integer.argument(ctx, argv[1], .int4) orelse return));
    const s = &db.xq.postgres.peers;
    if (what.kind == .unlock) {
        const held = s.unlock(key, what.mode);
        if (!held) if (ctx.vdbe) |v| aux.addNotice(v, .{
            .level = .warning,
            .sqlstate = "01000".*,
            .fields = .{ .message = switch (what.mode) {
                .exclusive => "you don't own a lock of type ExclusiveLock",
                .shared => "you don't own a lock of type ShareLock",
            } },
        });
        return api.resultInt64(ctx, @intFromBool(held));
    }
    var arena: std.heap.ArenaAllocator = .init(db.gpa);
    defer arena.deinit();
    var detail: []const u8 = "";
    const got = s.lock(db, arena.allocator(), key, what.mode, what.owner, if (what.kind == .lock) .{ .ms = waitTime(db) } else .no, &detail);
    switch (got) {
        .granted, .busy => if (what.kind == .lock) api.resultText(ctx, "", .static) else api.resultInt64(ctx, @intFromBool(got == .granted)),
        .timeout => if (timeout.expired(db))
            api.resultErrorState(ctx, .of("57014"), "canceling statement due to statement timeout")
        else
            api.resultErrorState(ctx, .of("55P03"), "canceling statement due to lock timeout"),
        .canceled => api.resultErrorState(ctx, .of("57014"), "canceling statement due to user request"),
        .deadlock => api.resultErrorFields(ctx, .of("40P01"), .{ .message = "deadlock detected", .detail = detail, .hint = "See server log for query details." }),
        .gone => api.resultErrorState(ctx, .of("08006"), "connection to client lost"),
        .stopping => api.resultErrorState(ctx, .of("57P01"), "terminating connection due to administrator command"),
        .no_memory => api.resultErrorNomem(ctx),
    }
}

/// How long a lock is waited for in milliseconds: lock_timeout, or what
/// statement_timeout leaves of the statement if that is less; 0: no limit.
fn waitTime(db: *const int.Sqlite3) u32 {
    const ms = timeout.lockTimeout(db);
    const us = timeout.left(db);
    if (us == std.math.maxInt(i64)) return ms;
    const left: u32 = @intCast(std.math.clamp(@divFloor(us, 1000) + 1, 1, std.math.maxInt(u32)));
    return if (ms == 0) left else @min(ms, left);
}

fn unlockAllFunc(ctx: *Context, _: []*Mem) void {
    api.contextDbHandle(ctx).xq.postgres.peers.unlockAll();
    api.resultText(ctx, "", .static);
}

/// xq_pg_locks(): the advisory locks held and waited for, of every
/// session, as a JSON array of objects (pg_locks' columns).
fn locksFunc(ctx: *Context, _: []*Mem) void {
    const db = api.contextDbHandle(ctx);
    var arena: std.heap.ArenaAllocator = .init(db.gpa);
    defer arena.deinit();
    writeLocks(db, arena.allocator(), ctx) catch api.resultErrorNomem(ctx);
}

fn writeLocks(db: *int.Sqlite3, a: std.mem.Allocator, ctx: *Context) error{OutOfMemory}!void {
    const s = &db.xq.postgres.peers;
    var all: std.ArrayList(peers.Lock) = .empty;
    if (s.peers) |p| {
        try all.appendSlice(a, try p.vtable.locks(p.ctx, a));
    } else {
        const pid = @import("catalog_funcs.zig").backendPid(db);
        var it = s.locks.keyIterator();
        while (it.next()) |k| try all.append(a, .{ .key = k.key, .mode = k.mode, .pid = pid, .granted = true });
    }
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (all.items, 0..) |l, i| {
        if (i > 0) try out.append(a, ',');
        try out.print(a, "{{\"classid\":{d},\"objid\":{d},\"objsubid\":{d},\"pid\":{d},\"mode\":\"{s}\",\"granted\":{}", .{ l.key.classid, l.key.objid, l.key.objsubid, l.pid, l.mode.name(), l.granted });
        if (l.since) |us| {
            try out.appendSlice(a, ",\"waitstart\":\"");
            try @import("cursor.zig").timestamp(a, &out, us);
            try out.appendSlice(a, "+00\"");
        }
        try out.append(a, '}');
    }
    try out.append(a, ']');
    api.resultText(ctx, out.items, .transient);
}

// ================================================================== tests

test "pg: advisory locks of a connection alone" {
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.postgres});
    var c: @import("../../sql/sql_test.zig").Conn = undefined;
    try c.open();
    defer c.close();
    @import("../../sql/main.zig").setDialect(c.db, .postgres);
    // Counted: unlocked as often as locked.
    try c.expectRows("SELECT pg_advisory_lock(5) IS NULL, pg_try_advisory_lock(5), pg_try_advisory_lock_shared(5)", "0|1|1\n");
    try c.expectRows("SELECT pg_advisory_unlock(5), pg_advisory_unlock(5), pg_advisory_unlock(5), pg_advisory_unlock_shared(5)", "1|1|0|1\n");
    // A bigint and two integers are other keys.
    try c.expectRows("SELECT pg_try_advisory_lock((1::bigint << 32) | 2), pg_advisory_unlock(1, 2), pg_advisory_unlock((1::bigint << 32) | 2)", "1|0|1\n");
    // The transaction's end with it, the session's do not.
    try c.exec("SELECT pg_advisory_xact_lock(1), pg_advisory_lock(2)");
    try c.expectRows("SELECT objid, mode, granted FROM pg_locks", "2|ExclusiveLock|1\n");
    try c.exec("BEGIN; SELECT pg_advisory_xact_lock(1); SAVEPOINT s; SELECT pg_advisory_xact_lock(3), pg_advisory_xact_lock(1)");
    try c.expectRows("SELECT count(*) FROM pg_locks", "3\n");
    try c.exec("ROLLBACK TO s");
    try c.expectRows("SELECT objid FROM pg_locks ORDER BY 1", "1\n2\n");
    try c.exec("SELECT pg_advisory_xact_lock_shared(4); RELEASE s");
    try c.expectRows("SELECT locktype, database, classid, objid, objsubid, mode FROM pg_locks ORDER BY objid", "advisory|5|0|1|1|ExclusiveLock\nadvisory|5|0|2|1|ExclusiveLock\nadvisory|5|0|4|1|ShareLock\n");
    try c.exec("COMMIT");
    try c.expectRows("SELECT objid FROM pg_locks", "2\n");
    try c.exec("DISCARD ALL");
    try c.expectRows("SELECT count(*) FROM pg_locks", "0\n");
    // NULL and what is no integer.
    try c.expectRows("SELECT pg_advisory_lock(NULL) IS NULL, pg_try_advisory_lock(1, NULL) IS NULL, pg_try_advisory_lock('7'), pg_typeof(pg_advisory_unlock_all()), pg_typeof(pg_advisory_unlock(7))", "1|1|1|void|boolean\n");
    try c.expectError("SELECT pg_advisory_lock('x')", "invalid input syntax for type bigint: \"x\"");
    try c.expectError("SELECT pg_advisory_lock(1.5)", "function pg_advisory_lock(numeric) does not exist\nHINT:  No function matches the given name and argument types. You might need to add explicit type casts.");
    try c.expectError("SELECT pg_try_advisory_lock(1::bigint, 2)", "function pg_try_advisory_lock(bigint, integer) does not exist\nHINT:  No function matches the given name and argument types. You might need to add explicit type casts.");
    try c.expectError("SELECT pg_advisory_lock()", "function pg_advisory_lock() does not exist\nHINT:  No function matches the given name and argument types. You might need to add explicit type casts.");
}

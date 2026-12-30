//! What the sessions of one PostgreSQL server share beside the database:
//! the advisory locks (advisory.zig) and the notifications of LISTEN and
//! NOTIFY (notify.zig).
//!
//! The engine knows its own connection only. Whoever runs several of them
//! as the sessions of a server gives each a `Peers` (Db.setPeers(); the
//! wire server's src/server/pg/Hub.zig): the table of the locks, the
//! queue of the notifications, the waiting. No code of a network or a
//! thread is here. A connection without one (the embedded library, the
//! shell) is alone: its locks are its own, granted at once, and nobody
//! hears its notifications.
//!
//! State is what one connection holds and has pending: how often it took
//! each lock, for the session and for the transaction, and the
//! notifications and LISTENs of the open transaction, which take effect
//! when it commits. Each is of the savepoint it was made in (its level,
//! savepoints() then), as PostgreSQL's are of a subtransaction.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const pg_state = @import("state.zig");

const Allocator = std.mem.Allocator;
const Sqlite3 = int.Sqlite3;

// ============================================================== interface

/// An advisory lock's key, as pg_locks shows it: a bigint's halves, or
/// two integers. The two are different spaces (objsubid).
pub const Key = struct {
    classid: u32,
    objid: u32,
    objsubid: u16,

    pub fn ofBigint(v: i64) Key {
        const u: u64 = @bitCast(v);
        return .{ .classid = @truncate(u >> 32), .objid = @truncate(u), .objsubid = 1 };
    }

    pub fn ofPair(a: i32, b: i32) Key {
        return .{ .classid = @bitCast(a), .objid = @bitCast(b), .objsubid = 2 };
    }
};

pub const Mode = enum {
    shared,
    exclusive,

    /// The name of the lock mode in PostgreSQL's messages and pg_locks.
    pub fn name(m: Mode) []const u8 {
        return switch (m) {
            .shared => "ShareLock",
            .exclusive => "ExclusiveLock",
        };
    }

    /// Whether two sessions may not hold a lock in these modes at once.
    pub fn conflicts(a: Mode, b: Mode) bool {
        return a == .exclusive or b == .exclusive;
    }
};

/// The database's OID (pg_database.oid), for the locks' messages.
pub const database_oid = 5;

/// How a wait for a lock ended.
pub const Outcome = enum {
    granted,
    /// It would have waited, and was not to.
    busy,
    /// lock_timeout passed.
    timeout,
    /// The statement was canceled (Db.interrupt()).
    canceled,
    /// The waits form a circle (`detail` tells it).
    deadlock,
    /// The client is gone.
    gone,
    /// The server stops.
    stopping,
    no_memory,
};

/// Whether and how long to wait for a lock.
pub const Wait = union(enum) {
    /// Not at all (pg_try_advisory_lock()).
    no,
    /// At most so long (lock_timeout); 0: without a limit.
    ms: u32,
};

/// A lock held or waited for (pg_locks).
pub const Lock = struct {
    key: Key,
    mode: Mode,
    pid: u32,
    granted: bool,
    /// When the wait began, microseconds since 1970.
    since: ?i64 = null,
};

/// A notification, the server's to allocate and free: made when NOTIFY
/// runs, published (or dropped) when its transaction ends.
pub const Note = struct {
    /// The next to publish, then in the server's queue; how many sessions
    /// are to read it next.
    next: ?*Note = null,
    pins: u32 = 0,
    /// The session that sent it.
    pid: u32,
    channel: []const u8,
    payload: []const u8,
};

/// A channel LISTEN adds, the server's to allocate and free, as Note.
pub const Channel = struct {
    next: ?*Channel = null,
    name: []const u8,
};

/// A session's place in its server.
pub const Peers = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    /// The session's number (pg_backend_pid(), BackendKeyData).
    pid: u32,

    /// What cannot fail is what the end of a transaction does. Called by
    /// the connection's own thread.
    pub const VTable = struct {
        /// Take a lock the session does not hold in this mode.
        /// `writes`: its transaction has the write lock of the database's
        /// file. `deadlock`: `detail` (of `a`) is PostgreSQL's DETAIL.
        acquire: *const fn (ctx: *anyopaque, a: Allocator, key: Key, mode: Mode, wait: Wait, writes: bool, detail: *[]const u8) Outcome,
        /// The session is about to wait for a lock of the database's file
        /// and to try it again (called for each try), or has given up.
        fileWait: *const fn (ctx: *anyopaque, waits: bool) void,
        release: *const fn (ctx: *anyopaque, key: Key, mode: Mode) void,
        /// Every lock of every session, in `a`.
        locks: *const fn (ctx: *anyopaque, a: Allocator) error{OutOfMemory}![]Lock,
        note: *const fn (ctx: *anyopaque, channel: []const u8, payload: []const u8) error{ OutOfMemory, QueueFull }!*Note,
        dropNote: *const fn (ctx: *anyopaque, n: *Note) void,
        /// Queue the notifications, `first` and those linked after it, for
        /// whoever listens.
        publish: *const fn (ctx: *anyopaque, first: *Note) void,
        channel: *const fn (ctx: *anyopaque, name: []const u8) error{ OutOfMemory, NoTask }!*Channel,
        dropChannel: *const fn (ctx: *anyopaque, c: *Channel) void,
        /// Listen on `c` (dropped if the session does already).
        listen: *const fn (ctx: *anyopaque, c: *Channel) void,
        /// Listen on `c` no more, or (null) on none.
        unlisten: *const fn (ctx: *anyopaque, c: ?*Channel) void,
        /// The channels listened on, in the order of LISTEN, in `a`.
        channels: *const fn (ctx: *anyopaque, a: Allocator) error{OutOfMemory}![]const []const u8,
        /// How full the queue is, 0 to 1.
        usage: *const fn (ctx: *anyopaque) f64,
    };
};

// ================================================================== state

const LockId = struct { key: Key, mode: Mode };

/// How a lock is held: `session` times until unlocked, and by the
/// transaction since the savepoint of depth `level`.
const Hold = struct {
    session: u32 = 0,
    level: ?u32 = null,
};

const Pending = struct { note: *Note, level: u32 };

/// LISTEN or UNLISTEN of the open transaction; UNLISTEN *: no channel.
const Action = struct { listen: bool, channel: ?*Channel, level: u32 };

/// Two notifications of one transaction with the same channel and payload
/// are one.
const SameNote = struct {
    pub fn hash(_: SameNote, n: *Note) u64 {
        var h: std.hash.Wyhash = .init(n.channel.len);
        h.update(n.channel);
        h.update(n.payload);
        return h.final();
    }

    pub fn eql(_: SameNote, a: *Note, b: *Note) bool {
        return std.mem.eql(u8, a.channel, b.channel) and std.mem.eql(u8, a.payload, b.payload);
    }
};

/// What the connection holds and has pending (state.State.peers).
pub const State = struct {
    peers: ?Peers = null,
    locks: std.AutoHashMapUnmanaged(LockId, Hold) = .empty,
    /// How many of `locks` the transaction holds.
    n_xact: u32 = 0,
    notes: std.ArrayList(Pending) = .empty,
    /// Those of `notes`, to find a duplicate.
    seen: std.HashMapUnmanaged(*Note, void, SameNote, std.hash_map.default_max_load_percentage) = .empty,
    actions: std.ArrayList(Action) = .empty,
    /// Whether the end of the transaction has something to do, and what
    /// ends it: the transaction block the work was done in, or the
    /// statement that was one of its own (SQLite begins no transaction for
    /// a statement that reads no table, so none ends).
    work: enum { none, statement, block } = .none,

    pub fn deinit(s: *State, gpa: Allocator) void {
        s.dropPending(0);
        s.locks.deinit(gpa);
        s.notes.deinit(gpa);
        s.seen.deinit(gpa);
        s.actions.deinit(gpa);
        s.* = .{};
    }

    /// Something to do when the transaction ends.
    fn mark(s: *State, db: *const Sqlite3) void {
        if (s.work == .none) s.work = if (db.auto_commit) .statement else .block;
    }

    // ---------------------------------------------------------- locks

    pub const Owner = enum { session, transaction };

    /// Take a lock (again).
    pub fn lock(s: *State, db: *Sqlite3, a: Allocator, key: Key, mode: Mode, owner: Owner, wait: Wait, detail: *[]const u8) Outcome {
        const id: LockId = .{ .key = key, .mode = mode };
        s.locks.ensureUnusedCapacity(db.gpa, 1) catch return .no_memory;
        const held = s.locks.contains(id);
        if (!held) if (s.peers) |p| {
            const r = p.vtable.acquire(p.ctx, a, key, mode, wait, if (db.dbs.items[0].bt) |bt| bt.txnState() == .write else false, detail);
            if (r != .granted) return r;
        };
        const h = s.locks.getOrPutAssumeCapacity(id);
        if (!h.found_existing) h.value_ptr.* = .{};
        switch (owner) {
            .session => h.value_ptr.session += 1,
            .transaction => if (h.value_ptr.level == null) {
                h.value_ptr.level = pg_state.savepoints(db);
                s.n_xact += 1;
                s.mark(db);
            },
        }
        return .granted;
    }

    /// Undo one lock() of the session; false if it has none.
    pub fn unlock(s: *State, key: Key, mode: Mode) bool {
        const id: LockId = .{ .key = key, .mode = mode };
        const h = s.locks.getPtr(id) orelse return false;
        if (h.session == 0) return false;
        h.session -= 1;
        if (h.session == 0 and h.level == null) s.release(id);
        return true;
    }

    fn release(s: *State, id: LockId) void {
        _ = s.locks.remove(id);
        if (s.peers) |p| p.vtable.release(p.ctx, id.key, id.mode);
    }

    /// Undo every lock() of the session.
    pub fn unlockAll(s: *State) void {
        s.forget(.session, 0);
    }

    /// Release the session's locks, or those the transaction took at the
    /// savepoints of depth `level` and deeper.
    fn forget(s: *State, owner: Owner, level: u32) void {
        // (A removal leaves the other entries where they are.)
        var it = s.locks.iterator();
        while (it.next()) |e| {
            const h = e.value_ptr;
            switch (owner) {
                .session => h.session = 0,
                .transaction => if (h.level) |l| if (l >= level) {
                    h.level = null;
                    s.n_xact -= 1;
                },
            }
            if (h.session == 0 and h.level == null) s.release(e.key_ptr.*);
        }
    }

    // -------------------------------------------- notifications, LISTEN

    pub fn notify(s: *State, db: *Sqlite3, channel: []const u8, payload: []const u8) error{ OutOfMemory, QueueFull }!void {
        const p = s.peers orelse return;
        var probe: Note = .{ .pid = p.pid, .channel = channel, .payload = payload };
        if (s.seen.contains(&probe)) return;
        try s.notes.ensureUnusedCapacity(db.gpa, 1);
        try s.seen.ensureUnusedCapacity(db.gpa, 1);
        const n = try p.vtable.note(p.ctx, channel, payload);
        s.notes.appendAssumeCapacity(.{ .note = n, .level = pg_state.savepoints(db) });
        s.seen.putAssumeCapacity(n, {});
        s.mark(db);
    }

    /// LISTEN `name`, UNLISTEN `name` or (null) UNLISTEN *.
    pub fn listen(s: *State, db: *Sqlite3, on: bool, name: ?[]const u8) error{ OutOfMemory, NoTask }!void {
        const p = s.peers orelse return;
        try s.actions.ensureUnusedCapacity(db.gpa, 1);
        const c = if (name) |z| try p.vtable.channel(p.ctx, z) else null;
        s.actions.appendAssumeCapacity(.{ .listen = on, .channel = c, .level = pg_state.savepoints(db) });
        s.mark(db);
    }

    /// Drop the notifications and LISTENs made at the savepoints of depth
    /// `level` and deeper (they are the last ones).
    fn dropPending(s: *State, level: u32) void {
        while (s.notes.getLastOrNull()) |x| {
            if (x.level < level) break;
            _ = s.notes.pop();
            _ = s.seen.remove(x.note);
            s.peers.?.vtable.dropNote(s.peers.?.ctx, x.note);
        }
        while (s.actions.getLastOrNull()) |x| {
            if (x.level < level) break;
            _ = s.actions.pop();
            if (x.channel) |c| s.peers.?.vtable.dropChannel(s.peers.?.ctx, c);
        }
    }

    /// Undo what was done at the savepoints of depth `level` and deeper.
    fn undo(s: *State, level: u32) void {
        s.dropPending(level);
        if (s.n_xact > 0) s.forget(.transaction, level);
    }

    fn end(s: *State, committed: bool) void {
        s.work = .none;
        if (committed) {
            if (s.peers) |p| {
                for (s.actions.items) |x| {
                    if (x.listen) p.vtable.listen(p.ctx, x.channel.?) else p.vtable.unlisten(p.ctx, x.channel);
                }
                s.seen.clearRetainingCapacity();
                // Linked in order: publishing them allocates nothing.
                var first: ?*Note = null;
                var i = s.notes.items.len;
                while (i > 0) {
                    i -= 1;
                    s.notes.items[i].note.next = first;
                    first = s.notes.items[i].note;
                }
                if (first) |n| p.vtable.publish(p.ctx, n);
            }
            s.actions.clearRetainingCapacity();
            s.notes.clearRetainingCapacity();
        }
        s.undo(0);
    }
};

// ================================================================== hooks

fn of(db: *Sqlite3) *State {
    return &db.xq.postgres.peers;
}

/// The transaction ended (dialect.transactionEnded()). Not what a
/// statement outside a transaction block did: a statement that runs
/// inside it (a function's query) ends one too.
pub fn transactionEnded(db: *Sqlite3, committed: bool) void {
    const s = of(db);
    if (s.work == .block) s.end(committed);
}

/// A statement ended (dialect.statementEnded()), `ok` or in error, the
/// last one running.
pub fn statementEnded(db: *Sqlite3, ok: bool) void {
    const s = of(db);
    if (s.work == .statement) s.end(ok);
}

/// A RELEASE or ROLLBACK TO ran (dialect.savepointEnded()): what was done
/// since is the enclosing savepoint's, or undone.
pub fn savepointEnded(db: *Sqlite3, rolled_back: bool) void {
    const s = of(db);
    if (s.work == .none) return;
    const depth = pg_state.savepoints(db);
    if (rolled_back) return s.undo(depth);
    var i = s.notes.items.len;
    while (i > 0 and s.notes.items[i - 1].level > depth) : (i -= 1) s.notes.items[i - 1].level = depth;
    i = s.actions.items.len;
    while (i > 0 and s.actions.items[i - 1].level > depth) : (i -= 1) s.actions.items[i - 1].level = depth;
    if (s.n_xact == 0) return;
    var it = s.locks.valueIterator();
    while (it.next()) |h| if (h.level) |l| {
        h.level = @min(l, depth);
    };
}

/// A statement of the transaction block failed, in a session that then
/// refuses all but ROLLBACK (Db.transactionFailed()): PostgreSQL gives up
/// at once what the innermost savepoint, or the transaction, did.
pub fn transactionFailed(db: *Sqlite3) void {
    const s = of(db);
    if (s.work != .none) s.undo(pg_state.savepoints(db));
}

test "advisory locks: counts, levels, a connection alone" {
    const testing = std.testing;
    var c: @import("../../sql/sql_test.zig").Conn = undefined;
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.postgres});
    try c.open();
    defer c.close();
    const s = of(c.db);
    var d: []const u8 = "";
    const k: Key = .ofBigint(-1);
    try testing.expectEqual(Key{ .classid = 0xffffffff, .objid = 0xffffffff, .objsubid = 1 }, k);
    for (0..2) |_| try testing.expectEqual(Outcome.granted, s.lock(c.db, testing.allocator, k, .exclusive, .session, .no, &d));
    try testing.expect(!s.unlock(k, .shared));
    try testing.expect(s.unlock(k, .exclusive));
    try testing.expect(s.unlock(k, .exclusive));
    try testing.expect(!s.unlock(k, .exclusive));
    for (0..200) |i| _ = s.lock(c.db, testing.allocator, .ofPair(@intCast(i), 1), .shared, if (i % 2 == 0) .session else .transaction, .no, &d);
    try testing.expectEqual(200, s.locks.count());
    s.unlockAll();
    try testing.expectEqual(100, s.locks.count());
    statementEnded(c.db, true);
    try testing.expectEqual(0, s.locks.count());
    try testing.expectEqual(0, s.n_xact);
}

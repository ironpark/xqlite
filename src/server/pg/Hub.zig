//! What the sessions of a PostgreSQL server share beside the database's
//! file: the advisory locks and the notifications of NOTIFY. Each
//! session is a Member; its connection's engine calls it through
//! xqlite.pg_peers.Peers (Member.peers()).
//!
//! One mutex guards it all. It is held to look and to change, never while
//! a message is read or written, a statement runs or a session waits.
//!
//! Notifications. The committed ones are one queue, in the order of the
//! commits; each session that listens has its place in it (`next`), and
//! what is before every session's place is freed. A session is told of
//! them only between its transactions, as PostgreSQL does:
//!
//!   - by its own task, before a ReadyForQuery outside a transaction;
//!   - while its task waits for the client's next message (rest() ...
//!     wake()), by a task of its own, its pusher, which LISTEN starts.
//!     That a session rests is what lends its writer to the pusher: the
//!     session's task takes it back in wake(), once the pusher has
//!     written whole messages. No session writes to another's client, so
//!     one that does not read holds up none but itself.
//!
//! A client that listens and does not read, or stays in a transaction,
//! keeps the queue from its place on. The queue and what open
//! transactions are to add to it are at most `queue_limit` bytes: past
//! that NOTIFY fails (54000), as PostgreSQL's does with its queue full.
//!
//! Locks. A lock has its holders and a queue of waiters, first come first
//! served: a request waits behind a waiter it conflicts with, but one of
//! a session that holds the lock goes before a waiter its hold keeps
//! waiting (PostgreSQL's ProcSleep()). A wait ends when the lock is
//! granted, lock_timeout passes, the statement is canceled
//! (Registry.cancel()), the client leaves (its socket is watched
//! meanwhile), the server stops, or, a second into it, when it is found
//! to be a deadlock that no other order of the waiters resolves.
//!
//! The write lock of the database's file is SQLite's, not the hub's, but
//! may be part of a deadlock: a session waits for it that has the
//! advisory lock which the one that writes waits for. So the engine tells
//! of its waits for the file (fileWait()), and the session that writes,
//! if it waits here, looks for a deadlock a second later (again).

const std = @import("std");
const xqlite = @import("xqlite");
const server = @import("../root.zig");
const wire = @import("wire.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Connection = server.Connection;
const pg_peers = xqlite.pg_peers;
const Key = pg_peers.Key;
const Mode = pg_peers.Mode;
const Note = pg_peers.Note;
const Channel = pg_peers.Channel;
const Outcome = pg_peers.Outcome;
const log = std.log.scoped(.xqlite_server);

const Hub = @This();

io: Io,
mutex: Io.Mutex = .init,
members: std.DoublyLinkedList = .{},
/// The notifications committed and not read by all yet.
first: ?*Note = null,
last: ?*Note = null,
/// The size of these and of those of open transactions.
bytes: usize = 0,
queue_limit: usize = 128 << 20,
locks: std.AutoHashMapUnmanaged(Key, *Lock) = .empty,
/// Marks the members a search for a deadlock has seen.
search: u64 = 0,

/// How long after a try for the file's lock the session still counts as
/// waiting for it: the busy handler tries every 0.1 s at least.
const file_wait_lasts: Io.Duration = .fromMilliseconds(500);

/// How long a wait lasts before it is looked at for a deadlock
/// (PostgreSQL's deadlock_timeout).
const deadlock_timeout: Io.Duration = .fromSeconds(1);

pub fn init(io: Io) Hub {
    return .{ .io = io };
}

/// A session. Its task alone calls it, but for the pusher's push(), the
/// watcher's watch() and interrupted().
pub const Member = struct {
    hub: *Hub,
    conn: *Connection,
    db: *const xqlite.Db,
    gpa: Allocator,
    pid: u32,
    node: std.DoublyLinkedList.Node = .{},
    /// For the session's task: a lock granted, the wait interrupted, the
    /// writer free.
    changed: Io.Condition = .init,

    /// The channels listened on, in order.
    channels: ?*Channel = null,
    /// Its place in the queue (pinned); null: it has read all of it.
    next: ?*Note = null,
    /// The task waits for the client: the writer is the pusher's.
    resting: bool = false,
    /// The pusher is writing.
    writing: bool = false,
    /// For the pusher: something to write.
    work: Io.Condition = .init,
    pusher: ?Io.Future(void) = null,

    waiting: ?*Waiter = null,
    /// When the session last found the file locked, to try again soon.
    file_wait: ?Io.Timestamp = null,
    /// The client left while the session waited for a lock.
    gone: bool = false,
    /// The search for a deadlock that came here last, and where it went.
    seen: u64 = 0,
    blocked_by: Edge = undefined,

    pub fn of(x: *std.DoublyLinkedList.Node) *Member {
        return @alignCast(@fieldParentPtr("node", x));
    }

    /// Add the session of `conn` (its number is the ticket's). It stays
    /// where it is until leave().
    pub fn join(m: *Member, hub: *Hub, conn: *Connection) void {
        m.* = .{ .hub = hub, .conn = conn, .db = &conn.session.?.s.db, .gpa = conn.gpa, .pid = conn.ticket().id };
        hub.lock();
        defer hub.unlock();
        hub.members.append(&m.node);
    }

    /// Remove the session: its locks are released and it listens no more.
    /// Its engine has left before (Db.setPeers(null)).
    pub fn leave(m: *Member) void {
        const hub = m.hub;
        // The writer is needed no more, and the pusher may be stuck in it.
        if (m.pusher) |*p| p.cancel(hub.io);
        hub.lock();
        defer hub.unlock();
        m.unlistenAll();
        var it = hub.locks.valueIterator();
        while (it.next()) |l| if (l.*.holderOf(m)) |h| {
            h.modes = .{};
            hub.settle(l.*, m.gpa);
        };
        hub.members.remove(&m.node);
        if (hub.members.first == null) {
            std.debug.assert(hub.first == null and hub.locks.count() == 0);
            hub.locks.clearAndFree(m.gpa);
        }
    }

    pub fn peers(m: *Member) pg_peers.Peers {
        return .{ .ctx = m, .vtable = &vtable, .pid = m.pid };
    }

    /// The statement was canceled, or may have been (Registry.OnCancel):
    /// the session looks if it waits. Any thread.
    pub fn interrupted(ctx: *anyopaque) void {
        const m: *Member = @ptrCast(@alignCast(ctx));
        m.hub.lock();
        defer m.hub.unlock();
        m.changed.broadcast(m.hub.io);
    }

    // ---------------------------------------------------- notifications

    fn hears(m: *const Member, n: *const Note) bool {
        var c = m.channels;
        while (c) |x| : (c = x.next) if (std.mem.eql(u8, x.name, n.channel)) return true;
        return false;
    }

    /// The next notification for the session, past those it does not hear.
    fn take(m: *Member) ?*Note {
        while (m.next) |n| {
            if (m.hears(n)) return n;
            m.advance();
        }
        return null;
    }

    /// Past the notification at `next`.
    fn advance(m: *Member) void {
        const n = m.next.?;
        n.pins -= 1;
        m.next = n.next;
        if (m.next) |x| x.pins += 1;
        m.hub.trim(m.gpa);
    }

    fn unlistenAll(m: *Member) void {
        while (m.channels) |c| {
            m.channels = c.next;
            dropChannel(m, c);
        }
        while (m.next != null) m.advance();
    }

    /// Write the notifications for the session (its task, outside a
    /// transaction, before ReadyForQuery).
    pub fn deliver(m: *Member, out: *wire.Out) !void {
        if (m.pusher == null) return;
        m.hub.lock();
        defer m.hub.unlock();
        while (m.take()) |n| {
            try m.write(out, n);
            m.advance();
        }
    }

    /// Write `n`, which stays where it is, with the mutex released.
    fn write(m: *Member, out: *wire.Out, n: *const Note) !void {
        m.hub.unlock();
        defer m.hub.lock();
        try out.begin('A');
        try out.int(u32, n.pid);
        try out.string(n.channel);
        try out.string(n.payload);
        try out.end();
    }

    /// Before the session's task waits for a message of a client that
    /// expects nothing: lend the writer to the pusher. False if there is
    /// none.
    pub fn rest(m: *Member) bool {
        if (m.pusher == null) return false;
        m.hub.lock();
        defer m.hub.unlock();
        m.resting = true;
        if (m.take() != null) m.work.signal(m.hub.io);
        return true;
    }

    /// The wait is over: take the writer back.
    pub fn wake(m: *Member) Io.Cancelable!void {
        m.hub.lock();
        defer m.hub.unlock();
        m.resting = false;
        while (m.writing) try m.changed.wait(m.hub.io, &m.hub.mutex);
    }

    /// The pusher: writes what comes while the session rests, until
    /// canceled.
    fn push(m: *Member) void {
        const hub = m.hub;
        var out: wire.Out = .{ .gpa = m.gpa, .w = m.conn.out() };
        defer out.deinit();
        hub.lock();
        defer hub.unlock();
        while (true) {
            while (!m.resting or m.take() == null) m.work.wait(hub.io, &hub.mutex) catch return;
            m.writing = true;
            defer {
                m.writing = false;
                m.changed.broadcast(hub.io);
            }
            m.pushAll(&out) catch {
                // The client is gone or cannot be told: its task finds the
                // connection ended.
                m.conn.stream.shutdown(hub.io, .both) catch {};
                return;
            };
        }
    }

    fn pushAll(m: *Member, out: *wire.Out) !void {
        while (m.resting) {
            const n = m.take() orelse break;
            try m.write(out, n);
            m.advance();
        }
        m.hub.unlock();
        defer m.hub.lock();
        try out.w.flush();
    }

    // ------------------------------------------------------------ locks

    fn waitsForFile(m: *const Member, now: Io.Timestamp) bool {
        const t = m.file_wait orelse return false;
        return now.nanoseconds - t.nanoseconds < file_wait_lasts.nanoseconds;
    }

    /// Read ahead while the session's task waits for a lock, to see the
    /// client leave. The task has the reader back when this has ended.
    fn watch(m: *Member) void {
        const r = m.conn.in();
        while (r.bufferedLen() < r.buffer.len) {
            r.fillMore() catch {
                if (m.conn.reader.err) |e| if (e == error.Canceled) return;
                m.hub.lock();
                defer m.hub.unlock();
                m.gone = true;
                m.changed.broadcast(m.hub.io);
                return;
            };
        }
    }
};

fn lock(h: *Hub) void {
    h.mutex.lockUncancelable(h.io);
}

fn unlock(h: *Hub) void {
    h.mutex.unlock(h.io);
}

fn memberOf(ctx: *anyopaque) *Member {
    return @ptrCast(@alignCast(ctx));
}

const vtable: pg_peers.Peers.VTable = .{
    .acquire = acquire,
    .fileWait = fileWait,
    .release = release,
    .locks = listLocks,
    .note = note,
    .dropNote = dropNote,
    .publish = publish,
    .channel = channel,
    .dropChannel = dropChannel,
    .listen = listen,
    .unlisten = unlisten,
    .channels = channelNames,
    .usage = usage,
};

// ========================================================== notifications

/// A Note and its texts are one allocation.
fn noteSize(channel_len: usize, payload_len: usize) usize {
    return @sizeOf(Note) + channel_len + payload_len;
}

fn note(ctx: *anyopaque, name: []const u8, payload: []const u8) error{ OutOfMemory, QueueFull }!*Note {
    const m = memberOf(ctx);
    const size = noteSize(name.len, payload.len);
    {
        m.hub.lock();
        defer m.hub.unlock();
        if (m.hub.bytes + size > m.hub.queue_limit) return error.QueueFull;
        m.hub.bytes += size;
    }
    const mem = m.gpa.alignedAlloc(u8, .of(Note), size) catch {
        m.hub.lock();
        defer m.hub.unlock();
        m.hub.bytes -= size;
        return error.OutOfMemory;
    };
    const text = mem[@sizeOf(Note)..];
    @memcpy(text[0..name.len], name);
    @memcpy(text[name.len..], payload);
    const n: *Note = @ptrCast(mem.ptr);
    n.* = .{ .pid = m.pid, .channel = text[0..name.len], .payload = text[name.len..] };
    return n;
}

fn dropNote(ctx: *anyopaque, n: *Note) void {
    const m = memberOf(ctx);
    m.hub.lock();
    defer m.hub.unlock();
    m.hub.freeNote(m.gpa, n);
}

fn freeNote(h: *Hub, gpa: Allocator, n: *Note) void {
    const size = noteSize(n.channel.len, n.payload.len);
    h.bytes -= size;
    const mem: [*]align(@alignOf(Note)) u8 = @ptrCast(n);
    gpa.free(mem[0..size]);
}

/// Free the notifications every session has read.
fn trim(h: *Hub, gpa: Allocator) void {
    while (h.first) |n| {
        if (n.pins > 0) return;
        h.first = n.next;
        if (h.first == null) h.last = null;
        h.freeNote(gpa, n);
    }
}

fn publish(ctx: *anyopaque, chain: *Note) void {
    const m = memberOf(ctx);
    const h = m.hub;
    h.lock();
    defer h.unlock();
    var next: ?*Note = chain;
    while (next) |n| {
        next = n.next;
        n.next = null;
        if (h.last) |l| l.next = n else h.first = n;
        h.last = n;
        var it = h.members.first;
        while (it) |node| : (it = node.next) {
            const x: *Member = .of(node);
            if (x.channels == null or x.next != null) continue;
            // A session in a transaction reads it all when that ends: a
            // LISTEN in it is told of what came before its commit too,
            // as PostgreSQL's.
            if (x.resting and !x.hears(n)) continue;
            x.next = n;
            n.pins += 1;
            if (x.resting) x.work.signal(h.io);
        }
    }
    h.trim(m.gpa);
}

/// A Channel to listen on. The pusher starts here, where it can fail.
fn channel(ctx: *anyopaque, name: []const u8) error{ OutOfMemory, NoTask }!*Channel {
    const m = memberOf(ctx);
    if (m.pusher == null) m.pusher = m.hub.io.concurrent(Member.push, .{m}) catch return error.NoTask;
    const c = try m.gpa.create(Channel);
    errdefer m.gpa.destroy(c);
    c.* = .{ .name = try m.gpa.dupe(u8, name) };
    return c;
}

fn dropChannel(ctx: *anyopaque, c: *Channel) void {
    const m = memberOf(ctx);
    m.gpa.free(c.name);
    m.gpa.destroy(c);
}

fn listen(ctx: *anyopaque, c: *Channel) void {
    const m = memberOf(ctx);
    m.hub.lock();
    defer m.hub.unlock();
    var at = &m.channels;
    while (at.*) |x| : (at = &x.next) if (std.mem.eql(u8, x.name, c.name)) return dropChannel(ctx, c);
    c.next = null;
    at.* = c;
}

fn unlisten(ctx: *anyopaque, c: ?*Channel) void {
    const m = memberOf(ctx);
    m.hub.lock();
    defer m.hub.unlock();
    const name = (c orelse return m.unlistenAll()).name;
    defer dropChannel(ctx, c.?);
    var at = &m.channels;
    while (at.*) |x| : (at = &x.next) if (std.mem.eql(u8, x.name, name)) {
        at.* = x.next;
        dropChannel(ctx, x);
        break;
    };
    if (m.channels == null) m.unlistenAll();
}

fn channelNames(ctx: *anyopaque, a: Allocator) error{OutOfMemory}![]const []const u8 {
    const m = memberOf(ctx);
    // (Only this task changes them.)
    var out: std.ArrayList([]const u8) = .empty;
    var c = m.channels;
    while (c) |x| : (c = x.next) try out.append(a, x.name);
    return out.items;
}

fn usage(ctx: *anyopaque) f64 {
    const h = memberOf(ctx).hub;
    h.lock();
    defer h.unlock();
    return @as(f64, @floatFromInt(h.bytes)) / @as(f64, @floatFromInt(h.queue_limit));
}

// ================================================================== locks

const Modes = std.EnumSet(Mode);

fn conflict(held: Modes, mode: Mode) bool {
    var it = held.iterator();
    while (it.next()) |x| if (x.conflicts(mode)) return true;
    return false;
}

const Holder = struct { member: *Member, modes: Modes };

const Lock = struct {
    key: Key,
    holders: std.ArrayList(Holder) = .empty,
    /// Of Waiter.node, in the order they are to be granted.
    queue: std.DoublyLinkedList = .{},

    fn holderOf(l: *Lock, m: *const Member) ?*Holder {
        for (l.holders.items) |*h| if (h.member == m) return h;
        return null;
    }

    /// Whether another session holds it in a mode against `mode`.
    fn heldAgainst(l: *const Lock, m: *const Member, mode: Mode) bool {
        for (l.holders.items) |h| if (h.member != m and conflict(h.modes, mode)) return true;
        return false;
    }

    /// Give it to `m` (room for a holder is there).
    fn grant(l: *Lock, m: *Member, mode: Mode) void {
        const h = l.holderOf(m) orelse blk: {
            const h = l.holders.addOneAssumeCapacity();
            h.* = .{ .member = m, .modes = .{} };
            break :blk h;
        };
        h.modes.insert(mode);
    }

    /// Where a request that must wait goes in the queue (JoinWaitQueue()):
    /// last, but before a waiter that waits for what `m` holds already. That
    /// may grant it after all, or be a deadlock of the two.
    fn place(l: *Lock, m: *Member, mode: Mode) union(enum) { last, before: *Waiter, granted, deadlock: *Waiter } {
        const mine = l.holderOf(m) orelse return .last;
        var ahead: Modes = .{};
        var it = l.queue.first;
        while (it) |node| : (it = node.next) {
            const x = Waiter.of(node);
            if (conflict(mine.modes, x.mode)) {
                if (l.holderOf(x.member)) |theirs| if (conflict(theirs.modes, mode)) return .{ .deadlock = x };
                if (!conflict(ahead, mode) and !l.heldAgainst(m, mode)) return .granted;
                return .{ .before = x };
            }
            ahead.insert(x.mode);
        }
        return .last;
    }
};

/// A session waiting for a lock, on its task's stack.
const Waiter = struct {
    node: std.DoublyLinkedList.Node = .{},
    member: *Member,
    lock: *Lock,
    mode: Mode,
    since: i64,
    /// The session has the write lock of the database's file.
    writes: bool,
    granted: bool = false,
    /// When to look for a deadlock.
    look: ?Io.Timestamp = null,

    fn of(node: *std.DoublyLinkedList.Node) *Waiter {
        return @alignCast(@fieldParentPtr("node", node));
    }
};

fn acquire(ctx: *anyopaque, a: Allocator, key: Key, mode: Mode, wait: pg_peers.Wait, writes: bool, detail: *[]const u8) Outcome {
    const m = memberOf(ctx);
    const h = m.hub;
    const io = h.io;
    var w: Waiter = undefined;
    {
        h.lock();
        defer h.unlock();
        const e = h.locks.getOrPut(m.gpa, key) catch return .no_memory;
        if (!e.found_existing) {
            const l = m.gpa.create(Lock) catch {
                h.locks.removeByPtr(e.key_ptr);
                return .no_memory;
            };
            l.* = .{ .key = key };
            e.value_ptr.* = l;
        }
        const l = e.value_ptr.*;
        // Room for every waiter too: a grant cannot fail.
        l.holders.ensureTotalCapacity(m.gpa, l.holders.items.len + l.queue.len() + 1) catch {
            h.settle(l, m.gpa);
            return .no_memory;
        };
        var against = l.heldAgainst(m, mode);
        var it = l.queue.first;
        while (it) |node| : (it = node.next) against = against or Waiter.of(node).mode.conflicts(mode);
        if (!against) {
            l.grant(m, mode);
            return .granted;
        }
        if (wait == .no) return .busy;
        w = .{ .member = m, .lock = l, .mode = mode, .writes = writes, .since = @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, 1000)) };
        switch (l.place(m, mode)) {
            .granted => {
                l.grant(m, mode);
                return .granted;
            },
            .deadlock => |x| {
                detail.* = std.fmt.allocPrint(a, "{f}\n{f}", .{
                    Blocked{ .pid = m.pid, .mode = mode, .key = key, .by = x.member.pid },
                    Blocked{ .pid = x.member.pid, .mode = x.mode, .key = key, .by = m.pid },
                }) catch return .no_memory;
                return .deadlock;
            },
            .before => |x| l.queue.insertBefore(&x.node, &w.node),
            .last => l.queue.append(&w.node),
        }
        m.waiting = &w;
    }
    var watcher: ?Io.Future(void) = io.concurrent(Member.watch, .{m}) catch |err| blk: {
        log.warn("no task to watch the client of session {d}: {t}", .{ m.pid, err });
        break :blk null;
    };
    defer if (watcher) |*x| {
        x.cancel(io);
        m.conn.reader.err = null;
    };
    h.lock();
    defer h.unlock();
    const outcome = waitFor(m, &w, a, if (wait.ms == 0) null else .fromMilliseconds(wait.ms), detail);
    m.waiting = null;
    if (!w.granted) {
        w.lock.queue.remove(&w.node);
        h.settle(w.lock, m.gpa);
    }
    return outcome;
}

/// Wait until `w` is granted or what ends the wait; the mutex is held.
fn waitFor(m: *Member, w: *Waiter, a: Allocator, limit: ?Io.Duration, detail: *[]const u8) Outcome {
    const io = m.hub.io;
    const start = Io.Timestamp.now(io, .awake);
    const until: ?Io.Timestamp = if (limit) |d| start.addDuration(d) else null;
    w.look = start.addDuration(deadlock_timeout);
    while (true) {
        if (w.granted) return .granted;
        if (m.gone) return .gone;
        if (m.db.interrupted()) return .canceled;
        const now = Io.Timestamp.now(io, .awake);
        if (until) |t| if (now.nanoseconds >= t.nanoseconds) return .timeout;
        if (w.look) |t| if (now.nanoseconds >= t.nanoseconds) {
            w.look = null;
            if (m.hub.deadlocked(m)) {
                detail.* = describe(m, a) catch return .no_memory;
                return .deadlock;
            }
            continue;
        };
        const next = if (w.look) |t| (if (until) |u| (if (u.nanoseconds < t.nanoseconds) u else t) else t) else until;
        m.changed.waitTimeout(io, &m.hub.mutex, if (next) |t| .{ .deadline = .{ .raw = t, .clock = .awake } } else .none) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => {
                // The connection's task is to end: its next wait too.
                io.recancel();
                return .stopping;
            },
        };
    }
}

fn fileWait(ctx: *anyopaque, waits: bool) void {
    const m = memberOf(ctx);
    const h = m.hub;
    h.lock();
    defer h.unlock();
    const now = Io.Timestamp.now(h.io, .awake);
    const waited = m.waitsForFile(now);
    m.file_wait = if (waits) now else null;
    if (!waits or waited) return;
    var it = h.members.first;
    while (it) |node| : (it = node.next) {
        const x: *Member = .of(node);
        const w = x.waiting orelse continue;
        if (!w.writes) continue;
        w.look = now.addDuration(deadlock_timeout);
        x.changed.broadcast(h.io);
    }
}

fn release(ctx: *anyopaque, key: Key, mode: Mode) void {
    const m = memberOf(ctx);
    m.hub.lock();
    defer m.hub.unlock();
    const l = m.hub.locks.get(key) orelse return;
    const x = l.holderOf(m) orelse return;
    x.modes.remove(mode);
    m.hub.settle(l, m.gpa);
}

/// After a holder or a waiter left `l`: grant it to the waiters that may
/// have it, in order (ProcLockWakeup()); free it if nobody has or wants
/// it.
fn settle(h: *Hub, l: *Lock, gpa: Allocator) void {
    var i: usize = 0;
    while (i < l.holders.items.len) {
        if (l.holders.items[i].modes.count() == 0) _ = l.holders.swapRemove(i) else i += 1;
    }
    var ahead: Modes = .{};
    var it = l.queue.first;
    while (it) |node| {
        it = node.next;
        const w = Waiter.of(node);
        if (conflict(ahead, w.mode) or l.heldAgainst(w.member, w.mode)) {
            ahead.insert(w.mode);
            continue;
        }
        l.queue.remove(node);
        l.grant(w.member, w.mode);
        w.granted = true;
        w.member.changed.broadcast(h.io);
    }
    if (l.holders.items.len > 0 or l.queue.first != null) return;
    _ = h.locks.remove(l.key);
    l.holders.deinit(gpa);
    gpa.destroy(l);
}

fn listLocks(ctx: *anyopaque, a: Allocator) error{OutOfMemory}![]pg_peers.Lock {
    const h = memberOf(ctx).hub;
    h.lock();
    defer h.unlock();
    var out: std.ArrayList(pg_peers.Lock) = .empty;
    var it = h.locks.valueIterator();
    while (it.next()) |p| {
        const l = p.*;
        for (l.holders.items) |x| {
            var modes = x.modes.iterator();
            while (modes.next()) |mode| try out.append(a, .{ .key = l.key, .mode = mode, .pid = x.member.pid, .granted = true });
        }
        var node = l.queue.first;
        while (node) |n| : (node = n.next) {
            const w = Waiter.of(n);
            try out.append(a, .{ .key = l.key, .mode = w.mode, .pid = w.member.pid, .granted = false, .since = w.since });
        }
    }
    return out.items;
}

// -------------------------------------------------------------- deadlocks

/// Whom a session waits for: a holder of its lock, the session that
/// writes if it waits for the file, or (`ahead`) a waiter before it, which
/// another order of the queue would put behind it.
const Edge = struct { to: *Member, ahead: ?*Waiter };

/// PostgreSQL's DeadLockCheck(): whether `m` waits for itself, and no
/// other order of the waiters helps. If one does, the queues are left in
/// it. If none, Member.blocked_by is the circle from `m`.
fn deadlocked(h: *Hub, m: *Member) bool {
    var moves: Moves = .{ .start = m };
    if (h.untangle(&moves)) {
        for (moves.made[0..moves.n]) |x| h.settle(x.lock, m.gpa);
        return false;
    }
    std.debug.assert(h.circle(m));
    return true;
}

/// The waiters moved in the queues to undo a circle.
const Moves = struct {
    start: *Member,
    made: [8]Move = undefined,
    n: usize = 0,
    /// How many more orders to try.
    tries: u32 = 200,

    const Move = struct { a: *Member, b: *Member, lock: *Lock };
};

/// Move waiters until nobody of the moves waits for itself; false, with
/// the queues as they were, if it cannot be done.
fn untangle(h: *Hub, moves: *Moves) bool {
    const from = blk: {
        if (h.circle(moves.start)) break :blk moves.start;
        for (moves.made[0..moves.n]) |x| {
            if (h.circle(x.a)) break :blk x.a;
            if (h.circle(x.b)) break :blk x.b;
        }
        return true;
    };
    if (moves.n == moves.made.len) return false;
    // The waits of the circle that are for a waiter ahead.
    var soft: [16]struct { w: *Waiter, ahead: *Waiter } = undefined;
    var n: usize = 0;
    var x = from;
    while (true) {
        if (x.blocked_by.ahead) |ahead| if (n < soft.len) {
            soft[n] = .{ .w = x.waiting.?, .ahead = ahead };
            n += 1;
        };
        x = x.blocked_by.to;
        if (x == from) break;
    }
    for (soft[0..n]) |s| {
        if (moves.tries == 0) return false;
        moves.tries -= 1;
        const queue = &s.w.lock.queue;
        const back = s.w.node.prev.?;
        queue.remove(&s.w.node);
        queue.insertBefore(&s.ahead.node, &s.w.node);
        moves.made[moves.n] = .{ .a = s.w.member, .b = s.ahead.member, .lock = s.w.lock };
        moves.n += 1;
        if (h.untangle(moves)) return true;
        moves.n -= 1;
        queue.remove(&s.w.node);
        queue.insertAfter(back, &s.w.node);
    }
    return false;
}

/// Whether `m` waits, through others, for itself (blocked_by, from it on).
fn circle(h: *Hub, m: *Member) bool {
    h.search += 1;
    return h.leadsTo(m, m);
}

fn leadsTo(h: *Hub, x: *Member, goal: *Member) bool {
    x.seen = h.search;
    const w = x.waiting orelse {
        if (!x.waitsForFile(.now(h.io, .awake))) return false;
        // (A session that writes and does not wait here waits for nobody.)
        var it = h.members.first;
        while (it) |node| : (it = node.next) {
            const y: *Member = .of(node);
            const its = y.waiting orelse continue;
            if (!its.writes or its.granted) continue;
            x.blocked_by = .{ .to = y, .ahead = null };
            return y == goal or (y.seen != h.search and h.leadsTo(y, goal));
        }
        return false;
    };
    if (w.granted) return false;
    for (w.lock.holders.items) |y| {
        if (y.member == x or !conflict(y.modes, w.mode)) continue;
        x.blocked_by = .{ .to = y.member, .ahead = null };
        if (y.member == goal or (y.member.seen != h.search and h.leadsTo(y.member, goal))) return true;
    }
    var it = w.node.prev;
    while (it) |node| : (it = node.prev) {
        const y = Waiter.of(node);
        if (!y.mode.conflicts(w.mode)) continue;
        x.blocked_by = .{ .to = y.member, .ahead = y };
        if (y.member == goal or (y.member.seen != h.search and h.leadsTo(y.member, goal))) return true;
    }
    return false;
}

/// A line of the DETAIL of a deadlock.
const Blocked = struct {
    pid: u32,
    mode: Mode,
    key: Key,
    by: u32,

    pub fn format(b: Blocked, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("Process {d} waits for {s} on advisory lock [{d},{d},{d},{d}]; blocked by process {d}.", .{ b.pid, b.mode.name(), pg_peers.database_oid, b.key.classid, b.key.objid, b.key.objsubid, b.by });
    }
};

/// The circle from `m`, a line each.
fn describe(m: *Member, a: Allocator) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var x = m;
    while (true) {
        const to = x.blocked_by.to;
        if (out.items.len > 0) try out.append(a, '\n');
        if (x.waiting) |w| try out.print(a, "{f}", .{Blocked{ .pid = x.pid, .mode = w.mode, .key = w.lock.key, .by = to.pid }}) else try out.print(a, "Process {d} waits for the write lock of the database file; blocked by process {d}.", .{ x.pid, to.pid });
        x = to;
        if (x == m) return out.items;
    }
}

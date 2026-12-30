//! The lock of a write in an open transaction, waited for: what the wire
//! servers do around each statement a client's transaction runs
//! (server/Session.zig), so that BEGIN; UPDATE; COMMIT of many clients
//! wait for each other as their server's do. Nothing here is reached by the
//! C API or SQLite's dialect, whose transactions are SQLite's.
//!
//! SQLite waits for a lock (the busy handler) only while the transaction
//! has no snapshot of the database yet: one that has read keeps what it
//! read, so it fails at once when another connection holds the write lock
//! (BUSY) or has written since (BUSY_SNAPSHOT). In a transaction every
//! statement reads: compiling it reads the schema and the catalog. So
//! here:
//!
//!  - refresh(), before a statement is compiled and again before it runs,
//!    ends the read transaction the ones before it left, unless the
//!    transaction's isolation level keeps its snapshot
//!    (dialect.keepsSnapshot()): READ COMMITTED, a new snapshot for each
//!    statement. A transaction that has written keeps its lock, and with
//!    it the newest snapshot there is.
//!  - acquire(), before a statement that writes (or locks rows) runs,
//!    takes the write lock of each database it writes, waiting for it by
//!    the busy handler. The statement then begins with the newest
//!    snapshot, under the lock: the rows it reads are the ones it changes.
//!    With a snapshot that is kept the wait goes on all the same, and ends
//!    in BUSY_SNAPSHOT if the other transaction wrote.
//!
//! The savepoints of the pager exist only in a write transaction, so
//! ending a read transaction loses none.

const std = @import("std");
const int = @import("sqlite_int.zig");
const main_mod = @import("main.zig");
const vi = @import("../vdbe/vdbe_int.zig");
const btree = @import("xqlite_storage").btree;
const dialect = @import("../dialect/dialect.zig");

const timeout = @import("../dialect/postgres/timeout.zig");

const Sqlite3 = int.Sqlite3;
const RC = int.RC;

/// End the read transactions left in the open transaction, for the next
/// statement to read what is committed now. Not while a statement is
/// running (a portal suspended).
pub fn refresh(db: *Sqlite3) void {
    if (db.auto_commit or db.n_vdbe_active != 0 or dialect.keepsSnapshot(db)) return;
    for (db.dbs.items) |d| {
        const bt = d.bt orelse continue;
        if (bt.txnState() == .read) bt.commit() catch {};
    }
}

/// Take the write locks statement `v` needs in the open transaction. False
/// if one is not to be had, the error in the connection; other failures
/// are left to the statement.
pub fn acquire(v: *vi.Vdbe) bool {
    const db = v.db;
    // (A COPY of no lines runs no statement: what refuses it, now.)
    if (v.xq_copy != null and !dialect.starting(v)) {
        v.rc = RC.READONLY;
        _ = @import("../vdbe/aux.zig").transferError(v);
        return false;
    }
    if (db.auto_commit or v.explain != .none or dialect.refusesWrites(db)) return true;
    for (db.dbs.items, 0..) |d, i| {
        const bt = d.bt orelse continue;
        if (i == 1 or bt.txnState() == .write or !writes(v, i)) continue;
        db.busy_handler.n_busy = if (v.xq_command.nowait) -1 else 0;
        defer db.busy_handler.n_busy = 0;
        // Its time to run counts the wait.
        const timed = timeout.applies(v);
        if (timed) timeout.enter(v);
        defer if (timed) timeout.leave(v);
        beginWrite(db, bt) catch |err| {
            const rc = int.errorCode(err);
            if (rc & 0xff != RC.BUSY and rc != RC.INTERRUPT) return true;
            main_mod.setError(db, rc);
            if (v.xq_command.nowait and v.xq_lang.dialect == .postgres) {
                if (lockedTable(v, i)) |name| {
                    main_mod.errorWithMsg(db, rc, "could not obtain lock on row in relation \"{s}\"", .{name});
                } else main_mod.errorWithMsg(db, rc, "could not obtain lock on row", .{});
                db.err_state = .of("55P03");
            } else if (timeout.failure(db)) |f| {
                main_mod.errorWithMsg(db, if (f.err == error.Interrupt) RC.INTERRUPT else rc, "{s}", .{f.msg});
                db.err_state = f.state;
            }
            return false;
        };
    }
    return true;
}

/// Whether `v` writes database `i`: its program begins to, or runs
/// statements of the dialect without a transaction of its own
/// (catalog.codeExecDialect(): main), or it locks rows of one it reads.
fn writes(v: *const vi.Vdbe, i: usize) bool {
    const locks = v.xq_command.locks != .none;
    // (DECLARE runs its query from a function.)
    if (i == 0 and locks and v.xq_command.verb == .declare) return true;
    for (v.ops.items) |*op| switch (op.opcode) {
        .Transaction => if (op.p1 == i and (op.p2 != 0 or locks)) return true,
        .SqlExec => if (i == 0 and op.p1 & 0x0004 != 0) return true,
        else => {},
    };
    return false;
}

/// The name of the first table of database `i` that `v` reads.
fn lockedTable(v: *const vi.Vdbe, i: usize) ?[]const u8 {
    const schema = v.db.dbs.items[i].schema;
    for (v.ops.items) |*op| if (op.opcode == .OpenRead and op.p3 == i) {
        var it = schema.tbl_hash.valueIterator();
        while (it.next()) |t| if (t.*.tnum == op.p2) return dialect.Violation.bare(t.*.name);
        var ix = schema.idx_hash.valueIterator();
        while (ix.next()) |x| if (x.*.tnum == op.p2) return dialect.Violation.bare(x.*.table.name);
    };
    return null;
}

/// Begin a write transaction on `bt`, waiting for the lock by the busy
/// handler with a snapshot already read too, until Db.interrupt().
pub fn beginWrite(db: *Sqlite3, bt: *btree.Btree) btree.Error!void {
    if (db.n_vdbe_active == 0) db.is_interrupted.store(false, .monotonic);
    const n_savepoint: u32 = @intCast(db.n_savepoint);
    // Without the wait of beginTrans(), which an interrupt does not end.
    const nowait = db.busy_handler.n_busy < 0;
    defer db.busy_handler.n_busy = if (nowait) -1 else 0;
    var n_busy: i32 = 0;
    while (true) {
        const had = bt.txnState();
        db.busy_handler.n_busy = -1;
        bt.beginTrans(.write, n_savepoint) catch |err| {
            if (nowait or (err != error.Busy and err != error.BusyRecovery)) return err;
            // Another connection that commits in a rollback journal waits
            // for this one's read lock to go: waiting for it would not end.
            if (had == .read and !bt.pager.useWal()) return err;
            db.busy_handler.n_busy = n_busy;
            if (!main_mod.waitBusy(db)) return err;
            n_busy = db.busy_handler.n_busy;
            if (db.is_interrupted.load(.monotonic)) return error.Interrupt;
            continue;
        };
        return;
    }
}

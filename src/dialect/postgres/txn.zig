//! PostgreSQL's transactions: their characteristics (isolation level, READ
//! ONLY, DEFERRABLE) and what a read-only transaction refuses.
//!
//! The characteristics are those of State.tx while a transaction is open,
//! else those the next one begins with (default_transaction_isolation,
//! ..._read_only, ..._deferrable): current(). BEGIN and START TRANSACTION
//! give their modes when they run (OP_AutoCommit: began(), change()), SET
//! TRANSACTION and SET transaction_* by set_config() (session.zig). Each
//! follows PostgreSQL's rules: the isolation level and DEFERRABLE do not
//! change after the transaction's first query (ConnState.queried), nor in
//! a savepoint; a read-only transaction does not become read-write then.
//!
//! The isolation level also decides which snapshot of the database a
//! statement reads on the wire servers (keepsSnapshot(), sql/txnwait.zig).
//!
//! A read-only transaction refuses a statement when it starts (starting(),
//! called by vdbe/api.zig), by its command and the databases its program
//! begins to write: those of temp may be written, as PostgreSQL's
//! temporary tables may. Not PRAGMA query_only, which refuses every write.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const aux = @import("../../vdbe/aux.zig");
const vi = @import("../../vdbe/vdbe_int.zig");
const command = @import("../../sql/command.zig");
const state = @import("state.zig");
const dialect = @import("../dialect.zig");

const Sqlite3 = int.Sqlite3;
const Vdbe = vi.Vdbe;
const Tx = state.Tx;
const Modes = command.Command.Modes;
const Isolation = command.Command.Isolation;

/// The isolation levels as PostgreSQL's parameters name them, in the order
/// of its HINT.
pub const isolation_names = [_][]const u8{ "serializable", "repeatable read", "read committed", "read uncommitted" };
const isolations = [_]Isolation{ .serializable, .repeatable_read, .read_committed, .read_uncommitted };

pub fn isolationName(i: Isolation) []const u8 {
    for (isolations, isolation_names) |x, n| if (x == i) return n;
    unreachable;
}

pub fn isolationOf(name: []const u8) ?Isolation {
    for (isolations, isolation_names) |x, n| if (std.mem.eql(u8, n, name)) return x;
    return null;
}

/// What the next transaction begins with: default_transaction_*.
pub fn defaults(st: *const state.State) Tx {
    return .{
        .isolation = isolationOf(st.get("default_transaction_isolation") orelse "") orelse .read_committed,
        .read_only = std.mem.eql(u8, st.get("default_transaction_read_only") orelse "off", "on"),
        .deferrable = std.mem.eql(u8, st.get("default_transaction_deferrable") orelse "off", "on"),
    };
}

/// The characteristics of the transaction, the open one or the one a
/// statement alone is.
pub fn current(db: *const Sqlite3) Tx {
    return db.xq.postgres.tx orelse db.xq.postgres.tx_defaults;
}

/// The value of parameter transaction_isolation, transaction_read_only or
/// transaction_deferrable; null for another one.
pub fn value(db: *const Sqlite3, name: []const u8) ?[]const u8 {
    if (!isCharacteristic(name)) return null;
    const tx = current(db);
    if (std.mem.eql(u8, name, "transaction_isolation")) return isolationName(tx.isolation);
    return if (if (std.mem.eql(u8, name, "transaction_read_only")) tx.read_only else tx.deferrable) "on" else "off";
}

/// Whether parameter `name` is one of the open transaction.
pub fn isCharacteristic(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "transaction_")) return false;
    const rest = name["transaction_".len..];
    inline for (.{ "isolation", "read_only", "deferrable" }) |x| if (std.mem.eql(u8, rest, x)) return true;
    return false;
}

/// The mode parameter `name` (isCharacteristic()) of value `v`, as the
/// parameter keeps it, is.
pub fn modeOf(name: []const u8, v: []const u8) Modes {
    const on = std.mem.eql(u8, v, "on");
    if (std.mem.eql(u8, name, "transaction_isolation")) return .{ .isolation = isolationOf(v) };
    return if (std.mem.eql(u8, name, "transaction_read_only")) .{ .read_only = on } else .{ .deferrable = on };
}

/// The open transaction's, made of the defaults if nothing began it with
/// its own.
fn open(db: *Sqlite3) *Tx {
    const st = &db.xq.postgres;
    if (st.tx == null) st.tx = st.tx_defaults;
    return &st.tx.?;
}

/// Give the open transaction the modes `m`; the error, if PostgreSQL does
/// not let them change now.
pub fn change(db: *Sqlite3, m: Modes) ?dialect.Failure {
    const tx = open(db);
    const queried = db.xq.queried;
    const outer = db.savepoint;
    if (m.isolation) |i| if (i != tx.isolation) {
        if (queried) return active("SET TRANSACTION ISOLATION LEVEL must be called before any query");
        if (outer != null) return active("SET TRANSACTION ISOLATION LEVEL must not be called in a subtransaction");
        tx.isolation = i;
    };
    if (m.read_only) |r| {
        if (!r and tx.read_only) {
            if (outer) |sp| if (sp.xq_read_only) return active("cannot set transaction read-write mode inside a read-only transaction");
            if (queried) return active("transaction read-write mode must be set before any query");
        }
        tx.read_only = r;
    }
    if (m.deferrable) |d| {
        if (outer != null) return active("SET TRANSACTION [NOT] DEFERRABLE cannot be called within a subtransaction");
        if (queried) return active("SET TRANSACTION [NOT] DEFERRABLE must be called before any query");
        tx.deferrable = d;
    }
    return null;
}

/// active_sql_transaction.
fn active(msg: []const u8) dialect.Failure {
    return .{ .msg = msg, .state = .of("25001") };
}

/// A transaction began: one of the modes `m` and the defaults, or of the
/// characteristics `kept` (AND CHAIN: those of the one that ended).
pub fn began(db: *Sqlite3, m: Modes, kept: ?Tx) void {
    const st = &db.xq.postgres;
    var tx = kept orelse st.tx_defaults;
    if (m.isolation) |i| tx.isolation = i;
    if (m.read_only) |r| tx.read_only = r;
    if (m.deferrable) |d| tx.deferrable = d;
    tx.pinned = false;
    st.tx = tx;
}

/// A savepoint ended, that opened when the transaction was read-only or
/// not (int.Savepoint.xq_read_only): it is again.
pub fn savepointEnded(db: *Sqlite3, read_only: bool) void {
    if (db.xq.postgres.tx) |*tx| tx.read_only = read_only;
}

/// Whether the statements of the open transaction go on reading the
/// snapshot it has: REPEATABLE READ and SERIALIZABLE from their first
/// query on, and any level under LOCK TABLE ... IN SHARE MODE. A statement
/// of READ COMMITTED sees what was committed when it started.
pub fn keepsSnapshot(db: *const Sqlite3) bool {
    const tx = current(db);
    if (tx.pinned) return true;
    return db.xq.queried and @backingInt(tx.isolation) >= @backingInt(Isolation.repeatable_read);
}

// ============================================================== read only

/// A statement the client gave starts: false, its error set, if the
/// transaction is read-only and does not let it.
pub fn starting(v: *Vdbe) bool {
    const db = v.db;
    if (!db.auto_commit) _ = open(db);
    if (!current(db).read_only) return true;
    var buf: [80]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (!(refused(v, &w) catch true)) return true;
    aux.vdbeErrorState(v, .of("25006"), "cannot execute {s} in a read-only transaction", .{w.buffered()});
    return false;
}

/// Whether statement `v` does not run in a read-only transaction, its name
/// as PostgreSQL's error has it in `w`.
fn refused(v: *const Vdbe, w: *std.Io.Writer) std.Io.Writer.Error!bool {
    const cmd = &v.xq_command;
    if (try isDdl(cmd, w)) return true;
    switch (cmd.verb) {
        .copy => {
            if (v.xq_copy == null or !v.xq_copy.?.from or !touches(v, true)) return false;
            try w.writeAll("COPY FROM");
            return true;
        },
        .explain => {
            // Only what EXPLAIN ANALYZE runs.
            if (cmd.analyzed == .other or !touches(v, true)) return false;
            try writeVerb(w, cmd.analyzed);
            return true;
        },
        .insert, .update, .delete, .merge, .select, .declare, .pragma => {
            // (A query that calls nextval() is one that writes: the
            // function says so itself.)
            if (!cmd.advances and touches(v, true)) {
                try writeVerb(w, cmd.verb);
                return true;
            }
            if (cmd.locks == .none or !(cmd.verb == .declare or touches(v, false))) return false;
            try w.print("SELECT {s}", .{lockName(cmd.locks)});
            return true;
        },
        else => return false,
    }
}

/// refused() of a statement that never runs in a read-only transaction,
/// whatever it is of.
fn isDdl(cmd: *const command.Command, w: *std.Io.Writer) std.Io.Writer.Error!bool {
    switch (cmd.verb) {
        .create => {
            if (cmd.as_query and cmd.into) {
                try w.writeAll("SELECT INTO");
            } else {
                try w.print("{f}", .{cmd});
                if (cmd.as_query and std.mem.eql(u8, cmd.object, "TABLE")) try w.writeAll(" AS");
            }
            return true;
        },
        .drop, .alter, .refresh, .comment => {
            try w.print("{f}", .{cmd});
            return true;
        },
        .truncate => {
            try w.writeAll("TRUNCATE TABLE");
            return true;
        },
        else => return false,
    }
}

/// A statement did not compile: in a read-only transaction the error of DDL
/// is that one, as PostgreSQL looks at what it is before what it names (but
/// for its syntax, and the query of CREATE TABLE AS).
pub fn refuseFailed(p: *int.Parse) void {
    const db = p.db;
    const cmd = &p.xq_command;
    if (db.n_vdbe_exec != 0 or cmd.as_query or !current(db).read_only) return;
    if (p.err_msg == null or p.rc == int.RC.NOMEM) return;
    if (p.err_state) |s| if (std.mem.eql(u8, &s.sqlstate, "42601")) return;
    var buf: [80]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (isDdl(cmd, &w) catch false) @import("../../sql/util.zig").errorMsgState(p, null, .of("25006"), "cannot execute {s} in a read-only transaction", .{w.buffered()});
}

fn writeVerb(w: *std.Io.Writer, verb: command.Verb) std.Io.Writer.Error!void {
    const c: command.Command = .{ .verb = verb };
    try w.print("{f}", .{c});
}

/// A locking clause as PostgreSQL writes it.
pub fn lockName(l: command.Command.Locks) []const u8 {
    return switch (l) {
        .none => "",
        .key_share => "FOR KEY SHARE",
        .share => "FOR SHARE",
        .no_key_update => "FOR NO KEY UPDATE",
        .update => "FOR UPDATE",
    };
}

/// Whether the program begins to read (or, `writing`, to write) a database
/// that is not temp.
fn touches(v: *const Vdbe, writing: bool) bool {
    for (v.ops.items) |*op| {
        if (op.opcode == .Transaction and op.p1 != 1 and (!writing or op.p2 != 0)) return true;
    }
    return false;
}

/// Whether nextval() or setval(), called by `v`, may not advance a
/// sequence of main now.
pub fn refusesSequence(v: *const Vdbe) bool {
    return current(v.db).read_only;
}

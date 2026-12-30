//! READ ONLY transactions of the MariaDB dialect (thd->tx_read_only):
//! START TRANSACTION READ ONLY | READ WRITE, SET [SESSION] TRANSACTION
//! and the variables tx_read_only and transaction_read_only.
//!
//! SET SESSION sets what a transaction begins with (State.read_only),
//! which each statement alone obeys too; SET TRANSACTION, without
//! SESSION, only what the next transaction has (State.tx_read_only), or
//! the next statement on tables with autocommit; not in a transaction
//! (1568).
//!
//! In a read-only transaction the statements that define things fail,
//! those of temporary tables too, and the ones that write or lock rows
//! (FOR UPDATE) of a table that is not temporary (1792), as MariaDB's
//! CF_DISALLOW_IN_RO_TRANS and its locks to write do. (MariaDB's DDL
//! commits the open transaction first, so that it is let after START
//! TRANSACTION READ ONLY; here it would be of the transaction, and fails.)

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const vi = @import("../../vdbe/vdbe_int.zig");
const aux = @import("../../vdbe/aux.zig");
const api = @import("../../vdbe/api.zig");
const dfunc = @import("../func.zig");
const command = @import("../../sql/command.zig");
const parser = @import("parser.zig");

const Sqlite3 = int.Sqlite3;
const Vdbe = vi.Vdbe;

const refused_state: int.ErrorState = .numbered("25006", 1792);
const refused_msg = "Cannot execute statement in a READ ONLY transaction";
const changed_state: int.ErrorState = .numbered("25001", 1568);
const changed_msg = "Transaction characteristics can't be changed while a transaction is in progress";

/// The characteristics of START TRANSACTION (`start`) or SET TRANSACTION,
/// to the end of the statement: each at most once.
pub fn modes(s: *parser.Parser, start: bool) parser.Error!command.Command.Modes {
    var m: command.Command.Modes = .{};
    var snapshot = false;
    if (s.atStmtEnd()) return if (start) m else s.c.syntaxError();
    while (true) {
        if (start and s.c.isKw("WITH")) {
            if (snapshot) return s.c.syntaxError();
            s.c.skip();
            try s.c.expectKw("CONSISTENT");
            try s.c.expectKw("SNAPSHOT");
            snapshot = true;
        } else if (s.c.isKw("READ")) {
            if (m.read_only != null) return s.c.syntaxError();
            s.c.skip();
            m.read_only = s.c.eatKw("ONLY");
            if (!m.read_only.?) try s.c.expectKw("WRITE");
        } else if (!start and s.c.isKw("ISOLATION")) {
            if (m.isolation != null) return s.c.syntaxError();
            s.c.skip();
            try s.c.expectKw("LEVEL");
            m.isolation = if (s.c.eatKw("SERIALIZABLE")) .serializable else if (s.c.eatKw("REPEATABLE")) blk: {
                try s.c.expectKw("READ");
                break :blk .repeatable_read;
            } else blk: {
                try s.c.expectKw("READ");
                if (s.c.eatKw("COMMITTED")) break :blk .read_committed;
                try s.c.expectKw("UNCOMMITTED");
                break :blk .read_uncommitted;
            };
        } else return s.c.syntaxError();
        if (!s.c.eatOp(",")) break;
    }
    if (!s.atStmtEnd()) return s.c.syntaxError();
    return m;
}

/// xq_maria_next_tx(read_only): SET TRANSACTION: whether the next
/// transaction is read-only (NULL: not said).
pub fn nextTxFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem) void {
    const db = api.contextDbHandle(ctx);
    if (!db.auto_commit) return api.resultErrorState(ctx, changed_state, changed_msg);
    if (api.valueType(argv[0]) != vi.SQLITE_NULL) {
        db.xq.mariadb.tx_read_only = api.valueInt64(argv[0]) != 0;
        db.xq.mariadb.tx_begun = false;
    }
    api.resultNull(ctx);
}

/// SET SESSION tx_read_only: of the transactions that begin from now on.
pub fn setDefault(db: *Sqlite3, on: bool) void {
    const st = &db.xq.mariadb;
    st.read_only = on;
    if (db.auto_commit) st.tx_read_only = on;
}

/// A transaction began by `v`, with its modes; `kept`: the read-only of
/// the one COMMIT AND CHAIN ended.
pub fn began(v: *const Vdbe, kept: bool) void {
    const st = &v.db.xq.mariadb;
    if (v.xq_command.verb != .begin) st.tx_read_only = kept;
    if (v.xq_command.modes.read_only) |b| st.tx_read_only = b;
    st.tx_begun = true;
}

/// The transaction ended, or a statement of its own: SET TRANSACTION was
/// for it.
pub fn ended(db: *Sqlite3) void {
    const st = &db.xq.mariadb;
    if (!st.tx_begun) return;
    st.tx_begun = false;
    st.tx_read_only = st.read_only;
}

/// A statement the client gave starts: false, its error set, if the
/// transaction is read-only and does not let it.
pub fn starting(v: *Vdbe) bool {
    const st = &v.db.xq.mariadb;
    if (refused(v)) {
        aux.vdbeErrorState(v, refused_state, refused_msg, .{});
        return false;
    }
    if (touches(v, false)) st.tx_begun = true;
    return true;
}

fn refused(v: *const Vdbe) bool {
    const db = v.db;
    if (v.explain != .none or !(db.xq.mariadb.tx_read_only or db.xq.mariadb.read_only)) return false;
    return switch (v.xq_command.verb) {
        .begin, .commit, .rollback, .savepoint, .release, .set, .show, .use, .analyze, .explain => false,
        .create, .drop, .alter, .truncate => refusesDdl(db),
        .lock => db.xq.mariadb.tx_read_only and v.xq_command.locks == .update,
        else => db.xq.mariadb.tx_read_only and touches(v, v.xq_command.locks != .update),
    };
}

/// DDL alone begins by ending the transaction that SET TRANSACTION was
/// for: it obeys the session's default.
fn refusesDdl(db: *const Sqlite3) bool {
    return if (db.auto_commit) db.xq.mariadb.read_only else db.xq.mariadb.tx_read_only;
}

/// Whether LOCK TABLES' `tab` is a temporary one (null: no such table).
pub fn isTemp(db: *Sqlite3, tab: ?*int.Table) bool {
    const t = tab orelse return false;
    return @import("../../sql/prepare.zig").schemaToIndex(db, t.schema) == 1;
}

/// Whether `v` reads (or with `writing`, writes) a table that is not
/// temporary.
fn touches(v: *const Vdbe, writing: bool) bool {
    for (v.ops.items) |*op| {
        if (op.opcode == .Transaction and op.p1 != 1 and (!writing or op.p2 != 0)) return true;
    }
    return false;
}

/// The error of a statement that does not compile: DDL in a read-only
/// transaction fails before what it names is looked for.
pub fn refuseFailed(p: *int.Parse) void {
    if (p.err_msg == null or p.rc == int.RC.NOMEM or !refusesDdl(p.db)) return;
    switch (p.xq_command.verb) {
        .create, .drop, .alter, .truncate => {},
        else => return,
    }
    if (p.err_state) |s| if (std.mem.eql(u8, &s.sqlstate, "42601")) return;
    p.err_msg = p.arena.dupeSentinel(u8, refused_msg, 0) catch return;
    p.err_state = refused_state;
    p.db.err_byte_offset = -1;
}

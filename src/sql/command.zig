//! What a statement is: its verb and, for DDL, the kind of object, as the
//! user wrote it (a dialect's MERGE lowered to a script of steps is a
//! MERGE, its SHOW run as a query a SHOW). The frontend that parses a
//! statement records it in the Parse (ir.stmt.command()), the program
//! keeps it (Vdbe.xq_command), and the reports the protocols send when a
//! statement completes name it (Stmt.command(): PostgreSQL's command tag,
//! MySQL's OK packet).
//!
//! The first record stays: a frontend's own comes before what it lowers
//! the statement to, whose builders record theirs (lower.statement() by
//! the tree, SQLite's parser by the grammar). PostgreSQL's EXECUTE records
//! none, so that its command is that of the statement it runs.

const std = @import("std");

pub const Verb = enum {
    select,
    insert,
    update,
    delete,
    merge,
    create,
    drop,
    alter,
    /// REFRESH MATERIALIZED VIEW (PostgreSQL's).
    refresh,
    truncate,
    begin,
    commit,
    rollback,
    savepoint,
    release,
    set,
    /// RESET (PostgreSQL's), a SET of the default.
    reset,
    show,
    /// COMMENT ON (PostgreSQL's, Oracle's).
    comment,
    explain,
    pragma,
    attach,
    detach,
    vacuum,
    analyze,
    reindex,
    use,
    declare,
    execute,
    /// PostgreSQL's cursors: FETCH, MOVE, CLOSE (`CLOSE ALL`: object "ALL").
    fetch,
    move,
    close,
    /// PostgreSQL's PREPARE, DEALLOCATE (`ALL`), DISCARD (object `ALL`,
    /// `PLANS`, `SEQUENCES`, `TEMP`), LOCK (object `TABLE`).
    prepare,
    deallocate,
    discard,
    lock,
    copy,
    /// PostgreSQL's LISTEN, UNLISTEN, NOTIFY.
    listen,
    unlisten,
    notify,
    /// PostgreSQL's DO.
    do,
    other,
};

pub const Command = struct {
    verb: Verb,
    /// For CREATE, DROP and ALTER, the kind of object, upper case and
    /// without modifiers (`CREATE UNIQUE INDEX` is "INDEX", `CREATE OR
    /// REPLACE VIEW` is "VIEW"); empty for another verb or a kind not
    /// known. Static.
    object: []const u8 = "",
    /// CREATE TABLE ... AS query (PostgreSQL's tag is `SELECT n`).
    as_query: bool = false,
    /// A ROLLBACK TO a savepoint.
    to_savepoint: bool = false,
    /// A COMMIT or ROLLBACK with AND CHAIN: another transaction begins.
    chain: bool = false,
    /// A BEGIN written START TRANSACTION (PostgreSQL's tag is that).
    start: bool = false,
    /// The modes a BEGIN gives its transaction (PostgreSQL's).
    modes: Modes = .{},
    /// CREATE TABLE ... AS query written SELECT ... INTO.
    into: bool = false,
    /// The rows a query locks (FOR UPDATE ...), and whether it waits for
    /// them.
    locks: Locks = .none,
    nowait: bool = false,
    /// The query calls nextval() or setval() itself.
    advances: bool = false,
    /// The statement of an EXPLAIN ANALYZE, which PostgreSQL runs.
    analyzed: Verb = .other,

    /// PostgreSQL's locking clauses, weakest first.
    pub const Locks = enum { none, key_share, share, no_key_update, update };
    pub const Isolation = enum { read_uncommitted, read_committed, repeatable_read, serializable };
    /// The modes of a transaction, null where not said.
    pub const Modes = struct {
        isolation: ?Isolation = null,
        read_only: ?bool = null,
        deferrable: ?bool = null,

        pub fn any(m: Modes) bool {
            return m.isolation != null or m.read_only != null or m.deferrable != null;
        }
    };

    /// The words of the command upper case, as PostgreSQL's command tag
    /// has them ("CREATE TABLE", "SELECT", "START TRANSACTION").
    pub fn format(c: *const Command, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (c.start) return w.writeAll("START TRANSACTION");
        var name: [16]u8 = undefined;
        try w.writeAll(std.ascii.upperString(&name, @tagName(c.verb)));
        if (c.object.len > 0) try w.print(" {s}", .{c.object});
    }
};

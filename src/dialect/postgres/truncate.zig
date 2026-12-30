//! TRUNCATE [TABLE] [ONLY] name [*] [, ...] [RESTART IDENTITY | CONTINUE
//! IDENTITY] [CASCADE | RESTRICT].
//!
//! The b-trees of the tables are cleared by one program (delete.zig's
//! clearTable()), all or none: no trigger fires and no foreign key is
//! looked at. PostgreSQL's rule stands for them: a table another one
//! refers to is truncated with it, or not at all (0A000), so that no row
//! is left without its parent; CASCADE truncates the others too, each
//! with a NOTICE. RESTART IDENTITY starts the sequences the tables' own
//! columns own again (and SQLite's counter of an AUTOINCREMENT table).
//!
//! A violation deferred may be of a row that goes: PostgreSQL refuses to
//! truncate a table with pending trigger events (55006), and so does the
//! program when a violation of a deferrable foreign key is counted, which
//! is not known of which row.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const build = @import("../../sql/build.zig");
const delete = @import("../../sql/delete.zig");
const aux = @import("../../vdbe/aux.zig");
const lower = @import("../../ir/lower.zig");
const catalog = @import("../../catalog/catalog.zig");
const dconstraint = @import("../constraint.zig");
const parser = @import("parser.zig");
const commands = @import("commands.zig");
const depend = @import("depend.zig");
const ddl = @import("ddl.zig");
const pgcatalog = @import("pgcatalog.zig");
const setconstraints = @import("setconstraints.zig");
const util = @import("../../sql/util.zig");

const Parser = parser.Parser;
const Error = commands.Error;

pub fn statement(ps: *Parser) Error!void {
    const a = ps.arena;
    ps.c.skip(); // TRUNCATE
    _ = commands.eatWord(ps, "table");
    var names: std.ArrayList(parser.QName) = .empty;
    while (true) {
        if (commands.eatWord(ps, "only")) {
            const paren = ps.c.eat(.lparen);
            try names.append(a, try ps.qname());
            if (paren) _ = try ps.c.expect(.rparen);
        } else {
            try names.append(a, try ps.qname());
            _ = ps.c.eatOp("*");
        }
        if (!ps.c.eat(.comma)) break;
    }
    var restart = false;
    if (commands.eatWord(ps, "restart")) {
        try commands.expectWord(ps, "identity");
        restart = true;
    } else if (commands.eatWord(ps, "continue")) try commands.expectWord(ps, "identity");
    const cascade = commands.eatWord(ps, "cascade");
    if (!cascade) _ = commands.eatWord(ps, "restrict");
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();

    const p = ps.p.?;
    try ps.readSchema();
    var tables: std.ArrayList(*int.Table) = .empty;
    for (names.items) |q| {
        const t = try find(ps, q);
        if (!has(tables.items, t)) try tables.append(a, t);
    }
    const named = tables.items.len;
    if (p.db.flags.ForeignKeys) try referring(ps, &tables, cascade);
    try refusePending(ps, tables.items);
    for (tables.items) |t| {
        if (t.isVirtual()) {
            // (Its module's own rows, deleted one by one.)
            var l: lower.Lowerer = .init(p, ps.c.sql);
            try l.statement(.{ .truncate = try @import("../../ir/tree.zig").new(a, @import("../../ir/tree.zig").Truncate, .{
                .table = .{ .schema = .{ .text = catalog.schemaName(p.db, t) }, .name = .{ .text = t.name } },
            }) });
        } else delete.clearTable(p, t);
        if (p.n_err > 0) return error.Failed;
    }
    if (restart) for (tables.items) |t| restartIdentity(p, t);
    // (After the errors: a statement that fails has none.)
    for (tables.items[named..]) |t| util.noticeFmt(p, "00000", "truncate cascades to table \"{s}\"", .{ddl.shown(p.db, t.name)});
}

fn has(tables: []const *int.Table, t: *const int.Table) bool {
    for (tables) |x| if (x == t) return true;
    return false;
}

/// The table `q`, or PostgreSQL's error of a relation that is none
/// (truncate_check_rel()).
fn find(ps: *Parser, q: parser.QName) Error!*int.Table {
    const p = ps.p.?;
    const db = p.db;
    if (q.schema) |s| {
        const system = std.mem.eql(u8, s.text, "pg_catalog") or std.mem.eql(u8, s.text, "information_schema");
        // (Of a schema that does not exist: qualified()'s 3F000.)
        if (!system) _ = ps.qualified(s, q.name) catch |err| {
            ps.c.diag.pos = null;
            return err;
        };
    }
    if (try ps.catalogView(q) != null) {
        const nsp = if (q.schema != null and std.mem.eql(u8, q.schema.?.text, "information_schema")) pgcatalog.oid_information_schema else pgcatalog.oid_pg_catalog;
        const table = if (pgcatalog.system.relByName(nsp, q.name.text)) |r| r.kind == 'r' else false;
        if (table and nsp == pgcatalog.oid_pg_catalog) return ps.c.failState(null, .of("42501"), "permission denied: \"{s}\" is a system catalog", .{q.name.text});
        return notTable(ps, q);
    }
    const r = try ps.lookup(q, .relation);
    const schema: ?[]const u8 = if (r.q.schema) |s| s.text else null;
    const t = build.findTable(db, r.q.name.text, schema) orelse {
        if (ddl.kindOf(p, r.q.name.text, schema) != null) return notTable(ps, q);
        return ps.c.failState(null, .of("42P01"), "relation \"{s}\" does not exist", .{q.name.text});
    };
    if (t.isView() or catalog.matview.is(db, t)) return notTable(ps, q);
    return t;
}

fn notTable(ps: *Parser, q: parser.QName) Error {
    return ps.c.failState(null, .of("42809"), "\"{s}\" is not a table", .{q.name.text});
}

/// The tables with a foreign key to one of `tables` that are not among
/// them: with `cascade` added, and those that refer to these, in the
/// order PostgreSQL finds them (heap_truncate_find_FKs()); else an error.
fn referring(ps: *Parser, tables: *std.ArrayList(*int.Table), cascade: bool) Error!void {
    const p = ps.p.?;
    var d: ddl.Ddl = .init(p, ps.c.sql);
    // (A foreign key is of its table's database.)
    var all: std.ArrayList(*int.Table) = .empty;
    for (p.db.dbs.items, 0..) |*x, i| {
        if (x.bt == null) continue;
        const used = for (tables.items) |t| {
            if (t.schema == x.schema) break true;
        } else false;
        if (used) for (try depend.relations(&d, i)) |t| if (t.isOrdinary() and t.schema == x.schema) try all.append(ps.arena, t);
    }
    while (true) {
        const known = try ps.arena.dupe(*int.Table, tables.items);
        for (all.items) |t| {
            const parent = refersTo(t, known) orelse continue;
            if (has(tables.items, t)) continue;
            if (!cascade) {
                const child = ddl.shown(p.db, t.name);
                return ps.failFields(null, .of("0A000"), .{
                    .message = "cannot truncate a table referenced in a foreign key constraint",
                    .detail = try std.fmt.allocPrint(ps.arena, "Table \"{s}\" references \"{s}\".", .{ child, ddl.shown(p.db, parent.name) }),
                    .hint = try std.fmt.allocPrint(ps.arena, "Truncate table \"{s}\" at the same time, or use TRUNCATE ... CASCADE.", .{child}),
                });
            }
            try tables.append(ps.arena, t);
        }
        if (tables.items.len == known.len) return;
    }
}

/// The first of `parents` a foreign key of `t` refers to.
fn refersTo(t: *int.Table, parents: []const *int.Table) ?*int.Table {
    var fk = t.u.tab.fkey;
    while (fk) |k| : (fk = k.next_from) for (parents) |x| {
        if (x.schema == t.schema and std.ascii.eqlIgnoreCase(k.to, x.name)) return x;
    };
    return null;
}

/// Fail when it runs, if violations are deferred and one of `tables` has
/// a deferrable foreign key (all that refer to them are among them).
fn refusePending(ps: *Parser, tables: []const *int.Table) Error!void {
    const p = ps.p.?;
    const t = for (tables) |t| {
        if (!t.isOrdinary()) continue;
        var fk = t.u.tab.fkey;
        while (fk) |k| : (fk = k.next_from) if (setconstraints.deferrable(k)) break;
        if (fk != null) break t;
    } else return;
    const v = build.getVdbe(p) orelse return error.OutOfMemory;
    const none = aux.newLabel(p);
    _ = aux.emit(v, .FkIfZero, .{ 1, none });
    const msg = try std.fmt.allocPrint(ps.arena, "cannot TRUNCATE \"{s}\" because it has pending trigger events", .{ddl.shown(p.db, t.name)});
    build.haltDialectConstraint(p, .Halt, int.RC.ERROR, int.OE.Abort, try dconstraint.encodeError(ps.arena, .of("55006"), .{}, msg), .none);
    aux.place(v, none);
}

/// RESTART IDENTITY of `t`, when the statement runs.
fn restartIdentity(p: *int.Parse, t: *int.Table) void {
    const schema = catalog.schemaName(p.db, t);
    // (Those of a temporary table are temporary.)
    const of = if (std.mem.eql(u8, schema, "temp")) "temp" else catalog.main_schema;
    if (catalog.exists(p.db, schema) and catalog.sequence.exists(p.db, of)) {
        catalog.codeExecFmt(p, schema, "UPDATE %Q.xq_sequence SET last_value=start_value,is_called=0 WHERE name IN (SELECT value FROM %Q.xq_catalog WHERE tbl=%Q AND " ++ catalog.owned_sequence ++ ")", &.{
            .{ .str = of }, .{ .str = schema }, .{ .str = t.name },
        });
    }
    if (t.tab_flags.Autoincrement) catalog.codeExecFmt(p, schema, "DELETE FROM %Q.sqlite_sequence WHERE name=%Q", &.{ .{ .str = schema }, .{ .str = t.name } });
}

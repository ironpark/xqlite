//! PostgreSQL's CREATE TABLE ... AS query [WITH [NO] DATA] and SELECT ...
//! INTO: a table of the columns of the query's result, of their types, as
//! CREATE TABLE makes one (SQLite's own CREATE TABLE AS makes columns of
//! no type, in which a numeric is bytes to a client).
//!
//! WITH DATA is two statements of the dialect run all or none
//! (alter.steps()): itself WITH NO DATA, and INSERT INTO the table of the
//! query. The first resolves the query to know its columns' names and
//! types (dml.probe()). The parameters of the statement are those of its
//! steps (txn.zig's execDialect()).

const std = @import("std");
const tree = @import("../../ir/tree.zig");
const lower = @import("../../ir/lower.zig");
const build = @import("../../sql/build.zig");
const aux = @import("../../vdbe/aux.zig");
const dialect = @import("../dialect.zig");
const parser = @import("parser.zig");
const matview = @import("matview.zig");
const depend = @import("depend.zig");
const ddl = @import("ddl.zig");
const dml = @import("dml.zig");
const alter = @import("alter.zig");

const Parser = parser.Parser;
const Error = parser.Error || lower.Error;
const Quoted = dialect.Quoted('"');

/// The command of one that makes no rows, whose tag has no count.
const no_rows: @import("../../sql/command.zig").Command = .{ .verb = .create, .object = "TABLE AS" };

/// CREATE TABLE `ct` (its as_select) of the statement `ps` read.
pub fn create(ps: *Parser, ct: *const tree.CreateTable) Error!void {
    const p = ps.p.?;
    const db = p.db;
    const a = ps.arena;
    const sql = ps.c.sql;
    const s = ct.as_select.?;
    const from = ps.create_as.?;
    var d: ddl.Ddl = .init(p, sql);
    try ps.readSchema();
    if (s.with) |w| for (w.ctes) |c| if (c.dml != null) return ps.unsupported(ct.name.name.pos, "a data-modifying WITH in CREATE TABLE AS");

    const name = ct.name.name;
    const schema: []const u8 = if (ct.temp) "temp" else if (ct.name.schema) |z| z.text else "main";
    if (ddl.relationExists(db, name.text, schema) or (!ct.temp and ddl.sequenceExists(db, name.text))) {
        if (!ct.if_not_exists) return ps.c.failState(null, .of("42P07"), "relation \"{s}\" already exists", .{ddl.shown(db, name.text)});
        p.xq_command = no_rows;
        _ = build.getVdbe(p);
        return ddl.notice(p, "42P07", "relation \"{s}\" already exists, skipping", .{ddl.shown(db, name.text)});
    }

    const probed = try dml.probe(ps, s);
    if (from.cols.len > probed.len) return ps.c.failState(null, .of("42601"), "too many column names were specified", .{});
    if (probed.len == 0) return ps.unsupported(name.pos, "a table without columns");
    // VALUES has no names of its own.
    var body: *const tree.Body = s.body;
    while (body.* == .compound or body.* == .nested) body = if (body.* == .compound) body.compound.left else body.nested.body;
    const defs = try a.alloc(tree.ColumnDef, probed.len);
    for (defs, probed, 0..) |*def, c, i| {
        const n = if (i < from.cols.len) from.cols[i].text else if (body.* == .values) try std.fmt.allocPrint(a, "column{d}", .{i + 1}) else c.name;
        for (defs[0..i]) |x| if (std.mem.eql(u8, x.name.text, n)) return ps.c.failState(null, .of("42701"), "column \"{s}\" specified more than once", .{n});
        def.* = try matview.columnDef(ps, ddl.shown(db, name.text), .{ .text = n, .pos = name.pos }, c.spelling, true);
    }
    try dml.takeParams(ps);

    if (from.data) {
        const target = try depend.qualified(&d, schema, name.text);
        var cols: std.ArrayList(u8) = .empty;
        for (from.cols, 0..) |c, i| try cols.print(a, "{s}{f}", .{ if (i == 0) "(" else ", ", Quoted{ .z = c.text } });
        if (from.cols.len > 0) try cols.append(a, ')');
        // Its tag counts the rows (SELECT n).
        if (build.getVdbe(p)) |vm| aux.countChanges(vm);
        return alter.steps(&d, &.{
            try std.fmt.allocPrintSentinel(a, "CREATE {s}TABLE {s}{s} AS {s} WITH NO DATA", .{ if (ct.temp) "TEMP " else "", target, cols.items, from.query }, 0),
            try std.fmt.allocPrintSentinel(a, "INSERT INTO {s} {s}", .{ target, from.query }, 0),
        });
    }
    p.xq_command = no_rows;
    var x = ct.*;
    x.as_select = null;
    x.columns = defs;
    try d.statement(.{ .create_table = &x });
}

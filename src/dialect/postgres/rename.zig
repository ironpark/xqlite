//! The renames SQLite's ALTER TABLE does not have, that migration tools
//! send after they rename a table or a column:
//!
//!   ALTER INDEX i RENAME TO j
//!   ALTER TABLE t RENAME CONSTRAINT a TO b
//!   ALTER SEQUENCE s RENAME TO r
//!   ALTER VIEW v RENAME TO w
//!   ALTER TABLE x RENAME TO y          of an index, a sequence or a view
//!
//! An index and a view are renamed in the text of sqlite_schema, which is
//! then read again; the index of a key is its constraint, and a
//! constraint's name is in the catalog (names.zig) or, of a CHECK and of
//! a foreign key, in the text of its table. A sequence is a row of
//! xq_sequence, and named by the catalog's entries of the column it
//! numbers. A view or a sequence that a view, a DEFAULT or a generated
//! column names is not renamed (0A000): it is named in their text.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const tree = @import("../../ir/tree.zig");
const ir = @import("../../ir/ir.zig");
const coldef = @import("../../ir/coldef.zig");
const build = @import("../../sql/build.zig");
const api = @import("../../vdbe/api.zig");
const catalog = @import("../../catalog/catalog.zig");
const dconstraint = @import("../constraint.zig");
const dialect = @import("../dialect.zig");
const Quoted = dialect.Quoted('"');
const Violation = dialect.Violation;
const parser = @import("parser.zig");
const pgcatalog = @import("pgcatalog.zig");
const alter = @import("alter.zig");
const ddl = @import("ddl.zig");
const depend = @import("depend.zig");
const naming = @import("names.zig");
const sequences = @import("sequences.zig");

const Parser = parser.Parser;
const Ddl = ddl.Ddl;
const Error = sequences.Error;
const Kind = tree.ObjectKind;
const eql = std.mem.eql;

/// Compile one of the statements above; false (nothing read) for another.
pub fn statement(ps: *Parser) Error!bool {
    if (!ps.c.isKw("alter")) return false;
    const kind: Kind = inline for (.{ .{ "table", .table }, .{ "index", .index }, .{ "sequence", .sequence }, .{ "view", .view } }) |k| {
        if (ps.c.isKwAt(1, k[0])) break k[1];
    } else return false;
    const p = ps.p.?;
    const here = ps.c.mark();
    ps.c.skip();
    ps.c.skip();
    const if_exists = try ps.c.ifExists();
    if (kind == .table) _ = ps.c.eatKw("only");
    const q = ps.qname() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // (Its own error.)
        error.ParseFailed => return if (kind == .index) err else blk: {
            ps.c.reset(here);
            break :blk false;
        },
    };
    const at = ps.c.peek();
    if (!ps.c.eatKw("rename")) {
        if (kind == .index) return ps.c.failState(at.start, .of("0A000"), "this ALTER INDEX is not supported (RENAME TO)", .{});
        ps.c.reset(here);
        return false;
    }
    const constraint = kind == .table and ps.c.isKw("constraint");
    if (!constraint and !ps.c.isKw("to")) {
        // A column.
        if (kind == .view) return ps.c.failState(at.start, .of("0A000"), "ALTER VIEW ... RENAME COLUMN is not supported", .{});
        ps.c.reset(here);
        return false;
    }
    try ps.readSchema();
    const full = try sequences.nameOf(ps, q, switch (kind) {
        .table, .view => .relation,
        .index => .index,
        .sequence => .sequence,
    });
    const found = ddl.kindOf(p, full, null);
    if (kind == .table and !constraint and (found == .table or found == null)) {
        ps.c.reset(here);
        return false;
    }
    ir.stmt.command(p, .{ .verb = .alter, .object = switch (kind) {
        .table => "TABLE",
        .index => "INDEX",
        .sequence => "SEQUENCE",
        .view => "VIEW",
    } });
    const old = if (constraint) blk: {
        ps.c.skip();
        break :blk try ps.colId();
    } else null;
    try ps.c.expectKw("to");
    const to = try ps.colId();
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
    const is = found orelse {
        try sequences.missing(ps, q, if_exists);
        return true;
    };
    var d: Ddl = .init(p, ps.c.sql);
    if (kind != .table and is != kind) return ps.c.failState(null, .of("42809"), "\"{s}\" is not {s}", .{ q.name.text, switch (kind) {
        .index => "an index",
        .sequence => "a sequence",
        else => "a view",
    } });
    if (old) |n| {
        const tab = build.findTable(p.db, full, null);
        if (tab == null or !tab.?.isOrdinary()) return ddlcheckKind(ps, q, is);
        try renameConstraint(&d, tab.?, n.text, to.text);
        return true;
    }
    const new = try std.mem.concat(ps.arena, u8, &.{ sequences.prefix(full), to.text });
    switch (is) {
        .index => try renameIndex(&d, full, new),
        .sequence => try renameSequence(&d, full, new),
        .view => try renameView(&d, build.findTable(p.db, full, null).?, new),
        .table => unreachable,
    }
    try d.l.check();
    return true;
}

fn ddlcheckKind(ps: *Parser, q: parser.QName, kind: Kind) Error {
    return ps.failFields(null, .of("42809"), .{
        .message = try std.fmt.allocPrint(ps.arena, "\"{s}\" is not a table", .{q.name.text}),
        .detail = if (kind == .view) "This operation is not supported for views." else null,
    });
}

/// An error if a relation of database `schema` is called `name`.
fn free(d: *Ddl, schema: []const u8, name: []const u8) Error!void {
    const p = d.l.p;
    if (ddl.relationExists(p.db, name, schema) or ddl.sequenceExists(p.db, name) or try naming.isKey(p, schema, name))
        return d.l.failState(alter.nowhere, .of("42P07"), "relation \"{s}\" already exists", .{ddl.shown(p.db, name)});
}

fn schemaText(d: *Ddl, schema: []const u8, kind: []const u8, name: []const u8) Error![:0]const u8 {
    const p = d.l.p;
    var q = catalog.Query.initFmt(p.db, "SELECT sql FROM \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " WHERE type=%Q AND name=%Q", &.{ .{ .str = schema }, .{ .str = kind }, .{ .str = name } }) catch return error.Failed;
    defer q.deinit();
    const z = if (q.step() catch return error.Failed) api.columnText(q.v, 0) else null;
    return p.arena.dupeSentinel(u8, z orelse return d.l.fail(0, "{s} \"{s}\" has no text", .{ kind, name }), 0);
}

/// The text `sql` of CREATE INDEX or CREATE VIEW with the name `new`.
fn withName(d: *Ddl, sql: []const u8, new: []const u8) Error![]const u8 {
    const a = d.l.p.arena;
    var s = try pgcatalog.Scanner.init(a, sql);
    var after = false;
    while (true) {
        const t = s.next();
        if (t.kind == .eof) return d.l.fail(0, "the text of \"{s}\" could not be read", .{new});
        if (after) {
            for ([_][]const u8{ "if", "not", "exists" }) |w| {
                if (t.kind == .word and std.ascii.eqlIgnoreCase(t.text, w)) break;
            } else return std.fmt.allocPrint(a, "{s}{f}{s}", .{ sql[0..t.start], Quoted{ .z = new }, sql[t.end..] });
        } else if (t.kind == .word and (std.ascii.eqlIgnoreCase(t.text, "index") or std.ascii.eqlIgnoreCase(t.text, "view"))) after = true;
    }
}

fn rewrite(d: *Ddl, schema: []const u8, kind: []const u8, old: []const u8, new: []const u8) Error!void {
    const p = d.l.p;
    const i_db = catalog.schemaIndex(p, schema) orelse return error.Failed;
    const text = try withName(d, try schemaText(d, schema, kind, old), new);
    build.nestedParse(p, "UPDATE \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " SET name=%Q, tbl_name=CASE type WHEN 'view' THEN %Q ELSE tbl_name END, sql=%Q WHERE type=%Q AND name=%Q", &.{
        .{ .str = schema }, .{ .str = new }, .{ .str = new }, .{ .str = text }, .{ .str = kind }, .{ .str = old },
    });
    try d.l.check();
    try alter.reload(d, i_db);
}

fn renameIndex(d: *Ddl, old: []const u8, new: []const u8) Error!void {
    const p = d.l.p;
    const ix = build.findIndex(p.db, old, null) orelse {
        // The index of a key.
        for ([_][]const u8{ "main", "temp" }) |schema| if (try naming.keyTable(p, schema, old)) |t| {
            return renameConstraint(d, t, Violation.bare(old), Violation.bare(new));
        };
        return d.l.failState(alter.nowhere, .of("42P01"), "relation \"{s}\" does not exist", .{ddl.shown(p.db, old)});
    };
    const schema = catalog.schemaName(p.db, ix.table);
    try free(d, schema, new);
    // (A UNIQUE constraint that is this index: its name in the catalog.)
    if (pgcatalog.indexIsConstraint(catalog.metaOf(p.db, ix.table) catch null, ix.table, ix)) try renameRecord(d, schema, ix.table.name, Violation.bare(old), Violation.bare(new));
    try rewrite(d, schema, "index", old, new);
}

fn renameRecord(d: *Ddl, schema: []const u8, table: []const u8, old: []const u8, new: []const u8) Error!void {
    if (!catalog.exists(d.l.p.db, schema)) return;
    catalog.codeExecFmt(d.l.p, schema, "UPDATE %Q.xq_catalog SET value=%Q WHERE tbl=%Q AND col='' AND key LIKE 'constraint:%%' AND value=%Q", &.{
        .{ .str = schema }, .{ .str = new }, .{ .str = table }, .{ .str = old },
    });
}

fn renameConstraint(d: *Ddl, tab: *int.Table, old: []const u8, new: []const u8) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const bare = Violation.bare(tab.name);
    const t = try alter.target(d, tab);
    const m = catalog.metaOf(p.db, tab) catch null;
    // A key, whose index has its name.
    if (try pgcatalog.keyConstraint(a, p.db, tab, bare, old)) |k| {
        try unused(d, t, new);
        try free(d, t.schema, try std.mem.concat(a, u8, &.{ sequences.prefix(tab.name), new }));
        const cols = k.cols orelse return d.l.failState(alter.nowhere, .of("0A000"), "constraint \"{s}\" of relation \"{s}\" cannot be renamed", .{ old, bare });
        const primary = if (k.index) |x| x.idx_type == .primarykey else true;
        return record(d, t, if (primary) .primary_key else .unique, cols, new);
    }
    // One that is an index alone.
    var ix = tab.index;
    while (ix) |x| : (ix = x.next) if (pgcatalog.indexIsConstraint(m, tab, x) and eql(u8, Violation.bare(x.name), old)) {
        return renameIndex(d, x.name, try std.mem.concat(a, u8, &.{ sequences.prefix(tab.name), new }));
    };
    for (tab.cols) |*c| if (c.not_null != .None or c.col_flags.PRIMKEY) {
        if (!eql(u8, try naming.of(a, m, .not_null, bare, &.{c.name()}), old)) continue;
        try unused(d, t, new);
        return record(d, t, .not_null, &.{c.name()}, new);
    };
    // A CHECK or a foreign key: its name in the text.
    const c = try alter.defaultNamed(d, t, old) orelse return d.l.failState(alter.nowhere, .of("42704"), "constraint \"{s}\" for table \"{s}\" does not exist", .{ old, bare });
    try unused(d, t, new);
    var edits = [_]coldef.Edit{if (c.name) |n| blk: {
        const start = @intFromPtr(n.ptr) - @intFromPtr(t.sql.ptr);
        break :blk .{ .start = start, .end = start + n.len, .text = try std.fmt.allocPrint(a, "{f}", .{Quoted{ .z = new }}) };
    } else .{ .start = c.start, .end = c.start, .text = try std.fmt.allocPrint(a, "CONSTRAINT {f} ", .{Quoted{ .z = new }}) }};
    try alter.write(d, t, &edits);
    try renameRecord(d, t.schema, tab.name, old, new);
}

fn record(d: *Ddl, t: alter.Target, kind: Violation.Kind, cols: []const []const u8, name: []const u8) Error!void {
    catalog.codeSet(d.l.p, t.schema, t.tab.name, "", try dconstraint.key(d.l.p.arena, kind, cols), name);
}

fn unused(d: *Ddl, t: alter.Target, name: []const u8) Error!void {
    if (try naming.tableHas(d.l.p.arena, d.l.p.db, t.tab, name))
        return d.l.failState(alter.nowhere, .of("42710"), "constraint \"{s}\" for relation \"{s}\" already exists", .{ name, Violation.bare(t.tab.name) });
}

fn renameSequence(d: *Ddl, old: []const u8, new: []const u8) Error!void {
    const p = d.l.p;
    const a = p.arena;
    // (A temporary one is of temp's tables.)
    const schema = catalog.sequence.schemaOf(old);
    const temp = !std.mem.eql(u8, schema, "main");
    try free(d, schema, new);
    // The DEFAULTs that name it (a serial column's among them).
    const users = try depend.dependents(d, catalog.schemaIndex(p, schema) orelse return error.Failed, .{ .sequence = old });
    for (users) |u| if (u != .default) return inText(d, "SEQUENCE", old);
    var done: std.ArrayList(*int.Table) = .empty;
    for (users) |u| {
        const tab = u.default.tab;
        if (std.mem.indexOfScalar(*int.Table, done.items, tab) != null) continue;
        try done.append(a, tab);
        const t = try alter.target(d, tab);
        var edits: std.ArrayList(coldef.Edit) = .empty;
        for (users) |y| if (y.default.tab == tab) for (t.def.columns[y.default.col].clauses) |c| if (c.kind == int.TK.DEFAULT) {
            var s = try pgcatalog.Scanner.init(a, t.sql[c.start..c.end]);
            while (true) {
                const k = s.next();
                if (k.kind == .eof) break;
                if (k.kind != .string or !std.ascii.eqlIgnoreCase(@import("../../sql/util.zig").dequote(try a.dupeSentinel(u8, k.text, 0)), old)) continue;
                try edits.append(a, .{ .start = c.start + k.start, .end = c.start + k.end, .text = try std.fmt.allocPrint(a, "{f}", .{dialect.Quoted('\''){ .z = new }}) });
            }
        };
        _ = try alter.writeText(d, t, edits.items);
        // (The text of one as PostgreSQL shows it, defaults.zig.)
        const m = (catalog.metaOf(p.db, tab) catch null) orelse continue;
        for (users) |y| if (y.default.tab == tab) {
            const col = tab.cols[y.default.col].name();
            const z = m.value(col, catalog.Key.default) orelse continue;
            const whole = std.mem.startsWith(u8, z, "nextval('") and std.mem.endsWith(u8, z, "'::regclass)");
            const name = try std.mem.concat(a, u8, &.{ if (temp) "" else sequences.prefix(new), try pgcatalog.quoteIdent(a, Violation.bare(new)) });
            catalog.codeSet(p, t.schema, tab.name, col, catalog.Key.default, if (whole) try std.fmt.allocPrint(a, "nextval({f}::regclass)", .{dialect.Quoted('\''){ .z = name }}) else null);
        };
    }
    for (done.items) |tab| try alter.reload(d, catalog.schemaIndex(p, catalog.schemaName(p.db, tab)) orelse return error.Failed);
    catalog.codeExecFmt(p, schema, "UPDATE %Q.xq_sequence SET name=%Q WHERE name=%Q", &.{ .{ .str = schema }, .{ .str = new }, .{ .str = old } });
    if (!catalog.exists(p.db, schema)) return;
    catalog.codeExecFmt(p, schema, "UPDATE %Q.xq_catalog SET value=%Q WHERE key=%Q AND value=%Q; UPDATE %Q.xq_catalog SET key=%Q, value=%Q WHERE key=%Q", &.{
        .{ .str = schema }, .{ .str = new },                                                    .{ .str = catalog.Key.identity }, .{ .str = old },
        .{ .str = schema }, .{ .str = try std.mem.concat(a, u8, &.{ catalog.Key.owns, new }) }, .{ .str = new },                  .{ .str = try std.mem.concat(a, u8, &.{ catalog.Key.owns, old }) },
    });
}

fn renameView(d: *Ddl, v: *int.Table, new: []const u8) Error!void {
    const p = d.l.p;
    const schema = catalog.schemaName(p.db, v);
    try free(d, schema, new);
    const i_db = catalog.schemaIndex(p, schema) orelse return error.Failed;
    if ((try depend.dependents(d, i_db, .{ .view = v })).len > 0) return inText(d, "VIEW", v.name);
    if (catalog.exists(p.db, schema)) catalog.codeExecFmt(p, schema, "UPDATE %Q.xq_catalog SET tbl=%Q WHERE tbl=%Q", &.{ .{ .str = schema }, .{ .str = new }, .{ .str = v.name } });
    try rewrite(d, schema, "view", v.name, new);
}

fn inText(d: *Ddl, comptime what: []const u8, name: []const u8) Error {
    return d.l.failFields(alter.nowhere, .of("0A000"), .{
        .message = "ALTER " ++ what ++ " ... RENAME TO is not supported while other objects depend on it",
        .detail = try std.fmt.allocPrint(d.l.p.arena, "\"{s}\" is named in the definition of another object.", .{ddl.shown(d.l.p.db, name)}),
    });
}

//! PostgreSQL's ALTER SEQUENCE: the options of CREATE SEQUENCE, RESTART
//! [WITH n] and OWNED BY {table.column | NONE}; and OWNER TO of the
//! objects ALTER TABLE does not name (a sequence, a view, a schema), as
//! pg_dump writes it: a database has one owner, so it changes nothing.
//!
//! A sequence is a row of xq_sequence (catalog/sequence.zig). The column
//! that owns one is told by the catalog: the column it numbers
//! (catalog.Key.identity: an identity or serial column), or, of OWNED BY,
//! catalog.Key.owns: the sequence then goes when the column or its table
//! does, pg_get_serial_sequence() names it, and what an INSERT without
//! the column gives is still the column's DEFAULT to say.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const ir = @import("../../ir/ir.zig");
const tree = @import("../../ir/tree.zig");
const build = @import("../../sql/build.zig");
const catalog = @import("../../catalog/catalog.zig");
const sequence = catalog.sequence;
const nsp = catalog.schemas;
const Violation = @import("../dialect.zig").Violation;
const parser = @import("parser.zig");
const ddl = @import("ddl.zig");
const viewdml = @import("viewdml.zig");

const Parser = parser.Parser;
const Name = tree.Name;
pub const Error = parser.Error || @import("../../ir/lower.zig").Error;

/// ALTER SEQUENCE, ALTER VIEW ... OWNER TO, SET and RESET, ALTER SCHEMA ... OWNER TO:
/// true if the statement was one.
pub fn statement(ps: *Parser) Error!bool {
    if (!ps.c.peek().isKw("alter")) return false;
    const p = ps.p.?;
    if (ps.c.isKwAt(1, "sequence")) {
        ir.stmt.command(p, .{ .verb = .alter, .object = "SEQUENCE" });
        ps.c.skip();
        ps.c.skip();
        try alterSequence(ps);
    } else if (ps.c.isKwAt(1, "schema")) {
        ir.stmt.command(p, .{ .verb = .alter, .object = "SCHEMA" });
        ps.c.skip();
        ps.c.skip();
        const n = try ps.colId();
        if (ps.c.isKw("rename")) return ps.c.failState(ps.c.peek().start, .of("0A000"), "ALTER SCHEMA ... RENAME TO is not supported", .{});
        try owner(ps);
        const known = std.mem.eql(u8, n.text, "public") or nsp.find(try ps.registered(), n.text) != null;
        if (!known) return ps.c.failState(null, .of("3F000"), "schema \"{s}\" does not exist", .{n.text});
    } else if (ps.c.isKwAt(1, "view")) {
        ir.stmt.command(p, .{ .verb = .alter, .object = "VIEW" });
        ps.c.skip();
        ps.c.skip();
        const if_exists = try ps.c.ifExists();
        const q = try ps.qname();
        const options = if (ps.c.isKw("set") or ps.c.isKw("reset")) try viewdml.change(ps) else blk: {
            if (!ps.c.isKw("owner")) return ps.c.failState(ps.c.peek().start, .of("0A000"), "this ALTER VIEW is not supported (OWNER TO, SET and RESET of options)", .{});
            try owner(ps);
            break :blk null;
        };
        const name = try nameOf(ps, q, .relation);
        if (build.findTable(p.db, name, null)) |t| {
            if (!t.isView()) return ps.c.failState(null, .of("42809"), "\"{s}\" is not a view", .{q.name.text});
            if (options) |o| try viewdml.alter(ps, t, o);
        } else try missing(ps, q, if_exists);
    } else return false;
    // It has a program though it changes nothing (its NOTICE).
    _ = build.getVdbe(p);
    if (p.n_err > 0) return error.Failed;
    return true;
}

/// OWNER TO role, to the end of the statement.
fn owner(ps: *Parser) Error!void {
    try ps.c.expectKw("owner");
    try ps.c.expectKw("to");
    _ = try ps.anyName();
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
}

/// The SQLite name of `q` (whether it exists or not).
pub fn nameOf(ps: *Parser, q: parser.QName, kind: Parser.Lookup) parser.Error![]const u8 {
    try ps.readSchema();
    if (q.schema) |s| return (try ps.qualified(s, q.name)).name;
    return switch (try ps.unqualified(q.name, kind)) {
        .target => |t| t.name,
        .keep, .missing => q.name.text,
    };
}

pub fn missing(ps: *Parser, q: parser.QName, if_exists: bool) parser.Error!void {
    if (if_exists) return ddl.notice(ps.p.?, "00000", "relation \"{s}\" does not exist, skipping", .{q.name.text});
    return if (q.schema) |s|
        ps.c.failState(null, .of("42P01"), "relation \"{s}.{s}\" does not exist", .{ s.text, q.name.text })
    else
        ps.c.failState(null, .of("42P01"), "relation \"{s}\" does not exist", .{q.name.text});
}

fn alterSequence(ps: *Parser) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    const if_exists = try ps.c.ifExists();
    const q = try ps.qname();
    const at = ps.c.peek();
    if (at.isKw("rename") or at.isKw("set")) return ps.c.failState(at.start, .of("0A000"), "ALTER SEQUENCE ... {s} is not supported", .{if (at.isKw("rename")) "RENAME TO" else "SET"});
    const only_owner = at.isKw("owner");
    var x: Parser.SeqMore = .{ .alter = true };
    const o = if (only_owner) blk: {
        try owner(ps);
        break :blk tree.SeqOpts{};
    } else try ps.seqOptions(&x);
    if (ps.c.peek().kind != .eof or ps.c.peek().start == at.start) return ps.c.syntaxError();
    const name = try nameOf(ps, q, .sequence);
    const row = (sequence.read(p.db, sequence.schemaOf(name), name) catch return ps.failFrom(q.name.pos, p.db)) orelse {
        if (build.findTable(p.db, name, null)) |t| return ps.failFields(null, .of("42809"), .{
            .message = try std.fmt.allocPrint(a, "cannot open relation \"{s}\"", .{q.name.text}),
            .detail = if (t.isView()) "This operation is not supported for views." else "This operation is not supported for tables.",
        });
        return missing(ps, q, if_exists);
    };
    if (only_owner) return;
    // A bound not given stays; NO MINVALUE is the default of the
    // increment.
    var r = row.opts;
    if (o.increment) |n| r.increment = n;
    r.max = o.max orelse if (x.no_max) sequence.defaultMax(r.increment) else r.max;
    r.min = o.min orelse if (x.no_min) sequence.defaultMin(r.increment) else r.min;
    if (o.start) |n| r.start = n;
    if (o.cycle) |c| r.cycle = c;
    const restart: ?i64 = switch (x.restart) {
        .no => null,
        .start => r.start,
        .with => |n| n,
    };
    var buf: sequence.MsgBuf = undefined;
    if (sequence.check(r, &buf) orelse sequence.outside("RESTART", restart orelse row.last_value, r, &buf)) |msg| {
        return ps.c.failState(null, .of("22023"), "{s}", .{msg});
    }
    if (x.owned) |names| try own(ps, name, names);
    sequence.codeAlter(p, sequence.schemaOf(name), name, r, restart);
}

/// OWNED BY `names` (table.column; none for NONE) of sequence `seq`.
fn own(ps: *Parser, seq: []const u8, names: []const Name) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    const to = if (names.len > 0) try ownerOf(ps, seq, names) else null;
    // The column it numbers stays its owner.
    const in = sequence.schemaOf(seq);
    if (catalog.exists(p.db, in)) {
        var q = catalog.Query.initFmt(p.db, "SELECT tbl, col FROM %Q.xq_catalog WHERE key=%Q AND value=%Q", &.{ .{ .str = in }, .{ .str = catalog.Key.identity }, .{ .str = seq } }) catch return error.Failed;
        defer q.deinit();
        if (q.step() catch return error.Failed) {
            const tbl = api.columnText(q.v, 0) orelse "";
            const col = api.columnText(q.v, 1) orelse "";
            if (to) |t| if (std.mem.eql(u8, t.table.name.text, tbl) and std.ascii.eqlIgnoreCase(t.column.text, col)) return;
            return ps.failFields(null, .of("0A000"), .{
                .message = "cannot change ownership of identity sequence",
                .detail = try std.fmt.allocPrint(a, "Sequence \"{s}\" is linked to table \"{s}\".", .{ Violation.bare(sequence.shortName(seq)), Violation.bare(tbl) }),
            });
        }
    }
    sequence.codeDisown(p, seq);
    if (to) |t| codeOwner(p, a, seq, t) catch return error.OutOfMemory;
}

/// Record that the column `o` owns sequence `seq`, when the statement
/// runs.
pub fn codeOwner(p: *int.Parse, a: std.mem.Allocator, seq: []const u8, o: tree.SeqOwner) error{OutOfMemory}!void {
    const key = try std.mem.concat(a, u8, &.{ catalog.Key.owns, seq });
    catalog.codeSet(p, sequence.schemaOf(seq), o.table.name.text, o.column.text, key, seq);
}

/// The column `names` ([schema.]table.column) for OWNED BY of sequence
/// `seq` (its SQLite name).
pub fn ownerOf(ps: *Parser, seq: []const u8, names: []const Name) parser.Error!tree.SeqOwner {
    const p = ps.p.?;
    if (names.len < 2) return ps.failFields(null, .of("42601"), .{
        .message = "invalid OWNED BY option",
        .hint = "Specify OWNED BY table.column or OWNED BY NONE.",
    });
    if (names.len > 3) return ps.c.syntaxError();
    const col = names[names.len - 1];
    const q: parser.QName = .{ .schema = if (names.len == 3) names[0] else null, .name = names[names.len - 2] };
    const name = try nameOf(ps, q, .relation);
    const db: ?[]const u8 = if (q.schema) |s| (try ps.qualified(s, q.name)).db else null;
    const tab = build.findTable(p.db, name, db) orelse {
        try missing(ps, q, false);
        unreachable;
    };
    const in = sequence.schemaOf(seq);
    const same = std.mem.eql(u8, prefix(seq), prefix(tab.name)) or !std.mem.eql(u8, in, catalog.main_schema);
    if (!std.mem.eql(u8, catalog.schemaName(p.db, tab), in) or !same) {
        return ps.c.failState(null, .of("55000"), "sequence must be in same schema as table it is linked to", .{});
    }
    const i = build.columnIndex(tab, col.text);
    if (i < 0) return ps.c.failState(null, .of("42703"), "column \"{s}\" of relation \"{s}\" does not exist", .{ col.text, q.name.text });
    return .{ .table = .{ .name = .{ .text = tab.name } }, .column = .{ .text = tab.cols[@intCast(i)].name() } };
}

/// The "s." of an object of a schema of CREATE SCHEMA, else "".
pub fn prefix(name: []const u8) []const u8 {
    return name[0 .. name.len - Violation.bare(name).len];
}

// ======================================================== SQL functions

const dfunc = @import("../func.zig");
const api = @import("../../vdbe/api.zig");

pub const functions = [_]int.FuncDef{
    dfunc.scalar("xq_pg_sequence_name", 1, .{ .unsafe = true, .direct_only = true }, nameFunc),
};

/// xq_pg_sequence_name(name): the argument of nextval() etc. that is not
/// a constant (a parameter, pg_get_serial_sequence()), as
/// Parser.sequenceArg() reads the constant ones: the name of its row.
fn nameFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem) void {
    // (An OID is the function's to find.)
    if (api.valueType(argv[0]) == @import("../../vdbe/vdbe_int.zig").SQLITE_INTEGER) return api.resultInt64(ctx, api.valueInt64(argv[0]));
    const text = api.valueText(argv[0]) orelse return api.resultNull(ctx);
    const db = api.contextDbHandle(ctx);
    var arena: std.heap.ArenaAllocator = .init(db.gpa);
    defer arena.deinit();
    const name = resolve(db, arena.allocator(), text) catch return api.resultErrorNomem(ctx);
    api.resultText(ctx, name, .transient);
}

fn resolve(db: *int.Sqlite3, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    // (The name first: parseName().)
    const n = try @import("catalog_funcs.zig").parseName(a, text);
    if (n.len > 3 or n[0].len == 0) return text;
    const temp = try std.mem.concat(a, u8, &.{ sequence.temp_prefix, n[0] });
    if (n.len > 1) {
        if (std.mem.eql(u8, n[1], "public")) return if (ddl.sequenceExists(db, n[0])) n[0] else text;
        if (std.mem.eql(u8, n[1], "pg_temp") or std.mem.eql(u8, n[1], "pg_temp_1")) return temp;
        return nsp.mangle(a, n[1], n[0]);
    }
    if (ddl.sequenceExists(db, temp)) return temp;
    for (try @import("state.zig").splitPath(a, db.xq.postgres.searchPath())) |e| {
        const name = if (std.mem.eql(u8, e, "public")) n[0] else try nsp.mangle(a, e, n[0]);
        if (ddl.sequenceExists(db, name)) return name;
    }
    return n[0];
}

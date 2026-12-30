//! CREATE TABLE t (LIKE source [INCLUDING | EXCLUDING option] ..., ...).
//!
//! Each LIKE is written out as the columns and constraints of its source,
//! in the words the system catalogs have for them (format_type(),
//! pg_get_expr(), pg_get_constraintdef()), and the statement is compiled
//! as if it had been written so. Its indexes (INCLUDING INDEXES) and
//! comments follow as statements of their own, run with it. As in PostgreSQL the NOT NULLs are always copied, foreign keys
//! never, a SERIAL column's DEFAULT numbers from the source's sequence,
//! and an identity column gets a new one.

const std = @import("std");
const build = @import("../../sql/build.zig");
const catalog = @import("../../catalog/catalog.zig");
const parser = @import("parser.zig");
const commands = @import("commands.zig");
const catalog_funcs = @import("catalog_funcs.zig");
const pgc = @import("pgcatalog.zig");

const Parser = parser.Parser;
const Error = commands.Error;
const Out = std.ArrayList(u8);

/// What LIKE copies besides names, types and NOT NULL.
const Options = struct {
    comments: bool = false,
    constraints: bool = false,
    defaults: bool = false,
    generated: bool = false,
    identity: bool = false,
    indexes: bool = false,

    fn set(o: *Options, name: []const u8, on: bool) bool {
        const all = std.mem.eql(u8, name, "all");
        inline for (comptime std.meta.fieldNames(Options)) |f| if (all or std.mem.eql(u8, name, f)) {
            @field(o, f) = on;
            if (!all) return true;
        };
        // (Nothing here is stored, compressed or sampled otherwise.)
        for ([_][]const u8{ "all", "storage", "compression", "statistics" }) |z| if (std.mem.eql(u8, name, z)) return true;
        return false;
    }
};

/// Compile CREATE TABLE with a LIKE; false (and nothing read) for another
/// statement.
pub fn statement(ps: *Parser) Error!bool {
    const start = ps.c.mark();
    if (!try like(ps)) {
        ps.c.reset(start);
        return false;
    }
    return true;
}

/// statement(), which leaves the cursor anywhere. (A column named like is
/// quoted: LIKE after `(` or `,` at depth 1 is the clause.)
fn like(ps: *Parser) Error!bool {
    const a = ps.arena;
    const p = ps.p.?;
    if (!ps.c.eatKw("create")) return false;
    var temp = false;
    while (true) {
        if (commands.eatWord(ps, "temp") or commands.eatWord(ps, "temporary")) temp = true else if (!commands.eatWord(ps, "unlogged") and !commands.eatWord(ps, "local") and !commands.eatWord(ps, "global")) break;
    }
    if (!ps.c.eatKw("table")) return false;
    // (Whether there is one at all, before anything is an error.)
    {
        const here = ps.c.mark();
        defer ps.c.reset(here);
        var depth: usize = 0;
        while (true) {
            const t = ps.c.advance();
            switch (t.kind) {
                .eof => return false,
                .lparen => depth += 1,
                .rparen => {
                    if (depth <= 1) return false;
                    depth -= 1;
                },
                .comma => {},
                else => continue,
            }
            if (depth == 1 and t.kind != .rparen and ps.c.isKw("like")) break;
        }
    }
    const if_not_exists = try ps.c.ifNotExists();
    const q = try ps.qname();
    const dest = try ps.createTarget(q, temp);
    try ps.readSchema();
    const there = if_not_exists and build.findTable(p.db, dest.name, dest.db) != null;
    const target = try std.fmt.allocPrint(a, "{s}.{s}", .{
        try pgc.quoteIdent(a, if (catalog.schemas.split(dest.name)) |s| s.schema else if (std.mem.eql(u8, dest.db, "temp")) "pg_temp" else if (std.mem.eql(u8, dest.db, "main")) "public" else dest.db),
        try pgc.quoteIdent(a, q.name.text),
    });

    const sql = ps.c.sql;
    var text: Out = .empty;
    var after: std.ArrayList([:0]const u8) = .empty;
    var copied: usize = 0;
    var depth: usize = 0;
    while (true) {
        const t = ps.c.advance();
        switch (t.kind) {
            .eof => break,
            .lparen => depth += 1,
            .rparen => depth -|= 1,
            .comma => {},
            else => continue,
        }
        if (depth != 1 or t.kind == .rparen or !ps.c.isKw("like")) continue;
        try text.appendSlice(a, sql[copied..ps.c.peek().start]);
        ps.c.skip();
        const from = try ps.qname();
        var o: Options = .{};
        while (true) {
            const on = commands.eatWord(ps, "including");
            if (!on and !commands.eatWord(ps, "excluding")) break;
            const w = ps.c.peek();
            if (w.kind != .word or !o.set(ps.val(w), on)) return ps.c.syntaxError();
            ps.c.skip();
        }
        copied = ps.c.lastEnd();
        try source(ps, from, o, target, &text, if (there) null else &after);
    }
    try text.appendSlice(a, sql[copied..]);
    const made = try text.toOwnedSliceSentinel(a, 0);
    // The table and what follows it, statements run one after another.
    if (after.items.len > 0) {
        @import("../../ir/ir.zig").stmt.command(p, .{ .verb = .create, .object = "TABLE" });
        try after.insert(a, 0, made);
        catalog.codeExecDialect(p, try std.mem.joinZ(a, ";\n", after.items));
        return true;
    }
    var sub = Parser.init(a, made, 0, null, .of(p.db)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseFailed => return ps.c.syntaxError(),
    };
    @import("frontend.zig").compile(p, made, &sub) catch |err| switch (err) {
        error.ParseFailed => {
            // (Its position is one of the text made.)
            sub.c.diag.pos = null;
            return ps.c.failedIn(&sub.c, error.ParseFailed);
        },
        else => |e| return e,
    };
    return true;
}

/// The columns and constraints of relation `q` in `out`, its indexes and
/// comments, made for table `target`, in `after`.
fn source(ps: *Parser, q: parser.QName, o: Options, target: []const u8, out: *Out, after: ?*std.ArrayList([:0]const u8)) Error!void {
    const a = ps.arena;
    const p = ps.p.?;
    if (try ps.catalogView(q) != null) return ps.c.failState(q.name.pos, .of("0A000"), "LIKE of a system catalog is not supported", .{});
    const r = try ps.lookup(q, .relation);
    const s = pgc.acquire(p.db) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Failed => return error.Failed,
    };
    defer pgc.release(p.db, s);
    const t = build.findTable(p.db, r.q.name.text, if (r.q.schema) |x| x.text else null) orelse
        return ps.c.failState(q.name.pos, .of("42P01"), "relation \"{s}\" does not exist", .{q.name.text});
    const rel = s.tableRel(catalog.schemaName(p.db, t), t.name) orelse
        return ps.c.failState(q.name.pos, .of("42P01"), "relation \"{s}\" does not exist", .{q.name.text});
    // (Every name with its schema.)
    const path = &[_]u32{pgc.oid_pg_catalog};
    const table = rel.kind == 'r';

    for (s.columnsOf(rel.oid), 0..) |*c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        const name = try pgc.quoteIdent(a, c.name);
        try out.print(a, "{s} {s}", .{ name, try catalog_funcs.columnType(a, s, path, c.type_oid, c.typmod) });
        if (c.collation == pgc.oid_c_collation) try out.appendSlice(a, " COLLATE \"C\"");
        if (!table) continue;
        const d = s.def(rel.oid, c.num);
        const e: ?*const pgc.Expr = if (d) |x| try s.exprIn(a, path, x.expr) else null;
        if (c.generated != 0) {
            if (o.generated) if (e) |x| try out.print(a, " GENERATED ALWAYS AS ({s}) STORED", .{x.bin});
        } else if (c.identity != 0) {
            if (o.identity) try identity(a, s, rel.oid, c, out);
        } else if (o.defaults) if (e) |x| try out.print(a, " DEFAULT {s}", .{x.bin});
        if (after) |list| if (o.comments) for (s.descs) |x| if (x.obj == rel.oid and x.class == 1259 and x.subid == c.num) {
            var z: Out = .empty;
            try z.print(a, "COMMENT ON COLUMN {s}.{s} IS ", .{ target, name });
            try commands.literal(&z, a, x.text);
            try list.append(a, try z.toOwnedSliceSentinel(a, 0));
        };
    }
    if (!table) return;
    for (s.consOf(rel.oid)) |*k| {
        const kept = switch (k.type) {
            'n' => true,
            'c' => o.constraints,
            'p', 'u' => o.indexes,
            else => false,
        };
        if (!kept) continue;
        try out.appendSlice(a, ", ");
        // (A key's name is chosen anew.)
        if (k.type == 'n' or k.type == 'c') try out.print(a, "CONSTRAINT {s} ", .{try pgc.quoteIdent(a, k.name)});
        try out.appendSlice(a, try catalog_funcs.constraintDef(a, s, path, k, false));
    }
    const list = after orelse return;
    if (o.indexes) for (s.indexesOf(rel.oid)) |*x| {
        const key = for (s.consOf(rel.oid)) |*k| {
            if ((k.type == 'p' or k.type == 'u') and k.index == x.rel) break true;
        } else false;
        if (key) continue;
        const def = try catalog_funcs.indexDef(a, s, x, false, path);
        const using = std.mem.indexOf(u8, def, try std.fmt.allocPrint(a, " USING {s} (", .{@tagName(x.options.method)})) orelse continue;
        try list.append(a, try std.fmt.allocPrintSentinel(a, "CREATE {s}INDEX ON {s}{s}", .{ if (x.unique) "UNIQUE " else "", target, def[using..] }, 0));
    };
}

/// GENERATED ... AS IDENTITY (...) of column `c`: as its sequence is.
fn identity(a: std.mem.Allocator, s: *const pgc.Snapshot, rel: u32, c: *const pgc.Attr, out: *Out) Error!void {
    try out.print(a, " GENERATED {s} AS IDENTITY", .{if (c.identity == 'a') "ALWAYS" else "BY DEFAULT"});
    for (s.deps) |d| if (d.rel == rel and d.num == c.num) {
        const q = (s.rel(d.seq) orelse continue).seq orelse continue;
        try out.print(a, " (START WITH {d} INCREMENT BY {d} MINVALUE {d} MAXVALUE {d}{s})", .{ q.start, q.increment, q.min, q.max, if (q.cycle) " CYCLE" else "" });
        return;
    };
}

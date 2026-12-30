//! VACUUM, ANALYZE and REINDEX with PostgreSQL's options and lists of
//! tables:
//!
//!   VACUUM [(options)] [FULL] [FREEZE] [VERBOSE] [ANALYZE] [t [(cols)], ...]
//!   ANALYZE [(options)] [VERBOSE] [t [(cols)], ...]
//!   REINDEX [(options)] {INDEX | TABLE | SCHEMA | DATABASE | SYSTEM} [CONCURRENTLY] [name]
//!
//! SQLite's VACUUM is of a whole database: that is what one without a
//! table and without ANALYZE runs. Of tables, or with ANALYZE, it checks
//! them and gathers their statistics if asked (the space of deleted rows
//! is used again without it). ANALYZE's columns are not told apart.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const ir = @import("../../ir/ir.zig");
const build = @import("../../sql/build.zig");
const catalog = @import("../../catalog/catalog.zig");
const Quoted = @import("../dialect.zig").Quoted('"');
const parser = @import("parser.zig");
const ddl = @import("ddl.zig");
const naming = @import("names.zig");
const sequences = @import("sequences.zig");

const Parser = parser.Parser;
const Error = sequences.Error;
const eql = std.mem.eql;
const eatWord = @import("commands.zig").eatWord;
const isWord = @import("commands.zig").isWord;

/// Compile one of the statements; false for another.
pub fn statement(ps: *Parser) Error!bool {
    const p = ps.p.?;
    if (eatWord(ps, "vacuum")) {
        ir.stmt.command(p, .{ .verb = .vacuum });
        try vacuum(ps);
    } else if (eatWord(ps, "analyze") or eatWord(ps, "analyse")) {
        ir.stmt.command(p, .{ .verb = .analyze });
        _ = try options(ps, "ANALYZE", &.{ "verbose", "skip_locked", "buffer_usage_limit" });
        _ = eatWord(ps, "verbose");
        try analyze(ps, try tables(ps));
    } else if (eatWord(ps, "reindex")) {
        ir.stmt.command(p, .{ .verb = .reindex });
        try reindex(ps);
    } else return false;
    // It has a program though it does nothing.
    _ = build.getVdbe(p);
    if (p.n_err > 0) return error.Failed;
    return true;
}

/// The statement as SQLite's.
fn asWritten(ps: *Parser) Error!void {
    const toks = ps.c.src.toks;
    return ir.stmt.lowerSqliteText(ps.p.?, try ps.arena.dupeSentinel(u8, ps.c.sql[toks[0].start..toks[toks.len - 1].start], 0));
}

fn vacuum(ps: *Parser) Error!void {
    const p = ps.p.?;
    // SQLite's: VACUUM [database] INTO file, VACUUM database.
    const n: usize = if (ps.c.isKwAt(0, "into")) 0 else 1;
    if (ps.c.peek().kind != .eof and ps.c.isKwAt(n, "into")) return asWritten(ps);
    if (ps.c.peek().kind == .word and ps.c.peekAt(1).kind == .eof) {
        const z = ps.val(ps.c.peek());
        if (build.findDbName(p.db, z) != null and build.findTable(p.db, z, null) == null) return asWritten(ps);
    }
    var stats = try options(ps, "VACUUM", &.{
        "analyze",      "verbose",       "full",     "freeze",   "disable_page_skipping", "skip_locked",         "index_cleanup",
        "process_main", "process_toast", "truncate", "parallel", "buffer_usage_limit",    "only_database_stats", "skip_database_stats",
    });
    while (true) {
        if (eatWord(ps, "analyze") or eatWord(ps, "analyse")) {
            stats = true;
            break;
        }
        if (!(eatWord(ps, "full") or eatWord(ps, "freeze") or eatWord(ps, "verbose"))) break;
    }
    const list = try tables(ps);
    if (p.db.xq.postgres.do_depth > 0) return ps.c.failState(null, .of("25001"), "VACUUM cannot be executed from a function", .{});
    if (!p.db.auto_commit) return ps.c.failState(null, .of("25001"), "VACUUM cannot run inside a transaction block", .{});
    if (stats) return analyze(ps, list);
    if (list == null) try ir.stmt.lowerSqliteText(p, "VACUUM");
}

/// `(option [value], ...)`, each one of `known`; whether ANALYZE is on.
fn options(ps: *Parser, comptime what: []const u8, known: []const []const u8) Error!bool {
    var stats = false;
    if (!ps.c.eat(.lparen)) return false;
    while (true) {
        const at = ps.c.peek();
        if (at.kind != .word) return ps.c.syntaxError();
        const name = ps.val(at);
        ps.c.skip();
        for (known) |k| {
            if (eql(u8, k, name)) break;
        } else return ps.c.failState(at.start, .of("42601"), "unrecognized " ++ what ++ " option \"{s}\"", .{name});
        var on = true;
        const v = ps.c.peek();
        if (v.kind != .comma and v.kind != .rparen and v.kind != .eof) {
            for ([_][]const u8{ "off", "false", "0" }) |z| if (std.ascii.eqlIgnoreCase(ps.val(v), z)) {
                on = false;
            };
            ps.c.skip();
        }
        if (eql(u8, name, "analyze")) stats = on;
        if (!ps.c.eat(.comma)) break;
    }
    _ = try ps.c.expect(.rparen);
    return stats;
}

const Table = struct { db: []const u8, name: []const u8 };

/// The tables named, null for none.
fn tables(ps: *Parser) Error!?[]const Table {
    if (ps.c.peek().kind == .eof) return null;
    const p = ps.p.?;
    var list: std.ArrayList(parser.QName) = .empty;
    while (true) {
        _ = eatWord(ps, "only");
        try list.append(ps.arena, try ps.qname());
        if (ps.c.eat(.lparen)) {
            while (true) {
                _ = try ps.colId();
                if (!ps.c.eat(.comma)) break;
            }
            _ = try ps.c.expect(.rparen);
        }
        if (!ps.c.eat(.comma)) break;
    }
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
    var out: std.ArrayList(Table) = .empty;
    for (list.items) |q| {
        const full = try sequences.nameOf(ps, q, .relation);
        const t = build.findTable(p.db, full, null) orelse {
            if (ddl.kindOf(p, full, null) == null) {
                try sequences.missing(ps, q, false);
                unreachable;
            }
            // (SQLite's ANALYZE of an index.)
            if (build.findIndex(p.db, full, null)) |x| try out.append(ps.arena, .{ .db = catalog.schemaName(p.db, x.table), .name = full });
            continue;
        };
        if (t.isOrdinary()) try out.append(ps.arena, .{ .db = catalog.schemaName(p.db, t), .name = t.name });
    }
    return out.items;
}

fn analyze(ps: *Parser, list: ?[]const Table) Error!void {
    const p = ps.p.?;
    const all = list orelse return ir.stmt.lowerSqliteText(p, "ANALYZE");
    var text: std.ArrayList(u8) = .empty;
    for (all, 0..) |t, i| {
        if (i > 0) try text.append(ps.arena, ';');
        try text.print(ps.arena, "ANALYZE {f}.{f}", .{ Quoted{ .z = t.db }, Quoted{ .z = t.name } });
    }
    const z = try ps.arena.dupeSentinel(u8, text.items, 0);
    if (all.len == 1) return ir.stmt.lowerSqliteText(p, z);
    if (all.len > 1) catalog.codeExec(p, catalog.schemaIndex(p, all[0].db) orelse return error.Failed, z);
}

fn reindex(ps: *Parser) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    _ = try options(ps, "REINDEX", &.{ "concurrently", "tablespace", "verbose" });
    const what = ps.c.peek();
    const kind = for ([_][]const u8{ "index", "table", "schema", "database", "system" }) |k| {
        if (isWord(ps, what, k)) break k;
    } else {
        // SQLite's: REINDEX [table, index or collation].
        if (what.kind == .lparen) return ps.c.syntaxError();
        return asWritten(ps);
    };
    ps.c.skip();
    _ = eatWord(ps, "concurrently");
    if (eql(u8, kind, "index") or eql(u8, kind, "table")) {
        const q = try ps.qname();
        if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
        const index = eql(u8, kind, "index");
        const full = try sequences.nameOf(ps, q, if (index) .index else .relation);
        const is = ddl.kindOf(p, full, null) orelse {
            try sequences.missing(ps, q, false);
            unreachable;
        };
        if ((is == .index) != index or is == .view or is == .sequence)
            return ps.c.failState(null, .of("42809"), "\"{s}\" is not {s}", .{ q.name.text, if (index) "an index" else "a table or materialized view" });
        var db: []const u8 = "main";
        if (build.findTable(p.db, full, null)) |t| db = catalog.schemaName(p.db, t);
        if (index) {
            const ix = build.findIndex(p.db, full, null);
            if (ix) |x| db = catalog.schemaName(p.db, x.table) else {
                // The index of a key: its table's.
                const t = try naming.keyTable(p, db, full) orelse return;
                return ir.stmt.lowerSqliteText(p, try std.fmt.allocPrintSentinel(a, "REINDEX {f}.{f}", .{ Quoted{ .z = db }, Quoted{ .z = t.name } }, 0));
            }
        }
        return ir.stmt.lowerSqliteText(p, try std.fmt.allocPrintSentinel(a, "REINDEX {f}.{f}", .{ Quoted{ .z = db }, Quoted{ .z = full } }, 0));
    }
    // (One of a schema is all: they are of one file.)
    if (ps.c.peek().kind != .eof) {
        const n = try ps.colId();
        if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
        if (eql(u8, kind, "schema") and !eql(u8, n.text, "public") and catalog.schemas.find(try ps.registered(), n.text) == null)
            return ps.c.failState(null, .of("3F000"), "schema \"{s}\" does not exist", .{n.text});
    } else if (eql(u8, kind, "schema")) return ps.c.syntaxError();
    return ir.stmt.lowerSqliteText(p, "REINDEX");
}

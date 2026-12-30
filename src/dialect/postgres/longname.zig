//! Identifiers longer than 63 bytes (NAMEDATALEN - 1): PostgreSQL cuts one
//! where it reads it (truncate_identifier()), at a whole character, with
//! NOTICE 42622, so that a long name of a statement and the cut one are the
//! same object.
//!
//! xqlite kept them whole before (v0.0.6): a name that is in the database
//! as written is not cut, so that those objects are still found; every
//! other long name is. What looks: the tables, views, columns, indexes,
//! triggers, constraints, sequences, schemas and enums of the databases
//! open. Only a statement with a long name reads any of it.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const lexer = @import("lexer.zig");
const catalog = @import("../../catalog/catalog.zig");
const enumcat = @import("enumcat.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const max_len = 63;

/// The first `n` bytes of `z`, without a part of a character at the end.
pub fn clip(z: []const u8, n: usize) []const u8 {
    if (z.len <= n) return z;
    var k = n;
    while (k > 0 and z[k] & 0xc0 == 0x80) k -= 1;
    return z[0..k];
}

/// Name `z` as PostgreSQL reads it: cut, unless it is in the database.
pub fn read(db: *int.Sqlite3, z: []const u8) []const u8 {
    return if (z.len <= max_len or stored(db, z)) z else clip(z, max_len);
}

/// Cut the long identifiers of the statement `ps` is about to parse, each
/// with its NOTICE if `tell` (not where another statement told them).
pub fn statement(ps: *Parser, tell: bool) Error!void {
    const sql = ps.c.sql;
    for (ps.c.src.toks) |t| {
        if (isLong(ps, t)) break;
    } else return;
    const p = ps.p orelse return;
    try ps.readSchema();
    const a = ps.arena;
    const old = ps.values;
    var starts: std.ArrayList(u32) = .empty;
    var vals: std.ArrayList(?[]const u8) = .empty;
    var k: usize = 0;
    for (ps.c.src.toks) |t| {
        while (k < old.starts.len and old.starts[k] < t.start) : (k += 1) {
            try starts.append(a, old.starts[k]);
            try vals.append(a, old.vals[k]);
        }
        if (!isLong(ps, t)) continue;
        const z = lexer.value(sql, &old, t);
        const cut = read(p.db, z);
        if (cut.len == z.len) continue;
        if (k < old.starts.len and old.starts[k] == t.start) k += 1;
        try starts.append(a, t.start);
        try vals.append(a, cut);
        if (tell) @import("ddl.zig").notice(p, "42622", "identifier \"{s}\" will be truncated to \"{s}\"", .{ z, cut });
    }
    try starts.appendSlice(a, old.starts[k..]);
    try vals.appendSlice(a, old.vals[k..]);
    ps.values = .{ .starts = starts.items, .vals = vals.items };
}

fn isLong(ps: *const Parser, t: lexer.Token) bool {
    if (t.kind != .word and t.kind != .quoted_ident) return false;
    if (t.end - t.start <= max_len) return false;
    const z = ps.val(t);
    // (The rows a step of MERGE reads: a name of the engine's, rows.zig.)
    return z.len > max_len and !std.mem.startsWith(u8, z, @import("rows.zig").prefix);
}

/// Whether `z` names something in the databases of `db` (its schema read).
fn stored(db: *int.Sqlite3, z: []const u8) bool {
    for (db.dbs.items) |d| {
        if (eql(u8, d.name, z)) return true;
        const s = d.schema;
        var tables = s.tbl_hash.valueIterator();
        while (tables.next()) |t| {
            if (names(t.*.name, z)) return true;
            for (t.*.cols) |*c| if (eql(u8, c.name(), z)) return true;
        }
        var indexes = s.idx_hash.valueIterator();
        while (indexes.next()) |i| if (names(i.*.name, z)) return true;
        var triggers = s.trig_hash.valueIterator();
        while (triggers.next()) |t| if (names(t.*.name, z)) return true;
        if (constraint(db, d.name, z)) return true;
    }
    if (enumcat.read(db, db.gpa)) |types| {
        defer db.gpa.free(types);
        for (types) |t| if (names(t.name, z)) return true;
    } else |_| {}
    return sequence(db, z);
}

/// Whether SQLite name `have` is `z`, or an object of that name in a
/// schema of CREATE SCHEMA or one in the schema `z`.
fn names(have: []const u8, z: []const u8) bool {
    if (eql(u8, have, z)) return true;
    const s = catalog.schemas.split(have) orelse return false;
    return eql(u8, s.name, z) or eql(u8, s.schema, z);
}

/// Whether a constraint of a table of database `db_name` is named `z`: the
/// tables' texts (the frontend writes the name in quotes).
fn constraint(db: *int.Sqlite3, db_name: []const u8, z: []const u8) bool {
    var q = catalog.Query.initFmt(db, "SELECT 1 FROM \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " WHERE type='table' AND instr(sql, 'CONSTRAINT \"' || replace(?1, '\"', '\"\"') || '\"') LIMIT 1", &.{.{ .str = db_name }}) catch return false;
    defer q.deinit();
    q.bindText(1, z) catch return false;
    return q.step() catch false;
}

/// Whether a sequence, or a schema (some have no object yet), is `z`.
fn sequence(db: *int.Sqlite3, z: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(db.gpa);
    defer arena.deinit();
    if (catalog.schemas.list(db, arena.allocator())) |l| {
        if (catalog.schemas.find(l, z) != null) return true;
    } else |_| {}
    if (!catalog.sequence.exists(db, catalog.main_schema)) return false;
    var q = catalog.Query.init(db, "SELECT name FROM main.xq_sequence") catch return false;
    defer q.deinit();
    while (q.step() catch return false) {
        if (names(@import("../../vdbe/api.zig").columnText(q.v, 0) orelse continue, z)) return true;
    }
    return false;
}

test clip {
    const n = std.testing.expectEqual;
    var z: [80]u8 = undefined;
    for (0..40) |i| z[2 * i ..][0..2].* = "é".*;
    // Whole characters: 62 bytes of 2 each, 63 with one of 1 before them.
    try n(@as(usize, 62), clip(&z, max_len).len);
    try n(@as(usize, 62), clip(z[0..64], max_len).len);
    z[1] = 'a';
    try n(@as(usize, 63), clip(z[1..], max_len).len);
    try n(@as(usize, 3), clip("abc", max_len).len);
}

//! ALTER TABLE ... ADD PRIMARY KEY and ADD UNIQUE, and DROP CONSTRAINT of
//! a PRIMARY KEY or UNIQUE constraint (alter.zig hands them over).
//!
//! SQLite keeps such a constraint as the index "sqlite_autoindex_<table>_N",
//! a row of sqlite_schema without a text: the CREATE TABLE makes the N-th
//! index of its constraints when it is read. So the constraint is added
//! without writing the table again: a unique index is made as CREATE
//! UNIQUE INDEX makes it, its row becomes that of the next automatic
//! index, and the constraint goes at the end of the CREATE TABLE. DROP
//! CONSTRAINT removes the index and numbers those after it again. The
//! file is one SQLite would have written for the CREATE TABLE.
//!
//! A PRIMARY KEY of one integer column is the rowid in a CREATE TABLE
//! ("a" INTEGER ... PRIMARY KEY), whose records do not hold the column.
//! One added here is an index as any other: the column's type becomes
//! INT, which SQLite does not take for the rowid. Dropping one that is
//! the rowid writes the column in each row.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const tree = @import("../../ir/tree.zig");
const coldef = @import("../../ir/coldef.zig");
const build = @import("../../sql/build.zig");
const catalog = @import("../../catalog/catalog.zig");
const api = @import("../../vdbe/api.zig");
const dialect = @import("../dialect.zig");
const Violation = dialect.Violation;
const alter = @import("alter.zig");
const depend = @import("depend.zig");
const ddl = @import("ddl.zig");
const pgcatalog = @import("pgcatalog.zig");

const TK = int.TK;
const RC = int.RC;
const Ddl = ddl.Ddl;
const Error = alter.Error;
const Target = alter.Target;

/// The type of a column of an integer PRIMARY KEY that is not the rowid.
pub const not_rowid = "INT";

const auto_prefix = "sqlite_autoindex_";

/// ADD PRIMARY KEY or UNIQUE `tc`, whose index is called `index` while it
/// is made (alter.addConstraint() found the name free).
pub fn add(d: *Ddl, t: Target, tc: tree.TableConstraint, index: []const u8) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const tab = t.tab;
    const primary = tc.kind == .primary_key;
    const cols = if (primary) tc.kind.primary_key else tc.kind.unique;
    var edits: std.ArrayList(coldef.Edit) = .empty;
    const i_cols = try a.alloc(i16, cols.len);
    for (cols, i_cols, 0..) |c, *ic, k| {
        const i = build.columnIndex(tab, c.text);
        if (i < 0 and !primary) return d.l.failState(tc.pos, .of("42703"), "column \"{s}\" named in key does not exist", .{c.text});
        if (i < 0) return d.l.failState(alter.nowhere, .of("42703"), "column \"{s}\" of relation \"{s}\" does not exist", .{ c.text, Violation.bare(tab.name) });
        for (i_cols[0..k]) |x| if (x == i) return d.l.failState(tc.pos, .of("42701"), "column \"{s}\" appears twice in {s} constraint", .{ c.text, if (primary) "primary key" else "unique" });
        ic.* = @intCast(i);
    }
    var nullable: std.ArrayList([]const u8) = .empty;
    if (primary) for (cols, i_cols) |c, i| {
        const cdef = try alter.columnDef(d, t, @intCast(i));
        if (cols.len == 1 and std.ascii.eqlIgnoreCase(t.sql[cdef.type_start..cdef.type_end], "INTEGER")) {
            try edits.append(a, .{ .start = cdef.type_start, .end = cdef.type_end, .text = not_rowid });
        }
        if (tab.cols[@intCast(i)].not_null != .None) continue;
        try nullable.append(a, c.text);
        try edits.append(a, .{ .start = cdef.end, .end = cdef.end, .text = " NOT NULL" });
    };
    var n: usize = 1;
    var same = false;
    var ix = tab.index;
    while (ix) |x| : (ix = x.next) {
        if (x.idx_type == .appdef) continue;
        n += 1;
        // SQLite makes no index for a constraint on the columns of
        // another, but takes the other's.
        if (std.mem.eql(i16, x.ai_column[0..x.n_key_col], i_cols)) same = true;
    }
    if (same and !primary) {
        // One more on the same columns: an index alone.
        try alter.createUnique(d, t, cols, index);
        return alter.record(d, t, .unique_index, cols, tc.name.?);
    }
    if (!same) {
        try alter.createUnique(d, t, cols, index);
        build.nestedParse(p, "UPDATE \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " SET name=%Q, sql=NULL WHERE type='index' AND name=%Q", &.{
            .{ .str = t.schema }, .{ .str = try autoName(a, tab.name, n) }, .{ .str = index },
        });
        try d.l.check();
    }
    // (PostgreSQL finds the duplicates first.)
    for (nullable.items) |c| try alter.failIfNull(d, t, c);
    try alter.append(d, t, tc, &edits);
    try alter.record(d, t, if (primary) .primary_key else .unique, cols, tc.name.?);
}

fn autoName(a: std.mem.Allocator, table: []const u8, n: usize) Error![]const u8 {
    return std.fmt.allocPrint(a, auto_prefix ++ "{s}_{d}", .{ table, n });
}

/// The N of the automatic index `x`.
fn autoNumber(x: *const int.Index) usize {
    const at = std.mem.lastIndexOfScalar(u8, x.name, '_') orelse return 0;
    return std.fmt.parseInt(usize, x.name[at + 1 ..], 10) catch 0;
}

/// DROP CONSTRAINT of `k`, the PRIMARY KEY or UNIQUE constraint `name`;
/// false if it is left to a statement run after those that drop the
/// foreign keys that refer to it (`cascade`).
pub fn drop(d: *Ddl, t: Target, k: pgcatalog.KeyConstraint, name: tree.Name, cascade: bool) Error!bool {
    const p = d.l.p;
    const a = p.arena;
    const tab = t.tab;
    const primary = if (k.index) |x| x.idx_type == .primarykey else true;
    const cols = k.cols orelse return d.l.fail(alter.nowhere, "the definition of table \"{s}\" could not be read", .{tab.name});
    const i_cols = try a.alloc(usize, cols.len);
    for (i_cols, cols) |*i, c| i.* = @intCast(build.columnIndex(tab, c));
    const root: depend.Object = .{ .key = .{ .tab = tab, .cols = i_cols, .primary = primary, .name = name.text } };
    const list = try depend.find(d, t.i_db, &.{root}, cascade);
    if (list.len > 0) {
        var out: std.ArrayList([:0]const u8) = .empty;
        try depend.drops(d, &out, list);
        try out.append(a, try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP CONSTRAINT {f}", .{ try depend.ref(d, tab), dialect.Quoted('"'){ .z = name.text } }, 0));
        try alter.steps(d, out.items);
        return false;
    }
    // Its text; the index stays if the columns have the other constraint
    // too.
    var edits: std.ArrayList(coldef.Edit) = .empty;
    var shared = false;
    if (cols.len == 1) {
        const cdef = try alter.columnDef(d, t, @intCast(build.columnIndex(tab, cols[0])));
        for (cdef.clauses) |c| {
            if (c.kind != TK.PRIMARY and c.kind != TK.UNIQUE) continue;
            if ((c.kind == TK.PRIMARY) == primary) try edits.append(a, coldef.remove(c)) else shared = true;
        }
    }
    for (t.def.constraints) |c| {
        if (c.kind != TK.PRIMARY and c.kind != TK.UNIQUE) continue;
        const names = coldef.clauseColumns(a, t.sql, c) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Malformed => return d.l.fail(alter.nowhere, "the definition of table \"{s}\" could not be read", .{tab.name}),
        };
        if (!sameNames(names, cols)) continue;
        if ((c.kind == TK.PRIMARY) == primary) try edits.append(a, coldef.remove(c)) else shared = true;
    }
    if (edits.items.len == 0) return d.l.fail(alter.nowhere, "the definition of table \"{s}\" could not be read", .{tab.name});
    // The columns of a primary key stay NOT NULL.
    if (primary) for (cols) |c| {
        const i: usize = @intCast(build.columnIndex(tab, c));
        const cdef = try alter.columnDef(d, t, i);
        const has = for (cdef.clauses) |x| {
            if (x.kind == TK.NOT) break true;
        } else false;
        if (!has) try edits.append(a, .{ .start = cdef.end, .end = cdef.end, .text = " NOT NULL" });
    };
    const x = k.index orelse {
        try dropRowid(d, t, edits.items);
        return true;
    };
    if (!shared) {
        build.clearStatTables(p, t.i_db, "tbl", tab.name);
        build.codeDropIndex(p, x);
        // Those after it, one down, in order.
        const n = autoNumber(x);
        var count: usize = 0;
        var ix = tab.index;
        while (ix) |y| : (ix = y.next) count += @intFromBool(y.idx_type != .appdef);
        for (n + 1..count + 1) |m| build.nestedParse(p, "UPDATE \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " SET name=%Q WHERE type='index' AND name=%Q", &.{
            .{ .str = t.schema }, .{ .str = try autoName(a, tab.name, m - 1) }, .{ .str = try autoName(a, tab.name, m) },
        });
        try d.l.check();
    }
    try alter.write(d, t, edits.items);
    return true;
}

fn sameNames(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.ascii.eqlIgnoreCase(p, q)) return false;
    return true;
}

/// DROP CONSTRAINT of the INTEGER PRIMARY KEY that is the rowid: without
/// it, the column is one the records must hold, so each row is written
/// with its rowid there. An index on the column, whose entries hold it
/// already, is made again after.
fn dropRowid(d: *Ddl, t: Target, edits: []coldef.Edit) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const tab = t.tab;
    var again: std.ArrayList([:0]const u8) = .empty;
    var ix = tab.index;
    while (ix) |x| : (ix = x.next) {
        const on_it = std.mem.indexOfScalar(i16, x.ai_column[0..x.n_key_col], tab.i_pkey) != null;
        if (!on_it and x.col_expr == null and x.part_idx_where == null and !x.has_vcol) continue;
        // (Made again by its text, which names the table alone.)
        const plain = t.i_db == 0 and build.findTable(p.db, tab.name, "temp") == null;
        if (x.idx_type != .appdef or !plain) return d.l.failState(alter.nowhere, .of("0A000"), "dropping the primary key of an integer column that has other constraints is not supported", .{});
        try again.append(a, try indexText(d, t, x.name));
        build.codeDropIndex(p, x);
    }
    try alter.write(d, t, edits);
    const rowid = for ([_][]const u8{ "rowid", "_rowid_", "oid" }) |z| {
        if (build.columnIndex(tab, z) < 0) break z;
    } else return d.l.fail(alter.nowhere, "table \"{s}\" has columns of all the names of its rowid", .{tab.name});
    catalog.codeExec(p, t.i_db, build.mprintf(p, "UPDATE \"%w\".\"%w\" SET \"%w\" = %s", &.{
        .{ .str = t.schema }, .{ .str = tab.name }, .{ .str = tab.cols[@intCast(tab.i_pkey)].name() }, .{ .str = rowid },
    }) catch return error.OutOfMemory);
    for (again.items) |sql| catalog.codeExec(p, t.i_db, sql);
}

/// The CREATE INDEX of index `name`.
fn indexText(d: *Ddl, t: Target, name: []const u8) Error![:0]const u8 {
    var q = catalog.Query.initFmt(d.l.p.db, "SELECT sql FROM \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " WHERE type='index' AND name=%Q", &.{ .{ .str = t.schema }, .{ .str = name } }) catch return error.Failed;
    defer q.deinit();
    const found = q.step() catch return error.Failed;
    const z = (if (found) api.columnText(q.v, 0) else null) orelse return d.l.fail(0, "index \"{s}\" has no CREATE INDEX text", .{name});
    return d.l.p.arena.dupeSentinel(u8, z, 0);
}

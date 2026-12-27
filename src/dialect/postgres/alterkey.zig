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
const constraints = @import("constraints.zig");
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
        if (i < 0) return d.l.failState(alter.nowhere, .of("42703"), "column \"{s}\" of relation \"{s}\" does not exist", .{ c.text, Violation.bare(tab.name) });
        for (i_cols[0..k]) |x| if (x == i) return d.l.failState(tc.pos, .of("42701"), "column \"{s}\" appears twice in {s} constraint", .{ c.text, if (primary) "primary key" else "unique" });
        ic.* = @intCast(i);
    }
    if (primary) for (cols, i_cols) |c, i| {
        const cdef = try alter.columnDef(d, t, @intCast(i));
        if (cols.len == 1 and std.ascii.eqlIgnoreCase(t.sql[cdef.type_start..cdef.type_end], "INTEGER")) {
            try edits.append(a, .{ .start = cdef.type_start, .end = cdef.type_end, .text = not_rowid });
        }
        if (tab.cols[@intCast(i)].not_null != .None) continue;
        try alter.failIfNull(d, t, c.text);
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
        return alter.record(d, t, .unique, cols, tc.name.?);
    }
    if (!same) {
        try alter.createUnique(d, t, cols, index);
        build.nestedParse(p, "UPDATE \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " SET name=%Q, sql=NULL WHERE type='index' AND name=%Q", &.{
            .{ .str = t.schema }, .{ .str = try autoName(a, tab.name, n) }, .{ .str = index },
        });
        try d.l.check();
    }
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

/// DROP CONSTRAINT of `k`, the PRIMARY KEY or UNIQUE constraint `name`.
pub fn drop(d: *Ddl, t: Target, k: pgcatalog.KeyConstraint, name: tree.Name, cascade: bool) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const tab = t.tab;
    const primary = if (k.index) |x| x.idx_type == .primarykey else true;
    const cols = k.cols orelse return d.l.fail(alter.nowhere, "the definition of table \"{s}\" could not be read", .{tab.name});
    try dependents(d, t, cols, primary, name, cascade);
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
    const x = k.index orelse return dropRowid(d, t, edits.items);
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

/// Fail if a foreign key refers to the constraint on `cols`.
fn dependents(d: *Ddl, t: Target, cols: []const []const u8, primary: bool, name: tree.Name, cascade: bool) Error!void {
    const p = d.l.p;
    const a = p.arena;
    var out: std.ArrayList(u8) = .empty;
    var it = p.db.dbs.items[t.i_db].schema.tbl_hash.valueIterator();
    var lines: std.ArrayList([]const u8) = .empty;
    while (it.next()) |child_ptr| {
        const child = child_ptr.*;
        if (child.isView() or child.isVirtual()) continue;
        var fk = child.u.tab.fkey;
        while (fk) |f| : (fk = f.next_from) {
            if (!std.ascii.eqlIgnoreCase(f.to, t.tab.name) or f.cols.len != cols.len) continue;
            const to_primary = f.cols[0].col == null;
            if (to_primary and !primary) continue;
            // (The columns in any order.)
            const refers = to_primary or for (f.cols) |c| {
                for (cols) |x| {
                    if (std.ascii.eqlIgnoreCase(x, c.col.?)) break;
                } else break false;
            } else true;
            if (!refers) continue;
            const from = try a.alloc([]const u8, f.cols.len);
            for (from, f.cols) |*z, c| z.* = child.cols[@intCast(c.i_from)].name();
            const m = catalog.metaOf(p.db, child) catch null;
            const bare = Violation.bare(child.name);
            const fname = pgcatalog.recorded(m, "foreign_key", from) orelse try constraints.fkeyName(a, bare, from);
            try lines.append(a, try std.fmt.allocPrint(a, "constraint {s} on table {s} depends on index {s}", .{ fname, bare, name.text }));
        }
    }
    if (lines.items.len == 0) return;
    if (cascade) return d.l.failState(alter.nowhere, .of("0A000"), "DROP CONSTRAINT ... CASCADE of a key that foreign keys refer to is not supported", .{});
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    for (lines.items, 0..) |z, i| {
        if (i > 0) try out.append(a, '\n');
        try out.appendSlice(a, z);
    }
    return d.l.failFields(alter.nowhere, .of("2BP01"), .{
        .message = try std.fmt.allocPrint(a, "cannot drop constraint {s} on table {s} because other objects depend on it", .{ name.text, Violation.bare(t.tab.name) }),
        .detail = out.items,
        .hint = "Use DROP ... CASCADE to drop the dependent objects too.",
    });
}

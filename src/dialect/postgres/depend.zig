//! What depends on what is dropped: DROP COLUMN, DROP TABLE, DROP VIEW and
//! DROP CONSTRAINT of a key.
//!
//! PostgreSQL refuses to drop what a view, a foreign key of another table
//! or a generated column needs (2BP01, a line of DETAIL for each), or with
//! CASCADE drops those first; SQLite drops it alone. What is of the
//! column's table alone goes with the column without a word: its indexes,
//! its keys and foreign keys, and the CHECKs that name it.
//!
//! The dependents are found when the statement is compiled: a view's by
//! its query (sql/view_uses.zig). They are dropped by statements of the
//! dialect that run in order (alter.steps()), each compiled when the one
//! before has run, the last one the statement itself, which finds none.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const tree = @import("../../ir/tree.zig");
const coldef = @import("../../ir/coldef.zig");
const build = @import("../../sql/build.zig");
const util = @import("../../sql/util.zig");
const walker = @import("../../sql/walker.zig");
const view_uses = @import("../../sql/view_uses.zig");
const catalog = @import("../../catalog/catalog.zig");
const api = @import("../../vdbe/api.zig");
const dialect = @import("../dialect.zig");
const Quoted = dialect.Quoted('"');
const Violation = dialect.Violation;
const alter = @import("alter.zig");
const constraints = @import("constraints.zig");
const ddl = @import("ddl.zig");
const pgcatalog = @import("pgcatalog.zig");

const Allocator = std.mem.Allocator;
const TK = int.TK;
const Ddl = ddl.Ddl;
const Error = alter.Error;

/// Something dropped, or that depends on it.
pub const Object = union(enum) {
    table: *int.Table,
    view: *int.Table,
    column: struct { tab: *int.Table, col: usize },
    /// The primary key or UNIQUE constraint `name` on `cols`.
    key: struct { tab: *int.Table, cols: []const usize, primary: bool, name: []const u8 },
    foreign_key: struct { tab: *int.Table, fk: *int.FKey, name: []const u8 },

    fn eql(x: Object, y: Object) bool {
        return switch (x) {
            .table => |t| y == .table and y.table == t,
            .view => |t| y == .view and y.view == t,
            .column => |c| y == .column and y.column.tab == c.tab and y.column.col == c.col,
            .key => false,
            .foreign_key => |f| y == .foreign_key and y.foreign_key.fk == f.fk,
        };
    }

    /// As PostgreSQL calls it (getObjectDescription()).
    fn print(x: Object, a: Allocator) error{OutOfMemory}![]const u8 {
        return switch (x) {
            .table => |t| std.fmt.allocPrint(a, "table {s}", .{t.name}),
            .view => |t| std.fmt.allocPrint(a, "view {s}", .{t.name}),
            .column => |c| std.fmt.allocPrint(a, "column {s} of table {s}", .{ c.tab.cols[c.col].name(), c.tab.name }),
            .key => |k| std.fmt.allocPrint(a, "constraint {s} on table {s}", .{ k.name, k.tab.name }),
            .foreign_key => |f| std.fmt.allocPrint(a, "constraint {s} on table {s}", .{ f.name, f.tab.name }),
        };
    }
};

const Dependent = struct { obj: Object, on: []const u8 };

const Finder = struct {
    d: *Ddl,
    a: Allocator,
    /// The tables and views, in the order they were made, and what the
    /// views read.
    all: []const *int.Table,
    uses: []const []const view_uses.Use,
    /// Dropped by the statement itself.
    roots: []const Object,
    seen: std.ArrayList(Object) = .empty,
    /// In the order to drop them: one after what depends on it, and the
    /// last made first, so that PostgreSQL's order is the reverse
    /// (findDependentObjects()).
    found: std.ArrayList(Dependent) = .empty,

    fn add(f: *Finder, x: Object, on: Object) Error!void {
        for (f.roots) |r| {
            if (r.eql(x)) return;
            // (A foreign key of a table that is dropped too.)
            if (x == .foreign_key and r == .table and r.table == x.foreign_key.tab) return;
        }
        for (f.seen.items) |o| if (o.eql(x)) return;
        try f.seen.append(f.a, x);
        try f.of(x);
        const what = switch (on) {
            // (The index of the constraint.)
            .key => |k| try std.fmt.allocPrint(f.a, "index {s}", .{k.name}),
            else => try on.print(f.a),
        };
        try f.found.append(f.a, .{ .obj = x, .on = what });
    }

    /// Add what depends on `x`, and on that.
    fn of(f: *Finder, x: Object) Error!void {
        switch (x) {
            .column => |c| for (c.tab.cols, 0..) |*g, i| {
                if (!g.col_flags.intersects(int.COLFLAG.GENERATED) or i == c.col) continue;
                if (names(build.columnExpr(c.tab, g), c.tab, c.col)) try f.add(.{ .column = .{ .tab = c.tab, .col = i } }, x);
            },
            else => {},
        }
        var n = f.all.len;
        while (n > 0) {
            n -= 1;
            const t = f.all[n];
            if (t.isView()) {
                for (f.uses[n]) |u| if (switch (x) {
                    .table, .view => |y| u.tab == y,
                    .column => |c| u.tab == c.tab and u.col == c.col,
                    else => false,
                }) {
                    try f.add(.{ .view = t }, x);
                    break;
                };
                continue;
            }
            // (The last one made is first in the list.)
            var fk = t.u.tab.fkey;
            while (fk) |k| : (fk = k.next_from) {
                if (try f.refers(t, k, x)) try f.add(.{ .foreign_key = .{ .tab = t, .fk = k, .name = try fkeyName(f.a, f.d.l.p.db, t, k) } }, x);
            }
        }
    }

    /// Whether foreign key `k` of table `t` needs `x`, and does not go
    /// with it.
    fn refers(f: *Finder, t: *int.Table, k: *int.FKey, x: Object) Error!bool {
        const parent = switch (x) {
            .table => |p| p,
            .column => |c| c.tab,
            .key => |y| y.tab,
            else => return false,
        };
        if (!std.ascii.eqlIgnoreCase(k.to, parent.name) or t.schema != parent.schema) return false;
        switch (x) {
            .table => return t != parent,
            .column => |c| {
                if (t == parent) for (k.cols) |y| if (y.i_from == c.col) return false;
                return std.mem.indexOfScalar(usize, try parentColumns(f.a, parent, k), c.col) != null;
            },
            .key => |y| {
                // One that names no column refers to the primary key.
                if (k.cols[0].col == null) return y.primary;
                const cols = try parentColumns(f.a, parent, k);
                if (cols.len != y.cols.len) return false;
                for (cols) |c| if (std.mem.indexOfScalar(usize, y.cols, c) == null) return false;
                return true;
            },
            else => unreachable,
        }
    }
};

/// The columns of `parent` foreign key `k` refers to.
fn parentColumns(a: Allocator, parent: *int.Table, k: *int.FKey) error{OutOfMemory}![]const usize {
    var out: std.ArrayList(usize) = .empty;
    if (k.cols[0].col == null) {
        for (parent.cols, 0..) |*c, i| if (c.col_flags.PRIMKEY) try out.append(a, i);
    } else for (k.cols) |c| {
        const i = build.columnIndex(parent, c.col.?);
        if (i >= 0) try out.append(a, @intCast(i));
    }
    return out.items;
}

/// The name of foreign key `k` of `t`: the one given, or PostgreSQL's.
pub fn fkeyName(a: Allocator, db: *int.Sqlite3, t: *int.Table, k: *int.FKey) error{OutOfMemory}![]const u8 {
    const from = try a.alloc([]const u8, k.cols.len);
    for (from, k.cols) |*z, c| z.* = t.cols[@intCast(c.i_from)].name();
    const m = catalog.metaOf(db, t) catch null;
    return pgcatalog.recorded(m, "foreign_key", from) orelse constraints.fkeyName(a, Violation.bare(t.name), from);
}

/// Whether `e`, of the definition of `t`, names column `col` of it.
pub fn names(e: ?*int.Expr, t: *int.Table, col: usize) bool {
    const Look = struct {
        w: walker.Walker,
        col: i32,
        found: bool = false,

        fn on(w: *walker.Walker, x: *int.Expr) walker.WRC {
            const l: *@This() = @fieldParentPtr("w", w);
            if (x.op == TK.COLUMN and x.i_column == l.col) l.found = true;
            return .Continue;
        }
    };
    var l: Look = .{ .w = .{ .expr_callback = Look.on, .u = .{ .n = 0 } }, .col = if (t.i_pkey == @as(i32, @intCast(col))) -1 else @intCast(col) };
    _ = walker.walkExpr(&l.w, e);
    return l.found;
}

/// What depends on `roots`, objects of database `i_db`. Without `cascade`
/// it is an error that names `what` the statement drops.
pub fn find(d: *Ddl, i_db: usize, roots: []const Object, cascade: bool, what: []const u8) Error![]const Object {
    const p = d.l.p;
    const a = p.arena;
    var all: std.ArrayList(*int.Table) = .empty;
    // (A temporary view may read a table of any database.)
    for ([_]usize{ i_db, 1 }, 0..) |db, i| {
        if (i == 1 and i_db == 1) break;
        const schema = p.db.dbs.items[db].schema;
        const first = all.items.len;
        var it = schema.tbl_hash.valueIterator();
        while (it.next()) |t| {
            const x = t.*;
            if (x.isView() or (x.isOrdinary() and x.u.tab.fkey != null)) try all.append(a, x);
        }
        try sort(d, db, all.items[first..]);
    }
    const uses = try a.alloc([]const view_uses.Use, all.items.len);
    for (uses, all.items) |*u, t| u.* = if (t.isView()) try view_uses.of(p.db, a, t) else &.{};
    var f: Finder = .{ .d = d, .a = a, .all = all.items, .uses = uses, .roots = roots };
    for (roots) |r| try f.of(r);
    const found = f.found.items;
    if (found.len == 0) return &.{};
    var lines: std.ArrayList(u8) = .empty;
    for (0..found.len) |i| {
        const x = found[found.len - 1 - i];
        if (i > 0) try lines.append(a, '\n');
        if (cascade) {
            try lines.print(a, "drop cascades to {s}", .{try x.obj.print(a)});
        } else try lines.print(a, "{s} depends on {s}", .{ try x.obj.print(a), x.on });
    }
    if (!cascade) return d.l.failFields(alter.nowhere, .of("2BP01"), .{
        .message = if (roots.len > 1) "cannot drop desired object(s) because other objects depend on them" else try std.fmt.allocPrint(a, "cannot drop {s} because other objects depend on it", .{what}),
        .detail = lines.items,
        .hint = "Use DROP ... CASCADE to drop the dependent objects too.",
    });
    util.notice(p, .{ .fields = if (found.len == 1) .{ .message = lines.items } else .{
        .message = try std.fmt.allocPrint(a, "drop cascades to {d} other objects", .{found.len}),
        .detail = lines.items,
    } });
    const order = try a.alloc(Object, found.len);
    for (order, found) |*o, x| o.* = x.obj;
    return order;
}

/// The foreign keys from one of the tables `roots` to another.
pub fn between(d: *Ddl, roots: []const Object) Error![]const Object {
    const a = d.l.p.arena;
    var out: std.ArrayList(Object) = .empty;
    if (roots.len > 1) for (roots) |r| {
        const t = r.table;
        if (!t.isOrdinary()) continue;
        var fk = t.u.tab.fkey;
        while (fk) |k| : (fk = k.next_from) for (roots) |to| {
            if (to.table == t or to.table.schema != t.schema or !std.ascii.eqlIgnoreCase(k.to, to.table.name)) continue;
            try out.append(a, .{ .foreign_key = .{ .tab = t, .fk = k, .name = try fkeyName(a, d.l.p.db, t, k) } });
            break;
        };
    };
    return out.items;
}

/// Order `list`, tables of database `i_db`, as they were made.
fn sort(d: *Ddl, i_db: usize, list: []*int.Table) Error!void {
    if (list.len < 2) return;
    const p = d.l.p;
    var at: std.StringHashMapUnmanaged(usize) = .empty;
    var q = catalog.Query.initFmt(p.db, "SELECT name FROM \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " WHERE type IN ('table','view') ORDER BY rowid", &.{.{ .str = p.db.dbs.items[i_db].name }}) catch return error.Failed;
    defer q.deinit();
    while (q.step() catch return error.Failed) {
        const z = api.columnText(q.v, 0) orelse continue;
        try at.put(p.arena, try p.arena.dupe(u8, z), at.count());
    }
    std.mem.sort(*int.Table, list, &at, struct {
        fn lt(m: *std.StringHashMapUnmanaged(usize), x: *int.Table, y: *int.Table) bool {
            return (m.get(x.name) orelse 0) < (m.get(y.name) orelse 0);
        }
    }.lt);
}

/// The statements that drop `list`, in `out`.
pub fn drops(d: *Ddl, out: *std.ArrayList([:0]const u8), list: []const Object) Error!void {
    const a = d.l.p.arena;
    for (list) |x| try out.append(a, switch (x) {
        .view => |v| try std.fmt.allocPrintSentinel(a, "DROP VIEW {s}", .{try ref(d, v)}, 0),
        .column => |c| try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP COLUMN {f}", .{ try ref(d, c.tab), Quoted{ .z = c.tab.cols[c.col].name() } }, 0),
        .foreign_key => |f| try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP CONSTRAINT {f}", .{ try ref(d, f.tab), Quoted{ .z = f.name } }, 0),
        .table, .key => unreachable,
    });
}

/// The name of `t` in a statement of the dialect, with its schema.
pub fn ref(d: *Ddl, t: *int.Table) Error![]const u8 {
    return qualified(d, catalog.schemaName(d.l.p.db, t), t.name);
}

fn qualified(d: *Ddl, db: []const u8, name: []const u8) Error![]const u8 {
    const a = d.l.p.arena;
    if (std.mem.eql(u8, db, "main")) if (catalog.schemas.split(name)) |s| if (catalog.schemas.exists(d.l.p.db, s.schema) catch false) {
        return std.fmt.allocPrint(a, "{f}.{f}", .{ Quoted{ .z = s.schema }, Quoted{ .z = s.name } });
    };
    const schema = if (std.mem.eql(u8, db, "main")) "public" else if (std.mem.eql(u8, db, "temp")) "pg_temp" else db;
    return std.fmt.allocPrint(a, "{f}.{f}", .{ Quoted{ .z = schema }, Quoted{ .z = name } });
}

/// DROP COLUMN `name` of `tab`: whether all of it is done here, or the
/// column is left to drop (lower.zig).
pub fn dropColumn(d: *Ddl, tab: *int.Table, name: tree.Name, cascade: bool) Error!bool {
    const p = d.l.p;
    const a = p.arena;
    const col: usize = @intCast(build.columnIndex(tab, name.text));
    const t = try alter.target(d, tab);
    const root: Object = .{ .column = .{ .tab = tab, .col = col } };
    var list: std.ArrayList([:0]const u8) = .empty;
    try drops(d, &list, try find(d, t.i_db, &.{root}, cascade, try std.fmt.allocPrint(a, "column {s} of table {s}", .{ name.text, tab.name })));
    // Its indexes, then its keys, the primary key last (alterkey.zig
    // drops the one that is the rowid of a column with no other).
    const bare = Violation.bare(tab.name);
    for ([_]int.IdxType{ .appdef, .unique, .primarykey }) |kind| {
        var ix = tab.index;
        while (ix) |x| : (ix = x.next) {
            if (x.idx_type != kind or !indexNames(x, tab, col)) continue;
            if (kind == .appdef) {
                try list.append(a, try std.fmt.allocPrintSentinel(a, "DROP INDEX {s}", .{try qualified(d, t.schema, x.name)}, 0));
                continue;
            }
            const key = try pgcatalog.keyName(a, p.db, tab, bare, x);
            try list.append(a, try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP CONSTRAINT {f}", .{ try ref(d, tab), Quoted{ .z = key } }, 0));
        }
    }
    if (tab.hasRowid() and tab.i_pkey == @as(i32, @intCast(col))) {
        const m = catalog.metaOf(p.db, tab) catch null;
        const key = pgcatalog.recorded(m, "primary_key", &.{tab.cols[col].name()}) orelse try std.fmt.allocPrint(a, "{s}_pkey", .{bare});
        try list.append(a, try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP CONSTRAINT {f}", .{ try ref(d, tab), Quoted{ .z = key } }, 0));
    }
    if (list.items.len > 0) {
        try list.append(a, try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP COLUMN {f}", .{ try ref(d, tab), Quoted{ .z = tab.cols[col].name() } }, 0));
        try alter.steps(d, list.items);
        return true;
    }
    // The foreign keys and CHECKs that name it, outside its definition.
    if (col >= t.def.columns.len) return d.l.fail(alter.nowhere, "the definition of table \"{s}\" could not be read", .{tab.name});
    var edits: std.ArrayList(coldef.Edit) = .empty;
    const checks = tab.check;
    var n: usize = 0;
    for (t.def.columns, 0..) |c, i| for (c.clauses) |x| if (x.kind == TK.CHECK) {
        defer n += 1;
        if (i != col and checks != null and n < checks.?.len() and names(checks.?.at(n).expr, tab, col)) try edits.append(a, coldef.remove(x));
    };
    for (t.def.constraints) |x| {
        if (x.kind == TK.CHECK) {
            defer n += 1;
            if (checks != null and n < checks.?.len() and names(checks.?.at(n).expr, tab, col)) try edits.append(a, coldef.remove(x));
        } else if (x.kind == TK.FOREIGN) {
            const from = coldef.clauseColumns(a, t.sql, x) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.Malformed => continue,
            };
            for (from) |z| if (std.ascii.eqlIgnoreCase(z, tab.cols[col].name())) {
                try edits.append(a, coldef.remove(x));
                break;
            };
        }
    }
    var fk = tab.u.tab.fkey;
    while (fk) |k| : (fk = k.next_from) {
        for (k.cols) |c| if (c.i_from == col) {
            alter.forget(p, t.schema, tab.name, try fkeyName(a, p.db, tab, k));
            break;
        };
    }
    try alter.write(d, t, edits.items);
    return false;
}

fn indexNames(x: *int.Index, tab: *int.Table, col: usize) bool {
    for (x.ai_column[0..x.n_key_col]) |c| if (c == col) return true;
    if (x.col_expr) |l| for (l.slice()) |it| if (names(it.expr, tab, col)) return true;
    return names(x.part_idx_where, tab, col);
}

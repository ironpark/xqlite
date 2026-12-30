//! What depends on what is dropped: DROP COLUMN, DROP TABLE, DROP VIEW,
//! DROP SEQUENCE, DROP SCHEMA, DROP TYPE and DROP CONSTRAINT of a key; and on the
//! column whose type changes (typeChange()).
//!
//! PostgreSQL refuses to drop what a view, a foreign key of another table,
//! a generated column or a DEFAULT needs (2BP01, a line of DETAIL for each), or with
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
const matview = catalog.matview;
const api = @import("../../vdbe/api.zig");
const dialect = @import("../dialect.zig");
const Quoted = dialect.Quoted('"');
const Violation = dialect.Violation;
const alter = @import("alter.zig");
const naming = @import("names.zig");
const ddl = @import("ddl.zig");
const pgcatalog = @import("pgcatalog.zig");
const state = @import("state.zig");

const Allocator = std.mem.Allocator;
const TK = int.TK;
const Ddl = ddl.Ddl;
const Error = alter.Error;

/// Something dropped, or that depends on it.
pub const Object = union(enum) {
    table: *int.Table,
    view: *int.Table,
    /// A materialized view (matview.zig: its table).
    matview: *int.Table,
    column: struct { tab: *int.Table, col: usize },
    /// The primary key or UNIQUE constraint `name` on `cols`.
    key: struct { tab: *int.Table, cols: []const usize, primary: bool, name: []const u8 },
    foreign_key: struct { tab: *int.Table, fk: *int.FKey, name: []const u8 },
    /// The sequence of this SQLite name (of main).
    sequence: []const u8,
    /// The DEFAULT of a column.
    default: struct { tab: *int.Table, col: usize },
    /// The schema of CREATE SCHEMA of this name, with all that is in it.
    schema: []const u8,
    /// An enum type, or that of its arrays.
    type: view_uses.Type,
    /// The CHECK constraint `name`, the `i`th of its table.
    check: struct { tab: *int.Table, i: usize, name: []const u8 },

    fn eql(x: Object, y: Object) bool {
        return switch (x) {
            .table => |t| y == .table and y.table == t,
            .view => |t| y == .view and y.view == t,
            .matview => |t| y == .matview and y.matview == t,
            .column => |c| y == .column and y.column.tab == c.tab and y.column.col == c.col,
            .key => false,
            .foreign_key => |f| y == .foreign_key and y.foreign_key.fk == f.fk,
            .sequence => |z| y == .sequence and std.ascii.eqlIgnoreCase(y.sequence, z),
            .default => |c| y == .default and y.default.tab == c.tab and y.default.col == c.col,
            .schema => |z| y == .schema and std.ascii.eqlIgnoreCase(y.schema, z),
            .type => |t| y == .type and y.type.eql(t),
            .check => |c| y == .check and y.check.tab == c.tab and y.check.i == c.i,
        };
    }

    /// As PostgreSQL calls it (getObjectDescription()).
    pub fn print(x: Object, d: *Ddl) error{OutOfMemory}![]const u8 {
        const a = d.l.p.arena;
        return switch (x) {
            .table => |t| std.fmt.allocPrint(a, "table {s}", .{try tabName(d, t)}),
            .view => |t| std.fmt.allocPrint(a, "view {s}", .{try tabName(d, t)}),
            .matview => |t| std.fmt.allocPrint(a, "materialized view {s}", .{try tabName(d, t)}),
            .column => |c| std.fmt.allocPrint(a, "column {s} of table {s}", .{ c.tab.cols[c.col].name(), try tabName(d, c.tab) }),
            .key => |k| std.fmt.allocPrint(a, "constraint {s} on table {s}", .{ k.name, try tabName(d, k.tab) }),
            .foreign_key => |f| std.fmt.allocPrint(a, "constraint {s} on table {s}", .{ f.name, try tabName(d, f.tab) }),
            .sequence => |z| std.fmt.allocPrint(a, "sequence {s}", .{try relName(d, "main", z)}),
            .default => |c| std.fmt.allocPrint(a, "default value for column {s} of table {s}", .{ c.tab.cols[c.col].name(), try tabName(d, c.tab) }),
            .schema => |z| std.fmt.allocPrint(a, "schema {s}", .{z}),
            .type => |t| std.fmt.allocPrint(a, "type {s}{s}", .{ try relName(d, "main", t.name), if (t.array) "[]" else "" }),
            .check => |c| std.fmt.allocPrint(a, "constraint {s} on table {s}", .{ c.name, try tabName(d, c.tab) }),
        };
    }

    /// The table that it is part of.
    fn owner(x: Object) ?*int.Table {
        return switch (x) {
            .column => |c| c.tab,
            .default => |c| c.tab,
            .foreign_key => |f| f.tab,
            .check => |c| c.tab,
            else => null,
        };
    }
};

fn tabName(d: *Ddl, t: *int.Table) error{OutOfMemory}![]const u8 {
    return relName(d, catalog.schemaName(d.l.p.db, t), t.name);
}

/// The relation of SQLite name `full` in database `db_name`, as
/// PostgreSQL's messages call it: with its schema unless search_path
/// finds it by its name alone.
pub fn relName(d: *Ddl, db_name: []const u8, full: []const u8) error{OutOfMemory}![]const u8 {
    const seq = catalog.sequence.shortName(full);
    if (seq.ptr != full.ptr) return pgcatalog.quoteIdent(d.l.p.arena, seq);
    const p = d.l.p;
    const a = p.arena;
    var schema: []const u8 = if (std.mem.eql(u8, db_name, "main")) "public" else if (std.mem.eql(u8, db_name, "temp")) "pg_temp" else db_name;
    var name = full;
    if (std.mem.eql(u8, db_name, "main")) if (catalog.schemas.split(full)) |s| if (catalog.schemas.exists(p.db, s.schema) catch false) {
        schema = s.schema;
        name = s.name;
    };
    const quoted = try pgcatalog.quoteIdent(a, name);
    if (std.mem.eql(u8, schema, "pg_temp")) return quoted;
    for (try state.splitPath(a, p.db.xq.postgres.searchPath())) |e| {
        if (std.ascii.eqlIgnoreCase(e, schema)) return quoted;
        const other = if (std.mem.eql(u8, e, "public")) name else try catalog.schemas.mangle(a, e, name);
        if (ddl.relationExists(p.db, other, "main") or ddl.sequenceExists(p.db, other)) break;
    }
    return std.fmt.allocPrint(a, "{s}.{s}", .{ try pgcatalog.quoteIdent(a, schema), quoted });
}

const Dependent = struct { obj: Object, on: []const u8 };

const Finder = struct {
    d: *Ddl,
    a: Allocator,
    /// The tables and views, in the order they were made, and what the
    /// views read.
    all: []const *int.Table,
    uses: []const view_uses.Reads,
    /// The sequences that no column owns, for a schema dropped.
    sequences: []const []const u8 = &.{},
    /// Dropped by the statement itself.
    roots: []const Object,
    seen: std.ArrayList(Object) = .empty,
    /// In the order to drop them: one after what depends on it, and the
    /// last made first, so that PostgreSQL's order is the reverse
    /// (findDependentObjects()).
    found: std.ArrayList(Dependent) = .empty,
    /// The foreign keys of a column of a type dropped, which go with it
    /// without a word, but first: the column they refer to may go before.
    keys: std.ArrayList(Object) = .empty,

    fn add(f: *Finder, x: Object, on: Object) Error!void {
        for (f.roots) |r| {
            if (r.eql(x)) return;
            // (Part of a table, or the DEFAULT of a column, that is
            // dropped too.)
            if (x.owner()) |t| switch (r) {
                .table => |y| if (y == t) return,
                .schema => |z| if (inSchema(f.d, t, z)) return,
                .column => |c| if (x == .default and c.tab == t and c.col == x.default.col) return,
                else => {},
            };
        }
        for (f.seen.items) |o| if (o.eql(x)) return;
        if (x == .foreign_key) for (x.foreign_key.fk.cols) |c| if (f.typed(x.foreign_key.tab, @intCast(c.i_from))) {
            try f.seen.append(f.a, x);
            return f.keys.append(f.a, x);
        };
        try f.seen.append(f.a, x);
        try f.of(x);
        const what = switch (on) {
            // (The index of the constraint.)
            .key => |k| if (x == .view or x == .matview) try on.print(f.d) else try std.fmt.allocPrint(f.a, "index {s}", .{k.name}),
            else => try on.print(f.d),
        };
        try f.found.append(f.a, .{ .obj = x, .on = what });
    }

    /// What view `t` is: that of a materialized view's query is that one;
    /// null for one of none (left behind).
    fn viewOf(f: *const Finder, t: *int.Table) ?Object {
        if (matview.owner(f.d.l.p.db, t)) |m| return .{ .matview = m };
        return if (matview.isCompanionName(t.name)) null else .{ .view = t };
    }

    /// Add what depends on `x`, and on that (`x` is dropped).
    fn of(f: *Finder, x: Object) Error!void {
        // The sequences that go with it.
        switch (x) {
            .table => |t| for (try owned(f.d, t, null)) |z| try f.of(.{ .sequence = z }),
            .column => |c| for (try owned(f.d, c.tab, c.col)) |z| try f.of(.{ .sequence = z }),
            else => {},
        }
        switch (x) {
            .column => |c| for (c.tab.cols, 0..) |*g, i| {
                if (!g.col_flags.intersects(int.COLFLAG.GENERATED) or i == c.col) continue;
                if (names(build.columnExpr(c.tab, g), c.tab, c.col)) try f.add(.{ .column = .{ .tab = c.tab, .col = i } }, x);
            },
            else => {},
        }
        if (x == .type) return f.ofType(x);
        var n = f.all.len;
        if (x == .schema) try f.schemaSequences(x, n);
        while (n > 0) {
            n -= 1;
            const t = f.all[n];
            if (x == .schema) {
                if (inSchema(f.d, t, x.schema)) {
                    if (!t.isView()) {
                        try f.add(if (matview.is(f.d.l.p.db, t)) .{ .matview = t } else .{ .table = t }, x);
                    } else if (!matview.isCompanionName(t.name)) try f.add(.{ .view = t }, x);
                }
                try f.schemaSequences(x, n);
                continue;
            }
            if (t.isView()) {
                const by = f.viewOf(t) orelse continue;
                const hit = switch (x) {
                    .sequence => |z| for (f.uses[n].sequences) |s| {
                        if (std.ascii.eqlIgnoreCase(s, z)) break true;
                    } else false,
                    .key => |k| k.primary and std.mem.indexOfScalar(*int.Table, f.uses[n].keys, k.tab) != null,
                    else => false,
                };
                if (hit) try f.add(by, x);
                for (f.uses[n].uses) |u| if (switch (x) {
                    .table, .view, .matview => |y| u.tab == y,
                    .column => |c| u.tab == c.tab and u.col == c.col,
                    else => false,
                }) {
                    try f.add(by, x);
                    break;
                };
                continue;
            }
            if (x == .sequence) {
                var i = t.cols.len;
                while (i > 0) {
                    i -= 1;
                    const c = &t.cols[i];
                    if (c.col_flags.intersects(int.COLFLAG.GENERATED)) continue;
                    if (calls(build.columnExpr(t, c), x.sequence)) try f.add(.{ .default = .{ .tab = t, .col = i } }, x);
                }
                continue;
            }
            // (The last one made is first in the list.)
            var fk = t.u.tab.fkey;
            while (fk) |k| : (fk = k.next_from) {
                if (try f.refers(t, k, x)) try f.add(.{ .foreign_key = .{ .tab = t, .fk = k, .name = try fkeyName(f.a, f.d.l.p.db, t, k) } }, x);
            }
        }
    }

    /// Whether column `col` of `t` is of a type dropped, or an array of it.
    fn typed(f: *const Finder, t: *int.Table, col: usize) bool {
        for (f.roots) |r| if (r == .type) for ([_]bool{ false, true }) |array| {
            if (f.isOf(t, col, .{ .name = r.type.name, .array = array })) return true;
        };
        return false;
    }

    fn isOf(f: *const Finder, t: *int.Table, col: usize, ty: view_uses.Type) bool {
        const m = (catalog.metaOf(f.d.l.p.db, t) catch null) orelse return false;
        const z = m.value(t.cols[col].name(), catalog.Key.decl_type) orelse return false;
        const name = if (std.mem.endsWith(u8, z, "[]")) z[0 .. z.len - 2] else z;
        return ty.array == (name.len != z.len) and std.mem.eql(u8, name, ty.name);
    }

    /// Add what depends on the type `x`: the columns of it, and the views,
    /// CHECKs and DEFAULTs with a value of it; those of its arrays last.
    fn ofType(f: *Finder, x: Object) Error!void {
        const ty = x.type;
        var n = f.all.len;
        while (n > 0) {
            n -= 1;
            const t = f.all[n];
            if (t.isView()) {
                const by = f.viewOf(t) orelse continue;
                for (f.uses[n].types) |u| if (u.eql(ty)) {
                    try f.add(by, x);
                    break;
                };
                continue;
            }
            // (A materialized view's columns are its query's.)
            if (matview.is(f.d.l.p.db, t)) continue;
            if (t.check) |list| {
                const all = try naming.checks(f.a, t);
                var i = list.len();
                while (i > 0) {
                    i -= 1;
                    if (dialect.checkState(all[i]) != null or !casts(list.at(i).expr, ty)) continue;
                    // One that names a column of the type goes with it.
                    for (0..t.cols.len) |c| {
                        if (f.typed(t, c) and names(list.at(i).expr, t, c)) break;
                    } else try f.add(.{ .check = .{ .tab = t, .i = i, .name = all[i] } }, x);
                }
            }
            var i = t.cols.len;
            while (i > 0) {
                i -= 1;
                const c = &t.cols[i];
                if (f.typed(t, i) or !casts(build.columnExpr(t, c), ty)) continue;
                try f.add(if (c.col_flags.intersects(int.COLFLAG.GENERATED)) .{ .column = .{ .tab = t, .col = i } } else .{ .default = .{ .tab = t, .col = i } }, x);
            }
            for (0..t.cols.len) |c| if (f.isOf(t, c, ty)) try f.add(.{ .column = .{ .tab = t, .col = c } }, x);
        }
        if (!ty.array) try f.of(.{ .type = .{ .name = ty.name, .array = true } });
    }

    /// The sequences of schema `x` that were made before the `n`th of
    /// `all` and after the one before. When is not kept: as if before the
    /// first that uses it, or the last of all.
    fn schemaSequences(f: *Finder, x: Object, n: usize) Error!void {
        var i = f.sequences.len;
        while (i > 0) {
            i -= 1;
            const z = f.sequences[i];
            const s = catalog.schemas.split(z) orelse continue;
            if (!std.ascii.eqlIgnoreCase(s.schema, x.schema)) continue;
            const first = for (f.all, f.uses, 0..) |t, u, k| {
                for (u.sequences) |y| {
                    if (std.ascii.eqlIgnoreCase(y, z)) break;
                } else for (t.cols) |*c| {
                    if (!t.isView() and !c.col_flags.intersects(int.COLFLAG.GENERATED) and calls(build.columnExpr(t, c), z)) break;
                } else continue;
                break k;
            } else f.all.len;
            if (first == n) try f.add(.{ .sequence = z }, x);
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

/// Whether `t` is in schema `schema` of CREATE SCHEMA.
fn inSchema(d: *Ddl, t: *int.Table, schema: []const u8) bool {
    if (!std.mem.eql(u8, catalog.schemaName(d.l.p.db, t), "main")) return false;
    const s = catalog.schemas.split(t.name) orelse return false;
    return std.ascii.eqlIgnoreCase(s.schema, schema);
}

/// The sequences that column `col` of `t` owns (null: any of them).
fn owned(d: *Ddl, t: *int.Table, col: ?usize) Error![]const []const u8 {
    const a = d.l.p.arena;
    var out: std.ArrayList([]const u8) = .empty;
    const m = (catalog.metaOf(d.l.p.db, t) catch null) orelse return &.{};
    for (m.entries) |e| {
        if (!std.mem.eql(u8, e.key, catalog.Key.identity) and !std.mem.startsWith(u8, e.key, catalog.Key.owns)) continue;
        if (col) |c| if (!std.ascii.eqlIgnoreCase(e.col, t.cols[c].name())) continue;
        try out.append(a, try a.dupe(u8, e.value));
    }
    return out.items;
}

/// Whether `e` calls a function of sequence `name`.
fn calls(e: ?*int.Expr, name: []const u8) bool {
    const Look = struct {
        w: walker.Walker,
        name: []const u8,
        found: bool = false,

        fn on(w: *walker.Walker, x: *int.Expr) walker.WRC {
            const l: *@This() = @fieldParentPtr("w", w);
            if (view_uses.sequenceOf(x)) |z| if (std.ascii.eqlIgnoreCase(z, l.name)) {
                l.found = true;
            };
            return .Continue;
        }
    };
    var l: Look = .{ .w = .{ .expr_callback = Look.on, .u = .{ .n = 0 } }, .name = name };
    _ = walker.walkExpr(&l.w, e);
    return l.found;
}

/// Whether `e` casts to type `t`.
fn casts(e: ?*int.Expr, t: view_uses.Type) bool {
    const Look = struct {
        w: walker.Walker,
        t: view_uses.Type,
        found: bool = false,

        fn on(w: *walker.Walker, x: *int.Expr) walker.WRC {
            const l: *@This() = @fieldParentPtr("w", w);
            if (view_uses.castOf(x)) |y| if (y.eql(l.t)) {
                l.found = true;
            };
            return .Continue;
        }
    };
    var l: Look = .{ .w = .{ .expr_callback = Look.on, .u = .{ .n = 0 } }, .t = t };
    _ = walker.walkExpr(&l.w, e);
    return l.found;
}

/// The identity column that sequence `name` numbers, which needs it as
/// long as it is one.
pub fn identityOf(d: *Ddl, name: []const u8) Error!?Object {
    const db = d.l.p.db;
    for ([_]usize{ 0, 1 }) |i| {
        var it = db.dbs.items[i].schema.tbl_hash.valueIterator();
        while (it.next()) |t| {
            if (!t.*.isOrdinary()) continue;
            const m = (catalog.metaOf(db, t.*) catch null) orelse continue;
            for (m.entries) |e| {
                if (!std.mem.eql(u8, e.key, catalog.Key.identity) or !std.ascii.eqlIgnoreCase(e.value, name)) continue;
                if (m.value(e.col, catalog.Key.identity_kind) == null) continue;
                const c = build.columnIndex(t.*, e.col);
                if (c >= 0) return .{ .column = .{ .tab = t.*, .col = @intCast(c) } };
            }
        }
    }
    return null;
}

/// ALTER COLUMN TYPE of column `col` of `tab`: an error if a generated
/// column or a view uses it, as PostgreSQL refuses it
/// (RememberAllDependentForRebuilding()).
pub fn typeChange(d: *Ddl, i_db: usize, tab: *int.Table, col: usize) Error!void {
    const a = d.l.p.arena;
    const name = tab.cols[col].name();
    for (tab.cols, 0..) |*g, i| {
        if (i == col or !g.col_flags.intersects(int.COLFLAG.GENERATED) or !names(build.columnExpr(tab, g), tab, col)) continue;
        return d.l.failFields(alter.nowhere, .of("0A000"), .{
            .message = "cannot alter type of a column used by a generated column",
            .detail = try std.fmt.allocPrint(a, "Column \"{s}\" is used by generated column \"{s}\".", .{ name, g.name() }),
        });
    }
    for (try relations(d, i_db)) |v| {
        if (!v.isView()) continue;
        const m = matview.owner(d.l.p.db, v);
        if (m == null and matview.isCompanionName(v.name)) continue;
        for ((try view_uses.of(d.l.p.db, a, v)).uses) |u| if (u.tab == tab and u.col == col) {
            return d.l.failFields(alter.nowhere, .of("0A000"), .{
                .message = "cannot alter type of a column used by a view or rule",
                .detail = try std.fmt.allocPrint(a, "rule _RETURN on {s}view {s} depends on column \"{s}\"", .{ if (m != null) "materialized " else "", try tabName(d, m orelse v), name }),
            });
        };
    }
}

/// The columns of `parent` foreign key `k` refers to.
pub fn parentColumns(a: Allocator, parent: *int.Table, k: *int.FKey) error{OutOfMemory}![]const usize {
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
    std.debug.assert(k.from == t);
    return naming.ofForeignKey(a, db, k);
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

/// The tables and views of database `i_db` and the temporary ones, in the
/// order they were made. (A temporary view may read a table of any
/// database, and a DEFAULT in any names a sequence of main.)
pub fn relations(d: *Ddl, i_db: usize) Error![]const *int.Table {
    const p = d.l.p;
    const a = p.arena;
    var all: std.ArrayList(*int.Table) = .empty;
    for ([_]usize{ i_db, 1 }, 0..) |db, i| {
        if (i == 1 and i_db == 1) break;
        const schema = p.db.dbs.items[db].schema;
        const first = all.items.len;
        var it = schema.tbl_hash.valueIterator();
        while (it.next()) |t| {
            const x = t.*;
            if ((x.isView() or x.isOrdinary()) and !ownTable(x.name)) try all.append(a, x);
        }
        try sort(d, db, all.items[first..]);
    }
    return all.items;
}

/// Whether `name` is a table of the engine's.
fn ownTable(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, "sqlite_") or std.mem.eql(u8, name, catalog.table_name) or std.mem.eql(u8, name, catalog.sequence.table_name);
}

/// What depends on `roots`, objects of database `i_db`, in the order to
/// drop it. Without `cascade` it is an error that names the first root.
pub fn find(d: *Ddl, i_db: usize, roots: []const Object, cascade: bool) Error![]const Object {
    const p = d.l.p;
    const a = p.arena;
    const all = try relations(d, i_db);
    // (In memory, for the types of the columns a view compares.)
    for (all) |t| if (!t.isView()) {
        _ = catalog.metaOf(p.db, t) catch null;
    };
    const uses = try a.alloc(view_uses.Reads, all.len);
    for (uses, all) |*u, t| u.* = if (t.isView()) try view_uses.of(p.db, a, t) else .{};
    var f: Finder = .{ .d = d, .a = a, .all = all, .uses = uses, .roots = roots };
    if (roots[0] == .schema) f.sequences = try freeSequences(d);
    for (roots) |r| try f.of(r);
    const found = f.found.items;
    if (found.len == 0) return &.{};
    var lines: std.ArrayList(u8) = .empty;
    for (0..found.len) |i| {
        const x = found[found.len - 1 - i];
        if (i > 0) try lines.append(a, '\n');
        if (cascade) {
            try lines.print(a, "drop cascades to {s}", .{try x.obj.print(d)});
        } else try lines.print(a, "{s} depends on {s}", .{ try x.obj.print(d), x.on });
    }
    if (!cascade) return d.l.failFields(alter.nowhere, .of("2BP01"), .{
        .message = if (roots.len > 1) "cannot drop desired object(s) because other objects depend on them" else try std.fmt.allocPrint(a, "cannot drop {s} because other objects depend on it", .{try roots[0].print(d)}),
        .detail = lines.items,
        .hint = "Use DROP ... CASCADE to drop the dependent objects too.",
    });
    util.notice(p, .{ .fields = if (found.len == 1) .{ .message = lines.items } else .{
        .message = try std.fmt.allocPrint(a, "drop cascades to {d} other objects", .{found.len}),
        .detail = lines.items,
    } });
    const order = try a.alloc(Object, f.keys.items.len + found.len);
    @memcpy(order[0..f.keys.items.len], f.keys.items);
    for (order[f.keys.items.len..], found) |*o, x| o.* = x.obj;
    return order;
}

/// The objects other than those that go with it that depend on `x`, of
/// database `i_db`.
pub fn dependents(d: *Ddl, i_db: usize, x: Object) Error![]const Object {
    const p = d.l.p;
    const all = try relations(d, i_db);
    for (all) |t| if (!t.isView()) {
        _ = catalog.metaOf(p.db, t) catch null;
    };
    const uses = try p.arena.alloc(view_uses.Reads, all.len);
    for (uses, all) |*u, t| u.* = if (t.isView()) try view_uses.of(p.db, p.arena, t) else .{};
    var f: Finder = .{ .d = d, .a = p.arena, .all = all, .uses = uses, .roots = &.{x} };
    try f.of(x);
    const out = try p.arena.alloc(Object, f.found.items.len);
    for (out, f.found.items) |*o, y| o.* = y.obj;
    return out;
}

/// The sequences that no column owns.
fn freeSequences(d: *Ddl) Error![]const []const u8 {
    const p = d.l.p;
    var out: std.ArrayList([]const u8) = .empty;
    if (!catalog.sequence.exists(p.db, catalog.main_schema)) return &.{};
    var q = catalog.Query.initFmt(p.db, "SELECT name FROM main.xq_sequence%s ORDER BY rowid", &.{.{
        .str = if (catalog.exists(p.db, catalog.main_schema)) " WHERE name NOT IN (SELECT value FROM main.xq_catalog WHERE " ++ catalog.owned_sequence ++ ")" else "",
    }}) catch return error.Failed;
    defer q.deinit();
    while (q.step() catch return error.Failed) try out.append(p.arena, try p.arena.dupe(u8, api.columnText(q.v, 0) orelse continue));
    return out.items;
}

/// The foreign keys from one of the tables `roots` to another.
pub fn between(d: *Ddl, roots: []const Object) Error![]const Object {
    const a = d.l.p.arena;
    var out: std.ArrayList(Object) = .empty;
    if (roots.len > 1) for (roots) |r| {
        if (r != .table) continue;
        const t = r.table;
        if (!t.isOrdinary()) continue;
        var fk = t.u.tab.fkey;
        while (fk) |k| : (fk = k.next_from) for (roots) |to| {
            if (to != .table) continue;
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
        .matview => |v| try std.fmt.allocPrintSentinel(a, "DROP MATERIALIZED VIEW {s}", .{try ref(d, v)}, 0),
        .column => |c| try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP COLUMN {f}", .{ try ref(d, c.tab), Quoted{ .z = c.tab.cols[c.col].name() } }, 0),
        .foreign_key => |f| try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP CONSTRAINT {f}", .{ try ref(d, f.tab), Quoted{ .z = f.name } }, 0),
        .default => |c| try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} ALTER COLUMN {f} DROP DEFAULT", .{ try ref(d, c.tab), Quoted{ .z = c.tab.cols[c.col].name() } }, 0),
        .table => |t| try std.fmt.allocPrintSentinel(a, "DROP TABLE {s}", .{try ref(d, t)}, 0),
        .sequence => |z| try std.fmt.allocPrintSentinel(a, "DROP SEQUENCE {s}", .{try qualified(d, "main", z)}, 0),
        .check => |c| try std.fmt.allocPrintSentinel(a, "ALTER TABLE {s} DROP CONSTRAINT {f}", .{ try ref(d, c.tab), Quoted{ .z = c.name } }, 0),
        .key, .schema, .type => unreachable,
    });
}

/// DROP of `roots`, all of a kind, of database `i_db`, when others depend
/// on them: refused, or with `cascade` all of them dropped here (true).
pub fn drop(d: *Ddl, i_db: usize, roots: []const Object, cascade: bool) Error!bool {
    const a = d.l.p.arena;
    const list = try find(d, i_db, roots, cascade);
    // A foreign key from one of the tables to another goes first: the
    // rows of the first table dropped may be referred to.
    const keys = try between(d, roots);
    if (list.len == 0 and keys.len == 0) return false;
    var out: std.ArrayList([:0]const u8) = .empty;
    try drops(d, &out, list);
    try drops(d, &out, keys);
    var last: std.ArrayList(u8) = .empty;
    for (roots, 0..) |r, i| {
        try last.appendSlice(a, if (i > 0) ", " else switch (r) {
            .table => "DROP TABLE ",
            .view => "DROP VIEW ",
            .sequence => "DROP SEQUENCE ",
            else => unreachable,
        });
        try last.appendSlice(a, switch (r) {
            .table, .view => |t| try ref(d, t),
            .sequence => |z| try qualified(d, "main", z),
            else => unreachable,
        });
    }
    try out.append(a, try a.dupeSentinel(u8, last.items, 0));
    try alter.steps(d, out.items);
    return true;
}

/// DROP SCHEMA of `schemas` when they are not empty: refused, or with
/// `cascade` they and what depends on what is in them dropped here (true).
pub fn dropSchemas(d: *Ddl, schemas: []const []const u8, cascade: bool) Error!bool {
    const a = d.l.p.arena;
    const roots = try a.alloc(Object, schemas.len);
    for (roots, schemas) |*r, z| r.* = .{ .schema = z };
    const list = try find(d, 0, roots, cascade);
    if (list.len == 0) return false;
    // What is not in them first, and the keys between their tables.
    var out: std.ArrayList([:0]const u8) = .empty;
    var tables: std.ArrayList(Object) = .empty;
    var rest: std.ArrayList(Object) = .empty;
    for (list) |x| switch (x) {
        .table => try tables.append(a, x),
        .sequence => try rest.append(a, x),
        else => try drops(d, &out, &.{x}),
    };
    try drops(d, &out, try between(d, tables.items));
    try drops(d, &out, tables.items);
    try drops(d, &out, rest.items);
    // The statement itself, which finds none.
    var last: std.ArrayList(u8) = .empty;
    for (schemas, 0..) |z, i| try last.print(a, "{s}{f}", .{ if (i > 0) ", " else "DROP SCHEMA ", Quoted{ .z = z } });
    try out.append(a, try a.dupeSentinel(u8, last.items, 0));
    try alter.steps(d, out.items);
    return true;
}

/// DROP TYPE of the enum types `list` when others depend on them: refused,
/// or with `cascade` all of them dropped here (true).
pub fn dropTypes(d: *Ddl, list: []const []const u8, cascade: bool) Error!bool {
    const a = d.l.p.arena;
    const roots = try a.alloc(Object, list.len);
    for (roots, list) |*r, z| r.* = .{ .type = .{ .name = z } };
    const found = try find(d, 0, roots, cascade);
    if (found.len == 0) return false;
    var out: std.ArrayList([:0]const u8) = .empty;
    try drops(d, &out, found);
    var last: std.ArrayList(u8) = .empty;
    for (list, 0..) |z, i| try last.print(a, "{s}{f}", .{ if (i > 0) ", " else "DROP TYPE ", Quoted{ .z = z } });
    try out.append(a, try a.dupeSentinel(u8, last.items, 0));
    try alter.steps(d, out.items);
    return true;
}

/// The name of `t` in a statement of the dialect, with its schema.
pub fn ref(d: *Ddl, t: *int.Table) Error![]const u8 {
    return qualified(d, catalog.schemaName(d.l.p.db, t), t.name);
}

/// ref() of the table `name` (SQLite's) of database `db`.
pub fn qualified(d: *Ddl, db: []const u8, name: []const u8) Error![]const u8 {
    const seq = catalog.sequence.shortName(name);
    if (seq.ptr != name.ptr) return qualified(d, "temp", seq);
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
    try drops(d, &list, try find(d, t.i_db, &.{root}, cascade));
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
        const key = try naming.of(a, m, .primary_key, bare, &.{tab.cols[col].name()});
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

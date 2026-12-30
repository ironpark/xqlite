//! The names PostgreSQL gives what the user does not name: constraints
//! (t_pkey, t_a_b_key, t_a_fkey, t_a_check, t_check, t_a_not_null), the
//! index without a name (t_a_lower_idx) and the sequence of a serial
//! column (t_a_seq).
//!
//! A name is of the table, the columns and the kind (makeObjectName()),
//! the longer of the first two cut until it has 63 bytes, and numbered
//! from 1 while a relation, or for a constraint also a constraint of any
//! table of the schema, has it.
//!
//! The name of a CHECK is in the CREATE TABLE text (SQLite keeps it).
//! That of a key, a foreign key or a NOT NULL is not kept if it is the
//! one its columns give: whoever shows it makes it again
//! (pgcatalog.zig, constraints.zig). One that is not, numbered or given by the user,
//! is written in the text and recorded in the catalog
//! (catalog.Key.constraint); so are all of a table that is renamed, or
//! whose column is: PostgreSQL's keep their names (keep()).

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const tree = @import("../../ir/tree.zig");
const build = @import("../../sql/build.zig");
const walker = @import("../../sql/walker.zig");
const catalog = @import("../../catalog/catalog.zig");
const dconstraint = @import("../constraint.zig");
const dialect = @import("../dialect.zig");
const Violation = dialect.Violation;
const alter = @import("alter.zig");
const ddl = @import("ddl.zig");
const pgcatalog = @import("pgcatalog.zig");
const sequences = @import("sequences.zig");

const Allocator = std.mem.Allocator;
const Oom = error{OutOfMemory};
const TK = int.TK;
const Ddl = ddl.Ddl;
const Error = alter.Error;

/// NAMEDATALEN - 1.
const max_len = @import("longname.zig").max_len;

/// PostgreSQL's makeObjectName(): `<one>_<two>_<label>`, `one` and `two`
/// cut (the longer first) for the whole to fit in a name.
pub fn objectName(a: Allocator, one: []const u8, two: ?[]const u8, label: []const u8) Oom![]const u8 {
    const avail = max_len - @min(max_len, 1 + label.len + @intFromBool(two != null));
    var n1 = one.len;
    var n2 = if (two) |z| z.len else 0;
    while (n1 + n2 > avail) {
        if (n1 > n2) n1 -= 1 else n2 -= 1;
    }
    const x = clip(one, n1);
    return if (two) |z| std.fmt.allocPrint(a, "{s}_{s}_{s}", .{ x, clip(z, n2), label }) else std.fmt.allocPrint(a, "{s}_{s}", .{ x, label });
}

const clip = @import("longname.zig").clip;

/// The columns of a key or an index in its name
/// (ChooseIndexNameAddition()).
fn addition(a: Allocator, cols: []const []const u8) Oom![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cols) |c| {
        if (out.items.len > 0) try out.append(a, '_');
        try out.appendSlice(a, c);
        if (out.items.len > max_len) break;
    }
    return out.items;
}

/// The name of a `kind` constraint on `cols` of table `table` (its name
/// in its schema), if it is not taken.
pub fn ofColumns(a: Allocator, kind: Violation.Kind, table: []const u8, cols: []const []const u8) Oom![]const u8 {
    return switch (kind) {
        .primary_key => objectName(a, table, null, "pkey"),
        .foreign_key, .referenced => objectName(a, table, try addition(a, cols), "fkey"),
        .not_null => objectName(a, table, try addition(a, cols), "not_null"),
        .check => objectName(a, table, if (cols.len == 1) cols[0] else null, "check"),
        .unique, .unique_index => objectName(a, table, try addition(a, cols), "key"),
        // (Of a view, not a constraint.)
        .view_check => unreachable,
    };
}

/// The name of the `kind` constraint on `cols` of `t`: the recorded one,
/// or PostgreSQL's.
pub fn of(a: Allocator, m: ?*const catalog.TableMeta, kind: Violation.Kind, bare: []const u8, cols: []const []const u8) Oom![]const u8 {
    return pgcatalog.recorded(m, @tagName(kind), cols) orelse ofColumns(a, kind, bare, cols);
}

/// The names of the CHECKs of `t` as pg_constraint has them, in the order
/// of SQLite's list: those without a name of their own (of a table
/// another dialect made) are named as CREATE TABLE would, and so are
/// those that share <table>_check or <table>_<column>_check, the names
/// that xqlite 0.0.6 gave to each.
pub fn checks(a: Allocator, t: *const int.Table) Oom![]const []const u8 {
    const list = t.check orelse return &.{};
    const out = try a.alloc([]const u8, list.len());
    for (list.slice(), 0..) |*x, i| {
        const name = if (x.e_name) |z| std.mem.sliceTo(z, 0) else "";
        // (A type's check has its message as its name.)
        if ((!Violation.unnamedCheck(name) and !shared(list.slice(), i, name)) or dialect.checkState(name) != null) {
            out[i] = name;
            continue;
        }
        const one = soleOf(t, x.expr);
        const cols: []const []const u8 = if (one) |c| try a.dupe([]const u8, &.{c}) else &.{};
        var n: usize = 0;
        out[i] = while (true) : (n += 1) {
            const z = try numbered(a, .check, Violation.bare(t.name), cols, n);
            for (list.slice(), 0..) |*y, k| {
                const given = if (y.e_name) |e| std.mem.sliceTo(e, 0) else "";
                // (One after it with a name to be made has none yet.)
                const other = if (k < i) out[k] else if (Violation.unnamedCheck(given) or shared(list.slice(), k, given)) "" else given;
                if (k != i and std.mem.eql(u8, other, z)) break;
            } else break z;
        };
    }
    return out;
}

/// Whether another CHECK than the `i`th of `list` has its name, which no
/// table PostgreSQL would make has.
fn shared(list: []const int.ExprListItem, i: usize, name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, "_check")) return false;
    for (list, 0..) |*y, k| {
        if (k != i) if (y.e_name) |z| if (std.mem.eql(u8, std.mem.sliceTo(z, 0), name)) return true;
    }
    return false;
}

/// The one column of `t` that `e` reads, null for none or several.
fn soleOf(t: *const int.Table, e: ?*int.Expr) ?[]const u8 {
    const Look = struct {
        w: walker.Walker,
        t: *const int.Table,
        one: ?i32 = null,
        many: bool = false,

        fn on(w: *walker.Walker, x: *int.Expr) walker.WRC {
            const l: *@This() = @fieldParentPtr("w", w);
            const c: i32 = switch (x.op) {
                TK.COLUMN => x.i_column,
                TK.ID => for (l.t.cols, 0..) |*col, i| {
                    if (std.ascii.eqlIgnoreCase(col.name(), std.mem.sliceTo(x.token(), 0))) break @intCast(i);
                } else return .Continue,
                else => return .Continue,
            };
            if (l.one) |y| {
                if (y != c) l.many = true;
            } else l.one = c;
            return .Continue;
        }
    };
    var l: Look = .{ .w = .{ .expr_callback = Look.on, .u = .{ .n = 0 } }, .t = t };
    _ = walker.walkExpr(&l.w, e);
    const c = l.one orelse return null;
    if (l.many) return null;
    const i = if (c < 0) t.i_pkey else c;
    return if (i >= 0) t.cols[@intCast(i)].name() else null;
}

fn numbered(a: Allocator, kind: Violation.Kind, table: []const u8, cols: []const []const u8, n: usize) Oom![]const u8 {
    if (n == 0) return ofColumns(a, kind, table, cols);
    const label = try std.fmt.allocPrint(a, "{s}{d}", .{ switch (kind) {
        .primary_key => "pkey",
        .foreign_key, .referenced => "fkey",
        .not_null => "not_null",
        .check => "check",
        .unique, .unique_index => "key",
        .view_check => unreachable,
    }, n });
    return switch (kind) {
        .primary_key => objectName(a, table, null, label),
        .check => objectName(a, table, if (cols.len == 1) cols[0] else null, label),
        else => objectName(a, table, try addition(a, cols), label),
    };
}

// ================================================================= new names

/// The names taken in the schema of a table that is made or altered.
pub const Namespace = struct {
    d: *Ddl,
    a: Allocator,
    /// The SQLite database, and the "s." of its names in main.
    db: []const u8,
    prefix: []const u8,
    /// The table's name in its schema.
    table: []const u8,
    /// The names the statement gives, of relations and of constraints.
    relations: std.ArrayList([]const u8) = .empty,
    constraints: std.ArrayList([]const u8) = .empty,
    /// The names of constraints the schema's tables say (givenNames()),
    /// read when first asked for.
    given: ?std.StringHashMapUnmanaged(bool) = null,

    pub fn init(d: *Ddl, db: []const u8, table: []const u8) Namespace {
        return .{ .d = d, .a = d.l.p.arena, .db = db, .prefix = sequences.prefix(table), .table = Violation.bare(table) };
    }

    /// Whether a relation of the schema is called `name`
    /// (get_relname_relid()).
    pub fn relation(n: *Namespace, name: []const u8) Error!bool {
        for (n.relations.items) |z| if (std.mem.eql(u8, z, name)) return true;
        const db = n.d.l.p.db;
        const full = try std.mem.concat(n.a, u8, &.{ n.prefix, name });
        return ddl.relationExists(db, full, n.db) or ddl.sequenceExists(db, try n.sequence(name)) or
            try n.constraintIn(name, .keys);
    }

    /// What sequence `name` of the schema is called
    /// (catalog/sequence.zig).
    pub fn sequence(n: *const Namespace, name: []const u8) error{OutOfMemory}![]const u8 {
        const temp = std.mem.eql(u8, n.db, "temp");
        return std.mem.concat(n.a, u8, &.{ if (temp) @import("../../catalog/sequence.zig").temp_prefix else n.prefix, name });
    }

    /// Whether a constraint of a table of the schema is called `name`
    /// (ConstraintNameExists()).
    pub fn constraint(n: *Namespace, name: []const u8) Error!bool {
        for (n.constraints.items) |z| if (std.mem.eql(u8, z, name)) return true;
        return n.constraintIn(name, .all);
    }

    fn constraintIn(n: *Namespace, name: []const u8, what: enum { keys, all }) Error!bool {
        const db = n.d.l.p.db;
        const i_db = build.findDbName(db, n.db) orelse return false;
        const given = n.given orelse blk: {
            var out: std.StringHashMapUnmanaged(bool) = .empty;
            var it = db.dbs.items[i_db].schema.tbl_hash.valueIterator();
            while (it.next()) |tp| if (n.has(tp.*)) try givenNames(n.a, db, tp.*, &out);
            n.given = out;
            break :blk out;
        };
        if (given.get(name)) |key| if (key or what == .all) return true;
        var it = db.dbs.items[i_db].schema.tbl_hash.valueIterator();
        while (it.next()) |tp| if (n.has(tp.*) and try madeName(n.a, db, tp.*, name, what == .keys)) return true;
        return false;
    }

    fn has(n: *const Namespace, t: *const int.Table) bool {
        return t.isOrdinary() and std.mem.eql(u8, sequences.prefix(t.name), n.prefix);
    }

    /// A name for a `kind` constraint on `cols` that nothing has, taken.
    pub fn choose(n: *Namespace, kind: Violation.Kind, cols: []const []const u8) Error![]const u8 {
        var k: usize = 0;
        while (true) : (k += 1) {
            const z = try numbered(n.a, kind, n.table, cols, k);
            const index = kind == .primary_key or kind == .unique;
            if (try n.constraint(z) or index and try n.relation(z)) continue;
            try n.constraints.append(n.a, z);
            if (index) try n.relations.append(n.a, z);
            return z;
        }
    }

    /// Take the user's name `z` of a constraint, an error if one of the
    /// table has it.
    pub fn unused(n: *Namespace, z: []const u8) Error!void {
        for (n.constraints.items) |x| if (std.mem.eql(u8, x, z)) {
            return n.d.l.failState(alter.nowhere, .of("42710"), "constraint \"{s}\" for relation \"{s}\" already exists", .{ z, n.table });
        };
        try n.constraints.append(n.a, z);
    }

    /// choose() of a relation: an index on `cols` (label "idx") or the
    /// sequence of a column ("seq").
    pub fn chooseRelation(n: *Namespace, cols: []const []const u8, label: []const u8) Error![]const u8 {
        const two = try addition(n.a, cols);
        var k: usize = 0;
        while (true) : (k += 1) {
            const l = if (k == 0) label else try std.fmt.allocPrint(n.a, "{s}{d}", .{ label, k });
            const z = try objectName(n.a, n.table, two, l);
            if (try n.relation(z)) continue;
            try n.relations.append(n.a, z);
            return z;
        }
    }
};

/// The names of the constraints of `t` that its text or the catalog say,
/// in `out`: whether it is that of a key, which has an index.
fn givenNames(a: Allocator, db: *int.Sqlite3, t: *int.Table, out: *std.StringHashMapUnmanaged(bool)) Oom!void {
    if (t.check) |list| for (list.slice()) |*x| {
        if (x.e_name) |z| try out.put(a, std.mem.sliceTo(z, 0), false);
    };
    var fk = t.u.tab.fkey;
    while (fk) |k| : (fk = k.next_from) if (k.name) |z| try out.put(a, z, false);
    const m = (catalog.metaOf(db, t) catch null) orelse return;
    for (m.entries) |e| {
        if (e.col.len > 0 or !std.mem.startsWith(u8, e.key, catalog.Key.constraint ++ ":")) continue;
        const kind = e.key[catalog.Key.constraint.len + 1 ..];
        try out.put(a, try a.dupe(u8, e.value), std.mem.startsWith(u8, kind, "unique:") or std.mem.startsWith(u8, kind, "primary_key:"));
    }
}

/// Whether the index of a key of a table is called `full`, a SQLite name
/// in database `db_name`: in PostgreSQL that is a relation.
pub fn isKey(p: *int.Parse, db_name: []const u8, full: []const u8) Oom!bool {
    return try keyTable(p, db_name, full) != null;
}

/// The table of that key.
pub fn keyTable(p: *int.Parse, db_name: []const u8, full: []const u8) Oom!?*int.Table {
    const a = p.arena;
    const i_db = build.findDbName(p.db, db_name) orelse return null;
    const prefix = sequences.prefix(full);
    const name = Violation.bare(full);
    var it = p.db.dbs.items[i_db].schema.tbl_hash.valueIterator();
    while (it.next()) |tp| {
        const t = tp.*;
        if (!t.isOrdinary() or !std.mem.eql(u8, sequences.prefix(t.name), prefix)) continue;
        var given: std.StringHashMapUnmanaged(bool) = .empty;
        try givenNames(a, p.db, t, &given);
        if (given.get(name) orelse false) return t;
        if (try madeName(a, p.db, t, name, true)) return t;
    }
    return null;
}

/// Whether a constraint of `t` is called `name`.
pub fn tableHas(a: Allocator, db: *int.Sqlite3, t: *int.Table, name: []const u8) Oom!bool {
    var given: std.StringHashMapUnmanaged(bool) = .empty;
    try givenNames(a, db, t, &given);
    return given.contains(name) or try madeName(a, db, t, name, false);
}

/// Whether `name` is that of a constraint of `t` whose name is made of its
/// columns; `only_keys`: of a key.
fn madeName(a: Allocator, db: *int.Sqlite3, t: *int.Table, name: []const u8, only_keys: bool) Oom!bool {
    const bare = Violation.bare(t.name);
    // Such a name starts with the table's, cut to no less than this.
    if (!std.mem.startsWith(u8, name, clip(bare, @min(bare.len, 20)))) return false;
    if (try pgcatalog.keyConstraint(a, db, t, bare, name) != null) return true;
    if (only_keys) return false;
    var fk = t.u.tab.fkey;
    while (fk) |k| : (fk = k.next_from) if (std.mem.eql(u8, try ofForeignKey(a, db, k), name)) return true;
    const m = catalog.metaOf(db, t) catch null;
    for (t.cols) |*c| {
        if (c.not_null == .None and !c.col_flags.PRIMKEY) continue;
        if (std.mem.eql(u8, try of(a, m, .not_null, bare, &.{c.name()}), name)) return true;
    }
    return false;
}

/// The name of foreign key `fk`: the one in the CREATE TABLE text, the
/// one recorded (of a table made before v0.0.7), or PostgreSQL's.
pub fn ofForeignKey(a: Allocator, db: *int.Sqlite3, fk: *const int.FKey) Oom![]const u8 {
    if (fk.name) |z| return a.dupe(u8, z);
    const cols = try a.alloc([]const u8, fk.cols.len);
    for (fk.cols, cols) |c, *n| n.* = fk.from.cols[@intCast(c.i_from)].name();
    return if (dconstraint.foreignKeyName(db, fk, cols)) |z| a.dupe(u8, z) else ofColumns(a, .foreign_key, Violation.bare(fk.from.name), cols);
}

/// The names of the columns `names`.
pub fn texts(a: Allocator, names: []const tree.Name) Oom![]const []const u8 {
    const out = try a.alloc([]const u8, names.len);
    for (out, names) |*z, n| z.* = n.text;
    return out;
}

/// The columns `e` (of the definition of one table) reads that name its
/// CHECK: the one it reads, none for no column or several.
pub fn checkColumns(a: Allocator, e: *const tree.Expr) Oom![]const []const u8 {
    var one: ?[]const u8 = null;
    var many = false;
    soleColumn(e, &one, &many);
    return if (one != null and !many) try a.dupe([]const u8, &.{one.?}) else &.{};
}

fn soleColumn(e: *const tree.Expr, one: *?[]const u8, many: *bool) void {
    if (e.kind == .column) {
        const names = e.kind.column;
        const c = names[names.len - 1].text;
        if (one.*) |x| {
            if (!std.mem.eql(u8, x, c)) many.* = true;
        } else one.* = c;
        return;
    }
    var it = @import("jtype.zig").Children.of(e);
    while (it.next()) |x| soleColumn(x, one, many);
}

/// A constraint of CREATE TABLE where it is written: of a column, or of
/// the table.
pub const Site = union(enum) { column: struct { *tree.ColumnDef, *tree.ColConstraint }, table: *tree.TableConstraint };

/// The constraints of `ct`, the elements in the order written.
pub fn sites(a: Allocator, ct: *tree.CreateTable) Oom![]const Site {
    var out: std.ArrayList(Site) = .empty;
    var k: usize = 0;
    for (ct.columns) |*c| {
        while (k < ct.constraints.len and ct.constraints[k].pos < c.name.pos) : (k += 1) try out.append(a, .{ .table = &ct.constraints[k] });
        for (c.constraints) |*cc| try out.append(a, .{ .column = .{ c, cc } });
    }
    for (ct.constraints[k..]) |*tc| try out.append(a, .{ .table = tc });
    return out.items;
}

/// Name the constraints and the sequences of CREATE TABLE `ct`, in
/// PostgreSQL's order: the sequences, the CHECKs, the NOT NULLs, the
/// keys (the primary key first), the foreign keys; one of the user's that
/// is taken is an error. Of several keys on the same columns one is left
/// (transformIndexConstraints()).
pub fn create(d: *Ddl, ct: *tree.CreateTable, db: []const u8) Error!void {
    const l = &d.l;
    const a = l.p.arena;
    var n: Namespace = .init(d, db, ct.name.name.text);
    for (ct.columns) |c| for (c.constraints) |*cc| if (cc.kind == .identity) {
        // SEQUENCE NAME (its schema is the table's or the one written).
        if (cc.kind.identity.named != .no) {
            const z = cc.kind.identity.sequence;
            const bare = if (std.mem.startsWith(u8, z, n.prefix)) z[n.prefix.len..] else z;
            if (try n.relation(bare)) return l.failState(alter.nowhere, .of("42P07"), "relation \"{s}\" already exists", .{bare});
            try n.relations.append(a, bare);
            if (std.mem.eql(u8, n.db, "temp")) cc.kind.identity.sequence = try n.sequence(bare);
            continue;
        }
        cc.kind.identity.sequence = try n.sequence(try n.chooseRelation(&.{c.name.text}, "seq"));
    };
    try n.relations.append(a, n.table);
    var list = try sites(a, ct);
    for (list) |s| {
        const name: *?[]const u8, const e = switch (s) {
            .column => |x| .{ &x[1].name, if (x[1].kind == .check) x[1].kind.check else continue },
            .table => |tc| .{ &tc.name, if (tc.kind == .check) tc.kind.check else continue },
        };
        if (name.*) |z| {
            if (dialect.checkState(z) != null) continue;
            for (n.constraints.items) |x| if (std.mem.eql(u8, x, z)) {
                return l.failState(alter.nowhere, .of("42710"), "check constraint \"{s}\" already exists", .{z});
            };
            try n.constraints.append(a, z);
        } else name.* = try n.choose(.check, try checkColumns(a, e));
    }
    for (ct.columns) |c| {
        // (Of a primary key's columns too.)
        var given: ?*?[]const u8 = null;
        var needed = false;
        for (c.constraints) |*cc| switch (cc.kind) {
            .not_null => {
                needed = true;
                if (given == null or given.?.* == null) given = &cc.name;
            },
            .primary_key, .identity => needed = true,
            else => {},
        };
        for (ct.constraints) |tc| if (tc.kind == .primary_key) for (tc.kind.primary_key) |x| {
            needed = needed or std.mem.eql(u8, x.text, c.name.text);
        };
        if (!needed) continue;
        if (given) |z| if (z.*) |x| {
            try n.unused(x);
            continue;
        };
        const cols: []const []const u8 = &.{c.name.text};
        const z = try n.choose(.not_null, cols);
        if (std.mem.eql(u8, z, try ofColumns(a, .not_null, n.table, cols))) continue;
        if (given) |g| g.* = z else try ddlRecord(d, db, ct.name.name.text, .not_null, cols, z);
    }
    try keys(&n, ct, &list);
    for (list) |s| {
        const name: *?[]const u8, const cols = switch (s) {
            .column => |x| .{ &x[1].name, if (x[1].kind == .references) @as([]const []const u8, try a.dupe([]const u8, &.{x[0].name.text})) else continue },
            .table => |tc| .{ &tc.name, if (tc.kind == .foreign_key) try texts(a, tc.kind.foreign_key.cols) else continue },
        };
        if (name.*) |z| {
            try n.unused(z);
            continue;
        }
        const z = try n.choose(.foreign_key, cols);
        if (!std.mem.eql(u8, z, try ofColumns(a, .foreign_key, n.table, cols))) name.* = z;
    }
}

/// Name the constraints of column `def`, to be added to `tab`.
pub fn addColumn(d: *Ddl, tab: *int.Table, def: *tree.ColumnDef) Error!void {
    const a = d.l.p.arena;
    var n: Namespace = .init(d, catalog.schemaName(d.l.p.db, tab), tab.name);
    const cols: []const []const u8 = &.{def.name.text};
    for ([_]bool{ true, false }) |checks_first| for (def.constraints) |*cc| {
        if ((cc.kind == .check) != checks_first) continue;
        const kind: Violation.Kind = switch (cc.kind) {
            .check => .check,
            .not_null => .not_null,
            .references => .foreign_key,
            else => continue,
        };
        if (cc.name) |z| {
            if (dialect.checkState(z) != null) continue;
            if (try tableHas(a, d.l.p.db, tab, z)) return d.l.failState(alter.nowhere, .of("42710"), "constraint \"{s}\" for relation \"{s}\" already exists", .{ z, n.table });
            try n.unused(z);
            continue;
        }
        const of_cols = if (kind == .check) try checkColumns(a, cc.kind.check) else cols;
        const z = try n.choose(kind, of_cols);
        if (kind == .check or !std.mem.eql(u8, z, try ofColumns(a, kind, n.table, of_cols))) cc.name = z;
    };
}

/// ALTER TABLE ... RENAME: record the names of the keys, the foreign keys
/// and the NOT NULLs of `tab` that are made of its name or its columns',
/// which PostgreSQL's constraints keep. `renamed` is a column to be
/// called `to`, null for the table.
pub fn keep(d: *Ddl, tab: *int.Table, renamed: ?[]const u8, to: []const u8) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const db = catalog.schemaName(p.db, tab);
    const bare = Violation.bare(tab.name);
    const m = catalog.metaOf(p.db, tab) catch null;
    const table = if (renamed == null) to else tab.name;
    const Put = struct {
        fn one(x: *Ddl, schema: []const u8, t: []const u8, old: ?[]const u8, new: []const u8, kind: Violation.Kind, cols: []const []const u8, name: []const u8) Error!void {
            const arena = x.l.p.arena;
            const now = try arena.dupe([]const u8, cols);
            var hit = old == null;
            if (old) |o| for (now) |*c| if (std.ascii.eqlIgnoreCase(c.*, o)) {
                c.* = new;
                hit = true;
            };
            if (!hit) return;
            catalog.codeSet(x.l.p, schema, t, "", try dconstraint.key(arena, kind, now), name);
        }
    };
    if (tab.hasRowid() and tab.i_pkey >= 0) {
        const cols: []const []const u8 = &.{tab.cols[@intCast(tab.i_pkey)].name()};
        if (pgcatalog.recorded(m, "primary_key", cols) == null) try Put.one(d, db, table, renamed, to, .primary_key, cols, try ofColumns(a, .primary_key, bare, cols));
    }
    var ix = tab.index;
    while (ix) |x| : (ix = x.next) {
        if (x.idx_type != .primarykey and x.idx_type != .unique) continue;
        const kind: Violation.Kind = if (x.idx_type == .primarykey) .primary_key else .unique;
        var cols: std.ArrayList([]const u8) = .empty;
        for (x.ai_column[0..x.n_key_col]) |c| if (c >= 0) try cols.append(a, tab.cols[@intCast(c)].name());
        if (pgcatalog.recorded(m, @tagName(kind), cols.items) == null) try Put.one(d, db, table, renamed, to, kind, cols.items, try ofColumns(a, kind, bare, cols.items));
    }
    var fk = tab.u.tab.fkey;
    while (fk) |k| : (fk = k.next_from) {
        if (k.name != null) continue;
        const cols = try a.alloc([]const u8, k.cols.len);
        for (k.cols, cols) |c, *z| z.* = tab.cols[@intCast(c.i_from)].name();
        if (pgcatalog.recorded(m, "foreign_key", cols) == null) try Put.one(d, db, table, renamed, to, .foreign_key, cols, try ofForeignKey(a, p.db, k));
    }
    for (tab.cols) |*c| {
        if (c.not_null == .None and !c.col_flags.PRIMKEY) continue;
        const cols: []const []const u8 = &.{c.name()};
        if (pgcatalog.recorded(m, "not_null", cols) == null) try Put.one(d, db, table, renamed, to, .not_null, cols, try ofColumns(a, .not_null, bare, cols));
    }
}

/// The catalog's record of a name, for what has no place in the tree.
fn ddlRecord(d: *Ddl, db: []const u8, table: []const u8, kind: Violation.Kind, cols: []const []const u8, name: []const u8) Error!void {
    try d.records.append(d.l.p.arena, .{ .db = db, .table = table, .key = try dconstraint.key(d.l.p.arena, kind, cols), .name = name });
}

/// The names of the PRIMARY KEY and the UNIQUEs of `ct`.
fn keys(n: *Namespace, ct: *tree.CreateTable, list: *[]const Site) Error!void {
    const a = n.a;
    const Key = struct { site: Site, name: *?[]const u8, cols: []const []const u8, primary: bool };
    var all: std.ArrayList(Key) = .empty;
    for ([_]bool{ true, false }) |primary| for (list.*) |s| switch (s) {
        .column => |x| if (if (primary) x[1].kind == .primary_key else x[1].kind == .unique) {
            try all.append(a, .{ .site = s, .name = &x[1].name, .cols = try a.dupe([]const u8, &.{x[0].name.text}), .primary = primary });
        },
        .table => |tc| if (if (primary) tc.kind == .primary_key else tc.kind == .unique) {
            try all.append(a, .{ .site = s, .name = &tc.name, .cols = try texts(a, if (primary) tc.kind.primary_key else tc.kind.unique), .primary = primary });
        },
    };
    var gone: std.ArrayList(Site) = .empty;
    var kept: std.ArrayList(Key) = .empty;
    outer: for (all.items) |k| {
        for (kept.items) |x| if (sameColumns(x.cols, k.cols)) {
            if (x.name.* == null) x.name.* = k.name.*;
            try gone.append(a, k.site);
            continue :outer;
        };
        try kept.append(a, k);
    }
    for (kept.items) |k| {
        if (k.name.*) |z| {
            if (try n.relation(z)) return n.d.l.failState(alter.nowhere, .of("42P07"), "relation \"{s}\" already exists", .{z});
            try n.unused(z);
            try n.relations.append(a, z);
            continue;
        }
        const kind: Violation.Kind = if (k.primary) .primary_key else .unique;
        const z = try n.choose(kind, k.cols);
        if (!std.mem.eql(u8, z, try ofColumns(a, kind, n.table, k.cols))) k.name.* = z;
    }
    if (gone.items.len == 0) return;
    // Without the keys another has the columns of.
    for (ct.columns) |*c| {
        var rest: std.ArrayList(tree.ColConstraint) = .empty;
        for (c.constraints) |*cc| {
            for (gone.items) |g| {
                if (g == .column and g.column[1] == cc) break;
            } else try rest.append(a, cc.*);
        }
        if (rest.items.len < c.constraints.len) c.constraints = rest.items;
    }
    var rest: std.ArrayList(tree.TableConstraint) = .empty;
    for (ct.constraints) |*tc| {
        for (gone.items) |g| {
            if (g == .table and g.table == tc) break;
        } else try rest.append(a, tc.*);
    }
    ct.constraints = rest.items;
    list.* = try sites(a, ct);
}

fn sameColumns(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

test objectName {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eq = std.testing.expectEqualStrings;
    try eq("t_a_check", try ofColumns(a, .check, "t", &.{"a"}));
    try eq("t_check", try ofColumns(a, .check, "t", &.{ "a", "b" }));
    const t = "this_is_a_very_long_table_name_for_a_test_of_names";
    const c = "this_is_a_long_column_name_one";
    try eq("this_is_a_very_long_table_nam_this_is_a_long_column_name_on_key", try ofColumns(a, .unique, t, &.{ c, "this_is_a_long_column_name_two" }));
    try eq("this_is_a_very_long_table_na_this_is_a_long_column_name_o_check", try ofColumns(a, .check, t, &.{c}));
    // A character is not cut in two.
    const wide: [40][2]u8 = @splat("\u{e9}".*);
    const name = try ofColumns(a, .primary_key, @ptrCast(&wide), &.{});
    try std.testing.expectEqual(58 + "_pkey".len, name.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(name));
}

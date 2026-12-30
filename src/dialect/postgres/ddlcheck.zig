//! What PostgreSQL refuses in the definition of a table, an index or a
//! view and SQLite takes (or finds only when a row is written): the
//! columns of a key, the expressions of a CHECK, a DEFAULT, a generated
//! column and an index (what they may hold, the columns they name, their
//! type), what a foreign key refers to and its types, the columns of a
//! view. ddl.zig and alter.zig ask before they write anything.
//!
//! The types and the names of an expression are those of the core: it is
//! resolved as a query over the table in a Parse of its own
//! (ddltype.resolveApart()). A type the core does not know is taken as
//! right, and so is any other error of that Parse than a missing name:
//! the statement itself finds it.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const tree = @import("../../ir/tree.zig");
const lower = @import("../../ir/lower.zig");
const desugar = @import("../../ir/desugar.zig");
const build = @import("../../sql/build.zig");
const callback = @import("../../sql/callback.zig");
const typing = @import("../../sql/typing.zig");
const ctypes = @import("../../sql/types.zig");
const catalog = @import("../../catalog/catalog.zig");
const alter = @import("alter.zig");
const ddl = @import("ddl.zig");
const ddltype = @import("ddltype.zig");
const naming = @import("names.zig");
const Violation = @import("../dialect.zig").Violation;

const Allocator = std.mem.Allocator;
const Oom = error{OutOfMemory};
const Ddl = ddl.Ddl;
pub const Error = alter.Error;
const Expr = tree.Expr;
const eql = std.mem.eql;
const nowhere = alter.nowhere;

// ================================================================== types

/// A type as PostgreSQL names it, without its modifiers.
const Decl = struct {
    name: []const u8,
    logical: ctypes.Logical,

    fn of(spelling: []const u8) Decl {
        return .{ .name = spelling, .logical = ctypes.parse(.postgres, spelling).logical };
    }

    /// Of an Expr's type; null for one not known.
    fn ofId(a: Allocator, db: *const int.Sqlite3, id: typing.TypeId) Oom!?Decl {
        const z = typing.spelling(db, id) orelse return null;
        const logical = typing.typeOf(db, id).logical;
        if (logical == .unknown) return null;
        return .{ .name = try bare(a, z), .logical = logical };
    }

    /// `numeric(5,2)` as `numeric`, `character(3)[]` as `character[]`.
    fn bare(a: Allocator, z: []const u8) Oom![]const u8 {
        const i = std.mem.indexOfScalar(u8, z, '(') orelse return z;
        const j = std.mem.indexOfScalarPos(u8, z, i, ')') orelse return z;
        return std.mem.concat(a, u8, &.{ z[0..i], z[j + 1 ..] });
    }

    /// Whether what the type may become is known: not that of an enum and
    /// others kept as text.
    fn known(d: Decl) bool {
        return d.logical != .unknown and d.logical != .array and (d.logical != .text or eql(u8, d.name, "text"));
    }

    fn isInt(d: Decl) bool {
        return typing.intWidth(d.logical) != null;
    }

    fn isDate(d: Decl) bool {
        return switch (d.logical) {
            .date, .timestamp, .timestamp_tz => true,
            else => false,
        };
    }
};

/// The declared type of column `name` of `tab`, null if not known.
fn declOf(d: *Ddl, tab: *int.Table, name: []const u8) Oom!?Decl {
    const m = (catalog.metaOf(d.l.p.db, tab) catch null) orelse return null;
    const c = m.column(name) orelse return null;
    return .of(try Decl.bare(d.l.p.arena, c.decl_type orelse return null));
}

fn declIn(a: Allocator, cols: []const tree.ColumnDef, name: []const u8) Oom!?Decl {
    for (cols) |c| if (eql(u8, c.name.text, name)) return .of(try Decl.bare(a, c.decl_type orelse return null));
    return null;
}

/// Whether a value of `from` is stored in a column of `to` without a cast
/// written (pg_cast's implicit and assignment casts).
fn assignable(from: Decl, to: Decl) bool {
    // (The bytes of a numeric or a uuid are those of the value stored.)
    if (from.logical == .bytes) return true;
    // An array becomes only text or another array.
    if (from.logical == .array and to.known()) return typing.isString(to.logical);
    if (to.logical == .array and from.known()) return false;
    if (!from.known() or !to.known() or from.logical == to.logical) return true;
    if (typing.isString(to.logical)) return true;
    if (typing.isNumber(from.logical) and typing.isNumber(to.logical)) return true;
    return switch (from.logical) {
        .date => to.isDate(),
        .timestamp, .timestamp_tz => to.isDate() or to.logical == .time or to.logical == .time_tz,
        .time => to.logical == .time_tz or to.logical == .interval,
        .time_tz, .interval => to.logical == .time,
        .json, .jsonb => to.logical == .json or to.logical == .jsonb,
        else => false,
    };
}

/// Whether a foreign key of a column of type `fk` can refer to one of
/// type `pk`: an = of the key's index takes both, or `fk` becomes `pk`
/// by itself (ATAddForeignKeyConstraint()).
fn comparable(fk: Decl, pk: Decl) bool {
    if (eql(u8, fk.name, pk.name) or !fk.known() or !pk.known()) return true;
    if (fk.isInt() and pk.isInt()) return true;
    if (typing.isString(fk.logical) and typing.isString(pk.logical)) return true;
    if (fk.isDate() and pk.isDate()) return true;
    if (typing.isFloat(pk.logical)) return typing.isNumber(fk.logical);
    return pk.logical == .numeric and fk.isInt();
}

// ============================================================ expressions

/// Where an expression is written.
const Site = enum {
    check,
    default,
    generated,
    index,
    predicate,
    using,

    /// "... are not allowed in <several>", "cannot use subquery in <one>".
    fn several(s: Site) []const u8 {
        return switch (s) {
            .check => "check constraints",
            .default => "DEFAULT expressions",
            .generated => "column generation expressions",
            .index => "index expressions",
            .predicate => "index predicates",
            .using => "transform expressions",
        };
    }

    fn one(s: Site) []const u8 {
        const z = s.several();
        return z[0 .. z.len - 1];
    }
};

/// Fail on what no expression of `site` may hold.
fn plain(d: *Ddl, e: *const Expr, site: Site) Error!void {
    switch (e.kind) {
        .func => |f| {
            if (f.over != null) return d.l.failState(e.pos, .of("42P20"), "window functions are not allowed in {s}", .{site.several()});
            if (desugar.Desugar.aggregateCall(d.l.p, f)) return d.l.failState(e.pos, .of("42803"), "aggregate functions are not allowed in {s}", .{site.several()});
        },
        .subquery, .exists, .in_select => return d.l.failState(e.pos, .of("0A000"), "cannot use subquery in {s}", .{site.one()}),
        .column => if (site == .default) return d.l.failState(e.pos, .of("0A000"), "cannot use column reference in DEFAULT expression", .{}),
        else => {},
    }
    var it = tree.Children.of(e);
    while (it.next()) |x| try plain(d, x, site);
}

/// Whether `e` calls a function whose value is not only of its arguments
/// (PostgreSQL's STABLE or VOLATILE).
fn mutable(d: *Ddl, e: *const Expr) bool {
    if (e.kind == .func) {
        const f = e.kind.func;
        const p = d.l.p;
        const name = lower.functionName(p, f.name.text, f.dialect, false) catch return false;
        if (callback.findFunction(p.db, name, @intCast(f.args.len), p.db.enc, false)) |def| {
            if (!def.func_flags.CONSTANT) return true;
            // SQLite's date functions are of 'now' (as now() is one).
            if (def.func_flags.SLOCHNG) for (f.args) |x| if (x.kind == .string and std.ascii.eqlIgnoreCase(x.kind.string, "now")) return true;
        }
    }
    // A cast that reads the session's time zone (dttz.zig).
    if (e.kind == .cast and e.kind.cast.mode == .func) {
        const p = d.l.p;
        if (callback.findFunction(p.db, e.kind.cast.mode.func, 1, p.db.enc, false)) |def| if (!def.func_flags.CONSTANT) return true;
    }
    var it = tree.Children.of(e);
    while (it.next()) |x| if (mutable(d, x)) return true;
    return false;
}

/// What the core makes of a query.
const Resolved = struct {
    a: Allocator,
    o: lower.Origins = .{},
    /// Its first error, and where.
    err: ?[]const u8 = null,
    pos: u32 = nowhere,
    names: []const ?[]const u8 = &.{},
    types: []const ?Decl = &.{},

    fn take(r: *Resolved, q: *int.Parse) ddltype.Error!void {
        const db = q.db;
        if (q.n_err > 0) {
            r.err = try r.a.dupe(u8, q.err_msg orelse "");
            if (db.err_byte_offset >= 0) r.pos = @intCast(db.err_byte_offset);
            return;
        }
        var s = r.o.top orelse return;
        const last = s;
        while (s.prior) |x| s = x;
        const list = s.e_list orelse return;
        const names = try r.a.alloc(?[]const u8, list.len());
        const decls = try r.a.alloc(?Decl, list.len());
        for (list.slice(), names, decls, 0..) |*x, *n, *t, i| {
            n.* = if (x.e_name != null and x.fg.e_ename == .name) try r.a.dupe(u8, x.e_name.?) else if (columnOf(x.expr)) |z| try r.a.dupe(u8, z) else null;
            t.* = try .ofId(r.a, db, try typing.columnOf(q, last, i));
        }
        r.names = names;
        r.types = decls;
    }

    fn columnOf(e_: ?*int.Expr) ?[]const u8 {
        const e = e_ orelse return null;
        if (e.op != int.TK.COLUMN) return null;
        const t = e.y.tab orelse return null;
        const i = if (e.i_column < 0) t.i_pkey else e.i_column;
        return if (i >= 0) t.cols[@intCast(i)].name() else null;
    }
};

fn resolve(d: *Ddl, s: *tree.Select) Error!Resolved {
    const p = d.l.p;
    var r: Resolved = .{ .a = p.arena };
    const at = p.db.err_byte_offset;
    defer p.db.err_byte_offset = at;
    ddltype.resolveApart(p, d.l.src, s, &r.o, &r, Resolved.take) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
    return r;
}

/// Fail with the error of `r` if a name is missing (`tables`: that of a
/// table too). `own` is the one table a name can be qualified with.
fn missing(d: *Ddl, r: Resolved, own: ?[]const u8) Error!void {
    const m = r.err orelse return;
    const no_column = "no such column: ";
    if (std.mem.startsWith(u8, m, no_column)) {
        const z = m[no_column.len..];
        if (own) |t| if (std.mem.indexOfScalar(u8, z, '.')) |i| {
            if (!std.ascii.eqlIgnoreCase(z[0..i], t)) return d.l.failState(r.pos, .of("42P01"), "missing FROM-clause entry for table \"{s}\"", .{z[0..i]});
            return d.l.failState(r.pos, .of("42703"), "column {s} does not exist", .{z});
        };
        return d.l.failState(r.pos, .of("42703"), "column \"{s}\" does not exist", .{z});
    }
    if (own != null) return;
    const no_table = "no such table: ";
    if (std.mem.startsWith(u8, m, no_table)) {
        const name = m[no_table.len..];
        const z = if (std.mem.startsWith(u8, name, "main.")) name["main.".len..] else name;
        return d.l.failState(r.pos, .of("42P01"), "relation \"{s}\" does not exist", .{z});
    }
    const ambiguous = "ambiguous column name: ";
    if (std.mem.startsWith(u8, m, ambiguous)) return d.l.failState(r.pos, .of("42702"), "column reference \"{s}\" is ambiguous", .{m[ambiguous.len..]});
}

/// The type of `e` over the columns of `from`, whose table is `own`;
/// null if not known.
fn typeOf(d: *Ddl, e: *Expr, from: []tree.FromItem, own: []const u8) Error!?Decl {
    const a = d.l.p.arena;
    const s = ddltype.selectOf(a, ddltype.resultCols(a, &.{e}) catch return error.OutOfMemory, from) catch return error.OutOfMemory;
    const r = try resolve(d, s);
    try missing(d, r, Violation.bare(own));
    return if (r.types.len == 1) r.types[0] else null;
}

fn boolean(d: *Ddl, e: *Expr, t: ?Decl, what: []const u8) Error!void {
    const x = t orelse return;
    if (x.logical != .boolean) return d.l.failState(e.pos, .of("42804"), "argument of {s} must be type boolean, not type {s}", .{ what, x.name });
}

fn fromTable(a: Allocator, schema: []const u8, name: []const u8) Oom![]tree.FromItem {
    const from = try a.alloc(tree.FromItem, 1);
    from[0] = .{ .source = .{ .table = .{ .schema = .{ .text = schema }, .name = .{ .text = name } } } };
    return from;
}

/// The CHECK `e` of ADD CONSTRAINT.
pub fn check(d: *Ddl, t: alter.Target, e: *Expr) Error!void {
    try plain(d, e, .check);
    try boolean(d, e, try typeOf(d, e, try fromTable(d.l.p.arena, t.schema, t.tab.name), t.tab.name), "CHECK");
}

/// DEFAULT `e` of column `name` of type `to`.
fn default(d: *Ddl, e: *Expr, name: []const u8, to: ?Decl) Error!void {
    try plain(d, e, .default);
    if (e.kind == .string or e.kind == .null) return;
    try stored(d, e, try typeOf(d, e, &.{}, ""), name, to);
}

fn stored(d: *Ddl, e: *const Expr, from: ?Decl, name: []const u8, to: ?Decl) Error!void {
    const f = from orelse return;
    const t = to orelse return;
    if (assignable(f, t)) return;
    return d.l.failFields(e.pos, .of("42804"), .{
        .message = try std.fmt.allocPrint(d.l.p.arena, "column \"{s}\" is of type {s} but default expression is of type {s}", .{ name, t.name, f.name }),
        .hint = "You will need to rewrite or cast the expression.",
    });
}

/// The DEFAULT `e` of ADD COLUMN `def`.
pub fn addDefault(d: *Ddl, def: tree.ColumnDef, e: *Expr) Error!void {
    return default(d, e, def.name.text, if (def.decl_type) |z| .of(try Decl.bare(d.l.p.arena, z)) else null);
}

/// The DEFAULT of ALTER COLUMN `name`.
pub fn setDefault(d: *Ddl, tab: *int.Table, name: []const u8, e: *Expr) Error!void {
    return default(d, e, name, try declOf(d, tab, name));
}

/// The new type of ALTER COLUMN TYPE of column `col`: what USING says, or
/// without it the cast of its values, and the foreign keys the column is
/// of.
pub fn setType(d: *Ddl, t: alter.Target, col: usize, def: tree.ColumnDef, using: ?*Expr) Error!void {
    const a = d.l.p.arena;
    const name = t.tab.cols[col].name();
    const to: Decl = .of(try Decl.bare(a, def.decl_type orelse return));
    if (using) |e| {
        try plain(d, e, .using);
        _ = try typeOf(d, e, try fromTable(a, t.schema, t.tab.name), t.tab.name);
    } else if (try declOf(d, t.tab, name)) |from| if (!assignable(from, to) or (eql(u8, from.name, "bytea") and to.known() and to.logical != .bytes and !typing.isString(to.logical))) {
        const generated = t.tab.cols[col].col_flags.intersects(int.COLFLAG.GENERATED);
        return d.l.failFields(nowhere, .of("42804"), .{
            .message = try std.fmt.allocPrint(a, "{s} \"{s}\" cannot be cast automatically to type {s}", .{ if (generated) "generation expression for column" else "column", name, to.name }),
            .hint = if (generated) null else try std.fmt.allocPrint(a, "You might need to specify \"USING {s}::{s}\".", .{ try @import("pgcatalog.zig").quoteIdent(a, name), def.decl_type.? }),
        });
    };
}

/// Fail if default `e` of column `name` cannot be assigned to the type the
/// column gets, `to` (a DEFAULT is converted without USING); whether it is
/// of that type already.
pub fn convertible(d: *Ddl, name: []const u8, e: *Expr, to: []const u8) Error!bool {
    const t: Decl = .of(try Decl.bare(d.l.p.arena, to));
    const f = try typeOf(d, e, &.{}, "") orelse return false;
    if (!assignable(f, t)) return d.l.failState(nowhere, .of("42804"), "default for column \"{s}\" cannot be cast automatically to type {s}", .{ name, t.name });
    return std.mem.eql(u8, f.name, t.name);
}

/// The foreign keys of column `col` of `t` and those that refer to it,
/// once it is of type `def`.
pub fn keyTypes(d: *Ddl, t: alter.Target, col: usize, def: tree.ColumnDef) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const to: Decl = .of(try Decl.bare(a, def.decl_type orelse return));
    var it = p.db.dbs.items[t.i_db].schema.tbl_hash.valueIterator();
    while (it.next()) |tp| {
        const child = tp.*;
        if (!child.isOrdinary()) continue;
        var fk = child.u.tab.fkey;
        while (fk) |k| : (fk = k.next_from) {
            const parent = build.findTable(p.db, k.to, t.schema) orelse continue;
            if (child != t.tab and parent != t.tab) continue;
            const refs = try @import("depend.zig").parentColumns(a, parent, k);
            if (refs.len != k.cols.len) continue;
            for (k.cols, refs) |c, r| {
                const i: usize = @intCast(c.i_from);
                const of_child = child == t.tab and i == col;
                const of_parent = parent == t.tab and r == col;
                if (!of_child and !of_parent) continue;
                const x = child.cols[i].name();
                const y = parent.cols[r].name();
                const f = if (of_child) to else try declOf(d, child, x) orelse continue;
                const g = if (of_parent) to else try declOf(d, parent, y) orelse continue;
                if (!comparable(f, g)) return incompatible(d, try naming.ofForeignKey(a, p.db, k), x, y, f, g);
            }
        }
    }
}

fn incompatible(d: *Ddl, name: []const u8, x: []const u8, y: []const u8, f: Decl, g: Decl) Error {
    const a = d.l.p.arena;
    return d.l.failFields(nowhere, .of("42804"), .{
        .message = try std.fmt.allocPrint(a, "foreign key constraint \"{s}\" cannot be implemented", .{name}),
        .detail = try std.fmt.allocPrint(a, "Key columns \"{s}\" of the referencing table and \"{s}\" of the referenced table are of incompatible types: {s} and {s}.", .{ x, y, f.name, g.name }),
    });
}

// ================================================================== tables

/// CREATE TABLE `ct`: its keys, then its DEFAULTs and generated columns,
/// then its CHECKs.
pub fn table(d: *Ddl, ct: *tree.CreateTable) Error!void {
    const a = d.l.p.arena;
    const name = Violation.bare(ct.name.name.text);
    const list = try naming.sites(a, ct);
    var primary = false;
    for (list) |s| {
        const pos: u32, const pk, const cols: []const tree.Name = switch (s) {
            .column => |x| .{ x[0].name.pos, x[1].kind == .primary_key, &.{} },
            .table => |tc| switch (tc.kind) {
                .primary_key => |c| .{ tc.pos, true, c },
                .unique => |c| .{ tc.pos, false, c },
                else => continue,
            },
        };
        if (pk and primary) return d.l.failState(pos, .of("42P16"), "multiple primary keys for table \"{s}\" are not allowed", .{name});
        primary = primary or pk;
        for (cols, 0..) |c, i| {
            for (ct.columns) |x| {
                if (eql(u8, x.name.text, c.text)) break;
            } else return d.l.failState(pos, .of("42703"), "column \"{s}\" named in key does not exist", .{c.text});
            for (cols[0..i]) |x| if (eql(u8, x.text, c.text)) return d.l.failState(pos, .of("42701"), "column \"{s}\" appears twice in {s} constraint", .{ c.text, if (pk) "primary key" else "unique" });
        }
    }
    const from = ddltype.columnsOf(a, ct) catch return error.OutOfMemory;
    for (ct.columns) |c| for (c.constraints) |cc| {
        const to: ?Decl = if (c.decl_type) |z| .of(try Decl.bare(a, z)) else null;
        switch (cc.kind) {
            .default => |e| try default(d, e, c.name.text, to),
            .generated => |g| {
                try plain(d, g.e, .generated);
                if (generatedIn(ct, g.e)) |x| return d.l.failFields(x.pos, .of("42601"), .{
                    .message = try std.fmt.allocPrint(a, "cannot use generated column \"{s}\" in column generation expression", .{x.text}),
                    .detail = "A generated column cannot reference another generated column.",
                });
                const t = try typeOf(d, g.e, from, ct.name.name.text);
                try stored(d, g.e, t, c.name.text, to);
                if (mutable(d, g.e)) return d.l.failState(nowhere, .of("42P17"), "generation expression is not immutable", .{});
            },
            else => {},
        }
    };
    for (list) |s| {
        const e = switch (s) {
            .column => |x| if (x[1].kind == .check and @import("../dialect.zig").checkState(x[1].name orelse "") == null) x[1].kind.check else continue,
            .table => |tc| if (tc.kind == .check) tc.kind.check else continue,
        };
        try plain(d, e, .check);
        try boolean(d, e, try typeOf(d, e, from, ct.name.name.text), "CHECK");
    }
}

/// The first generated column of `ct` that `e` names.
fn generatedIn(ct: *const tree.CreateTable, e: *const Expr) ?tree.Name {
    if (e.kind == .column) {
        const n = e.kind.column[e.kind.column.len - 1];
        for (ct.columns) |c| if (eql(u8, c.name.text, n.text)) {
            for (c.constraints) |cc| if (cc.kind == .generated) return n;
        };
        return null;
    }
    var it = tree.Children.of(e);
    while (it.next()) |x| if (generatedIn(ct, x)) |n| return n;
    return null;
}

/// The foreign keys of CREATE TABLE `ct` (names.create() has named them)
/// in database `db`.
pub fn foreignKeys(d: *Ddl, ct: *tree.CreateTable, db: []const u8) Error!void {
    const a = d.l.p.arena;
    const of: Child = .{ .made = ct };
    for (try naming.sites(a, ct)) |s| switch (s) {
        .column => |x| if (x[1].kind == .references) {
            _ = try foreignKey(d, of, db, x[1].name, try a.dupe(tree.Name, &.{x[0].name}), x[1].kind.references);
        },
        .table => |tc| if (tc.kind == .foreign_key) {
            _ = try foreignKey(d, of, db, tc.name, tc.kind.foreign_key.cols, tc.kind.foreign_key.ref);
        },
    };
}

/// The table of a foreign key: one CREATE TABLE makes, or one there is.
pub const Child = union(enum) {
    made: *const tree.CreateTable,
    tab: *int.Table,

    fn name(c: Child) []const u8 {
        return switch (c) {
            .made => |ct| ct.name.name.text,
            .tab => |t| t.name,
        };
    }

    fn has(c: Child, col: []const u8) bool {
        switch (c) {
            .made => |ct| for (ct.columns) |x| {
                if (eql(u8, x.name.text, col)) return true;
            },
            .tab => |t| return build.columnIndex(t, col) >= 0,
        }
        return false;
    }

    fn decl(c: Child, d: *Ddl, col: []const u8) Oom!?Decl {
        return switch (c) {
            .made => |ct| declIn(d.l.p.arena, ct.columns, col),
            .tab => |t| declOf(d, t, col),
        };
    }

    fn generated(c: Child, col: []const u8) bool {
        switch (c) {
            .made => |ct| for (ct.columns) |x| if (eql(u8, x.name.text, col)) {
                for (x.constraints) |cc| if (cc.kind == .generated) return true;
            },
            .tab => |t| {
                const i = build.columnIndex(t, col);
                return i >= 0 and t.cols[@intCast(i)].col_flags.intersects(int.COLFLAG.GENERATED);
            },
        }
        return false;
    }

    /// The columns of its primary key, null without one.
    fn primary(c: Child, a: Allocator) Oom!?[]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        switch (c) {
            .made => |ct| {
                for (ct.columns) |x| for (x.constraints) |cc| if (cc.kind == .primary_key) try out.append(a, x.name.text);
                for (ct.constraints) |tc| if (tc.kind == .primary_key) return try naming.texts(a, tc.kind.primary_key);
            },
            .tab => |t| if (build.primaryKeyIndex(t)) |x| {
                for (x.ai_column[0..x.n_key_col]) |i| if (i >= 0) try out.append(a, t.cols[@intCast(i)].name());
            } else for (t.cols) |*x| if (x.col_flags.PRIMKEY) try out.append(a, x.name()),
        }
        return if (out.items.len > 0) out.items else null;
    }

    /// Whether a key of the table (or a unique index of all its rows) is
    /// of the columns `cols`, in any order.
    fn unique(c: Child, a: Allocator, cols: []const []const u8) Oom!bool {
        if (try c.primary(a)) |pk| if (sameSet(pk, cols)) return true;
        switch (c) {
            .made => |ct| {
                for (ct.columns) |x| for (x.constraints) |cc| if (cc.kind == .unique and sameSet(&.{x.name.text}, cols)) return true;
                for (ct.constraints) |tc| if (tc.kind == .unique and sameSet(try naming.texts(a, tc.kind.unique), cols)) return true;
            },
            .tab => |t| {
                var ix = t.index;
                while (ix) |x| : (ix = x.next) {
                    if (x.on_error == .None or x.part_idx_where != null or x.n_key_col != cols.len) continue;
                    const of = try a.alloc([]const u8, cols.len);
                    for (of, x.ai_column[0..x.n_key_col]) |*z, i| {
                        if (i < 0) break;
                        z.* = t.cols[@intCast(i)].name();
                    } else if (sameSet(of, cols)) return true;
                }
            },
        }
        return false;
    }
};

fn sameSet(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x) |z| for (y) |w| {
        if (std.ascii.eqlIgnoreCase(z, w)) break;
    } else return false;
    return true;
}

/// Foreign key `given` of `cols` of `child` to `ref`, in database `db`;
/// the columns it refers to.
pub fn foreignKey(d: *Ddl, child: Child, db: []const u8, given: ?[]const u8, cols: []const tree.Name, ref: tree.Ref) Error![]const []const u8 {
    const p = d.l.p;
    const a = p.arena;
    const shown = ddl.shown(p.db, ref.table.text);
    const parent: Child = if (child == .made and eql(u8, child.name(), ref.table.text)) child else blk: {
        const t = build.findTable(p.db, ref.table.text, db) orelse {
            const kind = ddl.kindOf(p, ref.table.text, db);
            if (kind != null) return d.l.failState(nowhere, .of("42809"), "referenced relation \"{s}\" is not a table", .{shown});
            return d.l.failState(ref.table.pos, .of("42P01"), "relation \"{s}\" does not exist", .{shown});
        };
        if (t.isView()) return d.l.failState(nowhere, .of("42809"), "referenced relation \"{s}\" is not a table", .{shown});
        break :blk .{ .tab = t };
    };
    for ([_]Child{ child, parent }, [_][]const tree.Name{ cols, ref.cols }) |t, list| for (list) |c| {
        if (!t.has(c.text)) return d.l.failState(nowhere, .of("42703"), "column \"{s}\" referenced in foreign key constraint does not exist", .{c.text});
    };
    const refs = if (ref.cols.len > 0) try naming.texts(a, ref.cols) else try parent.primary(a) orelse
        return d.l.failState(nowhere, .of("42704"), "there is no primary key for referenced table \"{s}\"", .{shown});
    if (ref.cols.len > 0) {
        for (refs, 0..) |x, i| for (refs[0..i]) |y| if (eql(u8, x, y)) {
            return d.l.failState(nowhere, .of("42830"), "foreign key referenced-columns list must not contain duplicates", .{});
        };
        if (!try parent.unique(a, refs)) return d.l.failState(nowhere, .of("42830"), "there is no unique constraint matching given keys for referenced table \"{s}\"", .{shown});
    }
    for (cols) |c| if (child.generated(c.text)) {
        const of: ?[]const u8 = switch (ref.on_update) {
            .set_null, .set_default, .cascade => "UPDATE",
            else => switch (ref.on_delete) {
                .set_null, .set_default => "DELETE",
                else => null,
            },
        };
        if (of) |x| return d.l.failState(nowhere, .of("42601"), "invalid ON {s} action for foreign key constraint containing generated column", .{x});
    };
    if (refs.len != cols.len) return d.l.failState(nowhere, .of("42830"), "number of referencing and referenced columns for foreign key disagree", .{});
    for (cols, refs) |c, r| {
        const f = try child.decl(d, c.text) orelse continue;
        const g = try parent.decl(d, r) orelse continue;
        if (comparable(f, g)) continue;
        const name = given orelse try naming.ofColumns(a, .foreign_key, Violation.bare(child.name()), try naming.texts(a, cols));
        return incompatible(d, name, c.text, r, f, g);
    }
    return refs;
}

// ================================================================= indexes

/// CREATE INDEX `ci`.
pub fn index(d: *Ddl, ci: *const tree.CreateIndex) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const schema: ?[]const u8 = if (ci.name.schema) |s| s.text else null;
    const tab = build.findTable(p.db, ci.table.text, schema);
    if (if (tab) |t| t.isView() else true) {
        const kind = ddl.kindOf(p, ci.table.text, schema) orelse return;
        // (An index is not opened as a table at all.)
        return notSupported(d, if (kind == .index) "cannot open relation" else "cannot create index on relation", ci.table.text, kind);
    }
    const from = try a.alloc(tree.FromItem, 1);
    from[0] = .{ .source = .{ .table = .{ .schema = ci.name.schema, .name = ci.table } } };
    if (ci.where) |e| {
        try plain(d, e, .predicate);
        try boolean(d, e, try typeOf(d, e, from, ci.table.text), "WHERE");
    }
    const indexopts = @import("indexopts.zig");
    const o: indexopts.Options = if (ci.note) |n| try indexopts.parse(a, n) else .{};
    for (ci.items, 0..) |it, i| {
        if (it.expr.kind != .column) try plain(d, it.expr, .index);
        const t = try typeOf(d, it.expr, from, ci.table.text) orelse continue;
        // The operator class: the method's default one of the type, or
        // that named (ResolveOpClass()).
        const class = if (i < o.items.len) o.items[i].class else null;
        const method = @tagName(o.method);
        const array = std.mem.endsWith(u8, t.name, "[]");
        if (class) |c| {
            const needs: ?[]const u8 = if (std.mem.startsWith(u8, c, "jsonb_")) "jsonb" else null;
            if (if (needs) |n| !std.mem.eql(u8, t.name, n) else std.mem.eql(u8, c, "array_ops") and !array)
                return d.l.failState(nowhere, .of("42804"), "operator class \"{s}\" does not accept data type {s}", .{ c, t.name });
        } else if (if (o.method == .gin) !array and !std.mem.eql(u8, t.name, "jsonb") else std.mem.eql(u8, t.name, "json")) {
            return d.l.failFields(nowhere, .of("42704"), .{
                .message = try std.fmt.allocPrint(a, "data type {s} has no default operator class for access method \"{s}\"", .{ t.name, method }),
                .hint = "You must specify an operator class for the index or define a default operator class for the data type.",
            });
        }
    }
    if (ci.where) |e| if (mutable(d, e)) return d.l.failState(nowhere, .of("42P17"), "functions in index predicate must be marked IMMUTABLE", .{});
    for (ci.items) |it| if (mutable(d, it.expr)) return d.l.failState(nowhere, .of("42P17"), "functions in index expression must be marked IMMUTABLE", .{});
}

/// "<what> "name"", DETAIL "This operation is not supported for views."
/// (errdetail_relkind_not_supported()).
pub fn notSupported(d: *Ddl, what: []const u8, name: []const u8, kind: tree.ObjectKind) Error {
    const a = d.l.p.arena;
    return d.l.failFields(nowhere, .of("42809"), .{
        .message = try std.fmt.allocPrint(a, "{s} \"{s}\"", .{ what, ddl.shown(d.l.p.db, name) }),
        .detail = try std.fmt.allocPrint(a, "This operation is not supported for {s}.", .{switch (kind) {
            .table => "tables",
            .view => "views",
            .index => "indexes",
            .sequence => "sequences",
        }}),
    });
}

// =================================================================== views

/// CREATE [OR REPLACE] VIEW `v` in database `db`: what its query names,
/// the names of its columns, and those of the view it replaces, which it
/// must have first, of the same types. A list of fewer names than columns
/// is made whole, as SQLite wants it.
pub fn view(d: *Ddl, v: *tree.CreateView, db: []const u8) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const r = try resolve(d, v.select);
    try missing(d, r, null);
    if (r.err != null or r.names.len == 0) return;
    if (v.cols.len > r.names.len) return d.l.failState(nowhere, .of("42601"), "CREATE VIEW specifies more column names than columns", .{});
    const names = try a.dupe(?[]const u8, r.names);
    for (v.cols, names[0..v.cols.len]) |c, *n| n.* = c.text;
    for (names, 0..) |x, i| for (names[0..i]) |y| if (x != null and y != null and eql(u8, x.?, y.?)) {
        return d.l.failState(nowhere, .of("42701"), "column \"{s}\" specified more than once", .{x.?});
    };
    if (v.cols.len > 0 and v.cols.len < names.len) {
        const all = try a.alloc(tree.Name, names.len);
        for (all, names) |*c, n| c.* = .{ .text = n orelse "?column?" };
        v.cols = all;
    }
    if (!v.or_replace) return;
    const old = build.findTable(p.db, v.name.name.text, db) orelse return;
    if (!old.isView()) return d.l.failState(nowhere, .of("42809"), "\"{s}\" is not a view", .{ddl.shown(p.db, old.name)});
    const star = try a.alloc(tree.ResultCol, 1);
    star[0] = .{ .star = 0 };
    const was = try resolve(d, ddltype.selectOf(a, star, try fromTable(a, db, old.name)) catch return error.OutOfMemory);
    if (was.err != null) return;
    if (was.names.len > names.len) return d.l.failState(nowhere, .of("42P16"), "cannot drop columns from view", .{});
    for (was.names, was.types, names[0..was.names.len], r.types[0..was.names.len]) |x_, t, y_, u| {
        const x = x_ orelse continue;
        const y = y_ orelse continue;
        if (!eql(u8, x, y)) return d.l.failFields(nowhere, .of("42P16"), .{
            .message = try std.fmt.allocPrint(a, "cannot change name of view column \"{s}\" to \"{s}\"", .{ x, y }),
            .hint = "Use ALTER VIEW ... RENAME COLUMN ... to change name of view column instead.",
        });
        if (t != null and u != null and !eql(u8, t.?.name, u.?.name)) {
            return d.l.failState(nowhere, .of("42P16"), "cannot change data type of view column \"{s}\" from {s} to {s}", .{ x, t.?.name, u.?.name });
        }
    }
}

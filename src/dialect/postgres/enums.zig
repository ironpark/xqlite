//! PostgreSQL's enum types: CREATE TYPE name AS ENUM ('a', 'b' ...),
//! ALTER TYPE name ADD VALUE [IF NOT EXISTS] 'c' [BEFORE | AFTER 'a'],
//! ALTER TYPE name RENAME VALUE 'a' TO 'z', ALTER TYPE name RENAME TO
//! other, DROP TYPE [IF EXISTS] name [CASCADE].
//!
//! A type is a row of xq_catalog, as a schema's (catalog/schema.zig):
//!
//!     tbl = ''   col = <type>   key = 'enum'   value = ["a","b"]
//!
//! its labels in order, a JSON array. A column of the type stores the
//! label's text (types.zig: TEXT) under a CHECK that it is one of them,
//! named with PostgreSQL's message ("invalid input value for enum mood",
//! without the value), which ADD VALUE and RENAME VALUE write again in
//! each table that has such a column (alter.zig's text edits); RENAME
//! VALUE also renames the value in the rows. A cast to the type is
//! xq_pg_enum_in(x, labels, type), an error for what is no label. An array
//! of the type is an array's text (array.zig), cast and checked by
//! xq_pg_enum_array(x, labels, type), which looks at each element.
//!
//! Values compare and sort in the order of the labels: overload.zig puts
//! the type's collation on the operand of a comparison, the term of an
//! ORDER BY and the argument of min() and max() (greatest() and least()
//! are xq_pg_enum_greatest() ...). Its name says the type and its labels,
//!
//!     xq_pg_enum:mood:sad,ok,happy
//!     xq_pg_enum_array:mood:sad,ok,happy      (of arrays of it)
//!
//! (what is no lower case letter, digit, `_`, `-` or not ASCII as %xx, as
//! names of collations are of any case), so that it means the same in the
//! schema's text wherever it is read. The column and its indexes stay
//! TEXT of no collation: an index finds a value but gives no order.
//! ALTER TYPE writes the collation (and the casts to the type) again in
//! the schema's text; labels keep their order, so an index made by it
//! stays right. RENAME VALUE also renames the string constants of that
//! text that are of the type (Rewriter), as deparse.zig types them.
//!
//! The catalog's rows of the types are enumcat.zig's.
//!
//! RENAME TO writes the same text again with the other name, and the
//! catalog's entries of the columns.
//!
//! Known differences: a type is of no schema but public; an ordering with ANY or ALL is refused, and so is RENAME VALUE
//! of a label in a view whose text deparse.zig does not read. A column of
//! an array made by v0.0.6 has no CHECK of its elements.

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const int = @import("../../sql/sqlite_int.zig");
const tree = @import("../../ir/tree.zig");
const coldef = @import("../../ir/coldef.zig");
const catalog = @import("../../catalog/catalog.zig");
const build = @import("../../sql/build.zig");
const dfunc = @import("../func.zig");
const api = @import("../../vdbe/api.zig");
const parser = @import("parser.zig");
const types = @import("types.zig");
const ddl = @import("ddl.zig");
const alter = @import("alter.zig");
const depend = @import("depend.zig");

const Parser = parser.Parser;
const Name = tree.Name;
const Allocator = std.mem.Allocator;
pub const Error = parser.Error || @import("../../ir/lower.zig").Error;

/// The xq_catalog key of a type's entry (tbl '', col the type).
pub const key = "enum";

/// PostgreSQL's NAMEDATALEN - 1: the longest label.
const max_label = 63;

pub const engine_functions = [_]int.FuncDef{
    dfunc.scalar("xq_pg_enum_in", 3, .{ .deterministic = true }, enumInFunc),
    dfunc.scalar(array_in, 3, .{ .deterministic = true }, enumArrayFunc),
    dfunc.scalar(first_name, -1, .{ .deterministic = true }, dfunc.bind(supportFunc, .{.first})),
    dfunc.scalar(last_name, -1, .{ .deterministic = true }, dfunc.bind(supportFunc, .{.last})),
    dfunc.scalar(range_name, -1, .{ .deterministic = true }, dfunc.bind(supportFunc, .{.range})),
    dfunc.scalar(greatest_name, -1, .{ .deterministic = true }, dfunc.bind(extremeFunc, .{std.math.Order.gt})),
    dfunc.scalar(least_name, -1, .{ .deterministic = true }, dfunc.bind(extremeFunc, .{std.math.Order.lt})),
};

/// greatest(a, b ...) and least() of an enum's values: the name of its
/// collation, then the values.
pub const greatest_name = "xq_pg_enum_greatest";
pub const least_name = "xq_pg_enum_least";

/// xq_pg_enum_array(x, labels, type): the text of an array of the enum
/// read and written back canonical, each element one of the labels: a
/// cast to mood[], the CHECK of a column of it.
pub const array_in = "xq_pg_enum_array";

/// enum_first(x), enum_last(x), enum_range(x) and enum_range(a, b), then
/// the labels and the type of x: the parser's names for them (of the
/// arguments alone), given the type by call().
pub const first_name = "xq_pg_enum_first";
pub const last_name = "xq_pg_enum_last";
pub const range_name = "xq_pg_enum_range";

// ================================================================= order

pub const collation_prefix = "xq_pg_enum:";
/// Of arrays of an enum: element by element, by the labels.
pub const array_prefix = "xq_pg_enum_array:";

/// An enum type of a value, or of the elements of one (`array`).
pub const Enum = struct {
    name: []const u8,
    /// A JSON array.
    labels: []const u8,
    array: bool = false,

    pub fn collation(t: Enum, a: Allocator) error{OutOfMemory}![:0]const u8 {
        return collationName(a, if (t.array) array_prefix else collation_prefix, t.name, try parse(a, t.labels));
    }

    /// As a column is declared of it: mood, mood[].
    pub fn decl(t: Enum, a: Allocator) error{OutOfMemory}![]const u8 {
        return std.mem.concat(a, u8, &.{ t.name, if (t.array) "[]" else "" });
    }
};

/// The enum type `id` is, null if none (of the catalog in memory: no
/// query, so that name resolution may ask).
pub fn ofType(db: *const int.Sqlite3, id: typing.TypeId) ?Enum {
    if (id == typing.unknown or typing.typeOf(db, id).logical != .unknown) return null;
    const name = typing.spelling(db, id) orelse return null;
    const main = 0;
    return .{ .name = name, .labels = catalog.ownCached(db, main, name, key) orelse return null };
}

/// The enum type of the elements of array type `id` (mood[]), null if of
/// no enum.
pub fn ofArray(db: *const int.Sqlite3, id: typing.TypeId) ?Enum {
    const t = typing.typeOf(db, id);
    if (t.logical != .array or t.element != .unknown) return null;
    const z = typing.spelling(db, id) orelse return null;
    if (!std.mem.endsWith(u8, z, "[]")) return null;
    const name = z[0 .. z.len - 2];
    return .{ .name = name, .labels = catalog.ownCached(db, 0, name, key) orelse return null, .array = true };
}

fn ofAny(db: *const int.Sqlite3, id: typing.TypeId) ?Enum {
    return ofType(db, id) orelse ofArray(db, id);
}

fn collationName(a: Allocator, prefix: []const u8, name: []const u8, list: []const []const u8) error{OutOfMemory}![:0]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, prefix);
    try encode(a, &out, name);
    for (list, 0..) |l, i| {
        try out.append(a, if (i == 0) ':' else ',');
        try encode(a, &out, l);
    }
    return out.toOwnedSliceSentinel(a, 0);
}

fn encode(a: Allocator, out: *std.ArrayList(u8), z: []const u8) error{OutOfMemory}!void {
    for (z) |ch| switch (ch) {
        'a'...'z', '0'...'9', '_', '-', 0x80...0xff => try out.append(a, ch),
        else => try out.print(a, "%{x:0>2}", .{ch}),
    };
}

/// The order of a type's values (dialect.CollationFamily): `user` the
/// name of the collation. What is no label is after them all.
pub fn collate(user: ?*anyopaque, x: []const u8, y: []const u8) std.math.Order {
    const name: [*:0]const u8 = @ptrCast(user.?);
    return order(std.mem.span(name), x, y);
}

/// The order of arrays of a type's values.
pub fn collateArray(user: ?*anyopaque, x: []const u8, y: []const u8) std.math.Order {
    const name: [*:0]const u8 = @ptrCast(user.?);
    return array.collateEnum(std.mem.span(name), x, y);
}

pub fn order(name: []const u8, x: []const u8, y: []const u8) std.math.Order {
    if (std.mem.eql(u8, x, y)) return .eq;
    const o = std.math.order(position(name, x), position(name, y));
    return if (o == .eq) std.mem.order(u8, x, y) else o;
}

fn position(name: []const u8, v: []const u8) usize {
    // After the prefix.
    const head = std.mem.indexOfScalar(u8, name, ':') orelse return 0;
    const rest = name[head + 1 ..];
    const at = std.mem.indexOfScalar(u8, rest, ':') orelse return 0;
    var it = std.mem.splitScalar(u8, rest[at + 1 ..], ',');
    var i: usize = 0;
    while (it.next()) |l| : (i += 1) if (encodes(l, v)) return i;
    return i;
}

/// Whether `l` is encode() of `v`.
fn encodes(l: []const u8, v: []const u8) bool {
    var i: usize = 0;
    for (v) |ch| {
        if (i >= l.len) return false;
        if (l[i] == '%') {
            if (i + 3 > l.len) return false;
            if ((std.fmt.parseInt(u8, l[i + 1 ..][0..2], 16) catch return false) != ch) return false;
            i += 3;
        } else {
            if (l[i] != ch) return false;
            i += 1;
        }
    }
    return i == l.len;
}

fn extremeFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem, want: std.math.Order) void {
    if (argv.len == 0) return api.resultNull(ctx);
    const name = dfunc.text(ctx, argv[0]) orelse "";
    const of = if (std.ascii.startsWithIgnoreCase(name, array_prefix)) &array.collateEnum else &order;
    var best: ?*dfunc.Mem = null;
    for (argv[1..]) |m| {
        if (dfunc.isNull(m)) continue;
        if (best) |b| if (of(name, dfunc.text(ctx, m) orelse "", dfunc.text(ctx, b) orelse "") != want) continue;
        best = m;
    }
    if (best) |b| api.resultValue(ctx, b) else api.resultNull(ctx);
}

test "enum collations" {
    const a = std.testing.allocator;
    const n = try collationName(a, collation_prefix, "Mood", &.{ "sad", "A,b", "a", "É:%" });
    defer a.free(n);
    try std.testing.expectEqualStrings("xq_pg_enum:%4dood:sad,%41%2cb,a,É%3a%25", n);
    const list = [_][]const u8{ "sad", "A,b", "a", "É:%", "other" };
    for (list, 0..) |x, i| for (list, 0..) |y, j| {
        try std.testing.expectEqual(std.math.order(i, j), order(n, x, y));
    };
    try std.testing.expectEqual(std.math.Order.lt, order(n, "other", "p"));
}

// =============================================================== choices

/// Overload.zig's compare() of an enum's value: an ordering is of the
/// type's order, a string literal must be a label.
pub fn compare(c: *Ctx, e: *Expr, l: *Expr, r: *Expr) Error2!bool {
    const ordered = switch (e.op) {
        TK.LT, TK.LE, TK.GT, TK.GE => true,
        else => false,
    };
    // (a, b) < (x, y): of each pair.
    if (l.op == TK.VECTOR and r.op == TK.VECTOR) {
        const ls = operand.args(l);
        const rs = operand.args(r);
        if (ls.len != rs.len) return false;
        var changed = false;
        for (ls, rs) |*x, y| {
            const t = pair(c, x.expr.?, y.expr.?) orelse continue;
            try literals(c, t, &.{ x.expr.?, y.expr.? });
            if (!ordered) continue;
            x.expr = try collated(c, t, try input(c, t, x.expr.?));
            changed = true;
        }
        return changed;
    }
    const t = pair(c, l, r) orelse return false;
    try literals(c, t, &.{ l, r });
    if (t.array) e.right = try input(c, t, r);
    // Equal arrays may be of different texts ({"ok"}, as another program
    // stores it); equal labels are of one, so that = finds in an index.
    if (!ordered and !t.array) return false;
    e.left = try collated(c, t, try input(c, t, l));
    return true;
}

/// `x BETWEEN a AND b`, `x IN (a, b ...)`.
pub fn listOf(c: *Ctx, e: *Expr) Error2!bool {
    if (!e.useXList()) return false;
    const x = e.left orelse return false;
    const items = operand.args(e);
    const t = ofExpr(c, x) orelse for (items) |i| {
        if (ofExpr(c, i.expr.?)) |t| break t;
    } else return false;
    if (isCollated(x)) return false;
    try literals(c, t, &.{x});
    for (items) |i| try literals(c, t, &.{i.expr.?});
    if (t.array) {
        e.left = try input(c, t, x);
        for (items) |*i| i.expr = try input(c, t, i.expr.?);
    }
    if (e.op != TK.BETWEEN) return false;
    e.left = try collated(c, t, e.left.?);
    return true;
}

/// `x op ANY (a)`, `x op ALL (a)` (xq_pg_any(x, a, op, all)) of an enum:
/// the string literals read as it and its array, the parameters of them.
fn anyCall(c: *Ctx, e: *Expr, items: []int.ExprListItem) Error2!bool {
    if (items.len < 4) return false;
    const x = items[0].expr.?;
    const a = items[1].expr.?;
    var t = ofType(c.p.db, x.xq_type) orelse ofArray(c.p.db, a.xq_type) orelse return false;
    const op = typing.intArg(c.operand(items[2].expr.?)) orelse 0;
    if (op >= @backingInt(array.AnyOp.lt) and op <= @backingInt(array.AnyOp.ge)) {
        return c.fail(e, .of("0A000"), "xqlite: an ordering of an enum type with ANY or ALL is not supported", .{});
    }
    t.array = false;
    try literals(c, t, &.{x});
    if (x.xq_type == typing.unknown) try typing.retypeParam(c.p, x, try c.named(t.name));
    t.array = true;
    try literals(c, t, &.{a});
    if (a.xq_type == typing.unknown) try typing.retypeParam(c.p, a, try c.named(try t.decl(c.p.arena)));
    items[1].expr = try input(c, t, a);
    return items[1].expr != a;
}

/// enum_first(), enum_last(), enum_range() (of the arguments alone):
/// told the type.
fn supportCall(c: *Ctx, e: *Expr, n: []const u8, items: []int.ExprListItem) Error2!bool {
    const a = c.p.arena;
    const range = std.mem.eql(u8, n, range_name);
    const t = for (items) |i| {
        if (ofType(c.p.db, i.expr.?.xq_type)) |t| break t;
    } else null;
    if (t == null or items.len > @as(usize, if (range) 2 else 1)) {
        // (The type told already.)
        if (items.len > 2 and items[items.len - 1].expr.?.op == TK.STRING and e.xq_type != typing.unknown) return false;
        const args = try a.alloc([]const u8, items.len);
        for (items, args) |i, *z| z.* = @import("typing.zig").argTypeName(c, i.expr.?);
        return c.failFields(e, .of("42883"), try @import("frontend.zig").functionNotExist(a, n["xq_pg_".len..], args));
    }
    const xs = try a.alloc(*Expr, items.len + 2);
    for (items, xs[0..items.len]) |i, *x| {
        x.* = i.expr.?;
        if (x.*.xq_type == typing.unknown) try typing.retypeParam(c.p, x.*, try c.named(t.?.name));
    }
    try literals(c, t.?, xs[0..items.len]);
    xs[items.len] = try string(c, t.?.labels);
    xs[items.len + 1] = try string(c, t.?.name);
    e.xq_type = typing.unknown;
    try c.toCall(e, n, xs);
    return true;
}

/// typing.Rules.assigned: a string literal stored into a column of an
/// enum, or of its array, is one of the labels.
pub fn assigned(c: *Ctx, e: *Expr, id: typing.TypeId) Error2!void {
    if (e.op == TK.STRING) if (ofAny(c.p.db, id)) |t| try literals(c, t, &.{e});
}

fn string(c: *Ctx, z: []const u8) Error2!*Expr {
    const x = try expr_mod.expr(c.p.arena, TK.STRING, try c.p.arena.dupeSentinel(u8, z, 0));
    x.xq_type = typing.plain(.text);
    return x;
}

/// String literal `x` read as an array of `t`; another operand (or of
/// `t` no array's: its text is the label) as it is.
fn input(c: *Ctx, t: Enum, x: *Expr) Error2!*Expr {
    if (!t.array or x.op != TK.STRING) return x;
    const y = try c.call(array_in, &.{ x, try string(c, t.labels), try string(c, t.name) });
    y.xq_type = try c.named(try t.decl(c.p.arena));
    return y;
}

/// The values of one common type (ARRAY[...], coalesce(), CASE) with an
/// enum's among them: a string literal must be a label.
pub fn commonItems(c: *Ctx, xs: []const *Expr) Error2!void {
    const t = for (xs) |x| {
        if (ofType(c.p.db, x.xq_type)) |t| break t;
    } else return;
    try literals(c, t, xs);
}

/// min(x), max(x), greatest(x, y ...), least(x, y ...), ANY and ALL, the
/// functions of enums; a parameter cast to one.
pub fn call(c: *Ctx, e: *Expr, n: []const u8, items: []int.ExprListItem) Error2!bool {
    const eql = std.mem.eql;
    if (eql(u8, n, "xq_pg_any")) return anyCall(c, e, items);
    if (eql(u8, n, first_name) or eql(u8, n, last_name) or eql(u8, n, range_name)) return supportCall(c, e, n, items);
    if (items.len == 3 and (eql(u8, n, "xq_pg_enum_in") or eql(u8, n, array_in))) {
        const x = items[0].expr.?;
        // (castTree()'s; one a statement writes itself may be of anything.)
        if (items[1].expr.?.op != TK.STRING or items[2].expr.?.op != TK.STRING) return false;
        const t: Enum = .{ .name = items[2].expr.?.token(), .labels = items[1].expr.?.token(), .array = eql(u8, n, array_in) };
        try literals(c, t, &.{x});
        if (x.xq_type == typing.unknown) try typing.retypeParam(c.p, x, try c.named(try t.decl(c.p.arena)));
        return false;
    }
    if (eql(u8, n, "coalesce") or eql(u8, n, "nullif") or eql(u8, n, "xq_pg_array")) {
        const xs = try c.p.arena.alloc(*Expr, items.len);
        for (items, xs) |i, *x| x.* = i.expr.?;
        try commonItems(c, xs);
        return false;
    }
    if (items.len == 1 and (eql(u8, n, "min") or eql(u8, n, "max"))) {
        const t = ofExpr(c, items[0].expr.?) orelse return false;
        if (isCollated(items[0].expr.?)) return false;
        items[0].expr = try collated(c, t, items[0].expr.?);
        return true;
    }
    const f = if (eql(u8, n, "greatest")) greatest_name else if (eql(u8, n, "least")) least_name else return false;
    const t = for (items) |i| {
        if (ofExpr(c, i.expr.?)) |t| break t;
    } else return false;
    const xs = try c.p.arena.alloc(*Expr, items.len + 1);
    xs[0] = try expr_mod.expr(c.p.arena, TK.STRING, try t.collation(c.p.arena));
    xs[0].xq_type = typing.plain(.text);
    for (items, xs[1..]) |i, *x| x.* = i.expr.?;
    try literals(c, t, xs[1..]);
    for (xs[1..]) |*x| x.* = try input(c, t, x.*);
    try c.toCall(e, f, xs);
    return true;
}

/// The enum type of `x`, a value of a column, a cast ...
pub fn ofExpr(c: *const Ctx, x: *const Expr) ?Enum {
    return ofAny(c.p.db, x.xq_type);
}

/// The type of a comparison of `l` and `r`, null if of no enum or if the
/// choice was made.
fn pair(c: *const Ctx, l: *const Expr, r: *const Expr) ?Enum {
    if (isCollated(l)) return null;
    return ofExpr(c, l) orelse ofExpr(c, r);
}

fn collated(c: *Ctx, t: Enum, x: *Expr) Error2!*Expr {
    return c.collate(x, try t.collation(c.p.arena));
}

pub fn isCollated(x: *const Expr) bool {
    return x.op == TK.COLLATE and isCollation(x.token());
}

pub fn isCollation(z: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(z, collation_prefix) or std.ascii.startsWithIgnoreCase(z, array_prefix);
}

/// The string literals among `xs` are labels of `t` (or the + of `x IN
/// ('a')`, `x = +'a'`), else PostgreSQL's error, of the statement even
/// where no row meets it.
fn literals(c: *Ctx, t: Enum, xs: []const *Expr) Error2!void {
    for (xs) |x| {
        const lit = if (x.op == TK.UPLUS and x.left != null) x.left.? else x;
        if (lit.op != TK.STRING) continue;
        const a = c.p.arena;
        const list = try parse(a, t.labels);
        const bad = if (t.array) bad: {
            // (One that is no array fails when it is read.)
            const y = array.parse(a, lit.token(), true) catch continue;
            break :bad for (y.elems) |el| {
                if (el) |l| if (indexOf(list, l) == null) break l;
            } else continue;
        } else if (indexOf(list, lit.token()) != null) continue else lit.token();
        return c.failFields(lit, .of("22P02"), .{ .message = try std.fmt.allocPrint(a, "invalid input value for enum {s}: \"{s}\"", .{ try enumcat.shown(c.p.db, a, t.name, false), bad }) });
    }
}

/// `x` cast to `t`, as the schema's text says it (parser.zig's
/// castExpr()).
pub fn castTree(a: Allocator, x: *tree.Expr, t: Enum) error{OutOfMemory}!*tree.Expr {
    const args = try a.dupe(*tree.Expr, &.{
        x,
        try tree.expr(a, x.pos, x.end, .{ .string = try a.dupe(u8, t.labels) }),
        try tree.expr(a, x.pos, x.end, .{ .string = try a.dupe(u8, t.name) }),
    });
    const f = try tree.new(a, tree.Func, .{ .name = .{ .text = if (t.array) array_in else "xq_pg_enum_in", .pos = x.pos }, .args = args });
    const in = try tree.expr(a, x.pos, x.end, .{ .func = f });
    return tree.expr(a, x.pos, x.end, .{ .cast = .{ .e = in, .target_type = try t.decl(a), .mode = .{ .affinity = "TEXT" } } });
}

const array = @import("array.zig");
const enumcat = @import("enumcat.zig");
const typing = @import("../../sql/typing.zig");
const expr_mod = @import("../../sql/expr.zig");
const operand = @import("operand.zig");
const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const Error2 = typing.Error;

/// The labels of enum type `name` (a JSON array), null if there is none.
pub fn labels(db: *int.Sqlite3, a: Allocator, name: []const u8) error{OutOfMemory}!?[]const u8 {
    return catalog.get(db, a, catalog.main_schema, "", name, key) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => null,
    };
}

/// The labels of a JSON array of them.
pub fn parse(a: Allocator, json: []const u8) error{OutOfMemory}![]const []const u8 {
    return std.json.parseFromSliceLeaky([]const []const u8, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => &.{},
    };
}

fn jsonOf(a: Allocator, list: []const []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.value(list, .{}, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// The CHECK of a column `col` of enum type `ty`: one of the labels; of
/// an array of it, that xq_pg_enum_array() reads the value (it fails
/// where an element is none).
pub fn check(a: Allocator, col: *tree.Expr, ty: types.TypeName) error{OutOfMemory}!tree.ColConstraint {
    if (ty.array) {
        const args = try a.dupe(*tree.Expr, &.{ col, try tree.expr(a, col.pos, col.pos, .{ .string = ty.labels.? }), try tree.expr(a, col.pos, col.pos, .{ .string = ty.name }) });
        const f = try tree.new(a, tree.Func, .{ .name = .{ .text = array_in, .pos = col.pos }, .args = args });
        const len = try tree.new(a, tree.Func, .{ .name = .{ .text = "length", .pos = col.pos }, .args = try a.dupe(*tree.Expr, &.{try tree.expr(a, col.pos, col.pos, .{ .func = f })}) });
        return .{ .name = try checkName(a, ty.name), .kind = .{ .check = try tree.expr(a, col.pos, col.pos, .{ .compare = .{
            .op = .gt,
            .l = try tree.expr(a, col.pos, col.pos, .{ .func = len }),
            .r = try tree.intConst(a, col.pos, 0),
        } }) } };
    }
    const list = try parse(a, ty.labels.?);
    const items = try a.alloc(*tree.Expr, list.len);
    for (items, list) |*it, l| it.* = try tree.expr(a, col.pos, col.pos, .{ .string = l });
    const e = if (list.len == 0)
        try tree.expr(a, col.pos, col.pos, .{ .boolean = false })
    else
        try tree.expr(a, col.pos, col.pos, .{ .in_list = .{ .e = col, .not = false, .items = items } });
    return .{ .name = try checkName(a, ty.name), .kind = .{ .check = e } };
}

fn checkName(a: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{s}{s}", .{ types.enum_check_prefix, name });
}

/// xq_pg_enum_in(x, labels, type): x if it is one of the labels (the
/// JSON array), else PostgreSQL's error.
fn enumInFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    const x = dfunc.text(ctx, argv[0]) orelse "";
    if (isLabel(ctx, argv[1], x) catch return api.resultErrorNomem(ctx)) return api.resultText(ctx, x, .transient);
    noLabel(ctx, argv[2], x);
}

/// PostgreSQL's error of a value `x` that is no label of type `m`.
fn noLabel(ctx: *dfunc.Context, m: *dfunc.Mem, x: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(dfunc.gpa(ctx));
    defer arena.deinit();
    const a = arena.allocator();
    const t = @import("pgcatalog.zig").quoteIdent(a, dfunc.text(ctx, m) orelse "") catch return api.resultErrorNomem(ctx);
    const msg = std.fmt.allocPrint(a, "invalid input value for enum {s}: \"{s}\"", .{ t, x }) catch return api.resultErrorNomem(ctx);
    api.resultErrorState(ctx, .of("22P02"), msg);
}

fn enumArrayFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    var arena: std.heap.ArenaAllocator = .init(dfunc.gpa(ctx));
    defer arena.deinit();
    const a = arena.allocator();
    const z = dfunc.text(ctx, argv[0]) orelse "";
    var detail: ?[]const u8 = null;
    const x = array.parseWith(a, z, false, &detail) catch |err| return if (err == error.OutOfMemory) api.resultErrorNomem(ctx) else array.malformedError(ctx, a, z, detail);
    for (x.elems) |e| if (e) |l| {
        if (!(isLabel(ctx, argv[1], l) catch return api.resultErrorNomem(ctx))) return noLabel(ctx, argv[2], l);
    };
    api.resultText(ctx, array.write(a, &x) catch return api.resultErrorNomem(ctx), .transient);
}

/// xq_pg_enum_first(x, labels, type) ..., xq_pg_enum_range(a, b, labels,
/// type): the values count for a range only (NULL: from the first, to
/// the last label).
fn supportFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem, comptime what: enum { first, last, range }) void {
    // (The parser's call, whose type overload.zig did not tell.)
    if (argv.len < 3) return api.resultErrorState(ctx, .of("42804"), "could not determine actual enum type");
    var arena: std.heap.ArenaAllocator = .init(dfunc.gpa(ctx));
    defer arena.deinit();
    const a = arena.allocator();
    const list = parse(a, dfunc.text(ctx, argv[argv.len - 2]) orelse "[]") catch return api.resultErrorNomem(ctx);
    if (what != .range) {
        if (list.len == 0) return api.resultErrorState(ctx, .of("55000"), std.fmt.allocPrint(a, "enum {s} contains no values", .{dfunc.text(ctx, argv[argv.len - 1]) orelse ""}) catch return api.resultErrorNomem(ctx));
        return api.resultText(ctx, if (what == .first) list[0] else list[list.len - 1], .transient);
    }
    var lo: usize = 0;
    var hi: usize = list.len;
    if (argv.len > 3) {
        if (!dfunc.isNull(argv[0])) lo = indexOf(list, dfunc.text(ctx, argv[0]) orelse "") orelse return noLabel(ctx, argv[3], dfunc.text(ctx, argv[0]) orelse "");
        if (!dfunc.isNull(argv[1])) hi = (indexOf(list, dfunc.text(ctx, argv[1]) orelse "") orelse return noLabel(ctx, argv[3], dfunc.text(ctx, argv[1]) orelse "")) + 1;
    }
    const elems = a.alloc(?[]const u8, if (hi > lo) hi - lo else 0) catch return api.resultErrorNomem(ctx);
    for (elems, 0..) |*x, i| x.* = list[lo + i];
    api.resultText(ctx, array.write(a, &array.Array.list(elems)) catch return api.resultErrorNomem(ctx), .transient);
}

/// The parsed labels of a call, kept for the statement (auxdata).
const Labels = struct {
    arena: std.heap.ArenaAllocator,
    list: []const []const u8,

    fn destroy(l: *Labels) void {
        const gpa = l.arena.child_allocator;
        l.arena.deinit();
        gpa.destroy(l);
    }
};

/// Whether `x` is one of the labels of `m` (the JSON array, a constant:
/// parsed once per statement).
fn isLabel(ctx: *dfunc.Context, m: *dfunc.Mem, x: []const u8) error{OutOfMemory}!bool {
    if (api.getAuxdataTyped(ctx, 1, Labels.destroy)) |l| return indexOf(l.list, x) != null;
    const gpa = dfunc.gpa(ctx);
    const l = try gpa.create(Labels);
    l.arena = .init(gpa);
    l.list = parse(l.arena.allocator(), dfunc.text(ctx, m) orelse "[]") catch |err| {
        l.destroy();
        return err;
    };
    const found = indexOf(l.list, x) != null;
    // Freed now if it cannot be kept.
    api.setAuxdataTyped(ctx, 1, Labels.destroy, l);
    return found;
}

// ============================================================ statements

/// CREATE TYPE, ALTER TYPE, DROP TYPE: true if the statement was one.
pub fn statement(ps: *Parser) Error!bool {
    const t = ps.c.peek();
    if (!ps.c.isKwAt(1, "type")) return false;
    inline for (.{ .create, .alter, .drop }) |v| {
        if (t.isKw(@tagName(v))) ir.stmt.command(ps.p.?, .{ .verb = v, .object = "TYPE" });
    }
    if (t.isKw("create")) {
        try create(ps);
    } else if (t.isKw("alter")) {
        try alterType(ps);
    } else if (t.isKw("drop")) {
        try drop(ps);
    } else return false;
    if (ps.p.?.n_err > 0) return error.Failed;
    return true;
}

fn end(ps: *Parser) Error!void {
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
}

/// A type name: of public (or pg_catalog for an error).
fn typeName(ps: *Parser) Error!Name {
    const n = try ps.colId();
    if (ps.c.eat(.dot)) {
        const m = try ps.colId();
        if (!std.mem.eql(u8, n.text, "public")) return ps.c.failState(n.pos, .of("0A000"), "xqlite: an enum type of schema \"{s}\" is not supported", .{n.text});
        return m;
    }
    return n;
}

fn label(ps: *Parser) Error![]const u8 {
    const t = ps.c.peek();
    if (t.kind != .string) return ps.c.syntaxError();
    ps.c.skip();
    const v = ps.val(t);
    if (v.len == 0 or v.len > max_label) return ps.failFields(t.start, .of("22023"), .{
        .message = try std.fmt.allocPrint(ps.arena, "invalid enum label \"{s}\"", .{v}),
        .detail = "Labels must be 63 bytes or less.",
    });
    return v;
}

fn create(ps: *Parser) Error!void {
    ps.c.skip(); // CREATE
    ps.c.skip(); // TYPE
    const name = try typeName(ps);
    try ps.c.expectKw("as");
    if (!ps.c.eatKw("enum")) {
        if (ps.c.isKw("range") or ps.c.peek().kind == .lparen) return ps.c.failState(ps.c.peek().start, .of("0A000"), "xqlite: only enum types can be created (CREATE TYPE ... AS ENUM)", .{});
        return ps.c.syntaxError();
    }
    _ = try ps.c.expect(.lparen);
    var list: std.ArrayList([]const u8) = .empty;
    if (ps.c.peek().kind != .rparen) while (true) {
        const at = ps.c.peek().start;
        const l = try label(ps);
        for (list.items) |x| if (std.mem.eql(u8, x, l)) {
            return ps.c.failState(at, .of("42710"), "enum label \"{s}\" used more than once", .{l});
        };
        try list.append(ps.arena, l);
        if (!ps.c.eat(.comma)) break;
    };
    _ = try ps.c.expect(.rparen);
    try end(ps);
    const p = ps.p.?;
    try ps.readSchema();
    if (try taken(ps, name.text)) return ps.c.failState(name.pos, .of("42710"), "type \"{s}\" already exists", .{name.text});
    catalog.codeSet(p, catalog.main_schema, "", name.text, key, try jsonOf(ps.arena, list.items));
    build.changeCookie(p, 0);
}

/// Whether a type is named `n`: a built-in, an enum, or the row type of
/// a relation.
fn taken(ps: *Parser, n: []const u8) Error!bool {
    if (types.builtin(.{ .name = n, .pos = 0 })) return true;
    const p = ps.p.?;
    if (try labels(p.db, ps.arena, n) != null) return true;
    return build.findTable(p.db, n, catalog.main_schema) != null;
}

/// The columns of type `name` and of its arrays: (table,
/// column, declared type) of main.
fn columnsOf(ps: *Parser, name: []const u8) Error![]const [3][]const u8 {
    const p = ps.p.?;
    var out: std.ArrayList([3][]const u8) = .empty;
    if (!catalog.exists(p.db, catalog.main_schema)) return out.items;
    var q = catalog.Query.initFmt(p.db, "SELECT tbl, col, value FROM main.xq_catalog WHERE key=%Q AND value IN (%Q,%Q) ORDER BY tbl, col", &.{
        .{ .str = catalog.Key.decl_type }, .{ .str = name }, .{ .str = try std.fmt.allocPrint(ps.arena, "{s}[]", .{name}) },
    }) catch return error.Failed;
    defer q.deinit();
    while (q.step() catch return error.Failed) {
        try out.append(ps.arena, .{
            try ps.arena.dupe(u8, api.columnText(q.v, 0) orelse ""),
            try ps.arena.dupe(u8, api.columnText(q.v, 1) orelse ""),
            try ps.arena.dupe(u8, api.columnText(q.v, 2) orelse ""),
        });
    }
    return out.items;
}

fn drop(ps: *Parser) Error!void {
    ps.c.skip(); // DROP
    ps.c.skip(); // TYPE
    const if_exists = try ps.c.ifExists();
    var names: std.ArrayList(Name) = .empty;
    while (true) {
        try names.append(ps.arena, try typeName(ps));
        if (!ps.c.eat(.comma)) break;
    }
    const cascade = ps.c.eatKw("cascade");
    if (!cascade) _ = ps.c.eatKw("restrict");
    try end(ps);
    const p = ps.p.?;
    try ps.readSchema();
    var list: std.ArrayList([]const u8) = .empty;
    for (names.items) |n| {
        if (try labels(p.db, ps.arena, n.text) == null) {
            if (!if_exists) return ps.c.failState(n.pos, .of("42704"), "type \"{s}\" does not exist", .{n.text});
            ddl.notice(p, "00000", "type \"{s}\" does not exist, skipping", .{n.text});
            continue;
        }
        try list.append(ps.arena, n.text);
    }
    if (list.items.len > 0) {
        var d: ddl.Ddl = .init(p, ps.c.sql);
        if (depend.dropTypes(&d, list.items, cascade) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed) return;
        for (list.items) |z| catalog.codeSet(p, catalog.main_schema, "", z, key, null);
        build.changeCookie(p, 0);
    }
    // A statement that drops nothing has a program (its NOTICEs).
    _ = build.getVdbe(p);
}

fn alterType(ps: *Parser) Error!void {
    ps.c.skip(); // ALTER
    ps.c.skip(); // TYPE
    const name = try typeName(ps);
    const p = ps.p.?;
    try ps.readSchema();
    const json = try labels(p.db, ps.arena, name.text) orelse return ps.c.failState(null, .of("42704"), "type \"{s}\" does not exist", .{name.text});
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(ps.arena, try parse(ps.arena, json));
    var renamed: ?[2][]const u8 = null;
    var new_name = name.text;
    if (ps.c.eatKw("add")) {
        try ps.c.expectKw("value");
        const if_not_exists = try ps.c.ifNotExists();
        const at = ps.c.peek().start;
        const v = try label(ps);
        var pos: usize = list.items.len;
        if (ps.c.eatKw("before") or ps.c.eatKw("after")) {
            const after = ps.c.prev().isKw("after");
            const nat = ps.c.peek().start;
            const n = try label(ps);
            pos = indexOf(list.items, n) orelse return ps.c.failState(nat, .of("22023"), "\"{s}\" is not an existing enum label", .{n});
            if (after) pos += 1;
        }
        try end(ps);
        if (indexOf(list.items, v) != null) {
            if (if_not_exists) return ddl.notice(p, "42710", "enum label \"{s}\" already exists, skipping", .{v});
            return ps.c.failState(at, .of("42710"), "enum label \"{s}\" already exists", .{v});
        }
        try list.insert(ps.arena, pos, v);
    } else if (ps.c.isKw("rename") and ps.c.isKwAt(1, "to")) {
        ps.c.skip();
        ps.c.skip();
        new_name = (try ps.colId()).text;
        try end(ps);
        if (try taken(ps, new_name)) return ps.c.failState(null, .of("42710"), "type \"{s}\" already exists", .{new_name});
    } else if (ps.c.eatKw("rename")) {
        try ps.c.expectKw("value");
        const at = ps.c.peek().start;
        const old = try label(ps);
        try ps.c.expectKw("to");
        const nat = ps.c.peek().start;
        const new = try label(ps);
        try end(ps);
        const i = indexOf(list.items, old) orelse return ps.c.failState(at, .of("22023"), "\"{s}\" is not an existing enum label", .{old});
        if (indexOf(list.items, new) != null) return ps.c.failState(nat, .of("42710"), "enum label \"{s}\" already exists", .{new});
        list.items[i] = new;
        renamed = .{ old, new };
    } else if (ps.c.isKw("owner")) {
        // OWNER TO: one role.
        ps.c.skip();
        try ps.c.expectKw("to");
        _ = try ps.colId();
        try end(ps);
        _ = build.getVdbe(p);
        return;
    } else return ps.c.failState(ps.c.peek().start, .of("0A000"), "xqlite: this ALTER TYPE is not supported (ADD VALUE, RENAME VALUE, RENAME TO)", .{});
    const new_json = try jsonOf(ps.arena, list.items);
    const moved = !std.mem.eql(u8, new_name, name.text);
    if (moved) try rename(ps, name.text, new_name);
    catalog.codeSet(p, catalog.main_schema, "", new_name, key, new_json);
    // The CHECK of each column of the type, written again (and the rows'
    // values renamed).
    const ty: types.TypeName = .{ .name = new_name, .pos = name.pos, .labels = new_json };
    const cname = try checkName(ps.arena, name.text);
    // By table (columnsOf() is in their order): one edit of each, the
    // schema read again once, then (the new CHECKs holding) the rows
    // renamed, one UPDATE of each table.
    const cols = try columnsOf(ps, name.text);
    var d: ddl.Ddl = .init(p, ps.c.sql);
    var updates: std.ArrayList([:0]const u8) = .empty;
    var wrote = false;
    const s = pgc.acquire(p.db) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    defer pgc.release(p.db, s);
    const w = try Rewriter.init(ps, s, .{ name.text, new_name }, json, new_json, renamed) orelse return error.Failed;
    var done: std.ArrayList([]const u8) = .empty;
    var reindex: std.ArrayList([]const u8) = .empty;
    var k: usize = 0;
    while (k < cols.len) {
        var e = k + 1;
        while (e < cols.len and std.mem.eql(u8, cols[e][0], cols[k][0])) e += 1;
        defer k = e;
        const tab = build.findTable(p.db, cols[k][0], catalog.main_schema) orelse continue;
        const t = try alter.target(&d, tab);
        var edits: std.ArrayList(coldef.Edit) = .empty;
        // SET a = CASE WHEN a = 'old' THEN 'new' ELSE a END, ... WHERE a = 'old' OR ...
        var set: std.ArrayList(u8) = .empty;
        var where: std.ArrayList(u8) = .empty;
        for (cols[k..e]) |tc| {
            const icol = build.columnIndex(tab, tc[1]);
            if (icol < 0 or @as(usize, @intCast(icol)) >= t.def.columns.len) continue;
            const q: Quoted = .{ .z = tc[1] };
            if (!std.mem.eql(u8, tc[2], name.text)) {
                // An array of it: its CHECK is a cast (Rewriter).
                const rn = renamed orelse continue;
                if (set.items.len > 0) try set.appendSlice(ps.arena, ", ");
                if (where.items.len > 0) try where.appendSlice(ps.arena, " OR ");
                try set.print(ps.arena, "{f} = xq_postgres_array_replace({f}, {f}, {f})", .{ q, q, Literal{ .z = rn[0] }, Literal{ .z = rn[1] } });
                try where.print(ps.arena, "xq_pg_any({f}, {f}, 0, 0)", .{ Literal{ .z = rn[0] }, q });
                continue;
            }
            const cdef = t.def.columns[@intCast(icol)];
            for (cdef.clauses) |c| if (c.named(ps.arena, cname) catch false) try edits.append(ps.arena, coldef.remove(c));
            const names = try ps.arena.alloc(Name, 1);
            names[0] = .{ .text = tc[1], .pos = name.pos };
            const col = try tree.expr(ps.arena, name.pos, name.pos, .{ .column = names });
            var r = d.l.renderer();
            try r.colConstraint(try check(ps.arena, col, ty));
            try edits.append(ps.arena, .{ .start = cdef.end, .end = cdef.end, .text = try r.text() });
            if (renamed) |rn| {
                const old: Literal = .{ .z = rn[0] };
                if (set.items.len > 0) try set.appendSlice(ps.arena, ", ");
                if (where.items.len > 0) try where.appendSlice(ps.arena, " OR ");
                try set.print(ps.arena, "{f} = CASE WHEN {f} = {f} THEN {f} ELSE {f} END", .{ q, q, old, Literal{ .z = rn[1] }, q });
                try where.print(ps.arena, "{f} = {f}", .{ q, old });
            }
        }
        const own = edits.items.len;
        try w.table(tab.name, t.sql, t.def, &edits);
        try done.append(ps.arena, tab.name);
        if (edits.items.len > own) try reindex.append(ps.arena, tab.name);
        if (try alter.writeText(&d, t, edits.items)) wrote = true;
        if (set.items.len > 0) try updates.append(ps.arena, try std.fmt.allocPrintSentinel(ps.arena, "UPDATE {f}.{f} SET {s} WHERE {s}", .{ Quoted{ .z = t.schema }, Quoted{ .z = tab.name }, set.items, where.items }, 0));
    }
    if (try w.objects(&d, done.items, &reindex)) wrote = true;
    if (wrote) try alter.reload(&d, catalog.schemaIndex(p, catalog.main_schema) orelse return error.Failed);
    // The conditions of the indexes are of the new label before the rows
    // are: their entries made by them first.
    if (renamed != null) for (reindex.items) |t| {
        catalog.codeExec(p, 0, try std.fmt.allocPrintSentinel(ps.arena, "REINDEX main.{f}", .{Quoted{ .z = t }}, 0));
    };
    for (updates.items) |u| catalog.codeExec(p, 0, u);
    build.changeCookie(p, 0);
}

/// The catalog's entries of type `old` named `new`: its own, the types
/// of the columns and the texts of their DEFAULTs (defaults.zig).
fn rename(ps: *Parser, old: []const u8, new: []const u8) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    catalog.codeSet(p, catalog.main_schema, "", old, key, null);
    const was = try pgc.quoteIdent(a, old);
    const is = try pgc.quoteIdent(a, new);
    for ([_][]const u8{ "", "[]" }) |z| {
        const from = try std.fmt.allocPrint(a, "{s}{s}", .{ old, z });
        // (Its DEFAULTs first: they are told by the column's type.)
        const cast = try std.fmt.allocPrint(a, "'::{s}{s}", .{ was, z });
        catalog.codeExecFmt(p, catalog.main_schema, "UPDATE main.xq_catalog SET value = substr(value, 1, length(value) - length(%Q)) || %Q WHERE key = 'default' AND value LIKE '%%' || %Q AND EXISTS (SELECT 1 FROM main.xq_catalog t WHERE t.tbl = xq_catalog.tbl AND t.col = xq_catalog.col AND t.key = 'type' AND t.value = %Q)", &.{
            .{ .str = cast }, .{ .str = try std.fmt.allocPrint(a, "'::{s}{s}", .{ is, z }) }, .{ .str = cast }, .{ .str = from },
        });
        catalog.codeExecFmt(p, catalog.main_schema, "UPDATE main.xq_catalog SET value = %Q WHERE key = 'type' AND value = %Q", &.{
            .{ .str = try std.fmt.allocPrint(a, "{s}{s}", .{ new, z }) }, .{ .str = from },
        });
    }
}

/// The schema's text of a type whose labels (or name) change: its collations, the
/// casts to it, and (`renamed`) a label where the text has it as a value
/// of the type, compared with = or a DEFAULT.
const Rewriter = struct {
    ps: *Parser,
    a: Allocator,
    s: *const pgc.Snapshot,
    /// The type of the catalog, and as deparse.zig spells it and its array.
    t: *const enumcat.EnumType,
    shown: [2][]const u8,
    renamed: ?[2][]const u8,
    /// What is replaced wherever it is.
    pairs: []const [2][]const u8,
    /// The end of a cast to it: `, <labels>, <type>)`.
    tail: []const u8,

    const path = pgc.Snapshot.default_path;

    fn init(ps: *Parser, s: *const pgc.Snapshot, names: [2][]const u8, old: []const u8, new: []const u8, renamed: ?[2][]const u8) Error!?Rewriter {
        const a = ps.arena;
        const name = names[0];
        const f = enumcat.byDecl(s.enums, name) orelse return null;
        var pairs: std.ArrayList([2][]const u8) = .empty;
        try pairs.append(a, .{
            try std.fmt.allocPrint(a, "{f}, {f})", .{ Literal{ .z = old }, Literal{ .z = name } }),
            try std.fmt.allocPrint(a, "{f}, {f})", .{ Literal{ .z = new }, Literal{ .z = names[1] } }),
        });
        for ([_]bool{ false, true }) |arr| for ([_]u8{ '"', '\'' }) |q| {
            const was: Enum = .{ .name = name, .labels = old, .array = arr };
            const is: Enum = .{ .name = names[1], .labels = new, .array = arr };
            try pairs.append(a, .{
                try std.fmt.allocPrint(a, "{c}{s}{c}", .{ q, try was.collation(a), q }),
                try std.fmt.allocPrint(a, "{c}{s}{c}", .{ q, try is.collation(a), q }),
            });
        };
        return .{
            .ps = ps,
            .a = a,
            .s = s,
            .t = f.t,
            .shown = .{ try s.enumText(a, &path, .{ .t = f.t, .array = false }), try s.enumText(a, &path, .{ .t = f.t, .array = true }) },
            .renamed = renamed,
            .pairs = pairs.items,
            .tail = try std.fmt.allocPrint(a, ", {s}", .{pairs.items[0][0]}),
        };
    }

    /// The edits of `sql`: what is written the same wherever it is.
    fn plain(w: *const Rewriter, sql: []const u8, out: *std.ArrayList(coldef.Edit)) Error!void {
        var i: usize = 0;
        next: while (i < sql.len) {
            for (w.pairs) |pr| if (std.mem.startsWith(u8, sql[i..], pr[0])) {
                try out.append(w.a, .{ .start = i, .end = i + pr[0].len, .text = pr[1] });
                i += pr[0].len;
                continue :next;
            };
            i += 1;
        }
        // xq_pg_enum_in('ok', labels, type): the label.
        if (w.renamed == null) return;
        for ([_][]const u8{ "xq_pg_enum_in(", array_in ++ "(" }, 0..) |f, k| {
            var at: usize = 0;
            while (std.mem.indexOfPos(u8, sql, at, f)) |p| {
                at = p + f.len;
                while (at < sql.len and sql[at] == '(') at += 1;
                const e = literalEnd(sql, at) orelse continue;
                var tail = e;
                while (tail < sql.len and sql[tail] == ')') tail += 1;
                if (!std.mem.startsWith(u8, sql[tail..], w.tail)) continue;
                if (try w.relabel(sql[at..e], k == 1)) |text| try out.append(w.a, .{ .start = at, .end = e, .text = text });
                at = e;
            }
        }
    }

    /// The end of the string literal at `at`.
    fn literalEnd(sql: []const u8, at: usize) ?usize {
        if (at >= sql.len or sql[at] != '\'') return null;
        var i = at + 1;
        while (i < sql.len) : (i += 1) if (sql[i] == '\'') {
            if (i + 1 < sql.len and sql[i + 1] == '\'') i += 1 else return i + 1;
        };
        return null;
    }

    /// Literal `z` (quoted), a value of the type or its array, with the
    /// label renamed; null if it has not the label.
    fn relabel(w: *const Rewriter, z: []const u8, arr: bool) Error!?[]const u8 {
        const rn = w.renamed.?;
        const v = try std.mem.replaceOwned(u8, w.a, z[1 .. z.len - 1], "''", "'");
        if (!arr) return if (std.mem.eql(u8, v, rn[0])) try std.fmt.allocPrint(w.a, "{f}", .{Literal{ .z = rn[1] }}) else null;
        const x = array.parse(w.a, v, false) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        var any = false;
        for (x.elems) |*e| if (e.*) |l| if (std.mem.eql(u8, l, rn[0])) {
            e.* = rn[1];
            any = true;
        };
        return if (any) try std.fmt.allocPrint(w.a, "{f}", .{Literal{ .z = try array.write(w.a, &x) }}) else null;
    }

    /// Whether the text [from, to) of `sql` has a literal that may be the
    /// label (or an array with it) and no edit has been made of.
    fn suspect(w: *const Rewriter, sql: []const u8, from: usize, to: usize, edits: []const coldef.Edit) Error!bool {
        if (w.renamed == null) return false;
        var i = from;
        while (i < to) : (i += 1) switch (sql[i]) {
            '"' => i = std.mem.indexOfScalarPos(u8, sql, i + 1, '"') orelse return false,
            '\'' => {
                const e = literalEnd(sql, i) orelse return false;
                if (!edited(edits, i, e) and (try w.relabel(sql[i..e], false) != null or try w.relabel(sql[i..e], true) != null)) return true;
                i = e - 1;
            },
            else => {},
        };
        return false;
    }

    fn edited(edits: []const coldef.Edit, start: usize, end_: usize) bool {
        for (edits) |e| if (start < e.end and e.start < end_) return true;
        return false;
    }

    /// The edits of the constants `cs` of `sql` of the type.
    fn constants(w: *const Rewriter, sql: []const u8, cs: []const deparse.Constant, out: *std.ArrayList(coldef.Edit)) Error!void {
        for (cs) |c| for (w.shown, 0..) |ty, k| {
            if (!std.mem.eql(u8, c.typeOf(), ty) or edited(out.items, c.start, c.end)) continue;
            if (try w.relabel(sql[c.start..c.end], k == 1)) |text| try out.append(w.a, .{ .start = c.start, .end = c.end, .text = text });
        };
    }

    /// Whether every constant that may be the label is of a known type.
    fn known(w: *const Rewriter, sql: []const u8, cs: []const deparse.Constant) Error!bool {
        for (cs) |c| if (c.typeOf().len == 0) {
            if (try w.relabel(sql[c.start..c.end], false) != null or try w.relabel(sql[c.start..c.end], true) != null) return false;
        };
        return true;
    }

    fn scope(w: *const Rewriter, of: []const u8) Error!deparse.Scope {
        const r = w.s.tableRel("main", of) orelse return .{};
        return .{ .types = .{ .s = w.s, .path = &path }, .items = try w.a.dupe(deparse.Item, &.{.{ .name = of, .attrs = w.s.columnsOf(r.oid) }}) };
    }

    /// The edits of table `name`: of its text everywhere, of its columns'
    /// DEFAULTs and generated expressions and its CHECKs (`out` has the
    /// edits of the type checks already).
    fn table(w: *const Rewriter, name: []const u8, sql: []const u8, def: coldef.Table, out: *std.ArrayList(coldef.Edit)) Error!void {
        const own = try w.a.dupe(coldef.Edit, out.items);
        var more: std.ArrayList(coldef.Edit) = .empty;
        try w.plain(sql, &more);
        const sc = try w.scope(name);
        for (def.columns, 0..) |col, i| for (col.clauses) |c| {
            var cs = sc;
            if (c.kind == int.TK.DEFAULT and sc.items.len > 0 and i < sc.items[0].attrs.len) cs.as_type = sc.items[0].attrs[i].type_oid;
            try w.clause(name, sql, c, own, cs, &more);
        };
        for (def.constraints) |c| try w.clause(name, sql, c, own, sc, &more);
        for (more.items) |e| if (!edited(own, e.start, e.end)) try out.append(w.a, e);
    }

    fn clause(w: *const Rewriter, name: []const u8, sql: []const u8, c: coldef.Clause, own: []const coldef.Edit, sc: deparse.Scope, out: *std.ArrayList(coldef.Edit)) Error!void {
        if (edited(own, c.start, c.end) or !try w.suspect(sql, c.start, c.end, out.items)) return;
        // The expression: after the name, in the parentheses (a DEFAULT's
        // may have none).
        var from = c.start;
        if (c.name) |n| from = std.mem.indexOfPos(u8, sql, from, n).? + n.len;
        const word: ?usize = if (c.kind == int.TK.DEFAULT) std.ascii.findIgnoreCasePos(sql, from, "DEFAULT").? + "DEFAULT".len else std.mem.indexOfScalarPos(u8, sql, from, '(');
        const cs = try deparse.exprConstants(w.a, sql, word orelse return, sc);
        if (cs) |x| if (try w.known(sql, x)) return w.constants(sql, x, out);
        return w.refuse("table", name);
    }

    /// The edits of a view, an index (of table `tbl`) or a trigger.
    fn object(w: *const Rewriter, kind: []const u8, name: []const u8, tbl: []const u8, sql: []const u8, out: *std.ArrayList(coldef.Edit)) Error!void {
        try w.plain(sql, out);
        if (!try w.suspect(sql, 0, sql.len, out.items)) return;
        const cs = if (std.mem.eql(u8, kind, "view"))
            try deparse.viewConstants(w.a, sql, cfuncs.ViewCtx{ .a = w.a, .s = w.s, .p = &path, .db = "main" }, cfuncs.viewSource, .{ .s = w.s, .path = &path })
        else if (std.mem.eql(u8, kind, "index"))
            try deparse.indexConstants(w.a, sql, try w.scope(tbl))
        else
            null;
        if (cs) |x| if (try w.known(sql, x)) return w.constants(sql, x, out);
        // A text beyond deparse.zig: safe where it reads nothing of the
        // type.
        if (w.reads(sql)) return w.refuse(kind, name);
    }

    /// Whether `sql` names a relation with a column of the type.
    fn reads(w: *const Rewriter, sql: []const u8) bool {
        for (w.s.rels) |r| for (w.s.columnsOf(r.oid)) |at| {
            if (at.type_oid != w.t.oid and at.type_oid != w.t.array) continue;
            if (std.ascii.findIgnoreCase(sql, r.sqlite_name) != null) return true;
        };
        return false;
    }

    /// The label is in a text where it cannot be told from another string.
    fn refuse(w: *const Rewriter, kind: []const u8, name: []const u8) Error {
        return w.ps.failFields(0, .of("0A000"), .{
            .message = try std.fmt.allocPrint(w.a, "xqlite: cannot rename enum label \"{s}\" in the definition of {s} \"{s}\"", .{ w.renamed.?[0], kind, name }),
            .hint = try std.fmt.allocPrint(w.a, "Drop the {s}, rename the value and create it again.", .{kind}),
        });
    }

    /// Write the texts of the objects but the tables `done`; the tables
    /// whose texts (or those of their indexes) changed.
    fn objects(w: *const Rewriter, d: *ddl.Ddl, done: []const []const u8, changed: *std.ArrayList([]const u8)) Error!bool {
        const p = w.ps.p.?;
        const Row = struct { kind: []const u8, name: []const u8, tbl: []const u8, sql: [:0]const u8 };
        var rows: std.ArrayList(Row) = .empty;
        {
            var q = catalog.Query.initFmt(p.db, "SELECT type, name, tbl_name, sql FROM main." ++ int.LEGACY_SCHEMA_TABLE ++ " WHERE sql IS NOT NULL", &.{}) catch return error.Failed;
            defer q.deinit();
            while (q.step() catch return error.Failed) try rows.append(w.a, .{
                .kind = try w.a.dupe(u8, api.columnText(q.v, 0) orelse ""),
                .name = try w.a.dupe(u8, api.columnText(q.v, 1) orelse ""),
                .tbl = try w.a.dupe(u8, api.columnText(q.v, 2) orelse ""),
                .sql = try w.a.dupeSentinel(u8, api.columnText(q.v, 3) orelse "", 0),
            });
        }
        var wrote = false;
        for (rows.items) |r| {
            var edits: std.ArrayList(coldef.Edit) = .empty;
            var sql: []const u8 = r.sql;
            if (std.mem.eql(u8, r.kind, "table")) {
                if (indexOf(done, r.name) != null) continue;
                const tab = build.findTable(p.db, r.name, catalog.main_schema) orelse continue;
                if (!tab.isOrdinary()) continue;
                const t = try alter.target(d, tab);
                try w.table(r.name, t.sql, t.def, &edits);
            } else {
                // A view's display text (render.zig) is of the query it
                // was written with: it is left out.
                if (std.mem.eql(u8, r.kind, "view")) sql = try render.withoutDisplay(w.a, r.sql);
                try w.object(r.kind, r.name, r.tbl, sql, &edits);
            }
            if (edits.items.len == 0) continue;
            const new = coldef.apply(w.a, sql, edits.items) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
            build.nestedParse(p, "UPDATE main." ++ int.LEGACY_SCHEMA_TABLE ++ " SET sql = %Q WHERE type = %Q AND name = %Q", &.{ .{ .str = new }, .{ .str = r.kind }, .{ .str = r.name } });
            if (p.n_err > 0) return error.Failed;
            wrote = true;
            // (A view has no index.)
            if (!std.mem.eql(u8, r.kind, "view") and indexOf(changed.items, r.tbl) == null) try changed.append(w.a, r.tbl);
        }
        return wrote;
    }
};

const deparse = @import("deparse.zig");
const cfuncs = @import("catalog_funcs.zig");
const pgc = @import("pgcatalog.zig");
const render = @import("../../ir/render.zig");
const Quoted = @import("../dialect.zig").Quoted('"');
const Literal = @import("../dialect.zig").Quoted('\'');

fn indexOf(list: []const []const u8, v: []const u8) ?usize {
    for (list, 0..) |x, i| if (std.mem.eql(u8, x, v)) return i;
    return null;
}

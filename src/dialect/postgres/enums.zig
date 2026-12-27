//! PostgreSQL's enum types: CREATE TYPE name AS ENUM ('a', 'b' ...),
//! ALTER TYPE name ADD VALUE [IF NOT EXISTS] 'c' [BEFORE | AFTER 'a'],
//! ALTER TYPE name RENAME VALUE 'a' TO 'z', DROP TYPE [IF EXISTS] name.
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
//! xq_pg_enum_in(x, labels, type), an error for what is no label.
//!
//! Values compare and sort in the order of the labels: overload.zig puts
//! the type's collation on the operand of a comparison, the term of an
//! ORDER BY and the argument of min() and max() (greatest() and least()
//! are xq_pg_enum_greatest() ...). Its name says the type and its labels,
//!
//!     xq_pg_enum:mood:sad,ok,happy
//!
//! (what is no lower case letter, digit, `_`, `-` or not ASCII as %xx, as
//! names of collations are of any case), so that it means the same in the
//! schema's text wherever it is read. The column and its indexes stay
//! TEXT of no collation: an index finds a value but gives no order.
//! ALTER TYPE writes the collation (and the casts to the type) again in
//! the schema's text; labels keep their order, so an index made by it
//! stays right.
//!
//! Known differences: a type is of no schema but public; RENAME VALUE
//! leaves a label compared with = in the text of a view, a CHECK or an
//! index, and in a DEFAULT; arrays of an enum compare as text.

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
    dfunc.scalar(greatest_name, -1, .{ .deterministic = true }, dfunc.bind(extremeFunc, .{std.math.Order.gt})),
    dfunc.scalar(least_name, -1, .{ .deterministic = true }, dfunc.bind(extremeFunc, .{std.math.Order.lt})),
};

/// greatest(a, b ...) and least() of an enum's values: the name of its
/// collation, then the values.
pub const greatest_name = "xq_pg_enum_greatest";
pub const least_name = "xq_pg_enum_least";

// ================================================================= order

pub const collation_prefix = "xq_pg_enum:";

/// An enum type of a value.
pub const Enum = struct {
    name: []const u8,
    /// A JSON array.
    labels: []const u8,

    pub fn collation(t: Enum, a: Allocator) error{OutOfMemory}![:0]const u8 {
        return collationName(a, t.name, try parse(a, t.labels));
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

fn collationName(a: Allocator, name: []const u8, list: []const []const u8) error{OutOfMemory}![:0]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, collation_prefix);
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

fn order(name: []const u8, x: []const u8, y: []const u8) std.math.Order {
    if (std.mem.eql(u8, x, y)) return .eq;
    const o = std.math.order(position(name, x), position(name, y));
    return if (o == .eq) std.mem.order(u8, x, y) else o;
}

fn position(name: []const u8, v: []const u8) usize {
    if (name.len < collation_prefix.len) return 0;
    const rest = name[collation_prefix.len..];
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
    var best: ?*dfunc.Mem = null;
    for (argv[1..]) |m| {
        if (dfunc.isNull(m)) continue;
        if (best) |b| if (order(name, dfunc.text(ctx, m) orelse "", dfunc.text(ctx, b) orelse "") != want) continue;
        best = m;
    }
    if (best) |b| api.resultValue(ctx, b) else api.resultNull(ctx);
}

test "enum collations" {
    const a = std.testing.allocator;
    const n = try collationName(a, "Mood", &.{ "sad", "A,b", "a", "É:%" });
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
            x.expr = try collated(c, t, x.expr.?);
            changed = true;
        }
        return changed;
    }
    const t = pair(c, l, r) orelse return false;
    try literals(c, t, &.{ l, r });
    if (!ordered) return false;
    e.left = try collated(c, t, l);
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
    if (e.op != TK.BETWEEN) return false;
    e.left = try collated(c, t, x);
    return true;
}

/// min(x), max(x), greatest(x, y ...), least(x, y ...).
pub fn call(c: *Ctx, e: *Expr, n: []const u8, items: []int.ExprListItem) Error2!bool {
    const eql = std.mem.eql;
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
    try c.toCall(e, f, xs);
    return true;
}

/// The enum type of `x`, a value of a column, a cast ...
pub fn ofExpr(c: *const Ctx, x: *const Expr) ?Enum {
    return ofType(c.p.db, x.xq_type);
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
    return std.ascii.startsWithIgnoreCase(z, collation_prefix);
}

/// The string literals among `xs` are labels of `t` (or the + of `x IN
/// ('a')`, `x = +'a'`), else PostgreSQL's error, of the statement even
/// where no row meets it.
fn literals(c: *Ctx, t: Enum, xs: []const *Expr) Error2!void {
    for (xs) |x| {
        const lit = if (x.op == TK.UPLUS and x.left != null) x.left.? else x;
        if (lit.op != TK.STRING) continue;
        if (indexOf(try parse(c.p.arena, t.labels), lit.token()) != null) continue;
        return c.failFields(lit, .of("22P02"), .{ .message = try std.fmt.allocPrint(c.p.arena, "invalid input value for enum {s}: \"{s}\"", .{ t.name, lit.token() }) });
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
    const f = try tree.new(a, tree.Func, .{ .name = .{ .text = "xq_pg_enum_in", .pos = x.pos }, .args = args });
    const in = try tree.expr(a, x.pos, x.end, .{ .func = f });
    return tree.expr(a, x.pos, x.end, .{ .cast = .{ .e = in, .target_type = try a.dupe(u8, t.name), .mode = .{ .affinity = "TEXT" } } });
}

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

/// The CHECK of a column `col` of enum type `ty`: one of the labels.
pub fn check(a: Allocator, col: *tree.Expr, ty: types.TypeName) error{OutOfMemory}!tree.ColConstraint {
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
    const t = dfunc.text(ctx, argv[2]) orelse "";
    var buf: [256]u8 = undefined;
    api.resultErrorState(ctx, .of("22P02"), std.fmt.bufPrint(&buf, "invalid input value for enum {s}: \"{s}\"", .{ t[0..@min(t.len, 64)], x[0..@min(x.len, 100)] }) catch "invalid input value for enum");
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

/// The columns of type `name` (of its arrays with `arrays`): (table,
/// column) of main.
fn columnsOf(ps: *Parser, name: []const u8, arrays: bool) Error![]const [2][]const u8 {
    const p = ps.p.?;
    var out: std.ArrayList([2][]const u8) = .empty;
    if (!catalog.exists(p.db, catalog.main_schema)) return out.items;
    var q = catalog.Query.initFmt(p.db, "SELECT tbl, col FROM main.xq_catalog WHERE key=%Q AND (value=%Q OR (%d AND value=%Q)) ORDER BY tbl, col", &.{
        .{ .str = catalog.Key.decl_type }, .{ .str = name }, .{ .int = @intFromBool(arrays) }, .{ .str = try std.fmt.allocPrint(ps.arena, "{s}[]", .{name}) },
    }) catch return error.Failed;
    defer q.deinit();
    while (q.step() catch return error.Failed) {
        try out.append(ps.arena, .{
            try ps.arena.dupe(u8, api.columnText(q.v, 0) orelse ""),
            try ps.arena.dupe(u8, api.columnText(q.v, 1) orelse ""),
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
    if (ps.c.eatKw("cascade")) return ps.c.failState(ps.c.prev().start, .of("0A000"), "xqlite: DROP TYPE ... CASCADE is not supported", .{});
    _ = ps.c.eatKw("restrict");
    try end(ps);
    const p = ps.p.?;
    try ps.readSchema();
    for (names.items) |n| {
        if (try labels(p.db, ps.arena, n.text) == null) {
            if (!if_exists) return ps.c.failState(n.pos, .of("42704"), "type \"{s}\" does not exist", .{n.text});
            ddl.notice(p, "00000", "type \"{s}\" does not exist, skipping", .{n.text});
            continue;
        }
        const cols = try columnsOf(ps, n.text, true);
        if (cols.len > 0) return ps.failFields(n.pos, .of("2BP01"), .{
            .message = try std.fmt.allocPrint(ps.arena, "cannot drop type {s} because other objects depend on it", .{n.text}),
            .detail = try std.fmt.allocPrint(ps.arena, "column {s} of table {s} depends on type {s}", .{ cols[0][1], ddl.shown(p.db, cols[0][0]), n.text }),
            .hint = "Use DROP ... CASCADE to drop the dependent objects too.",
        });
        catalog.codeSet(p, catalog.main_schema, "", n.text, key, null);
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
    const json = try labels(p.db, ps.arena, name.text) orelse return ps.c.failState(name.pos, .of("42704"), "type \"{s}\" does not exist", .{name.text});
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(ps.arena, try parse(ps.arena, json));
    var renamed: ?[2][]const u8 = null;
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
    } else if (ps.c.eatKw("rename")) {
        if (ps.c.eatKw("to")) return ps.c.failState(ps.c.prev().start, .of("0A000"), "xqlite: ALTER TYPE ... RENAME TO is not supported", .{});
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
    } else return ps.c.failState(ps.c.peek().start, .of("0A000"), "xqlite: this ALTER TYPE is not supported (ADD VALUE, RENAME VALUE)", .{});
    const new_json = try jsonOf(ps.arena, list.items);
    catalog.codeSet(p, catalog.main_schema, "", name.text, key, new_json);
    // The CHECK of each column of the type, written again (and the rows'
    // values renamed).
    const ty: types.TypeName = .{ .name = name.text, .pos = name.pos, .labels = new_json };
    const cname = try checkName(ps.arena, name.text);
    // By table (columnsOf() is in their order): one edit of each, the
    // schema read again once, then (the new CHECKs holding) the rows
    // renamed, one UPDATE of each table.
    const cols = try columnsOf(ps, name.text, false);
    var d: ddl.Ddl = .init(p, ps.c.sql);
    var updates: std.ArrayList([:0]const u8) = .empty;
    var wrote = false;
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
            const cdef = t.def.columns[@intCast(icol)];
            for (cdef.clauses) |c| if (c.named(ps.arena, cname) catch false) try edits.append(ps.arena, coldef.remove(c));
            const names = try ps.arena.alloc(Name, 1);
            names[0] = .{ .text = tc[1], .pos = name.pos };
            const col = try tree.expr(ps.arena, name.pos, name.pos, .{ .column = names });
            var r = d.l.renderer();
            try r.colConstraint(try check(ps.arena, col, ty));
            try edits.append(ps.arena, .{ .start = cdef.end, .end = cdef.end, .text = try r.text() });
            if (renamed) |rn| {
                const q: Quoted = .{ .z = tc[1] };
                const old: Literal = .{ .z = rn[0] };
                if (set.items.len > 0) try set.appendSlice(ps.arena, ", ");
                if (where.items.len > 0) try where.appendSlice(ps.arena, " OR ");
                try set.print(ps.arena, "{f} = CASE WHEN {f} = {f} THEN {f} ELSE {f} END", .{ q, q, old, Literal{ .z = rn[1] }, q });
                try where.print(ps.arena, "{f} = {f}", .{ q, old });
            }
        }
        if (try alter.writeText(&d, t, edits.items)) wrote = true;
        if (set.items.len > 0) try updates.append(ps.arena, try std.fmt.allocPrintSentinel(ps.arena, "UPDATE {f}.{f} SET {s} WHERE {s}", .{ Quoted{ .z = t.schema }, Quoted{ .z = tab.name }, set.items, where.items }, 0));
    }
    const reindex = try rewriteText(ps, name.text, json, new_json, renamed);
    if (wrote or reindex != null) try alter.reload(&d, catalog.schemaIndex(p, catalog.main_schema) orelse return error.Failed);
    // The conditions of the indexes are of the new label before the rows
    // are: their entries made by them first.
    if (renamed != null) for (reindex orelse &.{}) |t| {
        catalog.codeExec(p, 0, try std.fmt.allocPrintSentinel(ps.arena, "REINDEX main.{f}", .{Quoted{ .z = t }}, 0));
    };
    for (updates.items) |u| catalog.codeExec(p, 0, u);
    build.changeCookie(p, 0);
}

/// The type `name`, of labels `old`, in the text of the schema (its
/// collation, the casts to it) written with the labels `new`, `renamed`
/// one of them: the tables that text is of (of a view, the view), null
/// if there is none.
fn rewriteText(ps: *Parser, name: []const u8, old: []const u8, new: []const u8, renamed: ?[2][]const u8) Error!?[]const []const u8 {
    const p = ps.p.?;
    const a = ps.arena;
    const was: Enum = .{ .name = name, .labels = old };
    const is: Enum = .{ .name = name, .labels = new };
    var pairs: std.ArrayList([2][]const u8) = .empty;
    if (renamed) |rn| {
        // xq_pg_enum_in('ok', labels, type): the literal first.
        for ([_][]const u8{ "xq_pg_enum_in(", "xq_pg_enum_in((" }) |f| try pairs.append(a, .{
            try std.fmt.allocPrint(a, "{s}{f}, {f}, {f})", .{ f, Literal{ .z = rn[0] }, Literal{ .z = old }, Literal{ .z = name } }),
            try std.fmt.allocPrint(a, "{s}{f}, {f}, {f})", .{ f, Literal{ .z = rn[1] }, Literal{ .z = new }, Literal{ .z = name } }),
        });
    }
    try pairs.append(a, .{
        try std.fmt.allocPrint(a, "{f}, {f})", .{ Literal{ .z = old }, Literal{ .z = name } }),
        try std.fmt.allocPrint(a, "{f}, {f})", .{ Literal{ .z = new }, Literal{ .z = name } }),
    });
    for ([_]u8{ '"', '\'' }) |q| try pairs.append(a, .{
        try std.fmt.allocPrint(a, "{c}{s}{c}", .{ q, try was.collation(a), q }),
        try std.fmt.allocPrint(a, "{c}{s}{c}", .{ q, try is.collation(a), q }),
    });
    var tables: std.ArrayList([]const u8) = .empty;
    for (pairs.items) |pr| {
        var q = catalog.Query.initFmt(p.db, "SELECT DISTINCT tbl_name FROM main." ++ int.LEGACY_SCHEMA_TABLE ++ " WHERE instr(sql,%Q)", &.{.{ .str = pr[0] }}) catch return error.Failed;
        defer q.deinit();
        var any = false;
        while (q.step() catch return error.Failed) {
            any = true;
            const t = api.columnText(q.v, 0) orelse continue;
            if (indexOf(tables.items, t) == null) try tables.append(a, try a.dupe(u8, t));
        }
        if (any) build.nestedParse(p, "UPDATE main." ++ int.LEGACY_SCHEMA_TABLE ++ " SET sql = replace(sql,%Q,%Q) WHERE instr(sql,%Q)", &.{
            .{ .str = pr[0] }, .{ .str = pr[1] }, .{ .str = pr[0] },
        });
    }
    if (p.n_err > 0) return error.Failed;
    if (tables.items.len == 0) return null;
    // A view has no index.
    var out: std.ArrayList([]const u8) = .empty;
    for (tables.items) |t| if (build.findTable(p.db, t, catalog.main_schema)) |tab| {
        if (tab.isOrdinary()) try out.append(a, t);
    };
    return out.items;
}

const Quoted = @import("../dialect.zig").Quoted('"');
const Literal = @import("../dialect.zig").Quoted('\'');

fn indexOf(list: []const []const u8, v: []const u8) ?usize {
    for (list, 0..) |x, i| if (std.mem.eql(u8, x, v)) return i;
    return null;
}

//! PostgreSQL's bytea: its text input (byteain()), and the string
//! literals of no type of their own that a bytea makes one (unknown in
//! PostgreSQL): stored into a bytea column, compared with a bytea, in one
//! list with one, `||` one.
//!
//! A literal is made the blob constant of its bytes in place, when the
//! statement is compiled, so that an index of the column is used, nothing
//! is read again for a row, and what the schema keeps (ddltype.zig brings
//! the constant back to the tree: a CHECK, an index's WHERE, a view) is
//! an X'..' every version and sqlite3 read. A text that has a type (a
//! column, a cast, upper(x)) is no bytea, as in PostgreSQL: an error, not
//! a comparison of a text with a blob that is never true.
//!
//! An array keeps its elements as text, a bytea in hex: a literal of a
//! bytea[] is written so (arrayLiteral()), an element taken from one is its
//! bytes again: a subscript by the code it is told (array.Code.blob), a row
//! of unnest() by xq_pg_bytea(x), the engine function of byteain() (the
//! schema calls it: its meaning is fixed, docs/extension.md).
//!
//! bytea || bytea is CAST(a || b AS BLOB): SQLite's || of two blobs is
//! their bytes as a text.

const std = @import("std");
const typing = @import("../../sql/typing.zig");
const int = @import("../../sql/sqlite_int.zig");
const expr_mod = @import("../../sql/expr.zig");
const operand = @import("operand.zig");
const operators = @import("operators.zig");
const dfunc = @import("../func.zig");
const array = @import("array.zig");
const api = @import("../../vdbe/api.zig");
const vi = @import("../../vdbe/vdbe_int.zig");
const simd = @import("xqlite_base").simd;
const pgbytea = @import("pgtext").bytea;

const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const Error = typing.Error;
const logical = operand.logical;

/// byteain() (pkg/pgtext).
pub fn input(a: std.mem.Allocator, z: []const u8) error{OutOfMemory}!pgbytea.Input {
    return pgbytea.input(a, z, simd.hexDecodeBlocks);
}

/// The text of a bytea[] with its elements in hex (pkg/pgtext).
pub fn arrayInput(a: std.mem.Allocator, z: []const u8) error{OutOfMemory}!pgbytea.ArrayInput {
    return pgbytea.arrayInput(a, z, simd.hexDecodeBlocks);
}

const det: dfunc.Options = .{ .deterministic = true };

/// xq_pg_bytea(x): text x read by byteain(); a blob as it is.
pub const engine_functions = [_]int.FuncDef{dfunc.scalar("xq_pg_bytea", 1, det, byteaFunc)};

fn byteaFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem) void {
    const m = argv[0];
    switch (api.valueType(m)) {
        vi.SQLITE_NULL => api.resultNull(ctx),
        vi.SQLITE_BLOB => api.resultBlob(ctx, api.valueBlob(m) orelse "", .transient),
        else => resultText(ctx, api.valueText(m) orelse return api.resultErrorNomem(ctx)),
    }
}

/// The bytea that text `z` is made the result of `ctx`.
pub fn resultText(ctx: *dfunc.Context, z: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    switch (input(arena.allocator(), z) catch return api.resultErrorNomem(ctx)) {
        .bytes => |b| api.resultBlob(ctx, b, .transient),
        .failed => |f| api.resultErrorState(ctx, .{ .sqlstate = f.state }, f.msg),
    }
}

// ============================================================== literals

/// `x` without the + the core puts before the one item of `y IN (x)`.
fn bare(x: *Expr) *Expr {
    return if (x.op == TK.UPLUS and x.left != null) x.left.? else x;
}

/// String literal `x`, met by a bytea, made its bytes in place; whether
/// it was one. Fails the statement if byteain() does not read it.
pub fn literal(c: *Ctx, x_arg: *Expr) Error!bool {
    const x = bare(x_arg);
    if (x.op != TK.STRING) return false;
    const a = c.p.arena;
    switch (try input(a, x.token())) {
        .failed => |f| return c.failFields(x, .{ .sqlstate = f.state }, .{ .message = f.msg }),
        .bytes => |b| {
            x.op = TK.BLOB;
            x.u = .{ .token = try std.fmt.allocPrintSentinel(a, "x'{x}'", .{b}, 0) };
            x.xq_type = typing.plain(.bytes);
            x_arg.xq_type = x.xq_type;
            // A choice by type, as an exact numeric is: the untyped text
            // of a view of another dialect keeps the string.
            c.p.xq_exact_numeric = true;
            return true;
        },
    }
}

/// String literal `x`, met by a bytea[], with its elements in hex, in
/// place (a text no array is left to the array's input to fail).
pub fn arrayLiteral(c: *Ctx, x: *Expr) Error!void {
    if (x.op != TK.STRING) return;
    switch (try arrayInput(c.p.arena, x.token())) {
        .text => |z| x.u = .{ .token = try c.p.arena.dupeSentinel(u8, z, 0) },
        .failed => |f| return c.failFields(x, .{ .sqlstate = f.state }, .{ .message = f.msg }),
        .malformed => {},
    }
}

/// Column `x` of the rows of unnest(bytea[]), whose value is text: its
/// bytes (overload() of a column srftype.zig typed).
pub fn unnested(c: *Ctx, x: *Expr) Error!bool {
    if (logical(c, x) != .bytes or !try @import("srftype.zig").isElement(c, x)) return false;
    try @import("repr/numeric.zig").wrapIn(c, x, "xq_pg_bytea", &.{});
    x.xq_type = typing.plain(.bytes);
    return true;
}

/// typing.Rules.assigned: value `e` stored into bytea column `name`.
pub fn assigned(c: *Ctx, e: *Expr, id: typing.TypeId, name: []const u8) Error!void {
    const to = typing.typeOf(c.p.db, id);
    const list_of = to.logical == .array and to.element == .bytes;
    if (to.logical != .bytes and !list_of) return;
    const t: []const u8 = if (list_of) blk: {
        try arrayLiteral(c, e);
        const from = operand.typeOfExpr(c, e);
        if (e.op == TK.STRING or e.op == TK.VARIABLE or from.logical != .array or !typing.isString(from.element)) return;
        break :blk "text[]";
    } else blk: {
        if (try literal(c, e)) return;
        break :blk typeName(c, e) orelse return;
    };
    return c.failFields(e, .of("42804"), .{
        .message = try std.fmt.allocPrint(c.p.arena, "column \"{s}\" is of type {s} but expression is of type {s}", .{ name, if (list_of) "bytea[]" else "bytea", t }),
        .hint = "You will need to rewrite or cast the expression.",
    });
}

/// The name of the type of `x` if it is one no bytea is compared with or
/// made of: a string's or a number's; null for a bytea, a value of no
/// type (NULL, a parameter) and one whose type the core may not know well
/// (a type kept as another's text or BLOB, a call of the engine's own).
fn typeName(c: *const Ctx, x_arg: *Expr) ?[]const u8 {
    const x = bare(x_arg);
    if (x.op == TK.STRING or x.op == TK.NULL) return null;
    if (x.op == TK.VARIABLE and !typing.isDeclared(c.p, x)) return null;
    const l = logical(c, x);
    if (!typing.isString(l) and !typing.isNumber(l) and l != .boolean) return null;
    if (operand.isCall(x)) {
        if (isOwn(x)) return null;
    }
    return @import("typing.zig").argTypeName(c, x);
}

/// Whether `x` is a bytea of a statement: of the type, and no key the
/// engine makes of another type (xq_pg_jsonb_key(j), a BLOB too).
fn isBytes(c: *const Ctx, x_arg: *Expr) bool {
    const x = bare(x_arg);
    if (logical(c, x) != .bytes) return false;
    if (!operand.isCall(x)) return true;
    return !isOwn(x) or operand.calls(x, "xq_pg_bytea") or operand.calls(x, "xq_pg_subscript_k");
}

/// Whether `x` calls a function of the engine's own (not one of
/// PostgreSQL's by the name the schema calls it: xq_postgres_sha256).
fn isOwn(x: *const Expr) bool {
    const z = x.token();
    return std.ascii.startsWithIgnoreCase(z, "xq_") and !std.ascii.startsWithIgnoreCase(z, "xq_postgres_");
}

fn mismatch(c: *Ctx, e: *Expr, op: []const u8, l: []const u8, r: []const u8) Error {
    return c.failFields(e, .of("42883"), .{
        .message = try std.fmt.allocPrint(c.p.arena, "operator does not exist: {s} {s} {s}", .{ l, op, r }),
        .hint = operators.hint(.not_exist),
    });
}

/// `l op r` (of expression `e`), one a bytea: the other, a string
/// literal, its bytes; one of another type an error. Whether a literal
/// was read.
pub fn pair(c: *Ctx, e: *Expr, op: []const u8, l: *Expr, r: *Expr) Error!bool {
    if (isBytes(c, l)) {
        if (typeName(c, r)) |t| return mismatch(c, e, op, "bytea", t);
        return literal(c, r);
    }
    if (isBytes(c, r)) {
        if (typeName(c, l)) |t| return mismatch(c, e, op, t, "bytea");
        return literal(c, l);
    }
    return false;
}

/// A comparison `e`, of rows too.
pub fn compare(c: *Ctx, e: *Expr, op: []const u8) Error!bool {
    const l = e.left orelse return false;
    const r = e.right orelse return false;
    if (l.op != TK.VECTOR or r.op != TK.VECTOR or !l.useXList() or !r.useXList()) return pair(c, e, op, l, r);
    const xs = operand.args(l);
    const ys = operand.args(r);
    var changed = false;
    if (xs.len == ys.len) for (xs, ys) |x, y| {
        if (try pair(c, x.expr.?, op, x.expr.?, y.expr.?)) changed = true;
    };
    return changed;
}

/// `x IN (...)`, `x BETWEEN a AND b`, `x IN (SELECT ...)`.
pub fn list(c: *Ctx, e: *Expr) Error!bool {
    const x = e.left orelse return false;
    if (!e.useXList()) {
        const l = (e.x.select orelse return false).e_list orelse return false;
        if (l.len() != 1 or !isBytes(c, x)) return false;
        const y = l.at(0).expr.?;
        const t = if (y.op == TK.STRING) "text" else typeName(c, y) orelse return false;
        return mismatch(c, e, "=", "bytea", t);
    }
    const items = operand.args(e);
    if (e.op == TK.BETWEEN) {
        if (items.len != 2) return false;
        const a = try pair(c, e, ">=", x, items[0].expr.?);
        return try pair(c, e, "<=", x, items[1].expr.?) or a;
    }
    // Of one common type.
    const any = isBytes(c, x) or for (items) |i| {
        if (isBytes(c, i.expr.?)) break true;
    } else false;
    if (!any) return false;
    var changed = try literal(c, x);
    for (items) |i| if (try pair(c, e, "=", x, i.expr.?)) {
        changed = true;
    };
    return changed;
}

/// Values of one common type (coalesce(), CASE, a compound's column) with
/// a bytea among them: the string literals their bytes.
pub fn common(c: *Ctx, xs: []const *Expr) Error!bool {
    for (xs) |x| {
        if (isBytes(c, x)) break;
    } else return false;
    var changed = false;
    for (xs) |x| {
        if (try literal(c, x)) changed = true;
    }
    return changed;
}

/// common() of the arguments of coalesce() ...
pub fn commonItems(c: *Ctx, of: []int.ExprListItem) Error!bool {
    for (of) |i| {
        if (isBytes(c, i.expr.?)) break;
    } else return false;
    var changed = false;
    for (of) |i| {
        if (try literal(c, i.expr.?)) changed = true;
    }
    return changed;
}

/// CASE: its results of one common type, and its base with each WHEN value,
/// as `base = value` (`isResult(n, i)`: whether item `i` of `n` is a
/// result).
pub fn case(c: *Ctx, e: *Expr, isResult: fn (usize, usize) bool) Error!bool {
    if (!e.useXList()) return false;
    const of = operand.args(e);
    var changed = false;
    const results = try c.p.arena.alloc(*Expr, of.len);
    var n: usize = 0;
    for (of, 0..) |i, k| if (isResult(of.len, k)) {
        results[n] = i.expr.?;
        n += 1;
    } else if (e.left) |base| {
        if (try pair(c, e, "=", base, i.expr.?)) changed = true;
    };
    return try common(c, results[0..n]) or changed;
}

/// Bytea `x` made its text (byteaout(), not SQLite's text of the bytes) in
/// place, by the function that writes an array's elements.
pub fn asText(c: *Ctx, x: *Expr) Error!bool {
    if (!isBytes(c, x)) return false;
    const code: array.Code = .{ .elem = .bytea };
    c.p.xq_exact_numeric = true; // As in literal().
    try @import("repr/numeric.zig").wrapIn(c, x, "xq_pg_elem", &.{try operand.int32(c, @intCast(code.encode()))});
    x.xq_type = typing.plain(.text);
    return true;
}

/// CAST(x AS BLOB) of a text: byteain(x). (The text the schema keeps has
/// the CAST, SQLite's bytes of the text: ddltype.zig does not bring this
/// call back, so that what a DEFAULT or a CHECK means stays.) One that an
/// index of the table has stays the CAST too: it is the index's key, what
/// ON CONFLICT names and WHERE looks up.
pub fn cast(c: *Ctx, e: *Expr) Error!bool {
    const x = e.left orelse return false;
    if (!e.useUToken() or !std.ascii.eqlIgnoreCase(e.token(), "BLOB") or logical(c, e) != .bytes) return false;
    if (x.op == TK.CONCAT or !typing.isString(logical(c, x)) or operand.isCall(x) and isOwn(x)) return false;
    if (indexed(x)) return false;
    const id = e.xq_type;
    try c.toCall(e, "xq_pg_bytea", &.{x});
    e.xq_type = id;
    return true;
}

/// Whether an index of the table `x` reads has CAST(x AS BLOB) in its keys
/// or its WHERE.
fn indexed(x: *const Expr) bool {
    const col = columnOf(x) orelse return false;
    var index = (col.y.tab orelse return false).index;
    while (index) |i| : (index = i.next) {
        if (hasCast(i.part_idx_where, x, col.i_table)) return true;
        if (i.col_expr) |l| for (l.items.items) |k| if (hasCast(k.expr, x, col.i_table)) return true;
    }
    return false;
}

/// A column that `x` reads.
fn columnOf(x: *const Expr) ?*const Expr {
    if (x.op == TK.COLUMN) return x;
    if (x.flags.TokenOnly or x.flags.Leaf) return null;
    if (x.left) |l| if (columnOf(l)) |c| return c;
    if (x.right) |r| if (columnOf(r)) |c| return c;
    if (x.useXList()) if (x.x.list) |l| for (l.items.items) |i| if (columnOf(i.expr orelse continue)) |c| return c;
    return null;
}

/// Whether CAST(x AS BLOB) is in `e_arg`, an expression of an index of the
/// table that is cursor `cursor` in `x`.
fn hasCast(e_arg: ?*const Expr, x: *const Expr, cursor: i32) bool {
    const e = e_arg orelse return false;
    if (e.flags.TokenOnly or e.flags.Leaf) return false;
    if (e.op == TK.CAST and std.ascii.eqlIgnoreCase(e.token(), "BLOB") and expr_mod.compare(null, x, e.left, cursor) == 0) return true;
    if (hasCast(e.left, x, cursor) or hasCast(e.right, x, cursor)) return true;
    if (e.useXList()) if (e.x.list) |l| for (l.items.items) |i| if (hasCast(i.expr, x, cursor)) return true;
    return false;
}

/// `a || b` of a bytea and a bytea or a literal: CAST(a || b AS BLOB), in
/// place; of a bytea and a text, that of its text.
pub fn concat(c: *Ctx, e: *Expr) Error!bool {
    const l = e.left.?;
    const r = e.right.?;
    if (!isBytes(c, l) and !isBytes(c, r)) return false;
    if (!try literal(c, l)) _ = try literal(c, r);
    for ([_]*Expr{ l, r }) |x| {
        if (isBytes(c, x)) continue;
        if (x.op == TK.VARIABLE and !typing.isDeclared(c.p, x)) continue;
        if (x.op == TK.NULL) continue;
        const t = typeName(c, x) orelse return false;
        const mine = isBytes(c, l);
        if (!typing.isString(logical(c, x))) return if (mine) mismatch(c, e, "||", "bytea", t) else mismatch(c, e, "||", t, "bytea");
        return asText(c, if (mine) l else r);
    }
    try asBlob(c, e);
    return true;
}

/// Make `e` CAST(e AS BLOB), in place.
fn asBlob(c: *Ctx, e: *Expr) Error!void {
    c.p.xq_exact_numeric = true; // As in literal().
    const inner = try c.p.arena.create(Expr);
    inner.* = e.*;
    inner.xq_type = typing.plain(.text);
    const x = try expr_mod.pExpr(c.p, TK.CAST, inner, null);
    x.u = .{ .token = try c.p.arena.dupeSentinel(u8, "BLOB", 0) };
    x.xq_type = typing.plain(.bytes);
    x.w = inner.w;
    x.flags.set(inner.flags.only(.{ .InnerON = true, .OuterON = true }));
    e.* = x.*;
}

/// The functions whose first argument is a bytea.
const signatures = std.StaticStringMap(void).initComptime(.{
    .{"encode"}, .{"sha224"}, .{"sha256"}, .{"sha384"}, .{"sha512"},
});

/// Call `e` of `n`: the string literal argument of encode(), sha256() ...;
/// `y LIKE 'x'`; string_agg(y, 'x'), a bytea.
pub fn call(c: *Ctx, e: *Expr, n: []const u8, items: []int.ExprListItem) Error!bool {
    if (items.len == 0) return false;
    if (signatures.has(n)) return literal(c, items[0].expr.?);
    if (std.mem.eql(u8, n, "xq_like") and items.len >= 2) return common(c, &.{ items[0].expr.?, items[1].expr.? });
    if (std.mem.eql(u8, n, "string_agg") and items.len == 2 and isBytes(c, items[0].expr.?)) {
        _ = try literal(c, items[1].expr.?);
        if (typeName(c, items[1].expr.?) != null) return false;
        try asBlob(c, e);
        return true;
    }
    return false;
}

/// `x op ANY (a)`: a literal `x` of a bytea[] its bytes, a literal `a` of a
/// bytea its elements'; a text[] has no operator with a bytea.
pub fn anyOf(c: *Ctx, e: *Expr, x: *Expr, a: *Expr, op: ?array.AnyOp) Error!void {
    const t = operand.typeOfExpr(c, a);
    if (t.logical == .array and t.element == .bytes) _ = try literal(c, x);
    if (!isBytes(c, x)) return;
    try arrayLiteral(c, a);
    if (a.op != TK.STRING and t.logical == .array and typing.isString(t.element)) return mismatch(c, e, switch (op orelse .eq) {
        .ne => "<>",
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
        else => "=",
    }, "bytea", "text");
}

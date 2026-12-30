//! The types PostgreSQL gives the parameters of a statement whose type the
//! client did not declare (parse_param.c's variable parameters, resolved
//! by what each meets), which ParameterDescription tells: typing.Rules.params.
//!  - An operand of an operator takes the type the operator has for the
//!    other: `v = $1` of a varchar is text, as varchar has no operators
//!    of its own (operatorType()).
//!  - A value of CASE, coalesce(), greatest(), a compound's column takes
//!    the common type of the others, a varchar staying one.
//!  - A condition is a boolean, LIMIT and OFFSET a bigint.
//!  - An argument of a function takes that of the function's signature,
//!    where the name and the number of arguments leave one (signatures).
//! What is left (a comparison with an enum, an array) the core and
//! overload.zig type; a parameter of no type is text.

const std = @import("std");
const typing = @import("../../sql/typing.zig");
const ctypes = @import("../../sql/types.zig");
const int = @import("../../sql/sqlite_int.zig");
const operand = @import("operand.zig");

const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const TypeId = typing.TypeId;
const Oom = error{OutOfMemory};
const eql = std.mem.eql;

/// The type of an operator's operand that meets one of type `id`: text
/// for a varchar.
pub fn operatorType(c: *Ctx, id: TypeId) Oom!TypeId {
    const t = typing.typeOf(c.p.db, id);
    return switch (t.logical) {
        .varchar => typing.plain(.text),
        .array => if (t.element == .varchar) c.make((ctypes.Type{ .logical = .text }).arrayOf()) else id,
        else => bare(c, id),
    };
}

/// Type `id` without the length, precision of a column (a value computed
/// has no typmod); a numeric keeps its scale and a character(n) its
/// length, by which they are shown.
pub fn bare(c: *Ctx, id: TypeId) Oom!TypeId {
    const t = typing.typeOf(c.p.db, id);
    return switch (t.logical) {
        .varchar => if (t.length == null) id else c.make(.{ .logical = .varchar }),
        .numeric => if (t.precision == null) id else c.make(.{ .logical = .numeric, .scale = t.scale }),
        else => id,
    };
}

/// Whether `e` is a parameter of no type yet.
fn open(e: *const Expr) bool {
    const x = typing.peel(e);
    return x.op == TK.VARIABLE and x.xq_type == typing.unknown;
}

fn give(c: *Ctx, e: *Expr, id: TypeId) Oom!void {
    try typing.bindParam(c.p, typing.peel(e), id);
}

/// `a op b`, one a parameter.
fn pair(c: *Ctx, a: *Expr, b: *Expr) Oom!void {
    if (open(a)) {
        if (b.xq_type != typing.unknown) try give(c, a, try operatorType(c, b.xq_type));
    } else if (open(b)) {
        if (a.xq_type != typing.unknown) try give(c, b, try operatorType(c, a.xq_type));
    }
}

/// The rows (a, b) and ($1, $2).
fn vectors(c: *Ctx, l: *Expr, r: *Expr) Oom!bool {
    if (l.op != TK.VECTOR or r.op != TK.VECTOR or !l.useXList() or !r.useXList()) return false;
    const xs = operand.args(l);
    const ys = operand.args(r);
    if (xs.len == ys.len) for (xs, ys) |x, y| try pair(c, x.expr.?, y.expr.?);
    return true;
}

/// Values of one common type: the parameters among `xs` of that of the
/// others (select_common_type()).
fn common(c: *Ctx, xs: []const *Expr) Oom!void {
    for (xs) |x| {
        if (open(x)) break;
    } else return;
    var known: std.ArrayList(typing.Operand) = .empty;
    for (xs) |x| if (!open(x)) try known.append(c.p.arena, c.operand(x));
    if (known.items.len == 0) return;
    const id = try typing.commonOf(c, known.items);
    if (id == typing.unknown) return;
    const t = try bare(c, id);
    for (xs) |x| if (open(x)) try give(c, x, t);
}

fn exprsOf(c: *Ctx, items: []const int.ExprListItem) Oom![]*Expr {
    const xs = try c.p.arena.alloc(*Expr, items.len);
    for (items, xs) |item, *x| x.* = item.expr.?;
    return xs;
}

/// typing.Rules.params: the parameters among the operands of `e`, which
/// are typed.
pub fn params(c: *Ctx, e: *Expr) Oom!void {
    switch (e.op) {
        TK.EQ, TK.NE, TK.LT, TK.LE, TK.GT, TK.GE, TK.IS, TK.ISNOT => {
            const l = e.left orelse return;
            const r = e.right orelse return;
            if (!try vectors(c, l, r)) try pair(c, l, r);
        },
        TK.CONCAT => {
            const l = e.left orelse return;
            const r = e.right orelse return;
            const x, const other = if (open(l)) .{ l, r } else if (open(r)) .{ r, l } else return;
            // text || anything; an array and jsonb have their own.
            switch (operand.logical(c, other)) {
                .array, .jsonb, .bytes => try pair(c, l, r),
                .unknown => {},
                else => try give(c, x, typing.plain(.text)),
            }
        },
        TK.BETWEEN => {
            const l = e.left orelse return;
            if (e.useXList()) for (operand.args(e)) |item| try pair(c, l, item.expr.?);
        },
        TK.IN => try in(c, e),
        TK.AND, TK.OR => {
            if (e.left) |x| if (open(x)) try give(c, x, typing.boolean);
            if (e.right) |x| if (open(x)) try give(c, x, typing.boolean);
        },
        TK.NOT => if (e.left) |x| if (open(x)) try give(c, x, typing.boolean),
        TK.LIMIT => {
            if (e.left) |x| if (open(x)) try give(c, x, typing.plain(.int8));
            if (e.right) |x| if (open(x)) try give(c, x, typing.plain(.int8));
        },
        TK.CASE => {
            if (!e.useXList()) return;
            const items = operand.args(e);
            const results = try c.p.arena.alloc(*Expr, items.len);
            var n: usize = 0;
            for (items, 0..) |item, i| {
                const x = item.expr.?;
                if (@import("overload.zig").caseResult(items.len, i)) {
                    results[n] = x;
                    n += 1;
                } else if (e.left) |base| {
                    try pair(c, base, x);
                } else if (open(x)) try give(c, x, typing.boolean);
            }
            try common(c, results[0..n]);
        },
        TK.FUNCTION, TK.AGG_FUNCTION => if (operand.isCall(e)) try call(c, e),
        else => {},
    }
}

/// `x IN (...)`: an `=` with each value, or if two or more of them name no
/// column, a comparison with an array of these, of the common type.
fn in(c: *Ctx, e: *Expr) Oom!void {
    const l = e.left orelse return;
    if (e.useXSelect()) {
        // The rows of VALUES, or a query.
        var it: ?*int.Select = e.x.select;
        while (it) |s| : (it = s.prior) {
            const list = s.e_list orelse return;
            if (l.op == TK.VECTOR and l.useXList()) {
                const xs = operand.args(l);
                if (xs.len == list.len()) for (xs, list.slice()) |x, y| try pair(c, x.expr.?, y.expr.?);
            } else if (list.len() == 1) try pair(c, l, list.at(0).expr.?);
        }
        return;
    }
    if (!e.useXList()) return;
    const items = operand.args(e);
    var n: usize = 0;
    for (items) |item| if (typing.peel(item.expr.?).op != TK.COLUMN) {
        n += 1;
    };
    if (n < 2 or open(l)) {
        for (items) |item| try pair(c, l, item.expr.?);
        return;
    }
    const xs = try c.p.arena.alloc(*Expr, n + 1);
    xs[0] = l;
    n = 1;
    for (items) |item| if (typing.peel(item.expr.?).op != TK.COLUMN) {
        xs[n] = item.expr.?;
        n += 1;
    };
    try common(c, xs);
}

/// The column of compound's terms `xs` (typing.Rules.unify).
pub fn unify(c: *Ctx, xs: []const *Expr) Oom!void {
    return common(c, xs);
}

/// What an argument is, in signatures.
const Arg = enum {
    /// Any other, told by nothing here.
    any,
    boolean,
    int4,
    int8,
    float8,
    numeric,
    bytes,
    date,
    interval,
    json,
    jsonb,
    texts,
    /// Of the type of the argument it is with.
    same,
    /// An element of the array it is with.
    elem,

    fn plain(a: Arg) typing.TypeId {
        return switch (a) {
            .any, .same, .elem, .texts => typing.unknown,
            inline else => |x| typing.plain(@field(ctypes.Logical, @tagName(x))),
        };
    }
};

/// The arguments of functions that are not text, by the names the frontend
/// calls (operand.nameOf()): of the one signature of PostgreSQL's that a
/// call of so many arguments, with a parameter there, chooses.
const signatures = std.StaticStringMap([]const Arg).initComptime(.{
    .{ "left", &.{ .any, .int4 } },
    .{ "right", &.{ .any, .int4 } },
    .{ "lpad", &.{ .any, .int4 } },
    .{ "rpad", &.{ .any, .int4 } },
    .{ "repeat", &.{ .any, .int4 } },
    .{ "substr", &.{ .any, .int4, .int4 } },
    .{ "split_part", &.{ .any, .any, .int4 } },
    .{ "chr", &.{.int4} },
    .{ "round", &.{ .any, .int4 } },
    .{ "trunc", &.{ .any, .int4 } },
    .{ "mod", &.{ .same, .same } },
    .{ "xq_dec_round", &.{ .any, .int4 } },
    .{ "xq_dec_trunc", &.{ .any, .int4 } },
    .{ "gcd", &.{ .same, .same } },
    .{ "lcm", &.{ .same, .same } },
    .{ "sqrt", &.{.float8} },
    .{ "cbrt", &.{.float8} },
    .{ "exp", &.{.float8} },
    .{ "ln", &.{.float8} },
    .{ "sin", &.{.float8} },
    .{ "cos", &.{.float8} },
    .{ "tan", &.{.float8} },
    .{ "asin", &.{.float8} },
    .{ "acos", &.{.float8} },
    .{ "atan", &.{.float8} },
    .{ "atan2", &.{ .float8, .float8 } },
    .{ "degrees", &.{.float8} },
    .{ "radians", &.{.float8} },
    .{ "pg_sleep", &.{.float8} },
    .{ "ntile", &.{.int4} },
    .{ "lag", &.{ .any, .int4, .same } },
    .{ "lead", &.{ .any, .int4, .same } },
    .{ "nth_value", &.{ .any, .int4 } },
    .{ "bool_and", &.{.boolean} },
    .{ "bool_or", &.{.boolean} },
    .{ "every", &.{.boolean} },
    .{ "set_config", &.{ .any, .any, .boolean } },
    .{ "current_setting", &.{ .any, .boolean } },
    .{ "make_date", &.{ .int4, .int4, .int4 } },
    .{ "make_time", &.{ .int4, .int4, .float8 } },
    .{ "make_timestamp", &.{ .int4, .int4, .int4, .int4, .int4, .float8 } },
    .{ "justify_days", &.{.interval} },
    .{ "justify_hours", &.{.interval} },
    .{ "justify_interval", &.{.interval} },
    .{ "encode", &.{.bytes} },
    .{ "sha256", &.{.bytes} },
    .{ "xq_pg_jsonb", &.{.jsonb} },
    .{ "xq_pg_json", &.{.json} },
    .{ "jsonb_typeof", &.{.jsonb} },
    .{ "jsonb_pretty", &.{.jsonb} },
    .{ "jsonb_array_length", &.{.jsonb} },
    .{ "jsonb_strip_nulls", &.{.jsonb} },
    .{ "jsonb_set", &.{ .jsonb, .texts, .jsonb, .boolean } },
    .{ "jsonb_insert", &.{ .jsonb, .texts, .jsonb, .boolean } },
    .{ "json_typeof", &.{.json} },
    .{ "json_array_length", &.{.json} },
    .{ "json_strip_nulls", &.{.json} },
    .{ "xq_pg_jsonb_contains", &.{ .same, .same } },
    .{ "xq_pg_array_contains", &.{ .same, .same } },
    .{ "xq_pg_array_overlap", &.{ .same, .same } },
    .{ "array_cat", &.{ .same, .same } },
    .{ "array_append", &.{ .any, .elem } },
    .{ "array_prepend", &.{ .elem, .any } },
    .{ "array_remove", &.{ .any, .elem } },
    .{ "array_replace", &.{ .any, .elem, .elem } },
    .{ "array_position", &.{ .any, .elem, .int4 } },
    .{ "array_positions", &.{ .any, .elem } },
    .{ "array_length", &.{ .any, .int4 } },
    .{ "array_upper", &.{ .any, .int4 } },
    .{ "array_lower", &.{ .any, .int4 } },
    .{ "trim_array", &.{ .any, .int4 } },
    .{ "array_to_string", &.{ .any, .any, .any } },
    .{ "xq_pg_rows_series", &.{ .same, .same, .same } },
    .{ "generate_series", &.{ .same, .same, .same } },
});

fn call(c: *Ctx, e: *Expr) Oom!void {
    const items = operand.args(e);
    for (items) |item| {
        if (open(item.expr.?)) break;
    } else return;
    var buf: [64]u8 = undefined;
    const n = operand.nameOf(e, &buf);
    if (eql(u8, n, "nullif")) {
        if (items.len == 2) try pair(c, items[0].expr.?, items[1].expr.?);
        return;
    }
    if (eql(u8, n, "coalesce") or eql(u8, n, "greatest") or eql(u8, n, "least") or eql(u8, n, "xq_pg_array")) return common(c, try exprsOf(c, items));
    // a[$1], a[$1:$2]. (jsonb's subscripts are text.)
    if (eql(u8, n, "xq_pg_subscript") and items.len > 0) {
        if (operand.logical(c, items[0].expr.?) == .array) for (items[1..]) |item| if (open(item.expr.?)) try give(c, item.expr.?, typing.plain(.int4));
        return;
    }
    const sig = signatures.get(n) orelse return;
    for (items, 0..) |item, i| {
        if (i >= sig.len) return;
        const x = item.expr.?;
        if (!open(x)) continue;
        switch (sig[i]) {
            .any => {},
            .texts => try give(c, x, try c.make((ctypes.Type{ .logical = .text }).arrayOf())),
            .same => for (items, 0..) |o, j| {
                const other = o.expr.?;
                if (j == i or j >= sig.len or (sig[j] != .same and j != 0) or open(other) or other.xq_type == typing.unknown or other.op == TK.STRING) continue;
                try give(c, x, try operatorType(c, other.xq_type));
                break;
            },
            .elem => for (items) |o| {
                const t = typing.typeOf(c.p.db, o.expr.?.xq_type);
                if (t.logical != .array or t.element == .unknown) continue;
                try give(c, x, try c.make(t.elementType()));
                break;
            },
            else => |a| try give(c, x, a.plain()),
        }
    }
}

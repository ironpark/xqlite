//! Network addresses in expressions (overload.zig's choices): inet and
//! cidr (inet.zig), macaddr and macaddr8 (macaddr.zig).
//!
//! PostgreSQL compares and computes with inet; a cidr casts to it and a
//! string literal or a parameter is read as it. So here: an operand that
//! is a literal, a parameter or, met by an inet, a cidr is wrapped in
//! place in the function that makes it an inet's text (xq_pg_inet_in()),
//! and equal addresses are equal texts. Where only a cidr meets literals
//! (`c = '10.0.0.0/8'`) these take the form of the cidr's text instead
//! (xq_pg_cidr_key()), so that the column's index finds them. An operator
//! of order has its left operand in the collation xq_pg_inet, as the
//! term of an ORDER BY and the argument of min() and max();
//! greatest() and least() are xq_pg_inet_greatest() ... MAC addresses
//! order by their text and need none.
//!
//! The other operators (<<, &&, +, ~ ...) are rows of operators.zig;
//! `<<=`, `>>=` and `&&` come as calls from the parser. ddltype.zig
//! brings all this back to the text of the schema.

const std = @import("std");
const typing = @import("../../sql/typing.zig");
const types = @import("../../sql/types.zig");
const int = @import("../../sql/sqlite_int.zig");
const operand = @import("operand.zig");
const operators = @import("operators.zig");
const inet = @import("inet.zig");
const macaddr = @import("macaddr.zig");
const integer = @import("integer.zig");
const wrapIn = @import("repr/numeric.zig").wrapIn;

const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const Error = typing.Error;
const Logical = types.Logical;
const logical = operand.logical;

pub fn isNetwork(l: Logical) bool {
    return switch (l) {
        .inet, .cidr, .macaddr, .macaddr8 => true,
        else => false,
    };
}

/// inet or cidr, which sort in the collation.
fn isAddress(l: Logical) bool {
    return l == .inet or l == .cidr;
}

/// The input of type `l`, a network address.
fn inputOf(l: Logical) *const int.FuncDef {
    return switch (l) {
        .inet => &inet.inet_in,
        .cidr => &inet.cidr_in,
        .macaddr => &macaddr.macaddr_in,
        .macaddr8 => &macaddr.macaddr8_in,
        else => unreachable,
    };
}

/// The function that casts a value of type `from` to `to`, both network
/// addresses; null if they are the same type, or it has no cast.
fn castOf(from: Logical, to: Logical) ?*const int.FuncDef {
    if (from == .cidr and to == .inet) return &inet.inet_in;
    if (from == .inet and to == .cidr) return &inet.to_cidr;
    if (from == .macaddr and to == .macaddr8) return &macaddr.macaddr8_in;
    if (from == .macaddr8 and to == .macaddr) return &macaddr.to_macaddr;
    return null;
}

/// What a value stored into a column of type `t` goes through, null for
/// a type of no network address.
pub fn storeColumn(t: types.Type) ?typing.Store {
    if (!isNetwork(t.logical)) return null;
    const from: Logical = switch (t.logical) {
        .inet => .cidr,
        .cidr => .inet,
        .macaddr => .macaddr8,
        else => .macaddr,
    };
    return .{
        .typed = .{ .types = .initOne(from), .conv = .{ .def = castOf(from, t.logical).? } },
        .needed = .{ .def = inputOf(t.logical) },
    };
}

/// The collation ORDER BY sorts values of type `t` with.
pub fn orderCollation(t: types.Type) ?[:0]const u8 {
    return if (isAddress(t.logical)) inet.collation else null;
}

/// Whether `x` has the collation of the order.
pub fn isCollated(x: *const Expr) bool {
    return x.op == TK.COLLATE and std.ascii.eqlIgnoreCase(x.token(), inet.collation);
}

// ============================================================ the operands

/// `e` without the unary + around it (`x IN (a)` is `x = +a`).
fn bare(e_arg: *Expr) *Expr {
    var e = e_arg;
    while (e.op == TK.UPLUS and e.left != null) e = e.left.?;
    return e;
}

const Mode = enum {
    /// Compared with =: among cidrs alone, a literal in a cidr's form.
    equal,
    /// Compared by order: a cidr is an inet.
    order,
    /// Values of one common type (coalesce(), greatest(), CASE): of
    /// cidrs, a cidr.
    common,
};

/// The type the operands `xs` meet as in `mode`, null if none is a
/// network address. Two types of MAC addresses: the first's in a common
/// type.
fn meet(c: *const Ctx, xs: []const *Expr, mode: Mode) ?Logical {
    var want: ?Logical = null;
    for (xs) |x| {
        const l = logical(c, bare(x));
        if (!isNetwork(l)) continue;
        if (want == null) want = l;
        if (l == .inet and want.? == .cidr) want = .inet;
    }
    if (mode == .order and want == .cidr) return .inet;
    return want;
}

/// Operand `x` read or cast as `want`, in place; whether it was.
fn readAs(c: *Ctx, x_arg: *Expr, want: Logical, mode: Mode) Error!bool {
    const x = bare(x_arg);
    // (Of a cidr alone, a literal and a parameter are inets.)
    const key = want == .cidr and mode == .equal;
    const in = inputOf(if (key) .inet else want);
    const f = switch (x.op) {
        TK.STRING => f: {
            try c.readInput(in.name, x);
            break :f if (key) inet.cidr_key.name else in.name;
        },
        TK.VARIABLE => f: {
            try typing.retypeParam(c.p, x, typing.plain(if (key) .inet else want));
            break :f if (key) inet.cidr_key.name else in.name;
        },
        else => (castOf(logical(c, x), want) orelse return false).name,
    };
    try wrapIn(c, x, f, &.{});
    var o = x_arg;
    while (o != x) : (o = o.left.?) o.xq_type = x.xq_type;
    return true;
}

/// The operands `xs` of one common type (null if none is a network
/// address: none of our business), each read or cast; whether one was.
fn readAll(c: *Ctx, xs: []const *Expr, mode: Mode) Error!bool {
    const want = meet(c, xs, mode) orelse return false;
    var changed = false;
    for (xs) |x| if (try readAs(c, x, want, mode)) {
        changed = true;
    };
    return changed;
}

/// Fail `l op r` (of expression `e`) if PostgreSQL has no such operator:
/// an address and a value of another type, two types of MAC addresses.
fn check(c: *Ctx, e: *const Expr, op: []const u8, l: *Expr, r: *Expr) Error!void {
    const a = known(c, bare(l)) orelse return;
    const b = known(c, bare(r)) orelse return;
    const la = a.logical();
    const lb = b.logical();
    if (!isNetwork(la) and !isNetwork(lb)) return;
    if (la == lb or (isAddress(la) and isAddress(lb))) return;
    const r_: operators.Resolution = if (isNetwork(la) and isNetwork(lb) and !isAddress(la) and !isAddress(lb)) .not_unique else .not_exist;
    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "operator {s}: {s} {s} {s}", .{ if (r_ == .not_unique) "is not unique" else "does not exist", a.name(), op, b.name() }) catch unreachable;
    return c.failFields(e, if (r_ == .not_unique) .of("42725") else .of("42883"), .{ .message = msg, .hint = operators.hint(r_) });
}

/// The type of `x` in operators.zig's table, null for a literal, a
/// parameter, NULL, or a type it has not.
fn known(c: *const Ctx, x: *const Expr) ?operators.T {
    if (operand.untyped(x) or x.op == TK.VARIABLE) return null;
    return operators.T.of(typing.typeOf(c.p.db, x.xq_type), typing.spelling(c.p.db, x.xq_type));
}

// ============================================================ comparisons

fn isOrder(op: u8) bool {
    return op == TK.LT or op == TK.LE or op == TK.GT or op == TK.GE;
}

/// `l op r`, or of two rows each pair of their values (`text` the
/// operator's); null if none is a network address, else whether it
/// changed an operand.
pub fn compare(c: *Ctx, e: *Expr, text: []const u8) Error!?bool {
    const l = e.left orelse return null;
    const r = e.right orelse return null;
    if (l.op != TK.VECTOR) return pair(c, e, text, &e.left, r);
    if (!l.useXList()) return null;
    const a = (l.x.list orelse return null).slice();
    if (r.op != TK.VECTOR or !r.useXList()) return null;
    const b = (r.x.list orelse return null).slice();
    if (a.len != b.len) return null;
    var changed = false;
    // (Not null: the other pairs are other types' business.)
    for (a, b) |*x, y| if (try pair(c, e, text, &x.expr, y.expr.?)) |ch| {
        changed = changed or ch;
    };
    return if (changed) true else null;
}

fn pair(c: *Ctx, e: *Expr, text: []const u8, l: *?*Expr, r: *Expr) Error!?bool {
    const order = isOrder(e.op);
    const x = l.*.?;
    const want = meet(c, &.{ x, r }, if (order) .order else .equal) orelse return null;
    try check(c, e, text, x, r);
    var changed = try readAll(c, &.{ x, r }, if (order) .order else .equal);
    if (order and isAddress(want) and x.op != TK.COLLATE) {
        l.* = try c.collate(x, inet.collation);
        changed = true;
    }
    return changed;
}

/// `x IN (a, b ...)`, `x IN (SELECT ...)`, `x BETWEEN a AND b`; whether
/// it changed an operand.
pub fn list(c: *Ctx, e: *Expr) Error!bool {
    const x = e.left orelse return false;
    if (e.useXSelect()) return inSelect(c, e, x);
    if (!e.useXList()) return false;
    const items = operand.args(e);
    // (a, b) IN ((c, d) ...): each column of its own.
    if (x.op == TK.VECTOR) {
        if (!x.useXList()) return false;
        var changed = false;
        for ((x.x.list orelse return false).slice(), 0..) |l, i| {
            const xs = try c.p.arena.alloc(*Expr, items.len + 1);
            xs[0] = l.expr.?;
            for (items, xs[1..]) |item, *o| {
                const row = item.expr.?;
                if (row.op != TK.VECTOR or !row.useXList()) return changed;
                const vs = (row.x.list orelse return changed).slice();
                if (i >= vs.len) return changed;
                o.* = vs[i].expr.?;
            }
            if (try readAll(c, xs, .equal)) changed = true;
        }
        return changed;
    }
    const xs = try c.p.arena.alloc(*Expr, items.len + 1);
    xs[0] = x;
    for (items, xs[1..]) |item, *o| o.* = item.expr.?;
    const between = e.op == TK.BETWEEN;
    const mode: Mode = if (between) .order else .equal;
    const want = meet(c, xs, mode) orelse return false;
    for (xs[1..], 0..) |o, i| try check(c, e, if (!between) "=" else if (i == 0) ">=" else "<=", x, o);
    var changed = try readAll(c, xs, mode);
    if (between and isAddress(want) and x.op != TK.COLLATE) {
        e.left = try c.collate(x, inet.collation);
        changed = true;
    }
    return changed;
}

/// `x IN (SELECT y ...)`: an inet among cidrs, or the other way round.
fn inSelect(c: *Ctx, e: *const Expr, x: *Expr) Error!bool {
    if (x.op == TK.VECTOR) {
        if (!x.useXList()) return false;
        var changed = false;
        for ((x.x.list orelse return false).slice(), 0..) |l, i| {
            if (try inColumn(c, e, l.expr.?, i)) changed = true;
        }
        return changed;
    }
    return inColumn(c, e, x, 0);
}

fn inColumn(c: *Ctx, e: *const Expr, x: *Expr, i: usize) Error!bool {
    var xs: std.ArrayList(*Expr) = .empty;
    try xs.append(c.p.arena, x);
    var it: ?*int.Select = e.x.select;
    while (it) |s| : (it = s.prior) {
        const cols = (s.e_list orelse return false).slice();
        if (i >= cols.len) return false;
        try xs.append(c.p.arena, cols[i].expr.?);
    }
    for (xs.items[1..]) |y| try check(c, e, "=", x, y);
    return readAll(c, xs.items, .equal);
}

/// CASE: the base and the WHEN values compared, the results of one type
/// (`result` tells the item of a result).
pub fn case(c: *Ctx, e: *Expr, result: *const fn (n: usize, i: usize) bool) Error!bool {
    const items = operand.args(e);
    var values: std.ArrayList(*Expr) = .empty;
    var whens: std.ArrayList(*Expr) = .empty;
    if (e.left) |base| try whens.append(c.p.arena, base);
    for (items, 0..) |item, i| {
        if (result(items.len, i)) {
            try values.append(c.p.arena, item.expr.?);
        } else if (e.left != null) try whens.append(c.p.arena, item.expr.?);
    }
    if (e.left) |base| if (meet(c, whens.items, .equal) != null) {
        for (whens.items[1..]) |w| try check(c, e, "=", base, w);
    };
    const w = try readAll(c, whens.items, .equal);
    return try readAll(c, values.items, .common) or w;
}

/// Values of one common type (the rows of a VALUES, a compound's column).
pub fn unify(c: *Ctx, xs: []const *Expr) Error!bool {
    return readAll(c, xs, .common);
}

// ================================================================== calls

const Arg = enum { inet, int4 };

const Function = struct { args: []const Arg, cidr: ?[:0]const u8 = null };

/// The functions of an inet (which a cidr casts to), their arguments;
/// a cidr's own, if it has one.
const functions = std.StaticStringMap(Function).initComptime([_]struct { []const u8, Function }{
    .{ "abbrev", .{ .args = &.{.inet}, .cidr = inet.cidr_abbrev.name } },
    .{ "broadcast", .{ .args = &.{.inet} } },
    .{ "family", .{ .args = &.{.inet} } },
    .{ "host", .{ .args = &.{.inet} } },
    .{ "hostmask", .{ .args = &.{.inet} } },
    .{ "inet_merge", .{ .args = &.{ .inet, .inet } } },
    .{ "inet_same_family", .{ .args = &.{ .inet, .inet } } },
    .{ "masklen", .{ .args = &.{.inet} } },
    .{ "netmask", .{ .args = &.{.inet} } },
    .{ "network", .{ .args = &.{.inet} } },
    .{ "set_masklen", .{ .args = &.{ .inet, .int4 }, .cidr = inet.cidr_set_masklen.name } },
});

/// The function of `<<=`, `>>=` and `&&` the parser writes.
pub const sub_eq = "xq_pg_inet_subeq";
pub const sup_eq = "xq_pg_inet_supeq";
const overlap = "xq_pg_array_overlap";

/// Call `e` of `n` with `items` where it is of network addresses; null
/// if it is another's business, else whether it changed.
/// `operator` is overload.zig's operatorCall().
pub fn call(c: *Ctx, e: *Expr, n: []const u8, items: []int.ExprListItem, operator: *const fn (c: *Ctx, e: *Expr, op: operators.Op, xs: []const *Expr) Error!bool) Error!?bool {
    const eql = std.mem.eql;
    if (items.len == 0) return null;
    const x = items[0].expr.?;
    const l = logical(c, bare(x));
    if (items.len == 2) {
        const y = items[1].expr.?;
        const op: ?operators.Op = if (eql(u8, n, sub_eq)) .sub_eq else if (eql(u8, n, sup_eq)) .sup_eq else null;
        if (op) |o| {
            // Of literals alone too: of no other type.
            if (operand.untyped(x) and operand.untyped(y)) {
                const a = try readAs(c, x, .inet, .order);
                return try readAs(c, y, .inet, .order) or a;
            }
            return try operator(c, e, o, &.{ x, y });
        }
        if (eql(u8, n, overlap)) {
            if (!isNetwork(l) and !isNetwork(logical(c, bare(y)))) return null;
            return try operator(c, e, .overlap, &.{ x, y });
        }
    }
    if (functions.get(n)) |f| {
        if (items.len != f.args.len) return null;
        for (items, f.args) |item, a| if (a == .inet) if (known(c, bare(item.expr.?))) |t| {
            if (isAddress(t.logical())) continue;
            const shown = try c.p.arena.alloc([]const u8, items.len);
            for (items, shown) |it, *s| s.* = if (known(c, bare(it.expr.?))) |k| k.name() else "unknown";
            return c.failFields(e, .of("42883"), try @import("frontend.zig").functionNotExist(c.p.arena, n, shown));
        };
        var changed = false;
        for (items, f.args) |item, a| if (a == .inet and operand.untyped(item.expr.?) and item.expr.?.op != TK.NULL) {
            if (try readAs(c, item.expr.?, .inet, .order)) changed = true;
        };
        if (l == .cidr) if (f.cidr) |z| {
            try c.rename(e, z);
            changed = true;
        };
        return changed;
    }
    if (items.len == 1) {
        try checkCast(c, e, n, x);
        if (eql(u8, n, "trunc") and (l == .macaddr or l == .macaddr8)) {
            try c.rename(e, if (l == .macaddr) "xq_pg_macaddr_trunc" else "xq_pg_macaddr8_trunc");
            return true;
        }
        // `i::cidr`, `m8::macaddr`: the casts of a value, no input.
        for ([_]Logical{ .cidr, .macaddr }) |to| if (eql(u8, n, inputOf(to).name)) {
            if (!isNetwork(l) or l == to) return null;
            const f = castOf(l, to) orelse return null;
            try c.rename(e, f.name);
            return true;
        };
        if ((eql(u8, n, "min") or eql(u8, n, "max")) and isNetwork(l)) {
            if (!isAddress(l)) return c.failFields(e, .of("42883"), try @import("frontend.zig").functionNotExist(c.p.arena, n, &.{known(c, bare(x)).?.name()}));
            if (x.op == TK.COLLATE) return false;
            _ = try readAs(c, x, .inet, .order);
            items[0].expr = try c.collate(x, inet.collation);
            return true;
        }
    }
    if (!common_args.has(n)) return null;
    const xs = try c.p.arena.alloc(*Expr, items.len);
    for (items, xs) |item, *o| o.* = item.expr.?;
    const extreme = eql(u8, n, "greatest") or eql(u8, n, "least");
    const nullif = eql(u8, n, "nullif") and xs.len == 2;
    const mode: Mode = if (nullif) .order else .common;
    const want = meet(c, xs, mode) orelse return null;
    if (nullif) try check(c, e, "=", xs[0], xs[1]);
    const changed = try readAll(c, xs, mode);
    if (!extreme or !isAddress(want)) return if (changed) true else null;
    try c.rename(e, if (n[0] == 'g') inet.greatest.name else inet.least.name);
    return true;
}

/// Fail the cast `n(x)` of a value to a network address, or of one to an
/// integer, PostgreSQL has not.
fn checkCast(c: *Ctx, e: *const Expr, n: []const u8, x: *const Expr) Error!void {
    const from = known(c, x) orelse return;
    const to: []const u8 = for ([_]Logical{ .inet, .cidr, .macaddr, .macaddr8 }) |l| {
        if (!std.mem.eql(u8, n, inputOf(l).name)) continue;
        if (from == .text or from == .varchar or from == .bpchar or from.logical() == l or castOf(from.logical(), l) != null) return;
        break @tagName(l);
    } else to: {
        const w = integer.castOf(n) orelse return;
        if (!isNetwork(from.logical())) return;
        break :to w.name();
    };
    var buf: [80]u8 = undefined;
    return c.failFields(e, .of("42846"), .{ .message = std.fmt.bufPrint(&buf, "cannot cast type {s} to {s}", .{ from.name(), to }) catch unreachable });
}

/// The functions whose arguments are of one common type.
const common_args = std.StaticStringMap(void).initComptime(.{
    .{"coalesce"}, .{"nullif"}, .{"greatest"}, .{"least"}, .{"xq_pg_array"},
});

/// The string literals of `xs` where row `row` takes an address read as
/// it, where it takes a bigint as that, in place.
pub fn literals(c: *Ctx, row: *const operators.Entry, xs: []const *Expr) Error!void {
    for (row.args) |t| {
        if (isNetwork(t.logical())) break;
    } else return;
    for (xs, row.args) |x, t| if (x.op == TK.STRING) {
        const in = if (isNetwork(t.logical())) inputOf(t.logical()).name else "xq_pg_cast_int8";
        try c.readInput(in, x);
        try wrapIn(c, x, in, &.{});
    };
}

/// An inet `x` made text (`||`, `::text`): with its length, as the
/// cast writes it; whether it was one.
pub fn asText(c: *Ctx, x: *Expr) Error!bool {
    if (logical(c, x) != .inet) return false;
    try wrapIn(c, x, inet.to_text.name, &.{});
    x.xq_type = typing.plain(.text);
    return true;
}

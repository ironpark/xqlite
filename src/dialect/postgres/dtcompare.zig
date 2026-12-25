//! Comparisons of dates and times (overload.zig's choices). Their values
//! are text in one form each (a timestamptz's in UTC, without an
//! offset), which compares as PostgreSQL compares the values; so a string
//! literal or a parameter met by one is read as its type first, as
//! PostgreSQL reads its unknown (`tz = '2024-05-06 16:08+09'`,
//! `d = '2024-5-6'`): in the call of the type's input around it, a
//! constant, so that the column's index is used. A date met by a
//! timestamp is its midnight.

const std = @import("std");
const typing = @import("../../sql/typing.zig");
const int = @import("../../sql/sqlite_int.zig");
const operand = @import("operand.zig");

const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const Error = typing.Error;
const Logical = @import("../../sql/types.zig").Logical;
const logical = operand.logical;

/// The input function of the values of type `l`, null if it is no date
/// or time.
fn inputOf(l: Logical) ?[:0]const u8 {
    return switch (l) {
        .date => "xq_pg_date",
        .time => "xq_pg_time",
        .time_tz => "xq_pg_timetz",
        .timestamp => "xq_pg_timestamp",
        .timestamp_tz => "xq_pg_timestamptz",
        else => null,
    };
}

/// `l op r`, or of two rows each pair of their values; whether it
/// changed an operand.
pub fn compare(c: *Ctx, e: *Expr) Error!bool {
    const l = e.left orelse return false;
    const r = e.right orelse return false;
    if (l.op == TK.VECTOR and r.op == TK.VECTOR and l.useXList() and r.useXList()) {
        const a = (l.x.list orelse return false).slice();
        const b = (r.x.list orelse return false).slice();
        if (a.len != b.len) return false;
        var changed = false;
        for (a, b) |*x, *y| {
            if (try pair(c, &x.expr, &y.expr)) changed = true;
        }
        return changed;
    }
    return pair(c, &e.left, &e.right);
}

/// `x IN (a, b ...)`, `x BETWEEN a AND b`; whether it changed an operand.
pub fn list(c: *Ctx, e: *Expr) Error!bool {
    if (!e.useXList()) return false;
    const l = e.x.list orelse return false;
    // The type of the set: x's, else the first known.
    var k = logical(c, bare(e.left orelse return false));
    if (inputOf(k) == null) {
        if (!unknownOf(bare(e.left.?))) return false;
        k = for (l.slice()) |item| {
            const x = logical(c, bare(item.expr.?));
            if (inputOf(x) != null) break x;
        } else return false;
    }
    // A date among timestamps: all timestamps.
    if (k == .date) for (l.slice()) |item| {
        const x = logical(c, bare(item.expr.?));
        if (x == .timestamp or x == .timestamp_tz) k = x;
    };
    var changed = try readAs(c, &e.left, k);
    for (l.slice()) |*item| {
        if (try readAs(c, &item.expr, k)) changed = true;
    }
    return changed;
}

fn pair(c: *Ctx, a: *?*Expr, b: *?*Expr) Error!bool {
    const ka = logical(c, bare(a.* orelse return false));
    const kb = logical(c, bare(b.* orelse return false));
    if (inputOf(ka) != null and try readAs(c, b, ka)) return true;
    return inputOf(kb) != null and try readAs(c, a, kb);
}

/// `e` without the unary + around it (`x IN (a)` is `x = +a`).
fn bare(e_arg: *Expr) *Expr {
    var e = e_arg;
    while (e.op == TK.UPLUS and e.left != null) e = e.left.?;
    return e;
}

/// A literal or a parameter, of the type of what it meets.
fn unknownOf(x: *const Expr) bool {
    return x.op == TK.STRING or x.op == TK.VARIABLE;
}

/// Operand `o`, compared with a value of type `want`, read as that type
/// where it is of none, or a date where `want` is a timestamp; whether
/// it was.
fn readAs(c: *Ctx, o: *?*Expr, want: Logical) Error!bool {
    const x = bare(o.*.?);
    const f = inputOf(want).?;
    if (unknownOf(x)) {
        if (x.op == TK.STRING) try c.readInput(f, x);
    } else if (logical(c, x) != .date or (want != .timestamp and want != .timestamp_tz)) return false;
    // (Around the + too, as ddltype.zig's wrapped() reads it.)
    const w = try c.call(f, &.{o.*.?});
    w.xq_type = typing.plain(want);
    o.* = w;
    return true;
}

//! Comparisons of dates and times (overload.zig's choices). Their values
//! are text in one form each (a timestamptz's in UTC, without an
//! offset), which compares as PostgreSQL compares the values; so a string
//! literal or a parameter met by one is read as its type first, as
//! PostgreSQL reads its unknown (`tz = '2024-05-06 16:08+09'`,
//! `d = '2024-5-6'`), and a date met by a timestamp, or either by a
//! timestamptz, is cast to that (dtcast.zig): a constant's call is a
//! constant, so that the column's index is used.

const std = @import("std");
const typing = @import("../../sql/typing.zig");
const int = @import("../../sql/sqlite_int.zig");
const dtcast = @import("dtcast.zig");

const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const Error = typing.Error;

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
        for (a, b) |x, y| {
            if (try dtcast.common(c, x.expr.?, &.{y.expr.?})) changed = true;
        }
        return changed;
    }
    return dtcast.common(c, l, &.{r});
}

/// `x IN (a, b ...)`, `x BETWEEN a AND b`; whether it changed an operand.
pub fn list(c: *Ctx, e: *Expr) Error!bool {
    if (!e.useXList()) return false;
    const l = e.x.list orelse return false;
    return dtcast.commonItems(c, e.left orelse return false, l.slice());
}

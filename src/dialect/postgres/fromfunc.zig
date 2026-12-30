//! A function in FROM that returns one value (transformRangeFunction()):
//!
//!   upper('a') [WITH ORDINALITY] [[AS] alias [(column, ...)]]
//!   current_schema, CURRENT_DATE, COALESCE(a, b), CAST(x AS t) ...
//!       the forms PostgreSQL's grammar reads as an expression
//!       (func_expr_common_subexpr) without the parentheses of a call
//!   ROWS FROM (f(...) [, g(...)]) [WITH ORDINALITY] [alias]
//!
//! It is a subquery of one row, `(SELECT f(...) AS f) AS f`, which is
//! LATERAL if an argument names a column (parser.zig's fromPrimary()).
//! The column is named after the alias, or else as a column of the
//! select list would be. The functions that return rows (unnest(),
//! json_each() ...) are parser.zig's; ROWS FROM of one is that function,
//! of several (some returning rows) it is not supported.

const std = @import("std");
const tree = @import("../../ir/tree.zig");
const callback = @import("../../sql/callback.zig");
const int = @import("../../sql/sqlite_int.zig");
const parser = @import("parser.zig");

const Parser = parser.Parser;
const Error = parser.Error;
const Expr = tree.Expr;
const Name = tree.Name;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The words that are functions without a call's parentheses, and those
/// whose arguments are not a list of expressions, or whose name is a
/// reserved word or of no function.
const bare = [_][]const u8{
    "current_date", "current_time", "current_timestamp", "localtime",      "localtimestamp", "current_user", "session_user",
    "user",         "current_role", "current_catalog",   "current_schema",
};
const called = [_][]const u8{ "cast", "coalesce", "nullif", "greatest", "least", "extract", "position", "substring", "trim", "overlay" };

fn among(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (eql(x, w)) return true;
    return false;
}

/// Whether the next tokens are a function this file reads by its words,
/// not by the name of a function before a parenthesis.
pub fn atForm(p: *const Parser) bool {
    const t = p.c.peek();
    if (t.kind != .word) return false;
    const w = p.val(t);
    const paren = p.c.peekAt(1).kind == .lparen;
    if (paren and among(&called, w)) return true;
    // (`user` ... are reserved: no table is called so unquoted.)
    if (!among(&bare, w)) return false;
    return p.c.peekAt(1).kind != .dot;
}

/// The FROM item of the function at the cursor (atForm()).
pub fn form(p: *Parser) Error!tree.FromItem {
    const e = try one(p);
    return finish(p, &.{e});
}

/// An expression of atForm(), or a call of a function that returns one
/// value.
fn one(p: *Parser) Error!*Expr {
    const e = try p.primary();
    try check(p, e);
    return e;
}

/// Whether `ROWS FROM (` is next.
pub fn atRowsFrom(p: *const Parser) bool {
    return p.c.isKw("rows") and p.c.isKwAt(1, "from") and p.c.peekAt(2).kind == .lparen;
}

/// ROWS FROM (...): `null` if it is of one function that returns rows,
/// which the caller reads (its parenthesis is closed after its call:
/// Parser.rows_from).
pub fn rowsFrom(p: *Parser) Error!?tree.FromItem {
    p.c.skipN(3);
    if (p.returnsRows()) {
        // One: is a comma or the parenthesis after its call?
        var i: usize = 0;
        while (p.c.peekAt(i).kind != .lparen) i += 1;
        var depth: usize = 0;
        while (true) : (i += 1) {
            const t = p.c.peekAt(i);
            if (t.kind == .eof) break;
            if (t.kind == .lparen) depth += 1;
            if (t.kind == .rparen) {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (p.c.peekAt(i + 1).kind != .rparen) return severalRows(p);
        p.rows_from = true;
        return null;
    }
    var list: std.ArrayList(*Expr) = .empty;
    while (true) {
        if (p.returnsRows()) return severalRows(p);
        try list.append(p.arena, try one(p));
        if (p.c.isKw("as")) return p.unsupported(p.c.peek().start, "a column definition list in ROWS FROM");
        if (!p.c.eat(.comma)) break;
    }
    _ = try p.c.expect(.rparen);
    return try finish(p, list.items);
}

fn severalRows(p: *Parser) Error {
    return p.unsupported(p.c.peek().start, "ROWS FROM of several functions, one of which returns rows,");
}

/// The error of a call that returns no value here: an aggregate, a
/// window function, a set-returning function among its arguments.
pub fn check(p: *Parser, e: *Expr) Error!void {
    if (e.kind == .func) {
        const f = e.kind.func;
        if (f.over != null) return p.c.failState(e.pos, .of("42P20"), "window functions are not allowed in functions in FROM", .{});
        if (p.p) |ps| if (callback.findFunction(ps.db, f.name.text, @intCast(f.args.len), @import("../../vdbe/vdbe_int.zig").ENC.UTF8, false)) |d| if (d.isAggregate()) {
            if (d.func_flags.WINDOW) return p.c.failState(e.pos, .of("42809"), "window function {s} requires an OVER clause", .{f.name.text});
            return p.c.failState(e.pos, .of("42803"), "aggregate functions are not allowed in functions in FROM", .{});
        };
        if (f.star) return p.c.failState(e.pos, .of("42803"), "aggregate functions are not allowed in functions in FROM", .{});
        if (f.distinct) return p.c.failState(e.pos, .of("42809"), "DISTINCT specified, but {s} is not an aggregate function", .{f.name.text});
    }
    var found: std.ArrayList(*Expr) = .empty;
    try p.findSrfs(e, &found);
    if (found.items.len > 0) return p.c.failState(found.items[0].pos, .of("0A000"), "set-returning functions must appear at top level of FROM", .{});
}

/// The item of `values`, the values of the functions, with WITH
/// ORDINALITY and the alias that follow.
pub fn finish(p: *Parser, values: []const *Expr) Error!tree.FromItem {
    const pos = values[0].pos;
    const ord = p.c.eatKws(&.{ "with", "ordinality" });
    const al = try aliasOf(p);
    const n = values.len + @intFromBool(ord);
    const cols = try p.arena.alloc(tree.ResultCol, n);
    const first = p.columnName(values[0]) orelse "?column?";
    const label: Name = if (al) |a| a.name else .{ .text = first, .pos = pos };
    try aliasCount(p, al, label, n);
    for (values, 0..) |e, i| {
        // (Of several, each is named after its function.)
        const name = if (al != null and values.len == 1) label.text else p.columnName(e) orelse "?column?";
        cols[i] = .{ .expr = .{ .e = e, .alias = .{ .text = name, .pos = e.pos } } };
    }
    if (ord) cols[n - 1] = .{ .expr = .{
        .e = try p.castExpr(pos, try p.expr(pos, .{ .integer = "1" }), .{ .name = "bigint", .pos = pos }),
        .alias = .{ .text = "ordinality", .pos = pos },
    } };
    if (al) |a| for (a.cols, 0..) |c, i| {
        cols[i].expr.alias = c;
    };
    const body = try p.new(tree.Body, .{ .core = try p.new(tree.Core, .{ .cols = cols, .pos = pos }) });
    return .{
        .source = .{ .subquery = try p.new(tree.Select, .{ .body = body, .pos = pos }) },
        .alias = .{ .name = label },
        .lateral = for (values) |e| {
            if (Parser.namesColumn(e)) break true;
        } else false,
    };
}

/// PostgreSQL's error of an alias of more columns than the item `label`
/// has, `n`.
pub fn aliasCount(p: *Parser, al: ?tree.Alias, label: Name, n: usize) Error!void {
    const a = al orelse return;
    if (a.cols.len > n) return p.c.failState(null, .of("42P10"), "table \"{s}\" has {d} columns available but {d} columns specified", .{ label.text, n, a.cols.len });
}

/// The alias of a function: a list of column definitions is an error.
fn aliasOf(p: *Parser) Error!?tree.Alias {
    const as = p.c.isKw("as");
    var i: usize = @intFromBool(as);
    const t = p.c.peekAt(i);
    if (t.kind == .quoted_ident or (t.kind == .word and !t.isReserved())) i += 1;
    if (i > 0 and p.c.peekAt(i).kind == .lparen) {
        const name = p.c.peekAt(i + 1);
        const next = p.c.peekAt(i + 2);
        if ((name.kind == .word or name.kind == .quoted_ident) and next.kind != .comma and next.kind != .rparen) {
            return p.c.failState(name.start, .of("42601"), "a column definition list is only allowed for functions returning \"record\"", .{});
        }
    }
    return p.alias(true);
}

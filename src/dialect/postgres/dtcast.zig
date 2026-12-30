//! The conversions of dates and times that overload.zig makes by the
//! types of operands: a literal or a parameter read as the type of what
//! it meets, a date or timestamp made a timestamptz (local time of the
//! session's zone) where PostgreSQL's implicit casts do, a timestamptz
//! cast to another type or made text, and the calls that are computed in
//! the session's zone (to_char(), date_trunc(), extract() ...).
//!
//! The values are text in one form each (datetime.zig), a timestamptz's
//! in UTC without an offset, so an expression of one must never be read
//! as text the user wrote: the functions of dttz.zig that read text
//! (xq_pg_in_*) are only put around what is none.
//!
//! A string literal is read when the statement is compiled, in the zone
//! the session has then, as PostgreSQL's parser reads its unknown: the
//! literal becomes the value (`tz '2024-01-02 09:00'` in Asia/Seoul is
//! xq_pg_timestamptz('2024-01-02 00:00:00+00')), so that the text of a
//! view, a CHECK or an index says what it means in every session. 'now'
//! and 'today' are read when it runs.

const std = @import("std");
const typing = @import("../../sql/typing.zig");
const int = @import("../../sql/sqlite_int.zig");
const operand = @import("operand.zig");
const dttz = @import("dttz.zig");
const datetime = @import("datetime.zig");
const array = @import("array.zig");
const timezone = @import("timezone.zig");
const formatting = @import("formatting.zig");
const pgdt = @import("datetime").pg;
const wrapIn = @import("repr/numeric.zig").wrapIn;

const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const Error = typing.Error;
const types = @import("../../sql/types.zig");
const Type = types.Type;
const Logical = types.Logical;
const logical = operand.logical;
const int32 = operand.int32;

/// The cast of the values of type `l` (datetime.zig's: of no session),
/// null if it is no date or time.
pub fn castName(l: Logical) ?[:0]const u8 {
    return switch (l) {
        .date => "xq_pg_date",
        .time => "xq_pg_time",
        .time_tz => "xq_pg_timetz",
        .timestamp => "xq_pg_timestamp",
        .timestamp_tz => "xq_pg_timestamptz",
        else => null,
    };
}

/// The type's input in the session (dttz.zig).
fn inputName(l: Logical) [:0]const u8 {
    return switch (l) {
        .date => "xq_pg_in_date",
        .time => "xq_pg_in_time",
        .time_tz => "xq_pg_in_timetz",
        .timestamp => "xq_pg_in_timestamp",
        .timestamp_tz => "xq_pg_in_timestamptz",
        else => unreachable,
    };
}

/// A timestamptz made type `l`.
fn fromTzName(l: Logical) [:0]const u8 {
    return switch (l) {
        .date => "xq_pg_tz_date",
        .time => "xq_pg_tz_time",
        .time_tz => "xq_pg_tz_timetz",
        .timestamp => "xq_pg_tz_timestamp",
        else => unreachable,
    };
}

/// The function a string literal is read with when the statement is
/// compiled in the place of `def` (typing.Rules.literal_def): a date's
/// or a time's cast or store function reads it in the session.
pub fn literalDef(def: *const int.FuncDef) ?*const int.FuncDef {
    const name = @as([]const u8, def.name);
    if (std.mem.eql(u8, name, array.inputName(.timestamp_tz))) return dttz.def(dttz.in_array_name);
    inline for (.{ "date", "time", "timetz", "timestamp", "timestamptz" }) |t| {
        if (std.mem.eql(u8, name, "xq_pg_" ++ t) or std.mem.eql(u8, name, "xq_pg_in_" ++ t)) return dttz.def("xq_pg_in_" ++ t);
    }
    return null;
}

const moments: std.EnumSet(Logical) = .initMany(&.{ .date, .time, .time_tz, .timestamp, .timestamp_tz });

pub fn isMoment(l: Logical) bool {
    return moments.contains(l);
}

/// What the values of a column of a date or a time (or of an array of
/// them) are stored through (typing.Rules.store_column): text and
/// parameters read in the session, a timestamptz made the column's type
/// and a date or timestamp a timestamptz in its zone; null for another
/// column.
pub fn storeColumn(t: Type) ?typing.Store {
    return switch (t.logical) {
        inline .date, .time, .time_tz, .timestamp => |l| .{
            .typed = .{ .types = moments.differenceWith(.initMany(&.{ l, .timestamp_tz })), .conv = .{ .def = switch (l) {
                .date => datetime.cast_date,
                .time => datetime.cast_time,
                .time_tz => dttz.def(inputName(l)),
                else => datetime.cast_timestamp,
            } } },
            .also = comptime &.{.{ .types = .initOne(.timestamp_tz), .conv = .{ .def = dttz.def(fromTzName(l)) } }},
            .needed = .{ .def = dttz.def(comptime inputName(l)) },
            .by_row = true,
        },
        .timestamp_tz => blk: {
            const conv: typing.Conv = .{ .def = dttz.def(inputName(.timestamp_tz)) };
            break :blk .{ .typed = .{ .types = moments.differenceWith(.initOne(.timestamp_tz)), .conv = conv }, .needed = conv, .by_row = true };
        },
        .array => switch (t.element) {
            .timestamp_tz => blk: {
                const conv: typing.Conv = .{ .def = dttz.def(dttz.in_array_name) };
                break :blk .{ .typed = .{ .types = .initOne(.array), .elements = .initMany(&.{ .date, .timestamp }), .conv = conv }, .needed = conv, .by_row = true };
            },
            inline .timestamp, .date, .time, .time_tz, .text => |l| .{
                .typed = comptime tzArrayInto(if (l == .text) .auto else .of(l)),
                .needed = .{ .def = array.inputFunction(l) },
                .by_row = true,
            },
            else => null,
        },
        else => null,
    };
}

// ============================================================== DEFAULT
// The text of a DEFAULT says now(), CURRENT_DATE and CURRENT_TIME as
// SQLite's functions, which are UTC's (so that sqlite3 reads the table):
// in PostgreSQL's dialect the column takes the session's.

const Current = enum { now, date, time };

/// The current time a DEFAULT is, `name` of a call's string arguments.
fn currentForm(name: []const u8, args: []const []const u8) ?Current {
    const eql = std.ascii.eqlIgnoreCase;
    if (args.len == 2) return if (eql(name, "strftime") and std.mem.eql(u8, args[0], "%Y-%m-%d %H:%M:%f") and eql(args[1], "now")) .now else null;
    if (args.len != 0) return null;
    return if (eql(name, "current_timestamp")) .now else if (eql(name, "current_date")) .date else if (eql(name, "current_time")) .time else null;
}

fn currentOf(e_arg: *const Expr) ?Current {
    const e = if (e_arg.op == TK.SPAN) e_arg.left orelse return null else e_arg;
    if (e.op != TK.FUNCTION or !e.useUToken() or !e.useXList()) return null;
    var z: [2][]const u8 = undefined;
    const items: []const int.ExprListItem = if (e.x.list) |l| l.slice() else &.{};
    if (items.len > z.len) return null;
    for (items, z[0..items.len]) |item, *a| {
        const x = item.expr orelse return null;
        if (x.op != TK.STRING) return null;
        a.* = x.token();
    }
    return currentForm(e.token(), z[0..items.len]);
}

/// What a column of type `col` takes from it: the kind of the current
/// time, and the function around that; null for the text's own value.
const Taken = struct { kind: formatting.Kind, func: ?[:0]const u8 = null };

fn taken(form: Current, col: Logical) ?Taken {
    return switch (form) {
        .now => switch (col) {
            .date, .time, .time_tz, .timestamp, .timestamp_tz => .{ .kind = .of(col) },
            else => null,
        },
        .date => switch (col) {
            .timestamp, .timestamp_tz => .{ .kind = .date, .func = inputName(col) },
            .date => .{ .kind = .date },
            else => null,
        },
        .time => switch (col) {
            .time, .time_tz => .{ .kind = .of(col) },
            else => null,
        },
    };
}

/// The input of a literal DEFAULT of a column of type `l` (parser.zig's
/// foldDefault()), null for another's.
pub fn defaultInput(l: Logical) ?[:0]const u8 {
    return if (castName(l) != null) inputName(l) else null;
}

/// typing.Rules.default_value.
pub fn defaultValue(p: *int.Parse, col: Type, x: *Expr, typed: bool) error{OutOfMemory}!*Expr {
    if (castName(col.logical) == null) return x;
    const a = p.arena;
    const t = (if (currentOf(x)) |form| taken(form, col.logical) else null) orelse {
        // The value as it is stored (a timestamptz's of UTC), which the
        // column would read as the user's text.
        return if (typed) newCall(p, castName(col.logical).?, &.{x}) else x;
    };
    const now = try newCall(p, dttz.now_as_name, &.{try expr_mod.exprInt32(a, @backingInt(t.kind))});
    return if (t.func) |f| newCall(p, f, &.{now}) else now;
}

const expr_mod = @import("../../sql/expr.zig");

/// A call, not resolved.
fn newCall(p: *int.Parse, name: [:0]const u8, args: []const *Expr) error{OutOfMemory}!*Expr {
    const e = try expr_mod.exprAlloc(p.arena, TK.FUNCTION, int.Token.init(name), false);
    var list: ?*int.ExprList = null;
    for (args) |x| list = try expr_mod.listAppend(p, list, try expr_mod.exprDup(p.arena, x));
    e.x = .{ .list = list };
    e.flags.HasFunc = true;
    // (Not a call of the statement's, whose literals are the user's.)
    e.flags.FromDDL = true;
    expr_mod.setHeight(e);
    return e;
}

/// defaultValue() of a tree, for a statement run in SQLite's dialect
/// (alter.zig's ADD COLUMN).
pub fn defaultTree(a: std.mem.Allocator, e: *tree.Expr, col: Logical) error{OutOfMemory}!*tree.Expr {
    const form = currentTree(e) orelse return e;
    const t = taken(form, col) orelse return e;
    const now = try treeCall(a, e, dttz.now_as_name, &.{try tree.expr(a, e.pos, e.pos, .{ .integer = try std.fmt.allocPrint(a, "{d}", .{@backingInt(t.kind)}) })});
    return if (t.func) |f| treeCall(a, e, f, &.{now}) else now;
}

/// Whether `e` is the current time or date and nothing more.
pub fn isCurrent(e: *const tree.Expr) bool {
    return currentTree(e) != null;
}

fn currentTree(e: *const tree.Expr) ?Current {
    if (e.kind != .func) return null;
    const f = e.kind.func;
    var z: [2][]const u8 = undefined;
    if (f.args.len > z.len) return null;
    for (f.args, z[0..f.args.len]) |x, *s| s.* = if (x.kind == .string) x.kind.string else return null;
    return currentForm(f.name.text, z[0..f.args.len]);
}

fn treeCall(a: std.mem.Allocator, at: *const tree.Expr, name: []const u8, args: []const *tree.Expr) error{OutOfMemory}!*tree.Expr {
    return tree.expr(a, at.pos, at.end, .{ .func = try tree.new(a, tree.Func, .{ .name = .{ .text = name, .pos = at.pos }, .args = try a.dupe(*tree.Expr, args) }) });
}

/// The function a DEFAULT of type `from` is stored through in a column
/// of type `to`, null for none.
pub fn assignment(from: Logical, to: Logical) ?[:0]const u8 {
    if (from == to) return null;
    switch (to) {
        .text, .varchar, .char => return if (from == .timestamp_tz) dttz.out_name else null,
        .date, .time, .time_tz, .timestamp, .timestamp_tz => {},
        else => return null,
    }
    if (from == .timestamp_tz) return fromTzName(to);
    if (castName(from) == null) return null;
    return if (widens(from, to) and to != .timestamp) inputName(to) else castName(to);
}

/// Whether the DEFAULT `e` of a column of type `col` is chosen by the
/// types of its operands (ddltype.zig's defaultExpr()): one of the
/// current time, or that casts to a date or time, and is more than that.
pub fn chosenDefault(e: *const tree.Expr, col: Logical) bool {
    if (currentTree(e)) |f| return f == .now and (col == .text or col == .varchar or col == .char);
    return ofMoments(e);
}

fn ofMoments(e: *const tree.Expr) bool {
    if (currentTree(e) != null) return true;
    if (e.kind == .cast and e.kind.cast.mode == .func and std.mem.startsWith(u8, e.kind.cast.mode.func, "xq_pg_")) {
        const t = types.parse(.postgres, e.kind.cast.target_type);
        if (castName(t.logical) != null) return true;
    }
    var it = tree.Children.of(e);
    while (it.next()) |x| if (ofMoments(x)) return true;
    return false;
}

const tree = @import("../../ir/tree.zig");

/// A timestamptz[] stored as an array of `kind`, as text for .auto.
pub fn tzArrayInto(comptime kind: formatting.Kind) typing.Store.Case {
    return .{
        .types = .initOne(.array),
        .elements = .initOne(.timestamp_tz),
        .conv = .{ .def = dttz.def(dttz.array_as_name), .consts = .{ @backingInt(kind), 0 }, .n_consts = 1 },
    };
}

/// `e` without the unary + around it (`x IN (a)` is `x = +a`).
pub fn bare(e_arg: *Expr) *Expr {
    var e = e_arg;
    while (e.op == TK.UPLUS and e.left != null) e = e.left.?;
    return e;
}

/// Whether PostgreSQL casts `from` to `to` implicitly.
fn widens(from: Logical, to: Logical) bool {
    return switch (from) {
        .date => to == .timestamp or to == .timestamp_tz,
        .timestamp => to == .timestamp_tz,
        .time => to == .time_tz,
        else => false,
    };
}

/// Operand `x_arg` made a value of type `want`, in place: a literal and a
/// parameter read as it, a value of a type that widens to it cast;
/// whether it changed.
pub fn readAs(c: *Ctx, x_arg: *Expr, want: Logical) Error!bool {
    const x = bare(x_arg);
    switch (x.op) {
        TK.STRING => {
            const now = try literal(c, x, want);
            try wrap(c, x, if (now) castName(want).? else inputName(want), want);
        },
        TK.VARIABLE => {
            // (One the client declared a type for is of that.)
            const l = logical(c, x);
            const own = if (castName(l) != null) l else want;
            try wrap(c, x, inputName(own), own);
            if (own != want) _ = try readAs(c, x, want);
        },
        TK.NULL => return false,
        else => {
            const l = logical(c, x);
            if (l == want or !widens(l, want)) return false;
            try wrap(c, x, if (want == .timestamp) castName(want).? else inputName(want), want);
        },
    }
    return true;
}

fn wrap(c: *Ctx, x: *Expr, name: []const u8, l: Logical) Error!void {
    try wrapIn(c, x, name, &.{});
    x.xq_type = typing.plain(l);
}

/// String literal `x` read now as type `want` and replaced by the value;
/// false if it is to be read when the statement runs ('now'). Fails the
/// statement, at the literal, if it is none.
fn literal(c: *Ctx, x: *Expr, want: Logical) Error!bool {
    // (ALTER ... RENAME finds names by the texts of the Exprs.)
    if (c.p.inRenameObject()) return true;
    const kind = dttz.Kind.of(want).?;
    var bad: dttz.Bad = .{};
    var buf: pgdt.Buf = undefined;
    const z = dttz.read(c.p.db, kind, x.token(), null, &bad, &buf) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Special => return false,
        error.Bad => return c.fail(x, .{ .sqlstate = bad.state }, "{s}", .{bad.msg}),
    };
    // (xq_pg_time() makes it 00:00:00.)
    if (kind == .time and std.mem.eql(u8, z, "24:00:00")) return false;
    var tzbuf: pgdt.Buf = undefined;
    try setToken(c, x, if (kind == .timestamptz) utcText(z, &tzbuf) else z);
    return true;
}

/// Stored timestamptz `z` with its offset, as a literal says it.
fn utcText(z: []const u8, buf: *pgdt.Buf) []const u8 {
    return pgdt.formatTimestampTz(pgdt.parseTimestamp(z, true) catch return z, 0, false, buf);
}

fn setToken(c: *Ctx, x: *Expr, z: []const u8) Error!void {
    if (!std.mem.eql(u8, x.token(), z)) x.u = .{ .token = try c.p.arena.dupeSentinel(u8, z, 0) };
}

/// A cast to a date or time `want` (the call `e` of castName(), of one
/// argument), by the type of its argument; whether it changed.
fn cast(c: *Ctx, e: *Expr, want: Logical) Error!bool {
    const x = operand.args(e)[0].expr.?;
    var changed = false;
    switch (x.op) {
        TK.STRING => {
            if (try literal(c, x, want)) return false;
            try c.rename(e, inputName(want));
            return false;
        },
        TK.NULL => return false,
        TK.VARIABLE => {
            const l = logical(c, x);
            if (castName(l) == null or l == want) {
                try c.rename(e, inputName(want));
                return false;
            }
            changed = try readAs(c, x, l);
        },
        else => {},
    }
    const l = logical(c, x);
    if (l == want) return changed;
    if (l == .timestamp_tz) {
        try c.rename(e, fromTzName(want));
    } else if (widens(l, want) and want != .timestamp) {
        try c.rename(e, inputName(want));
    } else switch (l) {
        // Text, and what the core does not know.
        .text, .varchar, .char, .unknown => try c.rename(e, inputName(want)),
        else => {},
    }
    return changed;
}

/// The type all of `xs` (and `first`) are made: of the dates and
/// timestamps, or of the times, among them the widest; null if there is
/// none, or a value of another type.
fn commonType(c: *Ctx, first: ?*Expr, xs: []const *Expr) ?Logical {
    var want: ?Logical = null;
    for (0..xs.len + 1) |i| {
        const x = bare(if (i == 0) first orelse continue else xs[i - 1]);
        if (x.op == TK.STRING or x.op == TK.NULL) continue;
        const l = logical(c, x);
        if (castName(l) == null) {
            if (x.op == TK.VARIABLE or l == .unknown) continue;
            return null;
        }
        const w = want orelse {
            want = l;
            continue;
        };
        if (widens(w, l)) want = l else if (w != l and !widens(l, w)) return null;
    }
    return want;
}

/// `xs` (and `first`), which PostgreSQL makes one type (coalesce(), a
/// CASE's results, VALUES): their common date or time type; whether one
/// was changed.
pub fn common(c: *Ctx, first: ?*Expr, xs: []const *Expr) Error!bool {
    const want = commonType(c, first, xs) orelse return false;
    var changed = if (first) |f| try readAs(c, f, want) else false;
    for (xs) |x| {
        if (try readAs(c, x, want)) changed = true;
    }
    return changed;
}

/// common() of the items of a list.
pub fn commonItems(c: *Ctx, first: ?*Expr, items: []const int.ExprListItem) Error!bool {
    var xs: [64]*Expr = undefined;
    if (items.len > xs.len) {
        const all = try c.p.arena.alloc(*Expr, items.len);
        for (items, all) |item, *x| x.* = item.expr.?;
        return common(c, first, all);
    }
    for (items, xs[0..items.len]) |item, *x| x.* = item.expr.?;
    return common(c, first, xs[0..items.len]);
}

/// The operands of an operator's row that are dates or times (`want`).
pub fn operands(c: *Ctx, x: *Expr, want: Logical) Error!void {
    if (castName(want) != null) _ = try readAs(c, x, want);
}

/// A CASE: its results of one type, its WHEN values that of its base.
pub fn case(c: *Ctx, e: *Expr, comptime isResult: fn (n: usize, i: usize) bool) Error!bool {
    if (!e.useXList()) return false;
    const items = (e.x.list orelse return false).slice();
    var of: [2]std.ArrayList(*Expr) = @splat(.empty);
    for (items, 0..) |item, i| try of[@intFromBool(isResult(items.len, i))].append(c.p.arena, item.expr.?);
    const a = if (e.left) |b| try common(c, b, of[0].items) else false;
    return try common(c, null, of[1].items) or a;
}

/// A timestamptz, or an array of them, made text (::text, ||, concat()):
/// its output in the session's zone; whether `x` was one.
pub fn asText(c: *Ctx, x: *Expr) Error!bool {
    if (logical(c, x) == .timestamp_tz) {
        if (x.op == TK.VARIABLE) _ = try readAs(c, x, .timestamp_tz);
        try wrapIn(c, x, dttz.out_name, &.{});
    } else if (isTzArray(c, x)) {
        try wrapIn(c, x, dttz.array_as_name, &.{try int32(c, 0)});
    } else return false;
    x.xq_type = typing.plain(.text);
    return true;
}

pub fn isTzArray(c: *const Ctx, x: *const Expr) bool {
    const t = operand.typeOfExpr(c, x);
    return t.logical == .array and t.element == .timestamp_tz;
}

/// An argument of a function that builds JSON: a timestamp as ISO 8601
/// writes it (JsonEncodeDateTime()); null for another type.
pub fn jsonArg(c: *Ctx, item: *int.ExprListItem) Error!?*Expr {
    const x = item.expr.?;
    switch (logical(c, x)) {
        .timestamp_tz => {
            if (x.op == TK.VARIABLE) _ = try readAs(c, x, .timestamp_tz);
            return try c.call(dttz.iso_name, &.{x});
        },
        .timestamp => return try c.call(dttz.ts_iso_name, &.{x}),
        .array => switch (operand.typeOfExpr(c, x).element) {
            .timestamp_tz => return try c.call(dttz.array_as_name, &.{ x, try int32(c, dttz.iso_kind) }),
            .timestamp => return try c.call(dttz.ts_iso_array_name, &.{x}),
            else => return null,
        },
        else => return null,
    }
}

/// A string literal or parameter that stands for a timestamptz[]
/// (`tz = ANY ('{...}')`), read in the session; whether it was one.
pub fn readTzArray(c: *Ctx, x: *Expr) Error!bool {
    switch (x.op) {
        TK.STRING => try wrapIn(c, x, if (try arrayLiteral(c, x)) array.inputName(.timestamp_tz) else dttz.in_array_name, &.{}),
        TK.VARIABLE => try wrapIn(c, x, dttz.in_array_name, &.{}),
        else => return false,
    }
    x.xq_type = try c.named("timestamp with time zone[]");
    return true;
}

/// literal() of a timestamptz[].
fn arrayLiteral(c: *Ctx, x: *Expr) Error!bool {
    if (c.p.inRenameObject()) return true;
    const a = c.p.arena;
    var bad: dttz.Bad = .{};
    const z = dttz.readArray(c.p.db, a, x.token(), null, &bad) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Special => return false,
        // (A malformed array: its input's own error, with its DETAIL.)
        error.Bad => return if (std.mem.eql(u8, &bad.state, "22P02")) true else c.fail(x, .{ .sqlstate = bad.state }, "{s}", .{bad.msg}),
    };
    try setToken(c, x, try array.rezone(a, z, null) orelse z);
    return true;
}

/// A cast to an array of `el` (the call `e` of array.inputName()).
fn castArray(c: *Ctx, e: *Expr, el: array.Elem) Error!bool {
    const x = operand.args(e)[0].expr.?;
    const t = operand.typeOfExpr(c, x);
    if (el == .timestamptz) {
        if (x.op == TK.STRING) {
            if (!try arrayLiteral(c, x)) try c.rename(e, dttz.in_array_name);
        } else if (x.op != TK.NULL and !isTzArray(c, x)) try c.rename(e, dttz.in_array_name);
        return false;
    }
    if (t.logical != .array or t.element != .timestamp_tz) return false;
    const kind: formatting.Kind = switch (el) {
        .timestamp => .timestamp,
        .date => .date,
        .time => .time,
        .timetz => .timetz,
        .text => .auto,
        else => return false,
    };
    try c.toCall(e, dttz.array_as_name, &.{ x, try int32(c, @backingInt(kind)) });
    return true;
}

/// Argument `i`, the zone of a function of any session (timezone(),
/// date_trunc(), date_add() ...): an abbreviation that is another offset
/// in the session's zone than in PostgreSQL's list (PST in Asia/Manila)
/// is that zone's, said as the POSIX string of the offset: a literal
/// here, another by dttz.zone_name. The text of a schema keeps the call
/// without it (ddltype.zig does not know it): its functions are of no
/// session.
fn zoneOf(c: *Ctx, items: []int.ExprListItem, i: usize) Error!void {
    if (i >= items.len) return;
    const x = items[i].expr.?;
    const now = @import("../../util/platform.zig").now().sec;
    if (c.p.inRenameObject() or x.flags.FromDDL or !timezone.hasOwnAbbreviations(c.p.db, now)) return;
    if (x.op == TK.STRING) {
        var buf: [64]u8 = undefined;
        const s = timezone.ownAsPosix(c.p.db, x.token(), now, &buf) orelse return;
        return setToken(c, x, try c.p.arena.dupe(u8, s));
    }
    if (logical(c, x) == .interval or (x.op == TK.FUNCTION and std.ascii.eqlIgnoreCase(x.token(), dttz.zone_name))) return;
    try wrapIn(c, x, dttz.zone_name, &.{});
}

/// The calls of dates and times that the types of their arguments
/// choose; whether it changed `e`, null for another call.
pub fn call(c: *Ctx, e: *Expr, n: []const u8, items: []int.ExprListItem) Error!?bool {
    const which = calls.get(n) orelse {
        if (items.len == 1) if (array.inputElem(n)) |el| return try castArray(c, e, el);
        return null;
    };
    switch (which) {
        .at_zone => if (items.len > 1) try zoneOf(c, items, 0),
        .date_trunc, .date_add => try zoneOf(c, items, 2),
        .make => try zoneOf(c, items, 6),
        else => {},
    }
    const x = if (items.len > 0) items[0].expr.? else {
        // CURRENT_DATE, CURRENT_TIME (SQLite's of UTC).
        if (which != .current) return null;
        try c.toCall(e, dttz.now_as_name, &.{try int32(c, @backingInt(@as(formatting.Kind, if (std.mem.eql(u8, n, "current_date")) .date else .timetz)))});
        return true;
    };
    switch (which) {
        .cast => |want| return if (items.len == 1) try cast(c, e, want) else null,
        .to_char => {
            if (items.len != 2) return null;
            const l = logical(c, x);
            if (l != .timestamp_tz and l != .date) return null;
            // (A date is cast to timestamptz, as PostgreSQL has no to_char()
            // of one.)
            _ = try readParam(c, x);
            _ = try readAs(c, x, .timestamp_tz);
            try c.toCall(e, "xq_pg_tz_to_char", &.{ x, items[1].expr.? });
            return true;
        },
        .to_timestamp => {
            if (items.len != 2) return null;
            try c.rename(e, "xq_pg_tz_to_timestamp");
            return false;
        },
        .date_trunc => {
            if (items.len < 2) return null;
            const v = items[1].expr.?;
            const l = logical(c, v);
            // date_trunc(unit, x, zone) is of a timestamptz only.
            if (l != .timestamp_tz and l != .date and items.len != 3) return null;
            _ = try readParam(c, v);
            _ = try readAs(c, v, .timestamp_tz);
            try c.rename(e, "xq_pg_tz_trunc");
            return true;
        },
        .date_bin => {
            if (items.len != 3) return null;
            const a = items[1].expr.?;
            const b = items[2].expr.?;
            var want = commonType(c, a, &.{b}) orelse return null;
            if (want == .date) want = .timestamp_tz;
            const changed = try readAs(c, a, want);
            return try readAs(c, b, want) or changed;
        },
        .date_add => return try readAs(c, x, .timestamp_tz),
        .age => {
            var xs: [2]*Expr = .{ x, x };
            if (items.len == 2) xs[1] = items[1].expr.?;
            var want = commonType(c, x, xs[1..items.len]) orelse .timestamp_tz;
            if (want == .date) want = .timestamp_tz;
            if (want == .time or want == .time_tz) return null;
            for (xs[0..items.len]) |a| _ = try readAs(c, a, want);
            const tz = want == .timestamp_tz;
            if (items.len == 1) {
                // age(x): from x to the midnight today began with.
                if (!tz) return true;
                const today = try c.call("xq_pg_tz_today", &.{});
                try c.toCall(e, "xq_pg_tz_age", &.{ try c.call(inputName(.timestamp_tz), &.{today}), x });
                return true;
            }
            try c.rename(e, if (tz) "xq_pg_tz_age" else "xq_pg_age");
            return true;
        },
        .at_zone => {
            // timezone(x): x AT LOCAL.
            const v = items[items.len - 1].expr.?;
            if (v.op == TK.STRING or v.op == TK.VARIABLE) {
                _ = try readAs(c, v, if (castName(logical(c, v)) != null) logical(c, v) else .timestamp_tz);
            }
            switch (logical(c, v)) {
                .date => _ = try readAs(c, v, .timestamp_tz),
                .time => _ = try readAs(c, v, .time_tz),
                else => {},
            }
            const l = logical(c, v);
            if (l == .time_tz) {
                if (items.len == 1) {
                    try c.rename(e, "xq_pg_timetz_local");
                } else try c.toCall(e, "xq_pg_timetz_at", &.{ x, v });
                return true;
            }
            if (items.len == 1) {
                if (l == .timestamp_tz) try c.rename(e, fromTzName(.timestamp)) else try c.rename(e, inputName(.timestamp_tz));
                e.xq_type = typing.unknown;
                return true;
            }
            return null;
        },
        .part => {
            if (items.len != 4) return null;
            const v = items[1].expr.?;
            _ = try readParam(c, v);
            const kind: formatting.Kind = .of(logical(c, v));
            const numeric = try int32(c, @intFromBool((typing.intLiteral(items[3].expr.?) orelse 0) == 1));
            switch (kind) {
                .timestamptz => try c.toCall(e, "xq_pg_tz_part", &.{ x, v, numeric }),
                .timestamp, .date, .time, .timetz => try c.toCall(e, "xq_pg_ts_part", &.{ x, v, numeric, try int32(c, @backingInt(kind)) }),
                else => return null,
            }
            return true;
        },
        .series => {
            // Dates are cast to timestamptz, the preferred type.
            var want = commonType(c, x, &.{items[1].expr.?}) orelse .timestamp_tz;
            if (want != .timestamp or items.len == 4) want = .timestamp_tz;
            _ = try readAs(c, x, want);
            _ = try readAs(c, items[1].expr.?, want);
            try c.rename(e, if (want == .timestamp) dttz.series_name ++ "_ts" else dttz.series_name ++ "_tz");
            return true;
        },
        .current, .make => return null,
        .text => return if (try asText(c, x)) true else null,
        // lag(x, n, y): y of x's type.
        .offset => return if (items.len == 3 and try common(c, x, &.{items[2].expr.?})) true else null,
        .element => |i| {
            // An element in the text of the elements of a timestamptz[].
            if (items.len < 2 or !isTzArray(c, items[1 - i].expr.?)) return null;
            var changed = try readAs(c, items[i].expr.?, .timestamp_tz);
            if (items.len > 2 and std.mem.eql(u8, n, "array_replace")) if (try readAs(c, items[2].expr.?, .timestamp_tz)) {
                changed = true;
            };
            return if (changed) true else null;
        },
        .arrays => {
            if (items.len != 2) return null;
            const y = items[1].expr.?;
            if (isTzArray(c, x)) _ = try readTzArray(c, y) else if (isTzArray(c, y)) _ = try readTzArray(c, x);
            return null;
        },
        .now => {
            // Written as a timestamptz is (".12", not ".120"), which
            // compares equal to what the clients send back.
            if (currentOf(e) != .now) return null;
            try c.toCall(e, dttz.now_as_name, &.{try int32(c, @backingInt(formatting.Kind.timestamptz))});
            return true;
        },
        .array_json => {
            const v = try jsonArg(c, &items[0]) orelse return null;
            items[0].expr = v;
            return null;
        },
        .text_array => {
            // array_to_string(): the elements' output.
            return if (isTzArray(c, x)) try asText(c, x) else null;
        },
    }
}

/// A parameter the client declared a date or time: read as it.
fn readParam(c: *Ctx, x: *Expr) Error!bool {
    if (x.op != TK.VARIABLE) return false;
    const l = logical(c, x);
    return if (castName(l) != null) readAs(c, x, l) else false;
}

const Choice = union(enum) {
    cast: Logical,
    to_char,
    to_timestamp,
    date_trunc,
    date_bin,
    date_add,
    age,
    at_zone,
    part,
    series,
    text_array,
    current,
    make,
    text,
    offset,
    /// The argument that is an element of the other, an array.
    element: u1,
    array_json,
    /// Of two arrays.
    arrays,
    /// now(), as the parser writes it.
    now,
};

const calls = std.StaticStringMap(Choice).initComptime(.{
    .{ "xq_pg_date", Choice{ .cast = .date } },
    .{ "xq_pg_time", Choice{ .cast = .time } },
    .{ "xq_pg_timetz", Choice{ .cast = .time_tz } },
    .{ "xq_pg_timestamp", Choice{ .cast = .timestamp } },
    .{ "xq_pg_timestamptz", Choice{ .cast = .timestamp_tz } },
    .{ "to_char", .to_char },
    .{ "to_timestamp", .to_timestamp },
    .{ "date_trunc", .date_trunc },
    .{ "date_bin", .date_bin },
    .{ "date_add", .date_add },
    .{ "date_subtract", .date_add },
    .{ "age", .age },
    .{ "timezone", .at_zone },
    .{ "xq_pg_at_time_zone", .at_zone },
    .{ "xq_pg_part", .part },
    .{ dttz.series_name, .series },
    .{ "array_to_string", .text_array },
    .{ "current_date", .current },
    .{ "current_time", .current },
    .{ "make_timestamptz", .make },
    // (The other functions of a type's name are of no call: 42883.)
    .{ "date", Choice{ .cast = .date } },
    .{ "time", Choice{ .cast = .time } },
    .{ "quote_literal", .text },
    .{ "quote_nullable", .text },
    .{ "lag", .offset },
    .{ "lead", .offset },
    .{ "array_append", Choice{ .element = 1 } },
    .{ "array_remove", Choice{ .element = 1 } },
    .{ "array_replace", Choice{ .element = 1 } },
    .{ "array_position", Choice{ .element = 1 } },
    .{ "array_positions", Choice{ .element = 1 } },
    .{ "array_prepend", Choice{ .element = 0 } },
    .{ "array_to_json", .array_json },
    .{ "xq_pg_array_overlap", .arrays },
    .{ "xq_pg_array_contains", .arrays },
    .{ "xq_pg_jsonb_contains", .arrays },
    .{ "xq_pg_array_cat2", .arrays },
    .{ "array_cat", .arrays },
    .{ "strftime", .now },
});

/// Whether `name` is a cast of one argument that cast() or castArray()
/// chooses in the place of another.
pub fn isCast(name: []const u8) bool {
    return std.mem.eql(u8, name, dttz.in_array_name) or std.StaticStringMap(void).initComptime(.{
        .{"xq_pg_in_date"}, .{"xq_pg_in_time"}, .{"xq_pg_in_timetz"}, .{"xq_pg_in_timestamp"}, .{"xq_pg_in_timestamptz"},
        .{"xq_pg_tz_date"}, .{"xq_pg_tz_time"}, .{"xq_pg_tz_timetz"}, .{"xq_pg_tz_timestamp"},
    }).has(name);
}

/// Whether an error (its message `msg`) is of a literal that is no date
/// or time, or of an unknown time zone in one.
pub fn isInputError(state: ?int.ErrorState, msg: []const u8) bool {
    const z = (state orelse return false).sqlstate;
    if (std.mem.startsWith(u8, msg, "time zone \"")) return true;
    for ([_][]const u8{ "22007", "22008", "22009" }) |s| if (std.mem.eql(u8, &z, s)) return true;
    return false;
}

/// The functions wrapped around an operand, in place (ddltype.zig's
/// wrappers), and those put in the place of another call.
pub const wrappers = [_][]const u8{
    "xq_pg_date",    "xq_pg_time",       "xq_pg_timetz",     "xq_pg_timestamp",              "xq_pg_timestamptz",
    "xq_pg_in_date", "xq_pg_in_time",    "xq_pg_in_timetz",  "xq_pg_in_timestamp",           "xq_pg_in_timestamptz",
    dttz.out_name,   dttz.array_as_name, dttz.in_array_name, array.inputName(.timestamp_tz),
};
pub const renames = [_][]const u8{
    "xq_pg_tz_to_char",        "xq_pg_tz_to_timestamp", "xq_pg_tz_trunc",     "xq_pg_tz_age",         "xq_pg_age",
    "xq_pg_timetz_at",         "xq_pg_timetz_local",    "xq_pg_tz_timestamp", "xq_pg_in_timestamptz", dttz.series_name ++ "_ts",
    dttz.series_name ++ "_tz",
        // (date(x), time(x).)
    "xq_pg_tz_date",         "xq_pg_tz_time",      "xq_pg_in_date",        "xq_pg_in_time",
};

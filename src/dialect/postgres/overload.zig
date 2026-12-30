//! PostgreSQL's choices by the types of operands (typing.Rules.overload
//! and .order_collation, see sql/typing.zig), made on the resolved
//! statement once its operands are typed: a column of a table, of a
//! subquery, a CTE or a view, a cast, a function's result.
//!
//!  - an arithmetic or bit operator (+ - * / %, unary -, & | << >>) is
//!    the row of operators.zig's table its operands' types choose: the
//!    engine's own operator for numbers, an engine function for dates,
//!    times, timestamps, intervals and jsonb's `-` (date + 1 is
//!    xq_pg_date_pli(d, 1)); `date + text` is an error. An operand of no
//!    known type leaves the operator to SQLite, except jsonb's `-`, which
//!    takes any right operand (as before the table: a SQLite column);
//!  - `a || b` with a jsonb operand (the other jsonb or of no type: a
//!    string literal, NULL, a parameter) is xq_pg_jsonb_concat(a, b);
//!    `json || json` is an error, as in PostgreSQL. `||` is not in the
//!    table: PostgreSQL's is text || anynonarray, of any type;
//!  - `->`, `->>`, `#>`, `#>>` (xq_pg_json_get() ...) of a jsonb operand
//!    call jsonb's functions (their results are normalized), of json
//!    json's (the text as written);
//!  - a comparison with a jsonb operand compares in jsonb's order
//!    (collation xq_pg_jsonb on the left operand), a string literal read
//!    as jsonb (xq_pg_jsonb()); `json = json` is an error; ORDER BY a
//!    jsonb value sorts in jsonb's order (orderCollation(), for the
//!    ORDER BY of a query, an aggregate and a window); intervals (BLOBs)
//!    compare by their keys and sort as BLOBs (an older database's TEXT
//!    in the collation xq_pg_interval): "intervals" below;
//!  - values of an enum compare and sort in the order of its labels, a
//!    collation of the type (enums.zig), min() and max() by it;
//!  - an argument of a function that builds JSON (to_json(),
//!    json_build_object(), json_agg(), xq_pg_row_json() ... : builders)
//!    is wrapped so that the function sees what it is (jfuncs.zig):
//!    json/jsonb in xq_pg_json()/xq_pg_jsonb() (the JSON subtype), a
//!    boolean in xq_pg_json_bool(), an array in xq_pg_array_to_json(), a
//!    double precision or real in xq_pg_float_json() (PostgreSQL's
//!    float8out() spelling: 100, 1e+20), a numeric of a known scale in
//!    xq_pg_numeric_json() (its digits: 1.50); json_agg() of rows or
//!    arrays is xq_pg_json_agg_rows() (a line break between them),
//!    array_to_json() of an array xq_pg_array_to_json();
//!  - numerics (repr/numeric.zig): their operators and functions
//!    compute with pkg/decimal's keys (xq_dec_add() ...), a comparison
//!    compares keys, a numeric made text, a double or JSON is converted;
//!  - a boolean made text: cast (`b::text`) and `||` by its cast,
//!    xq_pg_bool_text() ('true'), an argument of concat(), concat_ws(),
//!    format() by its output function, xq_pg_bool_out() ('t');
//!  - pg_typeof(x) of an x of a type known: xq_pg_typeof_as(x, 'bigint')
//!    (format_type()'s name), else the value's (catalog_funcs.zig);
//!  - an xq_pg_jsonb() (xq_pg_json()) no frontend typed around a call
//!    whose result is jsonb (json or jsonb) is that call: jtype.zig
//!    wraps every value stored into a jsonb (json) column, before the
//!    value's type is known.
//! What depends on names and the structure of FROM, not on types (a FROM
//! item as a row value, the columns of a JSON set-returning function,
//! `*` next to one) stays in jtype.zig, before lowering.
//!
//! The choices of each type PostgreSQL stores in a BLOB form of its own
//! (numeric, interval, uuid, jsonb) are in its module (repr/*.zig); what
//! each type does for IN, BETWEEN, CAST, GROUP BY and ORDER BY this file
//! asks its descriptor (repr.zig), the others it calls in the order of
//! its operators below.

const std = @import("std");
const typing = @import("../../sql/typing.zig");
const int = @import("../../sql/sqlite_int.zig");
const expr_mod = @import("../../sql/expr.zig");
const types = @import("types.zig");
const operators = @import("operators.zig");
const array = @import("array.zig");
const ctypes = @import("../../sql/types.zig");
const repr = @import("repr.zig");
const interval = @import("repr/interval.zig");
const uuid = @import("repr/uuid.zig");
const jsonb = @import("repr/jsonb.zig");
const numeric = @import("repr/numeric.zig");
const operand = @import("operand.zig");
const bytea = @import("bytea.zig");
const integer = @import("integer.zig");
const formatting = @import("formatting.zig");
const enums = @import("enums.zig");
const netops = @import("netops.zig");
const enumcat = @import("enumcat.zig");

const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const Error = typing.Error;
const Logical = @import("../../sql/types.zig").Logical;

const logical = operand.logical;
const nameOf = operand.nameOf;
const isCall = operand.isCall;
const calls = operand.calls;
const dtcompare = @import("dtcompare.zig");
const dtcast = @import("dtcast.zig");
const args = operand.args;
const int32 = operand.int32;
const typeOfExpr = operand.typeOfExpr;

pub fn overload(c: *Ctx, e: *Expr) Error!bool {
    // An Expr of the schema's text (a view's, moved out of it by a
    // window's rewrite or a flattening) means what that text says: the
    // choices of this dialect are written there as functions.
    if (e.flags.FromDDL) return false;
    try @import("srftype.zig").typeExpr(c, e);
    if (try bytea.unnested(c, e)) return true;
    return switch (e.op) {
        TK.CONCAT => concat(c, e),
        TK.MINUS => minus(c, e),
        TK.PLUS, TK.STAR, TK.SLASH, TK.REM, TK.UMINUS, TK.BITNOT, TK.BITAND, TK.BITOR, TK.LSHIFT, TK.RSHIFT => arith(c, e),
        TK.EQ, TK.NE, TK.LT, TK.LE, TK.GT, TK.GE, TK.IS, TK.ISNOT => compare(c, e),
        TK.FUNCTION, TK.AGG_FUNCTION => call(c, e),
        TK.IN => {
            if (e.useXList()) for (args(e)) |i| try systemName(c, e.left.?, i.expr.?);
            return try bytea.list(c, e) or try boolList(c, e) or try enums.listOf(c, e) or try netops.list(c, e) or try dtcompare.list(c, e) or try repr.list(c, e);
        },
        TK.BETWEEN => {
            if (try bytea.list(c, e)) return true;
            const b = try boolBetween(c, e);
            return try enums.listOf(c, e) or try netops.list(c, e) or try dtcompare.list(c, e) or try repr.list(c, e) or b;
        },
        TK.CAST => try textCast(c, e) or try bytea.cast(c, e) or try repr.cast(c, e),
        TK.CASE => {
            try enumCase(c, e);
            const b = try bytea.case(c, e, caseResult) or try boolCase(c, e);
            const d = try dtcast.case(c, e, caseResult);
            return try netops.case(c, e, caseResult) or try numeric.numericCase(c, e) or b or d;
        },
        TK.COLUMN => numeric.numericColumn(c, e),
        TK.INTEGER, TK.FLOAT => numeric.exactLiteral(c, e),
        else => false,
    };
}

/// ORDER BY an array, an enum: in its type's order; an interval, jsonb: their
/// descriptors' (repr.orderCollation()).
pub fn orderCollation(c: *Ctx, id: typing.TypeId, e: *const Expr) ?[:0]const u8 {
    const t = typing.typeOf(c.p.db, id);
    if (enums.ofType(c.p.db, id) orelse enums.ofArray(c.p.db, id)) |en| return en.collation(c.p.arena) catch {
        c.p.db.oomFault();
        return null;
    };
    if (netops.orderCollation(t)) |coll| return coll;
    if (t.logical == .array) return arrayCollation(t);
    return repr.orderCollation(c, id, e);
}

/// The literals of a CASE of an enum: its results', and those its base
/// is compared with.
fn enumCase(c: *Ctx, e: *Expr) Error!void {
    if (!e.useXList()) return;
    const items = (e.x.list orelse return).slice();
    const n = items.len;
    var of: [2]std.ArrayList(*Expr) = @splat(.empty);
    if (e.left) |b| try of[0].append(c.p.arena, b);
    for (items, 0..) |i, k| {
        const result = caseResult(n, k);
        if (result or e.left != null) try of[@intFromBool(result)].append(c.p.arena, i.expr.?);
    }
    for (of) |l| try enums.commonItems(c, l.items);
}

fn concat(c: *Ctx, e: *Expr) Error!bool {
    const l = e.left orelse return false;
    const r = e.right orelse return false;
    if (isArray(c, l) or isArray(c, r)) return arrayConcat(c, e, l, r);
    if (try bytea.concat(c, e)) return true;
    if (try uuid.uuidConcat(c, e)) return true;
    if (try numeric.numericText(c, l) or try numeric.numericText(c, r)) return true;
    const ln = try netops.asText(c, l);
    if (try netops.asText(c, r) or ln) return true;
    const lb = try boolText(c, l, "xq_pg_bool_text");
    if (try boolText(c, r, "xq_pg_bool_text") or lb) return true;
    const lz = try dtcast.asText(c, l);
    if (try dtcast.asText(c, r) or lz) return true;
    const lf = try floatText(c, l);
    if (try floatText(c, r) or lf) return true;
    // text || interval: the interval's text.
    if (logical(c, l) == .interval or logical(c, r) == .interval) {
        if (logical(c, l) == .interval) e.left = try interval.ivText(c, l);
        if (logical(c, r) == .interval) e.right = try interval.ivText(c, r);
        return true;
    }
    if (logical(c, l) == .json and logical(c, r) == .json) return c.failFields(e, .of("42883"), .{ .message = "operator does not exist: json || json", .hint = operators.hint(.not_exist) });
    return jsonb.concat(c, e, l, r);
}

/// `a - b`: the table's, but jsonb minus an operand of no type the table
/// knows (a SQLite column, an int[]) deletes it, a key or the keys of
/// an array.
fn minus(c: *Ctx, e: *Expr) Error!bool {
    const l = e.left orelse return false;
    const r = e.right orelse return false;
    if (logical(c, l) == .jsonb and argOf(c, r) == null) {
        try c.toCall(e, if (arrayOf(c, r) != null) "xq_pg_jsonb_delete_keys" else "xq_pg_jsonb_delete", &.{ l, r });
        return true;
    }
    return arith(c, e);
}

/// What operand `x` is to the table: a string literal PostgreSQL's
/// unknown, a parameter or NULL one that never fails the statement, null
/// for an operand of no type the table knows.
fn argOf(c: *const Ctx, x: *const Expr) ?operators.Arg {
    switch (x.op) {
        TK.STRING => return .literal,
        TK.NULL => return .loose,
        // (One the client declared is of that type.)
        TK.VARIABLE => if (!typing.isDeclared(c.p, x)) return .loose,
        else => {},
    }
    const t = operators.T.of(typing.typeOf(c.p.db, x.xq_type), typing.spelling(c.p.db, x.xq_type)) orelse return null;
    return .{ .known = t };
}

/// An arithmetic or bit operator by operators.zig's table: an engine
/// function's row makes it a call; a parameter takes the type of the
/// row's operand (`ts + $1`: an interval).
fn arith(c: *Ctx, e: *Expr) Error!bool {
    const op: operators.Op = switch (e.op) {
        TK.PLUS => .add,
        TK.MINUS => .sub,
        TK.STAR => .mul,
        TK.SLASH => .div,
        TK.REM => .mod,
        TK.UMINUS => .neg,
        TK.BITNOT => .bit_not,
        TK.BITAND => .bit_and,
        TK.BITOR => .bit_or,
        TK.LSHIFT => .shl,
        TK.RSHIFT => .shr,
        else => return false,
    };
    var operands: [2]*Expr = undefined;
    operands[0] = e.left orelse return false;
    // -1.5: a literal (a number until a numeric's operator reads it).
    if (op == .neg and try numeric.minInt64(c, operands[0])) return true;
    if (op == .neg and numeric.numericLiteral(operands[0])) return false;
    // -x of a double precision or real: x * -1.0, its sign flipped (-0
    // of 0, float8um()), where SQLite's 0 - x keeps 0.
    if (op == .neg) switch (logical(c, operands[0])) {
        .float8, .float4 => |l| {
            const m = try expr_mod.expr(c.p.arena, TK.FLOAT, "-1.0");
            m.xq_type = typing.plain(l);
            e.op = TK.STAR;
            e.right = m;
            return true;
        },
        else => {},
    };
    const n: usize = if (op == .neg or op == .bit_not) 1 else 2;
    if (n == 2) operands[1] = e.right orelse return false;
    const row = try operatorRow(c, e, op, operands[0..n]) orelse return false;
    if (try numeric.numericOperands(c, row, operands[0..n]) and row.func == null) return true;
    const f = row.func orelse {
        // A string literal is read as the integer the row takes ('a' + 1
        // is invalid input for type integer, as in PostgreSQL), not by
        // SQLite's affinity.
        const changed = try intLiterals(c, row, operands[0..n]);
        e.left = operands[0];
        if (n == 2) e.right = operands[1];
        return changed;
    };
    // A string literal of an interval operand: PostgreSQL 18's input
    // (xq_pg_iv_in(x, -1)), as a cast reads it. The operators' functions
    // read text as the schemas that call them were written for.
    for (operands[0..n], row.args) |*x, t| if (t == .interval and x.*.op == TK.STRING) {
        const ivinput = @import("ivinput.zig");
        // In IntervalStyle sql_standard, its reading of a sign.
        var buf: [2]i64 = undefined;
        const consts = ivinput.inArgs(c.p.db, -1, &buf);
        var in_args: [3]*Expr = undefined;
        in_args[0] = x.*;
        for (consts, in_args[1..][0..consts.len]) |v, *arg| arg.* = try int32(c, @intCast(v));
        x.* = try c.call(ivinput.in_def.name, in_args[0 .. 1 + consts.len]);
    };
    try netops.literals(c, row, operands[0..n]);
    for (operands[0..n], row.args) |x, t| try dtcast.operands(c, x, t.logical());
    try c.toCall(e, f, operands[0..n]);
    return true;
}

/// Call `e`, the parser's of an operator with no opcode, made the call of
/// the row of `op` for `xs` (netops.zig's `<<=`, `&&`); whether it was.
fn operatorCall(c: *Ctx, e: *Expr, op: operators.Op, xs: []const *Expr) Error!bool {
    const row = try operatorRow(c, e, op, xs) orelse return false;
    try netops.literals(c, row, xs);
    e.xq_type = typing.unknown;
    try c.toCall(e, row.func.?, xs);
    return true;
}

/// The row of operator `op` (of expression `e`) for `operands` by
/// operators.zig's table, a parameter given the type of the row's
/// operand (`ts + $1`: an interval); null where the table leaves the
/// operator to SQLite (an operand of no type it knows, literals only, a
/// parameter or NULL that matches no row).
fn operatorRow(c: *Ctx, e: *Expr, op: operators.Op, operands: []const *Expr) Error!?*const operators.Entry {
    var ops: [2]operators.Arg = undefined;
    var known = false;
    var loose = false;
    for (operands, ops[0..operands.len]) |x, *a| {
        a.* = argOf(c, x) orelse return null;
        // A parameter another place made a date or time (`z >= $1 AND z <
        // $1 + interval '1 day'`): not of the other operand's type.
        if (a.* == .loose and x.op == TK.VARIABLE and operands.len == 2) {
            const other = logical(c, if (x == operands[0]) operands[1] else operands[0]);
            const l = logical(c, x);
            if (l != other and dtcast.isMoment(l) and (other == .interval or dtcast.isMoment(other))) {
                if (operators.T.of(typing.typeOf(c.p.db, x.xq_type), null)) |t| a.* = .{ .known = t };
            }
        }
        switch (a.*) {
            .known => known = true,
            .loose => loose = true,
            .literal => {},
        }
    }
    // Literals only: SQLite's.
    if (!known) return null;
    const given = ops[0..operands.len];
    const r = operators.resolve(op, given);
    const row = switch (r) {
        .entry => |row| row,
        else => {
            // A parameter or NULL may be of any type.
            if (loose) return null;
            var buf: [160]u8 = undefined;
            const msg = operators.message(r, op, given, &buf);
            return c.failFields(e, if (r == .not_unique) .of("42725") else .of("42883"), .{ .message = msg, .hint = if (operands.len == 1 and r == .not_exist) operators.unary_hint else operators.hint(r) });
        },
    };
    for (operands, given, row.args) |x, a, t| if (a == .loose and x.op == TK.VARIABLE and logical(c, x) != t.logical()) {
        try typing.retypeParam(c.p, x, try c.named(t.name()));
    };
    return row;
}

/// The string literals of `operands` read as the integer `row` takes
/// there (a literal of another type is left); whether one was.
fn intLiterals(c: *Ctx, row: *const operators.Entry, operands: []*Expr) Error!bool {
    var changed = false;
    for (operands, row.args) |*x, t| if (x.*.op == TK.STRING) {
        const cast = intInput(t) orelse continue;
        try c.readInput(cast, x.*);
        x.* = try c.call(cast, &.{x.*});
        changed = true;
    };
    return changed;
}

/// `a # b` (the parser's xq_pg_int_xor(a, b)): resolved as arith()'s
/// operators, of the table's rows of two integers of a type (`text #
/// text` does not exist); a string literal read as the row's integer.
fn xorCall(c: *Ctx, e: *Expr, items: []int.ExprListItem) Error!bool {
    var operands: [2]*Expr = .{ items[0].expr.?, items[1].expr.? };
    const row = try operatorRow(c, e, .bit_xor, &operands) orelse return false;
    const changed = try intLiterals(c, row, &operands);
    for (items, operands) |*item, x| item.expr = x;
    return changed;
}

/// The cast that reads a string literal compared with `x` as the type of
/// `x`, an integer or a float (a numeric's is numeric.numericCompare()).
fn numberInput(c: *Ctx, x: *Expr) ?[:0]const u8 {
    const l = logical(c, x);
    return intCast(l) orelse switch (l) {
        .float8 => "xq_pg_cast_float8",
        .float4 => "xq_pg_cast_float4",
        else => null,
    };
}

/// The cast that reads a string as an integer of type `t`.
pub fn intInput(t: operators.T) ?[]const u8 {
    return intCast(t.logical());
}

fn intCast(l: Logical) ?[:0]const u8 {
    return switch (l) {
        .int2 => integer.castName(.int2),
        .int4 => integer.castName(.int4),
        .int8 => integer.castName(.int8),
        else => null,
    };
}

fn compare(c: *Ctx, e: *Expr) Error!bool {
    const l = e.left orelse return false;
    const r = e.right orelse return false;
    // Rows: each pair of their values as a comparison of its own.
    if (l.op == TK.VECTOR and r.op == TK.VECTOR) {
        const xs = operand.args(l);
        const ys = operand.args(r);
        if (xs.len != ys.len) return false;
        var changed = false;
        for (xs, ys) |*x, *y| {
            var one: Expr = .{ .op = e.op, .left = x.expr, .right = y.expr, .w = e.w };
            if (!try compare(c, &one)) continue;
            // (Not one an operator's function was put for.)
            if (one.op != e.op) continue;
            x.expr = one.left;
            y.expr = one.right;
            changed = true;
        }
        return changed;
    }
    if (try enums.compare(c, e, l, r)) return true;
    if (isArray(c, l) or isArray(c, r)) return arrayCompare(c, e, l, r);
    if (try netops.compare(c, e, opText(e.op))) |changed| return changed;
    // A boolean against a string literal: the literal read as a boolean
    // (relispartition = 'f'), not compared as text. As PostgreSQL's
    // unknown, it is read when the statement is compiled: 'xyz' fails it
    // even where no row reaches the comparison.
    if (logical(c, l) == .boolean and try boolLiteral(c, r)) return true;
    if (logical(c, r) == .boolean and try boolLiteral(c, l)) return true;
    try systemName(c, l, r);
    try systemName(c, r, l);
    if (try bytea.compare(c, e, if (e.op == TK.IS or e.op == TK.ISNOT) "=" else opText(e.op))) return true;
    if (try uuid.uuidCompare(c, e)) return true;
    if (try dtcompare.compare(c, e)) return true;
    // A number against a string literal: the literal read as the number's
    // type (int4in(), float8in()), not compared as text (`10 > '7'`).
    // A choice by type, as an exact numeric is (Parse.xq_exact_numeric):
    // the untyped SQLite text of a view another dialect made compares
    // text.
    if (numberInput(c, l)) |f| if (r.op == TK.STRING) {
        try c.readInput(f, r);
        e.right = try c.call(f, &.{r});
        c.p.xq_exact_numeric = true;
        return true;
    };
    if (numberInput(c, r)) |f| if (l.op == TK.STRING) {
        try c.readInput(f, l);
        e.left = try c.call(f, &.{l});
        c.p.xq_exact_numeric = true;
        return true;
    };
    if (e.op != TK.IS and e.op != TK.ISNOT and logical(c, l) == .json and logical(c, r) == .json) {
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "operator does not exist: json {s} json", .{opText(e.op)}) catch unreachable;
        return c.failFields(e, .of("42883"), .{ .message = msg, .hint = operators.hint(.not_exist) });
    }
    if (try numeric.numericCompare(c, l, r)) return true;
    // Chosen already.
    if (l.op == TK.COLLATE and (std.ascii.eqlIgnoreCase(l.token(), jsonb.jsonb_collation) or std.ascii.eqlIgnoreCase(l.token(), interval.interval_collation))) return false;
    if (interval.intervalPair(c, l, r)) return interval.intervalCompare(c, e, l, r);
    return jsonb.compare(c, e, l, r);
}

/// A string literal `x` compared with `of`, a name of a catalog: read as
/// name's input reads it, cut at 63 bytes (longname.zig), in place.
fn systemName(c: *Ctx, of: *const Expr, x_arg: *Expr) Error!void {
    const x = if (x_arg.op == TK.UPLUS and x_arg.left != null) x_arg.left.? else x_arg;
    if (x.op != TK.STRING or x.token().len <= 63) return;
    const spelled = typing.spelling(c.p.db, of.xq_type) orelse return;
    if (!std.mem.eql(u8, spelled, "name")) return;
    x.u = .{ .token = try c.p.arena.dupeSentinel(u8, @import("longname.zig").read(c.p.db, x.token()), 0) };
}

/// Operand `x`, met by a boolean, read as one if a string literal (or
/// the +literal of `b IN ('t')`, which is `b = +'t'`), when the statement
/// is compiled (Ctx.readInput()), failing it if it is none: the literal
/// made xq_pg_bool('t') in place (so that ddltype.zig finds the call
/// where the literal was). Whether it was.
fn boolLiteral(c: *Ctx, x: *Expr) Error!bool {
    const lit = if (x.op == TK.UPLUS and x.left != null) x.left.? else x;
    if (lit.op != TK.STRING) return false;
    try c.readInput("xq_pg_bool", lit);
    const inner = try c.p.arena.create(Expr);
    inner.* = lit.*;
    lit.xq_type = typing.unknown;
    try c.toCall(lit, "xq_pg_bool", &.{inner});
    // Where it was (an error's offset, an ON clause).
    lit.w = inner.w;
    lit.flags.set(inner.flags.only(.{ .InnerON = true, .OuterON = true }));
    return true;
}

/// Operands of one common type (select_common_type(): an unknown
/// literal takes the type of the others) with a boolean among them: each
/// string literal read as a boolean (boolLiteral()), as PostgreSQL reads
/// `coalesce(b, 'yes')`, `'x' IN (b, true)`, `VALUES (true), ('no')`.
/// Whether one was.
fn boolCommon(c: *Ctx, xs: []const *Expr) Error!bool {
    if (try bytea.common(c, xs)) return true;
    for (xs) |x| {
        if (logical(c, x) == .boolean) break;
    } else return false;
    var changed = false;
    for (xs) |x| {
        if (try boolLiteral(c, x)) changed = true;
    }
    return changed;
}

/// boolCommon() of the items of `list` and `first`.
fn boolItems(c: *Ctx, first: ?*Expr, items: []int.ExprListItem) Error!bool {
    if (try bytea.commonItems(c, items)) return true;
    var any = if (first) |f| logical(c, f) == .boolean else false;
    for (items) |item| {
        if (logical(c, item.expr.?) == .boolean) any = true;
    }
    if (!any) return false;
    var changed = if (first) |f| try boolLiteral(c, f) else false;
    for (items) |item| {
        if (try boolLiteral(c, item.expr.?)) changed = true;
    }
    return changed;
}

/// `x IN (a, b ...)` (of two items or more: one is `x = +a`, compare()):
/// boolCommon() of `x` and the items, as PostgreSQL resolves the list's
/// common type and reads `b IN ('t', 'f')` and `'x' IN (b, true)` so.
fn boolList(c: *Ctx, e: *Expr) Error!bool {
    if (!e.useXList()) return false;
    const l = e.left orelse return false;
    const list = e.x.list orelse return false;
    return boolItems(c, l, list.slice());
}

/// `x BETWEEN a AND b`, which PostgreSQL makes `x >= a AND x <= b`: of a
/// boolean `x`, string literals `a` and `b` read as booleans; of a
/// boolean bound, a string literal `x` (compare()'s choice, of each
/// comparison).
fn boolBetween(c: *Ctx, e: *Expr) Error!bool {
    if (!e.useXList()) return false;
    const x = e.left orelse return false;
    const list = e.x.list orelse return false;
    if (list.len() != 2) return false;
    const lo = list.at(0).expr.?;
    const hi = list.at(1).expr.?;
    if (logical(c, x) == .boolean) {
        const a = try boolLiteral(c, lo);
        return try boolLiteral(c, hi) or a;
    }
    if (logical(c, lo) == .boolean or logical(c, hi) == .boolean) return boolLiteral(c, x);
    return false;
}

/// A compound's column (typing.Rules.unify): the rows of a VALUES list
/// are of one common type (boolCommon()); the terms of UNION, INTERSECT
/// and EXCEPT of the common type of each pair, from the left
/// (transformSetOperationTree()): `'yes' UNION SELECT false` is two
/// booleans, `'a' UNION SELECT 'b' UNION SELECT true` text before it
/// meets the boolean.
pub fn unify(c: *Ctx, xs: []const *Expr, terms: typing.Terms) Error!bool {
    try @import("params.zig").unify(c, xs);
    if (try netops.unify(c, xs)) return true;
    if (try numeric.unifyTerms(c, xs, terms == .distinct)) return true;
    if (try dtcast.common(c, null, xs)) return true;
    if (terms == .values) return boolCommon(c, xs);
    if (xs.len < 2) return false;
    if (try bytea.common(c, xs[0..2])) {
        _ = try bytea.common(c, xs);
        return true;
    }
    // The leftmost pair a boolean, or a literal of no type of its own
    // (a string, NULL) and a boolean: then the column is boolean.
    const first = xs[0];
    const unknown = first.op == TK.STRING or first.op == TK.NULL;
    if (logical(c, first) != .boolean and !(unknown and logical(c, xs[1]) == .boolean)) return false;
    var changed = false;
    for (xs) |x| {
        if (try boolLiteral(c, x)) changed = true;
    }
    return changed;
}

/// Whether item `i` of a CASE's list of `n` (pairs of a WHEN value and
/// its result, then the ELSE if `n` is odd) is a result: a THEN or the
/// ELSE. The others are WHEN values. Of boolCase() and ddltype.zig's
/// CASE, which find the literals it read.
pub fn caseResult(n: usize, i: usize) bool {
    return i % 2 == 1 or (n % 2 == 1 and i == n - 1);
}

/// CASE with a boolean result (THEN or ELSE): its string literal results
/// read as booleans (`CASE WHEN c THEN b ELSE 'yes' END`), as
/// select_common_type() makes them; of a boolean base expression (`CASE
/// b WHEN 't' ...`), its string literal WHEN values, each `b = 't'`,
/// read first (as transformCaseExpr() reads them). Whether one was.
fn boolCase(c: *Ctx, e: *Expr) Error!bool {
    if (!e.useXList()) return false;
    const list = e.x.list orelse return false;
    const items = list.slice();
    var changed = false;
    if (e.left) |base| if (logical(c, base) == .boolean) {
        for (items, 0..) |item, i| if (!caseResult(items.len, i)) {
            if (try boolLiteral(c, item.expr.?)) changed = true;
        };
    };
    const any = for (items, 0..) |item, i| {
        if (caseResult(items.len, i) and logical(c, item.expr.?) == .boolean) break true;
    } else false;
    if (!any) return changed;
    for (items, 0..) |item, i| if (caseResult(items.len, i)) {
        if (try boolLiteral(c, item.expr.?)) changed = true;
    };
    return changed;
}

fn opText(op: u8) []const u8 {
    return switch (op) {
        TK.NE => "<>",
        TK.LT => "<",
        TK.LE => "<=",
        TK.GT => ">",
        TK.GE => ">=",
        else => "=",
    };
}

fn call(c: *Ctx, e: *Expr) Error!bool {
    if (!isCall(e)) return false;
    var buf: [64]u8 = undefined;
    // The arguments of one common type: coalesce(b, 'yes'), greatest(),
    // least(), ARRAY[b, 'f'] (then made of booleans); nullif(a, b),
    // which is `a = b`.
    const of_one = common_args.has(nameOf(e, &buf));
    const b = of_one and (try boolItems(c, null, args(e)) or try dtcast.commonItems(c, null, args(e)));
    return try callOf(c, e) or b;
}

fn callOf(c: *Ctx, e: *Expr) Error!bool {
    var buf: [64]u8 = undefined;
    const n = nameOf(e, &buf);
    const items = args(e);
    if (std.mem.eql(u8, n, integer.defs.int_xor.name) and items.len == 2) return xorCall(c, e, items);
    if (try bytea.call(c, e, n, items)) return true;
    if (std.mem.eql(u8, n, "pg_typeof") and items.len == 1) return typeofCall(c, e, items[0].expr.?);
    // float8(x), float4(x): the casts (a real rounded to single precision).
    if (items.len == 1) {
        const cast: ?[]const u8 = if (std.mem.eql(u8, n, "float8")) "xq_pg_cast_float8" else if (std.mem.eql(u8, n, "float4")) "xq_pg_cast_float4" else null;
        if (cast) |f| {
            try c.rename(e, f);
            return true;
        }
    }
    if (try jsonbCast(c, n, items)) return true;
    // The casts to dates and times, and what is computed in the
    // session's zone.
    const dt = try dtcast.call(c, e, n, items);
    if (dt) |changed| return changed;
    // to_char(), gcd(), timezone() ... told the type of an argument.
    if (try kindCall(c, e, n, items)) return true;
    // The advisory locks, pg_notify(), hashtext().
    if (try @import("hash.zig").call(c, e, n, items)) |changed| return changed;
    if (try @import("advisory.zig").call(c, e, n, items)) |changed| return changed;
    if (try @import("notify.zig").call(c, e, n, items)) |changed| return changed;
    // The operators of jsonb operands.
    for (variants) |v| if (std.mem.eql(u8, n, v[0])) {
        if (items.len > 0 and logical(c, items[0].expr.?) == .jsonb) try c.rename(e, v[1]);
        return false;
    };
    // A boolean argument of a function of "any" made text: its output
    // (first: an argument of another type may decide the rest).
    var changed = false;
    if (any_text_functions.has(n)) for (items) |item| {
        if (try boolText(c, item.expr.?, "xq_pg_bool_out")) changed = true;
        if (try floatText(c, item.expr.?)) changed = true;
        if (try bytea.asText(c, item.expr.?)) changed = true;
        if (try dtcast.asText(c, item.expr.?)) changed = true;
    };
    if (try netops.call(c, e, n, items, operatorCall)) |x| return x or changed or try arrayCall(c, e, n, items);
    if (try interval.intervalCall(c, e, n, items)) |x| return x or changed;
    if (try enums.call(c, e, n, items)) return true;
    if (try arrayCall(c, e, n, items)) return true;
    if (try jsonb.textArgs(c, n, items)) changed = true;
    if (uuid.uuid_text_args.has(n)) for (items) |*item| {
        if (try uuid.uuidText(c, item)) changed = true;
    };
    if (try numeric.numericCall(c, e, n, items)) return true;
    const b = builderArgs(n);
    for (items, 0..) |*item, i| if (b.takes(i)) {
        if (try wrapArg(c, item)) changed = true;
    };
    if (std.mem.eql(u8, n, "json_agg") and items.len == 1 and (calls(items[0].expr.?, "xq_pg_row_json") or calls(items[0].expr.?, "xq_pg_array_to_json"))) {
        // json_agg() of rows or arrays: a line break between them.
        try c.rename(e, "xq_pg_json_agg_rows");
    } else if (std.mem.eql(u8, n, "array_to_json") and items.len >= 1 and items.len <= 2) {
        if (arrayOf(c, items[0].expr.?)) |num| {
            const p = c.p;
            var list = try expr_mod.listAppend(p, null, items[0].expr.?);
            list = try expr_mod.listAppend(p, list, if (items.len > 1) items[1].expr.? else try int32(c, 0));
            list = try expr_mod.listAppend(p, list, try int32(c, num));
            e.x = .{ .list = list };
            try c.rename(e, "xq_pg_array_to_json");
            changed = true;
        }
    } else if ((std.mem.eql(u8, n, "xq_pg_jsonb") or std.mem.eql(u8, n, "xq_pg_json")) and e.xq_type == typing.unknown and items.len == 1) {
        // A value stored into a jsonb/json column (jtype.zig) that is
        // jsonb/json already.
        const v = items[0].expr.?;
        const lv = logical(c, v);
        const to_jsonb = n.len == "xq_pg_jsonb".len;
        if (isCall(v) and !calls(v, "xq_pg_jsonb") and !calls(v, "xq_pg_json") and (lv == .jsonb or (!to_jsonb and lv == .json))) {
            const subt = e.flags.SubtArg;
            e.* = v.*;
            e.flags.SubtArg = subt;
            changed = true;
        }
    }
    return changed;
}

/// A cast `n` to a number or boolean of a jsonb: of the value it holds
/// (jfuncs.zig's jsonbScalar()). Whether it is one.
fn jsonbCast(c: *Ctx, n: []const u8, items: []int.ExprListItem) Error!bool {
    if (items.len != 1 and items.len != 3) return false;
    const ty: []const u8 = if (integer.castOf(n)) |w| w.name() else if (std.mem.eql(u8, n, "xq_dec"))
        "numeric"
    else if (std.mem.eql(u8, n, "xq_pg_cast_float8"))
        "double precision"
    else if (std.mem.eql(u8, n, "xq_pg_cast_float4"))
        "real"
    else if (std.mem.eql(u8, n, "xq_pg_bool"))
        "boolean"
    else
        return false;
    const x = items[0].expr.?;
    if (logical(c, x) != .jsonb) return false;
    try numeric.wrapIn(c, x, "xq_pg_jsonb_scalar", &.{try expr_mod.expr(c.p.arena, TK.STRING, ty)});
    return true;
}

/// A boolean `x` made text by `f` (SQLite's text of 1 is '1'): cast,
/// xq_pg_bool_text(x), 'true'; written by its output function,
/// xq_pg_bool_out(x), 't'. Whether it was a boolean.
fn boolText(c: *Ctx, x: *Expr, f: []const u8) Error!bool {
    if (logical(c, x) != .boolean) return false;
    try numeric.wrapIn(c, x, f, &.{});
    x.xq_type = typing.plain(.text);
    return true;
}

/// CAST(x AS TEXT) of a boolean (`b::text`, `b::varchar(5)`: substr() of
/// that cast) or of a double precision or real: of its text.
fn textCast(c: *Ctx, e: *Expr) Error!bool {
    const x = e.left orelse return false;
    if (!e.useUToken() or !std.ascii.eqlIgnoreCase(e.token(), "TEXT")) return false;
    return try boolText(c, x, "xq_pg_bool_text") or try floatText(c, x) or try bytea.asText(c, x) or try dtcast.asText(c, x) or try netops.asText(c, x);
}

/// A double precision or real `x` made text (`||`, concat(), ::text):
/// float8out()'s and float4out()'s text (xq_pg_float_text(x, real)), not
/// SQLite's (`1e10::float8::text` is `10000000000`, not `10000000000.0`).
fn floatText(c: *Ctx, x: *Expr) Error!bool {
    const l = logical(c, x);
    if (l != .float8 and l != .float4) return false;
    try numeric.wrapIn(c, x, "xq_pg_float_text", &.{try int32(c, @intFromBool(l == .float4))});
    x.xq_type = typing.plain(.text);
    return true;
}

/// The functions of arguments of any type that write each with its
/// type's output function.
const any_text_functions = std.StaticStringMap(void).initComptime(.{
    .{"concat"}, .{"concat_ws"}, .{"format"},
});

/// pg_typeof(x) of an `x` of a type known when the statement is compiled:
/// xq_pg_typeof_as(x, name), the type's name (format_type()'s: bigint,
/// character varying, an enum's name); of no type known the type of the
/// value (catalog_funcs.zig).
fn typeofCall(c: *Ctx, e: *Expr, x: *Expr) Error!bool {
    const spelled = typing.spelling(c.p.db, x.xq_type) orelse return false;
    if (spelled.len == 0) return false;
    var buf: [96]u8 = undefined;
    const name = if (enums.ofType(c.p.db, x.xq_type)) |t|
        try enumcat.shown(c.p.db, c.p.arena, t.name, false)
    else if (enums.ofArray(c.p.db, x.xq_type)) |t|
        try enumcat.shown(c.p.db, c.p.arena, t.name, true)
    else if (typing.typeOf(c.p.db, x.xq_type).logical == .unknown)
        spelled
    else
        @import("funcs.zig").typeName(&buf, @import("pgcatalog.zig").columnType(.postgres, spelled)[0], -1) orelse spelled;
    const s = try expr_mod.expr(c.p.arena, TK.STRING, try c.p.arena.dupe(u8, name));
    s.xq_type = typing.plain(.text);
    try c.toCall(e, "xq_pg_typeof_as", &.{ x, s });
    return true;
}

/// The functions whose arguments are of one common type (boolItems()).
const common_args = std.StaticStringMap(void).initComptime(.{
    .{"coalesce"}, .{"nullif"}, .{"greatest"}, .{"least"}, .{"xq_pg_array"},
});

/// json's functions of `->`, `->>`, `#>`, `#>>` and jsonb's.
const variants = [_]struct { []const u8, []const u8 }{
    .{ "xq_pg_json_get", "xq_pg_jsonb_get" },
    .{ "xq_pg_json_get_text", "xq_pg_jsonb_get_text" },
    .{ "xq_pg_json_path", "xq_pg_jsonb_path" },
    .{ "xq_pg_json_path_text", "xq_pg_jsonb_path_text" },
};

/// A call whose meaning depends on the type of an argument the value
/// does not tell (a timestamp, a timestamptz and a date are all TEXT; an
/// integer is an integer, a bigint or a smallint): `name(a, b)` is
/// `engine(a, b, told)`, `told` a constant after the call's arguments.
/// Keyed on the function (nameOf(): to_char for xq_postgres_to_char).
/// ddltype.zig brings the call back to the tree of what the schema keeps
/// (kindEngine()), so that a CHECK, an index, a generated column and a
/// view say the type their text reads; the constants are part of the
/// file format (formatting.Kind's numbers). The schema's text is never
/// chosen again (overload()'s FromDDL, Parse.xq_schema_text): an older
/// schema's xq_postgres_to_char(x, t) keeps reading x by its storage,
/// as its index entries and sqlite3 with the extension do.
pub const KindCall = struct {
    name: []const u8,
    engine: []const u8,
    told: Told,

    pub const Told = union(enum) {
        /// formatting.Kind of argument `i` (xq_pg_to_char(x, t, kind),
        /// formatting.zig; xq_pg_timezone(zone, x, kind), dtfuncs.zig).
        kind: u1,
        /// The width of the integers: 32, 64 if one is a bigint, 0 if
        /// one is a numeric (xq_pg_gcd(a, b, bits), builtins.zig).
        bits,
    };
};

pub const kind_calls = [_]KindCall{
    .{ .name = "to_char", .engine = "xq_pg_to_char", .told = .{ .kind = 0 } },
    .{ .name = "timezone", .engine = "xq_pg_timezone", .told = .{ .kind = 1 } },
    // `x AT TIME ZONE z` (the parser's xq_pg_at_time_zone(z, x)).
    .{ .name = "xq_pg_at_time_zone", .engine = "xq_pg_at_time_zone", .told = .{ .kind = 1 } },
    .{ .name = "gcd", .engine = "xq_pg_gcd", .told = .bits },
    .{ .name = "lcm", .engine = "xq_pg_lcm", .told = .bits },
};

/// The row of kind_calls whose engine function is `engine` (any case).
pub fn kindEngine(engine: []const u8) ?*const KindCall {
    for (&kind_calls) |*k| if (std.ascii.eqlIgnoreCase(engine, k.engine)) return k;
    return null;
}

/// Call `e` of `n` (kind_calls) made its engine function's, told the
/// type; whether it was. A call of arguments of no known type stays: the
/// function reads its values by their storage.
fn kindCall(c: *Ctx, e: *Expr, n: []const u8, items: []int.ExprListItem) Error!bool {
    if (items.len != 2) return false;
    const k = for (&kind_calls) |*k| {
        if (std.mem.eql(u8, n, k.name)) break k;
    } else return false;
    const x = items[0].expr.?;
    const y = items[1].expr.?;
    const told: i32 = switch (k.told) {
        .kind => |i| told: {
            const kind = formatting.Kind.of(logical(c, items[i].expr.?));
            if (kind == .auto) return false;
            break :told @backingInt(kind);
        },
        .bits => bits: {
            const lx = logical(c, x);
            const ly = logical(c, y);
            if (lx == .numeric or ly == .numeric) break :bits 0;
            if (lx == .int8 or ly == .int8) break :bits 64;
            if (typing.intWidth(lx) != null and (typing.intWidth(ly) != null or operand.untyped(y))) break :bits 32;
            if (typing.intWidth(ly) != null and operand.untyped(x)) break :bits 32;
            return false;
        },
    };
    try c.toCall(e, k.engine, &.{ x, y, try int32(c, told) });
    return true;
}

/// If `e` is an array (text[], int[] ..., ARRAY[...]), what its elements
/// are as JSON: 0 strings, 1 numbers, 2 booleans (xq_pg_array_to_json()).
fn arrayOf(c: *const Ctx, e: *const Expr) ?i32 {
    const t = typing.typeOf(c.p.db, e.xq_type);
    if (t.logical != .array) return null;
    const el = array.Elem.of(t.element);
    return if (el.isNumber()) 1 else if (el == .boolean) 2 else 0;
}

// ================================================================ arrays

fn isArray(c: *const Ctx, e: *const Expr) bool {
    return logical(c, e) == .array;
}

/// The collation arrays of type `t` compare and sort with: element by
/// element, numbers by value.
fn arrayCollation(t: ctypes.Type) [:0]const u8 {
    const el = array.Elem.of(t.element);
    return if (el.isNumber()) array.collation_number else if (el == .inet or el == .cidr) array.collation_inet else array.collation_text;
}

/// An integer literal of `code`.
fn codeExpr(c: *Ctx, code: array.Code) Error!*Expr {
    const x = try expr_mod.exprInt32(c.p.arena, @intCast(code.encode()));
    x.xq_type = typing.plain(.int4);
    return x;
}

/// Whether a value of type `t` stored as an element of `code` needs its
/// text made (xq_pg_elem()): a boolean's t/f, a real's digits, a
/// numeric's scale, a string read as the element type.
fn needsElem(code: array.Code, e: *const Expr, t: ctypes.Type) bool {
    if (e.op == TK.NULL) return false;
    if (e.op == TK.STRING) return code.elem != .text and code.elem != .unknown;
    return switch (code.elem) {
        .boolean, .float4 => true,
        .numeric => code.scale != null and code.scale.? > 0 and t.logical != .text,
        .bytea => t.logical == .bytes,
        // A jsonb column's value is a JSONB blob: its text.
        .jsonb => t.logical == .jsonb,
        else => false,
    };
}

/// Wrap `item` in xq_pg_elem(item, code) if it needs it; whether it did.
fn wrapElem(c: *Ctx, item: *int.ExprListItem, code_arg: array.Code) Error!bool {
    const x = item.expr.?;
    if (calls(x, "xq_pg_elem")) return false;
    if (code_arg.elem == .uuid) return uuid.uuidText(c, item);
    // A numeric key: its text, which the element type reads.
    if (try numeric.elemText(c, x)) return true;
    const t = typeOfExpr(c, x);
    var code = code_arg;
    // A numeric keeps its own scale (1.50 and 2 together are 1.50, 2).
    if (code.elem == .numeric and code.scale == null and t.logical == .numeric) code.scale = t.scale;
    if (code.elem == .interval and t.logical == .interval) {
        // interval BLOB: an element is its text.
        item.expr = try interval.ivElemText(c, x);
        return true;
    }
    if (!needsElem(code, x, t)) return false;
    item.expr = try c.call("xq_pg_elem", &.{ x, try codeExpr(c, code) });
    return true;
}

/// Value `v` made an element of an array of `code`: wrapElem()'s.
fn elemValue(c: *Ctx, code: array.Code, v: *Expr) Error!*Expr {
    const t = typeOfExpr(c, v);
    if (code.elem == .interval and t.logical == .interval) return interval.ivElemText(c, v);
    if (code.elem == .uuid) return uuid.uuidElem(c, v);
    if (needsElem(code, v, t)) return c.call("xq_pg_elem", &.{ v, try codeExpr(c, code) });
    return v;
}

/// `a || b` with an array operand: of two arrays (or an array and a
/// string literal or NULL, which PostgreSQL reads as an array)
/// array_cat(), of an array and an element array_append() or
/// array_prepend().
fn arrayConcat(c: *Ctx, e: *Expr, l: *Expr, r: *Expr) Error!bool {
    const la = isArray(c, l) or l.op == TK.STRING or l.op == TK.NULL;
    const ra = isArray(c, r) or r.op == TK.STRING or r.op == TK.NULL;
    if (la and ra) {
        if (dtcast.isTzArray(c, l)) _ = try dtcast.readTzArray(c, r) else if (dtcast.isTzArray(c, r)) _ = try dtcast.readTzArray(c, l);
        try c.toCall(e, "xq_pg_array_cat2", &.{ l, r });
        return true;
    }
    _ = try numeric.elemText(c, if (isArray(c, l)) r else l);
    if (isArray(c, l)) {
        const code = array.Code.ofArray(typeOfExpr(c, l));
        const v = try elemValue(c, code, r);
        try c.toCall(e, "xq_pg_array_append", &.{ l, v });
        return true;
    }
    const code = array.Code.ofArray(typeOfExpr(c, r));
    const v = try elemValue(c, code, l);
    try c.toCall(e, "xq_pg_array_prepend", &.{ v, r });
    return true;
}

/// A comparison of arrays: a string literal read as the other's type,
/// the arrays in PostgreSQL's order (collation xq_pg_array[_num]).
fn arrayCompare(c: *Ctx, e: *Expr, l: *Expr, r: *Expr) Error!bool {
    if (enums.isCollated(l)) return false;
    if (l.op == TK.COLLATE and array.isCollation(l.token())) return false;
    const t = if (isArray(c, l)) typeOfExpr(c, l) else typeOfExpr(c, r);
    var left = l;
    if (t.element == .bytes) for ([_]*Expr{ l, r }) |x| try bytea.arrayLiteral(c, x);
    if (t.element == .timestamp_tz) {
        _ = try dtcast.readTzArray(c, if (isArray(c, l)) r else l);
        e.left = try c.collate(left, arrayCollation(t));
        return true;
    }
    if (l.op == TK.STRING) left = try c.call(array.inputName(t.element), &.{l});
    if (r.op == TK.STRING) e.right = try c.call(array.inputName(t.element), &.{r});
    e.left = try c.collate(left, arrayCollation(t));
    return true;
}

/// The choices of the calls of arrays; whether one changed `e`.
fn arrayCall(c: *Ctx, e: *Expr, n: []const u8, items: []int.ExprListItem) Error!bool {
    const eql = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    if (eql(n, "xq_pg_array")) {
        if (items.len == 0) return false;
        var nested = false;
        for (items) |item| if (isArray(c, item.expr.?)) {
            nested = true;
        };
        if (nested) {
            try c.rename(e, "xq_pg_array_nested");
            return false;
        }
        var ops: [64]typing.Operand = undefined;
        if (items.len > ops.len) return false;
        for (items, 0..) |item, i| ops[i] = c.operand(item.expr.?);
        const id = try typing.commonOf(c, ops[0..items.len]);
        if (id == typing.unknown) return false;
        const code = array.Code.ofValue(typing.typeOf(c.p.db, id));
        // interval BLOB: the elements become text (wrapElem()), the array
        // stays an interval[].
        if (code.elem == .interval and !code.nested and e.xq_type == typing.unknown) e.xq_type = try c.make(typing.typeOf(c.p.db, id).arrayOf());
        var changed = false;
        for (items) |*item| changed = try wrapElem(c, item, code) or changed;
        return changed;
    }
    if (eql(n, "xq_pg_array_agg") or eql(n, "array_agg")) {
        if (items.len != 1) return false;
        const x = items[0].expr.?;
        if (isArray(c, x)) {
            try c.rename(e, "xq_pg_array_agg_arrays");
            return false;
        }
        const tx = typeOfExpr(c, x);
        if (tx.logical == .interval and e.xq_type == typing.unknown) e.xq_type = try c.make(tx.arrayOf());
        return wrapElem(c, &items[0], array.Code.ofValue(tx));
    }
    if (eql(n, "xq_pg_jsonb_contains")) {
        if (items.len == 2 and (isArray(c, items[0].expr.?) or isArray(c, items[1].expr.?))) try c.rename(e, "xq_pg_array_contains");
        return false;
    }
    if (eql(n, "xq_pg_any")) {
        if (items.len != 4) return false;
        _ = try numeric.elemText(c, items[0].expr.?);
        const x = items[0].expr.?;
        const a = items[1].expr.?;
        const ta = typeOfExpr(c, a);
        const tx = typeOfExpr(c, x);
        // (A text may be an array's text: the catalog's columns of types
        // it has not, an expression of a SQLite table.)
        if (typing.isNumber(ta.logical) or ta.logical == .boolean) {
            return c.fail(e, .of("42809"), "op ANY/ALL (array) requires array on right side", .{});
        }
        // A parameter of no type is of the other's.
        if (a.op == TK.VARIABLE and a.xq_type == typing.unknown and tx.logical != .array and x.xq_type != typing.unknown) {
            // (Of a type of no Logical, name: a text[]; an enum's: enums.zig.)
            try typing.retypeParam(c.p, a, if (tx.logical == .unknown) try c.named("text[]") else try c.make(typing.typeOf(c.p.db, try @import("params.zig").operatorType(c, x.xq_type)).arrayOf()));
        } else if (x.op == TK.VARIABLE and x.xq_type == typing.unknown and ta.logical == .array and ta.element != .unknown) {
            try typing.retypeParam(c.p, x, try @import("params.zig").operatorType(c, try c.make(ta.elementType())));
        }
        try bytea.anyOf(c, e, x, a, if (typing.intArg(c.operand(items[2].expr.?))) |v| std.enums.fromInt(array.AnyOp, v) else null);
        var code = array.Code.ofArray(typeOfExpr(c, a));
        if (code.elem == .unknown and x.op != TK.STRING) code = array.Code.ofValue(typeOfExpr(c, x));
        if (code.elem == .unknown or code.nested) return false;
        // A timestamptz and what is read as an array of them.
        if (code.elem == .timestamptz) {
            _ = try dtcast.readAs(c, x, .timestamp_tz);
            _ = try dtcast.readTzArray(c, a);
        }
        // A uuid as the text of the elements.
        if (code.elem == .uuid) _ = try uuid.uuidText(c, &items[0]);
        // interval BLOB: compared with the elements as its text.
        if (code.elem == .interval and logical(c, x) == .interval) items[0].expr = try interval.ivElemText(c, x);
        var list = e.x.list;
        list = try expr_mod.listAppend(c.p, list, try codeExpr(c, code));
        e.x = .{ .list = list };
        return true;
    }
    if (eql(n, "xq_pg_subscript")) {
        if (items.len < 2) return false;
        const t = typeOfExpr(c, items[0].expr.?);
        // jsonb's subscripts (j['a'][0]): the path of them (#>: a key of
        // an object, an index of an array, of a scalar none).
        if (t.logical == .jsonb) {
            var steps: [64]*Expr = undefined;
            if (items.len - 1 > steps.len) return false;
            for (items[1..], 0..) |s, i| steps[i] = s.expr.?;
            const path = try c.call("xq_pg_array", steps[0 .. items.len - 1]);
            e.xq_type = typing.unknown;
            try c.toCall(e, "xq_pg_jsonb_path", &.{ items[0].expr.?, path });
            return true;
        }
        if (t.logical != .array or t.element == .unknown) return false;
        var list = e.x.list;
        var code = array.Code.ofArray(t);
        // A bytea is its bytes, not the text the array keeps.
        if (code.elem == .bytea) code.blob = true;
        list = try expr_mod.listAppend(c.p, list, try codeExpr(c, code));
        e.x = .{ .list = list };
        try c.rename(e, "xq_pg_subscript_k");
        return true;
    }
    if (eql(n, "xq_pg_rows_unnest")) {
        if (items.len != 1) return false;
        const t = typeOfExpr(c, items[0].expr.?);
        if (t.logical != .array or t.element == .unknown) return false;
        var list = e.x.list;
        list = try expr_mod.listAppend(c.p, list, try codeExpr(c, array.Code.ofArray(t)));
        e.x = .{ .list = list };
        return true;
    }
    // The value made an element of an array of a type.
    const value_arg: ?struct { usize, usize } = if (eql(n, "array_append") or eql(n, "xq_pg_array_append"))
        .{ 0, 1 }
    else if (eql(n, "array_prepend") or eql(n, "xq_pg_array_prepend"))
        .{ 1, 0 }
    else if (eql(n, "array_replace"))
        .{ 0, 2 }
    else if (eql(n, "xq_pg_array_set"))
        .{ 0, 1 }
    else
        null;
    if (value_arg) |va| {
        if (items.len <= @max(va[0], va[1])) return false;
        const t = typeOfExpr(c, items[va[0]].expr.?);
        if (t.logical != .array) return false;
        return wrapElem(c, &items[va[1]], array.Code.ofArray(t));
    }
    return false;
}

/// Wrap argument `item` of a function that builds JSON so that the
/// function sees what it is (jfuncs.zig); whether it did.
fn wrapArg(c: *Ctx, item: *int.ExprListItem) Error!bool {
    const a = item.expr.?;
    const t = typing.typeOf(c.p.db, a.xq_type);
    // A uuid is its text (a JSON string), an interval BLOB a string of
    // its text, a numeric its digits.
    if (repr.of(t.logical)) |r| if (r.json_arg) |f| return f(c, item);
    // A timestamp as ISO 8601 writes it, in an array too.
    if (try dtcast.jsonArg(c, item)) |x| {
        item.expr = x;
        if (t.logical != .array) return true;
        item.expr = try c.call("xq_pg_array_to_json", &.{ x, try int32(c, 0), try int32(c, 0) });
        return true;
    }
    item.expr = switch (t.logical) {
        .json, .jsonb => blk: {
            // A function whose result is JSON says so itself.
            if (isCall(a) and returnsJson(a)) return false;
            break :blk try c.call(if (t.logical == .jsonb) "xq_pg_jsonb" else "xq_pg_json", &.{a});
        },
        .boolean => try c.call("xq_pg_json_bool", &.{a}),
        .float4, .float8 => try c.call("xq_pg_float_json", &.{ a, try int32(c, @intFromBool(t.logical == .float4)) }),
        else => blk: {
            const num = arrayOf(c, a) orelse return false;
            break :blk try c.call("xq_pg_array_to_json", &.{ a, try int32(c, 0), try int32(c, num) });
        },
    };
    return true;
}

/// Whether call `e` is of a function that says what JSON its result is
/// (as an argument of a function that builds JSON: jfuncs.zig reads its
/// subtype), or a boolean or an array of its own.
fn returnsJson(e: *const Expr) bool {
    var buf: [64]u8 = undefined;
    return json_calls.has(nameOf(e, &buf));
}

const json_calls = std.StaticStringMap(void).initComptime(.{
    .{"to_jsonb"},                   .{"jsonb_build_object"},        .{"jsonb_build_array"},       .{"jsonb_object"},
    .{"jsonb_agg"},                  .{"jsonb_object_agg"},          .{"jsonb_set"},               .{"jsonb_set_lax"},
    .{"jsonb_insert"},               .{"jsonb_strip_nulls"},         .{"jsonb_extract_path"},      .{"jsonb_path_query_array"},
    .{"jsonb_path_query_first"},     .{"xq_pg_jsonb"},               .{"xq_pg_jsonb_get"},         .{"xq_pg_jsonb_path"},
    .{"xq_pg_jsonb_concat"},         .{"xq_pg_jsonb_delete"},        .{"xq_pg_jsonb_delete_keys"}, .{"xq_pg_jsonb_delete_path"},
    .{"to_json"},                    .{"json_build_object"},         .{"json_build_array"},        .{"json_object"},
    .{"json_agg"},                   .{"json_object_agg"},           .{"json_strip_nulls"},        .{"json_extract_path"},
    .{"row_to_json"},                .{"array_to_json"},             .{"xq_pg_json"},              .{"xq_pg_json_get"},
    .{"xq_pg_json_path"},            .{"xq_pg_row_json"},            .{"xq_pg_array_to_json"},     .{"xq_pg_json_agg_rows"},
    .{"xq_pg_json_bool"},            .{"xq_pg_float_json"},          .{"xq_pg_numeric_json"},      .{"xq_pg_jsonb_contains"},
    .{"xq_pg_dec_json"},             .{"xq_pg_jsonb_exists"},        .{"xq_pg_jsonb_exists_any"},  .{"xq_pg_jsonb_exists_all"},
    .{"xq_pg_jsonb_path_exists_op"}, .{"xq_pg_jsonb_path_match_op"}, .{"jsonb_path_exists"},       .{"jsonb_path_match"},
    .{"xq_pg_is_json"},              .{"xq_pg_bool"},                .{"xq_like"},                 .{"xq_ilike"},
    .{"starts_with"},                .{"xq_pg_text_array"},
});

/// Which arguments of a function are values it makes JSON of.
pub const Builder = enum {
    none,
    first,
    all,
    after_first,
    first_two,
    /// The values of name/value pairs (xq_pg_row_json()).
    odd,

    pub fn takes(b: Builder, i: usize) bool {
        return switch (b) {
            .none => false,
            .first => i == 0,
            .all => true,
            .after_first => i > 0,
            .first_two => i < 2,
            .odd => i % 2 == 1,
        };
    }
};

/// The arguments of function `n` (lower case) that it makes JSON of.
pub fn builderArgs(n: []const u8) Builder {
    const map = std.StaticStringMap(Builder).initComptime(.{
        .{ "to_json", .first },                     .{ "to_jsonb", .first },            .{ "json_agg", .first },
        .{ "jsonb_agg", .first },                   .{ "xq_pg_json_agg_rows", .first }, .{ "row_to_json", .first },
        .{ "xq_pg_json_arrayagg", .first },         .{ "json_build_object", .all },     .{ "jsonb_build_object", .all },
        .{ "json_build_array", .all },              .{ "jsonb_build_array", .all },     .{ "xq_pg_json_ctor_object", .after_first },
        .{ "xq_pg_json_ctor_array", .after_first }, .{ "json_object_agg", .first_two }, .{ "jsonb_object_agg", .first_two },
        .{ "xq_pg_json_objectagg", .first_two },    .{ "xq_pg_row_json", .odd },
    });
    return map.get(n) orelse .none;
}

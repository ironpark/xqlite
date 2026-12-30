//! PostgreSQL's types of expressions (dialect.Hooks.typing, the rules of
//! sql/typing.zig), as its operator and function resolution gives them:
//!  - an integer literal is an integer if it fits 32 bits, else a bigint,
//!    else a numeric; a literal with a point or an exponent is a numeric
//!    of the scale it is written with (1.50: two digits); a string
//!    literal is text (PostgreSQL's unknown, which a result column makes
//!    text), and in arithmetic of the type of the other operand;
//!  - integers compute in the wider of their types (int4 + int4 is an
//!    integer, int4 + int8 a bigint, int4 / int4 an integer); a numeric
//!    with an integer or a numeric is a numeric whose values have the
//!    larger scale for + - % and the sum of the scales for *, of no
//!    known scale for / (PostgreSQL picks it per value) or when a scale
//!    is unknown; a float makes a double precision (real only with
//!    real); || is text;
//!  - functions return what PostgreSQL's do: count() a bigint, sum() of
//!    integers a bigint (of bigints a numeric), avg() a numeric, length()
//!    an integer, upper() text, round(x, 2) a numeric of scale 2 ...
//! A numeric made so is spelled "numeric" (PostgreSQL keeps no typmod
//! through an operator) but keeps its scale, so that it shows as many
//! digits (api/display.zig).

const std = @import("std");
const typing = @import("../../sql/typing.zig");
const types = @import("../../sql/types.zig");
const int = @import("../../sql/sqlite_int.zig");
const funcs = @import("funcs.zig");
const jfuncs = @import("jfuncs.zig");
const datetime = @import("datetime.zig");

const TK = int.TK;
const Expr = int.Expr;
const Ctx = typing.Ctx;
const Operand = typing.Operand;
const Ret = typing.Ret;
const TypeId = typing.TypeId;
const Type = types.Type;
const Logical = types.Logical;
const Oom = error{OutOfMemory};
const unknown = typing.unknown;

pub const rules: typing.Rules = .{
    .spell = spell,
    .literal = literal,
    .operator = operator,
    .function = function,
    .value_scale = true,
    .store = store,
    .store_column = storeColumn,
    .store_forms = repr.store_forms,
    .exact_types = repr.exact_types,
    .unknown_strings = true,
    .literal_input = true,
    .literal_def = dtcast.literalDef,
    .default_value = dtcast.defaultValue,
    .cast_params = true,
    .overload = overload.overload,
    .unify = overload.unify,
    .order_collation = overload.orderCollation,
    .assigned = assigned,
    .group_key = repr.groupKey,
    .order_key = repr.orderKey,
    .no_function = noFunction,
    .params = params.params,
};

/// Value `e` stored into column `name` of type `id`.
fn assigned(c: *Ctx, e: *Expr, id: TypeId, name: []const u8) typing.Error!void {
    try enums.assigned(c, e, id);
    try @import("bytea.zig").assigned(c, e, id, name);
}

/// PostgreSQL's error of a call no function matches (ParseFuncOrColumn()):
/// `function f(integer, unknown) does not exist`, the types of the
/// arguments as format_type() spells them; a string literal, NULL or a
/// parameter of no type is unknown (and so is an argument whose type the
/// core does not know: a column of a SQLite table).
pub fn noFunction(c: *Ctx, e: *const Expr) typing.Error {
    const a = c.p.arena;
    // The name as written, without the prefix of the dialect's own.
    const z = e.token();
    var buf: [64]u8 = undefined;
    const own = if (z.len <= buf.len) ownName(std.ascii.lowerString(&buf, z)).len else z.len;
    const args: []const int.ExprListItem = if (e.useXList()) if (e.x.list) |l| l.slice() else &.{} else &.{};
    const shown = try a.alloc([]const u8, args.len);
    for (args, shown) |item, *t| t.* = argTypeName(c, item.expr.?);
    return c.failFields(e, .of("42883"), try @import("frontend.zig").functionNotExist(a, z[z.len - own ..], shown));
}

/// The name of the type of argument `x` in PostgreSQL's errors.
pub fn argTypeName(c: *const Ctx, x: *const Expr) []const u8 {
    if (x.op == TK.STRING or x.op == TK.NULL) return "unknown";
    const t = typing.typeOf(c.p.db, x.xq_type);
    if (enums.ofType(c.p.db, x.xq_type)) |en| return en.name;
    if (enums.ofArray(c.p.db, x.xq_type) != null) return typing.spelling(c.p.db, x.xq_type).?;
    if (t.logical == .unknown) return "unknown";
    const pgc = @import("pgcatalog.zig");
    const bt = pgc.builtinType(@import("../../sql/pg_types.zig").ofType(t)) orelse return "unknown";
    return bt.fmt;
}

/// The types stored in a BLOB form of their own (numeric, interval, uuid,
/// jsonb): their store functions, grouping and ordering.
const repr = @import("repr.zig");

/// A value stored into an integer column is read as the type's input
/// ('12' is 12, '1.5' an error), a real rounded, a numeric as a numeric
/// (integer.zig); the other types' by their descriptors.
fn storeColumn(t: Type, decl: []const u8, storage: int.COLTYPE) ?typing.Store {
    var s = storeOf(t, decl, storage);
    // A boolean into a column of text: 'true', 'false' (its cast).
    if (t.logical == .text or t.logical == .varchar or t.logical == .char) {
        if (s == null) s = .{};
        s.?.also = &text_cases;
        s.?.by_row = true;
    }
    // A float column: a string or a parameter read as float8in() or
    // float4in() reads it; into a real, any other number rounded to
    // single precision (an error out of its range); a numeric by its key
    // (an error out of the range of the type).
    if (t.logical == .float8 or t.logical == .float4) {
        const conv: typing.Conv = .{ .def = store(t, storage).? };
        var numbers: std.EnumSet(Logical) = .initMany(&.{.numeric});
        if (t.logical == .float4) numbers.setUnion(.initMany(&.{ .int1, .int2, .int4, .int8, .float8 }));
        return .{ .typed = .{ .types = numbers, .conv = conv }, .needed = conv };
    }
    // A date or a time of another type (a date into a timestamp column:
    // its midnight; a timestamptz into a date column: its date in the
    // session's zone), and an array of them.
    return dtcast.storeColumn(t) orelse s;
}

/// What values of other types into a column of text go through besides
/// storeOf()'s: their cast to text.
const text_cases = [_]typing.Store.Case{
    .{ .types = .initOne(.boolean), .conv = .{ .def = &funcs.bool_text } },
    .{ .types = .initMany(&.{ .inet, .cidr }), .conv = .{ .def = &inet.to_text } },
    .{ .types = .initOne(.timestamp_tz), .conv = .{ .def = dttz.def(dttz.out_name) } },
    dtcast.tzArrayInto(.auto),
};

const dttz = @import("dttz.zig");
const dtcast = @import("dtcast.zig");

fn storeOf(t: Type, decl: []const u8, storage: int.COLTYPE) ?typing.Store {
    if (integer.storeColumn(t)) |s| return s;
    // varchar(n), character(n): the spaces past n dropped (funcs.zig); a
    // numeric as its text.
    if ((t.logical == .varchar or t.logical == .char) and t.length != null) return .{
        .typed = .{ .types = .initOne(.numeric), .conv = repr.numeric.text_store },
        .needed = .{
            .def = if (t.logical == .char) &funcs.store_bpchar else &funcs.store_varchar,
            .consts = .{ @intCast(@min(t.length.?, std.math.maxInt(i32))), 0 },
            .n_consts = 1,
        },
    };
    // Network addresses: their input, written canonical; of another of
    // these types, its cast.
    if (netops.storeColumn(t)) |s| return s;
    return repr.storeColumn(t, decl, storage);
}

const inet = @import("inet.zig");
const netops = @import("netops.zig");

const integer = @import("integer.zig");

/// A string stored into a boolean, date, time or timestamp column is
/// read as the type's input (funcs.zig's store functions, datetime.zig's
/// casts). The types stored in a BLOB form of their own (numeric,
/// interval, uuid, jsonb) have theirs in their descriptors
/// (repr.storeColumn(), asked first).
fn store(t: Type, storage: int.COLTYPE) ?*const int.FuncDef {
    _ = storage;
    return switch (t.logical) {
        .boolean => &funcs.store_boolean,
        // Read as the elements' type reads them, written canonical.
        .array => array.inputFunction(t.element),
        // float8in(), float4in(): 'Infinity', an error for 'abc'
        // (builtins.zig).
        .float8 => &builtins.cast_float8,
        .float4 => &builtins.cast_float4,
        else => null,
    };
}

const array = @import("array.zig");
const builtins = @import("builtins.zig");

// ================================================================ numeric

/// xq_dec(x [, p, s]) and xq_dec_key(): numeric(p, s), else of the scale
/// of x (a string literal's digits: '1.50' has 2; an integer's none).
fn decType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len == 0) return unknown;
    if (args.len == 3) if (typing.intArg(args[1])) |p| if (typing.intArg(args[2])) |s| {
        const sc: ?u8 = if (s >= 0) typing.clampU8(@intCast(@min(s, 255))) else 0;
        return c.make(.{ .logical = .numeric, .precision = if (p >= 1 and p <= 255) @intCast(p) else null, .scale = sc });
    };
    return numericOf(c, args[0]);
}

/// The numeric an operand is converted to.
fn numericOf(c: *Ctx, o: Operand) Oom!TypeId {
    if (typing.stringArg(o)) |z| {
        const d = @import("decimal");
        var buf: [512]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const v = d.parse(fba.allocator(), z) catch return c.make(.{ .logical = .numeric });
        return c.make(.{ .logical = .numeric, .scale = typing.clampU8(@min(v.dscale, 255)) });
    }
    if (typing.intWidth(o.logical()) != null) return c.make(.{ .logical = .numeric, .scale = 0 });
    if (o.logical() == .numeric) return c.make(.{ .logical = .numeric, .scale = o.type.scale });
    return c.make(.{ .logical = .numeric });
}

fn decArg0(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len == 0) return unknown;
    if (args[0].logical() == .numeric) return args[0].id;
    return numericOf(c, args[0]);
}

fn decScale0(c: *Ctx, args: []const Operand) Oom!TypeId {
    _ = args;
    return c.make(.{ .logical = .numeric, .scale = 0 });
}

fn decNoScale(c: *Ctx, args: []const Operand) Oom!TypeId {
    _ = args;
    return c.make(.{ .logical = .numeric });
}

/// xq_dec_add() ... : the scale of the operator.
fn decOperator(comptime op: u8) *const fn (c: *Ctx, args: []const Operand) Oom!TypeId {
    return struct {
        fn f(c: *Ctx, args: []const Operand) Oom!TypeId {
            if (args.len != 2) return unknown;
            const t = try operator(c, op, args[0], args[1]);
            if (t == unknown) return c.make(.{ .logical = .numeric });
            return t;
        }
    }.f;
}

/// The types of the engine functions of numerics (decimal_sql.zig) and
/// of PostgreSQL's functions of numerics only.
const numeric_functions = .{
    .{ "xq_dec", Ret{ .rule = decType } },
    .{ "xq_dec_key", Ret{ .rule = decType } },
    .{ "xq_dec_valid", Ret{ .named = "boolean" } },
    .{ "xq_dec_text", Ret{ .named = "text" } },
    .{ "xq_dec_add", Ret{ .rule = decOperator(TK.PLUS) } },
    .{ "xq_dec_sub", Ret{ .rule = decOperator(TK.MINUS) } },
    .{ "xq_dec_mul", Ret{ .rule = decOperator(TK.STAR) } },
    .{ "xq_dec_div", Ret{ .rule = decNoScale } },
    .{ "xq_dec_mod", Ret{ .rule = decOperator(TK.REM) } },
    .{ "xq_dec_div_trunc", Ret{ .rule = decScale0 } },
    .{ "xq_dec_neg", Ret{ .rule = decArg0 } },
    .{ "xq_dec_abs", Ret{ .rule = decArg0 } },
    .{ "xq_dec_ceil", Ret{ .rule = decScale0 } },
    .{ "xq_dec_floor", Ret{ .rule = decScale0 } },
    .{ "xq_dec_sign", Ret{ .rule = decScale0 } },
    .{ "xq_dec_trim_scale", Ret{ .rule = decNoScale } },
    .{ "xq_dec_round", Ret{ .rule = round } },
    .{ "xq_dec_trunc", Ret{ .rule = round } },
    .{ "xq_dec_scale", Ret{ .named = "integer" } },
    .{ "xq_dec_min_scale", Ret{ .named = "integer" } },
    .{ "xq_dec_sqrt", Ret{ .rule = decNoScale } },
    .{ "xq_dec_exp", Ret{ .rule = decNoScale } },
    .{ "xq_dec_ln", Ret{ .rule = decNoScale } },
    .{ "xq_dec_log", Ret{ .rule = decNoScale } },
    .{ "xq_dec_power", Ret{ .rule = decNoScale } },
    .{ "xq_dec_factorial", Ret{ .rule = decScale0 } },
    .{ "xq_dec_width_bucket", Ret{ .named = "integer" } },
    .{ "xq_dec_int2", Ret{ .named = "smallint" } },
    .{ "xq_dec_int4", Ret{ .named = "integer" } },
    .{ "xq_dec_int8", Ret{ .named = "bigint" } },
    .{ "xq_dec_float4", Ret{ .named = "real" } },
    .{ "xq_pg_cast_float4", Ret{ .named = "real" } },
    .{ "xq_pg_cast_float8", Ret{ .named = "double precision" } },
    .{ "xq_pg_float_text", Ret{ .named = "text" } },
    .{ "xq_dec_float8", Ret{ .named = "double precision" } },
    .{ "xq_dec_number", Ret{ .rule = decNoScale } },
    .{ "xq_dec_sum", Ret{ .rule = sum } },
    .{ "xq_dec_avg", Ret{ .rule = decNoScale } },
    .{ "xq_pg_dec_json", Ret{ .named = "json" } },
    .{ "div", Ret{ .rule = decScale0 } },
    .{ "scale", Ret{ .named = "integer" } },
    .{ "min_scale", Ret{ .named = "integer" } },
    .{ "trim_scale", Ret{ .rule = decNoScale } },
};

/// PostgreSQL's choices by the types of operands (jsonb's operators, the
/// arguments of the functions that make JSON): overload.zig.
const overload = @import("overload.zig");
const params = @import("params.zig");

/// The type of argument `i`, computed: without a typmod (params.bare());
/// `op`: as an operator's result (a varchar is text).
fn argType(comptime i: u8, comptime op: bool) Ret {
    return .{ .rule = struct {
        fn f(c: *Ctx, args: []const Operand) Oom!TypeId {
            if (args.len <= i) return unknown;
            return if (op) params.operatorType(c, args[i].id) else params.bare(c, args[i].id);
        }
    }.f };
}

/// min(x), max(x): text of a varchar; min(a, b), greatest(): the common
/// type.
fn minMax(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len == 1) return params.operatorType(c, args[0].id);
    return typing.commonOf(c, args);
}

fn spell(t: Type, buf: *[64]u8) []const u8 {
    if (t.logical == .array) {
        if (t.element == .unknown or t.element == .array) return "text[]";
        if (t.vector) return if (t.oid) "oidvector" else "int2vector";
        var eb: [64]u8 = undefined;
        const z = spell(t.elementType(), &eb);
        return std.fmt.bufPrint(buf, "{s}[]", .{z}) catch "text[]";
    }
    return switch (t.logical) {
        // An operator's numeric has no typmod.
        .numeric => "numeric",
        .int1 => "smallint",
        .int4 => if (t.oid) "oid" else "integer",
        .varchar => if (t.length) |n| std.fmt.bufPrint(buf, "character varying({d})", .{n}) catch "character varying" else "character varying",
        .char => if (t.length) |n| std.fmt.bufPrint(buf, "character({d})", .{n}) catch "character" else "character",
        else => typing.plainName(t.logical),
    };
}

fn literal(c: *Ctx, e: *const int.Expr) Oom!TypeId {
    return switch (e.op) {
        TK.INTEGER => if (typing.intLiteral(e)) |v|
            typing.plain(if (std.math.cast(i32, v) != null) .int4 else .int8)
        else
            c.make(.{ .logical = .numeric, .scale = 0 }),
        TK.FLOAT => if (typing.decimalLiteral(e)) |d| c.make(.{ .logical = .numeric, .scale = typing.clampU8(d.scale()) }) else c.make(.{ .logical = .numeric }),
        TK.STRING => typing.plain(.text),
        TK.BLOB => typing.plain(.bytes),
        else => unknown,
    };
}

fn operator(c: *Ctx, op: u8, a_arg: Operand, b_arg: ?Operand) Oom!TypeId {
    if (op == TK.CONCAT) return typing.plain(.text);
    var a = a_arg;
    // Network addresses: the rows of operators.zig, calls by now, and no
    // others.
    if (netops.isNetwork(a.logical())) return unknown;
    var b = b_arg orelse {
        // -x, ~x.
        if (op == TK.BITNOT) return if (typing.intWidth(a.logical()) != null) a.id else unknown;
        return if (typing.isNumber(a.logical())) a.id else unknown;
    };
    // A string literal is of the type of the other operand.
    if (a.e.op == TK.STRING and b.e.op != TK.STRING) a = b;
    if (b.e.op == TK.STRING and a.e.op != TK.STRING) b = a;
    const la = a.logical();
    const lb = b.logical();
    if (la == .unknown or lb == .unknown) return unknown;
    switch (op) {
        TK.BITAND, TK.BITOR, TK.LSHIFT, TK.RSHIFT => {
            const wa = typing.intWidth(la) orelse return unknown;
            const wb = typing.intWidth(lb) orelse return unknown;
            // a << n is of a's type.
            if (op == TK.LSHIFT or op == TK.RSHIFT) return c.make(.{ .logical = la });
            return c.make(.{ .logical = if (wa >= wb) la else lb });
        },
        else => {},
    }
    // The rest are numbers; the operators of other types are engine
    // functions (operators.zig), typed by their rows.
    if (typing.intWidth(la)) |wa| if (typing.intWidth(lb)) |wb| {
        // PostgreSQL has no 1-byte integer.
        const w = @max(wa, wb, 2);
        return c.make(.{ .logical = switch (w) {
            2 => .int2,
            4 => .int4,
            else => .int8,
        } });
    };
    if (typing.isFloat(la) or typing.isFloat(lb)) {
        if (!typing.isNumber(la) or !typing.isNumber(lb)) return unknown;
        return c.make(.{ .logical = if (la == .float4 and lb == .float4) .float4 else .float8 });
    }
    if (exactScale(a.type)) |sa| if (exactScale(b.type)) |sb| {
        return c.make(.{ .logical = .numeric, .scale = switch (op) {
            TK.PLUS, TK.MINUS, TK.REM => @max(sa, sb),
            TK.STAR => typing.clampU8(@as(u32, sa) + sb),
            else => null,
        } });
    };
    if (isExact(la) and isExact(lb)) return c.make(.{ .logical = .numeric });
    return unknown;
}

fn isExact(l: Logical) bool {
    return l == .numeric or typing.intWidth(l) != null;
}

/// The scale of the values of an exact number: an integer's 0; null if
/// unknown (a numeric of no declared scale, or no exact number).
fn exactScale(t: Type) ?u8 {
    if (typing.intWidth(t.logical) != null) return 0;
    if (t.logical != .numeric) return null;
    return t.scale;
}

fn function(name: []const u8) ?Ret {
    const n = ownName(name);
    if (functions.get(n)) |r| return r;
    // The casts to arrays (xq_pg_array_int4 ...), in the text of views.
    if (array.inputElem(n)) |e| return if (e == .unknown) null else Ret{ .named = array_names[@backingInt(e)] };
    if (@import("advisory.zig").resultType(n)) |r| return r;
    // The engine functions of operators (xq_pg_date_pli() ...).
    if (operators.functionResult(n)) |t| return Ret{ .named = t.name() };
    return null;
}

const operators = @import("operators.zig");

/// `name` (lower case) without the prefix that calls a function of
/// PostgreSQL's table from the text of the schema (xq_postgres_to_json()).
pub fn ownName(name: []const u8) []const u8 {
    const prefix = "xq_postgres_";
    if (name.len > prefix.len and std.mem.startsWith(u8, name, prefix)) return name[prefix.len..];
    return name;
}

const functions = std.StaticStringMap(Ret).initComptime(.{
    // Aggregates and window functions.
    .{ "count", Ret{ .named = "bigint" } },
    .{ "sum", Ret{ .rule = sum } },
    .{ "avg", Ret{ .rule = avg } },
    .{ "string_agg", Ret{ .named = "text" } },
    // The statistical, ordered-set and hypothetical-set aggregates
    // (decimal_sql.zig's numeric ones, stats.zig's).
    .{ "xq_dec_var_pop", Ret{ .rule = decNoScale } },
    .{ "xq_dec_var_samp", Ret{ .rule = decNoScale } },
    .{ "xq_dec_stddev_pop", Ret{ .rule = decNoScale } },
    .{ "xq_dec_stddev_samp", Ret{ .rule = decNoScale } },
    .{ "xq_float_var_pop", Ret{ .named = "double precision" } },
    .{ "xq_float_var_samp", Ret{ .named = "double precision" } },
    .{ "xq_float_stddev_pop", Ret{ .named = "double precision" } },
    .{ "xq_float_stddev_samp", Ret{ .named = "double precision" } },
    .{ "xq_corr", Ret{ .named = "double precision" } },
    .{ "xq_covar_pop", Ret{ .named = "double precision" } },
    .{ "xq_covar_samp", Ret{ .named = "double precision" } },
    .{ "xq_regr_avgx", Ret{ .named = "double precision" } },
    .{ "xq_regr_avgy", Ret{ .named = "double precision" } },
    .{ "xq_regr_count", Ret{ .named = "bigint" } },
    .{ "xq_regr_intercept", Ret{ .named = "double precision" } },
    .{ "xq_regr_r2", Ret{ .named = "double precision" } },
    .{ "xq_regr_slope", Ret{ .named = "double precision" } },
    .{ "xq_regr_sxx", Ret{ .named = "double precision" } },
    .{ "xq_regr_sxy", Ret{ .named = "double precision" } },
    .{ "xq_regr_syy", Ret{ .named = "double precision" } },
    .{ "xq_any_value", Ret{ .arg = 0 } },
    .{ "xq_percentile_cont", Ret{ .named = "double precision" } },
    .{ "xq_percentile_disc", Ret{ .arg = 1 } },
    .{ "xq_pg_percentile_cont_arr", Ret{ .named = "double precision[]" } },
    .{ "xq_pg_percentile_disc_arr", Ret{ .rule = arrayOf(1) } },
    .{ "xq_mode", Ret{ .arg = 0 } },
    .{ "xq_hypo_rank", Ret{ .named = "bigint" } },
    .{ "xq_hypo_dense_rank", Ret{ .named = "bigint" } },
    .{ "xq_hypo_percent_rank", Ret{ .named = "double precision" } },
    .{ "xq_hypo_cume_dist", Ret{ .named = "double precision" } },
    .{ "group_concat", Ret{ .named = "text" } },
    .{ "row_number", Ret{ .named = "bigint" } },
    .{ "rank", Ret{ .named = "bigint" } },
    .{ "dense_rank", Ret{ .named = "bigint" } },
    .{ "ntile", Ret{ .named = "integer" } },
    .{ "percent_rank", Ret{ .named = "double precision" } },
    .{ "cume_dist", Ret{ .named = "double precision" } },
    .{ "lag", argType(0, false) },
    .{ "lead", argType(0, false) },
    .{ "first_value", argType(0, false) },
    .{ "last_value", argType(0, false) },
    .{ "nth_value", argType(0, false) },
    .{ "min", Ret{ .rule = minMax } },
    .{ "max", Ret{ .rule = minMax } },
    .{ "nullif", argType(0, true) },
    // Strings (char_length and strpos are lowered to length and instr).
    .{ "length", Ret{ .named = "integer" } },
    .{ "octet_length", Ret{ .named = "integer" } },
    .{ "instr", Ret{ .named = "integer" } },
    .{ "unicode", Ret{ .named = "integer" } },
    .{ "upper", Ret{ .named = "text" } },
    .{ "lower", Ret{ .named = "text" } },
    .{ "substr", Ret{ .named = "text" } },
    .{ "trim", Ret{ .named = "text" } },
    .{ "ltrim", Ret{ .named = "text" } },
    .{ "rtrim", Ret{ .named = "text" } },
    .{ "replace", Ret{ .named = "text" } },
    .{ "lpad", Ret{ .named = "text" } },
    .{ "rpad", Ret{ .named = "text" } },
    .{ "repeat", Ret{ .named = "text" } },
    .{ "reverse", Ret{ .named = "text" } },
    .{ "left", Ret{ .named = "text" } },
    .{ "right", Ret{ .named = "text" } },
    .{ "initcap", Ret{ .named = "text" } },
    .{ "concat", Ret{ .named = "text" } },
    .{ "concat_ws", Ret{ .named = "text" } },
    .{ "char", Ret{ .named = "text" } },
    .{ "split_part", Ret{ .named = "text" } },
    .{ "translate", Ret{ .named = "text" } },
    .{ "md5", Ret{ .named = "text" } },
    .{ "hashtext", Ret{ .named = "integer" } },
    .{ "hashtextextended", Ret{ .named = "bigint" } },
    .{ "hashint4", Ret{ .named = "integer" } },
    .{ "hashint8", Ret{ .named = "integer" } },
    .{ "sha224", Ret{ .named = "bytea" } },
    .{ "sha256", Ret{ .named = "bytea" } },
    .{ "sha384", Ret{ .named = "bytea" } },
    .{ "sha512", Ret{ .named = "bytea" } },
    .{ "encode", Ret{ .named = "text" } },
    .{ "host", Ret{ .named = "text" } },
    .{ "masklen", Ret{ .named = "integer" } },
    .{ "family", Ret{ .named = "integer" } },
    // inet.zig, macaddr.zig (the operators: by operators.zig).
    .{ "abbrev", Ret{ .named = "text" } },
    .{ "broadcast", Ret{ .named = "inet" } },
    .{ "hostmask", Ret{ .named = "inet" } },
    .{ "netmask", Ret{ .named = "inet" } },
    .{ "network", Ret{ .named = "cidr" } },
    .{ "set_masklen", Ret{ .named = "inet" } },
    .{ "inet_merge", Ret{ .named = "cidr" } },
    .{ "inet_same_family", Ret{ .named = "boolean" } },
    .{ "xq_pg_inet", Ret{ .named = "inet" } },
    .{ "xq_pg_cidr", Ret{ .named = "cidr" } },
    .{ "xq_pg_inet_in", Ret{ .named = "inet" } },
    .{ "xq_pg_cidr_in", Ret{ .named = "cidr" } },
    .{ "xq_pg_inet_to_cidr", Ret{ .named = "cidr" } },
    .{ "xq_pg_inet_text", Ret{ .named = "text" } },
    .{ "xq_pg_cidr_key", Ret{ .named = "cidr" } },
    .{ "xq_pg_inet_greatest", Ret{ .common = 0 } },
    .{ "xq_pg_inet_least", Ret{ .common = 0 } },
    .{ "xq_pg_cidr_abbrev", Ret{ .named = "text" } },
    .{ "xq_pg_cidr_set_masklen", Ret{ .named = "cidr" } },
    .{ "xq_pg_macaddr", Ret{ .named = "macaddr" } },
    .{ "xq_pg_macaddr8", Ret{ .named = "macaddr8" } },
    .{ "xq_pg_macaddr8_to_macaddr", Ret{ .named = "macaddr" } },
    .{ "xq_pg_macaddr_trunc", Ret{ .named = "macaddr" } },
    .{ "xq_pg_macaddr8_trunc", Ret{ .named = "macaddr8" } },
    .{ "macaddr8_set7bit", Ret{ .named = "macaddr8" } },
    .{ "decode", Ret{ .named = "bytea" } },
    .{ "format", Ret{ .named = "text" } },
    .{ "starts_with", Ret{ .named = "boolean" } },
    // Numbers.
    .{ "abs", Ret{ .arg = 0 } },
    .{ "mod", Ret{ .rule = mod } },
    .{ "round", Ret{ .rule = round } },
    .{ "trunc", Ret{ .rule = round } },
    .{ "ceil", Ret{ .rule = ceil } },
    .{ "ceiling", Ret{ .rule = ceil } },
    .{ "floor", Ret{ .rule = ceil } },
    .{ "sign", Ret{ .rule = ceil } },
    .{ "sqrt", Ret{ .rule = transcendental } },
    .{ "exp", Ret{ .rule = transcendental } },
    .{ "ln", Ret{ .rule = transcendental } },
    .{ "log", Ret{ .rule = logType } },
    .{ "log10", Ret{ .rule = transcendental } },
    .{ "factorial", Ret{ .rule = decScale0 } },
    .{ "width_bucket", Ret{ .named = "integer" } },
    .{ "power", Ret{ .rule = transcendental } },
    .{ "pow", Ret{ .rule = transcendental } },
    .{ "random", Ret{ .rule = randomType } },
    // mathfuncs.zig.
    .{ "sin", Ret{ .named = "double precision" } },
    .{ "cos", Ret{ .named = "double precision" } },
    .{ "tan", Ret{ .named = "double precision" } },
    .{ "cot", Ret{ .named = "double precision" } },
    .{ "asin", Ret{ .named = "double precision" } },
    .{ "acos", Ret{ .named = "double precision" } },
    .{ "atan", Ret{ .named = "double precision" } },
    .{ "atan2", Ret{ .named = "double precision" } },
    .{ "sind", Ret{ .named = "double precision" } },
    .{ "cosd", Ret{ .named = "double precision" } },
    .{ "tand", Ret{ .named = "double precision" } },
    .{ "cotd", Ret{ .named = "double precision" } },
    .{ "asind", Ret{ .named = "double precision" } },
    .{ "acosd", Ret{ .named = "double precision" } },
    .{ "atand", Ret{ .named = "double precision" } },
    .{ "atan2d", Ret{ .named = "double precision" } },
    .{ "sinh", Ret{ .named = "double precision" } },
    .{ "cosh", Ret{ .named = "double precision" } },
    .{ "tanh", Ret{ .named = "double precision" } },
    .{ "asinh", Ret{ .named = "double precision" } },
    .{ "acosh", Ret{ .named = "double precision" } },
    .{ "atanh", Ret{ .named = "double precision" } },
    .{ "cbrt", Ret{ .named = "double precision" } },
    .{ "degrees", Ret{ .named = "double precision" } },
    .{ "radians", Ret{ .named = "double precision" } },
    .{ "erf", Ret{ .named = "double precision" } },
    .{ "erfc", Ret{ .named = "double precision" } },
    .{ "gamma", Ret{ .named = "double precision" } },
    .{ "lgamma", Ret{ .named = "double precision" } },
    .{ "random_normal", Ret{ .named = "double precision" } },
    .{ "pi", Ret{ .named = "double precision" } },
    .{ "greatest", Ret{ .common = 0 } },
    .{ "least", Ret{ .common = 0 } },
    .{ "xq_pg_enum_greatest", Ret{ .common = 1 } },
    .{ "xq_pg_enum_least", Ret{ .common = 1 } },
    // Dates (now() and its synonyms: the frontend's Func.result_type).
    .{ "current_date", Ret{ .named = "date" } },
    .{ "current_time", Ret{ .named = "time with time zone" } },
    // The session.
    .{ "version", Ret{ .named = "text" } },
    .{ "current_user", Ret{ .named = "name" } },
    .{ "current_database", Ret{ .named = "name" } },
    .{ "current_schema", Ret{ .named = "name" } },
    .{ "current_setting", Ret{ .named = "text" } },
    .{ "set_config", Ret{ .named = "text" } },
    .{ "format_type", Ret{ .named = "text" } },
    // The catalog's (catalog_funcs.zig).
    .{ "pg_get_indexdef", Ret{ .named = "text" } },
    .{ "pg_get_constraintdef", Ret{ .named = "text" } },
    .{ "pg_get_viewdef", Ret{ .named = "text" } },
    .{ "pg_get_serial_sequence", Ret{ .named = "text" } },
    .{ "obj_description", Ret{ .named = "text" } },
    .{ "col_description", Ret{ .named = "text" } },
    .{ "shobj_description", Ret{ .named = "text" } },
    .{ "pg_get_functiondef", Ret{ .named = "text" } },
    .{ "pg_get_triggerdef", Ret{ .named = "text" } },
    .{ "pg_get_ruledef", Ret{ .named = "text" } },
    .{ "pg_get_partkeydef", Ret{ .named = "text" } },
    .{ "pg_get_partition_constraintdef", Ret{ .named = "text" } },
    .{ "pg_get_statisticsobjdef_columns", Ret{ .named = "text" } },
    .{ "pg_get_function_result", Ret{ .named = "text" } },
    .{ "pg_get_function_arguments", Ret{ .named = "text" } },
    .{ "pg_get_function_identity_arguments", Ret{ .named = "text" } },
    .{ "pg_size_pretty", Ret{ .named = "text" } },
    .{ "pg_get_expr", Ret{ .named = "text" } },
    .{ "quote_ident", Ret{ .named = "text" } },
    .{ "quote_literal", Ret{ .named = "text" } },
    .{ "quote_nullable", Ret{ .named = "text" } },
    .{ "pg_get_userbyid", Ret{ .named = "name" } },
    .{ "pg_encoding_to_char", Ret{ .named = "name" } },
    .{ "pg_table_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_type_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_function_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_collation_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_opclass_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_opfamily_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_operator_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_conversion_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_statistics_obj_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_ts_config_is_visible", Ret{ .named = "boolean" } },
    .{ "pg_relation_is_publishable", Ret{ .named = "boolean" } },
    .{ "pg_relation_is_updatable", Ret{ .named = "integer" } },
    .{ "pg_column_is_updatable", Ret{ .named = "boolean" } },
    .{ "pg_is_in_recovery", Ret{ .named = "boolean" } },
    .{ "has_table_privilege", Ret{ .named = "boolean" } },
    .{ "has_schema_privilege", Ret{ .named = "boolean" } },
    .{ "has_database_privilege", Ret{ .named = "boolean" } },
    .{ "has_column_privilege", Ret{ .named = "boolean" } },
    .{ "has_any_column_privilege", Ret{ .named = "boolean" } },
    .{ "has_sequence_privilege", Ret{ .named = "boolean" } },
    .{ "has_function_privilege", Ret{ .named = "boolean" } },
    .{ "has_type_privilege", Ret{ .named = "boolean" } },
    .{ "has_tablespace_privilege", Ret{ .named = "boolean" } },
    .{ "has_language_privilege", Ret{ .named = "boolean" } },
    .{ "has_foreign_data_wrapper_privilege", Ret{ .named = "boolean" } },
    .{ "has_server_privilege", Ret{ .named = "boolean" } },
    .{ "pg_has_role", Ret{ .named = "boolean" } },
    .{ "pg_backend_pid", Ret{ .named = "integer" } },
    // LISTEN and NOTIFY (notify.zig); the advisory locks: advisory.zig.
    .{ "pg_notify", Ret{ .named = "void" } },
    .{ "pg_notification_queue_usage", Ret{ .named = "double precision" } },
    .{ "xq_pg_listening_channels", Ret{ .named = "text[]" } },
    .{ "pg_char_to_encoding", Ret{ .named = "integer" } },
    .{ "pg_table_size", Ret{ .named = "bigint" } },
    .{ "pg_relation_size", Ret{ .named = "bigint" } },
    .{ "pg_total_relation_size", Ret{ .named = "bigint" } },
    .{ "pg_indexes_size", Ret{ .named = "bigint" } },
    .{ "pg_database_size", Ret{ .named = "bigint" } },
    .{ "gen_random_uuid", Ret{ .named = "uuid" } },
    // uuid (uuid.zig).
    .{ "uuidv4", Ret{ .named = "uuid" } },
    .{ "uuidv7", Ret{ .named = "uuid" } },
    .{ "uuid_extract_version", Ret{ .named = "smallint" } },
    .{ "uuid_extract_timestamp", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_uuid", Ret{ .named = "uuid" } },
    .{ "xq_pg_bytea", Ret{ .named = "bytea" } },
    .{ "xq_pg_uuid_text", Ret{ .named = "text" } },
    .{ "nextval", Ret{ .named = "bigint" } },
    .{ "currval", Ret{ .named = "bigint" } },
    .{ "setval", Ret{ .named = "bigint" } },
    // The engine functions casts are lowered to: the cast gives its type
    // where it is lowered; these for the text of views, which keeps the
    // call.
    .{ "xq_pg_int2", Ret{ .named = "smallint" } },
    .{ "xq_pg_int4", Ret{ .named = "integer" } },
    .{ "xq_pg_int8", Ret{ .named = "bigint" } },
    .{ integer.castName(.int2), Ret{ .named = integer.Width.int2.name() } },
    .{ integer.castName(.int4), Ret{ .named = integer.Width.int4.name() } },
    .{ integer.castName(.int8), Ret{ .named = integer.Width.int8.name() } },
    // `a # b` (integer.zig): as `a | b`.
    .{ "xq_pg_int_xor", Ret{ .rule = intXor } },
    .{ "xq_pg_bool", Ret{ .named = "boolean" } },
    .{ "xq_pg_interval", Ret{ .named = "interval" } },
    // interval BLOB (datetime.zig).
    .{ "xq_pg_iv", Ret{ .named = "interval" } },
    .{ "xq_pg_iv_text", Ret{ .named = "text" } },
    .{ "xq_pg_iv_out", Ret{ .named = "text" } },
    .{ "xq_pg_iv_key", Ret{ .named = "bytea" } },
    .{ "xq_pg_iv_high", Ret{ .named = "bytea" } },
    .{ "xq_pg_iv_valid", Ret{ .named = "boolean" } },
    .{ "xq_pg_iv_sum", Ret{ .named = "interval" } },
    .{ "xq_pg_iv_avg", Ret{ .named = "interval" } },
    // ivinput.zig.
    .{ "xq_pg_iv_in", Ret{ .named = "interval" } },
    .{ "xq_pg_iv_extract", Ret{ .named = "numeric" } },
    .{ "xq_pg_iv_date_part", Ret{ .named = "double precision" } },
    .{ "make_interval", Ret{ .named = "interval" } },
    .{ "justify_hours", Ret{ .named = "interval" } },
    .{ "justify_days", Ret{ .named = "interval" } },
    .{ "justify_interval", Ret{ .named = "interval" } },
    .{ "isfinite", Ret{ .named = "boolean" } },
    .{ "xq_pg_date", Ret{ .named = "date" } },
    .{ "xq_pg_time", Ret{ .named = "time without time zone" } },
    .{ "xq_pg_timetz", Ret{ .named = "time with time zone" } },
    .{ "xq_pg_timestamp", Ret{ .named = "timestamp without time zone" } },
    .{ "xq_pg_timestamptz", Ret{ .named = "timestamp with time zone" } },
    // JSON (jfuncs.zig).
    .{ "to_jsonb", Ret{ .named = "jsonb" } },
    .{ "jsonb_build_object", Ret{ .named = "jsonb" } },
    .{ "jsonb_build_array", Ret{ .named = "jsonb" } },
    .{ "jsonb_object", Ret{ .named = "jsonb" } },
    .{ "jsonb_agg", Ret{ .named = "jsonb" } },
    .{ "jsonb_object_agg", Ret{ .named = "jsonb" } },
    .{ "jsonb_set", Ret{ .named = "jsonb" } },
    .{ "jsonb_set_lax", Ret{ .named = "jsonb" } },
    .{ "jsonb_insert", Ret{ .named = "jsonb" } },
    .{ "jsonb_strip_nulls", Ret{ .named = "jsonb" } },
    .{ "jsonb_extract_path", Ret{ .named = "jsonb" } },
    .{ "jsonb_path_query_array", Ret{ .named = "jsonb" } },
    .{ "jsonb_path_query_first", Ret{ .named = "jsonb" } },
    .{ "xq_pg_jsonb", Ret{ .named = "jsonb" } },
    .{ "xq_pg_jsonb_get", Ret{ .named = "jsonb" } },
    .{ "xq_pg_jsonb_path", Ret{ .named = "jsonb" } },
    .{ "xq_pg_jsonb_concat", Ret{ .named = "jsonb" } },
    .{ "xq_pg_jsonb_delete", Ret{ .named = "jsonb" } },
    .{ "xq_pg_jsonb_delete_keys", Ret{ .named = "jsonb" } },
    .{ "xq_pg_jsonb_delete_path", Ret{ .named = "jsonb" } },
    // jsonb stored as JSONB (jfuncs.zig).
    .{ "xq_pg_jsonb_bin", Ret{ .named = "jsonb" } },
    .{ "xq_pg_jsonb_text", Ret{ .named = "text" } },
    .{ "xq_pg_jsonb_key", Ret{ .named = "bytea" } },
    .{ "xq_pg_jsonb_scalar", Ret{ .named = "text" } },
    .{ "to_json", Ret{ .named = "json" } },
    .{ "json_build_object", Ret{ .named = "json" } },
    .{ "json_build_array", Ret{ .named = "json" } },
    .{ "json_object", Ret{ .named = "json" } },
    .{ "json_agg", Ret{ .named = "json" } },
    .{ "json_object_agg", Ret{ .named = "json" } },
    .{ "json_strip_nulls", Ret{ .named = "json" } },
    .{ "json_extract_path", Ret{ .named = "json" } },
    .{ "row_to_json", Ret{ .named = "json" } },
    .{ "array_to_json", Ret{ .named = "json" } },
    .{ "xq_pg_json", Ret{ .named = "json" } },
    .{ "xq_pg_json_get", Ret{ .named = "json" } },
    .{ "xq_pg_json_path", Ret{ .named = "json" } },
    .{ "xq_pg_row_json", Ret{ .named = "json" } },
    .{ "xq_pg_array_to_json", Ret{ .named = "json" } },
    .{ "xq_pg_json_agg_rows", Ret{ .named = "json" } },
    .{ "xq_pg_json_bool", Ret{ .named = "json" } },
    .{ "xq_pg_float_json", Ret{ .named = "json" } },
    .{ "xq_pg_numeric_json", Ret{ .named = "json" } },
    .{ "xq_pg_json_ctor_object", Ret{ .rule = ctorType(0) } },
    .{ "xq_pg_json_ctor_array", Ret{ .rule = ctorType(0) } },
    .{ "xq_pg_json_arrayagg", Ret{ .rule = ctorType(1) } },
    .{ "xq_pg_json_objectagg", Ret{ .rule = ctorType(2) } },
    .{ "xq_pg_jsonb_contains", Ret{ .named = "boolean" } },
    .{ "xq_pg_jsonb_exists", Ret{ .named = "boolean" } },
    .{ "xq_pg_jsonb_exists_any", Ret{ .named = "boolean" } },
    .{ "xq_pg_jsonb_exists_all", Ret{ .named = "boolean" } },
    .{ "xq_pg_jsonb_path_exists_op", Ret{ .named = "boolean" } },
    .{ "xq_pg_jsonb_path_match_op", Ret{ .named = "boolean" } },
    .{ "jsonb_path_exists", Ret{ .named = "boolean" } },
    .{ "jsonb_path_match", Ret{ .named = "boolean" } },
    .{ "xq_pg_is_json", Ret{ .named = "boolean" } },
    .{ "xq_like", Ret{ .named = "boolean" } },
    .{ "xq_ilike", Ret{ .named = "boolean" } },
    .{ "xq_pg_regex", Ret{ .named = "boolean" } },
    // Regular expressions (regexp.zig).
    .{ "xq_pg_re", Ret{ .named = "boolean" } },
    .{ "xq_pg_similar_escape", Ret{ .named = "text" } },
    .{ "similar_to_escape", Ret{ .named = "text" } },
    .{ "textregexsubstr", Ret{ .named = "text" } },
    .{ "regexp_match", Ret{ .named = "text[]" } },
    .{ "regexp_split_to_array", Ret{ .named = "text[]" } },
    .{ "regexp_replace", Ret{ .named = "text" } },
    .{ "regexp_substr", Ret{ .named = "text" } },
    .{ "regexp_count", Ret{ .named = "integer" } },
    .{ "regexp_instr", Ret{ .named = "integer" } },
    .{ "regexp_like", Ret{ .named = "boolean" } },
    // Arrays (array.zig).
    .{ "xq_pg_text_array", Ret{ .named = "text[]" } },
    .{ "xq_pg_array", Ret{ .rule = arrayOfArgs } },
    .{ "xq_pg_array_nested", Ret{ .common = 0 } },
    // enums.zig's, whose last argument is the type.
    .{ "xq_pg_enum_in", Ret{ .rule = enumNamed("") } },
    .{ enums.array_in, Ret{ .rule = enumNamed("[]") } },
    .{ enums.first_name, Ret{ .rule = enumNamed("") } },
    .{ enums.last_name, Ret{ .rule = enumNamed("") } },
    .{ enums.range_name, Ret{ .rule = enumNamed("[]") } },
    .{ "xq_pg_elem", Ret{ .arg = 0 } },
    .{ "xq_pg_any", Ret{ .named = "boolean" } },
    .{ "xq_pg_array_valid", Ret{ .named = "boolean" } },
    .{ "xq_pg_array_contains", Ret{ .named = "boolean" } },
    .{ "xq_pg_array_overlap", Ret{ .named = "boolean" } },
    .{ "xq_pg_subscript", Ret{ .rule = elementOf(0) } },
    .{ "xq_pg_subscript_k", Ret{ .rule = elementOf(0) } },
    .{ "xq_pg_slice", Ret{ .arg = 0 } },
    .{ "xq_pg_array_set", Ret{ .arg = 0 } },
    .{ "xq_pg_array_cat2", Ret{ .rule = firstKnown } },
    .{ "xq_pg_array_append", Ret{ .rule = appendType(0, 1) } },
    .{ "xq_pg_array_prepend", Ret{ .rule = appendType(1, 0) } },
    .{ "xq_pg_rows_unnest", Ret{ .named = "text" } },
    .{ "array_cat", Ret{ .rule = firstKnown } },
    .{ "xq_pg_array_agg", Ret{ .rule = arrayOf(0) } },
    .{ "array_agg", Ret{ .rule = arrayOf(0) } },
    .{ "xq_pg_array_agg_arrays", Ret{ .arg = 0 } },
    .{ "array_append", Ret{ .rule = appendType(0, 1) } },
    .{ "array_prepend", Ret{ .rule = appendType(1, 0) } },
    .{ "array_remove", Ret{ .arg = 0 } },
    .{ "array_replace", Ret{ .arg = 0 } },
    .{ "array_length", Ret{ .named = "integer" } },
    .{ "array_lower", Ret{ .named = "integer" } },
    .{ "array_upper", Ret{ .named = "integer" } },
    .{ "array_ndims", Ret{ .named = "integer" } },
    .{ "cardinality", Ret{ .named = "integer" } },
    .{ "array_position", Ret{ .named = "integer" } },
    .{ "array_positions", Ret{ .named = "integer[]" } },
    .{ "array_dims", Ret{ .named = "text" } },
    .{ "array_to_string", Ret{ .named = "text" } },
    .{ "string_to_array", Ret{ .named = "text[]" } },
    .{ "current_schemas", Ret{ .named = "name[]" } },
    // formatting.zig, builtins.zig, inputinfo.zig, dtfuncs.zig.
    .{ "to_char", Ret{ .named = "text" } },
    .{ "xq_pg_to_char", Ret{ .named = "text" } },
    .{ "to_number", Ret{ .named = "numeric" } },
    .{ "to_date", Ret{ .named = "date" } },
    .{ "to_timestamp", Ret{ .named = "timestamp with time zone" } },
    .{ "gcd", Ret{ .common = 0 } },
    .{ "lcm", Ret{ .common = 0 } },
    .{ "xq_pg_gcd", Ret{ .rule = gcdType } },
    .{ "xq_pg_lcm", Ret{ .rule = gcdType } },
    .{ "float8", Ret{ .named = "double precision" } },
    .{ "float4", Ret{ .named = "real" } },
    .{ "booleq", Ret{ .named = "boolean" } },
    .{ "boolne", Ret{ .named = "boolean" } },
    .{ "interval_hash", Ret{ .named = "integer" } },
    .{ "pg_input_is_valid", Ret{ .named = "boolean" } },
    .{ "xq_pg_rows_input_error", Ret{ .named = "text" } },
    .{ "date_trunc", Ret{ .rule = truncType } },
    .{ "date_bin", Ret{ .rule = binType } },
    .{ "timezone", Ret{ .rule = zoneType } },
    .{ "xq_pg_timezone", Ret{ .rule = zoneType } },
    .{ "xq_pg_at_time_zone", Ret{ .rule = zoneType } },
    // dttz.zig.
    .{ "age", Ret{ .named = "interval" } },
    .{ "xq_pg_in_timestamptz_array", Ret{ .named = "timestamp with time zone[]" } },
    .{ "xq_pg_rows_tz_names", Ret{ .named = "json" } },
    .{ "xq_pg_rows_tz_abbrevs", Ret{ .named = "json" } },
    .{ "xq_pg_now_as", Ret{ .rule = nowAsType } },
    .{ "xq_pg_tz_array_as", Ret{ .rule = arrayAsType } },
    .{ "xq_pg_ts_iso_array", Ret{ .named = "text[]" } },
    .{ "make_date", Ret{ .named = "date" } },
    .{ "make_time", Ret{ .named = "time without time zone" } },
    .{ "make_timestamp", Ret{ .named = "timestamp without time zone" } },
    .{ "make_timestamptz", Ret{ .named = "timestamp with time zone" } },
    .{ "date_add", Ret{ .named = "timestamp with time zone" } },
    .{ "date_subtract", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_in_date", Ret{ .named = "date" } },
    .{ "xq_pg_in_time", Ret{ .named = "time without time zone" } },
    .{ "xq_pg_in_timetz", Ret{ .named = "time with time zone" } },
    .{ "xq_pg_in_timestamp", Ret{ .named = "timestamp without time zone" } },
    .{ "xq_pg_in_timestamptz", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_tz_date", Ret{ .named = "date" } },
    .{ "xq_pg_tz_time", Ret{ .named = "time without time zone" } },
    .{ "xq_pg_tz_timetz", Ret{ .named = "time with time zone" } },
    .{ "xq_pg_tz_timestamp", Ret{ .named = "timestamp without time zone" } },
    .{ "xq_pg_tz_out", Ret{ .named = "text" } },
    .{ "xq_pg_tz_zone", Ret{ .named = "text" } },
    .{ "xq_pg_tz_iso", Ret{ .named = "text" } },
    .{ "xq_pg_ts_iso", Ret{ .named = "text" } },
    .{ "xq_pg_tz_pl_interval", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_interval_pl_tz", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_tz_mi_interval", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_tz_trunc", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_tz_to_char", Ret{ .named = "text" } },
    .{ "xq_pg_tz_to_timestamp", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_tz_age", Ret{ .named = "interval" } },
    .{ "xq_pg_age", Ret{ .named = "interval" } },
    .{ "xq_pg_tz_today", Ret{ .named = "timestamp without time zone" } },
    .{ "xq_pg_timetz_pl_interval", Ret{ .named = "time with time zone" } },
    .{ "xq_pg_interval_pl_timetz", Ret{ .named = "time with time zone" } },
    .{ "xq_pg_timetz_mi_interval", Ret{ .named = "time with time zone" } },
    .{ "xq_pg_date_pl_timetz", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_timetz_pl_date", Ret{ .named = "timestamp with time zone" } },
    .{ "xq_pg_timetz_at", Ret{ .named = "time with time zone" } },
    .{ "xq_pg_timetz_local", Ret{ .named = "time with time zone" } },
    .{ "xq_pg_tz_part", Ret{ .rule = partType } },
    .{ "xq_pg_ts_part", Ret{ .rule = partType } },
} ++ numeric_functions);

/// xq_pg_gcd(a, b, bits): of `bits` 0 a numeric, else the common type.
fn gcdType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 3) return unknown;
    if ((typing.intArg(args[2]) orelse 0) == 0) return c.make(.{ .logical = .numeric });
    return typing.commonOf(c, args[0..2]);
}

/// date_trunc(unit, x): of a date a timestamptz, else x's type.
fn truncType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 2) return unknown;
    return switch (args[1].logical()) {
        .date => c.named("timestamp with time zone"),
        .timestamp, .timestamp_tz, .interval => args[1].id,
        else => unknown,
    };
}

/// date_bin(stride, source, origin): a timestamptz of one, else a
/// timestamp.
fn binType(c: *Ctx, args: []const Operand) Oom!TypeId {
    for (args[@min(args.len, 1)..]) |a| if (a.logical() == .timestamp_tz) return a.id;
    return c.named("timestamp without time zone");
}

/// xq_pg_tz_part(unit, x, numeric ...): extract()'s numeric, date_part()'s
/// double precision.
fn partType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len < 3) return unknown;
    return c.named(if ((typing.intArg(args[2]) orelse 0) == 0) "double precision" else "numeric");
}

/// xq_pg_now_as(kind).
fn nowAsType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 1) return unknown;
    return c.named(switch (@as(formatting.Kind, @fromBackingInt(@intCast(std.math.clamp(typing.intArg(args[0]) orelse 0, 0, 255))))) {
        .timestamp => "timestamp without time zone",
        .timestamptz => "timestamp with time zone",
        .date => "date",
        .time => "time without time zone",
        .timetz => "time with time zone",
        else => "text",
    });
}

/// xq_pg_tz_array_as(a, kind).
fn arrayAsType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 2) return unknown;
    return c.named(switch (@as(formatting.Kind, @fromBackingInt(@intCast(std.math.clamp(typing.intArg(args[1]) orelse 0, 0, 255))))) {
        .timestamp => "timestamp without time zone[]",
        .date => "date[]",
        .time => "time without time zone[]",
        .timetz => "time with time zone[]",
        else => "text[]",
    });
}

const formatting = @import("formatting.zig");

/// timezone(zone, x): of a timestamp a timestamptz, of a timestamptz (a
/// date) a timestamp, of a time a timetz.
fn zoneType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len < 2) return unknown;
    return switch (args[1].logical()) {
        .timestamp => c.named("timestamp with time zone"),
        .timestamp_tz, .date => c.named("timestamp without time zone"),
        .time, .time_tz => c.named("time with time zone"),
        else => unknown,
    };
}

/// The spelling of the array of each element type (array.Elem).
const array_names = blk: {
    var names: [std.enums.values(array.Elem).len][]const u8 = undefined;
    for (std.enums.values(array.Elem), 0..) |e, i| names[i] = e.typeName() ++ "[]";
    break :blk names;
};

/// The type of the elements of the array that argument `i` is.
fn elementOf(comptime i: usize) *const fn (c: *Ctx, args: []const Operand) Oom!TypeId {
    return struct {
        fn f(c: *Ctx, args: []const Operand) Oom!TypeId {
            if (i >= args.len) return unknown;
            return elementId(c, args[i].id);
        }
    }.f;
}

/// The type of the elements of array type `id`: an enum's array is known
/// by its name only (mood[]).
pub fn elementId(c: *Ctx, id: TypeId) Oom!TypeId {
    const t = typing.typeOf(c.p.db, id);
    if (t.logical != .array) return unknown;
    if (t.element != .unknown) return c.make(t.elementType());
    const en = enums.ofArray(c.p.db, id) orelse return unknown;
    return c.named(en.name);
}

const enums = @import("enums.zig");

fn enumNamed(comptime suffix: []const u8) *const fn (c: *Ctx, args: []const Operand) Oom!TypeId {
    return struct {
        fn f(c: *Ctx, args: []const Operand) Oom!TypeId {
            if (args.len < 3 or args[args.len - 1].e.op != TK.STRING) return unknown;
            return c.named(try std.mem.concat(c.p.arena, u8, &.{ args[args.len - 1].e.token(), suffix }));
        }
    }.f;
}

/// The array of the type of argument `i`.
fn arrayOf(comptime i: usize) *const fn (c: *Ctx, args: []const Operand) Oom!TypeId {
    return struct {
        fn f(c: *Ctx, args: []const Operand) Oom!TypeId {
            if (i >= args.len) return unknown;
            return arrayOfType(c, args[i]);
        }
    }.f;
}

fn arrayOfType(c: *Ctx, o: Operand) Oom!TypeId {
    if (o.e.op == TK.STRING) return c.named("text[]");
    const t = o.type;
    if (t.logical == .unknown) {
        // A type of a name of its own (name, an enum): name[].
        const z = typing.spelling(c.p.db, o.id) orelse return unknown;
        return c.named(try std.fmt.allocPrint(c.p.arena, "{s}[]", .{z}));
    }
    // An array of arrays is an array of a dimension more.
    if (t.logical == .array) return o.id;
    return c.make(t.arrayOf());
}

/// array_append(a, x): the array's type, else the array of x's.
fn appendType(comptime arr: usize, comptime elem: usize) *const fn (c: *Ctx, args: []const Operand) Oom!TypeId {
    return struct {
        fn f(c: *Ctx, args: []const Operand) Oom!TypeId {
            if (args.len != 2) return unknown;
            if (args[arr].type.logical == .array) return args[arr].id;
            return arrayOfType(c, args[elem]);
        }
    }.f;
}

/// The type of the first argument of a known type.
fn firstKnown(c: *Ctx, args: []const Operand) Oom!TypeId {
    _ = c;
    for (args) |a| if (a.id != unknown) return a.id;
    return unknown;
}

/// The type of the JSON constructors of SQL/JSON (JSON_OBJECT() ...):
/// jsonb if bit 1 of their flags argument (`i`) is set (RETURNING
/// jsonb), else json.
fn ctorType(comptime i: usize) *const fn (c: *Ctx, args: []const Operand) Oom!TypeId {
    return struct {
        fn f(c: *Ctx, args: []const Operand) Oom!TypeId {
            _ = c;
            if (i >= args.len) return unknown;
            const v = typing.intArg(args[i]) orelse 0;
            return typing.plain(if (v & 1 != 0) .jsonb else .json);
        }
    }.f;
}

/// ARRAY[...] (xq_pg_array()): the array of the common type of the
/// values; a text[] of strings and NULLs.
fn arrayOfArgs(c: *Ctx, args: []const Operand) Oom!TypeId {
    const id = try typing.commonOf(c, args);
    if (id == unknown) {
        for (args) |a| if (a.e.op != TK.STRING and a.e.op != TK.NULL) return unknown;
        return c.named("text[]");
    }
    const t = typing.typeOf(c.p.db, id);
    if (t.logical == .array) return id;
    if (enums.ofType(c.p.db, id)) |en| return c.named(try std.mem.concat(c.p.arena, u8, &.{ en.name, "[]" }));
    return c.make(t.arrayOf());
}

/// sum(): of a smallint or an integer a bigint, of a bigint a numeric, of
/// a numeric a numeric of its scale, of a float that float.
fn sum(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 1) return unknown;
    return switch (args[0].logical()) {
        .int1, .int2, .int4 => typing.plain(.int8),
        .int8 => c.make(.{ .logical = .numeric, .scale = 0 }),
        .numeric => c.make(.{ .logical = .numeric, .scale = args[0].type.scale }),
        .float4, .float8, .interval => args[0].id,
        else => unknown,
    };
}

/// avg(): of an exact number a numeric (its scale PostgreSQL's per value),
/// of a float a double precision.
fn avg(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 1) return unknown;
    const l = args[0].logical();
    if (isExact(l)) return c.make(.{ .logical = .numeric });
    if (typing.isFloat(l)) return typing.plain(.float8);
    if (l == .interval) return typing.plain(.interval);
    return unknown;
}

fn mod(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 2) return unknown;
    return operator(c, TK.REM, args[0], args[1]);
}

/// xq_pg_int_xor(a, b): the type of `a | b`.
fn intXor(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 2) return unknown;
    return operator(c, TK.BITOR, args[0], args[1]);
}

/// round(x) and trunc(x): of a numeric a numeric of scale 0, else a
/// double precision (round(1) is round(1::float8)); round(x, n) a numeric
/// of scale n.
fn round(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len == 0) return unknown;
    const l = args[0].logical();
    if (args.len == 2) {
        if (!typing.isNumber(l) and args[0].e.op != TK.STRING) return unknown;
        const n = typing.intArg(args[1]) orelse return c.make(.{ .logical = .numeric });
        return c.make(.{ .logical = .numeric, .scale = typing.clampU8(@intCast(std.math.clamp(n, 0, 255))) });
    }
    if (l == .numeric) return c.make(.{ .logical = .numeric, .scale = 0 });
    if (typing.isNumber(l)) return typing.plain(.float8);
    return unknown;
}

/// ceil(), floor(), sign(): of a numeric a numeric of scale 0, of another
/// number a double precision.
fn ceil(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 1) return unknown;
    const l = args[0].logical();
    if (l == .numeric) return c.make(.{ .logical = .numeric, .scale = 0 });
    if (typing.isNumber(l)) return typing.plain(.float8);
    return unknown;
}

/// sqrt(), exp(), ln(), log(), log10(), power(): a numeric (of no known
/// scale) if an argument is one and none is a double precision or a real
/// (PostgreSQL's choice of the numeric function), else a double
/// precision.
fn transcendental(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len == 0) return unknown;
    var ch: repr.numeric.Candidate = .{};
    for (args) |a| {
        const l = a.logical();
        // Not a number before a float: no such function.
        if (!ch.float and !typing.isNumber(l) and l != .unknown) return unknown;
        ch.arg(l);
    }
    return if (ch.isNumeric()) c.make(.{ .logical = .numeric }) else typing.plain(.float8);
}

/// random(): a double precision; random(min, max) of integers an integer
/// (a bigint if one is), else a numeric.
fn randomType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len != 2) return typing.plain(.float8);
    const wa = typing.intWidth(args[0].logical());
    const wb = typing.intWidth(args[1].logical());
    if (wa != null and wb != null) return typing.plain(if (@max(wa.?, wb.?) > 4) .int8 else .int4);
    return c.make(.{ .logical = .numeric });
}

/// log(x) as transcendental(); log(b, x) is numeric's only.
fn logType(c: *Ctx, args: []const Operand) Oom!TypeId {
    if (args.len == 2) return c.make(.{ .logical = .numeric });
    return transcendental(c, args);
}

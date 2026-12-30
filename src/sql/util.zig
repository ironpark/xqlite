//! Utilities of the SQL layer (port of parts of util.c): error messages,
//! dequoting and number parsing.

const std = @import("std");
const ctype = @import("xqlite_base").ctype;
const int = @import("sqlite_int.zig");

const Parse = int.Parse;
const Expr = int.Expr;
const Token = int.Token;
const EP = int.EP;
const TK = int.TK;
const RC = int.RC;

/// xqlite: an error message says more after its first line in lines of
/// PostgreSQL's fields, as psql prints them: "\nDETAIL:  ...",
/// "\nHINT:  ...", "\nCONTEXT:  ..." (in that order, each at most once).
/// The message (sqlite3_errmsg()) keeps them, so the shell and sqlite3
/// with the extension show them. Where they start travels with the
/// message in its ErrorState (ErrorState.fields), set by the one that
/// writes them (joinFields(), errorFieldsAt(), api.resultErrorFields()):
/// the fields are taken apart by those offsets (splitFields(): the wire
/// protocol's ErrorResponse, ErrorInfo), never by reading the text, so a
/// value quoted in a message cannot pass for a field.
pub const detail_mark = int.ErrorFields.detail_mark;
pub const hint_mark = int.ErrorFields.hint_mark;
pub const context_mark = int.ErrorFields.context_mark;

const marks = int.ErrorFields.marks;

/// The fields of an error message (see detail_mark), and of a notice.
pub const ErrorFields = int.ErrorFields;

/// Where the fields of `f` start in its text (ErrorFields.format()).
/// None for a message without fields, or an empty one (offset 0 is none).
pub fn fieldsAt(f: ErrorFields) int.ErrorState.FieldsAt {
    var at: [3]u32 = .{ 0, 0, 0 };
    if (f.message.len == 0) return .{};
    var n: usize = f.message.len;
    for (f.values(), marks, &at) |v, mark, *o| if (v) |t| {
        o.* = std.math.cast(u32, n) orelse return .{};
        n += mark.len + t.len;
    };
    return .{ .detail = at[0], .hint = at[1], .context = at[2] };
}

/// The text of `f` (ErrorFields.format()) in `a`, and its ErrorState
/// `state` with the fields' offsets (not its names: ErrorNames.Store).
pub fn joinFields(a: std.mem.Allocator, state: int.ErrorState, f: ErrorFields) error{OutOfMemory}!struct { [:0]u8, int.ErrorState } {
    return .{ try std.fmt.allocPrintSentinel(a, "{f}", .{f}, 0), state.withFields(fieldsAt(f)) };
}

/// Take error message `msg` apart into its fields at the offsets `at`
/// (its ErrorState's). Offsets that do not fall on the lines of their
/// fields, in order (a message changed after they were set), give none.
pub fn splitFields(msg: []const u8, at: int.ErrorState.FieldsAt) ErrorFields {
    if (!at.any()) return .{ .message = msg };
    const offs = [3]u32{ at.detail, at.hint, at.context };
    var vals: [3]?[]const u8 = .{ null, null, null };
    var end = msg.len;
    var i: usize = marks.len;
    while (i > 0) {
        i -= 1;
        const o = offs[i];
        if (o == 0) continue;
        if (o >= end or !std.mem.startsWith(u8, msg[o..end], marks[i])) return .{ .message = msg };
        vals[i] = msg[o + marks[i].len .. end];
        end = o;
    }
    return .{ .message = msg[0..end], .detail = vals[0], .hint = vals[1], .context = vals[2] };
}

test splitFields {
    const a = std.testing.allocator;
    const text, const st = try joinFields(a, .of("22P02"), .{ .message = "invalid input syntax for type json", .detail = "Token \"bad\" is invalid.", .context = "JSON data, line 1: {bad" });
    defer a.free(text);
    try std.testing.expectEqualStrings("invalid input syntax for type json\nDETAIL:  Token \"bad\" is invalid.\nCONTEXT:  JSON data, line 1: {bad", text);
    const f = splitFields(text, st.fields);
    try std.testing.expectEqualStrings("invalid input syntax for type json", f.message);
    try std.testing.expectEqualStrings("Token \"bad\" is invalid.", f.detail.?);
    try std.testing.expect(f.hint == null);
    try std.testing.expectEqualStrings("JSON data, line 1: {bad", f.context.?);
    // A message that quotes the text of a field has none.
    const quoted = "invalid input syntax for type integer: \"1\nHINT:  x\"";
    try std.testing.expectEqualStrings(quoted, splitFields(quoted, .{}).message);
    try std.testing.expect(splitFields(quoted, .{}).hint == null);
    // A field whose value quotes another's mark stays whole.
    const t2, const st2 = try joinFields(a, .of("23505"), .{ .message = "m", .detail = "Key (a)=(x\nHINT:  y) already exists." });
    defer a.free(t2);
    const g = splitFields(t2, st2.fields);
    try std.testing.expectEqualStrings("m", g.message);
    try std.testing.expectEqualStrings("Key (a)=(x\nHINT:  y) already exists.", g.detail.?);
    try std.testing.expect(g.hint == null);
    // Offsets that do not fall on their lines give no fields.
    try std.testing.expectEqualStrings("no such table: t", splitFields("no such table: t", .{ .hint = 3 }).message);
    const h = splitFields("function f() does not exist\nHINT:  No function matches.", .{ .hint = 27 });
    try std.testing.expectEqualStrings("function f() does not exist", h.message);
    try std.testing.expectEqualStrings("No function matches.", h.hint.?);
}

/// Port of sqlite3ErrorMsg(): record a compile error in `p`. The format
/// uses Zig syntax; messages must still match SQLite's word for word.
pub fn errorMsg(p: *Parse, comptime fmt: []const u8, args: anytype) void {
    errorMsgAt(p, null, fmt, args);
}

/// `errorMsg` for a message that quotes the text at `z` (formatted with
/// %T in the C code): its offset in the statement is recorded for
/// sqlite3_error_offset().
pub fn errorMsgAt(p: *Parse, z: ?[*]const u8, comptime fmt: []const u8, args: anytype) void {
    errorMsgState(p, z, null, fmt, args);
}

/// xqlite: add a notice to the statement `p` compiles (int.Notice), which
/// it reports each time it runs: PostgreSQL's NOTICE of a DDL statement
/// that skips what IF EXISTS or IF NOT EXISTS lets it skip. Lost if
/// memory runs out (it is not the statement's result).
pub fn notice(p: *Parse, n: int.Notice) void {
    p.xq_notices.append(p.arena, n) catch {};
}

/// notice() of a message formatted in the arena, with SQLSTATE `state`.
pub fn noticeFmt(p: *Parse, state: *const [5]u8, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(p.arena, fmt, args) catch return;
    notice(p, .{ .sqlstate = state.*, .fields = .{ .message = msg } });
}

/// The error just recorded in `p` (by errorMsg()) is `state`.
pub fn errorIs(p: *Parse, state: int.ErrorState) void {
    if (p.err_msg != null) p.err_state = state;
}

/// `errorMsgState` of an error with PostgreSQL's fields (detail_mark):
/// the message `f` with their lines, their offsets in `state`.
pub fn errorFieldsAt(p: *Parse, z: ?[*]const u8, state: int.ErrorState, f: ErrorFields) void {
    var st = state.withFields(fieldsAt(f));
    if (f.names.any()) st.names = p.db.xq.error_names.record(p.db.gpa, f.names);
    errorMsgState(p, z, st, "{f}", .{f});
}

/// Make `f` the message of the error already recorded in `p` (a
/// dialect's wording of it), which keeps its ErrorState but for the
/// offsets of the fields, set with the text so that they cannot
/// disagree.
pub fn rewordError(p: *Parse, f: ErrorFields) error{OutOfMemory}!void {
    const text, const st = try joinFields(p.arena, p.err_state orelse .of("XX000"), f);
    p.err_msg = text;
    if (p.err_state) |*s| s.fields = st.fields;
}

/// `errorMsgAt` of an error whose ErrorState is known (`state`): the
/// SQLSTATE, and the number of a dialect.
pub fn errorMsgState(p: *Parse, z: ?[*]const u8, state: ?int.ErrorState, comptime fmt: []const u8, args: anytype) void {
    const db = p.db;
    db.err_byte_offset = -2;
    if (z) |zp| recordErrorByteOffset(p, zp);
    if (db.err_byte_offset < -1) db.err_byte_offset = -1;
    const msg = std.fmt.allocPrintSentinel(p.arena, fmt, args, 0) catch {
        p.n_err += 1;
        p.rc = RC.NOMEM;
        return;
    };
    if (db.suppress_err != 0) {
        if (db.malloc_failed) {
            p.n_err += 1;
            p.rc = RC.NOMEM;
        }
        return;
    }
    p.n_err += 1;
    p.err_msg = msg;
    p.err_state = state orelse comptime int.ErrorState.ofFormat(fmt);
    p.rc = RC.ERROR;
    p.with = null;
}

/// Port of sqlite3RecordErrorByteOffset(): while a message is formatted,
/// remember where `z` is in the statement, if it points into it.
pub fn recordErrorByteOffset(p: *Parse, z: [*]const u8) void {
    const db = p.db;
    if (db.err_byte_offset != -2) return;
    const start = @intFromPtr(p.tail.ptr);
    const at = @intFromPtr(z);
    if (at < start or at >= start + p.tail.len) return;
    db.err_byte_offset = @intCast(at - start);
}

/// Port of sqlite3Dequote(): remove the quotes from a quoted string or
/// identifier in place (doubled quotes become one, [x] becomes x). No-op
/// if `z` is not quoted. Returns the new length.
pub fn dequote(z: [:0]u8) [:0]u8 {
    if (z.len == 0) return z;
    var quote = z[0];
    if (!ctype.isQuote(quote)) return z;
    if (quote == '[') quote = ']';
    var i: usize = 1;
    var j: usize = 0;
    while (true) : (i += 1) {
        std.debug.assert(z[i] != 0);
        if (z[i] == quote) {
            if (z[i + 1] == quote) {
                z[j] = quote;
                j += 1;
                i += 1;
            } else {
                break;
            }
        } else {
            z[j] = z[i];
            j += 1;
        }
    }
    z[j] = 0;
    return z[0..j :0];
}

/// Port of sqlite3DequoteExpr().
pub fn dequoteExpr(e: *Expr) void {
    const tok = e.u.token.?;
    std.debug.assert(ctype.isQuote(tok[0]));
    e.flags.set(.{ .Quoted = true, .DblQuoted = tok[0] == '"' });
    e.u.token = dequote(tok);
}

/// Port of sqlite3DequoteNumber(): turn a QNUMBER (digits with '_'
/// separators) into an INTEGER or FLOAT.
pub fn dequoteNumber(p: *Parse, e: *Expr) void {
    std.debug.assert(e.op == TK.QNUMBER);
    const z = e.u.token.?;
    const hex = z[0] == '0' and (z[1] == 'x' or z[1] == 'X');
    e.op = TK.INTEGER;
    var out: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        const c = z[i];
        if (c != '_') {
            z[out] = c;
            out += 1;
            if (c == 'e' or c == 'E' or c == '.') e.op = TK.FLOAT;
        } else {
            const ok = if (hex)
                i > 0 and ctype.isXdigit(z[i - 1]) and ctype.isXdigit(z[i + 1])
            else
                i > 0 and ctype.isDigit(z[i - 1]) and ctype.isDigit(z[i + 1]);
            if (!ok) errorMsgState(p, null, .of("42601"), "unrecognized token: \"{s}\"", .{std.mem.sliceTo(z, 0)});
        }
        if (c == 0) break;
    }
    e.u.token = z[0 .. out - 1 :0];
    if (hex) e.op = TK.INTEGER;
    // tag-20240227-a: integers that fit in 32 bits use EP_IntValue.
    if (e.op == TK.INTEGER) {
        if (getInt32(e.u.token.?)) |v| {
            e.u = .{ .value = v };
            e.flags.IntValue = true;
        }
    }
}

/// Port of sqlite3DequoteToken(): drop the quotes of a token if that
/// needs no copy (no quote characters inside).
pub fn dequoteToken(t: *Token) void {
    if (t.n < 2) return;
    const z = t.z.?;
    if (!ctype.isQuote(z[0])) return;
    for (1..t.n - 1) |i| if (ctype.isQuote(z[i])) return;
    t.n -= 2;
    t.z = z + 1;
}

pub fn hexToInt(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

/// Port of sqlite3GetInt32(): the value of a decimal or hex integer that
/// fits in 32 bits, ignoring trailing text; null otherwise.
pub fn getInt32(z_arg: []const u8) ?i32 {
    var z = z_arg;
    const at = struct {
        fn f(s: []const u8, i: usize) u8 {
            return if (i < s.len) s[i] else 0;
        }
    }.f;
    var neg = false;
    if (at(z, 0) == '-') {
        neg = true;
        z = z[1..];
    } else if (at(z, 0) == '+') {
        z = z[1..];
    } else if (at(z, 0) == '0' and (at(z, 1) == 'x' or at(z, 1) == 'X') and ctype.isXdigit(at(z, 2))) {
        z = z[2..];
        while (at(z, 0) == '0') z = z[1..];
        var u: u32 = 0;
        var i: usize = 0;
        while (i < 8 and ctype.isXdigit(at(z, i))) : (i += 1) u = u * 16 + hexToInt(z[i]);
        if (u & 0x80000000 == 0 and !ctype.isXdigit(at(z, i))) return @bitCast(u);
        return null;
    }
    if (!ctype.isDigit(at(z, 0))) return null;
    while (at(z, 0) == '0') z = z[1..];
    var v: i64 = 0;
    var i: usize = 0;
    while (i < 11 and ctype.isDigit(at(z, i))) : (i += 1) v = v * 10 + (z[i] - '0');
    if (i > 10) return null;
    if (v - @intFromBool(neg) > 2147483647) return null;
    if (neg) v = -v;
    return @intCast(v);
}

/// Result of `atoi64` (the return codes of sqlite3Atoi64()).
pub const AtoiResult = enum(i8) {
    /// Not even a prefix looks like an integer.
    not_a_number = -1,
    ok = 0,
    /// Non-space text follows the integer.
    excess_text = 1,
    /// Too large for 64 bits.
    overflow = 2,
    /// Exactly 9223372036854775808.
    min_magnitude = 3,
};

fn compare2pow63(z: []const u8) i32 {
    const pow63 = "922337203685477580";
    var c: i32 = 0;
    var i: usize = 0;
    while (c == 0 and i < 18) : (i += 1) c = (@as(i32, z[i]) - pow63[i]) * 10;
    if (c == 0) c = @as(i32, z[18]) - '8';
    return c;
}

/// Port of sqlite3Atoi64() for UTF-8: convert decimal text to an i64.
pub fn atoi64(z_arg: []const u8, out: *i64) AtoiResult {
    var z = z_arg;
    while (z.len > 0 and ctype.isSpace(z[0])) z = z[1..];
    var neg = false;
    if (z.len > 0) {
        if (z[0] == '-') {
            neg = true;
            z = z[1..];
        } else if (z[0] == '+') {
            z = z[1..];
        }
    }
    const start_len = z.len;
    while (z.len > 0 and z[0] == '0') z = z[1..];
    var u: u64 = 0;
    var i: usize = 0;
    while (i < z.len and ctype.isDigit(z[i])) : (i += 1) u = u *% 10 +% (z[i] - '0');
    const largest: u64 = std.math.maxInt(i64);
    if (u > largest) {
        out.* = if (neg) std.math.minInt(i64) else std.math.maxInt(i64);
    } else if (neg) {
        out.* = -@as(i64, @intCast(u));
    } else {
        out.* = @intCast(u);
    }
    var rc: AtoiResult = .ok;
    if (i == 0 and start_len == z.len) {
        rc = .not_a_number;
    } else if (i < z.len) {
        for (z[i..]) |c| {
            if (!ctype.isSpace(c)) {
                rc = .excess_text;
                break;
            }
        }
    }
    if (i < 19) return rc;
    const j: i32 = if (i > 19) 1 else compare2pow63(z);
    if (j < 0) return rc;
    out.* = if (neg) std.math.minInt(i64) else std.math.maxInt(i64);
    if (j > 0) return .overflow;
    return if (neg) rc else .min_magnitude;
}

/// Port of sqlite3DecOrHexToI64(): like `atoi64` but also accepts hex
/// ("0x..."), which is never treated as overflowing into a negative.
pub fn decOrHexToI64(z: [:0]const u8, out: *i64) AtoiResult {
    if (z[0] == '0' and (z[1] == 'x' or z[1] == 'X')) {
        var u: u64 = 0;
        var i: usize = 2;
        while (z[i] == '0') i += 1;
        var k = i;
        while (ctype.isXdigit(z[k])) : (k += 1) u = u *% 16 +% hexToInt(z[k]);
        out.* = @bitCast(u);
        if (k - i > 16) return .overflow;
        if (z[k] != 0) return .excess_text;
        return .ok;
    }
    var n: usize = 0;
    while (std.mem.indexOfScalar(u8, "+- \n\t0123456789", z[n]) != null and z[n] != 0) n += 1;
    if (z[n] != 0) n += 1;
    return atoi64(z[0..n], out);
}

/// Port of sqlite3IsTrueOrFalse(): EP_IsTrue for "true", EP_IsFalse for
/// "false" (any case), else 0.
pub fn isTrueOrFalse(z: []const u8) int.EP {
    if (ctype.eqlNoCase(z, "true")) return .{ .IsTrue = true };
    if (ctype.eqlNoCase(z, "false")) return .{ .IsFalse = true };
    return .{};
}

test "util: dequote" {
    var buf = "'it''s'".*;
    try std.testing.expectEqualStrings("it's", dequote(&buf));
    var b2 = "[a b]".*;
    try std.testing.expectEqualStrings("a b", dequote(&b2));
    var b3 = "plain".*;
    try std.testing.expectEqualStrings("plain", dequote(&b3));
}

test "util: integer parsing" {
    try std.testing.expectEqual(@as(?i32, 2147483647), getInt32("2147483647"));
    try std.testing.expectEqual(@as(?i32, null), getInt32("2147483648"));
    try std.testing.expectEqual(@as(?i32, -2147483648), getInt32("-2147483648"));
    try std.testing.expectEqual(@as(?i32, 255), getInt32("0xff"));
    try std.testing.expectEqual(@as(?i32, null), getInt32("0x80000000"));
    var v: i64 = 0;
    try std.testing.expectEqual(AtoiResult.ok, atoi64("9223372036854775807", &v));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), v);
    try std.testing.expectEqual(AtoiResult.min_magnitude, atoi64("9223372036854775808", &v));
    try std.testing.expectEqual(AtoiResult.ok, atoi64("-9223372036854775808", &v));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), v);
    try std.testing.expectEqual(AtoiResult.overflow, atoi64("99999999999999999999", &v));
    try std.testing.expectEqual(AtoiResult.excess_text, atoi64("12x", &v));
    try std.testing.expectEqual(AtoiResult.not_a_number, atoi64("x", &v));
    try std.testing.expectEqual(AtoiResult.ok, decOrHexToI64("0xffffffffffffffff", &v));
    try std.testing.expectEqual(@as(i64, -1), v);
}

/// Port of sqlite3ErrStr(): the English text of a result code.
pub fn errStr(rc: i32) [:0]const u8 {
    const msgs = [_]?[:0]const u8{
        "not an error",
        "SQL logic error",
        null,
        "access permission denied",
        "query aborted",
        "database is locked",
        "database table is locked",
        "out of memory",
        "attempt to write a readonly database",
        "interrupted",
        "disk I/O error",
        "database disk image is malformed",
        "unknown operation",
        "database or disk is full",
        "unable to open database file",
        "locking protocol",
        null,
        "database schema has changed",
        "string or blob too big",
        "constraint failed",
        "datatype mismatch",
        "bad parameter or other API misuse",
        null,
        "authorization denied",
        null,
        "column index out of range",
        "file is not a database",
        "notification message",
        "warning message",
    };
    // SQLITE_ABORT_ROLLBACK = SQLITE_ABORT | (2<<8).
    if (rc == RC.ABORT_ROLLBACK) return "abort due to ROLLBACK";
    if (rc == RC.ROW) return "another row available";
    if (rc == RC.DONE) return "no more rows available";
    const primary: usize = @intCast(rc & 0xff);
    if (primary < msgs.len) if (msgs[primary]) |m| return m;
    return "unknown error";
}

/// Port of sqlite3LogEst(): 10*log2(x), roughly.
pub fn logEst(x_arg: u64) i16 {
    const a = [_]i16{ 0, 2, 3, 5, 6, 7, 8, 9 };
    var y: i16 = 40;
    var x = x_arg;
    if (x < 8) {
        if (x < 2) return 0;
        while (x < 8) {
            y -= 10;
            x <<= 1;
        }
    } else {
        const i: u6 = @intCast(60 - @clz(x));
        y += @as(i16, i) * 10;
        x >>= i;
    }
    return a[@intCast(x & 7)] + y - 10;
}

/// Port of sqlite3LogEstFromDouble(): the LogEst of a double.
pub fn logEstFromDouble(x: f64) i16 {
    if (x <= 1) return 0;
    if (x <= 2000000000) return logEst(@intFromFloat(x));
    const a: u64 = @bitCast(x);
    const e: i16 = @intCast(@as(i64, @intCast(a >> 52)) - 1022);
    return e * 10;
}

/// Port of sqlite3ProgressCheck() (without the progress callback, which is
/// not ported): stop preparing a statement if it was interrupted.
pub fn progressCheck(p: *int.Parse) void {
    if (p.db.is_interrupted.load(.monotonic)) {
        p.n_err += 1;
        p.rc = int.RC.INTERRUPT;
    }
}

/// Port of sqlite3LogEstToInt(): the integer a LogEst stands for.
pub fn logEstToInt(x_arg: i16) u64 {
    var n: u64 = @bitCast(@as(i64, @rem(x_arg, 10)));
    const x = @divTrunc(x_arg, 10);
    if (n >= 5) n -%= 2 else if (n >= 1) n -%= 1;
    if (x > 60) return std.math.maxInt(i64);
    if (x >= 3) return (n +% 8) << @intCast(x - 3);
    return (n +% 8) >> @intCast(@min(63, 3 - @as(i32, x)));
}

/// Port of sqlite3HexToBlob(): the bytes of the hex digits `z` (an even
/// number of them), allocated from `a`.
pub fn hexToBlob(a: std.mem.Allocator, z: []const u8) error{OutOfMemory}![]u8 {
    const out = try a.alloc(u8, z.len / 2);
    for (out, 0..) |*b, i| b.* = (hexToInt(z[2 * i]) << 4) | hexToInt(z[2 * i + 1]);
    return out;
}

/// The "%r" conversion of printf: an ordinal like "1st", "2nd", "11th".
pub fn ordinal(n: usize) Ordinal {
    return .{ .n = n };
}

pub const Ordinal = struct {
    n: usize,

    pub fn format(o: Ordinal, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const suffixes = [_][]const u8{ "th", "st", "nd", "rd" };
        var x = o.n % 10;
        if (x >= 4 or (o.n / 10) % 10 == 1) x = 0;
        try w.print("{d}{s}", .{ o.n, suffixes[x] });
    }
};

/// The "%S" conversion of printf: the name of a FROM term, as "db.name",
/// its alias, or a description of its subquery.
pub fn srcItemName(item: *const int.SrcItem) SrcItemName {
    return .{ .item = item };
}

/// The "%!S" conversion: like "%S", but the table name before the alias.
pub fn srcItemNameNoAlias(item: *const int.SrcItem) SrcItemName {
    return .{ .item = item, .alt = true };
}

pub const SrcItemName = struct {
    item: *const int.SrcItem,
    alt: bool = false,

    pub fn format(n: SrcItemName, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const it = n.item;
        if (!n.alt) if (it.alias) |alias| return w.writeAll(alias);
        if (it.name) |name| {
            if (!it.fg.fixed_schema and !it.fg.is_subquery) if (it.u4.database) |zdb| {
                try w.print("{s}.", .{zdb});
            };
            return w.writeAll(name);
        }
        if (it.alias) |alias| return w.writeAll(alias);
        if (!it.fg.is_subquery) return;
        const sel = it.u4.subq.?.select;
        if (sel.sel_flags.NestedFrom) {
            try w.print("(join-{d})", .{sel.sel_id});
        } else if (sel.sel_flags.MultiValue) {
            try w.print("{d}-ROW VALUES CLAUSE", .{it.u1.n_row});
        } else {
            try w.print("(subquery-{d})", .{sel.sel_id});
        }
    }
};

/// Port of sqlite3LogEstAdd(): the LogEst of the sum of two LogEst values.
pub fn logEstAdd(a: i16, b: i16) i16 {
    const x = [_]u8{ 10, 10, 9, 9, 8, 8, 7, 7, 7, 6, 6, 6, 5, 5, 5, 4, 4, 4, 4, 3, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2, 2, 2 };
    const hi, const lo = if (a >= b) .{ a, b } else .{ b, a };
    if (@as(i32, hi) > @as(i32, lo) + 49) return hi;
    if (@as(i32, hi) > @as(i32, lo) + 31) return hi + 1;
    return hi + x[@intCast(hi - lo)];
}

/// sqlite3_log(): `code` and the message go to the logger of
/// SQLITE_CONFIG_LOG, if one is set.
pub const log = @import("xqlite_vfs").vfs.log;

/// Whether log() has anywhere to write (sqlite3GlobalConfig.xLog).
pub fn logging() bool {
    return @import("xqlite_vfs").vfs.log_fn != null;
}

/// Port of sqlite3ReportError(): log where the error `code` was first
/// found ("index corruption", "misuse": `what`), with the source file
/// in place of the source id.
pub fn reportError(code: i32, src: std.builtin.SourceLocation, what: []const u8) void {
    log(code, "{s} at line {d} of [{s}]", .{ what, src.line, std.fs.path.basename(src.file) });
}

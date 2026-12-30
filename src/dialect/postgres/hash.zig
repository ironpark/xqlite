//! PostgreSQL's hash functions that programs call, mostly to make an
//! advisory lock's key of a name: hashtext(text), hashtextextended(text,
//! bigint), hashint4(integer), hashint8(bigint). The values are those of
//! PostgreSQL's hash_bytes() and hash_bytes_extended() (Bob Jenkins'
//! lookup3) on a little-endian machine, and an index or a partition of a
//! user's may be on them: they do not change.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const typing = @import("../../sql/typing.zig");
const api = @import("../../vdbe/api.zig");
const dfunc = @import("../func.zig");
const integer = @import("integer.zig");
const operand = @import("operand.zig");
const noFunction = @import("typing.zig").noFunction;

const Mem = dfunc.Mem;
const Context = dfunc.Context;

const det: dfunc.Options = .{ .deterministic = true };

pub const functions = [_]int.FuncDef{
    dfunc.scalar("hashtext", 1, det, textFunc),
    dfunc.scalar("hashtextextended", 2, det, textExtendedFunc),
    dfunc.scalar("hashint4", 1, det, int4Func),
    dfunc.scalar("hashint8", 1, det, int8Func),
};

/// The state of lookup3.
const State = struct {
    a: u32,
    b: u32,
    c: u32,

    fn init(len: usize) State {
        const x = 0x9e3779b9 +% @as(u32, @truncate(len)) +% 3923095;
        return .{ .a = x, .b = x, .c = x };
    }

    fn mix(s: *State) void {
        inline for (.{ .{ "a", "c", "b", 4 }, .{ "b", "a", "c", 6 }, .{ "c", "b", "a", 8 }, .{ "a", "c", "b", 16 }, .{ "b", "a", "c", 19 }, .{ "c", "b", "a", 4 } }) |r| {
            const y = @field(s, r[1]);
            @field(s, r[0]) = (@field(s, r[0]) -% y) ^ std.math.rotl(u32, y, r[3]);
            @field(s, r[1]) = y +% @field(s, r[2]);
        }
    }

    fn final(s: *State) void {
        inline for (.{ .{ "c", "b", 14 }, .{ "a", "c", 11 }, .{ "b", "a", 25 }, .{ "c", "b", 16 }, .{ "a", "c", 4 }, .{ "b", "a", 14 }, .{ "c", "b", 24 } }) |r| {
            const y = @field(s, r[1]);
            @field(s, r[0]) = (@field(s, r[0]) ^ y) -% std.math.rotl(u32, y, r[2]);
        }
    }
};

/// hash_bytes() is the low half of it with seed 0.
fn hashBytes(bytes: []const u8, seed: u64) u64 {
    var s: State = .init(bytes.len);
    if (seed != 0) {
        s.a +%= @truncate(seed >> 32);
        s.b +%= @truncate(seed);
        s.mix();
    }
    var rest = bytes;
    while (rest.len >= 12) : (rest = rest[12..]) {
        s.a +%= std.mem.readInt(u32, rest[0..4], .little);
        s.b +%= std.mem.readInt(u32, rest[4..8], .little);
        s.c +%= std.mem.readInt(u32, rest[8..12], .little);
        s.mix();
    }
    // The low byte of c is the length's: the last three are above it.
    var tail: [12]u8 = @splat(0);
    @memcpy(tail[0..@min(rest.len, 8)], rest[0..@min(rest.len, 8)]);
    if (rest.len > 8) @memcpy(tail[9..][0 .. rest.len - 8], rest[8..]);
    s.a +%= std.mem.readInt(u32, tail[0..4], .little);
    s.b +%= std.mem.readInt(u32, tail[4..8], .little);
    s.c +%= std.mem.readInt(u32, tail[8..12], .little);
    s.final();
    return @as(u64, s.b) << 32 | s.c;
}

/// hash_bytes_uint32().
fn hashInt(k: u32) u64 {
    return hashBytes(std.mem.asBytes(&std.mem.nativeToLittle(u32, k)), 0);
}

fn resultInt4(ctx: *Context, h: u64) void {
    api.resultInt64(ctx, @as(i32, @bitCast(@as(u32, @truncate(h)))));
}

fn textFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    resultInt4(ctx, hashBytes(dfunc.text(ctx, argv[0]) orelse return, 0));
}

fn textExtendedFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const seed = integer.argument(ctx, argv[1], .int8) orelse return;
    api.resultInt64(ctx, @bitCast(hashBytes(dfunc.text(ctx, argv[0]) orelse return, @bitCast(seed))));
}

fn int4Func(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    resultInt4(ctx, hashInt(@bitCast(@as(i32, @intCast(integer.argument(ctx, argv[0], .int4) orelse return)))));
}

/// (The same as hashint4() of a value that is an integer's.)
fn int8Func(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const v = integer.argument(ctx, argv[0], .int8) orelse return;
    const high: u32 = @bitCast(@as(i32, @truncate(v >> 32)));
    const low: u32 = @truncate(@as(u64, @bitCast(v)));
    resultInt4(ctx, hashInt(low ^ if (v >= 0) high else ~high));
}

/// PostgreSQL's choice of the function by its arguments, for call `e` of
/// `name` (overload.zig). Null: another function.
pub fn call(c: *typing.Ctx, e: *int.Expr, name: []const u8, items: []int.ExprListItem) typing.Error!?bool {
    const width: integer.Width = for (functions) |f| {
        if (std.mem.eql(u8, name, f.name)) break if (std.mem.eql(u8, name, "hashint4")) .int4 else .int8;
    } else return null;
    if (items.len == 0) return false;
    if (!std.mem.startsWith(u8, name, "hashtext")) return try integer.typeArgument(c, e, &items[0], width);
    var changed = false;
    const x = items[0].expr.?;
    if (x.op == int.TK.VARIABLE and x.xq_type == typing.unknown) {
        try typing.retypeParam(c.p, x, typing.plain(.text));
    } else if (!operand.untyped(x)) switch (operand.logical(c, x)) {
        .text, .varchar, .unknown => {},
        // The cast to text takes the padding away.
        .char => {
            items[0].expr = try c.call("rtrim", &.{x});
            changed = true;
        },
        else => return noFunction(c, e),
    };
    if (items.len == 2 and try integer.typeArgument(c, e, &items[1], width)) changed = true;
    return changed;
}

test "hashtext, hashtextextended, hashint4, hashint8" {
    // PostgreSQL 18's values; many more are in
    // tools/dialect/pg-advisory-cases.txt.
    const testing = std.testing;
    const h = struct {
        fn h(s: []const u8) i32 {
            return @bitCast(@as(u32, @truncate(hashBytes(s, 0))));
        }
    }.h;
    try testing.expectEqual(@as(i32, -1477818771), h(""));
    try testing.expectEqual(@as(i32, 1075015857), h("a"));
    try testing.expectEqual(@as(i32, -827430201), h("The quick brown fox jumps over the lazy dog"));
    try testing.expectEqual(@as(i64, -1390133477695463801), @as(i64, @bitCast(hashBytes("a", @bitCast(@as(i64, -7))))));
}

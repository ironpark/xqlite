//! PostgreSQL's bytea text: byteain()'s two formats read, byteaout()'s hex
//! written.

const std = @import("std");
const Allocator = std.mem.Allocator;
const array = @import("array.zig");

pub const Fail = struct { msg: []const u8, state: [5]u8 };
pub const Input = union(enum) { bytes: []const u8, failed: Fail };

/// byteain(): `\x` and hex digits (spaces between pairs), else the escape
/// format (`\\` a backslash, `\ooo` an octal byte). The bytes may be `z`.
/// `blocks` decodes digit pairs from the start of a text, some or none, and
/// tells how many digits (pkg/base's simd.hexDecodeBlocks; noBlocks).
pub fn input(a: Allocator, z: []const u8, comptime blocks: fn ([]u8, []const u8) usize) error{OutOfMemory}!Input {
    if (std.mem.startsWith(u8, z, "\\x")) {
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(a, z.len / 2);
        var i: usize = 2;
        while (i < z.len) {
            const used = blocks(out.unusedCapacitySlice(), z[i..]);
            out.items.len += used / 2;
            i += used;
            if (i >= z.len) break;
            if (z[i] == ' ' or z[i] == '\t' or z[i] == '\n' or z[i] == '\r') {
                i += 1;
                continue;
            }
            const hi = std.fmt.charToDigit(z[i], 16) catch return badDigit(a, z[i..]);
            if (i + 1 >= z.len) return .{ .failed = .{ .msg = "invalid hexadecimal data: odd number of digits", .state = "22023".* } };
            const lo = std.fmt.charToDigit(z[i + 1], 16) catch return badDigit(a, z[i + 1 ..]);
            try out.append(a, hi * 16 + lo);
            i += 2;
        }
        return .{ .bytes = out.items };
    }
    if (std.mem.indexOfScalar(u8, z, '\\') == null) return .{ .bytes = z };
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, z.len);
    var i: usize = 0;
    while (i < z.len) {
        const rest = z[i..];
        if (rest[0] != '\\') {
            out.appendAssumeCapacity(rest[0]);
            i += 1;
        } else if (rest.len > 1 and rest[1] == '\\') {
            out.appendAssumeCapacity('\\');
            i += 2;
        } else if (rest.len > 3 and octal(rest[1], '3') and octal(rest[2], '7') and octal(rest[3], '7')) {
            out.appendAssumeCapacity((rest[1] - '0') * 64 + (rest[2] - '0') * 8 + (rest[3] - '0'));
            i += 4;
        } else return .{ .failed = .{ .msg = "invalid input syntax for type bytea", .state = "22P02".* } };
    }
    return .{ .bytes = out.items };
}

fn octal(c: u8, max: u8) bool {
    return c >= '0' and c <= max;
}

fn badDigit(a: Allocator, rest: []const u8) error{OutOfMemory}!Input {
    const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
    return .{ .failed = .{ .msg = try std.fmt.allocPrint(a, "invalid hexadecimal digit: \"{s}\"", .{rest[0..@min(n, rest.len)]}), .state = "22023".* } };
}

/// byteaout() of bytea_output hex: `\x` and the digits.
pub fn output(a: Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "\\x{x}", .{bytes});
}

/// The text of a bytea[] with each element in hex, as array_out() writes it
/// (`{abc}` is `{"\\x616263"}`): two arrays of equal elements are one text.
pub const ArrayInput = union(enum) { text: []const u8, failed: Fail, malformed };

pub fn arrayInput(a: Allocator, z: []const u8, comptime blocks: fn ([]u8, []const u8) usize) error{OutOfMemory}!ArrayInput {
    var x = array.parse(a, z, false) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .malformed;
    for (x.elems) |*e| if (e.*) |t| switch (try input(a, t, blocks)) {
        .bytes => |b| e.* = try output(a, b),
        .failed => |f| return .{ .failed = f },
    };
    return .{ .text = try array.write(a, &x) };
}

pub fn noBlocks(_: []u8, _: []const u8) usize {
    return 0;
}

test arrayInput {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{\"\\\\x616263\",NULL,\"\\\\xab\"}", (try arrayInput(a, "{abc,null,\"\\\\xAB\"}", noBlocks)).text);
    try std.testing.expectEqualStrings("22023", &(try arrayInput(a, "{\"\\\\x0\"}", noBlocks)).failed.state);
    try std.testing.expect(try arrayInput(a, "{a", noBlocks) == .malformed);
}

test input {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eq = std.testing.expectEqualStrings;
    for ([_][2][]const u8{
        .{ "\\x0aFF", "\x0a\xff" },                                                                                           .{ "\\x", "" },                   .{ "", "" },
        .{ "\\x01 02", "\x01\x02" },                                                                                          .{ "abc\\000\\\\", "abc\x00\\" }, .{ "\\377", "\xff" },
        .{ "\\x000102030405060708090a0b0c0d0e0f10", "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10" },
    }) |x| try eq(x[1], (try input(a, x[0], noBlocks)).bytes);
    for ([_][3][]const u8{
        .{ "\\x0", "22023", "invalid hexadecimal data: odd number of digits" },
        .{ "\\x0 1", "22023", "invalid hexadecimal digit: \" \"" },
        .{ "\\x0g", "22023", "invalid hexadecimal digit: \"g\"" },
        .{ "\\x\xed\x95\x9c", "22023", "invalid hexadecimal digit: \"\xed\x95\x9c\"" },
        .{ "a\\", "22P02", "invalid input syntax for type bytea" },
        .{ "\\400", "22P02", "invalid input syntax for type bytea" },
    }) |x| {
        const f = (try input(a, x[0], noBlocks)).failed;
        try eq(x[1], &f.state);
        try eq(x[2], f.msg);
    }
}

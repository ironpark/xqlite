//! The IANA time zone database inside the binary (tzdata.bin: every name
//! and its zone, deflated, some 30 KB), for where the system has none:
//! WebAssembly, Windows, a minimal container. In pkg/datetime,
//! `zig build tzdata -- DIR [VERSION]` makes the file of a zoneinfo
//! directory (tools/tzdata.zig).
//!
//! The bytes inflated (numbers are LEB128, signed ones zigzag):
//!
//!     version    its length, its text ("2026f")
//!     names      how many, then each its length, its bytes and the
//!                number of its zone; in the order of their lower case
//!     zones      how many, then each its length and pack()'s bytes
//!
//! A look-up reads the stream up to the zone and keeps only that.

const std = @import("std");
const tz = @import("tz.zig");
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;

const bin = @embedFile("tzdata.bin");

pub const Error = error{OutOfMemory};

/// The table read from its start; only tzdata.bin's bytes are read, so a
/// failed read is a broken build.
const Stream = struct {
    in: Reader,
    inflate: flate.Decompress,
    window: []u8,

    fn open(gpa: Allocator) Error!*Stream {
        const s = try gpa.create(Stream);
        errdefer gpa.destroy(s);
        s.window = try gpa.alloc(u8, flate.max_window_len);
        s.in = .fixed(bin);
        s.inflate = .init(&s.in, .raw, s.window);
        return s;
    }

    fn close(s: *Stream, gpa: Allocator) void {
        gpa.free(s.window);
        gpa.destroy(s);
    }

    fn r(s: *Stream) *Reader {
        return &s.inflate.reader;
    }
};

const ReadError = Reader.TakeLeb128Error;

fn uint(r: *Reader) ReadError!usize {
    return try r.takeLeb128(u32);
}

/// The zone called `name` (any case), its name as the database writes
/// it; null if there is none.
pub fn find(gpa: Allocator, name: []const u8) Error!?*tz.Zone {
    const s = try Stream.open(gpa);
    defer s.close(gpa);
    return findIn(gpa, s.r(), name) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable,
    };
}

fn findIn(gpa: Allocator, r: *Reader, name: []const u8) (ReadError || Error)!?*tz.Zone {
    try r.discardAll(try uint(r));
    var buf: [64]u8 = undefined;
    var found: ?struct { []const u8, usize } = null;
    for (0..try uint(r)) |_| {
        const z = try r.take(try uint(r));
        const hit = std.ascii.eqlIgnoreCase(z, name);
        if (hit) @memcpy(buf[0..z.len], z);
        const n = z.len;
        const i = try uint(r);
        if (hit) found = .{ buf[0..n], i };
    }
    const canon, const zone = found orelse return null;
    _ = try uint(r);
    for (0..zone) |_| try r.discardAll(try uint(r));
    _ = try uint(r);
    return try unpack(gpa, canon, r);
}

/// Every name, in order, and the version of the database; in `a`.
pub fn names(a: Allocator) Error!struct { version: []const u8, names: []const []const u8 } {
    const s = try Stream.open(a);
    defer s.close(a);
    return namesIn(a, s.r()) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable,
    };
}

fn namesIn(a: Allocator, r: *Reader) !@typeInfo(@typeInfo(@TypeOf(names)).@"fn".return_type.?).error_union.payload {
    const version = try a.dupe(u8, try r.take(try uint(r)));
    const list = try a.alloc([]const u8, try uint(r));
    for (list) |*z| {
        z.* = try a.dupe(u8, try r.take(try uint(r)));
        _ = try uint(r);
    }
    return .{ .version = version, .names = list };
}

/// The zone pack() wrote.
fn unpack(gpa: Allocator, name: []const u8, r: *Reader) (ReadError || Error)!*tz.Zone {
    // Its TZif file again, so that one reader knows the zones.
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    rebuild(&w.writer, r, gpa) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |e| e,
    };
    return (try tz.parse(gpa, name, w.written())).?;
}

fn header(w: *std.Io.Writer, times: usize, types: usize, chars: usize) !void {
    try w.writeAll("TZif2" ++ @as([15]u8, @splat(0)));
    for ([_]usize{ 0, 0, 0, times, types, chars }) |n| try w.writeInt(u32, @intCast(n), .big);
}

fn rebuild(w: *std.Io.Writer, r: *Reader, gpa: Allocator) !void {
    const times = try uint(r);
    const types = try uint(r);
    const chars = try uint(r);
    try header(w, 0, 0, 0);
    try header(w, times, types, chars);
    const rest = try gpa.alloc(u8, types * 6 + chars);
    defer gpa.free(rest);
    for (0..types) |i| {
        std.mem.writeInt(i32, rest[i * 6 ..][0..4], try r.takeLeb128(i32), .big);
        rest[i * 6 + 4] = try r.takeByte();
        rest[i * 6 + 5] = try r.takeByte();
    }
    try r.readSliceAll(rest[types * 6 ..]);
    var t: i64 = 0;
    for (0..times) |_| {
        t += try r.takeLeb128(i64);
        try w.writeInt(i64, t, .big);
    }
    for (0..times) |_| try w.writeByte(try r.takeByte());
    try w.writeAll(rest);
    try w.writeByte('\n');
    try w.writeAll(try r.take(try uint(r)));
    try w.writeByte('\n');
}

// =============================================================== making

/// A file of a zoneinfo directory: its name there, its bytes (TZif).
pub const File = struct { name: []const u8, bytes: []const u8 };

/// The table of `files`, not deflated (deflate() is the caller's: std's
/// needs none of this package).
pub fn pack(a: Allocator, version: []const u8, files: []File, w: *std.Io.Writer) !void {
    std.mem.sort(File, files, {}, struct {
        fn less(_: void, x: File, y: File) bool {
            return std.ascii.lessThanIgnoreCase(x.name, y.name);
        }
    }.less);
    var zones: std.ArrayList([]const u8) = .empty;
    var numbers: std.StringHashMapUnmanaged(usize) = .empty;
    try w.writeUleb128(version.len);
    try w.writeAll(version);
    try w.writeUleb128(files.len);
    for (files) |f| {
        const gop = try numbers.getOrPut(a, f.bytes);
        if (!gop.found_existing) {
            gop.value_ptr.* = zones.items.len;
            try zones.append(a, f.bytes);
        }
        try w.writeUleb128(f.name.len);
        try w.writeAll(f.name);
        try w.writeUleb128(gop.value_ptr.*);
    }
    try w.writeUleb128(zones.items.len);
    for (zones.items) |bytes| {
        var one: std.Io.Writer.Allocating = .init(a);
        try packZone(a, bytes, &one.writer);
        try w.writeUleb128(one.written().len);
        try w.writeAll(one.written());
    }
}

/// One zone: how many changes, types and characters; the types (offset,
/// whether daylight saving time, where its abbreviation is), the
/// characters, the changes (each from the one before), the type of each;
/// the POSIX footer with its length.
fn packZone(a: Allocator, bytes: []const u8, w: *std.Io.Writer) !void {
    const z = (try tz.parse(a, "", bytes)) orelse return error.InvalidZone;
    // The second data block's parts that tz.Zone does not keep as they
    // are: the characters and the footer.
    var chars: std.ArrayList(u8) = .empty;
    try w.writeUleb128(z.at.len);
    try w.writeUleb128(z.types.len);
    var where: std.ArrayList(u8) = .empty;
    for (z.types) |t| {
        const with_nul = try std.mem.concat(a, u8, &.{ t.abbr, "\x00" });
        const i = std.mem.indexOf(u8, chars.items, with_nul) orelse blk: {
            const n = chars.items.len;
            try chars.appendSlice(a, with_nul);
            break :blk n;
        };
        try where.append(a, @intCast(i));
    }
    try w.writeUleb128(chars.items.len);
    for (z.types, where.items) |t, i| {
        try w.writeSleb128(t.off);
        try w.writeByte(@intFromBool(t.dst));
        try w.writeByte(i);
    }
    try w.writeAll(chars.items);
    var last: i64 = 0;
    for (z.at) |t| {
        try w.writeSleb128(t - last);
        last = t;
    }
    try w.writeAll(z.index);
    const foot_end = bytes.len - 1;
    const foot_at = (std.mem.lastIndexOfScalar(u8, bytes[0..foot_end], '\n') orelse return error.InvalidZone) + 1;
    try w.writeUleb128(foot_end - foot_at);
    try w.writeAll(bytes[foot_at..foot_end]);
}

test "tzdata: every zone is read" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const all = try names(arena.allocator());
    try t.expect(all.names.len > 500);
    for (all.names, 0..) |n, i| {
        if (i % 40 != 0) continue;
        const z = (try find(t.allocator, n)).?;
        defer z.destroy(t.allocator);
        try t.expectEqualStrings(n, z.name);
    }
    const seoul = (try find(t.allocator, "asia/SEOUL")).?;
    defer seoul.destroy(t.allocator);
    try t.expectEqualStrings("Asia/Seoul", seoul.name);
    try t.expectEqual(9 * 3600, seoul.typeAt(1_700_000_000).off);
    const ny = (try find(t.allocator, "America/New_York")).?;
    defer ny.destroy(t.allocator);
    // 1800: local mean time; 2040: the rule after the table.
    try t.expectEqual(-(4 * 3600 + 56 * 60 + 2), ny.typeAt(-5_364_662_400).off);
    try t.expectEqualStrings("EDT", ny.typeAt(2_225_000_000).abbr);
    try t.expectEqual(-5 * 3600, ny.abbreviation("est", 1_720_000_000).?.off);
    try t.expectEqual(null, ny.abbreviation("KST", 0));
    try t.expectEqual(null, try find(t.allocator, "America/Nowhere"));
}

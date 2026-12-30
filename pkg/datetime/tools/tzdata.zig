//! `zig build tzdata -- DIR [VERSION]` in pkg/datetime: writes
//! src/tzdata.bin (src/tzdata.zig) from DIR, a zoneinfo directory that
//! `zic -b slim` made (the system's /usr/share/zoneinfo, or tzdata's own
//! `make`). VERSION is the release of the database, by default what
//! DIR/tzdata.zi or DIR/+VERSION says.

const std = @import("std");
const Io = std.Io;
const datetime = @import("datetime");
const tzdata = datetime.tzdata;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.Usage; // OUT DIR [VERSION]
    var dir = try Io.Dir.cwd().openDir(io, args[2], .{ .iterate = true });
    defer dir.close(io);

    var files: std.ArrayList(tzdata.File) = .empty;
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        if (e.kind == .directory) continue;
        // The copies that count leap seconds, or are named as the others.
        if (std.mem.startsWith(u8, e.path, "right/") or std.mem.startsWith(u8, e.path, "posix/") or std.mem.eql(u8, e.path, "localtime")) continue;
        const bytes = dir.readFileAlloc(io, e.path, a, .limited(1 << 20)) catch continue;
        if (!std.mem.startsWith(u8, bytes, "TZif")) continue;
        try files.append(a, .{ .name = try a.dupe(u8, e.path), .bytes = bytes });
    }
    const version = if (args.len > 3) args[3] else try versionOf(a, io, dir);

    var packed_: Io.Writer.Allocating = .init(a);
    try tzdata.pack(a, version, files.items, &packed_.writer);
    var out: Io.Writer.Allocating = try .initCapacity(a, 1 << 16);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var c: std.compress.flate.Compress = try .init(&out.writer, window, .raw, .best);
    try c.writer.writeAll(packed_.written());
    try c.finish();
    try out.writer.flush();
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = out.written() });
    std.debug.print("tzdata {s}: {d} names, {d} bytes, deflated {d}\n", .{ version, files.items.len, packed_.written().len, out.written().len });
}

/// "# version 2026f" of tzdata.zi, or +VERSION's text.
fn versionOf(a: std.mem.Allocator, io: Io, dir: Io.Dir) ![]const u8 {
    if (dir.readFileAlloc(io, "tzdata.zi", a, .limited(1 << 22))) |z| {
        const line = std.mem.sliceTo(z, '\n');
        if (std.mem.startsWith(u8, line, "# version ")) return line["# version ".len..];
    } else |_| {}
    return std.mem.trim(u8, try dir.readFileAlloc(io, "+VERSION", a, .limited(64)), " \n");
}

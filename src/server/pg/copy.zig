//! The data of PostgreSQL's COPY: its text and CSV formats read a line at
//! a time (Lines, then fields()) and written (writeField()), and the
//! frame of the binary format (Tuples). What the lines are to look like
//! is the statement's (xqlite.Copy). Backend.copy() moves them between
//! the client and the statement.

const std = @import("std");
const xqlite = @import("xqlite");
const Copy = xqlite.Copy;
const Allocator = std.mem.Allocator;

/// An error of the data, as PostgreSQL reports it (SQLSTATE 22P04 but
/// where it says so).
pub const Problem = struct {
    sqlstate: *const [5]u8 = "22P04",
    message: []const u8,
    hint: ?[]const u8 = null,
};

/// The data received and not read yet, whatever its messages' bounds.
pub const Input = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    /// Where the unread data starts.
    pos: usize = 0,
    /// CopyDone came: there is no more.
    done: bool = false,

    pub fn deinit(in: *Input) void {
        in.buf.deinit(in.gpa);
    }

    /// Add a CopyData message's data. Slices of the data end here.
    pub fn add(in: *Input, data: []const u8) !void {
        if (in.pos > 0) {
            const rest = in.buf.items.len - in.pos;
            std.mem.copyForwards(u8, in.buf.items[0..rest], in.buf.items[in.pos..]);
            in.buf.shrinkRetainingCapacity(rest);
            in.pos = 0;
        }
        try in.buf.appendSlice(in.gpa, data);
    }

    fn unread(in: *const Input) []const u8 {
        return in.buf.items[in.pos..];
    }
};

/// The lines of the text and CSV formats.
pub const Lines = struct {
    in: Input,
    csv: bool,
    quote: u8,
    escape: u8,
    /// The number of the line read last, from 1; a CSV line of a quoted
    /// line end counts as the lines it is, once the first line's end has
    /// told what a line end is (as PostgreSQL counts).
    number: u64 = 0,
    eol: enum { unknown, nl, cr, crnl } = .unknown,
    /// The end-of-copy marker (`\.`) was read: the rest is ignored.
    ended: bool = false,
    problem: Problem = undefined,
    // How far into the unread data the line's end was looked for, and
    // CSV's state there.
    scan: usize = 0,
    quoted: bool = false,
    escaped: bool = false,

    pub fn init(gpa: Allocator, c: *const Copy) Lines {
        return .{ .in = .{ .gpa = gpa }, .csv = c.format == .csv, .quote = c.quote, .escape = c.escape };
    }

    pub const Error = error{
        /// The rest of the line has not come yet: Input.add() more.
        NeedMore,
        /// `problem` says what is wrong.
        BadData,
    };

    /// The next line, without its end; null after the last. Valid until
    /// the next Input.add().
    pub fn next(l: *Lines) Error!?[]const u8 {
        if (l.ended) return null;
        const z = l.in.unread();
        if (l.scan == 0) l.number += 1;
        const escape: ?u8 = if (l.quote == l.escape) null else l.escape;
        var i = l.scan;
        while (i < z.len) : (i += 1) {
            const c = z[i];
            if (l.csv) {
                if (l.quoted and escape != null and c == escape.?) l.escaped = !l.escaped;
                if (c == l.quote and !l.escaped) l.quoted = !l.quoted;
                if (escape == null or c != escape.?) l.escaped = false;
                if (l.quoted) {
                    if (c == @as(u8, if (l.eol == .nl) '\n' else '\r')) l.number += 1;
                    continue;
                }
            }
            switch (c) {
                '\r' => {
                    if (l.eol == .nl) return l.stray(true);
                    if (l.eol != .cr) {
                        // Alone, or the first half of \r\n.
                        if (i + 1 == z.len and !l.in.done) return l.wait(i);
                        if (i + 1 < z.len and z[i + 1] == '\n') {
                            l.eol = .crnl;
                            return l.take(z[0..i], i + 2);
                        }
                        if (l.eol == .crnl) return l.stray(true);
                        l.eol = .cr;
                    }
                    return l.take(z[0..i], i + 1);
                },
                '\n' => {
                    if (l.eol == .cr or l.eol == .crnl) return l.stray(false);
                    l.eol = .nl;
                    return l.take(z[0..i], i + 1);
                },
                '\\' => if (!l.csv) {
                    // The next byte is data, a line end too; `\.` is the
                    // end-of-copy marker.
                    if (i + 1 == z.len) {
                        if (!l.in.done) return l.wait(i);
                        continue;
                    }
                    if (z[i + 1] != '.') {
                        i += 1;
                        continue;
                    }
                    if (i + 2 == z.len and !l.in.done) return l.wait(i);
                    if (i + 2 < z.len) switch (z[i + 2]) {
                        '\n' => if (l.eol == .cr or l.eol == .crnl) return l.bad("end-of-copy marker does not match previous newline style"),
                        '\r' => if (l.eol == .nl) return l.bad("end-of-copy marker does not match previous newline style"),
                        else => return l.bad("end-of-copy marker is not alone on its line"),
                    };
                    if (i > 0) return l.bad("end-of-copy marker is not alone on its line");
                    l.ended = true;
                    return null;
                },
                else => {},
            }
        }
        if (!l.in.done) return l.wait(i);
        l.ended = true;
        if (z.len == 0) return null;
        return l.take(z, z.len);
    }

    fn wait(l: *Lines, at: usize) Error {
        // (Even at 0 the line is counted once.)
        if (at == 0) l.number -= 1;
        l.scan = at;
        return error.NeedMore;
    }

    fn take(l: *Lines, line: []const u8, n: usize) []const u8 {
        l.in.pos += n;
        l.scan = 0;
        l.quoted = false;
        l.escaped = false;
        return line;
    }

    fn bad(l: *Lines, comptime message: []const u8) Error {
        l.problem = .{ .message = message };
        return error.BadData;
    }

    /// A line end of another kind than the lines before had.
    fn stray(l: *Lines, comptime cr: bool) Error {
        const what = if (cr) "carriage return" else "newline";
        l.problem = if (l.csv) .{
            .message = "unquoted " ++ what ++ " found in data",
            .hint = "Use quoted CSV field to represent " ++ what ++ ".",
        } else .{
            .message = "literal " ++ what ++ " found in data",
            .hint = "Use \"" ++ (if (cr) "\\r" else "\\n") ++ "\" to represent " ++ what ++ ".",
        };
        return error.BadData;
    }
};

/// The fields of a line, null for NULL; error.Unterminated: a CSV quoted
/// field without its end. Slices of `line` or of `a`.
pub fn fields(a: Allocator, c: *const Copy, line: []const u8, out: *std.ArrayList(?[]const u8)) error{ OutOfMemory, Unterminated }!void {
    if (c.format == .csv) return csvFields(a, c, line, out);
    var at: usize = 0;
    while (true) {
        var i = at;
        var plain = true;
        while (i < line.len and line[i] != c.delimiter) : (i += 1) if (line[i] == '\\') {
            plain = false;
            if (i + 1 < line.len) i += 1;
        };
        const raw = line[at..i];
        // NULL is told from the text as written.
        try out.append(a, if (std.mem.eql(u8, raw, c.null_text)) null else if (plain) raw else try unescape(a, raw));
        if (i >= line.len) return;
        at = i + 1;
    }
}

fn unescape(a: Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    var o: std.ArrayList(u8) = try .initCapacity(a, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        i += 1;
        if (ch != '\\' or i == raw.len) {
            o.appendAssumeCapacity(ch);
            continue;
        }
        const e = raw[i];
        i += 1;
        o.appendAssumeCapacity(switch (e) {
            'b' => 8,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 11,
            '0'...'7' => octal: {
                var v: u32 = e - '0';
                for (0..2) |_| {
                    if (i == raw.len or raw[i] < '0' or raw[i] > '7') break;
                    v = v * 8 + (raw[i] - '0');
                    i += 1;
                }
                break :octal @truncate(v);
            },
            'x' => hex: {
                var v: u8 = 0;
                var n: usize = 0;
                while (n < 2 and i < raw.len) : (n += 1) {
                    v = v *% 16 +% (std.fmt.charToDigit(raw[i], 16) catch break);
                    i += 1;
                }
                break :hex if (n == 0) 'x' else v;
            },
            else => e,
        });
    }
    return o.items;
}

fn csvFields(a: Allocator, c: *const Copy, line: []const u8, out: *std.ArrayList(?[]const u8)) error{ OutOfMemory, Unterminated }!void {
    var at: usize = 0;
    while (true) {
        const end = std.mem.indexOfAnyPos(u8, line, at, &.{ c.delimiter, c.quote }) orelse line.len;
        if (end == line.len or line[end] == c.delimiter) {
            const raw = line[at..end];
            try out.append(a, if (std.mem.eql(u8, raw, c.null_text)) null else raw);
            if (end == line.len) return;
            at = end + 1;
            continue;
        }
        var o: std.ArrayList(u8) = .empty;
        var i = at;
        var in_quote = false;
        while (i < line.len) : (i += 1) {
            const ch = line[i];
            if (in_quote) {
                if (ch == c.escape and i + 1 < line.len and (line[i + 1] == c.escape or line[i + 1] == c.quote)) {
                    i += 1;
                    try o.append(a, line[i]);
                } else if (ch == c.quote) {
                    in_quote = false;
                } else try o.append(a, ch);
            } else if (ch == c.delimiter) {
                break;
            } else if (ch == c.quote) {
                in_quote = true;
            } else try o.append(a, ch);
        }
        if (in_quote) return error.Unterminated;
        // A quoted field is no NULL.
        try out.append(a, o.items);
        if (i >= line.len) return;
        at = i + 1;
    }
}

/// Write a value (null: NULL) as a field: `force` quotes it (CSV), `only`
/// says it is its line's one field.
pub fn writeField(gpa: Allocator, o: *std.ArrayList(u8), c: *const Copy, value: ?[]const u8, force: bool, only: bool) error{OutOfMemory}!void {
    const z = value orelse return o.appendSlice(gpa, c.null_text);
    if (c.format == .csv) {
        const quote = force or std.mem.eql(u8, z, c.null_text) or
            std.mem.indexOfAny(u8, z, &.{ c.delimiter, c.quote, '\n', '\r' }) != null or
            // `\.` alone on a line ended the data for older readers.
            (only and std.mem.eql(u8, z, "\\."));
        if (!quote) return o.appendSlice(gpa, z);
        try o.append(gpa, c.quote);
        for (z) |ch| {
            if (ch == c.quote or ch == c.escape) try o.append(gpa, c.escape);
            try o.append(gpa, ch);
        }
        return o.append(gpa, c.quote);
    }
    for (z) |ch| {
        const e: u8 = switch (ch) {
            8 => 'b',
            12 => 'f',
            '\n' => 'n',
            '\r' => 'r',
            '\t' => 't',
            11 => 'v',
            '\\' => '\\',
            else => if (ch == c.delimiter) ch else {
                try o.append(gpa, ch);
                continue;
            },
        };
        try o.appendSlice(gpa, &.{ '\\', e });
    }
}

pub const signature = "PGCOPY\n\xff\r\n\x00";

/// The rows of the binary format.
pub const Tuples = struct {
    in: Input,
    /// The number of the row read last, from 1.
    number: u64 = 0,
    started: bool = false,
    ended: bool = false,
    problem: Problem = undefined,

    pub const Error = Lines.Error || error{OutOfMemory};

    /// The fields of the next row, `n` as they should be; null after the
    /// last. Slices valid until the next Input.add().
    pub fn next(t: *Tuples, a: Allocator, n: usize) Error!?[]const ?[]const u8 {
        const z = t.in.unread();
        var r: usize = 0;
        if (!t.started) {
            if (z.len < signature.len + 8) {
                if (!t.in.done) return error.NeedMore;
                return t.bad("COPY file signature not recognized");
            }
            if (!std.mem.eql(u8, z[0..signature.len], signature)) return t.bad("COPY file signature not recognized");
            const flags = std.mem.readInt(u32, z[signature.len..][0..4], .big);
            if (flags & (1 << 16) != 0) return t.bad("invalid COPY file header (WITH OIDS)");
            if (flags >> 16 != 0) return t.bad("unrecognized critical flags in COPY file header");
            const ext = std.mem.readInt(i32, z[signature.len + 4 ..][0..4], .big);
            if (ext < 0) return t.bad("invalid COPY file header (missing length)");
            r = signature.len + 8 + @as(usize, @intCast(ext));
            if (z.len < r) return if (t.in.done) t.bad("invalid COPY file header (wrong length)") else error.NeedMore;
            t.started = true;
            t.in.pos += r;
            return t.next(a, n);
        }
        if (t.ended) {
            if (z.len > 0) return t.bad("received copy data after EOF marker");
            return if (t.in.done) null else error.NeedMore;
        }
        // The end without its marker ends it too.
        if (z.len == 0 and t.in.done) return null;
        const count = try t.int(i16, z, &r);
        if (count == -1) {
            t.ended = true;
            t.in.pos += r;
            return t.next(a, n);
        }
        if (count != n) {
            t.number += 1;
            t.problem = .{ .message = try std.fmt.allocPrint(a, "row field count is {d}, expected {d}", .{ count, n }) };
            return error.BadData;
        }
        const out = try a.alloc(?[]const u8, n);
        for (out) |*f| {
            const len = try t.int(i32, z, &r);
            if (len == -1) {
                f.* = null;
                continue;
            }
            if (len < 0) return t.bad("invalid field size");
            const l: usize = @intCast(len);
            if (z.len - r < l) return if (t.in.done) t.bad("unexpected EOF in COPY data") else error.NeedMore;
            f.* = z[r .. r + l];
            r += l;
        }
        t.number += 1;
        t.in.pos += r;
        return out;
    }

    fn int(t: *Tuples, comptime T: type, z: []const u8, r: *usize) Error!T {
        const n = @sizeOf(T);
        if (z.len - r.* < n) return if (t.in.done) t.bad("unexpected EOF in COPY data") else error.NeedMore;
        defer r.* += n;
        return std.mem.readInt(T, z[r.*..][0..n], .big);
    }

    fn bad(t: *Tuples, comptime message: []const u8) Error {
        t.problem = .{ .message = message };
        return error.BadData;
    }
};

// ================================================================== tests

const testing = std.testing;

/// Read `data` cut in messages of `n` bytes: each line as `number:` and
/// its fields between `|`, or the problem.
fn expectLines(c: Copy, data: []const u8, want: []const u8) !void {
    for ([_]usize{ 1, 2, 3, data.len + 1 }) |n| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var l: Lines = .init(testing.allocator, &c);
        defer l.in.deinit();
        var out: std.ArrayList(u8) = .empty;
        var sent: usize = 0;
        while (true) {
            const line = l.next() catch |err| switch (err) {
                error.NeedMore => {
                    const k = @min(n, data.len - sent);
                    if (k == 0) l.in.done = true else try l.in.add(data[sent..][0..k]);
                    sent += k;
                    continue;
                },
                error.BadData => {
                    try out.print(a, "{d}! {s}\n", .{ l.number, l.problem.message });
                    break;
                },
            } orelse break;
            var f: std.ArrayList(?[]const u8) = .empty;
            fields(a, &c, line, &f) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.Unterminated => {
                    try out.print(a, "{d}! unterminated\n", .{l.number});
                    break;
                },
            };
            try out.print(a, "{d}:", .{l.number});
            for (f.items) |x| try out.print(a, "{s}|", .{x orelse "<null>"});
            try out.append(a, '\n');
        }
        try testing.expectEqualStrings(want, out.items);
    }
}

test "COPY: text lines" {
    const text: Copy = .{ .from = true };
    try expectLines(text, "1\ta\n2\t\\N\n\\.\nrest", "1:1|a|\n2:2|<null>|\n");
    try expectLines(text, "1\ta", "1:1|a|\n");
    try expectLines(text, "", "");
    try expectLines(text, "\n\n", "1:|\n2:|\n");
    // Escapes, a line end after a backslash, `\N` within a text.
    try expectLines(text, "\\x41\\101\\tb\\q\\\\\tx\\\ny\ta\\N\n", "1:AA\tbq\\|x\ny|aN|\n");
    try expectLines(text, "1\r\n2\r\n", "1:1|\n2:2|\n");
    try expectLines(text, "1\r2\r", "1:1|\n2:2|\n");
    try expectLines(text, "1\n2\r\n", "1:1|\n2! literal carriage return found in data\n");
    try expectLines(text, "1\r\n2\n", "1:1|\n2! literal newline found in data\n");
    try expectLines(text, "1\\.\n", "1! end-of-copy marker is not alone on its line\n");
    try expectLines(text, "1\n\\.x\n", "1:1|\n2! end-of-copy marker is not alone on its line\n");
}

test "COPY: CSV lines" {
    const csv: Copy = .{ .from = true, .format = .csv, .delimiter = ',', .null_text = "" };
    try expectLines(csv, "1,\"q \"\"z\"\", 1\",\"\"\n2,,x\"y\"z\n", "1:1|q \"z\", 1||\n2:2|<null>|xyz|\n");
    try expectLines(csv, "1,\"a\nb\"\n2,\"c\nd\"\n\\.\n", "1:1|a\nb|\n3:2|c\nd|\n4:\\.|\n");
    try expectLines(csv, "1,\"abc\n", "1! unterminated\n");
    try expectLines(.{ .from = true, .format = .csv, .delimiter = ';', .quote = '\'', .escape = '\\', .null_text = "nil" }, "'it\\'s';'a\\\\';nil;'nil'\n", "1:it's|a\\|<null>|nil|\n");
}

test "COPY: fields written" {
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(testing.allocator);
    const text: Copy = .{ .from = false, .delimiter = '|' };
    const csv: Copy = .{ .from = false, .format = .csv, .delimiter = ',', .null_text = "" };
    try writeField(testing.allocator, &o, &text, "a\tb\\|\n", false, true);
    try writeField(testing.allocator, &o, &text, null, false, true);
    try testing.expectEqualStrings("a\\tb\\\\\\|\\n\\N", o.items);
    o.clearRetainingCapacity();
    for ([_]?[]const u8{ "a", null, "", "x\"y", "\\.", "1,2" }) |v| {
        try writeField(testing.allocator, &o, &csv, v, false, true);
        try o.append(testing.allocator, ' ');
    }
    try testing.expectEqualStrings("a  \"\" \"x\"\"y\" \"\\.\" \"1,2\" ", o.items);
}

test "COPY: binary rows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = signature ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x02\x00\x00\x00\x01x\xff\xff\xff\xff" ++ "\xff\xff";
    var t: Tuples = .{ .in = .{ .gpa = testing.allocator } };
    defer t.in.deinit();
    var sent: usize = 0;
    var rows: usize = 0;
    while (true) {
        const r = t.next(a, 2) catch |err| switch (err) {
            error.NeedMore => {
                if (sent == data.len) t.in.done = true else try t.in.add(data[sent..][0..1]);
                sent = @min(sent + 1, data.len);
                continue;
            },
            else => return err,
        } orelse break;
        rows += 1;
        try testing.expectEqualStrings("x", r[0].?);
        try testing.expectEqual(@as(?[]const u8, null), r[1]);
    }
    try testing.expectEqual(@as(usize, 1), rows);
    var u: Tuples = .{ .in = .{ .gpa = testing.allocator, .done = true } };
    try testing.expectError(error.BadData, u.next(a, 2));
}

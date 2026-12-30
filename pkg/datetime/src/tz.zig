//! Time zones as PostgreSQL reads them (its pgtz.c and localtime.c): a
//! zone of the IANA database from its TZif file or from the table in
//! tzdata.zig, or a POSIX zone string (`EST5EDT`, `<+09>-9`,
//! `CET-1CEST,M3.5.0,M10.5.0/3`); the offset at a time in UTC, and the
//! time in UTC of a local time: one in a gap of a change is read with
//! the offset before it, one that comes twice with the offset after it,
//! as DetermineTimeZoneOffset() reads them.
//!
//! Times are seconds since 1970-01-01 00:00 UTC, offsets seconds east of
//! UTC. Nothing here opens a file: the caller gives the bytes.

const std = @import("std");
const calendar = @import("calendar.zig");

const secs_per_day = 86400;

/// What the clocks show between two changes.
pub const Type = struct {
    /// Seconds east of UTC.
    off: i32,
    dst: bool = false,
    /// The abbreviation (KST, -03).
    abbr: []const u8,
};

pub const Zone = struct {
    /// The name as SHOW TimeZone shows it.
    name: []const u8,
    /// The changes, in order, and the type each begins.
    at: []const i64 = &.{},
    index: []const u8 = &.{},
    /// At least one; the first is the one before every change.
    types: []const Type,
    /// The types after the last change (all of them of a POSIX string).
    rule: ?Rule = null,
    arena: std.heap.ArenaAllocator.State = .{},

    pub fn destroy(z: *Zone, gpa: std.mem.Allocator) void {
        var arena = z.arena.promote(gpa);
        arena.deinit();
    }

    /// What the clocks show at `t`.
    pub fn typeAt(z: *const Zone, t: i64) *const Type {
        if (z.at.len == 0) return if (z.rule) |*r| r.around(t).before else &z.types[0];
        if (t < z.at[0]) return &z.types[0];
        const last = z.at.len - 1;
        if (t >= z.at[last]) return if (z.rule) |*r| r.around(t).before else &z.types[z.index[last]];
        return &z.types[z.index[z.next(t) - 1]];
    }

    /// The first change after `t` (there is one).
    fn next(z: *const Zone, t: i64) usize {
        var lo: usize = 0;
        var hi: usize = z.at.len - 1;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (t < z.at[mid]) hi = mid else lo = mid + 1;
        }
        return lo;
    }

    /// The first change after a time, and the types on its sides; with
    /// none, `at` is null and `before` the type from then on
    /// (pg_next_dst_boundary()).
    const Change = struct { before: *const Type, at: ?i64 = null, after: *const Type };

    fn change(z: *const Zone, t: i64) Change {
        const n = z.at.len;
        if (n > 0 and t < z.at[n - 1]) {
            const i = z.next(t);
            return .{ .before = if (i == 0) &z.types[0] else &z.types[z.index[i - 1]], .at = z.at[i], .after = &z.types[z.index[i]] };
        }
        if (z.rule) |*r| return r.around(t);
        const x = if (n == 0) &z.types[0] else &z.types[z.index[n - 1]];
        return .{ .before = x, .after = x };
    }

    /// What the clocks show when they show `local` (seconds as if it
    /// were UTC): DetermineTimeZoneOffsetInternal().
    pub fn typeOfLocal(z: *const Zone, local: i64) *const Type {
        const c = z.change(local - secs_per_day);
        const at = c.at orelse return c.before;
        const before = local - c.before.off;
        const after = local - c.after.off;
        if (before < at and after < at) return c.before;
        if (before > at and after >= at) return c.after;
        // In a gap: as before it; twice: as after it.
        return if (before > after) c.before else c.after;
    }

    /// The type abbreviated `abbr` (any case) nearest `t`: the one in
    /// force then, else the last before, else the first after
    /// (pg_interpret_timezone_abbrev()); null if the zone never used it.
    pub fn abbreviation(z: *const Zone, abbr: []const u8, t: i64) ?*const Type {
        // The POSIX part: its two types, the one in force first.
        const from: usize = if (z.at.len == 0 or t < z.at[0]) 0 else if (t >= z.at[z.at.len - 1]) z.at.len else z.next(t);
        if (from == z.at.len) if (z.rule) |*r| {
            const c = r.around(t);
            for ([_]*const Type{ c.before, c.after }) |x| if (std.ascii.eqlIgnoreCase(x.abbr, abbr)) return x;
        };
        var i = from;
        while (i > 0) {
            i -= 1;
            const x = &z.types[z.index[i]];
            if (std.ascii.eqlIgnoreCase(x.abbr, abbr)) return x;
        }
        if (std.ascii.eqlIgnoreCase(z.types[0].abbr, abbr)) return &z.types[0];
        for (z.index[from..]) |k| if (std.ascii.eqlIgnoreCase(z.types[k].abbr, abbr)) return &z.types[k];
        if (z.rule) |*r| for ([_]*const Type{ &r.std, &r.dst }) |x| if (std.ascii.eqlIgnoreCase(x.abbr, abbr)) return x;
        return null;
    }

    /// Whether the zone has one offset at all times.
    pub fn fixed(z: *const Zone) bool {
        return z.at.len == 0 and z.rule == null;
    }
};

// ================================================================ POSIX

/// The yearly changes of a POSIX string with daylight saving time.
pub const Rule = struct {
    std: Type,
    dst: Type,
    start: Day,
    end: Day,

    /// The day and local time of a change.
    const Day = struct {
        kind: enum { julian, day, week },
        /// Of the year (julian: 1 to 365, February 29 never counted; day:
        /// 0 to 365) or of the week (0 Sunday).
        day: i64,
        week: i64 = 0,
        mon: u32 = 0,
        time: i64 = 2 * 3600,

        /// Its time in UTC in `year`, where the clocks are `off` east
        /// before it.
        fn at(d: Day, year: i64, off: i64) i64 {
            const jan1 = calendar.daysFromCivil(year, 1, 1);
            const days = switch (d.kind) {
                .julian => jan1 + d.day - 1 + @intFromBool(d.day >= 60 and calendar.daysInMonth(year, 2) == 29),
                .day => jan1 + d.day,
                .week => blk: {
                    const first = calendar.daysFromCivil(year, d.mon, 1);
                    // 1970-01-01 was a Thursday.
                    const dow = @mod(first + 4, 7);
                    var n = @mod(d.day - dow, 7) + (d.week - 1) * 7;
                    if (n >= calendar.daysInMonth(year, d.mon)) n -= 7;
                    break :blk first + n;
                },
            };
            return days * secs_per_day + d.time - off;
        }
    };

    /// The type in force at `t` (`before`) and the next change.
    fn around(r: *const Rule, t: i64) Zone.Change {
        const year, _, _ = calendar.civilFromDays(@divFloor(t, secs_per_day));
        var before: ?*const Type = null;
        var last: i64 = 0;
        var y = year - 1;
        while (y <= year + 2) : (y += 1) {
            const s = r.start.at(y, r.std.off);
            const e = r.end.at(y, r.dst.off);
            const secs = (calendar.daysFromCivil(y + 1, 1, 1) - calendar.daysFromCivil(y, 1, 1)) * secs_per_day;
            // Daylight saving time the whole year.
            if (e >= s and e - s >= secs + r.std.off - r.dst.off) continue;
            const pair: [2]struct { i64, *const Type } = if (e < s) .{ .{ e, &r.std }, .{ s, &r.dst } } else .{ .{ s, &r.dst }, .{ e, &r.std } };
            for (pair) |c| {
                if (c[0] <= t or before == null) {
                    if (before == null and c[0] > t) return .{ .before = if (c[1] == &r.std) &r.dst else &r.std, .at = c[0], .after = c[1] };
                    before = c[1];
                    last = c[0];
                } else return .{ .before = before.?, .at = c[0], .after = c[1] };
            }
        }
        const x = before orelse &r.dst;
        return .{ .before = x, .after = x };
    }
};

const Scanner = struct {
    z: []const u8,
    i: usize = 0,

    fn peek(s: *const Scanner) u8 {
        return if (s.i < s.z.len) s.z[s.i] else 0;
    }

    fn eat(s: *Scanner, c: u8) bool {
        if (s.i >= s.z.len or s.z[s.i] != c) return false;
        s.i += 1;
        return true;
    }

    /// getzname(), getqzname().
    fn name(s: *Scanner) ?[]const u8 {
        if (s.eat('<')) {
            const start = s.i;
            while (s.i < s.z.len and s.z[s.i] != '>') s.i += 1;
            const x = s.z[start..s.i];
            return if (s.eat('>')) x else null;
        }
        const start = s.i;
        while (s.i < s.z.len) : (s.i += 1) switch (s.z[s.i]) {
            '0'...'9', ',', '-', '+' => break,
            else => {},
        };
        return s.z[start..s.i];
    }

    fn num(s: *Scanner, min: i64, max: i64) ?i64 {
        if (!std.ascii.isDigit(s.peek())) return null;
        var v: i64 = 0;
        while (std.ascii.isDigit(s.peek())) : (s.i += 1) {
            v = v * 10 + (s.z[s.i] - '0');
            if (v > max) return null;
        }
        return if (v < min) null else v;
    }

    /// getoffset(): [+-]hh[:mm[:ss]], up to a week.
    fn offset(s: *Scanner) ?i64 {
        const neg = s.eat('-');
        if (!neg) _ = s.eat('+');
        var v = (s.num(0, 24 * 7 - 1) orelse return null) * 3600;
        if (s.eat(':')) {
            v += (s.num(0, 59) orelse return null) * 60;
            if (s.eat(':')) v += s.num(0, 60) orelse return null;
        }
        return if (neg) -v else v;
    }

    fn day(s: *Scanner) ?Rule.Day {
        var d: Rule.Day = if (s.eat('J'))
            .{ .kind = .julian, .day = s.num(1, 365) orelse return null }
        else if (s.eat('M')) blk: {
            const mon = s.num(1, 12) orelse return null;
            if (!s.eat('.')) return null;
            const week = s.num(1, 5) orelse return null;
            if (!s.eat('.')) return null;
            break :blk .{ .kind = .week, .mon = @intCast(mon), .week = week, .day = s.num(0, 6) orelse return null };
        } else .{ .kind = .day, .day = s.num(0, 365) orelse return null };
        if (s.eat('/')) d.time = s.offset() orelse return null;
        return d;
    }
};

/// The zone of POSIX string `z` (tzparse()), its name `z`; null if it is
/// none. An empty abbreviation is one, as in PostgreSQL ('5' is five
/// hours west), a string without an offset is not.
pub fn posix(gpa: std.mem.Allocator, z: []const u8) error{OutOfMemory}!?*Zone {
    if (z.len > 255) return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const zone = try a.create(Zone);
    const name = try a.dupe(u8, z);
    const t = parsePosix(name) orelse {
        arena.deinit();
        return null;
    };
    const types = try a.alloc(Type, 1);
    types[0] = t.std;
    zone.* = .{ .name = name, .types = types, .rule = t.rule };
    zone.arena = arena.state;
    return zone;
}

fn parsePosix(z: []const u8) ?struct { std: Type, rule: ?Rule } {
    var s: Scanner = .{ .z = z };
    const name = s.name() orelse return null;
    if (s.i >= z.len) return null;
    const west = s.offset() orelse return null;
    const st: Type = .{ .off = @intCast(-west), .abbr = name };
    if (s.i >= z.len) return .{ .std = st, .rule = null };
    const dname = s.name() orelse return null;
    if (dname.len == 0) return null;
    var dt: Type = .{ .off = st.off + 3600, .dst = true, .abbr = dname };
    if (s.i < z.len and s.peek() != ',' and s.peek() != ';') dt.off = @intCast(-(s.offset() orelse return null));
    // The rule of the United States without one.
    if (s.i >= z.len) s = .{ .z = ",M3.2.0,M11.1.0" };
    if (!s.eat(',') and !s.eat(';')) return null;
    const start = s.day() orelse return null;
    if (!s.eat(',')) return null;
    const end = s.day() orelse return null;
    if (s.i < s.z.len) return null;
    return .{ .std = st, .rule = .{ .std = st, .dst = dt, .start = start, .end = end } };
}

/// The zone called `<+09>-09` that SET TIME ZONE 9 makes
/// (pg_tzset_offset()): `off` seconds east of UTC; null for a week or
/// more.
pub fn ofOffset(gpa: std.mem.Allocator, off: i64) error{OutOfMemory}!?*Zone {
    if (@abs(off) >= 7 * secs_per_day) return null;
    const x: u64 = @abs(off);
    var text: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    w.print("{d:0>2}", .{x / 3600}) catch unreachable;
    if (x % 3600 != 0) {
        w.print(":{d:0>2}", .{x / 60 % 60}) catch unreachable;
        if (x % 60 != 0) w.print(":{d:0>2}", .{x % 60}) catch unreachable;
    }
    var buf: [48]u8 = undefined;
    const z = std.fmt.bufPrint(&buf, "<{c}{s}>{c}{s}", .{
        @as(u8, if (off < 0) '-' else '+'), w.buffered(), @as(u8, if (off < 0) '+' else '-'), w.buffered(),
    }) catch unreachable;
    return posix(gpa, z);
}

// ================================================================= TZif

/// The zone in `bytes`, a TZif file (RFC 8536), called `name`; null for
/// other bytes, and for a zone that counts leap seconds (PostgreSQL
/// refuses those).
pub fn parse(gpa: std.mem.Allocator, name: []const u8, bytes: []const u8) error{OutOfMemory}!?*Zone {
    var h = Header.read(bytes) orelse return null;
    var b = bytes;
    var wide = false;
    if (h.version >= '2') {
        b = b[@min(b.len, Header.len + h.size(4))..];
        h = Header.read(b) orelse return null;
        wide = true;
    }
    const w: usize = if (wide) 8 else 4;
    b = b[Header.len..];
    if (h.leap != 0 or b.len < h.size(w) or h.types == 0 or h.types > 256) return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const zone = try a.create(Zone);
    const at = try a.alloc(i64, h.times);
    for (at, 0..) |*t, i| {
        t.* = if (wide) std.mem.readInt(i64, b[i * 8 ..][0..8], .big) else std.mem.readInt(i32, b[i * 4 ..][0..4], .big);
        if (i > 0 and t.* <= at[i - 1]) return bad(&arena);
    }
    b = b[h.times * w ..];
    const index = try a.dupe(u8, b[0..h.times]);
    for (index) |k| if (k >= h.types) return bad(&arena);
    b = b[h.times..];
    const chars = try a.dupe(u8, b[h.types * 6 ..][0..h.chars]);
    const types = try a.alloc(Type, h.types);
    for (types, 0..) |*t, i| {
        const x = b[i * 6 ..][0..6];
        const off = std.mem.readInt(i32, x[0..4], .big);
        if (x[5] >= chars.len or @abs(@as(i64, off)) >= 7 * secs_per_day) return bad(&arena);
        t.* = .{ .off = off, .dst = x[4] != 0, .abbr = std.mem.sliceTo(chars[x[5]..], 0) };
    }
    zone.* = .{ .name = try a.dupe(u8, name), .at = at, .index = index, .types = types };
    // The footer: "\nEST5EDT,M3.2.0,M11.1.0\n".
    if (wide) {
        b = b[h.types * 6 + h.chars + h.isstd + h.isut ..];
        if (b.len > 2 and b[0] == '\n') {
            const foot = try a.dupe(u8, std.mem.sliceTo(b[1..], '\n'));
            if (parsePosix(foot)) |p| zone.rule = p.rule;
        }
    }
    zone.arena = arena.state;
    return zone;
}

fn bad(arena: *std.heap.ArenaAllocator) ?*Zone {
    arena.deinit();
    return null;
}

const Header = struct {
    version: u8,
    isut: usize,
    isstd: usize,
    leap: usize,
    times: usize,
    types: usize,
    chars: usize,

    const len = 44;

    fn read(b: []const u8) ?Header {
        if (b.len < len or !std.mem.eql(u8, b[0..4], "TZif")) return null;
        var n: [6]usize = undefined;
        for (&n, 0..) |*x, i| {
            x.* = std.mem.readInt(u32, b[20 + i * 4 ..][0..4], .big);
            // (No file is near this: sums below do not overflow.)
            if (x.* > 1 << 20) return null;
        }
        return .{ .version = b[4], .isut = n[0], .isstd = n[1], .leap = n[2], .times = n[3], .types = n[4], .chars = n[5] };
    }

    /// The bytes of the data block, its times of `w` bytes.
    fn size(h: Header, w: usize) usize {
        return h.times * (w + 1) + h.types * 6 + h.chars + h.leap * (w + 4) + h.isstd + h.isut;
    }
};

// ================================================================ tests

const t_ = std.testing;

fn sec(y: i64, m: u32, d: u32, h: i64, mi: i64) i64 {
    return calendar.daysFromCivil(y, m, d) * secs_per_day + h * 3600 + mi * 60;
}

test "tz: POSIX strings" {
    const z = (try posix(t_.allocator, "EST5EDT")).?;
    defer z.destroy(t_.allocator);
    try t_.expectEqual(-5 * 3600, z.typeAt(sec(2024, 1, 1, 0, 0)).off);
    try t_.expectEqual(-4 * 3600, z.typeAt(sec(2024, 7, 1, 0, 0)).off);
    // The change: 07:00 UTC of 2024-03-10.
    try t_.expectEqualStrings("EST", z.typeAt(sec(2024, 3, 10, 6, 59)).abbr);
    try t_.expectEqualStrings("EDT", z.typeAt(sec(2024, 3, 10, 7, 0)).abbr);
    // A gap and a repeated hour.
    try t_.expectEqual(-5 * 3600, z.typeOfLocal(sec(2024, 3, 10, 2, 30)).off);
    try t_.expectEqual(-5 * 3600, z.typeOfLocal(sec(2024, 11, 3, 1, 30)).off);
    try t_.expectEqual(-4 * 3600, z.typeOfLocal(sec(2024, 11, 3, 0, 59)).off);
    const south = (try posix(t_.allocator, "AAA3BBB,59/0,300/-1")).?;
    defer south.destroy(t_.allocator);
    try t_.expectEqual(-2 * 3600, south.typeAt(sec(2024, 2, 29, 3, 0)).off);
    const nine = (try ofOffset(t_.allocator, 9 * 3600)).?;
    defer nine.destroy(t_.allocator);
    try t_.expectEqualStrings("<+09>-09", nine.name);
    try t_.expectEqual(9 * 3600, nine.types[0].off);
    const half = (try ofOffset(t_.allocator, -(8 * 3600 + 1800))).?;
    defer half.destroy(t_.allocator);
    try t_.expectEqualStrings("<-08:30>+08:30", half.name);
    try t_.expectEqual(null, try ofOffset(t_.allocator, 168 * 3600));
    for ([_][]const u8{ "", "PST", "UTC", "168", "A5B,1", "<x5", "EST5EDT,M13.1.0,M1.1.0", "EST5EDT,M3.2.0" }) |x| {
        try t_.expectEqual(null, try posix(t_.allocator, x));
    }
}

test "tz: bytes that are no zone" {
    var b: [80]u8 = @splat(0xff);
    try t_.expectEqual(null, try parse(t_.allocator, "X", &b));
    @memcpy(b[0..5], "TZif2");
    try t_.expectEqual(null, try parse(t_.allocator, "X", &b));
    @memset(b[5..], 0);
    try t_.expectEqual(null, try parse(t_.allocator, "X", &b));
}

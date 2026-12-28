//! PostgreSQL's network addresses: inet and cidr (an IPv4 or IPv6
//! address with a netmask length), macaddr and macaddr8 (6 and 8 bytes).
//! Their text as inet_in(), cidr_in(), macaddr_in() read it and
//! inet_out(), cidr_out(), macaddr_out() write it, their order and
//! arithmetic, their binary form (inet_send() ...).

const std = @import("std");
const Order = std.math.Order;

pub const Addr = struct {
    v6: bool,
    /// Big-endian, IPv4 in the first 4 bytes.
    bytes: [16]u8 = @splat(0),
    /// The netmask length.
    bits: u8,

    /// The number of bits of an address of its family.
    pub fn width(a: Addr) u8 {
        return if (a.v6) 128 else 32;
    }

    /// Its bytes, as many as its family has.
    pub fn slice(a: *const Addr) []const u8 {
        return a.bytes[0 .. a.width() / 8];
    }

    /// As one integer, IPv4 in the low 32 bits.
    pub fn int(a: Addr) u128 {
        const v = std.mem.readInt(u128, &a.bytes, .big);
        return if (a.v6) v else v >> 96;
    }

    /// The address `v` of `a`'s family and netmask length.
    pub fn with(a: Addr, v: u128) Addr {
        var r: Addr = .{ .v6 = a.v6, .bits = a.bits };
        std.mem.writeInt(u128, &r.bytes, if (a.v6) v else v << 96, .big);
        return r;
    }

    /// The bits of its family right of the length `bits`.
    fn hostBits(a: Addr, bits: u8) u128 {
        const n = a.width() - bits;
        return if (n == 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(n)) - 1;
    }

    pub fn hostMask(a: Addr) Addr {
        var r = a.with(a.hostBits(a.bits));
        r.bits = a.width();
        return r;
    }

    pub fn netMask(a: Addr) Addr {
        var r = a.with(a.hostBits(0) & ~a.hostBits(a.bits));
        r.bits = a.width();
        return r;
    }

    /// The bits right of the length 0: a cidr.
    pub fn network(a: Addr) Addr {
        return a.with(a.int() & ~a.hostBits(a.bits));
    }

    /// The bits right of the length 1.
    pub fn broadcast(a: Addr) Addr {
        return a.with(a.int() | a.hostBits(a.bits));
    }

    /// Its complement, of the same length.
    pub fn not(a: Addr) Addr {
        return a.with(a.int() ^ a.hostBits(0));
    }

    /// `a` + `n`; null past the addresses of its family.
    pub fn add(a: Addr, n: i64) ?Addr {
        const v = a.int();
        const r = if (n >= 0)
            std.math.add(u128, v, @intCast(n)) catch return null
        else
            std.math.sub(u128, v, @abs(n)) catch return null;
        return if (r > a.hostBits(0)) null else a.with(r);
    }

    /// `a` - `b` (of one family); null if it is no bigint.
    pub fn sub(a: Addr, b: Addr) ?i64 {
        const x = a.int();
        const y = b.int();
        if (x >= y) return std.math.cast(i64, x - y);
        const d = y - x;
        return if (d > 1 << 63) null else @intCast(-@as(i129, d));
    }

    /// Whether the first `n` bits are those of `b` (of one family).
    fn agree(a: Addr, b: Addr, n: u8) bool {
        return a.commonBits(b, n) == n;
    }

    /// How many bits, up to `n`, `a` and `b` (of one family) have in
    /// common from the left.
    pub fn commonBits(a: Addr, b: Addr, n: u8) u8 {
        const x = std.mem.readInt(u128, &a.bytes, .big) ^ std.mem.readInt(u128, &b.bytes, .big);
        return @min(@clz(x), n);
    }

    /// `a` << `b` (`equal`: <<=): the network of `b` has `a`'s in it.
    pub fn within(a: Addr, b: Addr, equal: bool) bool {
        if (a.v6 != b.v6 or a.bits < b.bits or (!equal and a.bits == b.bits)) return false;
        return a.agree(b, b.bits);
    }

    /// `a` && `b`: one of the networks has the other in it.
    pub fn overlaps(a: Addr, b: Addr) bool {
        return a.v6 == b.v6 and a.agree(b, @min(a.bits, b.bits));
    }

    /// PostgreSQL's order: IPv4 before IPv6, then the bits both networks
    /// have, then the length, then the whole address.
    pub fn order(a: Addr, b: Addr) Order {
        if (a.v6 != b.v6) return if (a.v6) .gt else .lt;
        const n = @min(a.bits, b.bits);
        const o = std.math.order(a.int() & ~a.hostBits(n), b.int() & ~b.hostBits(n));
        if (o != .eq) return o;
        return switch (std.math.order(a.bits, b.bits)) {
            .eq => std.math.order(a.int(), b.int()),
            else => |x| x,
        };
    }
};

/// The most bytes format() writes.
pub const max_len = 64;

pub const Kind = enum { inet, cidr };

/// The address `s` is as `kind` reads it, null if none: an inet with any
/// bits; a cidr whose length is told by its class if it says none
/// (inet_net_pton_ipv4(), inet_cidr_pton_ipv4(), inet_cidr_pton_ipv6()).
/// A cidr with bits right of its length is one the caller refuses
/// (isNetwork()).
pub fn parse(s: []const u8, kind: Kind) ?Addr {
    if (std.mem.indexOfScalar(u8, s, ':') != null) return parse6(s);
    return if (kind == .inet) parse4(s) else parseCidr4(s);
}

/// Whether `a` has no bits right of its length, as a cidr must.
pub fn isNetwork(a: Addr) bool {
    return a.int() & a.hostBits(a.bits) == 0;
}

/// A text read a byte at a time, 0 at its end (and for a NUL in it,
/// which no address has).
const Reader = struct {
    s: []const u8,
    i: usize = 0,

    fn peek(r: *const Reader) u8 {
        return if (r.i < r.s.len) r.s[r.i] else 0;
    }

    fn next(r: *Reader) u8 {
        const c = r.peek();
        r.i += 1;
        return c;
    }

    /// The decimal number that starts with digit `first`, up to `max`,
    /// and the character after it.
    fn number(r: *Reader, first: u8, max: u32) ?struct { u32, u8 } {
        var n: u32 = first - '0';
        while (true) {
            const c = r.next();
            if (!std.ascii.isDigit(c)) return .{ n, c };
            n = n * 10 + (c - '0');
            if (n > max) return null;
        }
    }

    /// An IPv4 length after its '/', which `c` is: -1 if `c` is the end,
    /// null for anything else.
    fn length4(r: *Reader, c: u8) ?i32 {
        if (c == 0) return -1;
        if (c != '/' or !std.ascii.isDigit(r.peek())) return null;
        const n, const end = r.number(r.next(), 32) orelse return null;
        return if (end == 0) @intCast(n) else null;
    }
};

/// The octets given, then the length: 10.1/16 is 10.1.0.0/16, and only
/// four octets need none.
fn parse4(s: []const u8) ?Addr {
    var r: Reader = .{ .s = s };
    var a: Addr = .{ .v6 = false, .bits = 32 };
    var n: usize = 0;
    var c = r.next();
    while (std.ascii.isDigit(c)) {
        const v, c = r.number(c, 255) orelse return null;
        if (n == 4) return null;
        a.bytes[n] = @intCast(v);
        n += 1;
        if (c != '.') break;
        c = r.next();
    }
    if (n == 0) return null;
    const bits = r.length4(c) orelse return null;
    if (bits < 0) return if (n == 4) a else null;
    if (@divTrunc(bits, 8) > n) return null;
    a.bits = @intCast(bits);
    return a;
}

/// Octets, or 0x and hexadecimal digits; without a length that of the
/// address's class, or of the octets given if they are more.
fn parseCidr4(s: []const u8) ?Addr {
    var r: Reader = .{ .s = s };
    var a: Addr = .{ .v6 = false, .bits = 32 };
    var n: usize = 0;
    var c = r.next();
    if (c == '0' and (r.peek() == 'x' or r.peek() == 'X') and r.i + 1 < s.len and std.ascii.isHex(s[r.i + 1])) {
        _ = r.next();
        var k: usize = 0;
        while (true) : (k += 1) {
            c = r.next();
            const v = std.fmt.charToDigit(c, 16) catch break;
            if (k == 8) return null;
            a.bytes[k / 2] |= if (k % 2 == 0) v << 4 else v;
        }
        n = (k + 1) / 2;
    } else {
        if (!std.ascii.isDigit(c)) return null;
        while (true) {
            const v, c = r.number(c, 255) orelse return null;
            if (n == 4) return null;
            a.bytes[n] = @intCast(v);
            n += 1;
            if (c != '.') break;
            c = r.next();
            if (!std.ascii.isDigit(c)) return null;
        }
    }
    const bits = r.length4(c) orelse return null;
    if (bits >= 0) {
        a.bits = @intCast(bits);
        return a;
    }
    const first = a.bytes[0];
    const class: usize = if (first >= 240) 32 else if (first >= 224) 8 else if (first >= 192) 24 else if (first >= 128) 16 else 8;
    a.bits = @intCast(@max(class, 8 * n));
    // Class D.
    if (a.bits == 8 and first == 224) a.bits = 4;
    return a;
}

fn parse6(s: []const u8) ?Addr {
    var a: Addr = .{ .v6 = true, .bits = 128 };
    // The bytes before :: (gap) and all of them.
    var gap: ?usize = null;
    var n: usize = 0;
    var i: usize = 0;
    if (s[0] == ':') {
        if (s.len < 2 or s[1] != ':') return null;
        i = 1;
    }
    var digits: usize = 0;
    var v: u16 = 0;
    var start = i;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        if (std.fmt.charToDigit(c, 16)) |d| {
            digits += 1;
            if (digits > 4) return null;
            v = v << 4 | d;
            continue;
        } else |_| {}
        switch (c) {
            ':' => {
                start = i;
                if (digits == 0) {
                    if (gap != null) return null;
                    gap = n;
                    continue;
                }
                if (i == s.len or n + 2 > 16) return null;
                std.mem.writeInt(u16, a.bytes[n..][0..2], v, .big);
                n += 2;
                digits = 0;
                v = 0;
            },
            '.' => {
                // An IPv4 tail, from the start of this group.
                if (n + 4 > 16) return null;
                a.bits = tail4(s[start..], a.bytes[n..][0..4]) orelse return null;
                n += 4;
                digits = 0;
                break;
            },
            '/' => {
                a.bits = length6(s[i..]) orelse return null;
                break;
            },
            else => return null,
        }
    }
    if (digits > 0) {
        if (n + 2 > 16) return null;
        std.mem.writeInt(u16, a.bytes[n..][0..2], v, .big);
        n += 2;
    }
    if (gap) |g| {
        if (n == 16) return null;
        const tail = n - g;
        std.mem.copyBackwards(u8, a.bytes[16 - tail ..], a.bytes[g..n]);
        @memset(a.bytes[g .. 16 - tail], 0);
    } else if (n != 16) return null;
    return a;
}

/// The dotted IPv4 address (and the length) an IPv6 address ends with:
/// the length, 128 if there is none.
fn tail4(s: []const u8, out: *[4]u8) ?u8 {
    const slash = std.mem.indexOfScalar(u8, s, '/');
    var it = std.mem.splitScalar(u8, s[0 .. slash orelse s.len], '.');
    var n: usize = 0;
    while (it.next()) |z| : (n += 1) {
        if (n == 4) return null;
        // (An empty octet before the slash is 0, as getv4() reads it.)
        out[n] = if (z.len == 0 and (it.peek() != null or slash != null)) 0 else @intCast(plainNumber(z, 255) orelse return null);
    }
    // Fewer octets are zeros on the right, which leave the address short.
    if (n < 1) return null;
    for (out[n..]) |*b| b.* = 0;
    return if (slash) |k| length6(s[k + 1 ..]) else 128;
}

fn length6(s: []const u8) ?u8 {
    return @intCast(plainNumber(s, 128) orelse return null);
}

/// A decimal number without leading zeros, up to `max`.
fn plainNumber(s: []const u8, max: u32) ?u32 {
    if (s.len == 0 or s.len > 3 or (s.len > 1 and s[0] == '0')) return null;
    var n: u32 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return if (n <= max) n else null;
}

/// The text of `a`: inet_out()'s, without the length of a single
/// address; with `kind` cidr cidr_out()'s, always with it (as an inet
/// cast to text too).
pub fn format(buf: *[max_len]u8, a: Addr, kind: Kind) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeHost(&w, a) catch unreachable;
    if (kind == .cidr or a.bits != a.width()) w.print("/{d}", .{a.bits}) catch unreachable;
    return w.buffered();
}

fn writeHost(w: *std.Io.Writer, a: Addr) !void {
    if (!a.v6) return w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] });
    var g: [8]u16 = undefined;
    for (&g, 0..) |*x, i| x.* = std.mem.readInt(u16, a.bytes[2 * i ..][0..2], .big);
    // The longest run of two or more zero groups (the first of equals).
    var best: usize = 0;
    var best_len: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (g[i] != 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < 8 and g[j] == 0) j += 1;
        if (j - i > best_len) {
            best = i;
            best_len = j - i;
        }
        i = j;
    }
    if (best_len < 2) best_len = 0;
    // ::ffff:a.b.c.d and ::a.b.c.d keep the IPv4 tail.
    const v4_tail = best == 0 and (best_len == 6 or (best_len == 5 and g[5] == 0xffff));
    const end: usize = if (v4_tail) 6 else 8;
    i = 0;
    while (i < end) {
        if (best_len > 0 and i == best) {
            try w.writeAll("::");
            i += best_len;
            continue;
        }
        try w.print("{x}", .{g[i]});
        i += 1;
        if (i < end and !(best_len > 0 and i == best)) try w.writeByte(':');
    }
    if (v4_tail) {
        if (best_len == 5) try w.writeByte(':');
        try w.print("{d}.{d}.{d}.{d}", .{ a.bytes[12], a.bytes[13], a.bytes[14], a.bytes[15] });
    }
}

/// abbrev(cidr): only the octets or groups the length covers (10.1/16,
/// inet_cidr_ntop()).
pub fn abbrev(buf: *[max_len]u8, a: Addr) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    (if (a.v6) abbrev6(&w, a.network()) else abbrev4(&w, a.network())) catch unreachable;
    w.print("/{d}", .{a.bits}) catch unreachable;
    return w.buffered();
}

fn abbrev4(w: *std.Io.Writer, a: Addr) !void {
    if (a.bits == 0) return w.writeByte('0');
    for (a.bytes[0 .. (a.bits + 7) / 8], 0..) |b, i| {
        if (i > 0) try w.writeByte('.');
        try w.print("{d}", .{b});
    }
}

fn abbrev6(w: *std.Io.Writer, a: Addr) !void {
    if (a.bits == 0) return w.writeAll("::");
    const s = &a.bytes;
    const words: usize = @max(2, (@as(usize, a.bits) + 15) / 16);
    // The longest run of zero groups, counted as inet_cidr_ntop_ipv6()
    // counts: a run no longer than one before it goes on in the next.
    var zero: usize = 0;
    var zeros: usize = 0;
    var start: usize = 0;
    var run: usize = 0;
    for (0..words) |i| {
        if (s[2 * i] == 0 and s[2 * i + 1] == 0) {
            if (run == 0) start = i;
            run += 1;
        } else if (run > zeros) {
            zero = start;
            zeros = run;
            run = 0;
        }
    }
    if (run > zeros) {
        zero = start;
        zeros = run;
    }
    const v4 = zeros != words and zero == 0 and (zeros == 6 or (zeros == 5 and s[10] == 0xff and s[11] == 0xff) or (zeros == 7 and s[14] != 0 and s[15] != 1));
    for (0..words) |p| {
        if (zeros > 0 and p >= zero and p < zero + zeros) {
            if (p == zero) try w.writeByte(':');
            if (p == words - 1) try w.writeByte(':');
        } else if (v4 and p > 5) {
            try w.print("{c}{d}", .{ @as(u8, if (p == 6) ':' else '.'), s[2 * p] });
            // The last octet only if the length covers it.
            if (p != 7 or a.bits > 120) try w.print(".{d}", .{s[2 * p + 1]});
        } else {
            if (p > 0) try w.writeByte(':');
            try w.print("{x}", .{std.mem.readInt(u16, s[2 * p ..][0..2], .big)});
        }
    }
}

// =============================================================== binary

/// inet_send(), cidr_send(): the family (2, 3), the length, whether a
/// cidr, the number of bytes, the bytes.
pub fn toBinary(buf: *[20]u8, a: Addr, kind: Kind) []const u8 {
    const b = a.slice();
    buf[0..4].* = .{ if (a.v6) 3 else 2, a.bits, @intFromBool(kind == .cidr), @intCast(b.len) };
    @memcpy(buf[4..][0..b.len], b);
    return buf[0 .. 4 + b.len];
}

/// inet_recv(), cidr_recv(): null for what they refuse (a cidr with bits
/// right of its length too).
pub fn fromBinary(b: []const u8, kind: Kind) ?Addr {
    if (b.len < 4 or (b[0] != 2 and b[0] != 3)) return null;
    var a: Addr = .{ .v6 = b[0] == 3, .bits = b[1] };
    const n = a.width() / 8;
    if (a.bits > a.width() or b[3] != n or b.len != 4 + @as(usize, n)) return null;
    @memcpy(a.bytes[0..n], b[4..]);
    return if (kind == .cidr and !isNetwork(a)) null else a;
}

// =================================================================== mac

pub const MacError = error{ Syntax, Octet };

/// The bytes of a macaddr (`n` 6) or macaddr8 (8), which also reads six,
/// ff:fe put in the middle.
pub fn parseMac(s: []const u8, comptime n: usize) MacError![n]u8 {
    return if (n == 6) parseMac6(s) else parseMac8(s);
}

/// macaddr_in(): six numbers with : or - between them, or groups of
/// digits (080020:01005e, 0800-2001-005e, 0800.2001.005e, 08002001005e).
fn parseMac6(s_in: []const u8) MacError![6]u8 {
    const s = std.mem.trim(u8, s_in, &std.ascii.whitespace);
    var out: [6]u8 = undefined;
    for ([_]u8{ ':', '-' }) |sep| {
        if (std.mem.countScalar(u8, s, sep) != 5) continue;
        var it = std.mem.splitScalar(u8, s, sep);
        var bad = false;
        for (&out) |*b| {
            // (sscanf()'s %x: spaces, a sign, 0x.)
            var z = std.mem.trimStart(u8, it.next().?, &std.ascii.whitespace);
            var neg = false;
            if (z.len > 0 and (z[0] == '+' or z[0] == '-')) {
                neg = z[0] == '-';
                z = z[1..];
            }
            if (z.len > 2 and z[0] == '0' and (z[1] == 'x' or z[1] == 'X')) z = z[2..];
            if (z.len == 0) return error.Syntax;
            var v: u64 = 0;
            for (z) |c| v = v *| 16 +| (std.fmt.charToDigit(c, 16) catch return error.Syntax);
            if (v > 255 or (neg and v != 0)) bad = true;
            b.* = @truncate(v);
        }
        return if (bad) error.Octet else out;
    }
    const forms = [_]struct { u8, []const usize }{
        .{ ':', &.{ 6, 6 } }, .{ '-', &.{ 6, 6 } }, .{ '.', &.{ 4, 4, 4 } }, .{ '-', &.{ 4, 4, 4 } }, .{ 0, &.{12} },
    };
    for (forms) |f| {
        var hex: [12]u8 = undefined;
        var at: usize = 0;
        var n: usize = 0;
        for (f[1], 0..) |len, i| {
            if (i > 0) {
                if (at >= s.len or s[at] != f[0]) break;
                at += 1;
            }
            if (at + len > s.len) break;
            @memcpy(hex[n..][0..len], s[at..][0..len]);
            at += len;
            n += len;
        } else if (at == s.len) {
            _ = std.fmt.hexToBytes(&out, &hex) catch continue;
            return out;
        }
    }
    return error.Syntax;
}

/// macaddr8_in(): six or eight pairs of digits, between them one kind of
/// separator (: - .) or none.
fn parseMac8(s_in: []const u8) MacError![8]u8 {
    const s = std.mem.trim(u8, s_in, &std.ascii.whitespace);
    var out: [8]u8 = undefined;
    var n: usize = 0;
    var sep: u8 = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (n == 8 or i + 2 > s.len) return error.Syntax;
        const hi = std.fmt.charToDigit(s[i], 16) catch return error.Syntax;
        const lo = std.fmt.charToDigit(s[i + 1], 16) catch return error.Syntax;
        out[n] = hi << 4 | lo;
        n += 1;
        i += 2;
        if (i < s.len and (s[i] == ':' or s[i] == '-' or s[i] == '.')) {
            if (sep == 0) sep = s[i] else if (sep != s[i]) return error.Syntax;
            i += 1;
        }
    }
    if (n == 6) {
        return .{ out[0], out[1], out[2], 0xff, 0xfe, out[3], out[4], out[5] };
    }
    return if (n == 8) out else error.Syntax;
}

/// macaddr_out(), macaddr8_out(): pairs of digits with : between them.
pub fn formatMac(buf: *[max_len]u8, b: []const u8) []const u8 {
    for (b, 0..) |x, i| {
        if (i > 0) buf[3 * i - 1] = ':';
        buf[3 * i ..][0..2].* = std.fmt.hex(x);
    }
    return buf[0 .. 3 * b.len - 1];
}

// ================================================================= tests

const testing = std.testing;

fn expectText(want: ?[]const u8, s: []const u8, kind: Kind) !void {
    var buf: [max_len]u8 = undefined;
    const a = parse(s, kind) orelse return testing.expectEqual(@as(?[]const u8, null), want);
    if (want == null) std.debug.print("{s} is read\n", .{s});
    try testing.expectEqualStrings(want orelse return error.TestUnexpectedResult, format(&buf, a, kind));
}

test "inet: input and output" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "127.0.0.1", "127.0.0.1" },
        .{ "10.1.2.3/8", "10.1.2.3/8" },
        .{ "192.168.0.1/32", "192.168.0.1" },
        .{ "192.168/16", "192.168.0.0/16" },
        .{ "1.2.3.4.", "1.2.3.4" },
        .{ "010.1.2.3/08", "10.1.2.3/8" },
        .{ "::1", "::1" },
        .{ "2001:DB8:0:0:0:0:0:1", "2001:db8::1" },
        .{ "2001:db8::/32", "2001:db8::/32" },
        .{ "::ffff:1.2.3.4", "::ffff:1.2.3.4" },
        .{ "::ffff:1.2.3.4/96", "::ffff:1.2.3.4/96" },
        .{ "::FFFF:102:304", "::ffff:1.2.3.4" },
        .{ "1:0:0:2:0:0:0:3", "1:0:0:2::3" },
        .{ "::", "::" },
        .{ "fe80::1:2", "fe80::1:2" },
        .{ "2001:0db8::1", "2001:db8::1" },
        .{ "1::", "1::" },
        .{ "::1.2.3.4", "::1.2.3.4" },
        .{ "1:2:3:4:5:6:7:8/128", "1:2:3:4:5:6:7:8" },
        .{ "1.2.3", null },
        .{ "192.168/24", null },
        .{ "1.2.3.256", null },
        .{ "1.2.3.4.5", null },
        .{ "1::2::3", null },
        .{ "1.2.3.4/33", null },
        .{ "1.2.3.4/", null },
        .{ " 1.2.3.4", null },
        .{ "1.2.3.4 ", null },
        .{ "::1/129", null },
        .{ "::1/08", null },
        .{ "1:2", null },
        .{ ":1", null },
        .{ "12345::", null },
        .{ "", null },
        .{ "abc", null },
        .{ "1:2:3:4:5:6:7:8:9", null },
        .{ "1:2:3:4:5:6:7:8::", null },
    };
    for (cases) |c| try expectText(c[1], c[0], .inet);
}

test "cidr: input and abbreviated output" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "10", "10.0.0.0/8" },
        .{ "192.168.1", "192.168.1.0/24" },
        .{ "172.16", "172.16.0.0/16" },
        .{ "224", "224.0.0.0/4" },
        .{ "225", "225.0.0.0/8" },
        .{ "250", "250.0.0.0/32" },
        .{ "0x0a01", "10.1.0.0/16" },
        .{ "0xa", "160.0.0.0/16" },
        .{ "10.1.2.3", "10.1.2.3/32" },
        .{ "10/16", "10.0.0.0/16" },
        .{ "::1", "::1/128" },
        .{ "10.", null },
        .{ "x", null },
    };
    for (cases) |c| try expectText(c[1], c[0], .cidr);
    try testing.expect(isNetwork(parse("10.0.0.0/8", .cidr).?));
    try testing.expect(!isNetwork(parse("10.0.0.1/8", .cidr).?));
    const short = [_][2][]const u8{
        .{ "10.1.0.0/16", "10.1/16" }, .{ "0.0.0.0/0", "0/0" },
        .{ "10.0.0.0/7", "10/7" },     .{ "192.168.1.128/25", "192.168.1.128/25" },
        .{ "::/0", "::/0" },           .{ "2001:db8::/32", "2001:db8/32" },
        .{ "::1/128", "::1/128" },     .{ "::ffff:1.2.3.4/128", "::ffff:1.2.3.4/128" },
    };
    for (short) |c| {
        var buf: [max_len]u8 = undefined;
        try testing.expectEqualStrings(c[1], abbrev(&buf, parse(c[0], .cidr).?));
    }
}

test "order, containment and arithmetic" {
    const in_order = [_][]const u8{ "0.0.0.0/0", "9.1.2.3/8", "10.0.0.0/8", "10.1.2.3/8", "10.0.0.0/32", "10.1.2.3/16", "10.1.2.3/24", "10.1.2.3", "11.1.2.3/8", "192.168.1.0/24", "192.168.1.226/24", "192.168.1.0/25", "192.168.1.226", "::/0", "::4.3.2.1/24", "10:23::f1/64", "10:23::ffff" };
    for (in_order, 0..) |x, i| for (in_order, 0..) |y, j| {
        try testing.expectEqual(std.math.order(i, j), parse(x, .inet).?.order(parse(y, .inet).?));
    };
    const a = parse("192.168.1.5/24", .inet).?;
    const n = parse("192.168.1.0/24", .inet).?;
    try testing.expect(a.within(n, true) and !a.within(n, false));
    try testing.expect(a.overlaps(parse("192.168.0.0/16", .inet).?) and !a.overlaps(parse("::/0", .inet).?));
    try testing.expectEqual(@as(?i64, 5), a.sub(n));
    try testing.expectEqual(@as(?i64, -5), n.sub(a));
    try testing.expectEqual(@as(?Addr, null), parse("255.255.255.255", .inet).?.add(1));
    try testing.expectEqual(@as(?i64, std.math.minInt(i64)), parse("::", .inet).?.sub(parse("::8000:0:0:0", .inet).?));
    try testing.expectEqual(@as(?i64, null), parse("::8000:0:0:0", .inet).?.sub(parse("::", .inet).?));
    var buf: [max_len]u8 = undefined;
    try testing.expectEqualStrings("192.168.0.255/24", format(&buf, n.add(-1).?, .inet));
    try testing.expectEqualStrings("192.168.1.255/24", format(&buf, a.broadcast(), .inet));
    try testing.expectEqualStrings("0.0.0.255", format(&buf, a.hostMask(), .inet));
    try testing.expectEqualStrings("255.255.255.0", format(&buf, a.netMask(), .inet));
    try testing.expectEqualStrings("192.168.1.0/24", format(&buf, a.network(), .cidr));
}

test "binary" {
    var buf: [20]u8 = undefined;
    for ([_][]const u8{ "10.1.2.3/8", "::1", "2001:db8::/32", "0.0.0.0/0" }) |z| {
        const a = parse(z, .inet).?;
        try testing.expectEqual(a, fromBinary(toBinary(&buf, a, .inet), .inet).?);
    }
    try testing.expectEqualSlices(u8, &.{ 2, 8, 0, 4, 10, 1, 2, 3 }, toBinary(&buf, parse("10.1.2.3/8", .inet).?, .inet));
    for ([_][]const u8{ "", &.{ 2, 8, 0, 4, 10, 1, 2 }, &.{ 4, 8, 0, 4, 10, 1, 2, 3 }, &.{ 2, 33, 0, 4, 10, 1, 2, 3 }, &.{ 2, 8, 0, 16, 10, 1, 2, 3 } }) |b| {
        try testing.expectEqual(@as(?Addr, null), fromBinary(b, .inet));
    }
    try testing.expectEqual(@as(?Addr, null), fromBinary(&.{ 2, 8, 1, 4, 10, 1, 2, 3 }, .cidr));
}

test "mac addresses" {
    const forms = [_][]const u8{ "08:00:2b:01:02:03", "08-00-2B-01-02-03", "08002b:010203", "08002b-010203", "0800.2b01.0203", "0800-2b01-0203", "08002b010203", " 8:0:2b:1:2:3 " };
    var buf: [max_len]u8 = undefined;
    for (forms) |z| try testing.expectEqualStrings("08:00:2b:01:02:03", formatMac(&buf, &try parseMac(z, 6)));
    for (forms[0..7]) |z| try testing.expectEqualStrings("08:00:2b:ff:fe:01:02:03", formatMac(&buf, &try parseMac(z, 8)));
    try testing.expectError(error.Octet, parseMac("08:00:2b:01:02:100", 6));
    for ([_][]const u8{ "", "0800:2b01:0203", "not even close", "08:00:2b:01:02", "08002b01020g" }) |z| try testing.expectError(error.Syntax, parseMac(z, 6));
    try testing.expectEqualStrings("08:00:2b:01:02:03:04:05", formatMac(&buf, &try parseMac("08002b01:02030405", 8)));
    for ([_][]const u8{ "", "08:00-2b:01:02:03:04:05", "123    08:00:2b:01:02:03:04:05", "08:00:2b:01:02:03:04", "08:00:2b:01:02:03:04:05:06" }) |z| try testing.expectError(error.Syntax, parseMac(z, 8));
}

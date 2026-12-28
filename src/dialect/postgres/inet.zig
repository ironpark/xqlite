//! PostgreSQL's inet and cidr: an IPv4 or IPv6 address with a netmask
//! length, stored as its text (types.zig: TEXT), written as
//! PostgreSQL's inet_out() and cidr_out() write it (pkg/pgtext/src/net.zig):
//!
//!   inet  '192.168.1.5'  '192.168.1.5/24'  '::1'  '2001:db8::/32'
//!   cidr  '192.168.1.0/24' (always with the length; no bits right of it)
//!
//! and macaddr and macaddr8 (macaddr.zig).
//!
//! Equal values of a type are the same text, so = and the indexes of the
//! columns need nothing else. The order (family, network, length,
//! address) is a collation, xq_pg_inet, that netops.zig puts on what
//! compares or sorts them; the columns have none, so that a table of an
//! older version needs no change and sqlite3 reads it. It takes an
//! inet's text and a cidr's (a.b.c.d/32) as the same address.
//!
//! Engine functions (in the schema: casts, DEFAULTs, operators):
//!   xq_pg_inet_in(x), xq_pg_cidr_in(x)  the casts, an error on bad
//!       input, and what a string or parameter stored into a column goes
//!       through
//!   xq_pg_inet(x), xq_pg_cidr(x)    the casts in the schemas of older
//!       versions, which read less and take spaces around the text
//!   xq_pg_inet_to_cidr(i)   i::cidr, the bits right of the length 0
//!   xq_pg_inet_text(i)      i::text, always with the length
//!   xq_pg_cidr_key(x)       an inet (its input) as a cidr of the same
//!                           address is stored: what a cidr is compared with
//!   xq_pg_inet_greatest(...), _least(...)
//!   xq_pg_inet_and() ...    the operators (operators.zig)
//! Functions: abbrev(), broadcast(), family(), host(), hostmask(),
//! inet_merge(), inet_same_family(), masklen(), netmask(), network(),
//! set_masklen(); abbrev() and set_masklen() of a cidr are engine
//! functions of their own (netops.zig).

const std = @import("std");
const dfunc = @import("../func.zig");
const api = @import("../../vdbe/api.zig");
const int = @import("../../sql/sqlite_int.zig");
const net = @import("pgtext").net;

const Context = dfunc.Context;
const Mem = dfunc.Mem;
const Addr = net.Addr;
const Kind = net.Kind;
const Order = std.math.Order;
const det: dfunc.Options = .{ .deterministic = true };

/// The order of inet and cidr values.
pub const collation = "xq_pg_inet";

pub const inet_in = dfunc.scalar("xq_pg_inet_in", 1, det, dfunc.bind(castFunc, .{Kind.inet}));
pub const cidr_in = dfunc.scalar("xq_pg_cidr_in", 1, det, dfunc.bind(castFunc, .{Kind.cidr}));
pub const to_cidr = dfunc.typed("xq_pg_inet_to_cidr", det, Conv, toCidr);
pub const to_text = dfunc.typed("xq_pg_inet_text", det, Conv, toText);
pub const cidr_key = dfunc.typed("xq_pg_cidr_key", det, Conv, toText);
pub const greatest = dfunc.scalar("xq_pg_inet_greatest", -1, det, dfunc.bind(extremeFunc, .{Order.gt}));
pub const least = dfunc.scalar("xq_pg_inet_least", -1, det, dfunc.bind(extremeFunc, .{Order.lt}));
pub const cidr_abbrev = dfunc.typed("xq_pg_cidr_abbrev", det, Conv, cidrAbbrev);
pub const cidr_set_masklen = dfunc.typed("xq_pg_cidr_set_masklen", det, Conv, cidrSetMasklen);

pub const engine_functions = [_]int.FuncDef{
    dfunc.scalar("xq_pg_inet", 1, det, dfunc.bind(oldCastFunc, .{Kind.inet})),
    dfunc.scalar("xq_pg_cidr", 1, det, dfunc.bind(oldCastFunc, .{Kind.cidr})),
    inet_in,
    cidr_in,
    to_cidr,
    to_text,
    cidr_key,
    greatest,
    least,
    cidr_abbrev,
    cidr_set_masklen,
    dfunc.typed("xq_pg_inet_not", det, Conv, struct {
        fn f(ctx: *Context, a: Addr) void {
            result(ctx, a.not(), .inet);
        }
    }.f),
    dfunc.typed("xq_pg_inet_and", det, Conv, bitwise(.@"and")),
    dfunc.typed("xq_pg_inet_or", det, Conv, bitwise(.@"or")),
    dfunc.typed("xq_pg_inet_pl", det, Conv, plus),
    dfunc.typed("xq_pg_int8_pl_inet", det, Conv, struct {
        fn f(ctx: *Context, n: i64, a: Addr) void {
            plus(ctx, a, n);
        }
    }.f),
    dfunc.typed("xq_pg_inet_mi_int8", det, Conv, struct {
        fn f(ctx: *Context, a: Addr, n: i64) void {
            // (- the least bigint is itself, as in PostgreSQL.)
            result(ctx, a.add(-%n) orelse return outOfRange(ctx), .inet);
        }
    }.f),
    dfunc.typed("xq_pg_inet_mi", det, Conv, minus),
    dfunc.typed("xq_pg_inet_sub", det, Conv, relation(.sub)),
    dfunc.typed("xq_pg_inet_subeq", det, Conv, relation(.subeq)),
    dfunc.typed("xq_pg_inet_sup", det, Conv, relation(.sup)),
    dfunc.typed("xq_pg_inet_supeq", det, Conv, relation(.supeq)),
    dfunc.typed("xq_pg_inet_overlap", det, Conv, relation(.overlap)),
};

pub const functions = [_]int.FuncDef{
    dfunc.typed("host", det, Conv, struct {
        fn f(ctx: *Context, a_arg: Addr) void {
            var a = a_arg;
            a.bits = a.width();
            result(ctx, a, .inet);
        }
    }.f),
    dfunc.typed("masklen", det, Conv, struct {
        fn f(ctx: *Context, a: Addr) void {
            api.resultInt64(ctx, a.bits);
        }
    }.f),
    dfunc.typed("family", det, Conv, struct {
        fn f(ctx: *Context, a: Addr) void {
            api.resultInt64(ctx, if (a.v6) 6 else 4);
        }
    }.f),
    dfunc.typed("abbrev", det, Conv, struct {
        fn f(ctx: *Context, a: Addr) void {
            result(ctx, a, .inet);
        }
    }.f),
    dfunc.typed("broadcast", det, Conv, struct {
        fn f(ctx: *Context, a: Addr) void {
            result(ctx, a.broadcast(), .inet);
        }
    }.f),
    dfunc.typed("hostmask", det, Conv, struct {
        fn f(ctx: *Context, a: Addr) void {
            result(ctx, a.hostMask(), .inet);
        }
    }.f),
    dfunc.typed("netmask", det, Conv, struct {
        fn f(ctx: *Context, a: Addr) void {
            result(ctx, a.netMask(), .inet);
        }
    }.f),
    dfunc.typed("network", det, Conv, toCidr),
    dfunc.typed("set_masklen", det, Conv, struct {
        fn f(ctx: *Context, a: Addr, n: i64) void {
            result(ctx, withLength(ctx, a, n) orelse return, .inet);
        }
    }.f),
    dfunc.typed("inet_same_family", det, Conv, struct {
        fn f(ctx: *Context, a: Addr, b: Addr) void {
            api.resultInt64(ctx, @intFromBool(a.v6 == b.v6));
        }
    }.f),
    dfunc.typed("inet_merge", det, Conv, struct {
        fn f(ctx: *Context, a: Addr, b: Addr) void {
            if (a.v6 != b.v6) return api.resultErrorState(ctx, .of("22023"), "cannot merge addresses from different families");
            var r = a;
            r.bits = a.commonBits(b, @min(a.bits, b.bits));
            result(ctx, r.network(), .cidr);
        }
    }.f),
};

/// The arguments (dfunc.typed()): NULL makes the result NULL.
const Conv = struct {
    pub fn arg(comptime T: type, ctx: *Context, m: *Mem) ?T {
        if (dfunc.isNull(m)) {
            api.resultNull(ctx);
            return null;
        }
        if (T == i64) return api.valueInt64(m);
        const s = dfunc.text(ctx, m) orelse return null;
        return net.parse(s, .inet) orelse {
            syntaxError(ctx, "inet", s);
            return null;
        };
    }
};

fn result(ctx: *Context, a: Addr, kind: Kind) void {
    var buf: [net.max_len]u8 = undefined;
    api.resultText(ctx, net.format(&buf, a, kind), .transient);
}

fn castFunc(ctx: *Context, argv: []*Mem, kind: Kind) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    const s = dfunc.text(ctx, argv[0]) orelse return;
    store(ctx, s, net.parse(s, kind), kind, host_bits);
}

/// xq_pg_inet(), xq_pg_cidr(): what indexes of older databases were made
/// by. Spaces around the text, four octets, a length with zeros before
/// it.
fn oldCastFunc(ctx: *Context, argv: []*Mem, kind: Kind) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    const s = dfunc.text(ctx, argv[0]) orelse return;
    store(ctx, s, oldParse(std.mem.trim(u8, s, " \t\n\r")), kind, null);
}

fn oldParse(s: []const u8) ?Addr {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse s.len;
    const host = s[0..slash];
    if (std.mem.indexOfScalar(u8, host, ':') == null) {
        var it = std.mem.splitScalar(u8, host, '.');
        var n: usize = 0;
        while (it.next()) |z| : (n += 1) if (z.len == 0 or z.len > 3) return null;
        if (n != 4) return null;
    }
    var a = net.parse(host, .inet) orelse return null;
    if (slash < s.len) a.bits = std.fmt.parseInt(u8, s[slash + 1 ..], 10) catch return null;
    return if (a.bits > a.width()) null else a;
}

fn store(ctx: *Context, s: []const u8, a_arg: ?Addr, kind: Kind, detail: ?[]const u8) void {
    const a = a_arg orelse return syntaxError(ctx, @tagName(kind), s);
    if (kind == .cidr and !net.isNetwork(a)) {
        var msg: [160]u8 = undefined;
        return api.resultErrorFields(ctx, .of("22P02"), .{
            .message = std.fmt.bufPrint(&msg, "invalid cidr value: \"{s}\"", .{s[0..@min(s.len, 100)]}) catch unreachable,
            .detail = detail,
        });
    }
    result(ctx, a, kind);
}

/// The DETAIL of a cidr with host bits.
pub const host_bits = "Value has bits set to right of mask.";

/// Error 22P02 of input `s` (its first 100 bytes).
pub fn syntaxError(ctx: *Context, t: []const u8, s: []const u8) void {
    var msg: [160]u8 = undefined;
    api.resultErrorState(ctx, .of("22P02"), std.fmt.bufPrint(&msg, "invalid input syntax for type {s}: \"{s}\"", .{ t, s[0..@min(s.len, 100)] }) catch unreachable);
}

fn outOfRange(ctx: *Context) void {
    api.resultErrorState(ctx, .of("22003"), "result is out of range");
}

fn toCidr(ctx: *Context, a: Addr) void {
    result(ctx, a.network(), .cidr);
}

fn toText(ctx: *Context, a: Addr) void {
    result(ctx, a, .cidr);
}

fn cidrAbbrev(ctx: *Context, a: Addr) void {
    var buf: [net.max_len]u8 = undefined;
    api.resultText(ctx, net.abbrev(&buf, a), .transient);
}

fn cidrSetMasklen(ctx: *Context, a: Addr, n: i64) void {
    toCidr(ctx, withLength(ctx, a, n) orelse return);
}

/// `a` of length `n`, -1 its family's; an error of another.
fn withLength(ctx: *Context, a: Addr, n: i64) ?Addr {
    var r = a;
    r.bits = if (n == -1) a.width() else if (n >= 0 and n <= a.width()) @intCast(n) else {
        var msg: [64]u8 = undefined;
        api.resultErrorState(ctx, .of("22023"), std.fmt.bufPrint(&msg, "invalid mask length: {d}", .{n}) catch unreachable);
        return null;
    };
    return r;
}

fn bitwise(comptime op: enum { @"and", @"or" }) fn (*Context, Addr, Addr) void {
    return struct {
        fn f(ctx: *Context, a: Addr, b: Addr) void {
            if (a.v6 != b.v6) return api.resultErrorState(ctx, .of("22023"), if (op == .@"and") "cannot AND inet values of different sizes" else "cannot OR inet values of different sizes");
            var r = a.with(if (op == .@"and") a.int() & b.int() else a.int() | b.int());
            r.bits = @max(a.bits, b.bits);
            result(ctx, r, .inet);
        }
    }.f;
}

fn plus(ctx: *Context, a: Addr, n: i64) void {
    result(ctx, a.add(n) orelse return outOfRange(ctx), .inet);
}

fn minus(ctx: *Context, a: Addr, b: Addr) void {
    if (a.v6 != b.v6) return api.resultErrorState(ctx, .of("22023"), "cannot subtract inet values of different sizes");
    api.resultInt64(ctx, a.sub(b) orelse return outOfRange(ctx));
}

fn relation(comptime op: enum { sub, subeq, sup, supeq, overlap }) fn (*Context, Addr, Addr) void {
    return struct {
        fn f(ctx: *Context, a: Addr, b: Addr) void {
            api.resultInt64(ctx, @intFromBool(switch (op) {
                .sub => a.within(b, false),
                .subeq => a.within(b, true),
                .sup => b.within(a, false),
                .supeq => b.within(a, true),
                .overlap => a.overlaps(b),
            }));
        }
    }.f;
}

/// The collation: texts of addresses in PostgreSQL's order; what is none
/// after them all.
pub fn collate(_: ?*anyopaque, x: []const u8, y: []const u8) Order {
    const a = net.parse(x, .inet) orelse return if (net.parse(y, .inet) == null) std.mem.order(u8, x, y) else .gt;
    return a.order(net.parse(y, .inet) orelse return .lt);
}

fn extremeFunc(ctx: *Context, argv: []*Mem, want: Order) void {
    var best: ?*Mem = null;
    for (argv) |m| {
        if (dfunc.isNull(m)) continue;
        if (best) |b| if (collate(null, dfunc.text(ctx, m) orelse return, dfunc.text(ctx, b) orelse return) != want) continue;
        best = m;
    }
    if (best) |b| api.resultValue(ctx, b) else api.resultNull(ctx);
}

test "xq_pg_inet_in's reading and the older one" {
    var buf: [net.max_len]u8 = undefined;
    for ([_][2][]const u8{ .{ "1.2.3.4/08", "1.2.3.4/8" }, .{ "::1/064", "::1/64" }, .{ "1.2.3.4", "1.2.3.4" } }) |c| {
        try std.testing.expectEqualStrings(c[1], net.format(&buf, oldParse(c[0]).?, .inet));
    }
    for ([_][]const u8{ "192.168/16", "1.2.3.4.", "0001.2.3.4", "1.2.3.4/33", "" }) |z| try std.testing.expect(oldParse(z) == null);
}

test "the order of addresses" {
    const list = [_][]const u8{ "9.0.0.1", "10.0.0.0/8", "10.0.0.1/32", "10.0.0.2", "::1", "abc", "abd" };
    for (list, 0..) |x, i| for (list, 0..) |y, j| try std.testing.expectEqual(std.math.order(i, j), collate(null, x, y));
    try std.testing.expectEqual(Order.eq, collate(null, "10.0.0.1/32", "10.0.0.1"));
}

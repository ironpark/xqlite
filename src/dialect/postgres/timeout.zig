//! statement_timeout and lock_timeout of the PostgreSQL dialect.
//!
//! lock_timeout is the wait for the database's write lock (main.waitBusy():
//! a statement in a transaction, one of its own, a COMMIT): it takes the
//! place of the connection's busy timeout, which holds while it is 0.
//!
//! statement_timeout is the time a statement runs, the wait for its lock
//! included: stepOnce() gives the outermost statement a deadline (enter()
//! and leave(): ConnState.deadline), which the run loop reads a clock for
//! every `interval` instructions (exec.zig, as the progress handler), and
//! the wait for a lock ends at. The time between two steps, the client's,
//! does not count. While it is 0 no clock is read.
//!
//! Both end the statement as an error of its own (failure()); in SQLite's
//! engine a statement that writes takes its transaction with it, as when
//! it is canceled.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const vi = @import("../../vdbe/vdbe_int.zig");
const platform = @import("../../util/platform.zig");
pub const built = @import("../dialect.zig").Dialect.postgres.built();

const Sqlite3 = int.Sqlite3;

/// Instructions between two looks at the clock.
pub const interval = 256;

/// The timeout that ended the statement running (ConnState.timed_out).
pub const TimedOut = enum { no, statement };

// ================================================================= the values

/// A parameter's text of unit ms read as PostgreSQL does (parse_int()).
pub const Parsed = union(enum) {
    /// (Negative: the caller's to refuse.)
    ms: i32,
    invalid,
    bad_unit,
    too_large,
};

const units = [_]struct { name: []const u8, ms: f64 }{
    .{ .name = "d", .ms = 86_400_000 }, .{ .name = "h", .ms = 3_600_000 }, .{ .name = "min", .ms = 60_000 },
    .{ .name = "s", .ms = 1000 },       .{ .name = "ms", .ms = 1 },        .{ .name = "us", .ms = 0.001 },
};

pub fn parse(text: []const u8) Parsed {
    const z = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
    var i: usize = 0;
    var v = number(z, &i) orelse return .invalid;
    const unit = std.mem.trimStart(u8, z[i..], " \t\r\n\x0b\x0c");
    if (unit.len > 0) {
        for (units, 0..) |u, k| {
            if (!std.mem.eql(u8, u.name, unit)) continue;
            v *= u.ms;
            // A fraction is of the next smaller unit.
            if (k + 1 < units.len) v = rint(v / units[k + 1].ms) * units[k + 1].ms;
            break;
        } else return .bad_unit;
    }
    v = rint(v);
    if (v > std.math.maxInt(i32) or v < std.math.minInt(i32)) return .too_large;
    return .{ .ms = @intFromFloat(v) };
}

/// strtol() with base 0 (0x10, 010), else strtod(), from the start of `z`.
fn number(z: []const u8, i: *usize) ?f64 {
    const neg = z.len > 0 and z[0] == '-';
    const s: usize = @intFromBool(z.len > 0 and (z[0] == '-' or z[0] == '+'));
    const sign: f64 = if (neg) -1 else 1;
    const hex = z.len > s + 2 and z[s] == '0' and std.ascii.toLower(z[s + 1]) == 'x' and std.ascii.isHex(z[s + 2]);
    if (hex) {
        var n = s + 2;
        while (n < z.len and std.ascii.isHex(z[n])) n += 1;
        i.* = n;
        const v = std.fmt.parseInt(u64, z[s + 2 .. n], 16) catch return sign * 1e300;
        return sign * @as(f64, @floatFromInt(v));
    }
    var n = s;
    while (n < z.len and std.ascii.isDigit(z[n])) n += 1;
    const whole = n;
    var fraction = false;
    if (n < z.len and z[n] == '.') {
        n += 1;
        while (n < z.len and std.ascii.isDigit(z[n])) n += 1;
        fraction = true;
    }
    if (n == s or (fraction and n == s + 1)) return null;
    if (n < z.len and std.ascii.toLower(z[n]) == 'e') {
        var e = n + 1;
        if (e < z.len and (z[e] == '-' or z[e] == '+')) e += 1;
        if (e < z.len and std.ascii.isDigit(z[e])) {
            while (e < z.len and std.ascii.isDigit(z[e])) e += 1;
            n = e;
            fraction = true;
        }
    }
    i.* = n;
    if (!fraction and whole > s + 1 and z[s] == '0') {
        // Octal, to its first digit that is none.
        var o = s;
        while (o < whole and z[o] < '8') o += 1;
        i.* = o;
        return sign * @as(f64, @floatFromInt(std.fmt.parseInt(u64, z[s..o], 8) catch return sign * 1e300));
    }
    const v = std.fmt.parseFloat(f64, z[s..n]) catch return null;
    return if (std.math.isInf(v)) null else sign * v;
}

/// C's rint(): halves to even.
fn rint(v: f64) f64 {
    const f = @floor(v);
    const d = v - f;
    if (d < 0.5) return f;
    if (d > 0.5) return f + 1;
    return if (@mod(f, 2) == 0) f else f + 1;
}

/// `ms` as SHOW prints it: in the largest unit it is whole in.
pub fn shown(buf: *[24]u8, ms: i32) []const u8 {
    if (ms == 0) return "0";
    for (units) |u| {
        const f: i32 = @intFromFloat(u.ms);
        if (@rem(ms, f) == 0) return std.fmt.bufPrint(buf, "{d}{s}", .{ @divTrunc(ms, f), u.name }) catch unreachable;
    }
    unreachable;
}

/// The milliseconds of a parameter's text (as SET took it); null if it is
/// none.
pub fn milliseconds(text: []const u8) ?u32 {
    return switch (parse(text)) {
        .ms => |ms| if (ms < 0) null else @intCast(ms),
        else => null,
    };
}

/// The session's lock_timeout in milliseconds; 0: none.
pub fn lockTimeout(db: *const Sqlite3) u32 {
    return db.xq.postgres.lock_ms;
}

// ================================================================== the clock

/// Whether `v`, to be stepped, runs under statement_timeout: the statement
/// of the client itself.
pub inline fn applies(v: *const vi.Vdbe) bool {
    if (comptime !built) return false;
    return v.db.xq.postgres.statement_ms != 0 and v.db.n_vdbe_exec == 0 and v.xq_lang.dialect == .postgres;
}

/// `v` runs, until leave(): its deadline, less what it ran already.
pub fn enter(v: *vi.Vdbe) void {
    const xq = &v.db.xq;
    const now = platform.monotonicUs();
    xq.entered = now;
    xq.deadline = @max(1, now + @as(i64, xq.postgres.statement_ms) * 1000 - v.xq_ran);
    xq.timed_out = .no;
}

pub fn leave(v: *vi.Vdbe) void {
    const xq = &v.db.xq;
    v.xq_ran += platform.monotonicUs() - xq.entered;
    xq.deadline = 0;
    xq.timed_out = .no;
}

/// When a statement that is many to the engine (COPY FROM STDIN: one for
/// each row) and begins now is to end; 0: it has no such time.
pub fn deadline(db: *const Sqlite3) i64 {
    if (!built or db.xq.postgres.statement_ms == 0) return 0;
    return platform.monotonicUs() + @as(i64, db.xq.postgres.statement_ms) * 1000;
}

/// Whether the statement running is past its deadline.
pub fn expired(db: *Sqlite3) bool {
    @branchHint(.cold);
    if (left(db) > 0) return false;
    db.xq.timed_out = .statement;
    return true;
}

/// The microseconds the statement running has left.
pub fn left(db: *const Sqlite3) i64 {
    if (db.xq.deadline == 0) return std.math.maxInt(i64);
    return db.xq.deadline - platform.monotonicUs();
}

/// The time given to the wait for a lock in milliseconds, in the place of
/// the busy timeout; null: that one's.
pub fn lockWait(db: *const Sqlite3) ?u31 {
    if (comptime !built) return null;
    if (db.xq.postgres.lock_ms == 0 or db.xq.lang.dialect != .postgres) return null;
    return db.xq.postgres.lock_ms;
}

/// The error of a wait for a lock that ended without it: that of
/// statement_timeout, that of a cancel request, or of lock_timeout; null:
/// BUSY, as SQLite's.
pub const Failure = struct { err: error{ Interrupt, Busy }, state: int.ErrorState, msg: []const u8 };

pub fn failure(db: *const Sqlite3) ?Failure {
    if (comptime !built) return null;
    if (db.xq.lang.dialect != .postgres) return null;
    if (db.xq.timed_out == .statement) return .{ .err = error.Interrupt, .state = .of("57014"), .msg = statement_msg };
    if (db.is_interrupted.load(.monotonic)) return .{ .err = error.Interrupt, .state = .of("57014"), .msg = "interrupted" };
    if (db.xq.postgres.lock_ms != 0) return .{ .err = error.Busy, .state = .of("55P03"), .msg = "canceling statement due to lock timeout" };
    return null;
}

pub const statement_msg = "canceling statement due to statement timeout";

test "timeouts: the values PostgreSQL reads, and shows" {
    const eq = std.testing.expectEqual;
    const cases = .{
        .{ "2s", "2s" },                   .{ "1500", "1500ms" }, .{ "1.5s", "1500ms" }, .{ "90000", "90s" },    .{ "60000ms", "1min" },
        .{ "1h", "1h" },                   .{ "2 d", "2d" },      .{ "500us", "0" },     .{ "1500us", "2ms" },   .{ "0x10", "16ms" },
        .{ "010", "8ms" },                 .{ "2.5", "2ms" },     .{ "1e3", "1s" },      .{ " 7 min ", "7min" }, .{ "0", "0" },
        .{ "2147483647", "2147483647ms" }, .{ ".5s", "500ms" },   .{ "+5", "5ms" },
    };
    inline for (cases) |c| {
        var buf: [24]u8 = undefined;
        const ms = milliseconds(c[0]) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(c[1], shown(&buf, @intCast(ms)));
        try eq(ms, milliseconds(shown(&buf, @intCast(ms))).?);
    }
    try eq(Parsed{ .ms = -5000 }, parse("-5s"));
    for ([_][]const u8{ "", "abc", "on", ".", "-", "s", "1e400" }) |z| try eq(Parsed.invalid, parse(z));
    for ([_][]const u8{ "5 kB", "5S", "1min 5s", "3x", "0x", "089" }) |z| try eq(Parsed.bad_unit, parse(z));
    for ([_][]const u8{ "99999999999", "30d", "99999999999999999999999999" }) |z| try eq(Parsed.too_large, parse(z));
}

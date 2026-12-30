//! What the session's time zone (SET TIME ZONE: timezone.zig) changes in
//! PostgreSQL's date and time values: the input of a date, time,
//! timestamp and timestamptz from text (a timestamptz without an offset
//! is local time; 'now', 'today' ... are the session's; an offset may be
//! a zone's name or abbreviation), a timestamptz made any other type or
//! text, and what is computed on its local time (plus a day, date_trunc,
//! extract, to_char). Besides, the functions of dates and times that are
//! not of a session but came with these (extract by type, make_date()
//! ..., age()).
//!
//! A timestamptz stays what it is everywhere else: the TEXT of its time
//! in UTC without an offset, which sorts by time (datetime.zig).
//!
//! overload.zig calls these by the types of the operands. The functions
//! of a session are stable (PostgreSQL's too): the same within a
//! statement, and refused in an index, a generated column. The
//! functions of datetime.zig, dtfuncs.zig and formatting.zig are of UTC,
//! for ever: schemas call them.
//!
//!   xq_pg_in_date(x) ... _time, _timetz, _timestamp, _timestamptz
//!                       the type's input of text x; of a date or a
//!                       timestamp, its cast to timestamptz
//!   xq_pg_tz_date(z) ... _time, _timetz, _timestamp
//!                       a timestamptz made the type
//!   xq_pg_tz_out(z)     its text (timestamptz_out())
//!   xq_pg_tz_iso(z)     its text in JSON; xq_pg_ts_iso(x) a timestamp's
//!   xq_pg_in_timestamptz_array(a)  xq_pg_in_timestamptz() of each element
//!   xq_pg_tz_array_as(a, kind)  each element of a timestamptz[] made
//!                       another type (formatting.Kind), its text (0) or
//!                       that of JSON (iso_kind)
//!   xq_pg_ts_iso_array(a)  xq_pg_ts_iso() of each element
//!   xq_pg_tz_pl_interval(z, iv), xq_pg_interval_pl_tz(iv, z),
//!   xq_pg_tz_mi_interval(z, iv)  the operators (also with a zone)
//!   xq_pg_timetz_pl_interval(t, iv), xq_pg_interval_pl_timetz(iv, t),
//!   xq_pg_timetz_mi_interval(t, iv), xq_pg_date_pl_timetz(d, t),
//!   xq_pg_timetz_pl_date(t, d)  a timetz's operators
//!   xq_pg_tz_trunc(unit, z [, zone])  date_trunc()
//!   xq_pg_tz_part(unit, z, numeric)   extract() (numeric 1), date_part()
//!   xq_pg_ts_part(unit, x, numeric, kind)  of the others
//!                       (formatting.Kind)
//!   xq_pg_tz_to_char(z, template), xq_pg_tz_to_timestamp(text, template)
//!   xq_pg_tz_age(z1, z2), xq_pg_age(x1, x2)  age()
//!   xq_pg_now_as(kind)  the statement's time as a formatting.Kind:
//!                       CURRENT_DATE, CURRENT_TIME, a DEFAULT now() of a
//!                       column of dates
//!   xq_pg_tz_today()    the session's date, a timestamp
//!   xq_pg_rows_series(start, stop, step [, zone])  the rows of
//!                       generate_series() of timestamps (parser.zig), as
//!                       overload.zig knows its types _ts or _tz
//!   xq_pg_rows_tz_names(), xq_pg_rows_tz_abbrevs()  the rows of the views
//!                       pg_timezone_names and pg_timezone_abbrevs
//!                       (catalog_views.zig)
//!   xq_pg_timetz_at(zone, x), xq_pg_timetz_local(x)  x AT TIME ZONE of a
//!                       timetz

const std = @import("std");
const dfunc = @import("../func.zig");
const api = @import("../../vdbe/api.zig");
const vi = @import("../../vdbe/vdbe_int.zig");
const int = @import("../../sql/sqlite_int.zig");
const decimal = @import("decimal");
const calendar = @import("datetime").calendar;
const pgdt = @import("datetime").pg;
const datetime = @import("datetime.zig");
const dtfuncs = @import("dtfuncs.zig");
const dtformat = @import("dtformat.zig");
const formatting = @import("formatting.zig");
const ivinput = @import("ivinput.zig");
const timezone = @import("timezone.zig");
const array = @import("array.zig");

const Context = dfunc.Context;
const Mem = dfunc.Mem;
const Sqlite3 = int.Sqlite3;
const Interval = datetime.Interval;
const Zone = timezone.Zone;
const usecs_per_day = datetime.usecs_per_day;
const usecs_per_sec = datetime.usecs_per_sec;
const Buf = datetime.Buf;

const det: dfunc.Options = .{ .deterministic = true };
const stable: dfunc.Options = .{ .stable = true };

pub const functions = [_]int.FuncDef{
    dfunc.scalar("make_date", 3, det, makeDate),
    dfunc.scalar("make_time", 3, det, makeTime),
    dfunc.scalar("make_timestamp", 6, det, dfunc.bind(makeTimestamp, .{false})),
    dfunc.scalar("make_timestamptz", 6, stable, dfunc.bind(makeTimestamp, .{true})),
    dfunc.scalar("make_timestamptz", 7, stable, dfunc.bind(makeTimestamp, .{true})),
    // (A timestamp's: overload.zig tells the others.)
    dfunc.scalar("age", 1, stable, ageNow),
    dfunc.scalar("age", 2, det, dfunc.bind(ageFunc, .{false})),
    dfunc.scalar("date_add", 2, stable, dfunc.bind(addFunc, .{ 0, false })),
    dfunc.scalar("date_add", 3, det, dfunc.bind(addFunc, .{ 0, false })),
    dfunc.scalar("date_subtract", 2, stable, dfunc.bind(addFunc, .{ 0, true })),
    dfunc.scalar("date_subtract", 3, det, dfunc.bind(addFunc, .{ 0, true })),
};

pub const engine_functions = [_]int.FuncDef{
    dfunc.scalar("xq_pg_in_date", 1, stable, dfunc.bind(inFunc, .{Kind.date})),
    dfunc.scalar("xq_pg_in_time", 1, stable, dfunc.bind(inFunc, .{Kind.time})),
    dfunc.scalar("xq_pg_in_timetz", 1, stable, dfunc.bind(inFunc, .{Kind.timetz})),
    dfunc.scalar("xq_pg_in_timestamp", 1, stable, dfunc.bind(inFunc, .{Kind.timestamp})),
    dfunc.scalar("xq_pg_in_timestamptz", 1, stable, dfunc.bind(inFunc, .{Kind.timestamptz})),
    dfunc.scalar("xq_pg_tz_date", 1, stable, dfunc.bind(outFunc, .{Out.date})),
    dfunc.scalar("xq_pg_tz_time", 1, stable, dfunc.bind(outFunc, .{Out.time})),
    dfunc.scalar("xq_pg_tz_timetz", 1, stable, dfunc.bind(outFunc, .{Out.timetz})),
    dfunc.scalar("xq_pg_tz_timestamp", 1, stable, dfunc.bind(outFunc, .{Out.timestamp})),
    dfunc.scalar(out_name, 1, stable, dfunc.bind(outFunc, .{Out.text})),
    dfunc.scalar(iso_name, 1, stable, dfunc.bind(outFunc, .{Out.iso})),
    dfunc.scalar(ts_iso_name, 1, det, tsIsoFunc),
    dfunc.scalar(in_array_name, 1, stable, dfunc.bind(arrayFunc, .{ArrayOp.in})),
    dfunc.scalar(array_as_name, 2, stable, dfunc.bind(arrayFunc, .{ArrayOp.as})),
    dfunc.scalar(ts_iso_array_name, 1, det, dfunc.bind(arrayFunc, .{ArrayOp.ts_iso})),
    dfunc.scalar(series_name, 3, stable, dfunc.bind(seriesFunc, .{false})),
    dfunc.scalar(series_name, 4, stable, dfunc.bind(seriesFunc, .{false})),
    dfunc.scalar(series_name ++ "_ts", 3, det, dfunc.bind(seriesFunc, .{false})),
    dfunc.scalar(series_name ++ "_tz", 3, stable, dfunc.bind(seriesFunc, .{true})),
    dfunc.scalar(series_name ++ "_tz", 4, stable, dfunc.bind(seriesFunc, .{true})),
    dfunc.scalar("xq_pg_tz_pl_interval", 2, stable, dfunc.bind(addFunc, .{ 0, false })),
    dfunc.scalar("xq_pg_interval_pl_tz", 2, stable, dfunc.bind(addFunc, .{ 1, false })),
    dfunc.scalar("xq_pg_tz_mi_interval", 2, stable, dfunc.bind(addFunc, .{ 0, true })),
    dfunc.scalar("xq_pg_timetz_pl_interval", 2, det, dfunc.bind(timetzAddFunc, .{ 0, false })),
    dfunc.scalar("xq_pg_interval_pl_timetz", 2, det, dfunc.bind(timetzAddFunc, .{ 1, false })),
    dfunc.scalar("xq_pg_timetz_mi_interval", 2, det, dfunc.bind(timetzAddFunc, .{ 0, true })),
    dfunc.scalar("xq_pg_date_pl_timetz", 2, det, dfunc.bind(dateTimetzFunc, .{0})),
    dfunc.scalar("xq_pg_timetz_pl_date", 2, det, dfunc.bind(dateTimetzFunc, .{1})),
    dfunc.scalar("xq_pg_tz_trunc", 2, stable, truncFunc),
    dfunc.scalar("xq_pg_tz_trunc", 3, det, truncFunc),
    dfunc.scalar("xq_pg_tz_part", 3, stable, partFunc),
    dfunc.scalar("xq_pg_ts_part", 4, det, partFunc),
    dfunc.scalar("xq_pg_tz_to_char", 2, stable, toCharFunc),
    dfunc.scalar("xq_pg_tz_to_timestamp", 2, stable, toTimestampFunc),
    dfunc.scalar("xq_pg_tz_age", 2, stable, dfunc.bind(ageFunc, .{true})),
    dfunc.scalar("xq_pg_age", 2, det, dfunc.bind(ageFunc, .{false})),
    dfunc.scalar("xq_pg_tz_today", 0, stable, todayFunc),
    dfunc.scalar(now_as_name, 1, stable, nowAsFunc),
    dfunc.scalar("xq_pg_rows_tz_names", 0, stable, dfunc.withArena(Rows, namesFunc)),
    dfunc.scalar("xq_pg_rows_tz_abbrevs", 0, stable, dfunc.withArena(Rows, abbrevsFunc)),
    dfunc.scalar(zone_name, 1, stable, zoneFunc),
    dfunc.scalar("xq_pg_timetz_at", 2, stable, timetzAtFunc),
    dfunc.scalar("xq_pg_timetz_local", 1, stable, timetzLocalFunc),
};

/// The function of a timestamptz made text (::text, ||, a text column).
pub const out_name = "xq_pg_tz_out";
pub const in_array_name = "xq_pg_in_timestamptz_array";
pub const array_as_name = "xq_pg_tz_array_as";
pub const ts_iso_array_name = "xq_pg_ts_iso_array";
pub const series_name = "xq_pg_rows_series";
/// xq_pg_tz_array_as()'s kind of the elements' text in JSON.
pub const iso_kind = 100;
pub const now_as_name = "xq_pg_now_as";
/// The zone of AT TIME ZONE in a session whose own zone has
/// abbreviations of another offset than the default list's.
pub const zone_name = "xq_pg_tz_zone";
pub const iso_name = "xq_pg_tz_iso";
pub const ts_iso_name = "xq_pg_ts_iso";

/// The definition of engine function `name` (Rules.store's, which are
/// called by code generation).
pub fn def(comptime name: []const u8) *const int.FuncDef {
    inline for (&engine_functions) |*f| {
        if (comptime std.mem.eql(u8, f.name, name)) return f;
    }
    @compileError("no function " ++ name);
}

/// A type whose input this file is.
pub const Kind = enum {
    date,
    time,
    timetz,
    timestamp,
    timestamptz,

    fn typeName(k: Kind) []const u8 {
        return switch (k) {
            .date => "date",
            .time => "time",
            .timetz => "time with time zone",
            .timestamp => "timestamp",
            .timestamptz => "timestamp with time zone",
        };
    }

    /// The type of value `l`, null for another.
    pub fn of(l: @import("../../sql/types.zig").Logical) ?Kind {
        return switch (l) {
            .date => .date,
            .time => .time,
            .time_tz => .timetz,
            .timestamp => .timestamp,
            .timestamp_tz => .timestamptz,
            else => null,
        };
    }
};

// ================================================================ input

/// An error of an input: its SQLSTATE and message.
pub const Bad = struct {
    state: [5]u8 = "22007".*,
    buf: [224]u8 = undefined,
    msg: []const u8 = "",

    fn set(b: *Bad, state: *const [5]u8, comptime fmt: []const u8, args: anytype) error{Bad} {
        b.state = state.*;
        b.msg = std.fmt.bufPrint(&b.buf, fmt, args) catch "invalid input syntax";
        return error.Bad;
    }
};

pub const ReadError = error{ Bad, OutOfMemory, Special };

/// `raw` read as the input of `k` in `db`'s session, written as the
/// value is stored into `out`; error.Bad with `bad` set if it is none.
/// `now` is the statement's time (microseconds since 1970), null while
/// it is not known (compiling): error.Special for a text it is needed
/// for ('now', 'today', a timetz without an offset).
pub fn read(db: *Sqlite3, k: Kind, raw: []const u8, now: ?i64, bad: *Bad, out: *Buf) ReadError![]const u8 {
    const shown = raw[0..@min(raw.len, 128)];
    return readRaw(db, k, raw, now, bad, out) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.Bad => |e| e,
        error.Special => |e| e,
        error.Syntax => bad.set("22007", "invalid input syntax for type {s}: \"{s}\"", .{ k.typeName(), shown }),
        error.FieldRange => bad.set("22008", "date/time field value out of range: \"{s}\"", .{shown}),
        error.ZoneRange => bad.set("22009", "time zone displacement out of range: \"{s}\"", .{shown}),
        error.DateRange => bad.set("22008", "date out of range: \"{s}\"", .{shown}),
        else => bad.set("22008", "timestamp out of range: \"{s}\"", .{shown}),
    };
}

fn readRaw(db: *Sqlite3, k: Kind, raw: []const u8, now: ?i64, bad: *Bad, out: *Buf) (ReadError || datetime.Error)![]const u8 {
    const zone = timezone.session(db);
    if (word(raw)) |w| {
        if (w == .epoch and k != .time and k != .timetz) {
            return if (k == .date) datetime.formatDate(0, out) else datetime.formatTimestamp(0, out);
        }
        if (w != .now and (k == .time or k == .timetz)) return error.Syntax;
        const t = now orelse return error.Special;
        const local = timezone.toLocal(zone, t);
        if (w == .now) return switch (k) {
            .date => datetime.formatDate(@divFloor(local, usecs_per_day), out),
            .time => datetime.formatTime(local, out),
            .timetz => pgdt.formatTimeTz(@mod(local, usecs_per_day), timezone.offsetAt(zone, t), out),
            .timestamp => datetime.formatTimestamp(local, out),
            .timestamptz => datetime.formatTimestamp(t, out),
        };
        const day = @divFloor(local, usecs_per_day) + @as(i64, switch (w) {
            .tomorrow => 1,
            .yesterday => -1,
            else => 0,
        });
        return switch (k) {
            .date => datetime.formatDate(day, out),
            .timestamp => datetime.formatTimestamp(day * usecs_per_day, out),
            else => datetime.formatTimestamp(timezone.toUtc(zone, day * usecs_per_day), out),
        };
    }
    if (k == .time or k == .timetz) return readTime(db, k, raw, now, bad, out);
    if (pgdt.parseInfinity(raw)) |x| return if (k == .date) datetime.formatDate(x, out) else datetime.formatTimestamp(x, out);
    const dt = try pgdt.parseZoned(raw);
    if (k == .date) {
        try knownZone(db, dt, bad);
        return datetime.formatDate(try pgdt.checkDate(dt.days), out);
    }
    const local = try dt.local();
    if (k == .timestamp) {
        try knownZone(db, dt, bad);
        return datetime.formatTimestamp(try pgdt.checkTimestamp(local), out);
    }
    return datetime.formatTimestamp(try pgdt.checkTimestamp(try utcOf(db, dt, local, bad)), out);
}

/// The time in UTC of `dt`, whose local time is `local`.
fn utcOf(db: *Sqlite3, dt: pgdt.DateTime, local: i64, bad: *Bad) (ReadError || datetime.Error)!i64 {
    const east = dt.offset orelse if (dt.zone.len > 0) try zoneOffset(db, dt.zone, dt.named, local, bad) else {
        return if (timezone.session(db) != null) timezone.toUtc(timezone.session(db), try finiteLocal(local)) else local;
    };
    return std.math.sub(i64, local, east * usecs_per_sec) catch error.TimestampRange;
}

/// A local time that a zone's changes can be looked up for.
fn finiteLocal(local: i64) datetime.Error!i64 {
    // (Its zone may move it back into the range: a day more.)
    if (!pgdt.isFinite(local)) return local;
    _ = pgdt.checkTimestamp(local -| usecs_per_day) catch try pgdt.checkTimestamp(local +| usecs_per_day);
    return local;
}

/// The offset (seconds east of UTC) of the zone a literal names, at local
/// time `local`.
fn zoneOffset(db: *Sqlite3, name: []const u8, named: bool, local: i64, bad: *Bad) (ReadError || datetime.Error)!i64 {
    if (!named) if (try timezone.abbreviation(db, name, local)) |o| return o;
    // (`<+09>-9` is no zone's name in a literal, nor a word that only the
    // POSIX rules read: every word is one of them.)
    const z = try timezone.find(db.gpa, &db.xq.postgres, name) orelse {
        if (!named) return error.Syntax;
        var low: [128]u8 = undefined;
        return bad.set("22023", "time zone \"{s}\" not recognized", .{std.ascii.lowerString(&low, name[0..@min(name.len, low.len)])});
    };
    return z.typeOfLocal(@divFloor(try finiteLocal(local), usecs_per_sec)).off;
}

/// A date or timestamp ignores the zone of its text, but knows it.
fn knownZone(db: *Sqlite3, dt: pgdt.DateTime, bad: *Bad) (ReadError || datetime.Error)!void {
    if (dt.zone.len > 0) _ = try zoneOffset(db, dt.zone, dt.named, 0, bad);
}

/// time_in() and timetz_in(): a time of day, after a date if it likes,
/// and a zone; a zone with daylight saving only after a date.
fn readTime(db: *Sqlite3, k: Kind, raw: []const u8, now: ?i64, bad: *Bad, out: *Buf) (ReadError || datetime.Error)![]const u8 {
    const z = std.mem.trim(u8, raw, " \t\r\n");
    var tod: i64 = undefined;
    var east: ?i64 = null;
    if (pgdt.parseZoned(z)) |dt| {
        // (A date alone is no time.)
        if (std.mem.indexOfScalar(u8, z, ':') == null) return error.Syntax;
        tod = dt.tod;
        const local = try dt.local();
        if (dt.zone.len > 0) {
            east = try zoneOffset(db, dt.zone, dt.named, local, bad);
        } else if (dt.offset) |o| {
            east = o;
        } else if (k == .timetz) {
            east = if (timezone.session(db)) |s| s.typeOfLocal(@divFloor(try finiteLocal(local), usecs_per_sec)).off else 0;
        }
    } else |err| {
        if (err == error.ZoneRange) return err;
        const t = try pgdt.parseTimeZoned(z);
        tod = t.tod;
        east = t.offset;
        if (t.zone.len > 0) {
            // An abbreviation's offset today; a zone's, if it has but one.
            const at = now orelse 0;
            if (!t.named) if (try timezone.abbreviation(db, t.zone, at)) |o| {
                if (now == null and k == .timetz) return error.Special;
                east = o;
            };
            if (east == null) {
                const s = try timezone.find(db.gpa, &db.xq.postgres, t.zone) orelse return error.Syntax;
                if (!s.fixed()) return error.Syntax;
                east = s.types[0].off;
            }
        }
    }
    if (k == .time) return timeText(tod, out);
    const off = east orelse off: {
        const s = timezone.session(db) orelse break :off 0;
        if (s.fixed()) break :off s.types[0].off;
        break :off s.typeAt(@divFloor(now orelse return error.Special, usecs_per_sec)).off;
    };
    return pgdt.formatTimeTz(tod, off, out);
}

const Word = enum { now, today, tomorrow, yesterday, epoch };

fn word(raw: []const u8) ?Word {
    const z = std.mem.trim(u8, raw, " \t\r\n");
    for (std.enums.values(Word)) |w| if (std.ascii.eqlIgnoreCase(z, @tagName(w))) return w;
    return null;
}

/// The statement's time, microseconds since 1970.
fn stmtNow(ctx: *Context) i64 {
    return (api.stmtCurrentTime(ctx) - 210866760000000) * 1000;
}

fn inFunc(ctx: *Context, argv: []*Mem, comptime k: Kind) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    const raw = dfunc.text(ctx, argv[0]) orelse return;
    var bad: Bad = .{};
    var buf: Buf = undefined;
    const z = read(api.contextDbHandle(ctx), k, raw, stmtNow(ctx), &bad, &buf) catch |err| return switch (err) {
        error.OutOfMemory => api.resultErrorNomem(ctx),
        else => api.resultErrorState(ctx, .{ .sqlstate = bad.state }, bad.msg),
    };
    api.resultText(ctx, z, .transient);
}

// =============================================================== output

/// The timestamptz of argument `m` (a stored value: UTC without an
/// offset); null after making the error the result.
fn tzArg(ctx: *Context, m: *Mem) ?i64 {
    return tsArg(ctx, m, true);
}

fn tsArg(ctx: *Context, m: *Mem, tz: bool) ?i64 {
    const raw = dfunc.text(ctx, m) orelse return null;
    return datetime.parseTimestamp(raw, tz) catch {
        dtfuncs.badTimestamp(ctx, raw);
        return null;
    };
}

const Out = enum { date, time, timetz, timestamp, text, iso };

fn outFunc(ctx: *Context, argv: []*Mem, comptime o: Out) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    const t = tzArg(ctx, argv[0]) orelse return;
    var buf: Buf = undefined;
    const z = outText(timezone.session(api.contextDbHandle(ctx)), t, o, &buf) orelse return api.resultNull(ctx);
    api.resultText(ctx, z, .transient);
}

/// Timestamptz `t` as `o` in `zone`; null for the time of day of an
/// infinity.
fn outText(zone: ?*const Zone, t: i64, o: Out, buf: *Buf) ?[]const u8 {
    if (!datetime.isFinite(t)) return if (o == .time or o == .timetz) null else datetime.formatTimestamp(t, buf);
    const east = timezone.offsetAt(zone, t);
    const local = t + east * usecs_per_sec;
    return switch (o) {
        .date => datetime.formatDate(@divFloor(local, usecs_per_day), buf),
        .time => datetime.formatTime(local, buf),
        .timetz => pgdt.formatTimeTz(@mod(local, usecs_per_day), east, buf),
        .timestamp => datetime.formatTimestamp(local, buf),
        .text, .iso => pgdt.formatTimestampTz(t, east, o == .iso, buf),
    };
}

fn tsIsoFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    const t = tsArg(ctx, argv[0], false) orelse return;
    var buf: Buf = undefined;
    api.resultText(ctx, pgdt.formatTimestampIso(t, &buf), .transient);
}

/// timezone(x): the local time `x` made a timestamptz.
pub fn localFunc(ctx: *Context, argv: []*Mem) void {
    inFunc(ctx, argv, .timestamptz);
}

/// The rows of a catalog view, as a JSON array of arrays.
const Rows = struct {
    ctx: *Context,
    memory: std.heap.ArenaAllocator,
    out: std.ArrayList(u8) = .empty,

    pub fn init(ctx: *Context) Rows {
        return .{ .ctx = ctx, .memory = .init(dfunc.gpa(ctx)) };
    }

    pub fn deinit(r: *Rows) void {
        r.memory.deinit();
    }

    fn a(r: *Rows) std.mem.Allocator {
        return r.memory.allocator();
    }

    /// [name, abbreviation, offset (as an interval), daylight saving]
    fn row(r: *Rows, name: ?[]const u8, abbr: []const u8, off: i64, dst: bool) error{OutOfMemory}!void {
        try r.out.append(r.a(), if (r.out.items.len == 0) '[' else ',');
        const z: []const u8 = if (off < 0) "-" else "";
        const s = @abs(off);
        try r.out.appendSlice(r.a(), "[");
        if (name) |n| try r.out.print(r.a(), "\"{s}\",", .{n});
        try r.out.print(r.a(), "\"{s}\",\"{s}{d:0>2}:{d:0>2}:{d:0>2}\",\"{s}\"]", .{ abbr, z, s / 3600, s / 60 % 60, s % 60, if (dst) "t" else "f" });
    }

    fn done(r: *Rows) void {
        if (r.out.items.len == 0) return api.resultText(r.ctx, "[]", .static);
        r.out.append(r.a(), ']') catch return api.resultErrorNomem(r.ctx);
        api.resultText(r.ctx, r.out.items, .transient);
    }
};

fn namesFunc(r: *Rows, _: []*Mem) void {
    nameRows(r) catch return api.resultErrorNomem(r.ctx);
    r.done();
}

fn nameRows(r: *Rows) error{OutOfMemory}!void {
    const gpa = dfunc.gpa(r.ctx);
    const now = @divFloor(stmtNow(r.ctx), usecs_per_sec);
    for ((try @import("datetime").tzdata.names(r.a())).names) |n| {
        const z = try timezone.load(gpa, n) orelse continue;
        defer z.destroy(gpa);
        const t = z.typeAt(now);
        try r.row(z.name, t.abbr, t.off, t.dst);
    }
}

fn abbrevsFunc(r: *Rows, _: []*Mem) void {
    abbrevRows(r) catch return api.resultErrorNomem(r.ctx);
    r.done();
}

fn abbrevRows(r: *Rows) error{OutOfMemory}!void {
    const db = api.contextDbHandle(r.ctx);
    const now = stmtNow(r.ctx);
    const secs = @divFloor(now, usecs_per_sec);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    // The session's own, each as it is there last.
    if (timezone.session(db)) |z| for (z.types) |*t| {
        const abbr = t.abbr;
        if (abbr.len == 0 or !std.ascii.isAlphabetic(abbr[0])) continue;
        const low = try std.ascii.allocLowerString(r.a(), abbr);
        if ((try seen.getOrPut(r.a(), low)).found_existing) continue;
        const own = z.abbreviation(low, secs) orelse continue;
        try r.row(null, abbr, own.off, own.dst);
    };
    for (dtformat.abbrevNames()) |low| {
        if (seen.contains(low)) continue;
        var off: i64 = dtformat.zoneAbbrev(low).?;
        var dst = dtformat.abbrevIsDst(low);
        if (dtformat.abbrevZone(low)) |zone| if (try timezone.find(db.gpa, &db.xq.postgres, zone)) |z| {
            const t = z.abbreviation(low, secs) orelse z.typeAt(secs);
            off = t.off;
            dst = t.dst;
        };
        try r.row(null, try std.ascii.allocUpperString(r.a(), low), off, dst);
    }
}

/// Text `z` of a parameter of type `t` (Db.readMoment()).
pub fn readParameter(db: *Sqlite3, a: std.mem.Allocator, t: @import("../../sql/types.zig").Type, z: []const u8, bad: *Bad) ReadError!?[]const u8 {
    const at = @import("../../util/platform.zig").now();
    const now = at.sec * usecs_per_sec + @divFloor(at.nsec, 1000);
    if (t.logical == .array) {
        if (t.element != .timestamp_tz) return null;
        const v = readArray(db, a, z, now, bad) catch |err| {
            // (A malformed array: the statement's own error.)
            return if (err == error.Bad and std.mem.eql(u8, &bad.state, "22P02")) null else err;
        };
        return try array.rezone(a, v, null) orelse v;
    }
    const kind = Kind.of(t.logical) orelse return null;
    var buf: Buf = undefined;
    const v = try read(db, kind, z, now, bad, &buf);
    if (kind != .timestamptz) return try a.dupe(u8, v);
    var out: Buf = undefined;
    return try a.dupe(u8, pgdt.formatTimestampTz(datetime.parseTimestamp(v, true) catch return try a.dupe(u8, v), 0, false, &out));
}

const ArrayOp = enum { in, as, ts_iso };

/// The array of argument 0 with each element made what `op` says.
fn arrayFunc(ctx: *Context, argv: []*Mem, comptime op: ArrayOp) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    const raw = dfunc.text(ctx, argv[0]) orelse return;
    var arena: std.heap.ArenaAllocator = .init(dfunc.gpa(ctx));
    defer arena.deinit();
    const kind: i64 = if (op == .as) api.valueInt64(argv[1]) else 0;
    var bad: Bad = .{};
    const z = mapArray(ctx, arena.allocator(), raw, op, kind, stmtNow(ctx), &bad) catch |err| return switch (err) {
        error.OutOfMemory => api.resultErrorNomem(ctx),
        else => api.resultErrorState(ctx, .{ .sqlstate = bad.state }, bad.msg),
    };
    api.resultText(ctx, z, .transient);
}

fn mapArray(ctx: *Context, a: std.mem.Allocator, raw: []const u8, op: ArrayOp, kind: i64, now: i64, bad: *Bad) ReadError![]const u8 {
    if (op == .in) return readArray(api.contextDbHandle(ctx), a, raw, now, bad);
    var x = array.parse(a, raw, false) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else bad.set("22P02", "malformed array literal: \"{s}\"", .{raw[0..@min(raw.len, 128)]});
    const zone = timezone.session(api.contextDbHandle(ctx));
    for (x.elems) |*e| if (e.*) |t| {
        var buf: Buf = undefined;
        const v = datetime.parseTimestamp(t, op == .as) catch return bad.set("22007", "invalid input syntax for type timestamp: \"{s}\"", .{t[0..@min(t.len, 128)]});
        const out: Out = switch (op) {
            .ts_iso => {
                e.* = try a.dupe(u8, pgdt.formatTimestampIso(v, &buf));
                continue;
            },
            else => switch (kind) {
                iso_kind => .iso,
                @backingInt(formatting.Kind.timestamp) => .timestamp,
                @backingInt(formatting.Kind.date) => .date,
                @backingInt(formatting.Kind.time) => .time,
                @backingInt(formatting.Kind.timetz) => .timetz,
                else => .text,
            },
        };
        e.* = if (outText(zone, v, out, &buf)) |s| try a.dupe(u8, s) else null;
    };
    return array.write(a, &x);
}

/// Text `raw` of a timestamptz[] (or of dates or timestamps) read in
/// `db`'s session (read()), as it is stored.
pub fn readArray(db: *Sqlite3, a: std.mem.Allocator, raw: []const u8, now: ?i64, bad: *Bad) ReadError![]const u8 {
    var detail: ?[]const u8 = null;
    var x = array.parseWith(a, raw, false, &detail) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else bad.set("22P02", "malformed array literal: \"{s}\"", .{raw[0..@min(raw.len, 128)]});
    for (x.elems) |*e| if (e.*) |t| {
        var buf: Buf = undefined;
        e.* = try a.dupe(u8, try read(db, .timestamptz, t, now, bad, &buf));
    };
    return array.write(a, &x);
}

fn resultTs(ctx: *Context, r: datetime.Error!i64) void {
    const t = r catch return api.resultErrorState(ctx, .of("22008"), "timestamp out of range");
    var buf: Buf = undefined;
    api.resultText(ctx, datetime.formatTimestamp(t, &buf), .transient);
}

// ========================================================== arithmetic

/// The zone of argument `i`, if there is one, else the session's (null
/// for UTC); error.Reported after making the error the result.
fn zoneOr(ctx: *Context, argv: []*Mem, i: usize) error{Reported}!?dtfuncs.At {
    if (argv.len > i) return dtfuncs.zoneArg(ctx, argv[i]) orelse error.Reported;
    return if (timezone.session(api.contextDbHandle(ctx))) |z| .{ .zone = z } else null;
}

/// timestamptz_pl_interval() and _mi_interval(), date_add() and
/// date_subtract(): months and days move the local time, the rest the
/// time.
fn addFunc(ctx: *Context, argv: []*Mem, comptime at: usize, comptime minus: bool) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const t = tzArg(ctx, argv[at]) orelse return;
    var iv = datetime.intervalArg(ctx, argv[1 - at]) orelse return;
    if (minus) iv = iv.neg() catch return api.resultErrorState(ctx, .of("22008"), "interval out of range");
    const zone = zoneOr(ctx, argv, 2) catch return;
    resultTs(ctx, addIn(zone, t, iv));
}

fn addIn(zone: ?dtfuncs.At, t: i64, iv: Interval) datetime.Error!i64 {
    const z = zone orelse return pgdt.addInterval(t, iv);
    if (!iv.isFinite() or !datetime.isFinite(t) or (iv.months == 0 and iv.days == 0)) return pgdt.addInterval(t, iv);
    var x = t;
    if (iv.months != 0) x = try z.convert(try pgdt.addInterval(try z.convert(x, true), .{ .months = iv.months }), false);
    if (iv.days != 0) x = try z.convert(try pgdt.addInterval(try z.convert(x, true), .{ .days = iv.days }), false);
    return pgdt.addInterval(x, .{ .time = iv.time });
}

/// generate_series(start, stop, step [, zone]) of timestamps, or of
/// timestamptz (each step in the zone): the rows as a JSON array, which
/// json_each() reads.
fn seriesFunc(ctx: *Context, argv: []*Mem, comptime tz: bool) void {
    if (dfunc.anyNull(argv)) return api.resultText(ctx, "[]", .static);
    var t = tsArg(ctx, argv[0], tz) orelse return;
    const stop = tsArg(ctx, argv[1], tz) orelse return;
    const step = datetime.intervalArg(ctx, argv[2]) orelse return;
    const zone = if (tz) zoneOr(ctx, argv, 3) catch return else null;
    if (!step.isFinite()) return api.resultErrorState(ctx, .of("22023"), "step size cannot be infinite");
    const sign = std.mem.order(u8, &step.key(), &(Interval{}).key());
    if (sign == .eq) return api.resultErrorState(ctx, .of("22023"), "step size cannot equal zero");
    // (The rows are made before the first is read.)
    if (!datetime.isFinite(stop) and (stop > 0) == (sign == .gt)) return api.resultErrorState(ctx, .of("0A000"), "generate_series without an end is not supported");
    const db = api.contextDbHandle(ctx);
    const most: usize = @intCast(db.limits.get(.length));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(db.gpa);
    out.append(db.gpa, '[') catch return api.resultErrorNomem(ctx);
    while (if (sign == .gt) t <= stop else t >= stop) {
        if (db.is_interrupted.load(.monotonic)) return api.resultErrorState(ctx, .of("57014"), "canceling statement due to user request");
        var buf: Buf = undefined;
        if (out.items.len + buf.len > most) return api.resultErrorTooBig(ctx);
        if (out.items.len > 1) out.append(db.gpa, ',') catch return api.resultErrorNomem(ctx);
        out.print(db.gpa, "\"{s}\"", .{datetime.formatTimestamp(t, &buf)}) catch return api.resultErrorNomem(ctx);
        // (An infinite start never moves.)
        if (!datetime.isFinite(t) and !datetime.isFinite(stop)) break;
        t = addIn(zone, t, step) catch return api.resultErrorState(ctx, .of("22008"), "timestamp out of range");
    }
    out.append(db.gpa, ']') catch return api.resultErrorNomem(ctx);
    api.resultText(ctx, out.items, .transient);
}

/// timestamptz_trunc(): a unit of a day or more finds the offset anew.
/// date_trunc(unit, z [, zone]) of a timestamptz.
pub fn truncFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const raw_unit = dfunc.text(ctx, argv[0]) orelse return;
    var ubuf: [64]u8 = undefined;
    const lower = std.ascii.lowerString(&ubuf, raw_unit[0..@min(raw_unit.len, ubuf.len)]);
    const zone = zoneOr(ctx, argv, 2) catch return;
    const u = dtfuncs.truncUnit(ctx, lower, "timestamp with time zone") orelse return;
    const t = tzArg(ctx, argv[1]) orelse return;
    const z = zone orelse return resultTs(ctx, dtfuncs.truncTimestamp(t, u));
    if (!datetime.isFinite(t)) return resultTs(ctx, t);
    const east = z.at(t, false);
    const local = dtfuncs.truncTimestamp(t + east, u);
    resultTs(ctx, switch (u) {
        .microsecond, .millisecond, .second, .minute, .hour => pgdt.checkTimestamp(local - east),
        else => z.convert(local, false),
    });
}

/// xq_pg_now_as(kind): the statement's time as a formatting.Kind, in the
/// session's zone.
fn nowAsFunc(ctx: *Context, argv: []*Mem) void {
    var buf: Buf = undefined;
    const out: Out = switch (@as(formatting.Kind, @fromBackingInt(@intCast(std.math.clamp(api.valueInt64(argv[0]), 0, 255))))) {
        // now(), as a timestamptz is stored.
        .timestamptz => return resultTs(ctx, stmtNow(ctx)),
        .date => .date,
        .time => .time,
        .timetz => .timetz,
        .timestamp => .timestamp,
        else => .text,
    };
    api.resultText(ctx, outText(timezone.session(api.contextDbHandle(ctx)), stmtNow(ctx), out, &buf).?, .transient);
}

fn zoneFunc(ctx: *Context, argv: []*Mem) void {
    const db = api.contextDbHandle(ctx);
    var buf: [64]u8 = undefined;
    if (api.valueType(argv[0]) == vi.SQLITE_TEXT) if (dfunc.text(ctx, argv[0])) |z| {
        if (timezone.ownAsPosix(db, z, @divFloor(stmtNow(ctx), usecs_per_sec), &buf)) |s| return api.resultText(ctx, s, .transient);
    };
    api.resultValue(ctx, argv[0]);
}

fn todayFunc(ctx: *Context, _: []*Mem) void {
    resultTs(ctx, localToday(ctx));
}

/// timestamp_age(), timestamptz_age(): the difference in years, months,
/// days and time.
fn ageFunc(ctx: *Context, argv: []*Mem, comptime tz: bool) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    var t: [2]i64 = undefined;
    for (&t, argv) |*x, m| {
        x.* = tsArg(ctx, m, tz) orelse return;
    }
    if (!datetime.isFinite(t[0]) or !datetime.isFinite(t[1])) {
        const iv = pgdt.diff(t[0], t[1]) catch return api.resultErrorState(ctx, .of("22008"), "interval out of range");
        return ivinput.resultInterval(ctx, iv);
    }
    const zone = timezone.session(api.contextDbHandle(ctx));
    const back = t[0] < t[1];
    if (tz) for (&t) |*x| {
        x.* = timezone.toLocal(zone, x.*);
    };
    // The later less the earlier.
    const hi: Civil = .of(if (back) t[1] else t[0]);
    const lo: Civil = .of(if (back) t[0] else t[1]);
    var tod = hi.tod - lo.tod;
    var d = hi.d - lo.d;
    var m = (hi.y * 12 + hi.m) - (lo.y * 12 + lo.m);
    if (tod < 0) {
        tod += usecs_per_day;
        d -= 1;
    }
    // (Of local times a change of the clocks put out of order, at most
    // a day.)
    while (d < 0) {
        d += calendar.daysInMonth(lo.y, @intCast(lo.m));
        m -= 1;
    }
    const s: i64 = if (back) -1 else 1;
    ivinput.resultInterval(ctx, .{ .months = @intCast(s * m), .days = @intCast(s * d), .time = s * tod });
}

/// age(timestamp): from it to today's midnight.
fn ageNow(ctx: *Context, argv: []*Mem) void {
    var today: Mem = .{ .db = api.contextDbHandle(ctx) };
    defer @import("../../vdbe/mem.zig").release(&today);
    var buf: Buf = undefined;
    const z = datetime.formatTimestamp(localToday(ctx), &buf);
    @import("../../vdbe/mem.zig").setStr(&today, z, vi.ENC.UTF8, .static) catch return api.resultErrorNomem(ctx);
    var two = [2]*Mem{ &today, argv[0] };
    ageFunc(ctx, &two, false);
}

/// The midnight the session's day began with, a local time.
fn localToday(ctx: *Context) i64 {
    const local = timezone.toLocal(timezone.session(api.contextDbHandle(ctx)), stmtNow(ctx));
    return @divFloor(local, usecs_per_day) * usecs_per_day;
}

const Civil = struct {
    y: i64,
    m: i64,
    d: i64,
    tod: i64,

    fn of(t: i64) Civil {
        const days = @divFloor(t, usecs_per_day);
        const y, const m, const d = calendar.civilFromDays(days);
        return .{ .y = y, .m = m, .d = d, .tod = t - days * usecs_per_day };
    }
};

/// x AT TIME ZONE zone of a timetz (timetz_zone(), timetz_izone()): a
/// zone's offset is the one it has now.
fn timetzAtFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const at = dtfuncs.zoneArg(ctx, argv[0]) orelse return;
    timetzTo(ctx, argv[1], @divTrunc(at.at(stmtNow(ctx), false), usecs_per_sec));
}

fn timetzLocalFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.isNull(argv[0])) return api.resultNull(ctx);
    timetzTo(ctx, argv[0], timezone.offsetAt(timezone.session(api.contextDbHandle(ctx)), stmtNow(ctx)));
}

fn timetzTo(ctx: *Context, m: *Mem, east: i64) void {
    const raw = dfunc.text(ctx, m) orelse return;
    const us, const from = pgdt.parseTimeTz(raw) catch return badTime(ctx, "time with time zone", raw);
    var buf: Buf = undefined;
    api.resultText(ctx, pgdt.formatTimeTz(@mod(us + (east - from) * usecs_per_sec, usecs_per_day), east, &buf), .transient);
}

fn badTime(ctx: *Context, type_name: []const u8, raw: []const u8) void {
    var buf: [160]u8 = undefined;
    api.resultErrorState(ctx, .of("22007"), std.fmt.bufPrint(&buf, "invalid input syntax for type {s}: \"{s}\"", .{ type_name, raw[0..@min(raw.len, 64)] }) catch "invalid input syntax");
}

// ============================================================== extract

/// What extract() gives: a number of `scale` digits after the point
/// (in units of 10^-scale), an infinity, NULL.
const Part = union(enum) {
    num: struct { v: i128, scale: u8 = 0 },
    /// A Julian date: `rem` microseconds of `day`.
    julian: struct { day: i64, rem: i64 },
    inf: bool,
    none,
};

/// extract(unit from x) (`numeric`) and date_part(unit, x) of a date,
/// time, timetz, timestamp (the fourth argument: formatting.Kind) or, as
/// xq_pg_tz_part(), a timestamptz.
fn partFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv[0..2])) return api.resultNull(ctx);
    const raw_unit = dfunc.text(ctx, argv[0]) orelse return;
    const numeric = api.valueInt64(argv[2]) != 0;
    const kind: formatting.Kind = if (argv.len > 3) .fromArg(argv, 3) else .timestamptz;
    var ubuf: [64]u8 = undefined;
    const lower = std.ascii.lowerString(&ubuf, raw_unit[0..@min(raw_unit.len, ubuf.len)]);
    const raw = dfunc.text(ctx, argv[1]) orelse return;
    const p = switch (kind) {
        .time, .timetz => timePart(ctx, lower, raw, kind == .timetz),
        else => momentPart(ctx, lower, raw, kind, numeric),
    } orelse return;
    resultPart(ctx, p, numeric);
}

fn unitError(ctx: *Context, lower: []const u8, type_name: []const u8, known: bool) ?Part {
    dtfuncs.unitError(ctx, lower, type_name, known);
    return null;
}

/// time_part_common(), timetz_part_common().
fn timePart(ctx: *Context, lower: []const u8, raw: []const u8, tz: bool) ?Part {
    const type_name = if (tz) "time with time zone" else "time without time zone";
    var us: i64 = undefined;
    var east: i64 = 0;
    const read_ok = if (tz) blk: {
        us, east = pgdt.parseTimeTz(raw) catch break :blk false;
        break :blk true;
    } else blk: {
        us = pgdt.parseTime(raw) catch break :blk false;
        break :blk true;
    };
    if (!read_ok) {
        badTime(ctx, if (tz) type_name else "time", raw);
        return null;
    }
    if (std.mem.eql(u8, lower, "epoch")) return .{ .num = .{ .v = us - east * usecs_per_sec, .scale = 6 } };
    const u = ivinput.unitOf(lower) orelse return unitError(ctx, lower, type_name, false);
    if (timeOfPart(u, us)) |p| return p;
    if (tz) if (zonePart(u, east)) |p| return p;
    return unitError(ctx, lower, type_name, u != .ago);
}

/// The parts of a time of day.
fn timeOfPart(u: ivinput.Unit, us: i64) ?Part {
    return switch (u) {
        .microsecond => .{ .num = .{ .v = @mod(us, 60 * usecs_per_sec) } },
        .millisecond => .{ .num = .{ .v = @mod(us, 60 * usecs_per_sec), .scale = 3 } },
        .second => .{ .num = .{ .v = @mod(us, 60 * usecs_per_sec), .scale = 6 } },
        .minute => .{ .num = .{ .v = @mod(@divTrunc(us, 60 * usecs_per_sec), 60) } },
        .hour => .{ .num = .{ .v = @divTrunc(us, 3600 * usecs_per_sec) } },
        else => null,
    };
}

fn zonePart(u: ivinput.Unit, east: i64) ?Part {
    return switch (u) {
        .tz => .{ .num = .{ .v = east } },
        .tz_hour => .{ .num = .{ .v = @divTrunc(east, 3600) } },
        .tz_minute => .{ .num = .{ .v = @divTrunc(@rem(east, 3600), 60) } },
        else => null,
    };
}

/// extract_date(), timestamp_part_common(), timestamptz_part_common().
/// date_part() of a date is that of its timestamp.
fn momentPart(ctx: *Context, lower: []const u8, raw: []const u8, kind: formatting.Kind, numeric: bool) ?Part {
    const as_date = kind == .date and numeric;
    const type_name = switch (kind) {
        .timestamptz => "timestamp with time zone",
        .date => if (numeric) "date" else "timestamp without time zone",
        else => "timestamp without time zone",
    };
    const t: i64 = if (kind == .date) blk: {
        const d = pgdt.parseDate(raw) catch {
            badTime(ctx, "date", raw);
            return null;
        };
        // (A date is not always in the range of a timestamp.)
        break :blk if (datetime.isFinite(d)) d * usecs_per_day else d;
    } else datetime.parseTimestamp(raw, kind == .timestamptz) catch {
        dtfuncs.badTimestamp(ctx, raw);
        return null;
    };
    const epoch = std.mem.eql(u8, lower, "epoch");
    const u: ivinput.Unit = if (epoch) .ago else ivinput.unitOf(lower) orelse return unitError(ctx, lower, type_name, false);
    if (!epoch) switch (u) {
        .ago => return unitError(ctx, lower, type_name, false),
        .tz, .tz_hour, .tz_minute => if (kind != .timestamptz) return unitError(ctx, lower, type_name, true),
        .microsecond, .millisecond, .second, .minute, .hour => if (as_date) return unitError(ctx, lower, type_name, true),
        else => {},
    };
    if (!datetime.isFinite(t)) {
        const neg = t == datetime.neg_infinity;
        if (epoch) return .{ .inf = neg };
        return switch (u) {
            .year, .decade, .century, .millennium, .julian, .isoyear => .{ .inf = neg },
            else => .none,
        };
    }
    if (epoch) return if (as_date) .{ .num = .{ .v = @divExact(t, usecs_per_sec) } } else .{ .num = .{ .v = t, .scale = 6 } };
    var local = t;
    if (kind == .timestamptz) {
        const east = timezone.offsetAt(timezone.session(api.contextDbHandle(ctx)), t);
        if (zonePart(u, east)) |p| return p;
        local += east * usecs_per_sec;
    }
    const c: Civil = .of(local);
    if (timeOfPart(u, c.tod)) |p| return p;
    const days = @divFloor(local, usecs_per_day);
    // Years count without a year 0.
    const y = if (c.y > 0) c.y else c.y - 1;
    return switch (u) {
        .julian => if (as_date) .{ .num = .{ .v = days + unix_julian } } else .{ .julian = .{ .day = days + unix_julian, .rem = c.tod } },
        .dow => .{ .num = .{ .v = @mod(days + 4, 7) } },
        .isodow => .{ .num = .{ .v = @mod(days + 3, 7) + 1 } },
        .doy => .{ .num = .{ .v = days - calendar.daysFromCivil(c.y, 1, 1) + 1 } },
        .day => .{ .num = .{ .v = c.d } },
        .month => .{ .num = .{ .v = c.m } },
        .quarter => .{ .num = .{ .v = @divTrunc(c.m - 1, 3) + 1 } },
        .week => .{ .num = .{ .v = isoWeek(days)[1] } },
        .isoyear => blk: {
            const iy = isoWeek(days)[0];
            break :blk .{ .num = .{ .v = if (iy > 0) iy else iy - 1 } };
        },
        .year => .{ .num = .{ .v = y } },
        .decade => .{ .num = .{ .v = @divFloor(c.y, 10) } },
        .century => .{ .num = .{ .v = if (y > 0) @divTrunc(y + 99, 100) else @divTrunc(y - 99, 100) } },
        .millennium => .{ .num = .{ .v = if (y > 0) @divTrunc(y + 999, 1000) else @divTrunc(y - 999, 1000) } },
        else => unreachable,
    };
}

/// The Julian day of 1970-01-01.
const unix_julian = 2440588;

/// The ISO year (counting a year 0) and week of a day.
fn isoWeek(days: i64) struct { i64, i64 } {
    // The Thursday of the week is of its year.
    const thu = days - @mod(days + 3, 7) + 3;
    const y = calendar.civilFromDays(thu)[0];
    return .{ y, @divTrunc(thu - calendar.daysFromCivil(y, 1, 1), 7) + 1 };
}

fn resultPart(ctx: *Context, p: Part, numeric: bool) void {
    if (p == .none) return api.resultNull(ctx);
    if (!numeric) return api.resultDouble(ctx, switch (p) {
        .none => unreachable,
        .inf => |neg| if (neg) -std.math.inf(f64) else std.math.inf(f64),
        .num => |n| @as(f64, @floatFromInt(n.v)) / ([_]f64{ 1, 0, 0, 1e3, 0, 0, 1e6 })[n.scale],
        .julian => |j| @as(f64, @floatFromInt(j.day)) + @as(f64, @floatFromInt(j.rem)) / @as(f64, usecs_per_day),
    });
    var arena: std.heap.ArenaAllocator = .init(dfunc.gpa(ctx));
    defer arena.deinit();
    const a = arena.allocator();
    const k = numericKey(a, p) catch return api.resultErrorNomem(ctx);
    api.resultBlob(ctx, k, .transient);
}

fn numericKey(a: std.mem.Allocator, p: Part) decimal.Error![]u8 {
    var buf: [64]u8 = undefined;
    const d = switch (p) {
        .none => unreachable,
        .inf => |neg| try decimal.parse(a, if (neg) "-Infinity" else "Infinity"),
        .num => |n| blk: {
            const abs = @abs(n.v);
            const sign = if (n.v < 0) "-" else "";
            const pow: u128 = ([_]u128{ 1, 0, 0, 1000, 0, 0, 1_000_000 })[n.scale];
            break :blk try decimal.parse(a, (if (n.scale == 0)
                std.fmt.bufPrint(&buf, "{s}{d}", .{ sign, abs })
            else
                std.fmt.bufPrint(&buf, "{s}{d}.{d:0>[3]}", .{ sign, abs / pow, abs % pow, @as(usize, n.scale) })) catch unreachable);
        },
        // The day plus the quotient of two integers, as numeric computes
        // it.
        .julian => |j| try decimal.add(a, try decimal.fromInt(a, j.day), try decimal.div(a, try decimal.fromInt(a, j.rem), try decimal.fromInt(a, usecs_per_day))),
    };
    return decimal.key(a, d, true);
}

// =========================================================== formatting

fn toCharFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const t = tzArg(ctx, argv[0]) orelse return;
    const fmt = dfunc.text(ctx, argv[1]) orelse return;
    if (fmt.len == 0 or !datetime.isFinite(t)) return api.resultNull(ctx);
    var c = formatting.begin(ctx);
    defer c.arena.deinit();
    const z = blk: {
        const tmpl = formatting.template(&c, fmt, .dt) catch |err| break :blk err;
        const zone = timezone.session(api.contextDbHandle(ctx)) orelse break :blk dtformat.timestampToChar(c.a(), t, true, tmpl, &c.diag);
        const x = zone.typeAt(@divFloor(t, usecs_per_sec));
        break :blk dtformat.timestampToCharIn(c.a(), t + @as(i64, x.off) * usecs_per_sec, .{ .abbr = x.abbr, .off = x.off }, tmpl, &c.diag);
    } catch |err| return formatting.report(&c, err);
    api.resultText(ctx, z, .transient);
}

/// to_timestamp(text, template): without a zone in the text, its local
/// time.
fn toTimestampFunc(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const in = dfunc.text(ctx, argv[0]) orelse return;
    const fmt = dfunc.text(ctx, argv[1]) orelse return;
    var c = formatting.begin(ctx);
    defer c.arena.deinit();
    const Offsets = struct {
        db: *Sqlite3,

        pub fn offsetOf(o: @This(), abbr: []const u8, local: i64) error{OutOfMemory}!?i64 {
            if (abbr.len > 0) return timezone.abbreviation(o.db, abbr, local);
            const z = timezone.session(o.db) orelse return 0;
            return z.typeOfLocal(@divFloor(local, usecs_per_sec)).off;
        }
    };
    const db = api.contextDbHandle(ctx);
    const t = blk: {
        const tmpl = formatting.template(&c, fmt, .dt) catch |err| break :blk err;
        break :blk dtformat.toTimestampIn(c.a(), timezone.session(db), Offsets{ .db = db }, in, tmpl, &c.diag);
    } catch |err| return formatting.report(&c, err);
    resultTs(ctx, t);
}

// ========================================================= constructors

/// The integer of argument `m`.
fn intArg(ctx: *Context, m: *Mem) ?i64 {
    const v = switch (api.valueType(m)) {
        vi.SQLITE_INTEGER => api.valueInt64(m),
        vi.SQLITE_FLOAT => blk: {
            const f = @round(api.valueDouble(m));
            break :blk if (@abs(f) < 1 << 40) @as(i64, @intFromFloat(f)) else 1 << 40;
        },
        else => blk: {
            const z = std.mem.trim(u8, dfunc.text(ctx, m) orelse return null, " \t\r\n");
            break :blk std.fmt.parseInt(i64, z, 10) catch {
                var buf: [128]u8 = undefined;
                api.resultErrorState(ctx, .of("22P02"), std.fmt.bufPrint(&buf, "invalid input syntax for type integer: \"{s}\"", .{z[0..@min(z.len, 64)]}) catch "invalid input syntax for type integer");
                return null;
            };
        },
    };
    if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) {
        api.resultErrorState(ctx, .of("22003"), "integer out of range");
        return null;
    }
    return v;
}

fn failFmt(ctx: *Context, comptime state: *const [5]u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [200]u8 = undefined;
    api.resultErrorState(ctx, .of(state), std.fmt.bufPrint(&buf, fmt, args) catch "date/time field value out of range");
}

/// The day of year `y` (BC below 0), month `m` and day `d`; null after
/// making the error the result.
fn dayOf(ctx: *Context, y: i64, m: i64, d: i64) ?i64 {
    const year = if (y < 0) y + 1 else y;
    if (y == 0 or m < 1 or m > 12 or d < 1 or d > calendar.daysInMonth(year, @intCast(m))) {
        failFmt(ctx, "22008", "date field value out of range: {d}-{d:0>2}-{d:0>2}", .{ y, Pad{ .v = m }, Pad{ .v = d } });
        return null;
    }
    return calendar.daysFromCivil(year, m, d);
}

/// A number as printf()'s %02d writes it.
const Pad = struct {
    v: i64,

    pub fn formatNumber(p: Pad, w: *std.Io.Writer, _: std.fmt.Number) std.Io.Writer.Error!void {
        if (p.v < 0) return w.print("-{d}", .{@abs(p.v)});
        return w.print("{d:0>2}", .{@as(u64, @intCast(p.v))});
    }
};

fn makeDate(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const y = intArg(ctx, argv[0]) orelse return;
    const m = intArg(ctx, argv[1]) orelse return;
    const d = intArg(ctx, argv[2]) orelse return;
    const days = pgdt.checkDate(dayOf(ctx, y, m, d) orelse return) catch
        return failFmt(ctx, "22008", "date out of range: {d}-{d}-{d}", .{ y, Pad{ .v = m }, Pad{ .v = d } });
    var buf: Buf = undefined;
    api.resultText(ctx, datetime.formatDate(days, &buf), .transient);
}

/// The time of day of the arguments hour, minute and second
/// (float_time_overflows()); null after making the error the result.
fn todOf(ctx: *Context, argv: []*Mem) ?i64 {
    const h = intArg(ctx, argv[0]) orelse return null;
    const m = intArg(ctx, argv[1]) orelse return null;
    const s = secondsArg(ctx, argv[2]) orelse return null;
    if (h >= 0 and h <= 24 and m >= 0 and m <= 59 and s >= 0) {
        const us = @round(s * 1e6);
        if (us >= 0 and us <= 60 * 1e6) {
            const t = (h * 60 + m) * 60 * usecs_per_sec + @as(i64, @intFromFloat(us));
            if (t <= usecs_per_day) return t;
        }
    }
    var buf: [64]u8 = undefined;
    failFmt(ctx, "22008", "time field value out of range: {d}:{d}:{s}", .{ h, Pad{ .v = m }, secondsText(&buf, s) });
    return null;
}

/// Seconds as printf()'s %02g writes them.
fn secondsText(buf: *[64]u8, s: f64) []const u8 {
    if (std.math.isNan(s)) return "NaN";
    const t = @import("../valuetext.zig").floatText(buf, s, true);
    return if (t.len == 1) std.fmt.bufPrint(buf[60..], "0{c}", .{t[0]}) catch unreachable else t;
}

fn secondsArg(ctx: *Context, m: *Mem) ?f64 {
    switch (api.valueType(m)) {
        vi.SQLITE_INTEGER, vi.SQLITE_FLOAT => return api.valueDouble(m),
        vi.SQLITE_BLOB => {
            var arena: std.heap.ArenaAllocator = .init(dfunc.gpa(ctx));
            defer arena.deinit();
            const d = @import("../decimal_sql.zig").numArg(ctx, arena.allocator(), m) orelse return null;
            return decimal.toFloat(arena.allocator(), d) catch {
                api.resultErrorNomem(ctx);
                return null;
            };
        },
        else => {
            const z = dfunc.text(ctx, m) orelse return null;
            return array.parseFloat(std.mem.trim(u8, z, " \t\r\n")) orelse {
                failFmt(ctx, "22P02", "invalid input syntax for type double precision: \"{s}\"", .{z[0..@min(z.len, 64)]});
                return null;
            };
        },
    }
}

/// timetz_pl_interval() ...: the time of day moved, the offset kept.
fn timetzAddFunc(ctx: *Context, argv: []*Mem, comptime at: usize, comptime minus: bool) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const us, const east = timetzArg(ctx, argv[at]) orelse return;
    const iv = datetime.intervalArg(ctx, argv[1 - at]) orelse return;
    if (!iv.isFinite()) return api.resultErrorState(ctx, .of("22008"), if (minus) "cannot subtract infinite interval from time" else "cannot add infinite interval to time");
    const d = @mod(iv.time, usecs_per_day);
    var buf: Buf = undefined;
    api.resultText(ctx, pgdt.formatTimeTz(@mod(if (minus) us - d else us + d, usecs_per_day), east, &buf), .transient);
}

fn timetzArg(ctx: *Context, m: *Mem) ?struct { i64, i64 } {
    const raw = dfunc.text(ctx, m) orelse return null;
    const us, const east = pgdt.parseTimeTz(raw) catch {
        failFmt(ctx, "22007", "invalid input syntax for type time with time zone: \"{s}\"", .{raw[0..@min(raw.len, 128)]});
        return null;
    };
    return .{ us, east };
}

/// datetimetz_timestamptz(): the time `t` of date `d` at its offset.
fn dateTimetzFunc(ctx: *Context, argv: []*Mem, comptime at: usize) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const raw = dfunc.text(ctx, argv[at]) orelse return;
    const us, const east = timetzArg(ctx, argv[1 - at]) orelse return;
    const day = datetime.parseTimestamp(raw, false) catch return dtfuncs.badTimestamp(ctx, raw);
    if (!datetime.isFinite(day)) return resultTs(ctx, day);
    resultTs(ctx, pgdt.checkTimestamp(day +| us -| east * usecs_per_sec));
}

/// A time's text: 24:00:00 its own.
fn timeText(t: i64, buf: *Buf) []const u8 {
    return if (t == usecs_per_day) "24:00:00" else datetime.formatTime(t, buf);
}

fn makeTime(ctx: *Context, argv: []*Mem) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const t = todOf(ctx, argv) orelse return;
    var buf: Buf = undefined;
    api.resultText(ctx, timeText(t, &buf), .transient);
}

fn makeTimestamp(ctx: *Context, argv: []*Mem, comptime tz: bool) void {
    if (dfunc.anyNull(argv)) return api.resultNull(ctx);
    const y = intArg(ctx, argv[0]) orelse return;
    const m = intArg(ctx, argv[1]) orelse return;
    const d = intArg(ctx, argv[2]) orelse return;
    const day = dayOf(ctx, y, m, d) orelse return;
    const tod = todOf(ctx, argv[3..6]) orelse return;
    const local = day *| usecs_per_day +| tod;
    const fits = if (tz) finiteLocal(local) else pgdt.checkTimestamp(local);
    if (!datetime.isFinite(local) or std.meta.isError(fits)) {
        var buf: [64]u8 = undefined;
        const z = secondsText(&buf, secondsArg(ctx, argv[5]) orelse return);
        return failFmt(ctx, "22008", "timestamp out of range: {d}-{d}-{d} {d}:{d}:{s}", .{ y, Pad{ .v = m }, Pad{ .v = d }, intArg(ctx, argv[3]) orelse return, Pad{ .v = intArg(ctx, argv[4]) orelse return }, z });
    }
    if (!tz) return resultTs(ctx, pgdt.checkTimestamp(local));
    const db = api.contextDbHandle(ctx);
    const at: ?dtfuncs.At = if (argv.len == 7) makeZone(ctx, db, argv[6], local) orelse return else if (timezone.session(db)) |z| .{ .zone = z } else null;
    resultTs(ctx, if (at) |z| z.convert(local, false) else pgdt.checkTimestamp(local));
}

/// parse_sane_timezone(): a numeric zone has its sign, and it is ISO
/// 8601's (east positive).
fn makeZone(ctx: *Context, db: *Sqlite3, m: *Mem, local: i64) ?dtfuncs.At {
    const z = dfunc.text(ctx, m) orelse return null;
    if (z.len > 0 and std.ascii.isDigit(z[0])) {
        var buf: [160]u8 = undefined;
        api.resultErrorFields(ctx, .of("22023"), .{
            .message = std.fmt.bufPrint(&buf, "invalid input syntax for type numeric time zone: \"{s}\"", .{z[0..@min(z.len, 64)]}) catch unreachable,
            .hint = "Numeric time zones must have \"-\" or \"+\" as first character.",
        });
        return null;
    }
    if (z.len > 0 and (z[0] == '+' or z[0] == '-')) {
        if (pgdt.parseOffset(z)) |east| return .{ .offset = east * usecs_per_sec } else |err| if (err == error.ZoneRange) {
            failFmt(ctx, "22023", "numeric time zone \"{s}\" out of range", .{z[0..@min(z.len, 64)]});
            return null;
        }
    }
    const abbr = timezone.abbreviation(db, z, local) catch {
        api.resultErrorNomem(ctx);
        return null;
    };
    if (abbr) |east| return .{ .offset = east * usecs_per_sec };
    return dtfuncs.zoneArg(ctx, m);
}

//! The time zones a PostgreSQL session knows, by name: what SET TIME
//! ZONE, AT TIME ZONE and a literal's zone name.
//!
//! A name is looked up as pg_tzset() does: a zone of the IANA database
//! (any case), else a POSIX string (`EST5EDT`, `<+09>-9`). The zones come
//! from the system's TZif files ($TZDIR, else /usr/share/zoneinfo), so
//! that an update of the system's database counts, and where it has none
//! (WebAssembly, Windows, a minimal container) from the table in the
//! binary (pkg/datetime's tzdata.zig). A name that is in neither is an
//! error of the caller's, never UTC.
//!
//! An abbreviation (KST, EST) is what it is in the session's zone, else
//! one of PostgreSQL's default list (dtformat.zig), as
//! DecodeTimezoneAbbrev() looks them up.
//!
//! The zones looked up stay with the connection (State.zones), as
//! PostgreSQL keeps them.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const platform = @import("../../util/platform.zig");
const datetime = @import("datetime");
const dtformat = @import("dtformat.zig");
const tz = datetime.tz;

pub const Zone = tz.Zone;
const Allocator = std.mem.Allocator;
const Oom = error{OutOfMemory};
const Sqlite3 = int.Sqlite3;

/// The zones a connection looked up, by their name in upper case.
const Zones = std.StringHashMapUnmanaged(*Zone);

/// Release State.zones.
pub fn free(gpa: Allocator, p: *anyopaque) void {
    const zones: *Zones = @ptrCast(@alignCast(p));
    var it = zones.iterator();
    while (it.next()) |e| {
        gpa.free(e.key_ptr.*);
        e.value_ptr.*.destroy(gpa);
    }
    zones.deinit(gpa);
    gpa.destroy(zones);
}

/// The longest name (TZ_STRLEN_MAX).
const max_name = 255;

/// The zone called `name`, kept with `st` until the connection closes;
/// null if there is none.
pub fn find(gpa: Allocator, st: anytype, name: []const u8) Oom!?*const Zone {
    if (name.len == 0 or name.len > max_name) return null;
    var ubuf: [max_name]u8 = undefined;
    const upper = std.ascii.upperString(&ubuf, name);
    const zones: *Zones = if (st.zones) |p| @ptrCast(@alignCast(p)) else blk: {
        const z = try gpa.create(Zones);
        z.* = .empty;
        st.zones = z;
        st.zones_free = free;
        break :blk z;
    };
    if (zones.get(upper)) |z| return z;
    try zones.ensureUnusedCapacity(gpa, 1);
    const key = try gpa.dupe(u8, upper);
    errdefer gpa.free(key);
    const zone = try load(gpa, name) orelse try tz.posix(gpa, upper) orelse {
        gpa.free(key);
        return null;
    };
    zones.putAssumeCapacity(key, zone);
    return zone;
}

/// The zone SET TIME ZONE makes of a number of hours or an interval:
/// `off` seconds east of UTC.
pub fn ofOffset(gpa: Allocator, st: anytype, off: i64) Oom!?*const Zone {
    const z = try tz.ofOffset(gpa, off) orelse return null;
    defer z.destroy(gpa);
    return find(gpa, st, z.name);
}

/// The zone of the database called `name`: the system's file, else the
/// binary's table (which also says how the name is written).
pub fn load(gpa: Allocator, name: []const u8) Oom!?*Zone {
    if (!safe(name)) return null;
    const own = try datetime.tzdata.find(gpa, name);
    const canon = if (own) |z| z.name else name;
    const file = try system(gpa, canon) orelse return own;
    if (own) |z| z.destroy(gpa);
    return file;
}

/// Whether `name` can be a zone's, and so a path below the zoneinfo
/// directory: no `.` (and so no `..`), no empty part.
fn safe(name: []const u8) bool {
    if (name[0] == '/' or name[name.len - 1] == '/' or name[0] == '-') return false;
    for (name, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '+', '-' => {},
        '/' => if (name[i - 1] == '/') return false,
        else => return false,
    };
    return true;
}

/// The system's zone `name`.
fn system(gpa: Allocator, name: []const u8) Oom!?*Zone {
    const dir = if (platform.getenv("TZDIR")) |d| std.mem.span(d) else "";
    var buf: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ if (dir.len > 0) dir else "/usr/share/zoneinfo", name }, 0) catch return null;
    const bytes = try platform.readFile(gpa, path, 1 << 20) orelse return null;
    defer gpa.free(bytes);
    return tz.parse(gpa, name, bytes);
}

/// The zone of `db`'s session, null for UTC.
pub fn session(db: *const Sqlite3) ?*const Zone {
    return db.xq.postgres.zone;
}

/// The offset of `db`'s session at `t` (microseconds since 1970 in UTC),
/// seconds east of UTC.
pub fn offsetAt(zone: ?*const Zone, t: i64) i64 {
    const z = zone orelse return 0;
    return z.typeAt(@divFloor(t, std.time.us_per_s)).off;
}

/// `t` in UTC as the clocks of `zone` show it.
pub fn toLocal(zone: ?*const Zone, t: i64) i64 {
    if (!datetime.pg.isFinite(t)) return t;
    return t + offsetAt(zone, t) * std.time.us_per_s;
}

/// Local time `t` of `zone` in UTC, a gap and a repeated hour as
/// PostgreSQL reads them; the caller checks its range.
pub fn toUtc(zone: ?*const Zone, t: i64) i64 {
    if (!datetime.pg.isFinite(t)) return t;
    const z = zone orelse return t;
    return t - @as(i64, z.typeOfLocal(@divFloor(t, std.time.us_per_s)).off) * std.time.us_per_s;
}

/// The abbreviation `name` of a literal at local time `local`
/// (DetermineTimeZoneAbbrevOffset()): the session's zone's own first,
/// then the default list's, which for some (MSK) is what a zone meant by
/// it at that time; null if it is none.
pub fn abbreviation(db: *Sqlite3, name: []const u8, local: i64) Oom!?i64 {
    const secs = @divFloor(local, std.time.us_per_s);
    const near = struct {
        fn f(z: *const Zone, n: []const u8, t: i64) ?i64 {
            const x = z.abbreviation(n, t - z.typeOfLocal(t).off) orelse return null;
            return x.off;
        }
    }.f;
    if (session(db)) |z| if (near(z, name, secs)) |o| return o;
    if (dtformat.abbrevZone(name)) |zone| {
        if (try find(db.gpa, &db.xq.postgres, zone)) |z| {
            return near(z, name, secs) orelse z.typeOfLocal(secs).off;
        }
    }
    return if (dtformat.zoneAbbrev(name)) |o| o else null;
}

/// Whether `db`'s session has a zone of an ownAbbreviation().
pub fn hasOwnAbbreviations(db: *const Sqlite3, now: i64) bool {
    const z = session(db) orelse return false;
    for (z.types) |*t| if (ownAbbreviation(db, t.abbr, now) != null) return true;
    return false;
}

/// The POSIX string of ownAbbreviation() `name` (PST in Asia/Manila:
/// `<PST>-08:00:00`), in `buf`; null if it has none.
pub fn ownAsPosix(db: *const Sqlite3, name: []const u8, now: i64, buf: *[64]u8) ?[]const u8 {
    const off = ownAbbreviation(db, name, now) orelse return null;
    const s = @abs(off);
    return std.fmt.bufPrint(buf, "<{s}>{s}{d:0>2}:{d:0>2}:{d:0>2}", .{ name, if (off > 0) "-" else "+", s / 3600, s / 60 % 60, s % 60 }) catch null;
}

/// The offset of abbreviation `name` of the default list in `db`'s
/// session, where that is another than the list's (PST in Asia/Manila);
/// `now` in seconds since 1970.
pub fn ownAbbreviation(db: *const Sqlite3, name: []const u8, now: i64) ?i64 {
    const z = session(db) orelse return null;
    const x = z.abbreviation(name, now) orelse return null;
    const listed = dtformat.zoneAbbrev(name) orelse return null;
    return if (x.off != listed) x.off else null;
}

test safe {
    const t = std.testing;
    for ([_][]const u8{ "Asia/Seoul", "Etc/GMT+5", "GB-Eire", "America/Port-au-Prince" }) |z| try t.expect(safe(z));
    for ([_][]const u8{ "/etc/passwd", "../etc", "a/../b", "a//b", "a/", "-a", "a\x00b", "a b", ".a" }) |z| try t.expect(!safe(z));
}

//! The PostgreSQL session of a connection (dialect.ConnState.postgres):
//! the run-time parameters SET changes (search_path and the few others
//! session.zig knows), and the last snapshot of the system catalogs
//! (pgcatalog.zig). Values are owned by the connection's allocator.

const std = @import("std");

/// search_path as PostgreSQL's default shows it.
pub const default_search_path = "\"$user\", public";

/// The role $user stands for in search_path (current_user).
pub const user = "postgres";

/// The PostgreSQL release the dialect follows: server_version,
/// server_version_num, version() and the wire server's ParameterStatus.
pub const release = "18.6";
pub const server_version = release ++ " (xqlite)";
pub const server_version_num = "180006";

pub const IntervalStyle = @import("datetime").interval.Style;
pub const NoticeLevel = @import("../../sql/sqlite_int.zig").Notice.Level;

/// A parameter changed in a transaction (PostgreSQL's GUC stack, one
/// level): its value before the transaction, which a rollback gives back,
/// and the value a commit leaves: that of the last SET, not a SET LOCAL
/// (null: the default or the startup value).
pub const Saved = struct {
    orig: ?[]u8,
    commit: ?[]u8,

    pub fn setCommit(e: *Saved, gpa: std.mem.Allocator, value: ?[]const u8) error{OutOfMemory}!void {
        const copy: ?[]u8 = if (value) |v| try gpa.dupe(u8, v) else null;
        if (e.commit) |old| gpa.free(old);
        e.commit = copy;
    }

    fn deinit(e: *Saved, gpa: std.mem.Allocator) void {
        if (e.orig) |v| gpa.free(v);
        if (e.commit) |v| gpa.free(v);
    }
};

/// The OIDs of tables and views by "database\x00name" (owned), of the
/// schemas of `stamp`.
pub const RelationOids = struct {
    stamp: u64 = 0,
    map: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn clear(r: *RelationOids, gpa: std.mem.Allocator) void {
        var it = r.map.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        r.map.clearRetainingCapacity();
    }
};

/// The characteristics of a transaction (txn.zig).
pub const Tx = struct {
    isolation: @import("../../sql/command.zig").Command.Isolation = .read_committed,
    read_only: bool = false,
    deferrable: bool = false,
    /// LOCK TABLE ... IN SHARE MODE: what it read stays as it is.
    pinned: bool = false,
};

/// A parameter before a change in a savepoint, which ROLLBACK TO gives
/// back: its value then and the one a commit would leave (Saved.commit).
const Undo = struct {
    /// The savepoints open at the change.
    depth: u32,
    name: []u8,
    now: ?[]u8,
    commit: ?[]u8,

    pub fn deinit(u: *Undo, gpa: std.mem.Allocator) void {
        gpa.free(u.name);
        if (u.now) |z| gpa.free(z);
        if (u.commit) |z| gpa.free(z);
    }
};

const timeout = @import("timeout.zig");

pub const State = struct {
    /// The open transaction's characteristics; null outside one.
    tx: ?Tx = null,
    /// The changes of parameters in the open savepoints, in order.
    undo: std.ArrayList(Undo) = .empty,
    /// Parameters set in this session, by name (lower case), as SHOW
    /// prints them; a parameter not here has its default.
    params: std.StringHashMapUnmanaged([]u8) = .empty,
    /// The values RESET goes back to instead of the default: those the
    /// client's startup packet gave (the wire server's setStartup()).
    reset_values: std.StringHashMapUnmanaged([]u8) = .empty,
    /// The catalogs' snapshot kept for the next statement (a
    /// *pgcatalog.Snapshot), and what releases it.
    catalog: ?*anyopaque = null,
    catalog_free: ?*const fn (gpa: std.mem.Allocator, p: *anyopaque) void = null,
    /// The OIDs of the tables described last (pgcatalog.relationOid()).
    relation_oids: RelationOids = .{},
    /// The regular expressions compiled last (a *regexp.Cache: the
    /// patterns that are no constant), and what releases them.
    regex_cache: ?*anyopaque = null,
    regex_cache_free: ?*const fn (gpa: std.mem.Allocator, p: *anyopaque) void = null,
    /// The connection's owner carries the data of COPY FROM STDIN and TO
    /// STDOUT (Db.carryCopies()).
    carries_copies: bool = false,
    /// The statements of PREPARE (a *commands.Statements), and what
    /// releases them.
    prepared: ?*anyopaque = null,
    prepared_free: ?*const fn (gpa: std.mem.Allocator, p: *anyopaque) void = null,
    /// The cursors of DECLARE (a *cursor.Cursors), and what releases them.
    cursors: ?*anyopaque = null,
    cursors_free: ?*const fn (gpa: std.mem.Allocator, p: *anyopaque) void = null,
    /// The rows MERGE and the data-modifying statements of WITH keep
    /// while they run (a *rows.Store), and what releases them.
    dml_rows: ?*anyopaque = null,
    dml_rows_free: ?*const fn (gpa: std.mem.Allocator, p: *anyopaque) void = null,
    /// The temporary functions (tempfunc.zig), and the DETAIL of the
    /// unique violation the last call of one caught.
    functions: std.StringHashMapUnmanaged([]u8) = .empty,
    caught: ?[]u8 = null,
    /// The DO blocks running, one in another (plpgsql.zig).
    do_depth: u32 = 0,
    /// uuidv7()'s clock (pkg/uuid's Clock: each time is later than the
    /// last, so the session's uuids are in order).
    uuidv7_clock: @import("uuid").Clock = .{},
    /// random()'s PRNG (mathfuncs.zig: pg_prng.c's xoroshiro128** state),
    /// null until the first random() or setseed().
    prng: ?[2]u64 = null,
    /// The parameters the dialect reads, as values kept with their text
    /// (refresh(), from the text session.zig checked and stored as SHOW
    /// prints it). IntervalStyle: what the value display and
    /// xq_pg_iv_out() write intervals in.
    interval_style: IntervalStyle = .postgres,
    /// standard_conforming_strings: off, '...' strings take backslash
    /// escapes (the lexer's: driver.Options).
    standard_strings: bool = true,
    /// TimeZone: what a timestamptz is read and shown in, null for UTC
    /// (timezone.zig; one of `zones`).
    zone: ?*const @import("datetime").tz.Zone = null,
    /// The time zones looked up (timezone.zig), and what releases them.
    zones: ?*anyopaque = null,
    zones_free: ?*const fn (gpa: std.mem.Allocator, p: *anyopaque) void = null,
    /// client_min_messages: the lowest level of notice the client is sent.
    notice_level: NoticeLevel = .notice,
    /// default_transaction_*: what a transaction begins with.
    tx_defaults: Tx = .{},
    /// statement_timeout and lock_timeout in milliseconds, 0: none
    /// (timeout.zig).
    statement_ms: u31 = 0,
    lock_ms: u31 = 0,
    /// The parameters SET or SET LOCAL changed in the open transaction,
    /// by name, and the values they go back to when it ends (Saved).
    tx_saved: std.StringHashMapUnmanaged(Saved) = .empty,
    /// Changes with each change of a parameter: what the wire server
    /// compares to tell the client of the ones that changed.
    version: u32 = 0,
    /// SET CONSTRAINTS of the open transaction (setconstraints.zig).
    constraints: @import("setconstraints.zig").Modes = .{},
    /// The errors of the violations deferred, in order
    /// (setconstraints.note()).
    deferred_errors: std.ArrayList([:0]u8) = .empty,
    /// The advisory locks held and the notifications pending, and the
    /// server they are of (peers.zig).
    peers: @import("peers.zig").State = .{},

    /// Forget the parameters set (RESET ALL).
    pub fn resetParams(s: *State, gpa: std.mem.Allocator) void {
        freeMap(gpa, &s.params);
        s.refresh(gpa);
    }

    /// The values of the parameters the dialect reads, from their text.
    fn refresh(s: *State, gpa: std.mem.Allocator) void {
        s.version +%= 1;
        s.interval_style = IntervalStyle.parse(s.get("intervalstyle") orelse "") orelse .postgres;
        s.standard_strings = !std.mem.eql(u8, s.get("standard_conforming_strings") orelse "on", "off");
        s.notice_level = noticeLevel(s.get("client_min_messages") orelse "notice");
        s.tx_defaults = @import("txn.zig").defaults(s);
        s.statement_ms = @intCast(timeout.milliseconds(s.get("statement_timeout") orelse "0") orelse 0);
        s.lock_ms = @intCast(timeout.milliseconds(s.get("lock_timeout") orelse "0") orelse 0);
        if (comptime Dialect.postgres.built()) s.zone = zone: {
            const name = s.get("timezone") orelse break :zone null;
            if (std.mem.eql(u8, name, "UTC")) break :zone null;
            // (session.zig looked it up before it stored the name, so it
            // is in `zones`: nothing is allocated, nothing fails.)
            break :zone @import("timezone.zig").find(gpa, s, name) catch null;
        };
    }

    /// Whether intervals are read in IntervalStyle sql_standard (its
    /// leading sign): what a statement compiles in.
    pub fn sqlStandard(s: *const State) bool {
        return s.interval_style == .sql_standard;
    }

    fn freeMap(gpa: std.mem.Allocator, m: *std.StringHashMapUnmanaged([]u8)) void {
        var it = m.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        m.deinit(gpa);
        m.* = .empty;
    }

    /// Make `value` the value of `name` RESET goes back to (and its value
    /// now).
    pub fn setReset(s: *State, gpa: std.mem.Allocator, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        try put(gpa, &s.reset_values, name, value);
        try s.set(gpa, name, null);
    }

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.clearSaved(gpa);
        s.clearUndo(gpa);
        s.resetParams(gpa);
        freeMap(gpa, &s.reset_values);
        if (s.zones) |p| if (s.zones_free) |f| f(gpa, p);
        freeMap(gpa, &s.functions);
        if (s.caught) |z| gpa.free(z);
        if (s.catalog) |p| if (s.catalog_free) |f| f(gpa, p);
        s.relation_oids.clear(gpa);
        s.relation_oids.map.deinit(gpa);
        if (s.regex_cache) |p| if (s.regex_cache_free) |f| f(gpa, p);
        if (s.cursors) |p| if (s.cursors_free) |f| f(gpa, p);
        if (s.prepared) |p| if (s.prepared_free) |f| f(gpa, p);
        if (s.dml_rows) |p| if (s.dml_rows_free) |f| f(gpa, p);
        s.constraints.deinit(gpa);
        for (s.deferred_errors.items) |z| gpa.free(z);
        s.deferred_errors.deinit(gpa);
        s.peers.deinit(gpa);
        s.* = .{};
    }

    /// Keep temporary function `name` (tempfunc.zig).
    pub fn putFunction(s: *State, gpa: std.mem.Allocator, name: []const u8, def: []const u8) error{OutOfMemory}!void {
        try put(gpa, &s.functions, name, def);
    }

    /// The value of parameter `name` set in this session (or given at
    /// startup), or null.
    pub fn get(s: *const State, name: []const u8) ?[]const u8 {
        return s.params.get(name) orelse s.reset_values.get(name);
    }

    /// Set (or with null, reset) parameter `name`.
    pub fn set(s: *State, gpa: std.mem.Allocator, name: []const u8, value: ?[]const u8) error{OutOfMemory}!void {
        const v = value orelse {
            if (s.params.fetchRemove(name)) |kv| {
                gpa.free(kv.key);
                gpa.free(kv.value);
            }
            s.refresh(gpa);
            return;
        };
        try put(gpa, &s.params, name, v);
        s.refresh(gpa);
    }

    fn put(gpa: std.mem.Allocator, m: *std.StringHashMapUnmanaged([]u8), name: []const u8, v: []const u8) error{OutOfMemory}!void {
        const copy = try gpa.dupe(u8, v);
        errdefer gpa.free(copy);
        const gop = try m.getOrPut(gpa, name);
        if (gop.found_existing) {
            gpa.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = gpa.dupe(u8, name) catch |err| {
                m.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = copy;
    }

    /// Before a parameter first changes in a transaction: keep what it
    /// goes back to (Saved).
    pub fn touch(s: *State, gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!*Saved {
        const gop = try s.tx_saved.getOrPut(gpa, name);
        if (gop.found_existing) return gop.value_ptr;
        errdefer s.tx_saved.removeByPtr(gop.key_ptr);
        const orig: ?[]u8 = if (s.params.get(name)) |v| try gpa.dupe(u8, v) else null;
        errdefer if (orig) |v| gpa.free(v);
        const commit: ?[]u8 = if (orig) |v| try gpa.dupe(u8, v) else null;
        errdefer if (commit) |v| gpa.free(v);
        gop.key_ptr.* = try gpa.dupe(u8, name);
        gop.value_ptr.* = .{ .orig = orig, .commit = commit };
        return gop.value_ptr;
    }

    /// The parameters the transaction changed (taken: the caller frees
    /// them with freeSaved()).
    pub fn takeSaved(s: *State) std.StringHashMapUnmanaged(Saved) {
        const m = s.tx_saved;
        s.tx_saved = .empty;
        return m;
    }

    pub fn freeSaved(gpa: std.mem.Allocator, m: *std.StringHashMapUnmanaged(Saved)) void {
        var it = m.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(gpa);
        }
        m.deinit(gpa);
    }

    /// Before parameter `name` (touch()ed: `saved`) changes with `depth`
    /// savepoints open: what ROLLBACK TO one of them gives back.
    pub fn note(s: *State, gpa: std.mem.Allocator, depth: u32, name: []const u8, saved: *const Saved) error{OutOfMemory}!void {
        if (depth == 0) return;
        try s.undo.ensureUnusedCapacity(gpa, 1);
        const key = try gpa.dupe(u8, name);
        errdefer gpa.free(key);
        const now: ?[]u8 = if (s.params.get(name)) |v| try gpa.dupe(u8, v) else null;
        errdefer if (now) |v| gpa.free(v);
        const commit: ?[]u8 = if (saved.commit) |v| try gpa.dupe(u8, v) else null;
        s.undo.appendAssumeCapacity(.{ .depth = depth, .name = key, .now = now, .commit = commit });
    }

    pub fn clearUndo(s: *State, gpa: std.mem.Allocator) void {
        for (s.undo.items) |*u| u.deinit(gpa);
        s.undo.clearAndFree(gpa);
    }

    fn clearSaved(s: *State, gpa: std.mem.Allocator) void {
        var m = s.takeSaved();
        freeSaved(gpa, &m);
    }

    /// search_path as SHOW prints it.
    pub fn searchPath(s: *const State) []const u8 {
        return s.get("search_path") orelse default_search_path;
    }
};

/// The level of client_min_messages `z` (debug5 ... debug1, log, info,
/// notice, warning, error): PostgreSQL's INFO is sent at any setting, and
/// the levels below it are not sent with info.
fn noticeLevel(z: []const u8) NoticeLevel {
    if (std.mem.startsWith(u8, z, "debug")) return .debug;
    inline for (.{ .log, .warning, .@"error" }) |l| {
        if (std.mem.eql(u8, z, @tagName(l))) return l;
    }
    return .notice;
}

/// The schema names of search_path text (PostgreSQL's
/// SplitIdentifierString: comma-separated, a "quoted" name kept, others
/// folded to lower case), "$user" replaced by `user`; in `a`.
pub fn splitPath(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and (std.ascii.isWhitespace(text[i]) or text[i] == ',')) i += 1;
        if (i >= text.len) break;
        var name: std.ArrayList(u8) = .empty;
        if (text[i] == '"') {
            i += 1;
            while (i < text.len) : (i += 1) {
                if (text[i] == '"') {
                    if (i + 1 < text.len and text[i + 1] == '"') {
                        try name.append(a, '"');
                        i += 1;
                        continue;
                    }
                    i += 1;
                    break;
                }
                try name.append(a, text[i]);
            }
        } else {
            while (i < text.len and text[i] != ',' and !std.ascii.isWhitespace(text[i])) : (i += 1) {
                try name.append(a, std.ascii.toLower(text[i]));
            }
        }
        while (i < text.len and text[i] != ',') i += 1;
        const n = name.items;
        try out.append(a, if (std.mem.eql(u8, n, "$user")) user else n);
    }
    return out.items;
}

/// The number of savepoints open on `db` (the depth of PostgreSQL's
/// subtransactions): cursor.zig and setconstraints.zig.
pub fn savepoints(db: *const Sqlite3) u32 {
    var n: u32 = 0;
    var it = db.savepoint;
    while (it) |sp| : (it = sp.next) n += 1;
    return n;
}

/// Whether a statement running now is in a transaction block (LOCK TABLE
/// and SET CONSTRAINTS act only in one): BEGIN's, or the implicit block
/// of the wire server's script, which begins after its statements are
/// compiled: so asked when the statement runs, not when it compiles.
pub fn inTransactionBlock(db: *const Sqlite3) bool {
    return !db.auto_commit;
}

const Sqlite3 = @import("../../sql/sqlite_int.zig").Sqlite3;
const Dialect = @import("../dialect.zig").Dialect;

test "splitPath" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const p = try splitPath(arena.allocator(), "\"$user\", public, Sales,\"My \"\"S\"\"\"");
    try std.testing.expectEqual(@as(usize, 4), p.len);
    try std.testing.expectEqualStrings("postgres", p[0]);
    try std.testing.expectEqualStrings("public", p[1]);
    try std.testing.expectEqualStrings("sales", p[2]);
    try std.testing.expectEqualStrings("My \"S\"", p[3]);
}

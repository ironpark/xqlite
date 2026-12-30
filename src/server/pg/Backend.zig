//! One client of the PostgreSQL protocol: the startup and authentication,
//! then its simple and extended queries on its Session, until it leaves.

const std = @import("std");
const xqlite = @import("xqlite");
const pg_types = xqlite.pg_types;
const server = @import("../root.zig");
const wire = @import("wire.zig");
const errors = @import("../errors.zig");
const copy_data = @import("copy.zig");
const values = @import("values.zig");
const UserTypes = @import("usertypes.zig");
const auth = @import("auth.zig");
const pg = @import("root.zig");
const Hub = @import("Hub.zig");

const Allocator = std.mem.Allocator;
const Session = server.Session;
const Connection = server.Connection;
const Prepared = Session.Prepared;
const Column = Session.Column;
const Oid = pg_types.Oid;
const Body = wire.Body;
const command = server.command;

const Backend = @This();

protocol: *pg.Protocol,
c: *Connection,
gpa: Allocator,
out: wire.Out,
in_buf: std.ArrayList(u8) = .empty,
session: *Session = undefined,
/// Prepared statements and portals by name ("" the unnamed ones).
statements: std.StringHashMapUnmanaged(*Statement) = .empty,
portals: std.StringHashMapUnmanaged(*Portal) = .empty,
/// An extended query message failed: the others are skipped up to Sync.
skipping: bool = false,
/// The text of the query being run (for an error's position).
query: []const u8 = "",
/// Per message: the parameters a Bind decodes.
scratch: std.heap.ArenaAllocator,
/// The enum types of the database.
user_types: UserTypes,
/// The column types of the statement of a simple query being sent.
col_types: std.ArrayList(xqlite.types.Type) = .empty,
/// Their OIDs, and whether each is sent in the binary format, where the
/// rows are (Session.binary_rows: a FETCH from a binary cursor) and the
/// type has one.
col_oids: std.ArrayList(Oid) = .empty,
col_binary: std.ArrayList(bool) = .empty,
/// The values of the session's settings a client is told of
/// (Db.reported_settings) as last sent (ParameterStatus), and the
/// Db.settingsVersion() they were read at: one that changed is reported
/// before the next ReadyForQuery, as PostgreSQL does
/// (ReportChangedGUCOptions()).
reported: [xqlite.Db.reported_settings.len]?[]u8 = @splat(null),
reported_version: ?u32 = null,
/// The session among the server's (LISTEN, NOTIFY, advisory locks), once
/// it is open.
member: ?Hub.Member = null,
/// The client has its ReadyForQuery outside a transaction and has sent
/// nothing since: it may be told of notifications.
at_rest: bool = false,

/// A prepared statement (Parse).
const Statement = struct {
    prepared: *Prepared,
    /// Each parameter's OID: the client's, else the statement's type's,
    /// else text. At least as many as the statement has.
    oids: []Oid,
    /// What the client gave (0: unspecified), for reading text values.
    client_oids: []Oid,
    /// The portal that executes `prepared`, if any (another portal of the
    /// statement prepares a copy).
    user: ?*Portal = null,
};

/// A bound statement (Bind), executed by Execute.
const Portal = struct {
    /// Null once the statement is closed: the portal then owns `prepared`.
    statement: ?*Statement,
    prepared: *Prepared,
    owned: bool,
    /// Each column's type, OID and whether it is sent in the binary
    /// format.
    types: []xqlite.types.Type,
    oids: []Oid,
    binary: []bool,
    /// The execution ran to its end.
    done: bool = false,
};

pub fn serve(p: *pg.Protocol, c: *Connection) !void {
    var b: Backend = .{
        .protocol = p,
        .c = c,
        .gpa = c.gpa,
        .out = .{ .gpa = c.gpa, .w = c.out() },
        .scratch = .init(c.gpa),
        .user_types = .init(c.gpa),
    };
    defer b.deinit();
    if (!try b.startup()) return;
    try b.loop();
}

fn deinit(b: *Backend) void {
    var pit = b.portals.iterator();
    while (pit.next()) |e| {
        b.destroyPortal(e.value_ptr.*);
        b.gpa.free(e.key_ptr.*);
    }
    b.portals.deinit(b.gpa);
    var sit = b.statements.iterator();
    while (sit.next()) |e| {
        b.destroyStatement(e.value_ptr.*);
        b.gpa.free(e.key_ptr.*);
    }
    b.statements.deinit(b.gpa);
    if (b.member) |*m| {
        // The end of the open transaction gives up its locks and
        // notifications; then the session's locks go, and its place.
        if (b.session.db.inTransaction()) b.session.db.rollback() catch {};
        b.session.db.setPeers(null);
        b.c.registry.onCancel(m.pid, null);
        m.leave();
    }
    b.col_types.deinit(b.gpa);
    b.col_oids.deinit(b.gpa);
    b.col_binary.deinit(b.gpa);
    for (b.reported) |v| if (v) |z| b.gpa.free(z);
    b.scratch.deinit();
    b.user_types.deinit();
    b.in_buf.deinit(b.gpa);
    b.out.deinit();
}

fn flush(b: *Backend) !void {
    try b.c.out().flush();
}

// ================================================================ startup

const ssl_request = 80877103;
const gss_request = 80877104;
const cancel_request = 80877102;

/// The startup packet, authentication and the session: false if the
/// connection ends there (a cancel request, a failure reported).
fn startup(b: *Backend) !bool {
    var user: []const u8 = "";
    var database: []const u8 = "";
    var app_name: []const u8 = "";
    var options: []const u8 = "";
    var time_zone: []const u8 = "";
    // The packet's text, kept for the names above.
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(b.gpa);
    while (true) {
        const m = try wire.read(b.c.in(), b.gpa, &b.in_buf, true, wire.max_startup);
        var body: Body = .{ .rest = m.body };
        const code = try body.int(u32);
        switch (code) {
            // No TLS and no GSSAPI encryption: the client goes on in the
            // clear (or gives up).
            ssl_request, gss_request => {
                try b.c.out().writeByte('N');
                try b.flush();
                continue;
            },
            cancel_request => {
                const pid = try body.int(u32);
                const key = try body.int(u32);
                // Nothing is answered, whether it canceled or not.
                _ = b.c.registry.cancel(pid, key);
                return false;
            },
            else => {},
        }
        if (code >> 16 != 3) {
            try b.fatal("0A000", "unsupported frontend protocol {d}.{d}: server supports 3.0", .{ code >> 16, code & 0xffff });
            return false;
        }
        try packet.appendSlice(b.gpa, body.rest);
        var params: Body = .{ .rest = packet.items };
        var unknown: std.ArrayList([]const u8) = .empty;
        defer unknown.deinit(b.gpa);
        while (true) {
            const name = params.string() catch break;
            if (name.len == 0) break;
            const v = try params.string();
            if (std.mem.eql(u8, name, "user")) {
                user = v;
            } else if (std.mem.eql(u8, name, "database")) {
                database = v;
            } else if (std.mem.eql(u8, name, "application_name")) {
                app_name = v;
            } else if (std.mem.eql(u8, name, "options")) {
                options = v;
            } else if (std.ascii.eqlIgnoreCase(name, "TimeZone")) {
                time_zone = v;
            } else if (std.mem.startsWith(u8, name, "_pq_.")) {
                try unknown.append(b.gpa, name);
            }
            // The other settings (client_encoding, DateStyle,
            // extra_float_digits ...) are ignored: the server's are
            // reported below.
        }
        // A newer minor version, or protocol options: we speak 3.0.
        if (code & 0xffff != 0 or unknown.items.len > 0) {
            try b.out.begin('v');
            try b.out.int(i32, 0);
            try b.out.int(i32, @intCast(unknown.items.len));
            for (unknown.items) |n| try b.out.string(n);
            try b.out.end();
        }
        break;
    }
    if (user.len == 0) {
        try b.fatal("28000", "no PostgreSQL user name specified in startup packet", .{});
        return false;
    }
    if (database.len == 0) database = user;
    if (!try b.authenticate(user)) return false;
    if (b.protocol.config.database) |want| if (!std.mem.eql(u8, want, database)) {
        try b.fatal("3D000", "database \"{s}\" does not exist", .{database});
        return false;
    };

    b.session = b.c.openSession(.{
        .dialect = .postgres,
        .abort_failed_transactions = true,
        .implicit_transactions = true,
    }) catch |err| switch (err) {
        error.TooManySessions => {
            try b.fatal(server.errors.too_many_connections, "sorry, too many clients already", .{});
            return false;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try b.fatal("58000", "could not open the database: {t}", .{err});
            return false;
        },
    };
    b.member = @as(Hub.Member, undefined);
    const member = &b.member.?;
    member.join(&b.protocol.hub, b.c);
    b.session.db.setPeers(member.peers());
    b.c.registry.onCancel(member.pid, .{ .ctx = member, .f = Hub.Member.interrupted });
    // current_database() is the name the client gave.
    try b.setStartup("xqlite.database", database);
    if (app_name.len > 0) try b.setStartup("application_name", app_name);
    if (time_zone.len > 0) b.setStartup("timezone", time_zone) catch |err| switch (err) {
        error.BadStartupSetting => {
            try b.fatal("22023", "invalid value for parameter \"TimeZone\": \"{s}\"", .{time_zone});
            return false;
        },
        else => return err,
    };
    if (!try b.applyOptions(options)) return false;

    const reported = [_]struct { []const u8, []const u8 }{
        .{ "server_version", b.protocol.config.server_version },
        .{ "server_encoding", "UTF8" },
        .{ "integer_datetimes", "on" },
        .{ "is_superuser", "on" },
        .{ "session_authorization", user },
        .{ "in_hot_standby", "off" },
        .{ "scram_iterations", "4096" },
    };
    for (reported) |r| try b.parameterStatus(r[0], r[1]);
    // The session's (TimeZone, IntervalStyle, standard_conforming_strings,
    // application_name, search_path as PostgreSQL 18), which the startup
    // packet may have set.
    try b.reportSettings();
    b.session.db.carryCopies();
    const t = b.c.ticket();
    try b.out.begin('K');
    try b.out.int(u32, t.id);
    try b.out.int(u32, t.key);
    try b.out.end();
    try b.readyForQuery();
    return true;
}

fn parameterStatus(b: *Backend, name: []const u8, value: []const u8) !void {
    try b.out.begin('S');
    try b.out.string(name);
    try b.out.string(value);
    try b.out.end();
}

/// Set a setting of the startup packet: its value, and the one RESET
/// goes back to (the dialect's xq_pg_startup_setting()).
fn setStartup(b: *Backend, name: []const u8, value: []const u8) !void {
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(b.gpa);
    try sql.appendSlice(b.gpa, "SELECT xq_pg_startup_setting(");
    for ([_][]const u8{ name, value }, 0..) |z, i| {
        if (i > 0) try sql.appendSlice(b.gpa, ", ");
        try sql.append(b.gpa, '\'');
        for (z) |ch| {
            if (ch == '\'') try sql.append(b.gpa, '\'');
            try sql.append(b.gpa, ch);
        }
        try sql.append(b.gpa, '\'');
    }
    try sql.append(b.gpa, ')');
    var sink: StartupSink = .{};
    try b.session.run(sql.items, &sink);
    if (sink.bad) return error.BadStartupSetting;
}

const StartupSink = struct {
    bad: bool = false,
    pub fn columns(_: *StartupSink, _: []const Column) !void {}
    pub fn row(_: *StartupSink, _: *Session.Row) !void {}
    pub fn complete(_: *StartupSink, _: Session.Complete) !void {}
    pub fn failed(s: *StartupSink, _: Session.Failure) !void {
        s.bad = true;
    }
};

/// The `options` of the startup packet: `-c name=value` and
/// `--name=value`, each a SET. False if one failed (reported).
fn applyOptions(b: *Backend, options: []const u8) !bool {
    var words = std.mem.tokenizeAny(u8, options, " \t");
    while (words.next()) |w0| {
        var w = w0;
        if (std.mem.eql(u8, w, "-c")) {
            w = words.next() orelse break;
        } else if (std.mem.startsWith(u8, w, "--")) {
            w = w[2..];
        } else if (std.mem.startsWith(u8, w, "-c")) {
            w = w[2..];
        } else continue;
        const eq = std.mem.indexOfScalar(u8, w, '=') orelse {
            try b.fatal("42601", "invalid command-line argument for server process: {s}", .{w0});
            return false;
        };
        var name_buf: [64]u8 = undefined;
        if (eq > name_buf.len) {
            try b.fatal("42704", "unrecognized configuration parameter \"{s}\"", .{w[0..eq]});
            return false;
        }
        const name = name_buf[0..eq];
        for (name, w[0..eq]) |*d, ch| d.* = if (ch == '-') '_' else ch;
        b.setStartup(name, w[eq + 1 ..]) catch |err| switch (err) {
            error.BadStartupSetting => {
                try b.fatal("42704", "invalid value for parameter \"{s}\": \"{s}\"", .{ name, w[eq + 1 ..] });
                return false;
            },
            else => return err,
        };
    }
    return true;
}

/// The authentication exchange of Protocol.config.auth; false if it
/// failed (reported).
fn authenticate(b: *Backend, user: []const u8) !bool {
    const a = b.protocol.config.auth;
    if (a.user) |u| if (!std.mem.eql(u8, u, user)) {
        try b.fatal("28000", "role \"{s}\" does not exist", .{user});
        return false;
    };
    switch (a.method) {
        .trust => {},
        .password => {
            try b.authRequest(3, "");
            const m = try b.passwordMessage() orelse return false;
            var body: Body = .{ .rest = m };
            const pw = body.string() catch m;
            if (!auth.eqlSecret(pw, a.password)) return b.authFailed(user);
        },
        .md5 => {
            var salt: [4]u8 = undefined;
            b.c.io.random(&salt);
            try b.authRequest(5, &salt);
            const m = try b.passwordMessage() orelse return false;
            var body: Body = .{ .rest = m };
            const got = body.string() catch m;
            const want = auth.md5Response(user, a.password, salt);
            if (!auth.eqlSecret(got, &want)) return b.authFailed(user);
        },
        .@"scram-sha-256" => {
            try b.authRequest(10, auth.mechanism ++ "\x00\x00");
            const first = try b.passwordMessage() orelse return false;
            var body: Body = .{ .rest = first };
            const mech = try body.string();
            if (!std.mem.eql(u8, mech, auth.mechanism)) {
                try b.fatal("08P01", "client selected an invalid SASL authentication mechanism", .{});
                return false;
            }
            const len = try body.int(i32);
            const data = if (len < 0) "" else try body.bytes(@intCast(len));
            var scram: auth.Scram = .{ .secret = &b.protocol.scram };
            var random: [18]u8 = undefined;
            b.c.io.random(&random);
            scram.start(data, random) catch |err| switch (err) {
                error.ChannelBinding => {
                    try b.fatal("08P01", "channel binding is not supported", .{});
                    return false;
                },
                else => {
                    try b.fatal("08P01", "malformed SCRAM message", .{});
                    return false;
                },
            };
            try b.authRequest(11, scram.serverFirst());
            const final = try b.passwordMessage() orelse return false;
            var sig: [64]u8 = undefined;
            const server_final = scram.finish(final, &sig) catch |err| switch (err) {
                error.AuthFailed => return b.authFailed(user),
                else => {
                    try b.fatal("08P01", "malformed SCRAM message", .{});
                    return false;
                },
            };
            try b.authRequest(12, server_final);
        },
    }
    try b.authRequest(0, "");
    return true;
}

fn authRequest(b: *Backend, code: i32, data: []const u8) !void {
    try b.out.begin('R');
    try b.out.int(i32, code);
    try b.out.bytes(data);
    try b.out.end();
    if (code != 0) try b.flush();
}

/// The body of the client's next message, which must be a password
/// message ('p'); null if it is not (reported).
fn passwordMessage(b: *Backend) !?[]const u8 {
    const m = try wire.read(b.c.in(), b.gpa, &b.in_buf, false, wire.max_startup);
    if (m.type != 'p') {
        try b.fatal("08P01", "expected password response, got message type {d}", .{m.type});
        return null;
    }
    return m.body;
}

fn authFailed(b: *Backend, user: []const u8) !bool {
    try b.fatal("28P01", "password authentication failed for user \"{s}\"", .{user});
    return false;
}

// ================================================================ the loop

fn loop(b: *Backend) !void {
    while (true) {
        if (b.at_rest) try b.awaitMessage();
        b.at_rest = false;
        const m = try wire.read(b.c.in(), b.gpa, &b.in_buf, false, wire.max_message);
        _ = b.scratch.reset(.retain_capacity);
        // The text of the last query is gone with the last message.
        b.query = "";
        if (b.skipping and m.type != 'S' and m.type != 'X') continue;
        var body: Body = .{ .rest = m.body };
        (switch (m.type) {
            'Q' => b.simpleQuery(&body),
            'P' => b.parse(&body),
            'B' => b.bind(&body),
            'D' => b.describe(&body),
            'E' => b.execute(&body),
            'C' => b.close(&body),
            'H' => b.flush(),
            'S' => b.sync(),
            'X' => return,
            'F' => {
                try b.errorResponse("ERROR", "0A000", "the function call protocol is not supported", null);
                try b.readyForQuery();
                continue;
            },
            // Copy messages outside a copy (the rest of one that failed)
            // are ignored, as PostgreSQL does.
            'd', 'c', 'f' => continue,
            else => {
                try b.fatal("08P01", "invalid frontend message type {d}", .{m.type});
                return;
            },
        }) catch |err| switch (err) {
            error.BadMessage => {
                try b.fatal("08P01", "invalid message format", .{});
                return;
            },
            else => return err,
        };
    }
}

/// Wait for the client's next message, with the notifications for it sent
/// meanwhile (Hub).
fn awaitMessage(b: *Backend) !void {
    const in = b.c.in();
    if (in.bufferedLen() > 0 or !b.member.?.rest()) return;
    // (An error ends the connection: leave() stops who has the writer.)
    try in.fill(1);
    try b.member.?.wake();
}

/// ParameterStatus of each setting of Db.reported_settings whose value
/// is not the one last sent.
fn reportSettings(b: *Backend) !void {
    const db = b.session.db;
    const version = db.settingsVersion();
    if (b.reported_version == version) return;
    b.reported_version = version;
    for (&b.reported, xqlite.Db.reported_settings, 0..) |*last, name, i| {
        const now = db.reportedSetting(i);
        if (last.*) |z| if (std.mem.eql(u8, z, now)) continue;
        const kept = try b.gpa.dupe(u8, now);
        if (last.*) |z| b.gpa.free(z);
        last.* = kept;
        try b.parameterStatus(name, now);
    }
}

fn readyForQuery(b: *Backend) !void {
    try b.reportSettings();
    const status = b.session.status();
    if (status == .idle) try b.member.?.deliver(&b.out);
    try b.out.begin('Z');
    try b.out.int(u8, switch (status) {
        .idle => 'I',
        .in_transaction => 'T',
        .aborted => 'E',
    });
    try b.out.end();
    try b.flush();
    b.at_rest = status == .idle;
}

// =========================================================== simple query

fn simpleQuery(b: *Backend, body: *Body) !void {
    const sql = try body.string();
    // A simple query drops the unnamed statement and portal.
    b.dropPortal("");
    b.dropStatement("");
    b.query = sql;
    var sink: SimpleSink = .{ .b = b };
    b.session.run(sql, &sink) catch |err| switch (err) {
        // A value of a binary cursor's FETCH with no binary form.
        error.Unencodable => {
            b.out.abandon();
            b.session.markFailed();
            try b.errorResponse("ERROR", "22P03", "a value of the result cannot be sent in the binary format of its column's type", null);
            return b.readyForQuery();
        },
        else => return err,
    };
    if (!sink.any) try b.out.empty('I');
    try b.readyForQuery();
}

const SimpleSink = struct {
    b: *Backend,
    /// Anything reported (else the query was empty).
    any: bool = false,

    pub fn columns(s: *SimpleSink, cols: []const Column) !void {
        s.any = true;
        const b = s.b;
        const binary = b.session.binary_rows;
        b.user_types.stale = true;
        b.col_types.clearRetainingCapacity();
        b.col_oids.clearRetainingCapacity();
        b.col_binary.clearRetainingCapacity();
        for (cols) |c| {
            try b.col_types.append(b.gpa, c.type);
            if (!binary) continue;
            const o = try b.columnOid(c);
            try b.col_oids.append(b.gpa, o);
            try b.col_binary.append(b.gpa, b.user_types.binaryOut(o));
        }
        try b.rowDescription(cols, if (binary) b.col_binary.items else null);
    }

    pub fn row(s: *SimpleSink, r: *Session.Row) !void {
        const b = s.b;
        if (b.session.binary_rows) return b.dataRow(r, b.col_types.items, b.col_oids.items, b.col_binary.items);
        try b.dataRow(r, b.col_types.items, null, null);
    }

    pub fn complete(s: *SimpleSink, c: Session.Complete) !void {
        s.any = true;
        try s.b.commandComplete(c);
    }

    pub fn copy(s: *SimpleSink, stmt: *xqlite.Stmt) !?u64 {
        s.any = true;
        return s.b.copy(stmt);
    }

    pub fn failed(s: *SimpleSink, f: Session.Failure) !void {
        s.any = true;
        try s.b.failure(f);
    }

    pub fn notice(s: *SimpleSink, n: Session.Notice) !void {
        try s.b.noticeResponse(n);
    }
};

// ========================================================= extended query

/// Reports of Parse and Execute: a failure skips to Sync.
const ExtendedSink = struct {
    b: *Backend,
    portal: ?*Portal = null,

    pub fn columns(s: *ExtendedSink, cols: []const Column) !void {
        // Describe sent them. A statement compiled again for a schema
        // change may have other columns: PostgreSQL's "cached plan must
        // not change result type", rather than rows the client was not
        // told of (and formats it did not choose).
        if (s.portal) |p| if (cols.len != p.types.len) return error.ResultChanged;
    }

    pub fn row(s: *ExtendedSink, r: *Session.Row) !void {
        const p = s.portal.?;
        if (r.len() != p.types.len) return error.ResultChanged;
        try s.b.dataRow(r, p.types, p.oids, p.binary);
    }

    pub fn complete(s: *ExtendedSink, c: Session.Complete) !void {
        try s.b.commandComplete(c);
    }

    pub fn copy(s: *ExtendedSink, stmt: *xqlite.Stmt) !?u64 {
        return try s.b.copy(stmt) orelse {
            try s.b.skipToSync();
            return null;
        };
    }

    pub fn failed(s: *ExtendedSink, f: Session.Failure) !void {
        try s.b.failure(f);
        try s.b.skipToSync();
    }

    pub fn notice(s: *ExtendedSink, n: Session.Notice) !void {
        try s.b.noticeResponse(n);
    }
};

/// After an error in an extended query: the messages up to Sync are
/// skipped, a Flush among them, so the error is sent now (asyncpg waits
/// for it before it sends its Sync).
fn skipToSync(b: *Backend) !void {
    b.skipping = true;
    try b.flush();
}

/// An error of an extended query message of the server's own: reported,
/// and the rest skipped to Sync.
fn extendedError(b: *Backend, code: *const [5]u8, comptime fmt: []const u8, args: anytype) !void {
    const msg = try std.fmt.allocPrint(b.scratch.allocator(), fmt, args);
    return b.extendedFailed(code, .{ .message = msg });
}

fn extendedFailed(b: *Backend, code: *const [5]u8, f: xqlite.ErrorInfo.Fields) !void {
    try b.errorFields("ERROR", code, f, null);
    try b.skipToSync();
    // As a failed statement: the implicit transaction rolls back, an open
    // one fails.
    b.session.markFailed();
}

/// A parameter of a Bind, as the CONTEXT of its error names it (its value
/// is not told: log_parameter_max_length_on_error is 0).
const BoundParameter = struct {
    portal: []const u8,
    number: usize,
    text: bool,

    pub fn format(p: BoundParameter, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (p.portal.len > 0) try w.print("portal \"{s}\"", .{p.portal}) else try w.writeAll("unnamed portal");
        try w.print(" parameter ${d}{s}", .{ p.number, if (p.text) " = '...'" else "" });
    }
};

fn parameterError(b: *Backend, at: BoundParameter, code: *const [5]u8, comptime fmt: []const u8, args: anytype) !void {
    const a = b.scratch.allocator();
    return b.extendedFailed(code, .{ .message = try std.fmt.allocPrint(a, fmt, args), .context = try std.fmt.allocPrint(a, "{f}", .{at}) });
}

fn noStatement(b: *Backend, name: []const u8) !void {
    if (name.len == 0) return b.extendedError("26000", "unnamed prepared statement does not exist", .{});
    return b.extendedError("26000", "prepared statement \"{s}\" does not exist", .{name});
}

fn parse(b: *Backend, body: *Body) !void {
    const name = try body.string();
    const sql = try body.string();
    const n: usize = try body.int(u16);
    const client_oids = try b.scratch.allocator().alloc(Oid, n);
    for (client_oids) |*o| o.* = try body.int(u32);
    if (name.len > 0 and b.statements.contains(name)) return b.extendedError("42P05", "prepared statement \"{s}\" already exists", .{name});
    if (name.len == 0) b.dropStatement("");
    b.query = sql;
    var sink: ExtendedSink = .{ .b = b };
    b.user_types.stale = true;
    const prepared = try b.session.prepareTyped(sql, try b.declaredTypes(client_oids), &sink) orelse return;
    var keep = false;
    defer if (!keep) prepared.close();
    const count = @max(n, prepared.parameterCount());
    for (0..prepared.parameterCount()) |i| if ((i >= n or client_oids[i] == 0) and !prepared.hasParameter(i + 1)) {
        return b.extendedError("42P18", "could not determine data type of parameter ${d}", .{i + 1});
    };
    const st = try b.gpa.create(Statement);
    errdefer b.gpa.destroy(st);
    st.* = .{ .prepared = prepared, .oids = try b.gpa.alloc(Oid, count), .client_oids = undefined };
    errdefer b.gpa.free(st.oids);
    st.client_oids = try b.gpa.alloc(Oid, count);
    errdefer b.gpa.free(st.client_oids);
    b.user_types.stale = true;
    for (st.oids, st.client_oids, 0..) |*o, *co, i| {
        co.* = if (i < n) client_oids[i] else 0;
        o.* = if (co.* != 0) co.* else try b.typeOid(prepared.parameterType(i + 1) orelse .{ .logical = .unknown }, prepared.parameterTypeName(i + 1));
    }
    const key = try b.gpa.dupe(u8, name);
    errdefer b.gpa.free(key);
    try b.statements.put(b.gpa, key, st);
    keep = true;
    try b.out.empty('1');
}

fn bind(b: *Backend, body: *Body) !void {
    const a = b.scratch.allocator();
    const portal_name = try body.string();
    const stmt_name = try body.string();
    const n_formats: usize = try body.int(u16);
    const formats = try a.alloc(i16, n_formats);
    for (formats) |*f| f.* = try body.int(i16);
    const n_params: usize = try body.int(u16);

    const st = b.statements.get(stmt_name) orelse return b.noStatement(stmt_name);
    if (n_params != st.oids.len) return b.extendedError("08P01", "bind message supplies {d} parameters, but prepared statement \"{s}\" requires {d}", .{ n_params, stmt_name, st.oids.len });
    if (n_formats > 1 and n_formats != n_params) return b.extendedError("08P01", "bind message has {d} parameter formats but {d} parameters", .{ n_formats, n_params });
    if (portal_name.len > 0 and b.portals.contains(portal_name)) return b.extendedError("42P03", "portal \"{s}\" already exists", .{portal_name});
    if (portal_name.len == 0) b.dropPortal("");

    // The statement's own, unless another portal executes it.
    const owned = st.user != null;
    const prepared = if (owned) blk: {
        b.query = st.prepared.sql;
        var sink: ExtendedSink = .{ .b = b };
        break :blk try b.session.prepareTyped(st.prepared.sql, try b.declaredTypes(st.client_oids), &sink) orelse return;
    } else st.prepared;
    var keep = false;
    defer if (!keep) {
        if (owned) prepared.close() else prepared.reset();
    };

    const count = prepared.parameterCount();
    b.user_types.stale = true;
    try b.loadUserTypes(st.oids);
    for (0..n_params) |i| {
        const len = try body.int(i32);
        const raw: ?[]const u8 = if (len < 0) null else try body.bytes(@intCast(len));
        const format = if (n_formats == 0) 0 else if (n_formats == 1) formats[0] else formats[i];
        const at: BoundParameter = .{ .portal = portal_name, .number = i + 1, .text = format == 0 and raw != null };
        if (format != 0 and format != 1) return b.parameterError(at, "22023", "unsupported format code: {d}", .{format});
        // (Text declared for a bytea is one of its, as for the others
        // declaredType() does not tell the statement.)
        const own = prepared.parameterType(i + 1);
        const of_bytes = own != null and (own.?.logical == .bytes or (own.?.logical == .array and own.?.element == .bytes));
        const read_as = if (st.client_oids[i] != 0 and !(of_bytes and try b.declaredType(st.client_oids[i]) == null)) pg_types.typeOf(st.client_oids[i]) else own;
        // A date or time is read in the session's zone.
        var why: xqlite.Db.BadMoment = undefined;
        const moment = if (raw == null or format == 1 or read_as == null) null else b.session.db.readMoment(a, read_as.?, raw.?, &why) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Bad => return b.parameterError(at, &why.state, "{s}", .{why.message}),
        };
        const v: xqlite.Value = if (moment) |z| .{ .text = z } else if (raw) |z| (if (format == 1)
            b.user_types.decodeBinary(a, st.oids[i], z)
        else
            values.decodeText(a, read_as, z)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidText => return if (try values.textProblem(a, read_as, z)) |f| b.parameterError(at, &f.state, "{s}", .{f.msg}) else b.parameterError(at, "22P02", "invalid input syntax for type {s}: \"{s}\"", .{ b.typeName(st.oids[i]), z }),
            error.OutOfRange => return b.parameterError(at, "22003", "value \"{s}\" is out of range for type {s}", .{ z, b.typeName(st.oids[i]) }),
            error.OutsideOfTime => return b.parameterError(at, "22008", "{s}", .{values.outsideOfTime(st.oids[i])}),
            error.InvalidBinary => {
                // (Fewer bytes than the type reads, or ones it cannot.)
                const size = pg_types.typeLen(st.oids[i]);
                if (size > 0 and raw.?.len < size) return b.parameterError(at, "08P01", "insufficient data left in message", .{});
                return b.parameterError(at, "22P03", "incorrect binary data format in bind parameter {d}", .{i + 1});
            },
            error.UnsupportedBinary => return b.extendedError("0A000", "the binary format is not supported for parameter {d} of type {s}", .{ i + 1, b.typeName(st.oids[i]) }),
        } else .null;
        if (try b.user_types.badLabel(a, st.oids[i], v)) |bad| return b.parameterError(at, "22P02", "invalid input value for enum {s}: \"{s}\"", .{ bad.type, bad.label });
        if (i < count) prepared.bind(i + 1, v) catch return b.extendedError("08P01", "could not bind parameter {d}", .{i + 1});
    }

    const n_results: usize = try body.int(u16);
    const cols = prepared.columns;
    if (n_results > 1 and n_results != cols.len) return b.extendedError("08P01", "bind message has {d} result formats but query has {d} columns", .{ n_results, cols.len });
    const result_formats = try a.alloc(i16, n_results);
    for (result_formats) |*f| f.* = try body.int(i16);
    for (cols, 0..) |col, i| {
        const f = if (n_results == 0) 0 else if (n_results == 1) result_formats[0] else result_formats[i];
        if (f != 0 and f != 1) return b.extendedError("22023", "unsupported format code: {d}", .{f});
        const o = try b.columnOid(col);
        if (f == 1 and !b.user_types.binaryOut(o)) return b.extendedError("0A000", "the binary format is not supported for column \"{s}\" of type {s}", .{ col.name, b.typeName(o) });
    }
    const portal = try b.gpa.create(Portal);
    errdefer b.gpa.destroy(portal);
    portal.* = .{ .statement = st, .prepared = prepared, .owned = owned, .types = try b.gpa.alloc(xqlite.types.Type, cols.len), .oids = undefined, .binary = undefined };
    errdefer b.gpa.free(portal.types);
    portal.oids = try b.gpa.alloc(Oid, cols.len);
    errdefer b.gpa.free(portal.oids);
    portal.binary = try b.gpa.alloc(bool, cols.len);
    errdefer b.gpa.free(portal.binary);
    for (cols, portal.types, portal.oids, portal.binary, 0..) |col, *t, *o, *bin, i| {
        t.* = col.type;
        o.* = try b.columnOid(col);
        const f = if (n_results == 0) 0 else if (n_results == 1) result_formats[0] else result_formats[i];
        bin.* = f == 1;
    }
    const key = try b.gpa.dupe(u8, portal_name);
    errdefer b.gpa.free(key);
    try b.portals.put(b.gpa, key, portal);
    keep = true;
    if (!owned) st.user = portal;
    try b.out.empty('2');
}

fn describe(b: *Backend, body: *Body) !void {
    b.user_types.stale = true;
    const kind = try body.byte();
    const name = try body.string();
    switch (kind) {
        'S' => {
            const st = b.statements.get(name) orelse return b.noStatement(name);
            try b.out.begin('t');
            try b.out.int(i16, @intCast(st.oids.len));
            for (st.oids) |o| try b.out.int(u32, o);
            try b.out.end();
            if (st.prepared.columns.len == 0) try b.out.empty('n') else try b.rowDescription(st.prepared.columns, null);
        },
        'P' => {
            const p = b.portals.get(name) orelse return b.describeCursor(name);
            if (p.prepared.columns.len == 0) try b.out.empty('n') else try b.rowDescription(p.prepared.columns, p.binary);
        },
        else => return b.extendedError("08P01", "invalid DESCRIBE message subtype {d}", .{kind}),
    }
}

/// Describe of a portal that is none of the protocol's: a cursor of
/// DECLARE, which is a portal in PostgreSQL (psycopg describes its
/// server-side cursor so): the columns FETCH of it has.
fn describeCursor(b: *Backend, name: []const u8) !void {
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(b.gpa);
    try sql.appendSlice(b.gpa, "FETCH FORWARD 0 FROM \"");
    for (name) |ch| {
        if (ch == '"') try sql.append(b.gpa, '"');
        try sql.append(b.gpa, ch);
    }
    try sql.append(b.gpa, '"');
    var sink: StartupSink = .{};
    const prepared = try b.session.prepare(sql.items, &sink) orelse return b.extendedError("34000", "portal \"{s}\" does not exist", .{name});
    defer prepared.close();
    if (prepared.columns.len == 0) try b.out.empty('n') else try b.rowDescription(prepared.columns, null);
}

fn execute(b: *Backend, body: *Body) !void {
    const name = try body.string();
    const max_rows: u64 = @intCast(@max(try body.int(i32), 0));
    const p = b.portals.get(name) orelse return b.extendedError("34000", "portal \"{s}\" does not exist", .{name});
    if (p.done) {
        // Run to its end already: nothing more.
        return b.commandComplete(.{ .command = p.prepared.command, .rows = 0, .changes = 0, .last_insert_id = 0 });
    }
    b.query = p.prepared.sql;
    var sink: ExtendedSink = .{ .b = b, .portal = p };
    const outcome = p.prepared.execute(max_rows, &sink) catch |err| switch (err) {
        error.Unencodable => {
            b.out.abandon();
            p.done = true;
            b.session.markFailed();
            return b.extendedError("22P03", "a value of the result cannot be sent in the binary format of its column's type", .{});
        },
        error.ResultChanged => {
            b.out.abandon();
            p.done = true;
            b.session.markFailed();
            return b.extendedError("0A000", "cached plan must not change result type", .{});
        },
        else => return err,
    };
    switch (outcome) {
        .suspended => try b.out.empty('s'),
        .complete, .failed => p.done = true,
        .empty => {
            p.done = true;
            try b.out.empty('I');
        },
    }
}

fn close(b: *Backend, body: *Body) !void {
    const kind = try body.byte();
    const name = try body.string();
    switch (kind) {
        'S' => b.dropStatement(name),
        'P' => b.dropPortal(name),
        else => return b.extendedError("08P01", "invalid CLOSE message subtype {d}", .{kind}),
    }
    try b.out.empty('3');
}

fn sync(b: *Backend) !void {
    b.skipping = false;
    // The end of the implicit transaction, or of none: the portals end
    // with it, as PostgreSQL's (not holdable) do.
    if (b.session.implicit or !b.session.db.inTransaction()) b.dropPortals();
    var sink: ExtendedSink = .{ .b = b };
    try b.session.sync(&sink);
    b.skipping = false;
    try b.readyForQuery();
}

fn dropStatement(b: *Backend, name: []const u8) void {
    const e = b.statements.fetchRemove(name) orelse return;
    b.gpa.free(e.key);
    b.destroyStatement(e.value);
}

fn destroyStatement(b: *Backend, st: *Statement) void {
    if (st.user) |p| {
        // The portal keeps executing it.
        p.owned = true;
        p.statement = null;
    } else st.prepared.close();
    b.gpa.free(st.oids);
    b.gpa.free(st.client_oids);
    b.gpa.destroy(st);
}

fn dropPortal(b: *Backend, name: []const u8) void {
    const e = b.portals.fetchRemove(name) orelse return;
    b.gpa.free(e.key);
    b.destroyPortal(e.value);
}

fn dropPortals(b: *Backend) void {
    var it = b.portals.iterator();
    while (it.next()) |e| {
        b.destroyPortal(e.value_ptr.*);
        b.gpa.free(e.key_ptr.*);
    }
    b.portals.clearRetainingCapacity();
}

fn destroyPortal(b: *Backend, p: *Portal) void {
    if (p.owned) p.prepared.close() else {
        p.prepared.reset();
        if (p.statement) |st| st.user = null;
    }
    b.gpa.free(p.types);
    b.gpa.free(p.oids);
    b.gpa.free(p.binary);
    b.gpa.destroy(p);
}

// ==================================================================== COPY

/// Carry the data of a COPY (Session's sink.copy()): the rows copied, or
/// null for a failure, reported.
fn copy(b: *Backend, stmt: *xqlite.Stmt) !?u64 {
    const c = stmt.copy().?;
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    return if (c.from) b.copyIn(stmt, c, arena.allocator()) else b.copyOut(stmt, c, arena.allocator());
}

/// CopyInResponse or CopyOutResponse: every column in the one format.
fn copyResponse(b: *Backend, t: u8, c: *const xqlite.Copy, n: usize) !void {
    const format = @intFromBool(c.format == .binary);
    try b.out.begin(t);
    try b.out.int(u8, format);
    try b.out.int(i16, @intCast(n));
    for (0..n) |_| try b.out.int(i16, format);
    try b.out.end();
}

/// COPY ... TO STDOUT: the rows of `stmt`, a CopyData each.
fn copyOut(b: *Backend, stmt: *xqlite.Stmt, c: *const xqlite.Copy, a: std.mem.Allocator) !?u64 {
    var more = stmt.step() catch return b.copyFailed(null);
    const cols = try b.session.describe(a, stmt, more);
    const force = try a.alloc(bool, cols.len);
    @memset(force, c.force_quote_all);
    for (c.force_quote) |name| {
        for (cols, force) |col, *f| {
            if (!std.mem.eql(u8, col.name, name)) continue;
            f.* = true;
            break;
        } else return b.copyError("42703", .{ .message = try std.fmt.allocPrint(a, "column \"{s}\" does not exist", .{name}) });
    }
    b.user_types.stale = true;
    const oids = try a.alloc(Oid, cols.len);
    for (oids, cols) |*o, col| {
        o.* = try b.columnOid(col);
        if (c.format == .binary and !b.user_types.binaryOut(o.*)) return b.copyError("0A000", .{
            .message = try std.fmt.allocPrint(a, "the binary format is not supported for column \"{s}\" of type {s}", .{ col.name, b.typeName(o.*) }),
        });
    }
    try b.copyResponse('H', c, cols.len);
    // Values are written as DataRow's: a length, then the text.
    var field: wire.Out = .{ .gpa = b.gpa, .w = b.out.w, .settings = b.session.db.displaySettings() };
    defer field.deinit();
    b.out.settings = field.settings;
    const only = cols.len == 1;
    if (c.format != .binary and c.header != .none) {
        try b.out.begin('d');
        for (cols, 0..) |col, i| {
            if (i > 0) try b.out.int(u8, c.delimiter);
            try copy_data.writeField(b.gpa, &b.out.buf, c, col.name, false, only);
        }
        try b.out.int(u8, '\n');
        try b.out.end();
    }
    var rows: u64 = 0;
    while (more) : (more = stmt.step() catch return b.copyFailed(null)) {
        try b.out.begin('d');
        if (c.format == .binary) {
            if (rows == 0) try b.copyHeader();
            try b.out.int(i16, @intCast(cols.len));
        }
        for (cols, oids, force, 0..) |col, o, f, i| {
            const v = stmt.column(xqlite.Value, i) catch return error.OutOfMemory;
            if (c.format == .binary) {
                if (v == .null) try b.out.int(i32, -1) else b.user_types.writeBinary(&b.out, o, col.type, v) catch |err| switch (err) {
                    error.Unencodable => {
                        b.out.abandon();
                        return b.copyError("22P03", .{ .message = "a value of the result cannot be sent in the binary format of its column's type" });
                    },
                    else => |e| return e,
                };
                continue;
            }
            if (i > 0) try b.out.int(u8, c.delimiter);
            field.abandon();
            if (v != .null) try values.writeText(&field, col.type, v);
            try copy_data.writeField(b.gpa, &b.out.buf, c, if (v == .null) null else field.buf.items[4..], f, only);
        }
        if (c.format != .binary) try b.out.int(u8, '\n');
        try b.out.end();
        rows += 1;
    }
    if (c.format == .binary) {
        try b.out.begin('d');
        if (rows == 0) try b.copyHeader();
        try b.out.int(i16, -1);
        try b.out.end();
    }
    try b.out.empty('c');
    return rows;
}

/// The header of the binary format: no flags, no extension.
fn copyHeader(b: *Backend) !void {
    try b.out.bytes(copy_data.signature);
    try b.out.int(i32, 0);
    try b.out.int(i32, 0);
}

/// COPY ... FROM STDIN: `stmt` run for each line of the client's data.
fn copyIn(b: *Backend, stmt: *xqlite.Stmt, c: *const xqlite.Copy, a: std.mem.Allocator) !?u64 {
    const n = c.columns.len;
    const types = try a.alloc(?xqlite.types.Type, n);
    b.user_types.stale = true;
    const oids = try a.alloc(Oid, n);
    for (types, oids, 1..) |*t, *o, i| {
        t.* = stmt.parameterType(i);
        o.* = try b.typeOid(t.* orelse .{ .logical = .unknown }, stmt.parameterTypeName(i));
    }
    try b.copyResponse('G', c, n);
    try b.flush();

    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(b.gpa);
    var lines: copy_data.Lines = .init(b.gpa, c);
    defer lines.in.deinit();
    var tuples: copy_data.Tuples = .{ .in = .{ .gpa = b.gpa } };
    defer tuples.in.deinit();
    // What a row needs, freed after it.
    var row_arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer row_arena.deinit();
    var rows: u64 = 0;
    var header = c.header;
    const deadline = b.session.db.statementTime(0).?;
    while (true) {
        if (deadline != 0 and b.session.db.statementTime(deadline) == null) return b.copyError("57014", .{ .message = timed_out });
        _ = row_arena.reset(.retain_capacity);
        const ra = row_arena.allocator();
        var at: CopyPlace = .{ .copy = c };
        var fields: std.ArrayList(?[]const u8) = .empty;
        const read: ?[]const ?[]const u8 = if (c.format == .binary) blk: {
            const r = tuples.next(ra, n);
            at.line = tuples.number;
            break :blk r catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NeedMore => {
                    if (try b.copyReceive(&tuples.in, &message)) |why| return b.copyStopped(ra, why, at);
                    continue;
                },
                error.BadData => return b.copyProblem(ra, tuples.problem, at),
            };
        } else blk: {
            const r = lines.next();
            at.line = lines.number;
            const line = r catch |err| switch (err) {
                error.NeedMore => {
                    if (try b.copyReceive(&lines.in, &message)) |why| {
                        if (lines.scan == 0) at.line += 1;
                        return b.copyStopped(ra, why, at);
                    }
                    continue;
                },
                error.BadData => return b.copyProblem(ra, lines.problem, at),
            } orelse break :blk null;
            at.text = line;
            const skip = header == .line;
            if (skip) {
                header = .none;
                continue;
            }
            if (n > 0 or line.len > 0) copy_data.fields(ra, c, line, &fields) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unterminated => return b.copyProblem(ra, .{ .message = "unterminated CSV quoted field" }, at),
            };
            const f = fields.items;
            if (header == .match) {
                header = .none;
                if (try headerProblem(ra, c, f)) |m| return b.copyProblem(ra, .{ .message = m }, at);
                continue;
            }
            if (f.len > n) return b.copyProblem(ra, .{ .message = "extra data after last expected column" }, at);
            if (f.len < n) return b.copyProblem(ra, .{ .message = try std.fmt.allocPrint(ra, "missing data for column \"{s}\"", .{c.columns[f.len].name}) }, at);
            for (c.columns, f) |col, *x| {
                if (x.* == null) {
                    if (col.force_not_null) x.* = c.null_text;
                } else if (col.force_null and std.mem.eql(u8, x.*.?, c.null_text)) x.* = null;
            }
            break :blk f;
        };
        const row = read orelse break;
        for (row, types, oids, c.columns, 1..) |z, t, o, col, i| {
            const v: xqlite.Value = if (z) |x| (if (c.format == .binary) b.user_types.decodeBinary(ra, o, x) else values.decodeText(ra, t, x)) catch |err| {
                at.column = col.name;
                at.value = x;
                const what: struct { [5]u8, []const u8 } = switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidText => if (try values.textProblem(ra, t, x)) |f| .{ f.state, f.msg } else .{ "22P02".*, try std.fmt.allocPrint(ra, "invalid input syntax for type {s}: \"{s}\"", .{ b.typeName(o), x }) },
                    error.OutOfRange => .{ "22003".*, try std.fmt.allocPrint(ra, "value \"{s}\" is out of range for type {s}", .{ x, b.typeName(o) }) },
                    error.OutsideOfTime => .{ "22008".*, values.outsideOfTime(o) },
                    error.InvalidBinary => .{ "22P03".*, "incorrect binary data format" },
                    error.UnsupportedBinary => .{ "0A000".*, try std.fmt.allocPrint(ra, "the binary format is not supported for type {s}", .{b.typeName(o)}) },
                };
                return b.copyError(&what[0], .{ .message = what[1], .context = try at.context(ra) });
            } else .null;
            if (try b.user_types.badLabel(ra, o, v)) |bad| {
                at.column = col.name;
                at.value = z.?;
                return b.copyError("22P02", .{ .message = try std.fmt.allocPrint(ra, "invalid input value for enum {s}: \"{s}\"", .{ bad.type, bad.label }), .context = try at.context(ra) });
            }
            stmt.bindAt(i, v) catch return error.OutOfMemory;
        }
        _ = stmt.step() catch return b.copyRowFailed(ra, stmt, row, types, oids, &at);
        rows += @intCast(@max(b.session.db.changes(), 0));
        stmt.reset();
    }
    return rows;
}

/// Where in the data a COPY is, for the CONTEXT of an error.
const CopyPlace = struct {
    copy: *const xqlite.Copy,
    line: u64 = 0,
    /// The line, once it is read.
    text: ?[]const u8 = null,
    column: ?[]const u8 = null,
    value: []const u8 = "",

    fn context(p: *const CopyPlace, a: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "COPY {s}, line {d}", .{ p.copy.relation, p.line });
        if (p.column) |c| try out.print(a, ", column {s}", .{c});
        if (p.copy.format != .binary) if (if (p.column != null) p.value else p.text) |z| {
            // As much as PostgreSQL quotes, not cut within a character.
            var n = @min(z.len, 100);
            while (n < z.len and n > 0 and z[n] & 0xc0 == 0x80) n -= 1;
            try out.print(a, ": \"{s}{s}\"", .{ z[0..n], if (n < z.len) "..." else "" });
        };
        return out.items;
    }
};

/// What is wrong with the names of a header line (HEADER match), if
/// anything is.
fn headerProblem(a: std.mem.Allocator, c: *const xqlite.Copy, f: []const ?[]const u8) !?[]const u8 {
    if (f.len != c.columns.len) return try std.fmt.allocPrint(a, "wrong number of fields in header line: got {d}, expected {d}", .{ f.len, c.columns.len });
    for (f, c.columns, 1..) |x, col, i| {
        const z = x orelse return try std.fmt.allocPrint(a, "column name mismatch in header line field {d}: got null value (\"{s}\"), expected \"{s}\"", .{ i, c.null_text, col.name });
        if (!std.mem.eql(u8, z, col.name)) return try std.fmt.allocPrint(a, "column name mismatch in header line field {d}: got \"{s}\", expected \"{s}\"", .{ i, z, col.name });
    }
    return null;
}

/// The client's next CopyData into `in`, or its CopyDone; the reason of a
/// CopyFail (in `buf`).
fn copyReceive(b: *Backend, in: *copy_data.Input, buf: *std.ArrayList(u8)) !?[]const u8 {
    while (true) {
        const m = try wire.read(b.c.in(), b.gpa, buf, false, wire.max_message);
        switch (m.type) {
            'd' => try in.add(m.body),
            'c' => in.done = true,
            'f' => {
                var body: Body = .{ .rest = m.body };
                return body.string() catch m.body;
            },
            // Flush and Sync are ignored.
            'H', 'S' => continue,
            else => {
                try b.fatal("08P01", "unexpected message type 0x{X:0>2} during COPY from stdin", .{m.type});
                return error.EndOfStream;
            },
        }
        return null;
    }
}

fn copyStopped(b: *Backend, a: std.mem.Allocator, why: []const u8, at: CopyPlace) !?u64 {
    return b.copyError("57014", .{ .message = try std.fmt.allocPrint(a, "COPY from stdin failed: {s}", .{why}), .context = try at.context(a) });
}

fn copyProblem(b: *Backend, a: std.mem.Allocator, p: copy_data.Problem, at: CopyPlace) !?u64 {
    return b.copyError(p.sqlstate, .{ .message = p.message, .hint = p.hint, .context = try at.context(a) });
}

/// Report the INSERT of a row that failed: the column, if it is a value
/// of it that is not of its type, else the line.
fn copyRowFailed(b: *Backend, a: std.mem.Allocator, stmt: *xqlite.Stmt, row: []const ?[]const u8, types: []const ?xqlite.types.Type, oids: []const Oid, at: *CopyPlace) !?u64 {
    const db = &b.session.db;
    const info = db.lastError() orelse return b.copyFailed(try at.context(a));
    const state = errors.sqlstate(info.code, info.sqlstate);
    // PostgreSQL enters rows in the indexes, and checks foreign keys, when
    // it has read more lines than the one at fault.
    if (std.mem.eql(u8, &state, "23503")) return b.copyFailed(null);
    if (std.mem.eql(u8, &state, "23505")) at.text = null;
    if (info.code == .interrupt or !std.mem.eql(u8, state[0..2], "22")) return b.copyFailed(try at.context(a));
    // Other statements replace the connection's error.
    const e = xqlite.ErrorInfo.splitFields(try a.dupe(u8, info.message), info.fields_at);
    stmt.reset();
    for (at.copy.columns, row, types, oids) |col, z, t, o| {
        const x = z orelse continue;
        if (!try b.rejects(a, t, o, x, at.copy.format == .binary, &state)) continue;
        at.column = col.name;
        at.value = x;
        break;
    }
    const place = try at.context(a);
    return b.copyError(&state, .{
        .message = e.message,
        .detail = e.detail,
        .hint = e.hint,
        .context = if (e.context) |x| try std.fmt.allocPrint(a, "{s}\n{s}", .{ x, place }) else place,
    });
}

/// Whether `z` is no value of type `t`, of OID `o`: too long (22001, which a
/// cast would cut), or the cast fails.
fn rejects(b: *Backend, a: std.mem.Allocator, t: ?xqlite.types.Type, o: Oid, z: []const u8, binary: bool, state: *const [5]u8) !bool {
    if (std.mem.eql(u8, state, "22001")) {
        const n = (t orelse return false).length orelse return false;
        return (std.unicode.utf8CountCodepoints(z) catch z.len) > n;
    }
    const v = (if (binary) b.user_types.decodeBinary(a, o, z) else values.decodeText(a, t, z)) catch return false;
    const digits = if (t) |x| if (x.logical == .numeric) x.precision else null else null;
    const sql = if (digits) |p|
        try std.fmt.allocPrint(a, "SELECT CAST($1 AS numeric({d}, {d}))", .{ p, t.?.scale orelse 0 })
    else
        try std.fmt.allocPrint(a, "SELECT CAST($1 AS {s})", .{b.typeName(o)});
    var st = b.session.db.prepare(sql) catch return false;
    defer st.finalize();
    st.bindAt(1, v) catch return false;
    _ = st.step() catch return true;
    return false;
}

/// The error of statement_timeout; another interrupt is the client's.
const timed_out = "canceling statement due to statement timeout";

/// Report the connection's error, of a COPY, as its failure.
fn copyFailed(b: *Backend, context: ?[]const u8) !?u64 {
    b.out.abandon();
    const info = b.session.db.lastError() orelse return b.copyError("XX000", .{ .message = "unknown error" });
    var f: xqlite.ErrorInfo.Fields = if (info.code == .interrupt and !std.mem.eql(u8, info.message, timed_out)) .{ .message = "canceling statement due to user request" } else info.fields();
    if (f.context == null) f.context = context;
    return b.copyError(&errors.sqlstate(info.code, info.sqlstate), f);
}

fn copyError(b: *Backend, state: *const [5]u8, f: xqlite.ErrorInfo.Fields) !?u64 {
    try b.errorFields("ERROR", state, f, null);
    return null;
}

// ================================================================ messages

/// The OID of a type `t` declared as `name`: PostgreSQL's, or that of a
/// type of the database (usertypes.zig).
fn typeOid(b: *Backend, t: xqlite.types.Type, name: ?[]const u8) !Oid {
    if (name) |z| if (UserTypes.mayBe(t)) if (pg_types.ofName(z)) |o| return o;
    if (name != null and b.user_types.stale and UserTypes.mayBe(t)) try b.user_types.load(&b.session.db);
    return b.user_types.oidOf(t, name);
}

fn columnOid(b: *Backend, c: Column) !Oid {
    return b.typeOid(c.type, c.type_name);
}

/// The types of the database, if one of `oids` is of it.
fn loadUserTypes(b: *Backend, oids: []const Oid) !void {
    for (oids) |o| if (o >= pg_types.first_user_oid) return b.user_types.load(&b.session.db);
}

fn rowDescription(b: *Backend, cols: []const Column, binary: ?[]const bool) !void {
    try b.out.begin('T');
    try b.out.int(i16, @intCast(cols.len));
    for (cols, 0..) |c, i| {
        const o = try b.columnOid(c);
        try b.out.string(c.name);
        try b.out.int(u32, c.table_oid);
        try b.out.int(i16, c.number);
        try b.out.int(u32, o);
        try b.out.int(i16, b.user_types.typeLen(o));
        try b.out.int(i32, pg_types.typeMod(c.type));
        try b.out.int(i16, if (binary) |bin| @intFromBool(bin[i]) else 0);
    }
    try b.out.end();
}

/// A DataRow of the current row, of columns of `types`, sent in text, or
/// in binary where `binary` says (with the columns' `oids`).
fn dataRow(b: *Backend, r: *Session.Row, types: []const xqlite.types.Type, oids: ?[]const Oid, binary: ?[]const bool) !void {
    try b.out.begin('D');
    b.out.settings = b.session.db.displaySettings();
    const n = r.len();
    try b.out.int(i16, @intCast(n));
    for (0..n) |i| {
        const v = r.value(i) catch return error.OutOfMemory;
        const t: xqlite.types.Type = if (i < types.len) types[i] else .{ .logical = .unknown };
        if (v == .null) {
            try b.out.int(i32, -1);
        } else if (binary != null and binary.?[i]) {
            try b.user_types.writeBinary(&b.out, oids.?[i], t, v);
        } else try values.writeText(&b.out, t, v);
    }
    try b.out.end();
}

fn commandComplete(b: *Backend, c: Session.Complete) !void {
    try b.out.begin('C');
    switch (c.command.verb) {
        // SELECT ... INTO: the rows it stored (counted changes).
        .select => try b.out.print("SELECT {d}", .{c.rows + c.changes}),
        .create => if (c.command.as_query) try b.out.print("SELECT {d}", .{c.changes}) else try b.out.print("{f}", .{c.command}),
        .insert => try b.out.print("INSERT 0 {d}", .{c.changes}),
        .update => try b.out.print("UPDATE {d}", .{c.changes}),
        .delete => try b.out.print("DELETE {d}", .{c.changes}),
        .merge => try b.out.print("MERGE {d}", .{c.changes}),
        .truncate => try b.out.print("TRUNCATE TABLE", .{}),
        .execute => try b.out.print("CALL", .{}),
        // Cursors: the rows fetched, the rows moved over (changes).
        .declare => try b.out.print("DECLARE CURSOR", .{}),
        .fetch => try b.out.print("FETCH {d}", .{c.rows}),
        .move => try b.out.print("MOVE {d}", .{c.changes}),
        .close => try b.out.print("CLOSE CURSOR{s}", .{if (c.command.object.len > 0) " ALL" else ""}),
        .lock => try b.out.print("LOCK TABLE", .{}),
        .copy => try b.out.print("COPY {d}", .{c.rows}),
        else => try b.out.print("{f}", .{c.command}),
    }
    try b.out.string("");
    try b.out.end();
}

fn failure(b: *Backend, f: Session.Failure) !void {
    // PostgreSQL's position counts characters from 1.
    const pos: ?usize = if (f.offset) |o| if (o <= b.query.len) (std.unicode.utf8CountCodepoints(b.query[0..o]) catch o) + 1 else null else null;
    // The message's DETAIL, HINT and CONTEXT are fields of their own.
    const fields: xqlite.ErrorInfo.Fields = if (f.code == .interrupt and !std.mem.eql(u8, f.message, timed_out))
        .{ .message = "canceling statement due to user request" }
    else if (f.code == .busy_snapshot)
        .{ .message = "could not serialize access due to concurrent update" }
    else if (f.code.primary() == .busy and std.mem.eql(u8, f.message, "database is locked"))
        .{ .message = "canceling statement due to lock timeout" }
    else
        f.fields();
    try b.errorFields("ERROR", &f.sqlstate, fields, pos);
}

/// A NoticeResponse: the severity of the notice's level, its DETAIL,
/// HINT and CONTEXT.
fn noticeResponse(b: *Backend, n: Session.Notice) !void {
    return b.errorFields(n.level.name(), &n.sqlstate, n.fields, null);
}

fn errorResponse(b: *Backend, severity: []const u8, code: *const [5]u8, message: []const u8, position: ?usize) !void {
    return b.errorFields(severity, code, .{ .message = message }, position);
}

/// errorResponse() of a message with PostgreSQL's fields: D, H and W, and
/// the objects it is about (s, t, c, d, n).
fn errorFields(b: *Backend, severity: []const u8, code: *const [5]u8, f: xqlite.ErrorInfo.Fields, position: ?usize) !void {
    try b.out.begin(if (std.mem.eql(u8, severity, "ERROR") or std.mem.eql(u8, severity, "FATAL")) 'E' else 'N');
    for ([_]u8{ 'S', 'V' }) |k| {
        try b.out.int(u8, k);
        try b.out.string(severity);
    }
    try b.out.int(u8, 'C');
    try b.out.string(code);
    try b.out.int(u8, 'M');
    try b.out.string(f.message);
    if (f.detail) |d| {
        try b.out.int(u8, 'D');
        try b.out.string(d);
    }
    if (f.hint) |h| {
        try b.out.int(u8, 'H');
        try b.out.string(h);
    }
    if (position) |p| {
        try b.out.int(u8, 'P');
        try b.out.print("{d}", .{p});
        try b.out.string("");
    }
    if (f.context) |w| {
        try b.out.int(u8, 'W');
        try b.out.string(w);
    }
    for ("stcdn", f.names.values()) |k, v| if (v) |z| {
        try b.out.int(u8, k);
        try b.out.string(z);
    };
    try b.out.int(u8, 0);
    try b.out.end();
}

/// A FATAL error, sent at once: the connection ends.
fn fatal(b: *Backend, code: *const [5]u8, comptime fmt: []const u8, args: anytype) !void {
    const msg = try std.fmt.allocPrint(b.scratch.allocator(), fmt, args);
    try b.errorResponse("FATAL", code, msg, null);
    try b.flush();
}

/// declaredType() of each of `oids` (0: not declared).
fn declaredTypes(b: *Backend, oids: []const Oid) ![]const ?[]const u8 {
    const declared = try b.scratch.allocator().alloc(?[]const u8, oids.len);
    for (declared, oids) |*d, o| d.* = try b.declaredType(o);
    return declared;
}

/// The type a client declared of a parameter, as a column is declared of
/// it, for the statement to be compiled with; null if the statement tells
/// it: of the string types too, which clients declare of values of other
/// types.
fn declaredType(b: *Backend, o: Oid) !?[]const u8 {
    if (o >= pg_types.first_user_oid) {
        if (b.user_types.stale) try b.user_types.load(&b.session.db);
        const f = b.user_types.find(o) orelse return null;
        return if (f.array) try std.mem.concat(b.scratch.allocator(), u8, &.{ f.t.name, "[]" }) else f.t.name;
    }
    const t = pg_types.typeOf(pg_types.elementOf(o) orelse o) orelse return null;
    return switch (t.logical) {
        .unknown, .text, .varchar, .char, .json, .jsonb => null,
        else => b.typeName(o),
    };
}

/// The name of a type OID, for messages (format_type()'s).
fn typeName(b: *const Backend, o: Oid) []const u8 {
    if (b.user_types.find(o)) |f| return if (f.array) "text[]" else f.t.shown;
    if (pg_types.elementOf(o)) |e| {
        inline for (type_names) |t| if (t[0] == e) return t[1] ++ "[]";
        return "text[]";
    }
    inline for (type_names) |t| if (t[0] == o) return t[1];
    return "text";
}

const type_names = .{
    .{ pg_types.oid.bool, "boolean" },
    .{ pg_types.oid.int2, "smallint" },
    .{ pg_types.oid.int4, "integer" },
    .{ pg_types.oid.int8, "bigint" },
    .{ pg_types.oid.oid, "oid" },
    .{ pg_types.oid.name, "name" },
    .{ pg_types.oid.char, "\"char\"" },
    .{ pg_types.oid.float4, "real" },
    .{ pg_types.oid.float8, "double precision" },
    .{ pg_types.oid.numeric, "numeric" },
    .{ pg_types.oid.bytea, "bytea" },
    .{ pg_types.oid.date, "date" },
    .{ pg_types.oid.time, "time without time zone" },
    .{ pg_types.oid.timetz, "time with time zone" },
    .{ pg_types.oid.timestamp, "timestamp without time zone" },
    .{ pg_types.oid.timestamptz, "timestamp with time zone" },
    .{ pg_types.oid.interval, "interval" },
    .{ pg_types.oid.uuid, "uuid" },
    .{ pg_types.oid.json, "json" },
    .{ pg_types.oid.jsonb, "jsonb" },
    .{ pg_types.oid.varchar, "character varying" },
    .{ pg_types.oid.bpchar, "character" },
    .{ pg_types.oid.inet, "inet" },
    .{ pg_types.oid.cidr, "cidr" },
    .{ pg_types.oid.macaddr, "macaddr" },
    .{ pg_types.oid.macaddr8, "macaddr8" },
};

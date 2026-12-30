//! The PostgreSQL protocol over loopback TCP, with a minimal client of
//! the test's own: the startup and the password exchanges, simple and
//! extended queries, a cancel request. Each answer is written as text, a
//! line a message, up to ReadyForQuery.

const std = @import("std");
const xqlite = @import("xqlite");
const pg_types = xqlite.pg_types;
const server = @import("../root.zig");
const pg = @import("root.zig");

const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;
const b64 = std.base64.standard;

const Server = server.Server(pg.Protocol);

/// A server on a database of its own, on a free port.
const Fixture = struct {
    tmp: testing.TmpDir,
    path_buf: [256]u8 = undefined,
    protocol: pg.Protocol,
    srv: Server,
    running: std.Io.Future(std.Io.Cancelable!void),

    fn start(f: *Fixture, config: pg.Config) !void {
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        const path = try std.fmt.bufPrint(&f.path_buf, ".zig-cache/tmp/{s}/pg.db", .{f.tmp.sub_path});
        f.protocol = .init(io, config);
        f.srv = try Server.init(io, gpa, &f.protocol, .{
            .address = try .parse("127.0.0.1", 0),
            .path = path,
            .max_connections = 4,
        });
        f.running = try io.concurrent(Server.run, .{&f.srv});
    }

    fn stop(f: *Fixture) void {
        f.running.cancel(io) catch {};
        f.srv.deinit();
        f.tmp.cleanup();
    }
};

const Client = struct {
    stream: std.Io.net.Stream = undefined,
    reader: std.Io.net.Stream.Reader = undefined,
    writer: std.Io.net.Stream.Writer = undefined,
    rbuf: [8192]u8 = undefined,
    wbuf: [8192]u8 = undefined,
    msg: std.ArrayList(u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    log: std.ArrayList(u8) = .empty,
    pid: u32 = 0,
    key: u32 = 0,
    server_version: [32]u8 = undefined,
    server_version_len: usize = 0,
    /// Startup parameters after connect()'s own: a name, its value ...
    startup: []const []const u8 = &.{},
    /// The TimeZone of the last ParameterStatus of it, by connect().
    time_zone: [64]u8 = undefined,
    time_zone_len: usize = 0,
    /// answer() ends with a NotificationResponse.
    one_note: bool = false,
    /// answer() tells the table and number of a RowDescription's columns
    /// too (`name:oid[i.number]`: `i` its place in `tables`), and the
    /// objects an ErrorResponse names (s, t, c, d, n).
    all: bool = false,
    tables: []const u32 = &.{},

    /// The next notification, which comes without a question.
    fn notification(c: *Client) ![]const u8 {
        c.one_note = true;
        defer c.one_note = false;
        return c.answer();
    }

    /// Send a query whose answer() is for later.
    fn ask(c: *Client, sql: []const u8) !void {
        c.msg.clearRetainingCapacity();
        try c.str(sql);
        try c.send('Q');
    }

    fn deinit(c: *Client) void {
        c.msg.deinit(gpa);
        c.body.deinit(gpa);
        c.log.deinit(gpa);
    }

    fn open(c: *Client, addr: std.Io.net.IpAddress) !void {
        c.stream = try addr.connect(io, .{ .mode = .stream });
        c.reader = c.stream.reader(io, &c.rbuf);
        c.writer = c.stream.writer(io, &c.wbuf);
    }

    fn close(c: *Client) void {
        c.stream.close(io);
    }

    /// Connect as `user` with `password`, through to ReadyForQuery; the
    /// error message if the server refused.
    fn connect(c: *Client, addr: std.Io.net.IpAddress, user: []const u8, password: []const u8) !?[]const u8 {
        try c.open(addr);
        // SSL first, refused.
        try c.writer.interface.writeInt(u32, 8, .big);
        try c.writer.interface.writeInt(u32, 80877103, .big);
        try c.writer.interface.flush();
        try testing.expectEqual(@as(u8, 'N'), try c.reader.interface.takeByte());

        c.msg.clearRetainingCapacity();
        try c.int(u32, 196608);
        for ([_][]const u8{ "user", user, "database", "x", "application_name", "pgtest" }) |s| try c.str(s);
        for (c.startup) |s| try c.str(s);
        try c.msg.append(gpa, 0);
        try c.writer.interface.writeInt(u32, @intCast(c.msg.items.len + 4), .big);
        try c.writer.interface.writeAll(c.msg.items);
        try c.writer.interface.flush();

        var client_first_bare: [64]u8 = undefined;
        var bare_len: usize = 0;
        var want_sig: [32]u8 = undefined;
        while (true) {
            const t = try c.recv();
            var body = c.body.items;
            switch (t) {
                'R' => {
                    const code = std.mem.readInt(u32, body[0..4], .big);
                    body = body[4..];
                    switch (code) {
                        0 => {},
                        3 => {
                            c.msg.clearRetainingCapacity();
                            try c.str(password);
                            try c.send('p');
                        },
                        5 => {
                            const r = pg.auth.md5Response(user, password, body[0..4].*);
                            c.msg.clearRetainingCapacity();
                            try c.str(&r);
                            try c.send('p');
                        },
                        10 => {
                            try testing.expectEqualStrings("SCRAM-SHA-256\x00\x00", body);
                            const bare = try std.fmt.bufPrint(&client_first_bare, "n=,r=clientnonce{d}", .{c.pid});
                            bare_len = bare.len;
                            c.msg.clearRetainingCapacity();
                            try c.str("SCRAM-SHA-256");
                            try c.int(i32, @intCast(3 + bare.len));
                            try c.msg.appendSlice(gpa, "n,,");
                            try c.msg.appendSlice(gpa, bare);
                            try c.send('p');
                        },
                        11 => {
                            var buf: [256]u8 = undefined;
                            const final, want_sig = try pg.auth.clientFinal(&buf, password, client_first_bare[0..bare_len], body, "n,,");
                            c.msg.clearRetainingCapacity();
                            try c.msg.appendSlice(gpa, final);
                            try c.send('p');
                        },
                        12 => {
                            var enc: [44]u8 = undefined;
                            try testing.expectEqualStrings(b64.Encoder.encode(&enc, &want_sig), body[2..]);
                        },
                        else => return error.UnexpectedAuth,
                    }
                },
                'S' => {
                    const name = std.mem.sliceTo(body, 0);
                    const value = std.mem.sliceTo(body[name.len + 1 ..], 0);
                    if (std.mem.eql(u8, name, "server_version")) {
                        @memcpy(c.server_version[0..value.len], value);
                        c.server_version_len = value.len;
                    }
                    if (std.mem.eql(u8, name, "TimeZone")) {
                        @memcpy(c.time_zone[0..value.len], value);
                        c.time_zone_len = value.len;
                    }
                },
                'K' => {
                    c.pid = std.mem.readInt(u32, body[0..4], .big);
                    c.key = std.mem.readInt(u32, body[4..8], .big);
                },
                'Z' => return null,
                'E' => {
                    c.log.clearRetainingCapacity();
                    try c.describeError(body);
                    return c.log.items;
                },
                else => return error.UnexpectedMessage,
            }
        }
    }

    fn int(c: *Client, comptime T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        try c.msg.appendSlice(gpa, &b);
    }

    fn str(c: *Client, s: []const u8) !void {
        try c.msg.appendSlice(gpa, s);
        try c.msg.append(gpa, 0);
    }

    /// Send c.msg as a message of type `t` (buffered until sync()/query()).
    fn send(c: *Client, t: u8) !void {
        try c.writer.interface.writeByte(t);
        try c.writer.interface.writeInt(u32, @intCast(c.msg.items.len + 4), .big);
        try c.writer.interface.writeAll(c.msg.items);
        try c.writer.interface.flush();
    }

    fn recv(c: *Client) !u8 {
        const t = try c.reader.interface.takeByte();
        const len = try c.reader.interface.takeInt(u32, .big);
        try c.body.resize(gpa, len - 4);
        try c.reader.interface.readSliceAll(c.body.items);
        return t;
    }

    /// The messages up to ReadyForQuery, a line each.
    fn answer(c: *Client) ![]const u8 {
        c.log.clearRetainingCapacity();
        while (true) {
            const t = try c.recv();
            const body = c.body.items;
            switch (t) {
                'T' => {
                    try c.log.append(gpa, 'T');
                    var rest = body[2..];
                    for (0..std.mem.readInt(u16, body[0..2], .big)) |_| {
                        const name = std.mem.sliceTo(rest, 0);
                        rest = rest[name.len + 1 ..];
                        const oid = std.mem.readInt(u32, rest[6..10], .big);
                        const typmod = std.mem.readInt(i32, rest[12..16], .big);
                        const format = std.mem.readInt(u16, rest[16..18], .big);
                        try c.log.print(gpa, " {s}:{d}", .{ name, oid });
                        if (typmod != -1) try c.log.print(gpa, "({d})", .{typmod});
                        if (format == 1) try c.log.appendSlice(gpa, "b");
                        const table = std.mem.readInt(u32, rest[0..4], .big);
                        if (c.all and table != 0) {
                            const i = std.mem.indexOfScalar(u32, c.tables, table) orelse return error.UnknownTable;
                            try c.log.print(gpa, "[{d}.{d}]", .{ i, std.mem.readInt(u16, rest[4..6], .big) });
                        }
                        rest = rest[18..];
                    }
                },
                'D' => {
                    try c.log.append(gpa, 'D');
                    var rest = body[2..];
                    for (0..std.mem.readInt(u16, body[0..2], .big)) |_| {
                        const len = std.mem.readInt(i32, rest[0..4], .big);
                        rest = rest[4..];
                        if (len < 0) {
                            try c.log.appendSlice(gpa, " NULL");
                            continue;
                        }
                        const v = rest[0..@intCast(len)];
                        rest = rest[@intCast(len)..];
                        const printable = for (v) |ch| {
                            if (ch < 0x20 or ch > 0x7e) break false;
                        } else true;
                        if (printable) try c.log.print(gpa, " {s}", .{v}) else try c.log.print(gpa, " 0x{x}", .{v});
                    }
                },
                'C' => try c.log.print(gpa, "C {s}", .{std.mem.sliceTo(body, 0)}),
                'S' => {
                    const name = std.mem.sliceTo(body, 0);
                    try c.log.print(gpa, "S {s} {s}", .{ name, std.mem.sliceTo(body[name.len + 1 ..], 0) });
                },
                'E', 'N' => {
                    try c.log.append(gpa, t);
                    try c.describeError(body);
                },
                't' => {
                    try c.log.append(gpa, 't');
                    for (0..std.mem.readInt(u16, body[0..2], .big)) |i| try c.log.print(gpa, " {d}", .{std.mem.readInt(u32, body[2 + 4 * i ..][0..4], .big)});
                },
                'Z' => {
                    try c.log.print(gpa, "Z {c}\n", .{body[0]});
                    return c.log.items;
                },
                // CopyInResponse waits for data; CopyOutResponse.
                'G', 'H' => {
                    try c.log.print(gpa, "{c} {d}:{d}\n", .{ t, body[0], std.mem.readInt(u16, body[1..3], .big) });
                    if (t == 'G') return c.log.items;
                    continue;
                },
                'd' => {
                    const text = for (body) |ch| {
                        if (ch != '\n' and ch != '\t' and (ch < 0x20 or ch > 0x7e)) break false;
                    } else true;
                    if (text) try c.log.print(gpa, "d {f}", .{std.zig.fmtString(body)}) else try c.log.print(gpa, "d 0x{x}", .{body});
                },
                'A' => {
                    const channel = std.mem.sliceTo(body[4..], 0);
                    const payload = std.mem.sliceTo(body[4 + channel.len + 1 ..], 0);
                    const own = std.mem.readInt(u32, body[0..4], .big) == c.pid;
                    try c.log.print(gpa, "A{s} {s} {s}", .{ if (own) " own" else "", channel, payload[0..@min(payload.len, 20)] });
                    if (c.one_note) {
                        try c.log.append(gpa, '\n');
                        return c.log.items;
                    }
                },
                '1', '2', '3', 'n', 's', 'I', 'c' => try c.log.append(gpa, t),
                else => try c.log.print(gpa, "? {c}", .{t}),
            }
            try c.log.append(gpa, '\n');
        }
    }

    /// " CODE message [@position]" of an ErrorResponse or NoticeResponse,
    /// then " D:detail", " H:hint", " W:context" if it has them.
    fn describeError(c: *Client, body: []const u8) !void {
        var rest = body;
        var code: []const u8 = "";
        var msg: []const u8 = "";
        var pos: []const u8 = "";
        var severity: []const u8 = "";
        var fields: [3][]const u8 = .{ "", "", "" };
        while (rest.len > 0 and rest[0] != 0) {
            const k = rest[0];
            const v = std.mem.sliceTo(rest[1..], 0);
            rest = rest[v.len + 2 ..];
            switch (k) {
                'C' => code = v,
                'M' => msg = v,
                'P' => pos = v,
                'V' => severity = v,
                'D' => fields[0] = v,
                'H' => fields[1] = v,
                'W' => fields[2] = v,
                else => {},
            }
        }
        if (!std.mem.eql(u8, severity, "ERROR")) try c.log.print(gpa, " {s}", .{severity});
        try c.log.print(gpa, " {s} {s}", .{ code, msg });
        if (pos.len > 0) try c.log.print(gpa, " @{s}", .{pos});
        for (fields, "DHW") |f, k| if (f.len > 0) try c.log.print(gpa, " {c}:{s}", .{ k, f });
        if (!c.all) return;
        rest = body;
        while (rest.len > 0 and rest[0] != 0) {
            const v = std.mem.sliceTo(rest[1..], 0);
            if (std.mem.indexOfScalar(u8, "stcdn", rest[0]) != null) try c.log.print(gpa, " {c}={s}", .{ rest[0], v });
            rest = rest[v.len + 2 ..];
        }
    }

    fn query(c: *Client, sql: []const u8) ![]const u8 {
        c.msg.clearRetainingCapacity();
        try c.str(sql);
        try c.send('Q');
        return c.answer();
    }

    fn copyData(c: *Client, data: []const u8) !void {
        c.msg.clearRetainingCapacity();
        try c.msg.appendSlice(gpa, data);
        try c.send('d');
    }

    fn copyDone(c: *Client) ![]const u8 {
        c.msg.clearRetainingCapacity();
        try c.send('c');
        return c.answer();
    }

    fn parse(c: *Client, name: []const u8, sql: []const u8, oids: []const u32) !void {
        c.msg.clearRetainingCapacity();
        try c.str(name);
        try c.str(sql);
        try c.int(u16, @intCast(oids.len));
        for (oids) |o| try c.int(u32, o);
        try c.send('P');
    }

    const Param = union(enum) { null, text: []const u8, binary: []const u8 };

    fn bind(c: *Client, portal: []const u8, stmt: []const u8, params: []const Param, result_formats: []const u16) !void {
        c.msg.clearRetainingCapacity();
        try c.str(portal);
        try c.str(stmt);
        try c.int(u16, @intCast(params.len));
        for (params) |p| try c.int(u16, @intFromBool(p == .binary));
        try c.int(u16, @intCast(params.len));
        for (params) |p| switch (p) {
            .null => try c.int(i32, -1),
            .text, .binary => |v| {
                try c.int(i32, @intCast(v.len));
                try c.msg.appendSlice(gpa, v);
            },
        };
        try c.int(u16, @intCast(result_formats.len));
        for (result_formats) |f| try c.int(u16, f);
        try c.send('B');
    }

    fn describe(c: *Client, kind: u8, name: []const u8) !void {
        c.msg.clearRetainingCapacity();
        try c.msg.append(gpa, kind);
        try c.str(name);
        try c.send('D');
    }

    fn execute(c: *Client, portal: []const u8, max_rows: u32) !void {
        c.msg.clearRetainingCapacity();
        try c.str(portal);
        try c.int(u32, max_rows);
        try c.send('E');
    }

    fn closeStatement(c: *Client, kind: u8, name: []const u8) !void {
        c.msg.clearRetainingCapacity();
        try c.msg.append(gpa, kind);
        try c.str(name);
        try c.send('C');
    }

    fn sync(c: *Client) ![]const u8 {
        c.msg.clearRetainingCapacity();
        try c.send('S');
        return c.answer();
    }

    fn terminate(c: *Client) !void {
        c.msg.clearRetainingCapacity();
        try c.send('X');
    }
};

test "pg: startup, simple queries, errors, transactions" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "alice", ""));
    defer c.close();
    try testing.expectEqualStrings("18.6 (xqlite)", c.server_version[0..c.server_version_len]);
    try testing.expect(c.pid != 0);

    try testing.expectEqualStrings(
        \\C CREATE TABLE
        \\C INSERT 0 3
        \\T id:23 name:1043(14) price:1700(655366) ok:16 data:17 f:701
        \\D 1 apple 1.50 t \x0102 0.1
        \\D 2 pear NULL f NULL 100
        \\D 3 it's 2.00 NULL NULL NULL
        \\C SELECT 3
        \\C UPDATE 1
        \\Z I
        \\
    , try c.query(
        \\CREATE TABLE fruit (id int PRIMARY KEY, name varchar(10), price numeric(10,2), ok boolean, data bytea, f float8);
        \\INSERT INTO fruit VALUES (1, 'apple', 1.5, true, '\x0102'::bytea, 0.1), (2, 'pear', NULL, false, NULL, 100), (3, 'it''s', 2, NULL, NULL, NULL);
        \\SELECT * FROM fruit ORDER BY id;
        \\UPDATE fruit SET price = 1 WHERE id = 2
    ));
    // Expressions; an empty query; an error and its position (from 1, in
    // characters); the statements after it do not run.
    try testing.expectEqualStrings(
        \\T ?column?:23 b:16 t:25
        \\D 2 t x
        \\C SELECT 1
        \\Z I
        \\
    , try c.query("SELECT 1 + 1, 1 < 2 AS b, 'x'::text AS t"));
    try testing.expectEqualStrings("I\nZ I\n", try c.query("  ;"));
    try testing.expectEqualStrings(
        \\E 42601 syntax error at or near ")" @13
        \\Z I
        \\
    , try c.query("SELECT 'é', ) FROM t; SELECT 1"));
    try testing.expectEqualStrings(
        \\E 42P01 relation "nope" does not exist @15
        \\Z I
        \\
    , try c.query("SELECT * FROM nope; SELECT 1"));
    // A failure rolls back the statements of the query before it.
    try testing.expectEqualStrings(
        \\C DELETE 3
        \\E 22012 division by zero
        \\Z I
        \\
    , try c.query("DELETE FROM fruit; SELECT 1/0"));
    try testing.expectEqualStrings("T count:20\nD 3\nC SELECT 1\nZ I\n", try c.query("SELECT count(*) FROM fruit"));
    // The transaction states of ReadyForQuery.
    try testing.expectEqualStrings("C BEGIN\nC DELETE 1\nZ T\n", try c.query("BEGIN; DELETE FROM fruit WHERE id = 1"));
    try testing.expectEqualStrings("E 23505 duplicate key value violates unique constraint \"fruit_pkey\" D:Key (id)=(2) already exists.\nZ E\n", try c.query("INSERT INTO fruit (id) VALUES (2)"));
    try testing.expectEqualStrings("E 25P02 current transaction is aborted, commands ignored until end of transaction block\nZ E\n", try c.query("SELECT 1"));
    try testing.expectEqualStrings("C ROLLBACK\nZ I\n", try c.query("COMMIT"));
    try testing.expectEqualStrings("N WARNING 25P01 there is no transaction in progress\nC COMMIT\nZ I\n", try c.query("COMMIT"));
    // A statement's notices come before its CommandComplete, each time it
    // runs (an extended query's Execute), and client_min_messages leaves
    // them out.
    try testing.expectEqualStrings(
        \\N NOTICE 00000 table "nope" does not exist, skipping
        \\C DROP TABLE
        \\N NOTICE 42P07 relation "fruit" already exists, skipping
        \\C CREATE TABLE
        \\Z I
        \\
    , try c.query("DROP TABLE IF EXISTS nope; CREATE TABLE IF NOT EXISTS fruit (id int)"));
    try c.parse("dn", "DROP VIEW IF EXISTS nope", &.{});
    for (0..2) |_| {
        try c.bind("", "dn", &.{}, &.{});
        try c.execute("", 0);
    }
    try testing.expectEqualStrings(
        \\1
        \\2
        \\N NOTICE 00000 view "nope" does not exist, skipping
        \\C DROP VIEW
        \\2
        \\N NOTICE 00000 view "nope" does not exist, skipping
        \\C DROP VIEW
        \\Z I
        \\
    , try c.sync());
    try testing.expectEqualStrings(
        \\C SET
        \\C DROP TABLE
        \\Z I
        \\
    , try c.query("SET client_min_messages = warning; DROP TABLE IF EXISTS nope"));
    try testing.expectEqualStrings("N WARNING 25P01 there is no transaction in progress\nC COMMIT\nZ I\n", try c.query("COMMIT"));
    try testing.expectEqualStrings("C SET\nZ I\n", try c.query("SET client_min_messages TO error"));
    try testing.expectEqualStrings("C COMMIT\nZ I\n", try c.query("COMMIT"));
    try testing.expectEqualStrings("C RESET\nZ I\n", try c.query("RESET client_min_messages"));
    try testing.expectEqualStrings(
        \\C CREATE SCHEMA
        \\C CREATE TABLE
        \\C CREATE TABLE
        \\N NOTICE 00000 drop cascades to 2 other objects D:drop cascades to table s.a
        \\drop cascades to table s.b
        \\C DROP SCHEMA
        \\Z I
        \\
    , try c.query("CREATE SCHEMA s; CREATE TABLE s.a (x int); CREATE TABLE s.b (x int); DROP SCHEMA s CASCADE"));
    try testing.expectEqualStrings("T count:20\nD 3\nC SELECT 1\nZ I\n", try c.query("SELECT count(*) FROM fruit"));
    // Nor has DDL one: the steps of ADD FOREIGN KEY are queries.
    try testing.expectEqualStrings("C CREATE TABLE\nC CREATE TABLE\nC ALTER TABLE\nC DROP TABLE\nZ I\n", try c.query("CREATE TABLE fa (id int PRIMARY KEY); CREATE TABLE fb (a int); ALTER TABLE fb ADD CONSTRAINT f FOREIGN KEY (a) REFERENCES fa (id); DROP TABLE fb, fa"));
    // SET has no result (the dialect runs set_config()).
    try testing.expectEqualStrings("C SET\nT application_name:25\nD pgtest2\nC SHOW\nS application_name pgtest2\nZ I\n", try c.query("SET application_name = 'pgtest2'; SHOW application_name"));
    // DETAIL, HINT and CONTEXT are fields of their own (D, H, W), cut
    // where the engine wrote them: a quoted value is no field.
    try testing.expectEqualStrings("E 22P02 invalid input syntax for type json @8 D:The input string ended unexpectedly. W:JSON data, line 1: {\nZ I\n", try c.query("SELECT '{'::jsonb"));
    try testing.expectEqualStrings("E 42883 operator does not exist: boolean + integer @13 H:No operator matches the given name and argument types. You might need to add explicit type casts.\nZ I\n", try c.query("SELECT true + 1"));
    try testing.expectEqualStrings("E 22P02 invalid input syntax for type integer: \"1\nHINT:  x\" @8\nZ I\n", try c.query("SELECT E'1\\nHINT:  x'::int"));
    try testing.expectEqualStrings("T t:25\nD character varying(10)\nC SELECT 1\nZ I\n", try c.query("SELECT pg_catalog.format_type(1043, 14) AS t"));
    try c.terminate();
}

test "pg: extended queries" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "bob", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (id int, name text, score float8, ok boolean, data bytea); INSERT INTO t VALUES (1, 'a', 1.5, true, NULL), (2, 'b', 2.5, false, NULL), (3, 'c', NULL, NULL, NULL)");

    // A named statement: its parameter and result types before it runs;
    // a portal fetched a row at a time.
    try c.parse("q", "SELECT id, name, id > $1 AS big FROM t WHERE id >= $1 ORDER BY id", &.{});
    try c.describe('S', "q");
    try c.bind("p", "q", &.{.{ .text = "2" }}, &.{});
    try c.execute("p", 1);
    try c.execute("p", 1);
    try c.execute("p", 1);
    try testing.expectEqualStrings(
        \\1
        \\t 23
        \\T id:23 name:25 big:16
        \\2
        \\D 2 b f
        \\s
        \\D 3 c t
        \\s
        \\C SELECT 0
        \\Z I
        \\
    , try c.sync());

    // Binary parameters and results; the client's parameter types.
    var be8: [8]u8 = undefined;
    std.mem.writeInt(i64, &be8, 3, .big);
    var f8: [8]u8 = undefined;
    std.mem.writeInt(u64, &f8, @bitCast(@as(f64, 9.25)), .big);
    try c.parse("", "INSERT INTO t VALUES ($1, $2, $3, $4, $5)", &.{ 20, 0, 701, 16, 17 });
    try c.bind("", "", &.{ .{ .binary = &be8 }, .{ .text = "d" }, .{ .binary = &f8 }, .{ .binary = "\x01" }, .{ .binary = "\x00\xff" } }, &.{});
    try c.execute("", 0);
    try c.parse("", "SELECT id, score, ok, data, name FROM t WHERE id = $1", &.{});
    try c.bind("", "", &.{.{ .text = "3" }}, &.{1});
    try c.describe('P', "");
    try c.execute("", 0);
    try testing.expectEqualStrings(
        \\1
        \\2
        \\C INSERT 0 1
        \\1
        \\2
        \\T id:23b score:701b ok:16b data:17b name:25b
        \\D 0x00000003 NULL NULL NULL c
        \\D 0x00000003 0x4022800000000000 0x01 0x00ff d
        \\C SELECT 2
        \\Z I
        \\
    , try c.sync());

    // A text parameter that is not of its type; the rest is skipped to
    // Sync, and the implicit transaction rolled back.
    try c.parse("", "DELETE FROM t", &.{});
    try c.bind("", "", &.{}, &.{});
    try c.execute("", 0);
    try c.parse("", "SELECT * FROM t WHERE id = $1", &.{});
    try c.bind("", "", &.{.{ .text = "x" }}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings(
        \\1
        \\2
        \\C DELETE 4
        \\1
        \\E 22P02 invalid input syntax for type integer: "x" W:unnamed portal parameter $1 = '...'
        \\Z I
        \\
    , try c.sync());
    try testing.expectEqualStrings("T count:20\nD 4\nC SELECT 1\nZ I\n", try c.query("SELECT count(*) FROM t"));

    // Errors: no such statement, a statement that does not compile; an
    // empty one; Close.
    try c.bind("", "nope", &.{}, &.{});
    try testing.expectEqualStrings("E 26000 prepared statement \"nope\" does not exist\nZ I\n", try c.sync());
    try c.parse("", "SELECT * FROM nope", &.{});
    try testing.expectEqualStrings("E 42P01 relation \"nope\" does not exist @15\nZ I\n", try c.sync());
    try c.parse("", "", &.{});
    try c.bind("", "", &.{}, &.{});
    try c.describe('P', "");
    try c.execute("", 0);
    try c.closeStatement('S', "q");
    try c.closeStatement('S', "q");
    try testing.expectEqualStrings("1\n2\nn\nI\n3\n3\nZ I\n", try c.sync());

    // In a transaction, a portal lives across Syncs; a failure aborts it.
    _ = try c.query("BEGIN");
    try c.parse("", "SELECT id FROM t ORDER BY id", &.{});
    try c.bind("cur", "", &.{}, &.{});
    try c.execute("cur", 2);
    try testing.expectEqualStrings("1\n2\nD 1\nD 2\ns\nZ T\n", try c.sync());
    try c.execute("cur", 0);
    try testing.expectEqualStrings("D 3\nD 3\nC SELECT 2\nZ T\n", try c.sync());
    try c.parse("", "SELECT 1/0", &.{});
    try c.bind("", "", &.{}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\n2\nE 22012 division by zero\nZ E\n", try c.sync());
    try c.parse("", "SELECT 1", &.{});
    try testing.expectEqualStrings("E 25P02 current transaction is aborted, commands ignored until end of transaction block\nZ E\n", try c.sync());
    try c.parse("", "ROLLBACK", &.{});
    try c.bind("", "", &.{}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\n2\nC ROLLBACK\nZ I\n", try c.sync());

    // Two portals of one statement at once; a portal outlives its
    // statement.
    try c.parse("two", "SELECT id FROM t WHERE id >= $1 ORDER BY id", &.{});
    try c.bind("a", "two", &.{.{ .text = "2" }}, &.{});
    try c.bind("b", "two", &.{.{ .text = "3" }}, &.{});
    try c.execute("a", 1);
    try c.execute("b", 1);
    try c.closeStatement('S', "two");
    try c.execute("a", 0);
    try c.execute("b", 0);
    try testing.expectEqualStrings("1\n2\n2\nD 2\ns\nD 3\ns\n3\nD 3\nD 3\nC SELECT 2\nD 3\nC SELECT 1\nZ I\n", try c.sync());
    // The portals ended with the implicit transaction.
    try c.execute("a", 0);
    try testing.expectEqualStrings("E 34000 portal \"a\" does not exist\nZ I\n", try c.sync());

    // A portal of a statement whose result changed with the schema.
    _ = try c.query("CREATE TABLE w (a int); INSERT INTO w VALUES (1); BEGIN");
    try c.parse("", "SELECT * FROM w", &.{});
    try c.bind("wp", "", &.{}, &.{1});
    _ = try c.sync();
    _ = try c.query("ALTER TABLE w ADD COLUMN b int");
    try c.execute("wp", 0);
    try testing.expectEqualStrings("E 0A000 cached plan must not change result type\nZ E\n", try c.sync());
    _ = try c.query("ROLLBACK");

    // The columns of set-returning functions, described before they run:
    // of their arguments' types, as PostgreSQL has them.
    try c.parse("g", "SELECT pos.n, x, (information_schema._pg_expandarray('{5}'::int2[])).n AS k FROM generate_series(1::int8, 2) pos(n), unnest('{1}'::int2[]) x", &.{});
    try c.describe('S', "g");
    try testing.expectEqualStrings("1\nt\nT n:20 x:21 k:23\nZ I\n", try c.sync());
    // A query of no columns: its rows, of no value.
    try testing.expectEqualStrings("T\nD\nC SELECT 1\nT\nD\nD\nC SELECT 2\nZ I\n", try c.query("SELECT; SELECT FROM (VALUES (1), (2)) v"));
    try c.terminate();
}

test "pg: a long value that cannot be read is in the message" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "bob", ""));
    defer c.close();
    try c.parse("", "SELECT $1", &.{16});
    const long: [300]u8 = @splat('z');
    try c.bind("", "", &.{.{ .text = &long }}, &.{});
    try testing.expectEqualStrings("1\nE 22P02 invalid input syntax for type boolean: \"" ++ long ++ "\" W:unnamed portal parameter $1 = '...'\nZ I\n", try c.sync());
}

test "pg: a session is confined to the database" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "bob", ""));
    defer c.close();
    for ([_][]const u8{ "ATTACH 'x.db' AS x", "PRAGMA xq_dialect = 'sqlite'", "PRAGMA journal_mode = delete" }) |sql|
        try testing.expectEqualStrings("E 42501 not authorized\nZ I\n", try c.query(sql));
    // Refused as VACUUM runs, when it attaches its output.
    try testing.expectEqualStrings("E 42501 authorization denied\nZ I\n", try c.query("VACUUM INTO 'x.db'"));
    try testing.expectEqualStrings("C VACUUM\nZ I\n", try c.query("VACUUM"));
}

test "pg: arrays on the wire" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "bob", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (id int, tags text[], nums int[], flags bool[]); INSERT INTO t VALUES (1, '{a,\"b c\"}', '{1,2}', '{t}'), (2, '{c}', NULL, '{f,NULL}')");
    try testing.expectEqualStrings("T array:1000 int4:1007 text:1009 array:1231\nD {t,f} {1,NULL} {a} {1.50}\nC SELECT 1\nZ I\n", try c.query("SELECT ARRAY[true, false], '{1,NULL}'::int[], '{a}'::text[], ARRAY[1.50]"));

    // The types of arrays: of a parameter compared with ANY, of the
    // columns; a text parameter read as the array it spells.
    try c.parse("q", "SELECT id, tags, nums, nums[1], flags FROM t WHERE id = ANY($1) ORDER BY id", &.{});
    try c.describe('S', "q");
    try c.bind("p", "q", &.{.{ .text = "{1,2}" }}, &.{});
    try c.execute("p", 0);
    try testing.expectEqualStrings(
        \\1
        \\t 1007
        \\T id:23 tags:1009 nums:1007 nums:23 flags:1000
        \\2
        \\D 1 {a,"b c"} {1,2} 1 {t}
        \\D 2 {c} NULL NULL {f,NULL}
        \\C SELECT 2
        \\Z I
        \\
    , try c.sync());

    // The binary format of arrays: a parameter (an int4[] of 2 and 1),
    // the results.
    const param = "\x00\x00\x00\x01" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x17" ++ "\x00\x00\x00\x02\x00\x00\x00\x01" ++
        "\x00\x00\x00\x04\x00\x00\x00\x02" ++ "\x00\x00\x00\x04\x00\x00\x00\x01";
    try c.parse("", "SELECT nums, flags, $1::int[] FROM t WHERE id = ANY($1) ORDER BY id", &.{1007});
    try c.bind("", "", &.{.{ .binary = param }}, &.{1});
    try c.execute("", 0);
    try testing.expectEqualStrings(
        \\1
        \\2
        \\D 0x000000010000000000000017000000020000000100000004000000010000000400000002 0x00000001000000000000001000000001000000010000000101 0x000000010000000000000017000000020000000100000004000000020000000400000001
        \\D NULL 0x00000001000000010000001000000002000000010000000100ffffffff 0x000000010000000000000017000000020000000100000004000000020000000400000001
        \\C SELECT 2
        \\Z I
        \\
    , try c.sync());
    try c.terminate();
}

test "pg: network addresses on the wire" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "bob", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (i inet, c cidr, m macaddr)");
    // Binary parameters and results; a cidr with host bits is none.
    const i = "\x02\x08\x00\x04\x0a\x01\x02\x03";
    const n = "\x02\x08\x01\x04\x0a\x00\x00\x00";
    try c.parse("", "INSERT INTO t VALUES ($1, $2, $3) RETURNING *", &.{ 869, 650, 829 });
    try c.bind("", "", &.{ .{ .binary = i }, .{ .binary = n }, .{ .binary = "\x08\x00\x2b\x01\x02\x03" } }, &.{1});
    try c.execute("", 0);
    try c.parse("", "SELECT i, c, m FROM t WHERE i <<= $1 AND i > $2", &.{});
    try c.bind("", "", &.{ .{ .binary = n }, .{ .text = "9/8" } }, &.{0});
    try c.execute("", 0);
    try testing.expectEqualStrings(
        \\1
        \\2
        \\D 0x020800040a010203 0x020801040a000000 0x08002b010203
        \\C INSERT 0 1
        \\1
        \\2
        \\D 10.1.2.3/8 10.0.0.0/8 08:00:2b:01:02:03
        \\C SELECT 1
        \\Z I
        \\
    , try c.sync());
    try testing.expectEqualStrings(
        \\C BEGIN
        \\C DECLARE CURSOR
        \\T i:869b c:650b
        \\D 0x020800040a010203 0x020801040a000000
        \\C FETCH 1
        \\C COMMIT
        \\Z I
        \\
    , try c.query("BEGIN; DECLARE b BINARY CURSOR FOR SELECT i, c FROM t; FETCH b; COMMIT"));
    try c.terminate();
}

test "pg: the types a client declares choose the operators" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "dee", ""));
    defer c.close();
    _ = try c.query("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy'); CREATE TABLE t (n int)");
    // Networks, not integers shifted; the same after a change of the
    // schema, which compiles the statement again.
    try c.parse("s", "SELECT $1 >> $2, $1", &.{ 869, 869 });
    try c.describe('S', "s");
    try c.bind("", "s", &.{ .{ .text = "10.0.0.0/8" }, .{ .text = "10.1.2.3" } }, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\nt 869 869\nT ?column?:16 ?column?:869\n2\nD t 10.0.0.0/8\nC SELECT 1\nZ I\n", try c.sync());
    _ = try c.query("CREATE TABLE u (n int)");
    try c.bind("", "s", &.{ .{ .text = "10.0.0.0/8" }, .{ .text = "11.1.2.3" } }, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("2\nD f 10.0.0.0/8\nC SELECT 1\nZ I\n", try c.sync());
    // Dates and numbers of no column.
    try c.parse("", "SELECT $1 - $2, $3 / $4", &.{ 1082, 1082, 23, 23 });
    try c.bind("", "", &.{ .{ .text = "2024-03-01" }, .{ .text = "2024-02-01" }, .{ .text = "7" }, .{ .text = "2" } }, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\n2\nD 29 3\nC SELECT 1\nZ I\n", try c.sync());
    // A string type says nothing: the statement tells (JDBC's setString()).
    try c.parse("", "SELECT count(*) FROM t WHERE n = $1", &.{1043});
    try c.bind("", "", &.{.{ .text = "1" }}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\n2\nD 0\nC SELECT 1\nZ I\n", try c.sync());
    try c.terminate();
}

test "pg: uuid on the wire" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "bob", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (id int, u uuid PRIMARY KEY); INSERT INTO t VALUES (1, 'A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11')");
    // Its text and OID; its 16 bytes as a parameter and a result, a text
    // parameter read as uuid_in() reads it.
    try testing.expectEqualStrings("T id:23 u:2950\nD 1 a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11\nC SELECT 1\nZ I\n", try c.query("SELECT id, u FROM t"));
    const ones: [16]u8 = @splat(0x11);
    const bytes = "\xa0\xee\xbc\x99\x9c\x0b\x4e\xf8\xbb\x6d\x6b\xb9\xbd\x38\x0a\x11";
    try c.parse("", "INSERT INTO t VALUES ($1, $2)", &.{ 23, 2950 });
    try c.bind("", "", &.{ .{ .text = "2" }, .{ .binary = &ones } }, &.{});
    try c.execute("", 0);
    try c.parse("", "SELECT id, u FROM t WHERE u = $1 OR u = $2 ORDER BY u", &.{ 2950, 0 });
    try c.bind("", "", &.{ .{ .binary = bytes }, .{ .text = "{11111111111111111111111111111111}" } }, &.{ 0, 1 });
    try c.execute("", 0);
    try testing.expectEqualStrings(
        \\1
        \\2
        \\C INSERT 0 1
        \\1
        \\2
        \\D 2 0x11111111111111111111111111111111
        \\D 1 0xa0eebc999c0b4ef8bb6d6bb9bd380a11
        \\C SELECT 2
        \\Z I
        \\
    , try c.sync());
    try c.terminate();
}

test "pg: dates and times on the wire" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "gina", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (d date, h time, z timetz, ts timestamp, tz timestamptz, a date[])");
    // Days and microseconds from 2000-01-01; a timetz's seconds west.
    try c.parse("", "INSERT INTO t VALUES ($1, $2, $3, $4, $5, $6)", &.{});
    try c.describe('S', "");
    try c.bind("", "", &.{
        .{ .binary = "\xff\xff\xff\xff" },
        .{ .binary = "\x00\x00\x00\x00\x00\x0f\x42\x40" },
        .{ .binary = "\x00\x00\x00\x00\x00\x0f\x42\x40\xff\xff\x81\x70" },
        .{ .binary = "\x00\x00\x00\x00\x00\x00\x00\x01" },
        .{ .binary = "\xff\xff\xff\xff\xff\xff\xff\xff" },
        .{ .binary = "\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04\x3a\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x04\x00\x00\x00\x01" },
    }, &.{});
    try c.execute("", 0);
    // The same values back, and found by a parameter of the type.
    try c.parse("", "SELECT * FROM t WHERE tz = $1 AND ts = $2", &.{});
    try c.bind("", "", &.{ .{ .binary = "\xff\xff\xff\xff\xff\xff\xff\xff" }, .{ .text = "2000-01-01T00:00:00.000001" } }, &.{1});
    try c.execute("", 0);
    try testing.expectEqualStrings(
        \\1
        \\t 1082 1083 1266 1114 1184 1182
        \\n
        \\2
        \\C INSERT 0 1
        \\1
        \\2
        \\D 0xffffffff 0x00000000000f4240 0x00000000000f4240ffff8170 0x0000000000000001 0xffffffffffffffff 0x00000001000000000000043a00000001000000010000000400000001
        \\C SELECT 1
        \\Z I
        \\
    , try c.sync());
    try testing.expectEqualStrings(
        \\T d:1082 h:1083 z:1266 ts:1114 tz:1184 a:1182
        \\D 1999-12-31 00:00:01 00:00:01+09 2000-01-01 00:00:00.000001 1999-12-31 23:59:59.999999+00 {2000-01-02}
        \\C SELECT 1
        \\Z I
        \\
    , try c.query("SELECT * FROM t"));
    // A date out of range, a value of another size.
    for ([_][]const u8{ "\x7f\xff\xff\xfe", "\x00" }, [_][]const u8{ "22008", "08P01" }) |z, code| {
        try c.parse("", "SELECT $1::date", &.{});
        try c.bind("", "", &.{.{ .binary = z }}, &.{});
        const out = try c.sync();
        try testing.expect(std.mem.indexOf(u8, out, code) != null);
    }
    try c.terminate();
}

test "pg: the time zone of the session on the wire" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    // The startup packet's, by its own name, in options; one that is none.
    for ([_][]const []const u8{ &.{ "TimeZone", "asia/seoul" }, &.{ "options", "-c timezone=Asia/Seoul" } }) |startup| {
        var o: Client = .{ .startup = startup };
        defer o.deinit();
        try testing.expectEqual(@as(?[]const u8, null), try o.connect(f.srv.address(), "gina", ""));
        defer o.close();
        try testing.expectEqualStrings("Asia/Seoul", o.time_zone[0..o.time_zone_len]);
        try testing.expectEqualStrings("T timestamptz:1184\nD 2024-01-01 09:00:00+09\nC SELECT 1\nZ I\n", try o.query("SELECT timestamptz '2024-01-01 00:00+00'"));
        try o.terminate();
    }
    {
        var o: Client = .{ .startup = &.{ "timezone", "Mars/Phobos" } };
        defer o.deinit();
        const refused = try o.connect(f.srv.address(), "gina", "");
        defer o.close();
        try testing.expect(std.mem.indexOf(u8, refused.?, "invalid value for parameter \"TimeZone\": \"Mars/Phobos\"") != null);
    }
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "gina", ""));
    defer c.close();
    // The client is told of a change, and of its end.
    try testing.expectEqualStrings("C SET\nS TimeZone Asia/Seoul\nZ I\n", try c.query("SET TIME ZONE 'asia/seoul'"));
    try testing.expectEqualStrings("C BEGIN\nC SET\nC ROLLBACK\nZ I\n", try c.query("BEGIN; SET TIME ZONE 'Europe/Paris'; ROLLBACK"));
    _ = try c.query("CREATE TABLE t (k int, z timestamptz, a timestamptz[], d date)");
    // Text parameters are read in the zone, binary ones are instants.
    try c.parse("", "INSERT INTO t VALUES (1, $1, $2, $3), (2, $4, NULL, NULL)", &.{});
    try c.bind("", "", &.{ .{ .text = "2024-01-01 09:00" }, .{ .text = "{2024-01-01 09:00,infinity}" }, .{ .text = "infinity" }, .{ .binary = "\x00\x00\x00\x00\x00\x00\x00\x00" } }, &.{});
    try c.execute("", 0);
    try c.parse("", "SELECT k, z, a, d FROM t WHERE z = $1", &.{});
    try c.bind("", "", &.{.{ .text = "2024-01-01 00:00+00" }}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings(
        \\1
        \\2
        \\C INSERT 0 2
        \\1
        \\2
        \\D 1 2024-01-01 09:00:00+09 {"2024-01-01 09:00:00+09",infinity} infinity
        \\C SELECT 1
        \\Z I
        \\
    , try c.sync());
    // Binary: the same instant in every zone; the infinities.
    for ([_][]const u8{ "UTC", "America/New_York" }) |z| {
        var buf: [64]u8 = undefined;
        _ = try c.query(try std.fmt.bufPrint(&buf, "SET TIME ZONE '{s}'", .{z}));
        try c.parse("", "SELECT z, d FROM t WHERE k = 1", &.{});
        try c.bind("", "", &.{}, &.{1});
        try c.execute("", 0);
        try testing.expectEqualStrings("1\n2\nD 0x0002b0d5d4e94000 0x7fffffff\nC SELECT 1\nZ I\n", try c.sync());
    }
    try testing.expectEqualStrings("T k:23 z:1184 z:25\nD 1 2023-12-31 19:00:00-05 2023-12-31 19:00:00-05\nD 2 1999-12-31 19:00:00-05 1999-12-31 19:00:00-05\nC SELECT 2\nZ I\n", try c.query("SELECT k, z, z::text FROM t ORDER BY k"));
    // A declared parameter cast to another type is cast in the zone.
    try c.parse("", "SELECT $1::text, $1::date, $1::time", &.{1184});
    try c.bind("", "", &.{.{ .text = "2024-03-10 02:30" }}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\n2\nD 2024-03-10 03:30:00-04 2024-03-10 03:30:00\nC SELECT 1\nZ I\n", try c.sync());
    // Values that are none, in the client's own words.
    for ([_][]const u8{ "2024-01-01 Mars/Phobos", "x", "2024-13-01" }, [_][]const u8{ "E 22023 time zone \"mars/phobos\" not recognized", "E 22007 invalid input syntax for type timestamp with time zone: \"x\"", "E 22008 date/time field value out of range: \"2024-13-01\"" }) |v, want| {
        try c.parse("", "SELECT $1::timestamptz", &.{});
        try c.bind("", "", &.{.{ .text = v }}, &.{});
        const out = try c.sync();
        try testing.expect(std.mem.indexOf(u8, out, want) != null);
    }
    // COPY, both ways.
    try testing.expectEqualStrings("H 0:3\nd 1\\t2023-12-31 19:00:00-05\\tinfinity\\n\nd 2\\t1999-12-31 19:00:00-05\\t\\\\N\\n\nc\nC COPY 2\nZ I\n", try c.query("COPY t (k, z, d) TO STDOUT"));
    try testing.expectEqualStrings("G 0:2\n", try c.query("COPY t (k, z) FROM STDIN"));
    try c.copyData("3\t2024-07-01 00:00\n4\t-infinity\n5\t2024-07-01 00:00 Asia/Seoul\n");
    try testing.expectEqualStrings("C COPY 3\nZ I\n", try c.copyDone());
    _ = try c.query("SET TIME ZONE 'UTC'");
    try testing.expectEqualStrings("T k:23 z:1184\nD 3 2024-07-01 04:00:00+00\nD 4 -infinity\nD 5 2024-06-30 15:00:00+00\nC SELECT 3\nZ I\n", try c.query("SELECT k, z FROM t WHERE k > 2 ORDER BY k"));
    try c.terminate();
}

test "pg: COPY" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "gina", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (a int PRIMARY KEY, b text)");
    // The data in messages cut anywhere, a script around the COPY.
    try testing.expectEqualStrings("T ?column?:23\nD 1\nC SELECT 1\nG 0:2\n", try c.query("SELECT 1; COPY t FROM STDIN; SELECT count(*) FROM t"));
    for ([_][]const u8{ "1\tx", "\\ty\n2", "\t\\", "N\n" }) |d| try c.copyData(d);
    try testing.expectEqualStrings("C COPY 2\nT count:20\nD 2\nC SELECT 1\nZ I\n", try c.copyDone());
    try testing.expectEqualStrings("H 0:2\nd 1\\tx\\\\ty\\n\nd 2\\t\\\\N\\n\nc\nC COPY 2\nZ I\n", try c.query("COPY t TO STDOUT"));
    // A failure takes back the lines before it, and what is sent after it
    // is ignored.
    try testing.expectEqualStrings("G 0:2\n", try c.query("COPY t FROM STDIN"));
    try c.copyData("3\tz\nx\tz\n");
    try testing.expectEqualStrings("E 22P02 invalid input syntax for type integer: \"x\" W:COPY t, line 2, column a: \"x\"\nZ I\n", try c.answer());
    try c.copyData("4\tz\n");
    c.msg.clearRetainingCapacity();
    try c.send('c');
    try testing.expectEqualStrings("T count:20\nD 2\nC SELECT 1\nZ I\n", try c.query("SELECT count(*) FROM t"));
    // The client gives up.
    _ = try c.query("COPY t FROM STDIN");
    try c.copyData("5\tz\n");
    c.msg.clearRetainingCapacity();
    try c.str("no more");
    try c.send('f');
    try testing.expectEqualStrings("E 57014 COPY from stdin failed: no more W:COPY t, line 2\nZ I\n", try c.answer());
    // Binary, by the extended protocol: no parameters, no columns.
    const header = "PGCOPY\n\xff\r\n\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00";
    try c.parse("", "COPY t FROM STDIN (FORMAT binary)", &.{});
    try c.describe('S', "");
    try c.bind("", "", &.{}, &.{});
    try c.execute("", 0);
    c.msg.clearRetainingCapacity();
    try c.send('H');
    try testing.expectEqualStrings("1\nt\nn\n2\nG 1:2\n", try c.answer());
    try c.copyData(header ++ "\x00\x02\x00\x00\x00\x04\x00\x00\x00\x07\x00\x00\x00\x02hi" ++ "\xff\xff");
    c.msg.clearRetainingCapacity();
    try c.send('c');
    try testing.expectEqualStrings("C COPY 1\nZ I\n", try c.sync());
    try testing.expectEqualStrings("H 1:2\nd 0x5047434f50590aff0d0a00000000000000000000020000000400000007000000026869\nd 0xffff\nc\nC COPY 1\nZ I\n", try c.query("COPY (SELECT * FROM t WHERE a = 7) TO STDOUT BINARY"));
    try testing.expectEqualStrings("G 1:2\n", try c.query("COPY t FROM STDIN BINARY"));
    try c.copyData("not the format, and long enough");
    try testing.expectEqualStrings("E 22P04 COPY file signature not recognized W:COPY t, line 0\nZ I\n", try c.answer());
    // In a transaction, a failed COPY fails it.
    _ = try c.query("BEGIN");
    _ = try c.query("COPY t FROM STDIN");
    try c.copyData("1\tagain\n");
    try testing.expectEqualStrings("E 23505 duplicate key value violates unique constraint \"t_pkey\" D:Key (a)=(1) already exists. W:COPY t, line 1\nZ E\n", try c.answer());
    try testing.expectEqualStrings("C ROLLBACK\nZ I\n", try c.query("COMMIT"));
    try c.terminate();
}

test "pg: an error of an extended query is sent before Sync" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "gina", ""));
    defer c.close();
    try c.parse("", "SELECT nope", &.{});
    c.msg.clearRetainingCapacity();
    try c.send('H');
    try testing.expectEqual(@as(u8, 'E'), try c.recv());
    try testing.expectEqualStrings("Z I\n", try c.sync());
    // Types by their names in pg_type.
    try testing.expectEqualStrings("T a:23 b:1007 c:1043(6)\nD 5 {1} ab\nC SELECT 1\nZ I\n", try c.query("SELECT 5::\"pg_catalog\".\"int4\" AS a, '{1}'::_int4 AS b, 'abcd'::\"varchar\"(2) AS c"));
    try c.terminate();
}

test "pg: a parameter that is cast is of the type of the cast" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "hugo", ""));
    defer c.close();
    // Also of the driver's introspection: oid and its array, a vector.
    try c.parse("", "SELECT $1::int, $2::oid[], $3::numeric(5,2), $4::uuid, CAST($5 AS text), $1 + 1, indkey, indclass, indrelid FROM pg_index", &.{});
    try c.describe('S', "");
    try testing.expectEqualStrings(
        \\1
        \\t 23 1028 1700 2950 25
        \\T int4:23 oid:1028 numeric:1700(327686) uuid:2950 text:25 ?column?:23 indkey:22 indclass:30 indrelid:26
        \\Z I
        \\
    , try c.sync());
    try c.terminate();
}

test "pg: enum types on the wire" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "ina", ""));
    defer c.close();
    _ = try c.query("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')");
    _ = try c.query("CREATE TABLE p (n int, m mood, ms mood[])");
    // The OIDs a client reads of pg_type are those of columns and
    // parameters: the array's follows from it.
    const oids = try c.query("SELECT oid, typarray FROM pg_type WHERE typname = 'mood'");
    const row = oids[std.mem.indexOf(u8, oids, "\nD ").? + 3 ..];
    var it = std.mem.tokenizeAny(u8, row, " \n");
    const mood = try std.fmt.parseInt(u32, it.next().?, 10);
    const moods = try std.fmt.parseInt(u32, it.next().?, 10);
    try testing.expect(mood >= pg_types.first_user_oid and moods >= pg_types.first_user_oid and mood != moods);
    var buf: [2048]u8 = undefined;

    // Parameters typed by the statement, in text; the types described.
    try c.parse("i", "INSERT INTO p VALUES ($1, $2, $3) RETURNING *", &.{});
    try c.describe('S', "i");
    try c.bind("", "i", &.{ .{ .text = "1" }, .{ .text = "ok" }, .{ .text = "{ok, sad}" } }, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "1\nt 23 {d} {d}\nT n:23 m:{d} ms:{d}\n2\nD 1 ok {{ok,sad}}\nC INSERT 0 1\nZ I\n", .{ mood, moods, mood, moods }), try c.sync());

    // Declared by the client and in binary: a label is its text, an
    // array's elements are of the enum's OID.
    var array: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&array);
    for ([_]u32{ 1, 0, mood, 2, 1 }) |x| try w.writeInt(u32, x, .big);
    for ([_][]const u8{ "happy", "ok" }) |l| {
        try w.writeInt(u32, @intCast(l.len), .big);
        try w.writeAll(l);
    }
    try c.parse("b", "SELECT m, ms FROM p WHERE m = $1 AND m = ANY ($2)", &.{ mood, moods });
    try c.bind("", "b", &.{ .{ .binary = "ok" }, .{ .binary = w.buffered() } }, &.{1});
    try c.execute("", 0);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "1\n2\nD ok 0x0000000100000000{x:0>8}0000000200000001000000026f6b00000003736164\nC SELECT 1\nZ I\n", .{mood}), try c.sync());

    // No label: at Bind, as PostgreSQL's enum_in() and enum_recv().
    try c.bind("", "b", &.{ .{ .text = "bad" }, .{ .text = "{}" } }, &.{});
    try testing.expectEqualStrings("E 22P02 invalid input value for enum mood: \"bad\" W:unnamed portal parameter $1 = '...'\nZ I\n", try c.sync());
    try c.bind("", "b", &.{ .{ .text = "ok" }, .{ .text = "{ok,bad}" } }, &.{});
    try testing.expectEqualStrings("E 22P02 invalid input value for enum mood: \"bad\" W:unnamed portal parameter $2 = '...'\nZ I\n", try c.sync());

    // A label another statement adds is one at once.
    _ = try c.query("ALTER TYPE mood ADD VALUE 'bad'");
    try c.bind("", "b", &.{ .{ .text = "bad" }, .{ .text = "{}" } }, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("2\nC SELECT 0\nZ I\n", try c.sync());
    try c.terminate();
}

fn canceler(addr: std.Io.net.IpAddress, pid: u32, key: u32, stop: *std.atomic.Value(bool)) void {
    // The interrupt is cleared when a statement starts, so ask until the
    // query fails.
    for (0..1000) |_| {
        if (stop.load(.acquire)) return;
        var c: Client = .{};
        defer c.deinit();
        c.open(addr) catch return;
        c.writer.interface.writeInt(u32, 16, .big) catch return;
        c.writer.interface.writeInt(u32, 80877102, .big) catch return;
        c.writer.interface.writeInt(u32, pid, .big) catch return;
        c.writer.interface.writeInt(u32, key, .big) catch return;
        c.writer.interface.flush() catch return;
        // The server closes the connection without an answer.
        _ = c.reader.interface.takeByte() catch {};
        c.close();
        io.sleep(.fromMilliseconds(5), .awake) catch return;
    }
}

test "pg: a cancel request stops a query" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "u", ""));
    defer c.close();
    var stop: std.atomic.Value(bool) = .init(false);
    var task = try io.concurrent(canceler, .{ f.srv.address(), c.pid, c.key, &stop });
    const got = c.query("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c) SELECT count(*) FROM c");
    stop.store(true, .release);
    task.await(io);
    try testing.expectEqualStrings("E 57014 canceling statement due to user request\nZ I\n", try got);
    try testing.expectEqualStrings("T ?column?:23\nD 1\nC SELECT 1\nZ I\n", try c.query("SELECT 1"));
}

test "pg: password authentication" {
    if (!xqlite.Dialect.postgres.built()) return;
    inline for (.{ .password, .md5, .@"scram-sha-256" }) |method| {
        var f: Fixture = undefined;
        try f.start(.{ .auth = .{ .method = method, .user = "carol", .password = "s3cret" } });
        defer f.stop();
        {
            var c: Client = .{};
            defer c.deinit();
            try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "carol", "s3cret"));
            defer c.close();
            try testing.expectEqualStrings("T ?column?:23\nD 1\nC SELECT 1\nZ I\n", try c.query("SELECT 1"));
        }
        {
            var c: Client = .{};
            defer c.deinit();
            const err = (try c.connect(f.srv.address(), "carol", "wrong")) orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(" FATAL 28P01 password authentication failed for user \"carol\"", err);
            c.close();
        }
        {
            var c: Client = .{};
            defer c.deinit();
            const err = (try c.connect(f.srv.address(), "mallory", "s3cret")) orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(" FATAL 28000 role \"mallory\" does not exist", err);
            c.close();
        }
    }
}

test "pg: catalogs and settings" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "dave", ""));
    defer c.close();
    // ParameterStatus, SHOW and version() name one release.
    var want: [64]u8 = undefined;
    const shown = try std.fmt.bufPrint(&want, "T server_version:25\nD {s}\nC SHOW\nZ I\n", .{c.server_version[0..c.server_version_len]});
    try testing.expectEqualStrings(shown, try c.query("SHOW server_version"));
    try testing.expectEqualStrings("T ?column?:16\nD t\nC SELECT 1\nZ I\n", try c.query("SELECT version() LIKE 'PostgreSQL 18.%' AND current_setting('server_version_num') = '180006'"));
    // The database the client named.
    try testing.expectEqualStrings("T current_database:19\nD x\nC SELECT 1\nZ I\n", try c.query("SELECT current_database()"));
    // RESET: its tag, and the startup packet's value.
    try testing.expectEqualStrings("C SET\nC RESET\nT application_name:25\nD pgtest\nC SHOW\nZ I\n", try c.query("SET application_name = 'x'; RESET application_name; SHOW application_name"));
    // A setting the client is told of: ParameterStatus before
    // ReadyForQuery when its value changed (not when it came back).
    try testing.expectEqualStrings("C SET\nC SET\nS IntervalStyle sql_standard\nS standard_conforming_strings off\nZ I\n", try c.query("SET standard_conforming_strings = of; SET IntervalStyle = SQL_STANDARD"));
    try testing.expectEqualStrings("E 22023 parameter \"standard_conforming_strings\" requires a Boolean value\nZ I\n", try c.query("SET standard_conforming_strings = maybe"));
    try testing.expectEqualStrings("C RESET\nC RESET\nS IntervalStyle postgres\nS standard_conforming_strings on\nZ I\n", try c.query("RESET standard_conforming_strings; RESET IntervalStyle"));
    // The catalogs: OIDs agree, booleans are t/f, the type OIDs are the
    // ones RowDescription uses.
    _ = try c.query("CREATE TABLE book (id integer PRIMARY KEY, title varchar(20))");
    try testing.expectEqualStrings("T ?column?:16 relname:19 relhasindex:16\nD t book t\nC SELECT 1\nZ I\n", try c.query("SELECT c.oid = 'book'::regclass::oid, c.relname, c.relhasindex FROM pg_catalog.pg_class c WHERE c.relname = 'book'"));
    var buf: [256]u8 = undefined;
    const types_ = try std.fmt.bufPrint(&buf, "T attname:19 atttypid:26 atttypmod:23\nD id {d} -1\nD title {d} 24\nC SELECT 2\nZ I\n", .{ pg_types.oid.int4, pg_types.oid.varchar });
    try testing.expectEqualStrings(types_, try c.query("SELECT attname, atttypid, atttypmod FROM pg_attribute WHERE attrelid = 'book'::regclass AND attnum > 0 ORDER BY attnum"));
    // A parameter compared with an INTEGER PRIMARY KEY is an integer.
    try c.parse("q", "SELECT title FROM book WHERE id = $1", &.{});
    try c.describe('S', "q");
    try testing.expectEqualStrings("1\nt 23\nT title:1043(24)\nZ I\n", try c.sync());
    try c.terminate();
}

test "pg: cursors and prepared statements of SQL" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "erin", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (id int, ok boolean); INSERT INTO t VALUES (1, true), (2, false), (3, NULL)");
    try testing.expectEqualStrings(
        \\E 25P01 DECLARE CURSOR can only be used in transaction blocks
        \\Z I
        \\
    , try c.query("DECLARE c CURSOR FOR SELECT id FROM t"));
    // The tags; a FETCH of no row still describes its columns; MOVE sends
    // no row.
    try testing.expectEqualStrings(
        \\C BEGIN
        \\C DECLARE CURSOR
        \\T id:23 ok:16
        \\D 1 t
        \\D 2 f
        \\C FETCH 2
        \\C MOVE 1
        \\T id:23 ok:16
        \\C FETCH 0
        \\C MOVE 3
        \\C CLOSE CURSOR
        \\C CLOSE CURSOR ALL
        \\Z T
        \\
    , try c.query("BEGIN; DECLARE c SCROLL CURSOR FOR SELECT id, ok FROM t ORDER BY id; FETCH 2 c; MOVE ALL c; FETCH c; MOVE BACKWARD ALL c; CLOSE c; CLOSE ALL"));
    // A cursor is a portal to Describe (psycopg's server-side cursor).
    _ = try c.query("DECLARE d CURSOR FOR SELECT ok, id FROM t ORDER BY id");
    try c.describe('P', "d");
    try c.describe('P', "nosuch");
    try testing.expectEqualStrings(
        \\T ok:16 id:23
        \\E 34000 portal "nosuch" does not exist
        \\Z E
        \\
    , try c.sync());
    _ = try c.query("ROLLBACK");
    // EXECUTE has the tag of the statement it runs.
    try testing.expectEqualStrings(
        \\C PREPARE
        \\C INSERT 0 1
        \\C PREPARE
        \\T id:23
        \\D 4
        \\C SELECT 1
        \\C DEALLOCATE ALL
        \\Z I
        \\
    , try c.query("PREPARE i (int) AS INSERT INTO t VALUES ($1); EXECUTE i(4); PREPARE q AS SELECT id FROM t WHERE id > $1; EXECUTE q(3); DEALLOCATE ALL"));
    try testing.expectEqualStrings("C DISCARD ALL\nZ I\n", try c.query("DISCARD ALL"));
    try c.terminate();
}

test "pg: FETCH from a binary cursor sends its rows in binary" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "erin", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (id int, name text, ok boolean, d date); INSERT INTO t VALUES (1, 'ab', true, '2024-01-02'), (2, NULL, false, NULL)");
    // Format 1 in RowDescription and binary values (int4, text, bool,
    // date). A cursor without BINARY, and the embedded API, are unchanged.
    try testing.expectEqualStrings(
        \\C BEGIN
        \\C DECLARE CURSOR
        \\T id:23b name:25b ok:16b d:1082b
        \\D 0x00000001 ab 0x01 0x0000223f
        \\C FETCH 1
        \\T id:23b name:25b ok:16b d:1082b
        \\D 0x00000002 NULL 0x00 NULL
        \\C FETCH 1
        \\C DECLARE CURSOR
        \\T id:23
        \\D 1
        \\C FETCH 1
        \\T name:25 is_binary:16
        \\D b t
        \\D c f
        \\C SELECT 2
        \\C COMMIT
        \\Z I
        \\
    , try c.query("BEGIN; DECLARE b BINARY CURSOR FOR SELECT id, name, ok, d FROM t ORDER BY id; FETCH b; FETCH b; DECLARE c CURSOR FOR SELECT id FROM t ORDER BY id; FETCH c; SELECT name, is_binary FROM pg_cursors ORDER BY name; COMMIT"));
    // LOCK TABLE in the implicit transaction block of a script, as in
    // PostgreSQL; alone, outside a block, an error.
    try testing.expectEqualStrings(
        \\C LOCK TABLE
        \\T id:23
        \\D 1
        \\C SELECT 1
        \\Z I
        \\
    , try c.query("LOCK t IN SHARE MODE NOWAIT; SELECT id FROM t WHERE id = 1"));
    try testing.expectEqualStrings("E 25P01 LOCK TABLE can only be used in transaction blocks\nZ I\n", try c.query("LOCK t"));
    try c.terminate();
}

test "pg wire: a COMMIT that a deferred foreign key fails ends the transaction" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "erin", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE p (a int PRIMARY KEY); CREATE TABLE c (a int REFERENCES p DEFERRABLE INITIALLY DEFERRED)");
    try testing.expectEqualStrings("C BEGIN\nZ T\n", try c.query("BEGIN"));
    try testing.expectEqualStrings("C INSERT 0 1\nZ T\n", try c.query("INSERT INTO c VALUES (7)"));
    const failed = "E 23503 insert or update on table \"c\" violates foreign key constraint \"c_a_fkey\" D:Key (a)=(7) is not present in table \"p\".\n";
    try testing.expectEqualStrings(failed ++ "Z I\n", try c.query("COMMIT"));
    try testing.expectEqualStrings("T count:20\nD 0\nC SELECT 1\nZ I\n", try c.query("SELECT count(*) FROM c"));
    // The extended protocol.
    _ = try c.query("BEGIN; INSERT INTO c VALUES (7)");
    try c.parse("", "COMMIT", &.{});
    try c.bind("", "", &.{}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\n2\n" ++ failed ++ "Z I\n", try c.sync());
    // In a transaction already failed COMMIT is a ROLLBACK.
    _ = try c.query("BEGIN; INSERT INTO c VALUES (7); SELECT 1/0");
    try testing.expectEqualStrings("C ROLLBACK\nZ I\n", try c.query("COMMIT"));
    // The notices of the actions before the one that fails.
    _ = try c.query("CREATE TABLE t (a int, b int); CREATE VIEW v AS SELECT a FROM t; CREATE VIEW w AS SELECT b FROM t");
    try testing.expectEqualStrings(
        \\N NOTICE 00000 drop cascades to view v
        \\E 2BP01 cannot drop column b of table t because other objects depend on it D:view w depends on column b of table t H:Use DROP ... CASCADE to drop the dependent objects too.
        \\Z I
        \\
    , try c.query("ALTER TABLE t DROP COLUMN a CASCADE, DROP COLUMN b"));
    // The SQLSTATE of what the rows fail, in a step of its own.
    _ = try c.query("INSERT INTO t VALUES (1, 1), (1, 2)");
    try testing.expectEqualStrings("E 23502 column \"c\" of relation \"t\" contains null values\nZ I\n", try c.query("ALTER TABLE t ADD COLUMN c int NOT NULL"));
    try testing.expectEqualStrings("E 23514 check constraint \"t_c_check\" of relation \"t\" is violated by some row\nZ I\n", try c.query("ALTER TABLE t ADD COLUMN c int DEFAULT 1 CHECK (c > 1)"));
    try testing.expectEqualStrings("E 23505 could not create unique index \"t_c_key\" D:Key (c)=(1) is duplicated.\nZ I\n", try c.query("ALTER TABLE t ADD COLUMN c int DEFAULT 1 UNIQUE"));
    try testing.expectEqualStrings("E 23503 insert or update on table \"t\" violates foreign key constraint \"t_c_fkey\" D:Key (c)=(1) is not present in table \"p\".\nZ I\n", try c.query("ALTER TABLE t ADD COLUMN c int DEFAULT 1 REFERENCES p"));
    try c.terminate();
}

/// Clients of one server, and its hub.
const Sessions = struct {
    f: Fixture = undefined,
    c: [3]Client = @splat(.{}),

    fn start(s: *Sessions) !void {
        try s.f.start(.{});
        for (&s.c) |*c| try testing.expectEqual(@as(?[]const u8, null), try c.connect(s.f.srv.address(), "u", ""));
    }

    fn stop(s: *Sessions) void {
        for (&s.c) |*c| {
            c.close();
            c.deinit();
        }
        s.f.stop();
        // The last session to leave takes everything with it.
        const h = &s.f.protocol.hub;
        testing.expect(h.members.first == null and h.first == null and h.bytes == 0 and h.locks.count() == 0) catch @panic("the hub is not empty");
    }

    fn expect(s: *Sessions, i: usize, sql: []const u8, want: []const u8) !void {
        try testing.expectEqualStrings(want, try s.c[i].query(sql));
    }

    /// Until `n` sessions wait for a lock.
    fn waiting(s: *Sessions, n: usize) !void {
        const h = &s.f.protocol.hub;
        while (true) {
            var got: usize = 0;
            {
                h.mutex.lockUncancelable(io);
                defer h.mutex.unlock(io);
                var it = h.members.first;
                while (it) |node| : (it = node.next) got += @intFromBool(pg.Hub.Member.of(node).waiting != null);
            }
            if (got == n) return;
            try io.sleep(.fromMilliseconds(2), .awake);
        }
    }
};

test "pg: LISTEN and NOTIFY" {
    if (!xqlite.Dialect.postgres.built()) return;
    var s: Sessions = .{};
    try s.start();
    defer s.stop();
    const a = &s.c[0];
    const b = &s.c[1];
    try s.expect(0, "LISTEN ch", "C LISTEN\nZ I\n");
    try s.expect(0, "LISTEN \"Ch 2\"; LISTEN ch", "C LISTEN\nC LISTEN\nZ I\n");
    try s.expect(0, "SELECT pg_listening_channels()", "T pg_listening_channels:25\nD ch\nD Ch 2\nC SELECT 2\nZ I\n");
    // Told while it waits for nothing; one's own before ReadyForQuery.
    try s.expect(1, "NOTIFY other; NOTIFY ch, 'one'", "C NOTIFY\nC NOTIFY\nZ I\n");
    try testing.expectEqualStrings("A ch one\n", try a.notification());
    try s.expect(0, "NOTIFY \"Ch 2\"", "C NOTIFY\nA own Ch 2 \nZ I\n");
    try s.expect(0, "SELECT pg_notify('ch', 'f')", "T pg_notify:2278\nD \nC SELECT 1\nA own ch f\nZ I\n");
    // Sent by the commit, once each, but for those rolled back.
    _ = try b.query("BEGIN; NOTIFY ch, '1'; NOTIFY ch, '2'; NOTIFY ch, '1'; SAVEPOINT s; NOTIFY ch, '3'; ROLLBACK TO s; NOTIFY ch, '4'");
    try s.expect(0, "SELECT 1", "T ?column?:23\nD 1\nC SELECT 1\nZ I\n");
    _ = try b.query("COMMIT; BEGIN; NOTIFY ch, 'no'; ROLLBACK");
    _ = try b.query("BEGIN; NOTIFY ch, 'no'; SELECT 1/0");
    try s.expect(1, "COMMIT", "C ROLLBACK\nZ I\n");
    _ = try b.query("SELECT pg_notify('ch', 'no'), 1/0");
    try s.expect(1, "NOTIFY ch, 'last'", "C NOTIFY\nZ I\n");
    for ([_][]const u8{ "1", "2", "4", "last" }) |want| {
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "A ch {s}\n", .{want}), try a.notification());
    }
    // A session in a transaction is told at its end.
    try s.expect(0, "BEGIN", "C BEGIN\nZ T\n");
    try s.expect(1, "NOTIFY ch, 'later'", "C NOTIFY\nZ I\n");
    try s.expect(0, "SELECT 1", "T ?column?:23\nD 1\nC SELECT 1\nZ T\n");
    try s.expect(0, "COMMIT", "C COMMIT\nA ch later\nZ I\n");
    // LISTEN and UNLISTEN are of the transaction too.
    _ = try a.query("BEGIN; LISTEN no; UNLISTEN ch; ROLLBACK");
    _ = try b.query("NOTIFY no; NOTIFY ch, 'yes'");
    try testing.expectEqualStrings("A ch yes\n", try a.notification());
    _ = try a.query("BEGIN; UNLISTEN ch");
    _ = try b.query("NOTIFY ch, 'gone'");
    try s.expect(0, "COMMIT", "C COMMIT\nZ I\n");
    // The extended protocol.
    try b.parse("", "SELECT pg_notify($1, $2)", &.{});
    try b.bind("", "", &.{ .{ .text = "Ch 2" }, .{ .text = "ext" } }, &.{});
    try b.execute("", 0);
    try testing.expectEqualStrings("1\n2\nD \nC SELECT 1\nZ I\n", try b.sync());
    try testing.expectEqualStrings("A Ch 2 ext\n", try a.notification());
    try s.expect(0, "DISCARD ALL", "C DISCARD ALL\nZ I\n");
    _ = try b.query("NOTIFY ch; NOTIFY \"Ch 2\"");
    try s.expect(0, "SELECT pg_listening_channels()", "T pg_listening_channels:25\nC SELECT 0\nZ I\n");
}

test "pg: a listener that does not read holds up nobody, and the queue is bounded" {
    if (!xqlite.Dialect.postgres.built()) return;
    var s: Sessions = .{};
    try s.start();
    defer s.stop();
    s.f.protocol.hub.queue_limit = 8 << 20;
    const a = &s.c[0];
    try s.expect(0, "LISTEN ch", "C LISTEN\nZ I\n");
    const fill = "SELECT count(pg_notify('ch', i || repeat('x', 7000))) FROM generate_series(1, 500) i";
    var sent: usize = 0;
    while (true) : (sent += 500) {
        const got = try s.c[1].query(fill);
        if (std.mem.startsWith(u8, got, "T count:20\nD 500\n")) continue;
        try testing.expectEqualStrings("E 54000 too many notifications in the NOTIFY queue\nZ I\n", got);
        break;
    }
    try testing.expect(sent >= 1000);
    // The others go on.
    try s.expect(2, "SELECT pg_notification_queue_usage() > 0.5", "T ?column?:16\nD t\nC SELECT 1\nZ I\n");
    // Nothing is lost or out of order once it reads.
    for (0..sent) |i| {
        var buf: [32]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "A ch {d}xxx", .{i % 500 + 1});
        const got = try a.notification();
        try testing.expectEqualStrings(want, got[0..@min(got.len, want.len)]);
    }
    try s.expect(0, "SELECT pg_notification_queue_usage()", "T pg_notification_queue_usage:701\nD 0\nC SELECT 1\nZ I\n");
    // One that leaves without reading.
    _ = try s.c[1].query(fill);
}

test "pg: advisory locks between sessions" {
    if (!xqlite.Dialect.postgres.built()) return;
    var s: Sessions = .{};
    try s.start();
    defer s.stop();
    const t = "T pg_try_advisory_lock:16\nD t\nC SELECT 1\nZ I\n";
    const f = "T pg_try_advisory_lock:16\nD f\nC SELECT 1\nZ I\n";
    const got = "T pg_advisory_lock:2278\nD \nC SELECT 1\nZ I\n";
    try s.expect(0, "SELECT pg_advisory_lock(1)", got);
    try s.expect(1, "SELECT pg_try_advisory_lock(1)", f);
    try s.expect(1, "SELECT pg_try_advisory_lock(0, 1)", t);
    // The wait holds nothing of the database: others write meanwhile,
    // also when it is in a transaction.
    _ = try s.c[2].query("CREATE TABLE t (a int)");
    try s.c[1].ask("SELECT pg_advisory_lock(1)");
    try s.waiting(1);
    try s.expect(2, "INSERT INTO t VALUES (1)", "C INSERT 0 1\nZ I\n");
    try s.expect(2, "SELECT count(*), sum(granted::int) FROM pg_locks WHERE objsubid = 1", "T count:20 sum:20\nD 2 1\nC SELECT 1\nZ I\n");
    try s.expect(0, "SELECT pg_advisory_unlock(1)", "T pg_advisory_unlock:16\nD t\nC SELECT 1\nZ I\n");
    try testing.expectEqualStrings(got, try s.c[1].answer());
    try s.expect(0, "SELECT pg_advisory_unlock(1)", "T pg_advisory_unlock:16\nN WARNING 01000 you don't own a lock of type ExclusiveLock\nD f\nC SELECT 1\nZ I\n");
    // lock_timeout.
    try s.expect(0, "SET lock_timeout = 20; SELECT pg_advisory_lock(1)", "C SET\nE 55P03 canceling statement due to lock timeout\nZ I\n");
    try s.expect(0, "RESET lock_timeout", "C RESET\nZ I\n");
    // Those of a transaction end with it, and by what fails it.
    _ = try s.c[0].query("BEGIN; SELECT pg_advisory_xact_lock(2); SAVEPOINT s; SELECT pg_advisory_xact_lock(3)");
    try s.expect(2, "SELECT pg_try_advisory_lock(3)", f);
    _ = try s.c[0].query("ROLLBACK TO s");
    try s.expect(2, "SELECT pg_try_advisory_lock(3)", t);
    try s.expect(2, "SELECT pg_try_advisory_lock(2)", f);
    _ = try s.c[0].query("COMMIT");
    try s.expect(2, "SELECT pg_try_advisory_lock(2)", t);
    // A deadlock: the one that waited first fails, the other goes on.
    try s.c[1].ask("SELECT pg_advisory_lock(2)");
    try s.waiting(1);
    try s.c[2].ask("SELECT pg_advisory_lock(1)");
    var want: [300]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "E 40P01 deadlock detected D:Process {d} waits for ExclusiveLock on advisory lock [5,0,2,1]; blocked by process {d}.\nProcess {d} waits for ExclusiveLock on advisory lock [5,0,1,1]; blocked by process {d}. H:See server log for query details.\nZ I\n", .{ s.c[1].pid, s.c[2].pid, s.c[2].pid, s.c[1].pid }), try s.c[1].answer());
    _ = try s.c[1].query("SELECT pg_advisory_unlock_all()");
    try testing.expectEqualStrings(got, try s.c[2].answer());
    _ = try s.c[2].query("SELECT pg_advisory_unlock_all()");
}

test "pg: a deadlock of an advisory lock and the write lock of the file" {
    if (!xqlite.Dialect.postgres.built()) return;
    var s: Sessions = .{};
    try s.start();
    defer s.stop();
    _ = try s.c[2].query("CREATE TABLE t (a int)");
    // 1 has written and waits for the lock of 0, which then is to write:
    // the one that waited first fails, long before the busy timeout, and
    // the other writes once that has ended its transaction.
    _ = try s.c[0].query("SELECT pg_advisory_lock(5)");
    _ = try s.c[1].query("BEGIN; INSERT INTO t VALUES (1)");
    try s.c[1].ask("SELECT pg_advisory_lock(5)");
    try s.waiting(1);
    try s.c[0].ask("INSERT INTO t VALUES (2)");
    var want: [300]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "E 40P01 deadlock detected D:Process {d} waits for ExclusiveLock on advisory lock [5,0,5,1]; blocked by process {d}.\nProcess {d} waits for the write lock of the database file; blocked by process {d}. H:See server log for query details.\nZ E\n", .{ s.c[1].pid, s.c[0].pid, s.c[0].pid, s.c[1].pid }), try s.c[1].answer());
    _ = try s.c[1].query("ROLLBACK");
    try testing.expectEqualStrings("C INSERT 0 1\nZ I\n", try s.c[0].answer());
    // Neither lock alone is one: 1 waits for the lock while 0, which does
    // not have it, waits for the file.
    try s.c[1].ask("BEGIN; INSERT INTO t VALUES (3); SELECT pg_advisory_lock(5)");
    try s.waiting(1);
    try s.c[2].ask("INSERT INTO t VALUES (4)");
    try io.sleep(.fromMilliseconds(1300), .awake);
    try s.waiting(1);
    _ = try s.c[0].query("SELECT pg_advisory_unlock(5)");
    try testing.expectEqualStrings("C BEGIN\nC INSERT 0 1\nT pg_advisory_lock:2278\nD \nC SELECT 1\nZ T\n", try s.c[1].answer());
    _ = try s.c[1].query("COMMIT");
    try testing.expectEqualStrings("C INSERT 0 1\nZ I\n", try s.c[2].answer());
}

test "pg: a wait for an advisory lock ends by a cancel request, a client that leaves and the server's stop" {
    if (!xqlite.Dialect.postgres.built()) return;
    var s: Sessions = .{};
    try s.start();
    defer s.stop();
    _ = try s.c[0].query("SELECT pg_advisory_lock(1)");
    // Canceled: the transaction has failed.
    _ = try s.c[1].query("BEGIN");
    try s.c[1].ask("SELECT pg_advisory_xact_lock(1)");
    try s.waiting(1);
    try testing.expect(s.f.srv.registry.cancel(s.c[1].pid, s.c[1].key));
    try testing.expectEqualStrings("E 57014 canceling statement due to user request\nZ E\n", try s.c[1].answer());
    _ = try s.c[1].query("ROLLBACK");
    // The client goes away: so does the wait.
    try s.c[1].ask("SELECT pg_advisory_lock(1)");
    try s.waiting(1);
    try s.c[1].stream.shutdown(io, .both);
    try s.waiting(0);
    // What the client sent meanwhile is read afterwards.
    try s.c[2].ask("SELECT pg_advisory_lock(1)");
    try s.waiting(1);
    try s.c[2].ask("SELECT 7");
    // The holder leaves: its lock goes to the waiter.
    try s.c[0].stream.shutdown(io, .both);
    try testing.expectEqualStrings("T pg_advisory_lock:2278\nD \nC SELECT 1\nZ I\n", try s.c[2].answer());
    try testing.expectEqualStrings("T ?column?:23\nD 7\nC SELECT 1\nZ I\n", try s.c[2].answer());
    // The server stops (stop()) while one waits and one listens.
    var w: Client = .{};
    defer w.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try w.connect(s.f.srv.address(), "u", ""));
    defer w.close();
    _ = try s.c[2].query("LISTEN ch");
    try w.ask("SELECT pg_advisory_lock(1)");
    try s.waiting(1);
}

/// A client of a server of its own, connected.
const Pair = struct {
    f: Fixture,
    c: Client,

    fn start(p: *Pair) !void {
        try p.f.start(.{});
        errdefer p.f.stop();
        p.c = .{ .all = true };
        try testing.expectEqual(@as(?[]const u8, null), try p.c.connect(p.f.srv.address(), "dave", ""));
    }

    fn stop(p: *Pair) void {
        p.c.terminate() catch {};
        p.c.close();
        p.c.deinit();
        p.f.stop();
    }

    fn expect(p: *Pair, want: []const u8, sql: []const u8) !void {
        try testing.expectEqualStrings(want, try p.c.query(sql));
    }

    fn expectSync(p: *Pair, want: []const u8) !void {
        try testing.expectEqualStrings(want, try p.c.sync());
    }
};

test "pg: an error names its table, column, type and constraint" {
    if (!xqlite.Dialect.postgres.built()) return;
    var p: Pair = undefined;
    try p.start();
    defer p.stop();
    const c = &p.c;
    _ = try c.query(
        \\CREATE TABLE p (id int PRIMARY KEY, email text UNIQUE, v varchar(3), n int NOT NULL, CONSTRAINT small CHECK (n < 10));
        \\CREATE TABLE q (id int PRIMARY KEY, p int CONSTRAINT q_to_p REFERENCES p DEFERRABLE INITIALLY DEFERRED);
        \\INSERT INTO p VALUES (1, 'a', 'x', 1)
    );
    // A script.
    try p.expect("E 23505 duplicate key value violates unique constraint \"p_pkey\" D:Key (id)=(1) already exists. s=public t=p n=p_pkey\nZ I\n", "INSERT INTO p VALUES (1, 'b', 'x', 1)");
    try p.expect("E 23505 duplicate key value violates unique constraint \"p_email_key\" D:Key (email)=(a) already exists. s=public t=p n=p_email_key\nZ I\n", "INSERT INTO p VALUES (2, 'a', 'x', 1)");
    try p.expect("E 23502 null value in column \"n\" of relation \"p\" violates not-null constraint D:Failing row contains (3, c, x, null). s=public t=p c=n\nZ I\n", "INSERT INTO p VALUES (3, 'c', 'x', NULL)");
    try p.expect("E 23514 new row for relation \"p\" violates check constraint \"small\" D:Failing row contains (3, c, x, 11). s=public t=p n=small\nZ I\n", "INSERT INTO p VALUES (3, 'c', 'x', 11)");
    // None: a value of no table's.
    try p.expect("E 22012 division by zero\nZ I\n", "SELECT 1/0");
    // An extended query.
    try c.parse("", "INSERT INTO p VALUES ($1, $2, 'x', 1)", &.{});
    try c.bind("", "", &.{ .{ .text = "1" }, .{ .text = "z" } }, &.{});
    try c.execute("", 0);
    try p.expectSync("1\n2\nE 23505 duplicate key value violates unique constraint \"p_pkey\" D:Key (id)=(1) already exists. s=public t=p n=p_pkey\nZ I\n");
    // COPY.
    try testing.expectEqualStrings("G 0:4\n", try c.query("COPY p FROM STDIN"));
    try c.copyData("1\tq\tx\t1\n");
    try testing.expectEqualStrings("E 23505 duplicate key value violates unique constraint \"p_pkey\" D:Key (id)=(1) already exists. W:COPY p, line 1 s=public t=p n=p_pkey\nZ I\n", try c.copyDone());
    // A constraint checked at COMMIT.
    try p.expect("C BEGIN\nC INSERT 0 1\nZ T\n", "BEGIN; INSERT INTO q VALUES (1, 99)");
    try p.expect("E 23503 insert or update on table \"q\" violates foreign key constraint \"q_to_p\" D:Key (p)=(99) is not present in table \"p\". s=public t=q n=q_to_p\nZ I\n", "COMMIT");
}

test "pg: RowDescription tells the table and number of a column" {
    if (!xqlite.Dialect.postgres.built()) return;
    var p: Pair = undefined;
    try p.start();
    defer p.stop();
    const c = &p.c;
    _ = try c.query(
        \\CREATE TABLE a (id int PRIMARY KEY, gone int, t text);
        \\CREATE TABLE b (id int, a int);
        \\CREATE VIEW v AS SELECT t, id FROM a;
        \\CREATE MATERIALIZED VIEW m AS SELECT id FROM a;
    );
    var oids: [4]u32 = undefined;
    for ([_][]const u8{ "a", "b", "v", "m" }, &oids) |name, *o| {
        var buf: [80]u8 = undefined;
        const got = try c.query(try std.fmt.bufPrint(&buf, "SELECT '{s}'::regclass::oid AS o", .{name}));
        const at = std.mem.indexOf(u8, got, "\nD ").? + 3;
        o.* = try std.fmt.parseInt(u32, std.mem.sliceTo(got[at..], '\n'), 10);
    }
    c.tables = &oids;
    try p.expect("T id:23[0.1] x:25[0.3] ?column?:23 id:23[1.1]\nC SELECT 0\nZ I\n", "SELECT a.id, a.t AS x, a.id + 1, b.id FROM a JOIN b ON b.a = a.id");
    // A view's and a materialized view's columns are theirs; those of a
    // subquery and a WITH query the table's they read.
    try p.expect("T t:25[2.1] id:23[2.2]\nC SELECT 0\nZ I\n", "SELECT * FROM v");
    try p.expect("T id:23[3.1]\nC SELECT 0\nZ I\n", "SELECT * FROM m");
    try p.expect("T t:25[0.3]\nC SELECT 0\nZ I\n", "WITH w AS (SELECT t FROM a) SELECT * FROM (SELECT t FROM w) s");
    // None of a compound's.
    try p.expect("T id:23\nC SELECT 0\nZ I\n", "SELECT id FROM a UNION SELECT id FROM b");
    try p.expect("T t:25[0.3] id:23[0.1]\nD x 1\nC INSERT 0 1\nZ I\n", "INSERT INTO a VALUES (1, 2, 'x') RETURNING t, id");
    try p.expect("C BEGIN\nC DECLARE CURSOR\nT t:25[0.3]\nD x\nC FETCH 1\nC COMMIT\nZ I\n", "BEGIN; DECLARE k CURSOR FOR SELECT t FROM a; FETCH k; COMMIT");
    // Describe, before it runs.
    try c.parse("", "SELECT t, count(*) FROM a WHERE id = $1 GROUP BY t", &.{});
    try c.describe('S', "");
    try p.expectSync("1\nt 23\nT t:25[0.3] count:20\nZ I\n");
}

test "pg: the types of parameters are those PostgreSQL finds" {
    if (!xqlite.Dialect.postgres.built()) return;
    var p: Pair = undefined;
    try p.start();
    defer p.stop();
    const c = &p.c;
    _ = try c.query("CREATE TABLE t (s varchar(10), c char(3), n numeric(10,2), i int, b bool)");
    for ([_]struct { []const u8, []const u8 }{
        // An operator of varchar is text's; what is stored is the column's.
        .{ "SELECT 1 FROM t WHERE s = $1", "25" },
        .{ "SELECT 1 FROM t WHERE s LIKE $1 AND c = $2", "25 1042" },
        .{ "INSERT INTO t VALUES ($1, $2, $3, $4, $5)", "1043 1042 1700 23 16" },
        .{ "UPDATE t SET s = $1 WHERE n > $2", "1043 1700" },
        .{ "SELECT 1 FROM t WHERE $1 LIMIT $2 OFFSET $3", "16 20 20" },
        .{ "SELECT coalesce(i, $1), $2::date FROM t", "23 1082" },
        .{ "SELECT $1", "25" },
    }) |x| {
        try c.parse("", x[0], &.{});
        try c.describe('S', "");
        const got = try c.sync();
        var buf: [80]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "1\nt {s}\n", .{x[1]});
        testing.expectEqualStrings(want, got[0..@min(got.len, want.len)]) catch |err| {
            std.debug.print("{s}\n", .{x[0]});
            return err;
        };
    }
    try c.parse("", "SELECT $2::int", &.{});
    try p.expectSync("E 42P18 could not determine data type of parameter $1\nZ I\n");
}

test "pg: Bind refuses format codes and lengths, a suspended RETURNING counts its rows" {
    if (!xqlite.Dialect.postgres.built()) return;
    var p: Pair = undefined;
    try p.start();
    defer p.stop();
    const c = &p.c;
    try c.parse("q", "SELECT $1::int", &.{});
    try p.expectSync("1\nZ I\n");
    try c.bind("", "q", &.{.{ .binary = "\x00\x01" }}, &.{});
    try p.expectSync("E 08P01 insufficient data left in message W:unnamed portal parameter $1\nZ I\n");
    try c.bind("", "q", &.{.{ .binary = "\x00\x01\x00\x00\x00" }}, &.{});
    try p.expectSync("E 22P03 incorrect binary data format in bind parameter 1 W:unnamed portal parameter $1\nZ I\n");
    try c.bind("", "q", &.{.{ .text = "1" }}, &.{7});
    try p.expectSync("E 22023 unsupported format code: 7\nZ I\n");
    try c.bind("", "none", &.{}, &.{});
    try p.expectSync("E 26000 prepared statement \"none\" does not exist\nZ I\n");
    // Two portals of a statement whose parameters' types were declared:
    // the second is of those types too.
    try c.parse("s", "SELECT $1::int + $2", &.{ 23, 20 });
    try c.bind("p1", "s", &.{ .{ .text = "1" }, .{ .text = "2" } }, &.{});
    try c.bind("p2", "s", &.{ .{ .text = "3" }, .{ .text = "4" } }, &.{});
    try c.describe('P', "p2");
    try c.execute("p1", 0);
    try c.execute("p2", 0);
    try p.expectSync("1\n2\n2\nT ?column?:20\nD 3\nC SELECT 1\nD 7\nC SELECT 1\nZ I\n");
    _ = try c.query("CREATE TABLE t (id int)");
    try c.parse("", "INSERT INTO t VALUES (1), (2), (3) RETURNING id", &.{});
    try c.bind("", "", &.{}, &.{});
    try c.execute("", 2);
    try c.execute("", 0);
    try p.expectSync("1\n2\nD 1\nD 2\ns\nD 3\nC INSERT 0 1\nZ I\n");
}

test "pg: DateStyle and client_encoding are what the server does" {
    if (!xqlite.Dialect.postgres.built()) return;
    var p: Pair = undefined;
    try p.start();
    defer p.stop();
    try p.expect("C SET\nZ I\n", "SET DateStyle TO ISO, MDY");
    try p.expect("C SET\nS DateStyle ISO, DMY\nZ I\n", "SET datestyle = 'dmy'");
    try p.expect("C RESET\nS DateStyle ISO, MDY\nZ I\n", "RESET datestyle");
    try p.expect("E 0A000 invalid value for parameter \"DateStyle\": \"German\" D:xqlite: dates are written in the ISO style only.\nZ I\n", "SET datestyle TO 'German'");
    try p.expect("E 22023 invalid value for parameter \"DateStyle\": \"iso, mdy, dmy\" D:Conflicting \"DateStyle\" specifications.\nZ I\n", "SET datestyle TO iso, mdy, dmy");
    try p.expect("E 22023 invalid value for parameter \"DateStyle\": \"bogus\" D:Unrecognized key word: \"bogus\".\nZ I\n", "SET datestyle TO bogus");
    try p.expect("C SET\nC SET\nZ I\n", "SET client_encoding = 'utf-8'; SET NAMES 'unicode'");
    try p.expect("E 0A000 invalid value for parameter \"client_encoding\": \"latin1\" D:Conversion between LATIN1 and UTF8 is not supported.\nZ I\n", "SET client_encoding = latin1");
    try p.expect("E 22023 invalid value for parameter \"client_encoding\": \"nope\"\nZ I\n", "SET client_encoding = nope");
}

test "pg: the columns of CREATE TABLE AS have the types of the query's" {
    if (!xqlite.Dialect.postgres.built()) return;
    var p: Pair = undefined;
    try p.start();
    defer p.stop();
    const c = &p.c;
    c.all = false;
    _ = try c.query(
        \\CREATE TYPE mood AS ENUM ('sad', 'ok');
        \\CREATE TABLE t (id int, n numeric(10,2), v varchar(4), m mood, ms mood[], iv interval);
        \\INSERT INTO t VALUES (1, 1.5, 'ab', 'ok', '{ok,sad}', '1 day')
    );
    // (A numeric of no scale is stored as its number: 3, not 3.00.)
    try p.expect("C SELECT 1\nT id:23 n:1700(655366) v:1043(8) ?column?:1700 iv:1186\nD 1 1.50 ab 3 1 day\nC SELECT 1\nZ I\n", "CREATE TABLE u AS SELECT id, n, v, n * 2, iv FROM t; SELECT * FROM u");
    try p.expect("E 22001 value too long for type character varying(4)\nZ I\n", "INSERT INTO u (v) VALUES ('abcde')");
    try p.expect("C CREATE TABLE AS\nT count:20\nD 0\nC SELECT 1\nZ I\n", "CREATE TABLE w AS SELECT * FROM t WITH NO DATA; SELECT count(*) FROM w");
    try p.expect("C SELECT 1\nT a:23 b:1700(655366)\nD 1 1.50\nC SELECT 1\nZ I\n", "CREATE TABLE x (a, b) AS SELECT id, n FROM t; SELECT * FROM x");
    try p.expect("C SELECT 1\nT n:1700(655366)\nD 1.50\nC SELECT 1\nZ I\n", "SELECT n INTO y FROM t; SELECT * FROM y");
    try p.expect("E 42601 too many column names were specified\nZ I\n", "CREATE TABLE z (a, b) AS SELECT 1");
    try p.expect("E 22012 division by zero\nZ I\n", "CREATE TABLE z AS SELECT 1 / (id - 1) AS q FROM t");
    try p.expect("E 42P01 relation \"z\" does not exist @15\nZ I\n", "SELECT * FROM z");
    try c.parse("", "CREATE TABLE par AS SELECT $1::int AS a, $2 AS b", &.{ 0, 1082 });
    try c.bind("", "", &.{ .{ .text = "7" }, .{ .text = "2020-01-02" } }, &.{});
    try c.execute("", 0);
    try p.expectSync("1\n2\nC SELECT 1\nZ I\n");
    try p.expect("T a:23 b:1082\nD 7 2020-01-02\nC SELECT 1\nZ I\n", "SELECT * FROM par");
    // The enum and its array, as asyncpg asks for them: typtype is a
    // "char", and the values go in binary.
    try c.parse("", "SELECT typtype, attidentity FROM pg_type t JOIN pg_attribute ON attrelid = 't'::regclass AND attnum = 1 WHERE typname = 'mood'", &.{});
    try c.bind("", "", &.{}, &.{1});
    try c.describe('P', "");
    try c.execute("", 0);
    try p.expectSync("1\n2\nT typtype:18b attidentity:18b\nD e 0x00\nC SELECT 1\nZ I\n");
    try testing.expectEqualStrings("G 1:1\n", try c.query("COPY t (m) FROM STDIN (FORMAT binary)"));
    try c.copyData("PGCOPY\n\xff\r\n\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x01\x00\x00\x00\x03sad\xff\xff");
    try testing.expectEqualStrings("C COPY 1\nZ I\n", try c.copyDone());
    try p.expect("T count:20\nD 1\nC SELECT 1\nZ I\n", "SELECT count(*) FROM t WHERE m = 'sad'");
}

test "pg: a bytea is read as byteain() reads it, from a literal, Bind and COPY" {
    if (!xqlite.Dialect.postgres.built()) return;
    var p: Pair = undefined;
    try p.start();
    defer p.stop();
    const c = &p.c;
    c.all = false;
    _ = try c.query("CREATE TABLE t (id int, y bytea, a bytea[])");
    try p.expect("C INSERT 0 2\nZ I\n", "INSERT INTO t VALUES (1, '\\x01', '{\"\\\\x02\",abc}'), (2, 'abc\\\\000', NULL)");
    try p.expect("T y:17 a:1001\nD \\x01 {\"\\\\x02\",\"\\\\x616263\"}\nC SELECT 1\nZ I\n", "SELECT y, a FROM t WHERE y = '\\x01'");
    try p.expect("E 22023 invalid hexadecimal digit: \"z\" @26\nZ I\n", "INSERT INTO t VALUES (3, '\\xzz')");
    // A driver's string of no type, and one it says is a text.
    for ([_]u32{ 0, 25 }) |oid| {
        try c.parse("", "SELECT id FROM t WHERE y = $1", &.{oid});
        try c.bind("", "", &.{.{ .text = "\\x01" }}, &.{});
        try c.execute("", 0);
        try p.expectSync("1\n2\nD 1\nC SELECT 1\nZ I\n");
        try c.parse("", "INSERT INTO t (y) VALUES ($1)", &.{oid});
        try c.bind("", "", &.{.{ .text = "\\x0" }}, &.{});
        try c.execute("", 0);
        try p.expectSync("1\nE 22023 invalid hexadecimal data: odd number of digits W:unnamed portal parameter $1 = '...'\nZ I\n");
    }
    try testing.expectEqualStrings("G 0:2\n", try c.query("COPY t (id, y) FROM STDIN"));
    try c.copyData("7\t\\\\x0708\n8\tq\\\\001\n");
    try testing.expectEqualStrings("C COPY 2\nZ I\n", try c.copyDone());
    try p.expect("T y:17\nD \\x0708\nD \\x7101\nC SELECT 2\nZ I\n", "SELECT y FROM t WHERE id > 6 ORDER BY id");
    try testing.expectEqualStrings("G 0:2\n", try c.query("COPY t (id, y) FROM STDIN"));
    try c.copyData("9\t\\\\x0g\n");
    try testing.expectEqualStrings("E 22023 invalid hexadecimal digit: \"g\" W:COPY t, line 1, column y: \"\\x0g\"\nZ I\n", try c.copyDone());
}

test "pg: an identifier longer than 63 bytes is cut, with a notice" {
    if (!xqlite.Dialect.postgres.built()) return;
    var p: Pair = undefined;
    try p.start();
    defer p.stop();
    const c = &p.c;
    c.all = false;
    const cut = "i23456789_" ++ "i23456789_" ++ "i23456789_" ++ "i23456789_" ++ "i23456789_" ++ "i23456789_" ++ "i23";
    const long = cut ++ "_and_more";
    const told = "N NOTICE 42622 identifier \"" ++ long ++ "\" will be truncated to \"" ++ cut ++ "\"\n";
    _ = try c.query("CREATE TABLE t (a int, b int)");
    try p.expect(told ++ "C CREATE INDEX\nZ I\n", "CREATE INDEX " ++ long ++ " ON t (a)");
    // (A statement that does not compile has no notices: docs/server.md.)
    try p.expect("E 42P07 relation \"" ++ cut ++ "\" already exists\nZ I\n", "CREATE INDEX " ++ long ++ " ON t (b)");
    try p.expect("T relname:19\nD " ++ cut ++ "\nC SELECT 1\nZ I\n", "SELECT relname FROM pg_class WHERE relname = '" ++ long ++ "'");
    try p.expect(told ++ "H 0:1\nd 1\\n\nc\nC COPY 1\nZ I\n", "COPY (SELECT 1 AS " ++ long ++ ") TO STDOUT");
    try p.expect(told ++ "C DROP INDEX\nZ I\n", "DROP INDEX " ++ long);
    try p.expect(told ++ "T " ++ cut ++ ":23\nD 1\nC SELECT 1\nZ I\n", "SELECT 1 AS " ++ long);
}

/// A client of its own that runs `script` `times` times, each time to its
/// end (with `retry`, again after 40001); what it was answered last if
/// another error came.
fn writer(addr: std.Io.net.IpAddress, script: []const []const u8, times: usize, retry: bool, failed: *std.atomic.Value(u32)) void {
    var c: Client = .{};
    defer c.deinit();
    if ((c.connect(addr, "w", "") catch return) != null) return;
    defer c.close();
    var i: usize = 0;
    next: while (i < times) {
        for (script) |sql| {
            const got = c.query(sql) catch "E lost";
            if (!std.mem.startsWith(u8, got, "E ") and std.mem.indexOf(u8, got, "\nE ") == null) continue;
            if (retry and std.mem.indexOf(u8, got, "E 40001 could not serialize access due to concurrent update") != null) {
                _ = c.query("ROLLBACK") catch {};
                continue :next;
            }
            std.debug.print("writer: {s}: {s}\n", .{ sql, got });
            _ = failed.fetchAdd(1, .monotonic);
            return;
        }
        i += 1;
    }
}

fn expectAnswer(c: *Client, sql: []const u8, want: []const u8) !void {
    const got = try c.query(sql);
    testing.expectEqualStrings(want, got) catch |err| {
        std.debug.print("{s}\n", .{sql});
        return err;
    };
}

test "pg wire: transactions of several clients wait for each other" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "erin", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (id int PRIMARY KEY, n int); INSERT INTO t VALUES (1, 0); CREATE TABLE s (id serial PRIMARY KEY, n int)");
    const up = "UPDATE t SET n = n + 1 WHERE id = 1";
    const scripts = [_]struct { []const []const u8, bool }{
        .{ &.{ "BEGIN", up, "COMMIT" }, false },
        .{ &.{ "BEGIN", "SELECT * FROM t", "SAVEPOINT a", up, "RELEASE a", "COMMIT" }, false },
        .{ &.{ "BEGIN", "SELECT n FROM t FOR UPDATE", up, "COMMIT" }, false },
        // The implicit transaction of a script.
        .{ &.{"SELECT 1 FROM t; " ++ up}, false },
        .{ &.{ "BEGIN", "SELECT nextval('s_id_seq') FROM t", up, "COMMIT" }, false },
        // DDL, compiled as another client changes the schema.
        .{ &.{ "CREATE TEMP TABLE x (a int PRIMARY KEY)", "CREATE TABLE IF NOT EXISTS y (b int UNIQUE)", "ALTER TABLE t ADD COLUMN IF NOT EXISTS z int", "DROP TABLE x", up }, false },
        // A snapshot that is kept: PostgreSQL's error, and again.
        .{ &.{ "BEGIN ISOLATION LEVEL REPEATABLE READ", "SELECT n FROM t", up, "COMMIT" }, true },
    };
    var total: usize = 0;
    for (scripts) |s| {
        var failed: std.atomic.Value(u32) = .init(0);
        var tasks: [3]std.Io.Future(void) = undefined;
        for (&tasks) |*t| t.* = try io.concurrent(writer, .{ f.srv.address(), s[0], 6, s[1], &failed });
        for (&tasks) |*t| t.await(io);
        try testing.expectEqual(@as(u32, 0), failed.load(.monotonic));
        total += 3 * 6;
        // No update is lost.
        var buf: [64]u8 = undefined;
        try expectAnswer(&c, "SELECT n FROM t", try std.fmt.bufPrint(&buf, "T n:23\nD {d}\nC SELECT 1\nZ I\n", .{total}));
    }
}

test "pg wire: what a transaction sees of another, NOWAIT, and a canceled wait" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var a: Client = .{};
    defer a.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try a.connect(f.srv.address(), "a", ""));
    defer a.close();
    var b: Client = .{};
    defer b.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try b.connect(f.srv.address(), "b", ""));
    defer b.close();
    _ = try a.query("CREATE TABLE t (n int); INSERT INTO t VALUES (1)");
    // READ COMMITTED: each statement sees what was committed, tables too.
    _ = try a.query("BEGIN; SELECT * FROM t");
    _ = try b.query("INSERT INTO t VALUES (2); CREATE TABLE u (x int)");
    try expectAnswer(&a, "SELECT count(*) FROM t", "T count:20\nD 2\nC SELECT 1\nZ T\n");
    try expectAnswer(&a, "SELECT * FROM u", "T x:23\nC SELECT 0\nZ T\n");
    _ = try a.query("COMMIT");
    // REPEATABLE READ: the first query's snapshot, not BEGIN's.
    _ = try a.query("BEGIN ISOLATION LEVEL REPEATABLE READ");
    _ = try b.query("INSERT INTO t VALUES (3)");
    try expectAnswer(&a, "SELECT count(*) FROM t", "T count:20\nD 3\nC SELECT 1\nZ T\n");
    _ = try b.query("INSERT INTO t VALUES (4)");
    try expectAnswer(&a, "SELECT count(*) FROM t", "T count:20\nD 3\nC SELECT 1\nZ T\n");
    try expectAnswer(&a, "UPDATE t SET n = 0", "E 40001 could not serialize access due to concurrent update\nZ E\n");
    try expectAnswer(&a, "SELECT 1", "E 25P02 current transaction is aborted, commands ignored until end of transaction block\nZ E\n");
    try expectAnswer(&a, "COMMIT", "C ROLLBACK\nZ I\n");
    // LOCK TABLE ... IN SHARE MODE: what it read does not change unseen.
    _ = try a.query("BEGIN; LOCK TABLE t IN SHARE MODE; SELECT count(*) FROM t");
    _ = try b.query("INSERT INTO t VALUES (5)");
    try expectAnswer(&a, "SELECT count(*) FROM t", "T count:20\nD 4\nC SELECT 1\nZ T\n");
    try expectAnswer(&a, "DELETE FROM t", "E 40001 could not serialize access due to concurrent update\nZ E\n");
    _ = try a.query("ROLLBACK");
    // FOR UPDATE holds the lock; NOWAIT does not wait for it.
    _ = try b.query("BEGIN; SELECT * FROM t FOR UPDATE");
    _ = try a.query("BEGIN; CREATE TEMP TABLE mine (x int); INSERT INTO mine VALUES (1); SAVEPOINT s");
    try expectAnswer(&a, "SELECT n FROM t FOR SHARE NOWAIT", "E 55P03 could not obtain lock on row in relation \"t\"\nZ E\n");
    try expectAnswer(&a, "ROLLBACK TO s", "C ROLLBACK\nZ T\n");
    // A cancel request ends the wait; the block is failed, not gone.
    var stop: std.atomic.Value(bool) = .init(false);
    var task = try io.concurrent(canceler, .{ f.srv.address(), a.pid, a.key, &stop });
    const got = a.query("UPDATE t SET n = 0");
    stop.store(true, .release);
    task.await(io);
    try testing.expectEqualStrings("E 57014 canceling statement due to user request\nZ E\n", try got);
    try expectAnswer(&a, "ROLLBACK TO s; SELECT x FROM mine", "C ROLLBACK\nT x:23\nD 1\nC SELECT 1\nZ T\n");
    _ = try b.query("COMMIT");
    // A statement that writes, canceled: SQLite rolls back all of the
    // transaction, which stays failed to the client.
    _ = try a.query("INSERT INTO t VALUES (6)");
    stop.store(false, .release);
    task = try io.concurrent(canceler, .{ f.srv.address(), a.pid, a.key, &stop });
    const got2 = a.query("INSERT INTO t WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c) SELECT count(*) FROM c");
    stop.store(true, .release);
    task.await(io);
    try testing.expectEqualStrings("E 57014 canceling statement due to user request\nZ E\n", try got2);
    try expectAnswer(&a, "INSERT INTO t VALUES (7)", "E 25P02 current transaction is aborted, commands ignored until end of transaction block\nZ E\n");
    try expectAnswer(&a, "COMMIT", "C ROLLBACK\nZ I\n");
    try expectAnswer(&a, "SELECT count(*) FROM t WHERE n > 5", "T count:20\nD 0\nC SELECT 1\nZ I\n");
}

test "pg wire: READ ONLY, the transaction's settings, blocks and tags" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "erin", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE t (n int)");
    try expectAnswer(&c, "START TRANSACTION READ ONLY, ISOLATION LEVEL SERIALIZABLE", "C START TRANSACTION\nZ T\n");
    try expectAnswer(&c, "SHOW transaction_isolation; SHOW transaction_read_only", "T transaction_isolation:25\nD serializable\nC SHOW\nT transaction_read_only:25\nD on\nC SHOW\nZ T\n");
    try expectAnswer(&c, "INSERT INTO t VALUES (1)", "E 25006 cannot execute INSERT in a read-only transaction\nZ E\n");
    try expectAnswer(&c, "COMMIT AND CHAIN", "C ROLLBACK\nZ T\n");
    try expectAnswer(&c, "COPY t FROM STDIN", "E 25006 cannot execute COPY FROM in a read-only transaction\nZ E\n");
    _ = try c.query("ROLLBACK");
    // The extended protocol: refused where it runs.
    _ = try c.query("BEGIN READ ONLY");
    try c.parse("", "SELECT n FROM t FOR UPDATE", &.{});
    try c.bind("", "", &.{}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\n2\nE 25006 cannot execute SELECT FOR UPDATE in a read-only transaction\nZ E\n", try c.sync());
    _ = try c.query("ROLLBACK");
    // The client is told of the default, which each statement alone obeys.
    try expectAnswer(&c, "SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY", "C SET\nS default_transaction_read_only on\nZ I\n");
    try expectAnswer(&c, "TRUNCATE t", "E 25006 cannot execute TRUNCATE TABLE in a read-only transaction\nZ I\n");
    try expectAnswer(&c, "BEGIN READ WRITE; INSERT INTO t VALUES (1); COMMIT", "C BEGIN\nC INSERT 0 1\nC COMMIT\nZ I\n");
    _ = try c.query("RESET default_transaction_read_only");
    // Blocks: the implicit one of a script is not the client's.
    try expectAnswer(&c, "SAVEPOINT a", "E 25P01 SAVEPOINT can only be used in transaction blocks\nZ I\n");
    try expectAnswer(&c, "SELECT 1; RELEASE a", "T ?column?:23\nD 1\nC SELECT 1\nE 25P01 RELEASE SAVEPOINT can only be used in transaction blocks\nZ I\n");
    try expectAnswer(&c, "INSERT INTO t VALUES (2); COMMIT; SELECT 1/0", "C INSERT 0 1\nN WARNING 25P01 there is no transaction in progress\nC COMMIT\nE 22012 division by zero\nZ I\n");
    try expectAnswer(&c, "SELECT count(*) FROM t", "T count:20\nD 2\nC SELECT 1\nZ I\n");
    try expectAnswer(&c, "SET LOCAL application_name = 'x'; SHOW application_name", "C SET\nT application_name:25\nD x\nC SHOW\nZ I\n");
    try expectAnswer(&c, "SELECT 1; BEGIN ISOLATION LEVEL SERIALIZABLE", "T ?column?:23\nD 1\nC SELECT 1\nE 25001 SET TRANSACTION ISOLATION LEVEL must be called before any query\nZ I\n");
    try expectAnswer(&c, "BEGIN; BEGIN", "C BEGIN\nN WARNING 25001 there is already a transaction in progress\nC BEGIN\nZ T\n");
    try expectAnswer(&c, "ROLLBACK; ROLLBACK", "C ROLLBACK\nN WARNING 25P01 there is no transaction in progress\nC ROLLBACK\nZ I\n");
}

test "pg wire: statement_timeout and lock_timeout" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var a: Client = .{};
    defer a.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try a.connect(f.srv.address(), "a", ""));
    defer a.close();
    var b: Client = .{};
    defer b.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try b.connect(f.srv.address(), "b", ""));
    defer b.close();
    const late = "E 57014 canceling statement due to statement timeout\n";
    const locked = "E 55P03 canceling statement due to lock timeout\n";
    const endless = "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c) SELECT count(*) FROM c";
    _ = try a.query("CREATE TABLE t (n int); INSERT INTO t VALUES (1)");
    // The statement's time; each of a script has its own.
    // (A SET in the script that fails would be undone.)
    _ = try a.query("SET statement_timeout = '30ms'");
    try expectAnswer(&a, "SELECT 1; " ++ endless, "T ?column?:23\nD 1\nC SELECT 1\n" ++ late ++ "Z I\n");
    try expectAnswer(&a, "BEGIN; " ++ endless, "C BEGIN\n" ++ late ++ "Z E\n");
    try expectAnswer(&a, "ROLLBACK", "C ROLLBACK\nZ I\n");
    try expectAnswer(&a, "INSERT INTO t " ++ endless, late ++ "Z I\n");
    // One that gives rows is ended between them too.
    const got = try a.query("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c) SELECT n FROM c");
    try testing.expect(std.mem.endsWith(u8, got, "\n" ++ late ++ "Z I\n"));
    // An extended query.
    try a.parse("", endless, &.{});
    try a.bind("", "", &.{}, &.{});
    try a.execute("", 0);
    try testing.expectEqualStrings("1\n2\n" ++ late ++ "Z I\n", try a.sync());
    // SET LOCAL, RESET.
    try expectAnswer(&a, "BEGIN; SET LOCAL statement_timeout = '90000'; SHOW statement_timeout; COMMIT; SHOW statement_timeout", "C BEGIN\nC SET\nT statement_timeout:25\nD 90s\nC SHOW\nC COMMIT\nT statement_timeout:25\nD 30ms\nC SHOW\nZ I\n");
    _ = try a.query("RESET statement_timeout");
    try expectAnswer(&a, "SET statement_timeout = '5S'", "E 22023 invalid value for parameter \"statement_timeout\": \"5S\" H:Valid units for this parameter are \"us\", \"ms\", \"s\", \"min\", \"h\", and \"d\".\nZ I\n");
    // The wait for the write lock: of a statement alone, of one in a
    // transaction that has read, within the time of the statement.
    _ = try b.query("BEGIN; UPDATE t SET n = 2");
    _ = try a.query("SET lock_timeout = 40");
    try expectAnswer(&a, "UPDATE t SET n = 3", locked ++ "Z I\n");
    try expectAnswer(&a, "BEGIN; SELECT n FROM t; UPDATE t SET n = 3", "C BEGIN\nT n:23\nD 1\nC SELECT 1\n" ++ locked ++ "Z E\n");
    _ = try a.query("ROLLBACK; SET lock_timeout = '1h'; SET statement_timeout = 40");
    try expectAnswer(&a, "UPDATE t SET n = 3", late ++ "Z I\n");
    try expectAnswer(&a, "BEGIN; SELECT n FROM t FOR UPDATE", "C BEGIN\n" ++ late ++ "Z E\n");
    // A cancel request ends the wait of a statement alone.
    _ = try a.query("ROLLBACK; RESET statement_timeout");
    var stop: std.atomic.Value(bool) = .init(false);
    var task = try io.concurrent(canceler, .{ f.srv.address(), a.pid, a.key, &stop });
    const canceled = a.query("UPDATE t SET n = 3");
    stop.store(true, .release);
    task.await(io);
    try testing.expectEqualStrings("E 57014 canceling statement due to user request\nZ I\n", try canceled);
    _ = try b.query("COMMIT");
    try expectAnswer(&a, "UPDATE t SET n = n + 1", "C UPDATE 1\nZ I\n");
}

test "pg wire: two sessions with the same temporary table" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var cs = [_]Client{ .{}, .{} };
    defer for (&cs) |*c| c.deinit();
    for (&cs) |*c| {
        try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "a", ""));
        try expectAnswer(c, "CREATE TEMP TABLE t (id serial PRIMARY KEY, n int)", "C CREATE TABLE\nZ I\n");
    }
    for (&cs) |*c| try expectAnswer(c, "INSERT INTO t (n) VALUES (1), (2) RETURNING id", "T id:23\nD 1\nD 2\nC INSERT 0 2\nZ I\n");
    for (&cs) |*c| c.close();
}

test "pg wire: statements that ORMs and migration tools send" {
    if (!xqlite.Dialect.postgres.built()) return;
    var f: Fixture = undefined;
    try f.start(.{});
    defer f.stop();
    var c: Client = .{};
    defer c.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try c.connect(f.srv.address(), "erin", ""));
    defer c.close();
    _ = try c.query("CREATE TABLE u (id serial PRIMARY KEY, email varchar(50) UNIQUE); CREATE TABLE o (id serial PRIMARY KEY, uid int REFERENCES u)");
    // A DO block: its tag, its notices, the SQLSTATE and the context of
    // what fails in it, and that it is undone then.
    try testing.expectEqualStrings("N NOTICE 00000 made 2 W:PL/pgSQL function inline_code_block line 1 at RAISE\nC DO\nZ I\n", try c.query("DO $$ BEGIN INSERT INTO u (email) VALUES ('a'), ('b'); RAISE NOTICE 'made %', 1 + 1; END $$"));
    try testing.expectEqualStrings("C DO\nZ I\n", try c.query("DO $$ BEGIN INSERT INTO u (email) VALUES ('a'); EXCEPTION WHEN unique_violation THEN NULL; END $$"));
    try testing.expectEqualStrings("T count:20\nD 2\nC SELECT 1\nZ I\n", try c.query("SELECT count(*) FROM u"));
    try testing.expect(std.mem.startsWith(u8, try c.query("DO $$ BEGIN DELETE FROM u; RAISE EXCEPTION 'no' USING ERRCODE = 'XQ001'; END $$"), "E XQ001 no"));
    try testing.expectEqualStrings("T count:20\nD 2\nC SELECT 1\nZ I\n", try c.query("SELECT count(*) FROM u"));
    // What of PL/pgSQL is not supported is an error, not a skipped line.
    try testing.expect(std.mem.startsWith(u8, try c.query("DO $$ DECLARE n int; BEGIN n := 1; END $$"), "E 0A000 "));
    try c.parse("", "DO $$ BEGIN PERFORM 1; END $$", &.{});
    try c.bind("", "", &.{}, &.{});
    try c.execute("", 0);
    try testing.expectEqualStrings("1\n2\nC DO\nZ I\n", try c.sync());
    // Sequelize's findOrCreate(): the row, or the detail of the failure,
    // in a transaction that goes on.
    const make = "CREATE OR REPLACE FUNCTION pg_temp.testfunc(OUT response \"u\", OUT sequelize_caught_exception text) RETURNS RECORD AS $func_1$ BEGIN INSERT INTO \"u\" (\"email\") VALUES ('b') RETURNING * INTO response; EXCEPTION WHEN unique_violation THEN GET STACKED DIAGNOSTICS sequelize_caught_exception = PG_EXCEPTION_DETAIL; END $func_1$ LANGUAGE plpgsql; ";
    const call = "SELECT (testfunc.response).\"id\", (testfunc.response).\"email\", testfunc.sequelize_caught_exception FROM pg_temp.testfunc(); DROP FUNCTION IF EXISTS pg_temp.testfunc();";
    try testing.expectEqualStrings("C BEGIN\nZ T\n", try c.query("BEGIN"));
    try testing.expectEqualStrings(
        \\C CREATE FUNCTION
        \\T id:23 email:1043(54) sequelize_caught_exception:25
        \\D NULL NULL Key (email)=(b) already exists.
        \\C SELECT 1
        \\C DROP FUNCTION
        \\Z T
        \\
    , try c.query(make ++ call));
    try testing.expectEqualStrings("C COMMIT\nZ I\n", try c.query("COMMIT"));
    // The tags of the others.
    try testing.expectEqualStrings("E 0A000 cannot truncate a table referenced in a foreign key constraint D:Table \"o\" references \"u\". H:Truncate table \"o\" at the same time, or use TRUNCATE ... CASCADE.\nZ I\n", try c.query("TRUNCATE u"));
    try testing.expectEqualStrings("N NOTICE 00000 truncate cascades to table \"o\"\nC TRUNCATE TABLE\nZ I\n", try c.query("TRUNCATE u RESTART IDENTITY CASCADE"));
    try testing.expectEqualStrings("T id:23\nD 1\nC INSERT 0 1\nZ I\n", try c.query("INSERT INTO u (email) VALUES ('z') RETURNING id"));
    try testing.expectEqualStrings("C ALTER INDEX\nZ I\n", try c.query("ALTER INDEX u_email_key RENAME TO u_mail"));
    try testing.expectEqualStrings("C ALTER SEQUENCE\nZ I\n", try c.query("ALTER SEQUENCE u_id_seq RENAME TO useq"));
    try testing.expectEqualStrings("C VACUUM\nZ I\n", try c.query("VACUUM (ANALYZE) u"));
    try testing.expectEqualStrings("C REINDEX\nZ I\n", try c.query("REINDEX TABLE u"));
    try testing.expectEqualStrings("T ?column?:23\nD 1\nC SELECT 1\nE 25001 VACUUM cannot run inside a transaction block\nZ I\n", try c.query("SELECT 1; VACUUM"));
    try testing.expectEqualStrings("T upper:25\nD ABC\nC SELECT 1\nZ I\n", try c.query("SELECT * FROM upper('abc')"));
    // The parameters of LIMIT and OFFSET (which pgx encodes by type).
    try c.parse("", "SELECT id FROM u WHERE email = $1 ORDER BY id LIMIT $2 OFFSET $3", &.{});
    try c.describe('S', "");
    try testing.expectEqualStrings("1\nt 25 20 20\nT id:23\nZ I\n", try c.sync());
    // Django's sequence reset.
    try testing.expectEqualStrings("T setval:20\nD 1\nC SELECT 1\nZ I\n", try c.query("SELECT setval(pg_get_serial_sequence('\"o\"','id'), coalesce(max(\"id\"), 1), max(\"id\") IS NOT null) FROM \"o\""));
    try c.terminate();
}

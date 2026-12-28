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
    for ([_][]const u8{ "\x7f\xff\xff\xfe", "\x00" }) |z| {
        try c.parse("", "SELECT $1::date", &.{});
        try c.bind("", "", &.{.{ .binary = z }}, &.{});
        const out = try c.sync();
        try testing.expect(std.mem.indexOf(u8, out, "22P03") != null);
    }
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
    try testing.expectEqualStrings("T current_database:25\nD x\nC SELECT 1\nZ I\n", try c.query("SELECT current_database()"));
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
    try testing.expectEqualStrings("T ?column?:16 relname:25 relhasindex:16\nD t book t\nC SELECT 1\nZ I\n", try c.query("SELECT c.oid = 'book'::regclass::oid, c.relname, c.relhasindex FROM pg_catalog.pg_class c WHERE c.relname = 'book'"));
    var buf: [256]u8 = undefined;
    const types_ = try std.fmt.bufPrint(&buf, "T attname:25 atttypid:26 atttypmod:23\nD id {d} -1\nD title {d} 24\nC SELECT 2\nZ I\n", .{ pg_types.oid.int4, pg_types.oid.varchar });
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

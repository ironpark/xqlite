//! PostgreSQL's LISTEN, UNLISTEN and NOTIFY, pg_notify(),
//! pg_listening_channels() and pg_notification_queue_usage().
//!
//! A statement of these is a query of one of the engine functions below.
//! What they do waits in peers.State for the transaction to commit, and
//! goes to the server's sessions then (peers.Peers). A connection of no
//! server has nobody to notify: NOTIFY is checked and does nothing, and
//! LISTEN is an error, as nothing would ever come.

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const int = @import("../../sql/sqlite_int.zig");
const typing = @import("../../sql/typing.zig");
const util = @import("../../sql/util.zig");
const api = @import("../../vdbe/api.zig");
const dfunc = @import("../func.zig");
const commands = @import("commands.zig");
const operand = @import("operand.zig");
const parser = @import("parser.zig");
const session = @import("session.zig");

const Parser = parser.Parser;
const Error = commands.Error;
const Mem = dfunc.Mem;
const Context = dfunc.Context;

/// PostgreSQL's NAMEDATALEN: a channel's name is shorter.
const max_channel = 64;
/// NOTIFY_PAYLOAD_MAX_LENGTH: a payload is shorter.
const max_payload = 8000;

/// Compile the statement if it is one of this file's; false if not.
pub fn statement(ps: *Parser) Error!bool {
    const t = ps.c.peek();
    const verb: enum { listen, unlisten, notify } = inline for (.{ .listen, .unlisten, .notify }) |v| {
        if (commands.isWord(ps, t, @tagName(v))) break v;
    } else return false;
    const a = ps.arena;
    ir.stmt.command(ps.p.?, .{ .verb = switch (verb) {
        inline else => |v| @field(@import("../../sql/command.zig").Verb, @tagName(v)),
    } });
    ps.c.skip();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, switch (verb) {
        .listen => "SELECT 1 WHERE xq_pg_listen(",
        .unlisten => "SELECT 1 WHERE xq_pg_unlisten(",
        .notify => "SELECT 1 WHERE xq_pg_notify(",
    });
    if (verb == .unlisten and ps.c.eatOp("*")) {
        try text.appendSlice(a, "NULL");
    } else try session.literal(&text, a, try channelName(ps));
    if (verb == .notify) {
        try text.appendSlice(a, ", ");
        if (ps.c.eat(.comma)) {
            const x = ps.c.peek();
            if (x.kind != .string or x.sub == .blob or x.sub == .bits) return ps.c.syntaxError();
            try session.literal(&text, a, ps.val(ps.c.advance()));
        } else try text.appendSlice(a, "''");
    }
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
    if (verb == .listen and ps.p.?.db.xq.postgres.peers.peers == null) return ps.failFields(null, .of("0A000"), .{
        .message = "LISTEN needs a connection of the PostgreSQL protocol",
        .hint = "Connect to `xqlite serve --pg`.",
    });
    try text.appendSlice(a, ") IS NULL");
    try session.lowerPg(ps, try a.dupeSentinel(u8, text.items, 0));
    return true;
}

/// A channel's name: an identifier, cut (with a notice) to the length of
/// one.
fn channelName(ps: *Parser) Error![]const u8 {
    const z = (try ps.colId()).text;
    if (z.len < max_channel) return z;
    var n: usize = max_channel - 1;
    while (n > 0 and z[n] & 0xc0 == 0x80) n -= 1;
    util.noticeFmt(ps.p.?, "42622", "identifier \"{s}\" will be truncated to \"{s}\"", .{ z, z[0..n] });
    return z[0..n];
}

// ============================================================== functions

const direct: dfunc.Options = .{ .unsafe = true, .direct_only = true };

pub const functions = [_]int.FuncDef{
    dfunc.scalar("pg_notify", 2, .{ .unsafe = true }, notifyFunc),
    dfunc.scalar("pg_notification_queue_usage", 0, .{ .unsafe = true }, usageFunc),
    dfunc.scalar("xq_pg_notify", 2, direct, notifyFunc),
    dfunc.scalar("xq_pg_listen", 1, direct, dfunc.bind(listenFunc, .{true})),
    dfunc.scalar("xq_pg_unlisten", 1, direct, dfunc.bind(listenFunc, .{false})),
};

pub const engine_functions = [_]int.FuncDef{
    dfunc.scalar("xq_pg_listening_channels", 0, .{ .unsafe = true }, channelsFunc),
};

/// PostgreSQL's choice of pg_notify() by its arguments (overload.zig):
/// two texts. Null: another function.
pub fn call(c: *typing.Ctx, e: *int.Expr, name: []const u8, items: []int.ExprListItem) typing.Error!?bool {
    if (!std.mem.eql(u8, name, "pg_notify")) return null;
    for (items) |item| {
        const x = item.expr.?;
        if (x.op == int.TK.VARIABLE and x.xq_type == typing.unknown) {
            try typing.retypeParam(c.p, x, typing.plain(.text));
            continue;
        }
        if (operand.untyped(x)) continue;
        switch (operand.logical(c, x)) {
            .text, .varchar, .char, .unknown => {},
            else => return @import("typing.zig").noFunction(c, e),
        }
    }
    return false;
}

/// pg_notify(channel, payload), NOTIFY.
fn notifyFunc(ctx: *Context, argv: []*Mem) void {
    const db = api.contextDbHandle(ctx);
    const channel = api.valueText(argv[0]) orelse "";
    const payload = api.valueText(argv[1]) orelse "";
    const invalid: int.ErrorState = .of("22023");
    if (channel.len == 0) return api.resultErrorState(ctx, invalid, "channel name cannot be empty");
    if (channel.len >= max_channel) return api.resultErrorState(ctx, invalid, "channel name too long");
    if (payload.len >= max_payload) return api.resultErrorState(ctx, invalid, "payload string too long");
    db.xq.postgres.peers.notify(db, channel, payload) catch |err| return switch (err) {
        error.OutOfMemory => api.resultErrorNomem(ctx),
        error.QueueFull => api.resultErrorState(ctx, .of("54000"), "too many notifications in the NOTIFY queue"),
    };
    api.resultText(ctx, "", .static);
}

fn listenFunc(ctx: *Context, argv: []*Mem, on: bool) void {
    const db = api.contextDbHandle(ctx);
    db.xq.postgres.peers.listen(db, on, api.valueText(argv[0])) catch |err| return switch (err) {
        error.OutOfMemory => api.resultErrorNomem(ctx),
        error.NoTask => api.resultErrorState(ctx, .of("53000"), "could not start the task that sends notifications"),
    };
    api.resultInt64(ctx, 0);
}

fn usageFunc(ctx: *Context, _: []*Mem) void {
    const p = api.contextDbHandle(ctx).xq.postgres.peers.peers orelse return api.resultDouble(ctx, 0);
    api.resultDouble(ctx, p.vtable.usage(p.ctx));
}

/// xq_pg_listening_channels(): the channels as a text[], which
/// pg_listening_channels() is the rows of (parser.zig's arraySrf()).
fn channelsFunc(ctx: *Context, _: []*Mem) void {
    const db = api.contextDbHandle(ctx);
    const p = db.xq.postgres.peers.peers orelse return api.resultText(ctx, "{}", .static);
    var arena: std.heap.ArenaAllocator = .init(db.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    (blk: {
        const names = p.vtable.channels(p.ctx, a) catch |e| break :blk e;
        var out: std.ArrayList(u8) = .empty;
        out.append(a, '{') catch |e| break :blk e;
        for (names, 0..) |z, i| {
            if (i > 0) out.append(a, ',') catch |e| break :blk e;
            out.append(a, '"') catch |e| break :blk e;
            for (z) |ch| {
                if (ch == '"' or ch == '\\') out.append(a, '\\') catch |e| break :blk e;
                out.append(a, ch) catch |e| break :blk e;
            }
            out.append(a, '"') catch |e| break :blk e;
        }
        out.append(a, '}') catch |e| break :blk e;
        api.resultText(ctx, out.items, .transient);
    }) catch api.resultErrorNomem(ctx);
}

// ================================================================== tests

test "pg: NOTIFY and LISTEN of a connection alone" {
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.postgres});
    var c: @import("../../sql/sql_test.zig").Conn = undefined;
    try c.open();
    defer c.close();
    @import("../../sql/main.zig").setDialect(c.db, .postgres);
    try c.expectError("LISTEN a", "LISTEN needs a connection of the PostgreSQL protocol\nHINT:  Connect to `xqlite serve --pg`.");
    try c.exec("UNLISTEN a; UNLISTEN *; NOTIFY a; NOTIFY \"A b\", 'x'; NOTIFY off, ''");
    for ([_][2][]const u8{
        .{ "LISTEN", "syntax error at end of input" },        .{ "LISTEN a, b", "syntax error at or near \",\"" },
        .{ "LISTEN 'a'", "syntax error at or near \"'a'\"" }, .{ "LISTEN select", "syntax error at or near \"select\"" },
        .{ "LISTEN *", "syntax error at or near \"*\"" },     .{ "UNLISTEN a.b", "syntax error at or near \".\"" },
        .{ "NOTIFY a, x", "syntax error at or near \"x\"" },  .{ "NOTIFY a 'x'", "syntax error at or near \"'x'\"" },
    }) |x| try c.expectError(x[0], x[1]);
    try c.expectRows("SELECT pg_notify('a', NULL) = '', pg_typeof(pg_notify('a', 'b')), pg_notification_queue_usage()", "1|void|0.0\n");
    try c.expectRows("SELECT count(*) FROM pg_listening_channels()", "0\n");
    try c.expectRows("SELECT pg_listening_channels()", "");
    try c.expectError("SELECT pg_notify('', 'x')", "channel name cannot be empty");
    try c.expectError("SELECT pg_notify(NULL, 'x')", "channel name cannot be empty");
    try c.expectError("SELECT pg_notify(repeat('c', 64), 'x')", "channel name too long");
    try c.exec("SELECT pg_notify(repeat('c', 63), repeat('x', 7999))");
    try c.expectError("SELECT pg_notify('a', repeat('x', 8000))", "payload string too long");
    try c.expectError("SELECT pg_notify('a', 1)", "function pg_notify(unknown, integer) does not exist\nHINT:  No function matches the given name and argument types. You might need to add explicit type casts.");
}

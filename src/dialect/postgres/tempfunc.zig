//! The function Sequelize's findOrCreate() makes, calls and drops in one
//! query: an INSERT whose unique violation is a value of its row instead
//! of an error.
//!
//!   CREATE [OR REPLACE] FUNCTION pg_temp.f(OUT r <table>, OUT e text)
//!     RETURNS RECORD AS $$ BEGIN
//!       INSERT INTO ... VALUES (...) RETURNING * INTO r;
//!     EXCEPTION WHEN unique_violation THEN
//!       GET STACKED DIAGNOSTICS e = PG_EXCEPTION_DETAIL;
//!     END $$ LANGUAGE plpgsql;
//!   SELECT (f.r).a, (f.r).b, f.e FROM pg_temp.f();
//!   DROP FUNCTION [IF EXISTS] pg_temp.f();
//!
//! That shape alone: another CREATE FUNCTION is an error (0A000), as is
//! another way to read f(). The function is the session's (State.functions,
//! put there and taken away when the statements run). The SELECT is
//! compiled as `WITH f AS (INSERT ... RETURNING *) SELECT f.a, f.b,
//! xq_pg_caught() FROM (SELECT 1) LEFT JOIN f ON true`, its step (rows.zig)
//! one that keeps the DETAIL of a unique violation, undone alone, for
//! xq_pg_caught().

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const api = @import("../../vdbe/api.zig");
const util = @import("../../sql/util.zig");
const main_mod = @import("../../sql/main.zig");
const legacy = @import("../../sql/legacy.zig");
const dfunc = @import("../func.zig");
const ir = @import("../../ir/ir.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const commands = @import("commands.zig");
const ddl = @import("ddl.zig");
const Quoted = @import("../dialect.zig").Quoted('"');

const Parser = parser.Parser;
const Error = commands.Error;
const eql = std.mem.eql;

const direct: dfunc.Options = .{ .unsafe = true, .direct_only = true };

pub const functions = [_]int.FuncDef{
    dfunc.scalar("xq_pg_tempfunc", 2, direct, setFunc),
    dfunc.scalar("xq_pg_caught", 0, direct, caughtFunc),
};

/// A function as State.functions keeps it: its two OUT parameters and
/// its INSERT, with a NUL between.
const Kept = struct {
    row: []const u8,
    detail: []const u8,
    insert: []const u8,

    fn of(text: []const u8) Kept {
        var it = std.mem.splitScalar(u8, text, 0);
        return .{ .row = it.next().?, .detail = it.next() orelse "", .insert = it.rest() };
    }
};

/// Compile one of the three statements; false for another statement.
pub fn statement(ps: *Parser) Error!bool {
    const t = ps.c.peek();
    if (t.isKw("select")) return call(ps);
    const create = t.isKw("create");
    if (!create and !t.isKw("drop")) return false;
    const replace = create and ps.c.isKwAt(1, "or");
    const at: usize = if (replace) 3 else 1;
    if (!isWord(ps, ps.c.peekAt(at), "function")) return false;
    if (create) {
        // (Another function's: the parser's error.)
        if (!isWord(ps, ps.c.peekAt(at + 1), "pg_temp") or ps.c.peekAt(at + 2).kind != .dot) return false;
        for (0..at + 3) |_| ps.c.skip();
        ir.stmt.command(ps.p.?, .{ .verb = .create, .object = "FUNCTION" });
        try make(ps, replace);
        return true;
    }
    const here = ps.c.mark();
    ps.c.skip();
    ps.c.skip();
    const if_exists = try ps.c.ifExists();
    if (!commands.eatWord(ps, "pg_temp") or !ps.c.eat(.dot)) {
        ps.c.reset(here);
        return false;
    }
    const name = try ps.colId();
    if (ps.c.eat(.lparen)) _ = try ps.c.expect(.rparen);
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
    const p = ps.p.?;
    ir.stmt.command(p, .{ .verb = .drop, .object = "FUNCTION" });
    if (!p.db.xq.postgres.functions.contains(name.text)) {
        if (!if_exists) return ps.c.failState(null, .of("42883"), "function pg_temp.{s}() does not exist", .{name.text});
        ddl.notice(p, "00000", "function pg_temp.{s}() does not exist, skipping", .{name.text});
        return true;
    }
    try set(ps, name.text, null);
    return true;
}

fn isWord(ps: *Parser, t: lexer.Token, w: []const u8) bool {
    return t.kind == .word and eql(u8, ps.val(t), w);
}

fn refuse(ps: *Parser) Error {
    return ps.failFields(null, .of("0A000"), .{
        .message = "CREATE FUNCTION is not supported",
        .detail = "Only a temporary function of one INSERT ... RETURNING * INTO that catches unique_violation is.",
    });
}

/// CREATE FUNCTION pg_temp. , from its name.
fn make(ps: *Parser, replace: bool) Error!void {
    const name = try ps.colId();
    const p = ps.p.?;
    if (!ps.c.eat(.lparen) or !commands.eatWord(ps, "out")) return refuse(ps);
    const row = (try ps.colId()).text;
    const table = try ps.qname();
    if (!ps.c.eat(.comma) or !commands.eatWord(ps, "out")) return refuse(ps);
    const detail = (try ps.colId()).text;
    if (!commands.eatWord(ps, "text") or !ps.c.eat(.rparen) or !commands.eatWord(ps, "returns") or !commands.eatWord(ps, "record")) return refuse(ps);
    var body: ?[]const u8 = null;
    while (ps.c.peek().kind != .eof) {
        if (body == null and commands.eatWord(ps, "as")) {
            const t = ps.c.peek();
            if (t.kind != .string) return refuse(ps);
            body = ps.val(t);
            ps.c.skip();
        } else if (!(commands.eatWord(ps, "language") and commands.eatWord(ps, "plpgsql"))) return refuse(ps);
    }
    const insert = try insertOf(ps, body orelse return refuse(ps), table, row, detail) orelse return refuse(ps);
    if (!replace and p.db.xq.postgres.functions.contains(name.text)) {
        return ps.c.failState(null, .of("42723"), "function \"{s}\" already exists with same argument types", .{name.text});
    }
    try set(ps, name.text, try std.fmt.allocPrint(ps.arena, "{s}\x00{s}\x00{s}", .{ row, detail, insert }));
}

/// The INSERT of block `body` with its RETURNING *, null for a block of
/// another shape.
fn insertOf(ps: *Parser, body: []const u8, table: parser.QName, row: []const u8, detail: []const u8) Error!?[]const u8 {
    const src = try ps.arena.dupeSentinel(u8, body, 0);
    // BEGIN INSERT ... ;
    var at: usize = 0;
    var sub = try part(ps, src, &at) orelse return null;
    const c = &sub.c;
    if (!commands.eatWord(&sub, "begin")) return null;
    const start = c.peek().start;
    if (!commands.eatWord(&sub, "insert") or !commands.eatWord(&sub, "into")) return null;
    const into = sub.qname() catch return null;
    if (!eql(u8, into.name.text, table.name.text)) return null;
    if (c.peek().kind == .lparen and !group(&sub)) return null;
    // One row.
    if (!commands.eatWord(&sub, "values") or !group(&sub)) return null;
    if (!commands.eatWord(&sub, "returning")) return null;
    const end = c.peek().end;
    if (!c.eatOp("*") or !commands.eatWord(&sub, "into") or !named(&sub, row) or c.peek().kind != .eof) return null;
    // EXCEPTION ... ;
    sub = try part(ps, src, &at) orelse return null;
    for ([_][]const u8{ "exception", "when", "unique_violation", "then", "get", "stacked", "diagnostics" }) |w| if (!commands.eatWord(&sub, w)) return null;
    if (!named(&sub, detail) or !(c.eatOp("=") or c.eatOp(":="))) return null;
    if (!commands.eatWord(&sub, "pg_exception_detail") or c.peek().kind != .eof) return null;
    // END [;]
    sub = try part(ps, src, &at) orelse return null;
    if (!commands.eatWord(&sub, "end") or c.peek().kind != .eof) return null;
    if (std.mem.trim(u8, src[@min(at, src.len)..], " \t\r\n").len > 0) return null;
    return src[start..end];
}

/// The statement of `src` at `at`, which goes past its semicolon.
fn part(ps: *Parser, src: [:0]const u8, at: *usize) Error!?Parser {
    const sub = Parser.init(ps.arena, src, at.*, null, .of(ps.p.?.db)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseFailed => return null,
    };
    at.* = sub.end;
    return sub;
}

/// Past `( ... )`.
fn group(ps: *Parser) bool {
    if (!ps.c.eat(.lparen)) return false;
    var depth: usize = 1;
    while (depth > 0) switch (ps.c.peek().kind) {
        .eof, .semi => return false,
        else => |k| {
            if (k == .lparen) depth += 1;
            if (k == .rparen) depth -= 1;
            ps.c.skip();
        },
    };
    return true;
}

fn named(ps: *Parser, name: []const u8) bool {
    const t = ps.c.peek();
    if ((t.kind != .word and t.kind != .quoted_ident) or !eql(u8, ps.val(t), name)) return false;
    ps.c.skip();
    return true;
}

/// Keep function `name` when the statement runs (`value` null: forget).
fn set(ps: *Parser, name: []const u8, value: ?[]const u8) Error!void {
    const a = ps.arena;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "SELECT 1 WHERE xq_pg_tempfunc(");
    try commands.literal(&text, a, name);
    try text.appendSlice(a, ", ");
    if (value) |v| {
        // (In hexadecimal: the NULs.)
        try text.append(a, '\'');
        for (v) |c| try text.print(a, "{x:0>2}", .{c});
        try text.append(a, '\'');
    } else try text.appendSlice(a, "NULL");
    try text.appendSlice(a, ") IS NOT NULL");
    try commands.lowerPg(ps, try a.dupeSentinel(u8, text.items, 0));
}

/// SELECT ... FROM pg_temp.f() of a function kept: whether it is one.
fn call(ps: *Parser) Error!bool {
    const p = ps.p.?;
    const kept_all = &p.db.xq.postgres.functions;
    if (kept_all.count() == 0) return false;
    const start = ps.c.mark();
    // FROM pg_temp . f ( ) at the end.
    var name: ?[]const u8 = null;
    while (ps.c.peek().kind != .eof) : (ps.c.skip()) {
        if (!ps.c.isKw("from") or !isWord(ps, ps.c.peekAt(1), "pg_temp") or ps.c.peekAt(2).kind != .dot) continue;
        const f = ps.val(ps.c.peekAt(3));
        if (kept_all.contains(f)) name = f;
        break;
    }
    ps.c.reset(start);
    const f = name orelse return false;
    const k = Kept.of(kept_all.get(f).?);
    const a = ps.arena;
    ps.c.skip(); // SELECT
    var cols: std.ArrayList(u8) = .empty;
    while (true) {
        if (cols.items.len > 0) try cols.appendSlice(a, ", ");
        const paren = ps.c.eat(.lparen);
        if (!named(ps, f) or !ps.c.eat(.dot)) return badCall(ps);
        if (paren) {
            if (!named(ps, k.row) or !ps.c.eat(.rparen) or !ps.c.eat(.dot)) return badCall(ps);
            if (ps.c.eatOp("*")) try cols.print(a, "{f}.*", .{Quoted{ .z = f }}) else try cols.print(a, "{f}.{f}", .{ Quoted{ .z = f }, Quoted{ .z = (try ps.anyName()).text } });
        } else {
            if (!named(ps, k.detail)) return badCall(ps);
            try cols.print(a, "xq_pg_caught() AS {f}", .{Quoted{ .z = k.detail }});
        }
        if (!ps.c.eat(.comma)) break;
    }
    for (0..4) |_| ps.c.skip();
    if (!ps.c.eat(.lparen) or !ps.c.eat(.rparen)) return badCall(ps);
    if (commands.eatWord(ps, "as") and !named(ps, f)) return badCall(ps);
    if (ps.c.peek().kind != .eof) return badCall(ps);
    const text = try std.fmt.allocPrintSentinel(a, "WITH {f} AS ({s}) SELECT {s} FROM (SELECT 1) AS xq_one LEFT JOIN {f} ON true", .{ Quoted{ .z = f }, k.insert, cols.items, Quoted{ .z = f } }, 0);
    var sub = Parser.init(a, text, 0, null, .of(p.db)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseFailed => return badCall(ps),
    };
    sub.catching = true;
    @import("frontend.zig").compile(p, text, &sub) catch |err| switch (err) {
        error.ParseFailed => {
            sub.c.diag.pos = null;
            return ps.c.failedIn(&sub.c, error.ParseFailed);
        },
        else => |e| return e,
    };
    return true;
}

fn badCall(ps: *Parser) Error {
    return ps.c.failState(null, .of("0A000"), "this use of a temporary function is not supported", .{});
}

/// xq_pg_tempfunc(name, definition).
fn setFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem) void {
    const db = api.contextDbHandle(ctx);
    const st = &db.xq.postgres;
    const name = dfunc.text(ctx, argv[0]) orelse return;
    if (dfunc.isNull(argv[1])) {
        if (st.functions.fetchRemove(name)) |kv| {
            db.gpa.free(kv.key);
            db.gpa.free(kv.value);
        }
        return api.resultNull(ctx);
    }
    const hex = dfunc.text(ctx, argv[1]) orelse return;
    const buf = db.gpa.alloc(u8, hex.len / 2) catch return api.resultErrorNomem(ctx);
    defer db.gpa.free(buf);
    const v = std.fmt.hexToBytes(buf, hex) catch return api.resultErrorNomem(ctx);
    st.putFunction(db.gpa, name, v) catch return api.resultErrorNomem(ctx);
    api.resultNull(ctx);
}

/// The DETAIL that the step of this statement kept, NULL if it kept none.
fn caughtFunc(ctx: *dfunc.Context, argv: []*dfunc.Mem) void {
    _ = argv;
    if (api.contextDbHandle(ctx).xq.postgres.caught) |z| api.resultText(ctx, z, .transient) else api.resultNull(ctx);
}

/// Run `what` (rows.zig's step `run`) as a subtransaction: a unique
/// violation is undone and its DETAIL kept, another error stays one.
pub fn catching(db: *int.Sqlite3, f: anytype, ctx: anytype, comptime what: anytype) @typeInfo(@TypeOf(what)).@"fn".return_type.? {
    const st = &db.xq.postgres;
    if (st.caught) |z| db.gpa.free(z);
    st.caught = null;
    try exec(db, f, "SAVEPOINT xq_fn");
    what(ctx) catch |err| {
        undo(db);
        if (err != error.Failed) return err;
        const s = f.state orelse return err;
        if (!eql(u8, &s.sqlstate, "23505")) return err;
        const msg = f.msg orelse return err;
        st.caught = try db.gpa.dupe(u8, util.splitFields(msg, s.fields).detail orelse "");
        db.gpa.free(msg);
        f.* = .{};
        return;
    };
    exec(db, f, "RELEASE xq_fn") catch |err| {
        undo(db);
        return err;
    };
}

fn undo(db: *int.Sqlite3) void {
    var msg: ?[:0]u8 = null;
    _ = legacy.execNoCallback(db, "ROLLBACK TO xq_fn; RELEASE xq_fn", &msg);
    if (msg) |m| db.gpa.free(m);
}

fn exec(db: *int.Sqlite3, f: anytype, sql: [:0]const u8) error{ OutOfMemory, Failed }!void {
    var msg: ?[:0]u8 = null;
    const rc = legacy.execNoCallback(db, sql, &msg);
    if (msg) |m| db.gpa.free(m);
    if (rc == int.RC.OK) return;
    if (rc == int.RC.NOMEM) return error.OutOfMemory;
    f.* = .{ .msg = try db.gpa.dupeSentinel(u8, main_mod.errmsg(db), 0), .state = db.err_state, .rc = rc };
    return error.Failed;
}

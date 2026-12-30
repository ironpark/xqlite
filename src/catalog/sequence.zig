//! Sequences, shared by PostgreSQL (CREATE SEQUENCE, SERIAL, IDENTITY)
//! and MariaDB (CREATE SEQUENCE, AUTO_INCREMENT): one row per sequence in
//! an ordinary table, created on demand:
//!
//!     CREATE TABLE xq_sequence(
//!       name TEXT PRIMARY KEY NOT NULL,
//!       last_value INTEGER NOT NULL, -- the last value handed out, or
//!                                    -- the next one while is_called=0
//!       start_value INTEGER NOT NULL,
//!       increment INTEGER NOT NULL,
//!       min_value INTEGER NOT NULL,
//!       max_value INTEGER NOT NULL,
//!       cycle INTEGER NOT NULL,      -- 0/1: wrap around at the end
//!       is_called INTEGER NOT NULL   -- 0/1: last_value was handed out
//!     )
//!
//! The semantics are PostgreSQL's (nextval/currval/setval/lastval), but
//! transactional: a value handed out by a transaction that rolls back is
//! handed out again (PostgreSQL never reuses one).
//!
//! Creating and dropping a sequence: code*() in a statement being
//! compiled, or create()/drop() now. The values: nextval() etc. now, or
//! the SQL functions `functions` lists, which the PostgreSQL and MariaDB
//! dialects register (Hooks.functions), from SQL or from an expression a
//! frontend builds with nextvalExpr() (the default of an identity
//! column). currval() and lastval() are per connection
//! (dialect.ConnState).

const std = @import("std");
const int = @import("../sql/sqlite_int.zig");
const catalog = @import("catalog.zig");
const printf = @import("../sql/printf.zig");
const util = @import("../sql/util.zig");
const expr_mod = @import("../sql/expr.zig");
const main_mod = @import("../sql/main.zig");
const api = @import("../vdbe/api.zig");
const dfunc = @import("../dialect/func.zig");

const Sqlite3 = int.Sqlite3;
const Parse = int.Parse;
const Error = catalog.Error;

pub const table_name = "xq_sequence";

/// A temporary sequence (PostgreSQL's: of a serial or identity column of
/// a temporary table, or of CREATE TEMP SEQUENCE) is in the table of the
/// temp database, and its name is written with this before it wherever a
/// sequence is named by one string: in its row, in the catalog
/// (Key.identity, Key.owns) and as the argument of nextval(). A schema of
/// that name cannot be created, so the string tells the database too.
pub const temp_prefix = "pg_temp.";

/// The SQLite database of the sequence called `name`.
pub fn schemaOf(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, temp_prefix)) "temp" else catalog.main_schema;
}

/// `name` without temp_prefix.
pub fn shortName(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, temp_prefix)) name[temp_prefix.len..] else name;
}

/// The CREATE TABLE of xq_sequence (%Q: the schema name).
pub const ddl = "CREATE TABLE IF NOT EXISTS %Q.xq_sequence(name TEXT PRIMARY KEY NOT NULL,last_value INTEGER NOT NULL,start_value INTEGER NOT NULL,increment INTEGER NOT NULL,min_value INTEGER NOT NULL,max_value INTEGER NOT NULL,cycle INTEGER NOT NULL,is_called INTEGER NOT NULL)";

/// CREATE SEQUENCE options; null is PostgreSQL's default.
pub const Options = struct {
    /// START WITH: min_value (ascending) or max_value (descending).
    start: ?i64 = null,
    /// INCREMENT BY, not 0.
    increment: i64 = 1,
    /// MINVALUE: 1 (ascending) or minInt(i64) (descending).
    min: ?i64 = null,
    /// MAXVALUE: maxInt(i64) (ascending) or -1 (descending).
    max: ?i64 = null,
    cycle: bool = false,
};

/// Options with every default filled in.
pub const Resolved = struct {
    start: i64,
    increment: i64,
    min: i64,
    max: i64,
    cycle: bool,
};

/// The default MINVALUE and MAXVALUE of an increment.
pub fn defaultMin(increment: i64) i64 {
    return if (increment > 0) 1 else std.math.minInt(i64);
}

pub fn defaultMax(increment: i64) i64 {
    return if (increment > 0) std.math.maxInt(i64) else -1;
}

/// Room for a message of check().
pub const MsgBuf = [128]u8;

/// Fill in the defaults and check the options, as CREATE SEQUENCE does;
/// the error is PostgreSQL's message (in `buf`).
pub fn resolve(o: Options, buf: *MsgBuf, msg: *[]const u8) ?Resolved {
    const min = o.min orelse defaultMin(o.increment);
    const max = o.max orelse defaultMax(o.increment);
    const r: Resolved = .{ .start = o.start orelse if (o.increment > 0) min else max, .increment = o.increment, .min = min, .max = max, .cycle = o.cycle };
    msg.* = check(r, buf) orelse return r;
    return null;
}

/// What is wrong with the options, in PostgreSQL's words; null for
/// nothing.
pub fn check(r: Resolved, buf: *MsgBuf) ?[]const u8 {
    if (r.increment == 0) return "INCREMENT must not be zero";
    if (r.min >= r.max) return std.fmt.bufPrint(buf, "MINVALUE ({d}) must be less than MAXVALUE ({d})", .{ r.min, r.max }) catch unreachable;
    return outside("START", r.start, r, buf);
}

/// What is wrong with the `what` ("START", "RESTART") value `v`.
pub fn outside(comptime what: []const u8, v: i64, r: Resolved, buf: *MsgBuf) ?[]const u8 {
    if (v < r.min) return std.fmt.bufPrint(buf, what ++ " value ({d}) cannot be less than MINVALUE ({d})", .{ v, r.min }) catch unreachable;
    if (v > r.max) return std.fmt.bufPrint(buf, what ++ " value ({d}) cannot be greater than MAXVALUE ({d})", .{ v, r.max }) catch unreachable;
    return null;
}

const insert_sql = "INSERT INTO %Q.xq_sequence VALUES(%Q,%lld,%lld,%lld,%lld,%lld,%d,0)";
const insert_or_ignore_sql = "INSERT OR IGNORE INTO %Q.xq_sequence VALUES(%Q,%lld,%lld,%lld,%lld,%lld,%d,0)";

fn insertArgs(schema: []const u8, name: []const u8, r: Resolved) [8]printf.Arg {
    return .{
        .{ .str = schema },      .{ .str = name },  .{ .int = r.start }, .{ .int = r.start },
        .{ .int = r.increment }, .{ .int = r.min }, .{ .int = r.max },   .{ .int = @intFromBool(r.cycle) },
    };
}

// ===================================================== code generation

/// CREATE SEQUENCE [IF NOT EXISTS] `name`, when the statement being
/// compiled runs. An existing sequence fails the statement (a UNIQUE
/// constraint error on xq_sequence.name) unless `if_not_exists`.
pub fn codeCreate(p: *Parse, schema: []const u8, name: []const u8, o: Options, if_not_exists: bool) void {
    var msg: []const u8 = "";
    var buf: MsgBuf = undefined;
    const r = resolve(o, &buf, &msg) orelse return util.errorMsgState(p, null, .of("22023"), "{s}", .{msg});
    const args = insertArgs(schema, name, r);
    const fmt = if (if_not_exists) ddl ++ ";" ++ insert_or_ignore_sql else ddl ++ ";" ++ insert_sql;
    var all: [9]printf.Arg = undefined;
    all[0] = .{ .str = schema };
    @memcpy(all[1..], &args);
    catalog.codeExecFmt(p, schema, fmt, &all);
}

/// DROP SEQUENCE `name`, when the statement runs (nothing if there is
/// no such sequence).
pub fn codeDrop(p: *Parse, schema: []const u8, name: []const u8) void {
    if (!exists(p.db, schema)) return;
    catalog.codeExecFmt(p, schema, "DELETE FROM %Q.xq_sequence WHERE name=%Q", &.{ .{ .str = schema }, .{ .str = name } });
}

/// ALTER SEQUENCE `name`, when the statement runs: its options, and with
/// `restart` the value nextval() returns next.
pub fn codeAlter(p: *Parse, schema: []const u8, name: []const u8, r: Resolved, restart: ?i64) void {
    catalog.codeExecFmt(p, schema, "UPDATE %Q.xq_sequence SET start_value=%lld,increment=%lld,min_value=%lld,max_value=%lld,cycle=%d WHERE name=%Q", &.{
        .{ .str = schema }, .{ .int = r.start }, .{ .int = r.increment }, .{ .int = r.min }, .{ .int = r.max }, .{ .int = @intFromBool(r.cycle) }, .{ .str = name },
    });
    if (restart) |n| catalog.codeExecFmt(p, schema, "UPDATE %Q.xq_sequence SET last_value=%lld,is_called=0 WHERE name=%Q", &.{
        .{ .str = schema }, .{ .int = n }, .{ .str = name },
    });
}

/// Forget the column that owns sequence `name` (Key.owns), when the
/// statement runs.
pub fn codeDisown(p: *Parse, name: []const u8) void {
    const schema = schemaOf(name);
    if (!catalog.exists(p.db, schema)) return;
    const key = std.mem.concat(p.arena, u8, &.{ catalog.Key.owns, name }) catch return p.db.oomFault();
    catalog.codeExecFmt(p, schema, "DELETE FROM %Q.xq_catalog WHERE key=%Q", &.{ .{ .str = schema }, .{ .str = key } });
}

/// The expression nextval('name'), for the default value of an identity
/// column or an INSERT a frontend completes. Resolves in the PostgreSQL
/// and MariaDB dialects.
pub fn nextvalExpr(p: *Parse, name: []const u8) int.Oom!*int.Expr {
    const arg = try expr_mod.expr(p.arena, int.TK.STRING, name);
    const list = try expr_mod.listAppend(p, null, arg);
    return @import("../ir/ir.zig").expr.functionCall(p, "nextval", list);
}

/// Whether schema `schema` has the sequence table (as far as the schema
/// read so far knows).
pub fn exists(db: *Sqlite3, schema: []const u8) bool {
    return @import("../sql/build.zig").findTable(db, table_name, schema) != null;
}

// ============================================================== runtime

/// A sequence as it is now.
pub const Row = struct { opts: Resolved, last_value: i64 };

/// Sequence `name` of `schema`, null if there is none.
pub fn read(db: *Sqlite3, schema: []const u8, name: []const u8) Error!?Row {
    if (!exists(db, schema)) return null;
    var q = try catalog.Query.initFmt(db, "SELECT start_value,increment,min_value,max_value,cycle,last_value FROM %Q.xq_sequence WHERE name=%Q", &.{ .{ .str = schema }, .{ .str = name } });
    defer q.deinit();
    if (!try q.step()) return null;
    return .{
        .opts = .{ .start = api.columnInt64(q.v, 0), .increment = api.columnInt64(q.v, 1), .min = api.columnInt64(q.v, 2), .max = api.columnInt64(q.v, 3), .cycle = api.columnInt64(q.v, 4) != 0 },
        .last_value = api.columnInt64(q.v, 5),
    };
}

/// CREATE SEQUENCE now. error.Constraint if it exists and not
/// `if_not_exists`; error.Error for bad options (message in the
/// connection).
pub fn create(db: *Sqlite3, schema: []const u8, name: []const u8, o: Options, if_not_exists: bool) Error!void {
    var msg: []const u8 = "";
    var buf: MsgBuf = undefined;
    const r = resolve(o, &buf, &msg) orelse {
        main_mod.errorWithMsg(db, int.RC.ERROR, "{s}", .{msg});
        return error.Error;
    };
    try catalog.execFmt(db, ddl, &.{.{ .str = schema }});
    const args = insertArgs(schema, name, r);
    try catalog.execFmt(db, if (if_not_exists) insert_or_ignore_sql else insert_sql, &args);
}

/// DROP SEQUENCE now; false if there was none.
pub fn drop(db: *Sqlite3, schema: []const u8, name: []const u8) Error!bool {
    if (!try catalog.tableExists(db, schema, table_name)) return false;
    try catalog.execFmt(db, "DELETE FROM %Q.xq_sequence WHERE name=%Q", &.{ .{ .str = schema }, .{ .str = name } });
    return db.n_change > 0;
}

/// The error of a call, left in the connection once its statements are
/// finalized (finalizing one clears the connection's error).
const Failure = struct {
    buf: [320]u8 = undefined,
    len: ?usize = null,
    state: ?int.ErrorState = null,

    fn set(f: *Failure, comptime fmt: []const u8, args: anytype) Error {
        f.len = if (std.fmt.bufPrint(&f.buf, fmt, args)) |z| z.len else |_| f.buf.len;
        return error.Error;
    }

    fn noSuchSequence(f: *Failure, name: []const u8) Error {
        f.state = .of("42P01");
        return f.set("relation \"{s}\" does not exist", .{name});
    }

    fn report(f: *const Failure, db: *Sqlite3) void {
        if (f.len) |n| main_mod.errorWithMsg(db, int.RC.ERROR, "{s}", .{f.buf[0..n]});
        if (f.state) |s| db.err_state = s;
    }
};

/// The sequence's next value (nextval()): one UPDATE, so that two
/// connections never get the same value.
pub fn nextval(db: *Sqlite3, schema: []const u8, name: []const u8) Error!i64 {
    var failure: Failure = .{};
    defer failure.report(db);
    if (!try catalog.tableExists(db, schema, table_name)) return failure.noSuchSequence(name);
    const q = try catalog.Query.initFmt(db,
        \\UPDATE %Q.xq_sequence SET is_called=1,last_value=CASE
        \\ WHEN is_called=0 THEN last_value
        \\ WHEN increment>0 AND last_value>max_value-increment THEN min_value
        \\ WHEN increment<0 AND last_value<min_value-increment THEN max_value
        \\ ELSE last_value+increment END
        \\WHERE name=?1 AND (is_called=0 OR cycle OR NOT(
        \\ (increment>0 AND last_value>max_value-increment) OR
        \\ (increment<0 AND last_value<min_value-increment)))
        \\RETURNING last_value
    , &.{.{ .str = schema }});
    defer q.deinit();
    try q.bindText(1, name);
    if (!try q.step()) {
        // No row: no such sequence, or at its end.
        const r = try catalog.Query.initFmt(db, "SELECT increment>0,max_value,min_value FROM %Q.xq_sequence WHERE name=?1", &.{.{ .str = schema }});
        defer r.deinit();
        try r.bindText(1, name);
        if (!try r.step()) return failure.noSuchSequence(name);
        if (api.columnInt64(r.v, 0) != 0) {
            failure.state = .of("2200H");
            return failure.set("nextval: reached maximum value of sequence \"{s}\" ({d})", .{ shortName(name), api.columnInt64(r.v, 1) });
        }
        failure.state = .of("2200H");
        return failure.set("nextval: reached minimum value of sequence \"{s}\" ({d})", .{ shortName(name), api.columnInt64(r.v, 2) });
    }
    const value = api.columnInt64(q.v, 0);
    while (try q.step()) {}
    try remember(db, name, value);
    return value;
}

/// currval(): the value nextval() last returned for the sequence on this
/// connection, or null if it has not been called.
pub fn currval(db: *Sqlite3, name: []const u8) ?i64 {
    return db.xq.currval.get(name);
}

/// lastval(): the value nextval() last returned on this connection, for
/// any sequence, or null.
pub fn lastval(db: *Sqlite3) ?i64 {
    const name = db.xq.last_sequence orelse return null;
    return db.xq.currval.get(name);
}

/// setval(): make `value` the last value handed out (is_called) or the
/// next one. Returns `value`.
pub fn setval(db: *Sqlite3, schema: []const u8, name: []const u8, value: i64, is_called: bool) Error!i64 {
    var failure: Failure = .{};
    defer failure.report(db);
    if (!try catalog.tableExists(db, schema, table_name)) return failure.noSuchSequence(name);
    const q = try catalog.Query.initFmt(db, "UPDATE %Q.xq_sequence SET last_value=?2,is_called=?3 WHERE name=?1 AND ?2 BETWEEN min_value AND max_value RETURNING 1", &.{.{ .str = schema }});
    defer q.deinit();
    try q.bindText(1, name);
    try q.bindInt(2, value);
    try q.bindInt(3, @intFromBool(is_called));
    if (!try q.step()) {
        const r = try catalog.Query.initFmt(db, "SELECT min_value,max_value FROM %Q.xq_sequence WHERE name=?1", &.{.{ .str = schema }});
        defer r.deinit();
        try r.bindText(1, name);
        if (!try r.step()) return failure.noSuchSequence(name);
        failure.state = .of("22003");
        return failure.set("setval: value {d} is out of bounds for sequence \"{s}\" ({d}..{d})", .{
            value, shortName(name), api.columnInt64(r.v, 0), api.columnInt64(r.v, 1),
        });
    }
    while (try q.step()) {}
    if (is_called) try remember(db, name, value);
    return value;
}

/// Record `value` as the currval() of `name` and make it the lastval().
fn remember(db: *Sqlite3, name: []const u8, value: i64) Error!void {
    const s = &db.xq;
    const gop = s.currval.getOrPut(db.gpa, name) catch return oom(db);
    if (!gop.found_existing) {
        gop.key_ptr.* = db.gpa.dupe(u8, name) catch {
            s.currval.removeByPtr(gop.key_ptr);
            return oom(db);
        };
    }
    gop.value_ptr.* = value;
    if (s.last_sequence == null or !std.mem.eql(u8, s.last_sequence.?, name)) {
        const copy = db.gpa.dupe(u8, name) catch return oom(db);
        if (s.last_sequence) |old| db.gpa.free(old);
        s.last_sequence = copy;
    }
}

fn oom(db: *Sqlite3) Error {
    db.oomFault();
    return error.OutOfMemory;
}

// ======================================================== SQL functions

const Context = dfunc.Context;
const Mem = dfunc.Mem;

/// The functions on sequences of the main database and of temp, for the function
/// tables of the dialects: nextval(name), currval(name),
/// setval(name, value [, is_called]) and lastval(), with PostgreSQL's
/// errors. Not usable from the schema while trusted_schema is off.
pub const functions = functionsNamed(asGiven);

/// Those of them other dialects have in tables of their own.
pub const nextvalFunc = dfunc.bind(named, .{ asGiven, nextvalOf });
pub const setvalFunc = dfunc.bind(named, .{ asGiven, setvalOf });

/// What a function does with the sequence `name`.
pub const Named = fn (ctx: *Context, name: []const u8, argv: []*Mem) void;

/// The functions, `resolve_name` finding the sequence their first argument (not
/// NULL) names: it calls `func` with the name as it is kept, or sets the
/// error.
pub fn functionsNamed(comptime resolve_name: fn (ctx: *Context, argv: []*Mem, comptime func: Named) void) [5]int.FuncDef {
    return .{
        dfunc.scalar("nextval", 1, .{ .unsafe = true }, dfunc.bind(named, .{ resolve_name, nextvalOf })),
        dfunc.scalar("currval", 1, .{ .unsafe = true }, dfunc.bind(named, .{ resolve_name, currvalOf })),
        dfunc.scalar("setval", 2, .{ .unsafe = true }, dfunc.bind(named, .{ resolve_name, setvalOf })),
        dfunc.scalar("setval", 3, .{ .unsafe = true }, dfunc.bind(named, .{ resolve_name, setvalOf })),
        dfunc.scalar("lastval", 0, .{ .unsafe = true }, lastvalFunc),
    };
}

fn named(ctx: *Context, argv: []*Mem, comptime resolve_name: anytype, comptime func: Named) void {
    if (api.valueType(argv[0]) == @import("../vdbe/vdbe_int.zig").SQLITE_NULL) return api.resultNull(ctx);
    resolve_name(ctx, argv, func);
}

fn asGiven(ctx: *Context, argv: []*Mem, comptime func: Named) void {
    func(ctx, api.valueText(argv[0]) orelse return api.resultNull(ctx), argv);
}

/// Report the connection's error (left by a catalog call) as the error
/// of the function.
fn resultDbError(ctx: *Context, db: *Sqlite3, err: Error) void {
    if (err == error.OutOfMemory) return api.resultErrorNomem(ctx);
    if (db.err_state) |s| return api.resultErrorState(ctx, s, main_mod.errmsg(db));
    api.resultError(ctx, main_mod.errmsg(db));
}

/// Whether the transaction is read-only and so does not let
/// `call` advance sequence `name`: its error is the result.
fn refused(ctx: *Context, db: *Sqlite3, name: []const u8, comptime call: []const u8) bool {
    // (PostgreSQL lets the temporary ones advance.)
    if (!std.mem.eql(u8, schemaOf(name), catalog.main_schema)) return false;
    if (!@import("../dialect/dialect.zig").refusesSequence(ctx.vdbe orelse return false)) return false;
    // (The error of a sequence that does not exist comes first.)
    if ((read(db, catalog.main_schema, name) catch null) == null) return false;
    if (ctx.vdbe.?.xq_lang.dialect == .mariadb) {
        api.resultErrorState(ctx, .numbered("25006", 1792), "Cannot execute statement in a READ ONLY transaction");
    } else api.resultErrorState(ctx, .of("25006"), "cannot execute " ++ call ++ " in a read-only transaction");
    return true;
}

fn nextvalOf(ctx: *Context, name: []const u8, _: []*Mem) void {
    const db = api.contextDbHandle(ctx);
    if (refused(ctx, db, name, "nextval()")) return;
    const v = nextval(db, schemaOf(name), name) catch |err| return resultDbError(ctx, db, err);
    api.resultInt64(ctx, v);
}

fn currvalOf(ctx: *Context, name: []const u8, _: []*Mem) void {
    const db = api.contextDbHandle(ctx);
    const v = currval(db, name) orelse {
        const msg = std.fmt.allocPrint(db.gpa, "currval of sequence \"{s}\" is not yet defined in this session", .{shortName(name)}) catch return api.resultErrorNomem(ctx);
        defer db.gpa.free(msg);
        return api.resultErrorState(ctx, .of("55000"), msg);
    };
    api.resultInt64(ctx, v);
}

fn setvalOf(ctx: *Context, name: []const u8, argv: []*Mem) void {
    const db = api.contextDbHandle(ctx);
    if (api.valueType(argv[1]) == @import("../vdbe/vdbe_int.zig").SQLITE_NULL) return api.resultNull(ctx);
    if (refused(ctx, db, name, "setval()")) return;
    const is_called = argv.len < 3 or api.valueInt64(argv[2]) != 0;
    const v = setval(db, schemaOf(name), name, api.valueInt64(argv[1]), is_called) catch |err| return resultDbError(ctx, db, err);
    api.resultInt64(ctx, v);
}

fn lastvalFunc(ctx: *Context, _: []*Mem) void {
    const db = api.contextDbHandle(ctx);
    const v = lastval(db) orelse return api.resultErrorState(ctx, .of("55000"), "lastval is not yet defined in this session");
    api.resultInt64(ctx, v);
}

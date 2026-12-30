//! CREATE EXTENSION, DROP EXTENSION and COMMENT ON EXTENSION of the
//! extensions that ORMs and migrations ask for before they use a uuid
//! default: "uuid-ossp" (uuid_generate_v4(), uuid_nil()) and pgcrypto
//! (gen_random_uuid(), which PostgreSQL has without it as well).
//!
//! An installed one is an entry of the dialect catalog of the database
//! ('', its name, `key`, its version), which pg_extension lists; without
//! it the names of its functions are functions that do not exist. The
//! functions it has in PostgreSQL and not here are an error of their own
//! (0A000), and so is every other extension: it is not available, as on a
//! server without its files. plpgsql is always there (plpgsql.zig).

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const api = @import("../../vdbe/api.zig");
const catalog = @import("../../catalog/catalog.zig");
const parser = @import("parser.zig");
const commands = @import("commands.zig");
const depend = @import("depend.zig");
const ddl = @import("ddl.zig");
const pgcatalog = @import("pgcatalog.zig");
const Quoted = @import("../dialect.zig").Quoted;

const Parser = parser.Parser;
const Name = @import("../../ir/tree.zig").Name;
const Error = commands.Error;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The key of the catalog's entry (catalog_views.zig's pg_extension).
pub const key = "extension";

pub const Known = struct {
    name: []const u8,
    version: []const u8,
    comment: []const u8,
    /// The OIDs of a user's objects (pg_dump writes those from 16384 on).
    oid: u32,
    /// Its functions; those of `supported` can be called.
    supported: []const []const u8,
    others: []const []const u8,
};

pub const known = [_]Known{
    .{
        .name = "uuid-ossp",
        .version = "1.1",
        .comment = "generate universally unique identifiers (UUIDs)",
        .oid = 0x7ffffff0,
        .supported = &.{ "uuid_generate_v4", "uuid_nil" },
        .others = &.{ "uuid_generate_v1", "uuid_generate_v1mc", "uuid_generate_v3", "uuid_generate_v5", "uuid_ns_dns", "uuid_ns_url", "uuid_ns_oid", "uuid_ns_x500" },
    },
    .{
        .name = "pgcrypto",
        .version = "1.4",
        .comment = "cryptographic functions",
        .oid = 0x7ffffff1,
        .supported = &.{},
        .others = &.{ "digest", "hmac", "crypt", "gen_salt", "encrypt", "decrypt", "encrypt_iv", "decrypt_iv", "gen_random_bytes", "pgp_sym_encrypt", "pgp_sym_encrypt_bytea", "pgp_sym_decrypt", "pgp_sym_decrypt_bytea", "pgp_pub_encrypt", "pgp_pub_encrypt_bytea", "pgp_pub_decrypt", "pgp_pub_decrypt_bytea", "pgp_key_id", "armor", "dearmor", "pgp_armor_headers" },
    },
};

fn find(name: []const u8) ?*const Known {
    for (&known) |*k| if (eql(k.name, name)) return k;
    return null;
}

fn has(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (eql(x, name)) return true;
    return false;
}

fn installed(ps: *Parser, name: []const u8) parser.Error!bool {
    const p = ps.p orelse return false;
    try ps.readSchema();
    if (!catalog.exists(p.db, catalog.main_schema)) return false;
    const v = catalog.get(p.db, ps.arena, catalog.main_schema, "", name, key) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return false,
    };
    return v != null;
}

/// What function `name` of an installed extension is called here, null
/// for a name that is none of one; of one not supported, its error.
pub fn function(ps: *Parser, name: Name) parser.Error!?[]const u8 {
    for (&known) |*k| {
        const here = has(k.supported, name.text);
        if (!here and !has(k.others, name.text)) continue;
        if (!try installed(ps, k.name)) return null;
        if (!here) return ps.c.failState(name.pos, .of("0A000"), "function {s}() of extension \"{s}\" is not supported", .{ name.text, k.name });
        return if (eql(name.text, "uuid_nil")) "uuid_nil" else "gen_random_uuid";
    }
    return null;
}

/// CREATE, DROP and COMMENT ON EXTENSION; false for another statement.
pub fn statement(ps: *Parser) Error!bool {
    const t = ps.c.peek();
    const verb: @import("../../sql/command.zig").Verb = if (t.isKw("create"))
        .create
    else if (t.isKw("drop"))
        .drop
    else if (t.isKw("comment") and ps.c.isKwAt(1, "on"))
        .comment
    else
        return false;
    if (!ps.c.isKwAt(if (verb == .comment) 2 else 1, "extension")) return false;
    if (verb == .comment) ir.stmt.command(ps.p.?, .{ .verb = verb }) else ir.stmt.command(ps.p.?, .{ .verb = verb, .object = "EXTENSION" });
    if (verb == .comment) ps.c.skip();
    ps.c.skip();
    ps.c.skip();
    switch (verb) {
        .create => try create(ps),
        .drop => try drop(ps),
        else => try comment(ps),
    }
    if (ps.p.?.n_err > 0) return error.Failed;
    _ = @import("../../sql/build.zig").getVdbe(ps.p.?) orelse return error.Failed;
    return true;
}

/// CREATE EXTENSION [IF NOT EXISTS] name [WITH] [SCHEMA s] [VERSION v]
/// [CASCADE].
fn create(ps: *Parser) Error!void {
    const if_not_exists = try ps.c.ifNotExists();
    const name = try ps.colId();
    _ = commands.eatWord(ps, "with");
    var version: ?[]const u8 = null;
    while (ps.c.peek().kind != .eof) {
        if (commands.eatWord(ps, "schema")) {
            const s = try ps.colId();
            if (!eql(s.text, "public")) return ps.c.failState(s.pos, .of("0A000"), "an extension in a schema other than public is not supported", .{});
        } else if (commands.eatWord(ps, "version")) {
            const v = ps.c.peek();
            version = if (v.kind == .string) ps.val(v) else null;
            if (v.kind == .string) ps.c.skip() else version = (try ps.colId()).text;
        } else if (!commands.eatWord(ps, "cascade")) return ps.c.syntaxError();
    }
    if (eql(name.text, "plpgsql") or try installed(ps, name.text)) {
        if (if_not_exists) return ddl.notice(ps.p.?, "42710", "extension \"{s}\" already exists, skipping", .{name.text});
        return ps.c.failState(null, .of("42710"), "extension \"{s}\" already exists", .{name.text});
    }
    const k = find(name.text) orelse return ps.failFields(null, .of("0A000"), .{
        .message = try std.fmt.allocPrint(ps.arena, "extension \"{s}\" is not available", .{name.text}),
        .hint = "The extension must first be installed on the system where PostgreSQL is running.",
    });
    catalog.codeSet(ps.p.?, catalog.main_schema, "", k.name, key, version orelse k.version);
}

/// DROP EXTENSION [IF EXISTS] name, ... [CASCADE | RESTRICT]: the
/// DEFAULTs that call its function depend on it (what else does keeps
/// working: it calls the engine's own).
fn drop(ps: *Parser) Error!void {
    const a = ps.arena;
    const p = ps.p.?;
    const if_exists = try ps.c.ifExists();
    const names = try ps.nameList();
    const cascade = ps.c.eatKw("cascade");
    if (!cascade) _ = ps.c.eatKw("restrict");
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
    for (names) |n| {
        if (eql(n.text, "plpgsql")) return ps.c.failState(null, .of("0A000"), "xqlite: extension \"plpgsql\" cannot be dropped", .{});
        if (!try installed(ps, n.text)) {
            if (!if_exists) return ps.c.failState(null, .of("42704"), "extension \"{s}\" does not exist", .{n.text});
            ddl.notice(p, "00000", "extension \"{s}\" does not exist, skipping", .{n.text});
            continue;
        }
        const k = find(n.text) orelse continue;
        for (k.supported) |f| {
            const users = try defaultsOf(ps, try std.fmt.allocPrint(a, "{s}()", .{f}));
            if (users.len == 0) continue;
            var lines: std.ArrayList(u8) = .empty;
            for (users, 0..) |u, i| {
                if (i > 0) try lines.append(a, '\n');
                if (cascade) try lines.appendSlice(a, "drop cascades to ");
                try lines.print(a, "default value for column {s} of table {s}", .{ u.col, ddl.shown(p.db, u.table) });
                if (!cascade) try lines.print(a, " depends on function {s}()", .{f});
            }
            if (!cascade) return ps.failFields(null, .of("2BP01"), .{
                .message = try std.fmt.allocPrint(a, "cannot drop extension {s} because other objects depend on it", .{n.text}),
                .detail = lines.items,
                .hint = "Use DROP ... CASCADE to drop the dependent objects too.",
            });
            for (users) |u| catalog.codeExecDialect(p, try std.fmt.allocPrintSentinel(a, "ALTER TABLE {f}.{f} ALTER COLUMN {f} DROP DEFAULT", .{
                Quoted('"'){ .z = if (catalog.schemas.split(u.table)) |s| s.schema else "public" },
                Quoted('"'){ .z = if (catalog.schemas.split(u.table)) |s| s.name else u.table },
                Quoted('"'){ .z = u.col },
            }, 0));
            if (users.len == 1) ddl.notice(p, "00000", "{s}", .{lines.items}) else @import("../../sql/util.zig").notice(p, .{ .fields = .{
                .message = try std.fmt.allocPrint(a, "drop cascades to {d} other objects", .{users.len}),
                .detail = lines.items,
            } });
        }
        catalog.codeSet(p, catalog.main_schema, "", n.text, key, null);
        catalog.codeSet(p, catalog.main_schema, "", n.text, pgcatalog.comment_key, null);
    }
}

const User = struct { table: []const u8, col: []const u8 };

/// The columns whose DEFAULT is recorded as `text` (defaults.zig).
fn defaultsOf(ps: *Parser, text: []const u8) Error![]const User {
    var out: std.ArrayList(User) = .empty;
    const q = catalog.Query.initFmt(ps.p.?.db, "SELECT c.tbl, c.col FROM main.xq_catalog c JOIN main.sqlite_schema m ON m.name = c.tbl WHERE c.key = 'default' AND instr(c.value, %Q) ORDER BY m.rowid, c.col", &.{.{ .str = text }}) catch |err| return failed(err);
    defer q.deinit();
    while (q.step() catch |err| return failed(err)) {
        try out.append(ps.arena, .{ .table = try ps.arena.dupe(u8, api.columnText(q.v, 0) orelse ""), .col = try ps.arena.dupe(u8, api.columnText(q.v, 1) orelse "") });
    }
    return out.items;
}

fn failed(err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
}

/// COMMENT ON EXTENSION name IS 'text' | NULL (as pg_dump writes for
/// each): looked at and not kept, pg_available_extensions has the text.
fn comment(ps: *Parser) Error!void {
    const name = try ps.colId();
    try commands.expectWord(ps, "is");
    if (ps.c.peek().kind == .string) ps.c.skip() else try commands.expectWord(ps, "null");
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
    if (!eql(name.text, "plpgsql") and !try installed(ps, name.text)) return ps.c.failState(null, .of("42704"), "extension \"{s}\" does not exist", .{name.text});
}

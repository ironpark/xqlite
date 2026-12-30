//! The text PostgreSQL shows for a column's DEFAULT (pg_get_expr(),
//! information_schema, \d), read from the DEFAULT as it was written.
//!
//! The schema keeps the DEFAULT as SQL the engine runs and sqlite3 reads
//! (a numeric's key X'..', strftime('...', 'now')), which no longer says
//! whether CURRENT_TIMESTAMP or now() was written, `0` or `'0'`. For what
//! ORMs write (a constant, the functions of the time, the user and a new
//! uuid, their casts, AT TIME ZONE, `+ interval '...'`) the text is made
//! here, when the DEFAULT is parsed, and recorded in the catalog
//! (catalog.Key.default); for anything else nothing is, and the text is
//! made from the schema's when it is asked for (pgcatalog.defaultTexts()),
//! as it is for tables made before this was recorded.

const std = @import("std");
const decimal = @import("decimal");
const parser = @import("parser.zig");
const types = @import("types.zig");
const builtins = @import("builtins.zig");
const deparse = @import("deparse.zig");
const valuetext = @import("../valuetext.zig");
const catalog = @import("../../catalog/catalog.zig");
const int = @import("../../sql/sqlite_int.zig");
const pgc = @import("pgcatalog.zig");

const Parser = parser.Parser;
const Error = parser.Error;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn among(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (eql(x, w)) return true;
    return false;
}

const tstz = "timestamp with time zone";
const ts = "timestamp without time zone";

/// A part of the DEFAULT: its text and type. `bare`: a constant without
/// its type (what `::type(n)` is written after).
const Part = struct { text: []const u8, ty: []const u8, bare: ?[]const u8 = null, null: bool = false };

/// The words PostgreSQL shows as they are, in capitals.
const words = std.StaticStringMap([]const u8).initComptime(.{
    .{ "current_timestamp", tstz }, .{ "current_time", "time with time zone" }, .{ "current_date", "date" },
    .{ "localtimestamp", ts },      .{ "localtime", "time without time zone" }, .{ "current_user", "name" },
    .{ "session_user", "name" },    .{ "user", "name" },                        .{ "current_role", "name" },
    .{ "current_catalog", "name" }, .{ "current_schema", "name" },
});

/// The functions without arguments read here.
const functions = std.StaticStringMap([]const u8).initComptime(.{
    .{ "now", tstz },               .{ "clock_timestamp", tstz }, .{ "transaction_timestamp", tstz }, .{ "statement_timestamp", tstz },
    .{ "gen_random_uuid", "uuid" }, .{ "uuidv4", "uuid" },        .{ "uuidv7", "uuid" },              .{ "uuid_generate_v4", "uuid" },
    .{ "uuid_nil", "uuid" },
});

/// PostgreSQL's text of a DEFAULT and the type of its value.
pub const Shown = struct { text: []const u8, ty: []const u8 };

/// Whether the DEFAULT's value must be cast to be one of a column of type
/// `to`: the text of a uuid or a boolean (an assignment converts it; the
/// engine's DEFAULT is stored as it is). What becomes a date or time, or
/// the text of one, is dtcast.zig's.
pub fn converted(x: Shown, to: types.TypeName) bool {
    if (to.array or eql(x.ty, to.name)) return false;
    if (!eql(to.name, "text") and !eql(to.name, "character varying") and !eql(to.name, "character")) return false;
    return among(&.{ "uuid", "boolean", "interval", "numeric" }, x.ty);
}

/// The text of the DEFAULT of a column of type `ty` written from token
/// `start` (a position in the SQL) to the cursor; null for what is not
/// read here. The cursor is where it was after.
pub fn shown(p: *Parser, ty: types.TypeName, start: anytype, end: usize) Error!?Shown {
    if (ty.labels != null) return null;
    const here = p.c.mark();
    defer p.c.reset(here);
    p.c.reset(start);
    if (ty.array) {
        // ARRAY[]::text[]
        if (!p.c.eatKw("array") or !p.c.eatOp("[") or !p.c.eatOp("]") or !p.c.eatOp("::")) return null;
        const t = p.typeName() catch |err| return if (err == error.OutOfMemory) err else null;
        if (!t.array or t.labels != null or p.c.peek().start < end) return null;
        return .{ .text = try std.fmt.allocPrint(p.arena, "ARRAY[]::{s}", .{try types.format(p.arena, t)}), .ty = "" };
    }
    var r: Reader = .{ .p = p, .end = end, .column = ty.name };
    const x = r.sum() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const got = x orelse return null;
    if (p.c.peek().start < end or got.null) return null;
    return .{ .text = got.text, .ty = got.ty };
}

const Reader = struct {
    p: *Parser,
    end: usize,
    column: []const u8,

    const Failed = Error || error{Invalid};

    fn print(r: *Reader, comptime fmt: []const u8, args: anytype) Failed![]const u8 {
        return std.fmt.allocPrint(r.p.arena, fmt, args);
    }

    /// x [+ | - [interval] '...' [::interval]]
    fn sum(r: *Reader) Failed!?Part {
        const p = r.p;
        const x = try r.casts() orelse return null;
        if (eql(x.ty, "numeric") and p.c.eatOp("*")) {
            const n = p.c.peek();
            if (n.kind != .integer) return null;
            p.c.skip();
            const y = try r.number(p.val(n), false) orelse return null;
            if (!eql(y.ty, "integer")) return null;
            return .{ .text = try r.print("({s} * ({s})::numeric)", .{ x.text, y.text }), .ty = "numeric" };
        }
        const plus = p.c.isOp("+");
        if (!plus and !p.c.isOp("-")) return x;
        if (!eql(x.ty, tstz) and !eql(x.ty, ts)) return null;
        p.c.skip();
        const typed = p.c.eatKw("interval");
        const t = p.c.peek();
        if (t.kind != .string) return null;
        p.c.skip();
        if (!typed) {
            if (!p.c.eatOp("::")) return null;
            const to = try p.typeName();
            if (!eql(to.name, "interval") or to.array or to.mods.len > 0 or to.fields.len > 0) return null;
        }
        if (p.c.peek().start < r.end and p.c.peek().kind != .rparen) return null;
        const z = try deparse.normalize(p.arena, p.val(t), "interval");
        return .{ .text = try r.print("({s} {s} {s}::interval)", .{ x.text, if (plus) "+" else "-", try r.quote(z) }), .ty = x.ty };
    }

    /// x [::type ...] [AT TIME ZONE '...']
    fn casts(r: *Reader) Failed!?Part {
        const p = r.p;
        var x = try r.primary() orelse return null;
        while (p.c.eatOp("::")) {
            const ty = try p.typeName();
            x = try r.cast(x, ty) orelse return null;
        }
        if (p.c.eatKws(&.{ "at", "time" })) {
            try p.c.expectKw("zone");
            const z = p.c.peek();
            if (z.kind != .string) return null;
            p.c.skip();
            const other = if (eql(x.ty, tstz)) ts else if (eql(x.ty, ts)) tstz else return null;
            x = .{ .text = try r.print("({s} AT TIME ZONE {s}::text)", .{ x.text, try r.quote(p.val(z)) }), .ty = other };
            while (p.c.eatOp("::")) return null;
        }
        return x;
    }

    fn primary(r: *Reader) Failed!?Part {
        const p = r.p;
        const t = p.c.peek();
        switch (t.kind) {
            .lparen => {
                p.c.skip();
                const x = try r.sum() orelse return null;
                _ = try p.c.expect(.rparen);
                return x;
            },
            .string => {
                p.c.skip();
                if (p.c.isOp("::")) {
                    p.c.skip();
                    return r.constant(p.val(t), try p.typeName(), true);
                }
                return r.constant(p.val(t), .{ .name = r.column, .pos = t.start }, false);
            },
            .integer, .float => {
                p.c.skip();
                return r.number(p.val(t), false);
            },
            .op => {
                if (!p.c.isOp("-")) return null;
                p.c.skip();
                const n = p.c.peek();
                if (n.kind != .integer and n.kind != .float) return null;
                p.c.skip();
                // (-1::numeric is that of 1::numeric.)
                if (p.c.isOp("::")) return null;
                return r.number(p.val(n), true);
            },
            .word => {},
            else => return null,
        }
        const w = p.val(t);
        if (eql(w, "null")) {
            p.c.skip();
            return .{ .text = "NULL", .ty = "", .null = true };
        }
        if (eql(w, "true") or eql(w, "false")) {
            p.c.skip();
            return .{ .text = w, .ty = "boolean" };
        }
        if (eql(w, "interval") and p.c.peekAt(1).kind == .string) {
            p.c.skip();
            const z = p.val(p.c.advance());
            if (p.c.peek().start < r.end and p.c.peek().kind != .rparen) return null;
            return .{ .text = try r.print("{s}::interval", .{try r.quote(try deparse.normalize(p.arena, z, w))}), .ty = w };
        }
        if (eql(w, "timezone") and p.c.peekAt(1).kind == .lparen and p.c.peekAt(2).kind == .string) {
            p.c.skip();
            p.c.skip();
            const z = p.c.advance();
            if (p.c.eatOp("::") and !std.mem.eql(u8, (try p.typeName()).name, "text")) return null;
            if (!p.c.eat(.comma)) return null;
            const x = try r.casts() orelse return null;
            _ = try p.c.expect(.rparen);
            const other = if (eql(x.ty, tstz)) ts else if (eql(x.ty, ts)) tstz else return null;
            return .{ .text = try r.print("timezone({s}::text, {s})", .{ try r.quote(p.val(z)), x.text }), .ty = other };
        }
        if (eql(w, "extract") and p.c.peekAt(1).kind == .lparen and p.c.peekAt(2).kind == .word) {
            p.c.skip();
            p.c.skip();
            const field = p.val(p.c.advance());
            try p.c.expectKw("from");
            const x = try r.casts() orelse return null;
            _ = try p.c.expect(.rparen);
            return .{ .text = try r.print("EXTRACT({s} FROM {s})", .{ field, x.text }), .ty = "numeric" };
        }
        if (among(&.{ "floor", "round", "trunc", "ceil" }, w) and p.c.peekAt(1).kind == .lparen) {
            p.c.skip();
            p.c.skip();
            const x = try r.sum() orelse return null;
            _ = try p.c.expect(.rparen);
            if (!eql(x.ty, "numeric")) return null;
            return .{ .text = try r.print("{s}({s})", .{ w, x.text }), .ty = "numeric" };
        }
        // (Of the search_path, whose name is written alone.)
        if ((eql(w, "public") or eql(w, "pg_catalog")) and p.c.peekAt(1).kind == .dot) {
            const f = p.c.peekAt(2);
            if (f.kind != .word or !functions.has(p.val(f))) return null;
            if (eql(w, "public") != std.mem.startsWith(u8, p.val(f), "uuid_")) return null;
            p.c.skip();
            p.c.skip();
            return r.primary();
        }
        // (The sequence as a regclass is shown, one of public alone.)
        if (eql(w, "nextval") and p.c.peekAt(1).kind == .lparen and p.c.peekAt(2).kind == .string) {
            p.c.skip();
            p.c.skip();
            const z = p.val(p.c.advance());
            if (p.c.eatOp("::") and !eql((try p.typeName()).name, "regclass")) return null;
            _ = try p.c.expect(.rparen);
            for (z) |c| if (std.ascii.isUpper(c) and z[0] != '"') return null;
            const name = if (std.mem.startsWith(u8, z, "public.")) z["public.".len..] else z;
            return .{ .text = try r.print("nextval({s}::regclass)", .{try r.quote(name)}), .ty = "bigint" };
        }
        if (functions.get(w)) |ty| {
            if (p.c.peekAt(1).kind != .lparen or p.c.peekAt(2).kind != .rparen) return null;
            for (0..3) |_| p.c.skip();
            return .{ .text = try r.print("{s}()", .{w}), .ty = ty };
        }
        const ty = words.get(w) orelse return null;
        p.c.skip();
        const name = try std.ascii.allocUpperString(p.arena, w);
        if (p.c.peek().kind != .lparen) return .{ .text = name, .ty = ty };
        if (std.mem.indexOf(u8, w, "time") == null) return null;
        p.c.skip();
        const n = std.fmt.parseInt(u32, p.val(try p.c.expect(.integer)), 10) catch return null;
        _ = try p.c.expect(.rparen);
        // (More is made 6, with a warning.)
        return .{ .text = try r.print("{s}({d})", .{ name, @min(n, 6) }), .ty = ty };
    }

    /// The constant that string `z` is as type `ty` (get_const_expr()).
    /// `cast`: written with it, not the column's.
    fn constant(r: *Reader, z: []const u8, ty: types.TypeName, cast_to: bool) Failed!?Part {
        const p = r.p;
        if (ty.array or ty.labels != null or ty.fields.len > 0) return null;
        const n = ty.name;
        const bare: []const u8, const typed: []const u8 = if (eql(n, "numeric")) blk: {
            const d = decimal.parse(p.arena, std.mem.trim(u8, z, " \t\n\r")) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
            const x = try r.decimalText(d);
            break :blk .{ x, if (x[0] == '\'') try r.print("{s}::numeric", .{x}) else x };
        } else if (among(&.{ "integer", "bigint", "smallint" }, n)) blk: {
            const v = std.fmt.parseInt(i64, std.mem.trim(u8, z, " \t\n\r"), 10) catch return null;
            break :blk .{ "", if (eql(n, "integer") and v >= 0) try r.print("{d}", .{v}) else try r.print("'{d}'::{s}", .{ v, n }) };
        } else if (eql(n, "double precision") or eql(n, "real")) blk: {
            const real = eql(n, "real");
            var msg: [1000]u8 = undefined;
            const v = switch (builtins.floatInput(z, real, &msg)) {
                .value => |v| v,
                .failed => return null,
            };
            var buf: [64]u8 = undefined;
            break :blk .{ "", try r.print("'{s}'::{s}", .{ valuetext.floatText(&buf, v, real), n }) };
        } else if (eql(n, "bytea")) blk: {
            // (Its hex form; the escape form is what the schema's is shown as.)
            if (z.len < 2 or !std.mem.startsWith(u8, z, "\\x") or z.len % 2 != 0) return null;
            for (z[2..]) |c| if (!std.ascii.isHex(c)) return null;
            const x = try r.print("'{s}'", .{try std.ascii.allocLowerString(p.arena, z)});
            break :blk .{ x, try r.print("{s}::bytea", .{x}) };
        } else if (cast_to and among(&.{ "text", "character varying", "json", "jsonb" }, n)) blk: {
            const x = try r.quote(try deparse.normalize(p.arena, z, n));
            break :blk .{ x, try r.print("{s}::{s}", .{ x, n }) };
        } else return null;
        if (ty.mods.len > 0 and cast_to) {
            if (bare.len == 0) return null;
            return .{ .text = try r.print("{s}::{s}", .{ bare, try types.format(p.arena, ty) }), .ty = n };
        }
        return .{ .text = typed, .ty = n, .bare = bare };
    }

    /// The constant of number `z` as written (-z if `neg`).
    fn number(r: *Reader, z: []const u8, neg: bool) Failed!?Part {
        const p = r.p;
        for (z) |c| if (!(std.ascii.isDigit(c) or std.mem.indexOfScalar(u8, ".eE+-", c) != null)) return null;
        const text = if (neg) try r.print("-{s}", .{z}) else z;
        if (std.fmt.parseInt(i64, text, 10)) |v| {
            const int4 = v <= std.math.maxInt(i32) and v >= std.math.minInt(i32);
            if (int4 and v >= 0 and !neg) return .{ .text = try r.print("{d}", .{v}), .ty = "integer" };
            return .{ .text = try r.print("'{d}'::{s}", .{ v, if (int4) "integer" else "bigint" }), .ty = if (int4) "integer" else "bigint" };
        } else |_| {}
        const d = decimal.parse(p.arena, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        const x = try r.decimalText(d);
        return .{ .text = if (x[0] == '\'') try r.print("{s}::numeric", .{x}) else x, .ty = "numeric", .bare = x };
    }

    /// A numeric constant without its type: as a number if it reads as
    /// one of the type.
    fn decimalText(r: *Reader, d: decimal.Dec) Failed![]const u8 {
        const x = decimal.toText(r.p.arena, d) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
        if (std.ascii.isDigit(x[0]) and std.mem.indexOfScalar(u8, x, '.') != null) return x;
        return r.print("'{s}'", .{x});
    }

    /// x::ty
    fn cast(r: *Reader, x: Part, ty: types.TypeName) Failed!?Part {
        if (x.null) return x;
        if (ty.array or ty.labels != null or ty.fields.len > 0) return null;
        const name = try types.format(r.p.arena, ty);
        if (ty.mods.len > 0) if (x.bare) |b| if (eql(x.ty, ty.name) and b.len > 0) return .{ .text = try r.print("{s}::{s}", .{ b, name }), .ty = ty.name };
        if (eql(x.ty, ty.name) and ty.mods.len == 0) return x;
        if (eql(ty.name, "character") or types.regOutput(ty.name) != null) return null;
        return .{ .text = try r.print("({s})::{s}", .{ x.text, name }), .ty = ty.name };
    }

    fn quote(r: *Reader, z: []const u8) Failed![]const u8 {
        return @import("textformat.zig").quoteLiteral(r.p.arena, z);
    }
};

/// `text` (of shown()) as PostgreSQL's pretty printing has it (\d,
/// pg_get_expr(..., true)): without the parentheses of the whole and of
/// what a cast needs none around (`now()::text`). `oid`, `typmod`: the
/// column's type (an operator is in parentheses in the coercion to it).
pub fn pretty(a: std.mem.Allocator, text: []const u8, oid: u32, typmod: i32) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const zoned = std.mem.indexOf(u8, text, " AT TIME ZONE ") == null and std.mem.indexOf(u8, text, "LOCALTIME") == null and std.mem.indexOf(u8, text, "timezone(") == null;
    const own = if (std.mem.indexOf(u8, text, "::interval)") != null) oid == @as(u32, if (zoned) 1184 else 1114) else oid == 1700;
    try group(a, &out, text, own and typmod < 0);
    return out.items;
}

fn group(a: std.mem.Allocator, out: *std.ArrayList(u8), z: []const u8, whole: bool) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < z.len) {
        if (z[i] == '\'') {
            const e = quoted(z, i);
            try out.appendSlice(a, z[i..e]);
            i = e;
            continue;
        }
        if (z[i] != '(') {
            try out.append(a, z[i]);
            i += 1;
            continue;
        }
        const close = closing(z, i) orelse return out.appendSlice(a, z[i..]);
        const in = z[i + 1 .. close];
        // A call's arguments: an operator alone without its own.
        const call = i > 0 and (std.ascii.isAlphanumeric(z[i - 1]) or z[i - 1] == '_');
        const zone = std.mem.indexOf(u8, in, " AT TIME ZONE ") != null;
        const double = in.len > 0 and in[0] == '(' and closing(in, 0) == in.len - 1;
        const keep = call or (!double and operator(in) and (zone or !(whole and i == 0 and close + 1 == z.len)));
        if (keep) try out.append(a, '(');
        try group(a, out, in, call);
        if (keep) try out.append(a, ')');
        i = close + 1;
    }
}

/// Where the string constant at `i` of `z` ends.
fn quoted(z: []const u8, i: usize) usize {
    const escapes = i > 0 and z[i - 1] == 'E';
    var k = i + 1;
    while (k < z.len) : (k += 1) {
        if (escapes and z[k] == '\\') {
            k += 1;
        } else if (z[k] == '\'') {
            if (k + 1 < z.len and z[k + 1] == '\'') k += 1 else return k + 1;
        }
    }
    return z.len;
}

/// The parenthesis that closes the one at `i`.
fn closing(z: []const u8, i: usize) ?usize {
    var depth: usize = 0;
    var k = i;
    while (k < z.len) {
        switch (z[k]) {
            '\'' => {
                k = quoted(z, k);
                continue;
            },
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return k;
            },
            else => {},
        }
        k += 1;
    }
    return null;
}

/// Whether `z` has an operator outside of parentheses.
fn operator(z: []const u8) bool {
    var k: usize = 0;
    while (k < z.len) switch (z[k]) {
        '\'' => k = quoted(z, k),
        '(' => k = (closing(z, k) orelse return false) + 1,
        else => {
            for ([_][]const u8{ " AT TIME ZONE ", " + ", " - ", " * " }) |x| if (std.mem.startsWith(u8, z[k..], x)) return true;
            k += 1;
        },
    };
    return false;
}

/// Whether a DEFAULT of the schema (`text`) is NULL, which PostgreSQL
/// keeps no default for.
pub fn isNull(text: []const u8) bool {
    var z = std.mem.trim(u8, text, " ");
    while (z.len > 1 and z[0] == '(' and z[z.len - 1] == ')') z = std.mem.trim(u8, z[1 .. z.len - 1], " ");
    if (std.ascii.eqlIgnoreCase(z, "null")) return true;
    return std.ascii.startsWithIgnoreCase(z, "cast(null as ") and std.mem.indexOfScalar(u8, z, ')') == z.len - 1;
}

/// PostgreSQL's text of the default `text` (the schema's) of column
/// `name` of `tab`: the one recorded, else what is made of the schema's.
pub fn current(a: std.mem.Allocator, db: *int.Sqlite3, tab: *const int.Table, name: []const u8, text: []const u8) error{OutOfMemory}!?[]const u8 {
    const m = (catalog.metaOf(db, tab) catch null) orelse return null;
    if (recorded(m, name)) |z| return try a.dupe(u8, z);
    const decl = m.declType(name) orelse return null;
    const s = pgc.acquire(db) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer pgc.release(db, s);
    return (try pgc.defaultTexts(a, text, s.typeOfDecl(.postgres, decl)[0], &.{}, pgc.columnTypeOf(decl)[1], .{ .types = .{ .s = s, .path = &pgc.Snapshot.default_path } })).plain;
}

/// What the catalog says of the default of `meta` (a table's column of
/// `name`), if the table is PostgreSQL's.
pub fn recorded(meta: ?*const catalog.TableMeta, name: []const u8) ?[]const u8 {
    const m = meta orelse return null;
    if (m.dialect != .postgres) return null;
    return m.value(name, catalog.Key.default);
}

test "postgres default texts, pretty" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "now()", "now()" },
        .{ "(now())::text", "now()::text" },
        .{ "(0)::numeric", "0::numeric" },
        .{ "(now() AT TIME ZONE 'it''s (x'::text)", "(now() AT TIME ZONE 'it''s (x'::text)" },
        .{ "((now() AT TIME ZONE 'utc'::text))::date", "(now() AT TIME ZONE 'utc'::text)::date" },
        .{ "((now())::timestamp without time zone + '1 day'::interval)", "now()::timestamp without time zone + '1 day'::interval" },
        .{ "((EXTRACT(epoch FROM now()) * (1000)::numeric))::bigint", "(EXTRACT(epoch FROM now()) * 1000::numeric)::bigint" },
        .{ "floor((EXTRACT(epoch FROM now()) * (1000)::numeric))", "floor(EXTRACT(epoch FROM now()) * 1000::numeric)" },
        .{ "'(1)'::text", "'(1)'::text" },
        .{ "timezone('utc'::text, now())", "timezone('utc'::text, now())" },
    }) |c| try std.testing.expectEqualStrings(c[1], try pretty(a, c[0], if (std.mem.indexOf(u8, c[0], "interval") != null) 1184 else 1700, -1));
}

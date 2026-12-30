//! What CREATE INDEX says that an index of SQLite does not have: the
//! method (gin and hash indexes are B-trees of the same columns here),
//! operator classes, and an order of nulls that is not the direction's.
//! It is kept for the catalog alone (pg_index, pg_get_indexdef(): what a
//! migration tool compares its model to), in a comment of the index's
//! text, after its columns:
//!
//!   /*xq_index:<method>;<item>;<item>...*/   item: [<class>][:f | :l][@<collation>]
//!
//! (SQLite keeps it through every rename.) An index that is a B-tree of
//! default classes and orders has none.

const std = @import("std");
const pgc = @import("pgcatalog.zig");
const parser = @import("parser.zig");
const tree = @import("../../ir/tree.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const tag = "xq_index:";

/// The access methods an index may name, and their pg_am rows.
pub const Method = enum(u32) {
    btree = 403,
    hash = 405,
    gin = 2742,
};

/// An index column's: its operator class and NULLS FIRST / LAST.
pub const Item = struct {
    class: ?[]const u8 = null,
    nulls_first: ?bool = null,
    collation: ?[]const u8 = null,
    /// ASC or DESC is written.
    ordered: bool = false,
};

pub const Options = struct {
    method: Method = .btree,
    items: []const Item = &.{},
};

/// The checks of CREATE INDEX on its method (DefineIndex()) and the text
/// of its comment, null for a B-tree without options.
pub fn text(ps: *parser.Parser, o: Options, unique: bool) parser.Error!?[]const u8 {
    const c = &ps.c;
    const method = @tagName(o.method);
    if (o.method != .btree) {
        if (unique) return c.failState(null, .of("0A000"), "access method \"{s}\" does not support unique indexes", .{method});
        if (o.method == .hash and o.items.len > 1) return c.failState(null, .of("0A000"), "access method \"hash\" does not support multicolumn indexes", .{});
        for (o.items) |it| if (it.ordered or it.nulls_first != null) {
            const what = if (it.ordered) "ASC/DESC" else "NULLS FIRST/LAST";
            return c.failState(null, .of("0A000"), "access method \"{s}\" does not support {s} options", .{ method, what });
        };
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(ps.arena, "{s}{s}", .{ tag, method });
    var any = o.method != .btree;
    for (o.items) |it| {
        try out.append(ps.arena, ';');
        if (it.class) |n| {
            if (named(o.method, n) == null) return c.failState(null, .of("42704"), "operator class \"{s}\" does not exist for access method \"{s}\"", .{ n, method });
            try out.appendSlice(ps.arena, n);
            any = true;
        }
        if (it.nulls_first) |f| {
            try out.appendSlice(ps.arena, if (f) ":f" else ":l");
            any = true;
        }
        if (it.collation) |z| if (std.mem.indexOfAny(u8, z, "*/;:@") == null) {
            try out.print(ps.arena, "@{s}", .{z});
            any = true;
        };
    }
    return if (any) out.items else null;
}

/// The options index text `sql` keeps.
pub fn of(a: Allocator, sql: []const u8) error{OutOfMemory}!Options {
    const start = std.mem.indexOf(u8, sql, "/*" ++ tag) orelse return .{};
    const close = std.mem.indexOfPos(u8, sql, start, "*/") orelse return .{};
    return parse(a, sql[start + 2 .. close]);
}

/// The options of text() `z`.
pub fn parse(a: Allocator, z: []const u8) error{OutOfMemory}!Options {
    var it = std.mem.splitScalar(u8, z[tag.len..], ';');
    const method = std.meta.stringToEnum(Method, it.next().?) orelse return .{};
    var items: std.ArrayList(Item) = .empty;
    while (it.next()) |y| {
        const at = std.mem.indexOfScalar(u8, y, '@') orelse y.len;
        const x = y[0..at];
        const colon = std.mem.indexOfScalar(u8, x, ':') orelse x.len;
        try items.append(a, .{
            .class = if (colon > 0) x[0..colon] else null,
            .nulls_first = if (colon < x.len) std.mem.endsWith(u8, x, "f") else null,
            .collation = if (at < y.len) y[at + 1 ..] else null,
        });
    }
    return .{ .method = method, .items = items.items };
}

/// The operator class `name` of `method`: its OID.
pub fn named(method: Method, name: []const u8) ?u32 {
    for (pgc.opclasses) |c| if (c[1] == @backingInt(method) and eql(u8, c[2], name)) return c[0];
    return null;
}

/// The default class of `method` for a column of type `oid`, 0 for none
/// (GetDefaultOpClass()).
pub fn default(method: Method, oid: u32) u32 {
    if (method == .btree) return pgc.defaultOpclass(oid);
    for (pgc.opclasses) |c| if (c[1] == @backingInt(method) and c[5] and c[4] == oid) return c[0];
    const b = pgc.builtinType(oid) orelse return 0;
    return switch (b.cat) {
        'S' => named(method, "text_ops") orelse 0,
        'A' => named(method, "array_ops") orelse 0,
        else => 0,
    };
}

pub fn className(oid: u32) []const u8 {
    for (pgc.opclasses) |c| if (c[0] == oid) return c[2];
    return "";
}

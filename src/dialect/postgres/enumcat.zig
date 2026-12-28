//! PostgreSQL's enum types (enums.zig) in its catalog: the OIDs of each
//! type, of its array and of its labels (pg_type, pg_enum), and the
//! lookups by them of what gives or takes an OID (pgcatalog.zig's
//! columns, format_type(), regtype, the wire server).
//!
//! A type has no number of its own in the file, so its OID is made of its
//! name, as a table's is (pgcatalog.zig's assign()): the same in every
//! connection and after opening the database again. The types are numbered
//! with the row types of the relations (both are rows of pg_type), by keys
//! that sort before any relation's: where two share a number the enum
//! keeps it, so an enum's OID depends on the enums alone. That lets the
//! wire server number them from the catalog in memory (list()), without
//! the snapshot of every relation. A type of another name is another OID
//! (PostgreSQL's ALTER TYPE ... RENAME TO keeps it).

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const catalog = @import("../../catalog/catalog.zig");
const nsp_mod = @import("../../catalog/schema.zig");
const enums = @import("enums.zig");
const pgc = @import("pgcatalog.zig");
const state = @import("state.zig");
const dialect = @import("../dialect.zig");

const Allocator = std.mem.Allocator;
const Oom = error{OutOfMemory};
const Sqlite3 = int.Sqlite3;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// An enum type, of the catalog of main.
pub const EnumType = struct {
    /// Its name in xq_catalog (a column's declared type).
    name: []const u8,
    /// The labels, a JSON array.
    json: []const u8,
    oid: u32 = 0,
    /// The OID of its array (_mood).
    array: u32 = 0,
    nsp: u32 = pgc.oid_public,
};

/// A type of `oid`: an enum's, or its array's.
pub const Found = struct { t: *const EnumType, array: bool };

pub fn byOid(types: []const EnumType, oid: u32) ?Found {
    if (oid < pgc.first_user_oid) return null;
    for (types) |*t| {
        if (t.oid == oid) return .{ .t = t, .array = false };
        if (t.array == oid) return .{ .t = t, .array = true };
    }
    return null;
}

/// The type declared as `decl` ("mood", "mood[]").
pub fn byDecl(types: []const EnumType, decl: []const u8) ?Found {
    for (types) |*t| {
        if (!std.mem.startsWith(u8, decl, t.name)) continue;
        const rest = decl[t.name.len..];
        if (rest.len == 0) return .{ .t = t, .array = false };
        if (eql(rest, "[]")) return .{ .t = t, .array = true };
    }
    return null;
}

/// The keys of `types` in pg_type's numbering, for pgc.assign(): each
/// type's, then its array's.
pub fn keys(a: Allocator, types: []const EnumType, out: *std.ArrayList([]const u8)) Oom!void {
    for (types) |t| {
        try out.append(a, try std.mem.concat(a, u8, &.{ "\x00e\x00", t.name }));
        try out.append(a, try std.mem.concat(a, u8, &.{ "\x00e\x00", t.name, "[]" }));
    }
}

/// The numbers assign() gave the keys() of `types`.
pub fn number(types: []EnumType, oids: []const u32) void {
    for (types, 0..) |*t, i| {
        t.oid = oids[2 * i];
        t.array = oids[2 * i + 1];
    }
}

/// The enum types of main in the order of their names, not numbered.
/// The names and labels are the catalog's in memory.
pub fn read(db: *Sqlite3, a: Allocator) ![]EnumType {
    var out: std.ArrayList(EnumType) = .empty;
    const m = try catalog.meta(db, catalog.main_schema, "") orelse return out.items;
    for (m.entries) |e| {
        if (eql(e.key, enums.key)) try out.append(a, .{ .name = e.col, .json = e.value });
    }
    return out.items;
}

/// read(), with the OIDs a snapshot of the catalog gives them.
pub fn list(db: *Sqlite3, a: Allocator) ![]EnumType {
    const types = try read(db, a);
    var k: std.ArrayList([]const u8) = .empty;
    try keys(a, types, &k);
    number(types, try pgc.assign(a, 't', k.items));
    return types;
}

/// Whether search_path has the schema of the types.
pub fn visible(db: *const Sqlite3, a: Allocator) Oom!bool {
    for (try state.splitPath(a, db.xq.postgres.searchPath())) |n| {
        if (std.ascii.eqlIgnoreCase(n, "public")) return true;
    }
    return false;
}

/// Type `name` as format_type() writes it: quoted if it must be, with its
/// schema if search_path does not have it.
pub fn shown(db: *const Sqlite3, a: Allocator, name: []const u8, array: bool) Oom![]const u8 {
    return std.mem.concat(a, u8, &.{ if (try visible(db, a)) "" else "public.", try pgc.quoteIdent(a, name), if (array) "[]" else "" });
}

/// dialect.Hooks.user_types.
pub fn userTypes(db: *Sqlite3, a: Allocator) int.Error![]const dialect.UserType {
    const types = try list(db, a);
    const out = try a.alloc(dialect.UserType, types.len);
    for (types, out) |t, *o| o.* = .{
        .name = try a.dupe(u8, t.name),
        .shown = try shown(db, a, t.name, false),
        .oid = t.oid,
        .array = t.array,
        .labels = try enums.parse(a, try a.dupe(u8, t.json)),
    };
    return out;
}

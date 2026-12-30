//! The types of the database itself (PostgreSQL's CREATE TYPE ... AS
//! ENUM, Db.userTypes()) of a connection: the OIDs its columns and
//! parameters are described with (those of pg_type), and the binary form
//! of their values, an enum's its label's text. values.zig has PostgreSQL's
//! own types.
//!
//! The types are read when a statement has a column or a parameter of a
//! type types.zig does not know (load()), so that a client of a database
//! without any pays nothing.

const std = @import("std");
const xqlite = @import("xqlite");
const pg_types = xqlite.pg_types;
const values = @import("values.zig");
const Out = @import("wire.zig").Out;

const Oid = pg_types.Oid;
const Type = xqlite.types.Type;
const Value = xqlite.Value;

const UserTypes = @This();

arena: std.heap.ArenaAllocator,
list: []const xqlite.UserType = &.{},
/// `list` may be older than the message being answered.
stale: bool = true,

pub fn init(gpa: std.mem.Allocator) UserTypes {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(u: *UserTypes) void {
    u.arena.deinit();
}

/// Read the types of `db` again. (One that cannot be read has none: its
/// columns are text.)
pub fn load(u: *UserTypes, db: *xqlite.Db) error{OutOfMemory}!void {
    u.list = &.{};
    u.stale = false;
    _ = u.arena.reset(.retain_capacity);
    u.list = db.userTypes(u.arena.allocator()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => &.{},
    };
}

/// A type of the database, or its array.
pub const Found = struct { t: *const xqlite.UserType, array: bool };

pub fn find(u: *const UserTypes, o: Oid) ?Found {
    if (o < pg_types.first_user_oid) return null;
    for (u.list) |*t| {
        if (t.oid == o) return .{ .t = t, .array = false };
        if (t.array == o) return .{ .t = t, .array = true };
    }
    return null;
}

/// Whether a type types.parse() read as `t` may be one of the database.
pub fn mayBe(t: Type) bool {
    return t.logical == .unknown or (t.logical == .array and t.element == .unknown);
}

/// The OID of a column or parameter of type `t`, declared as `name`.
pub fn oidOf(u: *const UserTypes, t: Type, name: ?[]const u8) Oid {
    if (t.logical == .unknown) if (name) |z| if (std.mem.eql(u8, z, "void")) return pg_types.oid.void;
    if (mayBe(t)) if (name) |z| for (u.list) |*x| {
        if (std.mem.eql(u8, x.name, z)) return x.oid;
        if (z.len == x.name.len + 2 and std.mem.startsWith(u8, z, x.name) and std.mem.endsWith(u8, z, "[]")) return x.array;
    };
    return pg_types.ofType(t);
}

pub fn typeLen(u: *const UserTypes, o: Oid) i16 {
    if (u.find(o)) |f| return if (f.array) -1 else 4;
    return pg_types.typeLen(o);
}

pub fn binaryOut(u: *const UserTypes, o: Oid) bool {
    return u.find(o) != null or values.binaryOut(o);
}

pub fn writeBinary(u: *const UserTypes, out: *Out, o: Oid, t: Type, v: Value) !void {
    const f = u.find(o) orelse return values.writeBinary(out, o, t, v);
    const z = switch (v) {
        .text => |z| z,
        else => return error.Unencodable,
    };
    if (f.array) return values.writeArray(out, f.t.oid, .{ .logical = .text }, z);
    try out.field(z);
}

pub fn decodeBinary(u: *const UserTypes, a: std.mem.Allocator, o: Oid, b: []const u8) values.DecodeError!Value {
    const f = u.find(o) orelse return values.decodeBinary(a, o, b);
    return .{ .text = if (f.array) try values.decodeArray(a, pg_types.oid.text, b) else b };
}

/// The first text of `v` (a value of type `o`) that is no label of the
/// enum, null if there is none.
pub fn badLabel(u: *const UserTypes, a: std.mem.Allocator, o: Oid, v: Value) error{OutOfMemory}!?struct { type: []const u8, label: []const u8 } {
    const f = u.find(o) orelse return null;
    const z = switch (v) {
        .text => |z| z,
        else => return null,
    };
    if (!f.array) return if (isLabel(f.t, z)) null else .{ .type = f.t.shown, .label = z };
    const x = xqlite.pgtext.array.parse(a, z, true) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    for (x.elems) |e| if (e) |l| if (!isLabel(f.t, l)) return .{ .type = f.t.shown, .label = l };
    return null;
}

fn isLabel(t: *const xqlite.UserType, z: []const u8) bool {
    for (t.labels) |l| if (std.mem.eql(u8, l, z)) return true;
    return false;
}

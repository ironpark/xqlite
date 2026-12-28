//! The columns of an index in the DETAIL of its duplicate key, as
//! PostgreSQL's BuildIndexValueDescription() writes them: `Key (lower(a),
//! b)=(x, 1) already exists.`; a column by its name, an expression as
//! pg_get_indexdef() prints it (deparse.zig), quoted where PostgreSQL
//! quotes. The text of an expression is that of the CREATE INDEX, kept in
//! sqlite_schema, or for the statement that makes the index its own
//! (Parse.xq_index_sql).

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const api = @import("../../vdbe/api.zig");
const ctypes = @import("../../sql/types.zig");
const catalog = @import("../../catalog/catalog.zig");
const dialect = @import("../dialect.zig");
const deparse = @import("deparse.zig");
const pgcatalog = @import("pgcatalog.zig");

const Oom = error{OutOfMemory};
const Column = dialect.Constraint.KeyColumn;

/// Constraint.key_columns: the columns of `idx`; null where the text of
/// an expression is beyond deparse.zig (the DETAIL is left out).
pub fn columns(p: *int.Parse, idx: *int.Index) Oom!?[]const Column {
    const a = p.arena;
    const t = idx.table;
    const m = catalog.metaOf(p.db, t) catch null;
    const out = try a.alloc(Column, idx.n_key_col);
    var items: []const []const u8 = &.{};
    var scope: deparse.Scope = .{};
    if (idx.col_expr != null) {
        items = try pgcatalog.indexItems(a, try textOf(p, idx) orelse return null);
        const its = try a.alloc(deparse.Item, 1);
        its[0] = .{ .name = t.name, .attrs = try attrs(a, t, m) };
        scope.items = its;
    }
    for (out, idx.ai_column[0..idx.n_key_col], 0..) |*x, c, i| {
        if (c != int.XN_EXPR) {
            const name = if (c >= 0) t.cols[@intCast(c)].name() else if (t.i_pkey >= 0) t.cols[@intCast(t.i_pkey)].name() else "rowid";
            const cm = if (m) |y| y.column(name) else null;
            x.* = .{ .text = try pgcatalog.quoteIdent(a, name), .type = if (cm) |y| y.type else null };
            continue;
        }
        if (i >= items.len) return null;
        const tx = try deparse.indexTexts(a, pgcatalog.stripParens(pgcatalog.stripOrder(items[i])), scope);
        x.* = .{
            .text = tx.column.pretty orelse return null,
            .type = if (tx.type.len > 0) ctypes.parse(.postgres, tx.type) else null,
        };
    }
    return out;
}

/// The CREATE INDEX of `idx`.
fn textOf(p: *int.Parse, idx: *int.Index) Oom!?[]const u8 {
    if (p.xq_index_sql) |z| return z;
    const i_db = @import("../../sql/prepare.zig").schemaToIndex(p.db, idx.schema);
    if (i_db < 0) return null;
    var q = catalog.Query.initFmt(p.db, "SELECT sql FROM \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " WHERE type='index' AND name=%Q", &.{
        .{ .str = p.db.dbs.items[@intCast(i_db)].name }, .{ .str = idx.name },
    }) catch return null;
    defer q.deinit();
    if (!(q.step() catch return null)) return null;
    return try p.arena.dupe(u8, api.columnText(q.v, 0) orelse return null);
}

/// The columns of `t` for the deparser.
fn attrs(a: std.mem.Allocator, t: *const int.Table, m: ?*const catalog.TableMeta) Oom![]const pgcatalog.Attr {
    const out = try a.alloc(pgcatalog.Attr, t.cols.len);
    for (out, t.cols, 0..) |*x, *c, i| {
        const cm = if (m) |y| y.column(c.name()) else null;
        const decl: ?[]const u8 = if (cm) |y| y.decl_type else null;
        const ty = pgcatalog.columnType(if (decl != null) m.?.dialect else .sqlite, decl orelse @import("../../sql/build.zig").columnType(c, ""));
        x.* = .{ .rel = 0, .name = c.name(), .num = @intCast(i + 1), .type_oid = ty[0], .typmod = ty[1] };
    }
    return out;
}

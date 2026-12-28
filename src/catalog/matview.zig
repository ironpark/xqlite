//! Materialized views (PostgreSQL's) in the file: an ordinary table that
//! holds the rows, and beside it a view that holds the query.
//!
//!     CREATE TABLE "mv"("a" INTEGER, "n" INTEGER) STRICT
//!     CREATE VIEW "xq_matview:mv" AS SELECT "a", count(*) AS "n" ...
//!
//! and two entries of the table in xq_catalog (col ''):
//!
//!     key = 'matview'       value = the name of the view (companion)
//!     key = 'unpopulated'   value = '1' while it has no rows to read
//!                           (WITH NO DATA), else no entry
//!
//! The query is a view of the schema, and not a text of the catalog, so
//! that what happens to views happens to it: a rename of a table or a
//! column it reads (in any dialect, or by sqlite3) is written in it, as
//! are the labels of an enum type; what it depends on is found as a
//! view's; it is copied by VACUUM and undone by ROLLBACK. sqlite3 reads
//! the rows as those of any table.
//!
//! The companion of "s.mv", of a schema of CREATE SCHEMA, is
//! "s.xq_matview:mv". A materialized view keeps it when it is renamed;
//! the entry says which it is. No dialect lists companions.
//!
//! A program that knows nothing of this may drop the table and leave the
//! entry and the companion, or make another table of the name: a table is
//! a materialized view only while its companion is there and the catalog
//! has a type for each of its columns (companion()). A companion that is
//! no table's is not listed either, and no table depends on it.

const std = @import("std");
const int = @import("../sql/sqlite_int.zig");
const build = @import("../sql/build.zig");
const catalog = @import("catalog.zig");
const schemas = @import("schema.zig");

const Sqlite3 = int.Sqlite3;
const Table = int.Table;
const Allocator = std.mem.Allocator;

/// The xq_catalog keys of the table.
pub const key = "matview";
pub const unpopulated_key = "unpopulated";

/// What the name of a companion begins with, after its schema.
pub const tag = "xq_matview:";

/// A condition on the name of a view, true for all but companions, to
/// put after the name, as catalog.not_catalog_table (`_` is any
/// character of LIKE's: a name one off is hidden too).
pub const not_companion = " NOT LIKE '%" ++ tag ++ "%'";

/// Whether `name` is a companion's.
pub fn isCompanionName(name: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(name, tag)) return true;
    const s = schemas.split(name) orelse return false;
    return std.ascii.startsWithIgnoreCase(s.name, tag);
}

/// The view that holds the query of `t`; null if `t` is no materialized
/// view. (It may read the catalog: catalog.metaOf().)
pub fn companion(db: *Sqlite3, t: *const Table) ?*Table {
    if (!t.isOrdinary()) return null;
    const m = (catalog.metaOf(db, t) catch return null) orelse return null;
    const name = m.value("", key) orelse return null;
    const v = build.findTable(db, name, catalog.schemaName(db, t)) orelse return null;
    if (!v.isView()) return null;
    for (t.cols) |*c| if (m.declType(c.name()) == null) return null;
    return v;
}

pub fn is(db: *Sqlite3, t: *const Table) bool {
    return companion(db, t) != null;
}

/// Whether materialized view `t` has rows to read.
pub fn populated(db: *Sqlite3, t: *const Table) bool {
    const m = (catalog.metaOf(db, t) catch return true) orelse return true;
    return m.value("", unpopulated_key) == null;
}

/// The materialized view whose query is view `v`.
pub fn owner(db: *Sqlite3, v: *const Table) ?*Table {
    if (!v.isView() or !isCompanionName(v.name)) return null;
    const s = v.schema orelse return null;
    var it = s.tbl_hash.valueIterator();
    while (it.next()) |t| if (companion(db, t.*) == v) return t.*;
    return null;
}

/// A name for the companion of table `name` of database `schema`: one
/// that nothing has.
pub fn companionName(db: *Sqlite3, a: Allocator, schema: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    var prefix: []const u8 = "";
    var bare = name;
    if (schemas.split(name)) |s| if (schemas.exists(db, s.schema) catch false) {
        prefix = name[0 .. s.schema.len + 1];
        bare = s.name;
    };
    var out = try std.fmt.allocPrint(a, "{s}" ++ tag ++ "{s}", .{ prefix, bare });
    var k: usize = 1;
    while (build.findTable(db, out, schema) != null) : (k += 1) {
        out = try std.fmt.allocPrint(a, "{s}" ++ tag ++ "{s}:{d}", .{ prefix, bare, k });
    }
    return out;
}

test isCompanionName {
    const t = std.testing;
    try t.expect(isCompanionName("xq_matview:mv"));
    try t.expect(isCompanionName("s.xq_matview:mv"));
    try t.expect(!isCompanionName("mv"));
    try t.expect(!isCompanionName("s.mv"));
    try t.expect(!isCompanionName("xq_matviews"));
}

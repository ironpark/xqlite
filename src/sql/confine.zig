//! xqlite: a confined connection (Db.OpenOptions.confined), for SQL that
//! comes from someone who may use the database but not the machine: a
//! client of a wire protocol server. An authorizer (auth.zig) refuses,
//! as the statement is compiled, with "not authorized" (SQLITE_AUTH):
//!
//!  - ATTACH of a file, and so VACUUM INTO, which attaches its output
//!    (a file name that is not a literal is refused too). Private
//!    databases, ATTACH '' and ':memory:', are allowed; VACUUM uses one.
//!  - A PRAGMA that sets what reaches beyond the connection: the file's
//!    journal mode, exclusive locking, writable_schema, the process's
//!    heap limits and temporary directory, the dialect (a protocol's
//!    session relies on its own). Reading a pragma is allowed, and so are
//!    those of `settable`.

const std = @import("std");
const int = @import("sqlite_int.zig");
const auth = @import("auth.zig");

/// The pragmas that may be given a value: those whose value is what to
/// report on, maintenance, and settings of the connection alone that
/// cannot damage the file.
const settable = std.StaticStringMapWithEql(void, std.ascii.eqlIgnoreCase).initComptime(.{
    .{"table_info"},         .{"table_xinfo"},        .{"table_list"},
    .{"index_info"},         .{"index_xinfo"},        .{"index_list"},
    .{"foreign_key_list"},   .{"foreign_key_check"},  .{"integrity_check"},
    .{"quick_check"},        .{"optimize"},           .{"wal_checkpoint"},
    .{"incremental_vacuum"}, .{"analysis_limit"},     .{"user_version"},
    .{"application_id"},     .{"busy_timeout"},       .{"cache_size"},
    .{"foreign_keys"},       .{"defer_foreign_keys"}, .{"recursive_triggers"},
    .{"query_only"},         .{"temp_store"},
});

/// Confine `db`: the statements prepared from now on. It takes the place
/// of the connection's authorizer.
pub fn confine(db: *int.Sqlite3) void {
    auth.setAuthorizer(db, authorize, null);
}

fn authorize(_: ?*anyopaque, code: i32, a1: ?[*:0]const u8, a2: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8) i32 {
    const allowed = switch (code) {
        auth.Code.ATTACH => blk: {
            const file = std.mem.span(a1 orelse break :blk false);
            break :blk file.len == 0 or std.mem.eql(u8, file, ":memory:");
        },
        auth.Code.PRAGMA => a2 == null or settable.has(std.mem.span(a1.?)),
        else => true,
    };
    return if (allowed) auth.OK else auth.DENY;
}

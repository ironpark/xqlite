//! xqlite: an embedded SQL database ported from SQLite to Zig.
//!
//! Layers are ported bottom-up; see README.md for the roadmap.

const std = @import("std");

// ============================================================== Zig API
// The primary public surface: every public name of src/xqlite.zig (the
// one list of them; see docs/zig-api.md), re-exported here, which the
// comptime block below checks. The low-level exports further down stay
// for the shell, tools and tests.

pub const api = @import("xqlite.zig");
pub const Db = api.Db;
pub const Stmt = api.Stmt;
pub const Savepoint = api.Savepoint;
pub const Script = api.Script;
pub const Origin = api.Origin;
pub const ColumnSource = api.ColumnSource;
pub const TypeName = api.TypeName;
pub const ColumnConstraints = api.ColumnConstraints;
pub const Backup = api.Backup;
pub const BlobHandle = api.BlobHandle;
pub const OpenOptions = api.OpenOptions;
pub const JournalMode = api.JournalMode;
pub const Dialect = api.Dialect;
pub const TransactionMode = api.TransactionMode;
pub const VfsOption = api.VfsOption;
pub const Error = api.Error;
pub const SqlError = api.SqlError;
pub const UsageError = api.UsageError;
pub const ResultCode = api.ResultCode;
pub const ErrorInfo = api.ErrorInfo;
pub const Notice = api.Notice;
pub const Diagnostics = api.Diagnostics;
pub const Value = api.Value;
pub const Kind = api.Kind;
pub const Blob = api.Blob;
pub const ZeroBlob = api.ZeroBlob;
pub const EnumStorage = api.EnumStorage;
pub const free = api.free;
pub const FunctionOptions = api.FunctionOptions;
pub const Args = api.Args;
pub const types = api.types;
pub const pg_types = api.pg_types;
/// What the sessions of a PostgreSQL server share (Db.setPeers()).
pub const pg_peers = Db.pg_peers;
pub const UserType = api.UserType;
pub const display = api.display;
pub const decimal = api.decimal;
pub const repr = api.repr;
pub const FilterArgs = api.FilterArgs;

comptime {
    for (std.meta.declarations(api)) |name| {
        if (!@hasDecl(@This(), name)) @compileError("root.zig must re-export `" ++ name ++ "` of xqlite.zig");
        const mine = @field(@This(), name);
        const theirs = @field(api, name);
        if (@TypeOf(mine) != @TypeOf(theirs) or (@TypeOf(mine) == type and mine != theirs)) {
            @compileError("root." ++ name ++ " is not xqlite.zig's " ++ name);
        }
    }
}

pub const varint = @import("xqlite_storage").varint;
/// Byte loops sixteen bytes at a time (hex digits, searches) that the
/// wire servers and the shell share with the engine.
pub const simd = @import("xqlite_base").simd;
/// What a statement is (Stmt.command()).
pub const command = @import("sql/command.zig");
/// What PostgreSQL's COPY copies and how (Stmt.copy()).
pub const Copy = @import("sql/copy.zig").Copy;
/// The scanners of the dialects' lexers (pkg/sql/lexer), which the wire
/// servers' scan of statement text uses too (src/server/command.zig).
pub const sqllex = @import("sql/lexer");
/// PostgreSQL's array text (pkg/pgtext), which the wire server reads and
/// writes.
pub const pgtext = @import("pgtext");

pub const vfs = @import("xqlite_vfs").vfs;
pub const MemVfs = @import("xqlite_vfs").mem.MemVfs;
/// The POSIX VFS; void on WebAssembly, which has no POSIX locks.
pub const UnixVfs = switch (@import("builtin").os.tag) {
    .wasi, .freestanding => void,
    else => @import("xqlite_vfs").unix.UnixVfs,
};
/// The WASI VFS (docs/wasm.md); void but on wasm32-wasi.
pub const WasiVfs = if (@import("builtin").os.tag == .wasi) @import("xqlite_vfs").wasi.WasiVfs else void;
/// The VFS whose files the embedder supplies through imports
/// (docs/wasm.md); void but on wasm32-freestanding.
pub const HostVfs = if (@import("builtin").os.tag == .freestanding) @import("xqlite_vfs").host.HostVfs else void;
/// The file-system VFS of the target: UnixVfs, WasiVfs or HostVfs.
pub const OsVfs = vfs.OsVfs;
/// A VFS wrapper that crashes the process at a chosen write (testing aid).
pub const crash_vfs = @import("xqlite_vfs").crash;

/// The storage layer, a package of its own (pkg/storage).
pub const pager = @import("xqlite_storage").pager;
pub const pcache = @import("xqlite_storage").pcache;

pub const btree = @import("xqlite_storage").btree;

pub const record = @import("xqlite_storage").record;

/// SQLite's parser (sqlite3RunParser()) and its token codes (TK_*).
pub const sqlite_parser = @import("dialect/sqlite/parser.zig");
pub const TK = @import("sql/tk.zig").TK;
/// SQLite's lexer (sqllex), and sqlite3GetToken() on it.
pub const sqlite_lexer = @import("dialect/sqlite/lexer.zig");
/// SQL dialects: frontends and semantic hooks (Phase 4).
pub const dialect = @import("dialect/dialect.zig");
/// The common IR the frontends lower into.
pub const ir = @import("ir/ir.zig");
/// Dialect metadata (xq_catalog) and sequences (xq_sequence).
pub const catalog = @import("catalog/catalog.zig");
pub const sql_util = @import("sql/util.zig");
pub const numeric = @import("xqlite_base").numeric;
pub const printf = @import("sql/printf.zig");
/// The allocators: sqlite3_malloc() and the per-connection lookaside
/// (malloc.c).
pub const malloc = @import("sql/malloc.zig");

/// The SQL interface: connections (sql.main) and statement execution.
pub const sql = struct {
    pub const Sqlite3 = @import("sql/sqlite_int.zig").Sqlite3;
    pub const main = @import("sql/main.zig");
    pub const legacy = @import("sql/legacy.zig");
    pub const prepare = @import("sql/prepare.zig");
    pub const complete = @import("sql/complete.zig");
    /// The online backup API (sqlite3_backup_*).
    pub const backup = @import("sql/backup.zig");
    pub const api = @import("vdbe/api.zig");
    /// Virtual table modules (sqlite3_module, sqlite3_create_module()).
    pub const vtab = @import("sql/vtab.zig");
    /// A prepared statement (sqlite3_stmt).
    pub const Stmt = @import("vdbe/vdbe_int.zig").Vdbe;
    pub const RC = @import("sql/sqlite_int.zig").RC;
    /// Connection flags (Sqlite3.flags; SQLITE_DBCONFIG_* and PRAGMAs).
    pub const DbFlag = @import("sql/sqlite_int.zig").DbFlag;
    /// Process-wide state (sqlite3GlobalConfig, the PRNG, test controls).
    pub const global = @import("sql/global.zig");
    /// The SQLite version the engine is a port of (sqlite_version()).
    pub const sqlite_version = @import("sql/func/func.zig").sqlite_version;
    /// sqlite3_randomness(): an empty buffer resets the PRNG.
    pub const randomness = @import("sql/func/func.zig").randomness;
};

/// Loading SQLite extension libraries into a connection the engine
/// opened (Db.loadExtension(), the shell's .load), with the C ABI's
/// loader: `load()`, and `close()` in place of sql.main.close(). Using it
/// compiles the C ABI into the program (src/capi/bridge.zig).
pub const loadext = @import("capi/bridge.zig");

/// What the engine is built with (`zig build -Ddialects=... -Dext=...`):
/// `dialect_<name>` and `ext_<name>` bools, and xqlite's `version`
/// (build.zig.zon).
pub const config = @import("xqlite_config");

/// Extensions from ext/misc that the sqlite3 shell builds in (unless
/// -Dext leaves them out: see `config`).
pub const ext = struct {
    /// generate_series() (series.c).
    pub const series = @import("ext/series.zig");
    /// vtablog (vtablog.c), a virtual table that prints its method calls.
    pub const vtablog = @import("ext/vtablog.zig");
};

pub const vdbe = struct {
    pub const mem = @import("vdbe/mem.zig");
    pub const aux = @import("vdbe/aux.zig");
    pub const serial = @import("vdbe/serial.zig");
};

// Analyze every declaration of the SQL layer, which is not yet reachable
// from a public entry point.
test {
    inline for (.{
        @import("vdbe/mem.zig"),                 @import("vdbe/aux.zig"),             @import("vdbe/serial.zig"),
        @import("vdbe/vdbe_int.zig"),            @import("sql/expr.zig"),             @import("sql/build.zig"),
        @import("sql/select.zig"),               @import("sql/window.zig"),           @import("sql/main.zig"),
        @import("sql/util.zig"),                 @import("sql/walker.zig"),           @import("sql/trigger.zig"),
        @import("dialect/sqlite/parser.zig"),    @import("vdbe/exec.zig"),            @import("vdbe/sorter.zig"),
        @import("vdbe/rowset.zig"),              @import("vdbe/api.zig"),             @import("sql/func/func.zig"),
        @import("sql/prepare.zig"),              @import("sql/legacy.zig"),           @import("sql/resolve.zig"),
        @import("sql/expr_code.zig"),            @import("sql/coll.zig"),             @import("sql/func/date.zig"),
        @import("sql/sql_test.zig"),             @import("sql/pragma.zig"),           @import("sql/pragma_test.zig"),
        @import("sql/where/where_int.zig"),      @import("sql/where/where.zig"),      @import("sql/where/where_loop.zig"),
        @import("sql/where/where_code.zig"),     @import("sql/where/where_expr.zig"), @import("sql/where/where_test.zig"),
        @import("sql/vtab.zig"),                 @import("ext/series.zig"),           @import("sql/malloc.zig"),
        @import("ext/vtablog.zig"),              @import("vdbe/vdbevtab.zig"),        @import("sql/vtab_test.zig"),
        @import("vdbe/exec/control.zig"),        @import("vdbe/exec/register.zig"),   @import("vdbe/exec/arith.zig"),
        @import("vdbe/exec/record.zig"),         @import("vdbe/exec/txn.zig"),        @import("vdbe/exec/cursor.zig"),
        @import("vdbe/exec/btree_ops.zig"),      @import("vdbe/exec/agg.zig"),        @import("vdbe/exec/vtab_ops.zig"),
        @import("vdbe/exec/misc.zig"),           @import("sql/sqlite_int.zig"),       @import("dialect/dialect.zig"),
        @import("ir/ir.zig"),                    @import("catalog/catalog.zig"),      @import("catalog/sequence.zig"),
        @import("sql/analyze.zig"),              @import("sql/analyze_test.zig"),     @import("vdbe/utf.zig"),
        @import("dialect/sqlite/normalize.zig"), @import("sql/typing.zig"),           @import("vdbe/p5.zig"),
        @import("vdbe/opcodes.zig"),
    }) |file| std.testing.refAllDecls(file);
}

test {
    std.testing.refAllDecls(@import("sql/attach.zig"));
    std.testing.refAllDecls(@import("sql/uri.zig"));
    std.testing.refAllDecls(@import("sql/serialize.zig"));
    std.testing.refAllDecls(@import("sql/snapshot.zig"));
    _ = @import("sql/attach_test.zig");
}

test {
    std.testing.refAllDecls(@import("sql/complete.zig"));
}

test {
    std.testing.refAllDecls(@import("sql/auth.zig"));
}

test {
    std.testing.refAllDecls(@import("sql/vacuum.zig"));
    std.testing.refAllDecls(@import("sql/backup.zig"));
    _ = @import("sql/vacuum_test.zig");
}

test {
    // The fuzzers' smoke test (`zig build fuzz` runs them for longer).
    _ = @import("fuzz_tests.zig");
}

test {
    std.testing.refAllDecls(@import("sql/func/json.zig"));
}

/// The SQLite release this port tracks (SQLITE_VERSION_NUMBER), defined
/// by the storage package, which writes it into the file header.
pub const sqlite_version_number = @import("xqlite_storage").sqlite_version_number;

test {
    std.testing.refAllDecls(@This());
}

test "read header of a database written by sqlite3" {
    const bytes = @embedFile("testdata/basic.db");
    const h = try btree.header.Header.parse(bytes[0..btree.header.size]);
    try std.testing.expectEqual(@as(u32, 1024), h.page_size);
    try std.testing.expectEqual(@as(u32, 42), h.user_version);
    try std.testing.expectEqual(@as(u32, 1481724236), h.application_id);
    try std.testing.expectEqual(btree.header.TextEncoding.utf8, h.text_encoding);
    try std.testing.expectEqual(@as(u32, 4), h.schema_format);
    try std.testing.expect(h.inHeaderSizeValid());
    try std.testing.expectEqual(@as(u32, bytes.len / 1024), h.database_size);
}

//! The seam between the public Zig API (src/api/*.zig) and the engine.
//!
//! This is the *only* file of the API layer that imports engine
//! internals. Everything else in src/api talks to the engine through the
//! functions and type aliases below, which follow the C API
//! (sqlite3_open_v2(), sqlite3_step(), sqlite3_column_*(), ...) but speak
//! the engine's error set, `Error`: the result code of each engine call
//! becomes an error here (int.check()), while the connection keeps the
//! extended code and the message, as in C.
//!
//! Callbacks that the engine calls (functions, collations, modules) are
//! C-shaped, with a `void*` context. The API builds them with the
//! engine's typed helpers re-exported here (destructor(), withUserData(),
//! Module.constructor(), thunk() ...), so no cast from `void*` is written
//! by hand above this file.

const std = @import("std");
const int = @import("../sql/sqlite_int.zig");
const main_mod = @import("../sql/main.zig");
const legacy = @import("../sql/legacy.zig");
const prepare_mod = @import("../sql/prepare.zig");
const backup_mod = @import("../sql/backup.zig");
const blob_mod = @import("../vdbe/blob.zig");
const api = @import("../vdbe/api.zig");
const vi = @import("../vdbe/vdbe_int.zig");
const mem = @import("../vdbe/mem.zig");
const callback = @import("../sql/callback.zig");
const coll = @import("../sql/coll.zig");
const vtab = @import("../sql/vtab.zig");
const sql_func = @import("../sql/func/func.zig");
const util = @import("../sql/util.zig");
const printf = @import("../sql/printf.zig");
const types = @import("../sql/types.zig");
const TK = @import("../sql/tk.zig").TK;
const thunk_mod = @import("xqlite_base").thunk;

pub const Vfs = @import("xqlite_vfs").vfs.Vfs;
pub const MemVfs = @import("xqlite_vfs").mem.MemVfs;
/// The file-system VFS of the target (UnixVfs, WasiVfs or HostVfs).
pub const OsVfs = @import("xqlite_vfs").vfs.OsVfs;
/// PRAGMA journal_mode values.
pub const JournalMode = @import("xqlite_storage").pager.JournalMode;

/// A connection (sqlite3*).
pub const Handle = int.Sqlite3;
/// A prepared statement (sqlite3_stmt*).
pub const Vm = vi.Vdbe;
/// A value (sqlite3_value*): a function argument or a column.
pub const Mem = vi.Mem;
/// The context of a function call (sqlite3_context*).
pub const Context = vi.Context;

/// The errors of the engine, one per result code (see int.Error).
pub const Error = int.Error;
/// The result codes (SQLITE_OK ...), primary and extended.
pub const RC = int.RC;
/// The error of a result code that is not OK.
pub const codeError = int.codeError;
/// The result code of an error, for C-shaped callbacks that return one.
pub const errorCode = int.errorCode;

/// Fundamental datatypes (SQLITE_INTEGER ...).
pub const type_integer = vi.SQLITE_INTEGER;
pub const type_float = vi.SQLITE_FLOAT;
pub const type_text = vi.SQLITE_TEXT;
pub const type_blob = vi.SQLITE_BLOB;

/// The English text of a result code (sqlite3_errstr()).
pub fn errStr(code: i32) [:0]const u8 {
    return util.errStr(code);
}

// ============================================================ connection

pub const OpenFlags = main_mod.OpenFlags;

/// sqlite3_open_v2(). `out` receives the connection, which must be
/// closed even if opening failed; it stays null only if the connection
/// object itself could not be allocated.
pub fn open(v: Vfs, path: []const u8, flags: OpenFlags, out: *?*Handle) Error!void {
    return int.check(main_mod.open(v, path, flags, out));
}

/// sqlite3_close(): error.Busy while statements are not finalized.
pub fn close(h: *Handle) Error!void {
    return int.check(main_mod.close(h));
}

/// Frees the C ABI's state of a connection after the engine closed it
/// (src/capi/bridge.zig's release()).
pub const ReleaseExt = *const fn (*anyopaque) void;

/// sqlite3_load_extension() of `file` (entry point `proc`, null for the
/// default) into `h`, with the C ABI's loader (src/capi/bridge.zig): only
/// a program that calls this compiles the C ABI in. `release` receives
/// what frees the state the load gives the connection, to call with
/// Handle.capi once it is closed (set even if the load fails). On
/// wasm32-freestanding, without a C library, there is no loader.
pub fn loadExtension(h: *Handle, file: [:0]const u8, proc: ?[:0]const u8, release: *?ReleaseExt) Error!void {
    if (comptime @import("builtin").os.tag == .freestanding) {
        main_mod.errorWithMsg(h, int.RC.ERROR, "extension loading is not supported", .{});
        return int.check(int.RC.ERROR);
    } else {
        const bridge = @import("../capi/bridge.zig");
        const rc = bridge.load(h, file, proc);
        if (h.capi != null) release.* = bridge.release;
        return int.check(rc);
    }
}

/// sqlite3_exec() without a callback.
pub fn exec(h: *Handle, sql: []const u8) Error!void {
    return int.check(legacy.exec(h, sql, null, null, null));
}

/// sqlite3_prepare_v2(): the statement, or null if `sql` holds none;
/// `tail` receives the text after it.
///
/// `declared` names the types of its parameters that are known before it is
/// compiled, as a column is declared of them in the connection's dialect
/// (null: as the statement uses the parameter).
pub fn prepare(h: *Handle, sql: []const u8, declared: []const ?[]const u8, tail: *[]const u8) Error!?*Vm {
    var vm: ?*Vm = null;
    const ids = h.gpa.alloc(u16, declared.len) catch return error.OutOfMemory;
    defer h.gpa.free(ids);
    for (ids, declared) |*id, t| id.* = if (t) |z| @import("../sql/typing.zig").intern(h, h.xq.lang.dialect, z) catch return error.OutOfMemory else 0;
    h.xq.declared = ids;
    defer h.xq.declared = &.{};
    try int.check(prepare_mod.prepareV2(h, sql, &vm, tail));
    return vm;
}

/// prepare() of NUL-terminated text, parsed in place: for a script,
/// whose rest `tail` points into the same text.
pub fn prepareZ(h: *Handle, sql: [:0]const u8, tail: *[:0]const u8) Error!?*Vm {
    var vm: ?*Vm = null;
    try int.check(prepare_mod.prepareV3Z(h, sql, .{}, &vm, tail));
    return vm;
}

/// Whether `sql` holds no token but white space, comments and
/// semicolons, by the rules of the SQL tokenizer.
pub fn onlyTrivia(gpa: std.mem.Allocator, sql: []const u8) error{OutOfMemory}!bool {
    if (sql.len == 0) return true;
    // The tokenizer reads NUL-terminated text.
    var buf: [256]u8 = undefined;
    const z: [:0]const u8 = if (sql.len < buf.len) blk: {
        @memcpy(buf[0..sql.len], sql);
        buf[sql.len] = 0;
        break :blk buf[0..sql.len :0];
    } else try gpa.dupeSentinel(u8, sql, 0);
    defer if (z.ptr != &buf) gpa.free(z);
    var i: usize = 0;
    while (i < z.len) {
        const t = @import("../dialect/sqlite/lexer.zig").getToken(z, i);
        switch (t.tk) {
            TK.SPACE, TK.COMMENT, TK.SEMI => i += t.len,
            else => return false,
        }
    }
    return true;
}

/// What the last error is beyond its code (int.ErrorState), if known.
pub fn errorState(h: *const Handle) ?int.ErrorState {
    return if (h.err_code != RC.OK) h.err_state else null;
}

/// The objects the error of state `st` is about.
pub fn errorNames(h: *const Handle, st: int.ErrorState) int.ErrorNames {
    return h.xq.error_names.of(st);
}

pub fn extendedErrcode(h: *const Handle) i32 {
    return main_mod.extendedErrcode(h);
}

pub fn errmsg(h: *Handle) [:0]const u8 {
    return main_mod.errmsg(h);
}

pub fn errorOffset(h: *const Handle) i32 {
    return main_mod.errorOffset(h);
}

/// Set the error of the connection to `code` with a formatted message
/// (sqlite3ErrorWithMsg()). The error offset is cleared, and if the
/// message cannot be allocated the connection reports the English text
/// of `code` rather than an older message.
pub fn setError(h: *Handle, code: i32, comptime fmt: []const u8, args: anytype) void {
    main_mod.setError(h, code);
    main_mod.errorWithMsg(h, code, fmt, args);
}

/// The error of a connection (code, message and offset), taken out of
/// it by saveError() and put back by restoreError(). The message is
/// moved, not copied, so it is kept whole and saving cannot fail.
pub const SavedError = struct {
    code: i32,
    offset: i32,
    message: ?*Mem,
    state: ?int.ErrorState,
};

/// Take the error of `h` out of the connection: calls made until
/// restoreError() start from a connection without a message.
pub fn saveError(h: *Handle) SavedError {
    const s: SavedError = .{ .code = h.err_code, .offset = h.err_byte_offset, .message = h.err, .state = h.err_state };
    h.err = null;
    h.err_state = null;
    return s;
}

/// Make `s` the error of `h` again, dropping any error set since
/// saveError().
pub fn restoreError(h: *Handle, s: SavedError) void {
    if (h.err) |e| {
        mem.release(e);
        h.gpa.destroy(e);
    }
    h.err = s.message;
    h.err_code = s.code;
    h.err_byte_offset = s.offset;
    h.err_state = s.state;
}

// ================================================================ backup

/// An online backup (sqlite3_backup*).
pub const BackupHandle = backup_mod.Backup;

/// sqlite3_backup_init(): the error is recorded on `dest`.
pub fn backupInit(dest: *Handle, dest_name: []const u8, src: *Handle, src_name: []const u8) Error!*BackupHandle {
    return backup_mod.init(dest, dest_name, src, src_name) orelse {
        const rc = main_mod.errcode(dest);
        return codeError(if (rc != RC.OK) rc else RC.ERROR);
    };
}

/// sqlite3_backup_step(): true once the copy is complete (SQLITE_DONE).
/// An error is recorded on `dest` (sqlite3_backup_step() itself leaves
/// that to sqlite3_backup_finish()).
pub fn backupStep(b: *BackupHandle, dest: *Handle, n_page: i32) Error!bool {
    const rc = backup_mod.step(b, n_page);
    if (rc == RC.DONE) return true;
    if (rc == RC.OK) return false;
    main_mod.setError(dest, rc);
    return codeError(rc);
}

/// sqlite3_backup_finish().
pub fn backupFinish(b: *BackupHandle) Error!void {
    return int.check(backup_mod.finish(b));
}

/// sqlite3_backup_remaining() and sqlite3_backup_pagecount().
pub fn backupRemaining(b: *const BackupHandle) u32 {
    return @bitCast(backup_mod.remaining(b));
}

pub fn backupPagecount(b: *const BackupHandle) u32 {
    return @bitCast(backup_mod.pagecount(b));
}

// ============================================================== blobs

/// An open blob (sqlite3_blob*).
pub const BlobHandle = blob_mod.Incrblob;

/// sqlite3_blob_open(): the error is recorded on `h`.
pub fn blobOpen(h: *Handle, database: ?[]const u8, table: []const u8, column: []const u8, rowid: i64, writable: bool) Error!*BlobHandle {
    var out: ?*BlobHandle = null;
    try int.check(blob_mod.open(h, database, table, column, rowid, writable, &out));
    return out.?;
}

/// sqlite3_serialize(): a copy of database `schema` from the library
/// allocator (free with libFree()), or null if there is no such database
/// (error.NotFound) or no memory.
pub fn serialize(h: *Handle, schema: []const u8) Error![]u8 {
    const r = @import("../sql/serialize.zig").serialize(h, schema, 0);
    if (r.size < 0) return error.NotFound;
    if (r.size == 0) return &.{};
    const d = r.data orelse return error.OutOfMemory;
    return d[0..@intCast(r.size)];
}

/// sqlite3_free() of memory from serialize().
pub fn libFree(p: []u8) void {
    if (p.len > 0) @import("../sql/malloc.zig").free(p.ptr);
}

/// sqlite3_deserialize() of a copy of `bytes` (resizable, or read-only).
pub fn deserialize(h: *Handle, schema: []const u8, bytes: []const u8, read_only: bool) Error!void {
    const ser = @import("../sql/serialize.zig");
    const m = @import("../sql/malloc.zig");
    const buf = m.malloc(@max(bytes.len, 1)) orelse return error.OutOfMemory;
    @memcpy(buf[0..bytes.len], bytes);
    const flags = ser.DESERIALIZE_FREEONCLOSE | (if (read_only) ser.DESERIALIZE_READONLY else ser.DESERIALIZE_RESIZEABLE);
    const n: i64 = @intCast(bytes.len);
    return int.check(ser.deserialize(h, schema, buf, n, n, flags));
}

/// sqlite3_blob_reopen(), sqlite3_blob_read() and sqlite3_blob_write().
pub fn blobReopen(b: *BlobHandle, rowid: i64) Error!void {
    return int.check(blob_mod.reopen(b, rowid));
}

pub fn blobRead(b: *BlobHandle, buf: []u8, offset: i32) Error!void {
    return int.check(blob_mod.read(b, buf, offset));
}

pub fn blobWrite(b: *BlobHandle, data: []const u8, offset: i32) Error!void {
    return int.check(blob_mod.write(b, data, offset));
}

/// sqlite3_blob_bytes(): 0 once the blob has expired.
pub fn blobBytes(b: *const BlobHandle) i32 {
    return blob_mod.bytes(b);
}

/// sqlite3_blob_close().
pub fn blobClose(b: *BlobHandle) Error!void {
    return int.check(blob_mod.close(b));
}

pub fn lastInsertRowid(h: *const Handle) i64 {
    return main_mod.lastInsertRowid(h);
}

pub fn changes(h: *const Handle) i64 {
    return api.changes(h);
}

pub fn totalChanges(h: *const Handle) i64 {
    return api.totalChanges(h);
}

pub fn autocommit(h: *const Handle) bool {
    return main_mod.getAutocommit(h);
}

pub fn busyTimeout(h: *Handle, ms: i32) void {
    _ = main_mod.busyTimeout(h, ms);
}

/// The SQL dialects.
pub const Dialect = @import("../dialect/dialect.zig").Dialect;

/// xqlite: the dialect of the statements prepared from now on.
pub fn setDialect(h: *Handle, d: Dialect) void {
    main_mod.setDialect(h, d);
}

pub fn getDialect(h: *const Handle) Dialect {
    return main_mod.getDialect(h);
}

/// sqlite3_db_config(SQLITE_DBCONFIG_ENABLE_FKEY).
pub fn setForeignKeys(h: *Handle, on: bool) void {
    _ = main_mod.dbConfig(h, .enable_fkey, @intFromBool(on));
}

/// One argument of printSql().
pub const PrintArg = printf.Arg;

/// Render `fmt` with SQLite's printf (%w, %q ...) into `buf`; null if it
/// does not fit, or if `gpa` (for the temporary buffer of a long %w or
/// %q argument) is out of memory.
pub fn printSql(gpa: std.mem.Allocator, buf: []u8, fmt: []const u8, args: []const PrintArg) ?[]const u8 {
    var acc = printf.StrAccum.init(gpa, buf, 0);
    acc.appendf(fmt, args);
    if (acc.acc_error != 0) return null;
    return acc.slice();
}

// ============================================================= statement

/// sqlite3_step(): true for a row, false once the statement is done.
pub fn step(v: *Vm) Error!bool {
    return switch (api.step(v)) {
        RC.ROW => true,
        RC.DONE => false,
        else => |r| int.codeError(r),
    };
}

/// sqlite3_reset(). Its result, the error of the last step, has already
/// been reported by step().
pub fn reset(v: *Vm) void {
    _ = api.reset(v);
}

/// sqlite3_finalize(). As for reset(), the result is not needed.
pub fn finalize(v: *Vm) void {
    _ = api.finalize(v);
}

pub fn clearBindings(v: *Vm) void {
    api.clearBindings(v);
}

/// sqlite3_sql(): the text of the statement.
pub fn sqlText(v: *const Vm) ?[]const u8 {
    return v.sql;
}

/// What the statement is, as its frontend recorded it
/// (sql/command.zig).
pub fn command(v: *const Vm) @import("../sql/command.zig").Command {
    return v.xq_command;
}

/// What PostgreSQL's COPY copies and how (sql/copy.zig); null for any
/// other statement.
pub fn copyOf(v: *const Vm) ?*const @import("../sql/copy.zig").Copy {
    return v.xq_copy;
}

/// sqlite3_stmt_readonly().
pub fn stmtReadonly(v: *const Vm) bool {
    return v.read_only;
}

/// The table column a result column reads (Stmt.Origin).
pub const Origin = struct {
    /// The schema name: "main", "temp" or that of an attached database.
    database: []const u8,
    table: []const u8,
    column: []const u8,
};

/// The origin of result column `i` (SQLITE_ENABLE_COLUMN_METADATA's
/// sqlite3_column_database_name(), _table_name(), _origin_name()), or
/// null for an expression. The names are valid until the statement is
/// finalized.
pub fn columnOrigin(v: *Vm, i: usize) ?Origin {
    if (!prepare_mod.columnMetadata(v)) return null;
    return .{
        .database = api.columnNameOf(v, i, vi.COLNAME_DATABASE) orelse return null,
        .table = api.columnNameOf(v, i, vi.COLNAME_TABLE) orelse return null,
        .column = api.columnNameOf(v, i, vi.COLNAME_COLUMN) orelse return null,
    };
}

/// The table or view a result column names (Stmt.ColumnSource).
pub const ColumnSource = vi.ColumnSource;

/// The table or view in FROM that result column `i` names, in a dialect
/// with types (typing.active()); null for an expression.
pub fn columnSource(v: *Vm, i: usize) ?ColumnSource {
    if (v.explain != .none or !prepare_mod.columnMetadata(v) or i >= v.xq_col_sources.len) return null;
    const s = v.xq_col_sources[i];
    return if (s.number == 0) null else s;
}

/// The number the connection's dialect gives table or view `table` of
/// database `database` (PostgreSQL's pg_class.oid); null if it numbers
/// none.
pub fn relationOid(h: *Handle, database: []const u8, table: []const u8) Error!?u32 {
    return @import("../dialect/dialect.zig").relationOid(h, database, table);
}

/// Record the origins of result columns while compiling (as
/// SQLITE_ENABLE_COLUMN_METADATA builds do), rather than compiling a
/// statement again on its first columnOrigin().
pub fn setColumnMetadata(h: *Handle, on: bool) void {
    h.col_metadata = on;
}

/// xqlite: keep the statements prepared from now on to the database
/// (confine.zig).
pub fn confine(h: *Handle) void {
    @import("../sql/confine.zig").confine(h);
}

/// xqlite: a notice of a statement (PostgreSQL's NOTICE).
pub const Notice = int.Notice;

/// The notices the statement reports each time it runs (int.Notice).
pub fn notices(v: *const Vm) []const Notice {
    return v.xq_notices;
}

/// Those of notices() that are of the statements `v` ran.
pub fn stepNotices(v: *const Vm) []const Notice {
    return v.xq_notices[v.xq_own_notices..];
}

/// xqlite: the snapshots and locks of a client's transaction on a wire
/// server (sql/txnwait.zig).
pub fn refreshSnapshot(h: *Handle) void {
    @import("../sql/txnwait.zig").refresh(h);
}

pub fn acquireLocks(v: *Vm) Error!void {
    if (!@import("../sql/txnwait.zig").acquire(v)) return codeError(v.db.err_code);
}

/// The lowest level of notice the connection's client is sent, by its
/// dialect's settings (PostgreSQL's client_min_messages).
pub fn noticeLevel(h: *const Handle) Notice.Level {
    return @import("../dialect/dialect.zig").noticeLevel(h);
}

/// The dialect the statement was compiled in.
pub fn statementDialect(v: *const Vm) Dialect {
    return v.xq_lang.dialect;
}

/// The type the statement gives result column `i`, where it knows one
/// (sql/typing.zig: a comparison is a boolean, a cast is of its target
/// type, a column of a subquery is of the type of the subquery's): null
/// if it does not, and always for SQLite's dialect.
pub fn resultType(v: *const Vm, i: usize) ?types.Type {
    if (i >= v.xq_col_types.len) return null;
    const t = v.xq_col_types[i];
    return if (t.logical == .unknown) null else t;
}

/// The type the statement gives parameter `i` (1-based), where it knows
/// one: the type of what the parameter is compared with, computed with
/// or stored into (`a = ?`, `? + 1`, `INSERT INTO t VALUES (?)`, sql/
/// typing.zig); null if it does not, and always for SQLite's dialect.
/// What a protocol describes a prepared statement's parameters with
/// (PostgreSQL's ParameterDescription).
pub fn paramType(v: *const Vm, i: usize) ?types.Type {
    if (i == 0 or i > v.xq_param_types.len) return null;
    const t = v.xq_param_types[i - 1];
    return if (t.logical == .unknown) null else t;
}

/// The name of the type the statement gives parameter `i` (1-based), where
/// it is one paramType() does not tell: an enum's of PostgreSQL's dialect
/// ("mood", "mood[]"; userTypes()).
pub fn paramTypeName(v: *const Vm, i: usize) ?[]const u8 {
    if (i == 0 or i > v.xq_param_names.len) return null;
    return v.xq_param_names[i - 1];
}

/// A type of a database (dialect.UserType).
pub const UserType = @import("../dialect/dialect.zig").UserType;

/// The types the databases of the connection's dialect define themselves
/// (PostgreSQL's CREATE TYPE ... AS ENUM), allocated in `a`.
pub fn userTypes(h: *Handle, a: std.mem.Allocator) Error![]const UserType {
    return @import("../dialect/dialect.zig").userTypes(h, a);
}

/// Whether the statement counts the rows it changes (an INSERT, UPDATE or
/// DELETE, as the dialects lower theirs): what sqlite3_changes() reports
/// after it.
pub fn countsChanges(v: *const Vm) bool {
    return v.change_cnt_on;
}

/// Whether the statement is a query of no result columns (PostgreSQL's
/// `SELECT;`, `SELECT FROM t`): its rows, of no value, are its result.
pub fn queryOfNoColumns(v: *const Vm) bool {
    return v.xq_no_columns;
}

/// Whether the statement's rows are those of PostgreSQL's binary cursor
/// (a FETCH from a cursor of DECLARE BINARY): a wire protocol sends them
/// in the binary format, where the types have one.
pub fn binaryRows(v: *const Vm) bool {
    return v.xq_binary_rows;
}

/// A column's type as the catalog records it.
pub const CatalogType = struct {
    /// The declared type, as written in `dialect`.
    name: []const u8,
    /// `name` read (types.parse()).
    type: types.Type,
    /// The dialect that made the table.
    dialect: Dialect,
};

/// What the schema says of a table column (sqlite3_table_column_metadata()
/// and the table's indexes).
pub const ColumnConstraints = struct {
    not_null: bool,
    /// Part of the PRIMARY KEY.
    primary_key: bool,
    /// The INTEGER PRIMARY KEY of an AUTOINCREMENT table.
    autoincrement: bool,
    /// Part of a UNIQUE index (not the PRIMARY KEY).
    unique: bool,
    /// The first column of an index that is not UNIQUE.
    indexed: bool,
};

/// The constraints of column `column` of table `table` in database
/// `schema`, from the schema in memory (it is read when a statement is
/// compiled); null for a view, or a table or column it does not have.
pub fn columnConstraints(h: *Handle, schema: []const u8, table: []const u8, column: []const u8) ?ColumnConstraints {
    const build = @import("../sql/build.zig");
    const tab = build.findTable(h, table, schema) orelse return null;
    if (tab.isView()) return null;
    const i = build.columnIndex(tab, column);
    if (i < 0) return null;
    const col = &tab.cols[@intCast(i)];
    var c: ColumnConstraints = .{
        .not_null = col.not_null != .None,
        .primary_key = col.col_flags.PRIMKEY,
        .autoincrement = tab.i_pkey == i and tab.tab_flags.Autoincrement,
        .unique = false,
        .indexed = false,
    };
    var idx = tab.index;
    while (idx) |x| : (idx = x.next) {
        const key = x.ai_column[0..x.n_key_col];
        if (x.isPrimaryKey()) continue;
        if (x.isUnique()) {
            if (std.mem.indexOfScalar(i16, key, @intCast(i)) != null) c.unique = true;
        } else if (key.len > 0 and key[0] == i) c.indexed = true;
    }
    return c;
}

/// The declared type of a column in the dialect that made its table
/// (xq_catalog, read into memory once per schema version), and that
/// dialect; null if the catalog has none. `name` is valid until the
/// connection's schema or catalog changes (copy it to keep it).
pub fn catalogType(h: *Handle, schema: []const u8, table: []const u8, column: []const u8) Error!?CatalogType {
    const catalog = @import("../catalog/catalog.zig");
    const m = try catalog.meta(h, schema, table) orelse return null;
    const c = m.column(column) orelse return null;
    const name = c.decl_type orelse return null;
    return .{ .name = name, .type = c.type, .dialect = m.dialect };
}

/// The schema version of database `name` as the connection last read it
/// (its schema cookie, without reading the file), or null if there is no
/// such database.
pub fn schemaVersion(h: *const Handle, name: []const u8) ?u32 {
    for (h.dbs.items) |*d| {
        if (std.ascii.eqlIgnoreCase(d.name, name)) return @bitCast(d.schema.schema_cookie);
    }
    return null;
}

const timeout = @import("../dialect/postgres/timeout.zig");
/// Forget how long `v` ran (statement_timeout).
pub fn restartClock(v: *Vm) void {
    v.xq_ran = 0;
}
/// The end of a COPY FROM STDIN that begins now (statement_timeout), to be
/// compared with monotonicUs(); 0: none.
pub const statementDeadline = timeout.deadline;
pub const monotonicUs = @import("../util/platform.zig").monotonicUs;

/// sqlite3_interrupt(): stop the statements running on `h` at their next
/// check. Safe from any thread (an atomic flag).
pub fn interrupt(h: *Handle) void {
    h.is_interrupted.store(true, .monotonic);
}

/// How many times the statement has been compiled again after a schema
/// change (sqlite3_stmt_status(SQLITE_STMTSTATUS_REPREPARE)): its result
/// columns may have changed when this does.
pub fn reprepareCount(v: *const Vm) u32 {
    return v.counters.get(.reprepare);
}

pub fn bindNull(v: *Vm, i: usize) Error!void {
    return int.check(api.bindNull(v, i));
}

pub fn bindInt64(v: *Vm, i: usize, x: i64) Error!void {
    return int.check(api.bindInt64(v, i, x));
}

pub fn bindDouble(v: *Vm, i: usize, x: f64) Error!void {
    return int.check(api.bindDouble(v, i, x));
}

/// The text is copied (SQLITE_TRANSIENT).
pub fn bindText(v: *Vm, i: usize, x: []const u8) Error!void {
    return int.check(api.bindText(v, i, x));
}

/// The blob is copied (SQLITE_TRANSIENT).
pub fn bindBlob(v: *Vm, i: usize, x: []const u8) Error!void {
    return int.check(api.bindBlob(v, i, x));
}

pub fn bindZeroblob(v: *Vm, i: usize, n: i32) Error!void {
    return int.check(api.bindZeroblob(v, i, n));
}

pub fn bindParameterCount(v: *const Vm) usize {
    return api.bindParameterCount(v);
}

/// 0 if there is no parameter of that name (prefix included).
pub fn bindParameterIndex(v: *const Vm, name: []const u8) usize {
    return api.bindParameterIndex(v, name);
}

pub fn bindParameterName(v: *const Vm, i: usize) ?[]const u8 {
    return api.bindParameterName(v, i);
}

pub fn columnCount(v: *const Vm) usize {
    return api.columnCount(v);
}

pub fn columnName(v: *Vm, i: usize) ?[:0]const u8 {
    return api.columnName(v, i);
}

pub fn columnDecltype(v: *Vm, i: usize) ?[:0]const u8 {
    return api.columnDecltype(v, i);
}

pub fn columnType(v: *Vm, i: usize) i32 {
    return api.columnType(v, i);
}

pub fn columnInt64(v: *Vm, i: usize) i64 {
    return api.columnInt64(v, i);
}

pub fn columnDouble(v: *Vm, i: usize) f64 {
    return api.columnDouble(v, i);
}

pub fn columnText(v: *Vm, i: usize) ?[:0]const u8 {
    return api.columnText(v, i);
}

pub fn columnBlob(v: *Vm, i: usize) ?[]const u8 {
    return api.columnBlob(v, i);
}

// ================================================================ values

pub fn valueType(m: *const Mem) i32 {
    return api.valueType(m);
}

pub fn valueInt64(m: *Mem) i64 {
    return api.valueInt64(m);
}

pub fn valueDouble(m: *Mem) f64 {
    return api.valueDouble(m);
}

pub fn valueText(m: *Mem) ?[:0]const u8 {
    return api.valueText(m);
}

pub fn valueBlob(m: *Mem) ?[]const u8 {
    return api.valueBlob(m);
}

// ======================================================= typed callbacks

/// A C-shaped destructor (`void(*)(void*)`): xDestroy.
pub const DestructorFn = int.DestructorFn;
/// The DestructorFn of a typed destructor `fn (*T) void`.
pub const destructor = int.destructor;
/// The C-shaped function of type `Fn` that calls `f`, a function taking
/// the `void*` context of `Fn` typed (thunk.thunk()).
pub const thunk = thunk_mod.thunk;
/// A context pointer, maybe to const, as a C-shaped `void*`.
pub const eraseConst = thunk_mod.eraseConst;

// ============================================================= functions

/// A scalar function or aggregate step (xFunc / xStep).
pub const StepFn = int.FuncDef.StepFn;
/// An aggregate finalizer or window xValue.
pub const FinalFn = int.FuncDef.FinalFn;
/// The StepFn of `f` (`fn (*Context, []*Mem, data: *T) void`), which
/// takes the user data of its function typed. Register it with
/// userDataFor(f, data).
pub const withUserData = int.FuncDef.withUserData;
pub const userDataFor = int.FuncDef.userDataFor;

/// The user data of the function `ctx` calls, registered with
/// withUserData(f), as `f` takes it: for an xFinal or xValue (which have
/// no typed form of their own) of the function whose step is `f`.
pub fn userDataOf(ctx: *const Context, comptime f: anytype) int.FuncDef.UserData(f) {
    return ctx.func.userDataOf(f);
}

/// The aggregate context of `ctx` as a `T` (sqlite3_aggregate_context()),
/// zeroed on the first call of a group; null if out of memory. 8-byte
/// aligned.
pub fn aggContext(comptime T: type, ctx: *Context) ?*T {
    return sql_func.aggContext(T, ctx, true);
}

/// Options of an application-defined function (the flags of
/// sqlite3_create_function_v2()).
pub const FunctionFlags = struct {
    /// The function always gives the same result for the same arguments
    /// (SQLITE_DETERMINISTIC), so it may be used in indexes and CHECK
    /// constraints, and calls with constant arguments may be folded.
    deterministic: bool = false,
    /// Only callable from top-level SQL, not from views, triggers or
    /// schema structures (SQLITE_DIRECTONLY).
    direct_only: bool = false,
    /// Safe to call from schema structures even with trusted_schema off
    /// (SQLITE_INNOCUOUS).
    innocuous: bool = false,
};

/// sqlite3_create_window_function() (and sqlite3_create_function_v2()):
/// a scalar function if `x_final` is null, else an aggregate whose step
/// is `x_func` (a window aggregate with `x_value` and `x_inverse` too).
/// `x_destroy` runs on `user_data` when the function is replaced or the
/// connection closes, or at once if registration fails.
pub fn createFunction(
    h: *Handle,
    name: []const u8,
    n_arg: i32,
    flags: FunctionFlags,
    user_data: ?*anyopaque,
    x_func: StepFn,
    x_final: ?FinalFn,
    x_value: ?FinalFn,
    x_inverse: ?StepFn,
    x_destroy: ?DestructorFn,
) Error!void {
    var fn_flags: callback.FUNC = .{};
    if (flags.deterministic) fn_flags.set(callback.FNFLAG.DETERMINISTIC);
    if (flags.direct_only) fn_flags.set(callback.FNFLAG.DIRECTONLY);
    if (flags.innocuous) fn_flags.set(callback.FNFLAG.INNOCUOUS);
    return int.check(callback.createFunctionV2(h, name, n_arg, vi.ENC.UTF8 | fn_flags.int(), user_data, x_func, x_final, x_value, x_inverse, x_destroy));
}

pub fn resultNull(ctx: *Context) void {
    api.resultNull(ctx);
}

pub fn resultInt64(ctx: *Context, x: i64) void {
    api.resultInt64(ctx, x);
}

pub fn resultDouble(ctx: *Context, x: f64) void {
    api.resultDouble(ctx, x);
}

/// The text is copied.
pub fn resultText(ctx: *Context, x: []const u8) void {
    api.resultText(ctx, x, .transient);
}

/// The blob is copied.
pub fn resultBlob(ctx: *Context, x: []const u8) void {
    api.resultBlob(ctx, x, .transient);
}

pub fn resultZeroblob(ctx: *Context, n: u64) void {
    api.resultZeroblob(ctx, n);
}

/// Fail the function with `msg` (copied).
pub fn resultError(ctx: *Context, msg: []const u8) void {
    api.resultError(ctx, msg);
}

pub fn resultErrorNomem(ctx: *Context) void {
    api.resultErrorNomem(ctx);
}

pub fn resultErrorTooBig(ctx: *Context) void {
    api.resultErrorTooBig(ctx);
}

// ============================================================ collations

/// A collation (xCompare), with its `void*` context first.
pub const CollationFn = int.CollSeq.CmpFn;

/// sqlite3_create_collation(). The name is copied.
pub fn createCollation(h: *Handle, name: []const u8, user: ?*anyopaque, cmp: CollationFn) Error!void {
    return int.check(main_mod.apiExit(h, coll.createCollation(h, name, user, cmp)));
}

// ======================================================== virtual tables

/// sqlite3_module. Make the constructors with Module.constructor(f) and
/// register the module with Module.auxFor(f, aux).
pub const Module = vtab.Module;
pub const Vtab = vtab.Vtab;
pub const VtabCursor = vtab.VtabCursor;
pub const IndexInfo = vtab.IndexInfo;
pub const index_constraint_eq = vtab.INDEX_CONSTRAINT.EQ;

/// sqlite3_create_module_v2(). `x_destroy` runs on `aux` at once if
/// registration fails.
pub fn createModule(h: *Handle, name: []const u8, module: *const Module, aux: ?*anyopaque, x_destroy: ?DestructorFn) Error!void {
    return int.check(vtab.createModuleV2(h, name, module, aux, x_destroy));
}

/// sqlite3_declare_vtab().
pub fn declareVtab(h: *Handle, create_table: [:0]const u8) Error!void {
    return int.check(vtab.declareVtab(h, create_table));
}

/// Report `msg` as the error of a virtual table method.
pub fn setVtabError(h: *Handle, t: *Vtab, msg: []const u8) void {
    vtab.setErrMsg(h, t, "{s}", .{msg});
}

/// The connection's allocator, which the core uses to free strings that
/// modules hand it.
pub fn connAllocator(h: *Handle) std.mem.Allocator {
    return h.gpa;
}

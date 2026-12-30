//! SQL dialects: which language a connection speaks, and the seams where
//! a dialect changes what the engine does.
//!
//! A dialect is two things (see docs/architecture.md):
//!
//!  - a **frontend** (Frontend): a lexer/parser that reads the text of a
//!    statement and lowers it into the common IR, SQLite's parse tree,
//!    by calling the builders of src/ir/ir.zig: SQLite's own frontend
//!    (sqlite/frontend.zig, the reference user of that interface)
//!    directly, the others through the syntax tree IR of src/ir/tree.zig
//!    and its one lowering (src/ir/lower.zig) and renderer for the schema
//!    (src/ir/render.zig);
//!  - **semantic hooks** (Hooks): engine-side behaviour that the IR alone
//!    does not carry: extra built-in functions, extra collations and the
//!    default collation. The SQLite dialect has none, so a connection in
//!    the SQLite dialect behaves (and compiles) exactly as before.
//!
//! Every dialect but SQLite's can be left out of the build (`zig build
//! -Ddialects=postgres,oracle`, default all): its name stays known, but
//! choosing it fails (built()) and its frontend (disabled.zig) fails
//! every statement. Its engine functions go with it, so a schema that a
//! dialect wrote with them (MariaDB's column conversions, for one) needs
//! that dialect built in, as it needs xqlite rather than sqlite3.
//!
//! The dialect is chosen per connection (ConnState, Sqlite3.xq): with
//! OpenOptions.dialect of the Zig API, main.setDialect(), PRAGMA
//! xq_dialect or the shell's .dialect. A statement remembers the dialect
//! it was compiled in (Vdbe.xq_lang) and is recompiled in it after a
//! schema change. Text the engine itself parses (the schema, nested
//! statements of the code generator, ALTER TABLE rewrites, declared
//! virtual tables) is always SQLite text and always goes through the
//! SQLite frontend.

const std = @import("std");
const int = @import("../sql/sqlite_int.zig");
const ctype = @import("xqlite_base").ctype;
const config = @import("xqlite_config");

const Parse = int.Parse;
const Sqlite3 = int.Sqlite3;
const FuncDef = int.FuncDef;
const CollSeq = int.CollSeq;

/// The dialects. The values are stable (they are stored by nothing yet,
/// but keep them so).
pub const Dialect = enum(u8) {
    sqlite = 0,
    postgres = 1,
    mariadb = 2,
    /// Microsoft SQL Server (T-SQL).
    mssql = 3,
    /// Oracle Database.
    oracle = 4,

    /// The name used by PRAGMA xq_dialect, .dialect and the catalog.
    pub fn name(d: Dialect) [:0]const u8 {
        return @tagName(d);
    }

    /// Whether the dialect is in this build (-Ddialects).
    pub fn built(d: Dialect) bool {
        return switch (d) {
            .sqlite => true,
            inline else => |x| @field(config, "dialect_" ++ @tagName(x)),
        };
    }

    /// Whether `fname` is a function of the dialect's own table (the
    /// parser marks a call of it as the dialect's).
    pub fn hasFunction(d: Dialect, fname: []const u8) bool {
        return spec(d).function_map.get(fname) != null;
    }

    /// For tests: error.SkipZigTest unless every dialect of `ds` is
    /// built().
    pub fn requireBuilt(ds: []const Dialect) error{SkipZigTest}!void {
        for (ds) |d| if (!d.built()) return error.SkipZigTest;
    }

    /// The dialect called `z` (case-insensitive; "pg", "postgresql",
    /// "mysql", "sqlserver" and "tsql" are accepted as aliases), or null.
    /// It may not be built().
    pub fn fromName(z: []const u8) ?Dialect {
        for (std.enums.values(Dialect)) |d| {
            if (ctype.eqlNoCase(z, @tagName(d))) return d;
        }
        const aliases = [_]struct { []const u8, Dialect }{
            .{ "pg", .postgres },
            .{ "postgresql", .postgres },
            .{ "mysql", .mariadb },
            .{ "sqlserver", .mssql },
            .{ "tsql", .mssql },
        };
        for (aliases) |a| if (ctype.eqlNoCase(z, a[0])) return a[1];
        return null;
    }
};

/// A dialect frontend: compiles SQL text into the Parse by lowering it
/// into the IR (src/ir/ir.zig).
///
/// The contract of `run(p, sql)`, which runParser() calls (prepare's
/// sqlite3RunParser()) with p.rc OK, p.tail `sql` and db.parse `p`:
///  - compile the *first* statement of `sql` (the caller loops over the
///    rest), finishing it with ir.stmt.finishCoding() (the SQLite grammar
///    does so in its `cmdx ::= cmd` action), which leaves p.rc DONE;
///  - leave in p.tail the text after that statement (a suffix of `sql`);
///    a blank statement (only spaces/comments) codes nothing;
///  - report errors with ir.stmt.errorMsg()/syntaxError() (p.err_msg,
///    p.n_err, p.rc), and may fail with error.ParseFailed; error.OutOfMemory
///    only for allocations of the parse tree. runParser() does the rest
///    of what sqlite3RunParser() does (the message of an error without
///    one, the SQL length limit, freeing p.new_table);
///  - never persist dialect text: whatever ends up in sqlite_schema must
///    be SQLite text (sqlite3 reads it back), see ir.stmt.lowerSqliteText().
///
/// The SQLite frontend's run() is sqlite3RunParser() itself.
pub const Frontend = struct {
    run: *const fn (p: *Parse, sql: [:0]const u8) (int.Oom || int.ParseError)!void,
    /// It has a VACUUM and a REINDEX of its own (and passes on what of
    /// them is SQLite's).
    maintenance: bool = false,
};

/// The engine-side behaviour of a dialect. Every field defaults to what
/// SQLite does.
/// What arithmetic does where SQLite's yields NULL or a real: the error
/// the dialect raises instead (null keeps SQLite's result). The policy
/// of the dialect a statement was compiled in applies (Vdbe.xq_lang), so
/// a view or CHECK runs with the arithmetic of the statement using it.
pub const Arith = struct {
    /// Division and remainder by zero (SQLite: NULL).
    div_zero: ?Failure = null,
    /// An integer result outside 64 bits (SQLite: a real).
    int_overflow: ?Failure = null,
    /// An integer result outside the range of its type, for arithmetic
    /// whose type (Hooks.typing) is an integer narrower than 64 bits:
    /// int1 (tinyint), int2 (smallint), int4 (integer). Null: no check
    /// (the values compute in 64 bits, as MariaDB's INT arithmetic is a
    /// BIGINT). Code generation marks such an operation with the width
    /// (P5 of OP_Add ... OP_Remainder, arithWidth()), so that the check
    /// costs nothing elsewhere.
    int1: ?Range = null,
    int2: ?Range = null,
    int4: ?Range = null,

    /// The values of an integer type and the error outside them. With
    /// `value`, the message is followed by the result and a period (SQL
    /// Server's "..., value = 256."), when the result fits in 64 bits.
    pub const Range = struct { min: i64, max: i64, failure: Failure, value: bool = false };

    /// The Range of width `w` (P5 of an arithmetic opcode: 1 int1, 2
    /// int2, 3 int4), null for none.
    pub fn range(a: *const Arith, w: u16) ?Range {
        return switch (w) {
            1 => a.int1,
            2 => a.int2,
            3 => a.int4,
            else => null,
        };
    }

    /// The width (P5) of arithmetic of type `l` in a dialect of these
    /// rules, 0 for no check.
    pub fn width(a: *const Arith, l: @import("../sql/types.zig").Logical) u16 {
        const w: u16 = switch (l) {
            .int1 => 1,
            .int2 => 2,
            .int4 => 3,
            else => return 0,
        };
        return if (a.range(w) != null) w else 0;
    }
};

/// An error a dialect raises: its message and what it is.
pub const Failure = struct { msg: []const u8, state: int.ErrorState, names: int.ErrorNames = .{} };

/// What a failed constraint says (Hooks.constraint), decided when the
/// statement is compiled (src/dialect/constraint.zig): the message goes
/// into the program, so the success path costs nothing.
pub const Constraint = struct {
    pub const KeyColumn = struct { text: []const u8, type: ?@import("../sql/types.zig").Type };

    /// The error of `v` in the dialect's words, from `a` (the statement's
    /// memory); null keeps SQLite's ("UNIQUE constraint failed: t.a").
    /// The message may hold `value_mark` where the values of the key go
    /// when Violation.has_value.
    message: ?*const fn (a: std.mem.Allocator, v: Violation) error{OutOfMemory}!Failure = null,
    /// A foreign key failure whose constraint is unknown: one found at
    /// COMMIT (a deferred constraint), or by DROP TABLE.
    foreign_key: ?Failure = null,
    /// Between the values of a key put at `value_mark`.
    value_separator: []const u8 = ", ",
    /// The columns of an index as a message shows them, with the types of
    /// their values; null: the message shows no values. A null hook: an
    /// index on expressions shows none.
    key_columns: ?*const fn (p: *Parse, idx: *int.Index) error{OutOfMemory}!?[]const KeyColumn = null,
    /// The names of the CHECKs of a table, in the order of its list, those
    /// without one named by the dialect; null: a CHECK without a name is
    /// Violation.name null.
    check_names: ?*const fn (a: std.mem.Allocator, t: *const int.Table) error{OutOfMemory}![]const []const u8 = null,
    /// Write value `m` of a key or a row put at `value_mark`, of type `t`
    /// in the catalog (null: not known), as the dialect shows it, into
    /// `out` (`gpa` for memory while it does); false, writing nothing, if
    /// the dialect does not write it so: the field of the message that
    /// would show it (a DETAIL) is left out (constraint.render()). `row`:
    /// a value of the whole row (Violation.has_row). Null: SQLite's text
    /// of each value.
    value_text: ?*const fn (gpa: std.mem.Allocator, out: *std.Io.Writer, t: ?@import("../sql/types.zig").Type, m: *@import("../vdbe/vdbe_int.zig").Mem, row: bool) error{ OutOfMemory, WriteFailed }!bool = null,
};

/// Where the values of the duplicate key go in a message of
/// Constraint.message: the program writes them there when it fails.
pub const value_mark = '\x01';

/// A constraint that fails, as Constraint.message sees it. Names are as
/// SQLite holds them: a table of a named schema is "schema.table"
/// (catalog.schemas.split()).
pub const Violation = struct {
    kind: Kind,
    /// The statement that writes the row (CREATE UNIQUE INDEX: a unique
    /// index built on rows that are not unique).
    op: enum { insert, update, delete, create_index },
    /// The SQLite database of the table ("main", "temp", an attached one).
    database: []const u8,
    /// The table; the child table of a foreign key.
    table: []const u8,
    /// The columns of the constraint (of the child, for a foreign key).
    columns: []const []const u8 = &.{},
    /// The constraint's name when the user gave one (recorded in the
    /// catalog, catalog.Key.constraint), the index's of a unique index, a
    /// CHECK's; null: the dialect names it (a CHECK whose SQLite name is
    /// its text, `unnamedCheck`, is unnamed).
    name: ?[]const u8 = null,
    /// A foreign key: the parent table and its columns.
    parent: []const u8 = "",
    parent_columns: []const []const u8 = &.{},
    /// A foreign key: which of the table's, from 1 in the order of CREATE
    /// TABLE (MariaDB's t_ibfk_<n>).
    ordinal: u32 = 0,
    /// The columns of a duplicate key as its DETAIL shows them
    /// (Constraint.key_columns).
    shown_columns: ?[]const []const u8 = null,
    /// The message may put the key's values at value_mark (of the
    /// columns of a key; a foreign key's: the child's columns, or the
    /// parent's of `referenced`).
    /// Set by constraint.zig, from the values the program holds.
    has_value: bool = false,
    /// The message may put the values of the whole row (of NOT NULL and
    /// CHECK) at value_mark; set as has_value.
    has_row: bool = false,
    /// The statement makes the rows of the table anew (PostgreSQL's
    /// REFRESH MATERIALIZED VIEW: Parse.xq_rebuild), and so its indexes.
    rebuild: bool = false,

    pub const Kind = enum {
        not_null,
        /// A UNIQUE constraint.
        unique,
        primary_key,
        /// A unique index (CREATE UNIQUE INDEX).
        unique_index,
        check,
        /// A child row without its parent.
        foreign_key,
        /// A parent row that a child row still refers to (DELETE or
        /// UPDATE of the parent).
        referenced,
        /// A row a view WITH CHECK OPTION (`name`) does not show, written
        /// through it.
        view_check,
    };

    /// Whether the name of a CHECK is SQLite's for an unnamed one: its
    /// text, not an identifier.
    pub fn unnamedCheck(name: []const u8) bool {
        if (name.len == 0 or std.ascii.isDigit(name[0])) return true;
        for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c == '#' or c >= 0x80)) return true;
        return false;
    }

    /// The schema of an object of a named schema ("schema.name"), else
    /// null.
    pub fn schemaOf(name: []const u8) ?[]const u8 {
        return if (@import("../catalog/schema.zig").split(name)) |s| s.schema else null;
    }

    /// `name` without the schema schemaOf() finds.
    pub fn bare(name: []const u8) []const u8 {
        return if (@import("../catalog/schema.zig").split(name)) |s| s.name else name;
    }

    /// The columns joined by `sep`, each written `fmt` (`{s}`, `` `{s}` ``).
    pub fn joined(a: std.mem.Allocator, cols: []const []const u8, comptime fmt: []const u8, sep: []const u8) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        for (cols, 0..) |c, i| {
            if (i > 0) out.writer.writeAll(sep) catch return error.OutOfMemory;
            out.writer.print(fmt, .{c}) catch return error.OutOfMemory;
        }
        return out.written();
    }
};

pub const Hooks = struct {
    /// Arithmetic errors (Arith).
    arith: Arith = .{},
    /// The errors of failed constraints (Constraint).
    constraint: Constraint = .{},
    /// The dialect's databases enforce foreign keys: the connection turns
    /// PRAGMA foreign_keys on while it compiles in the dialect
    /// (applyForeignKeys()).
    foreign_keys: bool = false,
    /// A COMMIT that a deferred foreign key fails ends the transaction, by
    /// a rollback; SQLite leaves it open.
    commit_ends: bool = false,
    /// The foreign keys of a row are checked in the order they were made
    /// (PostgreSQL's triggers), so that the first one's error is reported;
    /// SQLite checks the last one first.
    foreign_keys_in_order: bool = false,
    /// CREATE TABLE ... AS SELECT counts the rows it inserts
    /// (Db.changes(): PostgreSQL's command tag `SELECT n`); SQLite's does
    /// not.
    count_create_as: bool = false,
    /// Built-in functions of the dialect (see func.zig for constructors):
    /// looked up after the application-defined functions and before
    /// SQLite's built-ins, so a dialect can add functions (PostgreSQL's
    /// version(), nextval()) and replace SQLite's (MariaDB's CONCAT(),
    /// which is NULL when an argument is). They are invisible to other
    /// dialects and to the SQL the engine runs itself
    /// (DBFLAG.PreferBuiltin).
    functions: []const FuncDef = &.{},
    /// Collations the dialect adds to BINARY, NOCASE and RTRIM (by name,
    /// case-insensitive; the connection's own come first). A schema that
    /// names one cannot be used by sqlite3, so frontends should prefer
    /// mapping dialect collations to the built-in ones.
    collations: []const CollSeq = &.{},
    /// Collations of a fixed order that a frontend puts on the terms of
    /// the schema's text (PostgreSQL's inet). Found in every dialect, as
    /// collation_families.
    shared_collations: []const CollSeq = &.{},
    /// Collations whose name says what they order by, after a prefix
    /// (PostgreSQL's enums: the labels). Found in every dialect: what the
    /// engine runs itself meets them in the schema.
    collation_families: []const CollationFamily = &.{},
    /// The collation of a value with none (C: db->pDfltColl): the name of
    /// a built-in, a dialect or a connection collation; null is BINARY.
    /// Indexes keep BINARY for columns without a COLLATE (so the file
    /// stays valid for sqlite3); the planner then does not use them for
    /// comparisons in this collation.
    default_collation: ?[:0]const u8 = null,
    /// The lowest level of notice (int.Notice) the client is sent, by the
    /// connection's settings (PostgreSQL's client_min_messages); null for
    /// every notice.
    notice_level: ?*const fn (db: *const Sqlite3) int.Notice.Level = null,
    /// The types the database defines (PostgreSQL's enums), for a protocol
    /// (userTypes()).
    user_types: ?*const fn (db: *Sqlite3, a: std.mem.Allocator) int.Error![]const UserType = null,
    /// The number of a table or view in the dialect's catalog
    /// (PostgreSQL's pg_class.oid), for a protocol (relationOid()).
    relation_oid: ?*const fn (db: *Sqlite3, database: []const u8, table: []const u8) int.Error!?u32 = null,
    /// Engine functions: functions a frontend lowers or renders a
    /// semantic node of the IR tree to (xq_like(), xq_pg_bool(),
    /// xq_coerce() ...). Unlike `functions` they are visible in every
    /// dialect, to the SQLite frontend and to the SQL the engine runs
    /// itself, because render.zig writes them into the schema, which any
    /// connection may read. Their names start with "xq_" (so that they
    /// shadow nothing) and are unique across dialects (checked at compile
    /// time). They are looked up after SQLite's built-ins; like those,
    /// they are usable from the schema with trusted_schema off unless
    /// `unsafe`, so they must be innocuous, and deterministic if they may
    /// appear in an index, a CHECK or a generated column.
    engine_functions: []const FuncDef = &.{},
    /// Engine table-valued functions (eponymous virtual tables) a
    /// frontend lowers to, as engine_functions: visible in every dialect,
    /// named "xq_..." and unique across dialects. Registered on a
    /// connection when a statement first names one
    /// (engineModuleRegister()).
    engine_modules: []const EngineModule = &.{},
    /// Like engine_modules, for names that are not fixed (T-SQL's OPENJSON
    /// encodes its WITH columns in the name): build.locateTable() calls it
    /// for an unknown table "xq_..." that no engine_modules entry names;
    /// it registers the module called `name` on `db` and returns it, null
    /// if `name` is not one of its.
    table_function: ?*const fn (db: *Sqlite3, name: []const u8) ?*int.Module = null,
    /// The type of column `i` of a module of table_function called
    /// `name` (registered on `db`) and its spelling in the dialect; null
    /// for none (resolve.zig's tableColumnType()).
    table_function_type: ?*const fn (db: *Sqlite3, name: []const u8, i: usize) ?struct { @import("../sql/types.zig").Type, []const u8 } = null,
    /// Run the steps `sql` of statement `v` (OP_SqlExec's 0x0008, which a
    /// frontend codes: PostgreSQL's MERGE and data-modifying WITH), in
    /// the dialect; an error's message (from db.gpa) in `err_msg`, its
    /// state in `state`.
    run_steps: ?*const fn (db: *Sqlite3, v: *@import("../vdbe/vdbe_int.zig").Vdbe, sql: [:0]const u8, err_msg: *?[:0]u8, state: *?int.ErrorState) i32 = null,
    /// The errors of the CHECK constraints the frontend names after its
    /// type checks (`value too long for type character varying(3)`): a
    /// failed CHECK whose name starts with `prefix` is that error
    /// (checkState()).
    check_errors: []const CheckError = &.{},
    /// The types the dialect gives literals, operators and functions
    /// (sql/typing.zig's Rules), applied after name resolution to the
    /// Exprs of the dialect's statements that the frontend did not type;
    /// null types only what the frontend and the catalog type. The
    /// declared types of result columns, display, the parameters' types;
    /// code generation reads only the width of integer arithmetic (Arith)
    /// and the store functions (Rules.store).
    typing: ?*const @import("../sql/typing.zig").Rules = null,
};

pub const CheckError = struct {
    prefix: []const u8,
    state: int.ErrorState,
};

pub const EngineModule = struct {
    name: [:0]const u8,
    module: *const @import("../sql/vtab.zig").Module,
    /// The type of each column in the dialect's spelling ("" for none):
    /// a reference to a column is of that type (resolve.zig's
    /// tableColumnType()), as a cast would make it, while staying a
    /// column, whose constraints reach xBestIndex (PostgreSQL's
    /// pg_attribute.attrelid). Without types, the declared type of the
    /// column as SQLite's.
    column_types: []const [:0]const u8 = &.{},
};

/// The type of column `i` of engine module `name` (EngineModule
/// .column_types) and the dialect it is spelled in; null if it has none.
pub fn engineColumnType(name: []const u8, i: usize) ?struct { Dialect, [:0]const u8 } {
    if (!hasEnginePrefix(name)) return null;
    inline for (comptime std.enums.values(Dialect)) |d| {
        for (module(d).hooks.engine_modules) |m| {
            if (!ctype.eqlNoCase(m.name, name)) continue;
            if (i >= m.column_types.len or m.column_types[i].len == 0) return null;
            return .{ d, m.column_types[i] };
        }
    }
    return null;
}

/// Register the engine module `name` (Hooks.engine_modules) on `db`, for
/// build.locateTable(); null if there is none of that name.
pub fn engineModuleRegister(db: *Sqlite3, name: []const u8) ?*int.Module {
    if (!hasEnginePrefix(name)) return null;
    inline for (comptime std.enums.values(Dialect)) |d| {
        for (module(d).hooks.engine_modules) |m| {
            if (ctype.eqlNoCase(m.name, name)) return @import("../sql/vtab.zig").createModuleInternal(db, m.name, m.module, null, null);
        }
    }
    return null;
}

/// The module of the engine table-valued function `name`
/// (Hooks.table_function of any dialect), registered on `db`; null if
/// there is none.
pub fn tableFunction(db: *Sqlite3, name: []const u8) ?*int.Module {
    inline for (comptime std.enums.values(Dialect)) |d| {
        if (comptime module(d).hooks.table_function) |f| {
            if (f(db, name)) |m| return m;
        }
    }
    return null;
}

/// The type of column `i` of the module `name` of a table_function of
/// any dialect (Hooks.table_function_type), and the dialect it is
/// spelled in; null if none.
pub fn tableFunctionType(db: *Sqlite3, name: []const u8, i: usize) ?struct { Dialect, @import("../sql/types.zig").Type, []const u8 } {
    if (!hasEnginePrefix(name)) return null;
    inline for (comptime std.enums.values(Dialect)) |d| {
        if (comptime module(d).hooks.table_function_type) |f| {
            if (f(db, name, i)) |t| return .{ d, t[0], t[1] };
        }
    }
    return null;
}

/// Run the steps `sql` of statement `v` in dialect `d` (Hooks.run_steps).
pub fn runSteps(d: Dialect, db: *Sqlite3, v: *@import("../vdbe/vdbe_int.zig").Vdbe, sql: [:0]const u8, err_msg: *?[:0]u8, state: *?int.ErrorState) i32 {
    inline for (comptime std.enums.values(Dialect)) |x| {
        if (comptime module(x).hooks.run_steps) |f| {
            if (x == d) return f(db, v, sql, err_msg, state);
        }
    }
    return int.RC.ERROR;
}

/// The number a dialect gives the error of an SQLSTATE.
pub const Number = struct { [5]u8, u32 };

/// Give the error of `p` its number in the dialect (from `numbers`, by
/// the SQLSTATE the engine set where it raised it), for a frontend's
/// translateError(). `number` overrides it when the dialect tells two
/// errors of one SQLSTATE apart. An error the dialect raised itself keeps
/// the number it gave it.
pub fn numberError(p: *int.Parse, numbers: []const Number, number: ?u32) void {
    const st = &(p.err_state orelse return);
    if (st.number != 0) return;
    if (number) |n| {
        st.number = n;
        return;
    }
    for (numbers) |e| if (std.mem.eql(u8, &e[0], &st.sqlstate)) {
        st.number = e[1];
        return;
    };
}

/// The ErrorState of the failure of the CHECK constraint `name`, if a
/// dialect named it after one of its errors (Hooks.check_errors). The
/// dialect that made the table need not be the connection's.
pub fn checkState(name: []const u8) ?int.ErrorState {
    inline for (comptime std.enums.values(Dialect)) |d| {
        for (module(d).hooks.check_errors) |c| {
            if (std.mem.startsWith(u8, name, c.prefix)) return c.state;
        }
    }
    return null;
}

/// Everything that makes a dialect.
pub const Spec = struct {
    frontend: *const Frontend,
    hooks: Hooks,
    /// Hooks.functions by name (functionSearch()).
    function_map: FunctionMap,
};

const specs = blk: {
    var s: [std.enums.values(Dialect).len]Spec = undefined;
    for (std.enums.values(Dialect)) |d| {
        const m = module(d);
        s[@backingInt(d)] = .{ .frontend = &m.frontend, .hooks = m.hooks, .function_map = functionMap(m.hooks.functions) };
    }
    break :blk s;
};

/// The error of choosing dialect `d` when it is not built().
pub const not_built_message = blk: {
    var m: [std.enums.values(Dialect).len][]const u8 = undefined;
    for (std.enums.values(Dialect)) |d| {
        m[@backingInt(d)] = "dialect not built in: " ++ @tagName(d);
    }
    break :blk m;
};

fn module(comptime d: Dialect) type {
    if (!d.built()) return @import("disabled.zig").Disabled(d);
    return switch (d) {
        .sqlite => @import("sqlite/frontend.zig"),
        .postgres => @import("postgres/frontend.zig"),
        .mariadb => @import("mariadb/frontend.zig"),
        .mssql => @import("mssql/frontend.zig"),
        .oracle => @import("oracle/frontend.zig"),
    };
}

/// MariaDB's lexer, for the MySQL server, which splits statements as
/// the parser does (src/server/mysql/Handler.zig); void when MariaDB is
/// not built.
pub const mariadb_lexer = if (Dialect.mariadb.built()) @import("mariadb/lexer.zig") else void;

/// The definition of dialect `d`.
pub fn spec(d: Dialect) *const Spec {
    return &specs[@backingInt(d)];
}

/// The language a statement is compiled in: a dialect (its hooks) and a
/// frontend, normally the dialect's own (main.setFrontend() changes it,
/// e.g. to run SQLite's grammar with another dialect's hooks).
pub const Lang = struct {
    dialect: Dialect = .sqlite,
    frontend: *const Frontend = spec(.sqlite).frontend,

    pub fn of(d: Dialect) Lang {
        return .{ .dialect = d, .frontend = spec(d).frontend };
    }

    /// The SQLite dialect with SQLite's grammar: what the engine uses for
    /// its own SQL.
    pub const sqlite: Lang = .{};
};

/// The per-connection state of the dialect layer (Sqlite3.xq).
pub const ConnState = struct {
    lang: Lang = .{},
    /// currval() of the sequences used by this connection (owned names,
    /// from the connection's allocator).
    currval: std.StringHashMapUnmanaged(i64) = .empty,
    /// The sequence nextval() last advanced (lastval()), an owned name.
    last_sequence: ?[]u8 = null,
    /// applyForeignKeys(): the dialect of the last application statement
    /// it saw, and whether it turned PRAGMA foreign_keys on.
    foreign_keys: struct { dialect: ?Dialect = null, ours: bool = false } = .{},
    /// Whether the open transaction wrote xq_catalog (catalog/meta.zig):
    /// rolling it back, or part of it, drops the catalog read into
    /// memory, as SQLite's DBFLAG_SchemaChange does the schema.
    catalog_written: bool = false,
    /// The objects the connection's last error that has any is about.
    error_names: int.ErrorNames.Store = .{},
    /// The program whose nested statements (OP_SqlExec's 0x0004) run now:
    /// their notices are its own (aux.addNotices()).
    notices_to: ?*@import("../vdbe/vdbe_int.zig").Vdbe = null,
    /// The open transaction ran a query, or any statement but those that
    /// begin, end and configure it (starting()): PostgreSQL's
    /// characteristics are fixed then, and the snapshot of an isolation
    /// level that keeps one (keepsSnapshot()).
    queried: bool = false,
    /// The open transaction is the wire server's implicit block, not the
    /// client's (Db.setImplicit()).
    implicit: bool = false,
    /// The outermost statement running under statement_timeout: when it
    /// began (or went on), and when it is to end (platform.monotonicUs();
    /// 0: no such statement); and the timeout that ended it
    /// (postgres/timeout.zig).
    entered: i64 = 0,
    deadline: i64 = 0,
    timed_out: @import("postgres/timeout.zig").TimedOut = .no,
    /// SAVEPOINT, RELEASE and ROLLBACK TO only in a transaction the client
    /// began, as in PostgreSQL (the wire server's connections); else
    /// SAVEPOINT may begin one, as in SQLite.
    strict_savepoints: bool = false,
    /// The types of expressions beyond the plain ones (Expr.xq_type,
    /// sql/typing.zig): kept as long as the connection, since Exprs of
    /// the schema may hold their ids.
    types: @import("../sql/typing.zig").Interner = .{},
    /// The statement whose steps run now (txn.zig's execDialect()): the
    /// parameters of a step are its (exec()).
    steps_of: ?*@import("../vdbe/vdbe_int.zig").Vdbe = null,
    /// The types a client declared of the parameters (by number - 1; 0:
    /// not declared) of the statement being prepared (engine.prepare()).
    declared: []const u16 = &.{},
    /// The MariaDB session: sql_mode, warnings, user variables.
    mariadb: @import("mariadb/state.zig").State = .{},
    /// The T-SQL session: variables, IDENTITY_INSERT, @@IDENTITY.
    mssql: @import("mssql/state.zig").State = .{},
    /// The PostgreSQL session: search_path and the other SET parameters.
    postgres: @import("postgres/state.zig").State = .{},
    /// The Oracle session: the current schema.
    oracle: @import("oracle/state.zig").State = .{},

    pub fn deinit(s: *ConnState, gpa: std.mem.Allocator) void {
        var it = s.currval.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        s.currval.deinit(gpa);
        if (s.last_sequence) |z| gpa.free(z);
        s.types.deinit(gpa);
        s.error_names.deinit(gpa);
        s.mariadb.deinit(gpa);
        s.mssql.deinit(gpa);
        s.postgres.deinit(gpa);
        s.oracle.deinit(gpa);
        s.* = .{};
    }
};

/// Make `lang` the connection's language and return the one it had, to
/// give back afterwards. Lang.sqlite is for SQL the engine generates and
/// runs itself (OP_SqlExec, the pragma virtual tables, sqlite_stat1, the
/// catalog):
///
///     const saved = dialect.swapLang(db, .sqlite);
///     defer _ = dialect.swapLang(db, saved);
pub fn swapLang(db: *Sqlite3, lang: Lang) Lang {
    const saved = db.xq.lang;
    db.xq.lang = lang;
    return saved;
}

/// The connection's transaction ended, committed or rolled back (the
/// core's end of a transaction in vdbeHalt(), main.rollbackAll()): the
/// session state that lasts as long as a transaction, PostgreSQL's
/// cursors without HOLD. Nothing for a connection that has none.
pub fn transactionEnded(db: *Sqlite3, committed: bool) void {
    db.xq.queried = false;
    db.xq.implicit = false;
    if (comptime Dialect.mariadb.built()) @import("mariadb/txn.zig").ended(db);
    if (comptime Dialect.postgres.built()) {
        @import("postgres/cursor.zig").ended(db, committed);
        @import("postgres/session.zig").transactionEnded(db, committed);
        @import("postgres/setconstraints.zig").transactionEnded(db);
        @import("postgres/peers.zig").transactionEnded(db, committed);
    }
}

/// The last statement running ended, `ok` or in error, outside a
/// transaction block (vdbeHalt(), once its transaction, if it had one,
/// has ended): PostgreSQL's advisory locks and notifications of a
/// statement that is a transaction of its own though SQLite began none.
pub fn statementEnded(db: *Sqlite3, ok: bool) void {
    if (comptime Dialect.postgres.built()) @import("postgres/peers.zig").statementEnded(db, ok);
}

/// The connection waits for a lock of a database's file, and tries it
/// again after a while, or gives up (the busy handler): the sessions of a
/// PostgreSQL server see a deadlock of that and an advisory lock.
pub fn fileWait(db: *Sqlite3, waits: bool) void {
    if (comptime Dialect.postgres.built()) if (db.xq.postgres.peers.peers) |p| p.vtable.fileWait(p.ctx, waits);
}

/// A RELEASE or ROLLBACK TO of a savepoint ran (OP_Savepoint): what
/// PostgreSQL's cursors declared after the savepoint do, and its SET
/// CONSTRAINTS and SET. `read_only`: int.Savepoint.xq_read_only.
pub fn savepointEnded(db: *Sqlite3, rolled_back: bool, read_only: bool) void {
    if (comptime Dialect.postgres.built()) {
        @import("postgres/txn.zig").savepointEnded(db, read_only);
        @import("postgres/session.zig").savepointEnded(db, rolled_back);
        @import("postgres/cursor.zig").savepointEnded(db, rolled_back);
        @import("postgres/setconstraints.zig").savepointEnded(db, rolled_back);
        @import("postgres/peers.zig").savepointEnded(db, rolled_back);
    }
}

/// A statement starts (vdbe/api.zig): false, its error set, if the
/// transaction does not let it (READ ONLY). The statements a
/// running one runs, and the engine's own, are no statements of the
/// client's.
pub fn starting(v: *@import("../vdbe/vdbe_int.zig").Vdbe) bool {
    const db = v.db;
    if (v.xq_lang.dialect == .sqlite or db.n_vdbe_exec != 0) return true;
    if (comptime Dialect.postgres.built()) {
        if (v.xq_lang.dialect == .postgres and !@import("postgres/txn.zig").starting(v)) return false;
    }
    if (comptime Dialect.mariadb.built()) {
        if (v.xq_lang.dialect == .mariadb and !@import("mariadb/txn.zig").starting(v)) return false;
    }
    switch (v.xq_command.verb) {
        .begin, .commit, .rollback, .savepoint, .release, .set, .reset, .show, .use, .lock, .fetch, .move, .close, .other => {},
        else => if (!db.auto_commit) {
            db.xq.queried = true;
        },
    }
    return true;
}

/// Whether the open transaction goes on reading the snapshot it has
/// (sql/txnwait.zig): by PostgreSQL's isolation level, else once it has
/// read.
pub fn keepsSnapshot(db: *const Sqlite3) bool {
    if (comptime Dialect.postgres.built()) if (db.xq.lang.dialect == .postgres) return @import("postgres/txn.zig").keepsSnapshot(db);
    return db.xq.queried;
}

/// Whether the transaction is READ ONLY: its statements take no lock to
/// write.
pub fn refusesWrites(db: *const Sqlite3) bool {
    if (comptime Dialect.postgres.built()) if (db.xq.lang.dialect == .postgres) return @import("postgres/txn.zig").current(db).read_only;
    return db.xq.lang.dialect == .mariadb and db.xq.mariadb.tx_read_only;
}

/// Whether nextval() or setval() of statement `v` may not advance a
/// sequence (READ ONLY).
pub fn refusesSequence(v: *const @import("../vdbe/vdbe_int.zig").Vdbe) bool {
    if (comptime Dialect.postgres.built()) if (v.xq_lang.dialect == .postgres) return @import("postgres/txn.zig").refusesSequence(v);
    return v.xq_lang.dialect == .mariadb and v.db.xq.mariadb.tx_read_only;
}

/// Whether foreign key `fk` counts its violations as deferred in the
/// statement `p` compiles (fkey.zig), when the dialect decides it:
/// PostgreSQL's SET CONSTRAINTS of the open transaction. Null: its own
/// DEFERRABLE INITIALLY clause decides (FKey.is_deferred), as always in
/// SQLite's dialect, whose programs do not change.
pub fn fkDeferred(p: *Parse, fk: *const int.FKey) ?bool {
    if (comptime Dialect.postgres.built()) {
        if (p.db.xq.lang.dialect == .postgres) return @import("postgres/setconstraints.zig").deferred(p, fk);
    }
    return null;
}

/// OP_FkCounter of a statement of dialect `d` counts a deferred violation
/// more, after `count` others, whose error is `z`
/// (constraint.encodeError(), the connection's gpa, now the callee's).
/// False if the dialect does not keep it.
pub fn fkDeferredError(d: Dialect, db: *Sqlite3, count: i64, z: [:0]u8) bool {
    if (comptime Dialect.postgres.built()) if (d == .postgres) {
        @import("postgres/setconstraints.zig").note(db, count, z);
        return true;
    };
    return false;
}

/// Whether the dialect keeps the error of one more deferred violation.
pub fn keepsFkError(d: Dialect, db: *const Sqlite3, count: i64) bool {
    if (comptime Dialect.postgres.built()) if (d == .postgres) return count == 0 or @import("postgres/setconstraints.zig").noting(db);
    return false;
}

/// The error of a COMMIT of dialect `d` whose deferred foreign keys fail
/// (constraint.encodeError(), the caller's), null: the statement's own,
/// and the transaction stays open, as SQLite's does. PostgreSQL's
/// transaction ends.
pub fn fkCommitError(d: Dialect, db: *Sqlite3) error{OutOfMemory}!?[:0]u8 {
    if (comptime Dialect.postgres.built()) if (d == .postgres) return try @import("postgres/setconstraints.zig").commitError(db);
    return null;
}

/// The hooks of the dialect the connection compiles in.
pub fn hooks(db: *const Sqlite3) *const Hooks {
    return &spec(db.xq.lang.dialect).hooks;
}

/// The lowest level of notice (int.Notice) the connection's client is
/// sent (Hooks.notice_level); `.debug` for all.
pub fn noticeLevel(db: *const Sqlite3) int.Notice.Level {
    const f = hooks(db).notice_level orelse return .debug;
    return f(db);
}

/// PRAGMA foreign_keys for the dialect the connection compiles in
/// (Hooks.foreign_keys): at the first statement the application prepares
/// in a dialect that enforces foreign keys, turn it on; at the first in
/// one that does not, turn it back off if this turned it on. A setting
/// the application made in between (PRAGMA foreign_keys, MariaDB's SET
/// foreign_key_checks) stays. Not for SQL the engine runs while compiling
/// or running a statement (in Lang.sqlite), and only outside a
/// transaction, where PRAGMA foreign_keys may change; otherwise at the
/// next statement.
fn applyForeignKeys(p: *Parse) void {
    const db = p.db;
    const st = &db.xq.foreign_keys;
    const d = db.xq.lang.dialect;
    if (st.dialect == d) return;
    if (db.init.busy or p.outer_parse != null or db.n_vdbe_active != 0 or !db.auto_commit) return;
    st.dialect = d;
    if (spec(d).hooks.foreign_keys) {
        if (db.flags.ForeignKeys) return;
        st.ours = true;
    } else {
        if (!st.ours) return;
        st.ours = false;
        if (!db.flags.ForeignKeys) return;
    }
    db.flags.ForeignKeys = !db.flags.ForeignKeys;
    @import("../vdbe/aux.zig").expirePreparedStatements(db, .now);
}

/// Compile the first statement of `sql` with the connection's frontend
/// (the dispatch prepare does in place of sqlite3RunParser()). Schema
/// text is always SQLite's: while the schema is read, the SQLite
/// frontend runs whatever the dialect. So do SQLite's own commands in
/// every dialect (isSqliteCommand()).
pub fn runParser(p: *Parse, sql: [:0]const u8) (int.Oom || int.ParseError)!void {
    const db = p.db;
    const sqlite_frontend = spec(.sqlite).frontend;
    applyForeignKeys(p);
    const f = if (db.init.busy) sqlite_frontend else db.xq.lang.frontend;
    if (f == sqlite_frontend or isSqliteCommand(sql, f.maintenance)) return sqlite_frontend.run(p, sql);

    // What sqlite3RunParser() does around its parser.
    if (db.n_vdbe_active == 0) db.is_interrupted.store(false, .monotonic);
    p.rc = int.RC.OK;
    p.tail = sql;
    const parent = db.parse;
    db.parse = p;
    defer db.parse = parent;
    var failed = false;
    // The dialects other than SQLite's work on UTF-8 databases only: their
    // functions and catalog read text as UTF-8. The encoding may become
    // known only as the statement reads the schema, so the test comes
    // before and after.
    if (db.enc == 1) {
        const held = holdSchema(db);
        defer releaseSchema(db, held);
        f.run(p, sql) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.ParseFailed => failed = true,
        };
    }
    if (!failed and db.enc != 1) {
        utf16Unsupported(p);
        failed = true;
    }
    if (!failed and sql.len - p.tail.len > @as(usize, @intCast(db.limit(.sql_length)))) {
        p.rc = int.RC.TOOBIG;
        p.n_err += 1;
    }
    if (failed or p.n_err > 0 or p.err_msg != null or (p.rc != int.RC.OK and p.rc != int.RC.DONE)) {
        if (p.rc == int.RC.OK or p.rc == int.RC.DONE) p.rc = int.RC.ERROR;
        // A query of the catalog interrupted: the statement is.
        if (p.rc == int.RC.ERROR and db.is_interrupted.load(.monotonic)) {
            p.rc = int.RC.INTERRUPT;
            p.err_msg = null;
            p.err_state = null;
            db.err_byte_offset = -1;
        }
        if (p.err_msg == null) p.err_msg = try p.arena.dupeSentinel(u8, @import("../sql/util.zig").errStr(p.rc), 0);
        failed = true;
    }
    if (p.new_table) |t| if (!p.inSpecialParse()) {
        @import("../sql/build.zig").deleteTable(db, t);
        p.new_table = null;
    };
    if (failed) return error.ParseFailed;
}

/// The databases holdSchema() began to read (a bit each).
const Held = std.StaticBitSet(@import("../sql/sqlite_int.zig").MAX_DB);

/// Begin to read each database that is not being read, for as long as a
/// statement of a dialect is compiled: its frontend queries the catalog
/// while it holds objects of the schema, which another connection's
/// change would free (the schema is read again at the next query). What
/// changed before goes now.
fn holdSchema(db: *Sqlite3) Held {
    const build = @import("../sql/build.zig");
    var held: Held = .empty;
    for (db.dbs.items, 0..) |d, i| {
        const bt = d.bt orelse continue;
        if (bt.txnState() != .none) continue;
        bt.beginTrans(.read, 0) catch continue;
        held.set(i);
        const cookie: i32 = @bitCast(bt.getMeta(.schema_version));
        if (d.schema.schema_flags.SchemaLoaded and cookie != d.schema.schema_cookie) build.resetOneSchema(db, i);
    }
    // (The end of a query ends the read transaction, but for that of
    // another reader.)
    db.n_vdbe_read += 1;
    return held;
}

fn releaseSchema(db: *Sqlite3, held: Held) void {
    db.n_vdbe_read -= 1;
    // The statement running reads on.
    if (db.n_vdbe_active > 0) return;
    for (db.dbs.items, 0..) |d, i| if (i < Held.bit_length and held.isSet(i)) {
        const bt = d.bt orelse continue;
        if (bt.txnState() == .read) bt.commit() catch {};
    };
}

/// The error of a dialect other than SQLite's on a UTF-16 database.
fn utf16Unsupported(p: *Parse) void {
    @import("../sql/util.zig").errorMsg(p, "the {s} dialect does not support UTF-16 databases", .{@tagName(p.db.xq.lang.dialect)});
}

/// Whether the first statement of `sql` is one of SQLite's commands that
/// every dialect passes to SQLite's grammar as written (xqlite extensions
/// of the dialects): PRAGMA, so that `PRAGMA xq_dialect = 'sqlite'`
/// switches back, ATTACH, DETACH, and VACUUM and REINDEX unless they are
/// the dialect's (`maintenance`). Spaces, comments and semicolons before
/// it are SQLite's.
fn isSqliteCommand(sql: [:0]const u8, maintenance: bool) bool {
    const getToken = @import("sqlite/lexer.zig").getToken;
    const TK = int.TK;
    var pos: usize = 0;
    while (sql[pos] != 0) {
        const t = getToken(sql, pos);
        switch (t.tk) {
            TK.SPACE, TK.COMMENT, TK.SEMI => pos += t.len,
            TK.PRAGMA, TK.ATTACH, TK.DETACH => return true,
            TK.VACUUM, TK.REINDEX => return !maintenance,
            else => return false,
        }
    }
    return false;
}

// ================================================================ SQL text

/// `z` between `q` quotes, with the quotes in it doubled, for the SQL
/// text a frontend generates (`{f}`): Quoted('\'') is a string literal,
/// Quoted('"') an SQLite or PostgreSQL identifier, Quoted('`') a MariaDB
/// one.
pub fn Quoted(comptime q: u8) type {
    return struct {
        z: []const u8,

        pub fn format(x: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeByte(q);
            var rest = x.z;
            while (std.mem.indexOfScalar(u8, rest, q)) |i| {
                try w.writeAll(rest[0 .. i + 1]);
                try w.writeByte(q);
                rest = rest[i + 1 ..];
            }
            try w.writeAll(rest);
            try w.writeByte(q);
        }
    };
}

// ============================================================== functions

/// The functions of the connection's dialect named `name`, all of them
/// (in table order), for callback.findFunction(): none in the SQLite
/// dialect and while the engine runs its own SQL (PreferBuiltin).
pub fn functionSearch(db: *const Sqlite3, name: []const u8) []const FuncDef {
    if (db.xq.lang.dialect == .sqlite or db.m_db_flags.PreferBuiltin) return &.{};
    return spec(db.xq.lang.dialect).function_map.get(name) orelse &.{};
}

const FunctionMap = std.StaticStringMapWithEql([]const FuncDef, ctype.eqlNoCase);

/// The engine functions of every dialect (Hooks.engine_functions) named
/// `name`, for callback.findFunction(): visible whatever the connection's
/// dialect.
pub fn engineFunctionSearch(name: []const u8) []const FuncDef {
    if (!hasEnginePrefix(name)) return &.{};
    return engine_function_map.get(name) orelse &.{};
}

fn hasEnginePrefix(name: []const u8) bool {
    return name.len > 3 and ctype.eqlNoCase(name[0..3], "xq_");
}

/// The engine functions of no dialect, outside the dialect directories
/// so that a build with any set of dialects has them.
pub const common_engine_functions = [_][]const FuncDef{
    &@import("like.zig").engine_functions,
    &@import("abi.zig").engine_functions,
    &@import("decimal_sql.zig").engine_functions,
    &@import("variance.zig").engine_functions,
    &@import("stats.zig").engine_functions,
    &@import("lateral.zig").engine_functions,
};

const engine_function_map = blk: {
    @setEvalBranchQuota(500_000);
    var all: []const FuncDef = &.{};
    const tables = blk2: {
        var t: []const []const FuncDef = &common_engine_functions;
        for (std.enums.values(Dialect)) |d| t = t ++ &[_][]const FuncDef{module(d).hooks.engine_functions};
        break :blk2 t;
    };
    for (tables) |defs| {
        for (defs, 0..) |f, i| {
            if (!std.mem.startsWith(u8, f.name, "xq_")) @compileError("engine function " ++ f.name ++ ": the name must start with xq_");
            // The overloads of a name are next to each other, in one table.
            if (i > 0 and ctype.eqlNoCase(defs[i - 1].name, f.name)) continue;
            for (all) |g| if (ctype.eqlNoCase(g.name, f.name)) @compileError("engine function " ++ f.name ++ " is defined twice");
        }
        all = all ++ defs;
    }
    break :blk functionMap(all);
};

/// The function a name qualified with a dialect means:
/// xq_<dialect>_<name> is <name> of that dialect's Hooks.functions, in
/// every dialect. render.zig writes a call of a dialect's function so,
/// as the schema may be read by a connection in another dialect.
pub fn qualifiedFunctionSearch(name: []const u8) []const FuncDef {
    if (!hasEnginePrefix(name)) return &.{};
    const rest = name[3..];
    for (std.enums.values(Dialect)) |d| {
        const n = d.name();
        if (rest.len > n.len + 1 and ctype.eqlNoCase(rest[0..n.len], n) and rest[n.len] == '_') {
            return spec(d).function_map.get(rest[n.len + 1 ..]) orelse &.{};
        }
    }
    return &.{};
}

/// xq_<dialect>_<name>: how render.zig calls function `name` of dialect
/// `d` (qualifiedFunctionSearch()), in `arena`.
pub fn qualifiedFunctionName(arena: std.mem.Allocator, d: Dialect, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "xq_{s}_{s}", .{ d.name(), name });
}

/// The overloads of each name of `defs`, which are next to each other
/// (func.checkTable()).
fn functionMap(comptime defs: []const FuncDef) FunctionMap {
    @setEvalBranchQuota(200_000);
    var kvs: [defs.len]struct { []const u8, []const FuncDef } = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < defs.len) {
        var j = i + 1;
        while (j < defs.len and ctype.eqlNoCase(defs[j].name, defs[i].name)) j += 1;
        kvs[n] = .{ defs[i].name, defs[i..j] };
        n += 1;
        i = j;
    }
    return .initComptime(kvs[0..n]);
}

// ============================================================= collations

/// The dialect collation `name`, or null.
pub fn findCollation(db: *const Sqlite3, name: []const u8) ?*const CollSeq {
    inline for (comptime std.enums.values(Dialect)) |d| {
        for (spec(d).hooks.shared_collations) |*c| if (ctype.eqlNoCase(c.name, name)) return c;
    }
    if (db.xq.lang.dialect == .sqlite) return null;
    for (hooks(db).collations) |*c| {
        if (ctype.eqlNoCase(c.name, name)) return c;
    }
    return null;
}

/// A type a database defines (PostgreSQL's CREATE TYPE ... AS ENUM).
pub const UserType = struct {
    /// As a column is declared of it; an array of it is `name[]`.
    name: []const u8,
    /// As messages write it (PostgreSQL's format_type()).
    shown: []const u8,
    /// The numbers of the type and of its array (pg_type.oid).
    oid: u32,
    array: u32,
    /// An enum's, in order.
    labels: []const []const u8,
};

/// The types the database of the connection defines (Hooks.user_types).
pub fn userTypes(db: *Sqlite3, a: std.mem.Allocator) int.Error![]const UserType {
    const f = hooks(db).user_types orelse return &.{};
    return f(db, a);
}

/// The number of `table` of `database` (Hooks.relation_oid).
pub fn relationOid(db: *Sqlite3, database: []const u8, table: []const u8) int.Error!?u32 {
    const f = hooks(db).relation_oid orelse return null;
    return f(db, database, table);
}

/// A family of collations (Hooks.collation_families): those whose name
/// starts with `prefix` (any case). The context of `cmp` is the name of
/// the collation, NUL-terminated.
pub const CollationFamily = struct {
    prefix: []const u8,
    cmp: CollSeq.CmpFn,
};

/// The families of every dialect built in.
pub const collation_families: []const CollationFamily = blk: {
    var all: []const CollationFamily = &.{};
    for (std.enums.values(Dialect)) |d| all = all ++ spec(d).hooks.collation_families;
    break :blk all;
};

/// The family of the collation called `name`, if it is of one.
pub fn collationFamily(name: []const u8) ?*const CollationFamily {
    for (collation_families) |*f| if (std.ascii.startsWithIgnoreCase(name, f.prefix)) return f;
    return null;
}

/// The name of the default collation of the connection's dialect, null
/// for BINARY.
pub fn defaultCollationName(db: *const Sqlite3) ?[:0]const u8 {
    if (db.xq.lang.dialect == .sqlite) return null;
    return hooks(db).default_collation;
}

test {
    _ = @import("func.zig");
    _ = @import("sqlite/lexer.zig");
    _ = @import("template.zig");
    _ = @import("shared_funcs.zig");
    _ = @import("like.zig");
    _ = @import("decimal_sql.zig");
    _ = @import("stats.zig");
    _ = @import("lateral.zig");
    _ = @import("libm.zig");
    _ = @import("abi.zig");
    _ = @import("test.zig");
    _ = @import("constraint.zig");
}

test "Dialect names" {
    for (std.enums.values(Dialect)) |d| {
        try std.testing.expectEqual(d, Dialect.fromName(d.name()).?);
    }
    try std.testing.expectEqual(Dialect.postgres, Dialect.fromName("PG").?);
    try std.testing.expectEqual(Dialect.mariadb, Dialect.fromName("MySQL").?);
    try std.testing.expectEqual(Dialect.mssql, Dialect.fromName("SQLServer").?);
    try std.testing.expect(Dialect.fromName("db2") == null);
}

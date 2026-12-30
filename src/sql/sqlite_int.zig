//! Core types of the SQL layer (the parts of sqliteInt.h the parser and
//! code generator share): parse trees, schema objects and the Parse
//! context.
//!
//! Memory: parse-tree nodes (Expr, ExprList, Select, ...) live in the
//! statement's arena (`Parse.arena`) and are freed with it, so the many
//! sqlite3XxxDelete() calls of the C code have no counterpart. Schema
//! objects (Table, Index, ...) outlive the statement and use the
//! connection's allocator; parse trees they keep are copied into it.

const std = @import("std");
const flags = @import("xqlite_base").flags;
const thunk = @import("xqlite_base").thunk;

pub const TK = @import("tk.zig").TK;
const Reg = @import("../vdbe/operand.zig").Reg;
const Cursor = @import("../vdbe/operand.zig").Cursor;
const Addr = @import("../vdbe/operand.zig").Addr;
pub const Allocator = std.mem.Allocator;
pub const Pgno = u32;

/// Out of memory: the only failure of parse-tree constructors.
pub const Oom = error{OutOfMemory};

/// The failure of a step of compiling a statement, where C returns a
/// nonzero error count or SQLITE_ERROR: the error is already in the Parse
/// (Parse.n_err, Parse.err_msg and Parse.rc, as sqlite3ErrorMsg() and
/// sqlite3OomFault() leave them; nothing if db.suppress_err is set), and
/// the caller stops. Running out of memory is reported this way too, once
/// the Parse knows (build.oomFault()).
pub const ParseError = error{ParseFailed};

/// LogEst: 10*log2(X), so 10 means 2 and 33 means 10.
pub const LogEst = i16;

/// Bitmask of columns or tables (bit 63 also means "column 63 or later").
pub const Bitmask = u64;
pub const bms = 64;

/// ynVar: variable numbers (?NNN).
pub const YnVar = i16;

/// Whether a statement is listed instead of run (Parse.explain,
/// Vdbe.explain): C's 0, 1 for EXPLAIN and 2 for EXPLAIN QUERY PLAN,
/// which sqlite3_stmt_isexplain() returns.
pub const Explain = enum(u2) {
    none = 0,
    explain = 1,
    query_plan = 2,

    /// Where the names of the result columns of the listing start in
    /// explain_column_names (C: azExplainColNames8, 8 * (explain - 1)).
    pub fn firstColumn(x: Explain) usize {
        return switch (x) {
            .none, .explain => 0,
            .query_plan => 8,
        };
    }

    /// The names of the result columns of the listing (12 - 4 * explain
    /// of them); none when the statement runs.
    pub fn columnNames(x: Explain) []const [:0]const u8 {
        const n: usize = switch (x) {
            .none => 0,
            .explain => 8,
            .query_plan => 4,
        };
        return explain_column_names[x.firstColumn()..][0..n];
    }
};

/// The result columns of EXPLAIN, then of EXPLAIN QUERY PLAN.
pub const explain_column_names = [_][:0]const u8{
    "addr", "opcode", "p1",      "p2",     "p3", "p4", "p5", "comment",
    "id",   "parent", "notused", "detail",
};

/// SQLITE_PREPARE_* flags, as a statement keeps them (Parse.prep_flags,
/// Vdbe.prep_flags).
pub const PrepFlags = packed struct(u8) {
    /// SQLITE_PREPARE_PERSISTENT: the statement is kept a long time.
    persistent: bool = false,
    /// SQLITE_PREPARE_NORMALIZE (a no-op).
    normalize: bool = false,
    /// SQLITE_PREPARE_NO_VTAB: virtual tables are an error.
    no_vtab: bool = false,
    _3: u1 = 0,
    /// SQLITE_PREPARE_DONT_LOG: syntax errors are not logged.
    dont_log: bool = false,
    /// SQLITE_PREPARE_FROM_DDL: the SQL comes from the schema.
    from_ddl: bool = false,
    _6: u1 = 0,
    /// PREPARE_SAVESQL: the statement keeps its SQL and is compiled
    /// again on a schema change (all but the legacy sqlite3_prepare()).
    save_sql: bool = false,

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const with = ops.with;

    /// The flags sqlite3_prepare_v3() takes from its argument
    /// (SQLITE_PREPARE_MASK): all but save_sql, and the bit C reserves.
    const c_mask: PrepFlags = .{ .persistent = true, .normalize = true, .no_vtab = true, ._3 = 1, .dont_log = true, .from_ddl = true };

    /// The flags of sqlite3_prepare_v3()'s argument that it takes.
    pub fn fromC(bits: c_uint) PrepFlags {
        return ops.only(ops.fromInt(@truncate(bits)), c_mask);
    }

    comptime {
        flags.checkBits(PrepFlags, .{ .persistent = 0x01, .normalize = 0x02, .no_vtab = 0x04, .dont_log = 0x10, .from_ddl = 0x20, .save_sql = 0x80 });
        std.debug.assert(c_mask.int() == 0x3f);
    }
};

// ================================================================= tokens

/// A slice of the SQL text (Token). `z` is null for an empty, absent
/// token, as some grammar rules produce.
pub const Token = extern struct {
    z: ?[*]const u8 = null,
    n: u32 = 0,

    pub fn init(s: []const u8) Token {
        return .{ .z = s.ptr, .n = @intCast(s.len) };
    }

    pub fn slice(t: Token) []const u8 {
        return if (t.z) |z| z[0..t.n] else "";
    }
};

// ============================================================ expressions

/// Column affinities (SQLITE_AFF_*).
pub const Aff = struct {
    pub const none: u8 = 0x40;
    pub const blob: u8 = 0x41;
    pub const text: u8 = 0x42;
    pub const numeric: u8 = 0x43;
    pub const integer: u8 = 0x44;
    pub const real: u8 = 0x45;
    /// Affinity of a flexible-typed column of a STRICT table.
    pub const flexnum: u8 = 0x46;
    pub const @"defer": u8 = 0x58;
    pub const mask: u8 = 0x47;
};

/// Expr.flags (EP_*).
pub const EP = packed struct(u32) {
    OuterON: bool = false,
    InnerON: bool = false,
    Distinct: bool = false,
    HasFunc: bool = false,
    Agg: bool = false,
    FixedCol: bool = false,
    VarSelect: bool = false,
    DblQuoted: bool = false,
    InfixFunc: bool = false,
    Collate: bool = false,
    Commuted: bool = false,
    IntValue: bool = false,
    xIsSelect: bool = false,
    Skip: bool = false,
    Reduced: bool = false,
    Win: bool = false,
    TokenOnly: bool = false,
    FullSize: bool = false,
    IfNullRow: bool = false,
    Unlikely: bool = false,
    ConstFunc: bool = false,
    CanBeNull: bool = false,
    Subquery: bool = false,
    Leaf: bool = false,
    WinFunc: bool = false,
    Subrtn: bool = false,
    Quoted: bool = false,
    Static: bool = false,
    IsTrue: bool = false,
    IsFalse: bool = false,
    FromDDL: bool = false,
    SubtArg: bool = false,

    /// Properties that propagate up to parent nodes.
    pub const Propagate: EP = .{ .HasFunc = true, .Collate = true, .Subquery = true };

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(EP, .{
            .OuterON = 0x00000001,
            .InnerON = 0x00000002,
            .Distinct = 0x00000004,
            .HasFunc = 0x00000008,
            .Agg = 0x00000010,
            .FixedCol = 0x00000020,
            .VarSelect = 0x00000040,
            .DblQuoted = 0x00000080,
            .InfixFunc = 0x00000100,
            .Collate = 0x00000200,
            .Commuted = 0x00000400,
            .IntValue = 0x00000800,
            .xIsSelect = 0x00001000,
            .Skip = 0x00002000,
            .Reduced = 0x00004000,
            .Win = 0x00008000,
            .TokenOnly = 0x00010000,
            .FullSize = 0x00020000,
            .IfNullRow = 0x00040000,
            .Unlikely = 0x00080000,
            .ConstFunc = 0x00100000,
            .CanBeNull = 0x00200000,
            .Subquery = 0x00400000,
            .Leaf = 0x00800000,
            .WinFunc = 0x01000000,
            .Subrtn = 0x02000000,
            .Quoted = 0x04000000,
            .Static = 0x08000000,
            .IsTrue = 0x10000000,
            .IsFalse = 0x20000000,
            .FromDDL = 0x40000000,
            .SubtArg = 0x80000000,
        });
    }
};

/// A node of an expression tree (Expr). Which union members are valid
/// depends on `op` and `flags`, as documented on the C struct.
pub const Expr = struct {
    op: u8,
    /// Affinity, or the RAISE type.
    aff_expr: u8 = 0,
    /// TK_REGISTER/TK_TRUTH: original op. TK_COLUMN: P5 of OP_Column.
    /// TK_AGG_FUNCTION: nesting depth. TK_FUNCTION: NC_SelfRef flag.
    op2: u8 = 0,
    /// xqlite: the type of the expression (sql/typing.zig), 0 if not
    /// known. Metadata: code generation does not read it.
    xq_type: u16 = 0,
    flags: EP = .{},
    /// Token value (dequoted, NUL-terminated), or with EP_IntValue a
    /// non-negative integer.
    u: union { token: ?[:0]u8, value: i32 } = .{ .token = null },
    left: ?*Expr = null,
    right: ?*Expr = null,
    /// Function arguments, CASE/IN/BETWEEN lists, or with EP_xIsSelect a
    /// subquery.
    x: union { list: ?*ExprList, select: ?*Select } = .{ .list = null },
    n_height: i32 = 0,
    /// TK_COLUMN: cursor. TK_REGISTER: register. TK_TRIGGER: 1 new, 0 old.
    /// EP_Unlikely: 134217728 times the likelihood. TK_IN: ephemeral table.
    /// TK_SELECT_COLUMN: columns on the LHS. TK_SELECT: first result reg.
    i_table: i32 = 0,
    /// TK_COLUMN: column (-1 rowid). TK_VARIABLE: variable number.
    i_column: YnVar = 0,
    i_agg: i16 = 0,
    /// The right table of an ON/USING term (EP_OuterON/EP_InnerON), else
    /// the token's offset in the statement. An extern union, as SQLite's
    /// (one int): code that clears an ON flag leaves the table number,
    /// which a reader of the offset then takes (recordErrorOffsetOfExpr()
    /// tests the flags, not which field was written last).
    w: extern union { join: i32, ofst: i32 } = .{ .ofst = 0 },
    agg_info: ?*AggInfo = null,
    y: union {
        tab: ?*Table,
        win: ?*Window,
        n_reg: i32,
        /// The subroutine of a subquery or of the right side of IN.
        sub: struct { addr: Addr, reg_return: Reg },
    } = .{ .tab = null },

    pub fn useUToken(e: *const Expr) bool {
        return !e.flags.IntValue;
    }

    pub fn useXList(e: *const Expr) bool {
        return !e.flags.xIsSelect;
    }

    pub fn useXSelect(e: *const Expr) bool {
        return e.flags.xIsSelect;
    }

    pub fn useYWin(e: *const Expr) bool {
        return e.flags.WinFunc;
    }

    pub fn useYTab(e: *const Expr) bool {
        return !e.flags.intersects(.{ .WinFunc = true, .Subrtn = true });
    }

    pub fn useWJoin(e: *const Expr) bool {
        return e.flags.intersects(.{ .InnerON = true, .OuterON = true });
    }

    /// The token text, or "" (u.zToken).
    pub fn token(e: *const Expr) [:0]const u8 {
        std.debug.assert(e.useUToken());
        return e.u.token orelse "";
    }

    pub fn alwaysTrue(e: *const Expr) bool {
        return e.flags.IsTrue and !e.flags.OuterON;
    }

    pub fn alwaysFalse(e: *const Expr) bool {
        return e.flags.IsFalse and !e.flags.OuterON;
    }

    /// IsWindowFunc(): a function with an OVER clause.
    pub fn isWindowFunc(e: *const Expr) bool {
        return e.flags.WinFunc and e.y.win.?.e_frm_type != TK.FILTER;
    }
};

/// ExprList.a[].fg.eEName values.
pub const EName = enum(u2) {
    /// The AS name of a result column, or COLUMN= of an UPDATE.
    name = 0,
    /// The original text of a result expression.
    span = 1,
    /// "DB.TABLE.NAME", to resolve names of subquery results.
    tab = 2,
    /// "DB.TABLE._rowid_", for "*" expansion of the rowid.
    rowid = 3,
};

/// Sort flags of ORDER BY terms (KEYINFO_ORDER_*).
pub const KeyInfoOrder = struct {
    pub const desc: u8 = 0x01;
    pub const bignull: u8 = 0x02;
};

/// SQLITE_SO_*: sort order as written; undefined means not given.
pub const SortOrder = struct {
    pub const asc: i32 = 0;
    pub const desc: i32 = 1;
    pub const undef: i32 = -1;
};

pub const ExprListItem = struct {
    expr: ?*Expr,
    /// Name; meaning depends on `fg.e_ename`.
    e_name: ?[:0]u8 = null,
    fg: packed struct {
        sort_flags: u8 = 0,
        e_ename: EName = .name,
        done: bool = false,
        reusable: bool = false,
        sorter_ref: bool = false,
        nulls: bool = false,
        used: bool = false,
        using_term: bool = false,
        no_expand: bool = false,
    } = .{},
    u: union {
        x: struct { order_by_col: u16 = 0, alias: u16 = 0 },
        const_expr_reg: Reg,
    } = .{ .x = .{} },
};

/// A list of expressions, optionally named (ExprList).
pub const ExprList = struct {
    items: std.ArrayList(ExprListItem) = .empty,

    pub fn len(l: *const ExprList) usize {
        return l.items.items.len;
    }

    pub fn at(l: *ExprList, i: usize) *ExprListItem {
        return &l.items.items[i];
    }

    pub fn slice(l: *ExprList) []ExprListItem {
        return l.items.items;
    }

    pub fn last(l: *ExprList) *ExprListItem {
        return &l.items.items[l.items.items.len - 1];
    }
};

/// A list of identifiers, as in "INSERT INTO t(a,b,c)" (IdList).
pub const IdList = struct {
    names: std.ArrayList([:0]u8) = .empty,

    pub fn len(l: *const IdList) usize {
        return l.names.items.len;
    }
};

/// The subquery of a FROM-clause term (Subquery).
pub const Subquery = struct {
    select: *Select,
    /// The start of the co-routine or of the subroutine that fills the
    /// table, once it is coded.
    addr_fill_sub: ?Addr = null,
    /// The return address of the co-routine or the subroutine.
    reg_return: Reg = .none,
    /// The result registers of a co-routine.
    reg_result: Reg = .none,
    /// xqlite: the end of the code of a co-routine (for a LATERAL
    /// subquery's: where whereEnd() copies the columns it reads of the
    /// co-routines before it).
    xq_end: ?Addr = null,
};

/// Join types (JT_*).
pub const JT = packed struct(u8) {
    INNER: bool = false,
    CROSS: bool = false,
    NATURAL: bool = false,
    LEFT: bool = false,
    RIGHT: bool = false,
    OUTER: bool = false,
    LTORJ: bool = false,
    ERROR: bool = false,

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(JT, .{
            .INNER = 0x01,
            .CROSS = 0x02,
            .NATURAL = 0x04,
            .LEFT = 0x08,
            .RIGHT = 0x10,
            .OUTER = 0x20,
            .LTORJ = 0x40,
            .ERROR = 0x80,
        });
    }
};

/// One term of a FROM clause (SrcItem).
pub const SrcItem = struct {
    name: ?[:0]u8 = null,
    alias: ?[:0]u8 = null,
    /// The table zName resolved to.
    s_tab: ?*Table = null,
    fg: packed struct {
        jointype: JT = .{},
        not_indexed: bool = false,
        is_indexed_by: bool = false,
        is_subquery: bool = false,
        is_tab_func: bool = false,
        is_correlated: bool = false,
        is_materialized: bool = false,
        via_coroutine: bool = false,
        is_recursive: bool = false,
        from_ddl: bool = false,
        is_cte: bool = false,
        not_cte: bool = false,
        is_using: bool = false,
        is_on: bool = false,
        is_synth_using: bool = false,
        is_nested_from: bool = false,
        rowid_used: bool = false,
        fixed_schema: bool = false,
        had_schema: bool = false,
        from_exists: bool = false,
        /// xqlite: a LATERAL subquery, which may name the terms before it
        /// (set by the IR's lowering only); with is_correlated it is a
        /// co-routine run for each row of those terms, after them. Of a
        /// table-valued function (PostgreSQL's, of a RIGHT or FULL JOIN):
        /// its arguments see only the terms before it.
        xq_lateral: bool = false,
        /// xqlite: a term a LATERAL subquery names: its columns are read
        /// in the code of that co-routine, outside the loop of the term,
        /// so it has no covering-index or automatic-index loop and, if a
        /// co-routine itself, its columns are copied there too.
        xq_lateral_ref: bool = false,
    } = .{},
    i_cursor: i32 = -1,
    col_used: Bitmask = 0,
    /// INDEXED BY name (fg.is_indexed_by), table-valued function arguments
    /// (fg.is_tab_func), or the row count of a VALUES clause.
    u1: union { indexed_by: ?[:0]u8, func_arg: ?*ExprList, n_row: u32 } = .{ .n_row = 0 },
    u2: union { ib_index: ?*Index, cte_use: ?*CteUse } = .{ .ib_index = null },
    /// The ON clause, or with fg.is_using the USING list.
    u3: union { on: ?*Expr, using: ?*IdList } = .{ .on = null },
    /// The database name, the schema (fg.fixed_schema), or the subquery
    /// (fg.is_subquery).
    u4: union { schema: ?*Schema, database: ?[:0]u8, subq: ?*Subquery } = .{ .database = null },
    /// xqlite: of a recursive reference (fg.is_recursive), the terms of
    /// the query of WITH that are not recursive (the last, whose `prior`s
    /// are the others): its columns are of their types.
    xq_anchor: ?*Select = null,
    /// xqlite: the offset of the name in the statement, 0 if not known
    /// (set by the IR's lowering): the offset of a table not found
    /// (sqlite3_error_offset()).
    xq_ofst: i32 = 0,

    pub fn subquery(it: *SrcItem) ?*Select {
        return if (it.fg.is_subquery) it.u4.subq.?.select else null;
    }
};

/// An ON or USING clause (OnOrUsing).
pub const OnOrUsing = extern struct {
    on: ?*Expr = null,
    using: ?*IdList = null,
};

/// The tables of a FROM clause, or the target of INSERT/UPDATE/DELETE
/// (SrcList).
pub const SrcList = struct {
    items: std.ArrayList(SrcItem) = .empty,

    pub fn len(l: *const SrcList) usize {
        return l.items.items.len;
    }

    pub fn at(l: *SrcList, i: usize) *SrcItem {
        return &l.items.items[i];
    }

    pub fn slice(l: *SrcList) []SrcItem {
        return l.items.items;
    }
};

/// Select.sel_flags (SF_*).
pub const SF = packed struct(u32) {
    Distinct: bool = false,
    All: bool = false,
    Resolved: bool = false,
    Aggregate: bool = false,
    HasAgg: bool = false,
    ClonedRhsIn: bool = false,
    Expanded: bool = false,
    HasTypeInfo: bool = false,
    Compound: bool = false,
    Values: bool = false,
    MultiValue: bool = false,
    NestedFrom: bool = false,
    MinMaxAgg: bool = false,
    Recursive: bool = false,
    FixedLimit: bool = false,
    _15: u1 = 0,
    Converted: bool = false,
    IncludeHidden: bool = false,
    ComplexResult: bool = false,
    WhereBegin: bool = false,
    WinRewrite: bool = false,
    View: bool = false,
    _22: u1 = 0,
    UFSrcCheck: bool = false,
    PushDown: bool = false,
    MultiPart: bool = false,
    CopyCte: bool = false,
    OrderByReqd: bool = false,
    UpdateFrom: bool = false,
    Correlated: bool = false,
    OnToWhere: bool = false,
    _31: u1 = 0,

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(SF, .{
            .Distinct = 0x00000001,
            .All = 0x00000002,
            .Resolved = 0x00000004,
            .Aggregate = 0x00000008,
            .HasAgg = 0x00000010,
            .ClonedRhsIn = 0x00000020,
            .Expanded = 0x00000040,
            .HasTypeInfo = 0x00000080,
            .Compound = 0x00000100,
            .Values = 0x00000200,
            .MultiValue = 0x00000400,
            .NestedFrom = 0x00000800,
            .MinMaxAgg = 0x00001000,
            .Recursive = 0x00002000,
            .FixedLimit = 0x00004000,
            .Converted = 0x00010000,
            .IncludeHidden = 0x00020000,
            .ComplexResult = 0x00040000,
            .WhereBegin = 0x00080000,
            .WinRewrite = 0x00100000,
            .View = 0x00200000,
            .UFSrcCheck = 0x00800000,
            .PushDown = 0x01000000,
            .MultiPart = 0x02000000,
            .CopyCte = 0x04000000,
            .OrderByReqd = 0x08000000,
            .UpdateFrom = 0x10000000,
            .Correlated = 0x20000000,
            .OnToWhere = 0x40000000,
        });
    }
};

/// One SELECT (Select). Compound selects link through `prior`.
pub const Select = struct {
    /// TK_SELECT, or TK_UNION, TK_ALL, TK_INTERSECT, TK_EXCEPT.
    op: u8 = TK.SELECT,
    n_select_row: LogEst = 0,
    sel_flags: SF = .{},
    /// The LIMIT counter, if the code for the limit has been made.
    i_limit: Reg = .none,
    /// The OFFSET counter (and the LIMIT+OFFSET one after it), if any.
    i_offset: Reg = .none,
    sel_id: u32 = 0,
    e_list: ?*ExprList = null,
    src: ?*SrcList = null,
    where: ?*Expr = null,
    group_by: ?*ExprList = null,
    having: ?*Expr = null,
    order_by: ?*ExprList = null,
    prior: ?*Select = null,
    next: ?*Select = null,
    limit: ?*Expr = null,
    with: ?*With = null,
    win: ?*Window = null,
    win_defn: ?*Window = null,
    /// xqlite: the last `xq_hidden` result columns are hidden columns of
    /// the table of this query as a FROM-clause subquery (not in its
    /// `*`); set by the IR's lowering only (tree.Core.hidden).
    xq_hidden: u16 = 0,
};

/// ON CONFLICT clause of an INSERT (Upsert).
pub const Upsert = struct {
    target: ?*ExprList = null,
    target_where: ?*Expr = null,
    set: ?*ExprList = null,
    where: ?*Expr = null,
    next: ?*Upsert = null,
    is_do_update: bool = false,
    is_dup: bool = false,
    // Set while generating code.
    idx: ?*Index = null,
    src: ?*SrcList = null,
    reg_data: Reg = .none,
    /// The cursors of the INSERT's table.
    cursors: @import("insert.zig").TableCursors = undefined,
};

/// Materialization hint of a CTE (M10d_*).
pub const M10d = enum(u8) { yes = 0, any = 1, no = 2 };

/// A common table expression (Cte).
pub const Cte = struct {
    name: ?[:0]u8 = null,
    cols: ?*ExprList = null,
    select: ?*Select = null,
    cte_err: ?[:0]const u8 = null,
    use: ?*CteUse = null,
    e_m10d: M10d = .any,
};

/// A WITH clause (With).
pub const With = struct {
    view: bool = false,
    outer: ?*With = null,
    ctes: std.ArrayList(Cte) = .empty,
};

/// Per-statement usage of a CTE (CteUse).
pub const CteUse = struct {
    n_use: i32 = 0,
    /// The subroutine that materializes the CTE, once it is coded: its
    /// start, its return-address register and the cursor of the table
    /// it fills, which later uses copy with OP_OpenDup.
    m9e: ?struct { addr: Addr, reg_rtn: Reg, cur: Cursor } = null,
    n_row_est: LogEst = 0,
    e_m10d: M10d = .any,
};

/// A window definition, or the FILTER of an aggregate (Window).
pub const Window = struct {
    name: ?[:0]u8 = null,
    base: ?[:0]u8 = null,
    partition: ?*ExprList = null,
    order_by: ?*ExprList = null,
    /// TK_RANGE, TK_GROUPS, TK_ROWS, TK_FILTER or 0.
    e_frm_type: u8 = 0,
    e_start: u8 = 0,
    e_end: u8 = 0,
    implicit_frame: bool = false,
    /// TK_NO, TK_CURRENT, TK_TIES, TK_GROUP or 0.
    e_exclude: u8 = 0,
    start: ?*Expr = null,
    end: ?*Expr = null,
    this: ?*?*Window = null,
    next_win: ?*Window = null,
    filter: ?*Expr = null,
    w_func: ?*const FuncDef = null,
    /// The ephemeral table buffering the rows (and the three cursors
    /// after it, opened on the same table).
    i_eph_csr: Cursor = .from(0),
    reg_accum: Reg = .none,
    reg_result: Reg = .none,
    /// The cursor of the in-line min() and max(), nth_value(),
    /// first_value(), lag() and lead(), or of the EXCLUDE frame scan.
    csr_app: ?Cursor = null,
    /// The registers of the in-line min(), max(), nth_value() and
    /// first_value(), if any.
    reg_app: Reg = .none,
    reg_part: Reg = .none,
    owner: ?*Expr = null,
    n_buffer_col: i32 = 0,
    /// The column of the first argument in the ephemeral table.
    i_arg_col: i32 = 0,
    reg_one: Reg = .none,
    /// The frame of an EXCLUDE clause, if there is one.
    reg_start_rowid: Reg = .none,
    reg_end_rowid: Reg = .none,
    expr_args: bool = false,
};

/// Conflict resolution (OE_*), numbered as in C. The codes travel as
/// integers through the parser's values (with two foreign key actions
/// packed in one), the P2 of OP_Halt, the P5 of OP_VUpdate and OP_Insert
/// and Expr.aff_expr of RAISE(); int() and fromInt() convert there.
pub const OE = enum(u8) {
    None = 0,
    Rollback = 1,
    Abort = 2,
    Fail = 3,
    Ignore = 4,
    Replace = 5,
    Update = 6,
    Restrict = 7,
    SetNull = 8,
    SetDflt = 9,
    Cascade = 10,
    Default = 11,

    /// The number of the code, as C stores it.
    pub inline fn int(oe: OE) u8 {
        return @backingInt(oe);
    }

    /// The code numbered `n`, which must be one.
    pub inline fn fromInt(n: anytype) OE {
        return @fromBackingInt(@intCast(n));
    }
};

/// One statement of a trigger body (TriggerStep).
pub const TriggerStep = struct {
    /// TK_DELETE, TK_UPDATE, TK_INSERT, TK_SELECT or TK_RETURNING.
    op: u8,
    orconf: OE = .None,
    trig: ?*Trigger = null,
    select: ?*Select = null,
    src: ?*SrcList = null,
    where: ?*Expr = null,
    expr_list: ?*ExprList = null,
    id_list: ?*IdList = null,
    upsert: ?*Upsert = null,
    span: ?[:0]u8 = null,
    next: ?*TriggerStep = null,
    /// Last element of the list; valid on the first element only.
    last: ?*TriggerStep = null,
};

/// When a trigger fires (TRIGGER_*).
pub const TRIGGER_BEFORE: u8 = 1;
pub const TRIGGER_AFTER: u8 = 2;

/// A trigger (Trigger).
pub const Trigger = struct {
    name: [:0]u8,
    /// The trigger implements a foreign key action (fkey.zig).
    is_fk_action: bool = false,
    table: [:0]u8,
    op: u8,
    tr_tm: u8,
    returning: bool = false,
    when: ?*Expr = null,
    columns: ?*IdList = null,
    schema: ?*Schema = null,
    tab_schema: ?*Schema = null,
    step_list: ?*TriggerStep = null,
    next: ?*Trigger = null,
    /// The memory of a schema trigger, which holds the trigger and its
    /// steps; null while it is being built.
    mem: ?*std.heap.ArenaAllocator = null,
};

/// A RETURNING clause (Returning): a transient TEMP trigger whose one step
/// stores each changed row's results in an ephemeral table, which the
/// statement returns at its end.
pub const Returning = struct {
    parse: *Parse,
    return_el: ?*ExprList,
    ret_trig: Trigger,
    ret_tstep: TriggerStep,
    /// The ephemeral table of results.
    i_ret_cur: Cursor = .from(0),
    /// Results per row once "*" is expanded.
    n_ret_col: i32 = 0,
    /// Registers holding a row of results.
    i_ret_reg: Reg = .none,
    /// The trigger's name: "sqlite_returning_%p".
    name_buf: [40]u8 = undefined,
    /// xqlite: WITH CHECK OPTION of the views the statement writes
    /// through (view_dml.zig), asked of each row written. With them alone
    /// there is no list (`return_el` null) and nothing is returned.
    xq_checks: []const ViewCheck = &.{},
};

/// xqlite: the WHERE of `view` as an expression over a row of the table
/// a statement writes, true of the rows the view shows.
pub const ViewCheck = struct { view: []const u8, expr: *Expr };

// ================================================================= schema

/// Column.col_flags (COLFLAG_*).
pub const COLFLAG = packed struct(u16) {
    PRIMKEY: bool = false,
    HIDDEN: bool = false,
    HASTYPE: bool = false,
    UNIQUE: bool = false,
    SORTERREF: bool = false,
    VIRTUAL: bool = false,
    STORED: bool = false,
    NOTAVAIL: bool = false,
    BUSY: bool = false,
    HASCOLL: bool = false,
    NOEXPAND: bool = false,
    _11: u5 = 0,

    /// Either kind of generated column.
    pub const GENERATED: COLFLAG = .{ .VIRTUAL = true, .STORED = true };

    /// Not set by an INSERT: hidden or generated.
    pub const NOINSERT: COLFLAG = .{ .HIDDEN = true, .VIRTUAL = true, .STORED = true };

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(COLFLAG, .{
            .PRIMKEY = 0x0001,
            .HIDDEN = 0x0002,
            .HASTYPE = 0x0004,
            .UNIQUE = 0x0008,
            .SORTERREF = 0x0010,
            .VIRTUAL = 0x0020,
            .STORED = 0x0040,
            .NOTAVAIL = 0x0080,
            .BUSY = 0x0100,
            .HASCOLL = 0x0200,
            .NOEXPAND = 0x0400,
        });
    }
};

/// Column.e_ctype: the standard types of STRICT tables (COLTYPE_*),
/// numbered as in C. CUSTOM (0) is any other declared type; the standard
/// ones follow from ANY in the order of sqlite3StdType[], so that C
/// indexes that array and its companions by eCType-1 (stdTypeIndex()) and
/// tests for a type stricter than ANY with eCType>COLTYPE_ANY.
pub const COLTYPE = enum(u4) {
    CUSTOM = 0,
    ANY = 1,
    BLOB = 2,
    INT = 3,
    INTEGER = 4,
    REAL = 5,
    TEXT = 6,

    /// The number of the type, as C stores it.
    pub inline fn int(t: COLTYPE) u4 {
        return @backingInt(t);
    }

    /// The position of a standard type in sqlite3StdType[] (C:
    /// `eCType-1`). Not for CUSTOM.
    pub inline fn stdTypeIndex(t: COLTYPE) usize {
        std.debug.assert(t != .CUSTOM);
        return t.int() - 1;
    }

    /// The standard type at sqlite3StdType[i] (C: `i+1`).
    pub inline fn fromStdTypeIndex(i: usize) COLTYPE {
        return @fromBackingInt(@intCast(i + 1));
    }
};

/// A table column (Column). As in C, the declared type and collation
/// follow the name in `cn_name`, each NUL-terminated, when COLFLAG_HASTYPE
/// and COLFLAG_HASCOLL are set.
pub const Column = struct {
    cn_name: [:0]u8,
    /// An OE_ code for NOT NULL.
    not_null: OE = .None,
    e_ctype: COLTYPE = .CUSTOM,
    affinity: u8 = Aff.blob,
    /// Estimated size; sizeof(INT) is 1.
    sz_est: u8 = 1,
    h_name: u8 = 0,
    /// 1-based index of the DEFAULT expression in Table.dflt_list; 0 none.
    i_dflt: u16 = 0,
    col_flags: COLFLAG = .{},

    pub fn name(c: *const Column) [:0]const u8 {
        return std.mem.sliceTo(c.cn_name, 0);
    }
};

/// Table.tab_flags (TF_*).
pub const TF = packed struct(u32) {
    Readonly: bool = false,
    HasHidden: bool = false,
    HasPrimaryKey: bool = false,
    Autoincrement: bool = false,
    HasStat1: bool = false,
    HasVirtual: bool = false,
    HasStored: bool = false,
    WithoutRowid: bool = false,
    MaybeReanalyze: bool = false,
    NoVisibleRowid: bool = false,
    OOOHidden: bool = false,
    HasNotNull: bool = false,
    Shadow: bool = false,
    HasStat4: bool = false,
    Ephemeral: bool = false,
    Eponymous: bool = false,
    Strict: bool = false,
    Imposter: bool = false,
    _18: u14 = 0,

    /// Has a generated column, VIRTUAL or STORED.
    pub const HasGenerated: TF = .{ .HasVirtual = true, .HasStored = true };

    /// The flags a table takes from one of its columns: TF_HasHidden,
    /// TF_HasVirtual and TF_HasStored (C ors `colFlags & COLFLAG_NOINSERT`
    /// into tabFlags, the bits being the same).
    pub fn ofColumn(c: COLFLAG) TF {
        return .{ .HasHidden = c.HIDDEN, .HasVirtual = c.VIRTUAL, .HasStored = c.STORED };
    }

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(TF, .{
            .Readonly = 0x00000001,
            .HasHidden = 0x00000002,
            .HasPrimaryKey = 0x00000004,
            .Autoincrement = 0x00000008,
            .HasStat1 = 0x00000010,
            .HasVirtual = 0x00000020,
            .HasStored = 0x00000040,
            .WithoutRowid = 0x00000080,
            .MaybeReanalyze = 0x00000100,
            .NoVisibleRowid = 0x00000200,
            .OOOHidden = 0x00000400,
            .HasNotNull = 0x00000800,
            .Shadow = 0x00001000,
            .HasStat4 = 0x00002000,
            .Ephemeral = 0x00004000,
            .Eponymous = 0x00008000,
            .Strict = 0x00010000,
            .Imposter = 0x00020000,
        });
    }
};

pub const TabType = enum(u8) { norm = 0, vtab = 1, view = 2 };

/// A table or view (Table).
pub const Table = struct {
    name: [:0]u8,
    cols: []Column = &.{},
    index: ?*Index = null,
    col_aff: ?[:0]u8 = null,
    /// CHECK constraints; the column names of a view.
    check: ?*ExprList = null,
    tnum: Pgno = 0,
    n_tab_ref: u32 = 1,
    tab_flags: TF = .{},
    /// The INTEGER PRIMARY KEY column, or -1.
    i_pkey: i16 = -1,
    /// Columns that are not VIRTUAL.
    n_nv_col: i16 = 0,
    n_row_log_est: LogEst = 200,
    sz_tab_row: LogEst = 0,
    key_conf: OE = .None,
    e_tab_type: TabType = .norm,
    /// The columns of this view are being computed (SQLite marks this
    /// with a negative nCol), to catch circular definitions.
    view_resolving: bool = false,
    u: union {
        tab: struct {
            add_col_offset: i32 = 0,
            fkey: ?*FKey = null,
            /// DEFAULT clauses, or the AS of generated columns.
            dflt_list: ?*ExprList = null,
        },
        view: struct {
            select: ?*Select = null,
            /// The memory of the computed columns of a schema view, freed
            /// when they are reset (viewResetAll()).
            cols_mem: ?*std.heap.ArenaAllocator = null,
        },
        vtab: struct {
            /// The module arguments (azArg): the module name, the
            /// database name (set when a constructor runs), the table
            /// name, then the arguments of CREATE VIRTUAL TABLE. They
            /// live in the table's memory.
            args: [][:0]const u8 = &.{},
            /// The VTable of each connection using the table.
            p: ?*VTable = null,
            /// The memory of the columns sqlite3_declare_vtab() made (the
            /// declared table's), freed with the table.
            decl_mem: ?*std.heap.ArenaAllocator = null,
        },
    } = .{ .tab = .{} },
    trigger: ?*Trigger = null,
    schema: ?*Schema = null,
    /// The memory of a schema table, which holds the table itself, its
    /// columns, indexes and expressions; null for the tables of a single
    /// statement, which live in the Parse arena.
    mem: ?*std.heap.ArenaAllocator = null,

    pub fn nCol(t: *const Table) i16 {
        return @intCast(t.cols.len);
    }

    pub fn isView(t: *const Table) bool {
        return t.e_tab_type == .view;
    }

    pub fn isOrdinary(t: *const Table) bool {
        return t.e_tab_type == .norm;
    }

    pub fn hasRowid(t: *const Table) bool {
        return !t.tab_flags.WithoutRowid;
    }

    /// IsVirtual().
    pub fn isVirtual(t: *const Table) bool {
        return t.e_tab_type == .vtab;
    }
};

/// A virtual table module registered on a connection (Module).
pub const Module = struct {
    /// The callback methods.
    module: *const @import("vtab.zig").Module,
    name: [:0]u8,
    /// pAux, passed to xCreate and xConnect.
    aux: ?*anyopaque = null,
    /// Destructor of `aux`.
    x_destroy: ?DestructorFn = null,
    /// References: the registration and each VTable.
    n_ref_module: i32 = 1,
    /// The eponymous virtual table, if made.
    epo_tab: ?*Table = null,
};

/// SQLITE_VTABRISK_*, numbered as in C.
pub const VTABRISK = enum(u8) {
    Low = 0,
    Normal = 1,
    High = 2,

    /// Whether a virtual table of this risk may not be used from the schema
    /// (C: `eVtabRisk > ((db->flags & SQLITE_TrustedSchema)!=0)`): High
    /// never, Normal only with a trusted schema, Low always.
    pub inline fn unsafeInSchema(risk: VTABRISK, trusted_schema: bool) bool {
        return @backingInt(risk) > @intFromBool(trusted_schema);
    }
};

/// The instance of a virtual table on one connection (VTable).
pub const VTable = struct {
    db: *Sqlite3,
    mod: *Module,
    /// The object the module's constructor made.
    vtab: ?*@import("vtab.zig").Vtab = null,
    n_ref: i32 = 0,
    /// SQLITE_VTAB_CONSTRAINT_SUPPORT was enabled.
    b_constraint: bool = false,
    /// SQLITE_VTAB_USES_ALL_SCHEMAS was set.
    b_all_schemas: bool = false,
    /// SQLITE_VTABRISK_*.
    e_vtab_risk: VTABRISK = .Normal,
    /// Depth of the SAVEPOINT stack.
    i_savepoint: i32 = 0,
    next: ?*VTable = null,
};

/// A foreign key (FKey).
pub const FKey = struct {
    from: *Table,
    next_from: ?*FKey = null,
    to: [:0]u8,
    next_to: ?*FKey = null,
    prev_to: ?*FKey = null,
    is_deferred: bool = false,
    /// xqlite: DEFERRABLE, INITIALLY DEFERRED or IMMEDIATE (SQLite keeps
    /// only is_deferred): what PostgreSQL's SET CONSTRAINTS may change
    /// (dialect.fkDeferred()).
    is_deferrable: bool = false,
    /// OE_ actions for ON DELETE and ON UPDATE.
    a_action: [2]OE = .{ .None, .None },
    trigger: [2]?*Trigger = .{ null, null },
    cols: []FKeyCol = &.{},
    /// xqlite: its name (CONSTRAINT x), which SQLite does not keep, for
    /// the errors and the catalog of the other dialects.
    name: ?[:0]const u8 = null,
};

pub const FKeyCol = struct {
    /// Column of `from`.
    i_from: i32,
    /// Name of the column in `to`, or null for its primary key.
    col: ?[:0]u8,
};

/// Index.idx_type (SQLITE_IDXTYPE_*).
pub const IdxType = enum(u2) { appdef = 0, unique = 1, primarykey = 2, ipk = 3 };

/// Index.ai_column values below zero.
pub const XN_ROWID: i16 = -1;
pub const XN_EXPR: i16 = -2;

/// An index (Index).
pub const Index = struct {
    name: [:0]u8,
    ai_column: []i16 = &.{},
    ai_row_log_est: []LogEst = &.{},
    table: *Table,
    col_aff: ?[:0]u8 = null,
    next: ?*Index = null,
    schema: ?*Schema = null,
    sort_order: []u8 = &.{},
    coll: [][:0]const u8 = &.{},
    part_idx_where: ?*Expr = null,
    col_expr: ?*ExprList = null,
    tnum: Pgno = 0,
    sz_idx_row: LogEst = 0,
    n_key_col: u16 = 0,
    /// Columns in the b-tree; can be 2*Table.nCol.
    n_column: u16 = 0,
    on_error: OE = .None,
    idx_type: IdxType = .appdef,
    unordered: bool = false,
    uniq_not_null: bool = false,
    is_resized: bool = false,
    is_covering: bool = false,
    no_skip_scan: bool = false,
    has_stat1: bool = false,
    no_query: bool = false,
    asc_key_bug: bool = false,
    has_vcol: bool = false,
    has_expr: bool = false,
    col_not_idxed: Bitmask = 0,

    pub fn isPrimaryKey(i: *const Index) bool {
        return i.idx_type == .primarykey;
    }

    pub fn isUnique(i: *const Index) bool {
        return i.on_error != OE.None;
    }
};

/// Schema.schema_flags (DB_*).
pub const DB = packed struct(u16) {
    /// The schema has been read.
    SchemaLoaded: bool = false,
    /// Some views have defined column names.
    UnresetViews: bool = false,
    _2: u1 = 0,
    /// Reset the schema when nRefTables==0.
    ResetWanted: bool = false,
    _4: u12 = 0,

    comptime {
        flags.checkBits(DB, .{
            .SchemaLoaded = 0x0001,
            .UnresetViews = 0x0002,
            .ResetWanted = 0x0008,
        });
    }
};

/// Case-insensitive name map, as SQLite's Hash with sqlite3StrICmp.
pub fn NameMap(comptime V: type) type {
    return std.HashMapUnmanaged([]const u8, V, NoCaseContext, std.hash_map.default_max_load_percentage);
}

pub const NoCaseContext = struct {
    pub fn hash(_: NoCaseContext, s: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        for (s) |c| h.update(&.{std.ascii.toLower(c)});
        return h.final();
    }

    pub fn eql(_: NoCaseContext, a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// A SAVEPOINT (Savepoint).
pub const Savepoint = struct {
    name: [:0]u8,
    /// Deferred constraint violations when it opened.
    n_deferred_cons: i64,
    n_deferred_imm_cons: i64,
    /// xqlite: whether the transaction was read-only (PostgreSQL's
    /// dialect), which the end of the savepoint gives back.
    xq_read_only: bool = false,
    next: ?*Savepoint,
};

/// The schema of one database file (Schema).
pub const Schema = struct {
    schema_cookie: i32 = 0,
    i_generation: i32 = 0,
    tbl_hash: NameMap(*Table) = .empty,
    /// The tables in the order of C's tblHash (hash.zig).
    tbl_order: @import("xqlite_base").hash.HashOrder(*Table) = .{},
    idx_hash: NameMap(*Index) = .empty,
    trig_hash: NameMap(*Trigger) = .empty,
    fkey_hash: NameMap(*FKey) = .empty,
    seq_tab: ?*Table = null,
    file_format: u8 = 0,
    enc: u8 = 0,
    schema_flags: DB = .{},
    cache_size: i32 = 0,
    /// xqlite: the dialect catalog of this database read into memory
    /// (a *catalog.meta.Cache, src/catalog/meta.zig), null until first
    /// used. Dropped with the objects above (schemaClear()). No C
    /// counterpart.
    xq_meta: ?*anyopaque = null,
};

// ============================================================== functions

/// A collating sequence (CollSeq).
pub const CollSeq = struct {
    name: [:0]const u8,
    /// The text encoding `cmp` compares (SQLITE_UTF8, UTF16LE or
    /// UTF16BE); values in another one are converted first.
    enc: u8 = 1,
    user: ?*anyopaque = null,
    /// Null for a collation named in the schema but not defined.
    cmp: ?CmpFn = null,
    /// The definition of the same name for another encoding (a
    /// connection's collations: Sqlite3.colls holds the first).
    next: ?*CollSeq = null,
    /// xqlite: of the first of a connection's names, how many names it
    /// had before (the order SQLite's hash of them depends on).
    seq: u32 = 0,

    pub const CmpFn = *const fn (user: ?*anyopaque, a: []const u8, b: []const u8) std.math.Order;
};

/// An SQL function (FuncDef). The implementations are typed by the VDBE
/// (func.zig); here they are opaque.
pub const FuncDef = struct {
    /// Number of arguments; -1 means any.
    n_arg: i16,
    /// SQLITE_FUNC_* flags (callback.FUNC).
    func_flags: @import("callback.zig").FUNC = .{},
    user_data: ?*anyopaque = null,
    /// Next application-defined function with the same name (a built-in
    /// has its overloads next to it in callback.builtins).
    next: ?*FuncDef = null,
    /// Scalar function, or aggregate step.
    x_sfunc: ?StepFn = null,
    /// Aggregate finalizer; set for aggregates only.
    x_finalize: ?FinalFn = null,
    /// Current value of a window aggregate.
    x_value: ?FinalFn = null,
    /// Inverse step of a window aggregate.
    x_inverse: ?StepFn = null,
    name: [:0]const u8,
    /// Destructor of an application-defined function (u.pDestructor).
    destructor: ?*FuncDestructor = null,

    pub const StepFn = *const fn (ctx: *Context, argv: []*Mem) void;
    pub const FinalFn = *const fn (ctx: *Context) void;
    const Context = @import("../vdbe/vdbe_int.zig").Context;

    /// The type of the user data of `f`, a function that takes it as a
    /// third parameter.
    pub fn UserData(comptime f: anytype) type {
        return @typeInfo(@TypeOf(f)).@"fn".param_types[2].?;
    }

    /// The StepFn of `f` (`fn (*Context, []*Mem, data: P) void`), which
    /// takes the user data of its function (sqlite3_user_data()) typed,
    /// cast from `user_data` here only. Register it with
    /// userDataFor(f, data) as the user data.
    pub fn withUserData(comptime f: anytype) StepFn {
        return struct {
            fn call(ctx: *Context, argv: []*Mem) void {
                @call(.always_inline, f, .{ ctx, argv, thunk.downcast(UserData(f), ctx.func.user_data) });
            }
        }.call;
    }

    /// `data`, of the type withUserData(f) takes, as user data.
    pub fn userDataFor(comptime f: anytype, data: UserData(f)) ?*anyopaque {
        return @ptrCast(@constCast(data));
    }

    /// The user data of `def`, a function made with withUserData(f), as
    /// `f` takes it.
    pub fn userDataOf(def: *const FuncDef, comptime f: anytype) UserData(f) {
        std.debug.assert(def.x_sfunc == withUserData(f));
        return thunk.downcast(UserData(f), def.user_data);
    }

    pub fn isAggregate(f: *const FuncDef) bool {
        return f.x_finalize != null;
    }
};

// ============================================================== planning

/// sqlite3WhereBegin() flags (WHERE_*).
pub const WHERE = packed struct(u16) {
    ORDERBY_MIN: bool = false,
    ORDERBY_MAX: bool = false,
    ONEPASS_DESIRED: bool = false,
    ONEPASS_MULTIROW: bool = false,
    DUPLICATES_OK: bool = false,
    OR_SUBCLAUSE: bool = false,
    GROUPBY: bool = false,
    DISTINCTBY: bool = false,
    WANT_DISTINCT: bool = false,
    SORTBYGROUP: bool = false,
    AGG_DISTINCT: bool = false,
    ORDERBY_LIMIT: bool = false,
    RIGHT_JOIN: bool = false,
    KEEP_ALL_JOINS: bool = false,
    USE_LIMIT: bool = false,
    _15: u1 = 0,

    /// No ORDER BY optimization (neither ORDERBY_MIN nor ORDERBY_MAX).
    pub const ORDERBY_NORMAL: WHERE = .{};

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(WHERE, .{
            .ORDERBY_MIN = 0x0001,
            .ORDERBY_MAX = 0x0002,
            .ONEPASS_DESIRED = 0x0004,
            .ONEPASS_MULTIROW = 0x0008,
            .DUPLICATES_OK = 0x0010,
            .OR_SUBCLAUSE = 0x0020,
            .GROUPBY = 0x0040,
            .DISTINCTBY = 0x0080,
            .WANT_DISTINCT = 0x0100,
            .SORTBYGROUP = 0x0200,
            .AGG_DISTINCT = 0x0400,
            .ORDERBY_LIMIT = 0x0800,
            .RIGHT_JOIN = 0x1000,
            .KEEP_ALL_JOINS = 0x2000,
            .USE_LIMIT = 0x4000,
        });
    }
};

/// sqlite3WhereIsDistinct() results (WHERE_DISTINCT_*).
pub const WHERE_DISTINCT = enum(u8) {
    /// DISTINCT keyword not used.
    NOOP = 0,
    /// No duplicates.
    UNIQUE = 1,
    /// All duplicates are adjacent.
    ORDERED = 2,
    /// Duplicates are scattered.
    UNORDERED = 3,
};

// ============================================================ resolution

/// NameContext.nc_flags (NC_*).
pub const NC = packed struct(u32) {
    AllowAgg: bool = false,
    PartIdx: bool = false,
    IsCheck: bool = false,
    GenCol: bool = false,
    HasAgg: bool = false,
    IdxExpr: bool = false,
    Subquery: bool = false,
    UEList: bool = false,
    UAggInfo: bool = false,
    UUpsert: bool = false,
    UBaseReg: bool = false,
    _11: u1 = 0,
    MinMaxAgg: bool = false,
    _13: u1 = 0,
    AllowWin: bool = false,
    HasWin: bool = false,
    IsDDL: bool = false,
    InAggFunc: bool = false,
    FromDDL: bool = false,
    NoSelect: bool = false,
    Where: bool = false,
    _21: u6 = 0,
    OrderAgg: bool = false,
    _28: u4 = 0,

    /// Resolving an expression that may only refer to its own table.
    pub const SelfRef: NC = .{ .PartIdx = true, .IsCheck = true, .GenCol = true, .IdxExpr = true };

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(NC, .{
            .AllowAgg = 0x00000001,
            .PartIdx = 0x00000002,
            .IsCheck = 0x00000004,
            .GenCol = 0x00000008,
            .HasAgg = 0x00000010,
            .IdxExpr = 0x00000020,
            .Subquery = 0x00000040,
            .UEList = 0x00000080,
            .UAggInfo = 0x00000100,
            .UUpsert = 0x00000200,
            .UBaseReg = 0x00000400,
            .MinMaxAgg = 0x00001000,
            .AllowWin = 0x00004000,
            .HasWin = 0x00008000,
            .IsDDL = 0x00010000,
            .InAggFunc = 0x00020000,
            .FromDDL = 0x00040000,
            .NoSelect = 0x00080000,
            .Where = 0x00100000,
            .OrderAgg = 0x08000000,
        });
    }
};

/// The tables and result columns names are resolved against
/// (NameContext). Contexts chain outward through `next`.
pub const NameContext = struct {
    parse: *Parse,
    src_list: ?*SrcList = null,
    /// Which member is valid is given by NC_UEList, NC_UAggInfo,
    /// NC_UUpsert and NC_UBaseReg.
    u_nc: union { e_list: ?*ExprList, agg_info: ?*AggInfo, upsert: ?*Upsert, i_base_reg: Reg } = .{ .e_list = null },
    next: ?*NameContext = null,
    /// Names resolved by this context.
    n_ref: i32 = 0,
    n_nc_err: i32 = 0,
    nc_flags: NC = .{},
    n_nested_select: u32 = 0,
    /// The SELECT of any window functions.
    win_select: ?*Select = null,
    /// xqlite: only the first `xq_n_src` terms of `src_list` are visible
    /// (the terms before a LATERAL subquery, in the context its names
    /// are resolved in); a term matched is marked fg.xq_lateral_ref.
    xq_n_src: ?usize = null,
};

/// A column used by an aggregate query (AggInfo_col).
pub const AggInfoCol = struct {
    tab: ?*Table,
    c_expr: *Expr,
    i_table: i32,
    i_column: i32,
    i_sorter_column: i32,
};

/// What the DISTINCT test of a SELECT or an aggregate uses (C's int:
/// a cursor, a register, 0 or -1).
pub const Distinct = union(enum) {
    /// No DISTINCT.
    none,
    /// An ephemeral table of the rows seen.
    table: Cursor,
    /// WHERE_DISTINCT_ORDERED: the registers of the previous row.
    prev: Reg,
    /// WHERE_DISTINCT_UNIQUE: no test, the rows are distinct.
    unique,
};

/// An aggregate function of a query (AggInfo_func).
pub const AggInfoFunc = struct {
    f_expr: *Expr,
    func: ?*const FuncDef,
    /// The DISTINCT test of a DISTINCT aggregate: its ephemeral table
    /// until updateAccumulator() codes the test, then what codeDistinct()
    /// returned.
    distinct: Distinct = .none,
    /// The OP_OpenEphemeral of the DISTINCT table (a placeholder for
    /// fixDistinctOpenEph() if the test turned out to need none).
    i_dist_addr: Addr = .from(0),
    /// The ephemeral table of an aggregate's ORDER BY, if it has one.
    i_ob_tab: ?Cursor = null,
    b_ob_payload: bool = false,
    b_ob_unique: bool = false,
    b_use_subtype: bool = false,
};

/// An expression stored in an index the query uses: code reads its value
/// from the index instead of computing it (IndexedExpr).
pub const IndexedExpr = struct {
    /// The expression contained in the index.
    expr: *Expr,
    /// The data cursor associated with the index.
    i_data_cur: i32,
    /// The index cursor.
    i_idx_cur: i32,
    /// The index column that holds the value of expr.
    i_idx_col: i32,
    /// An OP_IfNullRow check is needed (the table is on the right of an
    /// outer join).
    b_maybe_null_row: bool = false,
    /// Affinity of the expression.
    aff: u8 = 0,
    next: ?*IndexedExpr = null,
};

/// How an aggregate query computes its result (AggInfo).
pub const AggInfo = struct {
    /// Read data directly from the source tables, not the accumulators.
    direct_mode: bool = false,
    /// In direct mode, read from the sorting index.
    use_sorting_idx: bool = false,
    n_sorting_column: u32 = 0,
    sorting_idx: Cursor = .from(0),
    sorting_idx_ptab: Cursor = .from(0),
    /// First register of the columns, then the functions.
    i_first_reg: Reg = .none,
    group_by: ?*ExprList = null,
    cols: std.ArrayList(AggInfoCol) = .empty,
    /// Columns that show through to the output.
    n_accumulator: i32 = 0,
    funcs: std.ArrayList(AggInfoFunc) = .empty,
    sel_id: u32 = 0,

    pub fn columnReg(a: *const AggInfo, i: usize) Reg {
        std.debug.assert(!a.i_first_reg.isNone());
        return a.i_first_reg.at(i);
    }

    pub fn funcReg(a: *const AggInfo, i: usize) Reg {
        std.debug.assert(!a.i_first_reg.isNone());
        return a.i_first_reg.at(a.cols.items.len + i);
    }
};

/// The user-data destructor shared by the copies of an application-defined
/// function (FuncDestructor).
pub const FuncDestructor = struct {
    n_ref: i32 = 0,
    x_destroy: DestructorFn,
    user_data: ?*anyopaque,
};

/// A destructor of the C API (`void(*)(void*)`): the xDel of a Mem and of
/// sqlite3_result_text() and the like, of sqlite3_set_auxdata() and
/// sqlite3_result_pointer(), and the xDestroy of
/// sqlite3_create_function_v2() and sqlite3_create_module_v2().
/// C's calling convention, so that the destructor an application passes
/// (sqlite3_result_text()) is kept as it is.
pub const DestructorFn = *const fn (?*anyopaque) callconv(.c) void;

/// What an error is, beyond its result code, for clients that tell SQL
/// errors apart by code (the wire protocols, ORMs): its SQLSTATE, in
/// PostgreSQL's code space (42P01 for an undefined table), set where the
/// error is raised; and the number of the dialect for it (MySQL's 1146,
/// SQL Server's 208, Oracle's 942 for ORA-00942), set by the dialect.
/// It belongs to an error message: Parse.err_msg, Vdbe.err_msg and the
/// connection's message each have one, replaced with the message.
pub const ErrorState = struct {
    sqlstate: [5]u8,
    /// 0 if the dialect has none (PostgreSQL's code is the SQLSTATE).
    number: u32 = 0,
    /// xqlite: where the message's lines of PostgreSQL's fields start
    /// (util.detail_mark), set by the one that wrote them
    /// (util.FieldsText); none if the message has none.
    fields: FieldsAt = .{},
    /// xqlite: the objects the error is about (ErrorNames), as the number
    /// under which the connection keeps them (ErrorNames.Store.record());
    /// 0 if it names none.
    names: u32 = 0,

    /// The byte offsets in the message of its lines "\nDETAIL:  ...",
    /// "\nHINT:  ..." and "\nCONTEXT:  ..." (util.detail_mark ...),
    /// 0 for a field it does not have (a message starts with its first
    /// line). util.splitFields() takes the message apart by them.
    pub const FieldsAt = struct {
        detail: u32 = 0,
        hint: u32 = 0,
        context: u32 = 0,

        pub fn any(f: FieldsAt) bool {
            return f.detail | f.hint | f.context != 0;
        }

        /// The offsets in a message whose text from `from` on moved by
        /// `delta` bytes (a value written into it there).
        pub fn moved(f: FieldsAt, from: usize, delta: isize) FieldsAt {
            var r = f;
            inline for (.{ &r.detail, &r.hint, &r.context }) |o| {
                if (o.* != 0 and o.* >= from) o.* = @intCast(@as(i64, o.*) + delta);
            }
            return r;
        }
    };

    /// This error with the fields at `at`.
    pub fn withFields(st: ErrorState, at: FieldsAt) ErrorState {
        var r = st;
        r.fields = at;
        return r;
    }

    pub fn of(comptime sqlstate: *const [5]u8) ErrorState {
        return .{ .sqlstate = sqlstate.* };
    }

    /// An error the dialect numbers `number`.
    pub fn numbered(comptime sqlstate: *const [5]u8, number: u32) ErrorState {
        return .{ .sqlstate = sqlstate.*, .number = number };
    }

    /// What a message of format `fmt` is by xqlite's conventions: "xqlite:
    /// ..." says what xqlite does not support (feature_not_supported).
    pub fn ofFormat(comptime fmt: []const u8) ?ErrorState {
        return if (comptime std.mem.startsWith(u8, fmt, "xqlite: ")) .of("0A000") else null;
    }
};

/// xqlite: the fields of an error message (util.zig's detail_mark), and
/// of a notice: PostgreSQL's message, DETAIL, HINT and CONTEXT. format()
/// writes the message with its fields' lines.
pub const ErrorFields = struct {
    message: []const u8,
    detail: ?[]const u8 = null,
    hint: ?[]const u8 = null,
    context: ?[]const u8 = null,
    /// The objects the message is about (not in the text of format()).
    names: ErrorNames = .{},

    pub const detail_mark = "\nDETAIL:  ";
    pub const hint_mark = "\nHINT:  ";
    pub const context_mark = "\nCONTEXT:  ";
    pub const marks = [3][]const u8{ detail_mark, hint_mark, context_mark };

    /// DETAIL, HINT and CONTEXT, in the order of marks.
    pub fn values(f: ErrorFields) [3]?[]const u8 {
        return .{ f.detail, f.hint, f.context };
    }

    pub fn format(f: ErrorFields, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(f.message);
        for (f.values(), marks) |v, mark| if (v) |t| {
            try w.writeAll(mark);
            try w.writeAll(t);
        };
    }
};

/// xqlite: the objects an error is about, which a client reads apart from
/// the message (PostgreSQL's ErrorResponse fields s, t, c, d and n: an
/// ORM tells a violation by the name of its constraint). Set where the
/// error is raised, never read out of the message; null for what the
/// dialect does not name.
pub const ErrorNames = struct {
    schema: ?[]const u8 = null,
    table: ?[]const u8 = null,
    column: ?[]const u8 = null,
    data_type: ?[]const u8 = null,
    constraint: ?[]const u8 = null,

    pub const count = 5;

    pub fn values(n: ErrorNames) [count]?[]const u8 {
        return .{ n.schema, n.table, n.column, n.data_type, n.constraint };
    }

    pub fn ofValues(v: [count]?[]const u8) ErrorNames {
        return .{ .schema = v[0], .table = v[1], .column = v[2], .data_type = v[3], .constraint = v[4] };
    }

    pub fn any(n: ErrorNames) bool {
        for (n.values()) |v| if (v != null) return true;
        return false;
    }

    /// The names of the last error of a connection that has any
    /// (dialect.ConnState.error_names). An ErrorState is copied from a
    /// statement to its connection and to other statements, so it holds
    /// no text but the number of the names: one that is older than the
    /// names kept has none, and never another error's.
    pub const Store = struct {
        last: u32 = 0,
        names: ErrorNames = .{},
        text: []u8 = &.{},

        pub fn deinit(s: *Store, gpa: std.mem.Allocator) void {
            gpa.free(s.text);
            s.* = .{};
        }

        /// Keep `n` (copied) in place of the names before: the number for
        /// ErrorState.names, 0 for none (or without memory: the error
        /// is reported without them).
        pub fn record(s: *Store, gpa: std.mem.Allocator, n: ErrorNames) u32 {
            if (!n.any()) return 0;
            var vals = n.values();
            var len: usize = 0;
            for (vals) |v| if (v) |z| {
                len += z.len;
            };
            const text = gpa.alloc(u8, len) catch return 0;
            var at: usize = 0;
            for (&vals) |*v| if (v.*) |z| {
                @memcpy(text[at..][0..z.len], z);
                v.* = text[at..][0..z.len];
                at += z.len;
            };
            gpa.free(s.text);
            s.text = text;
            s.names = .ofValues(vals);
            s.last = if (s.last == std.math.maxInt(u32)) 1 else s.last + 1;
            return s.last;
        }

        /// The names of `st`, valid until record().
        pub fn of(s: *const Store, st: ErrorState) ErrorNames {
            return if (st.names != 0 and st.names == s.last) s.names else .{};
        }
    };
};

test "ErrorNames.Store: names go with their error only" {
    const gpa = std.testing.allocator;
    var s: ErrorNames.Store = .{};
    defer s.deinit(gpa);
    var st: ErrorState = .of("23505");
    try std.testing.expect(!s.of(st).any());
    st.names = s.record(gpa, .{ .table = "t", .constraint = "t_pkey" });
    try std.testing.expectEqualStrings("t_pkey", s.of(st).constraint.?);
    try std.testing.expect(s.of(st).schema == null);
    try std.testing.expectEqual(@as(u32, 0), s.record(gpa, .{}));
    _ = s.record(gpa, .{ .column = "c" });
    try std.testing.expect(!s.of(st).any());
}

/// xqlite: a message of a statement that is not an error (PostgreSQL's
/// NOTICE: `table "t" does not exist, skipping` of DROP TABLE IF EXISTS),
/// written when the statement is compiled (util.notice(): Parse.xq_notices,
/// then Vdbe.xq_notices) and reported each time it runs: the wire server
/// sends it (NoticeResponse) and the shell prints it as psql does. It does
/// not change what the statement does, nor the C API.
pub const Notice = struct {
    level: Level = .notice,
    /// PostgreSQL's code: 00000 for a notice, 42P07 for a relation
    /// CREATE ... IF NOT EXISTS skips.
    sqlstate: [5]u8 = "00000".*,
    /// The message and PostgreSQL's DETAIL, HINT and CONTEXT, if any
    /// (lines apart by '\n').
    fields: ErrorFields,

    /// PostgreSQL's levels that a client may be sent, lowest first
    /// (client_min_messages: a level below the setting is not sent).
    pub const Level = enum(u8) {
        debug,
        log,
        notice,
        warning,
        @"error",
        /// PostgreSQL's INFO: sent whatever the setting.
        info,

        /// The severity as PostgreSQL spells it ("NOTICE").
        pub fn name(l: Level) []const u8 {
            return switch (l) {
                .debug => "DEBUG",
                .log => "LOG",
                .notice => "NOTICE",
                .warning => "WARNING",
                .@"error" => "ERROR",
                .info => "INFO",
            };
        }

        /// Whether a notice of level `l` is sent to a client whose
        /// lowest level is `min` (client_min_messages).
        pub fn reaches(l: Level, min: Level) bool {
            return @backingInt(l) >= @backingInt(min);
        }
    };
};

/// The DestructorFn of `f`, a typed destructor (`fn (*T) void`): it calls
/// `f` with the pointer cast to the type of its parameter (thunk.thunk()).
/// It is one function per `f`, so it can be compared as C compares xDel
/// (`pMem->xDel==sqlite3RowSetDelete`).
pub fn destructor(comptime f: anytype) DestructorFn {
    return thunk.thunk(DestructorFn, f);
}

// ================================================================ parsing

/// Parse.e_parse_mode (PARSE_MODE_*).
pub const ParseMode = enum(u8) { normal = 0, declare_vtab = 1, rename = 2, unmap = 3 };

/// SQLite result codes used by the SQL layer.
pub const RC = struct {
    pub const OK: i32 = 0;
    pub const ERROR: i32 = 1;
    pub const INTERNAL: i32 = 2;
    pub const PERM: i32 = 3;
    pub const ABORT: i32 = 4;
    pub const BUSY: i32 = 5;
    pub const LOCKED: i32 = 6;
    pub const NOMEM: i32 = 7;
    pub const READONLY: i32 = 8;
    pub const INTERRUPT: i32 = 9;
    pub const IOERR: i32 = 10;
    pub const CORRUPT: i32 = 11;
    pub const NOTFOUND: i32 = 12;
    pub const FULL: i32 = 13;
    pub const CANTOPEN: i32 = 14;
    pub const PROTOCOL: i32 = 15;
    pub const EMPTY: i32 = 16;
    pub const SCHEMA: i32 = 17;
    pub const TOOBIG: i32 = 18;
    pub const CONSTRAINT: i32 = 19;
    pub const MISMATCH: i32 = 20;
    pub const MISUSE: i32 = 21;
    pub const NOLFS: i32 = 22;
    pub const AUTH: i32 = 23;
    pub const FORMAT: i32 = 24;
    pub const RANGE: i32 = 25;
    pub const NOTADB: i32 = 26;
    pub const NOTICE: i32 = 27;
    pub const WARNING: i32 = 28;
    pub const ROW: i32 = 100;
    pub const DONE: i32 = 101;
    // Extended codes used by the VM.
    pub const CONSTRAINT_CHECK: i32 = CONSTRAINT | (1 << 8);
    pub const CONSTRAINT_FOREIGNKEY: i32 = CONSTRAINT | (3 << 8);
    pub const CONSTRAINT_NOTNULL: i32 = CONSTRAINT | (5 << 8);
    pub const CONSTRAINT_PRIMARYKEY: i32 = CONSTRAINT | (6 << 8);
    pub const CONSTRAINT_TRIGGER: i32 = CONSTRAINT | (7 << 8);
    pub const CONSTRAINT_UNIQUE: i32 = CONSTRAINT | (8 << 8);
    pub const CONSTRAINT_ROWID: i32 = CONSTRAINT | (10 << 8);
    pub const CONSTRAINT_DATATYPE: i32 = CONSTRAINT | (12 << 8);
    pub const CORRUPT_SEQUENCE: i32 = CORRUPT | (2 << 8);
    pub const CORRUPT_INDEX: i32 = CORRUPT | (3 << 8);
    pub const ERROR_MISSING_COLLSEQ: i32 = ERROR | (1 << 8);
    pub const ERROR_RETRY: i32 = ERROR | (2 << 8);
    pub const ERROR_SNAPSHOT: i32 = ERROR | (3 << 8);
    pub const LOCKED_SHAREDCACHE: i32 = LOCKED | (1 << 8);
    pub const ABORT_ROLLBACK: i32 = ABORT | (2 << 8);
    pub const IOERR_SHORT_READ: i32 = IOERR | (2 << 8);
    pub const IOERR_LOCK: i32 = IOERR | (15 << 8);
    pub const IOERR_SHMOPEN: i32 = IOERR | (18 << 8);
    pub const IOERR_SHMSIZE: i32 = IOERR | (19 << 8);
    pub const IOERR_SHMLOCK: i32 = IOERR | (20 << 8);
    pub const IOERR_SHMMAP: i32 = IOERR | (21 << 8);
    pub const BUSY_RECOVERY: i32 = BUSY | (1 << 8);
    pub const BUSY_SNAPSHOT: i32 = BUSY | (2 << 8);
    pub const READONLY_RECOVERY: i32 = READONLY | (1 << 8);
    pub const READONLY_CANTLOCK: i32 = READONLY | (2 << 8);
    pub const READONLY_ROLLBACK: i32 = READONLY | (3 << 8);
    pub const READONLY_CANTINIT: i32 = READONLY | (5 << 8);
    // Other extended codes of sqlite3.h, which the VFS, extensions or
    // the application may report (named by the Zig API's ResultCode).
    pub const BUSY_TIMEOUT: i32 = BUSY | (3 << 8);
    pub const READONLY_DBMOVED: i32 = READONLY | (4 << 8);
    pub const READONLY_DIRECTORY: i32 = READONLY | (6 << 8);
    pub const IOERR_READ: i32 = IOERR | (1 << 8);
    pub const IOERR_WRITE: i32 = IOERR | (3 << 8);
    pub const IOERR_FSYNC: i32 = IOERR | (4 << 8);
    pub const IOERR_UNLOCK: i32 = IOERR | (8 << 8);
    pub const IOERR_RDLOCK: i32 = IOERR | (9 << 8);
    pub const IOERR_NOMEM: i32 = IOERR | (12 << 8);
    pub const IOERR_DELETE_NOENT: i32 = IOERR | (23 << 8);
    pub const CORRUPT_VTAB: i32 = CORRUPT | (1 << 8);
    pub const CANTOPEN_NOTEMPDIR: i32 = CANTOPEN | (1 << 8);
    pub const CANTOPEN_ISDIR: i32 = CANTOPEN | (2 << 8);
    pub const CANTOPEN_FULLPATH: i32 = CANTOPEN | (3 << 8);
    pub const CONSTRAINT_COMMITHOOK: i32 = CONSTRAINT | (2 << 8);
    pub const CONSTRAINT_FUNCTION: i32 = CONSTRAINT | (4 << 8);
    pub const CONSTRAINT_VTAB: i32 = CONSTRAINT | (9 << 8);
    pub const CONSTRAINT_PINNED: i32 = CONSTRAINT | (11 << 8);
    /// xFullPathname resolved a symbolic link (internal, as in C).
    pub const OK_SYMLINK: i32 = OK | (2 << 8);
};

/// The errors of the SQL and VDBE layers. Those of the storage layers
/// (btree.Error) each stand for one result code, primary or extended;
/// the others stand for the primary codes only the upper layers report.
/// An extended code with no error of its own (CONSTRAINT_UNIQUE,
/// CORRUPT_INDEX, ERROR_MISSING_COLLSEQ, ...) travels as the error of its
/// primary code, while the code itself is kept where C keeps it (Vdbe.rc,
/// Parse.rc, db.err_code): see resultCode(). The integer codes are only
/// seen at the C-shaped API and in the callbacks of extensions, which
/// errorCode() and codeError() convert from and to.
pub const Error = @import("xqlite_storage").btree.Error || error{
    /// SQLITE_ERROR: an SQL error or missing database, and the error of
    /// any code that has no error of its own.
    Error,
    /// SQLITE_INTERNAL.
    Internal,
    /// SQLITE_PERM.
    Perm,
    /// SQLITE_LOCKED: a table of the connection is in use.
    Locked,
    /// SQLITE_NOTFOUND.
    NotFound,
    /// SQLITE_SCHEMA: the schema changed since the statement was compiled.
    Schema,
    /// SQLITE_TOOBIG: a string or blob over the length limit.
    TooBig,
    /// SQLITE_CONSTRAINT.
    Constraint,
    /// SQLITE_MISMATCH.
    Mismatch,
    /// SQLITE_MISUSE.
    Misuse,
    /// SQLITE_NOLFS.
    NoLfs,
    /// SQLITE_AUTH.
    Auth,
    /// SQLITE_FORMAT.
    Format,
    /// SQLITE_RANGE.
    Range,
    /// SQLITE_EMPTY.
    Empty,
};

/// The result code of each error, primary or extended: the one table
/// errorCode() and codeError() derive from. Every error of Error is in
/// it once, with a code of its own (checked below).
const error_codes = [_]struct { Error, i32 }{
    .{ error.Error, RC.ERROR },
    .{ error.Internal, RC.INTERNAL },
    .{ error.Perm, RC.PERM },
    .{ error.Abort, RC.ABORT },
    .{ error.AbortRollback, RC.ABORT_ROLLBACK },
    .{ error.Busy, RC.BUSY },
    .{ error.BusyRecovery, RC.BUSY_RECOVERY },
    .{ error.BusySnapshot, RC.BUSY_SNAPSHOT },
    .{ error.ErrorSnapshot, RC.ERROR_SNAPSHOT },
    .{ error.Locked, RC.LOCKED },
    .{ error.OutOfMemory, RC.NOMEM },
    .{ error.ReadOnly, RC.READONLY },
    .{ error.ReadOnlyRecovery, RC.READONLY_RECOVERY },
    .{ error.ReadOnlyRollback, RC.READONLY_ROLLBACK },
    .{ error.ReadOnlyDbMoved, RC.READONLY_DBMOVED },
    .{ error.ReadOnlyCantInit, RC.READONLY_CANTINIT },
    .{ error.Interrupt, RC.INTERRUPT },
    .{ error.IoErr, RC.IOERR },
    .{ error.ShortRead, RC.IOERR_SHORT_READ },
    .{ error.LockErr, RC.IOERR_LOCK },
    .{ error.ShmOpen, RC.IOERR_SHMOPEN },
    .{ error.ShmSize, RC.IOERR_SHMSIZE },
    .{ error.ShmLock, RC.IOERR_SHMLOCK },
    .{ error.ShmMap, RC.IOERR_SHMMAP },
    .{ error.DeleteNoEnt, RC.IOERR_DELETE_NOENT },
    .{ error.ReadOnlyDirectory, RC.READONLY_DIRECTORY },
    .{ error.Corrupt, RC.CORRUPT },
    .{ error.NotFound, RC.NOTFOUND },
    .{ error.DiskFull, RC.FULL },
    .{ error.CantOpen, RC.CANTOPEN },
    .{ error.Protocol, RC.PROTOCOL },
    .{ error.Empty, RC.EMPTY },
    .{ error.Schema, RC.SCHEMA },
    .{ error.TooBig, RC.TOOBIG },
    .{ error.Constraint, RC.CONSTRAINT },
    .{ error.ConstraintPinned, RC.CONSTRAINT_PINNED },
    .{ error.LockedSharedCache, RC.LOCKED_SHAREDCACHE },
    .{ error.Mismatch, RC.MISMATCH },
    .{ error.Misuse, RC.MISUSE },
    .{ error.NoLfs, RC.NOLFS },
    .{ error.Auth, RC.AUTH },
    .{ error.Format, RC.FORMAT },
    .{ error.Range, RC.RANGE },
    .{ error.NotADatabase, RC.NOTADB },
};

comptime {
    @setEvalBranchQuota(10_000);
    const names = @typeInfo(Error).error_set.error_names.?;
    if (names.len != error_codes.len) @compileError("error_codes must list every error of Error once");
    for (names) |name| {
        var n = 0;
        for (error_codes) |m| {
            if (std.mem.eql(u8, @errorName(m[0]), name)) n += 1;
        }
        if (n != 1) @compileError("error." ++ name ++ " must be in error_codes once");
    }
    for (error_codes, 0..) |m, i| {
        if (m[1] == RC.OK or m[1] & 0xff == RC.OK) @compileError("error_codes maps an error to SQLITE_OK");
        for (error_codes[0..i]) |o| {
            if (o[1] == m[1]) @compileError("two errors of error_codes share a code");
        }
    }
}

/// The error of each primary code: that of the code itself, or
/// error.Error for codes with none (ERROR, and ROW, DONE, NOTICE,
/// WARNING and unknown codes, which are not errors).
const primary_errors: [256]Error = blk: {
    var t: [256]Error = @splat(error.Error);
    for (error_codes) |m| {
        if (m[1] <= 0xff) t[m[1]] = m[0];
    }
    break :blk t;
};

/// The result code `err` stands for.
pub fn errorCode(err: Error) i32 {
    return switch (err) {
        inline else => |e| comptime for (error_codes) |m| {
            if (m[0] == e) break m[1];
        } else unreachable,
    };
}

/// The error of result code `rc`, which is not OK: that of the code
/// itself if it has one, else that of its primary code. Codes that are
/// not errors (ROW, DONE, NOTICE, WARNING) or unknown give error.Error,
/// as do the SQLITE_ERROR codes.
pub fn codeError(rc: i32) Error {
    std.debug.assert(rc != RC.OK);
    inline for (error_codes) |m| {
        if (comptime m[1] > 0xff) {
            if (rc == m[1]) return m[0];
        }
    }
    return primary_errors[@as(u8, @truncate(@as(u32, @bitCast(rc))))];
}

/// The result code to report for `err`, given the code `recorded` where
/// the failing code keeps it (Vdbe.rc, Parse.rc, ...): `recorded` if it
/// is a code of `err` (the error's own code or one of its extended
/// codes), else errorCode(err). So an extended code survives the trip
/// through the error, and a stale or unrelated one is ignored.
pub fn resultCode(err: Error, recorded: i32) i32 {
    if (recorded != RC.OK and codeError(recorded) == err) return recorded;
    return errorCode(err);
}

/// Inward conversion: the error of `rc` (from a callback of an
/// extension, or a function that returns a result code) unless it is
/// OK. The caller keeps `rc` where resultCode() finds it.
pub fn check(rc: i32) Error!void {
    if (rc != RC.OK) return codeError(rc);
}

/// sqlite3_limit() categories (SQLITE_LIMIT_*) with their defaults.
pub const Limit = enum(u4) {
    length,
    sql_length,
    column,
    expr_depth,
    compound_select,
    vdbe_op,
    function_arg,
    attached,
    like_pattern_length,
    variable_number,
    trigger_depth,
    worker_threads,
    parser_depth,
    schema,
    trigger_steps,

    pub const defaults = std.enums.EnumArray(Limit, i32).init(.{
        .length = 1000000000,
        .sql_length = 1000000000,
        .column = 2000,
        .expr_depth = 1000,
        .compound_select = 500,
        .vdbe_op = 250000000,
        .function_arg = 1000,
        .attached = 10,
        .like_pattern_length = 50000,
        .variable_number = 32766,
        .trigger_depth = 1000,
        .worker_threads = 0,
        .parser_depth = 2500,
        .schema = 10000000,
        .trigger_steps = 65000,
    });
};

/// Fields of Parse used by CREATE TABLE/INDEX/VIEW (u1.cr).
pub const CreateState = struct {
    /// Address of OP_CreateBtree for CREATE TABLE.
    addr_cr_tab: ?Addr = null,
    /// Register with the rowid of the new sqlite_schema entry.
    reg_rowid: Reg = .none,
    /// Register with the root page of the new object.
    reg_root: Reg = .none,
    /// Name of the constraint being parsed.
    constraint_name: Token = .{},
};

/// The state of parsing and compiling one statement (Parse).
/// A lock of shared cache a statement takes on a table (TableLock of
/// build.c): OP_TableLock.
pub const TableLock = struct {
    i_db: usize,
    i_tab: u32,
    write: bool,
    name: [:0]const u8,
};

pub const Parse = struct {
    db: *Sqlite3,
    /// Holds the parse trees and other per-statement memory.
    arena: Allocator,
    /// Schema tables the parse trees point at, each holding one
    /// reference (Table.n_tab_ref) until the statement is prepared.
    tab_refs: std.ArrayList(*Table) = .empty,
    err_msg: ?[:0]u8 = null,
    /// What err_msg is (ErrorState), if known.
    err_state: ?ErrorState = null,
    rc: i32 = RC.OK,
    nested: u8 = 0,
    disable_lookaside: u8 = 0,
    prep_flags: PrepFlags = .{},
    is_create: bool = false,
    /// Only check syntax: no schema is read and no code is generated
    /// (statement builders that are not ported yet do nothing instead of
    /// failing, see pending.zig).
    syntax_only: bool = false,
    disable_triggers: bool = false,
    may_abort: bool = false,
    has_compound: bool = false,
    returning: bool = false,
    has_with: bool = false,
    check_schema: bool = false,
    /// xqlite: the RETURNING list is of a statement written over `tab`, a
    /// view, whose column (from 1; 0: none) each result column is, though
    /// the list reads the table's (view_dml.returning()).
    xq_returning: ?struct { tab: *Table, cols: []const i16 } = null,
    /// xqlite: SQLite's grammar does not finish the statement it parses
    /// (ir.stmt.lowerSqliteText(): a frontend adds to it and finishes).
    xq_hold_finish: bool = false,
    /// xqlite: the type of each parameter (by number - 1) that the
    /// statement compares, computes with or stores into a column of a
    /// known type (sql/typing.zig); unknown (0) for the others. Up to
    /// the highest typed number. Vdbe.xq_param_types at makeReady().
    xq_param_types: std.ArrayList(u16) = .empty,
    /// xqlite: those of xq_param_types a client declared, which the
    /// statement starts with. Vdbe.xq_declared at makeReady().
    xq_declared: []const u16 = &.{},
    /// xqlite: the typing rules chose a function of PostgreSQL's exact
    /// numerics (xq_dec_*) for an expression (typing.Ctx.call()): the
    /// statement computes numbers as the dialect types them, not as
    /// SQLite does. Vdbe.xq_exact_numeric at makeReady(); for tests.
    xq_exact_numeric: bool = false,
    /// xqlite: a multi-row VALUES of the statement is a co-routine
    /// (insert.multiValues()). Its columns take the first row's affinity
    /// and their collation is not the rows': the same rows as UNION ALL
    /// (the method under WITH and in a view) may compare otherwise, in
    /// sqlite3 too. Vdbe.xq_values_coroutine at makeReady(); for tests.
    xq_values_coroutine: bool = false,
    /// xqlite: the statement is a query of no result columns (PostgreSQL's
    /// `SELECT;`), lowered with one: finishCoding() hides it (its rows
    /// have none).
    xq_no_columns: bool = false,
    /// xqlite: the rows are those of a FETCH from PostgreSQL's binary
    /// cursor (DECLARE BINARY): Vdbe.xq_binary_rows at makeReady().
    xq_binary_rows: bool = false,
    /// xqlite: what the statement is (command.zig), as the frontend that
    /// parsed it recorded it first (ir.stmt.command()).
    /// Vdbe.xq_command at makeReady().
    xq_command: @import("command.zig").Command = .{ .verb = .other },
    /// xqlite: PostgreSQL's COPY (copy.zig), in the parse's memory.
    xq_copy: ?*const @import("copy.zig").Copy = null,
    /// xqlite: the notices of the statement (util.notice()), in the
    /// arena; Vdbe.xq_notices at makeReady().
    xq_notices: std.ArrayList(Notice) = .empty,
    /// xqlite: the statement makes the rows of a table anew (REFRESH
    /// MATERIALIZED VIEW: dialect.Violation.rebuild).
    xq_rebuild: bool = false,
    /// xqlite: the text of the CREATE INDEX whose index is being filled,
    /// for the error of a duplicate key.
    xq_index_sql: ?[]const u8 = null,
    /// xqlite: nonzero while names of SQL the schema keeps are resolved (a
    /// view's query, a trigger's program): text that means what it says
    /// in every dialect, which the typing rules type but make no choices
    /// in (typing.Rules.overload).
    xq_schema_text: u32 = 0,
    /// xqlite: the VALUES list of the INSERT being compiled, whose rows
    /// are stored into the columns each as it is: not one query of a
    /// common type of its columns (typing.compoundColumns()).
    xq_insert_values: ?*Select = null,
    /// xqlite: the table and column list of that INSERT, whose rows may
    /// each need another conversion (typing.Store.by_row).
    xq_insert_table: ?struct { t: *Table, column: ?*IdList } = null,
    n_err: i32 = 0,
    /// Counter for Select.sel_id.
    n_select: i32 = 0,

    // Code generation.
    vdbe: ?*Vdbe = null,
    /// Estimated iterations of a query (10*log2(N)).
    n_query_loop: LogEst = 0,
    n_temp_reg: u8 = 0,
    is_multi_write: bool = false,
    within_rj_subrtn: u8 = 0,
    e_trigger_op: u8 = 0,
    /// xqlite: the operation whose row a RETURNING list being resolved
    /// reads (TK_INSERT, TK_UPDATE, also of an upsert's DO UPDATE, or
    /// TK_DELETE), for a dialect's OLD and NEW (resolve.returning_old).
    xq_returning_op: u8 = 0,
    e_orconf: OE = .None,
    bhas_exists: bool = false,
    col_names_set: bool = false,
    ok_const_factor: bool = false,
    uses_ainc: bool = false,
    /// The AUTOINCREMENT tables written by the statement.
    ainc: ?*AutoincInfo = null,
    /// Size and first register of the temporary register block.
    n_range_reg: i32 = 0,
    i_range_reg: Reg = .none,
    /// VDBE cursors allocated so far.
    n_tab: i32 = 0,
    /// Registers allocated so far.
    n_mem: i32 = 0,
    /// Table of an index on an expression, or minus the base register
    /// of a CHECK constraint.
    i_self_tab: i32 = 0,
    /// pIdxEpr: expressions of indexes the query uses.
    idx_epr: ?*IndexedExpr = null,
    /// pIdxPartExpr: columns that the WHERE terms of a partial index the
    /// query uses fix to constant values.
    idx_part_expr: ?*IndexedExpr = null,
    /// Nested SELECTs and views.
    n_nest_sel: i32 = 0,
    /// Minus the number of labels made.
    n_label: i32 = 0,
    /// Addresses of the labels, by -label-1.
    labels: std.ArrayList(i32) = .empty,
    const_expr: ?*ExprList = null,
    /// Databases needing a write transaction or a schema check.
    write_mask: u32 = 0,
    cookie_mask: u32 = 0,
    /// Most arguments of xUpdate/xFilter.
    n_max_arg: i32 = 0,
    /// Main Parse of a trigger program, or null.
    toplevel: ?*Parse = null,
    trigger_tab: ?*Table = null,
    /// The trigger programs coded for the statement (top-level Parse
    /// only), a list of trigger.TriggerPrg.
    trigger_prg: ?*TriggerPrg = null,
    temp_regs: [8]Reg = @splat(.none),
    /// The temporary registers taken with temp() and tempRange() and not
    /// yet given back, in the order taken (see TempScope).
    live_temps: std.ArrayListUnmanaged(TempSpan) = .empty,
    outer_parse: ?*Parse = null,
    name_token: Token = .{},
    oldmask: u32 = 0,
    newmask: u32 = 0,
    /// The innermost EXPLAIN QUERY PLAN node.
    addr_explain: i32 = 0,
    u1: union { cr: CreateState, d: struct { returning: ?*Returning = null } } = .{ .cr = .{} },

    // Reset for each recursion.
    last_token: Token = .{},
    /// Number of '?' variables so far.
    n_var: YnVar = 0,
    /// Names of named variables and their numbers.
    vlist: std.ArrayList(VListEntry) = .empty,
    explain: Explain = .none,
    /// pReprepare: the statement being compiled again, whose bound values
    /// the planner may use (aux.getBoundValue()).
    reprepare: ?*Vdbe = null,
    e_parse_mode: ParseMode = .normal,
    /// The trigger or view the authorizer is told code is made for
    /// (zAuthContext; see auth.zig).
    auth_context: ?[*:0]const u8 = null,
    /// Expression tree height of the current sub-select.
    n_height: i32 = 0,
    /// SQL text after the last statement parsed.
    tail: []const u8 = "",
    new_table: ?*Table = null,
    new_index: ?*Index = null,
    /// ASC or DESC of the INTEGER PRIMARY KEY.
    i_pk_sort_order: u8 = 0,
    /// The statement has IF NOT EXISTS.
    if_not_exists: bool = false,
    new_trigger: ?*Trigger = null,
    with: ?*With = null,
    /// The rename-token map built in rename mode (pRename; see alter.zig).
    rename: ?*RenameToken = null,
    /// The argument of CREATE VIRTUAL TABLE being parsed (sArg).
    s_arg: Token = .{},
    /// Virtual tables that need an OP_VBegin (apVtabLock); top-level
    /// Parse only.
    vtab_lock: std.ArrayList(*Table) = .empty,
    /// The table locks the statement takes once its transactions are
    /// open (aTableLock, see build.tableLock()); top-level Parse only.
    table_locks: std.ArrayList(TableLock) = .empty,

    pub fn inRenameObject(p: *const Parse) bool {
        return @backingInt(p.e_parse_mode) >= @backingInt(ParseMode.rename);
    }

    pub fn inSpecialParse(p: *const Parse) bool {
        return p.e_parse_mode != .normal;
    }

    pub fn inDeclareVtab(p: *const Parse) bool {
        return p.e_parse_mode == .declare_vtab;
    }

    /// A new register (++pParse->nMem).
    pub fn newReg(p: *Parse) Reg {
        p.n_mem += 1;
        return .from(p.n_mem);
    }

    /// The first of `n` new registers in a row.
    pub fn newRegs(p: *Parse, n: anytype) Reg {
        const first = p.nextReg();
        p.n_mem += @as(i32, @intCast(n));
        return first;
    }

    /// The register newReg() would return next, without taking it.
    pub fn nextReg(p: *const Parse) Reg {
        return .from(p.n_mem + 1);
    }

    /// `n` registers in a row taken as temporaries, from `reg`.
    const TempSpan = struct { reg: Reg, n: i32 };

    /// The temporary registers taken while it is open: end() gives them
    /// all back for reuse.
    ///
    ///     const temps = p.tempScope();
    ///     defer temps.end(p);
    ///
    /// A register taken with no scope open is never given back. Scopes
    /// nest; a function that returns a temporary to its caller (as
    /// expr_code.codeTemp() does) opens none around it, so that the
    /// register belongs to the scope of the caller.
    pub const TempScope = struct {
        mark: usize,

        pub fn end(s: TempScope, p: *Parse) void {
            std.debug.assert(s.mark <= p.live_temps.items.len);
            while (p.live_temps.items.len > s.mark) p.poolGive(p.live_temps.pop().?);
        }
    };

    pub fn tempScope(p: *const Parse) TempScope {
        return .{ .mark = p.live_temps.items.len };
    }

    /// A register for a value that is not needed past the end of the
    /// innermost open TempScope.
    pub fn temp(p: *Parse) Reg {
        const reg = p.poolTake();
        p.trackTemp(.{ .reg = reg, .n = 1 });
        return reg;
    }

    /// The first of `n` such registers in a row (`.none` if `n` is zero).
    pub fn tempRange(p: *Parse, n: anytype) Reg {
        const n_reg: i32 = @intCast(n);
        if (n_reg == 0) return .none;
        if (n_reg == 1) return p.temp();
        const reg = p.poolTakeRange(n_reg);
        p.trackTemp(.{ .reg = reg, .n = n_reg });
        return reg;
    }

    /// Give back at once `reg`, the temporary taken last, which turned
    /// out not to be needed.
    pub fn tempUnused(p: *Parse, reg: Reg) void {
        const live = p.live_temps.items;
        if (live.len != 0 and live[live.len - 1].reg == reg) p.poolGive(p.live_temps.pop().?);
    }

    /// Port of sqlite3ClearTempRegCache(): no temporary register in use
    /// or free may be reused from here on. After coding a subroutine or
    /// a co-routine, whose registers must not be shared with the code
    /// that runs around its calls.
    pub fn forgetTemps(p: *Parse) void {
        p.n_temp_reg = 0;
        p.n_range_reg = 0;
        for (p.live_temps.items) |*t| t.n = 0;
    }

    /// Without the entry (out of memory) the register is not reused.
    fn trackTemp(p: *Parse, t: TempSpan) void {
        p.live_temps.append(p.arena, t) catch {};
    }

    /// Port of sqlite3GetTempReg(): a free register, or a new one.
    fn poolTake(p: *Parse) Reg {
        if (p.n_temp_reg == 0) return p.newReg();
        p.n_temp_reg -= 1;
        return p.temp_regs[p.n_temp_reg];
    }

    /// Port of sqlite3GetTempRange(), for `n` over 1.
    fn poolTakeRange(p: *Parse, n: i32) Reg {
        if (n > p.n_range_reg) return p.newRegs(n);
        const first = p.i_range_reg;
        p.i_range_reg = first.at(n);
        p.n_range_reg -= n;
        return first;
    }

    /// Port of sqlite3ReleaseTempReg() and sqlite3ReleaseTempRange():
    /// one free register is remembered among 8, a range only if it is
    /// longer than the one remembered.
    fn poolGive(p: *Parse, t: TempSpan) void {
        if (t.n == 1) {
            if (p.n_temp_reg < p.temp_regs.len) {
                p.temp_regs[p.n_temp_reg] = t.reg;
                p.n_temp_reg += 1;
            }
        } else if (t.n > p.n_range_reg) {
            p.n_range_reg = t.n;
            p.i_range_reg = t.reg;
        }
    }

    /// A new cursor (pParse->nTab++).
    pub fn newCursor(p: *Parse) Cursor {
        return p.newCursors(1);
    }

    /// The first of `n` new cursors in a row.
    pub fn newCursors(p: *Parse, n: anytype) Cursor {
        const first = p.nextCursor();
        p.n_tab += @as(i32, @intCast(n));
        return first;
    }

    /// The cursor newCursor() would return next, without taking it.
    pub fn nextCursor(p: *const Parse) Cursor {
        return .from(p.n_tab);
    }
};

/// One entry of the rename-token map (RenameToken): parse-tree element
/// `p` (its address, see alter.key()) was made from token `t`.
pub const RenameToken = struct {
    p: ?*const anyopaque,
    t: Token,
    next: ?*RenameToken,
};

/// An AUTOINCREMENT table written by a statement (AutoincInfo).
pub const AutoincInfo = struct {
    next: ?*AutoincInfo = null,
    tab: *Table,
    i_db: usize,
    /// Register holding the largest rowid.
    reg_ctr: Reg,
};

/// A named variable and its number (VList entry).
pub const VListEntry = struct { name: []const u8, num: YnVar };

/// Sqlite3.flags (SQLITE_* connection flags).
pub const DbFlag = packed struct(u64) {
    WriteSchema: bool = false,
    LegacyFileFmt: bool = false,
    FullColNames: bool = false,
    FullFSync: bool = false,
    CkptFullFSync: bool = false,
    CacheSpill: bool = false,
    ShortColNames: bool = false,
    TrustedSchema: bool = false,
    NullCallback: bool = false,
    IgnoreChecks: bool = false,
    StmtScanStatus: bool = false,
    NoCkptOnClose: bool = false,
    ReverseOrder: bool = false,
    RecTriggers: bool = false,
    ForeignKeys: bool = false,
    AutoIndex: bool = false,
    LoadExtension: bool = false,
    LoadExtFunc: bool = false,
    EnableTrigger: bool = false,
    DeferFKs: bool = false,
    QueryOnly: bool = false,
    CellSizeCk: bool = false,
    Fts3Tokenizer: bool = false,
    EnableQPSG: bool = false,
    TriggerEQP: bool = false,
    ResetDatabase: bool = false,
    LegacyAlter: bool = false,
    NoSchemaError: bool = false,
    Defensive: bool = false,
    DqsDDL: bool = false,
    DqsDML: bool = false,
    EnableView: bool = false,
    CountRows: bool = false,
    CorruptRdOnly: bool = false,
    ReadUncommit: bool = false,
    FkNoAction: bool = false,
    AttachCreate: bool = false,
    AttachWrite: bool = false,
    Comments: bool = false,
    _39: u25 = 0,

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(DbFlag, .{
            .WriteSchema = 0x0000000000000001,
            .LegacyFileFmt = 0x0000000000000002,
            .FullColNames = 0x0000000000000004,
            .FullFSync = 0x0000000000000008,
            .CkptFullFSync = 0x0000000000000010,
            .CacheSpill = 0x0000000000000020,
            .ShortColNames = 0x0000000000000040,
            .TrustedSchema = 0x0000000000000080,
            .NullCallback = 0x0000000000000100,
            .IgnoreChecks = 0x0000000000000200,
            .StmtScanStatus = 0x0000000000000400,
            .NoCkptOnClose = 0x0000000000000800,
            .ReverseOrder = 0x0000000000001000,
            .RecTriggers = 0x0000000000002000,
            .ForeignKeys = 0x0000000000004000,
            .AutoIndex = 0x0000000000008000,
            .LoadExtension = 0x0000000000010000,
            .LoadExtFunc = 0x0000000000020000,
            .EnableTrigger = 0x0000000000040000,
            .DeferFKs = 0x0000000000080000,
            .QueryOnly = 0x0000000000100000,
            .CellSizeCk = 0x0000000000200000,
            .Fts3Tokenizer = 0x0000000000400000,
            .EnableQPSG = 0x0000000000800000,
            .TriggerEQP = 0x0000000001000000,
            .ResetDatabase = 0x0000000002000000,
            .LegacyAlter = 0x0000000004000000,
            .NoSchemaError = 0x0000000008000000,
            .Defensive = 0x0000000010000000,
            .DqsDDL = 0x0000000020000000,
            .DqsDML = 0x0000000040000000,
            .EnableView = 0x0000000080000000,
            .CountRows = 0x0000000100000000,
            .CorruptRdOnly = 0x0000000200000000,
            .ReadUncommit = 0x0000000400000000,
            .FkNoAction = 0x0000000800000000,
            .AttachCreate = 0x0000001000000000,
            .AttachWrite = 0x0000002000000000,
            .Comments = 0x0000004000000000,
        });
    }
};

/// Query optimizations that Sqlite3.db_opt_flags can disable (SQLITE_*).
pub const OPT = struct {
    pub const QueryFlattener: u32 = 0x00000001;
    pub const WindowFunc: u32 = 0x00000002;
    pub const GroupByOrder: u32 = 0x00000004;
    pub const FactorOutConst: u32 = 0x00000008;
    pub const DistinctOpt: u32 = 0x00000010;
    pub const CoverIdxScan: u32 = 0x00000020;
    pub const OrderByIdxJoin: u32 = 0x00000040;
    pub const Transitive: u32 = 0x00000080;
    pub const OmitNoopJoin: u32 = 0x00000100;
    pub const CountOfView: u32 = 0x00000200;
    pub const CursorHints: u32 = 0x00000400;
    pub const PushDown: u32 = 0x00001000;
    pub const SimplifyJoin: u32 = 0x00002000;
    pub const SkipScan: u32 = 0x00004000;
    pub const PropagateConst: u32 = 0x00008000;
    pub const MinMaxOpt: u32 = 0x00010000;
    pub const SeekScan: u32 = 0x00020000;
    pub const OmitOrderBy: u32 = 0x00040000;
    pub const BloomFilter: u32 = 0x00080000;
    pub const BalancedMerge: u32 = 0x00200000;
    pub const ReleaseReg: u32 = 0x00400000;
    pub const FlttnUnionAll: u32 = 0x00800000;
    pub const IndexedExpr: u32 = 0x01000000;
    pub const Coroutines: u32 = 0x02000000;
    pub const NullUnusedCols: u32 = 0x04000000;
    pub const OnePass: u32 = 0x08000000;
    pub const OrderBySubq: u32 = 0x10000000;
    pub const StarQuery: u32 = 0x20000000;
    pub const ExistsToJoin: u32 = 0x40000000;
    pub const UnionLimit: u32 = 0x80000000;
};

/// Sqlite3.m_db_flags (DBFLAG_*).
pub const DBFLAG = packed struct(u32) {
    SchemaChange: bool = false,
    PreferBuiltin: bool = false,
    Vacuum: bool = false,
    VacuumInto: bool = false,
    SchemaKnownOk: bool = false,
    InternalFunc: bool = false,
    EncodingFixed: bool = false,
    _7: u25 = 0,

    const ops = flags.Ops(@This());
    pub const int = ops.int;
    pub const fromInt = ops.fromInt;
    pub const intersects = ops.intersects;
    pub const contains = ops.contains;
    pub const isEmpty = ops.isEmpty;
    pub const with = ops.with;
    pub const without = ops.without;
    pub const only = ops.only;
    pub const set = ops.set;
    pub const clear = ops.clear;

    comptime {
        flags.checkBits(DBFLAG, .{
            .SchemaChange = 0x00000001,
            .PreferBuiltin = 0x00000002,
            .Vacuum = 0x00000004,
            .VacuumInto = 0x00000008,
            .SchemaKnownOk = 0x00000010,
            .InternalFunc = 0x00000020,
            .EncodingFixed = 0x00000040,
        });
    }
};

/// sqlite3.init: state while reading the schema.
pub const InitState = struct {
    /// Root page of the object being read.
    new_tnum: Pgno = 0,
    /// Database whose schema is being read.
    i_db: u8 = 0,
    /// Reading the schema (sqlite_schema rows are parsed).
    busy: bool = false,
    /// C: init.busy==2, the schema is read again by an ALTER TABLE
    /// (sqlite3InitOne() with INITFLAG_AlterAdd's bits), which reports
    /// unknown internal functions.
    alter: bool = false,
    orphan_trigger: bool = false,
    imposter_table: u2 = 0,
    reopen_memdb: bool = false,
    /// azInit: object type, name and table, for error messages.
    az_init: [3][]const u8 = .{ "", "", "" },
};

const Vdbe = @import("../vdbe/vdbe_int.zig").Vdbe;
const TriggerPrg = @import("trigger.zig").TriggerPrg;
const Mem = @import("../vdbe/vdbe_int.zig").Mem;

/// Root page of sqlite_schema.
pub const SCHEMA_ROOT: Pgno = 1;
pub const LEGACY_SCHEMA_TABLE = "sqlite_master";
pub const LEGACY_TEMP_SCHEMA_TABLE = "sqlite_temp_master";
pub const PREFERRED_SCHEMA_TABLE = "sqlite_schema";
pub const PREFERRED_TEMP_SCHEMA_TABLE = "sqlite_temp_schema";

/// SCHEMA_TABLE(): the name of the schema table of database `i_db`.
pub fn schemaTable(i_db: usize) [:0]const u8 {
    return if (i_db == 1) LEGACY_TEMP_SCHEMA_TABLE else LEGACY_SCHEMA_TABLE;
}

/// SQLITE_MAX_FILE_FORMAT.
pub const MAX_FILE_FORMAT = 4;
/// SQLITE_DEFAULT_CACHE_SIZE.
pub const DEFAULT_CACHE_SIZE = -2000;

/// SQLITE_MAX_DB: as a database index, every database.
pub const MAX_DB: i32 = 10 + 2;

/// A busy handler (struct BusyHandler).
pub const BusyHandler = struct {
    /// Called with the number of prior calls; nonzero means retry
    /// (xBusyHandler).
    func: ?Fn = null,
    arg: ?*anyopaque = null,
    /// Calls so far, or -1 once the handler gave up (nBusy).
    n_busy: i32 = 0,

    /// The busy callback of sqlite3_busy_handler().
    pub const Fn = *const fn (arg: ?*anyopaque, count: i32) i32;
};

/// A WAL hook (sqlite3_wal_hook()): called after a commit with the
/// database name and the frames in its WAL.
pub const WalCallback = *const fn (arg: ?*anyopaque, db: *Sqlite3, name: [:0]const u8, n_frame: i32) i32;

/// One attached database (Db): aDb[0] is "main", aDb[1] "temp".
pub const Db = struct {
    name: [:0]const u8,
    bt: ?*Btree = null,
    safety_level: u8 = 3,
    sync_set: bool = false,
    schema: *Schema,
    /// The schema is the one of the b-tree's shared cache
    /// (sqlite3SchemaGet() of a sharable Btree): other connections use it
    /// too, and the last to close the b-tree frees it.
    shared: bool = false,
};

/// A free lookaside slot (LookasideSlot).
pub const LookasideSlot = struct {
    next: ?*LookasideSlot,
};

/// The lookaside memory of a connection (Lookaside): one block cut into
/// slots of `sz_true` bytes, then smaller ones of LOOKASIDE_SMALL bytes
/// from `middle` on. See malloc.zig.
pub const Lookaside = struct {
    /// Slots are handed out only while this is zero (bDisable).
    b_disable: u32 = 1,
    /// Size of each slot, or 0 while disabled (sz).
    sz: u16 = 0,
    /// Size of each slot, even while disabled (szTrue).
    sz_true: u16 = 0,
    /// The block came from malloc() (bMalloced).
    b_malloced: bool = false,
    /// Slots in all (nSlot).
    n_slot: u32 = 0,
    /// Hits, misses for size and misses with every slot taken (anStat).
    an_stat: [3]u32 = .{ 0, 0, 0 },
    /// Slots never used (pInit), and freed ones (pFree).
    init: ?*LookasideSlot = null,
    free: ?*LookasideSlot = null,
    /// The same for the small slots (pSmallInit, pSmallFree).
    small_init: ?*LookasideSlot = null,
    small_free: ?*LookasideSlot = null,
    /// Addresses of the block, its small slots and its end (pStart,
    /// pMiddle, pEnd; pTrueEnd is pEnd).
    start: usize = 0,
    middle: usize = 0,
    end: usize = 0,
};

/// Sqlite3.m_trace bits (SQLITE_TRACE_*).
pub const TRACE = struct {
    pub const STMT: u8 = 0x01;
    pub const PROFILE: u8 = 0x02;
    pub const ROW: u8 = 0x04;
    pub const CLOSE: u8 = 0x08;
    /// sqlite3_trace() (SQLITE_TRACE_LEGACY), sqlite3_profile()
    /// (SQLITE_TRACE_XPROFILE).
    pub const LEGACY: u8 = 0x40;
    pub const XPROFILE: u8 = 0x80;
    pub const NONLEGACY_MASK: u8 = 0x0f;
};

/// A database connection (sqlite3).
pub const Sqlite3 = struct {
    /// The memory of the connection: sqlite3DbMalloc*() and
    /// sqlite3DbFree(), through `lookaside` (malloc.dbAllocator()).
    gpa: Allocator,
    lookaside: Lookaside = .{},
    /// The VFS of the connection's files, also used for ephemeral tables.
    vfs: ?@import("xqlite_vfs").vfs.Vfs = null,
    /// The flags the connection was opened with (openFlags), which ATTACH
    /// starts from.
    open_flags: @import("main.zig").OpenFlags = .{},
    /// The databases: main, temp, then the attached ones (aDb, nDb). The
    /// names of attached databases are owned (from gpa).
    dbs: std.ArrayList(Db) = .empty,
    /// How many of `dbs` are in shared cache (Db.shared): zero is
    /// db->noSharedCache, checked on every C API call.
    n_shared: u8 = 0,
    flags: DbFlag = .{
        .ShortColNames = true,
        .EnableTrigger = true,
        .EnableView = true,
        .CacheSpill = true,
        .TrustedSchema = true,
        .DqsDML = true,
        .DqsDDL = true,
        .AutoIndex = true,
        .Comments = true,
        .AttachCreate = true,
        .AttachWrite = true,
    },
    m_db_flags: DBFLAG = .{},
    /// Text encoding (SQLITE_UTF8 = 1).
    enc: u8 = 1,
    limits: std.enums.EnumArray(Limit, i32) = Limit.defaults,
    init: InitState = .{},
    /// Statements currently running, and those that write.
    n_vdbe_active: i32 = 0,
    n_vdbe_write: i32 = 0,
    /// Autocommit mode: no BEGIN is in effect.
    auto_commit: bool = true,
    /// Rows changed by the last statement, and in total.
    n_change: i64 = 0,
    n_total_change: i64 = 0,
    last_rowid: i64 = 0,
    err_code: i32 = RC.OK,
    /// Offset in the statement of the token an error is about, or -1
    /// (sqlite3_error_offset). -2 while an error message is formatted.
    err_byte_offset: i32 = -1,
    /// The OS error of the last CANTOPEN or IOERR (iSysErrno,
    /// sqlite3_system_errno()).
    sys_errno: i32 = 0,
    /// Errors are not recorded while this is nonzero.
    suppress_err: u8 = 0,
    is_interrupted: std.atomic.Value(bool) = .init(false),
    /// Optimizations turned off (SQLITE_TESTCTRL_OPTIMIZATIONS); see OPT.
    db_opt_flags: u32 = 0,
    /// The innermost Parse running on this connection.
    parse: ?*Parse = null,
    /// Prepared statements of the connection.
    vdbe: ?*Vdbe = null,
    n_vdbe_read: i32 = 0,
    n_vdbe_exec: i32 = 0,
    /// Open statement transactions and savepoints.
    n_statement: i32 = 0,
    n_savepoint: i32 = 0,
    /// The open SAVEPOINTs, innermost first (pSavepoint).
    savepoint: ?*Savepoint = null,
    /// The outermost savepoint started the transaction (a SAVEPOINT
    /// outside BEGIN): releasing it commits.
    is_transaction_savepoint: bool = false,
    /// Outstanding deferred foreign key violations.
    n_deferred_cons: i64 = 0,
    n_deferred_imm_cons: i64 = 0,
    /// The last error message.
    err: ?*Mem = null,
    /// What it is (ErrorState), if known.
    err_state: ?ErrorState = null,
    /// Applied to result codes (0xff without extended codes).
    err_mask: i32 = 0xff,
    /// Significant digits when REAL values become text.
    n_fp_digit: u8 = 17,
    malloc_failed: bool = false,
    /// Application-defined functions (aFunc), keyed by name; each entry
    /// heads a FuncDef.next list. Freed by callback.freeFunctions().
    funcs: NameMap(*FuncDef) = .empty,
    /// Collations defined on the connection (see coll.zig).
    colls: NameMap(*CollSeq) = .empty,
    /// PMAs the sorters of the connection wrote, for tests that check
    /// that a sort spilled (C has no such counter; tests only).
    n_pma_written: if (@import("builtin").is_test) u64 else void = if (@import("builtin").is_test) 0 else {},
    /// Chunks the queues of recursive CTEs wrote to their temporary files
    /// (vdbe/queue.zig; tests only).
    n_queue_spilled: if (@import("builtin").is_test) u64 else void = if (@import("builtin").is_test) 0 else {},
    /// Page size for new databases, as set by PRAGMA page_size.
    next_pagesize: u32 = 0,
    /// Schema resets are deferred while this is nonzero.
    n_schema_lock: u32 = 0,
    /// PRAGMA temp_store: 0 default, 1 file, 2 memory.
    temp_store: u8 = 0,
    /// PRAGMA locking_mode without a schema: exclusive (true) or normal,
    /// for the databases attached from now on (dfltLockMode).
    dflt_lock_mode: bool = false,
    /// PRAGMA mmap_size without a schema: the memory map size of the
    /// databases attached from now on (szMmap). Set from the global
    /// default when the connection opens.
    sz_mmap: i64 = 0,
    /// PRAGMA auto_vacuum for databases yet to be created, or -1.
    next_autovac: i8 = -1,
    /// PRAGMA busy_timeout, in milliseconds (busyTimeout).
    busy_timeout: i32 = 0,
    /// The busy handler (busyHandler).
    busy_handler: BusyHandler = .{},
    /// The WAL hook (xWalCallback and pWalArg).
    wal_callback: ?WalCallback = null,
    wal_arg: ?*anyopaque = null,
    /// PRAGMA analysis_limit.
    n_analysis_limit: i32 = 0,
    /// OP_SqlExec statements running (nSqlExec).
    n_sql_exec: i32 = 0,
    /// Registered virtual table modules (aModule).
    modules: NameMap(*Module) = .empty,
    /// Context of the virtual table constructor running (pVtabCtx).
    vtab_ctx: ?*@import("vtab.zig").VtabCtx = null,
    /// Virtual tables with an open transaction (aVTrans, nVTrans):
    /// `a_vtrans` holds room for a multiple of 5. It is null while xSync
    /// methods run (sqlite3VtabInSync()).
    a_vtrans: ?[]*VTable = null,
    n_vtrans: usize = 0,
    /// VTables to disconnect at the next opportunity (pDisconnect).
    disconnect: ?*VTable = null,
    /// The ON CONFLICT mode of the running xUpdate (vtabOnConflict).
    vtab_on_conflict: OE = .None,
    /// OP_VDestroy calls running (nVDestroy).
    n_vdestroy: i32 = 0,
    /// xqlite: the SQL dialect of the connection and the state of its
    /// semantic hooks (src/dialect/dialect.zig). No C counterpart.
    xq: @import("../dialect/dialect.zig").ConnState = .{},
    /// xqlite: compile the origin of each result column (database,
    /// table, column) into the statement, as SQLITE_ENABLE_COLUMN_METADATA
    /// does in C. Set only while sqlite3_column_table_name() and friends
    /// recompile a statement (see prepare.columnMetadata()).
    col_metadata: bool = false,
    /// The commit, rollback and update hooks and the progress handler
    /// (xCommitCallback, xRollbackCallback, xUpdateCallback, xProgress,
    /// nProgressOps), set by the C ABI (sqlite3_commit_hook() ...).
    commit_hook: ?*const fn (arg: ?*anyopaque) i32 = null,
    commit_arg: ?*anyopaque = null,
    rollback_hook: ?*const fn (arg: ?*anyopaque) void = null,
    rollback_arg: ?*anyopaque = null,
    /// `op` is SQLITE_INSERT, SQLITE_UPDATE or SQLITE_DELETE.
    update_hook: ?*const fn (arg: ?*anyopaque, op: i32, db_name: [:0]const u8, table: [:0]const u8, rowid: i64) void = null,
    update_arg: ?*anyopaque = null,
    /// Nonzero from the handler interrupts the statement.
    progress: ?*const fn (arg: ?*anyopaque) i32 = null,
    progress_arg: ?*anyopaque = null,
    n_progress_ops: u32 = 0,
    /// The trace callbacks (mTrace, trace.xV2, trace.xLegacy, pTraceArg,
    /// xProfile, pProfileArg), set by the C ABI: `m_trace` holds the
    /// TRACE bits of the events traced.
    m_trace: u8 = 0,
    /// SQLITE_TRACE_STMT, PROFILE, ROW and CLOSE: `p` is the statement
    /// (the connection for CLOSE), `x` the SQL text or the nanoseconds.
    trace_v2: ?*const fn (mask: u32, arg: ?*anyopaque, p: ?*anyopaque, x: ?*anyopaque) i32 = null,
    /// sqlite3_trace(): `v` is the statement, `sql` its SQL (or the
    /// comment of a trigger), to be expanded with its parameters.
    trace_legacy: ?*const fn (arg: ?*anyopaque, v: *anyopaque, sql: [*:0]const u8) void = null,
    trace_arg: ?*anyopaque = null,
    /// sqlite3_profile().
    profile: ?*const fn (arg: ?*anyopaque, sql: [*:0]const u8, ns: u64) void = null,
    profile_arg: ?*anyopaque = null,
    /// Called to define a collation that is not (xCollNeeded,
    /// pCollNeededArg).
    coll_needed: ?*const fn (arg: ?*anyopaque, db: *Sqlite3, name: [:0]const u8) void = null,
    coll_needed_arg: ?*anyopaque = null,
    /// xqlite: the SQLITE_FCNTL_PRAGMA file control of database `i_db`
    /// (sqlite3_file_control()), which only files of a C VFS answer; the
    /// C ABI sets it. Returns the VFS's result code, with its text (a
    /// result or an error message) copied with `a` into `out`.
    fcntl_pragma: ?*const fn (db: *Sqlite3, i_db: usize, name: [:0]const u8, arg: ?[:0]const u8, a: std.mem.Allocator, out: *?[:0]u8) i32 = null,
    /// How many free pages a full auto-vacuum commit of database `name`
    /// gives back (xAutovacPages, pAutovacPagesArg).
    autovac_pages: ?*const fn (arg: ?*anyopaque, name: [:0]const u8, n_orig: u32, n_free: u32, page_size: u32) u32 = null,
    autovac_pages_arg: ?*anyopaque = null,
    /// The authorizer (xAuth, pAuthArg; see auth.zig).
    auth: ?@import("auth.zig").Callback = null,
    auth_arg: ?*anyopaque = null,
    /// xqlite: the state the C ABI (src/capi) keeps for a connection it
    /// opened (hooks, C callbacks, filenames); the engine never reads it.
    capi: ?*anyopaque = null,
    /// xqlite: carray() is found as an eponymous virtual table (what
    /// SQLITE_ENABLE_CARRAY compiles in; src/ext/carray.zig). The C ABI
    /// turns it on, as it has sqlite3_carray_bind().
    enable_carray: bool = false,

    pub fn limit(db: *const Sqlite3, l: Limit) i32 {
        return db.limits.get(l);
    }

    /// sqlite3OomFault(): record an allocation failure.
    pub fn oomFault(db: *Sqlite3) void {
        @import("malloc.zig").oomFault(db);
    }

    /// The pager settings of a database at `level`, with the connection's
    /// PAGER_FULLFSYNC, PAGER_CKPT_FULLFSYNC and PAGER_CACHESPILL flags
    /// (C: `level | (db->flags & PAGER_FLAGS_MASK)`).
    pub fn pagerFlags(db: *const Sqlite3, level: Pager.Synchronous) Pager.Flags {
        return .{ .level = level, .full_fsync = db.flags.FullFSync, .ckpt_full_fsync = db.flags.CkptFullFSync, .cache_spill = db.flags.CacheSpill };
    }

    /// OptimizationDisabled().
    pub fn optDisabled(db: *const Sqlite3, mask: u32) bool {
        return db.db_opt_flags & mask != 0;
    }
};

const Btree = @import("xqlite_storage").btree.Btree;
const Pager = @import("xqlite_storage").pager;

test "errorCode() and codeError() are inverse for every error" {
    inline for (@typeInfo(Error).error_set.error_names.?) |name| {
        const err = @field(anyerror, name);
        const rc = errorCode(err);
        try std.testing.expect(rc != RC.OK);
        try std.testing.expectEqual(@as(Error, err), codeError(rc));
        try std.testing.expectEqual(rc, resultCode(err, RC.OK));
    }
}

test "resultCode() keeps every extended code through its error" {
    // Every primary code, the non-error codes, and extended codes with
    // and without errors of their own.
    var codes: std.ArrayList(i32) = .empty;
    defer codes.deinit(std.testing.allocator);
    for (1..29) |p| try codes.append(std.testing.allocator, @intCast(p));
    inline for (comptime std.meta.declarations(RC)) |name| {
        try codes.append(std.testing.allocator, @field(RC, name));
    }
    for ([_]i32{
        RC.NOTICE | (1 << 8), // NOTICE_RECOVER_WAL
        RC.WARNING | (1 << 8), // WARNING_AUTOINDEX
        RC.AUTH | (1 << 8), // AUTH_USER
        RC.OK | (1 << 8), // OK_LOAD_PERMANENTLY
        0x7f, // unknown
    }) |c| try codes.append(std.testing.allocator, c);
    for (codes.items) |rc| {
        if (rc == RC.OK) continue;
        const err = codeError(rc);
        // The code survives when it is recorded next to its error ...
        try std.testing.expectEqual(rc, resultCode(err, rc));
        // ... and the error alone gives the primary code (or the code
        // itself, if it has an error of its own), else SQLITE_ERROR.
        const alone = errorCode(err);
        try std.testing.expect(alone == rc or alone == rc & 0xff or alone == RC.ERROR);
    }
    try std.testing.expectEqual(error.Constraint, codeError(RC.CONSTRAINT_UNIQUE));
    try std.testing.expectEqual(error.BusySnapshot, codeError(RC.BUSY_SNAPSHOT));
    try std.testing.expectEqual(error.Busy, codeError(RC.BUSY_TIMEOUT));
    try std.testing.expectEqual(error.Error, codeError(RC.ROW));
    try std.testing.expectEqual(error.Error, codeError(RC.ERROR_MISSING_COLLSEQ));
    try std.testing.expectEqual(RC.ERROR_MISSING_COLLSEQ, resultCode(error.Error, RC.ERROR_MISSING_COLLSEQ));
    try std.testing.expectEqual(RC.ROW, resultCode(error.Error, RC.ROW));
    try std.testing.expectEqual(RC.CORRUPT_INDEX, resultCode(error.Corrupt, RC.CORRUPT_INDEX));
    try std.testing.expectEqual(RC.IOERR_WRITE, resultCode(error.IoErr, RC.IOERR_WRITE));
    // A recorded code of another error is not taken.
    try std.testing.expectEqual(RC.BUSY, resultCode(error.Busy, RC.CONSTRAINT_UNIQUE));
    try std.testing.expectEqual(RC.BUSY, resultCode(error.Busy, RC.BUSY_SNAPSHOT));
    try std.testing.expectEqual(RC.IOERR_SHORT_READ, resultCode(error.ShortRead, RC.IOERR));
    try std.testing.expectEqual(RC.NOMEM, resultCode(error.OutOfMemory, RC.ERROR));
    try check(RC.OK);
    try std.testing.expectError(error.Constraint, check(RC.CONSTRAINT_FOREIGNKEY));
}

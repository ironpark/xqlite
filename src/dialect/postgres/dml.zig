//! MERGE and the data-modifying statements of WITH, which SQLite has
//! not: made of statements of the dialect that run one after the other
//! when the statement runs (rows.zig: OP_SqlExec's 0x0008, in the
//! statement's own transaction, so that an error undoes them all), each
//! compiled then, and the statement's own query, compiled now, reading
//! the rows they keep (the table-valued function of rows.zig).
//!
//! MERGE INTO t [AS a] USING source [AS s] ON cond WHEN ... [RETURNING ...]
//!
//!  1. The join, into a slot (Kind.join): for each pair of rows (and each
//!     row of either without the other: a FULL JOIN when a WHEN NOT
//!     MATCHED BY SOURCE is there, else a RIGHT JOIN of the target and
//!     the source when a WHEN NOT MATCHED is, else an inner join), the
//!     target's rowid, the WHEN clause it takes (the first whose
//!     condition holds, as a CASE: conditions read the rows as the join
//!     sees them), and the source's columns;
//!  2. a target's row that two rows of the join would change: 21000
//!     (Kind.twice);
//!  3. for each WHEN clause, in order, a statement doing its action to
//!     the rows of the join that take it (Kind.action): an UPDATE ...
//!     FROM the join's rows (as the source's name, its columns the
//!     source's) of the target's rows by rowid, a DELETE of them, an
//!     INSERT ... SELECT of the clause's values from the join's rows
//!     (a DEFAULT among them: the column left out; DEFAULT VALUES: once
//!     per row). Each has the constraints, defaults, identities and store
//!     conversions of its statement. Their changes are MERGE's count;
//!  4. RETURNING: each of these statements returns the target's columns
//!     of each row it changed (a DELETE's as they were), kept with the
//!     action and the row of the join it comes from; the statement's
//!     query reads them, joined to the join's rows (the source's
//!     columns), in the order of the join. merge_action() is the
//!     action's column (parser.zig).
//!
//!  A view as the target (an automatically updatable one: View) is read
//!  as its query with its table's rowid, and its table written; an
//!  UPDATE's values are computed first, in a step of their own
//!  (viewUpdate()). EXPLAIN shows each step's plan (Plan.explain()).
//!
//! WITH d AS (INSERT | UPDATE | DELETE ... [RETURNING ...]) ... statement
//!
//!  Each data-modifying statement runs before the statement, in order,
//!  under the WITH queries before it (the text of each, a data-modifying
//!  one as the query of what it returned), and keeps the target's columns
//!  of the rows it returns; its query (the CTE's) is its RETURNING list
//!  over them. Unlike PostgreSQL, where the statements and the query all
//!  see the database as it was before the statement, each sees what the
//!  ones before it did.

const std = @import("std");
const tree = @import("../../ir/tree.zig");
const int = @import("../../sql/sqlite_int.zig");
const build = @import("../../sql/build.zig");
const prepare = @import("../../sql/prepare.zig");
const select_mod = @import("../../sql/select.zig");
const main_mod = @import("../../sql/main.zig");
const typing = @import("../../sql/typing.zig");
const types = @import("../../sql/types.zig");
const util = @import("../../sql/util.zig");
const expr_mod = @import("../../sql/expr.zig");
const catalog = @import("../../catalog/catalog.zig");
const aux = @import("../../vdbe/aux.zig");
const lower = @import("../../ir/lower.zig");
const callback = @import("../../sql/callback.zig");
const Quoted = @import("../dialect.zig").Quoted('"');
const parser = @import("parser.zig");
const rows = @import("rows.zig");
const viewdml = @import("viewdml.zig");
const view_dml = @import("../../sql/view_dml.zig");
const View = view_dml.View;

const Parser = parser.Parser;
const Error = parser.Error;
const Name = tree.Name;
const Allocator = std.mem.Allocator;

// ============================================================ the tree

pub const Merge = struct {
    /// What the statement is: a MERGE, or an UPDATE or DELETE run as one
    /// (fromReturning()).
    as: @import("../../sql/command.zig").Verb = .merge,
    with: ?*tree.With = null,
    /// `WITH ...` as written before MERGE, or "".
    with_text: []const u8 = "",
    /// The target, resolved, and as written.
    target: tree.QName,
    target_text: []const u8,
    /// The target's alias, else its name.
    alias: []const u8,
    alias_given: bool = false,
    source: tree.FromItem,
    /// The source as written, with its alias.
    source_text: []const u8,
    /// The name its columns are qualified with ("" for a subquery of no
    /// alias).
    source_alias: []const u8,
    on_text: []const u8,
    clauses: []const Clause = &.{},
    returning: []tree.ResultCol = &.{},
    returning_pos: u32 = 0,
    pos: u32,
};

pub const Clause = struct {
    kind: enum { matched, not_matched, by_source },
    cond_text: ?[]const u8 = null,
    action: union(enum) {
        nothing,
        delete,
        /// The SET list as written.
        update: []const u8,
        insert: Insert,
    },
    /// The SET list read (the columns of a view: viewChecks()).
    sets: []tree.SetItem = &.{},
    pos: u32,
};

pub const Insert = struct {
    cols: []Name = &.{},
    /// OVERRIDING ... VALUE as written, or "".
    overriding: []const u8 = "",
    /// Null for DEFAULT VALUES.
    values: ?[]const Value = null,
};

pub const Value = struct { text: []const u8, default: bool };

/// The query a data-modifying CTE stands for until dml.zig replaces it.
pub fn placeholder(a: Allocator, pos: u32) error{OutOfMemory}!*tree.Select {
    const cols = try a.alloc(tree.ResultCol, 1);
    cols[0] = .{ .expr = .{ .e = try tree.expr(a, pos, pos, .null) } };
    return selectOf(a, cols, &.{}, pos);
}

fn selectOf(a: Allocator, cols: []tree.ResultCol, from: []tree.FromItem, pos: u32) error{OutOfMemory}!*tree.Select {
    const c = try tree.new(a, tree.Core, .{ .cols = cols, .from = from, .pos = pos });
    return tree.new(a, tree.Select, .{ .body = try tree.new(a, tree.Body, .{ .core = c }), .pos = pos });
}

// ============================================================== plans

/// The steps a statement runs before its query, and the slots it frees
/// after it.
pub const Plan = struct {
    steps: std.ArrayList(rows.Step) = .empty,
    slots: std.ArrayList(u32) = .empty,
    /// The databases (by index) the steps write.
    write_mask: u32 = 0,
    /// The statement counts the changes of the steps (MERGE).
    counts: bool = false,

    pub fn active(plan: *const Plan) bool {
        return plan.steps.items.len > 0;
    }

    fn slot(plan: *Plan, a: Allocator, db: *int.Sqlite3) Error!u32 {
        const id = try rows.newSlot(db);
        try plan.slots.append(a, id);
        try plan.steps.append(a, .{ .kind = .clear, .a = id });
        return id;
    }

    /// Code the steps, before the statement's query.
    pub fn begin(plan: *Plan, p: *int.Parse) Error!void {
        const v = build.getVdbe(p) orelse return error.OutOfMemory;
        for (0..p.db.dbs.items.len) |i| if (plan.write_mask & (@as(u32, 1) << @intCast(i)) != 0) build.beginWriteOperation(p, true, i);
        main_mod.mayAbort(p);
        _ = aux.emitStr(v, .SqlExec, .{0x0008}, try rows.encode(p.arena, plan.steps.items));
        if (plan.counts) aux.countChanges(v);
    }

    /// EXPLAIN of the statement: the plan of each step's statement, under
    /// a line naming the step, before the plan of the statement's query.
    /// The steps do not run.
    pub fn explain(plan: *Plan, ps: *Parser) Error!void {
        const p = ps.p.?;
        const v = build.getVdbe(p) orelse return error.OutOfMemory;
        for (plan.steps.items) |s| {
            if (s.label.len == 0) continue;
            const this = v.nOp();
            _ = aux.emit4(v, .Explain, .{this}, .{ .z = try v.alloc().dupeSentinel(u8, s.label, 0) });
            rows.explainInto(p, s.sql, this) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.Failed => {
                    ps.err_in_parse = true;
                    return error.ParseFailed;
                },
            };
        }
    }

    /// Code the freeing of the slots, after the statement's query.
    pub fn end(plan: *Plan, p: *int.Parse) Error!void {
        const v = build.getVdbe(p) orelse return error.OutOfMemory;
        var free: std.ArrayList(rows.Step) = .empty;
        for (plan.slots.items) |id| try free.append(p.arena, .{ .kind = .free, .a = id });
        _ = aux.emitStr(v, .SqlExec, .{0x0008}, try rows.encode(p.arena, free.items));
    }
};

/// A table's columns, as the rows of the table-valued function have them.
const Target = struct {
    tab: *int.Table,
    i_db: usize,
    cols: []rows.Col,
    /// A view (viewdml.zig), whose columns are `cols`; `i_db` is its
    /// table's.
    view: ?*const View = null,
};

/// The target `q` of a data-modifying statement.
fn target(ps: *Parser, q: tree.QName) Error!Target {
    const p = ps.p.?;
    const a = ps.arena;
    try ps.readSchema();
    const t = build.findTable(p.db, q.name.text, if (q.schema) |s| s.text else null) orelse
        return ps.c.failState(q.name.pos, .of("42P01"), "relation \"{s}\" does not exist", .{q.name.text});
    if (t.isView()) {
        inline for (.{ .insert, .update, .delete }) |op| if (viewdml.hasTrigger(p, t, op)) return ps.unsupported(q.name.pos, "MERGE or a data-modifying WITH of a view with INSTEAD OF triggers");
        // The view's columns as a query reads them.
        const star = try a.alloc(tree.ResultCol, 1);
        star[0] = .{ .star = q.name.pos };
        const from = try a.alloc(tree.FromItem, 1);
        from[0] = .{ .source = .{ .table = q } };
        const cols = try probe(ps, try selectOf(a, star, from, q.name.pos));
        const v = try viewdml.describe(ps, t);
        const i = prepare.schemaToIndex(p.db, if (v.blocked() == null) v.root.schema else t.schema);
        return .{ .tab = t, .i_db = if (i < 0) 0 else @intCast(i), .cols = cols, .view = v };
    }
    if (t.isVirtual()) return ps.unsupported(q.name.pos, "MERGE or a data-modifying WITH of a virtual table");
    const m = catalog.metaOf(p.db, t) catch null;
    const cols = try a.alloc(rows.Col, t.cols.len);
    for (t.cols, cols) |*c, *rc| {
        rc.* = .{ .name = c.name() };
        if (m) |mm| if (mm.column(c.name())) |cm| if (cm.decl_type) |d| {
            rc.spelling = d;
            rc.type = cm.type;
        };
    }
    const i = prepare.schemaToIndex(p.db, t.schema);
    return .{ .tab = t, .i_db = if (i < 0) 0 else @intCast(i), .cols = cols };
}

/// The names and types of the result columns of `s`, lowered and
/// resolved in a Parse of its own (its error the statement's).
pub fn probe(ps: *Parser, s: *tree.Select) Error![]rows.Col {
    const outer = ps.p.?;
    const db = outer.db;
    const a = ps.arena;
    try @import("jtype.zig").statement(ps, .{ .select = s });
    var q: int.Parse = .{ .db = db, .arena = outer.arena, .tail = outer.tail, .outer_parse = outer, .xq_declared = outer.xq_declared };
    try q.xq_param_types.appendSlice(outer.arena, outer.xq_declared);
    defer build.releaseTableRefs(&q);
    const saved_parse = db.parse;
    db.parse = &q;
    defer db.parse = saved_parse;
    var l: lower.Lowerer = .init(&q, ps.c.sql);
    var failed = false;
    const x = l.select(s) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Failed => blk: {
            failed = true;
            break :blk null;
        },
    };
    if (x) |sel| select_mod.selectPrep(&q, sel, null);
    if (db.malloc_failed) return error.OutOfMemory;
    if (failed or q.n_err > 0) {
        const at = db.err_byte_offset;
        util.errorMsgState(outer, null, q.err_state, "{s}", .{q.err_msg orelse "error"});
        db.err_byte_offset = at;
        ps.err_in_parse = true;
        return error.ParseFailed;
    }
    // The parameters' types it found are the statement's.
    for (q.xq_param_types.items, 0..) |ty, i| {
        if (ty == 0) continue;
        if (outer.xq_param_types.items.len <= i) try outer.xq_param_types.appendNTimes(outer.arena, 0, i + 1 - outer.xq_param_types.items.len);
        if (outer.xq_param_types.items[i] == 0) outer.xq_param_types.items[i] = ty;
    }
    // (Of UNION ... the first query names the columns.)
    var first = x.?;
    while (first.prior) |prior| first = prior;
    const list = first.e_list orelse return &.{};
    const out = try a.alloc(rows.Col, list.len());
    for (list.slice(), out, 0..) |*item, *c, i| {
        c.* = .{ .name = if (item.e_name) |n| try a.dupe(u8, n) else "?column?" };
        const e = item.expr orelse continue;
        // (A plain column has no name of its own.)
        if (item.e_name == null and e.op == int.TK.COLUMN) if (e.y.tab) |t| {
            const k: i32 = if (e.i_column >= 0) e.i_column else t.i_pkey;
            if (k >= 0) c.name = try a.dupe(u8, t.cols[@intCast(k)].name());
        };
        const ty = if (first == x.?) e.xq_type else try typing.columnOf(&q, x.?, i);
        if (typing.spelling(db, ty)) |sp| {
            c.spelling = try a.dupe(u8, sp);
            c.type = typing.typeOf(db, ty);
        }
    }
    return out;
}

/// A qualified name of `table` in `text` (of the statement): PostgreSQL's
/// error of a WHEN clause naming the relation it cannot see.
fn noReference(ps: *Parser, text: []const u8, table: []const u8) Error!void {
    const start = @intFromPtr(text.ptr) - @intFromPtr(ps.c.sql.ptr);
    const end = start + text.len;
    const toks = ps.c.src.toks;
    for (toks, 0..) |t, i| {
        if (t.start < start or t.end > end or i + 1 >= toks.len) continue;
        if (t.kind != .word and t.kind != .quoted_ident) continue;
        if (toks[i + 1].kind != .dot or !std.mem.eql(u8, ps.val(t), table)) continue;
        if (i > 0 and toks[i - 1].kind == .dot) continue;
        return ps.failFields(t.start, .of("42P01"), .{
            .message = try std.fmt.allocPrint(ps.arena, "invalid reference to FROM-clause entry for table \"{s}\"", .{table}),
            .detail = try std.fmt.allocPrint(ps.arena, "There is an entry for table \"{s}\", but it cannot be referenced from this part of the query.", .{table}),
        });
    }
}

fn quoted(a: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{f}", .{Quoted{ .z = name }});
}

/// `"name"(slot) AS "alias"` of rows of columns `cols`, as a FROM item.
fn rowsItem(a: Allocator, cols: []const rows.Col, slot: u32, alias: []const u8, pos: u32) error{OutOfMemory}!tree.FromItem {
    const name = try rows.moduleName(a, cols);
    const args = try a.alloc(*tree.Expr, 1);
    args[0] = try tree.intConst(a, pos, slot);
    const f = try tree.new(a, tree.Func, .{ .name = .{ .text = name, .pos = pos }, .args = args });
    return .{ .source = .{ .func = f }, .alias = .{ .name = .{ .text = alias, .pos = pos } } };
}

fn column(a: Allocator, pos: u32, names: []const []const u8) error{OutOfMemory}!*tree.Expr {
    const n = try a.alloc(Name, names.len);
    for (names, n) |x, *y| y.* = .{ .text = x, .pos = pos };
    return tree.expr(a, pos, pos, .{ .column = n });
}

/// What a statement returns of each row it changes: the target's
/// columns as RETURNING has them, then as they were (old) and are (new),
/// for RETURNING's OLD and NEW.
fn capture(a: Allocator, cols: []const rows.Col) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try colList(a, cols));
    inline for (.{ "old", "new" }) |q| for (cols) |c| try out.print(a, ", {s}.{f}", .{ q, Quoted{ .z = c.name } });
    return out.items;
}

/// The FROM item of the rows slot `slot` keeps of the target (columns
/// `cols`, capture()), named `name`, which `list` reads: its old and new
/// values hidden columns "old.a" and "new.a", where `list` reads them
/// (RETURNING's OLD and NEW, parser.zig's old_new_markers, made
/// references to those).
fn targetItem(a: Allocator, cols: []const rows.Col, slot: u32, name: []const u8, pos: u32, list: []tree.ResultCol) error{OutOfMemory}!tree.FromItem {
    const uses = usesOldNew(list);
    if (!uses[0] and !uses[1]) return rowsItem(a, cols, slot, name, pos);
    var all: std.ArrayList(rows.Col) = .empty;
    try all.appendSlice(a, cols);
    inline for (.{ "old.", "new." }) |q| for (cols) |c| {
        var x = c;
        x.name = try std.mem.concat(a, u8, &.{ q, c.name });
        try all.append(a, x);
    };
    for (list) |*rc| if (rc.* == .expr) {
        const x = &rc.expr;
        if (x.alias == null and x.e.kind == .column and x.e.kind.column.len == 2 and isMarker(x.e.kind.column[0].text)) x.alias = x.e.kind.column[1];
        try toHidden(a, x.e, name);
    };
    const args = try a.alloc(*tree.Expr, 1);
    args[0] = try tree.intConst(a, pos, slot);
    const f = try tree.new(a, tree.Func, .{ .name = .{ .text = try rows.moduleNameHidden(a, all.items, cols.len), .pos = pos }, .args = args });
    return .{ .source = .{ .func = f }, .alias = .{ .name = .{ .text = name, .pos = pos } } };
}

fn isMarker(q: []const u8) bool {
    for (parser.old_new_markers) |m| if (std.mem.eql(u8, q, m)) return true;
    return false;
}

/// `\x00old.a` made `name."old.a"` (targetItem()).
fn toHidden(a: Allocator, e: *tree.Expr, name: []const u8) error{OutOfMemory}!void {
    if (e.kind == .column) {
        const n = e.kind.column;
        if (n.len != 2 or !isMarker(n[0].text)) return;
        const m = try a.alloc(Name, 2);
        m[0] = .{ .text = name, .pos = n[0].pos };
        m[1] = .{ .text = try std.mem.concat(a, u8, &.{ n[0].text[1..], ".", n[1].text }), .pos = n[1].pos };
        e.kind = .{ .column = m };
        return;
    }
    var it = @import("jtype.zig").Children.of(e);
    while (it.next()) |c| try toHidden(a, c, name);
}

fn usesOldNew(list: []const tree.ResultCol) [2]bool {
    var out = [2]bool{ false, false };
    for (list) |rc| if (rc == .expr) markOldNew(rc.expr.e, &out);
    return out;
}

fn markOldNew(e: *tree.Expr, out: *[2]bool) void {
    if (e.kind == .column) {
        const n = e.kind.column;
        if (n.len == 2) for (parser.old_new_markers, 0..) |m, k| {
            if (std.mem.eql(u8, n[0].text, m)) out[k] = true;
        };
        return;
    }
    var it = @import("jtype.zig").Children.of(e);
    while (it.next()) |c| markOldNew(c, out);
}

/// The target's columns as a list, quoted.
fn colList(a: Allocator, cols: []const rows.Col) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cols, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.print(a, "{f}", .{Quoted{ .z = c.name }});
    }
    return out.items;
}

/// The parameters of the statement, which no Expr of its own names: the
/// statements of the steps take them (rows.zig, txn.zig's execDialect()).
pub fn takeParams(ps: *Parser) error{OutOfMemory}!void {
    const p = ps.p.?;
    for (ps.c.src.toks) |t| if (t.kind == .param) {
        const x = std.fmt.parseInt(i16, ps.val(t), 10) catch continue;
        if (x < 1) continue;
        p.n_var = @max(p.n_var, x);
        if (expr_mod.vlistNumToName(p, x) == null) try p.vlist.append(p.arena, .{ .name = try std.fmt.allocPrint(p.arena, "${d}", .{x}), .num = x });
    };
}

// ============================================================== MERGE

/// The steps of MERGE `m` in `plan`, and the query of its RETURNING
/// (null without one).
pub fn merge(ps: *Parser, m: *Merge, plan: *Plan) Error!?tree.Stmt {
    plan.counts = true;
    return mergeIn(ps, m, plan, m.with, m.with_text);
}

/// merge() under the WITH queries `scope` (`with_text` their text before
/// the statement's join).
fn mergeIn(ps: *Parser, m: *Merge, plan: *Plan, scope: ?*tree.With, with_text: []const u8) Error!?tree.Stmt {
    const p = ps.p.?;
    const db = p.db;
    const a = ps.arena;
    const pos = m.pos;
    const saved_merge = ps.in_merge;
    ps.in_merge = true;
    defer ps.in_merge = saved_merge;
    const tgt = try target(ps, m.target);
    plan.write_mask |= @as(u32, 1) << @intCast(tgt.i_db);

    // The source's columns.
    const star = try a.alloc(tree.ResultCol, 1);
    star[0] = .{ .star = pos };
    const from = try a.alloc(tree.FromItem, 1);
    from[0] = m.source;
    const src_probe = try selectOf(a, star, from, pos);
    src_probe.with = scope;
    const src_cols = try probe(ps, src_probe);

    // What a WHEN clause may not name: the source in a WHEN NOT MATCHED
    // BY SOURCE, the target in a WHEN NOT MATCHED (its condition and
    // values).
    for (m.clauses) |c| {
        const other = switch (c.kind) {
            .matched => continue,
            .by_source => m.source_alias,
            .not_matched => m.alias,
        };
        if (other.len == 0) continue;
        if (c.cond_text) |t| try noReference(ps, t, other);
        switch (c.action) {
            .update => |t| try noReference(ps, t, other),
            .insert => |ins| if (ins.values) |vals| for (vals) |v| try noReference(ps, v.text, other),
            else => {},
        }
    }

    const talias = try quoted(a, m.alias);
    const salias_name = if (m.source_alias.len > 0) m.source_alias else "xq_source";
    const salias = try quoted(a, salias_name);
    if (tgt.view) |vw| try viewChecks(ps, m, tgt, vw);

    // The target as the join reads it, and its rows' rowid there and in
    // the statements of the actions. A view is written by statements of
    // its own (viewdml.zig), which name its table's rowid xq_rid.
    const rid = if (tgt.view != null) "\"" ++ view_dml.rid ++ "\"" else "rowid";
    const trid = try std.fmt.allocPrint(a, "{s}.{s}", .{ talias, rid });
    const tfrom = if (tgt.view) |vw|
        // Not automatically updatable (DO NOTHING only): no rowid.
        if (vw.blocked() != null)
            try std.fmt.allocPrint(a, "(SELECT *, 0 AS {s} FROM {s}) AS {s}", .{ rid, m.target_text, talias })
        else
            try std.fmt.allocPrint(a, "\"{s}\" {s} AS {s}", .{ parser.view_rows_marker, m.target_text, talias })
    else
        try std.fmt.allocPrint(a, "{s} AS {s}", .{ m.target_text, talias });

    // 1. The join.
    var has_not_matched = false;
    var has_by_source = false;
    for (m.clauses) |c| switch (c.kind) {
        .matched => {},
        .not_matched => has_not_matched = true,
        .by_source => has_by_source = true,
    };
    var case: std.ArrayList(u8) = .empty;
    try case.appendSlice(a, "CASE");
    const kinds = .{ .{ .matched, "{s} IS NOT NULL AND {s}.\"xq_m\" IS NOT NULL" }, .{ .not_matched, "{s}.\"xq_m\" IS NOT NULL" }, .{ .by_source, "{s} IS NOT NULL" } };
    inline for (kinds) |k| {
        var inner: std.ArrayList(u8) = .empty;
        for (m.clauses, 1..) |c, n| if (c.kind == k[0]) {
            try inner.print(a, " WHEN ({s}) THEN {d}", .{ c.cond_text orelse "true", n });
        };
        if (inner.items.len > 0) {
            try case.appendSlice(a, " WHEN ");
            switch (k[0]) {
                .matched => try case.print(a, k[1], .{ trid, salias }),
                .not_matched => try case.print(a, k[1], .{salias}),
                .by_source => try case.print(a, k[1], .{trid}),
                else => unreachable,
            }
            try case.print(a, " THEN CASE{s} END", .{inner.items});
        }
    }
    try case.appendSlice(a, " END");
    if (case.items.len == "CASE END".len) case.items = try a.dupe(u8, "NULL");
    const join = if (has_by_source) "FULL JOIN" else if (has_not_matched) "RIGHT JOIN" else "JOIN";
    const join_slot = try plan.slot(a, db);
    try plan.steps.append(a, .{
        .kind = .join,
        .a = join_slot,
        .b = @intCast(src_cols.len),
        .sql = try std.fmt.allocPrint(a, "{s}SELECT {s}, {s}, {s}.* FROM {s} {s} (SELECT *, true AS \"xq_m\" FROM {s}) AS {s} ON {s}", .{
            with_text, trid, case.items, salias, tfrom, join, m.source_text, salias, m.on_text,
        }),
        .label = "MERGE: join of the target and the source",
    });

    // 2. A target's row changed twice.
    var twice: std.ArrayList(u8) = .empty;
    for (m.clauses, 1..) |c, n| if (c.kind == .matched and c.action != .nothing) {
        if (twice.items.len > 0) try twice.append(a, ',');
        try twice.print(a, "{d}", .{n});
    };
    if (twice.items.len > 0) try plan.steps.append(a, .{
        .kind = .twice,
        .a = join_slot,
        .b = @intFromBool(m.as != .merge),
        .sql = twice.items,
    });

    // 3. The actions.
    const ret_slot: ?u32 = if (m.returning.len > 0) try plan.slot(a, db) else null;
    // What the statements return of each row they change (the rowid an
    // UPDATE's row had: an UPDATE of an INTEGER PRIMARY KEY moves it).
    var returning: []const u8 = "";
    var upd_returning: []const u8 = "";
    if (ret_slot != null) {
        const cols = try capture(a, tgt.cols);
        returning = try std.fmt.allocPrint(a, " RETURNING {s}, {s}", .{ cols, rid });
        upd_returning = try std.fmt.allocPrint(a, " RETURNING {s}, old.{s}", .{ cols, rid });
    }
    const join_rows = try rows.moduleName(a, src_cols);
    const join_from = try std.fmt.allocPrint(a, "{f}({d}) AS {s}", .{ Quoted{ .z = join_rows }, join_slot, salias });
    for (m.clauses, 1..) |c, n| {
        var step: rows.Step = .{ .kind = .action, .a = join_slot, .b = @intCast(n), .c = if (ret_slot) |r| r else -1 };
        switch (c.action) {
            .nothing => continue,
            .update => |set| {
                step.d = 2;
                step.sql = try std.fmt.allocPrint(a, "{s}UPDATE {s} AS {s} SET {s} FROM {s} WHERE {s}.xq_tag = {d} AND {s} = {s}.xq_target{s}", .{
                    with_text, m.target_text, talias, set, join_from, salias, n, trid, salias, upd_returning,
                });
            },
            .delete => {
                step.d = 3;
                step.sql = try std.fmt.allocPrint(a, "{s}DELETE FROM {s} AS {s} WHERE {s} IN (SELECT xq_target FROM {f}({d}) WHERE xq_tag = {d}){s}", .{
                    with_text, m.target_text, talias, trid, Quoted{ .z = join_rows }, join_slot, n, returning,
                });
            },
            .insert => |ins| {
                step.d = 1;
                var cols: std.ArrayList(u8) = .empty;
                var vals: std.ArrayList(u8) = .empty;
                if (ins.values) |values| {
                    // The columns given, else the leading ones an INSERT
                    // may assign.
                    var names: std.ArrayList([]const u8) = .empty;
                    if (ins.cols.len > 0) {
                        for (ins.cols) |x| try names.append(a, x.text);
                    } else if (tgt.view != null) {
                        for (tgt.cols) |vc| try names.append(a, vc.name);
                    } else for (tgt.tab.cols) |*tc| {
                        if (!tc.col_flags.intersects(int.COLFLAG.NOINSERT)) try names.append(a, tc.name());
                    }
                    if (values.len > names.items.len) {
                        return ps.c.failState(c.pos, .of("42601"), "INSERT has more expressions than target columns", .{});
                    }
                    if (ins.cols.len > 0 and values.len < names.items.len) {
                        return ps.c.failState(c.pos, .of("42601"), "INSERT has more target columns than expressions", .{});
                    }
                    for (values, 0..) |v, k| {
                        if (v.default) continue;
                        if (cols.items.len > 0) {
                            try cols.appendSlice(a, ", ");
                            try vals.appendSlice(a, ", ");
                        }
                        try cols.print(a, "{f}", .{Quoted{ .z = names.items[k] }});
                        try vals.appendSlice(a, v.text);
                    }
                }
                if (cols.items.len == 0) {
                    step.e = 1;
                    step.sql = try std.fmt.allocPrint(a, "{s}INSERT INTO {s} {s} DEFAULT VALUES{s}", .{ with_text, m.target_text, ins.overriding, returning });
                } else {
                    step.sql = try std.fmt.allocPrint(a, "{s}INSERT INTO {s} ({s}) {s} SELECT {s} FROM {s} WHERE {s}.xq_tag = {d} ORDER BY {s}.rowid{s}", .{
                        with_text, m.target_text, cols.items, ins.overriding, vals.items, join_from, salias, n, salias, returning,
                    });
                }
            },
        }
        step.label = try std.fmt.allocPrint(a, "MERGE: WHEN clause {d}: {s}", .{ n, actionWord(c.action) });
        try plan.steps.append(a, step);
    }

    // The parameters, for the statements of the steps.
    try takeParams(ps);

    const r = ret_slot orelse {
        // No query: the slots are freed now.
        for (plan.slots.items) |id| try plan.steps.append(a, .{ .kind = .free, .a = id });
        plan.slots.clearRetainingCapacity();
        return null;
    };
    try plan.steps.append(a, .{ .kind = .sort, .a = r });

    // 4. The query of RETURNING: `*` is the source's columns, then the
    // target's.
    var list: std.ArrayList(tree.ResultCol) = .empty;
    for (m.returning) |rc| switch (rc) {
        .star => |at| {
            const sn = try a.alloc(Name, 1);
            sn[0] = .{ .text = salias_name, .pos = at };
            const tn = try a.alloc(Name, 1);
            tn[0] = .{ .text = m.alias, .pos = at };
            // (An UPDATE's or DELETE's: the target's first.)
            const order = if (m.as == .merge) [_][]Name{ sn, tn } else [_][]Name{ tn, sn };
            for (order) |names| try list.append(a, .{ .table_star = .{ .names = names, .star_pos = at } });
        },
        .expr => |x| {
            var y = x;
            // merge_action(): a column named after the call.
            if (y.alias == null and y.e.kind == .column) if (y.name) |n| {
                y.alias = .{ .text = n, .pos = y.e.pos };
            };
            try list.append(a, .{ .expr = y });
        },
        else => try list.append(a, rc),
    };
    var items: std.ArrayList(tree.FromItem) = .empty;
    try items.append(a, try targetItem(a, tgt.cols, r, m.alias, pos, list.items));
    var src_item = try rowsItem(a, src_cols, join_slot, salias_name, pos);
    src_item.join = .left;
    src_item.on = try tree.expr(a, pos, pos, .{ .compare = .{
        .op = .eq,
        .l = try column(a, pos, &.{ salias_name, "rowid" }),
        .r = try column(a, pos, &.{ m.alias, "xq_key" }),
    } });
    try items.append(a, src_item);
    return .{ .select = try selectOf(a, list.items, items.items, m.returning_pos) };
}

// ============================= UPDATE ... FROM, DELETE ... USING RETURNING

/// UPDATE ... FROM and DELETE ... USING whose RETURNING names a column of
/// the FROM list, which SQLite's RETURNING cannot see: run as the MERGE
/// `m` of one clause (`WHEN MATCHED THEN` `action`), left in ps.merge. A
/// target's row that several rows of the FROM list match is changed once,
/// by the first. Whether it is one.
pub fn fromReturning(ps: *Parser, m: Merge, from: []tree.FromItem, action: @FieldType(Clause, "action"), sets: []tree.SetItem) Error!bool {
    const p = ps.p orelse return false;
    try ps.readSchema();
    const tab = build.findTable(p.db, m.target.name.text, if (m.target.schema) |s| s.text else null) orelse return false;
    if (tab.isView()) build.viewGetColumnNames(p, tab) catch |err| {
        ps.err_in_parse = true;
        return err;
    };
    const at = for (m.returning) |rc| {
        if (outside(rc, m.alias, tab)) |x| break x;
    } else return false;
    if (from.len > 1 or from[0].source == .nested) return ps.unsupported(at, "RETURNING a column of a FROM list of several tables");
    var x = m;
    if (from[0].alias) |a| {
        x.source_alias = a.name.text;
    } else if (from[0].source == .table) x.source_alias = from[0].source.table.name.text;
    const clauses = try ps.arena.alloc(Clause, 1);
    clauses[0] = .{ .kind = .matched, .action = action, .sets = sets, .pos = m.pos };
    x.clauses = clauses;
    ps.merge = try ps.new(Merge, x);
    return true;
}

/// Where `rc` names a column that is not one of the target `tab`, called
/// `alias`.
fn outside(rc: tree.ResultCol, alias: []const u8, tab: *const int.Table) ?u32 {
    return switch (rc) {
        .star => |at| at,
        .table_star => |ts| if (std.mem.eql(u8, ts.names[0].text, alias)) null else ts.names[0].pos,
        .expr => |x| outsideExpr(x.e, alias, tab),
    };
}

fn outsideExpr(e: *const tree.Expr, alias: []const u8, tab: *const int.Table) ?u32 {
    if (e.kind == .column) {
        const n = e.kind.column;
        if (n.len > 1) {
            const q = n[n.len - 2].text;
            return if (std.mem.eql(u8, q, alias) or isMarker(q)) null else e.pos;
        }
        if (std.mem.eql(u8, n[0].text, alias)) return null;
        for (tab.cols) |*c| if (std.ascii.eqlIgnoreCase(c.name(), n[0].text)) return null;
        return e.pos;
    }
    var it = tree.Children.of(@constCast(e));
    while (it.next()) |c| if (outsideExpr(c, alias, tab)) |x| return x;
    return null;
}

// ======================================================= MERGE INTO view

/// The place of column `name` among the target's (a view's) columns.
fn viewCol(tgt: Target, name: []const u8) ?usize {
    for (tgt.cols, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return i;
    return null;
}

/// PostgreSQL's errors of a MERGE a view cannot take, in its order: the
/// columns it has not (parse analysis), then those of rewriteTargetView()
/// of the view and of those it reads: a view not automatically updatable
/// (the first action's), one of no updatable columns (the first INSERT's
/// or UPDATE's), the columns an INSERT assigns, then those an UPDATE does,
/// that are not the table's.
fn viewChecks(ps: *Parser, m: *const Merge, tgt: Target, vw: *const View) Error!void {
    const a = ps.arena;
    const n_cols = tgt.cols.len;
    var ins_cols = try a.alloc(bool, n_cols);
    var upd_cols = try a.alloc(bool, n_cols);
    @memset(ins_cols, false);
    @memset(upd_cols, false);
    var first: ?viewdml.Op = null;
    var first_write: ?viewdml.Op = null;
    for (m.clauses) |c| switch (c.action) {
        .update => {
            for (try viewdml.targets(ps, vw, c.sets)) |i| upd_cols[i] = true;
            if (first == null) first = .update;
            if (first_write == null) first_write = .update;
        },
        .insert => |ins| {
            if (first == null) first = .insert;
            if (first_write == null) first_write = .insert;
            for (ins.cols) |col| ins_cols[vw.column(col.text) orelse return viewdml.noColumn(ps, col, vw)] = true;
            const vals = ins.values orelse continue;
            if (ins.cols.len == 0) {
                if (vals.len > n_cols) return ps.c.failState(c.pos, .of("42601"), "INSERT has more expressions than target columns", .{});
                for (ins_cols[0..vals.len]) |*x| x.* = true;
            }
        },
        .delete => if (first == null) {
            first = .delete;
        },
        .nothing => {},
    };
    const op = first orelse return;
    var level: ?*const View = vw;
    while (level) |v| : (level = v.parent) {
        if (v.why) |why| return viewdml.refuse(ps, v, op, try viewdml.reason(ps, v, why));
        if (first_write) |w| if (!v.updatable()) return viewdml.refuse(ps, v, w, .no_columns);
        for ([_]*[]bool{ &ins_cols, &upd_cols }) |set| {
            const under = try a.alloc(bool, v.base.cols.len);
            @memset(under, false);
            for (set.*, 0..) |used, i| if (used) {
                under[v.cols[i].base orelse return viewdml.refuseColumn(ps, v, i, "merge into")] = true;
            };
            set.* = under;
        }
    }
    if (!view_dml.hasRowid(vw)) return ps.unsupported(m.target.name.pos, "MERGE into a view of a table without a rowid");
}

/// The keyword of the statement an action (a MERGE clause's, a
/// data-modifying CTE's) is: INSERT, UPDATE, else DELETE.
fn actionWord(action: anytype) []const u8 {
    return switch (action) {
        .insert => "INSERT",
        .update => "UPDATE",
        else => "DELETE",
    };
}

// ======================================================== WITH ... DML

fn noReturning(ps: *Parser, at: u32, name: []const u8) Error {
    return ps.c.failState(at, .of("0A000"), "WITH query \"{s}\" does not have a RETURNING clause", .{name});
}

/// Where the statement whose WITH is `w` reads the relation `name` in a
/// FROM clause (ps.main: the statement).
fn mainRefersTo(ps: *Parser, w: *const tree.With, name: []const u8) Error!?u32 {
    const st = ps.main orelse return null;
    _ = w;
    return switch (st) {
        .select => |x| refersTo(x, name),
        .insert => |x| if (x.source) |src| refersTo(src, name) else null,
        .update => |x| itemsRefer(x.from, name),
        .delete => |x| itemsRefer(x.using, name),
        else => null,
    };
}

/// Where query `s` reads the relation `name` (unqualified) in a FROM
/// clause, its subqueries' included (not those of expressions).
fn refersTo(s: *const tree.Select, name: []const u8) ?u32 {
    return bodyRefers(s.body, name);
}

fn bodyRefers(b: *const tree.Body, name: []const u8) ?u32 {
    return switch (b.*) {
        .core => |c| itemsRefer(c.from, name),
        .values => null,
        .compound => |c| bodyRefers(c.left, name) orelse bodyRefers(c.right, name),
        .nested => |n| refersTo(n, name),
    };
}

fn itemsRefer(items: []const tree.FromItem, name: []const u8) ?u32 {
    for (items) |it| switch (it.source) {
        .table => |q| if (q.schema == null and std.mem.eql(u8, q.name.text, name)) return q.name.pos,
        .subquery => |sq| if (refersTo(sq, name)) |at| return at,
        .nested => |n| if (itemsRefer(n, name)) |at| return at,
        .func => {},
    };
    return null;
}

/// The WITH of `stmt`, if it has a data-modifying statement.
pub fn dmlWith(stmt: tree.Stmt) ?*tree.With {
    const w = switch (stmt) {
        .select => |s| s.with,
        .insert => |s| s.with,
        .update => |s| s.with,
        .delete => |s| s.with,
        else => null,
    } orelse return null;
    for (w.ctes) |c| if (c.dml != null) return w;
    return null;
}

/// The steps of the data-modifying statements of `w` in `plan`, each
/// CTE's query made the query of the rows it returns.
pub fn with(ps: *Parser, w: *tree.With, plan: *Plan) Error!void {
    const p = ps.p.?;
    const db = p.db;
    const a = ps.arena;
    // The WITH queries before each statement, as written (a
    // data-modifying one as its query).
    var prefix: std.ArrayList([]const u8) = .empty;
    for (w.ctes, 0..) |*cte, ci| {
        const d = cte.dml orelse {
            try prefix.append(a, cte.text);
            continue;
        };
        const head = if (prefix.items.len > 0)
            try std.fmt.allocPrint(a, "WITH {s}{s} ", .{ if (w.recursive) "RECURSIVE " else "", try std.mem.join(a, ", ", prefix.items) })
        else
            "";
        if (d.* == .begin) {
            // MERGE: its steps, under the queries before it; its query the
            // CTE's (not one the statements after it can read).
            const m = ps.merge_ctes.get(cte.name.pos).?;
            const scope: ?*tree.With = if (ci == 0) null else try tree.new(a, tree.With, .{ .recursive = w.recursive, .ctes = w.ctes[0..ci] });
            const q = try mergeIn(ps, m, plan, scope, head);
            cte.select = if (q) |x| x.select else try placeholder(a, cte.name.pos);
            cte.dml = null;
            continue;
        }
        const q, const alias, const returning: []const tree.ResultCol, const ret_pos = switch (d.*) {
            .insert => |x| if (x.through) |v| .{ v.name, v.label, x.returning, x.returning_pos } else .{ x.table, x.alias, x.returning, x.returning_pos },
            .update => |x| .{ x.table, x.alias, x.returning, x.returning_pos },
            .delete => |x| .{ x.table, x.alias, x.returning, x.returning_pos },
            else => unreachable,
        };
        const tgt = try target(ps, q);
        // (A temporary function's opens a savepoint: this statement cannot
        // be one that writes.)
        if (!ps.catching) plan.write_mask |= @as(u32, 1) << @intCast(tgt.i_db);
        const name = if (alias) |n| n.text else q.name.text;
        const pos = cte.name.pos;
        const label = try std.fmt.allocPrint(a, "WITH {s}: {s}", .{ cte.name.text, actionWord(d.*) });
        if (returning.len == 0) {
            // Its query may not be read.
            for (w.ctes[ci + 1 ..]) |later| if (later.dml == null) if (refersTo(later.select, cte.name.text)) |at| return noReturning(ps, at, cte.name.text);
            if (try mainRefersTo(ps, w, cte.name.text)) |at| return noReturning(ps, at, cte.name.text);
            try plan.steps.append(a, .{ .kind = .run, .sql = try std.fmt.allocPrint(a, "{s}{s}", .{ head, cte.body }), .label = label });
            // Its query: no rows (PostgreSQL refuses to read it).
            const slot = try plan.slot(a, db);
            const star = try a.alloc(tree.ResultCol, 1);
            star[0] = .{ .star = pos };
            const from = try a.alloc(tree.FromItem, 1);
            from[0] = try rowsItem(a, tgt.cols, slot, name, pos);
            cte.select = try selectOf(a, star, from, pos);
            cte.dml = null;
            try prefix.append(a, try std.fmt.allocPrint(a, "{f} AS (SELECT * FROM {f}({d}) AS {f})", .{ Quoted{ .z = cte.name.text }, Quoted{ .z = try rows.moduleName(a, tgt.cols) }, slot, Quoted{ .z = name } }));
            continue;
        }
        // The statement without its RETURNING, returning the target's
        // columns.
        const body_start = @intFromPtr(cte.body.ptr) - @intFromPtr(ps.c.sql.ptr);
        const stmt_text = std.mem.trimEnd(u8, ps.c.sql[body_start..ret_pos], " \t\r\n");
        const ret_text = ps.c.sql[ret_pos + "returning".len .. body_start + cte.body.len];
        const slot = try plan.slot(a, db);
        try plan.steps.append(a, .{
            .kind = .run,
            .a = slot,
            .e = @intFromBool(ps.catching),
            .sql = try std.fmt.allocPrint(a, "{s}{s} RETURNING {s}", .{ head, stmt_text, try capture(a, tgt.cols) }),
            .label = label,
        });
        const from = try a.alloc(tree.FromItem, 1);
        from[0] = try targetItem(a, tgt.cols, slot, name, pos, @constCast(returning));
        cte.select = try selectOf(a, @constCast(returning), from, pos);
        cte.dml = null;
        var text: std.ArrayList(u8) = .empty;
        try text.print(a, "{f}", .{Quoted{ .z = cte.name.text }});
        if (cte.cols.len > 0) {
            try text.append(a, '(');
            for (cte.cols, 0..) |c, i| {
                if (i > 0) try text.appendSlice(a, ", ");
                try text.print(a, "{f}", .{Quoted{ .z = c.text }});
            }
            try text.append(a, ')');
        }
        try text.print(a, " AS (SELECT {s} FROM {f}({d}) AS {f})", .{ ret_text, Quoted{ .z = try rows.moduleName(a, tgt.cols) }, slot, Quoted{ .z = name } });
        try prefix.append(a, text.items);
    }
    try takeParams(ps);
}

// ============================================================== tests

const testing = std.testing;
const Conn = @import("../../sql/sql_test.zig").Conn;

fn openPg(c: *Conn) !void {
    try c.open();
    main_mod.setDialect(c.db, .postgres);
}

test "pg: MERGE into a view" {
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.postgres});
    var c: Conn = undefined;
    try openPg(&c);
    defer c.close();
    try c.exec(
        \\CREATE TABLE t (id int PRIMARY KEY, a int, note text DEFAULT 'n');
        \\INSERT INTO t VALUES (1, 10), (2, 2), (3, 30);
        \\CREATE VIEW v (k, x, x1) AS SELECT id, a, a + 1 FROM t WHERE a > 5;
    );
    // The rows the view's WHERE leaves out are not the target's; the
    // view's columns are the table's (renamed; computed ones read only).
    try c.expectRows(
        \\MERGE INTO v USING (VALUES (1, 5), (2, 7), (4, 40)) AS s(k, x) ON v.k = s.k
        \\WHEN MATCHED THEN UPDATE SET x = s.x + v.x1
        \\WHEN NOT MATCHED AND s.k = 2 THEN DO NOTHING
        \\WHEN NOT MATCHED THEN INSERT (k, x) VALUES (s.k, s.x)
        \\WHEN NOT MATCHED BY SOURCE THEN DELETE
        \\RETURNING merge_action(), s.k, v.*
    , "UPDATE|1|1|16|17\nDELETE|NULL|3|30|31\nINSERT|4|4|40|41\n");
    try c.expectRows("SELECT * FROM t ORDER BY id", "1|16|n\n2|2|n\n4|40|n\n");
    // An UPDATE of the key keeps RETURNING's source row.
    try c.expectRows("MERGE INTO v USING (VALUES (4, 'four')) AS s(k, name) ON v.k = s.k WHEN MATCHED THEN UPDATE SET k = 40 RETURNING s.name, v.k", "four|40\n");
    // PostgreSQL's errors.
    try c.expectError("MERGE INTO v USING (VALUES (1)) AS s(k) ON v.k = s.k WHEN MATCHED THEN UPDATE SET x1 = 1", "cannot merge into column \"x1\" of view \"v\"\nDETAIL:  View columns that are not columns of their base relation are not updatable.");
    try c.expectError("MERGE INTO v USING (VALUES (1)) AS s(k) ON v.k = s.k WHEN MATCHED THEN UPDATE SET note = 'x'", "column \"note\" of relation \"v\" does not exist");
    try c.exec("CREATE VIEW vd AS SELECT DISTINCT id FROM t");
    try c.expectError("MERGE INTO vd USING (VALUES (1)) AS s(k) ON vd.id = s.k WHEN MATCHED THEN DELETE", "cannot delete from view \"vd\"\nDETAIL:  Views containing DISTINCT are not automatically updatable.\nHINT:  To enable deleting from the view using MERGE, provide an INSTEAD OF DELETE trigger.");
    try c.exec("MERGE INTO vd USING (VALUES (1)) AS s(k) ON vd.id = s.k WHEN MATCHED THEN DO NOTHING");
    // A view of a view, OLD and NEW, and WITH CHECK OPTION.
    try c.exec("CREATE VIEW vv AS SELECT k, x + x1 AS s, x FROM v WHERE k < 50 WITH LOCAL CHECK OPTION");
    try c.expectRows("MERGE INTO vv USING (VALUES (1)) AS s(k) ON vv.k = s.k WHEN MATCHED THEN UPDATE SET x = vv.s RETURNING vv.*, old.x, new.s", "1|67|33|16|67\n");
    try c.expectError("MERGE INTO vv USING (VALUES (1)) AS s(k) ON vv.k = s.k WHEN MATCHED THEN UPDATE SET k = 60", "new row violates check option for view \"vv\"\nDETAIL:  Failing row contains (60, 33, n).");
}

test "pg: EXPLAIN MERGE and of a data-modifying WITH" {
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.postgres});
    var c: Conn = undefined;
    try openPg(&c);
    defer c.close();
    try c.exec(
        \\CREATE TABLE t (id int PRIMARY KEY, a int);
        \\INSERT INTO t VALUES (1, 1);
        \\CREATE VIEW v AS SELECT id, a FROM t;
    );
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "EXPLAIN MERGE INTO t USING (VALUES (1, 2)) AS s(id, a) ON t.id = s.id WHEN MATCHED THEN DELETE WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.a)", &.{ "MERGE: join of the target and the source", "MERGE: WHEN clause 1: DELETE", "MERGE: WHEN clause 2: INSERT" } },
        .{ "EXPLAIN MERGE INTO v USING (VALUES (1, 2)) AS s(id, a) ON v.id = s.id WHEN MATCHED THEN UPDATE SET a = s.a RETURNING *", &.{"MERGE: WHEN clause 1: UPDATE"} },
        .{ "EXPLAIN WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d", &.{"WITH d: DELETE"} },
    };
    for (cases) |x| {
        const got = try c.query(x[0]);
        defer testing.allocator.free(got);
        for (x[1]) |label| testing.expect(std.mem.indexOf(u8, got, label) != null) catch |err| {
            std.debug.print("{s}\n{s}\n", .{ x[0], got });
            return err;
        };
    }
    // Nothing ran.
    try c.expectRows("SELECT * FROM t", "1|1\n");
}

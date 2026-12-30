//! xqlite: INSERT, UPDATE and DELETE through a view that is a simple
//! query of one table (or of another such view), done to that table: the
//! mechanism of a dialect's automatically updatable views. (A view with
//! an INSTEAD OF trigger, and every view in SQLite's dialect, is
//! trigger.zig's and delete.zig's.)
//!
//! describe() says of a view which column of its table each of its
//! columns is, or why it cannot be written, from the query the schema
//! keeps (SQLite's text, so any view, of whatever dialect). The statement
//! is then lowered (ir/lower.zig, tree.Through) with its table instead of
//! the view:
//!
//!  - the rows it reads (UPDATE, DELETE) are those of the view's query
//!    with the table's rowid beside its columns (rows()): a FROM item of
//!    the view's name, over which the statement's WHERE, SET and FROM are
//!    resolved as they are written. UPDATE v SET a = e FROM f WHERE w is
//!        UPDATE t SET x = u.v1
//!          FROM (SELECT v.rid, e AS v1 FROM (rows) AS v, f WHERE w) AS u
//!         WHERE t.rowid = u.rid
//!    and DELETE FROM v USING f WHERE w is
//!        DELETE FROM t WHERE rowid IN (SELECT v.rid FROM (rows) AS v, f WHERE w)
//!    (the planner flattens the view's query into it);
//!  - an expression over a row being written (RETURNING, ON CONFLICT DO
//!    UPDATE, WITH CHECK OPTION) is a scalar subquery over that row as
//!    the view shows it (rowOf(): the view's query without its WHERE,
//!    over the values of the row), unless it is only a column that is the
//!    table's;
//!  - WITH CHECK OPTION: the WHERE of the views that have it, over the row
//!    written (Returning.xq_checks), after its constraints.

const std = @import("std");
const int = @import("sqlite_int.zig");
const build = @import("build.zig");
const alter = @import("alter.zig");
const expr_mod = @import("expr.zig");
const select_mod = @import("select.zig");
const update_mod = @import("update.zig");
const delete_mod = @import("delete.zig");
const resolve = @import("resolve.zig");
const callback = @import("callback.zig");
const typing = @import("typing.zig");
const catalog = @import("../catalog/catalog.zig");
const util = @import("util.zig");
const walker = @import("walker.zig");
const prepare = @import("prepare.zig");
const ctype = @import("xqlite_base").ctype;

const Oom = int.Oom;
const TK = int.TK;
const Parse = int.Parse;
const Expr = int.Expr;
const ExprList = int.ExprList;
const Select = int.Select;
const SrcList = int.SrcList;
const Table = int.Table;
const Token = int.Token;
const Walker = walker.Walker;
const WRC = walker.WRC;

pub const Error = Oom || int.ParseError;

/// The column rows() and rowOf() add to the view's: the rowid of the
/// table's row. A statement of the engine may name it (postgres/dml.zig).
pub const rid = "xq_rid";

/// Why a view cannot be written, in the order PostgreSQL looks
/// (view_query_is_auto_updatable()).
pub const Why = enum {
    compound,
    distinct,
    group_by,
    having,
    with,
    limit,
    aggregate,
    window,
    srf,
    not_single,
    no_columns,
};

pub const Col = struct {
    name: []const u8,
    /// The column of `View.base` it is; null if it is not one.
    base: ?usize = null,
    /// Not a column but the rowid (PostgreSQL: a system column).
    system: bool = false,
    /// The column of `View.root` it is, through the views between; null
    /// if it is not one.
    root: ?[:0]const u8 = null,
    /// Its expression in the view's query, unresolved; null of a `*`.
    expr: ?*const Expr = null,
};

pub const View = struct {
    tab: *Table,
    /// Why the view cannot be written; the rest is then not set.
    why: ?Why = null,
    cols: []const Col = &.{},
    /// What it reads: a table, or the view `parent`.
    base: *Table = undefined,
    parent: ?*const View = null,
    /// The table the last of the views reads (itself, with `why` null all
    /// the way down).
    root: *Table = undefined,
    /// The name `base` has in the view's query.
    alias: [:0]const u8 = "",

    pub fn column(v: *const View, name: []const u8) ?usize {
        for (v.cols, 0..) |c, i| if (ctype.eqlNoCase(c.name, name)) return i;
        return null;
    }

    /// Whether a column of the view is one of what it reads.
    pub fn updatable(v: *const View) bool {
        for (v.cols) |c| if (c.base != null) return true;
        return false;
    }

    /// Why the view, or one it reads, cannot be written.
    pub fn blocked(v: *const View) ?Why {
        var it: ?*const View = v;
        while (it) |x| : (it = x.parent) if (x.why) |w| return w;
        return null;
    }

    pub fn hasWhere(v: *const View) bool {
        return v.tab.u.view.select.?.where != null;
    }
};

/// What may be done to rows of `v` as bits 1 << {2: UPDATE, 3: INSERT,
/// 4: DELETE} (PostgreSQL's CmdType): nothing to a view that cannot be
/// written, and only DELETE where none of the columns `cols` (all of
/// them: null) is a column of the table.
pub fn events(a: std.mem.Allocator, v: *const View, cols: ?[]const bool) Oom!u8 {
    if (v.why != null) return 0;
    const under = try a.alloc(bool, v.base.cols.len);
    @memset(under, false);
    var any = false;
    for (v.cols, 0..) |c, i| if (c.base) |b| if (cols == null or cols.?[i]) {
        under[b] = true;
        any = true;
    };
    const own: u8 = if (any) 0b11100 else 0b10000;
    return if (v.parent) |pv| own & try events(a, pv, under) else own;
}

/// events() of view `t`, of its column `col` (null: of all), outside a
/// statement being compiled; null if what the view reads is gone.
pub fn eventsOf(db: *int.Sqlite3, t: *Table, col: ?usize) Oom!?u8 {
    const x_auth = db.auth;
    db.auth = null;
    defer db.auth = x_auth;
    var rp: alter.RenameParse = undefined;
    rp.init(db);
    defer alter.renameParseCleanup(&rp);
    const v = describe(&rp.p, t) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseFailed => return null,
    };
    const only = if (col) |i| blk: {
        const x = try rp.p.arena.alloc(bool, v.cols.len);
        @memset(x, false);
        if (i < x.len) x[i] = true;
        break :blk x;
    } else null;
    return try events(rp.p.arena, v, only);
}

// =========================================================== describing

/// What view `t` is to a statement that writes it. An error (what it
/// reads is gone) is in `p`.
pub fn describe(p: *Parse, t: *Table) Error!*const View {
    const a = p.arena;
    try build.viewGetColumnNames(p, t);
    const v = try a.create(View);
    v.* = .{ .tab = t };
    const sel = t.u.view.select orelse return error.ParseFailed;
    const cols = try a.alloc(Col, t.cols.len);
    for (cols, t.cols) |*c, *tc| c.* = .{ .name = tc.name() };
    v.cols = cols;
    v.why = whyNot(p.db, sel);
    if (v.why != null) return v;
    const item = sel.src.?.at(0);
    const base = build.locateTableItem(p, 0, item) orelse return error.ParseFailed;
    // (A materialized view is a table to SQLite.)
    if (base.isVirtual() or catalog.matview.is(p.db, base)) {
        v.why = .not_single;
        return v;
    }
    v.base = base;
    v.alias = item.alias orelse item.name.?;
    if (base.isView()) {
        const parent = try describe(p, base);
        v.parent = parent;
        if (parent.blocked() == null) v.root = parent.root;
    } else v.root = base;

    var n: usize = 0;
    for (sel.e_list.?.slice()) |*x| {
        const e = x.expr.?;
        if (isStar(e)) {
            for (base.cols, 0..) |*bc, i| if (!bc.col_flags.HIDDEN) {
                if (n < cols.len) setBase(v, &cols[n], i);
                n += 1;
            };
            continue;
        }
        if (n < cols.len) {
            cols[n].expr = e;
            if (columnName(e)) |name| {
                const i = build.columnIndex(base, name);
                if (i >= 0) setBase(v, &cols[n], @intCast(i)) else cols[n].system = resolve.isRowid(name);
            }
        }
        n += 1;
    }
    std.debug.assert(n == cols.len);
    return v;
}

fn setBase(v: *const View, c: *Col, i: usize) void {
    c.base = i;
    if (v.parent) |pv| {
        if (pv.why == null) c.root = pv.cols[i].root;
    } else c.root = v.base.cols[i].cn_name;
}

/// The name of the column `e` is (`a`, `t.a`), unresolved; null for
/// another expression.
fn columnName(e: *const Expr) ?[]const u8 {
    if (e.op == TK.ID) return e.token();
    if (e.op != TK.DOT) return null;
    return columnName(e.right orelse return null);
}

fn isStar(e: *const Expr) bool {
    return e.op == TK.ASTERISK or (e.op == TK.DOT and e.right.?.op == TK.ASTERISK);
}

/// Why the view of query `sel` (as the schema keeps it, unresolved) is
/// not one of a single table or view, as far as the query tells.
fn whyNot(db: *int.Sqlite3, sel: *const Select) ?Why {
    if (sel.prior != null) return .compound;
    if (sel.sel_flags.Distinct) return .distinct;
    if (sel.group_by != null) return .group_by;
    if (sel.having != null) return .having;
    if (sel.with != null) return .with;
    if (sel.limit != null) return .limit;
    if (sel.e_list) |list| {
        for (list.slice()) |item| if (item.expr) |e| if (calls(db, e, .aggregate)) return .aggregate;
        for (list.slice()) |item| if (item.expr) |e| if (calls(db, e, .window)) return .window;
    }
    // One table or view: not a join, a subquery or a table-valued
    // function.
    const src = sel.src orelse return .not_single;
    if (src.len() != 1) return .not_single;
    const item = src.at(0);
    if (item.fg.is_subquery or item.fg.is_tab_func or item.fg.is_nested_from or item.name == null) return .not_single;
    return null;
}

/// Whether `e` calls an aggregate (as the resolver finds the function:
/// its name, its number of arguments) or a window function, not in its
/// subqueries.
fn calls(db: *int.Sqlite3, e: *const Expr, comptime kind: enum { aggregate, window }) bool {
    if (e.op == TK.FUNCTION) {
        if (e.isWindowFunc()) {
            if (kind == .window) return true;
        } else if (kind == .aggregate) {
            const n: i32 = if (e.x.list) |l| @intCast(l.len()) else 0;
            if (callback.findFunction(db, e.token(), n, db.enc, false)) |def| if (def.x_finalize != null) return true;
        }
    }
    if (e.left) |x| if (calls(db, x, kind)) return true;
    if (e.right) |x| if (calls(db, x, kind)) return true;
    if (e.useXList()) if (e.x.list) |l| for (l.slice()) |item| if (item.expr) |x| if (calls(db, x, kind)) return true;
    return false;
}

// ============================================================ the queries

fn name1(p: *Parse, z: []const u8) Oom!*Expr {
    return expr_mod.expr(p.arena, TK.ID, z);
}

fn name2(p: *Parse, q: []const u8, z: []const u8) Oom!*Expr {
    return expr_mod.pExpr(p, TK.DOT, try name1(p, q), try name1(p, z));
}

/// `list` with `e` named `name`.
fn append(p: *Parse, list: ?*ExprList, e: *Expr, name: ?[]const u8) Oom!*ExprList {
    const l = try expr_mod.listAppend(p, list, e);
    if (name) |z| {
        l.last().e_name = try p.arena.dupeSentinel(u8, z, 0);
        l.last().fg.e_ename = .name;
    }
    return l;
}

/// `list` with the FROM item `(sel) AS alias`.
fn fromItem(p: *Parse, list: ?*SrcList, sel: *Select, alias: []const u8) Oom!?*SrcList {
    const l = try build.srcListAppendFromTerm(p, list, null, null, .{}, sel, null) orelse return null;
    l.at(l.len() - 1).alias = try p.arena.dupeSentinel(u8, alias, 0);
    if (l.len() > 1) l.at(l.len() - 1).fg.jointype = .{ .INNER = true };
    return l;
}

fn newSelect(p: *Parse, list: ?*ExprList, src: ?*SrcList, where: ?*Expr) Oom!*Select {
    return select_mod.selectNew(p, list, src, where, null, null, null, .{}, null);
}

/// The scalar subquery `(sel)`.
fn scalar(p: *Parse, sel: *Select) Oom!*Expr {
    const e = try expr_mod.pExpr(p, TK.SELECT, null, null);
    expr_mod.pExprAddSelect(p, e, sel);
    return e;
}

/// `db.t.a` made `t.a`: what the view reads is a subquery named `t`.
fn dropDatabase(_: *Walker, e: *Expr) WRC {
    if (e.op == TK.DOT and e.right.?.op == TK.DOT) e.* = e.right.?.*;
    return .Continue;
}

/// A copy of the view's query (still text of the schema to the types of
/// the statement: SF_View), its columns under the view's names, over
/// `src` instead of what it reads if that is given.
fn query(p: *Parse, v: *const View, src: ?*Select) Oom!*Select {
    const s = (try expr_mod.selectDup(p.arena, v.tab.u.view.select)).?;
    s.sel_flags.View = true;
    // Without a LIMIT it orders nothing.
    s.order_by = null;
    if (src) |sub| {
        var w: Walker = .{ .parse = p, .expr_callback = dropDatabase, .select_callback = walker.selectWalkNoop };
        _ = walker.walkSelect(&w, s);
        s.src = try fromItem(p, null, sub, v.alias);
    }
    var list: ?*ExprList = null;
    for (s.e_list.?.slice()) |*item| {
        const e = item.expr.?;
        if (isStar(e)) {
            for (v.base.cols) |*bc| if (!bc.col_flags.HIDDEN) {
                list = try append(p, list, try name2(p, v.alias, bc.cn_name), v.cols[if (list) |l| l.len() else 0].name);
            };
        } else list = try append(p, list, e, v.cols[if (list) |l| l.len() else 0].name);
    }
    s.e_list = list;
    return s;
}

/// The rows of the view, each with the rowid of its table's row (`rid`).
/// The table has a rowid (needsRowid()).
pub fn rows(p: *Parse, v: *const View) Oom!*Select {
    const s = try query(p, v, if (v.parent) |pv| try rows(p, pv) else null);
    const id = if (v.parent != null) rid else expr_mod.rowidAlias(v.root).?;
    s.e_list = try append(p, s.e_list, try name2(p, v.alias, id), rid);
    return s;
}

/// Whether rows can be told apart by a rowid, as UPDATE and DELETE need.
pub fn hasRowid(v: *const View) bool {
    return v.root.hasRowid() and expr_mod.rowidAlias(v.root) != null;
}

/// A row of what `v` reads, the table's named `row` where the query is
/// (a name of the row in RETURNING, `excluded` ...).
fn baseRow(p: *Parse, v: *const View, row: []const u8) Oom!*Select {
    if (v.parent) |pv| return rowOf(p, pv, row);
    var list: ?*ExprList = null;
    for (v.root.cols) |*c| if (!c.col_flags.HIDDEN) {
        list = try append(p, list, try name2(p, row, c.cn_name), c.cn_name);
    };
    if (hasRowid(v)) list = try append(p, list, try name2(p, row, expr_mod.rowidAlias(v.root).?), rid);
    return newSelect(p, list, null, null);
}

/// The table's row `row` as the view shows it (whether its WHERE keeps it
/// or not).
fn rowOf(p: *Parse, v: *const View, row: []const u8) Oom!*Select {
    const s = try query(p, v, try baseRow(p, v, row));
    s.where = null;
    if (hasRowid(v)) s.e_list = try append(p, s.e_list, try name2(p, v.alias, rid), rid);
    return s;
}

/// The table, as the target of a statement.
fn target(p: *Parse, v: *const View) Oom!?*SrcList {
    const l = try build.srcListAppend(p, null, null, null) orelse return null;
    const item = l.at(0);
    item.name = try p.arena.dupeSentinel(u8, v.root.name, 0);
    item.fg.fixed_schema = true;
    item.u4 = .{ .schema = v.root.schema };
    return l;
}

// ============================================================ expressions

/// Which row an expression names.
const Side = enum { new, old, after, excluded };

const Ref = struct { side: Side, col: union(enum) { col: usize, rid } };

/// The column of the view `e` is, by `label` (the view's name in the
/// statement), none or a name of `sides`; null for another expression.
fn refOf(v: *const View, label: []const u8, e: *const Expr, on_conflict: bool) ?Ref {
    var side: Side = .new;
    var n = e;
    if (e.op == TK.DOT) {
        if (e.left.?.op != TK.ID) return null;
        const q = e.left.?.token();
        if (ctype.eqlNoCase(q, label)) {} else if (on_conflict and ctype.eqlNoCase(q, "excluded")) {
            side = .excluded;
        } else if (!on_conflict and std.mem.eql(u8, q, resolve.returning_old)) {
            side = .old;
        } else if (!on_conflict and std.mem.eql(u8, q, resolve.returning_new)) {
            side = .after;
        } else return null;
        n = e.right.?;
    } else if (on_conflict) return null; // Two rows have it.
    if (n.op != TK.ID) return null;
    if (v.column(n.token())) |i| return .{ .side = side, .col = .{ .col = i } };
    if (std.mem.eql(u8, n.token(), rid) and hasRowid(v)) return .{ .side = side, .col = .rid };
    return null;
}

/// The name of the table's row of `side`.
fn rowName(v: *const View, side: Side) []const u8 {
    return switch (side) {
        .new => v.root.name,
        .old => resolve.returning_old,
        .after => resolve.returning_new,
        .excluded => "excluded",
    };
}

/// The value of `ref` over the table's row.
fn refValue(p: *Parse, v: *const View, ref: Ref) Oom!*Expr {
    const row = rowName(v, ref.side);
    const col: []const u8 = switch (ref.col) {
        .rid => expr_mod.rowidAlias(v.root).?,
        .col => |i| v.cols[i].root orelse {
            const list = try append(p, null, try name2(p, "xq_row", v.cols[i].name), null);
            return scalar(p, try newSelect(p, list, try fromItem(p, null, try rowOf(p, v, row), "xq_row"), null));
        },
    };
    // The row after the change is the one a bare name is of.
    return if (ref.side == .new) name1(p, col) else name2(p, row, col);
}

const Uses = struct {
    old_new: bool = false,

    fn onExpr(w: *Walker, e: *Expr) WRC {
        if (e.op == TK.DOT and e.left.?.op == TK.ID) {
            const q = e.left.?.token();
            if (std.mem.eql(u8, q, resolve.returning_old) or std.mem.eql(u8, q, resolve.returning_new)) w.e_code = 1;
        }
        return .Continue;
    }

    fn oldNew(p: *Parse, e: *Expr) bool {
        var w: Walker = .{ .parse = p, .expr_callback = onExpr, .select_callback = walker.selectWalkNoop };
        _ = walker.walkExpr(&w, e);
        return w.e_code != 0;
    }
};

/// Expression `e` over the rows `sels` give: in RETURNING the view's row
/// (`label`), around it those before and after the change; in ON CONFLICT
/// DO UPDATE the row that is there and `excluded`, side by side.
fn over(p: *Parse, v: *const View, label: []const u8, e: *Expr, on_conflict: bool, comptime sel: fn (*Parse, *const View, Side) Oom!*Select) Oom!*Expr {
    var from = try fromItem(p, null, try sel(p, v, .new), label);
    if (on_conflict) from = try fromItem(p, from, try sel(p, v, .excluded), "excluded");
    const old_new = !on_conflict and Uses.oldNew(p, e);
    const x = try scalar(p, try newSelect(p, try append(p, null, e, null), from, null));
    if (!old_new) return x;
    from = try fromItem(p, null, try sel(p, v, .old), resolve.returning_old);
    from = try fromItem(p, from, try sel(p, v, .after), resolve.returning_new);
    return scalar(p, try newSelect(p, try append(p, null, x, null), from, null));
}

fn rowSide(p: *Parse, v: *const View, side: Side) Oom!*Select {
    return rowOf(p, v, rowName(v, side));
}

fn anyRow(p: *Parse, v: *const View, _: Side) Oom!*Select {
    // Its columns only.
    const s = try query(p, v, if (v.parent) |pv| try anyRow(p, pv, .new) else null);
    if (hasRowid(v)) s.e_list = try append(p, s.e_list, try name2(p, v.alias, if (v.parent != null) rid else expr_mod.rowidAlias(v.root).?), rid);
    return s;
}

/// Resolve the expressions of `list` over the view's columns, so that a
/// name the view has not is an error (over the row written, it might be
/// a column of the table the view does not show).
fn checkNames(p: *Parse, v: *const View, label: []const u8, list: *ExprList, on_conflict: bool) Error!void {
    var probe: ?*ExprList = null;
    for (list.slice()) |*item| {
        const e = item.expr.?;
        if (isStar(e) or refOf(v, label, e, on_conflict) != null or direct(e)) continue;
        probe = try append(p, probe, try over(p, v, label, (try expr_mod.exprDup(p.arena, e)).?, on_conflict, anyRow), null);
    }
    try resolves(p, try newSelect(p, probe orelse return, null, null));
}

/// Resolve `s`, a query of its own, in a Parse of its own: its error is
/// `p`'s, and the types of the parameters it found.
fn resolves(p: *Parse, s: *Select) Error!void {
    const db = p.db;
    var q: Parse = .{ .db = db, .arena = p.arena, .tail = p.tail, .outer_parse = p, .with = try expr_mod.withDup(p.arena, p.with) };
    defer build.releaseTableRefs(&q);
    const saved = db.parse;
    db.parse = &q;
    defer db.parse = saved;
    select_mod.selectPrep(&q, s, null);
    if (db.malloc_failed) return error.OutOfMemory;
    if (q.n_err > 0) {
        const at = db.err_byte_offset;
        util.errorMsgState(p, null, q.err_state, "{s}", .{q.err_msg orelse "error"});
        db.err_byte_offset = at;
        return error.ParseFailed;
    }
    for (q.xq_param_types.items, 0..) |ty, i| {
        if (ty == 0) continue;
        if (p.xq_param_types.items.len <= i) try p.xq_param_types.appendNTimes(p.arena, 0, i + 1 - p.xq_param_types.items.len);
        if (p.xq_param_types.items[i] == 0) p.xq_param_types.items[i] = ty;
    }
}

/// Whether `e` is a value that names nothing, which the table's column is
/// assigned as it is written (a literal and a parameter are of its type).
fn direct(e: *const Expr) bool {
    return switch (e.op) {
        TK.VARIABLE, TK.STRING, TK.INTEGER, TK.FLOAT, TK.BLOB, TK.NULL => true,
        TK.UMINUS, TK.UPLUS => direct(e.left.?),
        else => false,
    };
}

/// The RETURNING list `list` of a statement written over view `v`, named
/// `label` in it, over the row of the table.
pub fn returning(p: *Parse, v: *const View, label: []const u8, list_arg: ?*ExprList) Error!?*ExprList {
    const list = list_arg orelse return null;
    for (list.slice()) |*item| {
        if (calls(p.db, item.expr.?, .aggregate)) {
            util.errorMsgState(p, null, .of("42803"), "aggregate functions are not allowed in RETURNING", .{});
        } else if (calls(p.db, item.expr.?, .window)) {
            util.errorMsgState(p, null, .of("42P20"), "window functions are not allowed in RETURNING", .{});
        } else continue;
        return error.ParseFailed;
    }
    try checkNames(p, v, label, list, false);
    var out: ?*ExprList = null;
    var numbers: std.ArrayList(i16) = .empty;
    defer p.xq_returning = .{ .tab = v.tab, .cols = numbers.items };
    for (list.slice()) |*item| {
        const e = item.expr.?;
        if (e.op == TK.ASTERISK or (isStar(e) and ctype.eqlNoCase(e.left.?.token(), label))) {
            for (v.cols, 0..) |c, i| out = try append(p, out, try refValue(p, v, .{ .side = .new, .col = .{ .col = i } }), c.name);
            for (1..v.cols.len + 1) |i| try numbers.append(p.arena, @intCast(i));
            continue;
        }
        if (!isStar(e)) if (refOf(v, label, e, false)) |ref| {
            out = try append(p, out, try refValue(p, v, ref), switch (ref.col) {
                .col => |i| v.cols[i].name,
                .rid => rid,
            });
            if (item.e_name) |n| if (item.fg.e_ename == .name) {
                out.?.last().e_name = n;
            };
            try numbers.append(p.arena, switch (ref.col) {
                .col => |i| @intCast(i + 1),
                .rid => 0,
            });
            continue;
        };
        // (A star of the row's other names is expanded later.)
        if (!isStar(e)) try numbers.append(p.arena, 0);
        out = try append(p, out, if (isStar(e) or direct(e)) e else try over(p, v, label, e, false, rowSide), null);
        out.?.last().e_name = item.e_name;
        out.?.last().fg.e_ename = item.fg.e_ename;
    }
    return out;
}

/// An expression of ON CONFLICT DO UPDATE.
fn upsertValue(p: *Parse, v: *const View, label: []const u8, e: *Expr) Oom!*Expr {
    if (direct(e)) return e;
    if (refOf(v, label, e, true)) |ref| {
        // (A bare name is of both rows.)
        const col = switch (ref.col) {
            .col => |i| v.cols[i].root,
            .rid => null,
        };
        if (col) |c| return name2(p, rowName(v, ref.side), c);
    }
    return over(p, v, label, e, true, rowSide);
}

/// ON CONFLICT of an INSERT into view `v` (named `label`), in place: the
/// target's names the table's columns, the values and the WHERE of DO
/// UPDATE (whose SET names the table's columns already) over the rows.
pub fn upsert(p: *Parse, v: *const View, label: []const u8, u: *int.Upsert) Error!void {
    if (u.target) |t| for (t.slice()) |*item| {
        item.expr = try inlined(p, v, item.expr.?);
    };
    if (u.target_where) |w| u.target_where = try inlined(p, v, w);
    var all: ?*ExprList = null;
    if (u.set) |s| for (s.slice()) |*item| {
        all = try append(p, all, item.expr.?, null);
    };
    if (u.where) |w| all = try append(p, all, w, null);
    try checkNames(p, v, label, all orelse return, true);
    if (u.set) |s| for (s.slice()) |*item| {
        item.expr = try upsertValue(p, v, label, item.expr.?);
    };
    if (u.where) |w| u.where = try upsertValue(p, v, label, w);
}

/// `e` with each column of the view the expression it stands for, down to
/// the table: what an index of the table is compared with.
fn inlined(p: *Parse, v: *const View, e: *Expr) Error!*Expr {
    if (columnName(e)) |z| {
        const i = v.column(z) orelse {
            util.errorMsgState(p, null, .of("42703"), "no such column: {s}", .{z});
            if (e.w.ofst > 0) p.db.err_byte_offset = e.w.ofst;
            return error.ParseFailed;
        };
        if (v.cols[i].root) |r| return name1(p, r);
        const s = try query(p, v, null);
        const x = s.e_list.?.at(i).expr.?;
        return if (v.parent) |pv| inlined(p, pv, x) else x;
    }
    if (e.useXSelect()) {
        util.errorMsgState(p, null, .of("0A000"), "a subquery in ON CONFLICT on a view is not supported", .{});
        return error.ParseFailed;
    }
    if (e.left) |x| e.left = try inlined(p, v, x);
    if (e.right) |x| e.right = try inlined(p, v, x);
    if (e.useXList()) if (e.x.list) |l| for (l.slice()) |*item| if (item.expr) |x| {
        item.expr = try inlined(p, v, x);
    };
    return e;
}

/// WITH CHECK OPTION: each row the statement writes must be one the WHERE
/// of each of `views` keeps, asked in their order.
pub fn addChecks(p: *Parse, views: []const *const View) Oom!void {
    var checks: std.ArrayList(int.ViewCheck) = .empty;
    for (views) |v| {
        if (!v.hasWhere()) continue;
        const s = try query(p, v, try baseRow(p, v, v.root.name));
        s.e_list = try append(p, null, s.where.?, null);
        s.where = null;
        try checks.append(p.arena, .{ .view = v.tab.name, .expr = try scalar(p, s) });
    }
    if (checks.items.len == 0) return;
    if (!p.returning) build.addReturning(p, null);
    if (p.returning) p.u1.d.returning.?.xq_checks = checks.items;
}

// ============================================================= statements

/// The FROM of the statement's rows: the view's, and the statement's own
/// items `from` (several are a group of theirs).
fn joined(p: *Parse, v: *const View, label: []const u8, from: ?*SrcList) Oom!?*SrcList {
    const l = try fromItem(p, null, try rows(p, v), label) orelse return null;
    const f = from orelse return l;
    if (f.len() == 1) return build.srcListAppendList(p, l, f);
    const sub = try select_mod.selectNew(p, null, f, null, null, null, null, .{ .NestedFrom = true }, null);
    return build.srcListAppendList(p, l, try build.srcListAppendFromTerm(p, null, null, null, .{}, sub, null));
}

/// UPDATE of view `v`, named `label`: `changes` assigns columns of the
/// table (Col.root).
pub fn update(p: *Parse, v: *const View, label: []const u8, changes: *ExprList, from: ?*SrcList, where: ?*Expr, on_error: int.OE) Oom!void {
    const new = "xq_new";
    var list = try append(p, null, try name2(p, label, rid), rid);
    for (changes.slice(), 0..) |*item, i| {
        const e = item.expr.?;
        if (direct(e)) {
            // Of the column's type (update.zig's, without a FROM).
            const j = build.columnIndex(v.root, item.e_name.?);
            if (typing.active(p.db) and j >= 0) typing.assign(p, e, try resolve.tableColumnType(p, v.root, @intCast(j)), v.root.cols[@intCast(j)].name());
            continue;
        }
        const name = try std.fmt.allocPrint(p.arena, "xq_v{d}", .{i + 1});
        list = try append(p, list, e, name);
        item.expr = try name2(p, new, name);
    }
    const sel = try newSelect(p, list, try joined(p, v, label, from), where);
    const tgt = try build.srcListAppendList(p, (try target(p, v)) orelse return, try fromItem(p, null, sel, new));
    const id = try name2(p, v.root.name, expr_mod.rowidAlias(v.root).?);
    update_mod.update(p, tgt, changes, try expr_mod.pExpr(p, TK.EQ, id, try name2(p, new, rid)), on_error, null, null, null);
}

/// DELETE of view `v`, named `label`.
pub fn delete(p: *Parse, v: *const View, label: []const u8, from: ?*SrcList, where: ?*Expr) Error!void {
    const sel = try newSelect(p, try append(p, null, try name2(p, label, rid), rid), try joined(p, v, label, from), where);
    // In the statement a name it has not could be the table's.
    try resolves(p, (try expr_mod.selectDup(p.arena, sel)).?);
    const in = try expr_mod.pExpr(p, TK.IN, try name1(p, expr_mod.rowidAlias(v.root).?), null);
    expr_mod.pExprAddSelect(p, in, sel);
    delete_mod.deleteFrom(p, try target(p, v), in, null, null);
}

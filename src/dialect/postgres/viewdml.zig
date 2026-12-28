//! PostgreSQL's automatically updatable views: which views INSERT,
//! UPDATE, DELETE and MERGE may write, PostgreSQL's errors for the
//! others, and the options of a view (WITH CHECK OPTION).
//!
//! The parser calls insert(), update() and deleteFrom() with the
//! statement read. If its target is a view (without an INSTEAD OF trigger
//! of a SQLite schema), the checks of parse analysis and of
//! rewriteTargetView() are made, the columns the statement assigns are
//! named as the table's, and the statement gets a tree.Through:
//! sql/view_dml.zig, which reads the view from the query the schema keeps,
//! does the rest when it is lowered. MERGE (dml.zig) and data-modifying
//! WITH write views by such statements.
//!
//! The options of a view are kept in its catalog entry `options_key` as
//! pg_class.reloptions shows them (`{check_option=local}`): the text of
//! the view does not have them, as pg_get_viewdef() does not.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const tree = @import("../../ir/tree.zig");
const build = @import("../../sql/build.zig");
const trigger = @import("../../sql/trigger.zig");
const view_dml = @import("../../sql/view_dml.zig");
const prepare = @import("../../sql/prepare.zig");
const catalog = @import("../../catalog/catalog.zig");
const catalog_funcs = @import("catalog_funcs.zig");
const parser = @import("parser.zig");
const Violation = @import("../dialect.zig").Violation;
const Desugar = @import("../../ir/desugar.zig").Desugar;

const Parser = parser.Parser;
const Error = parser.Error;
const Name = tree.Name;
const View = view_dml.View;
const Why = view_dml.Why;
const Allocator = std.mem.Allocator;

pub const Op = enum {
    insert,
    update,
    delete,

    fn token(op: Op) u8 {
        return switch (op) {
            .insert => int.TK.INSERT,
            .update => int.TK.UPDATE,
            .delete => int.TK.DELETE,
        };
    }
};

/// The view as PostgreSQL's errors name it.
pub fn nameOf(v: *const View) []const u8 {
    return Violation.bare(v.tab.name);
}

/// PostgreSQL's DETAIL (or HINT) of a view that is not automatically
/// updatable.
pub fn detail(why: Why) []const u8 {
    return switch (why) {
        .compound => "Views containing UNION, INTERSECT, or EXCEPT are not automatically updatable.",
        .not_single => "Views that do not select from a single table or view are not automatically updatable.",
        .distinct => "Views containing DISTINCT are not automatically updatable.",
        .group_by => "Views containing GROUP BY are not automatically updatable.",
        .having => "Views containing HAVING are not automatically updatable.",
        .with => "Views containing WITH are not automatically updatable.",
        .limit => "Views containing LIMIT or OFFSET are not automatically updatable.",
        .aggregate => "Views that return aggregate functions are not automatically updatable.",
        .window => "Views that return window functions are not automatically updatable.",
        .srf => "Views that return set-returning functions are not automatically updatable.",
        .no_columns => "Views that have no updatable columns are not automatically updatable.",
    };
}

/// What view `t` is to a statement that writes it.
pub fn describe(ps: *Parser, t: *int.Table) Error!*const View {
    return view_dml.describe(ps.p.?, t) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.ParseFailed => {
            ps.err_in_parse = true;
            return error.ParseFailed;
        },
    };
}

/// Whether `t` has an INSTEAD OF trigger for `op` (a view's triggers are
/// all such).
pub fn hasTrigger(p: *int.Parse, t: *int.Table, op: Op) bool {
    var it = trigger.triggerList(p, t);
    while (it) |x| : (it = x.next) if (x.op == op.token() and !x.returning) return true;
    return false;
}

/// The view `q` is, if a statement `op` of it writes its table.
fn viewAt(ps: *Parser, q: tree.QName, op: Op) Error!?*const View {
    const p = ps.p orelse return null;
    try ps.readSchema();
    const t = build.findTable(p.db, q.name.text, if (q.schema) |s| s.text else null) orelse return null;
    if (!t.isView() or hasTrigger(p, t, op)) return null;
    return try describe(ps, t);
}

// ================================================================ errors

pub fn noColumn(ps: *Parser, c: Name, v: *const View) Error {
    return ps.c.failState(c.pos, .of("42703"), "column \"{s}\" of relation \"{s}\" does not exist", .{ c.text, nameOf(v) });
}

/// PostgreSQL's error of a statement `op` on a view not automatically
/// updatable.
pub fn refuse(ps: *Parser, v: *const View, op: Op, why: Why) Error {
    const a = ps.arena;
    const verb, const ing, const rule = switch (op) {
        .insert => .{ "insert into", "inserting into", "INSERT" },
        .update => .{ "update", "updating", "UPDATE" },
        .delete => .{ "delete from", "deleting from", "DELETE" },
    };
    return ps.failFields(null, .of("55000"), .{
        .message = try std.fmt.allocPrint(a, "cannot {s} view \"{s}\"", .{ verb, nameOf(v) }),
        .detail = detail(why),
        .hint = if (ps.in_merge)
            try std.fmt.allocPrint(a, "To enable {s} the view using MERGE, provide an INSTEAD OF {s} trigger.", .{ ing, rule })
        else
            try std.fmt.allocPrint(a, "To enable {s} the view, provide an INSTEAD OF {s} trigger or an unconditional ON {s} DO INSTEAD rule.", .{ ing, rule, rule }),
    });
}

/// Why view `v` cannot be written, in PostgreSQL's words (`why`: what the
/// query of the schema tells).
pub fn reason(ps: *Parser, v: *const View, why: Why) Error!Why {
    if (try printed(ps, v)) |w| return w;
    // A call of a select list the parser moved to FROM (selectListSrfs()).
    if (why == .not_single) if (v.tab.u.view.select.?.src) |src| for (src.slice()) |*it| {
        if (it.alias) |z| if (std.mem.startsWith(u8, z, "xq_srf")) return .srf;
    };
    return why;
}

/// Why view `v` is not automatically updatable, from its query as
/// pg_get_viewdef() prints it (null if it does not print it): the query of the schema is SQLite's, where DISTINCT
/// ON or unnest() are other queries.
fn printed(ps: *Parser, v: *const View) Error!?Why {
    const p = ps.p.?;
    const a = ps.arena;
    const text = (try catalog_funcs.viewText(p.db, a, catalog.schemaName(p.db, v.tab), v.tab.name)) orelse return null;
    const z = try a.dupeSentinel(u8, std.mem.trim(u8, text, " \t\r\n;"), 0);
    var sub = Parser.init(a, z, 0, null, .{}) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return null,
    };
    sub.p = p;
    sub.schema_read = true;
    const sel = sub.select() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return null,
    };
    return treeWhy(&sub, sel);
}

fn callsIn(p: *int.Parse, cols: []const tree.ResultCol, comptime pred: fn (*int.Parse, *const tree.Func) bool) bool {
    for (cols) |rc| if (rc == .expr and Desugar.callIn(p, rc.expr.e, pred)) return true;
    return false;
}

fn isSeries(_: *int.Parse, f: *const tree.Func) bool {
    return std.mem.eql(u8, f.name.text, "generate_series");
}

/// view_query_is_auto_updatable() of the query `sel` just read by `ps`,
/// in its order.
fn treeWhy(ps: *Parser, sel_arg: *const tree.Select) Error!?Why {
    const p = ps.p.?;
    var sel = sel_arg;
    while (sel.body.* == .nested and sel.with == null and sel.limit == null and sel.offset == null) sel = sel.body.nested;
    const core = switch (sel.body.*) {
        .core => |c| c,
        .compound => return .compound,
        else => return .not_single,
    };
    if (core.distinct or core.distinct_on.len > 0) return .distinct;
    if (core.group_by.len > 0 or core.grouping_sets != null) return .group_by;
    if (core.having != null) return .having;
    if (sel.with != null) return .with;
    if (sel.limit != null or sel.offset != null) return .limit;
    if (callsIn(p, core.cols, Desugar.aggregateCall)) return .aggregate;
    if (callsIn(p, core.cols, Desugar.windowCall)) return .window;
    if (ps.srf_lists.contains(core) or callsIn(p, core.cols, isSeries)) return .srf;
    if (core.from.len != 1 or core.from[0].source != .table) return .not_single;
    const q = core.from[0].source.table;
    const base = build.findTable(p.db, q.name.text, if (q.schema) |s| s.text else null) orelse return .not_single;
    if (base.isVirtual() or catalog.matview.is(p.db, base)) return .not_single;
    if (base.isView()) build.viewGetColumnNames(p, base) catch {
        ps.err_in_parse = true;
        return error.ParseFailed;
    };
    for (core.cols) |rc| {
        if (rc != .expr) return null;
        const e = rc.expr.e;
        if (e.kind == .column and build.columnIndex(base, e.kind.column[e.kind.column.len - 1].text) >= 0) return null;
    }
    return .no_columns;
}

const system_columns = std.StaticStringMap(void).initComptime(.{
    .{ "ctid", {} }, .{ "xmin", {} }, .{ "xmax", {} }, .{ "cmin", {} }, .{ "cmax", {} }, .{ "tableoid", {} },
});

/// PostgreSQL's error of an assignment to column `i` of view `v`, which
/// is not one of what the view reads.
pub fn refuseColumn(ps: *Parser, v: *const View, i: usize, verb: []const u8) Error {
    const c = v.cols[i];
    const why: []const u8 = blk: {
        if (c.system) break :blk "refer to system columns";
        const e = c.expr orelse break :blk "are not columns of their base relation";
        // A system column as the parser writes it (tableoid: a call).
        if (e.op == int.TK.ID and system_columns.has(e.token())) break :blk "refer to system columns";
        if (e.op == int.TK.CAST) if (e.left) |l| if (l.op == int.TK.FUNCTION and std.mem.eql(u8, l.token(), "xq_pg_regclass") and l.useXList()) {
            const arg = l.x.list.?.at(0).expr.?;
            if (arg.op == int.TK.STRING and std.mem.startsWith(u8, arg.token(), "\"")) break :blk "refer to system columns";
        };
        if (e.op == int.TK.ID and std.ascii.eqlIgnoreCase(e.token(), v.alias)) break :blk "return whole-row references";
        break :blk "are not columns of their base relation";
    };
    return ps.failFields(null, .of("0A000"), .{
        .message = try std.fmt.allocPrint(ps.arena, "cannot {s} column \"{s}\" of view \"{s}\"", .{ verb, c.name, nameOf(v) }),
        .detail = try std.fmt.allocPrint(ps.arena, "View columns that {s} are not updatable.", .{why}),
    });
}

fn assignedTwice(ps: *Parser, name: []const u8) Error {
    return ps.c.failState(null, .of("42601"), "multiple assignments to same column \"{s}\"", .{name});
}

/// The errors of rewriteTargetView() for a statement `op` that assigns
/// `cols` of view `v`: those of the view, then of the view it reads.
/// `verb`: of the error of a column.
pub fn writable(ps: *Parser, v: *const View, op: Op, cols: []const usize, verb: []const u8) Error!void {
    const list = try ps.arena.dupe(usize, cols);
    var level: ?*const View = v;
    while (level) |x| : (level = x.parent) {
        if (x.why) |w| return refuse(ps, x, op, try reason(ps, x, w));
        if (op != .delete and !x.updatable()) return refuse(ps, x, op, .no_columns);
        for (list) |i| if (x.cols[i].base == null) return refuseColumn(ps, x, i, verb);
        for (list, 0..) |*i, k| {
            i.* = x.cols[i.*].base.?;
            for (list[0..k]) |y| if (y == i.*) return assignedTwice(ps, x.base.cols[i.*].name());
        }
    }
    if (op != .insert and !view_dml.hasRowid(v)) return ps.c.failState(null, .of("0A000"), "{s} of view \"{s}\" is not supported: its table has no rowid", .{ if (op == .update) "UPDATE" else "DELETE", nameOf(v) });
}

// ============================================================ statements

fn through(ps: *Parser, v: *const View, q: tree.QName, alias: ?Name, checked: bool) Error!tree.Through {
    const p = ps.p.?;
    return .{
        .view = v,
        .name = q,
        .table = .{
            .schema = .{ .text = catalog.schemaName(p.db, v.root), .pos = q.name.pos },
            .name = .{ .text = v.root.name, .pos = q.name.pos },
        },
        .label = alias orelse q.name,
        .checks = if (checked) try checks(ps, v) else &.{},
    };
}

fn rootName(v: *const View, i: usize, pos: u32) Name {
    return .{ .text = v.cols[i].root.?, .pos = pos };
}

/// INSERT into a view.
pub fn insert(ps: *Parser, ins: *tree.Insert) Error!void {
    const v = (try viewAt(ps, ins.table, .insert)) orelse return;
    const a = ps.arena;
    // The columns of the view the values are for.
    var cols: std.ArrayList(usize) = .empty;
    var names: std.ArrayList(Name) = .empty;
    const n = if (ins.source) |s| width(ps, s) else null;
    if (ins.cols.len > 0) {
        for (ins.cols) |c| {
            const i = v.column(c.text) orelse return noColumn(ps, c, v);
            for (cols.items) |x| if (x == i) return ps.c.failState(c.pos, .of("42701"), "column \"{s}\" specified more than once", .{c.text});
            try cols.append(a, i);
            try names.append(a, c);
        }
    } else if (ins.source != null) for (0..@min(n orelse v.cols.len, v.cols.len)) |i| {
        try cols.append(a, i);
        try names.append(a, .{ .text = v.cols[i].name, .pos = ins.pos });
    };
    if (n) |k| {
        if (k > cols.items.len) return ps.c.failState(valueAt(ins.source.?, cols.items.len), .of("42601"), "INSERT has more expressions than target columns", .{});
        if (k < cols.items.len) return ps.c.failState(names.items[k].pos, .of("42601"), "INSERT has more target columns than expressions", .{});
    }
    try writable(ps, v, .insert, cols.items, "insert into");

    const label = ins.alias orelse ins.table.name;
    if (ins.on_conflict) |oc| if (oc.update) |items| {
        const set = try targets(ps, v, items);
        try writable(ps, v, .insert, set, "insert into");
        for (items) |*it| {
            if (it.multi and it.value.kind != .row and it.cols.len > 1) return ps.unsupported(it.value.pos, "assigning a subquery to several columns of a view in ON CONFLICT");
            // (A bare name is of both rows: `a[1] = x` reads the view's.)
            if (elementOf(it)) |e| {
                const q = try a.alloc(Name, 2);
                q[0] = .{ .text = label.text, .pos = e.pos };
                q[1] = e.kind.column[0];
                e.kind = .{ .column = q };
            }
        }
        oc.update = try assigned(ps, v, items);
    };
    ins.through = try through(ps, v, ins.table, ins.alias, true);
    ins.table = ins.through.?.table;
    ins.alias = null;
    const out = try a.alloc(Name, cols.items.len);
    for (out, cols.items, names.items) |*x, i, c| x.* = rootName(v, i, c.pos);
    ins.cols = out;
}

/// UPDATE of a view.
pub fn update(ps: *Parser, u: *tree.Update) Error!void {
    const v = (try viewAt(ps, u.table, .update)) orelse return;
    try writable(ps, v, .update, try targets(ps, v, u.sets), "update");
    try notCurrentOf(ps, u.where);
    u.sets = try assigned(ps, v, u.sets);
    u.through = try through(ps, v, u.table, u.alias, true);
}

/// DELETE of a view.
pub fn deleteFrom(ps: *Parser, d: *tree.Delete) Error!void {
    const v = (try viewAt(ps, d.table, .delete)) orelse return;
    try writable(ps, v, .delete, &.{}, "delete from");
    try notCurrentOf(ps, d.where);
    d.through = try through(ps, v, d.table, d.alias, false);
}

fn notCurrentOf(ps: *Parser, where: ?*const tree.Expr) Error!void {
    const w = where orelse return;
    if (w.kind != .compare or w.kind.compare.r.kind != .func) return;
    if (std.mem.eql(u8, w.kind.compare.r.kind.func.name.text, "xq_pg_cursor_rowid")) return ps.c.failState(null, .of("0A000"), "WHERE CURRENT OF on a view is not implemented", .{});
}

/// `a[i] = x` (parser.zig's setList(): a call that reads the column): the
/// column read.
fn elementOf(it: *const tree.SetItem) ?*tree.Expr {
    if (it.multi or it.value.kind != .func) return null;
    const f = it.value.kind.func;
    if (!std.mem.eql(u8, f.name.text, "xq_pg_array_set") or f.args.len == 0) return null;
    const e = f.args[0];
    return if (e.kind == .column and e.kind.column.len == 1 and std.mem.eql(u8, e.kind.column[0].text, it.cols[0].text)) e else null;
}

/// The columns of view `v` the SET items assign.
pub fn targets(ps: *Parser, v: *const View, items: []const tree.SetItem) Error![]usize {
    var out: std.ArrayList(usize) = .empty;
    for (items) |it| {
        if (it.multi and it.value.kind == .row and it.value.kind.row.len != it.cols.len)
            return ps.c.failState(it.value.pos, .of("42601"), "number of columns does not match number of values", .{});
        for (it.cols) |c| try out.append(ps.arena, v.column(c.text) orelse return noColumn(ps, c, v));
    }
    for (out.items, 0..) |i, k| for (out.items[0..k]) |x| if (x == i) return assignedTwice(ps, v.cols[i].name);
    return out.items;
}

/// SET items of view `v` as its table's: a row one item for each column,
/// and DEFAULT NULL (a view's column has no default).
fn assigned(ps: *Parser, v: *const View, items: []const tree.SetItem) Error![]tree.SetItem {
    const a = ps.arena;
    var out: std.ArrayList(tree.SetItem) = .empty;
    for (items) |it| {
        const cols = try a.alloc(Name, it.cols.len);
        for (cols, it.cols) |*x, c| x.* = rootName(v, v.column(c.text).?, c.pos);
        if (it.multi and it.value.kind != .row) {
            try out.append(a, .{ .cols = cols, .multi = true, .value = it.value });
            continue;
        }
        const one = [1]*tree.Expr{it.value};
        const values: []const *tree.Expr = if (it.multi) it.value.kind.row else &one;
        for (values, 0..) |e, i| try out.append(a, .{
            .cols = cols[i .. i + 1],
            .multi = false,
            .value = if (e.kind == .default) try tree.expr(a, e.pos, e.end, .null) else e,
        });
    }
    return out.items;
}

/// The number of columns query `s` gives, if the tree and the schema
/// tell.
fn width(ps: *Parser, s: *const tree.Select) ?usize {
    var b = s.body;
    while (true) switch (b.*) {
        .values => |rows| return rows[0].len,
        .core => |c| {
            var n: usize = 0;
            for (c.cols) |rc| switch (rc) {
                .expr => n += 1,
                .star => {
                    // A WITH query may be what a name is.
                    if (s.with != null) return null;
                    for (c.from) |*it| n += itemWidth(ps, it) orelse return null;
                },
                .table_star => |ts| {
                    if (s.with != null) return null;
                    const q = ts.names[ts.names.len - 1].text;
                    n += for (c.from) |*it| {
                        const name = if (it.alias) |al| al.name.text else if (it.source == .table) it.source.table.name.text else continue;
                        if (std.ascii.eqlIgnoreCase(name, q)) break itemWidth(ps, it) orelse return null;
                    } else return null;
                },
            };
            return n;
        },
        .compound => |x| b = x.left,
        .nested => |x| return width(ps, x),
    };
}

fn itemWidth(ps: *Parser, it: *const tree.FromItem) ?usize {
    if (it.natural or it.using.len > 0) return null;
    switch (it.source) {
        .subquery => |s| return width(ps, s),
        .table => |q| {
            const p = ps.p.?;
            if (q.schema == null) for (ps.cte_names.items) |c| if (std.mem.eql(u8, c, q.name.text)) return null;
            const t = build.findTable(p.db, q.name.text, if (q.schema) |s| s.text else null) orelse return null;
            if (t.isView()) build.viewGetColumnNames(p, t) catch return null;
            var n: usize = 0;
            for (t.cols) |*c| if (!c.col_flags.HIDDEN) {
                n += 1;
            };
            return n;
        },
        else => return null,
    }
}

/// Where value `n` of the rows of `s` is.
fn valueAt(s: *const tree.Select, n: usize) ?usize {
    var b = s.body;
    while (true) switch (b.*) {
        .values => |rows| return if (n < rows[0].len) rows[0][n].pos else null,
        .core => |c| {
            for (c.cols, 0..) |rc, i| switch (rc) {
                .expr => |x| if (i == n) return x.e.pos,
                .star => |at| return at,
                .table_star => |ts| return ts.names[0].pos,
            };
            return null;
        },
        .compound => |x| b = x.left,
        .nested => |x| b = x.body,
    };
}

// =============================================================== options

/// The catalog's entry of a view's options.
pub const options_key = "pg.reloptions";

const CheckOption = enum { none, local, cascaded };

/// The options of view `t` as an array's text (`{a=b,...}`), if any.
pub fn optionsOf(db: *int.Sqlite3, t: *const int.Table) ?[]const u8 {
    const m = (catalog.metaOf(db, t) catch null) orelse return null;
    return m.value("", options_key);
}

fn checkOption(db: *int.Sqlite3, t: *const int.Table) CheckOption {
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, optionsOf(db, t) orelse return .none, "{}"), ',');
    while (it.next()) |o| {
        if (std.ascii.eqlIgnoreCase(o, "check_option=local")) return .local;
        if (std.ascii.eqlIgnoreCase(o, "check_option=cascaded")) return .cascaded;
    }
    return .none;
}

/// The views whose WHERE a row written through `v` must meet, the
/// innermost first (rewriteTargetView(): CASCADED holds for the views
/// under it too).
fn checks(ps: *Parser, v: *const View) Error![]const *const View {
    var out: std.ArrayList(*const View) = .empty;
    var cascaded = false;
    var level: ?*const View = v;
    while (level) |x| : (level = x.parent) {
        const o = checkOption(ps.p.?.db, x.tab);
        cascaded = cascaded or o == .cascaded;
        if (cascaded or o == .local) try out.append(ps.arena, x);
    }
    std.mem.reverse(*const View, out.items);
    return out.items;
}

const Option = struct { name: []const u8, value: []const u8 };

/// `(name [= value], ...)` of WITH or SET.
fn optionList(ps: *Parser, reset: bool) Error![]Option {
    const a = ps.arena;
    var out: std.ArrayList(Option) = .empty;
    _ = try ps.c.expect(.lparen);
    while (true) {
        const n = try ps.anyName();
        if (ps.c.peek().kind == .dot) return ps.c.failState(null, .of("22023"), "unrecognized parameter namespace \"{s}\"", .{n.text});
        var o: Option = .{ .name = n.text, .value = "true" };
        if (ps.c.eatOp("=")) {
            if (reset) return ps.c.failState(null, .of("42601"), "RESET must not include values for parameters", .{});
            const sign: []const u8 = if (ps.c.eatOp("-")) "-" else "";
            const t = ps.c.peek();
            switch (t.kind) {
                .word, .quoted_ident, .string, .integer, .float => ps.c.skip(),
                else => return ps.c.syntaxError(),
            }
            o.value = try std.mem.concat(a, u8, &.{ sign, ps.val(t) });
        }
        try out.append(a, o);
        if (!ps.c.eat(.comma)) break;
    }
    _ = try ps.c.expect(.rparen);
    return out.items;
}

/// PostgreSQL's errors of the options `list` of a view.
fn checkOptions(ps: *Parser, list: []const Option) Error!void {
    for (list, 0..) |o, k| {
        for (list[0..k]) |x| if (std.mem.eql(u8, x.name, o.name)) return ps.c.failState(null, .of("22023"), "parameter \"{s}\" specified more than once", .{o.name});
        if (std.mem.eql(u8, o.name, "check_option")) {
            if (!std.ascii.eqlIgnoreCase(o.value, "local") and !std.ascii.eqlIgnoreCase(o.value, "cascaded")) return ps.failFields(null, .of("22023"), .{
                .message = try std.fmt.allocPrint(ps.arena, "invalid value for enum option \"check_option\": {s}", .{o.value}),
                .detail = "Valid values are \"local\" and \"cascaded\".",
            });
        } else if (std.mem.eql(u8, o.name, "security_barrier") or std.mem.eql(u8, o.name, "security_invoker")) {
            if (!isBool(o.value)) return ps.c.failState(null, .of("22023"), "invalid value for boolean option \"{s}\": {s}", .{ o.name, o.value });
        } else return ps.c.failState(null, .of("22023"), "unrecognized parameter \"{s}\"", .{o.name});
    }
}

/// parse_bool().
fn isBool(z: []const u8) bool {
    if (z.len == 0) return false;
    for ([_][]const u8{ "true", "false", "yes", "no" }) |w| if (z.len <= w.len and std.ascii.eqlIgnoreCase(w[0..z.len], z)) return true;
    for ([_][]const u8{ "on", "of", "off", "1", "0" }) |w| if (std.ascii.eqlIgnoreCase(w, z)) return true;
    return false;
}

fn optionsText(a: Allocator, list: []const Option) Error!?[]const u8 {
    if (list.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    for (list, 0..) |o, i| try out.print(a, "{s}{s}={s}", .{ if (i == 0) "{" else ",", o.name, o.value });
    try out.append(a, '}');
    return out.items;
}

fn has(list: []const Option, name: []const u8) bool {
    for (list) |o| if (std.mem.eql(u8, o.name, name)) return true;
    return false;
}

fn notCheckable(ps: *Parser, why: Why) Error {
    return ps.failFields(null, .of("0A000"), .{
        .message = "WITH CHECK OPTION is supported only on automatically updatable views",
        .hint = detail(why),
    });
}

/// `WITH (option, ...)` of CREATE VIEW, after its columns.
pub fn createOptions(ps: *Parser) Error![]const Option {
    return if (ps.c.eatKw("with")) optionList(ps, false) else &.{};
}

/// A word that is not one of the lexer's keywords.
fn eatWord(ps: *Parser, word: []const u8) bool {
    const t = ps.c.peek();
    if (t.kind != .word or !std.ascii.eqlIgnoreCase(ps.val(t), word)) return false;
    ps.c.skip();
    return true;
}

/// `WITH [LOCAL | CASCADED] CHECK OPTION` after the query of CREATE VIEW
/// `v`, and its options (createOptions()) checked and kept in the tree.
pub fn createEnd(ps: *Parser, v: *tree.CreateView, given: []const Option) Error!void {
    var list: std.ArrayList(Option) = .empty;
    try list.appendSlice(ps.arena, given);
    if (ps.c.eatKw("with")) {
        const local = ps.c.eatKw("local");
        if (!local) _ = eatWord(ps, "cascaded");
        try ps.c.expectKw("check");
        if (!eatWord(ps, "option")) return ps.c.syntaxError();
        try list.append(ps.arena, .{ .name = "check_option", .value = if (local) "local" else "cascaded" });
    }
    try checkOptions(ps, list.items);
    if (has(list.items, "check_option") and ps.p != null) {
        try ps.readSchema();
        if (try treeWhy(ps, v.select)) |why| return notCheckable(ps, why);
    }
    if (try optionsText(ps.arena, list.items)) |z| v.entry = .{ .key = options_key, .value = z };
}

/// `SET (option, ...)` or `RESET (option, ...)` of ALTER VIEW, to the end
/// of the statement; what it says of the options of a view.
pub const Change = struct { set: bool, list: []const Option };

pub fn change(ps: *Parser) Error!Change {
    const set = ps.c.eatKw("set");
    if (!set) try ps.c.expectKw("reset");
    const list = try optionList(ps, !set);
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
    return .{ .set = set, .list = list };
}

/// ALTER VIEW `t` with `c`: the new options are written when the
/// statement runs.
pub fn alter(ps: *Parser, t: *int.Table, c: Change) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    var list: std.ArrayList(Option) = .empty;
    // The options it has and keeps, then those given.
    if (optionsOf(p.db, t)) |z| {
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, z, "{}"), ',');
        while (it.next()) |o| {
            const eq = std.mem.indexOfScalar(u8, o, '=') orelse continue;
            if (!has(c.list, o[0..eq])) try list.append(a, .{ .name = try a.dupe(u8, o[0..eq]), .value = try a.dupe(u8, o[eq + 1 ..]) });
        }
    }
    if (c.set) try list.appendSlice(a, c.list);
    try checkOptions(ps, list.items);
    if (has(list.items, "check_option")) {
        const v = try describe(ps, t);
        if (v.why) |w| return notCheckable(ps, try reason(ps, v, w));
        if (!v.updatable()) return notCheckable(ps, .no_columns);
    }
    catalog.codeSet(p, catalog.schemaName(p.db, t), t.name, "", options_key, try optionsText(a, list.items));
}

// ================================================================= tests

const Conn = @import("../../sql/sql_test.zig").Conn;
const main_mod = @import("../../sql/main.zig");

test "pg: INSERT, UPDATE and DELETE through a view" {
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.postgres});
    var c: Conn = undefined;
    try c.open();
    defer c.close();
    main_mod.setDialect(c.db, .postgres);
    try c.exec(
        \\CREATE TABLE t (id int PRIMARY KEY, a int DEFAULT 7, b text);
        \\CREATE VIEW v AS SELECT id AS k, a, a + 1 AS a1, b AS a_b FROM t WHERE a < 100;
        \\CREATE VIEW w AS SELECT k AS b, a AS id FROM v WHERE k > 0 WITH CHECK OPTION;
    );
    try c.expectRows("INSERT INTO v (k, a) VALUES (1, 10), (2, DEFAULT) RETURNING *, new.a1 - old.a1", "1|10|11|NULL|NULL\n2|7|8|NULL|NULL\n");
    // The names are the view's, whatever the table's columns are called.
    try c.expectRows("UPDATE w SET id = b * 10 + id WHERE b = 2 RETURNING b, id, old.id", "2|27|7\n");
    try c.expectRows("DELETE FROM w USING t AS o WHERE o.id = w.b AND w.id = 10 RETURNING w.*", "1|10\n");
    try c.expectError("DELETE FROM w WHERE a = 27", "column \"a\" does not exist");
    try c.expectRows("INSERT INTO w VALUES (2, 1) ON CONFLICT (b) DO UPDATE SET id = w.id + excluded.id RETURNING *", "2|28\n");
    // WITH CHECK OPTION is CASCADED: the WHERE of v too.
    try c.expectError("UPDATE w SET id = 100", "new row violates check option for view \"v\"\nDETAIL:  Failing row contains (2, 100, null).");
    try c.expectError("INSERT INTO w VALUES (0, 1)", "new row violates check option for view \"w\"\nDETAIL:  Failing row contains (0, 1, null).");
    try c.exec("ALTER VIEW w RESET (check_option)");
    try c.expectRows("UPDATE w SET id = 100 RETURNING *", "2|100\n");
    // SQLite's dialect has none of it.
    main_mod.setDialect(c.db, .sqlite);
    try c.expectError("UPDATE w SET id = 1", "cannot modify w because it is a view");
    try c.expectError("INSERT INTO v (k) VALUES (1)", "cannot modify v because it is a view");
    try c.expectRows("SELECT sql FROM sqlite_schema WHERE name = 'w'", "CREATE VIEW \"w\" AS SELECT \"k\" AS \"b\", \"a\" AS \"id\" FROM \"v\" WHERE (\"k\" > 0)\n");
}

test "pg: a view with an INSTEAD OF trigger of SQLite's, a table without a rowid" {
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.postgres});
    var c: Conn = undefined;
    try c.open();
    defer c.close();
    try c.exec(
        \\CREATE TABLE t (id INTEGER PRIMARY KEY, a INT);
        \\CREATE TABLE log (x);
        \\CREATE VIEW v AS SELECT id, a FROM t;
        \\CREATE TRIGGER tr INSTEAD OF INSERT ON v BEGIN INSERT INTO log VALUES (new.id); END;
        \\CREATE TABLE r (k TEXT PRIMARY KEY, a INT) WITHOUT ROWID;
        \\CREATE VIEW vr AS SELECT k, a FROM r;
    );
    main_mod.setDialect(c.db, .postgres);
    try c.exec("INSERT INTO v VALUES (5, 5)");
    try c.expectRows("SELECT x, (SELECT count(*) FROM t) FROM log", "5|0\n");
    try c.expectRows("INSERT INTO vr VALUES ('x', 1) RETURNING *", "x|1\n");
    try c.expectError("UPDATE vr SET a = 2", "UPDATE of view \"vr\" is not supported: its table has no rowid");
}

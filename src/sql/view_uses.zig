//! The tables a view reads, and their columns, the sequences and the enum
//! types it names and the primary keys its GROUP BY relies on, for what depends on them
//! (PostgreSQL's DROP ... CASCADE).

const std = @import("std");
const int = @import("sqlite_int.zig");
const alter = @import("alter.zig");
const expr = @import("expr.zig");
const select = @import("select.zig");
const walker = @import("walker.zig");
const main_mod = @import("main.zig");
const typing = @import("typing.zig");

const Expr = int.Expr;
const Select = int.Select;
const Table = int.Table;
const Walker = walker.Walker;
const WRC = walker.WRC;

/// A table or view that a view names; `col` a column of it that it reads,
/// null for itself.
pub const Use = struct { tab: *Table, col: ?usize };

/// What a view reads.
pub const Reads = struct {
    uses: []const Use = &.{},
    /// The sequences (SQLite names) that nextval() and the like name.
    sequences: []const []const u8 = &.{},
    /// The tables of which it reads columns that its GROUP BY does not
    /// name, but the primary key.
    keys: []const *Table = &.{},
    /// The enum types that a value is cast to, or of which a column is
    /// compared with a string (a value of the type).
    types: []const Type = &.{},
};

/// An enum type, or that of its arrays.
pub const Type = struct {
    name: []const u8,
    array: bool = false,

    pub fn eql(x: Type, y: Type) bool {
        return x.array == y.array and std.mem.eql(u8, x.name, y.name);
    }
};

/// The functions of a sequence, whose first argument is its name.
const sequence_functions = [_][]const u8{ "nextval", "currval", "setval", "xq_postgres_nextval", "xq_postgres_currval", "xq_postgres_setval" };

/// The sequence `e` names, if it is a call of a sequence function.
pub fn sequenceOf(e: *const Expr) ?[]const u8 {
    if (e.op != int.TK.FUNCTION or !e.useXList()) return null;
    const args = e.x.list orelse return null;
    if (args.len() == 0) return null;
    const arg = args.at(0).expr orelse return null;
    if (arg.op != int.TK.STRING) return null;
    for (sequence_functions) |f| if (std.ascii.eqlIgnoreCase(std.mem.sliceTo(e.token(), 0), f)) return std.mem.sliceTo(arg.token(), 0);
    return null;
}

/// The enum type `e` casts to, if it is the cast of one: xq_pg_enum_in(x,
/// labels, type), xq_pg_enum_array() (dialect/postgres/enums.zig).
pub fn castOf(e: *const Expr) ?Type {
    if (e.op != int.TK.FUNCTION or !e.useXList()) return null;
    const name = std.mem.sliceTo(e.token(), 0);
    const array = std.ascii.eqlIgnoreCase(name, "xq_pg_enum_array");
    if (!array and !std.ascii.eqlIgnoreCase(name, "xq_pg_enum_in")) return null;
    const args = e.x.list orelse return null;
    if (args.len() != 3) return null;
    const arg = args.at(2).expr orelse return null;
    return if (arg.op == int.TK.STRING) .{ .name = std.mem.sliceTo(arg.token(), 0), .array = array } else null;
}

/// The column that `e` compares with a string: a = 'x', a IN ('x', ...).
fn comparedColumn(e: *const Expr) ?*const Expr {
    const l = expr.skipCollateAndLikely(e.left orelse return null) orelse return null;
    switch (e.op) {
        int.TK.EQ, int.TK.NE => {
            const r = expr.skipCollateAndLikely(e.right orelse return null) orelse return null;
            if (l.op == int.TK.COLUMN and r.op == int.TK.STRING) return l;
            return if (r.op == int.TK.COLUMN and l.op == int.TK.STRING) r else null;
        },
        int.TK.IN => {
            if (l.op != int.TK.COLUMN or !e.useXList()) return null;
            for ((e.x.list orelse return null).slice()) |*x| if (x.expr) |y| if (y.op == int.TK.STRING) return l;
            return null;
        },
        else => return null,
    }
}

const Reader = struct {
    w: Walker,
    a: std.mem.Allocator,
    out: std.ArrayList(Use) = .empty,
    sequences: std.ArrayList([]const u8) = .empty,
    keys: std.ArrayList(*Table) = .empty,
    types: std.ArrayList(Type) = .empty,
    oom: bool = false,

    fn add(r: *Reader, u: Use) void {
        for (r.out.items) |x| if (x.tab == u.tab and x.col == u.col) return;
        r.out.append(r.a, u) catch {
            r.oom = true;
        };
    }

    /// (Of the names as they are written.)
    fn onCall(w: *Walker, e: *Expr) WRC {
        const r: *Reader = @fieldParentPtr("w", w);
        if (sequenceOf(e)) |z| r.addSequence(z) catch {
            r.oom = true;
        };
        if (castOf(e)) |t| r.addType(t) catch {
            r.oom = true;
        };
        return .Continue;
    }

    fn addType(r: *Reader, t: Type) error{OutOfMemory}!void {
        for (r.types.items) |x| if (x.eql(t)) return;
        try r.types.append(r.a, .{ .name = try r.a.dupe(u8, t.name), .array = t.array });
    }

    fn addSequence(r: *Reader, name: []const u8) error{OutOfMemory}!void {
        for (r.sequences.items) |x| if (std.ascii.eqlIgnoreCase(x, name)) return;
        try r.sequences.append(r.a, try r.a.dupe(u8, name));
    }

    /// The primary keys the GROUP BY of `s` relies on.
    fn groupKeys(r: *Reader, s: *Select) error{OutOfMemory}!void {
        const by = s.group_by orelse return;
        const src = s.src orelse return;
        for (src.slice()) |*it| {
            const t = it.s_tab orelse continue;
            if (!t.isOrdinary() or t.tab_flags.Ephemeral) continue;
            if (!keyGrouped(by, it.i_cursor, t)) continue;
            var l: Loose = .{ .w = .{ .parse = r.w.parse, .expr_callback = Loose.on, .select_callback = walker.selectWalkNoop, .u = .{ .n = 0 } }, .by = by, .cursor = it.i_cursor };
            _ = walker.walkExprList(&l.w, s.e_list);
            _ = walker.walkExpr(&l.w, s.having);
            _ = walker.walkExprList(&l.w, s.order_by);
            if (l.found and std.mem.indexOfScalar(*Table, r.keys.items, t) == null) try r.keys.append(r.a, t);
        }
    }

    fn onExpr(w: *Walker, e: *Expr) WRC {
        const r: *Reader = @fieldParentPtr("w", w);
        if (comparedColumn(e)) |c| if (typing.spelling(w.parse.?.db, c.xq_type)) |z| r.addType(.{ .name = z }) catch {
            r.oom = true;
        };
        if (e.op != int.TK.COLUMN or !e.useYTab()) return .Continue;
        const t = e.y.tab orelse return .Continue;
        const i: i32 = if (e.i_column < 0) t.i_pkey else e.i_column;
        if (i >= 0 and !t.tab_flags.Ephemeral) r.add(.{ .tab = t, .col = @intCast(i) });
        return .Continue;
    }

    fn onSelect(w: *Walker, s: *Select) WRC {
        const r: *Reader = @fieldParentPtr("w", w);
        // The query of a view it reads is that view's.
        if (s.sel_flags.View) return .Prune;
        if (s.src) |src| for (src.slice()) |*it| if (it.s_tab) |t| {
            if (!t.tab_flags.Ephemeral) r.add(.{ .tab = t, .col = null });
        };
        r.groupKeys(s) catch {
            r.oom = true;
        };
        return .Continue;
    }
};

/// Whether `by` names column `col` (-1 the rowid) of cursor `cursor`.
fn grouped(by: *int.ExprList, cursor: i32, col: i32) bool {
    for (by.slice()) |*x| {
        const e = expr.skipCollateAndLikely(x.expr) orelse continue;
        if (e.op == int.TK.COLUMN and e.i_table == cursor and e.i_column == col) return true;
    }
    return false;
}

/// Whether `by` names each column of the primary key of `t`, cursor
/// `cursor`.
fn keyGrouped(by: *int.ExprList, cursor: i32, t: *Table) bool {
    var any = false;
    for (t.cols, 0..) |*c, i| {
        if (!c.col_flags.PRIMKEY) continue;
        const col: i32 = @intCast(i);
        if (!grouped(by, cursor, if (col == t.i_pkey) -1 else col)) return false;
        any = true;
    }
    return any;
}

/// Looks for a column of `cursor` outside an aggregate that `by` does not
/// name.
const Loose = struct {
    w: Walker,
    by: *int.ExprList,
    cursor: i32,
    found: bool = false,

    fn on(w: *Walker, e: *Expr) WRC {
        const l: *Loose = @fieldParentPtr("w", w);
        if (e.op == int.TK.AGG_FUNCTION) return .Prune;
        if (e.op == int.TK.COLUMN and e.i_table == l.cursor and !grouped(l.by, l.cursor, e.i_column)) l.found = true;
        return .Continue;
    }
};

/// What view `v` reads, copied with `a`; the sequences and casts
/// alone of one whose query is an error (what it names is gone).
pub fn of(db: *int.Sqlite3, a: std.mem.Allocator, v: *Table) error{OutOfMemory}!Reads {
    // Names are resolved, and nothing is authorized or reported.
    main_mod.btreeEnterAll(db);
    defer main_mod.btreeLeaveAll(db);
    const x_auth = db.auth;
    db.auth = null;
    defer db.auth = x_auth;
    var rp: alter.RenameParse = undefined;
    rp.init(db);
    defer alter.renameParseCleanup(&rp);
    const p = &rp.p;
    const sel = try expr.selectDup(p.arena, v.u.view.select) orelse return .{};
    var r: Reader = .{ .a = a, .w = .{ .parse = p, .expr_callback = Reader.onCall, .select_callback = walker.selectWalkNoop, .u = .{ .n = 0 } } };
    _ = walker.walkSelect(&r.w, sel);
    if (r.oom) return error.OutOfMemory;
    sel.sel_flags.View = false;
    select.selectPrep(p, sel, null);
    if (db.malloc_failed) return error.OutOfMemory;
    if (p.n_err != 0) return .{ .sequences = r.sequences.items, .types = r.types.items };
    r.w = .{ .parse = p, .expr_callback = Reader.onExpr, .select_callback = Reader.onSelect, .u = .{ .n = 0 } };
    _ = walker.walkSelect(&r.w, sel);
    if (r.oom) return error.OutOfMemory;
    return .{ .uses = r.out.items, .sequences = r.sequences.items, .keys = r.keys.items, .types = r.types.items };
}

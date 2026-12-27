//! The tables a view reads, and their columns, for what depends on them
//! (PostgreSQL's DROP ... CASCADE).

const std = @import("std");
const int = @import("sqlite_int.zig");
const alter = @import("alter.zig");
const expr = @import("expr.zig");
const select = @import("select.zig");
const walker = @import("walker.zig");
const main_mod = @import("main.zig");

const Expr = int.Expr;
const Select = int.Select;
const Table = int.Table;
const Walker = walker.Walker;
const WRC = walker.WRC;

/// A table or view that a view names; `col` a column of it that it reads,
/// null for itself.
pub const Use = struct { tab: *Table, col: ?usize };

const Reader = struct {
    w: Walker,
    a: std.mem.Allocator,
    out: std.ArrayList(Use) = .empty,
    oom: bool = false,

    fn add(r: *Reader, u: Use) void {
        for (r.out.items) |x| if (x.tab == u.tab and x.col == u.col) return;
        r.out.append(r.a, u) catch {
            r.oom = true;
        };
    }

    fn onExpr(w: *Walker, e: *Expr) WRC {
        const r: *Reader = @fieldParentPtr("w", w);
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
        return .Continue;
    }
};

/// What view `v` reads, copied with `a`; empty for one whose query is an
/// error (what it names is gone).
pub fn of(db: *int.Sqlite3, a: std.mem.Allocator, v: *Table) error{OutOfMemory}![]const Use {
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
    const sel = try expr.selectDup(p.arena, v.u.view.select) orelse return &.{};
    sel.sel_flags.View = false;
    select.selectPrep(p, sel, null);
    if (db.malloc_failed) return error.OutOfMemory;
    if (p.n_err != 0) return &.{};
    var r: Reader = .{ .a = a, .w = .{ .parse = p, .expr_callback = Reader.onExpr, .select_callback = Reader.onSelect, .u = .{ .n = 0 } } };
    _ = walker.walkSelect(&r.w, sel);
    if (r.oom) return error.OutOfMemory;
    return r.out.items;
}

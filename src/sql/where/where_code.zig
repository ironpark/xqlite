//! Port of wherecode.c: code generation for one loop of the WHERE clause,
//! the EXPLAIN QUERY PLAN text and scan status of a loop, and the RIGHT
//! JOIN loop.
//!
//! Not ported: cursor hints (SQLITE_ENABLE_CURSOR_HINTS is off).

const std = @import("std");
const int = @import("../sqlite_int.zig");
const vi = @import("../../vdbe/vdbe_int.zig");
const aux = @import("../../vdbe/aux.zig");
const wi = @import("where_int.zig");
const wl = @import("where_loop.zig");
const where_mod = @import("where.zig");
const build = @import("../build.zig");
const expr_mod = @import("../expr.zig");
const ec = @import("../expr_code.zig");
const insert = @import("../insert.zig");
const util = @import("../util.zig");
const vtab = @import("../vtab.zig");

const Parse = int.Parse;
const Expr = int.Expr;
const ExprList = int.ExprList;
const SrcList = int.SrcList;
const SrcItem = int.SrcItem;
const Index = int.Index;
const Bitmask = int.Bitmask;
const Oom = int.Oom;
const Aff = int.Aff;
const EP = int.EP;
const JT = int.JT;
const TK = int.TK;
const WHERE = int.WHERE;
const OP = vi.OP;
const Vdbe = vi.Vdbe;
const Reg = aux.operand.Reg;
const Cursor = aux.operand.Cursor;
const Label = aux.operand.Label;
const Addr = aux.operand.Addr;
const Writer = std.Io.Writer;
const WhereInfo = wi.WhereInfo;
const WhereLevel = wi.WhereLevel;
const WhereLoop = wi.WhereLoop;
const WhereTerm = wi.WhereTerm;
const WhereClause = wi.WhereClause;
const TERM = wi.TERM;
const WO = wi.WO;
const Jump = aux.operand.Jump;
const Dir = wi.Dir;

/// OP_Rewind or OP_Last on `cur`, jumping to `dest` if it is empty.
fn emitScanStart(v: *Vdbe, dir: Dir, cur: Cursor, dest: Jump) Addr {
    return aux.emitAny(v, dir.scanStart(), .{ .cursor, .jump, .int }, .{ cur, dest });
}

// ============================================================ EXPLAIN

/// Port of explainIndexColumnName(): the name of the i-th column of `idx`.
fn explainIndexColumnName(idx: *const Index, i: usize) []const u8 {
    const c = idx.ai_column[i];
    if (c == int.XN_EXPR) return "<expr>";
    if (c == int.XN_ROWID) return "rowid";
    return idx.table.cols[@intCast(c)].name();
}

/// Port of explainAppendTerm(): append "(a,b)<op>(?,?)" for `n_term`
/// columns starting at `i_term`, preceded by " AND " if `b_and`.
fn explainAppendTerm(w: *Writer, idx: *const Index, n_term: usize, i_term: usize, b_and: bool, op: u8) Writer.Error!void {
    std.debug.assert(n_term >= 1);
    if (b_and) try w.writeAll(" AND ");
    if (n_term > 1) try w.writeByte('(');
    for (0..n_term) |i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll(explainIndexColumnName(idx, i_term + i));
    }
    if (n_term > 1) try w.writeByte(')');
    try w.writeByte(op);
    if (n_term > 1) try w.writeByte('(');
    for (0..n_term) |i| {
        if (i != 0) try w.writeByte(',');
        try w.writeByte('?');
    }
    if (n_term > 1) try w.writeByte(')');
}

/// Port of explainIndexRange(): append the subset of rows scanned by the
/// index loop as an expression, as " (a=? AND b>?)".
fn explainIndexRange(w: *Writer, loop: *const WhereLoop) Writer.Error!void {
    const idx = loop.btree.index.?;
    const n_eq = loop.btree.n_eq;
    const n_skip = loop.n_skip;
    if (n_eq == 0 and !loop.ws_flags.intersects(.{ .BTM_LIMIT = true, .TOP_LIMIT = true })) return;
    try w.writeAll(" (");
    var i: usize = 0;
    while (i < n_eq) : (i += 1) {
        const z = explainIndexColumnName(idx, i);
        if (i != 0) try w.writeAll(" AND ");
        if (i >= n_skip) {
            try w.print("{s}=?", .{z});
        } else {
            try w.print("ANY({s})", .{z});
        }
    }
    const j = i;
    var b_and = i != 0;
    if (loop.ws_flags.BTM_LIMIT) {
        try explainAppendTerm(w, idx, loop.btree.n_btm, j, b_and, '>');
        b_and = true;
    }
    if (loop.ws_flags.TOP_LIMIT) {
        try explainAppendTerm(w, idx, loop.btree.n_top, j, b_and, '<');
    }
    try w.writeByte(')');
}

/// The text of sqlite3WhereAddExplainText().
fn explainScanText(w: *Writer, item: *const SrcItem, loop: *const WhereLoop, is_search: bool) Writer.Error!void {
    const flags = loop.ws_flags;
    try w.print("{s} {f}{s}", .{
        if (is_search) "SEARCH" else "SCAN",
        util.srcItemName(item),
        if (item.fg.from_exists) " EXISTS" else "",
    });
    if (!flags.intersects(.{ .IPK = true, .VIRTUALTABLE = true })) {
        const idx = loop.btree.index.?;
        std.debug.assert(!flags.AUTO_INDEX or flags.IDX_ONLY);
        var fmt: ?[]const u8 = null;
        var with_name = false;
        if (!item.s_tab.?.hasRowid() and idx.isPrimaryKey()) {
            if (is_search) fmt = "PRIMARY KEY";
        } else if (flags.PARTIALIDX) {
            fmt = "AUTOMATIC PARTIAL COVERING INDEX";
        } else if (flags.AUTO_INDEX) {
            fmt = "AUTOMATIC COVERING INDEX";
        } else if (flags.intersects(.{ .IDX_ONLY = true, .EXPRIDX = true })) {
            fmt = "COVERING INDEX ";
            with_name = true;
        } else {
            fmt = "INDEX ";
            with_name = true;
        }
        if (fmt) |f| {
            try w.writeAll(" USING ");
            try w.writeAll(f);
            if (with_name) try w.writeAll(idx.name);
            try explainIndexRange(w, loop);
        }
    } else if (flags.IPK and flags.intersects(wi.WS.CONSTRAINT)) {
        const z_rowid = "rowid";
        try w.print(" USING INTEGER PRIMARY KEY ({s}", .{z_rowid});
        var c_range_op: u8 = undefined;
        if (flags.intersects(.{ .COLUMN_EQ = true, .COLUMN_IN = true })) {
            c_range_op = '=';
        } else if (flags.contains(wi.WS.BOTH_LIMIT)) {
            try w.print(">? AND {s}", .{z_rowid});
            c_range_op = '<';
        } else if (flags.BTM_LIMIT) {
            c_range_op = '>';
        } else {
            std.debug.assert(flags.TOP_LIMIT);
            c_range_op = '<';
        }
        try w.print("{c}?)", .{c_range_op});
    } else if (flags.VIRTUALTABLE) {
        try w.writeAll(" VIRTUAL TABLE INDEX ");
        const idx_str: []const u8 = loop.vtab.idx_str orelse "";
        if (loop.vtab.b_idx_num_hex) {
            try w.print("0x{x}:{s}", .{ @as(u32, @bitCast(loop.vtab.idx_num)), idx_str });
        } else {
            try w.print("{d}:{s}", .{ loop.vtab.idx_num, idx_str });
        }
    }
    if (item.fg.jointype.LEFT) try w.writeAll(" LEFT-JOIN");
}

/// Port of sqlite3WhereAddExplainText(): set P4 of the OP_Explain at
/// `addr` to the text describing the loop of `level`.
pub fn addExplainText(p: *Parse, addr: Addr, tab_list: *SrcList, level: *WhereLevel, wctrl_flags: int.WHERE) Oom!void {
    if (build.toplevel(p).explain != .query_plan and !aux.isStmtScanStatus(p.db)) return;
    const v = p.vdbe.?;
    if (p.db.malloc_failed) return;
    const item = tab_list.at(level.i_from);
    const loop = level.w_loop.?;
    const flags = loop.ws_flags;
    const is_search = flags.intersects(.{ .BTM_LIMIT = true, .TOP_LIMIT = true }) or
        (!flags.VIRTUALTABLE and loop.btree.n_eq > 0) or
        wctrl_flags.intersects(.{ .ORDERBY_MIN = true, .ORDERBY_MAX = true });

    var out: Writer.Allocating = try .initCapacity(v.alloc(), 100);
    defer out.deinit();
    explainScanText(&out.writer, item, loop, is_search) catch return error.OutOfMemory;
    const z = try out.toOwnedSliceSentinel(0);
    const op = aux.getOp(v, addr);
    std.debug.assert(op.opcode == OP.Explain);
    op.setP4(.{ .z = z });
}

/// Port of sqlite3WhereExplainOneScan(): the address of the OP_Explain, or
/// null.
pub fn explainOneScan(p: *Parse, tab_list: *SrcList, level: *WhereLevel, wctrl_flags: int.WHERE) Oom!?Addr {
    var ret: ?Addr = null;
    if (build.toplevel(p).explain == .query_plan or aux.isStmtScanStatus(p.db)) {
        const loop = level.w_loop.?;
        if (!loop.ws_flags.MULTI_OR and !wctrl_flags.OR_SUBCLAUSE) {
            const v = p.vdbe.?;
            const addr = aux.here(v);
            ret = aux.emit(v, .Explain, .{ addr.int(), p.addr_explain, loop.r_run });
            try addExplainText(p, addr, tab_list, level, wctrl_flags);
        }
    }
    return ret;
}

/// The text of sqlite3WhereExplainBloomFilter().
fn explainBloomText(w: *Writer, item: *const SrcItem, loop: *const WhereLoop) Writer.Error!void {
    try w.print("BLOOM FILTER ON {f} (", .{util.srcItemName(item)});
    if (loop.ws_flags.IPK) {
        const tab = item.s_tab.?;
        if (tab.i_pkey >= 0) {
            try w.print("{s}=?", .{tab.cols[@intCast(tab.i_pkey)].name()});
        } else {
            try w.writeAll("rowid=?");
        }
    } else {
        var i: usize = loop.n_skip;
        while (i < loop.btree.n_eq) : (i += 1) {
            const z = explainIndexColumnName(loop.btree.index.?, i);
            if (i > loop.n_skip) try w.writeAll(" AND ");
            try w.print("{s}=?", .{z});
        }
    }
    try w.writeByte(')');
}

/// Port of sqlite3WhereExplainBloomFilter(): the address of the OP_Explain.
pub fn explainBloomFilter(p: *Parse, w: *WhereInfo, level: *WhereLevel) Oom!Addr {
    const item = w.tab_list.at(level.i_from);
    const v = p.vdbe.?;
    var out: Writer.Allocating = try .initCapacity(v.alloc(), 100);
    defer out.deinit();
    explainBloomText(&out.writer, item, level.w_loop.?) catch return error.OutOfMemory;
    const msg = try out.toOwnedSliceSentinel(0);
    const ret = aux.emit4(v, .Explain, .{ v.nOp(), p.addr_explain }, .{ .z = msg });
    aux.scanStatus(v, ret, null, null, 0, null);
    return ret;
}

/// Port of sqlite3WhereAddScanStatus(): the sqlite3_stmt_scanstatus()
/// entry of the loop of `level`, which reads `src_list`; `addr_explain`
/// is its OP_Explain, or null.
pub fn addScanStatus(v: *Vdbe, src_list: *SrcList, level: *WhereLevel, addr_explain: ?Addr) void {
    if (!aux.isStmtScanStatus(v.db)) return;
    const loop = level.w_loop.?;
    const ws_flags = loop.ws_flags;
    var obj: ?[]const u8 = null;
    var via_coroutine = false;
    const item = src_list.at(level.i_from);
    if (!ws_flags.VIRTUALTABLE and loop.btree.index != null) {
        obj = loop.btree.index.?.name;
    } else {
        obj = item.name;
        via_coroutine = item.fg.via_coroutine;
    }
    aux.scanStatus(v, addr_explain, level.addr_body, level.addr_visit, loop.n_out, obj);
    if (!via_coroutine) {
        if (!ws_flags.intersects(.{ .MULTI_OR = true, .AUTO_INDEX = true })) {
            aux.scanStatusRange(v, addr_explain, .{ .cursor = level.i_tab_cur });
        }
        if (ws_flags.INDEXED) aux.scanStatusRange(v, addr_explain, .{ .cursor = level.i_idx_cur });
    } else {
        // The co-routine, up to the instruction before the one its
        // OP_InitCoroutine jumps to.
        const addr = item.u4.subq.?.addr_fill_sub.?;
        const op = aux.getOp(v, addr.plus(-1));
        aux.scanStatusRange(v, addr_explain, .{ .span = .{ .start = addr, .end = if (op.p2 > 0) Addr.from(op.p2 - 1) else null } });
    }
}

// ======================================================== term helpers

/// Port of disableTerm(): mark `term` coded so the inner loop does not
/// test it again, unless it controls a LEFT JOIN and did not come from
/// its ON clause. A parent whose children are all disabled is disabled
/// too; a TERM_LIKE parent gets TERM_LIKECOND instead of TERM_CODED.
fn disableTerm(level: *const WhereLevel, term_arg: *WhereTerm) void {
    var term = term_arg;
    var n_loop: i32 = 0;
    while (!term.wt_flags.CODED and
        (level.i_left_join.isNone() or term.expr.flags.OuterON) and
        level.not_ready & term.prereq_all == 0)
    {
        if (n_loop != 0 and term.wt_flags.LIKE) {
            term.wt_flags.LIKECOND = true;
        } else {
            term.wt_flags.CODED = true;
        }
        if (term.i_parent < 0) break;
        term = &term.wc.a[@intCast(term.i_parent)];
        // Wraps as in C: the LIMIT and OFFSET terms of a virtual table have
        // iParent 0 (whereClauseInsert()) but are no child of a[0].
        term.n_child -%= 1;
        if (term.n_child != 0) break;
        n_loop += 1;
    }
}

/// Port of codeApplyAffinity(): OP_Affinity for registers base..base+n-1,
/// skipping BLOB/NONE affinities at either end.
fn codeApplyAffinity(p: *Parse, base_arg: Reg, n_arg: i32, z_aff_arg: ?[]u8) void {
    const v = p.vdbe.?;
    var z_aff = z_aff_arg orelse {
        std.debug.assert(p.db.malloc_failed);
        return;
    };
    var base = base_arg;
    var n = n_arg;
    while (n > 0 and z_aff[0] <= Aff.blob) {
        n -= 1;
        base = base.at(1);
        z_aff = z_aff[1..];
    }
    while (n > 1 and z_aff[@intCast(n - 1)] <= Aff.blob) n -= 1;
    if (n > 0) _ = aux.emitStr(v, .Affinity, .{ base, n }, z_aff[0..@intCast(n)]);
}

/// Port of updateRangeAffinityStr(): set to BLOB the entries of `z_aff`
/// for which no conversion is needed for comparison against `right`.
fn updateRangeAffinityStr(right: *Expr, n: usize, z_aff: []u8) void {
    for (0..n) |i| {
        const e = expr_mod.vectorFieldSubexpr(right, i);
        if (expr_mod.compareAffinity(e, z_aff[i]) == Aff.blob or expr_mod.needsNoAffinityChange(e, z_aff[i])) {
            z_aff[i] = Aff.blob;
        }
    }
}

/// Port of adjustOrderByCol(): renumber the iOrderByCol references of
/// `order_by` after the result set was reduced to `e_list`.
fn adjustOrderByCol(order_by: ?*ExprList, e_list: *ExprList) void {
    const ob = order_by orelse return;
    for (ob.slice()) |*it| {
        const t = it.u.x.order_by_col;
        if (t == 0) continue;
        var j: usize = 0;
        while (j < e_list.len()) : (j += 1) {
            if (e_list.at(j).u.x.order_by_col == t) {
                it.u.x.order_by_col = @intCast(j + 1);
                break;
            }
        }
        if (j >= e_list.len()) it.u.x.order_by_col = 0;
    }
}

/// Port of removeUnindexableInClauseTerms(): a copy of the vector IN
/// expression `x` reduced to the fields used by loop terms i_eq and up.
fn removeUnindexableInClauseTerms(p: *Parse, i_eq: usize, loop: *WhereLoop, x: *Expr) Oom!*Expr {
    const new = (try expr_mod.exprDup(p.arena, x)).?;
    var sel_opt = new.x.select;
    while (sel_opt) |sel| : (sel_opt = sel.prior) {
        const orig_rhs = sel.e_list.?;
        var orig_lhs: ?*ExprList = null;
        var rhs: ?*ExprList = null;
        var lhs: ?*ExprList = null;
        var n_rhs: usize = 0;
        if (sel == new.x.select.?) orig_lhs = new.left.?.x.list;
        for (loop.a_lterm[i_eq..loop.n_lterm]) |lt_opt| {
            const lt = lt_opt.?;
            if (lt.expr != x) continue;
            std.debug.assert(lt.e_operator & (WO.OR | WO.AND) == 0);
            const i_field: usize = @intCast(lt.i_field - 1);
            if (i_field != n_rhs) new.flags.Subrtn = false;
            // A duplicate PK column.
            const fe = orig_rhs.at(i_field).expr orelse continue;
            rhs = try expr_mod.listAppend(p, rhs, fe);
            orig_rhs.at(i_field).expr = null;
            rhs.?.last().u.x.order_by_col = @intCast(i_field + 1);
            if (orig_lhs) |ol| {
                lhs = try expr_mod.listAppend(p, lhs, ol.at(i_field).expr);
                ol.at(i_field).expr = null;
            }
            n_rhs += 1;
        }
        if (orig_lhs != null) new.left.?.x = .{ .list = lhs };
        sel.e_list = rhs;
        // Required for SubrtnSig validity.
        p.n_select += 1;
        sel.sel_id = @intCast(p.n_select);
        if (lhs) |l| if (l.len() == 1) {
            // Do not make a TK_VECTOR of a single value.
            const e0 = l.at(0).expr;
            l.at(0).expr = null;
            new.left = e0;
        };
        // ORDER BY and GROUP BY references to result columns may now be
        // obsolete.
        if (rhs) |r| {
            adjustOrderByCol(sel.order_by, r);
            adjustOrderByCol(sel.group_by, r);
            for (r.slice()) |*it| it.u.x.order_by_col = 0;
        }
    }
    return new;
}

/// Port of codeINTerm(): code an X IN (...) term of loop `level`: set up
/// a loop over the values of X, the current one in register `target`.
fn codeINTerm(p: *Parse, term: *WhereTerm, level: *WhereLevel, i_eq: usize, dir_arg: Dir, target: Reg) Oom!void {
    const x = term.expr;
    const loop = level.w_loop.?;
    const v = p.vdbe.?;
    var n_eq: usize = 0;
    var ai_map: ?[]i32 = null;
    var dir = dir_arg;

    if (!loop.ws_flags.VIRTUALTABLE) {
        if (loop.btree.index) |ix| {
            dir = dir.overColumn(ix, i_eq);
        }
    }
    std.debug.assert(x.op == TK.IN);

    for (loop.a_lterm[0..i_eq]) |lt| {
        if (lt != null and lt.?.expr == x) {
            disableTerm(level, term);
            return;
        }
    }
    for (loop.a_lterm[i_eq..loop.n_lterm]) |lt| {
        if (lt.?.expr == x) n_eq += 1;
    }

    const in_index = if (!x.useXSelect() or x.x.select.?.e_list.?.len() == 1)
        ec.findInIndex(p, x, .{ .loop = true }, null)
    else blk: {
        const x_mod = try removeUnindexableInClauseTerms(p, i_eq, loop, x);
        // An IN(SELECT ...) driving more than one index column disables
        // the seek-scan optimization.
        if (n_eq > 1) loop.ws_flags.IN_SEEKSCAN = false;
        if (p.db.malloc_failed) return error.OutOfMemory;
        const n_col = x.x.select.?.e_list.?.len();
        const m = try p.arena.alloc(i32, n_col);
        @memset(m, 0);
        ai_map = m;
        break :blk ec.findInIndex(p, x_mod, .{ .loop = true }, m);
    };
    const tab: Cursor = switch (in_index) {
        .rowid => |cur| cur,
        .index => |ix| blk: {
            if (ix.desc) dir = dir.flip();
            break :blk ix.cur;
        },
        .eph => |eph| eph.cur,
        // Not without noop_ok.
        .noop => unreachable,
    };
    _ = emitScanStart(v, dir, tab, .none);

    std.debug.assert(!loop.ws_flags.MULTI_OR);
    loop.ws_flags.IN_ABLE = true;
    if (level.in_loops.len == 0) level.addr_nxt = aux.newLabel(p);
    if (i_eq > 0 and !loop.ws_flags.IN_SEEKSCAN) loop.ws_flags.IN_EARLYOUT = true;

    const n_old = level.in_loops.len;
    level.in_loops = try p.arena.realloc(level.in_loops, n_old + n_eq);
    for (level.in_loops[n_old..]) |*in| in.* = .{};
    var i_in = n_old;
    var i_map: usize = 0;
    var i = i_eq;
    while (i < loop.n_lterm) : (i += 1) {
        if (loop.a_lterm[i].?.expr != x) continue;
        const in = &level.in_loops[i_in];
        const out = target.at(i - i_eq);
        if (in_index == .rowid) {
            in.addr_in_top = aux.emit(v, .Rowid, .{ tab, out });
        } else {
            var i_col: i32 = 0;
            if (ai_map) |m| {
                i_col = m[i_map];
                i_map += 1;
            }
            in.addr_in_top = aux.emit(v, .Column, .{ tab, i_col, out });
        }
        _ = aux.emit(v, .IsNull, .{out});
        if (i == i_eq) {
            in.i_cur = tab;
            in.end_op = dir.step();
            if (i_eq > 0) {
                in.i_base = target.at(-@as(i32, @intCast(i)));
                in.n_prefix = @intCast(i);
            } else {
                in.n_prefix = 0;
            }
        }
        i_in += 1;
    }
    if (i_eq > 0 and !loop.ws_flags.intersects(.{ .IN_SEEKSCAN = true, .VIRTUALTABLE = true })) {
        _ = aux.emit(v, .SeekHit, .{ level.i_idx_cur, 0, i_eq });
    }
}

/// Port of codeEqualityTerm(): code an == or IN term; the register
/// holding its current value is returned (`target` is only guaranteed
/// for ISNULL and IN).
fn codeEqualityTerm(p: *Parse, term: *WhereTerm, level: *WhereLevel, i_eq: usize, dir: Dir, target: Reg) Oom!Reg {
    const x = term.expr;
    var reg: Reg = undefined;
    std.debug.assert(level.w_loop.?.a_lterm[i_eq] == term);
    std.debug.assert(target.int() > 0);
    if (x.op == TK.EQ or x.op == TK.IS) {
        reg = ec.codeTarget(p, x.right, target);
    } else if (x.op == TK.ISNULL) {
        reg = target;
        _ = aux.emit(p.vdbe.?, .Null, .{ 0, reg });
    } else {
        std.debug.assert(x.op == TK.IN);
        reg = target;
        try codeINTerm(p, term, level, i_eq, dir, target);
    }
    // The term driving the index is always true, so disable it, unless it
    // is a transitive constraint (forum post eb8613976a).
    if (!level.w_loop.?.ws_flags.TRANSCONS or term.e_operator & WO.EQUIV == 0) {
        disableTerm(level, term);
    }
    return reg;
}

/// The registers of the == and IN constraints of an index loop.
const EqualityRegs = struct {
    /// The first register.
    base: Reg,
    /// A copy of the index affinity string with entries that need no
    /// conversion set to BLOB; null if out of memory.
    aff: ?[:0]u8,
};

/// Port of codeAllEqualityTerms(): code the == and IN constraints of an
/// index loop into nEq consecutive registers (plus n_extra_reg more for a
/// range constraint).
fn codeAllEqualityTerms(p: *Parse, level: *WhereLevel, dir: Dir, n_extra_reg: i32) Oom!EqualityRegs {
    const v = p.vdbe.?;
    const loop = level.w_loop.?;
    std.debug.assert(!loop.ws_flags.VIRTUALTABLE);
    const n_eq: usize = loop.btree.n_eq;
    const n_skip: usize = loop.n_skip;
    const idx = loop.btree.index.?;

    const n_reg = @as(i32, @intCast(n_eq)) + n_extra_reg;
    const reg_base = p.newRegs(n_reg);

    var z_aff: ?[:0]u8 = null;
    if (insert.indexAffinityStr(p, idx)) |s| z_aff = try p.arena.dupeSentinel(u8, std.mem.sliceTo(s, 0), 0);
    std.debug.assert(z_aff != null or p.db.malloc_failed);

    if (n_skip != 0) {
        const idx_cur = level.i_idx_cur;
        const ns: i32 = @intCast(n_skip);
        _ = aux.emit(v, .Null, .{ 0, reg_base, reg_base.at(ns - 1) });
        _ = emitScanStart(v, dir, idx_cur, .none);
        const j = aux.emit(v, .Goto, .{});
        std.debug.assert(level.addr_skip == null);
        const skip = aux.emitAnyInt(v, dir.seek(false), .{ .cursor, .jump, .reg }, .{ idx_cur, 0, reg_base }, ns);
        level.addr_skip = skip;
        aux.landHere(v, j);
        for (0..n_skip) |jj| {
            _ = aux.emit(v, .Column, .{ idx_cur, jj, reg_base.at(jj) });
        }
    }

    std.debug.assert(z_aff == null or z_aff.?.len >= n_eq);
    var j = n_skip;
    while (j < n_eq) : (j += 1) {
        const term = loop.a_lterm[j].?;
        const reg_j = reg_base.at(j);
        const r1 = try codeEqualityTerm(p, term, level, j, dir, reg_j);
        if (r1 != reg_j) _ = aux.emit(v, .Copy, .{ r1, reg_j });
        if (term.e_operator & WO.IN != 0) {
            // The RHS of "? IN (SELECT ...)" already has the comparison
            // affinity applied by sqlite3FindInIndex().
            if (term.expr.flags.xIsSelect) {
                if (z_aff) |z| z[j] = Aff.blob;
            }
        } else if (term.e_operator & WO.ISNULL == 0) {
            const right = term.expr.right.?;
            if (!term.wt_flags.IS and expr_mod.canBeNull(right)) {
                _ = aux.emit(v, .IsNull, .{ reg_j, level.addr_brk });
            }
            if (p.n_err == 0) {
                std.debug.assert(!p.db.malloc_failed);
                const z = z_aff.?;
                if (expr_mod.compareAffinity(right, z[j]) == Aff.blob) z[j] = Aff.blob;
                if (expr_mod.needsNoAffinityChange(right, z[j])) z[j] = Aff.blob;
            }
        }
    }
    return .{ .base = reg_base, .aff = z_aff };
}

/// Port of whereLikeOptimizationStringFixup(): if the last instruction
/// is the OP_String8 of a LIKE-optimization bound, point its P3 at the
/// LIKE loop counter (and P5 at the scan direction) so the second pass
/// casts it to a BLOB.
fn whereLikeOptimizationStringFixup(v: *Vdbe, level: *const WhereLevel, term: *const WhereTerm) void {
    if (term.wt_flags.LIKEOPT) {
        const lr = level.like_rep.?;
        const op = aux.getLastOp(v);
        std.debug.assert(op.opcode == OP.String8 or v.db.malloc_failed);
        op.p3 = lr.cntr.int();
        op.p5 = @intFromBool(lr.dir == .rev);
    }
}

/// The number of columns of the primary key of `tab`: 1 for the rowid.
fn pkColumnCount(tab: *int.Table) i32 {
    return if (tab.hasRowid()) 1 else build.primaryKeyIndex(tab).?.n_key_col;
}

/// Load the primary key of the current row of `tab` on cursor `cur` into
/// registers `dest`..: the rowid, or the PK columns of a WITHOUT ROWID
/// table.
fn codeLoadPrimaryKey(v: *Vdbe, tab: *int.Table, cur: Cursor, dest: Reg) void {
    if (tab.hasRowid()) {
        ec.codeGetColumnOfTable(v, tab, cur, -1, dest);
        return;
    }
    const pk = build.primaryKeyIndex(tab).?;
    for (0..pk.n_key_col) |i_pk| {
        ec.codeGetColumnOfTable(v, tab, cur, pk.ai_column[i_pk], dest.at(i_pk));
    }
}

/// Port of codeDeferredSeek(): OP_DeferredSeek of table cursor `cur`
/// to the rowid in index cursor `idx_cur`. In an OR branch or RIGHT
/// JOIN of a read-only statement, P4 maps table columns to index
/// columns so that OP_Column may avoid the seek.
fn codeDeferredSeek(w: *WhereInfo, idx: *Index, cur: Cursor, idx_cur: Cursor) Oom!void {
    const p = w.parse;
    const v = p.vdbe.?;
    std.debug.assert(idx_cur.int() > 0);
    std.debug.assert(idx.ai_column[idx.n_column - 1] == -1);

    w.b_deferred_seek = true;
    _ = aux.emit(v, .DeferredSeek, .{ idx_cur, 0, cur });
    if (w.wctrl_flags.intersects(.{ .OR_SUBCLAUSE = true, .RIGHT_JOIN = true }) and build.toplevel(p).write_mask == 0) {
        const tab = idx.table;
        const n_col: usize = @intCast(tab.nCol());
        const ai = try v.alloc().alloc(u32, n_col + 1);
        @memset(ai, 0);
        ai[0] = @intCast(n_col);
        for (0..idx.n_column - 1) |i| {
            const x1 = idx.ai_column[i];
            std.debug.assert(x1 < tab.nCol());
            const x2 = build.tableColumnToStorage(tab, x1);
            if (x1 >= 0) ai[@as(usize, @intCast(x2)) + 1] = @intCast(i + 1);
        }
        aux.changeP4(v, null, .{ .intarray = ai });
    }
}

/// Case 1 of sqlite3WhereCodeOneLoopStart(): the loop over virtual table
/// cursor `cur`, by OP_VFilter and OP_VNext.
fn codeVirtualLoop(c: LoopCtx) Oom!void {
    const p = c.p;
    const v = c.v;
    const w = c.w;
    const level = c.level;
    const loop = c.loop;
    const cur = c.cur;
    const dir = c.dir;
    const db = p.db;
    const n_constraint: usize = loop.n_lterm;
    // The arguments of xFilter: idxNum, argc, and then the values.
    // Kept for the IN loops: values are reloaded into them below.
    const reg_args = p.newRegs(n_constraint + 2);
    var addr_not_found = level.addr_brk;
    for (0..n_constraint) |j| {
        const target = reg_args.at(j + 2);
        const term = loop.a_lterm[j] orelse continue;
        if (term.e_operator & WO.IN != 0) {
            if (wi.smaskBit32(j) & loop.vtab.m_handle_in != 0) {
                const tab = p.newCursor();
                const cache = p.newReg();
                ec.codeRhsOfIN(p, term.expr, tab, false);
                _ = aux.emit(v, .VInitIn, .{ tab, target, cache });
            } else {
                _ = try codeEqualityTerm(p, term, level, j, dir, target);
                addr_not_found = level.addr_nxt;
            }
        } else {
            const right = term.expr.right;
            codeExprOrVector(p, right, target, 1);
            if (term.e_match_op == vtab.INDEX_CONSTRAINT.OFFSET and loop.vtab.b_omit_offset) {
                std.debug.assert(term.e_operator == WO.AUX);
                std.debug.assert(w.select != null and !w.select.?.i_offset.isNone());
                // Zero the OFFSET counter.
                _ = aux.emit(v, .Integer, .{ 0, w.select.?.i_offset });
            }
        }
    }
    _ = aux.emit(v, .Integer, .{ loop.vtab.idx_num, reg_args });
    _ = aux.emit(v, .Integer, .{ n_constraint, reg_args.at(1) });
    // The instruction before OP_VFilter must be the OP_Integer of argc,
    // for resolveP2Values() (tag-20250207a).
    // The program gets its own copy of the string. One the loop owns (from
    // db.gpa) is freed now, and the loop keeps the copy, which lives as
    // long as the program; out of memory, the loop keeps its string and
    // frees it with the plan.
    const addr_filter = aux.emit(v, .VFilter, .{ cur, addr_not_found, reg_args });
    if (loop.vtab.idx_str) |z| if (!db.malloc_failed) {
        if (v.alloc().dupeSentinel(u8, z, 0)) |copy| {
            aux.changeP4(v, addr_filter, .{ .z = copy });
            if (loop.vtab.need_free) {
                db.gpa.free(z);
                loop.vtab.idx_str = copy;
                loop.vtab.need_free = false;
            }
        } else |_| db.oomFault();
    };
    level.end = if (w.e_one_pass != .OFF) .none else .{ .step = .{ .op = OP.VNext, .cur = cur, .top = aux.here(v) } };
    std.debug.assert(!loop.ws_flags.MULTI_OR);

    for (0..n_constraint) |j| {
        const term = loop.a_lterm[j].?;
        if (j < 16 and (loop.vtab.omit_mask >> @intCast(j)) & 1 != 0) {
            disableTerm(level, term);
            continue;
        }
        if (term.e_operator & WO.IN != 0 and wi.smaskBit32(j) & loop.vtab.m_handle_in == 0 and !db.malloc_failed) {
            // Reload the value of the constraint into reg[reg_args+j+2]:
            // xFilter may have changed its type or encoding.
            const reg = reg_args.at(j + 2);
            for (level.in_loops) |in| {
                const op = aux.getOp(v, in.addr_in_top);
                if ((op.opcode == OP.Column and op.p3 == reg.int()) or (op.opcode == OP.Rowid and op.p2 == reg.int())) {
                    // The instruction that loaded it, again.
                    _ = aux.emitRaw(v, op.opcode, op.p1, op.p2, op.p3);
                    break;
                }
            }

            // Continue with the next row if the IN constraint fails.
            const compare = try expr_mod.pExpr(p, TK.EQ, null, null);
            if (!db.malloc_failed) {
                const i_fld = term.i_field;
                const left = term.expr.left.?;
                if (i_fld > 0) {
                    std.debug.assert(left.op == TK.VECTOR);
                    std.debug.assert(left.useXList());
                    compare.left = left.x.list.?.at(@intCast(i_fld - 1)).expr;
                } else {
                    compare.left = left;
                }
                const right = try expr_mod.exprAlloc(p.arena, TK.REGISTER, null, false);
                compare.right = right;
                right.i_table = reg.int();
                ec.exprIfFalse(p, compare, level.addr_cont, true);
                compare.left = null;
            }
        }
    }
    // The registers are kept for any IN operator loop rather than
    // released (sqlite3ReleaseTempRange() is not called).
}

/// Port of codeExprOrVector(): code the first `n_reg` elements of vector
/// `e` into registers `reg`.., or (n_reg 1) the value of `e`.
fn codeExprOrVector(p: *Parse, e_opt: ?*Expr, reg: Reg, n_reg: usize) void {
    std.debug.assert(n_reg > 0);
    if (e_opt) |e| if (expr_mod.isVector(e)) {
        if (e.useXSelect()) {
            const v = p.vdbe.?;
            std.debug.assert(e.op == TK.SELECT);
            const reg_select: Reg = ec.codeSubselect(p, e);
            _ = aux.emit(v, .Copy, .{ reg_select, reg, @as(i32, @intCast(n_reg)) - 1 });
        } else {
            const list = e.x.list.?;
            std.debug.assert(n_reg <= list.len());
            for (0..n_reg) |i| ec.exprCode(p, list.at(i).expr, reg.at(i));
        }
        return;
    };
    std.debug.assert(n_reg == 1 or p.n_err != 0);
    ec.exprCode(p, e_opt, reg);
}

/// Port of whereApplyPartialIndexConstraints(): mark coded the WHERE
/// terms implied by `truth`, the WHERE clause of the partial index that
/// drives the loop.
fn whereApplyPartialIndexConstraints(truth_arg: *Expr, i_tab_cur: i32, wc: *WhereClause) void {
    var truth = truth_arg;
    while (truth.op == TK.AND) {
        whereApplyPartialIndexConstraints(truth.left.?, i_tab_cur, wc);
        truth = truth.right.?;
    }
    for (wc.terms()) |*term| {
        if (term.wt_flags.CODED) continue;
        if (expr_mod.compare(null, term.expr, truth, i_tab_cur) == 0) {
            term.wt_flags.CODED = true;
        }
    }
}

/// Port of filterPullDown(): right after an OP_Filter, also check the
/// Bloom filters of inner loops before the index lookup, and clear their
/// reg_filter so they are not checked again.
fn filterPullDown(c: LoopCtx, addr_nxt: Label) Oom!void {
    const p = c.p;
    const w = c.w;
    const not_ready = c.not_ready;
    var i_level = c.i_level + 1;
    while (i_level < w.n_level) : (i_level += 1) {
        const level = &w.a[i_level];
        const loop = level.w_loop.?;
        if (level.reg_filter.isNone()) continue;
        if (loop.n_skip != 0) continue;
        // ConstructBloomFilter() does not set reg_filter in this case.
        if (loop.prereq & not_ready != 0) continue;
        const saved_addr_brk = level.addr_brk;
        level.addr_brk = addr_nxt;
        if (loop.ws_flags.IPK) {
            const term = loop.a_lterm[0].?;
            var reg_rowid = p.newReg();
            reg_rowid = try codeEqualityTerm(p, term, level, 0, .fwd, reg_rowid);
            _ = aux.emit(p.vdbe.?, .MustBeInt, .{ reg_rowid, addr_nxt });
            _ = aux.emitInt(p.vdbe.?, .Filter, .{ level.reg_filter, addr_nxt, reg_rowid }, 1);
        } else {
            const n_eq = loop.btree.n_eq;
            std.debug.assert(loop.ws_flags.INDEXED);
            std.debug.assert(!loop.ws_flags.COLUMN_IN);
            const eq = try codeAllEqualityTerms(p, level, .fwd, 0);
            codeApplyAffinity(p, eq.base, n_eq, eq.aff);
            _ = aux.emitInt(p.vdbe.?, .Filter, .{ level.reg_filter, addr_nxt, eq.base }, n_eq);
        }
        level.reg_filter = .none;
        level.addr_brk = saved_addr_brk;
    }
}

/// Port of whereLoopIsOneRow(): an indexed loop with IN operators visits
/// at most one row per key.
fn whereLoopIsOneRow(loop: *const WhereLoop) bool {
    const idx = loop.btree.index.?;
    if (idx.on_error != .None and loop.n_skip == 0 and loop.btree.n_eq == idx.n_key_col) {
        for (loop.a_lterm[0..loop.btree.n_eq]) |lt| {
            if (lt.?.e_operator & (WO.IS | WO.ISNULL) != 0) return false;
        }
        return true;
    }
    return false;
}

/// Port of whereExprIsReady(): false if `e` must wait for outer join
/// processing instead of being coded in the loop of `tab_item`: WHERE
/// terms with any RIGHT or LEFT join, and ON clauses that are not of an
/// outer join or not yet ripe (tag-20220513a).
fn whereExprIsReady(w: *WhereInfo, level: *const WhereLevel, tab_item: *const SrcItem, e: *const Expr) bool {
    const jtype = tab_item.fg.jointype;
    if (jtype.intersects(.{ .LEFT = true, .LTORJ = true, .RIGHT = true })) {
        if (!e.flags.intersects(.{ .OuterON = true, .InnerON = true })) {
            return false;
        } else if (jtype.LEFT and !e.flags.OuterON) {
            return false;
        } else {
            const m = wi.getMask(&w.s_mask_set, e.w.join);
            if (m & level.not_ready != 0) return false;
        }
    }
    return true;
}

// ================================================================ loops

/// The instruction that starts an index range scan in direction `dir`:
/// a seek to the first entry at (`inclusive`) or past the key, or without
/// any key (`constrained` false) the first entry of the index.
fn rangeStartOp(constrained: bool, inclusive: bool, dir: Dir) OP {
    if (!constrained) {
        // Without a key there is no bound to exclude.
        std.debug.assert(inclusive);
        return dir.scanStart();
    }
    return dir.seek(inclusive);
}

/// The test that leaves an index range scan in direction `dir` once the
/// index cursor is past the key at the end of the range, which belongs to
/// the range if `inclusive`.
fn rangeEndOp(inclusive: bool, dir: Dir) OP {
    return switch (dir) {
        .fwd => if (inclusive) OP.IdxGT else OP.IdxGE,
        .rev => if (inclusive) OP.IdxLT else OP.IdxLE,
    };
}

/// The seek to the first rowid satisfying "rowid <tk> X". A vector X
/// (a row value) only bounds the first field, so the seek includes it
/// and the term stays to be tested.
fn rowidSeekOp(tk: u8, vector: bool) OP {
    return switch (tk) {
        TK.GT => if (vector) OP.SeekGE else OP.SeekGT,
        TK.GE => OP.SeekGE,
        TK.LT => if (vector) OP.SeekLE else OP.SeekLT,
        TK.LE => OP.SeekLE,
        else => unreachable,
    };
}

/// The comparison of the end value (P1) with the rowid (P3) that leaves
/// a rowid range scan in direction `dir`; the end value belongs to the
/// range if `inclusive`.
fn rowidEndOp(inclusive: bool, dir: Dir) OP {
    return switch (dir) {
        .fwd => if (inclusive) OP.Gt else OP.Ge,
        .rev => if (inclusive) OP.Lt else OP.Le,
    };
}

/// How a loop reads its table: the cases of sqlite3WhereCodeOneLoopStart().
const Kind = enum {
    /// A FROM-clause subquery implemented as a co-routine.
    coroutine,
    /// A virtual table, read with OP_VFilter and OP_VNext.
    vtab,
    /// One row by rowid equality, or several by "rowid IN (...)".
    rowid_eq,
    /// An inequality on the rowid.
    rowid_range,
    /// A search or scan of an index.
    index,
    /// Two or more separately indexed terms connected by OR.
    multi_or,
    /// No usable index: the whole table.
    full_scan,

    fn classify(item: *const SrcItem, loop: *const WhereLoop) Kind {
        const f = loop.ws_flags;
        if (item.fg.via_coroutine) return .coroutine;
        if (f.VIRTUALTABLE) return .vtab;
        if (f.IPK and f.intersects(.{ .COLUMN_IN = true, .COLUMN_EQ = true })) return .rowid_eq;
        if (f.IPK and f.COLUMN_RANGE) return .rowid_range;
        if (f.INDEXED) return .index;
        if (f.MULTI_OR) return .multi_or;
        return .full_scan;
    }
};

/// The loop being coded: level `i_level` of `w`.
const LoopCtx = struct {
    p: *Parse,
    v: *Vdbe,
    w: *WhereInfo,
    i_level: usize,
    level: *WhereLevel,
    loop: *WhereLoop,
    /// The FROM entry the loop reads.
    item: *SrcItem,
    /// Its table cursor.
    cur: Cursor,
    dir: Dir,
    /// The tables not available before this loop, this one included
    /// (level.not_ready is without it).
    not_ready: Bitmask,
};

/// Port of sqlite3WhereCodeOneLoopStart(): code the start of loop
/// `i_level` (`level` is &w.a[i_level]); returns the tables not yet
/// available after it.
pub fn codeOneLoopStart(p: *Parse, v: *Vdbe, w: *WhereInfo, i_level: usize, level: *WhereLevel, not_ready: Bitmask) Oom!Bitmask {
    const item = w.tab_list.at(level.i_from);
    level.not_ready = not_ready & ~wi.getMask(&w.s_mask_set, item.i_cursor);
    const c: LoopCtx = .{
        .p = p,
        .v = v,
        .w = w,
        .i_level = i_level,
        .level = level,
        .loop = level.w_loop.?,
        .item = item,
        .cur = .from(item.i_cursor),
        .dir = .of((w.rev_mask >> @intCast(i_level)) & 1 != 0),
        .not_ready = not_ready,
    };

    // Labels for "break" and "continue". addr_nxt continues with the next
    // IN combination; without IN operators it is addr_brk.
    level.addr_nxt = level.addr_brk;
    level.addr_cont = aux.newLabel(p);

    // The match flag of the right table of a LEFT JOIN.
    std.debug.assert(w.wctrl_flags.intersects(.{ .OR_SUBCLAUSE = true, .RIGHT_JOIN = true }) or
        level.i_from > 0 or !item.fg.jointype.LEFT);
    if (level.i_from > 0 and item.fg.jointype.LEFT) {
        level.i_left_join = p.newReg();
        _ = aux.emit(v, .Integer, .{ 0, level.i_left_join });
        if (item.fg.via_coroutine) _ = aux.emit(v, .NullRow, .{ c.cur, 1 });
    }

    // The index whose columns the WHERE terms may read, if the loop reads
    // an index and the table too.
    var idx: ?*Index = null;
    switch (Kind.classify(item, c.loop)) {
        .coroutine => codeCoroutineLoop(c),
        .vtab => try codeVirtualLoop(c),
        .rowid_eq => try codeRowidEqLoop(c),
        .rowid_range => codeRowidRangeLoop(c),
        .index => idx = try codeIndexLoop(c),
        .multi_or => try codeMultiOrLoop(c),
        .full_scan => codeFullScan(c),
    }
    level.addr_visit = aux.here(v);

    codePushDownTerms(c, idx);
    codeTransitiveTerms(c);
    if (level.rj) |rj| codeRightJoinMatch(c, rj);

    // LEFT OUTER JOIN: record that a row of the right table matched.
    if (!level.i_left_join.isNone()) {
        level.addr_first = aux.here(v);
        _ = aux.emit(v, .Integer, .{ 1, level.i_left_join });
    }

    if (level.rj) |rj| {
        // The subroutine for the interior loops of the RIGHT JOIN: inline
        // normally, and run at the end for unmatched rows of the table
        // with all tables to the left set to NULL.
        _ = aux.emit(v, .BeginSubrtn, .{ 0, rj.reg_return });
        rj.addr_subrtn = aux.here(v);
        std.debug.assert(p.within_rj_subrtn < 255);
        p.within_rj_subrtn += 1;
    }

    if (!level.i_left_join.isNone() or level.rj != null) codeOuterJoinTerms(c);
    return level.not_ready;
}

/// A FROM-clause subquery implemented as a co-routine: each OP_Yield
/// gives the next row.
fn codeCoroutineLoop(c: LoopCtx) void {
    std.debug.assert(c.item.fg.is_subquery);
    const subq = c.item.u4.subq.?;
    const reg_yield = subq.reg_return;
    _ = aux.emit(c.v, .InitCoroutine, .{ reg_yield, 0, subq.addr_fill_sub.? });
    c.level.end = .{ .goto = aux.emit(c.v, .Yield, .{ reg_yield, c.level.addr_brk }) };
}

/// Case 2 of sqlite3WhereCodeOneLoopStart(): one row by rowid equality,
/// or several by "rowid IN (...)".
fn codeRowidEqLoop(c: LoopCtx) Oom!void {
    const p = c.p;
    const v = c.v;
    const level = c.level;
    std.debug.assert(c.loop.btree.n_eq == 1);
    const term = c.loop.a_lterm[0].?;
    // A register of its own, kept even if the rowid ends up in another.
    const rowid_reg = try codeEqualityTerm(p, term, level, 0, c.dir, p.newReg());
    const addr_nxt = level.addr_nxt;
    if (!level.reg_filter.isNone()) {
        _ = aux.emit(v, .MustBeInt, .{ rowid_reg, addr_nxt });
        _ = aux.emitInt(v, .Filter, .{ level.reg_filter, addr_nxt, rowid_reg }, 1);
        try filterPullDown(c, addr_nxt);
    }
    _ = aux.emit(v, .SeekRowid, .{ c.cur, addr_nxt, rowid_reg });
    level.end = .none;
}

/// Case 3 of sqlite3WhereCodeOneLoopStart(): an inequality on the rowid.
fn codeRowidRangeLoop(c: LoopCtx) void {
    const p = c.p;
    const v = c.v;
    const level = c.level;
    const loop = c.loop;
    const cur = c.cur;
    const addr_brk = level.addr_brk;
    var test_op: OP = OP.Noop;
    var mem_end_value: Reg = .none;
    var j: usize = 0;
    var start: ?*WhereTerm = null;
    var end: ?*WhereTerm = null;
    if (loop.ws_flags.BTM_LIMIT) {
        start = loop.a_lterm[j];
        j += 1;
    }
    if (loop.ws_flags.TOP_LIMIT) {
        end = loop.a_lterm[j];
        j += 1;
    }
    std.debug.assert(start != null or end != null);
    if (c.dir == .rev) std.mem.swap(?*WhereTerm, &start, &end);
    if (start) |s| {
        std.debug.assert(!s.wt_flags.VNULL);
        const x = s.expr;
        const temps = p.tempScope();
        defer temps.end(p);
        var bound: Reg = undefined;
        const is_vec = expr_mod.isVector(x.right.?);
        if (is_vec) {
            bound = p.temp();
            codeExprOrVector(p, x.right, bound, 1);
        } else {
            bound = ec.codeTemp(p, x.right);
            disableTerm(level, s);
        }
        const op = rowidSeekOp(x.op, is_vec);
        _ = aux.emitAny(v, op, .{ .cursor, .jump, .reg }, .{ cur, addr_brk, bound });
    } else {
        _ = emitScanStart(v, c.dir, cur, .of(level.addr_halt));
    }
    if (end) |e| {
        const x = e.expr;
        std.debug.assert(!e.wt_flags.VNULL);
        mem_end_value = p.newReg();
        codeExprOrVector(p, x.right, mem_end_value, 1);
        const is_vec = expr_mod.isVector(x.right.?);
        test_op = rowidEndOp(is_vec or (x.op != TK.LT and x.op != TK.GT), c.dir);
        if (!is_vec) disableTerm(level, e);
    }
    level.end = .{ .step = .{ .op = c.dir.step(), .cur = cur, .top = aux.here(v) } };
    if (test_op != OP.Noop) {
        const rowid_reg = p.newReg();
        _ = aux.emit(v, .Rowid, .{ cur, rowid_reg });
        _ = aux.emitAny(v, test_op, .{ .reg, .jump, .reg }, .{ mem_end_value, addr_brk, rowid_reg });
        aux.changeP5(v, vi.CmpP5.init(Aff.numeric, .{ .jump_if_null = true }));
    }
}

/// Case 6 of sqlite3WhereCodeOneLoopStart(): no usable index; scan the
/// whole table.
fn codeFullScan(c: LoopCtx) void {
    const level = c.level;
    if (c.item.fg.is_recursive) {
        // A recursive table has one row in a pseudo-cursor: no OP_Rewind
        // or OP_Next.
        level.end = .none;
    } else {
        const start = emitScanStart(c.v, c.dir, c.cur, .of(level.addr_halt));
        level.end = .{ .step = .{ .op = c.dir.step(), .cur = c.cur, .top = start.plus(1), .p5 = .fullscan_step } };
    }
}

/// The passes of codePushDownTerms(), in order.
const PushDownPass = enum {
    /// Only terms covered by the index the loop reads.
    covered,
    /// All other terms but those with correlated subqueries.
    plain,
    /// Everything else.
    varselect,
};

/// Code every term that can be computed from the tables available now
/// ("MySQL push-down"), in passes: first the terms covered by `idx`, the
/// index the loop reads, so they are tested before the table is.
fn codePushDownTerms(c: LoopCtx, idx: ?*Index) void {
    const p = c.p;
    const v = c.v;
    const w = c.w;
    const level = c.level;
    var pass: PushDownPass = if (idx != null) .covered else .plain;
    while (true) {
        var next: ?PushDownPass = null;
        for (w.s_wc.terms()) |*term| {
            var skip_like: ?Addr = null;
            if (term.wt_flags.intersects(.{ .VIRTUAL = true, .CODED = true })) continue;
            if (term.prereq_all & level.not_ready != 0) {
                w.untested_terms = true;
                continue;
            }
            const e = term.expr;
            if (!whereExprIsReady(w, level, c.item, e)) continue;
            if (pass == .covered and !expr_mod.coveredByIndex(e, level.i_tab_cur.int(), idx.?)) {
                next = .plain;
                continue;
            }
            if (pass != .varselect and term.wt_flags.VARSELECT) {
                if (next == null) next = .varselect;
                continue;
            }
            if (term.wt_flags.LIKECOND) {
                // The range scan proves the LIKE true for strings, so skip
                // the like() call except on the pass that compares BLOBs.
                if (level.like_rep) |lr| {
                    const op: OP = switch (lr.dir) {
                        .fwd => OP.If,
                        .rev => OP.IfNot,
                    };
                    skip_like = aux.emitAny(v, op, .{ .reg, .jump, .int }, .{lr.cntr});
                }
            }
            ec.exprIfFalse(p, e, level.addr_cont, true);
            if (skip_like) |a| aux.landHere(v, a);
            term.wt_flags.CODED = true;
        }
        pass = next orelse break;
    }
}

/// Implied constraints by transitivity of "==": with "t1.a=t2.b" and
/// "t2.b=123", the t1 loop can test "t1.a=123".
fn codeTransitiveTerms(c: LoopCtx) void {
    const wc = &c.w.s_wc;
    const level = c.level;
    const i_cur = c.item.i_cursor;
    for (wc.a[0..@intCast(wc.n_base)]) |*term| {
        if (term.wt_flags.intersects(.{ .VIRTUAL = true, .CODED = true })) continue;
        if (term.e_operator & (WO.EQ | WO.IS) == 0) continue;
        if (term.e_operator & WO.EQUIV == 0) continue;
        if (term.left_cursor != i_cur) continue;
        if (c.item.fg.jointype.intersects(.{ .LEFT = true, .LTORJ = true, .RIGHT = true })) continue;
        const e = term.expr;
        std.debug.assert(!e.flags.OuterON);
        std.debug.assert(term.prereq_right & level.not_ready != 0);
        std.debug.assert(term.e_operator & (WO.OR | WO.AND) == 0);
        const alt = wl.findTerm(wc, i_cur, term.left_column, c.not_ready, WO.EQ | WO.IN | WO.IS, null) orelse continue;
        if (alt.wt_flags.CODED) continue;
        if (alt.expr.flags.Collate) continue;
        if (alt.e_operator & WO.IN != 0 and alt.expr.useXSelect() and alt.expr.x.select.?.e_list.?.len() > 1) {
            continue;
        }
        var e_alt = alt.expr.*;
        e_alt.left = e.left;
        ec.exprIfFalse(c.p, &e_alt, level.addr_cont, true);
        alt.wt_flags.CODED = true;
    }
}

/// RIGHT OUTER JOIN: record that the current row of the right table
/// matched, by storing its PK in the iMatch index and the Bloom filter.
fn codeRightJoinMatch(c: LoopCtx, rj: *wi.WhereRightJoin) void {
    const p = c.p;
    const v = c.v;
    const tab = c.item.s_tab.?;
    const temps = p.tempScope();
    defer temps.end(p);
    const n_pk = pkColumnCount(tab);
    // r: the record, then the PK.
    const r = p.tempRange(n_pk + 1);
    codeLoadPrimaryKey(v, tab, c.cur, r.at(1));
    const jmp1 = aux.emitInt(v, .Found, .{ rj.i_match, 0, r.at(1) }, n_pk);
    _ = aux.emit(v, .MakeRecord, .{ r.at(1), n_pk, r });
    _ = aux.emitInt(v, .IdxInsert, .{ rj.i_match, r, r.at(1) }, n_pk);
    if (!rj.reg_bloom.isNone()) {
        _ = aux.emitInt(v, .FilterAdd, .{ rj.reg_bloom, 0, r.at(1) }, n_pk);
    }
    aux.landHere(v, jmp1);
}

/// WHERE clause constraints apply to the result of an OUTER JOIN, so they
/// are coded after its row elimination (tag-20220513a).
fn codeOuterJoinTerms(c: LoopCtx) void {
    const wc = &c.w.s_wc;
    for (wc.a[0..@intCast(wc.n_base)]) |*term| {
        if (term.wt_flags.intersects(.{ .VIRTUAL = true, .CODED = true })) continue;
        if (term.prereq_all & c.level.not_ready != 0) {
            std.debug.assert(c.w.untested_terms);
            continue;
        }
        if (c.item.fg.jointype.LTORJ) continue;
        ec.exprIfFalse(c.p, term.expr, c.level.addr_cont, true);
        term.wt_flags.CODED = true;
    }
}

/// The instruction that starts an index range scan: a seek, whose P3 is
/// the register of the key, or OP_Rewind or OP_Last, which take no key
/// but get the register in P3 all the same.
fn emitRangeStart(v: *Vdbe, op: OP, cur: Cursor, dest: Label, key: Reg, n_key: i32) void {
    switch (op) {
        OP.Rewind, OP.Last => _ = aux.emitAnyInt(v, op, .{ .cursor, .jump, .int }, .{ cur, dest, key.int() }, n_key),
        else => _ = aux.emitAnyInt(v, op, .{ .cursor, .jump, .reg }, .{ cur, dest, key }, n_key),
    }
}

/// One end of the range of an index range scan, on index column nEq.
const Bound = struct {
    /// The inequality that bounds the range, or null for none.
    term: ?*WhereTerm = null,
    /// The number of index columns the term constrains: more than one for
    /// a row value.
    n_col: u16 = 0,
    /// Whether the entries equal to the bound are in the range.
    inclusive: bool = true,
    /// Whether NULL is the bound instead of a term: the start of the range
    /// is past the NULLs, or its end is at the first NULL.
    at_null: bool = false,

    fn of(term: *WhereTerm, n_col: u16) Bound {
        return .{ .term = term, .n_col = n_col, .inclusive = term.e_operator & (WO.LE | WO.GE) != 0 };
    }
};

/// An index range scan coded by codeIndexLoop(): the ==/IN values of the
/// first nEq index columns, then a range on the next one.
const IndexRange = struct {
    ix: *Index,
    idx_cur: Cursor,
    n_eq: u16,
    /// The bounds in scan order: the scan starts at `start`.
    start: Bound,
    end: Bound,
    /// The key: the ==/IN values from here, then the value of a bound.
    reg_base: Reg,
    /// The affinities of the key, and a copy of those after nEq for the
    /// end bound; null if out of memory.
    z_start_aff: ?[:0]u8,
    z_end_aff: ?[:0]u8,
    /// Where the scan goes once past the range.
    addr_nxt: Label,
    /// The flag of a big-null scan (WhereLevel.BigNull), or none.
    reg_bignull: Reg,
};

/// Seek the index cursor to the start of range `r`: the start bound goes
/// to the key after the ==/IN values, then the seek, unless the skip-scan
/// code already left the cursor there. A big-null scan gets a second seek,
/// to the other side of the NULLs, which the first pass jumps over.
/// Returns the OP_SeekScan whose jump the end-of-range test sets, if any.
fn codeRangeStart(c: LoopCtx, r: *IndexRange) Oom!?Addr {
    const p = c.p;
    const v = c.v;
    const level = c.level;
    const loop = c.loop;
    const start = &r.start;
    const key = r.reg_base.at(r.n_eq);

    var n_constraint: i32 = r.n_eq;
    if (start.term) |t| {
        std.debug.assert(!start.at_null);
        const right = t.expr.right.?;
        codeExprOrVector(p, right, key, start.n_col);
        whereLikeOptimizationStringFixup(v, level, t);
        if (!t.wt_flags.VNULL and expr_mod.canBeNull(right)) {
            _ = aux.emit(v, .IsNull, .{ key, r.addr_nxt });
        }
        if (r.z_start_aff) |z| updateRangeAffinityStr(right, start.n_col, z[r.n_eq..]);
        n_constraint += start.n_col;
        if (!expr_mod.isVector(right)) {
            disableTerm(level, t);
        } else {
            // A row value bounds the seek only; the term stays to be tested.
            start.inclusive = true;
        }
    } else if (start.at_null) {
        // Seek past the NULLs.
        start.inclusive = false;
        _ = aux.emit(v, .Null, .{ 0, key });
        n_constraint += 1;
    } else if (!r.reg_bignull.isNone()) {
        // A big-null scan whose first pass is over the NULLs: seek to
        // them.
        _ = aux.emit(v, .Null, .{ 0, key });
        n_constraint += 1;
    }
    codeApplyAffinity(p, r.reg_base, n_constraint - @intFromBool(start.at_null), r.z_start_aff);
    if (loop.n_skip > 0 and n_constraint == loop.n_skip) {
        // The skip-scan code in codeAllEqualityTerms() already left the
        // cursor on the right row.
        return null;
    }

    if (!r.reg_bignull.isNone()) _ = aux.emit(v, .Integer, .{ 1, r.reg_bignull });
    if (!level.reg_filter.isNone()) {
        _ = aux.emitInt(v, .Filter, .{ level.reg_filter, r.addr_nxt, r.reg_base }, r.n_eq);
        try filterPullDown(c, r.addr_nxt);
    }

    // Without any key (n_constraint 0) the scan starts at the first entry.
    var addr_seek_scan: ?Addr = null;
    const op = rangeStartOp(n_constraint > 0, start.inclusive, c.dir);
    if (loop.ws_flags.IN_SEEKSCAN and op == OP.SeekGE) {
        std.debug.assert(r.reg_bignull.isNone());
        // TUNING: try about log(N) steps before giving up and seeking.
        const scan = aux.emit(v, .SeekScan, .{@divTrunc(@as(i32, r.ix.ai_row_log_est[0]) + 9, 10)});
        if (start.term != null or r.end.term != null) {
            aux.changeP5(v, 1);
            aux.setJump(v, scan, aux.here(v).plus(1));
        } else {
            addr_seek_scan = scan;
        }
    }
    emitRangeStart(v, op, r.idx_cur, r.addr_nxt, r.reg_base, n_constraint);

    std.debug.assert(!start.at_null or !r.end.at_null);
    if (!r.reg_bignull.isNone()) {
        // The seek of the second pass, to the other side of the NULLs.
        std.debug.assert(start.at_null or r.end.at_null);
        std.debug.assert(r.end.at_null == start.inclusive);
        _ = aux.emit(v, .Goto, .{ 0, aux.here(v).plus(2) });
        const op2 = rangeStartOp(n_constraint > 1, true, c.dir);
        emitRangeStart(v, op2, r.idx_cur, r.addr_nxt, r.reg_base, n_constraint - @intFromBool(start.inclusive));
    }
    return addr_seek_scan;
}

/// The end of range `r`: the end bound goes to the key after the ==/IN
/// values, then, at the top of the loop body (returned), the test that
/// leaves the loop once the index cursor is past it. A big-null scan has
/// a test for each of its passes, chosen by its flag.
/// `addr_seek_scan` is the OP_SeekScan that jumps to the test, if any.
fn codeRangeEnd(c: LoopCtx, r: *IndexRange, addr_seek_scan: ?Addr) Addr {
    const p = c.p;
    const v = c.v;
    const level = c.level;
    const end = &r.end;
    const key = r.reg_base.at(r.n_eq);

    var n_constraint: i32 = r.n_eq;
    std.debug.assert(level.end == .none);
    if (end.term) |t| {
        const right = t.expr.right.?;
        std.debug.assert(addr_seek_scan == null);
        codeExprOrVector(p, right, key, end.n_col);
        whereLikeOptimizationStringFixup(v, level, t);
        if (!t.wt_flags.VNULL and expr_mod.canBeNull(right)) {
            _ = aux.emit(v, .IsNull, .{ key, r.addr_nxt });
        }
        if (r.z_end_aff) |z| {
            updateRangeAffinityStr(right, end.n_col, z);
            codeApplyAffinity(p, key, end.n_col, z);
        } else {
            std.debug.assert(p.db.malloc_failed);
        }
        n_constraint += end.n_col;
        if (!expr_mod.isVector(right)) {
            disableTerm(level, t);
        } else {
            // As at the start: the term stays to be tested.
            end.inclusive = true;
        }
    } else if (end.at_null) {
        // The NULLs end the range, excluded. A big-null scan has the
        // NULL in the key already, from the start, and includes it.
        if (r.reg_bignull.isNone()) {
            _ = aux.emit(v, .Null, .{ 0, key });
            end.inclusive = false;
        }
        n_constraint += 1;
    }

    const top = aux.here(v);
    if (n_constraint != 0) {
        if (!r.reg_bignull.isNone()) {
            // Skip the end-of-range check during the NULL-scan.
            _ = aux.emit(v, .IfNot, .{ r.reg_bignull, aux.here(v).plus(3) });
        }
        const op = rangeEndOp(end.inclusive, c.dir);
        _ = aux.emitAnyInt(v, op, .{ .cursor, .jump, .reg }, .{ r.idx_cur, r.addr_nxt, r.reg_base }, n_constraint);
        if (addr_seek_scan) |a| aux.landHere(v, a);
    }
    if (!r.reg_bignull.isNone()) {
        // During the NULL-scan, stop at the end of the NULLs.
        std.debug.assert(r.start.at_null != end.at_null);
        _ = aux.emit(v, .If, .{ r.reg_bignull, aux.here(v).plus(2) });
        const op = rangeEndOp(r.start.at_null, c.dir);
        _ = aux.emitAnyInt(v, op, .{ .cursor, .jump, .reg }, .{ r.idx_cur, r.addr_nxt, r.reg_base }, n_constraint + @intFromBool(r.start.at_null));
    }
    return top;
}

/// Seek the table cursor to the row of the index entry, unless the index
/// covers the loop. Returns whether the table is left out.
fn codeIndexTableSeek(c: LoopCtx, ix: *Index, idx_cur: Cursor) Oom!bool {
    const omit_table = c.loop.ws_flags.IDX_ONLY and
        !c.w.wctrl_flags.intersects(.{ .OR_SUBCLAUSE = true, .RIGHT_JOIN = true });
    if (omit_table) return true;
    if (ix.table.hasRowid()) {
        try codeDeferredSeek(c.w, ix, c.cur, idx_cur);
    } else if (c.cur != idx_cur) {
        // WITHOUT ROWID: look the primary key up in the table.
        const p = c.p;
        const v = c.v;
        const pk = build.primaryKeyIndex(ix.table).?;
        const n_pk: i32 = pk.n_key_col;
        const rowid_reg = p.newRegs(n_pk);
        for (0..pk.n_key_col) |jj| {
            const k = build.tableColumnToIndex(ix, pk.ai_column[jj]);
            _ = aux.emit(v, .Column, .{ idx_cur, k, rowid_reg.at(jj) });
        }
        _ = aux.emitInt(v, .NotFound, .{ c.cur, c.level.addr_cont, rowid_reg }, n_pk);
    }
    return false;
}

/// Case 4 of sqlite3WhereCodeOneLoopStart(): a search using an index,
/// with zero or more ==/IN/IS terms on its left-most columns and maybe
/// an inequality on the next one. Returns pIdx, or null if the loop uses
/// the index only.
fn codeIndexLoop(c: LoopCtx) Oom!?*Index {
    const p = c.p;
    const v = c.v;
    const w = c.w;
    const level = c.level;
    const loop = c.loop;
    const dir = c.dir;

    const n_eq: u16 = loop.btree.n_eq;
    const ix = loop.btree.index.?;
    const idx_cur = level.i_idx_cur;
    std.debug.assert(n_eq >= loop.n_skip);

    // The inequality terms on column nEq: lo is the lower bound in index
    // order, hi the upper.
    var lo: Bound = .{};
    var hi: Bound = .{};
    var n_extra_reg: i32 = 0;
    var j: usize = n_eq;
    if (loop.ws_flags.BTM_LIMIT) {
        lo = .of(loop.a_lterm[j].?, loop.btree.n_btm);
        j += 1;
        n_extra_reg = @max(n_extra_reg, @as(i32, loop.btree.n_btm));
        // LIKE optimization range constraints always come in pairs.
        std.debug.assert(!lo.term.?.wt_flags.LIKEOPT or loop.ws_flags.TOP_LIMIT);
    }
    if (loop.ws_flags.TOP_LIMIT) {
        hi = .of(loop.a_lterm[j].?, loop.btree.n_top);
        n_extra_reg = @max(n_extra_reg, @as(i32, loop.btree.n_top));
        if (hi.term.?.wt_flags.LIKEOPT) {
            std.debug.assert(lo.term != null and lo.term.?.wt_flags.LIKEOPT);
            const cntr = p.newReg();
            _ = aux.emit(v, .Integer, .{ 1, cntr });
            level.like_rep = .{ .cntr = cntr, .dir = dir.overColumn(ix, n_eq), .top = aux.here(v) };
        }
        if (lo.term == null) {
            // Without a lower bound the range starts past the NULLs.
            const col = ix.ai_column[n_eq];
            if ((col >= 0 and ix.table.cols[@intCast(col)].not_null == .None) or col == int.XN_EXPR) {
                lo.at_null = true;
            }
        }
    }
    std.debug.assert(hi.term == null or !hi.term.?.wt_flags.VNULL);

    // A "big-null" sort on column nEq (ASC NULLS LAST or DESC NULLS
    // FIRST) scans the NULL and non-NULL entries separately.
    var reg_bignull: Reg = .none;
    if (!loop.ws_flags.intersects(.{ .TOP_LIMIT = true, .BTM_LIMIT = true }) and loop.ws_flags.BIGNULL_SORT) {
        std.debug.assert(!lo.at_null and n_extra_reg == 0 and lo.n_col == 0 and hi.n_col == 0);
        n_extra_reg = 1;
        lo.at_null = true;
        reg_bignull = p.newReg();
        if (!level.i_left_join.isNone()) _ = aux.emit(v, .Integer, .{ 0, reg_bignull });
        level.bignull = .{ .flag = reg_bignull, .next = aux.newLabel(p) };
    }

    // A scan that meets the values of column nEq in descending order (a
    // reverse scan of an ascending column, or a forward scan of a
    // descending one) starts at the upper bound.
    if (n_eq < ix.n_column and dir.overColumn(ix, n_eq) == .rev) {
        std.mem.swap(Bound, &lo, &hi);
    }

    if (c.i_level > 0 and loop.ws_flags.IN_SEEKSCAN) {
        // Make sure the index cursor is not on a valid row for the first
        // iteration, in case OP_SeekScan is used.
        _ = aux.emit(v, .NullRow, .{idx_cur});
    }

    // The ==/IN terms go to registers reg_base...
    const eq = try codeAllEqualityTerms(p, level, dir, n_extra_reg);
    std.debug.assert(eq.aff == null or eq.aff.?.len >= n_eq);
    var z_end_aff: ?[:0]u8 = null;
    if (eq.aff) |z| if (hi.n_col != 0) {
        z_end_aff = try p.arena.dupeSentinel(u8, std.mem.sliceTo(z[n_eq..], 0), 0);
    };
    var r: IndexRange = .{
        .ix = ix,
        .idx_cur = idx_cur,
        .n_eq = n_eq,
        .start = lo,
        .end = hi,
        .reg_base = eq.base,
        .z_start_aff = eq.aff,
        .z_end_aff = z_end_aff,
        .addr_nxt = if (level.bignull) |b| b.next else level.addr_nxt,
        .reg_bignull = reg_bignull,
    };

    const addr_seek_scan = try codeRangeStart(c, &r);
    const top = codeRangeEnd(c, &r, addr_seek_scan);

    if (loop.ws_flags.IN_EARLYOUT) {
        _ = aux.emit(v, .SeekHit, .{ idx_cur, n_eq, n_eq });
    }

    const omit_table = try codeIndexTableSeek(c, ix, idx_cur);

    if (level.i_left_join.isNone()) {
        // A partial index driving the loop implies some WHERE terms; not
        // on an outer join (tickets 623eff57e76d45f6, 7dee41d32506c4ae).
        if (ix.part_idx_where) |pw| {
            if (level.rj == null) whereApplyPartialIndexConstraints(pw, c.item.i_cursor, &w.s_wc);
        }
    } else {
        // The OR optimization does not apply to the right table of a LEFT
        // JOIN.
        std.debug.assert(!w.wctrl_flags.intersects(.{ .OR_SUBCLAUSE = true, .RIGHT_JOIN = true }));
    }

    // The instruction that ends the loop.
    if (loop.ws_flags.ONEROW or
        (level.in_loops.len != 0 and reg_bignull.isNone() and whereLoopIsOneRow(loop)))
    {
        level.end = .none;
    } else {
        level.end = .{ .step = .{
            .op = dir.step(),
            .cur = idx_cur,
            .top = top,
            .p3 = if (loop.ws_flags.UNQ_WANTED) 1 else 0,
            .p5 = if (!loop.ws_flags.intersects(wi.WS.CONSTRAINT)) .fullscan_step else .none,
        } };
    }
    return if (omit_table) null else ix;
}

/// Case 5 of sqlite3WhereCodeOneLoopStart(): two or more separately
/// indexed terms connected by OR. Each term gets its own sub-WHERE loop
/// (sqlite3WhereBegin() with WHERE_OR_SUBCLAUSE) that skips rows already
/// seen (a RowSet, or an ephemeral index of PKs for WITHOUT ROWID) and
/// calls the loop body as a subroutine:
///
///          Null       1                # Zero the rowset in reg 1
///        sqlite3WhereBegin(<term>)     # once per OR term
///          RowSetTest                  # Insert rowid into rowset
///          Gosub      2 A
///        sqlite3WhereEnd()
///          Goto       B                # The loop is finished.
///       A: <loop body>
///          Return     2                # Jump back to the Gosub
///       B: <after the loop>
fn codeMultiOrLoop(c: LoopCtx) Oom!void {
    const p = c.p;
    const v = c.v;
    const w = c.w;
    const i_level = c.i_level;
    const level = c.level;
    const loop = c.loop;
    const wc = &w.s_wc;
    const tab_item = c.item;
    const i_cur = tab_item.i_cursor;
    const cur = c.cur;

    var cov: ?*Index = null;
    const i_cov_cur = p.newCursor();
    const reg_return = p.newReg();
    // The rows seen so far: a RowSet in a register, or the cursor of an
    // ephemeral index of the PKs of a WITHOUT ROWID table.
    var reg_rowset: Reg = .none;
    var seen_cur: Cursor = undefined;
    var reg_rowid: Reg = .none;
    const loop_body = aux.newLabel(p);
    var untested_terms = false;
    var and_expr: ?*Expr = null;
    const tab = tab_item.s_tab.?;

    const term = loop.a_lterm[0].?;
    std.debug.assert(term.e_operator & WO.OR != 0);
    std.debug.assert(term.wt_flags.ORINFO);
    const or_wc = &term.or_info.?.wc;

    // The SrcList of the sub-WHERE loops: this table in a[0], then the
    // notReady tables.
    var or_tab: *SrcList = undefined;
    if (w.n_level > 1 or tab_item.fg.from_exists) {
        const n_not_ready = w.n_level - i_level - 1;
        const ot = try p.arena.create(SrcList);
        ot.* = .{};
        try ot.items.ensureTotalCapacityPrecise(p.arena, n_not_ready + 1);
        ot.items.appendAssumeCapacity(tab_item.*);
        for (1..n_not_ready + 1) |k| {
            ot.items.appendAssumeCapacity(w.tab_list.at(w.a[i_level + k].i_from).*);
        }
        // The EXISTS early exit applies to this table's whole loop, not
        // to the sub-loops.
        ot.at(0).fg.from_exists = false;
        or_tab = ot;
    } else {
        or_tab = w.tab_list;
    }

    // The rowset starts empty (NULL), or an ephemeral index for the PKs of
    // a WITHOUT ROWID table. regReturn starts as the address after the
    // final OP_Return, for LEFT JOIN cases that jump into the body.
    if (!w.wctrl_flags.DUPLICATES_OK) {
        if (tab.hasRowid()) {
            reg_rowset = p.newReg();
            _ = aux.emit(v, .Null, .{ 0, reg_rowset });
        } else {
            const pk = build.primaryKeyIndex(tab).?;
            seen_cur = p.newCursor();
            _ = aux.emit(v, .OpenEphemeral, .{ seen_cur, pk.n_key_col });
            aux.setP4KeyInfo(p, pk);
        }
        reg_rowid = p.newReg();
    }
    const ret_init = aux.emit(v, .Integer, .{ 0, reg_return });

    // For a WHERE clause "(x1 OR x2 OR ...) AND y", code each xN as
    // "xN AND w", where w is the usable terms of y: no ON clause terms
    // of a LEFT JOIN, no vector slices (dbsqlfuzz 80a9fade844b4fb4), no
    // subqueries (tag-20220303a).
    if (wc.n_term > 1) {
        for (wc.terms()) |*t| {
            if (t == term) continue;
            if (t.wt_flags.intersects(.{ .VIRTUAL = true, .CODED = true, .SLICE = true })) continue;
            if (t.e_operator & WO.ALL == 0) continue;
            const e = t.expr;
            if (e.flags.Subquery) continue;
            if (!whereExprIsReady(w, level, tab_item, e)) continue;
            const dup = try expr_mod.exprDup(p.arena, e);
            and_expr = try expr_mod.exprAnd(p, and_expr, dup);
        }
        if (and_expr != null) {
            // C uses TK_AND|0x10000 to avoid the AND short-circuit of
            // sqlite3PExpr(); pExpr() has none.
            and_expr = try expr_mod.pExpr(p, TK.AND, null, and_expr);
        }
    }

    // A separate WHERE loop for each OR term, calling the loop body as a
    // subroutine for rows not seen before.
    _ = aux.explain(p, true, "MULTI-INDEX OR", .{});
    const n_or_term: usize = @intCast(or_wc.n_term);
    for (0..n_or_term) |ii| {
        const or_term = &or_wc.a[ii];
        if (or_term.left_cursor != i_cur and or_term.e_operator & WO.AND == 0) continue;
        var or_expr = (try expr_mod.exprDup(p.arena, or_term.expr)).?;
        var jmp1: ?Addr = null;
        if (and_expr) |ae| {
            ae.left = or_expr;
            or_expr = ae;
        }
        _ = aux.explain(p, true, "INDEX {d}", .{ii + 1});
        const sub = where_mod.whereBegin(p, or_tab, or_expr, null, null, null, .{ .OR_SUBCLAUSE = true }, .{ .cursor = i_cov_cur }) orelse continue;
        const addr_explain = try explainOneScan(p, or_tab, &sub.a[0], .{});
        addScanStatus(v, or_tab, &sub.a[0], addr_explain);

        // Skip rows seen by prior sub-WHERE loops, and record this one.
        if (!w.wctrl_flags.DUPLICATES_OK) {
            const i_set: i32 = if (ii == n_or_term - 1) -1 else @intCast(ii);
            if (tab.hasRowid()) {
                codeLoadPrimaryKey(v, tab, cur, reg_rowid);
                jmp1 = aux.emitInt(v, .RowSetTest, .{ reg_rowset, 0, reg_rowid }, i_set);
            } else {
                const n_pk = pkColumnCount(tab);
                const temps = p.tempScope();
                defer temps.end(p);
                const r = p.tempRange(n_pk);
                codeLoadPrimaryKey(v, tab, cur, r);
                // As with OP_RowSetTest: iSet 0 means the key cannot be
                // present yet, -1 that it need not be inserted.
                if (i_set != 0) {
                    jmp1 = aux.emitInt(v, .Found, .{ seen_cur, 0, r }, n_pk);
                }
                if (i_set >= 0) {
                    _ = aux.emit(v, .MakeRecord, .{ r, n_pk, reg_rowid });
                    _ = aux.emitInt(v, .IdxInsert, .{ seen_cur, reg_rowid, r }, n_pk);
                    if (i_set != 0) aux.changeP5(v, vi.InsertP5{ .use_seek_result = true });
                }
            }
        }

        // Invoke the main loop body as a subroutine.
        _ = aux.emit(v, .Gosub, .{ reg_return, loop_body });
        if (jmp1) |a| aux.landHere(v, a);

        // Terms of notReady tables in this OR term are tested later.
        if (sub.untested_terms) untested_terms = true;

        // If every OR term uses the same index (on the same cursor), it
        // may serve as a covering index.
        const sub_loop = sub.a[0].w_loop.?;
        std.debug.assert(!sub_loop.ws_flags.AUTO_INDEX);
        if (sub_loop.ws_flags.INDEXED and
            (ii == 0 or sub_loop.btree.index == cov) and
            (tab.hasRowid() or !sub_loop.btree.index.?.isPrimaryKey()))
        {
            std.debug.assert(sub.a[0].i_idx_cur == i_cov_cur);
            cov = sub_loop.btree.index;
        } else {
            cov = null;
        }
        if (where_mod.usesDeferredSeek(sub)) w.b_deferred_seek = true;

        where_mod.whereEnd(sub);
        aux.explainPop(p);
    }
    aux.explainPop(p);
    std.debug.assert(level.w_loop == loop);
    std.debug.assert(loop.ws_flags.MULTI_OR);
    std.debug.assert(!loop.ws_flags.IN_ABLE);
    level.covering_idx = cov;
    if (cov != null) level.i_idx_cur = i_cov_cur;
    if (and_expr) |ae| ae.left = null;
    aux.changeP1(v, ret_init, v.nOp());
    _ = aux.emit(v, .Goto, .{ 0, level.addr_brk });
    aux.place(v, loop_body);

    // The loop ends with OP_Return; its P2 is the top of the containing
    // loop: an indentation hint for the bytecode formatter
    // (tag-20220407a).
    level.end = .{ .ret = .{ .reg = reg_return, .top = aux.here(v) } };

    if (!untested_terms) disableTerm(level, term);
}

/// Port of sqlite3WhereRightJoinLoop(): the loop over the rows of the
/// right table of a RIGHT JOIN that matched no row, running the
/// interior subroutine with the tables to the left set to NULL.
pub fn rightJoinLoop(w: *WhereInfo, i_level: usize, level: *WhereLevel) Oom!void {
    const p = w.parse;
    const v = p.vdbe.?;
    const rj = level.rj.?;
    var sub_where: ?*Expr = null;
    const wc = &w.s_wc;
    const loop = level.w_loop.?;
    const tab_item = w.tab_list.at(level.i_from);
    var m_all: Bitmask = 0;

    _ = aux.explain(p, true, "RIGHT-JOIN {s}", .{tab_item.s_tab.?.name});
    for (w.a[0..i_level]) |*lk| {
        std.debug.assert(lk.w_loop.?.i_tab == lk.i_from);
        const right = w.tab_list.at(lk.i_from);
        m_all |= lk.w_loop.?.mask_self;
        if (right.fg.via_coroutine) {
            std.debug.assert(right.fg.is_subquery);
            const subq = right.u4.subq.?;
            const n: i32 = @intCast(subq.select.e_list.?.len());
            const reg_result = subq.reg_result;
            _ = aux.emit(v, .Null, .{ 0, reg_result, reg_result.at(n - 1) });
        }
        _ = aux.emit(v, .NullRow, .{lk.i_tab_cur});
        if (lk.i_idx_cur.int() != 0) _ = aux.emit(v, .NullRow, .{lk.i_idx_cur});
    }
    if (!tab_item.fg.jointype.LTORJ) {
        m_all |= loop.mask_self;
        for (wc.terms()) |*term| {
            if (term.wt_flags.intersects(.{ .VIRTUAL = true, .SLICE = true }) and term.e_operator != WO.ROWVAL) break;
            if (term.prereq_all & ~m_all != 0) continue;
            if (term.expr.flags.intersects(.{ .OuterON = true, .InnerON = true })) continue;
            sub_where = try expr_mod.exprAnd(p, sub_where, try expr_mod.exprDup(p.arena, term.expr));
        }
    }
    if (level.i_idx_cur.int() != 0) {
        // Expressions of sub_where that read the index of the right table
        // fall back to the table when the index cursor is on a NULL row,
        // so make sure it is.
        _ = aux.emit(v, .NullRow, .{level.i_idx_cur});
    }
    const from = try p.arena.create(SrcList);
    from.* = .{};
    try from.items.append(p.arena, tab_item.*);
    from.at(0).fg.jointype = .{};
    if (p.within_rj_subrtn >= 100) {
        // A historical limit; only an attack would do 100 RIGHT JOINs.
        util.errorMsg(p, "too many RIGHT JOINs", .{});
        return;
    }
    p.within_rj_subrtn += 1;
    if (where_mod.whereBegin(p, from, sub_where, null, null, null, .{ .RIGHT_JOIN = true }, .none)) |sub| {
        const tab = tab_item.s_tab.?;
        const n_pk = pkColumnCount(tab);
        const r = p.newRegs(n_pk);
        const addr_cont = where_mod.continueLabel(sub);
        codeLoadPrimaryKey(v, tab, level.i_tab_cur, r);

        // Skip rows of the right table that appeared in an output row.
        if (!rj.reg_bloom.isNone()) {
            _ = aux.emitInt(v, .Filter, .{ rj.reg_bloom, aux.here(v).plus(2), r }, n_pk);
        }
        _ = aux.emitInt(v, .Found, .{ rj.i_match, addr_cont, r }, n_pk);
        // Record the row in the iMatch index.
        {
            const temps = p.tempScope();
            defer temps.end(p);
            const record = p.temp();
            _ = aux.emit(v, .MakeRecord, .{ r, n_pk, record });
            _ = aux.emitInt(v, .IdxInsert, .{ rj.i_match, record, r }, n_pk);
        }
        if (!rj.reg_bloom.isNone()) {
            _ = aux.emitInt(v, .FilterAdd, .{ rj.reg_bloom, 0, r }, n_pk);
        }

        // Output the row with NULLs for the tables to the left.
        _ = aux.emit(v, .Gosub, .{ rj.reg_return, rj.addr_subrtn });
        where_mod.whereEnd(sub);
    }
    aux.explainPop(p);
    std.debug.assert(p.within_rj_subrtn > 0);
    p.within_rj_subrtn -= 1;
}

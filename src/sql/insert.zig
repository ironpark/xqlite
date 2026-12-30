//! INSERT statements (port of insert.c): the INSERT driver, AUTOINCREMENT,
//! the transfer optimization, and the constraint checks and record writes
//! UPDATE shares.

const std = @import("std");
const int = @import("sqlite_int.zig");
const select_mod = @import("select.zig");
const vtab = @import("vtab.zig");
const vi = @import("../vdbe/vdbe_int.zig");
const aux = @import("../vdbe/aux.zig");
const build = @import("build.zig");
const callback = @import("callback.zig");
const expr_mod = @import("expr.zig");
const ec = @import("expr_code.zig");
const resolve = @import("resolve.zig");
const walker = @import("walker.zig");
const WRC = walker.WRC;
const util = @import("util.zig");
const prepare = @import("prepare.zig");
const delete_mod = @import("delete.zig");
const trigger = @import("trigger.zig");
const fkey = @import("fkey.zig");
const main_mod = @import("main.zig");
const where_mod = @import("where/where.zig");
const ctype = @import("xqlite_base").ctype;
const coll_mod = @import("coll.zig");
const auth = @import("auth.zig");
const typing = @import("typing.zig");

const Parse = int.Parse;
const Expr = int.Expr;
const ExprList = int.ExprList;
const IdList = int.IdList;
const SrcList = int.SrcList;
const Select = int.Select;
const Table = int.Table;
const Trigger = int.Trigger;
const Index = int.Index;
const Column = int.Column;
const Upsert = int.Upsert;
const upsert_mod = @import("upsert.zig");
const dconstraint = @import("../dialect/constraint.zig");
const NameContext = int.NameContext;
const Vdbe = vi.Vdbe;
const Oom = int.Oom;
const OP = vi.OP;
const SF = int.SF;
const TK = int.TK;
const TF = int.TF;
const EP = int.EP;
const OE = int.OE;
const RC = int.RC;
const Aff = int.Aff;
const COLFLAG = int.COLFLAG;
const SRT = select_mod.SRT;
const Reg = aux.operand.Reg;
const Cursor = aux.operand.Cursor;
const Label = aux.operand.Label;
const Addr = aux.operand.Addr;
const Jump = aux.operand.Jump;

/// The operands of OP_OpenRead and OP_OpenWrite.
const open_shape: [3]aux.operand.Kind = .{ .cursor, .int, .int };

/// Port of sqlite3OpenTable(): open cursor `cur` on table `t` with
/// OP_OpenRead or OP_OpenWrite (on the PRIMARY KEY of a WITHOUT ROWID
/// table).
pub fn openTable(p: *Parse, cur: Cursor, i_db: usize, t: *Table, opcode: OP) void {
    const v = p.vdbe.?;
    build.tableLock(p, i_db, t.tnum, opcode == OP.OpenWrite, t.name);
    if (t.hasRowid()) {
        _ = aux.emitAnyInt(v, opcode, open_shape, .{ cur, t.tnum, i_db }, t.n_nv_col);
    } else {
        const pk = build.primaryKeyIndex(t).?;
        _ = aux.emitAny(v, opcode, open_shape, .{ cur, pk.tnum, i_db });
        aux.setP4KeyInfo(p, pk);
    }
}

/// Port of sqlite3IndexAffinityStr(): the affinities of the columns of
/// `idx` ('A' to 'C'), cached in the index.
pub fn indexAffinityStr(p: *Parse, idx: *Index) ?[:0]const u8 {
    if (idx.col_aff) |s| return s;
    const t = idx.table;
    // Schema memory (C: sqlite3DbMallocRaw(0, ...)).
    const s = build.tableAlloc(p, t).allocSentinel(u8, idx.n_column, 0) catch {
        build.oomFault(p);
        return null;
    };
    for (s, 0..) |*c, n| {
        const x = idx.ai_column[n];
        var aff: u8 = if (x >= 0)
            t.cols[@intCast(x)].affinity
        else if (x == int.XN_ROWID)
            Aff.integer
        else
            expr_mod.affinity(idx.col_expr.?.at(n).expr.?);
        if (aff < Aff.blob) aff = Aff.blob;
        if (aff > Aff.numeric) aff = Aff.numeric;
        c.* = aff;
    }
    idx.col_aff = s;
    return s;
}

/// The affinities of the first `n` columns of `idx`, as SQLite passes
/// sqlite3IndexAffinityStr() with a length to OP_MakeRecord.
pub fn indexAffinityPrefix(p: *Parse, idx: *Index, n: usize) ?[]const u8 {
    const a = indexAffinityStr(p, idx) orelse return null;
    return a[0..@min(n, a.len)];
}

/// Port of sqlite3TableAffinityStr(): the affinities of the stored
/// columns of `t`, without trailing BLOBs.
fn tableAffinityStr(a: std.mem.Allocator, t: *const Table) Oom![:0]u8 {
    var buf = try a.allocSentinel(u8, t.cols.len, 0);
    var j: usize = 0;
    for (t.cols) |c| {
        if (!c.col_flags.VIRTUAL) {
            buf[j] = c.affinity;
            j += 1;
        }
    }
    while (j > 0 and buf[j - 1] <= Aff.blob) j -= 1;
    buf[j] = 0;
    return buf[0..j :0];
}

/// Port of sqlite3TableAffinity(): apply the column affinities of `t` to
/// the registers from `first` (or, with none, set them as P4 of the
/// OP_MakeRecord just coded). STRICT tables get an OP_TypeCheck instead.
pub fn tableAffinity(p: *Parse, t: *Table, first: Reg) void {
    const v = p.vdbe.?;
    if (t.tab_flags.Strict) {
        if (first.isNone()) {
            // Turn the OP_MakeRecord into OP_TypeCheck and code it again.
            aux.appendP4(v, .{ .table = t });
            const prev = aux.getLastOp(v);
            prev.opcode = OP.TypeCheck;
            const p3 = prev.p3;
            prev.p3 = 0;
            _ = aux.emitRaw(v, .MakeRecord, prev.p1, prev.p2, p3);
        } else {
            _ = aux.emit(v, .TypeCheck, .{ first, t.n_nv_col });
            aux.appendP4(v, .{ .table = t });
        }
        return;
    }
    const aff = t.col_aff orelse blk: {
        // Schema memory (C: sqlite3DbMallocRaw(0, ...)).
        const s = tableAffinityStr(build.tableAlloc(p, t), t) catch return build.oomFault(p);
        t.col_aff = s;
        break :blk s;
    };
    if (aff.len == 0) return;
    if (!first.isNone()) {
        _ = aux.emitStr(v, .Affinity, .{ first, aff.len }, aff);
    } else {
        aux.changeP4Str(v, null, aff);
    }
}

/// Port of readsTable(): the program already opens `t` (or one of its
/// indexes) of database `i_db` for reading.
fn readsTable(p: *Parse, i_db: usize, t: *Table) bool {
    const v = p.vdbe.?;
    const vt: ?*int.VTable = if (t.isVirtual()) vtab.getVTable(p.db, t) else null;
    for (aux.opsBetween(v, .from(1), aux.here(v))) |*op| {
        if (op.opcode == OP.VOpen and op.p4As(.vtab) == vt) return true;
        if (op.opcode == OP.OpenRead and op.p3 == @as(i32, @intCast(i_db))) {
            const tnum: int.Pgno = @intCast(op.p2);
            if (tnum == t.tnum) return true;
            var idx = t.index;
            while (idx) |ix| : (idx = ix.next) {
                if (tnum == ix.tnum) return true;
            }
        }
    }
    return false;
}

fn exprColumnFlagUnion(w: *walker.Walker, e: *Expr) WRC {
    if (e.op == TK.COLUMN and e.i_column >= 0) {
        w.e_code |= w.u.tab.?.cols[@intCast(e.i_column)].col_flags.int();
    }
    return WRC.Continue;
}

/// Port of sqlite3ComputeGeneratedColumns(): with the ordinary columns of
/// `t` in the registers from `reg_store`, compute its generated columns.
pub fn computeGeneratedColumns(p: *Parse, reg_store: Reg, t: *Table) void {
    const v = p.vdbe.?;
    // Affinity for the ordinary columns first; '@' (none) for the stored
    // generated columns, not computed yet.
    tableAffinity(p, t, reg_store);
    if (t.tab_flags.HasStored) {
        const op = aux.getLastOp(v);
        if (op.opcode == OP.Affinity) {
            const z: []u8 = @constCast(std.mem.span(op.p4As(.z)));
            var jj: usize = 0;
            for (t.cols) |c| {
                if (jj >= z.len) break;
                if (c.col_flags.VIRTUAL) continue;
                if (c.col_flags.STORED) z[jj] = Aff.none;
                jj += 1;
            }
        } else if (op.opcode == OP.TypeCheck) {
            // Generated columns are not checked.
            op.p3 = 1;
        }
    }

    // Generated columns may use each other: mark them all unavailable,
    // then compute those whose inputs are available until done.
    for (t.cols) |*c| {
        if (c.col_flags.intersects(COLFLAG.GENERATED)) c.col_flags.NOTAVAIL = true;
    }
    var w: walker.Walker = .{ .expr_callback = exprColumnFlagUnion, .u = .{ .tab = t } };
    p.i_self_tab = -reg_store.int();
    var redo: ?*Column = null;
    while (true) {
        var progress = false;
        redo = null;
        for (t.cols, 0..) |*c, i| {
            if (!c.col_flags.NOTAVAIL) continue;
            c.col_flags.BUSY = true;
            w.e_code = 0;
            _ = walker.walkExpr(&w, build.columnExpr(t, c));
            c.col_flags.BUSY = false;
            if (COLFLAG.fromInt(w.e_code).NOTAVAIL) {
                redo = c;
                continue;
            }
            progress = true;
            ec.codeGeneratedColumn(p, t, c, reg_store.at(build.tableColumnToStorage(t, @intCast(i))));
            c.col_flags.NOTAVAIL = false;
        }
        if (redo == null or !progress) break;
    }
    if (redo) |c| util.errorMsg(p, "generated column loop on \"{s}\"", .{c.name()});
    p.i_self_tab = 0;
}

/// Port of autoIncBegin(): the register holding the largest rowid of the
/// AUTOINCREMENT table `t`, or none if `t` has no AUTOINCREMENT.
fn autoIncBegin(p: *Parse, i_db: usize, t: *Table) Reg {
    const db = p.db;
    if (!t.tab_flags.Autoincrement or db.m_db_flags.Vacuum) return .none;
    const top = build.toplevel(p);
    const seq = db.dbs.items[i_db].schema.seq_tab;
    // sqlite_sequence must be an ordinary rowid table of two columns.
    if (seq == null or !seq.?.hasRowid() or seq.?.e_tab_type == .vtab or seq.?.cols.len != 2) {
        p.n_err += 1;
        p.rc = RC.CORRUPT_SEQUENCE;
        return .none;
    }
    if (!top.uses_ainc) top.ainc = null;
    var info = top.ainc;
    while (info) |a| : (info = a.next) {
        if (a.tab == t) return a.reg_ctr;
    }
    const a = top.arena.create(int.AutoincInfo) catch {
        build.oomFault(p);
        return .none;
    };
    // Registers: the table name, the largest rowid, its rowid in
    // sqlite_sequence, and the original largest rowid.
    a.* = .{ .next = top.ainc, .tab = t, .i_db = i_db, .reg_ctr = top.newRegs(4).at(1) };
    top.ainc = a;
    top.uses_ainc = true;
    return a.reg_ctr;
}

/// Port of sqlite3AutoincrementBegin(): load the AUTOINCREMENT counters
/// from sqlite_sequence.
pub fn autoincrementBegin(p: *Parse) void {
    const db = p.db;
    const v = p.vdbe.?;
    var info = p.ainc;
    while (info) |a| : (info = a.next) {
        // The table name, the largest rowid, its rowid in sqlite_sequence
        // and the original largest rowid are the registers around reg_ctr.
        const ctr = a.reg_ctr;
        const seq_cur: Cursor = .first;
        openTable(p, seq_cur, a.i_db, db.dbs.items[a.i_db].schema.seq_tab.?, OP.OpenRead);
        _ = aux.loadString(v, ctr.at(-1), a.tab.name);
        const not_found = aux.newLabel(p);
        const next = aux.newLabel(p);
        const done = aux.newLabel(p);
        _ = aux.emit(v, .Null, .{ 0, ctr, ctr.at(2) });
        _ = aux.emit(v, .Rewind, .{ seq_cur, not_found });
        const loop = aux.emit(v, .Column, .{ seq_cur, 0, ctr });
        _ = aux.emit5(v, .Ne, .{ ctr.at(-1), next, ctr }, .{ .jump_if_null = true });
        _ = aux.emit(v, .Rowid, .{ seq_cur, ctr.at(1) });
        _ = aux.emit(v, .Column, .{ seq_cur, 1, ctr });
        _ = aux.emit(v, .AddImm, .{ctr});
        _ = aux.emit(v, .Copy, .{ ctr, ctr.at(2) });
        _ = aux.emit(v, .Goto, .{ 0, done });
        aux.place(v, next);
        _ = aux.emit(v, .Next, .{ seq_cur, loop });
        aux.place(v, not_found);
        _ = aux.emit(v, .Integer, .{ 0, ctr });
        aux.place(v, done);
        _ = aux.emit(v, .Close, .{seq_cur});
        if (p.n_tab == 0) p.n_tab = 1;
    }
}

/// Port of autoIncStep(): keep the largest rowid in `mem_id`.
fn autoIncStep(p: *Parse, mem_id: Reg, rowid: Reg) void {
    if (!mem_id.isNone()) _ = aux.emit(p.vdbe.?, .MemMax, .{ mem_id, rowid });
}

/// Port of sqlite3AutoincrementEnd(): write the AUTOINCREMENT counters
/// back to sqlite_sequence.
pub fn autoincrementEnd(p: *Parse) void {
    if (!p.uses_ainc) return;
    const db = p.db;
    const v = p.vdbe.?;
    var info = p.ainc;
    while (info) |a| : (info = a.next) {
        const ctr = a.reg_ctr;
        const seq_cur: Cursor = .first;
        const temps = p.tempScope();
        defer temps.end(p);
        const record = p.temp();
        _ = aux.emit(v, .Le, .{ ctr.at(2), aux.here(v).plus(7), ctr });
        openTable(p, seq_cur, a.i_db, db.dbs.items[a.i_db].schema.seq_tab.?, OP.OpenWrite);
        const has_rowid = aux.newLabel(p);
        _ = aux.emit(v, .NotNull, .{ ctr.at(1), has_rowid });
        _ = aux.emit(v, .NewRowid, .{ seq_cur, ctr.at(1) });
        aux.place(v, has_rowid);
        _ = aux.emit(v, .MakeRecord, .{ ctr.at(-1), 2, record });
        _ = aux.emit5(v, .Insert, .{ seq_cur, record, ctr.at(1) }, .{ .append = true });
        _ = aux.emit(v, .Close, .{seq_cur});
    }
}

/// xqlite: the parameters among the values `list` of an INSERT into `t`
/// (`column` its column list) are of the type of their column
/// (typing.assign()).
fn typeParams(p: *Parse, t: *Table, column: ?*IdList, list: *ExprList) Oom!void {
    for (list.slice(), 0..) |item, i| {
        const j = valueColumn(t, column, i) orelse continue;
        typing.assign(p, item.expr.?, try resolve.tableColumnType(p, t, j), t.cols[j].name());
    }
}

/// xqlite: typeParams() of `INSERT INTO t SELECT $1, 'x'` and of the rows
/// of a VALUES list, before the query is compiled (a parameter of no type
/// is a text in it), of the parameters and the string literals.
fn selectParams(p: *Parse, t: *Table, column: ?*IdList, s: *Select) Oom!void {
    const list = s.e_list orelse return;
    // (A star is not expanded yet: what follows is in no known place.)
    for (list.slice(), 0..) |item, i| {
        const e = item.expr orelse return;
        if (e.op == TK.ASTERISK or (e.op == TK.DOT and e.right.?.op == TK.ASTERISK)) return;
        if (e.op != TK.VARIABLE and e.op != TK.STRING) continue;
        const j = valueColumn(t, column, i) orelse continue;
        const id = try resolve.tableColumnType(p, t, j);
        if (e.op == TK.STRING) typing.assign(p, e, id, t.cols[j].name()) else try typing.bindParam(p, e, id);
    }
}

/// xqlite: the parameter that `e`, a result column of `s`, is one of the
/// queries in FROM for (a frontend wraps the query to add the columns'
/// defaults); null for another expression.
fn throughSubqueries(s_arg: *Select, e_arg: *Expr) ?*Expr {
    var s = s_arg;
    var e = e_arg;
    while (e.op == TK.COLUMN and e.i_column >= 0) {
        const item = for ((s.src orelse return null).slice()) |*x| {
            if (x.i_cursor == e.i_table) break x;
        } else return null;
        s = item.subquery() orelse return null;
        const list = s.e_list orelse return null;
        if (s.prior != null or e.i_column >= list.len()) return null;
        e = list.at(@intCast(e.i_column)).expr orelse return null;
    }
    return if (e.op == TK.VARIABLE) e else null;
}

/// xqlite: the column of `t` that value `i` of an INSERT is for, by its
/// column list `column`; null for none.
fn valueColumn(t: *Table, column: ?*IdList, i: usize) ?usize {
    if (column) |cl| {
        if (i >= cl.names.items.len) return null;
        const k = build.columnIndex(t, cl.names.items[i]);
        return if (k < 0) null else @intCast(k);
    }
    var n: usize = 0;
    for (t.cols, 0..) |*c, k| {
        if (c.col_flags.intersects(COLFLAG.NOINSERT)) continue;
        if (n == i) return k;
        n += 1;
    }
    return null;
}

/// xqlite: the values of the rows of INSERT ... VALUES `s` for a column
/// whose store is of each row (typing.Store.by_row), converted in place
/// where the rows are of different conversions.
pub fn convertRows(c: *typing.Ctx, s: *Select) typing.Error!void {
    const p = c.p;
    const to = p.xq_insert_table orelse return;
    const stores = try typing.storeFunctions(p, to.t) orelse return;
    const n = (s.e_list orelse return).len();
    for (0..n) |i| {
        const j = valueColumn(to.t, to.column, i) orelse continue;
        const st = stores[j] orelse continue;
        if (!st.by_row) continue;
        var differ = false;
        var it: ?*Select = s;
        const first = if (st.pick(p.db, s.e_list.?.at(i).expr.?)) |x| x.def else null;
        while (it) |term| : (it = term.prior) {
            const list = term.e_list orelse return;
            if (list.len() != n) return;
            const def = if (st.pick(p.db, list.at(i).expr.?)) |x| x.def else null;
            if (def != first) differ = true;
        }
        if (!differ) continue;
        it = s;
        while (it) |term| : (it = term.prior) {
            const x = term.e_list.?.at(i).expr.?;
            typing.assign(p, x, try resolve.tableColumnType(p, to.t, j), to.t.cols[j].name());
            const conv = st.pick(p.db, x) orelse continue;
            // (One no statement can call is of a column of text, which
            // every row then goes through.)
            if (callback.findFunction(p.db, conv.def.name, 1 + @as(i32, conv.n_consts), p.db.enc, false) == null) continue;
            if (try typing.readStoredLiteral(p, conv, x)) return error.Failed;
            const inner = try p.arena.create(Expr);
            inner.* = x.*;
            x.xq_type = typing.unknown;
            var args: [3]*Expr = undefined;
            args[0] = inner;
            for (conv.consts[0..conv.n_consts], args[1..][0..conv.n_consts]) |k, *a| a.* = try expr_mod.exprInt32(p.arena, k);
            try c.toCall(x, conv.def.name, args[0 .. 1 + @as(usize, conv.n_consts)]);
            // (The text is read already as it is stored.)
            x.flags.FromDDL = true;
        }
    }
}

/// The DEFAULT of column `c` of `t` in `reg`.
fn codeDefault(p: *Parse, t: *Table, c: *const int.Column, reg: Reg) void {
    var e = build.columnExprAuth(t, c, p);
    // xqlite: what the dialect's column takes from it.
    if (e) |x| e = typing.defaultValue(p, t, c, x, false) catch return build.oomFault(p);
    ec.codeFactorable(p, e, reg);
}

/// xqlite: the value in register `val`, stored into a column, through
/// `st` (typing.Store.pick()).
pub fn codeStore(p: *Parse, st: typing.Conv, val: Reg) void {
    const temps = p.tempScope();
    defer temps.end(p);
    const tmp = p.temp();
    if (st.n_consts == 0) {
        _ = aux.addFunctionCall(p, 0, val, tmp, 1, st.def, .{});
    } else {
        // The value and the constants after it.
        const n: i32 = 1 + @as(i32, st.n_consts);
        const base = p.tempRange(n);
        _ = aux.emit(p.vdbe.?, .Copy, .{ val, base });
        for (st.consts[0..st.n_consts], 0..) |c, i| _ = aux.emit(p.vdbe.?, .Integer, .{ c, base.at(1 + i) });
        _ = aux.addFunctionCall(p, 0, base, tmp, n, st.def, .{});
    }
    _ = aux.emit(p.vdbe.?, .Move, .{ tmp, val, 1 });
}

/// Port of sqlite3MultiValuesEnd(): if `val` is a VALUES clause coded
/// as a co-routine by multiValues(), finish the co-routine.
pub fn multiValuesEnd(p: *Parse, val: ?*Select) void {
    const s = val orelse return;
    if (s.src.?.len() == 0) return;
    const item = s.src.?.at(0);
    if (item.fg.is_subquery) {
        const subq = item.u4.subq.?;
        aux.endCoroutine(p.vdbe.?, subq.reg_return);
        aux.landHere(p.vdbe.?, subq.addr_fill_sub.?.plus(-1));
    }
}

/// Port of exprListIsNoAffinity(): every expression of `row` is constant
/// and has no affinity.
fn exprListIsNoAffinity(p: *Parse, row: *ExprList) bool {
    if (!expr_mod.listIsConstant(p, row, false)) return false;
    for (row.slice()) |item| if (expr_mod.affinity(item.expr.?) != 0) return false;
    return true;
}

/// Port of sqlite3MultiValues(): add a row to a multi-row VALUES clause.
/// Each row is coded at once into a co-routine, and the result reads
/// it: `SELECT * FROM (co-routine)`. The "UNION ALL" method (`left
/// UNION ALL SELECT row`) is used instead under a WITH clause, while
/// the schema is parsed, for a row that is not constant, for a first
/// row with an affinity and in a special parse. xqlite: also when only
/// checking the syntax (no code), and in a dialect with types, whose
/// INSERT types each row for its column (typeParams()).
pub fn multiValues(p: *Parse, left_arg: *Select, row_arg: ?*ExprList) Oom!*Select {
    var left = left_arg;
    const row = row_arg.?;
    // The flags first: a dialect with types never walks the rows.
    if (typing.active(p.db) or p.syntax_only or p.has_with or p.db.init.busy or p.inSpecialParse() or
        !expr_mod.listIsConstant(p, row, true) or
        (left.src.?.len() == 0 and !exprListIsNoAffinity(p, left.e_list.?)))
    {
        var f: SF = .{ .Values = true, .MultiValue = true };
        if (left.src.?.len() != 0) {
            multiValuesEnd(p, left);
            f = .{ .Values = true };
        } else if (left.prior != null) {
            f = f.only(left.sel_flags);
        }
        const s = try select_mod.selectNew(p, row, null, null, null, null, null, f, null);
        left.sel_flags.MultiValue = false;
        s.op = TK.ALL;
        s.prior = left;
        return s;
    }

    var item: *int.SrcItem = undefined;
    if (left.src.?.len() == 0) {
        // Start the co-routine and the Select that reads it.
        const v = build.getVdbe(p) orelse return left;
        const ret = try select_mod.selectNew(p, null, null, null, null, null, null, .{}, null);
        // The schema gives the text encoding.
        if (!p.db.m_db_flags.SchemaKnownOk) prepare.readSchema(p) catch {};
        try ret.src.?.items.append(p.arena, .{});
        ret.prior = left.prior;
        ret.op = left.op;
        if (ret.prior != null) ret.sel_flags.Values = true;
        left.prior = null;
        left.op = TK.SELECT;
        item = ret.src.?.at(0);
        item.fg.via_coroutine = true;
        item.i_cursor = -1;
        item.u1 = .{ .n_row = 2 };
        try build.srcItemAttachSubquery(p, item, left);
        const subq = item.u4.subq.?;
        const addr_fill = aux.here(v).plus(1);
        subq.addr_fill_sub = addr_fill;
        subq.reg_return = p.newReg();
        _ = aux.emit(v, .InitCoroutine, .{ subq.reg_return, 0, addr_fill });
        var dest = select_mod.selectDestInit(SRT.Coroutine, .{ .reg = subq.reg_return });
        // Two unused registers before the output, so that insert() can
        // use them as they are (rowid and the row of a virtual table).
        dest.n_sdst = @intCast(left.e_list.?.len());
        dest.i_sdst = p.newRegs(2 + dest.n_sdst).at(2);
        left.sel_flags.MultiValue = true;
        p.xq_values_coroutine = true;
        select_mod.select(p, left, &dest) catch {};
        subq.reg_result = dest.i_sdst;
        left = ret;
    } else {
        item = left.src.?.at(0);
        item.u1.n_row += 1;
    }

    if (p.n_err == 0) {
        const subq = item.u4.subq.?;
        if (subq.select.e_list.?.len() != row.len()) {
            select_mod.selectWrongNumTermsError(p, subq.select);
        } else {
            ec.codeExprList(p, row, subq.reg_result, .{});
            _ = aux.emit(p.vdbe.?, .Yield, .{subq.reg_return});
        }
    }
    return left;
}

/// Port of sqlite3Insert(): INSERT INTO `tab_list` [(column)] with the
/// rows of `sel` (VALUES or a SELECT), or DEFAULT VALUES if null.
pub fn insert(p: *Parse, tab_list: ?*SrcList, sel: ?*Select, column: ?*IdList, on_error: OE, upsert: ?*Upsert) void {
    if (p.syntax_only) return;
    insertImpl(p, tab_list.?, sel, column, on_error, upsert) catch build.oomFault(p);
}

fn insertImpl(p: *Parse, tab_list: *SrcList, sel_arg: ?*Select, column: ?*IdList, on_error: OE, upsert: ?*Upsert) Oom!void {
    const db = p.db;
    if (p.n_err != 0) return;
    var sel = sel_arg;
    var list: ?*ExprList = null;

    // A single-row VALUES clause is just its expressions.
    if (sel) |s| if (s.sel_flags.Values and s.prior == null) {
        list = s.e_list;
        sel = null;
    };

    const t = build.srcListLookup(p, tab_list) orelse return;
    const i_db: usize = @intCast(prepare.schemaToIndex(db, t.schema));
    if (auth.check(p, auth.Code.INSERT, t.name, null, db.dbs.items[i_db].name) != auth.OK) return;
    const without_rowid = !t.hasRowid();

    var tmask: u8 = 0;
    const trig = trigger.triggersExist(p, t, TK.INSERT, null, &tmask);
    const is_view = t.isView();
    build.viewGetColumnNames(p, t) catch return;
    if (delete_mod.isReadOnly(p, t, trig)) return;

    const v = build.getVdbe(p) orelse return;
    if (p.nested == 0) aux.countChanges(v);
    build.beginWriteOperation(p, sel != null or trig != null, i_db);

    // INSERT INTO table1 SELECT * FROM table2 may copy the records as
    // they are (the 2nd template).
    if (column == null and sel != null and trig == null and xferOptimization(p, t, sel.?, on_error, i_db)) {
        if (p.nested == 0 and p.trigger_tab == null) autoincrementEnd(p);
        return;
    }

    const autoinc = autoIncBegin(p, i_db, t);

    // The rowid and the columns of the new row.
    var row: RowRegs = .alloc(p, t);

    var map = try mapColumns(p, t, tab_list, column) orelse return;

    const source = try codeSource(p, t, i_db, trig, column, sel, list, map.in_order, &row) orelse return;
    const n_column = source.nColumn();

    // Without an IDLIST the values go to the columns in order, the
    // INTEGER PRIMARY KEY included.
    if (column == null and n_column > 0) {
        map.ipk = ipkValue(t);
        var n_hidden: i32 = 0;
        if (t.tab_flags.intersects(TF.HasGenerated.with(.{ .HasHidden = true }))) {
            for (t.cols) |c| {
                if (c.col_flags.intersects(COLFLAG.NOINSERT)) n_hidden += 1;
            }
        }
        const n_col: i32 = @intCast(t.cols.len);
        if (n_column != n_col - n_hidden) {
            util.errorMsg(p, "table {f} has {d} columns but {d} values were supplied", .{ util.srcItemName(tab_list.at(0)), n_col - n_hidden, n_column });
            return;
        }
    }
    if (column) |cl| if (n_column != cl.len()) {
        util.errorMsg(p, "{d} values for {d} columns", .{ n_column, cl.len() });
        return;
    };

    var row_count: Reg = .none;
    if (db.flags.CountRows and p.nested == 0 and p.trigger_tab == null and !p.returning) {
        row_count = p.newReg();
        _ = aux.emit(v, .Integer, .{ 0, row_count });
    }

    // Open the table and its indexes; a register range for each index
    // entry, and one for the table record.
    var cur: TableCursors = .{ .t = t, .data = .from(0), .idx = .from(0) };
    var reg_idx: []Reg = &.{};
    if (!is_view) {
        cur = openTableAndIndices(p, t, OP.OpenWrite, .{}, null, null);
        // A virtual table may have indexes (made by the module's
        // declaration) but opens none.
        var n_idx: usize = 0;
        if (!t.isVirtual()) {
            var it = t.index;
            while (it) |ix| : (it = ix.next) n_idx += 1;
        }
        reg_idx = try p.arena.alloc(Reg, n_idx + 1);
        var idx = t.index;
        for (reg_idx[0..n_idx]) |*r| {
            const ix = idx.?;
            idx = ix.next;
            r.* = p.newRegs(1 + ix.n_column);
        }
        reg_idx[n_idx] = p.newReg();
    }
    if (upsert) |up| {
        if (t.e_tab_type == .vtab) {
            util.errorMsg(p, "UPSERT not implemented for virtual table \"{s}\"", .{t.name});
            return;
        }
        if (is_view) {
            util.errorMsg(p, "cannot UPSERT a view", .{});
            return;
        }
        if (build.hasExplicitNulls(p, up.target)) return;
        tab_list.at(0).i_cursor = cur.data.int();
        var nx: ?*Upsert = up;
        while (nx) |n| : (nx = n.next) {
            n.src = tab_list;
            n.reg_data = row.data();
            n.cursors = cur;
            if (n.target != null) upsert_mod.analyzeTarget(p, tab_list, n, up) catch |err| switch (err) {
                error.ParseFailed => return,
                error.OutOfMemory => |e| return e,
            };
        }
    }

    // The top of the loop over the rows of a SELECT: `top` the
    // instruction that jumps out of the loop when there are no more,
    // `next` where the next row is read.
    const loop: ?struct { top: Addr, next: Addr } = switch (source) {
        .temp_table => |tt| .{ .top = aux.emit(v, .Rewind, .{tt.cur}), .next = aux.here(v) },
        .coroutine => |co| blk: {
            const next = aux.emit(v, .Yield, .{co.yield_reg});
            // An INTEGER PRIMARY KEY from the SELECT goes to the rowid
            // slot now, before its column slot is set to NULL.
            if (map.ipk) |ipk| _ = aux.emit(v, .Copy, .{ co.result.at(ipk), row.rowid });
            break :blk .{ .top = next, .next = next };
        },
        .default_values, .values => null,
    };

    // xqlite: the functions the values of the dialect's types go through
    // (none in SQLite's dialect).
    const stores = if (is_view) null else typing.storeFunctions(p, t) catch return build.oomFault(p);
    // The INTEGER PRIMARY KEY's, of the value the row gives it.
    const rowid_store: ?typing.Conv = blk: {
        const f = stores orelse break :blk null;
        const ipk = map.ipk orelse break :blk null;
        const st = f[@intCast(t.i_pkey)] orelse break :blk null;
        break :blk switch (source) {
            .temp_table => |tt| try st.pickColumn(p, tt.select, @intCast(ipk)),
            .coroutine => |co| try st.pickColumn(p, co.select, @intCast(ipk)),
            .values => |l| sv: {
                const x = l.at(ipk).expr.?;
                const sv = st.pick(db, x) orelse break :sv null;
                if (typing.readStoredLiteral(p, sv, x) catch return build.oomFault(p)) return;
                break :sv sv;
            },
            .default_values => null,
        };
    };

    // The ordinary columns, in storage order from row.data(). The rowid
    // and the generated columns come after.
    {
        var n_hidden: i32 = 0;
        var store_reg = row.data();
        for (t.cols, 0..) |*c, ii| {
            defer store_reg = store_reg.at(1);
            const i: i32 = @intCast(ii);
            if (i == t.i_pkey) {
                // The INTEGER PRIMARY KEY is stored as NULL (it is the
                // rowid).
                _ = aux.emit(v, .SoftNull, .{store_reg});
                continue;
            }
            var k: i32 = undefined;
            const col_flags = c.col_flags;
            if (col_flags.intersects(COLFLAG.NOINSERT)) {
                n_hidden += 1;
                if (col_flags.VIRTUAL) {
                    // Not part of the record.
                    store_reg = store_reg.at(-1);
                    continue;
                } else if (col_flags.STORED) {
                    if (tmask & int.TRIGGER_BEFORE != 0) _ = aux.emit(v, .SoftNull, .{store_reg});
                    continue;
                } else if (column == null) {
                    codeDefault(p, t, c, store_reg);
                    continue;
                }
            }
            if (column != null) {
                k = @intCast(map.pos[ii] orelse {
                    // Not in the IDLIST: the DEFAULT.
                    codeDefault(p, t, c, store_reg);
                    continue;
                });
            } else {
                k = i - n_hidden;
            }

            const s: *Select = switch (source) {
                .temp_table => |tt| blk: {
                    _ = aux.emit(v, .Column, .{ tt.cur, k, store_reg });
                    break :blk tt.select;
                },
                .coroutine => |co| blk: {
                    if (co.result != row.data()) _ = aux.emit(v, .SCopy, .{ co.result.at(k), store_reg });
                    break :blk co.select;
                },
                .values => |l| {
                    const x = l.at(@intCast(k)).expr.?;
                    const y: Reg = ec.codeTarget(p, x, store_reg);
                    if (y != store_reg) _ = aux.emitAny(v, if (x.flags.Subquery) .Copy else .SCopy, .{ .reg, .reg, .int }, .{ y, store_reg });
                    if (stores) |f| if (f[ii]) |st| if (st.pick(db, x)) |sv| {
                        if (typing.readStoredLiteral(p, sv, x) catch return build.oomFault(p)) return;
                        codeStore(p, sv, store_reg);
                    };
                    continue;
                },
                .default_values => {
                    codeDefault(p, t, c, store_reg);
                    continue;
                },
            };
            // A value from a row of the SELECT (or of a multi-row VALUES;
            // a single row is .values above).
            if (stores) |f| if (f[ii]) |st| if (try st.pickColumn(p, s, @intCast(k))) |sv| codeStore(p, sv, store_reg);
        }
    }

    const end_of_loop = aux.newLabel(p);

    // BEFORE (and INSTEAD OF) triggers, given the NEW.* row.
    if (tmask & int.TRIGGER_BEFORE != 0) {
        const n_col: i32 = @intCast(t.cols.len);
        const temps = p.tempScope();
        defer temps.end(p);
        const cols_reg = p.tempRange(n_col + 1);
        // The rowid of a NULL INTEGER PRIMARY KEY is not known before the
        // insert: it is -1 here.
        if (map.ipk) |ipk| {
            std.debug.assert(!without_rowid);
            switch (source) {
                .temp_table => |tt| _ = aux.emit(v, .Column, .{ tt.cur, ipk, cols_reg }),
                .values => |l| ec.exprCode(p, l.at(ipk).expr, cols_reg),
                // Triggers make the rows of a SELECT go through a
                // temporary table, and DEFAULT VALUES gives no rowid.
                .coroutine, .default_values => unreachable,
            }
            const addr1 = aux.emit(v, .NotNull, .{cols_reg});
            _ = aux.emit(v, .Integer, .{ -1, cols_reg });
            aux.landHere(v, addr1);
            if (rowid_store) |sv| codeStore(p, sv, cols_reg);
            _ = aux.emit(v, .MustBeInt, .{cols_reg});
            main_mod.mayAbort(p);
        } else {
            _ = aux.emit(v, .Integer, .{ -1, cols_reg });
        }
        _ = aux.emit(v, .Copy, .{ row.data(), cols_reg.at(1), t.n_nv_col - 1 });
        // Generated columns may use the rowid, so they come last.
        if (t.tab_flags.intersects(TF.HasGenerated)) computeGeneratedColumns(p, cols_reg.at(1), t);
        // A view takes the values as they are.
        if (!is_view) tableAffinity(p, t, cols_reg.at(1));
        trigger.codeRowTrigger(p, trig, TK.INSERT, null, int.TRIGGER_BEFORE, t, cols_reg.at(-n_col - 1), on_error, end_of_loop);
    }

    var append_flag = false;
    // xqlite: the rowid is the INTEGER PRIMARY KEY's DEFAULT (ipkDefault()),
    // checked as a given one.
    var ipk_default = false;
    if (!is_view) {
        const rowid = row.rowid;
        // The row xUpdate deletes: none.
        if (t.isVirtual()) _ = aux.emit(v, .Null, .{ 0, row.ins });
        if (map.ipk) |ipk_pos| {
            // The rowid given by the row.
            switch (source) {
                .temp_table => |tt| _ = aux.emit(v, .Column, .{ tt.cur, ipk_pos, rowid }),
                // Copied at the top of the loop.
                .coroutine => {},
                .values => |l| {
                    const ipk = l.at(ipk_pos).expr.?;
                    if (ipk.op == TK.NULL and !t.isVirtual()) {
                        _ = aux.emit(v, .NewRowid, .{ cur.data, rowid, autoinc });
                        append_flag = true;
                    } else {
                        ec.exprCode(p, ipk, rowid);
                    }
                },
                .default_values => unreachable,
            }
            // A NULL rowid gets a new one.
            if (!append_flag) {
                if (!t.isVirtual()) {
                    const addr1 = aux.emit(v, .NotNull, .{rowid});
                    _ = aux.emit(v, .NewRowid, .{ cur.data, rowid, autoinc });
                    aux.landHere(v, addr1);
                } else {
                    const addr1 = aux.here(v);
                    _ = aux.emit(v, .IsNull, .{ rowid, addr1.plus(2) });
                }
                if (rowid_store) |sv| codeStore(p, sv, rowid);
                _ = aux.emit(v, .MustBeInt, .{rowid});
                main_mod.mayAbort(p);
            }
        } else if (t.isVirtual() or without_rowid) {
            _ = aux.emit(v, .Null, .{ 0, rowid });
        } else if (ipkDefault(p, t)) |dflt| {
            ipk_default = true;
            // xqlite: a typed dialect's INTEGER PRIMARY KEY left out takes
            // its DEFAULT (PostgreSQL's `id int PRIMARY KEY DEFAULT 99`;
            // SQLite gives a new rowid), a new rowid where it is NULL.
            ec.exprCode(p, dflt, rowid);
            const addr1 = aux.emit(v, .NotNull, .{rowid});
            _ = aux.emit(v, .NewRowid, .{ cur.data, rowid, autoinc });
            aux.landHere(v, addr1);
            _ = aux.emit(v, .MustBeInt, .{rowid});
            main_mod.mayAbort(p);
        } else {
            _ = aux.emit(v, .NewRowid, .{ cur.data, rowid, autoinc });
            append_flag = true;
        }
        autoIncStep(p, autoinc, rowid);

        // Generated columns may use the rowid, so they come last.
        if (t.tab_flags.intersects(TF.HasGenerated)) computeGeneratedColumns(p, row.data(), t);

        if (t.isVirtual()) {
            vtab.makeWritable(p, t);
            _ = aux.emit45(v, .VUpdate, .{ 1, t.cols.len + 2, row.ins }, build.vtabP4(db, t), resolveAction(.Default, on_error).int());
            main_mod.mayAbort(p);
        } else {
            const is_replace = generateConstraintChecks(p, cur, reg_idx, row.ins, null, map.ipk != null or ipk_default, on_error, end_of_loop, upsert);
            if (db.flags.ForeignKeys) fkey.fkCheck(p, t, .none, row.ins, null, false);
            // InsertP5.use_seek_result is safe without REPLACE, or without
            // trigger programs (a REPLACE delete then resets the seek
            // result).
            const use_seek = !is_replace or !aux.hasSubProgram(v);
            completeInsertion(p, cur, row.ins, reg_idx, .{ .insert = .{ .append = append_flag, .use_seek_result = use_seek } });
        }
    }

    if (!row_count.isNone()) _ = aux.emit(v, .AddImm, .{ row_count, 1 });

    if (trig != null) {
        trigger.codeRowTrigger(p, trig, TK.INSERT, null, int.TRIGGER_AFTER, t, row.data().at(-2 - @as(i32, @intCast(t.cols.len))), on_error, end_of_loop);
    }

    // The bottom of the loop.
    aux.place(v, end_of_loop);
    switch (source) {
        .temp_table => |tt| {
            _ = aux.emit(v, .Next, .{ tt.cur, loop.?.next });
            aux.landHere(v, loop.?.top);
            _ = aux.emit(v, .Close, .{tt.cur});
        },
        .coroutine => {
            _ = aux.emit(v, .Goto, .{ 0, loop.?.next });
            aux.landHere(v, loop.?.top);
        },
        // A single row: no loop.
        .default_values, .values => {},
    }

    if (p.nested == 0 and p.trigger_tab == null) autoincrementEnd(p);
    if (!row_count.isNone()) delete_mod.codeChangeCount(v, row_count, "rows inserted");
}

/// How the values of an INSERT go to the columns of its table.
const ColumnMap = struct {
    /// With a column list, the position in it of each column of the
    /// table (null if not listed); empty without one.
    pos: []?u32,
    /// The position among the values of the INTEGER PRIMARY KEY (or the
    /// rowid), null if they give none.
    ipk: ?u32,
    /// The column list names the columns in storage order (a false
    /// negative is harmless, a false positive corrupts the database).
    in_order: bool,
};

/// Map the column list `column` of an INSERT into `t` to its columns.
/// Null after an error.
fn mapColumns(p: *Parse, t: *Table, tab_list: *SrcList, column: ?*IdList) Oom!?ColumnMap {
    var map: ColumnMap = .{
        .pos = &.{},
        .ipk = null,
        .in_order = !t.tab_flags.intersects(.{ .OOOHidden = true, .HasStored = true }),
    };
    const cl = column orelse return map;
    map.pos = try p.arena.alloc(?u32, t.cols.len);
    @memset(map.pos, null);
    for (cl.names.items, 0..) |name, ii| {
        const i: u32 = @intCast(ii);
        const j = build.columnIndex(t, name);
        if (j >= 0) {
            const ju: usize = @intCast(j);
            if (map.pos[ju] == null) map.pos[ju] = i;
            if (i != j) map.in_order = false;
            if (j == t.i_pkey) map.ipk = i;
            if (t.cols[ju].col_flags.intersects(.{ .STORED = true, .VIRTUAL = true })) {
                util.errorMsg(p, "cannot INSERT into generated column \"{s}\"", .{t.cols[ju].name()});
                return null;
            }
        } else if (resolve.isRowid(name) and t.hasRowid()) {
            map.ipk = i;
            map.in_order = false;
        } else {
            util.errorMsg(p, "table {f} has no column named {s}", .{ util.srcItemName(tab_list.at(0)), name });
            p.check_schema = true;
            return null;
        }
    }
    return map;
}

/// The position of the INTEGER PRIMARY KEY of `t` among the values of an
/// INSERT without a column list (the generated columns take none), null
/// if `t` has none.
fn ipkValue(t: *const Table) ?u32 {
    if (t.i_pkey < 0) return null;
    var pos: u32 = @intCast(t.i_pkey);
    if (t.tab_flags.intersects(TF.HasGenerated)) {
        for (t.cols[0..@intCast(t.i_pkey)]) |c| {
            if (c.col_flags.intersects(COLFLAG.GENERATED)) pos -= 1;
        }
    }
    return pos;
}

/// The registers of the new row of an INSERT: for a virtual table the
/// rowid xUpdate deletes, then the rowid and the stored columns.
const RowRegs = struct {
    /// The first register: OP_VUpdate's P3, and the new row
    /// generateConstraintChecks() and completeInsertion() take (the rowid
    /// of a table that is not virtual).
    ins: Reg,
    rowid: Reg,

    /// New registers for a row of `t`.
    fn alloc(p: *Parse, t: *const Table) RowRegs {
        const first = p.newRegs(t.cols.len + 1);
        if (!t.isVirtual()) return .{ .ins = first, .rowid = first };
        p.n_mem += 1;
        return .{ .ins = first, .rowid = first.at(1) };
    }

    /// The registers around the columns from `first_col`, as
    /// multiValues() leaves them free before a co-routine's row.
    fn around(first_col: Reg, is_virtual: bool) RowRegs {
        const rowid = first_col.at(-1);
        return .{ .ins = rowid.at(-@as(i32, @intFromBool(is_virtual))), .rowid = rowid };
    }

    /// The first column.
    fn data(r: RowRegs) Reg {
        return r.rowid.at(1);
    }
};

/// Where the rows of an INSERT come from.
const Source = union(enum) {
    default_values,
    /// The single row of a VALUES clause.
    values: *ExprList,
    /// A SELECT (or a multi-row VALUES) run as a co-routine: each
    /// OP_Yield to `yield_reg` puts the next row in the `n_column`
    /// registers from `result`.
    coroutine: struct { select: *Select, n_column: i32, yield_reg: Reg, result: Reg },
    /// The rows of a SELECT, all copied first to the ephemeral table
    /// `cur`.
    temp_table: struct { select: *Select, n_column: i32, cur: Cursor },

    /// The number of values in a row.
    fn nColumn(s: Source) i32 {
        return switch (s) {
            .default_values => 0,
            .values => |l| @intCast(l.len()),
            .coroutine => |co| co.n_column,
            .temp_table => |tt| tt.n_column,
        };
    }
};

/// The source of the rows of an INSERT into `t`: code the co-routine
/// that runs `sel` (and the copy of its rows to an ephemeral table if
/// the SELECT reads `t` or triggers run), or resolve the names of the
/// VALUES row `list`; neither is DEFAULT VALUES. With `in_order`, the
/// co-routine may put its rows right into the registers of `row`
/// (which then move onto a multi-row VALUES's own registers). Null after
/// an error.
fn codeSource(p: *Parse, t: *Table, i_db: usize, trig: ?*Trigger, column: ?*IdList, sel: ?*Select, list: ?*ExprList, in_order: bool, row: *RowRegs) Oom!?Source {
    const db = p.db;
    const v = p.vdbe.?;
    const s = sel orelse {
        const l = list orelse return .default_values;
        var nc: NameContext = .{ .parse = p };
        resolve.resolveExprListNames(&nc, l) catch return null;
        if (typing.active(db)) typeParams(p, t, column, l) catch {
            build.oomFault(p);
            return null;
        };
        return .{ .values = l };
    };

    const n_column: i32, const yield_reg: Reg, const result: Reg = if (s.src.?.len() == 1 and s.src.?.at(0).fg.via_coroutine and s.prior == null) blk: {
        // A multi-row VALUES clause already coded as a co-routine
        // (multiValues()).
        const item = s.src.?.at(0);
        const subq = item.u4.subq.?;
        const n: i32 = @intCast(subq.select.e_list.?.len());
        _ = aux.explain(p, false, "SCAN {f}", .{util.srcItemName(item)});
        if (in_order and n == t.cols.len) row.* = .around(subq.reg_result, t.isVirtual());
        break :blk .{ n, subq.reg_return, subq.reg_result };
    } else blk: {
        const yield_reg = p.newReg();
        const addr_top = aux.here(v).plus(1);
        _ = aux.emit(v, .InitCoroutine, .{ yield_reg, 0, addr_top });
        var dest = select_mod.selectDestInit(SRT.Coroutine, .{ .reg = yield_reg });
        dest.i_sdst = if (in_order) row.data() else .none;
        dest.n_sdst = @intCast(t.cols.len);
        const saved_values = p.xq_insert_values;
        const saved_table = p.xq_insert_table;
        if (s.sel_flags.Values) {
            p.xq_insert_values = s;
            p.xq_insert_table = .{ .t = t, .column = column };
        }
        if (typing.active(db)) {
            var row_of: ?*Select = if (s.prior == null or s.sel_flags.Values) s else null;
            while (row_of) |r| : (row_of = r.prior) try selectParams(p, t, column, r);
            if (p.n_err != 0) return null;
        }
        const rc = select_mod.select(p, s, &dest);
        p.xq_insert_values = saved_values;
        p.xq_insert_table = saved_table;
        rc catch return null;
        if (p.n_err != 0) return null;
        if (typing.active(db)) {
            var it: ?*Select = s;
            while (it) |term| : (it = term.prior) typeParams(p, t, column, term.e_list.?) catch {
                build.oomFault(p);
                return null;
            };
            if (s.prior == null) for (s.e_list.?.slice(), 0..) |item, i| {
                const e = throughSubqueries(s, item.expr.?) orelse continue;
                const j = valueColumn(t, column, i) orelse continue;
                try typing.bindParam(p, e, try resolve.tableColumnType(p, t, j));
            };
        }
        aux.endCoroutine(v, yield_reg);
        aux.landHere(v, addr_top.plus(-1));
        break :blk .{ @intCast(s.e_list.?.len()), yield_reg, dest.i_sdst };
    };

    // Rows go through a temporary table if the SELECT reads the table
    // written (or triggers run).
    if (trig == null and !readsTable(p, i_db, t)) {
        return .{ .coroutine = .{ .select = s, .n_column = n_column, .yield_reg = yield_reg, .result = result } };
    }
    const cur = p.newCursor();
    const temps = p.tempScope();
    defer temps.end(p);
    const record = p.temp();
    const temp_rowid = p.temp();
    _ = aux.emit(v, .OpenEphemeral, .{ cur, n_column });
    const addr_l = aux.emit(v, .Yield, .{yield_reg});
    _ = aux.emit(v, .MakeRecord, .{ result, n_column, record });
    _ = aux.emit(v, .NewRowid, .{ cur, temp_rowid });
    _ = aux.emit(v, .Insert, .{ cur, record, temp_rowid });
    _ = aux.emit(v, .Goto, .{ 0, addr_l });
    aux.landHere(v, addr_l);
    return .{ .temp_table = .{ .select = s, .n_column = n_column, .cur = cur } };
}

/// sqlite3_stricmp(), where a null string sorts first.
fn stricmpNull(a: ?[]const u8, b: ?[]const u8) i32 {
    const x = a orelse return if (b != null) -1 else 0;
    const y = b orelse return 1;
    return ctype.strICmp(x, y);
}

/// Port of xferCompatibleIndex(): index `src` can feed index `dest` in
/// the transfer optimization: same columns, sort orders, conflict
/// resolution, collations and WHERE clause.
fn xferCompatibleIndex(dest: *Index, src: *Index) bool {
    std.debug.assert(dest.table != src.table);
    if (dest.n_key_col != src.n_key_col or dest.n_column != src.n_column) return false;
    if (dest.on_error != src.on_error) return false;
    for (0..src.n_key_col) |i| {
        if (src.ai_column[i] != dest.ai_column[i]) return false;
        if (src.ai_column[i] == int.XN_EXPR) {
            if (expr_mod.compare(null, src.col_expr.?.at(i).expr, dest.col_expr.?.at(i).expr, -1) != 0) return false;
        }
        if (src.sort_order[i] != dest.sort_order[i]) return false;
        if (stricmpNull(src.coll[i], dest.coll[i]) != 0) return false;
    }
    if (expr_mod.compare(null, src.part_idx_where, dest.part_idx_where, -1) != 0) return false;
    return true;
}

/// Port of xferCheckRowid().
fn xferCheckRowid(w: *walker.Walker, e: *Expr) WRC {
    if (e.op == TK.COLUMN and e.i_column < 0) {
        w.e_code = 1;
        return WRC.Abort;
    }
    return WRC.Continue;
}

/// Port of xferCompatibleCheck(): the CHECK constraints are the same, and
/// none refers to the rowid unless `dest` has an INTEGER PRIMARY KEY.
fn xferCompatibleCheck(dest: *Table, src: *Table) bool {
    if (expr_mod.listCompare(src.check, dest.check, -1) != 0) return false;
    if (dest.i_pkey < 0) {
        var w: walker.Walker = .{ .expr_callback = xferCheckRowid };
        _ = walker.walkExprList(&w, dest.check);
        if (w.e_code != 0) return false;
    }
    return true;
}

/// Port of xferOptimization(): code INSERT INTO `dest` SELECT * FROM src
/// by copying the raw records of src and its indexes, if the two tables
/// are compatible. True if the transfer is certain to be used. When it
/// works only if `dest` is empty, the code tests that at run time and
/// falls through to the ordinary INSERT coded after it (false is
/// returned). VACUUM relies on this: its tables are always copied so.
fn xferOptimization(p: *Parse, dest: *Table, sel: *Select, on_error: OE, i_db_dest: usize) bool {
    const plan = xferCheck(p, dest, sel, on_error) orelse return false;
    return codeXfer(p, dest, plan, i_db_dest);
}

/// The transfer optimization as xferCheck() found it possible.
const XferPlan = struct {
    src: *Table,
    /// The conflict resolution of the rowid.
    on_error: OE,
    dest_has_unique_idx: bool,
    /// For each index of the destination, in order, the index of src
    /// that feeds it.
    src_idx: []*Index,
};

/// Whether INSERT INTO `dest` SELECT * FROM src can copy the records of
/// src, and how (emits nothing). Null if it cannot.
fn xferCheck(p: *Parse, dest: *Table, sel: *Select, on_error_arg: OE) ?XferPlan {
    const db = p.db;
    if (p.with != null or sel.with != null) {
        // A CTE named after the source table would not be seen.
        return null;
    }
    if (dest.isVirtual()) return null;
    const on_error = resolveAction(if (dest.i_pkey >= 0) dest.key_conf else .Default, on_error_arg);
    // Only SELECT * FROM one table, with nothing else.
    const src_list = sel.src.?;
    if (src_list.len() != 1) return null;
    if (src_list.at(0).fg.is_subquery) return null;
    if (sel.where != null or sel.order_by != null or sel.group_by != null or sel.limit != null or sel.prior != null) return null;
    if (sel.sel_flags.Distinct) return null;
    const elist = sel.e_list.?;
    if (elist.len() != 1) return null;
    if (elist.at(0).expr.?.op != TK.ASTERISK) return null;

    // The source must be a real table compatible with the destination.
    const item = src_list.at(0);
    const src = build.locateTableItem(p, 0, item) orelse return null;
    if (src.tnum == dest.tnum and src.schema == dest.schema) return null;
    if (dest.hasRowid() != src.hasRowid()) return null;
    if (!src.isOrdinary()) return null;
    if (dest.cols.len != src.cols.len) return null;
    if (dest.i_pkey != src.i_pkey) return null;
    if (dest.tab_flags.Strict) {
        if (!src.tab_flags.Strict) return null;
        for (dest.cols, src.cols) |dc, sc| {
            const dt = dc.e_ctype;
            const st = sc.e_ctype;
            if (dt == int.COLTYPE.ANY) continue;
            if (dt == st) continue;
            if (dt == int.COLTYPE.INT and st == int.COLTYPE.INTEGER) continue;
            if (dt == int.COLTYPE.INTEGER and st == int.COLTYPE.INT) continue;
            return null;
        }
    }
    for (dest.cols, src.cols, 0..) |*dc, *sc, i| {
        // Generated columns must be of the same kind with the same
        // expression. (INSERT INTO t2 SELECT * FROM t1 is then a bulk copy
        // even though the SELECT returns the generated values.)
        const dgen = dc.col_flags.int() & COLFLAG.GENERATED.int();
        if (dgen != sc.col_flags.int() & COLFLAG.GENERATED.int()) return null;
        if (dgen != 0) {
            if (expr_mod.compare(null, build.columnExpr(src, sc), build.columnExpr(dest, dc), -1) != 0) return null;
        }
        if (dc.affinity != sc.affinity) return null;
        if (stricmpNull(build.columnColl(dc), build.columnColl(sc)) != 0) return null;
        if (dc.not_null != OE.None and sc.not_null == OE.None) return null;
        // The defaults of the second and later columns must be the same.
        if (dgen == 0 and i > 0) {
            const de = build.columnExpr(dest, dc);
            const se = build.columnExpr(src, sc);
            if ((de == null) != (se == null) or
                (de != null and !std.mem.eql(u8, de.?.token(), se.?.token())))
            {
                return null;
            }
        }
    }
    var dest_has_unique_idx = false;
    var n_dest_idx: usize = 0;
    var di = dest.index;
    while (di) |dest_idx| : (di = dest_idx.next) n_dest_idx += 1;
    const src_idxs = p.arena.alloc(*Index, n_dest_idx) catch {
        build.oomFault(p);
        return null;
    };
    di = dest.index;
    for (src_idxs) |*slot| {
        const dest_idx = di.?;
        di = dest_idx.next;
        if (dest_idx.isUnique()) dest_has_unique_idx = true;
        var si = src.index;
        const src_idx = while (si) |x| : (si = x.next) {
            if (xferCompatibleIndex(dest_idx, x)) break x;
        } else return null;
        // Two indexes on one b-tree: a corrupt schema.
        if (src_idx.tnum == dest_idx.tnum and src.schema == dest.schema) return null;
        slot.* = src_idx;
    }
    if (dest.check != null and !db.m_db_flags.Vacuum and !xferCompatibleCheck(dest, src)) return null;
    // The transfer would not check foreign keys (VACUUM turns them off).
    if (db.flags.ForeignKeys and dest.u.tab.fkey != null) return null;
    if (db.flags.CountRows) return null;
    if (db.auth != null) {
        const i_db_src: usize = @intCast(prepare.schemaToIndex(db, src.schema));
        if (auth.check(p, auth.Code.SELECT, null, null, null) != auth.OK) return null;
        for (src.cols) |*sc| {
            if (auth.readCol(p, src.name, sc.name(), i_db_src) != auth.OK) return null;
        }
    }
    return .{ .src = src, .on_error = on_error, .dest_has_unique_idx = dest_has_unique_idx, .src_idx = src_idxs };
}

/// Code the transfer `plan` into `dest` (xferOptimization()), with the
/// test that `dest` is empty when the transfer needs it.
fn codeXfer(p: *Parse, dest: *Table, plan: XferPlan, i_db_dest: usize) bool {
    const db = p.db;
    const src = plan.src;
    const on_error = plan.on_error;
    const dest_has_unique_idx = plan.dest_has_unique_idx;
    // The transfer is possible, though perhaps only into an empty table.
    const i_db_src: usize = @intCast(prepare.schemaToIndex(db, src.schema));
    const v = build.getVdbe(p).?;
    build.codeVerifySchema(p, i_db_src);
    const src_cur = p.newCursor();
    const dest_cur = p.newCursor();
    const autoinc = autoIncBegin(p, i_db_dest, dest);
    const temps = p.tempScope();
    defer temps.end(p);
    const reg_data = p.temp();
    _ = aux.emit(v, .Null, .{ 0, reg_data });
    const reg_rowid = p.temp();
    openTable(p, dest_cur, i_db_dest, dest, OP.OpenWrite);
    std.debug.assert(dest.hasRowid() or dest_has_unique_idx);
    var empty_dest_test: ?Addr = null;
    var empty_src_test: ?Addr = null;
    const vacuum = db.m_db_flags.Vacuum;
    if (!vacuum and ((dest.i_pkey < 0 and dest.index != null) or dest_has_unique_idx or
        (on_error != OE.Abort and on_error != OE.Rollback)))
    {
        // The destination must be empty: (1) without an INTEGER PRIMARY
        // KEY the rowids in its index entries might have to change, (2)
        // uniqueness is not checked, (3) neither is the conflict
        // resolution. VACUUM's destination is always empty.
        const addr1 = aux.emit(v, .Rewind, .{ dest_cur, 0 });
        empty_dest_test = aux.emit(v, .Goto, .{});
        aux.landHere(v, addr1);
    }
    if (src.hasRowid()) {
        openTable(p, src_cur, i_db_src, src, OP.OpenRead);
        empty_src_test = aux.emit(v, .Rewind, .{ src_cur, 0 });
        var addr1: Addr = undefined;
        if (dest.i_pkey >= 0) {
            addr1 = aux.emit(v, .Rowid, .{ src_cur, reg_rowid });
            if (!vacuum) {
                const addr2 = aux.emit(v, .NotExists, .{ dest_cur, 0, reg_rowid });
                build.rowidConstraint(p, on_error, dest, reg_rowid);
                aux.landHere(v, addr2);
            }
            autoIncStep(p, autoinc, reg_rowid);
        } else if (dest.index == null and !db.m_db_flags.VacuumInto) {
            addr1 = aux.emit(v, .NewRowid, .{ dest_cur, reg_rowid });
        } else {
            addr1 = aux.emit(v, .Rowid, .{ src_cur, reg_rowid });
            std.debug.assert(!dest.tab_flags.Autoincrement);
        }
        if (vacuum) _ = aux.emit(v, .SeekEnd, .{dest_cur});
        const ins_flags: vi.InsertP5 = if (vacuum)
            .{ .append = true, .use_seek_result = true, .preformat = true }
        else
            .{ .nchange = true, .last_rowid = true, .append = true, .preformat = true };
        _ = aux.emit(v, .RowCell, .{ dest_cur, src_cur, reg_rowid });
        _ = aux.emit5(v, .Insert, .{ dest_cur, reg_data, reg_rowid }, ins_flags);
        if (!vacuum) aux.appendP4(v, .{ .table = dest });
        _ = aux.emit(v, .Next, .{ src_cur, addr1 });
        _ = aux.emit(v, .Close, .{ src_cur, 0 });
        _ = aux.emit(v, .Close, .{ dest_cur, 0 });
    } else {
        build.tableLock(p, i_db_dest, dest.tnum, true, dest.name);
        build.tableLock(p, i_db_src, src.tnum, false, src.name);
    }
    var di = dest.index;
    for (plan.src_idx) |src_idx| {
        const dest_idx = di.?;
        di = dest_idx.next;
        var idx_ins_flags: vi.InsertP5 = .{};
        _ = aux.emit(v, .OpenRead, .{ src_cur, src_idx.tnum, i_db_src });
        aux.setP4KeyInfo(p, src_idx);
        _ = aux.emit5(v, .OpenWrite, .{ dest_cur, dest_idx.tnum, i_db_dest }, .{ .bulk_csr = true });
        aux.setP4KeyInfo(p, dest_idx);
        const addr1 = aux.emit(v, .Rewind, .{ src_cur, 0 });
        if (vacuum) {
            // The destination is empty, and if every column collates with
            // BINARY the keys come in sorted order: append each one at
            // the end instead of seeking. (A user-defined collation may
            // have changed since the index was built.)
            const all_binary = for (src_idx.coll[0..src_idx.n_column]) |zcoll| {
                if (ctype.strICmp(coll_mod.str_binary, zcoll) != 0) break false;
            } else true;
            if (all_binary) {
                idx_ins_flags = .{ .use_seek_result = true, .preformat = true };
                _ = aux.emit(v, .SeekEnd, .{dest_cur});
                _ = aux.emit(v, .RowCell, .{ dest_cur, src_cur });
            }
        } else if (!src.hasRowid() and dest_idx.isPrimaryKey()) {
            idx_ins_flags.nchange = true;
        }
        // Without OP_RowCell, the record is read.
        if (!idx_ins_flags.preformat) {
            _ = aux.emit(v, .RowData, .{ src_cur, reg_data, 1 });
        }
        idx_ins_flags.append = true;
        _ = aux.emit5(v, .IdxInsert, .{ dest_cur, reg_data }, idx_ins_flags);
        _ = aux.emit(v, .Next, .{ src_cur, addr1.plus(1) });
        aux.landHere(v, addr1);
        _ = aux.emit(v, .Close, .{ src_cur, 0 });
        _ = aux.emit(v, .Close, .{ dest_cur, 0 });
    }
    if (empty_src_test) |addr| aux.landHere(v, addr);
    if (empty_dest_test) |addr| {
        autoincrementEnd(p);
        _ = aux.emit(v, .Halt, .{ RC.OK, 0 });
        aux.landHere(v, addr);
        _ = aux.emit(v, .Close, .{ dest_cur, 0 });
        return false;
    }
    return true;
}

/// sqlite3ExprReferencesUpdatedColumn() walker bits.
const CKCNSTRNT_COLUMN: u16 = 0x01;
const CKCNSTRNT_ROWID: u16 = 0x02;

pub const ChngCtx = struct { ai_chng: []const i32 };

fn checkConstraintExprNode(w: *walker.Walker, e: *Expr) WRC {
    if (e.op == TK.COLUMN) {
        const ctx = w.u.chng;
        if (e.i_column >= 0) {
            if (ctx.ai_chng[@intCast(e.i_column)] >= 0) w.e_code |= CKCNSTRNT_COLUMN;
        } else {
            w.e_code |= CKCNSTRNT_ROWID;
        }
    }
    return WRC.Continue;
}

/// Port of sqlite3ExprReferencesUpdatedColumn(): `e` uses a column
/// changed by an UPDATE (ai_chng[i] >= 0), or the rowid if `chng_rowid`.
pub fn exprReferencesUpdatedColumn(e: ?*Expr, ai_chng: []const i32, chng_rowid: bool) bool {
    var ctx: ChngCtx = .{ .ai_chng = ai_chng };
    var w: walker.Walker = .{ .expr_callback = checkConstraintExprNode, .u = .{ .chng = &ctx } };
    _ = walker.walkExpr(&w, e);
    if (!chng_rowid) w.e_code &= ~CKCNSTRNT_ROWID;
    return w.e_code != 0;
}

/// The row an UPDATE changes, for generateConstraintChecks().
pub const Old = struct {
    /// The register of the old rowid, followed by the old columns.
    rowid: Reg,
    /// For each column, its change (>= 0), or -1 if the UPDATE does not
    /// set it.
    changed: []const i32,
};

/// Port of sqlite3GenerateConstraintChecks(): check the NOT NULL, CHECK,
/// rowid and UNIQUE constraints of a row about to be written, with the
/// new rowid and columns in the registers from `new_data`; `old` is the
/// row an UPDATE changes (null for an INSERT). Index entries go to the
/// registers of `reg_idx` (none to skip an index), and for a rowid table
/// the record to its last element. A conflict to IGNORE jumps to
/// `ignore`. Returns whether a REPLACE may delete a row.
pub fn generateConstraintChecks(
    p: *Parse,
    cur: TableCursors,
    reg_idx: []const Reg,
    new_data: Reg,
    old: ?Old,
    pk_chng: bool,
    override_error: OE,
    ignore: Label,
    upsert: ?*Upsert,
) bool {
    const t = cur.t;
    const pk: ?*Index = if (t.hasRowid()) null else build.primaryKeyIndex(t);
    var c: Checker = .{
        .p = p,
        .v = p.vdbe.?,
        .cur = cur,
        .reg_idx = reg_idx,
        .new_data = new_data,
        .old = old,
        .pk_chng = pk_chng,
        .ignore = ignore,
        .pk = pk,
    };
    return c.run(override_error, upsert) catch {
        build.oomFault(p);
        return false;
    };
}

/// The action for a violation of a constraint whose own conflict
/// resolution is `own`: the statement's `override` if it has one, else
/// `own`, ABORT by default.
pub fn resolveAction(own: OE, override: OE) OE {
    if (override != OE.Default) return override;
    if (own == OE.Default) return OE.Abort;
    return own;
}

/// What a rowid or UNIQUE conflict does.
const Conflict = enum {
    rollback,
    abort,
    fail,
    ignore,
    replace,
    /// The DO UPDATE of an ON CONFLICT clause.
    update,

    /// The action for a constraint's own conflict resolution `oe`.
    /// OE.Default, and OE.None (the key_conf of a table without an
    /// INTEGER PRIMARY KEY), are ABORT.
    fn of(oe: OE) Conflict {
        return switch (oe) {
            OE.Rollback => .rollback,
            OE.Fail => .fail,
            OE.Ignore => .ignore,
            OE.Replace => .replace,
            OE.Update => .update,
            else => .abort,
        };
    }

    /// The action an ON CONFLICT clause gives (DO NOTHING is IGNORE).
    fn ofUpsert(u: *const Upsert) Conflict {
        return if (u.is_do_update) .update else .ignore;
    }

    fn toOE(c: Conflict) OE {
        return switch (c) {
            .rollback => OE.Rollback,
            .abort => OE.Abort,
            .fail => OE.Fail,
            .ignore => OE.Ignore,
            .replace => OE.Replace,
            .update => OE.Update,
        };
    }
};

/// The statement's conflict resolution and ON CONFLICT clauses as the
/// rowid and UNIQUE checks see them: an ON CONFLICT clause without a
/// target is the override of every constraint (DO NOTHING is INSERT OR
/// IGNORE, and its clause is then dropped).
const OnConflict = struct {
    /// The action that overrides the constraints' own; null for none
    /// (OE.Default).
    override: ?Conflict,
    upsert: ?*Upsert,

    fn of(override: OE, upsert: ?*Upsert) OnConflict {
        const stmt: ?Conflict = if (override == OE.Default) null else .of(override);
        const up = upsert orelse return .{ .override = stmt, .upsert = null };
        if (up.target != null) return .{ .override = stmt, .upsert = up };
        // One ON CONFLICT clause, without a target.
        std.debug.assert(up.next == null);
        if (!up.is_do_update) return .{ .override = .ignore, .upsert = null };
        return .{ .override = .update, .upsert = up };
    }

    /// The action for a violation of a constraint whose own conflict
    /// resolution is `own` (resolveAction()).
    fn action(on: OnConflict, own: OE) Conflict {
        return on.override orelse .of(own);
    }

    /// The statement overrides the constraints with `c`.
    fn overrides(on: OnConflict, c: Conflict) bool {
        return on.override == c;
    }
};

/// The state generateConstraintChecks() shares between its phases, run
/// in this order: NOT NULL, CHECK, the order of the UNIQUE checks, the
/// setup of the rechecks, the rowid, each UNIQUE index, and the end
/// (the deferred REPLACE of the rowid, the rechecks and the record).
const Checker = struct {
    p: *Parse,
    v: *Vdbe,
    cur: TableCursors,
    reg_idx: []const Reg,
    new_data: Reg,
    old: ?Old,
    pk_chng: bool,
    ignore: Label,
    /// The PRIMARY KEY of a WITHOUT ROWID table.
    pk: ?*Index,
    /// tableAffinity() was applied to the new row.
    affinity_done: bool = false,
    /// A REPLACE may delete a row.
    seen_replace: bool = false,

    // Deletes by REPLACE may run "replace triggers" (DELETE triggers or
    // foreign key actions). If any did, every uniqueness constraint is
    // checked again afterwards, with ABORT: trig_cnt counts them, and
    // the rechecks are chained through lbl_recheck_ok from addr_recheck.
    /// The DELETE triggers of a REPLACE (with recursive triggers).
    trig: ?*Trigger = null,
    trig_cnt: Reg = .none,
    addr_recheck: ?Label = null,
    lbl_recheck_ok: ?Label = null,
    /// A REPLACE counted in trig_cnt was coded: the rechecks may run.
    needs_recheck: bool = false,

    /// A deferred REPLACE of the rowid: its code is jumped over to
    /// ipk_bottom, and run (from ipk_top) after the UNIQUE checks.
    ipk_top: ?Addr = null,
    ipk_bottom: ?Addr = null,
    /// When the first ON CONFLICT clause is not on the rowid, the rowid
    /// check jumps (from upsert_ipk_delay) after the checks of the
    /// clauses before it, and returns (upsert_ipk_return) to the checks
    /// after.
    upsert_ipk_delay: ?Addr = null,
    upsert_ipk_return: ?Addr = null,

    fn run(c: *Checker, override_error: OE, upsert: ?*Upsert) Oom!bool {
        if (c.cur.t.tab_flags.HasNotNull) try c.notNull(override_error);
        if (c.cur.t.check) |checks| if (!c.p.db.flags.IgnoreChecks) try c.checkConstraints(checks, override_error);
        const order = try c.uniqueOrder(upsert);
        const on: OnConflict = .of(override_error, upsert);
        c.setupRecheck(on);
        if (c.pk_chng and c.pk == null) try c.rowid(on);
        for (order) |term| try c.unique(on, term);
        c.finish(order.len);
        return c.seen_replace;
    }

    fn isUpdate(c: *const Checker) bool {
        return c.old != null;
    }

    /// Apply the column affinities to the new row, once.
    fn applyAffinity(c: *Checker) void {
        if (c.affinity_done) return;
        tableAffinity(c.p, c.cur.t, c.new_data.at(1));
        c.affinity_done = true;
    }

    /// NOT NULL. A second pass handles generated columns and the columns
    /// that ON CONFLICT REPLACE gave a default.
    fn notNull(c: *Checker, override_error: OE) Oom!void {
        const p = c.p;
        const v = c.v;
        const t = c.cur.t;
        var b2nd_pass = false;
        var n_seen_replace: i32 = 0;
        var n_generated: i32 = 0;
        while (true) {
            for (t.cols, 0..) |*col, ii| {
                const i: i32 = @intCast(ii);
                if (col.not_null == OE.None) continue;
                if (i == t.i_pkey) continue;
                const is_generated = col.col_flags.intersects(COLFLAG.GENERATED);
                if (is_generated and !b2nd_pass) {
                    n_generated += 1;
                    continue;
                }
                // Unchanged columns need no check.
                if (c.old) |o| if (o.changed[ii] < 0 and !is_generated) continue;
                var on_error = resolveAction(col.not_null, override_error);
                if (on_error == OE.Replace) {
                    if (b2nd_pass or col.i_dflt == 0) on_error = OE.Abort;
                } else if (b2nd_pass and !is_generated) {
                    continue;
                }
                const col_reg = build.columnRegister(t, c.new_data, @intCast(i));
                switch (on_error) {
                    OE.Replace => {
                        const addr1 = aux.emit(v, .NotNull, .{col_reg});
                        n_seen_replace += 1;
                        ec.codeCopy(p, build.columnExprAuth(t, col, p), col_reg);
                        aux.landHere(v, addr1);
                    },
                    OE.Abort, OE.Rollback, OE.Fail => {
                        if (dconstraint.notNull(p, t, col, c.isUpdate(), c.new_data)) |z| {
                            build.haltDialectConstraint(p, OP.HaltIfNull, RC.CONSTRAINT_NOTNULL, on_error, z, col_reg);
                            continue;
                        }
                        if (on_error == OE.Abort) main_mod.mayAbort(p);
                        const msg = try std.fmt.allocPrint(p.arena, "{s}.{s}", .{ t.name, col.name() });
                        _ = aux.emitStr5(v, .HaltIfNull, .{ RC.CONSTRAINT_NOTNULL, on_error.int(), col_reg }, msg, .{ .constraint = .not_null });
                    },
                    else => {
                        _ = aux.emit(v, .IsNull, .{ col_reg, c.ignore });
                    },
                }
            }
            if (n_generated == 0 and n_seen_replace == 0) break;
            if (b2nd_pass) break;
            b2nd_pass = true;
            if (n_seen_replace > 0 and t.tab_flags.intersects(TF.HasGenerated)) computeGeneratedColumns(p, c.new_data.at(1), t);
        }
    }

    /// CHECK.
    fn checkConstraints(c: *Checker, checks: *ExprList, override_error: OE) Oom!void {
        const p = c.p;
        const v = c.v;
        p.i_self_tab = -c.new_data.at(1).int();
        var on_error = resolveAction(OE.Default, override_error);
        for (checks.slice()) |item| {
            const e = item.expr;
            if (c.old) |o| if (!exprReferencesUpdatedColumn(e, o.changed, c.pk_chng)) continue;
            c.applyAffinity();
            const all_ok = aux.newLabel(p);
            const copy = try expr_mod.exprDup(p.arena, e);
            if (!p.db.malloc_failed) ec.exprIfTrue(p, copy, all_ok, true);
            if (on_error == OE.Ignore) {
                _ = aux.emit(v, .Goto, .{ 0, c.ignore });
            } else {
                if (on_error == OE.Replace) on_error = OE.Abort;
                if (dconstraint.check(p, c.cur.t, item.e_name, c.isUpdate(), c.new_data)) |z| {
                    build.haltDialectConstraint(p, OP.Halt, RC.CONSTRAINT_CHECK, on_error, z, .none);
                } else {
                    build.haltConstraint(p, RC.CONSTRAINT_CHECK, on_error, item.e_name, .check);
                }
            }
            aux.place(v, all_ok);
        }
        p.i_self_tab = 0;
    }

    /// The order the UNIQUE constraints are checked in (IndexIterator):
    /// the indexes as listed, except that those of ON CONFLICT clauses
    /// with a target come first, in the order of the clauses.
    fn uniqueOrder(c: *Checker, upsert: ?*Upsert) Oom![]IndexListTerm {
        const t = c.cur.t;
        var n_idx: usize = 0;
        var idx_it = t.index;
        while (idx_it) |ix| : (idx_it = ix.next) n_idx += 1;
        const order = try c.p.arena.alloc(IndexListTerm, n_idx);
        {
            var i: usize = 0;
            idx_it = t.index;
            while (idx_it) |ix| : (idx_it = ix.next) {
                order[i] = .{ .idx = ix, .pos = i };
                i += 1;
            }
        }
        const up = upsert orelse return order;
        if (up.target == null or t.index == null) return order;
        const used = try c.p.arena.alloc(bool, n_idx);
        @memset(used, false);
        var i: usize = 0;
        var term: ?*Upsert = up;
        while (term) |tm| : (term = tm.next) {
            if (tm.target == null) break;
            // The clause of the INTEGER PRIMARY KEY.
            const tidx = tm.idx orelse continue;
            var jj: usize = 0;
            idx_it = t.index;
            while (idx_it != tidx) : (jj += 1) idx_it = idx_it.?.next;
            // A duplicate clause is ignored.
            if (used[jj]) continue;
            used[jj] = true;
            order[i] = .{ .idx = tidx, .pos = jj };
            i += 1;
        }
        var jj: usize = 0;
        idx_it = t.index;
        while (idx_it) |ix| : ({
            idx_it = ix.next;
            jj += 1;
        }) {
            if (used[jj]) continue;
            order[i] = .{ .idx = ix, .pos = jj };
            i += 1;
        }
        std.debug.assert(i == n_idx);
        return order;
    }

    /// Count the replace triggers if a REPLACE may delete a row that has
    /// some: (A) the rowid, (B) the indexes without REPLACE, (C) those
    /// with REPLACE (createIndex() puts them last) are then checked
    /// again at the end.
    fn setupRecheck(c: *Checker, on: OnConflict) void {
        const p = c.p;
        const db = p.db;
        const t = c.cur.t;
        if (!db.flags.intersects(.{ .RecTriggers = true, .ForeignKeys = true })) return;
        if (db.flags.RecTriggers) c.trig = trigger.triggersExist(p, t, TK.DELETE, null, null);
        var may_fire = c.trig != null or fkey.fkRequired(p, t, null, false) != 0;
        // Only if a row may be deleted by a REPLACE.
        if (may_fire and !on.overrides(.replace)) {
            if (on.override != null) {
                may_fire = false;
            } else if (!c.pk_chng or c.pk != null or t.key_conf != OE.Replace) {
                var it = t.index;
                while (it) |ix| : (it = ix.next) {
                    if (ix.on_error == OE.Replace) break;
                }
                if (it == null) may_fire = false;
            }
        }
        if (may_fire) {
            c.trig_cnt = p.newReg();
            _ = aux.emit(c.v, .Integer, .{ 0, c.trig_cnt });
            c.lbl_recheck_ok = aux.newLabel(p);
            c.addr_recheck = c.lbl_recheck_ok;
        }
    }

    /// The new rowid must not exist already.
    fn rowid(c: *Checker, on: OnConflict) Oom!void {
        const p = c.p;
        const v = c.v;
        const t = c.cur.t;
        const new_data = c.new_data;
        const rowid_ok = aux.newLabel(p);
        var action = on.action(t.key_conf);

        // The ON CONFLICT clause of the rowid.
        var upsert_clause: ?*Upsert = null;
        if (on.upsert) |up| {
            upsert_clause = upsert_mod.ofIndex(up, null);
            if (upsert_clause) |uc| action = .ofUpsert(uc);
            if (upsert_clause != up) c.upsert_ipk_delay = aux.emit(v, .Goto, .{});
        }

        // A REPLACE of the rowid waits until the other constraints, which
        // may FAIL or IGNORE, have been checked.
        if (action == .replace and !on.overrides(.replace) and t.index != null) {
            if (c.upsert_ipk_delay) |delay| {
                c.ipk_top = delay.plus(1);
                c.upsert_ipk_delay = null;
            } else {
                c.ipk_top = aux.emit(v, .Goto, .{}).plus(1);
            }
        }

        // An UPDATE need not check an unchanged rowid.
        if (c.old) |o| {
            _ = aux.emit5(v, .Eq, .{ new_data, rowid_ok, o.rowid }, .{ .null_eq = true, .jump_if_null = true });
        }

        _ = aux.emit(v, .NotExists, .{ c.cur.data, rowid_ok, new_data });
        switch (action) {
            .replace => {
                if (!c.trig_cnt.isNone()) {
                    // Delete the other row, running its triggers.
                    main_mod.multiWrite(p);
                    delete_mod.generateRowDelete(p, c.cur, c.trig, new_data, 1, false, OE.Replace, where_mod.ONEPASS.SINGLE, null);
                    _ = aux.emit(v, .AddImm, .{ c.trig_cnt, 1 });
                    c.needs_recheck = true;
                } else if (t.index != null) {
                    // The index entries of the other row go; its record is
                    // overwritten by the new one.
                    main_mod.multiWrite(p);
                    delete_mod.generateRowIndexDelete(p, c.cur, null, null);
                }
                c.seen_replace = true;
            },
            .update => {
                try upsert_mod.doUpdate(p, on.upsert.?, t, null, c.cur.data);
                _ = aux.emit(v, .Goto, .{ 0, c.ignore });
            },
            .ignore => _ = aux.emit(v, .Goto, .{ 0, c.ignore }),
            .rollback, .abort, .fail => build.rowidConstraint(p, action.toOE(), t, new_data),
        }
        aux.place(v, rowid_ok);
        if (c.ipk_top) |top| {
            c.ipk_bottom = aux.emit(v, .Goto, .{});
            aux.landHere(v, top.plus(-1));
        } else if (on.upsert != null and upsert_clause != on.upsert) {
            c.upsert_ipk_return = aux.emit(v, .Goto, .{});
        }
    }

    /// A UNIQUE index (or the PRIMARY KEY of a WITHOUT ROWID table): build
    /// the new index entry and make sure it is not there already.
    fn unique(c: *Checker, on: OnConflict, term: IndexListTerm) Oom!void {
        const p = c.p;
        const v = c.v;
        const t = c.cur.t;
        const db = p.db;
        const new_data = c.new_data;
        const pk = c.pk;
        const idx = term.idx;
        const idx_rec = c.reg_idx[term.pos];
        if (idx_rec.isNone()) return;
        // The ON CONFLICT clause of the index.
        var upsert_clause: ?*Upsert = null;
        if (on.upsert) |up| {
            upsert_clause = upsert_mod.ofIndex(up, idx);
            if (c.upsert_ipk_delay) |delay| if (upsert_clause == up) aux.landHere(v, delay);
        }
        const unique_ok = aux.newLabel(p);
        c.applyAffinity();
        const this_cur = c.cur.idx.at(term.pos);

        // A partial index whose WHERE is false gets no entry.
        if (idx.part_idx_where) |w| {
            _ = aux.emit(v, .Null, .{ 0, idx_rec });
            p.i_self_tab = -new_data.at(1).int();
            ec.exprIfFalseDup(p, w, unique_ok, true);
            p.i_self_tab = 0;
        }

        // The new index entry, to idx_rec.
        const key_reg = idx_rec.at(1);
        for (0..idx.n_column) |ii| {
            const i: i32 = @intCast(ii);
            const i_field = idx.ai_column[ii];
            if (i_field == int.XN_EXPR) {
                p.i_self_tab = -new_data.at(1).int();
                ec.codeCopy(p, idx.col_expr.?.at(ii).expr, key_reg.at(i));
                p.i_self_tab = 0;
            } else if (i_field == int.XN_ROWID or i_field == t.i_pkey) {
                _ = aux.emit(v, .IntCopy, .{ new_data, key_reg.at(i) });
            } else {
                _ = aux.emit(v, .SCopy, .{ build.columnRegister(t, new_data, i_field), key_reg.at(i) });
            }
        }
        _ = aux.emit(v, .MakeRecord, .{ key_reg, idx.n_column, idx_rec });

        // The PRIMARY KEY of an UPDATE that does not change it cannot
        // collide.
        if (c.isUpdate() and pk == idx and !c.pk_chng) {
            aux.place(v, unique_ok);
            return;
        }

        if (idx.on_error == OE.None) {
            aux.place(v, unique_ok);
            return;
        }
        var action = on.action(idx.on_error);
        if (upsert_clause) |uc| action = .ofUpsert(uc);

        // No collision check is needed for a REPLACE of the PRIMARY KEY of
        // a WITHOUT ROWID table without other indexes (the new entry
        // overwrites the old).
        if (term.pos == 0 and idx.next == null and pk == idx and action == .replace and
            (!db.flags.RecTriggers or trigger.triggersExist(p, t, TK.DELETE, null, null) == null) and
            (!db.flags.ForeignKeys or (t.u.tab.fkey == null and fkey.fkReferences(t) == null)))
        {
            aux.place(v, unique_ok);
            return;
        }

        // Is the new entry unique?
        var addr_conflict_ck = aux.emitInt(v, .NoConflict, .{ this_cur, unique_ok, key_reg }, idx.n_key_col);

        // On a collision, the key of the other row (the rowid, or the
        // PRIMARY KEY of a WITHOUT ROWID table) goes to reg_other_key.
        const n_pk_field: i32 = if (pk) |k| k.n_key_col else 1;
        const temps = p.tempScope();
        defer temps.end(p);
        const reg_other_key: Reg = if (idx == pk) key_reg else p.tempRange(n_pk_field);
        if (c.isUpdate() or action == .replace) {
            if (t.hasRowid()) {
                _ = aux.emit(v, .IdxRowid, .{ this_cur, reg_other_key });
                // No conflict with the row being updated.
                if (c.old) |o| {
                    _ = aux.emit5(v, .Eq, .{ reg_other_key, unique_ok, o.rowid }, .{ .null_eq = true, .jump_if_null = true });
                }
            } else {
                const k = pk.?;
                if (idx != k) {
                    for (0..k.n_key_col) |ii| {
                        const x = build.tableColumnToIndex(idx, k.ai_column[ii]);
                        _ = aux.emit(v, .Column, .{ this_cur, x, reg_other_key.at(ii) });
                    }
                }
                if (c.old) |o| {
                    // A conflict only if the PRIMARY KEY found differs from
                    // the old one.
                    var addr_jump: Jump = .of(aux.here(v).plus(k.n_key_col));
                    var op: OP = OP.Ne;
                    const cmp_reg = if (idx.isPrimaryKey()) key_reg else reg_other_key;
                    for (0..k.n_key_col) |ii| {
                        const coll = coll_mod.locateCollSeq(p, k.coll[ii]);
                        if (ii == k.n_key_col - 1) {
                            addr_jump = .of(unique_ok);
                            op = OP.Eq;
                        }
                        const old = build.columnRegister(t, o.rowid, k.ai_column[ii]);
                        _ = aux.emitAny4(v, op, .{ .reg, .jump, .reg }, .{ old, addr_jump, cmp_reg.at(ii) }, if (coll) |cl| .{ .collseq = cl } else .notused);
                        aux.changeP5(v, vi.CmpP5{ .null_eq = true, .jump_if_null = true });
                    }
                }
            }
        }

        const n_conflict_end = aux.here(v);
        switch (action) {
            .rollback, .abort, .fail => build.uniqueConstraint(p, action.toOE(), idx, key_reg, .insert),
            .update => {
                try upsert_mod.doUpdate(p, on.upsert.?, t, idx, this_cur);
                _ = aux.emit(v, .Goto, .{ 0, c.ignore });
            },
            .ignore => _ = aux.emit(v, .Goto, .{ 0, c.ignore }),
            .replace => {
                // Delete the other row.
                if (!c.trig_cnt.isNone()) {
                    main_mod.multiWrite(p);
                    c.needs_recheck = true;
                }
                const lock = c.trig != null and c.isUpdate();
                if (lock) _ = aux.emit(v, .CursorLock, .{c.cur.data});
                delete_mod.generateRowDelete(p, c.cur, c.trig, reg_other_key, @intCast(n_pk_field), false, OE.Replace, if (idx == pk) where_mod.ONEPASS.SINGLE else where_mod.ONEPASS.OFF, this_cur);
                if (lock) _ = aux.emit(v, .CursorUnlock, .{c.cur.data});
                c.seen_replace = true;
            },
        }
        if (!c.trig_cnt.isNone()) {
            _ = aux.emit(v, .AddImm, .{ c.trig_cnt, 1 });
            const addr_bypass = aux.emit(v, .Goto, .{});

            // The recheck, run after all the constraint checks if a
            // replace trigger fired: the conflict check above again,
            // jumping on to the next recheck when it passes.
            aux.place(v, c.lbl_recheck_ok.?);
            const recheck_ok = aux.newLabel(p);
            c.lbl_recheck_ok = recheck_ok;
            if (idx.part_idx_where != null) _ = aux.emit(v, .IsNull, .{ key_reg.at(-1), recheck_ok });
            while (addr_conflict_ck.int() < n_conflict_end.int()) : (addr_conflict_ck = addr_conflict_ck.plus(1)) {
                const x = aux.getOp(v, addr_conflict_ck).*;
                if (x.opcode != OP.IdxRowid or c.isUpdate()) {
                    // A copy of an instruction of any opcode: its operands
                    // are numbers here.
                    const p2 = if (x.opcode.props().jump) recheck_ok.int() else x.p2;
                    const copy = aux.emitRaw(v, x.opcode, x.p1, p2, x.p3);
                    aux.changeP4(v, copy, x.getP4());
                    aux.getOp(v, copy).p5 = x.p5;
                }
            }
            build.uniqueConstraint(p, OE.Abort, idx, key_reg, .insert);
            aux.landHere(v, addr_bypass);
        }
        aux.place(v, unique_ok);
        if (upsert_clause) |uc| if (c.upsert_ipk_return) |ret| if (upsert_mod.nextIsIpk(uc)) {
            _ = aux.emit(v, .Goto, .{ 0, c.upsert_ipk_delay.?.plus(1) });
            aux.landHere(v, ret);
            c.upsert_ipk_return = null;
        };
    }

    /// The deferred REPLACE of the rowid, the rechecks after replace
    /// triggers ran, and the table record (to the register after those
    /// of the `n_idx` indexes).
    fn finish(c: *Checker, n_idx: usize) void {
        const v = c.v;
        const t = c.cur.t;
        const new_data = c.new_data;
        if (c.ipk_top) |top| {
            _ = aux.emit(v, .Goto, .{ 0, top });
            aux.landHere(v, c.ipk_bottom.?);
        }

        if (c.needs_recheck) {
            _ = aux.emit(v, .IfNot, .{ c.trig_cnt, c.lbl_recheck_ok.? });
            if (c.pk == null) {
                if (c.old) |o| {
                    _ = aux.emit5(v, .Eq, .{ new_data, c.addr_recheck.?, o.rowid }, .{ .null_eq = true, .jump_if_null = true });
                }
                _ = aux.emit(v, .NotExists, .{ c.cur.data, c.addr_recheck.?, new_data });
                build.rowidConstraint(c.p, OE.Abort, t, new_data);
            } else {
                _ = aux.emit(v, .Goto, .{ 0, c.addr_recheck.? });
            }
        }
        if (!c.trig_cnt.isNone()) aux.place(v, c.lbl_recheck_ok.?);

        if (t.hasRowid()) {
            _ = aux.emit(v, .MakeRecord, .{ new_data.at(1), t.n_nv_col, c.reg_idx[n_idx] });
            if (!c.affinity_done) tableAffinity(c.p, t, .none);
        }
    }
};

/// IndexListTerm: an index, and its position in Table.index.
const IndexListTerm = struct { idx: *Index, pos: usize };

/// How completeInsertion() writes a row.
pub const RowWrite = union(enum) {
    /// A new row: `append` if it has a new rowid (it goes at the end),
    /// `use_seek_result` if the cursors are still where the constraint
    /// checks left them.
    insert: struct { append: bool, use_seek_result: bool },
    /// A changed row, `save_position` keeping the cursor of a WITHOUT
    /// ROWID table on it (several rows in one pass).
    update: struct { save_position: bool },
};

/// Port of sqlite3CompleteInsertion(): write the index entries and the
/// record made by generateConstraintChecks().
pub fn completeInsertion(p: *Parse, cur: TableCursors, new_data: Reg, reg_idx: []const Reg, how: RowWrite) void {
    const t = cur.t;
    const is_update = how == .update;
    const save_position, const append_bias, const use_seek_result = switch (how) {
        .insert => |i| .{ false, i.append, i.use_seek_result },
        .update => |u| .{ u.save_position, false, false },
    };
    const v = p.vdbe.?;
    var i: usize = 0;
    var idx_opt = t.index;
    while (idx_opt) |idx| : ({
        idx_opt = idx.next;
        i += 1;
    }) {
        if (reg_idx[i].isNone()) continue;
        const rec = reg_idx[i];
        // A NULL record: no entry (partial indexes, and UPDATE of an index
        // on expressions).
        if (idx.part_idx_where != null or (is_update and idx.has_expr)) {
            _ = aux.emit(v, .IsNull, .{ rec, aux.here(v).plus(2) });
        }
        var pik_flags: vi.InsertP5 = .{ .use_seek_result = use_seek_result };
        if (idx.isPrimaryKey() and !t.hasRowid()) {
            pik_flags.nchange = true;
            pik_flags.save_position = save_position;
        }
        _ = aux.emit45(v, .IdxInsert, .{ cur.idx.at(i), rec, rec.at(1) }, .{ .int32 = if (idx.uniq_not_null) idx.n_key_col else idx.n_column }, pik_flags);
    }
    if (!t.hasRowid()) return;
    var pik_flags: vi.InsertP5 = .{ .append = append_bias, .use_seek_result = use_seek_result };
    if (p.nested == 0) {
        pik_flags.nchange = true;
        if (is_update) {
            pik_flags.is_update = true;
            pik_flags.save_position = save_position;
        } else {
            pik_flags.last_rowid = true;
        }
    }
    _ = aux.emit5(v, .Insert, .{ cur.data, reg_idx[i], new_data }, pik_flags);
    if (p.nested == 0) aux.appendP4(v, .{ .table = t });
}

/// The cursors of a table and of its indexes (TableCursors.at(),
/// openTableAndIndices()).
pub const TableCursors = struct {
    t: *Table,
    /// The table's cursor (that of the PRIMARY KEY of a WITHOUT ROWID
    /// table).
    data: Cursor,
    /// The cursor of the first index; the i-th of Table.index has
    /// idx.at(i).
    idx: Cursor,

    /// The cursors of `t` from `base`: the table's, then one for each
    /// index in order. A WITHOUT ROWID table's data is in the cursor of
    /// its PRIMARY KEY.
    pub fn at(t: *Table, base: Cursor) TableCursors {
        var cur: TableCursors = .{ .t = t, .data = base, .idx = base.at(1) };
        if (t.hasRowid()) return cur;
        var i: i32 = 0;
        var idx_opt = t.index;
        while (idx_opt) |idx| : ({
            idx_opt = idx.next;
            i += 1;
        }) {
            if (idx.isPrimaryKey()) cur.data = cur.idx.at(i);
        }
        return cur;
    }
};

/// The cursors openTableAndIndices() gives a virtual table, which opens
/// none: as in C, a number that is no cursor's, so that nothing matches
/// or reuses them by accident.
pub const vtab_no_cursor: Cursor = .from(-999);

/// Port of sqlite3OpenTableAndIndices(): open cursors on `t` and its
/// indexes from `base_arg` (or the next free cursor if null), those
/// with `to_open` set if given (TableCursors.at()).
pub fn openTableAndIndices(p: *Parse, t: *Table, op: OP, p5_arg: vi.OpenP5, base_arg: ?Cursor, to_open: ?[]const bool) TableCursors {
    var p5 = p5_arg;
    if (t.e_tab_type == .vtab) return .{ .t = t, .data = vtab_no_cursor, .idx = vtab_no_cursor };
    const i_db: usize = @intCast(prepare.schemaToIndex(p.db, t.schema));
    const v = p.vdbe.?;
    const cur: TableCursors = .at(t, base_arg orelse p.nextCursor());
    if (t.hasRowid() and (to_open == null or to_open.?[0])) {
        openTable(p, cur.data, i_db, t, op);
    } else build.tableLock(p, i_db, t.tnum, op == OP.OpenWrite, t.name);
    var i: usize = 0;
    var idx_opt = t.index;
    while (idx_opt) |idx| : ({
        idx_opt = idx.next;
        i += 1;
    }) {
        const this_cur = cur.idx.at(i);
        // As in C, the caller's flags are dropped from the PRIMARY KEY
        // of a WITHOUT ROWID table on.
        if (this_cur == cur.data) p5 = .{};
        if (to_open == null or to_open.?[i + 1]) {
            _ = aux.emitAny(v, op, open_shape, .{ this_cur, idx.tnum, i_db });
            aux.setP4KeyInfo(p, idx);
            aux.changeP5(v, p5);
        }
    }
    const end = cur.idx.at(i);
    if (end.int() > p.n_tab) p.n_tab = end.int();
    return cur;
}

/// xqlite: the DEFAULT of the INTEGER PRIMARY KEY of `t` when a statement
/// of a typed dialect (typing.active()) leaves the column out; null for
/// SQLite's dialect, whose bytecode gives a new rowid.
fn ipkDefault(p: *Parse, t: *Table) ?*Expr {
    if (!typing.active(p.db) or t.i_pkey < 0) return null;
    return build.columnExprAuth(t, &t.cols[@intCast(t.i_pkey)], p);
}

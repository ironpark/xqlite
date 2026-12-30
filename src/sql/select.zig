//! SELECT statements (port of select.c): building Select objects while
//! parsing, expanding and resolving them, and generating their code.

const std = @import("std");
const int = @import("sqlite_int.zig");
const util = @import("util.zig");
const auth = @import("auth.zig");
const expr_mod = @import("expr.zig");
const ctype = @import("xqlite_base").ctype;

const Allocator = std.mem.Allocator;
const Parse = int.Parse;
const ExprListItem = int.ExprListItem;
const Expr = int.Expr;
const ExprList = int.ExprList;
const SrcList = int.SrcList;
const Select = int.Select;
const With = int.With;
const Token = int.Token;
const Oom = int.Oom;
const JT = int.JT;
const TK = int.TK;

/// Port of sqlite3SelectNew(). A missing result list means "*"; a
/// missing FROM clause is an empty one.
pub fn selectNew(
    p: *Parse,
    e_list_arg: ?*ExprList,
    src_arg: ?*SrcList,
    where: ?*Expr,
    group_by: ?*ExprList,
    having: ?*Expr,
    order_by: ?*ExprList,
    sel_flags: SF,
    limit: ?*Expr,
) Oom!*Select {
    const s = try p.arena.create(Select);
    const e_list = e_list_arg orelse
        try expr_mod.listAppend(p, null, try expr_mod.expr(p.arena, TK.ASTERISK, null));
    const src = src_arg orelse blk: {
        const l = try p.arena.create(SrcList);
        l.* = .{};
        break :blk l;
    };
    p.n_select += 1;
    s.* = .{
        .e_list = e_list,
        .op = TK.SELECT,
        .sel_flags = sel_flags,
        .sel_id = @intCast(p.n_select),
        .src = src,
        .where = where,
        .group_by = group_by,
        .having = having,
        .order_by = order_by,
        .limit = limit,
    };
    return s;
}

/// Port of findRightmost().
pub fn findRightmost(s_arg: *Select) *Select {
    var s = s_arg;
    while (s.next) |n| s = n;
    return s;
}

/// Port of sqlite3JoinType(): the JT_* mask for the one to three words
/// before JOIN ("LEFT OUTER" etc.). Nonsense combinations that SQLite has
/// always accepted are accepted; the rest are errors.
pub fn joinType(p: *Parse, a: Token, b: ?Token, c: ?Token) JT {
    const keywords = [_]struct { []const u8, JT }{
        .{ "natural", .{ .NATURAL = true } },
        .{ "left", .{ .LEFT = true, .OUTER = true } },
        .{ "outer", .{ .OUTER = true } },
        .{ "right", .{ .RIGHT = true, .OUTER = true } },
        .{ "full", .{ .LEFT = true, .RIGHT = true, .OUTER = true } },
        .{ "inner", .{ .INNER = true } },
        .{ "cross", .{ .INNER = true, .CROSS = true } },
    };
    var jointype: JT = .{};
    const all = [3]?Token{ a, b, c };
    for (all) |maybe| {
        const t = maybe orelse break;
        const word = t.slice();
        for (keywords) |k| {
            if (ctype.eqlNoCase(word, k[0])) {
                jointype.set(k[1]);
                break;
            }
        } else {
            jointype.ERROR = true;
            break;
        }
    }
    if (jointype.contains(.{ .INNER = true, .OUTER = true }) or jointype.ERROR or
        jointype.only(.{ .OUTER = true, .LEFT = true, .RIGHT = true }) == JT{ .OUTER = true })
    {
        const sp1 = if (b == null) "" else " ";
        const sp2 = if (c == null) "" else " ";
        util.errorMsgAt(p, a.z, "unknown join type: {s}{s}{s}{s}{s}", .{
            a.slice(),
            sp1,
            if (b) |t| t.slice() else "",
            sp2,
            if (c) |t| t.slice() else "",
        });
        return .{ .INNER = true };
    }
    return jointype;
}

/// Port of sqlite3SelectOpName(): the operator of a compound, for error
/// messages.
pub fn selectOpName(op: u8) []const u8 {
    return switch (op) {
        TK.ALL => "UNION ALL",
        TK.INTERSECT => "INTERSECT",
        TK.EXCEPT => "EXCEPT",
        else => "UNION",
    };
}

/// Port of sqlite3WithPush(): make `w` the innermost WITH clause in scope.
pub fn withPush(p: *Parse, w_arg: ?*With) ?*With {
    const w = w_arg orelse return null;
    if (p.n_err == 0) {
        std.debug.assert(p.with != w);
        w.outer = p.with;
        p.with = w;
    }
    return w;
}

// ============================================================== codegen

/// Where the results of a SELECT go (SRT_*), numbered as in C. The order
/// matters: IgnorableDistinct() and IgnorableOrderby() compare the
/// numbers, as the destinations that ignore DISTINCT and ORDER BY come
/// first.
pub const SRT = enum(u8) {
    Exists = 1,
    Discard = 2,
    DistFifo = 3,
    DistQueue = 4,
    Queue = 5,
    Fifo = 6,
    Output = 7,
    Mem = 8,
    Set = 9,
    EphemTab = 10,
    Coroutine = 11,
    Table = 12,
    Upfrom = 13,

    /// The number of the destination, as C compares it.
    pub inline fn int(d: SRT) u8 {
        return @backingInt(d);
    }
};

/// SelectDest.
pub const SelectDest = struct {
    e_dest: SRT,
    /// What the rows are written to (C: iSDParm).
    parm: Parm = .none,
    /// SRT.Set: the Bloom filter the keys are added to, if any (C:
    /// iSDParm2).
    reg_bloom: Reg = .none,
    /// SRT.Upfrom: the number of primary key columns of the table, or
    /// -1 for a rowid table (C: iSDParm2).
    n_pk: i32 = 0,
    /// The result registers, if they are given or already allocated.
    i_sdst: Reg = .none,
    n_sdst: i32 = 0,
    aff_sdst: ?[]const u8 = null,
    order_by: ?*ExprList = null,

    /// The table, the queue or the set of the destinations that write to
    /// a cursor; the flag register of SRT.Exists, the result register of
    /// SRT.Mem, the return register of SRT.Coroutine's co-routine.
    pub const Parm = union(enum) {
        none,
        reg: Reg,
        cursor: Cursor,
    };
};

/// Port of sqlite3SelectDestInit().
pub fn selectDestInit(e_dest: SRT, parm: SelectDest.Parm) SelectDest {
    return .{ .e_dest = e_dest, .parm = parm };
}

/// Port of sqlite3KeyInfoAlloc(): a KeyInfo for `n` key columns and `x`
/// more, allocated with the program. Null if out of memory.
pub fn keyInfoAlloc(p: *Parse, n: usize, x: usize) ?*vi.KeyInfo {
    const v = build.getVdbe(p) orelse return null;
    const a = v.alloc();
    const k = a.create(vi.KeyInfo) catch return oomNull(p);
    k.* = .{
        .n_key_field = @intCast(n),
        .n_all_field = @intCast(n + x),
        .db = p.db,
        .enc = p.db.enc,
        .sort_flags = a.alloc(u8, n + x) catch return oomNull(p),
        .coll = a.alloc(?*const int.CollSeq, n + x) catch return oomNull(p),
    };
    @memset(k.sort_flags, 0);
    @memset(k.coll, null);
    return k;
}

fn oomNull(p: *Parse) ?*vi.KeyInfo {
    build.oomFault(p);
    return null;
}

/// Port of sqlite3SelectWrongNumTermsError().
pub fn selectWrongNumTermsError(p: *Parse, s: *Select) void {
    if (s.sel_flags.Values) {
        util.errorMsg(p, "all VALUES must have the same number of terms", .{});
    } else {
        util.errorMsg(p, "SELECTs to the left and right of {s} do not have the same number of result columns", .{selectOpName(s.op)});
    }
}

const vi = @import("../vdbe/vdbe_int.zig");
const aux = @import("../vdbe/aux.zig");
const build = @import("build.zig");
const ec = @import("expr_code.zig");
const resolve = @import("resolve.zig");
const where_mod = @import("where/where.zig");
const walker = @import("walker.zig");
const window = @import("window.zig");
const coll_mod = @import("coll.zig");
const prepare = @import("prepare.zig");
const typing = @import("typing.zig");
const callback = @import("callback.zig");
const serial = @import("../vdbe/serial.zig");

const Sqlite3 = int.Sqlite3;
const Table = int.Table;
const Column = int.Column;
const Index = int.Index;
const SrcItem = int.SrcItem;
const IdList = int.IdList;
const NameContext = int.NameContext;
const AggInfo = int.AggInfo;
const KeyInfo = vi.KeyInfo;
const CollSeq = int.CollSeq;
const Vdbe = vi.Vdbe;
const Reg = aux.operand.Reg;
const Cursor = aux.operand.Cursor;
const Label = aux.operand.Label;
const Addr = aux.operand.Addr;
const Jump = aux.operand.Jump;
const Walker = walker.Walker;
const WRC = walker.WRC;
const OP = vi.OP;
const EP = int.EP;
const SF = int.SF;
const NC = int.NC;
const TF = int.TF;
const COLFLAG = int.COLFLAG;
const Aff = int.Aff;
const WHERE = int.WHERE;

const oom = build.oomFault;

/// Port of sqlite3SrcItemColumnUsed(): mark result column `i_col` of a
/// parenthesized FROM group as used.
pub fn srcItemColumnUsed(item: *SrcItem, i_col: i32) void {
    if (item.fg.is_nested_from) {
        item.u4.subq.?.select.e_list.?.at(@intCast(i_col)).fg.used = true;
    }
}

/// IsHiddenColumn().
fn isHiddenColumn(c: *const Column) bool {
    return c.col_flags.HIDDEN;
}

/// Port of tableAndColumnIndex(): the first table of src[start..end]
/// with a column named `col` (and the column), or null.
fn tableAndColumnIndex(src: *SrcList, start: usize, end: usize, col: []const u8, ignore_hidden: bool) ?struct { tab: usize, col: i32 } {
    var i = start;
    while (i <= end) : (i += 1) {
        const t = src.at(i).s_tab.?;
        const i_col = build.columnIndex(t, col);
        if (i_col >= 0 and (!ignore_hidden or !isHiddenColumn(&t.cols[@intCast(i_col)]))) {
            srcItemColumnUsed(src.at(i), i_col);
            return .{ .tab = i, .col = i_col };
        }
    }
    return null;
}

/// Port of sqlite3SetJoinExpr(): tag every node of an ON/USING term with
/// `join_flag` and the right table of its join.
pub fn setJoinExpr(e_arg: ?*Expr, i_table: i32, join_flag: EP) void {
    var e = e_arg;
    while (e) |x| {
        x.flags.set(join_flag);
        x.w = .{ .join = i_table };
        if (x.useXList()) if (x.x.list) |l| {
            for (l.slice()) |item| setJoinExpr(item.expr, i_table, join_flag);
        };
        setJoinExpr(x.left, i_table, join_flag);
        e = x.right;
    }
}

/// Port of unsetJoinExpr(): turn the ON terms of table `i_table` (all, if
/// negative) into ordinary terms.
pub fn unsetJoinExpr(e_arg: ?*Expr, i_table: i32, nullable: bool) void {
    var e = e_arg;
    while (e) |x| {
        if (i_table < 0 or (x.flags.OuterON and x.w.join == i_table)) {
            x.flags.clear(.{ .OuterON = true, .InnerON = true });
            if (i_table >= 0) x.flags.InnerON = true;
        }
        if (x.op == TK.COLUMN and x.i_table == i_table and !nullable) x.flags.CanBeNull = false;
        if (x.op == TK.FUNCTION) if (x.x.list) |l| {
            for (l.slice()) |item| unsetJoinExpr(item.expr, i_table, nullable);
        };
        unsetJoinExpr(x.left, i_table, nullable);
        e = x.right;
    }
}

/// Port of sqlite3ProcessJoin(): turn NATURAL joins into USING joins, and
/// move ON and USING constraints into the WHERE clause, tagged with
/// EP_OuterON or EP_InnerON. On error (C: the number of errors) the
/// error is in `p`.
fn processJoin(p: *Parse, s: *Select) (Oom || int.ParseError)!void {
    const src = s.src.?;
    var seen_tfunc = false;
    if (src.len() < 2) return;
    for (0..src.len() - 1) |i| {
        const left = src.at(i);
        const right = src.at(i + 1);
        const right_tab = right.s_tab orelse continue;
        if (left.s_tab == null) continue;
        const join_type: EP = if (right.fg.jointype.OUTER) .{ .OuterON = true } else .{ .InnerON = true };

        // NATURAL becomes USING the columns both sides have.
        if (right.fg.jointype.NATURAL) {
            if (right.fg.is_using or right.u3.on != null) {
                util.errorMsg(p, "a NATURAL join may not have an ON or USING clause", .{});
                return error.ParseFailed;
            }
            var using: ?*IdList = null;
            for (right_tab.cols) |*c| {
                if (isHiddenColumn(c)) continue;
                const name = c.name();
                if (tableAndColumnIndex(src, 0, i, name, true) != null) {
                    const l = using orelse blk: {
                        const n = try p.arena.create(IdList);
                        n.* = .{};
                        break :blk n;
                    };
                    try l.names.append(p.arena, try p.arena.dupeSentinel(u8, name, 0));
                    using = l;
                }
            }
            if (using) |l| {
                right.fg.is_using = true;
                right.fg.is_synth_using = true;
                right.u3 = .{ .using = l };
            }
            if (p.n_err != 0) return error.ParseFailed;
        }

        if (right.fg.is_using) {
            // "A JOIN B USING(x,y)" adds "A.x=B.x AND A.y=B.y".
            const list = right.u3.using.?;
            for (list.names.items) |name| {
                const i_right_col = build.columnIndex(right_tab, name);
                const found = if (i_right_col >= 0) tableAndColumnIndex(src, 0, i, name, right.fg.is_synth_using) else null;
                if (found == null) {
                    util.errorMsg(p, "cannot join using column {s} - column not present in both tables", .{name});
                    return error.ParseFailed;
                }
                var i_left = found.?.tab;
                var e1 = try resolve.createColumnExpr(p, src, i_left, found.?.col);
                srcItemColumnUsed(src.at(i_left), found.?.col);
                if (src.at(0).fg.jointype.LTORJ and p.n_err == 0) {
                    // With RIGHT or FULL JOINs, several tables on the left
                    // may have the column: use coalesce() of them.
                    var func_args: ?*ExprList = null;
                    e1.flags.CanBeNull = true;
                    while (i_left + 1 <= i) {
                        const more = tableAndColumnIndex(src, i_left + 1, i, name, right.fg.is_synth_using) orelse break;
                        i_left = more.tab;
                        const it = src.at(i_left);
                        if (!it.fg.is_using or build.idListIndex(it.u3.using.?, name) == null) {
                            util.errorMsg(p, "ambiguous reference to {s} in USING()", .{name});
                            break;
                        }
                        func_args = try expr_mod.listAppend(p, func_args, e1);
                        e1 = try resolve.createColumnExpr(p, src, i_left, more.col);
                        srcItemColumnUsed(src.at(i_left), more.col);
                    }
                    if (func_args) |fa| {
                        const args = try expr_mod.listAppend(p, fa, e1);
                        e1 = try expr_mod.exprFunction(p, args, Token.init("coalesce"), .{});
                        e1.aff_expr = Aff.@"defer";
                    }
                } else if (src.at(i + 1).fg.jointype.LEFT and p.n_err == 0) {
                    e1.flags.CanBeNull = true;
                }
                const e2 = try resolve.createColumnExpr(p, src, i + 1, i_right_col);
                srcItemColumnUsed(right, i_right_col);
                const eq = try expr_mod.pExpr(p, TK.EQ, e1, e2);
                eq.flags.set(join_type);
                eq.w = .{ .join = e2.i_table };
                s.where = try expr_mod.exprAnd(p, s.where, eq);
            }
        } else if (right.u3.on) |on| {
            // The ON clause joins the WHERE clause.
            setJoinExpr(on, right.i_cursor, join_type);
            s.where = try expr_mod.exprAnd(p, s.where, on);
            right.u3 = .{ .on = null };
            right.fg.is_on = true;
            s.sel_flags.OnToWhere = true;
        }

        if (!seen_tfunc) seen_tfunc = left.fg.is_tab_func and left.u1.func_arg != null;
        // Table-valued function arguments must not refer to tables on
        // their right.
        if ((right.fg.is_tab_func and join_type == EP{ .OuterON = true } and right.u1.func_arg != null) or
            (seen_tfunc and join_type == EP{ .OuterON = true }))
        {
            s.sel_flags.OnToWhere = true;
        }
    }
    return;
}

/// Port of DistinctCtx: how DISTINCT is processed.
const DistinctCtx = struct {
    mode: enum {
        /// No DISTINCT.
        none,
        /// SELECT DISTINCT.
        distinct,
        /// SELECT DISTINCT with the same ORDER BY, coded as a GROUP BY.
        as_group_by,
    } = .none,
    /// A WHERE_DISTINCT_* value.
    e_tnct_type: int.WHERE_DISTINCT = .NOOP,
    /// The ephemeral table of seen rows (SELECT DISTINCT only).
    table: ?Seen = null,

    const Seen = struct {
        cursor: Cursor,
        /// The OP_OpenEphemeral.
        open: Addr,
    };
};

/// Port of SortCtx: the ORDER BY (or GROUP BY) being coded.
const SortCtx = struct {
    order_by: ?*ExprList = null,
    /// ORDER BY terms satisfied by an index.
    n_ob_sat: i32 = 0,
    /// The sorter, opened if there is an ORDER BY.
    sorter: ?Sorter = null,
    /// Return address of the block-output subroutine, if there is one.
    reg_return: Reg = .none,
    /// The block-output subroutine, if there is one.
    label_bk_out: ?Label = null,
    /// Jump here when done (LIMIT reached); set by pushOntoSorter().
    label_done: ?Label = null,
    /// Jump here when the sorter is full, if not to the next instruction.
    label_ob_lopt: ?Label = null,
    /// The sorter is an OP_SorterOpen, not an OP_OpenEphemeral: rows
    /// need no OP_Sequence column (there is no LIMIT).
    use_sorter: bool = false,
    /// The result row, if it is loaded only when pushed onto the sorter.
    deferred_row_load: ?RowLoadInfo = null,
    /// The code pushing a row onto the sorter (scan status).
    addr_push: Addr = .from(0),
    addr_push_end: Addr = .from(0),

    const Sorter = struct {
        cursor: Cursor,
        /// The OP_SorterOpen or OP_OpenEphemeral.
        open: Addr,
    };
};

/// Port of RowLoadInfo: what is needed to load a result row into the
/// sorter later.
const RowLoadInfo = struct {
    result: Reg,
    opts: ec.ExprListOpts,
};

/// Port of innerLoopLoadRow().
fn innerLoopLoadRow(p: *Parse, s: *Select, info: RowLoadInfo) void {
    ec.codeExprList(p, s.e_list.?, info.result, info.opts);
}

/// Port of makeSorterRecord(): the OP_MakeRecord of a sorter entry;
/// returns its register.
fn makeSorterRecord(p: *Parse, sort: *SortCtx, s: *Select, base: Reg, n_base: i32) Reg {
    const n_ob_sat = sort.n_ob_sat;
    const v = p.vdbe.?;
    const out = p.newReg();
    if (sort.deferred_row_load) |d| innerLoopLoadRow(p, s, d);
    _ = aux.emit(v, .MakeRecord, .{ base.at(n_ob_sat), n_base - n_ob_sat, out });
    return out;
}

/// Port of pushOntoSorter(): add registers data..+n_data to the sorter,
/// with the sort key in front. `orig_data` is where the result row was
/// first computed (none if it is not all there).
fn pushOntoSorter(p: *Parse, sort: *SortCtx, s: *Select, data: Reg, orig_data: Reg, n_data: i32, n_prefix_reg: i32) void {
    const v = p.vdbe.?;
    const b_seq: i32 = @intFromBool(!sort.use_sorter);
    const sorter = sort.sorter.?;
    const n_expr: i32 = @intCast(sort.order_by.?.len());
    const n_base = n_expr + b_seq + n_data;
    var record: Reg = .none;
    const n_ob_sat = sort.n_ob_sat;
    // The OP_IdxLE that skips a row past the LIMIT.
    var skip: ?Addr = null;

    sort.addr_push = aux.here(v);
    var base: Reg = undefined;
    if (n_prefix_reg != 0) {
        base = data.at(-n_prefix_reg);
    } else {
        base = p.newRegs(n_base);
    }
    // The LIMIT+OFFSET counter, if there is a LIMIT.
    const limit: Reg = if (!s.i_offset.isNone()) s.i_offset.at(1) else s.i_limit;
    const done = aux.newLabel(p);
    sort.label_done = done;
    ec.codeExprList(p, sort.order_by.?, base, .{
        .deep_copy = true,
        .order_by_col = if (orig_data.isNone()) .ignore else .{ .copy_from = orig_data },
    });
    if (b_seq != 0) _ = aux.emit(v, .Sequence, .{ sorter.cursor, base.at(n_expr) });
    if (n_prefix_reg == 0 and n_data > 0) ec.codeMove(p, data, base.at(n_expr + b_seq), n_data);
    if (n_ob_sat > 0) {
        record = makeSorterRecord(p, sort, s, base, n_base);
        const prev_key = p.newRegs(sort.n_ob_sat);
        const n_key = n_expr - sort.n_ob_sat + b_seq;
        const addr_first = if (b_seq != 0)
            aux.emit(v, .IfNot, .{base.at(n_expr)})
        else
            aux.emit(v, .SequenceTest, .{sorter.cursor});
        _ = aux.emit(v, .Compare, .{ prev_key, base, sort.n_ob_sat });
        if (p.db.malloc_failed) return;
        const op = aux.getOp(v, sorter.open);
        op.p2 = n_key + n_data;
        const ki = op.p4As(.keyinfo);
        @memset(ki.sort_flags[0..ki.n_key_field], 0);
        aux.changeP4(v, null, .{ .keyinfo = ki });
        if (keyInfoFromExprList(p, sort.order_by.?, @intCast(n_ob_sat), ki.n_all_field - ki.n_key_field - 1)) |k| {
            aux.getOp(v, sorter.open).setP4(.{ .keyinfo = k });
        }
        const addr_jmp = aux.here(v);
        // P1 and P3 of OP_Jump are addresses too.
        _ = aux.emit(v, .Jump, .{ addr_jmp.plus(1), 0, addr_jmp.plus(1) });
        const bk_out = aux.newLabel(p);
        sort.label_bk_out = bk_out;
        sort.reg_return = p.newReg();
        _ = aux.emit(v, .Gosub, .{ sort.reg_return, bk_out });
        _ = aux.emit(v, .ResetSorter, .{sorter.cursor});
        if (!limit.isNone()) _ = aux.emit(v, .IfNot, .{ limit, done });
        aux.landHere(v, addr_first);
        ec.codeMove(p, base, prev_key, sort.n_ob_sat);
        aux.landHere(v, addr_jmp);
    }
    if (!limit.isNone()) {
        // Keep at most LIMIT+OFFSET entries: replace the largest by a
        // smaller one, or skip the row.
        const csr = sorter.cursor;
        _ = aux.emit(v, .IfNotZero, .{ limit, aux.here(v).plus(4) });
        _ = aux.emit(v, .Last, .{ csr, 0 });
        skip = aux.emitInt(v, .IdxLE, .{ csr, 0, base.at(n_ob_sat) }, n_expr - n_ob_sat);
        _ = aux.emit(v, .Delete, .{csr});
    }
    if (record.isNone()) record = makeSorterRecord(p, sort, s, base, n_base);
    // OP_SorterInsert does not use P3; it gets what OP_IdxInsert needs.
    const op: OP = if (sort.use_sorter) OP.SorterInsert else OP.IdxInsert;
    _ = aux.emitAnyInt(v, op, .{ .cursor, .reg, .reg }, .{ sorter.cursor, record, base.at(n_ob_sat) }, n_base - n_ob_sat);
    if (skip) |a| {
        if (sort.label_ob_lopt) |l| aux.setJump(v, a, l) else aux.landHere(v, a);
    }
    sort.addr_push_end = aux.here(v).plus(-1);
}

/// Port of codeOffset(): skip the row (go to `skip`, a Label, an Addr or
/// a Jump) while the OFFSET counter is positive.
fn codeOffset(v: *Vdbe, offset: Reg, skip: anytype) void {
    if (!offset.isNone()) _ = aux.emit(v, .IfPos, .{ offset, skip, 1 });
}

/// Port of codeDistinct(): code the DISTINCT test of the row in
/// registers from `elem`, jumping to `repeat` (a Label, an Addr or a
/// Jump) for a duplicate.
/// Returns what the test uses: the table `tab`, the previous-row
/// registers (WHERE_DISTINCT_ORDERED) or nothing (WHERE_DISTINCT_UNIQUE).
fn codeDistinct(p: *Parse, e_tnct_type: int.WHERE_DISTINCT, tab: Cursor, repeat: anytype, e_list: *ExprList, elem: Reg) int.Distinct {
    const n_result_col: i32 = @intCast(e_list.len());
    const v = p.vdbe.?;
    switch (e_tnct_type) {
        int.WHERE_DISTINCT.ORDERED => {
            // Compare with the previous row.
            const prev = p.newRegs(n_result_col);
            // Past the comparisons: the row differs.
            const differs = aux.here(v).plus(n_result_col);
            for (e_list.slice(), 0..) |item, ii| {
                const i: i32 = @intCast(ii);
                const coll = expr_mod.collSeq(p, item.expr);
                if (i < n_result_col - 1) {
                    _ = aux.emit(v, .Ne, .{ elem.at(i), differs, prev.at(i) });
                } else {
                    _ = aux.emit(v, .Eq, .{ elem.at(i), repeat, prev.at(i) });
                }
                if (coll) |c| aux.changeP4(v, null, .{ .collseq = c });
                aux.changeP5(v, vi.CmpP5{ .null_eq = true });
            }
            _ = aux.emit(v, .Copy, .{ elem, prev, n_result_col - 1 });
            return .{ .prev = prev };
        },
        int.WHERE_DISTINCT.UNIQUE => return .unique,
        else => {
            const temps = p.tempScope();
            defer temps.end(p);
            const record = p.temp();
            _ = aux.emitInt(v, .Found, .{ tab, repeat, elem }, n_result_col);
            _ = aux.emit(v, .MakeRecord, .{ elem, n_result_col, record });
            _ = aux.emit45(v, .IdxInsert, .{ tab, record, elem }, .{ .int32 = n_result_col }, .{ .use_seek_result = true });
            return .{ .table = tab };
        },
    }
}

/// Port of fixDistinctOpenEph(): the ephemeral table of a DISTINCT that
/// turned out not to need one becomes a no-op (or the OP_Null that
/// clears the previous-row registers). `d` is what codeDistinct()
/// returned, `open_eph` the OP_OpenEphemeral.
fn fixDistinctOpenEph(p: *Parse, d: int.Distinct, open_eph: Addr) void {
    if (p.n_err != 0 or d == .none or d == .table) return;
    const v = p.vdbe.?;
    _ = aux.changeToNoop(v, open_eph);
    if (aux.getOp(v, open_eph.plus(1)).opcode == OP.Explain) _ = aux.changeToNoop(v, open_eph.plus(1));
    if (d == .prev) {
        // OP_Null with MEM_Cleared: the first comparison always fails.
        const op = aux.getOp(v, open_eph);
        op.opcode = OP.Null;
        op.p1 = 1;
        op.p2 = d.prev.int();
    }
}

/// Append the `n` registers from `row`, as a record, to the queue of a
/// recursive CTE on cursor `queue` (SRT_Fifo; not in C, see queue.zig).
/// If `distinct` (SRT_DistFifo), the record also goes into the index of
/// the rows ever queued, the cursor after the queue; if `skip_seen`, a
/// record found there already is not queued again.
fn pushOntoQueue(p: *Parse, v: *Vdbe, queue: Cursor, distinct: bool, skip_seen: bool, row: Reg, n: i32) void {
    const temps = p.tempScope();
    defer temps.end(p);
    const record = p.temp();
    _ = aux.emit(v, .MakeRecord, .{ row, n, record });
    var skip: ?Addr = null;
    if (distinct) {
        if (skip_seen) skip = aux.emitInt(v, .Found, .{ queue.at(1), 0, record }, 0);
        _ = aux.emitInt(v, .IdxInsert, .{ queue.at(1), record, row }, n);
    }
    _ = aux.emit(v, .QueuePush, .{ queue, record });
    if (skip) |a| aux.landHere(v, a);
}

/// How storeRow() stores a row.
const StoreOpts = struct {
    /// Where the inner loop ends, if the row comes straight from it
    /// rather than from the sorter. Such a row may be one queued before:
    /// SRT.DistFifo and SRT.DistQueue skip a row found in the index of
    /// the rows ever queued (and SRT.DistQueue inserts it there with the
    /// result of that seek). For SRT.Upfrom, a NULL first column means no
    /// row (an aggregate matching nothing), and storeRow() jumps here.
    from_loop: ?Jump = null,
    /// SRT.Set: a register the caller lends for the record, which
    /// storeRow() makes with OP_MakeRecord; none for a temporary register.
    record: Reg = .none,
};

/// Store the `n` registers from `row` in `dest`, a destination that
/// writes to a cursor (or SRT.Exists, which sets its flag).
fn storeRow(p: *Parse, dest: *const SelectDest, row: Reg, n: i32, opts: StoreOpts) void {
    const v = p.vdbe.?;
    const temps = p.tempScope();
    defer temps.end(p);
    switch (dest.e_dest) {
        SRT.Fifo, SRT.DistFifo => {
            // The queue of a recursive CTE.
            pushOntoQueue(p, v, dest.parm.cursor, dest.e_dest == SRT.DistFifo, opts.from_loop != null, row, n);
        },
        SRT.Table, SRT.EphemTab => {
            // The row as data with a new rowid.
            const tab = dest.parm.cursor;
            const record = p.temp();
            const rowid = p.temp();
            _ = aux.emit(v, .MakeRecord, .{ row, n, record });
            _ = aux.emit(v, .NewRowid, .{ tab, rowid });
            _ = aux.emit5(v, .Insert, .{ tab, record, rowid }, .{ .append = true });
        },
        SRT.Set => {
            // The keys of the set of "expr IN (SELECT ...)".
            const record = if (opts.record.isNone()) p.temp() else opts.record;
            _ = aux.emitStr(v, .MakeRecord, .{ row, n, record }, dest.aff_sdst.?);
            _ = aux.emitInt(v, .IdxInsert, .{ dest.parm.cursor, record, row }, n);
            if (!dest.reg_bloom.isNone()) {
                _ = aux.emitInt(v, .FilterAdd, .{ dest.reg_bloom, 0, row }, n);
                _ = aux.explain(p, false, "CREATE BLOOM FILTER", .{});
            }
        },
        SRT.Upfrom => {
            // The new values of an UPDATE FROM, keyed by the rowid (the
            // first column) or by the primary key.
            const n_pk = dest.n_pk;
            const tab = dest.parm.cursor;
            const record = p.newReg();
            if (opts.from_loop) |to| {
                // An aggregate matching no rows still makes one; skip it.
                _ = aux.emit(v, .IsNull, .{ row, to });
            }
            _ = aux.emit(v, .MakeRecord, .{ row.at(@intFromBool(n_pk < 0)), n - @intFromBool(n_pk < 0), record });
            if (n_pk < 0) {
                _ = aux.emit(v, .Insert, .{ tab, record, row });
            } else {
                _ = aux.emitInt(v, .IdxInsert, .{ tab, record, row }, n_pk);
            }
        },
        SRT.DistQueue, SRT.Queue => {
            // A priority queue ordered by dest.order_by, made unique by an
            // OP_Sequence column; the record is the last column.
            const order_by = dest.order_by.?;
            const n_key: i32 = @intCast(order_by.len());
            const queue = dest.parm.cursor;
            const distinct = dest.e_dest == SRT.DistQueue;
            const record = p.temp();
            const key = p.tempRange(n_key + 2);
            const data = key.at(n_key + 1);
            var skip: ?Addr = null;
            if (distinct and opts.from_loop != null) {
                // The cursor after `queue` holds every row ever queued.
                skip = aux.emitInt(v, .Found, .{ queue.at(1), 0, row }, n);
            }
            _ = aux.emit(v, .MakeRecord, .{ row, n, data });
            if (distinct) _ = aux.emit5(v, .IdxInsert, .{ queue.at(1), data }, .{ .use_seek_result = opts.from_loop != null });
            for (order_by.slice(), 0..) |item, i| {
                _ = aux.emit(v, .SCopy, .{ row.at(@as(i32, item.u.x.order_by_col) - 1), key.at(i) });
            }
            _ = aux.emit(v, .Sequence, .{ queue, key.at(n_key) });
            _ = aux.emit(v, .MakeRecord, .{ key, n_key + 2, record });
            _ = aux.emitInt(v, .IdxInsert, .{ queue, record, key }, n_key + 2);
            if (skip) |a| aux.landHere(v, a);
        },
        SRT.Exists => _ = aux.emit(v, .Integer, .{ 1, dest.parm.reg }),
        SRT.Mem, SRT.Coroutine, SRT.Output, SRT.Discard => unreachable,
    }
}

/// Port of selectInnerLoop(): the inside of the loop of a SELECT: compute
/// the row (or read it from `src_tab` if there is one), apply DISTINCT,
/// OFFSET and LIMIT, and send it to `dest` (or the sorter). `continue_to`
/// is where the next row starts, `break_to` where the loop ends; each is
/// a Label, an Addr or a Jump.
inline fn selectInnerLoop(p: *Parse, s: *Select, src_tab: ?Cursor, sort: ?*SortCtx, distinct: ?*DistinctCtx, dest: *SelectDest, continue_to: anytype, break_to: anytype) void {
    innerLoop(p, s, src_tab, sort, distinct, dest, Jump.of(continue_to), Jump.of(break_to));
}

/// selectInnerLoop() on Jumps: the one body.
fn innerLoop(p: *Parse, s: *Select, src_tab: ?Cursor, sort_arg: ?*SortCtx, distinct: ?*DistinctCtx, dest: *SelectDest, continue_to: Jump, break_to: Jump) void {
    const v = p.vdbe.?;
    const e_dest = dest.e_dest;
    var n_prefix_reg: i32 = 0;
    var sort = sort_arg;
    const has_distinct: int.WHERE_DISTINCT = if (distinct) |d| d.e_tnct_type else int.WHERE_DISTINCT.NOOP;
    if (sort) |so| if (so.order_by == null) {
        sort = null;
    };
    if (sort == null and has_distinct == .NOOP) codeOffset(v, s.i_offset, continue_to);

    var n_result_col: i32 = @intCast(s.e_list.?.len());
    if (dest.i_sdst.isNone()) {
        if (sort) |so| {
            n_prefix_reg = @intCast(so.order_by.?.len());
            if (!so.use_sorter) n_prefix_reg += 1;
            p.n_mem += n_prefix_reg;
        }
        dest.i_sdst = p.newRegs(n_result_col);
    } else if (dest.i_sdst.int() + n_result_col > p.n_mem) {
        // Too many result columns for the destination; the error is
        // reported later.
        p.n_mem += n_result_col;
    }
    dest.n_sdst = n_result_col;
    const result = dest.i_sdst;
    // Where the whole row is, for the sorter to refer to; none if columns
    // are left out or not loaded yet.
    var orig = result;
    if (src_tab) |tab| {
        for (0..@intCast(n_result_col)) |i| {
            _ = aux.emit(v, .Column, .{ tab, i, result.at(i) });
        }
    } else if (e_dest != SRT.Exists) {
        var opts: ec.ExprListOpts = .{ .deep_copy = e_dest == SRT.Mem or e_dest == SRT.Output or e_dest == SRT.Coroutine };
        if (sort != null and has_distinct == .NOOP and e_dest != SRT.EphemTab and e_dest != SRT.Table) {
            // Result columns that are also ORDER BY terms are not stored
            // twice in the sorter record.
            const so = sort.?;
            opts.order_by_col = .omit;
            var i: usize = @intCast(so.n_ob_sat);
            while (i < so.order_by.?.len()) : (i += 1) {
                const j = so.order_by.?.at(i).u.x.order_by_col;
                if (j > 0) s.e_list.?.at(j - 1).u.x.order_by_col = @intCast(i + 1 - @as(usize, @intCast(so.n_ob_sat)));
            }
            for (s.e_list.?.slice()) |item| {
                if (item.u.x.order_by_col > 0) {
                    n_result_col -= 1;
                    orig = .none;
                }
            }
        }
        const row_load: RowLoadInfo = .{ .result = result, .opts = opts };
        if (!s.i_limit.isNone() and opts.order_by_col == .omit and n_prefix_reg > 0) {
            sort.?.deferred_row_load = row_load;
            orig = .none;
        } else {
            innerLoopLoadRow(p, s, row_load);
        }
    }

    // Skip a row seen before.
    if (has_distinct != .NOOP) {
        const d = distinct.?;
        const table = d.table.?;
        const test_uses = codeDistinct(p, d.e_tnct_type, table.cursor, continue_to, s.e_list.?, result);
        fixDistinctOpenEph(p, test_uses, table.open);
        if (sort == null) codeOffset(v, s.i_offset, continue_to);
    }

    // With an ORDER BY, the destinations that keep the rows get them from
    // the sorter in generateSortTail().
    const to_sorter = sort != null and switch (e_dest) {
        SRT.Table, SRT.EphemTab, SRT.Upfrom, SRT.Set, SRT.Mem, SRT.Coroutine, SRT.Output => true,
        else => false,
    };
    if (to_sorter) {
        const so = sort.?;
        if (e_dest == SRT.Table or e_dest == SRT.EphemTab) {
            // The sorter holds the row as one record.
            const temps = p.tempScope();
            defer temps.end(p);
            const record = p.tempRange(n_prefix_reg + 1);
            _ = aux.emit(v, .MakeRecord, .{ result, n_result_col, record.at(n_prefix_reg) });
            pushOntoSorter(p, so, s, record.at(n_prefix_reg), orig, 1, n_prefix_reg);
        } else {
            pushOntoSorter(p, so, s, result, orig, n_result_col, n_prefix_reg);
            switch (e_dest) {
                // The ORDER BY of a set matters if there is a LIMIT; the
                // keys come from the sorter, and get no Bloom filter.
                SRT.Set => dest.reg_bloom = .none,
                // A scalar subquery: the value is read from the sorter
                // into the result registers.
                SRT.Mem => dest.parm = .{ .reg = result },
                else => {},
            }
        }
    } else switch (e_dest) {
        SRT.Mem => {
            // A scalar subquery; the row is in place unless DISTINCT and
            // OFFSET moved it.
            const mem = dest.parm.reg;
            if (result != mem) _ = aux.emit(v, .Copy, .{ result, mem, n_result_col - 1 });
        },
        SRT.Coroutine => _ = aux.emit(v, .Yield, .{dest.parm.reg}),
        SRT.Output => _ = aux.emit(v, .ResultRow, .{ result, n_result_col }),
        SRT.Discard => {
            // A SELECT in a trigger, run for its side effects.
        },
        else => {
            // The queue of a recursive CTE has no sorter. SRT.Exists: the
            // LIMIT ends the loop.
            std.debug.assert(sort == null or (e_dest != SRT.Fifo and e_dest != SRT.DistFifo));
            storeRow(p, dest, result, n_result_col, .{ .from_loop = break_to });
        },
    }

    // Stop at the LIMIT, unless the sorter already applies it.
    if (sort == null and !s.i_limit.isNone()) _ = aux.emit(v, .DecrJumpZero, .{ s.i_limit, break_to });
}

/// Port of sqlite3KeyInfoFromExprList(): a KeyInfo with the collation and
/// order of each term of `list` from `start`, plus `n_extra` columns.
pub fn keyInfoFromExprList(p: *Parse, list: *ExprList, start: usize, n_extra: usize) ?*KeyInfo {
    const n_expr = list.len();
    const info = keyInfoAlloc(p, n_expr - start, n_extra + 1) orelse return null;
    for (list.slice()[start..], 0..) |item, i| {
        info.coll[i] = expr_mod.nnCollSeq(p, item.expr);
        info.sort_flags[i] = item.fg.sort_flags;
    }
    return info;
}

/// Port of generateSortTail(): after the loop, read the sorted rows back
/// and send them to `dest`.
fn generateSortTail(p: *Parse, s: *Select, sort: *SortCtx, n_column_arg: i32, dest: *SelectDest) void {
    const v = p.vdbe.?;
    var n_column = n_column_arg;
    const done = sort.label_done.?;
    const next = aux.newLabel(p);
    var once: ?Addr = null;
    const order_by = sort.order_by.?;
    const e_dest = dest.e_dest;
    const out_ex = s.e_list.?.slice();
    const n_key: i32 = @as(i32, @intCast(order_by.len())) - sort.n_ob_sat;

    const addr_explain = if (sort.n_ob_sat == 0 or n_key == 1)
        aux.explain(p, false, "USE TEMP B-TREE FOR {s}ORDER BY", .{if (sort.n_ob_sat != 0) "LAST TERM OF " else ""})
    else
        aux.explain(p, false, "USE TEMP B-TREE FOR LAST {d} TERMS OF ORDER BY", .{n_key});
    aux.scanStatusRange(v, addr_explain, .{ .span = .{ .start = sort.addr_push, .end = sort.addr_push_end } });
    aux.scanStatusCounters(v, addr_explain, addr_explain, sort.addr_push);
    if (sort.label_bk_out) |bk_out| {
        _ = aux.emit(v, .Gosub, .{ sort.reg_return, bk_out });
        _ = aux.emit(v, .Goto, .{ 0, done });
        aux.place(v, bk_out);
    }

    const tab = sort.sorter.?.cursor;
    const temps = p.tempScope();
    defer temps.end(p);
    // A temporary register for the rowid or the record, if one is needed.
    var rowid: Reg = .none;
    var reg_row: Reg = undefined;
    if (e_dest == SRT.Output or e_dest == SRT.Coroutine or e_dest == SRT.Mem) {
        if (e_dest == SRT.Mem and !s.i_offset.isNone()) _ = aux.emit(v, .Null, .{ 0, dest.i_sdst });
        reg_row = dest.i_sdst;
    } else {
        rowid = p.temp();
        if (e_dest == SRT.EphemTab or e_dest == SRT.Table) {
            reg_row = p.temp();
            n_column = 0;
        } else {
            reg_row = p.tempRange(n_column);
        }
    }
    // The cursor the sorted row is read from, and the top of the loop.
    var sort_tab: Cursor = undefined;
    var addr: Addr = undefined;
    var b_seq: i32 = undefined;
    if (sort.use_sorter) {
        const sort_out = p.newReg();
        sort_tab = p.newCursor();
        if (sort.label_bk_out != null) once = aux.emit(v, .Once, .{});
        _ = aux.emit(v, .OpenPseudo, .{ sort_tab, sort_out, n_key + 1 + n_column });
        if (once) |a| aux.landHere(v, a);
        addr = aux.emit(v, .SorterSort, .{ tab, done }).plus(1);
        _ = aux.emit(v, .SorterData, .{ tab, sort_out, sort_tab });
        b_seq = 0;
    } else {
        addr = aux.emit(v, .Sort, .{ tab, done }).plus(1);
        codeOffset(v, s.i_offset, next);
        sort_tab = tab;
        b_seq = 1;
        if (!s.i_offset.isNone()) _ = aux.emit(v, .AddImm, .{ s.i_limit, -1 });
    }
    var i_col: i32 = n_key + b_seq - 1;
    for (out_ex[0..@intCast(n_column)]) |item| {
        if (item.u.x.order_by_col == 0) i_col += 1;
    }
    var i: i32 = n_column - 1;
    while (i >= 0) : (i -= 1) {
        const item = out_ex[@intCast(i)];
        var i_read: i32 = undefined;
        if (item.u.x.order_by_col != 0) {
            i_read = @as(i32, item.u.x.order_by_col) - 1;
        } else {
            i_read = i_col;
            i_col -= 1;
        }
        _ = aux.emit(v, .Column, .{ sort_tab, i_read, reg_row.at(i) });
    }
    if (addr_explain) |a| aux.scanStatusRange(v, a, .{ .span = .{ .start = a } });
    switch (e_dest) {
        SRT.Table, SRT.EphemTab => {
            const out = dest.parm.cursor;
            _ = aux.emit(v, .Column, .{ sort_tab, n_key + b_seq, reg_row });
            _ = aux.emit(v, .NewRowid, .{ out, rowid });
            _ = aux.emit5(v, .Insert, .{ out, reg_row, rowid }, .{ .append = true });
        },
        SRT.Mem => {
            // The LIMIT ends the loop.
        },
        SRT.Output => _ = aux.emit(v, .ResultRow, .{ dest.i_sdst, n_column }),
        SRT.Coroutine => _ = aux.emit(v, .Yield, .{dest.parm.reg}),
        else => {
            // SRT.Set and SRT.Upfrom. The record of a set goes in the
            // register taken above; innerLoop() dropped its Bloom filter.
            storeRow(p, dest, reg_row, n_column, .{ .record = rowid });
        },
    }
    // The bottom of the loop.
    aux.place(v, next);
    if (sort.use_sorter) {
        _ = aux.emit(v, .SorterNext, .{ tab, addr });
    } else {
        _ = aux.emit(v, .Next, .{ tab, addr });
    }
    aux.scanStatusRange(v, addr_explain, .{ .span = .{ .start = aux.here(v).plus(-1) } });
    if (!sort.reg_return.isNone()) _ = aux.emit(v, .Return, .{sort.reg_return});
    aux.place(v, done);
}

/// The origin of a result column (SQLITE_ENABLE_COLUMN_METADATA): the
/// database, table and column it is read from.
const Origin = struct {
    db: ?[:0]const u8 = null,
    tab: ?[:0]const u8 = null,
    col: ?[:0]const u8 = null,
};

/// Port of columnTypeImpl(): the declared type of a result expression
/// that is (through subqueries) a table column; INTEGER for a rowid.
/// With `origin` (SQLITE_ENABLE_COLUMN_METADATA), also where it comes
/// from, and then a rowid alias has the type of its column.
fn columnType(nc_arg: *NameContext, e: *Expr, origin: ?*Origin) ?[:0]const u8 {
    var o: Origin = .{};
    defer if (origin) |out| {
        out.* = o;
    };
    switch (e.op) {
        TK.COLUMN => {
            // Find the table (or subquery) of the column.
            var t: ?*Table = null;
            var sub: ?*Select = null;
            var nc: ?*NameContext = nc_arg;
            var i_col = e.i_column;
            search: while (nc) |n| {
                for (n.src_list.?.slice()) |*item| {
                    if (item.i_cursor == e.i_table) {
                        t = item.s_tab;
                        sub = if (item.fg.is_subquery) item.u4.subq.?.select else null;
                        break :search;
                    }
                }
                nc = n.next;
            }
            const tab = t orelse return null;
            if (sub) |ss| {
                // The type of the subquery's result column (a rowid of a
                // view is always NULL).
                if (i_col >= 0 and i_col < ss.e_list.?.len()) {
                    var snc: NameContext = .{ .parse = nc_arg.parse, .src_list = ss.src, .next = nc };
                    return columnType(&snc, ss.e_list.?.at(@intCast(i_col)).expr.?, if (origin != null) &o else null);
                }
                return null;
            }
            // xqlite: a column an engine module types (pg_attribute's
            // attrelid of PostgreSQL), as the cast it stands for: of no
            // declared type or origin, but the spelling of its type.
            if (i_col >= 0 and typing.active(nc_arg.parse.db) and resolve.engineColumnType(tab, @intCast(i_col)) != null) return null;
            if (origin != null) {
                if (i_col < 0) i_col = tab.i_pkey;
                var z: ?[:0]const u8 = null;
                if (i_col < 0) {
                    z = "INTEGER";
                    o.col = "rowid";
                } else {
                    o.col = tab.cols[@intCast(i_col)].name();
                    const ty = build.columnType(&tab.cols[@intCast(i_col)], "");
                    z = if (ty.len == 0) null else ty;
                }
                o.tab = tab.name;
                if (tab.schema != null) {
                    const db = nc_arg.parse.db;
                    o.db = db.dbs.items[@intCast(prepare.schemaToIndex(db, tab.schema))].name;
                }
                return z;
            }
            if (i_col < 0) return "INTEGER";
            const z = build.columnType(&tab.cols[@intCast(i_col)], "");
            return if (z.len == 0) null else z;
        },
        TK.SELECT => {
            // The type of the single result column of the subquery.
            const ss = e.x.select.?;
            var snc: NameContext = .{ .parse = nc_arg.parse, .src_list = ss.src, .next = nc_arg };
            return columnType(&snc, ss.e_list.?.at(0).expr.?, if (origin != null) &o else null);
        },
        else => return null,
    }
}

/// xqlite: the relation each result column names (Vdbe.xq_col_sources).
fn columnSources(p: *Parse, nc: *NameContext, e_list: *ExprList) Oom!void {
    const v = p.vdbe.?;
    const a = v.alloc();
    // The table last seen, whose name is `last`'s.
    var last_tab: ?*Table = null;
    var last: vi.ColumnSource = .{};
    for (e_list.slice(), 0..) |item, i| {
        const tab: *Table, const number: i16 = if (p.xq_returning) |r|
            // A star of another row is not counted: none is told then.
            if (r.cols.len == e_list.len() and r.cols[i] != 0) .{ r.tab, r.cols[i] } else continue
        else blk: {
            const tab, const i_col = columnSource(nc, item.expr.?) orelse continue;
            break :blk .{ tab, std.math.cast(i16, i_col + 1) orelse continue };
        };
        const schema = tab.schema orelse continue;
        if (tab != last_tab) {
            last_tab = tab;
            last = .{
                .database = try a.dupe(u8, p.db.dbs.items[@intCast(prepare.schemaToIndex(p.db, schema))].name),
                .table = try a.dupe(u8, tab.name),
            };
        }
        if (v.xq_col_sources.len == 0) {
            v.xq_col_sources = try a.alloc(vi.ColumnSource, v.n_res_column);
            @memset(v.xq_col_sources, .{});
        }
        if (i >= v.xq_col_sources.len) return;
        v.xq_col_sources[i] = last;
        v.xq_col_sources[i].number = number;
    }
}

/// The table or view, and the index of its column, that `e` is
/// (vi.ColumnSource): a view's, or through subqueries and the queries of
/// WITH, the one their column is.
fn columnSource(nc_arg: *NameContext, e: *Expr) ?struct { *Table, i32 } {
    if (e.op != TK.COLUMN) return null;
    var nc: ?*NameContext = nc_arg;
    const item = search: while (nc) |n| : (nc = n.next) {
        for (n.src_list.?.slice()) |*x| if (x.i_cursor == e.i_table) break :search x;
    } else return null;
    const tab = item.s_tab orelse return null;
    // (A table of no schema is a subquery's own; a view's has its.)
    if (item.fg.is_subquery and tab.schema == null) {
        const s = item.u4.subq.?.select;
        if (s.prior != null or e.i_column < 0 or e.i_column >= s.e_list.?.len()) return null;
        var snc: NameContext = .{ .parse = nc_arg.parse, .src_list = s.src, .next = nc };
        return columnSource(&snc, s.e_list.?.at(@intCast(e.i_column)).expr.?);
    }
    // (A table-valued function is none.)
    if (tab.isVirtual()) return null;
    const i_col: i32 = if (e.i_column < 0) tab.i_pkey else e.i_column;
    return if (i_col < 0) null else .{ tab, i_col };
}

/// Port of generateColumnTypes(): the declared types of the result
/// columns (sqlite3_column_decltype()), and their origins when the
/// statement is compiled with column metadata (Vdbe.col_meta).
///
/// xqlite: a result column whose type is known (Expr.xq_type, typing.zig)
/// keeps it in Vdbe.xq_col_types, and is declared of its spelling if it
/// has no declared type of a table column ("boolean", "numeric(6,2)").
/// The type of a compound's column is the common type of its terms'
/// (typing.columnOf(); `root` is the compound, its last term).
fn generateColumnTypes(p: *Parse, root: *Select, tab_list: *SrcList, e_list: *ExprList) void {
    const v = p.vdbe.?;
    var nc: NameContext = .{ .parse = p, .src_list = tab_list };
    const meta = v.col_meta.len > 0;
    if (meta and typing.active(p.db) and root.prior == null) columnSources(p, &nc, e_list) catch return oom(p);
    for (e_list.slice(), 0..) |item, i| {
        const id = if (root.prior != null and typing.active(p.db))
            typing.columnOf(p, root, i) catch return oom(p)
        else
            item.expr.?.xq_type;
        if (id != typing.unknown) aux.setColType(v, i, typing.typeOf(p.db, id));
        var o: Origin = .{};
        const z = columnType(&nc, item.expr.?, if (meta) &o else null);
        // (The common type of a compound's terms, not that of the leftmost's
        // column; a character(n)'s length is what it is shown by.)
        const t = typing.typeOf(p.db, id);
        const common = root.prior != null and id != typing.unknown and (t.logical == .varchar or id != item.expr.?.xq_type);
        if (meta and !(common and t.logical == .numeric)) {
            if (o.db) |x| aux.setColName(v, i, vi.COLNAME_DATABASE, x);
            if (o.tab) |x| aux.setColName(v, i, vi.COLNAME_TABLE, x);
            if (o.col) |x| aux.setColName(v, i, vi.COLNAME_COLUMN, x);
        }
        // (A type of a name of its own, an enum: known by the name only.)
        const named = id != typing.unknown and (t.logical == .unknown or (t.logical == .array and t.element == .unknown));
        const ty = (if (common or named) null else z) orelse typing.spelling(p.db, id) orelse z orelse continue;
        if (ty.len == 0) continue;
        aux.setColName(v, i, vi.COLNAME_DECLTYPE, ty);
    }
}

/// Port of sqlite3GenerateColumnNames(): the names of the result columns:
/// the AS name, else the column name for a direct column reference (or
/// TABLE.COLUMN with full_column_names), else the expression's text.
pub fn generateColumnNames(p: *Parse, s_arg: *Select) void {
    const v = p.vdbe.?;
    const db = p.db;
    if (p.col_names_set) return;
    // Names come from the leftmost term of a compound.
    var s = s_arg;
    while (s.prior) |pr| s = pr;
    const tab_list = s.src.?;
    const e_list = s.e_list.?;
    p.col_names_set = true;
    const full_name = db.flags.FullColNames;
    const src_name = db.flags.ShortColNames or full_name;
    aux.setNumCols(v, @intCast(e_list.len()));
    for (e_list.slice(), 0..) |item, i| {
        const e = item.expr.?;
        if (item.e_name != null and item.fg.e_ename == .name) {
            aux.setColName(v, i, vi.COLNAME_NAME, item.e_name.?);
        } else if (src_name and e.op == TK.COLUMN) {
            const t = e.y.tab.?;
            var i_col = e.i_column;
            if (i_col < 0) i_col = t.i_pkey;
            const col: [:0]const u8 = if (i_col < 0) "rowid" else t.cols[@intCast(i_col)].name();
            if (full_name) {
                const z = std.fmt.allocPrintSentinel(p.arena, "{s}.{s}", .{ t.name, col }, 0) catch return oom(p);
                aux.setColName(v, i, vi.COLNAME_NAME, z);
            } else {
                aux.setColName(v, i, vi.COLNAME_NAME, col);
            }
        } else if (item.e_name) |z| {
            aux.setColName(v, i, vi.COLNAME_NAME, z);
        } else {
            const z = std.fmt.allocPrintSentinel(p.arena, "column{d}", .{i + 1}, 0) catch return oom(p);
            aux.setColName(v, i, vi.COLNAME_NAME, z);
        }
    }
    generateColumnTypes(p, s_arg, tab_list, e_list);
}

/// Port of sqlite3ColumnsFromExprList(): unique column names for a table
/// holding the result set `e_list`, allocated from `a`.
pub fn columnsFromExprList(p: *Parse, a: Allocator, e_list: ?*ExprList) Oom![]Column {
    const list = e_list orelse return &.{};
    const n_col = @min(list.len(), 32767);
    const cols = try a.alloc(Column, n_col);
    var ht: int.NameMap(*ExprListItem) = .empty;
    defer ht.deinit(p.db.gpa);
    for (cols, 0..) |*col, i| {
        if (p.n_err != 0) break;
        const x = list.at(i);
        col.* = .{ .cn_name = undefined };
        var name: ?[]const u8 = null;
        if (x.e_name != null and x.fg.e_ename == .name) {
            name = x.e_name.?;
        } else {
            var ce = expr_mod.skipCollateAndLikely(x.expr).?;
            while (ce.op == TK.DOT) ce = ce.right.?;
            if (ce.op == TK.COLUMN and ce.y.tab != null) {
                const t = ce.y.tab.?;
                var i_col = ce.i_column;
                if (i_col < 0) i_col = t.i_pkey;
                name = if (i_col >= 0) t.cols[@intCast(i_col)].name() else "rowid";
            } else if (ce.op == TK.ID) {
                name = ce.token();
            } else {
                name = x.e_name;
            }
        }
        var z: [:0]u8 = if (name != null and util.isTrueOrFalse(name.?).isEmpty())
            try a.dupeSentinel(u8, name.?, 0)
        else
            try std.fmt.allocPrintSentinel(a, "column{d}", .{i + 1}, 0);

        // Make the name unique by appending ":N".
        var cnt: u32 = 0;
        while (ht.get(z)) |collide| {
            if (collide.fg.using_term) col.col_flags.NOEXPAND = true;
            var n_name = z.len;
            if (n_name > 0) {
                var j = n_name - 1;
                while (j > 0 and ctype.isDigit(z[j])) j -= 1;
                if (z[j] == ':') n_name = j;
            }
            cnt += 1;
            z = try std.fmt.allocPrintSentinel(a, "{s}:{d}", .{ z[0..n_name], cnt }, 0);
            if (cnt > 3) @import("func/func.zig").randomness(p.db, std.mem.asBytes(&cnt));
        }
        col.cn_name = z;
        if (x.fg.no_expand) col.col_flags.NOEXPAND = true;
        try ht.put(p.db.gpa, z, x);
    }
    // After an error, no columns: the loop stopped short, leaving the rest
    // unnamed. (They are in `a`, which its owner frees.)
    if (p.n_err != 0) return &.{};
    return cols;
}

/// Port of sqlite3SubqueryColumnTypes(): the declared types, collations
/// and affinities of the columns of `t`, the table of subquery `s`.
pub fn subqueryColumnTypes(p: *Parse, a: std.mem.Allocator, t: *Table, s_arg: *Select, default_aff: u8) Oom!void {
    if (p.db.malloc_failed or p.inRenameObject()) return;
    var s = s_arg;
    while (s.prior) |pr| s = pr;
    const items = s.e_list.?.slice();
    var nc: NameContext = .{ .parse = p, .src_list = s.src };
    for (t.cols, 0..) |*col, i| {
        var m: u8 = 0;
        var s2 = s;
        t.tab_flags.set(.ofColumn(col.col_flags));
        const e = items[i].expr.?;
        col.affinity = expr_mod.affinity(e);
        while (col.affinity <= Aff.none and s2.next != null) {
            m |= expr_mod.dataType(s2.e_list.?.at(i).expr);
            s2 = s2.next.?;
            col.affinity = expr_mod.affinity(s2.e_list.?.at(i).expr.?);
        }
        if (col.affinity <= Aff.none) col.affinity = default_aff;
        if (col.affinity >= Aff.text and (s2.next != null or s2 != s)) {
            var it = s2.next;
            while (it) |s3| : (it = s3.next) m |= expr_mod.dataType(s3.e_list.?.at(i).expr);
            if (col.affinity == Aff.text and m & 0x01 != 0) {
                col.affinity = Aff.blob;
            } else if (col.affinity >= Aff.numeric and m & 0x02 != 0) {
                col.affinity = Aff.blob;
            }
            if (col.affinity >= Aff.numeric and e.op == TK.CAST) col.affinity = Aff.flexnum;
        }
        var typ = columnType(&nc, e, null);
        if (typ == null or col.affinity != build.affinityType(typ.?, null)) {
            if (col.affinity == Aff.numeric or col.affinity == Aff.flexnum) {
                typ = "NUM";
            } else {
                typ = null;
                for (build.std_type_affinity[1..], 1..) |aff, j| {
                    if (aff == col.affinity) {
                        typ = build.std_type[j];
                        break;
                    }
                }
            }
        }
        if (typ) |zt| {
            const n = col.cn_name.len;
            const new = try a.allocSentinel(u8, n + zt.len + 1, 0);
            @memcpy(new[0..n], col.cn_name);
            new[n] = 0;
            @memcpy(new[n + 1 ..], zt);
            col.cn_name = new[0..n :0];
            col.col_flags.clear(.{ .HASTYPE = true, .HASCOLL = true });
            col.col_flags.HASTYPE = true;
        }
        if (expr_mod.collSeq(p, e)) |c| try build.columnSetColl(a, col, c.name);
    }
    t.sz_tab_row = 1;
}

/// Port of checkSubqueryNestingDepth().
fn checkSubqueryNestingDepth(p: *Parse) bool {
    if (p.n_nest_sel >= p.db.limit(.expr_depth)) {
        util.errorMsg(p, "VIEWs and/or subqueries nested too deep", .{});
        return true;
    }
    return false;
}

/// Port of sqlite3ResultSetOfSelect(): a table (in the statement's
/// memory) describing the result set of `s`.
pub fn resultSetOfSelect(p: *Parse, s_arg: *Select, aff: u8) Oom!?*Table {
    const db = p.db;
    p.n_nest_sel += 1;
    if (checkSubqueryNestingDepth(p)) return null;
    const saved_flags = db.flags;
    db.flags.FullColNames = false;
    db.flags.ShortColNames = true;
    selectPrep(p, s_arg, null);
    db.flags = saved_flags;
    if (p.n_err != 0) return null;
    var s = s_arg;
    while (s.prior) |pr| s = pr;
    const t = try p.arena.create(Table);
    t.* = .{ .name = try p.arena.dupeSentinel(u8, "", 0), .n_row_log_est = 200 };
    t.cols = try columnsFromExprList(p, p.arena, s.e_list);
    t.n_nv_col = @intCast(t.cols.len);
    try subqueryColumnTypes(p, build.tableAlloc(p, t), t, s, aff);
    t.i_pkey = -1;
    if (db.malloc_failed) return null;
    p.n_nest_sel -= 1;
    return t;
}

/// Port of computeLimitRegisters(): code the LIMIT and OFFSET counters
/// (i_limit, i_offset, and i_offset+1 for LIMIT+OFFSET).
fn computeLimitRegisters(p: *Parse, s: *Select, break_to: Label) void {
    if (!s.i_limit.isNone()) return;
    const limit = s.limit orelse return;
    std.debug.assert(limit.op == TK.LIMIT);
    const limit_reg = p.newReg();
    s.i_limit = limit_reg;
    const v = build.getVdbe(p).?;
    if (expr_mod.isInteger(limit.left, p, false)) |n| {
        _ = aux.emit(v, .Integer, .{ n, limit_reg });
        if (n == 0) {
            _ = aux.emit(v, .Goto, .{ 0, break_to });
        } else if (n >= 0 and s.n_select_row > util.logEst(@intCast(n))) {
            s.n_select_row = util.logEst(@intCast(n));
            s.sel_flags.FixedLimit = true;
        }
    } else {
        ec.exprCode(p, limit.left, limit_reg);
        _ = aux.emit(v, .MustBeInt, .{limit_reg});
        @import("main.zig").mayAbort(p);
        _ = aux.emit(v, .IfNot, .{ limit_reg, break_to });
    }
    if (limit.right) |off| {
        // The OFFSET counter, and LIMIT+OFFSET in the register after it.
        const offset_reg = p.newRegs(2);
        s.i_offset = offset_reg;
        ec.exprCode(p, off, offset_reg);
        _ = aux.emit(v, .MustBeInt, .{offset_reg});
        @import("main.zig").mayAbort(p);
        _ = aux.emit(v, .OffsetLimit, .{ limit_reg, offset_reg.at(1), offset_reg });
    }
}

/// Port of multiSelectCollSeq(): the collation of column `i_col` of a
/// compound: that of the leftmost term that has one.
fn multiSelectCollSeq(p: *Parse, s: *Select, i_col: usize) ?*const CollSeq {
    var ret: ?*const CollSeq = if (s.prior) |pr| multiSelectCollSeq(p, pr, i_col) else null;
    if (ret == null and i_col < s.e_list.?.len()) ret = expr_mod.collSeq(p, s.e_list.?.at(i_col).expr);
    return ret;
}

/// Port of multiSelectByMergeKeyInfo(): the KeyInfo of the ORDER BY of a
/// compound.
fn multiSelectByMergeKeyInfo(p: *Parse, s: *Select, n_extra: usize) ?*KeyInfo {
    const order_by = s.order_by;
    const n_order_by: usize = if (order_by) |ob| ob.len() else 0;
    const ret = keyInfoAlloc(p, n_order_by + n_extra, 1) orelse return null;
    for (0..n_order_by) |i| {
        const item = order_by.?.at(i);
        const term = item.expr.?;
        var c: *const CollSeq = undefined;
        if (term.flags.Collate) {
            c = expr_mod.collSeq(p, term) orelse coll_mod.dfltColl(p.db);
        } else {
            c = multiSelectCollSeq(p, s, @as(usize, item.u.x.order_by_col) - 1) orelse coll_mod.dfltColl(p.db);
            item.expr = expr_mod.addCollateString(p, term, c.name) catch {
                oom(p);
                return null;
            };
        }
        ret.coll[i] = c;
        ret.sort_flags[i] = item.fg.sort_flags;
    }
    return ret;
}

/// Port of generateWithRecursiveQuery(): code a recursive CTE
/// "<setup> UNION [ALL] <recursive>": rows go through a Queue, one at a
/// time becoming the content of the recursive table (Current) for a run
/// of the recursive part. Not as in C without ORDER BY: the Queue is then
/// a FIFO cursor (OP_OpenQueue, OP_QueuePush, OP_QueuePop; queue.zig)
/// rather than an ephemeral table, and OP_QueuePop hands each row to
/// Current in one instruction. With ORDER BY it is the ephemeral index of
/// C, a priority queue.
fn generateWithRecursiveQuery(p: *Parse, s: *Select, dest: *SelectDest) void {
    const src = s.src.?;
    var n_col: i32 = @intCast(s.e_list.?.len());
    const v = p.vdbe.?;
    // The recursive table; the FROM clause always has it.
    var current: Cursor = .from(0);
    // The table that makes the rows distinct (UNION only).
    var distinct: ?Cursor = null;

    if (s.win != null) {
        util.errorMsg(p, "cannot use window functions in recursive queries", .{});
        return;
    }

    // May the query be recursive?
    if (auth.check(p, auth.Code.RECURSIVE, null, null, null) != auth.OK) return;

    // LIMIT and OFFSET.
    const done = aux.newLabel(p);
    s.n_select_row = 320;
    computeLimitRegisters(p, s, done);
    const limit = s.limit;
    const limit_reg = s.i_limit;
    const offset_reg = s.i_offset;
    s.limit = null;
    s.i_limit = .none;
    s.i_offset = .none;
    const order_by = s.order_by;
    defer {
        s.order_by = order_by;
        s.limit = limit;
    }

    // The cursor of the Current table.
    for (src.slice()) |item| {
        if (item.fg.is_recursive) {
            current = .from(item.i_cursor);
            break;
        }
    }

    // Cursors for Queue and Distinct; Distinct must be Queue+1 for
    // SRT_DistFifo and SRT_DistQueue.
    const queue = p.newCursor();
    var e_dest: SRT = undefined;
    if (s.op == TK.UNION) {
        e_dest = if (order_by != null) SRT.DistQueue else SRT.DistFifo;
        distinct = p.newCursor();
    } else {
        e_dest = if (order_by != null) SRT.Queue else SRT.Fifo;
    }
    var dest_queue = selectDestInit(e_dest, .{ .cursor = queue });

    const reg_current = p.newReg();
    _ = aux.emit(v, .OpenPseudo, .{ current, reg_current, n_col });
    if (order_by) |ob| {
        const ki = multiSelectByMergeKeyInfo(p, s, 1);
        _ = aux.emit4(v, .OpenEphemeral, .{ queue, ob.len() + 2 }, if (ki) |k| .{ .keyinfo = k } else .notused);
        dest_queue.order_by = ob;
    } else {
        // Not in C, which uses an ephemeral table: a FIFO (queue.zig).
        _ = aux.emit(v, .OpenQueue, .{ queue, 0 });
    }
    if (distinct) |tab| {
        // Keeps the recursive part's output distinct.
        n_col = @intCast(s.e_list.?.len());
        if (keyInfoAlloc(p, @intCast(n_col), 1)) |ki| {
            for (ki.coll[0..@intCast(n_col)], 0..) |*c, i| c.* = multiSelectCollSeq(p, s, i) orelse coll_mod.dfltColl(p.db);
            _ = aux.emit4(v, .OpenEphemeral, .{ tab, n_col }, .{ .keyinfo = ki });
        }
    }

    s.order_by = null;

    // The recursive terms (marked UNION ALL: the Distinct table removes
    // duplicates), which may not be aggregates.
    var first_rec = s;
    while (true) {
        if (first_rec.sel_flags.Aggregate) {
            util.errorMsg(p, "recursive aggregate queries not supported", .{});
            return;
        }
        first_rec.op = TK.ALL;
        if (!first_rec.prior.?.sel_flags.Recursive) break;
        first_rec = first_rec.prior.?;
    }

    // The setup query fills the Queue.
    const setup = first_rec.prior.?;
    setup.next = null;
    _ = aux.explain(p, true, "SETUP", .{});
    const rc = select(p, setup, &dest_queue);
    setup.next = s;
    rc catch return;

    // Move the next row of the Queue to Current and output it.
    const addr_top = if (order_by) |ob| top: {
        const top = aux.emit(v, .Rewind, .{ queue, done });
        _ = aux.emit(v, .NullRow, .{current});
        _ = aux.emit(v, .Column, .{ queue, ob.len() + 1, reg_current });
        _ = aux.emit(v, .Delete, .{queue});
        break :top top;
    } else aux.emit(v, .QueuePop, .{ queue, done, current });

    const cont = aux.newLabel(p);
    codeOffset(v, offset_reg, cont);
    selectInnerLoop(p, s, current, null, null, dest, cont, done);
    if (!limit_reg.isNone()) _ = aux.emit(v, .DecrJumpZero, .{ limit_reg, done });
    aux.place(v, cont);

    // The recursive part, with Current as the recursive table, adds to the
    // Queue.
    first_rec.prior = null;
    _ = aux.explain(p, true, "RECURSIVE STEP", .{});
    select(p, s, &dest_queue) catch {};
    first_rec.prior = setup;

    // Until the Queue is empty.
    _ = aux.emit(v, .Goto, .{ 0, addr_top });
    aux.place(v, done);
}

/// Port of multiSelectValues(): a multi-row VALUES clause; each row is
/// coded in turn (only the first with LIMIT 1). Returns false, coding
/// nothing, if it has window functions.
fn multiSelectValues(p: *Parse, s_arg: *Select, dest: *SelectDest) bool {
    var s = s_arg;
    var n_row: i32 = 1;
    const show_all = s.limit == null;
    while (true) {
        if (s.win != null) return false;
        const pr = s.prior orelse break;
        s = pr;
        if (show_all) n_row += 1;
    }
    _ = aux.explain(p, false, "SCAN {d} CONSTANT ROW{s}", .{ n_row, if (n_row == 1) "" else "S" });
    var it: ?*Select = s;
    while (it) |x| {
        selectInnerLoop(p, x, null, null, null, dest, Addr.from(1), Addr.from(1));
        if (!show_all) break;
        x.n_select_row = @truncate(n_row); // C stores the int into a LogEst
        it = x.next;
    }
    return true;
}

/// Port of hasAnchor(): the recursive SELECT still has its anchor terms.
fn hasAnchor(s_arg: ?*Select) bool {
    var s = s_arg;
    while (s) |x| {
        if (!x.sel_flags.Recursive) break;
        s = x.prior;
    }
    return s != null;
}

/// Port of unionWithLimitOne(): a UNION with LIMIT 1 and no OFFSET.
fn unionWithLimitOne(db: *Sqlite3, s: *Select) bool {
    if (s.op != TK.UNION) return false;
    const limit = s.limit orelse return false;
    if (limit.right != null) return false;
    const v = expr_mod.isInteger(limit.left, null, false) orelse return false;
    if (v != 1) return false;
    if (db.optDisabled(int.OPT.UnionLimit)) return false;
    return true;
}

/// Port of multiSelect(): code a compound "A op B" (s is B, s.prior A).
/// UNION ALL runs one query after the other; the others merge sorted
/// results.
fn multiSelect(p: *Parse, s: *Select, dest_arg: *SelectDest) (Oom || int.ParseError)!void {
    const db = p.db;
    const prior = s.prior.?;
    var dest = dest_arg.*;
    const v = build.getVdbe(p).?;
    defer {
        dest_arg.i_sdst = dest.i_sdst;
        dest_arg.n_sdst = dest.n_sdst;
        dest_arg.reg_bloom = dest.reg_bloom;
    }

    // Create the destination temporary table if necessary.
    if (dest.e_dest == SRT.EphemTab) {
        _ = aux.emit(v, .OpenEphemeral, .{ dest.parm.cursor, s.e_list.?.len() });
        dest.e_dest = SRT.Table;
    }

    if (s.sel_flags.MultiValue) {
        if (multiSelectValues(p, s, &dest)) return;
    }

    if (s.sel_flags.Recursive and hasAnchor(s)) {
        generateWithRecursiveQuery(p, s, &dest);
    } else if (s.order_by != null) {
        {
            const r = multiSelectByMerge(p, s, dest_arg);
            dest = dest_arg.*;
            return r;
        }
    } else if (s.op != TK.ALL and !unionWithLimitOne(db, s)) {
        // The merge needs an ORDER BY: invent one.
        const one = try expr_mod.exprInt32(p.arena, 1);
        s.order_by = try expr_mod.listAppend(p, null, one);
        if (p.n_err != 0) return;
        s.order_by.?.at(0).u.x.order_by_col = 1;
        {
            const r = multiSelectByMerge(p, s, dest_arg);
            dest = dest_arg.*;
            return r;
        }
    } else {
        // UNION ALL (or UNION LIMIT 1): run the left query, then the
        // right one.
        // With a LIMIT: the jump past the right query once it is reached.
        var addr: ?Addr = null;
        if (prior.prior == null) {
            _ = aux.explain(p, true, "COMPOUND QUERY", .{});
            _ = aux.explain(p, true, "LEFT-MOST SUBQUERY", .{});
        }
        prior.i_limit = s.i_limit;
        prior.i_offset = s.i_offset;
        prior.limit = try expr_mod.exprDup(p.arena, s.limit);
        const rc_prior = select(p, prior, &dest);
        prior.limit = null;
        try rc_prior;
        s.prior = null;
        s.i_limit = prior.i_limit;
        s.i_offset = prior.i_offset;
        if (!s.i_limit.isNone()) {
            const limit = s.i_limit;
            addr = aux.emit(v, .IfNot, .{limit});
            if (!s.i_offset.isNone()) {
                const offset = s.i_offset;
                _ = aux.emit(v, .OffsetLimit, .{ limit, offset.at(1), offset });
            }
        }
        _ = aux.explain(p, true, "UNION ALL", .{});
        const rc = select(p, s, &dest);
        s.prior = prior;
        s.n_select_row = util.logEstAdd(s.n_select_row, prior.n_select_row);
        if (s.limit) |lim| if (expr_mod.isInteger(lim.left, p, false)) |n_limit| {
            if (n_limit > 0 and s.n_select_row > util.logEst(@intCast(n_limit))) s.n_select_row = util.logEst(@intCast(n_limit));
        };
        if (addr) |a| aux.landHere(v, a);
        if (s.next == null) aux.explainPop(p);
        return rc;
    }
}

/// Port of generateOutputSubroutine(): the subroutine sending a row of a
/// merge co-routine (`in`) to `dest`, skipping duplicates of the previous
/// output if `reg_prev` is set. Returns its address.
fn generateOutputSubroutine(p: *Parse, s: *Select, in: *SelectDest, dest: *SelectDest, reg_return: Reg, reg_prev: Reg, key_info: ?*KeyInfo, break_to: Label) Addr {
    const v = p.vdbe.?;
    std.debug.assert(in.e_dest == SRT.Coroutine);
    const addr = aux.here(v);
    const cont = aux.newLabel(p);
    // The row of the co-routine.
    const row = in.i_sdst;

    // UNION, EXCEPT and INTERSECT: skip a row equal to the previous one.
    if (!reg_prev.isNone()) {
        const addr1 = aux.emit(v, .IfNot, .{reg_prev});
        const addr2 = aux.emit4(v, .Compare, .{ row, reg_prev.at(1), in.n_sdst }, if (key_info) |k| .{ .keyinfo = k } else .notused);
        // P1 and P3 of OP_Jump are addresses too.
        _ = aux.emit(v, .Jump, .{ addr2.plus(2), cont, addr2.plus(2) });
        aux.landHere(v, addr1);
        _ = aux.emit(v, .Copy, .{ row, reg_prev.at(1), in.n_sdst - 1 });
        _ = aux.emit(v, .Integer, .{ 1, reg_prev });
    }
    if (p.db.malloc_failed) return .from(0);

    codeOffset(v, s.i_offset, cont);

    switch (dest.e_dest) {
        SRT.Mem => ec.codeMove(p, in.i_sdst, dest.parm.reg, in.n_sdst),
        SRT.Coroutine => {
            if (dest.i_sdst.isNone()) {
                // dest keeps it.
                dest.i_sdst = p.newRegs(in.n_sdst);
                dest.n_sdst = in.n_sdst;
            }
            ec.codeMove(p, in.i_sdst, dest.i_sdst, in.n_sdst);
            _ = aux.emit(v, .Yield, .{dest.parm.reg});
        },
        SRT.Output => _ = aux.emit(v, .ResultRow, .{ row, in.n_sdst }),
        SRT.Discard => {},
        else => {
            // The rows are distinct already: no test against the rows
            // ever queued.
            storeRow(p, dest, row, in.n_sdst, .{});
        },
    }

    // Stop at the LIMIT.
    if (!s.i_limit.isNone()) _ = aux.emit(v, .DecrJumpZero, .{ s.i_limit, break_to });

    // The subroutine return.
    aux.place(v, cont);
    _ = aux.emit(v, .Return, .{reg_return});
    return addr;
}

/// Port of multiSelectByMerge(): code "<A> op <B> ORDER BY ..." by
/// running A and B as co-routines in ORDER BY order and merging their
/// rows.
fn multiSelectByMerge(p: *Parse, s: *Select, dest: *SelectDest) (Oom || int.ParseError)!void {
    const db = p.db;
    const v = p.vdbe.?;
    const label_end = aux.newLabel(p);
    const label_cmpr = aux.newLabel(p);
    const op = s.op;
    var order_by = s.order_by.?;
    var n_order_by = order_by.len();

    // Except for UNION ALL, the ORDER BY must cover every result column.
    if (op != TK.ALL) {
        var i: usize = 1;
        while (!db.malloc_failed and i <= s.e_list.?.len()) : (i += 1) {
            for (order_by.slice()) |item| {
                if (item.u.x.order_by_col == i) break;
            } else {
                const new = try expr_mod.exprInt32(p.arena, @intCast(i));
                order_by = try expr_mod.listAppend(p, order_by, new);
                s.order_by = order_by;
                order_by.at(n_order_by).u.x.order_by_col = @intCast(i);
                n_order_by += 1;
            }
        }
    }

    // The permutation from ORDER BY terms to result columns, and the
    // KeyInfo of the merge; COLLATEs are added to the ORDER BY terms.
    var permute: ?[]u32 = try v.alloc().alloc(u32, n_order_by + 1);
    {
        var keep = false;
        permute.?[0] = @intCast(n_order_by);
        for (order_by.slice(), 1..) |item, i| {
            permute.?[i] = @as(u32, item.u.x.order_by_col) - 1;
            if (permute.?[i] != i - 1) keep = true;
        }
        if (!keep) permute = null;
    }
    const key_merge = multiSelectByMergeKeyInfo(p, s, 1);

    // Registers and KeyInfo for removing duplicates.
    var reg_prev: Reg = .none;
    var key_dup: ?*KeyInfo = null;
    if (op != TK.ALL) {
        const n_expr = s.e_list.?.len();
        reg_prev = p.newRegs(n_expr + 1);
        _ = aux.emit(v, .Integer, .{ 0, reg_prev });
        key_dup = keyInfoAlloc(p, n_expr, 1);
        if (key_dup) |k| {
            for (0..n_expr) |i| {
                k.coll[i] = multiSelectCollSeq(p, s, i);
                k.sort_flags[i] = 0;
            }
        }
    }

    // Separate the left and right queries; a long UNION [ALL] chain is
    // split in the middle.
    var n_select: usize = 1;
    if ((op == TK.ALL or op == TK.UNION) and !db.optDisabled(int.OPT.BalancedMerge)) {
        var it = s;
        while (it.prior != null and it.op == op) : (it = it.prior.?) n_select += 1;
    }
    var split = s;
    if (n_select > 3) {
        var i: usize = 2;
        while (i < n_select) : (i += 2) split = split.prior.?;
    }
    const prior = split.prior.?;
    split.prior = null;
    prior.next = null;
    prior.order_by = try expr_mod.listDup(p.arena, order_by);
    resolve.resolveOrderGroupBy(p, s, s.order_by, "ORDER") catch {};
    resolve.resolveOrderGroupBy(p, prior, prior.order_by, "ORDER") catch {};

    // The limit registers.
    computeLimitRegisters(p, s, label_end);
    var reg_limit_a: Reg = .none;
    var reg_limit_b: Reg = .none;
    if (!s.i_limit.isNone() and (op == TK.ALL or unionWithLimitOne(db, s))) {
        reg_limit_a = p.newReg();
        reg_limit_b = p.newReg();
        _ = aux.emit(v, .Copy, .{ if (!s.i_offset.isNone()) s.i_offset.at(1) else s.i_limit, reg_limit_a });
        _ = aux.emit(v, .Copy, .{ reg_limit_a, reg_limit_b });
    }
    s.limit = null;

    const reg_addr_a = p.newReg();
    const reg_addr_b = p.newReg();
    const reg_out_a = p.newReg();
    const reg_out_b = p.newReg();
    var dest_a = selectDestInit(SRT.Coroutine, .{ .reg = reg_addr_a });
    var dest_b = selectDestInit(SRT.Coroutine, .{ .reg = reg_addr_b });

    _ = aux.explain(p, true, "MERGE ({s})", .{selectOpName(s.op)});

    // Co-routine A: the query on the left.
    const addr_select_a = aux.here(v).plus(1);
    var addr1 = aux.emit(v, .InitCoroutine, .{ reg_addr_a, 0, addr_select_a });
    prior.i_limit = reg_limit_a;
    _ = aux.explain(p, true, "LEFT", .{});
    select(p, prior, &dest_a) catch {};
    aux.endCoroutine(v, reg_addr_a);
    aux.landHere(v, addr1);

    // Co-routine B: the query on the right.
    const addr_select_b = aux.here(v).plus(1);
    addr1 = aux.emit(v, .InitCoroutine, .{ reg_addr_b, 0, addr_select_b });
    const saved_limit = s.i_limit;
    const saved_offset = s.i_offset;
    s.i_limit = reg_limit_b;
    s.i_offset = .none;
    _ = aux.explain(p, true, "RIGHT", .{});
    select(p, s, &dest_b) catch {};
    s.i_limit = saved_limit;
    s.i_offset = saved_offset;
    aux.endCoroutine(v, reg_addr_b);

    // Output a row of A, or of B (the latter only for UNION [ALL]).
    const addr_out_a = generateOutputSubroutine(p, s, &dest_a, dest, reg_out_a, reg_prev, key_dup, label_end);
    var addr_out_b: Addr = undefined;
    if (op == TK.ALL or op == TK.UNION) {
        addr_out_b = generateOutputSubroutine(p, s, &dest_b, dest, reg_out_b, reg_prev, key_dup, label_end);
    }

    // A is exhausted.
    var addr_eof_a: Jump = undefined;
    var addr_eof_a_no_b: Jump = undefined;
    if (op == TK.EXCEPT or op == TK.INTERSECT) {
        addr_eof_a = .of(label_end);
        addr_eof_a_no_b = .of(label_end);
    } else {
        addr_eof_a = .of(aux.emit(v, .Gosub, .{ reg_out_b, addr_out_b }));
        addr_eof_a_no_b = .of(aux.emit(v, .Yield, .{ reg_addr_b, label_end }));
        _ = aux.emit(v, .Goto, .{ 0, addr_eof_a });
        s.n_select_row = util.logEstAdd(s.n_select_row, prior.n_select_row);
    }

    // B is exhausted.
    var addr_eof_b: Jump = undefined;
    if (op == TK.INTERSECT) {
        addr_eof_b = addr_eof_a;
        if (s.n_select_row > prior.n_select_row) s.n_select_row = prior.n_select_row;
    } else {
        addr_eof_b = .of(aux.emit(v, .Gosub, .{ reg_out_a, addr_out_a }));
        _ = aux.emit(v, .Yield, .{ reg_addr_a, label_end });
        _ = aux.emit(v, .Goto, .{ 0, addr_eof_b });
    }

    // A<B.
    var addr_alt_b = aux.emit(v, .Gosub, .{ reg_out_a, addr_out_a });
    _ = aux.emit(v, .Yield, .{ reg_addr_a, addr_eof_a });
    _ = aux.emit(v, .Goto, .{ 0, label_cmpr });

    // A==B.
    var addr_aeq_b: Addr = undefined;
    if (op == TK.ALL) {
        addr_aeq_b = addr_alt_b;
    } else if (op == TK.INTERSECT) {
        addr_aeq_b = addr_alt_b;
        addr_alt_b = addr_alt_b.plus(1);
    } else {
        addr_aeq_b = addr_alt_b.plus(1);
    }

    // A>B.
    var addr_agt_b = aux.here(v);
    if (op == TK.ALL or op == TK.UNION) {
        _ = aux.emit(v, .Gosub, .{ reg_out_b, addr_out_b });
        _ = aux.emit(v, .Yield, .{ reg_addr_b, addr_eof_b });
        _ = aux.emit(v, .Goto, .{ 0, label_cmpr });
    } else {
        // Just next-B: the code below has it.
        addr_agt_b = addr_agt_b.plus(1);
    }

    // Initialization.
    aux.landHere(v, addr1);
    _ = aux.emit(v, .Yield, .{ reg_addr_a, addr_eof_a_no_b });
    // Also the A>B case of EXCEPT and INTERSECT.
    _ = aux.emit(v, .Yield, .{ reg_addr_b, addr_eof_b });

    // The merge loop.
    if (permute) |pm| _ = aux.emit4(v, .Permutation, .{}, .{ .intarray = pm });
    aux.place(v, label_cmpr);
    _ = aux.emit4(v, .Compare, .{ dest_a.i_sdst, dest_b.i_sdst, n_order_by }, if (key_merge) |k| .{ .keyinfo = k } else .notused);
    if (permute != null) aux.changeP5(v, vi.CompareP5{ .permute = true });
    // P1 and P3 of OP_Jump are addresses too.
    _ = aux.emit(v, .Jump, .{ addr_alt_b, addr_aeq_b, addr_agt_b });

    aux.place(v, label_end);

    split.prior = prior;
    prior.next = split;
    prior.order_by = null;
    aux.explainPop(p);
    if (p.n_err != 0) return error.ParseFailed;
}

/// SubstContext: the substitution made by substExpr().
const SubstContext = struct {
    parse: *Parse,
    /// Replace references to this table...
    i_table: i32,
    /// ...by references to this one.
    i_new_table: i32,
    /// Add TK_IF_NULL_ROW nodes on each replacement.
    is_outer_join: bool,
    /// Depth of subquery recursion. Top is 1.
    n_sel_depth: i32,
    /// Replacement expressions.
    e_list: *ExprList,
    /// Collation sequences of the replacement expressions.
    c_list: *ExprList,
};

/// Port of substExpr(): replace every reference to column N of table
/// `x.i_table` in `e` with a copy of the N-th expression of `x.e_list`,
/// so that the outer query of a flattened subquery refers to the source
/// tables of the subquery directly.
fn substExpr(x: *SubstContext, e_arg: ?*Expr) Oom!?*Expr {
    var e = e_arg orelse return null;
    if (e.flags.intersects(.{ .OuterON = true, .InnerON = true }) and e.w.join == x.i_table) e.w = .{ .join = x.i_new_table };
    if (e.op == TK.COLUMN and e.i_table == x.i_table and !e.flags.FixedCol) {
        const i_column: usize = @intCast(e.i_column);
        std.debug.assert(e.right == null);
        var copy = x.e_list.at(i_column).expr.?;
        if (expr_mod.isVector(copy)) {
            expr_mod.vectorErrorMsg(x.parse, copy);
        } else {
            var if_null_row: Expr = undefined;
            if (x.is_outer_join and (copy.op != TK.COLUMN or copy.i_table != x.i_new_table)) {
                if_null_row = .{ .op = TK.IF_NULL_ROW, .left = copy, .i_table = x.i_new_table, .i_column = -99, .flags = .{ .IfNullRow = true }, .xq_type = copy.xq_type };
                copy = &if_null_row;
            }
            var new = (try expr_mod.exprDup(x.parse.arena, copy)).?;
            if (x.is_outer_join) new.flags.CanBeNull = true;
            if (new.op == TK.TRUEFALSE) {
                const value: i32 = @intFromBool(expr_mod.truthValue(new));
                new.u = .{ .value = value };
                new.op = TK.INTEGER;
                new.flags.IntValue = true;
            }
            // Keep the implicit collation the column of the view or
            // subquery had.
            const nat = expr_mod.collSeq(x.parse, new);
            const coll = expr_mod.collSeq(x.parse, x.c_list.at(i_column).expr);
            if (nat != coll or (new.op != TK.COLUMN and new.op != TK.COLLATE)) {
                // xqlite: of the type of what it stands for.
                const xq_type = new.xq_type;
                new = try expr_mod.addCollateString(x.parse, new, if (coll) |c| c.name else "BINARY");
                new.xq_type = xq_type;
            }
            new.flags.Collate = false;
            if (e.flags.intersects(.{ .OuterON = true, .InnerON = true })) setJoinExpr(new, e.w.join, e.flags.only(.{ .OuterON = true, .InnerON = true }));
            e = new;
        }
    } else {
        if (e.op == TK.IF_NULL_ROW and e.i_table == x.i_table) e.i_table = x.i_new_table;
        if (e.op == TK.AGG_FUNCTION and e.op2 >= x.n_sel_depth) e.op2 -%= 1; // u8, wraps as in C
        e.left = try substExpr(x, e.left);
        e.right = try substExpr(x, e.right);
        if (e.useXSelect()) {
            try substSelect(x, e.x.select, true);
        } else {
            try substExprList(x, e.x.list);
        }
        if (e.flags.WinFunc) {
            const win = e.y.win.?;
            win.filter = try substExpr(x, win.filter);
            try substExprList(x, win.partition);
            try substExprList(x, win.order_by);
        }
    }
    return e;
}

/// Port of substExprList().
fn substExprList(x: *SubstContext, list: ?*ExprList) Oom!void {
    const l = list orelse return;
    for (l.slice()) |*item| item.expr = try substExpr(x, item.expr);
}

/// Port of substSelect(): substExpr() over the expressions of `s_arg`, its
/// FROM-clause subqueries, and with `do_prior` its compound parts.
fn substSelect(x: *SubstContext, s_arg: ?*Select, do_prior: bool) Oom!void {
    var s = s_arg orelse return;
    x.n_sel_depth += 1;
    while (true) {
        try substExprList(x, s.e_list);
        try substExprList(x, s.group_by);
        try substExprList(x, s.order_by);
        s.having = try substExpr(x, s.having);
        s.where = try substExpr(x, s.where);
        for (s.src.?.slice()) |*item| {
            if (item.fg.is_subquery) try substSelect(x, item.u4.subq.?.select, true);
            if (item.fg.is_tab_func) try substExprList(x, item.u1.func_arg);
        }
        if (!do_prior) break;
        s = s.prior orelse break;
    }
    x.n_sel_depth -= 1;
}

fn recomputeColumnsUsedExpr(w: *Walker, e: *Expr) WRC {
    if (e.op != TK.COLUMN) return WRC.Continue;
    const item = w.u.src_item;
    if (item.i_cursor != e.i_table) return WRC.Continue;
    if (e.i_column < 0) return WRC.Continue;
    item.col_used |= resolve.exprColUsed(e);
    return WRC.Continue;
}

/// Port of recomputeColumnsUsed(): recompute `item.col_used` from the
/// whole of `s`.
fn recomputeColumnsUsed(s: *Select, item: *SrcItem) void {
    if (item.s_tab == null) return;
    var w: Walker = .{
        .expr_callback = recomputeColumnsUsedExpr,
        .select_callback = walker.selectWalkNoop,
        .u = .{ .src_item = item },
    };
    item.col_used = 0;
    _ = walker.walkSelect(&w, s);
}

/// Port of srclistRenumberCursors(): give each term of `src` but
/// `i_except` (and of its subqueries, recursively) a new cursor, noting
/// csr_map[old+1] = new. csr_map[0] is the size of the map.
fn srclistRenumberCursors(p: *Parse, csr_map: []i32, src: *SrcList, i_except: i32) void {
    for (src.slice(), 0..) |*item, i| {
        if (@as(i32, @intCast(i)) == i_except) continue;
        std.debug.assert(item.i_cursor < csr_map[0]);
        const k: usize = @intCast(item.i_cursor + 1);
        if (!item.fg.is_recursive or csr_map[k] == 0) {
            csr_map[k] = p.newCursor().int();
        }
        item.i_cursor = csr_map[k];
        if (item.fg.is_subquery) {
            var it: ?*Select = item.u4.subq.?.select;
            while (it) |sub| : (it = sub.prior) srclistRenumberCursors(p, csr_map, sub.src.?, -1);
        }
    }
}

/// Port of renumberCursorDoMapping().
fn renumberCursorDoMapping(w: *Walker, cursor: *i32) void {
    const csr_map = w.u.ai_col;
    const i_csr = cursor.*;
    if (i_csr < -1) return;
    if (i_csr < csr_map[0] and csr_map[@intCast(i_csr + 1)] > 0) cursor.* = csr_map[@intCast(i_csr + 1)];
}

/// Port of renumberCursorsCb().
fn renumberCursorsCb(w: *Walker, e: *Expr) WRC {
    if (e.op == TK.COLUMN or e.op == TK.IF_NULL_ROW) renumberCursorDoMapping(w, &e.i_table);
    if (e.flags.intersects(.{ .OuterON = true, .InnerON = true })) renumberCursorDoMapping(w, &e.w.join);
    return WRC.Continue;
}

/// Port of renumberCursors(): new cursors for the FROM clause of `s` but
/// term `i_except` (and its subqueries), with every reference updated.
/// `csr_map` is larger than any cursor of `s` and zero for every cursor
/// not in those FROM clauses.
fn renumberCursors(p: *Parse, s: *Select, i_except: i32, csr_map: []i32) void {
    srclistRenumberCursors(p, csr_map, s.src.?, i_except);
    var w: Walker = .{
        .expr_callback = renumberCursorsCb,
        .select_callback = walker.selectWalkNoop,
        .u = .{ .ai_col = csr_map.ptr },
    };
    _ = walker.walkSelect(&w, s);
}

/// Port of findLeftmostExprlist(): the result set of the leftmost SELECT
/// of a compound.
fn findLeftmostExprlist(sel_arg: *Select) *ExprList {
    var sel = sel_arg;
    while (sel.prior) |pr| sel = pr;
    return sel.e_list.?;
}

/// Port of compoundHasDifferentAffinities(): some result column has
/// different affinities in different arms of the compound.
fn compoundHasDifferentAffinities(s: *Select) bool {
    for (s.e_list.?.slice(), 0..) |item, ii| {
        const aff = expr_mod.affinity(item.expr.?);
        var it = s.prior;
        while (it) |sub1| : (it = sub1.prior) {
            if (expr_mod.affinity(sub1.e_list.?.at(ii).expr.?) != aff) return true;
        }
    }
    return false;
}

/// What the checks of flattenSubquery() leave to the flattening.
const FlattenPlan = struct {
    /// The subquery is the right operand of a LEFT JOIN.
    is_outer_join: bool = false,
    /// A UNION ALL subquery in a join: the copies of the outer query get
    /// new cursor numbers.
    renumber_cursors: bool = false,
};

/// The restrictions of flattenSubquery() from (13) on: null if the
/// FROM-clause subquery `i_from` of `s` cannot be flattened. Changes
/// nothing.
fn flattenCheck(p: *Parse, s: *Select, i_from: usize, is_agg: bool) ?FlattenPlan {
    const db = p.db;
    const src = s.src.?;
    const subitem = src.at(i_from);
    const sub = subitem.u4.subq.?.select;
    const sub_src = sub.src.?;

    if (sub.limit != null and s.limit != null) return null; // (13)
    if (sub.limit != null and sub.limit.?.right != null) return null; // (14)
    if (s.sel_flags.Compound and sub.limit != null) return null; // (15)
    if (sub_src.len() == 0) return null; // (7)
    if (sub.sel_flags.Distinct) return null; // (4)
    if (sub.limit != null and (src.len() > 1 or is_agg)) return null; // (8) (9)
    if (s.order_by != null and sub.order_by != null) return null; // (11)
    if (is_agg and sub.order_by != null) return null; // (16)
    if (sub.limit != null and s.where != null) return null; // (19)
    if (sub.limit != null and s.sel_flags.Distinct) return null; // (21)
    if (sub.sel_flags.Recursive) return null; // (22)

    // The right operand of a LEFT JOIN may not be a join itself: "t1 LEFT
    // JOIN (t2 JOIN t3)" is not "(t1 LEFT JOIN t2) JOIN t3".
    var plan: FlattenPlan = .{};
    if (subitem.fg.jointype.intersects(.{ .OUTER = true, .LTORJ = true })) {
        if (sub_src.len() > 1 or // (3a)
            s.sel_flags.Distinct or // (3d)
            subitem.fg.jointype.RIGHT) // (26)
        {
            return null;
        }
        plan.is_outer_join = true;
    }

    if (i_from > 0 and sub_src.at(0).fg.jointype.LTORJ) return null; // (27a)

    // (17): a compound subquery is a UNION ALL of simple non-aggregate,
    // non-DISTINCT queries.
    if (sub.prior != null) {
        if (sub.order_by != null) return null; // (20)
        if (is_agg or s.sel_flags.Distinct or plan.is_outer_join) return null; // (17d1) (17d2) (17f)
        var it: ?*Select = sub;
        while (it) |sub1| : (it = sub1.prior) {
            if (sub1.sel_flags.intersects(.{ .Distinct = true, .Aggregate = true }) or // (17b)
                (sub1.prior != null and sub1.op != TK.ALL) or // (17a)
                sub1.src.?.len() < 1 or // (17c)
                sub1.win != null) // (17e)
            {
                return null;
            }
            // Else JT_LTORJ would be lost on the left tables of the RIGHT
            // JOIN being flattened.
            if (i_from > 0 and sub1.src.?.at(0).fg.jointype.LTORJ) return null; // (17g) (27b)
        }

        // (18)
        if (s.order_by) |ob| for (ob.slice()) |item| {
            if (item.u.x.order_by_col == 0) return null;
        };

        if (s.sel_flags.Recursive) return null; // (23)
        if (compoundHasDifferentAffinities(sub)) return null; // (17h)

        if (src.len() > 1) {
            if (p.n_select > 500) return null;
            if (db.optDisabled(int.OPT.FlttnUnionAll)) return null;
            plan.renumber_cursors = true;
        }
    }
    return plan;
}

/// Port of flattenSubquery(): merge the FROM-clause subquery `i_from` of
/// `s` into `s`, as in
///
///     SELECT a FROM (SELECT x+y AS a FROM t1 WHERE z<100) WHERE a>5
///  -> SELECT x+y AS a FROM t1 WHERE z<100 AND a>5
///
/// when the restrictions numbered as in select.c allow it. A UNION ALL
/// subquery makes `s` a compound with one copy of `s` per arm. Returns
/// true if flattened. `is_agg` tells whether `s` is an aggregate.
fn flattenSubquery(p: *Parse, s: *Select, i_from: usize, is_agg: bool) Oom!bool {
    const db = p.db;
    std.debug.assert(s.prior == null);
    if (db.optDisabled(int.OPT.QueryFlattener)) return false;
    var src = s.src.?;
    const subitem = src.at(i_from);
    const i_parent = subitem.i_cursor;
    const sub = subitem.u4.subq.?.select;

    if (s.win != null or sub.win != null) return false; // (25)

    // xqlite: a LATERAL subquery whose FROM has a subquery or a function
    // (which may name the terms before it, and would be coded before the
    // loops of those terms once a term of the outer query).
    if (subitem.fg.xq_lateral and subitem.fg.is_correlated) {
        var arm: ?*Select = sub;
        while (arm) |x| : (arm = x.prior) {
            if (x.src) |l| for (l.slice()) |*it| if (it.fg.is_subquery or it.fg.is_tab_func) return false;
        }
    }
    // xqlite: a term a LATERAL subquery names passes that on to the terms
    // it may be flattened into (the subquery's names then name them).
    if (subitem.fg.xq_lateral_ref) {
        var arm: ?*Select = sub;
        while (arm) |x| : (arm = x.prior) {
            if (x.src) |l| for (l.slice()) |*it| {
                it.fg.xq_lateral_ref = true;
            };
        }
    }
    const plan = flattenCheck(p, s, i_from, is_agg) orelse return false;

    // Flattening is permitted.
    const is_outer_join = plan.is_outer_join;
    // New cursor numbers for the copies of the outer query.
    const csr_map: ?[]i32 = if (plan.renumber_cursors) blk: {
        const map = try p.arena.alloc(i32, @intCast(p.n_tab + 1));
        @memset(map, 0);
        map[0] = p.n_tab;
        break :blk map;
    } else null;

    // Authorize the subquery.
    const saved_auth_context = p.auth_context;
    p.auth_context = if (subitem.name) |n| n.ptr else null;
    _ = auth.check(p, auth.Code.SELECT, null, null, null);
    p.auth_context = saved_auth_context;

    const sub1 = build.subqueryDetach(subitem);
    subitem.name = null;
    subitem.alias = null;

    // Compound-subquery flattening: N-1 copies of the outer query, without
    // ORDER BY, LIMIT or OFFSET, are joined to its left by UNION ALL, one
    // for each arm of the subquery:
    //
    //     SELECT a+1 FROM (SELECT x FROM tab UNION ALL SELECT y FROM tab)
    //     WHERE a!=5 ORDER BY 1
    //  -> SELECT x+1 FROM tab WHERE x+1!=5
    //     UNION ALL SELECT y+1 FROM tab WHERE y+1!=5 ORDER BY 1
    var arm = sub.prior;
    while (arm) |a| : (arm = a.prior) {
        const order_by = s.order_by;
        const limit = s.limit;
        const prior = s.prior;
        const item_tab = subitem.s_tab;
        subitem.s_tab = null;
        s.order_by = null;
        s.prior = null;
        s.limit = null;
        const new = try expr_mod.selectDup(p.arena, s);
        s.limit = limit;
        s.order_by = order_by;
        s.op = TK.ALL;
        subitem.s_tab = item_tab;
        if (new) |n| {
            p.n_select += 1;
            n.sel_id = @intCast(p.n_select);
            if (csr_map) |m| renumberCursors(p, n, @intCast(i_from), m);
            n.prior = prior;
            if (prior) |pr| pr.next = n;
            n.next = s;
            s.prior = n;
        } else {
            s.prior = prior;
        }
    }

    // Drop the Table of the subquery. There may still be Expr.y.tab
    // references to it (ticket #3346), but its reference is held by
    // p.tab_refs (or it lives in the arena) until the statement is done.
    subitem.s_tab = null;

    // Once per arm of a compound flattening (else once): move the FROM
    // terms of the subquery into the outer query, and substitute the
    // subquery's result expressions for the references to cursor
    // i_parent, which is never used again.
    var sub_it: ?*Select = sub1;
    var parent_it: ?*Select = s;
    while (parent_it) |parent| : ({
        parent_it = parent.prior;
        sub_it = sub_it.?.prior;
    }) {
        const sx = sub_it.?;
        const jointype = parent.src.?.at(i_from).fg.jointype;
        const sub_src = sx.src.?;
        const n_sub_src = sub_src.len();
        src = parent.src.?;

        // The subquery takes one slot of the outer FROM clause; make room
        // for all of its terms.
        if (n_sub_src > 1) {
            src = (try build.srcListEnlarge(p, src, n_sub_src - 1, i_from + 1)) orelse break;
            parent.src = src;
        }

        const i_new_parent = sub_src.at(0).i_cursor;
        for (0..n_sub_src) |i| {
            const item = src.at(i + i_from);
            item.* = sub_src.at(i).*;
            if (jointype.LTORJ) item.fg.jointype.LTORJ = true;
            sub_src.at(i).* = .{};
        }
        src.at(i_from).fg.jointype = src.at(i_from).fg.jointype.with(jointype);

        if (sx.order_by) |ob| {
            // Its iOrderByCol values refer to the subquery's result set,
            // not the parent's (ticket [d11a6e908f]).
            for (ob.slice()) |*item| item.u.x.order_by_col = 0;
            std.debug.assert(parent.order_by == null);
            parent.order_by = ob;
            sx.order_by = null;
        }
        const where = sx.where;
        sx.where = null;
        if (is_outer_join) setJoinExpr(where, i_new_parent, .{ .OuterON = true });
        if (where) |w| {
            parent.where = if (parent.where) |pw| try expr_mod.pExpr(p, TK.AND, w, pw) else w;
        }
        if (!db.malloc_failed) {
            var x: SubstContext = .{
                .parse = p,
                .i_table = i_parent,
                .i_new_table = i_new_parent,
                .is_outer_join = is_outer_join,
                .n_sel_depth = 0,
                .e_list = sx.e_list.?,
                .c_list = findLeftmostExprlist(sx),
            };
            try substSelect(&x, parent, false);
        }

        // The result is a compound if either query was.
        if (sx.sel_flags.Compound) parent.sel_flags.Compound = true;

        // The limits of "SELECT ... FROM (SELECT ... LIMIT a OFFSET b)
        // LIMIT x OFFSET y" cannot be combined, if either is negative.
        if (sx.limit) |l| {
            parent.limit = l;
            sx.limit = null;
        }

        for (0..n_sub_src) |i| recomputeColumnsUsed(parent, src.at(i + i_from));
    }

    // The AggInfo entries must not refer to the abandoned subquery.
    var w = expr_mod.aggInfoPersistWalker(p);
    _ = walker.walkSelect(&w, sub1);
    return true;
}

/// WhereConst: the columns fixed to a constant by WHERE terms of the form
/// COLUMN=VALUE, for propagateConstants().
pub const WhereConst = struct {
    parse: *Parse,
    /// Number of COLUMN=CONSTANT terms.
    n_const: usize = 0,
    /// Number of times a constant was propagated.
    n_chng: i32 = 0,
    /// A column of `exprs` has affinity BLOB.
    has_aff_blob: bool = false,
    /// The ON terms not considered: EP_OuterON, or EP_InnerON|EP_OuterON.
    exclude_on: EP = .{},
    /// [i*2] is the COLUMN and [i*2+1] the VALUE.
    exprs: std.ArrayList(*Expr) = .empty,
};

/// Port of constInsert(): note that `column` is `value` by `e`, unless
/// `value` has an affinity, the comparison is not BINARY, `value` might
/// return a subtype, or `column` is already noted. `value` is constant.
fn constInsert(c: *WhereConst, column: *Expr, value: *Expr, e: *Expr) Oom!void {
    std.debug.assert(column.op == TK.COLUMN);
    if (column.flags.FixedCol) return;
    if (expr_mod.affinity(value) != 0) return;
    if (!serial.isBinary(expr_mod.compareCollSeq(c.parse, e))) return;
    if (ec.canReturnSubtype(c.parse, value)) return;

    // Each column only once (ticket [cf5ed20f]).
    for (0..c.n_const) |i| {
        const e2 = c.exprs.items[i * 2];
        if (e2.i_table == column.i_table and e2.i_column == column.i_column) return;
    }
    if (expr_mod.affinity(column) <= Aff.blob) c.has_aff_blob = true;

    try c.exprs.appendSlice(c.parse.arena, &.{ column, value });
    c.n_const += 1;
}

/// Port of findConstInWhere(): constInsert() each COLUMN=VALUE or
/// VALUE=COLUMN term, with a constant VALUE, of the AND-connected terms
/// of `e_arg`.
fn findConstInWhere(c: *WhereConst, e_arg: ?*Expr) Oom!void {
    const e = e_arg orelse return;
    if (e.flags.intersects(c.exclude_on)) return;
    if (e.op == TK.AND) {
        try findConstInWhere(c, e.right);
        try findConstInWhere(c, e.left);
        return;
    }
    if (e.op != TK.EQ) return;
    const right = e.right.?;
    const left = e.left.?;
    if (right.op == TK.COLUMN and expr_mod.isConstant(c.parse, left)) try constInsert(c, right, left, e);
    if (left.op == TK.COLUMN and expr_mod.isConstant(c.parse, right)) try constInsert(c, left, right, e);
}

/// Port of propagateConstantExprRewriteOne(): if `e` is one of the
/// columns of `c`, tag it EP_FixedCol and hang a copy of its value off
/// its left. Not for a BLOB column if `ignore_aff_blob`.
fn propagateConstantExprRewriteOne(c: *WhereConst, e: *Expr, ignore_aff_blob: bool) WRC {
    if (c.parse.db.malloc_failed) return WRC.Prune;
    if (e.op != TK.COLUMN) return WRC.Continue;
    if (e.flags.intersects(c.exclude_on.with(.{ .FixedCol = true }))) return WRC.Continue;
    for (0..c.n_const) |i| {
        const column = c.exprs.items[i * 2];
        if (column == e) continue;
        if (column.i_table != e.i_table) continue;
        if (column.i_column != e.i_column) continue;
        if (ignore_aff_blob and expr_mod.affinity(column) <= Aff.blob) break;
        c.n_chng += 1;
        e.flags.Leaf = false;
        e.flags.FixedCol = true;
        std.debug.assert(e.left == null);
        e.left = expr_mod.exprDup(c.parse.arena, c.exprs.items[i * 2 + 1]) catch {
            oom(c.parse);
            return WRC.Prune;
        };
        break;
    }
    return WRC.Prune;
}

/// Port of propagateConstantExprRewrite(): substitute the constants of
/// `w.u` for `e`, a column, or for the column operands of `e`, a
/// comparison (=, <, <=, >, >=, IS) whose left operand is not TEXT.
fn propagateConstantExprRewrite(w: *Walker, e: *Expr) WRC {
    const c = w.u.where_const;
    if (c.has_aff_blob) {
        if ((e.op >= TK.EQ and e.op <= TK.GE) or e.op == TK.IS) {
            _ = propagateConstantExprRewriteOne(c, e.left.?, false);
            if (c.parse.db.malloc_failed) return WRC.Prune;
            if (expr_mod.affinity(e.left.?) != Aff.text) _ = propagateConstantExprRewriteOne(c, e.right.?, false);
        }
    }
    return propagateConstantExprRewriteOne(c, e, c.has_aff_blob);
}

/// Port of propagateConstants(): the WHERE-clause constant propagation
/// optimization. Each top-level AND-connected COLUMN=CONSTANT term (not
/// of an OUTER JOIN's ON clause) fixes every other use of COLUMN in the
/// WHERE clause to CONSTANT:
///
///     SELECT * FROM t1, t2, t3 WHERE t1.a=39 AND t2.b=t1.a AND t3.c=t2.b
///  -> SELECT * FROM t1, t2, t3 WHERE t1.a=39 AND t2.b=39 AND t3.c=39
///
/// Because of affinities, the column is not replaced but tagged
/// EP_FixedCol with the constant on its left, which the code generator
/// uses instead of the column; and only with BINARY comparisons. For a
/// BLOB column the constant is only used by comparison operators, which
/// apply the right conversions ("x=10 AND x LIKE 10" must not become
/// "10 LIKE 10" for x='10.0'). Returns the number of changes.
fn propagateConstants(p: *Parse, s: *Select) Oom!i32 {
    var x: WhereConst = .{ .parse = p };
    var n_chng: i32 = 0;
    while (true) {
        x.n_const = 0;
        x.n_chng = 0;
        x.exprs.clearRetainingCapacity();
        x.has_aff_blob = false;
        const src = s.src.?;
        // No propagation into any ON clause if there is a RIGHT JOIN,
        // else none into the ON clause of a LEFT JOIN.
        x.exclude_on = if (src.len() > 0 and src.at(0).fg.jointype.LTORJ) .{ .InnerON = true, .OuterON = true } else .{ .OuterON = true };
        try findConstInWhere(&x, s.where);
        if (x.n_const != 0) {
            var w: Walker = .{
                .parse = p,
                .expr_callback = propagateConstantExprRewrite,
                .select_callback = walker.selectWalkNoop,
                .u = .{ .where_const = &x },
            };
            _ = walker.walkExpr(&w, s.where);
            n_chng += x.n_chng;
        }
        if (x.n_chng == 0) break;
    }
    return n_chng;
}

/// Port of pushDownWindowCheck(): `e` may be pushed down into `subq`,
/// which has window functions, as it only uses constants and the
/// PARTITION BY terms (filtering out whole partitions is safe).
fn pushDownWindowCheck(p: *Parse, subq: *Select, e: *Expr) bool {
    std.debug.assert(!subq.sel_flags.MultiPart and subq.prior == null);
    return expr_mod.isConstantOrGroupBy(p, e, subq.win.?.partition.?);
}

/// Port of pushDownWhereTerms(): the WHERE-clause push-down optimization.
/// Copy the terms of `where_arg` that only constrain the FROM-clause
/// subquery `i_src` of `src_list` into `subq`'s WHERE (or HAVING) clause:
///
///     SELECT * FROM (SELECT a AS x, c-d AS y FROM t1) WHERE x=5 AND y=10
///  -> SELECT * FROM (SELECT a AS x, c-d AS y FROM t1 WHERE a=5 AND c-d=10)
///     WHERE x=5 AND y=10
///
/// subject to the restrictions numbered as in select.c. Returns the
/// number of terms copied.
fn pushDownWhereTerms(p: *Parse, subq_arg: *Select, where_arg: ?*Expr, src_list: *SrcList, i_src: usize) Oom!i32 {
    var subq = subq_arg;
    var where = where_arg orelse return 0;
    const src = src_list.at(i_src);
    var n_chng: i32 = 0;
    if (subq.sel_flags.intersects(.{ .Recursive = true, .MultiPart = true })) return 0; // (2) (11)
    if (src.fg.jointype.intersects(.{ .LTORJ = true, .RIGHT = true })) return 0; // (10)

    if (subq.prior != null) {
        var not_union_all = false;
        var it: ?*Select = subq;
        while (it) |sel| : (it = sel.prior) {
            if (sel.op != TK.ALL and sel.op != TK.SELECT) not_union_all = true;
            if (sel.win != null) return 0; // (6b)
        }
        if (not_union_all) {
            // With UNION, INTERSECT or EXCEPT, every result column must be
            // BINARY.
            it = subq;
            while (it) |sel| : (it = sel.prior) {
                for (sel.e_list.?.slice()) |item| {
                    if (!serial.isBinary(expr_mod.collSeq(p, item.expr))) return 0; // (8)
                }
            }
        }
    } else if (subq.win) |win| {
        if (win.partition == null) return 0;
    }

    if (subq.limit != null) return 0; // (3)
    while (where.op == TK.AND) {
        n_chng += try pushDownWhereTerms(p, subq, where.right, src_list, i_src);
        where = where.left.?;
    }

    // Restrictions (4), (5) and (9) are checked by isSingleTableConstraint().
    if (expr_mod.isSingleTableConstraint(where, src_list, i_src, true)) {
        n_chng += 1;
        subq.sel_flags.PushDown = true;
        while (true) {
            var new = (try expr_mod.exprDup(p.arena, where)).?;
            unsetJoinExpr(new, -1, true);
            var x: SubstContext = .{
                .parse = p,
                .i_table = src.i_cursor,
                .i_new_table = src.i_cursor,
                .is_outer_join = false,
                .n_sel_depth = 0,
                .e_list = subq.e_list.?,
                .c_list = findLeftmostExprlist(subq),
            };
            new = (try substExpr(&x, new)).?;
            if (p.n_err == 0 and new.op == TK.IN and new.useXSelect()) {
                new.x.select.?.sel_flags.ClonedRhsIn = true;
                where.x.select.?.sel_flags.ClonedRhsIn = true;
            }
            if (subq.win != null and !pushDownWindowCheck(p, subq, new)) {
                // Restriction (6c).
                n_chng -= 1;
                break;
            }
            if (subq.sel_flags.Aggregate) {
                subq.having = try expr_mod.exprAnd(p, subq.having, new);
            } else {
                subq.where = try expr_mod.exprAnd(p, subq.where, new);
            }
            subq = subq.prior orelse break;
        }
    }
    return n_chng;
}

/// Port of disableUnusedSubqueryResultColumns(): turn the result columns
/// of the FROM-clause subquery `item` that are never used into NULLs.
/// Returns the number of columns changed.
fn disableUnusedSubqueryResultColumns(item: *SrcItem) i32 {
    if (item.fg.is_correlated or item.fg.is_cte) return 0;
    const t = item.s_tab.?;
    const sub = item.u4.subq.?.select;
    std.debug.assert(sub.e_list.?.len() == t.cols.len);
    var it: ?*Select = sub;
    while (it) |x| : (it = x.prior) {
        if (x.sel_flags.intersects(.{ .Distinct = true, .Aggregate = true })) return 0;
        // Only UNION ALL compounds.
        if (x.prior != null and x.op != TK.ALL) return 0;
        if (x.win != null) return 0;
    }
    var col_used = item.col_used;
    if (sub.order_by) |ob| for (ob.slice()) |o| {
        var i_col = o.u.x.order_by_col;
        if (i_col > 0) {
            i_col -= 1;
            col_used |= @as(int.Bitmask, 1) << @intCast(if (i_col >= int.bms) int.bms - 1 else i_col);
        }
    };
    var n_chng: i32 = 0;
    for (0..t.cols.len) |j| {
        const m: int.Bitmask = if (j < int.bms - 1) @as(int.Bitmask, 1) << @intCast(j) else @as(int.Bitmask, 1) << (int.bms - 1);
        if (m & col_used != 0) continue;
        it = sub;
        while (it) |x| : (it = x.prior) {
            const y = x.e_list.?.at(j).expr.?;
            if (y.op == TK.NULL) continue;
            y.op = TK.NULL;
            y.flags.clear(.{ .Skip = true, .Unlikely = true });
            x.sel_flags.PushDown = true;
            n_chng += 1;
        }
    }
    return n_chng;
}

/// Port of isSimpleCount(): the table of "SELECT count(*) FROM <tbl>", or
/// null.
fn isSimpleCount(s: *Select, agg: *AggInfo) ?*Table {
    std.debug.assert(s.group_by == null);
    if (s.where != null or s.e_list.?.len() != 1 or s.src.?.len() != 1 or
        s.src.?.at(0).fg.is_subquery or agg.funcs.items.len != 1 or s.having != null)
    {
        return null;
    }
    const t = s.src.?.at(0).s_tab.?;
    if (!t.isOrdinary()) return null;
    const e = s.e_list.?.at(0).expr.?;
    if (e.op != TK.AGG_FUNCTION) return null;
    if (e.agg_info != agg) return null;
    if (!agg.funcs.items[0].func.?.func_flags.COUNT) return null;
    if (e.flags.intersects(.{ .Distinct = true, .WinFunc = true })) return null;
    return t;
}

/// Port of sqlite3IndexedByLookup(): find the index of INDEXED BY.
pub fn indexedByLookup(p: *Parse, from: *SrcItem) bool {
    const t = from.s_tab.?;
    const name = from.u1.indexed_by.?;
    var idx = t.index;
    while (idx) |ix| : (idx = ix.next) {
        if (ctype.eqlNoCase(ix.name, name)) break;
    }
    const found = idx orelse {
        util.errorMsgState(p, null, .of("42704"), "no such index: {s}", .{name});
        p.check_schema = true;
        return true;
    };
    from.u2 = .{ .ib_index = found };
    return false;
}

/// Port of convertCompoundSelectToSubquery(): a compound (other than
/// UNION ALL) with a COLLATE in its ORDER BY becomes "SELECT * FROM
/// (compound) ORDER BY ...", as the merge needs the result columns'
/// collations.
fn convertCompoundSelectToSubquery(w: *Walker, s: *Select) WRC {
    return convertCompoundSelectToSubqueryImpl(w, s) catch {
        oom(w.parse.?);
        return WRC.Abort;
    };
}

fn convertCompoundSelectToSubqueryImpl(w: *Walker, s: *Select) Oom!WRC {
    if (s.prior == null) return WRC.Continue;
    const order_by = s.order_by orelse return WRC.Continue;
    var x: ?*Select = s;
    while (x) |xs| {
        if (xs.op != TK.ALL and xs.op != TK.SELECT) break;
        x = xs.prior;
    }
    if (x == null) return WRC.Continue;
    // Already matched to result columns (a window rewrite).
    if (order_by.at(0).u.x.order_by_col != 0) return WRC.Continue;
    var i = order_by.len();
    while (i > 0) {
        i -= 1;
        if (order_by.at(i).expr.?.flags.Collate) break;
    } else return WRC.Continue;

    const p = w.parse.?;
    // Blank, as C's zeroed allocation: srcListAppendFromTerm() reads its
    // flags (SF_NestedFrom) before the copy below.
    const new = try p.arena.create(Select);
    new.* = .{};
    const new_src = (try build.srcListAppendFromTerm(p, null, null, null, .{}, new, null)) orelse return WRC.Abort;
    if (p.n_err != 0) return WRC.Abort;
    new.* = s.*;
    s.src = new_src;
    s.e_list = try expr_mod.listAppend(p, null, try expr_mod.expr(p.arena, TK.ASTERISK, null));
    s.op = TK.SELECT;
    s.where = null;
    new.group_by = null;
    new.having = null;
    new.order_by = null;
    s.prior = null;
    s.next = null;
    s.with = null;
    s.win_defn = null;
    s.sel_flags.Compound = false;
    s.sel_flags.Converted = true;
    new.prior.?.next = new;
    new.limit = null;
    return WRC.Continue;
}

/// Port of cannotBeFunction(): a table-valued function where a plain
/// table is needed is an error.
fn cannotBeFunction(p: *Parse, from: *SrcItem) bool {
    if (from.fg.is_tab_func) {
        util.errorMsg(p, "'{s}' is not a function", .{from.name.?});
        return true;
    }
    return false;
}

/// Port of searchWith(): the CTE the FROM term `item` names, in the WITH
/// clauses in scope, with its WITH clause in `context`.
fn searchWith(with_arg: ?*With, item: *SrcItem, context: *?*With) ?*int.Cte {
    const name = item.name.?;
    var w = with_arg;
    while (w) |x| : (w = x.outer) {
        for (x.ctes.items) |*c| {
            if (ctype.eqlNoCase(name, c.name orelse "")) {
                context.* = x;
                return c;
            }
        }
        if (x.view) break;
    }
    return null;
}

/// What resolveFromTermToCte() found.
const CteResolve = enum {
    /// The term does not name a CTE in scope.
    not_cte,
    /// The term is the CTE's subquery now.
    cte,
    /// An error, left in the Parse.
    failed,
};

/// Port of resolveFromTermToCte(): if `from` names a CTE in scope, give
/// it the CTE's subquery and a table for its result.
fn resolveFromTermToCte(p: *Parse, w: *Walker, from: *SrcItem) Oom!CteResolve {
    const db = p.db;
    if (p.with == null) return .not_cte;
    if (p.n_err != 0) return .not_cte;
    // A schema qualifier rules out a CTE, as does fg.not_cte.
    if (!from.fg.fixed_schema and from.u4.database != null) return .not_cte;
    if (from.fg.not_cte) return .not_cte;
    var with: ?*With = null;
    const cte = searchWith(p.with, from, &with) orelse return .not_cte;

    // An illegal recursive reference.
    if (cte.cte_err) |err| {
        if (std.mem.eql(u8, err, "circular reference: %s")) {
            util.errorMsg(p, "circular reference: {s}", .{cte.name.?});
        } else if (std.mem.eql(u8, err, "multiple recursive references: %s")) {
            util.errorMsg(p, "multiple recursive references: {s}", .{cte.name.?});
        } else {
            util.errorMsg(p, "recursive reference in a subquery: {s}", .{cte.name.?});
        }
        return .failed;
    }
    if (cannotBeFunction(p, from)) return .failed;

    const t = try p.arena.create(Table);
    var cte_use = cte.use;
    if (cte_use == null) {
        const u = try p.arena.create(int.CteUse);
        u.* = .{ .e_m10d = cte.e_m10d };
        cte.use = u;
        cte_use = u;
    }
    from.s_tab = t;
    t.* = .{
        .name = try p.arena.dupeSentinel(u8, cte.name.?, 0),
        .n_row_log_est = 200,
        .tab_flags = .{ .Ephemeral = true, .NoVisibleRowid = true },
    };
    try build.srcItemAttachSubquery(p, from, (try expr_mod.selectDup(p.arena, cte.select)).?);
    if (db.malloc_failed) return .failed;
    const sel = from.u4.subq.?.select;
    sel.sel_flags.CopyCte = true;
    if (from.fg.is_indexed_by) {
        util.errorMsgState(p, null, .of("42704"), "no such index: \"{s}\"", .{from.u1.indexed_by.?});
        return .failed;
    }
    from.fg.is_cte = true;
    from.u2 = .{ .cte_use = cte_use };
    cte_use.?.n_use += 1;

    // Is it recursive?
    var rec_term = sel;
    const may_recursive = sel.op == TK.ALL or sel.op == TK.UNION;
    var i_rec_tab: i32 = -1;
    while (may_recursive and rec_term.op == sel.op) {
        for (rec_term.src.?.slice()) |*item| {
            if (item.name != null and !item.fg.had_schema and !item.fg.is_subquery and
                (item.fg.fixed_schema or item.u4.database == null) and
                ctype.eqlNoCase(item.name.?, cte.name.?))
            {
                item.s_tab = t;
                build.tableRef(p, t);
                item.fg.is_recursive = true;
                if (rec_term.sel_flags.Recursive) {
                    util.errorMsg(p, "multiple references to recursive table: {s}", .{cte.name.?});
                    return .failed;
                }
                rec_term.sel_flags.Recursive = true;
                if (i_rec_tab < 0) {
                    i_rec_tab = p.newCursor().int();
                }
                item.i_cursor = i_rec_tab;
            }
        }
        if (!rec_term.sel_flags.Recursive) break;
        rec_term = rec_term.prior.?;
    }
    var recursive = sel;
    while (recursive.sel_flags.Recursive and recursive != rec_term) : (recursive = recursive.prior.?) {
        for (recursive.src.?.slice()) |*item| if (item.fg.is_recursive and item.s_tab == t) {
            item.xq_anchor = rec_term;
        };
    }

    if (p.n_tab >= db.limit(.expr_depth)) {
        // Nested CTEs must not make an exponential number of cursors.
        p.n_nest_sel = p.n_tab;
    }
    p.n_nest_sel += 1;
    if (checkSubqueryNestingDepth(p)) return .failed;
    cte.cte_err = "circular reference: %s";
    const saved_with = p.with;
    p.with = with;
    if (sel.sel_flags.Recursive) {
        rec_term.with = sel.with;
        const rc = walker.walkSelect(w, rec_term);
        rec_term.with = null;
        if (rc != .Continue) {
            p.with = saved_with;
            return .failed;
        }
    } else if (walker.walkSelect(w, sel) != .Continue) {
        p.with = saved_with;
        return .failed;
    }
    p.with = with;
    p.n_nest_sel -= 1;

    var left = sel;
    while (left.prior) |pr| left = pr;
    var e_list = left.e_list;
    if (cte.cols) |cols| {
        if (e_list != null and e_list.?.len() != cols.len()) {
            util.errorMsg(p, "table {s} has {d} values for {d} columns", .{ cte.name.?, e_list.?.len(), cols.len() });
            p.with = saved_with;
            return .failed;
        }
        e_list = cols;
    }

    t.cols = try columnsFromExprList(p, p.arena, e_list);
    t.n_nv_col = @intCast(t.cols.len);
    if (may_recursive) {
        cte.cte_err = if (sel.sel_flags.Recursive)
            "multiple recursive references: %s"
        else
            "recursive reference in a subquery: %s";
        _ = walker.walkSelect(w, sel);
    }
    cte.cte_err = null;
    p.with = saved_with;
    return .cte;
}

/// Port of sqlite3SelectPopWith(): pop the WITH clause of `s` (the
/// leftmost term of a compound) off the stack.
pub fn selectPopWith(w: *Walker, s: *Select) void {
    const p = w.parse.?;
    if (p.with != null and s.prior == null) {
        if (findRightmost(s).with) |with| p.with = with.outer;
    }
}

/// Port of sqlite3ExpandSubquery(): the table describing the result of
/// the FROM-clause subquery `from`.
pub fn expandSubquery(p: *Parse, from: *SrcItem) Oom!bool {
    var sel = from.u4.subq.?.select;
    const t = try p.arena.create(Table);
    from.s_tab = t;
    const name = if (from.alias) |a| try p.arena.dupeSentinel(u8, a, 0) else try build.mprintf(p, "%!S", &.{.{ .src_item = from }});
    while (sel.prior) |pr| sel = pr;
    t.* = .{
        .name = name,
        .n_row_log_est = 200,
        .e_tab_type = .view,
        .tab_flags = .{ .Ephemeral = true, .NoVisibleRowid = true },
        // A view's union member, as its type says (C's zeroed u.view:
        // pSelect NULL), so a reader of u.view finds it active.
        .u = .{ .view = .{} },
    };
    t.cols = try columnsFromExprList(p, p.arena, sel.e_list);
    t.n_nv_col = @intCast(t.cols.len);
    // xqlite: the result columns the IR's lowering hides (tree.Core.hidden).
    if (sel.xq_hidden > 0) {
        const n = @min(t.cols.len, sel.xq_hidden);
        for (t.cols[t.cols.len - n ..]) |*c| c.col_flags.HIDDEN = true;
        t.tab_flags.HasHidden = true;
    }
    return p.n_err != 0;
}

/// Port of inAnyUsingClause(): `name` is in a USING clause of one of the
/// `n` terms after `base` of `src`.
fn inAnyUsingClause(name: []const u8, src: *SrcList, base: usize, n: usize) bool {
    for (src.slice()[base + 1 .. base + 1 + n]) |*item| {
        if (!item.fg.is_using) continue;
        const using = item.u3.using orelse continue;
        if (build.idListIndex(using, name) != null) return true;
    }
    return false;
}

/// Port of sqlite3SrcListAssignCursors() (build.c): give every FROM term
/// (and those of subqueries) a cursor.
pub fn srcListAssignCursors(p: *Parse, list: ?*SrcList) void {
    const l = list orelse return;
    for (l.slice()) |*item| {
        if (item.i_cursor >= 0) continue;
        item.i_cursor = p.newCursor().int();
        if (item.fg.is_subquery) srcListAssignCursors(p, item.u4.subq.?.select.src);
    }
}

/// Port of selectExpander(): assign cursors to the FROM terms and find
/// their tables (views and subqueries become subquery tables), apply the
/// joins, and expand "*" and "TABLE.*" in the result set.
fn selectExpander(w: *Walker, s: *Select) WRC {
    return selectExpanderImpl(w, s) catch {
        oom(w.parse.?);
        return WRC.Abort;
    };
}

fn selectExpanderImpl(w: *Walker, s: *Select) Oom!WRC {
    const p = w.parse.?;
    const db = p.db;
    const sel_flags = s.sel_flags;
    var elist_flags: EP = .{};

    s.sel_flags.Expanded = true;
    if (db.malloc_failed) return WRC.Abort;
    if (sel_flags.Expanded) return WRC.Prune;
    if (w.e_code != 0) {
        // Copied from a view: renumber.
        p.n_select += 1;
        s.sel_id = @intCast(p.n_select);
    }
    const tab_list = s.src.?;
    const e_list = s.e_list.?;
    if (p.with != null and s.sel_flags.View) {
        if (s.with == null) {
            const nw = try p.arena.create(With);
            nw.* = .{};
            s.with = nw;
        }
        s.with.?.view = true;
    }
    _ = withPush(p, s.with);

    srcListAssignCursors(p, tab_list);

    // Find the table of each FROM term.
    for (tab_list.slice()) |*from| {
        if (from.s_tab != null) continue;
        if (from.name == null) {
            // A subquery.
            const sel = from.u4.subq.?.select;
            if (walker.walkSelect(w, sel) != .Continue) return WRC.Abort;
            if (try expandSubquery(p, from)) return WRC.Abort;
        } else {
            const rc = try resolveFromTermToCte(p, w, from);
            if (rc == .failed) return WRC.Abort;
            if (rc == .not_cte) {
                // A table or view.
                const t = build.locateTableItem(p, 0, from) orelse return WRC.Abort;
                from.s_tab = t;
                if (t.n_tab_ref >= 0xffff) {
                    util.errorMsg(p, "too many references to \"{s}\": max 65535", .{t.name});
                    from.s_tab = null;
                    return WRC.Abort;
                }
                build.tableRef(p, t);
                if (t.e_tab_type != .vtab and cannotBeFunction(p, from)) return WRC.Abort;
                if (!t.isOrdinary()) {
                    const e_code_orig = w.e_code;
                    build.viewGetColumnNames(p, t) catch return WRC.Abort;
                    if (t.isView()) {
                        if (!db.flags.EnableView and t.schema != db.dbs.items[1].schema) {
                            util.errorMsg(p, "access to view \"{s}\" prohibited", .{t.name});
                        }
                        try build.srcItemAttachSubquery(p, from, (try expr_mod.selectDup(p.arena, t.u.view.select)).?);
                    } else if (t.isVirtual() and
                        (from.fg.from_ddl or p.prep_flags.from_ddl) and
                        t.u.vtab.p != null and
                        t.u.vtab.p.?.e_vtab_risk.unsafeInSchema(db.flags.TrustedSchema))
                    {
                        util.errorMsg(p, "unsafe use of virtual table \"{s}\"", .{t.name});
                    }
                    // Renumber the Select ids of the view's copy.
                    w.e_code = 1;
                    if (from.fg.is_subquery) _ = walker.walkSelect(w, from.u4.subq.?.select);
                    w.e_code = e_code_orig;
                }
            }
        }
        if (from.fg.is_indexed_by and indexedByLookup(p, from)) return WRC.Abort;
    }

    // NATURAL, ON and USING.
    if (p.n_err != 0) return WRC.Abort;
    processJoin(p, s) catch |err| switch (err) {
        error.ParseFailed => return WRC.Abort,
        error.OutOfMemory => |e| return e,
    };

    // Expand "*" and "TABLE.*".
    var k: usize = 0;
    while (k < e_list.len()) : (k += 1) {
        const e = e_list.at(k).expr.?;
        if (e.op == TK.ASTERISK) break;
        if (e.op == TK.DOT and e.right.?.op == TK.ASTERISK) break;
        elist_flags.set(e.flags);
    }
    if (k < e_list.len()) {
        var new: ?*ExprList = null;
        const flags = db.flags;
        const long_names = flags.FullColNames and !flags.ShortColNames;
        for (e_list.slice()) |*a| {
            const e = a.expr.?;
            elist_flags.set(e.flags);
            const right_ast = e.right;
            if (e.op != TK.ASTERISK and (e.op != TK.DOT or right_ast.?.op != TK.ASTERISK)) {
                // No expansion needed.
                new = try expr_mod.listAppend(p, new, e);
                new.?.last().e_name = a.e_name;
                new.?.last().fg.e_ename = a.fg.e_ename;
                continue;
            }
            // "*" or "TABLE.*".
            var table_seen = false;
            var tname: ?[]const u8 = null;
            var i_err_ofst: i32 = undefined;
            if (e.op == TK.DOT) {
                tname = e.left.?.token();
                i_err_ofst = e.right.?.w.ofst;
            } else {
                i_err_ofst = e.w.ofst;
            }
            for (tab_list.slice(), 0..) |*from, i| {
                const t = from.s_tab.?;
                const tab_name: []const u8 = from.alias orelse t.name;
                var nested_from: ?*ExprList = null;
                var schema_name: ?[]const u8 = null;
                if (db.malloc_failed) break;
                if (from.fg.is_nested_from) {
                    nested_from = from.u4.subq.?.select.e_list;
                } else {
                    if (tname) |tn| if (!ctype.eqlNoCase(tn, tab_name)) continue;
                    const i_db = prepare.schemaToIndex(db, t.schema);
                    schema_name = if (i_db >= 0) db.dbs.items[@intCast(i_db)].name else "*";
                }
                var using: ?*IdList = null;
                if (i + 1 < tab_list.len() and tab_list.at(i + 1).fg.is_using and sel_flags.NestedFrom) {
                    using = tab_list.at(i + 1).u3.using;
                    for (using.?.names.items) |uname| {
                        const r = try expr_mod.expr(p.arena, TK.ID, uname);
                        expr_mod.setErrorOffset(r, i_err_ofst);
                        new = try expr_mod.listAppend(p, new, r);
                        const x = new.?.last();
                        x.e_name = try std.fmt.allocPrintSentinel(p.arena, "..{s}", .{uname}, 0);
                        x.fg.e_ename = .tab;
                        x.fg.using_term = true;
                    }
                }

                var n_add = t.cols.len;
                if (!t.tab_flags.NoVisibleRowid and sel_flags.NestedFrom) n_add += 1;
                for (0..n_add) |j| {
                    var name: []const u8 = undefined;
                    if (j == t.cols.len) {
                        name = expr_mod.rowidAlias(t) orelse continue;
                    } else {
                        name = t.cols[j].name();
                        // Not the ENAME_ROWID columns of a nested FROM.
                        if (nested_from) |nf| if (nf.at(j).fg.e_ename == .rowid) continue;
                        if (tname != null and nested_from != null and !resolve.matchEName(nested_from.?.at(j), null, tname, null, null)) continue;
                        // Hidden columns unless SF_IncludeHidden.
                        if (!s.sel_flags.IncludeHidden and isHiddenColumn(&t.cols[j])) continue;
                        if (t.cols[j].col_flags.NOEXPAND and tname == null and !sel_flags.NestedFrom) continue;
                    }
                    table_seen = true;

                    if (i > 0 and tname == null and !sel_flags.NestedFrom) {
                        // A USING column comes from the left table only.
                        if (from.fg.is_using and build.idListIndex(from.u3.using.?, name) != null) continue;
                    }
                    const right = try expr_mod.expr(p.arena, TK.ID, name);
                    var ex: *Expr = undefined;
                    if ((tab_list.len() > 1 and (!from.fg.jointype.LTORJ or tname != null or
                        sel_flags.NestedFrom or !inAnyUsingClause(name, tab_list, i, tab_list.len() - i - 1))) or
                        p.inRenameObject())
                    {
                        var left = try expr_mod.expr(p.arena, TK.ID, tab_name);
                        ex = try expr_mod.pExpr(p, TK.DOT, left, right);
                        if (p.inRenameObject()) if (e.left) |el| @import("alter.zig").renameTokenRemap(p, left, el);
                        if (schema_name) |sn| {
                            left = try expr_mod.expr(p.arena, TK.ID, sn);
                            ex = try expr_mod.pExpr(p, TK.DOT, left, ex);
                        }
                    } else {
                        ex = right;
                    }
                    expr_mod.setErrorOffset(ex, i_err_ofst);
                    new = try expr_mod.listAppend(p, new, ex);
                    const x = new.?.last();
                    if (sel_flags.NestedFrom and !p.inRenameObject()) {
                        if (nested_from != null and j < nested_from.?.len()) {
                            x.e_name = if (nested_from.?.at(j).e_name) |en| try p.arena.dupeSentinel(u8, en, 0) else null;
                        } else {
                            x.e_name = try std.fmt.allocPrintSentinel(p.arena, "{s}.{s}.{s}", .{ schema_name orelse "", tab_name, name }, 0);
                        }
                        x.fg.e_ename = if (j == t.cols.len) .rowid else .tab;
                        if ((from.fg.is_using and build.idListIndex(from.u3.using.?, name) != null) or
                            (using != null and build.idListIndex(using.?, name) != null) or
                            (j < t.cols.len and t.cols[j].col_flags.NOEXPAND))
                        {
                            x.fg.no_expand = true;
                        }
                    } else if (long_names) {
                        x.e_name = try std.fmt.allocPrintSentinel(p.arena, "{s}.{s}", .{ tab_name, name }, 0);
                        x.fg.e_ename = .name;
                    } else {
                        x.e_name = try p.arena.dupeSentinel(u8, name, 0);
                        x.fg.e_ename = .name;
                    }
                }
            }
            if (!table_seen) {
                if (tname) |tn| {
                    util.errorMsgState(p, null, .of("42P01"), "no such table: {s}", .{tn});
                } else {
                    util.errorMsg(p, "no tables specified", .{});
                }
            }
        }
        s.e_list = new;
    }
    if (s.e_list) |el| {
        if (el.len() > @as(usize, @intCast(db.limit(.column)))) {
            util.errorMsg(p, "too many columns in result set", .{});
            return WRC.Abort;
        }
        if (elist_flags.intersects(.{ .HasFunc = true, .Subquery = true })) s.sel_flags.ComplexResult = true;
    }
    return WRC.Continue;
}

/// Port of sqlite3SelectExpand(): expand a SELECT and its subqueries.
fn selectExpand(p: *Parse, s: *Select) void {
    var w: Walker = .{ .parse = p, .expr_callback = walker.exprWalkNoop };
    if (p.has_compound) {
        w.select_callback = convertCompoundSelectToSubquery;
        _ = walker.walkSelect(&w, s);
    }
    w.select_callback = selectExpander;
    w.select_callback2 = selectPopWith;
    w.e_code = 0;
    _ = walker.walkSelect(&w, s);
}

/// Port of selectAddSubqueryTypeInfo(): the types of the tables of the
/// FROM-clause subqueries, now that names are resolved.
fn selectAddSubqueryTypeInfo(w: *Walker, s: *Select) void {
    if (s.sel_flags.HasTypeInfo) return;
    s.sel_flags.HasTypeInfo = true;
    const p = w.parse.?;
    for (s.src.?.slice()) |*from| {
        const t = from.s_tab.?;
        if (t.tab_flags.Ephemeral and from.fg.is_subquery) {
            subqueryColumnTypes(p, build.tableAlloc(p, t), t, from.u4.subq.?.select, Aff.none) catch oom(p);
        }
    }
}

/// Port of sqlite3SelectAddTypeInfo().
fn selectAddTypeInfo(p: *Parse, s: *Select) void {
    var w: Walker = .{
        .parse = p,
        .expr_callback = walker.exprWalkNoop,
        .select_callback = walker.selectWalkNoop,
        .select_callback2 = selectAddSubqueryTypeInfo,
    };
    _ = walker.walkSelect(&w, s);
}

/// Port of sqlite3SelectPrep(): expand a SELECT (cursors, FROM tables,
/// joins, "*"), resolve its names, and type its FROM subqueries.
pub fn selectPrep(p: *Parse, s: *Select, outer_nc: ?*NameContext) void {
    if (p.db.malloc_failed) return;
    if (s.sel_flags.HasTypeInfo) return;
    selectExpand(p, s);
    if (p.n_err != 0) return;
    resolve.resolveSelectNames(p, s, outer_nc);
    if (p.n_err != 0) return;
    selectAddTypeInfo(p, s);
}

/// Port of analyzeAggFuncArgs(): the AggInfo columns used only as
/// arguments of aggregate functions.
fn analyzeAggFuncArgs(agg: *AggInfo, nc: *NameContext) void {
    nc.nc_flags.InAggFunc = true;
    for (agg.funcs.items) |f| {
        const e = f.f_expr;
        expr_mod.analyzeAggList(nc, e.x.list);
        if (e.left) |l| expr_mod.analyzeAggList(nc, l.x.list);
        if (e.flags.WinFunc) expr_mod.analyzeAggregates(nc, e.y.win.?.filter);
    }
    nc.nc_flags.InAggFunc = false;
}

/// Port of optimizeAggregateUseOfIndexedExpr(): after whereBegin() has
/// chosen indexes, analyze the aggregate function arguments again so that
/// the indexed expressions among them become columns of those indexes.
fn optimizeAggregateUseOfIndexedExpr(s: *Select, agg: *AggInfo, nc: *NameContext) void {
    std.debug.assert(agg.i_first_reg.isNone());
    agg.cols.shrinkRetainingCapacity(@intCast(agg.n_accumulator));
    if (agg.n_sorting_column > 0) {
        var mx: i32 = @as(i32, @intCast(s.group_by.?.len())) - 1;
        for (agg.cols.items) |c| mx = @max(mx, c.i_sorter_column);
        agg.n_sorting_column = @intCast(mx + 1);
    }
    analyzeAggFuncArgs(agg, nc);
}

/// Walker callback of aggregateConvertIndexedExprRefToColumn().
fn aggregateIdxEprRefToColCallback(_: *walker.Walker, e: *Expr) WRC {
    const agg = e.agg_info orelse return WRC.Continue;
    if (e.op == TK.AGG_COLUMN or e.op == TK.AGG_FUNCTION or e.op == TK.IF_NULL_ROW) return WRC.Continue;
    if (e.i_agg >= agg.cols.items.len) return WRC.Continue;
    const col = &agg.cols.items[@intCast(e.i_agg)];
    e.op = TK.AGG_COLUMN;
    e.i_table = col.i_table;
    e.i_column = @intCast(col.i_column);
    e.flags.clear(.{ .Skip = true, .Collate = true, .Unlikely = true });
    return WRC.Prune;
}

/// Port of aggregateConvertIndexedExprRefToColumn(): the nodes of the
/// aggregate function arguments that optimizeAggregateUseOfIndexedExpr()
/// tied to index columns become TK_AGG_COLUMN.
fn aggregateConvertIndexedExprRefToColumn(agg: *AggInfo) void {
    var w: walker.Walker = .{ .expr_callback = aggregateIdxEprRefToColCallback };
    for (agg.funcs.items) |f| _ = walker.walkExpr(&w, f.f_expr);
}

/// Port of assignAggregateRegisters(): one register per AggInfo column
/// and function.
fn assignAggregateRegisters(p: *Parse, agg: *AggInfo) void {
    agg.i_first_reg = p.newRegs(agg.cols.items.len + agg.funcs.items.len);
}

/// The columns of a row of the ORDER BY table of an aggregate: the
/// ORDER BY terms, an OP_Sequence column unless they are unique, the
/// arguments unless they are the ORDER BY term itself (C: bOBPayload),
/// and the subtypes of the arguments (C: bUseSubtype).
const ObLayout = struct {
    /// The number of ORDER BY terms, the first columns.
    n_ob: i32,
    n_arg: i32,
    /// The OP_Sequence column, if there is one.
    seq: ?i32,
    /// The first argument column: the ORDER BY term (column 0) if the
    /// arguments are not stored on their own.
    args: i32,
    /// The first subtype column, if there are any.
    subtypes: ?i32,
    /// The number of columns.
    width: i32,

    fn of(f: *const int.AggInfoFunc) ObLayout {
        const n_ob: i32 = @intCast(f.f_expr.left.?.x.list.?.len());
        const n_arg: i32 = if (f.f_expr.x.list) |l| @intCast(l.len()) else 0;
        var col = n_ob;
        const seq: ?i32 = if (f.b_ob_unique) null else col;
        if (seq != null) col += 1;
        // Without a payload, the one argument is the one ORDER BY term.
        const args: i32 = if (f.b_ob_payload) col else 0;
        if (f.b_ob_payload) col += n_arg;
        const subtypes: ?i32 = if (f.b_use_subtype) col else null;
        if (subtypes != null) col += n_arg;
        return .{ .n_ob = n_ob, .n_arg = n_arg, .seq = seq, .args = args, .subtypes = subtypes, .width = col };
    }
};

/// Port of resetAccumulator(): code NULLs into the accumulators, and open
/// the tables of DISTINCT and ORDER BY aggregates.
fn resetAccumulator(p: *Parse, agg: *AggInfo) void {
    const v = p.vdbe.?;
    const n_reg: i32 = @intCast(agg.funcs.items.len + agg.cols.items.len);
    if (n_reg == 0) return;
    if (p.n_err != 0) return;
    const first = agg.i_first_reg;
    _ = aux.emit(v, .Null, .{ 0, first, first.at(n_reg - 1) });
    for (agg.funcs.items) |*f| {
        if (f.distinct != .none) {
            const e = f.f_expr;
            if (e.x.list == null or e.x.list.?.len() != 1) {
                util.errorMsg(p, "DISTINCT aggregates must have exactly one argument", .{});
                f.distinct = .none;
            } else {
                const ki = keyInfoFromExprList(p, e.x.list.?, 0, 0);
                const p4: vi.P4 = if (ki) |k| .{ .keyinfo = k } else .notused;
                f.i_dist_addr = switch (f.distinct) {
                    .table => |cur| aux.emit4(v, .OpenEphemeral, .{cur}, p4),
                    // With GROUP BY, updateAccumulator() has coded the
                    // test already, and it needs no table: a placeholder,
                    // which fixDistinctOpenEph() makes the OP_Null of the
                    // previous-row registers or leaves a no-op.
                    else => aux.emit4(v, .Noop, .{}, p4),
                };
                _ = aux.explain(p, false, "USE TEMP B-TREE FOR {s}(DISTINCT)", .{f.func.?.name});
            }
        }
        if (f.i_ob_tab) |ob_tab| {
            const ob_list = f.f_expr.left.?.x.list.?;
            const layout: ObLayout = .of(f);
            // The OP_Sequence column is part of the key.
            const ki = keyInfoFromExprList(p, ob_list, 0, @intCast(layout.width - layout.n_ob));
            if (layout.seq != null and p.n_err == 0) ki.?.n_key_field += 1;
            _ = aux.emit4(v, .OpenEphemeral, .{ ob_tab, layout.width }, if (ki) |k| .{ .keyinfo = k } else .notused);
            _ = aux.explain(p, false, "USE TEMP B-TREE FOR {s}(ORDER BY)", .{f.func.?.name});
        }
    }
}

/// Port of finalizeAggFunctions(): OP_AggFinal for every aggregate (after
/// running the deferred steps of ORDER BY aggregates).
fn finalizeAggFunctions(p: *Parse, agg: *AggInfo) void {
    const v = p.vdbe.?;
    for (agg.funcs.items, 0..) |*f, i| {
        if (p.n_err != 0) return;
        const list = f.f_expr.x.list;
        if (f.i_ob_tab) |ob_tab| {
            // Feed the rows of the ORDER BY table to OP_AggStep in order.
            const layout: ObLayout = .of(f);
            const n_arg = layout.n_arg;
            const temps = p.tempScope();
            defer temps.end(p);
            const args = p.tempRange(n_arg);
            const top = aux.emit(v, .Rewind, .{ob_tab});
            var j = n_arg - 1;
            while (j >= 0) : (j -= 1) _ = aux.emit(v, .Column, .{ ob_tab, layout.args + j, args.at(j) });
            if (layout.subtypes) |subtypes| {
                const subtype = p.temp();
                j = n_arg - 1;
                while (j >= 0) : (j -= 1) {
                    _ = aux.emit(v, .Column, .{ ob_tab, subtypes + j, subtype });
                    _ = aux.emit(v, .SetSubtype, .{ subtype, args.at(j) });
                }
            }
            aux.addAggStep(p, false, args, agg.funcReg(i), n_arg, f.func.?, null);
            _ = aux.emit(v, .Next, .{ ob_tab, top.plus(1) });
            aux.landHere(v, top);
        }
        _ = aux.emit(v, .AggFinal, .{ agg.funcReg(i), if (list) |l| l.len() else 0 });
        aux.appendP4(v, .{ .funcdef = f.func.? });
    }
}

/// Where updateAccumulator() loads the accumulator columns.
const AccLoad = enum {
    /// After the steps of every row (or of the rows min() or max() take),
    /// behind the test of `reg_acc` if that is set.
    here,
    /// Not at all: codeGroupBy() loads them on the path of a new group.
    new_group,
};

/// Port of updateAccumulator(): code the step of every aggregate for the
/// current row, and the accumulator columns (only for the first row if
/// `reg_acc` is set and there is no min() or max(); not at all with
/// `load` .new_group).
fn updateAccumulator(p: *Parse, reg_acc: Reg, agg: *AggInfo, e_distinct_type: int.WHERE_DISTINCT, load: AccLoad) void {
    const v = p.vdbe.?;
    std.debug.assert(load == .here or reg_acc.isNone());
    var reg_hit: Reg = .none;
    var addr_hit_test: ?Addr = null;
    if (p.n_err != 0) return;
    agg.direct_mode = true;
    for (agg.funcs.items, 0..) |*f, i| {
        // After the step: where a row the FILTER or DISTINCT leaves out goes.
        var next: ?Label = null;
        const temps = p.tempScope();
        defer temps.end(p);
        var args: Reg = .none;
        var reg_agg_sz: i32 = 0;
        var reg_distinct: Reg = .none;
        var n_arg: i32 = 0;
        const list = f.f_expr.x.list;
        if (f.f_expr.flags.WinFunc) {
            const filter = f.f_expr.y.win.?.filter;
            if (agg.n_accumulator != 0 and f.func.?.func_flags.NEEDCOLL and !reg_acc.isNone()) {
                // The "magnet" register: populate the accumulators on the
                // first row even if the FILTER skips min() or max().
                if (reg_hit.isNone()) {
                    reg_hit = p.newReg();
                }
                _ = aux.emit(v, .Copy, .{ reg_acc, reg_hit });
            }
            const filtered = aux.newLabel(p);
            next = filtered;
            ec.exprIfFalse(p, filter, filtered, true);
        }
        if (f.i_ob_tab) |ob_tab| {
            // The arguments go to the ORDER BY table; OP_AggStep runs at
            // the end.
            const ob_list = f.f_expr.left.?.x.list.?;
            const layout: ObLayout = .of(f);
            n_arg = layout.n_arg;
            // The row, and the register of its record.
            reg_agg_sz = layout.width + 1;
            args = p.tempRange(reg_agg_sz);
            ec.codeExprList(p, ob_list, args, .{ .deep_copy = true });
            if (layout.seq) |seq| _ = aux.emit(v, .Sequence, .{ ob_tab, args.at(seq) });
            reg_distinct = args.at(layout.args);
            if (f.b_ob_payload) ec.codeExprList(p, list.?, reg_distinct, .{ .deep_copy = true });
            if (layout.subtypes) |subtypes| {
                var kk: i32 = 0;
                while (kk < n_arg) : (kk += 1) {
                    _ = aux.emit(v, .GetSubtype, .{ reg_distinct.at(kk), args.at(subtypes + kk) });
                }
            }
        } else if (list) |l| {
            n_arg = @intCast(l.len());
            args = p.tempRange(n_arg);
            reg_distinct = args;
            ec.codeExprList(p, l, args, .{ .deep_copy = true });
        }
        if (list) |l| switch (f.distinct) {
            .table => |cur| {
                if (next == null) next = aux.newLabel(p);
                f.distinct = codeDistinct(p, e_distinct_type, cur, next.?, l, reg_distinct);
            },
            else => {},
        };
        if (f.i_ob_tab) |ob_tab| {
            // A row of the ORDER BY table.
            const record = args.at(reg_agg_sz - 1);
            _ = aux.emit(v, .MakeRecord, .{ args, reg_agg_sz - 1, record });
            _ = aux.emitInt(v, .IdxInsert, .{ ob_tab, record, args }, reg_agg_sz - 1);
        } else {
            var coll: ?*const CollSeq = null;
            if (f.func.?.func_flags.NEEDCOLL) {
                var c: ?*const CollSeq = null;
                for (list.?.slice()) |item| {
                    if (c != null) break;
                    c = expr_mod.collSeq(p, item.expr);
                }
                coll = c orelse coll_mod.dfltColl(p.db);
                if (reg_hit.isNone() and agg.n_accumulator != 0) {
                    reg_hit = p.newReg();
                }
                // The collation goes with the step (aux.addAggStep()).
                // OP_CollSeq remains for its P1: it clears the flag that
                // min() or max() sets to skip the accumulator load.
                if (!reg_hit.isNone()) _ = aux.emit4(v, .CollSeq, .{reg_hit}, .{ .collseq = coll.? });
            }
            aux.addAggStep(p, false, args, agg.funcReg(i), n_arg, f.func.?, coll);
        }
        if (next) |l| aux.place(v, l);
        if (p.n_err != 0) return;
    }
    if (load == .new_group) {
        std.debug.assert(reg_hit.isNone() or agg.n_accumulator == 0);
        agg.direct_mode = false;
        return;
    }
    if (reg_hit.isNone() and agg.n_accumulator != 0) reg_hit = reg_acc;
    if (!reg_hit.isNone()) addr_hit_test = aux.emit(v, .If, .{reg_hit});
    loadAccumulatorColumns(p, agg);
    agg.direct_mode = false;
    if (addr_hit_test) |a| aux.jumpHereOrPopInst(v, a);
}

/// The accumulator columns (the columns that show through to the output)
/// from the current row, in direct mode.
fn loadAccumulatorColumns(p: *Parse, agg: *AggInfo) void {
    std.debug.assert(agg.direct_mode);
    for (agg.cols.items[0..@intCast(agg.n_accumulator)], 0..) |c, i| {
        ec.exprCode(p, c.c_expr, agg.columnReg(i));
        if (p.n_err != 0) return;
    }
}

/// xqlite: whether codeGroupBy() can load the accumulator columns of a
/// group once, on the path that starts the group, instead of testing the
/// "use" flag after the steps of every row (C's updateAccumulator() with
/// regAcc). The first row of the group supplies them either way. It can
///
///   - unless min() or max() picks the row (C's regHit: the flag that
///     their step sets through the OP_CollSeq before it, and the FILTER
///     "magnet" that copies the use flag); with no accumulator column
///     there is nothing to load, and only setting the use flag moves.
///   - if reading a column before the steps of the row instead of after
///     them can change nothing: each is a column of a table or an index
///     (a read from the GROUP BY sorter is one too), not a VIRTUAL
///     generated column (an expression, which may fail, as a step may),
///     not a column of a virtual table (its xColumn would be called
///     before xStep), not a column fixed to a WHERE constant, not an
///     IF_NULL_ROW of a flattened subquery's expression.
fn groupLoadsOnNewGroup(agg: *const AggInfo) bool {
    if (agg.n_accumulator == 0) return true;
    for (agg.funcs.items) |f| {
        if (f.func.?.func_flags.NEEDCOLL) return false;
    }
    for (agg.cols.items[0..@intCast(agg.n_accumulator)]) |c| {
        const e = c.c_expr;
        if (e.op != TK.AGG_COLUMN or e.flags.FixedCol) return false;
        if (e.y.tab) |t| {
            if (t.isVirtual()) return false;
            if (e.i_column >= 0 and t.cols[@intCast(e.i_column)].col_flags.VIRTUAL) return false;
        }
    }
    return true;
}

/// Walker callback of havingToWhere(): descend through AND nodes; move any
/// other term that is constant or GROUP BY terms to the WHERE clause,
/// leaving a "1" in its place.
fn havingToWhereExprCb(w: *Walker, e: *Expr) WRC {
    if (e.op == TK.AND) return WRC.Continue;
    const s = w.u.select.?;
    const p = w.parse.?;
    // An agg_info here (before the HAVING clause is analyzed) means a
    // correlated reference to an outer aggregate, whose AggInfo moving it
    // could corrupt.
    if (expr_mod.isConstantOrGroupBy(p, e, s.group_by.?) and !e.alwaysFalse() and e.agg_info == null) {
        const new = expr_mod.exprInt32(p.arena, 1) catch {
            oom(p);
            return WRC.Abort;
        };
        const where = s.where;
        std.mem.swap(Expr, new, e);
        s.where = expr_mod.exprAnd(p, where, new) catch {
            oom(p);
            return WRC.Abort;
        };
        w.e_code = 1;
    }
    return WRC.Prune;
}

/// Port of havingToWhere(): move the HAVING terms made of constants and
/// BINARY GROUP BY terms to the WHERE clause, where they filter rows
/// before grouping:
///
///     SELECT * FROM <tables> WHERE a=? GROUP BY b HAVING b=? AND c=?
///  -> SELECT * FROM <tables> WHERE a=? AND b=? GROUP BY b HAVING c=?
fn havingToWhere(p: *Parse, s: *Select) void {
    var w: Walker = .{
        .parse = p,
        .expr_callback = havingToWhereExprCb,
        .u = .{ .select = s },
    };
    _ = walker.walkExpr(&w, s.having);
}

/// Port of isSelfJoinView(): an earlier materialization of the same view
/// in tab_list[first..end], or null.
fn isSelfJoinView(tab_list: *SrcList, this: *SrcItem, first: usize, end: usize) ?*SrcItem {
    const sel = this.u4.subq.?.select;
    if (sel.sel_flags.PushDown) return null;
    for (tab_list.slice()[first..end]) |*item| {
        if (!item.fg.is_subquery) continue;
        if (item.fg.via_coroutine) continue;
        const name = item.name orelse continue;
        if (item.s_tab.?.schema != this.s_tab.?.schema) continue;
        if (!ctype.eqlNoCase(name, this.name orelse "")) continue;
        const s1 = item.u4.subq.?.select;
        if (item.s_tab.?.schema == null and sel.sel_id != s1.sel_id) continue;
        if (s1.sel_flags.PushDown) continue;
        return item;
    }
    return null;
}

/// Port of countOfViewOptimization(): rewrite
///
///     SELECT count(*) FROM (SELECT x FROM t1 UNION ALL SELECT y FROM t2)
///  -> SELECT (SELECT count(*) FROM t1)+(SELECT count(*) FROM t2)
///
/// when the subquery is a UNION ALL without LIMIT, WHERE, GROUP BY,
/// HAVING, DISTINCT or aggregates, and the outer query is a plain
/// count(*). Returns true if done.
fn countOfViewOptimization(p: *Parse, s: *Select) Oom!bool {
    if (!s.sel_flags.Aggregate) return false;
    if (s.e_list.?.len() != 1) return false;
    if (s.where != null) return false;
    if (s.having != null) return false;
    if (s.group_by != null) return false;
    if (s.order_by != null) return false;
    const count = s.e_list.?.at(0).expr.?;
    if (count.op != TK.AGG_FUNCTION) return false;
    if (!ctype.eqlNoCase(count.token(), "count")) return false;
    if (count.x.list != null) return false; // count(*)
    if (s.src.?.len() != 1) return false;
    if (count.flags.WinFunc) return false;
    const from = s.src.?.at(0);
    if (!from.fg.is_subquery) return false;
    if (s.sel_flags.Correlated) return false;
    var sub: ?*Select = from.u4.subq.?.select;
    if (sub.?.prior == null) return false; // a compound
    if (sub.?.sel_flags.CopyCte) return false; // not a CTE
    while (sub) |sx| : (sub = sx.prior) {
        if (sx.op != TK.ALL and sx.prior != null) return false;
        if (sx.where != null) return false;
        if (sx.limit != null) return false;
        if (sx.sel_flags.intersects(.{ .Aggregate = true, .Distinct = true })) return false;
        std.debug.assert(sx.having == null);
    }

    var e: ?*Expr = null;
    sub = build.subqueryDetach(from);
    const new_src = try p.arena.create(SrcList);
    new_src.* = .{};
    s.src = new_src;
    while (sub) |sx| {
        const prior = sx.prior;
        sx.prior = null;
        sx.next = null;
        sx.sel_flags.Aggregate = true;
        sx.sel_flags.Compound = false;
        sx.n_select_row = 0;
        var term = if (prior != null) (try expr_mod.exprDup(p.arena, count)).? else count;
        sx.e_list = try expr_mod.listAppend(p, null, term);
        term = try expr_mod.pExpr(p, TK.SELECT, null, null);
        expr_mod.pExprAddSelect(p, term, sx);
        e = if (e) |x| try expr_mod.pExpr(p, TK.PLUS, term, x) else term;
        if (p.n_err != 0) e = null;
        sub = prior;
    }
    s.e_list.?.at(0).expr = e;
    s.sel_flags.Aggregate = false;
    return true;
}

/// Port of fromClauseTermCanBeCoroutine(): FROM-clause subquery `i` can
/// be a co-routine rather than materialized.
fn fromClauseTermCanBeCoroutine(p: *Parse, tab_list: *SrcList, i_arg: usize, sel_flags: SF) bool {
    var i = i_arg;
    const item = tab_list.at(i);
    // xqlite: a correlated LATERAL subquery runs again for each row of
    // the terms before it: a co-routine started in its loop.
    if (item.fg.xq_lateral and item.fg.is_correlated) return true;
    if (item.fg.is_cte) {
        const use = item.u2.cte_use.?;
        if (use.e_m10d == .yes) return false;
        if (use.n_use >= 2 and use.e_m10d != .no) return false;
    }
    if (tab_list.at(0).fg.jointype.LTORJ) return false;
    if (p.db.optDisabled(int.OPT.Coroutines)) return false;
    if (isSelfJoinView(tab_list, item, i + 1, tab_list.len()) != null) return false;
    if (i == 0) {
        if (tab_list.len() == 1) return true;
        if (tab_list.at(1).fg.jointype.CROSS) return true;
        if (sel_flags.UpdateFrom) return false;
        return true;
    }
    if (sel_flags.UpdateFrom) return false;
    while (true) {
        if (tab_list.at(i).fg.jointype.intersects(.{ .OUTER = true, .CROSS = true })) return false;
        if (i == 0) break;
        i -= 1;
        if (tab_list.at(i).fg.is_subquery) return false;
    }
    return true;
}

/// Port of existsToJoin(): turn the "EXISTS (SELECT ...)" terms of the
/// WHERE clause `where_arg` of `s` into joins:
///
///     SELECT name FROM sailors AS S WHERE EXISTS (
///       SELECT * FROM reserves AS R WHERE S.sid=R.sid AND R.day='2022-10-25')
///  -> SELECT name FROM sailors AS S, reserves AS R
///       WHERE S.sid=R.sid AND R.day='2022-10-25'
///
/// The new term is tagged fg.from_exists so that the planner leaves its
/// loop after the first match.
fn existsToJoin(p: *Parse, s: *Select, where_arg: ?*Expr) Oom!void {
    const where = where_arg orelse return;
    if (p.n_err == 0 and !where.flags.intersects(.{ .OuterON = true, .InnerON = true }) and s.src.?.len() < int.bms and
        (s.limit == null or s.limit.?.right == null))
    {
        if (where.op == TK.AND) {
            const right = where.right;
            try existsToJoin(p, s, where.left);
            try existsToJoin(p, s, right);
        } else if (where.op == TK.EXISTS) {
            const sub = where.x.select.?;
            const sub_where = sub.where;
            if (sub.src.?.len() == 1 and !sub.sel_flags.Aggregate and !sub.src.?.at(0).fg.is_subquery and
                sub.limit == null and sub.prior == null)
            {
                // The EXISTS might be a copy of another one in the tree, so
                // its cursor must be made unique.
                const csr_map = try p.arena.alloc(i32, @intCast(p.n_tab + 2));
                @memset(csr_map, 0);
                csr_map[0] = p.n_tab + 1;
                renumberCursors(p, sub, -1, csr_map);

                where.* = .{ .op = TK.INTEGER, .flags = .{ .IntValue = true }, .u = .{ .value = 1 } };
                sub.src.?.at(0).fg.from_exists = true;
                s.src = try build.srcListAppendList(p, s.src.?, sub.src);
                if (sub_where) |sw| {
                    s.where = try expr_mod.pExpr(p, TK.AND, s.where, sw);
                    sub.where = null;
                }
                sub.src = null;
                const src = s.src.?;
                recomputeColumnsUsed(s, src.at(src.len() - 1));
            }
        }
    }
}

/// CheckOnCtx: the state of selectCheckOnClauses().
pub const CheckOnCtx = struct {
    src: *SrcList,
    /// Cursors must be left of this one, if not negative.
    i_join: i32 = -1,
    func_arg: bool = false,
    parent: ?*CheckOnCtx = null,
};

fn hasRightJoin(src: *SrcList) bool {
    return src.at(0).fg.jointype.LTORJ;
}

fn selectCheckOnClausesExpr(w: *Walker, e: *Expr) WRC {
    const c0 = w.u.check_on_ctx;
    var ctx: ?*CheckOnCtx = c0;
    // The root of an ON term of an OUTER join, or of an INNER join in a
    // FROM clause with a RIGHT or FULL join.
    if (e.flags.OuterON or (e.flags.InnerON and hasRightJoin(c0.src))) {
        if (c0.i_join < 0) {
            c0.i_join = e.w.join;
            _ = walker.walkExprNN(w, e);
            c0.i_join = -1;
            return WRC.Prune;
        }
    }
    if (e.op == TK.COLUMN) {
        // The column must not be of a table right of the ON term's join.
        const i_tab = e.i_table;
        while (ctx) |c| {
            const items = c.src.slice();
            var ii: usize = 0;
            while (ii < items.len and items[ii].i_cursor != i_tab) ii += 1;
            if (ii < items.len) {
                if (c.i_join >= 0) {
                    var k = ii;
                    while (k > 0) {
                        k -= 1;
                        if (items[k].i_cursor == c.i_join) {
                            util.errorMsg(w.parse.?, "{s} references tables to its right", .{if (c.func_arg) "table-function argument" else "ON clause"});
                            return WRC.Abort;
                        }
                    }
                }
                break;
            }
            ctx = c.parent;
        }
    }
    return WRC.Continue;
}

fn selectCheckOnClausesSelect(w: *Walker, s: *Select) WRC {
    const ctx = w.u.check_on_ctx;
    if (s.src == ctx.src or s.src.?.len() == 0) return WRC.Continue;
    var sub: CheckOnCtx = .{ .src = s.src.?, .parent = ctx };
    w.u = .{ .check_on_ctx = &sub };
    _ = walker.walkSelect(w, s);
    w.u = .{ .check_on_ctx = ctx };
    s.sel_flags.OnToWhere = false;
    return WRC.Prune;
}

/// Port of sqlite3SelectCheckOnClauses(): ON clauses (and table-valued
/// function arguments) must not refer to tables on their right.
pub fn selectCheckOnClauses(p: *Parse, s: *Select) void {
    var ctx: CheckOnCtx = .{ .src = s.src.? };
    var w: Walker = .{
        .parse = p,
        .expr_callback = selectCheckOnClausesExpr,
        .select_callback = selectCheckOnClausesSelect,
        .u = .{ .check_on_ctx = &ctx },
    };
    _ = walker.walkExpr(&w, s.where);
    s.sel_flags.OnToWhere = false;

    ctx.func_arg = true;
    const items = s.src.?.slice();
    for (items, 0..) |*item, ii| {
        if (!item.fg.is_tab_func) continue;
        ctx.i_join = -1;
        if (item.fg.jointype.intersects(.{ .LTORJ = true, .RIGHT = true })) {
            ctx.i_join = item.i_cursor;
        } else {
            for (items[ii + 1 ..], ii + 1..) |*item2, jj| {
                if (item2.fg.jointype.OUTER) {
                    ctx.i_join = items[jj - 1].i_cursor;
                    break;
                }
            }
        }
        if (ctx.i_join >= 0) _ = walker.walkExprList(&w, item.u1.func_arg);
    }
}

/// Port of sqlite3CopySortOrder(): give `p1` the sort orders of `p2` if
/// they have the same length.
fn copySortOrder(p1: *ExprList, p2: ?*ExprList) bool {
    const l2 = p2 orelse return false;
    if (p1.len() != l2.len()) return false;
    for (p1.slice(), l2.slice()) |*a, b| a.fg.sort_flags = b.fg.sort_flags & int.KeyInfoOrder.desc;
    return true;
}

/// IgnorableDistinct() and IgnorableOrderby().
fn ignorableDistinct(dest: *const SelectDest) bool {
    return dest.e_dest.int() <= SRT.DistQueue.int();
}

fn ignorableOrderby(dest: *const SelectDest) bool {
    return dest.e_dest.int() <= SRT.Fifo.int();
}

/// Port of sqlite3Select(): generate code for a SELECT, sending the rows
/// to `dest`. On error (C: nonzero) the error is in `p`.
pub fn select(p: *Parse, s: *Select, dest: *SelectDest) int.ParseError!void {
    if (p.syntax_only) return;
    return selectImpl(p, s, dest) catch |err| switch (err) {
        error.OutOfMemory => {
            oom(p);
            return error.ParseFailed;
        },
        error.ParseFailed => |e| return e,
    };
}

fn selectImpl(p: *Parse, s: *Select, dest: *SelectDest) (Oom || int.ParseError)!void {
    const v = build.getVdbe(p) orelse return error.ParseFailed;
    if (p.n_err != 0) return error.ParseFailed;
    if (auth.check(p, auth.Code.SELECT, null, null, null) != auth.OK) return error.ParseFailed;

    if (ignorableDistinct(dest)) {
        // These destinations ignore ORDER BY and DISTINCT.
        s.order_by = null;
        s.sel_flags.Distinct = false;
    }
    selectPrep(p, s, null);
    if (p.n_err != 0) return error.ParseFailed;

    // UPDATE ... FROM: the target may not appear in the FROM clause.
    if (s.sel_flags.UFSrcCheck) {
        const src = s.src.?;
        const p0 = src.at(0);
        if (sameSrcAlias(p0, src)) {
            util.errorMsg(p, "target object/alias may not appear in FROM clause: {s}", .{p0.alias orelse p0.s_tab.?.name});
            return error.ParseFailed;
        }
        s.sel_flags.UFSrcCheck = false;
    }

    if (dest.e_dest == SRT.Output) generateColumnNames(p, s);

    try window.windowRewrite(p, s);
    var g: SelectGen = .{
        .p = p,
        .v = v,
        .s = s,
        .dest = dest,
        .tab_list = s.src.?,
        .is_agg = s.sel_flags.Aggregate,
        .sort = .{ .order_by = s.order_by },
    };
    try g.optimizeFrom();

    // Compound SELECTs. The last SELECT of the compound closes the EXPLAIN
    // QUERY PLAN node.
    if (s.prior != null) {
        const r = multiSelect(p, s, dest);
        if (s.next == null) aux.explainPop(p);
        return r;
    }
    defer aux.explainPop(p);

    try g.rewriteWhere();
    try g.codeFromSubqueries();
    try g.setUpOutput();
    if (!g.is_agg and g.group_by == null) {
        try g.codePlain();
    } else {
        try g.codeAggregate();
    }

    if (g.distinct.e_tnct_type == int.WHERE_DISTINCT.UNORDERED) explainTempTable(p, "DISTINCT");

    // Sort the results.
    if (g.sort.order_by != null) generateSortTail(p, s, &g.sort, @intCast(g.e_list.len()), dest);

    aux.place(v, g.end);
    if (p.n_err > 0) return error.ParseFailed;
}

/// The state that the steps of select() share while coding one SELECT
/// that is not a compound. A field that caches a part of `s` is read
/// again from `s` after each transform that can replace that part.
const SelectGen = struct {
    p: *Parse,
    v: *Vdbe,
    s: *Select,
    dest: *SelectDest,
    /// s.src, read again after flattening, existsToJoin() and
    /// countOfViewOptimization().
    tab_list: *SrcList,
    /// An aggregate query, or one whose DISTINCT is coded as a GROUP BY.
    is_agg: bool,
    sort: SortCtx,
    distinct: DistinctCtx = .{},

    // Set by setUpOutput(), once the FROM clause is final.

    /// s.e_list.
    e_list: *ExprList = undefined,
    /// s.where, read again after havingToWhere().
    where: ?*Expr = null,
    /// s.group_by; both change when DISTINCT is coded as a GROUP BY.
    group_by: ?*ExprList = null,
    /// s.having (havingToWhere() rewrites it in place).
    having: ?*Expr = null,
    /// The end of the code; the LIMIT jumps here.
    end: Label = undefined,

    const Error = Oom || int.ParseError;

    /// Optimize the FROM clause: OUTER JOIN strength reduction, removal
    /// of pointless subquery ORDER BYs, and query flattening.
    fn optimizeFrom(g: *SelectGen) Error!void {
        const p = g.p;
        const s = g.s;
        const db = p.db;
        var i_from: usize = 0;
        while (s.prior == null and i_from < g.tab_list.len()) {
            const i = i_from;
            i_from += 1;
            const item = g.tab_list.at(i);
            const sub: ?*Select = if (item.fg.is_subquery) item.u4.subq.?.select else null;
            const t = item.s_tab.?;

            g.simplifyOuterJoin(item, i);

            const sq = sub orelse continue;
            // The declared columns of a view must match its SELECT.
            if (t.cols.len != sq.e_list.?.len()) {
                util.errorMsg(p, "expected {d} columns for '{s}' but got {d}", .{ t.cols.len, t.name, sq.e_list.?.len() });
                return error.ParseFailed;
            }
            // A MATERIALIZED CTE is an optimization fence.
            if (item.fg.is_cte and item.u2.cte_use.?.e_m10d == .yes) continue;

            // An aggregate subquery is not flattened: that is only possible
            // if the outer query is not a join, and then the subquery is a
            // co-routine anyway.
            if (sq.sel_flags.Aggregate) continue;

            // Omit an ORDER BY of a subquery that does nothing, so that it
            // does not block flattening. It is kept with a LIMIT, for a
            // window function or recursive CTE subquery, in UPDATE FROM, if
            // the outer query uses an aggregate other than count(), min()
            // or max(), and unless the outer query has its own ORDER BY or
            // is a join.
            if (sq.order_by != null and (s.order_by != null or g.tab_list.len() > 1) and sq.limit == null and
                !sq.sel_flags.intersects(.{ .OrderByReqd = true, .Recursive = true }) and !s.sel_flags.OrderByReqd and
                !db.optDisabled(int.OPT.OmitOrderBy))
            {
                sq.order_by = null;
            }

            // A subquery with ORDER BY that would be a co-routine is not
            // flattened into a query with a complex result set, so that in
            // "SELECT expensive_function(x) FROM (SELECT x FROM tab ORDER BY
            // y LIMIT 10)" the function only runs for the 10 output rows.
            if (sq.order_by != null and i == 0 and s.sel_flags.ComplexResult and
                (g.tab_list.len() == 1 or g.tab_list.at(1).fg.jointype.intersects(.{ .OUTER = true, .CROSS = true })))
            {
                continue;
            }

            if (try flattenSubquery(p, s, i, g.is_agg)) {
                if (p.n_err != 0) return error.ParseFailed;
                // Start over with the new FROM clause.
                i_from = 0;
            }
            g.tab_list = s.src.?;
            if (db.malloc_failed) return error.ParseFailed;
            if (!ignorableOrderby(g.dest)) g.sort.order_by = s.order_by;
        }
    }

    /// LEFT JOIN becomes JOIN, RIGHT JOIN becomes JOIN and FULL JOIN
    /// becomes RIGHT JOIN when the WHERE clause rules out the NULL row of
    /// `item`, the i-th table. Only the syntax tree changes.
    fn simplifyOuterJoin(g: *SelectGen, item: *SrcItem, i: usize) void {
        const s = g.s;
        const tab_list = g.tab_list;
        if (!item.fg.jointype.intersects(.{ .LEFT = true, .LTORJ = true }) or
            !expr_mod.impliesNonNullRow(s.where, item.i_cursor, item.fg.jointype.LTORJ) or
            g.p.db.optDisabled(int.OPT.SimplifyJoin))
        {
            return;
        }
        if (item.fg.jointype.LEFT) {
            if (item.fg.jointype.RIGHT) {
                item.fg.jointype.LEFT = false;
            } else {
                item.fg.jointype = item.fg.jointype.without(.{ .LEFT = true, .OUTER = true });
                unsetJoinExpr(s.where, item.i_cursor, false);
            }
        }
        if (item.fg.jointype.LTORJ) {
            for (tab_list.slice()[i + 1 ..]) |*item2| {
                if (item2.fg.jointype.RIGHT) {
                    if (item2.fg.jointype.LEFT) {
                        item2.fg.jointype.RIGHT = false;
                    } else {
                        item2.fg.jointype = item2.fg.jointype.without(.{ .RIGHT = true, .OUTER = true });
                        unsetJoinExpr(s.where, item2.i_cursor, true);
                    }
                }
            }
            var j = tab_list.len();
            while (j > 0) {
                j -= 1;
                tab_list.at(j).fg.jointype.LTORJ = false;
                if (tab_list.at(j).fg.jointype.RIGHT) break;
            }
        }
    }

    /// The rewrites of a simple SELECT that work on its WHERE clause:
    /// EXISTS terms that become joins, constant propagation, and count(*)
    /// of a compound view.
    fn rewriteWhere(g: *SelectGen) Error!void {
        const p = g.p;
        const s = g.s;
        const db = p.db;

        // EXISTS (SELECT ...) terms of the WHERE clause may become joins.
        if (p.bhas_exists and !db.optDisabled(int.OPT.ExistsToJoin)) {
            try existsToJoin(p, s, s.where);
            g.tab_list = s.src.?;
        }

        // WHERE-clause constant propagation, for joins only: for a single
        // table the planner does the equivalent.
        if (s.where != null and s.where.?.op == TK.AND and !db.optDisabled(int.OPT.PropagateConst)) {
            _ = try propagateConstants(p, s);
        }

        if (!db.optDisabled(int.OPT.QueryFlattener | int.OPT.CountOfView) and try countOfViewOptimization(p, s)) {
            if (db.malloc_failed) return error.ParseFailed;
            g.tab_list = s.src.?;
        }
    }

    /// Code the FROM-clause subqueries: each one becomes a co-routine,
    /// reuses a materialization made earlier, or is materialized.
    fn codeFromSubqueries(g: *SelectGen) Error!void {
        const p = g.p;
        const v = g.v;
        const s = g.s;
        const db = p.db;
        for (g.tab_list.slice(), 0..) |*item, i| {
            // Tables referenced but not read get an SQLITE_READ with an
            // empty column name ("SELECT count(*) FROM t1").
            if (db.auth != null and item.col_used == 0 and item.name != null) {
                const zdb: ?[]const u8 = if (item.fg.fixed_schema)
                    db.dbs.items[@intCast(prepare.schemaToIndex(db, item.u4.schema))].name
                else if (item.fg.is_subquery)
                    null
                else
                    item.u4.database;
                _ = auth.check(p, auth.Code.READ, item.name, "", zdb);
            }

            if (!item.fg.is_subquery) continue;
            const subq = item.u4.subq.?;
            const sub = subq.select;
            // Only once.
            if (subq.addr_fill_sub != null) continue;
            p.n_height += expr_mod.selectExprHeight(s);

            // Copy WHERE-clause terms of the outer query into the subquery
            // (predicate push-down).
            if (!db.optDisabled(int.OPT.PushDown) and
                (!item.fg.is_cte or (item.u2.cte_use.?.e_m10d != .yes and item.u2.cte_use.?.n_use < 2)))
            {
                _ = try pushDownWhereTerms(p, sub, s.where, g.tab_list, i);
            }

            // Unused result columns of the subquery become NULLs.
            if (!db.optDisabled(int.OPT.NullUnusedCols)) _ = disableUnusedSubqueryResultColumns(item);

            const saved_auth_context = p.auth_context;
            p.auth_context = if (item.name) |n| n.ptr else null;

            if (fromClauseTermCanBeCoroutine(p, g.tab_list, i, s.sel_flags)) {
                g.codeCoroutine(item);
            } else if (if (item.fg.is_cte) item.u2.cte_use.?.m9e else null) |m9e| {
                // A CTE already materialized: run its subroutine and use a
                // copy of its table.
                _ = aux.emit(v, .Gosub, .{ m9e.reg_rtn, m9e.addr });
                if (item.i_cursor != m9e.cur.int()) _ = aux.emit(v, .OpenDup, .{ Cursor.from(item.i_cursor), m9e.cur });
                sub.n_select_row = item.u2.cte_use.?.n_row_est;
            } else if (isSelfJoinView(g.tab_list, item, 0, i)) |prior| {
                // Materialized by an earlier term of this FROM clause.
                const prior_subq = prior.u4.subq.?;
                if (prior_subq.addr_fill_sub) |a| _ = aux.emit(v, .Gosub, .{ prior_subq.reg_return, a });
                _ = aux.emit(v, .OpenDup, .{ Cursor.from(item.i_cursor), Cursor.from(prior.i_cursor) });
                sub.n_select_row = prior_subq.select.n_select_row;
            } else {
                g.materialize(item);
            }
            if (db.malloc_failed) return error.ParseFailed;
            p.n_height -= expr_mod.selectExprHeight(s);
            p.auth_context = saved_auth_context;
        }
    }

    /// Code the FROM-clause subquery `item` as a co-routine returning one
    /// row per call.
    fn codeCoroutine(g: *SelectGen, item: *SrcItem) void {
        const p = g.p;
        const v = g.v;
        const subq = item.u4.subq.?;
        const sub = subq.select;
        const addr_top = aux.here(v).plus(1);
        const reg_return = p.newReg();
        subq.reg_return = reg_return;
        const addr_init = aux.emit(v, .InitCoroutine, .{ reg_return, 0, addr_top });
        subq.addr_fill_sub = addr_top;
        var d = selectDestInit(SRT.Coroutine, .{ .reg = reg_return });
        _ = aux.explain(p, true, "CO-ROUTINE {f}", .{util.srcItemNameNoAlias(item)});
        select(p, sub, &d) catch {};
        item.s_tab.?.n_row_log_est = sub.n_select_row;
        item.fg.via_coroutine = true;
        subq.reg_result = d.i_sdst;
        aux.endCoroutine(v, reg_return);
        subq.xq_end = aux.here(v);
        aux.landHere(v, addr_init);
        p.forgetTemps();
    }

    /// Materialize the FROM-clause subquery `item` into its ephemeral
    /// table, in a subroutine that later uses can call.
    fn materialize(g: *SelectGen, item: *SrcItem) void {
        const p = g.p;
        const v = g.v;
        const subq = item.u4.subq.?;
        const sub = subq.select;
        const reg_return = p.newReg();
        subq.reg_return = reg_return;
        const top_addr = aux.emit(v, .Goto, .{});
        subq.addr_fill_sub = top_addr.plus(1);
        item.fg.is_materialized = true;
        // An uncorrelated subquery is computed once.
        const once: ?Addr = if (!item.fg.is_correlated) aux.emit(v, .Once, .{}) else null;
        var d = selectDestInit(SRT.EphemTab, .{ .cursor = .from(item.i_cursor) });
        const addr_explain = aux.explain(p, true, "MATERIALIZE {f}", .{util.srcItemNameNoAlias(item)});
        select(p, sub, &d) catch {};
        item.s_tab.?.n_row_log_est = sub.n_select_row;
        if (once) |a| aux.landHere(v, a);
        // P2 of OP_Return is where the subroutine starts.
        _ = aux.emit(v, .Return, .{ reg_return, top_addr.plus(1) });
        if (addr_explain) |a| aux.scanStatusRange(v, a, .{ .span = .{ .start = a } });
        aux.landHere(v, top_addr);
        p.forgetTemps();
        if (item.fg.is_cte and !item.fg.is_correlated) {
            const use = item.u2.cte_use.?;
            use.m9e = .{ .addr = top_addr.plus(1), .reg_rtn = reg_return, .cur = .from(item.i_cursor) };
            use.n_row_est = sub.n_select_row;
        }
    }

    /// Read the final result set, WHERE, GROUP BY and HAVING; open the
    /// ORDER BY sorter, the output table and the DISTINCT table, and code
    /// the LIMIT. A DISTINCT with the same ORDER BY becomes a GROUP BY.
    fn setUpOutput(g: *SelectGen) Oom!void {
        const p = g.p;
        const v = g.v;
        const s = g.s;
        const db = p.db;
        g.e_list = s.e_list.?;
        g.where = s.where;
        g.group_by = s.group_by;
        g.having = s.having;
        g.distinct = .{ .mode = if (s.sel_flags.Distinct) .distinct else .none };
        const e_list = g.e_list;

        // "SELECT DISTINCT xyz ... ORDER BY xyz" is coded as "... GROUP BY
        // xyz ORDER BY xyz".
        if (s.sel_flags.only(.{ .Distinct = true, .Aggregate = true }) == SF{ .Distinct = true } and copySortOrder(e_list, g.sort.order_by) and
            expr_mod.listCompare(e_list, g.sort.order_by, -1) == 0 and !db.optDisabled(int.OPT.GroupByOrder) and s.win == null)
        {
            s.sel_flags.Distinct = false;
            g.group_by = try expr_mod.listDup(p.arena, e_list);
            s.group_by = g.group_by;
            if (g.group_by) |gb| for (gb.slice(), 0..) |*item, i| {
                item.u = .{ .x = .{ .order_by_col = @intCast(i + 1) } };
            };
            s.sel_flags.Aggregate = true;
            g.is_agg = true;
            g.distinct.mode = .as_group_by;
        }

        // The sorter of the ORDER BY (made a no-op if rows come out sorted).
        if (g.sort.order_by) |ob| {
            const ki = keyInfoFromExprList(p, ob, 0, e_list.len());
            const cursor = p.newCursor();
            g.sort.sorter = .{
                .cursor = cursor,
                .open = aux.emit4(v, .OpenEphemeral, .{ cursor, ob.len() + 1 + e_list.len() }, if (ki) |k| .{ .keyinfo = k } else .notused),
            };
        }

        // The output table.
        if (g.dest.e_dest == SRT.EphemTab) {
            _ = aux.emit(v, .OpenEphemeral, .{ g.dest.parm.cursor, e_list.len() });
            if (s.sel_flags.NestedFrom) {
                // Unused result columns are dropped or NULL.
                var ii = e_list.len() - 1;
                while (ii > 0 and !e_list.at(ii).fg.used) : (ii -= 1) {
                    e_list.items.items.len -= 1;
                }
                for (e_list.slice()) |item| {
                    if (!item.fg.used) item.expr.?.op = TK.NULL;
                }
            }
        }

        // LIMIT.
        g.end = aux.newLabel(p);
        if (!s.sel_flags.FixedLimit) s.n_select_row = 320;
        if (s.limit != null) computeLimitRegisters(p, s, g.end);
        if (s.i_limit.isNone()) if (g.sort.sorter) |sorter| {
            aux.changeOpcode(v, sorter.open, OP.SorterOpen);
            g.sort.use_sorter = true;
        };

        // The table of DISTINCT.
        if (s.sel_flags.Distinct) {
            const tab = p.newCursor();
            const ki = keyInfoFromExprList(p, e_list, 0, 0);
            const open = aux.emit45(v, .OpenEphemeral, .{tab}, if (ki) |k| .{ .keyinfo = k } else .notused, BTREE_UNORDERED);
            g.distinct.table = .{ .cursor = tab, .open = open };
            g.distinct.e_tnct_type = int.WHERE_DISTINCT.UNORDERED;
        } else {
            g.distinct.e_tnct_type = int.WHERE_DISTINCT.NOOP;
        }
    }

    /// A query without aggregates or GROUP BY: one loop over the FROM
    /// clause (through the window functions, if any).
    fn codePlain(g: *SelectGen) Error!void {
        const p = g.p;
        const v = g.v;
        const s = g.s;
        const dest = g.dest;
        // C: selFlags & SF_FixedLimit, the bit of WHERE_USE_LIMIT.
        const wctrl_flags: WHERE = .{ .WANT_DISTINCT = g.distinct.mode != .none, .USE_LIMIT = s.sel_flags.FixedLimit };
        const win = s.win; // The main window object, or null.
        if (win != null) window.windowCodeInit(p, s);
        const w = where_mod.whereBegin(p, g.tab_list, g.where, g.sort.order_by, g.e_list, s, wctrl_flags, if (wctrl_flags.USE_LIMIT) .{ .limit = s.n_select_row } else .none) orelse return error.ParseFailed;
        if (where_mod.outputRowCount(w) < s.n_select_row) {
            s.n_select_row = where_mod.outputRowCount(w);
            // A UNION CTE implies DISTINCT.
            if (dest.e_dest.int() <= SRT.DistQueue.int() and dest.e_dest.int() >= SRT.DistFifo.int()) s.n_select_row -= 30;
        }
        if (g.distinct.mode != .none and where_mod.isDistinct(w) != .NOOP) g.distinct.e_tnct_type = where_mod.isDistinct(w);
        if (g.sort.order_by) |ob| {
            g.sort.n_ob_sat = where_mod.isOrdered(w);
            g.sort.label_ob_lopt = where_mod.orderByLimitOptLabel(w);
            if (g.sort.n_ob_sat == ob.len()) g.sort.order_by = null;
        }
        // An unneeded sorter.
        if (g.sort.sorter) |sorter| if (g.sort.order_by == null) {
            _ = aux.changeToNoop(v, sorter.open);
        };

        if (win != null) {
            const addr_gosub = aux.newLabel(p);
            const cont = aux.newLabel(p);
            const brk = aux.newLabel(p);
            const reg_gosub = p.newReg();

            window.windowCodeStep(p, s, w, reg_gosub, addr_gosub);

            _ = aux.emit(v, .Goto, .{ 0, brk });
            aux.place(v, addr_gosub);
            // The inner-loop subroutine.
            g.sort.label_ob_lopt = null;
            selectInnerLoop(p, s, null, &g.sort, &g.distinct, dest, cont, brk);
            aux.place(v, cont);
            _ = aux.emit(v, .Return, .{reg_gosub});
            aux.place(v, brk);
        } else {
            // The standard inner loop.
            selectInnerLoop(p, s, null, &g.sort, &g.distinct, dest, where_mod.continueLabel(w), where_mod.breakLabel(w));
            where_mod.whereEnd(w);
        }
    }

    /// A query with aggregates and/or GROUP BY: collect the aggregates
    /// into an AggInfo, then code the GROUP BY loop or the single group.
    fn codeAggregate(g: *SelectGen) Error!void {
        const p = g.p;
        const s = g.s;
        const db = p.db;
        var order_by_grp = false;
        if (g.group_by) |gb| {
            // No aliases between the result set and GROUP BY.
            for (g.e_list.slice()) |*item| item.u.x.alias = 0;
            for (gb.slice()) |*item| item.u.x.alias = 0;
            if (s.n_select_row > 66) s.n_select_row = 66;
            // Identical GROUP BY and ORDER BY.
            if (copySortOrder(gb, g.sort.order_by) and expr_mod.listCompare(gb, g.sort.order_by, -1) == 0) order_by_grp = true;
        } else {
            s.n_select_row = 0;
        }

        const addr_end = aux.newLabel(p);

        // TK_COLUMN become TK_AGG_COLUMN; the aggregate functions go into
        // the AggInfo.
        const agg = try p.arena.create(AggInfo);
        agg.* = .{ .sel_id = s.sel_id };
        var nc: NameContext = .{ .parse = p, .src_list = g.tab_list, .u_nc = .{ .agg_info = agg }, .nc_flags = .{ .UAggInfo = true } };
        agg.n_sorting_column = if (g.group_by) |gb| @intCast(gb.len()) else 0;
        agg.group_by = g.group_by;
        expr_mod.analyzeAggList(&nc, g.e_list);
        expr_mod.analyzeAggList(&nc, g.sort.order_by);
        if (g.having) |h| {
            if (g.group_by != null) {
                havingToWhere(p, s);
                g.where = s.where;
            }
            expr_mod.analyzeAggregates(&nc, h);
        }
        agg.n_accumulator = @intCast(agg.cols.items.len);
        const min_max: ?MinMax = if (g.group_by == null and g.having == null and agg.funcs.items.len == 1)
            try minMaxQuery(p, agg.funcs.items[0].f_expr)
        else
            null;
        analyzeAggFuncArgs(agg, &nc);
        if (db.malloc_failed) return error.ParseFailed;

        if (g.group_by) |gb| {
            try g.codeGroupBy(gb, agg, &nc, order_by_grp, addr_end);
        } else {
            try g.codeSingleGroup(agg, min_max, addr_end);
        }
        aux.place(g.v, addr_end);
    }

    /// Aggregates with GROUP BY: a loop over the rows in GROUP BY order
    /// that outputs each group when the next one starts.
    fn codeGroupBy(g: *SelectGen, gb: *ExprList, agg: *AggInfo, nc: *NameContext, order_by_grp: bool, addr_end: Label) Error!void {
        const p = g.p;
        const v = g.v;
        const s = g.s;
        const db = p.db;
        var distinct_list: ?*ExprList = null;
        var dist_flag: WHERE = .{};
        if (agg.funcs.items.len == 1 and agg.funcs.items[0].distinct != .none and agg.funcs.items[0].f_expr.x.list != null) {
            const e = try expr_mod.exprDup(p.arena, agg.funcs.items[0].f_expr.x.list.?.at(0).expr);
            distinct_list = try expr_mod.listDup(p.arena, gb);
            distinct_list = try expr_mod.listAppend(p, distinct_list, e);
            dist_flag = .{ .WANT_DISTINCT = true, .AGG_DISTINCT = true };
        }

        // The sorter of the GROUP BY (made a no-op if not needed).
        const sorting_idx = p.newCursor();
        agg.sorting_idx = sorting_idx;
        const key_info = keyInfoFromExprList(p, gb, 0, agg.cols.items.len);
        const addr_sorting_idx = aux.emit4(v, .SorterOpen, .{ sorting_idx, agg.n_sorting_column }, if (key_info) |k| .{ .keyinfo = k } else .notused);

        // xqlite: the accumulator columns and the use flag are set on the
        // path of a new group, not tested after the steps of every row
        // (see groupLoadsOnNewGroup()). The first row then must take that
        // path even if its GROUP BY terms are all NULL, which compare
        // equal to the NULLs a0, a1, ... start as: the use flag follows
        // them as one more term (a_n), compared with a 1 (b_n), so that
        // only a row of a group already started (flag 1) is "the same".
        const once = groupLoadsOnNewGroup(agg);
        const n_gb: i32 = @intCast(gb.len());
        // The terms compared: the GROUP BY terms, and the use flag.
        const n_cmp: i32 = if (once) n_gb + 1 else n_gb;
        // Flags: a row of the group was seen; the LIMIT was reached.
        const use_flag_own: Reg = if (once) .none else p.newReg();
        const abort_flag = p.newReg();
        // The subroutines outputting a group and resetting the
        // accumulators, with their return addresses.
        const reg_output_row = p.newReg();
        const output_row = aux.newLabel(p);
        const reg_reset = p.newReg();
        const reset = aux.newLabel(p);
        // The GROUP BY terms of the previous row and of this one.
        const a_mem = p.newRegs(n_cmp);
        const b_mem = p.newRegs(n_cmp);
        const use_flag = if (once) a_mem.at(n_gb) else use_flag_own;
        _ = aux.emit(v, .Integer, .{ 0, abort_flag });
        _ = aux.emit(v, .Null, .{ 0, a_mem, a_mem.at(n_gb - 1) });
        ec.nullRegisterRange(p, a_mem, n_gb);
        if (once) _ = aux.emit(v, .Integer, .{ 1, b_mem.at(n_gb) });

        // The rows in GROUP BY order: sorted by the sorter unless the loop
        // delivers them so.
        _ = aux.emit(v, .Gosub, .{ reg_reset, reset });
        const w = where_mod.whereBegin(p, g.tab_list, g.where, gb, distinct_list, s, dist_flag.with(.{
            .DISTINCTBY = g.distinct.mode == .as_group_by,
            .GROUPBY = g.distinct.mode != .as_group_by,
            .SORTBYGROUP = order_by_grp,
        }), .none) orelse return error.ParseFailed;
        if (p.idx_epr != null) optimizeAggregateUseOfIndexedExpr(s, agg, nc);
        assignAggregateRegisters(p, agg);
        const e_dist = where_mod.isDistinct(w);
        const sorted: ?SortedGroups = if (where_mod.isOrdered(w) == n_gb)
            null
        else
            g.sortGroupByRows(w, gb, agg, addr_end);

        // The indexed subexpressions tagged by
        // optimizeAggregateUseOfIndexedExpr() are read from the index.
        if (p.idx_epr != null) aggregateConvertIndexedExprRefToColumn(agg);

        // Rows already in ORDER BY order need no sorter.
        if (order_by_grp and !db.optDisabled(int.OPT.GroupByOrder) and (sorted != null or where_mod.isSorted(w))) {
            g.sort.order_by = null;
            _ = aux.changeToNoop(v, g.sort.sorter.?.open);
        }

        // The current GROUP BY terms go to b0, b1, ...; compare with the
        // previous row's in a0, a1, ...
        const addr_top_of_loop = aux.here(v);
        g.loadGroupByTerms(gb, agg, sorted, a_mem, b_mem);
        _ = aux.emit4(v, .Compare, .{ a_mem, b_mem, n_cmp }, if (key_info) |k| .{ .keyinfo = k } else .notused);
        const addr1 = aux.here(v);
        // P1 and P3 of OP_Jump are addresses too.
        _ = aux.emit(v, .Jump, .{ addr1.plus(1), 0, addr1.plus(1) });

        // A new group: output the previous one and reset.
        _ = aux.emit(v, .Gosub, .{ reg_output_row, output_row });
        ec.codeMove(p, b_mem, a_mem, n_gb);
        _ = aux.emit(v, .IfPos, .{ abort_flag, addr_end });
        _ = aux.emit(v, .Gosub, .{ reg_reset, reset });
        if (once) {
            // The first row of the group: its accumulator columns.
            agg.direct_mode = true;
            loadAccumulatorColumns(p, agg);
            agg.direct_mode = false;
            _ = aux.emit(v, .Integer, .{ 1, use_flag });
        }

        // Update the accumulators with the current row.
        aux.landHere(v, addr1);
        if (once) {
            updateAccumulator(p, .none, agg, e_dist, .new_group);
        } else {
            updateAccumulator(p, use_flag, agg, e_dist, .here);
            _ = aux.emit(v, .Integer, .{ 1, use_flag });
        }

        // The end of the loop.
        if (sorted != null) {
            _ = aux.emit(v, .SorterNext, .{ sorting_idx, addr_top_of_loop });
        } else {
            where_mod.whereEnd(w);
            _ = aux.changeToNoop(v, addr_sorting_idx);
        }

        // Output the last group.
        _ = aux.emit(v, .Gosub, .{ reg_output_row, output_row });
        _ = aux.emit(v, .Goto, .{ 0, addr_end });

        // The subroutine outputting a group (a no-op if empty; it sets the
        // abort flag at the LIMIT).
        const addr_set_abort = aux.here(v);
        _ = aux.emit(v, .Integer, .{ 1, abort_flag });
        _ = aux.emit(v, .Return, .{reg_output_row});
        aux.place(v, output_row);
        const addr_output_row = aux.here(v);
        _ = aux.emit(v, .IfPos, .{ use_flag, addr_output_row.plus(2) });
        _ = aux.emit(v, .Return, .{reg_output_row});
        finalizeAggFunctions(p, agg);
        ec.exprIfFalse(p, g.having, addr_output_row.plus(1), true);
        selectInnerLoop(p, s, null, &g.sort, &g.distinct, g.dest, addr_output_row.plus(1), addr_set_abort);
        _ = aux.emit(v, .Return, .{reg_output_row});

        // The subroutine resetting the accumulators.
        aux.place(v, reset);
        resetAccumulator(p, agg);
        _ = aux.emit(v, .Integer, .{ 0, use_flag });
        _ = aux.emit(v, .Return, .{reg_reset});

        if (!dist_flag.isEmpty() and e_dist != int.WHERE_DISTINCT.NOOP) {
            const f = &agg.funcs.items[0];
            fixDistinctOpenEph(p, f.distinct, f.i_dist_addr);
        }
    }

    /// The GROUP BY rows read back from the sorter: the pseudo-table
    /// cursor reading a sorted row, and the register of that row.
    const SortedGroups = struct {
        ptab: Cursor,
        out: Reg,
    };

    /// The loop `w` does not deliver the rows in GROUP BY order: put each
    /// row's GROUP BY terms and the columns the aggregates read into the
    /// GROUP BY sorter, end the loop, and sort.
    fn sortGroupByRows(g: *SelectGen, w: *where_mod.WhereInfo, gb: *ExprList, agg: *AggInfo, addr_end: Label) SortedGroups {
        const p = g.p;
        const v = g.v;
        const sorting_idx = agg.sorting_idx;
        const n_gb: i32 = @intCast(gb.len());
        const addr_exp = aux.explain(p, false, "USE TEMP B-TREE FOR {s}", .{if (g.distinct.mode != .none and !g.s.sel_flags.Distinct) "DISTINCT" else "GROUP BY"});
        var n_col: i32 = n_gb;
        var j: i32 = n_gb;
        for (agg.cols.items) |c| {
            if (c.i_sorter_column >= j) {
                n_col += 1;
                j += 1;
            }
        }
        {
            const temps = p.tempScope();
            defer temps.end(p);
            const key = p.tempRange(n_col);
            ec.codeExprList(p, gb, key, .{});
            j = n_gb;
            agg.direct_mode = true;
            for (agg.cols.items) |c| {
                if (c.i_sorter_column >= j) {
                    ec.exprCode(p, c.c_expr, key.at(j));
                    j += 1;
                }
            }
            agg.direct_mode = false;
            const record = p.temp();
            aux.scanStatusCounters(v, addr_exp, null, aux.here(v));
            _ = aux.emit(v, .MakeRecord, .{ key, n_col, record });
            _ = aux.emit(v, .SorterInsert, .{ sorting_idx, record });
            aux.scanStatusRange(v, addr_exp, .{ .span = .{ .start = aux.here(v).plus(-2) } });
        }
        where_mod.whereEnd(w);
        const sort_ptab = p.newCursor();
        agg.sorting_idx_ptab = sort_ptab;
        const sort_out = p.newReg();
        aux.scanStatusCounters(v, addr_exp, aux.here(v), null);
        _ = aux.emit(v, .OpenPseudo, .{ sort_ptab, sort_out, n_col });
        _ = aux.emit(v, .SorterSort, .{ sorting_idx, addr_end });
        agg.use_sorting_idx = true;
        aux.scanStatusRange(v, addr_exp, .{ .cursor = sort_ptab });
        aux.scanStatusRange(v, addr_exp, .{ .cursor = sorting_idx });
        return .{ .ptab = sort_ptab, .out = sort_out };
    }

    /// Load the current row's GROUP BY terms into `b_mem`, from the sorter
    /// or by evaluating them. A result column that is a GROUP BY term
    /// becomes a read of `a_mem`, the terms of the current group.
    fn loadGroupByTerms(g: *SelectGen, gb: *ExprList, agg: *AggInfo, sorted: ?SortedGroups, a_mem: Reg, b_mem: Reg) void {
        const p = g.p;
        const v = g.v;
        if (sorted) |so| _ = aux.emit(v, .SorterData, .{ agg.sorting_idx, so.out, so.ptab });
        for (gb.slice(), 0..) |item, jj| {
            const j: i32 = @intCast(jj);
            const order_by_col = item.u.x.order_by_col;
            if (sorted) |so| {
                _ = aux.emit(v, .Column, .{ so.ptab, j, b_mem.at(j) });
            } else {
                agg.direct_mode = true;
                ec.exprCode(p, item.expr, b_mem.at(j));
            }
            if (order_by_col != 0) {
                var x = g.e_list.at(order_by_col - 1).expr.?;
                var base = expr_mod.skipCollateAndLikely(x);
                while (base != null and base.?.op == TK.IF_NULL_ROW) {
                    x = base.?.left.?;
                    base = expr_mod.skipCollateAndLikely(x);
                }
                if (base) |b| if (b.op != TK.AGG_COLUMN and b.op != TK.REGISTER) {
                    expr_mod.toRegister(x, a_mem.at(j));
                };
            }
        }
    }

    /// Aggregates without GROUP BY: one group, whose row is output once
    /// the loop (or OP_Count) has computed the aggregates.
    fn codeSingleGroup(g: *SelectGen, agg: *AggInfo, min_max: ?MinMax, addr_end: Label) Error!void {
        const p = g.p;
        const v = g.v;
        const s = g.s;
        if (isSimpleCount(s, agg)) |t| {
            g.codeSimpleCount(t, agg);
        } else {
            // The general case.
            const min_max_flag: WHERE = if (min_max) |m| m.flag else WHERE.ORDERBY_NORMAL;
            const min_max_order_by: ?*ExprList = if (min_max) |m| m.order_by else null;
            var reg_acc: Reg = .none;
            var distinct_list: ?*ExprList = null;
            var dist_flag: WHERE = .{};
            // regAcc is 0 for the first row and 1 after, so that the
            // accumulators are set once (unless min() or max() set them).
            if (agg.n_accumulator != 0) {
                const has_minmax = for (agg.funcs.items) |f| {
                    if (f.f_expr.flags.WinFunc) continue;
                    if (f.func.?.func_flags.NEEDCOLL) break true;
                } else false;
                if (!has_minmax) {
                    reg_acc = p.newReg();
                    _ = aux.emit(v, .Integer, .{ 0, reg_acc });
                }
            } else if (agg.funcs.items.len == 1 and agg.funcs.items[0].distinct != .none) {
                distinct_list = agg.funcs.items[0].f_expr.x.list;
                if (distinct_list != null) dist_flag = .{ .WANT_DISTINCT = true, .AGG_DISTINCT = true };
            }
            assignAggregateRegisters(p, agg);
            resetAccumulator(p, agg);

            const w = where_mod.whereBegin(p, g.tab_list, g.where, min_max_order_by, distinct_list, s, min_max_flag.with(dist_flag), .none) orelse return error.ParseFailed;
            const e_dist = where_mod.isDistinct(w);
            updateAccumulator(p, reg_acc, agg, e_dist, .here);
            if (e_dist != int.WHERE_DISTINCT.NOOP and agg.funcs.items.len > 0) {
                const f = &agg.funcs.items[0];
                fixDistinctOpenEph(p, f.distinct, f.i_dist_addr);
            }
            if (!reg_acc.isNone()) _ = aux.emit(v, .Integer, .{ 1, reg_acc });
            if (!min_max_flag.isEmpty()) where_mod.minMaxOptEarlyOut(v, w);
            where_mod.whereEnd(w);
            finalizeAggFunctions(p, agg);
        }

        g.sort.order_by = null;
        ec.exprIfFalse(p, g.having, addr_end, true);
        selectInnerLoop(p, s, null, null, null, g.dest, addr_end, addr_end);
    }

    /// "SELECT count(*) FROM <tbl>": OP_Count on the table or its smallest
    /// index.
    fn codeSimpleCount(g: *SelectGen, t: *Table, agg: *AggInfo) void {
        const p = g.p;
        const v = g.v;
        const db = p.db;
        const i_db: usize = @intCast(prepare.schemaToIndex(db, t.schema));
        const csr = p.newCursor();
        var key_info: ?*KeyInfo = null;
        var best: ?*Index = null;
        var i_root = t.tnum;
        build.codeVerifySchema(p, i_db);
        build.tableLock(p, i_db, t.tnum, false, t.name);
        if (!t.hasRowid()) best = build.primaryKeyIndex(t);
        if (!g.tab_list.at(0).fg.not_indexed) {
            var idx = t.index;
            while (idx) |ix| : (idx = ix.next) {
                if (!ix.unordered and ix.sz_idx_row < t.sz_tab_row and ix.part_idx_where == null and
                    (best == null or ix.sz_idx_row < best.?.sz_idx_row))
                {
                    best = ix;
                }
            }
        }
        if (best) |b| {
            i_root = b.tnum;
            key_info = build.keyInfoOfIndex(p, b);
        }
        _ = aux.emitInt(v, .OpenRead, .{ csr, i_root, i_db }, 1);
        if (key_info) |k| aux.changeP4(v, null, .{ .keyinfo = k });
        assignAggregateRegisters(p, agg);
        _ = aux.emit(v, .Count, .{ csr, agg.funcReg(0) });
        _ = aux.emit(v, .Close, .{csr});
        explainSimpleCount(p, t, best);
    }
};

/// A min() or max() aggregate that the loop finds with an ORDER BY.
const MinMax = struct {
    /// WHERE_ORDERBY_MIN or WHERE_ORDERBY_MAX.
    flag: WHERE,
    order_by: *ExprList,
};

/// Port of minMaxQuery(): if `func` is min() or max() of one argument,
/// the WHERE flag and the ORDER BY that let the loop find the value;
/// else null.
fn minMaxQuery(p: *Parse, func: *Expr) Oom!?MinMax {
    std.debug.assert(func.op == TK.AGG_FUNCTION);
    const list = func.x.list orelse return null;
    if (list.len() != 1 or func.flags.WinFunc or p.db.optDisabled(int.OPT.MinMaxOpt)) return null;
    const name = func.token();
    var flag: WHERE = undefined;
    var sort_flags: u8 = 0;
    if (ctype.eqlNoCase(name, "min")) {
        flag = .{ .ORDERBY_MIN = true };
        if (expr_mod.canBeNull(list.at(0).expr.?)) sort_flags = int.KeyInfoOrder.bignull;
    } else if (ctype.eqlNoCase(name, "max")) {
        flag = .{ .ORDERBY_MAX = true };
        sort_flags = int.KeyInfoOrder.desc;
    } else {
        return null;
    }
    const ob = (try expr_mod.listDup(p.arena, list)).?;
    ob.at(0).fg.sort_flags = sort_flags;
    return .{ .flag = flag, .order_by = ob };
}

/// Port of explainTempTable().
fn explainTempTable(p: *Parse, usage: []const u8) void {
    _ = aux.explain(p, false, "USE TEMP B-TREE FOR {s}", .{usage});
}

/// Port of explainSimpleCount(): the EXPLAIN QUERY PLAN line of
/// "SELECT count(*) FROM <tbl>".
fn explainSimpleCount(p: *Parse, t: *Table, idx: ?*Index) void {
    if (p.explain != .query_plan) return;
    const cover = if (idx) |ix| t.hasRowid() or !ix.isPrimaryKey() else false;
    _ = aux.explain(p, false, "SCAN {s}{s}{s}", .{ t.name, if (cover) " USING COVERING INDEX " else "", if (cover) idx.?.name else "" });
}

/// BTREE_UNORDERED: P5 of OP_OpenEphemeral for a table only used for
/// lookups.
const BTREE_UNORDERED: u16 = 8;

/// Port of sameSrcAlias(): the target of UPDATE ... FROM appears again in
/// the FROM clause (or its subqueries).
fn sameSrcAlias(p0: *SrcItem, src: *SrcList) bool {
    for (src.slice()) |*p1| {
        if (p0 != p1) {
            if (p0.s_tab == p1.s_tab and ctype.eqlNoCase(p0.alias orelse "", p1.alias orelse "")) return true;
            if (p1.fg.is_subquery and p1.u4.subq.?.select.sel_flags.NestedFrom and
                sameSrcAlias(p0, p1.u4.subq.?.select.src.?))
            {
                return true;
            }
        }
    }
    return false;
}

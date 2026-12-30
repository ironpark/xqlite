//! Building and running programs (port of the first half of vdbeaux.c):
//! adding instructions and labels, preparing a program to run, halting
//! with commit or rollback, and resetting and deleting statements.
//!
//! As in C, the instruction builders do not fail: running out of memory
//! sets `db.malloc_failed`, which the caller checks when the program is
//! complete.

const std = @import("std");
const vi = @import("vdbe_int.zig");
const mem = @import("mem.zig");
const int = @import("../sql/sqlite_int.zig");
const util = @import("../sql/util.zig");
const main_mod = @import("../sql/main.zig");
pub const operand = @import("operand.zig");

const Vdbe = vi.Vdbe;
const Op = vi.Op;
const P4 = vi.P4;
const Mem = vi.Mem;
const MEM = vi.MEM;
const OP = vi.OP;
const VdbeCursor = vi.VdbeCursor;
const VdbeFrame = vi.VdbeFrame;
const Parse = int.Parse;
const Sqlite3 = int.Sqlite3;
const RC = int.RC;
const OE = int.OE;
const Reg = operand.Reg;
const Addr = operand.Addr;
const Cursor = operand.Cursor;

/// Port of sqlite3VdbeCreate(): a new program for `p`, starting with
/// OP_Init.
pub fn create(p: *Parse) error{OutOfMemory}!*Vdbe {
    const db = p.db;
    const v = try db.gpa.create(Vdbe);
    v.* = .{ .db = db, .arena = std.heap.ArenaAllocator.init(db.gpa) };
    if (db.vdbe) |first| first.prev = v;
    v.next = db.vdbe;
    db.vdbe = v;
    v.parse = p;
    p.vdbe = v;
    std.debug.assert(p.labels.items.len == 0 and p.n_label == 0);
    _ = emit(v, .Init, .{ 0, Addr.from(1) });
    return v;
}

/// Port of sqlite3VdbeError(): set the error message of `v`, in the
/// connection's memory (zErrMsg). Out of memory, the message is cleared
/// and the connection records the OOM, which makes the statement fail with
/// NOMEM (as sqlite3VMPrintf() does).
pub fn vdbeError(v: *Vdbe, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrintSentinel(v.db.gpa, fmt, args, 0) catch blk: {
        v.db.oomFault();
        break :blk null;
    };
    setErrMsg(v, msg);
}

/// Replace the error message of `v` with `msg` (from db.gpa, or null),
/// freeing the old one.
pub fn setErrMsg(v: *Vdbe, msg: ?[:0]u8) void {
    if (v.err_msg) |old| v.db.gpa.free(old);
    v.err_msg = msg;
    v.err_state = null;
}

/// vdbeError() of an error whose ErrorState is known.
pub fn vdbeErrorState(v: *Vdbe, state: int.ErrorState, comptime fmt: []const u8, args: anytype) void {
    vdbeError(v, fmt, args);
    if (v.err_msg != null) v.err_state = state;
}

/// vdbeErrorState() of an error about `names` (int.ErrorNames).
pub fn vdbeErrorNames(v: *Vdbe, state: int.ErrorState, names: int.ErrorNames, msg: []const u8) void {
    var st = state;
    st.names = v.db.xq.error_names.record(v.db.gpa, names);
    vdbeErrorState(v, st, "{s}", .{msg});
}

/// Port of sqlite3VdbeSetSql().
pub fn setSql(v: *Vdbe, z: []const u8, prep_flags: int.PrepFlags) void {
    v.prep_flags = prep_flags;
    if (!prep_flags.save_sql) {
        v.expmask = 0;
        v.smimask = 0;
    }
    // From the connection, not the statement's arena: sqlite3VdbeSwap()
    // leaves each statement its own text.
    v.sql = v.db.gpa.dupeSentinel(u8, z, 0) catch null;
}

/// Append the instruction `op` with the operands `args` (P1, P2 and P3,
/// those at the end left out being 0), each of the type OP.kinds()
/// gives it: a Reg, a Cursor, a Label or Addr to jump to, or a number.
/// Returns its address.
pub fn emit(v: *Vdbe, comptime op: OP, args: anytype) Addr {
    return emitShaped(v, op, op, comptime op.kinds(), args);
}

/// emit() with P4.
pub fn emit4(v: *Vdbe, comptime op: OP, args: anytype, p4: P4) Addr {
    const addr = emit(v, op, args);
    changeP4(v, addr, p4);
    return addr;
}

/// emit() with a number as P4 (sqlite3VdbeAddOp4Int()).
pub fn emitInt(v: *Vdbe, comptime op: OP, args: anytype, p4: i32) Addr {
    return emit4(v, op, args, .{ .int32 = p4 });
}

/// emit() with a copy of `z` as P4 (P4_DYNAMIC).
pub fn emitStr(v: *Vdbe, comptime op: OP, args: anytype, z: ?[]const u8) Addr {
    const addr = emit(v, op, args);
    changeP4Str(v, addr, z);
    return addr;
}

/// emit() with P5, of the type of the opcode's P5 (OP.P5(): the flags of
/// its family, p5.zig, or a number).
pub fn emit5(v: *Vdbe, comptime op: OP, args: anytype, p5: op.P5()) Addr {
    const addr = emit(v, op, args);
    setP5At(v, addr, p5);
    return addr;
}

/// emit4() with P5.
pub fn emit45(v: *Vdbe, comptime op: OP, args: anytype, p4: P4, p5: op.P5()) Addr {
    const addr = emit4(v, op, args, p4);
    setP5At(v, addr, p5);
    return addr;
}

/// emitStr() with P5.
pub fn emitStr5(v: *Vdbe, comptime op: OP, args: anytype, z: ?[]const u8, p5: op.P5()) Addr {
    const addr = emitStr(v, op, args, z);
    setP5At(v, addr, p5);
    return addr;
}

/// P5 of the instruction just added at `addr`, whose type the caller's
/// signature checked. Nothing after an allocation failure, which may
/// have left the instruction out.
fn setP5At(v: *Vdbe, addr: Addr, x: anytype) void {
    if (v.db.malloc_failed) return;
    getOp(v, addr).p5 = vi.p5.int(x);
}

/// emit() for an opcode chosen when the statement is compiled (OP_NotExists
/// or OP_NotFound, by the kind of table): `shape` is what the operands of
/// every opcode `op` can be are, and the arguments are checked against it.
pub fn emitAny(v: *Vdbe, op: OP, comptime shape: [3]operand.Kind, args: anytype) Addr {
    std.debug.assert(std.meta.eql(op.kinds(), shape));
    return emitShaped(v, op, null, shape, args);
}

/// emitAny() with P4.
pub fn emitAny4(v: *Vdbe, op: OP, comptime shape: [3]operand.Kind, args: anytype, p4: P4) Addr {
    const addr = emitAny(v, op, shape, args);
    changeP4(v, addr, p4);
    return addr;
}

/// emitAny() with a number as P4.
pub fn emitAnyInt(v: *Vdbe, op: OP, comptime shape: [3]operand.Kind, args: anytype, p4: i32) Addr {
    return emitAny4(v, op, shape, args, .{ .int32 = p4 });
}

/// The operands `args` of `op` checked against `shape` (`name` is the
/// opcode in the compile errors, if it is known then).
fn emitShaped(v: *Vdbe, op: OP, comptime name: ?OP, comptime shape: [3]operand.Kind, args: anytype) Addr {
    if (args.len > 3) @compileError("more than P1, P2 and P3");
    inline for (args.len..3) |n| if (shape[n] == .cursor) @compileError("P" ++ .{'1' + n} ++ " is a cursor: Cursor.first for cursor 0");
    var p: [3]i32 = .{ 0, 0, 0 };
    inline for (args, 0..) |arg, n| p[n] = operand.value(name, n, shape[n], arg);
    return .from(addOp3(v, op, p[0], p[1], p[2]));
}

/// The address of the next instruction (sqlite3VdbeCurrentAddr()).
pub fn here(v: *Vdbe) Addr {
    std.debug.assert(v.e_vdbe_state == .init);
    return .from(v.nOp());
}

/// The jump at `addr` goes to the next instruction (sqlite3VdbeJumpHere()).
pub fn landHere(v: *Vdbe, addr: Addr) void {
    setJump(v, addr, here(v));
}

/// The jump at `addr` goes to `to`, a Label, an Addr or a Jump: P2 of an
/// instruction already coded (sqlite3VdbeChangeP2() with a jump target).
pub fn setJump(v: *Vdbe, addr: Addr, to: anytype) void {
    changeP2(v, addr, operand.Jump.of(to).int());
}

/// A new label (sqlite3VdbeMakeLabel()): a negative number until the
/// program is finished.
pub fn newLabel(p: *Parse) operand.Label {
    p.n_label -= 1;
    return .from(p.n_label);
}

/// The next instruction is where `label` is (sqlite3VdbeResolveLabel()).
pub fn place(v: *Vdbe, label: operand.Label) void {
    const p = v.parse.?;
    const j: usize = @intCast(~label.int());
    std.debug.assert(j < -p.n_label);
    while (p.labels.items.len <= j) {
        p.labels.append(p.arena, -1) catch {
            p.db.oomFault();
            return;
        };
    }
    std.debug.assert(p.labels.items[j] == -1);
    p.labels.items[j] = v.nOp();
}

/// emit() with every operand a number and the opcode chosen at run time:
/// for a copy of an instruction already coded, whose operands cannot be
/// typed. Code that knows its opcode, or the shape of the opcodes it
/// chooses from, uses emit() or emitAny().
pub fn emitRaw(v: *Vdbe, op: OP, p1: i32, p2: i32, p3: i32) Addr {
    return .from(addOp3(v, op, p1, p2, p3));
}

/// Port of sqlite3VdbeAddOp3(): append an instruction; returns its
/// address. The layer under emit(), emitAny() and emitRaw().
fn addOp3(v: *Vdbe, op: OP, p1: i32, p2: i32, p3: i32) i32 {
    std.debug.assert(v.e_vdbe_state == .init);
    const i = v.nOp();
    if (v.ops.items.len >= @as(usize, @intCast(v.db.limit(.vdbe_op)))) {
        v.db.oomFault();
        return i;
    }
    v.ops.append(v.alloc(), .{ .opcode = op, .p1 = p1, .p2 = p2, .p3 = p3 }) catch {
        v.db.oomFault();
    };
    return i;
}

/// Port of sqlite3VdbeAddInt64(): OP_Int64 with the value in P1 and P3.
pub fn addInt64(v: *Vdbe, dest: Reg, val: i64) Addr {
    const u: u64 = @bitCast(val);
    return emit(v, .Int64, .{ @as(i32, @bitCast(@as(u32, @truncate(u)))), dest, @as(i32, @bitCast(@as(u32, @truncate(u >> 32)))) });
}

/// Port of sqlite3VdbeAddDouble(): OP_Real with the bits in P1 and P3.
pub fn addDouble(v: *Vdbe, dest: Reg, val: f64) Addr {
    const u: u64 = @bitCast(val);
    return emit(v, .Real, .{ @as(i32, @bitCast(@as(u32, @truncate(u)))), dest, @as(i32, @bitCast(@as(u32, @truncate(u >> 32)))) });
}

/// Port of sqlite3VdbeLoadString().
pub fn loadString(v: *Vdbe, dest: Reg, z: []const u8) Addr {
    return emitStr(v, .String8, .{ 0, dest }, z);
}

/// One value of `multiLoad`.
pub const LoadValue = union(enum) { s: ?[]const u8, i: i32 };

/// Port of sqlite3VdbeMultiLoad(): load consecutive registers from `dest`
/// and, unless `no_result_row`, emit OP_ResultRow for them.
pub fn multiLoad(v: *Vdbe, dest: Reg, values: []const LoadValue, no_result_row: bool) void {
    for (values, 0..) |val, i| {
        const reg = dest.at(i);
        switch (val) {
            .s => |z| _ = if (z) |s| emitStr(v, .String8, .{ 0, reg }, s) else emit(v, .Null, .{ 0, reg }),
            .i => |n| _ = emit(v, .Integer, .{ n, reg }),
        }
    }
    if (!no_result_row) _ = emit(v, .ResultRow, .{ dest, values.len });
}

/// Port of sqlite3VdbeAddFunctionCall(): OP_Function, or OP_PureFunc when
/// `call_ctx` (the NC_SelfRef flags of the expression) is not empty, with
/// a context for `func`.
pub fn addFunctionCall(p: *Parse, p1: i32, p2: Reg, p3: Reg, n_arg: i32, func: *const int.FuncDef, call_ctx: vi.FuncP5) Addr {
    return addFunctionCallColl(p, p1, p2, p3, n_arg, func, call_ctx, null);
}

/// addFunctionCall() of a function that needs a collation
/// (SQLITE_FUNC_NEEDCOLL): `coll` goes in the context of the call, where
/// C puts an OP_CollSeq before it.
pub fn addFunctionCallColl(p: *Parse, p1: i32, p2: Reg, p3: Reg, n_arg: i32, func: *const int.FuncDef, call_ctx: vi.FuncP5, coll: ?*const int.CollSeq) Addr {
    const v = p.vdbe.?;
    const a = v.alloc();
    const ctx = a.create(vi.Context) catch {
        p.db.oomFault();
        return .from(0);
    };
    const argv = a.alloc(*vi.Mem, @intCast(n_arg)) catch {
        p.db.oomFault();
        return .from(0);
    };
    // C sets pOut to 0 so that the first OP_Function binds the arguments;
    // `out` cannot be null, so `vdbe` (null until then) says so instead.
    // Do not compare `out` before that: in ReleaseFast it holds whatever
    // the allocation held, such as the `out` of a freed context whose
    // registers were at the same address (argv then stays unset).
    ctx.* = .{ .out = undefined, .func = func, .argv = argv, .i_op = v.nOp(), .vdbe = null, .coll = coll };
    const addr = emitAny4(v, if (!call_ctx.isEmpty()) OP.PureFunc else OP.Function, .{ .int, .reg, .reg }, .{ p1, p2, p3 }, .{ .funcctx = ctx });
    changeP5(v, call_ctx);
    main_mod.mayAbort(p);
    return addr;
}

/// An OP_AggStep (OP_AggInverse if `inverse`) of `func` on the `n_arg`
/// registers from `args` into the accumulator `accum`. A function that
/// needs a collation (SQLITE_FUNC_NEEDCOLL) gets `coll` in the context of
/// its calls, made here (C: P4_FUNCDEF, the context made by the first
/// run, the collation in the P4 of an OP_CollSeq before the step). The
/// first run completes the context and makes the opcode OP_AggStep1.
pub fn addAggStep(p: *Parse, inverse: bool, args: Reg, accum: Reg, n_arg: i32, func: *const int.FuncDef, coll: ?*const int.CollSeq) void {
    const v = p.vdbe.?;
    const a = v.alloc();
    const ctx = a.create(vi.Context) catch return p.db.oomFault();
    const argv = a.alloc(*vi.Mem, @intCast(n_arg)) catch return p.db.oomFault();
    ctx.* = .{ .out = undefined, .func = func, .argv = argv, .i_op = v.nOp(), .vdbe = null, .coll = coll };
    _ = emitAny4(v, if (inverse) OP.AggInverse else OP.AggStep, .{ .int, .reg, .reg }, .{ @intFromBool(inverse), args, accum }, .{ .funcctx = ctx });
    changeP5(v, @as(u16, @intCast(n_arg)));
}

/// Port of sqlite3VdbeExplainParent(): the current EXPLAIN QUERY PLAN
/// node, or 0.
pub fn explainParent(p: *Parse) i32 {
    if (p.addr_explain == 0) return 0;
    return getOp(p.vdbe.?, .from(p.addr_explain)).p2;
}

/// Port of sqlite3VdbeExplain(): an OP_Explain line for EXPLAIN QUERY PLAN,
/// made the parent of later lines if `push`. Only when EXPLAIN QUERY PLAN
/// is running, or the statement records scan status: its address, null
/// if none was coded.
pub fn explain(p: *Parse, push: bool, comptime fmt: []const u8, args: anytype) ?Addr {
    if (p.explain != .query_plan and !isStmtScanStatus(p.db)) return null;
    const v = p.vdbe.?;
    const msg = std.fmt.allocPrintSentinel(v.alloc(), fmt, args, 0) catch {
        p.db.oomFault();
        return null;
    };
    const this = v.nOp();
    const addr = emit4(v, .Explain, .{ this, p.addr_explain }, .{ .z = msg });
    if (push) p.addr_explain = this;
    scanStatus(v, addr, null, null, 0, null);
    return addr;
}

// ============================================================ scan status

/// IS_STMT_SCANSTATUS(): statements are compiled to record
/// sqlite3_stmt_scanstatus() data (SQLITE_DBCONFIG_STMT_SCANSTATUS). In
/// C this needs SQLITE_ENABLE_STMT_SCANSTATUS, whose builds turn it on by
/// default; here it is off by default, so that statements are compiled
/// as by SQLite's default build (no OP_Explain, no counters) unless asked.
pub inline fn isStmtScanStatus(db: *const Sqlite3) bool {
    return db.flags.StmtScanStatus;
}

/// The number kept in vi.ScanStatus for an address that may be none: 0.
fn scanAddr(a: ?Addr) i32 {
    return if (a) |x| x.int() else 0;
}

/// Port of sqlite3VdbeScanStatus(): add an entry for
/// sqlite3_stmt_scanstatus(). `addr_explain` is the OP_Explain of the
/// entry (null: none, as for a MULTI-INDEX OR loop); `addr_loop` and
/// `addr_visit` are the instructions counting the loops and the rows
/// visited.
pub fn scanStatus(v: *Vdbe, addr_explain: ?Addr, addr_loop: ?Addr, addr_visit: ?Addr, n_est: i16, name: ?[]const u8) void {
    if (!isStmtScanStatus(v.db)) return;
    const z: ?[:0]const u8 = if (name) |n| v.alloc().dupeSentinel(u8, n, 0) catch null else null;
    v.scans.append(v.alloc(), .{
        .addr_explain = scanAddr(addr_explain),
        .addr_loop = scanAddr(addr_loop),
        .addr_visit = scanAddr(addr_visit),
        .n_est = n_est,
        .name = z,
    }) catch v.db.oomFault();
}

/// The latest entry of the OP_Explain at `addr_explain`; null finds the
/// latest entry without one, as 0 does in C.
fn findScan(v: *Vdbe, addr_explain: ?Addr) ?*vi.ScanStatus {
    var i = v.scans.items.len;
    while (i > 0) {
        i -= 1;
        if (v.scans.items[i].addr_explain == scanAddr(addr_explain)) return &v.scans.items[i];
    }
    return null;
}

/// Instructions whose cycles count toward an entry of
/// sqlite3_stmt_scanstatus() (the two forms of C's
/// sqlite3VdbeScanStatusRange() arguments).
pub const ScanRange = union(enum) {
    /// The instructions from `start` to `end`, both included (null: the
    /// last one coded).
    span: struct { start: Addr, end: ?Addr = null },
    /// Every instruction on the cursor that counts cycles (OPFLG_NCYCLE);
    /// C passes -1 and the cursor.
    cursor: Cursor,
};

/// Port of sqlite3VdbeScanStatusRange(): add `range` to the cycles of the
/// entry of the OP_Explain at `addr_explain`.
pub fn scanStatusRange(v: *Vdbe, addr_explain: ?Addr, range: ScanRange) void {
    if (!isStmtScanStatus(v.db)) return;
    const scan = findScan(v, addr_explain) orelse return;
    const start: i32, const end: i32 = switch (range) {
        .span => |r| .{ r.start.int(), if (r.end) |e| e.int() else v.nOp() - 1 },
        .cursor => |c| .{ -1, c.int() },
    };
    var i: usize = 0;
    while (i < scan.addr_range.len) : (i += 2) {
        if (scan.addr_range[i] == 0) {
            scan.addr_range[i] = start;
            scan.addr_range[i + 1] = end;
            break;
        }
    }
}

/// Port of sqlite3VdbeScanStatusCounters(): the instructions counting
/// the loops and the rows visited of the entry at `addr_explain` (null,
/// or address 0: left as they are).
pub fn scanStatusCounters(v: *Vdbe, addr_explain: ?Addr, addr_loop: ?Addr, addr_visit: ?Addr) void {
    if (!isStmtScanStatus(v.db)) return;
    const scan = findScan(v, addr_explain) orelse return;
    if (scanAddr(addr_loop) > 0) scan.addr_loop = scanAddr(addr_loop);
    if (scanAddr(addr_visit) > 0) scan.addr_visit = scanAddr(addr_visit);
}

/// Port of sqlite3VdbeExplainPop().
pub fn explainPop(p: *Parse) void {
    p.addr_explain = explainParent(p);
}

/// Port of sqlite3VdbeAddParseSchemaOp(): reread the schema entries
/// matching `where` (all if null).
pub fn addParseSchemaOp(v: *Vdbe, i_db: i32, where: ?[]const u8, p5: u16) void {
    _ = emitStr5(v, .ParseSchema, .{i_db}, where, p5);
    for (0..v.db.dbs.items.len) |j| usesBtree(v, @intCast(j));
    main_mod.mayAbort(v.parse.?);
}

/// Port of sqlite3VdbeEndCoroutine(): end a co-routine; it gets its own
/// temporary registers.
pub fn endCoroutine(v: *Vdbe, reg_yield: Reg) void {
    _ = emit(v, .EndCoroutine, .{reg_yield});
    v.parse.?.forgetTemps();
}

/// Port of sqlite3VdbeRunOnlyOnce().
pub fn runOnlyOnce(v: *Vdbe) void {
    _ = emit(v, .Expire, .{ 1, 1 });
}

/// Port of sqlite3VdbeReusable(): undo `runOnlyOnce`.
pub fn reusable(v: *Vdbe) void {
    for (v.ops.items[1..]) |op| {
        if (op.opcode == OP.Expire) {
            v.ops.items[1].opcode = OP.Noop;
            break;
        }
    }
}

/// Port of resolveP2Values(): replace labels in jump operands by
/// addresses, and work out whether the program reads or writes. Then,
/// not in C, thread the jumps: a jump (P2 of a jump opcode, P1 and P3 of
/// OP_Jump) to an OP_Goto goes where the Goto goes (`jumpTarget`). The
/// Gotos stay, so no address moves.
fn resolveP2Values(v: *Vdbe, max_vtab_args: *i32) void {
    const p = v.parse.?;
    v.read_only = true;
    v.is_reader = false;
    var i = v.ops.items.len;
    while (i > 0) {
        i -= 1;
        const op = &v.ops.items[i];
        switch (op.opcode.info().access) {
            .none => {},
            .read => v.is_reader = true,
            .write => {
                v.read_only = false;
                v.is_reader = true;
            },
            .write_if_p2 => {
                if (op.p2 != 0) v.read_only = false;
                v.is_reader = true;
            },
        }
        switch (op.opcode) {
            // The first instruction; its P2 is an address already.
            OP.Init => break,
            OP.VUpdate => max_vtab_args.* = @max(max_vtab_args.*, op.p2),
            OP.VFilter => max_vtab_args.* = @max(max_vtab_args.*, v.ops.items[i - 1].p1),
            else => {},
        }
        if (op.opcode.props().jump and op.p2 < 0) op.p2 = p.labels.items[@intCast(~op.p2)];
    }
    p.labels.clearRetainingCapacity();
    p.n_label = 0;
    for (v.ops.items) |*op| {
        if (op.opcode.props().jump) op.p2 = jumpTarget(v, op.p2);
        if (op.opcode == OP.Jump) {
            op.p1 = jumpTarget(v, op.p1);
            op.p3 = jumpTarget(v, op.p3);
        }
    }
}

/// Where a jump to `to` ends up, past the OP_Gotos it lands on. Only a
/// Goto that jumps forward is passed: a backward one closes a loop and
/// checks for an interrupt, and following forward ones always ends. P2 0
/// (OP_Init, or "no jump" with OPFLG_JUMP0) and the address after the
/// last instruction stay, and so does a Goto that counts the loops or the
/// rows of sqlite3_stmt_scanstatus().
fn jumpTarget(v: *const Vdbe, addr: i32) i32 {
    var to = addr;
    while (to > 0 and to < v.ops.items.len) {
        const op = v.ops.items[@intCast(to)];
        if (op.opcode != OP.Goto or op.p2 <= to) break;
        for (v.scans.items) |s| if (s.addr_loop == to or s.addr_visit == to) return to;
        to = op.p2;
    }
    return to;
}

/// Port of sqlite3VdbeReprepareOnBind(): the plan depends on the value
/// bound to ?`i_var`, so binding another value expires the statement;
/// with `small_int`, only a change to or from the integer 0 or 1 does
/// (smimask).
pub fn reprepareOnBind(v: *Vdbe, i_var: i32, small_int: bool) void {
    std.debug.assert(i_var > 0);
    const m = varMask(@intCast(i_var - 1));
    if (small_int) {
        if (v.expmask & m == 0) v.smimask |= m;
    } else {
        v.smimask &= ~m;
    }
    v.expmask |= m;
}

/// The expmask bit of parameter `i` (from 0): the last bit stands for
/// all from the 32nd on.
pub fn varMask(i: usize) u32 {
    return if (i >= 31) 0x80000000 else @as(u32, 1) << @intCast(i);
}

/// Port of sqlite3VdbeGetBoundValue(): a copy of the value bound to
/// ?`i_var` of `v` (the statement being reprepared) with affinity `aff`,
/// or null if there is none or it is NULL. The caller releases it.
pub fn getBoundValue(v_opt: ?*Vdbe, i_var: i32, aff: u8) ?Mem {
    std.debug.assert(i_var > 0);
    const v = v_opt orelse return null;
    const from = &v.vars[@intCast(i_var - 1)];
    if (from.flags.Null) return null;
    var m: Mem = .{ .db = v.db, .flags = .{ .Null = true } };
    mem.copy(&m, from) catch return null;
    mem.applyAffinity(&m, aff, vi.ENC.UTF8) catch {
        mem.release(&m);
        return null;
    };
    return m;
}

pub fn changeOpcode(v: *Vdbe, addr: Addr, opcode: OP) void {
    getOp(v, addr).opcode = opcode;
}

pub fn changeP1(v: *Vdbe, addr: Addr, val: i32) void {
    getOp(v, addr).p1 = val;
}

pub fn changeP2(v: *Vdbe, addr: Addr, val: i32) void {
    getOp(v, addr).p2 = val;
}

pub fn changeP3(v: *Vdbe, addr: Addr, val: i32) void {
    getOp(v, addr).p3 = val;
}

/// Port of sqlite3VdbeChangeP5(): P5 of the last instruction, for an
/// opcode chosen at run time or a P5 set after the instruction (emit5()
/// otherwise): see Op.setP5(). Nothing after an allocation failure, which
/// may have left the instruction out (C then sets P5 of the one before;
/// the statement fails either way).
pub fn changeP5(v: *Vdbe, p5: anytype) void {
    if (v.db.malloc_failed) return;
    getLastOp(v).setP5(p5);
}

/// Port of sqlite3VdbeTypeofColumn(): the OP_Column that loads `dest`, if
/// it is the last instruction, need only load the type.
pub fn typeofColumn(v: *Vdbe, dest: Reg) void {
    const op = getLastOp(v);
    if (op.p3 != dest.int() or op.opcode != OP.Column) return;
    var c = op.p5As(vi.ColumnP5);
    // As C's `p5 |= OPFLAG_TYPEOFARG`: on length() it gives octet_length().
    c.arg = switch (c.arg) {
        .none, .typeof => .typeof,
        .length, .octet_length => .octet_length,
    };
    op.setP5(c);
}

/// Port of sqlite3VdbeJumpHereOrPopInst(): like `landHere`, but drop the
/// jump if it was the last instruction.
pub fn jumpHereOrPopInst(v: *Vdbe, addr: Addr) void {
    if (addr.int() == v.nOp() - 1) {
        const op = v.ops.items[@intCast(addr.int())].opcode;
        std.debug.assert(op == OP.Once or op == OP.If or op == OP.FkIfZero);
        v.ops.items.len -= 1;
    } else {
        landHere(v, addr);
    }
}

/// Port of sqlite3VdbeTakeOpArray(): the finished instructions of `v` go
/// to `program`, with the arena that holds them and their operands.
pub fn takeProgram(v: *Vdbe, program: *vi.SubProgram, max_arg: *i32) void {
    resolveP2Values(v, max_arg);
    program.ops = v.ops.items;
    v.ops = .empty;
    program.mem = v.arena;
    v.arena = .init(v.db.gpa);
}

/// Port of sqlite3VdbeHasSubProgram().
pub fn hasSubProgram(v: *const Vdbe) bool {
    return v.program != null;
}

/// Port of sqlite3VdbeLinkSubProgram().
pub fn linkSubProgram(v: *Vdbe, sub: *vi.SubProgram) void {
    sub.next = v.program;
    v.program = sub;
}

/// Port of sqlite3VdbeChangeToNoop().
pub fn changeToNoop(v: *Vdbe, addr: Addr) bool {
    if (v.db.malloc_failed) return false;
    const op = &v.ops.items[@intCast(addr.int())];
    op.setP4(.notused);
    op.opcode = OP.Noop;
    return true;
}

/// Port of sqlite3VdbeDeletePriorOpcode(): drop the last instruction if
/// it is `op`.
pub fn deletePriorOpcode(v: *Vdbe, op: OP) bool {
    const n = v.ops.items.len;
    if (n > 0 and v.ops.items[n - 1].opcode == op) return changeToNoop(v, .from(@intCast(n - 1)));
    return false;
}

/// Port of sqlite3VdbeChangeP4() for pointer operands; `addr` null means
/// the last instruction.
pub fn changeP4(v: *Vdbe, addr_arg: ?Addr, p4: P4) void {
    // C's freeP4() here has nothing to drop: the references (a VTable's
    // lock, a table's count) are taken only on success.
    if (v.db.malloc_failed) return;
    const addr = if (addr_arg) |a| a.int() else v.nOp() - 1;
    v.ops.items[@intCast(addr)].setP4(p4);
    acquireP4(p4);
}

/// Port of sqlite3VdbeChangeP4() with a string (copied, P4_DYNAMIC).
pub fn changeP4Str(v: *Vdbe, addr: ?Addr, z: ?[]const u8) void {
    const s = z orelse return;
    if (v.db.malloc_failed) return;
    const copy = v.alloc().dupeSentinel(u8, s, 0) catch {
        v.db.oomFault();
        return;
    };
    changeP4(v, addr, .{ .z = copy });
}

/// Port of sqlite3VdbeSetP4KeyInfo(): P4 of the last instruction is the
/// KeyInfo of `idx`.
pub fn setP4KeyInfo(p: *Parse, idx: *int.Index) void {
    const v = p.vdbe.?;
    if (@import("../sql/build.zig").keyInfoOfIndex(p, idx)) |k| appendP4(v, .{ .keyinfo = k });
}

/// Port of sqlite3VdbeAppendP4(): P4 of the last instruction, which has
/// none yet.
pub fn appendP4(v: *Vdbe, p4: P4) void {
    if (v.db.malloc_failed) {
        // freeP4(): of what releaseP4s() would drop, only P4_MEM is
        // owned here (the references are taken on success).
        if (p4 == .mem) mem.release(p4.mem);
        return;
    }
    const op = &v.ops.items[v.ops.items.len - 1];
    std.debug.assert(op.p4type == .notused);
    op.setP4(p4);
    acquireP4(p4);
}

/// Take the references that releaseP4s() drops once `p4` is stored in an
/// instruction: lock a VTable (sqlite3VtabLock(), as sqlite3VdbeChangeP4()
/// does for P4_VTAB) or count a reference to a table (P4_TABLEREF, which
/// C's callers count and sqlite3VdbeAppendP4() frees on failure).
fn acquireP4(p4: P4) void {
    switch (p4) {
        .vtab => |vt| @import("../sql/vtab.zig").lock(vt),
        .tableref => |t| t.n_tab_ref += 1,
        else => {},
    }
}

/// Port of sqlite3VdbeGetOp().
pub fn getOp(v: *Vdbe, addr: Addr) *Op {
    std.debug.assert(v.e_vdbe_state == .init);
    if (v.db.malloc_failed) {
        v.dummy_op = .{ .opcode = @fromBackingInt(0) };
        return &v.dummy_op;
    }
    return &v.ops.items[@intCast(addr.int())];
}

/// The instructions from `start` up to, not including, `end`, to read or
/// change in place; none once out of memory (getOp() would give the dummy
/// instruction). Coding another instruction may move them, so a loop that
/// codes as it goes uses getOp().
pub fn opsBetween(v: *Vdbe, start: Addr, end: Addr) []Op {
    std.debug.assert(v.e_vdbe_state == .init);
    if (v.db.malloc_failed or start.int() >= end.int()) return &.{};
    return v.ops.items[@intCast(start.int())..@intCast(end.int())];
}

/// Port of sqlite3VdbeGetLastOp().
pub fn getLastOp(v: *Vdbe) *Op {
    return getOp(v, .from(v.nOp() - 1));
}

/// Port of sqlite3VdbeDisplayP4(): the P4 column of EXPLAIN.
pub fn displayP4(a: std.mem.Allocator, op: *const Op) error{OutOfMemory}![:0]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    (switch (op.getP4()) {
        .keyinfo => |ki| blk: {
            w.print("k({d}", .{ki.n_key_field}) catch break :blk error.WriteFailed;
            for (0..ki.n_key_field) |j| {
                var coll: []const u8 = if (ki.coll[j]) |c| c.name else "";
                if (std.mem.eql(u8, coll, "BINARY")) coll = "B";
                w.print(",{s}{s}{s}", .{
                    if (ki.sort_flags[j] & int.KeyInfoOrder.desc != 0) "-" else "",
                    if (ki.sort_flags[j] & int.KeyInfoOrder.bignull != 0) "N." else "",
                    coll,
                }) catch break :blk error.WriteFailed;
            }
            break :blk w.writeAll(")");
        },
        .collseq => |c| blk: {
            const encnames = [_][]const u8{ "?", "8", "16LE", "16BE" };
            break :blk w.print("{s}-{s}", .{ c.name[0..@min(c.name.len, 18)], encnames[c.enc] });
        },
        .funcdef => |f| w.print("{s}({d})", .{ f.name, f.n_arg }),
        .funcctx => |ctx| w.print("{s}({d})", .{ ctx.func.name, ctx.func.n_arg }),
        .int32 => |i| w.print("{d}", .{i}),
        .mem => |m| blk: {
            // C prints z as a C string: up to a NUL (in UTF-16 text,
            // after the first byte of an ASCII character).
            if (m.flags.Str) break :blk w.writeAll(m.bytes()[0 .. std.mem.indexOfScalar(u8, m.bytes(), 0) orelse m.bytes().len]);
            if (m.flags.intersects(.{ .Int = true, .IntReal = true })) break :blk w.print("{d}", .{m.u.i});
            if (m.flags.Real) {
                const printf = @import("../sql/printf.zig");
                const s = printf.mprintf(a, "%.16g", &.{.{ .double = m.u.r }}) catch break :blk error.WriteFailed;
                defer a.free(s);
                break :blk w.writeAll(s);
            }
            if (m.flags.Null) break :blk w.writeAll("NULL");
            break :blk w.writeAll("(blob)");
        },
        .intarray => |ai| blk: {
            const n = ai[0];
            for (1..n + 1) |i| w.print("{c}{d}", .{ @as(u8, if (i == 1) '[' else ','), ai[i] }) catch break :blk error.WriteFailed;
            break :blk w.writeAll("]");
        },
        .subprogram => w.writeAll("program"),
        .table, .tableref => |t| w.writeAll(t.name),
        .index => |idx| w.writeAll(idx.name),
        .subrtnsig => |s| w.print("subrtnsig:{d},{s}", .{ s.sel_id, s.aff orelse "" }),
        .vtab => |vt| w.print("vtab:{X}", .{if (vt.vtab) |p| @intFromPtr(p) else 0}),
        .z => |z| w.writeAll(z),
        .notused => {},
    }) catch return error.OutOfMemory;
    return out.toOwnedSliceSentinel(0) catch error.OutOfMemory;
}

/// Port of sqlite3VdbeUsesBtree(): the program uses database `i`.
pub fn usesBtree(v: *Vdbe, i: u5) void {
    v.btree_mask |= @as(u32, 1) << i;
    if (i != 1 and v.db.n_shared != 0) if (v.db.dbs.items[i].bt) |bt| if (bt.sharable) {
        v.lock_mask |= @as(u32, 1) << i;
    };
}

/// Port of sqlite3VdbeEnter(): take the mutexes of the shared caches
/// the statement uses (lock_mask), and make this connection the one
/// they call back, for a run or a halt.
pub inline fn vdbeEnter(v: *Vdbe) void {
    if (v.lock_mask != 0) lockMasked(v, true);
}

/// Port of sqlite3VdbeLeave(): undo vdbeEnter().
pub inline fn vdbeLeave(v: *Vdbe) void {
    if (v.lock_mask != 0) lockMasked(v, false);
}

noinline fn lockMasked(v: *Vdbe, comptime enter: bool) void {
    var m = v.lock_mask;
    while (m != 0) : (m &= m - 1) {
        const i = @ctz(m);
        if (i >= v.db.dbs.items.len) break;
        const bt = v.db.dbs.items[i].bt orelse continue;
        if (enter) bt.lockMutex() else bt.unlockMutex();
    }
}

/// Port of initMemArray().
pub fn initMemArray(cells: []Mem, db: *Sqlite3, f: MEM) void {
    for (cells) |*m| m.* = .{ .flags = f, .db = db };
}

/// Port of releaseMemArray(): free what the cells hold; freed cells
/// become MEM_Undefined.
pub fn releaseMemArray(cells: []Mem) void {
    for (cells) |*m| {
        if (m.flags.intersects(.{ .Agg = true, .Dyn = true })) {
            mem.release(m);
            m.flags = MEM.Undefined;
        } else if (m.z_malloc.len > 0) {
            m.db.?.gpa.free(m.z_malloc);
            m.z_malloc = &.{};
            m.flags = MEM.Undefined;
        }
    }
}

/// sqlite3VdbeNextOpcode() modes.
/// What nextOpcode() lists (NEXTOP_*).
pub const NEXTOP = enum(u8) {
    NORMAL = 0,
    EQP = 1,
    TABLES_USED = 2,
};

/// Port of sqlite3VdbeNextOpcode(): the next instruction to show for
/// EXPLAIN (`e_mode` NEXTOP.NORMAL), EXPLAIN QUERY PLAN (NEXTOP.EQP: only
/// OP_Explain and OP_Init) or tables_used() (NEXTOP.TABLES_USED: only the
/// opcodes that open tables). The rows are numbered from `pc` on (updated),
/// through the main program, then each trigger program as it is found; `sub`
/// (null to show only the main program) keeps the list of those, as a blob
/// of pointers. The instruction is `addr` of `ops`. Returns false at the
/// end (C: SQLITE_DONE); on OOM (C: SQLITE_ERROR) `v.rc` is NOMEM.
pub fn nextOpcode(v: *Vdbe, sub: ?*Mem, e_mode: NEXTOP, pc: *i32, addr: *usize, ops: *[]Op) error{OutOfMemory}!bool {
    var n_row: usize = v.ops.items.len;
    var n_sub: usize = 0;
    var more = true;
    var failed = false;
    var a_op: []Op = &.{};
    var i: usize = 0;
    const Subs = struct {
        z: [*]u8 = undefined,
        fn at(self: @This(), j: usize) *vi.SubProgram {
            const sz = @sizeOf(usize);
            return @ptrFromInt(std.mem.readInt(usize, self.z[j * sz ..][0..sz], .native));
        }
        fn set(self: @This(), j: usize, prog: *vi.SubProgram) void {
            const sz = @sizeOf(usize);
            std.mem.writeInt(usize, self.z[j * sz ..][0..sz], @intFromPtr(prog), .native);
        }
    };
    var subs: Subs = .{};
    if (sub) |s| {
        if (s.flags.Blob) {
            // Null at first; a blob once the first program is seen.
            n_sub = @as(usize, @intCast(s.n)) / @sizeOf(usize);
            subs.z = s.z.?;
        }
        for (0..n_sub) |j| n_row += subs.at(j).ops.len;
    }
    var i_pc: usize = @intCast(pc.*);
    while (true) {
        i = i_pc;
        i_pc += 1;
        if (i >= n_row) {
            v.rc = RC.OK;
            more = false;
            break;
        }
        if (i < v.ops.items.len) {
            // Still in the main program.
            a_op = v.ops.items;
        } else {
            // In the trigger programs: find which.
            i -= v.ops.items.len;
            var j: usize = 0;
            while (i >= subs.at(j).ops.len) : (j += 1) i -= subs.at(j).ops.len;
            a_op = subs.at(j).ops;
        }

        // An OP_Program (the only opcode with a P4_SUBPROGRAM) adds its
        // program to the list, unless already there.
        if (sub) |s| if (a_op[i].p4type == .subprogram) {
            const prog = a_op[i].p4As(.subprogram);
            var j: usize = 0;
            while (j < n_sub) : (j += 1) {
                if (subs.at(j) == prog) break;
            }
            if (j == n_sub) {
                const n_byte = (n_sub + 1) * @sizeOf(usize);
                mem.grow(s, n_byte, n_sub != 0) catch {
                    v.rc = RC.NOMEM;
                    failed = true;
                    break;
                };
                subs.z = s.z.?;
                subs.set(n_sub, prog);
                n_sub += 1;
                s.setTypeFlag(.{ .Blob = true });
                s.n = @intCast(n_sub * @sizeOf(usize));
                n_row += prog.ops.len;
            }
        };
        if (e_mode == .NORMAL) break;
        if (e_mode == .TABLES_USED) {
            const op = &a_op[i];
            if (op.opcode.info().opens_table) break;
        } else {
            std.debug.assert(e_mode == .EQP);
            if (a_op[i].opcode == OP.Explain) break;
            if (a_op[i].opcode == OP.Init and i_pc > 1) break;
        }
    }
    pc.* = @intCast(i_pc);
    addr.* = i;
    ops.* = a_op;
    if (failed) return error.OutOfMemory;
    return more;
}

/// Port of sqlite3VdbeList(): the next row of EXPLAIN or EXPLAIN QUERY
/// PLAN. Returns RC.ROW, RC.DONE or RC.ERROR.
pub fn list(v: *Vdbe) i32 {
    const db = v.db;
    std.debug.assert(v.explain != .none and v.e_vdbe_state == .run);
    const cells = v.mem[1..9];
    releaseMemArray(cells);
    if (v.rc == RC.NOMEM) {
        db.oomFault();
        return RC.ERROR;
    }
    // With the trigger programs, mem[9] keeps the list of them.
    const list_subprogs = v.explain == .explain or db.flags.TriggerEQP;
    const sub: ?*Mem = if (list_subprogs) &v.mem[9] else null;
    var i: usize = 0;
    var a_op: []Op = &.{};
    const more = nextOpcode(v, sub, if (v.explain == .query_plan) NEXTOP.EQP else NEXTOP.NORMAL, &v.pc, &i, &a_op) catch return RC.ERROR;
    if (!more) return RC.DONE;
    const op = &a_op[i];
    if (db.is_interrupted.load(.monotonic)) {
        v.rc = RC.INTERRUPT;
        vdbeError(v, "{s}", .{util.errStr(v.rc)});
        return RC.ERROR;
    }
    const p4 = displayP4(db.gpa, op) catch {
        v.rc = RC.NOMEM;
        return RC.ERROR;
    };
    if (v.explain == .query_plan) {
        mem.setInt64(&cells[0], op.p1);
        mem.setInt64(&cells[1], op.p2);
        mem.setInt64(&cells[2], op.p3);
        mem.setTextZ(&cells[3], p4, .dynamic) catch {};
    } else {
        mem.setInt64(&cells[0], @intCast(i));
        mem.setTextZ(&cells[1], op.opcode.name(), .static) catch {};
        mem.setInt64(&cells[2], op.p1);
        mem.setInt64(&cells[3], op.p2);
        mem.setInt64(&cells[4], op.p3);
        mem.setInt64(&cells[6], op.p5);
        mem.setNull(&cells[7]);
        mem.setTextZ(&cells[5], p4, .dynamic) catch {};
    }
    v.result_row = cells[0..v.n_res_column];
    v.rc = RC.OK;
    return RC.ROW;
}

/// Port of sqlite3VdbeRewind(): back to the start, ready to run again.
pub fn rewind(v: *Vdbe) void {
    std.debug.assert(v.e_vdbe_state == .init or v.e_vdbe_state == .ready or v.e_vdbe_state == .halt);
    std.debug.assert(v.ops.items.len > 0);
    v.e_vdbe_state = .ready;
    v.pc = -1;
    v.rc = RC.OK;
    v.error_action = OE.Abort;
    v.n_change = 0;
    v.cache_ctr = 1;
    v.min_write_file_format = 255;
    v.i_statement = 0;
    v.n_fk_constraint = 0;
    v.xq_fk_error = null;
    v.xq_ran = 0;
    freeFkOwned(v);
}

/// Free Vdbe.xq_fk_owned.
fn freeFkOwned(v: *Vdbe) void {
    if (v.xq_fk_owned) |z| v.db.gpa.free(z);
    v.xq_fk_owned = null;
}

/// Port of sqlite3VdbeMakeReady(): resolve labels and allocate registers,
/// parameters and cursors. The program can no longer be changed.
pub fn makeReady(v: *Vdbe, p: *Parse) void {
    std.debug.assert(v.e_vdbe_state == .init and p == v.parse.?);
    const db = v.db;
    const a = v.alloc();
    v.vlist = copyVList(a, p.vlist.items) catch return oom(v);
    const n_var: usize = @intCast(p.n_var);
    var n_mem: usize = @intCast(p.n_mem);
    const n_cursor: usize = @intCast(p.n_tab);
    var n_arg = p.n_max_arg;
    // Registers are numbered from 1; mem[0] is unused.
    n_mem += 1;
    resolveP2Values(v, &n_arg);
    v.prog = v.ops.items;
    v.uses_stmt_journal = p.is_multi_write and p.may_abort;
    if (p.explain != .none) {
        if (n_mem < 10) n_mem = 10;
        v.explain = p.explain;
        v.n_res_column = @intCast(p.explain.columnNames().len);
    }
    v.expired = .no;
    v.mem = a.alloc(Mem, n_mem) catch return oom(v);
    v.vars = a.alloc(Mem, n_var) catch return oom(v);
    if (isStmtScanStatus(db)) {
        v.op_stats = a.alloc(vi.OpStat, v.ops.items.len) catch return oom(v);
        @memset(v.op_stats, .{});
    }
    v.ap_arg = a.alloc(*Mem, @intCast(n_arg)) catch return oom(v);
    v.csr = a.alloc(?*VdbeCursor, n_cursor) catch return oom(v);
    v.xq_param_types = @import("../sql/typing.zig").paramTypes(p, a, n_var) catch return oom(v);
    v.xq_param_names = @import("../sql/typing.zig").paramNames(p, a, n_var) catch return oom(v);
    v.xq_declared = a.dupe(u16, p.xq_declared) catch return oom(v);
    v.xq_exact_numeric = p.xq_exact_numeric;
    v.xq_values_coroutine = p.xq_values_coroutine;
    v.xq_command = p.xq_command;
    if (p.xq_copy) |c| v.xq_copy = c.dupe(a) catch return oom(v);
    v.xq_no_columns = p.xq_no_columns and p.explain == .none;
    v.xq_binary_rows = p.xq_binary_rows and p.explain == .none;
    v.xq_notices = copyNotices(a, p.xq_notices.items) catch return oom(v);
    v.xq_own_notices = v.xq_notices.len;
    initMemArray(v.vars, db, .{ .Null = true });
    initMemArray(v.mem, db, MEM.Undefined);
    @memset(v.csr, null);
    rewind(v);
}

/// The notices of `from`, a statement `v` runs, are also its own.
pub fn addNotices(v: *Vdbe, from: *const Vdbe) void {
    if (from.xq_notices.len == 0) return;
    const a = v.alloc();
    var its: std.ArrayList(int.Notice) = .empty;
    // (The names of its text cut: the statement `v` told of its own, which
    // the steps repeat.)
    for (from.xq_notices) |n| if (!std.mem.eql(u8, &n.sqlstate, "42622")) its.append(a, n) catch return oom(v);
    if (its.items.len == 0) return;
    const more = copyNotices(a, its.items) catch return oom(v);
    v.xq_notices = std.mem.concat(a, int.Notice, &.{ v.xq_notices, more }) catch return oom(v);
}

/// xqlite: a notice of `v` as it runs (a function's warning), its text
/// copied. Lost if memory runs out.
pub fn addNotice(v: *Vdbe, n: int.Notice) void {
    const own = copyNotices(v.alloc(), &.{n}) catch return;
    const len = v.xq_notices.len;
    if (len >= v.xq_notices_room.len or v.xq_notices.ptr != v.xq_notices_room.ptr) {
        const room = v.alloc().alloc(int.Notice, @max(2 * len, 8)) catch return;
        @memcpy(room[0..len], v.xq_notices);
        v.xq_notices_room = room;
    }
    v.xq_notices_room[len] = own[0];
    v.xq_notices = v.xq_notices_room[0 .. len + 1];
}

/// Copy the notices into the program, which outlives the Parse.
fn copyNotices(a: std.mem.Allocator, src: []const int.Notice) error{OutOfMemory}![]const int.Notice {
    if (src.len == 0) return &.{};
    const out = try a.alloc(int.Notice, src.len);
    for (src, out) |n, *o| {
        o.* = n;
        o.fields.message = try a.dupe(u8, n.fields.message);
        inline for (.{ "detail", "hint", "context" }) |f| {
            if (@field(n.fields, f)) |z| @field(o.fields, f) = try a.dupe(u8, z);
        }
    }
    return out;
}

/// Copy the variable names into the program, which outlives the Parse.
fn copyVList(a: std.mem.Allocator, src: []const int.VListEntry) error{OutOfMemory}![]const int.VListEntry {
    const out = try a.alloc(int.VListEntry, src.len);
    // NUL-terminated, for sqlite3_bind_parameter_name() in C (src/capi).
    for (src, out) |e, *o| o.* = .{ .name = try a.dupeSentinel(u8, e.name, 0), .num = e.num };
    return out;
}

fn oom(v: *Vdbe) void {
    v.db.oomFault();
    v.mem = &.{};
    v.vars = &.{};
    v.csr = &.{};
}

/// Port of sqlite3VdbeFreeCursor().
pub fn freeCursor(v: *Vdbe, cx: ?*VdbeCursor) void {
    if (cx) |c| freeCursorNN(v, c);
}

/// Port of sqlite3VdbeFreeCursorNN(): close the cursor's b-tree cursor or
/// sorter and free the cursor.
pub fn freeCursorNN(v: *Vdbe, cx: *VdbeCursor) void {
    switch (cx.kind) {
        .btree => |b| b.cursor.close(),
        .sorter => |s| @import("sorter.zig").close(s),
        .vtab => |vc| {
            const vtab = vc.vtab;
            const module = vtab.module;
            std.debug.assert(vtab.n_ref > 0);
            vtab.n_ref -= 1;
            _ = module.x_close.?(vc);
        },
        .pseudo => {},
        .queue => |q| q.deinit(),
    }
    const box: *vi.CursorBox = @fieldParentPtr("vc", cx);
    v.db.gpa.free(box.cache);
    if (cx.kind == .btree) {
        v.db.gpa.destroy(@as(*vi.BtreeCursorBox, @fieldParentPtr("box", box)));
    } else {
        v.db.gpa.destroy(box);
    }
}

/// Port of closeCursorsInFrame().
fn closeCursorsInFrame(v: *Vdbe) void {
    for (v.csr) |*slot| {
        if (slot.*) |c| {
            freeCursorNN(v, c);
            slot.* = null;
        }
    }
}

/// Port of sqlite3VdbeFrameRestore(): return from a trigger program to its
/// caller. Returns the caller's program counter.
pub fn frameRestore(frame: *VdbeFrame) u32 {
    const v = frame.v;
    closeCursorsInFrame(v);
    v.prog = frame.ops;
    v.mem = frame.mem;
    v.csr = frame.csr;
    v.db.last_rowid = frame.last_rowid;
    v.n_change = frame.n_change;
    v.db.n_change = frame.n_db_change;
    deleteAuxData(v.db, &v.aux_data, -1, 0);
    v.aux_data = frame.aux_data;
    frame.aux_data = null;
    return frame.pc;
}

/// Port of sqlite3VdbeFrameDelete().
pub fn frameDelete(frame: *VdbeFrame) void {
    for (frame.child_csr) |c| if (c) |cur| freeCursorNN(frame.v, cur);
    releaseMemArray(frame.child_mem);
    deleteAuxData(frame.v.db, &frame.aux_data, -1, 0);
    const gpa = frame.v.db.gpa;
    gpa.free(frame.child_mem);
    gpa.free(frame.child_csr);
    gpa.free(frame.once);
    gpa.destroy(frame);
}

/// Port of closeAllCursors(): close every cursor and free what the
/// registers hold.
fn closeAllCursors(v: *Vdbe) void {
    if (v.frame) |f| {
        _ = frameRestore(vi.rootFrame(f));
        v.frame = null;
        v.n_frame = 0;
    }
    closeCursorsInFrame(v);
    releaseMemArray(v.mem);
    while (v.del_frame) |del| {
        v.del_frame = del.parent;
        frameDelete(del);
    }
    if (v.aux_data != null) deleteAuxData(v.db, &v.aux_data, -1, 0);
}

/// Port of sqlite3VdbeSetNumCols().
pub fn setNumCols(v: *Vdbe, n: u16) void {
    releaseMemArray(v.col_names);
    if (v.col_meta.len > 0) releaseMemArray(v.col_meta);
    v.col_meta = &.{};
    v.xq_col_types = &.{};
    v.xq_col_sources = &.{};
    v.n_res_column = n;
    v.col_names = v.alloc().alloc(Mem, @as(usize, n) * vi.COLNAME_N) catch {
        v.db.oomFault();
        v.col_names = &.{};
        return;
    };
    initMemArray(v.col_names, v.db, .{ .Null = true });
    if (v.db.col_metadata) {
        v.col_meta = v.alloc().alloc(Mem, @as(usize, n) * 3) catch {
            v.db.oomFault();
            v.col_meta = &.{};
            return;
        };
        initMemArray(v.col_meta, v.db, .{ .Null = true });
    }
}

/// xqlite: the type of result column `idx` (Vdbe.xq_col_types), after
/// setNumCols().
pub fn setColType(v: *Vdbe, idx: usize, t: @import("../sql/types.zig").Type) void {
    if (idx >= v.n_res_column) return;
    if (v.xq_col_types.len == 0) {
        if (t.logical == .unknown) return;
        const a = v.alloc().alloc(@import("../sql/types.zig").Type, v.n_res_column) catch {
            v.db.oomFault();
            return;
        };
        @memset(a, .{ .logical = .unknown });
        v.xq_col_types = a;
    }
    v.xq_col_types[idx] = t;
}

/// Port of sqlite3VdbeSetColName(): name `var` (COLNAME_*) of column
/// `idx`. The name is copied.
pub fn setColName(v: *Vdbe, idx: usize, var_: usize, name: [:0]const u8) void {
    if (v.db.malloc_failed) return;
    // setNumCols() allocated the names, or failed and set malloc_failed.
    const m = v.colNameSlot(idx, var_) orelse unreachable;
    mem.setTextZ(m, name, .transient) catch |err| switch (err) {
        // Reported to the statement being compiled.
        error.TooBig => {},
        else => v.db.oomFault(),
    };
}

/// Port of vdbeCommit(): commit the open transactions. When more than one
/// database file (not counting TEMP) was written in a journal mode that
/// can roll back, they commit through a super-journal, atomically.
fn vdbeCommit(db: *Sqlite3, v: *Vdbe) i32 {
    const vtab = @import("../sql/vtab.zig");
    // First the xSync of the virtual tables written by the transaction:
    // it may add an attached database to the transaction.
    var rc = vtab.sync(db, v);

    // Whether anything was written, and how many database files (not
    // TEMP) need a super-journal for an atomic commit.
    var need_xcommit = false;
    var n_trans: usize = 0;
    for (db.dbs.items) |d| {
        if (rc != RC.OK) break;
        const bt = d.bt orelse continue;
        if (bt.txnState() != .write) continue;
        need_xcommit = true;
        // sqlite3BtreeEnter(): the busy handler of a shared cache is this
        // connection's.
        const pager = bt.enter().pager;
        // aMJNeeded: DELETE, PERSIST and TRUNCATE journals. A temporary
        // or in-memory database (one pager here) needs none.
        const mj_needed = switch (pager.journal_mode) {
            .delete, .persist, .truncate => true,
            .off, .memory, .wal => false,
        };
        if (d.safety_level != PAGER_SYNCHRONOUS_OFF and mj_needed and !pager.isMemdb()) n_trans += 1;
        pager.exclusiveLockForCommit() catch |err| {
            rc = int.errorCode(err);
        };
    }
    if (rc != RC.OK) return rc;

    // The commit hook, if anything was written: nonzero turns the commit
    // into a rollback.
    if (need_xcommit) if (db.commit_hook) |f| {
        if (f(db.commit_arg) != 0) return RC.CONSTRAINT_COMMITHOOK;
    };

    // The simple case: no more than one database file has a write
    // transaction, or main is a temporary database (multi-file commits
    // are then not atomic).
    const main_file = if (db.dbs.items[0].bt) |bt| bt.pager.filename() else "";
    if (main_file.len == 0 or n_trans <= 1) {
        if (need_xcommit) {
            for (db.dbs.items) |d| {
                if (rc != RC.OK) break;
                const bt = d.bt orelse continue;
                if (bt.txnState() == .write) bt.commitPhaseOne() catch |err| {
                    rc = int.errorCode(err);
                };
            }
        }
        // Commit only if every database completed phase one.
        for (db.dbs.items) |d| {
            if (rc != RC.OK) break;
            const bt = d.bt orelse continue;
            if (bt.txnState() != .none) bt.commitPhaseTwo(false) catch |err| {
                rc = int.errorCode(err);
            };
        }
        if (rc == RC.OK) vtab.commit(db);
        return rc;
    }
    return commitWithSuperJournal(db, main_file);
}

/// Write the 0-terminated name of a journal into the super-journal.
fn writeSuperJournalEntry(sj: @import("xqlite_vfs").vfs.File, name: []const u8, offset: u64) @import("xqlite_vfs").vfs.Error!void {
    try sj.write(name, offset);
    try sj.write(&.{0}, offset + name.len);
}

/// PAGER_SYNCHRONOUS_OFF, the safety level of TEMP.
const PAGER_SYNCHRONOUS_OFF = 1;

/// The complex case of vdbeCommit(): a write transaction on several
/// database files, committed through a super-journal named after main.
fn commitWithSuperJournal(db: *Sqlite3, main_file: []const u8) i32 {
    const v = db.vfs.?;
    const gpa = db.gpa;

    // Choose a super-journal name that is not taken: main's name with
    // "-mjXXXXXX9XX" (the 9 avoids collisions with 8+3 names).
    const super = gpa.alloc(u8, main_file.len + 12) catch return RC.NOMEM;
    defer gpa.free(super);
    @memcpy(super[0..main_file.len], main_file);
    var retry_count: u32 = 0;
    while (true) {
        if (retry_count > 100) {
            util.log(RC.FULL, "MJ delete: {s}", .{super});
            v.delete(super, false) catch {};
            break;
        } else if (retry_count == 1) {
            util.log(RC.FULL, "MJ collide: {s}", .{super});
        }
        retry_count += 1;
        var random: [4]u8 = undefined;
        @import("../sql/func/func.zig").randomness(db, &random);
        const r = std.mem.readInt(u32, &random, .little);
        _ = std.fmt.bufPrint(super[main_file.len..], "-mj{X:0>6}9{X:0>2}", .{ (r >> 8) & 0xffffff, r & 0xff }) catch unreachable;
        const exists = v.access(super, .exists) catch |err| return int.errorCode(err);
        if (!exists) break;
    }
    const sj = v.open(super, .{ .kind = .super_journal, .read_write = true, .create = true, .exclusive = true }) catch |err| return int.errorCode(err);

    // The names of the journals of the transaction. On error the journals
    // do not name the super-journal yet, so each rolls back on its own.
    var offset: u64 = 0;
    for (db.dbs.items) |d| {
        const bt = d.bt orelse continue;
        if (bt.txnState() != .write) continue;
        // TEMP and in-memory databases have no journal name.
        if (bt.pager.temp_file) continue;
        const name = bt.pager.journal_path;
        std.debug.assert(name.len > 0);
        writeSuperJournalEntry(sj, name, offset) catch |err| {
            sj.close();
            v.delete(super, false) catch {};
            return int.errorCode(err);
        };
        offset += name.len + 1;
    }

    // Sync the super-journal, unless the device writes sequentially.
    if (!sj.deviceCharacteristics().sequential) {
        sj.sync(.{}) catch |err| {
            sj.close();
            v.delete(super, false) catch {};
            return int.errorCode(err);
        };
    }

    // Sync every database file of the transaction; this also writes the
    // super-journal name into each journal. After an error the
    // super-journal is left: a journal may already name it.
    var rc: i32 = RC.OK;
    for (db.dbs.items) |d| {
        if (rc != RC.OK) break;
        const bt = d.bt orelse continue;
        bt.commitPhaseOneSuper(super) catch |err| {
            rc = int.errorCode(err);
        };
    }
    sj.close();
    std.debug.assert(rc != RC.BUSY);
    if (rc != RC.OK) return rc;

    // Deleting the super-journal commits the transaction; the directory
    // is synced before any journal is deleted.
    v.delete(super, true) catch |err| return int.errorCode(err);

    // Everything is synced: what is left only closes, deletes or
    // truncates journals. A failure leaves cold journals behind, which
    // does no harm, so it is not reported.
    for (db.dbs.items) |d| {
        const bt = d.bt orelse continue;
        bt.commitPhaseTwo(true) catch {};
    }
    @import("../sql/vtab.zig").commit(db);
    return RC.OK;
}

/// sqlite3VdbeError(p, "%s", sqlite3_value_text(m)): the error message
/// a function left in `m`.
pub fn vdbeErrorFromMem(v: *Vdbe, m: *Mem) void {
    const z = mem.valueText(m, vi.ENC.UTF8) catch {
        v.db.oomFault();
        return;
    };
    vdbeError(v, "{s}", .{if (z != null) m.bytes() else ""});
}

/// SAVEPOINT_* operations, numbered as in C (the P1 of OP_Savepoint).
pub const SAVEPOINT = enum(u8) {
    BEGIN = 0,
    RELEASE = 1,
    ROLLBACK = 2,

    /// The number of the operation, as C stores it.
    pub inline fn int(op: SAVEPOINT) u8 {
        return @backingInt(op);
    }
};

/// Port of sqlite3VdbeCloseStatement(): release the statement transaction
/// that OP_Transaction opened (i_statement), or roll it back for
/// SAVEPOINT.ROLLBACK; nothing if the statement has none.
pub fn closeStatement(v: *Vdbe, e_op: SAVEPOINT) i32 {
    if (v.db.n_statement != 0 and v.i_statement != 0) return closeStatementImpl(v, e_op);
    return RC.OK;
}

/// Port of vdbeCloseStatement(): release statement transaction
/// i_statement, first rolling it back for SAVEPOINT.ROLLBACK.
fn closeStatementImpl(v: *Vdbe, e_op: SAVEPOINT) i32 {
    const db = v.db;
    var rc: i32 = RC.OK;
    const i_savepoint = v.i_statement - 1;
    for (db.dbs.items) |d| {
        const bt = d.bt orelse continue;
        var rc2: i32 = RC.OK;
        if (e_op == .ROLLBACK) {
            bt.savepoint(.rollback, i_savepoint) catch |err| {
                rc2 = int.errorCode(err);
            };
        }
        if (rc2 == RC.OK) {
            bt.savepoint(.release, i_savepoint) catch |err| {
                rc2 = int.errorCode(err);
            };
        }
        if (rc == RC.OK) rc = rc2;
    }
    db.n_statement -= 1;
    v.i_statement = 0;
    if (rc == RC.OK) {
        const vtab = @import("../sql/vtab.zig");
        if (e_op == .ROLLBACK) rc = vtab.savepoint(db, .ROLLBACK, i_savepoint);
        if (rc == RC.OK) rc = vtab.savepoint(db, .RELEASE, i_savepoint);
    }
    if (e_op == .ROLLBACK) {
        db.n_deferred_cons = v.n_stmt_def_cons;
        db.n_deferred_imm_cons = v.n_stmt_def_imm_cons;
        // xqlite: the dialect catalog read into memory, if the statement
        // wrote it (catalog/meta.zig).
        @import("../catalog/meta.zig").rolledBack(db);
    }
    return rc;
}

/// The errors of the foreign key checks.
pub const FkError = error{ Constraint, Error };

/// Port of sqlite3VdbeCheckFkImmediate().
pub fn checkFkImmediate(v: *Vdbe) FkError!void {
    if (v.n_fk_constraint == 0) return;
    return fkError(v);
}

/// Port of sqlite3VdbeCheckFkDeferred().
pub fn checkFkDeferred(v: *Vdbe) FkError!void {
    const db = v.db;
    if (db.n_deferred_cons + db.n_deferred_imm_cons == 0) return;
    // xqlite: the dialect's error of the violation there is.
    if (@import("../dialect/dialect.zig").fkCommitError(v.xq_lang.dialect, db)) |own| {
        if (own) |z| {
            freeFkOwned(v);
            v.xq_fk_owned = z;
            v.xq_fk_error = z.ptr;
        }
    } else |_| db.oomFault();
    return fkError(v);
}

/// The foreign key constraint failed: `v.rc` is
/// SQLITE_CONSTRAINT_FOREIGNKEY, and the error is error.Constraint, or
/// error.Error (SQLITE_ERROR) for a statement without saved SQL (the
/// legacy sqlite3_prepare()).
fn fkError(v: *Vdbe) FkError {
    v.rc = RC.CONSTRAINT_FOREIGNKEY;
    v.error_action = OE.Abort;
    if (v.xq_fk_error) |z| {
        // xqlite: the dialect's error of the violation counted.
        const d = @import("../dialect/constraint.zig").decode(std.mem.span(z));
        vdbeErrorNames(v, d.state, d.names, d.msg);
    } else if (@import("../dialect/dialect.zig").spec(v.xq_lang.dialect).hooks.constraint.foreign_key) |f| {
        vdbeErrorState(v, f.state, "{s}", .{f.msg});
    } else {
        vdbeError(v, "FOREIGN KEY constraint failed", .{});
    }
    if (!v.prep_flags.save_sql) return error.Error;
    return error.Constraint;
}

/// Port of sqlite3VdbeHalt(): the program stops. In autocommit mode the
/// transaction is committed (or rolled back on error); otherwise the
/// statement transaction is released or rolled back. Fails with Busy if
/// the commit must be retried.
pub fn halt(v: *Vdbe) error{Busy}!void {
    const db = v.db;
    std.debug.assert(v.e_vdbe_state == .run);
    if (db.malloc_failed) v.rc = RC.NOMEM;
    // The cursors close and the transactions end with the mutexes of
    // the shared caches held (C: sqlite3VdbeEnter(), and the b-tree
    // calls closing the cursors).
    vdbeEnter(v);
    defer vdbeLeave(v);
    closeAllCursors(v);

    if (v.is_reader) {
        // Null for none (0 in C).
        var e_statement_op: ?SAVEPOINT = null;
        var is_special_error = false;
        var mrc: i32 = 0;
        if (v.rc != 0) {
            mrc = v.rc & 0xff;
            is_special_error = mrc == RC.NOMEM or mrc == RC.IOERR or mrc == RC.INTERRUPT or mrc == RC.FULL;
        }
        if (is_special_error) {
            // A rollback restores a consistent state, even if read-only.
            if (!v.read_only or mrc != RC.INTERRUPT) {
                if ((mrc == RC.NOMEM or mrc == RC.FULL) and v.uses_stmt_journal) {
                    e_statement_op = .ROLLBACK;
                } else {
                    main_mod.rollbackAll(db, error.AbortRollback);
                    main_mod.closeSavepoints(db);
                    db.auto_commit = true;
                    v.n_change = 0;
                }
            }
        }

        if (v.rc == RC.OK or (v.error_action == OE.Fail and !is_special_error)) {
            checkFkImmediate(v) catch {};
        }

        if (!@import("../sql/vtab.zig").inSync(db) and db.auto_commit and db.n_vdbe_write == @intFromBool(!v.read_only)) {
            if (v.rc == RC.OK or (v.error_action == OE.Fail and !is_special_error)) {
                var rc: i32 = RC.OK;
                if (checkFkDeferred(v)) |_| {
                    if (db.flags.CorruptRdOnly) {
                        rc = RC.CORRUPT;
                        db.flags.CorruptRdOnly = false;
                    } else {
                        rc = vdbeCommit(db, v);
                    }
                } else |_| {
                    // C returns SQLITE_ERROR here, which no caller acts on.
                    if (v.read_only) return;
                    rc = RC.CONSTRAINT_FOREIGNKEY;
                }
                if (rc == RC.BUSY and v.read_only) {
                    return error.Busy;
                } else if (rc != RC.OK) {
                    v.rc = rc;
                    main_mod.rollbackAll(db, null);
                    v.n_change = 0;
                } else {
                    db.n_deferred_cons = 0;
                    db.n_deferred_imm_cons = 0;
                    db.flags.DeferFKs = false;
                    main_mod.commitInternalChanges(db);
                    @import("../catalog/meta.zig").ended(db, true);
                    @import("../dialect/dialect.zig").transactionEnded(db, true);
                }
            } else if (v.rc == RC.SCHEMA and db.n_vdbe_active > 1) {
                v.n_change = 0;
            } else {
                main_mod.rollbackAll(db, null);
                v.n_change = 0;
            }
            db.n_statement = 0;
        } else if (e_statement_op == null) {
            if (v.rc == RC.OK or v.error_action == OE.Fail) {
                e_statement_op = .RELEASE;
            } else if (v.error_action == OE.Abort) {
                e_statement_op = .ROLLBACK;
            } else {
                main_mod.rollbackAll(db, error.AbortRollback);
                main_mod.closeSavepoints(db);
                db.auto_commit = true;
                v.n_change = 0;
            }
        }

        if (e_statement_op) |op| {
            const rc = closeStatement(v, op);
            if (rc != 0) {
                if (v.rc == RC.OK or v.rc & 0xff == RC.CONSTRAINT) {
                    v.rc = rc;
                    setErrMsg(v, null);
                }
                main_mod.rollbackAll(db, error.AbortRollback);
                main_mod.closeSavepoints(db);
                db.auto_commit = true;
                v.n_change = 0;
            }
        }

        if (v.change_cnt_on) {
            setChanges(db, if (e_statement_op != .ROLLBACK) v.n_change else 0);
            v.n_change = 0;
        }
    }

    db.n_vdbe_active -= 1;
    if (!v.read_only) db.n_vdbe_write -= 1;
    if (v.is_reader) db.n_vdbe_read -= 1;
    v.e_vdbe_state = .halt;
    if (db.malloc_failed) v.rc = RC.NOMEM;
    // xqlite: the dialects' session state of a statement that was a
    // transaction of its own.
    if (db.auto_commit and db.n_vdbe_active == 0) @import("../dialect/dialect.zig").statementEnded(db, v.rc == RC.OK);
    if (v.rc == RC.BUSY) return error.Busy;
}

/// Port of sqlite3VdbeSwap(): exchange the programs of two statements,
/// keeping each in its place in the connection's list. Used by
/// sqlite3Reprepare(): `a` is the new statement, `b` the old one.
pub fn swap(a: *Vdbe, b: *Vdbe) void {
    std.mem.swap(Vdbe, a, b);
    std.mem.swap(?*Vdbe, &a.next, &b.next);
    std.mem.swap(?*Vdbe, &a.prev, &b.prev);
    // Each keeps its own SQL text: a caller may hold sqlite3_sql() of the
    // statement recompiled (tclsqlite's statement cache does).
    std.mem.swap(?[:0]const u8, &a.sql, &b.sql);
    b.expmask |= a.expmask;
    b.smimask |= a.smimask;
    b.prep_flags = a.prep_flags;
    b.counters = a.counters;
    b.counters.getPtr(.reprepare).* += 1;
}

/// Port of sqlite3TransferBindings(): move the parameter values of `from`
/// to `to`.
pub fn transferBindings(from: *Vdbe, to: *Vdbe) void {
    std.debug.assert(to.vars.len == from.vars.len);
    for (from.vars, to.vars) |*f, *t| mem.move(t, f);
}

/// Port of sqlite3VdbeResetStepResult().
pub fn resetStepResult(v: *Vdbe) void {
    v.rc = RC.OK;
}

/// Port of sqlite3VdbeTransferError(): copy the error of `v` to the
/// connection.
pub fn transferError(v: *Vdbe) i32 {
    const db = v.db;
    const rc = v.rc;
    main_mod.setErrorMessage(db, v.err_msg);
    db.err_state = v.err_state;
    db.err_code = rc;
    db.err_byte_offset = -1;
    return rc;
}

/// Port of sqlite3VdbeReset(): halt if running, report the result to the
/// connection, and be ready to run again. Returns the result code.
pub fn reset(v: *Vdbe) i32 {
    const db = v.db;
    if (v.e_vdbe_state == .run) halt(v) catch {};
    if (v.pc >= 0) {
        if (db.err != null or v.err_msg != null) {
            _ = transferError(v);
        } else {
            db.err_code = v.rc;
        }
    }
    setErrMsg(v, null);
    v.result_row = null;
    return v.rc & db.err_mask;
}

/// Port of sqlite3VdbeFinalize().
pub fn finalize(v: *Vdbe) i32 {
    var rc: i32 = RC.OK;
    if (v.e_vdbe_state.built()) rc = reset(v);
    delete(v);
    return rc;
}

/// Port of sqlite3VdbeDeleteAuxData(): run the destructors of auxiliary
/// data: all of it if `i_op` < 0, else that of the OP_Function at `i_op`
/// for arguments not in `mask`.
pub fn deleteAuxData(db: *Sqlite3, pp_arg: *?*vi.AuxData, i_op: i32, mask: u32) void {
    var pp = pp_arg;
    while (pp.*) |aux| {
        if (i_op < 0 or (aux.i_aux_op == i_op and aux.i_aux_arg >= 0 and
            (aux.i_aux_arg > 31 or mask & (@as(u32, 1) << @intCast(aux.i_aux_arg)) == 0)))
        {
            if (aux.x_delete_aux) |del| del(aux.aux);
            pp.* = aux.next_aux;
            db.gpa.destroy(aux);
        } else {
            pp = &aux.next_aux;
        }
    }
}

/// Port of sqlite3VdbeDelete(): free the statement.
pub fn delete(v: *Vdbe) void {
    const db = v.db;
    if (v.col_names.len > 0) releaseMemArray(v.col_names);
    if (v.col_meta.len > 0) releaseMemArray(v.col_meta);
    if (v.e_vdbe_state != .init) releaseMemArray(v.vars);
    if (v.prev) |prev| {
        prev.next = v.next;
    } else {
        db.vdbe = v.next;
    }
    if (v.next) |next| next.prev = v.prev;
    // The values of P4_MEM operands (column defaults) may own buffers;
    // P4_VTAB operands hold a lock.
    releaseP4s(db, v.ops.items);
    var sub = v.program;
    while (sub) |s| {
        sub = s.next;
        releaseP4s(db, s.ops);
        if (s.mem) |*m| m.deinit();
    }
    setErrMsg(v, null);
    freeFkOwned(v);
    if (v.sql) |z| db.gpa.free(z);
    v.arena.deinit();
    db.gpa.destroy(v);
}

/// The parts of freeP4() for P4_MEM, P4_VTAB and P4_TABLEREF: release
/// the values, unlock the virtual tables and drop the table references
/// of `ops`.
fn releaseP4s(db: *Sqlite3, ops: []Op) void {
    for (ops) |*op| switch (op.getP4()) {
        .mem => |m| mem.release(m),
        .vtab => |vt| @import("../sql/vtab.zig").unlock(vt),
        .tableref => |t| @import("../sql/build.zig").deleteTable(db, t),
        else => {},
    };
}

/// Port of sqlite3VdbeSetChanges().
pub fn setChanges(db: *Sqlite3, n: i64) void {
    db.n_change = n;
    db.n_total_change += n;
}

/// Port of sqlite3VdbeCountChanges().
pub fn countChanges(v: *Vdbe) void {
    v.change_cnt_on = true;
}

/// Port of sqlite3ExpirePreparedStatements(): mark every statement of
/// `db` out of date (C's iCode 0 is `.now`, 1 `.when_convenient`).
pub fn expirePreparedStatements(db: *Sqlite3, how: vi.Expired) void {
    var it = db.vdbe;
    while (it) |v| : (it = v.next) v.expired = how;
}

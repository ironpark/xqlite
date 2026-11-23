//! Opcodes that call SQL functions (vdbe.c): OP_Function and
//! OP_PureFunc, and the aggregate steps and results.

const std = @import("std");
const core = @import("../exec.zig");
const vi = @import("../vdbe_int.zig");
const mem = @import("../mem.zig");
const aux = @import("../aux.zig");
const int = @import("../../sql/sqlite_int.zig");

const Exec = core.Exec;
const Flow = core.Flow;
const Error = core.Error;
const Op = vi.Op;
const OpFor = vi.OpFor;
const Mem = vi.Mem;
const MEM = vi.MEM;
const OP = vi.OP;
const RC = int.RC;

/// The functions that run several opcodes, and what the run loop inlines
/// (see `modules` in exec.zig).
pub const handlers = .{
    .{ .ops = .{ .PureFunc, .Function }, .f = opFunction, .call = .always_inline },
    .{ .ops = .{ .AggInverse, .AggStep, .AggStep1 }, .f = opAggStep, .call = .always_inline },
    .{ .ops = .{ .AggValue, .AggFinal }, .f = opAggFinal },
};

/// OP_Function and OP_PureFunc.
pub fn opFunction(e: *Exec, op: *OpFor(.PureFunc)) Error!Flow {
    const v = e.v;
    const ctx = op.p4As(.funcctx);
    const out = e.reg(op.p3);
    // The first run (ctx.vdbe still null; C starts with pOut == 0), or
    // the registers moved: point the arguments at them. ctx.out is
    // undefined until then, and may well equal `out` by chance.
    if (ctx.vdbe == null or ctx.out != out) {
        ctx.vdbe = v;
        ctx.out = out;
        ctx.enc = e.encoding;
        for (ctx.argv, e.regRange(op.p2, ctx.argv.len)) |*arg, *m| arg.* = m;
    }
    out.setTypeFlag(.{ .Null = true });
    ctx.func.x_sfunc.?(ctx, ctx.argv);
    // A UTF-16 database: the result in its encoding (C's
    // setResultStrOrError() converts to Context.enc).
    if (e.encoding != vi.ENC.UTF8) try resultToEnc(e, out);
    if (ctx.is_error != 0) {
        // The function's result code, converted inward.
        var rc: i32 = RC.OK;
        if (ctx.is_error > 0) {
            aux.vdbeErrorFromMem(v, out);
            v.err_state = ctx.err_state;
            rc = ctx.is_error;
        }
        aux.deleteAuxData(e.db, &v.aux_data, ctx.i_op, @bitCast(op.p1));
        ctx.is_error = 0;
        ctx.err_state = null;
        try e.check(rc);
    }
    return .next;
}

fn resultToEnc(e: *Exec, out: *Mem) error{OutOfMemory}!void {
    @branchHint(.cold);
    try mem.changeEncoding(out, e.encoding);
}

/// The first run of an OP_AggStep or OP_AggInverse: complete the context
/// of the calls, which the code generator made (aux.addAggStep(); C makes
/// it here from a P4_FUNCDEF), and become OP_AggStep1.
fn aggStepInit(e: *Exec, op: *Op) error{OutOfMemory}!void {
    const v = e.v;
    const ctx = op.p4As(.funcctx);
    const out = try v.alloc().create(Mem);
    out.* = .{ .db = e.db, .flags = .{ .Null = true } };
    ctx.out = out;
    ctx.mem = null;
    ctx.vdbe = v;
    ctx.i_op = @intCast(e.pc);
    ctx.enc = e.encoding;
    op.opcode = OP.AggStep1;
}

/// OP_AggStep, OP_AggInverse and OP_AggStep1: as in C, where the first
/// two fall through into the last once they have become it.
pub fn opAggStep(e: *Exec, op: *OpFor(.AggInverse), comptime opc: OP) Error!Flow {
    if (opc != .AggStep1) try aggStepInit(e, op.raw());
    const v = e.v;
    const ctx = op.p4As(.funcctx);
    const m = e.reg(op.p3);
    if (ctx.mem != m) {
        ctx.mem = m;
        for (ctx.argv, e.regRange(op.p2, ctx.argv.len)) |*arg, *m2| arg.* = m2;
    }
    m.n += 1;
    if (op.p1 != 0) {
        ctx.func.x_inverse.?(ctx, ctx.argv);
    } else {
        ctx.func.x_sfunc.?(ctx, ctx.argv);
    }
    if (ctx.is_error != 0) {
        var rc: i32 = RC.OK;
        if (ctx.is_error > 0) {
            aux.vdbeErrorFromMem(v, ctx.out);
            v.err_state = ctx.err_state;
            rc = ctx.is_error;
        }
        ctx.err_state = null;
        if (ctx.skip_flag) {
            // The register of the OP_CollSeq before, which only a step
            // that may skip the accumulator load has (min() and max()
            // with bare columns; C has one before every step of a
            // function that needs a collation).
            if (e.pc > 0 and e.ops[e.pc - 1].opcode == OP.CollSeq) {
                const i = e.opAt(.CollSeq, e.pc - 1).p1;
                if (i != .none) mem.setInt64(e.reg(i), 1);
            }
            ctx.skip_flag = false;
        }
        mem.release(ctx.out);
        ctx.out.flags = .{ .Null = true };
        ctx.is_error = 0;
        try e.check(rc);
    }
    return .next;
}

/// OP_AggFinal and OP_AggValue.
pub fn opAggFinal(e: *Exec, op: *OpFor(.AggValue)) Error!Flow {
    var m = e.reg(op.p1);
    var r: mem.AggResult = undefined;
    if (op.p3 != .none) {
        r = mem.aggValue(m, e.reg(op.p3), op.p4As(.funcdef));
        m = e.reg(op.p3);
    } else {
        r = mem.finalize(m, op.p4As(.funcdef));
    }
    if (r.rc != 0) {
        aux.vdbeErrorFromMem(e.v, m);
        e.v.err_state = r.state;
        return e.abort(r.rc);
    }
    try mem.changeEncoding(m, e.encoding);
    return .next;
}

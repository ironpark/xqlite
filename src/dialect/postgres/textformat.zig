//! format(text [, arg ...]) of PostgreSQL (varlena.c's text_format()):
//!
//!   %[n$][-][width | * | *n$]{s | I | L}, %%
//!
//! s is the argument's text ('' for NULL), I the text as an identifier, L
//! as a literal (NULL for NULL). The arguments are their types' texts
//! already (overload.zig's any_text_functions).
//!
//! SQLite's function of this name is printf(): what the schema of an older
//! database calls `format` stays that; a new schema calls this one
//! (xq_postgres_format).

const std = @import("std");
const api = @import("../../vdbe/api.zig");
const vi = @import("../../vdbe/vdbe_int.zig");
const dfunc = @import("../func.zig");
const pgc = @import("pgcatalog.zig");

const Mem = dfunc.Mem;
const Context = dfunc.Context;
const Allocator = std.mem.Allocator;

const hint = "For a single \"%\" use \"%%\".";

/// `x` as a literal: E'...' when there is a backslash (quote_literal()).
pub fn quoteLiteral(a: Allocator, x: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.indexOfScalar(u8, x, '\\') != null) try out.append(a, 'E');
    try out.append(a, '\'');
    for (x) |c| {
        if (c == '\'' or c == '\\') try out.append(a, c);
        try out.append(a, c);
    }
    try out.append(a, '\'');
    return out.items;
}

const Error = error{ OutOfMemory, Reported };

pub fn formatFunc(ctx: *Context, argv: []*Mem) void {
    var arena: std.heap.ArenaAllocator = .init(dfunc.gpa(ctx));
    defer arena.deinit();
    const out = format(arena.allocator(), ctx, argv) catch |err| return switch (err) {
        error.OutOfMemory => api.resultErrorNomem(ctx),
        error.Reported => {},
    };
    if (out) |z| api.resultText(ctx, z, .transient) else api.resultNull(ctx);
}

fn fail(ctx: *Context, state: *const [5]u8, message: []const u8) Error {
    api.resultErrorState(ctx, .{ .sqlstate = state.* }, message);
    return error.Reported;
}

const Scan = struct {
    ctx: *Context,
    z: []const u8,
    i: usize = 0,

    /// The next character of a specifier.
    fn peek(s: *const Scan) Error!u8 {
        if (s.i < s.z.len) return s.z[s.i];
        api.resultErrorFields(s.ctx, .of("22023"), .{ .message = "unterminated format() type specifier", .hint = hint });
        return error.Reported;
    }

    /// The number here, null if there is none.
    fn number(s: *Scan) Error!?i32 {
        const from = s.i;
        while (s.i < s.z.len and std.ascii.isDigit(s.z[s.i])) s.i += 1;
        if (s.i == from) return null;
        return std.fmt.parseInt(i32, s.z[from..s.i], 10) catch fail(s.ctx, "22003", "number is out of range");
    }
};

fn format(a: Allocator, ctx: *Context, argv: []*Mem) Error!?[]const u8 {
    if (argv.len == 0) return fail(ctx, "42883", "function format() does not exist");
    if (isNull(argv[0])) return null;
    var s: Scan = .{ .ctx = ctx, .z = dfunc.text(ctx, argv[0]) orelse return error.Reported };
    var out: std.ArrayList(u8) = .empty;
    // The argument last used (0: the format).
    var arg: usize = 0;
    while (s.i < s.z.len) {
        const c = s.z[s.i];
        s.i += 1;
        if (c != '%') {
            try out.append(a, c);
            continue;
        }
        if (try s.peek() == '%') {
            try out.append(a, '%');
            s.i += 1;
            continue;
        }
        var left = false;
        var width: i32 = 0;
        var given: ?usize = null;
        const start = s.i;
        if (try s.number()) |n| {
            if (try s.peek() == '$') {
                if (n == 0) return zero(ctx);
                given = @intCast(n);
                s.i += 1;
            } else s.i = start;
        }
        while (try s.peek() == '-') {
            left = true;
            s.i += 1;
        }
        if (try s.peek() == '*') {
            s.i += 1;
            const from = s.i;
            var at: ?usize = null;
            if (try s.number()) |n| {
                if (try s.peek() != '$') {
                    s.i = from;
                } else {
                    if (n == 0) return zero(ctx);
                    at = @intCast(n);
                    s.i += 1;
                }
            }
            arg = at orelse arg + 1;
            if (arg >= argv.len) return few(ctx);
            if (!isNull(argv[arg])) {
                const w = dfunc.text(ctx, argv[arg]) orelse return error.Reported;
                width = std.fmt.parseInt(i32, std.mem.trim(u8, w, " \t\n\r"), 10) catch |err| return fail(
                    ctx,
                    if (err == error.Overflow) "22003" else "22P02",
                    if (err == error.Overflow)
                        try std.fmt.allocPrint(a, "value \"{s}\" is out of range for type integer", .{w})
                    else
                        try std.fmt.allocPrint(a, "invalid input syntax for type integer: \"{s}\"", .{w}),
                );
            }
        } else if (try s.number()) |n| width = n;
        const kind = try s.peek();
        s.i += 1;
        if (kind != 's' and kind != 'I' and kind != 'L') {
            // (A character of several bytes as it is.)
            const n = std.unicode.utf8ByteSequenceLength(kind) catch 1;
            const shown = s.z[s.i - 1 .. @min(s.i - 1 + n, s.z.len)];
            api.resultErrorFields(ctx, .of("22023"), .{
                .message = try std.fmt.allocPrint(a, "unrecognized format() type specifier \"{s}\"", .{shown}),
                .hint = hint,
            });
            return error.Reported;
        }
        arg = given orelse arg + 1;
        if (arg >= argv.len) return few(ctx);
        const x: ?[]const u8 = if (isNull(argv[arg])) null else dfunc.text(ctx, argv[arg]) orelse return error.Reported;
        const text = switch (kind) {
            's' => x orelse "",
            'L' => if (x) |t| try quoteLiteral(a, t) else "NULL",
            else => try pgc.quoteIdent(a, x orelse return fail(ctx, "22004", "null values cannot be formatted as an SQL identifier")),
        };
        // (A negative width is `-` and a width.)
        if (width < 0) left = true;
        const have = std.unicode.utf8CountCodepoints(text) catch text.len;
        const fill = @as(usize, @abs(width)) -| have;
        if (out.items.len + fill > 1_000_000_000) {
            api.resultErrorTooBig(ctx);
            return error.Reported;
        }
        if (!left) try out.appendNTimes(a, ' ', fill);
        try out.appendSlice(a, text);
        if (left) try out.appendNTimes(a, ' ', fill);
    }
    return out.items;
}

fn zero(ctx: *Context) Error {
    return fail(ctx, "22023", "format specifies argument 0, but arguments are numbered from 1");
}

fn few(ctx: *Context) Error {
    return fail(ctx, "22023", "too few arguments for format()");
}

fn isNull(m: *Mem) bool {
    return api.valueType(m) == vi.SQLITE_NULL;
}

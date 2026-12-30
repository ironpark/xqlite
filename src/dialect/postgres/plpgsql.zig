//! DO [LANGUAGE plpgsql] 'block' [LANGUAGE plpgsql]: an anonymous block of
//! a part of PL/pgSQL, what the migrations of ORMs are written with.
//!
//!   [<<label>>] BEGIN statement; ...
//!   [EXCEPTION WHEN condition [OR condition] ... THEN statement; ... ...]
//!   END [label]
//!
//! The statements: SQL statements, NULL, PERFORM query, EXECUTE text, IF
//! ... ELSIF ... ELSE ... END IF, RAISE, ASSERT, RETURN and a nested
//! block. There are no variables but FOUND (in the expressions of IF,
//! RAISE, EXECUTE and ASSERT) and a handler's SQLSTATE and SQLERRM.
//! Another statement of PL/pgSQL is an error (0A000) that names it, when
//! the block is compiled: before any of it runs.
//!
//! The block is read when DO is compiled (Reader, its errors those of
//! PL/pgSQL's compiler), and its program is one instruction, which runs
//! the text of the block (rows.zig's step `block`): it is read again and
//! interpreted (Run), each SQL statement compiled in the dialect when its
//! turn comes, so that it sees what the ones before it made. As ALTER
//! TABLE of several actions, the program opens no transaction, so the
//! statements may drop tables; a savepoint makes the block all or
//! nothing. A block with EXCEPTION is a savepoint more (PostgreSQL's
//! subtransaction): a handler runs after the ROLLBACK TO it.
//!
//! The SQL statements of queries and data changes are parsed when the
//! block is read, for their syntax errors only, as PL/pgSQL's compiler
//! does: a handler does not see those.

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const int = @import("../../sql/sqlite_int.zig");
const vi = @import("../../vdbe/vdbe_int.zig");
const api = @import("../../vdbe/api.zig");
const aux = @import("../../vdbe/aux.zig");
const build = @import("../../sql/build.zig");
const prepare = @import("../../sql/prepare.zig");
const main_mod = @import("../../sql/main.zig");
const legacy = @import("../../sql/legacy.zig");
const util = @import("../../sql/util.zig");
const dialect = @import("../dialect.zig");
const driver = @import("../driver.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const commands = @import("commands.zig");
const errcodes = @import("errcodes.zig");
const rows = @import("rows.zig");
const textformat = @import("textformat.zig");
const state_mod = @import("state.zig");
const ResultCode = @import("../../api/errors.zig").ResultCode;

const Allocator = std.mem.Allocator;
const Sqlite3 = int.Sqlite3;
const Vdbe = vi.Vdbe;
const RC = int.RC;
const Parser = parser.Parser;
const ErrorState = int.ErrorState;
const ErrorFields = util.ErrorFields;
const eql = std.mem.eql;

/// How deep blocks and IFs may nest, and DO in DO (54001 beyond).
const max_depth = 100;
const max_do_depth = 20;

// ============================================================ the program

/// A stretch of the block's text: the tokens `from` up to `to`.
const Span = struct { from: usize, to: usize };

const Stmt = struct {
    line: u32,
    kind: union(enum) {
        nothing,
        block: *const Block,
        /// An SQL statement (its text as written).
        sql: Span,
        perform: Span,
        execute: Span,
        @"if": struct { arms: []const Arm, otherwise: []const Stmt },
        raise: Raise,
        assert: struct { cond: Span, message: ?Span },
        @"return",
    },
};

const Arm = struct { cond: Span, body: []const Stmt };

const Block = struct { body: []const Stmt, handlers: []const Handler = &.{} };

const Handler = struct {
    /// Empty: OTHERS.
    conds: []const *const [5]u8,
    others: bool,
    body: []const Stmt,
};

const Raise = struct {
    level: Level = .exception,
    /// Null for the options alone (and for RAISE; which raises again).
    format: ?[]const u8 = null,
    args: []const Span = &.{},
    /// The condition named, and its code.
    cond: ?struct { name: []const u8, code: [5]u8 } = null,
    options: []const Option = &.{},
    again: bool = false,

    const Level = enum { debug, log, info, notice, warning, exception };
    const Option = struct { what: What, value: Span };
    const What = enum { message, detail, hint, errcode };
};

// ================================================================= reading

const Tok = struct { t: lexer.Token, val: []const u8 };

/// An error of the reader: at `pos` of the block, or in the context of its
/// compilation near line `line`.
const Problem = struct {
    state: ErrorState = .of("42601"),
    message: []const u8 = "",
    hint: ?[]const u8 = null,
    pos: ?usize = null,
    line: ?u32 = null,
};

const ReadError = error{ OutOfMemory, Bad };

const Reader = struct {
    a: Allocator,
    src: [:0]const u8,
    toks: []const Tok = &.{},
    i: usize = 0,
    depth: u32 = 0,
    problem: Problem = .{},
    /// Whether SQL is checked for its syntax (not when read to be run).
    check: bool,
    standard_strings: bool,

    fn init(a: Allocator, src: [:0]const u8, standard_strings: bool, check: bool) Reader {
        return .{ .a = a, .src = src, .check = check, .standard_strings = standard_strings };
    }

    /// The block, the whole text.
    fn program(r: *Reader) ReadError!Block {
        try r.lex();
        const b = try r.block();
        _ = r.eat(.semi);
        if (r.peek().kind != .eof) return r.syntax();
        return b;
    }

    fn lex(r: *Reader) ReadError!void {
        var toks: std.ArrayList(Tok) = .empty;
        var pos: usize = 0;
        while (true) {
            // (A statement's leading semicolons are tokens here.)
            var l = lexer.Lexer.init(r.src, pos, lexer.lexOptions(r.standard_strings));
            const first = l.next();
            if (first.kind == .semi) {
                try toks.append(r.a, .{ .t = first, .val = ";" });
                pos = first.end;
                continue;
            }
            var f: lexer.LexFailure = .{ .pos = 0 };
            const st = lexer.statement(r.a, r.src, pos, r.standard_strings, &f) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.LexFailed => {
                    r.problem = .{ .state = f.state orelse .of("42601"), .message = f.fields.message, .hint = f.fields.hint, .pos = f.pos };
                    return error.Bad;
                },
            };
            for (st.toks) |t| {
                if (t.kind == .eof) {
                    const ends = t.start < r.src.len and st.end > t.start and r.src[t.start] == ';';
                    var x = t;
                    if (ends) {
                        x.kind = .semi;
                        x.end = t.start + 1;
                    }
                    try toks.append(r.a, .{ .t = x, .val = "" });
                    if (!ends) {
                        r.toks = toks.items;
                        return;
                    }
                } else try toks.append(r.a, .{ .t = t, .val = lexer.value(r.src, &st.values, t) });
            }
            pos = st.end;
        }
    }

    fn peek(r: *const Reader) lexer.Token {
        return r.toks[r.i].t;
    }

    fn at(r: *const Reader, i: usize) Tok {
        return r.toks[@min(i, r.toks.len - 1)];
    }

    fn eat(r: *Reader, kind: @FieldType(lexer.Token, "kind")) bool {
        if (r.peek().kind != kind) return false;
        if (kind != .eof) r.i += 1;
        return true;
    }

    fn isWord(r: *const Reader, i: usize, w: []const u8) bool {
        const t = r.at(i);
        return t.t.kind == .word and eql(u8, t.val, w);
    }

    fn eatWord(r: *Reader, w: []const u8) bool {
        if (!r.isWord(r.i, w)) return false;
        r.i += 1;
        return true;
    }

    fn expectWord(r: *Reader, w: []const u8) ReadError!void {
        if (!r.eatWord(w)) return r.syntax();
    }

    fn semi(r: *Reader) ReadError!void {
        if (!r.eat(.semi)) return r.syntax();
    }

    fn text(r: *const Reader, s: Span) []const u8 {
        if (s.to <= s.from) return "";
        return r.src[r.toks[s.from].t.start..r.toks[s.to - 1].t.end];
    }

    /// PostgreSQL counts from the line the block's text starts on.
    fn lineOf(r: *const Reader, i: usize) u32 {
        const pos = r.toks[@min(i, r.toks.len - 1)].t.start;
        return @intCast(1 + std.mem.countScalar(u8, r.src[0..pos], '\n'));
    }

    // --------------------------------------------------------------- errors

    fn bad(r: *Reader, i: ?usize, state: ErrorState, comptime fmt: []const u8, args: anytype) ReadError {
        r.problem = .{
            .state = state,
            .message = try std.fmt.allocPrint(r.a, fmt, args),
            .pos = if (i) |k| r.toks[k].t.start else null,
        };
        return error.Bad;
    }

    /// An error PL/pgSQL gives without a place.
    fn badNear(r: *Reader, i: usize, state: ErrorState, comptime fmt: []const u8, args: anytype) ReadError {
        const err = r.bad(null, state, fmt, args);
        r.problem.line = r.lineOf(i);
        return err;
    }

    /// `message at or near "x"` at token `i`.
    fn near(r: *Reader, i: usize, message: []const u8) ReadError {
        const t = r.at(i).t;
        if (t.kind == .eof) return r.bad(@min(i, r.toks.len - 1), .of("42601"), "{s} at end of input", .{message});
        return r.bad(i, .of("42601"), "{s} at or near \"{s}\"", .{ message, t.text(r.src) });
    }

    fn syntax(r: *Reader) ReadError {
        return r.near(r.i, "syntax error");
    }

    fn unsupported(r: *Reader, what: []const u8) ReadError {
        return r.bad(r.i, .of("0A000"), "{s} in a DO block is not supported", .{what});
    }

    fn enter(r: *Reader) ReadError!void {
        r.depth += 1;
        if (r.depth > max_depth) return r.bad(r.i, .of("54001"), "stack depth limit exceeded", .{});
    }

    // -------------------------------------------------------------- blocks

    fn label(r: *Reader) ReadError!?[]const u8 {
        if (!(r.peek().kind == .op and eql(u8, r.peek().text(r.src), "<<"))) return null;
        r.i += 1;
        const t = r.at(r.i);
        if (t.t.kind != .word and t.t.kind != .quoted_ident) return r.syntax();
        r.i += 1;
        if (!(r.peek().kind == .op and eql(u8, r.peek().text(r.src), ">>"))) return r.syntax();
        r.i += 1;
        return t.val;
    }

    fn block(r: *Reader) ReadError!Block {
        try r.enter();
        defer r.depth -= 1;
        const name = try r.label();
        if (r.isWord(r.i, "declare")) {
            // (An empty one declares nothing.)
            if (!r.isWord(r.i + 1, "begin")) return r.unsupported("DECLARE");
            r.i += 1;
        }
        if (name != null) for ([_][]const u8{ "loop", "while", "for", "foreach" }) |w| if (r.isWord(r.i, w)) return r.unsupported("a loop");
        try r.expectWord("begin");
        const body = try r.statements(&.{ "end", "exception" });
        var handlers: std.ArrayList(Handler) = .empty;
        if (r.eatWord("exception")) {
            if (!r.isWord(r.i, "when")) return r.syntax();
            while (r.eatWord("when")) try handlers.append(r.a, try r.handler());
        }
        try r.expectWord("end");
        const t = r.at(r.i);
        if (t.t.kind == .word or t.t.kind == .quoted_ident) {
            if (name == null) return r.bad(r.i, .of("42601"), "end label \"{s}\" specified for unlabeled block", .{t.val});
            if (!eql(u8, name.?, t.val)) return r.bad(r.i, .of("42601"), "end label \"{s}\" differs from block's label \"{s}\"", .{ t.val, name.? });
            r.i += 1;
        }
        return .{ .body = body, .handlers = handlers.items };
    }

    fn handler(r: *Reader) ReadError!Handler {
        var conds: std.ArrayList(*const [5]u8) = .empty;
        var others = false;
        while (true) {
            const t = r.at(r.i);
            if (t.t.kind != .word) return r.syntax();
            if (eql(u8, t.val, "sqlstate")) {
                r.i += 1;
                try conds.append(r.a, try r.code());
            } else {
                r.i += 1;
                if (eql(u8, t.val, "others")) {
                    others = true;
                } else {
                    var found = false;
                    for (&errcodes.list) |*c| if (eql(u8, c.name, t.val)) {
                        found = true;
                        try conds.append(r.a, c.state);
                    };
                    if (!found) return r.badNear(r.i - 1, .of("42704"), "unrecognized exception condition \"{s}\"", .{t.val});
                }
            }
            if (!r.eatWord("or")) break;
        }
        try r.expectWord("then");
        return .{ .conds = conds.items, .others = others, .body = try r.statements(&.{ "end", "when" }) };
    }

    /// The code after SQLSTATE.
    fn code(r: *Reader) ReadError!*const [5]u8 {
        const t = r.at(r.i);
        if (t.t.kind != .string) return r.syntax();
        if (!errcodes.isCode(t.val)) return r.near(r.i, "invalid SQLSTATE code");
        r.i += 1;
        return t.val[0..5];
    }

    /// Statements up to one of the words `stops`.
    fn statements(r: *Reader, stops: []const []const u8) ReadError![]const Stmt {
        var list: std.ArrayList(Stmt) = .empty;
        outer: while (true) {
            for (stops) |w| if (r.isWord(r.i, w)) break :outer;
            try list.append(r.a, try r.statement());
        }
        return list.items;
    }

    fn statement(r: *Reader) ReadError!Stmt {
        const start = r.i;
        const line = r.lineOf(start);
        const t = r.at(start);
        if (t.t.kind == .op and eql(u8, t.t.text(r.src), "<<")) return .{ .line = line, .kind = .{ .block = try r.nested() } };
        if (t.t.kind != .word and t.t.kind != .quoted_ident) return r.syntax();
        try r.assignment();
        if (t.t.kind != .word) return r.syntax();
        const w = t.val;
        if (eql(u8, w, "begin") or eql(u8, w, "declare")) return .{ .line = line, .kind = .{ .block = try r.nested() } };
        const Word = enum { null, perform, execute, @"if", raise, assert, @"return" };
        if (std.meta.stringToEnum(Word, w)) |k| {
            r.i += 1;
            switch (k) {
                .null => {
                    try r.semi();
                    return .{ .line = line, .kind = .nothing };
                },
                .perform => {
                    const s = try r.until(.{});
                    r.i += 1;
                    try r.checkQuery("SELECT ", s);
                    return .{ .line = line, .kind = .{ .perform = s } };
                },
                .execute => {
                    const s = try r.until(.{ .words = &.{ "into", "using" } });
                    if (r.isWord(r.i, "into")) return r.into(r.i + 1);
                    if (r.isWord(r.i, "using")) return r.unsupported("EXECUTE ... USING");
                    try r.checkQuery("SELECT ", s);
                    r.i += 1;
                    return .{ .line = line, .kind = .{ .execute = s } };
                },
                .@"if" => return .{ .line = line, .kind = try r.ifElse() },
                .raise => return .{ .line = line, .kind = .{ .raise = try r.raise() } },
                .assert => {
                    const c = try r.until(.{ .comma = true });
                    try r.checkQuery("SELECT ", c);
                    var m: ?Span = null;
                    if (r.eat(.comma)) {
                        m = try r.until(.{});
                        try r.checkQuery("SELECT ", m.?);
                    }
                    try r.semi();
                    return .{ .line = line, .kind = .{ .assert = .{ .cond = c, .message = m } } };
                },
                .@"return" => {
                    if (r.isWord(r.i, "next") or r.isWord(r.i, "query")) return r.bad(r.i, .of("42804"), "cannot use RETURN {s} in a non-SETOF function", .{if (r.isWord(r.i, "next")) "NEXT" else "QUERY"});
                    if (r.peek().kind != .semi) return r.bad(r.i, .of("42804"), "RETURN cannot have a parameter in function returning void", .{});
                    r.i += 1;
                    return .{ .line = line, .kind = .@"return" };
                },
            }
        }
        const refused = [_]struct { []const u8, []const u8 }{
            .{ "loop", "LOOP" },       .{ "while", "WHILE" },   .{ "for", "FOR" },
            .{ "foreach", "FOREACH" }, .{ "exit", "EXIT" },     .{ "continue", "CONTINUE" },
            .{ "case", "CASE" },       .{ "open", "OPEN" },     .{ "fetch", "FETCH" },
            .{ "move", "MOVE" },       .{ "close", "CLOSE" },   .{ "get", "GET DIAGNOSTICS" },
            .{ "call", "CALL" },       .{ "commit", "COMMIT" }, .{ "rollback", "ROLLBACK" },
        };
        for (refused) |x| if (eql(u8, w, x[0])) return r.unsupported(x[1]);
        if (!isSqlStart(w)) return r.syntax();
        // An SQL statement, to its semicolon.
        while (r.peek().kind != .semi) : (r.i += 1) {
            if (r.peek().kind == .eof) return r.near(r.i, "syntax error");
            if (r.i > start and r.isWord(r.i, "into") and !r.isWord(r.i - 1, "insert") and !r.isWord(r.i - 1, "merge")) return r.into(r.i + 1);
        }
        const s: Span = .{ .from = start, .to = r.i };
        const checked = isQuery(w) or (isOneOf(w, &.{ "create", "alter", "drop" }) and
            isOneOf(r.at(start + 1).val, &.{ "table", "index", "unique", "view", "temp", "temporary", "or" }));
        if (checked) try r.checkQuery("", s);
        r.i += 1;
        return .{ .line = line, .kind = .{ .sql = s } };
    }

    fn nested(r: *Reader) ReadError!*const Block {
        const b = try r.a.create(Block);
        b.* = try r.block();
        try r.semi();
        return b;
    }

    /// `name [.name ...] = ` or `:=`: there are no variables to assign.
    fn assignment(r: *Reader) ReadError!void {
        var i = r.i + 1;
        while (r.at(i).t.kind == .dot) i += 2;
        const op = r.at(i).t;
        const z = op.text(r.src);
        const assigns = eql(u8, z, "=") or eql(u8, z, ":=") or (eql(u8, z, ":") and eql(u8, r.at(i + 1).t.text(r.src), "="));
        if (assigns) return r.bad(r.i, .of("42601"), "\"{s}\" is not a known variable", .{r.src[r.peek().start..r.at(i - 1).t.end]});
    }

    /// INTO's target, token `i`: no variable.
    fn into(r: *Reader, i: usize) ReadError {
        const k = if (r.isWord(i, "strict")) i + 1 else i;
        const t = r.at(k);
        if (t.t.kind != .word and t.t.kind != .quoted_ident) return r.near(k, "syntax error");
        return r.bad(k, .of("42601"), "\"{s}\" is not a known variable", .{t.t.text(r.src)});
    }

    fn ifElse(r: *Reader) ReadError!@FieldType(Stmt, "kind") {
        try r.enter();
        defer r.depth -= 1;
        var arms: std.ArrayList(Arm) = .empty;
        var otherwise: []const Stmt = &.{};
        while (true) {
            const c = try r.until(.{ .words = &.{"then"}, .semi = false });
            try r.checkQuery("SELECT ", c);
            r.i += 1;
            try arms.append(r.a, .{ .cond = c, .body = try r.statements(&.{ "elsif", "elseif", "else", "end" }) });
            if (r.eatWord("elsif") or r.eatWord("elseif")) continue;
            if (r.eatWord("else")) otherwise = try r.statements(&.{"end"});
            break;
        }
        try r.expectWord("end");
        try r.expectWord("if");
        try r.semi();
        return .{ .@"if" = .{ .arms = arms.items, .otherwise = otherwise } };
    }

    const Until = struct { words: []const []const u8 = &.{}, comma: bool = false, semi: bool = true };

    /// An expression up to what ends it (which is left to read): outside
    /// parentheses a semicolon, a comma or one of the words given.
    fn until(r: *Reader, u: Until) ReadError!Span {
        const start = r.i;
        var parens: usize = 0;
        while (true) : (r.i += 1) {
            const t = r.at(r.i);
            switch (t.t.kind) {
                .eof => {
                    if (parens > 0) return r.near(r.i, "mismatched parentheses");
                    return r.near(r.i, "syntax error");
                },
                .semi => {
                    if (parens > 0) return r.near(r.i, "mismatched parentheses");
                    if (!u.semi) return r.bad(r.i, .of("42601"), "missing \"THEN\" at end of SQL expression", .{});
                    break;
                },
                .lparen => parens += 1,
                .rparen => {
                    if (parens == 0) return r.near(r.i, "mismatched parentheses");
                    parens -= 1;
                },
                .comma => if (parens == 0 and u.comma) break,
                .op => {
                    const z = t.t.text(r.src);
                    if (eql(u8, z, "[")) parens += 1;
                    if (eql(u8, z, "]") and parens > 0) parens -= 1;
                },
                .word => if (parens == 0) {
                    const stop = for (u.words) |w| {
                        if (eql(u8, w, t.val)) break true;
                    } else false;
                    if (stop) break;
                },
                else => {},
            }
        }
        if (r.i == start) return r.near(r.i, "missing expression");
        return .{ .from = start, .to = r.i };
    }

    fn raise(r: *Reader) ReadError!Raise {
        const start = r.i;
        var x: Raise = .{};
        if (r.eat(.semi)) return .{ .again = true };
        if (r.peek().kind == .word) if (std.meta.stringToEnum(Raise.Level, r.at(r.i).val)) |l| {
            x.level = l;
            r.i += 1;
            if (r.peek().kind == .semi) return r.syntax();
        };
        const t = r.at(r.i);
        if (t.t.kind == .string) {
            r.i += 1;
            x.format = t.val;
            var args: std.ArrayList(Span) = .empty;
            while (r.eat(.comma)) {
                const s = try r.until(.{ .comma = true, .words = &.{"using"} });
                try r.checkQuery("SELECT ", s);
                try args.append(r.a, s);
            }
            x.args = args.items;
            var n: usize = 0;
            var i: usize = 0;
            while (i < t.val.len) : (i += 1) if (t.val[i] == '%') {
                if (i + 1 < t.val.len and t.val[i + 1] == '%') i += 1 else n += 1;
            };
            if (n < x.args.len) return r.badNear(start, .of("42601"), "too many parameters specified for RAISE", .{});
            if (n > x.args.len) return r.badNear(start, .of("42601"), "too few parameters specified for RAISE", .{});
        } else if (!r.isWord(r.i, "using")) {
            if (t.t.kind != .word) return r.syntax();
            r.i += 1;
            if (eql(u8, t.val, "sqlstate")) {
                const c = try r.code();
                x.cond = .{ .name = c, .code = c.* };
            } else {
                const c = errcodes.byName(t.val) orelse return r.badNear(r.i - 1, .of("42704"), "unrecognized exception condition \"{s}\"", .{t.val});
                x.cond = .{ .name = t.val, .code = c.* };
            }
        }
        if (r.eatWord("using")) {
            var options: std.ArrayList(Raise.Option) = .empty;
            while (true) {
                const o = r.at(r.i);
                const known = o.t.kind == .word;
                const what = if (known) std.meta.stringToEnum(Raise.What, o.val) else null;
                if (what == null) {
                    if (known) for ([_][]const u8{ "column", "constraint", "datatype", "table", "schema" }) |f| if (eql(u8, f, o.val)) {
                        return r.unsupported(try std.fmt.allocPrint(r.a, "RAISE ... USING {s}", .{try std.ascii.allocUpperString(r.a, f)}));
                    };
                    return r.near(r.i, "unrecognized RAISE statement option");
                }
                r.i += 1;
                const op = r.peek().text(r.src);
                if (eql(u8, op, "=") or eql(u8, op, ":=")) {
                    r.i += 1;
                } else if (eql(u8, op, ":") and eql(u8, r.at(r.i + 1).t.text(r.src), "=")) {
                    r.i += 2;
                } else return r.near(r.i, "syntax error, expected \"=\"");
                const s = try r.until(.{ .comma = true });
                try r.checkQuery("SELECT ", s);
                try options.append(r.a, .{ .what = what.?, .value = s });
                if (!r.eat(.comma)) break;
            }
            x.options = options.items;
        }
        try r.semi();
        return x;
    }

    /// The syntax errors of the query `before` and the text of `s`.
    fn checkQuery(r: *Reader, before: []const u8, s: Span) ReadError!void {
        if (!r.check) return;
        const sql = try std.fmt.allocPrintSentinel(r.a, "{s}{s}", .{ before, r.text(s) }, 0);
        var ps = parser.Parser.init(r.a, sql, 0, null, .{ .standard_strings = r.standard_strings }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // (Lexed already.)
            error.ParseFailed => return,
        };
        _ = ps.statement() catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.ParseFailed => {
                const st = ps.c.diag.state orelse return;
                if (!eql(u8, &st.sqlstate, "42601")) return;
                const at_ = ps.c.diag.pos orelse return;
                const start = r.toks[s.from].t.start;
                r.problem = .{ .message = ps.c.diag.msg, .pos = @min(start + (at_ -| before.len), r.src.len) };
                return error.Bad;
            },
        };
    }
};

fn isOneOf(w: []const u8, list: []const []const u8) bool {
    for (list) |x| if (eql(u8, x, w)) return true;
    return false;
}

/// Whether a statement that starts with `w` is a query or changes data:
/// PostgreSQL analyzes it before it runs, and it may name variables.
fn isQuery(w: []const u8) bool {
    return isOneOf(w, &.{ "select", "insert", "update", "delete", "with", "values", "merge" });
}

/// Whether an SQL statement starts with the word `w`. (A block's BEGIN and
/// END, and PL/pgSQL's own words, are not asked.)
fn isSqlStart(w: []const u8) bool {
    return isOneOf(w, &.{
        "abort",    "alter",    "analyze",   "checkpoint", "cluster", "comment", "copy",     "create",  "deallocate",
        "delete",   "discard",  "do",        "drop",       "explain", "grant",   "import",   "insert",  "listen",
        "load",     "lock",     "merge",     "notify",     "prepare", "reindex", "reassign", "refresh", "release",
        "reset",    "revoke",   "savepoint", "security",   "select",  "set",     "show",     "start",   "table",
        "truncate", "unlisten", "update",    "vacuum",     "values",  "with",
    });
}

// ============================================================ the statement

/// Compile DO.
pub fn statement(ps: *Parser) commands.Error!void {
    const p = ps.p.?;
    ps.c.skip(); // DO
    var body: ?lexer.Token = null;
    var lang: ?[]const u8 = null;
    while (ps.c.peek().kind != .eof or (body == null and lang == null)) {
        const t = ps.c.peek();
        if (t.kind == .string) {
            if (body != null) return ps.c.failState(t.start, .of("42601"), "conflicting or redundant options", .{});
            body = t;
            ps.c.skip();
        } else if (commands.eatWord(ps, "language")) {
            const n = ps.c.peek();
            if (n.kind != .word and n.kind != .quoted_ident and n.kind != .string) return ps.c.syntaxError();
            if (lang != null) return ps.c.failState(t.start, .of("42601"), "conflicting or redundant options", .{});
            lang = ps.val(n);
            ps.c.skip();
        } else return ps.c.syntaxError();
    }
    const tok = body orelse return ps.c.failState(null, .of("42601"), "no inline code specified", .{});
    if (lang) |l| if (!eql(u8, l, "plpgsql")) {
        for ([_][]const u8{ "sql", "c", "internal" }) |x| if (eql(u8, x, l)) return ps.c.failState(null, .of("0A000"), "language \"{s}\" does not support inline code execution", .{l});
        return ps.c.failState(null, .of("42704"), "language \"{s}\" does not exist", .{l});
    };
    const text = try ps.arena.dupeSentinel(u8, ps.val(tok), 0);
    var r: Reader = .init(ps.arena, text, p.db.xq.postgres.standard_strings, true);
    _ = r.program() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Bad => {
            const x = r.problem;
            return ps.failFields(if (x.pos) |at| placeIn(ps.c.sql, tok, at) else null, x.state, .{
                .message = x.message,
                .hint = x.hint,
                .context = if (x.line) |n| try std.fmt.allocPrint(ps.arena, "compilation of PL/pgSQL function \"inline_code_block\" near line {d}", .{n}) else null,
            });
        },
    };
    const v = build.getVdbe(p) orelse return error.OutOfMemory;
    const steps = [_]rows.Step{.{ .kind = .block, .sql = text }};
    _ = aux.emitStr(v, .SqlExec, .{0x0008}, try rows.encode(ps.arena, &steps));
}

/// The place in the statement of offset `at` of the block, the value of
/// the string `tok`; null in a string with escapes.
fn placeIn(sql: []const u8, tok: lexer.Token, at: usize) ?usize {
    const raw = sql[tok.start..tok.end];
    if (raw[0] == '$') {
        const open = (std.mem.indexOfScalarPos(u8, raw, 1, '$') orelse return null) + 1;
        return tok.start + open + at;
    }
    if (raw[0] != '\'' or std.mem.indexOfScalar(u8, raw, '\\') != null) return null;
    var i: usize = 1;
    var n: usize = 0;
    while (n < at and i < raw.len) : (n += 1) i += if (raw[i] == '\'') 2 else 1;
    return tok.start + i;
}

// ================================================================= running

const Failure = rows.Failure;
const Failed = error{ OutOfMemory, Failed };

/// An error being raised, or handled.
const Raised = struct { state: ErrorState, fields: ErrorFields, rc: i32 };

/// Run the block `text` in statement `v` (rows.zig's step `block`), all or
/// nothing.
pub fn run(db: *Sqlite3, v: *Vdbe, text: [:0]const u8, f: *Failure) Failed!void {
    var arena: std.heap.ArenaAllocator = .init(db.gpa);
    defer arena.deinit();
    const st = &db.xq.postgres;
    if (st.do_depth >= max_do_depth) return rows.fail(db, f, .of("54001"), .{ .message = "stack depth limit exceeded" });
    st.do_depth += 1;
    defer st.do_depth -= 1;
    var r: Run = .{ .db = db, .v = v, .a = arena.allocator(), .r = .init(arena.allocator(), text, st.standard_strings, false) };
    const block = r.r.program() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Bad => return rows.fail(db, f, r.r.problem.state, .{ .message = r.r.problem.message }),
    };
    const ok = blk: {
        r.savepoint("SAVEPOINT xq_do") catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Raised => break :blk false,
        };
        const depth = state_mod.savepoints(db);
        r.block(&block) catch |err| {
            if (state_mod.savepoints(db) >= depth) r.undo("xq_do");
            switch (err) {
                error.OutOfMemory => |e| return e,
                error.Raised => break :blk false,
            }
        };
        // (Outside a transaction it commits: a violation deferred fails.)
        r.savepoint("RELEASE xq_do") catch |err| {
            if (state_mod.savepoints(db) >= depth) r.undo("xq_do");
            switch (err) {
                error.OutOfMemory => |e| return e,
                error.Raised => break :blk false,
            }
        };
        break :blk true;
    };
    if (ok) return;
    const x = r.raised;
    const err = rows.fail(db, f, x.state, x.fields);
    f.rc = x.rc;
    return err;
}

const Run = struct {
    db: *Sqlite3,
    v: *Vdbe,
    a: Allocator,
    r: Reader,
    /// The error of error.Raised.
    raised: Raised = undefined,
    /// The error the handler that runs handles.
    handled: ?Raised = null,
    found: bool = false,

    const Error = error{ OutOfMemory, Raised, Return };
    const StmtError = error{ OutOfMemory, Raised };

    /// The whole block: a RETURN ends it.
    fn block(r: *Run, b: *const Block) StmtError!void {
        r.nested(b) catch |err| switch (err) {
            error.Return => {},
            else => |e| return e,
        };
    }

    fn nested(r: *Run, b: *const Block) Error!void {
        if (b.handlers.len == 0) return r.all(b.body);
        try r.savepoint("SAVEPOINT xq_do_block");
        const depth = state_mod.savepoints(r.db);
        r.all(b.body) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Return => |e| {
                try r.savepoint("RELEASE xq_do_block");
                return e;
            },
            error.Raised => |e| {
                // An error that ended the transaction is not handled.
                if (state_mod.savepoints(r.db) < depth) return e;
                r.undo("xq_do_block");
                const x = r.raised;
                const h = for (b.handlers) |*h| {
                    if (catches(h, &x.state.sqlstate)) break h;
                } else return e;
                const before = r.handled;
                defer r.handled = before;
                r.handled = x;
                return r.all(h.body);
            },
        };
        try r.savepoint("RELEASE xq_do_block");
    }

    /// (OTHERS is not for a cancelled statement, nor for ASSERT.)
    fn catches(h: *const Handler, state: *const [5]u8) bool {
        for (h.conds) |c| if (errcodes.matches(c, state)) return true;
        return h.others and !eql(u8, state, "57014") and !eql(u8, state, "P0004");
    }

    fn all(r: *Run, list: []const Stmt) Error!void {
        for (list) |*s| try r.one(s);
    }

    fn one(r: *Run, s: *const Stmt) Error!void {
        switch (s.kind) {
            .nothing => {},
            .@"return" => return error.Return,
            .block => |b| try r.nested(b),
            .sql => |x| {
                const first = r.r.toks[x.from].val;
                const text = if (isQuery(first)) try r.withVariables(x, "", false) else r.r.text(x);
                try r.execute(text, r.r.text(x), .{ .line = s.line, .at = "SQL statement", .kind = .sql });
            },
            .perform => |x| {
                const shown = try std.fmt.allocPrint(r.a, "SELECT {s}", .{r.r.text(x)});
                try r.execute(try r.withVariables(x, "SELECT ", false), shown, .{ .line = s.line, .at = "PERFORM", .kind = .perform });
            },
            .execute => |x| {
                const at: Site = .{ .line = s.line, .at = "EXECUTE", .kind = .execute };
                const text = try r.textOf(x, at) orelse return r.raise(at, null, .of("22004"), .{ .message = "query string argument of EXECUTE is null" });
                try r.execute(text, text, at);
            },
            .@"if" => |x| {
                const at: Site = .{ .line = s.line, .at = "IF", .kind = .expr };
                for (x.arms) |arm| if (try r.isTrue(arm.cond, at) orelse false) return r.all(arm.body);
                return r.all(x.otherwise);
            },
            .assert => |x| {
                const at: Site = .{ .line = s.line, .at = "ASSERT", .kind = .expr };
                if (try r.isTrue(x.cond, at) orelse false) return;
                const m = if (x.message) |z| try r.textOf(z, at) else null;
                return r.raise(at, null, .of("P0004"), .{ .message = m orelse "assertion failed" });
            },
            .raise => |*x| try r.raiseStmt(x, .{ .line = s.line, .at = "RAISE", .kind = .expr }),
        }
    }

    // ------------------------------------------------------------- errors

    const Site = struct {
        line: u32,
        at: []const u8,
        kind: enum { sql, perform, execute, expr },
    };

    /// Raise an error of the statement at `at`; `inner` is a line of its
    /// context before that of the statement.
    fn raise(r: *Run, at: Site, inner: ?[]const u8, state: ErrorState, fields: ErrorFields) StmtError {
        var f = fields;
        const list = [_]?[]const u8{ fields.context, inner };
        var context: std.ArrayList(u8) = .empty;
        for (list) |c| if (c) |z| try context.print(r.a, "{s}\n", .{z});
        try context.print(r.a, "PL/pgSQL function inline_code_block line {d} at {s}", .{ at.line, at.at });
        f.context = context.items;
        r.raised = .{ .state = state, .fields = f, .rc = RC.ERROR };
        return error.Raised;
    }

    /// Raise the error the connection has.
    fn raiseDb(r: *Run, at: ?Site, inner: ?[]const u8, rc: i32) StmtError {
        const db = r.db;
        if (rc == RC.NOMEM or db.malloc_failed) return error.OutOfMemory;
        const code = if (db.err_code & 0xff == rc & 0xff) db.err_code else rc;
        const msg = try r.a.dupe(u8, main_mod.errmsg(db));
        const st: ErrorState = db.err_state orelse .{ .sqlstate = (ResultCode.of(code).sqlstate() orelse "XX000").* };
        const f = util.splitFields(msg, st.fields);
        if (at) |x| {
            const err = r.raise(x, inner, st, f);
            r.raised.rc = code;
            return err;
        }
        r.raised = .{ .state = st, .fields = f, .rc = code };
        return error.Raised;
    }

    /// Run `sql`, a savepoint's.
    fn savepoint(r: *Run, sql: [:0]const u8) StmtError!void {
        var msg: ?[:0]u8 = null;
        const rc = legacy.execNoCallback(r.db, sql, &msg);
        if (msg) |m| r.db.gpa.free(m);
        if (rc != RC.OK) return r.raiseDb(null, null, rc);
    }

    fn undo(r: *Run, comptime name: []const u8) void {
        var msg: ?[:0]u8 = null;
        _ = legacy.execNoCallback(r.db, "ROLLBACK TO " ++ name ++ "; RELEASE " ++ name, &msg);
        if (msg) |m| r.db.gpa.free(m);
    }

    // --------------------------------------------------------- SQL statements

    /// Run the statements of `sql`, which the errors show as `shown`.
    fn execute(r: *Run, sql: []const u8, shown: []const u8, at: Site) StmtError!void {
        const db = r.db;
        const inner = try std.fmt.allocPrint(r.a, "SQL statement \"{s}\"", .{shown});
        var rest: [:0]const u8 = try r.a.dupeSentinel(u8, sql, 0);
        while (rest.len > 0) {
            var stmt_opt: ?*Vdbe = null;
            var tail: [:0]const u8 = "";
            var rc = prepare.prepareV3Z(db, rest, .{}, &stmt_opt, &tail);
            if (rc != RC.OK) return r.raiseDb(at, if (parsing(db, rest)) null else inner, rc);
            rest = tail;
            const stmt = stmt_opt orelse continue;
            var live = true;
            defer if (live) {
                _ = aux.finalize(stmt);
            };
            const cmd = stmt.xq_command;
            try r.allowed(cmd.verb, at, inner);
            if (api.bindParameterCount(stmt) > 0) return r.raise(at, null, .of("42P02"), .{ .message = "there is no parameter $1" });
            if (at.kind == .sql and returnsRows(stmt)) return r.raise(at, null, .of("42601"), .{
                .message = "query has no destination for result data",
                .hint = if (cmd.verb == .select) "If you want to discard the results of a SELECT, use PERFORM instead." else null,
            });
            var any = false;
            while (true) {
                rc = api.step(stmt);
                if (rc != RC.ROW) break;
                any = true;
            }
            try r.notices(stmt, at, inner);
            live = false;
            rc = aux.finalize(stmt);
            if (rc != RC.OK) return r.raiseDb(at, inner, rc);
            switch (at.kind) {
                .perform => r.found = any,
                .sql => switch (cmd.verb) {
                    .insert, .update, .delete, .merge => r.found = api.changes(db) > 0,
                    else => {},
                },
                else => {},
            }
        }
    }

    /// Whether the error of a statement that did not compile is one of
    /// PostgreSQL's parser and analysis, before the statement runs: those
    /// of a query and of any syntax.
    fn parsing(db: *Sqlite3, sql: [:0]const u8) bool {
        if (db.err_state) |s| if (eql(u8, &s.sqlstate, "42601")) return true;
        var l = lexer.Lexer.init(sql, 0, .{});
        const w = l.next();
        return w.kind == .word and w.kw != 0 and isQuery(lexer.keywords.name(w.kw));
    }

    /// Whether PostgreSQL's statement has rows (Session.zig's hasResult()).
    fn returnsRows(stmt: *const Vdbe) bool {
        if (api.columnCount(stmt) == 0) return false;
        return switch (stmt.xq_command.verb) {
            .select, .insert, .update, .delete, .merge, .show, .explain, .fetch => true,
            else => false,
        };
    }

    /// PostgreSQL's errors of the statements a function cannot run.
    fn allowed(r: *Run, verb: @import("../../sql/command.zig").Verb, at: Site, inner: []const u8) StmtError!void {
        switch (verb) {
            .begin, .commit, .rollback, .savepoint, .release => return r.raise(at, null, .of("0A000"), .{
                .message = if (at.kind == .execute) "EXECUTE of transaction commands is not implemented" else "unsupported transaction command in PL/pgSQL",
            }),
            .copy => return r.raise(at, null, .of("0A000"), .{ .message = "cannot COPY to/from client in PL/pgSQL" }),
            .vacuum => return r.raise(at, inner, .of("25001"), .{ .message = "VACUUM cannot be executed from a function" }),
            else => {},
        }
    }

    /// The notices of `stmt` are the block's.
    fn notices(r: *Run, stmt: *const Vdbe, at: Site, inner: []const u8) error{OutOfMemory}!void {
        for (stmt.xq_notices) |n| {
            var x = n;
            x.fields.context = try std.fmt.allocPrint(r.a, "{s}{s}{s}\nPL/pgSQL function inline_code_block line {d} at {s}", .{
                n.fields.context orelse "", if (n.fields.context != null) "\n" else "", inner, at.line, at.at,
            });
            aux.addNotice(r.v, x);
        }
    }

    // ---------------------------------------------------------- expressions

    /// `before` and the text of `s` with the variables there are replaced
    /// by their values: a handler's SQLSTATE and SQLERRM, and in an
    /// expression FOUND.
    fn withVariables(r: *Run, s: Span, before: []const u8, expr: bool) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(r.a, before);
        const toks = r.r.toks;
        const list = r.insertColumns(s);
        var from: usize = toks[s.from].t.start;
        for (toks[s.from..s.to], s.from..) |t, i| {
            if (t.t.kind != .word) continue;
            const is_state = eql(u8, t.val, "sqlstate");
            const is_message = eql(u8, t.val, "sqlerrm");
            const is_found = expr and eql(u8, t.val, "found");
            if (!is_found and !((is_state or is_message) and r.handled != null)) continue;
            // (Not a part of a name, an alias, a column written to.)
            if (i > s.from) {
                const prev = toks[i - 1];
                if (prev.t.kind == .dot or (prev.t.kind == .word and (eql(u8, prev.val, "as") or eql(u8, prev.val, "set")))) continue;
            }
            if (i + 1 < s.to and (toks[i + 1].t.kind == .dot or toks[i + 1].t.kind == .lparen)) continue;
            if (i >= list.from and i < list.to) continue;
            try out.appendSlice(r.a, r.r.src[from..t.t.start]);
            if (is_found) {
                try out.appendSlice(r.a, if (r.found) "true" else "false");
            } else {
                const x = r.handled.?;
                const z: []const u8 = if (is_state) &x.state.sqlstate else x.fields.message;
                try out.print(r.a, "({s}::text)", .{try textformat.quoteLiteral(r.a, z)});
            }
            from = t.t.end;
        }
        try out.appendSlice(r.a, r.r.src[from..toks[s.to - 1].t.end]);
        return out.items;
    }

    /// The columns of INSERT INTO name (columns) of `s`, none if empty.
    fn insertColumns(r: *Run, s: Span) Span {
        const toks = r.r.toks;
        for (s.from..s.to) |i| if (r.r.isWord(i, "insert") and r.r.isWord(i + 1, "into")) {
            var k = i + 2;
            while (k < s.to and toks[k].t.kind != .lparen) : (k += 1) if (toks[k].t.kind != .word and toks[k].t.kind != .quoted_ident and toks[k].t.kind != .dot) return .{ .from = 0, .to = 0 };
            const from = k;
            while (k < s.to and toks[k].t.kind != .rparen) k += 1;
            return .{ .from = from, .to = k };
        };
        return .{ .from = 0, .to = 0 };
    }

    /// Whether the condition `s` holds; null for NULL.
    fn isTrue(r: *Run, s: Span, at: Site) StmtError!?bool {
        const sql = try r.withVariables(s, "SELECT ", true);
        var stmt = try r.open(sql, s, at);
        const boolean = if (api.columnDecltype(stmt, 0)) |t| std.ascii.eqlIgnoreCase(t, "boolean") else false;
        if (boolean) {
            defer _ = aux.finalize(stmt);
            if (!try r.row(stmt, s, at)) return null;
            if (api.columnType(stmt, 0) == vi.SQLITE_NULL) return null;
            const is = api.columnInt64(stmt, 0) != 0;
            if (try r.row(stmt, s, at)) return r.manyRows(s, at);
            return is;
        }
        _ = aux.finalize(stmt);
        const text = try r.textOf(s, at) orelse return null;
        // Another type's text, read as a boolean's.
        const cast = try std.fmt.allocPrint(r.a, "SELECT CAST({s} AS boolean)", .{try textformat.quoteLiteral(r.a, text)});
        stmt = r.open(cast, null, at) catch |err| return err;
        defer _ = aux.finalize(stmt);
        if (!try r.row(stmt, null, at)) return null;
        return api.columnInt64(stmt, 0) != 0;
    }

    /// The value of the expression `s` as its type writes it; null for
    /// NULL.
    fn textOf(r: *Run, s: Span, at: Site) StmtError!?[]const u8 {
        const query = try r.withVariables(s, "SELECT ", true);
        // (Its own errors first.)
        _ = aux.finalize(try r.open(query, s, at));
        const stmt = try r.open(try std.fmt.allocPrint(r.a, "SELECT format('%L', v.v) FROM ({s}) AS v(v)", .{query}), s, at);
        defer _ = aux.finalize(stmt);
        if (!try r.row(stmt, s, at)) return null;
        const z = try r.a.dupe(u8, api.columnText(stmt, 0) orelse return null);
        if (try r.row(stmt, s, at)) return r.manyRows(s, at);
        return unquote(z);
    }

    fn manyRows(r: *Run, s: Span, at: Site) StmtError {
        return r.raise(at, try std.fmt.allocPrint(r.a, "query: {s}", .{r.r.text(s)}), .of("21000"), .{ .message = "query returned more than one row" });
    }

    /// Compile the query `sql` of the expression `s`, of one column.
    fn open(r: *Run, sql: []const u8, s: ?Span, at: Site) StmtError!*Vdbe {
        var stmt_opt: ?*Vdbe = null;
        const rc = prepare.prepareV3Z(r.db, try r.a.dupeSentinel(u8, sql, 0), .{}, &stmt_opt, null);
        if (rc != RC.OK) return r.raiseDb(at, null, rc);
        const stmt = stmt_opt orelse return r.raise(at, null, .of("42601"), .{ .message = "syntax error at end of input" });
        const n = api.columnCount(stmt);
        if (n == 1 and api.bindParameterCount(stmt) == 0) return stmt;
        _ = aux.finalize(stmt);
        if (n == 1) return r.raise(at, null, .of("42P02"), .{ .message = "there is no parameter $1" });
        return r.raise(at, if (s) |x| try std.fmt.allocPrint(r.a, "query: {s}", .{r.r.text(x)}) else null, .of("42601"), .{
            .message = try std.fmt.allocPrint(r.a, "query returned {d} columns", .{n}),
        });
    }

    fn row(r: *Run, stmt: *Vdbe, s: ?Span, at: Site) StmtError!bool {
        const rc = api.step(stmt);
        if (rc == RC.ROW) return true;
        if (rc == RC.DONE) return false;
        return r.raiseDb(at, if (s) |x| try std.fmt.allocPrint(r.a, "PL/pgSQL expression \"{s}\"", .{r.r.text(x)}) else null, rc);
    }

    // --------------------------------------------------------------- RAISE

    fn raiseStmt(r: *Run, x: *const Raise, at: Site) StmtError!void {
        if (x.again) {
            r.raised = r.handled orelse return r.raise(at, null, .of("0Z002"), .{ .message = "RAISE without parameters cannot be used outside an exception handler" });
            return error.Raised;
        }
        var state: ?[5]u8 = null;
        var name: ?[]const u8 = null;
        var f: ErrorFields = .{ .message = "" };
        var message: ?[]const u8 = null;
        if (x.cond) |c| {
            state = c.code;
            name = c.name;
        }
        if (x.format) |z| {
            var out: std.ArrayList(u8) = .empty;
            var k: usize = 0;
            var i: usize = 0;
            while (i < z.len) : (i += 1) {
                if (z[i] != '%') {
                    try out.append(r.a, z[i]);
                } else if (i + 1 < z.len and z[i + 1] == '%') {
                    try out.append(r.a, '%');
                    i += 1;
                } else {
                    try out.appendSlice(r.a, try r.textOf(x.args[k], at) orelse "<NULL>");
                    k += 1;
                }
            }
            message = out.items;
        }
        for (x.options) |o| {
            const z = try r.textOf(o.value, at) orelse return r.raise(at, null, .of("22004"), .{ .message = "RAISE statement option cannot be null" });
            const taken = switch (o.what) {
                .message => message != null,
                .detail => f.detail != null,
                .hint => f.hint != null,
                .errcode => state != null,
            };
            if (taken) return r.raise(at, null, .of("42601"), .{
                .message = try std.fmt.allocPrint(r.a, "RAISE option already specified: {s}", .{try std.ascii.allocUpperString(r.a, @tagName(o.what))}),
            });
            switch (o.what) {
                .message => message = z,
                .detail => f.detail = z,
                .hint => f.hint = z,
                .errcode => {
                    state = if (errcodes.isCode(z)) z[0..5].* else (errcodes.byName(z) orelse
                        return r.raise(at, null, .of("42704"), .{ .message = try std.fmt.allocPrint(r.a, "unrecognized exception condition \"{s}\"", .{z}) })).*;
                    name = z;
                },
            }
        }
        const code: [5]u8 = state orelse switch (x.level) {
            .exception => "P0001".*,
            .warning => "01000".*,
            else => "00000".*,
        };
        f.message = message orelse name orelse try r.a.dupe(u8, &code);
        if (x.level == .exception) return r.raise(at, null, .{ .sqlstate = code }, f);
        const level: int.Notice.Level = switch (x.level) {
            .debug => .debug,
            .log => .log,
            .info => .info,
            .notice => .notice,
            .warning => .warning,
            .exception => unreachable,
        };
        // (By the setting now: it may be another when the block ends.)
        if (!level.reaches(dialect.noticeLevel(r.db))) return;
        f.context = try std.fmt.allocPrint(r.a, "PL/pgSQL function inline_code_block line {d} at RAISE", .{at.line});
        aux.addNotice(r.v, .{ .level = level, .sqlstate = code, .fields = f });
    }
};

/// The value of a literal format()'s %L wrote (in its place); null of NULL.
fn unquote(z: []u8) ?[]const u8 {
    const escapes = std.mem.startsWith(u8, z, "E'") or std.mem.startsWith(u8, z, " E'");
    const open = std.mem.indexOfScalar(u8, z, '\'') orelse return null;
    var n: usize = 0;
    var i = open + 1;
    while (i + 1 < z.len) : (i += 1) {
        if (z[i] == '\'' or (escapes and z[i] == '\\')) i += 1;
        z[n] = z[i];
        n += 1;
    }
    return z[0..n];
}

test "plpgsql: the reader" {
    try dialect.Dialect.requireBuilt(&.{.postgres});
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = [_][:0]const u8{
        "BEGIN END",
        "<<a>> DECLARE BEGIN NULL; END a;",
        "BEGIN IF a THEN IF b THEN END IF; ELSIF c THEN NULL; ELSE NULL; END IF; END",
        "BEGIN INSERT INTO t VALUES (1); EXCEPTION WHEN a_name OR OTHERS THEN END",
    };
    for (good[0..3]) |z| {
        var r: Reader = .init(a, z, true, true);
        _ = try r.program();
    }
    const bad = [_]struct { [:0]const u8, []const u8, []const u8 }{
        .{ good[3], "42704", "unrecognized exception condition \"a_name\"" },
        .{ "", "42601", "syntax error at end of input" },
        .{ "BEGIN ; END", "42601", "syntax error at or near \";\"" },
        .{ "BEGIN FOR i IN 1..3 LOOP NULL; END LOOP; END", "0A000", "FOR in a DO block is not supported" },
        .{ "DECLARE x int; BEGIN END", "0A000", "DECLARE in a DO block is not supported" },
        .{ "BEGIN x := 1; END", "42601", "\"x\" is not a known variable" },
        .{ "BEGIN SELECT 1 INTO x; END", "42601", "\"x\" is not a known variable" },
        .{ "BEGIN SELECT 1 +; END", "42601", "syntax error at end of input" },
        .{ "BEGIN IF (1 THEN NULL; END IF; END", "42601", "mismatched parentheses at or near \";\"" },
        .{ "BEGIN RAISE 'a %'; END", "42601", "too few parameters specified for RAISE" },
    };
    for (bad) |x| {
        var r: Reader = .init(a, x[0], true, true);
        try t.expectError(error.Bad, r.program());
        try t.expectEqualStrings(x[2], r.problem.message);
        try t.expectEqualStrings(x[1], &r.problem.state.sqlstate);
    }
    var deep: std.ArrayList(u8) = .empty;
    for (0..200) |_| try deep.appendSlice(a, "BEGIN ");
    var r: Reader = .init(a, try deep.toOwnedSliceSentinel(a, 0), true, true);
    try t.expectError(error.Bad, r.program());
    try t.expectEqualStrings("54001", &r.problem.state.sqlstate);
}

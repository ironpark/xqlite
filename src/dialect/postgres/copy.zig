//! COPY {table [(columns)] | (query)} {FROM STDIN | TO STDOUT} [options].
//!
//! The statement becomes the query whose rows go to the client, or an
//! INSERT of one row whose parameters are the fields of a line; its
//! options go with it (sql/copy.zig, Stmt.copy()) for the wire server,
//! which reads and writes the lines (src/server/pg/copy.zig). Only a
//! connection whose owner carries the data (Db.carryCopies()) compiles
//! one: run as they are, the statements would not do what COPY says.
//! Files and programs of the server are not supported.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const build = @import("../../sql/build.zig");
const ir = @import("../../ir/ir.zig");
const parser = @import("parser.zig");
const commands = @import("commands.zig");
const Copy = @import("../../sql/copy.zig").Copy;

const Parser = parser.Parser;
const Error = commands.Error;
const isWord = commands.isWord;
const eatWord = commands.eatWord;
const expectWord = commands.expectWord;

/// The options as written, before they are checked against each other.
const Options = struct {
    format: ?[]const u8 = null,
    delimiter: ?[]const u8 = null,
    null_text: ?[]const u8 = null,
    quote: ?[]const u8 = null,
    escape: ?[]const u8 = null,
    header: ?Copy.Header = null,
    freeze: ?bool = null,
    encoding: ?[]const u8 = null,
    on_error: ?[]const u8 = null,
    log_verbosity: ?[]const u8 = null,
    reject_limit: bool = false,
    default: ?[]const u8 = null,
    force_quote: ?Columns = null,
    force_not_null: ?Columns = null,
    force_null: ?Columns = null,
};

/// The columns of a FORCE option; null for `*`.
const Columns = struct { names: ?[]const []const u8 };

pub fn statement(ps: *Parser) Error!void {
    const a = ps.arena;
    const p = ps.p.?;
    const sql = ps.c.sql;
    ir.stmt.command(p, .{ .verb = .copy });
    ps.c.skip(); // COPY
    var o: Options = .{};
    if (isWord(ps, ps.c.peek(), "binary") and ps.c.peekAt(1).kind != .dot and !isWord(ps, ps.c.peekAt(1), "from") and !isWord(ps, ps.c.peekAt(1), "to")) {
        ps.c.skip();
        o.format = "binary";
    }
    if (ps.c.peek().kind == .lparen) return query(ps, &o);

    const at = ps.c.peek().start;
    const q = try ps.qname();
    const written = sql[at..ps.c.lastEnd()];
    var names: std.ArrayList([]const u8) = .empty;
    if (ps.c.eat(.lparen)) {
        while (true) {
            try names.append(a, (try ps.colId()).text);
            if (!ps.c.eat(.comma)) break;
        }
        _ = try ps.c.expect(.rparen);
    }
    const from = eatWord(ps, "from");
    if (!from) try expectWord(ps, "to");
    const file = try target(ps);
    if (eatWord(ps, "using")) {
        try expectWord(ps, "delimiters");
        o.delimiter = try string(ps);
    } else if (eatWord(ps, "delimiters")) o.delimiter = try string(ps);
    try options(ps, &o, from);
    if (isWord(ps, ps.c.peek(), "where")) {
        if (!from) return ps.c.failState(ps.c.peek().start, .of("42601"), "WHERE clause not allowed with COPY TO", .{});
        return ps.unsupported(ps.c.peek().start, "COPY FROM ... WHERE");
    }
    try end(ps);

    // The table: its errors have no position, as PostgreSQL's.
    const table = try find(ps, q);
    var cols: std.ArrayList(Copy.Column) = .empty;
    if (names.items.len == 0) {
        for (table.cols) |*c| if (!c.col_flags.intersects(.NOINSERT)) try cols.append(a, .{ .name = c.name() });
    } else for (names.items, 0..) |name, i| {
        const c = try column(ps, table, q.name.text, name);
        for (names.items[0..i]) |x| if (std.mem.eql(u8, x, name)) return twice(ps, name);
        try cols.append(a, .{ .name = c.name() });
    }
    var x = try check(ps, &o, from);
    x.relation = q.name.text;
    try @import("matview.zig").guardCopy(ps, table, from);
    if (table.isView()) return ps.failFields(null, .of("42809"), if (from) .{
        .message = try std.fmt.allocPrint(a, "cannot copy to view \"{s}\"", .{q.name.text}),
        .hint = "To enable copying to a view, provide an INSTEAD OF INSERT trigger.",
    } else .{
        .message = try std.fmt.allocPrint(a, "cannot copy from view \"{s}\"", .{q.name.text}),
        .hint = "Try the COPY (SELECT ...) TO variant.",
    });
    for ([_]?Columns{ o.force_quote, o.force_not_null, o.force_null }, [_][]const u8{ "FORCE_QUOTE", "FORCE_NOT_NULL", "FORCE_NULL" }, 0..) |f, what, k| {
        const list = f orelse continue;
        if (list.names) |l| for (l, 0..) |name, i| {
            const c = try column(ps, table, q.name.text, name);
            for (l[0..i]) |y| if (std.mem.eql(u8, y, name)) return twice(ps, name);
            for (cols.items) |*y| {
                if (!std.mem.eql(u8, y.name, c.name())) continue;
                if (k == 1) y.force_not_null = true;
                if (k == 2) y.force_null = true;
                break;
            } else return ps.c.failState(null, .of("42P10"), "{s} column \"{s}\" not referenced by COPY", .{ what, name });
        } else for (cols.items) |*y| {
            if (k == 1) y.force_not_null = true;
            if (k == 2) y.force_null = true;
        };
    }
    x.columns = cols.items;
    if (file) |f| return noFile(ps, f, from);
    try carried(ps);

    var text: std.ArrayList(u8) = .empty;
    const list = try nameList(a, cols.items);
    if (!from) {
        try text.print(a, "SELECT {s} FROM {s}", .{ list, written });
    } else if (cols.items.len == 0) {
        try text.print(a, "INSERT INTO {s} DEFAULT VALUES", .{written});
    } else {
        try text.print(a, "INSERT INTO {s} ({s}) OVERRIDING SYSTEM VALUE VALUES (", .{ written, list });
        for (0..cols.items.len) |i| try text.print(a, "{s}${d}", .{ if (i > 0) ", " else "", i + 1 });
        try text.append(a, ')');
    }
    p.xq_copy = try x.dupe(a);
    const z = try a.dupeSentinel(u8, text.items, 0);
    var sub = Parser.init(a, z, 0, null, .of(p.db)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseFailed => unreachable,
    };
    sub.quiet_names = true;
    try compile(ps, z, &sub, false);
}

/// COPY (query) TO STDOUT.
fn query(ps: *Parser, o: *Options) Error!void {
    const a = ps.arena;
    const sql = ps.c.sql;
    ps.c.skip(); // (
    const q = ps.c.peek();
    const returns = for ([_][]const u8{ "insert", "update", "delete", "merge" }) |w| {
        if (isWord(ps, q, w)) break false;
    } else true;
    if (returns and !(q.kind == .lparen or isWord(ps, q, "select") or isWord(ps, q, "values") or isWord(ps, q, "table") or isWord(ps, q, "with"))) return ps.c.syntaxError();
    var depth: usize = 1;
    var returning = false;
    var into = false;
    while (true) {
        const t = ps.c.peek();
        switch (t.kind) {
            .eof, .semi => return ps.c.syntaxError(),
            .lparen => depth += 1,
            .rparen => {
                depth -= 1;
                if (depth == 0) break;
            },
            .param => return ps.c.failState(t.start, .of("42P02"), "there is no parameter ${s}", .{ps.val(t)}),
            else => if (depth == 1) {
                if (isWord(ps, t, "returning")) returning = true;
                if (isWord(ps, q, "select") and isWord(ps, t, "into")) into = true;
            },
        }
        ps.c.skip();
    }
    const stop = ps.c.peek().start;
    ps.c.skip(); // )
    try expectWord(ps, "to");
    const file = try target(ps);
    try options(ps, o, false);
    try end(ps);
    var x = try check(ps, o, false);
    if (into) return ps.c.failState(null, .of("0A000"), "COPY (SELECT INTO) is not supported", .{});
    if (!returns and !returning) return ps.c.failState(null, .of("0A000"), "COPY query must have a RETURNING clause", .{});
    if (o.force_quote) |f| if (f.names) |l| {
        x.force_quote = l;
    };
    if (file) |f| return noFile(ps, f, false);
    try carried(ps);
    ps.p.?.xq_copy = try x.dupe(a);
    // The query's tokens, where they are in the statement: its errors are
    // at their places.
    var sub = Parser.init(a, sql, q.start, null, .of(ps.p.?.db)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseFailed => return ps.c.syntaxError(),
    };
    const toks = try a.dupe(@TypeOf(sub.c.src.toks[0]), sub.c.src.toks);
    const n = for (toks, 0..) |t, i| {
        if (t.start == stop) break i;
    } else unreachable;
    toks[n].kind = .eof;
    toks[n].end = toks[n].start;
    sub.c.src = .init(toks[0 .. n + 1]);
    sub.end = stop;
    sub.quiet_names = true;
    try compile(ps, sql, &sub, true);
}

/// Compile the statement `sub` reads, of `text`, as this one's program;
/// `placed`: the places in it are those of the statement.
fn compile(ps: *Parser, text: [:0]const u8, sub: *Parser, placed: bool) Error!void {
    @import("frontend.zig").compile(ps.p.?, text, sub) catch |err| switch (err) {
        error.ParseFailed => {
            const pos = sub.c.diag.pos;
            const e = ps.c.failedIn(&sub.c, error.ParseFailed);
            if (placed) ps.c.diag.pos = pos;
            return e;
        },
        else => |e| return e,
    };
}

/// Fails unless the connection's owner carries the data of a COPY.
fn carried(ps: *Parser) Error!void {
    if (ps.p.?.db.xq.postgres.carries_copies) return;
    return ps.failFields(null, .of("0A000"), .{
        .message = "COPY FROM STDIN and TO STDOUT need a connection of the PostgreSQL protocol",
        .hint = "Connect to `xqlite serve --pg`.",
    });
}

fn noFile(ps: *Parser, what: Target, from: bool) Error {
    return ps.failFields(null, .of("0A000"), .{
        .message = try std.fmt.allocPrint(ps.arena, "COPY {s} a {s} of the server is not supported", .{ if (from) "from" else "to", @tagName(what) }),
        .hint = "Copy from the client: COPY FROM STDIN and TO STDOUT, psql's \\copy.",
    });
}

const Target = enum { file, program };

/// STDIN or STDOUT (either, as in PostgreSQL: null), a file or a program.
fn target(ps: *Parser) Error!?Target {
    if (eatWord(ps, "stdin") or eatWord(ps, "stdout")) return null;
    const program = eatWord(ps, "program");
    _ = try string(ps);
    return if (program) .program else .file;
}

fn end(ps: *Parser) Error!void {
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
}

fn string(ps: *Parser) Error![]const u8 {
    const t = ps.c.peek();
    if (t.kind != .string) return ps.c.syntaxError();
    ps.c.skip();
    return ps.val(t);
}

// ================================================================= options

fn options(ps: *Parser, o: *Options, from: bool) Error!void {
    const with = eatWord(ps, "with");
    if (ps.c.eat(.lparen)) {
        while (true) {
            try option(ps, o, from);
            if (!ps.c.eat(.comma)) break;
        }
        _ = try ps.c.expect(.rparen);
        return;
    }
    _ = with;
    // The syntax before PostgreSQL 9.0.
    while (true) {
        const t = ps.c.peek();
        if (eatWord(ps, "binary")) {
            try put(ps, t.start, &o.format, "binary");
        } else if (eatWord(ps, "csv")) {
            try put(ps, t.start, &o.format, "csv");
        } else if (eatWord(ps, "freeze")) {
            try put(ps, t.start, &o.freeze, true);
        } else if (eatWord(ps, "header")) {
            try put(ps, t.start, &o.header, .line);
        } else if (eatWord(ps, "force")) {
            if (eatWord(ps, "quote")) {
                try put(ps, t.start, &o.force_quote, try columnList(ps));
            } else if (eatWord(ps, "null")) {
                try put(ps, t.start, &o.force_null, try columnList(ps));
            } else {
                try expectWord(ps, "not");
                try expectWord(ps, "null");
                try put(ps, t.start, &o.force_not_null, try columnList(ps));
            }
        } else if (eatWord(ps, "encoding")) {
            try put(ps, t.start, &o.encoding, try string(ps));
        } else inline for (.{ .{ "delimiter", "delimiter" }, .{ "null", "null_text" }, .{ "quote", "quote" }, .{ "escape", "escape" } }) |k| {
            if (eatWord(ps, k[0])) {
                _ = eatWord(ps, "as");
                try put(ps, t.start, &@field(o, k[1]), try string(ps));
                break;
            }
        } else return;
    }
}

/// `* | name, ...` of a FORCE option of the old syntax.
fn columnList(ps: *Parser) Error!Columns {
    if (ps.c.eatOp("*")) return .{ .names = null };
    var l: std.ArrayList([]const u8) = .empty;
    while (true) {
        try l.append(ps.arena, (try ps.colId()).text);
        if (!ps.c.eat(.comma)) break;
    }
    return .{ .names = l.items };
}

/// Set an option, which must not be set yet.
fn put(ps: *Parser, pos: usize, slot: anytype, v: @typeInfo(@TypeOf(slot.*)).optional.child) Error!void {
    if (slot.* != null) return ps.c.failState(pos, .of("42601"), "conflicting or redundant options", .{});
    slot.* = v;
}

/// name [value] of the parenthesized options.
fn option(ps: *Parser, o: *Options, from: bool) Error!void {
    const a = ps.arena;
    const at = ps.c.peek().start;
    const name = (try ps.anyName()).text;
    // The value: a word or string, a number, `*`, a list of names, none.
    var text: ?[]const u8 = null;
    var list: ?Columns = null;
    const t = ps.c.peek();
    switch (t.kind) {
        .word, .quoted_ident, .string, .integer, .float => {
            ps.c.skip();
            text = ps.val(t);
        },
        .lparen => {
            ps.c.skip();
            list = try columnList(ps);
            if (list.?.names == null) return ps.c.syntaxErrorAt(t);
            _ = try ps.c.expect(.rparen);
        },
        else => if (ps.c.eatOp("*")) {
            list = .{ .names = null };
        },
    }
    const eql = std.mem.eql;
    inline for (.{ .{ "delimiter", "delimiter" }, .{ "null", "null_text" }, .{ "quote", "quote" }, .{ "escape", "escape" }, .{ "default", "default" } }) |k| if (eql(u8, name, k[0])) {
        return put(ps, at, &@field(o, k[1]), text orelse return needs(ps, name));
    };
    inline for (.{ "force_quote", "force_not_null", "force_null" }) |k| if (eql(u8, name, k)) {
        return put(ps, at, &@field(o, k), list orelse return ps.c.failState(at, .of("22023"), "argument to option \"{s}\" must be a list of column names", .{name}));
    };
    if (eql(u8, name, "format")) {
        if (o.format != null) return put(ps, at, &o.format, "");
        const f = text orelse return needs(ps, name);
        if (std.meta.stringToEnum(Copy.Format, f) == null) return ps.c.failState(at, .of("22023"), "COPY format \"{s}\" not recognized", .{f});
        o.format = f;
    } else if (eql(u8, name, "freeze")) {
        try put(ps, at, &o.freeze, boolean(text) orelse return ps.c.failState(null, .of("42601"), "{s} requires a Boolean value", .{name}));
    } else if (eql(u8, name, "header")) {
        if (text != null and std.ascii.eqlIgnoreCase(text.?, "match")) {
            if (!from) return ps.c.failState(null, .of("0A000"), "cannot use \"{s}\" with HEADER in COPY TO", .{text.?});
            return put(ps, at, &o.header, .match);
        }
        const on = boolean(text) orelse return ps.c.failState(null, .of("42601"), "{s} requires a Boolean value or \"match\"", .{name});
        try put(ps, at, &o.header, if (on) .line else .none);
    } else if (eql(u8, name, "encoding")) {
        const e = text orelse return needs(ps, name);
        try put(ps, at, &o.encoding, e);
        if (!isUtf8(e)) return ps.c.failState(at, .of("22023"), "argument to option \"{s}\" must be a valid encoding name", .{name});
    } else if (eql(u8, name, "on_error")) {
        if (!from) return ps.c.failState(at, .of("22023"), "COPY ON_ERROR cannot be used with COPY TO", .{});
        const v = text orelse "stop";
        if (std.ascii.eqlIgnoreCase(v, "ignore")) return ps.unsupported(at, "COPY ... ON_ERROR ignore");
        if (!std.ascii.eqlIgnoreCase(v, "stop")) return ps.c.failState(at, .of("22023"), "COPY ON_ERROR \"{s}\" not recognized", .{v});
        try put(ps, at, &o.on_error, v);
    } else if (eql(u8, name, "log_verbosity")) {
        const v = text orelse "default";
        for ([_][]const u8{ "silent", "default", "verbose" }) |k| {
            if (std.ascii.eqlIgnoreCase(v, k)) break;
        } else return ps.c.failState(at, .of("22023"), "COPY LOG_VERBOSITY \"{s}\" not recognized", .{v});
        try put(ps, at, &o.log_verbosity, v);
    } else if (eql(u8, name, "reject_limit")) {
        o.reject_limit = true;
    } else return ps.c.failState(at, .of("42601"), "option \"{s}\" not recognized", .{try a.dupe(u8, name)});
}

fn needs(ps: *Parser, name: []const u8) Error {
    return ps.c.failState(null, .of("42601"), "{s} requires a parameter", .{name});
}

/// A Boolean option's value (defGetBoolean()): none is true.
fn boolean(text: ?[]const u8) ?bool {
    const v = text orelse return true;
    for ([_][]const u8{ "true", "on", "1" }) |k| if (std.ascii.eqlIgnoreCase(v, k)) return true;
    for ([_][]const u8{ "false", "off", "0" }) |k| if (std.ascii.eqlIgnoreCase(v, k)) return false;
    return null;
}

/// The names of the one encoding there is.
fn isUtf8(name: []const u8) bool {
    for ([_][]const u8{ "utf8", "utf-8", "unicode", "utf_8" }) |k| if (std.ascii.eqlIgnoreCase(name, k)) return true;
    return false;
}

/// The options checked against each other, in PostgreSQL's order
/// (ProcessCopyOptions()).
fn check(ps: *Parser, o: *const Options, from: bool) Error!Copy {
    const a = ps.arena;
    var x: Copy = .{ .from = from, .format = if (o.format) |f| std.meta.stringToEnum(Copy.Format, f).? else .text };
    const csv = x.format == .csv;
    if (x.format == .binary) {
        if (o.delimiter != null) return no(ps, "42601", "cannot specify DELIMITER in BINARY mode");
        if (o.null_text != null) return no(ps, "42601", "cannot specify NULL in BINARY mode");
        if (o.default != null) return no(ps, "42601", "cannot specify DEFAULT in BINARY mode");
    }
    const delimiter = o.delimiter orelse if (csv) "," else "\t";
    x.null_text = o.null_text orelse if (csv) "" else "\\N";
    if (delimiter.len != 1) return no(ps, "0A000", "COPY delimiter must be a single one-byte character");
    x.delimiter = delimiter[0];
    if (x.delimiter == '\r' or x.delimiter == '\n') return no(ps, "22023", "COPY delimiter cannot be newline or carriage return");
    if (std.mem.indexOfAny(u8, x.null_text, "\r\n") != null) return no(ps, "22023", "COPY null representation cannot use newline or carriage return");
    if (!csv and (x.delimiter == '\\' or x.delimiter == '.' or std.ascii.isDigit(x.delimiter) or std.ascii.isLower(x.delimiter)))
        return ps.c.failState(null, .of("22023"), "COPY delimiter cannot be \"{s}\"", .{try a.dupe(u8, delimiter)});
    x.header = o.header orelse .none;
    if (x.format == .binary and x.header != .none) return no(ps, "0A000", "cannot specify HEADER in BINARY mode");
    if (o.quote) |q| {
        if (!csv) return no(ps, "0A000", "COPY QUOTE requires CSV mode");
        if (q.len != 1) return no(ps, "0A000", "COPY quote must be a single one-byte character");
        x.quote = q[0];
    }
    if (csv and x.delimiter == x.quote) return no(ps, "22023", "COPY delimiter and quote must be different");
    x.escape = x.quote;
    if (o.escape) |e| {
        if (!csv) return no(ps, "0A000", "COPY ESCAPE requires CSV mode");
        if (e.len != 1) return no(ps, "0A000", "COPY escape must be a single one-byte character");
        x.escape = e[0];
    }
    if (o.force_quote) |f| {
        if (!csv) return no(ps, "0A000", "COPY FORCE_QUOTE requires CSV mode");
        if (from) return no(ps, "22023", "COPY FORCE_QUOTE cannot be used with COPY FROM");
        if (f.names) |l| x.force_quote = l else x.force_quote_all = true;
    }
    if (o.force_not_null != null) {
        if (!csv) return no(ps, "0A000", "COPY FORCE_NOT_NULL requires CSV mode");
        if (!from) return no(ps, "22023", "COPY FORCE_NOT_NULL cannot be used with COPY TO");
    }
    if (o.force_null != null) {
        if (!csv) return no(ps, "0A000", "COPY FORCE_NULL requires CSV mode");
        if (!from) return no(ps, "22023", "COPY FORCE_NULL cannot be used with COPY TO");
    }
    if (std.mem.indexOfScalar(u8, x.null_text, x.delimiter) != null) return no(ps, "22023", "COPY delimiter character must not appear in the NULL specification");
    if (csv and std.mem.indexOfScalar(u8, x.null_text, x.quote) != null) return no(ps, "22023", "CSV quote character must not appear in the NULL specification");
    // (FREEZE itself changes nothing: there is no visibility map.)
    if (o.freeze == true and !from) return no(ps, "22023", "COPY FREEZE cannot be used with COPY TO");
    if (o.default != null) {
        if (!from) return no(ps, "0A000", "COPY DEFAULT cannot be used with COPY TO");
        return ps.unsupported(0, "COPY ... DEFAULT");
    }
    if (o.reject_limit) return no(ps, "22023", "COPY REJECT_LIMIT requires ON_ERROR to be set to IGNORE");
    return x;
}

fn no(ps: *Parser, comptime state: *const [5]u8, comptime msg: []const u8) Error {
    return ps.c.failState(null, .of(state), msg, .{});
}

// =================================================================== names

fn find(ps: *Parser, q: parser.QName) Error!*int.Table {
    const r = ps.lookup(q, .relation) catch |err| switch (err) {
        error.ParseFailed => {
            if (!ps.c.diag.failed) return err;
            ps.c.diag.pos = null;
            // (A query names the relation: "s.t" does not exist.)
            if (q.schema) |x| if (std.mem.startsWith(u8, ps.c.diag.msg, "relation \"") and std.mem.indexOf(u8, ps.c.diag.msg, ".") != null) {
                return ps.c.failState(null, .of("3F000"), "schema \"{s}\" does not exist", .{x.text});
            };
            return err;
        },
        else => |e| return e,
    };
    try ps.readSchema();
    return build.findTable(ps.p.?.db, r.q.name.text, if (r.q.schema) |s| s.text else null) orelse
        ps.c.failState(null, .of("42P01"), "relation \"{s}\" does not exist", .{q.name.text});
}

fn column(ps: *Parser, table: *const int.Table, relation: []const u8, name: []const u8) Error!*const int.Column {
    const c = for (table.cols) |*c| {
        if (std.mem.eql(u8, c.name(), name) and !c.col_flags.HIDDEN) break c;
    } else return ps.c.failState(null, .of("42703"), "column \"{s}\" of relation \"{s}\" does not exist", .{ name, relation });
    if (c.col_flags.intersects(.GENERATED)) return ps.failFields(null, .of("42P10"), .{
        .message = try std.fmt.allocPrint(ps.arena, "column \"{s}\" is a generated column", .{name}),
        .detail = "Generated columns cannot be used in COPY.",
    });
    return c;
}

fn twice(ps: *Parser, name: []const u8) Error {
    return ps.c.failState(null, .of("42701"), "column \"{s}\" specified more than once", .{name});
}

fn nameList(a: std.mem.Allocator, cols: []const Copy.Column) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cols, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.append(a, '"');
        for (c.name) |ch| {
            if (ch == '"') try out.append(a, '"');
            try out.append(a, ch);
        }
        try out.append(a, '"');
    }
    return out.items;
}

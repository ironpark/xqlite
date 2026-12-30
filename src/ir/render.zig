//! Rendering the syntax tree IR (tree.zig) as SQLite text, for what the
//! schema keeps: CREATE TABLE (CHECK, DEFAULT, generated columns), CREATE
//! INDEX (index expressions), CREATE VIEW (the query), ALTER TABLE.
//! sqlite_schema stores the text, sqlite3 and the SQLite frontend read it
//! back (in whatever dialect the reading connection speaks).
//!
//! The contract with lower.zig: for every tree `t` this file accepts,
//! the SQLite frontend compiling render(t) means what lower(t) means, in
//! the SQLite dialect and in the dialect that built `t`. So a semantic
//! node is spelled as lower.zig lowers it, a node without SQLite syntax
//! as a call of the engine function lowering uses (xq_like(), xq_div(),
//! xq_coerce() ...: dialect.Hooks.engine_functions, visible in every
//! dialect), a function of a dialect's table by its qualified name
//! (xq_postgres_greatest) and a SQLite built-in the connection's dialect
//! shadows as xq_sqlite_<name> (lower.functionName()). The exception is
//! IdentityDefault, written nextval('seq') as PostgreSQL shows a serial
//! column's default: lowering fills identity columns itself.
//!
//! Identifiers are always quoted and operators fully parenthesized, so
//! the text does not depend on SQLite's precedence or keywords.

const std = @import("std");
const int = @import("../sql/sqlite_int.zig");
const ir = @import("ir.zig");
const tree = @import("tree.zig");
const lower = @import("lower.zig");
const desugar = @import("desugar.zig");
const Quoted = @import("../dialect/dialect.zig").Quoted;

pub const Error = error{ OutOfMemory, Failed };

/// The text of query `s` (whose positions are offsets of `src`), in
/// the arena of `p`; on error.Failed the error is left in `p`.
pub fn select(p: *int.Parse, src: [:0]const u8, s: *const tree.Select) Error![:0]const u8 {
    var r: Renderer = .{ .p = p, .src = src };
    try r.select(s);
    return r.text();
}

/// The text of expression `e`.
pub fn expr(p: *int.Parse, src: [:0]const u8, e: *const tree.Expr) Error![:0]const u8 {
    var r: Renderer = .{ .p = p, .src = src };
    try r.expr(e);
    return r.text();
}

/// The text of a CREATE TABLE/INDEX/VIEW or ALTER TABLE statement (what
/// lower.zig lowers them as).
pub fn statement(p: *int.Parse, src: [:0]const u8, s: tree.Stmt) Error![:0]const u8 {
    var r: Renderer = .{ .p = p, .src = src };
    return switch (s) {
        .create_table => |x| r.createTable(x),
        .create_index => |x| r.createIndex(x),
        .create_view => |x| r.createView(x),
        .alter_table => |x| r.alterTable(x),
        .select => |x| select(p, src, x),
        else => r.fail(0, "this statement has no SQLite text", .{}),
    };
}

const display_tag = "xq_display:";

/// The display text of view text `sql` (CreateView.display); null if
/// there is none or the query is no longer the one it was written with
/// (a rename), and then `plain` is the text without its comment (else
/// `sql` as it is).
pub const ViewText = struct { display: ?[]const u8, plain: []const u8 };

pub fn displayOf(a: std.mem.Allocator, sql: []const u8) error{OutOfMemory}!ViewText {
    const start = std.mem.indexOf(u8, sql, "/*" ++ display_tag) orelse return .{ .display = null, .plain = sql };
    const body = start + 2 + display_tag.len;
    const close = std.mem.indexOfPos(u8, sql, body, "*/") orelse return .{ .display = null, .plain = sql };
    var rest = close + 2;
    if (rest < sql.len and sql[rest] == ' ') rest += 1;
    const inner = sql[body..close];
    if (inner.len >= 17 and inner[16] == ':') {
        if (std.fmt.parseInt(u64, inner[0..16], 16)) |h| {
            if (h == std.hash.Fnv1a_64.hash(sql[rest..])) return .{ .display = inner[17..], .plain = sql };
        } else |_| {}
    }
    return .{ .display = null, .plain = try std.mem.concat(a, u8, &.{ sql[0..start], sql[rest..] }) };
}

/// View text `sql` without its display text's comment.
pub fn withoutDisplay(a: std.mem.Allocator, sql: []const u8) error{OutOfMemory}![]const u8 {
    const start = std.mem.indexOf(u8, sql, "/*" ++ display_tag) orelse return sql;
    var rest = (std.mem.indexOfPos(u8, sql, start, "*/") orelse return sql) + 2;
    if (rest < sql.len and sql[rest] == ' ') rest += 1;
    return std.mem.concat(a, u8, &.{ sql[0..start], sql[rest..] });
}

pub const Renderer = struct {
    p: *int.Parse,
    /// The text the positions of the tree are offsets of.
    src: [:0]const u8,
    out: std.ArrayList(u8) = .empty,
    /// In a DEFAULT, which SQLite compiles without resolving names: `x IS
    /// TRUE` there is `x IS 1`, not a truth test (truthTest()).
    in_default: bool = false,
    /// The query as the frontend wrote it, for a view's display text
    /// (PostgreSQL's pg_get_viewdef()): not desugared, DISTINCT ON,
    /// GROUPING SETS (ROLLUP, CUBE), FETCH ... WITH TIES, INTERSECT ALL,
    /// EXCEPT ALL and LATERAL written as such. Not SQLite text.
    keep: bool = false,

    fn a(r: *Renderer) std.mem.Allocator {
        return r.p.arena;
    }

    pub fn fail(r: *Renderer, pos: u32, comptime fmt: []const u8, args: anytype) Error {
        const z: ?[*]const u8 = if (pos < r.src.len) r.src.ptr + pos else null;
        ir.stmt.errorMsgAt(r.p, z, fmt, args);
        return error.Failed;
    }

    pub fn put(r: *Renderer, s: []const u8) Error!void {
        try r.out.appendSlice(r.a(), s);
    }

    pub fn print(r: *Renderer, comptime fmt: []const u8, args: anytype) Error!void {
        try r.out.print(r.a(), fmt, args);
    }

    /// The text so far, NUL-terminated, in the arena.
    pub fn text(r: *Renderer) Error![:0]const u8 {
        return r.a().dupeSentinel(u8, r.out.items, 0);
    }

    pub fn ident(r: *Renderer, name: []const u8) Error!void {
        try r.print("{f}", .{Quoted('"'){ .z = name }});
    }

    pub fn string(r: *Renderer, s: []const u8) Error!void {
        try r.print("{f}", .{Quoted('\''){ .z = s }});
    }

    pub fn qname(r: *Renderer, q: tree.QName) Error!void {
        if (q.schema) |s| {
            try r.ident(s.text);
            try r.put(".");
        }
        try r.ident(q.name.text);
    }

    /// A collation name: bare if it is a plain word (BINARY, NOCASE),
    /// else quoted.
    pub fn collation(r: *Renderer, name: []const u8) Error!void {
        for (name) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) return r.ident(name);
        }
        return r.put(name);
    }

    fn functionName(r: *Renderer, name: []const u8, owner: ?@import("../dialect/dialect.zig").Dialect) Error![]const u8 {
        return lower.functionName(r.p, name, owner, true);
    }

    // ====================================================== expressions

    pub fn expr(r: *Renderer, e: *const tree.Expr) Error!void {
        switch (e.kind) {
            .column => |names| {
                for (names, 0..) |n, i| {
                    if (i > 0) try r.put(".");
                    try r.ident(n.text);
                }
            },
            .integer, .float => |t| try r.put(t),
            .string => |s| try r.string(s),
            .blob => |hex| try r.print("X'{s}'", .{hex}),
            .null => try r.put("NULL"),
            .boolean => |b| try r.put(if (b) "TRUE" else "FALSE"),
            .param => return r.fail(e.pos, "parameters are not allowed in the schema", .{}),
            .default => return r.fail(e.pos, "DEFAULT is not allowed in this context", .{}),
            .unary => |u| {
                // A negative number.
                if (u.op == .neg and (u.e.kind == .integer or u.e.kind == .float)) {
                    try r.put("-");
                    return r.expr(u.e);
                }
                try r.put(switch (u.op) {
                    .neg => "(-",
                    .plus => "(+",
                    .not => "(NOT ",
                    .bit_not => "(~",
                });
                // "(- -1)", not a comment.
                const at = r.out.items.len;
                try r.expr(u.e);
                if (r.out.items.len > at and (r.out.items[at] == '-' or r.out.items[at] == '+')) try r.out.insert(r.a(), at, ' ');
                try r.put(")");
            },
            .binary => |b| {
                try r.put("(");
                try r.expr(b.l);
                try r.put(switch (b.op) {
                    .add => " + ",
                    .sub => " - ",
                    .mul => " * ",
                    .rem => " % ",
                    .@"and" => " AND ",
                    .@"or" => " OR ",
                    .bit_and => " & ",
                    .bit_or => " | ",
                    .shl => " << ",
                    .shr => " >> ",
                    .json_get => " -> ",
                    .json_get_text => " ->> ",
                });
                try r.expr(b.r);
                try r.put(")");
            },
            .div => |d| switch (d.kind) {
                .sqlite, .real => {
                    try r.put(if (d.kind == .real) "(CAST(" else "(");
                    try r.expr(d.l);
                    try r.put(if (d.kind == .real) " AS REAL) / " else " / ");
                    try r.expr(d.r);
                    try r.put(")");
                },
                .int => try r.call("xq_div", &.{ d.l, d.r }),
            },
            .compare => |c| {
                if (r.in_default and (c.op == .is or c.op == .is_not)) {
                    var rhs = c.r;
                    while (rhs.kind == .collate) rhs = rhs.kind.collate.e;
                    if (rhs.kind == .boolean) return r.truthTest(c.l, rhs.kind.boolean, c.op == .is_not);
                    // x IN () is FALSE, NOT IN () TRUE, for the parser too.
                    if (rhs.kind == .in_list and rhs.kind.in_list.items.len == 0) return r.truthTest(c.l, rhs.kind.in_list.not, c.op == .is_not);
                }
                try r.put("(");
                if (c.collation) |coll| {
                    try r.put("(");
                    try r.expr(c.l);
                    try r.put(" COLLATE ");
                    try r.collation(coll);
                    try r.put(")");
                } else try r.expr(c.l);
                try r.put(switch (c.op) {
                    .eq => " = ",
                    .ne => " <> ",
                    .lt => " < ",
                    .le => " <= ",
                    .gt => " > ",
                    .ge => " >= ",
                    .is => " IS ",
                    .is_not => " IS NOT ",
                });
                try r.expr(c.r);
                try r.put(")");
            },
            .concat => |c| switch (c.null_policy) {
                .propagate => {
                    try r.put("(");
                    for (c.args, 0..) |x, i| {
                        if (i > 0) try r.put(" || ");
                        try r.expr(x);
                    }
                    try r.put(")");
                },
                .skip => try r.call("concat", c.args),
            },
            .cast => |c| try r.cast(c),
            .func => |f| try r.func(f),
            .case => |c| {
                try r.put("CASE");
                if (c.operand) |o| {
                    try r.put(" ");
                    try r.expr(o);
                }
                var i: usize = 0;
                while (i + 1 < c.whens.len) : (i += 2) {
                    try r.put(" WHEN ");
                    try r.expr(c.whens[i]);
                    try r.put(" THEN ");
                    try r.expr(c.whens[i + 1]);
                }
                if (c.@"else") |x| {
                    try r.put(" ELSE ");
                    try r.expr(x);
                }
                try r.put(" END");
            },
            .in_list => |x| {
                try r.put("(");
                try r.expr(x.e);
                try r.put(if (x.not) " NOT IN (" else " IN (");
                try r.exprList(x.items);
                try r.put("))");
            },
            .in_select => |x| {
                try r.put("(");
                try r.expr(x.e);
                try r.put(if (x.not) " NOT IN (" else " IN (");
                try r.select(x.sel);
                try r.put("))");
            },
            .exists => |s| {
                try r.put("(EXISTS (");
                try r.select(s);
                try r.put("))");
            },
            .subquery => |s| {
                try r.put("(");
                try r.select(s);
                try r.put(")");
            },
            .between => |x| {
                try r.put("(");
                try r.expr(x.e);
                try r.put(if (x.not) " NOT BETWEEN " else " BETWEEN ");
                try r.expr(x.lo);
                try r.put(" AND ");
                try r.expr(x.hi);
                try r.put(")");
            },
            .like => |x| try r.like(x),
            .is_null => |x| {
                try r.put("(");
                try r.expr(x.e);
                try r.put(if (x.not) " IS NOT NULL)" else " IS NULL)");
            },
            .is_bool => |x| {
                if (r.in_default) if (x.value) |v| return r.truthTest(x.e, v, x.not);
                try r.put("(");
                try r.expr(x.e);
                try r.put(if (x.not) " IS NOT " else " IS ");
                try r.put(if (x.value) |v| (if (v) "TRUE" else "FALSE") else "NULL");
                try r.put(")");
            },
            .row => |items| {
                if (items.len == 1) return r.expr(items[0]);
                try r.put("(");
                try r.exprList(items);
                try r.put(")");
            },
            .collate => |c| {
                try r.put("(");
                try r.expr(c.e);
                try r.put(" COLLATE ");
                try r.collation(c.collation);
                try r.put(")");
            },
            .coerce => |c| {
                try r.put("xq_coerce(");
                try r.expr(c.e);
                for ([_][]const u8{ c.decl_type, c.schema, c.table, c.column }) |s| {
                    try r.put(", ");
                    try r.string(s);
                }
                try r.print(", {d}, {d})", .{ c.flags(), c.row });
            },
            .identity_default => |d| {
                try r.put("nextval(");
                try r.string(d.sequence);
                try r.put(")");
            },
            .named_param => return r.fail(e.pos, "parameters are not allowed in the schema", .{}),
        }
    }

    /// `e IS [NOT] TRUE/FALSE` as a CASE, which means the same resolved or
    /// not.
    fn truthTest(r: *Renderer, e: *const tree.Expr, value: bool, not: bool) Error!void {
        try r.put(if (value) "CASE WHEN " else "CASE WHEN NOT ");
        try r.expr(e);
        try r.put(if (not) " THEN 0 ELSE 1 END" else " THEN 1 ELSE 0 END");
    }

    pub fn exprList(r: *Renderer, items: []const *tree.Expr) Error!void {
        for (items, 0..) |x, i| {
            if (i > 0) try r.put(", ");
            try r.expr(x);
        }
    }

    /// name(args): a SQLite built-in or an engine function.
    fn call(r: *Renderer, name: []const u8, args: []const *tree.Expr) Error!void {
        try r.put(try r.functionName(name, null));
        try r.put("(");
        try r.exprList(args);
        try r.put(")");
    }

    fn cast(r: *Renderer, c: tree.Cast) Error!void {
        switch (c.mode) {
            .affinity => |t| {
                try r.put("CAST(");
                try r.expr(c.e);
                try r.print(" AS {s})", .{t});
            },
            .func => |f| try r.call(f, &.{c.e}),
            .truncate => |n| {
                try r.print("{s}(CAST(", .{try r.functionName("substr", null)});
                try r.expr(c.e);
                try r.print(" AS TEXT), 1, {d})", .{n});
            },
            .round => |s| {
                try r.print("CAST({s}(", .{try r.functionName("round", null)});
                try r.expr(c.e);
                try r.print(", {d}) AS NUMERIC)", .{s});
            },
            .func_args => |f| {
                try r.print("{s}(", .{try r.functionName(f.func, null)});
                try r.expr(c.e);
                for (f.args) |v| try r.print(", {d}", .{v});
                try r.put(")");
            },
            .typed => |t| {
                try r.print("{s}(", .{try r.functionName(t.func, null)});
                try r.expr(c.e);
                try r.put(", ");
                try r.string(t.type_arg);
                try r.put(")");
            },
        }
    }

    /// As lower.zig lowers it: SQLite's LIKE, or xq_like()/xq_ilike().
    fn like(r: *Renderer, x: tree.Like) Error!void {
        const name: []const u8 = if (x.case_sensitive)
            "xq_like"
        else if (x.escape == .backslash)
            "xq_ilike"
        else
            try r.functionName("like", null);
        if (std.mem.eql(u8, name, "like")) {
            try r.put("(");
            try r.expr(x.e);
            try r.put(if (x.not) " NOT LIKE " else " LIKE ");
            try r.expr(x.pat);
            if (x.escape == .expr) {
                try r.put(" ESCAPE ");
                try r.expr(x.escape.expr);
            }
            return r.put(")");
        }
        try r.put(if (x.not) "(NOT " else "(");
        try r.put(name);
        try r.put("(");
        try r.expr(x.pat);
        try r.put(", ");
        try r.expr(x.e);
        switch (x.escape) {
            .none => if (x.case_sensitive) try r.put(", ''"),
            .backslash => {},
            .expr => |esc| {
                try r.put(", ");
                try r.expr(esc);
            },
        }
        try r.put("))");
    }

    fn func(r: *Renderer, f: *const tree.Func) Error!void {
        const name = try r.functionName(f.name.text, f.dialect);
        try r.put(name);
        // SQLite's keywords, which it calls without parentheses.
        if (f.args.len == 0 and f.over == null) for ([_][]const u8{ "current_date", "current_time", "current_timestamp" }) |z| {
            if (std.ascii.eqlIgnoreCase(name, z)) return;
        };
        try r.put("(");
        if (f.star) {
            try r.put("*");
        } else {
            if (f.distinct) try r.put("DISTINCT ");
            try r.exprList(f.args);
            if (f.order_by.len > 0) {
                try r.put(" ORDER BY ");
                try r.sortList(f.order_by);
            }
        }
        try r.put(")");
        if (f.filter) |flt| {
            try r.put(" FILTER (WHERE ");
            try r.expr(flt);
            try r.put(")");
        }
        if (f.over) |w| {
            try r.put(" OVER ");
            if (w.name_only) return r.ident(w.base.?.text);
            try r.put("(");
            try r.window(w);
            try r.put(")");
        }
    }

    fn window(r: *Renderer, w: *const tree.WindowSpec) Error!void {
        var sep = false;
        if (w.base) |b| {
            try r.ident(b.text);
            sep = true;
        }
        if (w.partition.len > 0) {
            if (sep) try r.put(" ");
            try r.put("PARTITION BY ");
            try r.exprList(w.partition);
            sep = true;
        }
        if (w.order_by.len > 0) {
            if (sep) try r.put(" ");
            try r.put("ORDER BY ");
            try r.sortList(w.order_by);
            sep = true;
        }
        if (w.frame) |fr| {
            if (sep) try r.put(" ");
            try r.put(switch (fr.unit) {
                .rows => "ROWS ",
                .range => "RANGE ",
                .groups => "GROUPS ",
            });
            if (fr.end) |e| {
                try r.put("BETWEEN ");
                try r.bound(fr.start);
                try r.put(" AND ");
                try r.bound(e);
            } else try r.bound(fr.start);
            try r.put(switch (fr.exclude) {
                .none => "",
                .no_others => " EXCLUDE NO OTHERS",
                .current_row => " EXCLUDE CURRENT ROW",
                .group => " EXCLUDE GROUP",
                .ties => " EXCLUDE TIES",
            });
        }
    }

    fn bound(r: *Renderer, b: tree.Bound) Error!void {
        switch (b.kind) {
            .unbounded_preceding => try r.put("UNBOUNDED PRECEDING"),
            .unbounded_following => try r.put("UNBOUNDED FOLLOWING"),
            .current_row => try r.put("CURRENT ROW"),
            .preceding, .following => {
                try r.expr(b.expr.?);
                try r.put(if (b.kind == .preceding) " PRECEDING" else " FOLLOWING");
            },
        }
    }

    pub fn sortList(r: *Renderer, items: []const tree.SortItem) Error!void {
        for (items, 0..) |it, i| {
            if (i > 0) try r.put(", ");
            try r.expr(it.expr);
            try r.put(switch (it.dir) {
                .default => "",
                .asc => " ASC",
                .desc => " DESC",
            });
            try r.put(switch (it.nulls) {
                .default => "",
                .first => " NULLS FIRST",
                .last => " NULLS LAST",
            });
        }
    }

    // =========================================================== SELECT

    pub fn select(r: *Renderer, s_in: *const tree.Select) Error!void {
        const saved = r.src;
        defer r.src = saved;
        if (s_in.src) |t| r.src = t;
        var dz: desugar.Desugar = .{ .p = r.p, .src = r.src, .mode = .render };
        const s = if (r.keep) s_in else try dz.select(s_in);
        if (s.with) |w| {
            try r.put("WITH ");
            if (w.recursive) try r.put("RECURSIVE ");
            for (w.ctes, 0..) |cte, i| {
                if (i > 0) try r.put(", ");
                try r.ident(cte.name.text);
                if (cte.cols.len > 0) try r.nameList(cte.cols);
                try r.put(" AS ");
                if (cte.materialized) |m| try r.put(if (m) "MATERIALIZED " else "NOT MATERIALIZED ");
                try r.put("(");
                try r.select(cte.select);
                try r.put(")");
            }
            try r.put(" ");
        }
        const ordered = s.order_by.len > 0 or s.limit != null or s.offset != null;
        // SQLite takes no ORDER BY/LIMIT after VALUES or after another.
        // Nor a WITH after another.
        const needs_wrap = (ordered and tail(s.body) != .plain) or (s.with != null and headWith(s.body));
        if (needs_wrap) {
            try r.put("SELECT * FROM (");
            try r.body(s.body);
            try r.put(")");
        } else try r.body(s.body);
        if (s.order_by.len > 0) {
            try r.put(" ORDER BY ");
            try r.sortList(s.order_by);
        }
        if (r.keep and s.with_ties) {
            if (s.offset) |x| {
                try r.put(" OFFSET ");
                try r.expr(x);
            }
            try r.put(" FETCH FIRST ");
            if (s.limit) |x| try r.expr(x) else try r.put("1");
            try r.put(" ROWS WITH TIES");
        } else if (s.limit != null or s.offset != null) {
            try r.put(" LIMIT ");
            if (s.limit) |x| try r.expr(x) else try r.put("-1");
            if (s.offset) |x| {
                try r.put(" OFFSET ");
                try r.expr(x);
            }
        }
    }

    pub fn nameList(r: *Renderer, names: []const tree.Name) Error!void {
        try r.put("(");
        for (names, 0..) |n, i| {
            if (i > 0) try r.put(", ");
            try r.ident(n.text);
        }
        try r.put(")");
    }

    fn body(r: *Renderer, b: *const tree.Body) Error!void {
        switch (b.*) {
            .core => |c| try r.core(c),
            .values => |rows| {
                try r.put("VALUES ");
                for (rows, 0..) |row, i| {
                    if (i > 0) try r.put(", ");
                    try r.put("(");
                    try r.exprList(row);
                    try r.put(")");
                }
            },
            .nested => |s| try r.select(s),
            .compound => |c| {
                if (c.all and c.op != .@"union" and !r.keep) return r.fail(0, "{s} ALL is not supported", .{if (c.op == .except) "EXCEPT" else "INTERSECT"});
                try r.operand(c.left, false);
                try r.put(switch (c.op) {
                    .@"union" => if (c.all) " UNION ALL " else " UNION ",
                    .except => if (c.all) " EXCEPT ALL " else " EXCEPT ",
                    .intersect => if (c.all) " INTERSECT ALL " else " INTERSECT ",
                });
                try r.operand(c.right, true);
            },
        }
    }

    /// An operand of a compound: SQLite has no parentheses there, so a
    /// query with its own ORDER BY/LIMIT/WITH (or a compound on the
    /// right) is a subquery.
    fn operand(r: *Renderer, b: *const tree.Body, right: bool) Error!void {
        const wrap = operandWraps(b, right);
        if (wrap) {
            try r.put("SELECT * FROM (");
            try r.body(b);
            try r.put(")");
        } else try r.body(b);
    }

    /// How the text of `b` ends: a nested query without ORDER BY, LIMIT,
    /// OFFSET is written as its body, so look through it.
    pub fn tail(b: *const tree.Body) enum { plain, values, ordered } {
        return switch (b.*) {
            .core => .plain,
            .values => .values,
            .nested => |s| if (s.order_by.len > 0 or s.limit != null or s.offset != null) .ordered else tail(s.body),
            .compound => |c| if (operandWraps(c.right, true)) .plain else tail(c.right),
        };
    }

    /// Whether the text of `b` starts with WITH.
    fn headWith(b: *const tree.Body) bool {
        return switch (b.*) {
            .nested => |s| s.with != null or headWith(s.body),
            .compound => |c| !operandWraps(c.left, false) and headWith(c.left),
            else => false,
        };
    }

    fn operandWraps(b: *const tree.Body, right: bool) bool {
        return switch (b.*) {
            .nested => tail(b) == .ordered or headWith(b) or (right and plainBody(b).* == .compound),
            .compound => right,
            else => false,
        };
    }

    /// The body a nested query without ORDER BY, LIMIT, OFFSET or WITH is
    /// written as.
    fn plainBody(b: *const tree.Body) *const tree.Body {
        var x = b;
        while (x.* == .nested) {
            const s = x.nested;
            if (s.with != null or s.order_by.len > 0 or s.limit != null or s.offset != null) break;
            x = s.body;
        }
        return x;
    }

    fn core(r: *Renderer, c: *const tree.Core) Error!void {
        if (c.hidden > 0) return r.fail(c.pos, "hidden result columns have no SQLite text", .{});
        if (r.keep and c.distinct_on.len > 0) {
            try r.put("SELECT DISTINCT ON (");
            try r.exprList(c.distinct_on);
            try r.put(") ");
        } else try r.put(if (c.distinct) "SELECT DISTINCT " else "SELECT ");
        try r.targets(c.cols);
        if (c.from.len > 0) {
            try r.put(" FROM ");
            try r.from(c.from);
        }
        if (c.where) |w| {
            try r.put(" WHERE ");
            try r.expr(w);
        }
        if (c.group_by.len > 0 or (r.keep and c.grouping_sets != null)) {
            try r.put(" GROUP BY ");
            if (r.keep and c.group_distinct) try r.put("DISTINCT ");
            if (r.keep and c.grouping_sets != null) {
                try r.groupingSets(c);
            } else try r.exprList(c.group_by);
        }
        if (c.having) |h| {
            try r.put(" HAVING ");
            try r.expr(h);
        }
        if (c.windows.len > 0) {
            try r.put(" WINDOW ");
            for (c.windows, 0..) |w, i| {
                if (i > 0) try r.put(", ");
                try r.ident(w.name.text);
                try r.put(" AS (");
                try r.window(w.spec);
                try r.put(")");
            }
        }
    }

    /// The GROUP BY of grouping sets as PostgreSQL's pg_get_viewdef()
    /// has them (keep): one set of expressions a plain GROUP BY (as
    /// parseCheckAggregates() makes it); else the items as written
    /// (`group_written`), with () at the top dropped (all () one ()),
    /// an expression repeated at the top or in a set once and GROUPING
    /// SETS in GROUPING SETS flattened, as transformGroupClause() has
    /// them; without them GROUPING SETS ((a, b), ...).
    fn groupingSets(r: *Renderer, c: *const tree.Core) Error!void {
        const sets = c.grouping_sets.?;
        if (sets.len == 1 and c.group_by.len > 0) return r.exprList(c.group_by);
        const written = c.group_written orelse {
            try r.put("GROUPING SETS (");
            for (sets, 0..) |set, k| {
                if (k > 0) try r.put(", ");
                try r.put("(");
                for (set, 0..) |x, j| {
                    if (j > 0) try r.put(", ");
                    try r.expr(c.group_by[x]);
                }
                try r.put(")");
            }
            return r.put(")");
        };
        var any = false;
        for (written, 0..) |w, i| {
            switch (w) {
                .list => |l| if (l.len == 0) continue,
                .expr => |e| if (for (written[0..i]) |x| {
                    if (x == .expr and desugar.sameExpr(x.expr, e)) break true;
                } else false) continue,
                else => {},
            }
            if (any) try r.put(", ");
            any = true;
            try r.groupItem(w);
        }
        if (!any) try r.put("()");
    }

    /// An item of groupingSets(): an expression, ROLLUP (...), CUBE
    /// (...) or GROUPING SETS (...); in ROLLUP and CUBE an element
    /// (a, b), an expression where one.
    fn groupItem(r: *Renderer, w: tree.GroupItem) Error!void {
        switch (w) {
            .expr => |e| try r.expr(e),
            .list => |l| {
                const xs = try r.onceEach(l);
                if (xs.len == 1) return r.expr(xs[0]);
                try r.put("(");
                try r.exprList(xs);
                try r.put(")");
            },
            .rollup, .cube => |elems| {
                try r.put(if (w == .rollup) "ROLLUP (" else "CUBE (");
                for (elems, 0..) |x, i| {
                    if (i > 0) try r.put(", ");
                    try r.groupItem(x);
                }
                try r.put(")");
            },
            .sets => |items| {
                try r.put("GROUPING SETS (");
                var first = true;
                try r.setsOf(items, &first);
                try r.put(")");
            },
        }
    }

    /// The sets of GROUPING SETS `items` (of the GROUPING SETS in them
    /// flattened): (a, b), (a), (), ROLLUP (...), CUBE (...).
    fn setsOf(r: *Renderer, items: []const tree.GroupItem, first: *bool) Error!void {
        for (items) |x| {
            if (x == .sets) {
                try r.setsOf(x.sets, first);
                continue;
            }
            if (!first.*) try r.put(", ");
            first.* = false;
            switch (x) {
                .expr, .list => {
                    try r.put("(");
                    try r.exprList(if (x == .expr) &.{x.expr} else try r.onceEach(x.list));
                    try r.put(")");
                },
                else => try r.groupItem(x),
            }
        }
    }

    /// `l` with each expression once.
    fn onceEach(r: *Renderer, l: []const *tree.Expr) Error![]const *tree.Expr {
        var xs: std.ArrayList(*tree.Expr) = .empty;
        for (l) |e| {
            const seen = for (xs.items) |x| {
                if (desugar.sameExpr(x, e)) break true;
            } else false;
            if (!seen) try xs.append(r.a(), e);
        }
        return xs.items;
    }

    pub fn targets(r: *Renderer, cols: []const tree.ResultCol) Error!void {
        for (cols, 0..) |rc, i| {
            if (i > 0) try r.put(", ");
            switch (rc) {
                .star => try r.put("*"),
                .table_star => |ts| {
                    try r.ident(ts.names[ts.names.len - 1].text);
                    try r.put(".*");
                },
                .expr => |x| {
                    try r.expr(x.e);
                    if (x.alias) |al| {
                        try r.put(" AS ");
                        try r.ident(al.text);
                    } else if (x.name) |n| {
                        try r.put(" AS ");
                        try r.ident(n);
                    }
                },
            }
        }
    }

    fn from(r: *Renderer, items: []const tree.FromItem) Error!void {
        for (items, 0..) |item, i| {
            if (i > 0) {
                if (item.join == .comma) {
                    try r.put(", ");
                } else {
                    try r.put(" ");
                    if (item.natural) try r.put("NATURAL ");
                    try r.put(switch (item.join) {
                        .left => "LEFT JOIN ",
                        .right => "RIGHT JOIN ",
                        .full => "FULL JOIN ",
                        .straight => "CROSS JOIN ",
                        else => "JOIN ",
                    });
                }
            }
            const cols: []const tree.Name = if (item.alias) |al| al.cols else &.{};
            switch (item.source) {
                .table => |q| {
                    if (cols.len > 0) return r.fail(cols[0].pos, "column aliases of a table are not supported", .{});
                    try r.qname(q);
                },
                .subquery => |s| {
                    // SQLite has no LATERAL: a subquery naming the items
                    // before it has no text (the first item names none).
                    if (item.lateral and i > 0) {
                        if (!r.keep) return r.fail(if (item.alias) |al| al.name.pos else 0, "LATERAL in the query of a view is not supported", .{});
                        try r.put("LATERAL ");
                    }
                    try r.put("(");
                    if (cols.len > 0) {
                        try r.put("WITH \"xq_alias\"");
                        try r.nameList(cols);
                        try r.put(" AS (");
                        try r.select(s);
                        try r.put(") SELECT * FROM \"xq_alias\"");
                    } else try r.select(s);
                    try r.put(")");
                },
                .func => |f| {
                    if (cols.len > 0) return r.fail(cols[0].pos, "column aliases of a function are not supported", .{});
                    try r.ident(f.name.text);
                    try r.put("(");
                    try r.exprList(f.args);
                    try r.put(")");
                },
                .nested => |inner| {
                    try r.put("(");
                    try r.from(inner);
                    try r.put(")");
                },
            }
            if (item.alias) |al| {
                try r.put(" AS ");
                try r.ident(al.name.text);
            }
            if (item.on) |on| {
                try r.put(" ON ");
                try r.expr(on);
            } else if (item.using.len > 0) {
                try r.put(" USING ");
                try r.nameList(item.using);
            }
        }
    }

    // ============================================================== DDL

    pub fn createTable(r: *Renderer, ct: *const tree.CreateTable) Error![:0]const u8 {
        try r.put(if (ct.temp) "CREATE TEMP TABLE " else "CREATE TABLE ");
        if (ct.if_not_exists) try r.put("IF NOT EXISTS ");
        if (ct.temp) try r.ident(ct.name.name.text) else try r.qname(ct.name);
        if (ct.as_select) |s| {
            try r.put(" AS ");
            try r.select(s);
            return r.text();
        }
        try r.put("(");
        for (ct.columns, 0..) |c, i| {
            if (i > 0) try r.put(", ");
            try r.column(c);
        }
        for (ct.constraints) |tc| {
            try r.put(", ");
            try r.tableConstraint(tc);
        }
        try r.put(")");
        if (ct.strict) try r.put(" STRICT");
        if (ct.without_rowid) try r.put(if (ct.strict) ", WITHOUT ROWID" else " WITHOUT ROWID");
        return r.text();
    }

    /// A column definition (CREATE TABLE, ALTER TABLE ADD COLUMN).
    pub fn column(r: *Renderer, c: tree.ColumnDef) Error!void {
        try r.ident(c.name.text);
        if (c.type) |t| try r.print(" {s}", .{t});
        for (c.constraints) |cc| try r.colConstraint(cc);
    }

    /// A column constraint, after a space.
    pub fn colConstraint(r: *Renderer, cc: tree.ColConstraint) Error!void {
        if (cc.name) |n| {
            try r.put(" CONSTRAINT ");
            try r.ident(n);
        }
        switch (cc.kind) {
            .not_null => try r.put(" NOT NULL"),
            .null => {},
            .check => |e| {
                try r.put(" CHECK(");
                try r.expr(e);
                try r.put(")");
            },
            .default => |e| {
                try r.put(" DEFAULT (");
                const saved = r.in_default;
                r.in_default = true;
                defer r.in_default = saved;
                try r.expr(e);
                try r.put(")");
            },
            .primary_key => |pk| {
                try r.put(" PRIMARY KEY");
                if (pk.desc) try r.put(" DESC");
                if (pk.autoincrement) try r.put(" AUTOINCREMENT");
            },
            .unique => try r.put(" UNIQUE"),
            .references => |ref| try r.references(ref),
            .generated => |g| {
                try r.put(" GENERATED ALWAYS AS (");
                try r.expr(g.e);
                try r.put(if (g.stored) ") STORED" else ") VIRTUAL");
            },
            .collate => |coll| {
                try r.put(" COLLATE ");
                try r.collation(coll);
            },
            .identity => |id| {
                try r.put(" NOT NULL DEFAULT (nextval(");
                try r.string(id.sequence);
                try r.put("))");
            },
        }
    }

    /// A table constraint (CREATE TABLE, PostgreSQL's ALTER TABLE ADD
    /// CONSTRAINT).
    pub fn tableConstraint(r: *Renderer, tc: tree.TableConstraint) Error!void {
        if (tc.name) |n| {
            try r.put("CONSTRAINT ");
            try r.ident(n);
            try r.put(" ");
        }
        switch (tc.kind) {
            .check => |e| {
                try r.put("CHECK(");
                try r.expr(e);
                try r.put(")");
            },
            .unique => |cols| {
                try r.put("UNIQUE");
                try r.nameList(cols);
            },
            .primary_key => |cols| {
                try r.put("PRIMARY KEY");
                try r.nameList(cols);
            },
            .foreign_key => |fk| {
                try r.put("FOREIGN KEY");
                try r.nameList(fk.cols);
                try r.references(fk.ref);
            },
        }
    }

    fn references(r: *Renderer, ref: tree.Ref) Error!void {
        try r.put(" REFERENCES ");
        try r.ident(ref.table.text);
        if (ref.cols.len > 0) try r.nameList(ref.cols);
        const acts = [_]struct { tree.RefAction, []const u8 }{
            .{ ref.on_delete, " ON DELETE " }, .{ ref.on_update, " ON UPDATE " },
        };
        for (acts) |x| if (x[0] != .none) {
            try r.put(x[1]);
            try r.put(switch (x[0]) {
                .restrict => "RESTRICT",
                .cascade => "CASCADE",
                .set_null => "SET NULL",
                .set_default => "SET DEFAULT",
                .none => unreachable,
            });
        };
        if (ref.deferred) {
            try r.put(" DEFERRABLE INITIALLY DEFERRED");
        } else if (ref.deferrable) try r.put(" DEFERRABLE");
    }

    pub fn createIndex(r: *Renderer, ci: *const tree.CreateIndex) Error![:0]const u8 {
        try r.put(if (ci.unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ");
        if (ci.if_not_exists) try r.put("IF NOT EXISTS ");
        try r.qname(ci.name);
        try r.put(" ON ");
        try r.ident(ci.table.text);
        try r.put("(");
        for (ci.items, 0..) |it, i| {
            if (i > 0) try r.put(", ");
            if (it.expr.kind == .column and it.expr.kind.column.len == 1) {
                try r.ident(it.expr.kind.column[0].text);
            } else {
                try r.put("(");
                try r.expr(it.expr);
                try r.put(")");
            }
            if (it.collate) |c| {
                try r.put(" COLLATE ");
                try r.collation(c);
            }
            if (it.desc) try r.put(" DESC");
        }
        try r.put(")");
        if (ci.note) |n| {
            try r.put(" /*");
            try r.put(n);
            try r.put("*/");
        }
        if (ci.where) |w| {
            try r.put(" WHERE ");
            try r.expr(w);
        }
        return r.text();
    }

    pub fn createView(r: *Renderer, v: *const tree.CreateView) Error![:0]const u8 {
        try r.put(if (v.temp) "CREATE TEMP VIEW " else "CREATE VIEW ");
        if (v.if_not_exists) try r.put("IF NOT EXISTS ");
        if (!v.temp) {
            try r.ident(if (v.name.schema) |s| s.text else "main");
            try r.put(".");
        }
        try r.ident(v.name.name.text);
        if (v.cols.len > 0) try r.nameList(v.cols);
        try r.put(" AS ");
        const comment_at = r.out.items.len;
        try r.select(v.select);
        if (v.display) |d| if (std.mem.indexOf(u8, d, "*/") == null) {
            // /*xq_display:<hash of the query's text>:<display>*/ before
            // the query: SQLite keeps the text as it is, a rename that
            // rewrites the query leaves the hash behind (displayOf()).
            const h = std.hash.Fnv1a_64.hash(r.out.items[comment_at..]);
            const comment = try std.fmt.allocPrint(r.a(), "/*{s}{x:0>16}:{s}*/ ", .{ display_tag, h, d });
            try r.out.insertSlice(r.a(), comment_at, comment);
        };
        return r.text();
    }

    pub fn alterTable(r: *Renderer, at: *const tree.AlterTable) Error![:0]const u8 {
        try r.put("ALTER TABLE ");
        try r.ident(if (at.name.schema) |s| s.text else "main");
        try r.put(".");
        try r.ident(at.name.name.text);
        switch (at.action) {
            .rename_to => |n| {
                try r.put(" RENAME TO ");
                try r.ident(n.text);
            },
            .rename_column => |rc| {
                try r.put(" RENAME COLUMN ");
                try r.ident(rc.old.text);
                try r.put(" TO ");
                try r.ident(rc.new.text);
            },
            .add_column => |ac| {
                try r.put(" ADD COLUMN ");
                try r.column(ac.def);
            },
            .drop_column => |dc| {
                try r.put(" DROP COLUMN ");
                try r.ident(dc.name.text);
            },
            .alter_column, .add_constraint, .drop_constraint, .owner_to => return r.fail(at.name.name.pos, "this ALTER TABLE has no SQLite text", .{}),
        }
        return r.text();
    }
};

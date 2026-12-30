//! PostgreSQL's materialized views: CREATE, REFRESH, ALTER and DROP
//! MATERIALIZED VIEW, and what other statements may do with one. What one
//! is in the file (a table of the rows and a view of the query) is
//! catalog/matview.zig's.
//!
//! CREATE MATERIALIZED VIEW ... AS query [WITH DATA] is two statements of
//! the dialect run all or none (alter.steps()): itself WITH NO DATA, and
//! REFRESH. The first resolves the query to know its columns' names and
//! types (dml.probe()), makes the table of those columns, and the view of
//! the query rendered as CREATE VIEW renders one (names resolved by
//! search_path, operators by their types: it means the same in any
//! session and dialect), its `*` written out as the columns they are now
//! (Stars), so that a column added to a table later is not one of the
//! query's.
//!
//! REFRESH MATERIALIZED VIEW is one program, DELETE of all rows and
//! INSERT of the query's, in a statement transaction: an error leaves the
//! rows as they were. The rows are read by whoever does not change them
//! meanwhile, so CONCURRENTLY does the same (after PostgreSQL's checks).
//!
//! One WITH NO DATA fails when a statement that reads it (itself or by
//! views) runs: reads() codes the error at the head of the program, for a
//! statement of this dialect; other dialects read no rows. As in
//! PostgreSQL a query that a constant false WHERE keeps from reading it
//! does not fail, nor EXPLAIN.
//!
//! No statement but REFRESH writes one, in this dialect (guard()): for
//! the others, and sqlite3, it is a table.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const ir = @import("../../ir/ir.zig");
const tree = @import("../../ir/tree.zig");
const lower = @import("../../ir/lower.zig");
const build = @import("../../sql/build.zig");
const main_mod = @import("../../sql/main.zig");
const view_uses = @import("../../sql/view_uses.zig");
const catalog = @import("../../catalog/catalog.zig");
const store = catalog.matview;
const nsp = catalog.schemas;
const dconstraint = @import("../constraint.zig");
const util = @import("../../sql/util.zig");
const aux = @import("../../vdbe/aux.zig");
const types = @import("types.zig");
const parser = @import("parser.zig");
const ddl = @import("ddl.zig");
const ddltype = @import("ddltype.zig");
const viewlateral = @import("viewlateral.zig");
const dml = @import("dml.zig");
const rows = @import("rows.zig");
const alter = @import("alter.zig");
const depend = @import("depend.zig");
const commands = @import("commands.zig");

const Parser = parser.Parser;
const Name = tree.Name;
const Allocator = std.mem.Allocator;
const Ddl = ddl.Ddl;
pub const Error = parser.Error || lower.Error;

const object = "MATERIALIZED VIEW";
const not_supported = "This operation is not supported for materialized views.";

/// CREATE, REFRESH, ALTER and DROP MATERIALIZED VIEW: true if the
/// statement was one.
pub fn statement(ps: *Parser) Error!bool {
    const t = ps.c.peek();
    if (t.isKw("create")) {
        if (ps.c.isKwAt(1, "unlogged") and ps.c.isKwAt(2, "materialized")) return ps.c.failState(null, .of("0A000"), "materialized views cannot be unlogged", .{});
        if (!ps.c.isKwAt(1, "materialized")) return false;
        try create(ps);
    } else if (commands.isWord(ps, t, "refresh")) {
        try refresh(ps);
    } else if (t.isKw("alter") and ps.c.isKwAt(1, "materialized")) {
        try alterView(ps);
    } else if (t.isKw("drop") and ps.c.isKwAt(1, "materialized")) {
        try drop(ps);
    } else return false;
    const p = ps.p.?;
    _ = build.getVdbe(p);
    if (p.n_err > 0) return error.Failed;
    return true;
}

fn end(ps: *Parser) Error!void {
    if (ps.c.peek().kind != .eof) return ps.c.syntaxError();
}

/// (...) of storage options, which say nothing here.
fn skipParens(ps: *Parser) Error!void {
    _ = try ps.c.expect(.lparen);
    while (ps.c.peek().kind != .rparen and ps.c.peek().kind != .eof) ps.c.skip();
    _ = try ps.c.expect(.rparen);
}

/// WITH [NO] DATA: whether WITH DATA (the default).
fn withData(ps: *Parser) Error!bool {
    if (!ps.c.eatKw("with")) return true;
    const no = ps.c.eatKw("no");
    try ps.c.expectKw("data");
    return !no;
}

// ================================================================ CREATE

fn create(ps: *Parser) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    const sql = ps.c.sql;
    ps.c.skip(); // CREATE
    ps.c.skip(); // MATERIALIZED
    try ps.c.expectKw("view");
    const if_not_exists = try ps.c.ifNotExists();
    const start = ps.c.peek().start;
    const q = try ps.qname();
    const cols: []const Name = if (ps.c.peek().kind == .lparen) try ps.parenNameList() else &.{};
    if (ps.c.eatKw("using")) _ = try ps.anyName();
    if (ps.c.eatKw("with")) try skipParens(ps);
    if (ps.c.eatKw("tablespace")) _ = try ps.anyName();
    try ps.c.expectKw("as");
    const query_start = ps.c.peek().start;
    ps.top_with = true;
    const s = try ps.select();
    ps.top_with = false;
    if (ps.select_into) |x| return ps.c.failState(x.pos, .of("42601"), "SELECT ... INTO is not allowed here", .{});
    const query_end = ps.c.prev().end;
    const data = try withData(ps);
    try end(ps);
    ir.stmt.command(p, .{ .verb = .create, .object = object, .as_query = data });

    if (s.with) |w| for (w.ctes) |c| if (c.dml != null) return ps.c.failState(null, .of("0A000"), "materialized views must not use data-modifying statements in WITH", .{});
    for (ps.c.src.toks) |t| if (t.kind == .param and t.start >= query_start) return ps.c.failState(null, .of("0A000"), "materialized views may not be defined using bound parameters", .{});
    try ps.readSchema();
    try readCatalog(p);
    const dest = try ps.createTarget(q, false);
    if (std.mem.eql(u8, dest.db, "temp")) return ps.unsupported(q.name.pos, "a materialized view in pg_temp");
    if (try usesTemp(ps, s)) return ps.c.failState(null, .of("0A000"), "materialized views must not use temporary tables or views", .{});

    var stars: Stars = .{ .ps = ps };
    try viewlateral.walk(&stars, s);
    const probed = try dml.probe(ps, s);
    if (cols.len > probed.len) return ps.c.failState(null, .of("42601"), "too many column names were specified", .{});
    const names = try a.alloc([]const u8, probed.len);
    var body: *const tree.Body = s.body;
    while (body.* == .compound or body.* == .nested) body = if (body.* == .compound) body.compound.left else body.nested.body;
    for (names, probed, 0..) |*n, c, i| {
        n.* = if (i < cols.len) cols[i].text else if (body.* == .values) try std.fmt.allocPrint(a, "column{d}", .{i + 1}) else c.name;
        for (names[0..i]) |x| if (std.mem.eql(u8, x, n.*)) return ps.c.failState(null, .of("42701"), "column \"{s}\" specified more than once", .{x});
    }
    const db = p.db;
    if (ddl.relationExists(db, dest.name, dest.db) or ddl.sequenceExists(db, dest.name)) {
        if (!if_not_exists) return ps.c.failState(null, .of("42P07"), "relation \"{s}\" already exists", .{q.name.text});
        // (Nothing is made: its tag has no count.)
        p.xq_command = .{ .verb = .create, .object = object };
        return ddl.notice(p, "42P07", "relation \"{s}\" already exists, skipping", .{q.name.text});
    }

    var d: Ddl = .init(p, sql);
    // Its tag counts the rows (SELECT n).
    if (data) if (build.getVdbe(p)) |vm| aux.countChanges(vm);
    if (data) return alter.steps(&d, &.{
        try std.fmt.allocPrintSentinel(a, "CREATE MATERIALIZED VIEW {s} WITH NO DATA", .{sql[start..query_end]}, 0),
        try std.fmt.allocPrintSentinel(a, "REFRESH MATERIALIZED VIEW {s}", .{try depend.qualified(&d, dest.db, dest.name)}, 0),
    });

    // The view of the query, and the table.
    var v: tree.CreateView = .{
        .name = .{ .schema = .{ .text = dest.db }, .name = .{ .text = try store.companionName(db, a, dest.db, dest.name), .pos = q.name.pos } },
        .select = s,
    };
    try ddltype.statement(ps, .{ .create_view = &v });
    var r = d.l.renderer();
    try d.l.lowerText(try r.createView(&v));
    const defs = try a.alloc(tree.ColumnDef, probed.len);
    for (defs, names, probed) |*def, n, c| def.* = try columnDef(ps, q.name.text, .{ .text = n, .pos = q.name.pos }, c.spelling, false);
    try d.l.createTable(&.{
        .name = .{ .schema = .{ .text = dest.db }, .name = .{ .text = dest.name, .pos = q.name.pos } },
        .columns = defs,
        .strict = true,
    });
    catalog.codeSetAll(p, dest.db, dest.name, &.{
        .{ .col = "", .key = store.key, .value = v.name.name.text },
        .{ .col = "", .key = store.unpopulated_key, .value = "1" },
    });
    // The scale of a computed numeric's values, which PostgreSQL keeps
    // with each.
    for (defs, probed) |def, c| if (c.type.logical == .numeric and c.type.precision == null) if (c.type.scale) |n| {
        catalog.codeSet(p, dest.db, dest.name, def.name.text, catalog.Key.scale, try std.fmt.allocPrint(a, "{d}", .{n}));
    };
}

fn readCatalog(p: *int.Parse) Error!void {
    catalog.readAll(p.db) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {},
    };
}

/// Column `name` of the type spelled `spelling` (of a query's result). It
/// is stored as a column of a table is; without `checks`, without the
/// type's CHECK, which a value of the type passes (but for an enum's:
/// ALTER TYPE writes it again). One of no type known is text to PostgreSQL's clients, the
/// value as the query gives it.
pub fn columnDef(ps: *Parser, table: []const u8, name: Name, spelling: []const u8, checks: bool) Error!tree.ColumnDef {
    if (spelling.len > 0) known: {
        const z = try ps.arena.dupeSentinel(u8, spelling, 0);
        var sub = Parser.init(ps.arena, z, 0, null, .{}) catch break :known;
        var ty = sub.typeName() catch break :known;
        try ps.userType(&ty);
        if (types.info(ty)) |_| {} else |_| break :known;
        var def = try ps.resolveColumn(table, name, ty, null, &.{});
        if (ty.labels == null and !checks) def.constraints = &.{};
        return def;
    }
    return .{ .name = name, .type = "ANY", .decl_type = "text" };
}

/// Whether query `s` reads a table or view of pg_temp.
fn usesTemp(ps: *Parser, s: *tree.Select) parser.Error!bool {
    var w: TempUse = .{ .ps = ps };
    try viewlateral.walk(&w, s);
    return w.found;
}

const TempUse = struct {
    ps: *Parser,
    found: bool = false,

    pub fn query(_: *TempUse, _: *tree.Select) parser.Error!void {}
    pub fn leave(_: *TempUse, _: *tree.Core) parser.Error!void {}
    pub fn enter(w: *TempUse, c: *tree.Core) parser.Error!void {
        for (c.from) |*it| w.item(it);
    }

    fn item(w: *TempUse, it: *const tree.FromItem) void {
        switch (it.source) {
            .table => |q| {
                if (isCte(w.ps, q)) return;
                const db = w.ps.p.?.db;
                const t = findTable(db, q) orelse return;
                if (t.schema == db.dbs.items[1].schema) w.found = true;
            },
            .nested => |inner| for (inner) |*x| w.item(x),
            else => {},
        }
    }
};

fn findTable(db: *int.Sqlite3, q: tree.QName) ?*int.Table {
    return build.findTable(db, q.name.text, if (q.schema) |s| s.text else null);
}

/// Whether `q` names a query of WITH (as the parser looks names up).
fn isCte(ps: *const Parser, q: tree.QName) bool {
    if (q.schema != null) return false;
    for (ps.cte_names.items) |n| if (std.mem.eql(u8, n, q.name.text)) return true;
    return false;
}

/// The `*` and `t.*` of a query and of the queries in it written out
/// (viewlateral.walk()'s visitor): a table's as its columns, each under
/// its name whatever it is renamed to later; that of a subquery or a
/// query of WITH, whose own are written out before, stays as `x.*`, as
/// does a function's. One that is not known (a join USING the columns of a
/// function) is left.
const Stars = struct {
    ps: *Parser,
    ctes: std.StringHashMapUnmanaged(*const tree.Cte) = .empty,

    /// A column `*` stands for: its item's name (null: said without one)
    /// and its own; or all of an item whose columns are not known.
    const Col = struct { item: ?[]const u8, name: []const u8, all: bool = false };
    const Known = parser.Error || error{Unknown};

    pub fn query(x: *Stars, s: *tree.Select) parser.Error!void {
        if (s.with) |w| for (w.ctes) |*c| try x.ctes.put(x.ps.arena, c.name.text, c);
    }

    pub fn enter(_: *Stars, _: *tree.Core) parser.Error!void {}

    pub fn leave(x: *Stars, c: *tree.Core) parser.Error!void {
        const has = for (c.cols) |rc| {
            if (rc != .expr) break true;
        } else false;
        if (!has) return;
        const a = x.ps.arena;
        const every = x.columns(c.from) catch |err| switch (err) {
            error.Unknown => return,
            else => |e| return e,
        };
        const one = c.from.len == 1 and c.from[0].source != .nested;
        var out: std.ArrayList(tree.ResultCol) = .empty;
        for (c.cols) |rc| switch (rc) {
            .expr => try out.append(a, rc),
            .star => |pos| for (every) |col| try out.append(a, try x.result(col, pos, one)),
            .table_star => |ts| {
                const n = ts.names[ts.names.len - 1].text;
                var found = false;
                for (c.from) |*it| {
                    const cols = x.named(it, n) catch |err| switch (err) {
                        error.Unknown => break,
                        else => |e| return e,
                    } orelse continue;
                    for (cols) |col| try out.append(a, try x.result(col, ts.star_pos, one));
                    found = true;
                    break;
                }
                if (!found) try out.append(a, rc);
            },
        };
        c.cols = out.items;
    }

    fn result(x: *Stars, c: Col, pos: u32, one: bool) parser.Error!tree.ResultCol {
        const a = x.ps.arena;
        const item: Name = .{ .text = c.item orelse "", .pos = pos };
        if (c.all) return .{ .table_star = .{ .names = try a.dupe(Name, &.{item}), .star_pos = pos } };
        const name: Name = .{ .text = c.name, .pos = pos };
        const names = if (c.item == null or one) try a.dupe(Name, &.{name}) else try a.dupe(Name, &.{ item, name });
        return .{ .expr = .{ .e = try tree.expr(a, pos, pos, .{ .column = names }), .alias = name } };
    }

    /// The columns of the item called `name` in `it`, null if it is
    /// another.
    fn named(x: *Stars, it: *const tree.FromItem, name: []const u8) Known!?[]const Col {
        if (it.source == .nested) {
            for (it.source.nested) |*y| if (try x.named(y, name)) |cols| return cols;
            return null;
        }
        const n = itemName(it) orelse return null;
        return if (std.ascii.eqlIgnoreCase(n, name)) try x.itemColumns(it) else null;
    }

    fn itemName(it: *const tree.FromItem) ?[]const u8 {
        if (it.alias) |al| return al.name.text;
        return switch (it.source) {
            .table => |q| q.name.text,
            .func => |f| f.name.text,
            else => null,
        };
    }

    /// The columns of the join `items`: those of a USING or NATURAL one
    /// once, where the first is.
    fn columns(x: *Stars, items: []const tree.FromItem) Known![]const Col {
        const a = x.ps.arena;
        var out: std.ArrayList(Col) = .empty;
        for (items) |*it| {
            const cols = if (it.source == .nested) try x.columns(it.source.nested) else try x.itemColumns(it);
            if (!it.natural and it.using.len == 0) {
                try out.appendSlice(a, cols);
                continue;
            }
            for (out.items) |c| if (c.all) return error.Unknown;
            for (cols) |c| {
                if (c.all) return error.Unknown;
                const left = for (out.items) |*o| {
                    if (std.ascii.eqlIgnoreCase(o.name, c.name)) break o;
                } else null;
                const joined = if (it.natural) left != null else for (it.using) |u| {
                    if (std.ascii.eqlIgnoreCase(u.text, c.name)) break true;
                } else false;
                if (joined) (left orelse return error.Unknown).item = null else try out.append(a, c);
            }
        }
        return out.items;
    }

    fn itemColumns(x: *Stars, it: *const tree.FromItem) Known![]const Col {
        const a = x.ps.arena;
        const name = itemName(it);
        var out: std.ArrayList(Col) = .empty;
        switch (it.source) {
            .table => |q| {
                if (it.alias) |al| if (al.cols.len > 0) return all(a, name);
                if (isCte(x.ps, q)) {
                    const c = x.ctes.get(q.name.text) orelse return all(a, name);
                    const names = if (c.cols.len > 0) null else bodyNames(a, c.select.body) catch |err| switch (err) {
                        error.Unknown => return all(a, name),
                        else => |e| return e,
                    };
                    if (names) |ns| for (ns) |n| try out.append(a, .{ .item = name, .name = n });
                    if (names == null) for (c.cols) |n| try out.append(a, .{ .item = name, .name = n.text });
                    return out.items;
                }
                const t = findTable(x.ps.p.?.db, q) orelse return error.Unknown;
                if (t.isView()) build.viewGetColumnNames(x.ps.p.?, t) catch return error.Unknown;
                for (t.cols) |*c| if (!c.col_flags.HIDDEN) try out.append(a, .{ .item = name, .name = c.name() });
                return out.items;
            },
            .subquery => |s| {
                if (it.alias) |al| if (al.cols.len > 0) return all(a, name);
                const names = bodyNames(a, s.body) catch |err| switch (err) {
                    error.Unknown => return all(a, name),
                    else => |e| return e,
                };
                for (names) |n| try out.append(a, .{ .item = name, .name = n });
                return out.items;
            },
            .func => return all(a, name),
            .nested => |inner| return x.columns(inner),
        }
    }

    fn all(a: Allocator, name: ?[]const u8) Known![]const Col {
        return a.dupe(Col, &.{.{ .item = name orelse return error.Unknown, .name = "", .all = true }});
    }

    fn bodyNames(a: Allocator, b: *const tree.Body) Known![]const []const u8 {
        switch (b.*) {
            .core => |c| {
                var out: std.ArrayList([]const u8) = .empty;
                for (c.cols) |rc| {
                    if (rc != .expr) return error.Unknown;
                    const x = rc.expr;
                    const n = if (x.alias) |al| al.text else x.name orelse switch (x.e.kind) {
                        .column => |ns| ns[ns.len - 1].text,
                        else => return error.Unknown,
                    };
                    for (out.items) |y| if (std.ascii.eqlIgnoreCase(y, n)) return error.Unknown;
                    try out.append(a, n);
                }
                return out.items;
            },
            .values => return error.Unknown,
            .compound => |c| return bodyNames(a, c.left),
            .nested => |s| return bodyNames(a, s.body),
        }
    }
};

// =============================================================== REFRESH

fn refresh(ps: *Parser) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    ir.stmt.command(p, .{ .verb = .refresh, .object = object });
    ps.c.skip(); // REFRESH
    try ps.c.expectKw("materialized");
    try ps.c.expectKw("view");
    const concurrently = ps.c.eatKw("concurrently");
    const q = try ps.qname();
    const data = try withData(ps);
    try end(ps);
    if (concurrently and !data) return ps.c.failState(null, .of("42601"), "CONCURRENTLY and WITH NO DATA options cannot be used together", .{});
    try ps.readSchema();
    const t = try find(ps, q) orelse return ps.c.failState(null, .of("42P01"), "relation \"{s}\" does not exist", .{try written(a, q)});
    const query = store.companion(p.db, t) orelse return ps.c.failState(null, .of("0A000"), "\"{s}\" is not a materialized view", .{q.name.text});
    try readCatalog(p);
    const schema = catalog.schemaName(p.db, t);
    const populated = store.populated(p.db, t);
    if (concurrently) {
        if (!populated) return ps.c.failState(null, .of("0A000"), "CONCURRENTLY cannot be used when the materialized view is not populated", .{});
        const keyed = blk: {
            var ix = t.index;
            while (ix) |x| : (ix = x.next) {
                if (x.isUnique() and x.part_idx_where == null and x.col_expr == null) break :blk true;
            }
            break :blk false;
        };
        const in = if (nsp.split(t.name)) |s| (if (nsp.find(try ps.registered(), s.schema)) |r| r.name else "public") else "public";
        if (!keyed) return ps.failFields(null, .of("55000"), .{
            .message = try std.fmt.allocPrint(a, "cannot refresh materialized view \"{s}.{s}\" concurrently", .{ in, q.name.text }),
            .hint = "Create a unique index with no WHERE clause on one or more columns of the materialized view.",
        });
    }
    if (data) if (try unpopulatedOf(p, query)) |u| {
        const f = notPopulated(a, p.db, u) catch |e| return e;
        return ps.failFields(null, .of("55000"), f);
    };

    const i_db = catalog.schemaIndex(p, schema) orelse return error.Failed;
    build.beginWriteOperation(p, true, i_db);
    main_mod.mayAbort(p);
    p.xq_rebuild = !concurrently;
    const target: tree.QName = .{ .schema = .{ .text = schema }, .name = .{ .text = t.name } };
    var l: lower.Lowerer = .init(p, ps.c.sql);
    var del: tree.Delete = .{ .table = target };
    try l.statement(.{ .delete = &del });
    if (data) {
        const from = try a.alloc(tree.FromItem, 1);
        from[0] = .{ .source = .{ .table = .{ .schema = target.schema, .name = .{ .text = query.name } } } };
        const core = try tree.new(a, tree.Core, .{ .cols = try a.dupe(tree.ResultCol, &.{.{ .star = 0 }}), .from = from });
        const s = try tree.new(a, tree.Select, .{ .body = try tree.new(a, tree.Body, .{ .core = core }) });
        var ins: tree.Insert = .{ .table = target, .source = s };
        try l.statement(.{ .insert = &ins });
    }
    if (p.n_err > 0) return error.Failed;
    // Other connections (and the statements of this one) read again
    // whether there are rows.
    if (populated != data) {
        catalog.codeSet(p, schema, t.name, "", store.unpopulated_key, if (data) null else "1");
        build.changeCookie(p, i_db);
    }
}

/// The table or view `q` names, null for none. A schema that does not
/// exist is an error.
fn find(ps: *Parser, q: parser.QName) Error!?*int.Table {
    const db = ps.p.?.db;
    try ps.readSchema();
    if (q.schema) |s| {
        const t = ps.qualified(s, q.name) catch |err| {
            if (err != error.OutOfMemory) ps.c.diag.pos = null;
            return err;
        };
        return build.findTable(db, t.name, t.db);
    }
    return switch (try ps.unqualified(q.name, .relation)) {
        .keep => build.findTable(db, q.name.text, null),
        .target => |t| build.findTable(db, t.name, t.db),
        .missing => null,
    };
}

/// `q` as PostgreSQL's errors of a relation that does not exist name it.
fn written(a: Allocator, q: parser.QName) Error![]const u8 {
    return if (q.schema) |s| std.fmt.allocPrint(a, "{s}.{s}", .{ s.text, q.name.text }) else q.name.text;
}

// ================================================================= ALTER

fn alterView(ps: *Parser) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    ir.stmt.command(p, .{ .verb = .alter, .object = object });
    ps.c.skip(); // ALTER
    ps.c.skip(); // MATERIALIZED
    try ps.c.expectKw("view");
    const if_exists = try ps.c.ifExists();
    const q = try ps.qname();
    var x: tree.AlterTable = .{ .name = undefined, .action = undefined };
    const at = ps.c.peek();
    if (ps.c.eatKw("rename")) {
        if (ps.c.eatKw("to")) {
            x.action = .{ .rename_to = try ps.colId() };
        } else {
            _ = ps.c.eatKw("column");
            const old = try ps.colId();
            try ps.c.expectKw("to");
            x.action = .{ .rename_column = .{ .old = old, .new = try ps.colId() } };
        }
    } else if (ps.c.eatKws(&.{ "owner", "to" })) {
        _ = try ps.anyName();
        x.action = .owner_to;
    } else {
        const t = try find(ps, q);
        if (t != null and store.is(p.db, t.?) and ps.c.isAnyKw(&.{ "add", "drop", "alter" })) {
            // (Of the actions of ALTER TABLE, those PostgreSQL's grammar
            // takes here and then refuses.)
            const what: []const u8 = if (at.isKw("add")) "ADD COLUMN" else if (at.isKw("drop")) "DROP COLUMN" else "ALTER COLUMN";
            return ps.failFields(null, .of("42809"), .{ .message = try std.fmt.allocPrint(a, "ALTER action {s} cannot be performed on relation \"{s}\"", .{ what, q.name.text }), .detail = not_supported });
        }
        return ps.c.failState(at.start, .of("0A000"), "this ALTER MATERIALIZED VIEW is not supported (RENAME TO, RENAME COLUMN, OWNER TO)", .{});
    }
    try end(ps);
    if (try sweep(ps)) return;
    const t = try find(ps, q) orelse {
        if (if_exists) return ddl.notice(p, "00000", "relation \"{s}\" does not exist, skipping", .{q.name.text});
        return ps.c.failState(null, .of("42P01"), "relation \"{s}\" does not exist", .{try written(a, q)});
    };
    if (!store.is(p.db, t)) return ps.c.failState(null, .of("42809"), "\"{s}\" is not a materialized view", .{q.name.text});
    x.name = .{ .schema = .{ .text = catalog.schemaName(p.db, t), .pos = q.name.pos }, .name = .{ .text = t.name, .pos = q.name.pos } };
    const taken: ?[]const u8 = switch (x.action) {
        .rename_column => |r| blk: {
            if (build.columnIndex(t, r.old.text) < 0) return ps.c.failState(null, .of("42703"), "column \"{s}\" does not exist", .{r.old.text});
            if (build.columnIndex(t, r.new.text) < 0) break :blk null;
            return ps.c.failState(null, .of("42701"), "column \"{s}\" of relation \"{s}\" already exists", .{ r.new.text, q.name.text });
        },
        .rename_to => |n| n.text,
        else => null,
    };
    // It stays in its schema.
    if (x.action == .rename_to) if (nsp.split(t.name)) |s| if (nsp.find(try ps.registered(), s.schema) != null) {
        x.action.rename_to.text = try nsp.mangle(a, s.schema, x.action.rename_to.text);
    };
    if (taken) |n| {
        const new = x.action.rename_to.text;
        if (ddl.relationExists(p.db, new, x.name.schema.?.text) or ddl.sequenceExists(p.db, new)) return ps.c.failState(null, .of("42P07"), "relation \"{s}\" already exists", .{n});
    }
    var d: Ddl = .init(p, ps.c.sql);
    return d.statement(.{ .alter_table = &x });
}

/// Before ALTER: drop the queries of materialized views that a program
/// which knows none of them dropped (or renamed) as tables. SQLite reads
/// every view of the file to rename a table or a column, or to drop a
/// column, and one of those would fail it. True if there were any: the
/// statement is then run after that, as a step.
pub fn sweep(ps: *Parser) Error!bool {
    const p = ps.p.?;
    const a = ps.arena;
    var d: Ddl = .init(p, ps.c.sql);
    var out: std.ArrayList([:0]const u8) = .empty;
    for (p.db.dbs.items) |db| {
        const s = db.schema;
        var it = s.tbl_hash.valueIterator();
        while (it.next()) |t| {
            if (!t.*.isView() or !store.isCompanionName(t.*.name) or store.owner(p.db, t.*) != null) continue;
            try out.append(a, try std.fmt.allocPrintSentinel(a, "DROP VIEW {s}", .{try depend.ref(&d, t.*)}, 0));
        }
    }
    if (out.items.len == 0) return false;
    const toks = ps.c.src.toks;
    try out.append(a, try a.dupeSentinel(u8, ps.c.sql[toks[0].start..ps.c.prev().end], 0));
    try alter.steps(&d, out.items);
    return true;
}

/// ALTER TABLE of `tab` (it may rename one and its columns): refuse the
/// actions PostgreSQL does.
pub fn refuseAlter(d: *Ddl, a: *const tree.AlterTable, tab: *int.Table) lower.Error!void {
    const p = d.l.p;
    if (!store.is(p.db, tab)) return;
    const what: []const u8 = switch (a.action) {
        .rename_to, .rename_column => return,
        .owner_to => if (a.steps.len == 0) return else "...",
        .add_column => "ADD COLUMN",
        .drop_column => "DROP COLUMN",
        .add_constraint => "ADD CONSTRAINT",
        .drop_constraint => "DROP CONSTRAINT",
        .alter_column => |c| switch (c.op) {
            .set_default => "ALTER COLUMN ... SET DEFAULT",
            // (As PostgreSQL calls it.)
            .drop_default => "ALTER COLUMN ... SET DEFAULT",
            .set_not_null => "ALTER COLUMN ... SET NOT NULL",
            .drop_not_null => "ALTER COLUMN ... DROP NOT NULL",
            .set_type => "ALTER COLUMN ... SET DATA TYPE",
            .add_identity => "ALTER COLUMN ... ADD IDENTITY",
        },
    };
    return d.l.failFields(alter.nowhere, .of("42809"), .{
        .message = try std.fmt.allocPrint(p.arena, "ALTER action {s} cannot be performed on relation \"{s}\"", .{ what, ddl.shown(p.db, tab.name) }),
        .detail = not_supported,
    });
}

/// A foreign key's REFERENCES `name` (SQLite's name, in main): refuse a
/// view.
pub fn refuseReference(d: *Ddl, name: []const u8) lower.Error!void {
    const p = d.l.p;
    const t = build.findTable(p.db, name, null) orelse return;
    if (!store.is(p.db, t)) return;
    return d.l.failState(alter.nowhere, .of("42809"), "referenced relation \"{s}\" is not a table", .{ddl.shown(p.db, name)});
}

/// refuseReference() of the foreign keys of CREATE TABLE.
pub fn refuseReferences(d: *Ddl, ct: *const tree.CreateTable) lower.Error!void {
    for (ct.columns) |c| for (c.constraints) |cc| if (cc.kind == .references) try refuseReference(d, cc.kind.references.table.text);
    for (ct.constraints) |tc| if (tc.kind == .foreign_key) try refuseReference(d, tc.kind.foreign_key.ref.table.text);
}

// ================================================================== DROP

fn drop(ps: *Parser) Error!void {
    const p = ps.p.?;
    const a = ps.arena;
    ir.stmt.command(p, .{ .verb = .drop, .object = object });
    ps.c.skip(); // DROP
    ps.c.skip(); // MATERIALIZED
    try ps.c.expectKw("view");
    const if_exists = try ps.c.ifExists();
    var list: std.ArrayList(parser.QName) = .empty;
    while (true) {
        try list.append(a, try ps.qname());
        if (!ps.c.eat(.comma)) break;
    }
    const cascade = ps.c.eatKw("cascade");
    if (!cascade) _ = ps.c.eatKw("restrict");
    try end(ps);
    try ps.readSchema();
    var roots: std.ArrayList(depend.Object) = .empty;
    for (list.items) |q| {
        if (if_exists) if (q.schema) |s| if (!try schemaExists(ps, s.text)) {
            ddl.notice(p, "00000", "schema \"{s}\" does not exist, skipping", .{s.text});
            continue;
        };
        const t = try find(ps, q) orelse {
            if (ddl.kindOf(p, q.name.text, null)) |k| if (k == .index or k == .sequence) return ps.failFields(null, .of("42809"), .{
                .message = try std.fmt.allocPrint(a, "\"{s}\" is not a materialized view", .{q.name.text}),
                .hint = if (k == .index) "Use DROP INDEX to remove an index." else "Use DROP SEQUENCE to remove a sequence.",
            });
            if (!if_exists) return ps.c.failState(null, .of("42P01"), "materialized view \"{s}\" does not exist", .{q.name.text});
            ddl.notice(p, "00000", "materialized view \"{s}\" does not exist, skipping", .{q.name.text});
            continue;
        };
        if (!store.is(p.db, t)) return ps.failFields(null, .of("42809"), .{
            .message = try std.fmt.allocPrint(a, "\"{s}\" is not a materialized view", .{q.name.text}),
            .hint = if (t.isView()) "Use DROP VIEW to remove a view." else "Use DROP TABLE to remove a table.",
        });
        for (roots.items) |r| {
            if (r.matview == t) break;
        } else try roots.append(a, .{ .matview = t });
    }
    if (roots.items.len == 0) return;
    const first = roots.items[0].matview;
    const i_db = catalog.schemaIndex(p, catalog.schemaName(p.db, first)) orelse return error.Failed;
    // (SQLite drops one table a statement of such a database: ddl.zig.)
    if (roots.items.len > 1) if (p.db.dbs.items[i_db].bt) |bt| if (bt.isAutoVacuum()) {
        return ps.c.failState(null, .of("0A000"), "dropping several tables of an auto-vacuum database in one statement is not supported", .{});
    };
    var d: Ddl = .init(p, ps.c.sql);
    const found = try depend.find(&d, i_db, roots.items, cascade);
    if (found.len > 0) {
        var out: std.ArrayList([:0]const u8) = .empty;
        try depend.drops(&d, &out, found);
        var last: std.ArrayList(u8) = .empty;
        for (roots.items, 0..) |r, i| try last.print(a, "{s} {s}", .{ if (i > 0) "," else "DROP MATERIALIZED VIEW", try depend.ref(&d, r.matview) });
        try out.append(a, try a.dupeSentinel(u8, last.items, 0));
        return alter.steps(&d, out.items);
    }
    for (roots.items) |r| try d.l.drop(&.{
        .kind = .table,
        .name = .{ .schema = .{ .text = catalog.schemaName(p.db, r.matview) }, .name = .{ .text = r.matview.name } },
    });
}

fn schemaExists(ps: *Parser, name: []const u8) Error!bool {
    if (std.mem.eql(u8, name, "public") or std.mem.eql(u8, name, "pg_temp")) return true;
    return build.findDbName(ps.p.?.db, name) != null or nsp.find(try ps.registered(), name) != null;
}

/// DROP of another kind of object (`kind`) that names one.
pub fn refuseDrop(d: *Ddl, kind: tree.ObjectKind, q: tree.QName) lower.Error!void {
    const p = d.l.p;
    const t = findTable(p.db, q) orelse return;
    if (!store.is(p.db, t)) return;
    return d.l.failFields(alter.nowhere, .of("42809"), .{
        .message = try std.fmt.allocPrint(p.arena, "\"{s}\" is not {s} {s}", .{ ddl.shown(p.db, t.name), if (kind == .index) "an" else "a", @tagName(kind) }),
        .hint = "Use DROP MATERIALIZED VIEW to remove a materialized view.",
    });
}

// ========================================================== other writers

/// `stmt`, lowered: fail if it writes a materialized view, or locks its
/// rows (PostgreSQL finds what is wrong with the statement's names
/// first).
pub fn guard(ps: *Parser, stmt: tree.Stmt) Error!void {
    const db = ps.p.?.db;
    const q: tree.QName = switch (stmt) {
        .insert => |x| x.table,
        .update => |x| x.table,
        .delete => |x| x.table,
        .explain => |x| return guard(ps, x.*),
        .select => |s| {
            if (ps.locks == .none or s.body.* != .core) return;
            for (s.body.core.from) |it| if (it.source == .table and !isCte(ps, it.source.table)) {
                const t = findTable(db, it.source.table) orelse continue;
                if (store.is(db, t)) return ps.c.failState(null, .of("42809"), "cannot lock rows in materialized view \"{s}\"", .{ddl.shown(db, t.name)});
            };
            return;
        },
        else => return,
    };
    const t = findTable(db, q) orelse return;
    if (!store.is(db, t)) return;
    return ps.c.failState(null, .of("42809"), "cannot change materialized view \"{s}\"", .{ddl.shown(db, t.name)});
}

/// guard() of MERGE INTO `q`.
pub fn guardMerge(ps: *Parser, q: tree.QName) Error!void {
    const db = ps.p.?.db;
    try ps.readSchema();
    const t = findTable(db, q) orelse return;
    if (!store.is(db, t)) return;
    return refused(ps, .of("0A000"), "cannot execute MERGE on relation \"{s}\"", t);
}

/// LOCK TABLE of `t`.
pub fn guardLock(ps: *Parser, t: *int.Table) Error!void {
    if (store.is(ps.p.?.db, t)) return refused(ps, .of("42809"), "cannot lock relation \"{s}\"", t);
}

fn refused(ps: *Parser, state: int.ErrorState, comptime fmt: []const u8, t: *int.Table) Error {
    return ps.failFields(null, state, .{ .message = try std.fmt.allocPrint(ps.arena, fmt, .{ddl.shown(ps.p.?.db, t.name)}), .detail = not_supported });
}

/// COPY of `t`: FROM never, TO once it is populated.
pub fn guardCopy(ps: *Parser, t: *int.Table, from: bool) Error!void {
    const db = ps.p.?.db;
    if (!store.is(db, t)) return;
    const name = ddl.shown(db, t.name);
    if (from) return ps.c.failState(null, .of("42809"), "cannot copy to materialized view \"{s}\"", .{name});
    if (!store.populated(db, t)) return ps.failFields(null, .of("0A000"), .{
        .message = try std.fmt.allocPrint(ps.arena, "cannot copy from unpopulated materialized view \"{s}\"", .{name}),
        .hint = refresh_hint,
    });
}

// =============================================================== readers

const refresh_hint = "Use the REFRESH MATERIALIZED VIEW command.";

fn notPopulated(a: Allocator, db: *int.Sqlite3, t: *int.Table) error{OutOfMemory}!util.ErrorFields {
    return .{ .message = try std.fmt.allocPrint(a, "materialized view \"{s}\" has not been populated", .{ddl.shown(db, t.name)}), .hint = refresh_hint };
}

/// A materialized view without its rows that view `v` reads, itself or by
/// the views it reads.
fn unpopulatedOf(p: *int.Parse, v: *int.Table) Error!?*int.Table {
    if (!catalog.anyUnpopulated(p.db)) return null;
    var seen: std.AutoHashMapUnmanaged(*int.Table, void) = .empty;
    return unpopulatedIn(p, v, &seen);
}

fn unpopulatedIn(p: *int.Parse, t: *int.Table, seen: *std.AutoHashMapUnmanaged(*int.Table, void)) Error!?*int.Table {
    if (!t.isView()) return if (store.is(p.db, t) and !store.populated(p.db, t)) t else null;
    if ((try seen.getOrPut(p.arena, t)).found_existing) return null;
    for ((try view_uses.of(p.db, p.arena, t)).uses) |u| if (u.col == null) if (try unpopulatedIn(p, u.tab, seen)) |x| return x;
    return null;
}

/// Before `stmt` is lowered: code the error of a materialized view
/// without its rows that it reads, first in the program.
pub fn reads(ps: *Parser, stmt: tree.Stmt) Error!void {
    const p = ps.p.?;
    if (!catalog.anyUnpopulated(p.db)) return;
    var r: Reads = .{ .ps = ps };
    switch (stmt) {
        .select => |s| try r.select(s),
        .insert => |x| {
            try r.with(x.with);
            if (x.source) |s| try r.select(s);
        },
        .update => |x| {
            try r.with(x.with);
            try r.from(x.from);
            for (x.sets) |s| try r.expr(s.value);
            if (x.where) |e| try r.expr(e);
        },
        .delete => |x| {
            try r.with(x.with);
            try r.from(x.using);
            if (x.where) |e| try r.expr(e);
        },
        .create_table => |x| if (x.as_select) |s| {
            try r.select(s);
            if (r.found) |t| return ps.failFields(null, .of("55000"), try notPopulated(p.arena, p.db, t));
            return;
        },
        else => return,
    }
    const t = r.found orelse return;
    const msg, const state = try util.joinFields(p.arena, .of("55000"), try notPopulated(p.arena, p.db, t));
    build.haltDialectConstraint(p, .Halt, int.RC.ERROR, .Abort, try dconstraint.encodeError(p.arena, state, .{}, msg), .none);
}

/// The first materialized view without its rows that a query reads.
const Reads = struct {
    ps: *Parser,
    seen: std.AutoHashMapUnmanaged(*int.Table, void) = .empty,
    found: ?*int.Table = null,

    fn with(r: *Reads, w: ?*const tree.With) Error!void {
        if (w) |x| for (x.ctes) |c| if (c.dml == null) try r.select(c.select);
    }

    fn select(r: *Reads, s: *const tree.Select) Error!void {
        try r.with(s.with);
        try r.body(s.body);
        for (s.order_by) |o| try r.expr(o.expr);
        if (s.limit) |e| try r.expr(e);
        if (s.offset) |e| try r.expr(e);
    }

    fn body(r: *Reads, b: *const tree.Body) Error!void {
        switch (b.*) {
            .core => |c| {
                // PostgreSQL plans no scan of it.
                if (c.where) |w| if (isFalse(w)) return;
                try r.from(c.from);
                for (c.cols) |rc| if (rc == .expr) try r.expr(rc.expr.e);
                if (c.where) |w| try r.expr(w);
                for (c.group_by) |e| try r.expr(e);
                if (c.having) |e| try r.expr(e);
            },
            .values => |list| for (list) |row| for (row) |e| try r.expr(e),
            .compound => |c| {
                try r.body(c.left);
                try r.body(c.right);
            },
            .nested => |s| try r.select(s),
        }
    }

    fn from(r: *Reads, items: []const tree.FromItem) Error!void {
        const p = r.ps.p.?;
        for (items) |*it| {
            switch (it.source) {
                .table => |q| if (!isCte(r.ps, q)) if (findTable(p.db, q)) |t| {
                    if (try unpopulatedIn(p, t, &r.seen)) |x| if (r.found == null) {
                        r.found = x;
                    };
                },
                .subquery => |s| try r.select(s),
                .func => |f| for (f.args) |e| try r.expr(e),
                .nested => |inner| try r.from(inner),
            }
            if (it.on) |e| try r.expr(e);
        }
    }

    fn expr(r: *Reads, e: *const tree.Expr) Error!void {
        switch (e.kind) {
            .subquery, .exists => |s| return r.select(s),
            .in_select => |x| try r.select(x.sel),
            else => {},
        }
        var it = tree.Children.of(e);
        while (it.next()) |x| try r.expr(x);
    }

    fn isFalse(e: *const tree.Expr) bool {
        return switch (e.kind) {
            .boolean => |b| !b,
            .binary => |b| b.op == .@"and" and (isFalse(b.l) or isFalse(b.r)),
            .compare => |c| c.op == .eq and c.l.kind == .integer and c.r.kind == .integer and !std.mem.eql(u8, c.l.kind.integer, c.r.kind.integer),
            else => false,
        };
    }
};

// ================================================================= tests

const Conn = @import("../../sql/sql_test.zig").Conn;

fn openTest(c: *Conn) !void {
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.postgres});
    try c.open();
    main_mod.setDialect(c.db, .postgres);
}

test "pg: a materialized view is a table and the view of its query" {
    var c: Conn = undefined;
    try openTest(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (a int, b text); INSERT INTO t VALUES (1, 'x'), (2, 'y')");
    try c.exec("CREATE MATERIALIZED VIEW m AS SELECT * FROM t");
    try c.exec("CREATE MATERIALIZED VIEW e AS SELECT a FROM m WITH NO DATA");
    try c.expectError("SELECT * FROM e", "materialized view \"e\" has not been populated\nHINT:  Use the REFRESH MATERIALIZED VIEW command.");
    // Without the dialect: its rows, and none.
    main_mod.setDialect(c.db, .sqlite);
    try c.expectRows("SELECT * FROM m ORDER BY a", "1|x\n2|y\n");
    try c.expectRows("SELECT count(*) FROM e", "0\n");
    try c.expectRows("SELECT type, name FROM sqlite_schema WHERE name LIKE '%m' ORDER BY 2", "table|m\nview|xq_matview:m\n");
    // A rename there, and VACUUM.
    try c.exec("ALTER TABLE t RENAME TO t2; ALTER TABLE t2 RENAME COLUMN b TO bb; VACUUM");
    try c.exec("INSERT INTO t2 VALUES (3, 'z')");
    main_mod.setDialect(c.db, .postgres);
    try c.exec("ALTER MATERIALIZED VIEW m RENAME TO mm; REFRESH MATERIALIZED VIEW mm; REFRESH MATERIALIZED VIEW e");
    try c.expectRows("SELECT * FROM mm ORDER BY a", "1|x\n2|y\n3|z\n");
    try c.expectRows("SELECT * FROM e ORDER BY a", "1\n2\n3\n");
    try c.expectRows("PRAGMA integrity_check", "ok\n");
    try c.exec("DROP MATERIALIZED VIEW e, mm");
    try c.expectRows("SELECT count(*) FROM sqlite_schema WHERE name LIKE '%matview%'", "0\n");
    try c.expectRows("SELECT count(*) FROM xq_catalog WHERE key IN ('matview', 'unpopulated')", "0\n");
}

test "pg: what DROP TABLE without the dialect leaves of a materialized view" {
    var c: Conn = undefined;
    try openTest(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (a int); INSERT INTO t VALUES (1)");
    try c.exec("CREATE MATERIALIZED VIEW m AS SELECT a FROM t WITH NO DATA");
    // As sqlite3 does it: the view and the rows of xq_catalog stay.
    main_mod.setDialect(c.db, .sqlite);
    try c.exec("DROP TABLE m");
    main_mod.setDialect(c.db, .postgres);
    try c.expectError("SELECT * FROM m", "relation \"m\" does not exist");
    try c.expectRows("SELECT relname FROM pg_class WHERE relname LIKE '%m' AND relnamespace = 'public'::regnamespace", "");
    try c.expectRows("SELECT matviewname FROM pg_matviews", "");
    // Its query holds up no ALTER, of a column it reads or of any table.
    try c.exec("ALTER TABLE t ADD COLUMN b int; ALTER TABLE t DROP COLUMN b; ALTER TABLE t RENAME COLUMN a TO aa; ALTER TABLE t RENAME COLUMN aa TO a");
    try c.expectRows("SELECT count(*) FROM sqlite_schema WHERE name LIKE 'xq_matview%'", "0\n");
    // The name is free, for a table that is only that, or for another.
    try c.exec("CREATE TABLE m (a int); INSERT INTO m VALUES (7)");
    try c.expectRows("SELECT * FROM m", "7\n");
    try c.exec("DROP TABLE m; CREATE MATERIALIZED VIEW m AS SELECT a + 1 AS b FROM t");
    try c.expectRows("SELECT * FROM m", "2\n");
    try c.exec("REFRESH MATERIALIZED VIEW m; DROP TABLE t CASCADE");
    try c.expectRows("SELECT relname FROM pg_class WHERE relkind IN ('r', 'v', 'm') AND relnamespace = 'public'::regnamespace", "");
}

test "pg: a materialized view in other dialects' DROP TABLE" {
    try @import("../dialect.zig").Dialect.requireBuilt(&.{.mariadb});
    var c: Conn = undefined;
    try openTest(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (a int); CREATE MATERIALIZED VIEW m AS SELECT a FROM t");
    main_mod.setDialect(c.db, .mariadb);
    try c.exec("DROP TABLE m");
    main_mod.setDialect(c.db, .postgres);
    try c.expectRows("SELECT count(*) FROM sqlite_schema WHERE name LIKE '%m'", "0\n");
    try c.exec("DROP TABLE t");
}

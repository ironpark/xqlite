//! PostgreSQL's ALTER TABLE beyond SQLite's (ddl.zig hands these over):
//!
//!  - several actions (`ALTER TABLE t ADD a int, DROP b`): one statement
//!    of the dialect per action (tree.AlterTable.steps), run in order
//!    when the statement runs (catalog.codeExecDialect()), so that each
//!    is compiled against what the one before made;
//!  - ALTER COLUMN ... SET/DROP DEFAULT, SET/DROP NOT NULL, SET DATA TYPE
//!    [USING], ADD CONSTRAINT (CHECK, FOREIGN KEY; PRIMARY KEY and UNIQUE
//!    are alterkey.zig's) and DROP CONSTRAINT: the CREATE TABLE text of
//!    sqlite_schema is edited (ir/coldef.zig), as SQLite's ALTER TABLE
//!    ... ADD CONSTRAINT edits it, and the schema read again; the rows
//!    are checked first
//!    (sqlite_fail(), with PostgreSQL's message), and a new type's values
//!    are written after (an UPDATE of the column to USING's cast, run
//!    when the new schema is read, so that its type and CHECK hold).
//!
//! A DEFAULT is the value of a column a row's record does not have (the
//! rows from before an ALTER TABLE ADD COLUMN): before its DEFAULT
//! changes, each row is written with all its columns, so that the rows
//! keep their values, as PostgreSQL's do.
//!
//! Up to v0.0.5 ADD UNIQUE made a unique index of the constraint's name
//! and no table constraint (alterkey.zig still does for a second one on
//! the same columns); DROP CONSTRAINT drops it.
//!
//! ALTER COLUMN ... ADD GENERATED AS IDENTITY makes the sequence and
//! records it, as CREATE TABLE does (catalog.Key.identity).

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const tree = @import("../../ir/tree.zig");
const lower = @import("../../ir/lower.zig");
const coldef = @import("../../ir/coldef.zig");
const build = @import("../../sql/build.zig");
const prepare = @import("../../sql/prepare.zig");
const sqlalter = @import("../../sql/alter.zig");
const api = @import("../../vdbe/api.zig");
const catalog = @import("../../catalog/catalog.zig");
const dconstraint = @import("../constraint.zig");
const dialect = @import("../dialect.zig");
const Quoted = dialect.Quoted('"');
const Violation = dialect.Violation;
const types = @import("types.zig");
const pgcatalog = @import("pgcatalog.zig");
const ddl = @import("ddl.zig");
const alterkey = @import("alterkey.zig");
const depend = @import("depend.zig");
const sequences = @import("sequences.zig");
const naming = @import("names.zig");
const ddlcheck = @import("ddlcheck.zig");
const defaults = @import("defaults.zig");
const parser = @import("parser.zig");

const Parse = int.Parse;
const TK = int.TK;
const RC = int.RC;
const Ddl = ddl.Ddl;
pub const Error = lower.Error;

/// The position of an error PostgreSQL reports without one (of what it
/// finds in the catalog when ALTER TABLE runs).
pub const nowhere: u32 = std.math.maxInt(u32);

/// The table an action changes, and its CREATE TABLE text.
pub const Target = struct {
    tab: *int.Table,
    schema: []const u8,
    i_db: usize,
    sql: [:0]const u8,
    def: coldef.Table,
};

pub fn target(d: *Ddl, tab: *int.Table) Error!Target {
    const p = d.l.p;
    const a = p.arena;
    const schema = catalog.schemaName(p.db, tab);
    const i_db = catalog.schemaIndex(p, schema) orelse return error.Failed;
    var q = catalog.Query.initFmt(p.db, "SELECT sql FROM \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " WHERE type='table' AND name=%Q", &.{ .{ .str = schema }, .{ .str = tab.name } }) catch return error.Failed;
    defer q.deinit();
    const found = q.step() catch return error.Failed;
    const z = (if (found) api.columnText(q.v, 0) else null) orelse return d.l.fail(0, "table \"{s}\" has no CREATE TABLE text", .{tab.name});
    const sql = try a.dupeSentinel(u8, z, 0);
    const def = coldef.parse(a, sql) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Malformed => return d.l.fail(0, "the definition of table \"{s}\" could not be read", .{tab.name}),
    };
    return .{ .tab = tab, .schema = schema, .i_db = i_db, .sql = sql, .def = def };
}

/// Write `edits` of the table's text to the schema and read it again.
pub fn write(d: *Ddl, t: Target, edits: []coldef.Edit) Error!void {
    if (try writeText(d, t, edits)) try reload(d, t.i_db);
}

/// write() without reading the schema again (reload(), once after the
/// texts of several tables); whether there was an edit.
pub fn writeText(d: *Ddl, t: Target, edits: []coldef.Edit) Error!bool {
    if (edits.len == 0) return false;
    const new = coldef.apply(d.l.p.arena, t.sql, edits) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Malformed => unreachable,
    };
    try setSql(d, t.schema, t.tab.name, "%Q", new);
    return true;
}

/// The schema of `i_db` read again when the statement runs (SQLite's
/// renameReloadSchema()).
pub fn reload(d: *Ddl, i_db: usize) Error!void {
    const p = d.l.p;
    _ = build.getVdbe(p) orelse return error.OutOfMemory;
    sqlalter.renameReloadSchema(p, i_db, prepare.INITFLAG_AlterDropCons);
}

/// sqlite_schema's text of `table` set to `value` (a format of one %Q:
/// `arg`).
fn setSql(d: *Ddl, schema: []const u8, table: []const u8, value: []const u8, arg: []const u8) Error!void {
    const p = d.l.p;
    const fmt = try std.fmt.allocPrint(p.arena, "UPDATE \"%w\"." ++ int.LEGACY_SCHEMA_TABLE ++ " SET sql = {s} WHERE type='table' AND name=%Q", .{value});
    build.nestedParse(p, fmt, &.{
        .{ .str = schema }, .{ .str = arg }, .{ .str = table },
    });
    try d.l.check();
}

/// The column's values set to `e` when the statement runs.
fn setColumn(d: *Ddl, schema: []const u8, i_db: usize, table: []const u8, col: []const u8, e: *tree.Expr) Error!void {
    var r = d.l.renderer();
    try r.put("UPDATE ");
    try r.ident(schema);
    try r.put(".");
    try r.ident(table);
    try r.put(" SET ");
    try r.ident(col);
    try r.put(" = ");
    try r.expr(e);
    catalog.codeExec(d.l.p, i_db, try r.text());
}

/// Fail the statement when it runs if `cond` (SQLite text over the
/// table) holds for a row: with `msg` and result code `rc` (whose
/// SQLSTATE the server sends), about column `col` or constraint `cname`.
fn failIfAny(d: *Ddl, t: Target, cond: []const u8, msg: []const u8, rc: i32, col: ?[]const u8, cname: ?[]const u8) Error!void {
    const n = try namesOf(d, t, if (col != null) .not_null else .check, col orelse cname.?);
    build.nestedParse(d.l.p, "SELECT sqlite_fail(%Q, %d, NULL, %Q, %Q, %Q, %Q) FROM \"%w\".\"%w\" WHERE %s", &.{
        .{ .str = msg },      .{ .int = rc },         .{ .str = n.schema }, .{ .str = n.table }, .{ .str = n.column }, .{ .str = n.constraint },
        .{ .str = t.schema }, .{ .str = t.tab.name }, .{ .str = cond },
    });
    try d.l.check();
}

/// What an error of the constraint `kind` of `t` is about: its column or
/// its name, `what`.
fn namesOf(d: *Ddl, t: Target, kind: Violation.Kind, what: []const u8) Error!int.ErrorNames {
    const cols = try d.l.p.arena.dupe([]const u8, &.{what});
    return @import("constraints.zig").namesOf(d.l.p.arena, .{ .kind = kind, .op = .insert, .database = t.schema, .table = t.tab.name, .columns = cols, .name = what });
}

/// The rows of `t` whose key `cols` its parent `parent` does not have
/// (`cond`): an error of foreign key `cname` with the first's key.
fn failIfAbsent(d: *Ddl, t: Target, cond: []const u8, cname: []const u8, cols: []const tree.Name, parent: []const u8) Error!void {
    const a = d.l.p.arena;
    const m = catalog.metaOf(d.l.p.db, t.tab) catch null;
    const msg = try std.fmt.allocPrint(a, "insert or update on table \"{s}\" violates foreign key constraint \"{s}\"", .{ ddl.shown(d.l.p.db, t.tab.name), cname });
    // The values as PostgreSQL writes them (::text).
    var key: std.ArrayList(u8) = .empty;
    for (cols, 0..) |c, i| {
        const q: Quoted = .{ .z = c.text };
        const ty: ?@import("../../sql/types.zig").Type = if (m) |x| if (x.column(c.text)) |y| y.type else null else null;
        if (i > 0) try key.appendSlice(a, "||', '||");
        switch (if (ty) |x| x.logical else .unknown) {
            .boolean => try key.print(a, "xq_pg_bool_text({f})", .{q}),
            .uuid => try key.print(a, "xq_pg_uuid_text({f})", .{q}),
            .numeric => if (ty.?.scale) |n| try key.print(a, "xq_dec_text({f}, {d})", .{ q, n }) else try key.print(a, "xq_dec_text({f})", .{q}),
            else => try key.print(a, "CAST({f} AS TEXT)", .{q}),
        }
    }
    const names = try Violation.joined(a, try naming.texts(a, cols), "{s}", ", ");
    const n = try namesOf(d, t, .foreign_key, cname);
    build.nestedParse(d.l.p, "SELECT sqlite_fail(%Q, %d, 'Key ('||%Q||')=('||%s||') is not present in table '||%Q, %Q, %Q, NULL, %Q) FROM \"%w\".\"%w\" WHERE %s", &.{
        .{ .str = msg },                                                                   .{ .int = RC.CONSTRAINT_FOREIGNKEY },
        .{ .str = names },                                                                 .{ .str = key.items },
        .{ .str = try std.fmt.allocPrint(a, "\"{s}\".", .{ddl.shown(d.l.p.db, parent)}) }, .{ .str = n.schema },
        .{ .str = n.table },                                                               .{ .str = n.constraint },
        .{ .str = t.schema },                                                              .{ .str = t.tab.name },
        .{ .str = cond },
    });
    try d.l.check();
}

/// failIfAny() of the rows without a value of column `col`.
pub fn failIfNull(d: *Ddl, t: Target, col: []const u8) Error!void {
    const a = d.l.p.arena;
    const msg = try std.fmt.allocPrint(a, "column \"{s}\" of relation \"{s}\" contains null values", .{ col, ddl.shown(d.l.p.db, t.tab.name) });
    try failIfAny(d, t, try std.fmt.allocPrint(a, "{f} IS NULL", .{Quoted{ .z = col }}), msg, RC.CONSTRAINT_NOTNULL, col, null);
}

/// The text of column `i`.
pub fn columnDef(d: *Ddl, t: Target, i: usize) Error!coldef.Column {
    if (i >= t.def.columns.len) return d.l.fail(0, "the definition of table \"{s}\" could not be read", .{t.tab.name});
    return t.def.columns[i];
}

/// Table constraint `tc` at the end of the table's text, with `edits`.
pub fn append(d: *Ddl, t: Target, tc: tree.TableConstraint, edits: *std.ArrayList(coldef.Edit)) Error!void {
    var r = d.l.renderer();
    try r.put(", ");
    try r.tableConstraint(tc);
    try edits.append(d.l.p.arena, .{ .start = t.def.close, .end = t.def.close, .text = try r.text() });
    try write(d, t, edits.items);
}

/// CREATE UNIQUE INDEX `name` on `cols`.
pub fn createUnique(d: *Ddl, t: Target, cols: []const tree.Name, name: []const u8) Error!void {
    const arena = d.l.p.arena;
    const items = try arena.alloc(tree.IndexItem, cols.len);
    for (items, cols) |*it, c| {
        const names = try arena.alloc(tree.Name, 1);
        names[0] = c;
        it.* = .{ .expr = try tree.expr(arena, c.pos, c.pos, .{ .column = names }) };
    }
    const ci: tree.CreateIndex = .{ .unique = true, .name = .{ .schema = .{ .text = t.schema }, .name = .{ .text = name } }, .table = .{ .text = t.tab.name }, .items = items };
    try d.l.createIndex(&ci);
}

/// Each row written with all its columns (see the top of the file), when
/// the statement runs.
fn fillRows(d: *Ddl, t: Target, col: []const u8) void {
    catalog.codeExec(d.l.p, t.i_db, build.mprintf(d.l.p, "UPDATE \"%w\".\"%w\" SET \"%w\" = \"%w\"", &.{
        .{ .str = t.schema }, .{ .str = t.tab.name }, .{ .str = col }, .{ .str = col },
    }) catch return build.oomFault(d.l.p));
}

// ================================================================ actions

/// Whether ADD COLUMN of `def` needs addColumn(): its DEFAULT is not a
/// constant (now(), nextval() ...), which SQLite's ADD COLUMN refuses
/// for a table with rows.
pub fn variableDefault(def: tree.ColumnDef) bool {
    for (def.constraints) |cc| if (cc.kind == .default) return !constant(cc.kind.default);
    return false;
}

fn constant(e: *const tree.Expr) bool {
    return switch (e.kind) {
        .integer, .float, .string, .blob, .null, .boolean => true,
        .unary => |u| constant(u.e),
        else => false,
    };
}

/// ADD COLUMN of a column whose DEFAULT is not a constant: the column
/// without its DEFAULT and NOT NULL, then (when the statement runs) the
/// rows given the default's value, as PostgreSQL computes it for them,
/// then both added to the column's text (SQLite's
/// sqlite_add_constraint()).
pub fn addColumn(d: *Ddl, a: *const tree.AlterTable, tab: *int.Table) Error!void {
    const p = d.l.p;
    const arena = p.arena;
    const ac = a.action.add_column;
    var kept: std.ArrayList(tree.ColConstraint) = .empty;
    var r = d.l.renderer();
    var value: ?*tree.Expr = null;
    for (ac.def.constraints) |cc| switch (cc.kind) {
        .default => |e| {
            value = e;
            try r.colConstraint(cc);
        },
        .not_null => try r.colConstraint(cc),
        else => try kept.append(arena, cc),
    };
    const added = try r.text();
    var at = a.*;
    at.action = .{ .add_column = .{ .if_not_exists = ac.if_not_exists, .def = .{ .name = ac.def.name, .type = ac.def.type, .decl_type = ac.def.decl_type, .constraints = kept.items } } };
    try d.l.alterTable(&at);
    const schema = catalog.schemaName(p.db, tab);
    const i_db = catalog.schemaIndex(p, schema) orelse return error.Failed;
    const logical = @import("../../sql/types.zig").parse(.postgres, ac.def.decl_type orelse "").logical;
    try setColumn(d, schema, i_db, tab.name, ac.def.name.text, try @import("dtcast.zig").defaultTree(arena, value.?, logical));
    // The column is the table's last (tab.cols.len before the ADD).
    const add = try std.fmt.allocPrint(arena, "sqlite_add_constraint(sql, %Q, {d})", .{tab.cols.len});
    try setSql(d, schema, tab.name, add, std.mem.trimStart(u8, added, " "));
    for (ac.def.constraints) |cc| if (cc.shown) |z| catalog.codeSet(p, schema, tab.name, ac.def.name.text, catalog.Key.default, z);
    try reload(d, i_db);
}

/// An ALTER TABLE of several actions: its statements, run in order.
pub fn steps(d: *Ddl, list: []const [:0]const u8) Error!void {
    const p = d.l.p;
    catalog.codeExecDialect(p, try std.mem.joinZ(p.arena, ";\n", list));
}

pub fn alterColumn(d: *Ddl, tab: *int.Table, ac: tree.AlterColumn) Error!void {
    const p = d.l.p;
    const arena = p.arena;
    const name = ac.name;
    const shown_table = ddl.shown(p.db, tab.name);
    const i = build.columnIndex(tab, name.text);
    if (i < 0) return d.l.failState(nowhere, .of("42703"), "column \"{s}\" of relation \"{s}\" does not exist", .{ name.text, shown_table });
    const icol: usize = @intCast(i);
    const col = &tab.cols[icol];
    const t = try target(d, tab);
    if (icol >= t.def.columns.len) return d.l.fail(name.pos, "the definition of table \"{s}\" could not be read", .{tab.name});
    const cdef = t.def.columns[icol];
    const meta = catalog.metaOf(p.db, tab) catch null;
    const identity = if (meta) |m| m.value(name.text, catalog.Key.identity_kind) != null else false;
    var edits: std.ArrayList(coldef.Edit) = .empty;
    var default_text: ?[]const u8 = null;
    switch (ac.op) {
        .set_default, .drop_default => {
            // (Checked before what the DEFAULT says is stored.)
            const generated = col.col_flags.intersects(int.COLFLAG.GENERATED);
            if (identity or generated) return d.l.failFields(nowhere, .of("42601"), .{
                .message = try std.fmt.allocPrint(arena, "column \"{s}\" of relation \"{s}\" is {s} column", .{ name.text, shown_table, if (identity) "an identity" else "a generated" }),
                .hint = if (generated)
                    (if (ac.op == .set_default) "Use ALTER TABLE ... ALTER COLUMN ... SET EXPRESSION instead." else "Use ALTER TABLE ... ALTER COLUMN ... DROP EXPRESSION instead.")
                else if (ac.op == .drop_default) "Use ALTER TABLE ... ALTER COLUMN ... DROP IDENTITY instead." else null,
            });
            for (cdef.clauses) |c| if (c.kind == TK.DEFAULT) try edits.append(arena, coldef.remove(c));
            if (ac.op == .set_default) {
                try ddlcheck.setDefault(d, tab, name.text, ac.op.set_default.kind.default);
                var r = d.l.renderer();
                try r.colConstraint(ac.op.set_default);
                default_text = ac.op.set_default.shown;
                try edits.append(arena, .{ .start = cdef.end, .end = cdef.end, .text = try r.text() });
            } else if (edits.items.len == 0) return;
            fillRows(d, t, name.text);
        },
        .set_not_null => |given| {
            if (col.not_null != .None or col.col_flags.PRIMKEY) {
                const z = given orelse return;
                const has = try notNullName(d, tab, name.text);
                if (z.len == 0 or std.mem.eql(u8, z, has)) return;
                return d.l.failFields(nowhere, .of("55000"), .{
                    .message = try std.fmt.allocPrint(arena, "cannot create not-null constraint \"{s}\" on column \"{s}\" of table \"{s}\"", .{ z, name.text, shown_table }),
                    .detail = try std.fmt.allocPrint(arena, "A not-null constraint named \"{s}\" already exists for this column.", .{has}),
                });
            }
            if (given) |z| if (z.len > 0 and try taken(d, t, z)) return d.l.failState(nowhere, .of("42710"), "constraint \"{s}\" for relation \"{s}\" already exists", .{ z, shown_table });
            const cols: []const []const u8 = &.{name.text};
            var n: naming.Namespace = .init(d, t.schema, tab.name);
            const z = if (given != null and given.?.len > 0) given.? else try n.choose(.not_null, cols);
            try failIfNull(d, t, name.text);
            try edits.append(arena, .{ .start = cdef.end, .end = cdef.end, .text = " NOT NULL" });
            if (!std.mem.eql(u8, z, try naming.ofColumns(arena, .not_null, Violation.bare(tab.name), cols))) try record(d, t, .not_null, &.{name}, z);
        },
        .drop_not_null => {
            if (col.col_flags.PRIMKEY) return d.l.failState(nowhere, .of("42P16"), "column \"{s}\" is in a primary key", .{name.text});
            if (identity) return d.l.failState(nowhere, .of("42P16"), "column \"{s}\" of relation \"{s}\" is an identity column", .{ name.text, shown_table });
            for (cdef.clauses) |c| if (c.kind == TK.NOT) try edits.append(arena, coldef.remove(c));
            if (col.not_null != .None) forget(p, t.schema, tab.name, try notNullName(d, tab, name.text));
        },
        .set_type => |st| {
            try ddlcheck.setType(d, t, icol, st.def, st.written);
            try depend.typeChange(d, t.i_db, tab, icol);
            try ddlcheck.keyTypes(d, t, icol, st.def);
            var storage = st.def.type orelse "ANY";
            // The type of a primary key's one column that is INTEGER is
            // that of the rowid, which this key is not.
            if (tab.i_pkey < 0 and col.col_flags.PRIMKEY and std.mem.eql(u8, storage, "INTEGER")) {
                if (build.primaryKeyIndex(tab)) |pk| if (pk.n_key_col == 1) {
                    storage = alterkey.not_rowid;
                };
            }
            if (tab.i_pkey >= 0 and icol == @as(usize, @intCast(tab.i_pkey)) and !std.mem.eql(u8, storage, "INTEGER")) {
                return d.l.failState(nowhere, .of("0A000"), "changing the type of an integer primary key column is not supported", .{});
            }
            for (cdef.clauses) |c| if (c.kind == TK.DEFAULT and !identity) {
                const e = build.columnExpr(tab, col) orelse break;
                const text = std.mem.sliceTo(e.token(), 0);
                if (defaults.isNull(text) or std.ascii.startsWithIgnoreCase(text, "nextval(")) break;
                const z = try defaults.current(arena, p.db, tab, name.text, text) orelse break;
                const cc = try parser.Parser.defaultOfType(arena, d, z, name.text, st.def.decl_type orelse break) orelse break;
                try edits.append(arena, coldef.remove(c));
                var r = d.l.renderer();
                try r.colConstraint(cc);
                try edits.append(arena, .{ .start = cdef.end, .end = cdef.end, .text = try r.text() });
                default_text = z;
                break;
            };
            if (cdef.type_end > cdef.type_start) {
                try edits.append(arena, .{ .start = cdef.type_start, .end = cdef.type_end, .text = storage });
            } else {
                try edits.append(arena, .{ .start = cdef.name_end, .end = cdef.name_end, .text = try std.fmt.allocPrint(arena, " {s}", .{storage}) });
            }
            for (cdef.clauses) |c| {
                const drop = c.kind == TK.COLLATE or (c.kind == TK.CHECK and types.isCheckName(try c.dequoted(arena)));
                if (drop) try edits.append(arena, coldef.remove(c));
            }
            var r = d.l.renderer();
            for (st.def.constraints) |cc| switch (cc.kind) {
                .check, .collate => try r.colConstraint(cc),
                else => {},
            };
            const added = try r.text();
            if (added.len > 0) try edits.append(arena, .{ .start = cdef.end, .end = cdef.end, .text = added });
        },
        .add_identity => |id| return addIdentity(d, t, icol, id, if (meta) |m| m.column(name.text) else null),
    }
    try write(d, t, edits.items);
    // The default's text as PostgreSQL shows it follows it.
    if (default_text != null or defaults.recorded(meta, name.text) != null) switch (ac.op) {
        .set_default, .drop_default, .set_type => catalog.codeSet(p, t.schema, tab.name, name.text, catalog.Key.default, default_text),
        else => {},
    };
    if (ac.op == .set_type) {
        const st = ac.op.set_type;
        // The values, as the new type has them (when the schema of the
        // new type is read).
        if (!col.col_flags.intersects(int.COLFLAG.GENERATED)) {
            try setColumn(d, t.schema, t.i_db, tab.name, name.text, st.using);
        } else for (tab.cols) |*c| if (!c.col_flags.intersects(int.COLFLAG.GENERATED)) {
            // (Computed again when the row is written.)
            fillRows(d, t, c.name());
            break;
        };
        if (st.def.decl_type) |dt| catalog.codeSet(p, t.schema, tab.name, name.text, catalog.Key.decl_type, dt);
    }
}

pub fn addConstraint(d: *Ddl, tab: *int.Table, tc_in: tree.TableConstraint) Error!void {
    const p = d.l.p;
    const arena = p.arena;
    const shown_table = ddl.shown(p.db, tab.name);
    var tc = tc_in;
    const t = try target(d, tab);
    if (tc.name == null) {
        var n: naming.Namespace = .init(d, t.schema, tab.name);
        tc.name = try switch (tc.kind) {
            .foreign_key => |fk| n.choose(.foreign_key, try naming.texts(arena, fk.cols)),
            .unique => |u| n.choose(.unique, try naming.texts(arena, u)),
            .check => |e| n.choose(.check, try naming.checkColumns(arena, e)),
            .primary_key => n.choose(.primary_key, &.{}),
        };
    }
    const cname = tc.name.?;
    const index = try std.mem.concat(arena, u8, &.{ sequences.prefix(tab.name), cname });
    if (tc.kind == .primary_key) {
        if (tab.i_pkey >= 0 or build.primaryKeyIndex(tab) != null) {
            return d.l.failState(nowhere, .of("42P16"), "multiple primary keys for table \"{s}\" are not allowed", .{shown_table});
        }
    }
    if ((tc.kind == .primary_key or tc.kind == .unique) and (relation(d, t, cname) or try pgcatalog.keyConstraint(arena, p.db, tab, Violation.bare(tab.name), cname) != null)) {
        return d.l.failState(nowhere, .of("42P07"), "relation \"{s}\" already exists", .{cname});
    }
    if (try taken(d, t, cname)) {
        return d.l.failState(nowhere, .of("42710"), "constraint \"{s}\" for relation \"{s}\" already exists", .{ cname, shown_table });
    }
    switch (tc.kind) {
        .check => |e| {
            try ddlcheck.check(d, t, e);
            const cond = try @import("../../ir/render.zig").expr(p, d.l.src, e);
            const msg = try std.fmt.allocPrint(arena, "check constraint \"{s}\" of relation \"{s}\" is violated by some row", .{ cname, shown_table });
            try failIfAny(d, t, try std.fmt.allocPrint(arena, "({s}) IS FALSE", .{cond}), msg, RC.CONSTRAINT_CHECK, null, cname);
        },
        .foreign_key => |fk| {
            const refs = try ddlcheck.foreignKey(d, .{ .tab = tab }, t.schema, cname, fk.cols, fk.ref);
            const parent = build.findTable(p.db, fk.ref.table.text, t.schema) orelse return error.Failed;
            // A row of the child whose key the parent does not have.
            var cond: std.ArrayList(u8) = .empty;
            for (fk.cols) |c| try cond.print(arena, "{f} IS NOT NULL AND ", .{Quoted{ .z = c.text }});
            try cond.print(arena, "NOT EXISTS (SELECT 1 FROM {f}.{f} AS xq_parent WHERE ", .{ Quoted{ .z = t.schema }, Quoted{ .z = parent.name } });
            for (fk.cols, refs, 0..) |c, r, k| {
                if (k > 0) try cond.appendSlice(arena, " AND ");
                try cond.print(arena, "xq_parent.{f} = {f}.{f}", .{ Quoted{ .z = r }, Quoted{ .z = tab.name }, Quoted{ .z = c.text } });
            }
            try cond.append(arena, ')');
            try failIfAbsent(d, t, cond.items, cname, fk.cols, parent.name);
            try record(d, t, .foreign_key, fk.cols, cname);
        },
        .primary_key, .unique => return alterkey.add(d, t, tc, index),
    }
    var edits: std.ArrayList(coldef.Edit) = .empty;
    try append(d, t, tc, &edits);
}

/// ADD GENERATED ... AS IDENTITY of column `icol`, of which the catalog
/// says `meta`.
fn addIdentity(d: *Ddl, t: Target, icol: usize, id: tree.Identity, meta: ?*const catalog.ColumnMeta) Error!void {
    const p = d.l.p;
    const a = p.arena;
    const col = &t.tab.cols[icol];
    const shown_table = ddl.shown(p.db, t.tab.name);
    const m = meta orelse return d.l.failState(nowhere, .of("22023"), "identity column type must be smallint, integer, or bigint", .{});
    switch (m.type.logical) {
        .int2, .int4, .int8 => {},
        else => return d.l.failState(nowhere, .of("22023"), "identity column type must be smallint, integer, or bigint", .{}),
    }
    if (col.not_null == .None and !col.col_flags.PRIMKEY) return d.l.failState(nowhere, .of("55000"), "column \"{s}\" of relation \"{s}\" must be declared NOT NULL before identity can be added", .{ col.name(), shown_table });
    if (m.identity_kind != null) return d.l.failState(nowhere, .of("55000"), "column \"{s}\" of relation \"{s}\" is already an identity column", .{ col.name(), shown_table });
    if (m.identity != null or build.columnExpr(t.tab, col) != null) return d.l.failState(nowhere, .of("55000"), "column \"{s}\" of relation \"{s}\" already has a default value", .{ col.name(), shown_table });
    var seq = id.sequence;
    if (seq.len == 0) {
        var n: naming.Namespace = .init(d, t.schema, t.tab.name);
        seq = try n.sequence(try n.chooseRelation(&.{col.name()}, "seq"));
    } else if (std.mem.eql(u8, t.schema, "temp")) {
        // SEQUENCE NAME: in the table's schema.
        seq = try std.mem.concat(a, u8, &.{ catalog.sequence.temp_prefix, seq });
        if (ddl.sequenceExists(p.db, seq)) return d.l.failState(nowhere, .of("42P07"), "relation \"{s}\" already exists", .{ddl.shown(p.db, seq)});
    } else if (ddl.sequenceExists(p.db, seq) or ddl.relationExists(p.db, seq, catalog.main_schema)) {
        return d.l.failState(nowhere, .of("42P07"), "relation \"{s}\" already exists", .{ddl.shown(p.db, seq)});
    }
    catalog.codeSet(p, t.schema, t.tab.name, col.name(), catalog.Key.identity, seq);
    catalog.codeSet(p, t.schema, t.tab.name, col.name(), catalog.Key.identity_kind, if (id.always orelse false) "always" else "by default");
    catalog.sequence.codeCreate(p, catalog.sequence.schemaOf(seq), seq, lower.Lowerer.seqOptions(id.opts), false);
    try d.l.check();
}

/// The catalog's record of the name of the constraint on `cols`.
pub fn record(d: *Ddl, t: Target, kind: Violation.Kind, cols: []const tree.Name, cname: []const u8) Error!void {
    const a = d.l.p.arena;
    const names = try a.alloc([]const u8, cols.len);
    for (names, cols) |*z, c| z.* = c.text;
    catalog.codeSet(d.l.p, t.schema, t.tab.name, "", try dconstraint.key(a, kind, names), cname);
}

/// Whether a constraint of the table is called `n`, or an index of its
/// own that is one (see the top of the file).
fn taken(d: *Ddl, t: Target, n: []const u8) Error!bool {
    const p = d.l.p;
    if (try naming.tableHas(p.arena, p.db, t.tab, n)) return true;
    const index = try std.mem.concat(p.arena, u8, &.{ sequences.prefix(t.tab.name), n });
    const ix = build.findIndex(p.db, index, t.schema) orelse return false;
    return ix.table == t.tab and ix.on_error != .None;
}

/// Whether a relation of the table's schema is called `n`.
fn relation(d: *Ddl, t: Target, n: []const u8) bool {
    const p = d.l.p;
    const name = std.mem.concat(p.arena, u8, &.{ sequences.prefix(t.tab.name), n }) catch return true;
    return ddl.relationExists(p.db, name, t.schema) or ddl.sequenceExists(p.db, name);
}

/// The name of the NOT NULL of column `col`.
fn notNullName(d: *Ddl, tab: *int.Table, col: []const u8) Error![]const u8 {
    const a = d.l.p.arena;
    return naming.of(a, catalog.metaOf(d.l.p.db, tab) catch null, .not_null, Violation.bare(tab.name), &.{col});
}

fn coldefFind(a: std.mem.Allocator, t: coldef.Table, n: []const u8) Error!?coldef.Clause {
    return coldef.find(a, t, n) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.Malformed => null,
    };
}

pub fn dropConstraint(d: *Ddl, tab: *int.Table, name: tree.Name, if_exists: bool, cascade: bool) Error!void {
    const p = d.l.p;
    const shown_table = ddl.shown(p.db, tab.name);
    const t = try target(d, tab);
    // A UNIQUE constraint that is an index alone.
    const index = try std.mem.concat(p.arena, u8, &.{ sequences.prefix(tab.name), name.text });
    for ([_][]const u8{ index, name.text }) |n| if (build.findIndex(p.db, n, t.schema)) |ix| if (ix.table == tab and ix.on_error != .None) {
        const drop: tree.Drop = .{ .kind = .index, .name = .{ .schema = .{ .text = t.schema }, .name = .{ .text = n, .pos = name.pos } } };
        try d.l.drop(&drop);
        forget(p, t.schema, tab.name, name.text);
        return;
    };
    if (try pgcatalog.keyConstraint(p.arena, p.db, tab, Violation.bare(tab.name), name.text)) |k| {
        if (try alterkey.drop(d, t, k, name, cascade)) forget(p, t.schema, tab.name, name.text);
        return;
    }
    for (tab.cols) |*c| if ((c.not_null != .None or c.col_flags.PRIMKEY) and std.mem.eql(u8, try notNullName(d, tab, c.name()), name.text)) {
        return alterColumn(d, tab, .{ .name = .{ .text = c.name(), .pos = name.pos }, .op = .drop_not_null });
    };
    // (By the name shown first: the CHECKs of a table of v0.0.6 may all
    // be written with one.)
    const found = try defaultNamed(d, t, name.text) orelse try coldefFind(p.arena, t.def, name.text) orelse {
        if (if_exists) return ddl.notice(p, "00000", "constraint \"{s}\" of relation \"{s}\" does not exist, skipping", .{ name.text, shown_table });
        return d.l.failState(nowhere, .of("42704"), "constraint \"{s}\" of relation \"{s}\" does not exist", .{ name.text, shown_table });
    };
    var edits = [_]coldef.Edit{coldef.remove(found)};
    try write(d, t, &edits);
    forget(p, t.schema, tab.name, name.text);
}

/// Remove the catalog's record of the name `n` of a constraint of `table`.
pub fn forget(p: *Parse, schema: []const u8, table: []const u8, n: []const u8) void {
    if (!catalog.exists(p.db, schema)) return;
    catalog.codeExecFmt(p, schema, "DELETE FROM %Q.xq_catalog WHERE tbl=%Q AND col='' AND key LIKE 'constraint:%%' AND value=%Q", &.{
        .{ .str = schema }, .{ .str = table }, .{ .str = n },
    });
}

/// The CHECK or foreign key called `n` as pg_constraint shows it, given
/// or PostgreSQL's (t_a_check, t_a_fkey).
pub fn defaultNamed(d: *Ddl, t: Target, n: []const u8) Error!?coldef.Clause {
    const a = d.l.p.arena;
    const bare = Violation.bare(t.tab.name);
    for (try pgcatalog.namedChecks(a, t.tab, t.sql, bare)) |c| if (std.mem.eql(u8, c.name, n)) {
        const at = @intFromPtr(c.text.ptr) - @intFromPtr(t.sql.ptr);
        for (t.def.columns) |col| for (col.clauses) |x| if (x.kind == TK.CHECK and x.start < at and at < x.end) return x;
        for (t.def.constraints) |x| if (x.kind == TK.CHECK and x.start < at and at < x.end) return x;
    };
    var fk = t.tab.u.tab.fkey;
    while (fk) |k| : (fk = k.next_from) {
        if (!std.mem.eql(u8, try depend.fkeyName(a, d.l.p.db, t.tab, k), n)) continue;
        for (t.def.constraints) |x| if (x.kind == TK.FOREIGN) {
            const cols = coldef.clauseColumns(a, t.sql, x) catch continue;
            if (cols.len != k.cols.len) continue;
            for (cols, k.cols) |z, c| {
                if (!std.ascii.eqlIgnoreCase(z, t.tab.cols[@intCast(c.i_from)].name())) break;
            } else return x;
        };
        if (k.cols.len == 1) for (t.def.columns[@intCast(k.cols[0].i_from)].clauses) |x| if (x.kind == TK.REFERENCES) return x;
    }
    return null;
}

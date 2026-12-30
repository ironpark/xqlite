//! PostgreSQL DDL: the checks PostgreSQL reports in its own words before
//! the statement is lowered by the IR (src/ir/lower.zig renders it as
//! SQLite text with ir/render.zig and records the catalog in the same
//! statement), and PostgreSQL's names of what has none (names.zig).
//!
//! The tree comes from parser.zig with PostgreSQL's DDL resolved: STRICT
//! storage types with the checks of types.zig, the declared types
//! (format_type() spelling) for xq_catalog, and SERIAL and GENERATED ...
//! AS IDENTITY as tree.Identity columns numbered by a sequence named
//! <table>_<column>_seq (as in PostgreSQL), which the IR creates with the
//! table and drops with it. An identity column is `INTEGER ... NOT NULL
//! DEFAULT (nextval('seq'))`; when it is the primary key it is SQLite's
//! INTEGER PRIMARY KEY (the rowid), which the IR numbers from the
//! sequence when an INSERT leaves it out.

const std = @import("std");
const int = @import("../../sql/sqlite_int.zig");
const ir = @import("../../ir/ir.zig");
const tree = @import("../../ir/tree.zig");
const lower = @import("../../ir/lower.zig");
const build = @import("../../sql/build.zig");
const catalog = @import("../../catalog/catalog.zig");
const sequence = catalog.sequence;
const alter = @import("alter.zig");
const depend = @import("depend.zig");
const matview = @import("matview.zig");
const naming = @import("names.zig");
const ddlcheck = @import("ddlcheck.zig");
const dconstraint = @import("../constraint.zig");
const pgcatalog = @import("pgcatalog.zig");
const Violation = @import("../dialect.zig").Violation;

const Parse = int.Parse;
pub const Error = lower.Error;

pub const Ddl = struct {
    l: lower.Lowerer,
    /// The catalog's records of names that names.create() gives.
    records: std.ArrayList(Record) = .empty,

    pub const Record = struct { db: []const u8, table: []const u8, key: []const u8, name: []const u8 };

    pub fn init(p: *Parse, src: [:0]const u8) Ddl {
        return .{ .l = .init(p, src) };
    }

    fn fail(d: *Ddl, pos: u32, comptime fmt: []const u8, args: anytype) Error {
        return d.l.fail(pos, fmt, args);
    }

    fn failState(d: *Ddl, pos: u32, state: int.ErrorState, comptime fmt: []const u8, args: anytype) Error {
        return d.l.failState(pos, state, fmt, args);
    }

    fn readSchema(d: *Ddl) Error!void {
        ir.stmt.readSchema(d.l.p) catch return error.Failed;
    }

    pub fn statement(d: *Ddl, s: tree.Stmt) Error!void {
        try d.readSchema();
        switch (s) {
            .create_table => |x| try d.createTable(x),
            .create_index => |x| try d.createIndex(x),
            .create_view => |v| {
                const x = try tree.new(d.l.p.arena, tree.CreateView, v.*);
                const schema: []const u8 = if (x.temp) "temp" else if (x.name.schema) |z| z.text else "main";
                try ddlcheck.view(d, x, schema);
                if (!x.if_not_exists and try existing(d.l.p, x.name.name.text, schema, .table) == .other) {
                    return d.failState(x.name.name.pos, .of("42P07"), "relation \"{s}\" already exists", .{shown(d.l.p.db, x.name.name.text)});
                }
                try d.l.createView(x);
            },
            .create_sequence => |x| try d.createSequence(x),
            .alter_table => |x| try d.alterTable(x),
            .drop => |x| try d.drop(x),
            else => unreachable,
        }
        if (d.l.p.n_err > 0) return error.Failed;
    }

    fn createTable(d: *Ddl, ct: *const tree.CreateTable) Error!void {
        const p = d.l.p;
        const schema: []const u8 = if (ct.temp) "temp" else "main";
        const found: Existing = if (ct.if_not_exists) try skipExisting(p, ct.name.name.text, schema, .table) else .none;
        // An index or a sequence of the name: nothing to make.
        if (found == .other) return;
        try matview.refuseReferences(d, ct);
        var x = ct.*;
        switch (if (ct.if_not_exists) .none else try existing(p, ct.name.name.text, schema, .table)) {
            .none => if (ct.as_select == null) {
                try ddlcheck.table(d, &x);
                try naming.create(d, &x, schema);
                try ddlcheck.foreignKeys(d, &x, schema);
            },
            .made => {}, // (The core's error.)
            .other => return d.failState(ct.name.name.pos, .of("42P07"), "relation \"{s}\" already exists", .{shown(p.db, ct.name.name.text)}),
        }
        try d.l.createTable(&x);
        for (d.records.items) |r| catalog.codeSet(p, r.db, r.table, "", r.key, r.name);
    }

    fn createIndex(d: *Ddl, ci: *const tree.CreateIndex) Error!void {
        var x = ci.*;
        try ddlcheck.index(d, ci);
        if (x.name.name.text.len == 0) {
            const schema: []const u8 = if (x.name.schema) |s| s.text else "main";
            x.name.name = .{ .text = try d.indexName(ci.table.text, ci.items, schema), .pos = ci.table.pos };
        } else if (ci.if_not_exists) {
            const schema: []const u8 = if (x.name.schema) |s| s.text else "main";
            if (try skipExisting(d.l.p, x.name.name.text, schema, .index) == .other) return;
        } else {
            const schema: []const u8 = if (x.name.schema) |s| s.text else "main";
            if (try existing(d.l.p, x.name.name.text, schema, .index) == .other) return d.failState(x.name.name.pos, .of("42P07"), "relation \"{s}\" already exists", .{shown(d.l.p.db, x.name.name.text)});
        }
        try d.l.createIndex(&x);
    }

    /// PostgreSQL's name for an index without one: <table>_<columns>_idx,
    /// a column that is an expression by its function (IndexItem.name) or
    /// "expr", numbered if one before has its name
    /// (ChooseIndexColumnNames()).
    fn indexName(d: *Ddl, table: []const u8, items: []const tree.IndexItem, schema: []const u8) Error![]const u8 {
        const a = d.l.p.arena;
        const cols = try a.alloc([]const u8, items.len);
        for (items, 0..) |it, i| {
            const base = if (it.expr.kind == .column) it.expr.kind.column[it.expr.kind.column.len - 1].text else it.name orelse "expr";
            var name = base;
            var k: usize = 1;
            while (for (cols[0..i]) |c| {
                if (std.mem.eql(u8, c, name)) break true;
            } else false) : (k += 1) name = try std.fmt.allocPrint(a, "{s}{d}", .{ base, k });
            cols[i] = name;
        }
        var n: naming.Namespace = .init(d, schema, table);
        return std.mem.concat(a, u8, &.{ n.prefix, try n.chooseRelation(cols, "idx") });
    }

    fn createSequence(d: *Ddl, s: *const tree.CreateSequence) Error!void {
        const name = s.name.name.text;
        if (s.if_not_exists) {
            if (try skipExisting(d.l.p, name, sequence.schemaOf(name), .sequence) != .none) return;
        } else if (try existing(d.l.p, name, sequence.schemaOf(name), .sequence) != .none) {
            return d.failState(s.name.name.pos, .of("42P07"), "relation \"{s}\" already exists", .{shown(d.l.p.db, name)});
        }
        d.l.createSequence(s);
        if (s.owned_by) |o| try @import("sequences.zig").codeOwner(d.l.p, d.l.p.arena, name, o);
    }

    fn alterTable(d: *Ddl, a: *const tree.AlterTable) Error!void {
        const p = d.l.p;
        const table = a.name.name.text;
        const db: ?[]const u8 = if (a.name.schema) |s| s.text else null;
        const tab = build.findTable(p.db, table, db) orelse {
            if (kindOf(p, table, db)) |k| return d.alterOther(a, k);
            if (a.if_exists) return notice(p, "00000", "relation \"{s}\" does not exist, skipping", .{bare(p.db, table)});
            return d.failState(a.name.name.pos, .of("42P01"), "relation \"{s}\" does not exist", .{table});
        };
        try matview.refuseAlter(d, a, tab);
        if (tab.isView()) return d.alterOther(a, .view);
        // (One ADD COLUMN whose constraints are steps after it: of a
        // column there is, IF NOT EXISTS makes none.)
        if (a.steps.len > 0 and !a.one_column) return alter.steps(d, a.steps);
        switch (a.action) {
            .add_column => |ac| if (build.columnIndex(tab, ac.def.name.text) >= 0) {
                if (ac.if_not_exists) return notice(p, "42701", "column \"{s}\" of relation \"{s}\" already exists, skipping", .{ ac.def.name.text, shown(p.db, table) });
                return d.failState(ac.def.name.pos, .of("42701"), "column \"{s}\" of relation \"{s}\" already exists", .{ ac.def.name.text, shown(p.db, table) });
            },
            .drop_column => |dc| if (build.columnIndex(tab, dc.name.text) < 0) {
                if (dc.if_exists) return notice(p, "00000", "column \"{s}\" of relation \"{s}\" does not exist, skipping", .{ dc.name.text, shown(p.db, table) });
                return d.failState(dc.name.pos, .of("42703"), "column \"{s}\" of relation \"{s}\" does not exist", .{ dc.name.text, shown(p.db, table) });
            },
            .rename_to => |to| {
                const schema = catalog.schemaName(p.db, tab);
                if (try existing(p, to.text, schema, .table) != .none) return d.failState(alter.nowhere, .of("42P07"), "relation \"{s}\" already exists", .{shown(p.db, to.text)});
            },
            .rename_column => |rc| {
                if (build.columnIndex(tab, rc.old.text) < 0) return d.failState(alter.nowhere, .of("42703"), "column \"{s}\" does not exist", .{rc.old.text});
                if (build.columnIndex(tab, rc.new.text) >= 0) return d.failState(alter.nowhere, .of("42701"), "column \"{s}\" of relation \"{s}\" already exists", .{ rc.new.text, shown(p.db, table) });
            },
            else => {},
        }
        if (a.steps.len > 0) return alter.steps(d, a.steps);
        if (a.action == .add_column) {
            const def = a.action.add_column.def;
            for (def.constraints) |cc| switch (cc.kind) {
                .generated => return d.failState(def.name.pos, .of("0A000"), "adding a generated column is not supported", .{}),
                .default => |e| try ddlcheck.addDefault(d, def, e),
                else => {},
            };
        }
        switch (a.action) {
            .add_column => |ac| if (alter.variableDefault(ac.def)) return alter.addColumn(d, a, tab),
            .alter_column => |ac| return alter.alterColumn(d, tab, ac),
            .add_constraint => |tc| {
                if (tc.kind == .foreign_key) try matview.refuseReference(d, tc.kind.foreign_key.ref.table.text);
                return alter.addConstraint(d, tab, tc);
            },
            .drop_constraint => |dc| return alter.dropConstraint(d, tab, dc.name, dc.if_exists, dc.cascade),
            .owner_to => {
                _ = build.getVdbe(p);
                return;
            },
            .drop_column => |dc| if (try depend.dropColumn(d, tab, dc.name, dc.cascade)) return,
            else => {},
        }
        var x = a.*;
        if (x.action == .add_column) try naming.addColumn(d, tab, &x.action.add_column.def);
        try d.l.alterTable(&x);
        // Of a table of a schema the names are not the table's (`to` is
        // the whole name).
        switch (a.action) {
            .rename_to => |to| if (tab.isOrdinary()) try naming.keep(d, tab, null, to.text),
            .rename_column => |rc| if (tab.isOrdinary()) try naming.keep(d, tab, rc.old.text, rc.new.text),
            .add_column => for (x.action.add_column.def.constraints) |cc| if (cc.kind == .not_null) if (cc.name) |z| {
                catalog.codeSet(p, catalog.schemaName(p.db, tab), tab.name, "", try dconstraint.key(p.arena, .not_null, &.{x.action.add_column.def.name.text}), z);
            },
            else => {},
        }
    }

    /// ALTER TABLE of a view, an index or a sequence
    /// (ATSimplePermissions()).
    fn alterOther(d: *Ddl, a: *const tree.AlterTable, kind: tree.ObjectKind) Error {
        const what: []const u8 = switch (a.action) {
            .add_column => "ADD COLUMN",
            .drop_column => "DROP COLUMN",
            .add_constraint => "ADD CONSTRAINT",
            .drop_constraint => "DROP CONSTRAINT",
            .alter_column => |ac| switch (ac.op) {
                .set_default, .drop_default => if (kind == .view) "" else "ALTER COLUMN ... SET DEFAULT",
                .set_not_null => "ALTER COLUMN ... SET NOT NULL",
                .drop_not_null => "ALTER COLUMN ... DROP NOT NULL",
                .set_type => "ALTER COLUMN ... SET DATA TYPE",
                .add_identity => "",
            },
            .rename_to, .rename_column, .owner_to => "",
        };
        const name = a.name.name.text;
        if (what.len == 0) return d.failState(alter.nowhere, .of("0A000"), "this ALTER TABLE of {s} \"{s}\" is not supported", .{ @tagName(kind), shown(d.l.p.db, name) });
        return ddlcheck.notSupported(d, try std.fmt.allocPrint(d.l.p.arena, "ALTER action {s} cannot be performed on relation", .{what}), name, kind);
    }

    fn drop(d: *Ddl, x: *const tree.Drop) Error!void {
        const p = d.l.p;
        // Each name checked; a missing one of IF EXISTS left out.
        var names: std.ArrayList(tree.QName) = .empty;
        var roots: std.ArrayList(depend.Object) = .empty;
        var i_db: usize = 0;
        for (0..x.others.len + 1) |i| {
            const q = if (i == 0) x.name else x.others[i - 1];
            const name = q.name.text;
            try matview.refuseDrop(d, x.kind, q);
            const db: ?[]const u8 = if (q.schema) |s| s.text else null;
            if (db) |s| if (build.findDbName(p.db, s) == null) {
                notice(p, "00000", "schema \"{s}\" does not exist, skipping", .{s});
                continue;
            };
            const found = kindOf(p, name, db);
            const tab = build.findTable(p.db, name, db);
            if (found != x.kind and found != null and !(tab != null and tab.?.isVirtual())) return d.wrongKind(x.kind, found.?, name);
            if (found == null) {
                if (!x.if_exists) return d.failState(q.name.pos, if (x.kind == .table or x.kind == .view or x.kind == .sequence) .of("42P01") else .of("42704"), "{s} \"{s}\" does not exist", .{ @tagName(x.kind), shown(p.db, name) });
                notice(p, "00000", "{s} \"{s}\" does not exist, skipping", .{ @tagName(x.kind), bare(p.db, name) });
                // (SQLite's IF EXISTS drops nothing.)
                if (x.kind != .table and x.kind != .view) continue;
            }
            // One given twice is dropped once.
            const twice = for (names.items) |y| {
                const other: []const u8 = if (y.schema) |s| s.text else if (build.findTable(p.db, y.name.text, null)) |t| catalog.schemaName(p.db, t) else "main";
                if (std.mem.eql(u8, y.name.text, name) and std.mem.eql(u8, other, db orelse if (tab) |t| catalog.schemaName(p.db, t) else "main")) break true;
            } else false;
            if (twice) continue;
            try names.append(p.arena, q);
            switch (x.kind) {
                .table, .view => {
                    // Several tables of an auto-vacuum database: dropping one
                    // may move the root pages of the next (SQLite drops one
                    // table a statement).
                    if (x.others.len > 0) if (build.findDbName(p.db, db orelse "main")) |di| if (p.db.dbs.items[di].bt) |bt| if (@backingInt(bt.getAutoVacuum()) != 0) {
                        return d.failState(q.name.pos, .of("0A000"), "dropping several tables of an auto-vacuum database in one statement is not supported", .{});
                    };
                    if (tab) |t| if (!t.isVirtual()) {
                        i_db = catalog.schemaIndex(p, catalog.schemaName(p.db, t)) orelse return error.Failed;
                        try roots.append(p.arena, if (t.isView()) .{ .view = t } else .{ .table = t });
                    };
                },
                .sequence => {
                    if (try depend.identityOf(d, name)) |o| return d.required(.{ .sequence = name }, o, null);
                    try roots.append(p.arena, .{ .sequence = name });
                },
                .index => if (build.findIndex(p.db, name, db) == null or pgcatalog.indexIsConstraint(catalog.metaOf(p.db, build.findIndex(p.db, name, db).?.table) catch null, build.findIndex(p.db, name, db).?.table, build.findIndex(p.db, name, db).?)) {
                    const t = try naming.keyTable(p, db orelse "main", name) orelse return error.Failed;
                    return d.required(null, .{ .key = .{ .tab = t, .cols = &.{}, .primary = false, .name = Violation.bare(name) } }, name);
                },
            }
        }
        if (names.items.len == 0) return;
        if (roots.items.len > 0) if (try depend.drop(d, i_db, roots.items, x.cascade)) return;
        var all = x.*;
        all.name = names.items[0];
        all.others = names.items[1..];
        try d.l.drop(&all);
        // A serial column's sequence, which was still its own.
        if (x.kind == .sequence) for (names.items) |q| {
            const in = sequence.schemaOf(q.name.text);
            if (!catalog.exists(p.db, in)) continue;
            catalog.codeExecFmt(p, in, "DELETE FROM %Q.xq_catalog WHERE key='" ++ catalog.Key.identity ++ "' AND value=%Q", &.{ .{ .str = in }, .{ .str = q.name.text } });
        };
    }

    /// DROP of a relation of another kind (DropErrorMsgWrongType()).
    fn wrongKind(d: *Ddl, want: tree.ObjectKind, is: tree.ObjectKind, name: []const u8) Error {
        const a = d.l.p.arena;
        return d.l.failFields(alter.nowhere, .of("42809"), .{
            .message = try std.fmt.allocPrint(a, "\"{s}\" is not {s}", .{ shown(d.l.p.db, name), article(want) }),
            .hint = try std.fmt.allocPrint(a, "Use DROP {s} to remove {s}.", .{ switch (is) {
                .table => "TABLE",
                .view => "VIEW",
                .index => "INDEX",
                .sequence => "SEQUENCE",
            }, article(is) }),
        });
    }

    /// DROP of what `by`, an identity column or a key (whose index is
    /// `index`), is made with.
    fn required(d: *Ddl, what: ?depend.Object, by: depend.Object, index: ?[]const u8) Error {
        const a = d.l.p.arena;
        const it = if (what) |o| try o.print(d) else try std.fmt.allocPrint(a, "index {s}", .{try depend.relName(d, "main", index.?)});
        const name = try by.print(d);
        return d.l.failFields(alter.nowhere, .of("2BP01"), .{
            .message = try std.fmt.allocPrint(a, "cannot drop {s} because {s} requires it", .{ it, name }),
            .hint = try std.fmt.allocPrint(a, "You can drop {s} instead.", .{name}),
        });
    }
};

fn article(k: tree.ObjectKind) []const u8 {
    return switch (k) {
        .table => "a table",
        .view => "a view",
        .index => "an index",
        .sequence => "a sequence",
    };
}

/// What relation `name` is, in database `db` (null: the first that has
/// it).
pub fn kindOf(p: *Parse, name: []const u8, db: ?[]const u8) ?tree.ObjectKind {
    if (build.findTable(p.db, name, db)) |t| return if (t.isView()) .view else .table;
    if (build.findIndex(p.db, name, db) != null) return .index;
    if (db == null or std.mem.eql(u8, db.?, sequence.schemaOf(name))) if (sequenceExists(p.db, name)) return .sequence;
    if ((naming.keyTable(p, db orelse "main", name) catch null) != null) return .index;
    return null;
}

/// PostgreSQL's NOTICE of statement `p` (util.notice()), which has a
/// program even when it does nothing else, so that it reports the notice
/// when it runs.
pub fn notice(p: *Parse, state: *const [5]u8, comptime fmt: []const u8, args: anytype) void {
    @import("../../sql/util.zig").noticeFmt(p, state, fmt, args);
    _ = build.getVdbe(p);
}

/// shown(), and the bare name of a name not on search_path (the parser's
/// pg_temp.<name> that names nothing).
fn bare(db: *int.Sqlite3, name: []const u8) []const u8 {
    if (catalog.schemas.split(name)) |s| if (std.mem.eql(u8, s.schema, "pg_temp")) return s.name;
    return shown(db, name);
}

/// What is of the name of a relation that CREATE makes: none, one of the
/// kind it makes (`.made`: a table for CREATE TABLE), or another relation
/// or a sequence (`.other`), as PostgreSQL's relations share one namespace.
const Existing = enum { none, made, other };

/// The kind of relation a CREATE makes.
const Made = enum { table, index, sequence };

fn existing(p: *Parse, full: []const u8, schema: []const u8, kind: Made) error{OutOfMemory}!Existing {
    const db = p.db;
    // (A temporary sequence's name says so: sequence.temp_prefix.)
    const temp = std.mem.eql(u8, schema, "temp");
    const name = if (temp) sequence.shortName(full) else full;
    const seq = if (temp) try std.mem.concat(p.arena, u8, &.{ sequence.temp_prefix, name }) else full;
    const table = build.findTable(db, name, schema) != null;
    const index = !table and build.findIndex(db, name, schema) != null;
    const made = switch (kind) {
        .table => table,
        .index => index,
        .sequence => false,
    };
    if (made) return .made;
    return if (table or index or sequenceExists(db, seq) or try naming.isKey(p, schema, name)) .other else .none;
}

/// existing() for CREATE ... IF NOT EXISTS, with PostgreSQL's NOTICE when
/// the name is taken. A relation of the kind made is left to the lowered
/// statement, which skips it (SQLite's IF NOT EXISTS); on `.other` there
/// is nothing to make.
fn skipExisting(p: *Parse, name: []const u8, schema: []const u8, kind: Made) error{OutOfMemory}!Existing {
    const found = try existing(p, name, schema, kind);
    if (found != .none) notice(p, "42P07", "relation \"{s}\" already exists, skipping", .{shown(p.db, name)});
    return found;
}

pub fn relationExists(db: *int.Sqlite3, name: []const u8, schema: []const u8) bool {
    if (build.findTable(db, name, schema) != null) return true;
    const i = build.findDbName(db, schema) orelse return false;
    return db.dbs.items[i].schema.idx_hash.get(name) != null;
}

/// Whether sequence `name` exists (a query of xq_sequence, now).
pub fn sequenceExists(db: *int.Sqlite3, name: []const u8) bool {
    const in = sequence.schemaOf(name);
    if (!sequence.exists(db, in)) return false;
    var q = catalog.Query.initFmt(db, "SELECT 1 FROM %Q.xq_sequence WHERE name=?1", &.{.{ .str = in }}) catch return false;
    defer q.deinit();
    q.bindText(1, name) catch return false;
    return q.step() catch false;
}

/// The name PostgreSQL shows for SQLite name `name`: without its schema
/// if it is an object of a schema of CREATE SCHEMA ("s.t" is t).
pub fn shown(db: *int.Sqlite3, name: []const u8) []const u8 {
    const s = catalog.schemas.split(name) orelse return name;
    if (name.ptr != sequence.shortName(name).ptr) return sequence.shortName(name);
    return if (catalog.schemas.exists(db, s.schema) catch false) s.name else name;
}

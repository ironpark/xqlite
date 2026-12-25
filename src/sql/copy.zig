//! PostgreSQL's COPY between a table (or a query) and the client: what a
//! compiled COPY is (Stmt.copy()), for the protocol that carries its data.
//!
//! The statement itself is the query whose rows go out (COPY ... TO
//! STDOUT), or an INSERT of one row whose parameters are the fields of a
//! line (COPY ... FROM STDIN), run once for each line. The protocol reads
//! and writes the lines as `Copy` says (src/server/pg/copy.zig).

pub const Copy = struct {
    /// COPY ... FROM STDIN, else TO STDOUT.
    from: bool,
    format: Format = .text,
    delimiter: u8 = '\t',
    /// CSV's quote, and what stands before one inside a quoted value.
    quote: u8 = '"',
    escape: u8 = '"',
    /// The text of a NULL.
    null_text: []const u8 = "\\N",
    header: Header = .none,
    /// The table, for the CONTEXT of errors; "" for a query.
    relation: []const u8 = "",
    /// The columns copied, in order; none for a query, whose columns are
    /// the statement's.
    columns: []const Column = &.{},
    /// FORCE_QUOTE: every column, or these.
    force_quote_all: bool = false,
    force_quote: []const []const u8 = &.{},

    pub const Format = enum { text, csv, binary };
    /// `match`: the names of the header line must be the columns'.
    pub const Header = enum { none, line, match };

    pub const Column = struct {
        name: []const u8,
        force_not_null: bool = false,
        force_null: bool = false,
    };

    /// A copy in memory of `a`.
    pub fn dupe(c: *const Copy, a: @import("std").mem.Allocator) error{OutOfMemory}!*const Copy {
        const out = try a.create(Copy);
        out.* = c.*;
        out.null_text = try a.dupe(u8, c.null_text);
        out.relation = try a.dupe(u8, c.relation);
        const cols = try a.alloc(Column, c.columns.len);
        for (cols, c.columns) |*x, y| {
            x.* = y;
            x.name = try a.dupe(u8, y.name);
        }
        out.columns = cols;
        const force = try a.alloc([]const u8, c.force_quote.len);
        for (force, c.force_quote) |*x, y| x.* = try a.dupe(u8, y);
        out.force_quote = force;
        return out;
    }
};

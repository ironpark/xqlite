//! A TCP server for one wire protocol: it accepts clients and runs each
//! on a task of its own, with a Session on the server's database.
//!
//! `Protocol` is the protocol's state, shared by its connections, with
//!
//!     pub fn serve(p: *Protocol, conn: *Connection) !void
//!
//! which speaks the protocol to one client until it leaves: the
//! handshake, Connection.openSession() in the client's dialect, then the
//! client's requests. The server closes the session and the socket when
//! serve() returns; an error it returns ends the connection, and is
//! logged.
//!
//! run() accepts until it is canceled (the caller runs it with
//! `io.concurrent()` and cancels the future), which cancels the
//! connections too. The tasks are those of the `Io` (a thread each with
//! `std.Io.Threaded`); a session's statements run on its task, so a slow
//! query holds only its own client.

const std = @import("std");
const xqlite = @import("xqlite");
const Session = @import("Session.zig");
const Registry = @import("Registry.zig");

const net = std.Io.net;
const log = std.log.scoped(.xqlite_server);

pub const Config = struct {
    address: net.IpAddress,
    /// The database file the sessions open. Each session opens it on its
    /// own (":memory:" would give each client a database of its own).
    path: []const u8,
    /// How the sessions open it; the dialect is the protocol's
    /// (Connection.openSession()). WAL lets readers run while one
    /// session writes, and the busy timeout makes a writer wait for
    /// another rather than fail at once. A client's SQL is confined to
    /// the database: it opens no other file.
    open: xqlite.OpenOptions = .{ .journal_mode = .wal, .busy_timeout_ms = 5000, .confined = true },
    /// The most sessions at a time: clients that logged in.
    max_connections: u32 = 64,
    /// How long a client may take to log in; past it, its connection is
    /// closed. Clients that have not logged in take no session, but are
    /// at most max_connections too (at least 16); more are closed at once.
    login_timeout_ms: u32 = 10_000,
    /// SO_REUSEADDR (and std's SO_REUSEPORT with it): a server restarted
    /// listens at once on its port, which the connections it closed hold
    /// in TIME_WAIT. Off by default: with SO_REUSEPORT a second server on
    /// the port would not fail but share the clients.
    reuse_address: bool = false,
};

/// What a protocol chooses of its sessions.
pub const SessionOptions = struct {
    dialect: xqlite.Dialect,
    abort_failed_transactions: bool = false,
    implicit_transactions: bool = false,
};

/// The connections of clients that have not logged in: how many there may
/// be, and since when each is there. Thread-safe.
const Logins = struct {
    io: std.Io,
    max: u32,
    timeout: std.Io.Duration,
    mutex: std.Io.Mutex = .init,
    /// The connections accepted and not logged in, those whose task has
    /// not started yet included.
    count: u32 = 0,
    /// Connection.login_node, the oldest first.
    list: std.DoublyLinkedList = .{},

    /// Count a connection accepted; false if there are `max` already.
    fn admit(l: *Logins) bool {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        if (l.count >= l.max) return false;
        l.count += 1;
        return true;
    }

    /// Undo admit(), for a connection without a task.
    fn withdraw(l: *Logins) void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        l.count -= 1;
    }

    /// The task of an admitted connection started.
    fn begin(l: *Logins, c: *Connection) void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        c.login_deadline = std.Io.Timestamp.now(l.io, .awake).addDuration(l.timeout);
        l.list.append(&c.login_node);
    }

    /// The client of `c` logged in, or is gone.
    fn end(l: *Logins, c: *Connection) void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        if (c.login_deadline == null) return;
        c.login_deadline = null;
        l.list.remove(&c.login_node);
        l.count -= 1;
    }

    /// Shut down the connections past their deadline, until canceled:
    /// their next read or write fails, and their tasks end.
    fn expire(l: *Logins) std.Io.Cancelable!void {
        const ms = @divTrunc(l.timeout.toMilliseconds(), 4);
        while (true) {
            try l.io.sleep(.fromMilliseconds(@max(ms, 10)), .awake);
            l.mutex.lockUncancelable(l.io);
            defer l.mutex.unlock(l.io);
            const now = std.Io.Timestamp.now(l.io, .awake);
            var it = l.list.first;
            while (it) |node| : (it = node.next) {
                const c: *Connection = @alignCast(@fieldParentPtr("login_node", node));
                if (c.login_deadline.?.nanoseconds > now.nanoseconds) break;
                // Under the lock: the socket is closed after end().
                c.stream.shutdown(l.io, .both) catch {};
            }
        }
    }
};

/// One client.
pub const Connection = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    config: *const Config,
    registry: *Registry,
    logins: *Logins,
    stream: net.Stream,
    reader: net.Stream.Reader,
    writer: net.Stream.Writer,
    /// The connection's id, its session's when it has one.
    id: u32,
    /// In Logins.list while the client has not logged in; else null.
    login_deadline: ?std.Io.Timestamp = null,
    login_node: std.DoublyLinkedList.Node = .{},
    /// The session, once openSession() made it, and its ticket.
    session: ?struct { s: Session, ticket: Registry.Ticket } = null,
    read_buf: [16 * 1024]u8 = undefined,
    write_buf: [16 * 1024]u8 = undefined,

    /// The bytes from the client.
    pub fn in(c: *Connection) *std.Io.Reader {
        return &c.reader.interface;
    }

    /// The bytes to the client (flush to send them).
    pub fn out(c: *Connection) *std.Io.Writer {
        return &c.writer.interface;
    }

    /// Open the session of this client, which has logged in, on the
    /// server's database, and register it (`ticket`).
    /// error.TooManySessions past the server's max_connections; the
    /// engine's errors when the database cannot be opened.
    pub fn openSession(c: *Connection, options: SessionOptions) !*Session {
        std.debug.assert(c.session == null);
        c.logins.end(c);
        var open = c.config.open;
        open.dialect = options.dialect;
        // Opened before c.session is set: a `try` inside the initializer
        // of an optional can leave it non-null when it fails.
        const s = try Session.open(c.gpa, c.io, c.config.path, .{
            .open = open,
            .abort_failed_transactions = options.abort_failed_transactions,
            .implicit_transactions = options.implicit_transactions,
        });
        c.session = .{ .s = s, .ticket = undefined };
        const held = &c.session.?;
        errdefer {
            held.s.close();
            c.session = null;
        }
        held.ticket = try c.registry.add(c.id, &held.s);
        return &held.s;
    }

    /// The ticket of the session (openSession() made it).
    pub fn ticket(c: *const Connection) Registry.Ticket {
        return c.session.?.ticket;
    }

    fn close(c: *Connection) void {
        c.logins.end(c);
        if (c.session) |*held| {
            c.registry.remove(held.ticket.id);
            held.s.close();
            c.session = null;
        }
        c.stream.close(c.io);
    }
};

pub fn Server(comptime Protocol: type) type {
    return struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        config: Config,
        protocol: *Protocol,
        registry: Registry,
        logins: Logins,
        listener: net.Server,
        connections: std.Io.Group = .init,

        const Self = @This();

        /// Listen on `config.address` (port 0 picks a free one: see
        /// address()).
        pub fn init(io: std.Io, gpa: std.mem.Allocator, protocol: *Protocol, config: Config) !Self {
            return .{
                .io = io,
                .gpa = gpa,
                .config = config,
                .protocol = protocol,
                .registry = .init(io, gpa, config.max_connections),
                .logins = .{ .io = io, .max = @max(config.max_connections, 16), .timeout = .fromMilliseconds(config.login_timeout_ms) },
                .listener = try config.address.listen(io, .{ .reuse_address = config.reuse_address }),
            };
        }

        /// Call after run() returned.
        pub fn deinit(s: *Self) void {
            s.listener.deinit(s.io);
            s.registry.deinit();
            s.* = undefined;
        }

        /// The address listened on, with its port.
        pub fn address(s: *const Self) net.IpAddress {
            return s.listener.socket.address;
        }

        /// Accept clients until canceled; then cancel the connections and
        /// wait for them.
        pub fn run(s: *Self) std.Io.Cancelable!void {
            defer s.connections.cancel(s.io);
            s.connections.concurrent(s.io, Logins.expire, .{&s.logins}) catch |err|
                log.warn("no task for the login timeout: {t}", .{err});
            while (true) {
                const stream = s.listener.accept(s.io) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => {
                        log.warn("accept: {t}", .{err});
                        // Out of descriptors and the like: wait for a
                        // connection to end.
                        try s.io.sleep(.fromMilliseconds(10), .awake);
                        continue;
                    },
                };
                if (!s.logins.admit()) {
                    log.info("too many clients that have not logged in", .{});
                    stream.close(s.io);
                    continue;
                }
                s.connections.concurrent(s.io, serveOne, .{ s, stream }) catch |err| {
                    s.logins.withdraw();
                    log.warn("no task for a connection: {t}", .{err});
                    stream.close(s.io);
                };
            }
        }

        fn serveOne(s: *Self, stream: net.Stream) void {
            var c: Connection = .{
                .io = s.io,
                .gpa = s.gpa,
                .config = &s.config,
                .registry = &s.registry,
                .logins = &s.logins,
                .id = s.registry.newId(),
                .stream = stream,
                .reader = undefined,
                .writer = undefined,
            };
            c.reader = stream.reader(s.io, &c.read_buf);
            c.writer = stream.writer(s.io, &c.write_buf);
            s.logins.begin(&c);
            defer c.close();
            s.protocol.serve(&c) catch |err| switch (@as(anyerror, err)) {
                // The client left, or the server stops: nothing to tell.
                error.EndOfStream, error.ReadFailed, error.WriteFailed, error.Canceled => {},
                else => log.info("connection {d}: {t}", .{ if (c.session) |h| h.ticket.id else 0, err }),
            };
        }
    };
}

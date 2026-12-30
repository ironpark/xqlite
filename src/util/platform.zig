//! The few things the engine asks of the platform outside the VFS: the
//! clock, the environment, the local time zone and 64-bit atomics. Each is
//! a comptime choice of the target, so a native build compiles to what it
//! did before (the C library), and WebAssembly gets what it has:
//!
//! - wasm32-wasi links wasi-libc, which has clock_gettime(), getenv() and
//!   localtime_r() (always UTC: WASI has no time zones).
//! - wasm32-freestanding has no C library: the clock is the host's
//!   (`xq_host_now_ms`, an import of module "env"), there is no
//!   environment, and local time is UTC.
//! - wasm32 cannot do 64-bit atomic operations without the atomics
//!   feature; single-threaded builds use plain loads and stores.

const std = @import("std");
const builtin = @import("builtin");

/// A WebAssembly target (wasm32 or wasm64).
pub const is_wasm = builtin.cpu.arch.isWasm();
/// No operating system and no C library: wasm32-freestanding, a browser
/// or another embedder supplies the host functions (src/wasm.zig).
pub const freestanding = builtin.os.tag == .freestanding;
/// Whether the C library is linked (the clock, the environment, localtime_r()).
pub const has_libc = builtin.link_libc;

/// The host's clock, milliseconds since 1970-01-01 UTC (Date.now() in
/// JavaScript). Only freestanding builds import it.
extern "env" fn xq_host_now_ms() f64;

/// The current time, as seconds and nanoseconds since 1970-01-01 UTC
/// (clock_gettime(CLOCK_REALTIME)).
pub fn now() struct { sec: i64, nsec: i64 } {
    if (has_libc) {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &ts);
        return .{ .sec = @intCast(ts.sec), .nsec = @intCast(ts.nsec) };
    }
    if (freestanding) {
        const ms: i64 = @intFromFloat(@floor(xq_host_now_ms()));
        return .{ .sec = @divFloor(ms, 1000), .nsec = @mod(ms, 1000) * std.time.ns_per_ms };
    }
    @compileError("xqlite: no clock on this target without the C library");
}

/// A clock that only goes on, in microseconds from any start
/// (clock_gettime(CLOCK_MONOTONIC); the host's time if freestanding).
pub fn monotonicUs() i64 {
    if (has_libc) {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, @intCast(ts.sec)) * std.time.us_per_s + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_us);
    }
    const t = now();
    return t.sec * std.time.us_per_s + @divTrunc(t.nsec, std.time.ns_per_us);
}

/// getenv(): null where there is no environment (freestanding).
pub fn getenv(name: [*:0]const u8) ?[*:0]const u8 {
    if (has_libc) return std.c.getenv(name);
    return null;
}

/// Whether the system may have files the engine reads besides databases
/// (the time zones of /usr/share/zoneinfo).
const has_files = has_libc and !is_wasm and builtin.os.tag != .windows;

/// The bytes of the file `path` (at most `max` of them), in `gpa`; null
/// if there is none, or it cannot be read, or is larger, and on a target
/// without such files.
pub fn readFile(gpa: std.mem.Allocator, path: [*:0]const u8, max: usize) error{OutOfMemory}!?[]u8 {
    if (!has_files) return null;
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (true) {
        try out.ensureUnusedCapacity(gpa, 4096);
        const room = out.unusedCapacitySlice();
        const n = std.c.read(fd, room.ptr, room.len);
        // (A directory opens, and is not read.)
        if (n < 0 or out.items.len + @as(usize, @intCast(n)) > max) {
            out.deinit(gpa);
            return null;
        }
        if (n == 0) return try out.toOwnedSlice(gpa);
        out.items.len += @intCast(n);
    }
}

/// Whether `std.atomic.Value(T)` works on this target: wasm32 has no
/// 64-bit atomics unless built with the atomics feature.
fn hasAtomic(comptime T: type) bool {
    return !(is_wasm and @bitSizeOf(T) > @bitSizeOf(usize) and builtin.single_threaded);
}

/// `std.atomic.Value(T)`, or, where the target cannot do atomic
/// operations on `T` and the build is single-threaded, a plain variable
/// with the same methods.
pub fn Atomic(comptime T: type) type {
    if (hasAtomic(T)) return std.atomic.Value(T);
    return struct {
        raw: T,

        const Self = @This();

        pub fn init(v: T) Self {
            return .{ .raw = v };
        }

        pub fn load(self: *const Self, comptime _: std.builtin.AtomicOrder) T {
            return self.raw;
        }

        pub fn store(self: *Self, v: T, comptime _: std.builtin.AtomicOrder) void {
            self.raw = v;
        }
    };
}

test Atomic {
    var a: Atomic(i64) = .init(5);
    a.store(7, .monotonic);
    try std.testing.expectEqual(7, a.load(.monotonic));
}

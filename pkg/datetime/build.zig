//! The proleptic Gregorian calendar and PostgreSQL's interval (months,
//! days, microseconds) with its BLOB, as a package of its own: the
//! module `datetime` (src/root.zig) and its tests. It depends on
//! nothing but std.
//!
//! The root build (../../build.zig) takes it as a path dependency, once
//! per target, with `target` and `optimize` as arguments. `optimize`
//! only picks the optimization mode of the tests here. `zig build test`
//! in this directory runs the tests alone, `zig build tzdata -- DIR`
//! renews the time zones in src/tzdata.bin.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this text") orelse &.{};

    const module = b.addModule("datetime", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = test_filters,
    });
    b.step("test", "Run the datetime tests").dependOn(&b.addRunArtifact(tests).step);

    // src/tzdata.bin, from a zoneinfo directory (`-- DIR [VERSION]`).
    const gen = b.addExecutable(.{
        .name = "tzdata",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tzdata.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "datetime", .module = module }},
        }),
    });
    const run = b.addRunArtifact(gen);
    run.addFileArg(b.path("src/tzdata.bin"));
    run.addPassthruArgs();
    run.has_side_effects = true;
    b.step("tzdata", "Write src/tzdata.bin from a zoneinfo directory (-- DIR [VERSION])").dependOn(&run.step);
}

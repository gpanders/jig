const std = @import("std");

/// Test roots: each file runs its own tests and the tests of the modules it imports.
const test_roots = [_][]const u8{
    "src/tools.zig",
    "src/agent.zig",
    "src/editor.zig",
    "src/transcript.zig",
    "src/render.zig",
    "src/providers.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });

    const test_step = b.step("test", "Run tests");
    for (test_roots) |root| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(root),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "vaxis", .module = vaxis.module("vaxis") }},
            }),
        });
        const run_tests = b.addRunArtifact(tests);
        test_step.dependOn(&run_tests.step);
    }
}

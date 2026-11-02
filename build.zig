const std = @import("std");

/// Test roots: each file runs its own tests and the tests of the files it references.
const test_roots = [_][]const u8{
    "src/tools.zig",
    "src/agent.zig",
    "src/editor.zig",
    "src/transcript.zig",
    "src/view.zig",
    "src/tui.zig",
    "src/mailbox.zig",
    "src/abort.zig",
    "src/main.zig",
    "src/providers.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const vaxis_module = vaxis.module("vaxis");

    const exe = b.addExecutable(.{
        .name = "rav",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "vaxis", .module = vaxis_module }},
        }),
    });
    b.installArtifact(exe);

    const test_step = b.step("test", "Run tests");
    for (test_roots) |root| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(root),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "vaxis", .module = vaxis_module }},
            }),
        });
        const run_tests = b.addRunArtifact(tests);
        test_step.dependOn(&run_tests.step);
    }
}

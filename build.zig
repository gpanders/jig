const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tools_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_tools_tests = b.addRunArtifact(tools_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tools_tests.step);
}

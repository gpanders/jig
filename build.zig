const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this text") orelse &.{};

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "vaxis", .module = vaxis.module("vaxis") }},
    });

    const lua = b.dependency("lua", .{});
    const lua_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    lua_module.addCSourceFiles(.{
        .root = lua.path("lua-5.5.1/src"),
        .files = &lua_sources,
        // No LUA_USE_DLOPEN: jig does not load C modules.
        .flags = &.{ "-std=c99", "-DLUA_USE_POSIX" },
    });
    const lua_library = b.addLibrary(.{ .name = "lua", .root_module = lua_module });
    const lua_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/lua.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lua_headers.addIncludePath(lua.path("lua-5.5.1/src"));
    root_module.addImport("lua_c", lua_headers.createModule());
    root_module.linkLibrary(lua_library);

    const exe = b.addExecutable(.{ .name = "jig", .root_module = root_module });
    b.installArtifact(exe);
    // For the Lua language server, which reads init.lua with these definitions.
    b.installFile("src/jig.lua", "share/jig/types/jig.lua");

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run jig").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = root_module, .filters = test_filters });
    const test_step = b.step("test", "Run tests");
    const run_tests = b.addRunArtifact(tests);
    // Some tests start the installed jig as a child process.
    run_tests.step.dependOn(b.getInstallStep());
    run_tests.setCwd(b.path("."));
    run_tests.setEnvironmentVariable("JIG_EXE", "zig-out/bin/jig");
    test_step.dependOn(&run_tests.step);
}

/// The Lua library without the `lua` and `luac` programs.
const lua_sources = [_][]const u8{
    "lapi.c",    "lauxlib.c",  "lbaselib.c", "lcode.c",    "lcorolib.c", "lctype.c",
    "ldblib.c",  "ldebug.c",   "ldo.c",      "ldump.c",    "lfunc.c",    "lgc.c",
    "linit.c",   "liolib.c",   "llex.c",     "lmathlib.c", "lmem.c",     "loadlib.c",
    "lobject.c", "lopcodes.c", "loslib.c",   "lparser.c",  "lstate.c",   "lstring.c",
    "lstrlib.c", "ltable.c",   "ltablib.c",  "ltm.c",      "lundump.c",  "lutf8lib.c",
    "lvm.c",     "lzio.c",
};

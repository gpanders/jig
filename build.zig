const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only the tests whose names contain this text",
    ) orelse &.{};
    const trace = b.option(bool, "trace", "Emit signposts for Instruments (macOS)") orelse false;

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "vaxis", .module = vaxis.module("vaxis") }},
    });
    // The tests also know where the installed jig is, which they start as a child process.
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "vaxis", .module = vaxis.module("vaxis") }},
    });

    const lua = b.dependency("lua", .{});
    const lua_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    lua_module.addCSourceFiles(.{
        .root = lua.path("src"),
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
    lua_headers.addIncludePath(lua.path("src"));
    const build_options = b.addOptions();
    build_options.addOption(bool, "trace", trace);
    const build_options_mod = build_options.createModule();
    const lua_c_mod = lua_headers.createModule();
    for ([_]*std.Build.Module{ root_module, test_module }) |module| {
        module.addImport("build_options", build_options_mod);
        module.addImport("lua_c", lua_c_mod);
        module.linkLibrary(lua_library);
    }

    const exe = b.addExecutable(.{ .name = "jig", .root_module = root_module });
    // A copy of jig runs outside the sandbox as a shim, so dyld must not load
    // what a sandboxed caller names in DYLD_* variables: the hardened runtime.
    if (b.graph.host.result.os.tag.isDarwin() and target.result.os.tag.isDarwin()) {
        const files = b.addWriteFiles();
        const entitlements = files.add("entitlements.plist", if (optimize == .debug)
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            \\<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>
            \\
        else
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            \\<plist version="1.0"><dict/></plist>
            \\
        );
        const sign = b.addSystemCommand(
            &.{
                "/bin/sh",
                "-c",
                "cp \"$1\" \"$3\" && out=$(/usr/bin/codesign --force --sign - --options runtime --entitlements \"$2\" \"$3\" 2>&1) || { echo \"$out\" >&2; exit 1; }",
                "sign",
            },
        );
        sign.addFileArg(exe.getEmittedBin());
        sign.addFileArg(entitlements);
        const signed = sign.addOutputFileArg("jig");
        b.getInstallStep().dependOn(&b.addInstallBinFile(signed, "jig").step);
    } else {
        b.installArtifact(exe);
    }
    // For the Lua language server, which reads init.lua with these definitions.
    b.installFile("src/jig.lua", "share/jig/types/jig.lua");
    b.installFile("src/tui/options.lua", "share/jig/types/tui.lua");
    // The docs that jig names in its system prompt and that `jig docs` searches.
    b.installDirectory(
        .{ .source_dir = b.path("docs"), .install_dir = .prefix, .install_subdir = "share/jig/doc" },
    );
    b.installDirectory(
        .{ .source_dir = b.path("examples"), .install_dir = .prefix, .install_subdir = "share/jig/doc/examples" },
    );

    const jig: std.Build.LazyPath = .{ .relative = .{ .base = .install_bin, .sub_path = "jig" } };
    const run = b.addRunFile(jig);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run jig").dependOn(&run.step);

    const test_options = b.addOptions();
    test_options.addOptionPathUntracked("jig_exe", jig);
    test_module.addImport("test_options", test_options.createModule());
    const tests = b.addTest(.{ .root_module = test_module, .filters = test_filters });
    const test_step = b.step("test", "Run tests");
    const run_tests = b.addRunArtifact(tests);
    run_tests.step.dependOn(b.getInstallStep());
    run_tests.setCwd(b.path("."));
    // Tests read the docs and the examples, so a change to them runs the tests again.
    for ([_][]const u8{ "docs", "examples" }) |dir| {
        addFileInputs(b, run_tests, dir);
    }
    test_step.dependOn(&run_tests.step);

    const unit_step = b.step("test-unit", "Run unit tests without building jig");
    const run_unit = b.addRunArtifact(tests);
    run_unit.setEnvironmentVariable("JIG_SKIP_EXE_TESTS", "1");
    run_unit.setCwd(b.path("."));
    for ([_][]const u8{ "docs", "examples" }) |dir| {
        addFileInputs(b, run_unit, dir);
    }
    unit_step.dependOn(&run_unit.step);
}

/// Makes every file below `dir` an input of `run`.
fn addFileInputs(b: *std.Build, run: *std.Build.Step.Run, dir: []const u8) void {
    const io = b.graph.io;
    var root = b.root.root_dir.handle.openDir(
        io,
        b.pathJoin(&.{ b.root.sub_path, dir }),
        .{ .iterate = true },
    ) catch return;
    defer root.close(io);
    var walker = root.walk(b.allocator) catch @panic("out of memory");
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        run.addFileInput(b.path(b.pathJoin(&.{ dir, entry.path })));
    }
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

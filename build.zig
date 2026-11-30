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
    const single_cpu = b.option(bool, "single-cpu", "Run the tests on one CPU (Linux)") orelse false;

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
    const lua_library = addLua(b, lua, target, optimize);
    const lua_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/lua.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lua_headers.addIncludePath(lua.path("src"));

    const mbedtls_build = addMbedtls(b, target, optimize);

    const build_options = b.addOptions();
    build_options.addOption(bool, "trace", trace);
    const build_options_mod = build_options.createModule();
    const lua_c_mod = lua_headers.createModule();
    for ([_]*std.Build.Module{ root_module, test_module }) |module| {
        module.addImport("build_options", build_options_mod);
        module.addImport("lua_c", lua_c_mod);
        module.linkLibrary(lua_library);
        module.addImport("mbedtls_c", mbedtls_build.headers);
        module.linkLibrary(mbedtls_build.library);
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
                "cp \"$1\" \"$3\" && out=$(/usr/bin/codesign --force --sign - --options runtime --entitlements " ++
                    "\"$2\" \"$3\" 2>&1) || { echo \"$out\" >&2; exit 1; }",
                "sign",
            },
        );
        sign.addFileArg(exe.getEmittedBin());
        sign.addFileArg(entitlements);
        const signed = sign.addOutputFileArg2("jig", .{});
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

    const wrap = b.addExecutable(.{
        .name = "wrap",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/wrap.zig"),
            .target = b.graph.host,
        }),
    });
    const run_wrap = b.addRunArtifact(wrap);
    run_wrap.setCwd(b.path("."));
    run_wrap.addPassthruArgs();
    b.step("wrap", "Wrap long lines in the given Zig files and directories").dependOn(&run_wrap.step);

    const test_options = b.addOptions();
    test_options.addOptionPathUntracked("jig_exe", jig);
    test_module.addImport("test_options", test_options.createModule());
    const tests = b.addTest(.{ .root_module = test_module, .filters = test_filters });
    const test_step = b.step("test", "Run tests");
    const run_tests = if (single_cpu) pinned: {
        // One CPU makes thread scheduling deterministic enough to expose races.
        const taskset = b.addSystemCommand(&.{ "taskset", "-c", "0" });
        taskset.addArtifactArg2(tests, .{});
        break :pinned taskset;
    } else b.addRunArtifact(tests);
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

    // A benchmark build is a release build unless the caller chose an
    // optimization mode: a debug build measures the wrong thing.
    const chose_mode = b.user_input_options.get("optimize") != null or b.graph.release_mode != .off;
    const bench_optimize: std.builtin.Optimize = if (chose_mode) optimize else .fast;
    const bench_module = b.createModule(.{
        .root_source_file = b.path("bench.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{.{ .name = "vaxis", .module = vaxis.module("vaxis") }},
    });
    const bench_lua = if (bench_optimize == optimize) lua_library else addLua(b, lua, target, bench_optimize);
    const bench_mbedtls = if (bench_optimize == optimize) mbedtls_build else addMbedtls(b, target, bench_optimize);
    bench_module.addImport("build_options", build_options_mod);
    bench_module.addImport("lua_c", lua_c_mod);
    bench_module.linkLibrary(bench_lua);
    bench_module.addImport("mbedtls_c", bench_mbedtls.headers);
    bench_module.linkLibrary(bench_mbedtls.library);
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = bench_module });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.setCwd(b.path("."));
    if (b.option([]const u8, "filter", "Run only the benchmarks whose name holds this text")) |filter| {
        run_bench.addArgs(&.{ "--filter", filter });
    }
    run_bench.addPassthruArgs();
    b.step("bench", "Run the benchmarks").dependOn(&run_bench.step);
}

fn addLua(
    b: *std.Build,
    lua: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Step.Compile {
    const module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    module.addCSourceFiles(.{
        .root = lua.path("src"),
        .files = &lua_sources,
        // No LUA_USE_DLOPEN: jig does not load C modules.
        .flags = &.{ "-std=c99", "-DLUA_USE_POSIX" },
    });
    return b.addLibrary(.{ .name = "lua", .root_module = module });
}

/// Registers every file under `dir` as a `run` input and marks each directory
/// so configure re-runs when entries are added or removed.
fn addFileInputs(b: *std.Build, run: *std.Build.Step.Run, dir: []const u8) void {
    const io = b.graph.io;
    var root = b.root.root_dir.handle.openDir(
        io,
        b.pathJoin(&.{ b.root.sub_path, dir }),
        .{ .iterate = true },
    ) catch return;
    defer root.close(io);
    b.dependOnDirectoryContents(b.path(dir));
    var walker = root.walk(b.allocator) catch @panic("out of memory");
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        const path = b.path(b.pathJoin(&.{ dir, entry.path }));
        switch (entry.kind) {
            .directory => b.dependOnDirectoryContents(path),
            .file => run.addFileInput(path),
            else => {},
        }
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

// Workaround for Zig stdlib gaps: std.crypto.Certificate lacks P-521 verification.
// Remove mbedTLS once Zig adds P-521 (ziglang/zig#36185). A pluggable TLS
// transport on std.http.Client would let jig remove src/http.zig, while still
// keeping mbedTLS until Zig adds P-521.
fn addMbedtls(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) struct { library: *std.Build.Step.Compile, headers: *std.Build.Module } {
    const mbedtls = b.dependency("mbedtls", .{});
    const module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    module.addIncludePath(b.path("src"));
    module.addIncludePath(mbedtls.path("include"));
    module.addIncludePath(mbedtls.path("library"));
    if (target.result.os.tag == .freebsd) {
        module.addCMacro("__BSD_VISIBLE", "1");
    }
    const flags: []const []const u8 = &.{ "-std=c99", "-DMBEDTLS_USER_CONFIG_FILE=\"jig_mbedtls_config.h\"" };
    module.addCSourceFiles(.{ .root = mbedtls.path("library"), .files = &mbedtls_sources, .flags = flags });
    const library = b.addLibrary(.{ .name = "mbedtls", .root_module = module });
    const headers = b.addTranslateC(.{
        .root_source_file = b.path("src/mbedtls.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    headers.addIncludePath(b.path("src"));
    headers.addIncludePath(mbedtls.path("include"));
    headers.defineCMacroRaw("MBEDTLS_USER_CONFIG_FILE=\"jig_mbedtls_config.h\"");
    return .{ .library = library, .headers = headers.createModule() };
}

// Trimmed mbedTLS 3.6.6 sources for TLS 1.2/1.3, X.509 verification, and P-521.
const mbedtls_sources = [_][]const u8{
    "aes.c",
    "aesce.c",
    "aesni.c",
    "asn1parse.c",
    "asn1write.c",
    "base64.c",
    "bignum.c",
    "bignum_core.c",
    "bignum_mod.c",
    "bignum_mod_raw.c",
    "chacha20.c",
    "chachapoly.c",
    "cipher.c",
    "cipher_wrap.c",
    "constant_time.c",
    "ctr_drbg.c",
    "ecdh.c",
    "ecdsa.c",
    "ecp.c",
    "ecp_curves.c",
    "entropy.c",
    "entropy_poll.c",
    "gcm.c",
    "hkdf.c",
    "hmac_drbg.c",
    "md.c",
    "mps_reader.c",
    "oid.c",
    "pem.c",
    "pk.c",
    "pk_ecc.c",
    "pk_wrap.c",
    "pkparse.c",
    "platform.c",
    "platform_util.c",
    "poly1305.c",
    "psa_crypto.c",
    "psa_crypto_aead.c",
    "psa_crypto_cipher.c",
    "psa_crypto_client.c",
    "psa_crypto_driver_wrappers_no_static.c",
    "psa_crypto_ecp.c",
    "psa_crypto_hash.c",
    "psa_crypto_mac.c",
    "psa_crypto_random.c",
    "psa_crypto_rsa.c",
    "psa_crypto_slot_management.c",
    "psa_util.c",
    "rsa.c",
    "rsa_alt_helpers.c",
    "sha256.c",
    "sha512.c",
    "ssl_ciphersuites.c",
    "ssl_client.c",
    "ssl_msg.c",
    "ssl_tls.c",
    "ssl_tls12_client.c",
    "ssl_tls12_server.c",
    "ssl_tls13_client.c",
    "ssl_tls13_generic.c",
    "ssl_tls13_keys.c",
    "ssl_tls13_server.c",
    "threading.c",
    "x509.c",
    "x509_crt.c",
};

const std = @import("std");

const ziglint = @import("ziglint");

const workaround = @import("src/base/workaround.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only the tests whose names contain this text",
    ) orelse &.{};
    const trace = b.option(bool, "trace", "Emit signposts for Instruments (macOS)") orelse false;
    const fake_model = b.option(bool, "fake-model", "Offer the fake model (default: on in Debug)") orelse
        (optimize == .debug);
    const single_cpu = b.option(bool, "single-cpu", "Run the tests on one CPU (Linux)") orelse false;
    const tsan = b.option(bool, "tsan", "Build tests with ThreadSanitizer") orelse false;
    const fuzz = b.option(bool, "fuzz", "Build the tests for zig build test --fuzz") orelse false;
    const default_shards: usize = if (single_cpu or fuzz or test_filters.len > 0)
        1
    else
        @min(@max(std.Thread.getCpuCount() catch 4, 1), 8);
    const test_shards = @max(
        b.option(usize, "test-shards", "Number of parallel test shard processes") orelse default_shards,
        1,
    );

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const z2d = b.dependency("z2d", .{ .target = target, .optimize = optimize });
    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            .{ .name = "z2d", .module = z2d.module("z2d") },
        },
    });
    // The tests also know where the installed jig is, which they start as a child process.
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = tsan,
        .fuzz = if (fuzz) true else null,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            .{ .name = "z2d", .module = z2d.module("z2d") },
        },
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
    const ts_build = addTreeSitter(b, target, optimize);

    const protocol = addProtocol(b);
    const bundle_web_ui = b.option(bool, "web-ui", "Embed the bundled web UI, which needs Node.js") orelse true;
    const web_ui = if (bundle_web_ui) addWebUi(b, protocol) else noWebUi(b);

    const build_options = b.addOptions();
    build_options.addOption(bool, "trace", trace);
    build_options.addOption(bool, "fake_model", fake_model);
    const build_options_mod = build_options.createModule();
    const lua_c_mod = lua_headers.createModule();
    for ([_]*std.Build.Module{ root_module, test_module }) |module| {
        wireModule(module, build_options_mod, lua_c_mod, lua_library, mbedtls_build, ts_build);
        addWebUiImports(module, web_ui);
    }

    const exe = b.addExecutable(.{ .name = "jig", .root_module = root_module });
    // A copy of jig runs outside the sandbox as a shim, so dyld must not load
    // what a sandboxed caller names in DYLD_* variables: the hardened runtime.
    // Disable library validation so dlopen can load user-built grammar dylibs
    // while hardened runtime still ignores DYLD_*.
    if (b.graph.host.result.os.tag.isDarwin() and target.result.os.tag.isDarwin()) {
        const files = b.addWriteFiles();
        const task_allow = if (optimize == .debug)
            "<key>com.apple.security.get-task-allow</key><true/>\n"
        else
            "";
        const entitlements_xml = b.fmt(
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            \\<plist version="1.0"><dict>
            \\{s}<key>com.apple.security.cs.disable-library-validation</key><true/>
            \\</dict></plist>
            \\
        , .{task_allow});
        const entitlements = files.add("entitlements.plist", entitlements_xml);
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
    b.installFile("src/lua/jig.lua", "share/jig/types/jig.lua");
    b.installFile("src/tui/options.lua", "share/jig/types/tui.lua");
    // The docs that jig names in its system prompt and that `jig docs` searches.
    b.installDirectory(
        .{ .source_dir = b.path("docs"), .install_dir = .prefix, .install_subdir = "share/jig/doc" },
    );
    b.installDirectory(
        .{ .source_dir = b.path("examples"), .install_dir = .prefix, .install_subdir = "share/jig/doc/examples" },
    );
    b.getInstallStep().dependOn(
        &b.addInstallFile(protocol.reference_md, "share/jig/doc/protocol-reference.md").step,
    );
    const test_grammars = installTreeSitterGrammars(b, target, optimize);

    const jig: std.Build.LazyPath = .{ .relative = .{ .base = .install_bin, .sub_path = "jig" } };
    const run = b.addRunFile(jig);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run jig").dependOn(&run.step);

    const test_options = b.addOptions();
    test_options.addOptionPathUntracked("jig_exe", jig);
    test_options.addOption(u64, "sim_seed", b.option(u64, "sim-seed", "First seed of simulated tests") orelse 0);
    test_options.addOption(bool, "filtered", test_filters.len > 0);
    test_options.addOption(u64, "sim_seeds", b.option(u64, "sim-seeds", "Number of seeds of simulated tests") orelse 1);
    if (test_grammars) |staged| {
        test_options.addOptionPathUntracked("grammars_dir", staged.getDirectory());
    } else {
        test_options.addOption([]const u8, "grammars_dir", "");
    }
    const test_options_mod = test_options.createModule();
    test_module.addImport("test_options", test_options_mod);
    const marionette = b.dependency("marionette", .{
        .target = target,
        .optimize = optimize,
    }).module("marionette");
    test_module.addImport("marionette", marionette);
    comptime workaround.recheckAfter("0.17.1", "the x86-64 backend emits no coverage tables for the fuzzer");
    comptime workaround.recheckAfter(
        "0.17.1",
        "on macOS, std.debug captures stack traces under a cancelable lock (src/test_runner.zig)",
    );
    const tests = b.addTest(.{
        .root_module = test_module,
        .filters = test_filters,
        .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .server },
        .use_llvm = if (fuzz) true else null,
    });
    const test_step = b.step("test", "Run tests");
    if (single_cpu) {
        // One CPU makes thread scheduling deterministic enough to expose races.
        const taskset = b.addSystemCommand(&.{ "taskset", "-c", "0" });
        taskset.addArtifactArg2(tests, .{});
        taskset.step.dependOn(b.getInstallStep());
        configureTestRun(b, taskset, test_grammars);
        test_step.dependOn(&taskset.step);
    } else {
        for (0..test_shards) |shard| {
            const run_tests = b.addRunArtifact(tests);
            if (test_shards > 1) {
                run_tests.setEnvironmentVariable("JIG_TEST_SHARD", b.fmt("{d}/{d}", .{ shard, test_shards }));
                run_tests.setName(b.fmt("run test {d}/{d}", .{ shard + 1, test_shards }));
            }
            run_tests.step.dependOn(b.getInstallStep());
            configureTestRun(b, run_tests, test_grammars);
            test_step.dependOn(&run_tests.step);
        }
    }

    const chose_mode = b.user_input_options.get("optimize") != null or b.graph.release_mode != .off;
    const release_optimize: std.builtin.Optimize = if (chose_mode) optimize else .fast;
    const bench_module = b.createModule(.{
        .root_source_file = b.path("bench.zig"),
        .target = target,
        .optimize = release_optimize,
        .valgrind = target.result.os.tag == .linux,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            .{ .name = "z2d", .module = z2d.module("z2d") },
        },
    });
    const bench_options = b.addOptions();
    if (test_grammars) |staged| {
        bench_options.addOptionPathUntracked("grammars_dir", staged.getDirectory());
    } else {
        bench_options.addOption([]const u8, "grammars_dir", "");
    }
    bench_module.addImport("bench_options", bench_options.createModule());
    const release_lua = if (release_optimize == optimize) lua_library else addLua(b, lua, target, release_optimize);
    const release_mbedtls = if (release_optimize == optimize)
        mbedtls_build
    else
        addMbedtls(b, target, release_optimize);
    const release_ts = if (release_optimize == optimize) ts_build else addTreeSitter(b, target, release_optimize);
    wireModule(bench_module, build_options_mod, lua_c_mod, release_lua, release_mbedtls, release_ts);
    addWebUiImports(bench_module, web_ui);
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = bench_module });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.setCwd(b.path("."));
    if (b.option([]const u8, "filter", "Run only the benchmarks whose name holds this text")) |filter| {
        run_bench.addArgs(&.{ "--filter", filter });
    }
    run_bench.addPassthruArgs();
    b.step("bench", "Run the benchmarks").dependOn(&run_bench.step);
    b.step("install-bench", "Install the benchmark executable").dependOn(&b.addInstallArtifact(bench_exe, .{}).step);
    const bench_test_module = b.createModule(.{
        .root_source_file = b.path("bench.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            .{ .name = "z2d", .module = z2d.module("z2d") },
        },
    });
    bench_test_module.addImport("bench_options", bench_options.createModule());
    wireModule(bench_test_module, build_options_mod, lua_c_mod, lua_library, mbedtls_build, ts_build);
    addWebUiImports(bench_test_module, web_ui);
    const bench_tests = b.addTest(.{ .root_module = bench_test_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(bench_tests).step);
    test_step.dependOn(&b.addExecutable(.{ .name = "bench", .root_module = bench_test_module }).step);

    const eval_module = b.createModule(.{
        .root_source_file = b.path("eval.zig"),
        .target = target,
        .optimize = release_optimize,
    });
    wireModule(eval_module, build_options_mod, lua_c_mod, release_lua, release_mbedtls, release_ts);
    const eval_exe = b.addExecutable(.{ .name = "eval", .root_module = eval_module });
    const run_eval = b.addRunArtifact(eval_exe);
    run_eval.setCwd(b.path("."));
    run_eval.addPassthruArgs();
    b.step("eval", "Run an evaluation suite").dependOn(&run_eval.step);
    b.step("install-eval", "Install the evaluation executable").dependOn(&b.addInstallArtifact(eval_exe, .{}).step);
    const eval_test_module = b.createModule(.{
        .root_source_file = b.path("eval.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    wireModule(eval_test_module, build_options_mod, lua_c_mod, lua_library, mbedtls_build, ts_build);
    eval_test_module.addImport("test_options", test_options_mod);
    eval_test_module.addImport("marionette", marionette);
    const eval_tests = b.addTest(.{
        .name = "eval-test",
        .root_module = eval_test_module,
        .filters = test_filters,
    });
    const run_eval_tests = b.addRunArtifact(eval_tests);
    run_eval_tests.step.dependOn(b.getInstallStep());
    b.step("test-eval", "Run evaluation tests").dependOn(&run_eval_tests.step);
    test_step.dependOn(&run_eval_tests.step);
    test_step.dependOn(&b.addExecutable(.{ .name = "eval", .root_module = eval_test_module }).step);

    const lint_module = b.createModule(.{
        .root_source_file = b.path("lint/main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const lint_exe = b.addExecutable(.{ .name = "lint", .root_module = lint_module });
    const run_lint = b.addRunArtifact(lint_exe);
    run_lint.setCwd(b.path("."));
    run_lint.addFileArg(b.path("lint/config.zon"));
    run_lint.addFileInput(b.path("AGENTS.md"));
    for ([_][]const u8{ "src", "docs", "examples", "site/content", "lint", "bench", "eval", "scripts" }) |dir| {
        addFileInputs(b, run_lint, dir);
    }
    run_lint.expectExitCode(0);

    const ziglint_dep = b.dependency("ziglint", .{ .optimize = .fast });
    const ziglint_paths = [_]std.Build.LazyPath{
        b.path("build.zig"),
        b.path("bench.zig"),
        b.path("eval.zig"),
        b.path("src"),
        b.path("bench"),
        b.path("eval"),
        b.path("lint"),
        b.path("test"),
    };
    const run_ziglint = ziglint.addLint(b, ziglint_dep, &ziglint_paths);
    const ziglint_run: *std.Build.Step.Run = @fieldParentPtr("step", run_ziglint);
    ziglint_run.addFileInput(b.path(".ziglint.zon"));

    const run_ziglint_fix = ziglint.addLint(b, ziglint_dep, &ziglint_paths);
    const ziglint_fix_run: *std.Build.Step.Run = @fieldParentPtr("step", run_ziglint_fix);
    ziglint_fix_run.addArg("--fix");
    ziglint_fix_run.has_side_effects = true;
    b.step("lint-fix", "Apply ziglint's automatic fixes and report the remaining findings")
        .dependOn(run_ziglint_fix);

    const lint_step = b.step("lint", "Run ziglint and check the rules of jig's source layout");
    lint_step.dependOn(run_ziglint);
    lint_step.dependOn(&run_lint.step);
    b.getInstallStep().dependOn(lint_step);
    const lint_tests = b.addTest(.{ .root_module = lint_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(lint_tests).step);

    const timing_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_timing.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
        .filters = test_filters,
    });
    test_step.dependOn(&b.addRunArtifact(timing_tests).step);

    const driver_options = b.addOptions();
    driver_options.addOptionPathUntracked("jig_exe", jig);
    driver_options.addOptionPath("profile_script", b.path("scripts/profile.py"));
    driver_options.addOption(bool, "trace", trace);
    const temp_dir_module = b.createModule(.{
        .root_source_file = b.path("src/testing/TempDir.zig"),
        .target = target,
        .optimize = .Debug,
    });
    const driver_module = b.createModule(.{
        .root_source_file = b.path("test/driver/main.zig"),
        .target = target,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "driver_options", .module = driver_options.createModule() },
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            .{ .name = "TempDir", .module = temp_dir_module },
        },
    });
    const run_driver = b.addRunArtifact(b.addExecutable(.{ .name = "driver", .root_module = driver_module }));
    run_driver.step.dependOn(b.getInstallStep());
    run_driver.addFileArg(jig);
    run_driver.addPassthruArgs();
    b.step("driver", "Run a jig core on the fake model and send it requests").dependOn(&run_driver.step);
    const driver_tests = b.addRunArtifact(b.addTest(.{ .root_module = driver_module, .filters = test_filters }));
    driver_tests.step.dependOn(b.getInstallStep());
    test_step.dependOn(&driver_tests.step);

    const approve_module = b.createModule(.{
        .root_source_file = b.path("lint/approve.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const run_approve = b.addRunArtifact(b.addExecutable(.{ .name = "approve", .root_module = approve_module }));
    run_approve.setCwd(b.path("."));
    run_approve.addArg("lint/config.zon");
    b.step("lint-approve", "Approve the new comments that a person wrote").dependOn(&run_approve.step);
    const approve_tests = b.addTest(.{ .root_module = approve_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(approve_tests).step);

    const review_module = b.createModule(.{
        .root_source_file = b.path("lint/review.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const run_review = b.addRunArtifact(b.addExecutable(.{ .name = "review", .root_module = review_module }));
    run_review.setCwd(b.path("."));
    run_review.addFileArg(b.path("lint/config.zon"));
    addFileInputs(b, run_review, "src");
    const review_dir = run_review.addOutputDirectoryArg2("review", .{});
    const install_review = b.addInstallDirectory(.{
        .source_dir = review_dir,
        .install_dir = .prefix,
        .install_subdir = "review",
    });
    const review_step = b.step("review-facts", "Write facts about the source for review");
    review_step.dependOn(&install_review.step);
    const facts = b.addUpdateSourceFiles();
    facts.addCopyFileToSource(review_dir.path(b, "facts.json"), "site/generated/facts.json");
    review_step.dependOn(&facts.step);
    const wasm_step = b.step("wasm", "Build the WebAssembly modules of the review site");
    const modules = b.addUpdateSourceFiles();
    wasm_step.dependOn(&modules.step);
    for ([_]WasmModule{ .agent, .journal, .outbox, .tree }) |module| {
        const wasm = addWasm(b, module);
        wasm.root_module.addImport("build_options", build_options_mod);
        modules.addCopyFileToSource(wasm.getEmittedBin(), b.fmt("site/generated/{t}.wasm", .{module}));
        const name = b.fmt("review/{t}.wasm", .{module});
        wasm_step.dependOn(&b.addInstallFileWithDir(wasm.getEmittedBin(), .prefix, name).step);
    }
    const review_tests = b.addTest(.{ .root_module = review_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(review_tests).step);
}

const WasmModule = enum { agent, journal, markdown, mermaid, outbox, tree };

fn addWasm(b: *std.Build, module: WasmModule) *std.Build.Step.Compile {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = if (module == .journal) .wasi else .freestanding,
    });
    const options = b.addOptions();
    options.addOption(WasmModule, "module", module);
    const root = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .strip = true,
    });
    root.addImport("wasm_options", options.createModule());
    if (module == .journal) root.addImport("marionette", b.dependency("marionette", .{
        .target = target,
        .optimize = .ReleaseSafe,
    }).module("marionette"));
    const wasm = b.addExecutable(.{ .name = @tagName(module), .root_module = root });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    return wasm;
}

fn configureTestRun(
    b: *std.Build,
    step: *std.Build.Step.Run,
    test_grammars: ?*std.Build.Step.WriteFile,
) void {
    if (test_grammars) |staged| step.step.dependOn(&staged.step);
    step.setCwd(b.path("."));
    // Tests read the docs and the examples, so a change to them runs the tests again.
    for ([_][]const u8{ "docs", "examples", "site/content" }) |dir| addFileInputs(b, step, dir);
    step.addFileInput(b.path("README.md"));
}

const ProtocolBuild = struct {
    step: *std.Build.Step,
    protocol_ts: std.Build.LazyPath,
    reference_md: std.Build.LazyPath,
    proxy_ts: std.Build.LazyPath,
};

fn generator(b: *std.Build, comptime name: []const u8) *std.Build.Step.Run {
    const module = b.createModule(.{
        .root_source_file = b.path("src/generate_" ++ name ++ ".zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    return b.addRunArtifact(b.addExecutable(.{ .name = "generate-" ++ name, .root_module = module }));
}

fn addProtocol(b: *std.Build) ProtocolBuild {
    const output = generator(b, "protocol").addOutputDirectoryArg2("protocol", .{});
    const protocol_ts = output.path(b, "protocol.ts");
    const bindings = b.step("protocol-bindings", "Generate core protocol bindings and documentation");
    const generated = b.addUpdateSourceFiles();
    generated.addCopyFileToSource(protocol_ts, "src/web/generated/protocol.ts");
    generated.addCopyFileToSource(output.path(b, "protocol.json"), "site/generated/protocol.json");
    const install = b.addInstallDirectory(.{
        .source_dir = output,
        .install_dir = .prefix,
        .install_subdir = "protocol",
    });
    bindings.dependOn(&install.step);
    bindings.dependOn(&generated.step);

    const proxy = generator(b, "proxy").addOutputFileArg2("proxy.ts", .{});
    const proxy_types = b.step("proxy-types", "Generate web proxy declarations");
    const web = b.addUpdateSourceFiles();
    web.addCopyFileToSource(proxy, "src/web/generated/proxy.ts");
    proxy_types.dependOn(&web.step);
    proxy_types.dependOn(&b.addInstallFile(proxy, "protocol/proxy.ts").step);

    const step = b.step("protocol", "Generate protocol declarations and documentation");
    step.dependOn(bindings);
    step.dependOn(proxy_types);
    return .{
        .step = step,
        .protocol_ts = protocol_ts,
        .reference_md = output.path(b, "protocol-reference.md"),
        .proxy_ts = proxy,
    };
}

/// Builds the web UI with Vite and returns its manifest. Node.js must be on PATH.
fn addWebUi(b: *std.Build, protocol: ProtocolBuild) std.Build.LazyPath {
    const generated = b.addUpdateSourceFiles();
    const sources = b.step("web-sources", "Generate the declarations and the WebAssembly modules of the web UI");
    sources.dependOn(protocol.step);
    sources.dependOn(&generated.step);

    const run = b.addSystemCommand(&.{"node"});
    run.step.dependOn(sources);
    run.addFileArg(b.path("src/web/build.mjs"));
    const out = run.addOutputDirectoryArg2("web-ui", .{});
    for ([_][]const u8{ "src/web/src", "src/web/public" }) |dir| addFileInputs(b, run, dir);
    run.addFileInput(protocol.protocol_ts);
    run.addFileInput(protocol.proxy_ts);
    for ([_]WasmModule{ .markdown, .mermaid }) |module| {
        const wasm = addWasm(b, module).getEmittedBin();
        generated.addCopyFileToSource(wasm, b.fmt("src/web/generated/{t}.wasm", .{module}));
        run.addFileInput(wasm);
    }
    for ([_][]const u8{
        "index.html",     "docs.html",        "package.json",  "pnpm-lock.yaml",
        "vite.config.js", "svelte.config.js", "tsconfig.json",
    }) |file| run.addFileInput(b.path(b.pathJoin(&.{ "src/web", file })));
    return out.path(b, "files.zig");
}

/// A manifest with no files, for builds without the bundled web UI.
fn noWebUi(b: *std.Build) std.Build.LazyPath {
    return b.addWriteFiles().add("files.zig", "pub const files = .{};\n");
}

fn addWebUiImports(module: *std.Build.Module, manifest: std.Build.LazyPath) void {
    module.addAnonymousImport("web_ui", .{ .root_source_file = manifest });
}

fn wireModule(
    module: *std.Build.Module,
    build_options_mod: *std.Build.Module,
    lua_c_mod: *std.Build.Module,
    lua_library: *std.Build.Step.Compile,
    mbedtls_build: MbedtlsBuild,
    ts_build: ?TreeSitterBuild,
) void {
    module.addImport("build_options", build_options_mod);
    module.addImport("lua_c", lua_c_mod);
    module.linkLibrary(lua_library);
    module.addImport("mbedtls_c", mbedtls_build.headers);
    module.linkLibrary(mbedtls_build.library);
    if (ts_build) |ts| ts.addTo(module);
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
    var walker = root.walkSelectively(b.allocator) catch @panic("out of memory");
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        const path = b.path(b.pathJoin(&.{ dir, entry.path }));
        switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.basename, "node_modules") and
                !std.mem.eql(u8, entry.basename, "generated"))
            {
                b.dependOnDirectoryContents(path);
                // ziglint-ignore: Z026 -- unreadable directories are skipped
                walker.enter(io, entry) catch {};
            },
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

const MbedtlsBuild = struct {
    library: *std.Build.Step.Compile,
    headers: *std.Build.Module,
};

fn addMbedtls(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) MbedtlsBuild {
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

const TreeSitterBuild = struct {
    runtime: *std.Build.Step.Compile,
    headers: *std.Build.Module,

    fn addTo(self: TreeSitterBuild, module: *std.Build.Module) void {
        module.addImport("treesitter_c", self.headers);
        module.linkLibrary(self.runtime);
    }
};

const QueryPart = struct {
    dep: []const u8,
    path: []const u8,
};

const GrammarSpec = struct {
    name: []const u8,
    dep: []const u8,
    has_scanner: bool,
    src_dir: []const u8 = "src",
    query: []const u8 = "queries/highlights.scm",
    extra_queries: []const QueryPart = &.{},
};

const ts_grammars = [_]GrammarSpec{
    .{ .name = "bash", .dep = "tree_sitter_bash", .has_scanner = true },
    .{ .name = "json", .dep = "tree_sitter_json", .has_scanner = false },
    .{ .name = "javascript", .dep = "tree_sitter_javascript", .has_scanner = true },
    .{ .name = "lua", .dep = "tree_sitter_lua", .has_scanner = true },
    .{ .name = "zig", .dep = "tree_sitter_zig", .has_scanner = false },
    .{ .name = "rust", .dep = "tree_sitter_rust", .has_scanner = true },
    .{ .name = "go", .dep = "tree_sitter_go", .has_scanner = false },
    .{ .name = "python", .dep = "tree_sitter_python", .has_scanner = true },
    .{ .name = "html", .dep = "tree_sitter_html", .has_scanner = true },
    .{
        .name = "typescript",
        .dep = "tree_sitter_typescript",
        .has_scanner = true,
        .src_dir = "typescript/src",
        .extra_queries = &.{
            .{ .dep = "tree_sitter_javascript", .path = "queries/highlights.scm" },
        },
    },
    .{
        .name = "tsx",
        .dep = "tree_sitter_typescript",
        .has_scanner = true,
        .src_dir = "tsx/src",
        .extra_queries = &.{
            .{ .dep = "tree_sitter_javascript", .path = "queries/highlights.scm" },
            .{ .dep = "tree_sitter_javascript", .path = "queries/highlights-jsx.scm" },
        },
    },
    .{ .name = "c", .dep = "tree_sitter_c", .has_scanner = false },
    .{
        .name = "cpp",
        .dep = "tree_sitter_cpp",
        .has_scanner = true,
        .extra_queries = &.{
            .{ .dep = "tree_sitter_c", .path = "queries/highlights.scm" },
        },
    },
    .{ .name = "css", .dep = "tree_sitter_css", .has_scanner = true },
    .{ .name = "java", .dep = "tree_sitter_java", .has_scanner = false },
    .{
        .name = "markdown",
        .dep = "tree_sitter_markdown",
        .has_scanner = true,
        .src_dir = "tree-sitter-markdown/src",
        .query = "tree-sitter-markdown/queries/highlights.scm",
    },
    .{ .name = "ruby", .dep = "tree_sitter_ruby", .has_scanner = true },
    .{ .name = "sql", .dep = "tree_sitter_sql", .has_scanner = true },
    .{ .name = "toml", .dep = "tree_sitter_toml", .has_scanner = true },
    .{ .name = "yaml", .dep = "tree_sitter_yaml", .has_scanner = true },
};

fn addTreeSitter(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) ?TreeSitterBuild {
    const ts = b.dependencyLazy("tree_sitter", .{}) catch return null;
    const runtime_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    runtime_mod.addIncludePath(ts.path("lib/include"));
    runtime_mod.addIncludePath(ts.path("lib/src"));
    runtime_mod.addCMacro("_POSIX_C_SOURCE", "200112L");
    runtime_mod.addCMacro("_DEFAULT_SOURCE", "");
    runtime_mod.addCMacro("_BSD_SOURCE", "");
    runtime_mod.addCMacro("_DARWIN_C_SOURCE", "");
    runtime_mod.addCSourceFile(.{
        .file = ts.path("lib/src/lib.c"),
        .flags = &.{ "-std=c11", "-fvisibility=hidden" },
    });
    const runtime = b.addLibrary(.{ .name = "tree-sitter", .root_module = runtime_mod });

    const headers = b.addTranslateC(.{
        .root_source_file = b.path("src/treesitter.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    headers.addIncludePath(ts.path("lib/include"));

    return .{
        .runtime = runtime,
        .headers = headers.createModule(),
    };
}

fn installTreeSitterGrammars(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) ?*std.Build.Step.WriteFile {
    const ext = if (target.result.os.tag.isDarwin()) "dylib" else "so";
    const staged = b.addWriteFiles();
    var missing = false;
    for (ts_grammars) |spec| {
        const dep = b.dependencyLazy(spec.dep, .{}) catch {
            missing = true;
            continue;
        };
        const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        mod.addIncludePath(dep.path(spec.src_dir));
        mod.addCSourceFiles(.{
            .root = dep.path(spec.src_dir),
            .files = if (spec.has_scanner) &.{ "parser.c", "scanner.c" } else &.{"parser.c"},
            .flags = &.{"-std=c11"},
        });
        const lib = b.addLibrary(.{
            .linkage = .dynamic,
            .name = b.fmt("tree-sitter-{s}", .{spec.name}),
            .root_module = mod,
        });
        const bin = lib.getEmittedBin();
        const query = mergedQuery(b, dep, spec) orelse {
            missing = true;
            continue;
        };
        const parser_rel = b.fmt("{s}/parser.{s}", .{ spec.name, ext });
        const query_rel = b.fmt("{s}/highlights.scm", .{spec.name});
        b.getInstallStep().dependOn(
            &b.addInstallFile(bin, b.fmt("share/jig/grammars/{s}", .{parser_rel})).step,
        );
        b.getInstallStep().dependOn(
            &b.addInstallFile(query, b.fmt("share/jig/grammars/{s}", .{query_rel})).step,
        );
        _ = staged.addCopyFile(bin, parser_rel);
        _ = staged.addCopyFile(query, query_rel);
    }
    if (missing) return null;
    return staged;
}

fn mergedQuery(b: *std.Build, dep: *std.Build.Dependency, spec: GrammarSpec) ?std.Build.LazyPath {
    const own = dep.path(spec.query);
    if (spec.extra_queries.len == 0) return own;
    const cat = b.addSystemCommand(&.{"cat"});
    for (spec.extra_queries) |part| {
        const extra = b.dependencyLazy(part.dep, .{}) catch return null;
        cat.addFileArg(extra.path(part.path));
    }
    cat.addFileArg(own);
    comptime workaround.recheckAfter(
        "0.17.1",
        "under --fuzz, the hash naming a Run step's output directory leaves out its input files",
    );
    return cat.captureStdOut(.{ .basename = b.fmt("{s}.scm", .{spec.name}) });
}

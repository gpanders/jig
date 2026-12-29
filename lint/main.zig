const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("cli");

const catches = @import("catches.zig");
const comments = @import("comments.zig");
const Context = @import("Context.zig");
const cwd = @import("cwd.zig");
const debug_prints = @import("debug_prints.zig");
const errdefers = @import("errdefers.zig");
const Finding = @import("Finding.zig");
const Fix = Finding.Fix;
const ignores = @import("ignores.zig");
const imports = @import("imports.zig");
const locks = @import("locks.zig");
const paths = @import("paths.zig");
const platform = @import("platform.zig");
const policies = @import("policies.zig");
const Source = @import("Source.zig");
const table_reads = @import("table_reads.zig");
const temp_dirs = @import("temp_dirs.zig");
const test_files = @import("test_files.zig");
const test_io = @import("test_io.zig");
const tripwires = @import("tripwires.zig");
const unwraps = @import("unwraps.zig");
const variables = @import("variables.zig");
const words = @import("words.zig");
const ziglint = @import("ziglint.zig");

const checkers = .{
    imports,
    comments,
    words,
    catches,
    paths,
    platform,
    cwd,
    debug_prints,
    test_io,
    temp_dirs,
    tripwires,
    ignores,
    unwraps,
    locks,
    errdefers,
    policies,
    test_files,
    variables,
    table_reads,
    ziglint,
};

const Config = config: {
    var names: [checkers.len][]const u8 = undefined;
    var types: [checkers.len]type = undefined;
    var attrs: [checkers.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    for (checkers, &names, &types, &attrs) |checker, *name, *Type, *attr| {
        if (@typeInfo(checker.Config).@"struct".field_names.len == 0) {
            const default: checker.Config = .{};
            attr.default_value_ptr = &default;
        }
        name.* = checker.name;
        Type.* = checker.Config;
    }
    break :config @Struct(.auto, null, &names, &types, &attrs);
};

const Options = struct {
    fix: bool = false,

    pub const cli_spec = .{
        .positionals = &.{ .{ .name = "CONFIG" }, .{ .name = "ZIG_LIB" } },
        .flags = .{ .fix = .{ .help = "apply automatic fixes and report remaining findings" } },
    };
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writer(io, &buffer);
    var diag: cli.Diagnostic = .{};
    const args = cli.parse(Options, argv[1..], .{}, &diag) catch {
        try diag.write(&stderr.interface, "lint");
        try stderr.interface.flush();
        std.process.exit(2);
    };
    if (args.help) {
        var stdout = Io.File.stdout().writer(io, &buffer);
        try cli.writeHelp(Options, &stdout.interface, "lint", "Check Zig sources and repository rules.", "");
        return stdout.interface.flush();
    }
    const config_path = args.positionals[0];
    var sources: Source.Cache = .empty;
    const ctx: Context = .{
        .arena = arena,
        .gpa = init.gpa,
        .io = io,
        .sources = &sources,
        .environ_map = init.environ_map,
        .zig_lib_path = args.positionals[1],
        .config_path = config_path,
    };
    var findings = try check(ctx);
    if (args.options.fix and try applyFixes(arena, io, findings)) {
        sources = .empty;
        findings = try check(ctx);
    }

    for (findings) |finding| try stderr.interface.print("{f}\n", .{finding});
    try stderr.interface.flush();
    if (findings.len > 0) std.process.exit(1);
}

fn check(ctx: Context) ![]const Finding {
    const arena = ctx.arena;
    const config_path = ctx.config_path;
    const dir: Io.Dir = .cwd();
    const source = dir.readFileAllocOptions(ctx.io, config_path, arena, .limited(1 << 20), .of(u8), 0) catch |err|
        fatal("{s}: {t}", .{ config_path, err });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = ctx.gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            diagnostics.log(config_path);
            std.process.exit(2);
        },
    };
    var findings: std.ArrayList(Finding) = .empty;
    inline for (checkers) |checker| {
        checker.check(ctx, @field(config, checker.name), &findings) catch |err|
            fatal("{s}: {t}", .{ checker.name, err });
    }
    std.mem.sort(Finding, findings.items, {}, Finding.lessThan);
    return findings.items;
}

fn applyFixes(arena: Allocator, io: Io, findings: []const Finding) !bool {
    const Changes = struct {
        original: ?[]const u8 = null,
        edits: std.ArrayList(Fix) = .empty,
    };
    var files: std.array_hash_map.String(Changes) = .empty;
    for (findings) |finding| {
        if (finding.fixes.len == 0) continue;
        const path = finding.fix_path orelse finding.path;
        const entry = try files.getOrPut(arena, path);
        const changes = entry.value_ptr;
        if (!entry.found_existing) changes.* = .{};
        if (finding.original) |original| {
            if (!std.mem.eql(u8, changes.original orelse original, original)) return error.SourceChanged;
            changes.original = original;
        }
        try changes.edits.appendSlice(arena, finding.fixes);
    }
    for (files.keys(), files.values()) |path, changes| {
        const dir: Io.Dir = .cwd();
        const source = try dir.readFileAlloc(io, path, arena, .limited(16 << 20));
        if (changes.original) |original| {
            if (!std.mem.eql(u8, source, original)) return error.SourceChanged;
        }
        const output = try applyEdits(arena, source, changes.edits.items);
        const data = if (std.mem.endsWith(u8, path, ".zig")) formatted: {
            const tree: std.zig.Ast = try .parse(arena, output, .{});
            if (tree.errors.len != 0) return error.InvalidFix;
            break :formatted try tree.renderAlloc(arena);
        } else output;
        try dir.writeFile(io, .{ .sub_path = path, .data = data });
    }
    return files.count() != 0;
}

fn descending(_: void, a: Fix, b: Fix) bool {
    return a.start > b.start;
}

fn applyEdits(gpa: Allocator, source: []const u8, fixes: []const Fix) ![:0]u8 {
    const edits = try gpa.dupe(Fix, fixes);
    defer gpa.free(edits);
    std.mem.sort(Fix, edits, {}, descending);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(gpa);
    try output.appendSlice(gpa, source);
    var limit = source.len;
    for (edits, 0..) |edit, i| {
        if (edit.start > edit.end or edit.end > limit or (i > 0 and edit.start == limit)) return error.ConflictingFixes;
        try output.replaceRange(gpa, edit.start, edit.end - edit.start, edit.replacement);
        limit = edit.start;
    }
    return output.toOwnedSliceSentinel(gpa, 0);
}

test "lint applies edits at original offsets and rejects overlap" {
    const edits = [_]Fix{
        .{ .start = 3, .end = 4, .replacement = "!" },
        .{ .start = 0, .end = 2, .replacement = "hello" },
    };
    const output = try applyEdits(std.testing.allocator, "abcd", &edits);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("helloc!", output);
    try std.testing.expectError(
        error.ConflictingFixes,
        applyEdits(std.testing.allocator, "abcd", &.{ edits[0], edits[0] }),
    );
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(2);
}

test {
    inline for (checkers) |checker| _ = checker;
}

test "lint orders jig and ziglint findings by location" {
    const jig: Finding = .{ .path = "x", .line = 1, .code = "J001", .message = "local" };
    const zig: Finding = .{ .path = "x", .line = 1, .column = 3, .code = "Z010", .message = "external" };
    try std.testing.expect(Finding.lessThan({}, jig, zig));
    try std.testing.expectFmt("Z010: x:1:3: external", "{f}", .{zig});
}

test "lint registers ziglint without requiring configuration" {
    try std.testing.expect(@hasField(Config, "ziglint"));
}

test "lint combines fixes from different checkers before formatting" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const x=0;" });
    const path = try tmp.dir.realPathFileAlloc(io, "a.zig", arena);
    const findings = [_]Finding{
        .{ .path = path, .code = "J001", .line = 1, .message = "name", .fixes = &.{
            .{ .start = 6, .end = 7, .replacement = "value" },
        } },
        .{ .path = path, .code = "Z001", .line = 1, .message = "number", .fixes = &.{
            .{ .start = 8, .end = 9, .replacement = "1" },
        } },
    };
    try std.testing.expect(try applyFixes(arena, io, &findings));
    const fixed = try tmp.dir.readFileAlloc(io, "a.zig", arena, .limited(1024));
    try std.testing.expectEqualStrings("const value = 1;\n", fixed);
}

test "lint lowers baseline counts without approving new uses" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const use =
        \\// comment
        \\// ziglint-ignore: Z026
        \\fn f() void {
        \\    _ = std.posix.x;
        \\    _ = Io.Dir.cwd();
        \\    _ = c.lua_next;
        \\    _ = value.?;
        \\    std.debug.print("x", .{});
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "less.zig", .data = use });
    try tmp.dir.writeFile(io, .{ .sub_path = "more.zig", .data = use ++ use });
    try tmp.dir.writeFile(io, .{ .sub_path = "none.zig", .data = "" });
    var env: std.process.Environ.Map = .init(arena);
    var sources: Source.Cache = .empty;
    const ctx: Context = .{
        .arena = arena,
        .gpa = std.testing.allocator,
        .io = io,
        .sources = &sources,
        .environ_map = &env,
        .zig_lib_path = "",
        .config_path = try Io.Dir.path.join(arena, &.{ root, "config.zon" }),
    };
    const entries =
        \\    .baseline = .{
        \\        .{ .path = "less.zig", .uses = 3 },
        \\        .{ .path = "more.zig", .uses = 1 },
        \\        .{ .path = "none.zig", .uses = 1 },
        \\        .{ .path = "gone.zig", .uses = 3 },
        \\    },
        \\
    ;
    const expected =
        \\    .baseline = .{
        \\        .{ .path = "less.zig", .uses = 1 },
        \\        .{ .path = "more.zig", .uses = 1 },
        \\    },
        \\
    ;
    const counts: @FieldType(cwd.Config, "baseline") = &.{
        .{ .path = "less.zig", .uses = 3 },
        .{ .path = "more.zig", .uses = 1 },
        .{ .path = "none.zig", .uses = 1 },
        .{ .path = "gone.zig", .uses = 3 },
    };
    var findings: std.ArrayList(Finding) = .empty;
    inline for (.{ comments, ignores, unwraps, platform, cwd, debug_prints, table_reads }) |checker| {
        const key = switch (checker) {
            comments => "lines",
            ignores => "bare",
            unwraps => "unwraps",
            else => "uses",
        };
        const separate = @hasField(checker.Config, "data");
        const file = if (separate) checker.name ++ ".zon" else "config.zon";
        const prefix = if (separate) ".{\n" else ".{ ." ++ checker.name ++ " = .{\n";
        const suffix = if (checker == comments)
            "    .approved = .{ .{ .path = \"less.zig\", .hash = 123 } },\n}"
        else if (separate) "}" else "} }";
        try tmp.dir.writeFile(io, .{
            .sub_path = file,
            .data = try std.mem.replaceOwned(u8, arena, prefix ++ entries ++ suffix, ".uses", "." ++ key),
        });
        const config: checker.Config = if (separate)
            .{ .root = root, .data = try Io.Dir.path.join(arena, &.{ root, file }) }
        else if (checker == platform)
            .{ .root = root, .baseline = counts, .paths = &.{"std.posix"} }
        else
            .{ .root = root, .baseline = counts };
        findings.clearRetainingCapacity();
        try checker.check(ctx, config, &findings);
        try std.testing.expect(try applyFixes(arena, io, findings.items));
        const fixed = try tmp.dir.readFileAlloc(io, file, arena, .limited(1024));
        const want = try std.mem.replaceOwned(u8, arena, prefix ++ expected ++ suffix, ".uses", "." ++ key);
        try std.testing.expectEqualStrings(want, fixed);
        try std.testing.expectError(error.SourceChanged, applyFixes(arena, io, findings.items));
    }
}

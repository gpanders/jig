//! Counts the uses of the process's working directory outside tests against a
//! baseline. Each agent has its own working directory, so code in the core
//! must resolve paths against that one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Baseline = @import("Baseline.zig");
const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "cwd";

const baseline: Baseline = .{
    .code = "J013",
    .subject = "the process's working directory",
    .fix = "resolve paths against the agent's working directory, " ++
        "or raise the baseline when the path is always absolute",
};

pub const Config = struct {
    root: []const u8,
    /// Files, and directories with a trailing slash, that are not checked.
    skip: []const []const u8 = &.{},
    baseline: []const Baseline.Count = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    const sources = try ctx.sources.get(arena, io, config.root);
    var table: Baseline.Table = .{ .ctx = ctx, .path = ctx.config_path, .section = name, .key = "uses" };
    for (sources) |source| {
        if (isSkipped(config, source.path)) continue;
        if (try checkFile(arena, config, source.path, source.ast, findings)) |count| {
            try table.lower(source.path, count, findings);
        }
    }
    try table.missing(baseline.code, config.root, config.baseline, sources, findings);
}

fn isSkipped(config: Config, path: []const u8) bool {
    for (config.skip) |entry| {
        if (std.mem.eql(u8, entry, path)) return true;
        if (std.mem.endsWith(u8, entry, "/") and std.mem.startsWith(u8, path, entry)) return true;
    }

    return false;
}

fn checkFile(arena: Allocator, config: Config, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !?usize {
    const tests = try Source.testSpans(arena, ast);
    var uses: std.ArrayList(Ast.TokenIndex) = .empty;
    for (0..ast.tokens.len) |index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (isUse(ast, token) and !Source.within(tests, token)) try uses.append(arena, token);
    }

    return baseline.check(arena, config.baseline, config.root, path, ast, uses.items, findings);
}

const process_calls = [_][]const u8{ "currentPath", "currentPathAlloc", "setCurrentDir", "setCurrentPath" };

/// Whether `token` is the function name in a call that reads, opens, or
/// changes the process's working directory.
fn isUse(ast: Ast, token: Ast.TokenIndex) bool {
    const tags = ast.tokens.items(.tag);
    if (token == 0 or token + 1 >= tags.len) return false;
    if (tags[token] != .identifier or tags[token - 1] != .period or tags[token + 1] != .l_paren) return false;
    const called = ast.tokenSlice(token);
    for (process_calls) |call| {
        if (std.mem.eql(u8, call, called)) return true;
    }

    if (!std.mem.eql(u8, called, "cwd")) return false;
    if (token < 2) return false;
    return switch (tags[token - 2]) {
        .identifier => std.mem.eql(u8, ast.tokenSlice(token - 2), "Dir"),
        .r_paren, .r_bracket, .period_asterisk => false,
        else => true,
    };
}

const testing = std.testing;

const test_config: Config = .{
    .root = "src",
    .skip = &.{ "app/", "main.zig" },
    .baseline = &.{.{ .path = "tools/bash.zig", .uses = 4 }},
};

fn found(arena: Allocator, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    _ = try checkFile(arena, test_config, path, try Ast.parse(arena, source, .{}), &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

const sample =
    \\const std = @import("std");
    \\fn f(io: std.Io, session: Session) !void {
    \\    _ = try std.Io.Dir.cwd().openDir(io, "/tmp", .{});
    \\    const dir: std.Io.Dir = .cwd();
    \\    _ = try std.process.currentPath(io, &buffer);
    \\    try std.process.setCurrentDir(io, dir);
    \\    _ = session.cwd();
    \\    _ = session.cwd;
    \\}
    \\test "t" {
    \\    _ = std.Io.Dir.cwd();
    \\}
    \\
;

test "uses of the process's working directory outside tests count against the baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(0, (try found(arena, "tools/bash.zig", sample)).len);
    try testing.expectEqualDeep(&[_][]const u8{
        "J013: src/core/Loop.zig:3: 4 uses of the process's working directory, the baseline allows 0: " ++
            "resolve paths against the agent's working directory, " ++
            "or raise the baseline when the path is always absolute",
    }, try found(arena, "core/Loop.zig", sample));
}

test "a file with fewer uses than its baseline is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualDeep(&[_][]const u8{
        "J013: src/tools/bash.zig:1: 1 uses of the process's working directory, the baseline allows 4: " ++
            "lower it in lint/config.zon",
    }, try found(arena_state.allocator(), "tools/bash.zig", "const dir = Dir.cwd();\n"));
}

test "skipped files and directories are not checked" {
    try testing.expect(isSkipped(test_config, "app/serve.zig"));
    try testing.expect(isSkipped(test_config, "main.zig"));
    try testing.expect(!isSkipped(test_config, "core/main.zig"));
    try testing.expect(!isSkipped(test_config, "apple.zig"));
}

//! Counts the uses of `std.debug.print` outside tests against a baseline. The
//! text appears on stderr, which overwrites the TUI and is lost in a core.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Baseline = @import("Baseline.zig");
const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "debug_prints";

const baseline: Baseline = .{
    .code = "J015",
    .subject = "std.debug.print outside tests",
    .fix = "use std.log, or raise the baseline for a test helper",
};

pub const Config = struct {
    root: []const u8,
    baseline: []const Baseline.Count = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    const sources = try ctx.sources.get(arena, io, config.root);
    var table: Baseline.Table = .{ .ctx = ctx, .path = ctx.config_path, .section = name, .key = "uses" };
    for (sources) |source| {
        if (try checkFile(arena, config, source.path, source.ast, findings)) |count| {
            try table.lower(source.path, count, findings);
        }
    }
    try table.missing(baseline.code, config.root, config.baseline, sources, findings);
}

fn checkFile(arena: Allocator, config: Config, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !?usize {
    const tests = try Source.testSpans(arena, ast);
    var uses: std.ArrayList(Ast.TokenIndex) = .empty;
    for (0..ast.tokens.len) |index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (isPrint(ast, token) and !Source.within(tests, token)) try uses.append(arena, token);
    }

    return baseline.check(arena, config.baseline, config.root, path, ast, uses.items, findings);
}

/// Whether `token` is the function name in a `debug.print` path.
fn isPrint(ast: Ast, token: Ast.TokenIndex) bool {
    const tags = ast.tokens.items(.tag);
    if (token < 2 or tags[token] != .identifier or tags[token - 1] != .period) return false;
    if (tags[token - 2] != .identifier) return false;
    return std.mem.eql(u8, ast.tokenSlice(token), "print") and std.mem.eql(u8, ast.tokenSlice(token - 2), "debug");
}

const testing = std.testing;

const test_config: Config = .{
    .root = "src",
    .baseline = &.{.{ .path = "main.zig", .uses = 2 }},
};

fn found(arena: Allocator, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    _ = try checkFile(arena, test_config, path, try Ast.parse(arena, source, .{}), &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

test "debug prints and aliases of the function outside tests count against the baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sample =
        \\const std = @import("std");
        \\const print = std.debug.print;
        \\fn f(writer: *std.Io.Writer) !void {
        \\    std.debug.print("a", .{});
        \\    try writer.print("b", .{});
        \\    std.debug.assert(true);
        \\}
        \\test "t" {
        \\    std.debug.print("c", .{});
        \\}
        \\
    ;
    try testing.expectEqual(0, (try found(arena, "main.zig", sample)).len);
    try testing.expectEqualDeep(&[_][]const u8{
        "J015: src/core/Loop.zig:2: 2 uses of std.debug.print outside tests, the baseline allows 0: " ++
            "use std.log, or raise the baseline for a test helper",
    }, try found(arena, "core/Loop.zig", sample));
}

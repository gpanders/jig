//! Requires a test that arms a tripwire point to reset the module, so that the
//! point cannot fail a later test, and to check that the point was reached.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "tripwires";

pub const Config = struct {
    root: []const u8,
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    for (try ctx.sources.get(arena, io, config.root)) |source| {
        try checkFile(arena, config, source.path, source.ast, findings);
    }
}

fn checkFile(arena: Allocator, config: Config, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !void {
    for (try Source.testSpans(arena, ast)) |span| {
        var checked: std.StringHashMapUnmanaged(void) = .empty;
        for (span.first..span.last) |index| {
            const token: Ast.TokenIndex = @intCast(index);
            const module = try armedModule(arena, ast, token) orelse continue;
            const module_path = try std.mem.concat(arena, u8, module);
            if ((try checked.getOrPut(arena, module_path)).found_existing) continue;

            const Text = []const u8;
            const reset = try std.mem.concat(arena, Text, &.{ &.{"defer"}, module, &.{ ".", "reset", "(", ")" } });
            const end = try std.mem.concat(arena, Text, &.{ module, &.{ ".", "end", "(", ".", "reset", ")" } });
            const required = [_]struct { []const []const u8, []const u8 }{
                .{ reset, try arena.print("defer {s}.reset();", .{module_path}) },
                .{ end, try arena.print("try {s}.end(.reset);", .{module_path}) },
            };
            for (required) |statement| {
                const texts, const source = statement;
                if (contains(ast, span, texts)) continue;
                try findings.append(arena, .{
                    .code = "J016",
                    .path = try arena.print("{s}/{s}", .{ config.root, path }),
                    .line = ast.tokenLocation(0, token).line + 1,
                    .message = try arena.print("{s} is armed without `{s}` in this test", .{ module_path, source }),
                });
            }
        }
    }
}

/// The tokens of the module's path when `token` is the function name in a
/// call that arms one of its points.
fn armedModule(arena: Allocator, ast: Ast, token: Ast.TokenIndex) !?[]const []const u8 {
    const tags = ast.tokens.items(.tag);
    if (tags[token] != .identifier or token < 2 or tags[token + 1] != .l_paren) return null;
    const called = ast.tokenSlice(token);
    if (!std.mem.eql(u8, called, "errorAlways") and !std.mem.eql(u8, called, "errorAfter")) return null;
    var first = token;
    while (first >= 2 and tags[first - 1] == .period and tags[first - 2] == .identifier) first -= 2;
    if (first == token) return null;
    const module = try arena.alloc([]const u8, token - 1 - first);
    for (module, first..) |*text, index| text.* = ast.tokenSlice(@intCast(index));
    return module;
}

fn contains(ast: Ast, span: Source.Span, texts: []const []const u8) bool {
    for (span.first..span.last) |start| {
        if (start + texts.len > span.last) return false;
        for (texts, start..) |text, index| {
            if (!std.mem.eql(u8, ast.tokenSlice(@intCast(index)), text)) break;
        } else return true;
    }

    return false;
}

const testing = std.testing;

fn found(arena: Allocator, source: [:0]const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    try checkFile(arena, .{ .root = "src" }, "x.zig", try Ast.parse(arena, source, .{}), &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

test "a test that arms a tripwire must reset it and check that it was reached" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const lines = try found(arena_state.allocator(),
        \\test "no reset" {
        \\    Loop.keep_tw.errorAlways(.a, error.OutOfMemory);
        \\    Loop.keep_tw.errorAlways(.b, error.OutOfMemory);
        \\    try Loop.keep_tw.end(.reset);
        \\}
        \\test "no end" {
        \\    defer tw.reset();
        \\    tw.errorAfter(.a, error.OutOfMemory, 1);
        \\    try tw.end(.retain);
        \\}
        \\test "another module" {
        \\    defer a_tw.reset();
        \\    b_tw.errorAlways(.a, error.OutOfMemory);
        \\    try a_tw.end(.reset);
        \\}
        \\
    );
    try testing.expectEqualDeep(&[_][]const u8{
        "J016: src/x.zig:2: Loop.keep_tw is armed without `defer Loop.keep_tw.reset();` in this test",
        "J016: src/x.zig:8: tw is armed without `try tw.end(.reset);` in this test",
        "J016: src/x.zig:13: b_tw is armed without `defer b_tw.reset();` in this test",
        "J016: src/x.zig:13: b_tw is armed without `try b_tw.end(.reset);` in this test",
    }, lines);
}

test "a test that resets and checks each module it arms passes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const lines = try found(arena_state.allocator(),
        \\test "resets" {
        \\    defer Loop.keep_tw.reset();
        \\    defer tw.reset();
        \\    Loop.keep_tw.errorAlways(.a, error.OutOfMemory);
        \\    try Loop.keep_tw.end(.reset);
        \\    for (points) |point| {
        \\        tw.errorAlways(point, error.OutOfMemory);
        \\        try tw.end(.reset);
        \\    }
        \\}
        \\test "arms nothing" {
        \\    log.errorAlways;
        \\}
        \\
    );
    try testing.expectEqual(0, lines.len);
}

//! Requires `testing.TempDir` in a test that spawns `jig` or binds a Unix
//! socket. The path of `std.testing.tmpDir` can exceed the length limit of a
//! socket path.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "temp_dirs";

pub const Config = struct {
    root: []const u8,
    /// Dotted names of functions that spawn `jig` or bind a Unix socket.
    calls: []const []const u8,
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
        const call = firstCall(config, ast, span) orelse continue;
        for (span.first..span.last) |index| {
            const token: Ast.TokenIndex = @intCast(index);
            if (!isCall(ast, token, "tmpDir")) continue;
            try findings.append(arena, .{
                .code = "J014",
                .path = try arena.print("{s}/{s}", .{ config.root, path }),
                .line = ast.tokenLocation(0, token).line + 1,
                .message = try arena.print(
                    "tmpDir in a test that calls {s}: use testing.TempDir, whose path fits in a Unix socket address",
                    .{call},
                ),
            });
        }
    }
}

fn firstCall(config: Config, ast: Ast, span: Source.Span) ?[]const u8 {
    for (span.first..span.last) |index| {
        for (config.calls) |call| {
            if (isCall(ast, @intCast(index), call)) return call;
        }
    }

    return null;
}

/// Whether a call of the function with the dotted name `call` starts at `token`.
fn isCall(ast: Ast, token: Ast.TokenIndex, call: []const u8) bool {
    const tags = ast.tokens.items(.tag);
    var at = token;
    var segments = std.mem.splitScalar(u8, call, '.');
    while (segments.next()) |segment| {
        if (at > token) {
            if (at >= tags.len or tags[at] != .period) return false;
            at += 1;
        }
        if (at >= tags.len or tags[at] != .identifier) return false;
        if (!std.mem.eql(u8, ast.tokenSlice(at), segment)) return false;
        at += 1;
    }

    return at < tags.len and tags[at] == .l_paren;
}

const testing = std.testing;

const test_config: Config = .{ .root = "src", .calls = &.{ "builtJig", "Socket.listen" } };

fn found(arena: Allocator, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    try checkFile(arena, test_config, path, try Ast.parse(arena, source, .{}), &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

test "tmpDir is reported in a test that spawns jig or binds a socket" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const lines = try found(arena_state.allocator(), "app/x.zig",
        \\test "spawns" {
        \\    var tmp = testing.tmpDir(.{});
        \\    _ = try helpers.builtJig(arena, io);
        \\}
        \\test "binds" {
        \\    _ = try runtime.Socket.listen(gpa, io, dir, .{});
        \\    var tmp = std.testing.tmpDir(.{});
        \\}
        \\
    );
    const advice = ": use testing.TempDir, whose path fits in a Unix socket address";
    try testing.expectEqualDeep(&[_][]const u8{
        "J014: src/app/x.zig:2: tmpDir in a test that calls builtJig" ++ advice,
        "J014: src/app/x.zig:7: tmpDir in a test that calls Socket.listen" ++ advice,
    }, lines);
}

test "tmpDir is allowed in other tests, and so is TempDir in every test" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const lines = try found(arena_state.allocator(), "app/x.zig",
        \\test "files" {
        \\    var tmp = testing.tmpDir(.{});
        \\    abort.listen(io, &listener);
        \\}
        \\test "spawns" {
        \\    var tmp: helpers.TempDir = try .init(io);
        \\    _ = try helpers.builtJig(arena, io);
        \\}
        \\
    );
    try testing.expectEqual(0, lines.len);
}

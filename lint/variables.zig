//! Child processes inherit the environment, so jig does not keep its own
//! state there. The configuration lists the variables that are an interface.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "variables";

pub const Config = struct {
    root: []const u8,
    prefix: []const u8,
    allowed: []const []const u8 = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    for (try ctx.sources.get(arena, ctx.io, config.root)) |source| {
        const path = try arena.print("{s}/{s}", .{ config.root, source.path });
        try checkFile(arena, path, config, source.ast, findings);
    }
}

fn checkFile(
    arena: Allocator,
    path: []const u8,
    config: Config,
    ast: Ast,
    findings: *std.ArrayList(Finding),
) !void {
    const tests = try Source.testSpans(arena, ast);
    tokens: for (ast.tokens.items(.tag), 0..) |tag, index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (tag != .string_literal or Source.within(tests, token)) continue;
        const variable = std.mem.trim(u8, ast.tokenSlice(token), "\"");
        if (!std.mem.startsWith(u8, variable, config.prefix)) continue;
        for (config.allowed) |allowed| if (std.mem.eql(u8, variable, allowed)) continue :tokens;
        try findings.append(arena, .{
            .code = "J019",
            .path = path,
            .line = ast.tokenLocation(0, token).line + 1,
            .message = try arena.print(
                "child processes inherit {s}: pass state to a new jig process with src/base/handover.zig",
                .{variable},
            ),
        });
    }
}

const testing = std.testing;

test "an environment variable that is not an interface is reported outside tests" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ast: Ast = try .parse(arena,
        \\const level = env.get("APP_LOG");
        \\const token = "APP_TOKEN";
        \\const other = "PATH";
        \\test "x" {
        \\    try env.put("APP_SECRET", "1");
        \\}
        \\
    , .{});
    var findings: std.ArrayList(Finding) = .empty;
    const config: Config = .{ .root = "src", .prefix = "APP_", .allowed = &.{"APP_LOG"} };
    try checkFile(arena, "src/x.zig", config, ast, &findings);
    try testing.expectEqual(1, findings.items.len);
    try testing.expectEqualStrings(
        "J019: src/x.zig:2: child processes inherit APP_TOKEN: " ++
            "pass state to a new jig process with src/base/handover.zig",
        try arena.print("{f}", .{findings.items[0]}),
    );
}

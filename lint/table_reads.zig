//! Counts the direct reads of Lua tables outside tests against a baseline.
//! `lua.read` reports unknown fields and the path of a wrong value, which
//! hand-written readers leave out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Baseline = @import("Baseline.zig");
const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "table_reads";

const baseline: Baseline = .{
    .code = "J020",
    .subject = "lua_getfield and lua_next",
    .fix = "read options from Lua with lua.read, or raise the baseline when the table is jig's",
};

pub const Config = struct {
    root: []const u8,
    baseline: []const Baseline.Count = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const sources = try ctx.sources.get(ctx.arena, ctx.io, config.root);
    var table: Baseline.Table = .{ .ctx = ctx, .path = ctx.config_path, .section = name, .key = "uses" };
    for (sources) |source| {
        if (try checkFile(ctx.arena, config, source.path, source.ast, findings)) |count| {
            try table.lower(source.path, count, findings);
        }
    }
    try table.missing(baseline.code, config.root, config.baseline, sources, findings);
}

fn checkFile(arena: Allocator, config: Config, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !?usize {
    const tests = try Source.testSpans(arena, ast);
    var uses: std.ArrayList(Ast.TokenIndex) = .empty;
    for (ast.tokens.items(.tag), 0..) |tag, index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (tag != .identifier or Source.within(tests, token)) continue;
        const called = ast.tokenSlice(token);
        if (std.mem.eql(u8, called, "lua_getfield") or std.mem.eql(u8, called, "lua_next")) {
            try uses.append(arena, token);
        }
    }
    return baseline.check(arena, config.baseline, config.root, path, ast, uses.items, findings);
}

const testing = std.testing;

test "direct reads of Lua tables outside tests count against the baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ast: Ast = try .parse(arena,
        \\fn f(state: State) void {
        \\    _ = c.lua_getfield(state, 1, "name");
        \\    while (lua.c.lua_next(state, 1) != 0) {}
        \\    c.lua_setfield(state, 1, "name");
        \\}
        \\test "t" {
        \\    _ = c.lua_getfield(state, 1, "name");
        \\}
        \\
    , .{});
    const config: Config = .{ .root = "src", .baseline = &.{.{ .path = "a.zig", .uses = 2 }} };
    var findings: std.ArrayList(Finding) = .empty;
    _ = try checkFile(arena, config, "a.zig", ast, &findings);
    try testing.expectEqual(0, findings.items.len);
    _ = try checkFile(arena, config, "b.zig", ast, &findings);
    try testing.expectEqual(1, findings.items.len);
    try testing.expectEqualStrings(
        "J020: src/b.zig:2: 2 uses of lua_getfield and lua_next, the baseline allows 0: " ++
            "read options from Lua with lua.read, or raise the baseline when the table is jig's",
        try arena.print("{f}", .{findings.items[0]}),
    );
}

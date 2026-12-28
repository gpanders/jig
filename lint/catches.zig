const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "catches";

pub const Config = struct {
    root: []const u8,
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    for (try Source.all(arena, io, config.root)) |source| {
        const path = try arena.print("{s}/{s}", .{ config.root, source.path });
        try checkFile(arena, path, source.ast, findings);
    }
}

const pattern = [_]std.zig.Token.Tag{
    .keyword_catch, .pipe,    .identifier,   .pipe,                      .keyword_switch, .l_paren, .identifier,
    .r_paren,       .l_brace, .keyword_else, .equal_angle_bracket_right, .l_brace,        .r_brace,
};

fn checkFile(arena: Allocator, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !void {
    const tags = ast.tokens.items(.tag);
    for (0..tags.len) |index| {
        const rest = tags[index..];
        if (rest.len < pattern.len or !std.mem.eql(std.zig.Token.Tag, rest[0..pattern.len], &pattern)) continue;
        const close = if (rest.len > pattern.len and rest[pattern.len] == .comma) pattern.len + 1 else pattern.len;
        if (close >= rest.len or rest[close] != .r_brace) continue;
        try findings.append(arena, .{
            .code = "J006",
            .path = path,
            .line = ast.tokenLocation(0, @intCast(index)).line + 1,
            .message = "this catch drops every error: propagate it, " ++
                "or use catch {} with a // ziglint-ignore: Z026 directive",
        });
    }
}

const testing = std.testing;

fn found(arena: Allocator, source: [:0]const u8) ![]const Finding {
    var findings: std.ArrayList(Finding) = .empty;
    try checkFile(arena, "src/x.zig", try Ast.parse(arena, source, .{}), &findings);
    return findings.items;
}

test "a catch that switches on the error only to drop it is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const findings = try found(arena,
        \\fn f() void {
        \\    g() catch |err| switch (err) {
        \\        else => {},
        \\    };
        \\    g() catch |e| switch (e) { else => {} };
        \\}
        \\
    );
    try testing.expectEqual(2, findings.len);
    try testing.expectEqualStrings(
        "J006: src/x.zig:2: this catch drops every error: propagate it, " ++
            "or use catch {} with a // ziglint-ignore: Z026 directive",
        try arena.print("{f}", .{findings[0]}),
    );
    try testing.expectEqual(5, findings[1].line);
}

test "a catch that handles some errors or drops them with catch {} is not reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const findings = try found(arena_state.allocator(),
        \\fn f() void {
        \\    g() catch |err| switch (err) {
        \\        error.Closed => {},
        \\        else => {},
        \\    };
        \\    g() catch {};
        \\    g() catch |err| switch (err) { else => return };
        \\}
        \\
    );
    try testing.expectEqual(0, findings.len);
}

//! Allows `std.testing.io` only in the body of a test, outside any function.
//! A helper then receives its `Io` from the test, so the test can pass the
//! `Io` of a simulated world instead.

const std = @import("std");
const Io = std.Io;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "test_io";

pub const Count = struct {
    path: []const u8,
    uses: u32,
};

pub const Config = struct {
    root: []const u8,
    baseline: []const Count = &.{},
};

pub fn check(arena: Allocator, io: Io, config: Config, findings: *std.ArrayList(Finding)) !void {
    for (try Source.all(arena, io, config.root)) |source| {
        try checkFile(arena, config, source.path, source.ast, findings);
    }
}

const Span = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,

    fn holds(self: Span, token: Ast.TokenIndex) bool {
        return self.first <= token and token <= self.last;
    }
};

fn checkFile(arena: Allocator, config: Config, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !void {
    const tags = ast.tokens.items(.tag);
    var aliases: std.ArrayList([]const u8) = .empty;
    for (tags, 0..) |tag, index| {
        if (tag != .keyword_const or index + 6 >= tags.len) continue;
        if (tags[index + 1] != .identifier or tags[index + 2] != .equal) continue;
        if (!isStdTesting(ast, @intCast(index + 3)) or tags[index + 6] != .semicolon) continue;
        try aliases.append(arena, ast.tokenSlice(@intCast(index + 1)));
    }

    var tests: std.ArrayList(Span) = .empty;
    var functions: std.ArrayList(Span) = .empty;
    for (ast.nodes.items(.tag), 0..) |tag, index| {
        const spans = switch (tag) {
            .test_decl => &tests,
            .fn_decl => &functions,
            else => continue,
        };
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        try spans.append(arena, .{ .first = ast.firstToken(node), .last = ast.lastToken(node) });
    }

    var uses: u32 = 0;
    var first: ?Ast.TokenIndex = null;
    for (0..tags.len) |index| {
        const token: Ast.TokenIndex = @intCast(index);
        const field = if (isStdTesting(ast, token))
            token + 4
        else if (isAlias(ast, aliases.items, token))
            token + 2
        else
            continue;
        if (field >= tags.len or tags[field] != .identifier or !std.mem.eql(u8, ast.tokenSlice(field), "io")) continue;
        if (tags[field - 1] != .period) continue;
        if (within(tests.items, token) and !within(functions.items, token)) continue;
        uses += 1;
        if (first == null) first = token;
    }

    const allowed = for (config.baseline) |entry| {
        if (std.mem.eql(u8, entry.path, path)) break entry.uses;
    } else 0;
    if (uses == allowed) return;

    const fix = if (uses > allowed)
        "pass the Io to the function as a parameter or a field"
    else
        "lower it in lint/config.zon";
    try findings.append(arena, .{
        .code = "J009",
        .path = try arena.print("{s}/{s}", .{ config.root, path }),
        .line = if (first) |token| ast.tokenLocation(0, token).line + 1 else 1,
        .message = try arena.print("{d} uses of std.testing.io outside a test body, the baseline allows {d}: {s}", .{
            uses,
            allowed,
            fix,
        }),
    });
}

/// Whether `std.testing` starts at `token`.
fn isStdTesting(ast: Ast, token: Ast.TokenIndex) bool {
    const tags = ast.tokens.items(.tag);
    if (token + 2 >= tags.len or tags[token] != .identifier or tags[token + 1] != .period) return false;
    if (token > 0 and tags[token - 1] == .period) return false;
    return std.mem.eql(u8, ast.tokenSlice(token), "std") and tags[token + 2] == .identifier and
        std.mem.eql(u8, ast.tokenSlice(token + 2), "testing");
}

/// Whether an alias of `std.testing` starts a field access at `token`.
fn isAlias(ast: Ast, aliases: []const []const u8, token: Ast.TokenIndex) bool {
    const tags = ast.tokens.items(.tag);
    if (token + 1 >= tags.len or tags[token] != .identifier or tags[token + 1] != .period) return false;
    if (token > 0 and tags[token - 1] == .period) return false;
    for (aliases) |alias| {
        if (std.mem.eql(u8, alias, ast.tokenSlice(token))) return true;
    }

    return false;
}

fn within(spans: []const Span, token: Ast.TokenIndex) bool {
    for (spans) |span| {
        if (span.holds(token)) return true;
    }

    return false;
}

const testing = std.testing;

const test_config: Config = .{
    .root = "src",
    .baseline = &.{.{ .path = "core/core.zig", .uses = 3 }},
};

fn found(arena: Allocator, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    try checkFile(arena, test_config, path, try Ast.parse(arena, source, .{}), &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

const sample =
    \\const std = @import("std");
    \\const testing = std.testing;
    \\const io_for_tests = testing.io;
    \\fn helper() void {
    \\    _ = testing.io;
    \\}
    \\test "t" {
    \\    _ = testing.io;
    \\    _ = std.testing.io;
    \\    const S = struct {
    \\        fn f() void {
    \\            _ = std.testing.io;
    \\        }
    \\    };
    \\    _ = S;
    \\    _ = testing.allocator;
    \\}
    \\
;

test "std.testing.io outside a test body or in any function counts against the baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(0, (try found(arena, "core/core.zig", sample)).len);

    const lines = try found(arena, "tui/tui.zig", sample);
    try testing.expectEqual(1, lines.len);
    try testing.expectEqualStrings(
        "J009: src/tui/tui.zig:3: 3 uses of std.testing.io outside a test body, the baseline allows 0: " ++
            "pass the Io to the function as a parameter or a field",
        lines[0],
    );
}

test "a file below its baseline is reported so the baseline only goes down" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const lines = try found(arena_state.allocator(), "core/core.zig",
        \\const std = @import("std");
        \\fn helper() void {
        \\    _ = std.testing.io;
        \\}
        \\
    );
    try testing.expectEqual(1, lines.len);
    try testing.expectEqualStrings(
        "J009: src/core/core.zig:3: 1 uses of std.testing.io outside a test body, the baseline allows 3: " ++
            "lower it in lint/config.zon",
        lines[0],
    );
}

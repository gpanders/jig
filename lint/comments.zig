const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Baseline = @import("Baseline.zig");
const Context = @import("Context.zig");
const Finding = @import("Finding.zig");

pub const name = "comments";

pub const Config = struct {
    root: []const u8,
    data: []const u8,
};

pub const Data = struct {
    baseline: []const Count = &.{},
};

pub const Count = struct {
    path: []const u8,
    lines: u32,
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    const data = try readData(arena, io, config.data);
    const sources = try ctx.sources.get(arena, io, config.root);
    var table: Baseline.Table = .{ .ctx = ctx, .path = config.data, .key = "lines" };
    for (sources) |source| {
        if (try checkFile(arena, config, data, source.path, source.ast, findings)) |count| {
            try table.lower(source.path, count, findings);
        }
    }
    try table.missing(code, config.root, data.baseline, sources, findings);
}

fn readData(arena: Allocator, io: Io, path: []const u8) !Data {
    const text = try Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(16 << 20), .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Data, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            diagnostics.log(path);
            return err;
        },
    };
}

fn allowed(data: Data, path: []const u8) u32 {
    return for (data.baseline) |entry| {
        if (std.mem.eql(u8, entry.path, path)) break entry.lines;
    } else 0;
}

const code = "J004";

fn checkFile(
    arena: Allocator,
    config: Config,
    data: Data,
    path: []const u8,
    ast: Ast,
    findings: *std.ArrayList(Finding),
) Allocator.Error!?usize {
    const counted = try commentLines(arena, ast);
    const limit = allowed(data, path);
    if (counted.len == limit) return null;

    const fix = if (counted.len > limit)
        "remove the new comments"
    else
        try arena.print("lower it in {s}", .{config.data});
    try findings.append(arena, .{
        .code = code,
        .path = try arena.print("{s}/{s}", .{ config.root, path }),
        .line = if (counted.len > 0) counted[0] else 1,
        .message = try arena.print("{d} comment lines, the baseline allows {d}: {s}", .{
            counted.len,
            limit,
            fix,
        }),
    });
    return if (counted.len < limit) counted.len else null;
}

/// Returns the line number of each comment.
fn commentLines(arena: Allocator, ast: Ast) Allocator.Error![]const usize {
    var counted: std.ArrayList(usize) = .empty;
    var number: usize = 1;
    var position: usize = 0;
    var gap_start: usize = 0;
    for (ast.tokens.items(.start), 0..) |start, index| {
        var gap_number = number + std.mem.countScalar(u8, ast.source[position..gap_start], '\n');
        var gap = std.mem.splitScalar(u8, ast.source[gap_start..start], '\n');
        while (gap.next()) |line| : (gap_number += 1) {
            const at = std.mem.find(u8, line, "//") orelse continue;
            if (std.mem.startsWith(u8, line[at..], "// ziglint-ignore")) continue;
            if (std.mem.startsWith(u8, line[at..], "// lint-ignore")) continue;
            try counted.append(arena, gap_number);
        }

        number += std.mem.countScalar(u8, ast.source[position..start], '\n');
        position = start;
        gap_start = start + ast.tokenSlice(@intCast(index)).len;
    }

    return counted.items;
}

const testing = std.testing;

const test_config: Config = .{ .root = "src", .data = "lint/comments.zon" };

fn findingsOf(arena: Allocator, data: Data, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    const ast: Ast = try .parse(arena, source, .{});
    var findings: std.ArrayList(Finding) = .empty;
    _ = try checkFile(arena, test_config, data, path, ast, &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

const sample =
    \\//! A module doc comment.
    \\const std = @import("std");
    \\
    \\/// A doc comment.
    \\pub fn f() []const u8 {
    \\    // A plain comment.
    \\    const a = "// not a comment";
    \\    // ziglint-ignore: Z026
    \\    return a ++
    \\        \\// not a comment either
    \\    ; // A trailing comment.
    \\}
    \\
;

test "plain comments count, while doc comments, text in strings and ziglint directives do not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try findingsOf(arena_state.allocator(), .{}, "tools/x.zig", sample);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(
        "J004: src/tools/x.zig:6: 2 comment lines, the baseline allows 0: remove the new comments",
        found[0],
    );
}

test "a file at its baseline passes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const data: Data = .{ .baseline = &.{.{ .path = "tools/x.zig", .lines = 2 }} };
    try testing.expectEqual(0, (try findingsOf(arena_state.allocator(), data, "tools/x.zig", sample)).len);
}

test "a file below its baseline is reported so that the baseline drops" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const data: Data = .{ .baseline = &.{.{ .path = "tools/x.zig", .lines = 6 }} };
    const found = try findingsOf(arena_state.allocator(), data, "tools/x.zig", sample);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(
        "J004: src/tools/x.zig:6: 2 comment lines, the baseline allows 6: lower it in lint/comments.zon",
        found[0],
    );
}

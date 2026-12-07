const std = @import("std");
const Io = std.Io;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "comments";

pub const Config = struct {
    root: []const u8,
    doc_exempt: []const []const u8 = &.{},
    data: []const u8,
    agent: []const u8 = "agent",
};

pub const Data = struct {
    baseline: []const Count = &.{},
    approved: []const Approved = &.{},
};

pub const Count = struct {
    path: []const u8,
    lines: u32,
};

pub const Approved = struct {
    path: []const u8,
    hash: u64,
};

pub fn check(arena: Allocator, io: Io, config: Config, findings: *std.ArrayList(Finding)) !void {
    const data = try readData(arena, io, config.data);
    const sources = try Source.all(arena, io, config.root);
    for (sources) |source| try checkFile(arena, config, data, source.path, source.ast, findings);
    for (data.baseline) |entry| {
        for (sources) |source| {
            if (std.mem.eql(u8, source.path, entry.path)) break;
        } else try findings.append(arena, .{
            .code = code,
            .path = config.data,
            .line = 1,
            .message = try arena.print("the baseline names {s}/{s}, which does not exist (D-69)", .{
                config.root,
                entry.path,
            }),
        });
    }
}

pub fn readData(arena: Allocator, io: Io, path: []const u8) !Data {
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

pub fn allowed(data: Data, path: []const u8) u32 {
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
) Allocator.Error!void {
    const counted = try commentLines(arena, config, data, path, ast);
    const limit = allowed(data, path);
    if (counted.len == limit) return;

    const fix = if (counted.len > limit)
        "remove the new comments"
    else
        try arena.print("lower it in {s}", .{config.data});
    try findings.append(arena, .{
        .code = code,
        .path = try arena.print("{s}/{s}", .{ config.root, path }),
        .line = if (counted.len > 0) counted[0].number else 1,
        .message = try arena.print("{d} comment lines, the baseline allows {d}: {s} (D-69)", .{
            counted.len,
            limit,
            fix,
        }),
    });
}

pub const Line = struct {
    number: usize,
    hash: u64,
};

pub fn commentLines(
    arena: Allocator,
    config: Config,
    data: Data,
    path: []const u8,
    ast: Ast,
) Allocator.Error![]const Line {
    const exempt = for (config.doc_exempt) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) break true;
    } else false;
    var counted: std.ArrayList(Line) = .empty;
    var number: usize = 1;
    var position: usize = 0;
    var gap_start: usize = 0;
    for (ast.tokens.items(.tag), ast.tokens.items(.start), 0..) |tag, start, index| {
        var gap_number = number + std.mem.countScalar(u8, ast.source[position..gap_start], '\n');
        var gap = std.mem.splitScalar(u8, ast.source[gap_start..start], '\n');
        while (gap.next()) |line| : (gap_number += 1) {
            const at = std.mem.find(u8, line, "//") orelse continue;
            if (std.mem.startsWith(u8, line[at..], "// ziglint-ignore")) continue;
            try add(arena, &counted, data, path, line, gap_number);
        }

        number += std.mem.countScalar(u8, ast.source[position..start], '\n');
        position = start;
        const slice = ast.tokenSlice(@intCast(index));
        switch (tag) {
            .doc_comment, .container_doc_comment => if (!exempt) try add(arena, &counted, data, path, slice, number),
            else => {},
        }

        gap_start = start + slice.len;
    }

    return counted.items;
}

fn add(
    arena: Allocator,
    counted: *std.ArrayList(Line),
    data: Data,
    path: []const u8,
    line: []const u8,
    number: usize,
) Allocator.Error!void {
    const hash = hashLine(line);
    for (data.approved) |entry| {
        if (entry.hash == hash and std.mem.eql(u8, entry.path, path)) return;
    }

    try counted.append(arena, .{ .number = number, .hash = hash });
}

pub fn hashLine(line: []const u8) u64 {
    return std.hash.Wyhash.hash(0, std.mem.trim(u8, line, " \t\r"));
}

const testing = std.testing;

const test_config: Config = .{ .root = "src", .doc_exempt = &.{"protocol/"}, .data = "lint/comments.zon" };

fn findingsOf(arena: Allocator, data: Data, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    const ast = try Ast.parse(arena, source, .{});
    var findings: std.ArrayList(Finding) = .empty;
    try checkFile(arena, test_config, data, path, ast, &findings);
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

test "plain and doc comments count, while text in strings and ziglint directives do not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try findingsOf(arena_state.allocator(), .{}, "tools/x.zig", sample);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(
        "J004: src/tools/x.zig:1: 4 comment lines, the baseline allows 0: remove the new comments (D-69)",
        found[0],
    );
}

test "doc comments in an exempt path do not count, and plain comments there do" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try findingsOf(arena_state.allocator(), .{}, "protocol/x.zig", sample);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(
        "J004: src/protocol/x.zig:6: 2 comment lines, the baseline allows 0: remove the new comments (D-69)",
        found[0],
    );
}

test "a file at its baseline passes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const data: Data = .{ .baseline = &.{.{ .path = "tools/x.zig", .lines = 4 }} };
    try testing.expectEqual(0, (try findingsOf(arena_state.allocator(), data, "tools/x.zig", sample)).len);
}

test "a file below its baseline is reported so that the baseline drops" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const data: Data = .{ .baseline = &.{.{ .path = "tools/x.zig", .lines = 6 }} };
    const found = try findingsOf(arena_state.allocator(), data, "tools/x.zig", sample);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(
        "J004: src/tools/x.zig:1: 4 comment lines, the baseline allows 6: lower it in lint/comments.zon (D-69)",
        found[0],
    );
}

test "an approved comment line does not count" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const data: Data = .{
        .baseline = &.{.{ .path = "tools/x.zig", .lines = 3 }},
        .approved = &.{.{ .path = "tools/x.zig", .hash = hashLine("  // A plain comment.") }},
    };
    try testing.expectEqual(0, (try findingsOf(arena_state.allocator(), data, "tools/x.zig", sample)).len);
    const elsewhere: Data = .{
        .baseline = &.{.{ .path = "tools/y.zig", .lines = 3 }},
        .approved = &.{.{ .path = "tools/x.zig", .hash = hashLine("// A plain comment.") }},
    };
    try testing.expectEqual(1, (try findingsOf(arena_state.allocator(), elsewhere, "tools/y.zig", sample)).len);
}

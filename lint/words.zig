const std = @import("std");
const Io = std.Io;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Finding = @import("Finding.zig");
const Source = @import("Source.zig");

pub const name = "words";

pub const Word = struct {
    word: []const u8,
    use: ?[]const u8 = null,
};

pub const Allowed = struct {
    path: []const u8,
    word: []const u8,
};

pub const Config = struct {
    root: []const u8,
    docs: []const []const u8 = &.{},
    words: []const Word,
    phrases: []const []const u8 = &.{},
    allowed: []const Allowed = &.{},
};

pub fn check(arena: Allocator, io: Io, config: Config, findings: *std.ArrayList(Finding)) !void {
    for (try Source.all(arena, io, config.root)) |source| {
        const path = try arena.print("{s}/{s}", .{ config.root, source.path });
        try checkZig(arena, config, path, source.ast, findings);
    }

    for (config.docs) |root| {
        var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".md")) continue;
            const path = try arena.print("{s}/{s}", .{ root, entry.path });
            std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
            const text = try dir.readFileAlloc(io, entry.path, arena, .limited(16 << 20));
            try checkMarkdown(arena, config, path, text, findings);
        }
    }
}

const code = "J005";

fn checkZig(arena: Allocator, config: Config, path: []const u8, ast: Ast, findings: *std.ArrayList(Finding)) !void {
    var line: usize = 1;
    var position: usize = 0;
    var gap_start: usize = 0;
    for (ast.tokens.items(.tag), ast.tokens.items(.start), 0..) |tag, start, index| {
        var gap_line = line + std.mem.countScalar(u8, ast.source[position..gap_start], '\n');
        var lines = std.mem.splitScalar(u8, ast.source[gap_start..start], '\n');
        while (lines.next()) |text| : (gap_line += 1) {
            const at = std.mem.find(u8, text, "//") orelse continue;
            try scanProse(arena, config, path, gap_line, text[at..], findings);
        }

        line += std.mem.countScalar(u8, ast.source[position..start], '\n');
        position = start;
        const slice = ast.tokenSlice(@intCast(index));
        switch (tag) {
            .identifier => try scanIdentifier(arena, config, path, line, slice, findings),
            .doc_comment, .container_doc_comment => try scanProse(arena, config, path, line, slice, findings),
            else => {},
        }

        gap_start = start + slice.len;
    }
}

fn checkMarkdown(
    arena: Allocator,
    config: Config,
    path: []const u8,
    text: []const u8,
    findings: *std.ArrayList(Finding),
) !void {
    var fenced = false;
    var number: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        number += 1;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) {
            fenced = !fenced;
            continue;
        }

        if (fenced) continue;
        const prose = try arena.dupe(u8, line);
        var in_code = false;
        for (prose) |*byte| {
            if (byte.* == '`') in_code = !in_code;
            if (in_code or byte.* == '`') byte.* = ' ';
        }

        try scanProse(arena, config, path, number, prose, findings);
    }
}

fn scanProse(
    arena: Allocator,
    config: Config,
    path: []const u8,
    line: usize,
    text: []const u8,
    findings: *std.ArrayList(Finding),
) !void {
    const prose = try arena.dupe(u8, text);
    for (config.phrases) |phrase| {
        var from: usize = 0;
        while (std.mem.findPos(u8, prose, from, phrase)) |at| : (from = at + phrase.len) {
            @memset(prose[at..][0..phrase.len], ' ');
        }
    }

    var start: usize = 0;
    for (prose, 0..) |byte, index| {
        if (std.ascii.isAlphabetic(byte)) continue;
        try report(arena, config, path, line, prose[start..index], findings);
        start = index + 1;
    }

    try report(arena, config, path, line, prose[start..], findings);
}

fn scanIdentifier(
    arena: Allocator,
    config: Config,
    path: []const u8,
    line: usize,
    identifier: []const u8,
    findings: *std.ArrayList(Finding),
) !void {
    var start: usize = 0;
    for (identifier, 0..) |byte, index| {
        const splits = !std.ascii.isAlphabetic(byte) or
            (index > start and std.ascii.isUpper(byte) and std.ascii.isLower(identifier[index - 1]));
        if (!splits) continue;
        try report(arena, config, path, line, identifier[start..index], findings);
        start = if (std.ascii.isAlphabetic(byte)) index else index + 1;
    }

    try report(arena, config, path, line, identifier[start..], findings);
}

fn report(
    arena: Allocator,
    config: Config,
    path: []const u8,
    line: usize,
    word: []const u8,
    findings: *std.ArrayList(Finding),
) !void {
    if (word.len == 0) return;
    const listed = for (config.words) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.word, word)) break entry;
    } else return;
    for (config.allowed) |entry| {
        if (std.mem.eql(u8, entry.path, path) and std.mem.eql(u8, entry.word, listed.word)) return;
    }

    try findings.append(arena, .{
        .code = code,
        .path = path,
        .line = line,
        .message = try arena.print("{s} is a human verb (D-8, D-9, D-17): use {s}", .{
            listed.word,
            listed.use orelse "a literal verb",
        }),
    });
}

const testing = std.testing;

const test_config: Config = .{
    .root = "src",
    .words = &.{
        .{ .word = "forget", .use = "drop, clear or remove" },
        .{ .word = "sees" },
        .{ .word = "tells" },
    },
    .phrases = &.{"fire-and-forget"},
    .allowed = &.{.{ .path = "docs/a.md", .word = "tells" }},
};

fn render(arena: Allocator, findings: []const Finding) ![]const []const u8 {
    const lines = try arena.alloc([]const u8, findings.len);
    for (findings, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

fn zigFindings(arena: Allocator, path: []const u8, source: [:0]const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    try checkZig(arena, test_config, path, try Ast.parse(arena, source, .{}), &findings);
    return render(arena, findings.items);
}

fn markdownFindings(arena: Allocator, path: []const u8, text: []const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    try checkMarkdown(arena, test_config, path, text, &findings);
    return render(arena, findings.items);
}

test "a listed word in an identifier is reported with its replacement" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try zigFindings(arena_state.allocator(), "src/x.zig",
        \\const seen = 0;
        \\fn forgetFrames() void {}
        \\fn clear_forget_list() void {}
        \\fn forgotten() void {}
        \\
    );
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings(
        "J005: src/x.zig:2: forget is a human verb (D-8, D-9, D-17): use drop, clear or remove",
        found[0],
    );
    try testing.expectEqualStrings(
        "J005: src/x.zig:3: forget is a human verb (D-8, D-9, D-17): use drop, clear or remove",
        found[1],
    );
}

test "comments and doc comments are checked, and strings and allowed phrases are not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try zigFindings(arena_state.allocator(), "src/x.zig",
        \\//! Runs fire-and-forget work.
        \\/// The model sees the result.
        \\const prompt = "the model sees this";
        \\const a = 1; // It tells the UI.
        \\
    );
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings(
        "J005: src/x.zig:2: sees is a human verb (D-8, D-9, D-17): use a literal verb",
        found[0],
    );
    try testing.expectEqualStrings(
        "J005: src/x.zig:4: tells is a human verb (D-8, D-9, D-17): use a literal verb",
        found[1],
    );
}

test "markdown prose is checked, and code blocks and code spans are not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try markdownFindings(arena_state.allocator(), "docs/b.md",
        \\The core tells the UI.
        \\Run `forget` to start.
        \\
        \\```lua
        \\-- the model sees this
        \\```
        \\Each hook Sees the event.
        \\
    );
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings(
        "J005: docs/b.md:1: tells is a human verb (D-8, D-9, D-17): use a literal verb",
        found[0],
    );
    try testing.expectEqualStrings(
        "J005: docs/b.md:7: sees is a human verb (D-8, D-9, D-17): use a literal verb",
        found[1],
    );
}

test "an allowed word passes only in its file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(0, (try markdownFindings(arena, "docs/a.md", "The user tells jig.\n")).len);
    try testing.expectEqual(1, (try markdownFindings(arena, "docs/c.md", "The user tells jig.\n")).len);
}

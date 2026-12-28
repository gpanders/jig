const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");

pub const name = "paths";

pub const Allowed = struct {
    path: []const u8,
    target: []const u8,
};

pub const Config = struct {
    files: []const []const u8 = &.{},
    docs: []const []const u8 = &.{},
    prefixes: []const []const u8,
    allowed: []const Allowed = &.{},
};

pub fn check(ctx: Context, config: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    const cwd: Io.Dir = .cwd();
    for (config.files) |path| {
        const text = try cwd.readFileAlloc(io, path, arena, .limited(16 << 20));
        try checkMarkdown(arena, io, cwd, config, path, text, findings);
    }

    for (config.docs) |root| {
        var dir = try cwd.openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".md")) continue;
            const path = try arena.print("{s}/{s}", .{ root, entry.path });
            std.mem.replaceScalar(u8, path, Io.Dir.path.sep, '/');
            const text = try dir.readFileAlloc(io, entry.path, arena, .limited(16 << 20));
            try checkMarkdown(arena, io, cwd, config, path, text, findings);
        }
    }
}

fn checkMarkdown(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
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
        var spans = std.mem.splitScalar(u8, line, '`');
        _ = spans.next();
        while (spans.next()) |span| {
            defer _ = spans.next();
            const word = span[0 .. std.mem.findScalar(u8, span, ' ') orelse span.len];
            const target = word[0 .. std.mem.findAny(u8, word, ":#") orelse word.len];
            if (!isChecked(config, path, target)) continue;
            dir.access(io, target, .{}) catch |err| switch (err) {
                error.FileNotFound => try findings.append(arena, .{
                    .code = "J007",
                    .path = path,
                    .line = number,
                    .message = try arena.print("{s} does not exist", .{target}),
                }),
                else => |e| return e,
            };
        }
    }
}

fn isChecked(config: Config, path: []const u8, target: []const u8) bool {
    if (std.mem.findScalar(u8, target, '*') != null) return false;
    for (config.allowed) |entry| {
        if (std.mem.eql(u8, entry.path, path) and std.mem.eql(u8, entry.target, target)) return false;
    }

    for (config.prefixes) |prefix| {
        if (std.mem.startsWith(u8, target, prefix)) return true;
    }

    return false;
}

const testing = std.testing;

const test_config: Config = .{
    .prefixes = &.{ "src/", "docs/" },
    .allowed = &.{.{ .path = "docs/a.md", .target = "src/scanner.c" }},
};

fn found(arena: Allocator, dir: Io.Dir, path: []const u8, text: []const u8) ![]const []const u8 {
    var findings: std.ArrayList(Finding) = .empty;
    try checkMarkdown(arena, testing.io, dir, test_config, path, text, &findings);
    const lines = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, lines) |finding, *line| line.* = try arena.print("{f}", .{finding});
    return lines;
}

test "a code span that names a missing path is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src/base");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/base/a.zig", .data = "" });

    const lines = try found(arena, tmp.dir, "docs/b.md",
        \\See `src/base/a.zig` and `src/base`.
        \\Run `src/base/a.zig:12` or read `src/base/a.zig#top`.
        \\Files `src/base/gone.zig` and `docs/missing.md`.
        \\
    );
    try testing.expectEqual(2, lines.len);
    try testing.expectEqualStrings("J007: docs/b.md:3: src/base/gone.zig does not exist", lines[0]);
    try testing.expectEqualStrings("J007: docs/b.md:3: docs/missing.md does not exist", lines[1]);
}

test "code blocks, globs, other prefixes and allowed paths are not checked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const text =
        \\```sh
        \\cat `src/gone.zig`
        \\```
        \\Match `src/**/*.zig` or `lib/gone.zig`.
        \\Compile `src/scanner.c`.
        \\
    ;
    try testing.expectEqual(0, (try found(arena, tmp.dir, "docs/a.md", text)).len);
    try testing.expectEqual(1, (try found(arena, tmp.dir, "docs/c.md", text)).len);
}

test "only the first word of a code span is a path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/run.py", .data = "" });

    const lines = try found(arena, tmp.dir, "docs/b.md", "Run `src/run.py samples docs/x` or `src/gone.py -v`.\n");
    try testing.expectEqual(1, lines.len);
    try testing.expectEqualStrings("J007: docs/b.md:1: src/gone.py does not exist", lines[0]);
}

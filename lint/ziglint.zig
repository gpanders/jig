const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const ziglint = @import("ziglint");

const Context = @import("Context.zig");
const Finding = @import("Finding.zig");

pub const name = "ziglint";
pub const Config = struct {};

pub fn check(ctx: Context, _: Config, findings: *std.ArrayList(Finding)) !void {
    const arena = ctx.arena;
    const io = ctx.io;
    var files: std.ArrayList(Input) = .empty;
    const cwd: Io.Dir = .cwd();
    for ([_][]const u8{ "build.zig", "bench.zig", "eval.zig" }) |path| {
        try files.append(arena, .{ .path = path, .size = (try cwd.statFile(io, path, .{})).size });
    }
    for ([_][]const u8{ "src", "bench", "eval", "lint", "test" }) |root| {
        var dir = try cwd.openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walkSelectively(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.basename, "node_modules")) try walker.enter(io, entry),
            .file => if (std.mem.endsWith(u8, entry.basename, ".zig")) try files.append(arena, .{
                .path = try Io.Dir.path.join(arena, &.{ root, entry.path }),
                .size = (try entry.dir.statFile(io, entry.basename, .{})).size,
            }),
            else => {},
        };
    }

    var shards: [shard_count]Shard = @splat(.{});
    try distribute(arena, files.items, &shards);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (&shards) |*shard| group.async(io, Shard.run, .{ shard, ctx });
    try group.await(io);
    for (&shards) |*shard| {
        for (try shard.result) |d| try findings.append(arena, try finding(arena, d));
    }
}

/// Each shard parses its files' imports again, so more shards cost more CPU
/// time in total.
const shard_count = 8;

const Input = struct {
    path: []const u8,
    size: u64,

    fn larger(_: void, a: Input, b: Input) bool {
        return a.size > b.size;
    }
};

const Shard = struct {
    files: std.ArrayList(ziglint.File) = .empty,
    size: u64 = 0,
    result: anyerror![]const ziglint.Diagnostic = &.{},

    fn run(shard: *Shard, ctx: Context) void {
        shard.result = ziglint.lint(ctx.gpa, ctx.arena, ctx.io, shard.files.items, .{
            .rules = rules,
            .zig_lib_path = ctx.zig_lib_path,
            .environ_map = ctx.environ_map,
        });
    }
};

/// Assigns each file to a shard and keeps the shards' total sizes close.
fn distribute(arena: Allocator, files: []Input, shards: []Shard) !void {
    std.mem.sort(Input, files, {}, Input.larger);
    for (files) |file| {
        var smallest = &shards[0];
        for (shards[1..]) |*shard| {
            if (shard.size < smallest.size) smallest = shard;
        }
        try smallest.files.append(arena, .{ .path = file.path });
        smallest.size += file.size;
    }
}

fn finding(arena: Allocator, d: ziglint.Diagnostic) !Finding {
    const edits = try arena.alloc(Finding.Fix, d.fixes.len);
    for (edits, d.fixes) |*edit, fix| edit.* = .{
        .start = fix.start,
        .end = fix.end,
        .replacement = fix.replacement,
    };
    return .{
        .fixes = edits,
        .code = @tagName(d.rule),
        .path = d.path,
        .line = d.line,
        .column = d.column,
        .message = d.message,
    };
}

const rules: ziglint.Rule.Config = .{ .Z017 = .{ .enabled = false } };

test "lint follows imports, respects ignores and disables Z017" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "dep.zig", .data =
        \\pub const Thing = struct {
        \\    /// Deprecated: use new.
        \\    pub fn old(_: Thing) !void {}
        \\};
        \\
    });
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const file = try Io.Dir.path.join(arena, &.{ path, "main.zig" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data =
        \\const Thing = @import("dep.zig").Thing;
        \\
        \\const thing: Thing = .{};
        \\pub fn f() !void {
        \\    try thing.old(); // ziglint-ignore: Z011 -- test suppression
        \\    return try thing.old();
        \\}
        \\
    });
    const unused = try Io.Dir.path.join(arena, &.{ path, "unused.zig" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "unused.zig",
        .data = "const std = @import(\"std\");\n\npub const value=1;\n",
    });
    const files = [_]ziglint.File{ .{ .path = unused }, .{ .path = file } };
    const found = try ziglint.lint(std.testing.allocator, arena, io, &files, .{ .rules = rules });
    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqual(ziglint.Rule.Z013, found[0].rule);
    try std.testing.expectEqual(ziglint.Rule.Z011, found[1].rule);
    try std.testing.expectEqual(6, found[1].line);
    const unused_import = try finding(arena, found[0]);
    try std.testing.expectEqualStrings("Z013", unused_import.code);
    try std.testing.expectEqual(1, unused_import.fixes.len);
}

test "lint distributes files by size" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    var files = [_]Input{
        .{ .path = "a", .size = 1 },
        .{ .path = "b", .size = 5 },
        .{ .path = "c", .size = 2 },
        .{ .path = "d", .size = 3 },
    };
    var shards: [2]Shard = @splat(.{});
    try distribute(state.allocator(), &files, &shards);
    try std.testing.expectEqual(6, shards[0].size);
    try std.testing.expectEqual(5, shards[1].size);
    try std.testing.expectEqualStrings("b", shards[0].files.items[0].path);
    try std.testing.expectEqualStrings("d", shards[1].files.items[0].path);
}

const std = @import("std");
const tools = @import("../tools.zig");

pub const definition = .{
    .name = "write",
    .description =
    \\Write a file. Parent directories are created and an existing file is
    \\overwritten. The result is the number of bytes written.
    ,
    .Args = Args,
    .run = run,
};

pub const Args = struct {
    path: []const u8,
    content: []const u8,

    pub const field_docs = .{
        .path = "File path, relative to the working directory or absolute.",
        .content = "Full file content.",
    };
};

fn run(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !tools.Output {
    _ = ctx;
    _ = arena;
    _ = args;
    return error.NotImplemented;
}

const testing = std.testing;
const support = @import("test_support.zig");

test "write creates parent directories and overwrites" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.path(arena, "a/b/c.txt");

    const created = dir.call(arena, "write", try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"content\":\"hi\"}}", .{path}));
    try testing.expect(!created.is_error);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "wrote 2 bytes to {s}", .{path}), created.text);
    try testing.expectEqualStrings("hi", try dir.read(arena, "a/b/c.txt"));

    const overwritten = dir.call(arena, "write", try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"content\":\"yo\"}}", .{path}));
    try testing.expect(!overwritten.is_error);
    try testing.expectEqualStrings("yo", try dir.read(arena, "a/b/c.txt"));
}

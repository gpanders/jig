const std = @import("std");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");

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
    path: schema.String(.{ .description = "File path, relative to the working directory or absolute." }),
    content: schema.String(.{ .description = "Full file content." }),
};

fn run(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !tools.Output {
    const cwd = std.Io.Dir.cwd();
    const path = args.path.value;
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(ctx.io, parent);
    try cwd.writeFile(ctx.io, .{ .sub_path = path, .data = args.content.value });

    const text = try std.fmt.allocPrint(arena, "wrote {d} bytes to {s}", .{ args.content.value.len, path });
    return .{ .text = text, .display = text };
}
const testing = std.testing;
const support = @import("test_support.zig");

test "write creates parent directories and overwrites" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    const path = try dir.path("a/b/c.txt");

    const created = dir.call("write", .{ .path = path, .content = "hi" });
    try testing.expect(!created.is_error);
    try testing.expectEqualStrings(try std.fmt.allocPrint(dir.arena(), "wrote 2 bytes to {s}", .{path}), created.text);
    try testing.expectEqualStrings("hi", try dir.read("a/b/c.txt"));

    const overwritten = dir.call("write", .{ .path = path, .content = "yo" });
    try testing.expect(!overwritten.is_error);
    try testing.expectEqualStrings("yo", try dir.read("a/b/c.txt"));
}

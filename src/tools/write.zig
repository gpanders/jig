const std = @import("std");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");

pub const definition = .{
    .name = "write",
    .description =
    \\Write a file. Parent directories are created and an existing file is
    \\overwritten. The result is the number of bytes written.
    ,
    .prompt =
    \\- Use write for a new file, or to replace all of a file. It replaces what is there.
    \\- Parent directories are made for you.
    ,
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    path: schema.String(.{ .description = "File path, relative to the working directory or absolute." }),
    content: schema.String(.{ .description = "Full file content." }),
};

pub const Output = struct {
    /// The text the model sees.
    text: []const u8,
    bytes: usize,
};

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const path = args.path.value;
    if (path.len > 0 and std.fs.path.isSep(path[path.len - 1])) {
        return tools.pathError(ctx, arena, path, error.IsDir);
    }
    try tools.permit(ctx, arena, .write, path);
    // Opening the parent follows a symlinked directory.
    var dir = std.Io.Dir.cwd().createDirPathOpen(ctx.io, std.fs.path.dirname(path) orelse ".", .{}) catch |err| return tools.pathError(ctx, arena, path, err);
    defer dir.close(ctx.io);
    tools.replaceFile(ctx.io, arena, dir, std.fs.path.basename(path), args.content.value) catch |err| return tools.pathError(ctx, arena, path, err);

    const text = try std.fmt.allocPrint(arena, "wrote {d} bytes to {s}", .{ args.content.value.len, path });
    return .{ .text = text, .bytes = args.content.value.len };
}
const testing = std.testing;

test "write creates parent directories, follows a symlinked parent, overwrites, rejects a directory path and shows its text when expanded" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.path("a/b/c.txt");

    const created = dir.call("write", .{ .path = path, .content = "hi" });
    try testing.expect(!created.is_error);
    try testing.expectEqualStrings(try std.fmt.allocPrint(dir.arena(), "wrote 2 bytes to {s}", .{path}), created.text);
    try testing.expectEqualStrings(created.text, try tools.content.plain(dir.arena(), created.expanded));
    try testing.expectEqualStrings("2 bytes", try tools.content.plain(dir.arena(), created.summary));
    try testing.expectEqualStrings("hi", try dir.read("a/b/c.txt"));

    const overwritten = dir.call("write", .{ .path = path, .content = "yo" });
    try testing.expect(!overwritten.is_error);
    try testing.expectEqualStrings("yo", try dir.read("a/b/c.txt"));

    try dir.tmp.dir.symLink(testing.io, "a", "link", .{ .is_directory = true });
    const linked = dir.call("write", .{ .path = try dir.path("link/d.txt"), .content = "ok" });
    try testing.expect(!linked.is_error);
    try testing.expectEqualStrings("ok", try dir.read("a/d.txt"));

    try testing.expect(dir.call("write", .{ .path = try dir.path("a/e/"), .content = "no" }).is_error);
}

/// The path being written.
pub fn renderCall(arena: std.mem.Allocator, ctx: tools.RenderContext, args: Args) std.mem.Allocator.Error!tools.content.Content {
    return tools.content.text(arena, ctx.path(args.path.value));
}

/// How many bytes were written, and the text the model sees once expanded.
pub fn renderResult(arena: std.mem.Allocator, output: Output) std.mem.Allocator.Error!tools.RenderedResult {
    return .{
        .summary = try tools.content.role(arena, try std.fmt.allocPrint(arena, "{d} byte{s}", .{ output.bytes, if (output.bytes == 1) "" else "s" }), .muted),
        .expanded = try tools.content.text(arena, output.text),
    };
}

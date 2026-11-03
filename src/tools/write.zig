const std = @import("std");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");
const view_tool = @import("../view/tool.zig");

pub const definition = .{
    .name = "write",
    .description =
    \\Write a file. Parent directories are created and an existing file is
    \\overwritten. The result is the number of bytes written.
    ,
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    path: schema.String(.{ .description = "File path, relative to the working directory or absolute." }),
    content: schema.String(.{ .description = "Full file content." }),
};

pub const Details = struct {
    path: []const u8,
    bytes: usize,
};

pub const Output = struct {
    /// The text the model sees.
    text: []const u8,
    details: Details,
};

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const cwd = std.Io.Dir.cwd();
    const path = args.path.value;
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(ctx.io, parent);
    try cwd.writeFile(ctx.io, .{ .sub_path = path, .data = args.content.value });

    const text = try std.fmt.allocPrint(arena, "wrote {d} bytes to {s}", .{ args.content.value.len, path });
    return .{ .text = text, .details = .{ .path = path, .bytes = args.content.value.len } };
}
const testing = std.testing;

test "write creates parent directories and overwrites" {
    var dir = try tools.TestDir.init();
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

/// The path being written.
pub fn renderCall(ctx: view_tool.CallContext) view_tool.Error!?view_tool.Widget {
    const args = std.json.parseFromSliceLeaky(Args, ctx.arena, ctx.args_json, .{ .ignore_unknown_fields = true }) catch
        return try view_tool.callLine(ctx, ctx.args_json);
    return try view_tool.callLine(ctx, args.path.value);
}

pub fn renderResult(ctx: view_tool.ResultContext) view_tool.Error!?view_tool.Widget {
    return try view_tool.text(ctx, ctx.text);
}

//! Changes the working directory of the agent that calls it.

const std = @import("std");

const schema = @import("schema.zig");
const tools = @import("tools.zig");

pub const definition = .{
    .name = "cd",
    .icon = "folder",
    .description = "Change the working directory for relative paths, commands and context files from the next call.",
    .prompt = &.{
        "Use cd when several calls need the same directory.",
    },
    .visibility = .direct,
    .background = false,
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    path: schema.String(.{ .description = "Existing directory, absolute or relative.", .min_length = 1 }),
};

pub const Output = struct { text: []const u8, cwd: []const u8 };

pub const Data = struct { cwd: []const u8 };

pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    return .{ .cwd = output.cwd };
}

pub fn execute(
    env: tools.Env,
    turn: tools.Turn,
    detail: tools.Detail,
    arena: std.mem.Allocator,
    args: Args,
) !Output {
    const cd = turn.cd orelse {
        detail.set("cd is not available here");
        return error.Unavailable;
    };
    const resolved = try env.resolve(arena, args.path.value);
    const dir = std.Io.Dir.cwd().openDir(env.io, resolved, .{}) catch |err| {
        return tools.pathError(detail, arena, resolved, err);
    };
    defer dir.close(env.io);
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = dir.realPath(env.io, &real_buf) catch |err|
        return tools.pathError(detail, arena, resolved, err);
    const path = try arena.dupe(u8, real_buf[0..real_len]);
    cd.change(cd.ctx, path) catch |err| {
        if (err != error.NotAllowed) return tools.pathError(detail, arena, path, err);
        try detail.print("{s}: the user did not allow it", arena, .{path});
        return err;
    };
    return .{ .text = try arena.print("The working directory is now {s}.", .{path}), .cwd = path };
}

pub fn renderCall(
    arena: std.mem.Allocator,
    ctx: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.RenderedCall {
    return .{ .summary = try tools.content.text(arena, ctx.path(args.path.value)) };
}

pub fn renderResult(arena: std.mem.Allocator, _: []const u8, data: Data) std.mem.Allocator.Error!tools.RenderedResult {
    return .{ .body = try tools.content.plainBody(arena, data.cwd) };
}

test "cd renderResult places resolved cwd in body without duplicating call summary" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rendered = try renderResult(arena, "The working directory is now /tmp/work.", .{ .cwd = "/tmp/work" });
    try std.testing.expectEqual(@as(usize, 0), rendered.summary.len);
    try std.testing.expectEqual(@as(usize, 1), rendered.body.len);
    try std.testing.expectEqualStrings("/tmp/work", rendered.body[0].bundle.plain().?);
}

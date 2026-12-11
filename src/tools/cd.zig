//! Changes the working directory of the agent that calls it.

const std = @import("std");
const tools = @import("tools.zig");
const schema = @import("schema.zig");

pub const definition = .{
    .name = "cd",
    .description = "Change your working directory. Relative paths, bash commands and the context files of the " ++
        "system prompt start there from the next call on. The path is absolute or relative to the current " ++
        "working directory, and the directory must exist.",
    .prompt = &.{
        "Use cd to work in another directory, such as another workspace of the project, for more than one call.",
    },
    .visibility = .direct,
    .background = .never,
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    path: schema.String(.{ .description = "The directory to change to.", .min_length = 1 }),
};

pub const Output = struct { text: []const u8, cwd: []const u8 };

pub const Data = struct { cwd: []const u8 };

pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    return .{ .cwd = output.cwd };
}

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const cd = (if (ctx.turn) |turn| turn.cd else null) orelse {
        if (ctx.call.detail) |slot| slot.* = "cd is not available here";
        return error.Unavailable;
    };
    const resolved = try ctx.resolve(arena, args.path.value);
    const dir = std.Io.Dir.cwd().openDir(ctx.env.io, resolved, .{}) catch |err| {
        return tools.pathError(ctx, arena, resolved, err);
    };
    defer dir.close(ctx.env.io);
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = dir.realPath(ctx.env.io, &real_buf) catch |err| return tools.pathError(ctx, arena, resolved, err);
    const path = try arena.dupe(u8, real_buf[0..real_len]);
    cd.change(cd.ctx, path) catch |err| {
        if (err != error.NotAllowed) return tools.pathError(ctx, arena, path, err);
        if (ctx.call.detail) |slot| slot.* = try arena.print("{s}: the user did not allow it", .{path});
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
    return .{ .summary = try tools.content.role(arena, data.cwd, .muted) };
}

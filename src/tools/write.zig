const std = @import("std");
const builtin = @import("builtin");

const tools = @import("../tools.zig");
const Registry = @import("../registry.zig").Registry;
const schema = @import("schema.zig");

pub const definition = .{
    .name = "write",
    .description =
    \\Write a file. Parent directories are created and an existing file is
    \\overwritten. Fails for a file that is not a writable regular file with
    \\one link. The result is the number of bytes written.
    ,
    .prompt = &.{
        "Use write for a new file, or to replace all of a file. It replaces what is there.",
        "Parent directories are made for you.",
    },
    .background = .never,
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    path: schema.String(.{ .description = "File path, relative to the working directory or absolute." }),
    content: schema.String(.{ .description = "Full file content." }),
};

pub const Output = struct {
    /// The text for the model.
    text: []const u8,
    path: []const u8,
    bytes: usize,
};

/// What `resultData` returns for a write.
pub const Data = struct {
    path: []const u8,
    bytes: usize,
};

/// The path written and how many bytes it holds.
pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    return .{ .path = output.path, .bytes = output.bytes };
}

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const path = try ctx.resolve(arena, args.path.value);
    if (path.len > 0 and std.Io.Dir.path.isSep(path[path.len - 1])) {
        return tools.pathError(ctx, arena, path, error.IsDir);
    }
    try tools.permit(ctx, arena, .write, path);
    makeParents(ctx, arena, std.Io.Dir.path.dirname(path) orelse ".") catch |err| switch (err) {
        error.SandboxDenied => return err,
        else => return tools.pathError(ctx, arena, path, err),
    };
    var target = tools.Target.init(arena, ctx.io, path) catch |err| return tools.pathError(ctx, arena, path, err);
    defer target.deinit(ctx.io);
    try tools.permit(ctx, arena, .write, target.path);
    target.open(ctx.io) catch |err| return tools.pathError(ctx, arena, path, err);
    target.replace(ctx.io, args.content.value) catch |err| return tools.pathError(ctx, arena, path, err);
    // ziglint-ignore: Z026
    if (ctx.seen) |seen| seen.recordNow(ctx.io, path) catch {};

    const text = try arena.print("wrote {d} bytes to {s}", .{ args.content.value.len, path });
    return .{ .text = text, .path = path, .bytes = args.content.value.len };
}
/// Makes the missing directories of `path` one at a time. Like a path lookup,
/// it follows symlinked directories and fails when a `..` follows a missing
/// one, so it makes no directory that the path does not name. Each new
/// directory must be open to writes in the sandbox.
fn makeParents(ctx: tools.Context, arena: std.mem.Allocator, path: []const u8) !void {
    const io = ctx.io;
    const root_len = if (std.Io.Dir.path.isAbsolute(path)) std.Io.Dir.path.parsePath(path).root.len else 0;
    var dir = if (root_len > 0) try std.Io.Dir.openDirAbsolute(io, path[0..root_len], .{}) else std.Io.Dir.cwd();
    var owned = root_len > 0;
    defer if (owned) dir.close(io);
    var parts = std.mem.tokenizeAny(u8, path[root_len..], if (builtin.os.tag == .windows) "/\\" else "/");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const next = dir.openDir(io, part, .{}) catch |err| switch (err) {
            error.FileNotFound => blk: {
                var rest = parts;
                while (rest.next()) |later| {
                    if (std.mem.eql(u8, later, "..")) return error.FileNotFound;
                }
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const parent = buffer[0..try dir.realPath(io, &buffer)];
                try tools.permit(ctx, arena, .write, try std.Io.Dir.path.join(arena, &.{ parent, part }));
                dir.createDir(io, part, .default_dir) catch |e| switch (e) {
                    error.PathAlreadyExists => {},
                    else => return e,
                };
                break :blk try dir.openDir(io, part, .{});
            },
            else => return err,
        };
        if (owned) dir.close(io);
        dir = next;
        owned = true;
    }
}

const testing = std.testing;

test "write creates parents, follows parent symlinks, overwrites and rejects dirs" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.path("a/b/c.txt");

    const created = dir.call("write", .{ .path = path, .content = "hi" });
    try testing.expect(!created.is_error);
    try testing.expectEqualStrings(try dir.arena().print("wrote 2 bytes to {s}", .{path}), created.text);
    try testing.expectEqualStrings("2 bytes", try tools.content.plain(dir.arena(), created.summary));
    try testing.expectEqualStrings(
        try dir.arena().print("{{\"path\":\"{s}\",\"bytes\":2}}", .{path}),
        created.details_json,
    );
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

test "write displays written content when open or error on failure" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const path = try dir.path("a.txt");
    const args = try arena.print("{f}", .{std.json.fmt(.{ .path = path, .content = "hi\nthere\n" }, .{})});
    const call = (try dir.registry.renderCall(arena, .{ .cwd = dir.root }, "write", args)).?;
    try testing.expectEqualStrings("a.txt", try tools.content.plain(arena, call.summary));
    const code = call.body[0].bundle.code().?;
    try testing.expectEqual(@as(usize, 2), code.lines.len);
    try testing.expectEqual(@as(?u32, 1), code.lines[0].number);
    try testing.expectEqualStrings("hi", code.lines[0].text);
    try testing.expectEqual(@as(?u32, 2), code.lines[1].number);
    try testing.expectEqualStrings("there", code.lines[1].text);

    const wrote = dir.call("write", .{ .path = path, .content = "hi\nthere\n" });
    try testing.expectEqual(@as(usize, 0), wrote.body.len);
    const failed = dir.call("write", .{ .path = try dir.path("a.txt/b"), .content = "x" });
    try testing.expectEqualStrings(failed.text, failed.body[0].bundle.plain().?);

    var long: std.ArrayList(u8) = .empty;
    for (0..tools.max_output_lines + 5) |_| try long.appendSlice(arena, "x\n");
    const long_args = try arena.print("{f}", .{std.json.fmt(.{ .path = path, .content = long.items }, .{})});
    const capped = (try dir.registry.renderCall(arena, .{}, "write", long_args)).?.body;
    const more_seg = capped[capped.len - 1].bundle.segments().?;
    try testing.expectEqualStrings("5 more lines", more_seg.text);
    try testing.expectEqual(tools.content.Role.muted, more_seg.runs[0].style.role);
    try testing.expectEqual(tools.max_output_lines, capped[0].bundle.code().?.lines.len);

    // A single line longer than max_output_bytes still shows a UTF-8 prefix rather than zero lines.
    const wide = try arena.alloc(u8, tools.max_output_bytes + 100);
    @memset(wide, 'x');
    const wide_args = try std.json.Stringify.valueAlloc(arena, .{ .path = "wide.txt", .content = wide }, .{});
    const wide_view = (try dir.registry.renderCall(arena, .{}, "write", wide_args)).?.body;
    try testing.expectEqual(@as(usize, 2), wide_view.len);
    try testing.expectEqual(tools.max_output_bytes, wide_view[0].bundle.code().?.lines[0].text.len);
    try testing.expectEqualStrings("1 more line", wide_view[1].bundle.plain().?);
}

/// Renders the target path in the summary and line-numbered content when open
/// (capped at `tools.max_output_lines` or `tools.max_output_bytes`).
pub fn renderCall(
    arena: std.mem.Allocator,
    ctx: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.RenderedCall {
    const text = args.content.value;
    var end: usize = 0;
    var lines: usize = 0;
    while (end < text.len and lines < tools.max_output_lines) : (lines += 1) {
        const next = if (std.mem.findScalarPos(u8, text, end, '\n')) |newline| newline + 1 else text.len;
        if (next > tools.max_output_bytes) {
            if (end == 0) end = tools.content.cut(text, tools.max_output_bytes);
            break;
        }
        end = next;
    }
    var parts: std.ArrayList(tools.content.Part) = .empty;
    if (end > 0) {
        const language = try tools.content.languageHint(arena, args.path.value);
        const code_lines = try tools.content.codeLines(arena, text[0..end], 1);
        try parts.append(
            arena,
            try tools.content.codePart(arena, .{ .language = language, .lines = code_lines }, text[0..end]),
        );
    }
    const rest = text[end..];
    if (rest.len > 0) {
        const more = std.mem.countScalar(u8, rest, '\n') + @intFromBool(rest[rest.len - 1] != '\n');
        const note = try arena.print("{d} more line{s}", .{ more, if (more == 1) "" else "s" });
        const muted = try tools.content.role(arena, note, .muted);
        if (try tools.content.segmentsPart(arena, muted, note)) |part| try parts.append(arena, part);
    }
    return .{ .summary = try tools.content.text(arena, ctx.path(args.path.value)), .body = parts.items };
}

/// How many bytes were written. The open call shows the content.
pub fn renderResult(arena: std.mem.Allocator, _: []const u8, data: Data) std.mem.Allocator.Error!tools.RenderedResult {
    return .{
        .summary = try tools.content.role(
            arena,
            try arena.print("{d} byte{s}", .{ data.bytes, if (data.bytes == 1) "" else "s" }),
            .muted,
        ),
    };
}

test "write renderCall emits a numbered code part with the file's language hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shown = try renderCall(arena, .{ .cwd = "/tmp" }, .{
        .path = .{ .value = "src/main.zig" },
        .content = .{ .value = "const a = 1;\nconst b = 2;\n" },
    });
    try testing.expectEqual(@as(usize, 1), shown.body.len);
    const code = shown.body[0].bundle.code() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("zig", code.language);
    try testing.expectEqual(@as(usize, 2), code.lines.len);
    try testing.expectEqual(@as(?u32, 1), code.lines[0].number);
    try testing.expectEqualStrings("const a = 1;", code.lines[0].text);
    try testing.expectEqual(@as(?u32, 2), code.lines[1].number);
    try testing.expectEqualStrings("const b = 2;", code.lines[1].text);
}

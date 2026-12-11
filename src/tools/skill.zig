//! Loads a skill's instructions by name from the active skill directories.

const std = @import("std");
const tools = @import("tools.zig");
const schema = @import("schema.zig");
const skills = @import("../prompt/skills.zig");
const resources = @import("../prompt/resources.zig");
const FileCache = @import("../prompt/FileCache.zig");

pub const max_skill_bytes = 256 * 1024;

pub const definition = .{
    .name = "skill",
    .description = "Load a skill by name. Returns the skill's base directory and full SKILL.md instructions.",
    .prompt = &.{
        "Load a skill with the skill tool when a task matches its description in the skills section.",
    },
    .visibility = .direct,
    .background = .never,
    .annotations = tools.Annotations{ .read_only = true },
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    name: schema.String(.{ .description = "The name of the skill to load.", .min_length = 1 }),
};

pub const Output = struct {
    text: []const u8,
    data: Data,
};

pub const Data = struct {
    name: []const u8,
    path: []const u8,
    directory: []const u8,
    content: []const u8,
};

pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    return output.data;
}

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const source = ctx.env.skills orelse return fail("skills are not available here", ctx, arena, .{});
    const found = try skills.find(arena, ctx.env.io, source.cache, source.dirs);
    const match = for (found.skills) |entry| {
        if (std.mem.eql(u8, entry.name, args.name.value)) break entry;
    } else return notFound(ctx, arena, args.name.value, found.skills);

    try tools.permit(ctx, arena, .read, match.path);
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(ctx.env.io, match.path, .{}) catch |err|
        return tools.pathError(ctx, arena, match.path, err);
    if (stat.kind != .file) return fail("{s}: not a regular file", ctx, arena, .{match.path});
    if (stat.size > max_skill_bytes) {
        return fail("{s}: skill exceeds {d} KB limit", ctx, arena, .{ match.path, max_skill_bytes / 1024 });
    }
    const file = cwd.openFile(ctx.env.io, match.path, .{}) catch |err|
        return tools.pathError(ctx, arena, match.path, err);
    defer file.close(ctx.env.io);
    var reader = file.reader(ctx.env.io, try arena.alloc(u8, 8192));
    const raw = reader.interface.allocRemaining(arena, .limited(max_skill_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return fail(
            "{s}: skill exceeds {d} KB limit",
            ctx,
            arena,
            .{ match.path, max_skill_bytes / 1024 },
        ),
        error.ReadFailed => return tools.pathError(ctx, arena, match.path, reader.err orelse error.ReadFailed),
    };
    const body = try resources.utf8(arena, raw);
    const dir = std.Io.Dir.path.dirname(match.path) orelse "";
    const text = try arena.print("Base directory: {s}\n\n{s}", .{ dir, body });
    return .{
        .text = text,
        .data = .{
            .name = match.name,
            .path = match.path,
            .directory = dir,
            .content = body,
        },
    };
}

pub fn renderCall(
    arena: std.mem.Allocator,
    _: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.RenderedCall {
    return .{ .summary = try tools.content.text(arena, args.name.value) };
}

pub fn renderResult(
    arena: std.mem.Allocator,
    text: []const u8,
    data: Data,
) std.mem.Allocator.Error!tools.RenderedResult {
    const body_text = if (data.content.len > 0) data.content else text;
    const lines = countLines(body_text);
    const part = if (data.content.len > 0)
        try tools.content.filePart(arena, .{ .path = data.path, .start = 1 }, data.content)
    else
        try tools.content.plainPart(arena, text);
    return .{
        .summary = try tools.content.role(
            arena,
            try arena.print("{d} line{s}", .{ lines, if (lines == 1) "" else "s" }),
            .muted,
        ),
        .body = try arena.dupe(tools.content.Part, &.{part}),
    };
}

fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    return std.mem.countScalar(u8, trimmed, '\n') + 1;
}

fn notFound(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    name: []const u8,
    available: []const skills.Skill,
) error{ OutOfMemory, NotFound } {
    if (available.len == 0) {
        if (ctx.call.detail) |slot| slot.* = try arena.print("unknown skill '{s}'", .{name});
        return error.NotFound;
    }
    var names: std.ArrayList([]const u8) = try .initCapacity(arena, available.len);
    for (available) |entry| names.appendAssumeCapacity(entry.name);
    const joined = try std.mem.join(arena, ", ", names.items);
    if (ctx.call.detail) |slot| slot.* = try arena.print("unknown skill '{s}' (available: {s})", .{ name, joined });
    return error.NotFound;
}

fn fail(
    comptime fmt: []const u8,
    ctx: tools.Context,
    arena: std.mem.Allocator,
    args: anytype,
) error{ OutOfMemory, Failed } {
    if (ctx.call.detail) |slot| slot.* = try arena.print(fmt, args);
    return error.Failed;
}

const testing = std.testing;
const sandbox = @import("../sandbox/sandbox.zig");

test "skill loads matching SKILL.md with base directory and respects priority order" {
    var dir = try tools.TestDir.init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    _ = try dir.write(
        "project/pdf/SKILL.md",
        "---\nname: pdf\ndescription: Project PDF skill.\n---\nUse project scripts.\n",
    );
    _ = try dir.write(
        "global/pdf/SKILL.md",
        "---\nname: pdf\ndescription: Global PDF skill.\n---\nUse global scripts.\n",
    );
    _ = try dir.write(
        "global/notes/SKILL.md",
        "---\ndescription: Note taking.\n---\nKeep notes brief.\n",
    );

    const project = try std.Io.Dir.path.join(arena, &.{ dir.root, "project" });
    const global = try std.Io.Dir.path.join(arena, &.{ dir.root, "global" });
    var cache: FileCache = .{ .gpa = testing.allocator };
    defer cache.deinit();

    var ctx = dir.context();
    ctx.env.skills = .{ .dirs = &.{ project, global }, .cache = &cache };

    const res = dir.registry.call(ctx, arena, "skill", "{\"name\":\"pdf\"}");
    try testing.expect(!res.is_error);
    const expected_dir = try std.Io.Dir.path.join(arena, &.{ project, "pdf" });
    try testing.expect(std.mem.startsWith(u8, res.text, try arena.print("Base directory: {s}\n\n", .{expected_dir})));
    try testing.expect(std.mem.find(u8, res.text, "Use project scripts.") != null);
    try testing.expect(std.mem.find(u8, res.text, "Use global scripts.") == null);

    try testing.expectEqualStrings("5 lines", try tools.content.plain(arena, res.summary));
    try testing.expectStringEndsWith(res.body[0].file.?.path, "SKILL.md");
    try testing.expectEqual(@as(?u32, 1), res.body[0].file.?.start);

    const missing = dir.registry.call(ctx, arena, "skill", "{\"name\":\"nope\"}");
    try testing.expect(missing.is_error);
    try testing.expectEqualStrings("unknown skill 'nope' (available: notes, pdf)", missing.text);
}

test "skill respects sandbox read deny rules and fails when skills are unavailable" {
    var dir = try tools.TestDir.init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    const skill_path = try dir.write(
        "skills/secret/SKILL.md",
        "---\nname: secret\ndescription: Secret skill.\n---\nBody.\n",
    );
    const skills_dir = try std.Io.Dir.path.join(arena, &.{ dir.root, "skills" });
    var cache: FileCache = .{ .gpa = testing.allocator };
    defer cache.deinit();

    const unavailable = dir.registry.call(dir.context(), arena, "skill", "{\"name\":\"secret\"}");
    try testing.expect(unavailable.is_error);
    try testing.expectEqualStrings("skills are not available here", unavailable.text);

    var problems: std.ArrayList([]const u8) = .empty;
    const sb: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = try sandbox.build(arena, testing.io, &.{.{
            .read = .{ .deny = &.{skill_path} },
        }}, .{ .cwd = dir.root }, &problems),
    };
    var ctx = dir.context();
    ctx.env.skills = .{ .dirs = &.{skills_dir}, .cache = &cache };
    ctx.env.sandbox = &sb;

    const denied = dir.registry.call(ctx, arena, "skill", "{\"name\":\"secret\"}");
    try testing.expect(denied.is_error);
    const has_reason = std.mem.find(u8, denied.text, "denied") != null or
        std.mem.find(u8, denied.text, "sandbox") != null;
    try testing.expect(has_reason);
}

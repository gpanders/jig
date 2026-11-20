//! The system prompt of a core, made of parts so that it says only what is
//! true for the session: the base, the context files, the guidelines of the
//! tools that are registered, the skills, the sections of extensions, the
//! sandbox and the directory.

const std = @import("std");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;

/// The part that holds for every session. It names no tool, because a
/// session may not have every tool.
pub const base = @embedFile("prompt.md");

pub const Parts = struct {
    base: []const u8 = base,
    /// The section of the context files.
    context: []const u8 = "",
    /// The tools of the session, in the order of the request.
    tools: []const *const tools.Tool = &.{},
    /// The section that lists the skills.
    skills: []const u8 = "",
    /// What extensions added, in order.
    sections: []const []const u8 = &.{},
    /// What the sandbox lets the agent do. Empty without a sandbox.
    sandbox: []const u8 = "",
    cwd: []const u8,
};

/// The system prompt: each part that has text, one blank line apart.
pub fn build(arena: Allocator, parts: Parts) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try add(arena, &out, parts.base);
    try add(arena, &out, parts.context);
    var heading = false;
    for (parts.tools) |tool| {
        var list: std.ArrayList(u8) = .empty;
        for (tool.prompt) |line| {
            const item = std.mem.trim(u8, line, " \n");
            if (item.len > 0) try list.print(arena, "- {s}\n", .{item});
        }
        if (list.items.len == 0) continue;
        if (!heading) {
            try add(arena, &out, "# Tools");
            heading = true;
        }
        try add(arena, &out, try std.fmt.allocPrint(arena, "## {s}\n\n{s}", .{ tool.name, list.items }));
    }
    try add(arena, &out, parts.skills);
    for (parts.sections) |section| try add(arena, &out, section);
    try add(arena, &out, parts.sandbox);
    try add(arena, &out, try std.fmt.allocPrint(arena, "Working directory: {s}", .{parts.cwd}));
    return out.items;
}

fn add(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, text, " \n");
    if (trimmed.len == 0) return;
    if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
    try out.appendSlice(arena, trimmed);
}

const testing = std.testing;

fn noop(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
    return tools.plainResult(arena, "", false);
}

test "the prompt has the base, the context files, the guidelines of each tool that has them, the skills, the sections, the sandbox and the directory, in that order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first: tools.Tool = .{ .name = "first", .description = "", .parameters_json = "{}", .execute = noop, .prompt = &.{"Use it first.\n"} };
    const quiet: tools.Tool = .{ .name = "quiet", .description = "", .parameters_json = "{}", .execute = noop };
    const second: tools.Tool = .{ .name = "second", .description = "", .parameters_json = "{}", .execute = noop, .prompt = &.{ "one", "", "two" } };
    const text = try build(arena, .{
        .base = "You help.\n",
        .context = "# Context files\n\n<file path=\"/w/AGENTS.md\">\nRules.\n</file>",
        .tools = &.{ &first, &quiet, &second },
        .skills = "# Skills\n\n- pdf (/s/pdf/SKILL.md): PDF files.",
        .sections = &.{ "# Project\n\nKeep it small.", "" },
        .sandbox = "A sandbox limits the tools.\n",
        .cwd = "/work",
    });
    try testing.expectEqualStrings(
        \\You help.
        \\
        \\# Context files
        \\
        \\<file path="/w/AGENTS.md">
        \\Rules.
        \\</file>
        \\
        \\# Tools
        \\
        \\## first
        \\
        \\- Use it first.
        \\
        \\## second
        \\
        \\- one
        \\- two
        \\
        \\# Skills
        \\
        \\- pdf (/s/pdf/SKILL.md): PDF files.
        \\
        \\# Project
        \\
        \\Keep it small.
        \\
        \\A sandbox limits the tools.
        \\
        \\Working directory: /work
    , text);
}

test "a session without tool guidelines, sections or sandbox has the base and the directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const text = try build(arena_state.allocator(), .{ .base = "You help.", .cwd = "/work" });
    try testing.expectEqualStrings("You help.\n\nWorking directory: /work", text);
}

test "the built-in tools have their guidelines, one bullet each" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const text = try build(arena_state.allocator(), .{ .base = "", .tools = &tools.builtin, .cwd = "/work" });
    try testing.expectEqualStrings(
        \\# Tools
        \\
        \\## read
        \\
        \\- Read a file before you change it, so that you know what is there.
        \\- Read several files with several calls in one reply.
        \\- For a large file, read the lines you need with offset and limit.
        \\- Read a screenshot or another image to see it.
        \\
        \\## write
        \\
        \\- Use write for a new file, or to replace all of a file. It replaces what is there.
        \\- Parent directories are made for you.
        \\
        \\## edit
        \\
        \\- Read the file first, and copy old from what you read, without the line numbers.
        \\- Give old enough lines that it occurs once.
        \\- Put all the changes to one file in one call.
        \\
        \\## bash
        \\
        \\- Use bash for commands. Commands run in cwd (default: session working directory).
        \\- Bash commands are killed when their timeout expires (default: 120 seconds).
        \\- Filter bash command output with tools like grep, head, tail, or sed to only keep relevant output in context.
        \\- Run long bash commands with `background=true`, and check on them with job. An event arrives when a job ends.
        \\- Commands get the session id, the model and the thinking level in `JIG_SESSION_ID`, `JIG_MODEL` and `JIG_THINKING`.
        \\
        \\## job
        \\
        \\- Use job to read what a background command wrote since the last time, or to stop it.
        \\
        \\Working directory: /work
    , text);
}

test "the base names no tool, and each built-in tool has guidelines" {
    var words = std.mem.tokenizeAny(u8, base, " \n\t.,;:!?()`'\"-*_/");
    while (words.next()) |word| {
        for (tools.builtin) |tool| {
            errdefer std.debug.print("the base names {s}\n", .{tool.name});
            try testing.expect(!std.ascii.eqlIgnoreCase(word, tool.name));
        }
    }
    for (tools.builtin) |tool| {
        errdefer std.debug.print("{s} has no guidelines\n", .{tool.name});
        try testing.expect(tool.prompt.len > 0);
    }
}

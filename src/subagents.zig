//! Subagents: runs that the model starts with the `agent` tool. Each one
//! has a fresh context and answers with its last reply.

const std = @import("std");
const tools = @import("tools.zig");
const models = @import("models.zig");
const resources = @import("resources.zig");
const Latch = @import("Latch.zig");
const schema = tools.schema;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const tool_name = "agent";

/// `jig.limits`.
pub const Limits = struct {
    /// How many agents below the root run at once.
    subagents: u32 = 8,
    /// How many levels of agents the root agent can have below it.
    depth: u32 = 2,
};

/// Subagent definition: system prompt, allowed tools and model selection.
pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    /// The tools it can use. Null for the tools of the session.
    tools: ?[]const []const u8 = null,
    /// Null for the model of the session.
    model: ?[]const u8 = null,
    /// Null for the level of the session.
    thinking: ?models.Level = null,
    /// System prompt in place of Jig's base prompt. Empty keeps the base prompt.
    prompt: []const u8 = "",
    /// Its file. Empty for the built-in one.
    path: []const u8 = "",
};

/// The built-in agent, which has the base prompt and every tool. The root
/// session runs it.
pub const default: Definition = .{
    .name = "default",
    .description = "Researches a question or does a task of several steps, with the tools of the session.",
};

/// The text before each task that the `agent` tool gives.
pub const preamble =
    \\You are a subagent: another agent gave you this task. Do it with the
    \\tools you have. Your last reply is all that the other agent sees, so end
    \\with what it needs: the answer, what you changed, and what is still open.
;

/// Runs a subagent until it answers. A UI shows nothing of its run when it
/// shows nothing of the call `call_id`, which `hidden` tells. `depth` is the
/// depth of the agent that made the call. The result points into `arena`.
pub const Spawner = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        call_id: []const u8,
        hidden: bool,
        depth: u32,
        definition: *const Definition,
        task: []const u8,
    ) tools.Result,
};

/// The definitions that the `agent` tool can start. `spawner` is set
/// once the core runs; until then the tool fails.
pub const Agents = struct {
    /// Sorted by name, `default` among them.
    definitions: []const Definition = &.{default},
    spawner: ?Spawner = null,

    pub fn find(self: *const Agents, name: []const u8) ?*const Definition {
        for (self.definitions) |*definition| {
            if (std.mem.eql(u8, definition.name, name)) return definition;
        }
        return null;
    }

    /// The agent that the root session runs.
    pub fn root(self: *const Agents) *const Definition {
        return self.find(default.name) orelse &default;
    }

    /// The `agent` tool, which starts the agents of `self`.
    pub fn tool(self: *Agents) tools.Tool {
        return .{
            .name = tool_name,
            .description = description,
            .parameters_json = schema.schemaJson(Args),
            .prompt = guidelines,
            .concurrent = true,
            .ctx = self,
            .execute = execute,
            .render_call = render,
        };
    }
};

const description =
    \\Start a subagent that does one task with a fresh context and returns its
    \\last reply. It sees none of this conversation, only the prompt. Several
    \\calls of agent in one reply run at the same time.
;

const guidelines: []const []const u8 = &.{
    "Hand a task to a subagent when it needs many reads or searches whose output you do not need to keep, or when " ++
        "parts of the work do not depend on each other. Call agent several times in one reply to run them at the " ++
        "same time.",
    "Say in the prompt all that the subagent needs: the goal, the files and what to return.",
    "The section Agents lists the agents you can start.",
};

pub const Args = struct {
    description: schema.String(.{ .description = "A title of the task in three to five words.", .min_length = 1 }),
    prompt: schema.String(.{ .description = "The task, with all that the subagent needs to know.", .min_length = 1 }),
    agent: ?schema.String(.{ .description = "The name of the agent to start. Omit it for the default agent." }) = null,
};

fn execute(self_tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const self: *Agents = @ptrCast(@alignCast(self_tool.ctx.?));
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(arena, "invalid arguments for agent: it needs a description and a prompt", true);
    const name = if (args.agent) |agent| agent.value else default.name;
    const definition = self.find(name) orelse {
        const text = arena.print("there is no agent named {s}", .{name}) catch "there is no agent of that name";
        return tools.plainResult(arena, text, true);
    };
    const spawner = self.spawner orelse return tools.plainResult(arena, "subagents cannot run here", true);
    const task = arena.print("{s}\n\n{s}", .{ preamble, args.prompt.value }) catch
        return tools.plainResult(arena, "the subagent ran out of memory", true);
    return spawner.run(spawner.ctx, arena, ctx.call_id, ctx.hidden, ctx.depth, definition, task);
}

fn render(
    _: *const tools.Tool,
    _: tools.RenderContext,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!?tools.RenderedCall {
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return .{ .summary = try tools.content.text(arena, args_json) };
    const name = if (args.agent) |agent| agent.value else default.name;
    return .{
        .summary = try tools.content.text(arena, try arena.print("{s}: {s}", .{ name, args.description.value })),
        .expanded = try tools.content.text(arena, args.prompt.value),
    };
}

/// The places of agents when `init.lua` does not change them, highest
/// priority first: the project's `.agents/agents`, then the data directory,
/// the config directory and `~/.agents/agents`.
pub fn defaults(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    config_dir: ?[]const u8,
) Allocator.Error![]const []const u8 {
    return resources.places(arena, env, config_dir, "agents");
}

pub const Found = struct {
    /// Sorted by name, one for each name, `default` among them.
    definitions: []const Definition,
    /// Discovery warnings, one line each.
    notices: []const []const u8,
};

/// Loads subagent definitions from Markdown files in `dirs` (priority order)
/// plus the built-in `default` agent. Earlier duplicates shadow later ones with
/// a notice unless both resolve to the same file. A file can override `default`.
pub fn find(arena: Allocator, io: Io, dirs: []const []const u8) Allocator.Error!Found {
    var definitions: std.ArrayList(Definition) = .empty;
    var notices: std.ArrayList([]const u8) = .empty;
    for (dirs) |dir_path| {
        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            if (entry.kind == .directory or !std.mem.endsWith(u8, entry.name, ".md")) continue;
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
        std.sort.heap([]const u8, names.items, {}, lessThan);
        for (names.items) |file_name| {
            const path = try Io.Dir.path.join(arena, &.{ dir_path, file_name });
            const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const definition = try parse(arena, text, file_name[0 .. file_name.len - ".md".len], path, &notices);
            const known = for (definitions.items) |other| {
                if (std.mem.eql(u8, other.name, definition.name)) break other;
            } else null;
            if (known) |other| {
                if (try resources.samePlace(arena, io, other.path, path)) continue;
                try notices.append(
                    arena,
                    try arena.print(
                        "the agent {s} is in more than one place; using {s}, not {s}",
                        .{ other.name, other.path, path },
                    ),
                );
                continue;
            }
            try definitions.append(arena, definition);
        }
    }
    const has_default = for (definitions.items) |definition| {
        if (std.mem.eql(u8, definition.name, default.name)) break true;
    } else false;
    if (!has_default) try definitions.append(arena, default);
    std.sort.heap(Definition, definitions.items, {}, byName);
    return .{ .definitions = definitions.items, .notices = notices.items };
}

/// An agent as `jig.agents` sets it. A null field keeps the value from the
/// agent's file or from the built-in agent.
pub const Settings = struct {
    description: ?[]const u8 = null,
    tools: ?[]const []const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?models.Level = null,
    prompt: ?[]const u8 = null,
};

pub const Named = struct { name: []const u8, settings: Settings };

/// `found` with the fields that `set` names, sorted by name. An agent that
/// `found` lacks is added.
pub fn apply(arena: Allocator, found: []const Definition, set: []const Named) Allocator.Error![]const Definition {
    var definitions: std.ArrayList(Definition) = .empty;
    try definitions.appendSlice(arena, found);
    for (set) |named| {
        const definition = for (definitions.items) |*definition| {
            if (std.mem.eql(u8, definition.name, named.name)) break definition;
        } else added: {
            try definitions.append(arena, .{ .name = named.name, .description = "" });
            break :added &definitions.items[definitions.items.len - 1];
        };
        const settings = named.settings;
        if (settings.description) |text| definition.description = text;
        if (settings.tools) |names| definition.tools = names;
        if (settings.model) |id| definition.model = id;
        if (settings.thinking) |level| definition.thinking = level;
        if (settings.prompt) |text| definition.prompt = text;
    }
    std.sort.heap(Definition, definitions.items, {}, byName);
    return definitions.items;
}

const Front = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    tools: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
};

/// The agent of one file. `stem` names it when the file does not.
fn parse(
    arena: Allocator,
    text: []const u8,
    stem: []const u8,
    path: []const u8,
    notices: *std.ArrayList([]const u8),
) Allocator.Error!Definition {
    const front = resources.frontMatter(Front, text);
    var definition: Definition = .{
        .name = front.name orelse stem,
        .description = front.description orelse "",
        .model = front.model,
        .prompt = std.mem.trim(u8, resources.body(text), " \r\n"),
        .path = path,
    };
    if (front.tools) |list| definition.tools = try toolList(arena, list);
    if (front.thinking) |level| {
        definition.thinking = std.meta.stringToEnum(models.Level, level) orelse thinking: {
            try notices.append(
                arena,
                try arena.print(
                    "the agent {s} has the thinking level {s}, which is not known; it uses the level of the session",
                    .{ definition.name, level },
                ),
            );
            break :thinking null;
        };
    }
    return definition;
}

/// The names of a list such as `read, bash` or `[read, "bash"]`.
fn toolList(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    const inner = std.mem.trim(u8, text, " []");
    var names: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, inner, ',');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, " \"'");
        if (name.len > 0) try names.append(arena, name);
    }
    return names.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn byName(_: void, a: Definition, b: Definition) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The section of the system prompt that lists the agents.
pub fn section(arena: Allocator, definitions: []const Definition) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "The agents that the agent tool can start:\n");
    for (definitions) |definition| {
        var words = std.mem.tokenizeAny(u8, definition.description, " \n\t");
        try out.print(arena, "\n- {s}:", .{definition.name});
        while (words.next()) |word| try out.print(arena, " {s}", .{word});
    }
    return out.items;
}

/// Whether an agent with `allowed` can use the tool `name`.
pub fn mayUse(allowed: ?[]const []const u8, name: []const u8) bool {
    const list = allowed orelse return true;
    for (list) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

const testing = std.testing;

test "an agent file gives its name, description, tools, model, level and prompt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var notices: std.ArrayList([]const u8) = .empty;
    const definition = try parse(arena,
        \\---
        \\name: reviewer
        \\description: Reviews a change.
        \\tools: [read, "bash"]
        \\model: openai/gpt-5
        \\thinking: high
        \\---
        \\You review changes.
        \\
    , "file", "/a/reviewer.md", &notices);
    try testing.expectEqualStrings("reviewer", definition.name);
    try testing.expectEqualStrings("Reviews a change.", definition.description);
    try testing.expectEqual(2, definition.tools.?.len);
    try testing.expectEqualStrings("read", definition.tools.?[0]);
    try testing.expectEqualStrings("bash", definition.tools.?[1]);
    try testing.expectEqualStrings("openai/gpt-5", definition.model.?);
    try testing.expectEqual(models.Level.high, definition.thinking.?);
    try testing.expectEqualStrings("You review changes.", definition.prompt);
    try testing.expectEqual(0, notices.items.len);

    const plain = try parse(arena, "Just a prompt.\n", "helper", "/a/helper.md", &notices);
    try testing.expectEqualStrings("helper", plain.name);
    try testing.expectEqual(null, plain.tools);
    try testing.expectEqualStrings("Just a prompt.", plain.prompt);

    const odd = try parse(arena, "---\nthinking: lots\n---\n", "odd", "/a/odd.md", &notices);
    try testing.expectEqual(null, odd.thinking);
    try testing.expectEqual(1, notices.items.len);
}

test "higher-priority agent wins, the default agent is built in unless overridden and list sorts by name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const files = [_][2][]const u8{
        .{ "project/scout.md", "---\ndescription: The project's own.\n---\nLook around.\n" },
        .{ "global/scout.md", "---\ndescription: The global one.\n---\n" },
        .{ "global/a-writer.md", "---\ndescription: Writes.\n---\n" },
        .{ "global/notes.txt", "not an agent" },
    };
    for (files) |file| {
        if (Io.Dir.path.dirname(file[0])) |dir| try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const dirs: []const []const u8 = &.{
        try Io.Dir.path.join(arena, &.{ root, "project" }),
        try Io.Dir.path.join(arena, &.{ root, "missing" }),
        try Io.Dir.path.join(arena, &.{ root, "global" }),
        try Io.Dir.path.join(arena, &.{ root, "project" }),
        try Io.Dir.path.join(arena, &.{ root, "global", "..", "project" }),
    };
    const found = try find(arena, io, dirs);
    try testing.expectEqual(3, found.definitions.len);
    try testing.expectEqualStrings("a-writer", found.definitions[0].name);
    try testing.expectEqualStrings("default", found.definitions[1].name);
    try testing.expectEqualStrings("scout", found.definitions[2].name);
    try testing.expectEqualStrings("The project's own.", found.definitions[2].description);
    try testing.expectEqual(1, found.notices.len);

    try tmp.dir.writeFile(io, .{ .sub_path = "project/default.md", .data = "---\ndescription: Mine.\n---\n" });
    const replaced = try find(arena, io, dirs);
    try testing.expectEqual(3, replaced.definitions.len);
    try testing.expectEqualStrings("Mine.", replaced.definitions[1].description);
}

test "a subagent honors its tool allowlist" {
    try testing.expect(mayUse(null, "bash"));
    try testing.expect(mayUse(null, tool_name));
    try testing.expect(mayUse(&.{"read"}, "read"));
    try testing.expect(!mayUse(&.{"read"}, "bash"));
    try testing.expect(!mayUse(&.{"read"}, tool_name));
    try testing.expect(mayUse(&.{ "read", tool_name }, tool_name));
}

test "an agent in jig.agents sets the fields it names over its file or the built-in agent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]Definition{
        default,
        .{ .name = "reviewer", .description = "Reviews.", .model = "a/b", .prompt = "Review.", .path = "/r.md" },
    };
    const set = try apply(arena, &files, &.{
        .{ .name = "reviewer", .settings = .{ .model = "c/d" } },
        .{ .name = "default", .settings = .{ .tools = &.{"read"} } },
        .{ .name = "helper", .settings = .{ .description = "Helps.", .prompt = "Help." } },
    });
    try testing.expectEqual(3, set.len);
    try testing.expectEqualStrings("default", set[0].name);
    try testing.expectEqualStrings(default.description, set[0].description);
    try testing.expectEqualStrings("read", set[0].tools.?[0]);
    try testing.expectEqualStrings("helper", set[1].name);
    try testing.expectEqualStrings("Help.", set[1].prompt);
    try testing.expectEqualStrings("reviewer", set[2].name);
    try testing.expectEqualStrings("c/d", set[2].model.?);
    try testing.expectEqualStrings("Review.", set[2].prompt);
}

/// The agent and the task of the last run that the `agent` tool started.
const Started = struct {
    name: []const u8 = "",
    task: []const u8 = "",

    fn run(
        ctx: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: bool,
        _: u32,
        definition: *const Definition,
        task: []const u8,
    ) tools.Result {
        const self: *Started = @ptrCast(@alignCast(ctx));
        self.name = definition.name;
        self.task = task;
        return .{ .text = "" };
    }
};

test "the agent tool starts the default agent with the task after the preamble" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var started: Started = .{};
    var agents: Agents = .{ .spawner = .{ .ctx = &started, .run = Started.run } };
    const tool = agents.tool();
    var abort: Latch = .{};
    _ = tool.execute(&tool, .{
        .io = testing.io,
        .environ = .empty,
        .abort = &abort,
    }, arena, "{\"description\":\"d\",\"prompt\":\"find x\"}");
    try testing.expectEqualStrings("default", started.name);
    try testing.expectEqualStrings(preamble ++ "\n\nfind x", started.task);
}

//! The `agent` tool: it starts an agent in the background that does one task
//! with a fresh context. Its last reply comes back as an event.

const std = @import("std");
const tools = @import("../tools.zig");
const agents = @import("../agents.zig");
const Latch = @import("../Latch.zig");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const Definition = agents.Definition;
const default = agents.default;

pub const tool_name = "agent";

/// The text before each task that the `agent` tool gives.
pub const preamble =
    \\You are a child agent: another agent gave you this task. Do it with the
    \\tools you have. Your last reply is all that the other agent sees, so end
    \\with what it needs: the answer, what you changed, and what is still open.
;

/// Starts or follows up with a child agent. `tool_ctx` carries the caller's
/// metadata, depth, abort latch, jobs table, and whether the call runs in the
/// background (`background = true` by default). The result points into `arena`.
pub const Spawner = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        tool_ctx: tools.Context,
        arena: Allocator,
        title: []const u8,
        definition: *const Definition,
        task: []const u8,
    ) tools.Result,
    follow_up: ?*const fn (
        ctx: *anyopaque,
        tool_ctx: tools.Context,
        arena: Allocator,
        number: u32,
        prompt: []const u8,
    ) tools.Result = null,
};

/// The definitions that the `agent` tool can start. The core sets
/// `spawner` when it runs. The tool fails until then.
pub const Agents = struct {
    /// Sorted by name, `default` among them.
    definitions: []const Definition = &.{default},
    /// `default` as the root session runs it. Null runs `default` as it is.
    root_agent: ?Definition = null,
    spawner: ?Spawner = null,

    pub fn find(self: *const Agents, name: []const u8) ?*const Definition {
        for (self.definitions) |*definition| {
            if (std.mem.eql(u8, definition.name, name)) return definition;
        }
        return null;
    }

    /// The agent that the root session runs.
    pub fn root(self: *const Agents) *const Definition {
        if (self.root_agent) |*agent| return agent;
        return self.find(default.name) orelse &default;
    }

    /// A copy of the agent definitions in `arena`.
    pub fn dupe(self: Agents, arena: Allocator) Allocator.Error!Agents {
        var out: Agents = undefined;
        inline for (comptime std.meta.tags(std.meta.FieldEnum(Agents))) |tag| {
            const name = @tagName(tag);
            @field(out, name) = switch (tag) {
                .definitions => blk: {
                    const defs = try arena.alloc(Definition, self.definitions.len);
                    for (self.definitions, defs) |def, *dst| dst.* = try def.dupe(arena);
                    break :blk defs;
                },
                .root_agent => if (self.root_agent) |root_def| try root_def.dupe(arena) else null,
                .spawner => self.spawner,
            };
        }
        return out;
    }

    /// The `agent` tool, which starts the agents of `self`.
    pub fn tool(self: *Agents) tools.Tool {
        return .{
            .name = tool_name,
            .description = description,
            .parameters_json = schema.schemaJson(Args),
            .prompt = guidelines,
            .prompt_for = promptFor,
            .concurrent = true,
            .background = .always,
            .ctx = self,
            .execute = execute,
            .render_call = render,
        };
    }
};
const description =
    \\Start a child agent as a background job that does one task with a fresh
    \\context, or send a follow-up prompt to an ended child agent with `to`. A
    \\new child agent sees none of this conversation, only the prompt. The call
    \\returns at once with its job number. Its last reply comes as an event
    \\when it ends, and the `job` tool can check, wait on, read, stop, or
    \\close it. Child agents run at the same time.
;

const guidelines: []const []const u8 = &.{
    "Hand a task to a child agent when it needs many reads or searches whose output you do not need to keep, " ++
        "or when parts of the work do not depend on each other. Call agent several times in one reply to run " ++
        "them at the same time.",
    "Say in the prompt all that the child agent needs: the goal, the files and what to return.",
    "Do other work while child agents run, or end your reply to wait. Each reply comes as an event that names the " ++
        "child agent by number (e.g. agent 1). Pass `to` with that agent number to send a follow-up prompt after it " ++
        "ends. Use the job number returned by the agent call with the `job` tool. Do not do the work of a child " ++
        "agent that still runs.",
    "The section Agents lists the agents you can start.",
};

pub const lua_guideline =
    "For multi-agent loops (such as implement, review, fix), call `jig.tools.agent` from a `lua` script " ++
    "(use `background = true` and `timeout = 0` for long runs). Inside `lua`, `agent` blocks by default " ++
    "and returns `details.number` for `to = details.number` follow-ups without waking the parent conversation.";

fn promptFor(
    _: *const tools.Tool,
    arena: Allocator,
    base: []const []const u8,
    offered: tools.Set,
) Allocator.Error![]const []const u8 {
    const lua_def = offered.get("lua") orelse return base;
    if (!lua_def.visibility.inDirect()) return base;
    const self_def = offered.get(tool_name) orelse return base;
    if (!self_def.visibility.inLua()) return base;
    const joined = try arena.alloc([]const u8, base.len + 1);
    @memcpy(joined[0..base.len], base);
    joined[base.len] = lua_guideline;
    return joined;
}

pub const Args = struct {
    description: ?schema.String(.{
        .description = "A title of the task in three to five words. Required when starting a new child agent.",
        .min_length = 1,
    }) = null,
    prompt: schema.String(.{ .description = "The task, or a follow-up message when `to` is set.", .min_length = 1 }),
    agent: ?schema.String(.{ .description = "The name of the agent to start. Omit it for the default agent." }) = null,
    to: ?schema.Integer(.{
        .description = "Number of an ended child agent that you started, to send it a follow-up prompt.",
        .min = 1,
        .max = std.math.maxInt(u32),
    }) = null,
};

fn execute(self_tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const self: *Agents = @ptrCast(@alignCast(self_tool.ctx.?));
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(arena, "invalid arguments for agent: it needs a prompt and a description or to", true);
    const spawner = self.spawner orelse return tools.plainResult(arena, "child agents cannot run here", true);
    if (args.to) |target| {
        if (args.agent != null) {
            return tools.plainResult(arena, "invalid arguments for agent: cannot set agent when using to", true);
        }
        const follow = spawner.follow_up orelse
            return tools.plainResult(arena, "child agent follow-ups are not available here", true);
        return follow(spawner.ctx, ctx, arena, @intCast(target.value), args.prompt.value);
    }
    const title = if (args.description) |given| given.value else return tools.plainResult(
        arena,
        "invalid arguments for agent: it needs a description and a prompt",
        true,
    );
    const name = if (args.agent) |agent| agent.value else default.name;
    const definition = (ctx.agents orelse self).find(name) orelse {
        const text = arena.print("there is no agent named {s}", .{name}) catch "there is no agent of that name";
        return tools.plainResult(arena, text, true);
    };
    const task = arena.print("{s}\n\n{s}", .{ preamble, args.prompt.value }) catch
        return tools.plainResult(arena, "the child agent ran out of memory", true);
    return spawner.run(spawner.ctx, ctx, arena, title, definition, task);
}

fn render(
    _: *const tools.Tool,
    _: tools.RenderContext,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!?tools.RenderedCall {
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return .{ .summary = try tools.content.text(arena, args_json) };
    if (args.to) |target| {
        const line = if (args.description) |given|
            try arena.print("agent {d}: {s}", .{ target.value, given.value })
        else
            try arena.print("follow up agent {d}", .{target.value});
        return .{
            .summary = try tools.content.text(arena, line),
            .body = try tools.content.markdownBody(arena, args.prompt.value),
        };
    }
    const name = if (args.agent) |agent| agent.value else default.name;
    const title = if (args.description) |given| given.value else "";
    return .{
        .summary = try tools.content.text(arena, try arena.print("{s}: {s}", .{ name, title })),
        .body = try tools.content.markdownBody(arena, args.prompt.value),
    };
}
const testing = std.testing;

/// The agent and the task of the last run that the `agent` tool started.
const Started = struct {
    name: []const u8 = "",
    task: []const u8 = "",

    fn run(
        ctx: *anyopaque,
        _: tools.Context,
        _: Allocator,
        _: []const u8,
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
    var set: Agents = .{ .spawner = .{ .ctx = &started, .run = Started.run } };
    const tool = set.tool();
    var abort: Latch = .{};
    _ = tool.execute(&tool, .{
        .io = testing.io,
        .environ = .empty,
        .abort = &abort,
    }, arena, "{\"description\":\"d\",\"prompt\":\"find x\"}");
    try testing.expectEqualStrings("default", started.name);
    try testing.expectEqualStrings(preamble ++ "\n\nfind x", started.task);
}

test "agent render emits a markdown body for spawn and follow-up prompts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var set: Agents = .{};
    const tool = set.tool();

    const spawn_args = "{\"description\":\"audit\",\"prompt\":\"**check** `x`\"}";
    const spawn = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, spawn_args)).?;
    try testing.expectEqual(@as(usize, 1), spawn.body.len);
    try testing.expectEqualStrings("**check** `x`", spawn.body[0].bundle.markdown().?);

    const follow_args = "{\"to\":3,\"prompt\":\"- step 1\"}";
    const follow = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, follow_args)).?;
    try testing.expectEqual(@as(usize, 1), follow.body.len);
    try testing.expectEqualStrings("- step 1", follow.body[0].bundle.markdown().?);
}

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
    \\You are a subagent: another agent gave you this task. Do it with the
    \\tools you have. Your last reply is all that the other agent sees, so end
    \\with what it needs: the answer, what you changed, and what is still open.
;

/// Starts a subagent in the background. A UI shows nothing of its run when it
/// shows nothing of the call `call_id`, which `hidden` tells. `title` names the
/// task for the user. `depth` is the depth of the agent that made the call,
/// and `parent` tells its agent, model and level. The result points into
/// `arena`.
pub const Spawner = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        call_id: []const u8,
        hidden: bool,
        title: []const u8,
        depth: u32,
        parent: tools.Context.Metadata,
        definition: *const Definition,
        task: []const u8,
    ) tools.Result,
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

    /// The `agent` tool, which starts the agents of `self`.
    pub fn tool(self: *Agents) tools.Tool {
        return .{
            .name = tool_name,
            .description = description,
            .parameters_json = schema.schemaJson(Args),
            .prompt = guidelines,
            .concurrent = true,
            .background = .never,
            .ctx = self,
            .execute = execute,
            .render_call = render,
        };
    }
};
const description =
    \\Start a subagent in the background that does one task with a fresh
    \\context. It sees none of this conversation, only the prompt. The call
    \\returns at once. The subagent's last reply comes as an event when it
    \\ends. Subagents run at the same time.
;

const guidelines: []const []const u8 = &.{
    "Hand a task to a subagent when it needs many reads or searches whose output you do not need to keep, or when " ++
        "parts of the work do not depend on each other. Call agent several times in one reply to run them at the " ++
        "same time.",
    "Say in the prompt all that the subagent needs: the goal, the files and what to return.",
    "Do other work while subagents run, or end your reply to wait. Each reply comes as an event that names the " ++
        "subagent by the id that its agent call returned. Do not do the work of a subagent that still runs.",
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
    const definition = (ctx.agents orelse self).find(name) orelse {
        const text = arena.print("there is no agent named {s}", .{name}) catch "there is no agent of that name";
        return tools.plainResult(arena, text, true);
    };
    const spawner = self.spawner orelse return tools.plainResult(arena, "subagents cannot run here", true);
    const task = arena.print("{s}\n\n{s}", .{ preamble, args.prompt.value }) catch
        return tools.plainResult(arena, "the subagent ran out of memory", true);
    return spawner.run(
        spawner.ctx,
        arena,
        ctx.call_id,
        ctx.hidden,
        args.description.value,
        ctx.depth,
        ctx.metadata,
        definition,
        task,
    );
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
        .body = try tools.content.plainBody(arena, args.prompt.value),
    };
}
const testing = std.testing;

/// The agent and the task of the last run that the `agent` tool started.
const Started = struct {
    name: []const u8 = "",
    task: []const u8 = "",

    fn run(
        ctx: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: bool,
        _: []const u8,
        _: u32,
        _: tools.Context.Metadata,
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

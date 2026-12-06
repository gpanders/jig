//! The `agent` tools: `agent__start` starts an agent in the background that
//! does one task with a fresh context, `agent__message` sends messages
//! between agents, and `agent__interrupt` ends the run of an agent.

const std = @import("std");
const tools = @import("../tools.zig");
const agents = @import("../agents.zig");
const Latch = @import("../Latch.zig");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const Definition = agents.Definition;
const default = agents.default;

pub const tool_name = "agent__start";

const namespace_description =
    \\Agents form a tree. Each agent has a number. The root is 0. An agent is
    \\running (it has a run), idle (no run, but jobs) or quiescent (no run, no
    \\jobs, no unread messages). A message from another agent comes as a
    \\prompt in `<message from="N">` tags. To answer it, send a message to
    \\agent N. A message to an agent below you makes you the owner of that
    \\work: you get a job that ends with the agent's last reply when it
    \\becomes quiescent. A message to any other agent returns at once. Block
    \\on a job with `job__wait`. Stop work you own with `job__stop`.
;

/// The text before each task that the `agent` tool gives.
pub const preamble =
    \\You are a child agent: another agent gave you this task. Do it with the
    \\tools you have. Your last reply is all that the other agent sees, so end
    \\with what it needs: the answer, what you changed, and what is still open.
;

/// Starts child agents and sends messages between agents. `tool_ctx` carries
/// the caller's metadata, depth, abort latch, jobs table, and whether the call
/// runs in the background (`background = true` by default). The result points
/// into `arena`.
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
    /// Sends `text` to the agents numbered `to`. With `interrupt`, ends the
    /// current turn of each recipient that runs.
    send: ?*const fn (
        ctx: *anyopaque,
        tool_ctx: tools.Context,
        arena: Allocator,
        to: []const u32,
        text: []const u8,
        interrupt: bool,
    ) tools.Result = null,
    /// Ends the run of the agent numbered `number` and returns the prompts
    /// in its queue.
    interrupt: ?*const fn (ctx: *anyopaque, tool_ctx: tools.Context, arena: Allocator, number: u32) tools.Result =
        null,
    /// Lists the agents that run in the caller's tree.
    list: ?*const fn (ctx: *anyopaque, tool_ctx: tools.Context, arena: Allocator) tools.Result = null,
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

    /// The `agent__start` tool, which starts the agents of `self`.
    pub fn tool(self: *Agents) tools.Tool {
        return .{
            .name = tool_name,
            .description = description,
            .namespace_description = namespace_description,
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

    /// The `agent__message` tool, which sends messages between the agents of
    /// a tree.
    pub fn messageTool(self: *Agents) tools.Tool {
        return .{
            .name = message_tool_name,
            .description = message_description,
            .namespace_description = namespace_description,
            .parameters_json = schema.schemaJson(MessageSchema),
            .prompt = message_guidelines,
            .concurrent = true,
            .background = .never,
            .ctx = self,
            .execute = executeMessage,
            .render_call = renderMessage,
        };
    }

    /// The `agent__interrupt` tool, which ends the run of an agent.
    pub fn interruptTool(self: *Agents) tools.Tool {
        return .{
            .name = interrupt_tool_name,
            .description = interrupt_description,
            .namespace_description = namespace_description,
            .parameters_json = schema.schemaJson(InterruptArgs),
            .concurrent = true,
            .background = .never,
            .ctx = self,
            .execute = executeInterrupt,
        };
    }
};

pub const interrupt_tool_name = "agent__interrupt";

const interrupt_description =
    \\End the current run of an agent: yourself or an agent below you. Its
    \\jobs and the agents it started keep running. The result holds the
    \\prompts that were in its queue, which it will not see.
;

const InterruptArgs = struct {
    agent: schema.Integer(.{ .description = "The number of the agent.", .min = 0 }),
};

fn executeInterrupt(
    self_tool: *const tools.Tool,
    ctx: tools.Context,
    arena: Allocator,
    args_json: []const u8,
) tools.Result {
    const self: *Agents = @ptrCast(@alignCast(self_tool.ctx.?));
    const Parsed = struct { agent: u32 };
    const args = std.json.parseFromSliceLeaky(Parsed, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(arena, "invalid arguments for agent__interrupt: it needs `agent`", true);
    const spawner = self.spawner orelse return tools.plainResult(arena, "agents cannot be interrupted here", true);
    const interrupt = spawner.interrupt orelse
        return tools.plainResult(arena, "agents cannot be interrupted here", true);
    return interrupt(spawner.ctx, ctx, arena, args.agent);
}
const description =
    \\Start a child agent as a background job that does one task with a fresh
    \\context. It sees none of this conversation, only the prompt. The call
    \\returns at once with its job number. Its last reply comes as an event
    \\when it ends, and the `job__*` tools can check, wait on, read, or stop
    \\it. Child agents run at the same time.
;

const guidelines: []const []const u8 = &.{
    "Hand a task to a child agent when it needs many reads or searches whose output you do not need to keep, " ++
        "or when parts of the work do not depend on each other. Call agent__start several times in one reply to run " ++
        "them at the same time.",
    "Say in the prompt all that the child agent needs: the goal, the files and what to return.",
    "Do other work while child agents run, or end your reply to wait. Each reply comes as an event that names the " ++
        "child agent by number (e.g. agent 1). Use `agent__message` with that number to send it more work " ++
        "after it ends. Use the job number returned by agent__start with the `job__*` tools. Do not do the work " ++
        "of a child agent that still runs.",
    "The section Agents lists the agents you can start.",
};

pub const lua_guideline =
    "For multi-agent loops (such as implement, review, fix), call `jig.tools.agent__start` from a `lua` script " ++
    "(use `background = true` and `timeout = 0` for long runs). Inside `lua`, `agent__start` blocks by default " ++
    "and returns `details.number`. `jig.tools.agent__message{ to = details.number, text = ... }` then runs the " ++
    "child agent again, and a job tracks it.";

pub const message_tool_name = "agent__message";

const message_description =
    \\Send a message to other agents of this tree by number. The root agent is
    \\0. A message to an agent that runs waits for the end of its current
    \\turn. A message to a quiescent agent starts a run. A message to an agent
    \\below you makes you the owner of that work: you get a job that ends with
    \\the agent's last reply when it becomes quiescent. A message to any other
    \\agent returns at once. Omit `to` to list the agents, with their numbers.
;

const message_guidelines: []const []const u8 = &.{
    "To answer a message, send a message to its sender.",
    "A message from another agent comes as a prompt inside a `<message from=\"N\">` tag, where N is the " ++
        "sender's number.",
};

const MessageSchema = struct {
    to: ?schema.String(.{
        .description = "An agent number such as \"2\", or numbers separated by commas such as \"1,3\". " ++
            "Omit it to list the agents.",
    }) = null,
    text: ?schema.String(.{ .description = "The message. Required with `to`.", .min_length = 1 }) = null,
    interrupt: ?schema.Boolean(.{
        .description = "Whether to end the current turn of each recipient that runs, so that it reads the " ++
            "message at once.",
    }) = null,
};

const MessageArgs = struct {
    to: ?std.json.Value = null,
    text: ?[]const u8 = null,
    interrupt: bool = false,
};

const invalid_recipients =
    "invalid arguments for message: `to` must be an agent number or numbers separated by commas";

/// The agent numbers that `to` names, or null when it is not a list of numbers.
fn recipients(arena: Allocator, to: std.json.Value) Allocator.Error!?[]const u32 {
    switch (to) {
        .integer => |number| {
            const one = std.math.cast(u32, number) orelse return null;
            return try arena.dupe(u32, &.{one});
        },
        .array => |items| {
            if (items.items.len == 0) return null;
            const numbers = try arena.alloc(u32, items.items.len);
            for (items.items, numbers) |item, *number| {
                if (item != .integer) return null;
                number.* = std.math.cast(u32, item.integer) orelse return null;
            }
            return numbers;
        },
        .string => |text| {
            var numbers: std.ArrayList(u32) = .empty;
            var parts = std.mem.splitScalar(u8, text, ',');
            while (parts.next()) |part| {
                const trimmed = std.mem.trim(u8, part, " ");
                const number = std.fmt.parseInt(u32, trimmed, 10) catch return null;
                try numbers.append(arena, number);
            }
            return numbers.items;
        },
        else => return null,
    }
}

fn executeMessage(
    self_tool: *const tools.Tool,
    ctx: tools.Context,
    arena: Allocator,
    args_json: []const u8,
) tools.Result {
    const self: *Agents = @ptrCast(@alignCast(self_tool.ctx.?));
    const args = std.json.parseFromSliceLeaky(MessageArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(arena, "invalid arguments for message: it needs `to` and `text`", true);
    const spawner = self.spawner orelse return tools.plainResult(arena, "messages cannot be sent here", true);
    const given = args.to orelse {
        if (args.text != null or args.interrupt) {
            return tools.plainResult(arena, "invalid arguments for message: `to` is required when sending", true);
        }
        const list = spawner.list orelse return tools.plainResult(arena, "agents cannot be listed here", true);
        return list(spawner.ctx, ctx, arena);
    };
    const to = (recipients(arena, given) catch return tools.plainResult(arena, "out of memory", true)) orelse
        return tools.plainResult(arena, invalid_recipients, true);
    const text = args.text orelse "";
    if (text.len == 0) return tools.plainResult(arena, "invalid arguments for message: it needs `text`", true);
    const send = spawner.send orelse return tools.plainResult(arena, "messages cannot be sent here", true);
    return send(spawner.ctx, ctx, arena, to, text, args.interrupt);
}

fn renderMessage(
    _: *const tools.Tool,
    _: tools.RenderContext,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!?tools.RenderedCall {
    const args = std.json.parseFromSliceLeaky(MessageArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return .{ .summary = try tools.content.text(arena, args_json) };
    const to = args.to orelse return .{ .summary = try tools.content.text(arena, "list agents") };
    const named = switch (to) {
        .string => |text| text,
        .integer => |number| try arena.print("{d}", .{number}),
        else => try std.json.Stringify.valueAlloc(arena, to, .{}),
    };
    return .{
        .summary = try tools.content.text(arena, try arena.print("to {s}", .{named})),
        .body = try tools.content.markdownBody(arena, args.text orelse ""),
    };
}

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
    description: schema.String(.{
        .description = "A title of the task in three to five words.",
        .min_length = 1,
    }),
    prompt: schema.String(.{ .description = "The task.", .min_length = 1 }),
    agent: ?schema.String(.{ .description = "The name of the agent to start. Omit it for the default agent." }) = null,
};

fn execute(self_tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const self: *Agents = @ptrCast(@alignCast(self_tool.ctx.?));
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(arena, "invalid arguments for agent: it needs a description and a prompt", true);
    const spawner = self.spawner orelse return tools.plainResult(arena, "child agents cannot run here", true);
    const title = args.description.value;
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
    const name = if (args.agent) |agent| agent.value else default.name;
    const title = args.description.value;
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

test "agent render emits a markdown body for the task" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var set: Agents = .{};
    const tool = set.tool();

    const spawn_args = "{\"description\":\"audit\",\"prompt\":\"**check** `x`\"}";
    const spawn = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, spawn_args)).?;
    try testing.expectEqual(@as(usize, 1), spawn.body.len);
    try testing.expectEqualStrings("**check** `x`", spawn.body[0].bundle.markdown().?);
}

/// The recipients, text and interrupt flag of the last message, and whether
/// the last call listed the agents.
const Sent = struct {
    arena: Allocator,
    to: ?[]const u32 = null,
    text: []const u8 = "",
    interrupt: bool = false,
    listed: bool = false,

    fn send(
        ctx: *anyopaque,
        _: tools.Context,
        _: Allocator,
        to: []const u32,
        text: []const u8,
        interrupt: bool,
    ) tools.Result {
        const self: *Sent = @ptrCast(@alignCast(ctx));
        self.to = self.arena.dupe(u32, to) catch &.{};
        self.text = text;
        self.interrupt = interrupt;
        return .{ .text = "sent" };
    }

    fn list(ctx: *anyopaque, _: tools.Context, _: Allocator) tools.Result {
        const self: *Sent = @ptrCast(@alignCast(ctx));
        self.listed = true;
        return .{ .text = "0 root" };
    }
};

fn sendMessage(sent: *Sent, args_json: []const u8) tools.Result {
    var set: Agents = .{ .spawner = .{ .ctx = sent, .run = Started.run, .send = Sent.send, .list = Sent.list } };
    const tool = set.messageTool();
    var abort: Latch = .{};
    return tool.execute(&tool, .{ .io = testing.io, .environ = .empty, .abort = &abort }, sent.arena, args_json);
}

test "message sends to a number or a list of numbers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var sent: Sent = .{ .arena = arena_state.allocator() };

    try testing.expect(!sendMessage(&sent, "{\"to\":\"2\",\"text\":\"hi\"}").is_error);
    try testing.expectEqualSlices(u32, &.{2}, sent.to.?);
    try testing.expectEqualStrings("hi", sent.text);
    try testing.expect(!sent.interrupt);

    try testing.expect(!sendMessage(&sent, "{\"to\":0,\"text\":\"hi\"}").is_error);
    try testing.expectEqualSlices(u32, &.{0}, sent.to.?);

    try testing.expect(!sendMessage(&sent, "{\"to\":\"1, 3\",\"text\":\"hi\",\"interrupt\":true}").is_error);
    try testing.expectEqualSlices(u32, &.{ 1, 3 }, sent.to.?);
    try testing.expect(sent.interrupt);

    try testing.expect(!sendMessage(&sent, "{\"to\":[4,5],\"text\":\"hi\"}").is_error);
    try testing.expectEqualSlices(u32, &.{ 4, 5 }, sent.to.?);
}

test "message lists the agents when it names no recipient" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var sent: Sent = .{ .arena = arena_state.allocator() };

    const result = sendMessage(&sent, "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("0 root", result.text);
    try testing.expect(sent.listed);
    try testing.expectEqual(null, sent.to);
}

test "message refuses an unknown recipient or a message without text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var sent: Sent = .{ .arena = arena_state.allocator() };

    for ([_][]const u8{
        "{\"to\":\"everyone\",\"text\":\"hi\"}",
        "{\"to\":\"parent\",\"text\":\"hi\"}",
        "{\"to\":\"1,x\",\"text\":\"hi\"}",
        "{\"to\":-1,\"text\":\"hi\"}",
        "{\"to\":[],\"text\":\"hi\"}",
        "{\"to\":\"2\"}",
        "{\"to\":\"2\",\"text\":\"\"}",
        "{\"text\":\"hi\"}",
        "{\"interrupt\":true}",
    }) |args| {
        const result = sendMessage(&sent, args);
        try testing.expect(result.is_error);
        try testing.expect(std.mem.startsWith(u8, result.text, "invalid arguments for message"));
    }
    try testing.expectEqual(null, sent.to);
    try testing.expect(!sent.listed);

    var set: Agents = .{};
    const agent_tool = set.tool();
    try testing.expect(
        std.mem.find(u8, agent_tool.parameters_json, "\"required\":[\"description\",\"prompt\"]") != null or
            std.mem.find(u8, agent_tool.parameters_json, "\"required\":[\"prompt\",\"description\"]") != null,
    );
}

test "message render names the recipients and shows the text as markdown" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var set: Agents = .{};
    const tool = set.messageTool();

    const sent = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, "{\"to\":\"1,3\",\"text\":\"- step 1\"}")).?;
    try testing.expectEqualStrings("to 1,3", sent.summary[0].text);
    try testing.expectEqualStrings("- step 1", sent.body[0].bundle.markdown().?);

    const listed = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, "{}")).?;
    try testing.expectEqualStrings("list agents", listed.summary[0].text);
}

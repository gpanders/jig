//! The `agent` tools: `agent__spawn` starts an agent in the background that
//! does one task with a fresh context, `agent__message` sends messages
//! between agents, and `agent__interrupt` ends the run of an agent.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const agents = @import("../prompt/agents.zig");
const default = agents.default;
const Definition = agents.Definition;
const schema = @import("schema.zig");
const tools = @import("tools.zig");

pub const tool_name = "agent__spawn";

const namespace_description =
    \\Agents form a tree. Each agent has a number. The root is 0. An agent is
    \\running (it has a run), idle (no run, but jobs) or quiescent (no run, no
    \\jobs, no unread messages). A message from another agent comes in
    \\`<message from-agent="N">` tags. To answer it, send a message to agent
    \\N. A message to an agent below you continues in the background as a
    \\job that ends with the agent's last reply when the agent becomes
    \\quiescent. When one of your jobs already waits for that agent, the
    \\message joins that job. A message to any other agent returns at once.
    \\Block on a job with `job__wait`. Stop a job with `job__stop`.
;

pub const preamble =
    \\You are a child agent: another agent gave you this task. Do it with the
    \\tools you have. Your last reply is all that the other agent sees, so end
    \\with what it needs: the answer, what you changed, and what is still open.
;

/// Parameters for starting a child agent.
pub const SpawnRequest = struct {
    title: []const u8,
    agent: []const u8,
    task: []const u8,
    cwd: ?[]const u8 = null,
};

/// The definitions that `agent__spawn` can start.
pub const Agents = struct {
    /// Sorted by name, `default` among them.
    definitions: []const Definition = &.{default},
    /// `default` as the root session runs it. Null runs `default` as it is.
    root_agent: ?Definition = null,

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
};

const lua_background = "{\"type\":\"boolean\",\"visibility\":\"lua\",\"description\":" ++
    "\"Pass true to start a job before execution, false to wait for the final result, " ++
    "or omit to run the first step inline and wait in a job when needed.\"}";

/// The `agent__spawn` tool, which starts child agents through `ctx.runtime`.
pub const spawn_tool: tools.Tool = .{
    .name = tool_name,
    .icon = "bot",
    .description = description,
    .namespace_description = namespace_description,
    .parameters_json = schema.withPropertyJson(schema.schemaJson(Args), "background", lua_background),
    .result_json = schema.schemaJson(SpawnResult),
    .prompt = guidelines,
    .prompt_for = promptFor,
    .background = true,
    .step = spawnStep,
    .render_call = render,
};

/// The `agent__message` tool, which sends messages between agents through `ctx.runtime`.
pub const message_tool: tools.Tool = .{
    .name = message_tool_name,
    .icon = "bot",
    .description = message_description,
    .namespace_description = namespace_description,
    .parameters_json = schema.withPropertyJson(schema.schemaJson(MessageSchema), "background", lua_background),
    .result_json = schema.schemaJson(MessageResult),
    .background = true,
    .step = messageStep,
    .render_call = renderMessage,
};

/// The `agent__interrupt` tool, which ends the run of an agent through `ctx.runtime`.
pub const interrupt_tool: tools.Tool = .{
    .name = interrupt_tool_name,
    .icon = "bot",
    .description = interrupt_description,
    .namespace_description = namespace_description,
    .parameters_json = schema.schemaJson(InterruptArgs),
    .background = false,
    .execute = executeInterrupt,
};

pub const SpawnResult = struct {
    agent: []const u8,
    number: u32,
    reply: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

pub const RecipientResult = struct {
    number: u32,
    agent: ?[]const u8 = null,
    job: ?u32 = null,
    sent: bool,
    reply: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

pub const MessageResult = struct {
    recipients: []const RecipientResult,
};

/// The state of the continue step of `agent__spawn` and `agent__message`.
const WaitState = struct {
    agents: []const u32,
    spawn: ?SpawnResult = null,
    recipients: ?[]RecipientResult = null,
};

/// `result` with a continue step that waits for `agents`. Without agents,
/// the result is final.
pub fn waitFor(arena: Allocator, result: tools.Result, agents_list: []const u32) tools.Result {
    if (result.is_error or agents_list.len == 0) return result;
    var waiting = result;
    var state: WaitState = .{ .agents = agents_list };
    if (result.details_json.len != 0) {
        const identity = std.json.parseFromSliceLeaky(struct {
            agent: ?[]const u8 = null,
            number: ?u32 = null,
            recipients: ?[]RecipientResult = null,
        }, arena, result.details_json, .{ .ignore_unknown_fields = true }) catch
            return tools.fail(arena, "invalid agent result", .{});
        state.recipients = identity.recipients;
        if (identity.agent) |agent| {
            state.spawn = .{ .agent = agent, .number = identity.number orelse return tools.fail(
                arena,
                "missing agent number",
                .{},
            ) };
        }
    }
    waiting.next = std.json.Stringify.valueAlloc(arena, state, .{ .emit_null_optional_fields = false }) catch
        return tools.fail(arena, "out of memory", .{});
    return waiting;
}

/// The agents that a continue step of the tool `name` waits for, from its
/// state. Empty for other tools.
pub fn waitingFor(arena: Allocator, name: []const u8, state_json: []const u8) []const u32 {
    if (!std.mem.eql(u8, name, tool_name) and !std.mem.eql(u8, name, message_tool_name)) return &.{};
    const state = std.json.parseFromSliceLeaky(WaitState, arena, state_json, .{ .ignore_unknown_fields = true }) catch
        return &.{};
    return state.agents;
}

pub const WaitResult = struct {
    result: tools.Result,
    reply: []const u8 = "",
};

fn waitStep(_: *const tools.Tool, ctx: tools.Context, arena: Allocator, state_json: []const u8) tools.Result {
    const state = std.json.parseFromSliceLeaky(WaitState, arena, state_json, .{ .ignore_unknown_fields = true }) catch
        return tools.fail(arena, "invalid state: {s}", .{state_json});
    const rt = ctx.runtime orelse return tools.fail(arena, "agents cannot be waited on here", .{});
    var out: std.Io.Writer.Allocating = .init(arena);
    var answer: tools.Result = .{ .text = "" };
    var any_error = false;
    for (state.agents, 0..) |number, index| {
        const waited = rt.waitAgent(ctx.call, arena, number);
        const reply = waited.result;
        if (ctx.call.restart) |rp| if (rp.didYield()) return reply;
        if (state.recipients) |recipients_list| {
            for (recipients_list) |*recipient| {
                if (recipient.number != number) continue;
                if (reply.is_error) recipient.@"error" = reply.failure() else recipient.reply = waited.reply;
            }
        }
        if (state.spawn) |started| {
            var child = started;
            if (reply.is_error) child.@"error" = reply.failure() else child.reply = waited.reply;
            return withDetails(arena, reply, child);
        }
        if (state.agents.len == 1) {
            answer = reply;
            break;
        }
        any_error = any_error or reply.is_error;
        if (index > 0) out.writer.writeAll("\n\n") catch return tools.fail(arena, "out of memory", .{});
        out.writer.print("agent {d}:\n{s}", .{ number, reply.text }) catch
            return tools.fail(arena, "out of memory", .{});
    }
    if (state.agents.len != 1) answer = tools.plainResult(arena, out.written(), any_error);
    if (state.recipients) |items| return withDetails(arena, answer, MessageResult{ .recipients = items });
    return answer;
}

fn withDetails(arena: Allocator, result: tools.Result, data: anytype) tools.Result {
    var final = result;
    final.details_json = std.json.Stringify.valueAlloc(arena, data, .{ .emit_null_optional_fields = false }) catch
        return tools.fail(arena, "out of memory", .{});
    return final;
}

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
    _: *const tools.Tool,
    ctx: tools.Context,
    arena: Allocator,
    args_json: []const u8,
) tools.Result {
    const Parsed = struct { agent: u32 };
    const args = std.json.parseFromSliceLeaky(Parsed, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(arena, "invalid arguments for agent__interrupt: it needs `agent`", true);
    const rt = ctx.runtime orelse return tools.plainResult(arena, "agents cannot be interrupted here", true);
    return rt.interruptAgent(arena, args.agent);
}
const description =
    \\Start a child agent with a fresh conversation to do one task. It sees
    \\none of this conversation, only the prompt. The call returns at once
    \\with the agent's number and continues in the background as a job. The
    \\job ends with the agent's last reply. Child agents run at the same time.
;

const guidelines: []const []const u8 = &.{
    "Delegate independent tasks or research when you only need the findings. Spawn independent agents in one reply.",
    "Include the goal, relevant files and expected result in each prompt. Choose an agent from the Agents section.",
    "Work on other tasks or end your reply to wait. Avoid duplicating a child's work. " ++
        "Use agent__message for follow-ups.",
};

pub const lua_guideline =
    "For multi-agent loops in Lua, pass `background = false` to `jig.tools.agent.spawn` and " ++
    "`jig.tools.agent.message` to wait. Read `result.reply` for spawn and " ++
    "`result.recipients[i].reply` for messages. " ++
    "Address the child with `to = result.number` after waiting. Without a flag, spawn returns " ++
    "`started.result.number` and `started.job`. Wait on `started.job` with " ++
    "`jig.tools.job.wait`.";

pub const message_tool_name = "agent__message";

/// Maximum recipients allowed in one message.
pub const max_recipients: usize = 64;

const message_description =
    \\Send a message to other agents by number. Every recipient gets the
    \\message, or none does. If one recipient cannot take it, the call fails
    \\and names that recipient and the reason. A message to an agent that runs
    \\waits for the end of its current turn. A message to a quiescent agent
    \\starts a run. An agent that the user stopped reads the message when the
    \\user prompts it again. On success, the result has one line for each
    \\recipient.
;

const MessageSchema = struct {
    to: Recipients,
    text: schema.String(.{ .description = "The message.", .min_length = 1 }),
    interrupt: ?schema.Boolean(.{
        .description = "Whether to end the current turn of each recipient that runs, so that it reads the " ++
            "message at once.",
    }) = null,
};

/// An agent number, or a list of agent numbers.
const Recipients = struct {
    pub fn writeSchema(jw: *std.json.Stringify) std.Io.Writer.Error!void {
        try jw.beginObject();
        try jw.objectField("description");
        try jw.write("An agent number, or a list of agent numbers. The root is 0.");
        try jw.objectField("anyOf");
        try jw.beginArray();
        try jw.write(.{ .type = "integer", .minimum = 0 });
        try jw.write(.{
            .type = "array",
            .items = .{ .type = "integer", .minimum = 0 },
            .minItems = 1,
            .maxItems = max_recipients,
        });
        try jw.endArray();
        try jw.endObject();
    }
};

const MessageArgs = struct {
    to: std.json.Value,
    text: []const u8,
    interrupt: bool = false,
};

const invalid_message =
    "invalid arguments for agent__message: it needs `to`, an agent number or a list of agent numbers, and `text`";

/// The agent numbers that `to` names, or null when it is not a number or a
/// list of numbers.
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
        else => return null,
    }
}

fn messageStep(
    tool: *const tools.Tool,
    ctx: tools.Context,
    arena: Allocator,
    args_json: []const u8,
    saved: ?[]const u8,
) tools.Result {
    if (saved) |state| return waitStep(tool, ctx, arena, state);
    const args = std.json.parseFromSliceLeaky(MessageArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(arena, invalid_message, true);
    const to = (recipients(arena, args.to) catch return tools.plainResult(arena, "out of memory", true)) orelse
        return tools.plainResult(arena, invalid_message, true);
    if (to.len > max_recipients) {
        const text = arena.print("not sent: at most {d} recipients per message", .{max_recipients}) catch
            "not sent: too many recipients";
        return tools.plainResult(arena, text, true);
    }
    if (args.text.len == 0) return tools.plainResult(arena, invalid_message, true);
    const rt = ctx.runtime orelse return tools.plainResult(arena, "messages cannot be sent here", true);
    return rt.sendAgentMessage(ctx.env, ctx.call, arena, to, args.text, args.interrupt);
}

fn renderMessage(
    _: *const tools.Tool,
    ctx: tools.RenderContext,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!?tools.RenderedCall {
    const args = std.json.parseFromSliceLeaky(MessageArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch {
        if (ctx.partial) return .{ .summary = &.{} };
        return .{ .summary = try tools.content.text(arena, args_json) };
    };
    const to = try recipients(arena, args.to) orelse {
        if (ctx.partial) return .{ .summary = &.{} };
        return .{ .summary = try tools.content.text(arena, args_json) };
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.writeAll("to ") catch return error.OutOfMemory;
    for (to, 0..) |number, index| {
        if (index > 0) writer.writeAll(", ") catch return error.OutOfMemory;
        writer.print("{d}", .{number}) catch return error.OutOfMemory;
    }
    return .{
        .summary = try tools.content.text(arena, out.written()),
        .body = try tools.content.markdownBody(arena, args.text),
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
    title: schema.String(.{
        .description = "A title of the task in three to five words.",
        .min_length = 1,
    }),
    prompt: schema.String(.{ .description = "The task.", .min_length = 1 }),
    agent: ?schema.String(.{ .description = "The name of the agent to start. Omit it for the default agent." }) = null,
    cwd: ?schema.String(.{
        .description = "Working directory for the child agent, absolute or relative to your current working " ++
            "directory. The directory must exist.",
        .min_length = 1,
    }) = null,
};

fn spawnStep(
    tool: *const tools.Tool,
    ctx: tools.Context,
    arena: Allocator,
    args_json: []const u8,
    saved: ?[]const u8,
) tools.Result {
    if (saved) |state| return waitStep(tool, ctx, arena, state);
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(
            arena,
            "invalid arguments for agent__spawn: it needs a title and a prompt",
            true,
        );
    const rt = ctx.runtime orelse return tools.plainResult(arena, "child agents cannot run here", true);
    const title = args.title.value;
    const name = if (args.agent) |agent| agent.value else default.name;
    const cwd = if (args.cwd) |dir| dir.value else null;
    const task = arena.print("{s}\n\n{s}", .{ preamble, args.prompt.value }) catch
        return tools.plainResult(arena, "the child agent ran out of memory", true);
    return rt.spawnAgent(ctx.env, ctx.call, arena, .{
        .title = title,
        .agent = name,
        .task = task,
        .cwd = cwd,
    });
}

fn render(
    _: *const tools.Tool,
    ctx: tools.RenderContext,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!?tools.RenderedCall {
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch blk: {
        if (ctx.partial) {
            break :blk (try tools.parseStreamingArgs(Args, arena, args_json)) orelse return .{ .summary = &.{} };
        }
        return .{ .summary = try tools.content.text(arena, args_json) };
    };
    const name = if (args.agent) |agent| agent.value else default.name;
    const title = args.title.value;
    if (ctx.partial and title.len == 0) return .{ .summary = &.{} };
    const summary = if (args.cwd) |dir|
        try arena.print("{s}: {s} ({s})", .{ name, title, ctx.path(dir.value) })
    else
        try arena.print("{s}: {s}", .{ name, title });
    return .{
        .summary = try tools.content.text(arena, summary),
        .body = try tools.content.markdownBody(arena, args.prompt.value),
    };
}
const testing = std.testing;

/// The agent and the task of the last run that `agent__spawn` started.
const Started = struct {
    name: []const u8 = "",
    task: []const u8 = "",
    cwd: ?[]const u8 = null,

    fn run(
        ctx: *anyopaque,
        _: []const u8,
        _: tools.Env,
        _: tools.Call,
        _: Allocator,
        req: SpawnRequest,
    ) tools.Result {
        const self: *Started = @ptrCast(@alignCast(ctx));
        self.name = req.agent;
        self.task = req.task;
        self.cwd = req.cwd;
        return .{ .text = "" };
    }
};

test "agent__spawn starts the default agent with the task after the preamble" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var started: Started = .{};
    var abort: Latch = .{};
    _ = spawn_tool.execute(&spawn_tool, .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
        .runtime = .{ .ptr = &started, .vtable = &.{ .spawn_agent = Started.run } },
    }, arena, "{\"title\":\"d\",\"prompt\":\"find x\"}");
    try testing.expectEqualStrings("default", started.name);
    try testing.expectEqualStrings(preamble ++ "\n\nfind x", started.task);
    try testing.expectEqual(@as(?[]const u8, null), started.cwd);
}

test "agent__spawn forwards optional cwd and includes it in the call summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var started: Started = .{};
    var abort: Latch = .{};
    const args = "{\"title\":\"d\",\"prompt\":\"find x\",\"agent\":\"scout\",\"cwd\":\"../other\"}";
    _ = spawn_tool.execute(&spawn_tool, .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
        .runtime = .{ .ptr = &started, .vtable = &.{ .spawn_agent = Started.run } },
    }, arena, args);
    try testing.expectEqualStrings("scout", started.name);
    try testing.expectEqualStrings("../other", started.cwd.?);
    const rendered = (try spawn_tool.render_call.?(&spawn_tool, .{ .cwd = "." }, arena, args)).?;
    try testing.expectEqualStrings("scout: d (../other)", rendered.summary[0].text);
}

test "agent render emits a markdown body for the task" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const spawn_args = "{\"title\":\"audit\",\"prompt\":\"**check** `x`\"}";
    const spawn = (try spawn_tool.render_call.?(&spawn_tool, .{ .cwd = "." }, arena, spawn_args)).?;
    try testing.expectEqual(@as(usize, 1), spawn.body.len);
    try testing.expectEqualStrings("**check** `x`", spawn.body[0].bundle.markdown().?);
}

/// The recipients, text and interrupt flag of the last message.
const Sent = struct {
    arena: Allocator,
    to: ?[]const u32 = null,
    text: []const u8 = "",
    interrupt: bool = false,

    fn send(
        ctx: *anyopaque,
        _: []const u8,
        _: tools.Env,
        _: tools.Call,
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
};

fn sendMessage(io: std.Io, sent: *Sent, args_json: []const u8) tools.Result {
    var abort: Latch = .{};
    return message_tool.execute(&message_tool, .{
        .env = .{ .io = io, .environ = .empty },
        .call = .{ .abort = &abort },
        .runtime = .{ .ptr = sent, .vtable = &.{ .send_agent_message = Sent.send } },
    }, sent.arena, args_json);
}

test "agent__message sends to a number or a list of numbers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var sent: Sent = .{ .arena = arena_state.allocator() };

    try testing.expect(!sendMessage(testing.io, &sent, "{\"to\":2,\"text\":\"hi\"}").is_error);
    try testing.expectEqualSlices(u32, &.{2}, sent.to.?);
    try testing.expectEqualStrings("hi", sent.text);
    try testing.expect(!sent.interrupt);

    try testing.expect(!sendMessage(testing.io, &sent, "{\"to\":[1,3],\"text\":\"hi\",\"interrupt\":true}").is_error);
    try testing.expectEqualSlices(u32, &.{ 1, 3 }, sent.to.?);
    try testing.expect(sent.interrupt);
}

test "agent__message refuses arguments without recipients or text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var sent: Sent = .{ .arena = arena_state.allocator() };

    for ([_][]const u8{
        "{}",
        "{\"to\":\"2\",\"text\":\"hi\"}",
        "{\"to\":\"parent\",\"text\":\"hi\"}",
        "{\"to\":-1,\"text\":\"hi\"}",
        "{\"to\":[],\"text\":\"hi\"}",
        "{\"to\":[1,\"x\"],\"text\":\"hi\"}",
        "{\"to\":2}",
        "{\"to\":2,\"text\":\"\"}",
        "{\"text\":\"hi\"}",
    }) |args| {
        const result = sendMessage(testing.io, &sent, args);
        try testing.expect(result.is_error);
        try testing.expectStringStartsWith(result.text, "invalid arguments for agent__message");
    }
    try testing.expectEqual(null, sent.to);

    try testing.expect(std.mem.find(u8, message_tool.parameters_json, "\"anyOf\"") != null);
    try testing.expect(std.mem.find(u8, message_tool.parameters_json, "\"maxItems\":64") != null);
    try testing.expect(std.mem.find(u8, message_tool.parameters_json, "\"required\":[\"to\",\"text\"]") != null);

    var over: std.Io.Writer.Allocating = .init(arena_state.allocator());
    try over.writer.writeAll("{\"to\":[");
    for (0..max_recipients + 1) |i| {
        if (i > 0) try over.writer.writeByte(',');
        try over.writer.writeByte('1');
    }
    try over.writer.writeAll("],\"text\":\"hi\"}");
    const capped = sendMessage(testing.io, &sent, over.written());
    try testing.expect(capped.is_error);
    try testing.expectEqualStrings("not sent: at most 64 recipients per message", capped.text);
    try testing.expectEqual(null, sent.to);
}

test "agent__message render names the recipients and shows the text as markdown" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sent = (try message_tool.render_call.?(
        &message_tool,
        .{ .cwd = "." },
        arena,
        "{\"to\":[1,3],\"text\":\"- step 1\"}",
    )).?;
    try testing.expectEqualStrings("to 1, 3", sent.summary[0].text);
    try testing.expectEqualStrings("- step 1", sent.body[0].bundle.markdown().?);

    const one = (try message_tool.render_call.?(&message_tool, .{ .cwd = "." }, arena, "{\"to\":2,\"text\":\"hi\"}")).?;
    try testing.expectEqualStrings("to 2", one.summary[0].text);
}

test "agent__interrupt validates agent number, calls runtime.interruptAgent, and renders target" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Tracker = struct {
        const Self = @This();
        target: ?u32 = null,
        fn interrupt(raw: *anyopaque, _: []const u8, _: Allocator, agent: u32) tools.Result {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.target = agent;
            return .{ .text = "interrupted agent 2" };
        }
    };
    var tracker: Tracker = .{};
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
        .runtime = .{ .ptr = &tracker, .vtable = &.{ .interrupt_agent = Tracker.interrupt } },
    };

    const ok = interrupt_tool.execute(&interrupt_tool, ctx, arena, "{\"agent\":2}");
    try testing.expect(!ok.is_error);
    try testing.expectEqual(@as(?u32, 2), tracker.target);
    try testing.expectEqualStrings("interrupted agent 2", ok.text);

    for ([_][]const u8{ "{}", "{\"agent\":\"x\"}", "{\"agent\":-1}" }) |bad| {
        const res = interrupt_tool.execute(&interrupt_tool, ctx, arena, bad);
        try testing.expect(res.is_error);
        try testing.expectStringStartsWith(res.text, "invalid arguments for agent__interrupt");
    }

    try testing.expect(std.mem.find(u8, interrupt_tool.parameters_json, "\"required\":[\"agent\"]") != null);
}

test "agent__spawn and agent__message declare structured result schemas" {
    try testing.expect(std.mem.find(u8, spawn_tool.result_json, "\"agent\":{\"type\":\"string\"}") != null);
    try testing.expect(std.mem.find(u8, spawn_tool.result_json, "\"number\":{\"type\":\"integer\"}") != null);
    try testing.expect(std.mem.find(u8, spawn_tool.result_json, "\"job\":{\"type\":\"integer\"}") == null);
    try testing.expect(std.mem.find(u8, spawn_tool.result_json, "\"required\":[\"agent\",\"number\"]") != null);

    try testing.expect(std.mem.find(u8, message_tool.result_json, "\"recipients\":{\"type\":\"array\"") != null);
    try testing.expect(std.mem.find(u8, message_tool.result_json, "\"sent\":{\"type\":\"boolean\"}") != null);
    try testing.expect(std.mem.find(u8, message_tool.result_json, "\"error\":{\"type\":\"string\"}") != null);
    try testing.expect(std.mem.find(u8, message_tool.result_json, "\"reply\":{\"type\":\"string\"}") != null);
}

/// The agents that the last continue step waited for.
const Waited = struct {
    numbers: [4]u32 = undefined,
    count: usize = 0,

    fn wait(ctx: *anyopaque, _: []const u8, _: tools.Call, arena: Allocator, number: u32) WaitResult {
        const self: *Waited = @ptrCast(@alignCast(ctx));
        self.numbers[self.count] = number;
        self.count += 1;
        const text = arena.print("reply of {d}", .{number}) catch "";
        return .{ .result = tools.plainResult(arena, text, number == 3), .reply = text };
    }
};

test "the continue step of the agent tools waits for each agent in its state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var waited: Waited = .{};
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort },
        .runtime = .{ .ptr = &waited, .vtable = &.{ .wait_agent = Waited.wait } },
    };
    var launched = tools.plainResult(arena, "started agent 2", false);
    launched.details_json = "{\"agent\":\"root/2\",\"number\":2}";
    const waiting = waitFor(arena, launched, &.{2});
    const spawned = spawn_tool.resumeFrom(ctx, arena, "{}", waiting.next.?);
    try testing.expectEqualStrings("reply of 2", spawned.text);
    try testing.expectEqualStrings(
        "{\"agent\":\"root/2\",\"number\":2,\"reply\":\"reply of 2\"}",
        spawned.details_json,
    );
    waited.count = 0;
    var sent = tools.plainResult(arena, "sent", false);
    sent.details_json =
        \\{"recipients":[{"agent":"root/1","number":1,"sent":true},{"agent":"root/3","number":3,"sent":true}]}
    ;
    const pending = waitFor(arena, sent, &.{ 1, 3 });
    const delivered = message_tool.resumeFrom(ctx, arena, "{}", pending.next.?);
    try testing.expect(delivered.is_error);
    try testing.expectEqualStrings("agent 1:\nreply of 1\n\nagent 3:\nreply of 3", delivered.text);
    const report = try std.json.parseFromSliceLeaky(std.json.Value, arena, delivered.details_json, .{});
    const receipts = report.object.get("recipients").?.array.items;
    try testing.expectEqual(2, receipts.len);
    try testing.expectEqualStrings("root/1", receipts[0].object.get("agent").?.string);
    try testing.expectEqualStrings("reply of 1", receipts[0].object.get("reply").?.string);
    try testing.expectEqualStrings("root/3", receipts[1].object.get("agent").?.string);
    try testing.expectEqualStrings("reply of 3", receipts[1].object.get("error").?.string);
    try testing.expect(receipts[1].object.get("sent").?.bool);
    waited.count = 0;

    const one = spawn_tool.evaluate(ctx, arena, "{}", "{\"agents\":[2]}");
    try testing.expectEqualStrings("reply of 2", one.text);
    try testing.expect(!one.is_error);
    try testing.expect(one.next == null);

    const both = message_tool.evaluate(ctx, arena, "{}", "{\"agents\":[1,3]}");
    try testing.expectEqualStrings("agent 1:\nreply of 1\n\nagent 3:\nreply of 3", both.text);
    try testing.expect(both.is_error);
    try testing.expectEqualSlices(u32, &.{ 2, 1, 3 }, waited.numbers[0..waited.count]);
}

test "waitingFor lists the agents that a job of an agent tool waits for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualSlices(u32, &.{ 1, 4 }, waitingFor(arena, message_tool_name, "{\"agents\":[1,4]}"));
    try testing.expectEqualSlices(u32, &.{2}, waitingFor(arena, tool_name, "{\"agents\":[2]}"));
    try testing.expectEqual(0, waitingFor(arena, "bash", "{\"agents\":[2]}").len);
    try testing.expectEqual(0, waitingFor(arena, tool_name, "not json").len);
}

test "agent__spawn continues by waiting for the agent it started" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = waitFor(arena, tools.plainResult(arena, "started agent 5", false), &.{5});
    try testing.expectEqualStrings("started agent 5", result.text);
    try testing.expectEqualStrings("{\"agents\":[5]}", result.next.?);
    try testing.expect(waitFor(arena, tools.plainResult(arena, "sent", false), &.{}).next == null);
}

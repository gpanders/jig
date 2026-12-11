//! The `agent` tools: `agent__spawn` starts an agent in the background that
//! does one task with a fresh context, `agent__message` sends messages
//! between agents, and `agent__interrupt` ends the run of an agent.

const std = @import("std");
const tools = @import("tools.zig");
const agents = @import("../prompt/agents.zig");
const Latch = @import("../base/Latch.zig");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const Definition = agents.Definition;
const default = agents.default;

pub const tool_name = "agent__spawn";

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

pub const preamble =
    \\You are a child agent: another agent gave you this task. Do it with the
    \\tools you have. Your last reply is all that the other agent sees, so end
    \\with what it needs: the answer, what you changed, and what is still open.
;

/// Parameters for starting a child agent.
pub const SpawnRequest = struct {
    title: []const u8,
    agent: []const u8,
    definition: ?*const Definition = null,
    task: []const u8,
    cwd: ?[]const u8 = null,
};

/// Starts child agents and sends messages between agents. `tool_ctx` carries
/// the caller's metadata, depth, abort latch, and jobs table. Returned slices
/// point into `arena`.
pub const Spawner = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        tool_ctx: tools.Context,
        arena: Allocator,
        req: SpawnRequest,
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
};

/// The definitions that `agent__spawn` can start. The core sets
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

    /// The `agent__spawn` tool, which starts the agents of `self`.
    pub fn tool(self: *Agents) tools.Tool {
        return .{
            .name = tool_name,
            .description = description,
            .namespace_description = namespace_description,
            .parameters_json = schema.schemaJson(Args),
            .result_json = schema.schemaJson(SpawnResult),
            .prompt = guidelines,
            .prompt_for = promptFor,
            .concurrent = true,
            .background = .never,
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
            .result_json = schema.schemaJson(MessageResult),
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

pub const SpawnResult = struct {
    agent: []const u8,
    number: u32,
    job: ?u32 = null,
};

pub const RecipientResult = struct {
    number: u32,
    agent: ?[]const u8 = null,
    job: ?u32 = null,
    sent: bool,
    @"error": ?[]const u8 = null,
};

pub const MessageResult = struct {
    recipients: []const RecipientResult,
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
    \\Start a child agent with a fresh conversation to do one task. It sees
    \\none of this conversation, only the prompt. The call returns at once
    \\with the agent's number and the number of the job that tracks it. The
    \\job ends with the agent's last reply. Child agents run at the same time.
;

const guidelines: []const []const u8 = &.{
    "Hand a task to a child agent when it needs many reads or searches whose output you do not need to keep, " ++
        "or when parts of the work do not depend on each other. Call agent__spawn several times in one reply to " ++
        "run them at the same time.",
    "Say in the prompt all that the child agent needs: the goal, the files and what to return.",
    "Do other work while child agents run, or end your reply to wait. Do not do the work of a child agent that " ++
        "still runs. To give a child agent more work, send it a message with agent__message.",
    "The section Agents lists the agents you can start.",
};

pub const lua_guideline =
    "For multi-agent loops (such as implement, review, fix), call `jig.tools.agent__spawn` from a `lua` script " ++
    "(use `background = true` and `timeout = 0` for long runs). It returns `result.number` and `result.job`. " ++
    "`jig.tools.job__wait{ id = result.job, timeout = 300 }` returns the child agent's last reply in " ++
    "`result.output` (and as its third return value `text`). " ++
    "`jig.tools.agent__message{ to = result.number, text = ... }` then runs the child agent again and returns " ++
    "`result.recipients[1].job` to wait on.";

pub const message_tool_name = "agent__message";

/// Maximum recipients allowed in one message.
pub const max_recipients: usize = 64;

const message_description =
    \\Send a message to other agents by number. A message to an agent that
    \\runs waits for the end of its current turn. A message to a quiescent
    \\agent starts a run. The result has one line for each recipient.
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

fn executeMessage(
    self_tool: *const tools.Tool,
    ctx: tools.Context,
    arena: Allocator,
    args_json: []const u8,
) tools.Result {
    const self: *Agents = @ptrCast(@alignCast(self_tool.ctx.?));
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
    const spawner = self.spawner orelse return tools.plainResult(arena, "messages cannot be sent here", true);
    const send = spawner.send orelse return tools.plainResult(arena, "messages cannot be sent here", true);
    return send(spawner.ctx, ctx, arena, to, args.text, args.interrupt);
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

fn execute(self_tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const self: *Agents = @ptrCast(@alignCast(self_tool.ctx.?));
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch
        return tools.plainResult(
            arena,
            "invalid arguments for agent__spawn: it needs a title and a prompt",
            true,
        );
    const spawner = self.spawner orelse return tools.plainResult(arena, "child agents cannot run here", true);
    const title = args.title.value;
    const name = if (args.agent) |agent| agent.value else default.name;
    const cwd = if (args.cwd) |dir| dir.value else null;
    const definition: ?*const Definition = if (cwd == null)
        (ctx.agents orelse self).find(name) orelse {
            const text = arena.print("there is no agent named {s}", .{name}) catch "there is no agent of that name";
            return tools.plainResult(arena, text, true);
        }
    else
        null;
    const task = arena.print("{s}\n\n{s}", .{ preamble, args.prompt.value }) catch
        return tools.plainResult(arena, "the child agent ran out of memory", true);
    return spawner.run(spawner.ctx, ctx, arena, .{
        .title = title,
        .agent = name,
        .definition = definition,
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
        _: tools.Context,
        _: Allocator,
        req: SpawnRequest,
    ) tools.Result {
        const self: *Started = @ptrCast(@alignCast(ctx));
        self.name = if (req.definition) |def| def.name else req.agent;
        self.task = req.task;
        self.cwd = req.cwd;
        return .{ .text = "" };
    }
};

test "agent__spawn starts the default agent with the task after the preamble" {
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
    }, arena, "{\"title\":\"d\",\"prompt\":\"find x\"}");
    try testing.expectEqualStrings("default", started.name);
    try testing.expectEqualStrings(preamble ++ "\n\nfind x", started.task);
    try testing.expectEqual(@as(?[]const u8, null), started.cwd);
}

test "agent__spawn forwards optional cwd and includes it in the call summary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var started: Started = .{};
    var set: Agents = .{ .spawner = .{ .ctx = &started, .run = Started.run } };
    const tool = set.tool();
    var abort: Latch = .{};
    const args = "{\"title\":\"d\",\"prompt\":\"find x\",\"agent\":\"scout\",\"cwd\":\"../other\"}";
    _ = tool.execute(&tool, .{
        .io = testing.io,
        .environ = .empty,
        .abort = &abort,
    }, arena, args);
    try testing.expectEqualStrings("scout", started.name);
    try testing.expectEqualStrings("../other", started.cwd.?);
    const rendered = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, args)).?;
    try testing.expectEqualStrings("scout: d (../other)", rendered.summary[0].text);
}

test "agent render emits a markdown body for the task" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var set: Agents = .{};
    const tool = set.tool();

    const spawn_args = "{\"title\":\"audit\",\"prompt\":\"**check** `x`\"}";
    const spawn = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, spawn_args)).?;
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
};

fn sendMessage(io: std.Io, sent: *Sent, args_json: []const u8) tools.Result {
    var set: Agents = .{ .spawner = .{ .ctx = sent, .run = Started.run, .send = Sent.send } };
    const tool = set.messageTool();
    var abort: Latch = .{};
    return tool.execute(&tool, .{ .io = io, .environ = .empty, .abort = &abort }, sent.arena, args_json);
}

test "agent__message sends to a number or a list of numbers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
        try testing.expect(std.mem.startsWith(u8, result.text, "invalid arguments for agent__message"));
    }
    try testing.expectEqual(null, sent.to);

    var set: Agents = .{};
    const message_tool = set.messageTool();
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var set: Agents = .{};
    const tool = set.messageTool();

    const sent = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, "{\"to\":[1,3],\"text\":\"- step 1\"}")).?;
    try testing.expectEqualStrings("to 1, 3", sent.summary[0].text);
    try testing.expectEqualStrings("- step 1", sent.body[0].bundle.markdown().?);

    const one = (try tool.render_call.?(&tool, .{ .cwd = "." }, arena, "{\"to\":2,\"text\":\"hi\"}")).?;
    try testing.expectEqualStrings("to 2", one.summary[0].text);
}

test "agent__interrupt validates agent number, calls spawner.interrupt, and renders target" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Tracker = struct {
        const Self = @This();
        target: ?u32 = null,
        fn interrupt(raw: *anyopaque, _: tools.Context, _: Allocator, agent: u32) tools.Result {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.target = agent;
            return .{ .text = "interrupted agent 2" };
        }
    };
    var tracker: Tracker = .{};
    var set: Agents = .{ .spawner = .{ .ctx = &tracker, .run = Started.run, .interrupt = Tracker.interrupt } };
    const tool = set.interruptTool();
    var abort: Latch = .{};
    const ctx: tools.Context = .{ .io = testing.io, .environ = .empty, .abort = &abort };

    const ok = tool.execute(&tool, ctx, arena, "{\"agent\":2}");
    try testing.expect(!ok.is_error);
    try testing.expectEqual(@as(?u32, 2), tracker.target);
    try testing.expectEqualStrings("interrupted agent 2", ok.text);

    for ([_][]const u8{ "{}", "{\"agent\":\"x\"}", "{\"agent\":-1}" }) |bad| {
        const res = tool.execute(&tool, ctx, arena, bad);
        try testing.expect(res.is_error);
        try testing.expect(std.mem.startsWith(u8, res.text, "invalid arguments for agent__interrupt"));
    }

    try testing.expect(std.mem.find(u8, tool.parameters_json, "\"required\":[\"agent\"]") != null);
}

test "agent__spawn and agent__message declare structured result schemas" {
    var set: Agents = .{};
    const spawn = set.tool();
    try testing.expect(std.mem.find(u8, spawn.result_json, "\"agent\":{\"type\":\"string\"}") != null);
    try testing.expect(std.mem.find(u8, spawn.result_json, "\"number\":{\"type\":\"integer\"}") != null);
    try testing.expect(std.mem.find(u8, spawn.result_json, "\"job\":{\"type\":\"integer\"}") != null);
    try testing.expect(std.mem.find(u8, spawn.result_json, "\"required\":[\"agent\",\"number\"]") != null);

    const msg = set.messageTool();
    try testing.expect(std.mem.find(u8, msg.result_json, "\"recipients\":{\"type\":\"array\"") != null);
    try testing.expect(std.mem.find(u8, msg.result_json, "\"sent\":{\"type\":\"boolean\"}") != null);
    try testing.expect(std.mem.find(u8, msg.result_json, "\"error\":{\"type\":\"string\"}") != null);
}

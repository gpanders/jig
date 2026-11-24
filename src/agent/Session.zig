//! A session's state and its run's commands, for the main session or a
//! subagent. A subagent's session nests its tool calls under its parent call.
//! It returns errors as tool results instead of UI notices.

const std = @import("std");

const provider = @import("../provider.zig");
const trace = @import("../trace.zig");
const models = @import("../models.zig");
const tools = @import("../tools.zig");
const protocol = @import("../protocol.zig");
const actions = @import("../ui/actions.zig");
const sessions = @import("../sessions.zig");
const compaction = @import("../compaction.zig");
const subagents = @import("../subagents.zig");
const system_prompt = @import("../prompt.zig");
const Block = protocol.core.Block;
const Notice = protocol.core.Notice;

const Message = provider.Message;
const ToolCall = provider.ToolCall;
const Agent = @import("agent.zig").Agent;
const Stream = @import("Stream.zig");
const Summary = @import("Summary.zig");
const Run = @import("Run.zig");

const assert = std.debug.assert;

const Session = @This();
const UiSink = protocol.Sink(protocol.core.Message, .blocking);

/// How long a request waits for the tools of servers that still connect.
const tools_wait: std.Io.Duration = .fromSeconds(30);

agent: *Agent,
history: std.ArrayList(Message) = .empty,
/// Null when the session is not recorded, or after a write to it failed.
journal: ?*sessions.Journal = null,
/// The selection that the journal has last.
journaled: ?struct { model: []const u8, wanted: models.Level } = null,
/// The context of the last request, or a guess after a compaction.
context_tokens: u64 = 0,
/// The lines of the section `jig` of each request.
base_prompt: []const u8,
/// The tools that the request whose calls run now offered.
offered: []const tools.Definition = &.{},
/// The model of a subagent. Null follows the selection of the agent.
model: ?Agent.Chosen = null,
/// The call that started this session. Null for the conversation with the user.
parent: ?[]const u8 = null,
/// The tools the session can use. Null for all of them.
allowed: ?[]const []const u8 = null,
/// A subagent session's last problem, for its result.
problem: std.ArrayList(u8) = .empty,
/// The ids of the calls of the reply that runs now that the UI shows
/// nothing of.
hidden: []const []const u8 = &.{},
/// Whether the UI shows nothing of the session.
quiet: bool = false,
/// The files whose contents the session's model knows. Only the session's
/// calls change it, one at a time.
known: tools.Known,
/// Takes the session's messages for the UI. Null uses the agent's sink.
out: ?UiSink = null,

pub fn deinit(self: *Session) void {
    const gpa = self.agent.gpa;
    for (self.history.items) |message| message.deinit(gpa);
    self.history.deinit(gpa);
    self.problem.deinit(gpa);
    self.known.deinit();
    self.* = undefined;
}

pub fn chosen(self: *Session) Agent.Chosen {
    return self.model orelse self.agent.chosen().?;
}

/// Sends `message` toward the UI and takes ownership of it.
pub fn send(self: *const Session, message: protocol.core.Message) void {
    const out = self.out orelse self.agent.out;
    if (!out.send(message)) message.deinit(self.agent.gpa);
}

fn sendNotice(self: *const Session, kind: Notice.Kind, text: []const u8) void {
    // A provider detail can hold server text that is not UTF-8, or end inside a code point.
    const copy = self.agent.gpa.print("{f}", .{std.unicode.fmtUtf8(text)}) catch return;
    self.send(.{ .notice = .{ .kind = kind, .text = copy } });
}

/// Tells the user, or keeps the problem of a subagent for its result.
pub fn say(self: *Session, kind: Notice.Kind, text: []const u8) void {
    if (self.parent == null) return self.sendNotice(kind, text);
    if (kind != .err) return;
    self.problem.clearRetainingCapacity();
    self.problem.appendSlice(self.agent.gpa, text) catch {};
}

/// Takes the result of a write to the journal. After a write failed, the
/// file would have a hole, so the session stops writing to it.
pub fn keep(self: *Session, written: sessions.Journal.Error!void) void {
    written catch {
        self.journal = null;
        self.sendNotice(.err, "cannot write the session file; the session is not recorded from here on");
    };
}

/// Adds an event to the history. Frees it when it cannot.
pub fn addEvent(self: *Session, event: provider.Event) !void {
    self.history.append(self.agent.gpa, .{ .event = event }) catch |err| {
        event.deinit(self.agent.gpa);
        return err;
    };
    if (self.journal) |journal| self.keep(journal.event(event.source, event.text));
}

/// Adds a prompt of the user and takes ownership of it.
pub fn addPrompt(self: *Session, prompt: []const u8) !void {
    self.history.append(self.agent.gpa, .{ .user = prompt }) catch |err| {
        self.agent.gpa.free(prompt);
        return err;
    };
    if (self.journal) |journal| self.keep(journal.user(prompt));
}

/// Adds prompts of the user in order and takes ownership of them.
pub fn addPrompts(self: *Session, prompts: []const []const u8) !void {
    for (prompts, 0..) |prompt, index| {
        self.addPrompt(prompt) catch |err| {
            for (prompts[index + 1 ..]) |rest| self.agent.gpa.free(rest);
            return err;
        };
    }
}

fn offers(self: *const Session, name: []const u8) bool {
    for (self.offered) |definition| {
        if (std.mem.eql(u8, definition.name, name)) return true;
    }
    return false;
}

fn mayUse(self: *const Session, name: []const u8) bool {
    return self.parent == null or subagents.mayUse(self.allowed, name);
}

/// The definitions of the tools that the run can use now, in `arena`.
fn definitions(self: *const Session, arena: std.mem.Allocator) ![]const tools.Definition {
    const all = try self.agent.registry.definitionsNow(arena);
    if (self.parent == null) return all;
    var kept: std.ArrayList(tools.Definition) = try .initCapacity(arena, all.len);
    for (all) |definition| {
        if (self.mayUse(definition.name)) kept.appendAssumeCapacity(definition);
    }
    return kept.items;
}

/// The system prompt and the tools of a request, after the hooks changed
/// them.
fn request(self: *const Session, arena: std.mem.Allocator, metadata: tools.Context.Metadata) !struct { system: []const u8, tools: []const tools.Definition } {
    const agent = self.agent;
    const sections = if (agent.prompt) |source|
        try source.sections(arena, self.base_prompt, self.parent == null)
    else
        try arena.dupe(system_prompt.Section, &.{.{ .name = "jig", .lines = try arena.dupe([]const u8, &.{self.base_prompt}) }});
    const shown = agent.registry.beforeRequest(arena, .{ .sections = sections, .tools = try self.definitions(arena), .run = metadata }, agent.notifier());
    const guides = try arena.alloc(system_prompt.Guide, shown.tools.len);
    for (guides, shown.tools) |*guide, definition| guide.* = .{ .name = definition.name, .prompt = definition.prompt };
    return .{ .system = try system_prompt.render(arena, try system_prompt.withTools(arena, shown.sections, guides)), .tools = shown.tools };
}

/// The current request and its reply, for one turn. The run's commands
/// share it.
pub const Exchange = struct {
    /// The prompt's model while its catalog is pending. Only the first
    /// request checks it.
    waited: ?[]const u8,
    /// The unavailable model's name, for the notice.
    unavailable: []const u8 = "",
    now: Agent.Chosen = undefined,
    /// Holds the hooks' changes to the prompt until the next request.
    prompt_arena: std.heap.ArenaAllocator,
    system: []const u8 = "",
    stream: ?Stream = null,
    diagnostics: provider.Diagnostics = .{},
    /// The kept reply's calls. The history owns them.
    calls: []const ToolCall = &.{},
    /// The user's instructions for a summary. Owned.
    instructions: []const u8 = "",
    /// From `compact` until `record_summary`.
    summary: ?Summarized = null,
};

pub const Summarized = struct {
    writer: Agent.Writer,
    usage: ?provider.Usage,
    /// Null when no summary came. Owned.
    text: ?[]const u8 = null,
    /// The number of oldest messages to replace.
    at: u32,
};

pub fn endExchange(self: *Session, exchange: *Exchange) void {
    const gpa = self.agent.gpa;
    self.endStream(exchange);
    self.offered = &.{};
    exchange.prompt_arena.deinit();
    gpa.free(exchange.instructions);
    if (exchange.summary) |summary| if (summary.text) |text| gpa.free(text);
}

fn endStream(self: *Session, exchange: *Exchange) void {
    self.hidden = &.{};
    exchange.calls = &.{};
    if (exchange.stream) |*stream| stream.deinit();
    exchange.stream = null;
}

/// Runs one `Run.Command`. Returns the run's next event when the command
/// has an answer. The owner runs `call`, `take_prompts`,
/// `take_wakes`, `cancel` and `end` itself.
pub fn execute(self: *Session, exchange: *Exchange, command: Run.Command) !?Run.Event {
    const agent = self.agent;
    switch (command) {
        .check_model => return .{ .model = self.checkModel(exchange) },
        .record_selection => self.recordSelection(exchange.now),
        .compact => |why| {
            const ok = try self.summarize(exchange, why);
            return .{ .compacted = if (ok) .ok else .failed };
        },
        .record_summary => self.keepSummary(exchange),
        .wait_tools => {
            // Wait for still-connecting MCP servers to list their tools.
            agent.registry.settle(&agent.abort, tools_wait);
            return .tools_ready;
        },
        .prepare => {
            try self.prepare(exchange);
            return .prepared;
        },
        .stream => return .{ .streamed = try self.streamReply(exchange) },
        .record_usage => if (exchange.stream.?.usage) |usage| {
            self.recordUsage(exchange.now.entry, exchange.now.name, usage);
        },
        .drop_shown => if (exchange.stream) |*stream| self.dropShown(stream),
        .keep_reply => try self.keepReply(exchange),
        .answer_calls => |why| for (exchange.calls) |call| try self.recordPlain(call.id, switch (why) {
            .ended_early => "not run: the reply ended early",
            .truncated => "the output was truncated; re-issue the call",
        }),
        .skip_calls => |index| try self.skipRemaining(exchange.calls[index..]),
        .notice => |problem| self.tell(exchange, problem),
        .call, .take_prompts, .take_wakes, .cancel, .end => unreachable,
    }
    return null;
}

/// The selected model, or `pending` while its catalog has not come.
pub fn checkModel(self: *Session, exchange: *Exchange) Run.Model {
    const agent = self.agent;
    // Selection changes apply on the next request.
    const now = self.chosen();
    if (exchange.waited == null and now.entry.pending) exchange.waited = now.name;
    if (exchange.waited) |wanted| {
        if (now.entry.pending) return .pending;
        exchange.waited = null;
        if (!std.mem.eql(u8, now.name, wanted)) {
            exchange.unavailable = wanted;
            return .unavailable;
        }
    }
    exchange.now = now;
    const over_limit = agent.compaction.auto and compaction.overLimit(agent.compaction, now.entry, self.context_tokens);
    return .{ .ready = .{ .over_limit = over_limit } };
}

fn recordSelection(self: *Session, now: Agent.Chosen) void {
    const journal = self.journal orelse return;
    if (self.journaled) |last| {
        if (std.mem.eql(u8, now.name, last.model) and now.selection.wanted == last.wanted) return;
    }
    self.journaled = .{ .model = now.name, .wanted = now.selection.wanted };
    self.keep(journal.selection(now.name, now.selection.wanted));
}

fn prepare(self: *Session, exchange: *Exchange) !void {
    const now = exchange.now;
    self.offered = &.{};
    _ = exchange.prompt_arena.reset(.retain_capacity);
    const hooks = trace.begin("agent.before_request");
    defer hooks.end();
    const metadata = self.agent.metadata(now.entry, now.name, now.selection.level);
    const shown = try self.request(exchange.prompt_arena.allocator(), metadata);
    exchange.system = shown.system;
    self.offered = shown.tools;
}

fn streamReply(self: *Session, exchange: *Exchange) !Run.Streamed {
    const agent = self.agent;
    const now = exchange.now;
    self.endStream(exchange);
    exchange.stream = .{ .session = self, .model = now.name, .arena = .init(agent.gpa) };
    const stream = &exchange.stream.?;
    exchange.diagnostics = .{};
    const span = trace.begin("agent.reply");
    const reply = agent.providerOf(now.entry).?.stream(
        .{
            .system = exchange.system,
            .messages = self.history.items,
            .tools = self.offered,
            .model = now.entry,
            .level = now.selection.level,
            .session_id = agent.affinityId(),
        },
        stream.sink(),
        &agent.abort,
        &exchange.diagnostics,
    );
    span.end();
    const interrupted = agent.abort.isSet();
    const finish = reply catch |err| {
        if (err == error.OutOfMemory and !interrupted) return .out_of_memory;
        return .{ .failed = .{ .overflow = err == error.ContextOverflow } };
    };
    if (stream.out_of_memory and !interrupted) return .out_of_memory;
    // The owner holds the events, so it sets `wakes`.
    return .{ .finished = .{ .reason = finish, .calls = @intCast(stream.calls.items.len), .wakes = false } };
}

fn keepReply(self: *Session, exchange: *Exchange) !void {
    const gpa = self.agent.gpa;
    const stream = &exchange.stream.?;
    try self.history.ensureUnusedCapacity(gpa, 1);
    const text = try stream.text.toOwnedSlice(gpa);
    errdefer gpa.free(text);
    const thinking = try stream.thinking.toOwnedSlice(gpa);
    errdefer gpa.free(thinking);
    const calls = try stream.calls.toOwnedSlice(gpa);
    const answer: provider.Assistant = .{
        .text = text,
        .thinking = thinking,
        .tool_calls = calls,
        .state = stream.state,
    };
    stream.state = null;
    self.history.appendAssumeCapacity(.{ .assistant = answer });
    if (self.journal) |journal| self.keep(journal.assistant(exchange.now.name, answer, stream.shown.items));
    exchange.calls = calls;
    self.hidden = try hiddenCalls(stream.arena.allocator(), calls, stream.shown.items);
}

fn tell(self: *Session, exchange: *const Exchange, problem: Run.Problem) void {
    const detail = exchange.diagnostics.message();
    switch (problem) {
        .interrupted => self.say(.interrupted, "interrupted"),
        .model_unavailable => {
            var buffer: [256]u8 = undefined;
            const text = "the prompt did not run: the model {s} is not available";
            const fallback = "the prompt did not run: its model is not available";
            self.say(.err, std.mem.print(&buffer, text, .{exchange.unavailable}) catch fallback);
        },
        .provider_error => self.say(.err, if (detail.len == 0) "provider error" else detail),
        .filtered => self.say(.err, "the provider's content filter stopped the reply"),
        .ended_early => {
            if (detail.len == 0) return self.say(.err, "the reply ended early");
            const prefix = "the reply ended early: ";
            var buffer: [prefix.len + exchange.diagnostics.buffer.len]u8 = undefined;
            self.say(.err, std.mem.print(&buffer, prefix ++ "{s}", .{detail}) catch unreachable);
        },
        .token_limit => self.say(.err, "the reply reached the token limit"),
    }
}

fn hiddenCalls(arena: std.mem.Allocator, calls: []const ToolCall, shown: []const ?sessions.Assistant.Shown) ![]const []const u8 {
    var hidden: std.ArrayList([]const u8) = .empty;
    for (calls, 0..) |call, index| if (showsNothing(shown, index)) try hidden.append(arena, call.id);
    return hidden.items;
}

fn showsNothing(shown: []const ?sessions.Assistant.Shown, index: usize) bool {
    if (index >= shown.len) return false;
    const known = shown[index] orelse return false;
    return known == .nothing;
}

fn hides(self: *const Session, call_id: []const u8) bool {
    if (self.quiet) return true;
    for (self.hidden) |id| if (std.mem.eql(u8, id, call_id)) return true;
    return false;
}

/// Upper bound on concurrent tool calls executed in one batch.
pub const max_concurrent_calls: u32 = 16;

/// How many calls at the start of `calls` run at the same time: consecutive
/// read-only calls, or consecutive calls of a same-tool concurrent tool (such
/// as `agent`), up to `max_concurrent_calls`; otherwise one call.
pub fn together(self: *const Session, calls: []const ToolCall) usize {
    if (calls.len == 0) return 0;
    const registry = self.agent.registry;
    const first = registry.find(calls[0].name) orelse return 1;
    const mode = first.concurrency();
    if (mode == .serial) return 1;
    const limit = @min(calls.len, max_concurrent_calls);
    var count: usize = 1;
    while (count < limit) : (count += 1) {
        const next = registry.find(calls[count].name) orelse break;
        switch (mode) {
            .serial => unreachable,
            .read_only => if (next.concurrency() != .read_only) break,
            .same_tool => if (!std.mem.eql(u8, next.name, first.name)) break,
        }
    }
    return count;
}

fn context(self: *Session, raw_call_id: []const u8, scoped_call_id: []const u8, queue: ?*tools.Actions) tools.Context {
    const agent = self.agent;
    const now = self.chosen();
    const metadata = agent.metadata(now.entry, now.name, now.selection.level);
    const hidden = self.hides(raw_call_id);
    return .{ .io = agent.io, .environ = agent.environ, .abort = &agent.abort, .notify = agent.notifier(), .activity = if (self.parent == null) agent.activitySetter() else null, .sandbox = agent.sandbox, .actions = queue, .jobs = agent.jobs, .call_id = scoped_call_id, .hidden = hidden, .tools = .{ .registry = agent.registry, .ctx = self, .allows = allows }, .known = &self.known, .output = if (hidden) null else agent.outputSender(), .spill = agent.spill, .metadata = metadata };
}

pub fn allows(ctx: ?*const anyopaque, name: []const u8) bool {
    const self: *const Session = @ptrCast(@alignCast(ctx.?));
    return self.mayUse(name);
}

/// Concurrent tool calls from one reply and their results. A worker executes
/// them. The owner records the results in order.
pub const Batch = struct {
    session: *Session,
    calls: []const ToolCall,
    results: []Outcome,

    pub const Outcome = struct {
        arena: std.heap.ArenaAllocator,
        /// Null when the call ran out of memory.
        result: ?tools.Result = null,
    };

    pub fn init(session: *Session, calls: []const ToolCall) !Batch {
        const gpa = session.agent.gpa;
        const results = try gpa.alloc(Outcome, calls.len);
        for (results) |*outcome| outcome.* = .{ .arena = .init(gpa) };
        return .{ .session = session, .calls = calls, .results = results };
    }

    pub fn deinit(self: *Batch) void {
        for (self.results) |*outcome| outcome.arena.deinit();
        self.session.agent.gpa.free(self.results);
        self.* = undefined;
    }
};

/// Executes `batch`'s calls and populates each result. Mutates only `self.known`.
pub fn runBatch(self: *Session, batch: *Batch) void {
    const agent = self.agent;
    if (batch.calls.len == 1) {
        // Only the top-level conversation forwards running-call actions.
        const queue: ?*tools.Actions = if (self.parent == null) &agent.actions else null;
        const outcome = &batch.results[0];
        outcome.result = self.runCall(outcome.arena.allocator(), batch.calls[0], queue, .alone) catch null;
        return;
    }
    const Slot = struct {
        fn work(session: *Session, outcome: *Batch.Outcome, call: ToolCall) void {
            outcome.result = session.runCall(outcome.arena.allocator(), call, null, .together) catch null;
        }
    };
    var group: std.Io.Group = .init;
    defer group.cancel(agent.io);
    for (batch.results, batch.calls) |*outcome, call| {
        group.concurrent(agent.io, Slot.work, .{ self, outcome, call }) catch Slot.work(self, outcome, call);
    }
    group.await(agent.io) catch |err| switch (err) {
        error.Canceled => agent.io.recancel(),
    };
    for (batch.results) |*outcome| {
        const result = outcome.result orelse continue;
        outcome.result = self.noteChanges(outcome.arena.allocator(), result) catch null;
    }
}

pub fn recordBatch(self: *Session, batch: *const Batch) !void {
    for (batch.calls, batch.results) |call, outcome| {
        try self.recordResult(call.id, outcome.result orelse return error.OutOfMemory);
    }
}

const Sharing = enum { alone, together };

fn runCall(
    self: *Session,
    arena: std.mem.Allocator,
    call: ToolCall,
    queue: ?*tools.Actions,
    sharing: Sharing,
) !tools.Result {
    const span = trace.begin("agent.tool");
    defer span.end();
    const agent = self.agent;
    if (queue) |found| {
        // An action that came after its call ended is not for this one.
        var stale: [4]u8 = undefined;
        _ = found.getUncancelable(agent.io, &stale, 0) catch 0;
    }
    const scoped_id = if (self.parent) |parent|
        try arena.print("{s}/{s}", .{ parent, call.id })
    else
        call.id;
    if (!self.mayUse(call.name)) return tools.plainResult(arena, "not run: this agent cannot use the tool", true);
    if (!self.offers(call.name)) return tools.plainResult(arena, "not run: the request did not offer the tool", true);
    const ctx = self.context(call.id, scoped_id, queue);
    const result = agent.registry.call(ctx, arena, call.name, call.args_json);
    return switch (sharing) {
        .alone => self.noteChanges(arena, result),
        // The batch notes the changes once every call ended.
        .together => result,
    };
}

/// `result` with a note at the end of its text, for the model, when files
/// that the model read changed since it read them.
fn noteChanges(self: *Session, arena: std.mem.Allocator, result: tools.Result) !tools.Result {
    const note = try self.known.check(self.agent.io, arena) orelse return result;
    var noted = result;
    const gap = if (result.text.len == 0) "" else if (std.mem.endsWith(u8, result.text, "\n")) "\n" else "\n\n";
    noted.text = try std.mem.concat(arena, u8, &.{ result.text, gap, note });
    return noted;
}

/// The id that a UI knows a call by. The calls of a subagent are under
/// its own call, so that two sessions cannot give one id.
pub fn uiId(self: *const Session, call_id: []const u8) ![]u8 {
    const gpa = self.agent.gpa;
    const parent = self.parent orelse return gpa.dupe(u8, call_id);
    return gpa.print("{s}/{s}", .{ parent, call_id });
}

/// Notifies the UI that a tool call has started along with its actions.
pub fn sendStart(self: *Session, call: ToolCall) !void {
    if (self.hides(call.id)) return;
    const agent = self.agent;
    const gpa = agent.gpa;
    const declared: []const tools.Action = if (self.parent != null)
        &.{}
    else if (agent.registry.find(call.name)) |tool| tool.actions else &.{};
    const offered = try gpa.alloc(tools.Action, declared.len);
    var done: usize = 0;
    errdefer actions.freeList(gpa, offered[0..done]);
    for (declared, offered) |source, *action| {
        const name = try gpa.print("{s}.{s}", .{ call.name, source.name });
        errdefer gpa.free(name);
        action.* = .{ .name = name, .label = try gpa.dupe(u8, source.label) };
        done += 1;
    }
    const id = try self.uiId(call.id);
    const now = std.Io.Clock.real.now(agent.io);
    const started_ms: i64 = @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_ms));
    self.send(.{ .tool_start = .{ .call_id = id, .started_ms = started_ms, .actions = offered } });
}

/// Adds the usage of one request to the session and tells the UI.
fn recordUsage(self: *Session, model: *const models.Entry, name: []const u8, usage: provider.Usage) void {
    self.context_tokens = usage.total();
    self.reportUsage(model, name, usage, self.context_tokens);
}

/// Adds the usage of one request to the session. The UI shows the
/// context of the conversation with the user, so a subagent leaves it as
/// it is.
fn reportUsage(self: *Session, model: *const models.Entry, name: []const u8, usage: provider.Usage, context_tokens: u64) void {
    const agent = self.agent;
    if (self.journal) |journal| self.keep(journal.usage(name, usage));
    const main = &agent.conversation;
    const report = if (self.parent == null)
        agent.addUsage(name, usage, context_tokens, model.context_window)
    else
        agent.addUsage(name, usage, main.context_tokens, main.chosen().entry.context_window);
    if (report) |found| self.send(.{ .usage = found });
}

/// Summarizes the older history and keeps the summary in `exchange` for
/// `keepSummary`. Returns whether a summary came.
fn summarize(self: *Session, exchange: *Exchange, why: Run.Compaction) !bool {
    const agent = self.agent;
    const gpa = agent.gpa;
    assert(exchange.summary == null);
    const now = exchange.now;
    const limits = compaction.limits(agent.compaction, now.entry);
    const at = compaction.cut(self.history.items, limits.keep_recent) orelse {
        self.say(
            if (why == .manual) .info else .err,
            "nothing to compact: the conversation is not longer than what compaction keeps",
        );
        return false;
    };
    const writer = agent.summaryWriter(now) orelse {
        var buffer: [256]u8 = undefined;
        const model = agent.compaction.model.?;
        self.say(.err, std.mem.print(&buffer, "cannot compact: the model {s} is not available", .{model}) catch
            "cannot compact: its model is not available");
        return false;
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const messages = try arena.alloc(Message, at + 1);
    @memcpy(messages[0..at], self.history.items[0..at]);
    messages[at] = .{ .user = try compaction.request(arena, agent.compaction, exchange.instructions) };
    const shown = try self.request(
        arena,
        agent.metadata(writer.entry, writer.name, writer.level),
    );

    const shows = self.parent == null;
    if (shows) {
        agent.events.putUncancelable(agent.io, .{ .compacting = true }) catch unreachable;
    }
    defer if (shows) {
        agent.events.putUncancelable(agent.io, .{ .compacting = false }) catch unreachable;
    };
    var summary: Summary = .{ .gpa = gpa };
    defer summary.deinit();
    var diagnostics: provider.Diagnostics = .{};
    const reply = agent.providerOf(writer.entry).?.stream(
        .{
            .system = shown.system,
            .messages = messages,
            .tools = shown.tools,
            .model = writer.entry,
            .level = writer.level,
            .session_id = agent.affinityId(),
        },
        summary.sink(),
        &agent.abort,
        &diagnostics,
    );

    const text = std.mem.trim(u8, summary.text.items, &std.ascii.whitespace);
    const ok = if (reply) |_| !summary.out_of_memory and text.len > 0 and !agent.abort.isSet() else |_| false;
    exchange.summary = .{ .writer = writer, .usage = summary.usage, .at = @intCast(at) };
    if (ok) {
        exchange.summary.?.text = try gpa.dupe(u8, text);
        return true;
    }
    if (agent.abort.isSet()) return false;
    if (reply) |_| {} else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    if (summary.out_of_memory) return error.OutOfMemory;
    const detail = diagnostics.message();
    const failure = if (reply) |_|
        (if (summary.calls > 0)
            "the model called a tool instead of writing a summary"
        else
            "the model wrote no summary")
    else |_| if (detail.len == 0) "provider error" else detail;
    var buffer: [64 + diagnostics.buffer.len]u8 = undefined;
    self.say(.err, std.mem.print(&buffer, "compaction failed: {s}", .{failure}) catch "compaction failed");
    return false;
}

/// Records the kept summary's usage. Replaces the older history with the
/// summary when one came.
fn keepSummary(self: *Session, exchange: *Exchange) void {
    const gpa = self.agent.gpa;
    const summarized = exchange.summary orelse return;
    exchange.summary = null;
    const before = if (self.context_tokens > 0) self.context_tokens else compaction.estimateAll(self.history.items);
    const after = if (summarized.text) |text|
        before -| compaction.estimateAll(self.history.items[0..summarized.at]) +
            compaction.estimate(.{ .summary = text }) + compaction.summary_intro.len / 4
    else
        before;
    if (summarized.usage) |usage| {
        if (summarized.text != null) self.context_tokens = after;
        self.reportUsage(summarized.writer.entry, summarized.writer.name, usage, self.context_tokens);
    }
    const text = summarized.text orelse return;
    assert(summarized.at >= 1);
    for (self.history.items[0..summarized.at]) |message| message.deinit(gpa);
    self.history.replaceRangeAssumeCapacity(0, summarized.at, &.{.{ .summary = text }});
    if (self.journal) |journal| {
        self.keep(journal.compaction(text, self.history.items.len - 1, before, after, summarized.writer.name));
    }
    self.context_tokens = after;
    var buffer: [64]u8 = undefined;
    self.say(.info, compaction.describe(&buffer, before, after));
}

fn skipRemaining(self: *Session, calls: []const ToolCall) !void {
    const skip = "not run: aborted by user";
    for (calls) |call| try self.recordPlain(call.id, skip);
}

/// Records a failed result that the agent wrote itself.
fn recordPlain(self: *Session, call_id: []const u8, text: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(self.agent.gpa);
    defer arena_state.deinit();
    try self.recordResult(call_id, tools.plainResult(arena_state.allocator(), text, true));
}

fn recordResult(self: *Session, call_id: []const u8, result: tools.Result) !void {
    const gpa = self.agent.gpa;
    try self.history.ensureUnusedCapacity(gpa, 1);
    const id = try gpa.dupe(u8, call_id);
    errdefer gpa.free(id);
    // Tool output can hold any bytes, and the request JSON needs UTF-8.
    const text = if (std.unicode.utf8ValidateSlice(result.text))
        try gpa.dupe(u8, result.text)
    else
        try gpa.print("{f}", .{std.unicode.fmtUtf8(result.text)});
    errdefer gpa.free(text);
    const images = try provider.dupeImages(gpa, result.images);
    self.history.appendAssumeCapacity(.{
        .tool_result = .{
            .call_id = id,
            .text = text,
            .images = images,
        },
    });
    // A call without a result breaks every later request, so a failure here
    // only hides the result from the UI.
    self.showResult(call_id, text, result) catch {
        if (self.journal) |journal| {
            self.keep(
                journal.toolResult(
                    call_id,
                    result.is_error,
                    text,
                    images,
                    .{},
                    .{ .text = text },
                ),
            );
        }
    };
}

/// Tells the UI that the calls that a dropped reply showed do not run.
/// Neither the history nor the journal has them.
fn dropShown(self: *Session, stream: *const Stream) void {
    if (self.quiet) return;
    const gpa = self.agent.gpa;
    for (stream.calls.items, 0..) |call, index| {
        if (showsNothing(stream.shown.items, index)) continue;
        const id = self.uiId(call.id) catch continue;
        const text = gpa.dupe(u8, "not run") catch {
            gpa.free(id);
            continue;
        };
        self.send(.{ .tool_result = .{
            .call_id = id,
            .is_error = true,
            .summary = .{ .text = text },
            .expanded = .{},
        } });
    }
}

/// Records the tool result and notifies the UI. `text` is sent to the model.
fn showResult(self: *Session, call_id: []const u8, text: []const u8, result: tools.Result) !void {
    const gpa = self.agent.gpa;
    const id = try self.uiId(call_id);
    errdefer gpa.free(id);
    const summary: Block = try .init(gpa, result.summary);
    errdefer summary.deinit(gpa);
    const expanded: Block = try .init(gpa, result.expanded);
    if (self.journal) |journal| self.keep(journal.toolResult(call_id, result.is_error, text, result.images, summary, expanded));
    const message: protocol.core.Message = .{
        .tool_result = .{
            .call_id = id,
            .is_error = result.is_error,
            .summary = summary,
            .expanded = expanded,
        },
    };
    if (self.hides(call_id)) return message.deinit(gpa);
    self.send(message);
}

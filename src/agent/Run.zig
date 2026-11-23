//! Conversation state and execution loop for the main session or a subagent.
//! Subagent runs nest tool calls under their parent call and return errors as
//! tool results instead of UI notices.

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

const Run = @This();

/// How long a request waits for the tools of servers that still connect.
const tools_wait: std.Io.Duration = .fromSeconds(30);

agent: *Agent,
history: std.ArrayList(Message) = .empty,
/// Null when the run is not recorded, or after a write to it failed.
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
/// The call that started this run. Null for the conversation with the user.
parent: ?[]const u8 = null,
/// The tools the run can use. Null for all of them.
allowed: ?[]const []const u8 = null,
/// The last problem of a subagent's run, for its result.
problem: std.ArrayList(u8) = .empty,
/// The ids of the calls of the reply that runs now that the UI shows
/// nothing of.
hidden: []const []const u8 = &.{},
/// Whether the UI shows nothing of the run.
quiet: bool = false,
/// The files whose contents the model of the run knows. Only the calls of
/// the run change it, one at a time.
known: tools.Known,
/// Whether the prompts that the user submits during the run join it.
steered: bool = false,

pub fn deinit(self: *Run) void {
    const gpa = self.agent.gpa;
    for (self.history.items) |message| message.deinit(gpa);
    self.history.deinit(gpa);
    self.problem.deinit(gpa);
    self.known.deinit();
    self.* = undefined;
}

pub fn chosen(self: *Run) Agent.Chosen {
    return self.model orelse self.agent.chosen().?;
}

/// Tells the user, or keeps the problem of a subagent for its result.
fn say(self: *Run, kind: Notice.Kind, text: []const u8) void {
    if (self.parent == null) return self.agent.sendNotice(kind, text);
    if (kind != .err) return;
    self.problem.clearRetainingCapacity();
    self.problem.appendSlice(self.agent.gpa, text) catch {};
}

/// Takes the result of a write to the journal. After a write failed, the
/// file would have a hole, so the run stops writing to it.
pub fn keep(self: *Run, written: sessions.Journal.Error!void) void {
    written catch {
        self.journal = null;
        self.agent.sendNotice(.err, "cannot write the session file; the session is not recorded from here on");
    };
}

/// Adds an event to the history. Frees it when it cannot.
pub fn hear(self: *Run, event: provider.Event) !void {
    self.history.append(self.agent.gpa, .{ .event = event }) catch |err| {
        event.deinit(self.agent.gpa);
        return err;
    };
    if (self.journal) |journal| self.keep(journal.event(event.source, event.text));
}

/// Adds a prompt of the user and takes ownership of it.
pub fn addPrompt(self: *Run, prompt: []const u8) !void {
    self.history.append(self.agent.gpa, .{ .user = prompt }) catch |err| {
        self.agent.gpa.free(prompt);
        return err;
    };
    if (self.journal) |journal| self.keep(journal.user(prompt));
}

/// Adds prompts of the user in order and takes ownership of them.
pub fn addPrompts(self: *Run, prompts: []const []const u8) !void {
    for (prompts, 0..) |prompt, index| {
        self.addPrompt(prompt) catch |err| {
            for (prompts[index + 1 ..]) |rest| self.agent.gpa.free(rest);
            return err;
        };
    }
}

/// Takes in the prompts that the user submitted during the run.
fn takePrompts(self: *Run) !void {
    if (!self.steered) return;
    const agent = self.agent;
    var take: Agent.Take = .{};
    agent.events.putOneUncancelable(agent.io, .{ .take = &take }) catch unreachable;
    take.done.waitUncancelable(agent.io);
    try self.addPrompts(take.prompts.items());
}

/// Takes in the events that came during the run. Returns how many. Only
/// the conversation with the user hears them.
fn takeWakes(self: *Run) !usize {
    if (self.parent != null) return 0;
    const agent = self.agent;
    var count: usize = 0;
    var buffer: [8]provider.Event = undefined;
    while (true) {
        const got = agent.wakes.getUncancelable(agent.io, &buffer, 0) catch 0;
        if (got == 0) return count;
        for (buffer[0..got], 0..) |event, index| {
            self.hear(event) catch |err| {
                for (buffer[index + 1 .. got]) |rest| rest.deinit(agent.gpa);
                return err;
            };
        }
        count += got;
    }
}

fn offers(self: *const Run, name: []const u8) bool {
    for (self.offered) |definition| {
        if (std.mem.eql(u8, definition.name, name)) return true;
    }
    return false;
}

fn mayUse(self: *const Run, name: []const u8) bool {
    return self.parent == null or subagents.mayUse(self.allowed, name);
}

/// The definitions of the tools that the run can use now, in `arena`.
fn definitions(self: *const Run, arena: std.mem.Allocator) ![]const tools.Definition {
    const all = try self.agent.registry.definitionsNow(arena);
    if (self.parent == null) return all;
    var kept: std.ArrayList(tools.Definition) = try .initCapacity(arena, all.len);
    for (all) |definition| {
        if (self.mayUse(definition.name)) kept.appendAssumeCapacity(definition);
    }
    return kept.items;
}

/// The system prompt and the tools of a request of `run`, after the
/// hooks changed them.
fn request(self: *const Run, arena: std.mem.Allocator, run: tools.Context.Metadata) !struct { system: []const u8, tools: []const tools.Definition } {
    const agent = self.agent;
    const sections = if (agent.prompt) |source|
        try source.sections(arena, self.base_prompt, self.parent == null)
    else
        try arena.dupe(system_prompt.Section, &.{.{ .name = "jig", .lines = try arena.dupe([]const u8, &.{self.base_prompt}) }});
    const shown = agent.registry.beforeRequest(arena, .{ .sections = sections, .tools = try self.definitions(arena), .run = run }, agent.notifier());
    const guides = try arena.alloc(system_prompt.Guide, shown.tools.len);
    for (guides, shown.tools) |*guide, definition| guide.* = .{ .name = definition.name, .prompt = definition.prompt };
    return .{ .system = try system_prompt.render(arena, try system_prompt.withTools(arena, shown.sections, guides)), .tools = shown.tools };
}

/// Asks the model until it answers without a call, the user interrupts,
/// or something fails.
pub fn loop(self: *Run, pending_model: ?[]const u8) !void {
    const agent = self.agent;
    const gpa = agent.gpa;
    // A compaction that failed is not tried again by itself in this run.
    var compacted_failed = false;
    var overflowed = false;
    var pending = pending_model;
    while (true) {
        _ = try self.takeWakes();
        // A change of the selection applies from the next request.
        var now = self.chosen();
        const waited = pending orelse if (now.entry.pending) now.name else null;
        pending = null;
        if (waited) |wanted| {
            while (now.entry.pending) {
                if (agent.abort.isSet()) {
                    self.say(.interrupted, "interrupted");
                    return;
                }
                std.Io.sleep(agent.io, .fromMilliseconds(20), .awake) catch return;
                now = self.chosen();
            }
            if (!std.mem.eql(u8, now.name, wanted)) {
                var buffer: [256]u8 = undefined;
                self.say(.err, std.mem.print(&buffer, "the prompt did not run: the model {s} is not available", .{wanted}) catch "the prompt did not run: its model is not available");
                return;
            }
        }
        const selection = now.selection;
        const model = now.entry;
        if (self.journal) |journal| if (self.journaled == null or !std.mem.eql(u8, now.name, self.journaled.?.model) or selection.wanted != self.journaled.?.wanted) {
            self.journaled = .{ .model = now.name, .wanted = selection.wanted };
            self.keep(journal.selection(now.name, selection.wanted));
        };
        if (agent.compaction.auto and !compacted_failed and compaction.overLimit(agent.compaction, model, self.context_tokens)) {
            compacted_failed = !try self.compact(now, "", .auto);
            if (agent.abort.isSet()) {
                self.say(.interrupted, "interrupted");
                return;
            }
        }
        // The first prompt waits for the tools of servers that still connect.
        agent.registry.settle(&agent.abort, tools_wait);
        try self.takePrompts();
        var stream: Stream = .{ .run = self, .model = now.name, .arena = .init(gpa) };
        defer stream.deinit();
        var diagnostics: provider.Diagnostics = .{};
        // What a hook puts in the prompt lives until the request ends.
        var prompt_arena = std.heap.ArenaAllocator.init(gpa);
        defer prompt_arena.deinit();
        const hooks = trace.begin("agent.before_request");
        const shown = try self.request(prompt_arena.allocator(), agent.metadata(model, now.name, selection.level));
        hooks.end();
        self.offered = shown.tools;
        defer self.offered = &.{};
        const reply_span = trace.begin("agent.reply");
        const reply = agent.providerOf(model).?.stream(
            .{
                .system = shown.system,
                .messages = self.history.items,
                .tools = shown.tools,
                .model = model,
                .level = selection.level,
            },
            stream.sink(),
            &agent.abort,
            &diagnostics,
        );
        reply_span.end();
        // A request that failed or was interrupted was billed too.
        if (stream.usage) |usage| {
            self.recordUsage(model, now.name, usage);
        }
        const finish = reply catch |err| {
            self.dropShown(&stream);
            if (agent.abort.isSet()) {
                self.say(.interrupted, "interrupted");
                return;
            }
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }
            const detail = diagnostics.message();
            self.say(.err, if (detail.len == 0) "provider error" else detail);
            if (err == error.ContextOverflow and !overflowed) {
                overflowed = true;
                if (try self.compact(now, "", .overflow)) continue;
                if (agent.abort.isSet()) self.say(.interrupted, "interrupted");
            }
            return;
        };

        // A partial answer is not part of the history: it may hold incomplete tool calls.
        if (agent.abort.isSet()) {
            self.dropShown(&stream);
            self.say(.interrupted, "interrupted");
            return;
        }
        if (stream.out_of_memory) {
            return error.OutOfMemory;
        }

        const calls = calls: {
            try self.history.ensureUnusedCapacity(gpa, 1);
            const text = try stream.text.toOwnedSlice(gpa);
            errdefer gpa.free(text);
            const thinking = try stream.thinking.toOwnedSlice(gpa);
            errdefer gpa.free(thinking);
            const calls = try stream.calls.toOwnedSlice(gpa);
            const answer: provider.Assistant = .{ .text = text, .thinking = thinking, .tool_calls = calls, .state = stream.state };
            stream.state = null;
            self.history.appendAssumeCapacity(.{ .assistant = answer });
            if (self.journal) |journal| self.keep(journal.assistant(now.name, answer, stream.shown.items));
            break :calls calls;
        };
        self.hidden = try hiddenCalls(stream.arena.allocator(), calls, stream.shown.items);
        defer self.hidden = &.{};

        if (finish == .filtered or finish == .other) {
            for (calls) |call| try self.recordPlain(call.id, "not run: the reply ended early");
            if (finish == .filtered) {
                self.say(.err, "the provider's content filter stopped the reply");
            } else if (diagnostics.message().len == 0) {
                self.say(.err, "the reply ended early");
            } else {
                const prefix = "the reply ended early: ";
                var buffer: [prefix.len + diagnostics.buffer.len]u8 = undefined;
                self.say(.err, std.mem.print(&buffer, prefix ++ "{s}", .{diagnostics.message()}) catch unreachable);
            }
            return;
        }

        if (calls.len == 0) {
            if (finish == .length) {
                self.say(.err, "the reply reached the token limit");
            }
            // An event that came during the last reply gets an answer of its own.
            if (try self.takeWakes() > 0) continue;
            return;
        }

        if (finish == .length) {
            for (calls) |call| try self.recordPlain(call.id, "the output was truncated; re-issue the call");
            continue;
        }

        var index: usize = 0;
        while (index < calls.len) {
            // The flag can be set between two calls, so it is checked before each one.
            if (agent.abort.isSet()) {
                try self.skipRemaining(calls[index..]);
                self.say(.interrupted, "interrupted");
                return;
            }
            const count = together(calls[index..]);
            if (count > 1) {
                try self.callAll(calls[index..][0..count]);
            } else {
                try self.callOne(calls[index]);
            }
            index += count;
            // A tool reports an interrupt in its own result, and work it finished still happened.
            if (agent.abort.isSet()) {
                try self.skipRemaining(calls[index..]);
                self.say(.interrupted, "interrupted");
                return;
            }
        }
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

fn hides(self: *const Run, call_id: []const u8) bool {
    if (self.quiet) return true;
    for (self.hidden) |id| if (std.mem.eql(u8, id, call_id)) return true;
    return false;
}

/// How many calls at the start of `calls` run at the same time: the
/// subagents that follow each other, or else one call.
fn together(calls: []const ToolCall) usize {
    var count: usize = 0;
    while (count < calls.len and std.mem.eql(u8, calls[count].name, subagents.tool_name)) count += 1;
    return @max(count, 1);
}

fn context(self: *Run, raw_call_id: []const u8, scoped_call_id: []const u8, queue: ?*tools.Actions) tools.Context {
    const agent = self.agent;
    const now = self.chosen();
    const metadata = agent.metadata(now.entry, now.name, now.selection.level);
    const hidden = self.hides(raw_call_id);
    return .{ .io = agent.io, .environ = agent.environ, .abort = &agent.abort, .notify = agent.notifier(), .activity = if (self.parent == null) agent.activitySetter() else null, .sandbox = agent.sandbox, .actions = queue, .jobs = agent.jobs, .call_id = scoped_call_id, .hidden = hidden, .tools = .{ .registry = agent.registry, .ctx = self, .allows = allows }, .known = &self.known, .output = if (hidden) null else agent.outputSender(), .spill = agent.spill, .metadata = metadata };
}

pub fn allows(ctx: ?*const anyopaque, name: []const u8) bool {
    const self: *const Run = @ptrCast(@alignCast(ctx.?));
    return self.mayUse(name);
}

fn callOne(self: *Run, call: ToolCall) !void {
    const span = trace.begin("agent.tool");
    defer span.end();
    const agent = self.agent;
    // Only the conversation with the user gets the actions of a running call.
    const queue: ?*tools.Actions = if (self.parent == null) &agent.actions else null;
    if (queue) |found| {
        // An action that came after its call ended is not for this one.
        var stale: [4]u8 = undefined;
        _ = found.getUncancelable(agent.io, &stale, 0) catch 0;
    }
    self.sendStart(call) catch {};
    var arena_state = std.heap.ArenaAllocator.init(agent.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scoped_id = if (self.parent) |parent|
        try arena.print("{s}/{s}", .{ parent, call.id })
    else
        call.id;
    const result = if (!self.mayUse(call.name))
        tools.plainResult(arena, "not run: this agent cannot use the tool", true)
    else if (!self.offers(call.name))
        tools.plainResult(arena, "not run: the request did not offer the tool", true)
    else
        try self.noteChanges(
            arena,
            agent.registry.call(self.context(call.id, scoped_id, queue), arena, call.name, call.args_json),
        );
    try self.recordResult(call.id, result);
}

/// Runs `calls` concurrently and records their results in order.
fn callAll(self: *Run, calls: []const ToolCall) !void {
    const agent = self.agent;
    const gpa = agent.gpa;
    const Slot = struct {
        run: *Run,
        call: ToolCall,
        arena: std.heap.ArenaAllocator,
        result: tools.Result = undefined,

        const Self = @This();

        fn work(slot: *Self) void {
            const run = slot.run;
            const arena = slot.arena.allocator();
            const scoped_id = if (run.parent) |parent|
                arena.print("{s}/{s}", .{ parent, slot.call.id }) catch slot.call.id
            else
                slot.call.id;
            var ctx = run.context(slot.call.id, scoped_id, null);
            // Calls that run at the same time must not change what the run's model knows.
            ctx.known = null;
            slot.result = run.agent.registry.call(ctx, arena, slot.call.name, slot.call.args_json);
        }
    };
    const slots = try gpa.alloc(Slot, calls.len);
    defer gpa.free(slots);
    for (slots, calls) |*slot, call| slot.* = .{ .run = self, .call = call, .arena = .init(gpa) };
    defer for (slots) |*slot| slot.arena.deinit();
    var group: std.Io.Group = .init;
    for (slots) |*slot| {
        self.sendStart(slot.call) catch {};
        group.concurrent(agent.io, Slot.work, .{slot}) catch slot.work();
    }
    group.await(agent.io) catch {};
    for (slots) |*slot| try self.recordResult(slot.call.id, try self.noteChanges(slot.arena.allocator(), slot.result));
}

/// `result` with a note at the end of its text, for the model, when files
/// that the model read changed since it read them.
fn noteChanges(self: *Run, arena: std.mem.Allocator, result: tools.Result) !tools.Result {
    const note = try self.known.check(self.agent.io, arena) orelse return result;
    var noted = result;
    const gap = if (result.text.len == 0) "" else if (std.mem.endsWith(u8, result.text, "\n")) "\n" else "\n\n";
    noted.text = try std.mem.concat(arena, u8, &.{ result.text, gap, note });
    return noted;
}

/// The id that a UI knows a call by. The calls of a subagent are under
/// its own call, so that two runs cannot give one id.
pub fn uiId(self: *const Run, call_id: []const u8) ![]u8 {
    const gpa = self.agent.gpa;
    const parent = self.parent orelse return gpa.dupe(u8, call_id);
    return gpa.print("{s}/{s}", .{ parent, call_id });
}

/// Notifies the UI that a tool call has started along with its actions.
fn sendStart(self: *Run, call: ToolCall) !void {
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
    agent.send(.{ .tool_start = .{ .call_id = id, .started_ms = @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_ms)), .actions = offered } });
}

/// Adds the usage of one request to the session and tells the UI.
fn recordUsage(self: *Run, model: *const models.Entry, name: []const u8, usage: provider.Usage) void {
    self.context_tokens = usage.total();
    self.reportUsage(model, name, usage, self.context_tokens);
}

/// Adds the usage of one request to the session. The UI shows the
/// context of the conversation with the user, so a subagent leaves it as
/// it is.
fn reportUsage(self: *Run, model: *const models.Entry, name: []const u8, usage: provider.Usage, context_tokens: u64) void {
    const agent = self.agent;
    if (self.parent == null) return agent.reportUsage(self.journal, name, usage, context_tokens, model.context_window);
    const main = &agent.conversation;
    agent.reportUsage(null, name, usage, main.context_tokens, main.chosen().entry.context_window);
    if (self.journal) |journal| self.keep(journal.usage(name, usage));
}

/// Replaces older history with a summary. Returns whether compaction
/// succeeded. `extra` holds optional user instructions for the summary.
pub fn compact(
    self: *Run,
    now: Agent.Chosen,
    extra: []const u8,
    reason: enum { manual, auto, overflow },
) !bool {
    const agent = self.agent;
    const gpa = agent.gpa;
    const limits = compaction.limits(agent.compaction, now.entry);
    const at = compaction.cut(self.history.items, limits.keep_recent) orelse {
        self.say(
            if (reason == .manual) .info else .err,
            "nothing to compact: the conversation is not longer than what compaction keeps",
        );
        return false;
    };
    const writer = agent.summaryWriter(now) orelse {
        var buffer: [256]u8 = undefined;
        self.say(.err, std.mem.print(&buffer, "cannot compact: the model {s} is not available", .{agent.compaction.model.?}) catch "cannot compact: its model is not available");
        return false;
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const messages = try arena.alloc(Message, at + 1);
    @memcpy(messages[0..at], self.history.items[0..at]);
    messages[at] = .{ .user = try compaction.request(arena, agent.compaction, extra) };
    const shown = try self.request(
        arena,
        agent.metadata(writer.entry, writer.name, writer.level),
    );

    const shows = self.parent == null;
    if (shows) {
        agent.events.putOneUncancelable(agent.io, .{ .compacting = true }) catch unreachable;
    }
    defer if (shows) {
        agent.events.putOneUncancelable(agent.io, .{ .compacting = false }) catch unreachable;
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
        },
        summary.sink(),
        &agent.abort,
        &diagnostics,
    );

    const before = if (self.context_tokens > 0) self.context_tokens else compaction.estimateAll(self.history.items);
    const text = std.mem.trim(u8, summary.text.items, &std.ascii.whitespace);
    const ok = if (reply) |_| !summary.out_of_memory and text.len > 0 and !agent.abort.isSet() else |_| false;
    const after = if (ok)
        before -| compaction.estimateAll(self.history.items[0..at]) + compaction.estimate(.{ .summary = text }) + compaction.summary_intro.len / 4
    else
        before;
    if (summary.usage) |usage| {
        if (ok) self.context_tokens = after;
        self.reportUsage(writer.entry, writer.name, usage, self.context_tokens);
    }
    if (!ok) {
        if (agent.abort.isSet()) return false;
        if (reply) |_| {} else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        if (summary.out_of_memory) return error.OutOfMemory;
        const detail = diagnostics.message();
        const why = if (reply) |_|
            (if (summary.calls > 0) "the model called a tool instead of writing a summary" else "the model wrote no summary")
        else |_| if (detail.len == 0) "provider error" else detail;
        var buffer: [64 + diagnostics.buffer.len]u8 = undefined;
        self.say(.err, std.mem.print(&buffer, "compaction failed: {s}", .{why}) catch "compaction failed");
        return false;
    }

    try self.history.ensureUnusedCapacity(gpa, 1);
    const owned = try gpa.dupe(u8, text);
    for (self.history.items[0..at]) |message| message.deinit(gpa);
    self.history.replaceRangeAssumeCapacity(0, at, &.{.{ .summary = owned }});
    if (self.journal) |journal| {
        self.keep(journal.compaction(owned, self.history.items.len - 1, before, after, writer.name));
    }
    self.context_tokens = after;
    var buffer: [64]u8 = undefined;
    self.say(.info, compaction.describe(&buffer, before, after));
    return true;
}

fn skipRemaining(self: *Run, calls: []const ToolCall) !void {
    const skip = "not run: aborted by user";
    for (calls) |call| try self.recordPlain(call.id, skip);
}

/// Records a failed result that the agent wrote itself.
fn recordPlain(self: *Run, call_id: []const u8, text: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(self.agent.gpa);
    defer arena_state.deinit();
    try self.recordResult(call_id, tools.plainResult(arena_state.allocator(), text, true));
}

fn recordResult(self: *Run, call_id: []const u8, result: tools.Result) !void {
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
fn dropShown(self: *Run, stream: *const Stream) void {
    if (self.quiet) return;
    const gpa = self.agent.gpa;
    for (stream.calls.items, 0..) |call, index| {
        if (showsNothing(stream.shown.items, index)) continue;
        const id = self.uiId(call.id) catch continue;
        const text = gpa.dupe(u8, "not run") catch {
            gpa.free(id);
            continue;
        };
        self.agent.send(.{ .tool_result = .{ .call_id = id, .is_error = true, .summary = .{ .text = text }, .expanded = .{} } });
    }
}

/// Records the tool result and notifies the UI. `text` is sent to the model.
fn showResult(self: *Run, call_id: []const u8, text: []const u8, result: tools.Result) !void {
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
    self.agent.send(message);
}

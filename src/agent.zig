const std = @import("std");

const provider = @import("provider.zig");
const tools = @import("tools.zig");
const Abort = @import("abort.zig").Abort;
const mailbox = @import("mailbox.zig");

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    args_json: []const u8,

    pub fn deinit(self: ToolCall, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.args_json);
    }
};

pub const Assistant = struct {
    text: []const u8,
    tool_calls: []const ToolCall,
};

pub const ToolResult = struct {
    call_id: []const u8,
    text: []const u8,
};

pub const Message = union(enum) {
    user: []const u8,
    assistant: Assistant,
    tool_result: ToolResult,

    fn deinit(self: Message, gpa: std.mem.Allocator) void {
        switch (self) {
            .user => |text| gpa.free(text),
            .assistant => |assistant| {
                gpa.free(assistant.text);
                for (assistant.tool_calls) |call| call.deinit(gpa);
                gpa.free(assistant.tool_calls);
            },
            .tool_result => |result| {
                gpa.free(result.call_id);
                gpa.free(result.text);
            },
        }
    }
};

pub const NoticeLevel = enum { err, interrupted };

pub const Event = union(enum) {
    text_delta: []const u8,
    thinking_delta: []const u8,
    tool_call: ToolCall,
    tool_result: struct { call_id: []const u8, text: []const u8, details_json: []const u8, is_error: bool },
    notice: struct { level: NoticeLevel, text: []const u8 },
    /// A prompt started running. Sent when the agent picks work up, not when
    /// the prompt was submitted, so queued prompts do not flicker the UI.
    run_start,
    /// Nothing is queued any more.
    run_end,

    pub fn deinit(self: Event, gpa: std.mem.Allocator) void {
        switch (self) {
            .text_delta => |text| gpa.free(text),
            .thinking_delta => |text| gpa.free(text),
            .tool_call => |call| call.deinit(gpa),
            .tool_result => |result| {
                gpa.free(result.call_id);
                gpa.free(result.text);
                gpa.free(result.details_json);
            },
            .notice => |notice| gpa.free(notice.text),
            .run_start, .run_end => {},
        }
    }
};

/// Messages the agent sends to the UI. A run streams one event per delta, so the
/// queue holds a burst while the UI catches up. A producer waits when it is
/// full, and gives up when the mailbox closes. The receiver owns every string in
/// an event and frees it.
pub const Mailbox = mailbox.Mailbox(Event, 1024);
/// The send side of the mailbox. The agent only sends; the UI drains it.
pub const Sink = *Mailbox;

/// Safety cap for one user prompt.
pub const max_requests = 50;

/// Work queued for the agent thread. Several prompts can wait, and the type
/// widens to a command union when steering arrives.
pub const Prompts = mailbox.Mailbox([]const u8, 8);

pub const Agent = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    provider: provider.Provider,
    /// Where the agent sends its events. The UI owns the mailbox and drains it.
    sink: Sink,
    system_prompt: []const u8,
    history: std.ArrayList(Message) = .empty,
    abort: Abort = .{},
    prompts: Prompts,
    /// Guards `work` and `stopping`, which the mailbox wake callback sets.
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    work: bool = false,
    stopping: bool = false,
    thread: ?std.Thread = null,

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        streamer: provider.Provider,
        sink: Sink,
        system_prompt: []const u8,
    ) Agent {
        return .{
            .gpa = gpa,
            .io = io,
            .provider = streamer,
            .sink = sink,
            .system_prompt = system_prompt,
            .prompts = .{ .io = io },
        };
    }

    /// Starts the thread that runs queued prompts.
    pub fn start(self: *Agent) !void {
        self.prompts.wake = .{ .ctx = self, .notify = wake };
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    /// Queues a prompt. Returns false when the queue is full; the caller keeps
    /// ownership of the string in that case.
    pub fn submit(self: *Agent, prompt: []const u8) bool {
        return self.prompts.send(prompt, .instant);
    }

    /// Asks the running prompt to stop.
    pub fn interrupt(self: *Agent) void {
        self.abort.set(self.io);
    }

    /// Stops the thread and frees a prompt that never ran.
    pub fn stop(self: *Agent) void {
        self.abort.set(self.io);
        self.prompts.close();
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stopping = true;
            self.condition.signal(self.io);
        }
        if (self.thread) |thread| thread.join();
        self.thread = null;

        var pending = self.prompts.drain();
        defer pending.deinit();
        while (pending.next()) |prompt| self.gpa.free(prompt);
    }

    pub fn deinit(self: *Agent) void {
        self.stop();
        for (self.history.items) |message| message.deinit(self.gpa);
        self.history.deinit(self.gpa);
    }

    /// Wakes the thread when a prompt arrives. A dropped wake is harmless: the
    /// thread checks the queue before it waits.
    fn wake(ctx: *const anyopaque) void {
        const self: *Agent = @ptrCast(@alignCast(@constCast(ctx)));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.work = true;
        self.condition.signal(self.io);
    }

    fn threadMain(self: *Agent) void {
        var running = false;
        while (true) {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (!self.work and !self.stopping and self.prompts.count() == 0) {
                    self.condition.waitUncancelable(self.io, &self.mutex);
                }
                if (self.stopping) return;
                self.work = false;
            }

            // Collect the batch first: draining holds the mailbox lock, and a
            // prompt must not run under it.
            var batch: std.ArrayList([]const u8) = .empty;
            defer batch.deinit(self.gpa);
            {
                var pending = self.prompts.drain();
                defer pending.deinit();
                while (pending.next()) |prompt| {
                    batch.append(self.gpa, prompt) catch self.gpa.free(prompt);
                }
            }

            for (batch.items, 0..) |prompt, index| {
                if (!running) {
                    emit(self.gpa, self.sink, .run_start);
                    running = true;
                }
                self.runOnce(prompt, self.sink);
                self.gpa.free(prompt);
                // Idle only when this was the last prompt and nothing arrived
                // meanwhile, so the UI does not flicker between queued prompts.
                if (index + 1 == batch.items.len and self.prompts.count() == 0) {
                    emit(self.gpa, self.sink, .run_end);
                    running = false;
                }
            }
        }
    }

    /// Runs one prompt: every failure becomes a notice event.
    fn runOnce(self: *Agent, prompt: []const u8, sink: Sink) void {
        self.abort.reset();
        self.runInner(prompt, sink) catch |err| sendNotice(self.gpa, sink, .err, @errorName(err));
    }

    /// Runs one prompt and reports the start and end of the run.
    pub fn run(self: *Agent, prompt: []const u8, sink: Sink) void {
        emit(self.gpa, sink, .run_start);
        self.runOnce(prompt, sink);
        emit(self.gpa, sink, .run_end);
    }

    fn runInner(self: *Agent, prompt: []const u8, sink: Sink) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        try self.append(.{ .user = prompt });

        var requests: usize = 0;
        while (true) {
            if (requests == max_requests) {
                sendNotice(self.gpa, sink, .err, "request limit reached, the run ended");
                return;
            }
            requests += 1;

            var stream: Stream = .{ .gpa = self.gpa, .sink = sink };
            defer stream.deinit();
            var stream_sink = stream.make();

            const finish = self.provider.stream(
                self.provider.ctx,
                .{ .system = self.system_prompt, .messages = self.history.items, .tools = &tools.definitions },
                &stream_sink,
                &self.abort,
            ) catch |err| {
                if (self.abort.isSet()) {
                    sendNotice(self.gpa, sink, .interrupted, "interrupted");
                    return;
                }
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const detail = self.provider.last_error(self.provider.ctx);
                sendNotice(self.gpa, sink, .err, if (detail.len == 0) "provider error" else detail);
                return;
            };

            // A partial answer is not part of the history: it may hold incomplete tool calls.
            if (self.abort.isSet()) {
                sendNotice(self.gpa, sink, .interrupted, "interrupted");
                return;
            }

            const tool_calls = try stream.takeCalls();
            const answer = try stream.takeText();
            try self.history.append(self.gpa, .{ .assistant = .{ .text = answer, .tool_calls = tool_calls } });
            const calls = self.history.items[self.history.items.len - 1].assistant.tool_calls;

            if (calls.len == 0) return;

            if (finish == .length) {
                for (calls) |call| {
                    const truncated = "the output was truncated; re-issue the call";
                    try self.recordResult(call.id, truncated, "", true, sink);
                }
                continue;
            }

            for (calls, 0..) |call, index| {
                // The flag can be set between two calls, so it is checked before each one.
                if (self.abort.isSet()) {
                    try self.skipRemaining(calls[index..], sink);
                    sendNotice(self.gpa, sink, .interrupted, "interrupted");
                    return;
                }
                const result = tools.execute(.{ .io = self.io, .abort = &self.abort }, arena, call.name, call.args_json);
                const interrupted = self.abort.isSet();
                const text = if (interrupted) "aborted by user" else result.text;
                const details = if (interrupted) "" else result.details_json;
                try self.recordResult(call.id, text, details, result.is_error or interrupted, sink);
                if (interrupted) {
                    try self.skipRemaining(calls[index + 1 ..], sink);
                    sendNotice(self.gpa, sink, .interrupted, "interrupted");
                    return;
                }
            }
        }
    }

    fn append(self: *Agent, message: Message) !void {
        try self.history.append(self.gpa, switch (message) {
            .user => |text| .{ .user = try self.gpa.dupe(u8, text) },
            .assistant => unreachable,
            .tool_result => |result| .{ .tool_result = .{
                .call_id = try self.gpa.dupe(u8, result.call_id),
                .text = try self.gpa.dupe(u8, result.text),
            } },
        });
    }

    fn skipRemaining(self: *Agent, calls: []const ToolCall, sink: Sink) !void {
        const skip = "not run: aborted by user";
        for (calls) |call| try self.recordResult(call.id, skip, "", true, sink);
    }

    fn appendToolResult(self: *Agent, call_id: []const u8, text: []const u8) !void {
        try self.append(.{ .tool_result = .{ .call_id = call_id, .text = text } });
    }

    fn recordResult(
        self: *Agent,
        call_id: []const u8,
        text: []const u8,
        details_json: []const u8,
        is_error: bool,
        sink: Sink,
    ) !void {
        try self.appendToolResult(call_id, text);
        emit(self.gpa, sink, .{ .tool_result = .{
            .call_id = try self.gpa.dupe(u8, call_id),
            .text = try self.gpa.dupe(u8, text),
            .details_json = try self.gpa.dupe(u8, details_json),
            .is_error = is_error,
        } });
    }
};

fn sendNotice(gpa: std.mem.Allocator, sink: Sink, level: NoticeLevel, text: []const u8) void {
    const copy = gpa.dupe(u8, text) catch return;
    emit(gpa, sink, .{ .notice = .{ .level = level, .text = copy } });
}

/// Hands an event to the UI and frees it when the mailbox refuses it.
fn emit(gpa: std.mem.Allocator, sink: Sink, event: Event) void {
    if (!sink.send(event, .forever)) event.deinit(gpa);
}

/// Collects the streamed answer and forwards every delta to the sink.
const Stream = struct {
    gpa: std.mem.Allocator,
    sink: Sink,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(ToolCall) = .empty,

    fn deinit(self: *Stream) void {
        self.text.deinit(self.gpa);
        for (self.calls.items) |call| {
            self.gpa.free(call.id);
            self.gpa.free(call.name);
            self.gpa.free(call.args_json);
        }
        self.calls.deinit(self.gpa);
    }

    fn make(self: *Stream) provider.StreamSink {
        return .{ .ctx = self, .text_delta = onText, .thinking_delta = onThinking, .tool_call = onCall };
    }

    fn onText(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(self.gpa, delta) catch return;
        const copy = self.gpa.dupe(u8, delta) catch return;
        emit(self.gpa, self.sink, .{ .text_delta = copy });
    }

    fn onThinking(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const copy = self.gpa.dupe(u8, delta) catch return;
        emit(self.gpa, self.sink, .{ .thinking_delta = copy });
    }

    fn onCall(ctx: *anyopaque, call: ToolCall) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const owned: ToolCall = .{
            .id = self.gpa.dupe(u8, call.id) catch return,
            .name = self.gpa.dupe(u8, call.name) catch return,
            .args_json = self.gpa.dupe(u8, call.args_json) catch return,
        };
        self.calls.append(self.gpa, owned) catch return;
        emit(self.gpa, self.sink, .{ .tool_call = .{
            .id = self.gpa.dupe(u8, call.id) catch return,
            .name = self.gpa.dupe(u8, call.name) catch return,
            .args_json = self.gpa.dupe(u8, call.args_json) catch return,
        } });
    }

    /// Hands the streamed text to the history.
    fn takeText(self: *Stream) ![]const u8 {
        return try self.text.toOwnedSlice(self.gpa);
    }

    /// Hands the streamed calls to the history.
    fn takeCalls(self: *Stream) ![]const ToolCall {
        return self.calls.toOwnedSlice(self.gpa);
    }
};

const testing = std.testing;

test "the agent loop forwards a text-only run" {
    var provider_state = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"pong"}, .finish = .stop },
    });
    defer provider_state.deinit();

    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, provider_state.asProvider(), &outbox, "system");
    defer agent.deinit();

    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("ping", collector.sink());
    _ = try testing.expect(collector.count(.text_delta) == 1);
    _ = try testing.expect(collector.count(.run_end) == 1);
    _ = try testing.expect(collector.notices() == 0);
    try testing.expectEqual(@as(usize, 2), agent.history.items.len);
    try testing.expectEqualStrings("pong", agent.history.items[1].assistant.text);
}

const Scripted = struct {
    gpa: std.mem.Allocator,
    runs: []const Run,
    position: usize = 0,
    cycle: bool = false,

    const Run = struct {
        text: []const []const u8 = &.{},
        thinking: []const []const u8 = &.{},
        calls: []const Call = &.{},
        finish: provider.Finish = .stop,
        fail: ?provider.StreamError = null,
        interrupt_midway: bool = false,
        set_abort: bool = false,
    };

    const Call = struct {
        id: []const u8,
        name: []const u8,
        args_json: []const u8,
    };

    fn init(gpa: std.mem.Allocator, runs: []const Run) Scripted {
        return .{ .gpa = gpa, .runs = runs };
    }

    fn deinit(self: *Scripted) void {
        _ = self;
    }

    fn asProvider(self: *Scripted) provider.Provider {
        return .{ .ctx = self, .stream = stream };
    }

    /// Set by the scripted stream when it wants the loop to observe an interrupt.
    var abort_target: ?*std.atomic.Value(bool) = null;

    fn stream(ctx: *anyopaque, request: provider.Request, out: *provider.StreamSink, abort: *const Abort) provider.StreamError!provider.Finish {
        _ = request;
        const self: *Scripted = @ptrCast(@alignCast(ctx));
        const run = if (self.cycle) self.runs[self.position % self.runs.len] else self.runs[self.position];
        self.position += 1;
        for (run.text) |delta| {
            if (run.interrupt_midway) {
                out.text_delta(out.ctx, delta);
                @constCast(abort).set(testing.io);
                return error.Aborted;
            }
            out.text_delta(out.ctx, delta);
        }
        for (run.thinking) |delta| out.thinking_delta(out.ctx, delta);
        for (run.calls) |call| out.tool_call(out.ctx, .{ .id = call.id, .name = call.name, .args_json = call.args_json });
        if (run.set_abort) @constCast(abort).set(testing.io);
        if (run.fail) |failure| return failure;
        return run.finish;
    }
};

/// Records the events of a run, so a test can count them by kind.
const Collector = struct {
    gpa: std.mem.Allocator,
    mailbox: Mailbox,
    kinds: std.ArrayList(Kind) = .empty,

    const Kind = enum { text_delta, thinking_delta, tool_call, tool_result, err_notice, interrupted_notice, run_start, run_end };

    fn init(gpa: std.mem.Allocator) Collector {
        return .{ .gpa = gpa, .mailbox = .{ .io = testing.io } };
    }

    fn deinit(self: *Collector) void {
        var it = self.mailbox.drain();
        defer it.deinit();
        while (it.next()) |event| event.deinit(self.gpa);
        self.kinds.deinit(self.gpa);
    }

    fn sink(self: *Collector) Sink {
        return &self.mailbox;
    }

    /// Drains the mailbox, keeping the kind of each event and freeing the event.
    fn record(self: *Collector) void {
        var it = self.mailbox.drain();
        defer it.deinit();
        while (it.next()) |event| {
            const kind: Kind = switch (event) {
                .text_delta => .text_delta,
                .thinking_delta => .thinking_delta,
                .tool_call => .tool_call,
                .tool_result => .tool_result,
                .notice => |notice| if (notice.level == .err) .err_notice else .interrupted_notice,
                .run_start => .run_start,
                .run_end => .run_end,
            };
            self.kinds.append(self.gpa, kind) catch {};
            event.deinit(self.gpa);
        }
    }

    fn count(self: *Collector, kind: Kind) usize {
        self.record();
        var total: usize = 0;
        for (self.kinds.items) |recorded| {
            if (recorded == kind) total += 1;
        }
        return total;
    }

    fn notices(self: *Collector) usize {
        return self.count(.err_notice) + self.count(.interrupted_notice);
    }
};

fn scratchFile(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var tmp = testing.tmpDir(.{});
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    return std.fs.path.join(arena, &.{ buffer[0..length], name });
}

fn toolCall(id: []const u8, name: []const u8, args_json: []const u8) Scripted.Call {
    return .{ .id = id, .name = name, .args_json = args_json };
}

test "a tool call runs and the loop continues to a final answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try scratchFile(arena, "agent.txt");
    const args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"content\":\"hi\"}}", .{path});

    var scripted = Scripted.init(testing.allocator, &.{
        .{ .calls = &.{toolCall("call-1", "write", args)}, .finish = .tool_calls },
        .{ .text = &.{"done"}, .finish = .stop },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("go", collector.sink());

    _ = try testing.expectEqual(@as(usize, 4), agent.history.items.len);
    try testing.expectEqualStrings("done", agent.history.items[3].assistant.text);
    try testing.expectEqualStrings("call-1", agent.history.items[2].tool_result.call_id);
    try testing.expect(std.mem.startsWith(u8, agent.history.items[2].tool_result.text, "wrote 2 bytes to "));
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.tool_call));
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.tool_result));
    _ = try testing.expectEqual(@as(usize, 0), collector.notices());
}

test "two tool calls in one message run in order" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{
            .calls = &.{
                toolCall("call-a", "bash", "{\"command\":\"echo a\",\"timeout\":10,\"cwd\":\".\"}"),
                toolCall("call-b", "bash", "{\"command\":\"echo b\",\"timeout\":10,\"cwd\":\".\"}"),
            },
            .finish = .tool_calls,
        },
        .{ .text = &.{"done"}, .finish = .stop },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("go", collector.sink());

    _ = try testing.expectEqual(@as(usize, 2), collector.count(.tool_result));
    try testing.expectEqualStrings("call-a", agent.history.items[2].tool_result.call_id);
    try testing.expectEqualStrings("call-b", agent.history.items[3].tool_result.call_id);
    try testing.expect(std.mem.startsWith(u8, agent.history.items[2].tool_result.text, "a\n[exit code 0"));
}

test "a truncated stream answers every call with an error and keeps going" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{
            .calls = &.{toolCall("call-1", "bash", "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\".\"}")},
            .finish = .length,
        },
        .{ .text = &.{"done"}, .finish = .stop },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("go", collector.sink());

    _ = try testing.expectEqual(@as(usize, 4), agent.history.items.len);
    const result = agent.history.items[2].tool_result;
    try testing.expect(std.mem.indexOf(u8, result.text, "truncated") != null);
    try testing.expectEqualStrings("done", agent.history.items[3].assistant.text);
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.tool_result));
}

test "a provider error ends the run with a notice" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .fail = error.Http, .finish = .stop },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("go", collector.sink());

    _ = try testing.expectEqual(@as(usize, 1), collector.count(.err_notice));
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.run_end));
    _ = try testing.expectEqual(@as(usize, 1), agent.history.items.len);
}

test "the loop stops at the request cap" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .calls = &.{toolCall("call-1", "bash", "{\"command\":\"true\",\"timeout\":10,\"cwd\":\".\"}")}, .finish = .tool_calls },
    });
    scripted.cycle = true;
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("go", collector.sink());

    _ = try testing.expectEqual(max_requests, scripted.position);
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.err_notice));
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.run_end));
}

test "an interrupt while streaming drops the partial answer from the history" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"par"}, .finish = .stop, .interrupt_midway = true },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("go", collector.sink());

    _ = try testing.expectEqual(@as(usize, 1), agent.history.items.len);
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.text_delta));
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.interrupted_notice));
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.run_end));
}

test "an interrupt during a tool keeps the history valid" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{
            .calls = &.{
                toolCall("call-1", "bash", "{\"command\":\"sleep 30\",\"timeout\":60,\"cwd\":\".\"}"),
                toolCall("call-2", "bash", "{\"command\":\"echo two\",\"timeout\":10,\"cwd\":\".\"}"),
            },
            .finish = .tool_calls,
        },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn set(flag: *Abort) void {
            std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
            flag.set(testing.io);
        }
    }.set, .{&agent.abort});
    defer thread.join();

    agent.run("go", collector.sink());

    _ = try testing.expectEqual(@as(usize, 4), agent.history.items.len);
    try testing.expectEqualStrings("call-1", agent.history.items[2].tool_result.call_id);
    try testing.expectEqualStrings("aborted by user", agent.history.items[2].tool_result.text);
    try testing.expectEqualStrings("call-2", agent.history.items[3].tool_result.call_id);
    try testing.expectEqualStrings("not run: aborted by user", agent.history.items[3].tool_result.text);
    _ = try testing.expectEqual(@as(usize, 2), collector.count(.tool_result));
    _ = try testing.expectEqual(@as(usize, 1), collector.count(.interrupted_notice));
}

test "a second prompt after an interrupt works" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"par"}, .finish = .stop, .interrupt_midway = true },
        .{ .text = &.{"pong"}, .finish = .stop },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("first", collector.sink());
    // runOnce resets the abort flag, so the second prompt runs normally.
    agent.run("second", collector.sink());

    _ = try testing.expectEqual(@as(usize, 3), agent.history.items.len);
    try testing.expectEqualStrings("second", agent.history.items[1].user);
    try testing.expectEqualStrings("pong", agent.history.items[2].assistant.text);
}

test "abort ends a running bash call quickly" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .calls = &.{toolCall("call-1", "bash", "{\"command\":\"sleep 60\",\"timeout\":120,\"cwd\":\".\"}")}, .finish = .tool_calls },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    var stamp: std.atomic.Value(i64) = .init(0);
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(flag: *Abort, mark: *std.atomic.Value(i64)) void {
            std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
            mark.store(@intCast(std.Io.Clock.awake.now(testing.io).nanoseconds), .release);
            flag.set(testing.io);
        }
    }.run, .{ &agent.abort, &stamp });
    defer thread.join();

    agent.run("go", collector.sink());
    const after: i64 = @intCast(std.Io.Clock.awake.now(testing.io).nanoseconds);
    const latency_ms = @as(f64, @floatFromInt(after - stamp.load(.acquire))) / std.time.ns_per_ms;
    try testing.expect(latency_ms < 25);
}

/// Waits until the agent reports the end of a run.
fn waitForRunEnd(collector: *Collector) !void {
    const deadline = std.Io.Timestamp.now(testing.io, .awake).addDuration(.fromSeconds(5));
    while (collector.count(.run_end) == 0) {
        if (std.Io.Timestamp.now(testing.io, .awake).durationTo(deadline).nanoseconds <= 0) {
            return error.Timeout;
        }
        testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

test "one agent thread runs the queued prompts in order" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"one"}, .finish = .stop },
        .{ .text = &.{"two"}, .finish = .stop },
    });
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &collector.mailbox, "system");
    defer agent.deinit();

    try agent.start();
    try testing.expect(agent.submit(try testing.allocator.dupe(u8, "first")));
    try testing.expect(agent.submit(try testing.allocator.dupe(u8, "second")));

    try waitForRunEnd(&collector);

    // Both prompts ran on the one thread, in order, with one end for the batch.
    try testing.expectEqual(@as(usize, 4), agent.history.items.len);
    try testing.expectEqualStrings("first", agent.history.items[0].user);
    try testing.expectEqualStrings("second", agent.history.items[2].user);
    try testing.expectEqual(@as(usize, 1), collector.count(.run_end));
}

test "submit refuses a prompt when the queue is full" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"one"}, .finish = .stop },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();

    var accepted: usize = 0;
    while (true) {
        const prompt = try testing.allocator.dupe(u8, "queued");
        if (!agent.submit(prompt)) {
            testing.allocator.free(prompt);
            break;
        }
        accepted += 1;
    }
    try testing.expectEqual(agent.prompts.capacity(), accepted);
}

test "stopping the agent frees a prompt that never ran" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"one"}, .finish = .stop },
    });
    var outbox: Mailbox = .{ .io = testing.io };
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &outbox, "system");
    defer agent.deinit();

    try testing.expect(agent.submit(try testing.allocator.dupe(u8, "never")));
    // The test allocator fails the test if stop() leaks the queued prompt.
    agent.stop();
}

test "a run reports its start before its events and its end when idle" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"one"}, .finish = .stop },
    });
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &collector.mailbox, "system");
    defer agent.deinit();

    agent.run("go", collector.sink());
    try testing.expectEqual(@as(usize, 1), collector.count(.run_start));
    try testing.expectEqual(@as(usize, 1), collector.count(.run_end));
}

test "queued prompts report one start and one end for the batch" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"one"}, .finish = .stop },
        .{ .text = &.{"two"}, .finish = .stop },
    });
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &collector.mailbox, "system");
    defer agent.deinit();

    try agent.start();
    try testing.expect(agent.submit(try testing.allocator.dupe(u8, "first")));
    try testing.expect(agent.submit(try testing.allocator.dupe(u8, "second")));
    try waitForRunEnd(&collector);

    try testing.expectEqual(@as(usize, 1), collector.count(.run_start));
    try testing.expectEqual(@as(usize, 1), collector.count(.run_end));
}

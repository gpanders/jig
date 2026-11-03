const std = @import("std");

const provider = @import("provider.zig");
const tools = @import("tools.zig");
const Abort = @import("abort.zig").Abort;
const mailbox = @import("mailbox.zig");

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    args_json: []const u8,

    pub fn dupe(self: ToolCall, gpa: std.mem.Allocator) error{OutOfMemory}!ToolCall {
        const id = try gpa.dupe(u8, self.id);
        errdefer gpa.free(id);
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        return .{ .id = id, .name = name, .args_json = try gpa.dupe(u8, self.args_json) };
    }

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

    fn runInner(self: *Agent, prompt: []const u8, sink: Sink) !void {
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
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const result = tools.execute(.{ .io = self.io, .abort = &self.abort }, arena_state.allocator(), call.name, call.args_json);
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
        // Tool output can hold any bytes; the request JSON and the terminal need UTF-8.
        const valid = std.unicode.utf8ValidateSlice(text);
        const fixed = if (valid) "" else try std.fmt.allocPrint(self.gpa, "{f}", .{std.unicode.fmtUtf8(text)});
        defer self.gpa.free(fixed);
        const clean = if (valid) text else fixed;

        try self.appendToolResult(call_id, clean);
        emit(self.gpa, sink, .{ .tool_result = .{
            .call_id = try self.gpa.dupe(u8, call_id),
            .text = try self.gpa.dupe(u8, clean),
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
        for (self.calls.items) |call| call.deinit(self.gpa);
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
        const owned = call.dupe(self.gpa) catch return;
        self.calls.append(self.gpa, owned) catch return owned.deinit(self.gpa);
        emit(self.gpa, self.sink, .{ .tool_call = call.dupe(self.gpa) catch return });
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
const helpers = @import("testing.zig");
const Scripted = helpers.Scripted;
const EventLog = helpers.EventLog;
const toolCall = helpers.toolCall;

/// A started agent with a scripted provider and an event log. Do not move it
/// after `init`.
const Harness = struct {
    log: EventLog,
    script: Scripted,
    agent: Agent,

    fn init(self: *Harness, steps: []const Scripted.Step) !void {
        self.log.init();
        self.script = .init(steps);
        self.agent = .init(testing.allocator, testing.io, self.script.asProvider(), self.log.sink(), "system");
        try self.agent.start();
    }

    fn deinit(self: *Harness) void {
        // A failed test must not leave the agent thread in a held step.
        self.script.release();
        self.agent.deinit();
        self.script.deinit();
        self.log.deinit();
    }

    /// Submits a prompt and waits until the agent is idle again.
    fn run(self: *Harness, prompt: []const u8) !void {
        self.log.collect();
        const ends = self.log.count(.run_end);
        try helpers.submit(&self.agent, prompt);
        try self.log.waitFor(.run_end, ends + 1);
    }

    fn request(self: *Harness, index: usize) Scripted.Request {
        return self.script.requests.items[index];
    }
};

/// Waits until a writer sends one line through the FIFO at `path`.
fn waitForLine(dir: std.Io.Dir, path: []const u8) !void {
    const Done = union(enum) { line: anyerror!void, late: std.Io.Cancelable!void };
    var buffer: [2]Done = undefined;
    var select: std.Io.Select(Done) = .init(testing.io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.line, readLine, .{ dir, path });
    try select.concurrent(.late, std.Io.sleep, .{ testing.io, .fromSeconds(10), .awake });
    switch (try select.await()) {
        .line => |result| try result,
        .late => return error.Timeout,
    }
}

fn readLine(dir: std.Io.Dir, path: []const u8) anyerror!void {
    const file = try dir.openFile(testing.io, path, .{});
    defer file.close(testing.io);
    var buffer: [64]u8 = undefined;
    var reader = file.reader(testing.io, &buffer);
    _ = try reader.interface.takeDelimiterInclusive('\n');
}

fn expectMessages(expected: []const Message, actual: []const Message) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .user => |text| try testing.expectEqualStrings(text, got.user),
            .assistant => |assistant| {
                try testing.expectEqualStrings(assistant.text, got.assistant.text);
                try testing.expectEqual(assistant.tool_calls.len, got.assistant.tool_calls.len);
                for (assistant.tool_calls, got.assistant.tool_calls) |want_call, got_call| {
                    try testing.expectEqualStrings(want_call.id, got_call.id);
                    try testing.expectEqualStrings(want_call.name, got_call.name);
                    try testing.expectEqualStrings(want_call.args_json, got_call.args_json);
                }
            },
            .tool_result => |result| {
                try testing.expectEqualStrings(result.call_id, got.tool_result.call_id);
                try testing.expectEqualStrings(result.text, got.tool_result.text);
            },
        }
    }
}

const Tag = EventLog.Tag;

test "a text reply streams between run_start and run_end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{ "po", "ng" } }});
    defer harness.deinit();

    try harness.run("ping");

    try testing.expectEqualSlices(Tag, &.{ .run_start, .text_delta, .text_delta, .run_end }, try harness.log.tags(arena));
    try testing.expectEqualStrings("pong", try harness.log.text(arena));
}

test "the first request holds the system prompt, the prompt and every tool" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"pong"} }});
    defer harness.deinit();

    try harness.run("ping");

    const request = harness.request(0);
    try testing.expectEqualStrings("system", request.system);
    try expectMessages(&.{.{ .user = "ping" }}, request.messages);
    try testing.expectEqual(tools.definitions.len, request.tools.len);
    for (tools.definitions, request.tools) |definition, name| try testing.expectEqualStrings(definition.name, name);
}

test "a tool call runs and its result goes back to the model" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.path("out.txt");
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "hi" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &.{toolCall("call-1", "write", args)}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .run_start, .tool_call, .tool_result, .text_delta, .run_end }, try harness.log.tags(arena));
    try testing.expectEqualStrings("hi", try dir.read("out.txt"));

    const wrote = try std.fmt.allocPrint(arena, "wrote 2 bytes to {s}", .{path});
    const result = harness.log.events.items[2].tool_result;
    try testing.expectEqualStrings("call-1", result.call_id);
    try testing.expectEqualStrings(wrote, result.text);
    try testing.expect(!result.is_error);

    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "write", args)} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = wrote } },
    }, harness.request(1).messages);
}

test "calls in one reply run in order and each gets its own result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.path("out.txt");
    const first = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "first" }, .{});
    const second = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "second!" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"writing"}, .calls = &.{ toolCall("call-a", "write", first), toolCall("call-b", "write", second) }, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualStrings("second!", try dir.read("out.txt"));
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "writing", .tool_calls = &.{ toolCall("call-a", "write", first), toolCall("call-b", "write", second) } } },
        .{ .tool_result = .{ .call_id = "call-a", .text = try std.fmt.allocPrint(arena, "wrote 5 bytes to {s}", .{path}) } },
        .{ .tool_result = .{ .call_id = "call-b", .text = try std.fmt.allocPrint(arena, "wrote 7 bytes to {s}", .{path}) } },
    }, harness.request(1).messages);
}

test "invalid UTF-8 in a tool result reaches the model and the UI as U+FFFD" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("latin1.txt", "caf\xe9\n");
    const args = try std.json.Stringify.valueAlloc(arena, .{ .files = &.{.{ .path = path }} }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &.{toolCall("call-1", "read", args)}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    const shown = harness.log.events.items[2].tool_result.text;
    const sent = harness.request(1).messages[2].tool_result.text;
    for ([_][]const u8{ shown, sent }) |text| {
        try testing.expect(std.unicode.utf8ValidateSlice(text));
        try testing.expect(std.mem.indexOf(u8, text, "1:0| caf\u{fffd}\n") != null);
    }
}

test "a failed tool call is a result for the model, not the end of the run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"sorry"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .run_start, .tool_call, .tool_result, .text_delta, .run_end }, try harness.log.tags(arena));
    const result = harness.log.events.items[2].tool_result;
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("unknown tool: nope", result.text);
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "nope", "{}")} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "unknown tool: nope" } },
    }, harness.request(1).messages);
}

test "a reply cut off by the length limit answers its calls without running them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = try dir.path("out.txt"), .content = "hi" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &.{toolCall("call-1", "write", args)}, .finish = .length },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectError(error.FileNotFound, dir.read("out.txt"));
    const result = harness.log.events.items[2].tool_result;
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "truncated") != null);
    const messages = harness.request(1).messages;
    try testing.expectEqual(@as(usize, 3), messages.len);
    try testing.expectEqualStrings("call-1", messages[2].tool_result.call_id);
}

test "a provider error ends the run with a notice that holds its detail" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .fail = error.Http, .detail = "503 overloaded" }});
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .run_start, .notice, .run_end }, try harness.log.tags(arena));
    const notice = harness.log.events.items[1].notice;
    try testing.expectEqual(NoticeLevel.err, notice.level);
    try testing.expectEqualStrings("503 overloaded", notice.text);
}

test "a run stops after max_requests requests" {
    var harness: Harness = undefined;
    const step: Scripted.Step = .{ .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls };
    const steps: [max_requests + 1]Scripted.Step = @splat(step);
    try harness.init(&steps);
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqual(@as(usize, max_requests), harness.script.requests.items.len);
    const events = harness.log.events.items;
    const notice = events[events.len - 2].notice;
    try testing.expectEqual(NoticeLevel.err, notice.level);
    try testing.expect(std.mem.indexOf(u8, notice.text, "request limit") != null);
}

test "an interrupt while streaming keeps the partial answer out of the history" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"par"}, .wait_for_abort = true },
        .{ .text = &.{"pong"} },
    });
    defer harness.deinit();

    try helpers.submit(&harness.agent, "first");
    try harness.log.waitFor(.text_delta, 1);
    harness.agent.interrupt();
    try harness.log.waitFor(.run_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .run_start, .text_delta, .notice, .run_end }, try harness.log.tags(arena));
    try testing.expectEqual(NoticeLevel.interrupted, harness.log.events.items[2].notice.level);

    try harness.run("second");
    try expectMessages(&.{ .{ .user = "first" }, .{ .user = "second" } }, harness.request(1).messages);
}

test "an interrupt that the provider does not report drops the reply and its calls" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = try dir.path("out.txt"), .content = "hi" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"par"}, .calls = &.{toolCall("call-1", "write", args)}, .hold = true, .finish = .tool_calls },
        .{ .text = &.{"pong"} },
    });
    defer harness.deinit();

    try helpers.submit(&harness.agent, "first");
    try harness.log.waitFor(.tool_call, 1);
    harness.agent.interrupt();
    harness.script.release();
    try harness.log.waitFor(.run_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .run_start, .text_delta, .tool_call, .notice, .run_end }, try harness.log.tags(arena));
    try testing.expectEqual(NoticeLevel.interrupted, harness.log.events.items[3].notice.level);
    try testing.expectError(error.FileNotFound, dir.read("out.txt"));

    try harness.run("second");
    try expectMessages(&.{ .{ .user = "first" }, .{ .user = "second" } }, harness.request(1).messages);
}

test "an interrupt during a tool call stops it and skips the calls after it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo started", .timeout = 10, .cwd = dir.root }).is_error);
    const slow = try std.json.Stringify.valueAlloc(arena, .{ .command = "echo > started; sleep 30", .timeout = 60, .cwd = dir.root }, .{});
    const fast = try std.json.Stringify.valueAlloc(arena, .{ .command = "echo two", .timeout = 10, .cwd = dir.root }, .{});
    const calls = [_]ToolCall{ toolCall("call-1", "bash", slow), toolCall("call-2", "bash", fast) };

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &calls, .finish = .tool_calls },
        .{ .text = &.{"after"} },
    });
    defer harness.deinit();

    const started = std.Io.Timestamp.now(testing.io, .awake);
    try helpers.submit(&harness.agent, "go");
    try waitForLine(dir.tmp.dir, "started");
    harness.agent.interrupt();
    try harness.log.waitFor(.run_end, 1);
    try testing.expect(started.untilNow(testing.io, .awake).nanoseconds < 10 * std.time.ns_per_s);

    try testing.expectEqualSlices(Tag, &.{ .run_start, .tool_call, .tool_call, .tool_result, .tool_result, .notice, .run_end }, try harness.log.tags(arena));
    try testing.expectEqual(NoticeLevel.interrupted, harness.log.events.items[5].notice.level);
    const first = harness.log.events.items[3].tool_result;
    try testing.expect(first.is_error);
    try testing.expectEqualStrings("aborted by user", first.text);
    const second = harness.log.events.items[4].tool_result;
    try testing.expect(second.is_error);
    try testing.expectEqualStrings("not run: aborted by user", second.text);

    try harness.run("next");
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "aborted by user" } },
        .{ .tool_result = .{ .call_id = "call-2", .text = "not run: aborted by user" } },
        .{ .user = "next" },
    }, harness.request(1).messages);
}

test "thinking is shown but not sent back to the model" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .thinking = &.{"hm"}, .text = &.{"answer"} },
        .{ .text = &.{"two"} },
    });
    defer harness.deinit();

    try harness.run("first");
    try testing.expectEqualSlices(Tag, &.{ .run_start, .thinking_delta, .text_delta, .run_end }, try harness.log.tags(arena));

    try harness.run("second");
    try expectMessages(&.{
        .{ .user = "first" },
        .{ .assistant = .{ .text = "answer", .tool_calls = &.{} } },
        .{ .user = "second" },
    }, harness.request(1).messages);
}

test "a prompt queued during a run runs next in the same busy period" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"one"}, .hold = true },
        .{ .text = &.{"two"} },
    });
    defer harness.deinit();

    try helpers.submit(&harness.agent, "first");
    try harness.log.waitFor(.text_delta, 1);
    try helpers.submit(&harness.agent, "second");
    harness.script.release();
    try harness.log.waitFor(.run_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .run_start, .text_delta, .text_delta, .run_end }, try harness.log.tags(arena));
    try expectMessages(&.{
        .{ .user = "first" },
        .{ .assistant = .{ .text = "one", .tool_calls = &.{} } },
        .{ .user = "second" },
    }, harness.request(1).messages);
}

test "a full queue refuses a prompt and stopping frees the queued ones" {
    var log: EventLog = undefined;
    log.init();
    defer log.deinit();
    var script: Scripted = .init(&.{});
    defer script.deinit();
    // Never started, so nothing takes prompts off the queue.
    var agent: Agent = .init(testing.allocator, testing.io, script.asProvider(), log.sink(), "system");
    defer agent.deinit();

    var queued: usize = 0;
    while (helpers.submit(&agent, "queued")) : (queued += 1) {} else |err| try testing.expectEqual(error.QueueFull, err);
    try testing.expect(queued > 0);
}

test "stopping the agent during a run ends the run" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .wait_for_abort = true }});
    defer harness.deinit();

    try helpers.submit(&harness.agent, "go");
    try harness.log.waitFor(.text_delta, 1);
    harness.agent.stop();
    try harness.log.waitFor(.run_end, 1);
    try testing.expectEqual(NoticeLevel.interrupted, harness.log.events.items[2].notice.level);
}

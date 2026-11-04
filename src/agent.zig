const std = @import("std");

const provider = @import("provider.zig");
const tools = @import("tools.zig");
const Abort = @import("abort.zig").Abort;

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

pub const Block = tools.content.Block;

pub const Event = union(enum) {
    text_delta: []const u8,
    thinking_delta: []const u8,
    /// A call the model made, as a UI shows it.
    tool_call: struct { id: []const u8, call: Block },
    /// A finished call, as a UI shows it while collapsed and once expanded.
    tool_result: struct { call_id: []const u8, is_error: bool, collapsed: Block, expanded: Block },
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
            .tool_call => |call| {
                gpa.free(call.id);
                call.call.deinit(gpa);
            },
            .tool_result => |result| {
                gpa.free(result.call_id);
                result.collapsed.deinit(gpa);
                result.expanded.deinit(gpa);
            },
            .notice => |notice| gpa.free(notice.text),
            .run_start, .run_end => {},
        }
    }
};

/// Where the agent sends its events. `send` may block while the receiver
/// catches up. It takes ownership of the event and returns true, or returns
/// false when the receiver is gone, and then the agent frees the event.
pub const Sink = struct {
    ctx: *anyopaque,
    sendFn: *const fn (ctx: *anyopaque, event: Event) bool,

    pub fn send(self: Sink, event: Event) bool {
        return self.sendFn(self.ctx, event);
    }
};

/// Safety cap for one user prompt.
pub const max_requests = 50;

/// How many prompts can wait while the agent is busy.
pub const max_queued = 8;

pub const Agent = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    provider: provider.Provider,
    sink: Sink,
    system_prompt: []const u8,
    history: std.ArrayList(Message) = .empty,
    abort: Abort = .{},
    prompts: std.Io.Queue([]const u8),
    prompt_buffer: [max_queued][]const u8,
    /// Guards `stopping` and the abort reset, so a stop cannot fall between
    /// the reset and the check.
    mutex: std.Io.Mutex = .init,
    stopping: bool = false,
    thread: ?std.Thread = null,

    /// Do not move the agent after `init`: the prompt queue points into it.
    pub fn init(
        self: *Agent,
        gpa: std.mem.Allocator,
        io: std.Io,
        environ: std.process.Environ,
        streamer: provider.Provider,
        sink: Sink,
        system_prompt: []const u8,
    ) void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .environ = environ,
            .provider = streamer,
            .sink = sink,
            .system_prompt = system_prompt,
            .prompts = undefined,
            .prompt_buffer = undefined,
        };
        self.prompts = .init(&self.prompt_buffer);
    }

    /// Starts the thread that runs queued prompts.
    pub fn start(self: *Agent) !void {
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    /// Queues a prompt. Returns false when the queue is full or the agent has
    /// stopped; the caller keeps ownership of the string in that case.
    pub fn submit(self: *Agent, prompt: []const u8) bool {
        const queued = self.prompts.putUncancelable(self.io, &.{prompt}, 0) catch return false;
        return queued == 1;
    }

    /// Asks the running prompt to stop.
    pub fn interrupt(self: *Agent) void {
        self.abort.set(self.io);
    }

    /// Stops the thread and frees the prompts that never ran.
    pub fn stop(self: *Agent) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stopping = true;
            self.abort.set(self.io);
        }
        self.prompts.close(self.io);
        if (self.thread) |thread| thread.join();
        self.thread = null;

        var prompt: [1][]const u8 = undefined;
        while (self.prompts.getUncancelable(self.io, &prompt, 0)) |got| {
            if (got == 0) break;
            self.gpa.free(prompt[0]);
        } else |_| {}
    }

    pub fn deinit(self: *Agent) void {
        self.stop();
        for (self.history.items) |message| message.deinit(self.gpa);
        self.history.deinit(self.gpa);
    }

    /// Clears the abort for the next prompt. Returns false once the agent stops.
    fn startPrompt(self: *Agent) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return false;
        self.abort.reset();
        return true;
    }

    fn threadMain(self: *Agent) void {
        var running = false;
        var prompt: [1][]const u8 = undefined;
        // Idle only when nothing is queued, so the UI does not flicker between queued prompts.
        while (self.prompts.getUncancelable(self.io, &prompt, @intFromBool(!running))) |got| {
            if (got == 0) {
                emit(self.gpa, self.sink, .run_end);
                running = false;
                continue;
            }
            // Each prompt starts with a clear abort, so an interrupt that lands as
            // one prompt ends does not reach the next.
            if (!self.startPrompt()) {
                self.gpa.free(prompt[0]);
                continue;
            }
            // The UI allows an interrupt after run_start, so the reset comes first.
            if (!running) {
                emit(self.gpa, self.sink, .run_start);
                running = true;
            }
            self.runInner(prompt[0], self.sink) catch |err| sendNotice(self.gpa, self.sink, .err, @errorName(err));
        } else |_| {}
        if (running) emit(self.gpa, self.sink, .run_end);
    }

    /// Runs one prompt and takes ownership of it.
    fn runInner(self: *Agent, prompt: []const u8, sink: Sink) !void {
        self.history.append(self.gpa, .{ .user = prompt }) catch |err| {
            self.gpa.free(prompt);
            return err;
        };

        var requests: usize = 0;
        while (true) {
            if (requests == max_requests) {
                sendNotice(self.gpa, sink, .err, "request limit reached, the run ended");
                return;
            }
            requests += 1;

            var stream: Stream = .{ .gpa = self.gpa, .sink = sink };
            defer stream.deinit();
            const finish = self.provider.stream(
                .{ .system = self.system_prompt, .messages = self.history.items, .tools = &tools.definitions },
                stream.make(),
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
            if (stream.out_of_memory) return error.OutOfMemory;

            const calls = calls: {
                try self.history.ensureUnusedCapacity(self.gpa, 1);
                const text = try stream.text.toOwnedSlice(self.gpa);
                errdefer self.gpa.free(text);
                const calls = try stream.calls.toOwnedSlice(self.gpa);
                self.history.appendAssumeCapacity(.{ .assistant = .{ .text = text, .tool_calls = calls } });
                break :calls calls;
            };

            if (calls.len == 0) {
                if (finish == .length) sendNotice(self.gpa, sink, .err, "the reply reached the token limit");
                return;
            }

            if (finish == .length) {
                for (calls) |call| try self.recordPlain(call.id, "the output was truncated; re-issue the call", sink);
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
                const result = tools.execute(.{ .io = self.io, .environ = self.environ, .abort = &self.abort }, arena_state.allocator(), call.name, call.args_json);
                // A tool reports an interrupt in its own result, and work it finished still happened.
                try self.recordResult(call.id, result, sink);
                if (self.abort.isSet()) {
                    try self.skipRemaining(calls[index + 1 ..], sink);
                    sendNotice(self.gpa, sink, .interrupted, "interrupted");
                    return;
                }
            }
        }
    }

    fn skipRemaining(self: *Agent, calls: []const ToolCall, sink: Sink) !void {
        const skip = "not run: aborted by user";
        for (calls) |call| try self.recordPlain(call.id, skip, sink);
    }

    /// Records a failed result that the agent wrote itself.
    fn recordPlain(self: *Agent, call_id: []const u8, text: []const u8, sink: Sink) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        try self.recordResult(call_id, tools.plainResult(arena_state.allocator(), text, true), sink);
    }

    fn recordResult(self: *Agent, call_id: []const u8, result: tools.Result, sink: Sink) !void {
        try self.history.ensureUnusedCapacity(self.gpa, 1);
        const id = try self.gpa.dupe(u8, call_id);
        errdefer self.gpa.free(id);
        // Tool output can hold any bytes, and the request JSON needs UTF-8.
        const text = if (std.unicode.utf8ValidateSlice(result.text))
            try self.gpa.dupe(u8, result.text)
        else
            try std.fmt.allocPrint(self.gpa, "{f}", .{std.unicode.fmtUtf8(result.text)});
        self.history.appendAssumeCapacity(.{ .tool_result = .{ .call_id = id, .text = text } });
        // A call without a result breaks every later request, so a failure here only hides the result from the UI.
        showResult(self.gpa, sink, call_id, result) catch {};
    }
};

fn showResult(gpa: std.mem.Allocator, sink: Sink, call_id: []const u8, result: tools.Result) !void {
    const id = try gpa.dupe(u8, call_id);
    errdefer gpa.free(id);
    const collapsed: Block = try .init(gpa, result.collapsed);
    errdefer collapsed.deinit(gpa);
    const expanded: Block = try .init(gpa, result.expanded);
    emit(gpa, sink, .{ .tool_result = .{ .call_id = id, .is_error = result.is_error, .collapsed = collapsed, .expanded = expanded } });
}

fn sendNotice(gpa: std.mem.Allocator, sink: Sink, level: NoticeLevel, text: []const u8) void {
    const copy = gpa.dupe(u8, text) catch return;
    emit(gpa, sink, .{ .notice = .{ .level = level, .text = copy } });
}

fn emit(gpa: std.mem.Allocator, sink: Sink, event: Event) void {
    if (!sink.send(event)) event.deinit(gpa);
}

/// Collects the streamed answer and forwards every delta to the sink.
const Stream = struct {
    gpa: std.mem.Allocator,
    sink: Sink,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(ToolCall) = .empty,
    /// Part of the reply was dropped.
    out_of_memory: bool = false,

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
        self.text.appendSlice(self.gpa, delta) catch return self.lose();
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
        const owned = call.dupe(self.gpa) catch return self.lose();
        self.calls.append(self.gpa, owned) catch {
            owned.deinit(self.gpa);
            return self.lose();
        };
        self.show(call) catch {};
    }

    fn lose(self: *Stream) void {
        self.out_of_memory = true;
    }

    fn show(self: *Stream, call: ToolCall) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const shown = try tools.renderCall(arena_state.allocator(), call.name, call.args_json);
        const id = try self.gpa.dupe(u8, call.id);
        errdefer self.gpa.free(id);
        emit(self.gpa, self.sink, .{ .tool_call = .{ .id = id, .call = try .init(self.gpa, shown) } });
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
        self.agent.init(testing.allocator, testing.io, testing.environ, self.script.asProvider(), self.log.sink(), "system");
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
    try testing.expectEqualStrings(wrote, result.expanded.text);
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

    const shown = harness.log.events.items[2].tool_result.expanded.text;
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
    try testing.expectEqualStrings("unknown tool: nope", result.expanded.text);
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "nope", "{}")} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "unknown tool: nope" } },
    }, harness.request(1).messages);
}

/// Fails one allocation, the one with index `fail_index`.
const OneFailure = struct {
    fail_index: usize,
    index: usize = 0,

    fn allocator(self: *OneFailure) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *OneFailure = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_index) return null;
        return testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = ctx;
        testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

test "a failed allocation ends the run with the error or keeps the whole reply, and leaks nothing" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: OneFailure = .{ .fail_index = fail_index };
        const gpa = failing.allocator();
        var log: EventLog = undefined;
        log.init();
        defer log.deinit();
        var script: Scripted = .init(&.{
            .{ .text = &.{ "a", "b" }, .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        });
        defer script.deinit();
        var agent: Agent = undefined;
        agent.init(gpa, testing.io, testing.environ, script.asProvider(), log.sink(), "system");
        defer agent.deinit();

        const prompt = gpa.dupe(u8, "go") catch continue;
        agent.runInner(prompt, agent.sink) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        const history = agent.history.items;
        try testing.expectEqual(4, history.len);
        try expectMessages(&.{.{ .assistant = .{ .text = "ab", .tool_calls = &.{toolCall("call-1", "nope", "{}")} } }}, history[1..2]);
        try expectMessages(&.{.{ .assistant = .{ .text = "done", .tool_calls = &.{} } }}, history[3..]);
        if (failing.index <= fail_index) break;
    }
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
    try testing.expect(std.mem.indexOf(u8, result.expanded.text, "truncated") != null);
    const messages = harness.request(1).messages;
    try testing.expectEqual(@as(usize, 3), messages.len);
    try testing.expectEqualStrings("call-1", messages[2].tool_result.call_id);
}

test "a reply cut off by the length limit without calls ends with a notice" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .finish = .length }});
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .run_start, .text_delta, .notice, .run_end }, try harness.log.tags(arena));
    const notice = harness.log.events.items[2].notice;
    try testing.expectEqual(NoticeLevel.err, notice.level);
    try testing.expectEqualStrings("the reply reached the token limit", notice.text);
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

test "an interrupt during a tool call keeps its own result and skips the calls after it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo started", .timeout = 10, .cwd = dir.root }).is_error);
    const slow = try std.json.Stringify.valueAlloc(arena, .{ .command = "echo partial; echo > started; sleep 30", .timeout = 60, .cwd = dir.root }, .{});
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
    try testing.expect(!first.is_error);
    try testing.expectStringStartsWith(first.expanded.text, "partial\n[aborted by user, elapsed ");
    const second = harness.log.events.items[4].tool_result;
    try testing.expect(second.is_error);
    try testing.expectEqualStrings("not run: aborted by user", second.expanded.text);

    try harness.run("next");
    const messages = harness.request(1).messages;
    try testing.expectEqual(5, messages.len);
    try testing.expectStringStartsWith(messages[2].tool_result.text, "partial\n[aborted by user, elapsed ");
    try expectMessages(&.{
        .{ .tool_result = .{ .call_id = "call-2", .text = "not run: aborted by user" } },
        .{ .user = "next" },
    }, messages[3..]);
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
    var agent: Agent = undefined;
    agent.init(testing.allocator, testing.io, testing.environ, script.asProvider(), log.sink(), "system");
    defer agent.deinit();

    var queued: usize = 0;
    while (helpers.submit(&agent, "queued")) : (queued += 1) {} else |err| try testing.expectEqual(error.QueueFull, err);
    try testing.expectEqual(max_queued, queued);
}

test "stopping the agent drops the queued prompts" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"a"}, .wait_for_abort = true }});
    defer harness.deinit();

    try helpers.submit(&harness.agent, "first");
    try helpers.submit(&harness.agent, "second");
    try harness.log.waitFor(.text_delta, 1);
    harness.agent.stop();
    try testing.expectEqual(@as(usize, 1), harness.script.requests.items.len);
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

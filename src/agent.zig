const std = @import("std");

const provider = @import("provider.zig");
const tools = @import("tools.zig");
const Abort = @import("abort.zig").Abort;
const protocol = @import("protocol.zig");
const Block = protocol.core.Block;
const Notice = protocol.core.Notice;
const Request = protocol.ui.Request;
const UiSink = protocol.Sink(protocol.core.Message);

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

/// Safety cap for one user prompt.
pub const max_requests = 50;

/// How many prompts can wait while the agent is busy.
pub const max_queued = 8;

pub const Agent = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    provider: provider.Provider,
    system_prompt: []const u8,
    model: []const u8,
    cwd: []const u8,
    history: std.ArrayList(Message) = .empty,
    abort: Abort = .{},
    prompts: std.Io.Queue([]const u8),
    prompt_buffer: [max_queued][]const u8 = undefined,
    /// Prompts that have a slot in the prompt queue and the task has not taken yet.
    waiting: usize = 0,
    inbox: std.Io.Queue(Request),
    inbox_buffer: [protocol.inbox_capacity]Request = undefined,
    /// Guards `stopping`, `waiting`, the abort reset and the prompt queue, so
    /// a stop cannot fall between the reset and the check.
    mutex: std.Io.Mutex = .init,
    stopping: bool = false,
    /// The attached UI.
    ui: ?UiSink = null,
    /// Held during each send to `ui`, so nothing reaches a UI after its detach response.
    ui_mutex: std.Io.Mutex = .init,
    task: ?std.Io.Future(void) = null,
    inbox_task: ?std.Io.Future(void) = null,

    pub const Options = struct {
        /// The environment of child processes.
        environ: std.process.Environ,
        provider: provider.Provider,
        system_prompt: []const u8,
        /// The model name that a UI shows.
        model: []const u8,
        cwd: []const u8,
    };

    /// Allocates the agent with `gpa`. `deinit` frees it. The strings in
    /// `options` must outlive the agent.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) !*Agent {
        const self = try gpa.create(Agent);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .environ = options.environ,
            .provider = options.provider,
            .system_prompt = options.system_prompt,
            .model = options.model,
            .cwd = options.cwd,
            .prompts = .init(&self.prompt_buffer),
            .inbox = .init(&self.inbox_buffer),
        };
        return self;
    }

    /// Starts reading the requests that arrive through `sink()` and running
    /// the prompts they submit. No UI is attached yet.
    pub fn start(self: *Agent) !void {
        self.task = try self.io.concurrent(taskMain, .{self});
        errdefer self.stop();
        self.inbox_task = try self.io.concurrent(inboxMain, .{self});
    }

    /// Where a UI sends its requests. Valid after `start`. Never blocks, so a
    /// UI can send from its event loop. Refuses a request when the inbox is
    /// full or the agent stopped.
    pub fn sink(self: *Agent) protocol.Sink(Request) {
        return .{ .ctx = self, .sendFn = sendRequest };
    }

    fn sendRequest(ctx: *anyopaque, request: Request) bool {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        return (self.inbox.putUncancelable(self.io, &.{request}, 0) catch 0) == 1;
    }

    /// Stops both tasks and frees the requests and prompts they did not take.
    /// An attached UI must not block forever meanwhile.
    pub fn stop(self: *Agent) void {
        if (self.task == null) {
            return;
        }
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stopping = true;
            self.abort.set(self.io);
        }
        self.inbox.close(self.io);
        self.prompts.close(self.io);
        if (self.inbox_task) |*task| {
            task.await(self.io);
        }
        self.task.?.await(self.io);
        self.inbox_task = null;
        self.task = null;

        var prompt: [1][]const u8 = undefined;
        while (self.prompts.getUncancelable(self.io, &prompt, 0)) |got| {
            if (got == 0) {
                break;
            }
            self.gpa.free(prompt[0]);
        } else |_| {}
    }

    pub fn deinit(self: *Agent) void {
        self.stop();
        for (self.history.items) |message| message.deinit(self.gpa);
        self.history.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn inboxMain(self: *Agent) void {
        var request: [1]Request = undefined;
        while (self.inbox.getUncancelable(self.io, &request, 1)) |_| {
            const id = request[0].id;
            switch (request[0].method) {
                .attach => |ui| self.attach(id, ui),
                .detach => |ui| self.detach(id, ui),
                .submit => |prompt| self.submit(id, prompt),
                .interrupt => {
                    // Answered first, so the answer comes before what the interrupt causes.
                    self.respond(id, .ok);
                    // The prompts queued behind the running one go back to the UI.
                    self.abort.set(self.io);
                },
            }
        } else |_| {}
    }

    fn attach(self: *Agent, id: protocol.RequestId, ui: UiSink) void {
        self.ui_mutex.lockUncancelable(self.io);
        defer self.ui_mutex.unlock(self.io);
        if (self.ui != null) {
            _ = ui.send(.{ .response = .{ .id = id, .result = .already_attached } });
            return;
        }
        self.ui = ui;
        const message: protocol.core.Message = .{ .response = .{ .id = id, .result = .{ .attached = self.session() } } };
        if (!ui.send(message)) {
            message.deinit(self.gpa);
            self.ui = null;
        }
    }

    /// A copy of the session for a UI. Empty when memory runs out, because
    /// the attach must still get its answer.
    fn session(self: *Agent) protocol.core.Session {
        const model = self.gpa.dupe(u8, self.model) catch return .{ .model = "", .cwd = "" };
        const cwd = self.gpa.dupe(u8, self.cwd) catch {
            self.gpa.free(model);
            return .{ .model = "", .cwd = "" };
        };
        return .{ .model = model, .cwd = cwd };
    }

    fn detach(self: *Agent, id: protocol.RequestId, ui: UiSink) void {
        self.ui_mutex.lockUncancelable(self.io);
        defer self.ui_mutex.unlock(self.io);
        if (self.ui) |attached| {
            if (attached.eql(ui)) {
                self.ui = null;
            }
        }
        _ = ui.send(.{ .response = .{ .id = id, .result = .ok } });
    }

    /// Queues a prompt and takes ownership of it.
    fn submit(self: *Agent, id: protocol.RequestId, prompt: []const u8) void {
        switch (self.reserve()) {
            .reserved => {},
            .full => {
                self.gpa.free(prompt);
                return self.respond(id, .refused);
            },
            // The UI may not read any more, so a send could block the stop.
            .stopping => return self.gpa.free(prompt),
        }
        // The UI must know the prompt is queued before the task can start it.
        self.respond(id, .queued);
        // Only a stop makes the put fail: the slot is reserved.
        self.prompts.putOneUncancelable(self.io, prompt) catch self.gpa.free(prompt);
    }

    fn respond(self: *Agent, id: protocol.RequestId, result: protocol.core.Response.Result) void {
        self.send(.{ .response = .{ .id = id, .result = result } });
    }

    /// Sends a message to the attached UI, or drops it when none is attached.
    fn send(self: *Agent, message: protocol.core.Message) void {
        const sent = sent: {
            self.ui_mutex.lockUncancelable(self.io);
            defer self.ui_mutex.unlock(self.io);
            const ui = self.ui orelse break :sent false;
            break :sent ui.send(message);
        };
        if (!sent) {
            message.deinit(self.gpa);
        }
    }

    fn sendNotice(self: *Agent, kind: Notice.Kind, text: []const u8) void {
        const copy = self.gpa.dupe(u8, text) catch return;
        self.send(.{ .notice = .{ .kind = kind, .text = copy } });
    }

    /// Takes a slot in the prompt queue.
    fn reserve(self: *Agent) enum { reserved, full, stopping } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) {
            return .stopping;
        }
        if (self.waiting == max_queued) {
            return .full;
        }
        self.waiting += 1;
        return .reserved;
    }

    /// Clears the abort for the next prompt. Returns false once the agent stops.
    fn startPrompt(self: *Agent) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.waiting -= 1;
        if (self.stopping) {
            return false;
        }
        self.abort.reset();
        return true;
    }

    /// After an interrupt, takes every queued prompt off the queue and sends
    /// their text back.
    fn returnQueued(self: *Agent) void {
        var taken: [max_queued][]const u8 = undefined;
        var count: usize = 0;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.abort.isSet() or self.stopping) {
                return;
            }
            count = self.prompts.getUncancelable(self.io, &taken, 0) catch 0;
            self.waiting -= count;
        }
        if (count == 0) {
            return;
        }
        defer for (taken[0..count]) |prompt| self.gpa.free(prompt);
        var parts: [max_queued][]const u8 = undefined;
        var kept: usize = 0;
        for (taken[0..count]) |prompt| {
            if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) {
                continue;
            }
            parts[kept] = prompt;
            kept += 1;
        }
        const text = std.mem.join(self.gpa, "\n\n", parts[0..kept]) catch text: {
            self.sendNotice(.err, "out of memory; the queued prompts were lost");
            break :text "";
        };
        self.send(.{ .prompts_returned = .{ .count = count, .text = text } });
    }

    fn taskMain(self: *Agent) void {
        var running = false;
        var prompt: [1][]const u8 = undefined;
        // Idle only when nothing is queued, so the UI does not flicker between queued prompts.
        while (self.prompts.getUncancelable(self.io, &prompt, @intFromBool(!running))) |got| {
            if (got == 0) {
                self.send(.agent_end);
                running = false;
                continue;
            }
            // Each prompt starts with a clear abort, so an interrupt that lands as
            // one prompt ends does not reach the next.
            if (!self.startPrompt()) {
                self.gpa.free(prompt[0]);
                continue;
            }
            // The UI allows an interrupt after agent_start, so the reset comes first.
            if (!running) {
                self.send(.agent_start);
                running = true;
            }
            self.send(.prompt_start);
            self.runInner(prompt[0]) catch |err| self.sendNotice(.err, @errorName(err));
            self.returnQueued();
        } else |_| {}
        if (running) {
            self.send(.agent_end);
        }
    }

    /// Runs one prompt and takes ownership of it.
    fn runInner(self: *Agent, prompt: []const u8) !void {
        self.history.append(self.gpa, .{ .user = prompt }) catch |err| {
            self.gpa.free(prompt);
            return err;
        };

        var requests: usize = 0;
        while (true) {
            if (requests == max_requests) {
                self.sendNotice(.err, "request limit reached, the run ended");
                return;
            }
            requests += 1;

            var stream: Stream = .{ .agent = self };
            defer stream.deinit();
            const finish = self.provider.stream(
                .{ .system = self.system_prompt, .messages = self.history.items, .tools = &tools.definitions },
                stream.sink(),
                &self.abort,
            ) catch |err| {
                if (self.abort.isSet()) {
                    self.sendNotice(.interrupted, "interrupted");
                    return;
                }
                if (err == error.OutOfMemory) {
                    return error.OutOfMemory;
                }
                const detail = self.provider.last_error(self.provider.ctx);
                self.sendNotice(.err, if (detail.len == 0) "provider error" else detail);
                return;
            };

            // A partial answer is not part of the history: it may hold incomplete tool calls.
            if (self.abort.isSet()) {
                self.sendNotice(.interrupted, "interrupted");
                return;
            }
            if (stream.out_of_memory) {
                return error.OutOfMemory;
            }

            const calls = calls: {
                try self.history.ensureUnusedCapacity(self.gpa, 1);
                const text = try stream.text.toOwnedSlice(self.gpa);
                errdefer self.gpa.free(text);
                const calls = try stream.calls.toOwnedSlice(self.gpa);
                self.history.appendAssumeCapacity(.{ .assistant = .{ .text = text, .tool_calls = calls } });
                break :calls calls;
            };

            if (calls.len == 0) {
                if (finish == .length) {
                    self.sendNotice(.err, "the reply reached the token limit");
                }
                return;
            }

            if (finish == .length) {
                for (calls) |call| try self.recordPlain(call.id, "the output was truncated; re-issue the call");
                continue;
            }

            for (calls, 0..) |call, index| {
                // The flag can be set between two calls, so it is checked before each one.
                if (self.abort.isSet()) {
                    try self.skipRemaining(calls[index..]);
                    self.sendNotice(.interrupted, "interrupted");
                    return;
                }
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const result = tools.execute(.{ .io = self.io, .environ = self.environ, .abort = &self.abort }, arena_state.allocator(), call.name, call.args_json);
                // A tool reports an interrupt in its own result, and work it finished still happened.
                try self.recordResult(call.id, result);
                if (self.abort.isSet()) {
                    try self.skipRemaining(calls[index + 1 ..]);
                    self.sendNotice(.interrupted, "interrupted");
                    return;
                }
            }
        }
    }

    fn skipRemaining(self: *Agent, calls: []const ToolCall) !void {
        const skip = "not run: aborted by user";
        for (calls) |call| try self.recordPlain(call.id, skip);
    }

    /// Records a failed result that the agent wrote itself.
    fn recordPlain(self: *Agent, call_id: []const u8, text: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        try self.recordResult(call_id, tools.plainResult(arena_state.allocator(), text, true));
    }

    fn recordResult(self: *Agent, call_id: []const u8, result: tools.Result) !void {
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
        self.showResult(call_id, result) catch {};
    }

    fn showResult(self: *Agent, call_id: []const u8, result: tools.Result) !void {
        const id = try self.gpa.dupe(u8, call_id);
        errdefer self.gpa.free(id);
        const collapsed: Block = try .init(self.gpa, result.collapsed);
        errdefer collapsed.deinit(self.gpa);
        const expanded: Block = try .init(self.gpa, result.expanded);
        self.send(.{ .tool_result = .{ .call_id = id, .is_error = result.is_error, .collapsed = collapsed, .expanded = expanded } });
    }
};

/// Collects the streamed answer and forwards every delta to the attached UI.
const Stream = struct {
    agent: *Agent,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(ToolCall) = .empty,
    /// Part of the reply was dropped.
    out_of_memory: bool = false,

    fn deinit(self: *Stream) void {
        const gpa = self.agent.gpa;
        self.text.deinit(gpa);
        for (self.calls.items) |call| call.deinit(gpa);
        self.calls.deinit(gpa);
    }

    fn sink(self: *Stream) provider.StreamSink {
        return .{ .ctx = self, .text_delta = onText, .thinking_delta = onThinking, .tool_call = onCall };
    }

    fn onText(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.agent.gpa;
        self.text.appendSlice(gpa, delta) catch return self.lose();
        const copy = gpa.dupe(u8, delta) catch return;
        self.agent.send(.{ .text_delta = copy });
    }

    fn onThinking(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const copy = self.agent.gpa.dupe(u8, delta) catch return;
        self.agent.send(.{ .thinking_delta = copy });
    }

    fn onCall(ctx: *anyopaque, call: ToolCall) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.agent.gpa;
        const owned = call.dupe(gpa) catch return self.lose();
        self.calls.append(gpa, owned) catch {
            owned.deinit(gpa);
            return self.lose();
        };
        self.show(call) catch {};
    }

    fn lose(self: *Stream) void {
        self.out_of_memory = true;
    }

    fn show(self: *Stream, call: ToolCall) !void {
        const gpa = self.agent.gpa;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const shown = try tools.renderCall(arena_state.allocator(), call.name, call.args_json);
        const id = try gpa.dupe(u8, call.id);
        errdefer gpa.free(id);
        self.agent.send(.{ .tool_call = .{ .id = id, .call = try .init(gpa, shown) } });
    }
};

const testing = std.testing;
const helpers = @import("testing.zig");
const Scripted = helpers.Scripted;
const EventLog = helpers.EventLog(protocol.core.Message);
const toolCall = helpers.toolCall;

fn testOptions(streamer: provider.Provider) Agent.Options {
    return .{ .environ = testing.environ, .provider = streamer, .system_prompt = "system", .model = "model", .cwd = "/work" };
}

/// A started agent with a scripted provider and an attached message log. Do
/// not move it after `init`.
const Harness = struct {
    log: EventLog,
    script: Scripted,
    agent: *Agent,
    next_id: protocol.RequestId,

    fn init(self: *Harness, steps: []const Scripted.Step) !void {
        self.log = .{};
        self.script = .init(steps);
        self.next_id = 0;
        self.agent = try Agent.init(testing.allocator, testing.io, testOptions(self.script.asProvider()));
        try self.agent.start();
        try self.send(.{ .attach = self.log.sink() });
        // The attach response is the first message; its own test checks it.
        try self.log.waitFor(.response, 1);
        for (self.log.events.items) |event| event.deinit(testing.allocator);
        self.log.events.clearRetainingCapacity();
    }

    fn deinit(self: *Harness) void {
        // A failed test must not leave the agent task in a held step.
        self.script.release();
        self.agent.deinit();
        self.script.deinit();
        self.log.deinit();
    }

    /// Submits a prompt and waits until the agent is idle again.
    fn run(self: *Harness, prompt: []const u8) !void {
        self.log.collect();
        const ends = self.log.count(.agent_end);
        try self.submit(prompt);
        try self.log.waitFor(.agent_end, ends + 1);
    }

    /// Submits a prompt and waits until the agent answers.
    fn submit(self: *Harness, prompt: []const u8) !void {
        self.log.collect();
        const answered = self.log.count(.response);
        try self.send(.{ .submit = try testing.allocator.dupe(u8, prompt) });
        try self.log.waitFor(.response, answered + 1);
    }

    /// Sends a request and takes ownership of its method.
    fn send(self: *Harness, method: protocol.ui.Request.Method) !void {
        const message: protocol.ui.Request = .{ .id = self.next_id, .method = method };
        self.next_id += 1;
        if (!self.agent.sink().send(message)) {
            message.deinit(testing.allocator);
            return error.Closed;
        }
    }

    /// Interrupts the agent and waits until the running prompt sees it.
    fn interrupt(self: *Harness) !void {
        try self.send(.interrupt);
        if (!self.agent.abort.wait(testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } })) {
            return error.Timeout;
        }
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

test "a text reply streams between agent_start and agent_end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{ "po", "ng" } }});
    defer harness.deinit();

    try harness.run("ping");

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .text_delta, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(protocol.core.Response{ .id = 1, .result = .queued }, harness.log.events.items[0].response);
    try testing.expectEqualStrings("pong", try harness.log.text(arena));
}

test "attach answers with the model and the working directory" {
    var log: EventLog = .{};
    defer log.deinit();
    var script: Scripted = .init(&.{});
    defer script.deinit();
    const agent = try Agent.init(testing.allocator, testing.io, testOptions(script.asProvider()));
    defer agent.deinit();
    try agent.start();

    try testing.expect(agent.sink().send(.{ .id = 7, .method = .{ .attach = log.sink() } }));

    try log.waitFor(.response, 1);
    const response = log.events.items[0].response;
    try testing.expectEqual(7, response.id);
    try testing.expectEqualStrings("model", response.result.attached.model);
    try testing.expectEqualStrings("/work", response.result.attached.cwd);
}

test "a second attach is answered on its own sink and leaves the first UI attached" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"pong"} }});
    defer harness.deinit();
    var second: EventLog = .{};
    defer second.deinit();

    try harness.send(.{ .attach = second.sink() });
    try second.waitFor(.response, 1);
    try harness.run("ping");

    second.collect();
    try testing.expectEqual(protocol.core.Response{ .id = 1, .result = .already_attached }, second.events.items[0].response);
    try testing.expectEqual(1, second.events.items.len);
    try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
}

test "the detach response is the last message to the sink, and the running prompt continues for the next UI" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"pong"}, .hold = true }});
    defer harness.deinit();

    try harness.submit("ping");
    try harness.log.waitFor(.text_delta, 1);
    try harness.send(.{ .detach = harness.log.sink() });
    try harness.log.waitFor(.response, 2);
    var next: EventLog = .{};
    defer next.deinit();
    try harness.send(.{ .attach = next.sink() });
    try next.waitFor(.response, 1);
    harness.script.release();
    try next.waitFor(.agent_end, 1);

    harness.log.collect();
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response }, try harness.log.tags(arena));
    try testing.expectEqual(protocol.core.Response{ .id = 2, .result = .ok }, harness.log.events.items[4].response);
}

test "a detach from a UI that is not attached is answered and leaves the attached UI" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"pong"} }});
    defer harness.deinit();
    var other: EventLog = .{};
    defer other.deinit();

    try harness.send(.{ .detach = other.sink() });
    try other.waitFor(.response, 1);
    try harness.run("ping");

    try testing.expectEqual(protocol.core.Response{ .id = 1, .result = .ok }, other.events.items[0].response);
    try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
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

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_result, .text_delta, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqualStrings("hi", try dir.read("out.txt"));

    const wrote = try std.fmt.allocPrint(arena, "wrote 2 bytes to {s}", .{path});
    const result = harness.log.events.items[4].tool_result;
    try testing.expectEqualStrings("call-1", result.call_id);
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

    const shown = harness.log.events.items[4].tool_result.expanded.text;
    const sent = harness.request(1).messages[2].tool_result.text;
    try testing.expect(std.unicode.utf8ValidateSlice(shown));
    try testing.expect(std.mem.indexOf(u8, shown, "1| caf\u{fffd}\n") != null);
    try testing.expect(std.unicode.utf8ValidateSlice(sent));
    try testing.expect(std.mem.indexOf(u8, sent, "1| caf\u{fffd}\n") != null);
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

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_result, .text_delta, .agent_end }, try harness.log.tags(arena));
    const result = harness.log.events.items[4].tool_result;
    try testing.expect(result.is_error);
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
        if (self.index == self.fail_index) {
            return null;
        }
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
        var log: EventLog = .{};
        defer log.deinit();
        var script: Scripted = .init(&.{
            .{ .text = &.{ "a", "b" }, .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        });
        defer script.deinit();
        const agent = Agent.init(gpa, testing.io, testOptions(script.asProvider())) catch continue;
        defer agent.deinit();

        agent.ui = log.sink();
        const prompt = gpa.dupe(u8, "go") catch continue;
        agent.runInner(prompt) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        const history = agent.history.items;
        try testing.expectEqual(4, history.len);
        try expectMessages(&.{.{ .assistant = .{ .text = "ab", .tool_calls = &.{toolCall("call-1", "nope", "{}")} } }}, history[1..2]);
        try expectMessages(&.{.{ .assistant = .{ .text = "done", .tool_calls = &.{} } }}, history[3..]);
        if (failing.index <= fail_index) {
            break;
        }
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
    const result = harness.log.events.items[4].tool_result;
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

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .notice, .agent_end }, try harness.log.tags(arena));
    const notice = harness.log.events.items[4].notice;
    try testing.expectEqual(Notice.Kind.err, notice.kind);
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

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .notice, .agent_end }, try harness.log.tags(arena));
    const notice = harness.log.events.items[3].notice;
    try testing.expectEqual(Notice.Kind.err, notice.kind);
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
    try testing.expectEqual(Notice.Kind.err, notice.kind);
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

    try harness.submit("first");
    try harness.log.waitFor(.text_delta, 1);
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response, .notice, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(protocol.core.Response{ .id = 2, .result = .ok }, harness.log.events.items[4].response);
    try testing.expectEqual(Notice.Kind.interrupted, harness.log.events.items[5].notice.kind);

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

    try harness.submit("first");
    try harness.log.waitFor(.tool_call, 1);
    try harness.interrupt();
    harness.script.release();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .tool_call, .response, .notice, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(Notice.Kind.interrupted, harness.log.events.items[6].notice.kind);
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
    try harness.submit("go");
    try waitForLine(dir.tmp.dir, "started");
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);
    try testing.expect(started.untilNow(testing.io, .awake).nanoseconds < 10 * std.time.ns_per_s);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_call, .response, .tool_result, .tool_result, .notice, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(Notice.Kind.interrupted, harness.log.events.items[8].notice.kind);
    const first = harness.log.events.items[6].tool_result;
    try testing.expect(!first.is_error);
    try testing.expectStringStartsWith(first.expanded.text, "partial\n[aborted by user, elapsed ");
    const second = harness.log.events.items[7].tool_result;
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
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .thinking_delta, .text_delta, .agent_end }, try harness.log.tags(arena));

    try harness.run("second");
    try expectMessages(&.{
        .{ .user = "first" },
        .{ .assistant = .{ .text = "answer", .tool_calls = &.{} } },
        .{ .user = "second" },
    }, harness.request(1).messages);
}

test "a prompt queued during a run is answered and runs next in the same busy period" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"one"}, .hold = true },
        .{ .text = &.{"two"} },
    });
    defer harness.deinit();

    try harness.submit("first");
    try harness.log.waitFor(.text_delta, 1);
    try harness.submit("second");
    harness.script.release();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response, .prompt_start, .text_delta, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(protocol.core.Response{ .id = 2, .result = .queued }, harness.log.events.items[4].response);
    try expectMessages(&.{
        .{ .user = "first" },
        .{ .assistant = .{ .text = "one", .tool_calls = &.{} } },
        .{ .user = "second" },
    }, harness.request(1).messages);
}

test "a full queue refuses a prompt" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"a"}, .hold = true }});
    defer harness.deinit();
    try harness.submit("running");
    try harness.log.waitFor(.text_delta, 1);

    for (0..max_queued) |_| try harness.submit("queued");
    try harness.submit("refused");
    const events = harness.log.events.items;
    var queued: usize = 0;
    for (events) |message| queued += @intFromBool(message == .response and message.response.result == .queued);
    try testing.expectEqual(max_queued + 1, queued);
    try testing.expect(events[events.len - 1].response.result == .refused);
}

test "an interrupt returns the queued prompts in order and runs none of them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .wait_for_abort = true }});
    defer harness.deinit();

    try harness.submit("first");
    try harness.log.waitFor(.text_delta, 1);
    try harness.submit("second");
    try harness.submit("  ");
    try harness.submit("third");
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response, .response, .response, .response, .notice, .prompts_returned, .agent_end }, try harness.log.tags(arena));
    const returned = harness.log.events.items[9].prompts_returned;
    try testing.expectEqual(3, returned.count);
    try testing.expectEqualStrings("second\n\nthird", returned.text);
    try testing.expectEqual(1, harness.script.requests.items.len);
}

test "stopping the agent drops the queued prompts" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"a"}, .wait_for_abort = true }});
    defer harness.deinit();

    try harness.submit("first");
    try harness.submit("second");
    try harness.log.waitFor(.text_delta, 1);
    harness.agent.stop();
    try testing.expectEqual(@as(usize, 1), harness.script.requests.items.len);
}

test "stopping the agent during a run ends the run" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .wait_for_abort = true }});
    defer harness.deinit();

    try harness.submit("go");
    try harness.log.waitFor(.text_delta, 1);
    harness.agent.stop();
    try harness.log.waitFor(.agent_end, 1);
    try testing.expectEqual(Notice.Kind.interrupted, harness.log.events.items[4].notice.kind);
}

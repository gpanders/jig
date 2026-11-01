const std = @import("std");

const provider = @import("provider.zig");
const tools = @import("tools.zig");

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    args_json: []const u8,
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
};

pub const NoticeLevel = enum { err, interrupted };

pub const Event = union(enum) {
    text_delta: []const u8,
    thinking_delta: []const u8,
    tool_call: ToolCall,
    tool_result: struct { call_id: []const u8, display: []const u8, is_error: bool, elapsed_ns: ?u64 = null },
    notice: struct { level: NoticeLevel, text: []const u8 },
    run_end,
};

/// The receiver owns every string in an event and frees it with its own allocator.
pub const Sink = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, event: Event) void,
};

/// Safety cap for one user prompt.
pub const max_requests = 50;

pub const Agent = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    provider: provider.Provider,
    abort: *const std.atomic.Value(bool),
    system_prompt: []const u8,
    history: std.ArrayList(Message) = .empty,

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        streamer: provider.Provider,
        abort: *const std.atomic.Value(bool),
        system_prompt: []const u8,
    ) Agent {
        return .{
            .gpa = gpa,
            .io = io,
            .provider = streamer,
            .abort = abort,
            .system_prompt = system_prompt,
        };
    }

    pub fn deinit(self: *Agent) void {
        for (self.history.items) |message| freeMessage(self.gpa, message);
        self.history.deinit(self.gpa);
    }

    /// Runs one prompt: every failure becomes a notice event and a run_end event always follows.
    pub fn run(self: *Agent, prompt: []const u8, sink: Sink) void {
        self.runInner(prompt, sink) catch |err| sendNotice(self.gpa, sink, .err, @errorName(err));
        sink.send(sink.ctx, .run_end);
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
                self.abort,
            ) catch |err| {
                if (self.abort.load(.acquire)) {
                    sendNotice(self.gpa, sink, .interrupted, "interrupted");
                    return;
                }
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const detail = self.provider.last_error(self.provider.ctx);
                sendNotice(self.gpa, sink, .err, if (detail.len == 0) "provider error" else detail);
                return;
            };

            // A partial answer is not part of the history: it may hold incomplete tool calls.
            if (self.abort.load(.acquire)) {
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
                    try self.recordResult(call.id, truncated, truncated, true, null, sink);
                }
                continue;
            }

            for (calls, 0..) |call, index| {
                // The flag can be set between two calls, so it is checked before each one.
                if (self.abort.load(.acquire)) {
                    try self.skipRemaining(calls[index..], sink);
                    sendNotice(self.gpa, sink, .interrupted, "interrupted");
                    return;
                }
                const output = tools.run(.{ .io = self.io, .abort = self.abort }, arena, call.name, call.args_json);
                const interrupted = self.abort.load(.acquire);
                const text = if (interrupted) "aborted by user" else output.text;
                try self.recordResult(call.id, text, output.display, output.is_error or interrupted, output.elapsed_ns, sink);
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
        for (calls) |call| try self.recordResult(call.id, skip, skip, true, null, sink);
    }

    fn appendToolResult(self: *Agent, call_id: []const u8, text: []const u8) !void {
        try self.append(.{ .tool_result = .{ .call_id = call_id, .text = text } });
    }

    fn recordResult(
        self: *Agent,
        call_id: []const u8,
        text: []const u8,
        display: []const u8,
        is_error: bool,
        elapsed_ns: ?u64,
        sink: Sink,
    ) !void {
        try self.appendToolResult(call_id, text);
        sink.send(sink.ctx, .{ .tool_result = .{
            .call_id = try self.gpa.dupe(u8, call_id),
            .display = try self.gpa.dupe(u8, display),
            .is_error = is_error,
            .elapsed_ns = elapsed_ns,
        } });
    }
};

fn sendNotice(gpa: std.mem.Allocator, sink: Sink, level: NoticeLevel, text: []const u8) void {
    const copy = gpa.dupe(u8, text) catch return;
    sink.send(sink.ctx, .{ .notice = .{ .level = level, .text = copy } });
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
        self.sink.send(self.sink.ctx, .{ .text_delta = copy });
    }

    fn onThinking(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const copy = self.gpa.dupe(u8, delta) catch return;
        self.sink.send(self.sink.ctx, .{ .thinking_delta = copy });
    }

    fn onCall(ctx: *anyopaque, call: ToolCall) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const owned: ToolCall = .{
            .id = self.gpa.dupe(u8, call.id) catch return,
            .name = self.gpa.dupe(u8, call.name) catch return,
            .args_json = self.gpa.dupe(u8, call.args_json) catch return,
        };
        self.calls.append(self.gpa, owned) catch return;
        self.sink.send(self.sink.ctx, .{ .tool_call = .{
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

fn freeMessage(gpa: std.mem.Allocator, message: Message) void {
    switch (message) {
        .user => |text| gpa.free(text),
        .assistant => |assistant| {
            gpa.free(assistant.text);
            for (assistant.tool_calls) |call| freeToolCall(gpa, call);
            gpa.free(assistant.tool_calls);
        },
        .tool_result => |result| {
            gpa.free(result.call_id);
            gpa.free(result.text);
        },
    }
}

pub fn freeToolCall(gpa: std.mem.Allocator, call: ToolCall) void {
    gpa.free(call.id);
    gpa.free(call.name);
    gpa.free(call.args_json);
}

const testing = std.testing;

test "the agent loop forwards a text-only run" {
    var provider_state = Scripted.init(testing.allocator, &.{
        .{ .text = &.{"pong"}, .finish = .stop },
    });
    defer provider_state.deinit();

    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, provider_state.asProvider(), &abort, "system");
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

    fn stream(ctx: *anyopaque, request: provider.Request, out: *provider.StreamSink, abort: *const std.atomic.Value(bool)) provider.StreamError!provider.Finish {
        _ = request;
        const self: *Scripted = @ptrCast(@alignCast(ctx));
        const run = if (self.cycle) self.runs[self.position % self.runs.len] else self.runs[self.position];
        self.position += 1;
        for (run.text) |delta| {
            if (run.interrupt_midway) {
                out.text_delta(out.ctx, delta);
                @constCast(abort).store(true, .release);
                return error.Aborted;
            }
            out.text_delta(out.ctx, delta);
        }
        for (run.thinking) |delta| out.thinking_delta(out.ctx, delta);
        for (run.calls) |call| out.tool_call(out.ctx, .{ .id = call.id, .name = call.name, .args_json = call.args_json });
        if (run.set_abort) @constCast(abort).store(true, .release);
        if (run.fail) |failure| return failure;
        return run.finish;
    }
};

const Collector = struct {
    gpa: std.mem.Allocator,
    events: std.ArrayList(Owned) = .empty,
    strings: std.ArrayList([]const u8) = .empty,

    const Owned = struct {
        kind: Kind,
        text: []const u8 = "",
        call_id: []const u8 = "",
    };

    const Kind = enum { text_delta, thinking_delta, tool_call, tool_result, err_notice, interrupted_notice, run_end };

    fn init(gpa: std.mem.Allocator) Collector {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *Collector) void {
        for (self.strings.items) |text| self.gpa.free(text);
        self.strings.deinit(self.gpa);
        self.events.deinit(self.gpa);
    }

    fn keep(self: *Collector, text: []const u8) void {
        self.strings.append(self.gpa, text) catch {};
    }

    fn sink(self: *Collector) Sink {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, event: Event) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        var owned: Owned = .{ .kind = .run_end };
        switch (event) {
            .text_delta => |text| {
                owned = .{ .kind = .text_delta, .text = text };
                self.keep(text);
            },
            .thinking_delta => |text| {
                owned = .{ .kind = .thinking_delta, .text = text };
                self.keep(text);
            },
            .tool_call => |call| {
                owned = .{ .kind = .tool_call, .text = call.name, .call_id = call.id };
                self.keep(call.id);
                self.keep(call.name);
                self.keep(call.args_json);
            },
            .tool_result => |result| {
                owned = .{ .kind = .tool_result, .text = result.display, .call_id = result.call_id };
                self.keep(result.call_id);
                self.keep(result.display);
            },
            .notice => |notice| {
                owned = .{
                    .kind = if (notice.level == .err) .err_notice else .interrupted_notice,
                    .text = notice.text,
                };
                self.keep(notice.text);
            },
            .run_end => {},
        }
        self.events.append(self.gpa, owned) catch return;
    }

    fn count(self: Collector, kind: Kind) usize {
        var total: usize = 0;
        for (self.events.items) |event| {
            if (event.kind == kind) total += 1;
        }
        return total;
    }

    fn notices(self: Collector) usize {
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
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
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
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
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
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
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
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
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
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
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
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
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
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn set(flag: *std.atomic.Value(bool)) void {
            std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
            flag.store(true, .release);
        }
    }.set, .{&abort});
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
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    agent.run("first", collector.sink());
    abort.store(false, .release);
    agent.run("second", collector.sink());

    _ = try testing.expectEqual(@as(usize, 3), agent.history.items.len);
    try testing.expectEqualStrings("second", agent.history.items[1].user);
    try testing.expectEqualStrings("pong", agent.history.items[2].assistant.text);
}

/// Frees an event that a sink could not deliver.
pub fn freeEvent(gpa: std.mem.Allocator, event: Event) void {
    switch (event) {
        .text_delta => |text| gpa.free(text),
        .thinking_delta => |text| gpa.free(text),
        .tool_call => |call| freeToolCall(gpa, call),
        .tool_result => |result| {
            gpa.free(result.call_id);
            gpa.free(result.display);
        },
        .notice => |notice| gpa.free(notice.text),
        .run_end => {},
    }
}

test "abort ends a running bash call quickly" {
    var scripted = Scripted.init(testing.allocator, &.{
        .{ .calls = &.{toolCall("call-1", "bash", "{\"command\":\"sleep 60\",\"timeout\":120,\"cwd\":\".\"}")}, .finish = .tool_calls },
    });
    var abort = std.atomic.Value(bool).init(false);
    var agent: Agent = .init(testing.allocator, testing.io, scripted.asProvider(), &abort, "system");
    defer agent.deinit();
    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const stamp = try testing.allocator.create(std.atomic.Value(i64));
    defer testing.allocator.destroy(stamp);
    stamp.* = .init(0);
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(flag: *std.atomic.Value(bool), mark: *std.atomic.Value(i64)) void {
            std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
            mark.store(@intCast(std.Io.Clock.awake.now(testing.io).nanoseconds), .release);
            flag.store(true, .release);
        }
    }.run, .{ &abort, stamp });
    defer thread.join();

    agent.run("go", collector.sink());
    const after: i64 = @intCast(std.Io.Clock.awake.now(testing.io).nanoseconds);
    const latency_ms = @as(f64, @floatFromInt(after - stamp.load(.acquire))) / std.time.ns_per_ms;
    std.debug.print("abort latency: {d:.1} ms\n", .{latency_ms});
    try testing.expect(latency_ms < 25);
}

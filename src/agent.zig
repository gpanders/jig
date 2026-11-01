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
    tool_result: struct { call_id: []const u8, output: tools.Output },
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
        _ = self;
        _ = prompt;
        _ = sink;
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

fn freeToolCall(gpa: std.mem.Allocator, call: ToolCall) void {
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
        if (run.fail) |failure| return failure;
        return run.finish;
    }
};

const Collector = struct {
    gpa: std.mem.Allocator,
    events: std.ArrayList(Owned) = .empty,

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
        for (self.events.items) |event| {
            if (event.text.len > 0) self.gpa.free(event.text);
            if (event.call_id.len > 0) self.gpa.free(event.call_id);
        }
        self.events.deinit(self.gpa);
    }

    fn sink(self: *Collector) Sink {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, event: Event) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        var owned: Owned = .{ .kind = .run_end };
        switch (event) {
            .text_delta => |text| owned = .{ .kind = .text_delta, .text = text },
            .thinking_delta => |text| owned = .{ .kind = .thinking_delta, .text = text },
            .tool_call => |call| owned = .{ .kind = .tool_call, .text = call.name, .call_id = call.id },
            .tool_result => |result| owned = .{ .kind = .tool_result, .text = result.output.text, .call_id = result.call_id },
            .notice => |notice| owned = .{
                .kind = if (notice.level == .err) .err_notice else .interrupted_notice,
                .text = notice.text,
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
    _ = try testing.expectEqual(@as(usize, 0), collector.count(.tool_result));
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

    _ = try testing.expectEqual(@as(usize, 3), agent.history.items.len);
    try testing.expectEqualStrings("call-1", agent.history.items[2].tool_result.call_id);
    try testing.expectEqualStrings("aborted by user", agent.history.items[2].tool_result.text);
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

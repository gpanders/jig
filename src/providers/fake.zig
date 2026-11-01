//! A scripted provider for offline UI and loop work.

const std = @import("std");
const agent = @import("../agent.zig");
const provider = @import("../provider.zig");
const tools = @import("../tools.zig");

pub const Fake = struct {
    io: std.Io,
    /// Delay between characters for the `slow` script.
    slow_delay: std.Io.Duration = .fromSeconds(1),

    pub fn asProvider(self: *Fake) provider.Provider {
        return .{ .ctx = self, .stream = stream };
    }

    fn stream(
        ctx: *anyopaque,
        request: provider.Request,
        out: *provider.StreamSink,
        abort: *const std.atomic.Value(bool),
    ) provider.StreamError!provider.Finish {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        // A message after a tool result is the closing answer of the script.
        if (request.messages.len > 0 and request.messages[request.messages.len - 1] == .tool_result) {
            return say(out, "done", .stop);
        }
        const prompt = lastUser(request.messages);

        if (std.mem.eql(u8, prompt, "ping")) return say(out, "pong", .stop);
        if (std.mem.eql(u8, prompt, "tools")) return toolTour(out);
        if (std.mem.eql(u8, prompt, "sleep")) return sleepCall(out);
        if (std.mem.eql(u8, prompt, "slow")) return self.slow(out, abort);

        out.text_delta(out.ctx, prompt);
        return .stop;
    }

    fn toolTour(out: *provider.StreamSink) provider.StreamError!provider.Finish {
        out.text_delta(out.ctx, "running the tools");
        out.tool_call(out.ctx, .{
            .id = "call-read",
            .name = "read",
            .args_json = "{\"files\":[{\"path\":\"README.md\"}]}",
        });
        out.tool_call(out.ctx, .{
            .id = "call-write",
            .name = "write",
            .args_json = "{\"path\":\"fake.txt\",\"content\":\"hi\"}",
        });
        out.tool_call(out.ctx, .{
            .id = "call-edit",
            .name = "edit",
            .args_json = "{\"files\":[{\"path\":\"fake.txt\",\"changes\":[{\"pos\":0,\"old\":\"hi\",\"new\":\"ho\"}]}]}",
        });
        out.tool_call(out.ctx, .{
            .id = "call-bash",
            .name = "bash",
            .args_json = "{\"command\":\"echo fake\",\"timeout\":10,\"cwd\":\".\"}",
        });
        return .tool_calls;
    }

    fn slow(self: *Fake, out: *provider.StreamSink, abort: *const std.atomic.Value(bool)) provider.StreamError!provider.Finish {
        const delay_ms: i64 = @intCast(self.slow_delay.toMilliseconds());
        var index: usize = 0;
        while (index < 60) : (index += 1) {
            var waited_ms: i64 = 0;
            while (waited_ms < delay_ms) : (waited_ms += 50) {
                if (abort.load(.acquire)) return error.Aborted;
                self.io.sleep(.fromMilliseconds(50), .awake) catch {};
            }
            if (abort.load(.acquire)) return error.Aborted;
            out.text_delta(out.ctx, ".");
        }
        return .stop;
    }

    fn say(out: *provider.StreamSink, text: []const u8, finish: provider.Finish) provider.Finish {
        out.text_delta(out.ctx, text);
        return finish;
    }

    fn sleepCall(out: *provider.StreamSink) provider.Finish {
        out.tool_call(out.ctx, .{
            .id = "call-sleep",
            .name = "bash",
            .args_json = "{\"command\":\"sleep 60\",\"timeout\":120,\"cwd\":\".\"}",
        });
        return .tool_calls;
    }

    fn lastUser(messages: []const agent.Message) []const u8 {
        var index = messages.len;
        while (index > 0) {
            index -= 1;
            switch (messages[index]) {
                .user => |text| return text,
                else => {},
            }
        }
        return "";
    }
};

const testing = std.testing;

const Recorder = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(agent.ToolCall) = .empty,

    fn init(gpa: std.mem.Allocator) Recorder {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *Recorder) void {
        self.text.deinit(self.gpa);
        for (self.calls.items) |call| {
            self.gpa.free(call.id);
            self.gpa.free(call.name);
            self.gpa.free(call.args_json);
        }
        self.calls.deinit(self.gpa);
    }

    fn sink(self: *Recorder) provider.StreamSink {
        return .{ .ctx = self, .text_delta = onText, .thinking_delta = onText, .tool_call = onCall };
    }

    fn onText(ctx: *anyopaque, delta: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(self.gpa, delta) catch {};
    }

    fn onCall(ctx: *anyopaque, call: agent.ToolCall) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.calls.append(self.gpa, .{
            .id = self.gpa.dupe(u8, call.id) catch return,
            .name = self.gpa.dupe(u8, call.name) catch return,
            .args_json = self.gpa.dupe(u8, call.args_json) catch return,
        }) catch {};
    }
};

fn runScript(fake: *Fake, prompt: []const u8, recorder: *Recorder) !provider.Finish {
    const user = [_]agent.Message{.{ .user = prompt }};
    var abort = std.atomic.Value(bool).init(false);
    var sink = recorder.sink();
    return fake.asProvider().stream(fake, .{
        .system = "system",
        .messages = &user,
        .tools = &tools.definitions,
    }, &sink, &abort);
}

test "ping streams pong" {
    const gpa = testing.allocator;
    var fake: Fake = .{ .io = testing.io };
    var recorder = Recorder.init(gpa);
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.stop, try runScript(&fake, "ping", &recorder));
    try testing.expectEqualStrings("pong", recorder.text.items);
}

test "tools makes four calls and then a final text" {
    const gpa = testing.allocator;
    var fake: Fake = .{ .io = testing.io };
    var recorder = Recorder.init(gpa);
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.tool_calls, try runScript(&fake, "tools", &recorder));
    try testing.expectEqual(@as(usize, 4), recorder.calls.items.len);
    try testing.expectEqualStrings("read", recorder.calls.items[0].name);
    try testing.expectEqualStrings("write", recorder.calls.items[1].name);
    try testing.expectEqualStrings("edit", recorder.calls.items[2].name);
    try testing.expectEqualStrings("bash", recorder.calls.items[3].name);

    recorder.text.clearRetainingCapacity();
    var sink = recorder.sink();
    var abort = std.atomic.Value(bool).init(false);
    const after = [_]agent.Message{ .{ .user = "tools" }, .{ .tool_result = .{ .call_id = "call-bash", .text = "ok" } } };
    try testing.expectEqual(provider.Finish.stop, try fake.asProvider().stream(&fake, .{
        .system = "system",
        .messages = &after,
        .tools = &tools.definitions,
    }, &sink, &abort));
    try testing.expectEqual(@as(usize, 4), recorder.calls.items.len);
    try testing.expectEqualStrings("done", recorder.text.items);
}

test "sleep asks for a bash sleep call and then ends" {
    const gpa = testing.allocator;
    var fake: Fake = .{ .io = testing.io };
    var recorder = Recorder.init(gpa);
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.tool_calls, try runScript(&fake, "sleep", &recorder));
    try testing.expectEqual(@as(usize, 1), recorder.calls.items.len);
    try testing.expectEqualStrings("bash", recorder.calls.items[0].name);
    try testing.expect(std.mem.indexOf(u8, recorder.calls.items[0].args_json, "sleep 60") != null);

    recorder.text.clearRetainingCapacity();
    var sink = recorder.sink();
    var abort = std.atomic.Value(bool).init(false);
    const after = [_]agent.Message{ .{ .user = "sleep" }, .{ .tool_result = .{ .call_id = "call-sleep", .text = "ok" } } };
    try testing.expectEqual(provider.Finish.stop, try fake.asProvider().stream(&fake, .{
        .system = "system",
        .messages = &after,
        .tools = &tools.definitions,
    }, &sink, &abort));
    try testing.expectEqualStrings("done", recorder.text.items);
}

test "other prompts are echoed" {
    const gpa = testing.allocator;
    var fake: Fake = .{ .io = testing.io };
    var recorder = Recorder.init(gpa);
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.stop, try runScript(&fake, "hello there", &recorder));
    try testing.expectEqualStrings("hello there", recorder.text.items);
}

test "slow streams until the abort flag is set" {
    const gpa = testing.allocator;
    var fake: Fake = .{ .io = testing.io, .slow_delay = .fromMilliseconds(1) };
    var recorder = Recorder.init(gpa);
    defer recorder.deinit();

    var abort = std.atomic.Value(bool).init(false);
    const user = [_]agent.Message{.{ .user = "slow" }};
    var sink = recorder.sink();
    defer abort.store(true, .release);

    const thread = try std.Thread.spawn(.{}, struct {
        fn set(flag: *std.atomic.Value(bool)) void {
            std.Io.sleep(testing.io, .fromMilliseconds(20), .awake) catch {};
            flag.store(true, .release);
        }
    }.set, .{&abort});
    defer thread.join();

    try testing.expectError(error.Aborted, fake.asProvider().stream(&fake, .{
        .system = "system",
        .messages = &user,
        .tools = &tools.definitions,
    }, &sink, &abort));
    try testing.expect(recorder.text.items.len > 0);
    try testing.expect(recorder.text.items.len < 60);
}

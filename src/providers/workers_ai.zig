//! Cloudflare Workers AI through its OpenAI-compatible chat completions API.

const std = @import("std");
const agent = @import("../agent.zig");
const provider = @import("../provider.zig");
const tools = @import("../tools.zig");
const Abort = @import("../abort.zig").Abort;

const Allocator = std.mem.Allocator;

/// The longest event line the stream may send.
const max_event_bytes = 16 * 1024 * 1024;
/// How much of an error body is kept.
const max_error_bytes = 16 * 1024;
/// The server default can be too small for a tool call that writes a file.
const max_reply_tokens = 16 * 1024;

pub const Options = struct {
    /// The chat completions endpoint.
    url: []const u8,
    token: []const u8,
    model: []const u8,
};

/// The chat completions endpoint of a Cloudflare account.
pub fn accountUrl(gpa: Allocator, account_id: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "https://api.cloudflare.com/client/v4/accounts/{s}/ai/v1/chat/completions", .{account_id});
}

/// Streams replies over HTTP. The options must outlive the provider.
pub const WorkersAi = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    client: std.http.Client,
    last_error: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator, io: std.Io, options: Options) WorkersAi {
        return .{ .gpa = gpa, .io = io, .options = options, .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(self: *WorkersAi) void {
        self.client.deinit();
        self.last_error.deinit(self.gpa);
    }

    pub fn asProvider(self: *WorkersAi) provider.Provider {
        return .{ .ctx = self, .stream = stream, .last_error = lastError };
    }

    fn lastError(ctx: *anyopaque) []const u8 {
        const self: *WorkersAi = @ptrCast(@alignCast(ctx));
        return self.last_error.items;
    }

    fn stream(ctx: *anyopaque, request: provider.Request, out: *provider.StreamSink, abort: *const Abort) provider.StreamError!provider.Finish {
        const self: *WorkersAi = @ptrCast(@alignCast(ctx));
        self.last_error.clearRetainingCapacity();

        // A blocked socket read does not see the abort, so the reply runs in
        // its own task and the abort cancels it.
        const Done = union(enum) {
            reply: provider.StreamError!provider.Finish,
            stop: bool,
        };
        var done_buffer: [2]Done = undefined;
        var select: std.Io.Select(Done) = .init(self.io, &done_buffer);
        defer select.cancelDiscard();
        select.concurrent(.stop, Abort.wait, .{ abort, self.io, .none }) catch |err| return self.fail("{s}", .{@errorName(err)});
        select.concurrent(.reply, receive, .{ self, request, out }) catch |err| return self.fail("{s}", .{@errorName(err)});
        while (true) switch (select.await() catch return error.Aborted) {
            .reply => |result| return result,
            .stop => |set| if (set) return error.Aborted,
        };
    }

    fn receive(self: *WorkersAi, request: provider.Request, out: *provider.StreamSink) provider.StreamError!provider.Finish {
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        writeBody(&body.writer, self.options.model, request) catch return error.OutOfMemory;
        const authorization = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{self.options.token});
        defer self.gpa.free(authorization);
        const uri = std.Uri.parse(self.options.url) catch return self.fail("bad URL: {s}", .{self.options.url});

        var req = self.client.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            // std does not check a pooled connection before reuse, and the server may have closed it.
            .keep_alive = false,
            .headers = .{
                .authorization = .{ .override = authorization },
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = &.{.{ .name = "accept", .value = "text/event-stream" }},
        }) catch |err| return self.httpError(err);
        defer req.deinit();
        req.sendBodyComplete(body.written()) catch |err| return self.httpError(err);
        var response = req.receiveHead(&.{}) catch |err| return self.httpError(err);
        const status = response.head.status;
        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);

        if (status.class() != .success) {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var error_buffer: [max_error_bytes]u8 = undefined;
            const raw = error_buffer[0 .. reader.readSliceShort(&error_buffer) catch return self.readError(&req, &response)];
            const message = if (std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{})) |value| try errorMessage(arena, value) else |_| raw;
            return self.fail("HTTP {d}: {s}", .{ @backingInt(status), message });
        }

        var parser: Parser = .init(self.gpa);
        defer parser.deinit();
        var line: std.Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_event_bytes)) catch |err| switch (err) {
                error.ReadFailed => return self.readError(&req, &response),
                error.WriteFailed => return error.OutOfMemory,
                error.StreamTooLong => return self.fail("an event is longer than {d} bytes", .{max_event_bytes}),
            };
            const ended = if (reader.takeByte()) |_| false else |err| switch (err) {
                error.EndOfStream => true,
                error.ReadFailed => return self.readError(&req, &response),
            };
            const done = parser.line(line.written(), out) catch |err| return self.parserError(&parser, err);
            if (done or ended) break;
        }
        return parser.end(out) catch |err| self.parserError(&parser, err);
    }

    fn parserError(self: *WorkersAi, parser: *const Parser, err: provider.StreamError) provider.StreamError {
        if (err == error.Provider) return self.fail("{s}", .{parser.detail.items});
        return err;
    }

    fn httpError(self: *WorkersAi, err: anyerror) provider.StreamError {
        return switch (err) {
            error.Canceled => error.Aborted,
            error.OutOfMemory => error.OutOfMemory,
            else => {
                self.detail("{s}", .{@errorName(err)});
                return error.Http;
            },
        };
    }

    /// A failed body read keeps its cause on the response or the connection.
    fn readError(self: *WorkersAi, req: *std.http.Client.Request, response: *std.http.Client.Response) provider.StreamError {
        if (response.bodyErr()) |err| return self.httpError(err);
        return self.httpError(req.connection.?.getReadError().?);
    }

    fn fail(self: *WorkersAi, comptime fmt: []const u8, args: anytype) provider.StreamError {
        self.detail(fmt, args);
        return error.Provider;
    }

    fn detail(self: *WorkersAi, comptime fmt: []const u8, args: anytype) void {
        self.last_error.clearRetainingCapacity();
        self.last_error.print(self.gpa, fmt, args) catch {};
    }
};

/// Writes the JSON body of a streaming chat completions request.
fn writeBody(writer: *std.Io.Writer, model: []const u8, request: provider.Request) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("model");
    try json.write(model);
    try json.objectField("stream");
    try json.write(true);
    try json.objectField("reasoning_effort");
    try json.write("none");
    try json.objectField("max_completion_tokens");
    try json.write(max_reply_tokens);

    try json.objectField("messages");
    try json.beginArray();
    try json.write(.{ .role = "system", .content = request.system });
    for (request.messages) |message| switch (message) {
        .user => |text| try json.write(.{ .role = "user", .content = text }),
        .tool_result => |result| try json.write(.{ .role = "tool", .tool_call_id = result.call_id, .content = result.text }),
        .assistant => |assistant| {
            try json.beginObject();
            try json.objectField("role");
            try json.write("assistant");
            try json.objectField("content");
            try json.write(assistant.text);
            if (assistant.tool_calls.len > 0) {
                try json.objectField("tool_calls");
                try json.beginArray();
                for (assistant.tool_calls) |call| try json.write(.{
                    .id = call.id,
                    .type = "function",
                    .function = .{ .name = call.name, .arguments = call.args_json },
                });
                try json.endArray();
            }
            try json.endObject();
        },
    };
    try json.endArray();

    try json.objectField("tools");
    try json.beginArray();
    for (request.tools) |tool| {
        try json.beginObject();
        try json.objectField("type");
        try json.write("function");
        try json.objectField("function");
        try json.beginObject();
        try json.objectField("name");
        try json.write(tool.name);
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("parameters");
        try json.print("{s}", .{tool.parameters_json});
        try json.endObject();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

const Chunk = struct {
    choices: []const struct {
        delta: struct {
            content: ?[]const u8 = null,
            reasoning_content: ?[]const u8 = null,
            tool_calls: ?[]const CallDelta = null,
        } = .{},
        finish_reason: ?[]const u8 = null,
    } = &.{},
    @"error": ?std.json.Value = null,
    errors: ?std.json.Value = null,
};

/// One fragment of a tool call. The first fragment of a call carries its id and name.
const CallDelta = struct {
    index: usize,
    id: ?[]const u8 = null,
    function: struct {
        name: ?[]const u8 = null,
        arguments: ?[]const u8 = null,
    } = .{},
};

/// Reads the server-sent events of one streamed reply.
const Parser = struct {
    gpa: Allocator,
    /// Holds the parsed event; reset for each line.
    arena: std.heap.ArenaAllocator,
    calls: std.ArrayList(Call) = .empty,
    finish: ?provider.Finish = null,
    /// Text that explains the last error.
    detail: std.ArrayList(u8) = .empty,

    const Call = struct {
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        args: std.ArrayList(u8) = .empty,
    };

    pub fn init(gpa: Allocator) Parser {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Parser) void {
        for (self.calls.items) |*call| {
            call.id.deinit(self.gpa);
            call.name.deinit(self.gpa);
            call.args.deinit(self.gpa);
        }
        self.calls.deinit(self.gpa);
        self.detail.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Applies one line of the event stream. Returns true when the stream has ended.
    pub fn line(self: *Parser, text: []const u8, out: *provider.StreamSink) provider.StreamError!bool {
        const trimmed = std.mem.trimEnd(u8, text, "\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) return false;
        const payload = std.mem.trim(u8, trimmed["data:".len..], " ");
        if (std.mem.eql(u8, payload, "[DONE]")) return true;

        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const chunk = std.json.parseFromSliceLeaky(Chunk, arena, payload, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.fail("bad event from the server: {s}", .{payload[0..@min(payload.len, 200)]});
        };
        if (chunk.@"error" orelse chunk.errors) |value| return self.fail("{s}", .{try errorMessage(arena, value)});
        if (chunk.choices.len == 0) return false;

        const choice = chunk.choices[0];
        if (choice.delta.reasoning_content) |delta| {
            if (delta.len > 0) out.thinking_delta(out.ctx, delta);
        }
        if (choice.delta.content) |delta| {
            if (delta.len > 0) out.text_delta(out.ctx, delta);
        }
        for (choice.delta.tool_calls orelse &.{}) |delta| try self.addCall(delta);
        if (choice.finish_reason) |reason| {
            self.finish = if (std.mem.eql(u8, reason, "length"))
                .length
            else if (std.mem.eql(u8, reason, "tool_calls"))
                .tool_calls
            else
                .stop;
        }
        return false;
    }

    fn addCall(self: *Parser, delta: CallDelta) provider.StreamError!void {
        if (delta.index > self.calls.items.len) return self.fail("tool call {d} arrived before call {d}", .{ delta.index, self.calls.items.len });
        if (delta.index == self.calls.items.len) try self.calls.append(self.gpa, .{});
        const call = &self.calls.items[delta.index];
        if (delta.id) |id| try call.id.appendSlice(self.gpa, id);
        if (delta.function.name) |name| try call.name.appendSlice(self.gpa, name);
        if (delta.function.arguments) |fragment| try call.args.appendSlice(self.gpa, fragment);
    }

    /// Hands the finished tool calls to the sink and returns how the reply ended.
    pub fn end(self: *Parser, out: *provider.StreamSink) provider.StreamError!provider.Finish {
        const finish = self.finish orelse return self.fail("the stream ended before the reply finished", .{});
        for (self.calls.items) |call| {
            const args = if (call.args.items.len > 0) call.args.items else "{}";
            out.tool_call(out.ctx, .{ .id = call.id.items, .name = call.name.items, .args_json = args });
        }
        return finish;
    }

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) provider.StreamError {
        self.detail.clearRetainingCapacity();
        try self.detail.print(self.gpa, fmt, args);
        return error.Provider;
    }
};

/// The message of an OpenAI `{"error":{"message":...}}` or a Cloudflare
/// `{"errors":[{"message":...}]}` error, or the error as JSON text.
fn errorMessage(arena: Allocator, value: std.json.Value) Allocator.Error![]const u8 {
    switch (value) {
        .string => |text| return text,
        .array => |array| if (array.items.len > 0) return errorMessage(arena, array.items[0]),
        .object => |object| if (object.get("error") orelse object.get("errors") orelse object.get("message")) |inner| return errorMessage(arena, inner),
        else => {},
    }
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

const testing = std.testing;

const Recorder = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(agent.ToolCall) = .empty,
    /// Set when the first text arrives.
    abort: ?*Abort = null,

    fn deinit(self: *Recorder) void {
        self.text.deinit(self.gpa);
        self.thinking.deinit(self.gpa);
        for (self.calls.items) |call| call.deinit(self.gpa);
        self.calls.deinit(self.gpa);
    }

    fn sink(self: *Recorder) provider.StreamSink {
        return .{ .ctx = self, .text_delta = onText, .thinking_delta = onThinking, .tool_call = onCall };
    }

    fn onText(ctx: *anyopaque, delta: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(self.gpa, delta) catch unreachable;
        if (self.abort) |abort| abort.set(testing.io);
    }

    fn onThinking(ctx: *anyopaque, delta: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.thinking.appendSlice(self.gpa, delta) catch unreachable;
    }

    fn onCall(ctx: *anyopaque, call: agent.ToolCall) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.calls.append(self.gpa, call.dupe(self.gpa) catch unreachable) catch unreachable;
    }
};

/// Feeds `events` line by line and returns how the reply ended.
fn replay(recorder: *Recorder, events: []const u8) provider.StreamError!provider.Finish {
    var parser: Parser = .init(testing.allocator);
    defer parser.deinit();
    var out = recorder.sink();
    var lines = std.mem.splitScalar(u8, events, '\n');
    while (lines.next()) |text| {
        if (try parser.line(text, &out)) break;
    }
    return parser.end(&out);
}

test "the body holds the model, the system prompt, each message and the tools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]agent.ToolCall{.{ .id = "call-1", .name = "bash", .args_json = "{\"command\":\"ls\"}" }};
    const messages = [_]agent.Message{
        .{ .user = "list" },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "a.txt" } },
        .{ .assistant = .{ .text = "one file", .tool_calls = &.{} } },
    };
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeBody(&body.writer, "@cf/model", .{ .system = "be brief", .messages = &messages, .tools = &tools.definitions });

    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{});
    const object = root.object;
    try testing.expectEqualStrings("@cf/model", object.get("model").?.string);
    try testing.expect(object.get("stream").?.bool);
    try testing.expectEqualStrings("none", object.get("reasoning_effort").?.string);
    try testing.expectEqual(@as(i64, max_reply_tokens), object.get("max_completion_tokens").?.integer);

    const sent = object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 5), sent.len);
    try testing.expectEqualStrings("system", sent[0].object.get("role").?.string);
    try testing.expectEqualStrings("be brief", sent[0].object.get("content").?.string);
    try testing.expectEqualStrings("user", sent[1].object.get("role").?.string);
    try testing.expectEqualStrings("list", sent[1].object.get("content").?.string);

    try testing.expectEqualStrings("assistant", sent[2].object.get("role").?.string);
    const call = sent[2].object.get("tool_calls").?.array.items[0].object;
    try testing.expectEqualStrings("call-1", call.get("id").?.string);
    try testing.expectEqualStrings("function", call.get("type").?.string);
    try testing.expectEqualStrings("bash", call.get("function").?.object.get("name").?.string);
    try testing.expectEqualStrings("{\"command\":\"ls\"}", call.get("function").?.object.get("arguments").?.string);

    try testing.expectEqualStrings("tool", sent[3].object.get("role").?.string);
    try testing.expectEqualStrings("call-1", sent[3].object.get("tool_call_id").?.string);
    try testing.expectEqualStrings("a.txt", sent[3].object.get("content").?.string);

    try testing.expectEqualStrings("one file", sent[4].object.get("content").?.string);
    try testing.expect(sent[4].object.get("tool_calls") == null);

    const sent_tools = object.get("tools").?.array.items;
    try testing.expectEqual(tools.definitions.len, sent_tools.len);
    for (tools.definitions, sent_tools) |definition, tool| {
        try testing.expectEqualStrings("function", tool.object.get("type").?.string);
        const function = tool.object.get("function").?.object;
        try testing.expectEqualStrings(definition.name, function.get("name").?.string);
        try testing.expectEqualStrings(definition.description, function.get("description").?.string);
        try testing.expectEqualStrings("object", function.get("parameters").?.object.get("type").?.string);
    }
}

test "a recorded text reply reaches the sink and ends with stop" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.stop, try replay(&recorder, @embedFile("testdata/workers_ai_text.sse")));
    try testing.expectEqualStrings("Hello there, friend!", recorder.text.items);
    try testing.expectEqualStrings("", recorder.thinking.items);
}

test "recorded parallel tool call fragments join by index and reach the sink when the reply ends" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.tool_calls, try replay(&recorder, @embedFile("testdata/workers_ai_tools.sse")));
    try testing.expectEqual(@as(usize, 2), recorder.calls.items.len);
    try testing.expectEqualStrings("chatcmpl-tool-9a7d87ebf664f0ee", recorder.calls.items[0].id);
    try testing.expectEqualStrings("bash", recorder.calls.items[0].name);
    try testing.expectEqualStrings("{\"command\": \"echo a\"}", recorder.calls.items[0].args_json);
    try testing.expectEqualStrings("chatcmpl-tool-85384a238bb11129", recorder.calls.items[1].id);
    try testing.expectEqualStrings("bash", recorder.calls.items[1].name);
    try testing.expectEqualStrings("{\"command\": \"echo b\"}", recorder.calls.items[1].args_json);
}

test "recorded reasoning reaches the thinking sink once" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    _ = try replay(&recorder, @embedFile("testdata/workers_ai_reasoning.sse"));
    try testing.expect(std.mem.startsWith(u8, recorder.thinking.items, "We need answer only number."));
    try testing.expectEqualStrings("391", recorder.text.items);
}

test "a reply cut off by the token limit ends with length" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    const finish = try replay(&recorder,
        \\data: {"choices":[{"delta":{"content":"par"},"finish_reason":"length"}]}
        \\data: [DONE]
    );
    try testing.expectEqual(provider.Finish.length, finish);
}

test "comments, other fields, blank lines and usage chunks are skipped" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    const finish = try replay(&recorder,
        \\: keep-alive
        \\event: message
        \\id: 7
        \\
        \\data: {"choices":[{"delta":{"content":"a"}}]}
        \\data: {"choices":[],"usage":{"prompt_tokens":1,"completion_tokens":1}}
        \\data: {"choices":[{"delta":{"content":"b"},"finish_reason":"stop"}]}
        \\data: [DONE]
    );
    try testing.expectEqual(provider.Finish.stop, finish);
    try testing.expectEqualStrings("ab", recorder.text.items);
}

test "a stream that ends before the reply finished is an error" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectError(error.Provider, replay(&recorder,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-a","function":{"name":"read","arguments":"{"}}]}}]}
    ));
    try testing.expectEqual(@as(usize, 0), recorder.calls.items.len);
}

test "error events, a skipped tool call index and a chunk that is not JSON are errors with a detail" {
    for ([_][]const u8{
        \\data: {"error":{"message":"model overloaded"}}
        ,
        \\data: {"errors":[{"message":"model overloaded"}],"success":false}
        ,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call-b","function":{"name":"bash"}}]}}]}
        ,
        \\data: {not json
    }) |events| {
        var parser: Parser = .init(testing.allocator);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var out = recorder.sink();

        try testing.expectError(error.Provider, parser.line(events, &out));
        try testing.expect(parser.detail.items.len > 0);
    }
}

/// A server on a free loopback port. Skips the test in sandboxes that deny binding to a port.
fn listen() !std.Io.net.Server {
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    return address.listen(testing.io, .{}) catch |err| switch (err) {
        error.Unexpected => error.SkipZigTest,
        else => |e| e,
    };
}

/// Serves one canned HTTP response on a local port and records the request.
const TestServer = struct {
    server: std.Io.net.Server,
    response: []const u8,
    /// Keeps the connection open after the response until `deinit`, or for 10 s at most.
    stall: bool,
    request: std.ArrayList(u8) = .empty,
    task: std.Io.Future(anyerror!void),
    url_buffer: [64]u8 = undefined,

    fn start(self: *TestServer, response: []const u8, stall: bool) !void {
        self.* = .{ .server = try listen(), .response = response, .stall = stall, .task = undefined };
        self.task = try testing.io.concurrent(respond, .{self});
    }

    fn deinit(self: *TestServer) void {
        self.task.cancel(testing.io) catch {};
        self.server.deinit(testing.io);
        self.request.deinit(testing.allocator);
    }

    /// Waits for the response to be sent and returns the request.
    fn received(self: *TestServer) ![]const u8 {
        try self.task.await(testing.io);
        return self.request.items;
    }

    fn url(self: *TestServer) []const u8 {
        return std.fmt.bufPrint(&self.url_buffer, "http://127.0.0.1:{d}/chat", .{self.server.socket.address.getPort()}) catch unreachable;
    }

    fn respond(self: *TestServer) anyerror!void {
        const connection = try self.server.accept(testing.io);
        defer connection.close(testing.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(testing.io, &read_buffer);
        var length: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try self.request.appendSlice(testing.allocator, line);
            if (std.mem.eql(u8, line, "\r\n")) break;
            const name = "content-length:";
            if (std.ascii.startsWithIgnoreCase(line, name)) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \r\n"), 10);
        }
        try self.request.appendSlice(testing.allocator, try reader.interface.take(length));

        var write_buffer: [4096]u8 = undefined;
        var writer = connection.writer(testing.io, &write_buffer);
        try writer.interface.writeAll(self.response);
        try writer.interface.flush();
        if (self.stall) try testing.io.sleep(.fromSeconds(10), .awake);
    }
};

const stream_head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n";

/// Streams one request with a user prompt to `url`.
fn ask(recorder: *Recorder, url: []const u8, abort: *const Abort, last_error: *[]const u8) provider.StreamError!provider.Finish {
    var workers_ai: WorkersAi = .init(testing.allocator, testing.io, .{ .url = url, .token = "secret", .model = "@cf/model" });
    defer workers_ai.deinit();
    const client = workers_ai.asProvider();
    var out = recorder.sink();
    const messages = [_]agent.Message{.{ .user = "hi" }};
    defer last_error.* = testing.allocator.dupe(u8, client.last_error(client.ctx)) catch unreachable;
    return client.stream(client.ctx, .{ .system = "", .messages = &messages, .tools = &.{} }, &out, abort);
}

test "a streamed reply reaches the sink and the request carries the token and the body" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\data: {"choices":[{"delta":{"content":"hi"}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-a","function":{"name":"bash","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var last_error: []const u8 = "";
    defer testing.allocator.free(last_error);

    try testing.expectEqual(provider.Finish.tool_calls, try ask(&recorder, server.url(), &abort, &last_error));
    try testing.expectEqualStrings("hi", recorder.text.items);
    try testing.expectEqualStrings("bash", recorder.calls.items[0].name);

    const request = try server.received();
    try testing.expect(std.mem.startsWith(u8, request, "POST /chat HTTP/1.1\r\n"));
    try testing.expect(std.mem.indexOf(u8, request, "\r\nauthorization: Bearer secret\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, request, "\"reasoning_effort\":\"none\",\"max_completion_tokens\":16384,\"messages\":[{\"role\":\"system\",\"content\":\"\"},{\"role\":\"user\",\"content\":\"hi\"}],\"tools\":[]}"));
}

test "an error status gives the message from the error body" {
    const body = @embedFile("testdata/workers_ai_error.json");
    var server: TestServer = undefined;
    try server.start(std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\ncontent-length: {d}\r\n\r\n", .{body.len}) ++ body, false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var last_error: []const u8 = "";
    defer testing.allocator.free(last_error);

    try testing.expectError(error.Provider, ask(&recorder, server.url(), &abort, &last_error));
    try testing.expect(std.mem.startsWith(u8, last_error, "HTTP 400: AiError: No such model: No such model @cf/nope/nope"));
}

test "an abort ends a stream that the server keeps open" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\data: {"choices":[{"delta":{"content":"a"}}]}
        \\
        \\
    , true);
    defer server.deinit();
    var abort: Abort = .{};
    var recorder: Recorder = .{ .gpa = testing.allocator, .abort = &abort };
    defer recorder.deinit();
    var last_error: []const u8 = "";
    defer testing.allocator.free(last_error);

    const started = std.Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Aborted, ask(&recorder, server.url(), &abort, &last_error));
    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 2);
    try testing.expectEqualStrings("a", recorder.text.items);
}

test "a refused connection is an HTTP error with a detail" {
    var closed = try listen();
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/chat", .{closed.socket.address.getPort()});
    closed.deinit(testing.io);

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var last_error: []const u8 = "";
    defer testing.allocator.free(last_error);

    try testing.expectError(error.Http, ask(&recorder, url, &abort, &last_error));
    try testing.expect(last_error.len > 0);
}

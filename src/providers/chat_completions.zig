//! A client for the OpenAI chat completions API, which many providers offer.

const std = @import("std");
const models = @import("../models.zig");
const provider = @import("../provider.zig");
const tools = @import("../tools.zig");
const Abort = @import("../abort.zig").Abort;

const Allocator = std.mem.Allocator;
const Diagnostics = provider.Diagnostics;

/// The longest event line the stream may send.
const max_event_bytes = 16 * 1024 * 1024;
/// How much of an error body is kept.
const max_error_bytes = 16 * 1024;

const finish_reasons: std.StaticStringMap(provider.Finish) = .initComptime(.{
    .{ "stop", .stop },
    .{ "length", .length },
    .{ "tool_calls", .tool_calls },
    .{ "content_filter", .filtered },
});

pub const Options = struct {
    /// The chat completions endpoint of a model without a url of its own.
    url: []const u8,
    /// Null for a server that takes none.
    token: ?[]const u8,
    /// Where the token goes. Null for an `Authorization: Bearer` header.
    credential_header: ?models.CredentialHeader = null,
    /// Sent with every request, after the headers the client sets itself.
    headers: []const std.http.Header = &.{},
    /// How long the server may send nothing before the request fails.
    idle_timeout: std.Io.Duration = .fromSeconds(5 * 60),
};

/// Streams replies over HTTP. The options must outlive the provider.
pub const ChatCompletions = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    uri: std.Uri,
    /// The headers of every request that the client does not set by itself.
    headers: []const std.http.Header,
    client: std.http.Client,

    pub fn init(gpa: Allocator, io: std.Io, options: Options) (std.Uri.ParseError || Allocator.Error)!ChatCompletions {
        const uri: std.Uri = try .parse(options.url);
        const accept: std.http.Header = .{ .name = "accept", .value = "text/event-stream" };
        const headers = try std.mem.concat(gpa, std.http.Header, &.{ &.{accept}, options.headers });
        return .{ .gpa = gpa, .io = io, .options = options, .uri = uri, .headers = headers, .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(self: *ChatCompletions) void {
        self.client.deinit();
        self.gpa.free(self.headers);
    }

    pub fn asProvider(self: *ChatCompletions) provider.Provider {
        return .{ .ctx = self, .streamFn = stream };
    }

    fn stream(ctx: *anyopaque, request: provider.Request, out: provider.StreamSink, abort: *Abort, diagnostics: *Diagnostics) provider.StreamError!provider.Finish {
        const self: *ChatCompletions = @ptrCast(@alignCast(ctx));

        // A blocked socket read sees neither the abort nor the idle timeout, so
        // the reply runs in its own task and either one cancels it.
        const Done = union(enum) {
            reply: provider.StreamError!provider.Finish,
            stop: bool,
            idle: std.Io.Cancelable!void,
        };
        var progress: Progress = .init(self.io);
        var done_buffer: [3]Done = undefined;
        var select: std.Io.Select(Done) = .init(self.io, &done_buffer);
        defer select.cancelDiscard();
        select.concurrent(.stop, Abort.wait, .{ abort, self.io, .none }) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        select.concurrent(.idle, Progress.waitIdle, .{ &progress, self.io, self.options.idle_timeout }) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        select.concurrent(.reply, receive, .{ self, request, out, diagnostics, &progress }) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        while (true) switch (select.await() catch return error.Aborted) {
            .reply => |result| return result,
            .stop => |set| if (set) {
                return error.Aborted;
            },
            .idle => {
                // The reply task may also write the diagnostics until it ends.
                select.cancelDiscard();
                diagnostics.print("the server sent nothing for {f}", .{self.options.idle_timeout});
                return error.Http;
            },
        };
    }

    fn receive(self: *ChatCompletions, request: provider.Request, out: provider.StreamSink, diagnostics: *Diagnostics, progress: *Progress) provider.StreamError!provider.Finish {
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        writeBody(&body.writer, request) catch return error.OutOfMemory;
        const uri: std.Uri = if (request.model.url.len > 0)
            std.Uri.parse(request.model.url) catch return diagnostics.fail("the url of {s} is not valid", .{request.model.name})
        else
            self.uri;
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(self.gpa);
        try headers.appendSlice(self.gpa, self.headers);
        var credential: ?[]const u8 = null;
        defer if (credential) |value| self.gpa.free(value);
        if (self.options.token) |token| {
            const placement = self.options.credential_header orelse models.CredentialHeader{ .name = "authorization", .scheme = "Bearer" };
            // A header of the provider with that name takes the place of the credential.
            const given = for (self.headers) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, placement.name)) break true;
            } else false;
            if (!given) {
                credential = if (placement.scheme) |scheme| try std.fmt.allocPrint(self.gpa, "{s} {s}", .{ scheme, token }) else try self.gpa.dupe(u8, token);
                try headers.append(self.gpa, .{ .name = placement.name, .value = credential.? });
            }
        }

        var req: std.http.Client.Request = undefined;
        var response: std.http.Client.Response = undefined;
        // std does not check a pooled connection before reuse, and the server may have closed it.
        self.send(&req, &response, uri, body.written(), headers.items) catch |err| switch (err) {
            error.HttpConnectionClosing,
            error.ConnectionResetByPeer,
            error.BrokenPipe,
            error.SocketUnconnected,
            => {
                self.send(&req, &response, uri, body.written(), headers.items) catch |again| return diagnostics.httpError(again);
            },
            else => return diagnostics.httpError(err),
        };
        defer req.deinit();
        progress.mark(self.io);
        const status = response.head.status;
        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);

        if (status.class() != .success) {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var error_buffer: [max_error_bytes]u8 = undefined;
            const raw = error_buffer[0 .. reader.readSliceShort(&error_buffer) catch return diagnostics.httpError(bodyError(&req, &response))];
            const message = if (std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{})) |value| try errorMessage(arena, value) else |_| raw;
            return diagnostics.fail("HTTP {d}: {s}", .{ @backingInt(status), message });
        }

        var parser: Parser = .init(self.gpa, diagnostics);
        defer parser.deinit();
        // A reply that fails or is aborted part way was billed too.
        defer parser.reportUsage(out);
        var line: std.Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_event_bytes)) catch |err| switch (err) {
                error.ReadFailed => return diagnostics.httpError(bodyError(&req, &response)),
                error.WriteFailed => return error.OutOfMemory,
                error.StreamTooLong => return diagnostics.fail("an event is longer than {d} bytes", .{max_event_bytes}),
            };
            const ended = if (reader.takeByte()) |_| false else |err| switch (err) {
                error.EndOfStream => true,
                error.ReadFailed => return diagnostics.httpError(bodyError(&req, &response)),
            };
            progress.mark(self.io);
            const done = try parser.line(line.written(), out);
            if (ended) {
                break;
            }
            if (done) {
                // The connection goes back to the pool only once its body is read.
                // The reply is complete, so a failed read only closes the connection.
                _ = reader.discardRemaining() catch {};
                break;
            }
        }
        return parser.end(out);
    }

    /// Sends the request and reads the response head. On failure, `req` is
    /// freed and its connection is not reused.
    fn send(self: *ChatCompletions, req: *std.http.Client.Request, response: *std.http.Client.Response, uri: std.Uri, body: []u8, headers: []const std.http.Header) anyerror!void {
        req.* = try self.client.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = .omit,
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = headers,
        });
        req.sendBodyComplete(body) catch |err| return drop(req, err);
        response.* = req.receiveHead(&.{}) catch |err| return drop(req, err);
    }

    /// Frees a failed request and returns the cause of the failure. A failed
    /// read or write, a cancel included, keeps its cause on the connection.
    fn drop(req: *std.http.Client.Request, err: anyerror) anyerror {
        const connection = req.connection.?;
        const cause: anyerror = switch (err) {
            error.ReadFailed => connection.stream_reader.err orelse err,
            error.WriteFailed => connection.stream_writer.err orelse err,
            else => err,
        };
        connection.closing = true;
        req.deinit();
        return cause;
    }
};

/// When the reply last made progress, shared between the reply and the idle watch.
const Progress = struct {
    /// Nanoseconds on the awake clock.
    last: std.atomic.Value(i64),

    fn init(io: std.Io) Progress {
        return .{ .last = .init(now(io)) };
    }

    fn mark(self: *Progress, io: std.Io) void {
        self.last.store(now(io), .monotonic);
    }

    /// Returns once no progress was made for `timeout`.
    fn waitIdle(self: *Progress, io: std.Io, timeout: std.Io.Duration) std.Io.Cancelable!void {
        while (true) {
            const idle = now(io) - self.last.load(.monotonic);
            if (idle >= timeout.nanoseconds) {
                return;
            }
            try io.sleep(.fromNanoseconds(timeout.nanoseconds - idle), .awake);
        }
    }

    fn now(io: std.Io) i64 {
        return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    }
};

/// A failed body read keeps its cause on the response or the connection.
fn bodyError(req: *std.http.Client.Request, response: *std.http.Client.Response) anyerror {
    return response.bodyErr() orelse req.connection.?.getReadError().?;
}

/// Writes the JSON body of a streaming chat completions request.
fn writeBody(writer: *std.Io.Writer, request: provider.Request) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("model");
    try json.write(request.model.id);
    try json.objectField("stream");
    try json.write(true);
    if (request.model.chat_completions.include_usage orelse false) {
        try json.objectField("stream_options");
        try json.write(.{ .include_usage = true });
    }
    if (request.model.levels.get(request.level)) |effort| {
        try json.objectField("reasoning_effort");
        try json.write(effort);
    }
    if (request.model.max_output > 0) {
        try json.objectField("max_completion_tokens");
        try json.write(request.model.max_output);
    }

    try json.objectField("messages");
    try json.beginArray();
    try json.write(.{ .role = "system", .content = request.system });
    for (request.messages) |message| switch (message) {
        .user => |text| try json.write(.{ .role = "user", .content = text }),
        // The format has no role for an event, so it goes as a marked user message.
        .event => |event| {
            try json.beginObject();
            try json.objectField("role");
            try json.write("user");
            try json.objectField("content");
            try json.beginWriteRaw();
            try writer.writeByte('"');
            for ([_][]const u8{ "<event source=\"", event.source, "\">", event.text, "</event>" }) |part| {
                try std.json.Stringify.encodeJsonStringChars(part, .{}, writer);
            }
            try writer.writeByte('"');
            json.endWriteRaw();
            try json.endObject();
        },
        .tool_result => |result| try json.write(.{ .role = "tool", .tool_call_id = result.call_id, .content = result.text }),
        .assistant => |assistant| {
            try json.beginObject();
            try json.objectField("role");
            try json.write("assistant");
            try json.objectField("content");
            try json.write(assistant.text);
            if (assistant.thinking.len > 0) {
                try json.objectField("reasoning_content");
                try json.write(assistant.thinking);
            }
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
    usage: ?struct {
        /// Includes the cached tokens.
        prompt_tokens: u64 = 0,
        completion_tokens: u64 = 0,
        prompt_tokens_details: ?struct { cached_tokens: u64 = 0 } = null,
    } = null,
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
    /// The largest usage a chunk carried. A server can send running totals,
    /// and a chunk of zeros before the last totals.
    usage: provider.Usage = .{},
    usage_reported: bool = false,
    diagnostics: *Diagnostics,

    const Call = struct {
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        args: std.ArrayList(u8) = .empty,
    };

    pub fn init(gpa: Allocator, diagnostics: *Diagnostics) Parser {
        return .{ .gpa = gpa, .arena = .init(gpa), .diagnostics = diagnostics };
    }

    pub fn deinit(self: *Parser) void {
        for (self.calls.items) |*call| {
            call.id.deinit(self.gpa);
            call.name.deinit(self.gpa);
            call.args.deinit(self.gpa);
        }
        self.calls.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Applies one line of the event stream. Returns true when the stream has ended.
    pub fn line(self: *Parser, text: []const u8, out: provider.StreamSink) provider.StreamError!bool {
        const trimmed = std.mem.trimEnd(u8, text, "\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) {
            return false;
        }
        const payload = std.mem.trim(u8, trimmed["data:".len..], " ");
        if (std.mem.eql(u8, payload, "[DONE]")) {
            return true;
        }

        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const chunk = std.json.parseFromSliceLeaky(Chunk, arena, payload, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }
            return self.diagnostics.fail("bad event from the server: {s}", .{payload[0..@min(payload.len, 200)]});
        };
        if (chunk.@"error" orelse chunk.errors) |value| {
            return self.diagnostics.fail("{s}", .{try errorMessage(arena, value)});
        }
        if (chunk.usage) |usage| {
            const cached = if (usage.prompt_tokens_details) |details| @min(details.cached_tokens, usage.prompt_tokens) else 0;
            const seen: provider.Usage = .{
                .input = usage.prompt_tokens - cached,
                .output = usage.completion_tokens,
                .cache_read = cached,
            };
            if (seen.total() > self.usage.total()) {
                self.usage = seen;
            }
        }
        if (chunk.choices.len == 0) {
            return false;
        }

        const choice = chunk.choices[0];
        if (choice.delta.reasoning_content) |delta| {
            if (delta.len > 0) {
                out.thinkingDelta(delta);
            }
        }
        if (choice.delta.content) |delta| {
            if (delta.len > 0) {
                out.textDelta(delta);
            }
        }
        for (choice.delta.tool_calls orelse &.{}) |delta| try self.addCall(delta);
        if (choice.finish_reason) |reason| {
            self.finish = finish_reasons.get(reason) orelse other: {
                self.diagnostics.print("finish reason: {s}", .{reason});
                break :other .other;
            };
        }
        return false;
    }

    fn addCall(self: *Parser, delta: CallDelta) provider.StreamError!void {
        if (delta.index > self.calls.items.len) {
            return self.diagnostics.fail("tool call {d} arrived before call {d}", .{ delta.index, self.calls.items.len });
        }
        if (delta.index == self.calls.items.len) {
            try self.calls.append(self.gpa, .{});
        }
        const call = &self.calls.items[delta.index];
        if (delta.id) |id| {
            try call.id.appendSlice(self.gpa, id);
        }
        if (delta.function.name) |name| {
            try call.name.appendSlice(self.gpa, name);
        }
        if (delta.function.arguments) |fragment| {
            try call.args.appendSlice(self.gpa, fragment);
        }
    }

    /// Hands the usage to the sink, the first time it is called and only
    /// when the server reported some.
    pub fn reportUsage(self: *Parser, out: provider.StreamSink) void {
        if (self.usage_reported or self.usage.total() == 0) {
            return;
        }
        self.usage_reported = true;
        out.reportUsage(self.usage);
    }

    /// Hands the usage and the finished tool calls to the sink and returns
    /// how the reply ended.
    pub fn end(self: *Parser, out: provider.StreamSink) provider.StreamError!provider.Finish {
        // A reply that ended badly was billed too.
        self.reportUsage(out);
        const finish = self.finish orelse return self.diagnostics.fail("the stream ended before the reply finished", .{});
        for (self.calls.items) |call| {
            const args = if (call.args.items.len > 0) call.args.items else "{}";
            out.toolCall(.{ .id = call.id.items, .name = call.name.items, .args_json = args });
        }
        return finish;
    }
};

/// The message of an OpenAI `{"error":{"message":...}}` or a Cloudflare
/// `{"errors":[{"message":...}]}` error, or the error as JSON text.
fn errorMessage(arena: Allocator, value: std.json.Value) Allocator.Error![]const u8 {
    switch (value) {
        .string => |text| return text,
        .array => |array| if (array.items.len > 0) {
            return errorMessage(arena, array.items[0]);
        },
        .object => |object| if (object.get("error") orelse object.get("errors") orelse object.get("message")) |inner| {
            return errorMessage(arena, inner);
        },
        else => {},
    }
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

const testing = std.testing;

const test_model: models.Entry = .{
    .name = "model",
    .id = "@cf/model",
    .provider = "fake",
    .levels = .init(.{ .off = "none", .low = "low", .medium = null, .high = "high", .max = "max" }),
    .max_output = 4096,
};

const Recorder = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(provider.ToolCall) = .empty,
    usage: ?provider.Usage = null,
    usage_reports: usize = 0,
    /// Set when the first text arrives.
    abort: ?*Abort = null,

    fn deinit(self: *Recorder) void {
        self.text.deinit(self.gpa);
        self.thinking.deinit(self.gpa);
        for (self.calls.items) |call| call.deinit(self.gpa);
        self.calls.deinit(self.gpa);
    }

    fn sink(self: *Recorder) provider.StreamSink {
        return .{ .ctx = self, .text_delta = onText, .thinking_delta = onThinking, .tool_call = onCall, .usage = onUsage };
    }

    fn onUsage(ctx: *anyopaque, usage: provider.Usage) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.usage = usage;
        self.usage_reports += 1;
    }

    fn onText(ctx: *anyopaque, delta: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(self.gpa, delta) catch unreachable;
        if (self.abort) |abort| {
            abort.set(testing.io);
        }
    }

    fn onThinking(ctx: *anyopaque, delta: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.thinking.appendSlice(self.gpa, delta) catch unreachable;
    }

    fn onCall(ctx: *anyopaque, call: provider.ToolCall) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.calls.append(self.gpa, call.dupe(self.gpa) catch unreachable) catch unreachable;
    }
};

/// Feeds `events` line by line and returns how the reply ended.
fn replay(recorder: *Recorder, events: []const u8) provider.StreamError!provider.Finish {
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    const out = recorder.sink();
    var lines = std.mem.splitScalar(u8, events, '\n');
    while (lines.next()) |text| {
        if (try parser.line(text, out)) {
            break;
        }
    }
    return parser.end(out);
}

test "the body holds the model, the system prompt, each message and the tools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{.{ .id = "call-1", .name = "bash", .args_json = "{\"command\":\"ls\"}" }};
    const messages = [_]provider.Message{
        .{ .user = "list" },
        .{ .assistant = .{ .text = "", .thinking = "list them", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "a.txt" } },
        .{ .assistant = .{ .text = "one file", .tool_calls = &.{} } },
        .{ .event = .{ .source = "bash", .text = "job 1 \"x\" ended" } },
    };
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeBody(&body.writer, .{ .system = "be brief", .messages = &messages, .tools = &tools.definitions, .model = &test_model });

    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{});
    const object = root.object;
    try testing.expectEqualStrings("@cf/model", object.get("model").?.string);
    try testing.expect(object.get("stream").?.bool);
    try testing.expectEqualStrings("none", object.get("reasoning_effort").?.string);
    try testing.expectEqual(@as(i64, 4096), object.get("max_completion_tokens").?.integer);

    const sent = object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 6), sent.len);
    // An event goes as a user message that says where it came from.
    try testing.expectEqualStrings("user", sent[5].object.get("role").?.string);
    try testing.expectEqualStrings("<event source=\"bash\">job 1 \"x\" ended</event>", sent[5].object.get("content").?.string);
    try testing.expectEqualStrings("system", sent[0].object.get("role").?.string);
    try testing.expectEqualStrings("be brief", sent[0].object.get("content").?.string);
    try testing.expectEqualStrings("user", sent[1].object.get("role").?.string);
    try testing.expectEqualStrings("list", sent[1].object.get("content").?.string);

    try testing.expectEqualStrings("assistant", sent[2].object.get("role").?.string);
    try testing.expectEqualStrings("list them", sent[2].object.get("reasoning_content").?.string);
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
    try testing.expect(sent[4].object.get("reasoning_content") == null);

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

test "recorded replies of the other Workers AI models give the same text, calls, thinking and usage" {
    const Case = struct {
        events: []const u8,
        text: []const u8 = "",
        thinking: []const u8 = "",
        calls: []const []const u8 = &.{},
        finish: provider.Finish = .stop,
        usage: provider.Usage,
    };
    const cases = [_]Case{
        .{ .events = @embedFile("testdata/kimi_text.sse"), .text = "pong", .usage = .{ .input = 20, .output = 3 } },
        .{
            .events = @embedFile("testdata/kimi_tools.sse"),
            .calls = &.{ "functions.read:0 read {\"path\": \"a.txt\"}", "functions.read:1 read {\"path\": \"b.txt\"}" },
            .finish = .tool_calls,
            .usage = .{ .input = 80, .output = 31 },
        },
        .{
            .events = @embedFile("testdata/kimi_reasoning.sse"),
            .text = "391",
            .thinking = "The user wants the product of 17 and 23.",
            .usage = .{ .input = 31, .output = 118 },
        },
        // This model sends each thinking delta in two fields. It must arrive once.
        .{ .events = @embedFile("testdata/gpt_oss_text.sse"), .text = "Pong!", .thinking = "Need to respond \"pong\".", .usage = .{ .input = 74, .output = 19 } },
        .{
            .events = @embedFile("testdata/gpt_oss_tools.sse"),
            .thinking = "We need to call read twice.",
            .calls = &.{"chatcmpl-tool-a214dc2132783e0d read {\n  \"path\": \"a.txt\"\n}"},
            .finish = .tool_calls,
            .usage = .{ .input = 147, .output = 35 },
        },
        .{
            .events = @embedFile("testdata/gpt_oss_reasoning.sse"),
            .text = "391",
            .thinking = "The user asks: \"What is 17 * 23? Answer with the number.\"",
            .usage = .{ .input = 86, .output = 80 },
        },
    };
    for (cases) |case| {
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        try testing.expectEqual(case.finish, try replay(&recorder, case.events));
        try testing.expectEqualStrings(case.text, recorder.text.items);
        try testing.expect(std.mem.startsWith(u8, recorder.thinking.items, case.thinking));
        try testing.expectEqual(case.thinking.len == 0, recorder.thinking.items.len == 0);
        try testing.expectEqual(case.calls.len, recorder.calls.items.len);
        for (case.calls, recorder.calls.items) |want, got| {
            var buffer: [256]u8 = undefined;
            try testing.expectEqualStrings(want, try std.fmt.bufPrint(&buffer, "{s} {s} {s}", .{ got.id, got.name, got.args_json }));
        }
        try testing.expectEqual(case.usage, recorder.usage.?);
    }
}

test "each finish reason maps to how the reply ended, and an unknown one is named" {
    const cases = [_]struct { []const u8, provider.Finish }{
        .{ "stop", .stop },
        .{ "length", .length },
        .{ "tool_calls", .tool_calls },
        .{ "content_filter", .filtered },
        .{ "insufficient_system_resource", .other },
    };
    for (cases) |case| {
        var diagnostics: Diagnostics = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var buffer: [128]u8 = undefined;
        const event = try std.fmt.bufPrint(&buffer, "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"{s}\"}}]}}", .{case[0]});

        _ = try parser.line(event, recorder.sink());
        try testing.expectEqual(case[1], try parser.end(recorder.sink()));
        if (case[1] == .other) {
            try testing.expectEqualStrings("finish reason: insufficient_system_resource", diagnostics.message());
        }
    }
}

test "comments, other fields and blank lines are skipped" {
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

fn bodyOf(arena: Allocator, model: *const models.Entry, level: models.Level) !std.json.ObjectMap {
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeBody(&body.writer, .{ .system = "", .messages = &.{}, .tools = &.{}, .model = model, .level = level });
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{})).object;
}

test "the body names each level as the model's provider calls it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entry: models.Entry = .{
        .name = "m",
        .id = "m",
        .provider = "fake",
        .levels = .init(.{ .off = "none", .low = "minimal", .medium = null, .high = "high", .max = "xhigh" }),
        .max_output = 0,
    };
    for (std.enums.values(models.Level)) |level| {
        const wire = entry.levels.get(level) orelse continue;
        try testing.expectEqualStrings(wire, (try bodyOf(arena, &entry, level)).get("reasoning_effort").?.string);
    }
    try testing.expectEqualStrings("max", (try bodyOf(arena, &test_model, .max)).get("reasoning_effort").?.string);
}

test "the body of a model without reasoning or without an output limit leaves the fields out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain: models.Entry = .{ .name = "plain", .id = "plain", .provider = "fake", .max_output = 0 };
    const body = try bodyOf(arena, &plain, .off);
    try testing.expectEqualStrings("plain", body.get("model").?.string);
    try testing.expect(body.get("reasoning_effort") == null);
    try testing.expect(body.get("max_completion_tokens") == null);
}

test "the body asks for usage only when the provider needs to be asked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var quiet: std.Io.Writer.Allocating = .init(arena);
    try writeBody(&quiet.writer, .{ .system = "", .messages = &.{}, .tools = &.{}, .model = &test_model });
    try testing.expect(std.mem.indexOf(u8, quiet.written(), "stream_options") == null);

    var asking = test_model;
    asking.chat_completions.include_usage = true;
    var asked: std.Io.Writer.Allocating = .init(arena);
    try writeBody(&asked.writer, .{ .system = "", .messages = &.{}, .tools = &.{}, .model = &asking });
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, asked.written(), .{});
    try testing.expect(root.object.get("stream_options").?.object.get("include_usage").?.bool);
}

test "each recorded reply reports its usage once" {
    const cases = [_]struct { events: []const u8, input: u64, output: u64 }{
        .{ .events = @embedFile("testdata/workers_ai_text.sse"), .input = 10, .output = 6 },
        .{ .events = @embedFile("testdata/workers_ai_reasoning.sse"), .input = 42, .output = 30 },
        .{ .events = @embedFile("testdata/workers_ai_tools.sse"), .input = 291, .output = 66 },
    };
    for (cases) |case| {
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        _ = try replay(&recorder, case.events);
        try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
        try testing.expectEqual(provider.Usage{ .input = case.input, .output = case.output }, recorder.usage.?);
    }
}

test "a chunk with smaller totals does not replace the usage" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    _ = try replay(&recorder,
        \\data: {"choices":[{"delta":{"content":"a"}}],"usage":{"prompt_tokens":7,"completion_tokens":3}}
        \\data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":0,"completion_tokens":0}}
        \\data: [DONE]
    );
    try testing.expectEqual(provider.Usage{ .input = 7, .output = 3 }, recorder.usage.?);
}

test "usage that arrives in a last chunk without choices is reported" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    const finish = try replay(&recorder,
        \\data: {"choices":[{"delta":{"content":"a"}}],"usage":null}
        \\data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":null}
        \\data: {"choices":[],"usage":{"prompt_tokens":9,"completion_tokens":2,"prompt_tokens_details":null}}
        \\data: [DONE]
    );
    try testing.expectEqual(provider.Finish.stop, finish);
    try testing.expectEqual(provider.Usage{ .input = 9, .output = 2 }, recorder.usage.?);
}

test "cached prompt tokens are reported apart from the other input" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    _ = try replay(&recorder,
        \\data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":5,"prompt_tokens_details":{"cached_tokens":40}}}
        \\data: [DONE]
    );
    try testing.expectEqual(provider.Usage{ .input = 60, .output = 5, .cache_read = 40 }, recorder.usage.?);
}

test "a stream without usage reports none" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    _ = try replay(&recorder,
        \\data: {"choices":[{"delta":{"content":"a"},"finish_reason":"stop"}]}
        \\data: {"choices":[],"usage":{"prompt_tokens":0,"completion_tokens":0}}
        \\data: [DONE]
    );
    try testing.expectEqual(@as(usize, 0), recorder.usage_reports);
}

test "a stream that ends before the reply finished still reports its usage" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectError(error.Provider, replay(&recorder,
        \\data: {"choices":[{"delta":{"content":"a"}}],"usage":{"prompt_tokens":4,"completion_tokens":1}}
    ));
    try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
    try testing.expectEqual(provider.Usage{ .input = 4, .output = 1 }, recorder.usage.?);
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
        var diagnostics: Diagnostics = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        try testing.expectError(error.Provider, parser.line(events, recorder.sink()));
        try testing.expect(diagnostics.message().len > 0);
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
    /// Set once the request arrives.
    abort: ?*Abort = null,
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
        try readRequest(&reader.interface, &self.request);
        if (self.abort) |abort| {
            abort.set(testing.io);
        }
        try reply(connection, self.response);
        if (self.stall) {
            try testing.io.sleep(.fromSeconds(10), .awake);
        }
    }
};

/// Appends one HTTP request with a content-length body to `out`.
fn readRequest(reader: *std.Io.Reader, out: *std.ArrayList(u8)) !void {
    var length: usize = 0;
    while (true) {
        const line = try reader.takeDelimiterInclusive('\n');
        try out.appendSlice(testing.allocator, line);
        if (std.mem.eql(u8, line, "\r\n")) {
            break;
        }
        const name = "content-length:";
        if (std.ascii.startsWithIgnoreCase(line, name)) {
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \r\n"), 10);
        }
    }
    try out.appendSlice(testing.allocator, try reader.take(length));
}

fn reply(connection: std.Io.net.Stream, response: []const u8) !void {
    var write_buffer: [4096]u8 = undefined;
    var writer = connection.writer(testing.io, &write_buffer);
    try writer.interface.writeAll(response);
    try writer.interface.flush();
}

/// Answers the first request, then closes the connection when the next request
/// arrives on it, as a server does with an idle connection. Answers one request
/// on a second connection. Returns how many requests the first connection got.
fn serveStale(server: *std.Io.net.Server, response: []const u8) !usize {
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(testing.allocator);
    var seen: usize = 1;
    {
        const connection = try server.accept(testing.io);
        defer connection.close(testing.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(testing.io, &read_buffer);
        try readRequest(&reader.interface, &request);
        try reply(connection, response);
        if (readRequest(&reader.interface, &request)) {
            seen += 1;
        } else |_| {}
    }
    const connection = try server.accept(testing.io);
    defer connection.close(testing.io);
    var read_buffer: [4096]u8 = undefined;
    var reader = connection.reader(testing.io, &read_buffer);
    try readRequest(&reader.interface, &request);
    try reply(connection, response);
    return seen;
}

const stream_head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n";

/// Streams one request with a user prompt to `url`.
fn ask(recorder: *Recorder, url: []const u8, abort: *Abort, diagnostics: *Diagnostics) provider.StreamError!provider.Finish {
    return askWithin(recorder, .{ .url = url, .token = "secret" }, abort, diagnostics);
}

fn askWithin(recorder: *Recorder, options: Options, abort: *Abort, diagnostics: *Diagnostics) provider.StreamError!provider.Finish {
    var chat = ChatCompletions.init(testing.allocator, testing.io, options) catch unreachable;
    defer chat.deinit();
    const client = chat.asProvider();
    const messages = [_]provider.Message{.{ .user = "hi" }};
    return client.stream(.{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model }, recorder.sink(), abort, diagnostics);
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
    var diagnostics: Diagnostics = .{};

    try testing.expectEqual(provider.Finish.tool_calls, try ask(&recorder, server.url(), &abort, &diagnostics));
    try testing.expectEqualStrings("hi", recorder.text.items);
    try testing.expectEqualStrings("bash", recorder.calls.items[0].name);

    const request = try server.received();
    try testing.expect(std.mem.startsWith(u8, request, "POST /chat HTTP/1.1\r\n"));
    try testing.expect(std.mem.indexOf(u8, request, "\r\nauthorization: Bearer secret\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, request, "\"reasoning_effort\":\"none\",\"max_completion_tokens\":4096,\"messages\":[{\"role\":\"system\",\"content\":\"\"},{\"role\":\"user\",\"content\":\"hi\"}],\"tools\":[]}"));
}

test "a model with a url of its own is asked there" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};

    var chat = try ChatCompletions.init(testing.allocator, testing.io, .{ .url = "http://127.0.0.1:1/unused", .token = null });
    defer chat.deinit();
    var model = test_model;
    model.url = server.url();
    const messages = [_]provider.Message{.{ .user = "hi" }};
    _ = try chat.asProvider().stream(.{ .system = "", .messages = &messages, .tools = &.{}, .model = &model }, recorder.sink(), &abort, &diagnostics);
    try testing.expectEqualStrings("hi", recorder.text.items);
    try testing.expect(std.mem.startsWith(u8, try server.received(), "POST /chat HTTP/1.1\r\n"));
}

test "a request without a token carries no authorization header" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};

    _ = try askWithin(&recorder, .{ .url = server.url(), .token = null }, &abort, &diagnostics);
    try testing.expectEqualStrings("hi", recorder.text.items);
    try testing.expectEqual(null, std.mem.indexOf(u8, try server.received(), "uthorization"));
}

test "the request carries the extra headers" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        \\
        \\data: [DONE]
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};
    const options: Options = .{
        .url = server.url(),
        .token = "secret",
        .headers = &.{ .{ .name = "x-one", .value = "1" }, .{ .name = "x-two", .value = "2" } },
    };

    _ = try askWithin(&recorder, options, &abort, &diagnostics);

    const request = try server.received();
    try testing.expect(std.mem.indexOf(u8, request, "\r\nx-one: 1\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, request, "\r\nx-two: 2\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, request, "\r\naccept: text/event-stream\r\n") != null);
}

test "an error status gives the message from the error body" {
    const body = @embedFile("testdata/workers_ai_error.json");
    var server: TestServer = undefined;
    try server.start(std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\ncontent-length: {d}\r\n\r\n", .{body.len}) ++ body, false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Provider, ask(&recorder, server.url(), &abort, &diagnostics));
    try testing.expect(std.mem.startsWith(u8, diagnostics.message(), "HTTP 400: AiError: No such model: No such model @cf/nope/nope"));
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
    var diagnostics: Diagnostics = .{};

    const started = std.Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Aborted, ask(&recorder, server.url(), &abort, &diagnostics));
    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 2);
    try testing.expectEqualStrings("a", recorder.text.items);
}

test "an aborted stream reports the usage it received" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\data: {"choices":[{"delta":{"content":"a"}}],"usage":{"prompt_tokens":12,"completion_tokens":1}}
        \\
        \\
    , true);
    defer server.deinit();
    var abort: Abort = .{};
    var recorder: Recorder = .{ .gpa = testing.allocator, .abort = &abort };
    defer recorder.deinit();
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Aborted, ask(&recorder, server.url(), &abort, &diagnostics));
    try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
    try testing.expectEqual(provider.Usage{ .input = 12, .output = 1 }, recorder.usage.?);
}

test "a stream that sends nothing for the idle timeout fails with an HTTP error" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\data: {"choices":[{"delta":{"content":"a"}}]}
        \\
        \\
    , true);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};

    const options: Options = .{ .url = server.url(), .token = "secret", .idle_timeout = .fromMilliseconds(100) };
    try testing.expectError(error.Http, askWithin(&recorder, options, &abort, &diagnostics));
    try testing.expectEqualStrings("the server sent nothing for 100ms", diagnostics.message());
}

/// Sends the response head, then an event after each `gap`, then the end of the reply.
fn servePaced(server: *std.Io.net.Server, events: usize, gap: std.Io.Duration) !void {
    const connection = try server.accept(testing.io);
    defer connection.close(testing.io);
    var read_buffer: [4096]u8 = undefined;
    var reader = connection.reader(testing.io, &read_buffer);
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(testing.allocator);
    try readRequest(&reader.interface, &request);
    try reply(connection, stream_head);
    for (0..events) |_| {
        try testing.io.sleep(gap, .awake);
        try reply(connection, "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n");
    }
    try reply(connection, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n");
}

test "a stream that keeps sending runs longer than the idle timeout" {
    var server = try listen();
    defer server.deinit(testing.io);
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    var task = try testing.io.concurrent(servePaced, .{ &server, 6, std.Io.Duration.fromMilliseconds(100) });
    defer task.cancel(testing.io) catch {};
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};

    const options: Options = .{ .url = url, .token = "secret", .idle_timeout = .fromMilliseconds(450) };
    try testing.expectEqual(provider.Finish.stop, try askWithin(&recorder, options, &abort, &diagnostics));
    try testing.expectEqualStrings("aaaaaa", recorder.text.items);
}

test "an abort before the response head ends the request without a retry" {
    var server: TestServer = undefined;
    var abort: Abort = .{};
    try server.start("", true);
    server.abort = &abort;
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var diagnostics: Diagnostics = .{};

    const started = std.Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Aborted, ask(&recorder, server.url(), &abort, &diagnostics));
    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 2);
}

test "a second request reuses the connection and retries once when the server closed it" {
    const events =
        \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const response = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n{x}\r\n", .{events.len}) ++ events ++ "\r\n0\r\n\r\n";
    var server = try listen();
    defer server.deinit(testing.io);
    var task = try testing.io.concurrent(serveStale, .{ &server, response });
    defer _ = task.cancel(testing.io) catch {};
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});

    var chat = try ChatCompletions.init(testing.allocator, testing.io, .{ .url = url, .token = "secret" });
    defer chat.deinit();
    const client = chat.asProvider();
    const messages = [_]provider.Message{.{ .user = "hi" }};
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};
    for (0..2) |_| {
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        try testing.expectEqual(provider.Finish.stop, try client.stream(.{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model }, recorder.sink(), &abort, &diagnostics));
        try testing.expectEqualStrings("hi", recorder.text.items);
    }
    try testing.expectEqual(2, try task.await(testing.io));
}

/// Answers every connection with a response that has an invalid head.
fn serveInvalid(server: *std.Io.net.Server, requests: *usize) !void {
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(testing.allocator);
    while (true) {
        const connection = try server.accept(testing.io);
        defer connection.close(testing.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(testing.io, &read_buffer);
        try readRequest(&reader.interface, &request);
        requests.* += 1;
        try reply(connection, "nonsense\r\n\r\n");
    }
}

test "an invalid response head fails without a retry" {
    var server = try listen();
    defer server.deinit(testing.io);
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    var requests: usize = 0;
    var task = try testing.io.concurrent(serveInvalid, .{ &server, &requests });
    defer task.cancel(testing.io) catch {};

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Http, ask(&recorder, url, &abort, &diagnostics));
    try testing.expectEqual(@as(usize, 1), requests);
}

test "a refused connection is an HTTP error with a detail" {
    var closed = try listen();
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/chat", .{closed.socket.address.getPort()});
    closed.deinit(testing.io);

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Http, ask(&recorder, url, &abort, &diagnostics));
    try testing.expect(diagnostics.message().len > 0);
}

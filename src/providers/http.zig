//! Streams replies over HTTP and server-sent events, in the API shape of each model.

const std = @import("std");
const models = @import("../models.zig");
const provider = @import("../provider.zig");
const Abort = @import("../abort.zig").Abort;
const chat_completions = @import("chat_completions.zig");
const anthropic_messages = @import("anthropic_messages.zig");
const openai_responses = @import("openai_responses.zig");

const Allocator = std.mem.Allocator;
const Diagnostics = provider.Diagnostics;

/// The longest event line the stream may send.
const max_event_bytes = 16 * 1024 * 1024;
/// How much of an error body is kept.
const max_error_bytes = 16 * 1024;

pub const Options = struct {
    /// The endpoint of a model without a url of its own.
    url: []const u8,
    /// Null for a server that takes none.
    token: ?[]const u8,
    /// Where the token goes. Null for the default of each shape.
    credential_header: ?models.CredentialHeader = null,
    /// Sent with every request, after the headers the client sets itself.
    headers: []const std.http.Header = &.{},
    /// How long the server may send nothing before the request fails.
    idle_timeout: std.Io.Duration = .fromSeconds(5 * 60),
};

/// Streams replies over HTTP. The options must outlive the provider.
pub const Http = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    uri: std.Uri,
    client: std.http.Client,

    pub fn init(gpa: Allocator, io: std.Io, options: Options) std.Uri.ParseError!Http {
        return .{ .gpa = gpa, .io = io, .options = options, .uri = try .parse(options.url), .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(self: *Http) void {
        self.client.deinit();
    }

    pub fn asProvider(self: *Http) provider.Provider {
        return .{ .ctx = self, .streamFn = stream };
    }

    fn stream(ctx: *anyopaque, request: provider.Request, out: provider.StreamSink, abort: *Abort, diagnostics: *Diagnostics) provider.StreamError!provider.Finish {
        const self: *Http = @ptrCast(@alignCast(ctx));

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

    fn receive(self: *Http, request: provider.Request, out: provider.StreamSink, diagnostics: *Diagnostics, progress: *Progress) provider.StreamError!provider.Finish {
        return switch (request.model.shape) {
            inline else => |shape| self.receiveAs(Api(shape), request, out, diagnostics, progress),
        };
    }

    fn receiveAs(self: *Http, comptime api: type, request: provider.Request, out: provider.StreamSink, diagnostics: *Diagnostics, progress: *Progress) provider.StreamError!provider.Finish {
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        api.writeBody(&body.writer, request) catch return error.OutOfMemory;
        const uri: std.Uri = if (request.model.url.len > 0)
            std.Uri.parse(request.model.url) catch return diagnostics.fail("the url of {s} is not valid", .{request.model.name})
        else
            self.uri;
        var credential: ?[]const u8 = null;
        defer if (credential) |value| self.gpa.free(value);
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(self.gpa);
        try headers.append(self.gpa, .{ .name = "accept", .value = "text/event-stream" });
        for (api.headers) |header| {
            if (!self.given(header.name)) try headers.append(self.gpa, header);
        }
        if (self.options.token) |token| {
            const placement = self.options.credential_header orelse api.credential_header;
            if (!self.given(placement.name)) {
                credential = if (placement.scheme) |scheme| try std.fmt.allocPrint(self.gpa, "{s} {s}", .{ scheme, token }) else try self.gpa.dupe(u8, token);
                try headers.append(self.gpa, .{ .name = placement.name, .value = credential.? });
            }
        }
        try headers.appendSlice(self.gpa, self.options.headers);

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

        var parser: api.Parser = .init(self.gpa, diagnostics);
        defer parser.deinit();
        // A reply that fails or is aborted part way was billed too.
        defer parser.usage.report(out);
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

    /// Whether the provider gives a header with this name, which replaces the one of the shape.
    fn given(self: *const Http, name: []const u8) bool {
        for (self.options.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
        }
        return false;
    }

    /// Sends the request and reads the response head. On failure, `req` is
    /// freed and its connection is not reused.
    fn send(self: *Http, req: *std.http.Client.Request, response: *std.http.Client.Response, uri: std.Uri, body: []u8, headers: []const std.http.Header) anyerror!void {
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

/// The request body, the stream parser and the credential header of a shape.
fn Api(comptime shape: models.Shape) type {
    return switch (shape) {
        .chat_completions => chat_completions,
        .anthropic_messages => anthropic_messages,
        .openai_responses => openai_responses,
    };
}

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

/// The items of the state array of `assistant`, without its brackets, when
/// `model` gave the state; else empty.
pub fn stateItems(assistant: provider.Assistant, model: *const models.Entry) []const u8 {
    const state = assistant.state orelse return "";
    if (state.shape != model.shape or !model.isNamed(state.model)) return "";
    const array = std.mem.trim(u8, state.json, " \n");
    if (array.len < 2) return "";
    return std.mem.trim(u8, array[1 .. array.len - 1], " \n");
}

/// Writes the parts joined as one JSON string.
pub fn writeString(json: *std.json.Stringify, parts: []const []const u8) std.Io.Writer.Error!void {
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    for (parts) |part| try std.json.Stringify.encodeJsonStringChars(part, .{}, json.writer);
    try json.writer.writeByte('"');
    json.endWriteRaw();
}

/// The usage of one reply, which the sink gets once.
pub const UsageReport = struct {
    counts: provider.Usage = .{},
    reported: bool = false,

    /// Hands the counts to the sink, the first time it is called and only
    /// when the server reported some.
    pub fn report(self: *UsageReport, out: provider.StreamSink) void {
        if (self.reported or self.counts.total() == 0) {
            return;
        }
        self.reported = true;
        out.reportUsage(self.counts);
    }
};

/// Whether `text` is one JSON object. History from another API or a hook may hold any text.
pub fn isObject(text: []const u8) bool {
    var buffer: [512]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var scanner: std.json.Scanner = .initCompleteInput(fixed.allocator(), text);
    defer scanner.deinit();
    if ((scanner.next() catch return false) != .object_begin) return false;
    while (true) {
        if ((scanner.next() catch return false) == .end_of_document) return true;
    }
}

/// The message of an Anthropic or OpenAI `{"error":{"message":...}}`, a Cloudflare
/// `{"errors":[{"message":...}]}` error, or the error as JSON text.
pub fn errorMessage(arena: Allocator, value: std.json.Value) Allocator.Error![]const u8 {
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

/// Feeds `events` to a new parser line by line and returns how the reply ended.
pub fn replay(comptime Parser: type, recorder: *Recorder, events: []const u8) provider.StreamError!provider.Finish {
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

/// The body that the shape `api` writes for `request`, parsed.
pub fn bodyOf(comptime api: type, arena: Allocator, request: provider.Request) !std.json.ObjectMap {
    var body: std.Io.Writer.Allocating = .init(arena);
    try api.writeBody(&body.writer, request);
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{})).object;
}

pub fn expectJson(expected: []const u8, actual: std.json.Value) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.json.Stringify.value(actual, .{}, &writer);
    try testing.expectEqualStrings(expected, writer.buffered());
}

/// Records what a stream sends to its sink.
pub const Recorder = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(provider.ToolCall) = .empty,
    usage: ?provider.Usage = null,
    usage_reports: usize = 0,
    state: ?provider.State = null,
    /// Set when the first text arrives.
    abort: ?*Abort = null,

    pub fn deinit(self: *Recorder) void {
        self.text.deinit(self.gpa);
        self.thinking.deinit(self.gpa);
        for (self.calls.items) |call| call.deinit(self.gpa);
        self.calls.deinit(self.gpa);
        if (self.state) |state| state.deinit(self.gpa);
    }

    pub fn sink(self: *Recorder) provider.StreamSink {
        return .{ .ctx = self, .text_delta = onText, .thinking_delta = onThinking, .tool_call = onCall, .usage = onUsage, .state = onState };
    }

    fn onState(ctx: *anyopaque, state: provider.State) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.state = state.dupe(self.gpa) catch unreachable;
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
    var chat = Http.init(testing.allocator, testing.io, options) catch unreachable;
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

    var chat = try Http.init(testing.allocator, testing.io, .{ .url = "http://127.0.0.1:1/unused", .token = null });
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

test "a model of the Anthropic shape is asked with its API version and the token in x-api-key" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\event: message_delta
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}
        \\
        \\event: message_stop
        \\data: {"type":"message_stop"}
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Abort = .{};
    var diagnostics: Diagnostics = .{};

    var client = try Http.init(testing.allocator, testing.io, .{ .url = server.url(), .token = "secret" });
    defer client.deinit();
    var model = test_model;
    model.shape = .anthropic_messages;
    const messages = [_]provider.Message{.{ .user = "hi" }};
    try testing.expectEqual(provider.Finish.stop, try client.asProvider().stream(.{ .system = "", .messages = &messages, .tools = &.{}, .model = &model }, recorder.sink(), &abort, &diagnostics));
    const request = try server.received();
    try testing.expect(std.mem.indexOf(u8, request, "\r\nx-api-key: secret\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, request, "\r\nanthropic-version: ") != null);
    try testing.expectEqual(null, std.mem.indexOf(u8, request, "uthorization"));
    try testing.expect(std.mem.indexOf(u8, request, "\"max_tokens\":4096") != null);
}

test "a provider header replaces the header of the shape with the same name" {
    var server: TestServer = undefined;
    try server.start(stream_head ++
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}
        \\
        \\data: {"type":"message_stop"}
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
        .headers = &.{ .{ .name = "Anthropic-Version", .value = "2099-01-01" }, .{ .name = "X-API-Key", .value = "other" } },
    };
    var client = try Http.init(testing.allocator, testing.io, options);
    defer client.deinit();
    var model = test_model;
    model.shape = .anthropic_messages;
    const messages = [_]provider.Message{.{ .user = "hi" }};
    _ = try client.asProvider().stream(.{ .system = "", .messages = &messages, .tools = &.{}, .model = &model }, recorder.sink(), &abort, &diagnostics);
    const request = try server.received();
    try testing.expect(std.mem.indexOf(u8, request, "\r\nAnthropic-Version: 2099-01-01\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, request, "\r\nX-API-Key: other\r\n") != null);
    try testing.expectEqual(null, std.mem.indexOf(u8, request, ": 2026-"));
    try testing.expectEqual(null, std.mem.indexOf(u8, request, "secret"));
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

    var chat = try Http.init(testing.allocator, testing.io, .{ .url = url, .token = "secret" });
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

//! JSON-lines wire encoding for core-client IPC (one JSON object per line).
//!
//! Request: `{"id":1,"method":"prompt_send","params":{"agent":"id","text":"text"}}`.
//! Response: method result (`{"id":1,"result":null}` for void methods) or error
//! (`{"id":1,"error":{"code":"refused","message":""}}`).
//! Notification: `{"method":"text_delta","params":"text"}`.
//! Readers ignore unknown fields for forward compatibility.

const std = @import("std");
const Allocator = std.mem.Allocator;

const owned = @import("../base/owned.zig");
const trace = @import("../base/trace.zig");
const helpers = @import("../testing.zig");
const protocol = @import("protocol.zig");
const Message = protocol.Message;
const Request = protocol.Request;
const Result = protocol.Response.Result;

/// A copy of `value` whose slices and maps are owned by `gpa`.
pub fn own(comptime T: type, gpa: Allocator, value: T) Allocator.Error!T {
    return owned.dupe(gpa, value);
}

pub const ReadError = error{
    /// The line is not a message of this protocol.
    Invalid,
    OutOfMemory,
};

/// The longest line that a client and a core accept from each other.
pub const max_line_bytes: usize = 64 << 20;

/// Reads the next line of `in` into `line` and returns it without its line
/// break, or null when `in` has no more lines. Drops a last line that has no
/// line break, because it was cut. Fails with `error.LineTooLong` when the
/// line is longer than `max_bytes`, and leaves the rest of it unread.
pub fn readLine(
    in: *std.Io.Reader,
    line: *std.Io.Writer.Allocating,
    max_bytes: usize,
) error{ ReadFailed, OutOfMemory, LineTooLong }!?[]const u8 {
    line.clearRetainingCapacity();
    _ = in.streamDelimiterLimit(&line.writer, '\n', .limited(max_bytes + 1)) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        error.WriteFailed => return error.OutOfMemory,
        error.StreamTooLong => return error.LineTooLong,
    };
    _ = in.takeByte() catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        error.EndOfStream => return null,
    };
    return line.written();
}

/// Writes one request as one line, without its sender: the channel that the
/// line travels on takes its place.
pub fn writeRequest(writer: *std.Io.Writer, request: Request) std.Io.Writer.Error!void {
    const span = trace.begin("wire.write");
    defer span.end();
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("id");
    try json.write(request.id);
    try json.objectField("method");
    try json.write(@tagName(request.method));
    switch (request.method) {
        inline else => |payload| if (@TypeOf(payload) != void) {
            try json.objectField("params");
            try json.write(payload);
        },
    }
    try json.endObject();
    try writer.writeByte('\n');
}

/// Reads one request from a line without its line break. The caller owns the
/// returned request.
pub fn readRequest(
    gpa: Allocator,
    line: []const u8,
) ReadError!Request {
    const span = trace.begin("wire.read");
    defer span.end();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const envelope = try parse(Envelope, arena, line);
    const id = envelope.id orelse return error.Invalid;
    const tag = std.meta.stringToEnum(
        std.meta.Tag(Request.Method),
        envelope.method orelse return error.Invalid,
    ) orelse return error.Invalid;
    if (tag == .prompt_send and envelope.params == .object and envelope.params.object.contains("images")) {
        return error.Invalid;
    }
    const method: Request.Method = switch (tag) {
        inline else => |known| blk: {
            const Payload = @FieldType(Request.Method, @tagName(known));
            if (Payload == void) break :blk @unionInit(Request.Method, @tagName(known), {});
            if (comptime allDefault(Payload)) {
                if (envelope.params == .null) break :blk @unionInit(Request.Method, @tagName(known), .{});
            }
            break :blk @unionInit(
                Request.Method,
                @tagName(known),
                try owned.dupe(gpa, try fromValue(Payload, arena, envelope.params)),
            );
        },
    };
    return .{ .id = id, .method = method };
}

fn allDefault(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    for (@typeInfo(T).@"struct".field_attrs) |attrs| {
        if (attrs.default_value_ptr == null) return false;
    }
    return true;
}

/// Writes one response or notification as one line.
pub fn writeMessage(writer: *std.Io.Writer, message: Message) std.Io.Writer.Error!void {
    return writeDelivery(writer, .{ .message = message });
}

/// Writes one message as one line. A notification names its subscribed
/// agent in `agent`.
pub fn writeDelivery(writer: *std.Io.Writer, delivery: protocol.Delivery) std.Io.Writer.Error!void {
    const span = trace.begin("wire.write");
    defer span.end();
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    switch (delivery.message) {
        .response => |response| {
            try json.objectField("id");
            try json.write(response.id);
            switch (response.outcome) {
                .result => |result| switch (result) {
                    inline else => |value| {
                        try json.objectField("result");
                        if (@TypeOf(value) == void) try json.write(null) else try json.write(value);
                    },
                },
                .err => |err| {
                    try json.objectField("error");
                    try json.write(.{ .code = @tagName(err.code), .message = err.message });
                },
            }
        },
        inline else => |payload, tag| {
            try json.objectField("method");
            try json.write(@tagName(tag));
            if (delivery.agent) |agent| {
                try json.objectField("agent");
                try json.write(agent);
            }
            if (@TypeOf(payload) != void) {
                try json.objectField("params");
                try json.write(payload);
            }
        },
    }
    try json.endObject();
    try writer.writeByte('\n');
}

/// Method tag of each in-flight request so the reader can decode its
/// response payload.
pub const Methods = struct {
    ctx: ?*anyopaque = null,
    /// The method of the request `id`. Null when no request has that id.
    of: *const fn (ctx: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(Request.Method),
};

/// Reads one response or notification from a line without its line break,
/// as `readDelivery` does, and drops the agent that it is for.
pub fn readMessage(gpa: Allocator, line: []const u8, methods: Methods) ReadError!Message {
    const delivery = try readDelivery(gpa, line, methods);
    if (delivery.agent) |agent| gpa.free(agent);
    return delivery.message;
}

/// Reads one response or notification from a line without its line break,
/// with the agent that it is for. `methods` holds the method of a response's
/// request; a response to no request is invalid. A response whose error or
/// result does not fit its method fails the request with `unreadable`. The
/// caller owns the delivery.
pub fn readDelivery(gpa: Allocator, line: []const u8, methods: Methods) ReadError!protocol.Delivery {
    const span = trace.begin("wire.read");
    defer span.end();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (try readMethodFirst(gpa, arena, line)) |delivery| return delivery;
    const value = try parse(std.json.Value, arena, line);
    if (value != .object) return error.Invalid;
    const envelope = try fromValue(Envelope, arena, value);
    const method = envelope.method orelse {
        const id = envelope.id orelse return error.Invalid;
        const of = methods.of(methods.ctx, id) orelse return error.Invalid;
        const unreadable: protocol.Delivery = .{
            .message = .{ .response = .{ .id = id, .outcome = .{ .err = .{ .code = .unreadable } } } },
        };
        const result_value = value.object.get("result");
        if (value.object.get("error")) |error_value| {
            if (result_value != null) return unreadable;
            const failure = fromValue(
                struct { code: []const u8, message: []const u8 = "" },
                arena,
                error_value,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => return unreadable,
            };
            const code = std.meta.stringToEnum(
                protocol.Response.Error.Code,
                failure.code,
            ) orelse return unreadable;
            return .{ .message = .{
                .response = .{
                    .id = id,
                    .outcome = .{ .err = .{ .code = code, .message = try gpa.dupe(u8, failure.message) } },
                },
            } };
        }
        const given = result_value orelse return unreadable;
        const result: Result = switch (of) {
            inline else => |tag| result: {
                const Value = @FieldType(Result, @tagName(tag));
                if (Value == void) {
                    if (given != .null) return unreadable;
                    break :result @unionInit(Result, @tagName(tag), {});
                }
                const read = fromValue(Value, arena, given) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => return unreadable,
                };
                break :result @unionInit(Result, @tagName(tag), try own(Value, gpa, read));
            },
        };
        return .{ .message = .{ .response = .{ .id = id, .outcome = .{ .result = result } } } };
    };
    const tag = std.meta.stringToEnum(std.meta.Tag(Message), method) orelse return error.Invalid;
    switch (tag) {
        // A response has an id and no method.
        .response => return error.Invalid,
        inline else => |known| {
            const Payload = @FieldType(Message, @tagName(known));
            const agent = if (envelope.agent) |name| try gpa.dupe(u8, name) else null;
            errdefer if (agent) |name| gpa.free(name);
            if (Payload == void) {
                return .{ .agent = agent, .message = @unionInit(Message, @tagName(known), {}) };
            }
            const payload = try fromValue(Payload, arena, envelope.params);
            const message = @unionInit(Message, @tagName(known), try own(Payload, gpa, payload));
            return .{ .agent = agent, .message = message };
        },
    }
}

/// A message with a payload whose line starts with its method, as the core
/// writes it, read straight into its type. Null for a line in another form,
/// which needs the general reader.
fn readMethodFirst(gpa: Allocator, arena: Allocator, line: []const u8) ReadError!?protocol.Delivery {
    const start = "{\"method\":\"";
    if (!std.mem.startsWith(u8, line, start)) return null;
    const end = std.mem.findAnyPos(u8, line, start.len, "\"\\") orelse return null;
    if (line[end] != '"') return null;
    const tag = std.meta.stringToEnum(std.meta.Tag(Message), line[start.len..end]) orelse return null;
    switch (tag) {
        .response => return null,
        inline else => |known| {
            const Payload = @FieldType(Message, @tagName(known));
            if (Payload == void) return null;
            const Line = struct { agent: ?[]const u8 = null, params: Payload };
            const read = std.json.parseFromSliceLeaky(Line, arena, line, parse_options) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else null;
            };
            const agent = if (read.agent) |name| try gpa.dupe(u8, name) else null;
            errdefer if (agent) |name| gpa.free(name);
            const message = @unionInit(Message, @tagName(known), try own(Payload, gpa, read.params));
            return .{ .agent = agent, .message = message };
        },
    }
}

/// The error response to a line that `readRequest` refused, or null when
/// the line holds no request id.
pub fn rejection(gpa: Allocator, line: []const u8) error{OutOfMemory}!?protocol.Response {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const envelope = parse(Envelope, arena_state.allocator(), line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return null,
    };
    const id = envelope.id orelse return null;
    const name = envelope.method orelse "";
    const known = std.meta.stringToEnum(std.meta.Tag(Request.Method), name) != null;
    return .{ .id = id, .outcome = .{ .err = .{ .code = if (known) .invalid else .unsupported } } };
}

const Envelope = struct {
    id: ?protocol.RequestId = null,
    method: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    params: std.json.Value = .null,
};

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

fn parse(comptime T: type, arena: Allocator, text: []const u8) ReadError!T {
    return std.json.parseFromSliceLeaky(T, arena, text, parse_options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

fn fromValue(comptime T: type, arena: Allocator, value: std.json.Value) ReadError!T {
    return std.json.parseFromValueLeaky(T, arena, value, parse_options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

const testing = std.testing;

/// The methods that the requests of the tests have, by their id.
fn testMethodOf(_: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(Request.Method) {
    return switch (id) {
        1, 3, 7, 8 => .attach,
        2 => .prompt_send,
        12, 13 => .sandbox_run,
        17 => .status,
        20, 21 => .action_run,
        22 => .action_options,
        23, 24 => .content_read,
        std.math.maxInt(protocol.RequestId) => .interrupt,
        else => null,
    };
}

const test_methods: Methods = .{ .of = testMethodOf };

fn encodeMessage(arena: Allocator, message: Message) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeMessage(&out.writer, message);
    return out.written();
}

fn encodeRequest(arena: Allocator, request: Request) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeRequest(&out.writer, request);
    return out.written();
}

/// The line without its break, after a check that it is one line.
fn oneLine(encoded: []const u8) ![]const u8 {
    try testing.expect(encoded.len > 0 and encoded[encoded.len - 1] == '\n');
    const line = encoded[0 .. encoded.len - 1];
    try testing.expect(std.mem.findScalar(u8, line, '\n') == null);
    return line;
}

const tricky = "say \"hi\"\n\ttab \\ back, \u{597d} and \u{1F600}";
const tricky_json = "{\"text\":\"say \\\"hi\\\"\\n\\ttab \\\\ back, \u{597d} and \u{1F600}\"}";

test "the rest of a line that is too long stays unread and a last line that was cut is dropped" {
    var in: std.Io.Reader = .fixed("one\n\nlonger\nfour\ncut");
    var line: std.Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    try testing.expectEqualStrings("one", (try readLine(&in, &line, 4)).?);
    try testing.expectEqualStrings("", (try readLine(&in, &line, 4)).?);
    try testing.expectError(error.LineTooLong, readLine(&in, &line, 4));
    _ = try in.discardDelimiterInclusive('\n');
    try testing.expectEqualStrings("four", (try readLine(&in, &line, 4)).?);
    try testing.expectEqual(null, try readLine(&in, &line, 4));
}

test "every message is one line and reads back as the same message" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const block: protocol.Block = .{
        .text = "bash ls\nsecond",
        .runs = &.{
            .{ .start = 0, .len = 4, .style = .{ .bold = true } },
            .{ .start = 4, .len = 10, .style = .{ .italic = true, .role = .removed } },
        },
    };
    const block_bundle: protocol.ui_content.Bundle = .{ .entries = &.{
        .{ .mime = "text/plain", .value = .{ .text = "bash ls\nsecond" } },
        .{ .mime = "application/vnd.jig.segments+json", .value = .{ .segments = block } },
    } };
    const messages = [_]Message{
        .{ .response = .{ .id = 7, .outcome = .{ .result = .{ .attach = .{
            .options = .{ .text = "{\"cursor\":{\"blink\":false}}" },
            .snapshot = .{
                .session = .{ .model = "kimi", .level = .high, .cwd = "/work dir" },
            },
        } } } } },
        .{ .response = .{ .id = 8, .outcome = .{ .result = .{ .attach = .{
            .snapshot = .{
                .session = .{
                    .model = "plain",
                    .level = null,
                    .cwd = "/",
                    .models = &.{
                        .{ .name = "fake/plain" },
                        .{ .name = "fake/wide", .levels = &.{ .off, .high }, .cost = .{ .input = 1.5, .output = 6 } },
                    },
                },
            },
        } } } } },
        .{ .response = .{ .id = 2, .outcome = .{ .result = .prompt_send } } },
        .{ .response = .{ .id = 12, .outcome = .{ .result = .{ .sandbox_run = .{
            .allow = .{
                .path = "/usr/bin/jj",
                .profile = "(version 1)",
                .env = &.{"JJ_EDITOR=vi"},
            },
        } } } } },
        .{ .response = .{ .id = 13, .outcome = .{ .result = .{ .sandbox_run = .{
            .deny = tricky,
        } } } } },
        .{ .response = .{ .id = 17, .outcome = .{ .result = .{ .status = .{
            .session = .{
                .id = "20260102T030405-0123abcd",
                .cwd = "/work dir",
                .preview = tricky,
                .state = .running,
                .activity = tricky,
                .jobs = 2,
            },
        } } } } },
        .{ .response = .{ .id = 20, .outcome = .{ .result = .{ .action_run = .{} } } } },
        .{ .response = .{ .id = 21, .outcome = .{ .result = .{ .action_run = .{ .text = "{\"count\":42}" } } } } },
        .{ .response = .{ .id = 22, .outcome = .{ .result = .{ .action_options = .{
            .options = &.{
                .{ .label = "Alpha" },
                .{ .label = "Beta", .detail = "Second", .value = .{ .text = "{\"id\":2}" } },
            },
            .selected = &.{1},
            .value = "init",
            .placeholder = "Pick one",
        } } } } },
        .{ .response = .{ .id = 23, .outcome = .{ .result = .{ .content_read = .{
            .mime = "image/svg+xml",
            .value = .{ .text = tricky },
            .bytes = 7,
        } } } } },
        .{ .response = .{ .id = 24, .outcome = .{ .result = .{ .content_read = null } } } },
        .{ .response = .{ .id = 3, .outcome = .{ .err = .{ .code = .already_attached } } } },
        .{ .response = .{ .id = 1, .outcome = .{ .err = .{ .code = .busy, .message = tricky } } } },
        .{ .replay_started = .{} },
        .{ .replay_started = .{ .from = 3, .to = 41, .last = 60 } },
        .{ .user_message = .{ .text = tricky, .time = 1_794_000_000_000 } },
        .{ .reply_started = .{ .time = 1_794_000_000_001 } },
        .{ .replay_ended = .{} },
        .{ .replay_ended = .{ .from = 3, .to = 41, .last = 60 } },
        .messages_dropped,
        .{ .response = .{ .id = std.math.maxInt(protocol.RequestId), .outcome = .{ .result = .interrupt } } },
        .{ .text_delta = tricky },
        .{ .text_delta = "" },
        .{ .thinking_delta = "hm" },
        .{ .tool_call = .{
            .call_id = "call-1",
            .name = "bash",
            .icon = "terminal",
            .summary = block,
            .body = &.{.{ .bundle = block_bundle }},
        } },
        .{ .tool_call = .{ .call_id = "", .name = "", .summary = .{} } },
        .{ .tool_started = .{
            .call_id = "call-1",
            .started_ms = 1_794_000_000_123,
            .actions = &.{
                .{ .name = "tool_stop", .label = "stop" },
                .{ .name = "tool_background", .label = "run in background" },
            },
        } },
        .{ .tool_started = .{ .call_id = "call-2", .started_ms = 0, .actions = &.{} } },
        .{ .tool_output = .{ .call_id = "call-1", .text = "line 1\n" } },
        .{ .tool_result = .{
            .call_id = "call-1",
            .is_error = true,
            .summary = .{ .text = "short" },
            .body = &.{.{
                .title = .{ .text = "out" },
                .actions = &.{
                    .{ .name = "rerun", .label = "Rerun", .icon = "refresh", .args = .{ .text = "{\"force\":true}" } },
                },
                .bundle = block_bundle,
            }},
            .time = 1_794_000_000_456,
            .elapsed_ms = 340,
        } },
        .{ .tool_result = .{
            .call_id = "call-2",
            .is_error = false,
            .summary = .{},
            .time = 1_794_000_000_789,
            .elapsed_ms = null,
        } },
        .{ .notice = .{ .kind = .err, .content = .{ .entries = &.{
            .{ .mime = "text/plain", .value = .{ .text = tricky } },
        } } } },
        .{ .notice = .{ .kind = .warning, .content = .{ .entries = &.{
            .{ .mime = "text/plain", .value = .{ .text = "interrupted" } },
        } } } },
        .{ .notice = .{ .kind = .info, .content = .{ .entries = &.{
            .{ .mime = "text/markdown", .value = .{ .text = "Open [Sign in](https://example.com)" } },
            .{ .mime = "text/plain", .value = .{ .text = "Open https://example.com" } },
        } }, .alert = .{ .title = "Sign in", .body = "Open https://example.com" } } },
        .{ .notice = .{ .kind = .info, .alert = .{ .body = "Needs attention" } } },
        .{ .compaction = .{ .tokens_before = 384_000, .tokens_after = 180_000, .elapsed_ms = 194_000 } },
        .{ .compaction = .{ .tokens_before = 384_000, .tokens_after = 180_000, .elapsed_ms = null } },
        .{ .display = .{
            .parts = &.{.{
                .title = .{ .text = "Chart" },
                .bundle = .{ .entries = &.{
                    .{ .mime = protocol.ui_content.mime_html, .value = .{ .text = "<h1>Hi</h1>" } },
                    .{ .mime = protocol.ui_content.mime_plain, .value = .{ .text = "Chart" } },
                } },
            }},
            .time = 1_794_000_000_999,
        } },
        .{ .surface_updated = .{
            .id = "walkthrough",
            .agent = "s/1",
            .title = "src/core/Loop.zig",
            .parts = &.{.{
                .title = .{ .text = "src/core/Loop.zig" },
                .file = .{
                    .path = "/repo/src/core/Loop.zig",
                    .start = 10,
                    .highlights = &.{
                        .{ .start = 11, .end = 12, .note = "Drain loop" },
                        .{ .start = 14 },
                    },
                },
                .bundle = .{ .entries = &.{
                    .{ .mime = protocol.ui_content.mime_plain, .value = .{ .text = "const a = 1;\nconst b = 2;\n" } },
                } },
                .parts = &.{.{
                    .id = "note",
                    .title = .{ .text = "Note" },
                    .bundle = .{ .entries = &.{
                        .{ .mime = protocol.ui_content.mime_plain, .value = .{ .text = "nested detail" } },
                    } },
                }},
            }},
            .data = .{ .text = "{\"count\":2}" },
            .actions = &.{"refresh"},
            .version = 3,
            .updated_ms = 1_794_000_001_000,
            .open = true,
        } },
        .{ .surface_removed = "walkthrough" },
        .{ .session_updated = .{ .cwd = "/work dir" } },
        .{ .session_updated = .{ .cwd = "/" } },
        .{ .selection = .{ .agent = "20260102T030405-0123abcd", .model = "kimi", .level = .off } },
        .{ .selection = .{ .agent = "call-1/call-2", .model = "plain", .level = null } },
        .{
            .actions = &.{
                .{ .name = "tool_stop", .label = "stop" },
                .{ .name = "interrupt", .label = "interrupt", .description = tricky },
                .{ .name = "hidden.act", .label = "", .source = .extension, .hidden = true },
            },
        },
        .{ .actions = &.{} },
        .{ .dialog_opened = .{ .id = 4, .questions = &.{.{ .text = block, .options = &.{.{ .label = "Yes" }} }} } },
        .{ .dialog_opened = .{ .id = 5, .questions = &.{
            .{
                .header = "Model",
                .options = &.{ .{ .label = "a", .detail = "1" }, .{ .label = tricky } },
                .multiple = true,
                .selected = &.{ 0, 1 },
            },
            .{ .options = &.{.{ .label = "Name", .input = .{ .value = "x", .placeholder = tricky } }} },
        } } },
        .{ .dialog_closed = 4 },
        .{ .agent_started = .{ .agent = .{
            .id = "s/2",
            .parent = "s/1",
            .call_id = "s/1/b",
            .name = "reviewer",
            .title = tricky,
            .cwd = tricky,
        } } },
        .{ .agent_started = .{
            .agent = .{ .id = "s/1", .parent = "s", .call_id = "a", .name = "default", .title = "", .cwd = "/w" },
        } },
        .{ .agent_updated = .{
            .agent = .{ .id = "s", .parent = "", .call_id = "", .name = "default", .title = tricky, .cwd = "/w" },
        } },
        .{ .agent_updated = .{
            .agent = .{ .id = "s", .parent = "", .call_id = "", .name = "default", .title = "", .cwd = "/w" },
            .state = .{
                .started_ms = 1_700_000_000_000,
                .activity = .{ .text = tricky, .progress = 40 },
                .retry = .{
                    .attempt = 2,
                    .max_attempts = 3,
                    .next_attempt_ms = 1_700_000_005_000,
                    .reason = tricky,
                    .compaction = true,
                },
                .calls = 3,
                .active_ms = 1_700_000_000_000,
            },
        } },
        .{ .agent_updated = .{
            .agent = .{ .id = "s/1", .parent = "s", .call_id = "a", .name = "default", .title = "", .cwd = "/w" },
            .state = .{ .ended = .{ .reason = .failed, .time = 1_700_000_002_000, .@"error" = tricky } },
        } },
        .{ .job_started = .{
            .id = "s/1",
            .agent = "s",
            .call_id = "c1",
            .tool = "bash",
            .summary = "zig build test",
            .progress = "compiling 3/10",
            .display = .{ .text = "zig build test · compiling 3/10" },
            .started_ms = 1_700_000_000_000,
        } },
        .{ .tool_progress = .{
            .call_id = "c1",
            .text = "compiling 4/10",
            .display = .{ .text = "compiling 4/10" },
        } },
        .{ .job_ended = .{
            .id = "s/1",
            .status = .completed,
            .result = &.{.{
                .bundle = .{ .entries = &.{
                    .{ .mime = "text/plain", .value = .{ .text = "ok" } },
                    .{ .mime = "text/markdown", .value = .{ .text = "**ok**" } },
                } },
            }},
            .ended_ms = 1_700_000_002_000,
        } },
        .{ .job_removed = "s/1" },
        .{ .agent_removed = "20260102T030405-0123abcd/1" },
        .{ .stream_discarded = .{ .text = 12, .thinking = 7, .calls = &.{"call-1"} } },
        .{ .reply_finished = .{ .id = 4 } },
        .{ .reply_finished = .{} },
        .{ .reply = .{ .id = 4, .time = 1767225600000, .thinking = "hm", .text = "done" } },
        .{ .user_message = .{ .id = 7, .queue_ref = 0, .time = -1 } },
        .{ .user_message = .{ .queue_ref = 4_294_967_295, .time = 0 } },
        .{ .user_message = .{ .queue_ref = 1, .queued = true, .text = "queued follow-up" } },
        .{ .user_message = .{
            .queue_ref = 2,
            .queued = true,
            .text = "x",
            .occurrences = &.{.{ .range = null, .payload = 0 }},
            .payloads = &.{.{ .image = .{ .media_type = "image/png", .data = "aGk=" } }},
        } },
        .{ .user_message = .{
            .queue_ref = 3,
            .queued = true,
            .text = "é @x [p]",
            .occurrences = &.{
                .{ .range = .{ .start = 3, .end = 5 }, .payload = 0, .value = "@x" },
                .{ .range = .{ .start = 6, .end = 9 }, .payload = 1 },
            },
            .payloads = &.{
                .{ .reference = .{
                    .provider = "file",
                    .value = "x",
                    .display = "@x",
                    .content = .{ .text = "const x = 1;" },
                    .mime = "text/plain",
                    .icon = "file",
                    .summary = .{ .text = "1 line" },
                    .body = &.{.{ .bundle = block_bundle }},
                    .file = .{ .path = "/w/x", .start = 1 },
                    .path_only = false,
                } },
                .{ .paste = "big paste" },
            },
        } },
        .{ .post = .{ .queue_ref = 3, .queued = true, .name = "bg.ended", .text = "done", .origin = .extension } },
        .{ .post = .{ .id = 9, .queue_ref = 3, .time = 5 } },
        .{ .post = .{ .name = "job_end", .text = "job 1 ended", .origin = .jig, .time = 5 } },
        .{ .post = .{ .text = "check this", .origin = .agent, .from_agent = "s", .time = 6 } },
        .{ .models = &.{.{ .name = "fake/kimi", .levels = &.{ .low, .high } }} },
        .{ .vars = .{ .text = "{\"branch\":\"main\"}" } },
        .{ .agent_vars = .{ .text = "{\"elapsed\":\"5s\"}" } },
        .{ .prompts_returned = .{ .queue_refs = &.{ 1, 2 }, .text = "one\n\ntwo" } },
        .{ .prompts_returned = .{
            .queue_refs = &.{3},
            .text = "é @x",
            .attachments = &.{
                .{
                    .range = .{ .start = 3, .end = 5 },
                    .kind = .{ .reference = .{ .provider = "file", .value = "x" } },
                },
                .{ .range = null, .kind = .{ .image = .{ .media_type = "image/png", .data = "aGk=" } } },
            },
        } },
        .{ .attachment_providers = &.{
            .{
                .name = "task",
                .prefix = "#",
                .description = "Tasks",
                .icon = "file",
                .can_complete = true,
                .can_resolve = true,
            },
        } },
        .{ .ui_options = .{ .text = "{\"theme\":\"day\"}" } },
        .{ .restart_pending = .{ .waiting = "end of step" } },
        .{ .restart_pending = .none },
        .{ .restart_pending = .{ .forcing = "tool" } },
        .restarting,
        .{ .action_run = .{ .id = 3, .name = "open_editor", .args = .{ .text = "{\"path\":\"init.lua\"}" } } },
        .{ .action_cancel = 4_294_967_295 },
    };
    const MessageTag = std.meta.Tag(Message);
    var seen_messages: std.EnumSet(MessageTag) = .empty;
    for (messages) |message| {
        seen_messages.insert(std.meta.activeTag(message));
        const line = try oneLine(try encodeMessage(arena, message));
        const read = try readMessage(testing.allocator, line, test_methods);
        defer read.deinit(testing.allocator);
        try testing.expectEqualDeep(message, read);
    }

    var session: protocol.Used = .{};
    try session.map.put(arena, "fake/kimi", .{ .input = 5_000_000_000, .output = 6 });
    try session.map.put(arena, tricky, .{ .cache_read = 7 });
    const usage: Message = .{ .usage = .{
        .model = "fake/kimi",
        .request = .{ .input = 1, .output = 2, .cache_read = 3, .cache_write = 4 },
        .session = session,
        .context_tokens = 10,
        .context_window = 1_048_576,
    } };
    seen_messages.insert(.usage);
    try testing.expectEqual(std.EnumSet(MessageTag).full, seen_messages);
    const line = try oneLine(try encodeMessage(arena, usage));
    const read = try readMessage(testing.allocator, line, test_methods);
    defer read.deinit(testing.allocator);
    try testing.expectEqualStrings("fake/kimi", read.usage.model);
    try testing.expectEqual(usage.usage.request, read.usage.request);
    try testing.expectEqual(@as(u32, 1_048_576), read.usage.context_window);
    try testing.expectEqual(2, read.usage.session.map.count());
    try testing.expectEqualStrings(tricky, read.usage.session.map.keys()[1]);
    try testing.expectEqualSlices(protocol.Usage, session.map.values(), read.usage.session.map.values());
    try testing.checkAllAllocationFailures(testing.allocator, readAndFree, .{line});
}

test "options and action arguments are JSON values on the wire" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const attach = try oneLine(try encodeRequest(arena, .{ .id = 1, .method = .{ .attach = .{
        .version = 1,
        .options = .{ .text = "{\"a\":[1]}" },
    } } }));
    try testing.expect(std.mem.find(u8, attach, "\"options\":{\"a\":[1]}") != null);
    const action = try oneLine(try encodeRequest(arena, .{ .id = 2, .method = .{
        .action_run = .{ .agent = "s", .name = "compact", .args = .{ .text = "{\"instructions\":\"short\"}" } },
    } }));
    try testing.expect(std.mem.find(u8, action, "\"args\":{\"instructions\":\"short\"}") != null);
    const attached = try oneLine(try encodeMessage(arena, .{ .response = .{
        .id = 1,
        .outcome = .{
            .result = .{
                .attach = .{
                    .options = .{ .text = "{\"a\":[1]}" },
                    .snapshot = .{ .session = .{ .model = "", .cwd = "/" } },
                },
            },
        },
    } }));
    try testing.expect(std.mem.find(u8, attached, "\"options\":{\"a\":[1]}") != null);

    const read = try readRequest(
        testing.allocator,
        "{\"id\":3,\"method\":\"attach\",\"params\":{\"version\":1,\"options\":{\"a\":[1]}}}",
    );
    defer read.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"a\":[1]}", read.method.attach.options.text);
}

test "an action result can be null but cannot also be an error" {
    const request = try readRequest(testing.allocator,
        \\{"id":1,"method":"action_reply","params":{"id":2,"outcome":{"result":null}}}
    );
    defer request.deinit(testing.allocator);
    try testing.expect(request.method.action_reply.outcome.? == .result);
    try testing.expectError(error.Invalid, readRequest(testing.allocator,
        \\{"id":1,"method":"action_reply","params":{"id":2,"outcome":{"result":null,"error":"failed"}}}
    ));
}

test "legacy prompt_send images field is rejected" {
    const legacy = "{\"id\":1,\"method\":\"prompt_send\",\"params\":{\"agent\":\"s\",\"text\":\"hi\"," ++
        "\"images\":[{\"media_type\":\"image/png\",\"data\":\"aGk=\"}]}}";
    try testing.expectError(error.Invalid, readRequest(testing.allocator, legacy));
}

test "every request is one line and reads back as the same request" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const requests = [_]Request{
        .{ .id = 0, .method = .{ .attach = .{
            .version = 41,
            .name = "tui",
            .options = .{ .text = tricky_json },
            .actions = &.{
                "suspend", tricky, "page_up",
            },
            .accept = &.{ "text/x-lua", "text/x-diff" },
        } } },
        .{ .id = 9, .method = .{ .restart = .{} } },
        .{ .id = 17, .method = .{ .restart = .{ .mode = .force } } },
        .{ .id = 18, .method = .{ .restart = .{ .mode = .cancel } } },
        .{ .id = 16, .method = .stop },
        .{ .id = 1, .method = .detach },
        .{ .id = 2, .method = .{ .prompt_send = .{ .agent = "20260102T030405-0123abcd", .text = tricky } } },
        .{ .id = 3, .method = .{ .prompt_send = .{ .agent = "", .text = "", .interrupt = true } } },
        .{ .id = 3, .method = .{ .post = .{
            .agents = &.{ "20260102T030405-0123abcd", "20260102T030405-0123abcd/1" },
            .name = "watcher.changed",
            .text = tricky,
            .data = .{ .text = "{\"ok\":true}" },
            .visibility = .agent,
            .delivery = .interrupt,
        } } },
        .{ .id = 3, .method = .{ .prompt_send = .{
            .agent = "s",
            .text = "see",
            .attachments = &.{
                .{ .range = null, .kind = .{ .image = .{ .media_type = "image/png", .data = "aGk=" } } },
                .{ .range = .{ .start = 0, .end = 3 }, .kind = .{ .paste = "pasted" } },
            },
        } } },
        .{ .id = 4, .method = .{ .interrupt = "call-1/b" } },
        .{ .id = 5, .method = .{ .agent_update = .{ .agent = "call-1", .model = "kimi-k2.6" } } },
        .{ .id = 5, .method = .{ .subscribe = .{ .agent = "20260102T030405-0123abcd" } } },
        .{ .id = 5, .method = .{ .subscribe = .{ .events = &.{ .notice, .dialog_opened }, .stream = false } } },
        .{ .id = 5, .method = .{ .unsubscribe = "" } },
        .{ .id = 5, .method = .{ .unsubscribe = null } },
        .{ .id = 6, .method = .{ .replay = .{ .agent = "20260102T030405-0123abcd" } } },
        .{ .id = 7, .method = .{ .replay = .{
            .agent = "20260102T030405-0123abcd",
            .from = 70,
            .to = 120,
            .limit = 50,
        } } },
        .{ .id = 7, .method = .{ .search = .{} } },
        .{ .id = 7, .method = .{ .search = .{
            .agent = "20260102T030405-0123abcd",
            .kinds = &.{ .tool_call, .tool_result },
            .text = tricky,
            .tool = "bash",
            .since = 1,
            .until = 2,
            .limit = 5,
            .before = "0:3.1",
        } } },
        .{ .id = 15, .method = .{ .agent_update = .{ .agent = "", .level = .high } } },
        .{ .id = 23, .method = .{ .agent_update = .{ .agent = "20260102T030405-0123abcd", .title = tricky } } },
        .{
            .id = 20,
            .method = .{ .action_run = .{
                .agent = "20260102T030405-0123abcd/0",
                .name = "compact",
                .args = .{ .text = "{\"instructions\":\"short\"}" },
            } },
        },
        .{
            .id = 26,
            .method = .{ .action_options = .{
                .agent = "20260102T030405-0123abcd/0",
                .name = "deploy",
                .param = "env",
                .args = .{ .text = "{\"region\":\"us\"}" },
            } },
        },
        .{ .id = 27, .method = .{ .content_read = .{ .id = tricky, .options = .{ .text = "{\"dark\":true}" } } } },
        .{ .id = 8, .method = .{ .dialog_reply = .{ .id = 4, .answer = .{ .chosen = &.{&.{.{ .index = 0 }}} } } } },
        .{ .id = 10, .method = .{ .dialog_reply = .{ .id = 5, .answer = .{ .chosen = &.{
            &.{ .{ .index = 0 }, .{ .index = 1 } },
            &.{.{ .index = 0, .text = tricky }},
        } } } } },
        .{ .id = 13, .method = .{ .dialog_reply = .{ .id = 7, .answer = .cancel } } },
        .{ .id = 14, .method = .{ .action_reply = .{ .id = 3, .outcome = .{
            .result = .{ .text = "{\"line\":4}" },
        } } } },
        .{ .id = 16, .method = .{ .action_reply = .{ .id = 4, .outcome = .{ .@"error" = tricky } } } },
        .{ .id = 17, .method = .{ .action_reply = .{ .id = 5 } } },
        .{
            .id = 11,
            .method = .{ .sandbox_run = .{ .command = "jj", .args = &.{ "log", tricky }, .cwd = "/work dir" } },
        },
        .{ .id = 21, .method = .{ .agent_update = .{ .agent = "s", .cwd = "../work dir" } } },
        .{ .id = 22, .method = .{ .status = .{} } },
        .{ .id = 24, .method = .{ .status = .{ .agent = "20260102T030405-0123abcd" } } },
        .{ .id = 23, .method = .{ .job_stop = "s/1" } },
        .{ .id = 25, .method = .{ .surface_remove = "walkthrough" } },
        .{ .id = 26, .method = .{ .surface_view = .{
            .surface = "nvim",
            .views = &.{
                .{ .cols = 118, .rows = 68 },
                .{ .cols = 80, .rows = 40, .width = 640, .height = 720 },
            },
        } } },
        .{ .id = 27, .method = .{ .surface_view = .{ .surface = "nvim", .views = &.{} } } },
        .{ .id = std.math.maxInt(protocol.RequestId), .method = .{ .interrupt = "" } },
    };
    const MethodTag = std.meta.Tag(Request.Method);
    var seen: std.EnumSet(MethodTag) = .empty;
    for (requests) |request| {
        seen.insert(std.meta.activeTag(request.method));
        const line = try oneLine(try encodeRequest(arena, request));
        const read = try readRequest(testing.allocator, line);
        defer read.deinit(testing.allocator);
        try testing.expectEqualDeep(request, read);
    }
    try testing.expectEqual(std.EnumSet(MethodTag).full, seen);
}

test "the lines have the documented form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "{\"id\":1,\"method\":\"prompt_send\",\"params\":{\"agent\":\"s\"," ++
            "\"text\":\"hi\",\"attachments\":[],\"audio\":null,\"medium\":\"text\",\"interrupt\":false}}\n",
        try encodeRequest(arena, .{ .id = 1, .method = .{ .prompt_send = .{ .agent = "s", .text = "hi" } } }),
    );
    try testing.expectEqualStrings(
        "{\"id\":1,\"method\":\"agent_update\",\"params\":{\"agent\":\"s\"," ++
            "\"model\":null,\"level\":null,\"title\":\"hi\",\"cwd\":null}}\n",
        try encodeRequest(arena, .{ .id = 1, .method = .{ .agent_update = .{ .agent = "s", .title = "hi" } } }),
    );
    try testing.expectEqualStrings(
        "{\"id\":2,\"method\":\"interrupt\",\"params\":\"a\"}\n",
        try encodeRequest(arena, .{ .id = 2, .method = .{ .interrupt = "a" } }),
    );
    try testing.expectEqualStrings(
        "{\"id\":1,\"result\":null}\n",
        try encodeMessage(arena, .{ .response = .{ .id = 1, .outcome = .{ .result = .prompt_send } } }),
    );
    try testing.expectEqualStrings(
        "{\"id\":2,\"error\":{\"code\":\"refused\",\"message\":\"\"}}\n",
        try encodeMessage(arena, .{ .response = .{ .id = 2, .outcome = .{ .err = .{ .code = .refused } } } }),
    );
    try testing.expectEqualStrings(
        "{\"method\":\"text_delta\",\"params\":\"hi\"}\n",
        try encodeMessage(arena, .{ .text_delta = "hi" }),
    );
    try testing.expectEqualStrings(
        "{\"method\":\"replay_ended\",\"params\":{\"from\":null,\"to\":null,\"last\":null}}\n",
        try encodeMessage(arena, .{ .replay_ended = .{} }),
    );
    try testing.expectEqualStrings(
        "{\"method\":\"replay_ended\",\"params\":{\"from\":3,\"to\":41,\"last\":60}}\n",
        try encodeMessage(arena, .{ .replay_ended = .{ .from = 3, .to = 41, .last = 60 } }),
    );
}

test "a message reads back with the agent it is for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    try writeDelivery(&out.writer, .{ .agent = "s/2", .message = .{ .text_delta = "hi" } });
    const written = try readDelivery(testing.allocator, try oneLine(out.written()), test_methods);
    defer written.deinit(testing.allocator);
    try testing.expectEqualStrings("s/2", written.agent.?);
    try testing.expectEqualStrings("hi", written.message.text_delta);

    const reordered = try readDelivery(
        testing.allocator,
        "{\"params\":{\"queue_ref\":3,\"text\":\"x\"},\"agent\":\"s/3\",\"method\":\"user_message\"}",
        test_methods,
    );
    defer reordered.deinit(testing.allocator);
    try testing.expectEqualStrings("s/3", reordered.agent.?);
    try testing.expectEqualStrings("x", reordered.message.user_message.text.?);

    const plain = try readDelivery(testing.allocator, "{\"method\":\"messages_dropped\"}", test_methods);
    defer plain.deinit(testing.allocator);
    try testing.expectEqual(null, plain.agent);
    try testing.expectEqual(.messages_dropped, std.meta.activeTag(plain.message));
}

test "a field that the reader does not know is ignored" {
    const message = try readMessage(
        testing.allocator,
        \\{"method":"notice","later":[1,2],"params":{"kind":"info","content":{"text/plain":"hi"},"color":"blue"}}
    ,
        test_methods,
    );
    defer message.deinit(testing.allocator);
    try testing.expectEqualStrings("hi", message.notice.text());

    const reordered = try readMessage(
        testing.allocator,
        \\{"params":{"kind":"info","content":{"text/plain":"yo"}},"method":"notice"}
    ,
        test_methods,
    );
    defer reordered.deinit(testing.allocator);
    try testing.expectEqualStrings("yo", reordered.notice.text());

    const response = try readMessage(
        testing.allocator,
        \\{"id":3,"result":{"snapshot":{"session":{"model":"m","level":null,"cwd":"/","theme":"dark"}}},"took_ms":4}
    ,
        test_methods,
    );
    defer response.deinit(testing.allocator);
    try testing.expectEqualStrings("m", response.response.outcome.result.attach.snapshot.session.model);

    const request = try readRequest(
        testing.allocator,
        \\{"id":3,"method":"attach","params":{"version":1,"color":"blue"},"trace":true}
        ,
    );
    defer request.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), request.method.attach.version);
}

test "a line that is not a message is invalid and leaks nothing" {
    const bad_messages = [_][]const u8{
        "",
        "not json",
        "[]",
        "{}",
        "{\"method\":\"nope\"}",
        "{\"method\":\"response\"}",
        "{\"method\":\"text_delta\"}",
        "{\"method\":\"text_delta\",\"params\":5}",
        "{\"method\":\"notice\",\"params\":{\"kind\":\"loud\",\"text\":\"hi\"}}",
        "{\"method\":\"tool_call\",\"params\":{\"id\":\"a\"}}",
        "{\"id\":-1,\"result\":null}",
        "{\"id\":99,\"result\":null}",
        "{\"id\":99,\"error\":{\"code\":\"busy\"}}",
        "{\"method\":\"text_delta\",\"params\":\"cut",
    };
    for (bad_messages) |line| {
        try testing.expectError(error.Invalid, readMessage(testing.allocator, line, test_methods));
    }

    const bad_requests = [_][]const u8{
        "",
        "{}",
        "{\"method\":\"interrupt\"}",
        "{\"id\":1}",
        "{\"id\":1,\"method\":\"nope\"}",
        "{\"id\":1,\"method\":\"prompt_send\"}",
        "{\"id\":1,\"method\":\"prompt_send\",\"params\":{}}",
        "{\"id\":1,\"method\":\"attach\"}",
        "{\"id\":1,\"method\":\"attach\",\"params\":{}}",
    };
    for (bad_requests) |line| {
        try testing.expectError(error.Invalid, readRequest(testing.allocator, line));
    }
}

fn readAndFree(gpa: Allocator, line: []const u8) !void {
    const message = try readMessage(gpa, line, test_methods);
    message.deinit(gpa);
}

test "subscribe without params selects every agent and event, and an unknown event is invalid" {
    const all = try readRequest(testing.allocator, "{\"id\":1,\"method\":\"subscribe\"}");
    defer all.deinit(testing.allocator);
    try testing.expectEqual(null, all.method.subscribe.agent);
    try testing.expectEqual(null, all.method.subscribe.events);
    for ([_][]const u8{ "notices", "response", "replay_started" }) |name| {
        const line = try testing.allocator.print(
            "{{\"id\":1,\"method\":\"subscribe\",\"params\":{{\"events\":[\"{s}\"]}}}}",
            .{name},
        );
        defer testing.allocator.free(line);
        try testing.expectError(error.Invalid, readRequest(testing.allocator, line));
    }
}

test "a failed allocation while a message is read leaks nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const block: protocol.Block = .{ .text = "ab", .runs = &.{.{ .start = 0, .len = 2, .style = .{} }} };
    const body = [_]protocol.Part{.{
        .bundle = .{ .entries = &.{
            .{ .mime = "text/plain", .value = .{ .text = "ab" } },
            .{ .mime = "application/vnd.jig.segments+json", .value = .{ .segments = block } },
        } },
    }};
    const messages = [_]Message{
        .{ .tool_result = .{ .call_id = "call-1", .is_error = false, .summary = block, .body = &body, .time = 0 } },
        .{
            .response = .{
                .id = 1,
                .outcome = .{ .result = .{ .attach = .{
                    .snapshot = .{ .session = .{ .model = "m", .level = .low, .cwd = "/w" } },
                } } },
            },
        },
        .{
            .response = .{
                .id = 12,
                .outcome = .{ .result = .{ .sandbox_run = .{ .allow = .{
                    .path = "/p",
                    .env = &.{"A=b"},
                } } } },
            },
        },
        .{ .response = .{ .id = 2, .outcome = .{ .err = .{ .code = .busy, .message = "later" } } } },
    };
    for (messages) |message| {
        const line = try oneLine(try encodeMessage(arena, message));
        try testing.checkAllAllocationFailures(testing.allocator, readAndFree, .{line});
    }
}

/// The methods of requests that wait, by their id. A response takes its
/// request away.
const Waiting = struct {
    methods: [11]?std.meta.Tag(
        Request.Method,
    ) = .{
        .prompt_send, .attach, .interrupt, .restart,     .restart,     .prompt_send,
        .prompt_send, .attach, .restart,   .prompt_send, .prompt_send,
    },

    fn of(ctx: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(Request.Method) {
        const self: *Waiting = @ptrCast(@alignCast(ctx.?));
        if (id >= self.methods.len) return null;
        defer self.methods[id] = null;
        return self.methods[id];
    }
};

test "wire response settles request once and fails on unreadable result" {
    var waiting: Waiting = .{};
    const waiting_methods = waiting.methods;
    const methods: Methods = .{ .ctx = &waiting, .of = Waiting.of };
    const lines = [_][]const u8{
        "{\"id\":0,\"error\":{\"code\":\"busy\"}}",
        "{\"id\":1,\"result\":{\"model\":\"m\"}}",
        "{\"id\":2}",
        "{\"id\":3,\"result\":true}",
        "{\"id\":4,\"result\":{\"pending\":\"end of step\"}}",
        "{\"id\":5,\"error\":{\"code\":\"loud\"}}",
        "{\"id\":6,\"error\":{\"message\":\"no code\"}}",
        "{\"id\":7,\"result\":{\"model\":\"m\",\"cwd\":\"/\"},\"error\":{\"code\":\"busy\"}}",
        "{\"id\":8,\"error\":null}",
        "{\"id\":9,\"result\":null}",
        "{\"id\":10,\"result\":null,\"error\":null}",
    };
    const codes = [_]?protocol.Response.Error.Code{
        .busy,
        .unreadable,
        .unreadable,
        .unreadable,
        null,
        .unreadable,
        .unreadable,
        .unreadable,
        .unreadable,
        null,
        .unreadable,
    };
    for (lines, codes, 0..) |line, code, id| {
        const message = try readMessage(testing.allocator, line, methods);
        defer message.deinit(testing.allocator);
        try testing.expectEqual(id, message.response.id);
        if (code) |expected| {
            try testing.expectEqual(expected, message.response.outcome.err.code);
        } else {
            try testing.expect(message.response.outcome == .result);
            if (id == 4) try testing.expectEqualStrings("end of step", message.response.outcome.result.restart.pending);
            try testing.expectEqual(waiting_methods[id].?, std.meta.activeTag(message.response.outcome.result));
        }
    }
    for (lines) |line| try testing.expectError(error.Invalid, readMessage(testing.allocator, line, methods));
}

test "a line that nests too deeply is refused and gets an error response" {
    for ([_]u32{ 100, 257, 20_000 }) |depth| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(testing.allocator);
        try line.appendSlice(testing.allocator,
            \\{"id":14,"method":"action_reply","params":{"id":3,"outcome":{"result":
        );
        try line.appendNTimes(testing.allocator, '[', depth);
        try line.appendNTimes(testing.allocator, ']', depth);
        try line.appendSlice(testing.allocator, "}}}");
        if (depth <= protocol.Json.depth_max) {
            const request = try readRequest(testing.allocator, line.items);
            request.deinit(testing.allocator);
            continue;
        }
        try testing.expectError(error.Invalid, readRequest(testing.allocator, line.items));
        const response = (try rejection(testing.allocator, line.items)).?;
        try testing.expectEqual(14, response.id);
        try testing.expectEqual(.invalid, response.outcome.err.code);
    }
}

test "a message with a value that nests too deeply is refused" {
    const nested = @as([300]u8, @splat('[')) ++ @as([300]u8, @splat(']'));
    const lines = [_][]const u8{
        "{\"method\":\"vars\",\"params\":" ++ nested ++ "}",
        "{\"params\":" ++ nested ++ ",\"method\":\"vars\"}",
        "{\"method\":\"notice\",\"params\":{\"kind\":\"info\",\"content\":{\"application/json\":" ++ nested ++ "}}}",
    };
    for (lines) |line| {
        try testing.expectError(error.Invalid, readMessage(testing.allocator, line, test_methods));
    }
}

fn readNested(arena: Allocator, text: []const u8) anyerror!void {
    const start = "{\"id\":14,\"method\":\"action_reply\",\"params\":{\"id\":3,\"outcome\":{\"result\":";
    const line = try std.mem.concat(arena, u8, &.{ start, text, "}}}" });
    const request = readRequest(arena, line) catch |err| switch (err) {
        error.Invalid => return,
        error.OutOfMemory => return err,
    };
    var encoded: std.Io.Writer.Allocating = .init(arena);
    try writeRequest(&encoded.writer, request);
}

test "the cost of reading a request grows with the length of the line" {
    const tokens = [_][]const u8{ "[", "]", "{\"a\":", "}", "[]", ",", "1,", "\"a\",", "\"\\n", "\\u0061", "\"" };
    try helpers.growth.expectLinear(readNested, testing.io, &tokens);
}

test "any line reads as a request that survives a round trip, or as an error" {
    try helpers.fuzzBytes(4096, readAnyRequest, &.{
        "{\"id\":1,\"method\":\"attach\",\"params\":{\"version\":1,\"name\":\"tui\"}}",
        "{\"id\":2,\"method\":\"prompt_send\",\"params\":{\"agent\":\"s\",\"text\":\"hi\"}}",
        "{\"id\":3,\"method\":\"restart\",\"params\":null}",
        "{\"id\":4,\"method\":\"action_run\",\"params\":{\"agent\":\"s\",\"name\":\"tool_stop\",\"call_id\":\"c1\"}}",
        "{\"id\":13,\"method\":\"dialog_reply\",\"params\":{\"id\":7,\"answer\":\"cancel\"}}",
        "{\"id\":14,\"method\":\"action_reply\",\"params\":{\"id\":3,\"outcome\":{\"result\":[1,\"a\"]}}}",
        "{\"id\":22,\"method\":\"status\"}",
    });
}

fn readAnyRequest(line: []const u8) anyerror!void {
    const request = readRequest(testing.allocator, line) catch |err| switch (err) {
        error.Invalid => return,
        error.OutOfMemory => return err,
    };
    defer request.deinit(testing.allocator);

    var encoded: std.Io.Writer.Allocating = .init(testing.allocator);
    defer encoded.deinit();
    try writeRequest(&encoded.writer, request);
    const again = try readRequest(testing.allocator, try oneLine(encoded.written()));
    defer again.deinit(testing.allocator);
    try testing.expectEqualDeep(request, again);
}

test "any line reads as a delivery or fails with Invalid" {
    const corpus = comptime blk: {
        @setEvalBranchQuota(30000);
        var lines: [response_methods.len][]const u8 = undefined;
        for (response_methods, 0..) |method, id| {
            const result = switch (method) {
                .attach => "{\"snapshot\":{\"session\":{\"model\":\"m\",\"cwd\":\"/\"}}}",
                .action_run => "{\"count\":42}",
                .content_read => "{\"mime\":\"text/plain\",\"value\":\"a\",\"bytes\":1}",
                .action_options => "{\"options\":[{\"label\":\"A\"}]}",
                .sandbox_run => "{\"deny\":\"no\"}",
                .restart => "{\"pending\":\"busy\"}",
                .status => "{\"session\":{}}",
                .search => "{\"hits\":[],\"cursor\":null}",
                else => if (@FieldType(Result, @tagName(method)) == void) "null" else @compileError(@tagName(method)),
            };
            lines[id] = std.fmt.comptimePrint("{{\"id\":{d},\"result\":{s}}}", .{ id, result });
        }
        break :blk lines;
    };
    try helpers.fuzzBytes(4096, readAnyDelivery, &(corpus ++ [_][]const u8{
        "{\"method\":\"text_delta\",\"params\":\"hi\"}",
        "{\"method\":\"agent_updated\",\"params\":{\"agent\":{\"id\":\"s/1\"},\"state\":{\"ended\":null}}}",
        "{\"id\":2,\"error\":{\"code\":\"invalid\",\"message\":\"bad\"}}",
    }));
}

const response_methods = std.enums.values(std.meta.Tag(Request.Method));

fn responseMethod(_: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(Request.Method) {
    return if (id < response_methods.len) response_methods[id] else null;
}

fn readAnyDelivery(line: []const u8) anyerror!void {
    const delivery = readDelivery(testing.allocator, line, .{ .of = responseMethod }) catch |err| switch (err) {
        error.Invalid => return,
        error.OutOfMemory => return err,
    };
    defer delivery.deinit(testing.allocator);
    if (delivery.message != .response) return;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeDelivery(&out.writer, delivery);
    const again = try readDelivery(testing.allocator, try oneLine(out.written()), .{ .of = responseMethod });
    defer again.deinit(testing.allocator);
    try testing.expectEqualDeep(delivery, again);
}

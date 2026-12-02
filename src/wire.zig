//! JSON-lines wire encoding for core-client IPC (one JSON object per line).
//!
//! Request: `{"id":1,"method":"submit","params":{"agent":"id","text":"text"}}`.
//! Response: method result (`{"id":1,"result":null}` for void methods) or error
//! (`{"id":1,"error":{"code":"refused","message":""}}`).
//! Notification: `{"method":"text_delta","params":"text"}`.
//! Readers ignore unknown fields for forward compatibility.

const std = @import("std");
const trace = @import("trace.zig");

const protocol = @import("protocol.zig");
const dialogs = @import("ui/dialog.zig");
const actions = @import("ui/actions.zig");
const Request = protocol.Request;
const Message = protocol.Message;
const Result = protocol.Response.Result;

const Allocator = std.mem.Allocator;

pub const ReadError = error{
    /// The line is not a message of this protocol.
    Invalid,
    OutOfMemory,
};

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
        .attach => |attach| {
            try json.objectField("params");
            try json.write(.{
                .version = attach.version,
                .name = attach.name,
                .options = attach.options,
                .actions = attach.actions,
                .accept = attach.accept,
                .option_maps = attach.option_maps,
            });
        },
        .set_model => |selected| {
            try json.objectField("params");
            try json.write(selected);
        },
        .submit => |prompt| {
            try json.objectField("params");
            if (prompt.interrupt) {
                try json.write(prompt);
            } else {
                try json.write(.{ .agent = prompt.agent, .text = prompt.text });
            }
        },
        .subscribe, .unsubscribe, .interrupt, .change_dir => |text| {
            try json.objectField("params");
            try json.write(text);
        },
        .run_action => |action| {
            try json.objectField("params");
            try json.write(action);
        },
        .stop_job => |job| {
            try json.objectField("params");
            try json.write(job);
        },
        .dialog_reply => |reply| {
            try json.objectField("params");
            try json.write(reply);
        },
        .sandbox_run => |check| {
            try json.objectField("params");
            try json.write(check);
        },
        .set_thinking => |selected| {
            try json.objectField("params");
            try json.write(selected);
        },
        .set_title => |rename| {
            try json.objectField("params");
            try json.write(rename);
        },
        .detach, .restart, .status, .stop => {},
    }
    try json.endObject();
    try writer.writeByte('\n');
}

/// Reads one request from a line without its line break. The caller owns the
/// request. `channel` becomes its sender.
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
    const method: Request.Method = switch (tag) {
        .attach => attach: {
            const params = try fromValue(struct {
                version: u32,
                name: []const u8 = "",
                options: protocol.Json = .{},
                actions: []const protocol.UiAction = &.{},
                accept: []const []const u8 = &.{},
                option_maps: []const []const u8 = &.{},
            }, arena, envelope.params);
            const name = try gpa.dupe(u8, params.name);
            errdefer gpa.free(name);
            const options = try gpa.dupe(u8, params.options.text);
            errdefer gpa.free(options);
            const ui_actions = try actions.dupeUiActions(gpa, params.actions);
            errdefer actions.freeUiActions(gpa, ui_actions);
            const accept = try own([]const []const u8, gpa, params.accept);
            errdefer release([]const []const u8, gpa, accept);
            const option_maps = try own([]const []const u8, gpa, params.option_maps);
            break :attach .{ .attach = .{
                .version = params.version,
                .name = name,
                .options = .{ .text = options },
                .actions = ui_actions,
                .accept = accept,
                .option_maps = option_maps,
            } };
        },
        .detach => .detach,
        .submit => .{
            .submit = try own(
                @FieldType(Request.Method, "submit"),
                gpa,
                try fromValue(@FieldType(Request.Method, "submit"), arena, envelope.params),
            ),
        },
        .change_dir => .{
            .change_dir = try gpa.dupe(u8, try fromValue([]const u8, arena, envelope.params)),
        },
        .set_model => .{
            .set_model = try own(
                @FieldType(Request.Method, "set_model"),
                gpa,
                try fromValue(@FieldType(Request.Method, "set_model"), arena, envelope.params),
            ),
        },
        .subscribe => .{
            .subscribe = try gpa.dupe(u8, try fromValue([]const u8, arena, envelope.params)),
        },
        .unsubscribe => .{
            .unsubscribe = try gpa.dupe(u8, try fromValue([]const u8, arena, envelope.params)),
        },
        .set_thinking => .{
            .set_thinking = try own(
                @FieldType(Request.Method, "set_thinking"),
                gpa,
                try fromValue(@FieldType(Request.Method, "set_thinking"), arena, envelope.params),
            ),
        },
        .set_title => .{
            .set_title = try own(
                @FieldType(Request.Method, "set_title"),
                gpa,
                try fromValue(@FieldType(Request.Method, "set_title"), arena, envelope.params),
            ),
        },
        .run_action => .{
            .run_action = try own(
                @FieldType(Request.Method, "run_action"),
                gpa,
                try fromValue(@FieldType(Request.Method, "run_action"), arena, envelope.params),
            ),
        },
        .stop_job => .{
            .stop_job = try own(
                @FieldType(Request.Method, "stop_job"),
                gpa,
                try fromValue(@FieldType(Request.Method, "stop_job"), arena, envelope.params),
            ),
        },
        .dialog_reply => .{
            .dialog_reply = try (try fromValue(dialogs.Reply, arena, envelope.params)).dupe(gpa),
        },
        .sandbox_run => .{
            .sandbox_run = try own(
                protocol.SandboxRun,
                gpa,
                try fromValue(protocol.SandboxRun, arena, envelope.params),
            ),
        },
        .interrupt => .{
            .interrupt = try gpa.dupe(u8, try fromValue([]const u8, arena, envelope.params)),
        },
        .restart => .restart,
        .status => .status,
        .stop => .stop,
    };
    return .{ .id = id, .method = method };
}

/// Writes one response or notification as one line.
pub fn writeMessage(writer: *std.Io.Writer, message: Message) std.Io.Writer.Error!void {
    const span = trace.begin("wire.write");
    defer span.end();
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    switch (message) {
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

/// Reads one response or notification from a line without its line break.
/// `methods` holds the method of a response's request; a response to no
/// request is invalid. A response whose error or result does not fit its
/// method fails the request with `unreadable`. The caller owns the message.
pub fn readMessage(gpa: Allocator, line: []const u8, methods: Methods) ReadError!Message {
    const span = trace.begin("wire.read");
    defer span.end();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (try readMethodFirst(gpa, arena, line)) |message| return message;
    const value = try parse(std.json.Value, arena, line);
    if (value != .object) return error.Invalid;
    const envelope = try fromValue(Envelope, arena, value);
    const method = envelope.method orelse {
        const id = envelope.id orelse return error.Invalid;
        const of = methods.of(methods.ctx, id) orelse return error.Invalid;
        const unreadable: Message = .{ .response = .{ .id = id, .outcome = .{ .err = .{ .code = .unreadable } } } };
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
            return .{
                .response = .{
                    .id = id,
                    .outcome = .{ .err = .{ .code = code, .message = try gpa.dupe(u8, failure.message) } },
                },
            };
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
        return .{ .response = .{ .id = id, .outcome = .{ .result = result } } };
    };
    const tag = std.meta.stringToEnum(std.meta.Tag(Message), method) orelse return error.Invalid;
    switch (tag) {
        // A response has an id and no method.
        .response => return error.Invalid,
        inline else => |known| {
            const Payload = @FieldType(Message, @tagName(known));
            if (Payload == void) {
                return @unionInit(Message, @tagName(known), {});
            }
            const payload = try fromValue(Payload, arena, envelope.params);
            return @unionInit(Message, @tagName(known), try own(Payload, gpa, payload));
        },
    }
}

/// A message with a payload whose line starts with its method, as the core
/// writes it, read straight into its type. Null for a line in another form,
/// which needs the general reader.
fn readMethodFirst(gpa: Allocator, arena: Allocator, line: []const u8) ReadError!?Message {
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
            const Line = struct { params: Payload };
            const read = std.json.parseFromSliceLeaky(Line, arena, line, parse_options) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else null;
            };
            return @unionInit(Message, @tagName(known), try own(Payload, gpa, read.params));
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

/// A copy of `value` in which `gpa` owns every slice, so that the `deinit`
/// of a message can free each one.
pub fn own(comptime T: type, gpa: Allocator, value: T) Allocator.Error!T {
    if (comptime mapValue(T)) |Value| {
        var copy: T = .{};
        errdefer release(T, gpa, copy);
        try copy.map.ensureTotalCapacity(gpa, value.map.count());
        for (value.map.keys(), value.map.values()) |key, item| {
            const owned_key = try gpa.dupe(u8, key);
            const owned = own(Value, gpa, item) catch |err| {
                gpa.free(owned_key);
                return err;
            };
            copy.map.putAssumeCapacity(owned_key, owned);
        }
        return copy;
    }
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => return value,
        .optional => |optional| return if (value) |inner| try own(optional.child, gpa, inner) else null,
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .slice);
            const copy = try gpa.alloc(pointer.child, value.len);
            var done: usize = 0;
            errdefer {
                for (copy[0..done]) |item| release(pointer.child, gpa, item);
                gpa.free(copy);
            }
            while (done < value.len) : (done += 1) {
                copy[done] = try own(pointer.child, gpa, value[done]);
            }
            return copy;
        },
        .@"struct" => |info| {
            var copy: T = undefined;
            inline for (info.field_names, info.field_types, 0..) |name, Field, index| {
                @field(copy, name) = own(Field, gpa, @field(value, name)) catch |err| {
                    inline for (info.field_names[0..index], info.field_types[0..index]) |earlier, Earlier| {
                        release(Earlier, gpa, @field(copy, earlier));
                    }
                    return err;
                };
            }
            return copy;
        },
        .@"union" => |info| {
            comptime std.debug.assert(info.tag_type != null);
            return switch (value) {
                inline else => |payload, tag| @unionInit(T, @tagName(tag), try own(@TypeOf(payload), gpa, payload)),
            };
        },
        else => @compileError("the wire cannot carry " ++ @typeName(T)),
    }
}

fn release(comptime T: type, gpa: Allocator, value: T) void {
    if (comptime mapValue(T)) |Value| {
        for (value.map.keys(), value.map.values()) |key, item| {
            gpa.free(key);
            release(Value, gpa, item);
        }
        var map = value.map;
        map.deinit(gpa);
        return;
    }
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .optional => |optional| if (value) |inner| release(optional.child, gpa, inner),
        .pointer => |pointer| {
            for (value) |item| release(pointer.child, gpa, item);
            gpa.free(value);
        },
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| {
            release(Field, gpa, @field(value, name));
        },
        .@"union" => switch (value) {
            inline else => |payload| release(@TypeOf(payload), gpa, payload),
        },
        else => comptime unreachable,
    }
}

/// The type of the values of `T` when it is a JSON object of names.
fn mapValue(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct" or !@hasField(T, "map")) return null;
    const Value = @FieldType(@FieldType(T, "map").KV, "value");
    return if (T == std.json.ArrayHashMap(Value)) Value else null;
}

const testing = std.testing;

/// The methods that the requests of the tests have, by their id.
fn testMethodOf(_: ?*anyopaque, id: protocol.RequestId) ?std.meta.Tag(Request.Method) {
    return switch (id) {
        1, 3, 7, 8 => .attach,
        2 => .submit,
        12, 13 => .sandbox_run,
        17 => .status,
        20 => .run_action,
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
    const messages = [_]Message{
        .{
            .response = .{
                .id = 7,
                .outcome = .{
                    .result = .{
                        .attach = .{
                            .session = .{ .model = "kimi", .level = .high, .cwd = "/work dir" },
                            .options = .{ .text = "{\"cursor\":{\"blink\":false}}" },
                            .status = .{ .run = .{ .started_ms = 3 }, .blocked = .question },
                            .actions = &.{.{ .name = "interrupt", .label = "Interrupt" }},
                            .queue = &.{"next"},
                        },
                    },
                },
            },
        },
        .{
            .response = .{
                .id = 8,
                .outcome = .{
                    .result = .{
                        .attach = .{
                            .session = .{
                                .model = "plain",
                                .level = null,
                                .cwd = "/",
                                .models = &.{
                                    .{ .name = "fake/plain" },
                                    .{
                                        .name = "fake/wide",
                                        .levels = &.{ .off, .high },
                                        .cost = .{ .input = 1.5, .output = 6 },
                                    },
                                },
                            },
                        },
                    },
                },
            },
        },
        .{ .response = .{ .id = 2, .outcome = .{ .result = .submit } } },
        .{
            .response = .{
                .id = 12,
                .outcome = .{
                    .result = .{
                        .sandbox_run = .{
                            .verdict = .allow,
                            .path = "/usr/bin/jj",
                            .profile = "(version 1)",
                            .env = &.{"JJ_EDITOR=vi"},
                        },
                    },
                },
            },
        },
        .{
            .response = .{
                .id = 13,
                .outcome = .{ .result = .{ .sandbox_run = .{ .verdict = .deny, .reason = tricky } } },
            },
        },
        .{ .response = .{ .id = 17, .outcome = .{ .result = .{ .status = .{
            .id = "20260102T030405-0123abcd",
            .cwd = "/work dir",
            .preview = tricky,
            .status = .{ .run = .{ .started_ms = 1_794_000_000_000 }, .blocked = .permission },
        } } } } },
        .{ .response = .{ .id = 20, .outcome = .{ .result = .run_action } } },
        .{ .response = .{ .id = 3, .outcome = .{ .err = .{ .code = .already_attached } } } },
        .{ .response = .{ .id = 1, .outcome = .{ .err = .{ .code = .busy, .message = tricky } } } },
        .replay_start,
        .{ .user_message = .{ .text = tricky, .time = 1_794_000_000_000 } },
        .{ .reply_start = .{ .time = 1_794_000_000_001 } },
        .replay_end,
        .resync,
        .{ .response = .{ .id = std.math.maxInt(protocol.RequestId), .outcome = .{ .result = .interrupt } } },
        .{ .text_delta = tricky },
        .{ .text_delta = "" },
        .{ .thinking_delta = "hm" },
        .{
            .tool_call = .{
                .id = "call-1",
                .name = "bash",
                .summary = block,
                .body = &.{.{
                    .bundle = .{ .entries = &.{
                        .{ .mime = "text/plain", .value = .{ .text = "bash ls\nsecond" } },
                        .{ .mime = "application/vnd.jig.segments+json", .value = .{ .segments = block } },
                    } },
                }},
            },
        },
        .{ .tool_call = .{ .id = "", .name = "", .summary = .{} } },
        .{
            .tool_start = .{
                .call_id = "call-1",
                .started_ms = 1_794_000_000_123,
                .actions = &.{
                    .{ .name = "bash.stop", .label = "stop" },
                    .{ .name = "bash.background", .label = "run in background" },
                },
            },
        },
        .{ .tool_start = .{ .call_id = "call-2", .started_ms = 0, .actions = &.{} } },
        .{ .tool_output = .{ .call_id = "call-1", .text = "line 1\n" } },
        .{
            .tool_result = .{
                .call_id = "call-1",
                .is_error = true,
                .summary = .{ .text = "short" },
                .body = &.{.{
                    .title = "out",
                    .bundle = .{ .entries = &.{
                        .{ .mime = "text/plain", .value = .{ .text = "bash ls\nsecond" } },
                        .{ .mime = "application/vnd.jig.segments+json", .value = .{ .segments = block } },
                    } },
                }},
                .time = 1_794_000_000_456,
                .elapsed_ms = 340,
            },
        },
        .{
            .tool_result = .{
                .call_id = "call-2",
                .is_error = false,
                .summary = .{},
                .time = 1_794_000_000_789,
                .elapsed_ms = null,
            },
        },
        .{ .notice = .{ .kind = .err, .text = tricky } },
        .{ .notice = .{ .kind = .warning, .text = "interrupted" } },
        .{ .notice = .{ .kind = .info, .text = "kimi" } },
        .{ .compaction = .{ .tokens_before = 384_000, .tokens_after = 180_000, .elapsed_ms = 194_000 } },
        .{ .compaction = .{ .tokens_before = 384_000, .tokens_after = 180_000, .elapsed_ms = null } },
        .{ .session = .{ .id = "20260102T030405-0123abcd", .cwd = "/work dir" } },
        .{ .session = .{ .id = "", .cwd = "/" } },
        .{ .selection = .{ .agent = "20260102T030405-0123abcd", .model = "kimi", .level = .off } },
        .{ .selection = .{ .agent = "call-1/call-2", .model = "plain", .level = null } },
        .{
            .actions = &.{
                .{ .name = "bash.stop", .label = "stop" },
                .{ .name = "interrupt", .label = "interrupt", .description = tricky },
            },
        },
        .{ .actions = &.{} },
        .{ .status = .{} },
        .{
            .status = .{
                .run = .{ .started_ms = 1_700_000_000_000 },
                .activity = .{ .text = tricky, .progress = 45 },
                .retry = .{
                    .attempt = 2,
                    .max_attempts = 3,
                    .next_attempt_ms = 1_700_000_005_000,
                    .reason = tricky,
                    .compaction = true,
                },
            },
        },
        .{ .status = .{ .run = .{ .started_ms = 1 }, .blocked = .permission } },
        .{ .status = .{ .blocked = .question } },
        .{ .dialog_open = .{ .id = 4, .body = .{ .confirm = .{ .text = block } } } },
        .{ .dialog_open = .{ .id = 5, .body = .{ .select = .{
            .title = "Model",
            .items = &.{ .{ .label = "a", .detail = "1" }, .{ .label = tricky } },
            .selected = 1,
        } } } },
        .{ .dialog_open = .{
            .id = 6,
            .body = .{ .input = .{ .prompt = "Name", .value = "x", .placeholder = tricky } },
        } },
        .{ .dialog_close = 4 },
        .{ .agent_start = .{ .id = "s/2", .parent = "s/1", .call = "s/1/b", .name = "reviewer", .title = tricky } },
        .{ .agent_start = .{ .id = "s/1", .parent = "s", .call = "a", .name = "default", .title = "" } },
        .{ .agent_update = .{ .id = "s", .parent = "", .call = "", .name = "default", .title = tricky } },
        .{ .agent_end = "s/2" },
        .{ .job_start = .{
            .id = "s/1",
            .agent = "s",
            .call = "c1",
            .tool = "bash",
            .summary = "zig build test",
            .started_ms = 1_700_000_000_000,
        } },
        .{ .job_output = .{ .id = "s/1", .call = "c1", .text = "building...\n" } },
        .{ .job_end = .{
            .id = "s/1",
            .status = .exited,
            .code = 0,
            .result = &.{.{
                .bundle = .{ .entries = &.{
                    .{ .mime = "text/plain", .value = .{ .text = "ok" } },
                    .{ .mime = "text/markdown", .value = .{ .text = "**ok**" } },
                } },
            }},
            .ended_ms = 1_700_000_002_000,
        } },
        .{ .job_remove = "s/1" },
        .{ .stream_discard = .{ .text = 12, .thinking = 7 } },
        .{ .prompt_start = .{ .text = "one", .time = -1 } },
        .{ .queued_prompt = "queued follow-up" },
        .{ .event = .{ .source = "bash", .text = "job 1 ended" } },
        .{ .models = &.{.{ .name = "fake/kimi", .levels = &.{ .low, .high } }} },
        .{ .vars = .{ .text = "{\"branch\":\"main\"}" } },
        .{ .subscription_end = "20260102T030405-0123abcd" },
        .{ .prompts_returned = .{ .count = 2, .text = "one\n\ntwo" } },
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
        .run_action = .{ .agent = "s", .name = "compact", .args = .{ .text = "{\"instructions\":\"short\"}" } },
    } }));
    try testing.expect(std.mem.find(u8, action, "\"args\":{\"instructions\":\"short\"}") != null);
    const attached = try oneLine(try encodeMessage(arena, .{ .response = .{
        .id = 1,
        .outcome = .{
            .result = .{
                .attach = .{ .session = .{ .model = "", .cwd = "/" }, .options = .{ .text = "{\"a\":[1]}" } },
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
                .{ .name = "suspend" },
                .{ .name = tricky },
                .{ .name = "page_up" },
            },
            .accept = &.{ "application/vnd.jig.code+json", "text/x-diff" },
        } } },
        .{ .id = 9, .method = .restart },
        .{ .id = 16, .method = .stop },
        .{ .id = 1, .method = .detach },
        .{ .id = 2, .method = .{ .submit = .{ .agent = "20260102T030405-0123abcd", .text = tricky } } },
        .{ .id = 3, .method = .{ .submit = .{ .agent = "", .text = "", .interrupt = true } } },
        .{ .id = 4, .method = .{ .interrupt = "call-1/b" } },
        .{ .id = 5, .method = .{ .set_model = .{ .agent = "call-1", .model = "kimi-k2.6" } } },
        .{ .id = 5, .method = .{ .subscribe = "20260102T030405-0123abcd" } },
        .{ .id = 5, .method = .{ .unsubscribe = "" } },
        .{ .id = 15, .method = .{ .set_thinking = .{ .agent = "", .level = .high } } },
        .{ .id = 23, .method = .{ .set_title = .{ .agent = "20260102T030405-0123abcd", .title = tricky } } },
        .{
            .id = 20,
            .method = .{ .run_action = .{
                .agent = "20260102T030405-0123abcd/0",
                .name = "compact",
                .args = .{ .text = "{\"instructions\":\"short\"}" },
            } },
        },
        .{ .id = 8, .method = .{ .dialog_reply = .{ .id = 4, .answer = .{ .confirm = true } } } },
        .{ .id = 10, .method = .{ .dialog_reply = .{ .id = 5, .answer = .{ .select = 1 } } } },
        .{ .id = 12, .method = .{ .dialog_reply = .{ .id = 6, .answer = .{ .input = tricky } } } },
        .{ .id = 13, .method = .{ .dialog_reply = .{ .id = 7, .answer = .cancel } } },
        .{
            .id = 11,
            .method = .{ .sandbox_run = .{ .command = "jj", .args = &.{ "log", tricky }, .cwd = "/work dir" } },
        },
        .{ .id = 21, .method = .{ .change_dir = "../work dir" } },
        .{ .id = 22, .method = .status },
        .{ .id = 23, .method = .{ .stop_job = .{ .id = "s/1" } } },
        .{ .id = std.math.maxInt(protocol.RequestId), .method = .{ .interrupt = "" } },
    };
    for (requests) |request| {
        const line = try oneLine(try encodeRequest(arena, request));
        const read = try readRequest(testing.allocator, line);
        defer read.deinit(testing.allocator);
        try testing.expectEqual(request.id, read.id);
        try testing.expectEqual(std.meta.activeTag(request.method), std.meta.activeTag(read.method));
        switch (read.method) {
            .attach => |attach| {
                try testing.expectEqual(@as(u32, 41), attach.version);
                try testing.expectEqualStrings("tui", attach.name);
                try testing.expectEqualStrings(tricky_json, attach.options.text);
                try testing.expectEqualDeep(request.method.attach.actions, attach.actions);
                try testing.expectEqualDeep(request.method.attach.accept, attach.accept);
            },
            .submit => |prompt| try testing.expectEqualDeep(request.method.submit, prompt),
            .set_model => |selected| try testing.expectEqualDeep(request.method.set_model, selected),
            .subscribe => |id| try testing.expectEqualStrings(request.method.subscribe, id),
            .unsubscribe => |id| try testing.expectEqualStrings(request.method.unsubscribe, id),
            .interrupt => |id| try testing.expectEqualStrings(request.method.interrupt, id),
            .change_dir => |path| try testing.expectEqualStrings(request.method.change_dir, path),
            .run_action => |action| try testing.expectEqualDeep(request.method.run_action, action),
            .stop_job => |job| try testing.expectEqualDeep(request.method.stop_job, job),
            .sandbox_run => |check| try testing.expectEqualDeep(request.method.sandbox_run, check),
            .dialog_reply => |reply| try testing.expectEqualDeep(request.method.dialog_reply, reply),
            .set_thinking => |selected| try testing.expectEqualDeep(request.method.set_thinking, selected),
            .set_title => |rename| try testing.expectEqualDeep(request.method.set_title, rename),
            .detach, .restart, .status, .stop => {},
        }
    }
}

test "the lines have the documented form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "{\"id\":1,\"method\":\"submit\",\"params\":{\"agent\":\"s\",\"text\":\"hi\"}}\n",
        try encodeRequest(arena, .{ .id = 1, .method = .{ .submit = .{ .agent = "s", .text = "hi" } } }),
    );
    try testing.expectEqualStrings(
        "{\"id\":2,\"method\":\"interrupt\",\"params\":\"a\"}\n",
        try encodeRequest(arena, .{ .id = 2, .method = .{ .interrupt = "a" } }),
    );
    try testing.expectEqualStrings(
        "{\"id\":1,\"result\":null}\n",
        try encodeMessage(arena, .{ .response = .{ .id = 1, .outcome = .{ .result = .submit } } }),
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
        "{\"method\":\"replay_end\"}\n",
        try encodeMessage(arena, .replay_end),
    );
}

test "a field that the reader does not know is ignored" {
    const message = try readMessage(
        testing.allocator,
        \\{"method":"notice","later":[1,2],"params":{"kind":"info","text":"hi","color":"blue"}}
    ,
        test_methods,
    );
    defer message.deinit(testing.allocator);
    try testing.expectEqualStrings("hi", message.notice.text);

    const reordered = try readMessage(
        testing.allocator,
        \\{"params":{"kind":"info","text":"yo"},"method":"notice"}
    ,
        test_methods,
    );
    defer reordered.deinit(testing.allocator);
    try testing.expectEqualStrings("yo", reordered.notice.text);

    const response = try readMessage(
        testing.allocator,
        \\{"id":3,"result":{"session":{"model":"m","level":null,"cwd":"/","theme":"dark"}},"took_ms":4}
    ,
        test_methods,
    );
    defer response.deinit(testing.allocator);
    try testing.expectEqualStrings("m", response.response.outcome.result.attach.session.model);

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
        "{\"id\":1,\"method\":\"submit\"}",
        "{\"id\":1,\"method\":\"submit\",\"params\":{}}",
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
                .outcome = .{ .result = .{ .attach = .{ .session = .{ .model = "m", .level = .low, .cwd = "/w" } } } },
            },
        },
        .{
            .response = .{
                .id = 12,
                .outcome = .{ .result = .{ .sandbox_run = .{ .verdict = .allow, .path = "/p", .env = &.{"A=b"} } } },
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
    ) = .{ .submit, .attach, .interrupt, .restart, .restart, .submit, .submit, .attach, .restart, .submit, .submit },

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
        "{\"id\":4,\"result\":null}",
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
            try testing.expectEqual(waiting_methods[id].?, std.meta.activeTag(message.response.outcome.result));
        }
    }
    for (lines) |line| try testing.expectError(error.Invalid, readMessage(testing.allocator, line, methods));
}

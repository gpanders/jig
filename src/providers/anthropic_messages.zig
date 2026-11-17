//! A client for the Anthropic Messages API.

const std = @import("std");
const models = @import("../models.zig");
const provider = @import("../provider.zig");
const tools = @import("../tools.zig");
const http = @import("http.zig");

const Allocator = std.mem.Allocator;
const Diagnostics = provider.Diagnostics;

/// Sent with each request besides the headers of the provider.
pub const headers: []const std.http.Header = &.{.{ .name = "anthropic-version", .value = "2026-10-21" }};

/// Where the shape takes the credential by default.
pub const credential_header = models.defaultCredentialHeader(.anthropic_messages);

/// The API needs a limit for each reply.
const default_max_tokens = 16 * 1024;

const stop_reasons: std.StaticStringMap(provider.Finish) = .initComptime(.{
    .{ "end_turn", .stop },
    .{ "stop_sequence", .stop },
    .{ "max_tokens", .length },
    .{ "tool_use", .tool_calls },
    .{ "refusal", .filtered },
    .{ "model_context_window_exceeded", .length },
});

/// Writes the JSON body of a streaming Messages request.
pub fn writeBody(writer: *std.Io.Writer, request: provider.Request) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("model");
    try json.write(request.model.id);
    try json.objectField("stream");
    try json.write(true);
    try json.objectField("max_tokens");
    try json.write(if (request.model.max_output > 0) request.model.max_output else default_max_tokens);
    if (request.level != .off) if (request.model.levels.get(request.level)) |effort| {
        try json.objectField("thinking");
        try json.write(.{ .type = "adaptive" });
        try json.objectField("output_config");
        try json.write(.{ .effort = effort });
    };
    // Breakpoints after the system prompt, the newest reply and the last block cache the prompt as it grows.
    if (request.system.len > 0) {
        try json.objectField("system");
        try json.write(.{.{ .type = "text", .text = request.system, .cache_control = ephemeral }});
    }

    var last: ?usize = null;
    var newest_reply: ?usize = null;
    for (request.messages, 0..) |message, at| {
        if (!hasContent(message)) continue;
        last = at;
        if (message == .assistant) newest_reply = at;
    }
    try json.objectField("messages");
    try json.beginArray();
    var role: ?enum { user, assistant } = null;
    for (request.messages, 0..) |message, at| {
        if (!hasContent(message)) continue;
        const wanted: @TypeOf(role) = if (message == .assistant) .assistant else .user;
        if (role != wanted) {
            if (role != null) {
                try json.endArray();
                try json.endObject();
            }
            role = wanted;
            try json.beginObject();
            try json.objectField("role");
            try json.write(@tagName(wanted.?));
            try json.objectField("content");
            try json.beginArray();
        }
        try writeBlocks(&json, message, at == last or at == newest_reply);
    }
    if (role != null) {
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();

    try json.objectField("tools");
    try json.beginArray();
    for (request.tools) |tool| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(tool.name);
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("input_schema");
        try json.print("{s}", .{tool.parameters_json});
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

const ephemeral = .{ .type = "ephemeral" };

/// The blocks of state that this API gave, without the brackets of their array.
fn ownBlocks(assistant: provider.Assistant) []const u8 {
    const state = assistant.state orelse return "";
    if (state.shape != .anthropic_messages) return "";
    const array = std.mem.trim(u8, state.json, " \n");
    if (array.len < 2) return "";
    return std.mem.trim(u8, array[1 .. array.len - 1], " \n");
}

fn hasContent(message: provider.Message) bool {
    return switch (message) {
        .user => |text| text.len > 0,
        .assistant => |assistant| assistant.text.len > 0 or assistant.tool_calls.len > 0 or ownBlocks(assistant).len > 0,
        .tool_result, .event => true,
    };
}

/// Writes the content blocks of `message`. With `cache`, its last block is a cache breakpoint.
fn writeBlocks(json: *std.json.Stringify, message: provider.Message, cache: bool) std.Io.Writer.Error!void {
    switch (message) {
        .user => |text| try writeText(json, &.{text}, cache),
        // The format has no role for an event, so it goes as marked user text.
        .event => |event| try writeText(json, &.{ "<event source=\"", event.source, "\">", event.text, "</event>" }, cache),
        .tool_result => |result| {
            try json.beginObject();
            try json.objectField("type");
            try json.write("tool_result");
            try json.objectField("tool_use_id");
            try writeId(json, result.call_id);
            try json.objectField("content");
            try json.write(result.text);
            try cacheControl(json, cache);
            try json.endObject();
        },
        .assistant => |assistant| {
            const blocks = ownBlocks(assistant);
            if (blocks.len > 0) {
                try json.beginWriteRaw();
                try json.writer.writeAll(blocks);
                json.endWriteRaw();
            }
            if (assistant.text.len > 0) {
                try writeText(json, &.{assistant.text}, cache and assistant.tool_calls.len == 0);
            }
            for (assistant.tool_calls, 1..) |call, count| {
                try json.beginObject();
                try json.objectField("type");
                try json.write("tool_use");
                try json.objectField("id");
                try writeId(json, call.id);
                try json.objectField("name");
                try json.write(call.name);
                try json.objectField("input");
                try json.print("{s}", .{if (isObject(call.args_json)) call.args_json else "{}"});
                try cacheControl(json, cache and count == assistant.tool_calls.len);
                try json.endObject();
            }
        },
    }
}

/// Writes a tool id that the API takes: each byte outside `[a-zA-Z0-9_-]`
/// becomes `_`, so a call and its result still match.
fn writeId(json: *std.json.Stringify, id: []const u8) std.Io.Writer.Error!void {
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    if (id.len == 0) try json.writer.writeAll("call");
    for (id) |byte| try json.writer.writeByte(if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-') byte else '_');
    try json.writer.writeByte('"');
    json.endWriteRaw();
}

/// Whether `text` is one JSON object. History from another API or a hook may hold any text.
fn isObject(text: []const u8) bool {
    var buffer: [512]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var scanner: std.json.Scanner = .initCompleteInput(fixed.allocator(), text);
    defer scanner.deinit();
    if ((scanner.next() catch return false) != .object_begin) return false;
    while (true) {
        if ((scanner.next() catch return false) == .end_of_document) return true;
    }
}

/// Writes a text block of the parts joined.
fn writeText(json: *std.json.Stringify, parts: []const []const u8, cache: bool) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("type");
    try json.write("text");
    try json.objectField("text");
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    for (parts) |part| try std.json.Stringify.encodeJsonStringChars(part, .{}, json.writer);
    try json.writer.writeByte('"');
    json.endWriteRaw();
    try cacheControl(json, cache);
    try json.endObject();
}

fn cacheControl(json: *std.json.Stringify, cache: bool) std.Io.Writer.Error!void {
    if (!cache) return;
    try json.objectField("cache_control");
    try json.write(ephemeral);
}

const Usage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,
};

const Event = struct {
    type: []const u8,
    index: usize = 0,
    message: ?struct { usage: ?Usage = null } = null,
    content_block: ?struct {
        type: []const u8,
        id: []const u8 = "",
        name: []const u8 = "",
        text: []const u8 = "",
        thinking: []const u8 = "",
        signature: []const u8 = "",
        data: []const u8 = "",
    } = null,
    delta: ?struct {
        type: []const u8 = "",
        text: []const u8 = "",
        thinking: []const u8 = "",
        signature: []const u8 = "",
        partial_json: []const u8 = "",
        stop_reason: ?[]const u8 = null,
    } = null,
    usage: ?Usage = null,
    @"error": ?std.json.Value = null,
};

/// Reads the server-sent events of one streamed reply.
pub const Parser = struct {
    gpa: Allocator,
    /// Holds the parsed event; reset for each line.
    arena: std.heap.ArenaAllocator,
    blocks: std.ArrayList(Block) = .empty,
    finish: ?provider.Finish = null,
    stopped: bool = false,
    usage: provider.Usage = .{},
    usage_reported: bool = false,
    diagnostics: *Diagnostics,

    const Block = struct {
        kind: enum { text, thinking, redacted_thinking, tool_use, other },
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        /// The thinking, the redacted data or the tool input.
        content: std.ArrayList(u8) = .empty,
        signature: std.ArrayList(u8) = .empty,
    };

    const kinds: std.StaticStringMap(@FieldType(Block, "kind")) = .initComptime(.{
        .{ "text", .text },
        .{ "thinking", .thinking },
        .{ "redacted_thinking", .redacted_thinking },
        .{ "tool_use", .tool_use },
    });

    pub fn init(gpa: Allocator, diagnostics: *Diagnostics) Parser {
        return .{ .gpa = gpa, .arena = .init(gpa), .diagnostics = diagnostics };
    }

    pub fn deinit(self: *Parser) void {
        for (self.blocks.items) |*block| {
            block.id.deinit(self.gpa);
            block.name.deinit(self.gpa);
            block.content.deinit(self.gpa);
            block.signature.deinit(self.gpa);
        }
        self.blocks.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Applies one line of the event stream. Returns true when the message has stopped.
    pub fn line(self: *Parser, text: []const u8, out: provider.StreamSink) provider.StreamError!bool {
        const trimmed = std.mem.trimEnd(u8, text, "\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) {
            return false;
        }
        const payload = std.mem.trim(u8, trimmed["data:".len..], " ");
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const event = std.json.parseFromSliceLeaky(Event, arena, payload, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }
            return self.diagnostics.fail("bad event from the server: {s}", .{payload[0..@min(payload.len, 200)]});
        };
        const kind = std.meta.stringToEnum(enum { message_start, content_block_start, content_block_delta, content_block_stop, message_delta, message_stop, @"error" }, event.type) orelse return false;
        switch (kind) {
            .message_start => if (event.message) |message| self.addUsage(message.usage),
            .content_block_start => {
                const start = event.content_block orelse return false;
                if (event.index != self.blocks.items.len) {
                    return self.diagnostics.fail("block {d} started after block {d}", .{ event.index, self.blocks.items.len });
                }
                try self.blocks.append(self.gpa, .{ .kind = kinds.get(start.type) orelse .other });
                const block = &self.blocks.items[event.index];
                try block.id.appendSlice(self.gpa, start.id);
                try block.name.appendSlice(self.gpa, start.name);
                try block.signature.appendSlice(self.gpa, start.signature);
                switch (block.kind) {
                    .text => if (start.text.len > 0) out.textDelta(start.text),
                    .thinking => if (start.thinking.len > 0) {
                        try block.content.appendSlice(self.gpa, start.thinking);
                        out.thinkingDelta(start.thinking);
                    },
                    .redacted_thinking => try block.content.appendSlice(self.gpa, start.data),
                    .tool_use, .other => {},
                }
            },
            .content_block_delta => {
                const delta = event.delta orelse return false;
                if (event.index >= self.blocks.items.len) {
                    return self.diagnostics.fail("a delta for block {d} arrived before its start", .{event.index});
                }
                const block = &self.blocks.items[event.index];
                if (std.mem.eql(u8, delta.type, "text_delta")) {
                    if (delta.text.len > 0) out.textDelta(delta.text);
                } else if (std.mem.eql(u8, delta.type, "thinking_delta")) {
                    try block.content.appendSlice(self.gpa, delta.thinking);
                    if (delta.thinking.len > 0) out.thinkingDelta(delta.thinking);
                } else if (std.mem.eql(u8, delta.type, "signature_delta")) {
                    try block.signature.appendSlice(self.gpa, delta.signature);
                } else if (std.mem.eql(u8, delta.type, "input_json_delta")) {
                    try block.content.appendSlice(self.gpa, delta.partial_json);
                }
            },
            .content_block_stop => {
                if (event.index >= self.blocks.items.len) return false;
                const block = &self.blocks.items[event.index];
                if (block.kind == .tool_use and block.content.items.len > 0 and
                    !(try std.json.validate(arena, block.content.items)))
                {
                    return self.diagnostics.fail("the input of the call of {s} is not JSON", .{block.name.items});
                }
            },
            .message_delta => {
                self.addUsage(event.usage);
                if (event.delta) |delta| if (delta.stop_reason) |reason| {
                    self.finish = stop_reasons.get(reason) orelse other: {
                        self.diagnostics.print("stop reason: {s}", .{reason});
                        break :other .other;
                    };
                };
            },
            .message_stop => {
                self.stopped = true;
                return true;
            },
            .@"error" => return self.diagnostics.fail("{s}", .{try http.errorMessage(arena, event.@"error" orelse .null)}),
        }
        return false;
    }

    /// Counts arrive as running totals, so each one replaces the last.
    fn addUsage(self: *Parser, usage: ?Usage) void {
        const seen = usage orelse return;
        if (seen.input_tokens) |count| self.usage.input = count;
        if (seen.output_tokens) |count| self.usage.output = count;
        if (seen.cache_read_input_tokens) |count| self.usage.cache_read = count;
        if (seen.cache_creation_input_tokens) |count| self.usage.cache_write = count;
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

    /// Hands the usage, the thinking blocks as state and the tool calls to
    /// the sink and returns how the reply ended.
    pub fn end(self: *Parser, out: provider.StreamSink) provider.StreamError!provider.Finish {
        // A reply that ended badly was billed too.
        self.reportUsage(out);
        if (!self.stopped) return self.diagnostics.fail("the stream ended before the reply finished", .{});
        const finish = self.finish orelse return self.diagnostics.fail("the reply ended without a stop reason", .{});

        var state: std.Io.Writer.Allocating = .init(self.gpa);
        defer state.deinit();
        var json: std.json.Stringify = .{ .writer = &state.writer };
        var kept = false;
        json.beginArray() catch return error.OutOfMemory;
        for (self.blocks.items) |block| {
            const written = switch (block.kind) {
                // The API rejects thinking without its signature, which a cut-off reply lacks.
                .thinking => if (block.signature.items.len == 0) continue else json.write(.{ .type = "thinking", .thinking = block.content.items, .signature = block.signature.items }),
                .redacted_thinking => json.write(.{ .type = "redacted_thinking", .data = block.content.items }),
                else => continue,
            };
            written catch return error.OutOfMemory;
            kept = true;
        }
        json.endArray() catch return error.OutOfMemory;
        if (kept) out.keepState(.{ .shape = .anthropic_messages, .json = state.written() });

        for (self.blocks.items) |block| {
            if (block.kind != .tool_use) continue;
            const args = if (block.content.items.len > 0) block.content.items else "{}";
            out.toolCall(.{ .id = block.id.items, .name = block.name.items, .args_json = args });
        }
        return finish;
    }
};

const testing = std.testing;
const Recorder = http.Recorder;

const test_model: models.Entry = .{
    .name = "claude",
    .id = "claude-test",
    .provider = "fake",
    .shape = .anthropic_messages,
    .levels = .init(.{ .off = "off", .low = "low", .medium = "medium", .high = "high", .max = "max" }),
    .max_output = 4096,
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

fn bodyOf(arena: Allocator, request: provider.Request) !std.json.ObjectMap {
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeBody(&body.writer, request);
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{})).object;
}

fn expectJson(expected: []const u8, actual: std.json.Value) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.json.Stringify.value(actual, .{}, &writer);
    try testing.expectEqualStrings(expected, writer.buffered());
}

test "the body holds the model, the system prompt with a cache breakpoint, the messages in turns and the tools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "toolu_1", .name = "read", .args_json = "{\"path\":\"a\"}" },
        .{ .id = "toolu_2", .name = "read", .args_json = "{\"path\":\"b\"}" },
    };
    const state: provider.State = .{ .shape = .anthropic_messages, .json = "[{\"type\":\"thinking\",\"thinking\":\"hm\",\"signature\":\"sig\"}]" };
    const messages = [_]provider.Message{
        .{ .user = "read them" },
        .{ .assistant = .{ .text = "", .thinking = "hm", .tool_calls = &calls, .state = state } },
        .{ .tool_result = .{ .call_id = "toolu_1", .text = "A" } },
        .{ .tool_result = .{ .call_id = "toolu_2", .text = "B" } },
        .{ .event = .{ .source = "bash", .text = "job 1 \"x\" ended" } },
    };
    const body = try bodyOf(arena, .{ .system = "be brief", .messages = &messages, .tools = &tools.definitions, .model = &test_model });

    try testing.expectEqualStrings("claude-test", body.get("model").?.string);
    try testing.expect(body.get("stream").?.bool);
    try testing.expectEqual(@as(i64, 4096), body.get("max_tokens").?.integer);
    try testing.expect(body.get("thinking") == null);
    try testing.expect(body.get("output_config") == null);
    try expectJson("[{\"type\":\"text\",\"text\":\"be brief\",\"cache_control\":{\"type\":\"ephemeral\"}}]", body.get("system").?);

    const sent = body.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 3), sent.len);
    try expectJson("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"read them\"}]}", sent[0]);
    // The signed thinking goes back unchanged, before the calls. The last block of the newest reply is a cache breakpoint.
    try expectJson(
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"hm\",\"signature\":\"sig\"}," ++
            "{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read\",\"input\":{\"path\":\"a\"}}," ++
            "{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"read\",\"input\":{\"path\":\"b\"},\"cache_control\":{\"type\":\"ephemeral\"}}]}",
        sent[1],
    );
    // Results and events join one user turn, and the last block is a cache breakpoint.
    try expectJson(
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":\"A\"}," ++
            "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_2\",\"content\":\"B\"}," ++
            "{\"type\":\"text\",\"text\":\"<event source=\\\"bash\\\">job 1 \\\"x\\\" ended</event>\",\"cache_control\":{\"type\":\"ephemeral\"}}]}",
        sent[2],
    );

    const sent_tools = body.get("tools").?.array.items;
    try testing.expectEqual(tools.definitions.len, sent_tools.len);
    for (tools.definitions, sent_tools) |definition, tool| {
        try testing.expectEqualStrings(definition.name, tool.object.get("name").?.string);
        try testing.expectEqualStrings(definition.description, tool.object.get("description").?.string);
        try testing.expectEqualStrings("object", tool.object.get("input_schema").?.object.get("type").?.string);
    }
}

test "the body leaves out an empty system prompt, empty text and a reply without content" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const messages = [_]provider.Message{
        .{ .user = "a" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{} } },
        .{ .user = "b" },
        .{ .assistant = .{ .text = "c", .tool_calls = &.{} } },
    };
    const body = try bodyOf(arena, .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    try testing.expect(body.get("system") == null);
    try expectJson(
        "[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"text\",\"text\":\"b\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"c\",\"cache_control\":{\"type\":\"ephemeral\"}}]}]",
        body.get("messages").?,
    );
}

test "the state of another shape does not go back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const messages = [_]provider.Message{
        .{ .user = "a" },
        .{ .assistant = .{ .text = "b", .tool_calls = &.{}, .state = .{ .shape = .chat_completions, .json = "[{\"type\":\"reasoning\"}]" } } },
    };
    const body = try bodyOf(arena, .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    try expectJson(
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"b\",\"cache_control\":{\"type\":\"ephemeral\"}}]}",
        body.get("messages").?.array.items[1],
    );
}

test "a reasoning level asks for adaptive thinking with the effort that the model calls it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]models.Level{ .low, .medium, .high, .max }) |level| {
        const body = try bodyOf(arena, .{ .system = "", .messages = &.{}, .tools = &.{}, .model = &test_model, .level = level });
        try expectJson("{\"type\":\"adaptive\"}", body.get("thinking").?);
        try testing.expectEqualStrings(test_model.levels.get(level).?, body.get("output_config").?.object.get("effort").?.string);
    }
    const plain: models.Entry = .{ .name = "p", .id = "p", .provider = "fake", .shape = .anthropic_messages, .max_output = 0 };
    const body = try bodyOf(arena, .{ .system = "", .messages = &.{}, .tools = &.{}, .model = &plain, .level = .high });
    try testing.expect(body.get("thinking") == null);
    // The API needs a limit.
    try testing.expect(body.get("max_tokens").?.integer > 0);
}

test "a text reply reaches the sink with its usage, cache reads and writes apart" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.stop, try replay(&recorder, @embedFile("testdata/anthropic_text.sse")));
    try testing.expectEqualStrings("Hello there!", recorder.text.items);
    try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
    try testing.expectEqual(provider.Usage{ .input = 25, .output = 15, .cache_read = 2000, .cache_write = 100 }, recorder.usage.?);
    try testing.expectEqual(null, recorder.state);
}

test "tool input fragments join for each call, and a call without input gets an empty object" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.tool_calls, try replay(&recorder, @embedFile("testdata/anthropic_tools.sse")));
    try testing.expectEqualStrings("Reading both.", recorder.text.items);
    try testing.expectEqual(@as(usize, 2), recorder.calls.items.len);
    try testing.expectEqualStrings("toolu_01A", recorder.calls.items[0].id);
    try testing.expectEqualStrings("read", recorder.calls.items[0].name);
    try testing.expectEqualStrings("{\"path\": \"a.txt\"}", recorder.calls.items[0].args_json);
    try testing.expectEqualStrings("toolu_01B", recorder.calls.items[1].id);
    try testing.expectEqualStrings("{}", recorder.calls.items[1].args_json);
    try testing.expectEqual(provider.Usage{ .input = 472, .output = 89 }, recorder.usage.?);
}

test "thinking reaches the sink, and the signed and redacted blocks become the state" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.stop, try replay(&recorder, @embedFile("testdata/anthropic_thinking.sse")));
    try testing.expectEqualStrings("17 * 23 is 391.", recorder.thinking.items);
    try testing.expectEqualStrings("391", recorder.text.items);
    const state = recorder.state.?;
    try testing.expectEqual(models.Shape.anthropic_messages, state.shape);
    try testing.expectEqualStrings(
        "[{\"type\":\"thinking\",\"thinking\":\"17 * 23 is 391.\",\"signature\":\"EqQBCgIYAhIM1gbcDa9GJwZA2b3h\"}," ++
            "{\"type\":\"redacted_thinking\",\"data\":\"EmwKAhgBEgy3va3pzix\"}]",
        state.json,
    );

    // The state goes back as it came.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const messages = [_]provider.Message{ .{ .user = "a" }, .{ .assistant = .{ .text = "391", .tool_calls = &.{}, .state = state } } };
    const body = try bodyOf(arena_state.allocator(), .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    const content = body.get("messages").?.array.items[1].object.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 3), content.len);
    try testing.expectEqualStrings("EqQBCgIYAhIM1gbcDa9GJwZA2b3h", content[0].object.get("signature").?.string);
    try testing.expectEqualStrings("redacted_thinking", content[1].object.get("type").?.string);
}

test "each stop reason maps to how the reply ended, and another one is named" {
    const cases = [_]struct { []const u8, provider.Finish }{
        .{ "end_turn", .stop },
        .{ "stop_sequence", .stop },
        .{ "max_tokens", .length },
        .{ "tool_use", .tool_calls },
        .{ "refusal", .filtered },
        .{ "model_context_window_exceeded", .length },
        .{ "pause_turn", .other },
    };
    for (cases) |case| {
        var diagnostics: Diagnostics = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var buffer: [160]u8 = undefined;
        const event = try std.fmt.bufPrint(&buffer, "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":3}}}}", .{case[0]});

        _ = try parser.line(event, recorder.sink());
        try testing.expect(try parser.line("data: {\"type\":\"message_stop\"}", recorder.sink()));
        try testing.expectEqual(case[1], try parser.end(recorder.sink()));
        if (case[1] == .other) {
            try testing.expectEqualStrings("stop reason: pause_turn", diagnostics.message());
        }
    }
}

test "a stream that ends before the message stops is an error that still reports usage" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectError(error.Provider, replay(&recorder,
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":4,"output_tokens":1}}}
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"read","input":{}}}
    ));
    try testing.expectEqual(@as(usize, 0), recorder.calls.items.len);
    try testing.expectEqual(provider.Usage{ .input = 4, .output = 1 }, recorder.usage.?);
}

test "an error event, a delta for an unknown block and an event that is not JSON are errors with a detail" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}", "Overloaded" },
        .{ "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"text_delta\",\"text\":\"a\"}}", "a delta for block 3 arrived before its start" },
        .{ "data: {not json", "bad event from the server: {not json" },
    };
    for (cases) |case| {
        var diagnostics: Diagnostics = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        try testing.expectError(error.Provider, parser.line(case[0], recorder.sink()));
        try testing.expectEqualStrings(case[1], diagnostics.message());
    }
}

test "tool input that is not JSON is an error" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectError(error.Provider, replay(&recorder,
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"read","input":{}}}
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}
        \\data: {"type":"content_block_stop","index":0}
    ));
}

test "tool input that is not a JSON object goes as an empty object" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "a", .name = "read", .args_json = "{\"path\":" },
        .{ .id = "b", .name = "read", .args_json = "[1]" },
        .{ .id = "c", .name = "read", .args_json = "" },
        .{ .id = "d", .name = "read", .args_json = "{\"path\":\"x\"} " },
    };
    const messages = [_]provider.Message{ .{ .user = "a" }, .{ .assistant = .{ .text = "", .tool_calls = &calls } } };
    const body = try bodyOf(arena, .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    const content = body.get("messages").?.array.items[1].object.get("content").?.array.items;
    for (content[0..3]) |block| try expectJson("{}", block.object.get("input").?);
    try expectJson("{\"path\":\"x\"}", content[3].object.get("input").?);
}

test "tool ids that the API does not take are made valid the same way in calls and results" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "functions.read:0", .name = "read", .args_json = "{}" },
        .{ .id = "", .name = "read", .args_json = "{}" },
    };
    const messages = [_]provider.Message{
        .{ .user = "a" },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "functions.read:0", .text = "A" } },
        .{ .tool_result = .{ .call_id = "", .text = "B" } },
    };
    const body = try bodyOf(arena, .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    const sent = body.get("messages").?.array.items;
    const uses = sent[1].object.get("content").?.array.items;
    const results = sent[2].object.get("content").?.array.items;
    try testing.expectEqualStrings("functions_read_0", uses[0].object.get("id").?.string);
    try testing.expectEqualStrings("functions_read_0", results[0].object.get("tool_use_id").?.string);
    try testing.expectEqualStrings(results[1].object.get("tool_use_id").?.string, uses[1].object.get("id").?.string);
    try testing.expect(uses[1].object.get("id").?.string.len > 0);
}

test "thinking that was cut off before its signature is not kept" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.length, try replay(&recorder,
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"long"}}
        \\data: {"type":"content_block_stop","index":0}
        \\data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":9}}
        \\data: {"type":"message_stop"}
    ));
    try testing.expectEqualStrings("long", recorder.thinking.items);
    try testing.expectEqual(null, recorder.state);
}

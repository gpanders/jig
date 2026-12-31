//! A client for the OpenAI chat completions API, which many providers offer.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Image = @import("../protocol/content.zig").Image;
const protocol = @import("../protocol/protocol.zig");
const tools = @import("../tools/tools.zig");
const http = @import("http.zig");
const models = @import("models.zig");
const provider = @import("provider.zig");
const Diagnostics = provider.Diagnostics;
const strict = @import("strict.zig");

const finish_reasons: std.StaticStringMap(provider.Finish) = .initComptime(.{
    .{ "stop", .stop },
    .{ "length", .length },
    .{ "tool_calls", .tool_calls },
    .{ "content_filter", .filtered },
});

/// Sent with each request besides the headers of the provider.
pub const headers: []const std.http.Header = &.{};

/// The header that carries the credential by default.
pub const credential_header = models.defaultCredentialHeader(.chat_completions);

fn writeImages(
    json: *std.json.Stringify,
    messages: []const provider.Message,
    model: *const models.Entry,
) std.Io.Writer.Error!void {
    var first = messages.len;
    while (first > 0 and messages[first - 1] == .tool_result) first -= 1;
    const results = messages[first..];
    for (results) |message| {
        if (provider.sendsImages(message.tool_result, model)) break;
    } else return;
    try json.beginObject();
    try json.objectField("role");
    try json.write("user");
    try json.objectField("content");
    try json.beginArray();
    for (results) |message| {
        const result = message.tool_result;
        if (!provider.sendsImages(result, model)) continue;
        try json.beginObject();
        try json.objectField("type");
        try json.write("text");
        try json.objectField("text");
        try http.writeString(json, &.{ "The images of the result of ", result.call_id, ":" });
        try json.endObject();
        for (result.images) |image| try writeImage(json, image);
    }
    try json.endArray();
    try json.endObject();
}

fn writeImage(json: *std.json.Stringify, image: Image) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("type");
    try json.write("image_url");
    try json.objectField("image_url");
    try json.beginObject();
    try json.objectField("url");
    try http.writeDataUrl(json, image);
    try json.endObject();
    try json.endObject();
}

pub fn stripsStrictNulls(model: *const models.Entry) bool {
    return model.chat_completions.strict_tools orelse false;
}

pub const WriteError = std.Io.Writer.Error || Allocator.Error;

/// Writes the JSON body of a streaming chat completions request. Because tool
/// messages cannot carry images or be interleaved with other roles, images from
/// trailing tool results are appended in a follow-up user message.
pub fn writeBody(scratch: Allocator, writer: *std.Io.Writer, request: provider.Request) WriteError!void {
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
    const max_output = request.maxOutput();
    if (max_output > 0) {
        try json.objectField("max_completion_tokens");
        try json.write(max_output);
    }

    if (request.output_schema) |schema| {
        try json.objectField("response_format");
        try json.beginObject();
        try json.objectField("type");
        try json.write("json_schema");
        try json.objectField("json_schema");
        try json.beginObject();
        try json.objectField("name");
        try json.write("reply");
        try json.objectField("strict");
        try json.write(true);
        try json.objectField("schema");
        try json.print("{s}", .{schema});
        try json.endObject();
        try json.endObject();
    }

    try json.objectField("messages");
    try json.beginArray();
    try json.write(.{ .role = "system", .content = request.system });
    for (request.messages, 0..) |message, index| switch (message) {
        .user => |prompt| {
            const parts = try prompt.parts(scratch, request.model);
            try json.beginObject();
            try json.objectField("role");
            try json.write("user");
            try json.objectField("content");
            if (parts.len == 1) {
                try json.write(parts[0].text);
            } else {
                try json.beginArray();
                for (parts) |part| switch (part) {
                    .text => |text| try json.write(.{ .type = "text", .text = text }),
                    .image => |image| try writeImage(&json, image),
                };
                try json.endArray();
            }
            try json.endObject();
        },
        .post => |post| {
            try json.beginObject();
            try json.objectField("role");
            try json.write("user");
            try json.objectField("content");
            try http.writeString(&json, &post.parts());
            try json.endObject();
        },
        .summary => |text| {
            try json.beginObject();
            try json.objectField("role");
            try json.write("user");
            try json.objectField("content");
            try http.writeString(&json, &provider.summaryParts(text));
            try json.endObject();
        },
        .tool_result => |result| {
            try json.beginObject();
            try json.objectField("role");
            try json.write("tool");
            try json.objectField("tool_call_id");
            try json.write(result.call_id);
            try json.objectField("content");
            const images = provider.sendsImages(result, request.model);
            if (images and !result.interleaved())
                try json.write(result.text)
            else
                try http.writeResultText(&json, &result, if (images) .numbered else .left_out);
            try json.endObject();
            const next = index + 1;
            if (next == request.messages.len or request.messages[next] != .tool_result) {
                try writeImages(&json, request.messages[0..next], request.model);
            }
        },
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
                    .function = .{ .name = call.name, .arguments = http.argsObject(call.args_json) },
                });
                try json.endArray();
            }
            try json.endObject();
        },
    };
    try json.endArray();

    if (request.tools.count() > 0) {
        try writeTools(scratch, &json, request);
    }

    try json.endObject();
}

fn writeTools(scratch: Allocator, json: *std.json.Stringify, request: provider.Request) WriteError!void {
    const strict_tools = request.model.chat_completions.strict_tools orelse false;
    try json.objectField("tools");
    try json.beginArray();
    for (request.tools.keys(), request.tools.values()) |name, tool| {
        const strict_res = if (strict_tools) try strict.transform(
            scratch,
            tool.parameters_json,
            .openai,
        ) else null;
        try json.beginObject();
        try json.objectField("type");
        try json.write("function");
        try json.objectField("function");
        try json.beginObject();
        try json.objectField("name");
        try json.write(name);
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("parameters");
        try json.print("{s}", .{if (strict_res) |r| r.json else tool.parameters_json});
        if (strict_res != null) {
            try json.objectField("strict");
            try json.write(true);
        }
        try json.endObject();
        try json.endObject();
    }
    try json.endArray();
}

const Chunk = struct {
    choices: []const struct {
        delta: struct {
            content: ?[]const u8 = null,
            refusal: ?[]const u8 = null,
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
pub const Parser = struct {
    gpa: Allocator,
    /// Holds the parsed event; reset for each line.
    arena: std.heap.ArenaAllocator,
    calls: std.ArrayList(Call) = .empty,
    finish: ?provider.Finish = null,
    /// Peak token counts seen across chunks (servers may emit running totals or
    /// zero-filled chunks before the final totals).
    usage: http.UsageReport = .{},
    diagnostics: *Diagnostics,
    strict_tools: ?provider.ToolSet = null,
    saw_content: bool = false,
    saw_refusal: bool = false,

    const Call = struct {
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        args: std.ArrayList(u8) = .empty,
        started: bool = false,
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
        self.* = undefined;
    }

    /// Applies the data of one event. Returns true when the stream has ended.
    pub fn apply(self: *Parser, payload: []const u8, out: provider.StreamSink) provider.StreamError!bool {
        if (std.mem.eql(u8, std.mem.trim(u8, payload, " "), "[DONE]")) {
            return true;
        }

        const chunk = try http.parseEvent(Chunk, &self.arena, payload, self.diagnostics);
        if (chunk.@"error" orelse chunk.errors) |value| {
            return http.failStreamError(self.arena.allocator(), self.diagnostics, value);
        }
        if (chunk.usage) |usage| {
            const cached = if (usage.prompt_tokens_details) |details| @min(
                details.cached_tokens,
                usage.prompt_tokens,
            ) else 0;
            const seen: provider.Usage = .{
                .input = usage.prompt_tokens - cached,
                .output = usage.completion_tokens,
                .cache_read = cached,
            };
            if (seen.total() > self.usage.counts.total()) {
                self.usage.counts = seen;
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
                self.saw_content = true;
                out.textDelta(delta);
            }
        }
        if (choice.delta.refusal) |delta| {
            if (delta.len > 0) {
                self.saw_refusal = true;
                out.textDelta(delta);
            }
        }
        for (choice.delta.tool_calls orelse &.{}) |delta| try self.addCall(delta, out);
        if (choice.finish_reason) |reason| {
            self.finish = finish_reasons.get(reason) orelse other: {
                self.diagnostics.print("finish reason: {s}", .{reason});
                break :other .other;
            };
        }
        return false;
    }

    fn addCall(self: *Parser, delta: CallDelta, out: provider.StreamSink) provider.StreamError!void {
        if (delta.index > self.calls.items.len) {
            return self.diagnostics.fail(
                "tool call {d} arrived before call {d}",
                .{ delta.index, self.calls.items.len },
            );
        }
        if (delta.index == self.calls.items.len) {
            try self.calls.append(self.gpa, .{});
        }
        self.calls.lockPointers();
        defer self.calls.unlockPointers();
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
        if (!call.started and call.id.items.len > 0 and call.name.items.len > 0) {
            call.started = true;
            out.toolCallStart(call.id.items, call.name.items);
            if (call.args.items.len > 0) out.toolCallDelta(call.id.items, call.args.items);
        } else if (call.started) {
            if (delta.function.arguments) |fragment| {
                if (fragment.len > 0) out.toolCallDelta(call.id.items, fragment);
            }
        }
    }

    /// Hands the usage and the finished tool calls to the sink and returns
    /// how the reply ended.
    pub fn end(self: *Parser, out: provider.StreamSink) provider.StreamError!provider.Finish {
        // A reply that ended badly was billed too.
        self.usage.report(out);
        const raw_finish = self.finish orelse return self.diagnostics.failRetryable(
            "the stream ended before the reply finished",
            .{},
        );
        const finish = if (raw_finish == .stop and self.saw_refusal and !self.saw_content and self.calls.items.len == 0)
            provider.Finish.filtered
        else
            raw_finish;
        self.calls.lockPointers();
        defer self.calls.unlockPointers();
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        for (self.calls.items) |call| {
            const raw_args = if (call.args.items.len > 0) call.args.items else "{}";
            const args = if (self.strict_tools) |tool_set| blk: {
                const def = tool_set.get(call.name.items) orelse break :blk raw_args;
                break :blk try strict.stripNulls(scratch, def.parameters_json, raw_args);
            } else raw_args;
            out.toolCall(.{ .id = call.id.items, .name = call.name.items, .args_json = args });
        }
        return finish;
    }
};

const testing = std.testing;
const Recorder = http.Recorder;

const test_model: models.Entry = .{
    .name = "model",
    .id = "org/model",
    .provider = "fake",
    .levels = .init(.{ .off = "none", .low = "low", .medium = null, .high = "high", .max = "max" }),
    .max_output = 4096,
};

test "an output schema goes into the request body" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{},
        .tools = .empty,
        .model = &test_model,
        .level = .low,
        .output_schema = "{\"type\":\"object\"}",
    });
    try http.expectJson(
        \\{"type":"json_schema","json_schema":{"name":"reply","strict":true,"schema":{"type":"object"}}}
    , body.get("response_format").?);
}

test "a request without tools has no tools field" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    const body = try http.bodyOf(@This(), arena_state.allocator(), .{
        .system = "",
        .messages = &messages,
        .tools = .empty,
        .model = &test_model,
    });
    try testing.expectEqual(null, body.get("tools"));
}

test "prompt images have attachment tags or omission notes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const images = [_]Image{.{ .media_type = "image/png", .data = "iVBO" }};
    const messages = [_]provider.Message{.{ .user = .{
        .text = "what is [image 1]?",
        .occurrences = &.{.{ .range = null, .payload = 0 }},
        .payloads = &.{.{ .image = images[0] }},
    } }};
    var seeing = test_model;
    seeing.images = true;
    const seen = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &messages,
        .tools = .empty,
        .model = &seeing,
    });
    const blind = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &messages,
        .tools = .empty,
        .model = &test_model,
    });
    try http.expectJson(
        "[{\"type\":\"text\",\"text\":\"what is [image 1]?\\n\\n<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBO\"}}," ++
            "{\"type\":\"text\",\"text\":\"\\n</attachment>\"}]",
        seen.get("messages").?.array.items[1].object.get("content").?,
    );
    try testing.expectEqualStrings(
        "what is [image 1]?\n" ++ provider.image_left_out,
        blind.get("messages").?.array.items[1].object.get("content").?.string,
    );

    const multi = [_]Image{
        .{ .media_type = "image/png", .data = "iVBO" },
        .{ .media_type = "image/jpeg", .data = "/9j/" },
    };
    const image_only = [_]provider.Message{.{ .user = .{
        .text = "",
        .occurrences = &.{ .{ .range = null, .payload = 0 }, .{ .range = null, .payload = 1 } },
        .payloads = &.{ .{ .image = multi[0] }, .{ .image = multi[1] } },
    } }};
    const only_seen = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &image_only,
        .tools = .empty,
        .model = &seeing,
    });
    try http.expectJson(
        "[{\"type\":\"text\",\"text\":\"<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBO\"}}," ++
            "{\"type\":\"text\",\"text\":\"\\n</attachment>\\n\\n<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/jpeg;base64,/9j/\"}}," ++
            "{\"type\":\"text\",\"text\":\"\\n</attachment>\"}]",
        only_seen.get("messages").?.array.items[1].object.get("content").?,
    );
}

test "tool result images follow in a user message or become notes without vision" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const images = [_]Image{.{ .media_type = "image/png", .data = "iVBO" }};
    const calls = [_]provider.ToolCall{
        .{ .id = "call_1", .name = "read", .args_json = "{}" },
        .{ .id = "call_2", .name = "read", .args_json = "{}" },
    };
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "look" } },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "call_1", .text = "a.png: image/png, 3 bytes", .images = &images } },
        .{ .tool_result = .{ .call_id = "call_2", .text = "b.txt" } },
    };
    var seeing = test_model;
    seeing.images = true;
    const blind = test_model;

    var body: std.Io.Writer.Allocating = .init(arena);
    try writeBody(arena, &body.writer, .{ .system = "", .messages = &messages, .tools = .empty, .model = &seeing });
    const sent = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        body.written(),
        .{},
    )).object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 6), sent.len);
    try http.expectJson(
        "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"a.png: image/png, 3 bytes\"}",
        sent[3],
    );
    try http.expectJson("{\"role\":\"tool\",\"tool_call_id\":\"call_2\",\"content\":\"b.txt\"}", sent[4]);
    try http.expectJson(
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"The images of the result of call_1:\"}," ++
            "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBO\"}}]}",
        sent[5],
    );

    var plain: std.Io.Writer.Allocating = .init(arena);
    try writeBody(arena, &plain.writer, .{ .system = "", .messages = &messages, .tools = .empty, .model = &blind });
    const unseen = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        plain.written(),
        .{},
    )).object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 5), unseen.len);
    try testing.expectEqualStrings(
        "a.png: image/png, 3 bytes\n" ++ provider.image_left_out,
        unseen[3].object.get("content").?.string,
    );
}

test "the body holds the model, the system prompt, each message and the tools" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{.{ .id = "call-1", .name = "bash", .args_json = "{\"command\":\"ls\"}" }};
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "list" } },
        .{ .assistant = .{ .text = "", .thinking = "list them", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "a.txt" } },
        .{ .assistant = .{ .text = "one file", .tool_calls = &.{} } },
        .{ .post = .{ .name = "job_end", .text = "job 1 \"x\" ended" } },
        .{ .post = .{ .text = "check it", .from = "s" } },
        .{ .post = .{ .text = "checked", .from = "s/2" } },
        .{ .post = .{ .name = "watch.changed", .text = "changed" } },
    };
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeBody(
        arena,
        &body.writer,
        .{
            .system = "be brief",
            .messages = &messages,
            .tools = try tools.definitionsOf(arena, &tools.builtin),
            .model = &test_model,
        },
    );

    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{});
    const object = root.object;
    try testing.expectEqualStrings("org/model", object.get("model").?.string);
    try testing.expect(object.get("stream").?.bool);
    try testing.expectEqualStrings("none", object.get("reasoning_effort").?.string);
    try testing.expectEqual(@as(i64, 4096), object.get("max_completion_tokens").?.integer);

    const sent = object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 9), sent.len);
    try testing.expectEqualStrings("user", sent[5].object.get("role").?.string);
    try testing.expectEqualStrings(
        "<message name=\"job_end\">job 1 \"x\" ended</message>",
        sent[5].object.get("content").?.string,
    );
    try testing.expectEqualStrings("user", sent[6].object.get("role").?.string);
    const check_it = sent[6].object.get("content").?.string;
    try testing.expectEqualStrings("<message from-agent=\"s\">check it</message>", check_it);
    const checked = sent[7].object.get("content").?.string;
    try testing.expectEqualStrings("<message from-agent=\"s/2\">checked</message>", checked);
    try testing.expectEqualStrings("user", sent[8].object.get("role").?.string);
    try testing.expectEqualStrings(
        "<message name=\"watch.changed\">changed</message>",
        sent[8].object.get("content").?.string,
    );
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
    try testing.expectEqual(tools.builtin.len, sent_tools.len);
    for (tools.builtin, sent_tools) |definition, tool| {
        try testing.expectEqualStrings("function", tool.object.get("type").?.string);
        const function = tool.object.get("function").?.object;
        try testing.expectEqualStrings(definition.name, function.get("name").?.string);
        try testing.expectEqualStrings(definition.description, function.get("description").?.string);
        try testing.expectEqualStrings("object", function.get("parameters").?.object.get("type").?.string);
    }
}

test "tool arguments that are not a JSON object are sent as an empty object" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = [_]provider.ToolCall{.{ .id = "c1", .name = "read", .args_json = "{\"path\":" }};
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeBody(arena, &body.writer, .{
        .system = "",
        .messages = &.{.{ .assistant = .{ .text = "", .tool_calls = &calls } }},
        .tools = .empty,
        .model = &test_model,
    });
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{});
    const sent = root.object.get("messages").?.array.items;
    const call = sent[sent.len - 1].object.get("tool_calls").?.array.items[0];
    try testing.expectEqualStrings("{}", call.object.get("function").?.object.get("arguments").?.string);
}

test "a recorded text reply reaches the sink and ends with stop" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(
        provider.Finish.stop,
        try http.replay(Parser, &recorder, @embedFile("testdata/model_a_text.sse")),
    );
    try testing.expectEqualStrings("Hello there, friend!", recorder.text.items);
    try testing.expectEqualStrings("", recorder.thinking.items);
}

test "recorded parallel tool call fragments join by index and reach the sink when the reply ends" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(
        provider.Finish.tool_calls,
        try http.replay(Parser, &recorder, @embedFile("testdata/model_a_tools.sse")),
    );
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

    _ = try http.replay(Parser, &recorder, @embedFile("testdata/model_a_reasoning.sse"));
    try testing.expectStringStartsWith(recorder.thinking.items, "We need answer only number.");
    try testing.expectEqualStrings("391", recorder.text.items);
}

test "recorded replies of other models give the same text, calls, thinking and usage" {
    const Case = struct {
        events: []const u8,
        text: []const u8 = "",
        thinking: []const u8 = "",
        calls: []const []const u8 = &.{},
        finish: provider.Finish = .stop,
        usage: provider.Usage,
    };
    const cases = [_]Case{
        .{ .events = @embedFile("testdata/model_b_text.sse"), .text = "pong", .usage = .{ .input = 20, .output = 3 } },
        .{
            .events = @embedFile("testdata/model_b_tools.sse"),
            .calls = &.{ "functions.read:0 read {\"path\": \"a.txt\"}", "functions.read:1 read {\"path\": \"b.txt\"}" },
            .finish = .tool_calls,
            .usage = .{ .input = 80, .output = 31 },
        },
        .{
            .events = @embedFile("testdata/model_b_reasoning.sse"),
            .text = "391",
            .thinking = "The user wants the product of 17 and 23.",
            .usage = .{ .input = 31, .output = 118 },
        },
        // This model sends each thinking delta in two fields. It must arrive once.
        .{
            .events = @embedFile("testdata/model_c_text.sse"),
            .text = "Pong!",
            .thinking = "Need to respond \"pong\".",
            .usage = .{ .input = 74, .output = 19 },
        },
        .{
            .events = @embedFile("testdata/model_c_tools.sse"),
            .thinking = "We need to call read twice.",
            .calls = &.{"chatcmpl-tool-a214dc2132783e0d read {\n  \"path\": \"a.txt\"\n}"},
            .finish = .tool_calls,
            .usage = .{ .input = 147, .output = 35 },
        },
        .{
            .events = @embedFile("testdata/model_c_reasoning.sse"),
            .text = "391",
            .thinking = "The user asks: \"What is 17 * 23? Answer with the number.\"",
            .usage = .{ .input = 86, .output = 80 },
        },
    };
    for (cases) |case| {
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        try testing.expectEqual(case.finish, try http.replay(Parser, &recorder, case.events));
        try testing.expectEqualStrings(case.text, recorder.text.items);
        try testing.expectStringStartsWith(recorder.thinking.items, case.thinking);
        try testing.expectEqual(case.thinking.len == 0, recorder.thinking.items.len == 0);
        try testing.expectEqual(case.calls.len, recorder.calls.items.len);
        for (case.calls, recorder.calls.items) |want, got| {
            var buffer: [256]u8 = undefined;
            try testing.expectEqualStrings(
                want,
                try std.mem.print(&buffer, "{s} {s} {s}", .{ got.id, got.name, got.args_json }),
            );
        }
        try testing.expectEqual(case.usage, recorder.usage.?);
    }
}

test "finish reasons map to Finish variants and unknown ones report their name" {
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
        const event = try std.mem.print(
            &buffer,
            "{{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"{s}\"}}]}}",
            .{case[0]},
        );

        _ = try parser.apply(event, recorder.sink());
        try testing.expectEqual(case[1], try parser.end(recorder.sink()));
        if (case[1] == .other) {
            try testing.expectEqualStrings("finish reason: insufficient_system_resource", diagnostics.message());
        }
    }
}

test "a refusal delta reaches the sink as text and ends filtered" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.filtered, try http.replay(Parser, &recorder,
        \\data: {"choices":[{"delta":{"refusal":"I cannot comply."}}]}
        \\
        \\data: {"choices":[{"delta":{},"finish_reason":"stop"}]}
        \\
        \\data: [DONE]
        \\
        \\
    ));
    try testing.expectEqualStrings("I cannot comply.", recorder.text.items);
}

test "comments, other fields and blank lines are skipped" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    const finish = try http.replay(Parser, &recorder,
        \\: keep-alive
        \\event: message
        \\id: 7
        \\
        \\data: {"choices":[{"delta":{"content":"a"}}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":1,"completion_tokens":1}}
        \\
        \\data: {"choices":[{"delta":{"content":"b"},"finish_reason":"stop"}]}
        \\
        \\data: [DONE]
        \\
        \\
    );
    try testing.expectEqual(provider.Finish.stop, finish);
    try testing.expectEqualStrings("ab", recorder.text.items);
}

fn bodyOf(arena: Allocator, model: *const models.Entry, level: protocol.Level) !std.json.ObjectMap {
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeBody(
        arena,
        &body.writer,
        .{ .system = "", .messages = &.{}, .tools = .empty, .model = model, .level = level },
    );
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{})).object;
}

test "the body names each level as the model's provider calls it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entry: models.Entry = .{
        .name = "m",
        .id = "m",
        .provider = "fake",
        .levels = .init(.{ .off = "none", .low = "minimal", .medium = null, .high = "high", .max = "xhigh" }),
        .max_output = 0,
    };
    for (std.enums.values(protocol.Level)) |level| {
        const wire = entry.levels.get(level) orelse continue;
        try testing.expectEqualStrings(wire, (try bodyOf(arena, &entry, level)).get("reasoning_effort").?.string);
    }
    try testing.expectEqualStrings("max", (try bodyOf(arena, &test_model, .max)).get("reasoning_effort").?.string);
}

test "the body of a model without reasoning or without an output limit leaves the fields out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain: models.Entry = .{ .name = "plain", .id = "plain", .provider = "fake", .max_output = 0 };
    const body = try bodyOf(arena, &plain, .off);
    try testing.expectEqualStrings("plain", body.get("model").?.string);
    try testing.expect(body.get("reasoning_effort") == null);
    try testing.expect(body.get("max_completion_tokens") == null);
}

test "the body asks for usage only when the provider needs to be asked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var quiet: std.Io.Writer.Allocating = .init(arena);
    try writeBody(arena, &quiet.writer, .{ .system = "", .messages = &.{}, .tools = .empty, .model = &test_model });
    try testing.expect(std.mem.find(u8, quiet.written(), "stream_options") == null);

    var asking = test_model;
    asking.chat_completions.include_usage = true;
    var asked: std.Io.Writer.Allocating = .init(arena);
    try writeBody(arena, &asked.writer, .{ .system = "", .messages = &.{}, .tools = .empty, .model = &asking });
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, asked.written(), .{});
    try testing.expect(root.object.get("stream_options").?.object.get("include_usage").?.bool);
}

test "strict_tools enables strict schemas on chat completions only when opted in" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const definitions = try tools.definitionsOf(arena, &tools.builtin);

    const default_body = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{},
        .tools = definitions,
        .model = &test_model,
    });
    for (default_body.get("tools").?.array.items) |tool| {
        try testing.expect(tool.object.get("function").?.object.get("strict") == null);
    }

    var strict_model = test_model;
    strict_model.chat_completions.strict_tools = true;
    const strict_body = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{},
        .tools = definitions,
        .model = &strict_model,
    });
    for (strict_body.get("tools").?.array.items) |tool| {
        const func = tool.object.get("function").?.object;
        try testing.expect(func.get("strict").?.bool);
        try testing.expectEqual(false, func.get("parameters").?.object.get("additionalProperties").?.bool);
    }

    var defs: provider.ToolSet = .empty;
    try defs.put(arena, "read", .{
        .description = "read a file",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},
        \\"offset":{"type":"integer"}},"required":["path"]}
        ,
    });
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    parser.strict_tools = defs;
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expect(!try parser.apply(
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":" ++
            "{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"offset\\\":null}\"}}]}}]}",
        recorder.sink(),
    ));
    try testing.expect(!try parser.apply(
        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}",
        recorder.sink(),
    ));
    try testing.expectEqual(provider.Finish.tool_calls, try parser.end(recorder.sink()));
    try testing.expectEqualStrings("{\"path\":\"a.txt\"}", recorder.calls.items[0].args_json);
}

test "each recorded reply reports its usage once" {
    const cases = [_]struct { events: []const u8, input: u64, output: u64 }{
        .{ .events = @embedFile("testdata/model_a_text.sse"), .input = 10, .output = 6 },
        .{ .events = @embedFile("testdata/model_a_reasoning.sse"), .input = 42, .output = 30 },
        .{ .events = @embedFile("testdata/model_a_tools.sse"), .input = 291, .output = 66 },
    };
    for (cases) |case| {
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        _ = try http.replay(Parser, &recorder, case.events);
        try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
        try testing.expectEqual(provider.Usage{ .input = case.input, .output = case.output }, recorder.usage.?);
    }
}

test "a chunk with smaller totals does not replace the usage" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    _ = try http.replay(Parser, &recorder,
        \\data: {"choices":[{"delta":{"content":"a"}}],"usage":{"prompt_tokens":7,"completion_tokens":3}}
        \\
        \\data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":0,"completion_tokens":0}}
        \\
        \\data: [DONE]
        \\
        \\
    );
    try testing.expectEqual(provider.Usage{ .input = 7, .output = 3 }, recorder.usage.?);
}

test "usage that arrives in a last chunk without choices is reported" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    const finish = try http.replay(Parser, &recorder,
        \\data: {"choices":[{"delta":{"content":"a"}}],"usage":null}
        \\
        \\data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":null}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":9,"completion_tokens":2,"prompt_tokens_details":null}}
        \\
        \\data: [DONE]
        \\
        \\
    );
    try testing.expectEqual(provider.Finish.stop, finish);
    try testing.expectEqual(provider.Usage{ .input = 9, .output = 2 }, recorder.usage.?);
}

test "cached prompt tokens are reported apart from the other input" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    _ = try http.replay(Parser, &recorder,
        \\data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":5,
        \\data: "prompt_tokens_details":{"cached_tokens":40}}}
        \\
        \\data: [DONE]
        \\
        \\
    );
    try testing.expectEqual(provider.Usage{ .input = 60, .output = 5, .cache_read = 40 }, recorder.usage.?);
}

test "a stream without usage reports none" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    _ = try http.replay(Parser, &recorder,
        \\data: {"choices":[{"delta":{"content":"a"},"finish_reason":"stop"}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":0,"completion_tokens":0}}
        \\
        \\data: [DONE]
        \\
        \\
    );
    try testing.expectEqual(@as(usize, 0), recorder.usage_reports);
}

test "a stream that ends before the reply finished still reports its usage" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectError(error.Provider, http.replay(Parser, &recorder,
        \\data: {"choices":[{"delta":{"content":"a"}}],"usage":{"prompt_tokens":4,"completion_tokens":1}}
        \\
        \\
    ));
    try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
    try testing.expectEqual(provider.Usage{ .input = 4, .output = 1 }, recorder.usage.?);
}

test "a stream that ends before the reply finished is an error" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectError(error.Provider, http.replay(Parser, &recorder,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-a","function":{"name":"read",
        \\data: "arguments":"{"}}]}}]}
        \\
        \\
    ));
    try testing.expectEqual(@as(usize, 0), recorder.calls.items.len);
}

test "error events, a skipped tool call index and a chunk that is not JSON are errors with a detail" {
    for ([_][]const u8{
        \\data: {"error":{"message":"model overloaded"}}
        \\
        \\
        ,
        \\data: {"errors":[{"message":"model overloaded"}],"success":false}
        \\
        \\
        ,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call-b","function":{"name":"bash"}}]}}]}
        \\
        \\
        ,
        \\data: {not json
        \\
        \\
    }) |events| {
        var diagnostics: Diagnostics = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        try testing.expectError(error.Provider, http.feed(testing.allocator, &parser, recorder.sink(), events));
        try testing.expect(diagnostics.message().len > 0);
    }
}

test "chat_completions tool_calls stream tool_call_start and tool_call_delta before end" {
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expect(!try parser.apply(
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"cc_1\"," ++
            "\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}",
        recorder.sink(),
    ));
    try testing.expectEqual(1, recorder.call_starts.items.len);
    try testing.expectEqualStrings("cc_1", recorder.call_starts.items[0].id);
    try testing.expectEqualStrings("write", recorder.call_starts.items[0].name);
    try testing.expectEqual(1, recorder.call_deltas.items.len);
    try testing.expectEqualStrings("{\"path\":", recorder.call_deltas.items[0].delta);
    try testing.expectEqual(0, recorder.calls.items.len);

    try testing.expect(!try parser.apply(
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"a.txt\\\"}\"}}]}}]}",
        recorder.sink(),
    ));
    try testing.expectEqual(1, recorder.call_starts.items.len);
    try testing.expectEqual(2, recorder.call_deltas.items.len);
    try testing.expectEqualStrings("\"a.txt\"}", recorder.call_deltas.items[1].delta);
    try testing.expectEqual(0, recorder.calls.items.len);
}

test "chat_completions serializes mixed attachments and preserves prompt regressions" {
    const fx = @import("testing.zig").Scripted;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const img_model: models.Entry = .{ .name = "m", .id = "m", .provider = "p", .max_output = 256, .images = true };
    const txt_model: models.Entry = .{ .name = "m", .id = "m", .provider = "p", .max_output = 256, .images = false };

    const mixed = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.mixed_attachment_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    const content = mixed.get("messages").?.array.items[1].object.get("content").?.array.items;
    try fx.expectMixedParts(content);
    try testing.expectEqualStrings(
        "data:image/png;base64,AQID",
        content[1].object.get("image_url").?.object.get("url").?.string,
    );
    try testing.expectEqualStrings(
        "data:image/jpeg;base64,BAUG",
        content[3].object.get("image_url").?.object.get("url").?.string,
    );

    const no_img = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.mixed_attachment_prompt }},
        .tools = .empty,
        .model = &txt_model,
    });
    const no_img_text = no_img.get("messages").?.array.items[1].object.get("content").?.string;
    try fx.expectMixedText(no_img_text);

    const plain = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.plain_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    try testing.expectEqualStrings(
        "plain hello",
        plain.get("messages").?.array.items[1].object.get("content").?.string,
    );

    const voice = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.voice_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    try testing.expectEqualStrings(
        "typed <transcript>\nspoken\n</transcript>",
        voice.get("messages").?.array.items[1].object.get("content").?.string,
    );

    const img_only = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.image_only_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    try testing.expectEqual(
        @as(usize, 3),
        img_only.get("messages").?.array.items[1].object.get("content").?.array.items.len,
    );
}

test "a tool result keeps the order of its text and images" {
    const fx = @import("testing.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sent = try fx.orderedRequests(@This(), arena, test_model, "messages");
    const unseen = sent[0][sent[0].len - 1].object;
    try testing.expectEqualStrings(fx.ordered_left_out, unseen.get("content").?.string);
    const seen = sent[1];
    try testing.expectEqualStrings(
        fx.ordered_numbered,
        seen[seen.len - 2].object.get("content").?.string,
    );
    const image = "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/";
    try http.expectJson(
        "{\"role\":\"user\",\"content\":[" ++
            "{\"type\":\"text\",\"text\":\"The images of the result of call_1:\"}," ++
            image ++ "png;base64,AAAA\"}}," ++ image ++ "png;base64,BBBB\"}}," ++
            image ++ "jpeg;base64,CCCC\"}}]}",
        seen[seen.len - 1],
    );
}

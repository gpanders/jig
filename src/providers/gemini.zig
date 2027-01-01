//! A client for the Gemini API of Google AI Studio: `streamGenerateContent`
//! with `alt=sse`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Image = @import("../protocol/content.zig").Image;
const tools = @import("../tools/tools.zig");
const http = @import("http.zig");
const models = @import("models.zig");
const provider = @import("provider.zig");
const Diagnostics = provider.Diagnostics;

/// Sent with each request besides the headers of the provider.
pub const headers: []const std.http.Header = &.{};

/// The header that carries the credential by default.
pub const credential_header = models.defaultCredentialHeader(.gemini);

/// Gemini takes this in place of the signature of a call that it did not make.
const skip_signature = "skip_thought_signature_validator";
const skip_signature_json = "\"" ++ skip_signature ++ "\"";

var synthetic_calls: std.atomic.Value(u64) = .init(1);

const finish_reasons: std.StaticStringMap(provider.Finish) = .initComptime(.{
    .{ "STOP", .stop },
    .{ "MAX_TOKENS", .length },
    .{ "SAFETY", .filtered },
    .{ "RECITATION", .filtered },
    .{ "BLOCKLIST", .filtered },
    .{ "PROHIBITED_CONTENT", .filtered },
    .{ "SPII", .filtered },
    .{ "IMAGE_SAFETY", .filtered },
    .{ "LANGUAGE", .filtered },
});

const Role = enum { user, model };

pub const WriteError = std.Io.Writer.Error || Allocator.Error;

/// Writes the JSON body of a streaming request with the full history.
/// Signatures from the state of a reply go back on the parts they came with.
pub fn writeBody(scratch: Allocator, writer: *std.Io.Writer, request: provider.Request) WriteError!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    if (request.system.len > 0) {
        try json.objectField("systemInstruction");
        try json.write(.{ .parts = .{.{ .text = request.system }} });
    }

    try json.objectField("contents");
    try json.beginArray();
    var role: ?Role = null;
    for (request.messages, 0..) |message, at| {
        if (!hasContent(message)) continue;
        const wanted: Role = if (message == .assistant) .model else .user;
        if (role != wanted) {
            if (role != null) {
                try json.endArray();
                try json.endObject();
            }
            role = wanted;
            try json.beginObject();
            try json.objectField("role");
            try json.write(@tagName(wanted));
            try json.objectField("parts");
            try json.beginArray();
        }
        try writeParts(scratch, &json, request, at);
    }
    if (role != null) {
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();

    if (request.tools.count() > 0) try writeTools(&json, request.tools);
    try writeGenerationConfig(&json, request);
    try json.endObject();
}

fn writeTools(json: *std.json.Stringify, set: provider.ToolSet) std.Io.Writer.Error!void {
    try json.objectField("tools");
    try json.beginArray();
    try json.beginObject();
    try json.objectField("functionDeclarations");
    try json.beginArray();
    for (set.keys(), set.values()) |name, tool| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(name);
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("parametersJsonSchema");
        try json.print("{s}", .{tool.parameters_json});
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try json.endArray();
}

fn writeGenerationConfig(json: *std.json.Stringify, request: provider.Request) std.Io.Writer.Error!void {
    const level = request.model.levels.get(request.level);
    const max_output = request.maxOutput();
    if (max_output == 0 and level == null and request.output_schema == null) return;
    try json.objectField("generationConfig");
    try json.beginObject();
    if (max_output > 0) {
        try json.objectField("maxOutputTokens");
        try json.write(max_output);
    }
    if (request.output_schema) |schema| {
        try json.objectField("responseMimeType");
        try json.write("application/json");
        try json.objectField("responseJsonSchema");
        try json.print("{s}", .{schema});
    }
    if (level) |value| {
        try json.objectField("thinkingConfig");
        try json.write(.{ .thinkingLevel = value, .includeThoughts = request.level != .off });
    }
    try json.endObject();
}

fn hasContent(message: provider.Message) bool {
    return switch (message) {
        .user => |prompt| prompt.text.len > 0 or prompt.payloads.len > 0,
        .assistant => |assistant| assistant.text.len > 0 or assistant.tool_calls.len > 0,
        .tool_result, .post, .summary => true,
    };
}

fn writeParts(scratch: Allocator, json: *std.json.Stringify, request: provider.Request, at: usize) WriteError!void {
    switch (request.messages[at]) {
        .user, .post => {
            const parts = switch (request.messages[at]) {
                .user => |prompt| try prompt.parts(scratch, request.model),
                .post => |post| try post.modelParts(scratch, request.model),
                else => unreachable,
            };
            for (parts) |part| switch (part) {
                .text => |text| try writeText(json, &.{text}),
                .image => |image| try json.write(.{
                    .inlineData = .{ .mimeType = image.media_type, .data = image.data },
                }),
            };
        },
        .summary => |text| try writeText(json, &provider.summaryParts(text)),
        .tool_result => |result| {
            try json.beginObject();
            try json.objectField("functionResponse");
            try json.beginObject();
            try json.objectField("id");
            try json.write(result.call_id);
            try json.objectField("name");
            try json.write(nameOf(request.messages[0..at], result.call_id));
            try json.objectField("response");
            try json.beginObject();
            try json.objectField("output");
            const images = provider.sendsImages(result, request.model);
            if (images and !result.interleaved())
                try json.write(result.text)
            else
                try http.writeResultText(json, &result, if (images) .numbered else .left_out);
            try json.endObject();
            if (images) {
                try json.objectField("parts");
                try json.beginArray();
                for (result.images) |image| try json.write(.{
                    .inlineData = .{ .mimeType = image.media_type, .data = image.data },
                });
                try json.endArray();
            }
            try json.endObject();
            try json.endObject();
        },
        .assistant => |assistant| {
            const state = if (http.stateItems(assistant, request.model).len > 0) assistant.state.?.json else "";
            var signatures: Signatures = undefined;
            signatures.init(state);
            defer signatures.deinit();
            const text_sig = signatures.next();
            if (assistant.text.len > 0) {
                try json.beginObject();
                try json.objectField("text");
                try json.write(assistant.text);
                try writeSignature(json, text_sig);
                try json.endObject();
            }
            for (assistant.tool_calls, 1..) |call, index| {
                const call_sig = signatures.next();
                try json.beginObject();
                try json.objectField("functionCall");
                try json.beginObject();
                try json.objectField("id");
                try json.write(call.id);
                try json.objectField("name");
                try json.write(call.name);
                try json.objectField("args");
                try json.print("{s}", .{http.argsObject(call.args_json)});
                try json.endObject();
                // Gemini refuses a history whose first call of a turn has no signature.
                const fallback: ?[]const u8 = if (index == 1) skip_signature_json else null;
                try writeSignature(json, call_sig orelse fallback);
                try json.endObject();
            }
        },
    }
}

fn writeText(json: *std.json.Stringify, parts: []const []const u8) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("text");
    try http.writeString(json, parts);
    try json.endObject();
}

fn writeSignature(json: *std.json.Stringify, raw_json: ?[]const u8) std.Io.Writer.Error!void {
    const value = raw_json orelse return;
    try json.objectField("thoughtSignature");
    try json.print("{s}", .{value});
}

/// The name of the call `id` in the latest reply of `messages`. The API
/// needs it with each result.
fn nameOf(messages: []const provider.Message, id: []const u8) []const u8 {
    var at = messages.len;
    while (at > 0) {
        at -= 1;
        const assistant = switch (messages[at]) {
            .assistant => |assistant| assistant,
            else => continue,
        };
        for (assistant.tool_calls) |call| {
            if (std.mem.eql(u8, call.id, id)) return call.name;
        }
    }
    return "unknown";
}

/// Reads raw JSON string literals from a state array: text first, then each call.
const Signatures = struct {
    input: []const u8,
    buffer: [256]u8 = undefined,
    fixed: std.heap.FixedBufferAllocator = undefined,
    scanner: std.json.Scanner = undefined,
    valid: bool = false,

    fn init(self: *Signatures, state: []const u8) void {
        self.input = state;
        self.valid = false;
        if (state.len == 0) return;
        self.fixed = .init(&self.buffer);
        self.scanner = .initCompleteInput(self.fixed.allocator(), state);
        if ((self.scanner.next() catch return) == .array_begin) self.valid = true;
    }

    fn deinit(self: *Signatures) void {
        if (self.input.len > 0) self.scanner.deinit();
        self.* = undefined;
    }

    /// Returns the next non-empty JSON string literal (including quotes), or null.
    fn next(self: *Signatures) ?[]const u8 {
        if (!self.valid) return null;
        if ((self.scanner.peekNextTokenType() catch .end_of_document) != .string) {
            self.valid = false;
            return null;
        }
        const start = self.scanner.cursor;
        self.scanner.skipValue() catch {
            self.valid = false;
            return null;
        };
        const raw = self.input[start..self.scanner.cursor];
        return if (raw.len > 2) raw else null;
    }
};

const Chunk = struct {
    responseId: ?[]const u8 = null,
    candidates: []const Candidate = &.{},
    usageMetadata: ?UsageMetadata = null,
    promptFeedback: ?struct { blockReason: ?[]const u8 = null } = null,
    @"error": ?std.json.Value = null,
};

const Candidate = struct {
    content: ?struct { parts: []const Part = &.{} } = null,
    finishReason: ?[]const u8 = null,
};

const Part = struct {
    text: ?[]const u8 = null,
    thought: ?bool = null,
    thoughtSignature: ?[]const u8 = null,
    functionCall: ?struct {
        id: ?[]const u8 = null,
        name: []const u8 = "",
        args: ?std.json.Value = null,
    } = null,
};

/// Running totals, sent with each chunk.
const UsageMetadata = struct {
    /// Includes the cached tokens.
    promptTokenCount: u64 = 0,
    toolUsePromptTokenCount: u64 = 0,
    cachedContentTokenCount: u64 = 0,
    candidatesTokenCount: u64 = 0,
    thoughtsTokenCount: u64 = 0,
};

/// Reads the server-sent events of one streamed reply. The stream ends
/// without a separate end event after the chunk with the finish reason.
pub const Parser = struct {
    gpa: Allocator,
    /// Holds the parsed event; reset for each line.
    arena: std.heap.ArenaAllocator,
    calls: std.ArrayList(Call) = .empty,
    /// The signature of the text, which comes on its last part or on an empty one.
    text_signature: std.ArrayList(u8) = .empty,
    response_id: std.ArrayList(u8) = .empty,
    finish: ?provider.Finish = null,
    usage: http.UsageReport = .{},
    diagnostics: *Diagnostics,

    const Call = struct {
        id: []u8,
        name: []u8,
        args: []u8,
        signature: []u8,

        fn deinit(self: Call, gpa: Allocator) void {
            gpa.free(self.id);
            gpa.free(self.name);
            gpa.free(self.args);
            gpa.free(self.signature);
        }
    };

    pub fn init(gpa: Allocator, diagnostics: *Diagnostics) Parser {
        return .{ .gpa = gpa, .arena = .init(gpa), .diagnostics = diagnostics };
    }

    pub fn deinit(self: *Parser) void {
        for (self.calls.items) |call| call.deinit(self.gpa);
        self.calls.deinit(self.gpa);
        self.text_signature.deinit(self.gpa);
        self.response_id.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Applies the data of one event. Returns true when the stream has ended.
    pub fn apply(self: *Parser, payload: []const u8, out: provider.StreamSink) provider.StreamError!bool {
        const chunk = try http.parseEvent(Chunk, &self.arena, payload, self.diagnostics);
        if (chunk.@"error") |value| return http.failStreamError(self.arena.allocator(), self.diagnostics, value);
        if (self.response_id.items.len == 0) if (chunk.responseId) |rid| if (rid.len > 0) {
            try self.response_id.appendSlice(self.gpa, rid);
        };
        if (chunk.usageMetadata) |usage| {
            const prompt = usage.promptTokenCount +| usage.toolUsePromptTokenCount;
            const cached = @min(usage.cachedContentTokenCount, prompt);
            const seen: provider.Usage = .{
                .input = prompt - cached,
                .output = usage.candidatesTokenCount +| usage.thoughtsTokenCount,
                .cache_read = cached,
            };
            if (seen.total() > self.usage.counts.total()) self.usage.counts = seen;
        }
        if (chunk.promptFeedback) |feedback| if (feedback.blockReason) |reason| {
            self.diagnostics.print("the prompt was blocked: {s}", .{reason});
            self.finish = .filtered;
        };
        if (chunk.candidates.len == 0) return false;

        const candidate = chunk.candidates[0];
        if (candidate.content) |content| for (content.parts) |part| {
            if (part.functionCall) |call| {
                try self.addCall(call.id, call.name, call.args, part.thoughtSignature orelse "");
                self.calls.lockPointers();
                defer self.calls.unlockPointers();
                const added = self.calls.items[self.calls.items.len - 1];
                out.toolCallStart(added.id, added.name);
                if (added.args.len > 0) out.toolCallDelta(added.id, added.args);
                continue;
            }
            if (part.thoughtSignature) |signature| if (signature.len > 0) {
                self.text_signature.clearRetainingCapacity();
                try self.text_signature.appendSlice(self.gpa, signature);
            };
            const text = part.text orelse continue;
            if (text.len == 0) continue;
            if (part.thought orelse false) out.thinkingDelta(text) else out.textDelta(text);
        };
        if (candidate.finishReason) |reason| {
            self.finish = finish_reasons.get(reason) orelse other: {
                self.diagnostics.print("finish reason: {s}", .{reason});
                break :other .other;
            };
        }
        return false;
    }

    fn addCall(
        self: *Parser,
        id: ?[]const u8,
        name: []const u8,
        args: ?std.json.Value,
        signature: []const u8,
    ) provider.StreamError!void {
        if (name.len == 0) return self.diagnostics.fail("a tool call has no name", .{});
        const given = id orelse "";
        const call_id = if (given.len > 0)
            try self.gpa.dupe(u8, given)
        else if (self.response_id.items.len > 0)
            try self.gpa.print("call_{s}_{d}", .{ self.response_id.items, self.calls.items.len })
        else
            try self.gpa.print("call_{d}", .{synthetic_calls.fetchAdd(1, .monotonic)});
        errdefer self.gpa.free(call_id);
        const own_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(own_name);
        const own_args = if (args) |value| switch (value) {
            .object => try std.json.Stringify.valueAlloc(self.gpa, value, .{}),
            else => try self.gpa.dupe(u8, "{}"),
        } else try self.gpa.dupe(u8, "{}");
        errdefer self.gpa.free(own_args);
        const own_signature = try self.gpa.dupe(u8, signature);
        errdefer self.gpa.free(own_signature);
        try self.calls.append(self.gpa, .{
            .id = call_id,
            .name = own_name,
            .args = own_args,
            .signature = own_signature,
        });
    }

    fn writeState(self: *const Parser, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var json: std.json.Stringify = .{ .writer = writer };
        try json.beginArray();
        try json.write(self.text_signature.items);
        for (self.calls.items) |call| try json.write(call.signature);
        try json.endArray();
    }

    /// Hands the usage, the signatures as state and the tool calls to the
    /// sink and returns how the reply ended.
    pub fn end(self: *Parser, out: provider.StreamSink) provider.StreamError!provider.Finish {
        // A reply that ended badly was billed too.
        self.usage.report(out);
        const finish = self.finish orelse {
            return self.diagnostics.failRetryable("the stream ended before the reply finished", .{});
        };

        var kept = self.text_signature.items.len > 0;
        for (self.calls.items) |call| kept = kept or call.signature.len > 0;
        if (kept) {
            var state: std.Io.Writer.Allocating = .init(self.gpa);
            defer state.deinit();
            self.writeState(&state.writer) catch return error.OutOfMemory;
            out.keepState(.{ .shape = .gemini, .json = state.written() });
        }

        self.calls.lockPointers();
        defer self.calls.unlockPointers();
        for (self.calls.items) |call| {
            out.toolCall(.{ .id = call.id, .name = call.name, .args_json = call.args });
        }
        return if (finish == .stop and self.calls.items.len > 0) .tool_calls else finish;
    }
};

const testing = std.testing;
const Recorder = http.Recorder;

const test_model: models.Entry = .{
    .name = "gemini",
    .id = "gemini-4",
    .provider = "fake",
    .shape = .gemini,
    .levels = .init(.{ .off = null, .low = "low", .medium = "medium", .high = "high", .max = "xhigh" }),
    .max_output = 65536,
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
    const config = body.get("generationConfig").?.object;
    try testing.expectEqualStrings("application/json", config.get("responseMimeType").?.string);
    try http.expectJson("{\"type\":\"object\"}", config.get("responseJsonSchema").?);
}

test "the body holds the system prompt, the contents by role, the tools and the thinking level" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "call_1", .name = "read", .args_json = "{\"path\":\"a.txt\"}" },
        .{ .id = "call_2", .name = "bash", .args_json = "not json" },
    };
    const state: provider.State = .{ .shape = .gemini, .model = "fake/gemini", .json = "[\"sigT\",\"sig1\",\"\"]" };
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "read them" } },
        .{ .post = .{ .name = "job_end", .text = "job 1 ended" } },
        .{ .assistant = .{ .text = "on it", .thinking = "plan", .tool_calls = &calls, .state = state } },
        .{ .tool_result = .{ .call_id = "call_1", .text = "apple" } },
        .{ .tool_result = .{ .call_id = "call_2", .text = "ok" } },
        .{ .assistant = .{ .text = "done", .tool_calls = &.{} } },
        .{ .summary = "earlier" },
    };
    const body = try http.bodyOf(@This(), arena, .{
        .system = "be brief",
        .messages = &messages,
        .tools = try tools.definitionsOf(arena, &tools.builtin),
        .model = &test_model,
        .level = .max,
    });

    try http.expectJson("{\"parts\":[{\"text\":\"be brief\"}]}", body.get("systemInstruction").?);
    const contents = body.get("contents").?.array.items;
    try testing.expectEqual(5, contents.len);
    try http.expectJson(
        "{\"role\":\"user\",\"parts\":[{\"text\":\"read them\"}," ++
            "{\"text\":\"<message name=\\\"job_end\\\">job 1 ended</message>\"}]}",
        contents[0],
    );
    try http.expectJson(
        "{\"role\":\"model\",\"parts\":[{\"text\":\"on it\",\"thoughtSignature\":\"sigT\"}," ++
            "{\"functionCall\":{\"id\":\"call_1\",\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}," ++
            "\"thoughtSignature\":\"sig1\"}," ++
            "{\"functionCall\":{\"id\":\"call_2\",\"name\":\"bash\",\"args\":{}}}]}",
        contents[1],
    );
    try http.expectJson(
        "{\"role\":\"user\",\"parts\":[{\"functionResponse\":{\"id\":\"call_1\",\"name\":\"read\"," ++
            "\"response\":{\"output\":\"apple\"}}}," ++
            "{\"functionResponse\":{\"id\":\"call_2\",\"name\":\"bash\",\"response\":{\"output\":\"ok\"}}}]}",
        contents[2],
    );
    try http.expectJson("{\"role\":\"model\",\"parts\":[{\"text\":\"done\"}]}", contents[3]);
    try testing.expectEqualStrings("user", contents[4].object.get("role").?.string);

    const declarations = body.get("tools").?.array.items[0].object.get("functionDeclarations").?.array.items;
    try testing.expectEqual(tools.builtin.len, declarations.len);
    for (tools.builtin, declarations) |definition, declaration| {
        try testing.expectEqualStrings(definition.name, declaration.object.get("name").?.string);
        const schema = declaration.object.get("parametersJsonSchema").?.object;
        try testing.expectEqualStrings("object", schema.get("type").?.string);
    }
    try http.expectJson(
        "{\"maxOutputTokens\":65536,\"thinkingConfig\":{\"thinkingLevel\":\"xhigh\",\"includeThoughts\":true}}",
        body.get("generationConfig").?,
    );

    // Mapping off to a thinkingLevel sends includeThoughts = false.
    var off_model = test_model;
    off_model.levels.set(.off, "minimal");
    const off_body = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = messages[0..1],
        .tools = .empty,
        .model = &off_model,
        .level = .off,
    });
    try http.expectJson(
        "{\"maxOutputTokens\":65536,\"thinkingConfig\":{\"thinkingLevel\":\"minimal\",\"includeThoughts\":false}}",
        off_body.get("generationConfig").?,
    );
}

test "a body without a system prompt, tools, limit or level leaves those fields out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const plain: models.Entry = .{ .name = "p", .id = "p", .provider = "fake", .shape = .gemini, .max_output = 0 };
    const messages = [_]provider.Message{ .{ .user = .{ .text = "" } }, .{ .user = .{ .text = "hi" } } };
    const body = try http.bodyOf(@This(), arena_state.allocator(), .{
        .system = "",
        .messages = &messages,
        .tools = .empty,
        .model = &plain,
    });
    try testing.expectEqual(1, body.count());
    try http.expectJson("[{\"role\":\"user\",\"parts\":[{\"text\":\"hi\"}]}]", body.get("contents").?);
}

test "calls without a signature get a stand-in on the first, and escaped signatures survive round-trip" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = [_]provider.ToolCall{
        .{ .id = "a", .name = "read", .args_json = "{}" },
        .{ .id = "b", .name = "read", .args_json = "{}" },
    };
    const foreign: provider.State = .{ .shape = .gemini, .model = "fake/other", .json = "[\"\",\"sig\"]" };
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "go" } },
        .{ .assistant = .{ .text = "", .tool_calls = &calls, .state = foreign } },
    };
    const body = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &messages,
        .tools = .empty,
        .model = &test_model,
    });
    const parts = body.get("contents").?.array.items[1].object.get("parts").?.array.items;
    try testing.expectEqual(2, parts.len);
    try testing.expectEqualStrings(skip_signature, parts[0].object.get("thoughtSignature").?.string);
    try testing.expectEqual(null, parts[1].object.get("thoughtSignature"));

    // State with an escaped text signature and empty call signature still falls back on call 1.
    const escaped: provider.State = .{
        .shape = .gemini,
        .model = "fake/gemini",
        .json = "[\"a\\/b\\\\c\\u003d\",\"\"]",
    };
    const escaped_messages = [_]provider.Message{
        .{ .user = .{ .text = "go" } },
        .{ .assistant = .{ .text = "ok", .tool_calls = calls[0..1], .state = escaped } },
    };
    const escaped_body = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &escaped_messages,
        .tools = .empty,
        .model = &test_model,
    });
    const escaped_parts = escaped_body.get("contents").?.array.items[1].object.get("parts").?.array.items;
    try testing.expectEqualStrings("a/b\\c=", escaped_parts[0].object.get("thoughtSignature").?.string);
    try testing.expectEqualStrings(skip_signature, escaped_parts[1].object.get("thoughtSignature").?.string);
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
        "[{\"text\":\"what is [image 1]?\\n\\n<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"inlineData\":{\"mimeType\":\"image/png\",\"data\":\"iVBO\"}}," ++
            "{\"text\":\"\\n</attachment>\"}]",
        seen.get("contents").?.array.items[0].object.get("parts").?,
    );
    try http.expectJson(
        "[{\"text\":\"what is [image 1]?\\n" ++ provider.image_left_out ++ "\"}]",
        blind.get("contents").?.array.items[0].object.get("parts").?,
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
        "[{\"text\":\"<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"inlineData\":{\"mimeType\":\"image/png\",\"data\":\"iVBO\"}}," ++
            "{\"text\":\"\\n</attachment>\\n\\n<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"inlineData\":{\"mimeType\":\"image/jpeg\",\"data\":\"/9j/\"}}," ++
            "{\"text\":\"\\n</attachment>\"}]",
        only_seen.get("contents").?.array.items[0].object.get("parts").?,
    );
}

test "tool result images go in the function response, or become a note without vision" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const images = [_]Image{.{ .media_type = "image/png", .data = "iVBO" }};
    const calls = [_]provider.ToolCall{.{ .id = "c", .name = "read", .args_json = "{}" }};
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "look" } },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "c", .text = "a.png", .images = &images } },
    };
    var seeing = test_model;
    seeing.images = true;
    const seen = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &messages,
        .tools = .empty,
        .model = &seeing,
    });
    try http.expectJson(
        "{\"functionResponse\":{\"id\":\"c\",\"name\":\"read\",\"response\":{\"output\":\"a.png\"}," ++
            "\"parts\":[{\"inlineData\":{\"mimeType\":\"image/png\",\"data\":\"iVBO\"}}]}}",
        seen.get("contents").?.array.items[2].object.get("parts").?.array.items[0],
    );

    const blind = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &messages,
        .tools = .empty,
        .model = &test_model,
    });
    const part = blind.get("contents").?.array.items[2].object.get("parts").?.array.items[0].object;
    const response = part.get("functionResponse").?.object;
    try testing.expectEqual(null, response.get("parts"));
    try testing.expectEqualStrings(
        "a.png\n" ++ provider.image_left_out,
        response.get("response").?.object.get("output").?.string,
    );
}

test "a recorded reply streams its thoughts and text and keeps the signature of the text" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(
        provider.Finish.stop,
        try http.replay(Parser, &recorder, @embedFile("testdata/gemini_thinking.sse")),
    );
    try testing.expectStringStartsWith(recorder.thinking.items, "**Defining the Constraints**");
    try testing.expectEqualStrings("Hi there, friend!", recorder.text.items);
    try testing.expectEqual(provider.Usage{ .input = 37, .output = 9 + 223 }, recorder.usage.?);
    const state = recorder.state.?;
    try testing.expectEqual(models.Shape.gemini, state.shape);
    var sigs: Signatures = undefined;
    sigs.init(state.json);
    defer sigs.deinit();
    try testing.expectStringStartsWith(sigs.next().?, "\"Et");
    try testing.expectEqual(null, sigs.next());
}

test "recorded parallel calls reach the sink and the signature of the first goes back with it" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(
        provider.Finish.tool_calls,
        try http.replay(Parser, &recorder, @embedFile("testdata/gemini_tools.sse")),
    );
    try testing.expectEqual(2, recorder.calls.items.len);
    try testing.expectEqualStrings("call_13520620075233677659", recorder.calls.items[0].id);
    try testing.expectEqualStrings("read", recorder.calls.items[0].name);
    try testing.expectEqualStrings("{\"path\":\"a.txt\"}", recorder.calls.items[0].args_json);
    try testing.expectEqualStrings("call_13520620075233681236", recorder.calls.items[1].id);
    try testing.expectEqualStrings("{\"path\":\"b.txt\"}", recorder.calls.items[1].args_json);
    try testing.expectEqual(provider.Usage{ .input = 98, .output = 40 + 46 }, recorder.usage.?);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var state = recorder.state.?;
    state.model = "fake/gemini";
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "read" } },
        .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = state } },
    };
    const body = try http.bodyOf(@This(), arena_state.allocator(), .{
        .system = "",
        .messages = &messages,
        .tools = .empty,
        .model = &test_model,
    });
    const parts = body.get("contents").?.array.items[1].object.get("parts").?.array.items;
    try testing.expectStringStartsWith(parts[0].object.get("thoughtSignature").?.string, "EsAC");
    try testing.expectEqual(null, parts[1].object.get("thoughtSignature"));
}

test "finish reasons map to Finish variants and unknown ones report their name" {
    const cases = [_]struct { []const u8, provider.Finish }{
        .{ "{\"candidates\":[{\"content\":null,\"finishReason\":\"STOP\"}]}", .stop },
        .{ "{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]}", .length },
        .{ "{\"candidates\":[{\"finishReason\":\"SAFETY\"}]}", .filtered },
        .{ "{\"promptFeedback\":{\"blockReason\":\"OTHER\"}}", .filtered },
        .{ "{\"candidates\":[{\"finishReason\":\"MALFORMED_FUNCTION_CALL\"}]}", .other },
    };
    for (cases) |case| {
        var diagnostics: Diagnostics = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        _ = try parser.apply(case[0], recorder.sink());
        try testing.expectEqual(case[1], try parser.end(recorder.sink()));
        if (case[1] == .other) {
            try testing.expectEqualStrings("finish reason: MALFORMED_FUNCTION_CALL", diagnostics.message());
        }
    }
}

test "cached prompt tokens are reported apart from the other input" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    _ = try http.replay(
        Parser,
        &recorder,
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"a\",\"thought\":null}]}," ++
            "\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":100," ++
            "\"cachedContentTokenCount\":40,\"candidatesTokenCount\":5}}\n\n",
    );
    try testing.expectEqual(provider.Usage{ .input = 60, .output = 5, .cache_read = 40 }, recorder.usage.?);
    try testing.expectEqual(null, recorder.state);
}

test "a call without an id gets a unique one and a stream that ends early runs no calls" {
    const no_id =
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{}}}]}," ++
        "\"finishReason\":\"STOP\"}]}\n\n";
    var first: Recorder = .{ .gpa = testing.allocator };
    defer first.deinit();
    _ = try http.replay(Parser, &first, no_id);
    var second: Recorder = .{ .gpa = testing.allocator };
    defer second.deinit();
    _ = try http.replay(Parser, &second, no_id);
    try testing.expect(first.calls.items[0].id.len > 0);
    try testing.expect(!std.mem.eql(u8, first.calls.items[0].id, second.calls.items[0].id));

    var with_rid: Recorder = .{ .gpa = testing.allocator };
    defer with_rid.deinit();
    _ = try http.replay(
        Parser,
        &with_rid,
        "data: {\"responseId\":\"resp42\",\"candidates\":[{\"content\":{\"parts\":" ++
            "[{\"functionCall\":{\"name\":\"read\",\"args\":{}}}]},\"finishReason\":\"STOP\"}]}\n\n",
    );
    try testing.expectEqualStrings("call_resp42_0", with_rid.calls.items[0].id);

    var cut: Recorder = .{ .gpa = testing.allocator };
    defer cut.deinit();
    try testing.expectError(error.Provider, http.replay(
        Parser,
        &cut,
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{}}}]}}]," ++
            "\"usageMetadata\":{\"promptTokenCount\":4}}\n\n",
    ));
    try testing.expectEqual(0, cut.calls.items.len);
    try testing.expectEqual(provider.Usage{ .input = 4 }, cut.usage.?);
}

test "error events, a call without a name and a chunk that is not JSON are errors with a detail" {
    for ([_][]const u8{
        \\data: {"error":{"code":503,"message":"model overloaded"}}
        \\
        \\
        ,
        \\data: {"candidates":[{"content":{"parts":[{"functionCall":{"args":{}}}]}}]}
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

test "gemini functionCall chunks stream tool_call_start and tool_call_delta before end" {
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expect(!try parser.apply(
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":" ++
            "{\"id\":\"g_1\",\"name\":\"display\",\"args\":{\"title\":\"hi\"}}}]}}]}",
        recorder.sink(),
    ));
    try testing.expectEqual(1, recorder.call_starts.items.len);
    try testing.expectEqualStrings("g_1", recorder.call_starts.items[0].id);
    try testing.expectEqualStrings("display", recorder.call_starts.items[0].name);
    try testing.expectEqual(1, recorder.call_deltas.items.len);
    try testing.expectEqualStrings("g_1", recorder.call_deltas.items[0].id);
    try testing.expect(recorder.call_deltas.items[0].delta.len > 0);
    try testing.expectEqual(0, recorder.calls.items.len);
}

test "gemini serializes mixed attachments and preserves prompt regressions" {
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
    const parts = mixed.get("contents").?.array.items[0].object.get("parts").?.array.items;
    try fx.expectMixedParts(parts);
    try testing.expectEqualStrings("image/png", parts[1].object.get("inlineData").?.object.get("mimeType").?.string);
    try testing.expectEqualStrings("AQID", parts[1].object.get("inlineData").?.object.get("data").?.string);
    try testing.expectEqualStrings("image/jpeg", parts[3].object.get("inlineData").?.object.get("mimeType").?.string);
    try testing.expectEqualStrings("BAUG", parts[3].object.get("inlineData").?.object.get("data").?.string);

    const no_img = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.mixed_attachment_prompt }},
        .tools = .empty,
        .model = &txt_model,
    });
    const no_img_parts = no_img.get("contents").?.array.items[0].object.get("parts").?.array.items;
    try testing.expectEqual(@as(usize, 1), no_img_parts.len);
    try fx.expectMixedText(no_img_parts[0].object.get("text").?.string);

    const plain = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.plain_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    try testing.expectEqualStrings(
        "plain hello",
        plain.get("contents").?.array.items[0].object.get("parts").?.array.items[0].object.get("text").?.string,
    );

    const voice = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.voice_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    try testing.expectEqualStrings(
        "typed <transcript>\nspoken\n</transcript>",
        voice.get("contents").?.array.items[0].object.get("parts").?.array.items[0].object.get("text").?.string,
    );

    const img_only = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.image_only_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    const img_parts = img_only.get("contents").?.array.items[0].object.get("parts").?.array.items;
    try testing.expectEqual(@as(usize, 3), img_parts.len);
    try testing.expect(img_parts[1].object.get("inlineData") != null);
}

test "a tool result keeps the order of its text and images" {
    const fx = @import("testing.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sent = try fx.orderedRequests(@This(), arena, test_model, "contents");
    for (sent, [_][]const u8{
        fx.ordered_left_out,
        fx.ordered_numbered,
    }) |contents, expected| {
        const part = contents[contents.len - 1].object.get("parts").?.array.items[0].object;
        const response = part.get("functionResponse").?.object;
        try testing.expectEqualStrings(expected, response.get("response").?.object.get("output").?.string);
        const parts = response.get("parts") orelse continue;
        for ([_][]const u8{ "AAAA", "BBBB", "CCCC" }, parts.array.items) |data, image| {
            try testing.expectEqualStrings(data, image.object.get("inlineData").?.object.get("data").?.string);
        }
    }
}

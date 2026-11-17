//! A client for the OpenAI Responses API.

const std = @import("std");
const models = @import("../models.zig");
const provider = @import("../provider.zig");
const tools = @import("../tools.zig");
const http = @import("http.zig");

const Allocator = std.mem.Allocator;
const Diagnostics = provider.Diagnostics;

/// Sent with each request besides the headers of the provider.
pub const headers: []const std.http.Header = &.{};

/// Where the shape takes the credential by default.
pub const credential_header = models.defaultCredentialHeader(.openai_responses);

const incomplete_reasons: std.StaticStringMap(provider.Finish) = .initComptime(.{
    .{ "max_output_tokens", .length },
    .{ "content_filter", .filtered },
});

/// Writes the JSON body of a streaming Responses request.
pub fn writeBody(writer: *std.Io.Writer, request: provider.Request) std.Io.Writer.Error!void {
    const store = request.model.responses.store orelse false;
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("model");
    try json.write(request.model.id);
    try json.objectField("stream");
    try json.write(true);
    try json.objectField("store");
    try json.write(store);
    if (!store) {
        // Without a stored reply, the reasoning can only come back in the next request.
        try json.objectField("include");
        try json.write(.{"reasoning.encrypted_content"});
    }
    if (request.system.len > 0) {
        try json.objectField("instructions");
        try json.write(request.system);
    }
    if (request.model.max_output > 0) {
        try json.objectField("max_output_tokens");
        try json.write(request.model.max_output);
    }
    if (request.model.levels.get(request.level)) |effort| {
        try json.objectField("reasoning");
        if (request.level == .off) {
            try json.write(.{ .effort = effort });
        } else {
            try json.write(.{ .effort = effort, .summary = "auto" });
        }
    }

    try json.objectField("input");
    try json.beginArray();
    for (request.messages) |message| switch (message) {
        .user => |text| if (text.len > 0) try writeMessage(&json, "user", &.{text}),
        // The format has no role for an event, so it goes as a marked user message.
        .event => |event| try writeMessage(&json, "user", &.{ "<event source=\"", event.source, "\">", event.text, "</event>" }),
        .tool_result => |result| try json.write(.{ .type = "function_call_output", .call_id = result.call_id, .output = result.text }),
        .assistant => |assistant| try writeReply(&json, assistant, request.model),
    };
    try json.endArray();

    try json.objectField("tools");
    try json.beginArray();
    for (request.tools) |tool| {
        try json.beginObject();
        try json.objectField("type");
        try json.write("function");
        try json.objectField("name");
        try json.write(tool.name);
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("parameters");
        try json.print("{s}", .{tool.parameters_json});
        try json.objectField("strict");
        try json.write(false);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// Writes the text and the calls of a reply, with the reasoning of the
/// state where the reply had it. The state is an array of reasoning items
/// and the markers "message" and "function_call", in the order of the reply.
fn writeReply(json: *std.json.Stringify, assistant: provider.Assistant, model: *const models.Entry) std.Io.Writer.Error!void {
    var text_written = assistant.text.len == 0;
    var calls_written: usize = 0;
    // The API rejects reasoning without an item after it, so reasoning waits for the next item written.
    var pending: []const u8 = "";
    if (http.stateItems(assistant, model).len > 0) {
        const state = assistant.state.?.json;
        var buffer: [256]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        var scanner: std.json.Scanner = .initCompleteInput(fixed.allocator(), state);
        defer scanner.deinit();
        if ((scanner.next() catch .end_of_document) == .array_begin) while (true) {
            switch (scanner.peekNextTokenType() catch break) {
                .object_begin => {
                    const start = if (pending.len > 0) pending.ptr - state.ptr else scanner.cursor;
                    scanner.skipValue() catch break;
                    pending = state[start..scanner.cursor];
                },
                .string => {
                    const marker = switch (scanner.next() catch break) {
                        .string => |marker| marker,
                        else => break,
                    };
                    if (std.mem.eql(u8, marker, "message") and !text_written) {
                        try writeRaw(json, &pending);
                        try writeMessage(json, "assistant", &.{assistant.text});
                        text_written = true;
                    } else if (std.mem.eql(u8, marker, "function_call") and calls_written < assistant.tool_calls.len) {
                        try writeRaw(json, &pending);
                        try writeCall(json, assistant.tool_calls[calls_written]);
                        calls_written += 1;
                    } else pending = "";
                },
                else => break,
            }
        };
    }
    if (!text_written or calls_written < assistant.tool_calls.len) try writeRaw(json, &pending);
    if (!text_written) try writeMessage(json, "assistant", &.{assistant.text});
    for (assistant.tool_calls[calls_written..]) |call| try writeCall(json, call);
}

/// Writes `pending` as items of the array and empties it.
fn writeRaw(json: *std.json.Stringify, pending: *[]const u8) std.Io.Writer.Error!void {
    if (pending.len == 0) return;
    try json.beginWriteRaw();
    try json.writer.writeAll(pending.*);
    json.endWriteRaw();
    pending.* = "";
}

fn writeCall(json: *std.json.Stringify, call: provider.ToolCall) std.Io.Writer.Error!void {
    try json.write(.{
        .type = "function_call",
        .call_id = call.id,
        .name = call.name,
        .arguments = if (http.isObject(call.args_json)) call.args_json else "{}",
    });
}

/// Writes a message whose content is the parts joined.
fn writeMessage(json: *std.json.Stringify, role: []const u8, parts: []const []const u8) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("role");
    try json.write(role);
    try json.objectField("content");
    try http.writeString(json, parts);
    try json.endObject();
}

const Item = struct {
    type: []const u8 = "",
    id: []const u8 = "",
    call_id: []const u8 = "",
    name: []const u8 = "",
    arguments: []const u8 = "",
    encrypted_content: ?[]const u8 = null,
    summary: []const struct { type: []const u8 = "summary_text", text: []const u8 = "" } = &.{},
};

const Event = struct {
    type: []const u8,
    output_index: usize = 0,
    summary_index: usize = 0,
    item: ?Item = null,
    delta: []const u8 = "",
    arguments: ?[]const u8 = null,
    response: ?struct {
        status: []const u8 = "",
        incomplete_details: ?struct { reason: []const u8 = "" } = null,
        usage: ?struct {
            /// Includes the cached tokens and those written to the cache.
            input_tokens: u64 = 0,
            input_tokens_details: ?struct { cached_tokens: u64 = 0, cache_write_tokens: u64 = 0 } = null,
            /// Includes the reasoning tokens.
            output_tokens: u64 = 0,
        } = null,
        @"error": ?std.json.Value = null,
    } = null,
    message: ?[]const u8 = null,
    @"error": ?std.json.Value = null,
};

/// Reads the server-sent events of one streamed reply.
pub const Parser = struct {
    gpa: Allocator,
    /// Holds the parsed event; reset for each line.
    arena: std.heap.ArenaAllocator,
    calls: std.ArrayList(Call) = .empty,
    /// The state, without its closing bracket. See `writeReply`.
    state: std.Io.Writer.Allocating,
    has_reasoning: bool = false,
    /// The output and summary index of the last summary text.
    summary: ?[2]usize = null,
    finish: ?provider.Finish = null,
    usage: http.UsageReport = .{},
    diagnostics: *Diagnostics,

    const Call = struct {
        output_index: usize,
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        arguments: std.ArrayList(u8) = .empty,
    };

    pub fn init(gpa: Allocator, diagnostics: *Diagnostics) Parser {
        return .{ .gpa = gpa, .arena = .init(gpa), .state = .init(gpa), .diagnostics = diagnostics };
    }

    pub fn deinit(self: *Parser) void {
        for (self.calls.items) |*call| {
            call.id.deinit(self.gpa);
            call.name.deinit(self.gpa);
            call.arguments.deinit(self.gpa);
        }
        self.calls.deinit(self.gpa);
        self.state.deinit();
        self.arena.deinit();
    }

    /// Applies one line of the event stream. Returns true when the reply has ended.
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
        const Kind = enum {
            @"response.output_item.added",
            @"response.output_item.done",
            @"response.output_text.delta",
            @"response.refusal.delta",
            @"response.reasoning_summary_text.delta",
            @"response.function_call_arguments.delta",
            @"response.function_call_arguments.done",
            @"response.completed",
            @"response.incomplete",
            @"response.failed",
            @"error",
        };
        switch (std.meta.stringToEnum(Kind, event.type) orelse return false) {
            .@"response.output_text.delta", .@"response.refusal.delta" => if (event.delta.len > 0) out.textDelta(event.delta),
            .@"response.reasoning_summary_text.delta" => if (event.delta.len > 0) {
                const at: [2]usize = .{ event.output_index, event.summary_index };
                if (self.summary) |last| if (!std.mem.eql(usize, &last, &at)) out.thinkingDelta("\n\n");
                self.summary = at;
                out.thinkingDelta(event.delta);
            },
            .@"response.output_item.added" => {
                const item = event.item orelse return false;
                if (std.mem.eql(u8, item.type, "function_call")) try self.setCall(event.output_index, item);
            },
            .@"response.function_call_arguments.delta" => if (self.callAt(event.output_index)) |call| {
                try call.arguments.appendSlice(self.gpa, event.delta);
            },
            .@"response.function_call_arguments.done" => if (self.callAt(event.output_index)) |call| if (event.arguments) |arguments| {
                call.arguments.clearRetainingCapacity();
                try call.arguments.appendSlice(self.gpa, arguments);
            },
            .@"response.output_item.done" => {
                const item = event.item orelse return false;
                if (std.mem.eql(u8, item.type, "function_call")) {
                    if (item.arguments.len > 0 and !(try std.json.validate(arena, item.arguments))) {
                        return self.diagnostics.fail("the arguments of the call of {s} are not JSON", .{item.name});
                    }
                    try self.setCall(event.output_index, item);
                    try self.keep("function_call");
                } else if (std.mem.eql(u8, item.type, "message")) {
                    try self.keep("message");
                } else if (std.mem.eql(u8, item.type, "reasoning")) {
                    const encrypted = item.encrypted_content orelse "";
                    if (encrypted.len == 0) return false;
                    try self.keep(.{ .type = "reasoning", .id = item.id, .summary = item.summary, .encrypted_content = encrypted });
                    self.has_reasoning = true;
                }
            },
            .@"response.completed", .@"response.incomplete" => {
                const response = event.response orelse return self.diagnostics.fail("the reply ended without a status", .{});
                self.addUsage(response.usage);
                if (std.mem.eql(u8, response.status, "completed")) {
                    self.finish = if (self.calls.items.len > 0) .tool_calls else .stop;
                } else {
                    const reason = if (response.incomplete_details) |details| details.reason else response.status;
                    self.finish = incomplete_reasons.get(reason) orelse other: {
                        self.diagnostics.print("incomplete: {s}", .{reason});
                        break :other .other;
                    };
                }
                return true;
            },
            .@"response.failed" => {
                const response = event.response orelse return self.diagnostics.fail("the reply failed", .{});
                self.addUsage(response.usage);
                return self.diagnostics.fail("{s}", .{try http.errorMessage(arena, response.@"error" orelse .{ .string = "the reply failed" })});
            },
            .@"error" => return self.diagnostics.fail("{s}", .{event.message orelse try http.errorMessage(arena, event.@"error" orelse .null)}),
        }
        return false;
    }

    /// Appends `value` to the state.
    fn keep(self: *Parser, value: anytype) Allocator.Error!void {
        const writer = &self.state.writer;
        writer.writeByte(if (self.state.written().len == 0) '[' else ',') catch return error.OutOfMemory;
        var json: std.json.Stringify = .{ .writer = writer };
        json.write(value) catch return error.OutOfMemory;
    }

    fn callAt(self: *Parser, output_index: usize) ?*Call {
        for (self.calls.items) |*known| {
            if (known.output_index == output_index) return known;
        }
        return null;
    }

    /// Records the call `item` at `output_index`, replacing what is known of it.
    fn setCall(self: *Parser, output_index: usize, item: Item) Allocator.Error!void {
        const found = self.callAt(output_index) orelse found: {
            try self.calls.append(self.gpa, .{ .output_index = output_index });
            break :found &self.calls.items[self.calls.items.len - 1];
        };
        found.id.clearRetainingCapacity();
        try found.id.appendSlice(self.gpa, item.call_id);
        found.name.clearRetainingCapacity();
        try found.name.appendSlice(self.gpa, item.name);
        if (item.arguments.len > 0) {
            found.arguments.clearRetainingCapacity();
            try found.arguments.appendSlice(self.gpa, item.arguments);
        }
    }

    fn addUsage(self: *Parser, usage: anytype) void {
        const seen = usage orelse return;
        const details = seen.input_tokens_details orelse @TypeOf(seen.input_tokens_details.?){};
        self.usage.counts = .{
            .input = seen.input_tokens -| details.cached_tokens -| details.cache_write_tokens,
            .output = seen.output_tokens,
            .cache_read = details.cached_tokens,
            .cache_write = details.cache_write_tokens,
        };
    }

    /// Hands the usage, the encrypted reasoning as state and the tool calls
    /// to the sink and returns how the reply ended.
    pub fn end(self: *Parser, out: provider.StreamSink) provider.StreamError!provider.Finish {
        // A reply that ended badly was billed too.
        self.usage.report(out);
        const finish = self.finish orelse return self.diagnostics.fail("the stream ended before the reply finished", .{});

        if (self.has_reasoning) {
            self.state.writer.writeByte(']') catch return error.OutOfMemory;
            out.keepState(.{ .shape = .openai_responses, .json = self.state.written() });
        }
        for (self.calls.items) |known| {
            const args = if (known.arguments.items.len > 0) known.arguments.items else "{}";
            out.toolCall(.{ .id = known.id.items, .name = known.name.items, .args_json = args });
        }
        return finish;
    }
};

const testing = std.testing;
const Recorder = http.Recorder;
const expectJson = http.expectJson;

const test_model: models.Entry = .{
    .name = "gpt",
    .id = "gpt-test",
    .provider = "fake",
    .shape = .openai_responses,
    .levels = .init(.{ .off = "none", .low = "low", .medium = "medium", .high = "high", .max = null }),
    .max_output = 4096,
};

test "the body holds the model, the instructions, the input items in order and the tools, and is not stored" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "call_A", .name = "read", .args_json = "{\"path\":\"a\"}" },
        .{ .id = "call_B", .name = "read", .args_json = "[1]" },
    };
    const state: provider.State = .{ .shape = .openai_responses, .model = "fake/gpt", .json = "[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"enc\"}]" };
    const messages = [_]provider.Message{
        .{ .user = "read them" },
        .{ .assistant = .{ .text = "Reading.", .thinking = "hm", .tool_calls = &calls, .state = state } },
        .{ .tool_result = .{ .call_id = "call_A", .text = "A" } },
        .{ .tool_result = .{ .call_id = "call_B", .text = "B" } },
        .{ .event = .{ .source = "bash", .text = "job 1 \"x\" ended" } },
    };
    const body = try http.bodyOf(@This(), arena, .{ .system = "be brief", .messages = &messages, .tools = &tools.definitions, .model = &test_model });

    try testing.expectEqualStrings("gpt-test", body.get("model").?.string);
    try testing.expect(body.get("stream").?.bool);
    try testing.expect(!body.get("store").?.bool);
    try expectJson("[\"reasoning.encrypted_content\"]", body.get("include").?);
    try testing.expectEqualStrings("be brief", body.get("instructions").?.string);
    try testing.expectEqual(@as(i64, 4096), body.get("max_output_tokens").?.integer);

    const input = body.get("input").?.array.items;
    try testing.expectEqual(@as(usize, 8), input.len);
    try expectJson("{\"role\":\"user\",\"content\":\"read them\"}", input[0]);
    // The encrypted reasoning goes back unchanged, before the reply.
    try expectJson("{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"enc\"}", input[1]);
    try expectJson("{\"role\":\"assistant\",\"content\":\"Reading.\"}", input[2]);
    try expectJson("{\"type\":\"function_call\",\"call_id\":\"call_A\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}", input[3]);
    // Arguments that are not one JSON object go as an empty object.
    try expectJson("{\"type\":\"function_call\",\"call_id\":\"call_B\",\"name\":\"read\",\"arguments\":\"{}\"}", input[4]);
    try expectJson("{\"type\":\"function_call_output\",\"call_id\":\"call_A\",\"output\":\"A\"}", input[5]);
    try expectJson("{\"type\":\"function_call_output\",\"call_id\":\"call_B\",\"output\":\"B\"}", input[6]);
    try expectJson("{\"role\":\"user\",\"content\":\"<event source=\\\"bash\\\">job 1 \\\"x\\\" ended</event>\"}", input[7]);

    const sent_tools = body.get("tools").?.array.items;
    try testing.expectEqual(tools.definitions.len, sent_tools.len);
    for (tools.definitions, sent_tools) |definition, tool| {
        try testing.expectEqualStrings("function", tool.object.get("type").?.string);
        try testing.expect(!tool.object.get("strict").?.bool);
        try testing.expectEqualStrings(definition.name, tool.object.get("name").?.string);
        try testing.expectEqualStrings(definition.description, tool.object.get("description").?.string);
        try testing.expectEqualStrings("object", tool.object.get("parameters").?.object.get("type").?.string);
    }
}

test "a stored reply asks for no encrypted reasoning, and an empty system prompt and empty text are left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var stored = test_model;
    stored.responses = .{ .store = true };
    stored.max_output = 0;
    const messages = [_]provider.Message{
        .{ .user = "a" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{} } },
        .{ .user = "b" },
    };
    const body = try http.bodyOf(@This(), arena, .{ .system = "", .messages = &messages, .tools = &.{}, .model = &stored });
    try testing.expect(body.get("store").?.bool);
    try testing.expect(body.get("include") == null);
    try testing.expect(body.get("instructions") == null);
    try testing.expect(body.get("max_output_tokens") == null);
    try expectJson("[{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"b\"}]", body.get("input").?);
}

test "reasoning of another shape or another model, or of a reply with nothing after it, does not go back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const reasoning = "[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"enc\"}]";
    const messages = [_]provider.Message{
        .{ .user = "a" },
        .{ .assistant = .{ .text = "b", .tool_calls = &.{}, .state = .{ .shape = .anthropic_messages, .model = "fake/gpt", .json = "[{\"type\":\"thinking\"}]" } } },
        .{ .assistant = .{ .text = "c", .tool_calls = &.{}, .state = .{ .shape = .openai_responses, .model = "fake/other", .json = reasoning } } },
        .{ .assistant = .{ .text = "", .tool_calls = &.{}, .state = .{ .shape = .openai_responses, .model = "fake/gpt", .json = reasoning } } },
    };
    const body = try http.bodyOf(@This(), arena, .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    try expectJson("[{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"assistant\",\"content\":\"b\"},{\"role\":\"assistant\",\"content\":\"c\"}]", body.get("input").?);
}

test "reasoning goes back between the text and the calls in the order that the reply gave them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "call_A", .name = "read", .args_json = "{}" },
        .{ .id = "call_B", .name = "read", .args_json = "{}" },
    };
    const state: provider.State = .{ .shape = .openai_responses, .model = "fake/gpt", .json = "[{\"type\":\"reasoning\",\"id\":\"rs_1\"},\"message\",{\"type\":\"reasoning\",\"id\":\"rs_2\"},\"function_call\"]" };
    const messages = [_]provider.Message{ .{ .user = "a" }, .{ .assistant = .{ .text = "t", .tool_calls = &calls, .state = state } } };
    const body = try http.bodyOf(@This(), arena, .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    const input = body.get("input").?.array.items;
    try testing.expectEqual(@as(usize, 6), input.len);
    try testing.expectEqualStrings("rs_1", input[1].object.get("id").?.string);
    try testing.expectEqualStrings("assistant", input[2].object.get("role").?.string);
    try testing.expectEqualStrings("rs_2", input[3].object.get("id").?.string);
    try testing.expectEqualStrings("call_A", input[4].object.get("call_id").?.string);
    // A call that the state does not place goes after it.
    try testing.expectEqualStrings("call_B", input[5].object.get("call_id").?.string);
}

test "reasoning goes back only before an item that is written" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{.{ .id = "call_A", .name = "read", .args_json = "{}" }};
    const cases = [_]struct { json: []const u8, calls: []const provider.ToolCall, expected: []const u8 }{
        .{ .json = "[{\"id\":\"rs_1\"},\"message\",{\"id\":\"rs_2\"},\"message\"]", .calls = &.{}, .expected = "[{\"role\":\"user\",\"content\":\"a\"},{\"id\":\"rs_1\"},{\"role\":\"assistant\",\"content\":\"t\"}]" },
        .{ .json = "[{\"id\":\"rs_1\"},\"message\",{\"id\":\"rs_2\"}]", .calls = &.{}, .expected = "[{\"role\":\"user\",\"content\":\"a\"},{\"id\":\"rs_1\"},{\"role\":\"assistant\",\"content\":\"t\"}]" },
        .{
            .json = "[{\"id\":\"rs_1\"},\"message\",{\"id\":\"rs_2\"}]",
            .calls = &calls,
            .expected = "[{\"role\":\"user\",\"content\":\"a\"},{\"id\":\"rs_1\"},{\"role\":\"assistant\",\"content\":\"t\"},{\"id\":\"rs_2\"}," ++
                "{\"type\":\"function_call\",\"call_id\":\"call_A\",\"name\":\"read\",\"arguments\":\"{}\"}]",
        },
        .{
            .json = "[{\"id\":\"rs_1\"},\"message\",{\"id\":\"rs_2\"},\"message\",{\"id\":\"rs_3\"},\"function_call\"]",
            .calls = &calls,
            .expected = "[{\"role\":\"user\",\"content\":\"a\"},{\"id\":\"rs_1\"},{\"role\":\"assistant\",\"content\":\"t\"},{\"id\":\"rs_3\"}," ++
                "{\"type\":\"function_call\",\"call_id\":\"call_A\",\"name\":\"read\",\"arguments\":\"{}\"}]",
        },
    };
    for (cases) |case| {
        const state: provider.State = .{ .shape = .openai_responses, .model = "fake/gpt", .json = case.json };
        const messages = [_]provider.Message{ .{ .user = "a" }, .{ .assistant = .{ .text = "t", .tool_calls = case.calls, .state = state } } };
        const body = try http.bodyOf(@This(), arena, .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
        try expectJson(case.expected, body.get("input").?);
    }
}

test "a reasoning level asks for the effort that the model calls it and for a summary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]models.Level{ .low, .medium, .high }) |level| {
        const body = try http.bodyOf(@This(), arena, .{ .system = "", .messages = &.{}, .tools = &.{}, .model = &test_model, .level = level });
        try testing.expectEqualStrings(test_model.levels.get(level).?, body.get("reasoning").?.object.get("effort").?.string);
        try testing.expectEqualStrings("auto", body.get("reasoning").?.object.get("summary").?.string);
    }
    const off = try http.bodyOf(@This(), arena, .{ .system = "", .messages = &.{}, .tools = &.{}, .model = &test_model, .level = .off });
    try expectJson("{\"effort\":\"none\"}", off.get("reasoning").?);
    const body = try http.bodyOf(@This(), arena, .{ .system = "", .messages = &.{}, .tools = &.{}, .model = &test_model, .level = .max });
    try testing.expect(body.get("reasoning") == null);
}

test "a text reply reaches the sink with its usage, cached input apart" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder, @embedFile("testdata/openai_text.sse")));
    try testing.expectEqualStrings("Hello there!", recorder.text.items);
    try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
    try testing.expectEqual(provider.Usage{ .input = 412, .output = 12, .cache_read = 1536, .cache_write = 100 }, recorder.usage.?);
    try testing.expectEqual(null, recorder.state);
}

test "reasoning summaries and calls reach the sink, and the encrypted reasoning becomes the state" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(provider.Finish.tool_calls, try http.replay(Parser, &recorder, @embedFile("testdata/openai_tools.sse")));
    try testing.expectEqualStrings("Both files are needed.", recorder.thinking.items);
    try testing.expectEqualStrings("", recorder.text.items);
    try testing.expectEqual(@as(usize, 2), recorder.calls.items.len);
    try testing.expectEqualStrings("call_A", recorder.calls.items[0].id);
    try testing.expectEqualStrings("read", recorder.calls.items[0].name);
    try testing.expectEqualStrings("{\"path\": \"a.txt\"}", recorder.calls.items[0].args_json);
    try testing.expectEqualStrings("call_B", recorder.calls.items[1].id);
    try testing.expectEqualStrings("{}", recorder.calls.items[1].args_json);
    try testing.expectEqual(provider.Usage{ .input = 472, .output = 89 }, recorder.usage.?);

    const state = recorder.state.?;
    try testing.expectEqual(models.Shape.openai_responses, state.shape);
    try testing.expectEqualStrings(
        "[{\"type\":\"reasoning\",\"id\":\"rs_02\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"Both files are needed.\"}],\"encrypted_content\":\"gAAAAABoX2\"},\"function_call\",\"function_call\"]",
        state.json,
    );

    // The state goes back before the calls of its reply.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var kept = state;
    kept.model = "fake/gpt";
    const messages = [_]provider.Message{ .{ .user = "a" }, .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = kept } } };
    const body = try http.bodyOf(@This(), arena_state.allocator(), .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    const input = body.get("input").?.array.items;
    try testing.expectEqual(@as(usize, 4), input.len);
    try testing.expectEqualStrings("gAAAAABoX2", input[1].object.get("encrypted_content").?.string);
    try testing.expectEqualStrings("call_A", input[2].object.get("call_id").?.string);
}

test "reasoning without encrypted content is not kept" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning","summary":[]}}
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"rs_2","type":"reasoning","encrypted_content":"","summary":[]}}
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"rs_3","type":"reasoning","encrypted_content":null,"summary":[]}}
        \\data: {"type":"response.output_text.delta","output_index":2,"delta":"ok"}
        \\data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":3,"output_tokens":1}}}
    ));
    try testing.expectEqualStrings("ok", recorder.text.items);
    try testing.expectEqual(null, recorder.state);
}

test "an incomplete reply maps its reason to how the reply ended, and another reason is named" {
    const cases = [_]struct { []const u8, provider.Finish }{
        .{ "max_output_tokens", .length },
        .{ "content_filter", .filtered },
        .{ "other_reason", .other },
    };
    for (cases) |case| {
        var diagnostics: Diagnostics = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var buffer: [200]u8 = undefined;
        const event = try std.fmt.bufPrint(&buffer, "data: {{\"type\":\"response.incomplete\",\"response\":{{\"status\":\"incomplete\",\"incomplete_details\":{{\"reason\":\"{s}\"}},\"usage\":{{\"input_tokens\":5,\"output_tokens\":3}}}}}}", .{case[0]});

        try testing.expect(try parser.line(event, recorder.sink()));
        try testing.expectEqual(case[1], try parser.end(recorder.sink()));
        try testing.expectEqual(provider.Usage{ .input = 5, .output = 3 }, recorder.usage.?);
        if (case[1] == .other) {
            try testing.expectEqualStrings("incomplete: other_reason", diagnostics.message());
        }
    }
}

test "a stream that ends before the reply completes is an error" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectError(error.Provider, http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"c","name":"read","arguments":""}}
        \\data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{}"}
    ));
    try testing.expectEqual(@as(usize, 0), recorder.calls.items.len);
}

test "an error event, a failed response, bad call arguments and an event that is not JSON are errors with a detail" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "data: {\"type\":\"error\",\"code\":\"rate_limit_exceeded\",\"message\":\"Slow down\",\"param\":null}", "Slow down" },
        .{ "data: {\"type\":\"error\",\"error\":{\"message\":\"Overloaded\"}}", "Overloaded" },
        .{ "data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"The server failed\"}}}", "The server failed" },
        .{ "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}", "the arguments of the call of read are not JSON" },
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

test "unknown events are ignored" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder,
        \\event: response.web_search_call.searching
        \\data: {"type":"response.web_search_call.searching","output_index":0}
        \\data: {"type":"response.completed","response":{"status":"completed"}}
    ));
}

test "summary parts and reasoning items are apart in the thinking, and two reasoning items go back in order" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.tool_calls, try http.replay(Parser, &recorder,
        \\data: {"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":0,"delta":"a"}
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning","encrypted_content":"e1","summary":[{"type":"summary_text","text":"a"}]}}
        \\data: {"type":"response.output_text.delta","output_index":1,"delta":"t"}
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"msg_1","type":"message","role":"assistant","content":[]}}
        \\data: {"type":"response.reasoning_summary_text.delta","output_index":2,"summary_index":0,"delta":"b"}
        \\data: {"type":"response.reasoning_summary_text.delta","output_index":2,"summary_index":1,"delta":"c"}
        \\data: {"type":"response.output_item.done","output_index":2,"item":{"id":"rs_2","type":"reasoning","encrypted_content":"e2","summary":[]}}
        \\data: {"type":"response.output_item.done","output_index":3,"item":{"type":"function_call","call_id":"call_A","name":"read","arguments":"{}"}}
        \\data: {"type":"response.completed","response":{"status":"completed"}}
    ));
    try testing.expectEqualStrings("a\n\nb\n\nc", recorder.thinking.items);
    try testing.expectEqualStrings("t", recorder.text.items);

    var state = recorder.state.?;
    state.model = "fake/gpt";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const messages = [_]provider.Message{ .{ .user = "a" }, .{ .assistant = .{ .text = "t", .tool_calls = recorder.calls.items, .state = state } } };
    const body = try http.bodyOf(@This(), arena_state.allocator(), .{ .system = "", .messages = &messages, .tools = &.{}, .model = &test_model });
    const input = body.get("input").?.array.items;
    try testing.expectEqual(@as(usize, 5), input.len);
    try testing.expectEqualStrings("e1", input[1].object.get("encrypted_content").?.string);
    try testing.expectEqualStrings("t", input[2].object.get("content").?.string);
    try testing.expectEqualStrings("e2", input[3].object.get("encrypted_content").?.string);
    try testing.expectEqualStrings("call_A", input[4].object.get("call_id").?.string);
}

test "a refusal reaches the sink as text" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder,
        \\data: {"type":"response.refusal.delta","output_index":0,"content_index":0,"delta":"I can't help with that."}
        \\data: {"type":"response.completed","response":{"status":"completed"}}
    ));
    try testing.expectEqualStrings("I can't help with that.", recorder.text.items);
}

test "the arguments of a finished call replace the streamed ones" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.tool_calls, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_A","name":"read","arguments":""}}
        \\data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":\"x"}
        \\data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\"path\":\"a\"}"}
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_A","name":"read","arguments":""}}
        \\data: {"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","call_id":"call_B","name":"read","arguments":""}}
        \\data: {"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"path\":\"x\"}"}
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","call_id":"call_B","name":"read","arguments":"{\"path\":\"b\"}"}}
        \\data: {"type":"response.completed","response":{"status":"completed"}}
    ));
    try testing.expectEqual(@as(usize, 2), recorder.calls.items.len);
    try testing.expectEqualStrings("{\"path\":\"a\"}", recorder.calls.items[0].args_json);
    try testing.expectEqualStrings("{\"path\":\"b\"}", recorder.calls.items[1].args_json);
}

test "a call that the reply cut off reaches the sink with the arguments that came" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.length, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_A","name":"write","arguments":""}}
        \\data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":"}
        \\data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}
    ));
    try testing.expectEqual(@as(usize, 1), recorder.calls.items.len);
    try testing.expectEqualStrings("{\"path\":", recorder.calls.items[0].args_json);
}

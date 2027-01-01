//! A client for the OpenAI Responses API.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

const Image = @import("../protocol/content.zig").Image;
const protocol = @import("../protocol/protocol.zig");
const tools = @import("../tools/tools.zig");
const chaining = @import("chain.zig");
const Chain = chaining.Chain;
const http = @import("http.zig");
const models = @import("models.zig");
const provider = @import("provider.zig");
const Diagnostics = provider.Diagnostics;
const strict = @import("strict.zig");

/// Sent with each request besides the headers of the provider.
pub const headers: []const std.http.Header = &.{};

/// Sent with each request that may store its reply.
pub const chain_headers: []const std.http.Header = &.{};

/// The header that carries the credential by default.
pub const credential_header = models.defaultCredentialHeader(.openai_responses);

const incomplete_reasons: std.StaticStringMap(provider.Finish) = .initComptime(.{
    .{ "max_output_tokens", .length },
    .{ "content_filter", .filtered },
});

/// Whether an error response refuses the `previous_response_id` of a
/// request before the server generated anything.
pub fn rejectsPrevious(status: std.http.Status, value: std.json.Value) bool {
    if (status != .bad_request and status != .not_found) return false;
    const body = switch (value) {
        .object => |object| object,
        else => return false,
    };
    const detail = switch (body.get("error") orelse return false) {
        .object => |object| object,
        else => return false,
    };
    return isString(
        detail.get("code"),
        "previous_response_not_found",
    ) or isString(detail.get("param"), "previous_response_id");
}

fn isString(value: ?std.json.Value, expected: []const u8) bool {
    const text = switch (value orelse return false) {
        .string => |text| text,
        else => return false,
    };
    return std.mem.eql(u8, text, expected);
}

pub const Error = chaining.Error;

pub fn stripsStrictNulls(model: *const models.Entry) bool {
    return model.responses.strict_tools orelse true;
}

pub const BodyOptions = struct {
    websocket: bool = false,
    ws_previous: []const u8 = "",
    ws_start: usize = 0,
};

/// Writes the JSON body of a streaming Responses request with the full
/// history. `scratch` holds temporary data.
pub fn writeBody(scratch: Allocator, writer: *std.Io.Writer, request: provider.Request) Error!void {
    var chain: Chain = .{ .allowed = false };
    return writeChainedBody(scratch, writer, request, &chain);
}

/// Writes the JSON body of a streaming Responses request. Stored requests
/// continue the latest matching stored reply by sending only newer messages.
pub fn writeChainedBody(
    scratch: Allocator,
    writer: *std.Io.Writer,
    request: provider.Request,
    chain: *Chain,
) Error!void {
    return writeChainedBodyWithOptions(scratch, writer, request, chain, .{});
}

/// Writes the JSON body of a Responses request for HTTP/SSE or WebSocket
/// (`response.create`), supporting both stored chains and connection-scoped
/// WebSocket continuation when `store` is false.
pub fn writeChainedBodyWithOptions(
    scratch: Allocator,
    writer: *std.Io.Writer,
    request: provider.Request,
    chain: *Chain,
    options: BodyOptions,
) Error!void {
    const store = !request.warm and (request.model.responses.store orelse false);
    const use_ws_chain = options.websocket and !store and options.ws_previous.len > 0 and
        options.ws_start <= request.messages.len;
    const start = if (store)
        try chaining.find(scratch, request, chain, "response", "", writeItems)
    else if (use_ws_chain)
        options.ws_start
    else
        0;
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    if (options.websocket) {
        try json.objectField("type");
        try json.write("response.create");
    }
    try json.objectField("model");
    try json.write(request.model.id);
    if (!options.websocket) {
        try json.objectField("stream");
        try json.write(true);
    }
    try json.objectField("store");
    try json.write(store);
    try json.objectField("include");
    try json.write(.{"reasoning.encrypted_content"});
    if (store and chain.previous.len > 0) {
        try json.objectField("previous_response_id");
        try json.write(chain.previous);
    } else if (use_ws_chain) {
        try json.objectField("previous_response_id");
        try json.write(options.ws_previous);
    }
    if (request.system.len > 0) {
        try json.objectField("instructions");
        try json.write(request.system);
    }
    const max_output = request.maxOutput();
    if (max_output > 0) {
        try json.objectField("max_output_tokens");
        try json.write(max_output);
    }
    if (request.model.levels.get(request.level)) |effort| {
        try json.objectField("reasoning");
        if (request.level == .off) {
            try json.write(.{ .effort = effort });
        } else {
            try json.write(.{ .effort = effort, .summary = "auto" });
        }
    }

    if (request.output_schema) |schema| {
        try json.objectField("text");
        try json.beginObject();
        try json.objectField("format");
        try json.beginObject();
        try json.objectField("type");
        try json.write("json_schema");
        try json.objectField("name");
        try json.write("reply");
        try json.objectField("strict");
        try json.write(true);
        try json.objectField("schema");
        try json.print("{s}", .{schema});
        try json.endObject();
        try json.endObject();
    }

    try json.objectField("input");
    try json.beginArray();
    for (request.messages[start..]) |message| try writeItems(scratch, &json, message, request.model);
    try json.endArray();

    const strict_tools = request.model.responses.strict_tools orelse true;
    try json.objectField("tools");
    try json.beginArray();
    for (request.tools.keys(), request.tools.values()) |name, tool| {
        const strict_res = if (strict_tools) try strict.transform(scratch, tool.parameters_json, .openai) else null;
        try json.beginObject();
        try json.objectField("type");
        try json.write("function");
        try json.objectField("name");
        try json.write(name);
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("parameters");
        try json.print("{s}", .{if (strict_res) |r| r.json else tool.parameters_json});
        try json.objectField("strict");
        try json.write(strict_res != null);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// Computes the SHA-256 prefix hash of `model` and `messages` serialized as
/// Responses API input items, used to verify connection-scoped WebSocket chains.
pub fn wsMessagesHash(
    scratch: Allocator,
    model: *const models.Entry,
    messages: []const provider.Message,
) Error!Sha256 {
    var buffer: [1024]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(Sha256) = .initHasher(.init(.{}), &buffer);
    hashSlice(&hashing.hasher, model.id);
    for (messages) |message| {
        var json: std.json.Stringify = .{ .writer = &hashing.writer };
        try json.beginArray();
        try writeItems(scratch, &json, message, model);
        try json.endArray();
    }
    try hashing.writer.flush();
    return hashing.hasher;
}

/// Checks whether `request.messages[0..msg_count]` matches the exact history
/// digest recorded at the end of the previous WebSocket turn.
pub fn matchesWsPrefix(
    scratch: Allocator,
    model: *const models.Entry,
    messages: []const provider.Message,
    msg_count: usize,
    expected_digest: [Sha256.digest_length]u8,
) Error!bool {
    if (msg_count == 0 or messages.len <= msg_count) return false;
    const assistant = switch (messages[msg_count - 1]) {
        .assistant => |a| a,
        else => return false,
    };
    const prefix = try wsMessagesHash(scratch, model, messages[0 .. msg_count - 1]);
    var text_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(assistant.text, &text_digest, .{});
    const state_json = http.stateItems(assistant, model);
    var hash = prefix;
    hashSlice(&hash, state_json);
    hashSlice(&hash, &text_digest);
    for (assistant.tool_calls) |call| {
        hashSlice(&hash, call.id);
        hashSlice(&hash, call.name);
        hashSlice(&hash, call.args_json);
    }
    var actual: [Sha256.digest_length]u8 = undefined;
    hash.final(&actual);
    return std.mem.eql(u8, &actual, &expected_digest);
}

fn hashSlice(hash: *Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, bytes.len, .little);
    hash.update(&len_buf);
    hash.update(bytes);
}

fn writeItems(
    scratch: Allocator,
    json: *std.json.Stringify,
    message: provider.Message,
    model: *const models.Entry,
) Error!void {
    switch (message) {
        .user, .post => {
            const parts = switch (message) {
                .user => |prompt| try prompt.parts(scratch, model),
                .post => |post| try post.modelParts(scratch, model),
                else => unreachable,
            };
            if (parts.len == 1) {
                if (parts[0].text.len > 0) try writeMessage(json, "user", &.{parts[0].text}, "");
            } else {
                try json.beginObject();
                try json.objectField("role");
                try json.write("user");
                try json.objectField("content");
                try json.beginArray();
                for (parts) |part| switch (part) {
                    .text => |text| try json.write(.{ .type = "input_text", .text = text }),
                    .image => |image| try writeImage(json, image),
                };
                try json.endArray();
                try json.endObject();
            }
        },
        .summary => |text| try writeMessage(json, "user", &provider.summaryParts(text), ""),
        .tool_result => |result| {
            try json.beginObject();
            try json.objectField("type");
            try json.write("function_call_output");
            try json.objectField("call_id");
            try json.write(result.call_id);
            try json.objectField("output");
            if (provider.sendsImages(result, model)) {
                try json.beginArray();
                var items = result.items();
                while (items.next()) |item| switch (item) {
                    .text => |text| try json.write(.{ .type = "input_text", .text = text }),
                    .image => |image| try writeImage(json, image),
                };
                try json.endArray();
            } else {
                try http.writeResultText(json, &result, .left_out);
            }
            try json.endObject();
        },
        .assistant => |assistant| try writeReply(scratch, json, assistant, model),
    }
}

/// Joins the text of the message items of one reply.
const separator = "\n\n";

/// One entry in a reply's serialized state array: opaque reasoning items,
/// `{"type":"message","phase":...,"ranges":[start,length,...],"sha256":...}`
/// message entries, `{"type":"function_call","call_id":...}` call entries, or a
/// trailing `response` continuation link (see `chaining.Link`).
const StateItem = union(enum) {
    /// The JSON of an item to send back unchanged.
    raw: []const u8,
    /// The ID of a call.
    call: []const u8,
    /// Message phase along with text length and hash.
    message: Message,
    /// The link to the stored reply.
    stored,

    const Message = struct {
        phase: []const u8,
        /// Flat start/length pairs into the reply text.
        ranges: []const std.json.Value,
        sha256: []const u8,
    };
};

/// Iterates serialized state items in order, stopping on any malformed item.
const StateItems = struct {
    scratch: Allocator,
    json: []const u8,
    started: bool = false,
    failed: bool = false,
    scanner: std.json.Scanner = undefined,

    const RawItem = struct {
        type: ?[]const u8 = null,
        phase: ?[]const u8 = null,
        ranges: std.json.Value = .{ .bool = false },
        sha256: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
    };

    fn init(scratch: Allocator, json: []const u8) StateItems {
        return .{ .scratch = scratch, .json = json };
    }

    fn deinit(self: *StateItems) void {
        if (self.started) self.scanner.deinit();
        self.* = undefined;
    }

    fn next(self: *StateItems) ?StateItem {
        if (!self.started) {
            self.started = true;
            self.scanner = .initCompleteInput(self.scratch, self.json);
            if ((self.scanner.next() catch return null) != .array_begin) return null;
        }
        return self.read() catch {
            self.failed = true;
            return null;
        };
    }

    /// Whether the state ends after the last item read.
    fn atEnd(self: *StateItems) bool {
        if (self.failed) return false;
        if ((self.scanner.next() catch return false) != .array_end) return false;
        return (self.scanner.next() catch return false) == .end_of_document;
    }

    fn read(self: *StateItems) !?StateItem {
        switch (try self.scanner.peekNextTokenType()) {
            .string => {
                try self.scanner.skipValue();
                return .{ .raw = "" };
            },
            .object_begin => {},
            .array_end => return null,
            else => {
                self.failed = true;
                return null;
            },
        }
        const start = self.scanner.cursor;
        try self.scanner.skipValue();
        const raw = self.json[start..self.scanner.cursor];
        const parsed = std.json.parseFromSliceLeaky(RawItem, self.scratch, raw, .{
            .ignore_unknown_fields = true,
        }) catch {
            self.failed = true;
            return null;
        };
        const kind = parsed.type orelse "";
        if (std.mem.eql(u8, kind, "message")) {
            const ranges: []const std.json.Value = switch (parsed.ranges) {
                .bool => &.{},
                .array => |a| a.items,
                else => {
                    self.failed = true;
                    return null;
                },
            };
            return .{ .message = .{
                .phase = parsed.phase orelse "",
                .ranges = ranges,
                .sha256 = parsed.sha256 orelse "",
            } };
        }
        if (std.mem.eql(u8, kind, "function_call")) return .{ .call = parsed.call_id orelse "" };
        if (std.mem.eql(u8, kind, "response")) return .stored;
        return .{ .raw = raw };
    }
};

fn rangeSlice(text: []const u8, start_val: std.json.Value, len_val: std.json.Value) ?[]const u8 {
    if (start_val != .integer or len_val != .integer) return null;
    if (start_val.integer < 0 or len_val.integer <= 0) return null;
    const start = std.math.cast(usize, start_val.integer) orelse return null;
    const length = std.math.cast(usize, len_val.integer) orelse return null;
    if (start > text.len or length > text.len - start) return null;
    return text[start..][0..length];
}

/// Whether the messages of the state hold exactly the original `text`,
/// with only separators between their ranges, so that each can go back as
/// its own item.
fn splits(scratch: Allocator, state: []const u8, text: []const u8) Allocator.Error!bool {
    var found: std.ArrayList([]const u8) = .empty;
    defer found.deinit(scratch);
    var items: StateItems = .init(scratch, state);
    defer items.deinit();
    while (items.next()) |item| switch (item) {
        .message => |message| {
            if (message.ranges.len % 2 != 0) return false;
            var hash: Sha256 = .init(.{});
            var i: usize = 0;
            while (i < message.ranges.len) : (i += 2) {
                const range = rangeSlice(text, message.ranges[i], message.ranges[i + 1]) orelse return false;
                try found.append(scratch, range);
                hash.update(range);
            }
            var digest: [Sha256.digest_length]u8 = undefined;
            hash.final(&digest);
            if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), message.sha256)) return false;
        },
        else => {},
    };
    if (!items.atEnd()) return false;
    std.sort.heap([]const u8, found.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return @intFromPtr(a.ptr) < @intFromPtr(b.ptr);
        }
    }.lessThan);
    var at: usize = 0;
    for (found.items, 0..) |range, index| {
        if (index > 0) {
            if (!std.mem.startsWith(u8, text[at..], separator)) return false;
            at += separator.len;
        }
        if (range.ptr != text[at..].ptr) return false;
        at += range.len;
    }
    return found.items.len > 0 and at == text.len;
}

/// Writes the messages and the calls of a reply, with the items of its
/// state where the reply had them.
fn writeReply(
    scratch: Allocator,
    json: *std.json.Stringify,
    assistant: provider.Assistant,
    model: *const models.Entry,
) Error!void {
    var text_written = assistant.text.len == 0;
    var calls_written: usize = 0;
    // The API rejects reasoning without an item after it, so reasoning waits for the next item written.
    var pending: []const u8 = "";
    if (http.stateItems(assistant, model).len > 0) {
        const state = assistant.state.?.json;
        const split = !text_written and try splits(scratch, state, assistant.text);
        if (split) text_written = true;
        var items: StateItems = .init(scratch, state);
        defer items.deinit();
        while (items.next()) |item| switch (item) {
            .raw => |raw| if (raw.len > 0) {
                const start = if (pending.len > 0) pending.ptr - state.ptr else raw.ptr - state.ptr;
                pending = state[start .. raw.ptr - state.ptr + raw.len];
            },
            // A call that a hook removed or moved loses the reasoning before it.
            .call => |id| if (calls_written < assistant.tool_calls.len and std.mem.eql(
                u8,
                assistant.tool_calls[calls_written].id,
                id,
            )) {
                try writeRaw(json, &pending);
                try writeCall(json, assistant.tool_calls[calls_written]);
                calls_written += 1;
            } else {
                pending = "";
            },
            .message => |message| if (split) {
                var parts: std.ArrayList([]const u8) = .empty;
                defer parts.deinit(scratch);
                // `splits` verified the ranges already.
                var i: usize = 0;
                while (i < message.ranges.len) : (i += 2) {
                    try parts.append(scratch, rangeSlice(assistant.text, message.ranges[i], message.ranges[i + 1]).?);
                }
                if (parts.items.len == 0) {
                    pending = "";
                    continue;
                }
                try writeRaw(json, &pending);
                try writeMessage(json, "assistant", parts.items, message.phase);
            } else if (!text_written) {
                try writeRaw(json, &pending);
                try writeMessage(json, "assistant", &.{assistant.text}, "");
                text_written = true;
            } else {
                pending = "";
            },
            .stored => {},
        };
    }
    if (!text_written or calls_written < assistant.tool_calls.len) try writeRaw(json, &pending);
    if (!text_written) try writeMessage(json, "assistant", &.{assistant.text}, "");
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
        .arguments = http.argsObject(call.args_json),
    });
}

fn writeImage(json: *std.json.Stringify, image: Image) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("type");
    try json.write("input_image");
    try json.objectField("image_url");
    try http.writeDataUrl(json, image);
    try json.endObject();
}

/// Writes a message whose content is the parts joined, with its phase unless empty.
fn writeMessage(
    json: *std.json.Stringify,
    role: []const u8,
    parts: []const []const u8,
    phase: []const u8,
) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("role");
    try json.write(role);
    try json.objectField("content");
    try http.writeString(json, parts);
    if (phase.len > 0) {
        try json.objectField("phase");
        try json.write(phase);
    }
    try json.endObject();
}

const Item = struct {
    type: []const u8 = "",
    id: []const u8 = "",
    call_id: []const u8 = "",
    name: []const u8 = "",
    arguments: []const u8 = "",
    encrypted_content: ?[]const u8 = null,
    phase: ?[]const u8 = null,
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
        id: []const u8 = "",
        status: []const u8 = "",
        store: ?bool = null,
        /// Stays false when the server does not support the field.
        previous_response_id: std.json.Value = .{ .bool = false },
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
    code: ?std.json.Value = null,
    param: ?std.json.Value = null,
    message: ?[]const u8 = null,
    @"error": ?std.json.Value = null,
};

/// Reads the server-sent events of one streamed reply.
pub const Parser = struct {
    gpa: Allocator,
    /// Holds the parsed event; reset for each line.
    arena: std.heap.ArenaAllocator,
    calls: std.ArrayList(Call) = .empty,
    /// The items of the state, in the order that they ended.
    items: std.Io.Writer.Allocating,
    kept: std.ArrayList(Kept) = .empty,
    /// The state in the order of the reply, without its closing bracket.
    /// See `writeReply`.
    state: std.Io.Writer.Allocating,
    /// Whether the state holds an item that a later request needs.
    keeps_state: bool = false,
    /// The text that the sink got, in stretches of one message each, joined by `separator`.
    stretches: std.ArrayList(Stretch) = .empty,
    /// The bytes of text that the sink got.
    text_length: usize = 0,
    /// A hash of the text of each message that has text.
    message_texts: std.ArrayList(MessageText) = .empty,
    /// A hash of the text that the sink got.
    text: Sha256 = .init(.{}),
    messages: usize = 0,
    /// The output and summary index of the last summary text.
    summary: ?[2]usize = null,
    finish: ?provider.Finish = null,
    usage: http.UsageReport = .{},
    diagnostics: *Diagnostics,
    /// The request of the reply, when it may be stored or chained.
    chain: ?*Chain = null,
    /// Response ID captured from `response.completed`.
    completed_response_id: std.ArrayList(u8) = .empty,
    /// Tool schemas used to strip synthesized strict-mode nulls before
    /// recording chain digests and emitting completed calls.
    strict_tools: ?provider.ToolSet = null,
    strict_stripped: bool = false,
    saw_output_text: bool = false,
    saw_refusal: bool = false,

    const Stretch = struct { output_index: usize, start: usize, length: usize = 0 };
    const MessageText = struct { output_index: usize, hash: Sha256 = .init(.{}) };

    /// Where an item of the reply is in `items`.
    const Kept = struct { output_index: usize, start: usize, end: usize };

    const Call = struct {
        output_index: usize,
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        arguments: std.ArrayList(u8) = .empty,
        started: bool = false,
    };

    pub fn init(gpa: Allocator, diagnostics: *Diagnostics) Parser {
        return .{
            .gpa = gpa,
            .arena = .init(gpa),
            .items = .init(gpa),
            .state = .init(gpa),
            .diagnostics = diagnostics,
        };
    }

    pub fn deinit(self: *Parser) void {
        for (self.calls.items) |*call| {
            call.id.deinit(self.gpa);
            call.name.deinit(self.gpa);
            call.arguments.deinit(self.gpa);
        }
        self.calls.deinit(self.gpa);
        self.items.deinit();
        self.kept.deinit(self.gpa);
        self.stretches.deinit(self.gpa);
        self.message_texts.deinit(self.gpa);
        self.state.deinit();
        self.completed_response_id.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Applies the data of one event. Returns true when the reply has ended.
    pub fn apply(self: *Parser, payload: []const u8, out: provider.StreamSink) provider.StreamError!bool {
        const event = try http.parseEvent(Event, &self.arena, payload, self.diagnostics);
        const arena = self.arena.allocator();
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
            .@"response.output_text.delta", .@"response.refusal.delta" => |tag| if (event.delta.len > 0) {
                switch (tag) {
                    .@"response.output_text.delta" => self.saw_output_text = true,
                    .@"response.refusal.delta" => self.saw_refusal = true,
                    else => unreachable,
                }
                const items = self.stretches.items;
                if (items.len == 0 or items[items.len - 1].output_index != event.output_index) {
                    if (items.len > 0) self.addText(separator, out);
                    try self.stretches.append(
                        self.gpa,
                        .{ .output_index = event.output_index, .start = self.text_length },
                    );
                }
                self.stretches.items[self.stretches.items.len - 1].length += event.delta.len;
                const message = for (self.message_texts.items) |*known| {
                    if (known.output_index == event.output_index) break known;
                } else message: {
                    try self.message_texts.append(self.gpa, .{ .output_index = event.output_index });
                    break :message &self.message_texts.items[self.message_texts.items.len - 1];
                };
                message.hash.update(event.delta);
                self.addText(event.delta, out);
            },
            .@"response.reasoning_summary_text.delta" => if (event.delta.len > 0) {
                const at: [2]usize = .{ event.output_index, event.summary_index };
                if (self.summary) |last| if (!std.mem.eql(usize, &last, &at)) out.thinkingDelta("\n\n");
                self.summary = at;
                out.thinkingDelta(event.delta);
            },
            .@"response.output_item.added" => {
                const item = event.item orelse return false;
                if (std.mem.eql(u8, item.type, "function_call")) {
                    try self.setCall(event.output_index, item);
                    self.notifyCallStart(event.output_index, out);
                }
            },
            .@"response.function_call_arguments.delta" => if (self.callAt(event.output_index)) |call| {
                self.calls.lockPointers();
                defer self.calls.unlockPointers();
                try call.arguments.appendSlice(self.gpa, event.delta);
                if (call.started and event.delta.len > 0) out.toolCallDelta(call.id.items, event.delta);
            },
            .@"response.function_call_arguments.done" => if (self.callAt(
                event.output_index,
            )) |call| if (event.arguments) |arguments| {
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
                    try self.keep(
                        event.output_index,
                        .{ .type = "function_call", .call_id = self.callAt(event.output_index).?.id.items },
                    );
                } else if (std.mem.eql(u8, item.type, "message")) {
                    var ranges: std.ArrayList(usize) = .empty;
                    for (self.stretches.items) |stretch| if (stretch.output_index == event.output_index) {
                        try ranges.appendSlice(arena, &.{ stretch.start, stretch.length });
                    };
                    var hash: Sha256 = .init(.{});
                    for (self.message_texts.items) |known| if (known.output_index == event.output_index) {
                        hash = known.hash;
                    };
                    var digest: [Sha256.digest_length]u8 = undefined;
                    hash.final(&digest);
                    const sha256 = std.fmt.bytesToHex(digest, .lower);
                    self.messages += 1;
                    if (item.phase) |phase| if (phase.len > 0) {
                        self.keeps_state = true;
                        try self.keep(
                            event.output_index,
                            .{ .type = "message", .phase = phase, .ranges = ranges.items, .sha256 = &sha256 },
                        );
                        return false;
                    };
                    try self.keep(
                        event.output_index,
                        .{ .type = "message", .ranges = ranges.items, .sha256 = &sha256 },
                    );
                } else if (std.mem.eql(u8, item.type, "reasoning")) {
                    const encrypted = item.encrypted_content orelse "";
                    if (encrypted.len == 0) return false;
                    try self.keep(
                        event.output_index,
                        .{
                            .type = "reasoning",
                            .id = item.id,
                            .summary = item.summary,
                            .encrypted_content = encrypted,
                        },
                    );
                    self.keeps_state = true;
                }
            },
            .@"response.completed", .@"response.incomplete" => {
                const response = event.response orelse return self.diagnostics.fail(
                    "the reply ended without a status",
                    .{},
                );
                self.addUsage(response.usage);
                if (std.mem.eql(u8, response.status, "completed")) {
                    self.finish = if (self.calls.items.len > 0)
                        .tool_calls
                    else if (self.saw_refusal and !self.saw_output_text)
                        .filtered
                    else
                        .stop;
                } else {
                    const reason = if (response.incomplete_details) |details| details.reason else response.status;
                    self.finish = incomplete_reasons.get(reason) orelse other: {
                        self.diagnostics.print("incomplete: {s}", .{reason});
                        break :other .other;
                    };
                }
                try self.order();
                try self.stripStrictCalls();
                if (std.mem.eql(u8, event.type, "response.completed") and response.id.len > 0) {
                    self.completed_response_id.clearRetainingCapacity();
                    try self.completed_response_id.appendSlice(self.gpa, response.id);
                }
                try self.keepStored(response.id, response.store, response.previous_response_id);
                return true;
            },
            .@"response.failed" => {
                const response = event.response orelse return self.diagnostics.failRetryable("the reply failed", .{});
                self.addUsage(response.usage);
                const err_val: std.json.Value = response.@"error" orelse .{ .string = "the reply failed" };
                self.diagnostics.retryable = http.isRetryableErrorValue(err_val);
                return self.diagnostics.fail("{s}", .{try http.errorMessage(arena, err_val)});
            },
            .@"error" => {
                if (self.chain) |c| {
                    if (self.text_length == 0 and self.calls.items.len == 0 and errorRejectsPrevious(event)) {
                        c.rejected = true;
                    }
                }
                const err_val: std.json.Value = event.@"error" orelse .null;
                const msg = event.message orelse try http.errorMessage(arena, err_val);
                const code_retry = if (event.code) |c| http.isRetryableErrorCode(c) else false;
                self.diagnostics.retryable = code_retry or http.isRetryableErrorValue(
                    err_val,
                ) or http.isRetryableErrorValue(.{ .string = msg });
                return self.diagnostics.fail("{s}", .{msg});
            },
        }
        return false;
    }

    /// Keeps `value` as the item of the reply at `output_index`.
    fn keep(self: *Parser, output_index: usize, value: anytype) Allocator.Error!void {
        const start = self.items.written().len;
        var json: std.json.Stringify = .{ .writer = &self.items.writer };
        json.write(value) catch return error.OutOfMemory;
        try self.kept.append(
            self.gpa,
            .{ .output_index = output_index, .start = start, .end = self.items.written().len },
        );
    }

    /// Puts the kept items and the calls in the order of the reply, since
    /// items can end in another order.
    fn order(self: *Parser) Allocator.Error!void {
        std.sort.insertion(Kept, self.kept.items, {}, before(Kept));
        std.sort.insertion(Call, self.calls.items, {}, before(Call));
        self.kept.lockPointers();
        defer self.kept.unlockPointers();
        for (self.kept.items) |kept| try self.appendState(self.items.written()[kept.start..kept.end]);
    }

    fn before(comptime T: type) fn (void, T, T) bool {
        return struct {
            fn lessThan(_: void, a: T, b: T) bool {
                return a.output_index < b.output_index;
            }
        }.lessThan;
    }

    /// Appends the JSON `item` to the state.
    fn appendState(self: *Parser, item: []const u8) Allocator.Error!void {
        const writer = &self.state.writer;
        writer.writeByte(if (self.state.written().len == 0) '[' else ',') catch return error.OutOfMemory;
        writer.writeAll(item) catch return error.OutOfMemory;
    }

    fn addText(self: *Parser, text: []const u8, out: provider.StreamSink) void {
        self.text.update(text);
        self.text_length += text.len;
        out.textDelta(text);
    }

    /// Records stored reply `id` for future continuation when the server
    /// confirms storage and matching `previous_response_id`.
    fn keepStored(self: *Parser, id: []const u8, stored: ?bool, previous: std.json.Value) Allocator.Error!void {
        const chain = self.chain orelse return;
        if (!chain.store or stored != true or id.len == 0) return;
        const continued = switch (previous) {
            .null => "",
            .string => |text| text,
            else => return,
        };
        if (!std.mem.eql(u8, continued, chain.previous)) return;
        var text: [Sha256.digest_length]u8 = undefined;
        var text_hash = self.text;
        text_hash.final(&text);
        const items = self.state.written();
        var digest: chaining.Digest = .init(chain.input, id, if (items.len > 0) items[1..] else "", &text);
        for (self.calls.items) |call| digest.addCall(
            call.id.items,
            call.name.items,
            if (call.arguments.items.len > 0) call.arguments.items else "{}",
        );
        var buffer: [256]u8 = undefined;
        try self.appendState(chaining.writeLink(&buffer, "response", id, digest) orelse return);
        self.keeps_state = true;
    }

    fn callAt(self: *Parser, output_index: usize) ?*Call {
        for (self.calls.items) |*known| {
            if (known.output_index == output_index) return known;
        }
        return null;
    }

    fn notifyCallStart(self: *Parser, output_index: usize, out: provider.StreamSink) void {
        self.calls.lockPointers();
        defer self.calls.unlockPointers();
        const call = self.callAt(output_index) orelse return;
        if (call.started or call.id.items.len == 0 or call.name.items.len == 0) return;
        call.started = true;
        out.toolCallStart(call.id.items, call.name.items);
        if (call.arguments.items.len > 0) out.toolCallDelta(call.id.items, call.arguments.items);
    }

    /// Records call `item` at `output_index`, replacing any streamed version.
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

    fn stripStrictCalls(self: *Parser) Allocator.Error!void {
        if (self.strict_stripped) return;
        self.strict_stripped = true;
        const tool_set = self.strict_tools orelse return;
        if (self.calls.items.len == 0) return;
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        for (self.calls.items) |*call| {
            if (call.arguments.items.len == 0) continue;
            const def = tool_set.get(call.name.items) orelse continue;
            const cleaned = try strict.stripNulls(scratch, def.parameters_json, call.arguments.items);
            if (cleaned.ptr == call.arguments.items.ptr) continue;
            call.arguments.clearRetainingCapacity();
            try call.arguments.appendSlice(self.gpa, cleaned);
        }
    }

    /// Hands the usage, the state and the tool calls
    /// to the sink and returns how the reply ended.
    pub fn end(self: *Parser, out: provider.StreamSink) provider.StreamError!provider.Finish {
        // A reply that ended badly was billed too.
        self.usage.report(out);
        const finish = self.finish orelse return self.diagnostics.failRetryable(
            "the stream ended before the reply finished",
            .{},
        );
        try self.stripStrictCalls();

        // A single message keeps its place among the calls.
        if (self.emitsState()) {
            self.state.writer.writeByte(']') catch return error.OutOfMemory;
            out.keepState(.{ .shape = .openai_responses, .json = self.state.written() });
        }
        self.calls.lockPointers();
        defer self.calls.unlockPointers();
        for (self.calls.items) |known| {
            const args = if (known.arguments.items.len > 0) known.arguments.items else "{}";
            out.toolCall(.{ .id = known.id.items, .name = known.name.items, .args_json = args });
        }
        return finish;
    }

    fn emitsState(self: *const Parser) bool {
        return self.keeps_state or self.messages > 1 or (self.messages > 0 and self.calls.items.len > 0);
    }

    /// Computes the full history digest after `end` completes, matching
    /// `matchesWsPrefix` on the subsequent turn.
    pub fn wsHistoryDigest(self: *Parser, input_hash: Sha256) [Sha256.digest_length]u8 {
        var text_digest: [Sha256.digest_length]u8 = undefined;
        var text_hash = self.text;
        text_hash.final(&text_digest);
        const state_json = if (self.emitsState()) self.state.written() else "";
        var hash = input_hash;
        hashSlice(&hash, state_json);
        hashSlice(&hash, &text_digest);
        for (self.calls.items) |known| {
            const args = if (known.arguments.items.len > 0) known.arguments.items else "{}";
            hashSlice(&hash, known.id.items);
            hashSlice(&hash, known.name.items);
            hashSlice(&hash, args);
        }
        var out_digest: [Sha256.digest_length]u8 = undefined;
        hash.final(&out_digest);
        return out_digest;
    }
};

fn errorRejectsPrevious(event: Event) bool {
    if (isString(event.code, "previous_response_not_found") or
        isString(event.param, "previous_response_id"))
    {
        return true;
    }
    const err_val = event.@"error" orelse return false;
    const detail = switch (err_val) {
        .object => |object| object,
        else => return false,
    };
    return isString(detail.get("code"), "previous_response_not_found") or
        isString(detail.get("param"), "previous_response_id");
}

const testing = std.testing;
const Recorder = http.Recorder;
const expectJson = http.expectJson;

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
    try expectJson(
        "[{\"type\":\"input_text\",\"text\":\"what is [image 1]?\\n\\n<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBO\"}," ++
            "{\"type\":\"input_text\",\"text\":\"\\n</attachment>\"}]",
        seen.get("input").?.array.items[0].object.get("content").?,
    );
    try testing.expectEqualStrings(
        "what is [image 1]?\n" ++ provider.image_left_out,
        blind.get("input").?.array.items[0].object.get("content").?.string,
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
    try expectJson(
        "[{\"type\":\"input_text\",\"text\":\"<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBO\"}," ++
            "{\"type\":\"input_text\",\"text\":\"\\n</attachment>\\n\\n<attachment type=\\\"image\\\">\\n\"}," ++
            "{\"type\":\"input_image\",\"image_url\":\"data:image/jpeg;base64,/9j/\"}," ++
            "{\"type\":\"input_text\",\"text\":\"\\n</attachment>\"}]",
        only_seen.get("input").?.array.items[0].object.get("content").?,
    );
}

test "tool result images follow text in output for vision models or become notes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const images = [_]Image{.{ .media_type = "image/png", .data = "iVBO" }};
    const calls = [_]provider.ToolCall{.{ .id = "call_1", .name = "read", .args_json = "{}" }};
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "look" } },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "call_1", .text = "a.png: image/png, 3 bytes", .images = &images } },
    };
    var seeing = test_model;
    seeing.images = true;
    const blind = test_model;

    const seen = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &seeing },
    );
    const input = seen.get("input").?.array.items;
    try expectJson(
        "{\"type\":\"function_call_output\",\"call_id\":\"call_1\",\"output\":[{\"type\":\"input_text\"," ++
            "\"text\":\"a.png: image/png, 3 bytes\"}," ++
            "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBO\"}]}",
        input[input.len - 1],
    );
    const unseen = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &blind },
    );
    const items = unseen.get("input").?.array.items;
    try testing.expectEqualStrings(
        "a.png: image/png, 3 bytes\n" ++ provider.image_left_out,
        items[items.len - 1].object.get("output").?.string,
    );
}

const test_model: models.Entry = .{
    .name = "gpt",
    .id = "gpt-test",
    .provider = "fake",
    .shape = .openai_responses,
    .levels = .init(.{ .off = "none", .low = "low", .medium = "medium", .high = "high", .max = null }),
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
    try expectJson(
        \\{"format":{"type":"json_schema","name":"reply","strict":true,"schema":{"type":"object"}}}
    , body.get("text").?);
}

test "request body includes model, instructions, input items and tools with store false" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "call_A", .name = "read", .args_json = "{\"path\":\"a\"}" },
        .{ .id = "call_B", .name = "read", .args_json = "[1]" },
    };
    const state: provider.State = .{
        .shape = .openai_responses,
        .model = "fake/gpt",
        .json = "[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"enc\"}]",
    };
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "read them" } },
        .{ .assistant = .{ .text = "Reading.", .thinking = "hm", .tool_calls = &calls, .state = state } },
        .{ .tool_result = .{ .call_id = "call_A", .text = "A" } },
        .{ .tool_result = .{ .call_id = "call_B", .text = "B" } },
        .{ .post = .{ .name = "job_end", .text = "job 1 \"x\" ended" } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{
            .system = "be brief",
            .messages = &messages,
            .tools = try tools.definitionsOf(arena, &tools.builtin),
            .model = &test_model,
        },
    );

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
    try expectJson(
        "{\"type\":\"function_call\",\"call_id\":\"call_A\",\"name\":\"read\"," ++
            "\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}",
        input[3],
    );
    // Arguments that are not one JSON object go as an empty object.
    try expectJson(
        "{\"type\":\"function_call\",\"call_id\":\"call_B\",\"name\":\"read\",\"arguments\":\"{}\"}",
        input[4],
    );
    try expectJson("{\"type\":\"function_call_output\",\"call_id\":\"call_A\",\"output\":\"A\"}", input[5]);
    try expectJson("{\"type\":\"function_call_output\",\"call_id\":\"call_B\",\"output\":\"B\"}", input[6]);
    try expectJson(
        "{\"role\":\"user\",\"content\":\"<message name=\\\"job_end\\\">job 1 \\\"x\\\" ended</message>\"}",
        input[7],
    );

    const sent_tools = body.get("tools").?.array.items;
    try testing.expectEqual(tools.builtin.len, sent_tools.len);
    for (tools.builtin, sent_tools) |definition, tool| {
        try testing.expectEqualStrings("function", tool.object.get("type").?.string);
        try testing.expect(tool.object.get("strict").?.bool);
        try testing.expectEqualStrings(definition.name, tool.object.get("name").?.string);
        try testing.expectEqualStrings(definition.description, tool.object.get("description").?.string);
        const params = tool.object.get("parameters").?.object;
        try testing.expectEqualStrings("object", params.get("type").?.string);
        try testing.expectEqual(false, params.get("additionalProperties").?.bool);
    }

    var relaxed = test_model;
    relaxed.responses.strict_tools = false;
    const relaxed_body = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &messages,
        .tools = try tools.definitionsOf(arena, &tools.builtin),
        .model = &relaxed,
    });
    for (relaxed_body.get("tools").?.array.items) |tool| {
        try testing.expect(!tool.object.get("strict").?.bool);
    }
}

test "stored reply still requests encrypted reasoning while omitting empty system/text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var stored = test_model;
    stored.responses = .{ .store = true };
    stored.max_output = 0;
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = "", .tool_calls = &.{} } },
        .{ .user = .{ .text = "b" } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &stored },
    );
    try testing.expect(body.get("store").?.bool);
    try expectJson("[\"reasoning.encrypted_content\"]", body.get("include").?);
    try testing.expect(body.get("instructions") == null);
    try testing.expect(body.get("max_output_tokens") == null);
    try testing.expect(body.get("previous_response_id") == null);
    try expectJson(
        "[{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"b\"}]",
        body.get("input").?,
    );
}

test "reasoning of another shape or another model, or of a reply with nothing after it, does not go back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const reasoning = "[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"enc\"}]";
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{
            .assistant = .{
                .text = "b",
                .tool_calls = &.{},
                .state = .{ .shape = .anthropic_messages, .model = "fake/gpt", .json = "[{\"type\":\"thinking\"}]" },
            },
        },
        .{
            .assistant = .{
                .text = "c",
                .tool_calls = &.{},
                .state = .{ .shape = .openai_responses, .model = "fake/other", .json = reasoning },
            },
        },
        .{
            .assistant = .{
                .text = "",
                .tool_calls = &.{},
                .state = .{ .shape = .openai_responses, .model = "fake/gpt", .json = reasoning },
            },
        },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
    try expectJson(
        "[{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"assistant\",\"content\":\"b\"},{\"role\":\"assistant\"," ++
            "\"content\":\"c\"}]",
        body.get("input").?,
    );
}

test "reasoning goes back between the text and the calls in the order that the reply gave them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "call_A", .name = "read", .args_json = "{}" },
        .{ .id = "call_B", .name = "read", .args_json = "{}" },
    };
    const state: provider.State = .{
        .shape = .openai_responses,
        .model = "fake/gpt",
        .json = "[{\"type\":\"reasoning\",\"id\":\"rs_1\"},{\"type\":\"message\",\"length\":1}," ++
            "{\"type\":\"reasoning\",\"id\":\"rs_2\"},{\"type\":\"function_call\",\"call_id\":\"call_A\"}]",
    };
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = "t", .tool_calls = &calls, .state = state } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{.{ .id = "call_A", .name = "read", .args_json = "{}" }};
    const cases = [_]struct { json: []const u8, calls: []const provider.ToolCall, expected: []const u8 }{
        .{
            .json = "[{\"id\":\"rs_1\"},{\"type\":\"message\",\"length\":1},{\"id\":\"rs_2\"},{\"type\":\"message\"," ++
                "\"length\":0}]",
            .calls = &.{},
            .expected = "[{\"role\":\"user\",\"content\":\"a\"},{\"id\":\"rs_1\"},{\"role\":\"assistant\"," ++
                "\"content\":\"t\"}]",
        },
        .{
            .json = "[{\"id\":\"rs_1\"},{\"type\":\"message\",\"length\":1},{\"id\":\"rs_2\"}]",
            .calls = &.{},
            .expected = "[{\"role\":\"user\",\"content\":\"a\"},{\"id\":\"rs_1\"},{\"role\":\"assistant\"," ++
                "\"content\":\"t\"}]",
        },
        .{
            .json = "[{\"id\":\"rs_1\"},{\"type\":\"message\",\"length\":1},{\"id\":\"rs_2\"}]",
            .calls = &calls,
            .expected = "[{\"role\":\"user\",\"content\":\"a\"},{\"id\":\"rs_1\"},{\"role\":\"assistant\"," ++
                "\"content\":\"t\"},{\"id\":\"rs_2\"}," ++
                "{\"type\":\"function_call\",\"call_id\":\"call_A\",\"name\":\"read\",\"arguments\":\"{}\"}]",
        },
        .{
            .json = "[{\"id\":\"rs_1\"},{\"type\":\"message\",\"length\":1},{\"id\":\"rs_2\"},{\"type\":\"message\"," ++
                "\"length\":1},{\"id\":\"rs_3\"},{\"type\":\"function_call\",\"call_id\":\"call_A\"}]",
            .calls = &calls,
            .expected = "[{\"role\":\"user\",\"content\":\"a\"},{\"id\":\"rs_1\"},{\"role\":\"assistant\"," ++
                "\"content\":\"t\"},{\"id\":\"rs_3\"}," ++
                "{\"type\":\"function_call\",\"call_id\":\"call_A\",\"name\":\"read\",\"arguments\":\"{}\"}]",
        },
    };
    for (cases) |case| {
        const state: provider.State = .{ .shape = .openai_responses, .model = "fake/gpt", .json = case.json };
        const messages = [_]provider.Message{
            .{ .user = .{ .text = "a" } },
            .{ .assistant = .{ .text = "t", .tool_calls = case.calls, .state = state } },
        };
        const body = try http.bodyOf(
            @This(),
            arena,
            .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
        );
        try expectJson(case.expected, body.get("input").?);
    }
}

test "a reasoning level asks for the effort that the model calls it and for a summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]protocol.Level{ .low, .medium, .high }) |level| {
        const body = try http.bodyOf(
            @This(),
            arena,
            .{ .system = "", .messages = &.{}, .tools = .empty, .model = &test_model, .level = level },
        );
        try testing.expectEqualStrings(
            test_model.levels.get(level).?,
            body.get("reasoning").?.object.get("effort").?.string,
        );
        try testing.expectEqualStrings("auto", body.get("reasoning").?.object.get("summary").?.string);
    }
    const off = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &.{}, .tools = .empty, .model = &test_model, .level = .off },
    );
    try expectJson("{\"effort\":\"none\"}", off.get("reasoning").?);
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &.{}, .tools = .empty, .model = &test_model, .level = .max },
    );
    try testing.expect(body.get("reasoning") == null);
}

test "a text reply reaches the sink with its usage, cached input apart" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(
        provider.Finish.stop,
        try http.replay(Parser, &recorder, @embedFile("testdata/openai_text.sse")),
    );
    try testing.expectEqualStrings("Hello there!", recorder.text.items);
    try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
    try testing.expectEqual(
        provider.Usage{ .input = 412, .output = 12, .cache_read = 1536, .cache_write = 100 },
        recorder.usage.?,
    );
    try testing.expectEqual(null, recorder.state);
}

test "reasoning summaries and calls reach sink while encrypted reasoning saves to state" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(
        provider.Finish.tool_calls,
        try http.replay(Parser, &recorder, @embedFile("testdata/openai_tools.sse")),
    );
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
        "[{\"type\":\"reasoning\",\"id\":\"rs_02\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"Both files " ++
            "are needed.\"}],\"encrypted_content\":\"gAAAAABoX2\"},{\"type\":\"function_call\"," ++
            "\"call_id\":\"call_A\"},{\"type\":\"function_call\",\"call_id\":\"call_B\"}]",
        state.json,
    );

    // The state goes back before the calls of its reply.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var kept = state;
    kept.model = "fake/gpt";
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = kept } },
    };
    const body = try http.bodyOf(
        @This(),
        arena_state.allocator(),
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
    const input = body.get("input").?.array.items;
    try testing.expectEqual(@as(usize, 4), input.len);
    try testing.expectEqualStrings("gAAAAABoX2", input[1].object.get("encrypted_content").?.string);
    try testing.expectEqualStrings("call_A", input[2].object.get("call_id").?.string);
}

test "reasoning without encrypted content is not kept" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning",
        \\data: "summary":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"rs_2","type":"reasoning",
        \\data: "encrypted_content":"","summary":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"rs_3","type":"reasoning",
        \\data: "encrypted_content":null,"summary":[]}}
        \\
        \\data: {"type":"response.output_text.delta","output_index":2,"delta":"ok"}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":3,
        \\data: "output_tokens":1}}}
        \\
        \\
    ));
    try testing.expectEqualStrings("ok", recorder.text.items);
    try testing.expectEqual(null, recorder.state);
}

test "incomplete reply reasons map to Finish variants or name unknown reasons" {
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
        const event = try std.mem.print(
            &buffer,
            "{{\"type\":\"response.incomplete\",\"response\":{{\"status\":\"incomplete\"," ++
                "\"incomplete_details\":{{\"reason\":\"{s}\"}},\"usage\":{{\"input_tokens\":5," ++
                "\"output_tokens\":3}}}}}}",
            .{case[0]},
        );

        try testing.expect(try parser.apply(event, recorder.sink()));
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
        \\data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"c",
        \\data: "name":"read","arguments":""}}
        \\
        \\data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{}"}
        \\
        \\
    ));
    try testing.expectEqual(@as(usize, 0), recorder.calls.items.len);
}

test "error events, failed responses, bad call arguments and invalid JSON report details" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{
            "{\"type\":\"error\",\"code\":\"rate_limit_exceeded\",\"message\":\"Slow down\",\"param\":null}",
            "Slow down",
        },
        .{ "{\"type\":\"error\",\"error\":{\"message\":\"Overloaded\"}}", "Overloaded" },
        .{
            "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"server_error\"," ++
                "\"message\":\"The server failed\"}}}",
            "The server failed",
        },
        .{
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\"," ++
                "\"call_id\":\"c\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}",
            "the arguments of the call of read are not JSON",
        },
        .{ "{not json", "bad event from the server: {not json" },
    };
    for (cases) |case| {
        var diagnostics: Diagnostics = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        try testing.expectError(error.Provider, parser.apply(case[0], recorder.sink()));
        try testing.expectEqualStrings(case[1], diagnostics.message());
    }
}

test "unknown events are ignored" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder,
        \\event: response.web_search_call.searching
        \\data: {"type":"response.web_search_call.searching","output_index":0}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    ));
}

test "reasoning summaries separate cleanly and multiple reasoning items preserve order" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.tool_calls, try http.replay(Parser, &recorder,
        \\data: {"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":0,"delta":"a"}
        \\
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning",
        \\data: "encrypted_content":"e1","summary":[{"type":"summary_text","text":"a"}]}}
        \\
        \\data: {"type":"response.output_text.delta","output_index":1,"delta":"t"}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"msg_1","type":"message",
        \\data: "role":"assistant","content":[]}}
        \\
        \\data: {"type":"response.reasoning_summary_text.delta","output_index":2,"summary_index":0,"delta":"b"}
        \\
        \\data: {"type":"response.reasoning_summary_text.delta","output_index":2,"summary_index":1,"delta":"c"}
        \\
        \\data: {"type":"response.output_item.done","output_index":2,"item":{"id":"rs_2","type":"reasoning",
        \\data: "encrypted_content":"e2","summary":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":3,"item":{"type":"function_call","call_id":"call_A",
        \\data: "name":"read","arguments":"{}"}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    ));
    try testing.expectEqualStrings("a\n\nb\n\nc", recorder.thinking.items);
    try testing.expectEqualStrings("t", recorder.text.items);

    var state = recorder.state.?;
    state.model = "fake/gpt";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = "t", .tool_calls = recorder.calls.items, .state = state } },
    };
    const body = try http.bodyOf(
        @This(),
        arena_state.allocator(),
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
    const input = body.get("input").?.array.items;
    try testing.expectEqual(@as(usize, 5), input.len);
    try testing.expectEqualStrings("e1", input[1].object.get("encrypted_content").?.string);
    try testing.expectEqualStrings("t", input[2].object.get("content").?.string);
    try testing.expectEqualStrings("e2", input[3].object.get("encrypted_content").?.string);
    try testing.expectEqualStrings("call_A", input[4].object.get("call_id").?.string);
}

test "a refusal reaches the sink as text and ends filtered" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.filtered, try http.replay(Parser, &recorder,
        \\data: {"type":"response.refusal.delta","output_index":0,"content_index":0,"delta":"I can't help with that."}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    ));
    try testing.expectEqualStrings("I can't help with that.", recorder.text.items);
}

test "the arguments of a finished call replace the streamed ones" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.tool_calls, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_A",
        \\data: "name":"read","arguments":""}}
        \\
        \\data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":\"x"}
        \\
        \\data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\"path\":\"a\"}"}
        \\
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_A",
        \\data: "name":"read","arguments":""}}
        \\
        \\data: {"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","call_id":"call_B",
        \\data: "name":"read","arguments":""}}
        \\
        \\data: {"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"path\":\"x\"}"}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","call_id":"call_B",
        \\data: "name":"read","arguments":"{\"path\":\"b\"}"}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    ));
    try testing.expectEqual(@as(usize, 2), recorder.calls.items.len);
    try testing.expectEqualStrings("{\"path\":\"a\"}", recorder.calls.items[0].args_json);
    try testing.expectEqualStrings("{\"path\":\"b\"}", recorder.calls.items[1].args_json);
}

test "a call that the reply cut off reaches the sink with the arguments that came" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.length, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_A",
        \\data: "name":"write","arguments":""}}
        \\
        \\data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":"}
        \\
        \\data: {"type":"response.incomplete","response":{"status":"incomplete",
        \\data: "incomplete_details":{"reason":"max_output_tokens"}}}
        \\
        \\
    ));
    try testing.expectEqual(@as(usize, 1), recorder.calls.items.len);
    try testing.expectEqualStrings("{\"path\":", recorder.calls.items[0].args_json);
}

test "message items keep order, phase and reasoning while edited text flattens" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_text.delta","output_index":0,"delta":"Plan"}
        \\
        \\data: {"type":"response.output_text.delta","output_index":0,"delta":"."}
        \\
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_1","type":"message",
        \\data: "role":"assistant","phase":"commentary","content":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"rs_1","type":"reasoning",
        \\data: "encrypted_content":"e1","summary":[]}}
        \\
        \\data: {"type":"response.output_text.delta","output_index":2,"delta":"Done."}
        \\
        \\data: {"type":"response.output_item.done","output_index":2,"item":{"id":"msg_2","type":"message",
        \\data: "role":"assistant","phase":"final_answer","content":[]}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    ));
    try testing.expectEqualStrings("Plan.\n\nDone.", recorder.text.items);
    var state = recorder.state.?;
    var expected: [512]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&expected, "[{{\"type\":\"message\",\"phase\":\"commentary\"," ++
        "\"ranges\":[0,5],\"sha256\":\"{s}\"}}," ++
        "{{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"e1\"}}," ++
        "{{\"type\":\"message\",\"phase\":\"final_answer\",\"ranges\":[7,5],\"sha256\":\"{s}\"}}]", .{
        &sha256Hex("Plan."),
        &sha256Hex("Done."),
    }), state.json);
    state.model = "fake/gpt";

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const replayed = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = recorder.text.items, .tool_calls = &.{}, .state = state } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &replayed, .tools = .empty, .model = &test_model },
    );
    try expectJson(
        "[{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"assistant\",\"content\":\"Plan.\"," ++
            "\"phase\":\"commentary\"}," ++
            "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"e1\"}," ++
            "{\"role\":\"assistant\",\"content\":\"Done.\",\"phase\":\"final_answer\"}]",
        body.get("input").?,
    );

    // Text that a hook changed, also to the same size, goes back whole without the phases.
    for ([_][]const u8{ "Plan. Done!", "Plan.\n\nDone!" }) |text| {
        const edited = [_]provider.Message{
            .{ .user = .{ .text = "a" } },
            .{ .assistant = .{ .text = text, .tool_calls = &.{}, .state = state } },
        };
        const changed = try http.bodyOf(
            @This(),
            arena,
            .{ .system = "", .messages = &edited, .tools = .empty, .model = &test_model },
        );
        try testing.expectEqual(@as(usize, 2), changed.get("input").?.array.items.len);
        try testing.expectEqualStrings(text, changed.get("input").?.array.items[1].object.get("content").?.string);
        try testing.expect(changed.get("input").?.array.items[1].object.get("phase") == null);
    }
}

fn sha256Hex(text: []const u8) [2 * Sha256.digest_length]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(text, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "a message keeps its own text when messages end late or their text interleaves" {
    const cases = [_]struct { events: []const u8, text: []const u8, input: []const u8 }{
        .{
            .events =
            \\data: {"type":"response.output_text.delta","output_index":0,"delta":"Plan."}
            \\
            \\data: {"type":"response.output_text.delta","output_index":2,"delta":"Done."}
            \\
            \\data: {"type":"response.output_item.done","output_index":2,"item":{"id":"msg_2","type":"message",
            \\data: "role":"assistant","phase":"final_answer","content":[]}}
            \\
            \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_1","type":"message",
            \\data: "role":"assistant","phase":"commentary","content":[]}}
            \\
            \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"rs_1","type":"reasoning",
            \\data: "encrypted_content":"e1","summary":[]}}
            \\
            \\data: {"type":"response.completed","response":{"status":"completed"}}
            \\
            \\
            ,
            .text = "Plan.\n\nDone.",
            .input = "[{\"role\":\"assistant\",\"content\":\"Plan.\",\"phase\":\"commentary\"}," ++
                "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"e1\"}," ++
                "{\"role\":\"assistant\",\"content\":\"Done.\",\"phase\":\"final_answer\"}]",
        },
        .{
            .events =
            \\data: {"type":"response.output_text.delta","output_index":0,"delta":"a"}
            \\
            \\data: {"type":"response.output_text.delta","output_index":2,"delta":"b"}
            \\
            \\data: {"type":"response.output_text.delta","output_index":0,"delta":"c"}
            \\
            \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_1","type":"message",
            \\data: "role":"assistant","phase":"commentary","content":[]}}
            \\
            \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"rs_1","type":"reasoning",
            \\data: "encrypted_content":"e1","summary":[]}}
            \\
            \\data: {"type":"response.output_item.done","output_index":2,"item":{"id":"msg_2","type":"message",
            \\data: "role":"assistant","phase":"final_answer","content":[]}}
            \\
            \\data: {"type":"response.completed","response":{"status":"completed"}}
            \\
            \\
            ,
            .text = "a\n\nb\n\nc",
            .input = "[{\"role\":\"assistant\",\"content\":\"ac\",\"phase\":\"commentary\"},{\"type\":\"reasoning\"," ++
                "\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"e1\"}," ++
                "{\"role\":\"assistant\",\"content\":\"b\",\"phase\":\"final_answer\"}]",
        },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder, case.events));
        // The text shows in the order that it came.
        try testing.expectEqualStrings(case.text, recorder.text.items);
        var state = recorder.state.?;
        state.model = "fake/gpt";
        const messages = [_]provider.Message{
            .{ .assistant = .{ .text = recorder.text.items, .tool_calls = &.{}, .state = state } },
        };
        const body = try http.bodyOf(
            @This(),
            arena,
            .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
        );
        try expectJson(case.input, body.get("input").?);

        // Text that a hook changed goes back as the hook left it.
        const edited = try std.mem.replaceOwned(u8, arena, recorder.text.items, "\n\n", " ");
        const changed = [_]provider.Message{.{ .assistant = .{ .text = edited, .tool_calls = &.{}, .state = state } }};
        const plain = try http.bodyOf(
            @This(),
            arena,
            .{ .system = "", .messages = &changed, .tools = .empty, .model = &test_model },
        );
        const input = plain.get("input").?.array.items;
        try testing.expectEqual(@as(usize, 1), input.len);
        try testing.expectEqualStrings(edited, input[0].object.get("content").?.string);
        try testing.expect(input[0].object.get("phase") == null);
    }
}

test "message ranges go back apart only when they are flat pairs inside the text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hash = sha256Hex("a");
    for ([_]struct { []const u8, bool, []const u8 }{
        .{ "[0,1]", true, "" },
        .{ " [ 0 , 1 ] ", true, "" },
        .{ "[0,1,99,1]", false, "" },
        .{ "[0,1,2]", false, "" },
        .{ "[0,1,]", false, "" },
        .{ "[[0,1]]", false, "" },
        .{ "[0,1,[0,1]]", false, "" },
        .{ "[0,-1]", false, "" },
        .{ "[0,1.0]", false, "" },
        .{ "[]", false, "" },
        .{ "[0,1]", false, ",{\"type\":\"message\",\"ranges\":null}" },
    }) |case| {
        const json = try arena.print(
            "[{{\"type\":\"message\",\"phase\":\"commentary\",\"ranges\":{s},\"sha256\":\"{s}\"}}{s}]",
            .{ case[0], &hash, case[2] },
        );
        const messages = [_]provider.Message{
            .{
                .assistant = .{
                    .text = "a",
                    .tool_calls = &.{},
                    .state = .{ .shape = .openai_responses, .model = "fake/gpt", .json = json },
                },
            },
        };
        const body = try http.bodyOf(
            @This(),
            arena,
            .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
        );
        const input = body.get("input").?.array.items;
        try testing.expectEqual(@as(usize, 1), input.len);
        try testing.expectEqualStrings("a", input[0].object.get("content").?.string);
        try testing.expectEqual(case[1], input[0].object.get("phase") != null);
    }
}

test "many short stretches of interleaved text keep their messages" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var events: std.Io.Writer.Allocating = .init(arena);
    for (0..100) |at| {
        try events.writer.print(
            "data: {{\"type\":\"response.output_text.delta\",\"output_index\":{d},\"delta\":\"{s}\"}}\n\n",
            .{ (at % 2) * 2, if (at % 2 == 0) "x" else "y" },
        );
    }
    try events.writer.writeAll(
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_1","type":"message",
        \\data: "role":"assistant","phase":"commentary","content":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"rs_1","type":"reasoning",
        \\data: "encrypted_content":"e1","summary":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":2,"item":{"id":"msg_2","type":"message",
        \\data: "role":"assistant","phase":"final_answer","content":[]}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    );
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.stop, try http.replay(Parser, &recorder, events.written()));
    var state = recorder.state.?;
    state.model = "fake/gpt";
    const messages = [_]provider.Message{
        .{ .assistant = .{ .text = recorder.text.items, .tool_calls = &.{}, .state = state } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
    const input = body.get("input").?.array.items;
    try testing.expectEqual(@as(usize, 3), input.len);
    try testing.expectEqualStrings(&@as([50]u8, @splat('x')), input[0].object.get("content").?.string);
    try testing.expectEqualStrings("commentary", input[0].object.get("phase").?.string);
    try testing.expectEqualStrings("e1", input[1].object.get("encrypted_content").?.string);
    try testing.expectEqualStrings(&@as([50]u8, @splat('y')), input[2].object.get("content").?.string);
    try testing.expectEqualStrings("final_answer", input[2].object.get("phase").?.string);
}

test "the state and the calls keep the order of the reply when its items end in another order" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.tool_calls, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.done","output_index":2,"item":{"type":"function_call","call_id":"call_B",
        \\data: "name":"read","arguments":"{}"}}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","call_id":"call_A",
        \\data: "name":"read","arguments":"{}"}}
        \\
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning",
        \\data: "encrypted_content":"e1","summary":[]}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    ));
    try testing.expectEqualStrings("call_A", recorder.calls.items[0].id);
    try testing.expectEqualStrings("call_B", recorder.calls.items[1].id);
    var state = recorder.state.?;
    try testing.expectEqualStrings(
        "[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"e1\"}," ++
            "{\"type\":\"function_call\",\"call_id\":\"call_A\"},{\"type\":\"function_call\",\"call_id\":\"call_B\"}]",
        state.json,
    );
    state.model = "fake/gpt";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const messages = [_]provider.Message{
        .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = state } },
    };
    const body = try http.bodyOf(
        @This(),
        arena_state.allocator(),
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
    try expectJson(
        "[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"e1\"}," ++
            "{\"type\":\"function_call\",\"call_id\":\"call_A\",\"name\":\"read\",\"arguments\":\"{}\"}," ++
            "{\"type\":\"function_call\",\"call_id\":\"call_B\",\"name\":\"read\",\"arguments\":\"{}\"}]",
        body.get("input").?,
    );
}

test "message keeps order among tool calls and removed call drops its reasoning" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.tool_calls, try http.replay(Parser, &recorder,
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_A",
        \\data: "name":"read","arguments":"{}"}}
        \\
        \\data: {"type":"response.output_text.delta","output_index":1,"delta":"after"}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"msg_1","type":"message",
        \\data: "role":"assistant","content":[]}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    ));
    var state = recorder.state.?;
    state.model = "fake/gpt";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ordered = [_]provider.Message{
        .{ .assistant = .{ .text = "after", .tool_calls = recorder.calls.items, .state = state } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &ordered, .tools = .empty, .model = &test_model },
    );
    try expectJson(
        "[{\"type\":\"function_call\",\"call_id\":\"call_A\",\"name\":\"read\",\"arguments\":\"{}\"}," ++
            "{\"role\":\"assistant\",\"content\":\"after\"}]",
        body.get("input").?,
    );

    var calls: Recorder = .{ .gpa = testing.allocator };
    defer calls.deinit();
    _ = try http.replay(Parser, &calls,
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning",
        \\data: "encrypted_content":"e1","summary":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","call_id":"call_A",
        \\data: "name":"read","arguments":"{}"}}
        \\
        \\data: {"type":"response.output_item.done","output_index":2,"item":{"id":"rs_2","type":"reasoning",
        \\data: "encrypted_content":"e2","summary":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":3,"item":{"type":"function_call","call_id":"call_B",
        \\data: "name":"read","arguments":"{}"}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed"}}
        \\
        \\
    );
    var kept = calls.state.?;
    kept.model = "fake/gpt";
    const removed = [_]provider.Message{
        .{ .assistant = .{ .text = "", .tool_calls = calls.calls.items[1..], .state = kept } },
    };
    const left = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &removed, .tools = .empty, .model = &test_model },
    );
    try expectJson(
        "[{\"type\":\"reasoning\",\"id\":\"rs_2\",\"summary\":[],\"encrypted_content\":\"e2\"}," ++
            "{\"type\":\"function_call\",\"call_id\":\"call_B\",\"name\":\"read\",\"arguments\":\"{}\"}]",
        left.get("input").?,
    );
}

/// The body that `writeChainedBody` writes for `request`, parsed.
fn chainedBody(arena: Allocator, request: provider.Request, chain: *Chain) !std.json.ObjectMap {
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeChainedBody(arena, &body.writer, request, chain);
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{})).object;
}

/// Parses `events` as the reply to a request of `chain` and returns its state, as the model gpt produced it.
fn chainedReply(recorder: *Recorder, chain: *Chain, events: []const u8) !?provider.State {
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    parser.chain = chain;
    try http.feed(testing.allocator, &parser, recorder.sink(), events);
    _ = try parser.end(recorder.sink());
    var state = recorder.state orelse return null;
    state.model = "fake/gpt";
    return state;
}

const test_url = "https://api.example/v1/responses";
const test_headers = [_]std.http.Header{.{ .name = "authorization", .value = "Bearer secret" }};

test "stored reply continues by ID while account, model and history match" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stored = test_model;
    stored.responses = .{ .store = true };

    var chain: Chain = .{};
    chain.identify(test_url, &test_headers);
    const first = [_]provider.Message{.{ .user = .{ .text = "read a" } }};
    const body = try chainedBody(
        arena,
        .{ .system = "be brief", .messages = &first, .tools = .empty, .model = &stored },
        &chain,
    );
    try testing.expect(body.get("previous_response_id") == null);

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    const state = (try chainedReply(&recorder, &chain,
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning",
        \\data: "encrypted_content":"e1","summary":[]}}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","call_id":"call_A",
        \\data: "name":"read","arguments":"{\"path\":\"a\"}"}}
        \\
        \\data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","store":true,
        \\data: "previous_response_id":null}}
        \\
        \\
    )).?;
    try testing.expectEqual(null, std.mem.find(u8, state.json, "secret"));
    try testing.expectEqual(null, std.mem.find(u8, state.json, &std.fmt.bytesToHex(chain.account, .lower)));

    const result: provider.Message = .{ .tool_result = .{ .call_id = "call_A", .text = "A" } };
    const history = [_]provider.Message{
        first[0],
        .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = state } },
        result,
    };
    var next: Chain = .{};
    next.identify(test_url, &test_headers);
    const continued = try chainedBody(
        arena,
        .{
            .system = "be briefer",
            .messages = &history,
            .tools = try tools.definitionsOf(arena, &tools.builtin),
            .model = &stored,
        },
        &next,
    );
    try testing.expectEqualStrings("resp_1", continued.get("previous_response_id").?.string);
    // The server does not keep the instructions or the tools of an earlier reply.
    try testing.expectEqualStrings("be briefer", continued.get("instructions").?.string);
    try testing.expectEqual(tools.builtin.len, continued.get("tools").?.array.items.len);
    try expectJson(
        "[{\"type\":\"function_call_output\",\"call_id\":\"call_A\",\"output\":\"A\"}]",
        continued.get("input").?,
    );

    // A second stored reply on top of the first is continued too.
    var second: Recorder = .{ .gpa = testing.allocator };
    defer second.deinit();
    const later = (try chainedReply(&second, &next,
        \\data: {"type":"response.output_text.delta","output_index":0,"delta":"done"}
        \\
        \\data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","store":true,
        \\data: "previous_response_id":"resp_1"}}
        \\
        \\
    )).?;
    const longer = history ++ [_]provider.Message{
        .{ .assistant = .{ .text = "done", .tool_calls = &.{}, .state = later } },
        .{ .user = .{ .text = "thanks" } },
    };
    var third: Chain = .{};
    third.identify(test_url, &test_headers);
    const again = try chainedBody(
        arena,
        .{ .system = "", .messages = &longer, .tools = .empty, .model = &stored },
        &third,
    );
    try testing.expectEqualStrings("resp_2", again.get("previous_response_id").?.string);
    try expectJson("[{\"role\":\"user\",\"content\":\"thanks\"}]", again.get("input").?);

    const other_args = [_]provider.ToolCall{.{ .id = "call_A", .name = "read", .args_json = "{\"path\":\"b\"}" }};
    var other_model = state;
    other_model.model = "fake/other";
    var edited_state = state;
    edited_state.json = try std.mem.replaceOwned(u8, arena, state.json, "\"e1\"", "\"e2\"");
    var swapped_id = state;
    swapped_id.json = try std.mem.replaceOwned(u8, arena, state.json, "resp_1", "resp_9");
    const trailer = state.json[std.mem.find(u8, state.json, "{\"type\":\"response\"").? .. state.json.len - 1];
    var suffixed = state;
    suffixed.json = try arena.print(
        "{s},{{\"type\":\"reasoning\",\"id\":\"rs_x\",\"encrypted_content\":\"x\"}}]",
        .{state.json[0 .. state.json.len - 1]},
    );
    var twice = state;
    twice.json = try arena.print("{s},{s}]", .{ state.json[0 .. state.json.len - 1], trailer });
    const Case = struct { messages: []const provider.Message, url: []const u8 = test_url, token: []const u8 = "Beare" ++
        "r secret", allowed: bool = true };
    const cases = [_]Case{
        .{ .messages = &.{ .{ .user = .{ .text = "read [redacted]" } }, history[1], result } },
        .{ .messages = &history, .token = "Bearer other" },
        .{ .messages = &history, .url = "https://other.example/v1/responses" },
        .{
            .messages = &.{
                first[0],
                .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = other_model } },
                result,
            },
        },
        .{
            .messages = &.{
                first[0],
                .{ .assistant = .{ .text = "", .tool_calls = &other_args, .state = state } },
                result,
            },
        },
        .{
            .messages = &.{
                first[0],
                .{ .assistant = .{ .text = "hm", .tool_calls = recorder.calls.items, .state = state } },
                result,
            },
        },
        .{
            .messages = &.{
                first[0],
                .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = edited_state } },
                result,
            },
        },
        .{
            .messages = &.{
                first[0],
                .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = swapped_id } },
                result,
            },
        },
        .{
            .messages = &.{
                first[0],
                .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = suffixed } },
                result,
            },
        },
        .{
            .messages = &.{
                first[0],
                .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = twice } },
                result,
            },
        },
        .{ .messages = &history, .allowed = false },
    };
    for (cases) |case| {
        var diverged: Chain = .{ .allowed = case.allowed };
        diverged.identify(case.url, &.{.{ .name = "authorization", .value = case.token }});
        const full = try chainedBody(
            arena,
            .{ .system = "", .messages = case.messages, .tools = .empty, .model = &stored },
            &diverged,
        );
        try testing.expect(full.get("previous_response_id") == null);
        try testing.expect(full.get("input").?.array.items.len >= 3);
    }
}

test "a reply is kept for continuation only when the server confirms that it stored it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stored = test_model;
    stored.responses = .{ .store = true };
    const messages = [_]provider.Message{.{ .user = .{ .text = "a" } }};
    const cases = [_]struct { model: *const models.Entry, response: []const u8 }{
        .{
            .model = &stored,
            .response = "{\"id\":\"resp_1\",\"status\":\"completed\",\"store\":false,\"previous_response_id\":null}",
        },
        .{ .model = &stored, .response = "{\"id\":\"resp_1\",\"status\":\"completed\",\"store\":true}" },
        .{ .model = &stored, .response = "{\"status\":\"completed\",\"store\":true,\"previous_response_id\":null}" },
        .{
            .model = &stored,
            .response = "{\"id\":\"resp_1\",\"status\":\"completed\",\"store\":true," ++
                "\"previous_response_id\":\"resp_0\"}",
        },
        .{
            .model = &test_model,
            .response = "{\"id\":\"resp_1\",\"status\":\"completed\",\"store\":true,\"previous_response_id\":null}",
        },
    };
    for (cases) |case| {
        var chain: Chain = .{};
        chain.identify(test_url, &test_headers);
        _ = try chainedBody(
            arena,
            .{ .system = "", .messages = &messages, .tools = .empty, .model = case.model },
            &chain,
        );
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        const events = try arena.print(
            "data: {{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"ok\"}}\n\ndata: " ++
                "{{\"type\":\"response.completed\",\"response\":{s}}}\n\n",
            .{case.response},
        );
        try testing.expectEqual(null, try chainedReply(&recorder, &chain, events));
    }
}

test "only a 400 or 404 about the previous response ID rejects a continuation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { std.http.Status, []const u8, bool }{
        .{
            .bad_request,
            "{\"error\":{\"message\":\"Previous response with id 'resp_1' not found.\"," ++
                "\"type\":\"invalid_request_error\",\"param\":\"previous_response_id\"," ++
                "\"code\":\"previous_response_not_found\"}}",
            true,
        },
        .{ .not_found, "{\"error\":{\"code\":\"previous_response_not_found\"}}", true },
        .{ .bad_request, "{\"error\":{\"param\":\"previous_response_id\",\"code\":null}}", true },
        .{ .too_many_requests, "{\"error\":{\"code\":\"previous_response_not_found\"}}", false },
        .{ .internal_server_error, "{\"error\":{\"code\":\"previous_response_not_found\"}}", false },
        .{ .unauthorized, "{\"error\":{\"param\":\"previous_response_id\"}}", false },
        .{
            .bad_request,
            "{\"error\":{\"message\":\"previous_response_not_found\",\"code\":\"invalid_value\",\"param\":\"input\"}}",
            false,
        },
        .{ .bad_request, "{\"error\":{\"code\":\"rate_limit_exceeded\"}}", false },
        .{ .bad_request, "\"previous_response_not_found\"", false },
    };
    for (cases) |case| {
        try testing.expectEqual(
            case[2],
            rejectsPrevious(case[0], try std.json.parseFromSliceLeaky(std.json.Value, arena, case[1], .{})),
        );
    }
}

test "function_call items stream tool_call_start and tool_call_delta before end" {
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expect(!try parser.apply(
        "{\"type\":\"response.output_item.added\",\"output_index\":0," ++
            "\"item\":{\"type\":\"function_call\",\"call_id\":\"fc_1\",\"name\":\"display\",\"arguments\":\"\"}}",
        recorder.sink(),
    ));
    try testing.expectEqual(1, recorder.call_starts.items.len);
    try testing.expectEqualStrings("fc_1", recorder.call_starts.items[0].id);
    try testing.expectEqualStrings("display", recorder.call_starts.items[0].name);
    try testing.expectEqual(0, recorder.calls.items.len);

    try testing.expect(!try parser.apply(
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"x\\\":\"}",
        recorder.sink(),
    ));
    try testing.expect(!try parser.apply(
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"1}\"}",
        recorder.sink(),
    ));
    try testing.expectEqual(2, recorder.call_deltas.items.len);
    try testing.expectEqualStrings("fc_1", recorder.call_deltas.items[0].id);
    try testing.expectEqualStrings("{\"x\":", recorder.call_deltas.items[0].delta);
    try testing.expectEqualStrings("1}", recorder.call_deltas.items[1].delta);
    try testing.expectEqual(0, recorder.calls.items.len);
}

test "strict null stripping preserves store=true chain digests" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var defs: provider.ToolSet = .empty;
    try defs.put(arena, "read", .{
        .description = "read a file",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},
        \\"offset":{"type":"integer"}},"required":["path"]}
        ,
    });

    var stored = test_model;
    stored.responses.store = true;
    var chain: Chain = .{};
    chain.identify(test_url, &test_headers);
    const first = [_]provider.Message{.{ .user = .{ .text = "read a" } }};
    _ = try chainedBody(
        arena,
        .{ .system = "", .messages = &first, .tools = defs, .model = &stored },
        &chain,
    );

    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    parser.chain = &chain;
    parser.strict_tools = defs;
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expect(!try parser.apply(
        "{\"type\":\"response.output_item.done\",\"output_index\":0," ++
            "\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\"," ++
            "\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"offset\\\":null}\"}}",
        recorder.sink(),
    ));
    try testing.expect(try parser.apply(
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_strict\",\"status\":\"completed\"," ++
            "\"store\":true,\"previous_response_id\":null}}",
        recorder.sink(),
    ));
    try testing.expectEqual(provider.Finish.tool_calls, try parser.end(recorder.sink()));
    try testing.expectEqualStrings("{\"path\":\"a.txt\"}", recorder.calls.items[0].args_json);

    const state: provider.State = .{
        .shape = .openai_responses,
        .model = "fake/gpt",
        .json = recorder.state.?.json,
    };
    const history = [_]provider.Message{
        first[0],
        .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = state } },
        .{ .tool_result = .{ .call_id = "c1", .text = "ok" } },
    };
    var next: Chain = .{};
    next.identify(test_url, &test_headers);
    const continued = try chainedBody(
        arena,
        .{ .system = "", .messages = &history, .tools = defs, .model = &stored },
        &next,
    );
    try testing.expectEqualStrings("resp_strict", continued.get("previous_response_id").?.string);

    const warm_body = try chainedBody(
        arena,
        .{ .system = "", .messages = &history, .tools = defs, .model = &stored, .max_output = 16, .warm = true },
        &next,
    );
    try testing.expect(!warm_body.get("store").?.bool);
    try testing.expectEqual(@as(?std.json.Value, null), warm_body.get("previous_response_id"));
    try testing.expectEqual(@as(i64, 16), warm_body.get("max_output_tokens").?.integer);
}

test "writeChainedBodyWithOptions emits response.create without stream and supports ws continuation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const model: models.Entry = .{
        .name = "gpt",
        .id = "gpt-5",
        .provider = "openai",
        .shape = .openai_responses,
        .responses = .{ .store = false, .websocket = true },
        .max_output = 1024,
    };
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "first" } },
        .{ .assistant = .{ .text = "reply", .tool_calls = &.{} } },
        .{ .user = .{ .text = "second" } },
    };
    var chain: Chain = .{};
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();

    try writeChainedBodyWithOptions(
        arena,
        &buf.writer,
        .{ .system = "sys", .messages = &messages, .tools = .empty, .model = &model },
        &chain,
        .{ .websocket = true, .ws_previous = "resp_ws_1", .ws_start = 2 },
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, buf.written(), .{});
    const obj = parsed.object;
    try testing.expectEqualStrings("response.create", obj.get("type").?.string);
    try testing.expectEqual(@as(?std.json.Value, null), obj.get("stream"));
    try testing.expect(!obj.get("store").?.bool);
    try testing.expectEqualStrings("resp_ws_1", obj.get("previous_response_id").?.string);
    try testing.expectEqual(@as(usize, 1), obj.get("input").?.array.items.len);
    try testing.expectEqualStrings("second", obj.get("input").?.array.items[0].object.get("content").?.string);
}

test "Parser captures completed_response_id and marks chain.rejected on previous_response_not_found" {
    var diagnostics: Diagnostics = .{};
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    {
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        try testing.expect(!try parser.apply(
            "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hi\"}",
            recorder.sink(),
        ));
        try testing.expect(try parser.apply(
            "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_abc\",\"status\":\"completed\"}}",
            recorder.sink(),
        ));
        try testing.expectEqualStrings("resp_abc", parser.completed_response_id.items);
        try testing.expectEqual(provider.Finish.stop, try parser.end(recorder.sink()));
    }

    {
        var chain: Chain = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        parser.chain = &chain;
        try testing.expectError(
            error.Provider,
            parser.apply(
                "{\"type\":\"error\",\"error\":{\"code\":\"previous_response_not_found\",\"message\":\"gone\"}}",
                recorder.sink(),
            ),
        );
        try testing.expect(chain.rejected);
    }

    {
        var chain: Chain = .{};
        var parser: Parser = .init(testing.allocator, &diagnostics);
        defer parser.deinit();
        parser.chain = &chain;
        try testing.expectError(
            error.Provider,
            parser.apply(
                "{\"type\":\"error\",\"param\":\"previous_response_id\",\"message\":\"invalid\"}",
                recorder.sink(),
            ),
        );
        try testing.expect(chain.rejected);
    }
}

test "openai_responses serializes mixed attachments and preserves prompt regressions" {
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
    const content = mixed.get("input").?.array.items[0].object.get("content").?.array.items;
    try fx.expectMixedParts(content);
    try testing.expectEqualStrings("data:image/png;base64,AQID", content[1].object.get("image_url").?.string);
    try testing.expectEqualStrings("data:image/jpeg;base64,BAUG", content[3].object.get("image_url").?.string);

    const no_img = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.mixed_attachment_prompt }},
        .tools = .empty,
        .model = &txt_model,
    });
    const no_img_text = no_img.get("input").?.array.items[0].object.get("content").?.string;
    try fx.expectMixedText(no_img_text);

    const plain = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.plain_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    try testing.expectEqualStrings("plain hello", plain.get("input").?.array.items[0].object.get("content").?.string);

    const voice = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.voice_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    try testing.expectEqualStrings(
        "typed <transcript>\nspoken\n</transcript>",
        voice.get("input").?.array.items[0].object.get("content").?.string,
    );

    const img_only = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &.{.{ .user = fx.image_only_prompt }},
        .tools = .empty,
        .model = &img_model,
    });
    const img_parts = img_only.get("input").?.array.items[0].object.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 3), img_parts.len);
}

test "a tool result keeps the order of its text and images" {
    const fx = @import("testing.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sent = try fx.orderedRequests(@This(), arena, test_model, "input");
    const unseen = sent[0][sent[0].len - 1].object;
    try testing.expectEqualStrings(fx.ordered_left_out, unseen.get("output").?.string);
    const seen = sent[1][sent[1].len - 1].object.get("output").?.array.items;
    try testing.expectEqual(5, seen.len);
    try testing.expectEqualStrings("Before", seen[0].object.get("text").?.string);
    try testing.expectEqualStrings("data:image/png;base64,AAAA", seen[1].object.get("image_url").?.string);
    try testing.expectEqualStrings("{\"a\":false}\nLast:", seen[2].object.get("text").?.string);
    try testing.expectEqualStrings("data:image/png;base64,BBBB", seen[3].object.get("image_url").?.string);
    try testing.expectEqualStrings("data:image/jpeg;base64,CCCC", seen[4].object.get("image_url").?.string);
}

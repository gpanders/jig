//! A client for the Anthropic Messages API.

const std = @import("std");
const models = @import("models.zig");
const protocol = @import("../protocol/protocol.zig");
const provider = @import("provider.zig");
const tools = @import("../tools/tools.zig");
const Image = @import("../protocol/content.zig").Image;
const http = @import("http.zig");
const chaining = @import("chain.zig");
const strict = @import("strict.zig");

const Allocator = std.mem.Allocator;
const Diagnostics = provider.Diagnostics;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Chain = chaining.Chain;

/// Sent with each request besides the headers of the provider.
pub const headers: []const std.http.Header = &.{.{ .name = "anthropic-version", .value = "2026-10-21" }};

/// Sent with each request of a message thread.
pub const chain_headers: []const std.http.Header = &.{
    .{ .name = "anthropic-beta", .value = "message-threads-2026-08-12" },
};

/// The type of the item that links a reply to its thread. See `chaining.Link`.
const link_kind = "thread";

/// The header that carries the credential by default.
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

/// Writes the JSON body of a streaming Messages request with the full history.
pub fn writeBody(scratch: Allocator, writer: *std.Io.Writer, request: provider.Request) chaining.Error!void {
    return writeRequest(scratch, writer, request, .{});
}

/// Writes the JSON body of a streaming Messages request. With threads enabled,
/// continues the thread of the latest matching reply by sending only newer
/// messages; otherwise starts a fresh thread.
pub fn writeChainedBody(
    scratch: Allocator,
    writer: *std.Io.Writer,
    request: provider.Request,
    chain: *Chain,
) chaining.Error!void {
    if (request.warm or !(request.model.anthropic.threads orelse false)) return writeBody(scratch, writer, request);
    const fixed = fixedDigest(request);
    const start = try chaining.find(scratch, request, chain, link_kind, &fixed, writeHashed);
    return writeRequest(scratch, writer, request, .{ .on = true, .previous = chain.previous, .start = start });
}

/// The request of a message thread.
const Thread = struct {
    on: bool = false,
    /// The ID of the reply that the request continues, or empty to start a thread.
    previous: []const u8 = "",
    /// The first message after that reply.
    start: usize = 0,
};

fn writeRequest(
    scratch: Allocator,
    writer: *std.Io.Writer,
    request: provider.Request,
    thread: Thread,
) chaining.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("model");
    try json.write(request.model.id);
    try json.objectField("stream");
    try json.write(true);
    try json.objectField("max_tokens");
    const max_output = request.maxOutput();
    try json.write(if (max_output > 0) max_output else default_max_tokens);
    switch (thinkingOf(request)) {
        .none => {},
        .off => |kind| {
            try json.objectField("thinking");
            try json.write(.{ .type = kind });
        },
        .adaptive => |effort| {
            try json.objectField("thinking");
            try json.write(.{ .type = "adaptive" });
            try json.objectField("output_config");
            try json.write(.{ .effort = effort });
        },
    }
    if (thread.on) {
        try json.objectField("thread");
        if (thread.previous.len > 0) {
            try json.write(.{ .type = "continue", .previous_message_id = thread.previous });
        } else {
            try json.write(.{ .type = "create" });
        }
        // The server applies it to the last block of each request.
        try json.objectField("cache_control");
        try json.write(ephemeral);
    }
    const continues = thread.previous.len > 0;
    // Breakpoints after the system prompt, the newest reply and the last block cache the prompt as it grows.
    if (request.system.len > 0 and !continues) {
        try json.objectField("system");
        try json.write(.{.{ .type = "text", .text = request.system, .cache_control = ephemeral }});
    }

    const messages = request.messages[thread.start..];
    var last: ?usize = null;
    var newest_reply: ?usize = null;
    if (!thread.on) for (messages, 0..) |message, at| {
        if (!hasContent(message, request.model)) continue;
        last = at;
        if (message == .assistant) newest_reply = at;
    };
    try json.objectField("messages");
    try json.beginArray();
    var role: ?enum { user, assistant } = null;
    for (messages, 0..) |message, at| {
        if (!hasContent(message, request.model)) continue;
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
        try writeBlocks(&json, message, request.model, (!request.warm and at == last) or at == newest_reply);
    }
    if (role != null) {
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();

    if (!continues) {
        try writeTools(scratch, &json, request);
    }
    try json.endObject();
}

fn writeTools(scratch: Allocator, json: *std.json.Stringify, request: provider.Request) chaining.Error!void {
    const strict_tools = request.model.anthropic.strict_tools orelse true;
    const eager = request.model.anthropic.eager_input_streaming orelse true;
    const selected = if (strict_tools) blk: {
        const raw_schemas = try scratch.alloc([]const u8, request.tools.count());
        for (request.tools.values(), raw_schemas) |tool, *dst| dst.* = tool.parameters_json;
        break :blk try strict.selectAnthropic(scratch, raw_schemas);
    } else null;
    try json.objectField("tools");
    try json.beginArray();
    for (request.tools.keys(), request.tools.values(), 0..) |name, tool, index| {
        const strict_json = if (selected) |sel| sel[index] else null;
        try json.beginObject();
        try json.objectField("name");
        try json.write(name);
        try json.objectField("description");
        try json.write(tool.description);
        if (strict_json != null) {
            try json.objectField("strict");
            try json.write(true);
        }
        if (eager) {
            try json.objectField("eager_input_streaming");
            try json.write(true);
        }
        try json.objectField("input_schema");
        try json.print("{s}", .{strict_json orelse tool.parameters_json});
        try json.endObject();
    }
    try json.endArray();
}

const Thinking = union(enum) {
    none,
    off: []const u8,
    adaptive: []const u8,
};

fn thinkingOf(request: provider.Request) Thinking {
    const value = request.model.levels.get(request.level) orelse return .none;
    if (request.level == .off) return .{ .off = value };
    return .{ .adaptive = value };
}

/// A hash of the fields that a thread keeps from the request that created it.
fn fixedDigest(request: provider.Request) [2 * Sha256.digest_length]u8 {
    var hash: Sha256 = .init(.{});
    chaining.hashPart(&hash, request.system);
    switch (thinkingOf(request)) {
        .none => {
            chaining.hashPart(&hash, "");
            chaining.hashPart(&hash, "");
        },
        .off => |kind| {
            chaining.hashPart(&hash, kind);
            chaining.hashPart(&hash, "");
        },
        .adaptive => |effort| {
            chaining.hashPart(&hash, "adaptive");
            chaining.hashPart(&hash, effort);
        },
    }
    chaining.hashPart(&hash, if (request.model.anthropic.strict_tools orelse true) "strict" else "relaxed");
    chaining.hashPart(&hash, if (request.model.anthropic.eager_input_streaming orelse true) "eager" else "buffered");
    for (request.tools.keys(), request.tools.values()) |name, tool| {
        chaining.hashPart(&hash, name);
        chaining.hashPart(&hash, tool.description);
        chaining.hashPart(&hash, tool.parameters_json);
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn writeHashed(
    _: Allocator,
    json: *std.json.Stringify,
    message: provider.Message,
    model: *const models.Entry,
) std.Io.Writer.Error!void {
    return writeBlocks(json, message, model, false);
}

/// Whether an error response refuses the `previous_message_id` of a request
/// before the server generated anything.
pub fn rejectsPrevious(status: std.http.Status, value: std.json.Value) bool {
    if (status != .bad_request and status != .not_found) return false;
    const code = field(field(field(value, "error"), "details"), "error_code") orelse return false;
    const text = switch (code) {
        .string => |text| text,
        else => return false,
    };
    const codes = [_][]const u8{ "thread_not_found", "thread_already_continued", "thread_continue_in_flight" };
    for (codes) |known| if (std.mem.eql(u8, text, known)) return true;
    return false;
}

fn field(value: ?std.json.Value, name: []const u8) ?std.json.Value {
    return switch (value orelse return null) {
        .object => |object| object.get(name),
        else => null,
    };
}

/// The thinking blocks that a reply keeps in its state.
fn blocksOf(assistant: provider.Assistant, model: *const models.Entry) []const u8 {
    const items = http.stateItems(assistant, model);
    if (items.len == 0) return "";
    const link = chaining.linkOf(assistant.state.?.json, link_kind) orelse return items;
    return link.before;
}

const ephemeral = .{ .type = "ephemeral" };

fn hasContent(message: provider.Message, model: *const models.Entry) bool {
    return switch (message) {
        .user => |prompt| prompt.text.len > 0 or prompt.images.len > 0,
        .assistant => |assistant| assistant.text.len > 0 or assistant.tool_calls.len > 0 or blocksOf(
            assistant,
            model,
        ).len > 0,
        .tool_result, .event, .post, .summary => true,
    };
}

/// Writes the content blocks of `message`. With `cache`, its last block is a cache breakpoint.
fn writeBlocks(
    json: *std.json.Stringify,
    message: provider.Message,
    model: *const models.Entry,
    cache: bool,
) std.Io.Writer.Error!void {
    switch (message) {
        .user => |prompt| {
            const sends = prompt.sendsImages(model);
            const has_text = std.mem.trim(u8, prompt.text, &std.ascii.whitespace).len > 0;
            if (sends) for (prompt.images, 0..) |image, index| try writeImage(
                json,
                image,
                cache and !has_text and index == prompt.images.len - 1,
            );
            if (has_text or !sends) try writeText(json, &prompt.parts(model), cache);
        },
        // The format has no role for an event, so it goes as marked user text.
        .event => |event| try writeText(
            json,
            &http.eventParts(event),
            cache,
        ),
        .post => |post| try writeText(json, &post.parts(), cache),
        .summary => |text| try writeText(json, &provider.summaryParts(text), cache),
        .tool_result => |result| {
            try json.beginObject();
            try json.objectField("type");
            try json.write("tool_result");
            try json.objectField("tool_use_id");
            try writeId(json, result.call_id);
            try json.objectField("content");
            if (provider.sendsImages(result, model)) {
                try json.beginArray();
                // An empty text block is an error.
                if (result.text.len > 0) try json.write(.{ .type = "text", .text = result.text });
                for (result.images) |image| try json.write(.{
                    .type = "image",
                    .source = .{ .type = "base64", .media_type = image.media_type, .data = image.data },
                });
                try json.endArray();
            } else {
                try http.writeString(json, &provider.textParts(result));
            }
            try cacheControl(json, cache);
            try json.endObject();
        },
        .assistant => |assistant| {
            const blocks = blocksOf(assistant, model);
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
                try json.print("{s}", .{http.argsObject(call.args_json)});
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
    for (id) |byte| try json.writer.writeByte(
        if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-') byte else '_',
    );
    try json.writer.writeByte('"');
    json.endWriteRaw();
}

/// Writes a text block of the parts joined.
fn writeText(json: *std.json.Stringify, parts: []const []const u8, cache: bool) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("type");
    try json.write("text");
    try json.objectField("text");
    try http.writeString(json, parts);
    try cacheControl(json, cache);
    try json.endObject();
}

fn writeImage(json: *std.json.Stringify, image: Image, cache: bool) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("type");
    try json.write("image");
    try json.objectField("source");
    try json.write(.{ .type = "base64", .media_type = image.media_type, .data = image.data });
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
    message: ?struct { id: []const u8 = "", usage: ?Usage = null } = null,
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
    usage: http.UsageReport = .{},
    diagnostics: *Diagnostics,
    /// The request of the reply, if it may join a thread.
    chain: ?*const Chain = null,
    /// The ID of the reply.
    id: std.ArrayList(u8) = .empty,
    /// A hash of the text that the sink got.
    text: Sha256 = .init(.{}),

    const Block = struct {
        kind: enum { text, thinking, redacted_thinking, tool_use, other },
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        /// The thinking, the redacted data or the tool input.
        content: std.ArrayList(u8) = .empty,
        signature: std.ArrayList(u8) = .empty,
        started: bool = false,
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
        self.id.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Applies the data of one event. Returns true when the message has stopped.
    pub fn apply(self: *Parser, payload: []const u8, out: provider.StreamSink) provider.StreamError!bool {
        const event = try http.parseEvent(Event, &self.arena, payload, self.diagnostics);
        const arena = self.arena.allocator();
        const kind = std.meta.stringToEnum(
            enum {
                message_start,
                content_block_start,
                content_block_delta,
                content_block_stop,
                message_delta,
                message_stop,
                @"error",
            },
            event.type,
        ) orelse return false;
        switch (kind) {
            .message_start => if (event.message) |message| {
                self.addUsage(message.usage);
                self.id.clearRetainingCapacity();
                try self.id.appendSlice(self.gpa, message.id);
            },
            .content_block_start => {
                const start = event.content_block orelse return false;
                if (event.index != self.blocks.items.len) {
                    return self.diagnostics.fail(
                        "block {d} started after block {d}",
                        .{ event.index, self.blocks.items.len },
                    );
                }
                try self.blocks.append(self.gpa, .{ .kind = kinds.get(start.type) orelse .other });
                self.blocks.lockPointers();
                defer self.blocks.unlockPointers();
                const block = &self.blocks.items[event.index];
                try block.id.appendSlice(self.gpa, start.id);
                try block.name.appendSlice(self.gpa, start.name);
                try block.signature.appendSlice(self.gpa, start.signature);
                switch (block.kind) {
                    .text => self.addText(start.text, out),
                    .thinking => if (start.thinking.len > 0) {
                        try block.content.appendSlice(self.gpa, start.thinking);
                        out.thinkingDelta(start.thinking);
                    },
                    .redacted_thinking => try block.content.appendSlice(self.gpa, start.data),
                    .tool_use => if (block.id.items.len > 0 and block.name.items.len > 0) {
                        block.started = true;
                        out.toolCallStart(block.id.items, block.name.items);
                    },
                    .other => {},
                }
            },
            .content_block_delta => {
                const delta = event.delta orelse return false;
                if (event.index >= self.blocks.items.len) {
                    return self.diagnostics.fail("a delta for block {d} arrived before its start", .{event.index});
                }
                self.blocks.lockPointers();
                defer self.blocks.unlockPointers();
                const block = &self.blocks.items[event.index];
                if (std.mem.eql(u8, delta.type, "text_delta")) {
                    self.addText(delta.text, out);
                } else if (std.mem.eql(u8, delta.type, "thinking_delta")) {
                    try block.content.appendSlice(self.gpa, delta.thinking);
                    if (delta.thinking.len > 0) out.thinkingDelta(delta.thinking);
                } else if (std.mem.eql(u8, delta.type, "signature_delta")) {
                    try block.signature.appendSlice(self.gpa, delta.signature);
                } else if (std.mem.eql(u8, delta.type, "input_json_delta")) {
                    try block.content.appendSlice(self.gpa, delta.partial_json);
                    if (block.started and delta.partial_json.len > 0) {
                        out.toolCallDelta(block.id.items, delta.partial_json);
                    }
                }
            },
            .content_block_stop => {},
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
            .@"error" => return http.failStreamError(arena, self.diagnostics, event.@"error" orelse .null),
        }
        return false;
    }

    fn addText(self: *Parser, text: []const u8, out: provider.StreamSink) void {
        if (text.len == 0) return;
        self.text.update(text);
        out.textDelta(text);
    }

    /// Counts arrive as running totals, so each one replaces the last.
    fn addUsage(self: *Parser, usage: ?Usage) void {
        const seen = usage orelse return;
        if (seen.input_tokens) |count| self.usage.counts.input = count;
        if (seen.output_tokens) |count| self.usage.counts.output = count;
        if (seen.cache_read_input_tokens) |count| self.usage.counts.cache_read = count;
        if (seen.cache_creation_input_tokens) |count| self.usage.counts.cache_write = count;
    }

    /// The digest of the reply, if a later request may continue its thread:
    /// the server stores a reply that stops cleanly. `before` holds the
    /// items of the state.
    fn linkOf(self: *const Parser, finish: provider.Finish, before: []const u8) ?chaining.Digest {
        const chain = self.chain orelse return null;
        if (!chain.store or self.id.items.len == 0) return null;
        if (finish != .stop and finish != .tool_calls) return null;
        var text: [Sha256.digest_length]u8 = undefined;
        var text_hash = self.text;
        text_hash.final(&text);
        var digest: chaining.Digest = .init(chain.input, self.id.items, before, &text);
        for (self.blocks.items) |block| {
            if (block.kind != .tool_use) continue;
            digest.addCall(
                block.id.items,
                block.name.items,
                if (block.content.items.len > 0) block.content.items else "{}",
            );
        }
        return digest;
    }

    /// Hands the usage, the thinking blocks as state and the tool calls to
    /// the sink and returns how the reply ended.
    pub fn end(self: *Parser, out: provider.StreamSink) provider.StreamError!provider.Finish {
        // A reply that ended badly was billed too.
        self.usage.report(out);
        if (!self.stopped) return self.diagnostics.failRetryable("the stream ended before the reply finished", .{});
        const finish = self.finish orelse return self.diagnostics.fail("the reply ended without a stop reason", .{});

        var state: std.Io.Writer.Allocating = .init(self.gpa);
        defer state.deinit();
        var json: std.json.Stringify = .{ .writer = &state.writer };
        var kept = false;
        json.beginArray() catch return error.OutOfMemory;
        for (self.blocks.items) |block| {
            const written = switch (block.kind) {
                // The API rejects thinking without its signature, which a cut-off reply lacks.
                .thinking => if (block.signature.items.len == 0) continue else json.write(
                    .{ .type = "thinking", .thinking = block.content.items, .signature = block.signature.items },
                ),
                .redacted_thinking => json.write(.{ .type = "redacted_thinking", .data = block.content.items }),
                else => continue,
            };
            written catch return error.OutOfMemory;
            kept = true;
        }
        if (self.linkOf(finish, state.written()[1..])) |link| {
            var buffer: [256]u8 = undefined;
            if (chaining.writeLink(&buffer, link_kind, self.id.items, link)) |item| {
                json.beginWriteRaw() catch return error.OutOfMemory;
                state.writer.writeAll(item) catch return error.OutOfMemory;
                json.endWriteRaw();
                kept = true;
            }
        }
        json.endArray() catch return error.OutOfMemory;
        if (kept) out.keepState(.{ .shape = .anthropic_messages, .json = state.written() });

        self.blocks.lockPointers();
        defer self.blocks.unlockPointers();
        const arena = self.arena.allocator();
        for (self.blocks.items) |block| {
            if (block.kind != .tool_use) continue;
            if (block.content.items.len > 0 and !(try std.json.validate(arena, block.content.items))) {
                if (finish == .length) continue;
                return self.diagnostics.fail("the input of the call of {s} is not JSON", .{block.name.items});
            }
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
    .levels = .init(.{ .off = "disabled", .low = "low", .medium = "medium", .high = "high", .max = "max" }),
    .max_output = 4096,
};

const expectJson = http.expectJson;

test "a prompt's images come before its text for vision models or become a note otherwise" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const images = [_]Image{.{ .media_type = "image/png", .data = "iVBO" }};
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "what is [image 1]?", .images = &images } },
        .{ .user = .{ .text = "", .images = &images } },
    };
    var seeing = test_model;
    seeing.images = true;
    const blind = test_model;

    const seen = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &seeing },
    );
    try expectJson(
        "[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBO\"}}," ++
            "{\"type\":\"text\",\"text\":\"what is [image 1]?\"}," ++
            "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBO\"}," ++
            "\"cache_control\":{\"type\":\"ephemeral\"}}]",
        seen.get("messages").?.array.items[0].object.get("content").?,
    );
    const unseen = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &blind },
    );
    try expectJson(
        "[{\"type\":\"text\",\"text\":\"what is [image 1]?\\n" ++ provider.image_left_out ++ "\"}," ++
            "{\"type\":\"text\",\"text\":\"" ++ provider.image_left_out ++ "\"," ++
            "\"cache_control\":{\"type\":\"ephemeral\"}}]",
        unseen.get("messages").?.array.items[0].object.get("content").?,
    );
}

test "tool result images follow text for vision models or become notes otherwise" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
    try expectJson(
        "{\"type\":\"tool_result\",\"tool_use_id\":\"call_1\",\"content\":[{\"type\":\"text\",\"text\":\"a.png: " ++
            "image/png, 3 bytes\"}," ++
            "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBO\"}}]," ++
            "\"cache_control\":{\"type\":\"ephemeral\"}}",
        seen.get("messages").?.array.items[2].object.get("content").?.array.items[0],
    );
    const unseen = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &blind },
    );
    const result = unseen.get("messages").?.array.items[2].object.get("content").?.array.items[0];
    try testing.expectEqualStrings(
        "a.png: image/png, 3 bytes\n" ++ provider.image_left_out,
        result.object.get("content").?.string,
    );
}

test "request body includes model, cached system prompt, turns and tools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const calls = [_]provider.ToolCall{
        .{ .id = "toolu_1", .name = "read", .args_json = "{\"path\":\"a\"}" },
        .{ .id = "toolu_2", .name = "read", .args_json = "{\"path\":\"b\"}" },
    };
    const state: provider.State = .{
        .shape = .anthropic_messages,
        .model = "fake/claude",
        .json = "[{\"type\":\"thinking\",\"thinking\":\"hm\",\"signature\":\"sig\"}]",
    };
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "read them" } },
        .{ .assistant = .{ .text = "", .thinking = "hm", .tool_calls = &calls, .state = state } },
        .{ .tool_result = .{ .call_id = "toolu_1", .text = "A" } },
        .{ .tool_result = .{ .call_id = "toolu_2", .text = "B" } },
        .{ .event = .{ .source = "bash", .text = "job 1 \"x\" ended" } },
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

    try testing.expectEqualStrings("claude-test", body.get("model").?.string);
    try testing.expect(body.get("stream").?.bool);
    try testing.expectEqual(@as(i64, 4096), body.get("max_tokens").?.integer);
    try expectJson("{\"type\":\"disabled\"}", body.get("thinking").?);
    try testing.expect(body.get("output_config") == null);
    try expectJson(
        "[{\"type\":\"text\",\"text\":\"be brief\",\"cache_control\":{\"type\":\"ephemeral\"}}]",
        body.get("system").?,
    );

    const sent = body.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 3), sent.len);
    try expectJson("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"read them\"}]}", sent[0]);
    // The signed thinking goes back unchanged, before the calls. The last block
    // of the newest reply is a cache breakpoint.
    try expectJson(
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"hm\",\"signature\":\"sig\"}," ++
            "{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read\",\"input\":{\"path\":\"a\"}}," ++
            "{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"read\",\"input\":{\"path\":\"b\"}," ++
            "\"cache_control\":{\"type\":\"ephemeral\"}}]}",
        sent[1],
    );
    // Results and events join one user turn, and the last block is a cache breakpoint.
    try expectJson(
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":\"A\"}," ++
            "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_2\",\"content\":\"B\"}," ++
            "{\"type\":\"text\",\"text\":\"<event source=\\\"bash\\\">job 1 \\\"x\\\" ended</event>\"," ++
            "\"cache_control\":{\"type\":\"ephemeral\"}}]}",
        sent[2],
    );

    const sent_tools = body.get("tools").?.array.items;
    try testing.expectEqual(tools.builtin.len, sent_tools.len);
    var strict_count: usize = 0;
    for (tools.builtin, sent_tools) |definition, tool| {
        try testing.expectEqualStrings(definition.name, tool.object.get("name").?.string);
        try testing.expectEqualStrings(definition.description, tool.object.get("description").?.string);
        try testing.expect(tool.object.get("eager_input_streaming").?.bool);
        const input_schema = tool.object.get("input_schema").?.object;
        try testing.expectEqualStrings("object", input_schema.get("type").?.string);
        if (tool.object.get("strict")) |flag| {
            try testing.expect(flag.bool);
            try testing.expectEqual(false, input_schema.get("additionalProperties").?.bool);
            strict_count += 1;
        }
    }
    try testing.expect(strict_count >= tools.builtin.len - 1);

    var relaxed = test_model;
    relaxed.anthropic.strict_tools = false;
    relaxed.anthropic.eager_input_streaming = false;
    const relaxed_body = try http.bodyOf(@This(), arena, .{
        .system = "",
        .messages = &messages,
        .tools = try tools.definitionsOf(arena, &tools.builtin),
        .model = &relaxed,
    });
    for (relaxed_body.get("tools").?.array.items) |tool| {
        try testing.expect(tool.object.get("strict") == null);
        try testing.expect(tool.object.get("eager_input_streaming") == null);
    }
}

test "the body leaves out an empty system prompt, empty text and a reply without content" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = "", .tool_calls = &.{} } },
        .{ .user = .{ .text = "b" } },
        .{ .assistant = .{ .text = "c", .tool_calls = &.{} } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
    try testing.expect(body.get("system") == null);
    try expectJson(
        "[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"text\",\"text\":\"b\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"c\"," ++
            "\"cache_control\":{\"type\":\"ephemeral\"}}]}]",
        body.get("messages").?,
    );
}

test "the state of another shape or another model does not go back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const thinking = "[{\"type\":\"thinking\",\"thinking\":\"hm\",\"signature\":\"sig\"}]";
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{
            .assistant = .{
                .text = "b",
                .tool_calls = &.{},
                .state = .{ .shape = .chat_completions, .model = "fake/claude", .json = "[{\"type\":\"reasoning\"}]" },
            },
        },
        .{ .user = .{ .text = "c" } },
        .{
            .assistant = .{
                .text = "d",
                .tool_calls = &.{},
                .state = .{ .shape = .anthropic_messages, .model = "other/claude", .json = thinking },
            },
        },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
    const sent = body.get("messages").?.array.items;
    try expectJson("{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"b\"}]}", sent[1]);
    try expectJson(
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"d\"," ++
            "\"cache_control\":{\"type\":\"ephemeral\"}}]}",
        sent[3],
    );
}

test "a reasoning level asks for adaptive thinking with the effort that the model calls it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]protocol.Level{ .low, .medium, .high, .max }) |level| {
        const body = try http.bodyOf(
            @This(),
            arena,
            .{ .system = "", .messages = &.{}, .tools = .empty, .model = &test_model, .level = level },
        );
        try expectJson("{\"type\":\"adaptive\"}", body.get("thinking").?);
        try testing.expectEqualStrings(
            test_model.levels.get(level).?,
            body.get("output_config").?.object.get("effort").?.string,
        );
    }
    var between_tools = test_model;
    between_tools.levels.set(.off, "between_tools");
    const off_body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &.{}, .tools = .empty, .model = &between_tools, .level = .off },
    );
    try expectJson("{\"type\":\"between_tools\"}", off_body.get("thinking").?);
    try testing.expect(off_body.get("output_config") == null);

    var always_on = test_model;
    always_on.levels.set(.off, null);
    const omitted_off = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &.{}, .tools = .empty, .model = &always_on, .level = .off },
    );
    try testing.expect(omitted_off.get("thinking") == null);
    try testing.expect(omitted_off.get("output_config") == null);

    const plain: models.Entry = .{
        .name = "p",
        .id = "p",
        .provider = "fake",
        .shape = .anthropic_messages,
        .max_output = 0,
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &.{}, .tools = .empty, .model = &plain, .level = .high },
    );
    try testing.expect(body.get("thinking") == null);
    // The API needs a limit.
    try testing.expect(body.get("max_tokens").?.integer > 0);
}

test "a text reply reaches the sink with its usage, cache reads and writes apart" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(
        provider.Finish.stop,
        try http.replay(Parser, &recorder, @embedFile("testdata/anthropic_text.sse")),
    );
    try testing.expectEqualStrings("Hello there!", recorder.text.items);
    try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
    try testing.expectEqual(
        provider.Usage{ .input = 25, .output = 15, .cache_read = 2000, .cache_write = 100 },
        recorder.usage.?,
    );
    try testing.expectEqual(null, recorder.state);
}

test "tool input fragments concatenate per call with empty object default" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(
        provider.Finish.tool_calls,
        try http.replay(Parser, &recorder, @embedFile("testdata/anthropic_tools.sse")),
    );
    try testing.expectEqualStrings("Reading both.", recorder.text.items);
    try testing.expectEqual(@as(usize, 2), recorder.calls.items.len);
    try testing.expectEqualStrings("toolu_01A", recorder.calls.items[0].id);
    try testing.expectEqualStrings("read", recorder.calls.items[0].name);
    try testing.expectEqualStrings("{\"path\": \"a.txt\"}", recorder.calls.items[0].args_json);
    try testing.expectEqualStrings("toolu_01B", recorder.calls.items[1].id);
    try testing.expectEqualStrings("{}", recorder.calls.items[1].args_json);
    try testing.expectEqual(provider.Usage{ .input = 472, .output = 89 }, recorder.usage.?);
}

test "thinking streams to sink while signed and redacted blocks persist in state" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expectEqual(
        provider.Finish.stop,
        try http.replay(Parser, &recorder, @embedFile("testdata/anthropic_thinking.sse")),
    );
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
    var kept = state;
    kept.model = "fake/claude";
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = "391", .tool_calls = &.{}, .state = kept } },
    };
    const body = try http.bodyOf(
        @This(),
        arena_state.allocator(),
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
    const content = body.get("messages").?.array.items[1].object.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 3), content.len);
    try testing.expectEqualStrings("EqQBCgIYAhIM1gbcDa9GJwZA2b3h", content[0].object.get("signature").?.string);
    try testing.expectEqualStrings("redacted_thinking", content[1].object.get("type").?.string);
}

test "stop reasons map to Finish variants and unknown ones report their name" {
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
        const event = try std.mem.print(
            &buffer,
            "{{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":3}}}}",
            .{case[0]},
        );

        _ = try parser.apply(event, recorder.sink());
        try testing.expect(try parser.apply("{\"type\":\"message_stop\"}", recorder.sink()));
        try testing.expectEqual(case[1], try parser.end(recorder.sink()));
        if (case[1] == .other) {
            try testing.expectEqualStrings("stop reason: pause_turn", diagnostics.message());
        }
    }
}

test "a stream that ends before the message stops is an error that still reports usage" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectError(error.Provider, http.replay(Parser, &recorder,
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":4,"output_tokens":1}}}
        \\
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"read",
        \\data: "input":{}}}
        \\
        \\
    ));
    try testing.expectEqual(@as(usize, 0), recorder.calls.items.len);
    try testing.expectEqual(provider.Usage{ .input = 4, .output = 1 }, recorder.usage.?);
}

test "an error event, a delta for an unknown block and an event that is not JSON are errors with a detail" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}", "Overloaded" },
        .{
            "{\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"text_delta\",\"text\":\"a\"}}",
            "a delta for block 3 arrived before its start",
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

test "tool input that is not JSON is an error" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectError(error.Provider, http.replay(Parser, &recorder,
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"read",
        \\data: "input":{}}}
        \\
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\
    ));
}

test "truncated tool input on max_tokens finishes with length instead of error" {
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    try testing.expectEqual(provider.Finish.length, try http.replay(Parser, &recorder,
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"write",
        \\data: "input":{}}}
        \\
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta",
        \\data: "partial_json":"{\"path\":\"a.zig\",\"content\":\"cut off"}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":9}}
        \\
        \\data: {"type":"message_stop"}
        \\
        \\
    ));
    try testing.expectEqual(@as(usize, 0), recorder.calls.items.len);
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
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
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
        .{ .user = .{ .text = "a" } },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "functions.read:0", .text = "A" } },
        .{ .tool_result = .{ .call_id = "", .text = "B" } },
    };
    const body = try http.bodyOf(
        @This(),
        arena,
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
    );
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
    try testing.expectEqual(provider.Finish.length, try http.replay(Parser, &recorder,
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"",
        \\data: "signature":""}}
        \\
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"long"}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":9}}
        \\
        \\data: {"type":"message_stop"}
        \\
        \\
    ));
    try testing.expectEqualStrings("long", recorder.thinking.items);
    try testing.expectEqual(null, recorder.state);
}

/// The body that `writeChainedBody` writes for `request`, parsed.
fn chainedBody(arena: Allocator, request: provider.Request, chain: *Chain) !std.json.ObjectMap {
    var body: std.Io.Writer.Allocating = .init(arena);
    try writeChainedBody(arena, &body.writer, request, chain);
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{})).object;
}

/// Parses `events` as the reply to a request of `chain` and returns its state, as the model claude produced it.
fn chainedReply(recorder: *Recorder, chain: *const Chain, events: []const u8) !?provider.State {
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    parser.chain = chain;
    try http.feed(testing.allocator, &parser, recorder.sink(), events);
    _ = try parser.end(recorder.sink());
    var state = recorder.state orelse return null;
    state.model = "fake/claude";
    return state;
}

const test_url = "https://api.example/v1/messages";
const test_headers = [_]std.http.Header{.{ .name = "x-api-key", .value = "secret" }};

test "thread continuation sends only new messages while fixed fields and history match" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded = test_model;
    threaded.anthropic = .{ .threads = true };

    var chain: Chain = .{};
    chain.identify(test_url, &test_headers);
    const first = [_]provider.Message{.{ .user = .{ .text = "read a" } }};
    const created = try chainedBody(
        arena,
        .{
            .system = "be brief",
            .messages = &first,
            .tools = try tools.definitionsOf(arena, &tools.builtin),
            .model = &threaded,
            .level = .high,
        },
        &chain,
    );
    try expectJson("{\"type\":\"create\"}", created.get("thread").?);
    try expectJson("{\"type\":\"ephemeral\"}", created.get("cache_control").?);
    try expectJson(
        "[{\"type\":\"text\",\"text\":\"be brief\",\"cache_control\":{\"type\":\"ephemeral\"}}]",
        created.get("system").?,
    );
    try testing.expectEqual(tools.builtin.len, created.get("tools").?.array.items.len);
    try expectJson(
        "[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"read a\"}]}]",
        created.get("messages").?,
    );

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    const state = (try chainedReply(&recorder, &chain,
        \\data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":5}}}
        \\
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"hm",
        \\data: "signature":"sig"}}
        \\
        \\data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"call_A","name":"read"}}
        \\
        \\data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta",
        \\data: "partial_json":"{\"path\":\"a\"}"}}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}
        \\
        \\data: {"type":"message_stop"}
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
            .system = "be brief",
            .messages = &history,
            .tools = try tools.definitionsOf(arena, &tools.builtin),
            .model = &threaded,
            .level = .high,
        },
        &next,
    );
    try expectJson("{\"type\":\"continue\",\"previous_message_id\":\"msg_1\"}", continued.get("thread").?);
    try expectJson("{\"type\":\"ephemeral\"}", continued.get("cache_control").?);
    try expectJson("{\"type\":\"adaptive\"}", continued.get("thinking").?);
    try testing.expect(continued.get("system") == null);
    try testing.expect(continued.get("tools") == null);
    try expectJson(
        "[{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"call_A\",\"content\":\"A\"}]}]",
        continued.get("messages").?,
    );

    var second: Recorder = .{ .gpa = testing.allocator };
    defer second.deinit();
    const later = (try chainedReply(&second, &next,
        \\data: {"type":"message_start","message":{"id":"msg_2"}}
        \\
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"do"}}
        \\
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ne"}}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}
        \\
        \\data: {"type":"message_stop"}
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
        .{
            .system = "be brief",
            .messages = &longer,
            .tools = try tools.definitionsOf(arena, &tools.builtin),
            .model = &threaded,
            .level = .high,
        },
        &third,
    );
    try expectJson("{\"type\":\"continue\",\"previous_message_id\":\"msg_2\"}", again.get("thread").?);
    try expectJson(
        "[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"thanks\"}]}]",
        again.get("messages").?,
    );

    const other_args = [_]provider.ToolCall{.{ .id = "call_A", .name = "read", .args_json = "{\"path\":\"b\"}" }};
    var other_model = state;
    other_model.model = "fake/other";
    var edited_state = state;
    edited_state.json = try std.mem.replaceOwned(u8, arena, state.json, "\"sig\"", "\"sig2\"");
    const Case = struct {
        messages: ?[]const provider.Message = null,
        system: []const u8 = "be brief",
        tools: ?provider.ToolSet = null,
        level: protocol.Level = .high,
        token: []const u8 = "secret",
        allowed: bool = true,
    };
    const cases = [_]Case{
        .{ .system = "be briefer" },
        .{ .tools = try tools.definitionsOf(arena, tools.builtin[0..1]) },
        .{ .level = .low },
        .{ .level = .off },
        .{ .token = "other" },
        .{ .allowed = false },
        .{ .messages = &.{ .{ .user = .{ .text = "read [redacted]" } }, history[1], result } },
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
                .{ .assistant = .{ .text = "", .tool_calls = recorder.calls.items, .state = other_model } },
                result,
            },
        },
    };
    for (cases) |case| {
        var diverged: Chain = .{ .allowed = case.allowed };
        diverged.identify(test_url, &.{.{ .name = "x-api-key", .value = case.token }});
        const full = try chainedBody(
            arena,
            .{
                .system = case.system,
                .messages = case.messages orelse &history,
                .tools = case.tools orelse try tools.definitionsOf(arena, &tools.builtin),
                .model = &threaded,
                .level = case.level,
            },
            &diverged,
        );
        try expectJson("{\"type\":\"create\"}", full.get("thread").?);
        try testing.expect(full.get("system") != null);
        try testing.expectEqual(3, full.get("messages").?.array.items.len);
    }

    var replayed: Chain = .{ .allowed = false };
    replayed.identify(test_url, &test_headers);
    const full = try chainedBody(
        arena,
        .{
            .system = "be brief",
            .messages = &history,
            .tools = try tools.definitionsOf(arena, &tools.builtin),
            .model = &threaded,
            .level = .high,
        },
        &replayed,
    );
    try expectJson(
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"hm\",\"signature\":\"sig\"}," ++
            "{\"type\":\"tool_use\",\"id\":\"call_A\",\"name\":\"read\",\"input\":{\"path\":\"a\"}}]}",
        full.get("messages").?.array.items[1],
    );
}

test "a reply is kept in a thread only after it stops cleanly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded = test_model;
    threaded.anthropic = .{ .threads = true };
    const messages = [_]provider.Message{.{ .user = .{ .text = "a" } }};
    const cases = [_]struct {
        model: *const models.Entry,
        start: []const u8 = "{\"id\":\"msg_1\"}",
        stop: []const u8 = "end_turn",
    }{
        .{ .model = &threaded, .stop = "refusal" },
        .{ .model = &threaded, .stop = "max_tokens" },
        .{ .model = &threaded, .start = "{}" },
        .{ .model = &test_model },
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
            \\data: {{"type":"message_start","message":{s}}}
            \\
            \\data: {{"type":"content_block_start","index":0,"content_block":{{"type":"text","text":"ok"}}}}
            \\
            \\data: {{"type":"message_delta","delta":{{"stop_reason":"{s}"}}}}
            \\
            \\data: {{"type":"message_stop"}}
            \\
            \\
        , .{ case.start, case.stop });
        try testing.expectEqual(null, try chainedReply(&recorder, &chain, events));
    }
}

test "only a thread error about the previous message rejects a continuation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { std.http.Status, []const u8, bool }{
        .{
            .not_found,
            "{\"type\":\"error\",\"error\":{\"type\":\"not_found_error\",\"message\":\"gone\"," ++
                "\"details\":{\"error_code\":\"thread_not_found\"}}}",
            true,
        },
        .{ .bad_request, "{\"error\":{\"details\":{\"error_code\":\"thread_already_continued\"}}}", true },
        .{ .bad_request, "{\"error\":{\"details\":{\"error_code\":\"thread_continue_in_flight\"}}}", true },
        .{ .bad_request, "{\"error\":{\"details\":{\"error_code\":\"thread_fingerprint_mismatch\"}}}", false },
        .{
            .bad_request,
            "{\"error\":{\"details\":{\"error_code\":\"thread_unsupported_request\"," ++
                "\"unsupported\":[\"cache_control\"]}}}",
            false,
        },
        .{
            .not_found,
            "{\"type\":\"error\",\"error\":{\"type\":\"not_found_error\",\"message\":\"model: claude-nope\"}}",
            false,
        },
        .{ .internal_server_error, "{\"error\":{\"details\":{\"error_code\":\"thread_not_found\"}}}", false },
        .{ .too_many_requests, "{\"error\":{\"details\":{\"error_code\":\"thread_not_found\"}}}", false },
        .{ .not_found, "\"thread_not_found\"", false },
    };
    for (cases) |case| {
        try testing.expectEqual(
            case[2],
            rejectsPrevious(case[0], try std.json.parseFromSliceLeaky(std.json.Value, arena, case[1], .{})),
        );
    }
}

test "tool_use blocks stream tool_call_start and tool_call_delta before end" {
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();

    try testing.expect(!try parser.apply(
        "{\"type\":\"content_block_start\",\"index\":0," ++
            "\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"display\"}}",
        recorder.sink(),
    ));
    try testing.expectEqual(1, recorder.call_starts.items.len);
    try testing.expectEqualStrings("tu_1", recorder.call_starts.items[0].id);
    try testing.expectEqualStrings("display", recorder.call_starts.items[0].name);
    try testing.expectEqual(0, recorder.calls.items.len);

    try testing.expect(!try parser.apply(
        "{\"type\":\"content_block_delta\",\"index\":0," ++
            "\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"a\\\":\"}}",
        recorder.sink(),
    ));
    try testing.expect(!try parser.apply(
        "{\"type\":\"content_block_delta\",\"index\":0," ++
            "\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"1}\"}}",
        recorder.sink(),
    ));
    try testing.expectEqual(2, recorder.call_deltas.items.len);
    try testing.expectEqualStrings("tu_1", recorder.call_deltas.items[0].id);
    try testing.expectEqualStrings("{\"a\":", recorder.call_deltas.items[0].delta);
    try testing.expectEqualStrings("1}", recorder.call_deltas.items[1].delta);
    try testing.expectEqual(0, recorder.calls.items.len);
}

test "warm request keeps breakpoint on newest reply and omits tail breakpoint and threads" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var threaded = test_model;
    threaded.anthropic.threads = true;
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "hi" } },
        .{ .assistant = .{ .text = "hello", .tool_calls = &.{} } },
        .{ .user = .{ .text = "." } },
    };
    var chain: Chain = .{};
    const body = try chainedBody(
        arena,
        .{
            .system = "be brief",
            .messages = &messages,
            .tools = .empty,
            .model = &threaded,
            .max_output = 1,
            .warm = true,
        },
        &chain,
    );
    try testing.expectEqual(@as(?std.json.Value, null), body.get("thread"));
    try testing.expectEqual(@as(i64, 1), body.get("max_tokens").?.integer);
    const wire_messages = body.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 3), wire_messages.len);
    const reply_block = wire_messages[1].object.get("content").?.array.items[0].object;
    try expectJson("{\"type\":\"ephemeral\"}", reply_block.get("cache_control").?);
    const ping_block = wire_messages[2].object.get("content").?.array.items[0].object;
    try testing.expectEqual(@as(?std.json.Value, null), ping_block.get("cache_control"));
}

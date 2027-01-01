const std = @import("std");

const Latch = @import("../base/Latch.zig");
const owned_post = @import("../base/owned.zig");
const http = @import("../net/http.zig");
const attachments = @import("../protocol/attachments.zig");
const content = @import("../protocol/content.zig");
const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const results = @import("../protocol/result.zig");
const models = @import("models.zig");

/// Where a registered tool is exposed to the model.
pub const ToolVisibility = enum {
    /// Exposed both as a direct model tool and inside `lua`.
    both,
    /// Exposed as a direct model tool only; omitted from `lua`.
    direct,
    /// Exposed inside `lua` only; omitted from direct tool calls.
    lua,
    /// Omitted from both direct tool calls and `lua` until discovered.
    deferred,

    pub fn inDirect(self: ToolVisibility) bool {
        return self == .both or self == .direct;
    }

    pub fn inLua(self: ToolVisibility) bool {
        return self == .both or self == .lua;
    }
};

pub const ToolDefinition = struct {
    description: []const u8,
    /// The JSON Schema of the arguments sent to the model.
    parameters_json: []const u8,
    /// The JSON Schema of the arguments shown in Lua, or empty when it is
    /// `parameters_json`.
    lua_parameters_json: []const u8 = "",
    /// The JSON Schema of the tool's result for Lua callers, or empty.
    result_json: []const u8 = "",
    /// Guidelines added to the system prompt when this tool is offered.
    prompt: []const []const u8 = &.{},
    visibility: ToolVisibility = .both,
    /// Whether the tool can run as a background job.
    background: bool = false,
    /// Whether a caller in Lua can pass a function after the arguments.
    callback: bool = false,
    /// Optional summary of the tool's namespace (the prefix before `__`).
    namespace_description: ?[]const u8 = null,
    collapse: bool = false,
};

pub const ToolSet = std.array_hash_map.String(ToolDefinition);

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    args_json: []const u8,

    pub fn dupe(self: ToolCall, gpa: std.mem.Allocator) error{OutOfMemory}!ToolCall {
        const id = try gpa.dupe(u8, self.id);
        errdefer gpa.free(id);
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        return .{ .id = id, .name = name, .args_json = try gpa.dupe(u8, self.args_json) };
    }

    pub fn deinit(self: ToolCall, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.args_json);
    }
};

pub const Assistant = struct {
    text: []const u8,
    /// Reasoning trace emitted before this reply, sent back on the turn's later
    /// requests for models that require it.
    thinking: []const u8 = "",
    tool_calls: []const ToolCall,
    state: ?State = null,
};

/// Data that an API sent with a reply and needs back in later requests,
/// such as signed reasoning. Only an API of the same shape reads it.
pub const State = struct {
    shape: models.Shape,
    /// The full name of the model that produced it. Another model does not read it.
    model: []const u8 = "",
    /// A JSON value.
    json: []const u8,

    pub fn dupe(self: State, gpa: std.mem.Allocator) std.mem.Allocator.Error!State {
        const model = try gpa.dupe(u8, self.model);
        errdefer gpa.free(model);
        return .{ .shape = self.shape, .model = model, .json = try gpa.dupe(u8, self.json) };
    }

    pub fn deinit(self: State, gpa: std.mem.Allocator) void {
        gpa.free(self.model);
        gpa.free(self.json);
    }
};

pub const ToolResult = struct {
    call_id: []const u8,
    text: []const u8,
    images: []const content.Image = &.{},
    /// The byte offset in `text` where each image belongs, in ascending order.
    /// Empty when all images follow the text.
    image_offsets: []const usize = &.{},

    /// The text and images in order. No text is empty.
    pub fn items(self: *const ToolResult) Items {
        std.debug.assert(self.image_offsets.len == 0 or self.image_offsets.len == self.images.len);
        return .{ .result = self };
    }

    /// Whether text follows an image.
    pub fn interleaved(self: *const ToolResult) bool {
        return self.image_offsets.len > 0 and self.image_offsets[0] < self.text.len;
    }

    pub const Items = struct {
        result: *const ToolResult,
        text_at: usize = 0,
        image_at: usize = 0,

        pub const Item = union(enum) { text: []const u8, image: content.Image };

        pub fn next(self: *Items) ?Item {
            const result = self.result;
            const more = self.image_at < result.images.len;
            const end = if (more and result.image_offsets.len > 0)
                result.image_offsets[self.image_at]
            else
                result.text.len;
            if (self.text_at < end) {
                defer self.text_at = end;
                return .{ .text = result.text[self.text_at..end] };
            }
            if (!more) return null;
            defer self.image_at += 1;
            return .{ .image = result.images[self.image_at] };
        }
    };
};

/// Placeholder text sent to models that do not support images.
pub const image_left_out = "[image left out: the model cannot see images]";

/// A copy of `images` that `gpa` owns.
pub fn dupeImages(gpa: std.mem.Allocator, images: []const content.Image) std.mem.Allocator.Error![]const content.Image {
    const copies = try gpa.alloc(content.Image, images.len);
    var done: usize = 0;
    errdefer {
        for (copies[0..done]) |image| {
            gpa.free(image.media_type);
            gpa.free(image.data);
        }
        gpa.free(copies);
    }
    while (done < images.len) : (done += 1) {
        const media_type = try gpa.dupe(u8, images[done].media_type);
        errdefer gpa.free(media_type);
        copies[done] = .{ .media_type = media_type, .data = try gpa.dupe(u8, images[done].data) };
    }
    return copies;
}

/// Whether `model` gets the images of `result`.
pub fn sendsImages(result: ToolResult, model: *const models.Entry) bool {
    return result.images.len > 0 and model.images;
}

/// An entry that a sender other than the user posted into the conversation.
pub const Posted = struct {
    /// The post's name, or empty.
    name: []const u8 = "",
    /// The id of the sending agent, or empty when no agent sent it.
    from: []const u8 = "",
    text: []const u8,
    content: ?results.ResultContent = null,

    /// The parts of the post as marked user text.
    pub fn parts(self: Posted) [10][]const u8 {
        const named = self.name.len > 0;
        const sent = self.from.len > 0;
        return .{
            "<message",
            if (named) " name=\"" else "",
            self.name,
            if (named) "\"" else "",
            if (sent) " from-agent=\"" else "",
            if (sent) self.from else "",
            if (sent) "\"" else "",
            ">",
            self.text,
            "</message>",
        };
    }

    pub fn dupe(self: Posted, gpa: std.mem.Allocator) error{OutOfMemory}!Posted {
        return owned_post.dupe(gpa, self);
    }

    pub fn deinit(self: Posted, gpa: std.mem.Allocator) void {
        owned_post.deinit(gpa, self);
    }

    pub fn modelParts(
        self: Posted,
        arena: std.mem.Allocator,
        model: *const models.Entry,
    ) std.mem.Allocator.Error![]const Prompt.Part {
        const frame = self.parts();
        const value = self.content orelse results.ResultContent{ .text = self.text };
        const items: []const Prompt.Part = switch (value) {
            .text => |text| &.{.{ .text = text }},
            .json => |json| &.{.{ .text = json.written() }},
            .image => |image| &.{.{ .image = image }},
            .sequence => |items| items,
        };
        var text: std.ArrayList(u8) = .empty;
        for (frame[0..8]) |part| try text.appendSlice(arena, part);
        var output: std.ArrayList(Prompt.Part) = .empty;
        for (items) |item| switch (item) {
            .text => |str| try text.appendSlice(arena, str),
            .image => if (model.images) {
                if (text.items.len > 0) try output.append(arena, .{ .text = text.items });
                try output.append(arena, item);
                text = .empty;
            } else try text.appendSlice(arena, image_left_out),
        };
        try text.appendSlice(arena, frame[9]);
        try output.append(arena, .{ .text = text.items });
        return output.items;
    }
};

/// A prompt from the user.
pub const Prompt = struct {
    text: []const u8,
    occurrences: []const attachments.AttachmentOccurrence = &.{},
    payloads: []const attachments.AttachmentPayload = &.{},
    medium: protocol.PromptMedium = .text,
    /// Length of the typed text at the start of a voice prompt. The rest of
    /// the text is a transcript.
    typed: usize = 0,

    pub fn deinit(self: Prompt, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        attachments.deinitOccurrences(gpa, self.occurrences);
        attachments.deinitPayloads(gpa, self.payloads);
    }

    pub fn dupe(self: Prompt, gpa: std.mem.Allocator) std.mem.Allocator.Error!Prompt {
        const text = try gpa.dupe(u8, self.text);
        errdefer gpa.free(text);
        const occ = try attachments.dupeOccurrences(gpa, self.occurrences);
        errdefer attachments.deinitOccurrences(gpa, occ);
        return .{
            .text = text,
            .occurrences = occ,
            .payloads = try attachments.dupePayloads(gpa, self.payloads),
            .medium = self.medium,
            .typed = self.typed,
        };
    }

    /// Returns the number of image payloads (direct images and image-valued references).
    pub fn imageCount(self: Prompt) usize {
        return attachments.countImages(self.payloads);
    }

    pub const Part = results.ResultContent.Item;

    /// Text and native images in prompt order. A null model returns raw text.
    /// The sequence starts and ends with text. Images borrow the prompt's data.
    pub fn parts(
        self: Prompt,
        arena: std.mem.Allocator,
        model: ?*const models.Entry,
    ) std.mem.Allocator.Error![]const Part {
        const vision = if (model) |entry| entry.images else false;
        const images = if (vision) self.imageCount() else 0;
        const result = try arena.alloc(Part, 1 + 2 * images);
        if (self.payloads.len == 0 and (model == null or self.medium != .voice)) {
            result[0] = .{ .text = self.text };
            return result;
        }

        var out: std.ArrayList(u8) = .empty;
        const typed_len = if (self.medium == .voice) @min(self.typed, self.text.len) else self.text.len;
        const typed_slice = self.text[0..typed_len];
        const sorted = try sortedPasteOccurrences(arena, self.occurrences, self.payloads, typed_len);
        var cursor: usize = 0;
        for (sorted) |occ| {
            const range = occ.range orelse continue;
            const paste = switch (self.payloads[occ.payload]) {
                .paste => |text| text,
                else => continue,
            };
            if (range.start < cursor or range.end > typed_len) continue;
            try out.appendSlice(arena, typed_slice[cursor..range.start]);
            if (model != null) {
                try out.appendSlice(arena, "<attachment type=\"paste\">");
                try appendEscapedAttachmentBody(arena, &out, paste);
                try out.appendSlice(arena, "</attachment>");
            } else {
                try out.appendSlice(arena, paste);
            }
            cursor = range.end;
        }
        try out.appendSlice(arena, typed_slice[cursor..]);
        const wrap = model != null and self.medium == .voice and typed_len < self.text.len;
        if (wrap) try out.appendSlice(arena, "<transcript>\n");
        try out.appendSlice(arena, self.text[typed_len..]);
        if (wrap) try out.appendSlice(arena, "\n</transcript>");
        var next: usize = 0;
        var omitted = false;
        for (self.payloads) |payload| {
            const value: results.ResultContent = switch (payload) {
                .paste => continue,
                .image => |image| .{ .image = image },
                .reference => |ref| ref.content,
            };
            if (model == null and value == .image) continue;
            if (!vision and payload == .image) {
                omitted = true;
                continue;
            }
            if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
            const items: []const Part = switch (value) {
                .text => |text| &.{.{ .text = text }},
                .json => |json| &.{.{ .text = json.written() }},
                .image => |image| &.{.{ .image = image }},
                .sequence => |items| items,
            };
            if (model == null) {
                for (items) |item| {
                    if (item == .text) try out.appendSlice(arena, item.text);
                }
                continue;
            }
            if (payload == .reference) {
                const ref = payload.reference;
                try out.appendSlice(arena, "<attachment type=\"");
                try appendEscapedAttr(arena, &out, ref.provider);
                try out.appendSlice(arena, "\" ref=\"");
                try appendEscapedAttr(arena, &out, ref.display);
                try out.appendSlice(arena, "\">");
            } else {
                try out.appendSlice(arena, "<attachment type=\"image\">");
            }
            for (items) |part| switch (part) {
                .text => |text| try appendEscapedAttachmentBody(arena, &out, text),
                .image => if (vision) {
                    try out.append(arena, '\n');
                    result[next] = .{ .text = out.items };
                    result[next + 1] = part;
                    next += 2;
                    out = .empty;
                    try out.append(arena, '\n');
                } else {
                    try out.appendSlice(arena, image_left_out);
                },
            };
            try out.appendSlice(arena, "</attachment>");
        }
        if (omitted) {
            if (out.items.len > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, image_left_out);
        }
        result[next] = .{ .text = out.items };
        std.debug.assert(next + 1 == result.len);
        return result;
    }
};

fn sortedPasteOccurrences(
    arena: std.mem.Allocator,
    occurrences: []const attachments.AttachmentOccurrence,
    payloads: []const attachments.AttachmentPayload,
    limit: usize,
) std.mem.Allocator.Error![]attachments.AttachmentOccurrence {
    var list: std.ArrayList(attachments.AttachmentOccurrence) = .empty;
    for (occurrences) |occ| {
        if (occ.payload >= payloads.len) continue;
        if (payloads[occ.payload] != .paste) continue;
        const range = occ.range orelse continue;
        if (range.start > range.end or range.end > limit) continue;
        try list.append(arena, occ);
    }
    var i: usize = 1;
    while (i < list.items.len) : (i += 1) {
        const key = list.items[i];
        const key_start = if (key.range) |r| r.start else 0;
        var j = i;
        while (j > 0) : (j -= 1) {
            const prev_start = if (list.items[j - 1].range) |r| r.start else 0;
            if (prev_start <= key_start) break;
            list.items[j] = list.items[j - 1];
        }
        list.items[j] = key;
    }
    return list.items;
}

/// Appends `text` to `out`, escaping XML attribute special characters.
pub fn appendEscapedAttr(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) std.mem.Allocator.Error!void {
    for (text) |ch| switch (ch) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '\r' => try out.appendSlice(arena, "&#13;"),
        '\n' => try out.appendSlice(arena, "&#10;"),
        else => try out.append(arena, ch),
    };
}

/// Appends `text` to `out`, escaping case-insensitive `</attachment` sequences
/// so embedded text cannot terminate the surrounding attachment envelope.
pub fn appendEscapedAttachmentBody(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) std.mem.Allocator.Error!void {
    const needle = "</attachment";
    var cursor: usize = 0;
    while (cursor < text.len) {
        const found = findIgnoreCasePos(text, cursor, needle) orelse {
            try out.appendSlice(arena, text[cursor..]);
            return;
        };
        try out.appendSlice(arena, text[cursor..found]);
        try out.appendSlice(arena, "&lt;/");
        cursor = found + 2;
    }
}

fn findIgnoreCasePos(haystack: []const u8, from: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return from;
    if (from + needle.len > haystack.len) return null;
    var i = from;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

pub const Message = union(enum) {
    user: Prompt,
    assistant: Assistant,
    tool_result: ToolResult,
    post: Posted,
    /// Stands for the part of the conversation before it, which was compacted.
    summary: []const u8,

    pub fn deinit(self: Message, gpa: std.mem.Allocator) void {
        switch (self) {
            .user => |prompt| prompt.deinit(gpa),
            .summary => |text| gpa.free(text),
            .assistant => |assistant| {
                gpa.free(assistant.text);
                gpa.free(assistant.thinking);
                if (assistant.state) |state| state.deinit(gpa);
                for (assistant.tool_calls) |call| call.deinit(gpa);
                gpa.free(assistant.tool_calls);
            },
            .tool_result => |result| {
                gpa.free(result.call_id);
                gpa.free(result.text);
                for (result.images) |image| {
                    gpa.free(image.media_type);
                    gpa.free(image.data);
                }
                gpa.free(result.images);
                gpa.free(result.image_offsets);
            },
            .post => |post| post.deinit(gpa),
        }
    }
};

pub const summary_intro = "The conversation before this point was compacted. This is its summary:\n\n";

pub fn summaryParts(text: []const u8) [4][]const u8 {
    return .{ summary_intro, "<summary>\n", text, "\n</summary>" };
}

pub const Request = struct {
    system: []const u8,
    /// Byte length of the shared static prefix in `system` before a per-agent
    /// tail. Providers with explicit cache breakpoints split `system` at this
    /// boundary when `0 < system_static_len < system.len`.
    system_static_len: usize = 0,
    messages: []const Message,
    tools: ToolSet,
    model: *const models.Entry,
    level: protocol.Level = .off,
    /// Overrides `model.max_output` for this request when non-null.
    max_output: ?u32 = null,
    /// JSON Schema enforced on the reply text, formatted for the model's API
    /// shape. Null for free text.
    output_schema: ?[]const u8 = null,
    /// Session affinity identifier for providers that declare `session_header`.
    session_id: []const u8 = "",
    /// Cache-warming ping: avoid writing a tail cache breakpoint or mutating
    /// server-side thread or stored response state.
    warm: bool = false,

    pub fn maxOutput(self: Request) u32 {
        return self.max_output orelse self.model.max_output;
    }
};

/// One-shot model request from an extension, without tools or agent history.
pub const ChatRequest = struct {
    /// Model name (`provider/name` or unique model name).
    model: []const u8,
    /// The id of the agent that asks; its usage counts the reply. Null when no agent asks.
    agent: ?[]const u8 = null,
    system: []const u8 = "",
    messages: []const Message,
    thinking: protocol.Level = .off,
    max_output: ?u32 = null,
    /// JSON Schema that the reply must match. Its root must be an object.
    schema: ?[]const u8 = null,
    /// Timeout in nanoseconds; 0 disables the timeout.
    timeout_ns: i96 = 60 * std.time.ns_per_s,
    abort: ?*const Latch = null,
    cancel: ?*const Latch = null,
};

pub const ChatReply = struct {
    text: []const u8,
    /// The value of `text` when the request had a schema. Always an object.
    data: ?std.json.Value = null,
    thinking: []const u8,
    finish: Finish,
    model: []const u8,
    usage: Usage,
};

pub const ChatOutcome = union(enum) {
    ok: ChatReply,
    err: []const u8,
    oom,
};

/// Provider-level audio transcription request.
pub const TranscribeApiRequest = struct {
    model: *const models.Entry,
    /// Raw decoded audio bytes.
    data: []const u8,
    /// Audio MIME type (e.g. `audio/wav`).
    media_type: []const u8,
    language: ?[]const u8 = null,
    terms: []const []const u8 = &.{},
    prompt: ?[]const u8 = null,
};

/// One-shot audio transcription request.
pub const TranscribeRequest = struct {
    /// Explicit model name, or null to use the default transcription model.
    model: ?[]const u8 = null,
    /// Raw decoded audio bytes.
    data: []const u8,
    /// Audio MIME type (e.g. `audio/wav`).
    media_type: []const u8,
    language: ?[]const u8 = null,
    terms: []const []const u8 = &.{},
    prompt: ?[]const u8 = null,
    /// Timeout in nanoseconds; 0 disables the timeout.
    timeout_ns: i96 = 60 * std.time.ns_per_s,
    abort: ?*const Latch = null,
    cancel: ?*const Latch = null,
};

pub const TranscribeReply = struct {
    text: []const u8,
    model: []const u8,
};

pub const TranscribeOutcome = union(enum) {
    ok: TranscribeReply,
    err: []const u8,
    oom,
};

/// A question that a classifier model answers.
pub const Question = struct {
    name: []const u8,
    prompt: []const u8,
    kind: Kind,

    pub const Kind = union(enum) {
        /// The descriptions of the two answers are optional.
        yesno: struct { yes: ?[]const u8 = null, no: ?[]const u8 = null },
        choice: []const Option,
        /// Descriptions of the levels, from the lowest to the highest.
        rating: []const []const u8,
    };

    pub const Option = struct { name: []const u8, description: ?[]const u8 = null };
};

pub const Answer = struct {
    /// The question's name.
    name: []const u8,
    value: Value,

    pub const Value = union(enum) {
        /// The probability of yes.
        yesno: f64,
        choice: struct { name: []const u8, probabilities: []const Probability, confidence: f64 },
        /// `score` is the average level, weighted by probability. Levels start at 1.
        rating: struct { score: f64, probabilities: []const f64, confidence: f64 },
    };

    pub const Probability = struct { name: []const u8, value: f64 };
};

/// The answers to a list of questions, in the same order.
pub const Classification = struct {
    answers: []const Answer,
    usage: Usage = .{},
};

/// Provider-level classification request.
pub const ClassifyApiRequest = struct {
    model: *const models.Entry,
    /// The input as JSON: a string, an object, or an array.
    input: []const u8,
    questions: []const Question,
};

/// One-shot classification request.
pub const ClassifyRequest = struct {
    query: Query,
    /// The agent whose usage includes the call. Null counts it toward no agent.
    agent: ?[]const u8 = null,
    abort: ?*const Latch = null,
    cancel: ?*const Latch = null,

    pub const Query = struct {
        /// Classifier model name (`provider/name` or unique model name).
        model: []const u8,
        /// The input as JSON: a string, an object, or an array.
        input: []const u8,
        questions: []const Question,
        /// Timeout in nanoseconds; 0 disables the timeout.
        timeout_ns: i96 = 60 * std.time.ns_per_s,
    };
};

pub const ClassifyReply = struct {
    answers: []const Answer,
    model: []const u8,
    usage: Usage,
};

pub const ClassifyOutcome = union(enum) {
    ok: ClassifyReply,
    err: []const u8,
    oom,
};

pub const Usage = meter.Usage;

pub const Finish = enum {
    stop,
    /// The reply reached the output token limit.
    length,
    tool_calls,
    /// A content filter of the provider stopped the reply.
    filtered,
    /// Another reason, which the diagnostics may name.
    other,
};

/// Receives streaming reply events. Slices are valid only for the duration of
/// the callback (callers must copy retained data). Callbacks may run on a
/// worker thread but never concurrently or after `Provider.stream` returns.
pub const StreamSink = struct {
    ctx: *anyopaque,
    text_delta: ?*const fn (ctx: *anyopaque, delta: []const u8) void,
    thinking_delta: ?*const fn (ctx: *anyopaque, delta: []const u8) void,
    /// Called when the model starts streaming a tool call before its arguments are complete.
    tool_call_start: ?*const fn (ctx: *anyopaque, id: []const u8, name: []const u8) void = null,
    /// Called as argument fragments arrive for a started tool call.
    tool_call_delta: ?*const fn (ctx: *anyopaque, id: []const u8, delta: []const u8) void = null,
    /// Called once the arguments of a call are complete.
    tool_call: ?*const fn (ctx: *anyopaque, call: ToolCall) void,
    /// Invoked at most once if the provider reports usage (including on failed
    /// or aborted replies).
    usage: ?*const fn (ctx: *anyopaque, usage: Usage) void,
    /// Called at most once, before the reply ends.
    state: ?*const fn (ctx: *anyopaque, state: State) void,

    pub fn textDelta(self: StreamSink, delta: []const u8) void {
        if (self.text_delta) |f| f(self.ctx, delta);
    }

    pub fn thinkingDelta(self: StreamSink, delta: []const u8) void {
        if (self.thinking_delta) |f| f(self.ctx, delta);
    }

    pub fn toolCallStart(self: StreamSink, id: []const u8, name: []const u8) void {
        if (self.tool_call_start) |f| f(self.ctx, id, name);
    }

    pub fn toolCallDelta(self: StreamSink, id: []const u8, delta: []const u8) void {
        if (self.tool_call_delta) |f| f(self.ctx, id, delta);
    }

    pub fn toolCall(self: StreamSink, call: ToolCall) void {
        if (self.tool_call) |f| f(self.ctx, call);
    }

    pub fn reportUsage(self: StreamSink, usage: Usage) void {
        if (self.usage) |f| f(self.ctx, usage);
    }

    pub fn keepState(self: StreamSink, state: State) void {
        if (self.state) |f| f(self.ctx, state);
    }
};

/// `ContextOverflow`: the provider refused the request because its context is
/// larger than the model takes.
pub const StreamError = error{ Aborted, Http, Provider, ContextOverflow, OutOfMemory };

pub const Diagnostics = http.Diagnostics;

pub const Provider = struct {
    ctx: *anyopaque,
    streamFn: *const fn (
        ctx: *anyopaque,
        request: Request,
        out: StreamSink,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) StreamError!Finish,
    transcribeFn: ?*const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        request: TranscribeApiRequest,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) StreamError![]const u8 = null,
    classifyFn: ?*const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        request: ClassifyApiRequest,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) StreamError!Classification = null,

    /// Streams one reply to `out` and returns how it ended. Once `abort` is
    /// set, it should return `error.Aborted` soon; `out` may already have
    /// received part of the reply. After `error.Http`, `error.Provider` or an
    /// `other` finish, `diagnostics` may explain why.
    pub fn stream(
        self: Provider,
        request: Request,
        out: StreamSink,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) StreamError!Finish {
        return self.streamFn(self.ctx, request, out, abort, diagnostics);
    }

    /// Transcribes `request` audio and returns the transcript text allocated in `arena`.
    pub fn transcribe(
        self: Provider,
        arena: std.mem.Allocator,
        request: TranscribeApiRequest,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) StreamError![]const u8 {
        const func = self.transcribeFn orelse
            return diagnostics.fail("provider does not support transcription", .{});
        return func(self.ctx, arena, request, abort, diagnostics);
    }

    /// Answers `request`'s questions. `arena` owns the answers.
    pub fn classify(
        self: Provider,
        arena: std.mem.Allocator,
        request: ClassifyApiRequest,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) StreamError!Classification {
        const func = self.classifyFn orelse
            return diagnostics.fail("provider does not support classification", .{});
        return func(self.ctx, arena, request, abort, diagnostics);
    }
};

test "a diagnostic replaces the last one and is cut off at the buffer size" {
    var diagnostics: Diagnostics = .{};
    diagnostics.print("first {d}", .{1});
    diagnostics.print("{s}", .{"second"});
    try std.testing.expectEqualStrings("second", diagnostics.message());

    const long: [2000]u8 = @splat('x');
    diagnostics.print("{s}", .{&long});
    try std.testing.expectEqualStrings(long[0..diagnostics.buffer.len], diagnostics.message());
}

test "httpError marks transient transport errors retryable and permanent errors non-retryable" {
    const retryable = [_]anyerror{
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HttpChunkTruncated,
        error.HttpBodyTruncated,
        error.TlsConnectionTruncated,
        error.EndOfStream,
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.SocketUnconnected,
        error.AddressUnavailable,
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.Timeout,
        error.NameServerFailure,
        error.TemporaryNameServerFailure,
        error.NetworkDown,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.ReadFailed,
        error.WriteFailed,
        error.Unexpected,
    };
    for (retryable) |err| {
        var diagnostics: Diagnostics = .{};
        try std.testing.expectEqual(error.Http, diagnostics.httpError(err));
        try std.testing.expect(diagnostics.retryable);
    }

    const permanent = [_]anyerror{
        error.CertificateVerifyFailed,
        error.CertificateExpired,
        error.TlsAlert,
        error.TlsHandshakeFailed,
        error.InvalidUri,
        error.InvalidHostName,
        error.HttpHeadersInvalid,
    };
    for (permanent) |err| {
        var diagnostics: Diagnostics = .{};
        try std.testing.expectEqual(error.Http, diagnostics.httpError(err));
        try std.testing.expect(!diagnostics.retryable);
    }
}

test "Posted.parts frames a post with its name and sending agent when present" {
    const cases = [_]struct { post: Posted, text: []const u8 }{
        .{ .post = .{ .text = "plain" }, .text = "<message>plain</message>" },
        .{
            .post = .{ .name = "watch.changed", .text = "changed" },
            .text = "<message name=\"watch.changed\">changed</message>",
        },
        .{ .post = .{ .from = "s/2", .text = "hi" }, .text = "<message from-agent=\"s/2\">hi</message>" },
        .{
            .post = .{ .name = "test.note", .from = "s", .text = "both" },
            .text = "<message name=\"test.note\" from-agent=\"s\">both</message>",
        },
    };
    for (cases) |case| {
        const text = try std.mem.concat(std.testing.allocator, u8, &case.post.parts());
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case.text, text);
    }
}

test "posts keep adjacent images inside one message" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var model: models.Entry = .{ .name = "m", .id = "m", .provider = "p", .max_output = 1024, .images = true };
    const image: content.Image = .{ .media_type = "image/png", .data = "aGk=" };
    const post: Posted = .{ .text = "", .content = .{ .sequence = &.{
        .{ .text = "before" }, .{ .image = image }, .{ .image = image }, .{ .text = "after" },
    } } };
    const parts = try post.modelParts(arena, &model);
    try std.testing.expectEqual(4, parts.len);
    try std.testing.expectEqualStrings("<message>before", parts[0].text);
    try std.testing.expectEqualDeep(image, parts[1].image);
    try std.testing.expectEqualDeep(image, parts[2].image);
    try std.testing.expectEqualStrings("after</message>", parts[3].text);
    model.images = false;
    const plain = try post.modelParts(arena, &model);
    const expected = "<message>before" ++ image_left_out ++ image_left_out ++ "after</message>";
    try std.testing.expectEqualStrings(expected, plain[0].text);
}

test "Prompt.parts wraps voice prompts in transcript tags only for a model" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const model: models.Entry = .{ .name = "m", .id = "m", .provider = "p", .max_output = 1024 };
    const voice: Prompt = .{ .text = "refactor the parser", .medium = .voice };
    const for_model = (try voice.parts(arena, &model))[0].text;
    try std.testing.expectEqualStrings("<transcript>\nrefactor the parser\n</transcript>", for_model);

    const mixed: Prompt = .{ .text = "In ws.zig:\nfix the timeout", .medium = .voice, .typed = "In ws.zig:\n".len };
    const mixed_for_model = (try mixed.parts(arena, &model))[0].text;
    try std.testing.expectEqualStrings(
        "In ws.zig:\n<transcript>\nfix the timeout\n</transcript>",
        mixed_for_model,
    );
    const mixed_raw = (try mixed.parts(arena, null))[0].text;
    try std.testing.expectEqualStrings(mixed.text, mixed_raw);

    const raw = (try voice.parts(arena, null))[0].text;
    try std.testing.expectEqualStrings("refactor the parser", raw);

    const typed: Prompt = .{ .text = "typed prompt", .medium = .text };
    const typed_for_model = (try typed.parts(arena, &model))[0].text;
    try std.testing.expectEqualStrings("typed prompt", typed_for_model);

    const empty_voice: Prompt = .{ .text = "", .medium = .voice };
    const empty_for_model = (try empty_voice.parts(arena, &model))[0].text;
    try std.testing.expectEqualStrings("", empty_for_model);
}

test "Prompt.parts substitutes paste markers in place and escapes closing tags" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model: models.Entry = .{ .name = "m", .id = "m", .provider = "p", .max_output = 1024, .images = true };

    const prompt: Prompt = .{
        .text = "é [paste #1 +11 lines] tail",
        .occurrences = &.{.{ .range = .{ .start = 3, .end = 23 }, .payload = 0 }},
        .payloads = &.{.{ .paste = "see @foo and </ATTACHMENT> and </attachment>" }},
    };
    const for_model = (try prompt.parts(arena, &model))[0].text;
    try std.testing.expectEqualStrings(
        "é <attachment type=\"paste\">see @foo and &lt;/ATTACHMENT> and &lt;/attachment></attachment> tail",
        for_model,
    );
    const raw = (try prompt.parts(arena, null))[0].text;
    try std.testing.expectEqualStrings("é see @foo and </ATTACHMENT> and </attachment> tail", raw);

    const mixed: Prompt = .{
        .text = "A [p] Bspoken",
        .medium = .voice,
        .typed = 7,
        .occurrences = &.{.{ .range = .{ .start = 2, .end = 5 }, .payload = 0 }},
        .payloads = &.{.{ .paste = "raw" }},
    };
    const mixed_out = (try mixed.parts(arena, &model))[0].text;
    try std.testing.expectEqualStrings(
        "A <attachment type=\"paste\">raw</attachment> B<transcript>\nspoken\n</transcript>",
        mixed_out,
    );
}

test "Prompt.parts appends deduplicated reference attachments and escapes attributes and body" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text_model: models.Entry = .{ .name = "m", .id = "m", .provider = "p", .max_output = 1024, .images = false };
    const img: content.Image = .{ .media_type = "image/png", .data = "aGk=" };

    const prompt: Prompt = .{
        .text = "check #a and #a",
        .occurrences = &.{
            .{ .range = .{ .start = 6, .end = 8 }, .payload = 0 },
            .{ .range = .{ .start = 13, .end = 15 }, .payload = 0 },
            .{ .range = .{ .start = 0, .end = 5 }, .payload = 1 },
        },
        .payloads = &.{
            .{ .reference = .{
                .provider = "task&\"1\"",
                .value = "a<b\n",
                .display = "#a<\"b\">\n",
                .content = .{ .text = "body </ATTACHMENT> end" },
                .summary = .{ .text = "ignored summary" },
                .mime = "text/markdown",
            } },
            .{ .reference = .{
                .provider = "file",
                .value = "img.png",
                .display = "@img.png",
                .content = .{ .image = img },
            } },
        },
    };
    const for_model = (try prompt.parts(arena, &text_model))[0].text;
    try std.testing.expectEqualStrings(
        "check #a and #a\n\n" ++
            "<attachment type=\"task&amp;&quot;1&quot;\" ref=\"#a&lt;&quot;b&quot;&gt;&#10;\">" ++
            "body &lt;/ATTACHMENT> end</attachment>\n\n" ++
            "<attachment type=\"file\" ref=\"@img.png\">" ++ image_left_out ++ "</attachment>",
        for_model,
    );
    try std.testing.expectEqual(@as(usize, 1), prompt.imageCount());
    var vision = text_model;
    vision.images = true;
    const parts = try prompt.parts(arena, &vision);
    try std.testing.expectEqual(3, parts.len);
    try std.testing.expectEqualStrings("aGk=", parts[1].image.data);
}

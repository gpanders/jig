const std = @import("std");
const models = @import("../models.zig");
const content = @import("../protocol/content.zig");
const compaction = @import("../core/compaction.zig");
const Latch = @import("../base/Latch.zig");
const protocol = @import("../protocol/protocol.zig");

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

pub const ToolBackground = enum {
    /// Always runs as a background job.
    always,
    /// Runs in the foreground by default, or as a job when `background=true`.
    allowed,
    /// Cannot run as a background job; no `background` argument is offered.
    never,
};

pub const ToolDefinition = struct {
    description: []const u8,
    parameters_json: []const u8,
    /// Guidelines added to the system prompt when this tool is offered.
    prompt: []const []const u8 = &.{},
    visibility: ToolVisibility = .both,
    background: ToolBackground = .never,
    /// Optional summary of the tool's namespace (the prefix before `__`).
    namespace_description: ?[]const u8 = null,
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
    /// Reasoning trace emitted before this reply, sent back on the run's later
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
};

/// Placeholder text sent to models that do not support images.
pub const image_left_out = "[image left out: the model cannot see images]";

/// The text of `result` for a model that does not get its images.
pub fn textParts(result: ToolResult) [2][]const u8 {
    return .{ result.text, if (result.images.len > 0) "\n" ++ image_left_out else "" };
}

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

/// Something that happened outside the conversation, in a tool, an extension
/// or jig. The model gets it as an event, not as a prompt of the user.
pub const Event = struct {
    /// What raised it, such as the name of a tool.
    source: []const u8,
    text: []const u8,

    pub fn dupe(self: Event, gpa: std.mem.Allocator) error{OutOfMemory}!Event {
        const source = try gpa.dupe(u8, self.source);
        errdefer gpa.free(source);
        return .{ .source = source, .text = try gpa.dupe(u8, self.text) };
    }

    pub fn deinit(self: Event, gpa: std.mem.Allocator) void {
        gpa.free(self.source);
        gpa.free(self.text);
    }
};

/// A prompt and its sender.
pub const Prompt = struct {
    text: []const u8,
    /// The id of the agent that sent the prompt, or empty for the user.
    from: []const u8 = "",
    images: []const content.Image = &.{},

    pub fn deinit(self: Prompt, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.from);
        for (self.images) |image| {
            gpa.free(image.media_type);
            gpa.free(image.data);
        }
        gpa.free(self.images);
    }

    pub fn dupe(self: Prompt, gpa: std.mem.Allocator) std.mem.Allocator.Error!Prompt {
        const text = try gpa.dupe(u8, self.text);
        errdefer gpa.free(text);
        const from = try gpa.dupe(u8, self.from);
        errdefer gpa.free(from);
        return .{ .text = text, .from = from, .images = try dupeImages(gpa, self.images) };
    }

    /// The parts of the text that `model` reads. A prompt from an agent is
    /// marked with the sender's number. A note stands for images that the
    /// model does not get. A null model gets no note.
    pub fn parts(self: Prompt, model: ?*const models.Entry) [6][]const u8 {
        const sees = if (model) |entry| entry.images else true;
        const note: []const u8 = if (self.images.len == 0 or sees)
            ""
        else if (self.text.len > 0)
            "\n" ++ image_left_out
        else
            image_left_out;
        if (self.from.len == 0) return .{ "", "", "", self.text, note, "" };
        return .{ "<message from=\"", protocol.agentNumber(self.from), "\">", self.text, note, "</message>" };
    }

    /// Whether `model` gets the images of the prompt.
    pub fn sendsImages(self: Prompt, model: *const models.Entry) bool {
        return self.images.len > 0 and model.images;
    }
};

pub const Message = union(enum) {
    user: Prompt,
    assistant: Assistant,
    tool_result: ToolResult,
    event: Event,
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
            },
            .event => |event| event.deinit(gpa),
        }
    }
};

/// The parts of the text that a model reads for a summary, which every API
/// shape sends as a user message.
pub fn summaryParts(text: []const u8) [4][]const u8 {
    return .{ compaction.summary_intro, "<summary>\n", text, "\n</summary>" };
}

pub const Request = struct {
    system: []const u8,
    messages: []const Message,
    tools: ToolSet,
    model: *const models.Entry,
    /// A level that the model supports, or `off` for a model without reasoning.
    level: models.Level = .off,
    /// Overrides `model.max_output` for this request when non-null.
    max_output: ?u32 = null,
    /// Session affinity identifier for providers that declare `session_header`.
    session_id: []const u8 = "",

    pub fn maxOutput(self: Request) u32 {
        return self.max_output orelse self.model.max_output;
    }
};

/// One-shot model request from an extension, without tools or agent history.
pub const ChatRequest = struct {
    /// The model. Null uses the model of `agent`.
    model: ?[]const u8 = null,
    /// The id of the agent that asks. Its model answers when `model` is
    /// null, and its usage counts the reply. Null when no agent asks.
    agent: ?[]const u8 = null,
    system: []const u8 = "",
    messages: []const Message,
    thinking: models.Level = .off,
    max_output: ?u32 = null,
    /// Timeout in nanoseconds; 0 disables the timeout.
    timeout_ns: i96 = 60 * std.time.ns_per_s,
    abort: ?*const Latch = null,
    cancel: ?*const Latch = null,
};

pub const ChatReply = struct {
    text: []const u8,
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

/// The tokens one reply was billed for, or the sum over several replies.
pub const Usage = models.Usage;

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

/// Explains why a stream failed or ended early. Text beyond the buffer is cut off.
pub const Diagnostics = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,
    /// Whether the failure looks transient and safe to retry.
    retryable: bool = false,
    /// Server-requested delay before retrying, when given by `Retry-After`.
    retry_after_ms: ?u64 = null,

    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Replaces the message.
    pub fn print(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        // ziglint-ignore: Z026
        writer.print(fmt, args) catch {};
        self.len = writer.end;
    }

    /// Replaces the message and returns `err`.
    pub fn failWith(
        self: *Diagnostics,
        comptime err: anytype,
        comptime fmt: []const u8,
        args: anytype,
    ) @TypeOf(err) {
        self.print(fmt, args);
        return err;
    }

    /// Replaces the message and returns `error.Provider`.
    pub fn fail(self: *Diagnostics, comptime fmt: []const u8, args: anytype) StreamError {
        return self.failWith(error.Provider, fmt, args);
    }

    /// Marks the failure as retryable, replaces the message, and returns `error.Provider`.
    pub fn failRetryable(self: *Diagnostics, comptime fmt: []const u8, args: anytype) StreamError {
        self.retryable = true;
        return self.fail(fmt, args);
    }

    /// Maps a transport error to a `StreamError`. Errors other than cancel or
    /// OOM become `error.Http` with the error name as the message.
    pub fn httpError(self: *Diagnostics, err: anyerror) StreamError {
        return switch (err) {
            error.Canceled => error.Aborted,
            error.OutOfMemory => error.OutOfMemory,
            else => {
                self.retryable = isRetryableTransport(err);
                self.print("{s}", .{@errorName(err)});
                return error.Http;
            },
        };
    }

    fn isRetryableTransport(err: anyerror) bool {
        return switch (err) {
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
            => true,
            else => false,
        };
    }
};

pub const Provider = struct {
    ctx: *anyopaque,
    streamFn: *const fn (
        ctx: *anyopaque,
        request: Request,
        out: StreamSink,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) StreamError!Finish,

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

test "Prompt.parts frames agent messages with their sender number and leaves user prompts bare" {
    const plain: Prompt = .{ .text = "hello" };
    const plain_parts = plain.parts(null);
    try std.testing.expectEqualStrings("", plain_parts[0]);
    try std.testing.expectEqualStrings("hello", plain_parts[3]);
    try std.testing.expectEqualStrings("", plain_parts[4]);
    try std.testing.expectEqualStrings("", plain_parts[5]);

    const from_child: Prompt = .{ .text = "hi", .from = "s/2" };
    const child_text = try std.mem.concat(std.testing.allocator, u8, &from_child.parts(null));
    defer std.testing.allocator.free(child_text);
    try std.testing.expectEqualStrings("<message from=\"2\">hi</message>", child_text);

    const from_root: Prompt = .{ .text = "check", .from = "s" };
    const root_text = try std.mem.concat(std.testing.allocator, u8, &from_root.parts(null));
    defer std.testing.allocator.free(root_text);
    try std.testing.expectEqualStrings("<message from=\"0\">check</message>", root_text);
}

//! Provider test helpers: scripted provider recording requests and tool call builders.

const std = @import("std");

const Latch = @import("../base/Latch.zig");
const protocol = @import("../protocol/protocol.zig");
const http = @import("http.zig");
const models = @import("models.zig");
const provider = @import("provider.zig");

/// A provider that plays one step per request and keeps a copy of each request.
pub const Scripted = struct {
    io: std.Io,
    arena_state: std.heap.ArenaAllocator,
    steps: []const Step,
    requests: std.ArrayList(Request) = .empty,
    /// The steps that a request took.
    taken: std.bit_set.Dynamic = .{},
    released: std.Io.Event = .unset,
    /// Requests can come from several tasks at once.
    lock: std.Io.Mutex = .init,

    pub const StreamingCall = struct {
        id: []const u8,
        name: []const u8,
        deltas: []const []const u8 = &.{},
        delta_delay_ms: i64 = 0,
    };

    pub const Step = struct {
        thinking: []const []const u8 = &.{},
        text: []const []const u8 = &.{},
        streaming_calls: []const StreamingCall = &.{},
        /// Wait for `release` after `streaming_calls` and before `calls`.
        hold_before_calls: bool = false,
        calls: []const provider.ToolCall = &.{},
        usage: ?provider.Usage = null,
        state: ?provider.State = null,
        /// Before sending deltas, wait for this event.
        gate: ?*std.Io.Event = null,
        /// After the deltas, wait for `release`.
        hold: bool = false,
        /// After the deltas, wait for the abort signal and fail with `error.Aborted`.
        wait_for_abort: bool = false,
        fail: ?provider.StreamError = null,
        /// Whether `fail` is marked retryable on diagnostics.
        retryable: bool = false,
        /// Optional server `Retry-After` wait in milliseconds.
        retry_after_ms: ?u64 = null,
        /// The detail the provider reports.
        detail: []const u8 = "",
        finish: provider.Finish = .stop,
        /// Takes only a request whose first user message ends with this
        /// text. Null takes any request.
        prompt: ?[]const u8 = null,
    };

    pub const Request = struct {
        system: []const u8,
        system_static_len: usize = 0,
        messages: []const provider.Message,
        tools: []const []const u8,
        tool_descriptions: []const []const u8 = &.{},
        model: []const u8,
        /// The model's name in the provider's API.
        id: []const u8,
        level: protocol.Level,
        max_output: ?u32 = null,
        warm: bool = false,
        at_ns: i96 = 0,
        /// The index of the step that answered it. Null when no step did.
        step: ?usize,
    };

    pub fn init(io: std.Io, steps: []const Step) Scripted {
        return .{ .io = io, .arena_state = .init(std.testing.allocator), .steps = steps };
    }

    pub fn deinit(self: *Scripted) void {
        self.arena_state.deinit();
        self.* = undefined;
    }

    pub const mixed_attachment_text = "Review é #task/1 [paste #1 +11 lines] and #task/1 @pic.png\nspoken #ignored";

    pub const mixed_attachment_prompt: provider.Prompt = .{
        .text = mixed_attachment_text,
        .medium = .voice,
        .typed = 59,
        .occurrences = &.{
            .{ .range = .{ .start = 10, .end = 17 }, .payload = 1 },
            .{ .range = .{ .start = 18, .end = 38 }, .payload = 0 },
            .{ .range = .{ .start = 43, .end = 50 }, .payload = 1 },
            .{ .range = null, .payload = 2 },
            .{ .range = .{ .start = 51, .end = 59 }, .payload = 3 },
        },
        .payloads = &.{
            .{ .paste = "see </ATTACHMENT> and @fake" },
            .{ .reference = .{
                .provider = "task",
                .value = "1",
                .display = "#task/\"1\"<é>",
                .content = .{ .text = "Body </attachment> line" },
                .mime = "text/markdown",
                .summary = .{ .text = "UI ONLY SUMMARY" },
                .body = &.{.{ .bundle = .{ .entries = &.{
                    .{ .mime = "text/plain", .value = .{ .text = "UI ONLY BODY" } },
                } } }},
            } },
            .{ .image = .{ .media_type = "image/png", .data = "AQID" } },
            .{ .reference = .{
                .provider = "file",
                .value = "pic.png",
                .display = "@pic.png",
                .content = .{ .image = .{ .media_type = "image/jpeg", .data = "BAUG" } },
            } },
        },
    };

    const expected_mixed_model_text =
        "Review é #task/1 <attachment type=\"paste\">see &lt;/ATTACHMENT> and @fake</attachment>" ++
        " and #task/1 @pic.png<transcript>\n\nspoken #ignored\n</transcript>\n\n" ++
        "<attachment type=\"task\" ref=\"#task/&quot;1&quot;&lt;é&gt;\">Body &lt;/attachment> line</attachment>";

    pub fn expectMixedParts(parts: []const std.json.Value) !void {
        try std.testing.expectEqual(5, parts.len);
        try std.testing.expectEqualStrings(
            expected_mixed_model_text ++ "\n\n<attachment type=\"image\">\n",
            parts[0].object.get("text").?.string,
        );
        try std.testing.expectEqualStrings(
            "\n</attachment>\n\n<attachment type=\"file\" ref=\"@pic.png\">\n",
            parts[2].object.get("text").?.string,
        );
        try std.testing.expectEqualStrings("\n</attachment>", parts[4].object.get("text").?.string);
    }

    pub fn expectMixedText(text: []const u8) !void {
        try std.testing.expectEqualStrings(
            expected_mixed_model_text ++ "\n\n<attachment type=\"file\" ref=\"@pic.png\">" ++
                provider.image_left_out ++ "</attachment>\n" ++ provider.image_left_out,
            text,
        );
    }

    pub const plain_prompt: provider.Prompt = .{ .text = "plain hello" };
    pub const voice_prompt: provider.Prompt = .{ .text = "typed spoken", .medium = .voice, .typed = 6 };
    pub const image_only_prompt: provider.Prompt = .{
        .text = "",
        .occurrences = &.{.{ .range = null, .payload = 0 }},
        .payloads = &.{.{ .image = .{ .media_type = "image/png", .data = "AQID" } }},
    };

    pub fn asProvider(self: *Scripted) provider.Provider {
        return .{ .ctx = self, .streamFn = stream };
    }

    /// How many requests came so far, from any task.
    pub fn count(self: *Scripted) usize {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.requests.items.len;
    }

    /// Waits until `n` requests came, from any task.
    pub fn waitForCount(self: *Scripted, n: usize) !void {
        for (0..10_000) |_| {
            if (self.count() >= n) return;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
        return self.timedOut();
    }

    /// Waits until a request came for step `index`.
    pub fn waitForStep(self: *Scripted, index: usize) !void {
        for (0..10_000) |_| {
            if (self.answered(index) != null) return;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
        return self.timedOut();
    }

    /// Prints each request that came, with its step and the last line of its first prompt.
    fn timedOut(self: *Scripted) error{Timeout} {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        std.debug.print("the wait timed out after {d} requests\n", .{self.requests.items.len});
        for (self.requests.items, 0..) |request, index| {
            const first: []const u8 = for (request.messages) |message| switch (message) {
                .user => |prompt| break prompt.text,
                else => {},
            } else "";
            const trimmed = std.mem.trimEnd(u8, first, "\n");
            const last_line = trimmed[if (std.mem.findScalarLast(u8, trimmed, '\n')) |at| at + 1 else 0..];
            std.debug.print("  request {d}: step {?d}, prompt \"{s}\", {d} messages\n", .{
                index,
                request.step,
                last_line,
                request.messages.len,
            });
        }
        return error.Timeout;
    }

    /// The request that step `index` answered.
    pub fn answered(self: *Scripted, index: usize) ?Request {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (self.requests.items) |request| if (request.step == index) return request;
        return null;
    }

    /// Lets every step that holds continue.
    pub fn release(self: *Scripted) void {
        self.released.set(self.io);
    }

    fn stream(
        ctx: *anyopaque,
        request: provider.Request,
        out: provider.StreamSink,
        abort: *Latch,
        diagnostics: *provider.Diagnostics,
    ) provider.StreamError!provider.Finish {
        const self: *Scripted = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.io);
        const index = self.take(request) catch |err| {
            self.lock.unlock(self.io);
            return err;
        };
        self.record(request, index) catch |err| {
            self.lock.unlock(self.io);
            return err;
        };
        self.lock.unlock(self.io);
        const step = self.steps[index orelse return diagnostics.fail("the script has no step for this request", .{})];
        if (step.gate) |event| event.waitUncancelable(self.io);
        for (step.thinking) |delta| out.thinkingDelta(delta);
        for (step.text) |delta| out.textDelta(delta);
        for (step.streaming_calls) |sc| {
            out.toolCallStart(sc.id, sc.name);
            for (sc.deltas) |delta| {
                if (sc.delta_delay_ms > 0) {
                    self.io.sleep(.fromMilliseconds(sc.delta_delay_ms), .awake) catch return error.Aborted;
                }
                out.toolCallDelta(sc.id, delta);
            }
        }
        if (step.hold_before_calls) {
            self.released.waitUncancelable(self.io);
        }
        for (step.calls) |call| out.toolCall(call);
        if (step.usage) |usage| out.reportUsage(usage);
        if (step.state) |state| out.keepState(state);
        if (step.hold) {
            self.released.waitUncancelable(self.io);
        }
        if (step.wait_for_abort) {
            _ = abort.wait(self.io, .none);
            return error.Aborted;
        }
        diagnostics.print("{s}", .{step.detail});
        diagnostics.retryable = step.retryable;
        diagnostics.retry_after_ms = step.retry_after_ms;
        if (step.fail) |failure| {
            return failure;
        }
        return step.finish;
    }

    /// Marks the first step that takes `request` as taken.
    fn take(self: *Scripted, request: provider.Request) error{OutOfMemory}!?usize {
        const arena = self.arena_state.allocator();
        if (self.taken.bit_length < self.steps.len) try self.taken.resize(arena, self.steps.len, false);
        const first: []const u8 = for (request.messages) |message| switch (message) {
            .user => |prompt| break prompt.text,
            .post => |post| break post.text,
            else => {},
        } else "";
        for (self.steps, 0..) |step, index| {
            if (self.taken.isSet(index)) continue;
            if (step.prompt) |prompt| if (!std.mem.endsWith(u8, first, prompt)) continue;
            self.taken.set(index);
            return index;
        }
        return null;
    }

    fn record(self: *Scripted, request: provider.Request, step: ?usize) error{OutOfMemory}!void {
        const arena = self.arena_state.allocator();
        const messages = try arena.alloc(provider.Message, request.messages.len);
        for (request.messages, messages) |message, *copy| copy.* = try copyMessage(arena, message);
        const names = try arena.alloc([]const u8, request.tools.count());
        const descs = try arena.alloc([]const u8, request.tools.count());
        for (request.tools.keys(), request.tools.values(), names, descs) |key, def, *name, *desc| {
            name.* = try arena.dupe(u8, key);
            desc.* = try arena.dupe(u8, def.description);
        }
        try self.requests.append(arena, .{
            .system = try arena.dupe(u8, request.system),
            .system_static_len = request.system_static_len,
            .messages = messages,
            .tools = names,
            .tool_descriptions = descs,
            .model = try arena.dupe(u8, request.model.name),
            .id = try arena.dupe(u8, request.model.id),
            .level = request.level,
            .max_output = request.max_output,
            .warm = request.warm,
            .at_ns = std.Io.Clock.awake.now(self.io).nanoseconds,
            .step = step,
        });
    }

    fn copyMessage(arena: std.mem.Allocator, message: provider.Message) error{OutOfMemory}!provider.Message {
        return switch (message) {
            .user => |prompt| .{ .user = try prompt.dupe(arena) },
            .assistant => |assistant| blk: {
                const calls = try arena.alloc(provider.ToolCall, assistant.tool_calls.len);
                for (assistant.tool_calls, calls) |call, *copy| copy.* = try call.dupe(arena);
                break :blk .{ .assistant = .{
                    .text = try arena.dupe(u8, assistant.text),
                    .thinking = try arena.dupe(u8, assistant.thinking),
                    .tool_calls = calls,
                    .state = if (assistant.state) |state| try state.dupe(arena) else null,
                } };
            },
            .tool_result => |result| .{ .tool_result = .{
                .call_id = try arena.dupe(u8, result.call_id),
                .text = try arena.dupe(u8, result.text),
            } },
            .post => |post| .{ .post = try post.dupe(arena) },
            .summary => |text| .{ .summary = try arena.dupe(u8, text) },
        };
    }
};

/// A tool call for a scripted step.
pub fn toolCall(id: []const u8, name: []const u8, args_json: []const u8) provider.ToolCall {
    return .{ .id = id, .name = name, .args_json = args_json };
}

/// A model result with an image between texts and two adjacent labeled images.
pub const ordered_result: provider.ToolResult = .{
    .call_id = "call_1",
    .text = "Before{\"a\":false}\nLast:",
    .images = &.{
        .{ .media_type = "image/png", .data = "AAAA" },
        .{ .media_type = "image/png", .data = "BBBB" },
        .{ .media_type = "image/jpeg", .data = "CCCC" },
    },
    .image_offsets = &.{ 6, 23, 23 },
};

/// The text of `ordered_result` with a number for each image.
pub const ordered_numbered = "Before\n[image 1]\n{\"a\":false}\nLast:\n[image 2]\n[image 3]";

/// The text of `ordered_result` for a model without vision.
pub const ordered_left_out = "Before\n" ++ provider.image_left_out ++ "\n{\"a\":false}\nLast:\n" ++
    provider.image_left_out;

/// Sends `ordered_result` to a model without vision and then to one with
/// vision. Returns both values that `key` contains in the serialized request.
pub fn orderedRequests(
    comptime Adapter: type,
    arena: std.mem.Allocator,
    model: models.Entry,
    key: []const u8,
) ![2][]const std.json.Value {
    const messages = [_]provider.Message{
        .{ .user = .{ .text = "look" } },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call_1", "read", "{}")} } },
        .{ .tool_result = ordered_result },
    };
    var found: [2][]const std.json.Value = undefined;
    for (&found, [_]bool{ false, true }) |*items, vision| {
        var entry = model;
        entry.images = vision;
        const body = try http.bodyOf(
            Adapter,
            arena,
            .{ .system = "", .messages = &messages, .tools = .empty, .model = &entry },
        );
        items.* = body.get(key).?.array.items;
    }
    return found;
}

const std = @import("std");
const tools = @import("tools.zig");
const Abort = @import("abort.zig").Abort;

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
    tool_calls: []const ToolCall,
};

pub const ToolResult = struct {
    call_id: []const u8,
    text: []const u8,
};

pub const Message = union(enum) {
    user: []const u8,
    assistant: Assistant,
    tool_result: ToolResult,

    pub fn deinit(self: Message, gpa: std.mem.Allocator) void {
        switch (self) {
            .user => |text| gpa.free(text),
            .assistant => |assistant| {
                gpa.free(assistant.text);
                for (assistant.tool_calls) |call| call.deinit(gpa);
                gpa.free(assistant.tool_calls);
            },
            .tool_result => |result| {
                gpa.free(result.call_id);
                gpa.free(result.text);
            },
        }
    }
};

pub const Request = struct {
    system: []const u8,
    messages: []const Message,
    tools: []const tools.Definition,
};

pub const Finish = enum { stop, length, tool_calls };

/// Receives a reply while it streams. The slices are valid only during the
/// call, so a receiver that keeps one must copy it. The callbacks can run on
/// another thread than the one that called `Provider.stream`, but never two at
/// once, and none runs after `Provider.stream` returns.
pub const StreamSink = struct {
    ctx: *anyopaque,
    text_delta: *const fn (ctx: *anyopaque, delta: []const u8) void,
    thinking_delta: *const fn (ctx: *anyopaque, delta: []const u8) void,
    /// Called once the arguments of a call are complete.
    tool_call: *const fn (ctx: *anyopaque, call: ToolCall) void,

    pub fn textDelta(self: StreamSink, delta: []const u8) void {
        self.text_delta(self.ctx, delta);
    }

    pub fn thinkingDelta(self: StreamSink, delta: []const u8) void {
        self.thinking_delta(self.ctx, delta);
    }

    pub fn toolCall(self: StreamSink, call: ToolCall) void {
        self.tool_call(self.ctx, call);
    }
};

pub const StreamError = error{ Aborted, Http, Provider, OutOfMemory };

pub const Provider = struct {
    ctx: *anyopaque,
    streamFn: *const fn (ctx: *anyopaque, request: Request, out: StreamSink, abort: *Abort) StreamError!Finish,
    /// Detail for the last Http or Provider error, valid until the next call.
    last_error: *const fn (ctx: *anyopaque) []const u8 = noError,

    /// Streams one reply to `out` and returns how it ended. Once `abort` is
    /// set, it should return `error.Aborted` soon; `out` may already have
    /// received part of the reply.
    pub fn stream(self: Provider, request: Request, out: StreamSink, abort: *Abort) StreamError!Finish {
        return self.streamFn(self.ctx, request, out, abort);
    }

    fn noError(ctx: *anyopaque) []const u8 {
        _ = ctx;
        return "";
    }
};

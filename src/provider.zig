const std = @import("std");
const agent = @import("agent.zig");
const tools = @import("tools.zig");
const Abort = @import("abort.zig").Abort;

pub const Request = struct {
    system: []const u8,
    messages: []const agent.Message,
    tools: []const tools.Definition,
};

pub const Finish = enum { stop, length, tool_calls };

pub const StreamSink = struct {
    ctx: *anyopaque,
    text_delta: *const fn (ctx: *anyopaque, delta: []const u8) void,
    thinking_delta: *const fn (ctx: *anyopaque, delta: []const u8) void,
    /// Called once the arguments of a call are complete.
    tool_call: *const fn (ctx: *anyopaque, call: agent.ToolCall) void,
};

pub const StreamError = error{ Aborted, Http, Provider, OutOfMemory };

pub const Provider = struct {
    ctx: *anyopaque,
    stream: *const fn (
        ctx: *anyopaque,
        request: Request,
        out: *StreamSink,
        abort: *const Abort,
    ) StreamError!Finish,
    /// Detail for the last Http or Provider error, valid until the next call.
    last_error: *const fn (ctx: *anyopaque) []const u8 = noError,

    fn noError(ctx: *anyopaque) []const u8 {
        _ = ctx;
        return "";
    }
};

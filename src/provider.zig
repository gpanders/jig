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

/// Receives a reply while it streams. The slices are valid only during the
/// call, so a receiver that keeps one must copy it. The callbacks can run on
/// another thread than the one that called `Provider.stream`, but never two at
/// once, and none runs after `Provider.stream` returns.
pub const StreamSink = struct {
    ctx: *anyopaque,
    text_delta: *const fn (ctx: *anyopaque, delta: []const u8) void,
    thinking_delta: *const fn (ctx: *anyopaque, delta: []const u8) void,
    /// Called once the arguments of a call are complete.
    tool_call: *const fn (ctx: *anyopaque, call: agent.ToolCall) void,

    pub fn textDelta(self: StreamSink, delta: []const u8) void {
        self.text_delta(self.ctx, delta);
    }

    pub fn thinkingDelta(self: StreamSink, delta: []const u8) void {
        self.thinking_delta(self.ctx, delta);
    }

    pub fn toolCall(self: StreamSink, call: agent.ToolCall) void {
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

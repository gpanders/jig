//! Takes the reply that holds a summary. Nothing of it goes to clients.

const std = @import("std");

const provider = @import("../provider.zig");

const ToolCall = provider.ToolCall;

const Summary = @This();

gpa: std.mem.Allocator,
text: std.ArrayList(u8) = .empty,
calls: usize = 0,
usage: ?provider.Usage = null,
out_of_memory: bool = false,

pub fn deinit(self: *Summary) void {
    self.text.deinit(self.gpa);
    self.* = undefined;
}

pub fn sink(self: *Summary) provider.StreamSink {
    return .{
        .ctx = self,
        .text_delta = textDelta,
        .thinking_delta = ignore,
        .tool_call = takeCall,
        .usage = reportUsage,
        .state = dropState,
    };
}

fn textDelta(ctx: *anyopaque, delta: []const u8) void {
    const self: *Summary = @ptrCast(@alignCast(ctx));
    self.text.appendSlice(self.gpa, delta) catch {
        self.out_of_memory = true;
    };
}

fn ignore(_: *anyopaque, _: []const u8) void {}

fn takeCall(ctx: *anyopaque, _: ToolCall) void {
    const self: *Summary = @ptrCast(@alignCast(ctx));
    self.calls += 1;
}

fn reportUsage(ctx: *anyopaque, used: provider.Usage) void {
    const self: *Summary = @ptrCast(@alignCast(ctx));
    self.usage = used;
}

fn dropState(_: *anyopaque, _: provider.State) void {}

//! The events the core sends to a UI.

const std = @import("std");

pub const NoticeLevel = enum { err, interrupted };

pub const Block = @import("tools/content.zig").Block;

pub const Event = union(enum) {
    text_delta: []const u8,
    thinking_delta: []const u8,
    /// A call the model made, as a UI shows it.
    tool_call: struct { id: []const u8, call: Block },
    /// A finished call, as a UI shows it while collapsed and once expanded.
    tool_result: struct { call_id: []const u8, is_error: bool, collapsed: Block, expanded: Block },
    notice: struct { level: NoticeLevel, text: []const u8 },
    /// A prompt waits to run, after the prompts queued before it.
    prompt_queued: []const u8,
    /// The first queued prompt started running.
    prompt_start,
    /// An interrupt took the first `count` queued prompts off the queue. `text`
    /// joins them in queue order with blank lines.
    prompts_returned: struct { count: usize, text: []const u8 },
    /// The agent picked work up. Sent when a run starts, not when a prompt
    /// was submitted, so queued prompts do not flicker the UI.
    run_start,
    /// Nothing is queued any more.
    run_end,

    pub fn deinit(self: Event, gpa: std.mem.Allocator) void {
        switch (self) {
            .text_delta => |text| gpa.free(text),
            .thinking_delta => |text| gpa.free(text),
            .tool_call => |call| {
                gpa.free(call.id);
                call.call.deinit(gpa);
            },
            .tool_result => |result| {
                gpa.free(result.call_id);
                result.collapsed.deinit(gpa);
                result.expanded.deinit(gpa);
            },
            .notice => |notice| gpa.free(notice.text),
            .prompt_queued => |text| gpa.free(text),
            .prompts_returned => |returned| gpa.free(returned.text),
            .prompt_start, .run_start, .run_end => {},
        }
    }
};

/// Where the core sends its events. `send` may block while the receiver
/// catches up. It takes ownership of the event and returns true, or returns
/// false when the receiver is gone, and then the sender frees the event.
pub const Sink = struct {
    ctx: *anyopaque,
    sendFn: *const fn (ctx: *anyopaque, event: Event) bool,
    tryPushFn: *const fn (ctx: *anyopaque, event: Event) bool,

    pub fn send(self: Sink, event: Event) bool {
        return self.sendFn(self.ctx, event);
    }

    /// Like `send`, but returns false at once when the receiver has no room.
    pub fn tryPush(self: Sink, event: Event) bool {
        return self.tryPushFn(self.ctx, event);
    }
};

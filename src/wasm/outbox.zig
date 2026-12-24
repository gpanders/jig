//! Runs one `Outbox` in WebAssembly on a single thread, so a page can run
//! the real outbox: how it queues, merges and drops messages.
//!
//! `read` stands in for the writer task. It closes the outbox, drains it
//! to the client and opens it again. Like the writer, it then reports
//! `stale` when the client missed messages.
//!
//! Each export writes JSON to the output buffer and returns its length:
//! the queue, the messages that went to the client and the outbox's news.

const std = @import("std");
const gpa = std.heap.wasm_allocator;

const Outbox = @import("../core/Outbox.zig");
const protocol = @import("../protocol/protocol.zig");
const Message = protocol.Message;

/// The messages that `put` can queue.
const Kind = enum { text, thinking, tool_one, tool_two, activity, response, messages_dropped };

const words = [_][]const u8{ "The ", "quick ", "brown ", "fox ", "jumps ", "over ", "the ", "lazy ", "dog. " };

var outbox: ?*Outbox = null;
var output: std.ArrayList(u8) = .empty;
var news: std.ArrayList(Outbox.News) = .empty;
var sent: std.ArrayList(Sent) = .empty;
var count: u32 = 0;

const Sent = struct { tag: []const u8, text: []const u8 };

/// Returns the address of the output buffer.
export fn outputPtr() [*]const u8 {
    return output.items.ptr;
}

/// Replaces the outbox with an empty one that holds `limit` bytes.
export fn reset(limit: u32) usize {
    if (outbox) |old| old.destroy();
    clear();
    count = 0;
    outbox = Outbox.create(gpa, .failing, .{ .ctx = undefined, .sendFn = send }, limit, .{
        .ctx = undefined,
        .run = report,
    }) catch @trap();
    return show();
}

/// Queues `times` messages of kind `index`, counted in the order of `Kind`.
export fn put(index: u32, times: u32) usize {
    const kind: Kind = @fromBackingInt(@intCast(index));
    clear();
    for (0..times) |_| {
        count += 1;
        const budget: Outbox.Budget = if (kind == .response or kind == .messages_dropped) .exempt else .limited;
        outbox.?.put(null, message(kind), budget);
    }
    return show();
}

/// Sends every queued message to the client, as the writer task does.
export fn read() usize {
    clear();
    const self = outbox.?;
    self.close();
    self.write();
    const state = &self.state.inner;
    state.closed = false;
    if (state.sync == .lost and !state.gave_up) {
        state.sync = .asked;
        report(undefined, .stale);
    }
    return show();
}

fn message(kind: Kind) Message {
    const word = words[(count - 1) % words.len];
    return switch (kind) {
        .text => .{ .text_delta = dupe(word) },
        .thinking => .{ .thinking_delta = dupe(word) },
        .tool_one => .{ .tool_output = .{ .call_id = dupe("1"), .text = dupe("line\n") } },
        .tool_two => .{ .tool_output = .{ .call_id = dupe("2"), .text = dupe("line\n") } },
        .activity => .{ .agent_updated = .{
            .agent = .{
                .id = dupe("s"),
                .parent = dupe(""),
                .call_id = dupe(""),
                .name = dupe("default"),
                .title = dupe(""),
                .cwd = dupe(""),
            },
            .state = .{ .started_ms = 0, .activity = .{ .text = dupe(word) } },
        } },
        .response => .{ .response = .{ .id = count, .outcome = .{ .result = .prompt_send } } },
        .messages_dropped => .messages_dropped,
    };
}

fn dupe(text: []const u8) []const u8 {
    return gpa.dupe(u8, text) catch @trap();
}

fn send(_: *anyopaque, delivery: protocol.Delivery) bool {
    defer delivery.message.deinit(gpa);
    const text = if (textOf(delivery.message)) |text| dupe(text) else "";
    sent.append(gpa, .{ .tag = @tagName(delivery.message), .text = text }) catch @trap();
    return true;
}

fn report(_: *anyopaque, item: Outbox.News) void {
    news.append(gpa, item) catch @trap();
}

fn clear() void {
    for (sent.items) |item| gpa.free(item.text);
    sent.clearRetainingCapacity();
    news.clearRetainingCapacity();
}

fn textOf(value: Message) ?[]const u8 {
    return switch (value) {
        .text_delta, .thinking_delta => |text| text,
        .tool_output => |tool| tool.text,
        else => null,
    };
}

const Queued = struct {
    tag: []const u8,
    text: []const u8,
    exempt: bool,
    bytes: u32,
    size: u32,
};

fn show() usize {
    writeShow();
    return output.items.len;
}

fn writeShow() void {
    const self = outbox.?;
    const state = &self.state.inner;
    var out: std.Io.Writer.Allocating = .fromArrayList(gpa, &output);
    defer output = out.toArrayList();
    out.clearRetainingCapacity();
    var queue: std.ArrayList(Queued) = .empty;
    defer queue.deinit(gpa);
    for (state.entries.items) |entry| {
        const text = if (entry.joined.capacity > 0) entry.joined.items else textOf(entry.message) orelse "";
        queue.append(gpa, .{
            .tag = @tagName(entry.message),
            .text = text,
            .exempt = entry.budget == .exempt,
            .bytes = entry.bytes,
            .size = entry.size,
        }) catch @trap();
    }
    std.json.Stringify.value(.{
        .limit = self.limit_bytes,
        .bytes = state.bytes,
        .queued = state.queued,
        .hard = @as(u64, self.limit_bytes) * Outbox.hard_factor,
        .stale = state.sync != .current,
        .gave_up = state.gave_up,
        .queue = queue.items,
        .sent = sent.items,
        .news = news.items,
    }, .{}, &out.writer) catch @trap();
}

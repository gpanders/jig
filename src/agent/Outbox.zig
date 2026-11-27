//! Per-UI non-blocking message outbox with delta coalescing and overflow resync.
//!
//! The scheduler queues messages without waiting while a dedicated writer task drains
//! them to the UI sink. Adjacent text, thinking, and same-call tool output deltas
//! coalesce in place. When queued bytes exceed `limit_bytes`, droppable messages
//! are discarded (preserving responses, returned prompts, dialog messages and
//! exempt state) until the writer catches up and requests a full state resync.
//! When everything queued exceeds `hard_factor` times `limit_bytes`, the outbox
//! frees it all and sets `gave_up`, so a UI that never reads stays bounded.

const std = @import("std");

const protocol = @import("../protocol.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Message = protocol.Message;
pub const UiSink = protocol.Sink(Message, .blocking);
const assert = std.debug.assert;

const Outbox = @This();

const hard_factor = 256;

gpa: Allocator,
io: Io,
sink: UiSink,
seq: u32,
limit_bytes: u32,
report: Report,
/// Guards the fields below.
lock: Io.Mutex = .init,
changed: Io.Condition = .init,
entries: std.ArrayList(Entry) = .empty,
bytes: u32 = 0,
queued: u64 = 0,
phase: Phase = .held,
sync: Sync = .current,
/// Set by `put` once the queue passed the hard limit. Later messages are freed.
gave_up: bool = false,

/// Whether a message counts toward `limit_bytes`.
pub const Budget = enum {
    limited,
    /// Attach/resync state snapshots, already bounded by the session.
    exempt,
};

/// Lifecycle notifications sent from the writer task to the scheduler.
pub const News = enum {
    /// Messages were dropped and the UI has drained again; scheduler must resync.
    stale,
    /// UI sink rejected a message; subsequent messages are dropped.
    gone,
    /// Final report emitted after the writer exits and frees the outbox.
    ended,
};

pub const Report = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, seq: u32, news: News) void,

    fn deliver(self: Report, seq: u32, news: News) void {
        self.run(self.ctx, seq, news);
    }
};

const Entry = struct {
    message: Message,
    budget: Budget,
    bytes: u32,
    size: u32,
    /// Coalesced delta text replacing `message`'s text slice when non-empty.
    joined: std.ArrayList(u8) = .empty,

    fn settle(self: *Entry, gpa: Allocator) Message {
        if (self.joined.capacity == 0) return self.message;
        const text = textOf(&self.message).?;
        text.* = self.joined.toOwnedSlice(gpa) catch shrunk: {
            self.joined.deinit(gpa);
            break :shrunk "";
        };
        return self.message;
    }
};

const Phase = enum {
    /// Writer waits for `release` so the attach response can be prepended first.
    held,
    open,
    closed,
};

const Sync = enum {
    current,
    lost,
    asked,
};

/// Creates a held outbox for `sink`. Caller must start `write` on a separate task.
pub fn create(
    gpa: Allocator,
    io: Io,
    sink: UiSink,
    seq: u32,
    limit_bytes: u32,
    report: Report,
) Allocator.Error!*Outbox {
    const self = try gpa.create(Outbox);
    self.* = .{ .gpa = gpa, .io = io, .sink = sink, .seq = seq, .limit_bytes = limit_bytes, .report = report };
    return self;
}

/// Frees an outbox whose writer task was never started.
pub fn destroy(self: *Outbox) void {
    for (self.entries.items) |*entry| entry.settle(self.gpa).deinit(self.gpa);
    self.entries.deinit(self.gpa);
    self.gpa.destroy(self);
}

/// Takes ownership of `message` and queues it for the UI without waiting on the writer.
pub fn put(self: *Outbox, message: Message, budget: Budget) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase != .closed);
    if (self.gave_up) return message.deinit(self.gpa);
    const full = sizeOf(message);
    if (self.queued + full > @as(u64, self.limit_bytes) * hard_factor) {
        for (self.entries.items) |*entry| entry.settle(self.gpa).deinit(self.gpa);
        self.entries.clearRetainingCapacity();
        self.bytes = 0;
        self.queued = 0;
        self.gave_up = true;
        return message.deinit(self.gpa);
    }
    const droppable = budget == .limited and canDrop(message);
    if (droppable and self.sync != .current) return message.deinit(self.gpa);
    const size: u32 = if (budget == .limited) full else 0;
    if (self.limit_bytes -| self.bytes < size) {
        const dropped = self.dropAll();
        if (dropped > 0 or droppable) self.markMissed();
        if (droppable) return message.deinit(self.gpa);
    }
    defer self.changed.signal(self.io);
    if (self.join(message, budget, size, full)) return;
    self.entries.append(self.gpa, .{
        .message = message,
        .budget = budget,
        .bytes = size,
        .size = full,
    }) catch {
        if (droppable) self.markMissed();
        return message.deinit(self.gpa);
    };
    self.bytes +|= size;
    self.queued += full;
}

/// Prepends `message` outside `limit_bytes`. Valid only while held.
pub fn putFirst(self: *Outbox, message: Message) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase == .held);
    const entry: Entry = .{ .message = message, .budget = .exempt, .bytes = 0, .size = 0 };
    self.entries.insert(self.gpa, 0, entry) catch message.deinit(self.gpa);
}

/// Drains and returns all queued messages from a held outbox. Caller owns the slice and messages.
pub fn takeHeld(self: *Outbox, gpa: Allocator) Allocator.Error![]Message {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase == .held);
    const messages = try gpa.alloc(Message, self.entries.items.len);
    for (self.entries.items, messages) |*entry, *message| message.* = entry.settle(self.gpa);
    self.entries.clearRetainingCapacity();
    self.bytes = 0;
    self.queued = 0;
    return messages;
}

/// Unblocks the writer task to start draining queued messages.
pub fn release(self: *Outbox) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase == .held);
    self.phase = .open;
    self.changed.signal(self.io);
}

/// Closes the outbox so the writer drains remaining messages and exits.
pub fn close(self: *Outbox) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase != .closed);
    self.phase = .closed;
    self.changed.signal(self.io);
}

/// Marks the outbox synchronized before queueing a full state resync.
pub fn synced(self: *Outbox) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    self.sync = .current;
}

/// Drains queued messages to `sink` until closed and empty, then frees the outbox
/// and reports `.ended`.
pub fn write(self: *Outbox) void {
    const gpa = self.gpa;
    var batch: std.ArrayList(Entry) = .empty;
    var refused = false;
    while (true) switch (self.next(&batch)) {
        .batch => {
            for (batch.items) |*entry| {
                const message = entry.settle(gpa);
                if (refused) {
                    message.deinit(gpa);
                } else if (!self.sink.send(message)) {
                    message.deinit(gpa);
                    refused = true;
                    self.report.deliver(self.seq, .gone);
                }
            }
            batch.clearRetainingCapacity();
        },
        .stale => self.report.deliver(self.seq, .stale),
        .end => break,
    };
    batch.deinit(gpa);
    const report = self.report;
    const seq = self.seq;
    self.entries.deinit(gpa);
    gpa.destroy(self);
    report.deliver(seq, .ended);
}

const Next = enum { batch, stale, end };

fn next(self: *Outbox, batch: *std.ArrayList(Entry)) Next {
    assert(batch.items.len == 0);
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    while (true) {
        if (self.phase != .held and self.entries.items.len > 0) {
            std.mem.swap(std.ArrayList(Entry), batch, &self.entries);
            self.bytes = 0;
            self.queued = 0;
            return .batch;
        }
        if (self.phase == .closed) return .end;
        if (self.phase == .open and self.sync == .lost) {
            self.sync = .asked;
            return .stale;
        }
        self.changed.waitUncancelable(self.io, &self.lock);
    }
}

/// Returns how many limited messages it dropped.
fn dropAll(self: *Outbox) u32 {
    var kept: u32 = 0;
    var dropped: u32 = 0;
    self.bytes = 0;
    self.queued = 0;
    for (self.entries.items) |*entry| {
        if (entry.budget == .limited and canDrop(entry.message)) {
            entry.settle(self.gpa).deinit(self.gpa);
            dropped += 1;
            continue;
        }
        self.entries.items[kept] = entry.*;
        self.bytes += entry.bytes;
        self.queued += entry.size;
        kept += 1;
    }
    self.entries.shrinkRetainingCapacity(kept);
    return dropped;
}

/// Notes that the UI misses messages. Once the writer reported `stale`,
/// the state that the scheduler sends covers them.
fn markMissed(self: *Outbox) void {
    if (self.sync == .current) self.sync = .lost;
}

fn join(self: *Outbox, message: Message, budget: Budget, size: u32, full: u32) bool {
    if (self.entries.items.len == 0) return false;
    const last = &self.entries.items[self.entries.items.len - 1];
    if (last.budget != budget) return false;
    if (!joins(last.message, message)) return false;
    var copy = message;
    const text = textOf(&copy).?.*;
    if (last.joined.capacity == 0) {
        const before = textOf(&last.message).?;
        var list: std.ArrayList(u8) = .empty;
        list.ensureTotalCapacity(self.gpa, before.len + text.len) catch return false;
        list.appendSliceAssumeCapacity(before.*);
        self.gpa.free(before.*);
        before.* = "";
        last.joined = list;
    }
    last.joined.appendSlice(self.gpa, text) catch return false;
    message.deinit(self.gpa);
    last.bytes += size;
    last.size +|= full;
    self.bytes +|= size;
    self.queued += full;
    return true;
}

fn joins(before: Message, after: Message) bool {
    return switch (after) {
        .text_delta => before == .text_delta,
        .thinking_delta => before == .thinking_delta,
        .tool_output => |output| before == .tool_output and
            std.mem.eql(u8, before.tool_output.call_id, output.call_id),
        else => false,
    };
}

fn textOf(message: *Message) ?*[]const u8 {
    return switch (message.*) {
        .text_delta => |*text| text,
        .thinking_delta => |*text| text,
        .tool_output => |*output| &output.text,
        else => null,
    };
}

/// Responses, returned prompts and dialog messages cannot be reconstructed
/// during resync.
fn canDrop(message: Message) bool {
    return switch (message) {
        .response, .prompts_returned, .dialog_open, .dialog_close => false,
        else => true,
    };
}

/// Estimates the wire size of `value` from its text length, plus a few bytes
/// for each other field. This is much cheaper than encoding it.
fn sizeOf(value: anytype) u32 {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .pointer => |pointer| if (pointer.size != .slice)
            8
        else if (pointer.child == u8)
            std.math.lossyCast(u32, value.len) +| 2
        else items: {
            var size: u32 = 2;
            for (value) |item| size +|= sizeOf(item);
            break :items size;
        },
        .@"struct" => |info| fields: {
            var size: u32 = 2;
            inline for (info.field_names) |name| size +|= sizeOf(@field(value, name));
            break :fields size;
        },
        .optional => if (value) |inner| sizeOf(inner) else 4,
        .@"union" => switch (value) {
            inline else => |payload| sizeOf(payload),
        },
        .void => 0,
        else => 8,
    };
}

const testing = std.testing;
const helpers = @import("../testing.zig");
const EventLog = helpers.EventLog(Message);

const Reports = struct {
    lock: Io.Mutex = .init,
    news: std.ArrayList(News) = .empty,
    arrived: Io.Event = .unset,

    fn deinit(self: *Reports) void {
        self.news.deinit(testing.allocator);
        self.* = undefined;
    }

    fn report(self: *Reports) Report {
        return .{ .ctx = self, .run = deliver };
    }

    fn deliver(ctx: *anyopaque, seq: u32, news: News) void {
        const self: *Reports = @ptrCast(@alignCast(ctx));
        assert(seq == 7);
        self.lock.lockUncancelable(testing.io);
        defer self.lock.unlock(testing.io);
        self.news.append(testing.allocator, news) catch unreachable;
        self.arrived.set(testing.io);
    }
};

fn dupe(text: []const u8) []const u8 {
    return testing.allocator.dupe(u8, text) catch unreachable;
}

fn toolOutput(id: []const u8, text: []const u8) Message {
    return .{ .tool_output = .{ .call_id = dupe(id), .text = dupe(text) } };
}

test "deltas that wait join the delta of their kind before them" {
    var log: EventLog = .{};
    defer log.deinit();
    var reports: Reports = .{};
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.sink(), 7, 1 << 16, reports.report());
    outbox.put(.{ .text_delta = dupe("a") }, .limited);
    outbox.put(.{ .text_delta = dupe("b") }, .limited);
    outbox.put(.{ .thinking_delta = dupe("c") }, .limited);
    outbox.put(.{ .text_delta = dupe("d") }, .limited);
    outbox.put(toolOutput("1", "x"), .limited);
    outbox.put(toolOutput("1", "y"), .limited);
    outbox.put(toolOutput("2", "z"), .limited);
    outbox.release();
    outbox.close();
    outbox.write();

    log.collect();
    const events = log.events.items;
    try testing.expectEqual(5, events.len);
    try testing.expectEqualStrings("ab", events[0].text_delta);
    try testing.expectEqualStrings("c", events[1].thinking_delta);
    try testing.expectEqualStrings("d", events[2].text_delta);
    try testing.expectEqualStrings("xy", events[3].tool_output.text);
    try testing.expectEqualStrings("z", events[4].tool_output.text);
    try testing.expectEqualSlices(News, &.{.ended}, reports.news.items);
}

test "an outbox over its limit keeps undroppable messages and reports stale once the UI reads" {
    var log: EventLog = .{};
    defer log.deinit();
    var reports: Reports = .{};
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.sink(), 7, 64, reports.report());
    outbox.put(.{ .response = .{ .id = 1, .outcome = .{ .result = .submit } } }, .limited);
    outbox.put(.{ .notice = .{ .kind = .info, .text = dupe("dropped") } }, .limited);
    outbox.put(.{ .prompts_returned = .{ .count = 1, .text = dupe("hi") } }, .limited);
    outbox.put(.{ .text_delta = dupe("a") }, .limited);
    outbox.put(.{ .text_delta = dupe(&@as([64]u8, @splat('b'))) }, .limited);
    outbox.put(.{ .dialog_close = 3 }, .limited);
    outbox.put(.{ .text_delta = dupe("after") }, .limited);
    outbox.release();
    var writer = try testing.io.concurrent(write, .{outbox});
    try reports.arrived.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });

    outbox.synced();
    outbox.put(.resync, .exempt);
    outbox.put(.{ .text_delta = dupe(&@as([128]u8, @splat('c'))) }, .exempt);
    outbox.close();
    writer.await(testing.io);

    log.collect();
    const events = log.events.items;
    try testing.expectEqual(5, events.len);
    try testing.expect(events[0] == .response);
    try testing.expectEqualStrings("hi", events[1].prompts_returned.text);
    try testing.expectEqual(3, events[2].dialog_close);
    try testing.expect(events[3] == .resync);
    try testing.expectEqual(128, events[4].text_delta.len);
    try testing.expectEqualSlices(News, &.{ .stale, .ended }, reports.news.items);
}

test "an outbox over its limit keeps the UI's state and reports stale only when it drops messages" {
    var log: EventLog = .{};
    defer log.deinit();
    var reports: Reports = .{};
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.sink(), 7, 16, reports.report());
    outbox.put(.resync, .exempt);
    outbox.put(.{ .user_message = dupe("state") }, .exempt);
    const failure: protocol.Response.Error = .{ .code = .detached, .message = dupe(&@as([32]u8, @splat('e'))) };
    outbox.put(.{ .response = .{ .id = 1, .outcome = .{ .err = failure } } }, .limited);
    outbox.release();
    outbox.close();
    outbox.write();

    log.collect();
    const events = log.events.items;
    try testing.expectEqual(3, events.len);
    try testing.expect(events[0] == .resync);
    try testing.expectEqualStrings("state", events[1].user_message);
    try testing.expect(events[2] == .response);
    try testing.expectEqualSlices(News, &.{.ended}, reports.news.items);
}

fn refuse(_: *anyopaque, _: Message) bool {
    return false;
}

test "a UI that refuses a message is reported gone once" {
    var reports: Reports = .{};
    defer reports.deinit();
    const nowhere: UiSink = .{ .ctx = undefined, .sendFn = refuse };
    const outbox: *Outbox = try .create(testing.allocator, testing.io, nowhere, 7, 1 << 16, reports.report());
    outbox.putFirst(.{ .response = .{ .id = 1, .outcome = .{ .result = .submit } } });
    outbox.put(.replay_end, .limited);
    outbox.put(.{ .notice = .{ .kind = .info, .text = dupe("lost") } }, .limited);
    outbox.release();
    outbox.close();
    outbox.write();
    try testing.expectEqualSlices(News, &.{ .gone, .ended }, reports.news.items);
}

test "a held outbox gives its messages back in order" {
    var reports: Reports = .{};
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, undefined, 7, 1 << 16, reports.report());
    defer outbox.destroy();
    outbox.put(.{ .text_delta = dupe("a") }, .limited);
    outbox.put(.{ .text_delta = dupe("b") }, .limited);
    outbox.putFirst(.{ .response = .{ .id = 1, .outcome = .{ .result = .submit } } });
    const messages = try outbox.takeHeld(testing.allocator);
    defer {
        for (messages) |message| message.deinit(testing.allocator);
        testing.allocator.free(messages);
    }
    try testing.expectEqual(2, messages.len);
    try testing.expect(messages[0] == .response);
    try testing.expectEqualStrings("ab", messages[1].text_delta);
}

test "an outbox gives up on a UI once what it cannot drop passes a hard limit" {
    var log: EventLog = .{};
    defer log.deinit();
    var reports: Reports = .{};
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.sink(), 7, 64, reports.report());
    defer outbox.destroy();
    var sent: u32 = 0;
    while (!outbox.gave_up and sent < 2_000) : (sent += 1) {
        outbox.put(.{ .response = .{ .id = sent, .outcome = .{ .result = .submit } } }, .limited);
        outbox.put(.{ .user_message = dupe("a prompt from the replay") }, .exempt);
    }
    try testing.expect(outbox.gave_up);
    try testing.expectEqual(0, outbox.entries.items.len);
    outbox.put(.{ .user_message = dupe("after") }, .exempt);
    try testing.expectEqual(0, outbox.entries.items.len);
}

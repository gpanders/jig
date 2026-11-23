//! The messages for one UI that its writer has not sent yet. The owner puts
//! messages without waiting, and the writer task sends them to the UI.
//!
//! Text deltas that wait join the delta before them, so a UI that reads
//! slowly gets fewer and larger deltas. When the messages that wait pass the
//! limit, the outbox drops every message except responses and overlay
//! messages, and drops the later ones of those kinds too. Once the UI reads
//! again, the writer reports that the UI needs the whole state.

const std = @import("std");

const protocol = @import("../protocol.zig");
const wire = @import("../wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Message = protocol.core.Message;
const UiSink = protocol.Sink(Message, .blocking);
const assert = std.debug.assert;

const Outbox = @This();

gpa: Allocator,
io: Io,
sink: UiSink,
/// Tells this outbox from the outboxes before it.
seq: u32,
limit_bytes: u32,
report: Report,
/// Guards the fields below.
lock: Io.Mutex = .init,
changed: Io.Condition = .init,
entries: std.ArrayList(Entry) = .empty,
/// The size of the entries that count toward the limit.
bytes: u32 = 0,
phase: Phase = .held,
sync: Sync = .current,

/// Whether a message counts toward the limit.
pub const Budget = enum {
    limited,
    /// The state that a UI gets when it attaches or resyncs. The session
    /// bounds its size.
    exempt,
};

/// What the writer reports to the owner.
pub const News = enum {
    /// The outbox dropped messages and the UI reads again, so it needs
    /// the whole state.
    stale,
    /// The UI refused a message. The writer drops the messages after it.
    gone,
    /// The writer ended and freed the outbox. It is the last report.
    ended,
};

/// Gets the reports of the writer, on the writer's task.
pub const Report = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, seq: u32, news: News) void,

    fn tell(self: Report, seq: u32, news: News) void {
        self.run(self.ctx, seq, news);
    }
};

const Entry = struct {
    message: Message,
    /// The size that counts toward the limit.
    bytes: u32,
    /// The text of a delta that later deltas joined, which takes the place
    /// of the text of `message`.
    joined: std.ArrayList(u8) = .empty,

    /// The message with the joined text, which the caller owns.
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
    /// The writer waits for `release`, so that a message can go first.
    held,
    open,
    /// The writer sends what is left and ends.
    closed,
};

const Sync = enum {
    current,
    /// Messages were dropped.
    lost,
    /// The writer reported `stale`.
    asked,
};

/// A held outbox for `sink`. Start `write` on a task of its own.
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

/// Frees an outbox whose writer never started.
pub fn destroy(self: *Outbox) void {
    for (self.entries.items) |*entry| entry.settle(self.gpa).deinit(self.gpa);
    self.entries.deinit(self.gpa);
    self.gpa.destroy(self);
}

/// Takes ownership of `message` and queues it for the UI. Never waits for
/// the writer.
pub fn put(self: *Outbox, message: Message, budget: Budget) void {
    const size: u32 = if (budget == .limited) sizeOf(message) else 0;
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase != .closed);
    const droppable = canDrop(message);
    if (droppable and self.sync != .current) return message.deinit(self.gpa);
    if (self.limit_bytes -| self.bytes < size) {
        self.dropAll();
        if (droppable) return message.deinit(self.gpa);
    }
    defer self.changed.signal(self.io);
    if (self.join(message, size)) return;
    self.entries.append(self.gpa, .{ .message = message, .bytes = size }) catch {
        if (droppable) self.sync = .lost;
        return message.deinit(self.gpa);
    };
    self.bytes +|= size;
}

/// Queues `message` before the others, outside the limit. Only while the
/// outbox is held.
pub fn putFirst(self: *Outbox, message: Message) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase == .held);
    self.entries.insert(self.gpa, 0, .{ .message = message, .bytes = 0 }) catch message.deinit(self.gpa);
}

/// The messages of a held outbox, in order, which the caller owns. The
/// outbox is empty after it.
pub fn takeHeld(self: *Outbox, gpa: Allocator) Allocator.Error![]Message {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase == .held);
    const messages = try gpa.alloc(Message, self.entries.items.len);
    for (self.entries.items, messages) |*entry, *message| message.* = entry.settle(self.gpa);
    self.entries.clearRetainingCapacity();
    self.bytes = 0;
    return messages;
}

/// Lets the writer send.
pub fn release(self: *Outbox) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase == .held);
    self.phase = .open;
    self.changed.signal(self.io);
}

/// The writer sends what waits and ends. Nothing can be put after it.
pub fn close(self: *Outbox) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    assert(self.phase != .closed);
    self.phase = .closed;
    self.changed.signal(self.io);
}

/// The UI gets the whole state from the messages put after it.
pub fn synced(self: *Outbox) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    self.sync = .current;
}

/// Sends the messages to the UI until the outbox is closed and empty, then
/// frees the outbox and reports `ended`.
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
                    self.report.tell(self.seq, .gone);
                }
            }
            batch.clearRetainingCapacity();
        },
        .stale => self.report.tell(self.seq, .stale),
        .end => break,
    };
    batch.deinit(gpa);
    const report = self.report;
    const seq = self.seq;
    self.entries.deinit(gpa);
    gpa.destroy(self);
    report.tell(seq, .ended);
}

const Next = enum { batch, stale, end };

/// Waits for messages to send, which it moves to `batch`.
fn next(self: *Outbox, batch: *std.ArrayList(Entry)) Next {
    assert(batch.items.len == 0);
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    while (true) {
        if (self.phase != .held and self.entries.items.len > 0) {
            std.mem.swap(std.ArrayList(Entry), batch, &self.entries);
            self.bytes = 0;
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

/// Drops the messages that can be dropped.
fn dropAll(self: *Outbox) void {
    var kept: u32 = 0;
    self.bytes = 0;
    for (self.entries.items) |*entry| {
        if (canDrop(entry.message)) {
            entry.settle(self.gpa).deinit(self.gpa);
            continue;
        }
        self.entries.items[kept] = entry.*;
        self.bytes += entry.bytes;
        kept += 1;
    }
    self.entries.shrinkRetainingCapacity(kept);
    self.sync = .lost;
}

/// Joins a delta to the delta before it. False when it does not join.
fn join(self: *Outbox, message: Message, size: u32) bool {
    if (self.entries.items.len == 0) return false;
    const last = &self.entries.items[self.entries.items.len - 1];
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
    self.bytes +|= size;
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

/// The text of a message that can join.
fn textOf(message: *Message) ?*[]const u8 {
    return switch (message.*) {
        .text_delta => |*text| text,
        .thinking_delta => |*text| text,
        .tool_output => |*output| &output.text,
        else => null,
    };
}

/// Whether the UI can do without the message once it gets the state again.
/// A UI waits for each response, and the core cannot show an overlay again.
fn canDrop(message: Message) bool {
    return switch (message) {
        .response, .overlay_open, .overlay_update, .overlay_close => false,
        else => true,
    };
}

/// The size of the message on the wire.
fn sizeOf(message: Message) u32 {
    var buffer: [64]u8 = undefined;
    var counter: Io.Writer.Discarding = .init(&buffer);
    wire.writeMessage(&counter.writer, message) catch |err| switch (err) {
        // It writes nowhere, so it cannot fail.
        error.WriteFailed => unreachable,
    };
    return std.math.lossyCast(u32, counter.fullCount());
}

const testing = std.testing;
const helpers = @import("../testing.zig");
const EventLog = helpers.EventLog(Message);

/// Keeps the reports of a writer.
const Reports = struct {
    lock: Io.Mutex = .init,
    news: std.ArrayList(News) = .empty,
    arrived: Io.Event = .unset,

    fn deinit(self: *Reports) void {
        self.news.deinit(testing.allocator);
        self.* = undefined;
    }

    fn report(self: *Reports) Report {
        return .{ .ctx = self, .run = tell };
    }

    fn tell(ctx: *anyopaque, seq: u32, news: News) void {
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

test "an outbox over its limit keeps responses and overlay messages, and reports stale once the UI reads" {
    var log: EventLog = .{};
    defer log.deinit();
    var reports: Reports = .{};
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.sink(), 7, 64, reports.report());
    outbox.put(.{ .response = .{ .id = 1, .outcome = .{ .result = .submit } } }, .limited);
    outbox.put(.{ .notice = .{ .kind = .info, .text = dupe("dropped") } }, .limited);
    outbox.put(.{ .text_delta = dupe("a") }, .limited);
    outbox.put(.{ .text_delta = dupe(&@as([64]u8, @splat('b'))) }, .limited);
    outbox.put(.{ .overlay_close = 3 }, .limited);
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
    try testing.expectEqual(4, events.len);
    try testing.expect(events[0] == .response);
    try testing.expectEqual(3, events[1].overlay_close);
    try testing.expect(events[2] == .resync);
    try testing.expectEqual(128, events[3].text_delta.len);
    try testing.expectEqualSlices(News, &.{ .stale, .ended }, reports.news.items);
}

/// Refuses every message.
fn refuse(_: *anyopaque, _: Message) bool {
    return false;
}

test "a UI that refuses a message is reported gone once" {
    var reports: Reports = .{};
    defer reports.deinit();
    const nowhere: UiSink = .{ .ctx = undefined, .sendFn = refuse };
    const outbox: *Outbox = try .create(testing.allocator, testing.io, nowhere, 7, 1 << 16, reports.report());
    outbox.putFirst(.{ .response = .{ .id = 1, .outcome = .{ .result = .submit } } });
    outbox.put(.agent_start, .limited);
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

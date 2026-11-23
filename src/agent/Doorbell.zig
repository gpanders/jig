//! Wakes one consumer when any of several queues gets an item or a deadline
//! passes. Each queue rings the same doorbell on a put, so the consumer waits
//! on all of them with one futex wait.
//!
//! Workaround for a gap in std.Io: Zig 0.17 has no wait on multiple `Io.Queue`s
//! and a deadline without spawning a task per arm (`Io.Select` spawns per arm;
//! `Io.Batch` accepts only file and network operations). Supporting queue get
//! or futex wait as an `Io.Operation` in `Io.Batch` would replace this module.
const Doorbell = @This();

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

rung: std.atomic.Value(u32) = .init(0),

/// Returns the first item in `queues`, checked in field order, or `.timeout`
/// once `deadline` passes. `queues` is a struct of pointers to queues that
/// ring this doorbell. Only one task may select on a doorbell.
pub fn select(
    self: *Doorbell,
    io: Io,
    queues: anytype,
    deadline: ?Io.Clock.Timestamp,
) Io.Cancelable!Selected(@TypeOf(queues)) {
    const Result = Selected(@TypeOf(queues));
    const timeout: Io.Timeout = if (deadline) |at| .{ .deadline = at } else .none;
    while (true) {
        // Load before checking, so a put after the check changes the word and ends the wait.
        const seen = self.rung.load(.acquire);
        inline for (@typeInfo(@TypeOf(queues)).@"struct".field_names) |name| {
            if (@field(queues, name).take(io)) |item| return @unionInit(Result, name, item);
        }
        if (deadline) |at| {
            if (at.raw.nanoseconds <= Io.Clock.now(at.clock, io).nanoseconds) return .timeout;
        }
        try io.futexWaitTimeout(u32, &self.rung.raw, seen, timeout);
    }
}

fn ring(self: *Doorbell, io: Io) void {
    _ = self.rung.fetchAdd(1, .release);
    io.futexWake(u32, &self.rung.raw, 1);
}

/// `select`'s result type: one field per queue in `Queues`, plus `timeout`.
pub fn Selected(comptime Queues: type) type {
    const queue_names = @typeInfo(Queues).@"struct".field_names;
    const names = queue_names ++ .{"timeout"};
    var types: [names.len]type = undefined;
    for (@typeInfo(Queues).@"struct".field_types, types[0..queue_names.len]) |Pointer, *Item| {
        Item.* = @typeInfo(Pointer).pointer.child.Item;
    }
    types[queue_names.len] = void;
    const Tag = @Enum(u8, .exhaustive, names, &std.simd.iota(u8, names.len));
    return @Union(.auto, Tag, names, &types, &@splat(.{}));
}

/// Bounded queue; rings its doorbell on each put.
pub fn Queue(comptime T: type) type {
    return struct {
        doorbell: *Doorbell,
        items: Io.Queue(T),

        const Self = @This();
        pub const Item = T;

        pub fn init(doorbell: *Doorbell, buffer: []T) Self {
            std.debug.assert(buffer.len > 0);
            return .{ .doorbell = doorbell, .items = .init(buffer) };
        }

        /// Adds `item`, waiting for space while the queue is full.
        pub fn put(self: *Self, io: Io, item: T) (Io.QueueClosedError || Io.Cancelable)!void {
            try self.items.putOne(io, item);
            self.doorbell.ring(io);
        }

        /// Adds `item`, waiting for space while the queue is full. A cancel
        /// does not end the wait.
        pub fn putUncancelable(self: *Self, io: Io, item: T) Io.QueueClosedError!void {
            try self.items.putOneUncancelable(io, item);
            self.doorbell.ring(io);
        }

        /// Adds `item`, or fails with `error.Full` when the queue is full.
        pub fn tryPut(self: *Self, io: Io, item: T) (Io.QueueClosedError || error{Full})!void {
            if (try self.items.putUncancelable(io, &.{item}, 0) == 0) return error.Full;
            self.doorbell.ring(io);
        }

        /// Removes the oldest item without waiting.
        pub fn take(self: *Self, io: Io) ?T {
            var item: [1]T = undefined;
            const count = self.items.getUncancelable(io, &item, 0) catch |err| switch (err) {
                error.Closed => return null,
            };
            return if (count == 1) item[0] else null;
        }

        /// Refuses later puts. `take` still returns the items already queued.
        pub fn close(self: *Self, io: Io) void {
            self.items.close(io);
        }
    };
}

test "select takes from the queues in field order" {
    const io = testing.io;
    var doorbell: Doorbell = .{};
    var request_buffer: [2]u32 = undefined;
    var event_buffer: [2]u8 = undefined;
    var requests: Queue(u32) = .init(&doorbell, &request_buffer);
    var events: Queue(u8) = .init(&doorbell, &event_buffer);
    const queues = .{ .requests = &requests, .events = &events };

    try events.put(io, 'a');
    try requests.put(io, 1);
    try requests.put(io, 2);
    try testing.expectEqual(Selected(@TypeOf(queues)){ .requests = 1 }, try doorbell.select(io, queues, null));
    try testing.expectEqual(Selected(@TypeOf(queues)){ .requests = 2 }, try doorbell.select(io, queues, null));
    try testing.expectEqual(Selected(@TypeOf(queues)){ .events = 'a' }, try doorbell.select(io, queues, null));
}

test "select returns timeout once the deadline passes" {
    const io = testing.io;
    var doorbell: Doorbell = .{};
    var buffer: [1]u32 = undefined;
    var requests: Queue(u32) = .init(&doorbell, &buffer);
    const queues = .{ .requests = &requests };

    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromMilliseconds(10), .clock = .awake });
    try testing.expectEqual(.timeout, try doorbell.select(io, queues, deadline));
    try testing.expect(deadline.raw.nanoseconds <= Io.Clock.awake.now(io).nanoseconds);

    try requests.put(io, 7);
    const past: Io.Clock.Timestamp = .now(io, .awake);
    try testing.expectEqual(Selected(@TypeOf(queues)){ .requests = 7 }, try doorbell.select(io, queues, past));
}

fn putLater(queue: *Queue(u32), io: Io, items: []const u32) void {
    for (items) |item| queue.put(io, item) catch return;
}

test "a put from another task wakes a waiting select" {
    const io = testing.io;
    var doorbell: Doorbell = .{};
    var buffer: [1]u32 = undefined;
    var requests: Queue(u32) = .init(&doorbell, &buffer);
    const queues = .{ .requests = &requests };

    const items = [_]u32{ 1, 2, 3, 4 };
    var producer = try io.concurrent(putLater, .{ &requests, io, &items });
    defer producer.cancel(io);
    for (items) |item| {
        try testing.expectEqual(Selected(@TypeOf(queues)){ .requests = item }, try doorbell.select(io, queues, null));
    }
}

test "a full queue refuses tryPut and makes put wait for space" {
    const io = testing.io;
    var doorbell: Doorbell = .{};
    var buffer: [1]u32 = undefined;
    var requests: Queue(u32) = .init(&doorbell, &buffer);

    try requests.tryPut(io, 1);
    try testing.expectError(error.Full, requests.tryPut(io, 2));
    var producer = try io.concurrent(putLater, .{ &requests, io, &.{3} });
    defer producer.cancel(io);
    try testing.expectEqual(1, requests.take(io));
    const queues = .{ .requests = &requests };
    try testing.expectEqual(Selected(@TypeOf(queues)){ .requests = 3 }, try doorbell.select(io, queues, null));
}

test "a closed queue refuses puts and keeps its items" {
    const io = testing.io;
    var doorbell: Doorbell = .{};
    var buffer: [2]u32 = undefined;
    var requests: Queue(u32) = .init(&doorbell, &buffer);

    try requests.put(io, 1);
    requests.close(io);
    try testing.expectError(error.Closed, requests.put(io, 2));
    try testing.expectError(error.Closed, requests.tryPut(io, 2));
    try testing.expectEqual(1, requests.take(io));
    try testing.expectEqual(null, requests.take(io));
}

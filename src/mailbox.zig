//! A fixed-size message queue between threads. Producers push; the consumer
//! drains a whole batch under one lock, and is woken by the queue's wake
//! callback instead of blocking on the queue.

const std = @import("std");

pub fn Mailbox(comptime T: type, comptime size: usize) type {
    if (size == 0) @compileError("a mailbox needs room for at least one message");

    return struct {
        const Self = @This();

        pub const Timeout = union(enum) {
            /// Fails at once when the mailbox is full.
            instant,
            /// Waits until there is room or the mailbox closes.
            forever,
            /// Waits this many nanoseconds for room.
            ns: u64,
        };

        /// Tells the consumer that a message arrived. It runs after the message
        /// is queued and the lock is released.
        pub const Wake = struct {
            ctx: *const anyopaque,
            notify: *const fn (ctx: *const anyopaque) void,
        };

        /// A copyable handle for producers. It stays valid while the mailbox does.
        pub const Sender = struct {
            mailbox: *Self,

            pub fn send(self: Sender, message: T, timeout: Timeout) bool {
                return self.mailbox.push(message, timeout);
            }
        };

        io: std.Io,
        wake: ?Wake = null,
        ring: [size]T = undefined,
        read: usize = 0,
        write: usize = 0,
        len: usize = 0,
        mutex: std.Io.Mutex = .init,
        not_full: std.Io.Condition = .init,
        waiters: usize = 0,
        closed: bool = false,

        pub fn init(io: std.Io) Self {
            return .{ .io = io };
        }

        pub fn capacity(_: Self) usize {
            return size;
        }

        pub fn sender(self: *Self) Sender {
            return .{ .mailbox = self };
        }

        /// Queues a message. Returns false when it was not queued: the mailbox is
        /// full and the timeout expired, or it is closed.
        pub fn push(self: *Self, message: T, timeout: Timeout) bool {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.closed) return false;

                if (self.len == size) {
                    switch (timeout) {
                        .instant => return false,
                        .forever => {
                            self.waiters += 1;
                            defer self.waiters -= 1;
                            self.not_full.waitUncancelable(self.io, &self.mutex);
                        },
                        .ns => |ns| {
                            self.waiters += 1;
                            defer self.waiters -= 1;
                            self.not_full.waitTimeout(self.io, &self.mutex, .{
                                .duration = .{ .raw = .fromNanoseconds(ns), .clock = .awake },
                            }) catch {};
                        },
                    }

                    if (self.closed or self.len == size) {
                        return false;
                    }
                }

                self.ring[self.write] = message;
                self.write += 1;
                if (self.write == size) {
                    self.write = 0;
                }

                self.len += 1;
            }

            if (self.wake) |wake| wake.notify(wake.ctx);

            return true;
        }

        /// Removes every queued message under one lock. Call `deinit` on the
        /// returned iterator, and do not push to this mailbox from the same
        /// thread before then.
        pub fn drain(self: *Self) Drain {
            self.mutex.lockUncancelable(self.io);
            return .{ .mailbox = self };
        }

        pub const Drain = struct {
            mailbox: *Self,

            pub fn next(it: *Drain) ?T {
                const mailbox = it.mailbox;
                if (mailbox.len == 0) return null;
                const message = mailbox.ring[mailbox.read];
                mailbox.read += 1;
                if (mailbox.read == size) mailbox.read = 0;
                mailbox.len -= 1;
                return message;
            }

            pub fn deinit(it: *Drain) void {
                const mailbox = it.mailbox;
                defer mailbox.mutex.unlock(mailbox.io);
                if (mailbox.waiters > 0) {
                    mailbox.not_full.signal(mailbox.io);
                }
            }
        };

        /// Stops accepting messages and wakes any producer waiting for room.
        /// Queued messages can still be drained.
        pub fn close(self: *Self) void {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.closed = true;
                self.not_full.broadcast(self.io);
            }
            if (self.wake) |wake| wake.notify(wake.ctx);
        }

        pub fn isClosed(self: *Self) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.closed;
        }

        /// Number of queued messages.
        pub fn count(self: *Self) usize {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.len;
        }
    };
}

const TestMailbox = Mailbox(u32, 4);

/// Counts wakeups so a test can check the wake callback.
const TestWaker = struct {
    mutex: std.Io.Mutex = .init,
    count: usize = 0,

    fn wake(self: *TestWaker) TestMailbox.Wake {
        return .{ .ctx = self, .notify = notify };
    }

    fn notify(ctx: *const anyopaque) void {
        const self: *TestWaker = @ptrCast(@alignCast(@constCast(ctx)));
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        self.count += 1;
    }

    fn seen(self: *TestWaker) usize {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        return self.count;
    }
};

test "messages drain in order and the mailbox empties" {
    var mailbox: TestMailbox = .init(std.testing.io);
    const sender = mailbox.sender();

    try std.testing.expect(sender.send(1, .instant));
    try std.testing.expect(sender.send(2, .instant));
    try std.testing.expectEqual(@as(usize, 2), mailbox.count());

    var it = mailbox.drain();
    defer it.deinit();
    try std.testing.expectEqual(@as(u32, 1), it.next().?);
    try std.testing.expectEqual(@as(u32, 2), it.next().?);
    try std.testing.expectEqual(@as(?u32, null), it.next());
}

test "the ring wraps around and keeps its order" {
    var mailbox: TestMailbox = .init(std.testing.io);
    const sender = mailbox.sender();

    var sent: u32 = 0;
    for (0..3) |_| {
        for (0..mailbox.capacity()) |_| {
            try std.testing.expect(sender.send(sent, .instant));
            sent += 1;
        }
        var it = mailbox.drain();
        defer it.deinit();
        var expected: u32 = sent - @as(u32, @intCast(mailbox.capacity()));
        while (it.next()) |message| : (expected += 1) {
            try std.testing.expectEqual(expected, message);
        }
    }
}

test "an instant send fails when the mailbox is full" {
    var mailbox: TestMailbox = .init(std.testing.io);
    const sender = mailbox.sender();

    for (0..mailbox.capacity()) |index| {
        try std.testing.expect(sender.send(@intCast(index), .instant));
    }
    try std.testing.expect(!sender.send(99, .instant));
    try std.testing.expectEqual(@as(usize, mailbox.capacity()), mailbox.count());
}

test "a waiting send completes once the consumer drains" {
    var mailbox: Mailbox(u32, 1) = .init(std.testing.io);
    const sender = mailbox.sender();
    try std.testing.expect(sender.send(1, .instant));

    const Producer = struct {
        sender: Mailbox(u32, 1).Sender,
        sent: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            if (self.sender.send(2, .forever)) self.sent.store(true, .release);
        }
    };
    var producer: Producer = .{ .sender = sender };
    const thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});

    // Give the producer time to block on the full mailbox.
    std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    try std.testing.expect(!producer.sent.load(.acquire));

    {
        var it = mailbox.drain();
        defer it.deinit();
        try std.testing.expectEqual(@as(u32, 1), it.next().?);
    }

    thread.join();
    try std.testing.expect(producer.sent.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), mailbox.count());
}

test "a timed send gives up when nothing drains" {
    var mailbox: Mailbox(u32, 1) = .init(std.testing.io);
    const sender = mailbox.sender();
    try std.testing.expect(sender.send(1, .instant));

    const started = std.Io.Timestamp.now(std.testing.io, .awake);
    try std.testing.expect(!sender.send(2, .{ .ns = 10 * std.time.ns_per_ms }));
    const waited = started.untilNow(std.testing.io, .awake).nanoseconds;
    try std.testing.expect(waited >= 5 * std.time.ns_per_ms);
}

test "the wake callback runs for a queued message and not for a dropped one" {
    var waker: TestWaker = .{};
    var mailbox: Mailbox(u32, 1) = .{ .io = std.testing.io, .wake = waker.wake() };
    const sender = mailbox.sender();

    try std.testing.expect(sender.send(1, .instant));
    try std.testing.expectEqual(@as(usize, 1), waker.seen());

    try std.testing.expect(!sender.send(2, .instant));
    try std.testing.expectEqual(@as(usize, 1), waker.seen());
}

test "a closed mailbox refuses messages but drains what it holds" {
    var mailbox: TestMailbox = .init(std.testing.io);
    const sender = mailbox.sender();

    try std.testing.expect(sender.send(7, .instant));
    mailbox.close();

    try std.testing.expect(mailbox.isClosed());
    try std.testing.expect(!sender.send(8, .instant));

    var it = mailbox.drain();
    defer it.deinit();
    try std.testing.expectEqual(@as(u32, 7), it.next().?);
    try std.testing.expectEqual(@as(?u32, null), it.next());
}

test "closing releases a producer waiting for room" {
    var mailbox: Mailbox(u32, 1) = .{ .io = std.testing.io };
    const sender = mailbox.sender();
    try std.testing.expect(sender.send(1, .instant));

    const Producer = struct {
        sender: Mailbox(u32, 1).Sender,
        accepted: std.atomic.Value(bool) = .init(true),

        fn run(self: *@This()) void {
            if (!self.sender.send(2, .forever)) self.accepted.store(false, .release);
        }
    };
    var producer: Producer = .{ .sender = sender };
    const thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});

    std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    mailbox.close();

    thread.join();
    try std.testing.expect(!producer.accepted.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), mailbox.count());
}

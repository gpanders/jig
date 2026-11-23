//! A one-shot cancel signal that every waiter can block on.

const std = @import("std");

/// Set by whoever wants the work to stop; every waiter wakes at once.
pub const Abort = struct {
    event: std.Io.Event = .unset,
    lock: std.Io.Mutex = .init,
    listeners: std.DoublyLinkedList = .{},

    /// Sets `event` when the signal is set.
    ///
    /// Workaround for a gap in std.Io: Zig 0.17 cannot wait on two `Io.Event`s
    /// at once without spawning a task per arm in `Io.Select`. Supporting
    /// multi-event or futex wait in `Io.Batch` would remove the need for
    /// listener fan-out.
    pub const Listener = struct {
        event: *std.Io.Event,
        node: std.DoublyLinkedList.Node = .{},
    };

    /// Sets `listener.event` when the signal is set, or immediately if already
    /// set. Call `unlisten` before `listener` goes out of scope.
    pub fn listen(self: *const Abort, io: std.Io, listener: *Listener) void {
        std.debug.assert(listener.node.prev == null);
        std.debug.assert(listener.node.next == null);
        // Listening does not change the abort state, so read-only holders can listen.
        const abort: *Abort = @constCast(self);
        abort.lock.lockUncancelable(io);
        defer abort.lock.unlock(io);
        abort.listeners.append(&listener.node);
        if (abort.event.isSet()) listener.event.set(io);
    }

    pub fn unlisten(self: *const Abort, io: std.Io, listener: *Listener) void {
        const abort: *Abort = @constCast(self);
        abort.lock.lockUncancelable(io);
        defer abort.lock.unlock(io);
        abort.listeners.remove(&listener.node);
        listener.node = .{};
    }

    pub fn set(self: *Abort, io: std.Io) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.event.set(io);
        var next = self.listeners.first;
        while (next) |node| : (next = node.next) {
            const listener: *Listener = @fieldParentPtr("node", node);
            listener.event.set(io);
        }
    }

    pub fn isSet(self: *const Abort) bool {
        return self.event.isSet();
    }

    /// Clears the signal. Call only when nothing waits or listens on it.
    pub fn reset(self: *Abort) void {
        std.debug.assert(self.listeners.first == null);
        self.event.reset();
    }

    /// Returns true when the signal is set, false when the timeout expired or the
    /// wait was canceled first.
    pub fn wait(self: *Abort, io: std.Io, timeout: std.Io.Timeout) bool {
        const deadline = timeout.toDeadline(io);
        while (true) {
            self.event.waitTimeout(io, deadline) catch |err| switch (err) {
                error.Canceled => return self.event.isSet(),
                // A spurious wakeup also reports a timeout.
                error.Timeout => if (expired(io, deadline)) {
                    return self.event.isSet();
                } else {
                    continue;
                },
            };
            return true;
        }
    }
};

/// Whether `deadline` has passed. It must be `.none`, which never expires, or a
/// `.deadline` value from `Timeout.toDeadline`.
pub fn expired(io: std.Io, deadline: std.Io.Timeout) bool {
    std.debug.assert(deadline != .duration);
    const left = deadline.toDurationFromNow(io) orelse return false;
    return left.raw.nanoseconds <= 0;
}

const testing = std.testing;

test "a waiter in another task wakes when the signal is set" {
    var abort: Abort = .{};
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    var waiter = try testing.io.concurrent(Abort.wait, .{ &abort, testing.io, timeout });
    defer _ = waiter.cancel(testing.io);

    abort.set(testing.io);

    try testing.expect(waiter.await(testing.io));
}

test "a listener wakes when the signal is set, or at once when it is set already" {
    const io = testing.io;
    var abort: Abort = .{};
    var woke: std.Io.Event = .unset;
    var listener: Abort.Listener = .{ .event = &woke };
    abort.listen(io, &listener);
    try testing.expect(!woke.isSet());
    abort.set(io);
    try testing.expect(woke.isSet());
    abort.unlisten(io, &listener);

    var late: std.Io.Event = .unset;
    var after: Abort.Listener = .{ .event = &late };
    abort.listen(io, &after);
    abort.unlisten(io, &after);
    try testing.expect(late.isSet());

    var unset: Abort = .{};
    var quiet: std.Io.Event = .unset;
    var gone: Abort.Listener = .{ .event = &quiet };
    unset.listen(io, &gone);
    unset.unlisten(io, &gone);
    unset.set(io);
    try testing.expect(!quiet.isSet());
}

test "abort wait times out while unset and reset clears it" {
    var abort: Abort = .{};
    try testing.expect(!abort.isSet());

    try testing.expect(!abort.wait(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }));

    abort.set(testing.io);
    try testing.expect(abort.isSet());
    try testing.expect(abort.wait(testing.io, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }));

    abort.reset();
    try testing.expect(!abort.isSet());
}

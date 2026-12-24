//! A one-shot signal. Once set, it stays set and wakes every waiter and listener.

const std = @import("std");
const builtin = @import("builtin");

const Locked = @import("locked.zig").Locked;
const workaround = @import("workaround.zig");

const Latch = @This();

event: std.Io.Event = .unset,
state: Locked(State) = .init(.{}),

const State = struct {
    listeners: std.DoublyLinkedList = .{},
    owner_addr: if (builtin.mode == .debug) ?usize else void = if (builtin.mode == .debug) null else {},

    fn checkAddress(self: *State, owner: *const Latch) void {
        if (comptime builtin.mode == .debug) {
            const addr = @intFromPtr(owner);
            if (self.owner_addr) |expected| {
                std.debug.assert(expected == addr);
            } else {
                self.owner_addr = addr;
            }
        }
    }
};

/// Sets `event` when the signal is set.
///
/// Workaround for a gap in std.Io: Zig 0.17 cannot wait on two `Io.Event`s
/// at once without spawning a task per arm in `Io.Select`. Supporting
/// multi-event or futex wait in `Io.Batch` would remove the need for
/// listener fan-out.
pub const Listener = struct {
    comptime {
        workaround.recheckAfter("0.17.1", "std.Io cannot wait on two Io.Event values without a task for each");
    }

    event: ?*std.Io.Event = null,
    latch: ?*Latch = null,
    callback: ?Callback = null,
    node: std.DoublyLinkedList.Node = .{},

    pub const Callback = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, io: std.Io) void,
    };
};

/// Sets `listener`'s target when the signal is set, or immediately if already
/// set. Call `unlisten` before `listener` goes out of scope.
pub fn listen(self: *const Latch, io: std.Io, listener: *Listener) void {
    std.debug.assert(listener.node.prev == null);
    std.debug.assert(listener.node.next == null);
    const latch: *Latch = @constCast(self);
    const guard = latch.state.lock(io);
    defer guard.unlock(io);
    guard.value.checkAddress(latch);
    guard.value.listeners.append(&listener.node);
    if (latch.event.isSet()) {
        if (listener.event) |ev| ev.set(io);
        if (listener.latch) |child| child.set(io);
        if (listener.callback) |cb| cb.call(cb.ctx, io);
    }
}

pub fn unlisten(self: *const Latch, io: std.Io, listener: *Listener) void {
    const latch: *Latch = @constCast(self);
    const guard = latch.state.lock(io);
    defer guard.unlock(io);
    guard.value.checkAddress(latch);
    guard.value.listeners.remove(&listener.node);
    listener.* = undefined;
}

pub fn set(self: *Latch, io: std.Io) void {
    const guard = self.state.lock(io);
    defer guard.unlock(io);
    guard.value.checkAddress(self);
    self.event.set(io);
    if (builtin.is_test) std.Thread.yield() catch {}; // ziglint-ignore: Z026
    var next = guard.value.listeners.first;
    while (next) |node| : (next = node.next) {
        const listener: *Listener = @fieldParentPtr("node", node);
        if (listener.event) |ev| ev.set(io);
        if (listener.latch) |child| child.set(io);
        if (listener.callback) |cb| cb.call(cb.ctx, io);
    }
}

pub fn isSet(self: *const Latch) bool {
    return self.event.isSet();
}

/// Clears the signal. Call only when nothing waits or listens on it.
pub fn reset(self: *Latch) void {
    self.state.inner.checkAddress(self);
    std.debug.assert(self.state.inner.listeners.first == null);
    self.event.reset();
}

/// Clears the signal under lock while listeners may still be registered.
pub fn clear(self: *Latch, io: std.Io) void {
    const guard = self.state.lock(io);
    defer guard.unlock(io);
    guard.value.checkAddress(self);
    self.event.reset();
}

/// Returns true when the signal is set, false when the timeout expired or the
/// wait was canceled first.
pub fn wait(self: *Latch, io: std.Io, timeout: std.Io.Timeout) bool {
    const deadline = timeout.toDeadline(io);
    const set_now = while (true) {
        self.event.waitTimeout(io, deadline) catch |err| switch (err) {
            error.Canceled => break self.event.isSet(),
            // A spurious wakeup also reports a timeout.
            error.Timeout => if (expired(io, deadline)) {
                break self.event.isSet();
            } else {
                continue;
            },
        };
        break true;
    };
    if (set_now) {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        guard.value.checkAddress(self);
    }
    return set_now;
}

/// Whether `deadline` has passed. It must be `.none`, which never expires, or a
/// `.deadline` value from `Timeout.toDeadline`.
fn expired(io: std.Io, deadline: std.Io.Timeout) bool {
    std.debug.assert(deadline != .duration);
    const left = deadline.toDurationFromNow(io) orelse return false;
    return left.raw.nanoseconds <= 0;
}

const testing = std.testing;

test "a waiter in another task wakes when the signal is set" {
    var latch: Latch = .{};
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    var waiter = try testing.io.concurrent(Latch.wait, .{ &latch, testing.io, timeout });
    defer _ = waiter.cancel(testing.io);

    latch.set(testing.io);

    try testing.expect(waiter.await(testing.io));
}

test "a listener wakes when the signal is set, or at once when it is set already" {
    const io = testing.io;
    var latch: Latch = .{};
    var woke: std.Io.Event = .unset;
    var listener: Latch.Listener = .{ .event = &woke };
    latch.listen(io, &listener);
    try testing.expect(!woke.isSet());
    latch.set(io);
    try testing.expect(woke.isSet());
    latch.unlisten(io, &listener);

    var late: std.Io.Event = .unset;
    var after: Latch.Listener = .{ .event = &late };
    latch.listen(io, &after);
    latch.unlisten(io, &after);
    try testing.expect(late.isSet());

    var unset: Latch = .{};
    var quiet: std.Io.Event = .unset;
    var gone: Latch.Listener = .{ .event = &quiet };
    unset.listen(io, &gone);
    unset.unlisten(io, &gone);
    unset.set(io);
    try testing.expect(!quiet.isSet());
}

test "a wait times out until the signal is set, then reset clears it" {
    var latch: Latch = .{};
    try testing.expect(!latch.isSet());

    try testing.expect(!latch.wait(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }));

    latch.set(testing.io);
    try testing.expect(latch.isSet());
    try testing.expect(latch.wait(testing.io, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }));

    latch.reset();
    try testing.expect(!latch.isSet());
}

test "wait does not return while set still holds the latch" {
    const io = testing.io;
    const Runner = struct {
        fn setLatch(target: *Latch, run_io: std.Io) void {
            target.set(run_io);
        }
    };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (0..500) |_| {
        const latch = try testing.allocator.create(Latch);
        latch.* = .{};
        group.async(io, Runner.setLatch, .{ latch, io });
        try testing.expect(latch.wait(io, .none));
        @memset(std.mem.asBytes(latch), 0xaa);
        testing.allocator.destroy(latch);
    }
    try group.await(io);
}

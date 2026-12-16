//! Mutex-protected value with an integrated condition variable. Callers acquire
//! the lock to access the inner value, wait for state changes, and notify
//! waiters while holding the guard.

const std = @import("std");
const Io = std.Io;

pub fn Locked(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Guard = struct {
            parent: *Self,
            value: *T,

            pub fn unlock(self: Guard, io: Io) void {
                self.parent.mutex.unlock(io);
            }

            pub fn wait(self: Guard, io: Io) Io.Cancelable!void {
                return self.parent.cond.wait(io, &self.parent.mutex);
            }

            pub fn waitUncancelable(self: Guard, io: Io) void {
                self.parent.cond.waitUncancelable(io, &self.parent.mutex);
            }

            pub fn waitTimeout(self: Guard, io: Io, timeout: Io.Timeout) Io.Condition.WaitTimeoutError!void {
                return self.parent.cond.waitTimeout(io, &self.parent.mutex, timeout);
            }

            pub fn signal(self: Guard, io: Io) void {
                self.parent.cond.signal(io);
            }

            pub fn broadcast(self: Guard, io: Io) void {
                self.parent.cond.broadcast(io);
            }
        };

        mutex: Io.Mutex = .init,
        cond: Io.Condition = .init,
        inner: T,

        pub fn init(value: T) Self {
            return .{ .inner = value };
        }

        pub fn lock(self: *Self, io: Io) Guard {
            self.mutex.lockUncancelable(io);
            return .{ .parent = self, .value = &self.inner };
        }

        pub fn lockCancelable(self: *Self, io: Io) Io.Cancelable!Guard {
            try self.mutex.lock(io);
            return .{ .parent = self, .value = &self.inner };
        }

        /// Attempts to acquire the mutex without blocking, returning a guard
        /// on success or null if already held.
        pub fn tryLock(self: *Self) ?Guard {
            if (!self.mutex.tryLock()) return null;
            return .{ .parent = self, .value = &self.inner };
        }

        pub fn load(self: *Self, io: Io) T {
            const guard = self.lock(io);
            defer guard.unlock(io);
            return guard.value.*;
        }

        pub fn swap(self: *Self, io: Io, next: T) T {
            const guard = self.lock(io);
            defer guard.unlock(io);
            const previous = guard.value.*;
            guard.value.* = next;
            guard.broadcast(io);
            return previous;
        }
    };
}

const testing = std.testing;

test "Locked serializes reads, writes, and swaps" {
    const io = testing.io;
    var locked: Locked(u32) = .init(1);
    try testing.expectEqual(@as(u32, 1), locked.load(io));

    {
        const guard = locked.lock(io);
        defer guard.unlock(io);
        guard.value.* = 7;
    }
    try testing.expectEqual(@as(u32, 7), locked.load(io));
    try testing.expectEqual(@as(u32, 7), locked.swap(io, 12));
    try testing.expectEqual(@as(u32, 12), locked.load(io));
}

test "Locked guard waits for and broadcasts state changes" {
    const io = testing.io;
    const Waiter = struct {
        fn run(locked: *Locked(u32), worker_io: Io) Io.Cancelable!u32 {
            const guard = locked.lock(worker_io);
            defer guard.unlock(worker_io);
            while (guard.value.* < 3) {
                try guard.wait(worker_io);
            }
            return guard.value.*;
        }
    };

    var locked: Locked(u32) = .init(0);
    var waiter = try io.concurrent(Waiter.run, .{ &locked, io });
    defer _ = waiter.cancel(io) catch {};

    {
        const guard = locked.lock(io);
        defer guard.unlock(io);
        guard.value.* = 1;
        guard.signal(io);
    }
    _ = locked.swap(io, 3);
    try testing.expectEqual(@as(u32, 3), try waiter.await(io));

    const guard = locked.lock(io);
    defer guard.unlock(io);
    try testing.expect(locked.tryLock() == null);
    try testing.expectError(
        error.Timeout,
        guard.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }),
    );
}

test "Locked tryLock acquires when unlocked" {
    const io = testing.io;
    var locked: Locked(u32) = .init(7);
    const guard = locked.tryLock() orelse return error.TestUnexpectedResult;
    defer guard.unlock(io);
    try testing.expectEqual(@as(u32, 7), guard.value.*);
}

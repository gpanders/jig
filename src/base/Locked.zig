//! Mutex-protected value. Callers must acquire the lock to obtain a pointer
//! to the inner value.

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
        };

        mutex: Io.Mutex = .init,
        inner: T,

        pub fn init(value: T) Self {
            return .{ .inner = value };
        }

        pub fn lock(self: *Self, io: Io) Guard {
            self.mutex.lockUncancelable(io);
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

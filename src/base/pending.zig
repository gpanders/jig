//! Thread-safe map of in-flight requests keyed by ID.
//!
//! Callers register a stack-allocated `Waiter`, wait for completion or an abort
//! latch, and always fence on the internal lock before returning so completers
//! never access a waiter after its stack frame unwinds.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const Latch = @import("Latch.zig");
const Locked = @import("locked.zig").Locked;

/// Maximum abort latches accepted by `Pending.wait`.
pub const max_ends = 4;

/// A locked request table pairing IDs with stack-allocated waiters.
pub fn Pending(comptime Id: type, comptime Value: type) type {
    return struct {
        const Self = @This();

        table: Locked(std.AutoHashMapUnmanaged(Id, *Waiter)) = .init(.empty),

        /// Per-request wait state kept on the caller's stack until `wait` or
        /// `remove` returns.
        pub const Waiter = struct {
            done: Io.Event = .unset,
            value: ?Value = null,
            active: bool = false,
        };

        /// Outcome of `wait`. Any delivered `value` is always returned so the
        /// caller can inspect or free it even when an abort latch or cancel
        /// raced with completion.
        pub const Result = struct {
            value: ?Value,
            ended: bool,
            canceled: bool,
        };

        /// Releases map storage. All registered waiters must be removed first.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            std.debug.assert(self.table.inner.count() == 0);
            self.table.inner.deinit(gpa);
            self.* = undefined;
        }

        /// Registers `waiter` under `id`. Pair with `defer pending.remove(io, id, &waiter)`.
        pub fn put(self: *Self, gpa: Allocator, io: Io, id: Id, waiter: *Waiter) Allocator.Error!void {
            std.debug.assert(!waiter.active);
            const guard = self.table.lock(io);
            defer guard.unlock(io);
            try guard.value.put(gpa, id, waiter);
            waiter.active = true;
        }

        /// Removes `id` if still active and returns any value delivered before
        /// removal. Idempotent once `wait` or `remove` has run.
        pub fn remove(self: *Self, io: Io, id: Id, waiter: *Waiter) ?Value {
            if (!waiter.active) return null;
            const guard = self.table.lock(io);
            defer guard.unlock(io);
            _ = guard.value.remove(id);
            const value = waiter.value;
            waiter.value = null;
            waiter.active = false;
            return value;
        }

        /// Delivers `value` to the waiter for `id` and wakes it. Returns false
        /// if `id` is not registered.
        pub fn complete(self: *Self, io: Io, id: Id, value: Value) bool {
            const guard = self.table.lock(io);
            defer guard.unlock(io);
            const entry = guard.value.fetchRemove(id) orelse return false;
            const waiter = entry.value;
            waiter.value = value;
            waiter.done.set(io);
            if (builtin.is_test) std.Thread.yield() catch {}; // ziglint-ignore: Z026
            return true;
        }

        /// Delivers `value` to every registered waiter and clears the table.
        pub fn completeAll(self: *Self, io: Io, value: Value) void {
            const guard = self.table.lock(io);
            defer guard.unlock(io);
            var it = guard.value.valueIterator();
            while (it.next()) |waiter| {
                waiter.*.value = value;
                waiter.*.done.set(io);
            }
            guard.value.clearRetainingCapacity();
            if (builtin.is_test) std.Thread.yield() catch {}; // ziglint-ignore: Z026
        }

        /// Waits until `id` completes, any latch in `ends` is set, or the task
        /// is canceled. Always fences on the table lock and removes `id` before
        /// returning.
        pub fn wait(self: *Self, io: Io, id: Id, waiter: *Waiter, ends: []const *const Latch) Result {
            std.debug.assert(waiter.active);
            std.debug.assert(ends.len <= max_ends);
            var listeners: [max_ends]Latch.Listener = undefined;
            for (ends, listeners[0..ends.len]) |latch, *listener| {
                listener.* = .{ .event = &waiter.done };
                latch.listen(io, listener);
            }
            defer for (ends, listeners[0..ends.len]) |latch, *listener| {
                latch.unlisten(io, listener);
            };
            const canceled = if (waiter.done.wait(io)) false else |err| switch (err) {
                error.Canceled => true,
            };
            const ended = for (ends) |latch| {
                if (latch.isSet()) break true;
            } else false;
            const value = self.remove(io, id, waiter);
            return .{ .value = value, .ended = ended, .canceled = canceled };
        }
    };
}

const testing = std.testing;

test "complete delivers value and waiter can be destroyed immediately after wait returns" {
    const io = testing.io;
    const Table = Pending(u64, u32);
    var table: Table = .{};
    defer table.deinit(testing.allocator);

    const Runner = struct {
        fn reply(t: *Table, run_io: Io, id: u64, val: u32) void {
            _ = t.complete(run_io, id, val);
        }
    };
    var group: Io.Group = .init;
    defer group.cancel(io);

    for (0..300) |i| {
        const id: u64 = @intCast(i);
        const waiter = try testing.allocator.create(Table.Waiter);
        waiter.* = .{};
        try table.put(testing.allocator, io, id, waiter);
        group.async(io, Runner.reply, .{ &table, io, id, @as(u32, @intCast(i + 1)) });
        const result = table.wait(io, id, waiter, &.{});
        @memset(std.mem.asBytes(waiter), 0xaa);
        testing.allocator.destroy(waiter);
        try testing.expectEqual(@as(?u32, @intCast(i + 1)), result.value);
        try testing.expect(!result.ended);
        try testing.expect(!result.canceled);
    }
    try group.await(io);
}

test "abort ends wait without leaking late completion and completeAll wakes every waiter" {
    const io = testing.io;
    const Table = Pending(u32, u32);
    var table: Table = .{};
    defer table.deinit(testing.allocator);

    var abort: Latch = .{};
    abort.set(io);
    var w1: Table.Waiter = .{};
    try table.put(testing.allocator, io, 1, &w1);
    defer _ = table.remove(io, 1, &w1);
    const aborted = table.wait(io, 1, &w1, &.{&abort});
    try testing.expect(aborted.ended);
    try testing.expectEqual(@as(?u32, null), aborted.value);
    try testing.expect(!table.complete(io, 1, 99));

    var w2: Table.Waiter = .{};
    var w3: Table.Waiter = .{};
    try table.put(testing.allocator, io, 2, &w2);
    try table.put(testing.allocator, io, 3, &w3);
    table.completeAll(io, 7);
    try testing.expectEqual(@as(?u32, 7), table.wait(io, 2, &w2, &.{}).value);
    try testing.expectEqual(@as(?u32, 7), table.wait(io, 3, &w3, &.{}).value);
}

//! Atomic reference counter with staleness tracking and deferred reaping for
//! shared objects whose destruction must wait until every pin is released.

const std = @import("std");
const assert = std.debug.assert;

pub const RefCounted = struct {
    refs: std.atomic.Value(u32) = .init(0),
    stale: std.atomic.Value(bool) = .init(false),

    pub fn init(initial: u32) RefCounted {
        return .{ .refs = .init(initial) };
    }

    /// Increments the reference count from a positive count.
    pub fn retain(self: *RefCounted) void {
        const prev = self.refs.fetchAdd(1, .monotonic);
        assert(prev > 0);
        assert(prev < std.math.maxInt(u32));
    }

    /// Increments the reference count, allowing a 0-to-1 transition under an
    /// external lock (such as a registry lookup table).
    pub fn acquire(self: *RefCounted) void {
        const prev = self.refs.fetchAdd(1, .monotonic);
        assert(prev < std.math.maxInt(u32));
    }

    /// Decrements the reference count and returns true when it reaches 0.
    pub fn release(self: *RefCounted) bool {
        const prev = self.refs.fetchSub(1, .acq_rel);
        assert(prev > 0);
        return prev == 1;
    }

    pub fn count(self: *const RefCounted) u32 {
        return self.refs.load(.acquire);
    }

    pub fn isStale(self: *const RefCounted) bool {
        return self.stale.load(.acquire);
    }

    pub fn markStale(self: *RefCounted) void {
        self.stale.store(true, .release);
    }

    /// Asserts that no active references remain before destruction.
    pub fn assertUnreferenced(self: *const RefCounted) void {
        assert(self.count() == 0);
    }
};

/// Pre-reserved list of retired items whose destruction is deferred until
/// `ready(ctx, item)` returns true. Reserving a slot before retiring keeps
/// the retirement transition infallible.
pub fn RetireQueue(comptime T: type) type {
    return struct {
        const Self = @This();

        items: std.ArrayList(T) = .empty,

        pub fn ensureSlot(self: *Self, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
            try self.items.ensureUnusedCapacity(gpa, 1);
        }

        pub fn retireAssumeCapacity(self: *Self, item: T) void {
            self.items.appendAssumeCapacity(item);
        }

        pub fn len(self: *const Self) usize {
            return self.items.items.len;
        }

        /// Destroys every retired item for which `ready` returns true and
        /// returns true when the queue is empty.
        pub fn reap(
            self: *Self,
            ctx: anytype,
            comptime ready: fn (@TypeOf(ctx), T) bool,
            comptime destroy: fn (@TypeOf(ctx), T) void,
        ) bool {
            var i: usize = 0;
            while (i < self.items.items.len) {
                const item = self.items.items[i];
                if (ready(ctx, item)) {
                    _ = self.items.swapRemove(i);
                    destroy(ctx, item);
                } else {
                    i += 1;
                }
            }
            return self.items.items.len == 0;
        }

        pub fn destroyAll(
            self: *Self,
            gpa: std.mem.Allocator,
            ctx: anytype,
            comptime destroy: fn (@TypeOf(ctx), T) void,
        ) void {
            for (self.items.items) |item| destroy(ctx, item);
            self.items.deinit(gpa);
            self.* = undefined;
        }
    };
}

const testing = std.testing;

test "RefCounted tracks retain, release, and stale transitions" {
    var rc: RefCounted = .init(1);
    try testing.expectEqual(@as(u32, 1), rc.count());
    try testing.expect(!rc.isStale());

    rc.retain();
    try testing.expectEqual(@as(u32, 2), rc.count());
    rc.markStale();
    try testing.expect(rc.isStale());

    try testing.expect(!rc.release());
    try testing.expectEqual(@as(u32, 1), rc.count());
    try testing.expect(rc.release());
    rc.assertUnreferenced();
}

test "RetireQueue defers destruction until ready" {
    const Item = struct {
        rc: RefCounted = .init(1),
        destroyed: bool = false,
    };
    const Ctx = struct {
        const Self = @This();
        fn ready(_: *Self, item: *Item) bool {
            return item.rc.count() == 0;
        }
        fn destroy(_: *Self, item: *Item) void {
            item.rc.assertUnreferenced();
            item.destroyed = true;
        }
    };

    var queue: RetireQueue(*Item) = .{};
    var ctx: Ctx = .{};
    defer queue.destroyAll(testing.allocator, &ctx, Ctx.destroy);

    var a: Item = .{};
    var b: Item = .{ .rc = .init(0) };
    try queue.ensureSlot(testing.allocator);
    queue.retireAssumeCapacity(&a);
    try queue.ensureSlot(testing.allocator);
    queue.retireAssumeCapacity(&b);

    try testing.expect(!queue.reap(&ctx, Ctx.ready, Ctx.destroy));
    try testing.expect(b.destroyed);
    try testing.expect(!a.destroyed);
    try testing.expectEqual(@as(usize, 1), queue.len());

    try testing.expect(a.rc.release());
    try testing.expect(queue.reap(&ctx, Ctx.ready, Ctx.destroy));
    try testing.expect(a.destroyed);
    try testing.expectEqual(@as(usize, 0), queue.len());
}

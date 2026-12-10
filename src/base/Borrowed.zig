//! Single-owner value that can be temporarily borrowed by another task and
//! must be returned before the owner accesses it again.

const builtin = @import("builtin");
const std = @import("std");

const assert = std.debug.assert;

pub fn Borrowed(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const State = union(enum) {
            owned: T,
            borrowed,
        };

        pub const Ref = struct {
            value: T,
            owner: if (builtin.mode == .debug) *const Self else void,
        };

        state: State,

        pub fn init(value: T) Self {
            return .{ .state = .{ .owned = value } };
        }

        pub fn isOwned(self: *const Self) bool {
            return self.state == .owned;
        }

        pub fn isBorrowed(self: *const Self) bool {
            return self.state == .borrowed;
        }

        /// Returns the owned value, asserting it is not currently borrowed.
        pub fn require(self: *const Self) T {
            assert(self.state == .owned);
            return self.state.owned;
        }

        /// Moves ownership out to a borrower until `release` returns the `Ref`.
        pub fn borrow(self: *Self) Ref {
            assert(self.state == .owned);
            const value = self.state.owned;
            self.state = .borrowed;
            return .{
                .value = value,
                .owner = if (builtin.mode == .debug) self else {},
            };
        }

        /// Returns a previously borrowed `Ref` back to this owner.
        pub fn release(self: *Self, ref: Ref) void {
            assert(self.state == .borrowed);
            if (builtin.mode == .debug) assert(ref.owner == self);
            self.state = .{ .owned = ref.value };
        }
    };
}

const testing = std.testing;

test "Borrowed tracks owned and borrowed transitions" {
    var value: u32 = 42;
    var slot: Borrowed(*u32) = .init(&value);
    try testing.expect(slot.isOwned());
    try testing.expect(!slot.isBorrowed());
    try testing.expectEqual(&value, slot.require());

    const ref = slot.borrow();
    try testing.expect(!slot.isOwned());
    try testing.expect(slot.isBorrowed());
    try testing.expectEqual(&value, ref.value);
    ref.value.* = 99;

    slot.release(ref);
    try testing.expect(slot.isOwned());
    try testing.expectEqual(@as(u32, 99), slot.require().*);
}

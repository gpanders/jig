//! A one-shot cancel signal that every waiter can block on.

const std = @import("std");

/// Set by whoever wants the work to stop; every waiter wakes at once.
pub const Abort = struct {
    event: std.Io.Event = .unset,

    pub fn set(self: *Abort, io: std.Io) void {
        self.event.set(io);
    }

    pub fn isSet(self: *const Abort) bool {
        return self.event.isSet();
    }

    pub fn reset(self: *Abort) void {
        self.event.reset();
    }

    /// Returns true when the signal is set, false when the timeout expired first.
    pub fn wait(self: *const Abort, io: std.Io, timeout: std.Io.Timeout) bool {
        const event = @constCast(&self.event);
        event.waitTimeout(io, timeout) catch return event.isSet();
        return true;
    }
};

const testing = std.testing;

test "a waiter wakes as soon as the signal is set" {
    var abort: Abort = .{};
    try testing.expect(!abort.isSet());

    try testing.expect(!abort.wait(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }));

    abort.set(testing.io);
    try testing.expect(abort.isSet());
    try testing.expect(abort.wait(testing.io, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }));

    abort.reset();
    try testing.expect(!abort.isSet());
}

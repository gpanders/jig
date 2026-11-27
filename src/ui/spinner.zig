//! Spinners that UIs show while something runs.

const std = @import("std");

/// Frames that show in turn, one to a line, each for `interval_ms`.
pub const Spinner = struct {
    frames: []const u8,
    interval_ms: u16,
};

/// The spinner that shows unless one is chosen.
pub const default: Spinner = .{
    .frames = "\u{28f6}\n\u{28e7}\n\u{28cf}\n\u{285f}\n\u{283f}\n\u{28bb}\n\u{28f9}\n\u{28fc}",
    .interval_ms = 83,
};

/// The frame of `frames` that shows at `now_ms`, so that spinners alike
/// turn together.
pub fn frameAt(frames: []const u8, interval_ms: u16, now_ms: i64) []const u8 {
    const count = std.mem.countScalar(u8, frames, '\n') + 1;
    var index: usize = @intCast(@mod(@divFloor(now_ms, @max(interval_ms, 1)), @as(i64, @intCast(count))));
    var lines = std.mem.splitScalar(u8, frames, '\n');
    while (index > 0) : (index -= 1) _ = lines.next();
    return lines.next().?;
}

const testing = std.testing;

test "a spinner shows its frames in turn, each for its interval" {
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 0));
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 99));
    try testing.expectEqualStrings("b", frameAt("a\nb\nc", 100, 100));
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 300));
    try testing.expectEqualStrings("", frameAt("", 100, 300));
}

//! Cross-platform helpers for mutating the current process environment.

const std = @import("std");

const workaround = @import("workaround.zig");

/// Removes `key` from both `map` and the process environment block.
pub fn unset(map: *std.process.Environ.Map, key: [:0]const u8) error{EnvironmentUnavailable}!void {
    _ = map.swapRemove(key);
    if (comptime std.process.Environ.Block == std.process.Environ.PosixBlock) {
        comptime workaround.recheckAfter("0.17.1", "std.process.Environ has no unsetenv");
        const libc = struct {
            extern "c" fn unsetenv(name: [*:0]const u8) c_int;
        };
        if (libc.unsetenv(key) != 0) return error.EnvironmentUnavailable;
    }
}

test "unset removes key from map without failing when absent" {
    var map: std.process.Environ.Map = .init(std.testing.allocator);
    defer map.deinit();
    try map.put("JIG_TEST_ENV_UNSET", "1");
    try unset(&map, "JIG_TEST_ENV_UNSET");
    try std.testing.expect(!map.contains("JIG_TEST_ENV_UNSET"));
    try unset(&map, "JIG_TEST_ENV_UNSET");
}

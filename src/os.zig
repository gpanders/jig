//! The operating system calls the standard library does not expose.

const std = @import("std");
const builtin = @import("builtin");

comptime {
    switch (builtin.os.tag) {
        .macos, .linux => {},
        else => @compileError("unsupported operating system"),
    }
}

/// Kills a whole process group, so no child outlives the call that started it.
pub fn killGroup(group: std.posix.pid_t) void {
    std.posix.kill(-group, .KILL) catch {};
}

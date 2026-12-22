//! Sends a signal to a child process or to its process group. `std.Io` has
//! no signal operation, so code that signals a child takes a `Signals`, as it
//! takes an `Io`.

const std = @import("std");

const workaround = @import("workaround.zig");

const Signals = @This();

ptr: ?*anyopaque,
send_fn: *const fn (ptr: ?*anyopaque, target: Target, signal: Signal) Error!void,

comptime {
    const kill = @typeInfo(@typeInfo(@FieldType(std.Io.VTable, "childKill")).pointer.child).@"fn";
    const fixed = kill.param_types.len > 2 or
        @hasField(std.Io.VTable, "childSignal") or
        @hasField(std.Io.VTable, "processSignal");
    workaround.removeWhen(fixed, "std.Io can only send SIGTERM to one child, not other signals or a group");
}

pub const Error = error{ ProcessNotFound, PermissionDenied, Unexpected };

pub const Signal = enum {
    hup,
    int,
    term,
    kill,
};

pub const Target = union(enum) {
    process: std.process.Child.Id,
    group: std.process.Child.Id,
};

/// Sends signals with the operating system's `kill`.
pub const os: Signals = .{ .ptr = null, .send_fn = sendOs };

/// Sends `signal` to `target`. Fails with `error.ProcessNotFound` when no
/// process matches `target`.
pub fn send(self: Signals, target: Target, signal: Signal) Error!void {
    return self.send_fn(self.ptr, target, signal);
}

fn sendOs(_: ?*anyopaque, target: Target, signal: Signal) Error!void {
    const pid = switch (target) {
        .process => |pid| pid,
        .group => |pid| -pid,
    };
    const sig: std.posix.SIG = switch (signal) {
        .hup => .HUP,
        .int => .INT,
        .term => .TERM,
        .kill => .KILL,
    };
    return std.posix.kill(pid, sig);
}

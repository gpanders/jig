//! Terminal attributes.
//!
//! Workaround for a Zig bug. On Linux, `std.posix.termios` is the kernel's
//! struct even when libc is linked. `std.posix.tcgetattr` and `tcsetattr`
//! then call the C library, whose struct is larger. These functions use the
//! kernel interface on Linux, so the struct is read and written at its own
//! size.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const builtin = @import("builtin");

const workaround = @import("workaround.zig");

comptime {
    workaround.removeWhen(
        builtin.os.tag == .linux and builtin.link_libc and
            @typeInfo(@FieldType(std.c.termios, "cc")).array.len == std.c.NCCS,
        "with libc on Linux, std.c.termios is the kernel's struct, which is smaller than the C library's",
    );
}

/// Returns the attributes of the terminal `handle`.
pub fn get(handle: posix.fd_t) posix.TermiosGetError!posix.termios {
    if (builtin.os.tag != .linux) return posix.tcgetattr(handle);
    while (true) {
        var term: posix.termios = undefined;
        switch (linux.errno(linux.tcgetattr(handle, &term))) {
            .SUCCESS => return term,
            .INTR => continue,
            .NOTTY => return error.NotATerminal,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// Sets the attributes of the terminal `handle`.
pub fn set(handle: posix.fd_t, action: posix.TCSA, term: posix.termios) posix.TermiosSetError!void {
    if (builtin.os.tag != .linux) return posix.tcsetattr(handle, action, term);
    while (true) {
        switch (linux.errno(linux.tcsetattr(handle, action, &term))) {
            .SUCCESS => return,
            .INTR => continue,
            .NOTTY => return error.NotATerminal,
            .IO => return error.ProcessOrphaned,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

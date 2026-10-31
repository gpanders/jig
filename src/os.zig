//! Process groups, merged output pipes and non-blocking reads.
//! Everything the standard library does not expose for this operating system lives here.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

comptime {
    switch (builtin.os.tag) {
        .macos, .linux => {},
        else => @compileError("unsupported operating system"),
    }
}

const posix = std.posix;

pub const Pipe = struct {
    read: Io.File,
    write: Io.File,
};

/// Both ends are close-on-exec; the read end is non-blocking so a poll loop stays responsive.
pub fn pipe(io: Io) !Pipe {
    var fds: [2]posix.fd_t = undefined;
    while (true) switch (std.c.errno(std.c.pipe(&fds))) {
        .SUCCESS => break,
        .INTR => {},
        .NFILE => return error.SystemFdQuotaExceeded,
        .MFILE => return error.ProcessFdQuotaExceeded,
        else => return error.PipeFailed,
    };
    errdefer closeFd(io, fds[0]);
    errdefer closeFd(io, fds[1]);

    for (fds) |fd| while (true) switch (std.c.errno(std.c.fcntl(fd, std.c.F.SETFD, @as(u32, std.c.FD_CLOEXEC)))) {
        .SUCCESS => break,
        .INTR => {},
        else => return error.PipeFailed,
    };

    const nonblocking: u32 = @bitCast(std.c.O{ .NONBLOCK = true });
    while (true) switch (std.c.errno(std.c.fcntl(fds[0], std.c.F.SETFL, nonblocking))) {
        .SUCCESS => break,
        .INTR => {},
        else => return error.PipeFailed,
    };

    return .{
        .read = .{ .handle = fds[0], .flags = .{ .nonblocking = true } },
        .write = .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
    };
}

fn closeFd(io: Io, fd: posix.fd_t) void {
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    file.close(io);
}

/// Returns null when no data is available yet and 0 at end of stream.
pub fn readAvailable(file: Io.File, buffer: []u8) !?usize {
    return posix.read(file.handle, buffer) catch |err| switch (err) {
        error.WouldBlock => null,
        error.Canceled => null,
        else => err,
    };
}

/// Runs `command` with bash in `cwd`, in a new process group, with stdout and stderr merged into `out`.
pub fn spawn(io: Io, command: []const u8, cwd: []const u8, out: Io.File) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{ "bash", "-c", command },
        .cwd = .{ .path = cwd },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .{ .file = out },
        .stderr = .{ .file = out },
    });
}

/// Kills every process in the group so no child outlives the call.
pub fn killGroup(group: posix.pid_t) void {
    posix.kill(-group, .KILL) catch {};
}

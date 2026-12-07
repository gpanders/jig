const std = @import("std");
const builtin = @import("builtin");

const Handle = std.Io.net.Socket.Handle;

extern "c" fn getpeereid(fd: Handle, uid: *std.c.uid_t, gid: *std.c.gid_t) c_int;

const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

pub fn sameUser(handle: Handle) bool {
    const uid: std.c.uid_t = switch (builtin.os.tag) {
        .linux => uid: {
            var cred: Ucred = undefined;
            var len: std.c.socklen_t = @sizeOf(Ucred);
            if (std.c.getsockopt(handle, std.c.SOL.SOCKET, std.c.SO.PEERCRED, &cred, &len) != 0) return false;
            if (len != @sizeOf(Ucred)) return false;
            break :uid cred.uid;
        },
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => uid: {
            var uid: std.c.uid_t = undefined;
            var gid: std.c.gid_t = undefined;
            if (getpeereid(handle, &uid, &gid) != 0) return false;
            break :uid uid;
        },
        else => @compileError("no way to read the peer of a Unix socket on this system"),
    };
    return uid == std.c.geteuid();
}

const testing = std.testing;

test "the peer of a socket pair is the same user" {
    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    try testing.expect(sameUser(fds[0]));
    try testing.expect(!sameUser(-1));
}

//! Temporary directory under `/tmp` with a short canonical path so Unix domain
//! sockets inside it stay well below macOS's 104-byte `sun_path` limit
//! regardless of checkout depth.

const std = @import("std");
const builtin = @import("builtin");

const TempDir = @This();

io: std.Io,
dir: std.Io.Dir,
path_buf: [256]u8 = undefined,
path_len: usize = 0,

var next_seq: std.atomic.Value(u64) = .init(0);

fn pid() i32 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
}

pub fn init(io: std.Io) !TempDir {
    var raw_buf: [64]u8 = undefined;
    const seq = next_seq.fetchAdd(1, .monotonic);
    const raw = std.mem.print(&raw_buf, "/tmp/j-{d}-{d}", .{ pid(), seq }) catch unreachable;
    // ziglint-ignore: Z026 -- best-effort cleanup of stale path before recreate
    std.Io.Dir.cwd().deleteTree(io, raw) catch {};
    try std.Io.Dir.cwd().createDirPath(io, raw);
    errdefer std.Io.Dir.cwd().deleteTree(io, raw) catch {};
    var dir = try std.Io.Dir.cwd().openDir(io, raw, .{ .iterate = true });
    errdefer dir.close(io);
    var self: TempDir = .{ .io = io, .dir = dir };
    self.path_len = try dir.realPath(io, &self.path_buf);
    return self;
}

/// Canonical absolute path of the directory.
pub fn path(self: *const TempDir) []const u8 {
    return self.path_buf[0..self.path_len];
}

/// Builds an isolated environment map rooted at this directory, with
/// `TMPDIR` and `XDG_RUNTIME_DIR` in a short `rt` subdirectory.
pub fn env(self: *const TempDir, arena: std.mem.Allocator) !std.process.Environ.Map {
    const root = self.path();
    var environ: std.process.Environ.Map = .init(arena);
    for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME" }) |name| try environ.put(name, root);
    try self.dir.createDirPath(self.io, "rt");
    const rt = try std.Io.Dir.path.join(arena, &.{ root, "rt" });
    try environ.put("TMPDIR", rt);
    try environ.put("XDG_RUNTIME_DIR", rt);
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("LC_ALL", "C");
    return environ;
}

pub fn cleanup(self: *TempDir) void {
    const io = self.io;
    self.dir.close(io);
    // ziglint-ignore: Z026 -- best-effort cleanup during test teardown
    std.Io.Dir.cwd().deleteTree(io, self.path()) catch {};
    self.* = undefined;
}

test "TempDir creates a short canonical directory with isolated runtime env and cleans up" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp: TempDir = try .init(std.testing.io);
    const root = try arena.dupe(u8, tmp.path());
    try std.testing.expect(root.len < 48);
    const environ = try tmp.env(arena);
    try std.testing.expectEqualStrings(root, environ.get("HOME").?);
    try std.testing.expectEqualStrings(environ.get("TMPDIR").?, environ.get("XDG_RUNTIME_DIR").?);
    tmp.cleanup();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, root, .{}));
}

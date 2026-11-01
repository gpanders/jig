const std = @import("std");
const tools = @import("../tools.zig");

/// Temporary directory used by the tool tests. Paths handed to the tools are
/// absolute, so the process working directory does not have to change.
pub const Dir = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    abort: std.atomic.Value(bool) = .init(false),

    pub fn init() !Dir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        return .{
            .tmp = tmp,
            .root = try std.testing.allocator.dupe(u8, buffer[0..length]),
        };
    }

    pub fn deinit(self: *Dir) void {
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn path(self: *Dir, arena: std.mem.Allocator, sub: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, sub });
    }

    pub fn write(self: *Dir, arena: std.mem.Allocator, sub: []const u8, data: []const u8) ![]const u8 {
        if (std.fs.path.dirname(sub)) |parent| try self.tmp.dir.createDirPath(std.testing.io, parent);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub, .data = data });
        return self.path(arena, sub);
    }

    pub fn read(self: *Dir, arena: std.mem.Allocator, sub: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, sub, arena, .limited(1 << 22));
    }

    pub fn call(self: *Dir, arena: std.mem.Allocator, name: []const u8, args: []const u8) tools.Result {
        var message: ?[]const u8 = null;
        return tools.run(.{ .io = std.testing.io, .abort = &self.abort, .message = &message }, arena, name, args);
    }

    pub fn context(self: *Dir) tools.Context {
        return .{ .io = std.testing.io, .abort = &self.abort };
    }
};

pub fn lastLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var last: []const u8 = "";
    while (it.next()) |line| last = line;
    return last;
}

/// Checks the bash status line shape `PREFIX<seconds>s]` and returns the seconds.
pub fn expectStatus(text: []const u8, prefix: []const u8) !f64 {
    const last = lastLine(text);
    try std.testing.expect(std.mem.startsWith(u8, last, prefix));
    try std.testing.expect(std.mem.endsWith(u8, last, "s]"));
    return std.fmt.parseFloat(f64, last[prefix.len .. last.len - 2]);
}

pub fn setFlagAfter(flag: *std.atomic.Value(bool), ms: u64) void {
    std.Io.sleep(std.testing.io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
    flag.store(true, .release);
}

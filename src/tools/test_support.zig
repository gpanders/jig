const std = @import("std");
const tools = @import("../tools.zig");

/// Temporary directory used by the tool tests. Paths handed to the tools are
/// absolute, so the process working directory does not have to change.
pub const Dir = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    abort: std.atomic.Value(bool) = .init(false),

    const io = std.testing.io;

    pub fn init() !Dir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena_state.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);

        // The arena is filled after it is in place in this struct.
        var dir: Dir = .{ .tmp = tmp, .arena_state = arena_state, .root = &.{} };
        dir.root = try dir.arena_state.allocator().dupe(u8, buffer[0..length]);
        return dir;
    }

    pub fn deinit(self: *Dir) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    pub fn arena(self: *Dir) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn path(self: *Dir, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.root, sub });
    }

    /// Path relative to the process working directory.
    pub fn relative(self: *Dir, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ ".zig-cache", "tmp", &self.tmp.sub_path, sub });
    }

    pub fn write(self: *Dir, sub: []const u8, data: []const u8) ![]const u8 {
        if (std.fs.path.dirname(sub)) |parent| try self.tmp.dir.createDirPath(io, parent);
        try self.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = data });
        return self.path(sub);
    }

    pub fn read(self: *Dir, sub: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, sub, self.arena(), .limited(1 << 22));
    }

    pub fn call(self: *Dir, name: []const u8, args: anytype) tools.Output {
        const json = std.json.Stringify.valueAlloc(self.arena(), args, .{}) catch unreachable;
        return self.callJson(name, json);
    }

    pub fn callJson(self: *Dir, name: []const u8, args_json: []const u8) tools.Output {
        const ctx: tools.Context = .{ .io = io, .abort = &self.abort };
        return tools.run(ctx, self.arena(), name, args_json);
    }
};

/// Checks the bash status line shape `PREFIX<seconds>s]` and returns the seconds.
pub fn expectStatus(text: []const u8, prefix: []const u8) !f64 {
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    const last = it.first();
    try std.testing.expect(std.mem.startsWith(u8, last, prefix));
    try std.testing.expect(std.mem.endsWith(u8, last, "s]"));
    return std.fmt.parseFloat(f64, last[prefix.len .. last.len - 2]);
}

pub fn setFlagAfter(flag: *std.atomic.Value(bool), ms: u64) void {
    std.Io.sleep(std.testing.io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
    flag.store(true, .release);
}

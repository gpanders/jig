const std = @import("std");
const tools = @import("../tools.zig");

const Allocator = std.mem.Allocator;

/// The files whose contents a model knows, each in the version it knows.
pub const Known = struct {
    gpa: Allocator,
    /// The directory that relative paths start from.
    cwd: []const u8,
    lock: std.Io.Mutex = .init,
    files: std.array_hash_map.String(Version) = .empty,

    const Version = struct {
        mtime: i96,
        size: u64,
        inode: std.Io.File.INode,

        fn of(stat: std.Io.File.Stat) Version {
            return .{ .mtime = stat.mtime.nanoseconds, .size = stat.size, .inode = stat.inode };
        }
    };

    pub fn init(gpa: Allocator, cwd: []const u8) Known {
        return .{ .gpa = gpa, .cwd = cwd };
    }

    pub fn deinit(self: *Known) void {
        for (self.files.keys()) |path| self.gpa.free(path);
        self.files.deinit(self.gpa);
        self.* = undefined;
    }

    /// Records that the model knows `path` as `stat` describes it.
    pub fn record(self: *Known, io: std.Io, path: []const u8, stat: std.Io.File.Stat) Allocator.Error!void {
        const key = try std.Io.Dir.path.resolveAlloc(self.gpa, &.{ self.cwd, path });
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const entry = self.files.getOrPut(self.gpa, key) catch |err| {
            self.gpa.free(key);
            return err;
        };
        if (entry.found_existing) self.gpa.free(key);
        entry.value_ptr.* = .of(stat);
    }

    /// Records that the model knows `path` as it is now.
    pub fn recordNow(self: *Known, io: std.Io, path: []const u8) Allocator.Error!void {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return;
        try self.record(io, path, stat);
    }

    /// Forgets the files that changed or are gone since they were recorded.
    /// Returns a note for the model that names them, or null when none did.
    pub fn check(self: *Known, io: std.Io, arena: Allocator) Allocator.Error!?[]const u8 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var names: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        var index: usize = 0;
        while (index < self.files.count()) {
            const path = self.files.keys()[index];
            if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
                if (std.meta.eql(Version.of(stat), self.files.values()[index])) {
                    index += 1;
                    continue;
                }
            } else |_| {}
            if (count > 0) try names.appendSlice(arena, ", ");
            try names.appendSlice(arena, (tools.RenderContext{ .cwd = self.cwd }).path(path));
            count += 1;
            self.gpa.free(path);
            self.files.swapRemoveAt(index);
        }

        if (count == 0) {
            return null;
        }

        if (count == 1) {
            return try arena.print(
                "[1 file you read changed since you read it: {s}. Read it again before you edit it.]",
                .{names.items},
            );
        }

        return try arena.print(
            "[{d} files you read changed since you read them: {s}. Read them again before you edit them.]",
            .{ count, names.items },
        );
    }
};

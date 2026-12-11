const std = @import("std");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;

/// The files whose contents went to a model, each in the version that went.
pub const Seen = struct {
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

    pub fn init(gpa: Allocator, cwd: []const u8) Seen {
        return .{ .gpa = gpa, .cwd = cwd };
    }

    pub fn deinit(self: *Seen) void {
        for (self.files.keys()) |path| self.gpa.free(path);
        self.files.deinit(self.gpa);
        self.* = undefined;
    }

    /// Marks `path` as seen in the version that `stat` describes.
    pub fn record(self: *Seen, io: std.Io, path: []const u8, stat: std.Io.File.Stat) Allocator.Error!void {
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

    /// Marks `path` as seen in its current version.
    pub fn recordNow(self: *Seen, io: std.Io, path: []const u8) Allocator.Error!void {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return;
        try self.record(io, path, stat);
    }

    /// Copies every recorded file version from `other` into `self`.
    pub fn merge(self: *Seen, io: std.Io, other: *const Seen) Allocator.Error!void {
        if (other.files.count() == 0) return;
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        for (other.files.keys(), other.files.values()) |path, version| {
            const key = try self.gpa.dupe(u8, path);
            const entry = self.files.getOrPut(self.gpa, key) catch |err| {
                self.gpa.free(key);
                return err;
            };
            if (entry.found_existing) self.gpa.free(key);
            entry.value_ptr.* = version;
        }
    }

    /// Removes the files that changed or are gone since they were recorded.
    /// Returns a note for the model that names them, or null when none did.
    pub fn check(self: *Seen, arena: Allocator, io: std.Io) Allocator.Error!?[]const u8 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var names: std.ArrayList([]const u8) = .empty;
        var index: usize = 0;
        while (index < self.files.count()) {
            const path = self.files.keys()[index];
            if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
                if (std.meta.eql(Version.of(stat), self.files.values()[index])) {
                    index += 1;
                    continue;
                }
            } else |_| {}
            try names.append(arena, try arena.dupe(u8, (tools.RenderContext{ .cwd = self.cwd }).path(path)));
            self.gpa.free(path);
            self.files.swapRemoveAt(index);
        }

        if (names.items.len == 0) {
            return null;
        }

        // Reads can run at the same time, so the order they were recorded in varies.
        std.sort.heap([]const u8, names.items, {}, lessThan);
        const list = try std.mem.join(arena, ", ", names.items);
        if (names.items.len == 1) {
            return try arena.print(
                "[1 file you read changed since you read it: {s}. Read it again before you edit it.]",
                .{list},
            );
        }

        return try arena.print(
            "[{d} files you read changed since you read them: {s}. Read them again before you edit them.]",
            .{ names.items.len, list },
        );
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }
};

test "the note names the changed files in path order, whatever order they were read in" {
    var dir = try tools.TestDir.init(std.testing.io);
    defer dir.deinit();
    var seen: Seen = .init(std.testing.allocator, dir.root);
    defer seen.deinit();
    for ([_][]const u8{ "c.txt", "b.txt", "a.txt" }) |name| {
        try seen.recordNow(std.testing.io, try dir.write(name, "old\n"));
    }
    _ = try dir.write("a.txt", "new text\n");
    _ = try dir.write("c.txt", "new text\n");
    try std.testing.expectEqualStrings(
        "[2 files you read changed since you read them: a.txt, c.txt. Read them again before you edit them.]",
        (try seen.check(dir.arena(), std.testing.io)) orelse "",
    );
}

//! What a reader takes from each file, kept until the file changes, so that
//! a file is read again only when it changed.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const FileCache = @This();

gpa: Allocator,
mutex: Io.Mutex = .init,
entries: std.StringHashMapUnmanaged(Entry) = .empty,

pub const Entry = struct {
    stat: Io.File.Stat,
    /// The path with symlinks resolved.
    real: [:0]const u8,
    bytes: []const u8,
};

/// Takes what the cache keeps from `file`, in `arena`. Null leaves the file out.
pub const Read = *const fn (
    io: Io,
    arena: Allocator,
    file: Io.File,
    stat: Io.File.Stat,
) Allocator.Error!?[]const u8;

pub fn deinit(self: *FileCache) void {
    var iterator = self.entries.iterator();
    while (iterator.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.real);
        self.gpa.free(entry.value_ptr.bytes);
    }
    self.entries.deinit(self.gpa);
    self.* = undefined;
}

/// The entry of the file at `path`, in `arena`. `read` gives its bytes the
/// first time, and again when the inode, the size or the modification time
/// of the file changes. Null when `path` is not a file or cannot be read.
pub fn get(
    self: *FileCache,
    io: Io,
    arena: Allocator,
    path: []const u8,
    read: Read,
) Allocator.Error!?Entry {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.entries.get(path)) |known| {
        if (known.stat.inode == stat.inode and known.stat.size == stat.size and
            known.stat.mtime.nanoseconds == stat.mtime.nanoseconds)
        {
            return .{
                .stat = stat,
                .real = try arena.dupeSentinel(u8, known.real, 0),
                .bytes = try arena.dupe(u8, known.bytes),
            };
        }
    }

    const bytes = bytes: {
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
        defer file.close(io);
        break :bytes try read(io, arena, file, stat) orelse return null;
    };
    const real = Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const owned_real = try self.gpa.dupeSentinel(u8, real, 0);
    errdefer self.gpa.free(owned_real);
    const owned_bytes = try self.gpa.dupe(u8, bytes);
    errdefer self.gpa.free(owned_bytes);
    const slot = try self.entries.getOrPut(self.gpa, path);
    if (slot.found_existing) {
        self.gpa.free(slot.value_ptr.real);
        self.gpa.free(slot.value_ptr.bytes);
    } else {
        slot.key_ptr.* = self.gpa.dupe(u8, path) catch |err| {
            self.entries.removeByPtr(slot.key_ptr);
            return err;
        };
    }
    slot.value_ptr.* = .{ .stat = stat, .real = owned_real, .bytes = owned_bytes };
    return .{ .stat = stat, .real = real, .bytes = bytes };
}

const testing = std.testing;

fn readAll(io: Io, arena: Allocator, file: Io.File, stat: Io.File.Stat) !?[]const u8 {
    const buffer = try arena.alloc(u8, stat.size);
    return buffer[0 .. file.readPositionalAll(io, buffer, 0) catch return null];
}

fn setTime(dir: Io.Dir, sub_path: []const u8, time: Io.Timestamp) !void {
    const file = try dir.openFile(testing.io, sub_path, .{ .mode = .read_write });
    defer file.close(testing.io);
    try file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = time } });
}

test "a file is read again only when its inode, its size or its modification time changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const path = try Io.Dir.path.join(arena, &.{ root, "notes" });
    var cache: FileCache = .{ .gpa = testing.allocator };
    defer cache.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "notes", .data = "one" });
    const first = (try cache.get(io, arena, path, readAll)).?;
    try testing.expectEqualStrings("one", first.bytes);
    try testing.expectEqualStrings(path, first.real);

    try tmp.dir.writeFile(io, .{ .sub_path = "notes", .data = "two" });
    try setTime(tmp.dir, "notes", first.stat.mtime);
    try testing.expectEqualStrings("one", (try cache.get(io, arena, path, readAll)).?.bytes);

    const second = std.time.ns_per_s;
    try setTime(tmp.dir, "notes", .{ .nanoseconds = first.stat.mtime.nanoseconds + second });
    try testing.expectEqualStrings("two", (try cache.get(io, arena, path, readAll)).?.bytes);

    try tmp.dir.writeFile(io, .{ .sub_path = "notes", .data = "three" });
    try testing.expectEqualStrings("three", (try cache.get(io, arena, path, readAll)).?.bytes);

    const time = (try tmp.dir.statFile(io, "notes", .{})).mtime;
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "seven" });
    try setTime(tmp.dir, "other", time);
    try Io.Dir.rename(tmp.dir, "other", tmp.dir, "notes", io);
    try testing.expectEqualStrings("seven", (try cache.get(io, arena, path, readAll)).?.bytes);

    try tmp.dir.deleteFile(io, "notes");
    try testing.expectEqual(null, try cache.get(io, arena, path, readAll));
    try testing.expectEqual(null, try cache.get(io, arena, root, readAll));
}

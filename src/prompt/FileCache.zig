//! In-memory file cache invalidated on inode, size, or mtime change.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;

const FileCache = @This();

gpa: Allocator,
state: Locked(State) = .init(.{}),

const State = struct {
    entries: std.array_hash_map.String(Entry) = .empty,
    total_bytes: usize = 0,
};

const entries_max = 256;
const bytes_max = 16 * 1024 * 1024;

pub const Entry = struct {
    stat: Io.File.Stat,
    real: [:0]const u8,
    bytes: []const u8,
};

/// Reads and returns the cached bytes from `file` into `arena`, or null to skip the file.
pub const Read = *const fn (
    arena: Allocator,
    io: Io,
    file: Io.File,
    stat: Io.File.Stat,
) Allocator.Error!?[]const u8;

pub fn deinit(self: *FileCache) void {
    var iterator = self.state.inner.entries.iterator();
    while (iterator.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.real);
        self.gpa.free(entry.value_ptr.bytes);
    }
    self.state.inner.entries.deinit(self.gpa);
    self.* = undefined;
}

/// Returns the cached entry for `path` in `arena`, calling `read` on miss or
/// when inode, size, or mtime changed. Returns null if `path` is not a regular
/// file or cannot be read.
pub fn get(
    self: *FileCache,
    arena: Allocator,
    io: Io,
    path: []const u8,
    read: Read,
) Allocator.Error!?Entry {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        if (guard.value.entries.get(path)) |known| {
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
    }

    const opened = opened: {
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
        defer file.close(io);
        const file_stat = file.stat(io) catch return null;
        if (file_stat.kind != .file) return null;
        const bytes = try read(arena, io, file, file_stat) orelse return null;
        break :opened .{ .stat = file_stat, .bytes = bytes };
    };
    const real = Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (opened.bytes.len > bytes_max) {
        return .{ .stat = opened.stat, .real = real, .bytes = opened.bytes };
    }
    const owned_real = try self.gpa.dupeSentinel(u8, real, 0);
    errdefer self.gpa.free(owned_real);
    const owned_bytes = try self.gpa.dupe(u8, opened.bytes);
    errdefer self.gpa.free(owned_bytes);

    {
        const guard = self.state.lock(io);
        defer guard.unlock(io);
        const state = guard.value;
        if (state.entries.getPtr(path)) |known| {
            state.total_bytes -= known.bytes.len;
            self.gpa.free(known.real);
            self.gpa.free(known.bytes);
            known.* = .{ .stat = opened.stat, .real = owned_real, .bytes = owned_bytes };
            state.total_bytes += owned_bytes.len;
        } else {
            while (state.entries.count() >= entries_max or
                (state.entries.count() > 0 and state.total_bytes + owned_bytes.len > bytes_max))
            {
                const oldest_key = state.entries.keys()[0];
                const oldest_val = state.entries.values()[0];
                state.total_bytes -= oldest_val.bytes.len;
                self.gpa.free(oldest_val.real);
                self.gpa.free(oldest_val.bytes);
                state.entries.orderedRemoveAt(0);
                self.gpa.free(oldest_key);
            }
            const owned_key = try self.gpa.dupe(u8, path);
            errdefer self.gpa.free(owned_key);
            try state.entries.put(self.gpa, owned_key, .{
                .stat = opened.stat,
                .real = owned_real,
                .bytes = owned_bytes,
            });
            state.total_bytes += owned_bytes.len;
        }
    }
    return .{ .stat = opened.stat, .real = real, .bytes = opened.bytes };
}

const testing = std.testing;

fn readAll(arena: Allocator, io: Io, file: Io.File, stat: Io.File.Stat) !?[]const u8 {
    const buffer = try arena.alloc(u8, stat.size);
    return buffer[0 .. file.readPositionalAll(io, buffer, 0) catch return null];
}

fn setTime(io: Io, dir: Io.Dir, sub_path: []const u8, time: Io.Timestamp) !void {
    const file = try dir.openFile(io, sub_path, .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = time } });
}

test "a file is read again only when its inode, its size or its modification time changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const path = try Io.Dir.path.join(arena, &.{ root, "notes" });
    var cache: FileCache = .{ .gpa = testing.allocator };
    defer cache.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "notes", .data = "one" });
    const first = (try cache.get(arena, io, path, readAll)).?;
    try testing.expectEqualStrings("one", first.bytes);
    try testing.expectEqualStrings(path, first.real);

    try tmp.dir.writeFile(io, .{ .sub_path = "notes", .data = "two" });
    try setTime(testing.io, tmp.dir, "notes", first.stat.mtime);
    try testing.expectEqualStrings("one", (try cache.get(arena, io, path, readAll)).?.bytes);

    const second = std.time.ns_per_s;
    try setTime(testing.io, tmp.dir, "notes", .{ .nanoseconds = first.stat.mtime.nanoseconds + second });
    try testing.expectEqualStrings("two", (try cache.get(arena, io, path, readAll)).?.bytes);

    try tmp.dir.writeFile(io, .{ .sub_path = "notes", .data = "three" });
    try testing.expectEqualStrings("three", (try cache.get(arena, io, path, readAll)).?.bytes);

    const time = (try tmp.dir.statFile(io, "notes", .{})).mtime;
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "seven" });
    try setTime(testing.io, tmp.dir, "other", time);
    try Io.Dir.rename(tmp.dir, "other", tmp.dir, "notes", io);
    try testing.expectEqualStrings("seven", (try cache.get(arena, io, path, readAll)).?.bytes);

    try tmp.dir.deleteFile(io, "notes");
    try testing.expectEqual(null, try cache.get(arena, io, path, readAll));
    try testing.expectEqual(null, try cache.get(arena, io, root, readAll));
}

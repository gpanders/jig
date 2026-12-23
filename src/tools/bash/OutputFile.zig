//! A file that keeps all of a long output, up to a cap.

const std = @import("std");

const Journal = @import("../../session/Journal.zig");
const tools = @import("../tools.zig");

const OutputFile = @This();

spill: tools.Context.Spill,
/// The base path of the file below the directory of `spill`, without `.txt`.
name: []const u8,
/// Numeric suffix appended as `-<suffix>` when the base name already exists.
suffix: u16 = 0,
file: ?std.Io.File = null,
/// The bytes in the file. With no open file, `save` appends after them.
bytes: u64 = 0,
/// Why the file failed. A file that failed is deleted.
failure: ?anyerror = null,

/// The file as the text for the model names it, or why it failed.
pub const Spilled = struct {
    path: []const u8 = "",
    bytes: u64 = 0,
    /// The bytes of the whole output.
    total: u64 = 0,
    failure: ?[]const u8 = null,
};

/// The file of the call `call_id` in `spill`, which starts with its first write.
pub fn init(
    arena: std.mem.Allocator,
    spill: tools.Context.Spill,
    call_id: []const u8,
) std.mem.Allocator.Error!OutputFile {
    var name: [Journal.max_safe_name]u8 = undefined;
    const safe = Journal.safeName(&name, call_id);
    return .{ .spill = spill, .name = try arena.print("{s}/{s}", .{ spill.sub_path, safe }) };
}

/// Appends `new` bytes to the spill file for an output of `total` bytes. Opens
/// the file once output exceeds the inline limit (or when `now` is true),
/// seeding it with `all`.
pub fn save(self: *OutputFile, io: std.Io, all: []const u8, new: []const u8, total: u64, now: bool) void {
    if (self.failure != null or self.spill.max_bytes == 0) return;
    // Block cancellation so backgrounding a command neither fails the spill file
    // nor consumes the cancel signal needed to stop the reader task.
    const old_cancel = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old_cancel);
    var bytes = new;
    if (self.file == null and self.bytes > 0) {
        if (new.len == 0) return;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.file = self.spill.dir.openFile(io, self.filePath(&path_buf), .{ .mode = .write_only }) catch |err|
            return self.fail(io, err);
    } else if (self.file == null) {
        if (!now and total <= tools.max_output_bytes) return;
        if (all.len == 0) return;
        self.file = self.create(io) catch |err| return self.fail(io, err);
        bytes = all;
    }
    const kept = bytes[0..@min(bytes.len, self.spill.max_bytes - self.bytes)];
    if (kept.len == 0) return;
    self.file.?.writePositionalAll(io, kept, self.bytes) catch |err| return self.fail(io, err);
    self.bytes += kept.len;
}

/// Deep-copies owned slices into `allocator` so the file outlives the arena
/// that created it.
pub fn dupe(self: OutputFile, allocator: std.mem.Allocator) std.mem.Allocator.Error!OutputFile {
    const spill = try self.spill.dupe(allocator);
    errdefer spill.deinit(allocator);
    const name = try allocator.dupe(u8, self.name);
    errdefer allocator.free(name);
    var out: OutputFile = undefined;
    inline for (comptime std.meta.tags(std.meta.FieldEnum(OutputFile))) |tag| {
        const field_name = @tagName(tag);
        @field(out, field_name) = switch (tag) {
            .spill => spill,
            .name => name,
            .suffix, .file, .bytes, .failure => @field(self, field_name),
        };
    }
    return out;
}

/// Closes any open file handle and frees slices cloned by `dupe`.
pub fn deinit(self: *OutputFile, allocator: std.mem.Allocator, io: std.Io) void {
    self.close(io);
    self.spill.deinit(allocator);
    allocator.free(self.name);
    self.* = undefined;
}

pub fn close(self: *OutputFile, io: std.Io) void {
    if (self.file) |file| file.close(io);
    self.file = null;
}

/// The file for the note of an output of `total` bytes. Null when there is none.
pub fn spilled(self: *const OutputFile, arena: std.mem.Allocator, total: u64) std.mem.Allocator.Error!?Spilled {
    if (self.failure) |err| return .{ .failure = @errorName(err) };
    if (self.bytes == 0) return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sub_name = self.filePath(&path_buf);
    return .{
        .path = try std.Io.Dir.path.join(arena, &.{ self.spill.path, std.Io.Dir.path.basename(sub_name) }),
        .bytes = self.bytes,
        .total = total,
    };
}

fn filePath(self: *const OutputFile, buffer: *[std.fs.max_path_bytes]u8) []const u8 {
    return if (self.suffix == 0)
        std.mem.print(buffer, "{s}.txt", .{self.name}) catch unreachable
    else
        std.mem.print(buffer, "{s}-{d}.txt", .{ self.name, self.suffix }) catch unreachable;
}

fn create(self: *OutputFile, io: std.Io) !std.Io.File {
    _ = try self.spill.dir.createDirPathStatus(io, self.spill.sub_path, Journal.private_dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var attempt: u16 = 0;
    while (attempt < 64) : (attempt += 1) {
        self.suffix = if (attempt == 0) 0 else attempt + 1;
        const sub_name = self.filePath(&path_buf);
        return self.spill.dir.createFile(
            io,
            sub_name,
            .{ .exclusive = true, .permissions = Journal.private_file },
        ) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
    }
    return error.PathAlreadyExists;
}

fn fail(self: *OutputFile, io: std.Io, err: anyerror) void {
    if (self.file) |file| {
        file.close(io);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        // ziglint-ignore: Z026
        self.spill.dir.deleteFile(io, self.filePath(&path_buf)) catch {};
        self.file = null;
    }
    self.failure = err;
}

const testing = std.testing;

test "OutputFile disambiguates ids, skips empty spills and removes partial files on error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spill: tools.Context.Spill = .{ .dir = tmp.dir, .sub_path = "out", .path = "/abs/out" };

    var first: OutputFile = try .init(arena, spill, "call/1");
    defer first.close(testing.io);
    first.save(testing.io, "hello", "hello", 5, true);
    try testing.expectEqualStrings("/abs/out/call_1.txt", (try first.spilled(arena, 5)).?.path);

    var second: OutputFile = try .init(arena, spill, "call:1");
    defer second.close(testing.io);
    second.save(testing.io, "world", "world", 5, true);
    try testing.expectEqualStrings("/abs/out/call_1-2.txt", (try second.spilled(arena, 5)).?.path);

    var reopened: OutputFile = try .init(arena, spill, "call:1");
    defer reopened.close(testing.io);
    reopened.suffix = second.suffix;
    reopened.bytes = second.bytes;
    reopened.save(testing.io, "world again", " again", 11, true);
    const whole = try tmp.dir.readFileAlloc(testing.io, "out/call_1-2.txt", arena, .limited(64));
    try testing.expectEqualStrings("world again", whole);

    var empty: OutputFile = try .init(arena, spill, "empty");
    defer empty.close(testing.io);
    empty.save(testing.io, "", "", 0, true);
    try testing.expectEqual(@as(?Spilled, null), try empty.spilled(arena, 0));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "out/empty.txt", .{}));

    var failing: OutputFile = try .init(arena, spill, "fail");
    defer failing.close(testing.io);
    failing.save(testing.io, "partial", "partial", 7, true);
    try testing.expect(failing.file != null);
    failing.fail(testing.io, error.NoSpaceLeft);
    try testing.expectEqual(@as(?std.Io.File, null), failing.file);
    try testing.expectEqualStrings("NoSpaceLeft", (try failing.spilled(arena, 7)).?.failure.?);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "out/fail.txt", .{}));
}

//! A file that keeps all of a long output, up to a cap.

const std = @import("std");
const tools = @import("../../tools.zig");
const session = @import("../../session.zig");

const OutputFile = @This();

spill: tools.Context.Spill,
/// The path of the file below the directory of `spill`.
name: []const u8,
file: ?std.Io.File = null,
/// The bytes in the file.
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
pub fn init(arena: std.mem.Allocator, spill: tools.Context.Spill, call_id: []const u8) std.mem.Allocator.Error!OutputFile {
    var name: [session.max_safe_name]u8 = undefined;
    const safe = session.safeName(&name, call_id);
    return .{ .spill = spill, .name = try std.fmt.allocPrint(arena, "{s}/{s}.txt", .{ spill.sub_path, safe }) };
}

/// Writes `new`, the newest bytes of an output of `total` bytes. The file
/// starts once the output passes what the text for the model keeps, or
/// when `now` says so. It starts with `all`, which must then hold all of
/// the output.
pub fn save(self: *OutputFile, io: std.Io, all: []const u8, new: []const u8, total: u64, now: bool) void {
    if (self.failure != null) return;
    var bytes = new;
    if (self.file == null) {
        if (!now and total <= tools.max_output_bytes) return;
        self.file = self.create(io) catch |err| return self.fail(io, err);
        bytes = all;
    }
    const kept = bytes[0..@min(bytes.len, self.spill.max_bytes - self.bytes)];
    if (kept.len == 0) return;
    self.file.?.writeStreamingAll(io, kept) catch |err| return self.fail(io, err);
    self.bytes += kept.len;
}

pub fn close(self: *OutputFile, io: std.Io) void {
    if (self.file) |file| file.close(io);
    self.file = null;
}

/// The file for the note of an output of `total` bytes. Null when there is none.
pub fn spilled(self: *const OutputFile, arena: std.mem.Allocator, total: u64) std.mem.Allocator.Error!?Spilled {
    if (self.failure) |err| return .{ .failure = @errorName(err) };
    if (self.bytes == 0) return null;
    return .{
        .path = try std.fs.path.join(arena, &.{ self.spill.path, std.fs.path.basename(self.name) }),
        .bytes = self.bytes,
        .total = total,
    };
}

fn create(self: *OutputFile, io: std.Io) !std.Io.File {
    _ = try self.spill.dir.createDirPathStatus(io, self.spill.sub_path, session.private_dir);
    return self.spill.dir.createFile(io, self.name, .{ .exclusive = true, .permissions = session.private_file });
}

fn fail(self: *OutputFile, io: std.Io, err: anyerror) void {
    if (self.file) |file| {
        file.close(io);
        self.spill.dir.deleteFile(io, self.name) catch {};
        self.file = null;
    }
    self.failure = err;
}

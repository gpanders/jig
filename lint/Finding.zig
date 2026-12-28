const std = @import("std");

const Finding = @This();

code: []const u8,
path: []const u8,
line: usize,
column: ?u32 = null,
message: []const u8,
fixes: []const Fix = &.{},
fix_path: ?[]const u8 = null,
original: ?[]const u8 = null,

pub const Fix = struct {
    start: u32,
    end: u32,
    replacement: []const u8,
};

pub fn format(self: Finding, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{s}: {s}:{d}", .{ self.code, self.path, self.line });
    if (self.column) |column| try writer.print(":{d}", .{column});
    try writer.print(": {s}", .{self.message});
}

pub fn lessThan(_: void, a: Finding, b: Finding) bool {
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => if (a.line != b.line) a.line < b.line else (a.column orelse 0) < (b.column orelse 0),
    };
}

const std = @import("std");

const Finding = @This();

code: []const u8,
path: []const u8,
line: usize,
message: []const u8,

pub fn format(self: Finding, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{s}: {s}:{d}: {s}", .{ self.code, self.path, self.line, self.message });
}

pub fn lessThan(_: void, a: Finding, b: Finding) bool {
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => a.line < b.line,
    };
}

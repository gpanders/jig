const std = @import("std");

const ir = @import("ir.zig");

pub const backend: ir.Backend = .{
    .filename = "protocol.json",
    .write = write,
};

fn write(w: *std.Io.Writer, schema: *const ir.Schema) std.Io.Writer.Error!void {
    try std.json.Stringify.value(schema, .{ .whitespace = .indent_2 }, w);
    try w.writeByte('\n');
}

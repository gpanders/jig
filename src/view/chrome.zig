//! The rows around the prompt: the border above it, the border below it and the
//! footer line.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const testing = std.testing;

/// One row of `─` across the width. While the agent works the row also holds
/// the spinner and a label.
pub const Border = struct {
    spinner: ?*vxfw.Spinner = null,
    label: []const u8 = "",

    pub fn widget(self: *const Border) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Border = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Border, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        _ = ctx;
        return vxfw.Surface.empty(self.widget());
    }
};

/// The last row: `MODEL · CWD` on the left and the interrupt hint on the right.
pub const Footer = struct {
    left: []const u8 = "",
    right: []const u8 = "",

    pub fn widget(self: *const Footer) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Footer = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Footer, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        _ = ctx;
        return vxfw.Surface.empty(self.widget());
    }
};

test "the border is a full row of box drawing with the spinner and label" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var spinner: vxfw.Spinner = .{ .io = testing.io };
    _ = spinner.start();
    const border: Border = .{ .spinner = &spinner, .label = " Working " };
    const surface = try border.widget().draw(.{
        .arena = arena,
        .min = .{ .width = 20, .height = 1 },
        .max = .{ .width = 20, .height = 1 },
        .cell_size = .{},
    });

    try testing.expectEqual(@as(u16, 1), surface.size.height);
    try testing.expectEqualStrings("─", surface.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings(" ", surface.readCell(1, 0).char.grapheme);
    try testing.expectEqualStrings("─", surface.readCell(19, 0).char.grapheme);

    // The spinner sits at column 2 and the label follows it.
    try testing.expectEqual(@as(usize, 2), surface.children.len);
    try testing.expectEqual(@as(u16, 2), @as(u16, @intCast(surface.children[0].origin.col)));
    try testing.expectEqualStrings("⣶", surface.children[0].surface.readCell(0, 0).char.grapheme);
    try testing.expectEqual(@as(u16, 3), @as(u16, @intCast(surface.children[1].origin.col)));
    try testing.expectEqualStrings("W", surface.children[1].surface.readCell(1, 0).char.grapheme);
}

test "a border without a spinner is a plain line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const border: Border = .{};
    const surface = try border.widget().draw(.{
        .arena = arena,
        .min = .{ .width = 5, .height = 1 },
        .max = .{ .width = 5, .height = 1 },
        .cell_size = .{},
    });

    try testing.expectEqual(@as(usize, 0), surface.children.len);
    try testing.expectEqualStrings("─", surface.readCell(1, 0).char.grapheme);
}

test "the footer puts the hint on the right and clips a long left text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const footer: Footer = .{ .left = "fake · /tmp", .right = "esc to interrupt" };
    const surface = try footer.widget().draw(.{
        .arena = arena,
        .min = .{ .width = 30, .height = 1 },
        .max = .{ .width = 30, .height = 1 },
        .cell_size = .{},
    });

    try testing.expectEqual(@as(u16, 1), surface.size.height);
    try testing.expectEqual(@as(usize, 2), surface.children.len);
    try testing.expectEqualStrings("f", surface.children[0].surface.readCell(0, 0).char.grapheme);
    try testing.expectEqual(@as(u16, 14), @as(u16, @intCast(surface.children[1].origin.col)));
    try testing.expectEqualStrings("e", surface.children[1].surface.readCell(0, 0).char.grapheme);

    const narrow: Footer = .{ .left = "a very long model and directory line", .right = "" };
    const clipped = try narrow.widget().draw(.{
        .arena = arena,
        .min = .{ .width = 10, .height = 1 },
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{},
    });
    try testing.expectEqual(@as(usize, 1), clipped.children.len);
    try testing.expectEqual(@as(u16, 10), clipped.children[0].surface.size.width);
}

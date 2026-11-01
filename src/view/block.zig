//! A full-width block that fills its background and insets its child by one row
//! above and below and one cell left and right.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const testing = std.testing;

pub const Block = @This();

style: vaxis.Style = .{},
child: vxfw.Widget,

pub fn widget(self: *const Block) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *const Block = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

pub fn draw(self: *const Block, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
    const inner = width -| 2;
    const child = try self.child.draw(ctx.withConstraints(
        .{ .width = inner, .height = 0 },
        .{ .width = inner, .height = null },
    ));
    const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
    children[0] = .{ .origin = .{ .row = 1, .col = 1 }, .surface = child };
    const surface = try vxfw.Surface.initWithChildren(
        ctx.arena,
        self.widget(),
        .{ .width = width, .height = child.size.height + 2 },
        children,
    );
    @memset(surface.buffer, .{ .style = self.style });
    return surface;
}

test "the block fills the width with its background and insets the child" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const text: vxfw.Text = .{ .text = "hi", .width_basis = .parent };
    const block: Block = .{ .style = .{ .bg = .{ .index = 8 } }, .child = text.widget() };
    const surface = try block.widget().draw(.{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 6, .height = null },
        .cell_size = .{},
    });

    try testing.expectEqual(@as(u16, 6), surface.size.width);
    try testing.expectEqual(@as(u16, 3), surface.size.height);
    for (surface.buffer) |cell| try testing.expectEqual(@as(u8, 8), cell.style.bg.index);
    try testing.expectEqualStrings(" ", surface.readCell(0, 1).char.grapheme);
    // the child is drawn inside the padding
    const child = surface.children[0].surface;
    try testing.expectEqual(@as(u16, 4), child.size.width);
    try testing.expectEqualStrings("h", child.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("i", child.readCell(1, 0).char.grapheme);
}

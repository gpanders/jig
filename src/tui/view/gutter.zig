//! The column at the left of each item of the transcript, where the item
//! shows its mark: the dot of a prompt or a reply, the state of a tool call.
//! Content starts right of it, so every item lines up.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;
const Allocator = std.mem.Allocator;

/// The columns of the gutter.
pub const width = 2;

/// Marker drawn in the gutter on an item's first row.
pub const Mark = struct {
    /// One cell wide.
    glyph: []const u8,
    style: vaxis.Style = .{},
};

pub const Gutter = struct {
    mark: ?Mark = null,
    child: vxfw.Widget,

    pub fn widget(self: *const Gutter) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Gutter = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn draw(self: *const Gutter, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const full = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        if (full <= width) return vxfw.Surface.empty(self.widget());
        const padding = try ctx.arena.create(vxfw.Padding);
        padding.* = .{ .child = self.child, .padding = .{ .left = width } };
        const padded = try padding.widget().draw(ctx);
        if (padded.size.height == 0) return vxfw.Surface.empty(self.widget());
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 2);
        children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = padded });
        if (self.mark) |mark| {
            const cell = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = 1, .height = 1 });
            cell.writeCell(0, 0, .{ .char = .{ .grapheme = mark.glyph, .width = 1 }, .style = mark.style });
            children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = cell });
        }
        return .{ .size = padded.size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }
};

/// `child` right of a gutter with `mark` on its first row.
pub fn gutter(arena: Allocator, mark: ?Mark, child: vxfw.Widget) Allocator.Error!vxfw.Widget {
    const out = try arena.create(Gutter);
    out.* = .{ .mark = mark, .child = child };
    return out.widget();
}

const testing = std.testing;
const cellAt = @import("testing.zig").cellAt;
const view_text = @import("text.zig");

test "a gutter shows its mark on the first row and its child right of it on every row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const body = try view_text.text(arena, &.{.{ .text = "one\ntwo" }}, .{}, true);
    const marked = try gutter(arena, .{ .glyph = "\u{25cf}", .style = .{ .fg = .{ .index = 4 } } }, body);
    const surface = try marked.draw(
        .{ .arena = arena, .min = .{}, .max = .{ .width = 10, .height = null }, .cell_size = .{} },
    );

    try testing.expectEqual(@as(u16, 2), surface.size.height);
    try testing.expectEqualStrings("\u{25cf}", cellAt(surface, 0, 0).?.char.grapheme);
    try testing.expectEqual(vaxis.Color{ .index = 4 }, cellAt(surface, 0, 0).?.style.fg);
    try testing.expect(cellAt(surface, 0, 1) == null);
    try testing.expectEqualStrings("o", cellAt(surface, width, 0).?.char.grapheme);
    try testing.expectEqualStrings("t", cellAt(surface, width, 1).?.char.grapheme);
}

test "a gutter around nothing draws nothing, also its mark" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const column = try arena.create(view_text.Column);
    column.* = .{ .children = &.{} };
    const marked = try gutter(arena, .{ .glyph = "x" }, column.widget());
    const surface = try marked.draw(
        .{ .arena = arena, .min = .{}, .max = .{ .width = 10, .height = null }, .cell_size = .{} },
    );
    try testing.expectEqual(@as(u16, 0), surface.size.height);
}

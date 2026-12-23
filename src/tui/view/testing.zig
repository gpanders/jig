//! Test helpers for drawing widgets to an in-memory screen.

const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");

/// A screen to draw into and read back. Do not move it after `init`.
pub const Fixture = struct {
    screen: vaxis.Screen,
    win: vaxis.Window,

    pub fn init(self: *Fixture, rows: u16, cols: u16) !void {
        self.screen = try vaxis.Screen.init(testing.allocator, .{
            .rows = rows,
            .cols = cols,
            .x_pixel = 0,
            .y_pixel = 0,
        });
        self.win = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = cols,
            .height = rows,
            .screen = &self.screen,
        };
    }

    pub fn deinit(self: *Fixture) void {
        self.screen.deinit(testing.allocator);
        self.* = undefined;
    }

    pub fn row(self: *Fixture, line: u16, arena: std.mem.Allocator) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var col: u16 = 0;
        while (col < self.win.width) : (col += 1) {
            const cell = self.screen.readCell(col, line).?;
            try text.appendSlice(arena, cell.char.grapheme);
        }
        return text.items;
    }

    /// The last visible image whose top left is at a cell.
    pub fn imageAt(self: *const Fixture, col: u16, line: u16) ?vaxis.ImageList.Entry {
        const images = &self.screen.images;
        var i = images.entries.items.len;
        while (i > 0) {
            i -= 1;
            const image = images.entries.items[i];
            if (image.col != col or image.row != line) continue;
            if (images.isVisible(i, self.screen.buf, self.screen.width)) return image;
        }
        return null;
    }

    pub fn style(self: *Fixture, col: u16, line: u16) vaxis.Style {
        return self.screen.readCell(col, line).?.style;
    }
};

/// The cell at a point of a surface tree, from the topmost child that covers it.
pub fn cellAt(surface: vaxis.vxfw.Surface, col: u16, row: u16) ?vaxis.Cell {
    var i = surface.children.len;
    while (i > 0) {
        i -= 1;
        const child = surface.children[i];
        if (row < child.origin.row or col < child.origin.col) {
            continue;
        }
        const r: u16 = @intCast(row - child.origin.row);
        const c: u16 = @intCast(col - child.origin.col);
        if (r >= child.surface.size.height or c >= child.surface.size.width) {
            continue;
        }
        if (cellAt(child.surface, c, r)) |cell| {
            return cell;
        }
    }
    if (surface.buffer.len == 0) {
        return null;
    }
    return surface.readCell(col, row);
}

/// The image whose top left is at a point of a surface tree, from the topmost child that has one.
pub fn imageAt(surface: vaxis.vxfw.Surface, col: i32, row: i32) ?vaxis.ImageList.Entry {
    var i = surface.children.len;
    while (i > 0) {
        i -= 1;
        const child = surface.children[i];
        const c = col - child.origin.col;
        const r = row - child.origin.row;
        if (c < 0 or r < 0 or c >= child.surface.size.width or r >= child.surface.size.height) continue;
        if (imageAt(child.surface, c, r)) |image| return image;
    }
    if (col < 0 or row < 0 or col >= surface.size.width or row >= surface.size.height) return null;
    return surface.imageAt(@intCast(col), @intCast(row));
}

/// The text of `root` and its children, one line for each row.
pub fn surfaceText(arena: std.mem.Allocator, root: vaxis.vxfw.Surface) ![]u8 {
    var grid = try arena.alloc([]const u8, @as(usize, root.size.width) * root.size.height);
    @memset(grid, " ");
    const Node = struct { surf: vaxis.vxfw.Surface, row: u16, col: u16 };
    var stack: std.ArrayList(Node) = .empty;
    try stack.append(arena, .{ .surf = root, .row = 0, .col = 0 });
    while (stack.items.len > 0) {
        const node = stack.orderedRemove(0);
        for (node.surf.buffer, 0..) |cell, idx| {
            const w: usize = @max(node.surf.size.width, 1);
            const r = node.row + @as(u16, @intCast(idx / w));
            const c = node.col + @as(u16, @intCast(idx % w));
            if (r < root.size.height and c < root.size.width and cell.char.grapheme.len > 0) {
                grid[@as(usize, r) * root.size.width + c] = cell.char.grapheme;
            }
        }
        for (node.surf.children) |child| {
            try stack.append(arena, .{
                .surf = child.surface,
                .row = node.row + @as(u16, @intCast(child.origin.row)),
                .col = node.col + @as(u16, @intCast(child.origin.col)),
            });
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (0..root.size.height) |r| {
        if (r > 0) try out.append(arena, '\n');
        for (0..root.size.width) |c| {
            try out.appendSlice(arena, grid[r * root.size.width + c]);
        }
    }
    return out.items;
}

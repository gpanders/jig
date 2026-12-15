//! A PNG image that the terminal draws over cells with the kitty graphics
//! protocol.

const std = @import("std");
const vaxis = @import("vaxis");
const images = @import("../images.zig");

const vxfw = vaxis.vxfw;
const kitty = vaxis.graphics.kitty;
const placeholder_char = std.fmt.comptimePrint("{u}", .{kitty.placeholder});

/// The most columns a picture covers.
pub const max_cols = 100;

/// The most rows a picture covers.
pub const max_rows = 36;

/// The cell size when the terminal does not report one.
const default_cell: vxfw.Size = .{ .width = 10, .height = 20 };

/// The cells that `picture` covers, for cells of `cell` pixels. A picture
/// fits within `columns`, `max_cols`, and `max_rows` while keeping its aspect
/// ratio, and scales up to the cell pixel density on HiDPI terminals.
pub fn fit(picture: images.Picture, cell_in: vxfw.Size, columns: u16) vxfw.Size {
    const cell = if (cell_in.width == 0 or cell_in.height == 0) default_cell else cell_in;
    const natural_cols = @as(f64, @floatFromInt(picture.width)) / @as(f64, @floatFromInt(cell.width));
    const natural_rows = @as(f64, @floatFromInt(picture.height)) / @as(f64, @floatFromInt(cell.height));
    const dpi_scale = @max(1.0, @as(f64, @floatFromInt(cell.height)) / @as(f64, @floatFromInt(default_cell.height)));
    const limit_cols = @max(@min(columns, max_cols), 1);
    const scale = @min(dpi_scale, @as(f64, @floatFromInt(limit_cols)) / natural_cols, max_rows / natural_rows);
    const cols: u16 = @intFromFloat(@max(1.0, @ceil(natural_cols * scale)));
    const rows: u16 = @intFromFloat(@max(1.0, @ceil(natural_rows * scale)));
    return .{ .width = @min(cols, limit_cols), .height = rows };
}

pub const Picture = struct {
    picture: images.Picture,
    placeholder: bool = false,

    pub fn widget(self: *const Picture) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Picture = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    /// Places one slice of the image on each row, or Unicode placeholder cells
    /// when `placeholder` is set, so scrolling and overlays clip cleanly.
    fn draw(self: *const Picture, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        if (width == 0) return vxfw.Surface.empty(self.widget());
        const size = fit(self.picture, ctx.cell_size, width);
        const surface = try vxfw.Surface.init(ctx.arena, self.widget(), size);
        if (self.placeholder and
            size.width <= kitty.placeholder_diacritics.len and
            size.height <= kitty.placeholder_diacritics.len)
        {
            const anchor: vaxis.Image.Placement = .{
                .img_id = self.picture.id,
                .options = .{
                    .placeholder = true,
                    .size = .{ .rows = size.height, .cols = size.width },
                },
            };
            const vid = anchor.virtualId();
            const style: vaxis.Style = .{
                .fg = .{ .rgb = .{
                    @truncate(self.picture.id >> 16),
                    @truncate(self.picture.id >> 8),
                    @truncate(self.picture.id),
                } },
                .ul = .{ .rgb = .{
                    @truncate(vid >> 16),
                    @truncate(vid >> 8),
                    @truncate(vid),
                } },
            };
            for (0..size.height) |row| {
                for (0..size.width) |col| {
                    var placement = anchor;
                    placement.placeholder = .{ .row = @intCast(row), .col = @intCast(col) };
                    surface.buffer[row * size.width + col] = .{
                        .char = .{ .grapheme = placeholder_char, .width = 1 },
                        .style = style,
                        .image = placement,
                    };
                }
            }
            return surface;
        }
        const height: u32 = self.picture.height;
        for (0..size.height) |row| {
            const top: u16 = @intCast(row * height / size.height);
            const bottom: u16 = @intCast((row + 1) * height / size.height);
            surface.buffer[row * size.width].image = .{
                .img_id = self.picture.id,
                .options = .{
                    .clip_region = .{ .x = 0, .y = top, .width = self.picture.width, .height = bottom - top },
                    .size = .{ .rows = 1, .cols = size.width },
                },
            };
        }
        return surface;
    }
};

const testing = std.testing;

test "a picture keeps its size when it fits, and shrinks to the width or the row limit" {
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const cases = [_]struct { u16, u16, vxfw.Size, vxfw.Size }{
        .{ 200, 100, cell, .{ .width = 20, .height = 5 } },
        .{ 1000, 100, cell, .{ .width = 40, .height = 2 } },
        .{ 100, 2000, cell, .{ .width = 4, .height = 36 } },
        .{ 2, 3, cell, .{ .width = 1, .height = 1 } },
        .{ 200, 100, .{}, .{ .width = 20, .height = 5 } },
    };
    for (cases) |case| {
        const picture: images.Picture = .{ .id = 1, .width = case[0], .height = case[1] };
        try testing.expectEqual(case[3], fit(picture, case[2], 40));
    }

    const retina_cell: vxfw.Size = .{ .width = 18, .height = 40 };
    const screenshot: images.Picture = .{ .id = 2, .width = 1080, .height = 600 };
    try testing.expectEqual(vxfw.Size{ .width = 80, .height = 20 }, fit(screenshot, retina_cell, 80));
    try testing.expectEqual(vxfw.Size{ .width = 100, .height = 25 }, fit(screenshot, retina_cell, 200));
    const tiny: images.Picture = .{ .id = 3, .width = 2, .height = 3 };
    try testing.expectEqual(vxfw.Size{ .width = 1, .height = 1 }, fit(tiny, retina_cell, 200));
}

test "each row of a picture shows its own slice of the image" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const picture: Picture = .{ .picture = .{ .id = 4, .width = 200, .height = 100 } };
    const surface = try picture.widget().draw(.{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try testing.expectEqual(vxfw.Size{ .width = 20, .height = 5 }, surface.size);
    for (0..5) |row| {
        const placement = surface.buffer[row * 20].image.?;
        try testing.expectEqual(4, placement.img_id);
        try testing.expectEqual(@as(?u16, @intCast(row * 20)), placement.options.clip_region.?.y);
        try testing.expectEqual(@as(?u16, 20), placement.options.clip_region.?.height);
        try testing.expectEqual(@as(?u16, 1), placement.options.size.?.rows);
        try testing.expectEqual(@as(?u16, 20), placement.options.size.?.cols);
        try testing.expectEqual(null, surface.buffer[row * 20 + 1].image);
    }
}

test "picture renders Unicode placeholder cells when placeholder mode is enabled" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const id: u32 = images.first_base + 1;
    const picture: Picture = .{ .picture = .{ .id = id, .width = 40, .height = 40 }, .placeholder = true };
    const surface = try picture.widget().draw(.{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try testing.expectEqual(vxfw.Size{ .width = 4, .height = 2 }, surface.size);
    const cell = surface.buffer[1 * 4 + 3];
    const placement = cell.image.?;
    try testing.expectEqual(id, placement.img_id);
    try testing.expect(placement.options.placeholder);
    try testing.expectEqual(@as(u16, 1), placement.placeholder.?.row);
    try testing.expectEqual(@as(u16, 3), placement.placeholder.?.col);
    try testing.expectEqualStrings(placeholder_char, cell.char.grapheme);
}

//! The border of a popup.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_icons = @import("../icons.zig");
const ui_spinner = @import("../spinner.zig");
const surfaceText = @import("testing.zig").surfaceText;
const themes = @import("theme.zig");
const Theme = themes.Theme;

/// Draws a border around the edge of `surface`, with a line across it at each row in `dividers`.
/// `dividers` is in ascending order. The border is images when `icons` can draw them and the
/// background color is available. Otherwise it is text.
pub fn draw(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    icons: ?*tui_icons.Icons,
    dividers: []const u16,
) Allocator.Error!void {
    std.debug.assert(surface.size.width >= 2);
    std.debug.assert(surface.size.height >= 2);
    if (icons) |cache| {
        if (try drawImages(ctx, surface, theme, palette, cache, dividers)) return;
    }
    drawText(surface, theme.border, dividers);
}

const Place = struct {
    part: tui_icons.BorderPart,
    row: u16,
    col: u16,
    rows: u16 = 1,
    cols: u16 = 1,
};

fn drawImages(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    icons: *tui_icons.Icons,
    dividers: []const u16,
) Allocator.Error!bool {
    const normal = theme.role(.normal);
    const fill = if (normal.bg != .default)
        tui_icons.colorToRgb(normal.bg, palette)
    else
        palette.bg orelse return false;
    const line = tui_icons.colorToRgb(tui_icons.styleForeground(theme.border, palette), palette);
    const right = surface.size.width - 1;
    const bottom = surface.size.height - 1;

    var places: std.ArrayList(Place) = .empty;
    try places.appendSlice(ctx.arena, &.{
        .{ .part = .top_left, .row = 0, .col = 0 },
        .{ .part = .top_right, .row = 0, .col = right },
        .{ .part = .bottom_left, .row = bottom, .col = 0 },
        .{ .part = .bottom_right, .row = bottom, .col = right },
    });
    if (right > 1) try places.appendSlice(ctx.arena, &.{
        .{ .part = .top, .row = 0, .col = 1, .cols = right - 1 },
        .{ .part = .bottom, .row = bottom, .col = 1, .cols = right - 1 },
    });
    var row: u16 = 1;
    for (dividers) |divider| {
        try appendSides(ctx.arena, &places, row, divider, right);
        try places.appendSlice(ctx.arena, &.{
            .{ .part = .divider_left, .row = divider, .col = 0 },
            .{ .part = .divider_right, .row = divider, .col = right },
        });
        if (right > 1) {
            try places.append(ctx.arena, .{ .part = .divider, .row = divider, .col = 1, .cols = right - 1 });
        }
        row = divider + 1;
    }
    try appendSides(ctx.arena, &places, row, bottom, right);

    for (places.items) |place| {
        const icon = try icons.resolveBorder(place.part, line, fill, ctx.cell_size) orelse return false;
        surface.writeCell(place.col, place.row, .{
            .char = .{ .grapheme = " ", .width = 1 },
            .image = .{ .img_id = icon.id, .options = .{
                .z_index = 1,
                .scale = .fill,
                .size = .{ .rows = place.rows, .cols = place.cols },
            } },
        });
    }
    return true;
}

fn appendSides(arena: Allocator, places: *std.ArrayList(Place), row: u16, end: u16, right: u16) Allocator.Error!void {
    if (end <= row) return;
    try places.appendSlice(arena, &.{
        .{ .part = .left, .row = row, .col = 0, .rows = end - row },
        .{ .part = .right, .row = row, .col = right, .rows = end - row },
    });
}

fn drawText(surface: *vxfw.Surface, style: vaxis.Style, dividers: []const u16) void {
    const bottom = surface.size.height - 1;
    drawRow(surface, 0, .{ "╭", "─", "╮" }, style);
    for (1..bottom) |row| {
        surface.writeCell(0, @intCast(row), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = style });
        surface.writeCell(surface.size.width - 1, @intCast(row), .{
            .char = .{ .grapheme = "│", .width = 1 },
            .style = style,
        });
    }
    for (dividers) |row| drawRow(surface, row, .{ "├", "─", "┤" }, style);
    drawRow(surface, bottom, .{ "╰", "─", "╯" }, style);
}

fn drawRow(surface: *vxfw.Surface, row: u16, parts: [3][]const u8, style: vaxis.Style) void {
    const right = surface.size.width - 1;
    surface.writeCell(0, row, .{ .char = .{ .grapheme = parts[0], .width = 1 }, .style = style });
    for (1..right) |col| {
        surface.writeCell(@intCast(col), row, .{ .char = .{ .grapheme = parts[1], .width = 1 }, .style = style });
    }
    surface.writeCell(right, row, .{ .char = .{ .grapheme = parts[2], .width = 1 }, .style = style });
}

const testing = std.testing;

fn testContext(arena: Allocator) vxfw.DrawContext {
    vxfw.DrawContext.init(.wcwidth);
    return .{ .arena = arena, .min = .{}, .max = .{}, .cell_size = .{ .width = 10, .height = 20 } };
}

fn testBox(arena: Allocator) !vxfw.Surface {
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const surface = try vxfw.Surface.init(arena, owner, .{ .width = 6, .height = 6 });
    @memset(surface.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
    return surface;
}

test "images cover each edge cell of a box and its dividers once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    var box = try testBox(arena_state.allocator());
    const palette: ui_spinner.Palette = .{ .bg = .{ 1, 2, 3 } };
    try draw(testContext(arena_state.allocator()), &box, &themes.default, &palette, &icons, &.{2});

    var covered: [6][6]u8 = @splat(@splat(0));
    for (0..6) |row| for (0..6) |col| {
        const image = box.readCell(@intCast(col), @intCast(row)).image orelse continue;
        const size = image.options.size.?;
        for (row..row + size.rows.?) |r| for (col..col + size.cols.?) |c| {
            covered[r][c] += 1;
        };
    };
    try testing.expectEqual([6][6]u8{
        .{ 1, 1, 1, 1, 1, 1 },
        .{ 1, 0, 0, 0, 0, 1 },
        .{ 1, 1, 1, 1, 1, 1 },
        .{ 1, 0, 0, 0, 0, 1 },
        .{ 1, 0, 0, 0, 0, 1 },
        .{ 1, 1, 1, 1, 1, 1 },
    }, covered);
}

test "a border is text without icons or a background color" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const palettes = [_]ui_spinner.Palette{ .{ .bg = .{ 1, 2, 3 } }, .{} };
    for (palettes, [_]?*tui_icons.Icons{ null, &icons }) |palette, cache| {
        var box = try testBox(arena);
        try draw(testContext(arena), &box, &themes.default, &palette, cache, &.{2});
        try testing.expectEqualStrings(
            \\╭────╮
            \\│    │
            \\├────┤
            \\│    │
            \\│    │
            \\╰────╯
        , std.mem.trimEnd(u8, try surfaceText(arena, box), "\n"));
    }
}

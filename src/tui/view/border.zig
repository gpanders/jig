//! Popup borders.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_icons = @import("../icons.zig");
const surfaceText = @import("testing.zig").surfaceText;
const themes = @import("theme.zig");
const Theme = themes.Theme;

/// Draws a border around `surface`, with a horizontal divider at each row in `dividers`.
/// `dividers` holds strictly ascending row indices in `1..surface.size.height - 1`.
/// Uses image borders when `icons` is enabled and a background color is available.
/// Otherwise draws box-drawing characters.
pub fn draw(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    theme: *const Theme,
    palette: *const vaxis.Palette,
    icons: ?*tui_icons.Icons,
    dividers: []const u16,
) Allocator.Error!void {
    std.debug.assert(surface.size.width >= 2);
    std.debug.assert(surface.size.height >= 2);
    const bottom = surface.size.height - 1;
    var min_row: u16 = 1;
    for (dividers) |divider| {
        std.debug.assert(divider >= min_row);
        std.debug.assert(divider < bottom);
        min_row = divider + 1;
    }
    if (icons) |cache| {
        if (try drawImages(ctx, surface, theme, palette, cache, dividers)) return;
    }
    drawText(surface, theme.border, dividers);
}

/// Sets the popup's background color on non-transparent cells in `surface`
/// and its children that use the default background.
pub fn fillBackground(surface: vxfw.Surface, theme: *const Theme, palette: *const vaxis.Palette) void {
    const color = background(theme, palette) orelse return;
    setBackground(surface, .{ .rgb = color });
}

fn setBackground(surface: vxfw.Surface, color: vaxis.Color) void {
    for (surface.buffer) |*cell| {
        if (!cell.transparent and cell.style.bg == .default) cell.style.bg = color;
    }
    for (surface.children) |child| setBackground(child.surface, color);
}

fn background(theme: *const Theme, palette: *const vaxis.Palette) ?[3]u8 {
    const normal = theme.role(.normal);
    return if (normal.bg != .default) tui_icons.colorToRgb(normal.bg, palette) else palette.bg;
}

fn drawImages(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    theme: *const Theme,
    palette: *const vaxis.Palette,
    icons: *tui_icons.Icons,
    dividers: []const u16,
) Allocator.Error!bool {
    if (!icons.enabled) return false;
    const fill = background(theme, palette) orelse return false;
    const line = tui_icons.colorToRgb(tui_icons.styleForeground(theme.border, palette), palette);
    const right = surface.size.width - 1;
    const bottom = surface.size.height - 1;

    surface.transparent = true;
    try writePart(ctx, surface, icons, .top_left, line, fill, 0, 0, 1, 1);
    try writePart(ctx, surface, icons, .top_right, line, fill, 0, right, 1, 1);
    try writePart(ctx, surface, icons, .bottom_left, line, fill, bottom, 0, 1, 1);
    try writePart(ctx, surface, icons, .bottom_right, line, fill, bottom, right, 1, 1);
    if (right > 1) {
        try writePart(ctx, surface, icons, .top, line, fill, 0, 1, 1, right - 1);
        try writePart(ctx, surface, icons, .bottom, line, fill, bottom, 1, 1, right - 1);
    }

    var row: u16 = 1;
    for (dividers) |divider| {
        if (divider > row) {
            try writePart(ctx, surface, icons, .left, line, fill, row, 0, divider - row, 1);
            try writePart(ctx, surface, icons, .right, line, fill, row, right, divider - row, 1);
        }
        try writePart(ctx, surface, icons, .divider_left, line, fill, divider, 0, 1, 1);
        try writePart(ctx, surface, icons, .divider_right, line, fill, divider, right, 1, 1);
        if (right > 1) {
            try writePart(ctx, surface, icons, .divider, line, fill, divider, 1, 1, right - 1);
        }
        row = divider + 1;
    }
    if (bottom > row) {
        try writePart(ctx, surface, icons, .left, line, fill, row, 0, bottom - row, 1);
        try writePart(ctx, surface, icons, .right, line, fill, row, right, bottom - row, 1);
    }
    return true;
}

fn writePart(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    icons: *tui_icons.Icons,
    part: tui_icons.BorderPart,
    line: [3]u8,
    fill: [3]u8,
    row: u16,
    col: u16,
    rows: u16,
    cols: u16,
) Allocator.Error!void {
    const icon = (try icons.resolveBorder(part, line, fill, ctx.cell_size)) orelse unreachable;
    if (part != .divider) {
        for (row..row + rows) |r| {
            @memset(surface.buffer[r * surface.size.width + col ..][0..cols], .{ .transparent = true });
        }
    }
    var image = icon.image(col, row);
    image.rows = rows;
    image.cols = cols;
    try surface.addImage(ctx.arena, image);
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
    return .{ .arena = arena, .min = .{}, .max = .{}, .now = .zero, .cell_size = .{ .width = 10, .height = 20 } };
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
    const palette: vaxis.Palette = .{ .bg = .{ 1, 2, 3 } };
    try draw(testContext(arena_state.allocator()), &box, &themes.default, &palette, &icons, &.{2});

    var covered: [6][6]u8 = @splat(@splat(0));
    for (box.images.items) |image| {
        for (0..image.rows) |r| for (0..image.cols) |c| {
            covered[@as(usize, @intCast(image.row)) + r][@as(usize, @intCast(image.col)) + c] += 1;
        };
    }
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
    var disabled: tui_icons.Icons = .init(testing.allocator);
    defer disabled.deinit();
    disabled.enabled = false;
    const palettes = [_]vaxis.Palette{ .{ .bg = .{ 1, 2, 3 } }, .{}, .{ .bg = .{ 1, 2, 3 } } };
    for (palettes, [_]?*tui_icons.Icons{ null, &icons, &disabled }) |palette, cache| {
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

test "images cover a minimum 2x2 box and multiple dividers cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const palette: vaxis.Palette = .{ .bg = .{ 1, 2, 3 } };

    var small = try vxfw.Surface.init(arena, owner, .{ .width = 2, .height = 2 });
    @memset(small.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
    try draw(testContext(arena), &small, &themes.default, &palette, &icons, &.{});
    try testing.expectEqual(4, small.images.items.len);

    var box = try testBox(arena);
    try draw(testContext(arena), &box, &themes.default, &palette, &icons, &.{ 1, 3 });
    var covered: [6][6]u8 = @splat(@splat(0));
    for (box.images.items) |image| {
        for (0..image.rows) |r| for (0..image.cols) |c| {
            covered[@as(usize, @intCast(image.row)) + r][@as(usize, @intCast(image.col)) + c] += 1;
        };
    }
    try testing.expectEqual([6][6]u8{
        .{ 1, 1, 1, 1, 1, 1 },
        .{ 1, 1, 1, 1, 1, 1 },
        .{ 1, 0, 0, 0, 0, 1 },
        .{ 1, 1, 1, 1, 1, 1 },
        .{ 1, 0, 0, 0, 0, 1 },
        .{ 1, 1, 1, 1, 1, 1 },
    }, covered);
}

test "the background fills a popup with many rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const widget = (try testBox(arena)).widget;
    var rows: [100]vxfw.SubSurface = undefined;
    for (&rows, 0..) |*row, index| row.* = .{
        .origin = .{ .row = @intCast(index), .col = 0 },
        .surface = try .init(arena, widget, .{ .width = 1, .height = 1 }),
    };
    const popup: vxfw.Surface = .{
        .size = .{ .width = 1, .height = rows.len },
        .widget = widget,
        .buffer = &.{},
        .children = &rows,
    };
    fillBackground(popup, &themes.default, &.{ .bg = .{ 1, 2, 3 } });
    for (rows) |row| {
        try testing.expectEqual(vaxis.Color{ .rgb = .{ 1, 2, 3 } }, row.surface.buffer[0].style.bg);
    }
}

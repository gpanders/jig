//! Popup borders.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_icons = @import("../icons.zig");
const ui_spinner = @import("../spinner.zig");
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
    palette: *const ui_spinner.Palette,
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

fn drawImages(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    icons: *tui_icons.Icons,
    dividers: []const u16,
) Allocator.Error!bool {
    if (!icons.enabled) return false;
    const normal = theme.role(.normal);
    const fill = if (normal.bg != .default)
        tui_icons.colorToRgb(normal.bg, palette)
    else
        palette.bg orelse return false;
    const line = tui_icons.colorToRgb(tui_icons.styleForeground(theme.border, palette), palette);
    const right = surface.size.width - 1;
    const bottom = surface.size.height - 1;

    try writePart(surface, icons, .top_left, line, fill, ctx.cell_size, 0, 0, 1, 1);
    try writePart(surface, icons, .top_right, line, fill, ctx.cell_size, 0, right, 1, 1);
    try writePart(surface, icons, .bottom_left, line, fill, ctx.cell_size, bottom, 0, 1, 1);
    try writePart(surface, icons, .bottom_right, line, fill, ctx.cell_size, bottom, right, 1, 1);
    if (right > 1) {
        try writePart(surface, icons, .top, line, fill, ctx.cell_size, 0, 1, 1, right - 1);
        try writePart(surface, icons, .bottom, line, fill, ctx.cell_size, bottom, 1, 1, right - 1);
    }

    var row: u16 = 1;
    for (dividers) |divider| {
        if (divider > row) {
            try writePart(surface, icons, .left, line, fill, ctx.cell_size, row, 0, divider - row, 1);
            try writePart(surface, icons, .right, line, fill, ctx.cell_size, row, right, divider - row, 1);
        }
        try writePart(surface, icons, .divider_left, line, fill, ctx.cell_size, divider, 0, 1, 1);
        try writePart(surface, icons, .divider_right, line, fill, ctx.cell_size, divider, right, 1, 1);
        if (right > 1) {
            try writePart(surface, icons, .divider, line, fill, ctx.cell_size, divider, 1, 1, right - 1);
        }
        row = divider + 1;
    }
    if (bottom > row) {
        try writePart(surface, icons, .left, line, fill, ctx.cell_size, row, 0, bottom - row, 1);
        try writePart(surface, icons, .right, line, fill, ctx.cell_size, row, right, bottom - row, 1);
    }
    return true;
}

fn writePart(
    surface: *vxfw.Surface,
    icons: *tui_icons.Icons,
    part: tui_icons.BorderPart,
    line: [3]u8,
    fill: [3]u8,
    cell_size: vxfw.Size,
    row: u16,
    col: u16,
    rows: u16,
    cols: u16,
) Allocator.Error!void {
    const icon = (try icons.resolveBorder(part, line, fill, cell_size)) orelse unreachable;
    surface.writeCell(col, row, .{
        .char = .{ .grapheme = " ", .width = 1 },
        .image = .{ .img_id = icon.id, .options = .{
            .z_index = 1,
            .scale = .fill,
            .size = .{ .rows = rows, .cols = cols },
        } },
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
    var disabled: tui_icons.Icons = .init(testing.allocator);
    defer disabled.deinit();
    disabled.enabled = false;
    const palettes = [_]ui_spinner.Palette{ .{ .bg = .{ 1, 2, 3 } }, .{}, .{ .bg = .{ 1, 2, 3 } } };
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
    const palette: ui_spinner.Palette = .{ .bg = .{ 1, 2, 3 } };

    var small = try vxfw.Surface.init(arena, owner, .{ .width = 2, .height = 2 });
    @memset(small.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
    try draw(testContext(arena), &small, &themes.default, &palette, &icons, &.{});
    for (0..2) |r| for (0..2) |c| {
        try testing.expect(small.readCell(@intCast(c), @intCast(r)).image != null);
    };

    var box = try testBox(arena);
    try draw(testContext(arena), &box, &themes.default, &palette, &icons, &.{ 1, 3 });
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
        .{ 1, 1, 1, 1, 1, 1 },
        .{ 1, 0, 0, 0, 0, 1 },
        .{ 1, 1, 1, 1, 1, 1 },
        .{ 1, 0, 0, 0, 0, 1 },
        .{ 1, 1, 1, 1, 1, 1 },
    }, covered);
}

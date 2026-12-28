//! The column at the left of each item of the transcript, where the item
//! shows its mark: the dot of a prompt or a reply, the state of a tool call.
//! Content starts right of it, so every item lines up.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_icons = @import("../icons.zig");
const cellAt = @import("testing.zig").cellAt;
const view_text = @import("text.zig");

/// The columns of the gutter.
pub const width = 2;

/// Marker drawn in the gutter on an item's first row.
pub const Mark = struct {
    /// One cell wide.
    glyph: []const u8,
    style: vaxis.Style = .{},
    /// Optional named vector icon overriding `glyph` when the terminal supports
    /// kitty graphics and the icon resolves.
    icon: ?[]const u8 = null,
    /// Column width for `icon` (defaults to the 2-column gutter width).
    icon_cols: u16 = tui_icons.icon_cols,
    /// Optional vector spinner cadence and timestamp overriding `glyph`.
    spinner: ?struct { interval_ms: u16, now_ms: i64 } = null,
};

pub const Gutter = struct {
    mark: ?Mark = null,
    child: vxfw.Widget,
    repeat: bool = false,
    icons: ?*tui_icons.Icons,
    palette: *const vaxis.Palette,

    pub fn widget(self: *const Gutter) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const Gutter = @ptrCast(@alignCast(ptr));
        const full = ctx.max.width orelse return .{};
        if (full <= width) return .{};
        const padding: vxfw.Padding = .{ .child = self.child, .padding = .{ .left = width } };
        const padded = try padding.measure(ctx);
        if (padded.height == 0) return .{};
        return padded;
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
            if (!self.repeat) if (self.icons) |cache| {
                const color = tui_icons.styleForeground(mark.style, self.palette);
                const placed: ?tui_icons.Placement = if (mark.spinner) |spin|
                    try cache.resolveSpinner(spin.interval_ms, spin.now_ms, color, self.palette, ctx.cell_size)
                else if (mark.icon) |icon_name|
                    try cache.resolveCols(icon_name, mark.icon_cols, color, self.palette, ctx.cell_size)
                else
                    null;
                if (placed) |icon| {
                    const icon_surf = try tui_icons.iconSurface(ctx.arena, self.widget(), icon, mark.style);
                    children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = icon_surf });
                    return .{
                        .size = padded.size,
                        .widget = self.widget(),
                        .buffer = &.{},
                        .children = children.items,
                    };
                }
            };
            const rows: u16 = if (self.repeat) padded.size.height else 1;
            const cell = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = 1, .height = rows });
            for (0..rows) |row| {
                cell.writeCell(
                    0,
                    @intCast(row),
                    .{ .char = .{ .grapheme = mark.glyph, .width = 1 }, .style = mark.style },
                );
            }
            children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = cell });
        }
        return .{ .size = padded.size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }
};

/// `child` right of a gutter with `mark` on its first row.
pub fn gutter(arena: Allocator, mark: ?Mark, child: vxfw.Widget) Allocator.Error!vxfw.Widget {
    return gutterStyled(arena, mark, child, null, &.{});
}

/// `child` right of a gutter with `mark` on its first row and optional vector icon support.
pub fn gutterStyled(
    arena: Allocator,
    mark: ?Mark,
    child: vxfw.Widget,
    icons: ?*tui_icons.Icons,
    palette: *const vaxis.Palette,
) Allocator.Error!vxfw.Widget {
    const out = try arena.create(Gutter);
    out.* = .{ .mark = mark, .child = child, .icons = icons, .palette = palette };
    return out.widget();
}

/// `child` right of a gutter with `mark` repeated on every row.
pub fn gutterBar(arena: Allocator, mark: ?Mark, child: vxfw.Widget) Allocator.Error!vxfw.Widget {
    const out = try arena.create(Gutter);
    out.* = .{ .mark = mark, .child = child, .repeat = true, .icons = null, .palette = &.{} };
    return out.widget();
}

/// Whether `glyph` is a vertical bar that should span every row of an item.
pub fn isBar(glyph: []const u8) bool {
    const bars = [_][]const u8{
        "|",
        "\u{2502}",
        "\u{2503}",
        "\u{2506}",
        "\u{2507}",
        "\u{250a}",
        "\u{250b}",
        "\u{2551}",
        "\u{258e}",
        "\u{258d}",
        "\u{258c}",
        "\u{258f}",
        "\u{2595}",
    };
    for (bars) |bar| {
        if (std.mem.eql(u8, glyph, bar)) return true;
    }
    return false;
}

const testing = std.testing;

test "a gutter shows its mark on the first row and its child right of it on every row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const body = try view_text.text(arena, &.{.{ .text = "one\ntwo" }}, .{}, true);
    const marked = try gutter(arena, .{ .glyph = "\u{25cf}", .style = .{ .fg = .{ .index = 4 } } }, body);
    const surface = try marked.draw(
        .{ .arena = arena, .min = .{}, .max = .{ .width = 10, .height = null }, .now = .zero, .cell_size = .{} },
    );

    try testing.expectEqual(@as(u16, 2), surface.size.height);
    try testing.expectEqualStrings("\u{25cf}", cellAt(surface, 0, 0).?.char.grapheme);
    try testing.expectEqual(vaxis.Color{ .index = 4 }, cellAt(surface, 0, 0).?.style.fg);
    try testing.expect(cellAt(surface, 0, 1) == null);
    try testing.expectEqualStrings("o", cellAt(surface, width, 0).?.char.grapheme);
    try testing.expectEqualStrings("t", cellAt(surface, width, 1).?.char.grapheme);
}

test "a gutter around nothing draws nothing, also its mark" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const column = try arena.create(view_text.Column);
    column.* = .{ .children = &.{} };
    const marked = try gutter(arena, .{ .glyph = "x" }, column.widget());
    const surface = try marked.draw(
        .{ .arena = arena, .min = .{}, .max = .{ .width = 10, .height = null }, .now = .zero, .cell_size = .{} },
    );
    try testing.expectEqual(@as(u16, 0), surface.size.height);
}

test "a repeating bar gutter draws its mark on every row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const body = try view_text.text(arena, &.{.{ .text = "one\ntwo\nthree" }}, .{}, true);
    const bar: Mark = .{ .glyph = "\u{2503}", .style = .{ .fg = .{ .index = 3 } } };
    try testing.expect(isBar(bar.glyph));
    try testing.expect(!isBar("\u{25b6}"));
    try testing.expect(!isBar(">"));

    const marked = try gutterBar(arena, bar, body);
    const surface = try marked.draw(
        .{ .arena = arena, .min = .{}, .max = .{ .width = 10, .height = null }, .now = .zero, .cell_size = .{} },
    );

    try testing.expectEqual(@as(u16, 3), surface.size.height);
    for (0..3) |row| {
        const cell = cellAt(surface, 0, @intCast(row)).?;
        try testing.expectEqualStrings("\u{2503}", cell.char.grapheme);
        try testing.expectEqual(vaxis.Color{ .index = 3 }, cell.style.fg);
    }
    try testing.expectEqualStrings("o", cellAt(surface, width, 0).?.char.grapheme);
    try testing.expectEqualStrings("t", cellAt(surface, width, 1).?.char.grapheme);
    try testing.expectEqualStrings("t", cellAt(surface, width, 2).?.char.grapheme);
}

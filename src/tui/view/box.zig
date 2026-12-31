//! Shared rounded-box, scrollbar, header-truncation, and diff-tint helpers.

const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const content = @import("../../protocol/content.zig");
const Block = content.Block;
const tui_icons = @import("../icons.zig");
const transcripts = @import("../transcript.zig");
const CopyButton = @import("copy_button.zig");
const mouse_view = @import("mouse.zig");
const selections = @import("selection.zig");
const view_text = @import("text.zig");
const themes = @import("theme.zig");
const Theme = themes.Theme;

/// Columns between a box body and its right border, reserved for copy icons.
pub const strip_columns = CopyButton.icon_cols + 1;

/// Total horizontal columns occupied by box borders, left padding, and copy strip.
pub const columns = 3 + strip_columns;

/// Maximum box height leaving room for a header row and transcript separator.
pub const max_height: u16 = std.math.maxInt(u16) - 2;

const decoration_tag: u8 = 0;

/// Non-interactive widget tag attached to decorative border and strip surfaces.
pub const decoration: vxfw.Widget = .{ .userdata = @constCast(&decoration_tag), .drawFn = drawNothing };

fn drawNothing(_: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    return .{ .size = .{}, .widget = decoration, .buffer = &.{}, .children = &.{} };
}

/// Builds a single-row border surface of `width` using `parts` for left, fill, and right glyphs.
pub fn line(
    arena: std.mem.Allocator,
    width: u16,
    parts: [3][]const u8,
    style: vaxis.Style,
) std.mem.Allocator.Error!vxfw.Surface {
    const surface = try vxfw.Surface.init(arena, decoration, .{ .width = width, .height = 1 });
    for (surface.buffer, 0..) |*cell, col| {
        const part = if (col == 0) parts[0] else if (col == width - 1) parts[2] else parts[1];
        cell.* = .{ .char = .{ .grapheme = part, .width = 1 }, .style = style };
    }
    return surface;
}

/// Appends left and right vertical border surfaces spanning `height` rows from `row`.
pub fn sides(
    arena: std.mem.Allocator,
    out: *std.ArrayList(vxfw.SubSurface),
    width: u16,
    row: u16,
    height: u16,
    style: vaxis.Style,
) std.mem.Allocator.Error!void {
    const side = try leftBorder(arena, height, style);
    out.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = 0 }, .surface = side });
    out.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = width - 1 }, .surface = side });
}

/// Builds a 1-column vertical border surface spanning `visible` rows.
pub fn leftBorder(
    arena: std.mem.Allocator,
    visible: u16,
    style: vaxis.Style,
) std.mem.Allocator.Error!vxfw.Surface {
    const left_side = try vxfw.Surface.init(arena, decoration, .{ .width = 1, .height = visible });
    @memset(left_side.buffer, .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = style });
    return left_side;
}

/// Builds a 1-column right border surface with an optional scrollbar thumb when `max_scroll > 0`.
pub fn rightBorder(
    ctx: vxfw.DrawContext,
    visible: u16,
    height: u16,
    scroll: u16,
    max_scroll: u32,
    theme: *const Theme,
    icons: ?*tui_icons.Icons,
    palette: *const vaxis.Palette,
    style: vaxis.Style,
) std.mem.Allocator.Error!vxfw.Surface {
    var bar = try vxfw.Surface.init(ctx.arena, decoration, .{ .width = 1, .height = visible });
    @memset(bar.buffer, .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = style });
    if (visible > 0 and max_scroll > 0) {
        const thumb = thumbOf(visible, height, scroll);
        const painted = if (icons) |cache|
            try tui_icons.paintScrollbar(
                ctx.arena,
                cache,
                palette,
                ctx.cell_size,
                &bar,
                0,
                thumb.top,
                thumb.len,
                theme.scrollbar,
                false,
            )
        else
            false;
        if (!painted) {
            @memset(bar.buffer[thumb.top..][0..thumb.len], .{
                .char = .{ .grapheme = "\u{2503}", .width = 1 },
                .style = theme.scrollbar,
            });
        }
    }
    return bar;
}

/// Overwrites cells of a border row starting at `col` with UTF-8 codepoints from `label`.
pub fn writeLabel(surface: vxfw.Surface, col: u16, label: []const u8, style: vaxis.Style) void {
    var at: usize = col;
    var it = std.unicode.Utf8View.initUnchecked(label).iterator();
    while (it.nextCodepointSlice()) |grapheme| : (at += 1) {
        surface.buffer[at] = .{ .char = .{ .grapheme = grapheme, .width = 1 }, .style = style };
    }
}

/// Returns the longest prefix of `text_in` that fits within `max_cols` terminal columns.
pub fn fit(ctx: vxfw.DrawContext, text_in: []const u8, max_cols: usize) []const u8 {
    if (ctx.stringWidth(text_in) <= max_cols) {
        return text_in;
    }
    var iterator = ctx.graphemeIterator(text_in);
    var width: usize = 0;
    var end: usize = 0;
    while (iterator.next()) |grapheme| {
        const bytes = grapheme.bytes(text_in);
        const next = width + ctx.stringWidth(bytes);
        if (next > max_cols) break;
        width = next;
        end = grapheme.start + grapheme.len;
    }
    return text_in[0..end];
}

/// Returns `block` truncated at its first newline, slicing runs to match.
pub fn oneLine(arena: std.mem.Allocator, block: Block) std.mem.Allocator.Error!Block {
    const end = std.mem.findScalar(u8, block.text, '\n') orelse return block;
    var runs: std.ArrayList(Block.Run) = .empty;
    for (block.runs) |run| {
        if (run.start >= end) break;
        try runs.append(
            arena,
            .{ .start = run.start, .len = @min(run.len, @as(u32, @intCast(end)) - run.start), .style = run.style },
        );
    }
    return .{ .text = block.text[0..end], .runs = runs.items };
}

/// Returns the background tints behind added and removed diff lines for `theme`.
pub fn diffBg(theme: *const Theme, palette: *const vaxis.Palette) view_text.DiffBg {
    const bg = tui_icons.colorToRgb(tui_icons.styleBackground(theme.role(.normal), palette), palette);
    const add = tui_icons.colorToRgb(tui_icons.styleForeground(theme.role(.added), palette), palette);
    const rem = tui_icons.colorToRgb(tui_icons.styleForeground(theme.role(.removed), palette), palette);
    return .{
        .added = .{ .rgb = blendRgb(bg, add) },
        .removed = .{ .rgb = blendRgb(bg, rem) },
    };
}

fn blendRgb(bg: [3]u8, fg: [3]u8) [3]u8 {
    return .{
        @intCast((@as(u16, bg[0]) * 5 + fg[0]) / 6),
        @intCast((@as(u16, bg[1]) * 5 + fg[1]) / 6),
        @intCast((@as(u16, bg[2]) * 5 + fg[2]) / 6),
    };
}

fn thumbOf(visible: u16, height: u16, scroll: u16) struct { top: u16, len: u16 } {
    std.debug.assert(visible > 0);
    std.debug.assert(height > visible);
    std.debug.assert(scroll <= height - visible);
    const num: u32 = @as(u32, visible) * visible;
    const len: u16 = @intCast(@max(1, (num + height - 1) / height));
    const max: u32 = height - visible;
    const top: u16 = @intCast((2 * @as(u32, scroll) * (visible - len) + max) / (2 * max));
    return .{ .top = top, .len = len };
}

test "line, writeLabel, and rightBorder render box chrome and scrollbar thumb" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .now = .zero,
        .cell_size = .{},
    };

    const top = try line(arena, 8, .{ "\u{256d}", "\u{2500}", "\u{256e}" }, themes.default.decoration);
    try testing.expectEqualStrings("\u{256d}", top.buffer[0].char.grapheme);
    try testing.expectEqualStrings("\u{2500}", top.buffer[3].char.grapheme);
    try testing.expectEqualStrings("\u{256e}", top.buffer[7].char.grapheme);
    writeLabel(top, 2, "hi", themes.default.role(.muted));
    try testing.expectEqualStrings("h", top.buffer[2].char.grapheme);
    try testing.expectEqualStrings("i", top.buffer[3].char.grapheme);

    const bar_top = try rightBorder(ctx, 4, 16, 0, 12, &themes.default, null, &.{}, themes.default.decoration);
    try testing.expectEqualStrings("\u{2503}", bar_top.buffer[0].char.grapheme);
    try testing.expectEqualStrings("\u{2502}", bar_top.buffer[3].char.grapheme);

    const bar_end = try rightBorder(ctx, 4, 16, 12, 12, &themes.default, null, &.{}, themes.default.decoration);
    try testing.expectEqualStrings("\u{2502}", bar_end.buffer[0].char.grapheme);
    try testing.expectEqualStrings("\u{2503}", bar_end.buffer[3].char.grapheme);
}

test "fit, oneLine, and diffBg preserve widths, run bounds, and distinct tints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .now = .zero,
        .cell_size = .{},
    };

    try testing.expectEqualStrings("abc", fit(ctx, "abcdef", 3));
    try testing.expectEqualStrings("ab", fit(ctx, "ab", 5));

    const multi: Block = .{
        .text = "first\nsecond",
        .runs = &.{
            .{ .start = 0, .len = 8, .style = .{ .bold = true } },
            .{ .start = 8, .len = 4, .style = .{ .italic = true } },
        },
    };
    const single = try oneLine(arena, multi);
    try testing.expectEqualStrings("first", single.text);
    try testing.expectEqual(@as(usize, 1), single.runs.len);
    try testing.expectEqual(@as(u32, 5), single.runs[0].len);

    const tints = diffBg(&themes.default, &.{});
    try testing.expect(tints.added == .rgb);
    try testing.expect(tints.removed == .rgb);
    try testing.expect(!std.meta.eql(tints.added, tints.removed));
}

pub const AttachmentPlace = struct {
    index: usize,
    att_index: usize,
};

pub const Target = union(enum) {
    tool: usize,
    attachment: AttachmentPlace,
};

pub const ScrollBox = struct {
    transcript: ?*transcripts.Transcript = null,
    target: ?Target = null,
    scroll: u32 = 0,
    max: u32 = 0,
    visible: u16 = 0,
    start: u16 = 1,
    wheel_rows: u8 = mouse_view.wheel_scroll.amount,

    pub fn widget(self: *ScrollBox, comptime Owner: type) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = struct {
                fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
                    const box: *ScrollBox = @ptrCast(@alignCast(ptr));
                    const owner: *Owner = @fieldParentPtr("viewport", box);
                    return owner.draw(ctx);
                }
            }.draw,
            .eventHandler = handle,
        };
    }

    pub fn from(w: vxfw.Widget) ?*ScrollBox {
        if (w.eventHandler != handle) return null;
        return @ptrCast(@alignCast(w.userdata));
    }

    pub fn wheelTarget(w: vxfw.Widget, rows: u8) ?Target {
        const box = from(w) orelse return null;
        box.wheel_rows = rows;
        return box.target;
    }

    fn handle(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *const ScrollBox = @ptrCast(@alignCast(ptr));
        if (event != .mouse or self.max == 0) return;
        const transcript = self.transcript orelse return;
        const items = transcript.items.items;
        const target = self.target orelse return;
        const current, const running = switch (target) {
            .tool => |index| blk: {
                if (index >= items.len or items[index] != .tool) return;
                const tool = items[index].tool;
                break :blk .{ tool.scroll, tool.state == .running };
            },
            .attachment => |place| blk: {
                if (place.index >= items.len or items[place.index] != .user) return;
                const attachments = items[place.index].user.attachments;
                if (place.att_index >= attachments.len) return;
                break :blk .{ attachments[place.att_index].scroll, false };
            },
        };
        const now = @min(current, self.max);
        const next: u32 = switch (event.mouse.button) {
            .wheel_up => now -| self.wheel_rows,
            .wheel_down => if (running and now +| self.wheel_rows >= self.max)
                std.math.maxInt(u32)
            else
                @min(now +| self.wheel_rows, self.max),
            else => return,
        };
        if (next == current or (next == now and !running)) return;
        switch (target) {
            .tool => |index| items[index].tool.scroll = next,
            .attachment => |place| _ = transcript.scrollUserAttachment(place.index, place.att_index, next),
        }
        ctx.consumeAndRedraw();
    }

    pub fn begin(
        arena: std.mem.Allocator,
        width: u16,
        style: vaxis.Style,
    ) std.mem.Allocator.Error!std.ArrayList(vxfw.SubSurface) {
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(arena, 15);
        const top_line = try line(arena, width, .{ "\u{256d}", "\u{2500}", "\u{256e}" }, style);
        children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = top_line });
        return children;
    }

    pub fn bodyRows(
        self: *ScrollBox,
        ctx: vxfw.DrawContext,
        children: *std.ArrayList(vxfw.SubSurface),
        body: vxfw.Surface,
        row: u16,
        requested_visible: u16,
        theme: *const Theme,
        icons: ?*tui_icons.Icons,
        palette: *const vaxis.Palette,
        tint: bool,
    ) std.mem.Allocator.Error!vaxis.Color {
        const width = children.items[0].surface.size.width;
        const strip_col = width - 1 - strip_columns;
        const style = theme.decoration;
        const visible = @min(requested_visible, max_height -| (row + 1));
        const height = body.size.height;
        self.visible = visible;
        self.max = height -| visible;
        const scroll: u16 = @intCast(@min(self.scroll, self.max));
        const clipped = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = -@as(i17, scroll), .col = 1 }, .surface = body },
        });
        self.start = row;
        if (visible > 0) {
            const left_side = try leftBorder(ctx.arena, visible, style);
            children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = 0 }, .surface = left_side });
        }
        var strip = try vxfw.Surface.init(
            ctx.arena,
            decoration,
            .{ .width = strip_columns, .height = visible },
        );
        const bar = try rightBorder(
            ctx,
            visible,
            height,
            scroll,
            self.max,
            theme,
            icons,
            palette,
            style,
        );
        if (tint) try paintDiffMargins(
            ctx.arena,
            children,
            body,
            scroll,
            visible,
            row,
            diffBg(theme, palette),
            &strip,
        );
        children.appendAssumeCapacity(.{
            .origin = .{ .row = row, .col = 1 },
            .surface = selections.clip(.{ .width = width - 2, .height = visible }, clipped),
        });
        children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = strip_col }, .surface = strip });
        children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = width - 1 }, .surface = bar });
        return if (visible > 0) strip.buffer[0].style.bg else .default;
    }

    pub fn finish(
        self: *const ScrollBox,
        arena: std.mem.Allocator,
        children: *std.ArrayList(vxfw.SubSurface),
        style: vaxis.Style,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const width = children.items[0].surface.size.width;
        const bot_line = try line(arena, width, .{ "\u{2570}", "\u{2500}", "\u{256f}" }, style);
        children.appendAssumeCapacity(.{
            .origin = .{ .row = self.start + self.visible, .col = 0 },
            .surface = bot_line,
        });
        return bot_line;
    }

    fn paintDiffMargins(
        arena: std.mem.Allocator,
        out: *std.ArrayList(vxfw.SubSurface),
        body: vxfw.Surface,
        scroll: u16,
        visible: u16,
        row: u16,
        diff_bg: view_text.DiffBg,
        strip: *vxfw.Surface,
    ) std.mem.Allocator.Error!void {
        if (visible == 0) return;
        var has_tint = false;
        var left = try vxfw.Surface.init(arena, decoration, .{ .width = 1, .height = visible });
        for (0..visible) |r| {
            const body_row = scroll + @as(u16, @intCast(r));
            const cell = surfaceCellAt(body, 0, body_row) orelse continue;
            const is_diff = std.meta.eql(cell.style.bg, diff_bg.added) or
                std.meta.eql(cell.style.bg, diff_bg.removed);
            if (!is_diff) continue;
            has_tint = true;
            left.buffer[r] = .{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .bg = cell.style.bg } };
            for (strip.buffer[r * strip_columns ..][0..strip_columns]) |*blank| {
                blank.style.bg = cell.style.bg;
            }
        }
        if (has_tint) out.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = 1 }, .surface = left });
    }

    fn surfaceCellAt(surface: vxfw.Surface, col: u16, row: u16) ?vaxis.Cell {
        if (col >= surface.size.width or row >= surface.size.height) return null;
        var found: ?vaxis.Cell = null;
        if (surface.buffer.len > 0) {
            const idx = @as(usize, row) * surface.size.width + col;
            if (idx < surface.buffer.len) found = surface.buffer[idx];
        }
        for (surface.children) |child| {
            const rx = @as(i32, col) - child.origin.col;
            const ry = @as(i32, row) - child.origin.row;
            if (rx < 0 or ry < 0) continue;
            if (surfaceCellAt(child.surface, @intCast(rx), @intCast(ry))) |inner| found = inner;
        }
        return found;
    }
};

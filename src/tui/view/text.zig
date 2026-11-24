//! Full-width wrapped styled text blocks plus vertical column and prefixed
//! layout helpers.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const content = @import("../../ui/content.zig");
const Block = content.Block;
const Theme = @import("theme.zig").Theme;
const selections = @import("selection.zig");

const testing = std.testing;
const cellAt = @import("testing.zig").cellAt;

/// The look of a styled span in a theme.
pub fn styleOf(theme: *const Theme, style: content.Style) vaxis.Style {
    var out = theme.role(style.role);
    out.bold = out.bold or style.bold;
    out.italic = out.italic or style.italic;
    return out;
}

pub fn segmentsOf(arena: std.mem.Allocator, block: Block, theme: *const Theme) std.mem.Allocator.Error![]vaxis.Segment {
    const segments = try arena.alloc(vaxis.Segment, block.runs.len);
    for (block.runs, segments) |run, *segment| {
        const whole = block.slice(run);
        // Only a row animates a spinner. Elsewhere it shows its first frame.
        const shown = if (run.style.spinner != null) whole[0 .. std.mem.findScalar(u8, whole, '\n') orelse whole.len] else whole;
        segment.* = .{ .text = shown, .style = styleOf(theme, run.style) };
    }
    return segments;
}

/// Builds a wrapped text block, or null if empty. Newlines start new lines
/// wrapped to the available width. Lines starting with gutter spans indent
/// wrapped continuations past the gutter and exclude it from selection.
pub fn layout(
    arena: std.mem.Allocator,
    block: Block,
    theme: *const Theme,
) std.mem.Allocator.Error!?vxfw.Widget {
    if (block.runs.len == 0) {
        return null;
    }
    const segments = try segmentsOf(arena, block, theme);
    for (block.runs) |run| {
        if (run.style.gutter) break;
    } else {
        return try text(arena, segments, .{}, true);
    }

    var lines: Lines = .{ .arena = arena };
    for (block.runs, segments) |run, segment| {
        var rest = segment.text;
        while (true) {
            const newline = std.mem.findScalar(u8, rest, '\n');
            const piece = rest[0 .. newline orelse rest.len];
            if (piece.len > 0) {
                const line = if (run.style.gutter and lines.body.items.len == 0) &lines.prefix else &lines.body;
                try line.append(arena, .{ .text = piece, .style = segment.style, .link = segment.link });
            }
            const end = newline orelse break;
            try lines.end(true);
            rest = rest[end + 1 ..];
        }
    }
    try lines.end(false);
    try lines.flush();
    const column = try arena.create(Column);
    column.* = .{ .children = lines.rows.items };
    return column.widget();
}

/// The rows of a block with gutters as they build up: the lines without a
/// gutter join until a line with one comes.
const Lines = struct {
    arena: std.mem.Allocator,
    rows: std.ArrayList(vxfw.Widget) = .empty,
    plain: std.ArrayList(vaxis.Segment) = .empty,
    prefix: std.ArrayList(vaxis.Segment) = .empty,
    body: std.ArrayList(vaxis.Segment) = .empty,

    fn end(self: *Lines, newline: bool) std.mem.Allocator.Error!void {
        defer {
            self.prefix = .empty;
            self.body = .empty;
        }
        if (self.prefix.items.len == 0) {
            try self.plain.appendSlice(self.arena, self.body.items);
            if (newline) try self.plain.append(self.arena, .{ .text = "\n" });
            return;
        }
        try self.flush();
        const hanging = try self.arena.create(Hanging);
        hanging.* = .{ .prefix = self.prefix.items, .child = try text(self.arena, self.body.items, .{}, true) };
        try self.rows.append(self.arena, hanging.widget());
    }

    fn flush(self: *Lines) std.mem.Allocator.Error!void {
        var items = self.plain.items;
        if (items.len > 0 and std.mem.eql(u8, items[items.len - 1].text, "\n")) items = items[0 .. items.len - 1];
        if (items.len > 0) try self.rows.append(self.arena, try text(self.arena, items, .{}, true));
        self.plain = .empty;
    }
};

/// A child right of styled text on its first row, so the rows that wrap
/// start after the text. It takes at least one row.
pub const Hanging = struct {
    prefix: []const vaxis.Segment,
    child: vxfw.Widget,

    pub fn widget(self: *const Hanging) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Hanging = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        var columns: u16 = 0;
        for (self.prefix) |segment| columns +|= @intCast(ctx.stringWidth(segment.text));
        columns = @min(columns, width -| 1);
        const rich = try ctx.arena.create(vxfw.RichText);
        rich.* = .{ .text = self.prefix, .softwrap = false, .overflow = .clip, .width_basis = .parent };
        const prefix = try rich.widget().draw(ctx.withConstraints(.{ .width = columns, .height = 1 }, .{ .width = columns, .height = 1 }));
        const child = try self.child.draw(ctx.withConstraints(
            .{ .width = width - columns, .height = 0 },
            .{ .width = width - columns, .height = ctx.max.height },
        ));
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = prefix },
            .{ .origin = .{ .row = 0, .col = columns }, .surface = child },
        });
        return .{ .size = .{ .width = width, .height = @max(child.size.height, 1) }, .widget = self.widget(), .buffer = &.{}, .children = children };
    }
};

/// A child drawn right of a prefix, which either repeats on each row or sits
/// on the first row only.
pub const Prefixed = struct {
    prefix: []const u8,
    style: vaxis.Style = .{},
    /// Whether the prefix repeats on each row.
    repeat: bool = true,
    child: vxfw.Widget,

    pub fn widget(self: *const Prefixed) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Prefixed = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Prefixed, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const columns: u16 = @intCast(@min(ctx.stringWidth(self.prefix), width));
        const child = try self.child.draw(ctx.withConstraints(
            .{ .width = width - columns, .height = 0 },
            .{ .width = width - columns, .height = ctx.max.height },
        ));
        const height = child.size.height;
        if (height == 0) {
            return vxfw.Surface.empty(self.widget());
        }
        const gutter_height: u16 = if (self.repeat) height else 1;
        const gutter_width = @max(columns, 1);
        // A surface holds at most 65535 cells, so a tall gutter is drawn in bands.
        const band_rows: u16 = @max(1, std.math.maxInt(u16) / gutter_width);
        const bands: usize = std.math.divCeil(u16, gutter_height, band_rows) catch unreachable;
        const children = try ctx.arena.alloc(vxfw.SubSurface, bands + 1);
        for (children[0..bands], 0..) |*band, index| {
            const row: u16 = @intCast(index * band_rows);
            const gutter = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = gutter_width, .height = @min(band_rows, gutter_height - row) });
            for (0..gutter.size.height) |offset| {
                var col: u16 = 0;
                var iterator = ctx.graphemeIterator(self.prefix);
                while (iterator.next()) |grapheme| {
                    if (col >= columns) break;
                    const bytes = grapheme.bytes(self.prefix);
                    const cell_width: u8 = @intCast(@max(ctx.stringWidth(bytes), 1));
                    gutter.writeCell(col, @intCast(offset), .{ .char = .{ .grapheme = bytes, .width = cell_width }, .style = self.style });
                    col += cell_width;
                }
            }
            band.* = .{ .origin = .{ .row = row, .col = 0 }, .surface = gutter };
        }
        children[bands] = .{ .origin = .{ .row = 0, .col = columns }, .surface = child };
        return .{ .size = .{ .width = width, .height = height }, .widget = self.widget(), .buffer = &.{}, .children = children };
    }
};

/// A vxfw surface holds at most 65535 cells, so long text is drawn as a column
/// of chunks. A chunk ends after 32 lines or once it passes 8 KiB, so it holds
/// at most about 16 KiB, which stays under the limit up to about 1500 columns.
const chunk_lines = 32;
const chunk_bytes = 8 * 1024;

/// Renders `segments` as a single full-width column copied as one selection
/// region.
pub fn text(
    arena: std.mem.Allocator,
    segments: []const vaxis.Segment,
    base: vaxis.Style,
    softwrap: bool,
) std.mem.Allocator.Error!vxfw.Widget {
    return renderedText(arena, segments, base, softwrap, null);
}

/// Renders `segments` like `text`, attaching `rendered` source metadata when
/// non-null.
pub fn renderedText(
    arena: std.mem.Allocator,
    segments: []const vaxis.Segment,
    base: vaxis.Style,
    softwrap: bool,
    rendered: ?selections.Rendered,
) std.mem.Allocator.Error!vxfw.Widget {
    var chunks: std.ArrayList(vxfw.Widget) = .empty;
    var current: std.ArrayList(vaxis.Segment) = .empty;
    var lines: usize = 0;
    var bytes: usize = 0;
    var line_bytes: usize = 0;
    for (segments) |segment| {
        var rest = segment.text;
        while (rest.len > 0) {
            const window = rest[0..@min(rest.len, chunk_bytes - line_bytes + 1)];
            const end = if (std.mem.findScalar(u8, window, '\n')) |n| n + 1 else rest.len;
            if (line_bytes + end > chunk_bytes) {
                // Only a line longer than a whole chunk is cut.
                var cut = chunk_bytes - line_bytes;
                while (cut > 0 and rest[cut] & 0xc0 == 0x80) cut -= 1;
                if (cut == 0 and line_bytes == 0) {
                    cut = chunk_bytes;
                }
                try current.append(arena, .{ .text = rest[0..cut], .style = segment.style, .link = segment.link });
                rest = rest[cut..];
                line_bytes = 0;
            } else {
                const newline = rest[end - 1] == '\n';
                try current.append(arena, .{ .text = rest[0..end], .style = segment.style, .link = segment.link });
                bytes += end;
                rest = rest[end..];
                if (!newline) {
                    line_bytes += end;
                    continue;
                }
                line_bytes = 0;
                lines += 1;
                if (lines < chunk_lines and bytes < chunk_bytes) {
                    continue;
                }
            }
            try chunks.append(arena, try richText(arena, try current.toOwnedSlice(arena), base, softwrap));
            lines = 0;
            bytes = 0;
        }
    }
    if (current.items.len > 0 or chunks.items.len == 0) {
        try chunks.append(arena, try richText(arena, current.items, base, softwrap));
    }
    var source: std.ArrayList(u8) = .empty;
    for (segments) |segment| try source.appendSlice(arena, segment.text);
    if (chunks.items.len == 1) {
        return selections.region(arena, source.items, chunks.items[0], rendered);
    }
    const column = try arena.create(Column);
    column.* = .{ .children = chunks.items };
    return selections.region(arena, source.items, column.widget(), rendered);
}

fn richText(arena: std.mem.Allocator, segments: []const vaxis.Segment, base: vaxis.Style, softwrap: bool) std.mem.Allocator.Error!vxfw.Widget {
    const rich = try arena.create(vxfw.RichText);
    rich.* = .{ .text = segments, .base_style = base, .softwrap = softwrap, .width_basis = .parent };
    return rich.widget();
}

/// Widgets stacked top to bottom at the full width.
pub const Column = struct {
    children: []const vxfw.Widget,

    pub fn widget(self: *const Column) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Column = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    /// Leaves room in a u16 height for the rows that a transcript item adds.
    const max_rows = std.math.maxInt(u16) - 3;

    /// Draws the children until the height limit, or `max_rows` without one.
    pub fn draw(self: *const Column, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const limit = @min(ctx.max.height orelse max_rows, max_rows);
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        var height: u16 = 0;
        for (self.children) |child| {
            if (height == limit) {
                break;
            }
            const surface = try child.draw(ctx.withConstraints(
                .{ .width = width, .height = 0 },
                .{ .width = width, .height = limit - height },
            ));
            try children.append(ctx.arena, .{ .origin = .{ .row = height, .col = 0 }, .surface = surface });
            height += surface.size.height;
        }
        if (height == 0) {
            return vxfw.Surface.empty(self.widget());
        }
        return .{
            .size = .{ .width = width, .height = height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }
};

fn context(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .cell_size = .{},
    };
}

const default_theme = &@import("theme.zig").default;

test "a block takes the style of each run's role from the theme" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const block: Block = try .init(arena, &.{
        .{ .text = "gone", .style = .{ .bold = true, .role = .removed } },
        .{ .text = "\nkept" },
    });
    const surface = try (try layout(arena, block, default_theme)).?.draw(context(arena));

    try testing.expectEqual(@as(u16, 2), surface.size.height);
    const removed = cellAt(surface, 0, 0).?.style;
    try testing.expect(removed.bold);
    try testing.expectEqual(default_theme.role(.removed).fg, removed.fg);
    try testing.expectEqual(vaxis.Color.default, cellAt(surface, 0, 1).?.style.fg);
    try testing.expectEqualStrings("k", cellAt(surface, 0, 1).?.char.grapheme);
}

test "an empty block draws nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(try layout(arena, .{}, default_theme) == null);
}

test "an empty column draws nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const column: Column = .{ .children = &.{} };
    try testing.expectEqual(@as(u16, 0), (try column.draw(context(arena))).size.height);
}

test "a gutter taller than one surface is drawn in bands" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    // Two cells for each of 40_000 rows is more cells than a surface holds.
    var lines: std.ArrayList(u8) = .empty;
    for (0..40_000) |_| try lines.appendSlice(arena, "a\n");
    const body = try text(arena, &.{.{ .text = lines.items }}, .{}, true);
    const gutter = try arena.create(Prefixed);
    gutter.* = .{ .prefix = "\u{2502} ", .child = body };

    var ctx = context(arena);
    ctx.max.width = 10;
    const surface = try gutter.widget().draw(ctx);
    try testing.expectEqual(@as(u16, 40_000), surface.size.height);
    try testing.expectEqualStrings("\u{2502}", cellAt(surface, 0, 39_999).?.char.grapheme);
}

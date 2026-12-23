//! Full-width wrapped styled text blocks plus vertical column and prefixed
//! layout helpers.

const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const content = @import("../../protocol/content.zig");
const Block = content.Block;
const syntax = @import("../text/syntax.zig");
const selections = @import("selection.zig");
const cellAt = @import("testing.zig").cellAt;
const themes = @import("theme.zig");
const Theme = @import("theme.zig").Theme;

/// The look of a styled span in a theme.
pub fn styleOf(theme: *const Theme, style: content.Style) vaxis.Style {
    return styleOfToken(theme, style, null);
}

/// The look of a styled span with an optional syntax highlight token kind.
pub fn styleOfToken(theme: *const Theme, style: content.Style, token: ?syntax.Kind) vaxis.Style {
    var out = if (token) |kind| theme.syntaxStyle(kind) else theme.role(style.role);
    out.bold = out.bold or style.bold;
    out.italic = out.italic or style.italic;
    return out;
}

pub fn segmentsOf(arena: std.mem.Allocator, block: Block, theme: *const Theme) std.mem.Allocator.Error![]vaxis.Segment {
    return segmentsOfTokens(arena, block, &.{}, theme);
}

/// Converts `block` to segments using `base` for `.normal` runs and layering
/// other semantic roles over `base`.
pub fn segmentsOfBase(
    arena: std.mem.Allocator,
    block: Block,
    theme: *const Theme,
    base: vaxis.Style,
) std.mem.Allocator.Error![]vaxis.Segment {
    const segments = try arena.alloc(vaxis.Segment, block.runs.len);
    for (block.runs, segments) |run, *segment| {
        var style = if (run.style.role == .normal)
            base
        else
            themes.merge(base, theme.role(run.style.role));
        style.bold = style.bold or run.style.bold;
        style.italic = style.italic or run.style.italic;
        segment.* = .{ .text = block.slice(run), .style = style };
    }
    return segments;
}

fn segmentsOfTokens(
    arena: std.mem.Allocator,
    block: Block,
    tokens: []const ?syntax.Kind,
    theme: *const Theme,
) std.mem.Allocator.Error![]vaxis.Segment {
    const segments = try arena.alloc(vaxis.Segment, block.runs.len);
    for (block.runs, segments, 0..) |run, *segment, idx| {
        const token = if (idx < tokens.len) tokens[idx] else null;
        segment.* = .{ .text = block.slice(run), .style = styleOfToken(theme, run.style, token) };
    }
    return segments;
}

/// Builds a wrapped text block, or null if empty. Newlines start new lines
/// wrapped to the available width. Lines starting with prefix spans indent
/// wrapped continuations past the prefix and exclude it from selection.
pub fn layout(
    arena: std.mem.Allocator,
    block: Block,
    theme: *const Theme,
) std.mem.Allocator.Error!?vxfw.Widget {
    return layoutStyled(arena, block, &.{}, theme);
}

/// Background tints applied across full diff lines when prefix spans carry
/// `.added` or `.removed` roles.
pub const DiffBg = struct {
    added: vaxis.Color = .default,
    removed: vaxis.Color = .default,
};

/// Like `layout`, applying optional per-run syntax highlight kinds when `tokens` is non-empty.
pub fn layoutStyled(
    arena: std.mem.Allocator,
    block: Block,
    tokens: []const ?syntax.Kind,
    theme: *const Theme,
) std.mem.Allocator.Error!?vxfw.Widget {
    return layoutStyledWithDiffBg(arena, block, tokens, theme, .{});
}

/// Like `layoutStyled`, tinting full lines whose prefix spans carry `.added` or `.removed`.
pub fn layoutStyledWithDiffBg(
    arena: std.mem.Allocator,
    block: Block,
    tokens: []const ?syntax.Kind,
    theme: *const Theme,
    diff_bg: DiffBg,
) std.mem.Allocator.Error!?vxfw.Widget {
    if (block.runs.len == 0) {
        return null;
    }
    const segments = try segmentsOfTokens(arena, block, tokens, theme);
    for (block.runs) |run| {
        if (run.style.prefix) break;
    } else {
        return try text(arena, segments, .{}, true);
    }

    var lines: Lines = .{ .arena = arena, .diff_bg = diff_bg };
    for (block.runs, segments) |run, segment| {
        var rest = segment.text;
        while (true) {
            const newline = std.mem.findScalar(u8, rest, '\n');
            const piece = rest[0 .. newline orelse rest.len];
            if (piece.len > 0) {
                const is_prefix = run.style.prefix and lines.body.items.len == 0;
                if (is_prefix) switch (run.style.role) {
                    .added => lines.line_bg = lines.diff_bg.added,
                    .removed => lines.line_bg = lines.diff_bg.removed,
                    else => {},
                };
                const line = if (is_prefix) &lines.prefix else &lines.body;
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

/// Accumulates rows for a block with prefixed lines, batching adjacent
/// unprefixed lines together.
const Lines = struct {
    arena: std.mem.Allocator,
    diff_bg: DiffBg = .{},
    line_bg: vaxis.Color = .default,
    rows: std.ArrayList(vxfw.Widget) = .empty,
    plain: std.ArrayList(vaxis.Segment) = .empty,
    prefix: std.ArrayList(vaxis.Segment) = .empty,
    body: std.ArrayList(vaxis.Segment) = .empty,

    fn end(self: *Lines, newline: bool) std.mem.Allocator.Error!void {
        const bg = self.line_bg;
        defer {
            self.prefix = .empty;
            self.body = .empty;
            self.line_bg = .default;
        }
        if (self.prefix.items.len == 0) {
            try self.plain.appendSlice(self.arena, self.body.items);
            if (newline) try self.plain.append(self.arena, .{ .text = "\n" });
            return;
        }
        try self.flush();
        if (bg != .default) {
            for (self.prefix.items) |*segment| segment.style.bg = bg;
            for (self.body.items) |*segment| segment.style.bg = bg;
        }
        const hanging = try self.arena.create(Hanging);
        hanging.* = .{
            .prefix = self.prefix.items,
            .child = try text(self.arena, self.body.items, .{ .bg = bg }, true),
            .bg = bg,
        };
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
    bg: vaxis.Color = .default,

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
        rich.* = .{
            .text = self.prefix,
            .base_style = .{ .bg = self.bg },
            .softwrap = false,
            .overflow = .clip,
            .width_basis = .parent,
        };
        const prefix = try rich.widget().draw(
            ctx.withConstraints(.{ .width = columns, .height = 1 }, .{ .width = columns, .height = 1 }),
        );
        const child = try self.child.draw(ctx.withConstraints(
            .{ .width = width - columns, .height = 0 },
            .{ .width = width - columns, .height = ctx.max.height },
        ));
        const height = @max(child.size.height, 1);
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = prefix },
            .{ .origin = .{ .row = 0, .col = columns }, .surface = child },
        });
        var surface: vxfw.Surface = .{
            .size = .{ .width = width, .height = height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
        if (self.bg != .default and width > 0) {
            surface.buffer = (try vxfw.Surface.init(ctx.arena, self.widget(), surface.size)).buffer;
            @memset(surface.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .bg = self.bg } });
        }
        return surface;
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
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Size {
        const self: *const Prefixed = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return .{};
        const columns: u16 = @intCast(@min(ctx.stringWidth(self.prefix), width));
        const child = try self.child.measure(ctx.withConstraints(
            .{ .width = width - columns, .height = 0 },
            .{ .width = width - columns, .height = ctx.max.height },
        ));
        if (child.height == 0) return .{};
        return .{ .width = width, .height = child.height };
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
        const gutter = try vxfw.Surface.init(
            ctx.arena,
            self.widget(),
            .{ .width = gutter_width, .height = gutter_height },
        );
        for (0..gutter_height) |row| {
            var col: u16 = 0;
            var iterator = ctx.graphemeIterator(self.prefix);
            while (iterator.next()) |grapheme| {
                if (col >= columns) break;
                const bytes = grapheme.bytes(self.prefix);
                const cell_width: u8 = @intCast(@max(ctx.stringWidth(bytes), 1));
                gutter.writeCell(
                    col,
                    @intCast(row),
                    .{ .char = .{ .grapheme = bytes, .width = cell_width }, .style = self.style },
                );
                col += cell_width;
            }
        }
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = gutter },
            .{ .origin = .{ .row = 0, .col = columns }, .surface = child },
        });
        return .{
            .size = .{ .width = width, .height = height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }
};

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
    var source: std.ArrayList(u8) = .empty;
    for (segments) |segment| try source.appendSlice(arena, segment.text);
    const column = try arena.create(Column);
    column.* = .{ .children = try arena.dupe(vxfw.Widget, &.{try richText(arena, segments, base, softwrap)}) };
    return selections.region(arena, source.items, column.widget(), rendered);
}

/// Splits `source` into plain and OSC 8 hyperlinked segments for `http://` and
/// `https://` URLs.
pub fn linkSegments(
    arena: std.mem.Allocator,
    source: []const u8,
    style: vaxis.Style,
    link_style: vaxis.Style,
) std.mem.Allocator.Error![]vaxis.Segment {
    var segments: std.ArrayList(vaxis.Segment) = .empty;
    var pos: usize = 0;
    var plain_start: usize = 0;
    while (findUrlStart(source, pos)) |start| {
        const scheme_len: usize = if (std.mem.startsWith(
            u8,
            source[start..],
            "https://",
        )) "https://".len else "http://".len;
        const end = start + urlEnd(source[start..]);
        if (end <= start + scheme_len) {
            pos = start + scheme_len;
            continue;
        }
        if (start > plain_start) {
            try segments.append(arena, .{ .text = source[plain_start..start], .style = style });
        }
        const url = source[start..end];
        try segments.append(arena, .{
            .text = url,
            .style = link_style,
            .link = .{
                .uri = url,
                .params = try arena.print("id={x}", .{std.hash.Wyhash.hash(@intCast(start), url)}),
            },
        });
        pos = end;
        plain_start = end;
    }
    if (segments.items.len == 0) {
        return arena.dupe(vaxis.Segment, &.{.{ .text = source, .style = style }});
    }
    if (plain_start < source.len) {
        try segments.append(arena, .{ .text = source[plain_start..], .style = style });
    }
    return segments.items;
}

fn findUrlStart(source: []const u8, from: usize) ?usize {
    var pos = from;
    while (std.mem.findPos(u8, source, pos, "http")) |found| {
        const rest = source[found + "http".len ..];
        const has_scheme = std.mem.startsWith(u8, rest, "://") or std.mem.startsWith(u8, rest, "s://");
        if (has_scheme and (found == 0 or !std.ascii.isAlphanumeric(source[found - 1]))) return found;
        pos = found + 4;
    }
    return null;
}

fn urlEnd(slice: []const u8) usize {
    var end: usize = 0;
    while (end < slice.len) : (end += 1) {
        const b = slice[end];
        if (b <= 0x20 or b >= 0x7f) break;
        switch (b) {
            '"', '\'', '`', '<', '>' => break,
            else => {},
        }
    }
    while (end > 0) {
        const last = slice[end - 1];
        switch (last) {
            '.', ',', ';', ':', '!', '?' => end -= 1,
            ')' => {
                if (std.mem.count(u8, slice[0..end], ")") > std.mem.count(u8, slice[0..end], "(")) {
                    end -= 1;
                } else break;
            },
            ']' => {
                if (std.mem.count(u8, slice[0..end], "]") > std.mem.count(u8, slice[0..end], "[")) {
                    end -= 1;
                } else break;
            },
            '}' => {
                if (std.mem.count(u8, slice[0..end], "}") > std.mem.count(u8, slice[0..end], "{")) {
                    end -= 1;
                } else break;
            },
            else => break,
        }
    }
    return end;
}

fn richText(
    arena: std.mem.Allocator,
    segments: []const vaxis.Segment,
    base: vaxis.Style,
    softwrap: bool,
) std.mem.Allocator.Error!vxfw.Widget {
    const rich = try arena.create(vxfw.RichText);
    rich.* = .{
        .text = try arena.dupe(vaxis.Segment, segments),
        .base_style = base,
        .softwrap = softwrap,
        .width_basis = .parent,
    };
    return rich.widget();
}

/// Widgets stacked top to bottom at the full width.
pub const Column = struct {
    children: []const vxfw.Widget,

    pub fn widget(self: *const Column) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Size {
        const self: *const Column = @ptrCast(@alignCast(ptr));
        return self.measure(ctx);
    }

    /// The size `draw` returns.
    pub fn measure(self: *const Column, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Size {
        const width = ctx.max.width orelse return .{};
        const limit = @min(ctx.max.height orelse max_rows, max_rows);
        var height: u16 = 0;
        for (self.children) |child| {
            if (height >= limit) break;
            const size = try child.measure(ctx.withConstraints(
                .{ .width = width, .height = 0 },
                .{ .width = width, .height = limit - height },
            ));
            height = @min(limit, height +| size.height);
        }
        if (height == 0) return .{};
        return .{ .width = width, .height = height };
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
            if (height >= limit) {
                break;
            }
            const surface = try child.draw(ctx.withConstraints(
                .{ .width = width, .height = 0 },
                .{ .width = width, .height = limit - height },
            ));
            try children.append(ctx.arena, .{ .origin = .{ .row = height, .col = 0 }, .surface = surface });
            height = @min(limit, height +| surface.size.height);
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

/// OSC 66 scale placing 1x text vertically centered inside a 2-row box.
pub const center_two_row_scale: vaxis.Cell.Scale = .{
    .scale = 2,
    .numerator = 1,
    .denominator = 2,
    .vertical_alignment = .center,
};

/// Flattens row 0 of `surface` and its nested descendants into a surface without children.
pub fn flattenRow(arena: std.mem.Allocator, surface: vxfw.Surface) std.mem.Allocator.Error!vxfw.Surface {
    const width = surface.size.width;
    const out = try arena.alloc(vaxis.Cell, width);
    @memset(out, .{ .char = .{ .grapheme = " ", .width = 1 } });
    var flat: vxfw.Surface = .{
        .size = .{ .width = width, .height = 1 },
        .widget = surface.widget,
        .buffer = out,
        .children = &.{},
    };
    const Frame = struct {
        surf: vxfw.Surface,
        col_off: i32,
        clip_left: i32,
        clip_right: i32,
    };
    var stack: std.ArrayList(Frame) = .empty;
    try stack.append(arena, .{
        .surf = surface,
        .col_off = 0,
        .clip_left = 0,
        .clip_right = width,
    });
    while (stack.items.len > 0) {
        const frame = stack.pop().?; // lint-ignore: J011 -- loop checks stack.items.len > 0
        if (frame.surf.size.height == 0 or frame.clip_left >= frame.clip_right) continue;
        const surf_left = @max(frame.clip_left, frame.col_off);
        const surf_right = @min(frame.clip_right, frame.col_off + @as(i32, frame.surf.size.width));
        if (surf_left < surf_right) {
            const dst_start: usize = @intCast(surf_left);
            const src_start: usize = @intCast(surf_left - frame.col_off);
            const count: usize = @intCast(surf_right - surf_left);
            if (frame.surf.buffer.len >= src_start + count) {
                @memcpy(out[dst_start..][0..count], frame.surf.buffer[src_start..][0..count]);
            }
            for (frame.surf.images.items) |image| {
                if (image.row != 0) continue;
                var moved = image;
                moved.col += frame.col_off;
                const img_end = moved.col + @as(i32, @max(moved.cols, 1));
                if (img_end <= surf_left or moved.col >= surf_right) continue;
                if (moved.clip) |clip| {
                    const left = @max(@as(i64, surf_left), @as(i64, @intCast(clip.col)) + frame.col_off);
                    const right = @min(@as(i64, surf_right), @as(i64, @intCast(clip.col + clip.cols)) + frame.col_off);
                    if (left >= right) continue;
                    moved.clip = .{
                        .row = clip.row,
                        .col = @intCast(left),
                        .rows = clip.rows,
                        .cols = @intCast(right - left),
                    };
                } else if (moved.col < surf_left or img_end > surf_right) {
                    moved.clip = .{
                        .row = 0,
                        .col = @intCast(surf_left),
                        .rows = 1,
                        .cols = @intCast(surf_right - surf_left),
                    };
                }
                try flat.addImage(arena, moved);
            }
        }
        var i = frame.surf.children.len;
        while (i > 0) {
            i -= 1;
            const child = frame.surf.children[i];
            if (child.origin.row != 0 or child.surface.size.height == 0) continue;
            try stack.append(arena, .{
                .surf = child.surface,
                .col_off = frame.col_off + child.origin.col,
                .clip_left = surf_left,
                .clip_right = surf_right,
            });
        }
    }
    return flat;
}

/// Expands a 1-row surface into a 2-row surface whose text is vertically
/// centered via OSC 66 (`s=2:w=1:n=1:d=2:v=2`), keeping vertical rules full
/// height and preserving images.
pub fn centerRowInTwoRows(
    arena: std.mem.Allocator,
    widget: vxfw.Widget,
    source: vxfw.Surface,
) std.mem.Allocator.Error!vxfw.Surface {
    const row_cells = source.buffer;
    const width: u16 = @intCast(row_cells.len);
    var surf = try vxfw.Surface.init(arena, widget, .{ .width = width, .height = 2 });
    for (row_cells, 0..) |cell, idx| {
        const x: u16 = @intCast(idx);
        surf.writeCell(x, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = stripUnderline(cell.style) });
        surf.writeCell(x, 1, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = cell.style });
    }
    var col: u16 = 0;
    while (col < width) {
        const cell = row_cells[col];
        if (source.imageAt(col, 0)) |image| {
            surf.writeCell(col, 0, .{ .char = cell.char, .style = stripUnderline(cell.style) });
            col +|= @max(image.cols, 1);
            continue;
        }
        if (isVerticalBar(cell.char.grapheme)) {
            surf.writeCell(col, 0, .{ .char = cell.char, .style = stripUnderline(cell.style) });
            surf.writeCell(col, 1, .{ .char = cell.char, .style = cell.style });
            col += 1;
            continue;
        }
        if (isBlankGrapheme(cell.char.grapheme)) {
            col += 1;
            continue;
        }
        const w = @max(cell.char.width, 1);
        if (w >= 2) {
            if (col + 1 < width) {
                surf.writeCell(col, 0, .{
                    .char = .{ .grapheme = cell.char.grapheme, .width = 1 },
                    .style = stripUnderline(cell.style),
                    .scale = center_two_row_scale,
                });
                col += 2;
            } else {
                surf.writeCell(col, 0, .{ .char = cell.char, .style = stripUnderline(cell.style) });
                col += 1;
            }
            continue;
        }
        if (col + 1 < width and source.imageAt(col + 1, 0) == null and canPairScaled(cell, row_cells[col + 1])) {
            const next = row_cells[col + 1];
            const second = if (next.char.grapheme.len == 0) " " else next.char.grapheme;
            const pair = try std.mem.concat(arena, u8, &.{ cell.char.grapheme, second });
            surf.writeCell(col, 0, .{
                .char = .{ .grapheme = pair, .width = 1 },
                .style = stripUnderline(cell.style),
                .scale = center_two_row_scale,
            });
            col += 2;
            continue;
        }
        surf.writeCell(col, 0, .{ .char = cell.char, .style = stripUnderline(cell.style) });
        col += 1;
    }
    try surf.images.appendSlice(arena, source.images.items);
    return surf;
}

fn stripUnderline(style: vaxis.Style) vaxis.Style {
    var out = style;
    out.ul_style = .off;
    out.ul = .default;
    return out;
}

fn isBlankGrapheme(grapheme: []const u8) bool {
    return grapheme.len == 0 or std.mem.eql(u8, grapheme, " ");
}

fn isVerticalBar(grapheme: []const u8) bool {
    return std.mem.eql(u8, grapheme, "\u{2502}") or
        std.mem.eql(u8, grapheme, "\u{258e}") or
        std.mem.eql(u8, grapheme, "\u{258f}");
}

fn canPairScaled(first: vaxis.Cell, second: vaxis.Cell) bool {
    if (isVerticalBar(second.char.grapheme) or second.char.width > 1) return false;
    if (std.meta.eql(stripUnderline(first.style), stripUnderline(second.style))) return true;
    return isBlankGrapheme(second.char.grapheme) and std.meta.eql(first.style.bg, second.style.bg);
}

fn context(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .now = .zero,
        .cell_size = .{},
    };
}

const default_theme = &themes.default;

test "a block takes the style of each run's role from the theme" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(try layout(arena, .{}, default_theme) == null);
}

test "an empty column draws nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const column: Column = .{ .children = &.{} };
    try testing.expectEqual(@as(u16, 0), (try column.draw(context(arena))).size.height);
}

test "a gutter over 65535 cells draws" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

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

test "linkSegments links http and https URLs while trimming trailing punctuation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base: vaxis.Style = .{ .dim = true };
    const link: vaxis.Style = .{ .fg = .{ .index = 4 }, .ul_style = .single };

    const segs = try linkSegments(
        arena,
        "see (https://example.com/a_(b)), or http://127.0.0.1:8080/cb. foohttps://skip",
        base,
        link,
    );
    try testing.expectEqual(@as(usize, 5), segs.len);
    try testing.expectEqualStrings("see (", segs[0].text);
    try testing.expectEqualStrings("", segs[0].link.uri);

    try testing.expectEqualStrings("https://example.com/a_(b)", segs[1].text);
    try testing.expectEqualStrings("https://example.com/a_(b)", segs[1].link.uri);
    try testing.expectStringStartsWith(segs[1].link.params, "id=");

    try testing.expectEqualStrings("), or ", segs[2].text);
    try testing.expectEqualStrings("", segs[2].link.uri);

    try testing.expectEqualStrings("http://127.0.0.1:8080/cb", segs[3].text);
    try testing.expectEqualStrings("http://127.0.0.1:8080/cb", segs[3].link.uri);

    try testing.expectEqualStrings(". foohttps://skip", segs[4].text);
    try testing.expectEqualStrings("", segs[4].link.uri);

    const repeated = try linkSegments(arena, "`https://example.com` and {https://example.com}", base, link);
    try testing.expectEqual(@as(usize, 5), repeated.len);
    try testing.expectEqualStrings("https://example.com", repeated[1].link.uri);
    try testing.expectEqualStrings("https://example.com", repeated[3].link.uri);
    try testing.expect(!std.mem.eql(u8, repeated[1].link.params, repeated[3].link.params));
}

test "layoutStyled colors syntax tokens with theme.syntax while keeping prefixes muted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const block: Block = try .init(arena, &.{
        .{ .text = "1  ", .style = .{ .role = .muted, .prefix = true } },
        .{ .text = "local", .style = .{} },
        .{ .text = " ", .style = .{} },
        .{ .text = "\"hi\"", .style = .{} },
    });
    const tokens = [_]?syntax.Kind{ null, .keyword, null, .string };
    const widget = (try layoutStyled(arena, block, &tokens, &themes.default)) orelse return error.TestUnexpectedResult;

    vxfw.DrawContext.init(.wcwidth);
    const surface = try widget.draw(context(arena));

    try testing.expectEqual(themes.default.role(.muted), cellAt(surface, 0, 0).?.style);
    try testing.expectEqual(themes.default.syntaxStyle(.keyword), cellAt(surface, 3, 0).?.style);
    try testing.expectEqual(themes.default.syntaxStyle(.string), cellAt(surface, 9, 0).?.style);
}

/// Writes `bytes` into `box` from `start_col` on `row`, stopping at the first
/// grapheme that would pass `limit_col`.
pub fn writeClipped(
    box: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    start_col: u16,
    row: u16,
    limit_col: u16,
    bytes: []const u8,
    style: vaxis.Style,
) void {
    var col = start_col;
    var iter = ctx.graphemeIterator(bytes);
    while (iter.next()) |grapheme| {
        const shown = grapheme.bytes(bytes);
        const gw: u8 = @intCast(ctx.stringWidth(shown));
        if (gw == 0 or col + gw > limit_col) break;
        box.writeCell(col, row, .{ .char = .{ .grapheme = shown, .width = gw }, .style = style });
        col += gw;
    }
}

test "Column.draw clamps child heights that exceed the height limit instead of underflowing" {
    const Tall = struct {
        fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            return vxfw.Surface.init(ctx.arena, .{ .userdata = ptr, .drawFn = draw }, .{ .width = 10, .height = 10 });
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var dummy: u8 = 0;
    const child: vxfw.Widget = .{ .userdata = &dummy, .drawFn = Tall.draw };
    const col: Column = .{ .children = &.{ child, child } };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 10, .height = 4 },
        .now = .zero,
        .cell_size = .{},
    };
    const surface = try col.draw(ctx);
    try testing.expectEqual(@as(u16, 4), surface.size.height);
    try testing.expectEqual(@as(usize, 1), surface.children.len);
}

test "centerRowInTwoRows centers text pairs via OSC 66, keeps rules full height, and stays in bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const fg: vaxis.Style = .{ .fg = .{ .index = 4 }, .bg = .{ .index = 0 } };
    const sep: vaxis.Style = .{ .fg = .{ .index = 8 }, .bg = .{ .index = 0 } };

    var row = [_]vaxis.Cell{
        .{ .char = .{ .grapheme = "F", .width = 1 }, .style = fg },
        .{ .char = .{ .grapheme = "i", .width = 1 }, .style = fg },
        .{ .char = .{ .grapheme = "x", .width = 1 }, .style = fg },
        .{ .char = .{ .grapheme = " ", .width = 1 }, .style = sep },
        .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = sep },
        .{ .char = .{ .grapheme = "\u{6f22}", .width = 2 }, .style = fg },
        .{ .char = .{ .grapheme = " ", .width = 1 }, .style = fg },
        .{ .char = .{ .grapheme = "Z", .width = 1 }, .style = fg },
    };
    const surf = try centerRowInTwoRows(arena, owner, .{
        .size = .{ .width = row.len, .height = 1 },
        .widget = owner,
        .buffer = &row,
        .children = &.{},
    });
    try testing.expectEqual(@as(u16, 2), surf.size.height);
    try testing.expectEqual(@as(u16, row.len), surf.size.width);

    const c0 = surf.readCell(0, 0);
    try testing.expectEqualStrings("Fi", c0.char.grapheme);
    try testing.expectEqual(@as(u8, 1), c0.char.width);
    try testing.expect(c0.scale.eql(center_two_row_scale));

    const c2 = surf.readCell(2, 0);
    try testing.expectEqualStrings("x ", c2.char.grapheme);
    try testing.expect(c2.scale.eql(center_two_row_scale));

    try testing.expectEqualStrings("\u{2502}", surf.readCell(4, 0).char.grapheme);
    try testing.expectEqualStrings("\u{2502}", surf.readCell(4, 1).char.grapheme);
    try testing.expect(surf.readCell(4, 0).scale.eql(.{}));

    const wide = surf.readCell(5, 0);
    try testing.expectEqualStrings("\u{6f22}", wide.char.grapheme);
    try testing.expectEqual(@as(u8, 1), wide.char.width);
    try testing.expect(wide.scale.eql(center_two_row_scale));

    const last = surf.readCell(7, 0);
    try testing.expectEqualStrings("Z", last.char.grapheme);
    try testing.expect(last.scale.eql(.{}));
}

test "flattenRow copies nested grandchild cells and clipped images" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };

    var leaf = try vxfw.Surface.init(arena, owner, .{ .width = 3, .height = 1 });
    leaf.writeCell(0, 0, .{ .char = .{ .grapheme = "A", .width = 1 } });
    leaf.writeCell(1, 0, .{ .char = .{ .grapheme = "B", .width = 1 } });
    leaf.writeCell(2, 0, .{ .char = .{ .grapheme = "C", .width = 1 } });
    try leaf.addImage(arena, vaxis.Image.init(42, 8, 16).entry(0, 0, 1, 1));
    try leaf.addImage(arena, vaxis.Image.init(99, 8, 16).entry(2, 0, 1, 1));

    var mid = try vxfw.Surface.init(arena, owner, .{ .width = 4, .height = 1 });
    mid.children = try arena.dupe(vxfw.SubSurface, &.{.{
        .origin = .{ .col = 1, .row = 0 },
        .surface = leaf,
    }});

    var root_surf = try vxfw.Surface.init(arena, owner, .{ .width = 4, .height = 1 });
    root_surf.children = try arena.dupe(vxfw.SubSurface, &.{.{
        .origin = .{ .col = 1, .row = 0 },
        .surface = mid,
    }});

    const flat = try flattenRow(arena, root_surf);
    try testing.expectEqualStrings("A", flat.readCell(2, 0).char.grapheme);
    try testing.expectEqualStrings("B", flat.readCell(3, 0).char.grapheme);
    try testing.expectEqual(@as(?u32, 42), if (flat.imageAt(2, 0)) |img| img.img_id else null);
    try testing.expectEqual(@as(?u32, null), if (flat.imageAt(4, 0)) |img| img.img_id else null);
    try testing.expectEqual(@as(usize, 1), flat.images.items.len);
}

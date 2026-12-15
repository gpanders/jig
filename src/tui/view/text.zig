//! Full-width wrapped styled text blocks plus vertical column and prefixed
//! layout helpers.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const content = @import("../../protocol/content.zig");
const Block = content.Block;
const syntax = @import("../text/syntax.zig");
const Theme = @import("theme.zig").Theme;
const themes = @import("theme.zig");
const selections = @import("selection.zig");

const testing = std.testing;
const cellAt = @import("testing.zig").cellAt;

/// Draws a single-line box border around the perimeter of `surface` using
/// `corners` in top-left, top-right, bottom-left, bottom-right order.
pub fn drawBorder(surface: *vxfw.Surface, corners: [4][]const u8, style: vaxis.Style) void {
    const w = surface.size.width;
    const h = surface.size.height;
    std.debug.assert(w >= 2);
    std.debug.assert(h >= 2);
    for (1..w - 1) |col| {
        surface.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = style });
        surface.writeCell(@intCast(col), h - 1, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = style });
    }
    for (1..h - 1) |row| {
        surface.writeCell(0, @intCast(row), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = style });
        surface.writeCell(w - 1, @intCast(row), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = style });
    }
    surface.writeCell(0, 0, .{ .char = .{ .grapheme = corners[0], .width = 1 }, .style = style });
    surface.writeCell(w - 1, 0, .{ .char = .{ .grapheme = corners[1], .width = 1 }, .style = style });
    surface.writeCell(0, h - 1, .{ .char = .{ .grapheme = corners[2], .width = 1 }, .style = style });
    surface.writeCell(w - 1, h - 1, .{ .char = .{ .grapheme = corners[3], .width = 1 }, .style = style });
}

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

fn context(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .cell_size = .{},
    };
}

const default_theme = &themes.default;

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

test "a gutter over 65535 cells draws" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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

    const block = try Block.init(arena, &.{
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
        .cell_size = .{},
    };
    const surface = try col.draw(ctx);
    try testing.expectEqual(@as(u16, 4), surface.size.height);
    try testing.expectEqual(@as(usize, 1), surface.children.len);
}

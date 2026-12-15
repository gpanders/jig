//! Draws Markdown blocks in the terminal with the styles of a theme.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;
const Allocator = std.mem.Allocator;

const CountingAllocator = @import("../../base/CountingAllocator.zig");
const helpers = @import("../../testing.zig");
const markdown = @import("../text/markdown.zig");
const source = @import("../text/source.zig");
const syntax = @import("../text/syntax.zig");
const Block = markdown.Block;
const Inline = markdown.Inline;
const Theme = @import("theme.zig").Theme;
const themes = @import("theme.zig");
const view_text = @import("text.zig");
const merge = @import("theme.zig").merge;
const selections = @import("selection.zig");
const Memo = @import("Memo.zig");
const tui_icons = @import("../icons.zig");
const ui_spinner = @import("../spinner.zig");

const testing = std.testing;
const cellAt = @import("testing.zig").cellAt;

/// Optional vector rendering context for high-res Markdown rules and quote bars.
pub const Visuals = struct {
    icons: ?*tui_icons.Icons = null,
    palette: *const ui_spinner.Palette = &.{},
};

/// Renders `text` blocks separated by blank rows with plain-text style `base`.
/// When `sources` is true, selections can copy the Markdown source.
pub fn widget(
    arena: Allocator,
    text: []const u8,
    theme: *const Theme,
    languages: ?*syntax.Languages,
    base: vaxis.Style,
    breaks: Breaks,
    sources: bool,
) Allocator.Error!vxfw.Widget {
    return widgetWithVisuals(arena, text, theme, languages, base, breaks, sources, .{});
}

/// Like `widget`, passing optional vector visuals for rules and blockquote bars.
pub fn widgetWithVisuals(
    arena: Allocator,
    text: []const u8,
    theme: *const Theme,
    languages: ?*syntax.Languages,
    base: vaxis.Style,
    breaks: Breaks,
    sources: bool,
    visuals: Visuals,
) Allocator.Error!vxfw.Widget {
    const document = try markdown.parse(arena, text, .{ .sources = sources });
    var ctx: Context = .{
        .theme = theme,
        .languages = languages,
        .base = base,
        .breaks = breaks,
        .icons = visuals.icons,
        .palette = visuals.palette,
    };
    if (sources) {
        const origin = try arena.create(source.Origin);
        origin.* = .{ .text = text, .nodes = document.nodes };
        ctx.origin = origin;
    }
    return column(arena, document.blocks, ctx, true);
}

/// The rows `text` takes when drawn by `widget` at `width` columns.
pub fn rowCount(scratch: Allocator, text: []const u8, width: u16, breaks: Breaks) Allocator.Error!u32 {
    const document = try markdown.parse(scratch, text, .{ .sources = false });
    const count: Count = .{ .scratch = scratch, .breaks = breaks };
    return count.ofBlocks(document.blocks, width, true);
}

const Count = struct {
    scratch: Allocator,
    breaks: Breaks,

    fn ofBlocks(self: Count, list: []const Block, width: u16, spaced: bool) Allocator.Error!u32 {
        var total: u32 = 0;
        for (list, 0..) |block, index| {
            if (spaced and index > 0) total += 1;
            total += try self.ofBlock(block, width);
        }
        return total;
    }

    fn ofBlock(self: Count, shown_block: Block, width: u16) Allocator.Error!u32 {
        if (width == 0) return 0;
        switch (shown_block) {
            .paragraph => |content| return self.inlines(content, width),
            .heading => |heading| return self.inlines(heading.content, width),
            .code => |code| {
                const end = std.mem.trimEnd(u8, code.text.text, "\n").len;
                const text = if (end == 0) " " else code.text.text[0..end];
                const label: u32 = if (code.info.text.len == 0) 0 else 1;
                return label + try wrappedRows(self.scratch, text, width -| 2);
            },
            .quote => |inner| return if (width <= 2) 0 else self.ofBlocks(inner, width - 2, true),
            .list => |list| {
                const last = list.start + @as(u32, @intCast(list.items.len)) -| 1;
                const marker: u16 = if (list.ordered) @intCast(std.fmt.count("{d}", .{last}) + 2) else 2;
                var total: u32 = 0;
                for (list.items, 0..) |item, index| {
                    if (!list.tight and index > 0) total += 1;
                    const content = if (list.ordered) item else if (taskCheckbox(self.scratch, item)) |task|
                        task.blocks
                    else
                        item;
                    total += if (content.len == 0) 1 else try self.ofBlocks(content, width -| marker, !list.tight);
                }
                return total;
            },
            .rule => return 1,
            .table => |table| return @intCast(table.rows.len + 4),
        }
    }

    fn inlines(self: Count, content: []const Inline, width: u16) Allocator.Error!u32 {
        var text: std.ArrayList(u8) = .empty;
        try self.appendText(&text, content);
        if (text.items.len == 0) return 1;
        return wrappedRows(self.scratch, text.items, width);
    }

    fn appendText(self: Count, text: *std.ArrayList(u8), content: []const Inline) Allocator.Error!void {
        for (content) |piece| switch (piece) {
            .text, .code => |shown_text| try text.appendSlice(self.scratch, shown_text.text),
            .emphasis, .strong, .strike => |inner| try self.appendText(text, inner),
            .link => |target| try self.appendText(text, target.content),
            .soft_break => try text.append(self.scratch, if (self.breaks == .keep) '\n' else ' '),
            .hard_break => try text.append(self.scratch, '\n'),
        };
    }
};

/// The rows `text` takes when soft wrapped by `vxfw.RichText` at `width`.
fn wrappedRows(scratch: Allocator, text: []const u8, width: u16) Allocator.Error!u32 {
    if (width == 0) return 0;
    var units: std.ArrayList(Unit) = .empty;
    var total: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, std.mem.trimEnd(u8, raw, "\r"), " \t");
        if (plain(line)) {
            total += lineRows(Ascii{ .bytes = line }, width);
            continue;
        }
        units.clearRetainingCapacity();
        var view = std.unicode.Utf8View.initUnchecked(line).iterator();
        while (view.nextCodepointSlice()) |bytes| {
            if (bytes[0] == '\t') {
                try units.appendNTimes(scratch, .{ .width = 1, .space = true }, 8);
                continue;
            }
            const cell: u16 = if (bytes.len == 1) 1 else @intCast(vaxis.gwidth.gwidth(bytes, .wcwidth));
            try units.append(scratch, .{ .width = cell, .space = bytes[0] == ' ' });
        }
        total += lineRows(Wide{ .units = units.items }, width);
    }
    return total;
}

fn plain(line: []const u8) bool {
    for (line) |byte| if (byte >= 0x80 or byte == '\t') return false;
    return true;
}

const Unit = struct { width: u16, space: bool };

const Ascii = struct {
    bytes: []const u8,
    fn len(self: Ascii) usize {
        return self.bytes.len;
    }
    fn width(_: Ascii, _: usize) u16 {
        return 1;
    }
    fn space(self: Ascii, index: usize) bool {
        return self.bytes[index] == ' ';
    }
};

const Wide = struct {
    units: []const Unit,
    fn len(self: Wide) usize {
        return self.units.len;
    }
    fn width(self: Wide, index: usize) u16 {
        return self.units[index].width;
    }
    fn space(self: Wide, index: usize) bool {
        return self.units[index].space;
    }
};

fn lineRows(line: anytype, width: u16) u32 {
    var total: u32 = 1;
    var index: usize = 0;
    var used: u32 = 0;
    const count = line.len();
    while (index < count) {
        var end = index;
        while (end < count and line.space(end)) end += 1;
        const lead = end - index;
        while (end < count and !line.space(end)) end += 1;
        var word: u32 = 0;
        for (index..end) |at| word += line.width(at);
        if (used + word <= width) {
            used += word;
            index = end;
            continue;
        }
        if (word - lead > width) {
            while (index < end and used + line.width(index) <= width) {
                used += line.width(index);
                index += 1;
            }
            if (used == 0) index += 1;
        } else {
            index += lead;
        }
        total += 1;
        used = 0;
    }
    return total;
}

/// Renders `text` blocks like `widget` without source mapping. Finished blocks
/// are memoized in `scope` starting on their second layout.
pub fn memoized(
    arena: Allocator,
    scope: Memo.Scope,
    text: []const u8,
    theme: *const Theme,
    languages: ?*syntax.Languages,
    base: vaxis.Style,
    breaks: Breaks,
) Allocator.Error!vxfw.Widget {
    return memoizedWithVisuals(arena, scope, text, theme, languages, base, breaks, .{});
}

/// Like `memoized`, passing optional vector visuals for rules and blockquote bars.
pub fn memoizedWithVisuals(
    arena: Allocator,
    scope: Memo.Scope,
    text: []const u8,
    theme: *const Theme,
    languages: ?*syntax.Languages,
    base: vaxis.Style,
    breaks: Breaks,
    visuals: Visuals,
) Allocator.Error!vxfw.Widget {
    const blocks = try scope.parse.blocks(arena, text);
    const ctx: Context = .{
        .theme = theme,
        .languages = languages,
        .base = base,
        .breaks = breaks,
        .icons = visuals.icons,
        .palette = visuals.palette,
    };
    var children: std.ArrayList(vxfw.Widget) = .empty;
    for (blocks, 0..) |block, index| {
        if (index > 0) try children.append(arena, blank());
        if (index < scope.parse.known) {
            const kept = try arena.create(MemoBlock);
            kept.* = .{
                .memo = scope.memo,
                .id = .{ .item = scope.id.item, .part = @intCast(index + 1) },
                .parse = scope.parse.number,
                .block = block,
                .ctx = ctx,
            };
            try children.append(arena, kept.widget());
        } else {
            try children.append(arena, try blockWidget(arena, block, ctx));
        }
    }
    const out = try arena.create(view_text.Column);
    out.* = .{ .children = children.items };
    return out.widget();
}

/// A block whose surface is memoized.
const MemoBlock = struct {
    memo: *Memo,
    id: Memo.Id,
    /// The parse that the block came from.
    parse: u32,
    block: Block,
    ctx: Context,

    fn widget(self: *const MemoBlock) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const MemoBlock = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse ctx.min.width;
        const key: Memo.Key = .{
            .width = width,
            .width_method = self.memo.width_method,
            .max_height = ctx.max.height,
            .parse = self.parse,
        };
        return self.memo.memoize(self.id, key, ctx, width, self);
    }

    pub fn layout(
        self: *const MemoBlock,
        ctx: vxfw.DrawContext,
        _: u16,
        _: Memo.Scope,
    ) Allocator.Error!vxfw.Surface {
        return (try blockWidget(ctx.arena, self.block, self.ctx)).draw(ctx);
    }
};

/// How a soft break, a single newline in a paragraph, shows.
pub const Breaks = enum {
    /// As a space, so the paragraph wraps at the width.
    join,
    /// As a line break, as the text was typed.
    keep,
};

const Context = struct {
    theme: *const Theme,
    languages: ?*syntax.Languages = null,
    base: vaxis.Style,
    breaks: Breaks = .join,
    /// How many lists hold this one.
    depth: usize = 0,
    /// Source origin for copying rendered Markdown.
    origin: ?*const source.Origin = null,
    icons: ?*tui_icons.Icons = null,
    palette: *const ui_spinner.Palette = &.{},
};

/// Segments paired with their byte-level source pieces.
const Runs = struct {
    segments: std.ArrayList(vaxis.Segment) = .empty,
    pieces: std.ArrayList(source.Piece) = .empty,
    len: u32 = 0,

    fn append(
        self: *Runs,
        arena: Allocator,
        segment: vaxis.Segment,
        pieces: []const source.Piece,
        ctx: Context,
    ) Allocator.Error!void {
        try self.segments.append(arena, segment);
        if (ctx.origin != null) {
            for (pieces) |piece| {
                var moved = piece;
                moved.at += self.len;
                try self.pieces.append(arena, moved);
            }
        }
        self.len += @intCast(segment.text.len);
    }
};

fn textWidget(
    arena: Allocator,
    segments: []const vaxis.Segment,
    pieces: []const source.Piece,
    softwrap: bool,
    ctx: Context,
) Allocator.Error!vxfw.Widget {
    const origin = ctx.origin orelse return view_text.text(arena, segments, .{}, softwrap);
    return view_text.renderedText(arena, segments, .{}, softwrap, .{ .origin = origin, .pieces = pieces });
}

fn shown(
    arena: Allocator,
    text: source.Text,
    style: vaxis.Style,
    softwrap: bool,
    ctx: Context,
) Allocator.Error!vxfw.Widget {
    return textWidget(
        arena,
        try arena.dupe(vaxis.Segment, &.{.{ .text = text.text, .style = style }}),
        text.pieces,
        softwrap,
        ctx,
    );
}

fn shownCode(
    arena: Allocator,
    text: source.Text,
    info: []const u8,
    base: vaxis.Style,
    ctx: Context,
) Allocator.Error!vxfw.Widget {
    const langs = ctx.languages orelse return shown(arena, text, base, true, ctx);
    if (info.len == 0 or text.text.len == 0) return shown(arena, text, base, true, ctx);
    const ranges = langs.highlight(arena, info, text.text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidQuery, error.ParserLanguage => return shown(arena, text, base, true, ctx),
    };
    if (ranges.len == 0) return shown(arena, text, base, true, ctx);

    var segments: std.ArrayList(vaxis.Segment) = .empty;
    var cursor: usize = 0;
    for (ranges) |r| {
        if (r.start > cursor) {
            try segments.append(arena, .{ .text = text.text[cursor..r.start], .style = base });
        }
        try segments.append(arena, .{
            .text = text.text[r.start..r.end],
            .style = merge(base, ctx.theme.syntaxStyle(r.kind)),
        });
        cursor = r.end;
    }
    if (cursor < text.text.len) {
        try segments.append(arena, .{ .text = text.text[cursor..], .style = base });
    }
    return textWidget(arena, segments.items, text.pieces, true, ctx);
}

fn column(arena: Allocator, blocks: []const Block, ctx: Context, spaced: bool) Allocator.Error!vxfw.Widget {
    var children: std.ArrayList(vxfw.Widget) = .empty;
    for (blocks, 0..) |block, index| {
        if (spaced and index > 0) try children.append(arena, blank());
        try children.append(arena, try blockWidget(arena, block, ctx));
    }
    const out = try arena.create(view_text.Column);
    out.* = .{ .children = children.items };
    return out.widget();
}

const Spacer = struct {
    var instance: u8 = 0;

    fn widget() vxfw.Widget {
        return .{ .userdata = &instance, .drawFn = draw };
    }

    fn draw(_: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        return .{
            .size = .{
                .width = ctx.max.width orelse ctx.min.width,
                .height = @min(1, ctx.max.height orelse 1),
            },
            .widget = Spacer.widget(),
            .buffer = &.{},
            .children = &.{},
        };
    }
};

fn blank() vxfw.Widget {
    return Spacer.widget();
}

fn blockWidget(arena: Allocator, block: Block, ctx: Context) Allocator.Error!vxfw.Widget {
    const theme = ctx.theme;
    switch (block) {
        .paragraph => |content| return inlineText(arena, content, ctx.base, ctx),
        .heading => |heading| {
            const style = if (heading.level <= 2)
                merge(ctx.base, theme.heading)
            else
                merge(ctx.base, theme.strong);
            return inlineText(arena, heading.content, style, ctx);
        },
        .code => |code| {
            const end = std.mem.trimEnd(u8, code.text.text, "\n").len;
            const text: source.Text = if (end == 0) .{
                .text = " ",
                .pieces = &.{},
            } else try code.text.slice(arena, 0, end);
            const body = try shownCode(arena, text, code.info.text, merge(ctx.base, theme.code_block), ctx);
            const indented = try arena.create(vxfw.Padding);
            indented.* = .{ .child = body, .padding = .{ .left = 2 } };
            if (code.info.text.len == 0) return indented.widget();
            const label = try shown(arena, code.info, theme.decoration, false, ctx);
            const both = try arena.create(view_text.Column);
            both.* = .{ .children = try arena.dupe(vxfw.Widget, &.{ label, indented.widget() }) };
            return both.widget();
        },
        .quote => |inner| {
            const quote = try arena.create(QuoteBar);
            quote.* = .{
                .style = theme.decoration,
                .child = try column(arena, inner, ctx, true),
                .icons = ctx.icons,
                .palette = ctx.palette,
            };
            return quote.widget();
        },
        .list => |list| {
            const bullets = [_][]const u8{ "\u{2022} ", "\u{2013} ", "\u{25aa} " };
            const bullet_icons = [_][]const u8{ "bullet-solid", "bullet-dash", "bullet-square" };
            const last = list.start + @as(u32, @intCast(list.items.len)) -| 1;
            const number_width = std.fmt.count("{d}", .{last});
            var inner = ctx;
            inner.depth += 1;
            var items: std.ArrayList(vxfw.Widget) = .empty;
            for (list.items, 0..) |item, index| {
                if (!list.tight and index > 0) try items.append(arena, blank());
                if (!list.ordered) {
                    if (taskCheckbox(arena, item)) |task| {
                        const content = if (task.blocks.len == 0)
                            blank()
                        else
                            try column(arena, task.blocks, inner, !list.tight);
                        const box = try arena.create(IconPrefix);
                        box.* = .{
                            .fallback = if (task.checked) "\u{2611} " else "\u{2610} ",
                            .icon_name = if (task.checked) "checkbox-checked" else "checkbox-empty",
                            .cols = tui_icons.icon_cols,
                            .style = if (task.checked) theme.role(.added) else theme.decoration,
                            .child = content,
                            .icons = ctx.icons,
                            .palette = ctx.palette,
                        };
                        try items.append(arena, box.widget());
                        continue;
                    }
                    const content = if (item.len == 0) blank() else try column(arena, item, inner, !list.tight);
                    const box = try arena.create(IconPrefix);
                    box.* = .{
                        .fallback = bullets[ctx.depth % bullets.len],
                        .icon_name = bullet_icons[ctx.depth % bullet_icons.len],
                        .style = theme.decoration,
                        .child = content,
                        .icons = ctx.icons,
                        .palette = ctx.palette,
                    };
                    try items.append(arena, box.widget());
                    continue;
                }
                const marker = if (list.ordered)
                    try arena.print("{d: >[1]}. ", .{ list.start + index, number_width })
                else
                    bullets[ctx.depth % bullets.len];
                const content = if (item.len == 0) blank() else try column(arena, item, inner, !list.tight);
                const prefixed = try arena.create(view_text.Prefixed);
                prefixed.* = .{ .prefix = marker, .repeat = false, .style = theme.decoration, .child = content };
                try items.append(arena, prefixed.widget());
            }
            const out = try arena.create(view_text.Column);
            out.* = .{ .children = items.items };
            return out.widget();
        },
        .rule => {
            const rule = try arena.create(Rule);
            rule.* = .{ .style = theme.decoration, .icons = ctx.icons, .palette = ctx.palette };
            return rule.widget();
        },
        .table => |table| {
            const drawn = try arena.create(Table);
            drawn.* = .{ .table = table, .ctx = ctx };
            return drawn.widget();
        },
    }
}

fn inlineText(arena: Allocator, content: []const Inline, style: vaxis.Style, ctx: Context) Allocator.Error!vxfw.Widget {
    var runs: Runs = .{};
    try appendInlines(arena, &runs, content, style, .{}, ctx);
    if (runs.segments.items.len == 0) try runs.segments.append(arena, .{ .text = " " });
    return textWidget(arena, runs.segments.items, runs.pieces.items, true, ctx);
}

/// The segments of `content` in `style`.
fn appendInlines(
    arena: Allocator,
    runs: *Runs,
    content: []const Inline,
    style: vaxis.Style,
    link: vaxis.Cell.Hyperlink,
    ctx: Context,
) Allocator.Error!void {
    const theme = ctx.theme;
    for (content) |piece| switch (piece) {
        .text => |text| try runs.append(arena, .{ .text = text.text, .style = style, .link = link }, text.pieces, ctx),
        .code => |code| try runs.append(
            arena,
            .{ .text = code.text, .style = merge(style, theme.code), .link = link },
            code.pieces,
            ctx,
        ),
        .emphasis => |inner| try appendInlines(arena, runs, inner, merge(style, theme.emphasis), link, ctx),
        .strong => |inner| try appendInlines(arena, runs, inner, merge(style, theme.strong), link, ctx),
        .strike => |inner| try appendInlines(arena, runs, inner, merge(style, theme.strike), link, ctx),
        .link => |target| try appendInlines(
            arena,
            runs,
            target.content,
            merge(style, theme.link),
            .{ .uri = target.url },
            ctx,
        ),
        .soft_break => |span| try runs.append(
            arena,
            .{ .text = if (ctx.breaks == .keep) "\n" else " ", .style = style },
            &.{.{ .at = 0, .len = 1, .src = span }},
            ctx,
        ),
        .hard_break => |span| try runs.append(
            arena,
            .{ .text = "\n", .style = style },
            &.{.{ .at = 0, .len = 1, .src = span }},
            ctx,
        ),
    };
}

/// A line across the width.
const TaskItem = struct {
    checked: bool,
    blocks: []const Block,
};

fn taskCheckbox(arena: Allocator, item: []const Block) ?TaskItem {
    if (item.len == 0 or item[0] != .paragraph) return null;
    const inlines = item[0].paragraph;
    if (inlines.len == 0 or inlines[0] != .text) return null;
    const head = inlines[0].text.text;
    const checked = if (std.mem.startsWith(u8, head, "[ ] "))
        false
    else if (std.mem.startsWith(u8, head, "[x] ") or std.mem.startsWith(u8, head, "[X] "))
        true
    else
        return null;
    const next_inlines = arena.dupe(Inline, inlines) catch return null;
    next_inlines[0] = .{ .text = .{ .text = head[4..], .pieces = inlines[0].text.pieces } };
    const next_blocks = arena.dupe(Block, item) catch return null;
    next_blocks[0] = .{ .paragraph = next_inlines };
    return .{ .checked = checked, .blocks = next_blocks };
}

const IconPrefix = struct {
    fallback: []const u8,
    icon_name: []const u8,
    cols: u16 = 1,
    style: vaxis.Style,
    child: vxfw.Widget,
    icons: ?*tui_icons.Icons = null,
    palette: *const ui_spinner.Palette = &.{},

    fn widget(self: *const IconPrefix) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const IconPrefix = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const pad_left = self.cols + 1;
        if (width > pad_left) if (self.icons) |cache| {
            const color = tui_icons.styleForeground(self.style, self.palette);
            if (try cache.resolveCols(self.icon_name, self.cols, color, self.palette, ctx.cell_size)) |placed| {
                const padding = try ctx.arena.create(vxfw.Padding);
                padding.* = .{ .child = self.child, .padding = .{ .left = pad_left } };
                const padded = try padding.widget().draw(ctx);
                if (padded.size.height == 0) return vxfw.Surface.empty(self.widget());
                const icon_surf = try tui_icons.iconSurface(ctx.arena, self.widget(), placed, self.style);
                return .{
                    .size = padded.size,
                    .widget = self.widget(),
                    .buffer = &.{},
                    .children = try ctx.arena.dupe(vxfw.SubSurface, &.{
                        .{ .origin = .{ .row = 0, .col = 0 }, .surface = padded },
                        .{ .origin = .{ .row = 0, .col = 0 }, .surface = icon_surf },
                    }),
                };
            }
        };
        const pref = try ctx.arena.create(view_text.Prefixed);
        pref.* = .{ .prefix = self.fallback, .repeat = false, .style = self.style, .child = self.child };
        return pref.widget().draw(ctx);
    }
};

const QuoteBar = struct {
    style: vaxis.Style,
    child: vxfw.Widget,
    icons: ?*tui_icons.Icons = null,
    palette: *const ui_spinner.Palette = &.{},

    fn widget(self: *const QuoteBar) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const QuoteBar = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        if (width <= 2) {
            return self.child.draw(ctx);
        }
        const body = try self.child.draw(ctx.withConstraints(
            .{ .width = width - 2, .height = 0 },
            .{ .width = width - 2, .height = ctx.max.height },
        ));
        if (body.size.height == 0) return vxfw.Surface.empty(self.widget());
        const bar = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = 1, .height = body.size.height });
        const placed: ?tui_icons.Placement = if (self.icons) |cache|
            try cache.resolveBleed(
                "quote-bar",
                1,
                tui_icons.styleForeground(self.style, self.palette),
                self.palette,
                ctx.cell_size,
            )
        else
            null;
        for (0..body.size.height) |row| {
            if (placed) |icon| {
                bar.writeCell(0, @intCast(row), .{
                    .char = .{ .grapheme = " ", .width = 1 },
                    .style = self.style,
                    .image = .{
                        .img_id = icon.id,
                        .options = .{ .size = .{ .rows = 1, .cols = 1 } },
                    },
                });
            } else {
                bar.writeCell(0, @intCast(row), .{
                    .char = .{ .grapheme = "\u{2502}", .width = 1 },
                    .style = self.style,
                });
            }
        }
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = bar },
            .{ .origin = .{ .row = 0, .col = 2 }, .surface = body },
        });
        return .{
            .size = .{ .width = body.size.width + 2, .height = body.size.height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }
};

const Rule = struct {
    style: vaxis.Style,
    icons: ?*tui_icons.Icons = null,
    palette: *const ui_spinner.Palette = &.{},

    fn widget(self: *const Rule) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Rule = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        if (width == 0) return vxfw.Surface.empty(self.widget());
        const surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = width, .height = 1 });
        if (self.icons) |cache| {
            const color = tui_icons.styleForeground(self.style, self.palette);
            if (try cache.resolveBleed("rule-line", 1, color, self.palette, ctx.cell_size)) |icon| {
                @memset(surface.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = self.style });
                surface.buffer[0].image = .{
                    .img_id = icon.id,
                    .options = .{ .size = .{ .rows = 1, .cols = width } },
                };
                return surface;
            }
        }
        for (0..width) |col| surface.writeCell(
            @intCast(col),
            0,
            .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = self.style },
        );
        return surface;
    }
};

/// A box-drawn Unicode table with proportional column widths and wrapped cells.
const Table = struct {
    table: Block.Table,
    ctx: Context,

    const min_col_cap: usize = 12;
    const max_rows: u16 = std.math.maxInt(u16) - 3;

    const CellMetrics = struct {
        natural: usize = 0,
        max_word: usize = 0,
        max_grapheme: usize = 1,
    };

    const ColumnMetrics = struct {
        natural: []usize,
        min_width: []usize,
        floor: []usize,
    };

    const RuleChars = struct {
        left: []const u8,
        mid: []const u8,
        right: []const u8,
    };

    const top_rule: RuleChars = .{ .left = "┌", .mid = "┬", .right = "┐" };
    const mid_rule: RuleChars = .{ .left = "├", .mid = "┼", .right = "┤" };
    const bot_rule: RuleChars = .{ .left = "└", .mid = "┴", .right = "┘" };

    fn widget(self: *const Table) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Table = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn cellRuns(self: *const Table, arena: Allocator, cell: []const Inline, style: vaxis.Style) Allocator.Error!Runs {
        var runs: Runs = .{};
        try appendInlines(arena, &runs, cell, style, .{}, self.ctx);
        for (runs.segments.items) |*segment| {
            if (std.mem.eql(u8, segment.text, "\n")) segment.text = " ";
        }
        return runs;
    }

    fn draw(self: *const Table, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const columns = self.table.aligns.len;
        if (columns == 0 or width == 0) return vxfw.Surface.empty(self.widget());
        const arena = ctx.arena;
        const base = self.ctx.base;

        const rows = try arena.alloc([]Runs, self.table.rows.len + 1);
        rows[0] = try arena.alloc(Runs, columns);
        const head_style = merge(base, self.ctx.theme.strong);
        for (rows[0], self.table.head) |*cell, head| cell.* = try self.cellRuns(arena, head, head_style);
        for (rows[1..], self.table.rows) |*row, cells| {
            row.* = try arena.alloc(Runs, columns);
            for (row.*, cells) |*cell, content| cell.* = try self.cellRuns(arena, content, base);
        }

        const metrics = try measureColumns(arena, ctx, rows, columns);
        const overhead: usize = 3 * columns + 1;
        var min_content: usize = 0;
        for (metrics.floor) |floor| min_content += floor;

        if (width < overhead + min_content) {
            return self.drawNarrow(ctx, rows, metrics, width);
        }
        const widths = try allocateWidths(arena, metrics, width - overhead);
        return self.drawBox(ctx, rows, widths);
    }

    fn drawBox(
        self: *const Table,
        ctx: vxfw.DrawContext,
        rows: []const []const Runs,
        widths: []const usize,
    ) Allocator.Error!vxfw.Surface {
        const arena = ctx.arena;
        const columns = widths.len;
        const limit: u16 = @min(ctx.max.height orelse max_rows, max_rows);
        if (limit == 0) return vxfw.Surface.empty(self.widget());

        var table_width: usize = 3 * columns + 1;
        for (widths) |col_w| table_width += col_w;
        std.debug.assert(table_width <= ctx.max.width.?);

        const drawn_cells = try arena.alloc([]?vxfw.Surface, rows.len);
        const row_heights = try arena.alloc(u16, rows.len);
        var has_wrapped_body = false;

        for (rows, drawn_cells, row_heights, 0..) |row, *row_surfaces, *row_h, r_idx| {
            row_surfaces.* = try arena.alloc(?vxfw.Surface, columns);
            var max_h: u16 = 1;
            for (row, widths, self.table.aligns, row_surfaces.*) |cell, col_w, alignment, *out| {
                if (cell.segments.items.len == 0) {
                    out.* = null;
                    continue;
                }
                const cell_w: u16 = @intCast(col_w);
                const cell_ctx = ctx.withConstraints(
                    .{ .width = cell_w, .height = 0 },
                    .{ .width = cell_w, .height = limit },
                );
                const surf = try (try self.cellWidget(arena, cell, alignment, true)).draw(cell_ctx);
                if (surf.size.height > 0) {
                    out.* = surf;
                    max_h = @max(max_h, surf.size.height);
                } else {
                    out.* = null;
                }
            }
            row_h.* = max_h;
            if (r_idx >= 1 and max_h > 1) has_wrapped_body = true;
        }

        const total_height = computeBoxHeight(row_heights, has_wrapped_body, limit);
        var surface = try vxfw.Surface.init(
            arena,
            self.widget(),
            .{ .width = @intCast(table_width), .height = total_height },
        );
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try self.paintBox(&surface, &children, ctx, rows, drawn_cells, row_heights, widths, has_wrapped_body);
        surface.children = children.items;
        return surface;
    }

    fn paintBox(
        self: *const Table,
        surface: *vxfw.Surface,
        children: *std.ArrayList(vxfw.SubSurface),
        ctx: vxfw.DrawContext,
        rows: []const []const Runs,
        drawn_cells: []const []const ?vxfw.Surface,
        row_heights: []const u16,
        widths: []const usize,
        has_wrapped_body: bool,
    ) Allocator.Error!void {
        const limit = surface.size.height;
        const border_style = self.ctx.theme.decoration;
        var y: u16 = 0;

        if (y < limit) {
            drawRuleRow(surface, y, widths, top_rule, border_style);
            y += 1;
        }
        for (rows, drawn_cells, row_heights, 0..) |row, row_surfaces, row_h, r_idx| {
            if (r_idx == 1 and y < limit) {
                drawRuleRow(surface, y, widths, mid_rule, border_style);
                y += 1;
            } else if (r_idx > 1 and has_wrapped_body and y < limit) {
                drawRuleRow(surface, y, widths, mid_rule, border_style);
                y += 1;
            }
            if (y >= limit) break;
            const shown_h: u16 = @min(row_h, limit - y);
            drawVerticalBorders(surface, y, shown_h, widths, border_style);
            try self.placeRowCells(children, ctx, row, row_surfaces, widths, y, shown_h);
            y += shown_h;
        }
        if (y < limit) drawRuleRow(surface, y, widths, bot_rule, border_style);
    }

    fn placeRowCells(
        self: *const Table,
        children: *std.ArrayList(vxfw.SubSurface),
        ctx: vxfw.DrawContext,
        row: []const Runs,
        row_surfaces: []const ?vxfw.Surface,
        widths: []const usize,
        y: u16,
        shown_h: u16,
    ) Allocator.Error!void {
        var col_x: u16 = 2;
        for (row, row_surfaces, widths, self.table.aligns) |cell, maybe_surf, col_w, alignment| {
            if (maybe_surf) |surf| {
                const placed_surf = if (surf.size.height <= shown_h) surf else blk: {
                    const cell_w: u16 = @intCast(col_w);
                    const clipped_ctx = ctx.withConstraints(
                        .{ .width = cell_w, .height = 0 },
                        .{ .width = cell_w, .height = shown_h },
                    );
                    break :blk try (try self.cellWidget(ctx.arena, cell, alignment, true)).draw(clipped_ctx);
                };
                if (placed_surf.size.height > 0) {
                    try children.append(ctx.arena, .{
                        .origin = .{ .row = y, .col = col_x },
                        .surface = placed_surf,
                    });
                }
            }
            col_x += @as(u16, @intCast(col_w)) + 3;
        }
    }

    fn cellWidget(
        self: *const Table,
        arena: Allocator,
        cell: Runs,
        alignment: markdown.Align,
        softwrap: bool,
    ) Allocator.Error!vxfw.Widget {
        const rich = try arena.create(vxfw.RichText);
        rich.* = .{
            .text = cell.segments.items,
            .text_align = switch (alignment) {
                .center => .center,
                .right => .right,
                .none, .left => .left,
            },
            .softwrap = softwrap,
            .overflow = .clip,
            .width_basis = .parent,
        };
        var plain_text: std.ArrayList(u8) = .empty;
        for (cell.segments.items) |segment| try plain_text.appendSlice(arena, segment.text);
        const rendered: ?selections.Rendered = if (self.ctx.origin) |origin| .{
            .origin = origin,
            .pieces = cell.pieces.items,
        } else null;
        return selections.region(arena, plain_text.items, rich.widget(), rendered);
    }

    fn drawNarrow(
        self: *const Table,
        ctx: vxfw.DrawContext,
        rows: []const []const Runs,
        metrics: ColumnMetrics,
        width: u16,
    ) Allocator.Error!vxfw.Surface {
        const arena = ctx.arena;
        var children: std.ArrayList(vxfw.Widget) = .empty;
        for (rows, 0..) |row, index| {
            if (index > 0) try children.append(arena, blank());
            for (row, metrics.floor) |cell, floor| {
                if (cell.segments.items.len == 0) continue;
                try children.append(arena, try self.cellWidget(arena, cell, .left, width >= floor));
            }
        }
        const out = try arena.create(view_text.Column);
        out.* = .{ .children = children.items };
        return out.widget().draw(ctx);
    }

    fn measureCell(ctx: vxfw.DrawContext, segments: []const vaxis.Segment) CellMetrics {
        var result: CellMetrics = .{};
        var word_width: usize = 0;
        for (segments) |segment| {
            var iter = ctx.graphemeIterator(segment.text);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(segment.text);
                if (std.mem.eql(u8, bytes, " ")) {
                    result.natural += 1;
                    result.max_word = @max(result.max_word, word_width);
                    word_width = 0;
                } else if (std.mem.eql(u8, bytes, "\t")) {
                    result.natural += 8;
                    result.max_word = @max(result.max_word, word_width);
                    word_width = 0;
                } else {
                    const grapheme_w = ctx.stringWidth(bytes);
                    result.natural += grapheme_w;
                    word_width += grapheme_w;
                    result.max_grapheme = @max(result.max_grapheme, grapheme_w);
                }
            }
        }
        result.max_word = @max(result.max_word, word_width);
        return result;
    }

    fn measureColumns(
        arena: Allocator,
        ctx: vxfw.DrawContext,
        rows: []const []const Runs,
        columns: usize,
    ) Allocator.Error!ColumnMetrics {
        const natural = try arena.alloc(usize, columns);
        const max_word = try arena.alloc(usize, columns);
        const floor = try arena.alloc(usize, columns);
        @memset(natural, 0);
        @memset(max_word, 0);
        @memset(floor, 1);

        for (rows) |row| {
            for (row, 0..) |cell, col| {
                const cell_metrics = measureCell(ctx, cell.segments.items);
                natural[col] = @max(natural[col], cell_metrics.natural);
                max_word[col] = @max(max_word[col], cell_metrics.max_word);
                floor[col] = @max(floor[col], cell_metrics.max_grapheme);
            }
        }

        const min_width = try arena.alloc(usize, columns);
        for (0..columns) |col| {
            natural[col] = @max(natural[col], floor[col]);
            const cap = @min(natural[col], min_col_cap);
            min_width[col] = std.math.clamp(max_word[col], floor[col], cap);
        }
        return .{ .natural = natural, .min_width = min_width, .floor = floor };
    }

    fn allocateWidths(
        arena: Allocator,
        metrics: ColumnMetrics,
        available: usize,
    ) Allocator.Error![]usize {
        const columns = metrics.natural.len;
        std.debug.assert(columns > 0);
        const widths = try arena.alloc(usize, columns);

        var natural_sum: usize = 0;
        var floor_sum: usize = 0;
        for (metrics.natural, metrics.floor) |nat, flr| {
            natural_sum += nat;
            floor_sum += flr;
        }
        std.debug.assert(available >= floor_sum);
        if (natural_sum <= available) {
            @memcpy(widths, metrics.natural);
            return widths;
        }

        const locked = try arena.alloc(bool, columns);
        @memset(locked, false);
        var remaining = available;
        var unlocked = columns;
        var unlocked_floor = floor_sum;

        for (0..columns) |_| {
            if (unlocked == 0) break;
            const fair = remaining / unlocked;
            var locked_any = false;
            for (0..columns) |col| {
                if (locked[col]) continue;
                const extra_over_floor = metrics.natural[col] - metrics.floor[col];
                if (metrics.natural[col] <= fair and extra_over_floor <= remaining - unlocked_floor) {
                    widths[col] = metrics.natural[col];
                    locked[col] = true;
                    remaining -= metrics.natural[col];
                    unlocked -= 1;
                    unlocked_floor -= metrics.floor[col];
                    locked_any = true;
                }
            }
            if (!locked_any) break;
        }

        try allocateUnlocked(arena, widths, metrics, locked, remaining, unlocked_floor);

        var allocated: usize = 0;
        for (widths, metrics.floor, metrics.natural) |w, flr, nat| {
            std.debug.assert(w >= flr);
            std.debug.assert(w <= nat);
            allocated += w;
        }
        std.debug.assert(allocated <= available);
        return widths;
    }

    fn allocateUnlocked(
        arena: Allocator,
        widths: []usize,
        metrics: ColumnMetrics,
        locked: []const bool,
        remaining: usize,
        unlocked_floor: usize,
    ) Allocator.Error!void {
        const columns = widths.len;
        var unlocked_min: usize = 0;
        for (0..columns) |col| {
            if (!locked[col]) unlocked_min += metrics.min_width[col];
        }
        const weights = try arena.alloc(usize, columns);
        const caps = try arena.alloc(usize, columns);
        const use_min = unlocked_min <= remaining;
        const base_widths = if (use_min) metrics.min_width else metrics.floor;
        const upper_widths = if (use_min) metrics.natural else metrics.min_width;
        const base_sum = if (use_min) unlocked_min else unlocked_floor;
        for (0..columns) |col| {
            if (locked[col]) {
                weights[col] = 0;
                caps[col] = 0;
            } else {
                widths[col] = base_widths[col];
                const demand = upper_widths[col] - base_widths[col];
                weights[col] = demand;
                caps[col] = demand;
            }
        }
        try distributeProportional(arena, widths, weights, caps, locked, remaining - base_sum);
    }

    fn distributeProportional(
        arena: Allocator,
        widths: []usize,
        weights: []const usize,
        caps: []usize,
        locked: []const bool,
        surplus: usize,
    ) Allocator.Error!void {
        if (surplus == 0) return;
        const columns = widths.len;
        var total_weight: u128 = 0;
        for (0..columns) |col| {
            if (!locked[col]) total_weight += weights[col];
        }
        var leftover = surplus;
        const remainders = try arena.alloc(u128, columns);
        @memset(remainders, 0);

        if (total_weight > 0) {
            for (0..columns) |col| {
                if (locked[col] or caps[col] == 0) continue;
                const prod = @as(u128, surplus) * @as(u128, weights[col]);
                const share: usize = @intCast(@min(@as(u128, caps[col]), prod / total_weight));
                widths[col] += share;
                caps[col] -= share;
                leftover -= share;
                remainders[col] = prod % total_weight;
            }
        }

        const picked = try arena.alloc(bool, columns);
        @memset(picked, false);
        while (leftover > 0) {
            var best: ?usize = null;
            for (0..columns) |col| {
                if (locked[col] or caps[col] == 0 or picked[col]) continue;
                if (best) |prev| {
                    if (remainders[col] > remainders[prev] or
                        (remainders[col] == remainders[prev] and weights[col] > weights[prev]))
                    {
                        best = col;
                    }
                } else {
                    best = col;
                }
            }
            const col = best orelse {
                @memset(picked, false);
                var any_cap = false;
                for (0..columns) |c| {
                    if (!locked[c] and caps[c] > 0) any_cap = true;
                }
                if (!any_cap) break;
                continue;
            };
            widths[col] += 1;
            caps[col] -= 1;
            picked[col] = true;
            leftover -= 1;
        }
    }

    fn computeBoxHeight(row_heights: []const u16, has_wrapped_body: bool, limit: u16) u16 {
        var total: usize = 1;
        for (row_heights, 0..) |row_h, r_idx| {
            if (r_idx == 1) {
                total += 1;
            } else if (r_idx > 1 and has_wrapped_body) {
                total += 1;
            }
            total += row_h;
        }
        total += 1;
        return @intCast(@min(total, limit));
    }

    fn drawRuleRow(
        surface: *vxfw.Surface,
        y: u16,
        widths: []const usize,
        chars: RuleChars,
        style: vaxis.Style,
    ) void {
        var col: u16 = 0;
        surface.writeCell(col, y, .{ .char = .{ .grapheme = chars.left, .width = 1 }, .style = style });
        col += 1;
        for (widths, 0..) |col_w, idx| {
            if (idx > 0) {
                surface.writeCell(col, y, .{ .char = .{ .grapheme = chars.mid, .width = 1 }, .style = style });
                col += 1;
            }
            for (0..col_w + 2) |_| {
                surface.writeCell(col, y, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = style });
                col += 1;
            }
        }
        surface.writeCell(col, y, .{ .char = .{ .grapheme = chars.right, .width = 1 }, .style = style });
        std.debug.assert(col + 1 == surface.size.width);
    }

    fn drawVerticalBorders(
        surface: *vxfw.Surface,
        y: u16,
        height: u16,
        widths: []const usize,
        style: vaxis.Style,
    ) void {
        for (0..height) |dy| {
            const row = y + @as(u16, @intCast(dy));
            var col: u16 = 0;
            surface.writeCell(col, row, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = style });
            for (widths) |col_w| {
                col += @as(u16, @intCast(col_w)) + 3;
                surface.writeCell(col, row, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = style });
            }
            std.debug.assert(col + 1 == surface.size.width);
        }
    }
};

/// Incrementally parses a growing reply, caching finished blocks and reparsing
/// only the trailing block.
pub const Parse = struct {
    arena: std.heap.ArenaAllocator,
    /// Names this parse of the text: no other parse has the same number.
    number: u32,
    /// A copy of the text that the stable blocks came from.
    stable_text: std.ArrayList(u8) = .empty,
    stable: std.ArrayList(Block) = .empty,
    /// How many of the stable blocks came from an earlier call.
    known: usize = 0,

    /// The number of the last parse that started.
    var last: std.atomic.Value(u32) = .init(0);

    pub fn init(gpa: Allocator) Parse {
        return .{ .arena = .init(gpa), .number = next() };
    }

    fn next() u32 {
        return last.fetchAdd(1, .monotonic) +% 1;
    }

    pub fn deinit(self: *Parse) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The blocks of `text`. The blocks of its last part go to `frame`.
    pub fn blocks(self: *Parse, frame: Allocator, text: []const u8) Allocator.Error![]const Block {
        const kept = self.stable_text.items.len;
        if (kept > text.len or !std.mem.eql(u8, self.stable_text.items, text[0..kept])) {
            // Another text: start again.
            _ = self.arena.reset(.retain_capacity);
            self.stable_text = .empty;
            self.stable = .empty;
            self.number = next();
        }
        self.known = self.stable.items.len;
        const arena = self.arena.allocator();
        const done = self.stable_text.items.len;
        const rest = text[done..];
        const parsed = try markdown.parse(frame, rest, .{ .sources = false });
        const cut = try stableCut(frame, rest, parsed);
        if (cut > 0) {
            std.debug.assert(cut < rest.len);
            const start = self.stable_text.items.len;
            try self.stable_text.appendSlice(arena, rest[0..cut]);
            // The copy grows, so the new part gets a separate copy that never moves.
            const part = try arena.dupe(u8, self.stable_text.items[start..]);
            try self.stable.appendSlice(arena, (try markdown.parse(arena, part, .{ .sources = false })).blocks);
            const tail = try markdown.parse(frame, rest[cut..], .{ .sources = false });
            return std.mem.concat(frame, Block, &.{ self.stable.items, tail.blocks });
        }
        return std.mem.concat(frame, Block, &.{ self.stable.items, parsed.blocks });
    }
};

/// Offset in `rest` where finished blocks end. Blocks before this point cannot
/// change as more bytes stream in.
fn stableCut(frame: Allocator, rest: []const u8, parsed: markdown.Document) Allocator.Error!usize {
    if (parsed.starts.len <= 1) return 0;
    const complete = if (std.mem.findScalarLast(u8, rest, '\n')) |nl| nl + 1 else 0;
    if (complete == 0) return 0;
    if (complete == rest.len) return parsed.starts[parsed.starts.len - 1];
    const last = parsed.starts[parsed.starts.len - 1];
    // An incomplete line after a blank line closes any block before it except
    // a list, which the line could still continue once more bytes arrive.
    if (last == complete and endsWithBlankLine(rest[0..complete]) and parsed.blocks[parsed.blocks.len - 2] != .list) {
        return last;
    }
    if (parsed.starts[1] >= complete) return 0;
    const finished = try markdown.parse(frame, rest[0..complete], .{ .sources = false });
    return if (finished.starts.len > 1) finished.starts[finished.starts.len - 1] else 0;
}

fn endsWithBlankLine(text: []const u8) bool {
    std.debug.assert(text.len > 0);
    std.debug.assert(text[text.len - 1] == '\n');
    const body = text[0 .. text.len - 1];
    const line_start = if (std.mem.findScalarLast(u8, body, '\n')) |nl| nl + 1 else 0;
    return std.mem.findNone(u8, body[line_start..], " \t\r") == null;
}

fn testContext(arena: Allocator, width: u16) vxfw.DrawContext {
    return .{ .arena = arena, .min = .{}, .max = .{ .width = width, .height = null }, .cell_size = .{} };
}

fn rowText(arena: Allocator, surface: vxfw.Surface, row: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < surface.size.width) {
        const cell = cellAt(surface, col, row) orelse {
            try out.append(arena, ' ');
            col += 1;
            continue;
        };
        try out.appendSlice(arena, cell.char.grapheme);
        col += @max(cell.char.width, 1);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

const default_theme = &themes.default;

fn drawText(arena: Allocator, text: []const u8, width: u16) !vxfw.Surface {
    return (try widget(arena, text, default_theme, null, .{}, .join, false)).draw(testContext(arena, width));
}

test "markup shows as styles, not as its characters" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(
        arena,
        "# Title\n\nSome **bold**, *it*, `code` and [a link](https://example.com).",
        80,
    );
    try testing.expectEqualStrings("Title", try rowText(arena, surface, 0));
    try testing.expect(cellAt(surface, 0, 0).?.style.bold);
    try testing.expectEqual(default_theme.heading.fg, cellAt(surface, 0, 0).?.style.fg);
    try testing.expectEqualStrings("", try rowText(arena, surface, 1));
    try testing.expectEqualStrings("Some bold, it, code and a link.", try rowText(arena, surface, 2));
    try testing.expect(cellAt(surface, 5, 2).?.style.bold);
    try testing.expect(cellAt(surface, 11, 2).?.style.italic);
    try testing.expectEqual(default_theme.code.fg, cellAt(surface, 15, 2).?.style.fg);
    const link = cellAt(surface, 26, 2).?;
    try testing.expectEqualStrings("https://example.com", link.link.uri);
    try testing.expectEqual(vaxis.Style.Underline.single, link.style.ul_style);

    // Subheadings and table headers use theme.strong rather than hardcoded bold.
    var custom = themes.default;
    const strong_fg: vaxis.Color = .{ .rgb = .{ 0xec, 0xef, 0xf4 } };
    custom.strong = .{ .fg = strong_fg, .italic = true };
    const sub = try (try widget(arena, "### Sub\n\n| Col |\n| --- |\n| val |", &custom, null, .{}, .join, false)).draw(
        .{ .arena = arena, .min = .{}, .max = .{ .width = 40, .height = null }, .cell_size = .{} },
    );
    try testing.expectEqual(strong_fg, cellAt(sub, 0, 0).?.style.fg);
    try testing.expect(cellAt(sub, 0, 0).?.style.italic);
    try testing.expect(!cellAt(sub, 0, 0).?.style.bold);
    try testing.expectEqual(strong_fg, cellAt(sub, 2, 3).?.style.fg);
    try testing.expect(cellAt(sub, 2, 3).?.style.italic);
}

test "paragraph wraps at width while soft breaks join lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(arena, "one two\nthree", 40);
    try testing.expectEqualStrings("one two three", try rowText(arena, surface, 0));
    const narrow = try drawText(arena, "one two three", 8);
    try testing.expectEqualStrings("one two", try rowText(arena, narrow, 0));
    try testing.expectEqualStrings("three", try rowText(arena, narrow, 1));
}

test "rows match the drawn height of each kind of block" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const cases = [_][]const u8{
        "a\nb\nc\nd\ne\nf",
        "Some prose that runs long enough to wrap twice at this width, with words of uneven length.",
        "First paragraph.\n\nSecond paragraph,\nwith a soft break.",
        "# Heading\n\nBody text.\n\n### Smaller heading that wraps at a narrow width",
        "- one\n- two that is long enough to wrap under its bullet\n  - nested item\n- three",
        "- loose\n\n- list",
        "1. one\n2. two\n3. three\n4. four\n5. five\n6. six\n7. seven\n8. eight\n9. nine\n10. ten that wraps here",
        "- [ ] task\n- [x] done task with a long description",
        "```zig\nconst x = 1;\n\nconst long_name = some_function(argument_one, argument_two);\n```",
        "```\nplain\n```",
        "> quoted text that is long enough to wrap\n>\n> second quote paragraph",
        "Above\n\n---\n\nBelow",
        "| a | b |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |",
        "Text with `code`, **bold** and [a link](https://example.com/a/very/long/path) that wraps.",
        "Line one  \nhard break",
        "",
    };
    for (cases) |text| {
        for ([_]u16{ 20, 40, 80 }) |width| {
            const surface = try drawText(arena, text, width);
            testing.expectEqual(@as(u32, surface.size.height), try rowCount(arena, text, width, .join)) catch |err| {
                std.debug.print("width {d}: {s}\n", .{ width, text });
                return err;
            };
        }
    }
    const kept = try (try widget(arena, "one\ntwo\nthree", default_theme, null, .{}, .keep, false))
        .draw(testContext(arena, 40));
    try testing.expectEqual(@as(u32, kept.size.height), try rowCount(arena, "one\ntwo\nthree", 40, .keep));
}

test "lists hang wrapped lines under text and nest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(arena, "- first item wraps\n- second\n  - inner", 12);
    try testing.expectEqualStrings("\u{2022} first item", try rowText(arena, surface, 0));
    try testing.expectEqualStrings("  wraps", try rowText(arena, surface, 1));
    try testing.expectEqualStrings("\u{2022} second", try rowText(arena, surface, 2));
    try testing.expectEqualStrings("  \u{2013} inner", try rowText(arena, surface, 3));

    const ordered = try drawText(arena, "9. nine\n10. ten", 20);
    try testing.expectEqualStrings(" 9. nine", try rowText(arena, ordered, 0));
    try testing.expectEqualStrings("10. ten", try rowText(arena, ordered, 1));
}

test "markdown list bullets and task checkboxes render as vector icons when icons are enabled" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    var palette: ui_spinner.Palette = .{};

    const doc = "- plain\n  - nested\n- [ ] todo\n- [x] done";
    const built = try widgetWithVisuals(
        arena,
        doc,
        &themes.default,
        null,
        .{},
        .join,
        false,
        .{ .icons = &icons, .palette = &palette },
    );
    const surface = try built.draw(.{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 30, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    const b0 = cellAt(surface, 0, 0).?.image orelse return error.TestUnexpectedResult;
    const b1 = cellAt(surface, 2, 1).?.image orelse return error.TestUnexpectedResult;
    const c0 = cellAt(surface, 0, 2).?.image orelse return error.TestUnexpectedResult;
    const c1 = cellAt(surface, 0, 3).?.image orelse return error.TestUnexpectedResult;
    try testing.expect(b0.img_id != b1.img_id);
    try testing.expect(c0.img_id != c1.img_id);
    try testing.expectStringStartsWith(try rowText(arena, surface, 2), "   todo");
    try testing.expectStringStartsWith(try rowText(arena, surface, 3), "   done");
}

test "code blocks preserve lines with language while quotes get a gutter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(arena, "```zig\nconst a = 1;\n  b();\n```\n\n> quoted\n\n---", 30);
    try testing.expectEqualStrings("zig", try rowText(arena, surface, 0));
    try testing.expect(cellAt(surface, 0, 0).?.style.dim);
    try testing.expectEqualStrings("  const a = 1;", try rowText(arena, surface, 1));
    try testing.expectEqualStrings("    b();", try rowText(arena, surface, 2));
    try testing.expectEqualStrings("\u{2502} quoted", try rowText(arena, surface, 4));
    try testing.expectEqualStrings("\u{2500}", cellAt(surface, 0, 6).?.char.grapheme);
    try testing.expectEqualStrings("\u{2500}", cellAt(surface, 29, 6).?.char.grapheme);
}

fn rowDisplayWidth(ctx: vxfw.DrawContext, text: []const u8) usize {
    return ctx.stringWidth(text);
}

test "narrow table fits naturally with box borders and alignment" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const text = "| name | size |\n| --- | ---: |\n| a.zig | 12 |\n| b | 3 |";
    const wide = try drawText(arena, text, 40);
    try testing.expectEqual(@as(u16, 6), wide.size.height);
    try testing.expectEqualStrings("┌───────┬──────┐", try rowText(arena, wide, 0));
    try testing.expectEqualStrings("│ name  │ size │", try rowText(arena, wide, 1));
    try testing.expectEqualStrings("├───────┼──────┤", try rowText(arena, wide, 2));
    try testing.expectEqualStrings("│ a.zig │   12 │", try rowText(arena, wide, 3));
    try testing.expectEqualStrings("│ b     │    3 │", try rowText(arena, wide, 4));
    try testing.expectEqualStrings("└───────┴──────┘", try rowText(arena, wide, 5));
    try testing.expect(cellAt(wide, 2, 1).?.style.bold);
    try testing.expectEqual(default_theme.decoration, cellAt(wide, 0, 0).?.style);
    try testing.expectEqual(default_theme.decoration, cellAt(wide, 0, 1).?.style);
    try testing.expectEqual(default_theme.decoration, cellAt(wide, 8, 3).?.style);
}

test "wide table allocates widths proportionally and wraps cells inside box borders" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const text =
        \\| Group | Fields | Actual owner / lifetime |
        \\| --- | --- | --- |
        \\| Env | `cwd`, `env`, `home`, `config_dir` | Process lifetime; immutable after startup initialization |
        \\| Host | `socket_path`, `pid`, `listen_fd` | Session daemon; stays alive across client reconnects |
        \\| Call | `id`, `name`, `args`, `result_buf` | Tool invocation; freed once tool result is recorded |
        \\| Turn | `messages`, `usage`, `tool_calls`, `stream_buf` | Per-turn arena reset when the assistant finishes |
    ;

    for ([_]u16{ 80, 100, 120 }) |max_width| {
        const surface = try drawText(arena, text, max_width);
        const ctx = testContext(arena, max_width);
        try testing.expect(surface.size.width <= max_width);
        try testing.expect(surface.size.height >= 8);

        const top = try rowText(arena, surface, 0);
        const bottom = try rowText(arena, surface, surface.size.height - 1);
        try testing.expectStringStartsWith(top, "┌");
        try testing.expectStringEndsWith(top, "┐");
        try testing.expectStringStartsWith(bottom, "└");
        try testing.expectStringEndsWith(bottom, "┘");

        const table_width = rowDisplayWidth(ctx, top);
        try testing.expect(table_width <= max_width);

        var sep_cols: [4]u16 = undefined;
        var sep_count: usize = 0;
        for (0..surface.size.width) |c| {
            const g = (cellAt(surface, @intCast(c), 0) orelse continue).char.grapheme;
            if (std.mem.eql(u8, g, "┌") or std.mem.eql(u8, g, "┬") or std.mem.eql(u8, g, "┐")) {
                sep_cols[sep_count] = @intCast(c);
                sep_count += 1;
            }
        }
        try testing.expectEqual(@as(usize, 4), sep_count);
        try testing.expectEqual(@as(u16, 8), sep_cols[1]);

        var divider_rows: usize = 0;
        for (0..surface.size.height) |r| {
            const line = try rowText(arena, surface, @intCast(r));
            try testing.expectEqual(table_width, rowDisplayWidth(ctx, line));
            try testing.expect(std.mem.find(u8, line, "Group:") == null);
            const left = cellAt(surface, 0, @intCast(r)).?.char.grapheme;
            if (std.mem.eql(u8, left, "├")) {
                divider_rows += 1;
                try testing.expectEqualStrings("┼", cellAt(surface, sep_cols[1], @intCast(r)).?.char.grapheme);
                try testing.expectEqualStrings("┼", cellAt(surface, sep_cols[2], @intCast(r)).?.char.grapheme);
                try testing.expectEqualStrings("┤", cellAt(surface, sep_cols[3], @intCast(r)).?.char.grapheme);
            } else if (std.mem.eql(u8, left, "│")) {
                for (sep_cols) |sc| {
                    const border = cellAt(surface, sc, @intCast(r)).?;
                    try testing.expectEqualStrings("│", border.char.grapheme);
                    try testing.expectEqual(default_theme.decoration, border.style);
                }
            }
        }
        if (max_width == 80) {
            try testing.expectEqual(@as(usize, 4), divider_rows);
            try testing.expectEqual(@as(usize, 80), table_width);
        }
    }
}

test "table alignment applies to single-line and wrapped lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const single = "| L | C | R |\n| :--- | :---: | ---: |\n| a | hi | 7 |\n| abcd | center | 12345 |";
    const s = try drawText(arena, single, 60);
    try testing.expectEqualStrings("│ L    │   C    │     R │", try rowText(arena, s, 1));
    try testing.expectEqualStrings("│ a    │   hi   │     7 │", try rowText(arena, s, 3));
    try testing.expectEqualStrings("│ abcd │ center │ 12345 │", try rowText(arena, s, 4));

    const wrapped = "| L | C | R |\n| :--- | :---: | ---: |\n| ab cd | ef gh | ij kl |";
    const w = try drawText(arena, wrapped, 22);
    try testing.expectEqualStrings("│ L    │  C   │    R │", try rowText(arena, w, 1));
    try testing.expectEqualStrings("│ ab   │  ef  │   ij │", try rowText(arena, w, 3));
    try testing.expectEqualStrings("│ cd   │  gh  │   kl │", try rowText(arena, w, 4));
}

test "table preserves inline styles and wide unicode alignment while wrapping" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const md =
        \\| Col | Content |
        \\| --- | --- |
        \\| style | **bold** and `code` and [link](https://example.com) |
        \\| wide | 日本語テスト 漢字 |
    ;
    const surface = try drawText(arena, md, 30);
    const ctx = testContext(arena, 30);
    const top = try rowText(arena, surface, 0);
    const table_width = rowDisplayWidth(ctx, top);
    try testing.expect(table_width <= 30);

    var saw_bold = false;
    var saw_code = false;
    var saw_link = false;
    var saw_cjk = false;
    for (0..surface.size.height) |r| {
        const line = try rowText(arena, surface, @intCast(r));
        try testing.expectEqual(table_width, rowDisplayWidth(ctx, line));
        for (0..surface.size.width) |c| {
            const cell = cellAt(surface, @intCast(c), @intCast(r)) orelse continue;
            if (r >= 3 and cell.style.bold and std.mem.eql(u8, cell.char.grapheme, "b")) saw_bold = true;
            if (r >= 3 and cell.style.fg.eql(default_theme.code.fg) and std.mem.eql(u8, cell.char.grapheme, "c")) {
                saw_code = true;
            }
            if (std.mem.eql(u8, cell.link.uri, "https://example.com")) saw_link = true;
            if (std.mem.eql(u8, cell.char.grapheme, "日")) {
                try testing.expectEqual(@as(u8, 2), cell.char.width);
                saw_cjk = true;
            }
        }
    }
    try testing.expect(saw_bold);
    try testing.expect(saw_code);
    try testing.expect(saw_link);
    try testing.expect(saw_cjk);
}

test "empty cells, header-only tables, and extremely narrow widths render cleanly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const header_only = try drawText(arena, "| a | b |\n| --- | --- |", 30);
    try testing.expectEqual(@as(u16, 3), header_only.size.height);
    try testing.expectEqualStrings("┌───┬───┐", try rowText(arena, header_only, 0));
    try testing.expectEqualStrings("│ a │ b │", try rowText(arena, header_only, 1));
    try testing.expectEqualStrings("└───┴───┘", try rowText(arena, header_only, 2));

    const empty_cells = try drawText(arena, "| a | b |\n| --- | --- |\n|  | x |\n|  |  |", 30);
    try testing.expectEqual(@as(u16, 6), empty_cells.size.height);
    try testing.expectEqualStrings("│   │ x │", try rowText(arena, empty_cells, 3));
    try testing.expectEqualStrings("│   │   │", try rowText(arena, empty_cells, 4));

    const wide_chars = "| A | B | C |\n| --- | --- | --- |\n| 日本 | hello world | `code` |";
    for ([_]u16{ 0, 1, 2, 4, 8, 12, 13, 14 }) |w| {
        const narrow = try drawText(arena, wide_chars, w);
        try testing.expect(narrow.size.width <= w);
    }

    const wrapped_header = "| Long Header Title | Value |\n| --- | ---: |\n| item | 42 |";
    const hdr = try drawText(arena, wrapped_header, 20);
    try testing.expect(hdr.size.width <= 20);
    try testing.expectEqualStrings("│ Long     │ Value │", try rowText(arena, hdr, 1));
    try testing.expectEqualStrings("│ Header   │       │", try rowText(arena, hdr, 2));
    try testing.expectEqualStrings("│ Title    │       │", try rowText(arena, hdr, 3));
    try testing.expectEqualStrings(
        "├──────────┼───────┤",
        try rowText(arena, hdr, 4),
    );
    try testing.expectEqualStrings("│ item     │    42 │", try rowText(arena, hdr, 5));

    const clipped_ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = 4 },
        .cell_size = .{},
    };
    const clipped = try (try widget(arena, wrapped_header, default_theme, null, .{}, .join, false)).draw(clipped_ctx);
    try testing.expectEqual(@as(u16, 4), clipped.size.height);
    for (clipped.children) |child| {
        try testing.expect(child.origin.row + child.surface.size.height <= clipped.size.height);
    }
}

test "a growing reply parses its finished blocks once and its last block each time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parse: Parse = .init(testing.allocator);
    defer parse.deinit();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "# One\n\npara");
    const first = try parse.blocks(arena, text.items);
    try testing.expectEqual(2, first.len);
    try testing.expectEqualStrings("# One\n\n", parse.stable_text.items);

    // The text moves when it grows; the finished blocks do not need it.
    var moved: std.ArrayList(u8) = .empty;
    try moved.appendSlice(arena, text.items);
    try moved.appendSlice(arena, "graph\n\n- item\n");
    @memset(text.items, 'x');
    const second = try parse.blocks(arena, moved.items);
    try testing.expectEqual(3, second.len);
    try testing.expectEqualStrings("# One\n\nparagraph\n\n", parse.stable_text.items);
    try testing.expectEqualStrings("One", second[0].heading.content[0].text.text);
    try testing.expectEqualStrings("paragraph", second[1].paragraph[0].text.text);
    try testing.expectEqualStrings(try toHtmlOf(arena, moved.items), try markdown.toHtml(arena, second));

    // Another text starts again.
    const other = try parse.blocks(arena, "plain");
    try testing.expectEqual(1, other.len);
    try testing.expectEqualStrings("plain", other[0].paragraph[0].text.text);
}

test "parsing a reply of 2000 lines holds at most 3 MB" {
    var counting = CountingAllocator.init(testing.allocator);

    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    for (0..250) |_| try reply.appendSlice(testing.allocator,
        \\# A heading
        \\
        \\A paragraph with `code` and a [link](https://example.com).
        \\
        \\- a list item
        \\- another item
        \\
        \\```zig
        \\const value = 1;
        \\```
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena_state.deinit();
    const document = try markdown.parse(arena_state.allocator(), reply.items, .{});
    try testing.expect(document.blocks.len >= 1000);
    try testing.expect(counting.counts().peak <= 3 << 20);
}

test "a streamed reply parses to the same blocks as all of it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const reply =
        \\# Title
        \\
        \\**Tests:** some *text* that
        \\goes on.
        \\
        \\```zig
        \\const a = 1;
        \\
        \\const b = 2;
        \\```
        \\
        \\- one
        \\- two
        \\
        \\  more of two
        \\
        \\| a | b |
        \\| - | - |
        \\| 1 | 2 |
        \\foo | bar
        \\
        \\foo
        \\| a | b |
        \\| -x
        \\
        \\foo
        \\***x
        \\
        \\1. first
        \\   - sub
        \\
        \\2. second
        \\
        \\- x
        \\
        \\* y
        \\
        \\> quoted
        \\-x
    ++ "\n\n\tcode\n\nlast line";
    const Example = struct { markdown: []const u8 };
    const examples = try std.json.parseFromSliceLeaky(
        []const Example,
        arena,
        @embedFile("../testdata/commonmark/spec.json"),
        .{ .ignore_unknown_fields = true },
    );
    const texts = try arena.alloc([]const u8, examples.len + 1);
    texts[0] = reply;
    for (examples, texts[1..]) |example, *text| text.* = example.markdown;
    var frame_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer frame_state.deinit();
    for (texts) |text| {
        var parse: Parse = .init(testing.allocator);
        defer parse.deinit();
        for (0..text.len + 1) |end| {
            _ = frame_state.reset(.retain_capacity);
            const frame = frame_state.allocator();
            const prefix = text[0..end];
            errdefer std.debug.print("at {d}, stable {d}:\n{s}\n", .{ end, parse.stable_text.items.len, prefix });
            try testing.expectEqualStrings(
                try toHtmlOf(frame, prefix),
                try markdown.toHtml(frame, try parse.blocks(frame, prefix)),
            );
        }
    }
}

test "a streamed reply finishes each block once the next one starts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parse: Parse = .init(testing.allocator);
    defer parse.deinit();

    _ = try parse.blocks(arena, "**A** one\n\n**B**");
    try testing.expectEqual(1, parse.stable.items.len);
    _ = try parse.blocks(arena, "**A** one\n\n**B** two\n\n* c\n\n");
    try testing.expectEqual(2, parse.stable.items.len);
    // The list goes on, so it is not finished.
    _ = try parse.blocks(arena, "**A** one\n\n**B** two\n\n* c\n\n* d\n");
    try testing.expectEqual(2, parse.stable.items.len);
    // An incomplete line after a list could still continue it.
    _ = try parse.blocks(arena, "**A** one\n\n**B** two\n\n* c\n\n* d\n\ne");
    try testing.expectEqual(2, parse.stable.items.len);
    _ = try parse.blocks(arena, "**A** one\n\n**B** two\n\n* c\n\n* d\n\ne\n");
    try testing.expectEqual(3, parse.stable.items.len);
    try testing.expect(!parse.stable.items[2].list.tight);
}

fn toHtmlOf(arena: Allocator, text: []const u8) ![]const u8 {
    return markdown.toHtml(arena, (try markdown.parse(arena, text, .{})).blocks);
}

test "fenced lua block highlights keywords and unknown info string stays plain" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const lua_md = "```lua\nlocal x = 1\n```";
    const lua_surface = try (try widget(arena, lua_md, default_theme, &languages, .{}, .join, false)).draw(
        testContext(arena, 40),
    );
    // Row 0 is the "lua" info label; row 1 is "  local x = 1" (indented by 2).
    const kw_cell = cellAt(lua_surface, 2, 1).?;
    try testing.expectEqualStrings("l", kw_cell.char.grapheme);
    try testing.expectEqual(default_theme.syntaxStyle(.keyword).fg, kw_cell.style.fg);

    const unknown_md = "```unknownlang\nlocal x = 1\n```";
    const plain_surface = try (try widget(arena, unknown_md, default_theme, &languages, .{}, .join, false)).draw(
        testContext(arena, 40),
    );
    const plain_cell = cellAt(plain_surface, 2, 1).?;
    try testing.expectEqualStrings("l", plain_cell.char.grapheme);
    try testing.expectEqual(default_theme.code_block.fg, plain_cell.style.fg);
}

test "blockquote bar and horizontal rule emit vector placements when icons are active" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();

    const md = "> quoted line\n\n---";
    const surface = try (try widgetWithVisuals(
        arena,
        md,
        default_theme,
        null,
        .{},
        .join,
        false,
        .{ .icons = &icons },
    )).draw(testContext(arena, 30));

    const quote_cell = cellAt(surface, 0, 0).?;
    try testing.expect(quote_cell.image != null);
    try testing.expectEqual(@as(?u16, 1), quote_cell.image.?.options.size.?.cols);

    const rule_cell = cellAt(surface, 0, 2).?;
    try testing.expect(rule_cell.image != null);
    try testing.expectEqual(@as(?u16, 30), rule_cell.image.?.options.size.?.cols);
    try testing.expect(quote_cell.image.?.img_id != rule_cell.image.?.img_id);
}

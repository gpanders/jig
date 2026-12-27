//! Draws Markdown blocks in the terminal with the styles of a theme.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const CountingAllocator = @import("../../base/CountingAllocator.zig");
const trace = @import("../../base/trace.zig");
const markdown = @import("../../markdown/markdown.zig");
const Block = markdown.Block;
const Inline = markdown.Inline;
const source = @import("../../markdown/source.zig");
const protocol_content = @import("../../protocol/content.zig");
const helpers = @import("../../testing.zig");
const Conversions = @import("../Conversions.zig");
const tui_icons = @import("../icons.zig");
const test_png = @import("../images.zig").test_png;
const mermaid_canvas = @import("../mermaid/canvas.zig");
const syntax = @import("../text/syntax.zig");
const view_diagram = @import("diagram.zig");
const Memo = @import("Memo.zig");
const selections = @import("selection.zig");
const cellAt = @import("testing.zig").cellAt;
const imageAt = @import("testing.zig").imageAt;
const view_text = @import("text.zig");
const themes = @import("theme.zig");
const merge = @import("theme.zig").merge;
const Theme = @import("theme.zig").Theme;

/// Optional vector rendering context for high-res Markdown rules, quote bars,
/// and Mermaid Glass Layer diagrams.
pub const Visuals = struct {
    /// Whether no more text follows.
    complete: bool = true,
    icons: ?*tui_icons.Icons = null,
    diagrams: ?*mermaid_canvas.Cache = null,
    conversions: ?*Conversions = null,
    palette: *const vaxis.Palette = &.{},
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
        .complete = visuals.complete,
        .diagrams = visuals.diagrams,
        .conversions = visuals.conversions,
        .palette = visuals.palette,
    };
    if (sources) {
        const origin = try arena.create(source.Origin);
        origin.* = .{ .text = text, .nodes = document.nodes };
        ctx.origin = origin;
    }
    return column(arena, document.blocks, ctx, true);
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
        .complete = visuals.complete,
        .diagrams = visuals.diagrams,
        .conversions = visuals.conversions,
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

/// A code block in the form that a converter returned, or as code until then.
const Converted = struct {
    conversions: *Conversions,
    language: []const u8,
    text: source.Text,
    /// Whether the block's text is final.
    ready: bool,
    code: Block.Code,
    ctx: Context,

    fn widget(self: *const Converted) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const Converted = @ptrCast(@alignCast(ptr));
        const form = if (self.ready) self.conversions.find(self.language, self.text.text) else null;
        return (try self.shownForm(ctx.arena, form)).measure(ctx);
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Converted = @ptrCast(@alignCast(ptr));
        const form = if (self.ready) try self.conversions.draw(self.language, self.text.text) else null;
        return (try self.shownForm(ctx.arena, form)).draw(ctx);
    }

    fn shownForm(self: *const Converted, arena: Allocator, form: ?Conversions.Form) Allocator.Error!vxfw.Widget {
        const converted = switch (form orelse return blockWidget(arena, .{ .code = self.code }, self.ctx)) {
            .picture => |picture| try picture.widget(arena),
            .text => |text| try self.textWidgetOf(arena, text.mime, try arena.dupe(u8, text.data)),
            .content => null,
        } orelse return blockWidget(arena, .{ .code = self.code }, self.ctx);
        const rendered: ?selections.Rendered = if (self.ctx.origin) |origin|
            .{ .origin = origin, .pieces = self.text.pieces }
        else
            null;
        return selections.wholeRegion(arena, self.text.text, converted, rendered);
    }

    fn textWidgetOf(
        self: *const Converted,
        arena: Allocator,
        mime: []const u8,
        text: []const u8,
    ) Allocator.Error!?vxfw.Widget {
        var ctx = self.ctx;
        ctx.origin = null;
        if (std.mem.eql(u8, mime, protocol_content.mime_mermaid)) {
            return view_diagram.parseWidget(arena, text, ctx.theme, .{
                .cache = ctx.diagrams,
                .palette = ctx.palette,
            });
        }
        if (std.mem.eql(u8, mime, protocol_content.mime_markdown)) {
            return try column(arena, (try markdown.parse(arena, text, .{ .sources = false })).blocks, ctx, true);
        }
        const trimmed = std.mem.trimEnd(u8, text, "\n");
        if (trimmed.len == 0) return null;
        const info = if (std.mem.eql(u8, mime, protocol_content.mime_diff)) "diff" else "";
        const style = merge(ctx.base, ctx.theme.code_block);
        return try shownCode(arena, .{ .text = trimmed, .pieces = &.{} }, info, style, ctx);
    }
};

/// A block whose surface is memoized.
const MemoBlock = struct {
    memo: *Memo,
    id: Memo.Id,
    /// The parse that the block came from.
    parse: u32,
    block: Block,
    ctx: Context,

    fn widget(self: *const MemoBlock) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const MemoBlock = @ptrCast(@alignCast(ptr));
        return (try blockWidget(ctx.arena, self.block, self.ctx)).measure(ctx);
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
    complete: bool = true,
    languages: ?*syntax.Languages = null,
    base: vaxis.Style,
    breaks: Breaks = .join,
    /// How many lists hold this one.
    depth: usize = 0,
    /// Source origin for copying rendered Markdown.
    origin: ?*const source.Origin = null,
    icons: ?*tui_icons.Icons = null,
    diagrams: ?*mermaid_canvas.Cache = null,
    conversions: ?*Conversions = null,
    palette: *const vaxis.Palette = &.{},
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
        return .{ .userdata = &instance, .drawFn = draw, .measureFn = measure };
    }

    fn measure(_: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        return .{
            .width = ctx.max.width orelse ctx.min.width,
            .height = @min(1, ctx.max.height orelse 1),
        };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        return .{
            .size = try measure(ptr, ctx),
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
            const info_trimmed = std.mem.trim(u8, code.info.text, " \t");
            if (ctx.conversions) |conversions| if (end > 0 and conversions.lists(info_trimmed)) {
                const converted = try arena.create(Converted);
                converted.* = .{
                    .conversions = conversions,
                    .language = info_trimmed,
                    .text = text,
                    .ready = code.closed or ctx.complete,
                    .code = code,
                    .ctx = ctx,
                };
                converted.ctx.conversions = null;
                return converted.widget();
            };
            if (std.ascii.eqlIgnoreCase(info_trimmed, "mermaid") and end > 0) {
                if (try view_diagram.parseWidget(arena, text.text, theme, .{
                    .cache = ctx.diagrams,
                    .palette = ctx.palette,
                })) |diagram_widget| {
                    return diagram_widget;
                }
            }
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
            };
            return quote.widget();
        },
        .list => |list| {
            const bullets = [_][]const u8{ "\u{2022} ", "\u{2013} ", "\u{25aa} " };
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
            rule.* = .{ .style = theme.decoration };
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
        .link, .image => |target| try appendInlines(
            arena,
            runs,
            if (piece == .image and target.content.len == 0) &.{.{ .text = .{
                .text = target.url,
                .pieces = &.{},
            } }} else target.content,
            merge(style, theme.link),
            if (piece == .image and link.uri.len > 0) link else .{ .uri = target.url },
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
    palette: *const vaxis.Palette = &.{},

    fn widget(self: *const IconPrefix) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw, .measureFn = measure };
    }

    fn measure(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const IconPrefix = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return .{};
        const pad_left = self.cols + 1;
        if (width > pad_left) if (self.icons) |cache| {
            const color = tui_icons.styleForeground(self.style, self.palette);
            if (try cache.resolveCols(self.icon_name, self.cols, color, self.palette, ctx.cell_size) != null) {
                const padding: vxfw.Padding = .{ .child = self.child, .padding = .{ .left = pad_left } };
                const padded = try padding.measure(ctx);
                if (padded.height == 0) return .{};
                return padded;
            }
        };
        const pref: view_text.Prefixed = .{
            .prefix = self.fallback,
            .repeat = false,
            .style = self.style,
            .child = self.child,
        };
        return pref.widget().measure(ctx);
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

    fn widget(self: *const QuoteBar) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const QuoteBar = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return .{};
        if (width <= 2) return self.child.measure(ctx);
        const body = try self.child.measure(ctx.withConstraints(
            .{ .width = width - 2, .height = 0 },
            .{ .width = width - 2, .height = ctx.max.height },
        ));
        if (body.height == 0) return .{};
        return .{ .width = body.width + 2, .height = body.height };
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
        for (0..body.size.height) |row| {
            bar.writeCell(0, @intCast(row), .{
                .char = .{ .grapheme = "\u{2502}", .width = 1 },
                .style = self.style,
            });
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

    fn widget(self: *const Rule) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Rule = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        if (width == 0) return vxfw.Surface.empty(self.widget());
        const surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = width, .height = 1 });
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

    fn restart(self: *Parse) void {
        _ = self.arena.reset(.retain_capacity);
        self.stable_text = .empty;
        self.stable = .empty;
        self.number = next();
    }

    /// The blocks of `text`. The blocks of its last part go to `frame`.
    pub fn blocks(self: *Parse, frame: Allocator, text: []const u8) Allocator.Error![]const Block {
        const kept = self.stable_text.items.len;
        if (kept > text.len or !std.mem.eql(u8, self.stable_text.items, text[0..kept])) {
            self.restart();
        }
        const trace_span = trace.begin("markdown.parse");
        defer trace_span.end();
        self.known = self.stable.items.len;
        const arena = self.arena.allocator();
        const done = self.stable_text.items.len;
        const rest = text[done..];
        const parsed = try markdown.parse(frame, rest, .{ .sources = false });
        if (parsed.has_definitions and done > 0) {
            self.restart();
            return self.blocks(frame, text);
        }
        const cut = try markdown.finishedLength(frame, rest, parsed);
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

fn testContext(arena: Allocator, width: u16) vxfw.DrawContext {
    return .{ .arena = arena, .min = .{}, .max = .{ .width = width, .height = null }, .now = .zero, .cell_size = .{} };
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
        .{ .arena = arena, .min = .{}, .max = .{ .width = 40, .height = null }, .now = .zero, .cell_size = .{} },
    );
    try testing.expectEqual(strong_fg, cellAt(sub, 0, 0).?.style.fg);
    try testing.expect(cellAt(sub, 0, 0).?.style.italic);
    try testing.expect(!cellAt(sub, 0, 0).?.style.bold);
    try testing.expectEqual(strong_fg, cellAt(sub, 2, 3).?.style.fg);
    try testing.expect(cellAt(sub, 2, 3).?.style.italic);
}

test "an image in a link opens the target of the link" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const surface = try drawText(arena_state.allocator(), "[![a cat](cat.png)](page)", 60);
    try testing.expectEqualStrings("page", cellAt(surface, 0, 0).?.link.uri);
}

test "an image shows as a link with its description or its URL" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const surface = try drawText(arena, "see ![a cat](cat.png) and ![](dog.png)", 60);
    try testing.expectEqualStrings("see a cat and dog.png", try rowText(arena, surface, 0));
    try testing.expectEqualStrings("cat.png", cellAt(surface, 4, 0).?.link.uri);
    try testing.expectEqualStrings("dog.png", cellAt(surface, 14, 0).?.link.uri);
}

test "paragraph wraps at width while soft breaks join lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(arena, "one two\nthree", 40);
    try testing.expectEqualStrings("one two three", try rowText(arena, surface, 0));
    const narrow = try drawText(arena, "one two three", 8);
    try testing.expectEqualStrings("one two", try rowText(arena, narrow, 0));
    try testing.expectEqualStrings("three", try rowText(arena, narrow, 1));
}

test "measure matches the drawn size of each kind of block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
            for ([_]Breaks{ .join, .keep }) |breaks| {
                const rendered = try widget(arena, text, default_theme, null, .{}, breaks, false);
                rendered.expectMeasureMatchesDraw(testContext(arena, width)) catch |err| {
                    std.debug.print("{t} width {d}: {s}\n", .{ breaks, width, text });
                    return err;
                };
            }
        }
    }
}

test "lists hang wrapped lines under text and nest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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

test "markdown task checkboxes render as vector icons while list bullets stay unicode" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    var palette: vaxis.Palette = .{};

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
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    });
    const b0 = cellAt(surface, 0, 0).?;
    const b1 = cellAt(surface, 2, 1).?;
    try testing.expectEqual(null, imageAt(surface, 0, 0));
    try testing.expectEqual(null, imageAt(surface, 2, 1));
    try testing.expectEqualStrings("\u{2022}", b0.char.grapheme);
    try testing.expectEqualStrings("\u{2013}", b1.char.grapheme);
    const c0 = imageAt(surface, 0, 2) orelse return error.TestUnexpectedResult;
    const c1 = imageAt(surface, 0, 3) orelse return error.TestUnexpectedResult;
    try testing.expect(c0.img_id != c1.img_id);
    try testing.expectStringStartsWith(try rowText(arena, surface, 2), "   todo");
    try testing.expectStringStartsWith(try rowText(arena, surface, 3), "   done");
}

test "code blocks preserve lines with language while quotes get a gutter" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
        .now = .zero,
        .cell_size = .{},
    };
    const clipped = try (try widget(arena, wrapped_header, default_theme, null, .{}, .join, false)).draw(clipped_ctx);
    try testing.expectEqual(@as(u16, 4), clipped.size.height);
    for (clipped.children) |child| {
        try testing.expect(child.origin.row + child.surface.size.height <= clipped.size.height);
    }
}

test "a growing reply parses its finished blocks once and its last block each time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    try testing.expectEqualStrings(try toHtmlOf(arena, moved.items), try markdown.toHtml(arena, second, .{}));

    // Another text starts again.
    const other = try parse.blocks(arena, "plain");
    try testing.expectEqual(1, other.len);
    try testing.expectEqualStrings("plain", other[0].paragraph[0].text.text);
}

test "parsing a reply of 2000 lines holds at most 3 MB" {
    var counting: CountingAllocator = .init(testing.allocator);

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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
        @embedFile("../../markdown/testdata/spec.json"),
        .{ .ignore_unknown_fields = true },
    );
    const texts = try arena.alloc([]const u8, examples.len + 1);
    texts[0] = reply;
    for (examples, texts[1..]) |example, *text| text.* = example.markdown;
    var frame_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
                try markdown.toHtml(frame, try parse.blocks(frame, prefix), .{}),
            );
        }
    }
}

test "a streamed reply finishes each block once the next one starts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    return markdown.toHtml(arena, (try markdown.parse(arena, text, .{})).blocks, .{});
}

test "fenced lua block highlights keywords and unknown info string stays plain" {
    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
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
    try testing.expectEqual(null, imageAt(surface, 0, 0));
    try testing.expectEqualStrings("\u{2502}", quote_cell.char.grapheme);

    const rule_cell = cellAt(surface, 0, 2).?;
    try testing.expectEqual(null, imageAt(surface, 0, 2));
    try testing.expectEqualStrings("\u{2500}", rule_cell.char.grapheme);
}

test "fenced mermaid diagram renders as Glass Layer diagram and unsupported types fall back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.unicode);

    var diagrams: mermaid_canvas.Cache = .init(testing.allocator);
    defer diagrams.deinit();

    const md = "```mermaid\nflowchart LR\n  A[Start] --> B[Finish]\n```";
    var ctx = testContext(arena, 60);
    ctx.cell_size = .{ .width = 10, .height = 20 };
    const surface = try (try widgetWithVisuals(
        arena,
        md,
        default_theme,
        null,
        .{},
        .join,
        false,
        .{ .diagrams = &diagrams },
    )).draw(ctx);

    const frame: selections.Frame = try .init(arena, &.{.{ .surface = surface }});
    try testing.expectEqual(@as(usize, 2), frame.regions.len);
    const img = imageAt(surface, 0, 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i32, -1), img.z_index);

    const unsupported = "```mermaid\npie title Share\n  \"A\" : 10\n```";
    const fallback = try (try widgetWithVisuals(
        arena,
        unsupported,
        default_theme,
        null,
        .{},
        .join,
        false,
        .{ .diagrams = &diagrams },
    )).draw(ctx);
    try testing.expectEqual(@as(?vaxis.ImageList.Entry, null), imageAt(fallback, 0, 0));
    const label_cell = cellAt(fallback, 0, 0).?;
    try testing.expectEqualStrings("m", label_cell.char.grapheme);
}

test "a converted code block shows as a picture that copies as its source" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.unicode);

    var conversions: Conversions = .init(testing.allocator);
    defer conversions.deinit();
    _ = try conversions.useActions(&.{.{
        .name = "convert",
        .label = "",
        .params = &.{.{ .name = "lang", .options = &.{.{ .label = "dot" }} }},
    }});
    _ = conversions.setColors(.{ .theme_mode = .dark });

    const md = "one\n\n```dot\na -> b\n```\n\ntwo";
    var ctx = testContext(arena, 60);
    ctx.cell_size = .{ .width = 1, .height = 1 };
    const visuals: Visuals = .{ .conversions = &conversions };
    const built = try widgetWithVisuals(arena, md, default_theme, null, .{}, .join, true, visuals);
    const before = try built.draw(ctx);
    try testing.expectEqual(null, imageAt(before, 0, 2));
    conversions.next().?.state = .{ .open = .{ .id = 1 } };
    const png = "{\"mime\":\"image/png\",\"data\":\"" ++ test_png ++ "\"}";
    try testing.expectEqual(true, try conversions.settle(1, .{ .block = png }));

    const surface = try built.draw(ctx);
    try testing.expectEqual((try built.measure(ctx)).height, surface.size.height);
    try testing.expect(imageAt(surface, 0, 2) != null);
    const frame: selections.Frame = try .init(arena, &.{.{ .surface = surface }});
    try testing.expectEqual(3, frame.regions.len);
    const picture: selections.Selection = .{ .anchor = .{ .row = 2, .col = 0 }, .head = .{ .row = 2, .col = 1 } };
    const code_frame: selections.Frame = try .init(arena, &.{.{ .surface = before }});
    const code: selections.Selection = .{ .anchor = .{ .row = 3, .col = 0 }, .head = .{ .row = 3, .col = 59 } };
    for ([_]selections.Copy{ .rendered, .source }) |how| {
        const copied = try frame.text(arena, picture, how);
        try testing.expectEqualStrings("a -> b", copied);
        try testing.expectEqualStrings(try code_frame.text(arena, code, how), copied);
    }
    const all: selections.Selection = .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 6, .col = 2 } };
    try testing.expectEqualStrings(md, try frame.text(arena, all, .source));
}

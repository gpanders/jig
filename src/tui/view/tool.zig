//! Tool call layout: collapsed summary row and expanded call/result box.
//! Pre-rendered blocks come from the core, keeping the view tool-agnostic.

const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const source_map = @import("../../markdown/source.zig");
const content = @import("../../protocol/content.zig");
const Block = content.Block;
const ui_status = @import("../../protocol/status.zig");
const clipboard = @import("../clipboard.zig");
const Conversions = @import("../Conversions.zig");
const folding = @import("../folds.zig");
const tui_icons = @import("../icons.zig");
const mermaid_canvas = @import("../mermaid/canvas.zig");
const AnimMark = @import("../options.zig").AnimMark;
const Look = @import("../options.zig").Look;
const syntax = @import("../text/syntax.zig");
const transcripts = @import("../transcript.zig");
const body_view = @import("body.zig");
const CopyButton = @import("copy_button.zig");
const gutters = @import("gutter.zig");
const keycaps = @import("keycaps.zig");
const view_markdown = @import("markdown.zig");
const Memo = @import("Memo.zig");
const mouse_view = @import("mouse.zig");
const view_sections = @import("sections.zig");
const selections = @import("selection.zig");
const cellAt = @import("testing.zig").cellAt;
const imageAt = @import("testing.zig").imageAt;
const view_text = @import("text.zig");
const Column = view_text.Column;
const segmentsOfBase = view_text.segmentsOfBase;
const text = view_text.text;
const themes = @import("theme.zig");
const Theme = @import("theme.zig").Theme;

/// The mark of a tool call's state, for the gutter. It is blank while an animation overlays it.
pub fn mark(tool: *const transcripts.ToolResult, look: *const Look) gutters.Mark {
    return switch (tool.visualState()) {
        .pending => animOrStatic(look.pending),
        .running => animOrStatic(look.running),
        .background => animOrStatic(look.background),
        .ok => look.done,
        .failed => look.failed,
    };
}

fn animOrStatic(anim: AnimMark) gutters.Mark {
    if (anim.animated()) return .{ .glyph = " ", .style = anim.style };
    return .{
        .glyph = anim.text,
        .style = anim.style,
        .icon = tui_icons.pulseIconName(anim.text),
        .icon_cols = 1,
    };
}

/// Lays out a tool call to the right of the gutter: one row when collapsed, or
/// a boxed call and result when expanded (including while running). Expanded
/// bodies clamp to `options.rows` from the call's scroll offset unless toggled
/// to show all rows. Running calls show elapsed time at `now_ms`.
pub fn widget(
    arena: std.mem.Allocator,
    tool: *const transcripts.ToolResult,
    theme: *const Theme,
    now_ms: i64,
    options: Options,
) std.mem.Allocator.Error!vxfw.Widget {
    const header = try arena.create(Header);
    header.* = .{
        .tool = tool,
        .theme = theme,
        .now_ms = now_ms,
        .children = options.children,
        .presentation = options.presentation,
        .place = options.place,
        .icons = options.icons,
        .palette = options.palette,
    };
    if (tool.open) {
        const call = try arena.create(OpenCall);
        call.* = .{ .header = header, .region = .{
            .body = .{
                .tool = tool,
                .theme = theme,
                .languages = options.languages,
                .sources = options.sources,
                .icons = options.icons,
                .diagrams = options.diagrams,
                .conversions = options.conversions,
                .palette = options.palette,
                .place = options.place,
            },
            .rows = if (options.rows == 0) 0 else @min(options.rows, max_box_height),
            .scroll = tool.scroll,
            .full = tool.full or options.whole or options.rows == 0,
            .scope = options.scope,
            .place = options.place,
            .theme = theme,
            .icons = options.icons,
            .palette = options.palette,
        } };
        return call.widget();
    }
    return header.widget();
}

/// Memoized layout parts for an expanded call: result body and call header.
pub const body_part = std.math.maxInt(u32);
const call_part = body_part - 1;

/// How the open body of a call shows.
pub const Options = struct {
    presentation: transcripts.ToolPresentation = .icon,
    /// The most rows it shows. 0 shows all.
    rows: u16 = 0,
    /// Memoizes the body as a part of the item.
    scope: ?Memo.Scope = null,
    /// Where the call is, for the wheel to scroll its body.
    place: ?Place = null,
    /// Shows all of the body, as wide as it is in a box.
    whole: bool = false,
    /// Direct nested calls under this tool call.
    children: u32 = 0,
    /// Optional syntax highlighting languages for Markdown code fences.
    languages: ?*syntax.Languages = null,
    /// Whether rendered Markdown records source spans for copy-as-source selection.
    sources: bool = false,
    /// Optional vector icon cache for rendering tool icons beside tool names.
    icons: ?*tui_icons.Icons = null,
    /// Optional Mermaid Glass Layer diagram cache.
    diagrams: ?*mermaid_canvas.Cache = null,
    conversions: ?*Conversions = null,
    /// Terminal color palette used to tint vector icons.
    palette: *const vaxis.Palette = &.{},
};

/// Draws `header` above `body` wrapped in the same rounded box used by open tool calls.
pub fn framed(
    arena: std.mem.Allocator,
    active_theme: *const Theme,
    header: vxfw.Widget,
    body: vxfw.Widget,
) std.mem.Allocator.Error!vxfw.Widget {
    const out = try arena.create(Framed);
    out.* = .{ .theme = active_theme, .header = header, .body = body };
    return out.widget();
}

const Framed = struct {
    theme: *const Theme,
    header: vxfw.Widget,
    body: vxfw.Widget,

    fn widget(self: *const Framed) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Framed = @ptrCast(@alignCast(ptr));
        const head = try self.header.draw(ctx);
        const width = ctx.max.width orelse head.size.width;
        if (width < 5) {
            const body = try self.body.draw(ctx);
            const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
                .{ .origin = .{ .row = 0, .col = 0 }, .surface = head },
                .{ .origin = .{ .row = head.size.height, .col = 0 }, .surface = body },
            });
            return .{
                .size = .{
                    .width = @max(head.size.width, body.size.width),
                    .height = head.size.height + body.size.height,
                },
                .widget = self.widget(),
                .buffer = &.{},
                .children = children,
            };
        }
        const inner = width - 4;
        const body = try self.body.draw(ctx.withConstraints(
            .{ .width = inner, .height = 0 },
            .{ .width = inner, .height = null },
        ));
        const style = self.theme.decoration;
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 6);
        children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = head });
        const top = head.size.height;
        children.appendAssumeCapacity(.{
            .origin = .{ .row = top, .col = 0 },
            .surface = try Region.line(ctx.arena, width, .{ "\u{256d}", "\u{2500}", "\u{256e}" }, style),
        });
        const body_row = top + 1;
        if (body.size.height > 0) {
            try Region.sides(ctx.arena, &children, width, body_row, body.size.height, style);
            children.appendAssumeCapacity(.{ .origin = .{ .row = body_row, .col = 2 }, .surface = body });
        }
        const bottom = body_row + body.size.height;
        children.appendAssumeCapacity(.{
            .origin = .{ .row = bottom, .col = 0 },
            .surface = try Region.line(ctx.arena, width, .{ "\u{2570}", "\u{2500}", "\u{256f}" }, style),
        });
        return .{
            .size = .{ .width = width, .height = bottom + 1 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }
};

pub const box_strip_columns = Region.strip_columns;
pub const box_columns = Region.columns;
pub const max_box_height: u16 = std.math.maxInt(u16) - 2;

pub fn drawBoxLine(
    arena: std.mem.Allocator,
    width: u16,
    parts: [3][]const u8,
    style: vaxis.Style,
) std.mem.Allocator.Error!vxfw.Surface {
    return Region.line(arena, width, parts, style);
}

pub fn drawLeftBorder(
    arena: std.mem.Allocator,
    visible: u16,
    style: vaxis.Style,
) std.mem.Allocator.Error!vxfw.Surface {
    const left_side = try vxfw.Surface.init(arena, Region.decoration, .{ .width = 1, .height = visible });
    @memset(left_side.buffer, .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = style });
    return left_side;
}

pub fn drawRightBorder(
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
    var bar = try vxfw.Surface.init(ctx.arena, Region.decoration, .{ .width = 1, .height = visible });
    @memset(bar.buffer, .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = style });
    if (visible > 0 and max_scroll > 0) {
        const thumb = Region.thumbOf(visible, height, scroll);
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

pub fn writeBorderLabel(surface: vxfw.Surface, col: u16, label: []const u8, style: vaxis.Style) void {
    Region.writeOn(surface, col, label, style);
}

pub fn fitText(ctx: vxfw.DrawContext, text_in: []const u8, columns: usize) []const u8 {
    return fit(ctx, text_in, columns);
}

pub fn oneLineBlock(arena: std.mem.Allocator, block: Block) std.mem.Allocator.Error!Block {
    return oneLine(arena, block);
}

pub fn boxDecoration() vxfw.Widget {
    return Region.decoration;
}

/// Visible row slice of a boxed body: starting row offset and count.
pub const Scrolled = struct {
    scroll: u32,
    max: u32,
    rows: u16,
    /// The row of the box above the first row of the body.
    top: u16,
};

/// Scroll state for a boxed tool body, or null if `surface` is not a scrolled
/// box. `top` is the border or divider row directly above the body; one bottom
/// border row follows the body.
pub fn scrolledOf(surface: vxfw.Surface) ?Scrolled {
    if (surface.widget.drawFn != Region.typeErasedDrawFn) return null;
    const region: *const Region = @ptrCast(@alignCast(surface.widget.userdata));
    if (region.max == 0) return null;
    return .{
        .scroll = @min(region.scroll, region.max),
        .max = region.max,
        .rows = region.visible,
        .top = region.start - 1,
    };
}

/// A call in the transcript.
pub const Place = view_sections.Place;

/// The index of the call when `widget` is its open body, which the wheel
/// scrolls.
pub fn callOf(widget_in: vxfw.Widget, rows: u8) ?usize {
    if (widget_in.drawFn != Region.typeErasedDrawFn) return null;
    const region: *Region = @ptrCast(@alignCast(widget_in.userdata));
    const place = region.place orelse return null;
    region.wheel_rows = rows;
    return place.index;
}

/// Expanded body of a tool call: full call arguments (when omitted from the
/// row) and/or result output.
const Body = struct {
    tool: *const transcripts.ToolResult,
    theme: *const Theme,
    part: Part = .both,
    languages: ?*syntax.Languages = null,
    sources: bool = false,
    icons: ?*tui_icons.Icons,
    diagrams: ?*mermaid_canvas.Cache,
    conversions: ?*Conversions,
    palette: *const vaxis.Palette,
    place: ?Place = null,

    const Part = enum { call, result, both };

    fn visuals(self: *const Body) view_markdown.Visuals {
        return .{
            .icons = self.icons,
            .diagrams = self.diagrams,
            .conversions = self.conversions,
            .palette = self.palette,
            .complete = !self.tool.streaming,
        };
    }

    fn sectionOptions(self: *const Body) view_sections.Options {
        return .{
            .theme = self.theme,
            .languages = self.languages,
            .sources = self.sources,
            .diff_bg = diffBg(self.theme, self.palette),
            .place = self.place,
            .visuals = self.visuals(),
        };
    }

    fn append(
        self: *const Body,
        arena: std.mem.Allocator,
        out: *std.ArrayList(vxfw.Widget),
    ) std.mem.Allocator.Error!void {
        const tool = self.tool;
        const theme = self.theme;
        if (self.part != .result) {
            if (tool.call_sections.len > 0) {
                try out.append(arena, try view_sections.widget(
                    arena,
                    tool.call_expanded,
                    tool.call_tokens,
                    tool.call_sections,
                    self.sectionOptions(),
                ));
            } else if (tool.call_markdown and tool.call_expanded.text.len > 0) {
                try out.append(arena, try view_markdown.widgetWithVisuals(
                    arena,
                    tool.call_expanded.text,
                    theme,
                    self.languages,
                    .{},
                    .join,
                    self.sources,
                    self.visuals(),
                ));
            } else if (tool.call_expanded.runs.len > 0) {
                if (try view_text.layoutStyledWithDiffBg(
                    arena,
                    tool.call_expanded,
                    tool.call_tokens,
                    theme,
                    diffBg(theme, self.palette),
                )) |call| try out.append(arena, call);
            } else if (longCall(tool)) {
                // The row shows only the first line of a long call.
                if (try view_text.layout(arena, tool.call, theme)) |call| try out.append(arena, call);
            }
        }
        if (self.part != .call) {
            if (tool.streams()) {
                if (try view_text.layoutStyled(
                    arena,
                    try shownResult(arena, tool),
                    &.{},
                    theme,
                )) |expanded| try out.append(arena, expanded);
            } else if (tool.held != .running) {
                if (tool.sections.len > 0) {
                    var section_opts = self.sectionOptions();
                    section_opts.pictures = tool.pictures;
                    try out.append(arena, try view_sections.widget(
                        arena,
                        tool.expanded,
                        tool.tokens,
                        tool.sections,
                        section_opts,
                    ));
                } else {
                    if (tool.markdown and tool.expanded.text.len > 0) {
                        try out.append(arena, try view_markdown.widgetWithVisuals(
                            arena,
                            tool.expanded.text,
                            theme,
                            self.languages,
                            .{},
                            .join,
                            self.sources,
                            self.visuals(),
                        ));
                    } else if (try view_text.layoutStyledWithDiffBg(
                        arena,
                        tool.expanded,
                        tool.tokens,
                        theme,
                        diffBg(theme, self.palette),
                    )) |expanded| try out.append(arena, expanded);
                    for (tool.pictures) |picture| {
                        if (picture.hidden) continue;
                        try out.append(arena, try picture.widget(arena));
                    }
                }
            }
        }
    }

    /// The output of a call that streams, or else its result.
    fn shownResult(
        arena: std.mem.Allocator,
        tool: *const transcripts.ToolResult,
    ) std.mem.Allocator.Error!Block {
        if (!tool.streams()) return tool.expanded;
        const output = std.mem.cutSuffix(u8, tool.output.items, "\n") orelse tool.output.items;
        // Duplicate into the frame arena so mid-batch tool_output/tool_result updates cannot invalidate drawn cells.
        const copy = try arena.dupe(u8, output);
        const runs = try arena.dupe(Block.Run, &.{.{ .start = 0, .len = @intCast(copy.len), .style = .{} }});
        return .{ .text = copy, .runs = runs };
    }

    pub fn layout(
        self: *const Body,
        ctx: vxfw.DrawContext,
        width: u16,
        _: ?Memo.Scope,
    ) std.mem.Allocator.Error!vxfw.Surface {
        var children: std.ArrayList(vxfw.Widget) = .empty;
        try self.append(ctx.arena, &children);
        const column = try ctx.arena.create(Column);
        column.* = .{ .children = children.items };
        return column.widget().draw(ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = null },
        ));
    }
};

/// The tints behind added and removed lines of a diff.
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

/// The row of an open call over its body. The body is laid out first, so
/// the row can show whether the body is taller than its limit.
const OpenCall = struct {
    header: *Header,
    region: Region,

    fn widget(self: *const OpenCall) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *OpenCall = @ptrCast(@alignCast(ptr));
        const body = try self.region.draw(ctx);
        if (self.region.taller and self.region.full) self.header.collapse = self.region.place;
        const row = try self.header.draw(ctx);
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = row },
            .{ .origin = .{ .row = 1, .col = 0 }, .surface = body },
        });
        return .{
            .size = .{ .width = row.size.width, .height = 1 + body.size.height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }
};

/// An open call's button: the height toggle or a part's copy icon.
const Button = struct {
    place: Place,
    action: Action,

    const Action = union(enum) { toggle_full, copy: transcripts.ToolResult.Part };

    fn at(
        arena: std.mem.Allocator,
        place: Place,
        action: Action,
        origin: struct { row: u16 = 0, col: usize },
        button_width: u16,
    ) std.mem.Allocator.Error!vxfw.SubSurface {
        const button = try arena.create(Button);
        button.* = .{ .place = place, .action = action };
        return .{
            .origin = .{ .row = origin.row, .col = @intCast(origin.col) },
            .surface = .{
                .size = .{ .width = button_width, .height = 1 },
                .widget = mouse_view.clickable(Button, button, .{ .click = click }),
                .buffer = &.{},
                .children = &.{},
            },
        };
    }

    fn click(self: *Button, ctx: *vxfw.EventContext) !void {
        switch (self.action) {
            .toggle_full => _ = self.place.transcript.toggleFull(self.place.index),
            .copy => |part| {
                const items = self.place.transcript.items.items;
                if (self.place.index >= items.len or items[self.place.index] != .tool) return;
                try copyPart(ctx, items[self.place.index].tool, part);
                self.place.transcript.markToolCopied(self.place.index, part);
            },
        }
    }
};

/// Copies a part of the call. Markdown also copies as HTML.
fn copyPart(ctx: *vxfw.EventContext, tool: *const transcripts.ToolResult, part: transcripts.ToolResult.Part) !void {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source, const markdown = switch (part) {
        .call => .{ try typedCall(arena, tool), tool.call_markdown },
        .output => .{ try wholeOutput(arena, tool), tool.markdown and !tool.streams() },
    };
    const copy = std.mem.trimEnd(u8, source, "\n");
    if (copy.len == 0) return;
    const whole = [_]source_map.Span{.{ .start = 0, .end = @intCast(copy.len) }};
    const copied: selections.Copied = .{ .text = copy, .markdown = if (markdown) &whole else &.{} };
    try ctx.copyItems(try clipboard.items(arena, copied));
}

/// The call's output with every part open.
fn wholeOutput(arena: std.mem.Allocator, tool: *const transcripts.ToolResult) std.mem.Allocator.Error![]const u8 {
    if (tool.streams() or tool.held == .running or !folding.anyFoldable(tool.source)) return tool.shownOutput();
    const whole = try body_view.render(arena, null, tool.source);
    return whole.block.text;
}

/// The call's text without its prompt, line numbers, and trailing notes.
fn typedCall(arena: std.mem.Allocator, tool: *const transcripts.ToolResult) std.mem.Allocator.Error![]const u8 {
    var block = tool.call_expanded;
    if (block.runs.len == 0) return tool.call.text;
    var typed_len = tool.call_typed_len;
    if (folding.anyFoldable(tool.call_source)) {
        const whole = try body_view.render(arena, null, tool.call_source);
        block = whole.block;
        typed_len = whole.typed_len;
    }
    const limit = if (typed_len > 0) typed_len else block.text.len;
    var out: std.ArrayList(u8) = .empty;
    for (block.runs) |run| {
        if (run.start >= limit) break;
        if (!run.style.prefix) try out.appendSlice(arena, block.slice(run));
    }
    return out.items;
}

const ActionKind = enum { stop, background, other };

fn actionKind(name: []const u8) ActionKind {
    if (std.mem.eql(u8, name, "tool_stop")) return .stop;
    if (std.mem.eql(u8, name, "tool_background")) return .background;
    return .other;
}

const ActionButton = struct {
    place: Place,
    action_index: usize,

    fn widget(self: *ActionButton) vxfw.Widget {
        return mouse_view.clickable(ActionButton, self, .{ .click = click, .hover = hover });
    }

    fn hover(self: *ActionButton, _: *vxfw.EventContext) !void {
        self.place.transcript.tool_action_hover = .{
            .index = self.place.index,
            .action_index = self.action_index,
        };
    }

    fn click(self: *ActionButton, _: *vxfw.EventContext) !void {
        const transcript = self.place.transcript;
        if (self.place.index >= transcript.items.items.len) return;
        const tool = switch (transcript.items.items[self.place.index]) {
            .tool => |tool| tool,
            else => return,
        };
        if (self.action_index >= tool.action_hints.len) return;
        transcript.tool_action_click = .{
            .call_id = tool.id,
            .action = tool.action_hints[self.action_index].name,
        };
    }
};

/// Draws an expanded body inside a box. Bodies taller than `rows` scroll from
/// `scroll` with a right-border scrollbar unless expanded to full height. When
/// both `call` and `result` are present, a horizontal divider separates them
/// and `call` takes at most the rows left after reserving up to half of `rows`
/// for `result`.
const Region = struct {
    body: Body,
    rows: u16,
    scroll: u32,
    full: bool,
    scope: ?Memo.Scope,
    place: ?Place,
    theme: *const Theme,
    icons: ?*tui_icons.Icons,
    palette: *const vaxis.Palette,
    /// The largest offset, from the last layout.
    max: u32 = 0,
    wheel_rows: u8 = mouse_view.wheel_scroll.amount,
    /// Whether the body is taller than `rows`, from the last layout.
    taller: bool = false,
    /// The rows of the box that the body shows in, from the last layout.
    visible: u16 = 0,
    /// The row of the box where the body starts, from the last layout.
    start: u16 = 1,

    /// The columns between the body and the right border, which hold the copy
    /// buttons.
    const strip_columns = CopyButton.icon_cols + 1;
    /// The columns of the box, its left padding, and the strip.
    const columns = 3 + strip_columns;

    fn widget(self: *const Region) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
            .eventHandler = typeErasedEventHandler,
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Region = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *const Region = @ptrCast(@alignCast(ptr));
        const mouse = switch (event) {
            .mouse => |mouse| mouse,
            else => return,
        };
        const place = self.place orelse return;
        const items = place.transcript.items.items;
        if (place.index >= items.len) return;
        const tool = switch (items[place.index]) {
            .tool => |tool| tool,
            else => return,
        };
        if (self.max == 0) return;
        const now = @min(tool.scroll, self.max);
        const next: u32 = switch (mouse.button) {
            .wheel_up => now -| self.wheel_rows,
            .wheel_down => blk: {
                if (now == self.max and (tool.state != .running or tool.scroll == std.math.maxInt(u32))) {
                    return;
                }
                const stepped = now +| self.wheel_rows;
                break :blk if (stepped >= self.max and tool.state == .running)
                    std.math.maxInt(u32)
                else
                    @min(stepped, self.max);
            },
            else => return,
        };
        if (next == now and tool.scroll == next) return;
        tool.scroll = next;
        ctx.consumeAndRedraw();
    }

    // Reserve room for OpenCall's header row and the transcript's separator row.
    fn draw(self: *Region, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const plain: vxfw.Widget = .{ .userdata = self, .drawFn = typeErasedDrawFn };
        const width = ctx.max.width orelse return vxfw.Surface.empty(plain);
        if (width <= columns) return vxfw.Surface.empty(plain);
        const inner = width - columns;
        const tool = self.body.tool;
        const shows_call = tool.call_expanded.runs.len > 0 or tool.call_sections.len > 0 or longCall(tool);
        const call = if (shows_call)
            try self.layoutPart(ctx, inner, .call, call_part, .{ tool.call_expanded.text, tool.call.text, "" })
        else
            vxfw.Surface.empty(plain);
        const result_text = tool.shownOutput();
        const result = try self.layoutPart(ctx, inner, .result, body_part, .{ "", "", result_text });
        const above = call.size.height;
        const height: u32 = @as(u32, above) + result.size.height;
        if (height == 0) return vxfw.Surface.empty(plain);
        self.max = 0;
        const cap: u16 = if (self.rows == 0) max_box_height else self.rows;
        if (above > 0 and result.size.height > 0) {
            const call_max: u16 = cap -| @min(result.size.height, cap / 2);
            const call_visible: u16 = if (self.full) above else @min(above, call_max);
            const result_limit: u16 = cap -| call_visible;
            self.taller = self.rows > 0 and (above > call_max or result.size.height > result_limit);
            const result_visible: u16 = if (self.full) result.size.height else @min(result.size.height, result_limit);
            return self.boxed(
                ctx,
                width,
                .{ .surface = call, .visible = call_visible },
                result,
                result_visible,
                .output,
            );
        }
        const shown = if (above > 0) call else result;
        const body_kind: transcripts.ToolResult.Part = if (above > 0) .call else .output;
        self.taller = self.rows > 0 and shown.size.height > cap;
        const visible: u16 = if (self.full) shown.size.height else @min(shown.size.height, cap);
        return self.boxed(ctx, width, null, shown, visible, body_kind);
    }

    fn layoutPart(
        self: *Region,
        ctx: vxfw.DrawContext,
        width: u16,
        part: Body.Part,
        id: u32,
        texts: [3][]const u8,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const body = try ctx.arena.create(Body);
        body.* = self.body;
        body.part = part;
        const scope = self.scope orelse return body.layout(ctx, width, null);
        return scope.memo.memoize(
            .{ .item = scope.id.item, .part = id },
            .{
                .width = width,
                .width_method = scope.memo.width_method,
                .texts = texts,
                .held = if (part == .result) self.body.tool.held else .none,
                .revision = self.body.tool.revision,
            },
            ctx,
            width,
            body,
        );
    }

    const Head = struct {
        surface: vxfw.Surface,
        visible: u16,
    };

    /// Box with an optional `head` section above `visible` scrolled rows of `body`.
    /// The right border marks the visible rows of `body`.
    fn boxed(
        self: *Region,
        ctx: vxfw.DrawContext,
        width: u16,
        head: ?Head,
        body: vxfw.Surface,
        requested_visible: u16,
        body_kind: transcripts.ToolResult.Part,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const style = self.theme.decoration;
        const strip_col = width - 1 - strip_columns;
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 15);
        const top_line = try line(ctx.arena, width, .{ "\u{256d}", "\u{2500}", "\u{256e}" }, style);
        children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = top_line });
        var row: u16 = 1;
        if (head) |part| {
            const head_visible = @min(part.visible, max_box_height -| 3);
            try sides(ctx.arena, &children, width, row, head_visible, style);
            if (head_visible < part.surface.size.height) {
                const clipped_head = try ctx.arena.dupe(vxfw.SubSurface, &.{
                    .{ .origin = .{ .row = 0, .col = 1 }, .surface = part.surface },
                });
                children.appendAssumeCapacity(.{
                    .origin = .{ .row = row, .col = 1 },
                    .surface = selections.clip(.{ .width = width - 2, .height = head_visible }, clipped_head),
                });
            } else {
                children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = 2 }, .surface = part.surface });
            }
            if (head_visible > 0) {
                if (try self.copyButton(ctx, .call, row, strip_col, .{})) |button| {
                    children.appendAssumeCapacity(button);
                }
            }
            row += head_visible;
            const mid_line = try line(ctx.arena, width, .{ "\u{251c}", "\u{2500}", "\u{2524}" }, style);
            if (head_visible < part.surface.size.height) {
                const hidden = part.surface.size.height - head_visible;
                const label = try ctx.arena.print(" {d} more {s} ", .{
                    hidden,
                    if (hidden == 1) "line" else "lines",
                });
                if (label.len < width -| 4) writeOn(mid_line, 2, label, self.theme.role(.muted));
            }
            children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = 0 }, .surface = mid_line });
            row += 1;
        }
        const visible = @min(requested_visible, max_box_height -| (row + 1));
        const height = body.size.height;
        self.visible = visible;
        self.max = height -| visible;
        const scroll: u16 = @intCast(@min(self.scroll, self.max));
        const clipped = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = -@as(i17, scroll), .col = 1 }, .surface = body },
        });
        self.start = row;
        if (visible > 0) {
            const left_side = try vxfw.Surface.init(ctx.arena, decoration, .{ .width = 1, .height = visible });
            @memset(left_side.buffer, .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = style });
            children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = 0 }, .surface = left_side });
        }
        var strip = try vxfw.Surface.init(ctx.arena, decoration, .{ .width = strip_columns, .height = visible });
        const bar = try self.rightBorder(ctx, visible, height, scroll, style);
        try paintDiffMargins(
            ctx.arena,
            &children,
            body,
            scroll,
            visible,
            row,
            diffBg(self.theme, self.palette),
            &strip,
        );
        children.appendAssumeCapacity(.{
            .origin = .{ .row = row, .col = 1 },
            .surface = selections.clip(.{ .width = width - 2, .height = visible }, clipped),
        });
        children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = strip_col }, .surface = strip });
        children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = width - 1 }, .surface = bar });
        if (visible > 0 and (body_kind == .call or self.body.tool.shownOutput().len > 0)) {
            const bg = if (body_kind == .output) strip.buffer[0].style.bg else .default;
            if (try self.copyButton(ctx, body_kind, row, strip_col, .{ .bg = bg })) |button| {
                children.appendAssumeCapacity(button);
            }
        }
        const bot_line = try line(ctx.arena, width, .{ "\u{2570}", "\u{2500}", "\u{256f}" }, style);
        children.appendAssumeCapacity(.{ .origin = .{ .row = row + visible, .col = 0 }, .surface = bot_line });
        if (self.taller) try self.footer(ctx, &children, bot_line, row + visible);
        return .{
            .size = .{ .width = width, .height = row + visible + 1 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    fn rightBorder(
        self: *const Region,
        ctx: vxfw.DrawContext,
        visible: u16,
        height: u16,
        scroll: u16,
        style: vaxis.Style,
    ) std.mem.Allocator.Error!vxfw.Surface {
        return drawRightBorder(ctx, visible, height, scroll, self.max, self.theme, self.icons, self.palette, style);
    }

    /// Copy button for `part` in the strip on row `row` of the box.
    fn copyButton(
        self: *const Region,
        ctx: vxfw.DrawContext,
        part: transcripts.ToolResult.Part,
        row: u16,
        col: u16,
        bg: vaxis.Style,
    ) std.mem.Allocator.Error!?vxfw.SubSurface {
        const place = self.place orelse return null;
        const placed = try CopyButton.resolve(self.icons, self.theme, self.palette, ctx.cell_size, .{
            .idle_color = tui_icons.styleForeground(self.theme.decoration, self.palette),
            .feedback = self.body.tool.copied.get(part),
        });
        const cols = CopyButton.icon_cols;
        var button = try Button.at(ctx.arena, place, .{ .copy = part }, .{ .row = row, .col = col }, cols);
        const cells = try ctx.arena.alloc(vaxis.Cell, cols);
        var style = self.theme.decoration;
        if (bg.bg != .default) style.bg = bg.bg;
        @memset(cells, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        if (placed) |icon| {
            try button.surface.addImage(ctx.arena, icon.image(0, 0));
        } else {
            cells[cells.len - 1].char.grapheme = "\u{29c9}";
        }
        button.surface.buffer = cells;
        return button;
    }

    /// Writes the output's line count and the height toggle on `border`, the
    /// bottom row of the box. A narrow box shows less of them.
    fn footer(
        self: *const Region,
        ctx: vxfw.DrawContext,
        children: *std.ArrayList(vxfw.SubSurface),
        border: vxfw.Surface,
        row: u16,
    ) std.mem.Allocator.Error!void {
        const muted = self.theme.role(.muted);
        const room = border.size.width -| 4;
        const long = if (self.full) " show less \u{2195} " else " show all \u{2195} ";
        const labels = [_][]const u8{ long, " \u{2195} " };
        const toggle = for (labels) |label| {
            if (ctx.stringWidth(label) <= room) break label;
        } else return;
        const toggle_width: u16 = @intCast(ctx.stringWidth(toggle));
        const toggle_col = border.size.width - 2 - toggle_width;
        writeOn(border, toggle_col, toggle, muted);
        if (self.place) |place| children.appendAssumeCapacity(
            try Button.at(ctx.arena, place, .toggle_full, .{ .row = row, .col = toggle_col }, toggle_width),
        );
        const lines = lineCount(self.body.tool) orelse return;
        const count = try ctx.arena.print(" {d} {s} ", .{ lines, if (lines == 1) "line" else "lines" });
        if (count.len + toggle_width < room) writeOn(border, 2, count, muted);
    }

    fn writeOn(surface: vxfw.Surface, col: u16, label: []const u8, style: vaxis.Style) void {
        var at: usize = col;
        var it = std.unicode.Utf8View.initUnchecked(label).iterator();
        while (it.nextCodepointSlice()) |grapheme| : (at += 1) {
            surface.buffer[at] = .{ .char = .{ .grapheme = grapheme, .width = 1 }, .style = style };
        }
    }

    /// Shown output line count, or null for a diff or empty output.
    fn lineCount(tool: *const transcripts.ToolResult) ?usize {
        const output = std.mem.trimEnd(u8, tool.shownOutput(), "\n");
        if (output.len == 0) return null;
        if (!tool.streams()) for (tool.expanded.runs) |run| {
            if (run.style.prefix and (run.style.role == .added or run.style.role == .removed)) return null;
        };
        return std.mem.countScalar(u8, output, '\n') + 1;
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
            for (strip.buffer[r * strip_columns ..][0..strip_columns]) |*blank| blank.style.bg = cell.style.bg;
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

    /// The left and right sides of a part of the box, `height` rows from `row`.
    fn sides(
        arena: std.mem.Allocator,
        out: *std.ArrayList(vxfw.SubSurface),
        width: u16,
        row: u16,
        height: u16,
        style: vaxis.Style,
    ) std.mem.Allocator.Error!void {
        const side = try vxfw.Surface.init(arena, decoration, .{ .width = 1, .height = height });
        @memset(side.buffer, .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = style });
        out.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = 0 }, .surface = side });
        out.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = width - 1 }, .surface = side });
    }

    const decoration_tag: u8 = 0;
    const decoration: vxfw.Widget = .{ .userdata = @constCast(&decoration_tag), .drawFn = drawNothing };

    fn drawNothing(_: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        return .{ .size = .{}, .widget = decoration, .buffer = &.{}, .children = &.{} };
    }

    /// A row of `width` that starts, fills and ends with `parts`.
    fn line(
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

    /// The rows of the box that mark the `visible` rows from `scroll` of
    /// `height` rows.
    fn thumbOf(visible: u16, height: u16, scroll: u16) struct { top: u16, len: u16 } {
        std.debug.assert(visible > 0);
        std.debug.assert(height > visible);
        std.debug.assert(scroll <= height - visible);
        const len: u16 = @intCast(
            @max(1, std.math.divCeil(u32, @as(u32, visible) * visible, height) catch unreachable),
        );
        const max: u32 = height - visible;
        const top: u16 = @intCast((2 * @as(u32, scroll) * (visible - len) + max) / (2 * max));
        return .{ .top = top, .len = len };
    }
};

fn longCall(tool: *const transcripts.ToolResult) bool {
    return std.mem.findScalar(u8, tool.call.text, '\n') != null or tool.call.text.len > 60;
}

/// Whether opening the call shows more than its row.
pub fn expandable(tool: *const transcripts.ToolResult) bool {
    return tool.call_expanded.runs.len > 0 or tool.call_sections.len > 0 or tool.call_source.len > 0 or
        longCall(tool) or tool.streams() or
        (tool.held != .running and (tool.expanded.runs.len > 0 or tool.sections.len > 0 or tool.source.len > 0));
}

/// Single-line tool call header: name, truncated first line of arguments and
/// trailing summary.
const Header = struct {
    presentation: transcripts.ToolPresentation = .icon,
    tool: *const transcripts.ToolResult,
    theme: *const Theme,
    now_ms: i64,
    children: u32 = 0,
    place: ?Place = null,
    icons: ?*tui_icons.Icons,
    palette: *const vaxis.Palette,
    /// Collapse button shown on the header when a tall body is expanded to full height.
    collapse: ?Place = null,

    fn widget(self: *const Header) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    /// One row as wide as the maximum width, as `draw` returns.
    fn typeErasedMeasureFn(_: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Size {
        const width = ctx.max.width orelse return .{};
        return .{ .width = width, .height = 1 };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Header = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn draw(self: *const Header, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const arena = ctx.arena;
        const tool = self.tool;
        const theme = self.theme;
        const row_style, const name_style, const icon_style = switch (tool.visualState()) {
            .pending, .running, .background => .{
                theme.tool_running,
                theme.tool_running_name,
                theme.tool_running_icon,
            },
            .failed => .{ theme.tool_failed, theme.tool_failed_name, theme.tool_failed_icon },
            .ok => .{ theme.tool_done, theme.tool_done_name, theme.tool_done_icon },
        };
        const show_icon = self.presentation == .icon or self.presentation == .both;
        const tool_icon: ?tui_icons.Placement = if (!show_icon) null else if (self.icons) |cache|
            if (tool.icon) |icon_name|
                try cache.resolve(
                    icon_name,
                    tui_icons.styleForeground(icon_style, self.palette),
                    self.palette,
                    ctx.cell_size,
                )
            else
                null
        else
            null;
        var segments: std.ArrayList(vaxis.Segment) = .empty;
        if (tool_icon != null) {
            try segments.append(arena, .{ .text = "   ", .style = row_style });
        }
        const name = if (tool.open) tool.name else self.presentation.label(tool.name, tool_icon != null);
        if (name.len > 0) try segments.appendSlice(arena, &.{
            .{ .text = name, .style = name_style },
            .{ .text = " ", .style = row_style },
        });
        var used: usize = 0;
        for (segments.items) |segment| used += ctx.stringWidth(segment.text);

        var summary_segments: std.ArrayList(vaxis.Segment) = .empty;
        const ActionHit = struct {
            offset: usize,
            width: usize,
            action_index: usize,
            key_spans: []const keycaps.Span = &.{},
        };
        var action_hits: std.ArrayList(ActionHit) = .empty;
        if (tool.showsRunning()) {
            if (tool.agent_line.len == 0) {
                if (tool.progress_display.text.len > 0) {
                    try summary_segments.appendSlice(
                        arena,
                        try segmentsOfBase(arena, try oneLine(arena, tool.progress_display), theme, row_style),
                    );
                } else if (tool.progress.len > 0) {
                    try summary_segments.append(arena, .{
                        .text = std.mem.sliceTo(tool.progress, '\n'),
                        .style = theme.role(.muted),
                    });
                } else if (tool.streaming) {
                    try summary_segments.append(arena, .{
                        .text = "generating\u{2026}",
                        .style = theme.role(.muted),
                    });
                }
            }
            try appendAgentLine(arena, &summary_segments, tool, theme);
            for (tool.action_hints, 0..) |hint, action_index| {
                if (summary_segments.items.len > 0) {
                    try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
                }
                var offset: usize = 0;
                for (summary_segments.items) |seg| offset += ctx.stringWidth(seg.text);
                const kind = actionKind(hint.name);
                const hovered = if (self.place) |place|
                    if (place.transcript.tool_action_hover) |hover|
                        hover.index == place.index and hover.action_index == action_index
                    else
                        false
                else
                    false;
                const style: vaxis.Style = if (hovered) switch (kind) {
                    .stop => blk: {
                        var err_style = theme.role(.err);
                        err_style.bold = true;
                        break :blk err_style;
                    },
                    .background, .other => theme.focus,
                } else theme.role(.hint);
                const rendered_key = if (hint.key.len > 0)
                    try keycaps.renderKey(arena, ctx, hint.key, self.icons, style, self.palette)
                else
                    null;
                const key_display = if (rendered_key) |rk| rk.text else hint.key;
                const key_spans: []const keycaps.Span = if (rendered_key) |rk| rk.spans else &.{};
                const chip_label = switch (kind) {
                    .stop => "Stop",
                    .background => "Background",
                    .other => hint.label,
                };
                const chip_text: []const u8 = if (hint.key.len > 0)
                    try arena.print("{s} {s}", .{ key_display, chip_label })
                else
                    chip_label;
                try summary_segments.append(arena, .{ .text = chip_text, .style = style });
                try action_hits.append(arena, .{
                    .offset = offset,
                    .width = ctx.stringWidth(chip_text),
                    .action_index = action_index,
                    .key_spans = key_spans,
                });
            }
            if (tool.started_ms) |started_ms| if (self.now_ms - started_ms >= std.time.ms_per_s) {
                if (summary_segments.items.len > 0) {
                    try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
                }
                try summary_segments.append(arena, .{
                    .text = try ui_status.formatElapsed(arena, self.now_ms - started_ms),
                    .style = theme.role(.muted),
                });
            };
        } else {
            try summary_segments.appendSlice(
                arena,
                try segmentsOfBase(arena, try oneLine(arena, tool.summary), theme, theme.role(.muted)),
            );
            if (!tool.job_running) if (tool.elapsed_ms) |elapsed_ms| if (elapsed_ms >= 50) {
                if (summary_segments.items.len > 0) {
                    try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
                }
                try summary_segments.append(arena, .{
                    .text = try ui_status.formatElapsedTenths(arena, elapsed_ms),
                    .style = theme.role(.muted),
                });
            };
            try appendAgentLine(arena, &summary_segments, tool, theme);
        }
        if (tool.job_running) {
            if (tool.agent_line.len == 0) {
                if (tool.progress_display.text.len > 0) {
                    if (summary_segments.items.len > 0) {
                        try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
                    }
                    try summary_segments.appendSlice(
                        arena,
                        try segmentsOfBase(arena, try oneLine(arena, tool.progress_display), theme, row_style),
                    );
                } else if (tool.progress.len > 0) {
                    if (summary_segments.items.len > 0) {
                        try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
                    }
                    try summary_segments.append(arena, .{
                        .text = std.mem.sliceTo(tool.progress, '\n'),
                        .style = theme.role(.muted),
                    });
                }
            }
            if (summary_segments.items.len > 0) {
                try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
            }
            try summary_segments.append(arena, .{ .text = "background", .style = theme.role(.muted) });
            if (tool.runningStartedMs()) |started_ms| if (self.now_ms - started_ms >= std.time.ms_per_s) {
                try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
                try summary_segments.append(arena, .{
                    .text = try ui_status.formatElapsed(arena, self.now_ms - started_ms),
                    .style = theme.role(.muted),
                });
            };
        } else if (tool.job_status) |status| {
            if (summary_segments.items.len > 0) {
                try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
            }
            const label: []const u8 = switch (status) {
                .completed => "completed",
                .failed => "failed",
                .stopped => "stopped",
            };
            const is_err = status == .failed;
            try summary_segments.append(arena, .{
                .text = label,
                .style = theme.role(if (is_err) .err else .muted),
            });
        }
        if (self.children > 0) {
            if (summary_segments.items.len > 0) {
                try summary_segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
            }
            const label = if (self.children == 1)
                "1 call"
            else
                try arena.print("{d} calls", .{self.children});
            try summary_segments.append(arena, .{ .text = label, .style = theme.role(.muted) });
        }
        const summary = summary_segments.items;
        var summary_width: usize = 0;
        for (summary) |segment| summary_width += ctx.stringWidth(segment.text);

        const has_expander = expandable(tool) or self.children > 0;
        const chevron_icon: ?tui_icons.Placement = if (has_expander)
            if (self.icons) |cache|
                try cache.resolveCols(
                    if (tool.open) "chevron-down" else "chevron-right",
                    1,
                    tui_icons.styleForeground(theme.decoration, self.palette),
                    self.palette,
                    ctx.cell_size,
                )
            else
                null
        else
            null;
        const expander = expander: {
            const segment: vaxis.Segment = if (has_expander)
                .{
                    .text = if (chevron_icon != null)
                        "  "
                    else if (tool.open)
                        " \u{25be}"
                    else
                        " \u{25b8}",
                    .style = theme.decoration,
                }
            else
                .{
                    .text = "",
                };

            used += ctx.stringWidth(segment.text);

            break :expander segment;
        };
        const icon: vaxis.Segment = if (self.collapse != null) .{
            .text = " \u{2195}",
            .style = theme.role(.accent),
        } else .{ .text = "" };
        used += ctx.stringWidth(icon.text);
        const room = @as(usize, width) -| used -| if (summary_width > 0) summary_width + 2 else 0;

        var call_width: usize = 0;
        const call = try oneLine(arena, tool.call);
        const call_start = segments.items.len;
        for (try segmentsOfBase(arena, call, theme, row_style)) |segment| {
            const fitted = fit(ctx, segment.text, room -| call_width);
            if (fitted.len == 0) break;
            try segments.append(arena, .{
                .text = fitted,
                .style = segment.style,
                .link = segment.link,
            });
            call_width += ctx.stringWidth(fitted);
        }
        const cut = call.text.len < tool.call.text.len or call_width < ctx.stringWidth(call.text);
        if (cut and room > 0) {
            while (call_width + 1 > room and segments.items.len > call_start) {
                const last = &segments.items[segments.items.len - 1];
                const last_width = ctx.stringWidth(last.text);
                const over = call_width + 1 - room;
                if (last_width <= over) {
                    call_width -= last_width;
                    _ = segments.pop();
                } else {
                    last.text = fit(ctx, last.text, last_width - over);
                    call_width -= last_width - ctx.stringWidth(last.text);
                }
            }
            try segments.append(arena, .{ .text = "…", .style = theme.decoration });
            call_width += 1;
        }

        const drew_summary = summary_width > 0 and used + call_width + 2 + summary_width <= width;
        var summary_col: usize = 2;
        for (segments.items) |segment| summary_col += ctx.stringWidth(segment.text);
        if (drew_summary) {
            try segments.append(arena, .{ .text = "  " });
            try segments.appendSlice(arena, summary);
        }
        const chevron_col = if (drew_summary) summary_col + summary_width else summary_col - 2;
        try segments.append(arena, expander);
        try segments.append(arena, icon);
        const icon_col = chevron_col + ctx.stringWidth(expander.text) + ctx.stringWidth(icon.text);

        const rich = try arena.create(vxfw.RichText);
        rich.* = .{ .text = segments.items, .softwrap = false, .width_basis = .parent };
        var row = try rich.widget().draw(
            ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }),
        );
        if (tool_icon) |placed| {
            if (row.buffer.len >= placed.cols) {
                try row.addImage(arena, placed.image(0, 0));
            }
        }
        if (chevron_icon) |placed| {
            if (chevron_col + 1 < row.buffer.len) {
                try row.addImage(arena, placed.image(@intCast(chevron_col + 1), 0));
            }
        }
        if (drew_summary) {
            for (action_hits.items) |hit| {
                if (hit.key_spans.len > 0) {
                    try keycaps.applySpans(
                        ctx.arena,
                        &row,
                        @intCast(summary_col + hit.offset),
                        0,
                        width,
                        hit.key_spans,
                    );
                }
            }
        }
        const toggle_place: ?Place = if (icon_col > 0 and icon_col <= width) self.collapse else null;
        const has_actions = drew_summary and self.place != null and action_hits.items.len > 0;
        if (toggle_place == null and !has_actions) return row;

        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = row });
        if (toggle_place) |place| {
            try children.append(arena, try Button.at(arena, place, .toggle_full, .{ .col = icon_col - 1 }, 1));
        }
        if (has_actions) {
            const place = self.place.?;
            for (action_hits.items) |hit| {
                const start_col = summary_col + hit.offset;
                if (hit.width == 0 or start_col >= width) continue;
                const hit_width: u16 = @intCast(@min(hit.width, width - start_col));
                const btn = try arena.create(ActionButton);
                btn.* = .{ .place = place, .action_index = hit.action_index };
                try children.append(arena, .{
                    .origin = .{ .row = 0, .col = @intCast(start_col) },
                    .surface = .{
                        .size = .{ .width = hit_width, .height = 1 },
                        .widget = btn.widget(),
                        .buffer = &.{},
                        .children = &.{},
                    },
                });
            }
        }
        return .{ .size = row.size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }
};

fn appendAgentLine(
    arena: std.mem.Allocator,
    segments: *std.ArrayList(vaxis.Segment),
    tool: *const transcripts.ToolResult,
    theme: *const Theme,
) std.mem.Allocator.Error!void {
    if (tool.agent_line.len == 0) return;
    if (segments.items.len > 0) try segments.append(arena, .{ .text = " \u{b7} ", .style = theme.role(.muted) });
    try segments.append(arena, .{ .text = tool.agent_line, .style = theme.role(.muted) });
}

fn oneLine(arena: std.mem.Allocator, block: Block) std.mem.Allocator.Error!Block {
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

/// The longest start of `text` that is at most `columns` wide.
fn fit(ctx: vxfw.DrawContext, text_in: []const u8, columns: usize) []const u8 {
    if (ctx.stringWidth(text_in) <= columns) {
        return text_in;
    }
    var iterator = ctx.graphemeIterator(text_in);
    var width: usize = 0;
    var end: usize = 0;
    while (iterator.next()) |grapheme| {
        const bytes = grapheme.bytes(text_in);
        const next = width + ctx.stringWidth(bytes);
        if (next > columns) break;
        width = next;
        end = grapheme.start + grapheme.len;
    }
    return text_in[0..end];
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

/// A tool call that the model's transcript owns, for a test.
const TestTool = struct {
    tool: transcripts.ToolResult,
    now_ms: i64 = 0,
    rows: u16 = 0,

    fn init(
        arena: std.mem.Allocator,
        state: transcripts.State,
        call: []const u8,
        summary: []const content.Span,
        expanded: []const u8,
        open: bool,
    ) !TestTool {
        return .{ .tool = .{
            .id = "call",
            .name = "bash",
            .state = state,
            .call = try .init(arena, &.{.{ .text = call }}),
            .summary = try .init(arena, summary),
            .expanded = try .init(arena, &.{.{ .text = expanded }}),
            .open = open,
        } };
    }

    fn draw(self: *const TestTool, arena: std.mem.Allocator, width: u16) !vxfw.Surface {
        var ctx = context(arena);
        ctx.max.width = width;
        // As the transcript draws it, behind its mark.
        const call = try widget(arena, &self.tool, default_theme, self.now_ms, .{ .rows = self.rows });
        return (try gutters.gutter(arena, mark(&self.tool, &Look.default), call)).draw(ctx);
    }
};

fn rowText(arena: std.mem.Allocator, surface: vxfw.Surface, row: u16) ![]const u8 {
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

test "a collapsed call is one row: the mark of its state, the name, the call and the summary after it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const done: TestTool = try .init(
        arena,
        .ok,
        "echo hi",
        &.{.{ .text = "1.23s", .style = .{ .role = .muted } }},
        "hi",
        false,
    );
    const surface = try done.draw(arena, 30);
    try testing.expectEqual(@as(u16, 1), surface.size.height);
    try testing.expectEqualStrings("\u{2713} bash echo hi  1.23s \u{25b8}", try rowText(arena, surface, 0));
    try testing.expectEqual(default_theme.done.fg, cellAt(surface, 0, 0).?.style.fg);
    try testing.expect(cellAt(surface, 0, 0).?.style.dim);
    try testing.expect(!cellAt(surface, 2, 0).?.style.bold);
    try testing.expect(cellAt(surface, 2, 0).?.style.dim);
    try testing.expect(!cellAt(surface, 8, 0).?.style.bold);
    try testing.expect(cellAt(surface, 8, 0).?.style.dim);
    try testing.expectEqual(default_theme.role(.muted), cellAt(surface, 17, 0).?.style);

    const running: TestTool = try .init(arena, .running, "sleep 9", &.{}, "", false);
    const running_surface = try running.draw(arena, 30);
    try testing.expectEqualStrings("\u{25cb} bash sleep 9", try rowText(arena, running_surface, 0));
    try testing.expectEqual(default_theme.tool_running_name, cellAt(running_surface, 2, 0).?.style);
    try testing.expectEqual(default_theme.tool_running, cellAt(running_surface, 8, 0).?.style);

    const failed: TestTool = try .init(arena, .failed, "false", &.{}, "boom", false);
    const failed_surface = try failed.draw(arena, 30);
    try testing.expectEqual(default_theme.tool_failed_name, cellAt(failed_surface, 2, 0).?.style);
    try testing.expectEqual(default_theme.tool_failed, cellAt(failed_surface, 8, 0).?.style);

    var bg: TestTool = try .init(arena, .ok, "sleep 9", &.{}, "", false);
    bg.tool.job_running = true;
    bg.tool.elapsed_ms = 250;
    const bg_surface = try bg.draw(arena, 32);
    try testing.expectEqualStrings("  bash sleep 9  background", try rowText(arena, bg_surface, 0));
    try testing.expectEqual(default_theme.role(.muted), cellAt(bg_surface, 0, 0).?.style);
    try testing.expectEqual(default_theme.tool_running_name, cellAt(bg_surface, 2, 0).?.style);
    try testing.expectEqual(default_theme.tool_running, cellAt(bg_surface, 8, 0).?.style);
    try testing.expectEqual(default_theme.role(.muted), cellAt(bg_surface, 17, 0).?.style);

    bg.tool.job_started_ms = 1_000;
    bg.tool.summary = try .init(arena, &.{.{ .text = "job 50" }});
    const bg_timed = try (try widget(arena, &bg.tool, default_theme, 301_000, .{})).draw(
        context(arena).withConstraints(.{ .width = 60, .height = 0 }, .{ .width = 60, .height = null }),
    );
    try testing.expectEqualStrings(
        "bash sleep 9  job 50 \u{b7} background \u{b7} 5m 00s",
        try rowText(arena, bg_timed, 0),
    );

    var bg_failed: TestTool = try .init(arena, .ok, "false", &.{}, "", false);
    bg_failed.tool.job_status = .failed;
    bg_failed.tool.elapsed_ms = 2100;
    const bg_failed_surface = try bg_failed.draw(arena, 36);
    try testing.expectEqualStrings("\u{2717} bash false  2.1s \u{b7} failed", try rowText(arena, bg_failed_surface, 0));
    try testing.expectEqual(default_theme.failed, cellAt(bg_failed_surface, 0, 0).?.style);
    try testing.expectEqual(default_theme.tool_failed_name, cellAt(bg_failed_surface, 2, 0).?.style);
    try testing.expectEqual(default_theme.tool_failed, cellAt(bg_failed_surface, 8, 0).?.style);

    // Custom theme controls tool name and call summary independently per state.
    var custom_theme = themes.default;
    const run_name_fg: vaxis.Color = .{ .rgb = .{ 0xec, 0xef, 0xf4 } };
    const run_fg: vaxis.Color = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } };
    const done_name_fg: vaxis.Color = .{ .rgb = .{ 0x61, 0x6e, 0x88 } };
    const done_fg: vaxis.Color = .{ .rgb = .{ 0x4c, 0x56, 0x6a } };
    const fail_name_fg: vaxis.Color = .{ .rgb = .{ 0xd0, 0x87, 0x70 } };
    const fail_fg: vaxis.Color = .{ .rgb = .{ 0xbf, 0x61, 0x6a } };
    custom_theme.tool_running_name = .{ .fg = run_name_fg, .bold = true };
    custom_theme.tool_running = .{ .fg = run_fg };
    custom_theme.tool_done_name = .{ .fg = done_name_fg };
    custom_theme.tool_done = .{ .fg = done_fg };
    custom_theme.tool_failed_name = .{ .fg = fail_name_fg, .bold = true };
    custom_theme.tool_failed = .{ .fg = fail_fg };
    const done_custom = try (try widget(arena, &done.tool, &custom_theme, 0, .{})).draw(
        context(arena).withConstraints(.{ .width = 30, .height = 0 }, .{ .width = 30, .height = null }),
    );
    try testing.expectEqual(done_name_fg, cellAt(done_custom, 0, 0).?.style.fg);
    try testing.expect(!cellAt(done_custom, 0, 0).?.style.bold);
    try testing.expectEqual(done_fg, cellAt(done_custom, 6, 0).?.style.fg);
    const run_custom = try (try widget(arena, &running.tool, &custom_theme, 0, .{})).draw(
        context(arena).withConstraints(.{ .width = 30, .height = 0 }, .{ .width = 30, .height = null }),
    );
    try testing.expectEqual(run_name_fg, cellAt(run_custom, 0, 0).?.style.fg);
    try testing.expect(cellAt(run_custom, 0, 0).?.style.bold);
    try testing.expectEqual(run_fg, cellAt(run_custom, 6, 0).?.style.fg);
    try testing.expect(!cellAt(run_custom, 6, 0).?.style.bold);
    const fail_custom = try (try widget(arena, &failed.tool, &custom_theme, 0, .{})).draw(
        context(arena).withConstraints(.{ .width = 30, .height = 0 }, .{ .width = 30, .height = null }),
    );
    try testing.expectEqual(fail_name_fg, cellAt(fail_custom, 0, 0).?.style.fg);
    try testing.expect(cellAt(fail_custom, 0, 0).?.style.bold);
    try testing.expectEqual(fail_fg, cellAt(fail_custom, 6, 0).?.style.fg);
    try testing.expect(!cellAt(fail_custom, 6, 0).?.style.bold);

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    var palette: vaxis.Palette = .{};
    const icon_fg: vaxis.Color = .{ .rgb = .{ 0x8f, 0xbc, 0xbb } };
    var icon_theme = custom_theme;
    icon_theme.tool_done_icon = .{ .fg = icon_fg };
    var with_icon: TestTool = try .init(arena, .ok, "f", &.{}, "", false);
    with_icon.tool.icon = "file";
    const img_name = (imageAt(
        try (try widget(arena, &with_icon.tool, &custom_theme, 0, .{ .icons = &icons, .palette = &palette })).draw(
            context(arena).withConstraints(.{ .width = 30, .height = 0 }, .{ .width = 30, .height = null }),
        ),
        0,
        0,
    ) orelse return error.TestUnexpectedResult).img_id;
    const img_icon = (imageAt(
        try (try widget(arena, &with_icon.tool, &icon_theme, 0, .{ .icons = &icons, .palette = &palette })).draw(
            context(arena).withConstraints(.{ .width = 30, .height = 0 }, .{ .width = 30, .height = null }),
        ),
        0,
        0,
    ) orelse return error.TestUnexpectedResult).img_id;
    try testing.expect(img_name != img_icon);
}

test "a running call shows how long it has run, in place of the summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var running: TestTool = try .init(arena, .running, "sleep 9", &.{}, "", false);
    // Not started yet: the model is still writing the call, or an earlier one runs.
    try testing.expectEqualStrings("\u{25cb} bash sleep 9", try rowText(arena, try running.draw(arena, 30), 0));

    running.tool.started_ms = 10_000;
    running.now_ms = 10_999;
    try testing.expectEqualStrings("  bash sleep 9", try rowText(arena, try running.draw(arena, 30), 0));
    const cases = [_]struct { i64, []const u8 }{
        .{ 13_900, "3s" },
        .{ 75_000, "1m 05s" },
        .{ 10_000 + 2 * std.time.ms_per_hour + 61_000, "2h 01m" },
    };
    for (cases) |case| {
        running.now_ms = case[0];
        const row = try rowText(arena, try running.draw(arena, 30), 0);
        errdefer std.debug.print("{s}\n", .{row});
        try testing.expectStringEndsWith(row, case[1]);
    }
    const surface = try running.draw(arena, 30);
    try testing.expect(cellAt(surface, 17, 0).?.style.dim);
}

test "a running call renders stop and background icons and records action clicks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    transcript.apply(.{ .tool_call = .{
        .call_id = try testing.allocator.dupe(u8, "c1"),
        .name = try testing.allocator.dupe(u8, "lua"),
        .summary = try .init(testing.allocator, &.{.{ .text = "run task" }}),
    } });
    transcript.apply(.{ .tool_started = .{
        .call_id = try testing.allocator.dupe(u8, "c1"),
        .started_ms = 10_000,
        .actions = &.{},
    } });
    try transcript.setActionHints(transcript.items.items[0].tool, &.{
        .{ .name = "tool_stop", .label = "Stop", .key = "alt+x" },
        .{ .name = "tool_background", .label = "Run in background", .key = "alt+b" },
    });

    const drawn = try (try widget(
        arena,
        transcript.items.items[0].tool,
        &themes.default,
        13_000,
        .{ .place = .{ .transcript = &transcript, .index = 0 } },
    )).draw(context(arena).withConstraints(.{ .width = 60, .height = 1 }, .{ .width = 60, .height = 1 }));

    const row = try rowText(arena, drawn, 0);
    try testing.expectEqualStrings(
        "lua run task  alt+x Stop \u{b7} alt+b Background \u{b7} 3s",
        row,
    );
    try testing.expectEqual(@as(usize, 3), drawn.children.len);

    var ev_ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = arena, .cmds = .empty };
    try drawn.children[2].surface.widget.handleEvent(&ev_ctx, .{ .mouse = .{
        .col = 0,
        .row = 0,
        .button = .left,
        .type = .release,
        .mods = .{},
    } });
    const clicked = transcript.takeToolActionClick() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("c1", clicked.call_id);
    try testing.expectEqualStrings("tool_background", clicked.action);

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const drawn_svg = try (try widget(
        arena,
        transcript.items.items[0].tool,
        &themes.default,
        13_000,
        .{ .place = .{ .transcript = &transcript, .index = 0 }, .icons = &icons },
    )).draw(context(arena).withConstraints(.{ .width = 60, .height = 1 }, .{ .width = 60, .height = 1 }));

    const svg_row = try rowText(arena, drawn_svg, 0);
    try testing.expectEqualStrings(
        if (keycaps.native_macos)
            "lua run task    X Stop \u{b7}   B Background \u{b7} 3s"
        else
            "lua run task  alt+x Stop \u{b7} alt+b Background \u{b7} 3s",
        svg_row,
    );
    const base = drawn_svg.children[0].surface;
    const stop_col: usize = @intCast(drawn_svg.children[1].origin.col);
    const bg_col: usize = @intCast(drawn_svg.children[2].origin.col);
    if (keycaps.native_macos) {
        try testing.expect(base.imageAt(stop_col, 0) != null);
        try testing.expect(base.imageAt(bg_col, 0) != null);
    }
}

/// The clipboard copy at `index` among the copies that `ctx` holds.
fn copyAt(ctx: *const vxfw.EventContext, index: usize) !@FieldType(vxfw.Command, "copy_to_clipboard") {
    var seen: usize = 0;
    for (ctx.cmds.items) |command| {
        if (command != .copy_to_clipboard) continue;
        if (seen == index) return command.copy_to_clipboard;
        seen += 1;
    }
    return error.TestUnexpectedResult;
}

test "each part of an open call has a copy button inside the box that text wraps before" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(arena);
    const note = (try content.segmentsPart(arena, try content.role(arena, "in /tmp", .muted))) orelse
        return error.TestUnexpectedResult;
    transcript.apply(.{ .tool_call = .{
        .call_id = "c1",
        .name = "bash",
        .summary = try .init(arena, &.{.{ .text = "seq 5" }}),
        .body = try content.dupeBody(arena, &.{
            try content.textPart(arena, "text/x-shellscript", "cd src\nseq 5"),
            note,
        }),
    } });
    transcript.highlight(0);
    const tool = transcript.items.items[0].tool;
    tool.state = .ok;
    const place: Place = .{ .transcript = &transcript, .index = 0 };
    const bounds: vxfw.DrawContext = context(arena).withConstraints(
        .{ .width = 20, .height = 1 },
        .{ .width = 20, .height = null },
    );

    const closed = try (try widget(arena, tool, &themes.default, 0, .{ .place = place })).draw(bounds);
    try testing.expectEqual(null, findGlyph(closed, 0, "\u{29c9}"));

    tool.open = true;
    const empty = try (try widget(arena, tool, &themes.default, 0, .{ .place = place })).draw(bounds);
    const only = findGlyph(empty, 0, "\u{29c9}") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(null, findGlyph(empty, only.row + 1, "\u{29c9}"));

    tool.expanded = try .init(arena, &.{.{ .text = "aaaaaaaaaaaaaaaa\n2\n" }});
    const open = try (try widget(arena, tool, &themes.default, 0, .{ .place = place })).draw(bounds);
    try testing.expectEqual(null, glyphCol(open, "\u{29c9}"));
    try testing.expectEqualStrings("\u{2502} $ cd src       \u{29c9} \u{2502}", try rowText(arena, open, 2));
    try testing.expectEqualStrings("\u{2502} aaaaaaaaaaaaaa \u{29c9} \u{2502}", try rowText(arena, open, 6));
    try testing.expectEqualStrings("\u{2502} aa               \u{2502}", try rowText(arena, open, 7));

    var ev_ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = arena, .cmds = .empty };
    try releaseAt(arena, &ev_ctx, open, .{ .row = 2, .col = 16 });
    try releaseAt(arena, &ev_ctx, open, .{ .row = 6, .col = 16 });
    for ([_][]const u8{ "cd src\nseq 5", "aaaaaaaaaaaaaaaa\n2" }, 0..) |want, index| {
        const copied = (try copyAt(&ev_ctx, index)).mime.items;
        try testing.expectEqual(1, copied.len);
        try testing.expectEqualStrings("text/plain", copied[0].mime);
        try testing.expectEqualStrings(want, copied[0].data);
    }

    tool.markdown = true;
    try releaseAt(arena, &ev_ctx, open, .{ .row = 6, .col = 16 });
    const rich = (try copyAt(&ev_ctx, 2)).mime.items;
    try testing.expectEqualStrings("text/html", rich[0].mime);
    try testing.expectEqualStrings("text/markdown", rich[1].mime);
}

test "copy buttons for call and output stay pinned in their sections while output scrolls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(arena);
    transcript.apply(.{ .tool_call = .{
        .call_id = "c1",
        .name = "bash",
        .summary = try .init(arena, &.{.{ .text = "a\nb\nc" }}),
    } });
    const tool = transcript.items.items[0].tool;
    tool.state = .ok;
    tool.open = true;
    tool.expanded = try .init(arena, &.{.{ .text = "1\n2\n3\n4\n5\n6" }});
    const place: Place = .{ .transcript = &transcript, .index = 0 };
    const bounds: vxfw.DrawContext = context(arena).withConstraints(
        .{ .width = 30, .height = 1 },
        .{ .width = 30, .height = null },
    );
    for ([_]u32{ 0, 1, 3, 5 }) |scroll| {
        tool.scroll = scroll;
        const surface = try (try widget(arena, tool, &themes.default, 0, .{ .place = place, .rows = 4 })).draw(bounds);
        var from: u16 = 0;
        for ([_]u16{ 2, 5 }) |want| {
            const found = findGlyph(surface, from, "\u{29c9}");
            try testing.expectEqual(@as(?u16, want), if (found) |at| at.row else null);
            from = want + 1;
        }
    }
}

test "the footer of a cut off body shows its line count and toggles its full height" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(arena);
    transcript.apply(.{ .tool_call = .{
        .call_id = "c1",
        .name = "bash",
        .summary = try .init(arena, &.{.{ .text = "seq 5" }}),
    } });
    const tool = transcript.items.items[0].tool;
    tool.state = .ok;
    tool.open = true;
    tool.expanded = try .init(arena, &.{.{ .text = "1\n2\n3\n4\n5\n" }});
    const place: Place = .{ .transcript = &transcript, .index = 0 };
    const bounds: vxfw.DrawContext = context(arena).withConstraints(
        .{ .width = 32, .height = 1 },
        .{ .width = 32, .height = null },
    );
    var ev_ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = arena, .cmds = .empty };

    const short = try (try widget(arena, tool, &themes.default, 0, .{ .place = place, .rows = 2 })).draw(bounds);
    try testing.expectEqualStrings(
        "\u{2570}─ 5 lines ─────── show all \u{2195} ─\u{256f}",
        try rowText(arena, short, 4),
    );
    try releaseAt(arena, &ev_ctx, short, .{ .row = 4, .col = 20 });
    try testing.expect(tool.full);

    const full = try (try widget(arena, tool, &themes.default, 0, .{ .place = place, .rows = 2 })).draw(bounds);
    try testing.expectEqualStrings(
        "\u{2570}─ 5 lines ────── show less \u{2195} ─\u{256f}",
        try rowText(arena, full, 7),
    );
    try releaseAt(arena, &ev_ctx, full, .{ .row = 7, .col = 20 });
    try testing.expect(!tool.full);

    tool.scroll = 0;
    tool.call_expanded = try .init(arena, &.{.{ .text = "git diff" }});
    tool.expanded = try .init(arena, &.{
        .{ .text = "1 ", .style = .{ .role = .muted, .prefix = true } },
        .{ .text = "- ", .style = .{ .role = .removed, .prefix = true } },
        .{ .text = "old\n", .style = .{ .role = .removed } },
        .{ .text = "2\n3\n4\n5\n6\n" },
    });
    const diff = try (try widget(arena, tool, &themes.default, 0, .{ .place = place, .rows = 4 })).draw(bounds);
    try testing.expectEqualStrings("\u{251c}", cellAt(diff, 0, 3).?.char.grapheme);
    try testing.expectEqual(diffBg(&themes.default, &.{}).removed, cellAt(diff, 1, 4).?.style.bg);
    try testing.expectEqualStrings(
        "\u{2570}───────────────── show all \u{2195} ─\u{256f}",
        try rowText(arena, diff, diff.size.height - 1),
    );
}

test "an open call's copy button renders at 2-column icon width and animates when supported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    transcript.apply(.{ .tool_call = .{
        .call_id = try testing.allocator.dupe(u8, "c1"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .summary = try .init(testing.allocator, &.{.{ .text = "echo hi" }}),
    } });
    const tool = transcript.items.items[0].tool;
    tool.state = .ok;
    tool.open = true;
    tool.expanded = try .init(testing.allocator, &.{.{ .text = "hi\n" }});

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    icons.native_animation = true;
    const palette: vaxis.Palette = .{};
    const place: Place = .{ .transcript = &transcript, .index = 0 };
    const bounds: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{ .width = 40, .height = 1 },
        .max = .{ .width = 40, .height = null },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const before = try (try widget(arena, tool, &themes.default, 0, .{
        .place = place,
        .icons = &icons,
        .palette = &palette,
    })).draw(bounds);
    var copy_col: ?u16 = null;
    var idle_id: ?u32 = null;
    for (0..40) |col| {
        if (imageAt(before, @intCast(col), 2)) |img| {
            copy_col = @intCast(col);
            idle_id = img.img_id;
        }
    }
    const start_col = copy_col orelse return error.TestUnexpectedResult;
    const idle_placement = imageAt(before, start_col, 2).?;
    try testing.expectEqual(@as(u16, CopyButton.icon_cols), idle_placement.cols);
    try testing.expect(!icons.isAnimatedImage(idle_id.?));

    var ev_ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = arena, .cmds = .empty };
    try releaseAt(arena, &ev_ctx, before, .{ .row = 2, .col = start_col + 1 });
    _ = try copyAt(&ev_ctx, 0);
    try testing.expect(tool.copied.get(.output).active);

    const after = try (try widget(arena, tool, &themes.default, 0, .{
        .place = place,
        .icons = &icons,
        .palette = &palette,
    })).draw(bounds);
    const anim_placement = imageAt(after, start_col, 2).?;
    try testing.expectEqual(@as(u16, CopyButton.icon_cols), anim_placement.cols);
    try testing.expect(anim_placement.img_id != idle_id.?);
    try testing.expect(icons.isAnimatedImage(anim_placement.img_id));
}

/// The first cell of `surface` from `row` on that shows `glyph`.
fn findGlyph(surface: vxfw.Surface, row: u16, glyph: []const u8) ?vxfw.Point {
    for (row..surface.size.height) |at| for (0..surface.size.width) |col| {
        const cell = cellAt(surface, @intCast(col), @intCast(at)) orelse continue;
        if (std.mem.eql(u8, cell.char.grapheme, glyph)) return .{ .row = @intCast(at), .col = @intCast(col) };
    };
    return null;
}

fn glyphCol(surface: vxfw.Surface, glyph: []const u8) ?u16 {
    const found = findGlyph(surface, 0, glyph) orelse return null;
    return if (found.row == 0) found.col else null;
}

/// Sends a left button release to the innermost widget at `point`.
fn releaseAt(arena: std.mem.Allocator, ctx: *vxfw.EventContext, surface: vxfw.Surface, point: vxfw.Point) !void {
    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    try surface.hitTest(arena, &hits, point);
    const hit = hits.last() orelse return error.TestUnexpectedResult;
    try hit.widget.handleEvent(ctx, .{ .mouse = .{
        .col = @intCast(point.col),
        .row = @intCast(point.row),
        .button = .left,
        .type = .release,
        .mods = .{},
    } });
}

test "an open call requests the deferred content that it shows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(arena);
    transcript.apply(.{ .tool_call = .{
        .call_id = "c1",
        .name = "bash",
        .summary = try .init(arena, &.{.{ .text = "report" }}),
    } });
    const tool = transcript.items.items[0].tool;
    tool.state = .ok;
    tool.open = true;
    tool.expanded = try .init(arena, &.{.{ .text = "[text/csv]" }});
    tool.sections = try arena.dupe(body_view.Section, &.{.{
        .kind = .content,
        .key = std.mem.zeroes(folding.Key),
        .depth = 0,
        .fold = .none,
        .first_run = 0,
        .end_run = 1,
        .deferred = .{ .id = "d1", .mime = "text/csv" },
    }});
    var conversions: Conversions = .init(testing.allocator);
    defer conversions.deinit();
    _ = conversions.setColors(.{ .theme_mode = .dark });

    const built = try widget(arena, tool, &themes.default, 0, .{ .conversions = &conversions });
    const bounds = context(arena).withConstraints(.{ .width = 30, .height = 1 }, .{ .width = 30, .height = null });
    _ = try built.draw(bounds);
    try testing.expect(conversions.next() != null);
}

test "an open code block in a streaming call is requested once the call is complete" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(arena);
    transcript.apply(.{ .tool_call = .{
        .call_id = "c1",
        .name = "display",
        .summary = try .init(arena, &.{.{ .text = "graph" }}),
        .streaming = true,
    } });
    const tool = transcript.items.items[0].tool;
    tool.open = true;
    tool.call_markdown = true;
    tool.call_expanded = try .init(arena, &.{.{ .text = "```dot\ndigraph {" }});
    var conversions: Conversions = .init(testing.allocator);
    defer conversions.deinit();
    _ = try conversions.useActions(&.{.{
        .name = "convert",
        .label = "",
        .params = &.{.{ .name = "lang", .options = &.{.{ .label = "dot" }} }},
    }});
    _ = conversions.setColors(.{ .theme_mode = .dark });
    const bounds = context(arena).withConstraints(.{ .width = 30, .height = 1 }, .{ .width = 30, .height = null });

    _ = try (try widget(arena, tool, &themes.default, 0, .{ .conversions = &conversions })).draw(bounds);
    try testing.expectEqual(null, conversions.next());

    tool.streaming = false;
    _ = try (try widget(arena, tool, &themes.default, 0, .{ .conversions = &conversions })).draw(bounds);
    try testing.expect(conversions.next() != null);
}

test "a call too long for its row ends in an ellipsis and keeps the summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const long: TestTool = try .init(
        arena,
        .ok,
        "grep -rn needle src docs build.zig",
        &.{.{ .text = "2s" }},
        "",
        false,
    );
    try testing.expectEqualStrings(
        "\u{2713} bash grep -rn need\u{2026}  2s",
        try rowText(arena, try long.draw(arena, 25), 0),
    );

    // A call of more lines shows its first line and an ellipsis.
    const lines: TestTool = try .init(arena, .ok, "cd src\nls", &.{}, "", false);
    try testing.expectEqualStrings(
        "\u{2713} bash cd src\u{2026} \u{25b8}",
        try rowText(arena, try lines.draw(arena, 25), 0),
    );
}

test "an agent call row does not duplicate progress when agent_line is set" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var agent_call: TestTool = try .init(arena, .ok, "reviewer: Audit", &.{}, "", false);
    agent_call.tool.name = "agent.spawn";
    agent_call.tool.job_running = true;
    agent_call.tool.agent_line = "Reading src \u{b7} 3 calls";
    agent_call.tool.progress = "Reading src";

    const row = try rowText(arena, try agent_call.draw(arena, 80), 0);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, row, "Reading src"));
    try testing.expect(std.mem.find(u8, row, "3 calls") != null);
    try testing.expect(std.mem.find(u8, row, "background") != null);

    var plain_bg: TestTool = try .init(arena, .ok, "build", &.{}, "", false);
    plain_bg.tool.job_running = true;
    plain_bg.tool.progress = "Compiling 4/10";
    const bg_row = try rowText(arena, try plain_bg.draw(arena, 80), 0);
    try testing.expect(std.mem.find(u8, bg_row, "Compiling 4/10") != null);
    try testing.expect(std.mem.find(u8, bg_row, "background") != null);
}

test "a streaming tool call shows generating placeholder and live progress" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var streaming: TestTool = try .init(arena, .running, "", &.{}, "", false);
    streaming.tool.name = "display";
    streaming.tool.streaming = true;
    const initial = try rowText(arena, try streaming.draw(arena, 60), 0);
    try testing.expect(std.mem.find(u8, initial, "display") != null);
    try testing.expect(std.mem.find(u8, initial, "generating\u{2026}") != null);

    streaming.tool.progress = "generating\u{2026} 14 KB";
    const progressed = try rowText(arena, try streaming.draw(arena, 60), 0);
    try testing.expect(std.mem.find(u8, progressed, "generating\u{2026} 14 KB") != null);

    var with_summary: TestTool = try .init(arena, .running, "src/demo.zig", &.{}, "", false);
    with_summary.tool.name = "write";
    with_summary.tool.streaming = true;
    const summary_row = try rowText(arena, try with_summary.draw(arena, 60), 0);
    try testing.expect(std.mem.find(u8, summary_row, "src/demo.zig") != null);
    try testing.expect(std.mem.find(u8, summary_row, "generating\u{2026}") != null);
}

test "an open call shows in a box, with its call in a part above its result, also when it fits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var short: TestTool = try .init(arena, .ok, "seq 2", &.{}, "1\n2", true);
    short.rows = 4;
    const surface = try short.draw(arena, 20);
    try testing.expectEqual(@as(u16, 5), surface.size.height);
    try testing.expectEqualStrings("\u{2713} bash seq 2 \u{25be}", try rowText(arena, surface, 0));
    try testing.expectEqualStrings(
        "  \u{256d}────────────────\u{256e}",
        try rowText(arena, surface, 1),
    );
    try testing.expectEqualStrings("  \u{2502} 1              \u{2502}", try rowText(arena, surface, 2));
    try testing.expectEqualStrings("  \u{2502} 2              \u{2502}", try rowText(arena, surface, 3));
    try testing.expectEqualStrings(
        "  \u{2570}────────────────\u{256f}",
        try rowText(arena, surface, 4),
    );
    try testing.expect(cellAt(surface, 2, 1).?.style.dim);

    // Without a limit, the box holds all rows.
    var lines: TestTool = try .init(arena, .ok, "cd src\nls", &.{}, "a.zig", true);
    const both = try lines.draw(arena, 20);
    try testing.expectEqual(@as(u16, 7), both.size.height);
    try testing.expectEqualStrings(
        "  \u{256d}────────────────\u{256e}",
        try rowText(arena, both, 1),
    );
    try testing.expectEqualStrings("  \u{2502} cd src         \u{2502}", try rowText(arena, both, 2));
    try testing.expectEqualStrings("  \u{2502} ls             \u{2502}", try rowText(arena, both, 3));
    try testing.expectEqualStrings(
        "  \u{251c}────────────────\u{2524}",
        try rowText(arena, both, 4),
    );
    try testing.expectEqualStrings("  \u{2502} a.zig          \u{2502}", try rowText(arena, both, 5));
    try testing.expectEqualStrings(
        "  \u{2570}────────────────\u{256f}",
        try rowText(arena, both, 6),
    );

    // A call with no result shows in the box.
    var bare: TestTool = try .init(arena, .ok, "cd src\nls", &.{}, "", true);
    bare.rows = 4;
    const alone = try bare.draw(arena, 20);
    try testing.expectEqualStrings(
        "  \u{256d}────────────────\u{256e}",
        try rowText(arena, alone, 1),
    );
    try testing.expectEqualStrings("  \u{2502} cd src         \u{2502}", try rowText(arena, alone, 2));
}

test "an open call taller than its limit shows the rows from its offset in a box that marks where they are" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var long: TestTool = try .init(arena, .ok, "seq 10", &.{}, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10", true);
    long.rows = 4;
    const cases = [_]struct { u32, u8, [4]bool }{
        .{ 0, 1, .{ true, true, false, false } },
        .{ 3, 4, .{ false, true, true, false } },
        .{ 100, 7, .{ false, false, true, true } },
    };
    for (cases) |case| {
        long.tool.scroll = case[0];
        const surface = try long.draw(arena, 20);
        try testing.expectEqual(@as(u16, 7), surface.size.height);
        try testing.expectEqualStrings("\u{2713} bash seq 10 \u{25be}", try rowText(arena, surface, 0));
        const thumb: u16 = @intCast(std.mem.findScalar(bool, &case[2], true).?);
        try testing.expectEqual(default_theme.scrollbar.fg, cellAt(surface, 19, 2 + thumb).?.style.fg);
        try testing.expectEqualStrings(
            "  \u{256d}────────────────\u{256e}",
            try rowText(arena, surface, 1),
        );
        for (case[2], 0..) |marked, row| {
            const side = if (marked) "\u{2503}" else "\u{2502}";
            const expected = try arena.print("  \u{2502} {d: <15}{s}", .{ case[1] + row, side });
            try testing.expectEqualStrings(expected, try rowText(arena, surface, @intCast(row + 2)));
        }
        try testing.expectEqualStrings(
            "  \u{2570}─── show all \u{2195} ─\u{256f}",
            try rowText(arena, surface, 6),
        );
    }

    long.tool.full = true;
    const full = try long.draw(arena, 20);
    try testing.expectEqual(@as(u16, 13), full.size.height);
    try testing.expectEqualStrings("  \u{2502} 10             \u{2502}", try rowText(arena, full, 11));
    try testing.expectEqualStrings(
        "  \u{2570}── show less \u{2195} ─\u{256f}",
        try rowText(arena, full, 12),
    );
    try testing.expectEqualStrings("\u{2713} bash seq 10 \u{25be}", try rowText(arena, full, 0));

    var short: TestTool = try .init(arena, .ok, "seq 4", &.{}, "1\n2\n3\n4", true);
    short.rows = 4;
    try testing.expectEqualStrings("\u{2713} bash seq 4 \u{25be}", try rowText(arena, try short.draw(arena, 20), 0));

    // A running call shows the output that it streamed, from its offset.
    var running: TestTool = try .init(arena, .running, "seq 10", &.{}, "", true);
    running.rows = 4;
    running.tool.output = .fromOwnedSlice(try arena.dupe(u8, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"));
    try testing.expect(expandable(&running.tool));
    for ([_]struct { u32, u8 }{ .{ std.math.maxInt(u32), 7 }, .{ 3, 4 } }) |case| {
        running.tool.scroll = case[0];
        const surface = try running.draw(arena, 20);
        try testing.expectEqual(@as(u16, 7), surface.size.height);
        for (0..4) |row| {
            try testing.expectStringStartsWith(
                try rowText(arena, surface, @intCast(row + 2)),
                try arena.print("  \u{2502} {d} ", .{case[1] + row}),
            );
        }
    }
    // Narrow widths at or below the box chrome width render empty without crashing.
    try testing.expectEqual(@as(u16, 1), (try running.draw(arena, 4)).size.height);
    running.tool.state = .ok;
    running.tool.expanded = try .init(arena, &.{.{ .text = "done" }});
    running.tool.scroll = 0;
    try testing.expectEqualStrings(
        "  \u{2502} done           \u{2502}",
        try rowText(arena, try running.draw(arena, 20), 2),
    );
}

test "the call of a body in a box keeps its part of the box while the result scrolls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var long: TestTool = try .init(arena, .ok, "seq 10", &.{}, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10", true);
    long.tool.call_expanded = try .init(arena, &.{.{ .text = "cd src\nseq 10" }});
    long.rows = 6;
    for ([_]u32{ 0, 6 }) |scroll| {
        long.tool.scroll = scroll;
        const surface = try long.draw(arena, 20);
        try testing.expectEqual(@as(u16, 10), surface.size.height);
        try testing.expectEqualStrings("\u{2713} bash seq 10 \u{25be}", try rowText(arena, surface, 0));
        try testing.expectEqualStrings(
            "  \u{256d}────────────────\u{256e}",
            try rowText(arena, surface, 1),
        );
        try testing.expectEqualStrings("  \u{2502} cd src         \u{2502}", try rowText(arena, surface, 2));
        try testing.expectEqualStrings("  \u{2502} seq 10         \u{2502}", try rowText(arena, surface, 3));
        try testing.expectEqualStrings(
            "  \u{251c}────────────────\u{2524}",
            try rowText(arena, surface, 4),
        );
        for (0..4) |row| {
            const marked = if (scroll == 0) row < 2 else row >= 2;
            const expected = try arena.print("  \u{2502} {d: <15}{s}", .{
                scroll + row + 1,
                if (marked) "\u{2503}" else "\u{2502}",
            });
            try testing.expectEqualStrings(expected, try rowText(arena, surface, @intCast(row + 5)));
        }
        try testing.expectEqualStrings(
            "  \u{2570}─── show all \u{2195} ─\u{256f}",
            try rowText(arena, surface, 9),
        );
    }

    long.tool.call_expanded = try .init(arena, &.{.{ .text = "a\nb\nc\nd\ne\nf\ng" }});
    long.tool.scroll = 0;
    const tall = try long.draw(arena, 24);
    try testing.expectEqual(@as(u16, 10), tall.size.height);
    try testing.expectEqualStrings(
        "  \u{256d}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}" ++
            "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{256e}",
        try rowText(arena, tall, 1),
    );
    try testing.expectEqualStrings("  \u{2502} a", (try rowText(arena, tall, 2))[0..7]);
    try testing.expectEqualStrings("  \u{2502} c", (try rowText(arena, tall, 4))[0..7]);
    try testing.expectEqualStrings(
        "  \u{251c}\u{2500} 4 more lines \u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2524}",
        try rowText(arena, tall, 5),
    );
    try testing.expectEqualStrings("  \u{2502} 1", (try rowText(arena, tall, 6))[0..7]);
    try testing.expectEqualStrings("  \u{2502} 3", (try rowText(arena, tall, 8))[0..7]);

    long.tool.full = true;
    const expanded = try long.draw(arena, 24);
    try testing.expectEqual(@as(u16, 21), expanded.size.height);
    try testing.expectEqualStrings("  \u{2502} g", (try rowText(arena, expanded, 8))[0..7]);
    try testing.expectEqualStrings(
        "  \u{251c}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}" ++
            "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2524}",
        try rowText(arena, expanded, 9),
    );
    try testing.expectEqualStrings("  \u{2502} 1", (try rowText(arena, expanded, 10))[0..7]);
    try testing.expectEqualStrings("  \u{2502} 10", (try rowText(arena, expanded, 19))[0..8]);
}

test "an open call shows the pictures of its result below its text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var shot: TestTool = try .init(arena, .ok, "shot.png", &.{}, "shot.png: image/png", true);
    shot.tool.pictures = &.{.{ .id = 3, .width = 20, .height = 40 }};
    const surface = try shot.draw(arena, 30);

    const row, const picture = for (0..surface.size.height) |row| {
        const found = for (0..surface.size.width) |col| {
            if (imageAt(surface, @intCast(col), @intCast(row))) |found| break found;
        } else continue;
        break .{ row, found };
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(3, picture.img_id);
    try testing.expectEqual(2, picture.rows);
    const above = try rowText(arena, surface, @intCast(row - 1));
    try testing.expectEqualStrings("shot.png: image/png", std.mem.trim(u8, above, " \u{2502}"));
}

test "a failed call hides its error text until expanded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var failed: TestTool = try .init(arena, .failed, "cat x", &.{}, "x: FileNotFound\ntrace", false);
    const collapsed = try failed.draw(arena, 30);
    try testing.expectEqual(@as(u16, 1), collapsed.size.height);
    try testing.expectEqualStrings("\u{2717} bash cat x \u{25b8}", try rowText(arena, collapsed, 0));
    try testing.expectEqual(default_theme.failed.fg, cellAt(collapsed, 0, 0).?.style.fg);

    failed.tool.open = true;
    const expanded = try failed.draw(arena, 30);
    try testing.expect(expanded.size.height > 1);
    var found = false;
    for (1..expanded.size.height) |row| {
        if (std.mem.find(u8, try rowText(arena, expanded, @intCast(row)), "x: FileNotFound") != null) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "a parent call shows its nested call count and stays expandable even with empty bodies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var parent: TestTool = try .init(arena, .ok, "run()", &.{}, "", false);
    parent.tool.name = "lua";
    const single_w = try gutters.gutter(
        arena,
        mark(&parent.tool, &Look.default),
        try widget(arena, &parent.tool, default_theme, 0, .{ .children = 1 }),
    );
    const single = try single_w.draw(
        context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }),
    );
    try testing.expectEqualStrings("\u{2713} lua run()  1 call \u{25b8}", try rowText(arena, single, 0));

    parent.tool.summary = try .init(arena, &.{.{ .text = "ok" }});
    const summary_w = try gutters.gutter(
        arena,
        mark(&parent.tool, &Look.default),
        try widget(arena, &parent.tool, default_theme, 0, .{ .children = 3 }),
    );
    const with_summary = try summary_w.draw(
        context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }),
    );
    try testing.expectEqualStrings(
        "\u{2713} lua run()  ok \u{b7} 3 calls \u{25b8}",
        try rowText(arena, with_summary, 0),
    );

    parent.tool.state = .running;
    parent.tool.started_ms = 1000;
    const running_w = try gutters.gutter(
        arena,
        mark(&parent.tool, &Look.default),
        try widget(arena, &parent.tool, default_theme, 3500, .{ .children = 2 }),
    );
    const running = try running_w.draw(
        context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }),
    );
    try testing.expectEqualStrings("  lua run()  2s \u{b7} 2 calls \u{25b8}", try rowText(arena, running, 0));
}

test "completed top-level and nested calls show elapsed time in tenths" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var nested: TestTool = try .init(arena, .ok, "a.txt", &.{}, "hi", false);
    nested.tool.name = "read";
    nested.tool.parent = "call-1";
    nested.tool.elapsed_ms = 340;
    const only_elapsed = try (try gutters.gutter(
        arena,
        mark(&nested.tool, &Look.default),
        try widget(arena, &nested.tool, default_theme, 0, .{}),
    )).draw(context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }));
    try testing.expectEqualStrings("\u{2713} read a.txt  0.3s \u{25b8}", try rowText(arena, only_elapsed, 0));

    nested.tool.summary = try .init(arena, &.{.{ .text = "12 lines" }});
    nested.tool.elapsed_ms = 1240;
    const with_summary = try (try gutters.gutter(
        arena,
        mark(&nested.tool, &Look.default),
        try widget(arena, &nested.tool, default_theme, 0, .{}),
    )).draw(context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }));
    try testing.expectEqualStrings(
        "\u{2713} read a.txt  12 lines \u{b7} 1.2s \u{25b8}",
        try rowText(arena, with_summary, 0),
    );

    nested.tool.state = .failed;
    nested.tool.summary = try .init(arena, &.{.{ .text = "exit 1" }});
    nested.tool.elapsed_ms = 50;
    const failed = try (try gutters.gutter(
        arena,
        mark(&nested.tool, &Look.default),
        try widget(arena, &nested.tool, default_theme, 0, .{}),
    )).draw(context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }));
    try testing.expectEqualStrings("\u{2717} read a.txt  exit 1 \u{b7} 0.1s \u{25b8}", try rowText(arena, failed, 0));

    nested.tool.state = .ok;
    nested.tool.parent = null;
    nested.tool.summary = try .init(arena, &.{.{ .text = "12 lines" }});
    nested.tool.elapsed_ms = 340;
    const top_level = try (try gutters.gutter(
        arena,
        mark(&nested.tool, &Look.default),
        try widget(arena, &nested.tool, default_theme, 0, .{}),
    )).draw(context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }));
    try testing.expectEqualStrings(
        "\u{2713} read a.txt  12 lines \u{b7} 0.3s \u{25b8}",
        try rowText(arena, top_level, 0),
    );

    nested.tool.elapsed_ms = 49;
    const sub_tenth = try (try gutters.gutter(
        arena,
        mark(&nested.tool, &Look.default),
        try widget(arena, &nested.tool, default_theme, 0, .{}),
    )).draw(context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }));
    try testing.expectEqualStrings("\u{2713} read a.txt  12 lines \u{25b8}", try rowText(arena, sub_tenth, 0));

    nested.tool.summary = .{};
    nested.tool.elapsed_ms = 0;
    const zero_only = try (try gutters.gutter(
        arena,
        mark(&nested.tool, &Look.default),
        try widget(arena, &nested.tool, default_theme, 0, .{}),
    )).draw(context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }));
    try testing.expectEqualStrings("\u{2713} read a.txt \u{25b8}", try rowText(arena, zero_only, 0));
}

test "a finished call held as running withholds final summary, elapsed time, and result body" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var held: TestTool = try .init(
        arena,
        .ok,
        "echo hi",
        &.{.{ .text = "1 line", .style = .{ .role = .muted } }},
        "final result",
        false,
    );
    held.tool.parent = "parent-1";
    held.tool.started_ms = 1000;
    held.tool.elapsed_ms = 250;
    held.tool.held = .running;
    held.tool.pictures = &.{.{ .id = 7, .width = 20, .height = 40 }};
    held.now_ms = 4000;

    try testing.expect(!expandable(&held.tool));
    const collapsed = try held.draw(arena, 40);
    try testing.expectEqualStrings("  bash echo hi  3s", try rowText(arena, collapsed, 0));

    held.tool.open = true;
    const open_held = try held.draw(arena, 40);
    try testing.expectEqual(@as(u16, 1), open_held.size.height);

    held.tool.output = .fromOwnedSlice(try arena.dupe(u8, "live line\n"));
    try testing.expect(expandable(&held.tool));
    const open_streaming = try held.draw(arena, 40);
    try testing.expectEqual(@as(u16, 4), open_streaming.size.height);
    try testing.expect(std.mem.find(u8, try rowText(arena, open_streaming, 2), "live line") != null);
    for (0..open_streaming.size.height) |row| for (0..open_streaming.size.width) |col| {
        try testing.expectEqual(null, imageAt(open_streaming, @intCast(col), @intCast(row)));
    };

    held.tool.output = .empty;
    held.tool.held = .none;
    try testing.expect(expandable(&held.tool));
    const settled = try held.draw(arena, 40);
    try testing.expectEqualStrings(
        "\u{2713} bash echo hi  1 line \u{b7} 0.3s \u{25be}",
        try rowText(arena, settled, 0),
    );
    try testing.expect(std.mem.find(u8, try rowText(arena, settled, 2), "final result") != null);
}

test "markdown tool result renders formatted markdown inside the box" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tool: transcripts.ToolResult = .{
        .id = "c1",
        .name = "agent.spawn",
        .call = .{ .text = "check" },
        .state = .ok,
        .open = true,
        .expanded = try .init(arena, &.{.{ .text = "**Answer:** `ok`" }}),
        .markdown = true,
    };
    const w = try widget(arena, &tool, default_theme, 0, .{});
    const surface = try w.draw(
        context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }),
    );
    // Row 0 is header, row 1 is top border, row 2 is rendered markdown without raw ** or backticks.
    const line = try rowText(arena, surface, 2);
    try testing.expect(std.mem.find(u8, line, "Answer: ok") != null);
    try testing.expect(std.mem.find(u8, line, "**") == null);
    try testing.expect(std.mem.find(u8, line, "`") == null);
}

test "markdown tool call body renders formatted markdown inside the box" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tool: transcripts.ToolResult = .{
        .id = "c1",
        .name = "agent.spawn",
        .call = .{ .text = "researcher: check" },
        .state = .ok,
        .open = true,
        .call_expanded = try .init(arena, &.{.{ .text = "**Task:** read `src`" }}),
        .call_markdown = true,
    };
    const w = try widget(arena, &tool, default_theme, 0, .{});
    const surface = try w.draw(
        context(arena).withConstraints(.{ .width = 40, .height = 0 }, .{ .width = 40, .height = null }),
    );
    const line = try rowText(arena, surface, 2);
    try testing.expect(std.mem.find(u8, line, "Task: read src") != null);
    try testing.expect(std.mem.find(u8, line, "**") == null);
    try testing.expect(std.mem.find(u8, line, "`") == null);
}

test "compact tool headers use the icon when available" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cache: tui_icons.Icons = .init(testing.allocator);
    defer cache.deinit();

    var tool: transcripts.ToolResult = .{
        .id = "c1",
        .name = "bash",
        .icon = "terminal",
        .call = try .init(arena, &.{.{ .text = "ls -la" }}),
        .state = .ok,
    };
    const with_icon = try widget(arena, &tool, default_theme, 0, .{ .icons = &cache });
    const surf = try with_icon.draw(
        context(arena).withConstraints(.{ .width = 40, .height = 1 }, .{ .width = 40, .height = 1 }),
    );
    try testing.expect(imageAt(surf, 0, 0) != null);
    try testing.expectEqualStrings("l", cellAt(surf, 3, 0).?.char.grapheme);

    const no_icon = try widget(arena, &tool, default_theme, 0, .{});
    const plain = try no_icon.draw(
        context(arena).withConstraints(.{ .width = 40, .height = 1 }, .{ .width = 40, .height = 1 }),
    );
    try testing.expect(imageAt(plain, 0, 0) == null);
    try testing.expectEqualStrings("b", cellAt(plain, 0, 0).?.char.grapheme);
}

test "diff lines tint the full box interior and keep an unbroken left border" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var tool: transcripts.ToolResult = .{
        .id = "edit-1",
        .name = "edit",
        .call = .{ .text = "a.zig" },
        .state = .ok,
        .open = true,
        .expanded = try .init(arena, &.{
            .{ .text = "1 ", .style = .{ .role = .muted, .prefix = true } },
            .{ .text = "  ", .style = .{ .role = .normal, .prefix = true } },
            .{ .text = "ctx\n" },
            .{ .text = "2 ", .style = .{ .role = .muted, .prefix = true } },
            .{ .text = "- ", .style = .{ .role = .removed, .prefix = true } },
            .{ .text = "old line\n", .style = .{ .role = .removed } },
            .{ .text = "2 ", .style = .{ .role = .muted, .prefix = true } },
            .{ .text = "+ ", .style = .{ .role = .added, .prefix = true } },
            .{ .text = "added line that wraps cleanly", .style = .{ .role = .added } },
        }),
    };

    const width: u16 = 26;
    const w = try widget(arena, &tool, default_theme, 0, .{});
    const surface = try w.draw(
        context(arena).withConstraints(.{ .width = width, .height = 0 }, .{ .width = width, .height = null }),
    );
    const expected = diffBg(default_theme, &.{});

    try testing.expectEqual(@as(u16, 7), surface.size.height);
    for (2..6) |r| {
        const left_border = cellAt(surface, 0, @intCast(r)).?;
        try testing.expectEqualStrings("\u{2502}", left_border.char.grapheme);
        try testing.expectEqual(vaxis.Color.default, left_border.style.bg);
    }

    for (1..width - 1) |col| {
        try testing.expectEqual(vaxis.Color.default, cellAt(surface, @intCast(col), 2).?.style.bg);
        try testing.expectEqual(expected.removed, cellAt(surface, @intCast(col), 3).?.style.bg);
        try testing.expectEqual(expected.added, cellAt(surface, @intCast(col), 4).?.style.bg);
        try testing.expectEqual(expected.added, cellAt(surface, @intCast(col), 5).?.style.bg);
    }

    var cache: tui_icons.Icons = .init(testing.allocator);
    defer cache.deinit();
    const with_icons = try (try widget(arena, &tool, default_theme, 0, .{ .icons = &cache })).draw(
        context(arena).withConstraints(.{ .width = width, .height = 0 }, .{ .width = width, .height = null }),
    );
    for (2..6) |r| {
        const left = cellAt(with_icons, 0, @intCast(r)).?;
        const right = cellAt(with_icons, width - 1, @intCast(r)).?;
        try testing.expectEqual(null, imageAt(with_icons, 0, @intCast(r)));
        try testing.expectEqual(null, imageAt(with_icons, width - 1, @intCast(r)));
        try testing.expectEqualStrings("\u{2502}", left.char.grapheme);
        try testing.expectEqualStrings("\u{2502}", right.char.grapheme);
    }

    var rgb_theme = default_theme.*;
    const canvas_bg: vaxis.Color = .{ .rgb = .{ 0x2e, 0x34, 0x40 } };
    rgb_theme.roles.set(.normal, .{ .fg = .{ .rgb = .{ 0xd8, 0xde, 0xe9 } }, .bg = canvas_bg });
    rgb_theme.roles.set(.added, .{ .fg = .{ .rgb = .{ 0xa3, 0xbe, 0x8c } } });
    rgb_theme.roles.set(.removed, .{ .fg = .{ .rgb = .{ 0xbf, 0x61, 0x6a } } });
    rgb_theme.syntax.set(.keyword, .{ .fg = .{ .rgb = .{ 0x81, 0xa1, 0xc1 } }, .bg = canvas_bg });
    var highlighted: transcripts.ToolResult = .{
        .id = "edit-2",
        .name = "edit",
        .call = .{ .text = "a.zig" },
        .state = .ok,
        .open = true,
        .expanded = try .init(arena, &.{
            .{ .text = "1 ", .style = .{ .role = .muted, .prefix = true } },
            .{ .text = "+ ", .style = .{ .role = .added, .prefix = true } },
            .{ .text = "    " },
            .{ .text = "try" },
            .{ .text = " ok();" },
        }),
        .tokens = &.{ null, null, null, .keyword, null },
    };
    const rgb_expected = diffBg(&rgb_theme, &.{});
    const rgb_surf = try (try widget(arena, &highlighted, &rgb_theme, 0, .{})).draw(
        context(arena).withConstraints(.{ .width = width, .height = 0 }, .{ .width = width, .height = null }),
    );
    for (1..width - 1) |col| {
        try testing.expectEqual(rgb_expected.added, cellAt(rgb_surf, @intCast(col), 2).?.style.bg);
    }
}

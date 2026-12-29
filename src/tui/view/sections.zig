//! Lays out a rendered body's part titles and contents, with an arrow before
//! each title that folds.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const owned = @import("../../base/owned.zig");
const content = @import("../../protocol/content.zig");
const Conversions = @import("../Conversions.zig");
const editors = @import("../editor.zig");
const folding = @import("../folds.zig");
const tui_icons = @import("../icons.zig");
const images = @import("../images.zig");
const syntax = @import("../text/syntax.zig");
const transcripts = @import("../transcript.zig");
const body_view = @import("body.zig");
const Section = body_view.Section;
const CopyButton = @import("copy_button.zig");
const view_diagram = @import("diagram.zig");
const view_markdown = @import("markdown.zig");
const mouse_view = @import("mouse.zig");
const selections = @import("selection.zig");
const view_text = @import("text.zig");
const themes = @import("theme.zig");
const Theme = themes.Theme;

const indent = "  ";
const max_input_rows: u16 = 6;

/// A body in the transcript.
pub const Place = struct {
    transcript: *transcripts.Transcript,
    index: usize,
};

pub const Options = struct {
    theme: *const Theme,
    languages: ?*syntax.Languages = null,
    /// Whether Markdown keeps its source for a selection to copy.
    sources: bool = false,
    diff_bg: view_text.DiffBg = .{},
    /// The item whose parts a click on a title folds.
    place: ?Place = null,
    /// Decoded PNG pictures owned by the enclosing display or tool item.
    pictures: []const images.Picture = &.{},
    /// Optional vector visuals for Markdown and Mermaid diagrams.
    visuals: view_markdown.Visuals = .{},
};

/// Widget identity used by `Screen` to route the terminal cursor into a
/// focused inline `application/vnd.jig.input+json` field.
pub fn focusedInputWidget(transcript: *transcripts.Transcript) vxfw.Widget {
    return .{ .userdata = transcript, .drawFn = focusedInputDraw };
}

fn focusedInputDraw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    return vxfw.Surface.empty(.{ .userdata = undefined, .drawFn = focusedInputDraw });
}

/// Builds one row group for each section of `block`.
pub fn widget(
    arena: Allocator,
    block: content.Block,
    tokens: []const ?syntax.Kind,
    sections: []const Section,
    options: Options,
) Allocator.Error!vxfw.Widget {
    var rows: std.ArrayList(vxfw.Widget) = try .initCapacity(arena, sections.len);
    for (sections) |section| {
        const child: ?vxfw.Widget = if (section.kind == .actions or section.kind == .input or section.kind == .tabs)
            null
        else
            try sectionWidget(arena, block, tokens, section, options) orelse continue;
        if (child == null and section.actions.len == 0 and section.input == null and section.tabs.len == 0) continue;
        const row = try arena.create(Row);
        row.* = .{
            .section = section,
            .child = child,
            .theme = options.theme,
            .place = options.place,
            .visuals = options.visuals,
        };
        rows.appendAssumeCapacity(row.widget());
    }
    const column = try arena.create(view_text.Column);
    column.* = .{ .children = rows.items };
    return column.widget();
}

fn sectionWidget(
    arena: Allocator,
    block: content.Block,
    tokens: []const ?syntax.Kind,
    section: Section,
    options: Options,
) Allocator.Error!?vxfw.Widget {
    const theme = options.theme;
    const part = section.blockOf(block);
    const text_widget: ?vxfw.Widget = if (section.kind == .image)
        null
    else if (section.kind == .markdown and part.runs.len == 1)
        try view_markdown.widgetWithVisuals(
            arena,
            part.slice(part.runs[0]),
            theme,
            options.languages,
            .{},
            .join,
            options.sources,
            options.visuals,
        )
    else if (section.kind == .mermaid and part.runs.len == 1)
        (try view_diagram.parseWidget(arena, part.slice(part.runs[0]), .{}, theme, .{
            .cache = options.visuals.diagrams,
            .palette = options.visuals.palette,
        })) orelse try view_text.layoutStyledWithDiffBg(
            arena,
            part,
            section.tokensOf(tokens),
            theme,
            options.diff_bg,
        )
    else
        try view_text.layoutStyledWithDiffBg(
            arena,
            part,
            section.tokensOf(tokens),
            theme,
            options.diff_bg,
        );

    const inline_child = try attachSectionPictures(arena, section, text_widget, options.pictures);
    var child = if (section.deferred) |deferred|
        try deferredWidget(arena, deferred, inline_child, options)
    else
        inline_child orelse return null;

    if (section.fold != .none) {
        const arrow = if (section.fold == .expanded) "\u{25be} " else "\u{25b8} ";
        const hanging = try arena.create(view_text.Hanging);
        hanging.* = .{
            .prefix = try arena.dupe(vaxis.Segment, &.{.{ .text = arrow, .style = theme.decoration }}),
            .child = child,
        };
        child = hanging.widget();
    }
    if (section.depth == 0) return child;
    const spaces = try arena.alloc(u8, indent.len * section.depth);
    @memset(spaces, ' ');
    const prefixed = try arena.create(view_text.Prefixed);
    prefixed.* = .{ .prefix = spaces, .child = child };
    return prefixed.widget();
}

fn deferredWidget(
    arena: Allocator,
    deferred: Section.Deferred,
    fallback: ?vxfw.Widget,
    options: Options,
) Allocator.Error!vxfw.Widget {
    const shown = fallback orelse try columnOf(arena, &.{});
    const conversions = options.visuals.conversions orelse return shown;
    const out = try arena.create(Deferred);
    out.* = .{ .conversions = conversions, .source = deferred, .fallback = shown, .options = options };
    return out.widget();
}

fn columnOf(arena: Allocator, children: []const vxfw.Widget) Allocator.Error!vxfw.Widget {
    const column = try arena.create(view_text.Column);
    column.* = .{ .children = children };
    return column.widget();
}

/// Content that the core returns on request, or a fallback until then.
const Deferred = struct {
    conversions: *Conversions,
    source: Section.Deferred,
    fallback: vxfw.Widget,
    options: Options,

    fn widget(self: *const Deferred) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const Deferred = @ptrCast(@alignCast(ptr));
        const drawn = self.conversions.shownContent(self.source.id, self.source.previous);
        return (try self.shown(ctx.arena, drawn)).measure(ctx);
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Deferred = @ptrCast(@alignCast(ptr));
        const drawn = try self.conversions.drawContent(self.source.id, self.source.mime, self.source.previous);
        return (try self.shown(ctx.arena, drawn)).draw(ctx);
    }

    fn shown(self: *const Deferred, arena: Allocator, drawn: Conversions.Drawn) Allocator.Error!vxfw.Widget {
        const form = drawn.form orelse {
            const size = if (drawn.answered) null else self.reserved();
            return self.pictureWidget(arena, size orelse return self.fallback);
        };
        return switch (form) {
            .picture => |picture| self.pictureWidget(arena, picture),
            .content => |found| contentWidget(
                arena,
                try owned.dupe(arena, found),
                self.source.file,
                self.fallback,
                self.options,
            ),
            .text => self.fallback,
        };
    }

    /// The space of an image that has not arrived. Null when the terminal cannot
    /// show it.
    fn reserved(self: *const Deferred) ?images.Picture {
        if (self.options.visuals.diagrams == null) return null;
        if (self.conversions.refused(self.source.mime)) return null;
        return .blank(self.source.image_size orelse return null, self.conversions.store.max_pixels);
    }

    fn pictureWidget(self: *const Deferred, arena: Allocator, picture: images.Picture) Allocator.Error!vxfw.Widget {
        const picture_widget = try picture.widget(arena);
        if (self.source.caption.len == 0) return picture_widget;
        const caption = try view_text.text(
            arena,
            try arena.dupe(vaxis.Segment, &.{.{ .text = self.source.caption }}),
            self.options.theme.caption,
            true,
        );
        return columnOf(arena, try arena.dupe(vxfw.Widget, &.{ picture_widget, caption }));
    }
};

fn contentWidget(
    arena: Allocator,
    found: content.ContentResult,
    file: ?content.File,
    fallback: vxfw.Widget,
    outer: Options,
) Allocator.Error!vxfw.Widget {
    const rendered = try body_view.render(arena, outer.languages, &.{.{
        .file = file,
        .bundle = .{ .entries = &.{.{ .mime = found.mime, .value = found.value }} },
    }});
    if (rendered.sections.len > 0) {
        var options = outer;
        options.place = null;
        options.pictures = &.{};
        return widget(arena, rendered.block, rendered.tokens, rendered.sections, options);
    }
    if (rendered.markdown) return view_markdown.widgetWithVisuals(
        arena,
        rendered.block.text,
        outer.theme,
        outer.languages,
        .{},
        .join,
        outer.sources,
        outer.visuals,
    );
    return try view_text.layoutStyledWithDiffBg(
        arena,
        rendered.block,
        rendered.tokens,
        outer.theme,
        outer.diff_bg,
    ) orelse fallback;
}

fn attachSectionPictures(
    arena: Allocator,
    section: Section,
    text_widget: ?vxfw.Widget,
    pictures: []const images.Picture,
) Allocator.Error!?vxfw.Widget {
    if (section.kind == .title or section.kind == .actions or pictures.len == 0) return text_widget;
    var items: std.ArrayList(vxfw.Widget) = .empty;
    for (pictures) |pic| {
        if (pic.hidden or pic.part != section.part) continue;
        try items.append(arena, try pic.widget(arena));
    }
    if (items.items.len == 0) return text_widget;
    if (text_widget) |text| try items.append(arena, text);
    if (items.items.len == 1) return items.items[0];
    const column = try arena.create(view_text.Column);
    column.* = .{ .children = items.items };
    return column.widget();
}

const ActionChip = struct {
    action: content.Part.Action,
    theme: *const Theme,
    place: ?Place,

    fn widget(self: *const ActionChip) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw };
    }

    fn measuredWidth(action: content.Part.Action, ctx: vxfw.DrawContext) u16 {
        const label = action.label orelse action.name;
        const text_w = ctx.stringWidth(label);
        return @intCast(@min(std.math.maxInt(u16), text_w + 2));
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *ActionChip = @ptrCast(@alignCast(ptr));
        const label = self.action.label orelse self.action.name;
        const segs = try ctx.arena.dupe(vaxis.Segment, &.{
            .{ .text = "[", .style = self.theme.decoration },
            .{ .text = label, .style = self.theme.role(.accent) },
            .{ .text = "]", .style = self.theme.decoration },
        });
        const rich = try ctx.arena.create(vxfw.RichText);
        rich.* = .{
            .text = segs,
            .softwrap = false,
            .overflow = .clip,
            .width_basis = .longest_line,
        };
        const text_surf = try rich.widget().draw(ctx);
        if (self.place == null) return text_surf;
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = text_surf },
            .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = .{
                    .size = text_surf.size,
                    .widget = mouse_view.clickable(ActionChip, self, .{ .click = click }),
                    .buffer = &.{},
                    .children = &.{},
                },
            },
        });
        return .{
            .size = text_surf.size,
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    fn click(self: *ActionChip, _: *vxfw.EventContext) !void {
        const place = self.place orelse return;
        place.transcript.part_action_click = .{
            .name = self.action.name,
            .args = self.action.args.text,
        };
    }
};

const InputClickTarget = struct {
    place: Place,
    key: folding.Key,
    submit: bool,

    fn click(self: *InputClickTarget, _: *vxfw.EventContext) !void {
        self.place.transcript.part_input_click = .{
            .index = self.place.index,
            .key = self.key,
            .submit = self.submit,
        };
    }

    fn hover(self: *InputClickTarget, _: *vxfw.EventContext) !void {
        if (!self.submit) return;
        self.place.transcript.part_input_hover = .{
            .index = self.place.index,
            .key = self.key,
        };
    }
};

const TabClickTarget = struct {
    place: Place,
    container: folding.Key,
    child: folding.Key,

    fn click(self: *TabClickTarget, _: *vxfw.EventContext) !void {
        self.place.transcript.tab_click = .{
            .index = self.place.index,
            .container = self.container,
            .child = self.child,
        };
    }
};

fn contrastingRgb(bg: [3]u8, palette: *const vaxis.Palette) [3]u8 {
    const luma: u32 = @as(u32, bg[0]) * 299 + @as(u32, bg[1]) * 587 + @as(u32, bg[2]) * 114;
    if (luma > 145_000) {
        if (palette.bg) |term_bg| {
            const term_luma: u32 = @as(u32, term_bg[0]) * 299 + @as(u32, term_bg[1]) * 587 + @as(u32, term_bg[2]) * 114;
            if (term_luma < 120_000) return term_bg;
        }
        return .{ 16, 18, 24 };
    }
    return .{ 250, 250, 252 };
}

fn inputBorderBg(theme: *const Theme, palette: *const vaxis.Palette) ?[3]u8 {
    const normal = theme.role(.normal);
    return if (normal.bg != .default) tui_icons.colorToRgb(normal.bg, palette) else palette.bg;
}

fn drawInputBorder(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    theme: *const Theme,
    visuals: view_markdown.Visuals,
    border_style: vaxis.Style,
) Allocator.Error!void {
    const w = surface.size.width;
    const h = surface.size.height;
    if (w < 2 or h < 2) return;
    if (visuals.icons) |icons| {
        if (icons.enabled) {
            if (inputBorderBg(theme, visuals.palette)) |fill| {
                const border_fg = tui_icons.styleForeground(border_style, visuals.palette);
                const line = tui_icons.colorToRgb(border_fg, visuals.palette);
                if (try drawGraphicalBorder(ctx, surface, icons, line, fill)) return;
            }
        }
    }
    const right = w - 1;
    const bottom = h - 1;
    surface.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = border_style });
    surface.writeCell(right, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = border_style });
    surface.writeCell(0, bottom, .{ .char = .{ .grapheme = "╰", .width = 1 }, .style = border_style });
    surface.writeCell(right, bottom, .{ .char = .{ .grapheme = "╯", .width = 1 }, .style = border_style });
    for (1..right) |c| {
        surface.writeCell(@intCast(c), 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_style });
        surface.writeCell(@intCast(c), bottom, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_style });
    }
    for (1..bottom) |r| {
        surface.writeCell(0, @intCast(r), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border_style });
        surface.writeCell(right, @intCast(r), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border_style });
    }
}

fn drawGraphicalBorder(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    icons: *tui_icons.Icons,
    line: [3]u8,
    fill: [3]u8,
) Allocator.Error!bool {
    const right = surface.size.width - 1;
    const bottom = surface.size.height - 1;
    const tl = try icons.resolveBorder(.top_left, line, fill, ctx.cell_size) orelse return false;
    const tr = try icons.resolveBorder(.top_right, line, fill, ctx.cell_size) orelse return false;
    const bl = try icons.resolveBorder(.bottom_left, line, fill, ctx.cell_size) orelse return false;
    const br = try icons.resolveBorder(.bottom_right, line, fill, ctx.cell_size) orelse return false;
    surface.transparent = true;
    try placeBorderPart(ctx, surface, tl, 0, 0, 1, 1);
    try placeBorderPart(ctx, surface, tr, 0, right, 1, 1);
    try placeBorderPart(ctx, surface, bl, bottom, 0, 1, 1);
    try placeBorderPart(ctx, surface, br, bottom, right, 1, 1);
    if (right > 1) {
        const top = try icons.resolveBorder(.top, line, fill, ctx.cell_size) orelse return false;
        const bot = try icons.resolveBorder(.bottom, line, fill, ctx.cell_size) orelse return false;
        try placeBorderPart(ctx, surface, top, 0, 1, 1, right - 1);
        try placeBorderPart(ctx, surface, bot, bottom, 1, 1, right - 1);
    }
    if (bottom > 1) {
        const left = try icons.resolveBorder(.left, line, fill, ctx.cell_size) orelse return false;
        const right_edge = try icons.resolveBorder(.right, line, fill, ctx.cell_size) orelse return false;
        try placeBorderPart(ctx, surface, left, 1, 0, bottom - 1, 1);
        try placeBorderPart(ctx, surface, right_edge, 1, right, bottom - 1, 1);
    }
    return true;
}

fn placeBorderPart(
    ctx: vxfw.DrawContext,
    surface: *vxfw.Surface,
    icon: tui_icons.Placement,
    row: u16,
    col: u16,
    rows: u16,
    cols: u16,
) Allocator.Error!void {
    for (row..row + rows) |r| {
        @memset(surface.buffer[r * surface.size.width + col ..][0..cols], .{ .transparent = true });
    }
    var img = icon.image(col, row);
    img.rows = rows;
    img.cols = cols;
    try surface.addImage(ctx.arena, img);
}

fn sendButtonWidth(
    label: []const u8,
    icon_name: ?[]const u8,
    ctx: vxfw.DrawContext,
    visuals: view_markdown.Visuals,
    max_w: u16,
) u16 {
    const label_w: u16 = @intCast(@min(std.math.maxInt(u16), ctx.stringWidth(label)));
    const graphical = if (visuals.icons) |cache| cache.enabled else false;
    const has_icon = if (visuals.icons) |cache|
        if (icon_name) |name| cache.enabled and cache.sourceFor(name) != null else false
    else
        false;
    const raw: u16 = if (graphical)
        (if (has_icon) label_w +| 5 else label_w +| 4)
    else
        label_w +| 2;
    return @min(raw, max_w);
}

fn drawSendButton(
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    visuals: view_markdown.Visuals,
    label: []const u8,
    icon_name: ?[]const u8,
    hovered: bool,
    feedback: CopyButton.Feedback,
    max_w: u16,
) Allocator.Error!vxfw.Surface {
    if (max_w == 0) return vxfw.Surface.empty(owner);
    if (visuals.icons) |cache| {
        if (cache.enabled and max_w >= 4) {
            const palette = visuals.palette;
            const accent_color = tui_icons.styleForeground(theme.role(.accent), palette);
            const accent_rgb = tui_icons.colorToRgb(accent_color, palette);
            const pill_bg_rgb: [3]u8 = if (hovered)
                accent_rgb
            else if (inputBorderBg(theme, palette)) |base|
                vaxis.Palette.blend(base, accent_rgb, 0.24)
            else
                accent_rgb;
            const pill_bg: vaxis.Color = .{ .rgb = pill_bg_rgb };
            const pill_fg: vaxis.Color = if (hovered or inputBorderBg(theme, palette) == null)
                .{ .rgb = contrastingRgb(pill_bg_rgb, palette) }
            else
                accent_color;
            const left_cap = try cache.resolveBleed("pill-left", 1, pill_bg, palette, ctx.cell_size);
            const right_cap = try cache.resolveBleed("pill-right", 1, pill_bg, palette, ctx.cell_size);
            const icon_placed: ?tui_icons.Placement = if (icon_name) |name| blk: {
                if (cache.sourceFor(name) == null) break :blk null;
                if (feedback.active and cache.native_animation) {
                    break :blk try cache.resolveTransition(
                        name,
                        "check",
                        pill_fg,
                        theme.role(.added).fg,
                        palette,
                        ctx.cell_size,
                        feedback.seq,
                    );
                }
                break :blk try cache.resolve(name, pill_fg, palette, ctx.cell_size);
            } else null;

            if (left_cap != null and right_cap != null) {
                const label_w: u16 = @intCast(@min(std.math.maxInt(u16), ctx.stringWidth(label)));
                const fill_style: vaxis.Style = .{ .fg = pill_fg, .bg = pill_bg, .bold = true };
                if (icon_placed) |placed| {
                    const show_label = max_w >= 6 and label_w > 0;
                    const btn_w: u16 = if (show_label) @min(label_w +| 5, max_w) else 4;
                    var surf = try vxfw.Surface.init(ctx.arena, owner, .{ .width = btn_w, .height = 1 });
                    surf.transparent = true;
                    @memset(surf.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = fill_style });
                    surf.buffer[0] = .{ .transparent = true };
                    surf.buffer[btn_w - 1] = .{ .transparent = true };
                    if (left_cap) |cap| try surf.addImage(ctx.arena, cap.image(0, 0));
                    if (right_cap) |cap| try surf.addImage(ctx.arena, cap.image(btn_w - 1, 0));
                    try surf.addImage(ctx.arena, placed.image(1, 0));
                    if (show_label) {
                        const owned_label = try ctx.arena.dupe(u8, label);
                        view_text.writeClipped(&surf, ctx, 4, 0, btn_w - 1, owned_label, fill_style);
                    }
                    return surf;
                }
                const btn_w: u16 = @min(@max(label_w +| 4, 4), max_w);
                var surf = try vxfw.Surface.init(ctx.arena, owner, .{ .width = btn_w, .height = 1 });
                surf.transparent = true;
                @memset(surf.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = fill_style });
                surf.buffer[0] = .{ .transparent = true };
                surf.buffer[btn_w - 1] = .{ .transparent = true };
                if (left_cap) |cap| try surf.addImage(ctx.arena, cap.image(0, 0));
                if (right_cap) |cap| try surf.addImage(ctx.arena, cap.image(btn_w - 1, 0));
                if (btn_w > 4) {
                    const owned_label = try ctx.arena.dupe(u8, label);
                    view_text.writeClipped(&surf, ctx, 2, 0, btn_w - 2, owned_label, fill_style);
                }
                return surf;
            }
        }
    }

    const bracket_style: vaxis.Style = if (hovered) blk: {
        var st = theme.role(.accent);
        st.reverse = true;
        st.bold = true;
        break :blk st;
    } else theme.decoration;
    const label_style: vaxis.Style = if (hovered) bracket_style else theme.role(.accent);
    const segs = try ctx.arena.dupe(vaxis.Segment, &.{
        .{ .text = "[", .style = bracket_style },
        .{ .text = label, .style = label_style },
        .{ .text = "]", .style = bracket_style },
    });
    const rich = try ctx.arena.create(vxfw.RichText);
    rich.* = .{ .text = segs, .softwrap = false, .overflow = .clip, .width_basis = .longest_line };
    var chip_ctx = ctx;
    chip_ctx.min = .{ .width = 0, .height = 0 };
    chip_ctx.max = .{ .width = max_w, .height = 1 };
    return rich.widget().draw(chip_ctx);
}

/// One section's rows. A click on a title that folds opens or closes the part;
/// clicks on action chips dispatch `part_action_click` without toggling folds.
const Row = struct {
    section: Section,
    child: ?vxfw.Widget,
    theme: *const Theme,
    place: ?Place,
    visuals: view_markdown.Visuals = .{},

    fn widget(self: *const Row) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw };
    }

    fn chipsWidth(actions: []const content.Part.Action, ctx: vxfw.DrawContext) u16 {
        var total: u32 = 0;
        for (actions, 0..) |action, i| {
            if (i > 0) total += 1;
            total += ActionChip.measuredWidth(action, ctx);
        }
        return @intCast(@min(std.math.maxInt(u16), total));
    }

    fn appendChips(
        self: *const Row,
        ctx: vxfw.DrawContext,
        children: *std.ArrayList(vxfw.SubSurface),
        start_col: u16,
        row: u16,
        max_w: u16,
    ) Allocator.Error!u16 {
        var col: u16 = start_col;
        for (self.section.actions, 0..) |action, i| {
            if (i > 0) col +|= 1;
            if (col >= max_w) break;
            const remaining = max_w - col;
            const chip = try ctx.arena.create(ActionChip);
            chip.* = .{ .action = action, .theme = self.theme, .place = self.place };
            var chip_ctx = ctx;
            chip_ctx.min = .{ .width = 0, .height = 0 };
            chip_ctx.max = .{ .width = remaining, .height = 1 };
            const surf = try chip.widget().draw(chip_ctx);
            if (surf.size.width == 0) break;
            try children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(row), .col = @intCast(col) },
                .surface = surf,
            });
            col +|= surf.size.width;
        }
        return col;
    }

    fn drawTitleWithActions(
        self: *const Row,
        child_widget: vxfw.Widget,
        ctx: vxfw.DrawContext,
        max_w: u16,
    ) Allocator.Error!vxfw.Surface {
        const total_chips = chipsWidth(self.section.actions, ctx);
        const right_edge = max_w -| 1;
        const inline_chips = ctx.max.width != null and right_edge > total_chips +| 6;
        var title_ctx = ctx;
        if (inline_chips) {
            title_ctx.max.width = right_edge - total_chips - 1;
        }
        const child = try child_widget.draw(title_ctx);
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(
            ctx.arena,
            2 + self.section.actions.len,
        );
        if (self.section.fold != .none and self.place != null) children.appendAssumeCapacity(.{
            .origin = .{ .row = 0, .col = 0 },
            .surface = .{
                .size = child.size,
                .widget = mouse_view.clickable(Row, @constCast(self), .{ .click = click }),
                .buffer = &.{},
                .children = &.{},
            },
        });
        children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = child });
        if (inline_chips) {
            const start_col = right_edge - total_chips;
            const end_col = try self.appendChips(ctx, &children, start_col, 0, right_edge);
            return .{
                .size = .{ .width = @max(child.size.width, end_col), .height = @max(child.size.height, 1) },
                .widget = self.widget(),
                .buffer = &.{},
                .children = children.items,
            };
        }
        const pad: u16 = @intCast(@min(max_w, indent.len * self.section.depth));
        const before_chips = children.items.len;
        const end_col = try self.appendChips(ctx, &children, pad, child.size.height, max_w);
        const added_row: u16 = if (children.items.len > before_chips) 1 else 0;
        return .{
            .size = .{ .width = @max(child.size.width, end_col), .height = child.size.height + added_row },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    fn drawInput(
        self: *const Row,
        spec: content.PartInput,
        ctx: vxfw.DrawContext,
        max_w: u16,
    ) Allocator.Error!vxfw.Surface {
        const pad: u16 = @intCast(@min(max_w, indent.len * self.section.depth));
        const avail = max_w -| pad;
        if (avail < 6) return vxfw.Surface.empty(self.widget());
        const label = spec.label orelse "Submit";
        const box_w = avail;
        const inner_w = box_w -| 4;
        const max_btn_w = inner_w;
        const btn_w = sendButtonWidth(label, spec.icon, ctx, self.visuals, max_btn_w);
        const inline_btn = btn_w > 0 and inner_w >= btn_w + 10;
        const text_w: u16 = if (inline_btn) inner_w - btn_w - 1 else @max(inner_w, 1);

        var is_focused = false;
        var is_hovered = false;
        var feedback: CopyButton.Feedback = .{};
        var text: []const u8 = spec.value orelse "";
        var cursor: usize = 0;
        var scroll: usize = 0;
        var width_method: vaxis.gwidth.Method = .wcwidth;
        var draft_mut: ?*transcripts.Transcript.PartInput = null;
        if (self.place) |place| {
            is_hovered = place.transcript.isPartInputHovered(place.index, self.section.key);
            feedback = place.transcript.partInputFeedback(place.index, self.section.key);
            if (place.transcript.partInputDraftMut(place.index, self.section.key)) |draft| {
                draft_mut = draft;
                draft.wrap_width = text_w;
                text = draft.editor.text.items;
                cursor = draft.editor.cursor;
                scroll = draft.editor.scroll;
                width_method = draft.editor.width_method;
                is_focused = draft.focused;
            }
        }

        const showing_placeholder = text.len == 0;
        const shown_text = if (showing_placeholder) (spec.placeholder orelse "") else text;
        const text_style = if (showing_placeholder) self.theme.role(.muted) else self.theme.role(.normal);
        const owned_text = try ctx.arena.dupe(u8, shown_text);
        const wrapped = try editors.wrap(ctx.arena, owned_text, text_w, width_method);
        const total_rows = @max(wrapped.len, 1);
        const visible_rows: u16 = @intCast(@min(total_rows, max_input_rows));
        const clamped_cursor = @min(cursor, owned_text.len);
        const cursor_row = if (showing_placeholder) 0 else editors.rowOf(wrapped, clamped_cursor);
        if (is_focused and !showing_placeholder) {
            if (cursor_row < scroll) scroll = cursor_row;
            if (cursor_row >= scroll + visible_rows) scroll = cursor_row + 1 - visible_rows;
            if (scroll > total_rows -| visible_rows) scroll = total_rows -| visible_rows;
            if (draft_mut) |draft| draft.editor.scroll = scroll;
        } else {
            scroll = 0;
        }

        const content_rows: u16 = if (inline_btn) visible_rows else visible_rows + 1;
        const box_h: u16 = content_rows + 2;
        const owner = if (is_focused)
            if (self.place) |place| focusedInputWidget(place.transcript) else self.widget()
        else
            self.widget();
        var box_surf = try vxfw.Surface.init(ctx.arena, owner, .{ .width = box_w, .height = box_h });
        const border_style = if (is_focused) self.theme.editor_border else self.theme.editor_border_unfocused;
        try drawInputBorder(ctx, &box_surf, self.theme, self.visuals, border_style);

        for (0..visible_rows) |r| {
            const idx = scroll + r;
            if (idx >= wrapped.len) break;
            const slice = owned_text[wrapped[idx].start..wrapped[idx].end];
            view_text.writeClipped(&box_surf, ctx, 2, @intCast(1 + r), 2 + text_w, slice, text_style);
        }

        if (is_focused) {
            if (showing_placeholder) {
                box_surf.cursor = .{ .row = 1, .col = 2, .shape = .beam_blink };
            } else if (cursor_row >= scroll and cursor_row < scroll + visible_rows) {
                const line_row = wrapped[cursor_row];
                const col_w = ctx.stringWidth(owned_text[line_row.start..clamped_cursor]);
                const cursor_col: u16 = @intCast(@min(col_w, text_w -| 1));
                box_surf.cursor = .{
                    .row = @intCast(1 + (cursor_row - scroll)),
                    .col = 2 + cursor_col,
                    .shape = .beam_blink,
                };
            }
        }

        var box_children: std.ArrayList(vxfw.SubSurface) = .empty;
        if (self.place) |place| {
            const focus_target = try ctx.arena.create(InputClickTarget);
            focus_target.* = .{ .place = place, .key = self.section.key, .submit = false };
            var focus_widget = mouse_view.clickable(
                InputClickTarget,
                focus_target,
                .{ .click = InputClickTarget.click },
            );
            focus_widget.mouse_shape = .text;
            try box_children.append(ctx.arena, .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = .{
                    .size = box_surf.size,
                    .widget = focus_widget,
                    .buffer = &.{},
                    .children = &.{},
                },
            });
        }

        if (btn_w > 0) {
            const btn_surf = try drawSendButton(
                ctx,
                self.widget(),
                self.theme,
                self.visuals,
                label,
                spec.icon,
                is_hovered,
                feedback,
                max_btn_w,
            );
            const btn_row: u16 = if (inline_btn) visible_rows else visible_rows + 1;
            const btn_col: u16 = box_w -| 2 -| btn_surf.size.width;
            try box_children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(btn_row), .col = @intCast(btn_col) },
                .surface = btn_surf,
            });
            if (self.place) |place| {
                const submit_target = try ctx.arena.create(InputClickTarget);
                submit_target.* = .{ .place = place, .key = self.section.key, .submit = true };
                try box_children.append(ctx.arena, .{
                    .origin = .{ .row = @intCast(btn_row), .col = @intCast(btn_col) },
                    .surface = .{
                        .size = btn_surf.size,
                        .widget = mouse_view.clickable(
                            InputClickTarget,
                            submit_target,
                            .{ .click = InputClickTarget.click, .hover = InputClickTarget.hover },
                        ),
                        .buffer = &.{},
                        .children = &.{},
                    },
                });
            }
        }

        box_surf.children = box_children.items;
        if (pad == 0) return box_surf;
        const wrapped_children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = @intCast(pad) }, .surface = box_surf },
        });
        return .{
            .size = .{ .width = pad +| box_w, .height = box_h },
            .widget = self.widget(),
            .buffer = &.{},
            .children = wrapped_children,
        };
    }

    fn drawTabs(
        self: *const Row,
        ctx: vxfw.DrawContext,
    ) Allocator.Error!vxfw.Surface {
        const tabs = self.section.tabs;
        if (tabs.len == 0) return vxfw.Surface.empty(self.widget());
        const pad_usize = indent.len * @as(usize, self.section.depth);
        const limit: u16 = if (ctx.max.width) |w| w else blk: {
            var measured: usize = pad_usize;
            for (tabs, 0..) |tab, idx| {
                if (idx > 0) measured +|= 3;
                const label = if (tab.title.text.len > 0) tab.title.text else "Tab";
                measured +|= ctx.stringWidth(label);
            }
            break :blk @intCast(@min(measured, std.math.maxInt(u16)));
        };
        if (limit == 0 or pad_usize >= limit) return vxfw.Surface.empty(self.widget());
        const pad: u16 = @intCast(pad_usize);

        var surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = limit, .height = 2 });
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        var col: u16 = pad;

        for (pad..limit) |c| {
            surf.writeCell(@intCast(c), 1, .{
                .char = .{ .grapheme = "\u{2500}", .width = 1 },
                .style = self.theme.decoration,
            });
        }

        const active_style: vaxis.Style = blk: {
            var st = self.theme.role(.accent);
            st.bold = true;
            break :blk st;
        };
        const inactive_style = self.theme.role(.muted);

        for (tabs, 0..) |tab, idx| {
            if (idx > 0) {
                if (@as(usize, col) + 3 > limit) break;
                surf.writeCell(col, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = self.theme.decoration });
                surf.writeCell(col + 1, 0, .{
                    .char = .{ .grapheme = "\u{2502}", .width = 1 },
                    .style = self.theme.decoration,
                });
                surf.writeCell(col + 2, 0, .{
                    .char = .{ .grapheme = " ", .width = 1 },
                    .style = self.theme.decoration,
                });
                col += 3;
            }
            if (col >= limit) break;
            const start_col = col;
            const style = if (tab.active) active_style else inactive_style;
            const label = if (tab.title.text.len > 0) tab.title.text else "Tab";
            const owned_label = try ctx.arena.dupe(u8, label);
            var iter = ctx.graphemeIterator(owned_label);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(owned_label);
                const w = ctx.stringWidth(bytes);
                if (w == 0) continue;
                if (@as(usize, col) + w > limit) break;
                surf.writeCell(col, 0, .{
                    .char = .{ .grapheme = bytes, .width = @intCast(w) },
                    .style = style,
                });
                col += @intCast(w);
            }
            const tab_w = col - start_col;
            if (tab_w == 0) break;
            if (tab.active) {
                for (start_col..col) |c| {
                    surf.writeCell(@intCast(c), 1, .{
                        .char = .{ .grapheme = "\u{2501}", .width = 1 },
                        .style = active_style,
                    });
                }
            }
            if (self.place) |place| {
                const target = try ctx.arena.create(TabClickTarget);
                target.* = .{ .place = place, .container = self.section.key, .child = tab.key };
                try children.append(ctx.arena, .{
                    .origin = .{ .row = 0, .col = @intCast(start_col) },
                    .surface = .{
                        .size = .{ .width = tab_w, .height = 2 },
                        .widget = mouse_view.clickable(TabClickTarget, target, .{ .click = TabClickTarget.click }),
                        .buffer = &.{},
                        .children = &.{},
                    },
                });
            }
        }
        surf.children = children.items;
        return surf;
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *Row = @ptrCast(@alignCast(ptr));
        if (self.section.kind == .tabs) {
            return self.drawTabs(ctx);
        }
        const max_w: u16 = ctx.max.width orelse std.math.maxInt(u16);
        if (self.section.kind == .input) {
            if (self.section.input) |spec| return self.drawInput(spec, ctx, max_w);
            return vxfw.Surface.empty(self.widget());
        }
        if (self.section.kind == .actions) {
            var children: std.ArrayList(vxfw.SubSurface) = .empty;
            const pad: u16 = @intCast(@min(max_w, indent.len * self.section.depth));
            const end_col = try self.appendChips(ctx, &children, pad, 0, max_w);
            return .{
                .size = .{ .width = end_col, .height = if (children.items.len > 0) 1 else 0 },
                .widget = self.widget(),
                .buffer = &.{},
                .children = children.items,
            };
        }

        const child_widget = self.child orelse return vxfw.Surface.empty(self.widget());
        if (self.section.kind == .title and self.section.actions.len > 0) {
            return self.drawTitleWithActions(child_widget, ctx, max_w);
        }

        const child = try child_widget.draw(ctx);
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 2);
        if (self.section.fold != .none and self.place != null) children.appendAssumeCapacity(.{
            .origin = .{ .row = 0, .col = 0 },
            .surface = .{
                .size = child.size,
                .widget = mouse_view.clickable(Row, self, .{ .click = click }),
                .buffer = &.{},
                .children = &.{},
            },
        });
        children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = child });
        return .{
            .size = child.size,
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    fn click(self: *Row, _: *vxfw.EventContext) !void {
        const place = self.place orelse return;
        place.transcript.toggleFold(place.index, self.section.key);
    }
};

/// A section's first row in a drawn surface.
pub const Found = struct {
    key: folding.Key,
    kind: Section.Kind,
    row: i32,
    /// The rows of the scrolled box that holds the section, or null outside a
    /// scrolled box.
    clip: ?Clip = null,

    pub const Clip = struct { top: i32, bottom: i32 };

    /// Whether the row shows in the box that holds it.
    pub fn visible(self: Found) bool {
        const clip = self.clip orelse return true;
        return self.row >= clip.top and self.row < clip.bottom;
    }
};

/// Appends each section that `surface` drew, with rows counted from `row`.
pub fn collect(
    arena: Allocator,
    surface: vxfw.Surface,
    row: i32,
    clip: ?Found.Clip,
    out: *std.ArrayList(Found),
) Allocator.Error!void {
    if (surface.widget.drawFn == Row.draw) {
        const drawn: *const Row = @ptrCast(@alignCast(surface.widget.userdata));
        return out.append(arena, .{
            .key = drawn.section.key,
            .kind = drawn.section.kind,
            .row = row,
            .clip = clip,
        });
    }
    const inner = if (selections.isClip(surface))
        Found.Clip{ .top = row, .bottom = row + surface.size.height }
    else
        clip;
    for (surface.children) |child| try collect(arena, child.surface, row + child.origin.row, inner, out);
}

/// The title of the part with `key` in `surface`, or null when it is not there.
pub fn findTitle(arena: Allocator, surface: vxfw.Surface, key: folding.Key) Allocator.Error!?Found {
    var found: std.ArrayList(Found) = .empty;
    try collect(arena, surface, 0, null, &found);
    for (found.items) |section| if (section.key == key and section.kind == .title) return section;
    return null;
}

test "drawTabs sizes to measured width when unconstrained and clips safely at narrow widths" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const tabs = [_]Section.TabItem{
        .{ .key = 1, .title = .{ .text = "Alpha" }, .active = true },
        .{ .key = 2, .title = .{ .text = "Beta" }, .active = false },
    };
    const sec: Section = .{
        .kind = .tabs,
        .key = 10,
        .part = 0,
        .depth = 0,
        .fold = .none,
        .first_run = 0,
        .end_run = 0,
        .tabs = &tabs,
    };
    var row: Row = .{ .section = sec, .child = null, .theme = &themes.default, .place = null };

    const unconstrained_ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = null, .height = null },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const wide = try row.drawTabs(unconstrained_ctx);
    try testing.expectEqual(@as(u16, 12), wide.size.width);
    try testing.expectEqual(@as(u16, 2), wide.size.height);

    for ([_]u16{ 0, 1, 2, 3, 4, 6 }) |w| {
        const narrow_ctx: vxfw.DrawContext = .{
            .arena = arena,
            .min = .{},
            .max = .{ .width = w, .height = 4 },
            .now = .zero,
            .cell_size = .{ .width = 10, .height = 20 },
        };
        const surf = try row.drawTabs(narrow_ctx);
        try testing.expectEqual(w, surf.size.width);
    }
}

test "drawInput stretches to full available width and wraps multiline text" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const long_text =
        "alpha beta gamma delta epsilon zeta eta theta iota kappa " ++
        "lambda mu nu xi omicron pi rho sigma tau upsilon";
    const sec: Section = .{
        .kind = .input,
        .key = 20,
        .part = 0,
        .depth = 0,
        .fold = .none,
        .first_run = 0,
        .end_run = 0,
        .input = .{
            .action = "chat.send",
            .label = "Send",
            .value = long_text,
        },
    };
    var row: Row = .{ .section = sec, .child = null, .theme = &themes.default, .place = null };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 96, .height = 20 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surf = try row.drawInput(sec.input.?, ctx, 96);
    try testing.expectEqual(@as(u16, 96), surf.size.width);
    try testing.expect(surf.size.height >= 4);
}

test "drawInput renders graphical rounded pill send button when icons are enabled and falls back to [Send]" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    icons.enabled = true;
    icons.native_animation = true;

    const palette: vaxis.Palette = .{ .bg = .{ 20, 22, 28 }, .fg = .{ 230, 234, 240 } };
    const sec: Section = .{
        .kind = .input,
        .key = 21,
        .part = 0,
        .depth = 0,
        .fold = .none,
        .first_run = 0,
        .end_run = 0,
        .input = .{
            .action = "chat.send",
            .label = "Send",
            .placeholder = "Write a reply...",
        },
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 80, .height = 10 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    var row_gfx: Row = .{
        .section = sec,
        .child = null,
        .theme = &themes.default,
        .place = null,
        .visuals = .{ .icons = &icons, .palette = &palette },
    };
    const gfx = try row_gfx.drawInput(sec.input.?, ctx, 80);
    try testing.expectEqual(@as(u16, 80), gfx.size.width);
    try testing.expect(gfx.size.height >= 3);
    var total_images: usize = gfx.images.items.len;
    for (gfx.children) |child| total_images += child.surface.images.items.len;
    try testing.expect(total_images >= 2);

    const pill_idle = try drawSendButton(
        ctx,
        row_gfx.widget(),
        &themes.default,
        row_gfx.visuals,
        "Send",
        null,
        false,
        .{},
        40,
    );
    const pill_hover = try drawSendButton(
        ctx,
        row_gfx.widget(),
        &themes.default,
        row_gfx.visuals,
        "Send",
        null,
        true,
        .{},
        40,
    );
    try testing.expectEqual(@as(usize, 2), pill_idle.images.items.len);
    try testing.expectEqualStrings("S", pill_idle.buffer[2].char.grapheme);
    try testing.expectEqualStrings("d", pill_idle.buffer[5].char.grapheme);
    try testing.expect(!pill_idle.buffer[2].style.eql(pill_hover.buffer[2].style));

    _ = try icons.configure(true, &.{.{
        .name = "send",
        .source = "M22 2L11 13M22 2L15 22L11 13L2 9L22 2Z",
    }});
    const idle_btn = try drawSendButton(
        ctx,
        row_gfx.widget(),
        &themes.default,
        row_gfx.visuals,
        "Send",
        "send",
        false,
        .{},
        40,
    );
    const hover_btn = try drawSendButton(
        ctx,
        row_gfx.widget(),
        &themes.default,
        row_gfx.visuals,
        "Send",
        "send",
        true,
        .{},
        40,
    );
    try testing.expectEqual(@as(usize, 3), idle_btn.images.items.len);
    try testing.expectEqualStrings("S", idle_btn.buffer[4].char.grapheme);
    try testing.expectEqualStrings("d", idle_btn.buffer[7].char.grapheme);
    try testing.expect(!idle_btn.buffer[4].style.eql(hover_btn.buffer[4].style));

    var fb: CopyButton.Feedback = .{};
    fb.trigger();
    const anim_btn = try drawSendButton(
        ctx,
        row_gfx.widget(),
        &themes.default,
        row_gfx.visuals,
        "Send",
        "send",
        false,
        fb,
        40,
    );
    var saw_animated = false;
    for (anim_btn.images.items) |entry| {
        if (icons.isAnimatedImage(entry.img_id)) saw_animated = true;
    }
    try testing.expect(saw_animated);

    var row_plain: Row = .{
        .section = sec,
        .child = null,
        .theme = &themes.default,
        .place = null,
    };
    const plain = try row_plain.drawInput(sec.input.?, ctx, 80);
    try testing.expectEqual(@as(u16, 80), plain.size.width);
    try testing.expect(plain.size.height >= 3);
    const plain_btn = try drawSendButton(
        ctx,
        row_plain.widget(),
        &themes.default,
        row_plain.visuals,
        "Send",
        "send",
        false,
        .{},
        40,
    );
    const plain_hover = try drawSendButton(
        ctx,
        row_plain.widget(),
        &themes.default,
        row_plain.visuals,
        "Send",
        "send",
        true,
        .{},
        40,
    );
    try testing.expectEqual(@as(usize, 0), plain_btn.images.items.len);
    try testing.expect(!plain_btn.buffer[1].style.eql(plain_hover.buffer[1].style));
}

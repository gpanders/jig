//! Lays out a rendered body's part titles and contents, with an arrow before
//! each title that folds.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const content = @import("../../protocol/content.zig");
const folding = @import("../folds.zig");
const images = @import("../images.zig");
const syntax = @import("../text/syntax.zig");
const transcripts = @import("../transcript.zig");
const body_view = @import("body.zig");
const Section = body_view.Section;
const view_diagram = @import("diagram.zig");
const view_markdown = @import("markdown.zig");
const mouse_view = @import("mouse.zig");
const selections = @import("selection.zig");
const view_text = @import("text.zig");
const Theme = @import("theme.zig").Theme;

const indent = "  ";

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
        row.* = .{ .section = section, .child = child, .theme = options.theme, .place = options.place };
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
        (try view_diagram.parseWidget(arena, part.slice(part.runs[0]), theme, .{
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

    var child = try attachSectionPictures(arena, section, text_widget, options.pictures) orelse return null;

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

const InputFieldLayout = struct {
    start_byte: usize,
    cursor_col: u16,
};

fn computeInputWindow(ctx: vxfw.DrawContext, text: []const u8, cursor: usize, inner_w: u16) InputFieldLayout {
    if (inner_w == 0 or text.len == 0) return .{ .start_byte = 0, .cursor_col = 0 };
    const clamped_cursor = @min(cursor, text.len);
    const prefix_w = ctx.stringWidth(text[0..clamped_cursor]);
    const limit: usize = if (inner_w > 1) inner_w - 1 else 0;
    if (prefix_w <= limit) {
        return .{ .start_byte = 0, .cursor_col = @intCast(@min(prefix_w, inner_w - 1)) };
    }
    const target_skip = prefix_w - limit;
    var skipped: usize = 0;
    var start_byte: usize = 0;
    var iter = ctx.graphemeIterator(text[0..clamped_cursor]);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text[0..clamped_cursor]);
        skipped += ctx.stringWidth(bytes);
        start_byte = grapheme.start + grapheme.len;
        if (skipped >= target_skip) break;
    }
    const cursor_col = ctx.stringWidth(text[start_byte..clamped_cursor]);
    return .{ .start_byte = start_byte, .cursor_col = @intCast(@min(cursor_col, inner_w - 1)) };
}

fn drawInputField(
    ctx: vxfw.DrawContext,
    widget_owner: vxfw.Widget,
    theme: *const Theme,
    text: []const u8,
    placeholder: []const u8,
    cursor: usize,
    is_focused: bool,
    width: u16,
) Allocator.Error!vxfw.Surface {
    var surf = try vxfw.Surface.init(ctx.arena, widget_owner, .{ .width = width, .height = 1 });
    if (width < 2) return surf;
    const border_style = if (is_focused) theme.role(.accent) else theme.decoration;
    surf.writeCell(0, 0, .{ .char = .{ .grapheme = "[", .width = 1 }, .style = border_style });
    surf.writeCell(width - 1, 0, .{ .char = .{ .grapheme = "]", .width = 1 }, .style = border_style });
    const inner_w = width -| 4;
    if (inner_w == 0) {
        if (is_focused) surf.cursor = .{ .row = 0, .col = 1, .shape = .default };
        return surf;
    }
    const showing_placeholder = text.len == 0;
    const shown_text = if (showing_placeholder) placeholder else text;
    const text_style = if (showing_placeholder) theme.role(.muted) else theme.role(.normal);
    const window: InputFieldLayout = if (showing_placeholder or !is_focused)
        .{ .start_byte = 0, .cursor_col = 0 }
    else
        computeInputWindow(ctx, shown_text, cursor, inner_w);
    const slice = try ctx.arena.dupe(u8, shown_text[window.start_byte..]);
    var col: u16 = 0;
    var iter = ctx.graphemeIterator(slice);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(slice);
        const w = ctx.stringWidth(bytes);
        if (w == 0) continue;
        if (@as(usize, col) + w > inner_w) break;
        surf.writeCell(2 + col, 0, .{
            .char = .{ .grapheme = bytes, .width = @intCast(w) },
            .style = text_style,
        });
        col += @intCast(w);
    }
    if (is_focused) {
        surf.cursor = .{ .row = 0, .col = 2 + window.cursor_col, .shape = .default };
    }
    return surf;
}

/// One section's rows. A click on a title that folds opens or closes the part;
/// clicks on action chips dispatch `part_action_click` without toggling folds.
const Row = struct {
    section: Section,
    child: ?vxfw.Widget,
    theme: *const Theme,
    place: ?Place,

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

    fn appendInputChip(
        self: *const Row,
        label: []const u8,
        ctx: vxfw.DrawContext,
        children: *std.ArrayList(vxfw.SubSurface),
        col: u16,
        max_w: u16,
    ) Allocator.Error!u16 {
        const segs = try ctx.arena.dupe(vaxis.Segment, &.{
            .{ .text = "[", .style = self.theme.decoration },
            .{ .text = label, .style = self.theme.role(.accent) },
            .{ .text = "]", .style = self.theme.decoration },
        });
        const rich = try ctx.arena.create(vxfw.RichText);
        rich.* = .{ .text = segs, .softwrap = false, .overflow = .clip, .width_basis = .longest_line };
        var chip_ctx = ctx;
        chip_ctx.min = .{ .width = 0, .height = 0 };
        chip_ctx.max = .{ .width = max_w -| col, .height = 1 };
        const chip_surf = try rich.widget().draw(chip_ctx);
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = @intCast(col) }, .surface = chip_surf });
        if (self.place) |place| {
            const target = try ctx.arena.create(InputClickTarget);
            target.* = .{ .place = place, .key = self.section.key, .submit = true };
            try children.append(ctx.arena, .{
                .origin = .{ .row = 0, .col = @intCast(col) },
                .surface = .{
                    .size = chip_surf.size,
                    .widget = mouse_view.clickable(InputClickTarget, target, .{ .click = InputClickTarget.click }),
                    .buffer = &.{},
                    .children = &.{},
                },
            });
        }
        return col +| chip_surf.size.width;
    }

    fn drawInput(
        self: *const Row,
        spec: content.PartInput,
        ctx: vxfw.DrawContext,
        max_w: u16,
    ) Allocator.Error!vxfw.Surface {
        const pad: u16 = @intCast(@min(max_w, indent.len * self.section.depth));
        const avail = max_w -| pad;
        if (avail < 4) return vxfw.Surface.empty(self.widget());
        const label = spec.label orelse "Submit";
        const chip_w: u16 = @intCast(@min(avail, ctx.stringWidth(label) + 2));
        const gap: u16 = if (avail > chip_w + 5) 1 else 0;
        const field_w: u16 = if (gap > 0) @min(avail - chip_w - gap, 60) else 0;
        var is_focused = false;
        var text: []const u8 = spec.value orelse "";
        var cursor: usize = 0;
        if (self.place) |place| {
            if (place.transcript.partInputDraft(place.index, self.section.key)) |draft| {
                text = draft.editor.text.items;
                cursor = draft.editor.cursor;
                is_focused = draft.focused;
            }
        }
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        var col = pad;
        if (field_w >= 4) {
            const owner = if (is_focused)
                if (self.place) |place| focusedInputWidget(place.transcript) else self.widget()
            else
                self.widget();
            const field_surf = try drawInputField(
                ctx,
                owner,
                self.theme,
                text,
                spec.placeholder orelse "",
                cursor,
                is_focused,
                field_w,
            );
            try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = @intCast(col) }, .surface = field_surf });
            if (self.place) |place| {
                const target = try ctx.arena.create(InputClickTarget);
                target.* = .{ .place = place, .key = self.section.key, .submit = false };
                try children.append(ctx.arena, .{
                    .origin = .{ .row = 0, .col = @intCast(col) },
                    .surface = .{
                        .size = field_surf.size,
                        .widget = mouse_view.clickable(InputClickTarget, target, .{ .click = InputClickTarget.click }),
                        .buffer = &.{},
                        .children = &.{},
                    },
                });
            }
            col +|= field_w + gap;
        }
        const end_col = try self.appendInputChip(label, ctx, &children, col, max_w);
        return .{
            .size = .{ .width = end_col, .height = 1 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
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
    const themes = @import("theme.zig");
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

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
};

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
        const child: ?vxfw.Widget = if (section.kind == .actions)
            null
        else
            try sectionWidget(arena, block, tokens, section, options) orelse continue;
        if (child == null and section.actions.len == 0) continue;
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
        try view_markdown.widget(
            arena,
            part.slice(part.runs[0]),
            theme,
            options.languages,
            .{},
            .join,
            options.sources,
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

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *Row = @ptrCast(@alignCast(ptr));
        const max_w: u16 = ctx.max.width orelse std.math.maxInt(u16);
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

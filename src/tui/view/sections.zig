//! Lays out a rendered body's part titles and contents, with an arrow before
//! each title that folds.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const content = @import("../../protocol/content.zig");
const folding = @import("../folds.zig");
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
        const child = try sectionWidget(arena, block, tokens, section, options) orelse continue;
        const row = try arena.create(Row);
        row.* = .{ .section = section, .child = child, .place = options.place };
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
    var child = if (section.kind == .markdown and part.runs.len == 1)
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
        ) orelse return null;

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

/// One section's rows. A click on a title that folds opens or closes the part.
const Row = struct {
    section: Section,
    child: vxfw.Widget,
    place: ?Place,

    fn widget(self: *const Row) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *Row = @ptrCast(@alignCast(ptr));
        const child = try self.child.draw(ctx);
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

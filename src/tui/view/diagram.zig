//! TUI-native Mermaid diagram widget combining a Kitty `z_index = -1` z2d
//! vector underlay with selectable per-node terminal text regions, falling back
//! cleanly to Unicode box-drawing when Kitty graphics are unavailable.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const Role = @import("../../protocol/content.zig").Role;
const canvas = @import("../mermaid/canvas.zig");
const layout_mod = @import("../mermaid/layout.zig");
const parser = @import("../mermaid/parser.zig");
const selections = @import("selection.zig");
const themes = @import("theme.zig");
const Theme = themes.Theme;

/// Optional Glass Layer rendering resources threaded from the TUI.
pub const Resources = struct {
    cache: ?*canvas.Cache = null,
    palette: *const vaxis.Palette = &.{},
};

/// Widget rendering a parsed Mermaid flowchart with isolated selection regions.
pub const Diagram = struct {
    source: []const u8,
    graph: parser.Graph,
    theme: *const Theme,
    resources: Resources = .{},

    pub fn widget(self: *const Diagram) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
            .measureFn = typeErasedMeasureFn,
        };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const Diagram = @ptrCast(@alignCast(ptr));
        const max_cols = ctx.max.width orelse 100;
        const laid = try layout_mod.compute(ctx.arena, &self.graph, max_cols, ctx.widthMethod());
        return .{
            .width = @min(max_cols, laid.cols),
            .height = @min(ctx.max.height orelse laid.rows, laid.rows),
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Diagram = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Diagram, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const max_cols = ctx.max.width orelse 100;
        const laid = try layout_mod.compute(ctx.arena, &self.graph, max_cols, ctx.widthMethod());
        const surf_w: u16 = @min(max_cols, laid.cols);
        const surf_h: u16 = @min(ctx.max.height orelse laid.rows, laid.rows);
        var surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = surf_w, .height = surf_h });
        if (surf_w == 0 or surf_h == 0) return surface;

        const use_glass = !ctx.image_placeholders and
            ctx.cell_size.width > 0 and
            ctx.cell_size.height > 0 and
            self.resources.cache != null;

        var placed_glass = false;
        if (use_glass) {
            if (self.resources.cache) |cache| {
                const colors: canvas.Colors = .fromTheme(self.theme, self.resources.palette);
                if (try cache.resolve(self.source, &laid, colors, ctx.cell_size)) |placed| {
                    try surface.addImage(ctx.arena, .{
                        .img_id = placed.id,
                        .row = 0,
                        .col = 0,
                        .rows = placed.rows,
                        .cols = placed.cols,
                        .source = .{ .width = placed.px_w, .height = placed.px_h },
                        .whole = true,
                        .sizing = .cells,
                        .z_index = -1,
                    });
                    placed_glass = true;
                }
            }
        }

        if (!placed_glass) {
            drawUnicodeUnderlay(&surface, &laid, self.theme);
        }

        surface.children = try buildTextChildren(ctx, &laid, self.theme, surf_w, surf_h, placed_glass);
        return surface;
    }
};

/// Parses `source` as a Mermaid flowchart and returns a `Diagram` widget, or
/// null when `source` is not a supported diagram.
pub fn parseWidget(
    arena: Allocator,
    source: []const u8,
    theme: *const Theme,
    resources: Resources,
) Allocator.Error!?vxfw.Widget {
    const graph = (try parser.parse(arena, source)) orelse return null;
    const diag = try arena.create(Diagram);
    diag.* = .{
        .source = source,
        .graph = graph,
        .theme = theme,
        .resources = resources,
    };
    return diag.widget();
}

const PlacedText = struct {
    row: u16,
    col: u16,
    width: u16,
    height: u16,
    source: []const u8,
    lines: []const []const u8,
    first_style: vaxis.Style,
    rest_style: vaxis.Style,

    fn lessThan(_: void, a: PlacedText, b: PlacedText) bool {
        return a.row < b.row or (a.row == b.row and a.col < b.col);
    }
};

fn buildTextChildren(
    ctx: vxfw.DrawContext,
    laid: *const layout_mod.Layout,
    theme: *const Theme,
    surf_w: u16,
    surf_h: u16,
    has_glass: bool,
) Allocator.Error![]vxfw.SubSurface {
    var specs: std.ArrayList(PlacedText) = .empty;

    for (laid.groups) |grp| {
        const col = grp.col +| 2;
        const row = if (has_glass) grp.row +| 1 else grp.row;
        if (row >= surf_h or col >= surf_w) continue;
        const avail_w = @min(grp.width -| 4, surf_w -| col);
        if (avail_w == 0) continue;
        const role_style = transparentBg(if (grp.role == .muted)
            theme.heading
        else
            boldStyle(theme.roles.get(grp.role)));
        const lines = try ctx.arena.dupe([]const u8, &.{grp.title});
        try specs.append(ctx.arena, .{
            .row = row,
            .col = col,
            .width = avail_w,
            .height = 1,
            .source = grp.title,
            .lines = lines,
            .first_style = role_style,
            .rest_style = role_style,
        });
    }

    for (laid.nodes) |node| {
        const col = node.col +| 2;
        const row = node.row +| 1;
        if (row >= surf_h or col >= surf_w or node.lines.len == 0) continue;
        const avail_w = @min(node.width -| 4, surf_w -| col);
        const avail_h: u16 = @min(@as(u16, @intCast(node.lines.len)), surf_h -| row);
        if (avail_w == 0 or avail_h == 0) continue;
        const head_style = transparentBg(boldStyle(theme.roles.get(node.role)));
        const body_style = transparentBg(theme.roles.get(.muted));
        try specs.append(ctx.arena, .{
            .row = row,
            .col = col,
            .width = avail_w,
            .height = avail_h,
            .source = node.plain_text,
            .lines = node.lines[0..avail_h],
            .first_style = head_style,
            .rest_style = body_style,
        });
    }

    for (laid.edges) |edge| {
        if (!edge.has_label or edge.label.len == 0) continue;
        if (edge.label_row >= surf_h or edge.label_col >= surf_w) continue;
        const raw_w = vaxis.gwidth.gwidth(edge.label, ctx.widthMethod());
        const label_w: u16 = @intCast(@min(surf_w -| edge.label_col, raw_w));
        if (label_w == 0) continue;
        const style = transparentBg(theme.roles.get(.muted));
        const lines = try ctx.arena.dupe([]const u8, &.{edge.label});
        try specs.append(ctx.arena, .{
            .row = edge.label_row,
            .col = edge.label_col,
            .width = label_w,
            .height = 1,
            .source = edge.label,
            .lines = lines,
            .first_style = style,
            .rest_style = style,
        });
    }

    std.sort.insertion(PlacedText, specs.items, {}, PlacedText.lessThan);

    var children = try ctx.arena.alloc(vxfw.SubSurface, specs.items.len);
    for (specs.items, 0..) |spec, i| {
        const text_box = try ctx.arena.create(LinesBox);
        text_box.* = .{
            .width = spec.width,
            .height = spec.height,
            .lines = spec.lines,
            .first_style = spec.first_style,
            .rest_style = spec.rest_style,
        };
        const region_widget = try selections.region(ctx.arena, spec.source, text_box.widget(), null);
        const child_ctx = ctx.withConstraints(
            .{ .width = spec.width, .height = spec.height },
            .{ .width = spec.width, .height = spec.height },
        );
        const child_surf = try region_widget.draw(child_ctx);
        children[i] = .{
            .origin = .{ .row = spec.row, .col = spec.col },
            .surface = child_surf,
        };
    }
    return children;
}

const LinesBox = struct {
    width: u16,
    height: u16,
    lines: []const []const u8,
    first_style: vaxis.Style,
    rest_style: vaxis.Style,

    fn widget(self: *const LinesBox) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = drawFn,
            .measureFn = measureFn,
        };
    }

    fn measureFn(ptr: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const LinesBox = @ptrCast(@alignCast(ptr));
        return .{ .width = self.width, .height = self.height };
    }

    fn drawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const LinesBox = @ptrCast(@alignCast(ptr));
        var surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = self.width, .height = self.height });
        for (self.lines, 0..) |line, row_idx| {
            if (row_idx >= self.height) break;
            const style = if (row_idx == 0) self.first_style else self.rest_style;
            var col: u16 = 0;
            var iter = vaxis.unicode.graphemeIterator(line);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(line);
                const w: u16 = @intCast(@max(1, vaxis.gwidth.gwidth(bytes, ctx.widthMethod())));
                if (col + w > self.width) break;
                surf.writeCell(col, @intCast(row_idx), .{
                    .char = .{ .grapheme = bytes, .width = @intCast(w) },
                    .style = style,
                });
                col += w;
            }
        }
        return surf;
    }
};

fn drawUnicodeUnderlay(surface: *vxfw.Surface, laid: *const layout_mod.Layout, theme: *const Theme) void {
    for (laid.groups) |grp| {
        const style = transparentBg(theme.roles.get(grp.role));
        drawBox(surface, grp.col, grp.row, grp.width, grp.height, style);
    }
    for (laid.edges) |edge| {
        drawUnicodeEdge(surface, laid.nodes, edge, transparentBg(theme.decoration));
    }
    for (laid.nodes) |node| {
        const style = transparentBg(if (node.role == .normal) theme.border else theme.roles.get(node.role));
        drawBox(surface, node.col, node.row, node.width, node.height, style);
    }
}

fn drawBox(surface: *vxfw.Surface, col: u16, row: u16, width: u16, height: u16, style: vaxis.Style) void {
    if (width < 2 or height < 2) return;
    const right = col + width - 1;
    const bottom = row + height - 1;
    putGlyph(surface, col, row, "╭", style);
    putGlyph(surface, right, row, "╮", style);
    putGlyph(surface, col, bottom, "╰", style);
    putGlyph(surface, right, bottom, "╯", style);
    var x: u16 = col + 1;
    while (x < right) : (x += 1) {
        putGlyph(surface, x, row, "─", style);
        putGlyph(surface, x, bottom, "─", style);
    }
    var y: u16 = row + 1;
    while (y < bottom) : (y += 1) {
        putGlyph(surface, col, y, "│", style);
        putGlyph(surface, right, y, "│", style);
    }
}

fn drawUnicodeEdge(
    surface: *vxfw.Surface,
    nodes: []const layout_mod.NodeBox,
    edge: layout_mod.EdgeRoute,
    style: vaxis.Style,
) void {
    const src = nodes[edge.source];
    const dst = nodes[edge.target];
    const h_glyph: []const u8 = if (edge.style == .dashed) "┄" else if (edge.style == .thick) "━" else "─";
    const v_glyph: []const u8 = if (edge.style == .dashed) "┆" else if (edge.style == .thick) "┃" else "│";

    if (edge.orientation == .horizontal) {
        const y = src.row + src.height / 2;
        if (dst.col >= src.col + src.width) {
            const x1 = src.col + src.width;
            const x2 = dst.col;
            var x = x1;
            while (x + 1 < x2) : (x += 1) putGlyph(surface, x, y, h_glyph, style);
            if (x2 > x1) putGlyph(surface, x2 - 1, y, "▶", style);
        } else if (src.col >= dst.col + dst.width) {
            const x1 = dst.col + dst.width;
            const x2 = src.col;
            if (x2 > x1) putGlyph(surface, x1, y, "◀", style);
            var x = x1 + 1;
            while (x < x2) : (x += 1) putGlyph(surface, x, y, h_glyph, style);
        }
        return;
    }

    const x = src.col + src.width / 2;
    if (dst.row >= src.row + src.height) {
        const y1 = src.row + src.height;
        const y2 = dst.row;
        var y = y1;
        while (y + 1 < y2) : (y += 1) putGlyph(surface, x, y, v_glyph, style);
        if (y2 > y1) putGlyph(surface, x, y2 - 1, "▼", style);
    } else if (src.row >= dst.row + dst.height) {
        const y1 = dst.row + dst.height;
        const y2 = src.row;
        if (y2 > y1) putGlyph(surface, x, y1, "▲", style);
        var y = y1 + 1;
        while (y < y2) : (y += 1) putGlyph(surface, x, y, v_glyph, style);
    }
}

fn putGlyph(surface: *vxfw.Surface, col: u16, row: u16, glyph: []const u8, style: vaxis.Style) void {
    if (col >= surface.size.width or row >= surface.size.height) return;
    surface.writeCell(col, row, .{
        .char = .{ .grapheme = glyph, .width = 1 },
        .style = style,
    });
}

fn transparentBg(style: vaxis.Style) vaxis.Style {
    var out = style;
    out.bg = .default;
    return out;
}

fn boldStyle(style: vaxis.Style) vaxis.Style {
    var out = style;
    out.bold = true;
    return out;
}

const testing = std.testing;

test "Diagram renders Kitty z_index=-1 Glass Layer and isolates per-node selections" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var cache: canvas.Cache = .init(testing.allocator);
    defer cache.deinit();

    const src =
        \\flowchart LR
        \\  A["Alpha Box<br/>line two"]:::accent --> B["Beta Box<br/>other side"]:::added
    ;
    const widget = (try parseWidget(arena.allocator(), src, &themes.default, .{ .cache = &cache })).?;
    const surf = try widget.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 20 },
        .cell_size = .{ .width = 10, .height = 20 },
        .now = .{ .nanoseconds = 0 },
    });

    try testing.expectEqual(@as(usize, 1), surf.images.items.len);
    try testing.expectEqual(@as(i32, -1), surf.images.items[0].z_index);

    const frame: selections.Frame = try .init(arena.allocator(), &.{.{ .surface = surf }});
    try testing.expectEqual(@as(usize, 2), frame.regions.len);

    const left_region = frame.regions[0];
    const sel: selections.Selection = .{
        .anchor = .{ .row = left_region.row, .col = @intCast(left_region.col) },
        .head = .{
            .row = left_region.row + @as(i32, left_region.surface.size.height) - 1,
            .col = @intCast(left_region.col + left_region.surface.size.width - 1),
        },
    };
    const copied = try frame.text(arena.allocator(), sel, .rendered);
    try testing.expectEqualStrings("Alpha Box\nline two", copied);
}

test "Diagram falls back to Unicode box drawing when image_placeholders is active" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var cache: canvas.Cache = .init(testing.allocator);
    defer cache.deinit();

    const src =
        \\flowchart LR
        \\  A[One] --> B[Two]
    ;
    const widget = (try parseWidget(arena.allocator(), src, &themes.default, .{ .cache = &cache })).?;
    const surf = try widget.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 60, .height = 12 },
        .cell_size = .{ .width = 10, .height = 20 },
        .image_placeholders = true,
        .now = .{ .nanoseconds = 0 },
    });

    try testing.expectEqual(@as(usize, 0), surf.images.items.len);
    var saw_corner = false;
    for (surf.buffer) |cell| {
        if (std.mem.eql(u8, cell.char.grapheme, "╭")) {
            saw_corner = true;
            break;
        }
    }
    try testing.expect(saw_corner);
}

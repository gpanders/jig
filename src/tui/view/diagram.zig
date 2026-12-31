//! Mermaid diagram widget. Draws the shapes as a Kitty image behind the text,
//! or with box-drawing characters when Kitty graphics are unavailable. Each
//! text of the diagram is a separate selection region.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const mermaid = @import("../../mermaid/mermaid.zig");
const Drawing = mermaid.Drawing;
const Text = mermaid.drawing.Text;
const canvas = @import("../mermaid/canvas.zig");
const line_art = @import("../mermaid/line_art.zig");
const selections = @import("selection.zig");
const themes = @import("theme.zig");
const Theme = themes.Theme;

/// Optional Glass Layer rendering resources threaded from the TUI.
pub const Resources = struct {
    cache: ?*canvas.Cache = null,
    palette: *const vaxis.Palette = &.{},
};

/// Widget rendering a parsed Mermaid diagram with isolated selection regions.
pub const Diagram = struct {
    source: []const u8,
    parsed: mermaid.Diagram,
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
        const drawn = try self.parsed.layout(ctx.arena, max_cols, measureOf(ctx.widthMethod()));
        return .{
            .width = @min(max_cols, drawn.cols),
            .height = @min(ctx.max.height orelse drawn.rows, drawn.rows),
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Diagram = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Diagram, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const max_cols = ctx.max.width orelse 100;
        const drawn = try self.parsed.layout(ctx.arena, max_cols, measureOf(ctx.widthMethod()));
        const surf_w: u16 = @min(max_cols, drawn.cols);
        const surf_h: u16 = @min(ctx.max.height orelse drawn.rows, drawn.rows);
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
                if (try cache.resolve(self.source, &drawn, colors, ctx.cell_size)) |placed| {
                    var entry = vaxis.Image.init(placed.id, placed.px_w, placed.px_h)
                        .entry(0, 0, placed.cols, placed.rows);
                    entry.z_index = -1;
                    try surface.addImage(ctx.arena, entry);
                    placed_glass = true;
                }
            }
        }

        if (!placed_glass) {
            try line_art.draw(ctx.arena, &surface, &drawn, self.theme);
        }

        for (drawn.texts) |text| {
            const link = text.link orelse continue;
            const target = try hyperlink(ctx.arena, link);
            for (link.rect.row..@min(link.rect.bottom(), surf_h)) |row| {
                for (link.rect.col..@min(link.rect.right(), surf_w)) |col| {
                    var cell = surface.readCell(col, row);
                    cell.link = target;
                    surface.writeCell(@intCast(col), @intCast(row), cell);
                }
            }
        }

        surface.children = try buildTextChildren(ctx, &drawn, self.theme, surf_w, surf_h);
        return surface;
    }
};

/// Parses `source` as a Mermaid diagram and returns a `Diagram` widget, or null
/// when `source` is not a supported diagram.
pub fn parseWidget(
    arena: Allocator,
    source: []const u8,
    options: mermaid.Options,
    theme: *const Theme,
    resources: Resources,
) Allocator.Error!?vxfw.Widget {
    const parsed = (try mermaid.parse(arena, source, options)) orelse return null;
    const diag = try arena.create(Diagram);
    diag.* = .{
        .source = source,
        .parsed = parsed,
        .theme = theme,
        .resources = resources,
    };
    return diag.widget();
}

fn measureOf(method: vaxis.gwidth.Method) mermaid.Measure {
    return switch (method) {
        inline else => |known| &struct {
            fn measure(text: []const u8) u16 {
                return vaxis.gwidth.gwidth(text, known);
            }
        }.measure,
    };
}

fn textBefore(_: void, a: Text, b: Text) bool {
    return a.rect.row < b.rect.row or (a.rect.row == b.rect.row and a.rect.col < b.rect.col);
}

fn toneStyle(theme: *const Theme, tone: mermaid.drawing.Tone) vaxis.Style {
    return switch (tone) {
        .heading => transparentBg(theme.heading),
        .strong => |role| boldStyle(transparentBg(theme.roles.get(role))),
        .plain => |role| transparentBg(theme.roles.get(role)),
    };
}

/// The ID makes a terminal treat all cells of the box as one link.
fn hyperlink(arena: Allocator, link: Text.Link) Allocator.Error!vaxis.Cell.Hyperlink {
    const seed = @as(u64, link.rect.row) << 16 | link.rect.col;
    return .{
        .uri = link.url,
        .params = try arena.print("id={x}", .{std.hash.Wyhash.hash(seed, link.url)}),
    };
}

fn buildTextChildren(
    ctx: vxfw.DrawContext,
    drawn: *const Drawing,
    theme: *const Theme,
    surf_w: u16,
    surf_h: u16,
) Allocator.Error![]vxfw.SubSurface {
    var specs: std.ArrayList(Text) = try .initCapacity(ctx.arena, drawn.texts.len);
    for (drawn.texts) |text| {
        if (text.rect.row >= surf_h or text.rect.col >= surf_w) continue;
        var shown = text;
        shown.rect.width = @min(text.rect.width, surf_w - text.rect.col);
        shown.rect.height = @min(text.rect.height, surf_h - text.rect.row);
        if (shown.rect.width == 0 or shown.rect.height == 0) continue;
        specs.appendAssumeCapacity(shown);
    }
    std.mem.sort(Text, specs.items, {}, textBefore);

    var children = try ctx.arena.alloc(vxfw.SubSurface, specs.items.len);
    for (specs.items, 0..) |spec, i| {
        const text_box = try ctx.arena.create(LinesBox);
        const linked: vaxis.Style = if (spec.link != null) theme.link else .{};
        text_box.* = .{
            .width = spec.rect.width,
            .height = spec.rect.height,
            .lines = spec.lines,
            .first_style = themes.merge(toneStyle(theme, spec.first), linked),
            .rest_style = themes.merge(toneStyle(theme, spec.rest), linked),
            .link = if (spec.link) |link| try hyperlink(ctx.arena, link) else .{},
        };
        const region_widget = try selections.region(ctx.arena, spec.source, text_box.widget(), null);
        const child_ctx = ctx.withConstraints(
            .{ .width = spec.rect.width, .height = spec.rect.height },
            .{ .width = spec.rect.width, .height = spec.rect.height },
        );
        const child_surf = try region_widget.draw(child_ctx);
        children[i] = .{
            .origin = .{ .row = spec.rect.row, .col = spec.rect.col },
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
    link: vaxis.Cell.Hyperlink,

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
                    .link = self.link,
                });
                col += w;
            }
        }
        return surf;
    }
};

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
    const widget = (try parseWidget(arena.allocator(), src, .{}, &themes.default, .{ .cache = &cache })).?;
    const surf = try widget.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 20 },
        .cell_size = .{ .width = 10, .height = 20 },
        .now = .{ .nanoseconds = 0 },
    });

    try testing.expectEqual(@as(usize, 1), surf.images.items.len);
    try testing.expectEqual(@as(i32, -1), surf.images.items[0].z_index);
    try testing.expectEqual(surf.size.width, surf.images.items[0].cols);
    try testing.expectEqual(surf.size.height, surf.images.items[0].rows);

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
    const widget = (try parseWidget(arena.allocator(), src, .{}, &themes.default, .{ .cache = &cache })).?;
    const surf = try widget.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 60, .height = 12 },
        .cell_size = .{ .width = 10, .height = 20 },
        .image_placeholders = true,
        .now = .{ .nanoseconds = 0 },
    });

    try testing.expectEqual(@as(usize, 0), surf.images.items.len);
    for (surf.children) |child| {
        try testing.expectEqual(@as(usize, 0), child.surface.images.items.len);
    }
    try testing.expectEqualStrings("╭", surf.readCell(1, 0).char.grapheme);
}

test "Diagram underlay spans full diagram cells when canvas downscales pixels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var cache: canvas.Cache = .init(testing.allocator);
    defer cache.deinit();

    const src =
        \\flowchart LR
        \\  A[Alpha] --> B[Beta]
    ;
    const cell_size: vxfw.Size = .{ .width = 200, .height = 400 };
    const widget = (try parseWidget(arena.allocator(), src, .{}, &themes.default, .{ .cache = &cache })).?;
    const surf = try widget.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 20 },
        .cell_size = cell_size,
        .now = .{ .nanoseconds = 0 },
    });

    try testing.expectEqual(@as(usize, 1), surf.images.items.len);
    const entry = surf.images.items[0];
    try testing.expectEqual(@as(i32, -1), entry.z_index);
    try testing.expect(entry.source.width < @as(u32, surf.size.width) * cell_size.width);
    try testing.expectEqual(surf.size.width, entry.cols);
    try testing.expectEqual(surf.size.height, entry.rows);
}

test "each cell of a box with a link opens the link, with or without an image" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cache: canvas.Cache = .init(testing.allocator);
    defer cache.deinit();
    const source =
        \\flowchart LR
        \\  A[One] --> B[Two]
        \\  click A "https://example.com"
    ;
    for ([_]Resources{ .{}, .{ .cache = &cache } }) |resources| {
        const widget = (try parseWidget(arena.allocator(), source, .{}, &themes.default, resources)).?;
        const surf = try widget.draw(.{
            .arena = arena.allocator(),
            .min = .{},
            .max = .{ .width = 60 },
            .cell_size = .{ .width = 10, .height = 20 },
            .now = .{ .nanoseconds = 0 },
        });
        const parsed = (try mermaid.parse(arena.allocator(), source, .{})).?;
        const drawn = try parsed.layout(arena.allocator(), 60, measureOf(.unicode));
        const box = drawn.boxes[0].rect;
        for (0..surf.size.height) |row| for (0..surf.size.width) |col| {
            const inside = row >= box.row and row < box.bottom() and col >= box.col and col < box.right();
            const cell = surf.readCell(col, row);
            try testing.expectEqualStrings(if (inside) "https://example.com" else "", cell.link.uri);
        };
        const label = surf.children[0].surface;
        const shown = if (label.children.len > 0) label.children[0].surface else label;
        try testing.expectEqualStrings("https://example.com", shown.readCell(0, 0).link.uri);
        try testing.expectEqual(themes.default.link.ul_style, shown.readCell(0, 0).style.ul_style);
    }
}

test "each type of diagram has its texts as selection regions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    for ([_]struct { []const u8, []const []const u8 }{
        .{ "flowchart TB\n  A[One] -->|go| B[Two]", &.{ "One", "go", "Two" } },
        .{ "stateDiagram-v2\n  [*] --> Idle\n  Idle --> Busy: start", &.{ "Idle", "start", "Busy" } },
        .{ "sequenceDiagram\n  A->>B: hello", &.{ "A", "B", "hello" } },
    }) |case| {
        const source, const expected = case;
        const widget = (try parseWidget(arena.allocator(), source, .{}, &themes.default, .{})).?;
        const surf = try widget.draw(.{
            .arena = arena.allocator(),
            .min = .{},
            .max = .{ .width = 60 },
            .cell_size = .{},
            .now = .{ .nanoseconds = 0 },
        });
        try testing.expectEqual(expected.len, surf.children.len);
        for (expected, surf.children) |text, child| {
            var shown: std.ArrayList(u8) = .empty;
            for (child.surface.buffer) |cell| try shown.appendSlice(arena.allocator(), cell.char.grapheme);
            const inner = if (child.surface.children.len > 0) child.surface.children[0].surface.buffer else &.{};
            for (inner) |cell| try shown.appendSlice(arena.allocator(), cell.char.grapheme);
            try testing.expect(std.mem.find(u8, shown.items, text) != null);
        }
    }
}

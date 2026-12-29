//! Mouse text selection in the transcript. Rendered text registers regions
//! holding unwrapped source text so selections copy unwrapped lines while
//! excluding chrome outside regions (marks, gutters, borders).

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const source_map = @import("../../markdown/source.zig");
const content = @import("../../protocol/content.zig");
const view_markdown = @import("markdown.zig");
const Fixture = @import("testing.zig").Fixture;
const view_text = @import("text.zig");
const themes = @import("theme.zig");

/// A child whose text a selection copies as one unit.
pub const Region = struct {
    /// The text that the child shows, before it wrapped.
    source: []const u8,
    child: vxfw.Widget,
    rendered: ?Rendered = null,
    /// Whether a selection that touches the child takes all of its source.
    whole: bool = false,

    pub fn widget(self: *const Region) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .measureFn = typeErasedMeasureFn };
    }

    fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
        const self: *const Region = @ptrCast(@alignCast(ptr));
        return self.child.measure(ctx);
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Region = @ptrCast(@alignCast(ptr));
        const child = try self.child.draw(ctx);
        const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
        children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = child };
        return .{ .size = child.size, .widget = self.widget(), .buffer = &.{}, .children = children };
    }
};

/// Source origin and byte-level pieces for a rendered text region.
pub const Rendered = struct {
    origin: *const source_map.Origin,
    pieces: []const source_map.Piece,
};

/// How a selection copies rendered text.
pub const Copy = enum {
    /// Original source text (for example, Markdown).
    source,
    /// Displayed text as rendered.
    rendered,
};

/// `child` as a region of `source`.
pub fn region(
    arena: Allocator,
    source: []const u8,
    child: vxfw.Widget,
    rendered: ?Rendered,
) Allocator.Error!vxfw.Widget {
    const out = try arena.create(Region);
    out.* = .{ .source = source, .child = child, .rendered = rendered };
    return out.widget();
}

/// `child` as a region of `source` that a selection takes as a whole.
pub fn wholeRegion(
    arena: Allocator,
    source: []const u8,
    child: vxfw.Widget,
    rendered: ?Rendered,
) Allocator.Error!vxfw.Widget {
    const out = try arena.create(Region);
    out.* = .{ .source = source, .child = child, .rendered = rendered, .whole = true };
    return out.widget();
}

pub const Point = struct {
    row: i32,
    col: u16,

    fn before(a: Point, b: Point) bool {
        return a.row < b.row or (a.row == b.row and a.col < b.col);
    }
};

/// The rows and columns of the screen where a selection shows.
pub const Bounds = struct {
    rows: u16,
    cols: u16,
};

pub const Selection = struct {
    /// Drag start anchor and current endpoint.
    anchor: Point,
    head: Point,
};

/// A surface of `size` whose `children` show only within it. A selection
/// takes only the rows of them that show.
pub fn clip(size: vxfw.Size, children: []vxfw.SubSurface) vxfw.Surface {
    return .{ .size = size, .widget = clip_widget, .buffer = &.{}, .children = children };
}

const clip_tag: u8 = 0;
const clip_widget: vxfw.Widget = .{ .userdata = @constCast(&clip_tag), .drawFn = drawClip };

/// Whether `clip` made `surface`.
pub fn isClip(surface: vxfw.Surface) bool {
    return surface.widget.drawFn == drawClip;
}

fn drawClip(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    return .{ .size = .{}, .widget = clip_widget, .buffer = &.{}, .children = &.{} };
}

/// A surface and where its top left corner is.
pub const Placed = struct {
    surface: vxfw.Surface,
    row: i32 = 0,
    col: i32 = 0,
    /// The rows that show, where a clip hides the others.
    shown: Rows = .{},

    const Rows = struct {
        top: i32 = std.math.minInt(i32),
        bottom: i32 = std.math.maxInt(i32),
    };

    fn bottom(self: Placed) i32 {
        return self.row + @as(i32, self.surface.size.height) - 1;
    }

    /// The first row that shows.
    fn first(self: Placed) i32 {
        return @max(self.row, self.shown.top);
    }

    /// The last row that shows.
    fn final(self: Placed) i32 {
        return @min(self.bottom(), self.shown.bottom);
    }

    /// Whether `a` shows from an earlier row than `b`, or left of it in that row.
    fn before(_: void, a: Placed, b: Placed) bool {
        return a.first() < b.first() or (a.first() == b.first() and a.col < b.col);
    }

    fn contains(self: Placed, point: Point) bool {
        return point.row >= self.first() and point.row <= self.final() and
            point.col >= self.col and point.col < self.col + @as(i32, self.surface.size.width);
    }

    fn owner(self: Placed) *const Region {
        return @ptrCast(@alignCast(self.surface.widget.userdata));
    }

    fn source(self: Placed) []const u8 {
        return self.owner().source;
    }
};

/// One drawn cell of a region and the bytes of the source that it shows.
const Cell = struct {
    col: u16,
    width: u16,
    start: usize,
    end: usize,
};

/// The rows of a region from its first, with the bytes of its source
/// under each cell.
const Mapped = struct {
    source: []const u8,
    top: i32,
    rows: []const []const Cell,

    fn last(self: Mapped) usize {
        var index = self.rows.len;
        while (index > 0) {
            index -= 1;
            const cells = self.rows[index];
            if (cells.len > 0) return cells[cells.len - 1].end;
        }
        return 0;
    }

    fn first(self: Mapped) usize {
        for (self.rows) |cells| if (cells.len > 0) return cells[0].start;
        return 0;
    }

    /// Where a selection that starts at `point` starts in the source.
    fn startAt(self: Mapped, point: Point) usize {
        const at: usize = @intCast(point.row - self.top);
        for (self.rows[at]) |cell| {
            if (cell.col + cell.width > point.col) return cell.start;
        }
        // Past the text of the row: the selection starts with the next row.
        for (self.rows[at + 1 ..]) |cells| if (cells.len > 0) return cells[0].start;
        return self.last();
    }

    /// Where a selection that ends at `point` ends in the source.
    fn endAt(self: Mapped, point: Point) usize {
        const at: usize = @intCast(point.row - self.top);
        var end: ?usize = null;
        for (self.rows[at]) |cell| {
            if (cell.col > point.col) break;
            end = cell.end;
        }
        if (end) |found| return found;
        // Before the text of the row: the selection ends with the row above.
        var index = at;
        while (index > 0) {
            index -= 1;
            const cells = self.rows[index];
            if (cells.len > 0) return cells[cells.len - 1].end;
        }
        return self.first();
    }
};

/// Copied text and the parts of it that hold Markdown source.
pub const Copied = struct {
    text: []const u8,
    /// The byte ranges of `text` that hold Markdown source, in order.
    markdown: []const source_map.Span = &.{},
};

/// A part of the source of one region.
const Part = struct {
    region: usize,
    start: usize,
    end: usize,
};

/// The regions of drawn surfaces, which a selection can take. A selection
/// is in the rows and columns of the surfaces as they are placed, which
/// can reach above and below the screen.
pub const Frame = struct {
    regions: []const Placed,

    pub fn init(arena: Allocator, surfaces: []const Placed) Allocator.Error!Frame {
        var regions: std.ArrayList(Placed) = .empty;
        for (surfaces) |placed| try collect(arena, placed, &regions);
        // Layouts list their regions in the order of the rows they show from,
        // so the sort only checks it. A layout that broke the order would make
        // the sort quadratic, so a debug build stops at once.
        if (builtin.mode == .debug and !std.sort.isSorted(Placed, regions.items, {}, Placed.before)) {
            std.debug.panic("the text regions of a frame are out of order", .{});
        }
        std.sort.insertion(Placed, regions.items, {}, Placed.before);
        return .{ .regions = regions.items };
    }

    /// The text of the copy for `selection` and `how`.
    pub fn text(self: Frame, arena: Allocator, selection: Selection, how: Copy) Allocator.Error![]const u8 {
        return (try self.copy(arena, selection, how)).text;
    }

    /// Copies the selected parts of each region in order, one region per line.
    ///
    /// With `how == .source`, consecutive regions sharing a rendered origin
    /// copy as their original Markdown source from selection start to end,
    /// widened to include each construct whose full content is selected. A
    /// blank line separates source blocks from adjacent text.
    pub fn copy(self: Frame, arena: Allocator, selection: Selection, how: Copy) Allocator.Error!Copied {
        var out: std.ArrayList(u8) = .empty;
        var markdown: std.ArrayList(source_map.Span) = .empty;
        const taken = try self.parts(arena, selection);
        var after_source = false;
        var index: usize = 0;
        while (index < taken.len) {
            const owner = self.regions[taken[index].region].owner();
            const rendered = if (how == .source) owner.rendered else null;
            const from = rendered orelse {
                if (out.items.len > 0) try out.appendSlice(arena, if (after_source) "\n\n" else "\n");
                try out.appendSlice(arena, owner.source[taken[index].start..taken[index].end]);
                after_source = false;
                index += 1;
                continue;
            };
            var span: ?source_map.Span = null;
            while (index < taken.len) : (index += 1) {
                const part = taken[index];
                const next = self.regions[part.region].owner().rendered orelse break;
                if (next.origin != from.origin) break;
                if (next.pieces.len == 0) continue;
                const start = source_map.startIn(next.pieces, part.start);
                const end = source_map.endIn(next.pieces, part.end);
                span = if (span) |found| .{
                    .start = @min(found.start, start),
                    .end = @max(found.end, end),
                } else .{ .start = start, .end = end };
            }
            const found = span orelse continue;
            const widened = source_map.widen(from.origin.nodes, found);
            if (widened.len() == 0) continue;
            if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
            const start: u32 = @intCast(out.items.len);
            try out.appendSlice(arena, from.origin.text[widened.start..widened.end]);
            try markdown.append(arena, .{ .start = start, .end = @intCast(out.items.len) });
            after_source = true;
        }
        return .{ .text = out.items, .markdown = markdown.items };
    }

    /// Layers `style` onto the cells that `selection` takes, where they are
    /// within `bounds` of `win`.
    pub fn highlight(
        self: Frame,
        arena: Allocator,
        win: vaxis.Window,
        selection: Selection,
        bounds: Bounds,
        style: vaxis.Style,
    ) Allocator.Error!void {
        for (try self.parts(arena, selection)) |part| {
            const placed = self.regions[part.region];
            if (placed.first() >= bounds.rows or placed.final() < 0) continue;
            const mapped = try map(arena, placed, @min(bounds.rows - 1, placed.final()));
            for (mapped.rows, 0..) |cells, offset| {
                const row = mapped.top + @as(i32, @intCast(offset));
                if (row < @max(0, placed.first())) continue;
                for (cells) |cell| {
                    if (cell.col >= bounds.cols) continue;
                    const inside = if (cell.end > cell.start)
                        cell.start >= part.start and cell.end <= part.end
                    else
                        cell.start >= part.start and cell.start < part.end;
                    if (!inside) continue;
                    var drawn = win.readCell(cell.col, @intCast(row)) orelse continue;
                    drawn.style = themes.merge(drawn.style, style);
                    win.writeCell(cell.col, @intCast(row), drawn);
                }
            }
        }
    }

    /// The word at `point`, which runs between whitespace, or null where
    /// there is no word.
    pub fn word(self: Frame, arena: Allocator, point: Point) Allocator.Error!?Selection {
        const placed = self.regionAt(point) orelse return null;
        const mapped = try map(arena, placed, placed.bottom());
        const source = mapped.source;
        const under = for (mapped.rows[@intCast(point.row - placed.row)]) |cell| {
            if (cell.col <= point.col and point.col < cell.col + cell.width) break cell;
        } else return null;
        if (under.end == under.start or std.ascii.isWhitespace(source[under.start])) return null;
        var start = under.start;
        while (start > 0 and !std.ascii.isWhitespace(source[start - 1])) start -= 1;
        var end = under.end;
        while (end < source.len and !std.ascii.isWhitespace(source[end])) end += 1;
        var first: ?Point = null;
        var last: Point = point;
        for (mapped.rows, 0..) |cells, offset| for (cells) |cell| {
            if (cell.end == cell.start or cell.start < start or cell.end > end) continue;
            const at: Point = .{ .row = placed.row + @as(i32, @intCast(offset)), .col = cell.col };
            if (at.row < placed.first() or at.row > placed.final()) continue;
            if (first == null) first = at;
            last = at;
        };
        return .{ .anchor = first orelse return null, .head = last };
    }

    /// All of the region at `point`, or null outside every region.
    pub fn whole(self: Frame, point: Point) ?Selection {
        const placed = self.regionAt(point) orelse return null;
        return .{
            .anchor = .{ .row = placed.first(), .col = @intCast(placed.col) },
            .head = .{ .row = placed.final(), .col = @intCast(placed.col + placed.surface.size.width - 1) },
        };
    }

    fn regionAt(self: Frame, point: Point) ?Placed {
        for (self.regions) |placed| if (placed.contains(point)) return placed;
        return null;
    }

    fn parts(self: Frame, arena: Allocator, selection: Selection) Allocator.Error![]const Part {
        const forward = !Point.before(selection.head, selection.anchor);
        const start = if (forward) selection.anchor else selection.head;
        const end = if (forward) selection.head else selection.anchor;
        var out: std.ArrayList(Part) = .empty;
        // A drag that stays inside one region selects only in it.
        for (self.regions, 0..) |placed, index| {
            if (placed.contains(selection.anchor) and placed.contains(selection.head)) {
                const mapped = try map(arena, placed, end.row);
                const part: Part = .{ .region = index, .start = mapped.startAt(start), .end = mapped.endAt(end) };
                if (part.end > part.start) try out.append(arena, part);
                return out.items;
            }
        }
        for (self.regions, 0..) |placed, index| {
            const top = placed.first();
            const bottom = placed.final();
            if (end.row < top or start.row > bottom) continue;
            const whole_top = top == placed.row;
            const whole_bottom = bottom == placed.bottom();
            // A region that the selection takes whole needs no cells.
            const taken = start.row < top and end.row > bottom and whole_top and whole_bottom;
            const mapped: ?Mapped = if (taken) null else try map(arena, placed, @min(end.row, bottom));
            const from = if (start.row >= top)
                mapped.?.startAt(start)
            else if (whole_top)
                0
            else
                mapped.?.startAt(.{ .row = top, .col = 0 });
            const to = if (end.row <= bottom)
                mapped.?.endAt(end)
            else if (whole_bottom)
                std.mem.trimEnd(u8, placed.source(), " \t\n").len
            else
                mapped.?.endAt(.{ .row = bottom, .col = std.math.maxInt(u16) });
            if (to > from) try out.append(arena, .{ .region = index, .start = from, .end = to });
        }
        return out.items;
    }
};

fn collect(arena: Allocator, placed: Placed, out: *std.ArrayList(Placed)) Allocator.Error!void {
    if (placed.surface.widget.drawFn == Region.typeErasedDrawFn) {
        const empty = placed.surface.size.height == 0 or placed.surface.size.width == 0;
        if (!empty and placed.first() <= placed.final()) try out.append(arena, placed);
        return;
    }
    var shown = placed.shown;
    if (placed.surface.widget.drawFn == drawClip) {
        shown = .{ .top = placed.first(), .bottom = placed.final() };
    }
    for (placed.surface.children) |child| {
        try collect(arena, .{
            .surface = child.surface,
            .row = placed.row + child.origin.row,
            .col = placed.col + child.origin.col,
            .shown = shown,
        }, out);
    }
}

/// The rows of a region from its first through `through`, or its last, each
/// cell with the bytes of the source that it shows.
fn map(arena: Allocator, placed: Placed, through: i32) Allocator.Error!Mapped {
    const source = placed.source();
    const size = placed.surface.size;
    const count: usize = @intCast(std.math.clamp(through - placed.row + 1, 0, @as(i32, size.height)));
    const rows = try arena.alloc([]const Cell, count);
    if (placed.owner().whole) {
        const cells = try arena.alloc(Cell, size.width);
        for (cells, 0..) |*cell, x| {
            const col: i32 = @intCast(x);
            cell.* = .{ .col = @intCast(placed.col + col), .width = 1, .start = 0, .end = source.len };
        }
        @memset(rows, cells);
        return .{ .source = source, .top = placed.row, .rows = rows };
    }
    var graphemes: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    for (rows, 0..) |*cells, row| {
        var list: std.ArrayList(Cell) = .empty;
        graphemes.clearRetainingCapacity();
        var x: u16 = 0;
        while (x < size.width) {
            const cell = readCell(placed.surface, x, @intCast(row));
            const grapheme = if (cell) |found| found.char.grapheme else "";
            const width: u16 = if (cell) |found| @max(found.char.width, 1) else 1;
            try list.append(arena, .{ .col = @intCast(placed.col + x), .width = width, .start = 0, .end = 0 });
            try graphemes.append(arena, grapheme);
            x += width;
        }
        // Blank cells at the end of a row are not text.
        while (list.items.len > 0 and blank(graphemes.items[list.items.len - 1])) _ = list.pop();
        for (list.items, graphemes.items[0..list.items.len]) |*cell, grapheme| {
            // A wrap leaves out the spaces and the newline where it broke.
            while (at < source.len and std.ascii.isWhitespace(
                source[at],
            ) and !std.mem.startsWith(u8, source[at..], grapheme)) at += 1;
            cell.start = at;
            if (std.mem.startsWith(u8, source[at..], grapheme)) at += grapheme.len;
            cell.end = at;
        }
        cells.* = list.items;
    }
    return .{ .source = source, .top = placed.row, .rows = rows };
}

/// The cell that `surface` shows at a place, from the child on top.
fn readCell(surface: vxfw.Surface, col: u16, row: u16) ?vaxis.Cell {
    var index = surface.children.len;
    while (index > 0) {
        index -= 1;
        const child = surface.children[index];
        if (row < child.origin.row or col < child.origin.col) continue;
        const r: u16 = @intCast(row - child.origin.row);
        const c: u16 = @intCast(col - child.origin.col);
        if (r >= child.surface.size.height or c >= child.surface.size.width) continue;
        if (readCell(child.surface, c, r)) |cell| return cell;
    }
    if (surface.buffer.len == 0) return null;
    return surface.readCell(col, row);
}

fn blank(grapheme: []const u8) bool {
    return grapheme.len == 0 or std.mem.eql(u8, grapheme, " ");
}

const testing = std.testing;

/// Draws `widget` into a screen of `rows` by `cols` and keeps the frame.
const Drawn = struct {
    fixture: Fixture,
    frame: Frame,

    fn init(self: *Drawn, arena: Allocator, widget: vxfw.Widget, rows: u16, cols: u16) !void {
        vxfw.DrawContext.init(.wcwidth);
        try self.fixture.init(rows, cols);
        const surface = try widget.draw(
            .{ .arena = arena, .min = .{}, .max = .{ .width = cols, .height = rows }, .now = .zero, .cell_size = .{} },
        );
        surface.render(self.fixture.win, widget);
        self.frame = try .init(arena, &.{.{ .surface = surface }});
    }

    fn deinit(self: *Drawn) void {
        self.fixture.deinit();
        self.* = undefined;
    }
};

fn textRegion(arena: Allocator, source: []const u8) !vxfw.Widget {
    return region(
        arena,
        source,
        try view_text.text(arena, try arena.dupe(vaxis.Segment, &.{.{ .text = source }}), .{}, true),
        null,
    );
}

test "a selection inside one region copies its text as it was before it wrapped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try textRegion(arena, "the quick brown fox jumps\nover"), 4, 10);
    defer drawn.deinit();

    // "the quick" / "brown fox" / "jumps" / "over"
    try testing.expectEqualStrings(
        "quick brown fox jumps\nov",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 4 }, .head = .{ .row = 3, .col = 1 } }, .source),
    );
    // Backwards selects the same text.
    try testing.expectEqualStrings(
        "quick brown",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 1, .col = 4 }, .head = .{ .row = 0, .col = 4 } }, .source),
    );
    // Past the end of a row takes the rest of the row.
    try testing.expectEqualStrings(
        "fox jumps",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 1, .col = 6 }, .head = .{ .row = 2, .col = 9 } }, .source),
    );
}

test "word selection spans wrapped whitespace while region selection takes all text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try textRegion(arena, "the quick brown fox jumps\nover abcdefghijkl"), 5, 10);
    defer drawn.deinit();

    // "the quick" / "brown fox" / "jumps" / "over abcde" / "fghijkl"
    try testing.expectEqualStrings(
        "brown",
        try drawn.frame.text(arena, (try drawn.frame.word(arena, .{ .row = 1, .col = 2 })).?, .source),
    );
    try testing.expectEqualStrings(
        "abcdefghijkl",
        try drawn.frame.text(arena, (try drawn.frame.word(arena, .{ .row = 4, .col = 0 })).?, .source),
    );
    try testing.expect(try drawn.frame.word(arena, .{ .row = 0, .col = 3 }) == null);
    try testing.expectEqualStrings(
        "the quick brown fox jumps\nover abcdefghijkl",
        try drawn.frame.text(arena, drawn.frame.whole(.{ .row = 2, .col = 1 }).?, .source),
    );
}

test "selection across regions copies each region in order without gaps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try arena.create(view_text.Prefixed);
    first.* = .{ .prefix = "\u{25cf} ", .child = try textRegion(arena, "one two") };
    const second = try arena.create(view_text.Prefixed);
    second.* = .{ .prefix = "\u{2502} ", .child = try textRegion(arena, "three four") };
    const column = try arena.create(view_text.Column);
    column.* = .{ .children = try arena.dupe(vxfw.Widget, &.{ first.widget(), second.widget() }) };
    var drawn: Drawn = undefined;
    try drawn.init(arena, column.widget(), 2, 20);
    defer drawn.deinit();

    try testing.expectEqualStrings(
        "two\nthree",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 6 }, .head = .{ .row = 1, .col = 6 } }, .source),
    );
    // From a mark, the selection starts with the region beside it.
    try testing.expectEqualStrings(
        "one two\nthree four",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 1, .col = 19 } }, .source),
    );
}

test "a selection inside one of two regions side by side stays in it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pair = try arena.create(Pair);
    pair.* = .{ .left = try textRegion(arena, "aaa bbb"), .right = try textRegion(arena, "zzz") };
    var drawn: Drawn = undefined;
    try drawn.init(arena, pair.widget(), 2, 8);
    defer drawn.deinit();

    // "aaa" / "bbb" in the left four columns, "zzz" in the right four.
    try testing.expectEqualStrings(
        "aaa bbb",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 1, .col = 2 } }, .source),
    );
}

test "prefix spans indent wrapped rows and stay excluded from selection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const block: content.Block = try .init(arena, &.{
        .{ .text = "1\u{2502} ", .style = .{ .prefix = true } },
        .{ .text = "aaa bbb\n" },
        .{ .text = "2\u{2502} ", .style = .{ .prefix = true } },
        .{ .text = "ccc" },
    });
    var drawn: Drawn = undefined;
    try drawn.init(arena, (try view_text.layout(arena, block, &themes.default)).?, 3, 6);
    defer drawn.deinit();

    try testing.expectEqualStrings("1\u{2502} aaa", try drawn.fixture.row(0, arena));
    try testing.expectEqualStrings("   bbb", try drawn.fixture.row(1, arena));
    try testing.expectEqualStrings("2\u{2502} ccc", try drawn.fixture.row(2, arena));
    try testing.expectEqualStrings(
        "aaa bbb\nccc",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 2, .col = 5 } }, .source),
    );
}

fn markdownWidget(arena: Allocator, text: []const u8) !vxfw.Widget {
    return view_markdown.widget(arena, text, &themes.default, null, .{}, .join, true);
}

test "a selection of a task list item copies the words that it shows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try markdownWidget(arena, "- [ ] foo bar"), 1, 20);
    defer drawn.deinit();
    const all: Selection = .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 0, .col = 19 } };
    try testing.expectEqualStrings("foo bar", try drawn.frame.text(arena, all, .source));
}

test "a table cell that fits is a separate region" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try markdownWidget(arena, "| name | size |\n| --- | ---: |\n| a.zig | 12 |"), 5, 20);
    defer drawn.deinit();

    try testing.expectEqualStrings(
        "a.zig",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 3, .col = 2 }, .head = .{ .row = 3, .col = 6 } }, .source),
    );
    try testing.expectEqualStrings(
        "| a.zig | 12 |",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 3, .col = 2 }, .head = .{ .row = 3, .col = 13 } }, .source),
    );
    try testing.expectEqualStrings(
        "a.zig\n12",
        try drawn.frame.text(
            arena,
            .{ .anchor = .{ .row = 3, .col = 2 }, .head = .{ .row = 3, .col = 13 } },
            .rendered,
        ),
    );
}

test "a blank line separates the source of rendered text from other text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const column = try arena.create(view_text.Column);
    column.* = .{ .children = try arena.dupe(vxfw.Widget, &.{
        try markdownWidget(arena, "**a**"),
        try textRegion(arena, "plain"),
        try textRegion(arena, "more"),
        try markdownWidget(arena, "*b*"),
        try markdownWidget(arena, "`c`"),
    }) };
    var drawn: Drawn = undefined;
    try drawn.init(arena, column.widget(), 5, 20);
    defer drawn.deinit();
    const all: Selection = .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 4, .col = 19 } };
    try testing.expectEqualStrings("**a**\n\nplain\nmore\n\n*b*\n\n`c`", try drawn.frame.text(arena, all, .source));
    try testing.expectEqualStrings("a\nplain\nmore\nb\nc", try drawn.frame.text(arena, all, .rendered));
    try testing.expectEqualSlices(
        source_map.Span,
        &.{ .{ .start = 0, .end = 5 }, .{ .start = 19, .end = 22 }, .{ .start = 24, .end = 27 } },
        (try drawn.frame.copy(arena, all, .source)).markdown,
    );
    try testing.expectEqual(0, (try drawn.frame.copy(arena, all, .rendered)).markdown.len);
}

test "a selection of rendered markdown copies its source" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        const md = "Some **bold**, *it*, `code`, ~~del~~ and [a link](https://example.com).";
        var drawn: Drawn = undefined;
        try drawn.init(arena, try markdownWidget(arena, md), 2, 80);
        defer drawn.deinit();
        // "Some bold, it, code, del and a link."
        try testing.expectEqualStrings(
            md,
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 0, .col = 79 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "**bold**",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 5 }, .head = .{ .row = 0, .col = 8 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "ol",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 6 }, .head = .{ .row = 0, .col = 7 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "`code`",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 15 }, .head = .{ .row = 0, .col = 18 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "[a link](https://example.com)",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 29 }, .head = .{ .row = 0, .col = 34 } },
                .source,
            ),
        );
        // Part of one construct and all of another.
        try testing.expectEqualStrings(
            "ld**, *it*",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 7 }, .head = .{ .row = 0, .col = 12 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "bold, it",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 5 }, .head = .{ .row = 0, .col = 12 } },
                .rendered,
            ),
        );
    }

    {
        const md = "[**bold** link](https://example.com)";
        var drawn: Drawn = undefined;
        try drawn.init(arena, try markdownWidget(arena, md), 2, 80);
        defer drawn.deinit();
        // "bold link"
        try testing.expectEqualStrings(
            "**bold**",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 0, .col = 3 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            md,
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 0, .col = 8 } },
                .source,
            ),
        );
    }

    {
        const md =
            \\# Title
            \\
            \\- first **item**
            \\- second `item`
            \\
            \\> quoted line
            \\
            \\---
            \\
            \\```zig
            \\const x = 1;
            \\const y = 2;
            \\```
        ;
        var drawn: Drawn = undefined;
        try drawn.init(arena, try markdownWidget(arena, md), 20, 80);
        defer drawn.deinit();
        // Title / blank / item / item / blank / quote / blank / rule / blank / zig / code / code
        try testing.expectEqualStrings(
            md,
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 19, .col = 79 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "# Title",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 0, .col = 4 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "- first **item**\n- second `item`",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 2, .col = 0 }, .head = .{ .row = 3, .col = 20 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "> quoted line",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 5, .col = 0 }, .head = .{ .row = 5, .col = 20 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "const x = 1;",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 10, .col = 2 }, .head = .{ .row = 10, .col = 13 } },
                .source,
            ),
        );
        try testing.expectEqualStrings(
            "```zig\nconst x = 1;\nconst y = 2;\n```",
            try drawn.frame.text(
                arena,
                .{ .anchor = .{ .row = 9, .col = 0 }, .head = .{ .row = 11, .col = 13 } },
                .source,
            ),
        );
    }
}

/// Examples of the CommonMark spec whose start or end a selection cannot
/// reach, so that copying all that they show leaves it out.
const unreachable_ends = [_]struct { why: enum { rule, nothing_shown, tab_after_marker }, examples: []const u32 }{
    .{
        .why = .rule,
        .examples = &.{ 11, 43, 47, 50, 51, 52, 53, 54, 61, 77, 85, 88, 92, 94, 96, 98, 99, 100, 101, 115, 234 },
    },
    .{
        .why = .nothing_shown,
        .examples = &.{ 40, 79, 126, 129, 130, 138, 207, 218, 237, 239, 240, 280, 284, 334, 484, 487, 581 },
    },
    .{ .why = .tab_after_marker, .examples = &.{6} },
};

test "a selection of all of rendered markdown copies all of its source" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Example = struct { markdown: []const u8, example: u32 };
    const examples = try std.json.parseFromSliceLeaky(
        []const Example,
        arena,
        @embedFile("../../markdown/testdata/spec.json"),
        .{ .ignore_unknown_fields = true },
    );
    var iter_arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer iter_arena_state.deinit();
    var failed: usize = 0;
    for (examples) |example| {
        defer _ = iter_arena_state.reset(.retain_capacity);
        const iter_arena = iter_arena_state.allocator();
        var drawn: Drawn = undefined;
        try drawn.init(iter_arena, try markdownWidget(iter_arena, example.markdown), 60, 80);
        defer drawn.deinit();
        const copied = try drawn.frame.text(
            iter_arena,
            .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 59, .col = 79 } },
            .source,
        );
        const want = std.mem.trim(u8, example.markdown, " \t\n");
        const matches = std.mem.eql(u8, want, std.mem.trim(u8, copied, " \t\n"));
        const listed = for (unreachable_ends) |group| {
            if (std.mem.findScalar(u32, group.examples, example.example) != null) break true;
        } else false;
        if (matches == listed) {
            failed += 1;
            std.debug.print(
                "example {d} (listed: {}):\n{s}\n--- copied:\n{s}\n",
                .{ example.example, listed, example.markdown, copied },
            );
        }
    }
    try testing.expectEqual(0, failed);
}

test "a wrapped table cell stays inside its box column and copies as one line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try markdownWidget(arena, "| name | size |\n| --- | --- |\n| a long name | 12 |"), 7, 17);
    defer drawn.deinit();

    try testing.expectEqualStrings(
        "│ a long │ 12   │",
        std.mem.trimEnd(u8, try drawn.fixture.row(3, arena), " "),
    );
    try testing.expectEqualStrings(
        "│ name   │      │",
        std.mem.trimEnd(u8, try drawn.fixture.row(4, arena), " "),
    );
    try testing.expectEqualStrings(
        "a long name",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 3, .col = 2 }, .head = .{ .row = 4, .col = 7 } }, .source),
    );
    try testing.expectEqualStrings(
        "a long name",
        try drawn.frame.text(
            arena,
            .{ .anchor = .{ .row = 3, .col = 2 }, .head = .{ .row = 4, .col = 7 } },
            .rendered,
        ),
    );
    try testing.expectEqualStrings(
        "| name | size |\n| --- | --- |\n| a long name | 12 |",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 6, .col = 16 } }, .source),
    );
    try testing.expectEqualStrings(
        "name\nsize\na long name\n12",
        try drawn.frame.text(
            arena,
            .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 6, .col = 16 } },
            .rendered,
        ),
    );
}

test "a selection takes only the rows of a clipped surface that show" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inner = try arena.create(view_text.Column);
    inner.* = .{
        .children = try arena.dupe(vxfw.Widget, &.{ try textRegion(arena, "x"), try textRegion(arena, "a\nb\nc\nd") }),
    };
    const clipped = try arena.create(Clipped);
    clipped.* = .{ .child = inner.widget(), .rows = 2, .offset = 2 };
    const column = try arena.create(view_text.Column);
    column.* = .{ .children = try arena.dupe(vxfw.Widget, &.{ clipped.widget(), try textRegion(arena, "after") }) };
    var drawn: Drawn = undefined;
    try drawn.init(arena, column.widget(), 3, 10);
    defer drawn.deinit();

    // "b" and "c" show, then "after".
    try testing.expectEqualStrings(
        "b\nc",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 1, .col = 9 } }, .source),
    );
    try testing.expectEqualStrings(
        "b\nc\nafter",
        try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 2, .col = 9 } }, .source),
    );
    try testing.expectEqualDeep(
        Selection{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 1, .col = 9 } },
        drawn.frame.whole(.{ .row = 1, .col = 0 }).?,
    );
}

/// `child` from its row `offset`, in `rows` rows that clip it.
const Clipped = struct {
    child: vxfw.Widget,
    rows: u16,
    offset: u16,

    fn widget(self: *const Clipped) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Clipped = @ptrCast(@alignCast(ptr));
        const child = try self.child.draw(ctx.withConstraints(ctx.min, .{ .width = ctx.max.width, .height = null }));
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = -@as(i17, self.offset), .col = 0 }, .surface = child },
        });
        return clip(.{ .width = child.size.width, .height = self.rows }, children);
    }
};

test "the cells of a selection show in reverse" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try textRegion(arena, "abc def"), 1, 10);
    defer drawn.deinit();

    try drawn.frame.highlight(
        arena,
        drawn.fixture.win,
        .{ .anchor = .{ .row = 0, .col = 1 }, .head = .{ .row = 0, .col = 4 } },
        .{ .rows = 1, .cols = 10 },
        themes.default.selection,
    );
    for (0..8, [_]bool{ false, true, true, true, true, false, false, false }) |col, reversed| {
        try testing.expectEqual(reversed, drawn.fixture.style(@intCast(col), 0).reverse);
    }
}

/// Two widgets side by side, each in half the width.
const Pair = struct {
    left: vxfw.Widget,
    right: vxfw.Widget,

    fn widget(self: *const Pair) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Pair = @ptrCast(@alignCast(ptr));
        const half = ctx.max.width.? / 2;
        const half_ctx = ctx.withConstraints(
            .{ .width = half, .height = 0 },
            .{ .width = half, .height = ctx.max.height },
        );
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = try self.left.draw(half_ctx) },
            .{ .origin = .{ .row = 0, .col = half }, .surface = try self.right.draw(half_ctx) },
        });
        return .{
            .size = .{ .width = ctx.max.width.?, .height = 2 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }
};

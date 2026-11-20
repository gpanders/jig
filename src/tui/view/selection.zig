//! Selecting text in the transcript with the mouse. Text is drawn in
//! regions, and a region keeps the text it shows from before it wrapped. A
//! selection copies that text, so wrapped rows join as they were, and what
//! is drawn outside any region (marks, gutters, borders) is never copied.

const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;
const Allocator = std.mem.Allocator;

/// A child whose text a selection copies as one unit.
pub const Region = struct {
    /// The text that the child shows, before it wrapped.
    source: []const u8,
    child: vxfw.Widget,

    pub fn widget(self: *const Region) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Region = @ptrCast(@alignCast(ptr));
        const child = try self.child.draw(ctx);
        const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
        children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = child };
        return .{ .size = child.size, .widget = self.widget(), .buffer = &.{}, .children = children };
    }
};

/// `child` as a region of `source`.
pub fn region(arena: Allocator, source: []const u8, child: vxfw.Widget) Allocator.Error!vxfw.Widget {
    const out = try arena.create(Region);
    out.* = .{ .source = source, .child = child };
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
    /// Where the drag started, and where it is now.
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

    fn source(self: Placed) []const u8 {
        const owner: *const Region = @ptrCast(@alignCast(self.surface.widget.userdata));
        return owner.source;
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
        // Layouts give their regions in the order of the rows they show from,
        // so the sort only checks it. A layout that broke the order would make
        // the sort quadratic, so a debug build stops at once.
        if (builtin.mode == .debug and !std.sort.isSorted(Placed, regions.items, {}, Placed.before)) {
            std.debug.panic("the text regions of a frame are out of order", .{});
        }
        std.sort.insertion(Placed, regions.items, {}, Placed.before);
        return .{ .regions = regions.items };
    }

    /// The text that `selection` takes: the parts of each region in order,
    /// one region to a line.
    pub fn text(self: Frame, arena: Allocator, selection: Selection) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (try self.parts(arena, selection), 0..) |part, index| {
            if (index > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, self.regions[part.region].source()[part.start..part.end]);
        }
        return out.items;
    }

    /// Shows the cells that `selection` takes in reverse, where they are
    /// within `bounds` of `win`.
    pub fn highlight(self: Frame, arena: Allocator, win: vaxis.Window, selection: Selection, bounds: Bounds) Allocator.Error!void {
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
                    drawn.style.reverse = true;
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
            while (at < source.len and std.ascii.isWhitespace(source[at]) and !std.mem.startsWith(u8, source[at..], grapheme)) at += 1;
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
const Fixture = @import("testing.zig").Fixture;
const view_text = @import("text.zig");

/// Draws `widget` into a screen of `rows` by `cols` and keeps the frame.
const Drawn = struct {
    fixture: Fixture,
    frame: Frame,

    fn init(self: *Drawn, arena: Allocator, widget: vxfw.Widget, rows: u16, cols: u16) !void {
        vxfw.DrawContext.init(.wcwidth);
        try self.fixture.init(rows, cols);
        const surface = try widget.draw(.{ .arena = arena, .min = .{}, .max = .{ .width = cols, .height = rows }, .cell_size = .{} });
        surface.render(self.fixture.win, widget);
        self.frame = try .init(arena, &.{.{ .surface = surface }});
    }

    fn deinit(self: *Drawn) void {
        self.fixture.deinit();
    }
};

fn textRegion(arena: Allocator, source: []const u8) !vxfw.Widget {
    return region(arena, source, try view_text.text(arena, try arena.dupe(vaxis.Segment, &.{.{ .text = source }}), .{}, true));
}

test "a selection inside one region copies its text as it was before it wrapped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try textRegion(arena, "the quick brown fox jumps\nover"), 4, 10);
    defer drawn.deinit();

    // "the quick" / "brown fox" / "jumps" / "over"
    try testing.expectEqualStrings("quick brown fox jumps\nov", try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 4 }, .head = .{ .row = 3, .col = 1 } }));
    // Backwards gives the same text.
    try testing.expectEqualStrings("quick brown", try drawn.frame.text(arena, .{ .anchor = .{ .row = 1, .col = 4 }, .head = .{ .row = 0, .col = 4 } }));
    // Past the end of a row takes the rest of the row.
    try testing.expectEqualStrings("fox jumps", try drawn.frame.text(arena, .{ .anchor = .{ .row = 1, .col = 6 }, .head = .{ .row = 2, .col = 9 } }));
}

test "a word runs between whitespace, also where it wraps, and the whole region is all of its text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try textRegion(arena, "the quick brown fox jumps\nover abcdefghijkl"), 5, 10);
    defer drawn.deinit();

    // "the quick" / "brown fox" / "jumps" / "over abcde" / "fghijkl"
    try testing.expectEqualStrings("brown", try drawn.frame.text(arena, (try drawn.frame.word(arena, .{ .row = 1, .col = 2 })).?));
    try testing.expectEqualStrings("abcdefghijkl", try drawn.frame.text(arena, (try drawn.frame.word(arena, .{ .row = 4, .col = 0 })).?));
    try testing.expect(try drawn.frame.word(arena, .{ .row = 0, .col = 3 }) == null);
    try testing.expectEqualStrings("the quick brown fox jumps\nover abcdefghijkl", try drawn.frame.text(arena, drawn.frame.whole(.{ .row = 2, .col = 1 }).?));
}

test "a selection across regions takes each one in order, a line each, and not what is between them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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

    try testing.expectEqualStrings("two\nthree", try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 6 }, .head = .{ .row = 1, .col = 6 } }));
    // From a mark, the selection starts with the region beside it.
    try testing.expectEqualStrings("one two\nthree four", try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 1, .col = 19 } }));
}

test "a selection inside one of two regions side by side stays in it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pair = try arena.create(Pair);
    pair.* = .{ .left = try textRegion(arena, "aaa bbb"), .right = try textRegion(arena, "zzz") };
    var drawn: Drawn = undefined;
    try drawn.init(arena, pair.widget(), 2, 8);
    defer drawn.deinit();

    // "aaa" / "bbb" in the left four columns, "zzz" in the right four.
    try testing.expectEqualStrings("aaa bbb", try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 1, .col = 2 } }));
}

test "a line number marked as a gutter indents the rows that wrap and a selection leaves it out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const block: @import("../../ui/content.zig").Block = try .init(arena, &.{
        .{ .text = "1\u{2502} ", .style = .{ .gutter = true } },
        .{ .text = "aaa bbb\n" },
        .{ .text = "2\u{2502} ", .style = .{ .gutter = true } },
        .{ .text = "ccc" },
    });
    var drawn: Drawn = undefined;
    try drawn.init(arena, (try view_text.layout(arena, block, &@import("theme.zig").default)).?, 3, 6);
    defer drawn.deinit();

    try testing.expectEqualStrings("1\u{2502} aaa", try drawn.fixture.row(0, arena));
    try testing.expectEqualStrings("   bbb", try drawn.fixture.row(1, arena));
    try testing.expectEqualStrings("2\u{2502} ccc", try drawn.fixture.row(2, arena));
    try testing.expectEqualStrings("aaa bbb\nccc", try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 2, .col = 5 } }));
}

fn tableWidget(arena: Allocator, text: []const u8) !vxfw.Widget {
    const view_markdown = @import("markdown.zig");
    const blocks = try @import("../markdown.zig").parse(arena, text);
    return view_markdown.widget(arena, blocks, &@import("theme.zig").default, .{}, .join);
}

test "a cell of a table that fits is a region of its own" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try tableWidget(arena, "| name | size |\n| --- | ---: |\n| a.zig | 12 |"), 3, 20);
    defer drawn.deinit();

    // "a.zig │   12"
    try testing.expectEqualStrings("a.zig", try drawn.frame.text(arena, .{ .anchor = .{ .row = 2, .col = 0 }, .head = .{ .row = 2, .col = 4 } }));
    try testing.expectEqualStrings("a.zig\n12", try drawn.frame.text(arena, .{ .anchor = .{ .row = 2, .col = 0 }, .head = .{ .row = 2, .col = 12 } }));
}

test "a cell of a table that does not fit wraps after its head and copies as one line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try tableWidget(arena, "| name | size |\n| --- | --- |\n| a long name | 12 |"), 4, 11);
    defer drawn.deinit();

    try testing.expectEqualStrings("name: a", std.mem.trimEnd(u8, try drawn.fixture.row(0, arena), " "));
    try testing.expectEqualStrings("      long", std.mem.trimEnd(u8, try drawn.fixture.row(1, arena), " "));
    try testing.expectEqualStrings("a long name", try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 6 }, .head = .{ .row = 2, .col = 10 } }));
}

test "a selection takes only the rows of a clipped surface that show" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inner = try arena.create(view_text.Column);
    inner.* = .{ .children = try arena.dupe(vxfw.Widget, &.{ try textRegion(arena, "x"), try textRegion(arena, "a\nb\nc\nd") }) };
    const clipped = try arena.create(Clipped);
    clipped.* = .{ .child = inner.widget(), .rows = 2, .offset = 2 };
    const column = try arena.create(view_text.Column);
    column.* = .{ .children = try arena.dupe(vxfw.Widget, &.{ clipped.widget(), try textRegion(arena, "after") }) };
    var drawn: Drawn = undefined;
    try drawn.init(arena, column.widget(), 3, 10);
    defer drawn.deinit();

    // "b" and "c" show, then "after".
    try testing.expectEqualStrings("b\nc", try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 1, .col = 9 } }));
    try testing.expectEqualStrings("b\nc\nafter", try drawn.frame.text(arena, .{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 2, .col = 9 } }));
    try testing.expectEqualDeep(Selection{ .anchor = .{ .row = 0, .col = 0 }, .head = .{ .row = 1, .col = 9 } }, drawn.frame.whole(.{ .row = 1, .col = 0 }).?);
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try textRegion(arena, "abc def"), 1, 10);
    defer drawn.deinit();

    try drawn.frame.highlight(arena, drawn.fixture.win, .{ .anchor = .{ .row = 0, .col = 1 }, .head = .{ .row = 0, .col = 4 } }, .{ .rows = 1, .cols = 10 });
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
        const half_ctx = ctx.withConstraints(.{ .width = half, .height = 0 }, .{ .width = half, .height = ctx.max.height });
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = try self.left.draw(half_ctx) },
            .{ .origin = .{ .row = 0, .col = half }, .surface = try self.right.draw(half_ctx) },
        });
        return .{ .size = .{ .width = ctx.max.width.?, .height = 2 }, .widget = self.widget(), .buffer = &.{}, .children = children };
    }
};

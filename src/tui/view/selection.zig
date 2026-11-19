//! Selecting text in the transcript with the mouse. Text is drawn in
//! regions, and a region keeps the text it shows from before it wrapped. A
//! selection copies that text, so wrapped rows join as they were, and what
//! is drawn outside any region (marks, gutters, borders) is never copied.

const std = @import("std");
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
    row: u16,
    col: u16,

    fn before(a: Point, b: Point) bool {
        return a.row < b.row or (a.row == b.row and a.col < b.col);
    }
};

/// The rows and columns where a selection can be.
pub const Bounds = struct {
    rows: u16,
    cols: u16,
};

pub const Selection = struct {
    /// Where the drag started, and where it is now.
    anchor: Point,
    head: Point,
};

/// One drawn cell of a region and the bytes of the source that it shows.
const Cell = struct {
    col: u16,
    width: u16,
    start: usize,
    end: usize,
};

/// A region on the screen, with the bytes of its source under each cell.
const Mapped = struct {
    source: []const u8,
    /// The rows of the region that are within the bounds, and the first.
    top: u16,
    rows: []const []const Cell,
    left: u16,
    right: u16,

    fn bottom(self: Mapped) u16 {
        return self.top + @as(u16, @intCast(self.rows.len)) - 1;
    }

    fn contains(self: Mapped, point: Point) bool {
        return point.row >= self.top and point.row <= self.bottom() and point.col >= self.left and point.col < self.right;
    }

    fn first(self: Mapped) usize {
        for (self.rows) |cells| if (cells.len > 0) return cells[0].start;
        return 0;
    }

    fn last(self: Mapped) usize {
        var index = self.rows.len;
        while (index > 0) {
            index -= 1;
            const cells = self.rows[index];
            if (cells.len > 0) return cells[cells.len - 1].end;
        }
        return 0;
    }

    /// Where a selection that starts at `point` starts in the source.
    fn startAt(self: Mapped, point: Point) usize {
        const at = point.row - self.top;
        for (self.rows[at]) |cell| {
            if (cell.col + cell.width > point.col) return cell.start;
        }
        // Past the text of the row: the selection starts with the next row.
        for (self.rows[at + 1 ..]) |cells| if (cells.len > 0) return cells[0].start;
        return self.last();
    }

    /// Where a selection that ends at `point` ends in the source.
    fn endAt(self: Mapped, point: Point) usize {
        const at = point.row - self.top;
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

/// What a frame shows that a selection can take.
pub const Frame = struct {
    regions: []const Mapped,

    /// The regions of `surface` as `win` shows them, within `bounds`.
    pub fn init(arena: Allocator, surface: vxfw.Surface, win: vaxis.Window, bounds: Bounds) Allocator.Error!Frame {
        var regions: std.ArrayList(Mapped) = .empty;
        try collect(arena, surface, 0, 0, win, bounds, &regions);
        std.mem.sort(Mapped, regions.items, {}, struct {
            fn lessThan(_: void, a: Mapped, b: Mapped) bool {
                return Point.before(.{ .row = a.top, .col = a.left }, .{ .row = b.top, .col = b.left });
            }
        }.lessThan);
        return .{ .regions = regions.items };
    }

    /// The text that `selection` takes: the parts of each region in order,
    /// one region to a line.
    pub fn text(self: Frame, arena: Allocator, selection: Selection) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (try self.parts(arena, selection), 0..) |part, index| {
            if (index > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, self.regions[part.region].source[part.start..part.end]);
        }
        return out.items;
    }

    /// Shows the cells that `selection` takes in reverse.
    pub fn highlight(self: Frame, arena: Allocator, win: vaxis.Window, selection: Selection) Allocator.Error!void {
        for (try self.parts(arena, selection)) |part| {
            const mapped = self.regions[part.region];
            for (mapped.rows, mapped.top..) |cells, row| for (cells) |cell| {
                const inside = if (cell.end > cell.start)
                    cell.start >= part.start and cell.end <= part.end
                else
                    cell.start >= part.start and cell.start < part.end;
                if (!inside) continue;
                var drawn = win.readCell(cell.col, @intCast(row)) orelse continue;
                drawn.style.reverse = true;
                win.writeCell(cell.col, @intCast(row), drawn);
            };
        }
    }

    fn parts(self: Frame, arena: Allocator, selection: Selection) Allocator.Error![]const Part {
        const forward = !Point.before(selection.head, selection.anchor);
        const start = if (forward) selection.anchor else selection.head;
        const end = if (forward) selection.head else selection.anchor;
        var out: std.ArrayList(Part) = .empty;
        // A drag that stays inside one region selects only in it.
        for (self.regions, 0..) |mapped, index| {
            if (mapped.contains(selection.anchor) and mapped.contains(selection.head)) {
                const part: Part = .{ .region = index, .start = mapped.startAt(start), .end = mapped.endAt(end) };
                if (part.end > part.start) try out.append(arena, part);
                return out.items;
            }
        }
        for (self.regions, 0..) |mapped, index| {
            if (end.row < mapped.top or start.row > mapped.bottom()) continue;
            const from = if (start.row < mapped.top) mapped.first() else mapped.startAt(start);
            const to = if (end.row > mapped.bottom()) mapped.last() else mapped.endAt(end);
            if (to > from) try out.append(arena, .{ .region = index, .start = from, .end = to });
        }
        return out.items;
    }
};

fn collect(arena: Allocator, surface: vxfw.Surface, row: i32, col: i32, win: vaxis.Window, bounds: Bounds, out: *std.ArrayList(Mapped)) Allocator.Error!void {
    if (surface.widget.drawFn == Region.typeErasedDrawFn) {
        const owner: *const Region = @ptrCast(@alignCast(surface.widget.userdata));
        if (try map(arena, owner.source, row, col, surface.size, win, bounds)) |mapped| try out.append(arena, mapped);
        return;
    }
    for (surface.children) |child| {
        try collect(arena, child.surface, row + child.origin.row, col + child.origin.col, win, bounds, out);
    }
}

/// The cells of a region within `bounds`, each with the bytes of `source`
/// that it shows.
fn map(arena: Allocator, source: []const u8, row: i32, col: i32, size: vxfw.Size, win: vaxis.Window, bounds: Bounds) Allocator.Error!?Mapped {
    const top: i32 = @max(row, 0);
    const bottom: i32 = @min(row + size.height, bounds.rows);
    const left: i32 = @max(col, 0);
    const right: i32 = @min(col + size.width, bounds.cols);
    if (top >= bottom or left >= right) return null;

    const rows = try arena.alloc([]const Cell, @intCast(bottom - top));
    var drawn: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    for (rows, @as(usize, @intCast(top))..) |*cells, screen_row| {
        var list: std.ArrayList(Cell) = .empty;
        var x: u16 = @intCast(left);
        while (x < right) {
            const cell = win.readCell(x, @intCast(screen_row)) orelse break;
            const width: u16 = @max(cell.char.width, 1);
            try list.append(arena, .{ .col = x, .width = width, .start = 0, .end = 0 });
            try drawn.append(arena, cell.char.grapheme);
            x += width;
        }
        // Blank cells at the end of a row are not text.
        while (list.items.len > 0 and blank(drawn.items[drawn.items.len - 1])) {
            _ = list.pop();
            _ = drawn.pop();
        }
        if (screen_row == top and row < 0) {
            // Rows above the screen are not drawn: start where the first drawn row is in the source.
            at = seek(source, drawn.items[drawn.items.len - list.items.len ..]);
        }
        for (list.items, drawn.items[drawn.items.len - list.items.len ..]) |*cell, grapheme| {
            // A wrap leaves out the spaces and the newline where it broke.
            while (at < source.len and std.ascii.isWhitespace(source[at]) and !std.mem.startsWith(u8, source[at..], grapheme)) at += 1;
            cell.start = at;
            if (std.mem.startsWith(u8, source[at..], grapheme)) at += grapheme.len;
            cell.end = at;
        }
        cells.* = list.items;
    }
    return .{ .source = source, .top = @intCast(top), .rows = rows, .left = @intCast(left), .right = @intCast(right) };
}

fn blank(grapheme: []const u8) bool {
    return grapheme.len == 0 or std.mem.eql(u8, grapheme, " ");
}

/// Where the text of `graphemes` starts in `source`, or 0.
fn seek(source: []const u8, graphemes: []const []const u8) usize {
    var buffer: [64]u8 = undefined;
    var len: usize = 0;
    for (graphemes) |grapheme| {
        if (len + grapheme.len > buffer.len) break;
        @memcpy(buffer[len..][0..grapheme.len], grapheme);
        len += grapheme.len;
    }
    if (len == 0) return 0;
    return std.mem.indexOf(u8, source, buffer[0..len]) orelse 0;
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
        self.frame = try .init(arena, surface, self.fixture.win, .{ .rows = rows, .cols = cols });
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

test "the cells of a selection show in reverse" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var drawn: Drawn = undefined;
    try drawn.init(arena, try textRegion(arena, "abc def"), 1, 10);
    defer drawn.deinit();

    try drawn.frame.highlight(arena, drawn.fixture.win, .{ .anchor = .{ .row = 0, .col = 1 }, .head = .{ .row = 0, .col = 4 } });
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

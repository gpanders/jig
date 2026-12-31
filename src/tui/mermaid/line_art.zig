//! Draws the shapes of a Mermaid drawing with box-drawing characters.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const mermaid = @import("../../mermaid/mermaid.zig");
const Drawing = mermaid.Drawing;
const Box = mermaid.drawing.Box;
const Head = mermaid.drawing.Head;
const Line = mermaid.drawing.Line;
const Point = mermaid.drawing.Point;
const Rect = mermaid.drawing.Rect;
const themes = @import("../view/theme.zig");
const Theme = themes.Theme;

/// Draws everything except the texts of `drawn` on `surface`. Skips the parts
/// that are outside the surface.
pub fn draw(
    arena: Allocator,
    surface: *vxfw.Surface,
    drawn: *const Drawing,
    theme: *const Theme,
) Allocator.Error!void {
    for (drawn.containers) |box| drawBox(surface, box, theme);

    const cells = try arena.alloc(Cell, @as(usize, drawn.cols) * drawn.rows);
    @memset(cells, .{});
    const grid: Grid = .{ .cells = cells, .cols = drawn.cols, .rows = drawn.rows };
    for (drawn.lines) |line| {
        if (line.reach > 0) grid.addLoop(line) else grid.addLine(line);
    }
    for (0..@min(drawn.rows, surface.size.height)) |row| {
        for (0..@min(drawn.cols, surface.size.width)) |col| {
            const cell = cells[row * drawn.cols + col];
            const glyph = cell.glyph() orelse continue;
            const under = surface.readCell(col, row).style.bg;
            var style = withColor(theme.decoration, cell.color orelse readableOn(under));
            style.bg = under;
            put(surface, @intCast(col), @intCast(row), glyph, style);
        }
    }

    for (drawn.boxes) |box| drawBox(surface, box, theme);
}

const Side = enum { up, down, left, right };
const Sides = std.EnumSet(Side);

const Cell = struct {
    sides: Sides = .empty,
    stroke: @FieldType(Line, "stroke") = .solid,
    head: Head = .none,
    color: ?mermaid.drawing.Color = null,
    /// The side of the cell that the head points to.
    toward: Side = .down,

    fn glyph(self: Cell) ?[]const u8 {
        if (self.head == .cross) return "✕";
        if (self.head == .circle) return "●";
        if (self.head != .none) return switch (self.toward) {
            .up => "▲",
            .down => "▼",
            .left => "◀",
            .right => "▶",
        };
        const up: u4 = @intFromBool(self.sides.contains(.up));
        const down: u4 = @intFromBool(self.sides.contains(.down));
        const left: u4 = @intFromBool(self.sides.contains(.left));
        const right: u4 = @intFromBool(self.sides.contains(.right));
        return switch (up << 3 | down << 2 | left << 1 | right) {
            0b0000 => null,
            0b1000, 0b0100, 0b1100 => switch (self.stroke) {
                .solid => "│",
                .dashed => "┆",
                .thick => "┃",
            },
            0b0010, 0b0001, 0b0011 => switch (self.stroke) {
                .solid => "─",
                .dashed => "┄",
                .thick => "━",
            },
            0b0101 => "╭",
            0b0110 => "╮",
            0b1001 => "╰",
            0b1010 => "╯",
            0b1101 => "├",
            0b1110 => "┤",
            0b0111 => "┬",
            0b1011 => "┴",
            0b1111 => "┼",
        };
    }
};

/// A position along the axis of a line and one across it.
const Spot = struct { main: i32, cross: i32 };

const Grid = struct {
    cells: []Cell,
    cols: u16,
    rows: u16,

    fn at(self: Grid, axis: mermaid.drawing.Axis, spot: Spot) ?*Cell {
        const row, const col = switch (axis) {
            .vertical => .{ spot.main, spot.cross },
            .horizontal => .{ spot.cross, spot.main },
        };
        if (row < 0 or col < 0 or row >= self.rows or col >= self.cols) return null;
        return &self.cells[@as(usize, @intCast(row)) * self.cols + @as(usize, @intCast(col))];
    }

    fn connect(self: Grid, line: Line, spot: Spot, sides: []const Side) void {
        const cell = self.at(line.axis, spot) orelse return;
        for (sides) |side| cell.sides.insert(side);
        cell.stroke = line.stroke;
        cell.color = line.color;
    }

    fn setHead(self: Grid, line: Line, spot: Spot, head: Head, toward: Side) void {
        if (head == .none) return;
        const cell = self.at(line.axis, spot) orelse return;
        cell.head = head;
        cell.toward = toward;
    }

    fn addLine(self: Grid, line: Line) void {
        const last = line.points.len - 1;
        for (line.points[0..last], line.points[1..], 0..) |a, b, i| {
            const forward = mainOf(line, a) <= mainOf(line, b);
            const low, const high = if (forward) .{ a, b } else .{ b, a };
            const low_is_end = if (forward) i == 0 else i + 1 == last;
            const high_is_end = if (forward) i + 1 == last else i == 0;
            const start = whole(if (low_is_end) @ceil(mainOf(line, low)) else @round(mainOf(line, low)));
            const end = whole(if (high_is_end) @floor(mainOf(line, high)) else @round(mainOf(line, high)));
            self.addSegment(line, start, end, crossOf(line, low), crossOf(line, high));
            if (start >= end) continue;
            const before, const after = sidesOf(line.axis);
            if (i == 0) {
                const spot: Spot = .{ .main = if (forward) start else end - 1, .cross = crossOf(line, a) };
                self.setHead(line, spot, line.start, if (forward) before else after);
            }
            if (i + 1 == last) {
                const spot: Spot = .{ .main = if (forward) end - 1 else start, .cross = crossOf(line, b) };
                self.setHead(line, spot, line.end, if (forward) after else before);
            }
        }
    }

    /// Adds a line through the cells from `start` to before `end`. It moves
    /// from `low` to `high` across the axis in the middle.
    fn addSegment(self: Grid, line: Line, start: i32, end: i32, low: i32, high: i32) void {
        if (start >= end) return;
        const before, const after = sidesOf(line.axis);
        const turn = start + @divFloor(end - start - 1, 2);
        var main = start;
        while (main < end) : (main += 1) {
            if (main == turn and low != high) continue;
            const cross = if (main < turn) low else high;
            self.connect(line, .{ .main = main, .cross = cross }, &.{ before, after });
        }
        if (low == high) return;
        const toward_high: Side, const toward_low: Side = crossSides(line.axis, low < high);
        self.connect(line, .{ .main = turn, .cross = low }, &.{ before, toward_high });
        self.connect(line, .{ .main = turn, .cross = high }, &.{ after, toward_low });
        var cross = @min(low, high) + 1;
        while (cross < @max(low, high)) : (cross += 1) {
            self.connect(line, .{ .main = turn, .cross = cross }, &.{ toward_high, toward_low });
        }
    }

    /// Adds a line that leaves a side of a box and returns to it.
    fn addLoop(self: Grid, line: Line) void {
        const first = line.points[0];
        const last = line.points[line.points.len - 1];
        const from = crossOf(line, first);
        const to = crossOf(line, last);
        if (from == to) return;
        const before, const after = sidesOf(line.axis);
        const start = whole(@ceil(mainOf(line, first)));
        const turn = @max(start + 1, start + whole(@round(line.reach)) - 1);
        const toward_to, const toward_from = crossSides(line.axis, from < to);
        for ([_]i32{ from, to }) |cross| {
            var main = start;
            while (main < turn) : (main += 1) {
                self.connect(line, .{ .main = main, .cross = cross }, &.{ before, after });
            }
        }
        self.connect(line, .{ .main = turn, .cross = from }, &.{ before, toward_to });
        self.connect(line, .{ .main = turn, .cross = to }, &.{ before, toward_from });
        var cross = @min(from, to) + 1;
        while (cross < @max(from, to)) : (cross += 1) {
            self.connect(line, .{ .main = turn, .cross = cross }, &.{ toward_to, toward_from });
        }
        self.setHead(line, .{ .main = start, .cross = from }, line.start, before);
        self.setHead(line, .{ .main = start, .cross = to }, line.end, before);
    }
};

fn mainOf(line: Line, point: Point) f32 {
    return if (line.axis == .vertical) point.y else point.x;
}

fn crossOf(line: Line, point: Point) i32 {
    return whole(@floor(if (line.axis == .vertical) point.x else point.y));
}

fn whole(value: f32) i32 {
    return @intFromFloat(value);
}

fn sidesOf(axis: mermaid.drawing.Axis) [2]Side {
    return if (axis == .vertical) .{ .up, .down } else .{ .left, .right };
}

fn crossSides(axis: mermaid.drawing.Axis, increases: bool) [2]Side {
    return switch (axis) {
        .vertical => if (increases) .{ .right, .left } else .{ .left, .right },
        .horizontal => if (increases) .{ .down, .up } else .{ .up, .down },
    };
}

const Outline = struct {
    corners: [4][]const u8 = .{ "╭", "╮", "╰", "╯" },
    horizontal: []const u8 = "─",
    vertical: []const u8 = "│",
};

fn drawBox(surface: *vxfw.Surface, box: Box, theme: *const Theme) void {
    const under = backgroundAt(surface, box.rect);
    var marker = withColor(theme.roles.get(box.role), box.fill orelse box.stroke);
    marker.bg = under;
    var style = withColor(if (box.role == .normal) theme.border else theme.roles.get(box.role), box.stroke);
    if (box.fill) |color| style.bg = .{ .rgb = color };
    const rect = box.rect;
    switch (box.kind) {
        .cluster => outline(surface, rect, .{}, style),
        .region => {
            var dashed = withColor(style, box.stroke orelse readableOn(under));
            dashed.bg = under;
            outline(surface, rect, .{ .horizontal = "┄", .vertical = "┆" }, dashed);
        },
        .activation => fill(surface, rect, "┃", style),
        .node => |shape| switch (shape) {
            .start => center(surface, rect, "●", marker),
            .stop => center(surface, rect, "◉", marker),
            .choice => center(surface, rect, "◇", marker),
            .bar => fill(
                surface,
                rect,
                if (rect.width >= rect.height) "━" else "┃",
                marker,
            ),
            .note => outline(surface, rect, .{ .corners = .{ "┌", "┐", "└", "┘" } }, style),
            else => outline(surface, rect, .{}, style),
        },
    }
}

fn backgroundAt(surface: *const vxfw.Surface, rect: Rect) vaxis.Color {
    if (rect.col >= surface.size.width or rect.row >= surface.size.height) return .default;
    return surface.readCell(rect.col, rect.row).style.bg;
}

fn readableOn(background: vaxis.Color) ?mermaid.drawing.Color {
    return if (background == .rgb) mermaid.drawing.contrasting(background.rgb) else null;
}

fn center(surface: *vxfw.Surface, rect: Rect, glyph: []const u8, style: vaxis.Style) void {
    put(surface, rect.col + rect.width / 2, rect.row + rect.height / 2, glyph, style);
}

fn fill(surface: *vxfw.Surface, rect: Rect, glyph: []const u8, style: vaxis.Style) void {
    for (rect.row..rect.bottom()) |row| {
        for (rect.col..rect.right()) |col| put(surface, @intCast(col), @intCast(row), glyph, style);
    }
}

/// Draws the border of `rect` and clears its inside.
fn outline(surface: *vxfw.Surface, rect: Rect, glyphs: Outline, style: vaxis.Style) void {
    if (rect.width < 2 or rect.height < 2) return;
    const right = rect.right() - 1;
    const bottom = rect.bottom() - 1;
    for (rect.row..rect.bottom()) |row| {
        for (rect.col..rect.right()) |col| {
            const top_or_bottom = row == rect.row or row == bottom;
            const left_or_right = col == rect.col or col == right;
            const glyph = if (top_or_bottom and left_or_right)
                glyphs.corners[@as(usize, @intFromBool(row == bottom)) * 2 + @intFromBool(col == right)]
            else if (top_or_bottom)
                glyphs.horizontal
            else if (left_or_right)
                glyphs.vertical
            else
                " ";
            put(surface, @intCast(col), @intCast(row), glyph, style);
        }
    }
}

fn put(surface: *vxfw.Surface, col: u16, row: u16, glyph: []const u8, style: vaxis.Style) void {
    if (col >= surface.size.width or row >= surface.size.height) return;
    surface.writeCell(col, row, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = style });
}

fn withColor(style: vaxis.Style, color: ?mermaid.drawing.Color) vaxis.Style {
    var out = style;
    out.bg = .default;
    if (color) |rgb| out.fg = .{ .rgb = rgb };
    return out;
}

fn measureBytes(text: []const u8) u16 {
    return @intCast(text.len);
}

/// Checks the shapes of `source` with its texts drawn on top.
fn expectDrawing(source: []const u8, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const diagram = (try mermaid.parse(arena, source, .{})) orelse return error.TestUnexpectedResult;
    const drawn = try diagram.layout(arena, 60, &measureBytes);
    var surface: vxfw.Surface = try .init(arena, undefined, .{ .width = drawn.cols, .height = drawn.rows });
    try draw(arena, &surface, &drawn, &themes.default);
    for (drawn.texts) |text| {
        for (text.lines, 0..) |line, row| {
            for (0..line.len) |col| {
                put(&surface, @intCast(text.rect.col + col), @intCast(text.rect.row + row), line[col..][0..1], .{});
            }
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (0..drawn.rows) |row| {
        const start = out.items.len;
        for (0..drawn.cols) |col| {
            const glyph = surface.readCell(col, row).char.grapheme;
            try out.appendSlice(arena, if (glyph.len == 0) " " else glyph);
        }
        const kept = std.mem.trimEnd(u8, out.items[start..], " ").len;
        out.shrinkRetainingCapacity(start + kept);
        if (row + 1 < drawn.rows) try out.append(arena, '\n');
    }
    try testing.expectEqualStrings(expected, out.items);
}

test "a flowchart draws boxes, bends, and arrowheads" {
    const source = "flowchart TB\n  A[One] --> B[Two]\n  A -.-> C[Three]\n  C --> B\n" ++
        "  B --> D[Four] & E[Five] & F[Six]";
    try expectDrawing(source,
        \\          ╭───────╮
        \\          │  One  │
        \\          ╰───────╯
        \\             │   ┆
        \\             │   ▼
        \\             │ ╭───────╮
        \\             │ │ Three │
        \\             │ ╰───────╯
        \\             │    │
        \\             ▼    ▼
        \\            ╭───────╮
        \\            │  Two  │
        \\            ╰───────╯
        \\     ╭────────╯ │ ╰────────╮
        \\     ▼          ▼          ▼
        \\ ╭──────╮   ╭──────╮   ╭───────╮
        \\ │ Four │   │ Five │   │  Six  │
        \\ ╰──────╯   ╰──────╯   ╰───────╯
    );
}

test "an edge draws a circle or a cross at its ends" {
    try expectDrawing("flowchart LR\nA o--o B --x C",
        \\ ╭───────╮    ╭───────╮    ╭───────╮
        \\ │   A   │●──●│   B   │───✕│   C   │
        \\ ╰───────╯    ╰───────╯    ╰───────╯
    );
}

test "a state diagram draws markers and loops" {
    try expectDrawing("stateDiagram-v2\n  [*] --> Idle\n  Idle --> Idle: tick\n  Idle --> [*]",
        \\    ●
        \\    │
        \\    ▼
        \\ ╭──────╮
        \\ │ Idle │──╮ tick
        \\ ╰──────╯◀─╯
        \\     │
        \\     ▼
        \\     ◉
    );
}

test "a sequence diagram draws lifelines, messages, and activations" {
    try expectDrawing("sequenceDiagram\n  A->>+B: ask\n  B-->>-A: reply\n  Note over A: done",
        \\ ╭─────╮   ╭─────╮
        \\ │  A  │   │  B  │
        \\ ╰─────╯   ╰─────╯
        \\    ┆   ask   ┆
        \\    ┆────────▶┃
        \\    ┆  reply  ┃
        \\    ┆◀┄┄┄┄┄┄┄┄┃
        \\┌──────┐      ┆
        \\│ done │      ┆
        \\└──────┘      ┆
        \\    ┆         ┆
    );
}

//! A diagram laid out on a grid of character cells. UIs draw it as vectors or
//! as text without knowing the type of the diagram.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Role = @import("../protocol/content.zig").Role;
const graph = @import("graph.zig");
const styles = @import("style.zig");

pub const Color = styles.Color;
pub const contrasting = styles.contrasting;

/// Returns the number of columns that a text takes.
pub const Measure = *const fn (text: []const u8) u16;

/// A position in cells. Whole numbers are the edges between cells.
pub const Point = struct {
    x: f32,
    y: f32,
};

/// The most columns that a curve moves in one row where it passes a point.
pub const slant_max = 4;

pub const Axis = enum {
    horizontal,
    vertical,
};

/// A rectangle in cells.
pub const Rect = struct {
    col: u16 = 0,
    row: u16 = 0,
    width: u16,
    height: u16,

    pub fn right(self: Rect) u16 {
        return self.col + self.width;
    }

    pub fn bottom(self: Rect) u16 {
        return self.row + self.height;
    }

    pub fn overlaps(self: Rect, other: Rect) bool {
        return self.col < other.right() and other.col < self.right() and
            self.row < other.bottom() and other.row < self.bottom();
    }
};

/// The visible outline of a box, inside its rectangle.
pub const Frame = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,
};

pub const Box = struct {
    rect: Rect,
    kind: Kind,
    role: Role = .normal,
    /// The colors that replace the colors of `role`.
    fill: ?Color = null,
    stroke: ?Color = null,

    pub const Kind = union(enum) {
        node: graph.Shape,
        /// A container with a title.
        cluster,
        /// A container without a title.
        region,
        /// The period during which a participant is active.
        activation,
    };

    /// Returns the outline that lines connect to.
    pub fn frame(self: Box) Frame {
        const left: f32 = @floatFromInt(self.rect.col);
        const top: f32 = @floatFromInt(self.rect.row);
        const right: f32 = @floatFromInt(self.rect.right());
        const bottom: f32 = @floatFromInt(self.rect.bottom());
        const inset: Point, const tail: f32 = switch (self.kind) {
            .cluster, .region => .{ .{ .x = 0.2, .y = 0.48 }, 0.42 },
            .activation => .{ .{ .x = (@as(f32, @floatFromInt(self.rect.width)) - 0.8) / 2, .y = 0.4 }, 0.4 },
            .node => |shape| switch (shape) {
                .start, .stop, .choice => .{ .{ .x = 0.7, .y = 0.1 }, 0.1 },
                .bar => if (self.rect.width >= self.rect.height)
                    .{ .{ .x = 0.2, .y = 0.3 }, 0.3 }
                else
                    .{ .{ .x = 0.1, .y = 0.2 }, 0.2 },
                else => .{ .{ .x = 0.28, .y = 0.42 }, 0.42 },
            },
        };
        return .{ .left = left + inset.x, .top = top + inset.y, .right = right - inset.x, .bottom = bottom - tail };
    }
};

/// The shape at the end of a line.
pub const Head = enum {
    none,
    arrow,
    /// An arrowhead without a fill.
    open,
    cross,
    circle,
};

pub const Line = struct {
    /// At least two points. The line leaves and enters each point along `axis`.
    points: []const Point,
    /// The points that a smooth curve passes instead of `points`, if any.
    curve: []const Point = &.{},
    axis: Axis,
    stroke: graph.Stroke = .solid,
    start: Head = .none,
    end: Head = .none,
    /// How far a line from a box to itself extends beyond its two points, or
    /// zero for any other line.
    reach: f32 = 0,
    /// Whether the line is less prominent than the others.
    faint: bool = false,
    color: ?Color = null,
};

pub const Tone = union(enum) {
    heading,
    strong: Role,
    plain: Role,
};

pub const Text = struct {
    rect: Rect,
    /// The lines as shown, wrapped to the rectangle.
    lines: []const []const u8,
    /// The text to copy, without the breaks that wrapping added.
    source: []const u8,
    /// The part of a column that moves the text to the middle of its box. A UI
    /// that draws in cells ignores it.
    offset: f32 = 0,
    first: Tone,
    rest: Tone = .{ .plain = .normal },
    /// Replaces the colors of `first` and `rest`.
    color: ?Color = null,
    backing: Backing = .none,
    link: ?Link = null,

    pub const Link = struct {
        url: []const u8,
        /// The box that opens the URL.
        rect: Rect,
    };

    pub const Backing = enum {
        none,
        /// Hides the lines behind the text.
        mask,
        /// Hides the lines behind the text and has an outline.
        pill,
    };
};

pub const Drawing = struct {
    cols: u16,
    rows: u16,
    /// The boxes behind the lines.
    containers: []const Box = &.{},
    lines: []const Line = &.{},
    /// The boxes in front of the lines.
    boxes: []const Box = &.{},
    /// No two texts overlap.
    texts: []const Text = &.{},

    /// Fails when a part is outside the drawing or two texts overlap.
    pub fn check(self: *const Drawing) error{InvalidDrawing}!void {
        const all: Rect = .{ .width = self.cols, .height = self.rows };
        for ([_][]const Box{ self.containers, self.boxes }) |boxes| {
            for (boxes) |box| try contains(all, box.rect);
        }
        for (self.texts, 0..) |text, i| {
            try contains(all, text.rect);
            if (text.lines.len != text.rect.height) return error.InvalidDrawing;
            for (self.texts[i + 1 ..]) |other| {
                if (text.rect.overlaps(other.rect)) return error.InvalidDrawing;
            }
        }
        for (self.lines) |line| {
            if (line.points.len < 2) return error.InvalidDrawing;
            for ([_][]const Point{ line.points, line.curve }) |points| for (points) |point| {
                if (point.x < 0 or point.x > @as(f32, @floatFromInt(self.cols))) return error.InvalidDrawing;
                if (point.y < 0 or point.y > @as(f32, @floatFromInt(self.rows))) return error.InvalidDrawing;
            };
        }
    }

    fn contains(all: Rect, rect: Rect) error{InvalidDrawing}!void {
        if (rect.right() > all.width or rect.bottom() > all.height) return error.InvalidDrawing;
    }
};

/// Wraps `lines` at spaces to at most `cols` columns. Breaks a word that is
/// wider than that. Returns at least one line and at most `rows` lines. The
/// last line ends with an ellipsis when text is missing.
pub fn wrap(
    arena: Allocator,
    lines: []const []const u8,
    cols: u16,
    rows: u16,
    measure: Measure,
) Allocator.Error![]const []const u8 {
    assert(cols > 0);
    assert(rows > 0);
    var out: std.ArrayList([]const u8) = .empty;
    for (lines) |line| {
        if (measure(line) <= cols) {
            try out.append(arena, line);
        } else {
            try wrapLine(arena, &out, line, cols, measure);
        }
    }
    if (out.items.len == 0) try out.append(arena, "");
    if (out.items.len > rows) {
        out.shrinkRetainingCapacity(rows);
        const last = &out.items[rows - 1];
        const start = last.*[0..fitting(last.*, cols - 1, measure)];
        const kept = if (measure(start) < cols) start else "";
        last.* = try std.mem.concat(arena, u8, &.{ kept, "\u{2026}" });
    }
    return out.items;
}

fn wrapLine(
    arena: Allocator,
    out: *std.ArrayList([]const u8),
    line: []const u8,
    cols: u16,
    measure: Measure,
) Allocator.Error!void {
    var row: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    while (words.next()) |word| {
        if (row.items.len > 0 and measure(row.items) +| 1 +| measure(word) <= cols) {
            try row.append(arena, ' ');
            try row.appendSlice(arena, word);
            continue;
        }
        if (row.items.len > 0) try out.append(arena, try row.toOwnedSlice(arena));
        var rest = word;
        while (measure(rest) > cols) {
            const len = fitting(rest, cols, measure);
            if (len == rest.len) break;
            try out.append(arena, rest[0..len]);
            rest = rest[len..];
        }
        try row.appendSlice(arena, rest);
    }
    if (row.items.len > 0) try out.append(arena, row.items);
}

/// Returns the length of the longest start of `word` that fits in `cols`
/// columns, or of its first character when none fits.
fn fitting(word: []const u8, cols: u16, measure: Measure) usize {
    var end: usize = 0;
    while (end < word.len) {
        var next = end + 1;
        while (next < word.len and word[next] & 0xc0 == 0x80) next += 1;
        if (end > 0 and measure(word[0..next]) > cols) break;
        end = next;
    }
    return end;
}

pub fn widest(lines: []const []const u8, measure: Measure) u16 {
    var width: u16 = 0;
    for (lines) |line| width = @max(width, measure(line));
    return width;
}

const testing = std.testing;

fn measureBytes(text: []const u8) u16 {
    return @intCast(text.len);
}

fn measureCharacters(text: []const u8) u16 {
    return @intCast(std.unicode.utf8CountCodepoints(text) catch text.len);
}

test "wrap breaks at spaces and inside long words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const wrapped = try wrap(arena.allocator(), &.{ "one two three", "abcdefgh ij", "ok" }, 6, 9, &measureBytes);
    try testing.expectEqualDeep(&[_][]const u8{ "one", "two", "three", "abcdef", "gh ij", "ok" }, wrapped);
}

test "wrap ends with an ellipsis when it drops lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const wrapped = try wrap(arena.allocator(), &.{"one two three"}, 5, 2, &measureBytes);
    try testing.expectEqualDeep(&[_][]const u8{ "one", "two\u{2026}" }, wrapped);
}

test "wrapped text with an ellipsis fits its columns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (1..6) |cols| {
        const lines = try wrap(arena.allocator(), &.{"some long text"}, @intCast(cols), 1, &measureCharacters);
        try testing.expectEqual(1, lines.len);
        try testing.expect(measureCharacters(lines[0]) <= cols);
        try testing.expectStringEndsWith(lines[0], "\u{2026}");
    }
}

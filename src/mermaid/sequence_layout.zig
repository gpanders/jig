//! Lays out a sequence diagram: participants in columns, events in rows.

const std = @import("std");
const Allocator = std.mem.Allocator;

const drawing = @import("drawing.zig");
const Box = drawing.Box;
const Line = drawing.Line;
const Point = drawing.Point;
const Text = drawing.Text;
const lex = @import("lex.zig");
const sequence = @import("sequence.zig");

const cols_min: u16 = 20;
const participant_gap: i32 = 3;
const box_pad: i32 = 2;
/// The columns that a message to its sender extends to the right.
const loop_cols: i32 = 5;

/// Lays out `value` to fit in `max_cols` columns. A diagram that cannot fit is wider.
pub fn compute(
    arena: Allocator,
    value: *const sequence.Sequence,
    max_cols: u16,
    measure: drawing.Measure,
) Allocator.Error!drawing.Drawing {
    const cols = @max(cols_min, max_cols);
    var best: ?drawing.Drawing = null;
    for ([_]u16{ 40, 28, 20, 14, 10, 6 }) |text_cols| {
        var layout: Layout = .{ .arena = arena, .sequence = value, .measure = measure, .text_cols = text_cols };
        const result = try layout.run();
        if (result.cols <= cols) return result;
        if (best) |narrowest| if (narrowest.cols <= result.cols) continue;
        best = result;
    }
    return best orelse unreachable;
}

const Column = struct {
    lines: []const []const u8,
    width: i32,
    /// The column of the lifeline.
    center: i32 = 0,
    /// The rows where the current activations start.
    active: std.ArrayList(i32) = .empty,

    /// Returns the horizontal coordinate of the participant's center line.
    fn axis(self: Column) f32 {
        return @as(f32, @floatFromInt(self.center)) + if (@mod(self.width, 2) == 0) @as(f32, 0.0) else 0.5;
    }
};

/// The columns that some content covers, from `left` up to `right`.
const Extent = struct {
    left: i32 = std.math.maxInt(i32),
    right: i32 = std.math.minInt(i32),

    fn add(self: *Extent, left: i32, right: i32) void {
        self.left = @min(self.left, left);
        self.right = @max(self.right, right);
    }
};

/// A rectangle whose column can be negative until the drawing is complete.
const Area = struct {
    col: i32,
    row: i32,
    width: i32,
    height: i32,
};

const Shape = struct {
    area: Area,
    kind: Box.Kind,
};

const Label = struct {
    area: Area,
    lines: []const []const u8,
    source: []const u8,
    first: drawing.Tone,
    rest: drawing.Tone = .{ .plain = .normal },
    backing: Text.Backing = .none,
};

const Open = struct {
    /// The index of the frame in `containers`.
    container: usize,
    extent: Extent = .{},
    title: i32 = 0,
    /// The first of the labels in `Layout.pending` that belong to the frame.
    pending: usize,
};

const Layout = struct {
    arena: Allocator,
    sequence: *const sequence.Sequence,
    measure: drawing.Measure,
    text_cols: u16,
    columns: []Column = &.{},
    row: i32 = 0,
    extent: Extent = .{},
    containers: std.ArrayList(Shape) = .empty,
    boxes: std.ArrayList(Shape) = .empty,
    lines: std.ArrayList(Line) = .empty,
    labels: std.ArrayList(Label) = .empty,
    open: std.ArrayList(Open) = .empty,
    /// The section titles whose column depends on the width of their frame.
    pending: std.ArrayList(Label) = .empty,

    fn run(self: *Layout) Allocator.Error!drawing.Drawing {
        const arena = self.arena;
        try self.placeColumns();
        const boxed = self.sequence.boxes.len > 0;
        if (self.sequence.title.len > 0) self.row = 2;
        const top = self.row;
        if (boxed) self.row += 3;

        var header_rows: i32 = 0;
        for (self.columns) |column| header_rows = @max(header_rows, @as(i32, @intCast(column.lines.len)) + 2);
        for (self.columns, self.sequence.participants) |column, participant| {
            const area: Area = .{
                .col = column.center - @divFloor(column.width, 2),
                .row = self.row,
                .width = column.width,
                .height = header_rows,
            };
            try self.addBox(area, .{ .node = if (participant.actor) .stadium else .rect });
            const rows: i32 = @intCast(column.lines.len);
            const text_width = drawing.widest(column.lines, self.measure);
            try self.labels.append(arena, .{
                .area = .{
                    .col = area.col + @divFloor(column.width - text_width, 2),
                    .row = self.row + @divFloor(header_rows - rows, 2),
                    .width = @max(1, text_width),
                    .height = rows,
                },
                .lines = column.lines,
                .source = try std.mem.join(arena, "\n", participant.lines),
                .first = .{ .strong = .normal },
            });
        }
        self.row += header_rows;
        const life_start = self.row;
        for (self.sequence.events) |event| try self.addEvent(event);
        self.row += 1;
        for (self.columns) |*column| {
            while (column.active.items.len > 0) try self.deactivate(column);
        }
        try self.addLifelines(life_start);
        if (boxed) try self.addParticipantBoxes(top);
        return self.finish();
    }

    fn wrap(self: *Layout, lines: []const []const u8) Allocator.Error![]const []const u8 {
        return drawing.wrap(self.arena, lines, self.text_cols, 8, self.measure);
    }

    /// Places each participant as far to the left as the texts between it and
    /// the participants before it allow.
    fn placeColumns(self: *Layout) Allocator.Error!void {
        const arena = self.arena;
        const participants = self.sequence.participants;
        self.columns = try arena.alloc(Column, participants.len);
        for (participants, self.columns) |participant, *column| {
            const lines = try drawing.wrap(arena, participant.lines, @min(self.text_cols, 24), 8, self.measure);
            const widest = drawing.widest(lines, self.measure);
            column.* = .{ .lines = lines, .width = widest + 4 + std.mem.alignForward(u16, 3 -| widest, 2) };
        }
        const count = participants.len;
        const needed = try arena.alloc(i32, count * count);
        @memset(needed, 0);
        for (1..count) |i| {
            const boxed = for (self.sequence.boxes) |box| {
                if (box.first == i or box.last == i - 1) break true;
            } else false;
            needed[(i - 1) * count + i] = @divFloor(self.columns[i - 1].width + 1, 2) +
                @divFloor(self.columns[i].width, 2) + participant_gap + if (boxed) 2 * box_pad else 0;
        }
        for (self.sequence.events) |event| try self.reserve(event, needed);
        for (self.columns[1..], 1..) |*column, i| {
            for (self.columns[0..i], 0..) |before, j| {
                const distance = needed[j * count + i];
                if (distance > 0) column.center = @max(column.center, before.center + distance);
            }
        }
    }

    /// Stores the distance that `event` needs between two participants.
    fn reserve(self: *Layout, event: sequence.Event, needed: []i32) Allocator.Error!void {
        const count = self.columns.len;
        switch (event) {
            .message => |message| {
                const low = @min(message.from, message.to);
                const high = @max(message.from, message.to);
                const width: i32 = drawing.widest(try self.wrap(message.lines), self.measure);
                if (low != high) {
                    const slot = &needed[low * count + high];
                    slot.* = @max(slot.*, width + 4);
                } else if (low + 1 < count) {
                    const slot = &needed[low * count + low + 1];
                    slot.* = @max(slot.*, @max(width + 1, loop_cols) + 4);
                }
            },
            .note => |note| {
                const width = @as(i32, drawing.widest(try self.wrap(note.lines), self.measure)) + 4;
                const low, const high, const distance = switch (note.place) {
                    .right => .{ note.last, note.last + 1, width + 3 },
                    .left => .{ note.first -| 1, note.first, width + 3 },
                    .over => if (note.first == note.last)
                        .{ note.last, note.last + 1, @divFloor(width, 2) + 3 }
                    else
                        .{ note.first, note.last, width - 4 },
                };
                if (high >= count or low == high) return;
                const slot = &needed[low * count + high];
                slot.* = @max(slot.*, distance);
            },
            .activate, .deactivate, .open, .divide, .close => {},
        }
    }

    fn addEvent(self: *Layout, event: sequence.Event) Allocator.Error!void {
        switch (event) {
            .message => |message| try self.addMessage(message),
            .note => |note| try self.addNote(note),
            .activate => |index| try self.columns[index].active.append(self.arena, self.row - 1),
            .deactivate => |index| try self.deactivate(&self.columns[index]),
            .open => |section| {
                try self.open.append(self.arena, .{
                    .container = self.containers.items.len,
                    .pending = self.pending.items.len,
                });
                try self.containers.append(self.arena, .{
                    .area = .{ .col = 0, .row = self.row, .width = 0, .height = 0 },
                    .kind = .region,
                });
                self.row += 1;
                if (section.keyword.len > 0) try self.addSection(section);
            },
            .divide => |section| try self.addSection(section),
            .close => try self.closeFrame(),
        }
    }

    fn addMessage(self: *Layout, message: sequence.Message) Allocator.Error!void {
        const lines = if (message.lines.len > 0) try self.wrap(message.lines) else &.{};
        const width: i32 = drawing.widest(lines, self.measure);
        const from = &self.columns[message.from];
        const to = &self.columns[message.to];
        const looped = message.from == message.to;
        const low = @min(from.center, to.center);
        const high = @max(from.center, to.center);
        const col = if (looped) low + 2 else low + 1 + @divFloor(high - low - width, 2);
        if (lines.len == 0) self.row += 1;
        if (lines.len > 0) try self.labels.append(self.arena, .{
            .area = .{ .col = col, .row = self.row, .width = @max(1, width), .height = @intCast(lines.len) },
            .lines = lines,
            .source = try std.mem.join(self.arena, "\n", message.lines),
            .first = .{ .plain = .normal },
            .rest = .{ .plain = .normal },
            .backing = .mask,
        });
        self.row += @intCast(lines.len);
        self.cover(@min(low, col) - 1, @max(high + 1, @max(col + width, if (looped) low + loop_cols + 2 else 0)) + 1);

        const y = @as(f32, @floatFromInt(self.row)) + 0.5;
        const right = message.to > message.from;
        const points: [2]Point = if (looped)
            .{ .{ .x = edgeOf(from, .right), .y = y }, .{ .x = edgeOf(from, .right), .y = y + 1 } }
        else
            .{
                .{ .x = edgeOf(from, if (right) .right else .left), .y = y },
                .{ .x = edgeOf(to, if (right) .left else .right), .y = y },
            };
        try self.lines.append(self.arena, .{
            .points = try self.arena.dupe(Point, &points),
            .axis = .horizontal,
            .stroke = if (message.dashed) .dashed else .solid,
            .start = if (message.both) .arrow else .none,
            .end = message.head,
            .reach = if (looped) @floatFromInt(loop_cols - 1) else 0,
        });
        self.row += if (looped) 2 else 1;
    }

    /// Returns where a message meets the lifeline or the activation of `column`.
    fn edgeOf(column: *const Column, side: enum { left, right }) f32 {
        const center = column.axis();
        const half: f32 = if (column.active.items.len > 0) 0.45 else 0.1;
        return if (side == .right) center + half else center - half;
    }

    fn addNote(self: *Layout, note: sequence.Note) Allocator.Error!void {
        const lines = try self.wrap(note.lines);
        const first = self.columns[note.first].center;
        const last = self.columns[note.last].center;
        var width = @as(i32, drawing.widest(lines, self.measure)) + 4;
        if (note.place == .over and note.first != note.last) width = @max(width, last - first + 5);
        const area: Area = .{
            .col = switch (note.place) {
                .left => first - 1 - width,
                .right => last + 2,
                .over => @divFloor(first + last + 1 - width, 2),
            },
            .row = self.row,
            .width = width,
            .height = @as(i32, @intCast(lines.len)) + 2,
        };
        try self.addBox(area, .{ .node = .note });
        self.cover(@min(area.col, first), @max(area.col + width, last + 1));
        try self.labels.append(self.arena, .{
            .area = .{ .col = area.col + 2, .row = area.row + 1, .width = width - 4, .height = area.height - 2 },
            .lines = lines,
            .source = try std.mem.join(self.arena, "\n", note.lines),
            .first = .{ .plain = .normal },
            .rest = .{ .plain = .normal },
        });
        self.row += area.height;
    }

    fn deactivate(self: *Layout, column: *Column) Allocator.Error!void {
        const start = column.active.pop() orelse return;
        const nested: i32 = @intCast(@min(column.active.items.len, 1));
        const even = @mod(column.width, 2) == 0;
        const area: Area = .{
            .col = column.center - @as(i32, if (even) 1 else 0) + nested,
            .row = start,
            .width = if (even) 2 else 1,
            .height = @max(1, self.row - start),
        };
        try self.addBox(area, .activation);
        self.cover(area.col, area.col + area.width);
    }

    fn addSection(self: *Layout, section: sequence.Section) Allocator.Error!void {
        const open = &self.open.items[self.open.items.len - 1];
        const text = if (section.text.len == 0)
            section.keyword
        else
            try std.mem.concat(self.arena, u8, &.{ section.keyword, " ", section.text });
        const lines = try drawing.wrap(self.arena, &.{text}, @max(12, self.text_cols), 4, self.measure);
        const width: i32 = drawing.widest(lines, self.measure);
        open.title = @max(open.title, width);
        try self.pending.append(self.arena, .{
            .area = .{ .col = 0, .row = self.row, .width = @max(1, width), .height = @intCast(lines.len) },
            .lines = lines,
            .source = text,
            .first = .{ .strong = .accent },
            .rest = .{ .strong = .accent },
            .backing = .mask,
        });
        self.row += @intCast(lines.len);
    }

    fn closeFrame(self: *Layout) Allocator.Error!void {
        var open = self.open.pop() orelse return;
        if (open.extent.left > open.extent.right) {
            open.extent.add(self.columns[0].center, self.columns[0].center + 1);
        }
        const left = open.extent.left - 2;
        const right = @max(open.extent.right + 2, left + open.title + 4);
        const area = &self.containers.items[open.container].area;
        area.* = .{ .col = left, .row = area.row, .width = right - left, .height = self.row + 1 - area.row };
        for (self.pending.items[open.pending..], 0..) |label, i| {
            var placed = label;
            placed.area.col = left + 2;
            try self.labels.append(self.arena, placed);
            if (i == 0) continue;
            const y = @as(f32, @floatFromInt(label.area.row)) + 0.5;
            const start: f32 = @floatFromInt(left);
            const end: f32 = @floatFromInt(right);
            try self.lines.append(self.arena, .{
                .points = try self.arena.dupe(Point, &.{ .{ .x = start + 1, .y = y }, .{ .x = end - 1, .y = y } }),
                .axis = .horizontal,
                .stroke = .dashed,
                .faint = true,
            });
        }
        self.pending.shrinkRetainingCapacity(open.pending);
        self.cover(left, right);
        self.row += 1;
    }

    /// Extends the innermost open frame, or the drawing, to the given columns.
    fn cover(self: *Layout, left: i32, right: i32) void {
        const last = self.open.items.len;
        const extent = if (last > 0) &self.open.items[last - 1].extent else &self.extent;
        extent.add(left, right);
    }

    fn addBox(self: *Layout, area: Area, kind: Box.Kind) Allocator.Error!void {
        try self.boxes.append(self.arena, .{ .area = area, .kind = kind });
        self.extent.add(area.col, area.col + area.width);
    }

    /// Adds the lifelines before the other lines, so that messages are in front.
    fn addLifelines(self: *Layout, start: i32) Allocator.Error!void {
        const lifelines = try self.lines.addManyAt(self.arena, 0, self.columns.len);
        for (lifelines, self.columns) |*line, column| {
            const x = column.axis();
            line.* = .{
                .points = try self.arena.dupe(Point, &.{
                    .{ .x = x, .y = @as(f32, @floatFromInt(start)) - 0.42 },
                    .{ .x = x, .y = @floatFromInt(self.row) },
                }),
                .axis = .vertical,
                .stroke = .dashed,
                .faint = true,
            };
        }
    }

    fn addParticipantBoxes(self: *Layout, top: i32) Allocator.Error!void {
        self.row += 1;
        for (self.sequence.boxes, 0..) |box, i| {
            const first = self.columns[box.first];
            const last = self.columns[box.last];
            const left = first.center - @divFloor(first.width, 2) - box_pad;
            const right = last.center + @divFloor(last.width + 1, 2) + box_pad;
            const area: Area = .{ .col = left, .row = top, .width = right - left, .height = self.row - top };
            const kind: Box.Kind = if (box.title.len > 0) .cluster else .region;
            try self.containers.insert(self.arena, i, .{ .area = area, .kind = kind });
            self.extent.add(left, right);
            if (box.title.len == 0) continue;
            const lines = try drawing.wrap(self.arena, &.{box.title}, @intCast(area.width - 4), 1, self.measure);
            try self.labels.append(self.arena, .{
                .area = .{
                    .col = left + 2,
                    .row = top + 1,
                    .width = @max(1, drawing.widest(lines, self.measure)),
                    .height = 1,
                },
                .lines = lines,
                .source = box.title,
                .first = .heading,
            });
        }
    }

    /// Moves the diagram so that it starts at the first column.
    fn finish(self: *Layout) Allocator.Error!drawing.Drawing {
        const arena = self.arena;
        const title = self.sequence.title;
        const left = self.extent.left;
        var cols = self.extent.right - left;
        if (title.len > 0) {
            const lines = try drawing.wrap(arena, &.{title}, @max(16, coord(cols)), 1, self.measure);
            const width: i32 = drawing.widest(lines, self.measure);
            cols = @max(cols, width);
            try self.labels.append(arena, .{
                .area = .{
                    .col = left + @divFloor(cols - width, 2),
                    .row = 0,
                    .width = @max(1, width),
                    .height = 1,
                },
                .lines = lines,
                .source = title,
                .first = .heading,
            });
        }
        const texts = try arena.alloc(Text, self.labels.items.len);
        for (self.labels.items, texts) |label, *text| text.* = .{
            .rect = rectOf(label.area, left),
            .lines = label.lines,
            .source = label.source,
            .first = label.first,
            .rest = label.rest,
            .backing = label.backing,
        };
        for (self.lines.items) |*line| {
            const points = try arena.dupe(Point, line.points);
            for (points) |*point| point.x -= @floatFromInt(left);
            line.points = points;
        }
        return .{
            .cols = coord(cols),
            .rows = coord(self.row),
            .containers = try place(arena, self.containers.items, left),
            .lines = self.lines.items,
            .boxes = try place(arena, self.boxes.items, left),
            .texts = texts,
        };
    }

    fn place(arena: Allocator, shapes: []const Shape, left: i32) Allocator.Error![]const Box {
        const boxes = try arena.alloc(Box, shapes.len);
        for (shapes, boxes) |shape, *box| box.* = .{
            .rect = rectOf(shape.area, left),
            .kind = shape.kind,
            .role = switch (shape.kind) {
                .node => |node| if (node == .note) .warning else .normal,
                .cluster, .region => .muted,
                .activation => .accent,
            },
        };
        return boxes;
    }

    fn rectOf(area: Area, left: i32) drawing.Rect {
        return .{
            .col = coord(area.col - left),
            .row = coord(area.row),
            .width = coord(area.width),
            .height = coord(area.height),
        };
    }
};

fn coord(value: i32) u16 {
    return @intCast(std.math.clamp(value, 0, std.math.maxInt(u16)));
}

const testing = std.testing;

fn measureBytes(text: []const u8) u16 {
    return @intCast(text.len);
}

fn layoutTest(arena: Allocator, source: []const u8, cols: u16) !drawing.Drawing {
    var lines: lex.Lines = .init(source);
    const value = (try sequence.parse(arena, &lines)) orelse return error.TestUnexpectedResult;
    const drawn = try compute(arena, &value, cols, &measureBytes);
    try drawn.check();
    return drawn;
}

fn findText(drawn: *const drawing.Drawing, source: []const u8) !drawing.Rect {
    for (drawn.texts) |text| {
        if (std.mem.eql(u8, text.source, source)) return text.rect;
    }
    return error.TestUnexpectedResult;
}

test "messages are in order and their labels fit between the participants" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\A->>B: a label that is wider than the names
        \\B-->>C: short
        \\C->>A: back to the start
    , 100);
    const first = try findText(&drawn, "a label that is wider than the names");
    const second = try findText(&drawn, "short");
    const third = try findText(&drawn, "back to the start");
    try testing.expect(first.row < second.row and second.row < third.row);
    const line = drawn.lines[3];
    try testing.expect(line.points[0].x < @as(f32, @floatFromInt(first.col)));
    try testing.expect(line.points[1].x > @as(f32, @floatFromInt(first.right())));
    const back = drawn.lines[5];
    try testing.expect(back.points[1].x < back.points[0].x);
}

test "labels wrap to fit a narrow screen" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\Browser->>Server: request the page with all its assets
        \\Note over Browser,Server: this note is about both participants
    , 40);
    try testing.expect(drawn.cols <= 40);
    try testing.expect(drawn.texts[2].lines.len > 1);
}

test "a frame contains its messages, sections, and inner frames" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\alt valid
        \\  A->>B: one
        \\else expired
        \\  loop retry
        \\    B->>B: two
        \\  end
        \\end
        \\A->>B: three
    , 100);
    try testing.expectEqual(2, drawn.containers.len);
    const outer = drawn.containers[0].rect;
    const inner = drawn.containers[1].rect;
    try testing.expect(inner.col > outer.col and inner.right() < outer.right());
    try testing.expect(inner.row > outer.row and inner.bottom() < outer.bottom());
    try testing.expect(outer.overlaps(try findText(&drawn, "one")));
    try testing.expect(inner.overlaps(try findText(&drawn, "two")));
    try testing.expect(!outer.overlaps(try findText(&drawn, "three")));
    _ = try findText(&drawn, "else expired");
}

test "an activation covers the rows between its messages" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\A->>+B: ask
        \\B->>C: forward
        \\B-->>-A: answer
    , 100);
    const active = drawn.boxes[3];
    try testing.expectEqual(Box.Kind.activation, active.kind);
    try testing.expectEqual((try findText(&drawn, "ask")).row + 1, active.rect.row);
    try testing.expectEqual((try findText(&drawn, "answer")).row + 2, active.rect.bottom());
}

test "a participant box surrounds its participants" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\title Everything
        \\participant U
        \\box Servers
        \\participant A
        \\participant B
        \\end
        \\U->>A: hello
    , 100);
    const box = drawn.containers[0].rect;
    try testing.expect(!box.overlaps(drawn.boxes[0].rect));
    try testing.expect(box.overlaps(drawn.boxes[1].rect) and box.overlaps(drawn.boxes[2].rect));
    try testing.expectEqual(0, (try findText(&drawn, "Everything")).row);
}

test "sequence participants pad even and odd names symmetrically around centered lifelines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\participant Agent
        \\participant Core
        \\participant Terminal
        \\Agent->>+Core: req
        \\Core-->>-Terminal: res
    , 80);
    try drawn.check();
    var checked: usize = 0;
    for (drawn.boxes, 0..) |box, i| {
        if (box.kind != .node) continue;
        const text = for (drawn.texts) |t| {
            if (box.rect.overlaps(t.rect)) break t;
        } else continue;
        const left_pad = text.rect.col - box.rect.col;
        const right_pad = box.rect.right() - text.rect.right();
        try testing.expectEqual(left_pad, right_pad);
        const box_mid = @as(f32, @floatFromInt(box.rect.col)) + @as(f32, @floatFromInt(box.rect.width)) / 2;
        try testing.expectEqual(box_mid, drawn.lines[i].points[0].x);
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 3), checked);
}

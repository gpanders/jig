//! Lays out a graph in layers. Each group is laid out on its own and then
//! takes part in the layout of its parent as a single unit. An edge that
//! passes a layer, and the label of an edge, reserve space there, so that no
//! line crosses a box or a label of its own group and no two labels overlap.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const drawing = @import("drawing.zig");
const Axis = drawing.Axis;
const Box = drawing.Box;
const Point = drawing.Point;
const Rect = drawing.Rect;
const flowchart = @import("flowchart.zig");
const graph = @import("graph.zig");
const Direction = graph.Direction;
const End = graph.End;
const lex = @import("lex.zig");
const state = @import("state.zig");

const cols_min: u16 = 20;
const node_rows_max: u16 = 16;
const label_rows_max: u16 = 6;
/// The columns that a loop takes between a node and the loop's label.
const loop_cols: u16 = 4;
/// The rows that a loop takes between a node and the loop's label.
const loop_rows: u16 = 2;
/// The columns between two members of a layer.
const member_gap: u16 = 3;

/// Lays out `value` to fit in `max_cols` columns. A graph that cannot fit is wider.
pub fn compute(
    arena: Allocator,
    value: *const graph.Graph,
    max_cols: u16,
    measure: drawing.Measure,
) Allocator.Error!drawing.Drawing {
    const cols = @max(cols_min, max_cols);
    const attempts = [_]struct { ?Direction, u16 }{
        .{ null, 44 },      .{ null, 24 },      .{ .top_down, 44 },
        .{ .top_down, 24 }, .{ .top_down, 14 }, .{ .top_down, 8 },
    };
    var best: ?drawing.Drawing = null;
    for (attempts) |attempt| {
        const direction, const text_cols = attempt;
        const wrap_cols = @min(text_cols, @max(8, cols -| 10));
        var layout: Layout = try .init(arena, value, measure, direction, wrap_cols);
        const result = try layout.run(cols);
        if (result.cols <= cols) return result;
        if (best) |narrowest| if (narrowest.cols <= result.cols) continue;
        best = result;
    }
    return best orelse unreachable;
}

/// Something that takes space in a layer.
const Unit = struct {
    item: union(enum) {
        end: End,
        /// The label of an edge, by index.
        label: u16,
        /// The place where an edge passes, by index.
        lane: u16,
    },
    /// The size along the direction of the edges, and across it.
    main: u32,
    cross: u32,
    /// The distance from the start of the unit to the point that edges align with.
    anchor: f32,
    /// The position across the direction of the edges.
    pos: i32 = 0,
    /// The key that sorts the units of a layer.
    order: f32 = 0,
};

/// An edge between two different units of one group.
const Link = struct {
    edge: u16,
    low: u16,
    high: u16,
    /// Whether the edge points from `high` to `low`.
    reversed: bool = false,
};

const Size = struct {
    cols: u32,
    rows: u32,
};

/// The route of an edge relative to its group until `Layout.place` runs.
const Route = struct {
    scope: ?u16 = null,
    axis: Axis = .vertical,
    reversed: bool = false,
    /// The layers that the edge passes, from its source to its target.
    stops: std.ArrayList(Stop) = .empty,
    /// The two ends of a loop.
    points: std.ArrayList(Point) = .empty,
    label: ?Rect = null,
    /// The box that the edge starts and ends at, if it is the same one.
    loop: ?End = null,
};

/// The part of a route that passes one layer.
const Stop = struct {
    /// The positions along the axis where the route enters and leaves the layer.
    enter: f32,
    leave: f32,
    /// The position across the axis, and the free space around it.
    at: f32,
    space: Range,
    /// Whether the edge's label is here. It moves with the route.
    labeled: bool,
    /// Whether the layer has nodes.
    solid: bool,

    /// Reports whether a curve can pass here at a slant without touching
    /// what is beside it.
    fn slants(self: Stop, axis: Axis) bool {
        return axis == .vertical and !self.solid and @abs(self.leave - self.enter) == 1 and
            self.at - self.space.low >= drawing.slant_max / 2 and self.space.high - self.at >= drawing.slant_max / 2;
    }
};

/// Positions across an axis, each in the middle of a cell.
const Range = struct {
    low: f32,
    high: f32,

    fn overlap(a: Range, b: Range) ?Range {
        const both: Range = .{ .low = @max(a.low, b.low), .high = @min(a.high, b.high) };
        return if (both.low <= both.high) both else null;
    }

    fn contains(self: Range, value: f32) bool {
        return value >= self.low and value <= self.high;
    }

    fn nearest(self: Range, value: f32) f32 {
        return std.math.clamp(value, self.low, self.high);
    }
};

const Layout = struct {
    arena: Allocator,
    graph: *const graph.Graph,
    measure: drawing.Measure,
    direction: ?Direction,
    wrap_cols: u16,
    node_lines: []const []const []const u8,
    label_lines: []const []const []const u8,
    node_rects: []Rect,
    group_rects: []Rect,
    routes: []Route,

    fn init(
        arena: Allocator,
        value: *const graph.Graph,
        measure: drawing.Measure,
        direction: ?Direction,
        wrap_cols: u16,
    ) Allocator.Error!Layout {
        const node_lines = try arena.alloc([]const []const u8, value.nodes.len);
        for (value.nodes, node_lines) |node, *lines| {
            lines.* = if (node.shape.hasText())
                try drawing.wrap(arena, node.lines, wrap_cols, node_rows_max, measure)
            else
                &.{};
        }
        const label_lines = try arena.alloc([]const []const u8, value.edges.len);
        for (value.edges, label_lines) |edge, *lines| {
            lines.* = if (edge.label.len > 0)
                try drawing.wrap(arena, &.{edge.label}, @min(wrap_cols, 24), label_rows_max, measure)
            else
                &.{};
        }
        const routes = try arena.alloc(Route, value.edges.len);
        @memset(routes, .{});
        return .{
            .arena = arena,
            .graph = value,
            .measure = measure,
            .direction = direction,
            .wrap_cols = wrap_cols,
            .node_lines = node_lines,
            .label_lines = label_lines,
            .node_rects = try arena.alloc(Rect, value.nodes.len),
            .group_rects = try arena.alloc(Rect, value.groups.len),
            .routes = routes,
        };
    }

    fn run(self: *Layout, cols: u16) Allocator.Error!drawing.Drawing {
        const size = try self.layoutGroup(null, self.direction orelse self.graph.direction, cols -| 2);
        self.place(null, 1, 0);
        return self.draw(coord(size.cols + 2), coord(@max(1, size.rows)));
    }

    fn parentOf(self: *const Layout, end: End) ?u16 {
        return switch (end) {
            .node => |index| self.graph.nodes[index].group,
            .group => |index| self.graph.groups[index].parent,
        };
    }

    /// Returns the member of `scope` that is or contains `end`, or null when
    /// `end` is outside `scope`.
    fn memberOf(self: *const Layout, end: End, scope: ?u16) ?End {
        var current = end;
        for (0..self.graph.groups.len + 1) |_| {
            const parent = self.parentOf(current);
            if (parent == scope) return current;
            current = .{ .group = parent orelse return null };
        }
        return null;
    }

    fn rectOf(self: *const Layout, end: End) *Rect {
        return switch (end) {
            .node => |index| &self.node_rects[index],
            .group => |index| &self.group_rects[index],
        };
    }

    /// Lays out the members of `scope` relative to its top left corner.
    fn layoutGroup(self: *Layout, scope: ?u16, direction: Direction, cols: u32) Allocator.Error!Size {
        var layers: Layers = .{ .layout = self, .scope = scope, .direction = direction, .cols = cols };
        for (self.graph.groups, 0..) |group, i| {
            if (group.parent != scope) continue;
            const index: u16 = @intCast(i);
            const inner_direction = self.direction orelse group.direction orelse direction;
            const inner = try self.layoutGroup(index, inner_direction, cols -| 4);
            const title: u32 = @min(self.measure(group.title), @max(self.wrap_cols, inner.cols));
            self.group_rects[i] = .{
                .width = coord(@max(inner.cols + 4, if (group.kind == .cluster) title + 6 else 0)),
                .height = coord(inner.rows + @as(u32, if (group.kind == .cluster) 4 else 2)),
            };
            const spare = self.group_rects[i].width - 4 - coord(inner.cols);
            self.shiftMembers(index, 2 + spare / 2, if (group.kind == .cluster) 3 else 1);
            try layers.addMember(.{ .group = index });
        }
        for (self.graph.nodes, 0..) |node, i| {
            if (node.group != scope) continue;
            self.node_rects[i] = self.nodeSize(@intCast(i), direction);
            try layers.addMember(.{ .node = @intCast(i) });
        }
        return layers.run();
    }

    fn nodeSize(self: *const Layout, index: u16, direction: Direction) Rect {
        const lines = self.node_lines[index];
        return switch (self.graph.nodes[index].shape) {
            .start, .stop, .choice => .{ .width = 3, .height = 1 },
            .bar => if (direction == .top_down) .{ .width = 11, .height = 1 } else .{ .width = 1, .height = 5 },
            else => blk: {
                const widest = drawing.widest(lines, self.measure);
                break :blk .{
                    .width = widest + 4 + std.mem.alignForward(u16, 4 -| widest, 2),
                    .height = @intCast(lines.len + 2),
                };
            },
        };
    }

    /// Moves everything that is directly in `scope`.
    fn shiftMembers(self: *Layout, scope: ?u16, cols: u16, rows: u16) void {
        for (self.graph.nodes, self.node_rects) |node, *rect| {
            if (node.group == scope) shift(rect, cols, rows);
        }
        for (self.graph.groups, self.group_rects) |group, *rect| {
            if (group.parent == scope) shift(rect, cols, rows);
        }
        for (self.routes) |*route| {
            if (route.scope != scope) continue;
            if (route.label) |*label| shift(label, cols, rows);
            for (route.points.items) |*point| {
                point.x += @floatFromInt(cols);
                point.y += @floatFromInt(rows);
            }
            const cross: f32, const main: f32 = switch (route.axis) {
                .vertical => .{ @floatFromInt(cols), @floatFromInt(rows) },
                .horizontal => .{ @floatFromInt(rows), @floatFromInt(cols) },
            };
            for (route.stops.items) |*stop| {
                stop.enter += main;
                stop.leave += main;
                stop.at += cross;
                stop.space.low += cross;
                stop.space.high += cross;
            }
        }
    }

    fn shift(rect: *Rect, cols: u16, rows: u16) void {
        rect.col += cols;
        rect.row += rows;
    }

    /// Makes the positions in `scope` and in its groups relative to the drawing.
    fn place(self: *Layout, scope: ?u16, cols: u16, rows: u16) void {
        self.shiftMembers(scope, cols, rows);
        for (self.graph.groups, self.group_rects, 0..) |group, rect, i| {
            if (group.parent == scope) self.place(@intCast(i), rect.col, rect.row);
        }
    }

    fn boxOf(self: *const Layout, end: End) Box {
        return switch (end) {
            .node => |index| .{
                .rect = self.node_rects[index],
                .kind = .{ .node = self.graph.nodes[index].shape },
                .role = self.graph.nodes[index].role,
                .fill = self.graph.nodes[index].style.fill,
                .stroke = self.graph.nodes[index].style.stroke,
            },
            .group => |index| .{
                .rect = self.group_rects[index],
                .kind = switch (self.graph.groups[index].kind) {
                    .cluster => .cluster,
                    .region => .region,
                },
                .role = self.graph.groups[index].role,
                .fill = self.graph.groups[index].style.fill,
                .stroke = self.graph.groups[index].style.stroke,
            },
        };
    }

    fn draw(self: *Layout, cols: u16, rows: u16) Allocator.Error!drawing.Drawing {
        const arena = self.arena;
        const lines_drawn = try self.drawLines();
        var texts: std.ArrayList(drawing.Text) = .empty;
        const containers = try arena.alloc(Box, self.graph.groups.len);
        for (self.graph.groups, containers, 0..) |group, *box, i| {
            box.* = self.boxOf(.{ .group = @intCast(i) });
            if (group.kind == .region or group.title.len == 0) continue;
            const lines = try drawing.wrap(arena, &.{group.title}, box.rect.width - 4, 1, self.measure);
            try texts.append(arena, .{
                .rect = .{
                    .col = box.rect.col + 2,
                    .row = box.rect.row + 1,
                    .width = @max(1, drawing.widest(lines, self.measure)),
                    .height = 1,
                },
                .lines = lines,
                .source = group.title,
                .first = if (group.role == .muted) .heading else .{ .strong = group.role },
                .color = group.style.textColor(),
            });
        }
        const boxes = try arena.alloc(Box, self.graph.nodes.len);
        for (self.graph.nodes, self.node_lines, boxes, 0..) |node, lines, *box, i| {
            box.* = self.boxOf(.{ .node = @intCast(i) });
            if (!node.shape.hasText()) continue;
            const width = @min(drawing.widest(lines, self.measure), box.rect.width - 4);
            try texts.append(arena, .{
                .rect = .{
                    .col = box.rect.col + (box.rect.width - width) / 2,
                    .row = box.rect.row + (box.rect.height - @as(u16, @intCast(lines.len))) / 2,
                    .width = @max(1, width),
                    .height = @intCast(lines.len),
                },
                .lines = lines,
                .offset = @as(f32, @floatFromInt((box.rect.width - width) % 2)) / 2,
                .source = try std.mem.join(arena, "\n", node.lines),
                .first = if (node.shape == .note) .{ .plain = .normal } else .{ .strong = node.role },
                .rest = .{ .plain = .normal },
                .color = node.style.textColor(),
                .link = if (node.link) |target| .{ .url = target, .rect = box.rect } else null,
            });
        }
        for (self.graph.edges, self.label_lines, self.routes) |edge, lines, route| {
            const rect = route.label orelse continue;
            try texts.append(arena, .{
                .rect = rect,
                .lines = lines,
                .source = edge.label,
                .first = .{ .plain = .normal },
                .backing = if (route.loop != null) .none else .pill,
                .color = edge.style.text,
            });
        }
        return .{
            .cols = cols,
            .rows = rows,
            .containers = containers,
            .lines = lines_drawn,
            .boxes = boxes,
            .texts = texts.items,
        };
    }

    /// One end of an edge on one side of a box.
    const Port = struct {
        edge: u16,
        end: End,
        at_source: bool,
        /// Whether the port is on the bottom or right side.
        far: bool,
        axis: Axis,
        /// The position that the line continues to, which sorts the ports of a side.
        toward: f32,
        /// The position across the axis.
        at: f32 = 0,

        fn sameSide(a: Port, b: Port) bool {
            return a.far == b.far and a.axis == b.axis and std.meta.eql(a.end, b.end);
        }

        fn before(_: void, a: Port, b: Port) bool {
            return a.toward < b.toward or (a.toward == b.toward and a.edge < b.edge);
        }
    };

    fn drawLines(self: *Layout) Allocator.Error![]const drawing.Line {
        const arena = self.arena;
        const ports = try self.sortedPorts();
        const ends = try arena.alloc([2]u16, self.graph.edges.len);
        for (ports, 0..) |*port, i| {
            var index: f32 = 0;
            var count: f32 = 0;
            for (ports, 0..) |other, j| {
                if (!port.sameSide(other)) continue;
                if (j < i) index += 1;
                count += 1;
            }
            port.at = portCross(self.boxOf(port.end), port.axis, index, count);
            ends[port.edge][@intFromBool(!port.at_source)] = @intCast(i);
        }
        for (0..3) |_| {
            for (self.routes, ends) |*route, pair| {
                if (route.loop == null) try self.straighten(route, ports, pair);
            }
        }

        const lines = try arena.alloc(drawing.Line, self.graph.edges.len);
        for (self.graph.edges, self.routes, ends, lines) |edge, *route, pair, *line| {
            line.* = .{
                .points = route.points.items,
                .axis = route.axis,
                .stroke = edge.stroke,
                .color = edge.style.stroke,
                .start = edge.start,
                .end = edge.end,
                .reach = if (route.loop == null) 0 else if (route.axis == .horizontal) loop_cols - 1 else loop_rows,
            };
            if (route.loop != null) continue;
            const first = self.portPoint(ports[pair[0]]);
            const last = self.portPoint(ports[pair[1]]);
            line.points = try corners(arena, route, first, last);
            line.curve = try knots(arena, route, first, last);
            for (route.stops.items) |stop| if (stop.labeled) moveLabel(route, stop.at);
        }
        return lines;
    }

    fn sortedPorts(self: *const Layout) Allocator.Error![]Port {
        var ports: std.ArrayList(Port) = .empty;
        for (self.graph.edges, self.routes, 0..) |edge, route, i| {
            if (route.loop != null) continue;
            const stops = route.stops.items;
            for ([_]bool{ true, false }) |at_source| {
                const other = self.boxOf(if (at_source) edge.target else edge.source);
                try ports.append(self.arena, .{
                    .edge = @intCast(i),
                    .end = if (at_source) edge.source else edge.target,
                    .at_source = at_source,
                    .far = at_source != route.reversed,
                    .axis = route.axis,
                    .toward = if (stops.len == 0)
                        middle(other.frame(), route.axis)
                    else
                        stops[if (at_source) 0 else stops.len - 1].at,
                });
            }
        }
        std.mem.sort(Port, ports.items, {}, Port.before);
        return ports.items;
    }

    /// Returns the positions that the port at `index` can move to without
    /// passing the other ports of its side.
    fn portSpace(self: *const Layout, ports: []const Port, index: u16) Range {
        const port = ports[index];
        const box = self.boxOf(port.end);
        const fixed: Range = .{ .low = port.at, .high = port.at };
        if (isCentered(box)) return fixed;
        const start: f32 = @floatFromInt(if (port.axis == .vertical) box.rect.col else box.rect.row);
        const size: f32 = @floatFromInt(crossSize(box.rect, port.axis));
        const apart: f32 = if (port.axis == .vertical) 1.5 else 1;
        var space: Range = .{ .low = start + 1.5, .high = start + size - 1.5 };
        for (ports, 0..) |other, i| {
            if (i == index or !port.sameSide(other)) continue;
            if (i < index) {
                space.low = @max(space.low, other.at + apart);
            } else {
                space.high = @min(space.high, other.at - apart);
            }
        }
        return if (space.low <= space.high) space else fixed;
    }

    /// Moves the two ports and the stops of `route` so that it has the fewest bends.
    fn straighten(self: *const Layout, route: *Route, ports: []Port, pair: [2]u16) Allocator.Error!void {
        const stops = route.stops.items;
        const spaces = try self.arena.alloc(Range, stops.len + 2);
        defer self.arena.free(spaces);
        spaces[0] = self.portSpace(ports, pair[0]);
        spaces[spaces.len - 1] = self.portSpace(ports, pair[1]);
        for (stops, spaces[1..][0..stops.len]) |stop, *space| space.* = stop.space;

        var start: usize = 0;
        while (start < spaces.len) {
            var shared = spaces[start];
            var end = start + 1;
            while (end < spaces.len) : (end += 1) shared = shared.overlap(spaces[end]) orelse break;

            var sum: f32 = 0;
            var count: f32 = 0;
            for ([_]usize{ 0, spaces.len - 1 }, pair) |at, port| {
                if (at < start or at >= end) continue;
                sum += ports[port].at;
                count += 1;
            }
            if (count == 0) for (stops[start - 1 .. end - 1]) |stop| {
                sum += stop.at;
                count += 1;
            };
            const position = shared.nearest(sum / count);
            for (start..end) |i| {
                if (i == 0) {
                    ports[pair[0]].at = position;
                } else if (i == spaces.len - 1) {
                    ports[pair[1]].at = position;
                } else {
                    stops[i - 1].at = position;
                }
            }
            start = end;
        }
    }

    fn portPoint(self: *const Layout, port: Port) Point {
        const frame = self.boxOf(port.end).frame();
        return switch (port.axis) {
            .vertical => .{ .x = port.at, .y = if (port.far) frame.bottom else frame.top },
            .horizontal => .{ .x = if (port.far) frame.right else frame.left, .y = port.at },
        };
    }

    fn moveLabel(route: *Route, at: f32) void {
        const label = &(route.label orelse return);
        const size: f32 = @floatFromInt(crossSize(label.*, route.axis) | @intFromBool(route.axis == .vertical));
        const start: u16 = @intFromFloat(@max(0, at - size / 2));
        if (route.axis == .vertical) label.col = start else label.row = start;
    }
};

fn pointAt(axis: Axis, main: f32, cross: f32) Point {
    return if (axis == .vertical) .{ .x = cross, .y = main } else .{ .x = main, .y = cross };
}

/// Returns the points of `route` with one on each side of the layers that it passes.
fn corners(arena: Allocator, route: *const Route, first: Point, last: Point) Allocator.Error![]const Point {
    var points: std.ArrayList(Point) = .empty;
    try points.append(arena, first);
    for (route.stops.items) |stop| {
        try points.append(arena, pointAt(route.axis, stop.enter, stop.at));
        try points.append(arena, pointAt(route.axis, stop.leave, stop.at));
    }
    try points.append(arena, last);
    return points.items;
}

/// Returns the points that a curve along `route` passes. It has one point
/// where the curve can be at a slant, and none where nothing is in the way.
fn knots(arena: Allocator, route: *const Route, first: Point, last: Point) Allocator.Error![]const Point {
    const stops = route.stops.items;
    var points: std.ArrayList(Point) = .empty;
    try points.append(arena, first);
    for (stops, 0..) |stop, i| {
        const before = if (i == 0) across(first, route.axis) else stops[i - 1].at;
        const after = if (i + 1 == stops.len) across(last, route.axis) else stops[i + 1].at;
        if (!stop.labeled and !stop.solid and stop.space.contains(before) and stop.space.contains(after)) continue;
        if (stop.slants(route.axis)) {
            const margin = drawing.slant_max / 2;
            const middle_at = std.math.clamp((before + after) / 2, stop.space.low + margin, stop.space.high - margin);
            const at = if (stop.labeled) stop.at else middle_at;
            try points.append(arena, pointAt(route.axis, (stop.enter + stop.leave) / 2, at));
        } else {
            try points.append(arena, pointAt(route.axis, stop.enter, stop.at));
            try points.append(arena, pointAt(route.axis, stop.leave, stop.at));
        }
    }
    try points.append(arena, last);
    return points.items;
}

/// Reports whether all lines connect to the middle of a side of `box`.
fn isCentered(box: Box) bool {
    return switch (box.kind) {
        .node => |shape| switch (shape) {
            .start, .stop, .choice, .diamond => true,
            else => false,
        },
        .cluster, .region, .activation => false,
    };
}

/// Returns the position across `axis` of port `index` of the `count` ports on a side of `box`.
fn portCross(box: Box, axis: Axis, index: f32, count: f32) f32 {
    const start: f32 = @floatFromInt(if (axis == .vertical) box.rect.col else box.rect.row);
    const size: f32 = @floatFromInt(crossSize(box.rect, axis));
    if (isCentered(box)) return start + size / 2;
    return start + 1 + (size - 2) * (2 * index + 1) / (2 * count);
}

fn crossSize(rect: Rect, axis: Axis) u16 {
    return if (axis == .vertical) rect.width else rect.height;
}

/// The members of one group in layers. Members are in the even layers. Labels
/// are in the odd layers between them.
const Layers = struct {
    layout: *Layout,
    scope: ?u16,
    direction: Direction,
    /// The columns that are available.
    cols: u32,
    members: std.ArrayList(Unit) = .empty,
    links: std.ArrayList(Link) = .empty,
    ranks: []u16 = &.{},
    units: std.ArrayList(Unit) = .empty,
    /// The units of each layer in order, as indexes into `units`.
    rows: []std.ArrayList(u32) = &.{},
    /// The units that each link passes, from `low` to `high`.
    chains: []std.ArrayList(u32) = &.{},
    /// The units that each unit connects to in the previous and the next layer.
    before: []std.ArrayList(u32) = &.{},
    after: []std.ArrayList(u32) = &.{},

    fn axis(self: *const Layers) Axis {
        return if (self.direction == .top_down) .vertical else .horizontal;
    }

    fn addMember(self: *Layers, end: End) Allocator.Error!void {
        try self.members.append(self.layout.arena, .{
            .item = .{ .end = end },
            .main = 0,
            .cross = 0,
            .anchor = 0,
        });
    }

    fn run(self: *Layers) Allocator.Error!Size {
        if (self.members.items.len == 0) return .{ .cols = 0, .rows = 0 };
        try self.connect();
        try self.breakCycles();
        try self.sizeMembers();
        try self.rank();
        try self.fill();
        try self.sort();
        try self.alignLayers();
        return self.finish();
    }

    fn memberIndex(self: *const Layers, end: End) u16 {
        for (self.members.items, 0..) |member, i| {
            if (std.meta.eql(member.item.end, end)) return @intCast(i);
        }
        unreachable;
    }

    /// Finds the edges that connect two members, and those that loop at one.
    fn connect(self: *Layers) Allocator.Error!void {
        const layout = self.layout;
        for (layout.graph.edges, layout.routes, 0..) |edge, *route, i| {
            const source = layout.memberOf(edge.source, self.scope) orelse continue;
            const target = layout.memberOf(edge.target, self.scope) orelse continue;
            if (!std.meta.eql(source, target)) {
                route.* = .{ .scope = self.scope, .axis = self.axis() };
                try self.links.append(layout.arena, .{
                    .edge = @intCast(i),
                    .low = self.memberIndex(source),
                    .high = self.memberIndex(target),
                });
            } else if (std.meta.eql(source, edge.source) or std.meta.eql(target, edge.target)) {
                route.* = .{
                    .scope = self.scope,
                    .axis = if (self.direction == .top_down) .horizontal else .vertical,
                    .loop = source,
                };
            }
        }
    }

    /// Reverses the links that close a cycle.
    fn breakCycles(self: *Layers) Allocator.Error!void {
        const State = enum { new, open, done };
        const states = try self.layout.arena.alloc(State, self.members.items.len);
        @memset(states, .new);
        const Search = struct {
            const Self = @This();

            links: []Link,
            states: []State,

            fn visit(search: Self, member: u16) void {
                search.states[member] = .open;
                for (search.links) |*link| {
                    if (link.reversed or link.low != member) continue;
                    switch (search.states[link.high]) {
                        .new => search.visit(link.high),
                        .open => {
                            std.mem.swap(u16, &link.low, &link.high);
                            link.reversed = true;
                        },
                        .done => {},
                    }
                }
                search.states[member] = .done;
            }
        };
        const search: Search = .{ .links = self.links.items, .states = states };
        for (0..self.members.items.len) |i| {
            if (states[i] == .new) search.visit(@intCast(i));
        }
    }

    /// Makes room for the ports and the loops of each member.
    fn sizeMembers(self: *Layers) Allocator.Error!void {
        const layout = self.layout;
        for (self.members.items, 0..) |*member, i| {
            const end = member.item.end;
            const rect = layout.rectOf(end);
            var sides: [2]u16 = @splat(0);
            for (self.links.items) |link| {
                if (link.low == i) sides[0] += 1;
                if (link.high == i) sides[1] += 1;
            }
            const ports = @max(sides[0], sides[1]);
            if (isCentered(layout.boxOf(end))) switch (self.direction) {
                .top_down => rect.width |= 1,
                .left_right => rect.height |= 1,
            } else switch (self.direction) {
                .top_down => rect.width += std.mem.alignForward(u16, (2 * ports + 1) -| rect.width, 2),
                .left_right => rect.height += std.mem.alignForward(u16, (ports + 2) -| rect.height, 2),
            }
            const loop = self.loopSize(end);
            const main = if (self.direction == .top_down) rect.height else rect.width;
            const cross = if (self.direction == .top_down) rect.width else rect.height;
            member.main = switch (self.direction) {
                .top_down => @max(main, loop.rows),
                .left_right => @max(main, loop.cols),
            };
            member.cross = cross + if (self.direction == .top_down) loop.cols else loop.rows;
            member.anchor = @as(f32, @floatFromInt(cross)) / 2;
        }
    }

    /// Returns the space beside `end` for the edges that loop at it. The
    /// edges share one line, with their labels in a column.
    fn loopSize(self: *const Layers, end: End) Size {
        const layout = self.layout;
        var found = false;
        var cols: u32 = 0;
        var rows: u32 = 0;
        for (layout.routes, layout.label_lines) |route, lines| {
            if (!self.loopsAt(route, end)) continue;
            found = true;
            cols = @max(cols, drawing.widest(lines, layout.measure));
            rows += @intCast(lines.len);
        }
        if (!found) return .{ .cols = 0, .rows = 0 };
        return switch (self.direction) {
            .top_down => .{ .cols = loop_cols + cols, .rows = rows },
            .left_right => .{ .cols = @max(4, cols), .rows = loop_rows + rows },
        };
    }

    fn loopsAt(self: *const Layers, route: Route, end: End) bool {
        const loop = route.loop orelse return false;
        return route.scope == self.scope and std.meta.eql(loop, end);
    }

    /// Assigns each member to a rank after the members that point to it.
    /// Starts another rank when one has no room for a member.
    fn rank(self: *Layers) Allocator.Error!void {
        const arena = self.layout.arena;
        const count = self.members.items.len;
        self.ranks = try arena.alloc(u16, count);
        @memset(self.ranks, 0);
        const waiting = try arena.alloc(u16, count);
        @memset(waiting, 0);
        for (self.links.items) |link| waiting[link.high] += 1;
        const used = try arena.alloc(u32, count + 1);
        @memset(used, 0);

        var queue: std.ArrayList(u16) = try .initCapacity(arena, count);
        for (waiting, 0..) |value, i| {
            if (value == 0) queue.appendAssumeCapacity(@intCast(i));
        }
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const index = queue.items[head];
            const cross = self.members.items[index].cross;
            var chosen = self.ranks[index];
            if (self.direction == .top_down) {
                while (chosen < count and used[chosen] > 0 and used[chosen] + member_gap + cross > self.cols) {
                    chosen += 1;
                }
            }
            self.ranks[index] = chosen;
            used[chosen] += cross + if (used[chosen] > 0) member_gap else 0;
            for (self.links.items) |link| {
                if (link.low != index) continue;
                self.ranks[link.high] = @max(self.ranks[link.high], chosen + 1);
                waiting[link.high] -= 1;
                if (waiting[link.high] == 0) queue.appendAssumeCapacity(link.high);
            }
        }
        assert(queue.items.len == count);
    }

    /// Puts the members, the labels, and the lanes of long edges in layers.
    fn fill(self: *Layers) Allocator.Error!void {
        const layout = self.layout;
        const arena = layout.arena;
        const last = std.mem.max(u16, self.ranks);
        self.rows = try arena.alloc(std.ArrayList(u32), 2 * @as(usize, last) + 1);
        @memset(self.rows, .empty);
        for (self.members.items, self.ranks) |member, value| {
            _ = try self.addUnit(member, 2 * @as(usize, value));
        }
        self.chains = try arena.alloc(std.ArrayList(u32), self.links.items.len);
        @memset(self.chains, .empty);
        for (self.links.items, self.chains) |link, *chain| {
            const lines = layout.label_lines[link.edge];
            const low = 2 * @as(usize, self.ranks[link.low]);
            const high = 2 * @as(usize, self.ranks[link.high]);
            assert(low < high);
            const labeled = ((low + high) / 2) | 1;
            for (low + 1..high) |layer| {
                const unit: Unit = if (layer == labeled and lines.len > 0)
                    self.labelUnit(link.edge)
                else
                    .{ .item = .{ .lane = link.edge }, .main = 0, .cross = 1, .anchor = 0.5 };
                try chain.append(arena, try self.addUnit(unit, layer));
            }
        }
        self.before = try arena.alloc(std.ArrayList(u32), self.units.items.len);
        @memset(self.before, .empty);
        self.after = try arena.alloc(std.ArrayList(u32), self.units.items.len);
        @memset(self.after, .empty);
        for (self.links.items, self.chains) |link, chain| {
            var from: u32 = link.low;
            for (chain.items) |unit| {
                try self.join(from, unit);
                from = unit;
            }
            try self.join(from, link.high);
        }
    }

    fn labelUnit(self: *const Layers, edge: u16) Unit {
        const lines = self.layout.label_lines[edge];
        const cols: u32 = drawing.widest(lines, self.layout.measure) | 1;
        const rows: u32 = @intCast(lines.len);
        const cross = if (self.direction == .top_down) cols else rows;
        return .{
            .item = .{ .label = edge },
            .main = if (self.direction == .top_down) rows else cols,
            .cross = cross,
            .anchor = @as(f32, @floatFromInt(cross)) / 2,
        };
    }

    fn addUnit(self: *Layers, unit: Unit, layer: usize) Allocator.Error!u32 {
        const index: u32 = @intCast(self.units.items.len);
        try self.units.append(self.layout.arena, unit);
        self.units.items[index].order = @floatFromInt(self.rows[layer].items.len);
        try self.rows[layer].append(self.layout.arena, index);
        return index;
    }

    fn join(self: *Layers, low: u32, high: u32) Allocator.Error!void {
        try self.after[low].append(self.layout.arena, high);
        try self.before[high].append(self.layout.arena, low);
    }

    /// Orders each layer by the mean position of the units that it connects
    /// to, which removes most crossings. Keeps the best order that it finds.
    fn sort(self: *Layers) Allocator.Error!void {
        const arena = self.layout.arena;
        var best = try self.saveOrder(arena);
        var fewest = self.crossings();
        for (0..6) |sweep| {
            if (fewest == 0) return;
            const down = sweep % 2 == 0;
            for (1..self.rows.len) |step| {
                const layer = if (down) step else self.rows.len - 1 - step;
                self.sortLayer(self.rows[layer].items, if (down) self.before else self.after);
            }
            const found = self.crossings();
            if (found >= fewest) continue;
            fewest = found;
            best = try self.saveOrder(arena);
        }
        for (self.rows, best) |*row, saved| @memcpy(row.items, saved);
        for (self.rows) |row| self.renumber(row.items);
    }

    fn saveOrder(self: *const Layers, arena: Allocator) Allocator.Error![]const []const u32 {
        const saved = try arena.alloc([]const u32, self.rows.len);
        for (self.rows, saved) |row, *copy| copy.* = try arena.dupe(u32, row.items);
        return saved;
    }

    fn sortLayer(self: *Layers, row: []u32, neighbors: []const std.ArrayList(u32)) void {
        const units = self.units.items;
        for (row) |index| {
            const near = neighbors[index].items;
            if (near.len == 0) continue;
            var sum: f32 = 0;
            for (near) |other| sum += units[other].order;
            units[index].order = sum / @as(f32, @floatFromInt(near.len));
        }
        const Order = struct {
            fn before(all: []const Unit, a: u32, b: u32) bool {
                return all[a].order < all[b].order;
            }
        };
        std.sort.insertion(u32, row, units, Order.before);
        self.renumber(row);
    }

    fn renumber(self: *Layers, row: []const u32) void {
        for (row, 0..) |index, i| self.units.items[index].order = @floatFromInt(i);
    }

    fn crossings(self: *const Layers) usize {
        const units = self.units.items;
        var count: usize = 0;
        for (self.rows) |row| {
            for (row.items, 0..) |a, i| {
                for (row.items[i + 1 ..]) |b| {
                    for (self.after[a].items) |to| {
                        for (self.after[b].items) |other| count += @intFromBool(units[to].order > units[other].order);
                    }
                }
            }
        }
        return count;
    }

    fn gap(self: *const Layers, a: Unit, b: Unit) i32 {
        const lane = a.item == .lane or b.item == .lane;
        return switch (self.direction) {
            .top_down => if (lane) 1 else member_gap,
            .left_right => if (lane) 0 else 1,
        };
    }

    /// Returns the distance from the start of `a` to the start of `b` after it.
    fn pitch(self: *const Layers, a: Unit, b: Unit) i32 {
        return self.gap(a, b) + @as(i32, @intCast(a.cross));
    }

    fn layerCross(self: *const Layers, row: []const u32) i32 {
        const units = self.units.items;
        var total: i32 = 0;
        for (row, 0..) |index, i| {
            if (i > 0) total += self.gap(units[row[i - 1]], units[index]);
            total += @intCast(units[index].cross);
        }
        return total;
    }

    /// Moves the units of each layer toward the units that they connect to,
    /// in the space that the widest layer needs or that is available.
    fn alignLayers(self: *Layers) Allocator.Error!void {
        var limit: i32 = 0;
        for (self.rows) |row| limit = @max(limit, self.layerCross(row.items));
        limit = switch (self.direction) {
            .top_down => @max(limit, @as(i32, @intCast(self.cols))),
            .left_right => limit * 2,
        };
        for (self.rows) |row| {
            var pos = @divFloor(limit - self.layerCross(row.items), 2);
            for (row.items, 0..) |index, i| {
                const unit = &self.units.items[index];
                if (i > 0) pos += self.gap(self.units.items[row.items[i - 1]], unit.*);
                unit.pos = pos;
                pos += @intCast(unit.cross);
            }
        }
        for (0..8) |pass| {
            for (0..self.rows.len) |step| {
                const layer = if (pass % 2 == 0) step else self.rows.len - 1 - step;
                try self.alignLayer(self.rows[layer].items, limit, .both);
            }
        }
        for (self.rows[1..]) |row| try self.alignLayer(row.items, limit, .before);
    }

    /// The layers that a unit lines up with.
    const Toward = enum { both, before };

    /// Places the units of a layer as close as possible, in total squared
    /// distance, to the units that each connects to. This is an
    /// isotonic regression, solved by pooling adjacent violators.
    fn alignLayer(self: *Layers, row: []const u32, limit: i32, toward: Toward) Allocator.Error!void {
        const Pool = struct { sum: f32, weight: f32 };
        const units = self.units.items;
        const arena = self.layout.arena;
        const pools = try arena.alloc(Pool, row.len);
        defer arena.free(pools);
        const lengths = try arena.alloc(usize, row.len);
        defer arena.free(lengths);
        var used: usize = 0;
        var offset: i32 = 0;
        for (row, 0..) |index, i| {
            if (i > 0) offset += self.pitch(units[row[i - 1]], units[index]);
            const target, const weight = self.desired(index, toward);
            pools[used] = .{ .sum = (target - @as(f32, @floatFromInt(offset))) * weight, .weight = weight };
            lengths[used] = 1;
            used += 1;
            while (used > 1 and
                pools[used - 2].sum / pools[used - 2].weight > pools[used - 1].sum / pools[used - 1].weight)
            {
                pools[used - 2].sum += pools[used - 1].sum;
                pools[used - 2].weight += pools[used - 1].weight;
                lengths[used - 2] += lengths[used - 1];
                used -= 1;
            }
        }
        const spare: f32 = @floatFromInt(@max(0, limit - self.layerCross(row)));
        offset = 0;
        var i: usize = 0;
        for (pools[0..used], lengths[0..used]) |pool, length| {
            const base: i32 = @intFromFloat(@floor(std.math.clamp(pool.sum / pool.weight, 0, spare) + 0.5));
            for (row[i..][0..length]) |index| {
                if (i > 0) offset += self.pitch(units[row[i - 1]], units[index]);
                units[index].pos = base + offset;
                i += 1;
            }
        }
    }

    /// Returns the position that lines `index` up with the units that it
    /// connects to, and how much it matters. The parts of a long edge matter most.
    fn desired(self: *const Layers, index: u32, toward: Toward) struct { f32, f32 } {
        const units = self.units.items;
        const unit = units[index];
        var sum: f32 = 0;
        var total: f32 = 0;
        const after = if (toward == .both) self.after[index].items else &.{};
        for ([_][]const u32{ self.before[index].items, after }) |near| {
            for (near) |other| {
                const weight: f32 = if (unit.item == .end or units[other].item == .end) 1 else 8;
                sum += weight * (@as(f32, @floatFromInt(units[other].pos)) + units[other].anchor);
                total += weight;
            }
        }
        if (total == 0) return .{ @floatFromInt(unit.pos), 1 };
        return .{ sum / total - unit.anchor, total };
    }

    /// Returns the positions that the edge of the unit at `i` in `row` can
    /// take. Two edges side by side share the space between them.
    fn spaceOf(self: *const Layers, row: []const u32, i: usize, cross: u32) Range {
        const units = self.units.items;
        const unit = units[row[i]];
        var low: i32 = 0;
        var high: i32 = @as(i32, @intCast(cross)) - @as(i32, @intCast(unit.cross));
        if (i > 0) {
            const other = units[row[i - 1]];
            const free = unit.pos - other.pos - self.pitch(other, unit);
            low = unit.pos - if (other.item == .end) free else @divFloor(free, 2);
        }
        if (i + 1 < row.len) {
            const other = units[row[i + 1]];
            const free = other.pos - unit.pos - self.pitch(unit, other);
            high = unit.pos + if (other.item == .end) free else @divFloor(free, 2);
        }
        return .{
            .low = @as(f32, @floatFromInt(@min(low, unit.pos))) + unit.anchor,
            .high = @as(f32, @floatFromInt(@max(high, unit.pos))) + unit.anchor,
        };
    }

    /// Stores the position of each member, label, and route.
    fn finish(self: *Layers) Allocator.Error!Size {
        const layout = self.layout;
        const units = self.units.items;
        var first: i32 = std.math.maxInt(i32);
        for (units) |unit| first = @min(first, unit.pos);
        const starts = try layout.arena.alloc(u32, self.rows.len);
        const sizes = try layout.arena.alloc(u32, self.rows.len);
        const space: u32 = if (self.direction == .top_down) 1 else 2;
        var main: u32 = 0;
        var cross: u32 = 0;
        for (self.rows, starts, sizes, 0..) |row, *start, *size, i| {
            if (i > 0) main += space;
            start.* = main;
            size.* = 0;
            for (row.items) |index| {
                units[index].pos -= first;
                size.* = @max(size.*, units[index].main);
                cross = @max(cross, @as(u32, @intCast(units[index].pos)) + units[index].cross);
            }
            main += size.*;
            for (row.items) |index| {
                const unit = units[index];
                if (unit.item == .lane) continue;
                self.placeUnit(unit, start.* + (size.* - unit.main) / 2);
            }
        }
        for (self.links.items, self.chains) |link, chain| try self.routeLink(link, chain.items, starts, sizes, cross);
        try self.routeLoops();
        return if (self.direction == .top_down) .{ .cols = cross, .rows = main } else .{ .cols = main, .rows = cross };
    }

    fn placeUnit(self: *Layers, unit: Unit, main: u32) void {
        const pos: u32 = @intCast(unit.pos);
        const col, const row = switch (self.direction) {
            .top_down => .{ coord(pos), coord(main) },
            .left_right => .{ coord(main), coord(pos) },
        };
        switch (unit.item) {
            .end => |end| {
                const rect = self.layout.rectOf(end);
                rect.col = col;
                rect.row = row;
                if (self.direction == .top_down) rect.row += coord((unit.main - rect.height) / 2);
            },
            .label => |edge| {
                const lines = self.layout.label_lines[edge];
                self.layout.routes[edge].label = .{
                    .col = col,
                    .row = row,
                    .width = @max(1, drawing.widest(lines, self.layout.measure)),
                    .height = @intCast(lines.len),
                };
            },
            .lane => unreachable,
        }
    }

    /// Adds a stop for each layer that a link passes. Leaves out a layer that
    /// has only lanes, so the line can curve there.
    fn routeLink(
        self: *Layers,
        link: Link,
        chain: []const u32,
        starts: []const u32,
        sizes: []const u32,
        cross: u32,
    ) Allocator.Error!void {
        const route = &self.layout.routes[link.edge];
        route.reversed = link.reversed;
        const low = 2 * @as(usize, self.ranks[link.low]) + 1;
        for (chain, low..) |index, layer| {
            if (sizes[layer] == 0) continue;
            const unit = self.units.items[index];
            const row = self.rows[layer].items;
            const i = std.mem.findScalar(u32, row, index) orelse unreachable;
            const start: f32 = @floatFromInt(starts[layer]);
            const end: f32 = @floatFromInt(starts[layer] + sizes[layer]);
            try route.stops.append(self.layout.arena, .{
                .enter = if (link.reversed) end else start,
                .leave = if (link.reversed) start else end,
                .at = @as(f32, @floatFromInt(unit.pos)) + unit.anchor,
                .space = self.spaceOf(row, i, cross),
                .labeled = unit.item == .label,
                .solid = layer % 2 == 0,
            });
        }
        if (link.reversed) std.mem.reverse(Stop, route.stops.items);
    }

    fn routeLoops(self: *Layers) Allocator.Error!void {
        const layout = self.layout;
        for (self.members.items) |member| {
            const end = member.item.end;
            const box = layout.boxOf(end);
            const frame = box.frame();
            const size = self.loopSize(end);
            var col = box.rect.right() + loop_cols;
            var row = box.rect.row + box.rect.height / 2 -| coord(size.rows / 2);
            const center: Point = .{
                .x = middle(frame, .vertical),
                .y = @floatFromInt(box.rect.row + box.rect.height / 2),
            };
            const points: [2]Point = switch (self.direction) {
                .top_down => .{ .{ .x = frame.right, .y = center.y }, .{ .x = frame.right, .y = center.y + 1 } },
                .left_right => .{
                    .{ .x = center.x - 1, .y = frame.bottom },
                    .{ .x = center.x + 1, .y = frame.bottom },
                },
            };
            if (self.direction == .left_right) {
                col = box.rect.col;
                row = box.rect.bottom() + loop_rows;
            }
            for (layout.routes, layout.label_lines) |*route, lines| {
                if (!self.loopsAt(route.*, end)) continue;
                try route.points.appendSlice(layout.arena, &points);
                if (lines.len == 0) continue;
                route.label = .{
                    .col = col,
                    .row = row,
                    .width = @max(1, drawing.widest(lines, layout.measure)),
                    .height = @intCast(lines.len),
                };
                row += @intCast(lines.len);
            }
        }
    }
};

fn coord(value: u32) u16 {
    return @intCast(@min(value, std.math.maxInt(u16)));
}

/// Returns the coordinate of `point` across `axis`.
fn across(point: Point, axis: Axis) f32 {
    return if (axis == .vertical) point.x else point.y;
}

fn middle(frame: drawing.Frame, axis: Axis) f32 {
    return if (axis == .vertical) (frame.left + frame.right) / 2 else (frame.top + frame.bottom) / 2;
}

const testing = std.testing;

fn measureBytes(text: []const u8) u16 {
    return @intCast(text.len);
}

/// Checks that `drawn` is valid and that its nodes and labels are apart.
fn expectApart(drawn: *const drawing.Drawing) !void {
    try drawn.check();
    for (drawn.boxes, 0..) |a, i| {
        for (drawn.boxes[i + 1 ..]) |b| try testing.expect(!a.rect.overlaps(b.rect));
        for (drawn.texts) |text| {
            if (text.backing == .pill) try testing.expect(!a.rect.overlaps(text.rect));
        }
    }
}

fn layoutTest(arena: Allocator, source: []const u8, cols: u16) !drawing.Drawing {
    var lines: lex.Lines = .init(source);
    const header = lines.next() orelse return error.TestUnexpectedResult;
    const value = if (std.mem.startsWith(u8, header, "flowchart"))
        (try flowchart.parse(arena, header["flowchart".len..], &lines, false)) orelse return error.TestUnexpectedResult
    else
        (try state.parse(arena, &lines)) orelse return error.TestUnexpectedResult;
    const drawn = try compute(arena, &value, cols, &measureBytes);
    try expectApart(&drawn);
    return drawn;
}

fn findText(drawn: *const drawing.Drawing, source: []const u8) !Rect {
    for (drawn.texts) |text| {
        if (std.mem.eql(u8, text.source, source)) return text.rect;
    }
    return error.TestUnexpectedResult;
}

test "a flowchart with subgraphs fits and keeps its nodes apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\flowchart TB
        \\  subgraph g1["One"]
        \\    A[Alpha] --> B[Beta]
        \\  end
        \\  subgraph g2["Two"]
        \\    C[Gamma] --> D[Delta]
        \\  end
        \\  B -->|next| C
    , 100);
    try testing.expect(drawn.cols <= 100);
    try testing.expectEqual(2, drawn.containers.len);
    try testing.expectEqual(4, drawn.boxes.len);
    try testing.expect(!drawn.containers[0].rect.overlaps(drawn.containers[1].rect));
    _ = try findText(&drawn, "next");
}

test "a long subgraph title ends with an ellipsis inside its box" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\flowchart TB
        \\  subgraph g["A very long subgraph title that does not fit in the width"]
        \\    A --> B
        \\  end
    , 30);
    const title = for (drawn.texts) |text| {
        if (std.mem.startsWith(u8, text.source, "A very long")) break text;
    } else return error.TestExpectedEqual;
    try testing.expectStringEndsWith(title.lines[0], "…");
    try testing.expect(measureBytes(title.lines[0]) <= title.rect.width);
}

test "a graph wraps its text and turns when it is too wide" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\flowchart LR
        \\  A["A very long node description that wraps cleanly"] --> B[Loop]
        \\  B --> A
    , 32);
    try testing.expect(drawn.cols <= 32);
    try testing.expect(drawn.texts[0].lines.len >= 2);
    try testing.expect(drawn.boxes[1].rect.row >= drawn.boxes[0].rect.bottom());
}

test "edges in both directions between two states do not share a line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\stateDiagram-v2
        \\Idle --> Running : start
        \\Running --> Idle : stop
    , 80);
    const start = try findText(&drawn, "start");
    const stop = try findText(&drawn, "stop");
    try testing.expectEqual(start.row, stop.row);
    try testing.expect(drawn.lines[0].points[0].x != drawn.lines[1].points[drawn.lines[1].points.len - 1].x);
}

test "each label of a node that loops to itself is shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "stateDiagram-v2\n", "stateDiagram-v2\ndirection LR\n" }) |header| {
        const source = try std.mem.concat(arena.allocator(), u8, &.{
            header, "A --> A : retry\nA --> A : tick\nA --> B : done\n",
        });
        const drawn = try layoutTest(arena.allocator(), source, 80);
        for ([_][]const u8{ "retry", "tick", "done" }) |label| _ = try findText(&drawn, label);
        try testing.expect(drawn.lines[0].reach > 0);
    }
}

test "a nested state is inside its parent, and a line to it ends at its border" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\stateDiagram-v2
        \\[*] --> Outer
        \\state Outer {
        \\  [*] --> Inner
        \\  state Inner {
        \\    a --> b
        \\  }
        \\}
        \\Outer --> [*]
    , 80);
    const outer = drawn.containers[0].rect;
    const inner = drawn.containers[1].rect;
    try testing.expect(inner.col > outer.col and inner.right() < outer.right());
    try testing.expect(inner.row > outer.row and inner.bottom() < outer.bottom());
    const points = drawn.lines[0].points;
    try testing.expectEqual(drawn.containers[0].frame().top, points[points.len - 1].y);
}

test "an edge that skips a layer passes beside the nodes in it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\flowchart TB
        \\  A --> B --> C
        \\  A --> C
        \\  C --> A
    , 80);
    const between = drawn.boxes[1].rect;
    for (drawn.lines[2..]) |line| {
        try testing.expect(line.points.len > 2);
        for (line.points[1 .. line.points.len - 1]) |point| {
            try testing.expect(point.x < @as(f32, @floatFromInt(between.col)) or
                point.x > @as(f32, @floatFromInt(between.right())));
        }
    }
}

test "nodes without edges continue on the next row" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(), "flowchart TB\n" ++
        "aaaaaaaa\nbbbbbbbb\ncccccccc\ndddddddd\neeeeeeee\nffffffff", 50);
    try testing.expect(drawn.cols <= 50);
    try testing.expect(drawn.boxes[5].rect.row > drawn.boxes[0].rect.row);
}

/// Returns the number of times that `line` moves across its axis.
fn bendCount(line: drawing.Line) usize {
    var count: usize = 0;
    for (line.points[1..], line.points[0 .. line.points.len - 1]) |to, from| {
        count += @intFromBool(across(to, line.axis) != across(from, line.axis));
    }
    return count;
}

test "edges bend only where a box or a label is in the way" {
    const cases = [_]struct { []const u8, []const usize }{
        .{ "flowchart TB\nA[Parse] -- tokens --> B{Valid?} ==> C([Run])\nB -->|no| D[Report]\n" ++
            "C --> C\nD --> A\nC --- E[(Store)]", &.{ 1, 1, 2, 0, 1, 0 } },
        .{ "flowchart LR\nA[Parse] -- tokens --> B{Valid?} ==> C([Run])\nB -->|no| D[Report]\n" ++
            "C --> C\nD --> A\nC --- E[(Store)]", &.{ 0, 1, 2, 0, 1, 0 } },
        .{ "stateDiagram-v2\n[*] --> Idle\nIdle --> Working : prompt\nWorking --> Idle : turn ends\n" ++
            "Working --> Working : tool call\nWorking --> Blocked : needs approval\nBlocked --> Working : approved\n" ++
            "Blocked --> Idle : denied\nIdle --> [*] : stop", &.{ 0, 1, 1, 0, 2, 1, 3, 2 } },
        .{ "flowchart TB\nA --> B --> C --> D\nA --> D", &.{ 0, 0, 0, 2 } },
    };
    for (cases) |case| {
        const source, const expected = case;
        errdefer std.debug.print("source: {s}\n", .{source});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const drawn = try layoutTest(arena.allocator(), source, 100);
        for (drawn.lines, expected, 0..) |line, most, i| {
            errdefer std.debug.print("edge {d} has {d} bends\n", .{ i, bendCount(line) });
            if (line.reach == 0) try testing.expect(bendCount(line) <= most);
        }
    }
}

test "top-down nodes pad even and odd labels symmetrically" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn = try layoutTest(arena.allocator(),
        \\stateDiagram-v2
        \\  [*] --> Idle
        \\  Idle --> Parsing
        \\  Parsing --> Cached
        \\  Cached --> Rendered
    , 80);
    try drawn.check();
    for (drawn.texts) |text| {
        const box = for (drawn.boxes) |b| {
            if (b.rect.overlaps(text.rect)) break b;
        } else continue;
        const left_pad = text.rect.col - box.rect.col;
        const right_pad = box.rect.right() - text.rect.right();
        try testing.expectEqual(left_pad, right_pad);
        try testing.expectEqual(@as(f32, 0), text.offset);
    }
}

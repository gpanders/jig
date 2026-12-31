//! Converts a drawing to filled and stroked paths, so that each vector
//! backend draws the same picture.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Role = @import("../protocol/content.zig").Role;
const drawing = @import("drawing.zig");
const Axis = drawing.Axis;
const Box = drawing.Box;
const Point = drawing.Point;

/// The size of a character cell in pixels.
pub const Cell = struct {
    width: f32,
    height: f32,

    /// Returns the factor that keeps strokes visible on dense screens.
    fn scale(self: Cell) f32 {
        return @max(1, self.height / 18);
    }
};

/// A color of the backend's theme, or a color that the diagram sets.
pub const Ink = union(enum) {
    background,
    surface,
    border,
    edge,
    role: Role,
    color: drawing.Color,
};

pub const Paint = struct {
    ink: Ink,
    alpha: f32,
};

pub const Stroke = struct {
    paint: Paint,
    width: f32,
    dashed: bool = false,
};

/// One step of a path, in pixels.
pub const Step = union(enum) {
    move: Point,
    line: Point,
    /// A cubic curve with two control points and an end point.
    curve: [3]Point,
    close,
};

pub const Path = struct {
    steps: []const Step,
    fill: ?Paint = null,
    stroke: ?Stroke = null,
};

/// Returns the paths of `drawn` from back to front. The backend draws the
/// texts in front of them.
pub fn build(arena: Allocator, drawn: *const drawing.Drawing, cell: Cell) Allocator.Error![]const Path {
    var scene: Scene = .{ .arena = arena, .cell = cell, .scale = cell.scale() };
    for (drawn.containers) |box| scene.colored = scene.colored or box.fill != null;
    for (drawn.containers) |box| try scene.addContainer(box);
    for (drawn.lines) |line| try scene.addLine(line);
    for (drawn.boxes) |box| try scene.addBox(box);
    for (drawn.texts) |text| try scene.addBacking(text);
    return scene.paths.items;
}

const PixelRect = struct { x: f32, y: f32, w: f32, h: f32 };

const Scene = struct {
    arena: Allocator,
    cell: Cell,
    scale: f32,
    /// Whether a container has a color, which boxes must hide.
    colored: bool = false,
    paths: std.ArrayList(Path) = .empty,

    fn add(self: *Scene, path: Path) Allocator.Error!void {
        try self.paths.append(self.arena, path);
    }

    fn pixels(self: *const Scene, point: Point) Point {
        return .{ .x = point.x * self.cell.width, .y = point.y * self.cell.height };
    }

    fn outline(self: *const Scene, box: Box) PixelRect {
        const frame = box.frame();
        const start = self.pixels(.{ .x = frame.left, .y = frame.top });
        const end = self.pixels(.{ .x = frame.right, .y = frame.bottom });
        return .{ .x = start.x, .y = start.y, .w = @max(1, end.x - start.x), .h = @max(1, end.y - start.y) };
    }

    fn strokeInk(box: Box, neutral: bool) Ink {
        if (box.stroke) |color| return .{ .color = color };
        return if (neutral) .border else .{ .role = box.role };
    }

    fn addContainer(self: *Scene, box: Box) Allocator.Error!void {
        const neutral = box.role == .muted or box.role == .normal;
        const ink = strokeInk(box, neutral);
        const rect = self.outline(box);
        const radius = @min(8 * self.scale, @min(rect.w, rect.h) / 4);
        const steps = try self.rounded(rect, radius, radius);
        if (box.kind == .region) {
            return self.add(.{ .steps = steps, .stroke = .{
                .paint = .{ .ink = ink, .alpha = 0.8 },
                .width = 1.1 * self.scale,
                .dashed = true,
            } });
        }
        if (box.fill) |color| return self.add(.{
            .steps = steps,
            .fill = .{ .ink = .{ .color = color }, .alpha = 1 },
            .stroke = .{ .paint = .{ .ink = ink, .alpha = 1 }, .width = 1.2 * self.scale },
        });
        if (self.colored) try self.add(.{ .steps = steps, .fill = .{ .ink = .background, .alpha = 1 } });
        try self.add(.{
            .steps = steps,
            .fill = if (neutral)
                .{ .ink = .surface, .alpha = 0.16 }
            else
                .{ .ink = .{ .role = box.role }, .alpha = 0.06 },
            .stroke = .{ .paint = .{ .ink = ink, .alpha = 0.5 }, .width = 1.2 * self.scale },
        });
        const header = @min(rect.h * 0.45, self.cell.height * 1.7);
        try self.add(.{
            .steps = try self.rounded(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = header }, radius, 0),
            .fill = if (neutral)
                .{ .ink = .{ .role = .accent }, .alpha = 0.08 }
            else
                .{ .ink = .{ .role = box.role }, .alpha = 0.1 },
        });
        try self.add(.{
            .steps = try self.arena.dupe(Step, &.{
                .{ .move = .{ .x = rect.x, .y = rect.y + header } },
                .{ .line = .{ .x = rect.x + rect.w, .y = rect.y + header } },
            }),
            .stroke = .{ .paint = .{ .ink = ink, .alpha = 0.28 }, .width = self.scale },
        });
    }

    fn addBox(self: *Scene, box: Box) Allocator.Error!void {
        const rect = self.outline(box);
        const shape = switch (box.kind) {
            .node => |shape| shape,
            .activation => {
                const steps = try self.rounded(rect, 2 * self.scale, 2 * self.scale);
                try self.add(.{ .steps = steps, .fill = .{ .ink = .background, .alpha = 1 } });
                return self.add(.{
                    .steps = steps,
                    .fill = .{ .ink = .{ .role = box.role }, .alpha = 0.35 },
                    .stroke = .{ .paint = .{ .ink = .{ .role = box.role }, .alpha = 0.86 }, .width = self.scale },
                });
            },
            .cluster, .region => return self.addContainer(box),
        };
        const least = @min(rect.w, rect.h);
        const steps = switch (shape) {
            .start, .stop, .choice, .bar => return self.addMarker(box, shape, rect),
            .diamond => try self.diamond(rect),
            .stadium, .circle => try self.rounded(rect, rect.h * 0.48, rect.h * 0.48),
            .rounded => try self.rounded(rect, @min(9 * self.scale, least * 0.35), @min(9 * self.scale, least * 0.35)),
            .note => try self.rounded(rect, 2 * self.scale, 2 * self.scale),
            .rect, .cylinder, .subroutine => blk: {
                const radius = @min(6 * self.scale, least * 0.28);
                break :blk try self.rounded(rect, radius, radius);
            },
        };
        const neutral = box.role == .normal;
        const ink = strokeInk(box, neutral);
        if (shape == .note or self.colored) {
            try self.add(.{ .steps = steps, .fill = .{ .ink = .background, .alpha = 1 } });
        }
        try self.add(.{
            .steps = steps,
            .fill = if (box.fill) |color|
                .{ .ink = .{ .color = color }, .alpha = 1 }
            else if (neutral)
                .{ .ink = .surface, .alpha = 0.42 }
            else
                .{ .ink = .{ .role = box.role }, .alpha = 0.12 },
            .stroke = .{
                .paint = .{ .ink = ink, .alpha = if (box.stroke == null) 0.86 else 1 },
                .width = 1.4 * self.scale,
            },
        });
    }

    fn addMarker(
        self: *Scene,
        box: Box,
        shape: @FieldType(Box.Kind, "node"),
        rect: PixelRect,
    ) Allocator.Error!void {
        const paint: Paint = if (box.fill orelse box.stroke) |color|
            .{ .ink = .{ .color = color }, .alpha = 1 }
        else
            .{ .ink = .{ .role = box.role }, .alpha = 0.86 };
        const stroke: Stroke = .{ .paint = paint, .width = 1.4 * self.scale };
        const size = @min(rect.w, rect.h);
        const square = centered(rect, size);
        switch (shape) {
            .start => try self.add(.{ .steps = try self.rounded(square, size / 2, size / 2), .fill = paint }),
            .stop => {
                try self.add(.{ .steps = try self.rounded(square, size / 2, size / 2), .stroke = stroke });
                const dot = centered(rect, size * 0.55);
                try self.add(.{ .steps = try self.rounded(dot, dot.w / 2, dot.w / 2), .fill = paint });
            },
            .choice => try self.add(.{ .steps = try self.diamond(square), .stroke = stroke }),
            else => try self.add(.{
                .steps = try self.rounded(rect, @min(rect.w, rect.h) / 2, @min(rect.w, rect.h) / 2),
                .fill = paint,
            }),
        }
    }

    fn centered(rect: PixelRect, size: f32) PixelRect {
        return .{ .x = rect.x + (rect.w - size) / 2, .y = rect.y + (rect.h - size) / 2, .w = size, .h = size };
    }

    const head_length: f32 = 8.0;
    const head_half: f32 = 3.4;
    const head_notch: f32 = 0.2;

    fn addLine(self: *Scene, line: drawing.Line) Allocator.Error!void {
        const arena = self.arena;
        const paint: Paint = if (line.color) |color|
            .{ .ink = .{ .color = color }, .alpha = 1 }
        else
            .{ .ink = .edge, .alpha = if (line.faint) 0.72 else 0.86 };
        const first = self.pixels(line.points[0]);
        const last = self.pixels(line.points[line.points.len - 1]);
        const stroke: Stroke = .{
            .paint = paint,
            .width = self.scale * @as(f32, if (line.stroke == .thick) 2.2 else if (line.faint) 1.2 else 1.45),
            .dashed = line.stroke == .dashed,
        };
        var steps: std.ArrayList(Step) = .empty;
        if (line.reach > 0) {
            const inward: Point = if (line.axis == .horizontal) .{ .x = -1, .y = 0 } else .{ .x = 0, .y = -1 };
            const start_trim = self.headTrim(line.start);
            const end_trim = self.headTrim(line.end);
            const start_pt = shift(first, inward, -start_trim);
            const end_pt = shift(last, inward, -end_trim);
            const reach = self.pixels(.{ .x = line.reach, .y = line.reach });
            const bulge: Point = if (line.axis == .horizontal)
                .{ .x = reach.x / 0.75, .y = 0 }
            else
                .{ .x = 0, .y = reach.y * 0.8 / 0.75 };
            try steps.append(arena, .{ .move = start_pt });
            try steps.append(arena, .{ .curve = .{
                .{ .x = start_pt.x + bulge.x, .y = start_pt.y + bulge.y },
                .{ .x = end_pt.x + bulge.x, .y = end_pt.y + bulge.y },
                end_pt,
            } });
            try self.add(.{ .steps = steps.items, .stroke = stroke });
            try self.addHead(line.end, last, inward, paint);
            return self.addHead(line.start, first, inward, paint);
        }

        const points = if (line.curve.len > 0) line.curve else line.points;
        const count = line.points.len;
        const start_dir = along(line.points[1], line.points[0], line.axis);
        const end_dir = along(line.points[count - 2], line.points[count - 1], line.axis);
        const start_trim = self.clampedTrim(line.start, points[0], points[1], line.axis);
        const end_trim = self.clampedTrim(line.end, points[points.len - 2], points[points.len - 1], line.axis);
        const start_neck = self.clampedNeck(line.start, points[0], points[1], line.axis);
        const end_neck = self.clampedNeck(line.end, points[points.len - 2], points[points.len - 1], line.axis);

        const start_pt = shift(first, start_dir, -start_trim);
        const end_pt = shift(last, end_dir, -end_trim);
        try steps.append(arena, .{ .move = start_pt });
        if (start_neck > start_trim) {
            try steps.append(arena, .{ .line = shift(first, start_dir, -start_neck) });
        }
        for (1..points.len) |i| {
            const from_px = if (i == 1)
                shift(first, start_dir, -@max(start_trim, start_neck))
            else
                self.pixels(points[i - 1]);
            const to_px = if (i + 1 == points.len)
                shift(last, end_dir, -@max(end_trim, end_neck))
            else
                self.pixels(points[i]);
            try steps.append(arena, self.bendSegment(points, i, from_px, to_px, line.axis));
        }
        if (end_neck > end_trim) {
            try steps.append(arena, .{ .line = end_pt });
        }
        try self.add(.{ .steps = steps.items, .stroke = stroke });
        try self.addHead(line.end, last, end_dir, paint);
        try self.addHead(line.start, first, start_dir, paint);
    }

    fn headTrim(self: *const Scene, head: drawing.Head) f32 {
        return switch (head) {
            .arrow => head_length * (1 - head_notch) * self.scale,
            .open => 1.2 * self.scale,
            .circle => 2 * head_half * self.scale,
            .none, .cross => 0,
        };
    }

    fn clampedTrim(self: *const Scene, head: drawing.Head, a: Point, b: Point, axis: Axis) f32 {
        const span = @abs(mainOf(self.pixels(b), axis) - mainOf(self.pixels(a), axis));
        return @min(self.headTrim(head), span * 0.4);
    }

    fn clampedNeck(self: *const Scene, head: drawing.Head, a: Point, b: Point, axis: Axis) f32 {
        if (head != .arrow) return 0;
        const from = self.pixels(a);
        const to = self.pixels(b);
        if (from.x == to.x or from.y == to.y) return 0;
        const span = @abs(mainOf(to, axis) - mainOf(from, axis));
        return @min(head_length * self.scale, span * 0.45);
    }

    fn shift(point: Point, direction: Point, amount: f32) Point {
        return .{ .x = point.x + direction.x * amount, .y = point.y + direction.y * amount };
    }

    /// Returns the curve from `from` to `to` for segment `i`. The curve follows
    /// `axis` at its ends and does not swing past its points.
    fn bendSegment(self: *const Scene, points: []const Point, i: usize, from: Point, to: Point, axis: Axis) Step {
        if (from.x == to.x or from.y == to.y) return .{ .line = to };
        const leave = slopeAt(points, i - 1, axis) * self.slopeRatio(axis);
        const enter = slopeAt(points, i, axis) * self.slopeRatio(axis);
        const main_span = mainOf(to, axis) - mainOf(from, axis);
        const leave_reach = main_span * (if (i == 1) @as(f32, 0.58) else 0.5);
        const enter_reach = main_span * (if (i + 1 == points.len) @as(f32, 0.58) else 0.5);
        return .{ .curve = .{
            advance(from, leave_reach, leave, axis),
            advance(to, -enter_reach, enter, axis),
            to,
        } };
    }

    fn slopeRatio(self: *const Scene, axis: Axis) f32 {
        return switch (axis) {
            .vertical => self.cell.width / self.cell.height,
            .horizontal => self.cell.height / self.cell.width,
        };
    }

    fn mainOf(point: Point, axis: Axis) f32 {
        return if (axis == .vertical) point.y else point.x;
    }

    fn crossOf(point: Point, axis: Axis) f32 {
        return if (axis == .vertical) point.x else point.y;
    }

    fn advance(point: Point, main: f32, slope: f32, axis: Axis) Point {
        return switch (axis) {
            .vertical => .{ .x = point.x + main * slope, .y = point.y + main },
            .horizontal => .{ .x = point.x + main, .y = point.y + main * slope },
        };
    }

    /// Returns how far a line moves across its axis for each cell along it.
    fn slopeAt(points: []const Point, i: usize, axis: Axis) f32 {
        if (i == 0 or i + 1 == points.len) return 0;
        const before = secant(points[i - 1], points[i], axis);
        const after = secant(points[i], points[i + 1], axis);
        if (before * after <= 0) return 0;
        const mean = 2 * before * after / (before + after);
        return std.math.clamp(mean, -drawing.slant_max, drawing.slant_max);
    }

    fn secant(from: Point, to: Point, axis: Axis) f32 {
        const main = mainOf(to, axis) - mainOf(from, axis);
        return if (main == 0) 0 else (crossOf(to, axis) - crossOf(from, axis)) / main;
    }

    /// Returns the direction from `from` to `to` along `axis`, with length one.
    fn along(from: Point, to: Point, axis: Axis) Point {
        return switch (axis) {
            .horizontal => .{ .x = if (to.x < from.x) -1 else 1, .y = 0 },
            .vertical => .{ .x = 0, .y = if (to.y < from.y) -1 else 1 },
        };
    }

    fn addHead(self: *Scene, head: drawing.Head, tip: Point, direction: Point, paint: Paint) Allocator.Error!void {
        const size = head_length * self.scale;
        const half = head_half * self.scale;
        const back = shift(tip, direction, -size);
        const notch = shift(tip, direction, -size * (1 - head_notch));
        const left: Point = .{ .x = back.x - direction.y * half, .y = back.y + direction.x * half };
        const right: Point = .{ .x = back.x + direction.y * half, .y = back.y - direction.x * half };
        const stroke: Stroke = .{ .paint = paint, .width = 1.45 * self.scale };
        switch (head) {
            .none => {},
            .arrow => try self.add(.{
                .steps = try self.arena.dupe(Step, &.{
                    .{ .move = tip },
                    .{ .line = left },
                    .{ .line = notch },
                    .{ .line = right },
                    .close,
                }),
                .fill = paint,
            }),
            .open => try self.add(.{
                .steps = try self.arena.dupe(Step, &.{ .{ .move = left }, .{ .line = tip }, .{ .line = right } }),
                .stroke = stroke,
            }),
            .circle => {
                const center = shift(tip, direction, -half);
                const rect: PixelRect = .{ .x = center.x - half, .y = center.y - half, .w = 2 * half, .h = 2 * half };
                try self.add(.{ .steps = try self.rounded(rect, half, half), .fill = paint });
            },
            .cross => {
                const above: Point = .{ .x = left.x + direction.x * 2 * half, .y = left.y + direction.y * 2 * half };
                const below: Point = .{ .x = right.x + direction.x * 2 * half, .y = right.y + direction.y * 2 * half };
                try self.add(.{
                    .steps = try self.arena.dupe(Step, &.{
                        .{ .move = left }, .{ .line = below }, .{ .move = right }, .{ .line = above },
                    }),
                    .stroke = stroke,
                });
            },
        }
    }

    fn addBacking(self: *Scene, text: drawing.Text) Allocator.Error!void {
        if (text.backing == .none) return;
        const start = self.pixels(.{ .x = @floatFromInt(text.rect.col), .y = @floatFromInt(text.rect.row) });
        const end = self.pixels(.{ .x = @floatFromInt(text.rect.right()), .y = @floatFromInt(text.rect.bottom()) });
        const pad = self.pixels(if (text.backing == .pill) .{ .x = 0.75, .y = 0.08 } else .{ .x = 0.45, .y = -0.08 });
        const rect: PixelRect = .{
            .x = start.x - pad.x,
            .y = start.y - pad.y,
            .w = end.x - start.x + 2 * pad.x,
            .h = end.y - start.y + 2 * pad.y,
        };
        try self.add(.{
            .steps = try self.rounded(rect, 4 * self.scale, 4 * self.scale),
            .fill = .{ .ink = .background, .alpha = 0.92 },
            .stroke = if (text.backing == .pill)
                .{ .paint = .{ .ink = .edge, .alpha = 0.6 }, .width = self.scale }
            else
                null,
        });
    }

    fn diamond(self: *Scene, rect: PixelRect) Allocator.Error![]const Step {
        const x = rect.x + rect.w / 2;
        const y = rect.y + rect.h / 2;
        return self.arena.dupe(Step, &.{
            .{ .move = .{ .x = x, .y = rect.y } },
            .{ .line = .{ .x = rect.x + rect.w, .y = y } },
            .{ .line = .{ .x = x, .y = rect.y + rect.h } },
            .{ .line = .{ .x = rect.x, .y = y } },
            .close,
        });
    }

    /// Returns a rectangle whose top and bottom corners have the given radii.
    fn rounded(self: *Scene, rect: PixelRect, top_radius: f32, bottom_radius: f32) Allocator.Error![]const Step {
        const control = 1 - 0.5522847;
        const most = @min(rect.w, rect.h) / 2;
        const t = @min(top_radius, most);
        const b = @min(bottom_radius, most);
        const x0 = rect.x;
        const y0 = rect.y;
        const x1 = rect.x + rect.w;
        const y1 = rect.y + rect.h;
        return self.arena.dupe(Step, &.{
            .{ .move = .{ .x = x0 + t, .y = y0 } },
            .{ .line = .{ .x = x1 - t, .y = y0 } },
            .{ .curve = .{
                .{ .x = x1 - t * control, .y = y0 },
                .{ .x = x1, .y = y0 + t * control },
                .{ .x = x1, .y = y0 + t },
            } },
            .{ .line = .{ .x = x1, .y = y1 - b } },
            .{ .curve = .{
                .{ .x = x1, .y = y1 - b * control },
                .{ .x = x1 - b * control, .y = y1 },
                .{ .x = x1 - b, .y = y1 },
            } },
            .{ .line = .{ .x = x0 + b, .y = y1 } },
            .{ .curve = .{
                .{ .x = x0 + b * control, .y = y1 },
                .{ .x = x0, .y = y1 - b * control },
                .{ .x = x0, .y = y1 - b },
            } },
            .{ .line = .{ .x = x0, .y = y0 + t } },
            .{ .curve = .{
                .{ .x = x0, .y = y0 + t * control },
                .{ .x = x0 + t * control, .y = y0 },
                .{ .x = x0 + t, .y = y0 },
            } },
            .close,
        });
    }
};

const testing = std.testing;

test "faint lifelines keep readable opacity and arrow strokes stop inside the arrowhead" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const lifeline: drawing.Line = .{
        .points = &.{ .{ .x = 5, .y = 3 }, .{ .x = 5, .y = 10 } },
        .axis = .vertical,
        .stroke = .dashed,
        .faint = true,
    };
    const curved: drawing.Line = .{
        .points = &.{ .{ .x = 2, .y = 2 }, .{ .x = 12, .y = 5 } },
        .axis = .vertical,
        .end = .arrow,
    };
    const drawn: drawing.Drawing = .{
        .cols = 20,
        .rows = 12,
        .lines = &.{ lifeline, curved },
    };

    const paths = try build(arena.allocator(), &drawn, .{ .width = 10, .height = 20 });
    try testing.expectEqual(@as(usize, 3), paths.len);

    const life_stroke = paths[0].stroke.?;
    try testing.expect(life_stroke.paint.alpha >= 0.7);
    try testing.expect(life_stroke.width >= 1.1);

    const curve_steps = paths[1].steps;
    const end_point = switch (curve_steps[curve_steps.len - 1]) {
        .line => |pt| pt,
        .curve => |pts| pts[2],
        else => unreachable,
    };
    const tip_y: f32 = 5 * 20;
    try testing.expect(end_point.y < tip_y - 3);

    const head_steps = paths[2].steps;
    try testing.expect(head_steps.len >= 5);
}

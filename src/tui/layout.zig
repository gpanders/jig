//! A tree of splits that divides the screen among panes.

const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

pub const Direction = enum { left, right, up, down };

pub const Rect = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,

    pub fn contains(self: Rect, col: u16, row: u16) bool {
        return col >= self.x and col - self.x < self.width and row >= self.y and row - self.y < self.height;
    }

    fn centerX2(self: Rect) u32 {
        return @as(u32, self.x) * 2 + self.width;
    }

    fn centerY2(self: Rect) u32 {
        return @as(u32, self.y) * 2 + self.height;
    }
};

/// The smallest pane after a drag or a new split. Its height fits a bar, four
/// transcript rows and a prompt box of one line.
pub const min_pane: vxfw.Size = .{
    .width = 20,
    .height = 1 + 4 + 3,
};

/// A tree of nested `SplitView`s with leaves of type `Leaf`.
pub fn Tree(comptime Leaf: type) type {
    return struct {
        const Self = @This();

        root: *Node,

        pub const Node = struct {
            parent: ?*Node = null,
            content: union(enum) {
                leaf: Leaf,
                split: Split,
            },

            fn widget(self: *Node) vxfw.Widget {
                return .{ .userdata = self, .drawFn = typeErasedDrawFn };
            }

            fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
                const self: *Node = @ptrCast(@alignCast(ptr));
                switch (self.content) {
                    .leaf => return .{
                        .size = ctx.max.size(),
                        .widget = self.widget(),
                        .buffer = &.{},
                        .children = &.{},
                    },
                    .split => |*parts| {
                        parts.setMinSize();
                        return parts.view.widget().draw(ctx);
                    },
                }
            }
        };

        pub const Split = struct {
            view: vxfw.SplitView,
            first: *Node,
            second: *Node,

            fn length(self: *const Split, size: vxfw.Size) u16 {
                return switch (self.view.direction) {
                    .row => size.width,
                    .column => size.height,
                };
            }

            /// Keeps room for the panes on each side.
            fn setMinSize(self: *Split) void {
                self.view.min_size = .{
                    .first = self.length(minSize(self.first)),
                    .second = self.length(minSize(self.second)),
                };
            }
        };

        pub const Placed = struct {
            leaf: Leaf,
            rect: Rect,
        };

        pub fn init(gpa: std.mem.Allocator, leaf: Leaf) std.mem.Allocator.Error!Self {
            const node = try gpa.create(Node);
            node.* = .{ .content = .{ .leaf = leaf } };
            return .{ .root = node };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            destroy(gpa, self.root);
            self.* = undefined;
        }

        fn destroy(gpa: std.mem.Allocator, node: *Node) void {
            switch (node.content) {
                .leaf => {},
                .split => |parts| {
                    destroy(gpa, parts.first);
                    destroy(gpa, parts.second);
                },
            }
            gpa.destroy(node);
        }

        pub fn widget(self: *const Self) vxfw.Widget {
            return self.root.widget();
        }

        /// Divides the space of `target` equally with `added`, which goes after it.
        pub fn split(
            self: *Self,
            gpa: std.mem.Allocator,
            target: Leaf,
            added: Leaf,
            direction: vxfw.SplitView.Direction,
        ) !void {
            const first = find(self.root, target) orelse return error.NotFound;
            const second = try gpa.create(Node);
            errdefer gpa.destroy(second);
            const node = try gpa.create(Node);
            self.replace(first, node);
            first.parent = node;
            second.* = .{ .parent = node, .content = .{ .leaf = added } };
            node.content = .{ .split = .{
                .view = .{
                    .first = first.widget(),
                    .second = second.widget(),
                    .direction = direction,
                    .separator = direction == .row,
                },
                .first = first,
                .second = second,
            } };
        }

        /// Removes `leaf`. The other side of its split takes the space. The last leaf stays.
        pub fn remove(self: *Self, gpa: std.mem.Allocator, leaf: Leaf) void {
            const node = find(self.root, leaf) orelse return;
            const parent = node.parent orelse return;
            const parts = parent.content.split;
            self.replace(parent, if (parts.first == node) parts.second else parts.first);
            gpa.destroy(parent);
            gpa.destroy(node);
        }

        /// Puts `new` where `old` is.
        fn replace(self: *Self, old: *Node, new: *Node) void {
            new.parent = old.parent;
            const parent = old.parent orelse {
                self.root = new;
                return;
            };
            const parts = &parent.content.split;
            if (parts.first == old) {
                parts.first = new;
                parts.view.first = new.widget();
            } else {
                parts.second = new;
                parts.view.second = new.widget();
            }
        }

        fn find(node: *Node, leaf: Leaf) ?*Node {
            return switch (node.content) {
                .leaf => |value| if (value == leaf) node else null,
                .split => |parts| find(parts.first, leaf) orelse find(parts.second, leaf),
            };
        }

        /// The size that fits every leaf of `node`.
        fn minSize(node: *const Node) vxfw.Size {
            const parts = switch (node.content) {
                .leaf => return min_pane,
                .split => |parts| parts,
            };
            const first = minSize(parts.first);
            const second = minSize(parts.second);
            const separator: u16 = @intFromBool(parts.view.separator);
            return switch (parts.view.direction) {
                .row => .{
                    .width = first.width +| second.width +| separator,
                    .height = @max(first.height, second.height),
                },
                .column => .{
                    .width = @max(first.width, second.width),
                    .height = first.height +| second.height +| separator,
                },
            };
        }

        pub fn count(self: *const Self) u16 {
            return countIn(self.root);
        }

        fn countIn(node: *const Node) u16 {
            return switch (node.content) {
                .leaf => 1,
                .split => |parts| countIn(parts.first) + countIn(parts.second),
            };
        }

        pub fn contains(self: *const Self, leaf: Leaf) bool {
            return find(self.root, leaf) != null;
        }

        /// The leaves in order, first to last.
        pub fn leaves(self: *const Self, gpa: std.mem.Allocator) ![]Leaf {
            var out: std.ArrayList(Leaf) = .empty;
            errdefer out.deinit(gpa);
            try collect(gpa, self.root, &out);
            return out.toOwnedSlice(gpa);
        }

        fn collect(gpa: std.mem.Allocator, node: *const Node, out: *std.ArrayList(Leaf)) !void {
            switch (node.content) {
                .leaf => |leaf| try out.append(gpa, leaf),
                .split => |parts| {
                    try collect(gpa, parts.first, out);
                    try collect(gpa, parts.second, out);
                },
            }
        }

        /// The splits of the tree, each before the ones inside it.
        pub fn splits(self: *const Self, gpa: std.mem.Allocator) ![]*vxfw.SplitView {
            var out: std.ArrayList(*vxfw.SplitView) = .empty;
            errdefer out.deinit(gpa);
            try collectSplits(gpa, self.root, &out);
            return out.toOwnedSlice(gpa);
        }

        fn collectSplits(gpa: std.mem.Allocator, node: *Node, out: *std.ArrayList(*vxfw.SplitView)) !void {
            switch (node.content) {
                .leaf => {},
                .split => |*parts| {
                    try out.append(gpa, &parts.view);
                    try collectSplits(gpa, parts.first, out);
                    try collectSplits(gpa, parts.second, out);
                },
            }
        }

        /// Shows only `leaf`, or every leaf when null.
        pub fn zoom(self: *Self, leaf: ?Leaf) void {
            clearZoom(self.root);
            var node = find(self.root, leaf orelse return) orelse return;
            while (node.parent) |parent| : (node = parent) {
                const parts = &parent.content.split;
                parts.view.zoomed = if (parts.first == node) .first else .second;
            }
        }

        /// Ends the hover and drag of every split.
        pub fn clearMouse(self: *Self) void {
            clearMouseIn(self.root);
        }

        fn clearMouseIn(node: *Node) void {
            switch (node.content) {
                .leaf => {},
                .split => |*parts| {
                    parts.view.drag = .none;
                    parts.view.hovered = false;
                    clearMouseIn(parts.first);
                    clearMouseIn(parts.second);
                },
            }
        }

        fn clearZoom(node: *Node) void {
            switch (node.content) {
                .leaf => {},
                .split => |*parts| {
                    parts.view.zoomed = null;
                    clearZoom(parts.first);
                    clearZoom(parts.second);
                },
            }
        }

        /// The area of each visible leaf within `area`, in leaf order. A split
        /// without space is not drawn, so its leaves get an empty area.
        pub fn place(self: *const Self, gpa: std.mem.Allocator, area: Rect) ![]Placed {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const size: vxfw.Size = .{ .width = area.width, .height = area.height };
            _ = try self.widget().draw(.{
                .arena = arena.allocator(),
                .min = size,
                .max = .fromSize(size),
                .now = .zero,
                .cell_size = .{ .width = 0, .height = 0 },
            });
            var out: std.ArrayList(Placed) = .empty;
            errdefer out.deinit(gpa);
            try placeNode(gpa, self.root, area, &out);
            return out.toOwnedSlice(gpa);
        }

        fn placeNode(gpa: std.mem.Allocator, node: *const Node, area: Rect, out: *std.ArrayList(Placed)) !void {
            const parts = switch (node.content) {
                .leaf => |leaf| return out.append(gpa, .{ .leaf = leaf, .rect = area }),
                .split => |parts| parts,
            };
            if (parts.view.zoomed) |side| return placeNode(gpa, switch (side) {
                .first => parts.first,
                .second => parts.second,
            }, area, out);
            var first = area;
            var second = area;
            if (area.width > 0 and area.height > 0) if (parts.view.layout) |placed| {
                const start = placed.first + @intFromBool(parts.view.separator);
                switch (parts.view.direction) {
                    .row => {
                        first.width = placed.first;
                        second.x += start;
                        second.width = placed.total - placed.first;
                    },
                    .column => {
                        first.height = placed.first;
                        second.y += start;
                        second.height = placed.total - placed.first;
                    },
                }
            };
            try placeNode(gpa, parts.first, first, out);
            try placeNode(gpa, parts.second, second, out);
        }
    };
}

/// The index of the rect next to `placed[from]` in `direction`: the nearest
/// one that overlaps it across the direction. Null when none is there.
pub fn neighbor(rects: []const Rect, from: usize, direction: Direction) ?usize {
    const here = rects[from];
    var best: ?usize = null;
    var best_distance: u32 = std.math.maxInt(u32);
    for (rects, 0..) |rect, index| {
        if (index == from) continue;
        const beyond = switch (direction) {
            .left => @as(u32, rect.x) + rect.width <= here.x,
            .right => rect.x >= @as(u32, here.x) + here.width,
            .up => @as(u32, rect.y) + rect.height <= here.y,
            .down => rect.y >= @as(u32, here.y) + here.height,
        };
        if (!beyond) continue;
        const overlaps = switch (direction) {
            .left, .right => rect.y < @as(u32, here.y) + here.height and here.y < @as(u32, rect.y) + rect.height,
            .up, .down => rect.x < @as(u32, here.x) + here.width and here.x < @as(u32, rect.x) + rect.width,
        };
        if (!overlaps) continue;
        const distance = switch (direction) {
            .left, .right => absDiff(rect.centerX2(), here.centerX2()) * 4 + absDiff(rect.centerY2(), here.centerY2()),
            .up, .down => absDiff(rect.centerY2(), here.centerY2()) * 4 + absDiff(rect.centerX2(), here.centerX2()),
        };
        if (distance < best_distance) {
            best = index;
            best_distance = distance;
        }
    }
    return best;
}

fn absDiff(a: u32, b: u32) u32 {
    return if (a > b) a - b else b - a;
}

const TestTree = Tree(u8);

fn rectsOf(gpa: std.mem.Allocator, tree: *const TestTree, area: Rect) ![]Rect {
    const placed = try tree.place(gpa, area);
    defer gpa.free(placed);
    const rects = try gpa.alloc(Rect, placed.len);
    for (placed, rects) |entry, *rect| rect.* = entry.rect;
    return rects;
}

test "a vertical split puts two panes side by side with a gap" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .row);
    const placed = try tree.place(testing.allocator, .{ .x = 0, .y = 0, .width = 81, .height = 20 });
    defer testing.allocator.free(placed);
    try testing.expectEqual(2, placed.len);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 40, .height = 20 }, placed[0].rect);
    try testing.expectEqual(Rect{ .x = 41, .y = 0, .width = 40, .height = 20 }, placed[1].rect);
}

test "splitting a pane again halves it and leaves the other panes alone" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .column);
    try tree.split(testing.allocator, 1, 3, .column);
    try tree.split(testing.allocator, 3, 4, .row);
    const order = try tree.leaves(testing.allocator);
    defer testing.allocator.free(order);
    try testing.expectEqualSlices(u8, &.{ 1, 3, 4, 2 }, order);
    try testing.expectEqual(4, tree.count());
    const placed = try tree.place(testing.allocator, .{ .x = 0, .y = 1, .width = 81, .height = 40 });
    defer testing.allocator.free(placed);
    try testing.expectEqual(Rect{ .x = 0, .y = 1, .width = 81, .height = 10 }, placed[0].rect);
    try testing.expectEqual(Rect{ .x = 0, .y = 11, .width = 40, .height = 10 }, placed[1].rect);
    try testing.expectEqual(Rect{ .x = 41, .y = 11, .width = 40, .height = 10 }, placed[2].rect);
    try testing.expectEqual(Rect{ .x = 0, .y = 21, .width = 81, .height = 20 }, placed[3].rect);
}

test "removing a pane gives its space to the other side of its split" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .column);
    try tree.split(testing.allocator, 2, 3, .row);
    const area: Rect = .{ .x = 0, .y = 0, .width = 81, .height = 40 };
    tree.remove(testing.allocator, 1);
    const pair = try rectsOf(testing.allocator, &tree, area);
    defer testing.allocator.free(pair);
    try testing.expectEqualSlices(Rect, &.{
        .{ .x = 0, .y = 0, .width = 40, .height = 40 },
        .{ .x = 41, .y = 0, .width = 40, .height = 40 },
    }, pair);
    tree.remove(testing.allocator, 3);
    tree.remove(testing.allocator, 2);
    const last = try rectsOf(testing.allocator, &tree, area);
    defer testing.allocator.free(last);
    try testing.expectEqualSlices(Rect, &.{area}, last);
}

test "a zoomed pane takes the whole area until the zoom ends" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .row);
    try tree.split(testing.allocator, 2, 3, .column);
    const area: Rect = .{ .x = 0, .y = 1, .width = 81, .height = 40 };
    tree.zoom(3);
    const zoomed = try tree.place(testing.allocator, area);
    defer testing.allocator.free(zoomed);
    try testing.expectEqualSlices(TestTree.Placed, &.{.{ .leaf = 3, .rect = area }}, zoomed);
    tree.zoom(null);
    const all = try tree.place(testing.allocator, area);
    defer testing.allocator.free(all);
    try testing.expectEqual(3, all.len);
}

test "focus moves to the nearest pane in a direction" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .row);
    try tree.split(testing.allocator, 2, 3, .column);
    const rects = try rectsOf(testing.allocator, &tree, .{ .x = 0, .y = 0, .width = 81, .height = 20 });
    defer testing.allocator.free(rects);
    try testing.expectEqual(@as(?usize, 1), neighbor(rects, 0, .right));
    try testing.expectEqual(@as(?usize, 0), neighbor(rects, 2, .left));
    try testing.expectEqual(@as(?usize, 2), neighbor(rects, 1, .down));
    try testing.expectEqual(@as(?usize, 1), neighbor(rects, 2, .up));
    try testing.expectEqual(@as(?usize, null), neighbor(rects, 0, .left));
    try testing.expectEqual(@as(?usize, null), neighbor(rects, 0, .up));
}

test "panes stay inside an area too small for them, and all get a place" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .row);
    try tree.split(testing.allocator, 2, 3, .column);
    try tree.split(testing.allocator, 3, 4, .row);
    for (0..45) |width| for (0..18) |height| {
        const area: Rect = .{ .x = 10, .y = 1, .width = @intCast(width), .height = @intCast(height) };
        const placed = try tree.place(testing.allocator, area);
        defer testing.allocator.free(placed);
        try testing.expectEqual(4, placed.len);
        for (placed) |entry| {
            try testing.expect(entry.rect.x >= area.x and entry.rect.y >= area.y);
            try testing.expect(entry.rect.x + entry.rect.width <= area.x + area.width);
            try testing.expect(entry.rect.y + entry.rect.height <= area.y + area.height);
        }
    };
}

test "a split keeps room for every pane inside each side" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .row);
    try tree.split(testing.allocator, 2, 3, .row);
    const area: Rect = .{ .x = 0, .y = 0, .width = 101, .height = 20 };
    const views = try tree.splits(testing.allocator);
    defer testing.allocator.free(views);
    for ([_]f32{ 0, 1 }, [_]u16{ 20, 59 }) |ratio, width| {
        views[0].size = .{ .ratio = ratio };
        const rects = try rectsOf(testing.allocator, &tree, area);
        defer testing.allocator.free(rects);
        try testing.expectEqual(width, rects[0].width);
        for (rects) |rect| try testing.expect(rect.width >= min_pane.width);
    }
}

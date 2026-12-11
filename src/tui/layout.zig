//! A tree of splits that divides the screen among panes.

const std = @import("std");
const testing = std.testing;

pub const Axis = enum {
    /// Side by side.
    vertical,
    /// One above the other.
    horizontal,
};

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

/// Columns between two panes side by side.
pub const gap = 1;

/// A split tree with leaves of type `Leaf`. Children of a split share its
/// area according to their weights (equal by default).
pub fn Tree(comptime Leaf: type) type {
    return struct {
        const Self = @This();

        pub const default_weight: u32 = 1000;

        root: *Node,

        pub const Node = union(enum) {
            leaf: Leaf,
            split: Split,
        };

        pub const Split = struct {
            axis: Axis,
            children: std.ArrayList(*Node) = .empty,
            weights: std.ArrayList(u32) = .empty,
        };

        pub const Placed = struct {
            leaf: Leaf,
            rect: Rect,
        };

        pub const Divider = struct {
            node: *Node,
            index: usize,
            axis: Axis,
            rect: Rect,
            pair_start: u16,
            pair_size: u16,
            left_min: u16,
            right_min: u16,
        };

        /// Maximum nesting depth of splits in the tree.
        pub const max_depth: usize = 128;

        const Frame = struct {
            node: *Node,
            next: usize = 0,
        };

        const ConstFrame = struct {
            node: *const Node,
            next: usize = 0,
        };

        const PlaceFrame = struct {
            node: *Node,
            area: Rect,
            total: u16,
            shares: u16,
            equal: bool,
            weight_sum: u64,
            weight_used: u64 = 0,
            used: u16 = 0,
            offset: u16 = 0,
            next: usize = 0,

            fn init(node: *Node, area: Rect) PlaceFrame {
                const parts = node.split;
                const shares: u16 = @intCast(parts.children.items.len);
                std.debug.assert(shares > 0);
                std.debug.assert(parts.weights.items.len == shares);
                const gaps: u16 = if (parts.axis == .vertical) gap *| (shares -| 1) else 0;
                const total = (if (parts.axis == .vertical) area.width else area.height) -| gaps;
                const first = parts.weights.items[0];
                var equal = true;
                var weight_sum: u64 = 0;
                for (parts.weights.items) |w| {
                    std.debug.assert(w > 0);
                    if (w != first) equal = false;
                    weight_sum += w;
                }
                return .{
                    .node = node,
                    .area = area,
                    .total = total,
                    .shares = shares,
                    .equal = equal,
                    .weight_sum = weight_sum,
                };
            }

            fn childSize(self: *PlaceFrame, index: usize) u16 {
                const at: u16 = @intCast(index);
                if (self.equal) {
                    return self.total / self.shares + @intFromBool(at < self.total % self.shares);
                }
                const next_weight = self.weight_used + self.node.split.weights.items[index];
                const next_end: u16 = if (index + 1 == self.shares)
                    self.total
                else
                    @intCast((@as(u64, self.total) * next_weight + self.weight_sum / 2) / self.weight_sum);
                const size = next_end -| self.used;
                self.used = next_end;
                self.weight_used = next_weight;
                return size;
            }

            fn peekSize(self: *const PlaceFrame, index: usize) u16 {
                var copy = self.*;
                return copy.childSize(index);
            }

            fn childRect(self: *const PlaceFrame, size: u16) Rect {
                return switch (self.node.split.axis) {
                    .vertical => .{
                        .x = self.area.x +| @min(self.offset, self.area.width),
                        .y = self.area.y,
                        .width = size,
                        .height = self.area.height,
                    },
                    .horizontal => .{
                        .x = self.area.x,
                        .y = self.area.y +| @min(self.offset, self.area.height),
                        .width = self.area.width,
                        .height = size,
                    },
                };
            }
        };

        pub fn init(gpa: std.mem.Allocator, leaf: Leaf) std.mem.Allocator.Error!Self {
            const node = try gpa.create(Node);
            node.* = .{ .leaf = leaf };
            return .{ .root = node };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            destroy(gpa, self.root);
            self.* = undefined;
        }

        fn destroy(gpa: std.mem.Allocator, root: *Node) void {
            if (root.* == .leaf) {
                gpa.destroy(root);
                return;
            }
            var stack: [max_depth]Frame = undefined;
            var depth: usize = 1;
            stack[0] = .{ .node = root };
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const children = &frame.node.split.children;
                if (frame.next >= children.items.len) {
                    const node = frame.node;
                    depth -= 1;
                    node.split.children.deinit(gpa);
                    node.split.weights.deinit(gpa);
                    gpa.destroy(node);
                    continue;
                }
                const child = children.items[frame.next];
                frame.next += 1;
                switch (child.*) {
                    .leaf => gpa.destroy(child),
                    .split => {
                        std.debug.assert(depth < max_depth);
                        stack[depth] = .{ .node = child };
                        depth += 1;
                    },
                }
            }
        }

        /// Places `added` after `target` along `axis`. A split of the same
        /// axis gains a child. Otherwise `target` becomes a split of the two.
        pub fn split(self: *Self, gpa: std.mem.Allocator, target: Leaf, added: Leaf, axis: Axis) !void {
            const found = self.find(target) orelse return error.NotFound;
            const same_axis = if (found.parent) |parent| parent.split.axis == axis else false;
            if (!same_axis and found.depth >= max_depth) return error.MaxDepth;
            const leaf = try gpa.create(Node);
            leaf.* = .{ .leaf = added };
            errdefer gpa.destroy(leaf);
            if (same_axis) {
                const parent_split = &found.parent.?.split;
                const weights = &parent_split.weights;
                const all_equal = allWeightsEqual(weights.items);
                const cur = weights.items[found.index];
                const new_w: u32 = if (all_equal) cur else @max(1, cur / 2);
                const kept_w: u32 = if (all_equal) cur else @max(1, cur -| new_w);
                try parent_split.children.ensureUnusedCapacity(gpa, 1);
                try weights.ensureUnusedCapacity(gpa, 1);
                parent_split.children.insertAssumeCapacity(found.index + 1, leaf);
                weights.items[found.index] = kept_w;
                weights.insertAssumeCapacity(found.index + 1, new_w);
                return;
            }
            const moved = try gpa.create(Node);
            errdefer gpa.destroy(moved);
            moved.* = found.node.*;
            var children: std.ArrayList(*Node) = .empty;
            errdefer children.deinit(gpa);
            try children.appendSlice(gpa, &.{ moved, leaf });
            var weights: std.ArrayList(u32) = .empty;
            errdefer weights.deinit(gpa);
            try weights.appendSlice(gpa, &.{ default_weight, default_weight });
            found.node.* = .{ .split = .{ .axis = axis, .children = children, .weights = weights } };
        }

        fn allWeightsEqual(weights: []const u32) bool {
            if (weights.len <= 1) return true;
            for (weights[1..]) |w| if (w != weights[0]) return false;
            return true;
        }

        pub fn remove(self: *Self, gpa: std.mem.Allocator, leaf: Leaf) void {
            const found = self.find(leaf) orelse return;
            const parent = found.parent orelse return;
            const children = &parent.split.children;
            gpa.destroy(children.orderedRemove(found.index));
            _ = parent.split.weights.orderedRemove(found.index);
            if (children.items.len > 1) return;
            const only = children.items[0];
            children.deinit(gpa);
            parent.split.weights.deinit(gpa);
            parent.* = only.*;
            gpa.destroy(only);
            if (parent.* != .split) return;
            const above = parentIn(self.root, parent) orelse return;
            const outer = &above.node.split;
            if (outer.axis != parent.split.axis) return;
            const inner_children = parent.split.children.items;
            const inner_weights = parent.split.weights.items;
            const extra = inner_children.len -| 1;
            outer.children.ensureUnusedCapacity(gpa, extra) catch return;
            outer.weights.ensureUnusedCapacity(gpa, extra) catch return;
            const preserve_equal = allWeightsEqual(outer.weights.items) and allWeightsEqual(inner_weights);
            const slot_weight = outer.weights.items[above.index];
            var inner_sum: u64 = 0;
            for (inner_weights) |w| inner_sum += w;
            outer.children.replaceRangeAssumeCapacity(above.index, 1, inner_children);
            outer.weights.replaceRangeAssumeCapacity(above.index, 1, inner_weights);
            if (preserve_equal) {
                @memset(outer.weights.items[above.index .. above.index + inner_weights.len], slot_weight);
            } else if (inner_sum > 0) {
                for (outer.weights.items[above.index .. above.index + inner_weights.len]) |*w| {
                    const scaled = (@as(u64, w.*) * slot_weight + inner_sum / 2) / inner_sum;
                    w.* = @intCast(@max(1, @min(scaled, std.math.maxInt(u32))));
                }
            }
            parent.split.children.deinit(gpa);
            parent.split.weights.deinit(gpa);
            gpa.destroy(parent);
        }

        /// The split that holds `child`, and its index there.
        fn parentIn(root: *Node, child: *const Node) ?struct { node: *Node, index: usize } {
            if (root.* != .split) return null;
            var stack: [max_depth]Frame = undefined;
            var depth: usize = 1;
            stack[0] = .{ .node = root };
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const items = frame.node.split.children.items;
                if (frame.next >= items.len) {
                    depth -= 1;
                    continue;
                }
                const at = frame.next;
                frame.next += 1;
                const each = items[at];
                if (each == child) return .{ .node = frame.node, .index = at };
                if (each.* == .split) {
                    std.debug.assert(depth < max_depth);
                    stack[depth] = .{ .node = each };
                    depth += 1;
                }
            }
            return null;
        }

        /// The number of leaves.
        pub fn count(self: *const Self) u16 {
            return countIn(self.root);
        }

        fn countIn(root: *const Node) u16 {
            if (root.* == .leaf) return 1;
            var stack: [max_depth]ConstFrame = undefined;
            var depth: usize = 1;
            stack[0] = .{ .node = root };
            var total: u16 = 0;
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const items = frame.node.split.children.items;
                if (frame.next >= items.len) {
                    depth -= 1;
                    continue;
                }
                const child = items[frame.next];
                frame.next += 1;
                switch (child.*) {
                    .leaf => total += 1,
                    .split => {
                        std.debug.assert(depth < max_depth);
                        stack[depth] = .{ .node = child };
                        depth += 1;
                    },
                }
            }
            return total;
        }

        /// Whether `leaf` is in the tree.
        pub fn contains(self: *const Self, leaf: Leaf) bool {
            return self.find(leaf) != null;
        }

        /// The leaves in order, first to last.
        pub fn leaves(self: *const Self, gpa: std.mem.Allocator) ![]Leaf {
            var out: std.ArrayList(Leaf) = .empty;
            errdefer out.deinit(gpa);
            try collect(gpa, self.root, &out);
            return out.toOwnedSlice(gpa);
        }

        fn collect(gpa: std.mem.Allocator, root: *const Node, out: *std.ArrayList(Leaf)) !void {
            if (root.* == .leaf) return out.append(gpa, root.leaf);
            var stack: [max_depth]ConstFrame = undefined;
            var depth: usize = 1;
            stack[0] = .{ .node = root };
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const items = frame.node.split.children.items;
                if (frame.next >= items.len) {
                    depth -= 1;
                    continue;
                }
                const child = items[frame.next];
                frame.next += 1;
                switch (child.*) {
                    .leaf => |leaf| try out.append(gpa, leaf),
                    .split => {
                        std.debug.assert(depth < max_depth);
                        stack[depth] = .{ .node = child };
                        depth += 1;
                    },
                }
            }
        }

        /// The area of each leaf within `area`, in leaf order.
        pub fn place(self: *const Self, gpa: std.mem.Allocator, area: Rect) ![]Placed {
            var out: std.ArrayList(Placed) = .empty;
            errdefer out.deinit(gpa);
            try placeNode(gpa, self.root, area, &out);
            return out.toOwnedSlice(gpa);
        }

        fn placeNode(gpa: std.mem.Allocator, root: *Node, area: Rect, out: *std.ArrayList(Placed)) !void {
            if (root.* == .leaf) return out.append(gpa, .{ .leaf = root.leaf, .rect = area });
            var stack: [max_depth]PlaceFrame = undefined;
            var depth: usize = 1;
            stack[0] = .init(root, area);
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const parts = frame.node.split;
                if (frame.next >= parts.children.items.len) {
                    depth -= 1;
                    continue;
                }
                const index = frame.next;
                frame.next += 1;
                const size = frame.childSize(index);
                const rect = frame.childRect(size);
                const step = size +| @as(u16, if (parts.axis == .vertical and index + 1 < frame.shares) gap else 0);
                frame.offset +|= step;
                const child = parts.children.items[index];
                switch (child.*) {
                    .leaf => |leaf| try out.append(gpa, .{ .leaf = leaf, .rect = rect }),
                    .split => {
                        std.debug.assert(depth < max_depth);
                        stack[depth] = .init(child, rect);
                        depth += 1;
                    },
                }
            }
        }

        /// Minimum cells needed by `node` along `axis`.
        pub fn minExtent(node: *const Node, axis: Axis, min_w: u16, min_h: u16) u16 {
            const leaf_min = if (axis == .vertical) min_w else min_h;
            if (node.* == .leaf) return leaf_min;
            const FrameMin = struct { node: *const Node, next: usize = 0, acc: u16 = 0 };
            var stack: [max_depth]FrameMin = undefined;
            var depth: usize = 1;
            stack[0] = .{ .node = node };
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const parts = frame.node.split;
                if (frame.next >= parts.children.items.len) {
                    const count_u16: u16 = @intCast(parts.children.items.len);
                    const gaps: u16 = if (parts.axis == .vertical and axis == .vertical) gap *| (count_u16 -| 1) else 0;
                    const value = frame.acc +| gaps;
                    depth -= 1;
                    if (depth == 0) return value;
                    const above = &stack[depth - 1];
                    if (above.node.split.axis == axis) above.acc +|= value else above.acc = @max(above.acc, value);
                    continue;
                }
                const child = parts.children.items[frame.next];
                frame.next += 1;
                switch (child.*) {
                    .leaf => {
                        if (parts.axis == axis) frame.acc +|= leaf_min else frame.acc = @max(frame.acc, leaf_min);
                    },
                    .split => {
                        std.debug.assert(depth < max_depth);
                        stack[depth] = .{ .node = child };
                        depth += 1;
                    },
                }
            }
            return leaf_min;
        }

        /// Returns the split divider under `(col, row)` within `area`, or null.
        pub fn dividerAt(self: *const Self, area: Rect, col: u16, row: u16, min_w: u16, min_h: u16) ?Divider {
            if (self.root.* == .leaf) return null;
            var stack: [max_depth]PlaceFrame = undefined;
            var depth: usize = 1;
            stack[0] = .init(self.root, area);
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const parts = frame.node.split;
                if (frame.next >= parts.children.items.len) {
                    depth -= 1;
                    continue;
                }
                const index = frame.next;
                frame.next += 1;
                const size = frame.childSize(index);
                const rect = frame.childRect(size);
                const step = size +| @as(u16, if (parts.axis == .vertical and index + 1 < frame.shares) gap else 0);
                frame.offset +|= step;
                if (index + 1 < frame.shares) {
                    const div_rect: Rect = switch (parts.axis) {
                        .vertical => .{
                            .x = rect.x +| rect.width,
                            .y = frame.area.y,
                            .width = gap,
                            .height = frame.area.height,
                        },
                        .horizontal => .{
                            .x = frame.area.x,
                            .y = rect.y +| rect.height,
                            .width = frame.area.width,
                            .height = 1,
                        },
                    };
                    if (div_rect.contains(col, row)) {
                        const next_size = frame.peekSize(index + 1);
                        return .{
                            .node = frame.node,
                            .index = index,
                            .axis = parts.axis,
                            .rect = div_rect,
                            .pair_start = if (parts.axis == .vertical) rect.x else rect.y,
                            .pair_size = size +| next_size,
                            .left_min = minExtent(parts.children.items[index], parts.axis, min_w, min_h),
                            .right_min = minExtent(parts.children.items[index + 1], parts.axis, min_w, min_h),
                        };
                    }
                }
                const child = parts.children.items[index];
                if (child.* == .split and rect.contains(col, row)) {
                    std.debug.assert(depth < max_depth);
                    stack[depth] = .init(child, rect);
                    depth += 1;
                }
            }
            return null;
        }

        /// Writes all vertical split divider rects within `area` into `out` and returns the filled slice.
        pub fn verticalDividers(self: *const Self, area: Rect, out: []Rect) []Rect {
            if (self.root.* == .leaf or out.len == 0) return out[0..0];
            var stack: [max_depth]PlaceFrame = undefined;
            var depth: usize = 1;
            var count_out: usize = 0;
            stack[0] = .init(self.root, area);
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const parts = frame.node.split;
                if (frame.next >= parts.children.items.len) {
                    depth -= 1;
                    continue;
                }
                const index = frame.next;
                frame.next += 1;
                const size = frame.childSize(index);
                const rect = frame.childRect(size);
                const step = size +| @as(u16, if (parts.axis == .vertical and index + 1 < frame.shares) gap else 0);
                frame.offset +|= step;
                if (parts.axis == .vertical and index + 1 < frame.shares and count_out < out.len) {
                    out[count_out] = .{
                        .x = rect.x +| rect.width,
                        .y = frame.area.y,
                        .width = gap,
                        .height = frame.area.height,
                    };
                    count_out += 1;
                }
                const child = parts.children.items[index];
                if (child.* == .split) {
                    std.debug.assert(depth < max_depth);
                    stack[depth] = .init(child, rect);
                    depth += 1;
                }
            }
            return out[0..count_out];
        }

        /// Moves `divider` to `target` along its axis, clamping each side to its minimum extent.
        pub fn resizeDivider(divider: Divider, target: u16) bool {
            const weights = divider.node.split.weights.items;
            if (divider.index + 1 >= weights.len or divider.pair_size < 2) return false;
            const pair_weight: u64 = @as(u64, weights[divider.index]) + weights[divider.index + 1];
            if (pair_weight < 2) return false;
            const min_left: u16 = @min(divider.left_min, divider.pair_size / 2);
            const min_right: u16 = @min(divider.right_min, divider.pair_size -| min_left);
            const max_left: u16 = divider.pair_size -| min_right;
            const desired: u16 = target -| divider.pair_start;
            const clamped: u16 = @max(min_left, @min(desired, max_left));
            const raw: u64 = (pair_weight * clamped + divider.pair_size / 2) / divider.pair_size;
            const left_w: u32 = @intCast(@max(1, @min(raw, pair_weight - 1)));
            const right_w: u32 = @intCast(pair_weight - left_w);
            if (weights[divider.index] == left_w and weights[divider.index + 1] == right_w) return false;
            weights[divider.index] = left_w;
            weights[divider.index + 1] = right_w;
            return true;
        }

        /// Resets all child weights of a split node back to equal shares.
        pub fn resetSplit(node: *Node) bool {
            if (node.* != .split) return false;
            var changed = false;
            for (node.split.weights.items) |*w| {
                if (w.* != default_weight) {
                    w.* = default_weight;
                    changed = true;
                }
            }
            return changed;
        }

        const Found = struct {
            node: *Node,
            parent: ?*Node,
            index: usize,
            depth: usize,
        };

        fn find(self: *const Self, leaf: Leaf) ?Found {
            return findIn(self.root, leaf);
        }

        fn findIn(root: *Node, leaf: Leaf) ?Found {
            if (root.* == .leaf) {
                return if (root.leaf == leaf) .{ .node = root, .parent = null, .index = 0, .depth = 0 } else null;
            }
            var stack: [max_depth]Frame = undefined;
            var depth: usize = 1;
            stack[0] = .{ .node = root };
            while (depth > 0) {
                const frame = &stack[depth - 1];
                const items = frame.node.split.children.items;
                if (frame.next >= items.len) {
                    depth -= 1;
                    continue;
                }
                const at = frame.next;
                frame.next += 1;
                const child = items[at];
                switch (child.*) {
                    .leaf => |value| {
                        if (value == leaf) {
                            return .{ .node = child, .parent = frame.node, .index = at, .depth = depth };
                        }
                    },
                    .split => {
                        std.debug.assert(depth < max_depth);
                        stack[depth] = .{ .node = child };
                        depth += 1;
                    },
                }
            }
            return null;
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
    try tree.split(testing.allocator, 1, 2, .vertical);
    const placed = try tree.place(testing.allocator, .{ .x = 0, .y = 0, .width = 81, .height = 20 });
    defer testing.allocator.free(placed);
    try testing.expectEqual(2, placed.len);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 40, .height = 20 }, placed[0].rect);
    try testing.expectEqual(Rect{ .x = 41, .y = 0, .width = 40, .height = 20 }, placed[1].rect);
}

test "a split of the same axis adds a sibling and a split of the other axis nests" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .horizontal);
    try tree.split(testing.allocator, 1, 3, .horizontal);
    try tree.split(testing.allocator, 3, 4, .vertical);
    const order = try tree.leaves(testing.allocator);
    defer testing.allocator.free(order);
    try testing.expectEqualSlices(u8, &.{ 1, 3, 4, 2 }, order);
    try testing.expectEqual(4, tree.count());
    const placed = try tree.place(testing.allocator, .{ .x = 0, .y = 0, .width = 21, .height = 30 });
    defer testing.allocator.free(placed);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 21, .height = 10 }, placed[0].rect);
    try testing.expectEqual(Rect{ .x = 0, .y = 10, .width = 10, .height = 10 }, placed[1].rect);
    try testing.expectEqual(Rect{ .x = 11, .y = 10, .width = 10, .height = 10 }, placed[2].rect);
    try testing.expectEqual(Rect{ .x = 0, .y = 20, .width = 21, .height = 10 }, placed[3].rect);
}

test "removing a pane gives its space to the rest and collapses a split of one" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .horizontal);
    try tree.split(testing.allocator, 2, 3, .vertical);
    tree.remove(testing.allocator, 3);
    try testing.expect(tree.root.* == .split);
    try testing.expectEqual(2, tree.root.split.children.items.len);
    try testing.expect(tree.root.split.children.items[1].* == .leaf);
    tree.remove(testing.allocator, 1);
    try testing.expectEqual(@as(u8, 2), tree.root.leaf);
    tree.remove(testing.allocator, 2);
    try testing.expectEqual(@as(u8, 2), tree.root.leaf);
}

test "a split that collapses into a split of its parent's axis joins the parent" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .horizontal);
    try tree.split(testing.allocator, 2, 3, .vertical);
    try tree.split(testing.allocator, 3, 4, .horizontal);
    tree.remove(testing.allocator, 2);
    try testing.expectEqual(3, tree.root.split.children.items.len);
    const placed = try tree.place(testing.allocator, .{ .x = 0, .y = 0, .width = 20, .height = 30 });
    defer testing.allocator.free(placed);
    for (placed) |entry| try testing.expectEqual(10, entry.rect.height);
}

test "focus moves to the nearest pane in a direction" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .vertical);
    try tree.split(testing.allocator, 2, 3, .horizontal);
    const rects = try rectsOf(testing.allocator, &tree, .{ .x = 0, .y = 0, .width = 81, .height = 20 });
    defer testing.allocator.free(rects);
    try testing.expectEqual(@as(?usize, 1), neighbor(rects, 0, .right));
    try testing.expectEqual(@as(?usize, 0), neighbor(rects, 2, .left));
    try testing.expectEqual(@as(?usize, 2), neighbor(rects, 1, .down));
    try testing.expectEqual(@as(?usize, 1), neighbor(rects, 2, .up));
    try testing.expectEqual(@as(?usize, null), neighbor(rects, 0, .left));
    try testing.expectEqual(@as(?usize, null), neighbor(rects, 0, .up));
}

test "placing vertical splits narrower than the gaps stays within area bounds" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .vertical);
    try tree.split(testing.allocator, 2, 3, .vertical);
    try tree.split(testing.allocator, 3, 4, .vertical);
    const area: Rect = .{ .x = 10, .y = 0, .width = 2, .height = 10 };
    const placed = try tree.place(testing.allocator, area);
    defer testing.allocator.free(placed);
    for (placed) |entry| {
        try testing.expect(entry.rect.x >= area.x);
        try testing.expect(entry.rect.x <= area.x + area.width);
        try testing.expectEqual(@as(u16, 0), entry.rect.width);
    }
}

test "deeply nested alternating splits traverse, place, collapse, and bound depth" {
    const DeepTree = Tree(u16);
    var tree: DeepTree = try .init(testing.allocator, 0);
    defer tree.deinit(testing.allocator);

    for (0..DeepTree.max_depth) |i| {
        const axis: Axis = if (i % 2 == 0) .vertical else .horizontal;
        try tree.split(testing.allocator, @intCast(i), @intCast(i + 1), axis);
    }
    try testing.expectError(
        error.MaxDepth,
        tree.split(testing.allocator, DeepTree.max_depth, DeepTree.max_depth + 1, .vertical),
    );
    // Same-axis split at max_depth still succeeds because depth does not grow.
    const same_axis: Axis = if ((DeepTree.max_depth - 1) % 2 == 0) .vertical else .horizontal;
    try tree.split(testing.allocator, DeepTree.max_depth, DeepTree.max_depth + 1, same_axis);

    try testing.expectEqual(@as(u16, DeepTree.max_depth + 2), tree.count());
    try testing.expect(tree.contains(DeepTree.max_depth + 1));
    try testing.expect(!tree.contains(DeepTree.max_depth + 2));

    const order = try tree.leaves(testing.allocator);
    defer testing.allocator.free(order);
    try testing.expectEqual(@as(usize, DeepTree.max_depth + 2), order.len);
    for (order, 0..) |leaf, idx| try testing.expectEqual(@as(u16, @intCast(idx)), leaf);

    const placed = try tree.place(testing.allocator, .{ .x = 0, .y = 0, .width = 1000, .height = 1000 });
    defer testing.allocator.free(placed);
    try testing.expectEqual(order.len, placed.len);

    var id: u16 = DeepTree.max_depth + 1;
    while (id > 0) : (id -= 1) tree.remove(testing.allocator, id);
    try testing.expectEqual(@as(u16, 1), tree.count());
    try testing.expectEqual(@as(u16, 0), tree.root.leaf);
}

test "dividerAt finds vertical and horizontal split dividers and resizeDivider clamps to nested minimums" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .vertical);
    try tree.split(testing.allocator, 2, 3, .horizontal);

    const area: Rect = .{ .x = 0, .y = 0, .width = 81, .height = 24 };
    const vdiv = tree.dividerAt(area, 40, 5, 20, 8) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Axis.vertical, vdiv.axis);
    try testing.expectEqual(Rect{ .x = 40, .y = 0, .width = 1, .height = 24 }, vdiv.rect);
    try testing.expect(TestTree.resizeDivider(vdiv, 60));

    const placed_v = try tree.place(testing.allocator, area);
    defer testing.allocator.free(placed_v);
    try testing.expectEqual(@as(u16, 60), placed_v[0].rect.width);
    try testing.expectEqual(@as(u16, 20), placed_v[1].rect.width);
    try testing.expectEqual(@as(u16, 20), placed_v[2].rect.width);

    const vdiv_after = tree.dividerAt(area, 60, 5, 20, 8) orelse return error.TestUnexpectedResult;
    _ = TestTree.resizeDivider(vdiv_after, 79);
    const clamped = try tree.place(testing.allocator, area);
    defer testing.allocator.free(clamped);
    try testing.expectEqual(@as(u16, 60), clamped[0].rect.width);
    try testing.expectEqual(@as(u16, 20), clamped[1].rect.width);

    const hdiv = tree.dividerAt(area, 65, 12, 20, 8) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Axis.horizontal, hdiv.axis);
    try testing.expect(TestTree.resizeDivider(hdiv, 16));
    const placed_h = try tree.place(testing.allocator, area);
    defer testing.allocator.free(placed_h);
    try testing.expectEqual(@as(u16, 16), placed_h[1].rect.height);
    try testing.expectEqual(@as(u16, 8), placed_h[2].rect.height);

    try testing.expect(TestTree.resetSplit(vdiv_after.node));
    const reset = try tree.place(testing.allocator, area);
    defer testing.allocator.free(reset);
    try testing.expectEqual(@as(u16, 40), reset[0].rect.width);
    try testing.expectEqual(@as(u16, 40), reset[1].rect.width);
}

test "splitting and collapsing preserve custom weights on sibling splits" {
    var tree: TestTree = try .init(testing.allocator, 1);
    defer tree.deinit(testing.allocator);
    try tree.split(testing.allocator, 1, 2, .vertical);
    const area: Rect = .{ .x = 0, .y = 0, .width = 101, .height = 20 };
    const div = tree.dividerAt(area, 50, 5, 10, 4) orelse return error.TestUnexpectedResult;
    try testing.expect(TestTree.resizeDivider(div, 70));

    try tree.split(testing.allocator, 2, 3, .vertical);
    const placed = try tree.place(testing.allocator, area);
    defer testing.allocator.free(placed);
    try testing.expectEqual(@as(u16, 69), placed[0].rect.width);
    try testing.expectEqual(@as(u16, 15), placed[1].rect.width);
    try testing.expectEqual(@as(u16, 15), placed[2].rect.width);

    tree.remove(testing.allocator, 3);
    const collapsed = try tree.place(testing.allocator, area);
    defer testing.allocator.free(collapsed);
    try testing.expect(collapsed[0].rect.width > collapsed[1].rect.width * 3);
}

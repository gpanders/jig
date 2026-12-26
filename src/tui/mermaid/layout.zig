//! Deterministic cell-grid layout for parsed Mermaid flowcharts.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");

const Role = @import("../../protocol/content.zig").Role;
const parser = @import("parser.zig");

/// Minimum inner text columns allocated to a wrapped node.
const node_inner_min: u16 = 8;
/// Horizontal padding on each side of node text (2 cols left + 2 cols right).
const node_pad_x: u16 = 2;
/// Vertical padding above and below node text (1 row top + 1 row bottom).
const node_pad_y: u16 = 1;

/// Positioned container rectangle in 0-based diagram cell coordinates.
pub const GroupBox = struct {
    group_index: u16,
    title: []const u8,
    role: Role,
    col: u16,
    row: u16,
    width: u16,
    height: u16,
};

/// Positioned node rectangle and wrapped display lines in diagram cell coordinates.
pub const NodeBox = struct {
    node_index: u16,
    lines: []const []const u8,
    plain_text: []const u8,
    shape: parser.Shape,
    role: Role,
    has_link: bool,
    col: u16,
    row: u16,
    width: u16,
    height: u16,
};

/// Orientation of a routed connector between two nodes.
pub const Orientation = enum {
    horizontal,
    vertical,
};

/// Positioned edge routing metadata and optional collision-free label cell.
pub const EdgeRoute = struct {
    edge_index: u16,
    source: u16,
    target: u16,
    style: parser.EdgeStyle,
    bidirectional: bool,
    orientation: Orientation,
    label: []const u8,
    label_col: u16,
    label_row: u16,
    has_label: bool,
};

/// Complete integer cell-grid layout of a Mermaid flowchart.
pub const Layout = struct {
    cols: u16,
    rows: u16,
    groups: []const GroupBox,
    nodes: []const NodeBox,
    edges: []const EdgeRoute,
};

const GroupSlot = struct {
    group_index: ?u16,
    node_indices: []const u16,
    width: u16 = 0,
    height: u16 = 0,
    col: u16 = 0,
    row: u16 = 0,
};

/// Lays out `graph` to fit within `max_cols` terminal columns using `width_method`.
pub fn compute(
    arena: Allocator,
    graph: *const parser.Graph,
    max_cols: u16,
    width_method: vaxis.gwidth.Method,
) Allocator.Error!Layout {
    std.debug.assert(graph.nodes.len > 0);
    const budget: u16 = @max(20, max_cols);
    const inner_max: u16 = @max(node_inner_min, @min(@as(u16, 44), budget -| 10));

    var nodes = try arena.alloc(NodeBox, graph.nodes.len);
    for (graph.nodes, 0..) |node, i| {
        const wrapped = try wrapLines(arena, node.lines, inner_max, width_method);
        var max_w: u16 = 4;
        for (wrapped) |line| {
            const w = displayWidth(line, width_method);
            if (w > max_w) max_w = w;
        }
        const plain = try std.mem.join(arena, "\n", node.lines);
        nodes[i] = .{
            .node_index = @intCast(i),
            .lines = wrapped,
            .plain_text = plain,
            .shape = node.shape,
            .role = node.role,
            .has_link = node.link != null,
            .col = 0,
            .row = 0,
            .width = max_w + node_pad_x * 2,
            .height = @intCast(wrapped.len + node_pad_y * 2),
        };
    }

    var slots: std.ArrayList(GroupSlot) = .empty;
    try buildSlots(arena, graph, &slots);

    for (slots.items) |*slot| {
        const sub_dir = chooseSlotDirection(graph, slot.*, budget);
        const sub_size = try layoutNodeSet(arena, graph, nodes, slot.node_indices, sub_dir, width_method);
        if (slot.group_index) |gid| {
            const grp = graph.groups[gid];
            const title_w = displayWidth(grp.title, width_method);
            slot.width = @max(sub_size.width + 4, title_w + 6);
            slot.height = sub_size.height + 4;
            const dx: u16 = (slot.width -| sub_size.width) / 2;
            for (slot.node_indices) |nid| {
                nodes[nid].col += dx;
                nodes[nid].row += 3;
            }
        } else {
            slot.width = sub_size.width;
            slot.height = sub_size.height;
        }
    }

    const total = try packSlots(arena, graph.direction, slots.items, nodes, budget);

    var groups: std.ArrayList(GroupBox) = .empty;
    for (slots.items) |slot| {
        const gid = slot.group_index orelse continue;
        const grp = graph.groups[gid];
        try groups.append(arena, .{
            .group_index = gid,
            .title = grp.title,
            .role = grp.role,
            .col = slot.col,
            .row = slot.row,
            .width = slot.width,
            .height = slot.height,
        });
    }

    const edges = try routeEdges(arena, graph, nodes, groups.items, total.width, total.height, width_method);
    return .{
        .cols = total.width,
        .rows = total.height,
        .groups = groups.items,
        .nodes = nodes,
        .edges = edges,
    };
}

const Size = struct {
    width: u16,
    height: u16,
};

fn buildSlots(
    arena: Allocator,
    graph: *const parser.Graph,
    slots: *std.ArrayList(GroupSlot),
) Allocator.Error!void {
    for (graph.groups, 0..) |_, gid| {
        var list: std.ArrayList(u16) = .empty;
        for (graph.nodes, 0..) |node, nid| {
            if (node.group == @as(u16, @intCast(gid))) {
                try list.append(arena, @intCast(nid));
            }
        }
        if (list.items.len > 0) {
            try slots.append(arena, .{
                .group_index = @intCast(gid),
                .node_indices = list.items,
            });
        }
    }

    var ungrouped: std.ArrayList(u16) = .empty;
    for (graph.nodes, 0..) |node, nid| {
        if (node.group == null) {
            try ungrouped.append(arena, @intCast(nid));
        }
    }
    if (ungrouped.items.len > 0) {
        try slots.append(arena, .{
            .group_index = null,
            .node_indices = ungrouped.items,
        });
    }
}

fn chooseSlotDirection(graph: *const parser.Graph, slot: GroupSlot, budget: u16) parser.Direction {
    if (budget < 72) return .top_down;
    if (graph.direction == .left_right) return .left_right;
    if (slot.group_index != null and slot.node_indices.len >= 3 and slot.node_indices.len <= 5) {
        var max_out: u16 = 0;
        for (slot.node_indices) |nid| {
            var deg: u16 = 0;
            for (graph.edges) |edge| {
                if (edge.source == nid and containsU16(slot.node_indices, edge.target)) deg += 1;
            }
            if (deg > max_out) max_out = deg;
        }
        if (max_out <= 1 and budget >= 100) return .left_right;
    }
    return graph.direction;
}

fn layoutNodeSet(
    arena: Allocator,
    graph: *const parser.Graph,
    nodes: []NodeBox,
    member_ids: []const u16,
    direction: parser.Direction,
    width_method: vaxis.gwidth.Method,
) Allocator.Error!Size {
    const count = member_ids.len;
    if (count == 0) return .{ .width = 0, .height = 0 };

    const ranks = try assignRanks(arena, graph, member_ids);
    var max_rank: u16 = 0;
    for (ranks) |r| {
        if (r > max_rank) max_rank = r;
    }

    const layer_count = @as(usize, max_rank) + 1;
    var layers = try arena.alloc(std.ArrayList(u16), layer_count);
    for (layers) |*layer| layer.* = .empty;
    for (member_ids, 0..) |nid, idx| {
        try layers[ranks[idx]].append(arena, nid);
    }

    if (direction == .left_right) {
        return placeLayersHorizontal(graph, nodes, layers, width_method);
    }
    return placeLayersVertical(nodes, layers);
}

fn assignRanks(
    arena: Allocator,
    graph: *const parser.Graph,
    member_ids: []const u16,
) Allocator.Error![]u16 {
    const count = member_ids.len;
    const ranks = try arena.alloc(u16, count);
    @memset(ranks, 0);
    const indeg = try arena.alloc(u16, count);
    @memset(indeg, 0);

    for (graph.edges) |edge| {
        const si = indexOfU16(member_ids, edge.source) orelse continue;
        const ti = indexOfU16(member_ids, edge.target) orelse continue;
        if (si == ti) continue;
        indeg[ti] +|= 1;
    }

    var queue = try arena.alloc(usize, count);
    var head: usize = 0;
    var tail: usize = 0;
    for (0..count) |i| {
        if (indeg[i] == 0) {
            queue[tail] = i;
            tail += 1;
        }
    }

    var visited: usize = 0;
    while (visited < count) {
        if (head == tail) {
            var best: usize = 0;
            var best_deg: u16 = std.math.maxInt(u16);
            for (0..count) |i| {
                if (indeg[i] > 0 and indeg[i] < best_deg) {
                    best_deg = indeg[i];
                    best = i;
                }
            }
            indeg[best] = 0;
            queue[tail] = best;
            tail += 1;
        }
        const u = queue[head];
        head += 1;
        visited += 1;
        for (graph.edges) |edge| {
            const si = indexOfU16(member_ids, edge.source) orelse continue;
            if (si != u) continue;
            const ti = indexOfU16(member_ids, edge.target) orelse continue;
            if (ti == u or indeg[ti] == 0) continue;
            ranks[ti] = @max(ranks[ti], ranks[u] +| 1);
            indeg[ti] -= 1;
            if (indeg[ti] == 0) {
                queue[tail] = ti;
                tail += 1;
            }
        }
    }
    return ranks;
}

fn placeLayersHorizontal(
    graph: *const parser.Graph,
    nodes: []NodeBox,
    layers: []const std.ArrayList(u16),
    width_method: vaxis.gwidth.Method,
) Size {
    const row_gap: u16 = 1;
    var max_h: u16 = 0;
    for (layers) |layer| {
        const h = layerHeight(nodes, layer.items, row_gap);
        if (h > max_h) max_h = h;
    }

    var cur_col: u16 = 0;
    for (layers, 0..) |layer, li| {
        if (layer.items.len == 0) continue;
        var col_w: u16 = 0;
        for (layer.items) |nid| {
            if (nodes[nid].width > col_w) col_w = nodes[nid].width;
        }
        const h = layerHeight(nodes, layer.items, row_gap);
        var cur_row: u16 = (max_h -| h) / 2;
        for (layer.items) |nid| {
            nodes[nid].col = cur_col + (col_w -| nodes[nid].width) / 2;
            nodes[nid].row = cur_row;
            cur_row += nodes[nid].height + row_gap;
        }
        cur_col += col_w;
        if (li + 1 < layers.len and layers[li + 1].items.len > 0) {
            cur_col += layerHorizontalGap(graph, layer.items, layers[li + 1].items, width_method);
        }
    }
    return .{ .width = cur_col, .height = @max(1, max_h) };
}

fn layerHorizontalGap(
    graph: *const parser.Graph,
    left: []const u16,
    right: []const u16,
    width_method: vaxis.gwidth.Method,
) u16 {
    var gap: u16 = 4;
    for (graph.edges) |edge| {
        if (edge.label.len == 0) continue;
        const forward = containsU16(left, edge.source) and containsU16(right, edge.target);
        const reverse = containsU16(right, edge.source) and containsU16(left, edge.target);
        if (!forward and !reverse) continue;
        const needed = @min(@as(u16, 20), displayWidth(edge.label, width_method) +| 4);
        if (needed > gap) gap = needed;
    }
    return gap;
}

fn placeLayersVertical(nodes: []NodeBox, layers: []const std.ArrayList(u16)) Size {
    const col_gap: u16 = 3;
    const row_gap: u16 = 2;
    var max_w: u16 = 0;
    for (layers) |layer| {
        const w = layerWidth(nodes, layer.items, col_gap);
        if (w > max_w) max_w = w;
    }

    var cur_row: u16 = 0;
    for (layers) |layer| {
        if (layer.items.len == 0) continue;
        var row_h: u16 = 0;
        for (layer.items) |nid| {
            if (nodes[nid].height > row_h) row_h = nodes[nid].height;
        }
        const w = layerWidth(nodes, layer.items, col_gap);
        var cur_col: u16 = (max_w -| w) / 2;
        for (layer.items) |nid| {
            nodes[nid].col = cur_col;
            nodes[nid].row = cur_row + (row_h -| nodes[nid].height) / 2;
            cur_col += nodes[nid].width + col_gap;
        }
        cur_row += row_h + row_gap;
    }
    return .{ .width = @max(1, max_w), .height = cur_row -| row_gap };
}

fn layerHeight(nodes: []const NodeBox, items: []const u16, gap: u16) u16 {
    var total: u16 = 0;
    for (items, 0..) |nid, i| {
        if (i > 0) total +|= gap;
        total +|= nodes[nid].height;
    }
    return total;
}

fn layerWidth(nodes: []const NodeBox, items: []const u16, gap: u16) u16 {
    var total: u16 = 0;
    for (items, 0..) |nid, i| {
        if (i > 0) total +|= gap;
        total +|= nodes[nid].width;
    }
    return total;
}

fn packSlots(
    arena: Allocator,
    direction: parser.Direction,
    slots: []GroupSlot,
    nodes: []NodeBox,
    budget: u16,
) Allocator.Error!Size {
    const pad_x: u16 = 1;
    const pad_y: u16 = 0;
    const gap_x: u16 = 3;
    const gap_y: u16 = 2;

    var all_row_w: u32 = pad_x * 2;
    for (slots, 0..) |slot, i| {
        if (i > 0) all_row_w += gap_x;
        all_row_w += slot.width;
    }
    if (direction == .left_right and all_row_w <= budget) {
        var max_h: u16 = 0;
        for (slots) |slot| {
            if (slot.height > max_h) max_h = slot.height;
        }
        var cur_x: u16 = pad_x;
        for (slots) |*slot| {
            slot.col = cur_x;
            slot.row = pad_y + (max_h -| slot.height) / 2;
            offsetSlotNodes(nodes, slot.*);
            cur_x += slot.width + gap_x;
        }
        return .{ .width = cur_x -| gap_x + pad_x, .height = max_h + pad_y * 2 };
    }

    const RowRange = struct { start: usize, end: usize, width: u16, height: u16 };
    var rows: std.ArrayList(RowRange) = .empty;
    var start: usize = 0;
    while (start < slots.len) {
        var end: usize = start + 1;
        var row_w: u16 = slots[start].width;
        var row_h: u16 = slots[start].height;
        while (end < slots.len) {
            const next_w: u32 = @as(u32, row_w) + gap_x + slots[end].width;
            if (next_w + pad_x * 2 > budget) break;
            row_w = @intCast(next_w);
            row_h = @max(row_h, slots[end].height);
            end += 1;
        }
        try rows.append(arena, .{ .start = start, .end = end, .width = row_w, .height = row_h });
        start = end;
    }

    var total_w: u16 = 1;
    for (rows.items) |row| {
        if (row.width > total_w) total_w = row.width;
    }
    var cur_y: u16 = pad_y;
    for (rows.items) |row| {
        var cur_x: u16 = pad_x + (total_w -| row.width) / 2;
        for (slots[row.start..row.end]) |*slot| {
            slot.col = cur_x;
            slot.row = cur_y;
            if (slot.group_index != null) slot.height = row.height;
            offsetSlotNodes(nodes, slot.*);
            cur_x += slot.width + gap_x;
        }
        cur_y += row.height + gap_y;
    }
    return .{ .width = total_w + pad_x * 2, .height = @max(1, cur_y -| gap_y + pad_y) };
}

fn offsetSlotNodes(nodes: []NodeBox, slot: GroupSlot) void {
    for (slot.node_indices) |nid| {
        nodes[nid].col += slot.col;
        nodes[nid].row += slot.row;
    }
}

fn routeEdges(
    arena: Allocator,
    graph: *const parser.Graph,
    nodes: []const NodeBox,
    groups: []const GroupBox,
    total_cols: u16,
    total_rows: u16,
    width_method: vaxis.gwidth.Method,
) Allocator.Error![]EdgeRoute {
    const out = try arena.alloc(EdgeRoute, graph.edges.len);
    for (graph.edges, 0..) |edge, i| {
        const src = nodes[edge.source];
        const dst = nodes[edge.target];
        const orient = chooseEdgeOrientation(src, dst);
        var has_label = edge.label.len > 0;
        var lcol: u16 = 0;
        var lrow: u16 = 0;
        if (has_label) {
            const label_w = displayWidth(edge.label, width_method);
            const mid_x: u16 = (src.col + src.width / 2 + dst.col + dst.width / 2) / 2;
            const mid_y: u16 = (src.row + src.height / 2 + dst.row + dst.height / 2) / 2;
            lcol = if (mid_x > label_w / 2) mid_x - label_w / 2 else 1;
            if (lcol + label_w + 1 > total_cols) lcol = total_cols -| (label_w + 1);
            lrow = findClearLabelRow(mid_y, lcol, label_w, nodes, groups, total_rows) orelse blk: {
                has_label = false;
                break :blk 0;
            };
        }
        out[i] = .{
            .edge_index = @intCast(i),
            .source = edge.source,
            .target = edge.target,
            .style = edge.style,
            .bidirectional = edge.bidirectional,
            .orientation = orient,
            .label = edge.label,
            .label_col = lcol,
            .label_row = lrow,
            .has_label = has_label,
        };
    }
    return out;
}

fn chooseEdgeOrientation(src: NodeBox, dst: NodeBox) Orientation {
    const sy: i32 = @intCast(src.row + src.height / 2);
    const dy: i32 = @intCast(dst.row + dst.height / 2);
    const max_h: i32 = @max(src.height, dst.height);
    if (dst.col >= src.col + src.width and @abs(sy - dy) <= max_h) return .horizontal;
    if (src.col >= dst.col + dst.width and @abs(sy - dy) <= max_h) return .horizontal;
    return .vertical;
}

fn findClearLabelRow(
    preferred: u16,
    col: u16,
    width: u16,
    nodes: []const NodeBox,
    groups: []const GroupBox,
    total_rows: u16,
) ?u16 {
    const offsets = [_]i32{ 0, -1, 1, -2, 2 };
    for (offsets) |delta| {
        const cand_i = @as(i32, preferred) + delta;
        if (cand_i < 0 or cand_i >= total_rows) continue;
        const cand: u16 = @intCast(cand_i);
        if (!rowCollides(cand, col, width, nodes, groups)) return cand;
    }
    return null;
}

fn rowCollides(
    row: u16,
    col: u16,
    width: u16,
    nodes: []const NodeBox,
    groups: []const GroupBox,
) bool {
    for (groups) |grp| {
        if (row <= grp.row +| 2 and row >= grp.row) return true;
        if (row + 1 == grp.row +| grp.height) return true;
    }
    const end_col = col +| width;
    for (nodes) |node| {
        if (row < node.row or row >= node.row + node.height) continue;
        if (end_col <= node.col or col >= node.col + node.width) continue;
        return true;
    }
    return false;
}

fn wrapLines(
    arena: Allocator,
    lines: []const []const u8,
    max_width: u16,
    width_method: vaxis.gwidth.Method,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (lines) |line| {
        if (displayWidth(line, width_method) <= max_width) {
            try out.append(arena, line);
            continue;
        }
        try wrapSingleLine(arena, &out, line, max_width, width_method);
    }
    if (out.items.len == 0) try out.append(arena, "");
    return out.items;
}

fn wrapSingleLine(
    arena: Allocator,
    out: *std.ArrayList([]const u8),
    line: []const u8,
    max_width: u16,
    width_method: vaxis.gwidth.Method,
) Allocator.Error!void {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    var current: std.ArrayList(u8) = .empty;
    var cur_w: u16 = 0;

    while (words.next()) |word| {
        const w = displayWidth(word, width_method);
        if (cur_w > 0 and cur_w + 1 + w > max_width) {
            try out.append(arena, try arena.dupe(u8, current.items));
            current.clearRetainingCapacity();
            cur_w = 0;
        }
        if (cur_w > 0) {
            try current.append(arena, ' ');
            cur_w += 1;
        }
        try current.appendSlice(arena, word);
        cur_w +|= w;
    }
    if (current.items.len > 0) {
        try out.append(arena, try arena.dupe(u8, current.items));
    }
}

fn displayWidth(text: []const u8, method: vaxis.gwidth.Method) u16 {
    return @intCast(@min(std.math.maxInt(u16), vaxis.gwidth.gwidth(text, method)));
}

fn containsU16(haystack: []const u16, needle: u16) bool {
    return indexOfU16(haystack, needle) != null;
}

fn indexOfU16(haystack: []const u16, needle: u16) ?usize {
    for (haystack, 0..) |item, i| {
        if (item == needle) return i;
    }
    return null;
}

const testing = std.testing;

test "compute lays out subgraph flowchart without overlapping nodes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const src =
        \\flowchart TB
        \\  subgraph g1["One"]
        \\    A[Alpha] --> B[Beta]
        \\  end
        \\  subgraph g2["Two"]
        \\    C[Gamma] --> D[Delta]
        \\  end
        \\  B -->|next| C
    ;
    const graph = (try parser.parse(arena.allocator(), src)).?;
    const laid = try compute(arena.allocator(), &graph, 100, .unicode);

    try testing.expect(laid.cols > 0 and laid.cols <= 100);
    try testing.expect(laid.rows > 0);
    try testing.expectEqual(@as(usize, 2), laid.groups.len);
    try testing.expectEqual(@as(usize, 4), laid.nodes.len);

    for (laid.nodes, 0..) |a, i| {
        try testing.expect(a.col + a.width <= laid.cols);
        try testing.expect(a.row + a.height <= laid.rows);
        for (laid.nodes[i + 1 ..]) |b| {
            const disjoint = (a.col + a.width <= b.col) or (b.col + b.width <= a.col) or
                (a.row + a.height <= b.row) or (b.row + b.height <= a.row);
            try testing.expect(disjoint);
        }
    }
}

test "compute terminates on cyclic graphs and wraps narrow layouts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const src =
        \\flowchart LR
        \\  A["A very long node description that wraps cleanly"] --> B[Loop]
        \\  B --> A
    ;
    const graph = (try parser.parse(arena.allocator(), src)).?;
    const laid = try compute(arena.allocator(), &graph, 32, .unicode);

    try testing.expectEqual(@as(usize, 2), laid.nodes.len);
    try testing.expect(laid.nodes[0].lines.len >= 2);
}

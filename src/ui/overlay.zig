//! Floating overlay windows rendered above the workspace as built-in widget
//! trees. UIs track local widget state and report only submit or cancel events
//! to the core.

const std = @import("std");

const content = @import("content.zig");
pub const Ended = @import("Ended.zig");

const Allocator = std.mem.Allocator;
const Block = content.Block;

pub const Kind = enum {
    text,
    list,
    field,
    column,
    row,
    box,
};

pub const Item = struct {
    label: []const u8,
    detail: []const u8 = "",
};

/// Single widget node. Trees are stored in preorder (each node followed by its
/// children).
pub const Node = struct {
    kind: Kind,
    /// Direct child count.
    children: u32 = 0,
    text: Block = .{},
    title: []const u8 = "",
    items: []const Item = &.{},
    filter: bool = false,
    selected: u32 = 0,
    value: []const u8 = "",
    placeholder: []const u8 = "",

    fn deinit(self: Node, gpa: Allocator) void {
        self.text.deinit(gpa);
        gpa.free(self.title);
        for (self.items) |item| {
            gpa.free(item.label);
            gpa.free(item.detail);
        }
        gpa.free(self.items);
        gpa.free(self.value);
        gpa.free(self.placeholder);
    }

    fn dupe(self: Node, gpa: Allocator) Allocator.Error!Node {
        var copy: Node = .{
            .kind = self.kind,
            .children = self.children,
            .filter = self.filter,
            .selected = self.selected,
        };
        errdefer copy.deinit(gpa);
        copy.text = try self.text.dupe(gpa);
        copy.title = try gpa.dupe(u8, self.title);
        const items = try gpa.alloc(Item, self.items.len);
        var made: usize = 0;
        errdefer {
            for (items[0..made]) |item| {
                gpa.free(item.label);
                gpa.free(item.detail);
            }
            gpa.free(items);
        }
        for (self.items, items) |item, *out| {
            const label = try gpa.dupe(u8, item.label);
            errdefer gpa.free(label);
            out.* = .{ .label = label, .detail = try gpa.dupe(u8, item.detail) };
            made += 1;
        }
        copy.items = items;
        copy.value = try gpa.dupe(u8, self.value);
        copy.placeholder = try gpa.dupe(u8, self.placeholder);
        return copy;
    }
};

pub const Place = enum { center, top, bottom };

/// Dimension in cells or screen percentage. Both zero sizes to content.
pub const Size = struct {
    cells: u16 = 0,
    percent: u8 = 0,
};

pub const Overlay = struct {
    /// Monotonic overlay ID, never reused.
    id: u32,
    place: Place = .center,
    width: Size = .{ .percent = 60 },
    height: Size = .{},
    nodes: []const Node,

    pub fn dupe(self: Overlay, gpa: Allocator) Allocator.Error!Overlay {
        const nodes = try gpa.alloc(Node, self.nodes.len);
        var made: usize = 0;
        errdefer {
            for (nodes[0..made]) |node| node.deinit(gpa);
            gpa.free(nodes);
        }
        for (self.nodes, nodes) |node, *out| {
            out.* = try node.dupe(gpa);
            made += 1;
        }
        var copy = self;
        copy.nodes = nodes;
        return copy;
    }

    pub fn deinit(self: Overlay, gpa: Allocator) void {
        for (self.nodes) |node| node.deinit(gpa);
        gpa.free(self.nodes);
    }
};

/// Receives overlay submit/cancel events. A cancel closes the overlay.
pub const Handler = struct {
    ctx: *anyopaque,
    /// Handles `event` asynchronously without blocking the caller. Copies
    /// `event` if retained and invokes `ended` once from any task when done.
    /// Without the memory to handle the event, it fails and does not call
    /// `ended`.
    deliver: *const fn (ctx: *anyopaque, event: Event, ended: Ended) error{OutOfMemory}!void,
};

/// User submit or cancel event from an overlay.
pub const Event = struct {
    id: u32,
    kind: enum { submit, cancel },
    /// Preorder index of the submitting widget.
    widget: u32 = 0,
    /// Selected item index for list submissions.
    index: ?u32 = null,
    /// Submitted text for field submissions.
    text: []const u8 = "",

    pub fn dupe(self: Event, gpa: Allocator) Allocator.Error!Event {
        var copy = self;
        copy.text = try gpa.dupe(u8, self.text);
        return copy;
    }

    pub fn deinit(self: Event, gpa: Allocator) void {
        gpa.free(self.text);
    }
};

/// Validates that `nodes` is a well-formed preorder tree where container child
/// counts match and leaf widgets (`text`, `list`, `field`) have zero children.
pub fn valid(nodes: []const Node) bool {
    const end = subtree(nodes, 0) orelse return false;
    return end == nodes.len;
}

/// Returns the index immediately after the subtree at `start`, or null if malformed.
pub fn subtree(nodes: []const Node, start: usize) ?usize {
    if (start >= nodes.len) return null;
    const node = nodes[start];
    switch (node.kind) {
        .text, .list, .field => if (node.children != 0) return null,
        .box => if (node.children != 1) return null,
        .column, .row => {},
    }
    var next = start + 1;
    for (0..node.children) |_| next = subtree(nodes, next) orelse return null;
    return next;
}

/// Builds preorder nodes for a filterable selection dialog in `arena`.
pub fn selectNodes(
    arena: Allocator,
    title: []const u8,
    items: []const Item,
    selected: u32,
) Allocator.Error![]const Node {
    return arena.dupe(Node, &.{
        .{ .kind = .box, .children = 1, .title = title },
        .{ .kind = .list, .items = items, .filter = true, .selected = selected },
    });
}

/// Builds preorder nodes for a Yes/No confirmation dialog (defaulting to No) in `arena`.
pub fn confirmNodes(arena: Allocator, question: content.Content) Allocator.Error![]const Node {
    return arena.dupe(Node, &.{
        .{ .kind = .box, .children = 1 },
        .{ .kind = .column, .children = 2 },
        .{ .kind = .text, .text = try .init(arena, question) },
        .{ .kind = .list, .items = &.{ .{ .label = "Yes" }, .{ .label = "No" } }, .selected = 1 },
    });
}

/// Builds preorder nodes for a single-line text input dialog in `arena`.
pub fn askNodes(arena: Allocator, prompt: []const u8, value: []const u8) Allocator.Error![]const Node {
    return arena.dupe(Node, &.{
        .{ .kind = .box, .children = 1, .title = prompt },
        .{ .kind = .field, .value = value },
    });
}

const testing = std.testing;

test "a tree in preorder is valid only when every node has the children it says" {
    const list: Node = .{ .kind = .list };
    try testing.expect(valid(&.{list}));
    try testing.expect(valid(&.{
        .{ .kind = .box, .children = 1 },
        .{ .kind = .column, .children = 2 },
        .{ .kind = .text },
        list,
    }));
    try testing.expect(!valid(&.{}));
    try testing.expect(!valid(&.{ .{ .kind = .column, .children = 2 }, list }));
    try testing.expect(!valid(&.{ list, list }));
    try testing.expect(!valid(&.{ .{ .kind = .box, .children = 2 }, list, list }));
    try testing.expect(!valid(&.{ .{ .kind = .text, .children = 1 }, list }));
    try testing.expectEqual(@as(?usize, 3), subtree(&.{ .{ .kind = .row, .children = 2 }, list, list, list }, 0));
}

test "the dialogs are valid trees" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(valid(try selectNodes(arena, "Model", &.{.{ .label = "a" }}, 0)));
    try testing.expect(valid(try confirmNodes(arena, &.{.{ .text = "Sure?" }})));
    try testing.expect(valid(try askNodes(arena, "Name", "")));
}

test "a copy of an overlay owns all of its strings" {
    const block: Block = try .init(testing.allocator, &.{.{ .text = "Pick one" }});
    defer block.deinit(testing.allocator);
    const original: Overlay = .{ .id = 3, .nodes = &.{
        .{ .kind = .box, .children = 1, .title = "Model" },
        .{ .kind = .column, .children = 2 },
        .{ .kind = .text, .text = block },
        .{ .kind = .list, .items = &.{ .{ .label = "a", .detail = "x" }, .{ .label = "b" } }, .filter = true },
    } };
    const copy = try original.dupe(testing.allocator);
    defer copy.deinit(testing.allocator);
    try testing.expectEqualDeep(original, copy);
}

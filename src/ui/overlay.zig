//! Floating overlay windows rendered above the workspace as built-in widget
//! trees. UIs track local widget state and report only submit or cancel events
//! to the core.

const std = @import("std");

const content = @import("content.zig");
pub const Ended = @import("Ended.zig");

const Allocator = std.mem.Allocator;
const Block = content.Block;

pub const Kind = enum {
    /// A segment to read, which wraps.
    text,
    /// Items to move through and pick one of.
    list,
    /// One line to type in.
    field,
    /// Its children from top to bottom.
    column,
    /// Its children side by side, with equal room.
    row,
    /// A border with a title around its child.
    box,
};

pub const Item = struct {
    label: []const u8,
    /// Shown after the label, muted.
    detail: []const u8 = "",
};

/// Single widget node. Trees are stored in preorder (each node followed by its
/// children).
pub const Node = struct {
    kind: Kind,
    /// How many children follow: the direct ones, each with its own.
    children: u32 = 0,
    /// Of a text.
    text: Block = .{},
    /// Of a box.
    title: []const u8 = "",
    /// Of a list.
    items: []const Item = &.{},
    /// Typing filters the items of a list.
    filter: bool = false,
    /// The item of a list that starts selected.
    selected: u32 = 0,
    /// Initial text value for a field.
    value: []const u8 = "",
    /// Placeholder shown when a field is empty.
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

/// A size in cells, or a part of the screen. Zero cells and zero percent
/// is as large as the content, up to the screen.
pub const Size = struct {
    cells: u16 = 0,
    percent: u8 = 0,
};

pub const Overlay = struct {
    /// Never used again for another overlay of the core.
    id: u32,
    place: Place = .center,
    width: Size = .{ .percent = 60 },
    height: Size = .{},
    nodes: []const Node,

    /// A copy that `gpa` owns.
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
    /// Handles `event`, which it copies to keep, without waiting for long.
    /// Calls `ended` once, on any task, when it handled the event.
    deliver: *const fn (ctx: *anyopaque, event: Event, ended: Ended) void,
};

/// User submit or cancel event from an overlay.
pub const Event = struct {
    id: u32,
    kind: enum { submit, cancel },
    /// The index in preorder of the widget that submitted.
    widget: u32 = 0,
    /// The item that a list submitted, as an index into its items.
    index: ?u32 = null,
    /// The text that a field submitted.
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

/// The index after the subtree that starts at `start`, or null when the
/// nodes end before it does.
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

/// The widgets of a dialog that picks one of `items`: a box titled `title`
/// around a list that typing filters. In `arena`.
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

/// The widgets of a dialog that asks yes or no: a box around `question` and
/// a list of "Yes" and "No", with "No" selected. In `arena`.
pub fn confirmNodes(arena: Allocator, question: content.Content) Allocator.Error![]const Node {
    return arena.dupe(Node, &.{
        .{ .kind = .box, .children = 1 },
        .{ .kind = .column, .children = 2 },
        .{ .kind = .text, .text = try .init(arena, question) },
        .{ .kind = .list, .items = &.{ .{ .label = "Yes" }, .{ .label = "No" } }, .selected = 1 },
    });
}

/// The widgets of a dialog that asks for a line of text: a box titled
/// `prompt` around a field that holds `value`. In `arena`.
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

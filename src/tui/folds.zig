//! Folding state for body parts: which parts show, and the choices the user
//! made.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../protocol/content.zig");

/// Identifies a part in its body, from its id and the ids of the parts that
/// contain it.
pub const Key = u64;

/// A part's place in the outline of its body.
pub const Node = struct {
    /// Pre-order DFS index of the part in its body.
    index: usize,
    /// Pointer to the part in its body.
    part: *const content.Part,
    key: Key,
    /// The number of parts that contain this part.
    depth: u16,
    /// Whether the user can open and close the part.
    foldable: bool,
    /// Whether the content under the part's title shows.
    open: bool,
    /// Whether every part that contains this part is open and active.
    shown: bool,
    /// Whether this part is a direct child of a `layout = .tabs` container.
    is_tab_child: bool = false,
    /// Active child key when this part has `layout = .tabs` and non-empty `parts`.
    active_tab: ?Key = null,
};

/// Visits each part of a body in pre-order depth-first order.
pub const Walk = struct {
    body: content.Body,
    /// The user's choices. Null opens every part.
    folds: ?*const Folds,
    /// Active tab selections. Null selects the first child of each tabs part.
    tabs: ?*const Tabs = null,
    /// Separates the keys of bodies that share a `Folds`.
    root: Key = 0,
    started: bool = false,
    next_index: usize = 0,
    stack: [max_depth]Frame = undefined,
    depth: u16 = 0,

    const max_depth = content.max_depth;
    const Frame = struct {
        parts: []const content.Part,
        pos: usize,
        parent_key: Key,
        visual_depth: u16,
        shows_children: bool,
        in_tabs: bool,
        active_child: ?Key,
    };

    pub fn next(self: *Walk) ?Node {
        if (!self.started) {
            self.started = true;
            if (self.body.len == 0) return null;
            self.stack[0] = .{
                .parts = self.body,
                .pos = 0,
                .parent_key = self.root,
                .visual_depth = 0,
                .shows_children = true,
                .in_tabs = false,
                .active_child = null,
            };
            self.depth = 1;
        }
        while (self.depth > 0) {
            const top = &self.stack[self.depth - 1];
            if (top.pos >= top.parts.len) {
                self.depth -= 1;
                continue;
            }
            const sibling_pos: u32 = @intCast(top.pos);
            const part = &top.parts[top.pos];
            top.pos += 1;

            const part_depth = top.visual_depth;
            const is_tab_child = top.in_tabs;
            const key = keyOf(top.parent_key, part.id, sibling_pos);
            const tab_visible = !is_tab_child or
                (if (top.active_child) |active| active == key else false);
            const shown = top.shows_children and tab_visible;
            const foldable = !is_tab_child and canFoldPart(part);
            const open = if (!foldable) true else if (self.folds) |folds| folds.isOpen(key, part.fold) else true;
            const is_tabs = part.layout == .tabs and part.parts.len > 0;
            const active_tab: ?Key = if (is_tabs) Tabs.activeChild(self.tabs, key, part.parts) else null;
            const index = self.next_index;
            self.next_index += 1;

            if (part.parts.len > 0 and self.depth < max_depth) {
                self.stack[self.depth] = .{
                    .parts = part.parts,
                    .pos = 0,
                    .parent_key = key,
                    .visual_depth = if (is_tabs) part_depth else part_depth + 1,
                    .shows_children = shown and open,
                    .in_tabs = is_tabs,
                    .active_child = active_tab,
                };
                self.depth += 1;
            }
            return .{
                .index = index,
                .part = part,
                .key = key,
                .depth = part_depth,
                .foldable = foldable,
                .open = open,
                .shown = shown,
                .is_tab_child = is_tab_child,
                .active_tab = active_tab,
            };
        }
        return null;
    }
};

/// Computes the stable key of a child part under `parent`.
pub fn keyOf(parent: Key, id: ?[]const u8, position: u32) Key {
    var hasher: std.hash.Wyhash = .init(parent);
    if (id) |name| {
        hasher.update("#");
        hasher.update(name);
    } else {
        hasher.update(std.mem.asBytes(&position));
    }
    return hasher.final();
}

/// Reports whether `part` can be folded by the user.
pub fn canFoldPart(part: *const content.Part) bool {
    if (part.fold == null or part.heading() == null) return false;
    return part.bundle.entries.len > 0 or part.parts.len > 0 or part.deferred != null;
}

/// Whether the user can open and close a part of `body`.
pub fn anyFoldable(body: content.Body) bool {
    var walk: Walk = .{ .body = body, .folds = null };
    while (walk.next()) |node| {
        if (node.foldable) return true;
    }
    return false;
}

/// Whether `body` contains any foldable part or tab container requiring source retention.
pub fn anyInteractive(body: content.Body) bool {
    var walk: Walk = .{ .body = body, .folds = null };
    while (walk.next()) |node| {
        if (node.foldable or node.active_tab != null) return true;
    }
    return false;
}

/// The parts that the user opened or closed.
pub const Folds = struct {
    chosen: std.AutoHashMapUnmanaged(Key, bool) = .empty,

    pub const empty: Folds = .{};

    pub fn deinit(self: *Folds, gpa: Allocator) void {
        self.chosen.deinit(gpa);
        self.* = undefined;
    }

    pub fn isOpen(self: *const Folds, key: Key, initial: ?content.Part.Fold) bool {
        return self.chosen.get(key) orelse (initial != .collapsed);
    }

    pub fn set(self: *Folds, gpa: Allocator, key: Key, open: bool) Allocator.Error!void {
        try self.chosen.put(gpa, key, open);
    }

    /// Drops the choices for parts that `body`, with keys from `root`, does
    /// not have. Keeps every choice when memory runs out.
    pub fn retain(self: *Folds, gpa: Allocator, body: content.Body, root: Key) void {
        if (self.chosen.count() == 0) return;
        var kept: std.AutoHashMapUnmanaged(Key, bool) = .empty;
        var walk: Walk = .{ .body = body, .folds = self, .root = root };
        while (walk.next()) |node| {
            const open = self.chosen.get(node.key) orelse continue;
            kept.put(gpa, node.key, open) catch {
                kept.deinit(gpa);
                return;
            };
        }
        self.chosen.deinit(gpa);
        self.chosen = kept;
    }
};

/// Active tab selections for `layout = .tabs` containers in a body.
pub const Tabs = struct {
    selected: std.AutoHashMapUnmanaged(Key, Key) = .empty,

    pub const empty: Tabs = .{};

    pub fn deinit(self: *Tabs, gpa: Allocator) void {
        self.selected.deinit(gpa);
        self.* = undefined;
    }

    pub fn get(self: *const Tabs, container: Key) ?Key {
        return self.selected.get(container);
    }

    pub fn set(self: *Tabs, gpa: Allocator, container: Key, child: Key) Allocator.Error!void {
        try self.selected.put(gpa, container, child);
    }

    /// Resolves the active direct child key for a `layout = .tabs` container,
    /// falling back to the first child when no saved selection matches.
    pub fn activeChild(self: ?*const Tabs, container: Key, children: []const content.Part) ?Key {
        if (children.len == 0) return null;
        if (self) |tabs| {
            if (tabs.selected.get(container)) |saved| {
                for (children, 0..) |child, pos| {
                    if (keyOf(container, child.id, @intCast(pos)) == saved) return saved;
                }
            }
        }
        return keyOf(container, children[0].id, 0);
    }

    /// Drops selections for containers or tabs that `body` no longer contains.
    pub fn retain(self: *Tabs, gpa: Allocator, body: content.Body, root: Key) void {
        if (self.selected.count() == 0) return;
        var kept: std.AutoHashMapUnmanaged(Key, Key) = .empty;
        var walk: Walk = .{ .body = body, .folds = null, .tabs = null, .root = root };
        while (walk.next()) |node| {
            if (node.part.layout != .tabs or node.part.parts.len == 0) continue;
            const saved = self.selected.get(node.key) orelse continue;
            const exists = for (node.part.parts, 0..) |child, pos| {
                if (keyOf(node.key, child.id, @intCast(pos)) == saved) break true;
            } else false;
            if (!exists) continue;
            kept.put(gpa, node.key, saved) catch {
                kept.deinit(gpa);
                return;
            };
        }
        self.selected.deinit(gpa);
        self.selected = kept;
    }
};

const testing = std.testing;

fn textPart(
    title: []const u8,
    fold: ?content.Part.Fold,
    id: ?[]const u8,
    text: []const u8,
    children: []const content.Part,
) content.Part {
    return .{
        .title = if (title.len > 0) .{ .text = title } else null,
        .fold = fold,
        .id = id,
        .bundle = if (text.len > 0)
            .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "x" } }} }
        else
            .{},
        .parts = children,
    };
}

test "a closed part hides the parts it contains, which keep their own state" {
    const gpa = testing.allocator;
    const src_children = [_]content.Part{
        textPart("a.zig", .collapsed, "a", "x", &.{}),
        textPart("b.zig", .expanded, "b", "x", &.{}),
    };
    const body = [_]content.Part{
        textPart("src", .expanded, "src", "", &src_children),
        textPart("docs", null, "docs", "x", &.{}),
    };
    var folds: Folds = .empty;
    defer folds.deinit(gpa);

    var walk: Walk = .{ .body = &body, .folds = &folds };
    const src = walk.next().?;
    const a = walk.next().?;
    try testing.expect(src.foldable and src.open and src.shown);
    try testing.expect(a.foldable and !a.open and a.shown);
    try testing.expectEqual(@as(u16, 1), a.depth);
    try testing.expectEqual(@as(usize, 1), a.index);

    try folds.set(gpa, a.key, true);
    try folds.set(gpa, src.key, false);
    walk = .{ .body = &body, .folds = &folds };
    try testing.expect(!walk.next().?.open);
    const hidden = walk.next().?;
    try testing.expect(hidden.open and !hidden.shown);
    try testing.expect(!walk.next().?.shown);
    const docs = walk.next().?;
    try testing.expect(docs.shown and !docs.foldable);
}

test "a choice follows a part's id when parts move and is dropped when the part leaves" {
    const gpa = testing.allocator;
    var folds: Folds = .empty;
    defer folds.deinit(gpa);
    const one = [_]content.Part{textPart("b", .collapsed, "b", "x", &.{})};
    var walk: Walk = .{ .body = &one, .folds = &folds };
    try folds.set(gpa, walk.next().?.key, true);

    const two = [_]content.Part{ textPart("a", .collapsed, "a", "x", &.{}), one[0] };
    folds.retain(gpa, &two, 0);
    walk = .{ .body = &two, .folds = &folds };
    try testing.expect(!walk.next().?.open);
    try testing.expect(walk.next().?.open);

    folds.retain(gpa, two[0..1], 0);
    walk = .{ .body = &two, .folds = &folds };
    _ = walk.next();
    try testing.expect(!walk.next().?.open);
}

test "a part with fold and nothing under its title does not fold" {
    const body = [_]content.Part{textPart("empty", .collapsed, null, "", &.{})};
    var walk: Walk = .{ .body = &body, .folds = null };
    try testing.expect(!walk.next().?.foldable);
    try testing.expect(!anyFoldable(&body));
}
test "Walk stops at content.max_depth levels" {
    var nodes: [content.max_depth + 2]content.Part = undefined;
    var i: usize = nodes.len;
    while (i > 0) {
        i -= 1;
        nodes[i] = textPart("lvl", null, null, "x", if (i + 1 < nodes.len) nodes[i + 1 .. i + 2] else &.{});
    }
    var walk: Walk = .{ .body = nodes[0..1], .folds = null };
    var count: usize = 0;
    var deepest: u16 = 0;
    while (walk.next()) |node| {
        count += 1;
        deepest = node.depth;
    }
    try testing.expectEqual(content.max_depth, count);
    try testing.expectEqual(@as(u16, content.max_depth - 1), deepest);
}

test "Tabs selects active child, hides inactive subtrees, and falls back when removed" {
    const gpa = testing.allocator;
    const nested = [_]content.Part{textPart("Notes", .collapsed, "notes", "x", &.{})};
    const tab_children = [_]content.Part{
        textPart("Overview", .collapsed, "overview", "x", &nested),
        textPart("Arch", null, "arch", "x", &.{}),
    };
    const body = [_]content.Part{.{
        .id = "views",
        .layout = .tabs,
        .parts = &tab_children,
    }};
    try testing.expect(anyInteractive(&body));

    var tabs: Tabs = .empty;
    defer tabs.deinit(gpa);

    var walk: Walk = .{ .body = &body, .folds = null, .tabs = &tabs };
    const container = walk.next().?;
    const ov = walk.next().?;
    const notes = walk.next().?;
    const arch = walk.next().?;
    try testing.expectEqual(ov.key, container.active_tab.?);
    try testing.expect(ov.is_tab_child and !ov.foldable and ov.shown);
    try testing.expect(notes.foldable and notes.shown);
    try testing.expect(arch.is_tab_child and !arch.shown);

    try tabs.set(gpa, container.key, arch.key);
    walk = .{ .body = &body, .folds = null, .tabs = &tabs };
    try testing.expectEqual(arch.key, walk.next().?.active_tab.?);
    try testing.expect(!walk.next().?.shown);
    try testing.expect(!walk.next().?.shown);
    try testing.expect(walk.next().?.shown);

    const trimmed = [_]content.Part{.{
        .id = "views",
        .layout = .tabs,
        .parts = tab_children[0..1],
    }};
    tabs.retain(gpa, &trimmed, 0);
    walk = .{ .body = &trimmed, .folds = null, .tabs = &tabs };
    try testing.expectEqual(ov.key, walk.next().?.active_tab.?);
    try testing.expect(walk.next().?.shown);
}

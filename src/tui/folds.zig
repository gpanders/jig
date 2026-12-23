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
    /// The part's index in the flat body.
    index: usize,
    key: Key,
    /// The number of parts that contain this part.
    depth: u16,
    /// Whether the user can open and close the part.
    foldable: bool,
    /// Whether the content under the part's title shows.
    open: bool,
    /// Whether every part that contains this part is open.
    shown: bool,
};

/// Visits each part of a body in order.
pub const Walk = struct {
    body: content.Body,
    /// The user's choices. Null opens every part.
    folds: ?*const Folds,
    /// Separates the keys of bodies that share a `Folds`.
    root: Key = 0,
    index: usize = 0,
    root_children: u32 = 0,
    stack: [max_depth]Frame = undefined,
    depth: u16 = 0,

    const max_depth = std.math.maxInt(u8) + 1;
    const Frame = struct { level: u8, key: Key, children: u32, shows_children: bool };

    pub fn next(self: *Walk) ?Node {
        if (self.index >= self.body.len) return null;
        const part = &self.body[self.index];
        while (self.depth > 0 and self.stack[self.depth - 1].level >= part.level) self.depth -= 1;
        const parent: ?*Frame = if (self.depth > 0) &self.stack[self.depth - 1] else null;
        const siblings = if (parent) |frame| &frame.children else &self.root_children;
        const shown = if (parent) |frame| frame.shows_children else true;
        const key = keyOf(if (parent) |frame| frame.key else self.root, part.id, siblings.*);
        siblings.* += 1;

        const foldable = canFold(self.body, self.index);
        const open = if (!foldable) true else if (self.folds) |folds| folds.isOpen(key, part.fold) else true;
        const node: Node = .{
            .index = self.index,
            .key = key,
            .depth = self.depth,
            .foldable = foldable,
            .open = open,
            .shown = shown,
        };
        std.debug.assert(self.depth < max_depth);
        self.stack[self.depth] = .{
            .level = part.level,
            .key = key,
            .children = 0,
            .shows_children = shown and open,
        };
        self.depth += 1;
        self.index += 1;
        return node;
    }
};

fn keyOf(parent: Key, id: ?[]const u8, position: u32) Key {
    var hasher: std.hash.Wyhash = .init(parent);
    if (id) |name| {
        hasher.update("#");
        hasher.update(name);
    } else {
        hasher.update(std.mem.asBytes(&position));
    }
    return hasher.final();
}

fn canFold(body: content.Body, index: usize) bool {
    const part = &body[index];
    if (part.fold == null or part.heading() == null) return false;
    return part.bundle.entries.len > 0 or subtreeEnd(body, index) > index + 1;
}

/// The index after the last part that the part at `index` contains.
pub fn subtreeEnd(body: content.Body, index: usize) usize {
    var end = index + 1;
    while (end < body.len and body[end].level > body[index].level) end += 1;
    return end;
}

/// Whether the user can open and close a part of `body`.
pub fn anyFoldable(body: content.Body) bool {
    for (0..body.len) |index| if (canFold(body, index)) return true;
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

const testing = std.testing;

fn textPart(title: []const u8, fold: ?content.Part.Fold, id: ?[]const u8, level: u8, text: []const u8) content.Part {
    return .{
        .title = if (title.len > 0) .{ .text = title } else null,
        .fold = fold,
        .id = id,
        .level = level,
        .bundle = if (text.len > 0)
            .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "x" } }} }
        else
            .{},
    };
}

test "a closed part hides the parts it contains, which keep their own state" {
    const gpa = testing.allocator;
    const body = [_]content.Part{
        textPart("src", .expanded, "src", 0, ""),
        textPart("a.zig", .collapsed, "a", 1, "x"),
        textPart("b.zig", .expanded, "b", 1, "x"),
        textPart("docs", null, "docs", 0, "x"),
    };
    var folds: Folds = .empty;
    defer folds.deinit(gpa);

    var walk: Walk = .{ .body = &body, .folds = &folds };
    const src = walk.next().?;
    const a = walk.next().?;
    try testing.expect(src.foldable and src.open and src.shown);
    try testing.expect(a.foldable and !a.open and a.shown);
    try testing.expectEqual(@as(u16, 1), a.depth);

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
    const one = [_]content.Part{textPart("b", .collapsed, "b", 0, "x")};
    var walk: Walk = .{ .body = &one, .folds = &folds };
    try folds.set(gpa, walk.next().?.key, true);

    const two = [_]content.Part{ textPart("a", .collapsed, "a", 0, "x"), one[0] };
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
    const body = [_]content.Part{textPart("empty", .collapsed, null, 0, "")};
    var walk: Walk = .{ .body = &body, .folds = null };
    try testing.expect(!walk.next().?.foldable);
    try testing.expect(!anyFoldable(&body));
}

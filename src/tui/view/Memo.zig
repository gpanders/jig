//! Memoizes drawn surfaces across frames, so that a part of the view whose
//! inputs did not change is not laid out again.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const transcripts = @import("../transcript.zig");
const view_markdown = @import("markdown.zig");

const Memo = @This();

gpa: Allocator,
entries: std.array_hash_map.Auto(Id, *Entry) = .empty,
/// The arenas of swept entries, for new entries, so that scrolling does
/// not map and unmap memory on each frame.
spare: std.ArrayList(std.heap.ArenaAllocator) = .empty,
/// The width method of the screen the surfaces are drawn for.
width_method: vaxis.gwidth.Method = .wcwidth,
/// Increments whenever an entry arena is reset or destroyed.
generation: u64 = 0,

/// Names a memoized surface: a whole transcript item, or one part of it.
pub const Id = struct {
    item: usize,
    part: u32 = 0,
};

/// The inputs of a memoized surface. The text slices identify the
/// content: a change moves or grows them.
pub const Key = struct {
    width: u16,
    width_method: vaxis.gwidth.Method,
    max_height: ?u16 = null,
    texts: [3][]const u8 = @splat(""),
    open: bool = false,
    /// The text can still grow.
    growing: bool = false,
    /// Scroll offset for a boxed body and whether all rows are shown.
    scroll: u32 = 0,
    full: bool = false,
    separator: bool = false,
    depth: u8 = 0,
    children: u32 = 0,
    state: transcripts.State = .ok,
    held: transcripts.ToolResult.Held = .none,
    /// How many whole seconds a running call has run.
    seconds: ?i64 = null,
    /// The parse that a block came from.
    parse: u32 = 0,
    /// Counts the changes of a text that can change in place.
    revision: u32 = 0,
};

/// Per-item cached state across frames: incremental Markdown parse and layout
/// memoization table for `id`.
pub const Scope = struct {
    memo: *Memo,
    id: Id,
    parse: *view_markdown.Parse,
};

const Entry = struct {
    /// Null until a layout succeeds.
    key: ?Key = null,
    arena: std.heap.ArenaAllocator,
    surface: vxfw.Surface = undefined,
    /// Drawn since the last sweep.
    used: bool = false,
    /// Laid out since the last sweep.
    laid_out: bool = false,
    parse: view_markdown.Parse,
};

/// Maximum arenas retained in `spare` and per-arena memory cap.
const max_spare = 32;
const spare_bytes = 256 * 1024;

pub fn init(gpa: Allocator) Memo {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Memo) void {
    self.reset();
    self.* = undefined;
}

pub fn reset(self: *Memo) void {
    self.clear();
    self.entries.deinit(self.gpa);
    self.entries = .empty;
    for (self.spare.items) |*arena| arena.deinit();
    self.spare.deinit(self.gpa);
    self.spare = .empty;
}

pub fn clear(self: *Memo) void {
    self.generation +%= 1;
    {
        self.entries.lockPointers();
        defer self.entries.unlockPointers();
        for (self.entries.values()) |entry| self.destroy(entry, false);
    }
    self.entries.clearRetainingCapacity();
}

pub fn sweep(self: *Memo) void {
    var at: usize = 0;
    while (at < self.entries.count()) {
        const entry = self.entries.values()[at];
        if (self.keeps(self.entries.keys()[at], entry)) {
            at += 1;
        } else {
            self.destroy(entry, true);
            self.entries.swapRemoveAt(at);
        }
    }
    for (self.entries.values()) |entry| {
        entry.used = false;
        entry.laid_out = false;
    }
}

fn keeps(self: *const Memo, id: Id, entry: *const Entry) bool {
    if (entry.used) return true;
    if (id.part == 0) return false;
    const item = self.entries.get(.{ .item = id.item }) orelse return false;
    return item.used and !item.laid_out;
}

fn destroy(self: *Memo, entry: *Entry, keep_arena: bool) void {
    self.generation +%= 1;
    entry.parse.deinit();
    const spared = keep_arena and self.spare.items.len < max_spare and
        entry.arena.reset(.{ .retain_with_limit = spare_bytes });
    if (spared) {
        self.spare.append(self.gpa, entry.arena) catch entry.arena.deinit();
    } else {
        entry.arena.deinit();
    }
    self.gpa.destroy(entry);
}

/// The surface of `id` at `width`, laid out again only when `key`
/// differs from the key of its last layout. To lay it out, the memo
/// calls `content.layout(ctx, width, scope)` on a copy of `content` in
/// memory that the surface keeps.
pub fn memoize(
    self: *Memo,
    id: Id,
    key: Key,
    ctx: vxfw.DrawContext,
    width: u16,
    content: anytype,
) Allocator.Error!vxfw.Surface {
    const found = try self.entries.getOrPut(self.gpa, id);
    if (!found.found_existing) {
        const created = self.gpa.create(Entry) catch |err| {
            self.entries.swapRemoveAt(found.index);
            return err;
        };
        created.* = .{
            .arena = self.spare.pop() orelse .init(self.gpa),
            .parse = .init(self.gpa),
        };
        found.value_ptr.* = created;
    }
    const entry = found.value_ptr.*;
    if (entry.key) |known| if (std.meta.eql(known, key)) {
        entry.used = true;
        return entry.surface;
    };
    self.generation +%= 1;
    _ = entry.arena.reset(.retain_capacity);
    entry.key = null;
    var entry_ctx = ctx;
    entry_ctx.arena = entry.arena.allocator();
    const owned = try entry_ctx.arena.create(@TypeOf(content.*));
    owned.* = content.*;
    const scope: Scope = .{ .memo = self, .id = id, .parse = &entry.parse };
    entry.surface = try owned.layout(entry_ctx, width, scope);
    entry.key = key;
    entry.used = true;
    entry.laid_out = true;
    return entry.surface;
}

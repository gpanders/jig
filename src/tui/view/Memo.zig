//! Memoizes drawn surfaces across frames, so that a part of the view whose
//! inputs did not change is not laid out again.

const std = @import("std");
const vaxis = @import("vaxis");
const transcripts = @import("../transcript.zig");
const view_markdown = @import("markdown.zig");

const vxfw = vaxis.vxfw;
const Allocator = std.mem.Allocator;
const Memo = @This();

gpa: Allocator,
entries: std.AutoArrayHashMapUnmanaged(Id, *Entry) = .empty,
/// The arenas of swept entries, for new entries, so that scrolling does
/// not map and unmap memory on each frame.
spare: std.ArrayList(std.heap.ArenaAllocator) = .empty,
/// The width method of the screen the surfaces are drawn for.
width_method: vaxis.gwidth.Method = .wcwidth,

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
    /// The offset of a scrolled part, and whether it shows all its rows.
    scroll: u32 = 0,
    full: bool = false,
    separator: bool = false,
    depth: u8 = 0,
    state: transcripts.State = .ok,
    /// How many whole seconds a running call has run.
    seconds: ?i64 = null,
    /// The parse that a block came from.
    parse: u32 = 0,
    /// Counts the changes of a text that can change in place.
    revision: u32 = 0,
};

/// What a layout keeps across frames: the Markdown parse of `id`, and
/// the memo, to memoize the parts of `id`.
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

/// How many arenas `spare` keeps, and how much memory each one keeps.
const max_spare = 32;
const spare_bytes = 256 * 1024;

pub fn init(gpa: Allocator) Memo {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Memo) void {
    self.clear();
    self.entries.deinit(self.gpa);
    for (self.spare.items) |*arena| arena.deinit();
    self.spare.deinit(self.gpa);
}

/// Forgets every surface.
pub fn clear(self: *Memo) void {
    for (self.entries.values()) |entry| self.destroy(entry, false);
    self.entries.clearRetainingCapacity();
}

/// Forgets the surfaces that were not drawn since the last sweep. The
/// part of an item stays while the item is drawn as it was, since the
/// surface of the item holds it.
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

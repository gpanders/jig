//! Session surface store with separate persisted and non-persisted LRU limits,
//! creation-order iteration, body artifact reuse, and coalesced loop notifications.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const deep = @import("../base/owned.zig");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const Journal = @import("../session/Journal.zig");
const Runtime = @import("../tools/Runtime.zig");
const DeferredContent = @import("DeferredContent.zig");

const Surfaces = @This();

/// Callback fired once when pending surface changes transition from empty to non-empty.
pub const Changed = struct {
    ctx: *anyopaque,
    notify: *const fn (ctx: *anyopaque) void,
};

/// Hydrated persisted surface loaded from a resumed journal.
pub const Initial = struct {
    surface: protocol.Surface,
    journal_parts: []const Journal.Display.Part = &.{},
    data_file: []const u8 = "",

    pub fn deinit(self: Initial, gpa: Allocator) void {
        deep.deinit(gpa, self);
    }
};

/// Result of checking whether an existing persisted surface matches an incoming update.
pub const PersistedMatch = struct {
    reuse_body: bool = false,
    reuse_data: bool = false,
};

/// Parameters for committing a surface create or update.
pub const CommitInput = struct {
    id: []const u8,
    agent: []const u8,
    title: []const u8 = "",
    parts: protocol.Body = &.{},
    data: []const u8 = "",
    actions: []const []const u8 = &.{},
    time: i64,
    persist: bool,
    open: bool = false,
    reuse_body: bool = false,
    reuse_data: bool = false,
    journal_parts: []const Journal.Display.Part = &.{},
    data_file: []const u8 = "",
};

pub const CommitError = Allocator.Error || error{Retry};

/// Ordered change emitted for the single-writer loop to journal and broadcast.
pub const Change = union(enum) {
    update: Update,
    remove: Remove,

    pub const JournalOp = union(enum) {
        none,
        upsert: struct {
            parts: []const Journal.Display.Part,
            data: []const u8,
            data_file: []const u8,
        },
        remove,
    };

    pub const Update = struct {
        surface: protocol.Surface,
        content_ids: []const DeferredContent.Id,
        journal: JournalOp = .none,
    };

    pub const Remove = struct {
        id: []const u8,
        time: i64,
        persist: bool,
    };

    pub fn deinit(self: Change, gpa: Allocator) void {
        deep.deinit(gpa, self);
    }
};

/// A copy of a surface, and the IDs of its content as `DeferredContent.idsOf`
/// returns them.
pub const Listed = struct {
    surface: protocol.Surface,
    content_ids: []const DeferredContent.Id,

    pub fn deinit(self: Listed, gpa: Allocator) void {
        deep.deinit(gpa, self);
    }
};

const Entry = struct {
    surface: protocol.Surface,
    content_ids: []const DeferredContent.Id,
    persist: bool,
    updated_seq: u64 = 0,
    journal_parts: []const Journal.Display.Part = &.{},
    data_file: []const u8 = "",

    fn deinit(self: Entry, gpa: Allocator) void {
        deep.deinit(gpa, self);
    }
};

const ClientViews = struct {
    surface_id: []const u8,
    client: u32,
    ui: []const u8,
    views: []const protocol.SurfaceView,

    fn deinit(self: ClientViews, gpa: Allocator) void {
        deep.deinit(gpa, self);
    }
};

gpa: Allocator,
io: Io,
state: Locked(State) = .init(.{}),

const State = struct {
    entries: std.ArrayList(Entry) = .empty,
    pending: std.ArrayList(Change) = .empty,
    view_sets: std.ArrayList(ClientViews) = .empty,
    seq: u64 = 0,
    notified: bool = false,
    changed: ?Changed = null,

    fn pruneViewsForSurface(self: *State, gpa: Allocator, surface_id: []const u8) void {
        var i: usize = 0;
        while (i < self.view_sets.items.len) {
            if (std.mem.eql(u8, self.view_sets.items[i].surface_id, surface_id)) {
                self.view_sets.items[i].deinit(gpa);
                _ = self.view_sets.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn collectViews(
        self: *const State,
        gpa: Allocator,
        surface_id: []const u8,
    ) Allocator.Error![]const Runtime.SurfaceViewer {
        var found: std.ArrayList(Runtime.SurfaceViewer) = .empty;
        defer found.deinit(gpa);
        for (self.view_sets.items) |set| {
            if (!std.mem.eql(u8, set.surface_id, surface_id)) continue;
            for (set.views) |view| try found.append(gpa, .{
                .ui = set.ui,
                .cols = view.cols,
                .rows = view.rows,
                .width = view.width,
                .height = view.height,
            });
        }
        return deep.dupe(gpa, found.items);
    }

    fn takeNotify(self: *State) ?Changed {
        if (self.notified) return null;
        const cb = self.changed orelse return null;
        self.notified = true;
        return cb;
    }

    fn findIndex(self: *const State, id: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, idx| {
            if (std.mem.eql(u8, entry.surface.id, id)) return idx;
        }
        return null;
    }

    fn findEvictionVictim(
        self: *const State,
        existing_idx: ?usize,
        was_persisted: bool,
        target_persist: bool,
    ) ?usize {
        const adding_to_group = existing_idx == null or was_persisted != target_persist;
        if (!adding_to_group) return null;
        var count: usize = 0;
        var oldest: ?usize = null;
        for (self.entries.items, 0..) |entry, idx| {
            if (entry.persist != target_persist) continue;
            count += 1;
            if (oldest) |best| {
                const best_entry = self.entries.items[best];
                if (entry.surface.updated_ms < best_entry.surface.updated_ms or
                    (entry.surface.updated_ms == best_entry.surface.updated_ms and
                        entry.updated_seq < best_entry.updated_seq))
                {
                    oldest = idx;
                }
            } else {
                oldest = idx;
            }
        }
        return if (count >= Journal.max_surfaces) oldest else null;
    }
};

pub fn init(gpa: Allocator, io: Io) Surfaces {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(self: *Surfaces) void {
    for (self.state.inner.entries.items) |entry| entry.deinit(self.gpa);
    self.state.inner.entries.deinit(self.gpa);
    for (self.state.inner.pending.items) |change| change.deinit(self.gpa);
    self.state.inner.pending.deinit(self.gpa);
    for (self.state.inner.view_sets.items) |set| set.deinit(self.gpa);
    self.state.inner.view_sets.deinit(self.gpa);
    self.* = undefined;
}

/// Installs or clears the change notification callback.
pub fn setChanged(self: *Surfaces, changed: ?Changed) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.changed = changed;
}

/// Loads hydrated persisted surfaces from a resumed journal without emitting pending changes.
pub fn loadInitial(self: *Surfaces, initial: []const Initial) Allocator.Error!void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    for (initial) |item| {
        assert(!item.surface.open);
        const content_ids = try DeferredContent.idsOf(self.gpa, item.surface.agent, item.surface.parts);
        defer self.gpa.free(content_ids);
        const entry = try deep.dupe(self.gpa, Entry{
            .surface = item.surface,
            .content_ids = content_ids,
            .persist = true,
            .updated_seq = state.seq + 1,
            .journal_parts = item.journal_parts,
            .data_file = item.data_file,
        });
        errdefer entry.deinit(self.gpa);
        try state.entries.append(self.gpa, entry);
        state.seq += 1;
    }
}

/// Checks whether an existing persisted surface matches `parts` and `data` so callers can reuse artifacts.
pub fn matchPersisted(self: *Surfaces, id: []const u8, parts: protocol.Body, data: []const u8) PersistedMatch {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    const idx = state.findIndex(id) orelse return .{};
    const entry = state.entries.items[idx];
    if (!entry.persist) return .{};
    return .{
        .reuse_body = content.eqlBody(entry.surface.parts, parts),
        .reuse_data = std.mem.eql(u8, entry.surface.data.text, data),
    };
}

/// Commits a surface create or update, enforces per-group LRU limits, and queues loop changes.
pub fn commitSet(self: *Surfaces, input: CommitInput) CommitError!void {
    assert(input.id.len > 0);
    assert(input.agent.len > 0);
    const content_ids = try DeferredContent.idsOf(self.gpa, input.agent, input.parts);
    defer self.gpa.free(content_ids);
    const notify_cb = blk: {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        break :blk try self.commitSetLocked(guard.value, input, content_ids);
    };
    if (notify_cb) |cb| cb.notify(cb.ctx);
}

fn commitSetLocked(
    self: *Surfaces,
    state: *State,
    input: CommitInput,
    content_ids: []const DeferredContent.Id,
) CommitError!?Changed {
    var existing_idx = state.findIndex(input.id);
    if (input.persist and (input.reuse_body or input.reuse_data)) {
        const idx = existing_idx orelse return error.Retry;
        const entry = state.entries.items[idx];
        if (!entry.persist) return error.Retry;
        if (input.reuse_body and !content.eqlBody(entry.surface.parts, input.parts)) return error.Retry;
        if (input.reuse_data and !std.mem.eql(u8, entry.surface.data.text, input.data)) return error.Retry;
    }

    const was_persisted = if (existing_idx) |idx| state.entries.items[idx].persist else false;
    const version: u64 = if (existing_idx) |idx| state.entries.items[idx].surface.version + 1 else 1;
    const jparts_src: []const Journal.Display.Part = if (!input.persist)
        &.{}
    else if (input.reuse_body)
        state.entries.items[existing_idx.?].journal_parts
    else
        input.journal_parts;
    const dfile_src: []const u8 = if (!input.persist)
        ""
    else if (input.reuse_data)
        state.entries.items[existing_idx.?].data_file
    else
        input.data_file;

    var new_entry = try buildEntry(self.gpa, input, content_ids, version, jparts_src, dfile_src);
    errdefer new_entry.deinit(self.gpa);

    const upd_change = try buildUpdateChange(self.gpa, new_entry, was_persisted, input.open);
    errdefer (Change{ .update = upd_change }).deinit(self.gpa);

    const victim_idx = state.findEvictionVictim(existing_idx, was_persisted, input.persist);
    const evicted_id: ?[]const u8 = if (victim_idx) |v|
        try self.gpa.dupe(u8, state.entries.items[v].surface.id)
    else
        null;
    errdefer if (evicted_id) |eid| self.gpa.free(eid);

    try state.entries.ensureUnusedCapacity(self.gpa, 1);
    try state.pending.ensureUnusedCapacity(self.gpa, if (victim_idx != null) 2 else 1);

    state.seq += 1;
    new_entry.updated_seq = state.seq;
    if (victim_idx) |v| {
        state.pruneViewsForSurface(self.gpa, state.entries.items[v].surface.id);
        state.entries.items[v].deinit(self.gpa);
        _ = state.entries.orderedRemove(v);
        if (existing_idx) |idx| {
            if (v < idx) existing_idx = idx - 1;
        }
        state.pending.appendAssumeCapacity(.{ .remove = .{
            .id = evicted_id.?,
            .time = input.time,
            .persist = input.persist,
        } });
    }
    if (existing_idx) |idx| {
        state.entries.items[idx].deinit(self.gpa);
        state.entries.items[idx] = new_entry;
    } else {
        state.entries.appendAssumeCapacity(new_entry);
    }
    state.pending.appendAssumeCapacity(.{ .update = upd_change });
    return state.takeNotify();
}

/// Removes surface `id` if present and queues a removal change. Returns whether it existed.
pub fn remove(self: *Surfaces, id: []const u8, time: i64) Allocator.Error!bool {
    return self.removeInternal(id, time, true);
}

/// Removes surface `id` if present and queues a removal change without invoking the notify callback.
pub fn removeQuiet(self: *Surfaces, id: []const u8, time: i64) Allocator.Error!bool {
    return self.removeInternal(id, time, false);
}

fn removeInternal(self: *Surfaces, id: []const u8, time: i64, notify: bool) Allocator.Error!bool {
    const result = blk: {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const state = guard.value;
        const idx = state.findIndex(id) orelse return false;
        const id_copy = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(id_copy);
        try state.pending.ensureUnusedCapacity(self.gpa, 1);
        const was_persisted = state.entries.items[idx].persist;
        state.pruneViewsForSurface(self.gpa, id);
        state.entries.items[idx].deinit(self.gpa);
        _ = state.entries.orderedRemove(idx);
        state.pending.appendAssumeCapacity(.{ .remove = .{
            .id = id_copy,
            .time = time,
            .persist = was_persisted,
        } });
        break :blk if (notify) state.takeNotify() else null;
    };
    if (result) |cb| cb.notify(cb.ctx);
    return true;
}

/// Returns an owned copy of surface `id`, or null when absent.
pub fn get(self: *Surfaces, gpa: Allocator, id: []const u8) Allocator.Error!?protocol.Surface {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    const idx = state.findIndex(id) orelse return null;
    return try state.entries.items[idx].surface.dupe(gpa);
}

/// Returns owned copies of all active surfaces in creation order.
pub fn list(self: *Surfaces, gpa: Allocator) Allocator.Error![]const Listed {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    const shown = try gpa.alloc(Listed, state.entries.items.len);
    defer gpa.free(shown);
    for (shown, state.entries.items) |*item, entry| {
        item.* = .{ .surface = entry.surface, .content_ids = entry.content_ids };
    }
    return deep.dupe(gpa, shown);
}

/// A copy of the source with this ID in `arena`, or null when no surface has it.
pub fn findContent(self: *Surfaces, arena: Allocator, id: []const u8) Allocator.Error!?DeferredContent.Source {
    const found = blk: {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        for (guard.value.entries.items) |entry| {
            const match = DeferredContent.entryOf(entry.surface.parts, entry.content_ids, id) orelse continue;
            break :blk .{ try arena.dupe(u8, entry.surface.agent), try match.dupe(arena) };
        }
        return null;
    };
    const agent, const entry = found;
    const body = try DeferredContent.bodyOf(arena, entry) orelse return null;
    return .{ .agent = agent, .mime = entry.mime, .body = body };
}

/// Replaces `client`'s active views for `surface_id`. Returns whether the
/// stored views for `surface_id` changed. Ignores unknown surfaces.
pub fn setClientViews(
    self: *Surfaces,
    client: u32,
    ui: []const u8,
    surface_id: []const u8,
    views: []const protocol.SurfaceView,
) Allocator.Error!bool {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    if (state.findIndex(surface_id) == null) return false;

    var existing_idx: ?usize = null;
    for (state.view_sets.items, 0..) |set, idx| {
        if (set.client == client and std.mem.eql(u8, set.surface_id, surface_id)) {
            existing_idx = idx;
            break;
        }
    }

    if (views.len == 0) {
        const idx = existing_idx orelse return false;
        state.view_sets.items[idx].deinit(self.gpa);
        _ = state.view_sets.orderedRemove(idx);
        return true;
    }

    if (existing_idx) |idx| {
        const current = state.view_sets.items[idx];
        if (std.mem.eql(u8, current.ui, ui) and deep.eql(current.views, views)) {
            return false;
        }
    }

    const replacement = try deep.dupe(self.gpa, ClientViews{
        .surface_id = surface_id,
        .client = client,
        .ui = ui,
        .views = views,
    });
    errdefer replacement.deinit(self.gpa);
    if (existing_idx) |idx| {
        state.view_sets.items[idx].deinit(self.gpa);
        state.view_sets.items[idx] = replacement;
    } else {
        try state.view_sets.append(self.gpa, replacement);
    }
    return true;
}

/// Clears all active views owned by `client` and returns duped ids of the
/// live surfaces whose views changed.
pub fn removeClientViews(
    self: *Surfaces,
    gpa: Allocator,
    client: u32,
) Allocator.Error![]const []const u8 {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;

    var affected: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (affected.items) |id| gpa.free(id);
        affected.deinit(gpa);
    }

    var i: usize = 0;
    while (i < state.view_sets.items.len) {
        if (state.view_sets.items[i].client != client) {
            i += 1;
            continue;
        }
        const surface_id = state.view_sets.items[i].surface_id;
        if (state.findIndex(surface_id) != null) {
            const copy = try gpa.dupe(u8, surface_id);
            errdefer gpa.free(copy);
            try affected.append(gpa, copy);
        }
        state.view_sets.items[i].deinit(self.gpa);
        _ = state.view_sets.orderedRemove(i);
    }
    return try affected.toOwnedSlice(gpa);
}

/// Returns active views for live surface `id`, or null when the surface is absent.
pub fn viewsOf(
    self: *Surfaces,
    gpa: Allocator,
    id: []const u8,
) Allocator.Error!?[]const Runtime.SurfaceViewer {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    if (state.findIndex(id) == null) return null;
    return try state.collectViews(gpa, id);
}

/// Returns an owned copy of surface `id` with its active UI views, or null when absent.
pub fn getWithViews(self: *Surfaces, gpa: Allocator, id: []const u8) Allocator.Error!?Runtime.Surface {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    const idx = state.findIndex(id) orelse return null;
    const surf = try state.entries.items[idx].surface.dupe(gpa);
    errdefer surf.deinit(gpa);
    const views = try state.collectViews(gpa, id);
    return .{ .surface = surf, .views = views };
}

/// Returns owned copies of all active surfaces with their active UI views in creation order.
pub fn listWithViews(self: *Surfaces, gpa: Allocator) Allocator.Error![]const Runtime.Surface {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shown = try arena.alloc(Runtime.Surface, state.entries.items.len);
    for (shown, state.entries.items) |*item, entry| {
        item.* = .{ .surface = entry.surface, .views = try state.collectViews(arena, entry.surface.id) };
    }
    return deep.dupe(gpa, shown);
}

/// Reports whether surface `surface_id` allows invoking action `name`.
pub fn allowsAction(self: *Surfaces, surface_id: []const u8, name: []const u8) bool {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    const idx = state.findIndex(surface_id) orelse return false;
    for (state.entries.items[idx].surface.actions) |allowed| {
        if (std.mem.eql(u8, allowed, name)) return true;
    }
    return false;
}

/// Drains all queued changes in serialization order and re-arms notifications.
pub fn drainPending(self: *Surfaces) std.ArrayList(Change) {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    state.notified = false;
    const out = state.pending;
    state.pending = .empty;
    return out;
}

fn buildEntry(
    gpa: Allocator,
    input: CommitInput,
    content_ids: []const DeferredContent.Id,
    version: u64,
    jparts_src: []const Journal.Display.Part,
    dfile_src: []const u8,
) Allocator.Error!Entry {
    return deep.dupe(gpa, Entry{
        .surface = .{
            .id = input.id,
            .agent = input.agent,
            .title = input.title,
            .parts = input.parts,
            .data = .{ .text = input.data },
            .actions = input.actions,
            .version = version,
            .updated_ms = input.time,
        },
        .content_ids = content_ids,
        .persist = input.persist,
        .journal_parts = jparts_src,
        .data_file = dfile_src,
    });
}

fn buildUpdateChange(
    gpa: Allocator,
    entry: Entry,
    was_persisted: bool,
    open: bool,
) Allocator.Error!Change.Update {
    var update: Change.Update = .{ .surface = entry.surface, .content_ids = entry.content_ids };
    update.surface.open = open;
    if (entry.persist) {
        update.journal = .{ .upsert = .{
            .parts = entry.journal_parts,
            .data = if (entry.data_file.len == 0) entry.surface.data.text else "",
            .data_file = entry.data_file,
        } };
    } else if (was_persisted) update.journal = .remove;
    return deep.dupe(gpa, update);
}

test "separate LRU eviction limits keep persisted and non-persisted groups isolated" {
    const testing = std.testing;
    var store: Surfaces = .init(testing.allocator, testing.io);
    defer store.deinit();

    var id_buf: [32]u8 = undefined;
    for (0..Journal.max_surfaces) |i| {
        const id = std.mem.print(&id_buf, "p-{d}", .{i}) catch unreachable;
        try store.commitSet(.{
            .id = id,
            .agent = "root",
            .title = id,
            .time = 1000 + @as(i64, @intCast(i)),
            .persist = true,
        });
    }
    for (0..Journal.max_surfaces) |i| {
        const id = std.mem.print(&id_buf, "e-{d}", .{i}) catch unreachable;
        try store.commitSet(.{ .id = id, .agent = "root", .title = id, .time = 2000, .persist = false });
    }
    var initial_drain = store.drainPending();
    for (initial_drain.items) |ch| ch.deinit(testing.allocator);
    initial_drain.deinit(testing.allocator);

    try store.commitSet(.{ .id = "e-0", .agent = "root", .title = "bumped", .time = 2000, .persist = false });
    try store.commitSet(.{ .id = "e-extra", .agent = "root", .title = "extra", .time = 3000, .persist = false });

    var drained = store.drainPending();
    defer {
        for (drained.items) |ch| ch.deinit(testing.allocator);
        drained.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 3), drained.items.len);
    try testing.expectEqualStrings("e-0", drained.items[0].update.surface.id);
    try testing.expectEqual(@as(u64, 2), drained.items[0].update.surface.version);
    try testing.expectEqualStrings("e-1", drained.items[1].remove.id);
    try testing.expect(!drained.items[1].remove.persist);
    try testing.expectEqualStrings("e-extra", drained.items[2].update.surface.id);

    const p0 = (try store.get(testing.allocator, "p-0")).?;
    defer p0.deinit(testing.allocator);
    try testing.expectEqualStrings("p-0", p0.id);
    try testing.expect((try store.get(testing.allocator, "e-1")) == null);

    try store.commitSet(.{ .id = "p-extra", .agent = "root", .title = "p-extra", .time = 4000, .persist = true });
    var drained2 = store.drainPending();
    defer {
        for (drained2.items) |ch| ch.deinit(testing.allocator);
        drained2.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 2), drained2.items.len);
    try testing.expectEqualStrings("p-0", drained2.items[0].remove.id);
    try testing.expect(drained2.items[0].remove.persist);
    try testing.expectEqualStrings("p-extra", drained2.items[1].update.surface.id);
    try testing.expect((try store.get(testing.allocator, "p-0")) == null);
    const e0 = (try store.get(testing.allocator, "e-0")).?;
    defer e0.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 2), e0.version);
}

test "body artifact reuse and persist transitions behave cleanly" {
    const testing = std.testing;
    var store: Surfaces = .init(testing.allocator, testing.io);
    defer store.deinit();

    const body = [_]content.Part{.{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_html, .value = .{ .text = "<h1>Hi</h1>" } }} },
    }};
    const jparts = [_]Journal.Display.Part{.{
        .artifacts = &.{.{ .mime = content.mime_html, .file = "a1.html", .bytes = 11 }},
    }};
    try store.commitSet(.{
        .id = "dash",
        .agent = "root",
        .parts = &body,
        .data = "{\"v\":1}",
        .time = 100,
        .persist = true,
        .journal_parts = &jparts,
        .data_file = "a2.json",
    });
    const matched = store.matchPersisted("dash", &body, "{\"v\":2}");
    try testing.expect(matched.reuse_body);
    try testing.expect(!matched.reuse_data);

    try store.commitSet(.{
        .id = "dash",
        .agent = "root",
        .parts = &body,
        .data = "{\"v\":2}",
        .time = 200,
        .persist = true,
        .reuse_body = true,
        .data_file = "a3.json",
    });
    try store.commitSet(.{
        .id = "dash",
        .agent = "root",
        .parts = &body,
        .data = "{\"v\":3}",
        .time = 300,
        .persist = false,
    });
    var drained = store.drainPending();
    defer {
        for (drained.items) |ch| ch.deinit(testing.allocator);
        drained.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 3), drained.items.len);
    try testing.expectEqualStrings("a1.html", drained.items[1].update.journal.upsert.parts[0].artifacts[0].file);
    try testing.expectEqualStrings("a3.json", drained.items[1].update.journal.upsert.data_file);
    try testing.expect(drained.items[2].update.journal == .remove);
}

test "surface views track clients, deduplicate updates, and prune on remove and disconnect" {
    const testing = std.testing;
    var store: Surfaces = .init(testing.allocator, testing.io);
    defer store.deinit();

    try testing.expect(!(try store.setClientViews(1, "tui", "missing", &.{.{ .cols = 80, .rows = 24 }})));
    try testing.expect((try store.viewsOf(testing.allocator, "missing")) == null);

    try store.commitSet(.{ .id = "nvim", .agent = "root", .title = "Neovim", .time = 100, .persist = false });
    try testing.expect(try store.setClientViews(1, "tui", "nvim", &.{.{ .cols = 118, .rows = 68 }}));
    try testing.expect(!(try store.setClientViews(1, "tui", "nvim", &.{.{ .cols = 118, .rows = 68 }})));
    try testing.expect(try store.setClientViews(
        2,
        "web",
        "nvim",
        &.{.{ .cols = 90, .rows = 40, .width = 720, .height = 640 }},
    ));

    const snap = (try store.getWithViews(testing.allocator, "nvim")).?;
    defer snap.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), snap.views.len);
    try testing.expectEqualStrings("tui", snap.views[0].ui);
    try testing.expectEqual(@as(?u32, 118), snap.views[0].cols);
    try testing.expectEqual(@as(?u32, 68), snap.views[0].rows);
    try testing.expectEqualStrings("web", snap.views[1].ui);
    try testing.expectEqual(@as(?u32, 720), snap.views[1].width);
    try testing.expectEqual(@as(?u32, 640), snap.views[1].height);

    const affected = try store.removeClientViews(testing.allocator, 1);
    defer {
        for (affected) |id| testing.allocator.free(id);
        testing.allocator.free(affected);
    }
    try testing.expectEqual(@as(usize, 1), affected.len);
    try testing.expectEqualStrings("nvim", affected[0]);

    const after_disconnect = (try store.viewsOf(testing.allocator, "nvim")).?;
    defer Runtime.SurfaceViewer.deinitSlice(testing.allocator, after_disconnect);
    try testing.expectEqual(@as(usize, 1), after_disconnect.len);
    try testing.expectEqualStrings("web", after_disconnect[0].ui);

    try testing.expect(try store.setClientViews(2, "web", "nvim", &.{}));
    try testing.expect(!(try store.setClientViews(2, "web", "nvim", &.{})));
    const empty_views = (try store.viewsOf(testing.allocator, "nvim")).?;
    defer Runtime.SurfaceViewer.deinitSlice(testing.allocator, empty_views);
    try testing.expectEqual(@as(usize, 0), empty_views.len);

    try testing.expect(try store.setClientViews(2, "web", "nvim", &.{.{ .width = 400, .height = 300 }}));
    try testing.expect(try store.remove("nvim", 200));
    try testing.expect((try store.viewsOf(testing.allocator, "nvim")) == null);
    try store.commitSet(.{ .id = "nvim", .agent = "root", .title = "Neovim", .time = 300, .persist = false });
    const recreated = (try store.viewsOf(testing.allocator, "nvim")).?;
    defer Runtime.SurfaceViewer.deinitSlice(testing.allocator, recreated);
    try testing.expectEqual(@as(usize, 0), recreated.len);
}

test "commitSet emits open hint only on live change and keeps stored surface open false" {
    const testing = std.testing;
    var store: Surfaces = .init(testing.allocator, testing.io);
    defer store.deinit();

    try store.commitSet(.{ .id = "quiet", .agent = "root", .title = "Quiet", .time = 100, .persist = false });
    try store.commitSet(.{
        .id = "shown",
        .agent = "root",
        .title = "Shown",
        .time = 200,
        .persist = true,
        .open = true,
    });

    var drained = store.drainPending();
    defer {
        for (drained.items) |ch| ch.deinit(testing.allocator);
        drained.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 2), drained.items.len);
    try testing.expect(!drained.items[0].update.surface.open);
    try testing.expect(drained.items[1].update.surface.open);

    const stored = (try store.get(testing.allocator, "shown")).?;
    defer stored.deinit(testing.allocator);
    try testing.expect(!stored.open);

    const listed = try store.list(testing.allocator);
    defer {
        for (listed) |item| item.deinit(testing.allocator);
        testing.allocator.free(listed);
    }
    try testing.expectEqual(@as(usize, 2), listed.len);
    try testing.expect(!listed[0].surface.open);
    try testing.expect(!listed[1].surface.open);
}

test "surfaces with views are copied or freed whole when memory runs out" {
    const testing = std.testing;
    var store: Surfaces = .init(testing.allocator, testing.io);
    defer store.deinit();
    try store.commitSet(.{
        .id = "a",
        .agent = "root",
        .title = "A",
        .actions = &.{"run"},
        .time = 1,
        .persist = false,
    });
    _ = try store.setClientViews(1, "tui", "a", &.{ .{ .cols = 80 }, .{ .cols = 40 } });
    _ = try store.setClientViews(2, "web", "a", &.{.{ .width = 900 }});

    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, surfaces: *Surfaces) !void {
            const one = (try surfaces.getWithViews(gpa, "a")).?;
            defer one.deinit(gpa);
            try testing.expectEqual(3, one.views.len);
            const all = try surfaces.listWithViews(gpa);
            defer deep.deinit(gpa, all);
            try testing.expectEqualStrings("web", all[0].views[2].ui);
        }
    }.run, .{&store});
}

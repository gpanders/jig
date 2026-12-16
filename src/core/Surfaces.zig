//! Session surface store with separate persisted and non-persisted LRU limits,
//! creation-order iteration, body artifact reuse, and coalesced loop notifications.

const std = @import("std");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const Locked = @import("../base/Locked.zig").Locked;
const Journal = @import("../session/Journal.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;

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
        self.surface.deinit(gpa);
        Journal.freeDisplayParts(gpa, self.journal_parts);
        if (self.data_file.len > 0) gpa.free(self.data_file);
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
    agent: []const u8 = "",
    title: []const u8 = "",
    parts: protocol.Body = &.{},
    data: []const u8 = "",
    actions: []const []const u8 = &.{},
    time: i64,
    persist: bool,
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
        journal: JournalOp = .none,
    };

    pub const Remove = struct {
        id: []const u8,
        time: i64,
        persist: bool,
    };

    pub fn deinit(self: Change, gpa: Allocator) void {
        switch (self) {
            .update => |upd| {
                upd.surface.deinit(gpa);
                switch (upd.journal) {
                    .none, .remove => {},
                    .upsert => |j| {
                        Journal.freeDisplayParts(gpa, j.parts);
                        if (j.data.len > 0) gpa.free(j.data);
                        if (j.data_file.len > 0) gpa.free(j.data_file);
                    },
                }
            },
            .remove => |rem| gpa.free(rem.id),
        }
    }
};

const Entry = struct {
    surface: protocol.Surface,
    persist: bool,
    updated_seq: u64 = 0,
    journal_parts: []const Journal.Display.Part = &.{},
    data_file: []const u8 = "",

    fn deinit(self: Entry, gpa: Allocator) void {
        self.surface.deinit(gpa);
        Journal.freeDisplayParts(gpa, self.journal_parts);
        if (self.data_file.len > 0) gpa.free(self.data_file);
    }
};

gpa: Allocator,
io: Io,
state: Locked(State) = .init(.{}),

const State = struct {
    entries: std.ArrayList(Entry) = .empty,
    pending: std.ArrayList(Change) = .empty,
    seq: u64 = 0,
    notified: bool = false,
    changed: ?Changed = null,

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
        const surf = try item.surface.dupe(self.gpa);
        errdefer surf.deinit(self.gpa);
        const jparts = try Journal.dupeDisplayParts(self.gpa, item.journal_parts);
        errdefer Journal.freeDisplayParts(self.gpa, jparts);
        const dfile: []const u8 = if (item.data_file.len > 0) try self.gpa.dupe(u8, item.data_file) else "";
        errdefer if (dfile.len > 0) self.gpa.free(dfile);
        state.seq += 1;
        try state.entries.append(self.gpa, .{
            .surface = surf,
            .persist = true,
            .updated_seq = state.seq,
            .journal_parts = jparts,
            .data_file = dfile,
        });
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
    const notify_cb = blk: {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        break :blk try self.commitSetLocked(guard.value, input);
    };
    if (notify_cb) |cb| cb.notify(cb.ctx);
}

fn commitSetLocked(self: *Surfaces, state: *State, input: CommitInput) CommitError!?Changed {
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

    var new_entry = try buildEntry(self.gpa, input, version, jparts_src, dfile_src);
    errdefer new_entry.deinit(self.gpa);

    const upd_change = try buildUpdateChange(self.gpa, new_entry, was_persisted);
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
pub fn list(self: *Surfaces, gpa: Allocator) Allocator.Error![]const protocol.Surface {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    if (state.entries.items.len == 0) return &.{};
    const out = try gpa.alloc(protocol.Surface, state.entries.items.len);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |item| item.deinit(gpa);
        gpa.free(out);
    }
    for (state.entries.items) |entry| {
        out[made] = try entry.surface.dupe(gpa);
        made += 1;
    }
    return out;
}

/// Returns owned copies of all active surfaces with parts negotiated for `accept`.
pub fn describeAll(
    self: *Surfaces,
    gpa: Allocator,
    accept: []const []const u8,
) Allocator.Error![]const protocol.Surface {
    const raw = try self.list(gpa);
    if (raw.len == 0) return raw;
    const out: []protocol.Surface = @constCast(raw);
    errdefer {
        for (out) |item| item.deinit(gpa);
        gpa.free(out);
    }
    for (out) |*item| {
        const filtered = try content.negotiateBody(gpa, item.parts, accept);
        content.deinitBody(gpa, item.parts);
        item.parts = filtered;
    }
    return out;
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
    version: u64,
    jparts_src: []const Journal.Display.Part,
    dfile_src: []const u8,
) Allocator.Error!Entry {
    const surf: protocol.Surface = try (protocol.Surface{
        .id = input.id,
        .agent = input.agent,
        .title = input.title,
        .parts = input.parts,
        .data = .{ .text = input.data },
        .actions = input.actions,
        .version = version,
        .updated_ms = input.time,
    }).dupe(gpa);
    errdefer surf.deinit(gpa);
    const jparts = try Journal.dupeDisplayParts(gpa, jparts_src);
    errdefer Journal.freeDisplayParts(gpa, jparts);
    const dfile: []const u8 = if (dfile_src.len > 0) try gpa.dupe(u8, dfile_src) else "";
    return .{
        .surface = surf,
        .persist = input.persist,
        .journal_parts = jparts,
        .data_file = dfile,
    };
}

fn buildUpdateChange(
    gpa: Allocator,
    entry: Entry,
    was_persisted: bool,
) Allocator.Error!Change.Update {
    const surf = try entry.surface.dupe(gpa);
    errdefer surf.deinit(gpa);
    const journal_op: Change.JournalOp = if (entry.persist) blk: {
        const jparts = try Journal.dupeDisplayParts(gpa, entry.journal_parts);
        errdefer Journal.freeDisplayParts(gpa, jparts);
        const inline_data: []const u8 = if (entry.data_file.len == 0 and entry.surface.data.text.len > 0)
            try gpa.dupe(u8, entry.surface.data.text)
        else
            "";
        errdefer if (inline_data.len > 0) gpa.free(inline_data);
        const dfile: []const u8 = if (entry.data_file.len > 0) try gpa.dupe(u8, entry.data_file) else "";
        break :blk .{ .upsert = .{ .parts = jparts, .data = inline_data, .data_file = dfile } };
    } else if (was_persisted)
        .remove
    else
        .none;
    return .{ .surface = surf, .journal = journal_op };
}

test "separate LRU eviction limits keep persisted and non-persisted groups isolated" {
    const testing = std.testing;
    var store: Surfaces = .init(testing.allocator, testing.io);
    defer store.deinit();

    var id_buf: [32]u8 = undefined;
    for (0..Journal.max_surfaces) |i| {
        const id = std.mem.print(&id_buf, "p-{d}", .{i}) catch unreachable;
        try store.commitSet(.{ .id = id, .title = id, .time = 1000 + @as(i64, @intCast(i)), .persist = true });
    }
    for (0..Journal.max_surfaces) |i| {
        const id = std.mem.print(&id_buf, "e-{d}", .{i}) catch unreachable;
        try store.commitSet(.{ .id = id, .title = id, .time = 2000, .persist = false });
    }
    var initial_drain = store.drainPending();
    for (initial_drain.items) |ch| ch.deinit(testing.allocator);
    initial_drain.deinit(testing.allocator);

    try store.commitSet(.{ .id = "e-0", .title = "bumped", .time = 2000, .persist = false });
    try store.commitSet(.{ .id = "e-extra", .title = "extra", .time = 3000, .persist = false });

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

    try store.commitSet(.{ .id = "p-extra", .title = "p-extra", .time = 4000, .persist = true });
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
        .parts = &body,
        .data = "{\"v\":2}",
        .time = 200,
        .persist = true,
        .reuse_body = true,
        .data_file = "a3.json",
    });
    try store.commitSet(.{
        .id = "dash",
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

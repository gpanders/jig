//! Variables published by extensions and agent Lua scripts, for the session
//! or for one agent. Variables can be read, listed, streamed to UIs, and
//! optionally persisted to a journal.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;

const Vars = @This();

/// Callback fired after a variable changes.
pub const Changed = struct {
    ctx: *anyopaque,
    notify: *const fn (ctx: *anyopaque) void,
};

/// One stored variable value and whether it is persisted to the journal.
pub const Entry = struct {
    json: []u8,
    persisted: bool,
};

/// One pending persisted variable update to append to a journal.
/// `json == null` clears `name`.
pub const PersistedChange = struct {
    name: []u8,
    json: ?[]u8,

    pub fn deinitSlice(gpa: Allocator, slice: []const PersistedChange) void {
        for (slice) |item| {
            gpa.free(item.name);
            if (item.json) |text| gpa.free(text);
        }
        gpa.free(slice);
    }
};

gpa: Allocator,
io: Io,
state: Locked(State) = .init(.{}),

const State = struct {
    values: std.array_hash_map.String(Entry) = .empty,
    changed_names: std.array_hash_map.String(void) = .empty,
    persisted_dirty: std.array_hash_map.String(void) = .empty,
    changed: ?Changed = null,
};

pub fn init(gpa: Allocator, io: Io) Vars {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(self: *Vars) void {
    const state = &self.state.inner;
    for (state.values.keys(), state.values.values()) |key, entry| {
        self.gpa.free(key);
        self.gpa.free(entry.json);
    }
    state.values.deinit(self.gpa);
    for (state.changed_names.keys()) |key| self.gpa.free(key);
    state.changed_names.deinit(self.gpa);
    for (state.persisted_dirty.keys()) |key| self.gpa.free(key);
    state.persisted_dirty.deinit(self.gpa);
    self.* = undefined;
}

/// Installs or clears the change notification callback.
pub fn setChanged(self: *Vars, changed: ?Changed) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.changed = changed;
}

/// Sets `name` to the JSON text `json`, or removes it when `json` is null.
/// When `persist` is true, records the change for journal persistence.
pub fn set(self: *Vars, name: []const u8, json: ?[]const u8, persist: bool) Allocator.Error!void {
    const notify = blk: {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const state = guard.value;
        var was_persisted = false;
        var unchanged_persisted = false;
        if (json) |text| {
            const copy = try self.gpa.dupe(u8, text);
            errdefer self.gpa.free(copy);
            const gop = try state.values.getOrPut(self.gpa, name);
            if (gop.found_existing) {
                was_persisted = gop.value_ptr.persisted;
                unchanged_persisted = was_persisted and persist and std.mem.eql(u8, gop.value_ptr.json, text);
                self.gpa.free(gop.value_ptr.json);
            } else {
                gop.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
                    state.values.swapRemoveAt(gop.index);
                    return err;
                };
            }
            gop.value_ptr.* = .{ .json = copy, .persisted = persist };
        } else if (state.values.fetchOrderedRemove(name)) |removed| {
            was_persisted = removed.value.persisted;
            self.gpa.free(removed.key);
            self.gpa.free(removed.value.json);
        }
        try markKey(self.gpa, &state.changed_names, name);
        const mark_persisted = (json != null and persist and !unchanged_persisted) or
            (was_persisted and (json == null or !persist));
        if (mark_persisted) try markKey(self.gpa, &state.persisted_dirty, name);
        break :blk state.changed;
    };
    if (notify) |cb| cb.notify(cb.ctx);
}

/// Returns an owned copy of the JSON value for `name`, or null when unset.
pub fn get(self: *Vars, gpa: Allocator, name: []const u8) Allocator.Error!?[]u8 {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const entry = guard.value.values.get(name) orelse return null;
    return try gpa.dupe(u8, entry.json);
}

/// Seeds persisted variables from a JSON object loaded from a journal.
/// Existing values are preserved; matching persisted values are unmarked as dirty.
pub fn seedFromJson(self: *Vars, json_obj: []const u8) Allocator.Error!void {
    if (json_obj.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json_obj, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (parsed != .object) return;

    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    var it = parsed.object.iterator();
    while (it.next()) |kv| {
        var encoded: Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &encoded.writer };
        jw.write(kv.value_ptr.*) catch return error.OutOfMemory;
        const val_json = encoded.written();
        if (state.values.get(kv.key_ptr.*)) |existing| {
            if (existing.persisted and std.mem.eql(u8, existing.json, val_json)) {
                if (state.persisted_dirty.fetchOrderedRemove(kv.key_ptr.*)) |removed| {
                    self.gpa.free(removed.key);
                }
            }
            continue;
        }
        const key_copy = try self.gpa.dupe(u8, kv.key_ptr.*);
        errdefer self.gpa.free(key_copy);
        const val_copy = try self.gpa.dupe(u8, val_json);
        errdefer self.gpa.free(val_copy);
        try state.values.put(self.gpa, key_copy, .{ .json = val_copy, .persisted = true });
    }
}

/// Copies persisted variables from `previous` that `self` has neither set nor removed.
pub fn mergePersistedFrom(self: *Vars, previous: *Vars) Allocator.Error!void {
    std.debug.assert(self != previous);
    const prev_guard = previous.state.lock(previous.io);
    defer prev_guard.unlock(previous.io);
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const prev = prev_guard.value;
    const state = guard.value;

    for (prev.values.keys(), prev.values.values()) |key, entry| {
        if (!entry.persisted) continue;
        if (state.values.contains(key) or state.changed_names.contains(key)) continue;
        const key_copy = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(key_copy);
        const val_copy = try self.gpa.dupe(u8, entry.json);
        errdefer self.gpa.free(val_copy);
        try state.values.put(self.gpa, key_copy, .{ .json = val_copy, .persisted = true });
    }
}

/// Whether `persistedChanges` would return any change.
pub fn hasPersistedChanges(self: *Vars) bool {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.persisted_dirty.count() > 0;
}

/// Drains and returns persisted variable changes since the last call.
pub fn persistedChanges(self: *Vars, gpa: Allocator) Allocator.Error![]PersistedChange {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    if (state.persisted_dirty.count() == 0) return gpa.alloc(PersistedChange, 0);

    var out: std.ArrayList(PersistedChange) = .empty;
    errdefer {
        for (out.items) |item| {
            gpa.free(item.name);
            if (item.json) |text| gpa.free(text);
        }
        out.deinit(gpa);
    }
    try out.ensureTotalCapacity(gpa, state.persisted_dirty.count());
    for (state.persisted_dirty.keys()) |key| {
        const name_copy = try gpa.dupe(u8, key);
        errdefer gpa.free(name_copy);
        const val_copy: ?[]u8 = if (state.values.get(key)) |entry|
            if (entry.persisted) try gpa.dupe(u8, entry.json) else null
        else
            null;
        out.appendAssumeCapacity(.{ .name = name_copy, .json = val_copy });
    }
    for (state.persisted_dirty.keys()) |key| self.gpa.free(key);
    state.persisted_dirty.clearRetainingCapacity();
    return out.toOwnedSlice(gpa);
}

/// Returns all current values as a JSON object in `gpa`, or an empty slice
/// when none are set.
pub fn snapshot(self: *Vars, gpa: Allocator) Allocator.Error![]u8 {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    if (guard.value.values.count() == 0) return gpa.alloc(u8, 0);
    return encodeAll(gpa, &guard.value.values);
}

/// Returns the keys that changed since the last call as a JSON object in
/// `gpa`, with `null` for each key that was removed. Returns null when
/// nothing changed.
pub fn changes(self: *Vars, gpa: Allocator) Allocator.Error!?[]u8 {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    if (state.changed_names.count() == 0) return null;
    const text = try encodeChanges(gpa, &state.values, state.changed_names.keys());
    for (state.changed_names.keys()) |key| self.gpa.free(key);
    state.changed_names.clearRetainingCapacity();
    return text;
}

/// Returns a JSON object in `gpa` encoding the difference from `old` to `new`:
/// every key added or changed in `new`, and `null` for every key present in
/// `old` but absent in `new`. Returns an empty slice when both hold the same
/// key-value pairs.
pub fn diff(gpa: Allocator, old: ?*Vars, new: ?*Vars) Allocator.Error![]u8 {
    const distinct_new: ?*Vars = if (new) |n| if (old) |o| if (n != o) n else null else n else null;
    const old_guard = if (old) |o| o.state.lock(o.io) else null;
    defer if (old) |o| if (old_guard) |g| g.unlock(o.io);
    const new_guard = if (distinct_new) |n| n.state.lock(n.io) else null;
    defer if (distinct_new) |n| if (new_guard) |g| g.unlock(n.io);

    const old_values: ?*const std.array_hash_map.String(Entry) = if (old_guard) |g| &g.value.values else null;
    const new_values: ?*const std.array_hash_map.String(Entry) = if (new_guard) |g|
        &g.value.values
    else if (new != null)
        old_values
    else
        null;

    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var count: usize = 0;

    if (new_values) |nv| {
        for (nv.keys(), nv.values()) |key, entry| {
            const same = if (old_values) |ov|
                if (ov.get(key)) |prev| std.mem.eql(u8, prev.json, entry.json) else false
            else
                false;
            if (same) continue;
            if (count == 0) jw.beginObject() catch return error.OutOfMemory;
            try writeRawField(&jw, &out.writer, key, entry.json);
            count += 1;
        }
    }
    if (old_values) |ov| {
        for (ov.keys()) |key| {
            const present = if (new_values) |nv| nv.contains(key) else false;
            if (present) continue;
            if (count == 0) jw.beginObject() catch return error.OutOfMemory;
            try writeRawField(&jw, &out.writer, key, "null");
            count += 1;
        }
    }
    if (count == 0) {
        out.deinit();
        return gpa.alloc(u8, 0);
    }
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn markKey(gpa: Allocator, set_map: *std.array_hash_map.String(void), name: []const u8) Allocator.Error!void {
    const gop = try set_map.getOrPut(gpa, name);
    if (!gop.found_existing) {
        gop.key_ptr.* = gpa.dupe(u8, name) catch |err| {
            set_map.swapRemoveAt(gop.index);
            return err;
        };
    }
}

fn encodeAll(gpa: Allocator, values: *const std.array_hash_map.String(Entry)) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    for (values.keys(), values.values()) |key, entry| {
        try writeRawField(&jw, &out.writer, key, entry.json);
    }
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeChanges(
    gpa: Allocator,
    values: *const std.array_hash_map.String(Entry),
    keys: []const []const u8,
) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    for (keys) |key| {
        try writeRawField(&jw, &out.writer, key, if (values.get(key)) |entry| entry.json else "null");
    }
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeRawField(
    jw: *std.json.Stringify,
    writer: *Io.Writer,
    key: []const u8,
    raw_value: []const u8,
) Allocator.Error!void {
    jw.objectField(key) catch return error.OutOfMemory;
    jw.beginWriteRaw() catch return error.OutOfMemory;
    writer.writeAll(raw_value) catch return error.OutOfMemory;
    jw.endWriteRaw();
}

const testing = std.testing;

test "changes holds each updated key once and emits null for removals" {
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();

    try vars.set("branch", "\"main\"", false);
    try vars.set("count", "1", false);
    try vars.set("count", "2", false);
    try vars.set("gone", "true", false);
    try vars.set("gone", null, false);

    const delta = (try vars.changes(testing.allocator)).?;
    defer testing.allocator.free(delta);
    try testing.expectEqualStrings("{\"branch\":\"main\",\"count\":2,\"gone\":null}", delta);
    try testing.expectEqual(@as(?[]u8, null), try vars.changes(testing.allocator));

    const all = try vars.snapshot(testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqualStrings("{\"branch\":\"main\",\"count\":2}", all);

    const got = (try vars.get(testing.allocator, "branch")).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\"main\"", got);
    try testing.expectEqual(@as(?[]u8, null), try vars.get(testing.allocator, "gone"));
}

test "persistedChanges tracks only persisted writes, removals, and demotions" {
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();

    try vars.set("ephemeral", "\"x\"", false);
    try vars.set("project", "\"/repo\"", true);
    const first = try vars.persistedChanges(testing.allocator);
    defer PersistedChange.deinitSlice(testing.allocator, first);
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("project", first[0].name);
    try testing.expectEqualStrings("\"/repo\"", first[0].json.?);

    try vars.set("project", "\"/repo\"", true);
    const unchanged = try vars.persistedChanges(testing.allocator);
    defer PersistedChange.deinitSlice(testing.allocator, unchanged);
    try testing.expectEqual(@as(usize, 0), unchanged.len);

    try vars.set("project", null, false);
    const removed = try vars.persistedChanges(testing.allocator);
    defer PersistedChange.deinitSlice(testing.allocator, removed);
    try testing.expectEqual(@as(usize, 1), removed.len);
    try testing.expectEqualStrings("project", removed[0].name);
    try testing.expectEqual(@as(?[]u8, null), removed[0].json);
}

test "seedFromJson restores persisted vars and unmarks matching dirty entries" {
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();

    try vars.set("project", "\"/repo\"", true);
    try vars.seedFromJson("{\"project\":\"/repo\",\"ticket\":\"T-1\"}");

    const dirty = try vars.persistedChanges(testing.allocator);
    defer PersistedChange.deinitSlice(testing.allocator, dirty);
    try testing.expectEqual(@as(usize, 0), dirty.len);

    const ticket = (try vars.get(testing.allocator, "ticket")).?;
    defer testing.allocator.free(ticket);
    try testing.expectEqualStrings("\"T-1\"", ticket);
}

test "mergePersistedFrom preserves untouched persisted vars across reloads" {
    var old: Vars = .init(testing.allocator, testing.io);
    defer old.deinit();
    var next: Vars = .init(testing.allocator, testing.io);
    defer next.deinit();

    try old.set("ephemeral", "\"drop\"", false);
    try old.set("project", "\"/repo\"", true);
    try old.set("ticket", "\"T-1\"", true);
    try next.set("ticket", null, false);

    try next.mergePersistedFrom(&old);
    const all = try next.snapshot(testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqualStrings("{\"project\":\"/repo\"}", all);
}

test "diff reports added, changed, and removed keys between two Vars" {
    var old: Vars = .init(testing.allocator, testing.io);
    defer old.deinit();
    var new: Vars = .init(testing.allocator, testing.io);
    defer new.deinit();

    try old.set("same", "\"a\"", false);
    try old.set("changed", "1", false);
    try old.set("removed", "\"bye\"", false);

    try new.set("same", "\"a\"", false);
    try new.set("changed", "2", false);
    try new.set("added", "true", false);

    const delta = try diff(testing.allocator, &old, &new);
    defer testing.allocator.free(delta);
    try testing.expectEqualStrings("{\"changed\":2,\"added\":true,\"removed\":null}", delta);

    const empty = try diff(testing.allocator, &old, &old);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "diff handles null operands" {
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();
    try vars.set("only", "\"v\"", false);

    const cleared = try diff(testing.allocator, &vars, null);
    defer testing.allocator.free(cleared);
    try testing.expectEqualStrings("{\"only\":null}", cleared);

    const populated = try diff(testing.allocator, null, &vars);
    defer testing.allocator.free(populated);
    try testing.expectEqualStrings("{\"only\":\"v\"}", populated);
}

test "snapshot is empty before any set and after the last key is removed" {
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();

    const before = try vars.snapshot(testing.allocator);
    defer testing.allocator.free(before);
    try testing.expectEqualStrings("", before);

    try vars.set("a", "1", false);
    try vars.set("b", "2", false);
    const both = try vars.snapshot(testing.allocator);
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("{\"a\":1,\"b\":2}", both);

    try vars.set("a", null, false);
    const remaining = try vars.snapshot(testing.allocator);
    defer testing.allocator.free(remaining);
    try testing.expectEqualStrings("{\"b\":2}", remaining);
}

test "removing an unset key still emits null in changes" {
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();

    try vars.set("a", "1", false);
    try vars.set("a", null, false);
    const delta = (try vars.changes(testing.allocator)).?;
    defer testing.allocator.free(delta);
    try testing.expectEqualStrings("{\"a\":null}", delta);
}

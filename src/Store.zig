//! Session-scoped key-value store of JSON values, optionally persisted to
//! `<session_dir>/<session_id>/store.json`.

const std = @import("std");
const Journal = @import("Journal.zig");
const lua = @import("lua.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = lua.c;

const Store = @This();

pub const max_key_bytes: usize = 256;
pub const file_name = "store.json";
const temp_file_name = "store.json.tmp";

pub const SetError = error{
    QuotaExceeded,
    OutOfMemory,
    PersistFailed,
};

pub const lua_functions = .{
    .{ "get", luaGet },
    .{ "set", luaSet },
    .{ "delete", luaDelete },
    .{ "keys", luaKeys },
    .{ "clear", luaClear },
};

gpa: Allocator,
io: Io,
mutex: Io.Mutex = .init,
entries: std.StringHashMapUnmanaged([]u8) = .empty,
used_bytes: usize = 0,
max_bytes: usize,
session_dir: ?Io.Dir = null,
session_id: []u8 = &.{},

/// Initializes a store with `max_bytes` total key+value JSON capacity.
/// When `session_dir` and `session_id` are provided, loads any existing
/// `<session_dir>/<session_id>/store.json` file.
pub fn init(
    gpa: Allocator,
    io: Io,
    max_bytes: usize,
    session_dir: ?Io.Dir,
    session_id: []const u8,
) Allocator.Error!Store {
    const owned_id: []u8 = if (session_dir != null and session_id.len > 0)
        try gpa.dupe(u8, session_id)
    else
        &.{};
    var self: Store = .{
        .gpa = gpa,
        .io = io,
        .max_bytes = max_bytes,
        .session_dir = if (owned_id.len > 0) session_dir else null,
        .session_id = owned_id,
    };
    errdefer self.deinit();
    if (self.session_dir != null) {
        self.loadExisting() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => self.clearInMemory(),
        };
    }
    return self;
}

pub fn deinit(self: *Store) void {
    self.clearInMemory();
    self.entries.deinit(self.gpa);
    if (self.session_id.len > 0) self.gpa.free(self.session_id);
    self.* = undefined;
}

pub fn setMaxBytes(self: *Store, max_bytes: usize) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.max_bytes = max_bytes;
}

pub fn usedBytes(self: *Store) usize {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.used_bytes;
}

/// Returns a copy of the stored canonical JSON for `key`, or `null` if absent.
pub fn get(self: *Store, arena: Allocator, key: []const u8) Allocator.Error!?[]const u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const value = self.entries.get(key) orelse return null;
    return try arena.dupe(u8, value);
}

/// Inserts or replaces `key` with canonical JSON `value_json`, enforcing `max_bytes`.
pub fn set(self: *Store, key: []const u8, value_json: []const u8) SetError!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const existing = self.entries.getEntry(key);
    const old_cost: usize = if (existing) |entry| entry.key_ptr.*.len + entry.value_ptr.*.len else 0;
    const new_cost: usize = key.len + value_json.len;
    const next_used = self.used_bytes - old_cost + new_cost;
    if (next_used > self.max_bytes) return error.QuotaExceeded;

    const dup_value = try self.gpa.dupe(u8, value_json);
    errdefer self.gpa.free(dup_value);

    var old_value: ?[]u8 = null;
    var inserted_key: ?[]u8 = null;
    if (existing) |entry| {
        old_value = entry.value_ptr.*;
        entry.value_ptr.* = dup_value;
    } else {
        const dup_key = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(dup_key);
        try self.entries.putNoClobber(self.gpa, dup_key, dup_value);
        inserted_key = dup_key;
    }
    const prev_used = self.used_bytes;
    self.used_bytes = next_used;

    self.persistLocked() catch {
        // Roll back in-memory mutation so state matches disk on persistence failure.
        if (old_value) |prev| {
            self.entries.getPtr(key).?.* = prev;
        } else if (inserted_key) |added| {
            _ = self.entries.remove(added);
            self.gpa.free(added);
        }
        self.gpa.free(dup_value);
        self.used_bytes = prev_used;
        return error.PersistFailed;
    };

    if (old_value) |prev| self.gpa.free(prev);
}

/// Removes `key`. Returns `true` if `key` existed.
pub fn delete(self: *Store, key: []const u8) SetError!bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const kv = self.entries.fetchRemove(key) orelse return false;
    const cost = kv.key.len + kv.value.len;
    self.used_bytes -= cost;
    self.persistLocked() catch {
        // Restore entry if persistence fails.
        self.entries.putNoClobber(self.gpa, kv.key, kv.value) catch |err| switch (err) {
            error.OutOfMemory => {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
                return error.OutOfMemory;
            },
        };
        self.used_bytes += cost;
        return error.PersistFailed;
    };
    self.gpa.free(kv.key);
    self.gpa.free(kv.value);
    return true;
}

/// Removes every key in the store.
pub fn clear(self: *Store) SetError!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    if (self.entries.count() == 0) return;
    if (self.session_dir != null) {
        self.removeFileLocked() catch return error.PersistFailed;
    }
    self.clearInMemory();
}

/// Returns all keys (optionally filtered by `prefix`) sorted lexicographically.
pub fn keys(self: *Store, arena: Allocator, prefix: ?[]const u8) Allocator.Error![]const []const u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    var out: std.ArrayList([]const u8) = .empty;
    var it = self.entries.keyIterator();
    while (it.next()) |key_ptr| {
        const key = key_ptr.*;
        if (prefix) |want| {
            if (!std.mem.startsWith(u8, key, want)) continue;
        }
        try out.append(arena, try arena.dupe(u8, key));
    }
    std.sort.heap([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return out.items;
}

fn clearInMemory(self: *Store) void {
    var it = self.entries.iterator();
    while (it.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.*);
    }
    self.entries.clearRetainingCapacity();
    self.used_bytes = 0;
}

fn loadExisting(self: *Store) !void {
    const dir = self.session_dir orelse return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.mem.print(&path_buf, "{s}/{s}", .{ self.session_id, file_name });
    const raw = dir.readFileAlloc(self.io, rel, self.gpa, .limited(self.max_bytes *| 2 +| 64 * 1024)) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer self.gpa.free(raw);

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
    const obj = switch (parsed) {
        .object => |map| map,
        else => return error.InvalidStore,
    };

    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (key.len == 0 or key.len > max_key_bytes) return error.InvalidStore;
        const encoded = try std.json.Stringify.valueAlloc(arena, entry.value_ptr.*, .{});
        const cost = key.len + encoded.len;
        if (self.used_bytes + cost > self.max_bytes) continue;
        const dup_key = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(dup_key);
        const dup_val = try self.gpa.dupe(u8, encoded);
        errdefer self.gpa.free(dup_val);
        try self.entries.putNoClobber(self.gpa, dup_key, dup_val);
        self.used_bytes += cost;
    }
}

fn persistLocked(self: *Store) !void {
    const dir = self.session_dir orelse return;
    if (self.entries.count() == 0) {
        try self.removeFileLocked();
        return;
    }
    _ = try dir.createDirPathStatus(self.io, self.session_id, Journal.private_dir);

    var key_list: std.ArrayList([]const u8) = .empty;
    defer key_list.deinit(self.gpa);
    try key_list.ensureTotalCapacity(self.gpa, self.entries.count());
    var it = self.entries.keyIterator();
    while (it.next()) |key_ptr| key_list.appendAssumeCapacity(key_ptr.*);
    std.sort.heap([]const u8, key_list.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var buf: Io.Writer.Allocating = .init(self.gpa);
    defer buf.deinit();
    const w = &buf.writer;
    try w.writeByte('{');
    for (key_list.items, 0..) |key, idx| {
        if (idx > 0) try w.writeByte(',');
        try std.json.Stringify.encodeJsonString(key, .{}, w);
        try w.writeByte(':');
        try w.writeAll(self.entries.get(key).?);
    }
    try w.writeByte('}');

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    var final_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.mem.print(&tmp_buf, "{s}/{s}", .{ self.session_id, temp_file_name });
    const final_path = try std.mem.print(&final_buf, "{s}/{s}", .{ self.session_id, file_name });

    const file = try dir.createFile(self.io, tmp_path, .{
        .truncate = true,
        .permissions = Journal.private_file,
    });
    var file_closed = false;
    errdefer {
        if (!file_closed) file.close(self.io);
        dir.deleteFile(self.io, tmp_path) catch {}; // ziglint-ignore: Z026
    }
    try file.writeStreamingAll(self.io, buf.written());
    file.close(self.io);
    file_closed = true;
    try dir.rename(tmp_path, dir, final_path, self.io);
}

fn removeFileLocked(self: *Store) !void {
    const dir = self.session_dir orelse return;
    var final_buf: [std.fs.max_path_bytes]u8 = undefined;
    const final_path = try std.mem.print(&final_buf, "{s}/{s}", .{ self.session_id, file_name });
    dir.deleteFile(self.io, final_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Pushes a `jig.store` table (`get`, `set`, `delete`, `keys`, `clear`) bound
/// to `store_slot`. Reading through `store_slot` lets host extensions resolve
/// the active session store even when `jig.store` is installed before `Core`
/// attaches.
pub fn pushTable(state: lua.State, store_slot: *const ?*Store) void {
    c.lua_createtable(state, 0, lua_functions.len);
    inline for (lua_functions) |entry| {
        c.lua_pushlightuserdata(state, @ptrCast(@constCast(store_slot)));
        c.lua_pushcclosure(state, entry[1], 1);
        c.lua_setfield(state, -2, entry[0]);
    }
}

fn storeOf(state: lua.State) *Store {
    const slot: *const ?*Store = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    return slot.* orelse lua.raise(state, "jig.store: session store is not available", .{});
}

fn checkKey(state: lua.State, fn_name: []const u8) []const u8 {
    if (c.lua_type(state, 1) != c.LUA_TSTRING) {
        lua.raise(state, "jig.store.{s}: key must be a non-empty string", .{fn_name});
    }
    const key = lua.string(state, 1).?;
    if (key.len == 0 or key.len > max_key_bytes) {
        lua.raise(state, "jig.store.{s}: key must be 1 to {d} bytes", .{ fn_name, max_key_bytes });
    }
    return key;
}

fn luaGet(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const key = checkKey(state, "get");
    const store = storeOf(state);
    const vm = lua.Vm.of(state);

    var scratch: std.heap.ArenaAllocator = .init(vm.allocator());
    const raw = store.get(scratch.allocator(), key) catch {
        scratch.deinit();
        return lua.outOfMemory(state);
    } orelse {
        scratch.deinit();
        c.lua_pushnil(state);
        return 1;
    };

    var value = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), raw, .{}) catch |err| {
        scratch.deinit();
        switch (err) {
            error.OutOfMemory => return lua.outOfMemory(state),
            else => return lua.raise(state, "jig.store.get: stored value is not valid JSON", .{}),
        }
    };
    if (c.lua_checkstack(state, 2) == 0) {
        scratch.deinit();
        return lua.raise(state, "not enough stack space", .{});
    }
    const Push = struct {
        fn run(s: ?lua.State) callconv(.c) c_int {
            const ptr: *const std.json.Value = @ptrCast(@alignCast(c.lua_touserdata(s, 1).?));
            if (ptr.* == .null) lua.pushNull(s.?) else lua.pushJson(s.?, ptr.*);
            return 1;
        }
    };
    c.lua_pushcclosure(state, Push.run, 0);
    c.lua_pushlightuserdata(state, &value);
    const status = c.lua_pcallk(state, 1, 1, 0, 0, null);
    scratch.deinit();
    if (status != c.LUA_OK) return c.lua_error(state);
    return 1;
}

fn luaSet(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const key = checkKey(state, "set");
    const store = storeOf(state);

    if (c.lua_isnoneornil(state, 2)) {
        _ = store.delete(key) catch |err| switch (err) {
            error.OutOfMemory => return lua.outOfMemory(state),
            error.QuotaExceeded => return lua.raise(state, "jig.store.set: store byte limit exceeded", .{}),
            error.PersistFailed => return lua.raise(state, "jig.store.set: failed to persist session store", .{}),
        };
        c.lua_pushboolean(state, 1);
        return 1;
    }

    const vm = lua.Vm.of(state);
    var out: Io.Writer.Allocating = .init(vm.allocator());
    var encoder: lua.Encoder = .init(&out.writer);
    encoder.write(state, 2) catch |err| {
        out.deinit();
        switch (err) {
            error.WriteFailed => return lua.outOfMemory(state),
            error.Unsupported => return lua.raise(state, "jig.store.set: {s}", .{encoder.problem}),
        }
    };
    const set_result = store.set(key, out.written());
    out.deinit();
    set_result catch |err| switch (err) {
        error.QuotaExceeded => return lua.raise(state, "jig.store.set: store byte limit exceeded", .{}),
        error.OutOfMemory => return lua.outOfMemory(state),
        error.PersistFailed => return lua.raise(state, "jig.store.set: failed to persist session store", .{}),
    };
    c.lua_pushboolean(state, 1);
    return 1;
}

fn luaDelete(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const key = checkKey(state, "delete");
    const store = storeOf(state);
    const removed = store.delete(key) catch |err| switch (err) {
        error.OutOfMemory => return lua.outOfMemory(state),
        error.QuotaExceeded => return lua.raise(state, "jig.store.delete: store byte limit exceeded", .{}),
        error.PersistFailed => return lua.raise(state, "jig.store.delete: failed to persist session store", .{}),
    };
    c.lua_pushboolean(state, @intFromBool(removed));
    return 1;
}

fn luaKeys(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const prefix: ?[]const u8 = if (c.lua_isnoneornil(state, 1))
        null
    else if (c.lua_type(state, 1) == c.LUA_TSTRING)
        lua.string(state, 1).?
    else
        lua.raise(state, "jig.store.keys: prefix must be a string or nil", .{});
    const store = storeOf(state);
    const vm = lua.Vm.of(state);

    var scratch: std.heap.ArenaAllocator = .init(vm.allocator());
    const found = store.keys(scratch.allocator(), prefix) catch {
        scratch.deinit();
        return lua.outOfMemory(state);
    };
    if (c.lua_checkstack(state, 3) == 0) {
        scratch.deinit();
        return lua.raise(state, "not enough stack space", .{});
    }
    const Push = struct {
        const Self = @This();
        items: []const []const u8,
        fn run(s: ?lua.State) callconv(.c) c_int {
            const payload: *const Self = @ptrCast(@alignCast(c.lua_touserdata(s, 1).?));
            c.lua_createtable(s.?, @intCast(payload.items.len), 0);
            for (payload.items, 1..) |item, idx| {
                lua.pushString(s.?, item);
                c.lua_rawseti(s.?, -2, @intCast(idx));
            }
            return 1;
        }
    };
    var payload: Push = .{ .items = found };
    c.lua_pushcclosure(state, Push.run, 0);
    c.lua_pushlightuserdata(state, &payload);
    const status = c.lua_pcallk(state, 1, 1, 0, 0, null);
    scratch.deinit();
    if (status != c.LUA_OK) return c.lua_error(state);
    return 1;
}

fn luaClear(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const store = storeOf(state);
    store.clear() catch |err| switch (err) {
        error.OutOfMemory => return lua.outOfMemory(state),
        error.QuotaExceeded => return lua.raise(state, "jig.store.clear: store byte limit exceeded", .{}),
        error.PersistFailed => return lua.raise(state, "jig.store.clear: failed to persist session store", .{}),
    };
    return 0;
}

const testing = std.testing;
const TempDir = @import("testing.zig").TempDir;

test "Store enforces byte quota, sorts keys, and persists atomically across reload" {
    var tmp: TempDir = try .init();
    defer tmp.cleanup();

    var store: Store = try .init(testing.allocator, testing.io, 128, tmp.dir, "sess-1");
    defer store.deinit();

    try store.set("b/two", "2");
    try store.set("a/one", "{\"x\":1}");
    try store.set("a/two", "\"hello\"");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("{\"x\":1}", (try store.get(arena, "a/one")).?);
    try testing.expectEqual(@as(?[]const u8, null), try store.get(arena, "missing"));

    const all_keys = try store.keys(arena, null);
    try testing.expectEqual(@as(usize, 3), all_keys.len);
    try testing.expectEqualStrings("a/one", all_keys[0]);
    try testing.expectEqualStrings("a/two", all_keys[1]);
    try testing.expectEqualStrings("b/two", all_keys[2]);

    const a_keys = try store.keys(arena, "a/");
    try testing.expectEqual(@as(usize, 2), a_keys.len);

    // Overwriting frees old byte count before checking quota; oversized write fails without mutating.
    var big: [142]u8 = undefined;
    big[0] = '"';
    @memset(big[1..141], 'x');
    big[141] = '"';
    try testing.expectError(error.QuotaExceeded, store.set("huge", &big));
    try testing.expectEqual(@as(?[]const u8, null), try store.get(arena, "huge"));

    // Reloading from disk recovers all persisted entries.
    var reloaded: Store = try .init(testing.allocator, testing.io, 128, tmp.dir, "sess-1");
    defer reloaded.deinit();
    try testing.expectEqualStrings("{\"x\":1}", (try reloaded.get(arena, "a/one")).?);
    try testing.expectEqualStrings("\"hello\"", (try reloaded.get(arena, "a/two")).?);
    try testing.expectEqualStrings("2", (try reloaded.get(arena, "b/two")).?);

    try testing.expect(try reloaded.delete("a/two"));
    try testing.expect(!try reloaded.delete("a/two"));
    try reloaded.clear();
    try testing.expectEqual(@as(usize, 0), reloaded.usedBytes());
    try testing.expectEqual(@as(usize, 0), (try reloaded.keys(arena, null)).len);
}

test "Store handles concurrent readers and writers safely under TSan" {
    var store: Store = try .init(testing.allocator, testing.io, 64 * 1024, null, "");
    defer store.deinit();

    const Worker = struct {
        fn run(s: *Store, id: usize) void {
            var key_buf: [32]u8 = undefined;
            var val_buf: [32]u8 = undefined;
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            for (0..40) |step| {
                const key = std.mem.print(&key_buf, "k/{d}/{d}", .{ id, step % 8 }) catch unreachable;
                const val = std.mem.print(&val_buf, "{d}", .{step}) catch unreachable;
                s.set(key, val) catch unreachable;
                _ = s.get(arena_state.allocator(), key) catch unreachable;
                _ = s.keys(arena_state.allocator(), "k/") catch unreachable;
                _ = arena_state.reset(.retain_capacity);
            }
        }
    };
    var group: Io.Group = .init;
    for (0..4) |id| {
        group.async(testing.io, Worker.run, .{ &store, id });
    }
    group.await(testing.io) catch unreachable;
    try testing.expect(store.usedBytes() > 0);
}

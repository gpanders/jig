//! Session-scoped key-value store of JSON values, optionally persisted to
//! `<session_dir>/<session_id>/store.json`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const TempDir = @import("../testing.zig").TempDir;
const Journal = @import("Journal.zig");

const Store = @This();

const log = std.log.scoped(.store);

pub const max_key_bytes: usize = 256;
pub const file_name = "store.json";

pub const SetError = error{
    /// The store file exists but could not be read.
    Unreadable,
    QuotaExceeded,
    OutOfMemory,
    PersistFailed,
};

gpa: Allocator,
io: Io,
state: Locked(State),
session_dir: ?Io.Dir = null,
session_id: []u8 = &.{},

const State = struct {
    entries: std.StringHashMapUnmanaged([]u8) = .empty,
    used_bytes: usize = 0,
    max_bytes: usize,
    /// The store file exists but could not be read, so it must not be replaced.
    unreadable: bool = false,
};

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
        .state = .init(.{ .max_bytes = max_bytes }),
        .session_dir = if (owned_id.len > 0) session_dir else null,
        .session_id = owned_id,
    };
    errdefer self.deinit();
    if (self.session_dir != null) {
        self.loadExisting(&self.state.inner) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("cannot read {s}/{s}: {t}", .{ self.session_id, file_name, err });
                self.clearInMemory(&self.state.inner);
                self.state.inner.unreadable = true;
            },
        };
    }
    return self;
}

pub fn deinit(self: *Store) void {
    self.clearInMemory(&self.state.inner);
    self.state.inner.entries.deinit(self.gpa);
    if (self.session_id.len > 0) self.gpa.free(self.session_id);
    self.* = undefined;
}

pub fn setMaxBytes(self: *Store, max_bytes: usize) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.max_bytes = max_bytes;
}

pub fn usedBytes(self: *Store) usize {
    return self.state.load(self.io).used_bytes;
}

/// Returns a copy of the stored canonical JSON for `key`, or `null` if absent.
pub fn get(self: *Store, arena: Allocator, key: []const u8) Allocator.Error!?[]const u8 {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const value = guard.value.entries.get(key) orelse return null;
    return try arena.dupe(u8, value);
}

/// Inserts or replaces `key` with canonical JSON `value_json`. Fails when the
/// store grows above `max_bytes`.
pub fn set(self: *Store, key: []const u8, value_json: []const u8) SetError!void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    if (state.unreadable) return error.Unreadable;

    const existing = state.entries.getEntry(key);
    const old_cost: usize = if (existing) |entry| entry.key_ptr.*.len + entry.value_ptr.*.len else 0;
    const new_cost: usize = key.len + value_json.len;
    const next_used = state.used_bytes - old_cost + new_cost;
    if (next_used > state.max_bytes and next_used > state.used_bytes) return error.QuotaExceeded;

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
        try state.entries.putNoClobber(self.gpa, dup_key, dup_value);
        inserted_key = dup_key;
    }
    const prev_used = state.used_bytes;
    state.used_bytes = next_used;

    self.persistLocked(state) catch {
        if (old_value) |prev| {
            state.entries.getPtr(key).?.* = prev;
        } else if (inserted_key) |added| {
            _ = state.entries.remove(added);
            self.gpa.free(added);
        }
        state.used_bytes = prev_used;
        return error.PersistFailed;
    };

    if (old_value) |prev| self.gpa.free(prev);
}

/// Removes `key`. Returns `true` if `key` existed.
pub fn delete(self: *Store, key: []const u8) SetError!bool {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;

    if (state.unreadable) return error.Unreadable;
    const kv = state.entries.fetchRemove(key) orelse return false;
    const cost = kv.key.len + kv.value.len;
    state.used_bytes -= cost;
    self.persistLocked(state) catch {
        state.entries.putNoClobber(self.gpa, kv.key, kv.value) catch |err| switch (err) {
            error.OutOfMemory => {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
                return error.OutOfMemory;
            },
        };
        state.used_bytes += cost;
        return error.PersistFailed;
    };
    self.gpa.free(kv.key);
    self.gpa.free(kv.value);
    return true;
}

/// Removes every key in the store, and a store file that could not be read.
pub fn clear(self: *Store) SetError!void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;

    if (state.entries.count() == 0 and !state.unreadable) return;
    if (self.session_dir != null) {
        self.removeFileLocked() catch return error.PersistFailed;
    }
    state.unreadable = false;
    self.clearInMemory(state);
}

/// Returns all keys (optionally filtered by `prefix`) sorted lexicographically.
pub fn keys(self: *Store, arena: Allocator, prefix: ?[]const u8) Allocator.Error![]const []const u8 {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);

    var out: std.ArrayList([]const u8) = .empty;
    var it = guard.value.entries.keyIterator();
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

fn clearInMemory(self: *Store, state: *State) void {
    var it = state.entries.iterator();
    while (it.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.*);
    }
    state.entries.clearRetainingCapacity();
    state.used_bytes = 0;
}

fn loadExisting(self: *Store, state: *State) !void {
    const dir = self.session_dir orelse return;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const rel = try std.mem.print(&path_buf, "{s}/{s}", .{ self.session_id, file_name });
    const raw = dir.readFileAlloc(self.io, rel, self.gpa, .unlimited) catch |err| {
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
        const dup_key = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(dup_key);
        const dup_val = try self.gpa.dupe(u8, encoded);
        errdefer self.gpa.free(dup_val);
        try state.entries.putNoClobber(self.gpa, dup_key, dup_val);
        state.used_bytes += cost;
    }
}

fn persistLocked(self: *Store, state: *const State) !void {
    const dir = self.session_dir orelse return;
    if (state.entries.count() == 0) {
        try self.removeFileLocked();
        return;
    }
    _ = try dir.createDirPathStatus(self.io, self.session_id, Journal.private_dir);

    var key_list: std.ArrayList([]const u8) = .empty;
    defer key_list.deinit(self.gpa);
    try key_list.ensureTotalCapacity(self.gpa, state.entries.count());
    var it = state.entries.keyIterator();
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
        try w.writeAll(state.entries.get(key).?);
    }
    try w.writeByte('}');

    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "{s}/{s}", .{ self.session_id, file_name });
    var file = try dir.createFileAtomic(self.io, path, .{ .permissions = Journal.private_file, .replace = true });
    defer file.deinit(self.io);
    try file.file.writeStreamingAll(self.io, buf.written());
    try file.file.sync(self.io);
    try file.replace(self.io);
}

fn removeFileLocked(self: *Store) !void {
    const dir = self.session_dir orelse return;
    var final_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const final_path = try std.mem.print(&final_buf, "{s}/{s}", .{ self.session_id, file_name });
    dir.deleteFile(self.io, final_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

const testing = std.testing;

test "Store enforces byte quota, sorts keys, and persists atomically across reload" {
    var tmp: TempDir = try .init(testing.io);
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

test "a set that fails to persist keeps the previous values and frees the new one" {
    var tmp: TempDir = try .init(testing.io);
    defer tmp.cleanup();
    var store: Store = try .init(testing.allocator, testing.io, 128, tmp.dir, "sess-1");
    defer store.deinit();
    try store.set("kept", "1");
    try tmp.dir.deleteTree(testing.io, "sess-1");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sess-1", .data = "" });

    try testing.expectError(error.PersistFailed, store.set("kept", "2"));
    try testing.expectError(error.PersistFailed, store.set("added", "3"));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("1", (try store.get(arena, "kept")).?);
    try testing.expectEqual(null, try store.get(arena, "added"));
    try testing.expectEqual(5, store.usedBytes());
}

test "a store file that cannot be read is kept until the store is cleared" {
    var tmp: TempDir = try .init(testing.io);
    defer tmp.cleanup();
    const path = "sess-1/" ++ file_name;
    try tmp.dir.createDirPath(testing.io, "sess-1");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "{\"kept\":1" });
    var store: Store = try .init(testing.allocator, testing.io, 128, tmp.dir, "sess-1");
    defer store.deinit();

    try testing.expectError(error.Unreadable, store.set("new", "2"));
    try testing.expectError(error.Unreadable, store.delete("kept"));
    const kept = try tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .unlimited);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("{\"kept\":1", kept);

    try store.clear();
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, path, .{}));
    try store.set("new", "2");
}

test "a store above a lowered byte limit keeps its values and accepts only smaller ones" {
    var tmp: TempDir = try .init(testing.io);
    defer tmp.cleanup();
    {
        var store: Store = try .init(testing.allocator, testing.io, 128, tmp.dir, "sess-1");
        defer store.deinit();
        try store.set("a", "\"0123456789\"");
        try store.set("b", "\"0123456789\"");
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store: Store = try .init(testing.allocator, testing.io, 16, tmp.dir, "sess-1");
    defer store.deinit();
    try testing.expectEqualStrings("\"0123456789\"", (try store.get(arena, "a")).?);
    try testing.expectEqualStrings("\"0123456789\"", (try store.get(arena, "b")).?);
    try testing.expectError(error.QuotaExceeded, store.set("c", "1"));
    try testing.expectError(error.QuotaExceeded, store.set("a", "\"0123456789a\""));
    try store.set("a", "\"01234\"");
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

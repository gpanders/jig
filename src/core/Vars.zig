//! Named JSON values that extensions publish for UIs. Thread-safe.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Vars = @This();

gpa: Allocator,
io: std.Io,
lock: std.Io.Mutex = .init,
/// JSON text by name.
values: std.array_hash_map.String([]const u8) = .empty,
/// Names set since the last `changes`.
changed_names: std.array_hash_map.String(void) = .empty,
/// Called when a value is set while no change is pending, so one
/// notification covers every change before the next `changes`.
changed: ?Changed = null,

pub const Changed = struct {
    ctx: *anyopaque,
    notify: *const fn (ctx: *anyopaque) void,
};

pub fn init(gpa: Allocator, io: std.Io) Vars {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(self: *Vars) void {
    var entries = self.values.iterator();
    while (entries.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.*);
    }
    self.values.deinit(self.gpa);
    for (self.changed_names.keys()) |name| self.gpa.free(name);
    self.changed_names.deinit(self.gpa);
    self.* = undefined;
}

/// Sets `name` to the JSON text `json`. Null removes it.
pub fn set(self: *Vars, name: []const u8, json: ?[]const u8) Allocator.Error!void {
    const gpa = self.gpa;
    const first = first: {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const first = self.changed_names.count() == 0;
        if (!self.changed_names.contains(name)) {
            const copy = try gpa.dupe(u8, name);
            errdefer gpa.free(copy);
            try self.changed_names.put(gpa, copy, {});
        }
        if (json) |text| {
            const value = try gpa.dupe(u8, text);
            errdefer gpa.free(value);
            const entry = try self.values.getOrPut(gpa, name);
            if (entry.found_existing) {
                gpa.free(entry.value_ptr.*);
            } else {
                entry.key_ptr.* = gpa.dupe(u8, name) catch |err| {
                    self.values.swapRemoveAt(entry.index);
                    return err;
                };
            }
            entry.value_ptr.* = value;
        } else if (self.values.fetchOrderedRemove(name)) |removed| {
            gpa.free(removed.key);
            gpa.free(removed.value);
        }
        break :first first;
    };
    if (first) if (self.changed) |changed| changed.notify(changed.ctx);
}

/// A JSON object of the values set since the last call, in `gpa`, with
/// null for a removed one. Null when none was set.
pub fn changes(self: *Vars, gpa: Allocator) Allocator.Error!?[]u8 {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    if (self.changed_names.count() == 0) return null;
    const text = try self.write(gpa, self.changed_names.keys());
    for (self.changed_names.keys()) |name| self.gpa.free(name);
    self.changed_names.clearRetainingCapacity();
    return text;
}

/// A JSON object of every value, in `gpa`. Empty when there are none.
pub fn snapshot(self: *Vars, gpa: Allocator) Allocator.Error![]u8 {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    if (self.values.count() == 0) return gpa.alloc(u8, 0);
    return self.write(gpa, self.values.keys());
}

/// A JSON object holding every value in `next` plus `null` for each key
/// present in `previous` and absent from `next`. Empty when both are empty.
pub fn diff(gpa: Allocator, previous: ?*Vars, next: ?*Vars) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    var count: usize = 0;

    if (next) |cur| {
        cur.lock.lockUncancelable(cur.io);
        defer cur.lock.unlock(cur.io);
        var entries = cur.values.iterator();
        while (entries.next()) |entry| {
            if (count == 0) json.beginObject() catch return error.OutOfMemory;
            count += 1;
            json.objectField(entry.key_ptr.*) catch return error.OutOfMemory;
            json.beginWriteRaw() catch return error.OutOfMemory;
            out.writer.writeAll(entry.value_ptr.*) catch return error.OutOfMemory;
            json.endWriteRaw();
        }
    }
    if (previous) |old| {
        old.lock.lockUncancelable(old.io);
        defer old.lock.unlock(old.io);
        for (old.values.keys()) |name| {
            const kept = if (next) |cur| blk: {
                cur.lock.lockUncancelable(cur.io);
                defer cur.lock.unlock(cur.io);
                break :blk cur.values.contains(name);
            } else false;
            if (kept) continue;
            if (count == 0) json.beginObject() catch return error.OutOfMemory;
            count += 1;
            json.objectField(name) catch return error.OutOfMemory;
            json.write(null) catch return error.OutOfMemory;
        }
    }
    if (count == 0) return gpa.alloc(u8, 0);
    json.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(self: *const Vars, gpa: Allocator, names: []const []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    json.beginObject() catch return error.OutOfMemory;
    for (names) |name| {
        json.objectField(name) catch return error.OutOfMemory;
        if (self.values.get(name)) |text| {
            json.beginWriteRaw() catch return error.OutOfMemory;
            out.writer.writeAll(text) catch return error.OutOfMemory;
            json.endWriteRaw();
        } else {
            json.write(null) catch return error.OutOfMemory;
        }
    }
    json.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const testing = std.testing;

test "changes holds each value set since the last call and null for a removed one" {
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();
    try testing.expectEqual(null, try vars.changes(testing.allocator));

    try vars.set("branch", "\"main\"");
    try vars.set("count", "1");
    try vars.set("count", "2");
    try vars.set("gone", "true");
    try vars.set("gone", null);
    const first = (try vars.changes(testing.allocator)).?;
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("{\"branch\":\"main\",\"count\":2,\"gone\":null}", first);
    try testing.expectEqual(null, try vars.changes(testing.allocator));

    const all = try vars.snapshot(testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqualStrings("{\"branch\":\"main\",\"count\":2}", all);
}

test "diff includes next values and null tombstones for removed keys" {
    var prev: Vars = .init(testing.allocator, testing.io);
    defer prev.deinit();
    var next: Vars = .init(testing.allocator, testing.io);
    defer next.deinit();

    try prev.set("kept", "\"old\"");
    try prev.set("dropped", "1");
    try next.set("kept", "\"new\"");
    try next.set("added", "true");

    const both = try Vars.diff(testing.allocator, &prev, &next);
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("{\"kept\":\"new\",\"added\":true,\"dropped\":null}", both);

    const cleared = try Vars.diff(testing.allocator, &prev, null);
    defer testing.allocator.free(cleared);
    try testing.expectEqualStrings("{\"kept\":null,\"dropped\":null}", cleared);
}

const Counter = struct {
    count: u32 = 0,

    fn notify(ctx: *anyopaque) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.count += 1;
    }
};

test "one notification covers every change until the changes are read" {
    var counter: Counter = .{};
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();
    vars.changed = .{ .ctx = &counter, .notify = Counter.notify };

    try vars.set("a", "1");
    try vars.set("b", "2");
    try testing.expectEqual(1, counter.count);
    testing.allocator.free((try vars.changes(testing.allocator)).?);
    try vars.set("a", null);
    try testing.expectEqual(2, counter.count);
    testing.allocator.free((try vars.changes(testing.allocator)).?);
}

test "a snapshot of no values is empty" {
    var vars: Vars = .init(testing.allocator, testing.io);
    defer vars.deinit();
    try vars.set("a", "1");
    try vars.set("a", null);
    const all = try vars.snapshot(testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqualStrings("", all);
}

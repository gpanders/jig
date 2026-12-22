//! The options that a UI sends when it attaches.

const std = @import("std");

/// The paths of the keys in `options` that `defaults` does not have, such as
/// `cursor.shape`. Only objects in both are compared. Paths listed in `maps`
/// accept arbitrary user keys and validate each entry against the first
/// default entry when present. Invalid JSON has no unknown keys.
pub fn unknown(
    arena: std.mem.Allocator,
    defaults: []const u8,
    options: []const u8,
    maps: []const []const u8,
) error{OutOfMemory}![]const []const u8 {
    const known = try parse(arena, defaults) orelse return &.{};
    const given = try parse(arena, options) orelse return &.{};
    var paths: std.ArrayList([]const u8) = .empty;
    try walk(arena, known, given, "", maps, &paths, 0);
    return paths.items;
}

const walk_depth_max: u8 = 32;

fn parse(arena: std.mem.Allocator, json: []const u8) error{OutOfMemory}!?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn isMap(maps: []const []const u8, path: []const u8) bool {
    for (maps) |entry| {
        if (std.mem.eql(u8, entry, path)) return true;
    }
    return false;
}

fn walk(
    arena: std.mem.Allocator,
    known: std.json.Value,
    given: std.json.Value,
    path: []const u8,
    maps: []const []const u8,
    paths: *std.ArrayList([]const u8),
    depth: u8,
) error{OutOfMemory}!void {
    if (depth >= walk_depth_max) return;
    if (known != .object or given != .object or (path.len > 0 and known.object.count() == 0)) return;
    if (path.len > 0 and isMap(maps, path)) {
        var sample_iter = known.object.iterator();
        const sample = if (sample_iter.next()) |first| first.value_ptr.* else return;
        var entries = given.object.iterator();
        while (entries.next()) |entry| {
            const at = try arena.print("{s}.{s}", .{ path, entry.key_ptr.* });
            try walk(arena, sample, entry.value_ptr.*, at, maps, paths, depth + 1);
        }
        return;
    }
    var fields = given.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        const at = if (path.len == 0)
            key
        else
            try arena.print("{s}.{s}", .{ path, key });
        if (known.object.get(key)) |inner| {
            try walk(arena, inner, field.value_ptr.*, at, maps, paths, depth + 1);
        } else {
            try paths.append(arena, at);
        }
    }
}

const testing = std.testing;

test "the unknown keys of options are the paths that the defaults lack, in objects only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const defaults =
        \\{"cursor":{"blink":true},"marks":{"done":["x",{"role":"added"}]},"modes":{"transcript":{"exclusive":true}}}
    ;
    const given =
        \\{"cursor":{"blink":false,"shape":1},"marks":{"done":["+",{"bold":true}]},
        \\"color":{"a":1},"modes":{"resize":{"exclusive":true,"typo":1}}}
    ;
    const paths = try unknown(arena, defaults, given, &.{"modes"});
    try testing.expectEqual(3, paths.len);
    try testing.expectEqualStrings("cursor.shape", paths[0]);
    try testing.expectEqualStrings("color", paths[1]);
    try testing.expectEqualStrings("modes.resize.typo", paths[2]);
    try testing.expectEqual(0, (try unknown(arena, defaults, "[", &.{})).len);
}

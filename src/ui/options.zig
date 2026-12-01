//! The options that a UI sends when it attaches.

const std = @import("std");

/// The paths of the keys in `options` that `defaults` does not have, such as
/// `cursor.shape`. Only objects in both are compared. Invalid JSON has no
/// unknown keys.
pub fn unknown(
    arena: std.mem.Allocator,
    defaults: []const u8,
    options: []const u8,
) error{OutOfMemory}![]const []const u8 {
    const known = try parse(arena, defaults) orelse return &.{};
    const given = try parse(arena, options) orelse return &.{};
    var paths: std.ArrayList([]const u8) = .empty;
    try walk(arena, known, given, "", &paths);
    return paths.items;
}

fn parse(arena: std.mem.Allocator, json: []const u8) error{OutOfMemory}!?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn walk(
    arena: std.mem.Allocator,
    known: std.json.Value,
    given: std.json.Value,
    path: []const u8,
    paths: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    if (known != .object or given != .object or (path.len > 0 and known.object.count() == 0)) return;
    var fields = given.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        const at = if (path.len == 0)
            key
        else
            try arena.print("{s}.{s}", .{ path, key });
        if (known.object.get(key)) |inner| {
            try walk(arena, inner, field.value_ptr.*, at, paths);
        } else {
            try paths.append(arena, at);
        }
    }
}

const testing = std.testing;

test "the unknown keys of options are the paths that the defaults lack, in objects only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const defaults =
        \\{"cursor":{"blink":true},"marks":{"done":["x",{"role":"added"}]}}
    ;
    const paths = try unknown(arena, defaults,
        \\{"cursor":{"blink":false,"shape":1},"marks":{"done":["+",{"bold":true}]},"color":{"a":1}}
    );
    try testing.expectEqual(2, paths.len);
    try testing.expectEqualStrings("cursor.shape", paths[0]);
    try testing.expectEqualStrings("color", paths[1]);
    try testing.expectEqual(0, (try unknown(arena, defaults, "[")).len);
}

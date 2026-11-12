//! The models jig knows, as plain data.

const std = @import("std");
const Usage = @import("provider.zig").Usage;

/// How much the model reasons before it answers.
pub const Level = enum { off, low, medium, high, max };

/// The level a session starts with when the user picks none.
pub const default_level: Level = .medium;

/// Prices in USD per million tokens.
pub const Cost = struct {
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
};

pub const Entry = struct {
    /// The short name that a user types and a UI shows.
    name: []const u8,
    /// The name the provider knows the model by.
    id: []const u8,
    /// The name of the provider that serves the model.
    provider: []const u8,
    /// What the provider calls each level. Null for a level the model does
    /// not support.
    levels: std.EnumArray(Level, ?[]const u8) = .initFill(null),
    /// In tokens. Zero when unknown.
    context_window: u32 = 0,
    /// The most tokens one reply may hold.
    max_output: u32,
    /// Null when the price is unknown.
    cost: ?Cost = null,
};

/// Where in `list` the entry with this short name is.
pub fn indexOf(list: []const Entry, name: []const u8) ?usize {
    for (list, 0..) |entry, at| {
        if (std.mem.eql(u8, entry.name, name)) {
            return at;
        }
    }
    return null;
}

/// The level nearest to `level` that the model supports: `level` itself, else
/// the next higher one, else the next lower one. `off` for a model without
/// reasoning.
pub fn clamp(entry: *const Entry, level: Level) Level {
    const all = std.enums.values(Level);
    const start = @backingInt(level);
    for (all[start..]) |candidate| {
        if (entry.levels.get(candidate) != null) {
            return candidate;
        }
    }
    var index: usize = start;
    while (index > 0) {
        index -= 1;
        if (entry.levels.get(all[index]) != null) {
            return all[index];
        }
    }
    return .off;
}

/// Whether the model can reason at all.
pub fn reasons(entry: *const Entry) bool {
    for (std.enums.values(Level)) |level| {
        if (level != .off and entry.levels.get(level) != null) {
            return true;
        }
    }
    return false;
}

/// The next level after `level` that the model supports, and the first one
/// after the last. `level` itself when the model supports no other.
pub fn nextLevel(entry: *const Entry, level: Level) Level {
    const all = std.enums.values(Level);
    for (1..all.len) |step| {
        const candidate = all[(@backingInt(level) + step) % all.len];
        if (entry.levels.get(candidate) != null) {
            return candidate;
        }
    }
    return level;
}

/// What `usage` costs at these prices, in USD.
pub fn cost(prices: Cost, usage: Usage) f64 {
    const per_million = 1_000_000.0;
    return (prices.input * @as(f64, @floatFromInt(usage.input)) +
        prices.output * @as(f64, @floatFromInt(usage.output)) +
        prices.cache_read * @as(f64, @floatFromInt(usage.cache_read)) +
        prices.cache_write * @as(f64, @floatFromInt(usage.cache_write))) / per_million;
}

const testing = std.testing;

test "a model is found by its short name, not by its provider id" {
    const list = [_]Entry{
        .{ .name = "a", .id = "provider/a", .provider = "p", .max_output = 0 },
        .{ .name = "b", .id = "provider/b", .provider = "p", .max_output = 0 },
    };
    try testing.expectEqual(1, indexOf(&list, "b").?);
    try testing.expectEqual(null, indexOf(&list, "provider/b"));
    try testing.expectEqual(null, indexOf(&list, ""));
}

test "the cost is each token count at its price per million" {
    const prices: Cost = .{ .input = 2, .output = 10, .cache_read = 1, .cache_write = 4 };
    try testing.expectEqual(@as(f64, 0), cost(prices, .{}));
    try testing.expectApproxEqAbs(@as(f64, 2), cost(prices, .{ .input = 1_000_000 }), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 3.7), cost(prices, .{ .input = 1_000_000, .output = 100_000, .cache_read = 500_000, .cache_write = 50_000 }), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.000012), cost(prices, .{ .cache_read = 12 }), 1e-12);
}

test "a level the model lacks becomes the next higher one, else the next lower one" {
    const entry: Entry = .{
        .name = "m",
        .id = "m",
        .provider = "fake",
        .levels = .init(.{ .off = "none", .low = null, .medium = "mid", .high = null, .max = null }),
        .max_output = 0,
    };
    try testing.expectEqual(Level.off, clamp(&entry, .off));
    try testing.expectEqual(Level.medium, clamp(&entry, .low));
    try testing.expectEqual(Level.medium, clamp(&entry, .medium));
    try testing.expectEqual(Level.medium, clamp(&entry, .high));
    try testing.expectEqual(Level.medium, clamp(&entry, .max));
}

test "a model without reasoning is always off" {
    const entry: Entry = .{ .name = "m", .id = "m", .provider = "fake", .max_output = 0 };
    for (std.enums.values(Level)) |level| {
        try testing.expectEqual(Level.off, clamp(&entry, level));
    }
}

test "the next level skips what the model lacks and wraps around" {
    const entry: Entry = .{
        .name = "m",
        .id = "m",
        .provider = "fake",
        .levels = .init(.{ .off = "none", .low = null, .medium = "mid", .high = null, .max = "max" }),
        .max_output = 0,
    };
    try testing.expectEqual(Level.medium, nextLevel(&entry, .off));
    try testing.expectEqual(Level.max, nextLevel(&entry, .medium));
    try testing.expectEqual(Level.off, nextLevel(&entry, .max));
    try testing.expect(reasons(&entry));

    const plain: Entry = .{ .name = "p", .id = "p", .provider = "fake", .max_output = 0 };
    try testing.expectEqual(Level.off, nextLevel(&plain, .off));
    try testing.expect(!reasons(&plain));

    const only_off: Entry = .{ .name = "o", .id = "o", .provider = "fake", .levels = .init(.{ .off = "none", .low = null, .medium = null, .high = null, .max = null }), .max_output = 0 };
    try testing.expect(!reasons(&only_off));
}

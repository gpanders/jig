//! The models jig knows, as plain data.

const std = @import("std");
const Usage = @import("provider.zig").Usage;

/// How much the model reasons before it answers.
pub const Level = enum { off, low, medium, high, max };

/// Prices in USD per million tokens.
pub const Cost = struct {
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
};

/// Who serves a model.
pub const Provider = enum { workers_ai, fake };

pub const Entry = struct {
    /// The short name that a user types and a UI shows.
    name: []const u8,
    /// The name the provider knows the model by.
    id: []const u8,
    provider: Provider,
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

pub const entries = [_]Entry{
    .{
        .name = "deepseek-v4.1-flash",
        .id = "@cf/deepseek-ai/deepseek-v4.1-flash-1017",
        .provider = .workers_ai,
        .levels = .init(.{ .off = "none", .low = "low", .medium = null, .high = "high", .max = "max" }),
        .context_window = 1_048_576,
        // The server default can be too small for a tool call that writes a file.
        .max_output = 16 * 1024,
        .cost = .{ .input = 0.30, .output = 1.20, .cache_read = 0.006 },
    },
    .{ .name = "fake", .id = "fake", .provider = .fake, .max_output = 0 },
};

/// The names of all entries, joined with ", ".
pub const names = blk: {
    var text: []const u8 = "";
    for (entries, 0..) |entry, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ entry.name;
    }
    break :blk text;
};

/// The entry with this short name.
pub fn find(name: []const u8) ?*const Entry {
    for (&entries) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return entry;
        }
    }
    return null;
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

test "a model is found by its short name" {
    const entry = find("deepseek-v4.1-flash").?;
    try testing.expectEqualStrings("@cf/deepseek-ai/deepseek-v4.1-flash-1017", entry.id);
    try testing.expectEqual(Provider.workers_ai, entry.provider);
    try testing.expectEqual(Provider.fake, find("fake").?.provider);
}

test "an unknown name and a provider id find nothing" {
    try testing.expectEqual(null, find("gpt"));
    try testing.expectEqual(null, find("@cf/deepseek-ai/deepseek-v4.1-flash-1017"));
    try testing.expectEqual(null, find(""));
}

test "every name is listed once" {
    try testing.expectEqualStrings("deepseek-v4.1-flash, fake", names);
    for (entries, 0..) |entry, index| {
        for (entries[index + 1 ..]) |other| {
            try testing.expect(!std.mem.eql(u8, entry.name, other.name));
        }
    }
}

test "the cost is each token count at its price per million" {
    const prices: Cost = .{ .input = 2, .output = 10, .cache_read = 1, .cache_write = 4 };
    try testing.expectEqual(@as(f64, 0), cost(prices, .{}));
    try testing.expectApproxEqAbs(@as(f64, 2), cost(prices, .{ .input = 1_000_000 }), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 3.7), cost(prices, .{ .input = 1_000_000, .output = 100_000, .cache_read = 500_000, .cache_write = 50_000 }), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.000012), cost(prices, .{ .cache_read = 12 }), 1e-12);
}

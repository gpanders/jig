const std = @import("std");

/// The tokens one reply was billed for, or the sum over several replies.
pub const Usage = struct {
    /// Prompt tokens that were not read from a cache.
    input: u64 = 0,
    /// Includes reasoning tokens.
    output: u64 = 0,
    /// Prompt tokens read from a cache.
    cache_read: u64 = 0,
    /// Prompt tokens written to a cache.
    cache_write: u64 = 0,

    pub fn total(self: Usage) u64 {
        return self.input + self.output + self.cache_read + self.cache_write;
    }

    /// The share of prompt tokens read from a cache, from 0 to 1. Null when
    /// there are no prompt tokens.
    pub fn cacheHit(self: Usage) ?f64 {
        const prompt = self.input + self.cache_read + self.cache_write;
        if (prompt == 0) return null;
        return @as(f64, @floatFromInt(self.cache_read)) / @as(f64, @floatFromInt(prompt));
    }

    pub fn add(self: *Usage, other: Usage) void {
        self.input += other.input;
        self.output += other.output;
        self.cache_read += other.cache_read;
        self.cache_write += other.cache_write;
    }
};

/// Prices in USD per million tokens.
pub const Cost = struct {
    /// Uncached input price.
    input: f64 = 0,
    /// Output price.
    output: f64 = 0,
    /// Cache read price.
    cache_read: f64 = 0,
    /// Cache write price.
    cache_write: f64 = 0,
};

/// Cumulative session token usage keyed by `provider/name`.
pub const Used = std.json.ArrayHashMap(Usage);

pub fn addUsed(gpa: std.mem.Allocator, used: *Used, name: []const u8, usage: Usage) error{OutOfMemory}!void {
    if (used.map.getPtr(name)) |known| return known.add(usage);
    const key = try gpa.dupe(u8, name);
    errdefer gpa.free(key);
    try used.map.put(gpa, key, usage);
}

pub fn cloneUsed(gpa: std.mem.Allocator, used: Used) error{OutOfMemory}!Used {
    var copy: Used = .{};
    errdefer freeUsed(gpa, &copy);
    try copy.map.ensureTotalCapacity(gpa, used.map.count());
    for (used.map.keys(), used.map.values()) |name, usage| try addUsed(gpa, &copy, name, usage);
    return copy;
}

pub fn freeUsed(gpa: std.mem.Allocator, used: *Used) void {
    for (used.map.keys()) |name| gpa.free(name);
    used.map.deinit(gpa);
}

pub fn totalOf(used: Used) Usage {
    var total: Usage = .{};
    for (used.map.values()) |usage| total.add(usage);
    return total;
}

/// What the use of some models costs.
pub const Spent = struct {
    /// Total cost in USD for priced models.
    usd: f64 = 0,
    /// The models without a price, whose use `usd` leaves out.
    unpriced: u32 = 0,
};

pub fn cost(prices: Cost, usage: Usage) f64 {
    const per_million = 1_000_000.0;
    return (prices.input * @as(f64, @floatFromInt(usage.input)) +
        prices.output * @as(f64, @floatFromInt(usage.output)) +
        prices.cache_read * @as(f64, @floatFromInt(usage.cache_read)) +
        prices.cache_write * @as(f64, @floatFromInt(usage.cache_write))) / per_million;
}

const testing = std.testing;

test "the cost is each token count at its price per million" {
    const prices: Cost = .{ .input = 2, .output = 10, .cache_read = 1, .cache_write = 4 };
    try testing.expectEqual(@as(f64, 0), cost(prices, .{}));
    try testing.expectApproxEqAbs(@as(f64, 2), cost(prices, .{ .input = 1_000_000 }), 1e-9);
    try testing.expectApproxEqAbs(
        @as(f64, 3.7),
        cost(prices, .{ .input = 1_000_000, .output = 100_000, .cache_read = 500_000, .cache_write = 50_000 }),
        1e-9,
    );
    try testing.expectApproxEqAbs(@as(f64, 0.000012), cost(prices, .{ .cache_read = 12 }), 1e-12);
}

test "cacheHit returns the share of prompt tokens read from a cache, or null without prompt tokens" {
    const u: Usage = .{ .input = 500, .output = 50, .cache_read = 400, .cache_write = 100 };
    try testing.expectApproxEqAbs(@as(f64, 0.4), u.cacheHit().?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), (Usage{ .input = 200, .output = 10 }).cacheHit().?, 1e-9);
    try testing.expectEqual(@as(?f64, null), (Usage{ .output = 10 }).cacheHit());
}

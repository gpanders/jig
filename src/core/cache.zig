//! Prompt caching policy and idle cache warming.

const std = @import("std");

const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const models = @import("../providers/models.zig");

pub const Reason = protocol.CacheWarmingInfo.Reason;

/// Outcome of deciding whether to schedule or send a warm ping.
pub const Decision = union(enum) {
    wait: u32,
    stopped: Reason,
    unavailable: Reason,
};

/// Internal idle cache warming bounds.
pub const Settings = struct {
    /// Warm the root session's prompt cache while idle with an attached UI.
    enabled: bool = true,
    /// Stop warming after this many idle seconds since the last real request.
    max_idle_s: u32 = 1800,
    /// Minimum cached prefix tokens before warming starts.
    min_tokens: u32 = 4096,
};

/// Default prompt cache TTL in seconds when a model and provider omit `cache_ttl`.
pub fn defaultTtl(shape: models.Shape) u32 {
    return switch (shape) {
        .gemini => 1200,
        .anthropic_messages, .openai_responses, .chat_completions => 300,
        .openai_transcriptions, .deepgram_listen, .system_one, .gemini_decisions => 0,
    };
}

/// Effective prompt cache TTL in seconds for `model`. Zero disables warming.
pub fn effectiveTtl(model: *const models.Entry) u32 {
    return model.cache_ttl orelse defaultTtl(model.shape);
}

/// Seconds between warm pings derived from `ttl_s`, leaving a safety margin
/// (`min(30s, ttl / 10)`) before expiry. Returns 0 when warming is disabled.
pub fn pingInterval(ttl_s: u32) u32 {
    if (ttl_s == 0) return 0;
    const margin = @min(@as(u32, 30), ttl_s / 10);
    return ttl_s -| margin;
}

/// Minimum valid output token limit for a warm ping on `shape`.
pub fn maxOutput(shape: models.Shape) u32 {
    return switch (shape) {
        .openai_responses => 16,
        .anthropic_messages, .gemini, .chat_completions => 1,
        .openai_transcriptions, .deepgram_listen, .system_one, .gemini_decisions => 0,
    };
}

/// Price per million tokens paid when a cold cache miss occurs.
pub fn missPrice(prices: meter.Cost) f64 {
    return if (prices.cache_write > 0) prices.cache_write else prices.input;
}

/// USD saved by preventing one cold cache miss on `prefix_tokens`.
pub fn coldMissSavings(prices: meter.Cost, prefix_tokens: u64) f64 {
    const miss = missPrice(prices);
    if (!std.math.isFinite(miss) or !std.math.isFinite(prices.cache_read)) return 0;
    if (miss <= prices.cache_read or prices.cache_read < 0 or prefix_tokens == 0) return 0;
    return (miss - prices.cache_read) * @as(f64, @floatFromInt(prefix_tokens)) / 1_000_000.0;
}

/// Estimated USD cost of one warm ping on `prefix_tokens`.
pub fn pingCost(prices: meter.Cost, prefix_tokens: u64, shape: models.Shape) f64 {
    const cost = meter.cost(prices, .{
        .cache_read = prefix_tokens,
        .output = maxOutput(shape),
    });
    if (!std.math.isFinite(cost) or cost < 0) return 0;
    return cost;
}

/// Returns why `model` cannot use idle cache warming, or null when eligible.
pub fn modelIneligibleReason(settings: Settings, model: *const models.Entry) ?Reason {
    if (!settings.enabled or settings.max_idle_s == 0) return .disabled;
    if (pingInterval(effectiveTtl(model)) == 0) return .disabled;
    if (model.shape == .anthropic_messages and (model.anthropic.threads orelse false)) return .threads;
    const prices = model.cost orelse return .no_cost;
    const miss = missPrice(prices);
    if (!std.math.isFinite(miss) or !std.math.isFinite(prices.cache_read) or !std.math.isFinite(prices.output)) {
        return .no_discount;
    }
    if (miss <= prices.cache_read or prices.cache_read < 0 or prices.output < 0) return .no_discount;
    return null;
}

/// Evaluates whether a warm ping at idle age `at_idle_s` is allowed,
/// returning the wait interval or the reason warming stopped or is unavailable.
pub fn evaluateAt(
    settings: Settings,
    model: *const models.Entry,
    prefix_tokens: u64,
    at_idle_s: u64,
    spent_usd: f64,
) Decision {
    if (modelIneligibleReason(settings, model)) |reason| return .{ .unavailable = reason };
    if (prefix_tokens < settings.min_tokens) return .{ .unavailable = .small_prefix };
    if (at_idle_s > settings.max_idle_s) return .{ .stopped = .max_idle };
    const interval = pingInterval(effectiveTtl(model));
    const prices = model.cost orelse return .{ .unavailable = .no_cost };
    const savings = coldMissSavings(prices, prefix_tokens);
    const next_cost = pingCost(prices, prefix_tokens, model.shape);
    if (!std.math.isFinite(savings) or savings <= 0 or !std.math.isFinite(next_cost) or next_cost < 0) {
        return .{ .unavailable = .no_discount };
    }
    if (!std.math.isFinite(spent_usd) or spent_usd < 0 or spent_usd + next_cost > savings) {
        return .{ .stopped = .break_even };
    }
    return .{ .wait = interval };
}

/// Evaluates whether to schedule the next warm ping at `elapsed_idle_s +| interval`,
/// returning the wait interval or the reason warming stopped or is unavailable.
pub fn evaluate(
    settings: Settings,
    model: *const models.Entry,
    prefix_tokens: u64,
    elapsed_idle_s: u64,
    spent_usd: f64,
) Decision {
    const interval = pingInterval(effectiveTtl(model));
    return evaluateAt(settings, model, prefix_tokens, elapsed_idle_s +| interval, spent_usd);
}

/// Whether sending a warm ping right now (at `elapsed_idle_s`) stays within
/// the idle window and break-even budget.
pub fn canSendNow(
    settings: Settings,
    model: *const models.Entry,
    prefix_tokens: u64,
    elapsed_idle_s: u64,
    spent_usd: f64,
) bool {
    return switch (evaluateAt(settings, model, prefix_tokens, elapsed_idle_s, spent_usd)) {
        .wait => true,
        .stopped, .unavailable => false,
    };
}

/// Seconds to wait before the next warm ping, or null when warming should stop.
pub fn nextInterval(
    settings: Settings,
    model: *const models.Entry,
    prefix_tokens: u64,
    elapsed_idle_s: u64,
    spent_usd: f64,
) ?u32 {
    return switch (evaluate(settings, model, prefix_tokens, elapsed_idle_s, spent_usd)) {
        .wait => |interval| interval,
        .stopped, .unavailable => null,
    };
}

/// Whether `usage` from a warm ping indicates the cached prefix is still warm.
pub fn cacheStayedWarm(prefix_tokens: u64, usage: meter.Usage) bool {
    if (prefix_tokens == 0) return false;
    return usage.cache_read *| 2 >= prefix_tokens;
}

const testing = std.testing;

fn testModel(shape: models.Shape, prices: ?meter.Cost) models.Entry {
    return .{
        .name = "m",
        .id = "m",
        .provider = "p",
        .shape = shape,
        .max_output = 4096,
        .cost = prices,
    };
}

test "anthropic warming derives 270s interval from 300s default ttl and caps at max_idle_s" {
    const model = testModel(.anthropic_messages, .{
        .input = 5.0,
        .output = 25.0,
        .cache_read = 0.5,
        .cache_write = 6.25,
    });
    const settings: Settings = .{};
    const prefix: u64 = 100_000;
    var elapsed: u64 = 0;
    var spent: f64 = 0;
    var pings: u32 = 0;
    while (nextInterval(settings, &model, prefix, elapsed, spent)) |wait_s| {
        try testing.expectEqual(@as(u32, 270), wait_s);
        elapsed += wait_s;
        spent += pingCost(model.cost.?, prefix, model.shape);
        pings += 1;
    }
    try testing.expectEqual(@as(u32, 6), pings);
    try testing.expectEqual(@as(u64, 1620), elapsed);
}

test "warming stops at break-even when cache read is 40% of input cost" {
    const model = testModel(.chat_completions, .{
        .input = 0.10,
        .output = 0.30,
        .cache_read = 0.04,
    });
    const settings: Settings = .{};
    const prefix: u64 = 100_000;
    const wait1 = nextInterval(settings, &model, prefix, 0, 0);
    try testing.expectEqual(@as(?u32, 270), wait1);
    const after1 = pingCost(model.cost.?, prefix, model.shape);
    try testing.expectEqual(@as(?u32, null), nextInterval(settings, &model, prefix, 270, after1));
}

test "warming disables when unpriced, undiscounted, too small, disabled, threaded, or cache_ttl is zero" {
    const settings: Settings = .{};
    const unpriced = testModel(.anthropic_messages, null);
    try testing.expectEqual(@as(?u32, null), nextInterval(settings, &unpriced, 50_000, 0, 0));

    const no_discount = testModel(.chat_completions, .{ .input = 0.3, .output = 0.8, .cache_read = 0.3 });
    try testing.expectEqual(@as(?u32, null), nextInterval(settings, &no_discount, 50_000, 0, 0));

    const priced = testModel(.anthropic_messages, .{
        .input = 5,
        .output = 25,
        .cache_read = 0.5,
        .cache_write = 6.25,
    });
    try testing.expectEqual(@as(?u32, null), nextInterval(settings, &priced, 4095, 0, 0));
    try testing.expectEqual(@as(?u32, null), nextInterval(.{ .enabled = false }, &priced, 50_000, 0, 0));

    var threaded = priced;
    threaded.anthropic.threads = true;
    try testing.expectEqual(@as(?u32, null), nextInterval(settings, &threaded, 50_000, 0, 0));

    var no_ttl = priced;
    no_ttl.cache_ttl = 0;
    try testing.expectEqual(@as(?u32, null), nextInterval(settings, &no_ttl, 50_000, 0, 0));

    const free_cache_read = testModel(.anthropic_messages, .{
        .input = 5.0,
        .output = 0.0,
        .cache_read = 0.0,
        .cache_write = 6.25,
    });
    try testing.expectEqual(Decision{ .wait = 270 }, evaluate(settings, &free_cache_read, 50_000, 0, 0));
    try testing.expectEqual(
        Decision{ .stopped = .max_idle },
        evaluate(settings, &free_cache_read, 50_000, std.math.maxInt(u64), 0),
    );
}

test "custom cache_ttl and gemini default ttl derive ping intervals and check cache warmth feedback" {
    var model = testModel(.gemini, .{ .input = 2.0, .output = 12.0, .cache_read = 0.2 });
    const settings: Settings = .{};
    try testing.expectEqual(@as(?u32, 1170), nextInterval(settings, &model, 100_000, 0, 0));
    try testing.expectEqual(@as(?u32, null), nextInterval(settings, &model, 100_000, 1170, 0.02));

    model.cache_ttl = 600;
    try testing.expectEqual(@as(?u32, 570), nextInterval(settings, &model, 100_000, 0, 0));
    try testing.expectEqual(@as(?u32, 570), nextInterval(settings, &model, 100_000, 570, 0.02));
    try testing.expectEqual(@as(?u32, 570), nextInterval(settings, &model, 100_000, 1140, 0.04));
    try testing.expectEqual(@as(?u32, null), nextInterval(settings, &model, 100_000, 1710, 0.06));

    try testing.expect(cacheStayedWarm(100_000, .{ .cache_read = 95_000 }));
    try testing.expect(cacheStayedWarm(100_000, .{ .cache_read = 50_000 }));
    try testing.expect(!cacheStayedWarm(100_000, .{ .cache_read = 49_999 }));
    try testing.expect(!cacheStayedWarm(100_000, .{ .input = 100_000, .cache_read = 0 }));
}

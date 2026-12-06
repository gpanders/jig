//! The models built into jig, as plain data.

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

    pub fn add(self: *Usage, other: Usage) void {
        self.input += other.input;
        self.output += other.output;
        self.cache_read += other.cache_read;
        self.cache_write += other.cache_write;
    }
};

/// How much the model reasons before it answers.
pub const Level = enum { off, low, medium, high, max };

/// The level a session starts with when the user picks none.
pub const default_level: Level = .medium;

/// The API that a model is asked through.
pub const Shape = enum { chat_completions, anthropic_messages, openai_responses, gemini };

/// The header that carries a credential.
pub const CredentialHeader = struct {
    name: []const u8,
    /// Comes before the credential, with a space between them, as `Bearer`
    /// does. Null sends the credential alone.
    scheme: ?[]const u8 = null,
};

/// Where the API `shape` takes a credential by default.
pub fn defaultCredentialHeader(shape: Shape) CredentialHeader {
    return switch (shape) {
        .anthropic_messages => .{ .name = "x-api-key" },
        .gemini => .{ .name = "x-goog-api-key" },
        .chat_completions, .openai_responses => .{ .name = "authorization", .scheme = "Bearer" },
    };
}

/// Prices in USD per million tokens.
pub const Cost = struct {
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
};

/// Options of the chat completions API. Null leaves a field to the server.
pub const ChatCompletionsOptions = struct {
    /// Asks the server to send usage with the stream. Some servers send it
    /// without being asked.
    include_usage: ?bool = null,
};

/// Options of the OpenAI Responses API. Null leaves a field to jig.
pub const ResponsesOptions = struct {
    /// Lets the server keep the reply. Without it, which is the default,
    /// the reasoning goes back encrypted in each request.
    store: ?bool = null,
};

/// Options of the Anthropic Messages API. Null leaves a field to jig.
pub const AnthropicOptions = struct {
    /// Keeps the conversation in a message thread on the server, so that
    /// each request sends only the messages after the last reply. Off by
    /// default.
    threads: ?bool = null,
};

/// When a conversation is compacted for one model. Null leaves a field to
/// `jig.compaction`.
pub const CompactionLimits = struct {
    reserve: ?u32 = null,
    keep_recent: ?u32 = null,
};

pub const Entry = struct {
    /// The short name that a user types and a UI shows.
    name: []const u8,
    /// The model's name in the provider's API.
    id: []const u8,
    /// The name of the provider that serves the model.
    provider: []const u8,
    /// Endpoint override URL. Empty uses the provider URL or marks an unusable model.
    url: []const u8 = "",
    shape: Shape = .chat_completions,
    chat_completions: ChatCompletionsOptions = .{},
    responses: ResponsesOptions = .{},
    anthropic: AnthropicOptions = .{},
    /// Provider-specific API value for each level (null if unsupported).
    levels: std.EnumArray(Level, ?[]const u8) = .initFill(null),
    /// In tokens. Zero when unknown.
    context_window: u32 = 0,
    /// The most tokens one reply may hold.
    max_output: u32,
    compaction: CompactionLimits = .{},
    /// Null when the price is unknown.
    cost: ?Cost = null,
    /// Stands for a model of a catalog that has not come yet. It cannot
    /// be selected.
    pending: bool = false,
    /// Came from a catalog.
    remote: bool = false,
    /// Whether the model accepts images in tool results.
    images: bool = false,

    /// Whether `name` is the full name of the model, `provider/name`.
    pub fn isNamed(self: *const Entry, name: []const u8) bool {
        return name.len == self.provider.len + 1 + self.name.len and
            std.mem.startsWith(u8, name, self.provider) and
            name[self.provider.len] == '/' and
            std.mem.endsWith(u8, name, self.name);
    }
};

/// Read-only metadata for one available model, returned by `jig.models.list()`.
pub const Info = struct {
    name: []const u8,
    provider: []const u8,
    full_name: []const u8,
    context_window: u32,
    max_output: u32,
    images: bool,
    levels: std.EnumArray(Level, bool),
    cost: ?Cost,
};

/// Where in `list` the model `name` is. `name` is `provider/name`, or the
/// name alone when only one provider has a model with that name. Of models
/// with the same name, one that was given wins over those of catalogs.
pub fn indexOf(list: []const Entry, name: []const u8) ?usize {
    for (list, 0..) |*entry, at| {
        if (entry.isNamed(name)) return at;
    }
    var found: ?usize = null;
    var given: ?usize = null;
    var ambiguous = false;
    for (list, 0..) |entry, at| {
        if (!std.mem.eql(u8, entry.name, name)) continue;
        if (!entry.remote) {
            if (given != null) return null;
            given = at;
        }
        ambiguous = found != null;
        found = at;
    }
    return given orelse if (ambiguous) null else found;
}

/// How many models in `list` have `name` as their name alone.
pub fn count(list: []const Entry, name: []const u8) usize {
    var found: usize = 0;
    for (list) |entry| found += @intFromBool(std.mem.eql(u8, entry.name, name));
    return found;
}

/// `provider/name`, which names the model among all providers.
pub fn fullName(gpa: std.mem.Allocator, entry: *const Entry) std.mem.Allocator.Error![]u8 {
    return gpa.print("{s}/{s}", .{ entry.provider, entry.name });
}

/// `provider/name` of each model of `list`, in its order.
pub fn fullNames(arena: std.mem.Allocator, list: []const Entry) std.mem.Allocator.Error![]const []const u8 {
    const names = try arena.alloc([]const u8, list.len);
    for (names, list) |*name, *entry| name.* = try fullName(arena, entry);
    return names;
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

/// Cumulative session token usage keyed by `provider/name`.
pub const Used = std.json.ArrayHashMap(Usage);

/// Accumulates `usage` for model `name` into `used` (keys owned by `gpa`).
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

/// What every model of `used` used together.
pub fn totalOf(used: Used) Usage {
    var total: Usage = .{};
    for (used.map.values()) |usage| total.add(usage);
    return total;
}

/// What `used` costs at the prices of `entries`.
pub const Spent = struct {
    usd: f64 = 0,
    /// The models without a price, whose use `usd` leaves out.
    unpriced: u32 = 0,

    pub fn of(entries: []const Entry, used: Used) Spent {
        var spent: Spent = .{};
        for (used.map.keys(), used.map.values()) |name, usage| {
            const prices = if (indexOf(entries, name)) |index| entries[index].cost else null;
            if (prices) |known| spent.usd += cost(known, usage) else spent.unpriced += 1;
        }
        return spent;
    }
};

/// What `usage` costs at these prices, in USD.
pub fn cost(prices: Cost, usage: Usage) f64 {
    const per_million = 1_000_000.0;
    return (prices.input * @as(f64, @floatFromInt(usage.input)) +
        prices.output * @as(f64, @floatFromInt(usage.output)) +
        prices.cache_read * @as(f64, @floatFromInt(usage.cache_read)) +
        prices.cache_write * @as(f64, @floatFromInt(usage.cache_write))) / per_million;
}

const testing = std.testing;

test "a model is found by provider/name, or by its name alone when one provider has it" {
    const list = [_]Entry{
        .{ .name = "a", .id = "vendor/a", .provider = "p", .max_output = 0 },
        .{ .name = "b", .id = "vendor/b", .provider = "p", .max_output = 0 },
        .{ .name = "b", .id = "b", .provider = "gateway", .max_output = 0 },
        .{ .name = "org/c", .id = "c", .provider = "p", .max_output = 0 },
    };
    try testing.expectEqual(0, indexOf(&list, "a").?);
    try testing.expectEqual(0, indexOf(&list, "p/a").?);
    try testing.expectEqual(1, indexOf(&list, "p/b").?);
    try testing.expectEqual(2, indexOf(&list, "gateway/b").?);
    try testing.expectEqual(3, indexOf(&list, "p/org/c").?);
    try testing.expectEqual(3, indexOf(&list, "org/c").?);
    // Two providers have it, so the name alone does not pick one.
    try testing.expectEqual(null, indexOf(&list, "b"));
    try testing.expectEqual(2, count(&list, "b"));
    // The id of a model is not its name.
    try testing.expectEqual(null, indexOf(&list, "vendor/a"));
    try testing.expectEqual(null, indexOf(&list, "gateway/a"));
    try testing.expectEqual(null, indexOf(&list, ""));
}

test "short model name prefers static model over catalog model from another provider" {
    const list = [_]Entry{
        .{ .name = "b", .id = "listed", .provider = "gateway", .remote = true, .max_output = 0 },
        .{ .name = "b", .id = "given", .provider = "p", .max_output = 0 },
        .{ .name = "c", .id = "c1", .provider = "gateway", .remote = true, .max_output = 0 },
        .{ .name = "c", .id = "c2", .provider = "other", .remote = true, .max_output = 0 },
    };
    try testing.expectEqual(1, indexOf(&list, "b").?);
    try testing.expectEqual(0, indexOf(&list, "gateway/b").?);
    try testing.expectEqual(null, indexOf(&list, "c"));
}

test "the full names of a list are in its order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const list = [_]Entry{
        .{ .name = "a", .id = "a", .provider = "p", .max_output = 0 },
        .{ .name = "b", .id = "b", .provider = "q", .max_output = 0 },
    };
    const names = try fullNames(arena_state.allocator(), &list);
    try testing.expectEqualStrings("p/a", names[0]);
    try testing.expectEqualStrings("q/b", names[1]);
}

test "the full name of a model is its provider and its name" {
    const entry: Entry = .{ .name = "org/c", .id = "c", .provider = "p", .max_output = 0 };
    const name = try fullName(testing.allocator, &entry);
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("p/org/c", name);
}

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

test "reasons reports whether a model supports non-off levels" {
    const entry: Entry = .{
        .name = "m",
        .id = "m",
        .provider = "fake",
        .levels = .init(.{ .off = "none", .low = null, .medium = "mid", .high = null, .max = "max" }),
        .max_output = 0,
    };
    try testing.expect(reasons(&entry));

    const plain: Entry = .{ .name = "p", .id = "p", .provider = "fake", .max_output = 0 };
    try testing.expect(!reasons(&plain));

    const only_off: Entry = .{
        .name = "o",
        .id = "o",
        .provider = "fake",
        .levels = .init(.{ .off = "none", .low = null, .medium = null, .high = null, .max = null }),
        .max_output = 0,
    };
    try testing.expect(!reasons(&only_off));
}

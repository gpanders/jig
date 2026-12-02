//! The state of a session as UIs show it.

const std = @import("std");

const content = @import("content.zig");
const models = @import("../models.zig");
const provider = @import("../provider.zig");

/// Currently available core or tool action.
pub const Hint = struct {
    /// Such as `interrupt` or `bash.background`.
    name: []const u8,
    label: []const u8,
    description: []const u8 = "",
    /// Null when no key is bound to the action.
    key: ?[]const u8 = null,
};

/// The state of a session, as a UI shows it.
pub const Status = struct {
    /// `provider/name`.
    model: []const u8,
    /// Null for a model without reasoning.
    level: ?models.Level = null,
    cwd: []const u8,
    /// Title of the root agent, or empty when unset.
    title: []const u8 = "",
    /// The home directory of the user. Null when it is unknown.
    home: ?[]const u8 = null,
    /// The tokens of the session.
    usage: provider.Usage = .{},
    cost: models.Spent = .{},
    /// Per-model usage for this session.
    models: []const ModelUse = &.{},
    /// Null while the size of the conversation or of the model is unknown.
    context: ?Context = null,
    /// The actions of the core that can run now, in the order to show them.
    actions: []const Hint = &.{},
    /// Active core task, or null when idle.
    activity: ?Activity = null,
    /// When the state was taken, in Unix milliseconds.
    now_ms: i64 = 0,
    /// When the run started, in Unix milliseconds. Null while idle.
    run_started_ms: ?i64 = null,
    /// When set, receives the earliest time, in Unix milliseconds, at which
    /// a value shown from this state changes by itself.
    changes_at: ?*?i64 = null,
    /// Pending key prefix typed so far (such as `ctrl+s`), or empty.
    keys: []const u8 = "",
    /// Active mode stack, space-separated with top last (such as `transcript`), or empty.
    mode: []const u8 = "",
    /// Number of running background jobs in the session.
    jobs: usize = 0,
    /// The JSON text of each value that extensions published, by name.
    vars: std.array_hash_map.String([]const u8) = .empty,

    pub const Context = struct {
        /// How many tokens the conversation holds.
        tokens: u64,
        /// How many tokens the model can hold. Not zero.
        window: u64,
    };
};

pub const ModelUse = struct {
    /// `provider/name`.
    name: []const u8,
    usage: provider.Usage,
    /// In USD. Null when the model has no price.
    cost: ?f64,
};

/// Writes a token count in at most four characters up to 999M, such as
/// `999`, `1.2k`, `12k` or `1M`. Rounds down.
pub fn writeTokens(writer: *std.Io.Writer, count: u64) std.Io.Writer.Error!void {
    if (count < 1000) {
        return writer.print("{d}", .{count});
    }
    const unit: u64, const suffix: u8 = if (count < 1_000_000) .{ 1000, 'k' } else .{ 1_000_000, 'M' };
    const whole = count / unit;
    const tenth = count % unit * 10 / unit;
    if (whole < 10 and tenth != 0) {
        return writer.print("{d}.{d}{c}", .{ whole, tenth, suffix });
    }
    return writer.print("{d}{c}", .{ whole, suffix });
}

/// A duration such as `3s`, `1m 05s` or `2h 01m`. Rounds down.
pub fn formatElapsed(arena: std.mem.Allocator, ms: i64) std.mem.Allocator.Error![]const u8 {
    const seconds: u64 = @intCast(@max(ms, 0) / std.time.ms_per_s);
    if (seconds < 60) return arena.print("{d}s", .{seconds});
    if (seconds < 3600) return arena.print("{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 });
    return arena.print("{d}h {d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 });
}

/// A duration with tenths under a minute, such as `0.3s`, `1.2s`, `1m 05s` or `2h 01m`.
/// Rounds to the nearest tenth before dropping tenths at one minute or above.
pub fn formatElapsedTenths(arena: std.mem.Allocator, ms: u64) std.mem.Allocator.Error![]const u8 {
    const tenths = (ms +| 50) / 100;
    if (tenths < 600) return arena.print("{d}.{d}s", .{ tenths / 10, tenths % 10 });
    const seconds = tenths / 10;
    if (seconds < 3600) return arena.print("{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 });
    return arena.print("{d}h {d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 });
}

/// Something that the core does while the user waits.
pub const Activity = struct {
    text: []const u8,
    /// In percent, when it is known.
    progress: ?u8 = null,
};

/// Times the changes of a shown value to prevent flicker. A value shows at
/// once when nothing shows, and nothing shows at once when no value is
/// wanted. A different value replaces the shown one once it lasts
/// `delay_ms`. The caller stores the values.
pub const Debounce = struct {
    delay_ms: i64 = 200,
    /// Whether a value shows.
    showing: bool = false,
    /// When the value that waits to show started.
    pending_since: ?i64 = null,

    /// How the wanted value compares to the shown and the waiting one.
    pub const Wanted = enum { none, shown, pending, new };

    pub const Step = union(enum) {
        keep,
        /// Show the wanted value.
        show,
        /// Show nothing.
        hide,
        /// Step again at this time.
        wait: i64,
    };

    pub fn step(self: *Debounce, now_ms: i64, wanted: Wanted) Step {
        if (wanted == .none or wanted == .shown) self.pending_since = null;
        if (!self.showing) {
            if (wanted == .none) return .keep;
            self.showing = true;
            self.pending_since = null;
            return .show;
        }
        switch (wanted) {
            .shown => return .keep,
            .none => {
                self.showing = false;
                return .hide;
            },
            .pending, .new => {
                if (wanted == .new or self.pending_since == null) self.pending_since = now_ms;
                const at = self.pending_since.? + self.delay_ms;
                if (now_ms < at) return .{ .wait = at };
                self.pending_since = null;
                return .show;
            },
        }
    }
};

/// Debounces activities with `Debounce`. New progress of the shown activity
/// shows at once. Stores the text inline so it never borrows caller memory.
pub const ActivityDisplay = struct {
    pub const max_text_bytes = 256;

    stored: ?Stored = null,
    /// The activity that waits to replace `stored`.
    pending: ?Stored = null,
    timing: Debounce = .{},

    pub const Outcome = struct {
        changed: bool,
        next_ms: ?i64,
    };

    const Stored = struct {
        buffer: [max_text_bytes]u8 = undefined,
        len: u16 = 0,
        progress: ?u8 = null,

        fn from(activity: Activity) Stored {
            var stored: Stored = .{ .progress = activity.progress };
            const cut = content.cut(activity.text, max_text_bytes);
            @memcpy(stored.buffer[0..cut], activity.text[0..cut]);
            stored.len = @intCast(cut);
            return stored;
        }

        fn view(self: *const Stored) Activity {
            return .{ .text = self.buffer[0..self.len], .progress = self.progress };
        }

        fn sameText(self: *const Stored, other: *const Stored) bool {
            return std.mem.eql(u8, self.buffer[0..self.len], other.buffer[0..other.len]);
        }
    };

    /// Currently displayed activity, borrowing from `self`.
    pub fn current(self: *const ActivityDisplay) ?Activity {
        return if (self.stored) |*shown| shown.view() else null;
    }

    /// Takes the activity at `now_ms`. Reports whether the displayed activity
    /// changed and when to call `update` again, or null when nothing waits.
    pub fn update(self: *ActivityDisplay, now_ms: i64, wanted: ?Activity) Outcome {
        const next: ?Stored = if (wanted) |activity| .from(activity) else null;
        const kind: Debounce.Wanted = if (next) |*incoming| kind: {
            if (self.stored) |*shown| if (shown.sameText(incoming)) {
                const progressed = shown.progress != incoming.progress;
                shown.* = incoming.*;
                self.pending = null;
                _ = self.timing.step(now_ms, .shown);
                return .{ .changed = progressed, .next_ms = null };
            };
            const waiting = if (self.pending) |*pending| pending.sameText(incoming) else false;
            self.pending = incoming.*;
            break :kind if (waiting) .pending else .new;
        } else .none;
        switch (self.timing.step(now_ms, kind)) {
            .keep => return .{ .changed = false, .next_ms = null },
            .wait => |at| return .{ .changed = false, .next_ms = at },
            .show => {
                self.stored = self.pending;
                self.pending = null;
            },
            .hide => {
                self.stored = null;
                self.pending = null;
            },
        }
        return .{ .changed = true, .next_ms = null };
    }
};

/// Fraction of prompt tokens served from cache (0 to 1), or null if none.
pub fn cacheHit(usage: provider.Usage) ?f64 {
    const prompt = usage.input + usage.cache_read + usage.cache_write;
    if (prompt == 0) return null;
    return @as(f64, @floatFromInt(usage.cache_read)) / @as(f64, @floatFromInt(prompt));
}

const testing = std.testing;

fn expectTokens(expected: []const u8, count: u64) !void {
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeTokens(&writer, count);
    try testing.expectEqualStrings(expected, writer.buffered());
}

test "a token count is short and rounds down" {
    try expectTokens("0", 0);
    try expectTokens("999", 999);
    try expectTokens("1k", 1000);
    try expectTokens("1.2k", 1200);
    try expectTokens("9.9k", 9999);
    try expectTokens("10k", 10000);
    try expectTokens("12k", 12_999);
    try expectTokens("999k", 999_999);
    try expectTokens("1M", 1_000_000);
    try expectTokens("1M", 1_048_576);
    try expectTokens("1.2M", 1_250_000);
    try expectTokens("12M", 12_345_678);
}

test "an activity shows and hides at once" {
    const Outcome = ActivityDisplay.Outcome;
    var display: ActivityDisplay = .{};
    try testing.expectEqual(Outcome{ .changed = true, .next_ms = null }, display.update(0, .{ .text = "Working" }));
    try testing.expectEqualStrings("Working", display.current().?.text);
    try testing.expectEqual(Outcome{ .changed = true, .next_ms = null }, display.update(100, null));
    try testing.expectEqual(null, display.current());
}

test "a new activity shows once it lasts its delay" {
    const Outcome = ActivityDisplay.Outcome;
    const working: Activity = .{ .text = "Working" };
    const reading: Activity = .{ .text = "Reading" };
    var display: ActivityDisplay = .{};
    _ = display.update(0, working);
    try testing.expectEqual(Outcome{ .changed = false, .next_ms = 1200 }, display.update(1000, reading));
    try testing.expectEqualStrings("Working", display.current().?.text);
    // It ended before it showed.
    try testing.expectEqual(Outcome{ .changed = false, .next_ms = null }, display.update(1010, working));
    try testing.expectEqualStrings("Working", display.current().?.text);

    try testing.expectEqual(Outcome{ .changed = false, .next_ms = 2200 }, display.update(2000, reading));
    try testing.expectEqual(Outcome{ .changed = true, .next_ms = null }, display.update(2200, reading));
    try testing.expectEqualStrings("Reading", display.current().?.text);
    try testing.expectEqual(Outcome{ .changed = false, .next_ms = 2500 }, display.update(2300, working));
    try testing.expectEqual(Outcome{ .changed = true, .next_ms = null }, display.update(2500, working));
    try testing.expectEqualStrings("Working", display.current().?.text);
}

test "a shown activity takes new progress at once" {
    const Outcome = ActivityDisplay.Outcome;
    var display: ActivityDisplay = .{};
    _ = display.update(0, .{ .text = "Downloading", .progress = 10 });
    try testing.expectEqual(
        Outcome{ .changed = false, .next_ms = null },
        display.update(5, .{ .text = "Downloading", .progress = 10 }),
    );
    try testing.expectEqual(
        Outcome{ .changed = true, .next_ms = null },
        display.update(10, .{ .text = "Downloading", .progress = 60 }),
    );
    try testing.expectEqual(@as(?u8, 60), display.current().?.progress);
}

test "activity display copies text inline and truncates on UTF-8 boundaries" {
    const max = ActivityDisplay.max_text_bytes;
    var display: ActivityDisplay = .{ .timing = .{ .delay_ms = 0 } };
    var buf = "Reading tests".*;
    _ = display.update(0, .{ .text = &buf });
    @memset(&buf, 'X');
    try testing.expectEqualStrings("Reading tests", display.current().?.text);

    // 2-byte ('é'), 3-byte ('€'), and 4-byte ('😀') sequences straddling max_text_bytes.
    const cases = [_]struct { pad: usize, glyph: []const u8, expect_len: usize }{
        .{ .pad = max - 1, .glyph = "é", .expect_len = max - 1 },
        .{ .pad = max - 2, .glyph = "é", .expect_len = max },
        .{ .pad = max - 2, .glyph = "€", .expect_len = max - 2 },
        .{ .pad = max - 1, .glyph = "😀", .expect_len = max - 1 },
        .{ .pad = max - 3, .glyph = "😀", .expect_len = max - 3 },
        .{ .pad = max - 4, .glyph = "😀", .expect_len = max },
    };
    var long: [max + 8]u8 = undefined;
    for (cases, 0..) |case, idx| {
        @memset(long[0..case.pad], 'a');
        @memcpy(long[case.pad..][0..case.glyph.len], case.glyph);
        long[case.pad + case.glyph.len] = 'z';
        const input = long[0 .. case.pad + case.glyph.len + 1];
        _ = display.update(@intCast(200 + idx), .{ .text = input });
        const shown = display.current().?.text;
        try testing.expectEqual(case.expect_len, shown.len);
        try testing.expect(std.unicode.utf8ValidateSlice(shown));
    }
}

test "formatElapsedTenths formats sub-minute durations in tenths and longer ones as minutes or hours" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { ms: u64, want: []const u8 }{
        .{ .ms = 0, .want = "0.0s" },
        .{ .ms = 49, .want = "0.0s" },
        .{ .ms = 50, .want = "0.1s" },
        .{ .ms = 340, .want = "0.3s" },
        .{ .ms = 950, .want = "1.0s" },
        .{ .ms = 1240, .want = "1.2s" },
        .{ .ms = 59_949, .want = "59.9s" },
        .{ .ms = 59_950, .want = "1m 00s" },
        .{ .ms = 65_400, .want = "1m 05s" },
        .{ .ms = 3_660_000, .want = "1h 01m" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.want, try formatElapsedTenths(arena, case.ms));
    }
}

test "the cache hit rate is the part of the prompt tokens that a cache gave" {
    try testing.expectEqual(null, cacheHit(.{ .output = 5 }));
    try testing.expectEqual(
        @as(?f64, 0.75),
        cacheHit(.{ .input = 20, .cache_read = 75, .cache_write = 5, .output = 400 }),
    );
}

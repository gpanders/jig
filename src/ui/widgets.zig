//! The named elements of a UI whose content the core sets.

const std = @import("std");

const content = @import("content.zig");
const models = @import("../models.zig");
const provider = @import("../provider.zig");

const Allocator = std.mem.Allocator;

/// The name of the rows below the editor.
pub const footer = "footer";

/// The name of the borders of the editor: the top one, then the bottom one.
pub const editor = "editor";

/// One row: the segments that a UI lays out across it.
pub const Row = []const content.Content;

/// An action of the core that can run now.
pub const Hint = struct {
    /// Such as `interrupt` or `bash.background`.
    name: []const u8,
    label: []const u8,
    description: []const u8 = "",
    /// Null when no key is bound to the action.
    key: ?[]const u8 = null,
};

/// Session snapshot passed to widget renderers.
pub const Status = struct {
    /// `provider/name`.
    model: []const u8,
    /// Null for a model without reasoning.
    level: ?models.Level = null,
    cwd: []const u8,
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
    /// When the widgets are made, in Unix milliseconds.
    now_ms: i64 = 0,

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

/// Rendered widget rows and optional expiration time.
pub fn Made(comptime T: type) type {
    return struct {
        content: T,
        /// When to make it again although the status stays the same, in
        /// Unix milliseconds. Null for never.
        expires_ms: ?i64 = null,
    };
}

/// Who makes the content of the widgets.
pub const Source = struct {
    ctx: ?*anyopaque = null,
    /// Renders footer rows for `status` in `arena`. Returning null keeps the
    /// previous footer. May block; called serially from one task.
    footerFn: *const fn (ctx: ?*anyopaque, arena: Allocator, status: Status) ?Made([]const Row),
    /// The top and the bottom border of the editor for `status`, like `footerFn`.
    editorFn: *const fn (ctx: ?*anyopaque, arena: Allocator, status: Status) ?Made([2]Row),

    /// Makes the widgets of jig.
    pub const builtin: Source = .{ .footerFn = builtinFooter, .editorFn = builtinEditor };

    pub fn footer(self: Source, arena: Allocator, status: Status) ?Made([]const Row) {
        return self.footerFn(self.ctx, arena, status);
    }

    pub fn editor(self: Source, arena: Allocator, status: Status) ?Made([2]Row) {
        return self.editorFn(self.ctx, arena, status);
    }

    fn builtinFooter(_: ?*anyopaque, arena: Allocator, status: Status) ?Made([]const Row) {
        return .{ .content = defaultFooter(arena, status) catch return null };
    }

    fn builtinEditor(_: ?*anyopaque, arena: Allocator, status: Status) ?Made([2]Row) {
        return .{ .content = defaultEditor(arena, status) catch return null };
    }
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

/// Something that the core does while the user waits.
pub const Activity = struct {
    text: []const u8,
    /// In percent, when it is known.
    progress: ?u8 = null,
};

/// Debounces activity display to prevent flicker: waits `delay_ms` before
/// showing and keeps visible for at least `hold_ms`. Stores the shown text
/// inline so it never borrows caller memory.
pub const ActivityDisplay = struct {
    pub const max_text_bytes = 256;

    stored: ?Stored = null,
    /// When `stored` started to show, or when the waiting activity started.
    since: ?i64 = null,
    delay_ms: i64 = 200,
    hold_ms: i64 = 500,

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
            const cut = utf8Prefix(activity.text, max_text_bytes);
            @memcpy(stored.buffer[0..cut], activity.text[0..cut]);
            stored.len = @intCast(cut);
            return stored;
        }

        fn view(self: *const Stored) Activity {
            return .{ .text = self.buffer[0..self.len], .progress = self.progress };
        }

        fn eql(self: *const Stored, other: *const Stored) bool {
            return self.progress == other.progress and
                std.mem.eql(u8, self.buffer[0..self.len], other.buffer[0..other.len]);
        }
    };

    /// Currently displayed activity, borrowing from `self`.
    pub fn current(self: *const ActivityDisplay) ?Activity {
        return if (self.stored) |*shown| shown.view() else null;
    }

    /// Takes the activity at `now_ms`. Reports whether the displayed activity
    /// changed and when to call `update` again, or null when nothing waits.
    pub fn update(self: *ActivityDisplay, now_ms: i64, wanted: ?Activity) Outcome {
        if (self.stored) |*existing| {
            if (wanted) |next| {
                const updated: Stored = .from(next);
                if (existing.eql(&updated)) return .{ .changed = false, .next_ms = null };
                existing.* = updated;
                return .{ .changed = true, .next_ms = null };
            }
            const until = self.since.? + self.hold_ms;
            if (now_ms < until) return .{ .changed = false, .next_ms = until };
            self.stored = null;
            self.since = null;
            return .{ .changed = true, .next_ms = null };
        }
        const next = wanted orelse {
            self.since = null;
            return .{ .changed = false, .next_ms = null };
        };
        const started = self.since orelse now_ms;
        self.since = started;
        if (now_ms < started + self.delay_ms) {
            return .{ .changed = false, .next_ms = started + self.delay_ms };
        }
        self.stored = .from(next);
        self.since = now_ms;
        return .{ .changed = true, .next_ms = null };
    }
};

fn utf8Prefix(text: []const u8, limit: usize) usize {
    if (text.len <= limit) return text.len;
    var end = limit;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

/// Default footer: cwd on row 1, followed by usage, cost, context and model.
/// Omits unknown values and zero usage or cost.
pub fn defaultFooter(arena: Allocator, status: Status) Allocator.Error![]const Row {
    const first = try arena.dupe(
        content.Content,
        &.{try content.text(arena, try tildePath(arena, status.cwd, status.home))},
    );

    var used: std.ArrayList(content.Span) = try .initCapacity(arena, 3);
    var out: std.Io.Writer.Allocating = .init(arena);
    writeTotals(&out.writer, status) catch return error.OutOfMemory;
    if (out.written().len > 0) used.appendAssumeCapacity(.{ .text = out.written() });
    if (status.context) |context| {
        const percent = @as(f64, @floatFromInt(context.tokens)) * 100 / @as(f64, @floatFromInt(context.window));
        var full: std.Io.Writer.Allocating = .init(arena);
        full.writer.print("{d:.1}%/", .{percent}) catch return error.OutOfMemory;
        writeTokens(&full.writer, context.window) catch return error.OutOfMemory;
        if (used.items.len > 0) used.appendAssumeCapacity(.{ .text = " " });
        used.appendAssumeCapacity(.{
            .text = full.written(),
            .style = .{ .role = if (percent > 90) .err else if (percent > 70) .warning else .normal },
        });
    }
    const model = if (status.level) |level|
        try arena.print("{s} • {t}", .{ status.model, level })
    else
        status.model;
    const second = try arena.dupe(content.Content, &.{ used.items, try content.text(arena, model) });
    return arena.dupe(Row, &.{ first, second });
}

/// `path` with `~` in place of the home directory at its start.
fn tildePath(arena: Allocator, path: []const u8, home: ?[]const u8) Allocator.Error![]const u8 {
    const prefix = std.mem.trimEnd(u8, home orelse return path, "/");
    if (prefix.len == 0 or !std.mem.startsWith(u8, path, prefix)) return path;
    const rest = path[prefix.len..];
    if (rest.len == 0) return "~";
    if (rest[0] != '/') return path;
    return std.mem.concat(arena, u8, &.{ "~", rest });
}

/// Shows activity and available key actions on the top border.
/// Leaves the bottom border empty.
pub fn defaultEditor(arena: Allocator, status: Status) Allocator.Error![2]Row {
    const working: content.Content = if (status.activity) |activity| working: {
        const text = if (activity.progress) |percent|
            try arena.print(" {s} ({d}%) ", .{ activity.text, percent })
        else
            try arena.print(" {s} ", .{activity.text});
        break :working try content.spans(arena, &.{ .{ .text = " " }, content.default_spinner, .{ .text = text } });
    } else try content.text(arena, "");
    var hints: std.Io.Writer.Allocating = .init(arena);
    for (status.actions) |action| {
        const key = action.key orelse continue;
        hints.writer.writeAll(if (hints.written().len == 0) " " else " \u{b7} ") catch return error.OutOfMemory;
        hints.writer.print("{s} {s}", .{ key, action.label }) catch return error.OutOfMemory;
    }
    if (hints.written().len > 0) hints.writer.writeByte(' ') catch return error.OutOfMemory;
    const top = try arena.dupe(content.Content, &.{ working, try content.role(arena, hints.written(), .hint) });
    return .{ top, &.{} };
}

fn writeTotals(writer: *std.Io.Writer, status: Status) std.Io.Writer.Error!void {
    const usage = status.usage;
    const fields = [_]struct { []const u8, u64 }{
        .{ "↑", usage.input },
        .{ "↓", usage.output },
        .{ "R", usage.cache_read },
        .{ "W", usage.cache_write },
    };
    var first = true;
    for (fields) |field| {
        if (field[1] == 0) continue;
        if (!first) try writer.writeByte(' ');
        first = false;
        try writer.writeAll(field[0]);
        try writeTokens(writer, field[1]);
    }
    if (status.cost.usd > 0) {
        if (!first) try writer.writeByte(' ');
        try writer.print("${d:.3}", .{status.cost.usd});
        if (status.cost.unpriced > 0) try writer.writeByte('+');
    }
}

/// The part of the prompt tokens that came from a cache, from 0 to 1. Null
/// for a session without prompt tokens.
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

fn expectRows(expected: []const []const []const u8, status: Status) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = try defaultFooter(arena, status);
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |expected_row, row| {
        try testing.expectEqual(expected_row.len, row.len);
        for (expected_row, row) |text, segment| {
            try testing.expectEqualStrings(text, try content.plain(arena, segment));
        }
    }
}

const sample: Status = .{
    .model = "fake/model",
    .cwd = "/work",
    .usage = .{ .input = 12_000, .output = 1_200, .cache_read = 8_300 },
    .cost = .{ .usd = 0.0123 },
    .context = .{ .tokens = 45_000, .window = 1_048_576 },
};

test "default footer shows cwd, usage, context fullness, model and level" {
    try expectRows(&.{ &.{"/work"}, &.{ "", "fake/model" } }, .{ .model = "fake/model", .cwd = "/work" });
    // The actions are in the editor.
    var acting = sample;
    acting.actions = &.{.{ .name = "interrupt", .label = "interrupt", .key = "esc" }};
    try expectRows(&.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012 4.3%/1M", "fake/model" } }, acting);
    try expectRows(
        &.{ &.{"/work"}, &.{ "", "fake/model • high" } },
        .{ .model = "fake/model", .level = .high, .cwd = "/work" },
    );
    try expectRows(&.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012 4.3%/1M", "fake/model" } }, sample);

    // A cost without the requests of unknown price is at least that much.
    var status = sample;
    status.cost.unpriced = 2;
    try expectRows(&.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012+ 4.3%/1M", "fake/model" } }, status);

    // A count of zero, an unknown cost and an unknown context are left out.
    status.usage = .{ .output = 7, .cache_write = 2_000_000 };
    status.cost = .{ .unpriced = 1 };
    status.context = null;
    try expectRows(&.{ &.{"/work"}, &.{ "↓7 W2M", "fake/model" } }, status);
    status.usage = .{};
    status.cost = .{};
    status.context = sample.context;
    try expectRows(&.{ &.{"/work"}, &.{ "4.3%/1M", "fake/model" } }, status);
}

test "the footer of jig shows the home directory as ~" {
    const cases = [_]struct { ?[]const u8, []const u8, []const u8 }{
        .{ "/home/u", "/home/u", "~" },
        .{ "/home/u", "/home/u/src/jig", "~/src/jig" },
        .{ "/home/u/", "/home/u/src", "~/src" },
        .{ "/work", "/workspace", "/workspace" },
        .{ null, "/home/u", "/home/u" },
        .{ "", "/home/u", "/home/u" },
    };
    for (cases) |case| {
        try expectRows(
            &.{ &.{case[2]}, &.{ "", "fake/model" } },
            .{ .model = "fake/model", .cwd = case[1], .home = case[0] },
        );
    }
}

fn expectEditor(top: []const []const u8, status: Status) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const borders = try defaultEditor(arena, status);
    try testing.expectEqual(top.len, borders[0].len);
    for (top, borders[0]) |text, segment| {
        try testing.expectEqualStrings(text, try content.plain(arena, segment));
    }
    try testing.expectEqual(@as(usize, 0), borders[1].len);
}

test "default editor shows spinner with activity on left and bound actions on right" {
    try expectEditor(&.{ "", "" }, sample);
    var status = sample;
    status.activity = .{ .text = "Working" };
    status.actions = &.{
        .{ .name = "bash.stop", .label = "stop", .key = "alt+x" },
        .{ .name = "bash.background", .label = "run in background" },
        .{ .name = "interrupt", .label = "interrupt", .key = "esc" },
    };
    try expectEditor(&.{ "  Working ", " alt+x stop · esc interrupt " }, status);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const working = (try defaultEditor(arena_state.allocator(), status))[0][0];
    try testing.expectEqual(@as(usize, 3), working.len);
    try testing.expect(working[1].style.spinner != null and working[0].style.spinner == null);
    const hints = (try defaultEditor(arena_state.allocator(), status))[0][1];
    for (hints) |span| try testing.expectEqual(content.Role.hint, span.style.role);

    status.activity = .{ .text = "Downloading model catalog", .progress = 45 };
    try expectEditor(&.{ "  Downloading model catalog (45%) ", " alt+x stop · esc interrupt " }, status);
}

test "activity display debounces show and holds visible briefly" {
    const Outcome = ActivityDisplay.Outcome;
    const working: Activity = .{ .text = "Working" };
    var display: ActivityDisplay = .{};
    try testing.expectEqual(Outcome{ .changed = false, .next_ms = 200 }, display.update(0, working));
    try testing.expectEqual(null, display.current());
    // It ended before it showed.
    try testing.expectEqual(Outcome{ .changed = false, .next_ms = null }, display.update(150, null));
    try testing.expectEqual(null, display.current());

    try testing.expectEqual(Outcome{ .changed = false, .next_ms = 1200 }, display.update(1000, working));
    try testing.expectEqual(Outcome{ .changed = true, .next_ms = null }, display.update(1200, working));
    try testing.expectEqualStrings("Working", display.current().?.text);
    try testing.expectEqual(Outcome{ .changed = false, .next_ms = 1700 }, display.update(1300, null));
    try testing.expectEqualStrings("Working", display.current().?.text);
    // It came back while it still showed.
    try testing.expectEqual(Outcome{ .changed = false, .next_ms = null }, display.update(1400, working));
    try testing.expectEqual(Outcome{ .changed = false, .next_ms = 1700 }, display.update(1500, null));
    try testing.expectEqual(Outcome{ .changed = true, .next_ms = null }, display.update(1700, null));
    try testing.expectEqual(null, display.current());
}

test "a shown activity takes a new text or progress at once" {
    const Outcome = ActivityDisplay.Outcome;
    var display: ActivityDisplay = .{};
    _ = display.update(0, .{ .text = "Downloading", .progress = 10 });
    _ = display.update(200, .{ .text = "Downloading", .progress = 10 });
    try testing.expectEqual(
        Outcome{ .changed = false, .next_ms = null },
        display.update(205, .{ .text = "Downloading", .progress = 10 }),
    );
    try testing.expectEqual(
        Outcome{ .changed = true, .next_ms = null },
        display.update(210, .{ .text = "Downloading", .progress = 60 }),
    );
    try testing.expectEqual(@as(?u8, 60), display.current().?.progress);
    try testing.expectEqual(
        Outcome{ .changed = true, .next_ms = null },
        display.update(220, .{ .text = "Working" }),
    );
    try testing.expectEqualStrings("Working", display.current().?.text);
    try testing.expectEqual(null, display.current().?.progress);
}

test "activity display copies text inline and truncates on UTF-8 boundaries" {
    const max = ActivityDisplay.max_text_bytes;
    var display: ActivityDisplay = .{ .delay_ms = 0, .hold_ms = 500 };
    var buf = "Reading tests".*;
    _ = display.update(0, .{ .text = &buf });
    @memset(&buf, 'X');
    try testing.expectEqualStrings("Reading tests", display.current().?.text);
    _ = display.update(100, null);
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

test "the footer of jig warns about a context that is nearly full with the role of the percent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { u64, content.Role }{ .{ 45_000, .normal }, .{ 800_000, .warning }, .{ 1_000_000, .err } }) |case| {
        var status = sample;
        status.context.?.tokens = case[0];
        const used = (try defaultFooter(arena_state.allocator(), status))[1][0];
        try testing.expectEqual(case[1], used[used.len - 1].style.role);
        try testing.expectEqual(content.Role.normal, used[0].style.role);
    }
}

test "the cache hit rate is the part of the prompt tokens that a cache gave" {
    try testing.expectEqual(null, cacheHit(.{ .output = 5 }));
    try testing.expectEqual(
        @as(?f64, 0.75),
        cacheHit(.{ .input = 20, .cache_read = 75, .cache_write = 5, .output = 400 }),
    );
}

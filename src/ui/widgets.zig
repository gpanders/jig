//! The named elements of a UI whose content the core sets.

const std = @import("std");

const content = @import("content.zig");
const models = @import("../models.zig");
const protocol = @import("../protocol.zig");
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
    /// Null when no key is bound to the action.
    key: ?[]const u8 = null,
};

/// What the footer can show of the session.
pub const Status = struct {
    /// `provider/name`.
    model: []const u8,
    /// Null for a model without reasoning.
    level: ?models.Level = null,
    cwd: []const u8,
    /// The tokens of the session.
    usage: provider.Usage = .{},
    /// In USD. Null when the price of any request is unknown.
    cost: ?f64 = 0,
    /// Null while the size of the conversation or of the model is unknown.
    context: ?Context = null,
    /// The actions of the core that can run now, in the order to show them.
    actions: []const Hint = &.{},
    /// A run goes on.
    working: bool = false,

    pub const Context = struct {
        /// How many tokens the conversation holds.
        tokens: u64,
        /// How many tokens the model can hold. Not zero.
        window: u64,
    };

    pub fn init(model: []const u8, level: ?models.Level, cwd: []const u8, report: ?protocol.core.UsageReport) Status {
        const known = report orelse return .{ .model = model, .level = level, .cwd = cwd };
        return .{
            .model = model,
            .level = level,
            .cwd = cwd,
            .usage = known.session,
            .cost = known.session_cost,
            .context = if (known.context_window == 0) null else .{ .tokens = known.context_tokens, .window = known.context_window },
        };
    }
};

/// Who makes the content of the widgets.
pub const Source = struct {
    ctx: ?*anyopaque = null,
    /// The rows of the footer for `status`, in `arena`. Null keeps the footer
    /// that a UI shows. May take long, and is called from one task at a time.
    footerFn: *const fn (ctx: ?*anyopaque, arena: Allocator, status: Status) ?[]const Row,
    /// The top and the bottom border of the editor for `status`, like `footerFn`.
    editorFn: *const fn (ctx: ?*anyopaque, arena: Allocator, status: Status) ?[2]Row,

    /// Makes the widgets of jig.
    pub const builtin: Source = .{ .footerFn = builtinFooter, .editorFn = builtinEditor };

    pub fn footer(self: Source, arena: Allocator, status: Status) ?[]const Row {
        return self.footerFn(self.ctx, arena, status);
    }

    pub fn editor(self: Source, arena: Allocator, status: Status) ?[2]Row {
        return self.editorFn(self.ctx, arena, status);
    }

    fn builtinFooter(_: ?*anyopaque, arena: Allocator, status: Status) ?[]const Row {
        return defaultFooter(arena, status) catch null;
    }

    fn builtinEditor(_: ?*anyopaque, arena: Allocator, status: Status) ?[2]Row {
        return defaultEditor(arena, status) catch null;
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

/// The footer of jig, in two rows. The first has the working directory. The
/// second has the tokens and the cost of the session, such as
/// `↑12k ↓1.2k R8.3k $0.012`, and how full the context is, such as
/// `4.3%/1M`, in a role that warns when it is nearly full; and at the right
/// `MODEL • LEVEL`. Leaves out a count and a cost of zero, and what is
/// unknown.
pub fn defaultFooter(arena: Allocator, status: Status) Allocator.Error![]const Row {
    const first = try arena.dupe(content.Content, &.{try content.text(arena, status.cwd)});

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
        try std.fmt.allocPrint(arena, "{s} • {t}", .{ status.model, level })
    else
        status.model;
    const second = try arena.dupe(content.Content, &.{ used.items, try content.text(arena, model) });
    return arena.dupe(Row, &.{ first, second });
}

/// The borders of the editor of jig. The top one has ` ⣶ Working ` at the
/// left while a run goes on, the spinner animated, and at the right the key
/// and the label of each action that has a key, such as
/// ` alt+b run in background · esc interrupt `. The bottom one is empty.
pub fn defaultEditor(arena: Allocator, status: Status) Allocator.Error![2]Row {
    const working: content.Content = if (status.working)
        try content.spans(arena, &.{ .{ .text = " " }, .{ .text = "", .style = .{ .spinner = true } }, .{ .text = " Working " } })
    else
        try content.text(arena, "");
    var hints: std.Io.Writer.Allocating = .init(arena);
    for (status.actions) |action| {
        const key = action.key orelse continue;
        hints.writer.writeAll(if (hints.written().len == 0) " " else " \u{b7} ") catch return error.OutOfMemory;
        hints.writer.print("{s} {s}", .{ key, action.label }) catch return error.OutOfMemory;
    }
    if (hints.written().len > 0) hints.writer.writeByte(' ') catch return error.OutOfMemory;
    const top = try arena.dupe(content.Content, &.{ working, try content.text(arena, hints.written()) });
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
    if (status.cost) |cost| if (cost > 0) {
        if (!first) try writer.writeByte(' ');
        try writer.print("${d:.3}", .{cost});
    };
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
    .cost = 0.0123,
    .context = .{ .tokens = 45_000, .window = 1_048_576 },
};

test "the footer of jig shows the directory, then what the session used and how full the context is, with the model and the level at the right" {
    try expectRows(&.{ &.{"/work"}, &.{ "", "fake/model" } }, .{ .model = "fake/model", .cwd = "/work" });
    // The actions are in the editor.
    var acting = sample;
    acting.actions = &.{.{ .name = "interrupt", .label = "interrupt", .key = "esc" }};
    try expectRows(&.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012 4.3%/1M", "fake/model" } }, acting);
    try expectRows(&.{ &.{"/work"}, &.{ "", "fake/model • high" } }, .{ .model = "fake/model", .level = .high, .cwd = "/work" });
    try expectRows(&.{ &.{"/work"}, &.{ "↑12k ↓1.2k R8.3k $0.012 4.3%/1M", "fake/model" } }, sample);

    // A count of zero, an unknown cost and an unknown context are left out.
    var status = sample;
    status.usage = .{ .output = 7, .cache_write = 2_000_000 };
    status.cost = null;
    status.context = null;
    try expectRows(&.{ &.{"/work"}, &.{ "↓7 W2M", "fake/model" } }, status);
    status.usage = .{};
    status.cost = 0;
    status.context = sample.context;
    try expectRows(&.{ &.{"/work"}, &.{ "4.3%/1M", "fake/model" } }, status);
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

test "the editor of jig shows a spinner while a run goes on, and the key and the label of each action with a key at the right" {
    try expectEditor(&.{ "", "" }, sample);
    var status = sample;
    status.working = true;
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
    try testing.expect(working[1].style.spinner and !working[0].style.spinner);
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

test "a status takes the session and the context from a usage report, and no context from a model of unknown size" {
    var report: protocol.core.UsageReport = .{
        .request = .{},
        .request_cost = null,
        .session = .{ .input = 5 },
        .session_cost = 0.5,
        .context_tokens = 9,
        .context_window = 100,
    };
    const status: Status = .init("m", .low, "/", report);
    try testing.expectEqual(@as(u64, 5), status.usage.input);
    try testing.expectEqual(@as(?f64, 0.5), status.cost);
    try testing.expectEqual(Status.Context{ .tokens = 9, .window = 100 }, status.context.?);
    report.context_window = 0;
    try testing.expectEqual(null, Status.init("m", null, "/", report).context);
    try testing.expectEqual(provider.Usage{}, Status.init("m", null, "/", null).usage);
}

test "the cache hit rate is the part of the prompt tokens that a cache gave" {
    try testing.expectEqual(null, cacheHit(.{ .output = 5 }));
    try testing.expectEqual(@as(?f64, 0.75), cacheHit(.{ .input = 20, .cache_read = 75, .cache_write = 5, .output = 400 }));
}

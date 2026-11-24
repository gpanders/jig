//! Default TUI footer rows and editor borders.

const std = @import("std");

const content = @import("../ui/content.zig");
const ui_status = @import("../ui/status.zig");

const Allocator = std.mem.Allocator;
const Status = ui_status.Status;
const writeTokens = ui_status.writeTokens;

/// Segments laid out across one row.
pub const Row = []const content.Content;

/// The footer: cwd on row 1, followed by usage, cost, context and model.
/// Omits unknown values and zero usage or cost.
pub fn footer(arena: Allocator, status: Status) Allocator.Error![]const Row {
    const first = try arena.dupe(
        content.Content,
        &.{try content.text(arena, try tildePath(arena, status.cwd, status.home))},
    );

    var used: std.ArrayList(content.Span) = try .initCapacity(arena, 3);
    var out: std.Io.Writer.Allocating = .init(arena);
    writeTotals(&out.writer, status) catch return error.OutOfMemory;
    if (out.written().len > 0) used.appendAssumeCapacity(.{ .text = out.written() });
    if (status.context) |context| {
        std.debug.assert(context.window > 0);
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

/// Default editor borders: activity and available action keys on top, empty on
/// bottom.
pub fn borders(arena: Allocator, status: Status) Allocator.Error![2]Row {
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

const testing = std.testing;

fn expectRows(expected: []const []const []const u8, status: Status) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = try footer(arena, status);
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

test "the footer shows cwd, usage, context fullness, model and level" {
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

test "the footer shows the home directory as ~" {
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
    const made = try borders(arena, status);
    try testing.expectEqual(top.len, made[0].len);
    for (top, made[0]) |text, segment| {
        try testing.expectEqualStrings(text, try content.plain(arena, segment));
    }
    try testing.expectEqual(@as(usize, 0), made[1].len);
}

test "the top border shows a spinner with activity on left and bound actions on right" {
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
    const working = (try borders(arena_state.allocator(), status))[0][0];
    try testing.expectEqual(@as(usize, 3), working.len);
    try testing.expect(working[1].style.spinner != null and working[0].style.spinner == null);
    const hints = (try borders(arena_state.allocator(), status))[0][1];
    for (hints) |span| try testing.expectEqual(content.Role.hint, span.style.role);

    status.activity = .{ .text = "Downloading model catalog", .progress = 45 };
    try expectEditor(&.{ "  Downloading model catalog (45%) ", " alt+x stop · esc interrupt " }, status);
}

test "the footer warns about a context that is nearly full with the role of the percent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { u64, content.Role }{ .{ 45_000, .normal }, .{ 800_000, .warning }, .{ 1_000_000, .err } }) |case| {
        var status = sample;
        status.context.?.tokens = case[0];
        const used = (try footer(arena_state.allocator(), status))[1][0];
        try testing.expectEqual(case[1], used[used.len - 1].style.role);
        try testing.expectEqual(content.Role.normal, used[0].style.role);
    }
}

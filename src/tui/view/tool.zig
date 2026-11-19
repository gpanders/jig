//! Lays out a tool call: its row, and once it is open, its call and its
//! result. The core renders each call and result into blocks, so the view
//! knows nothing about what a tool says.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const content = @import("../../ui/content.zig");
const Block = content.Block;
const Theme = @import("theme.zig").Theme;
const transcripts = @import("../transcript.zig");
const view_text = @import("text.zig");
const Prefixed = view_text.Prefixed;
const Column = view_text.Column;
const text = view_text.text;
const layout = view_text.layout;
const segmentsOf = view_text.segmentsOf;

const testing = std.testing;
const cellAt = @import("testing.zig").cellAt;

/// A tool call: one row while it is collapsed, and the expanded call and its
/// result behind a gutter once it is open, also while it runs. A failed call that is collapsed
/// also shows the first line of its error. A running call shows how long it
/// has run at `now_ms`, in Unix milliseconds. A call of a subagent is
/// indented under the call that started the subagent.
pub fn widget(arena: std.mem.Allocator, tool: *const transcripts.ToolResult, theme: *const Theme, now_ms: i64) std.mem.Allocator.Error!vxfw.Widget {
    const own = try callWidget(arena, tool, theme, now_ms);
    if (tool.parent == null) return own;
    const indented = try arena.create(Prefixed);
    indented.* = .{ .prefix = "    ", .style = theme.decoration, .child = own };
    return indented.widget();
}

fn callWidget(arena: std.mem.Allocator, tool: *const transcripts.ToolResult, theme: *const Theme, now_ms: i64) std.mem.Allocator.Error!vxfw.Widget {
    const header = try arena.create(Header);
    header.* = .{ .tool = tool, .theme = theme, .now_ms = now_ms };
    var body: std.ArrayList(vxfw.Widget) = .empty;
    if (tool.open) {
        if (tool.call_expanded.runs.len > 0) {
            if (try layout(arena, tool.call_expanded, theme)) |call| try body.append(arena, call);
        } else if (longCall(tool)) {
            // The row shows only the first line of a long call.
            if (try layout(arena, tool.call, theme)) |call| try body.append(arena, call);
        }
        if (try layout(arena, tool.expanded, theme)) |expanded| try body.append(arena, expanded);
    } else if (tool.state == .failed) {
        const first = std.mem.sliceTo(tool.expanded.text, '\n');
        if (first.len > 0) {
            const segments = try arena.dupe(vaxis.Segment, &.{.{ .text = first, .style = theme.role(.err) }});
            try body.append(arena, try text(arena, segments, .{}, true));
        }
    }
    if (body.items.len == 0) {
        return header.widget();
    }
    const column = try arena.create(Column);
    column.* = .{ .children = body.items };
    const gutter = try arena.create(Prefixed);
    gutter.* = .{ .prefix = "  │ ", .style = theme.decoration, .child = column.widget() };
    const whole = try arena.create(Column);
    whole.* = .{ .children = try arena.dupe(vxfw.Widget, &.{ header.widget(), gutter.widget() }) };
    return whole.widget();
}

fn longCall(tool: *const transcripts.ToolResult) bool {
    return std.mem.indexOfScalar(u8, tool.call.text, '\n') != null or tool.call.text.len > 60;
}

/// Whether opening the call shows more than its row.
pub fn expandable(tool: *const transcripts.ToolResult) bool {
    return tool.call_expanded.runs.len > 0 or longCall(tool) or tool.expanded.runs.len > 0;
}

/// The row of a tool call: a mark for its state, its name, the first line of
/// the call cut to fit, and the summary after it.
const Header = struct {
    tool: *const transcripts.ToolResult,
    theme: *const Theme,
    now_ms: i64,

    fn widget(self: *const Header) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Header = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn draw(self: *const Header, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const arena = ctx.arena;
        const tool = self.tool;
        const theme = self.theme;
        var segments: std.ArrayList(vaxis.Segment) = .empty;
        const mark: vaxis.Segment = switch (tool.state) {
            .running => .{ .text = "\u{25cb}", .style = theme.running },
            .ok => .{ .text = "✓", .style = theme.done },
            .failed => .{ .text = "✗", .style = theme.failed },
        };
        try segments.appendSlice(arena, &.{
            mark,
            .{ .text = " " },
            .{ .text = tool.name, .style = theme.tool_name },
            .{ .text = "  " },
        });
        var used: usize = 0;
        for (segments.items) |segment| used += ctx.stringWidth(segment.text);

        const summary = if (tool.state == .running and tool.started_ms != null)
            try arena.dupe(vaxis.Segment, &.{
                .{
                    .text = try elapsed(arena, self.now_ms - tool.started_ms.?),
                    .style = theme.role(.muted),
                },
            })
        else
            try segmentsOf(arena, try oneLine(arena, tool.summary), theme);
        var summary_width: usize = 0;
        for (summary) |segment| summary_width += ctx.stringWidth(segment.text);

        const expander = expander: {
            const segment: vaxis.Segment = if (expandable(tool))
                .{ .text = if (tool.open) " ▾" else " ▸", .style = theme.decoration }
            else
                .{
                    .text = "",
                };

            used += ctx.stringWidth(segment.text);

            break :expander segment;
        };

        const room = @as(usize, width) -| used -| if (summary_width > 0) summary_width + 2 else 0;

        var call_width: usize = 0;
        const call = try oneLine(arena, tool.call);
        const call_start = segments.items.len;
        for (try segmentsOf(arena, call, theme)) |segment| {
            const fitted = fit(ctx, segment.text, room -| call_width);
            if (fitted.len == 0) break;
            try segments.append(arena, .{
                .text = fitted,
                .style = segment.style,
                .link = segment.link,
            });
            call_width += ctx.stringWidth(fitted);
        }
        const cut = call.text.len < tool.call.text.len or call_width < ctx.stringWidth(call.text);
        if (cut and room > 0) {
            while (call_width + 1 > room and segments.items.len > call_start) {
                const last = &segments.items[segments.items.len - 1];
                const last_width = ctx.stringWidth(last.text);
                const over = call_width + 1 - room;
                if (last_width <= over) {
                    call_width -= last_width;
                    _ = segments.pop();
                } else {
                    last.text = fit(ctx, last.text, last_width - over);
                    call_width -= last_width - ctx.stringWidth(last.text);
                }
            }
            try segments.append(arena, .{ .text = "…", .style = theme.decoration });
            call_width += 1;
        }

        try segments.append(arena, expander);

        if (summary_width > 0 and used + call_width + 2 + summary_width <= width) {
            try segments.append(arena, .{ .text = "  " });
            try segments.appendSlice(arena, summary);
        }

        const rich = try arena.create(vxfw.RichText);
        rich.* = .{ .text = segments.items, .softwrap = false, .width_basis = .parent };
        return rich.widget().draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
    }
};

/// A duration for a person: "3s", "1m 05s", "2h 01m".
fn elapsed(arena: std.mem.Allocator, ms: i64) std.mem.Allocator.Error![]const u8 {
    const seconds: u64 = @intCast(@max(ms, 0) / std.time.ms_per_s);
    if (seconds < 60) return std.fmt.allocPrint(arena, "{d}s", .{seconds});
    if (seconds < 3600) return std.fmt.allocPrint(arena, "{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 });
    return std.fmt.allocPrint(arena, "{d}h {d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 });
}

/// The first line of the block.
fn oneLine(arena: std.mem.Allocator, block: Block) std.mem.Allocator.Error!Block {
    const end = std.mem.indexOfScalar(u8, block.text, '\n') orelse return block;
    var runs: std.ArrayList(Block.Run) = .empty;
    for (block.runs) |run| {
        if (run.start >= end) break;
        try runs.append(arena, .{ .start = run.start, .len = @min(run.len, @as(u32, @intCast(end)) - run.start), .style = run.style });
    }
    return .{ .text = block.text[0..end], .runs = runs.items };
}

/// The longest start of `text` that is at most `columns` wide.
fn fit(ctx: vxfw.DrawContext, text_in: []const u8, columns: usize) []const u8 {
    if (ctx.stringWidth(text_in) <= columns) {
        return text_in;
    }
    var iterator = ctx.graphemeIterator(text_in);
    var width: usize = 0;
    var end: usize = 0;
    while (iterator.next()) |grapheme| {
        const bytes = grapheme.bytes(text_in);
        const next = width + ctx.stringWidth(bytes);
        if (next > columns) break;
        width = next;
        end = grapheme.start + grapheme.len;
    }
    return text_in[0..end];
}

fn context(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .cell_size = .{},
    };
}

const default_theme = &@import("theme.zig").default;

/// A tool call that the model's transcript owns, for a test.
const TestTool = struct {
    tool: transcripts.ToolResult,
    now_ms: i64 = 0,

    fn init(arena: std.mem.Allocator, state: transcripts.State, call: []const u8, summary: []const content.Span, expanded: []const u8, open: bool) !TestTool {
        return .{ .tool = .{
            .id = "call",
            .name = "bash",
            .state = state,
            .call = try .init(arena, &.{.{ .text = call }}),
            .summary = try .init(arena, summary),
            .expanded = try .init(arena, &.{.{ .text = expanded }}),
            .open = open,
        } };
    }

    fn draw(self: *const TestTool, arena: std.mem.Allocator, width: u16) !vxfw.Surface {
        var ctx = context(arena);
        ctx.max.width = width;
        return (try widget(arena, &self.tool, default_theme, self.now_ms)).draw(ctx);
    }
};

fn rowText(arena: std.mem.Allocator, surface: vxfw.Surface, row: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < surface.size.width) {
        const cell = cellAt(surface, col, row) orelse {
            try out.append(arena, ' ');
            col += 1;
            continue;
        };
        try out.appendSlice(arena, cell.char.grapheme);
        col += @max(cell.char.width, 1);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

test "a collapsed call is one row: the mark of its state, the name, the call and the summary after it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const done = try TestTool.init(arena, .ok, "echo hi", &.{.{ .text = "1.23s", .style = .{ .role = .muted } }}, "hi", false);
    const surface = try done.draw(arena, 30);
    try testing.expectEqual(@as(u16, 1), surface.size.height);
    try testing.expectEqualStrings("\u{2713} bash  echo hi \u{25b8}  1.23s", try rowText(arena, surface, 0));
    try testing.expectEqual(default_theme.done.fg, cellAt(surface, 0, 0).?.style.fg);
    try testing.expect(cellAt(surface, 2, 0).?.style.bold);
    try testing.expect(!cellAt(surface, 8, 0).?.style.bold);
    try testing.expect(cellAt(surface, 19, 0).?.style.dim);

    const running = try TestTool.init(arena, .running, "sleep 9", &.{}, "", false);
    try testing.expectEqualStrings("\u{25cb} bash  sleep 9", try rowText(arena, try running.draw(arena, 30), 0));
}

test "a running call shows how long it has run, in place of the summary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var running = try TestTool.init(arena, .running, "sleep 9", &.{}, "", false);
    // Not started yet: the model is still writing the call, or an earlier one runs.
    try testing.expectEqualStrings("\u{25cb} bash  sleep 9", try rowText(arena, try running.draw(arena, 30), 0));

    running.tool.started_ms = 10_000;
    const cases = [_]struct { i64, []const u8 }{
        .{ 13_900, "3s" },
        .{ 75_000, "1m 05s" },
        .{ 10_000 + 2 * std.time.ms_per_hour + 61_000, "2h 01m" },
    };
    for (cases) |case| {
        running.now_ms = case[0];
        const row = try rowText(arena, try running.draw(arena, 30), 0);
        errdefer std.debug.print("{s}\n", .{row});
        try testing.expect(std.mem.endsWith(u8, row, case[1]));
    }
    const surface = try running.draw(arena, 30);
    try testing.expect(cellAt(surface, 17, 0).?.style.dim);
}

test "a call too long for its row ends in an ellipsis and keeps the summary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const long = try TestTool.init(arena, .ok, "grep -rn needle src docs build.zig", &.{.{ .text = "2s" }}, "", false);
    try testing.expectEqualStrings("\u{2713} bash  grep -rn nee\u{2026}  2s", try rowText(arena, try long.draw(arena, 25), 0));

    // A call of more lines shows its first line and an ellipsis.
    const lines = try TestTool.init(arena, .ok, "cd src\nls", &.{}, "", false);
    try testing.expectEqualStrings("\u{2713} bash  cd src\u{2026} \u{25b8}", try rowText(arena, try lines.draw(arena, 25), 0));
}

test "an open call shows its whole call and its result behind a gutter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const short = try TestTool.init(arena, .ok, "seq 2", &.{}, "1\n2", true);
    const surface = try short.draw(arena, 20);
    try testing.expectEqual(@as(u16, 3), surface.size.height);
    try testing.expectEqualStrings("\u{2713} bash  seq 2 \u{25be}", try rowText(arena, surface, 0));
    try testing.expectEqualStrings("  \u{2502} 1", try rowText(arena, surface, 1));
    try testing.expectEqualStrings("  \u{2502} 2", try rowText(arena, surface, 2));
    try testing.expect(cellAt(surface, 2, 1).?.style.dim);

    const lines = try TestTool.init(arena, .ok, "cd src\nls", &.{}, "a.zig", true);
    const both = try lines.draw(arena, 20);
    try testing.expectEqualStrings("  \u{2502} cd src", try rowText(arena, both, 1));
    try testing.expectEqualStrings("  \u{2502} ls", try rowText(arena, both, 2));
    try testing.expectEqualStrings("  \u{2502} a.zig", try rowText(arena, both, 3));
}

test "a failed call shows the first line of its error while collapsed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const failed = try TestTool.init(arena, .failed, "cat x", &.{}, "x: FileNotFound\ntrace", false);
    const surface = try failed.draw(arena, 30);
    try testing.expectEqual(@as(u16, 2), surface.size.height);
    try testing.expectEqualStrings("\u{2717} bash  cat x \u{25b8}", try rowText(arena, surface, 0));
    try testing.expectEqual(default_theme.failed.fg, cellAt(surface, 0, 0).?.style.fg);
    try testing.expectEqualStrings("  \u{2502} x: FileNotFound", try rowText(arena, surface, 1));
    try testing.expectEqual(default_theme.role(.err).fg, cellAt(surface, 4, 1).?.style.fg);
}

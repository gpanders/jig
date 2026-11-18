//! Lays out styled text, such as what a tool's renderers returned. The core
//! renders each call and result into blocks, so the view knows nothing about
//! what a tool says.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const content = @import("../ui/content.zig");
const Block = content.Block;
const Theme = @import("theme.zig").Theme;
const transcripts = @import("../transcript.zig");

const testing = std.testing;
const cellAt = @import("testing.zig").cellAt;

/// The look of a styled span in a theme.
pub fn styleOf(theme: *const Theme, style: content.Style) vaxis.Style {
    var out = theme.role(style.role);
    out.bold = out.bold or style.bold;
    out.italic = out.italic or style.italic;
    return out;
}

fn segmentsOf(arena: std.mem.Allocator, block: Block, theme: *const Theme) std.mem.Allocator.Error![]vaxis.Segment {
    const segments = try arena.alloc(vaxis.Segment, block.runs.len);
    for (block.runs, segments) |run, *segment| {
        segment.* = .{ .text = block.slice(run), .style = styleOf(theme, run.style) };
    }
    return segments;
}

/// The block, or null when it is empty. A newline starts a new line, and
/// each line wraps at the width it is given.
pub fn layout(arena: std.mem.Allocator, block: Block, theme: *const Theme) std.mem.Allocator.Error!?vxfw.Widget {
    if (block.runs.len == 0) {
        return null;
    }
    return try text(arena, try segmentsOf(arena, block, theme), .{}, true);
}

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
fn expandable(tool: *const transcripts.ToolResult) bool {
    return tool.call_expanded.runs.len > 0 or longCall(tool) or tool.expanded.runs.len > 0;
}

/// The row of a tool call: a mark for its state, its name, the first line of
/// the call cut to fit, and the summary at the right.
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
            .running => .{ .text = "•", .style = theme.running },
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
            const gap = width - used - call_width - summary_width;
            const spaces = try arena.alloc(u8, gap);
            @memset(spaces, ' ');
            try segments.append(arena, .{ .text = spaces });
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

/// A child drawn right of a prefix, which either repeats on each row or sits
/// on the first row only.
pub const Prefixed = struct {
    prefix: []const u8,
    style: vaxis.Style = .{},
    /// Whether the prefix repeats on each row.
    repeat: bool = true,
    child: vxfw.Widget,

    pub fn widget(self: *const Prefixed) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Prefixed = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Prefixed, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const columns: u16 = @intCast(@min(ctx.stringWidth(self.prefix), width));
        const child = try self.child.draw(ctx.withConstraints(
            .{ .width = width - columns, .height = 0 },
            .{ .width = width - columns, .height = ctx.max.height },
        ));
        const height = child.size.height;
        if (height == 0) {
            return vxfw.Surface.empty(self.widget());
        }
        const gutter_height: u16 = if (self.repeat) height else 1;
        const gutter_width = @max(columns, 1);
        // A surface holds at most 65535 cells, so a tall gutter is drawn in bands.
        const band_rows: u16 = @max(1, std.math.maxInt(u16) / gutter_width);
        const bands: usize = std.math.divCeil(u16, gutter_height, band_rows) catch unreachable;
        const children = try ctx.arena.alloc(vxfw.SubSurface, bands + 1);
        for (children[0..bands], 0..) |*band, index| {
            const row: u16 = @intCast(index * band_rows);
            const gutter = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = gutter_width, .height = @min(band_rows, gutter_height - row) });
            for (0..gutter.size.height) |offset| {
                var col: u16 = 0;
                var iterator = ctx.graphemeIterator(self.prefix);
                while (iterator.next()) |grapheme| {
                    if (col >= columns) break;
                    const bytes = grapheme.bytes(self.prefix);
                    const cell_width: u8 = @intCast(@max(ctx.stringWidth(bytes), 1));
                    gutter.writeCell(col, @intCast(offset), .{ .char = .{ .grapheme = bytes, .width = cell_width }, .style = self.style });
                    col += cell_width;
                }
            }
            band.* = .{ .origin = .{ .row = row, .col = 0 }, .surface = gutter };
        }
        children[bands] = .{ .origin = .{ .row = 0, .col = columns }, .surface = child };
        return .{ .size = .{ .width = width, .height = height }, .widget = self.widget(), .buffer = &.{}, .children = children };
    }
};

/// A vxfw surface holds at most 65535 cells, so long text is drawn as a column
/// of chunks. A chunk ends after 32 lines or once it passes 8 KiB, so it holds
/// at most about 16 KiB, which stays under the limit up to about 1500 columns.
const chunk_lines = 32;
const chunk_bytes = 8 * 1024;

/// The segments as one column of text that fills the width it is given.
pub fn text(
    arena: std.mem.Allocator,
    segments: []const vaxis.Segment,
    base: vaxis.Style,
    softwrap: bool,
) std.mem.Allocator.Error!vxfw.Widget {
    var chunks: std.ArrayList(vxfw.Widget) = .empty;
    var current: std.ArrayList(vaxis.Segment) = .empty;
    var lines: usize = 0;
    var bytes: usize = 0;
    var line_bytes: usize = 0;
    for (segments) |segment| {
        var rest = segment.text;
        while (rest.len > 0) {
            const window = rest[0..@min(rest.len, chunk_bytes - line_bytes + 1)];
            const end = if (std.mem.indexOfScalar(u8, window, '\n')) |n| n + 1 else rest.len;
            if (line_bytes + end > chunk_bytes) {
                // Only a line longer than a whole chunk is cut.
                var cut = chunk_bytes - line_bytes;
                while (cut > 0 and rest[cut] & 0xc0 == 0x80) cut -= 1;
                if (cut == 0 and line_bytes == 0) {
                    cut = chunk_bytes;
                }
                try current.append(arena, .{ .text = rest[0..cut], .style = segment.style, .link = segment.link });
                rest = rest[cut..];
                line_bytes = 0;
            } else {
                const newline = rest[end - 1] == '\n';
                try current.append(arena, .{ .text = rest[0..end], .style = segment.style, .link = segment.link });
                bytes += end;
                rest = rest[end..];
                if (!newline) {
                    line_bytes += end;
                    continue;
                }
                line_bytes = 0;
                lines += 1;
                if (lines < chunk_lines and bytes < chunk_bytes) {
                    continue;
                }
            }
            try chunks.append(arena, try richText(arena, try current.toOwnedSlice(arena), base, softwrap));
            lines = 0;
            bytes = 0;
        }
    }
    if (current.items.len > 0 or chunks.items.len == 0) {
        try chunks.append(arena, try richText(arena, current.items, base, softwrap));
    }
    if (chunks.items.len == 1) {
        return chunks.items[0];
    }
    const column = try arena.create(Column);
    column.* = .{ .children = chunks.items };
    return column.widget();
}

fn richText(arena: std.mem.Allocator, segments: []const vaxis.Segment, base: vaxis.Style, softwrap: bool) std.mem.Allocator.Error!vxfw.Widget {
    const rich = try arena.create(vxfw.RichText);
    rich.* = .{ .text = segments, .base_style = base, .softwrap = softwrap, .width_basis = .parent };
    return rich.widget();
}

/// Widgets stacked top to bottom at the full width.
pub const Column = struct {
    children: []const vxfw.Widget,

    pub fn widget(self: *const Column) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Column = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    /// Leaves room in a u16 height for the rows that a transcript item adds.
    const max_rows = std.math.maxInt(u16) - 3;

    /// Draws the children until the height limit, or `max_rows` without one.
    pub fn draw(self: *const Column, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const limit = @min(ctx.max.height orelse max_rows, max_rows);
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        var height: u16 = 0;
        for (self.children) |child| {
            if (height == limit) {
                break;
            }
            const surface = try child.draw(ctx.withConstraints(
                .{ .width = width, .height = 0 },
                .{ .width = width, .height = limit - height },
            ));
            try children.append(ctx.arena, .{ .origin = .{ .row = height, .col = 0 }, .surface = surface });
            height += surface.size.height;
        }
        if (height == 0) {
            return vxfw.Surface.empty(self.widget());
        }
        return .{
            .size = .{ .width = width, .height = height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }
};

fn context(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .cell_size = .{},
    };
}

const default_theme = &@import("theme.zig").default;

test "a block takes the style of each run's role from the theme" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const block: Block = try .init(arena, &.{
        .{ .text = "gone", .style = .{ .bold = true, .role = .removed } },
        .{ .text = "\nkept" },
    });
    const surface = try (try layout(arena, block, default_theme)).?.draw(context(arena));

    try testing.expectEqual(@as(u16, 2), surface.size.height);
    const removed = surface.readCell(0, 0).style;
    try testing.expect(removed.bold);
    try testing.expectEqual(default_theme.role(.removed).fg, removed.fg);
    try testing.expectEqual(vaxis.Color.default, surface.readCell(0, 1).style.fg);
    try testing.expectEqualStrings("k", surface.readCell(0, 1).char.grapheme);
}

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

test "a collapsed call is one row: the mark of its state, the name, the call and the summary at the right" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const done = try TestTool.init(arena, .ok, "echo hi", &.{.{ .text = "1.23s", .style = .{ .role = .muted } }}, "hi", false);
    const surface = try done.draw(arena, 30);
    try testing.expectEqual(@as(u16, 1), surface.size.height);
    try testing.expectEqualStrings("\u{2713} bash  echo hi \u{25b8}        1.23s", try rowText(arena, surface, 0));
    try testing.expectEqual(default_theme.done.fg, cellAt(surface, 0, 0).?.style.fg);
    try testing.expect(cellAt(surface, 2, 0).?.style.bold);
    try testing.expect(!cellAt(surface, 8, 0).?.style.bold);
    try testing.expect(cellAt(surface, 25, 0).?.style.dim);

    const running = try TestTool.init(arena, .running, "sleep 9", &.{}, "", false);
    try testing.expectEqualStrings("\u{2022} bash  sleep 9", try rowText(arena, try running.draw(arena, 30), 0));
}

test "a running call shows how long it has run, in place of the summary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var running = try TestTool.init(arena, .running, "sleep 9", &.{}, "", false);
    // Not started yet: the model is still writing the call, or an earlier one runs.
    try testing.expectEqualStrings("\u{2022} bash  sleep 9", try rowText(arena, try running.draw(arena, 30), 0));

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
    try testing.expect(cellAt(surface, 29, 0).?.style.dim);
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

test "an empty block draws nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(try layout(arena, .{}, default_theme) == null);
}

test "an empty column draws nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const column: Column = .{ .children = &.{} };
    try testing.expectEqual(@as(u16, 0), (try column.draw(context(arena))).size.height);
}

test "a gutter taller than one surface is drawn in bands" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    // Two cells for each of 40_000 rows is more cells than a surface holds.
    var lines: std.ArrayList(u8) = .empty;
    for (0..40_000) |_| try lines.appendSlice(arena, "a\n");
    const body = try text(arena, &.{.{ .text = lines.items }}, .{}, true);
    const gutter = try arena.create(Prefixed);
    gutter.* = .{ .prefix = "\u{2502} ", .child = body };

    var ctx = context(arena);
    ctx.max.width = 10;
    const surface = try gutter.widget().draw(ctx);
    try testing.expectEqual(@as(u16, 40_000), surface.size.height);
    try testing.expectEqualStrings("\u{2502}", cellAt(surface, 0, 39_999).?.char.grapheme);
}

//! One row of a widget: the segments that the core set, spread evenly over
//! the width.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const content = @import("../../ui/content.zig");
const Block = content.Block;
const Theme = @import("theme.zig").Theme;
const themes = @import("theme.zig");
const styleOf = @import("text.zig").styleOf;
const merge = @import("theme.zig").merge;

const spaces: [16]u8 = @splat(' ');

/// The least room between two segments.
const gap = 2;

/// How a row looks around its segments.
pub const Frame = struct {
    /// What fills the cells that no segment takes, one cell wide. Null for
    /// nothing.
    fill: ?[]const u8 = null,
    /// Cells of fill at each end that no segment takes.
    pad: u16 = 0,
    /// The time, in Unix milliseconds, that picks the frame of a spinner.
    now_ms: i64 = 0,
    /// The look of the fill and of the segments that bring no color.
    style: vaxis.Style = .{},
};

const Piece = struct {
    text: []const vaxis.Segment,
    width: u16,
};

/// Lays out `segments` across `width` cells: 1 segment left-aligned, 2 at the
/// edges, 3+ evenly spaced. Empty segments reserve their slot. Overflowing
/// segments drop from the right; an overflowing first segment truncates. Shows
/// only each segment's first line.
pub fn row(
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    full: u16,
    segments: []const Block,
    frame: Frame,
) std.mem.Allocator.Error!vxfw.Surface {
    const arena = ctx.arena;
    const pad = @min(frame.pad, full / 2);
    const width = full - 2 * pad;
    var pieces: std.ArrayList(Piece) = try .initCapacity(arena, segments.len);
    var total: usize = 0;
    for (segments) |segment| {
        const piece = try pieceOf(ctx, theme, segment, frame.now_ms, frame.style);
        pieces.appendAssumeCapacity(piece);
        total += piece.width;
    }
    while (pieces.items.len > 1 and total + gap * (pieces.items.len - 1) > width) {
        total -= pieces.pop().?.width;
    }

    var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(arena, pieces.items.len);
    const count = pieces.items.len;
    const free: usize = width -| total;
    var col: usize = pad;
    for (pieces.items, 0..) |piece, index| {
        const shown: u16 = @min(piece.width, width);
        if (shown > 0) {
            children.appendAssumeCapacity(.{
                .origin = .{ .row = 0, .col = @intCast(col) },
                .surface = try draw(ctx, piece.text, shown),
            });
        }
        // The room that is left goes between the segments, and what does not divide goes to the first ones.
        const between = count - 1;
        const share = if (between == 0) 0 else free / between + @intFromBool(index < free % between);
        col += shown + share;
    }
    var surface: vxfw.Surface = .{
        .size = .{ .width = full, .height = 1 },
        .widget = owner,
        .buffer = &.{},
        .children = children.items,
    };
    if (frame.fill) |fill| {
        surface.buffer = (try vxfw.Surface.init(arena, owner, surface.size)).buffer;
        @memset(surface.buffer, .{ .char = .{ .grapheme = fill, .width = 1 }, .style = frame.style });
    }
    return surface;
}

fn draw(ctx: vxfw.DrawContext, text: []const vaxis.Segment, width: u16) std.mem.Allocator.Error!vxfw.Surface {
    const rich = try ctx.arena.create(vxfw.RichText);
    rich.* = .{ .text = text, .softwrap = false, .overflow = .clip, .width_basis = .parent };
    return rich.widget().draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
}

fn blank(arena: std.mem.Allocator, width: usize) std.mem.Allocator.Error![]const u8 {
    if (width <= spaces.len) return spaces[0..width];
    const room = try arena.alloc(u8, width);
    @memset(room, ' ');
    return room;
}

fn pieceOf(
    ctx: vxfw.DrawContext,
    theme: *const Theme,
    block: Block,
    now_ms: i64,
    base: vaxis.Style,
) std.mem.Allocator.Error!Piece {
    // A spinner can take two segments: its frame, and the room it pads.
    var text: std.ArrayList(vaxis.Segment) = try .initCapacity(ctx.arena, 2 * block.runs.len);
    var width: usize = 0;
    for (block.runs) |run| {
        const style = merge(base, styleOf(theme, run.style));
        if (run.style.spinner) |spin| {
            const frames = block.slice(run);
            const shown = content.frameAt(frames, spin, now_ms);
            // Each frame takes the room of the widest, so the text after it stays put.
            var widest: usize = 0;
            var each = std.mem.splitScalar(u8, frames, '\n');
            while (each.next()) |one| widest = @max(widest, ctx.stringWidth(one));
            text.appendAssumeCapacity(.{ .text = shown, .style = merge(style, theme.spinner) });
            const pad = widest - ctx.stringWidth(shown);
            if (pad > 0) text.appendAssumeCapacity(.{ .text = try blank(ctx.arena, pad), .style = style });
            width += widest;
            continue;
        }
        const whole = block.slice(run);
        const line = whole[0 .. std.mem.findScalar(u8, whole, '\n') orelse whole.len];
        if (line.len > 0) {
            text.appendAssumeCapacity(.{ .text = line, .style = style });
            width += ctx.stringWidth(line);
        }
        if (line.len < whole.len) break;
    }
    return .{ .text = text.items, .width = @intCast(@min(width, std.math.maxInt(u16))) };
}

const testing = std.testing;

test "spinner span renders current frame in widest-frame width" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var theme = themes.default;
    theme.spinner = .{ .fg = .{ .index = 2 } };
    const working: Block = try .init(arena, &.{ content.spinner("x\nyy", 100), .{ .text = " Working" } });
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .cell_size = .{},
    };
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };

    const surface = try row(
        ctx,
        owner,
        &theme,
        20,
        &.{working},
        .{ .now_ms = 1_000, .style = .{ .fg = .{ .index = 5 } } },
    );
    const drawn = surface.children[0].surface;

    try testing.expectEqualStrings("x", drawn.readCell(0, 0).char.grapheme);
    try testing.expectEqual(vaxis.Color{ .index = 2 }, drawn.readCell(0, 0).style.fg);
    try testing.expectEqualStrings("W", drawn.readCell(3, 0).char.grapheme);
    try testing.expectEqual(vaxis.Color{ .index = 5 }, drawn.readCell(3, 0).style.fg);

    const later = (try row(ctx, owner, &theme, 20, &.{working}, .{ .now_ms = 1_100 })).children[0].surface;
    try testing.expectEqualStrings("y", later.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("W", later.readCell(3, 0).char.grapheme);
}

test "a spinner whose frames differ widely in width keeps the text after it in place" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const theme = themes.default;
    const working: Block = try .init(
        arena,
        &.{ content.spinner("x\nyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy", 100), .{ .text = " Working" } },
    );
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 60, .height = 1 },
        .cell_size = .{},
    };
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };

    const surface = try row(ctx, owner, &theme, 60, &.{working}, .{ .now_ms = 1_000 });
    const drawn = surface.children[0].surface;
    try testing.expectEqualStrings("x", drawn.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("W", drawn.readCell(31, 0).char.grapheme);
}

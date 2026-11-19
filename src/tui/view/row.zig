//! One row of a widget: the segments that the core set, spread evenly over
//! the width.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const Block = @import("../../ui/content.zig").Block;
const Theme = @import("theme.zig").Theme;
const styleOf = @import("text.zig").styleOf;
const merge = @import("theme.zig").merge;

/// The least room between two segments.
const gap = 2;

/// How a row looks around its segments.
pub const Frame = struct {
    /// What fills the cells that no segment takes, one cell wide. Null for
    /// nothing.
    fill: ?[]const u8 = null,
    /// Cells of fill at each end that no segment takes.
    pad: u16 = 0,
    /// What a spinner span shows now, one cell wide.
    spinner: []const u8 = " ",
    /// The look of the fill and of the segments that bring no color.
    style: vaxis.Style = .{},
};

const Piece = struct {
    text: []const vaxis.Segment,
    width: u16,
};

/// Draws `segments` over `width` cells: one at the left edge, two at both
/// edges, and more with equal room between them. An empty segment keeps its
/// place. Segments that do not fit are left out, the last one first, and a
/// first one that is still too wide is cut. A segment shows its first line
/// only.
pub fn row(ctx: vxfw.DrawContext, owner: vxfw.Widget, theme: *const Theme, full: u16, segments: []const Block, frame: Frame) std.mem.Allocator.Error!vxfw.Surface {
    const arena = ctx.arena;
    const pad = @min(frame.pad, full / 2);
    const width = full - 2 * pad;
    var pieces: std.ArrayList(Piece) = try .initCapacity(arena, segments.len);
    var total: usize = 0;
    for (segments) |segment| {
        const piece = try pieceOf(ctx, theme, segment, frame.spinner, frame.style);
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

fn pieceOf(ctx: vxfw.DrawContext, theme: *const Theme, block: Block, spinner: []const u8, base: vaxis.Style) std.mem.Allocator.Error!Piece {
    var text: std.ArrayList(vaxis.Segment) = try .initCapacity(ctx.arena, block.runs.len);
    var width: usize = 0;
    for (block.runs) |run| {
        const style = merge(base, styleOf(theme, run.style));
        if (run.style.spinner) {
            text.appendAssumeCapacity(.{ .text = spinner, .style = merge(style, theme.spinner) });
            width += 1;
            continue;
        }
        const whole = block.slice(run);
        const line = whole[0 .. std.mem.indexOfScalar(u8, whole, '\n') orelse whole.len];
        if (line.len > 0) {
            text.appendAssumeCapacity(.{ .text = line, .style = style });
            width += ctx.stringWidth(line);
        }
        if (line.len < whole.len) break;
    }
    return .{ .text = text.items, .width = @intCast(@min(width, std.math.maxInt(u16))) };
}

const testing = std.testing;

test "a spinner span takes the spinner style of the theme over the style of the row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var theme = @import("theme.zig").default;
    theme.spinner = .{ .fg = .{ .index = 2 } };
    const working: Block = try .init(arena, &.{ .{ .text = "", .style = .{ .spinner = true } }, .{ .text = " Working" } });
    const ctx: vxfw.DrawContext = .{ .arena = arena, .min = .{}, .max = .{ .width = 20, .height = 1 }, .cell_size = .{} };
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };

    const surface = try row(ctx, owner, &theme, 20, &.{working}, .{ .spinner = "x", .style = .{ .fg = .{ .index = 5 } } });
    const drawn = surface.children[0].surface;

    try testing.expectEqualStrings("x", drawn.readCell(0, 0).char.grapheme);
    try testing.expectEqual(vaxis.Color{ .index = 2 }, drawn.readCell(0, 0).style.fg);
    try testing.expectEqual(vaxis.Color{ .index = 5 }, drawn.readCell(2, 0).style.fg);
}

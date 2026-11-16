//! One row of the footer: the segments that the core set, spread evenly over
//! the width, and a hint of the view at the right edge.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const Block = @import("../content.zig").Block;
const Theme = @import("theme.zig").Theme;
const styleOf = @import("tool.zig").styleOf;

/// The least room between two segments, and between the segments and the hint.
const gap = 2;

const Piece = struct {
    text: []const vaxis.Segment,
    width: u16,
};

/// Draws `segments` over `width` cells: one at the left edge, two at both
/// edges, and more with equal room between them. `hint` sits at the right
/// edge and the segments share what is left of it. Segments that do not fit
/// are left out, the last one first, and a first one that is still too wide
/// is cut. A segment shows its first line only.
pub fn row(ctx: vxfw.DrawContext, owner: vxfw.Widget, theme: *const Theme, width: u16, segments: []const Block, hint: []const u8) std.mem.Allocator.Error!vxfw.Surface {
    const arena = ctx.arena;
    var pieces: std.ArrayList(Piece) = try .initCapacity(arena, segments.len + 1);
    var total: usize = 0;
    for (segments) |segment| {
        const piece = try pieceOf(ctx, theme, segment);
        if (piece.width == 0) continue;
        pieces.appendAssumeCapacity(piece);
        total += piece.width;
    }

    var shown_hint = hint;
    var hint_width: u16 = @intCast(@min(ctx.stringWidth(hint), std.math.maxInt(u16)));
    if (hint_width >= width) {
        shown_hint = "";
        hint_width = 0;
    }
    const reserved = if (hint_width > 0 and pieces.items.len > 0) hint_width + gap else hint_width;
    const room: u16 = width -| reserved;
    while (pieces.items.len > 1 and total + gap * (pieces.items.len - 1) > room) {
        total -= pieces.pop().?.width;
    }

    var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(arena, pieces.items.len + 1);
    const count = pieces.items.len;
    const free: usize = room -| total;
    var col: usize = 0;
    for (pieces.items, 0..) |piece, index| {
        const shown: u16 = @min(piece.width, room);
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
    if (hint_width > 0) {
        const text = try arena.dupe(vaxis.Segment, &.{.{ .text = shown_hint }});
        children.appendAssumeCapacity(.{
            .origin = .{ .row = 0, .col = width - hint_width },
            .surface = try draw(ctx, text, hint_width),
        });
    }
    return .{
        .size = .{ .width = width, .height = 1 },
        .widget = owner,
        .buffer = &.{},
        .children = children.items,
    };
}

fn draw(ctx: vxfw.DrawContext, text: []const vaxis.Segment, width: u16) std.mem.Allocator.Error!vxfw.Surface {
    const rich = try ctx.arena.create(vxfw.RichText);
    rich.* = .{ .text = text, .softwrap = false, .overflow = .clip, .width_basis = .parent };
    return rich.widget().draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
}

fn pieceOf(ctx: vxfw.DrawContext, theme: *const Theme, block: Block) std.mem.Allocator.Error!Piece {
    var text: std.ArrayList(vaxis.Segment) = try .initCapacity(ctx.arena, block.runs.len);
    var width: usize = 0;
    for (block.runs) |run| {
        const whole = block.slice(run);
        const line = whole[0 .. std.mem.indexOfScalar(u8, whole, '\n') orelse whole.len];
        if (line.len > 0) {
            text.appendAssumeCapacity(.{ .text = line, .style = styleOf(theme, run.style) });
            width += ctx.stringWidth(line);
        }
        if (line.len < whole.len) break;
    }
    return .{ .text = text.items, .width = @intCast(@min(width, std.math.maxInt(u16))) };
}

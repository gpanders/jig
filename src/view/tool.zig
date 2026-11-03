//! Lays out what a tool's renderers returned. The core renders each call and
//! result into blocks, so the view knows nothing about what a tool says.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const Block = @import("../tools/content.zig").Block;

const testing = std.testing;

/// The block on the given background, or null when the block is empty. A
/// newline starts a new line, and each line wraps at the width it is given.
pub fn layout(arena: std.mem.Allocator, block: Block, background: vaxis.Style) std.mem.Allocator.Error!?vxfw.Widget {
    if (block.runs.len == 0) return null;
    const segments = try arena.alloc(vaxis.Segment, block.runs.len);
    for (block.runs, segments) |run, *segment| {
        segment.* = .{
            .text = block.slice(run),
            .style = .{
                .fg = if (run.style.color) |color| .{ .index = color } else .default,
                .bg = background.bg,
                .bold = run.style.bold,
                .italic = run.style.italic,
            },
        };
    }
    const rich = try arena.create(vxfw.RichText);
    rich.* = .{ .text = segments, .base_style = background, .width_basis = .parent };
    return rich.widget();
}

fn context(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .cell_size = .{},
    };
}

test "a block is laid out on the background the view gives it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const block: Block = try .init(arena, &.{.{ .text = "one\ntwo" }});
    const surface = try (try layout(arena, block, .{ .bg = .{ .index = 2 } })).?.draw(context(arena));

    try testing.expectEqual(@as(u16, 2), surface.size.height);
    try testing.expectEqual(@as(u8, 2), surface.readCell(0, 0).style.bg.index);
    try testing.expectEqualStrings("o", surface.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("t", surface.readCell(0, 1).char.grapheme);
}

test "a run keeps its own styling and takes the view's background" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const block: Block = try .init(arena, &.{
        .{ .text = "bold", .style = .{ .bold = true, .italic = true, .color = 3 } },
        .{ .text = " plain" },
    });
    const surface = try (try layout(arena, block, .{ .bg = .{ .index = 2 } })).?.draw(context(arena));

    const bold = surface.readCell(0, 0).style;
    try testing.expect(bold.bold);
    try testing.expect(bold.italic);
    try testing.expectEqual(@as(u8, 3), bold.fg.index);
    try testing.expectEqual(@as(u8, 2), bold.bg.index);
    const plain = surface.readCell(4, 0).style;
    try testing.expect(!plain.bold);
    try testing.expectEqual(@as(u8, 2), plain.bg.index);
}

test "an empty block draws nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(try layout(arena, .{}, .{}) == null);
}

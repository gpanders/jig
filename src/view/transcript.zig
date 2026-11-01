//! Transcript items as vxfw widgets. One widget per model item, built on demand
//! for the rows the ListView draws.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const block = @import("block.zig");
const transcripts = @import("../transcript.zig");

const testing = std.testing;

const user_style: vaxis.Style = .{ .bg = .{ .index = 8 } };

/// Builds one widget per transcript item for a ListView.
pub const Builder = struct {
    transcript: *const transcripts.Transcript,
    arena: std.mem.Allocator,

    pub fn source(self: *const Builder) vxfw.ListView.Source {
        return .{ .builder = .{ .userdata = self, .buildFn = build } };
    }

    fn build(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
        const self: *const Builder = @ptrCast(@alignCast(ptr));
        const items = self.transcript.items.items;
        if (index >= items.len) return null;
        const item = self.arena.create(Item) catch return null;
        item.* = .{ .item = items[index], .separator = index > 0 };
        return item.widget();
    }
};

/// One item, with the blank row that separates it from the item above.
const Item = struct {
    item: transcripts.Item,
    separator: bool,

    pub fn widget(self: *const Item) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Item = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Item, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        _ = ctx;
        return vxfw.Surface.empty(self.widget());
    }
};

/// A tool call: the name and parameters with the elapsed time on the right, and
/// the result below it once the call has finished.
const Tool = struct {
    tool: transcripts.Tool,

    pub fn widget(self: *const Tool) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Tool = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Tool, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        _ = ctx;
        return vxfw.Surface.empty(self.widget());
    }
};

fn context(arena: std.mem.Allocator, width: u16) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = width, .height = null },
        .cell_size = .{},
    };
}

test "items after the first start with a blank separator row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript = transcripts.Transcript.init(testing.allocator);
    defer transcript.deinit();
    try transcript.items.append(testing.allocator, .{ .assistant_text = try testing.allocator.dupe(u8, "one") });
    try transcript.items.append(testing.allocator, .{ .assistant_text = try testing.allocator.dupe(u8, "two") });

    const builder: Builder = .{ .transcript = &transcript, .arena = arena };
    const source = builder.source();
    const first = source.builder.buildFn(source.builder.userdata, 0, 0).?;
    const second = source.builder.buildFn(source.builder.userdata, 1, 0).?;
    try testing.expect(source.builder.buildFn(source.builder.userdata, 2, 0) == null);

    const first_surface = try first.draw(context(arena, 10));
    const second_surface = try second.draw(context(arena, 10));
    try testing.expectEqual(@as(u16, 1), first_surface.size.height);
    try testing.expectEqual(@as(u16, 2), second_surface.size.height);
    try testing.expectEqual(@as(i17, 1), second_surface.children[0].origin.row);
}

test "a tool block pads its content and keeps the elapsed time on the first line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const item: transcripts.Item = .{ .tool = .{
        .id = "call",
        .name = "bash",
        .args_json = "{\"command\":\"echo hi\",\"cwd\":\".\"}",
        .state = .ok,
        .display = "hi",
        .elapsed_ns = 1_234_000_000,
    } };
    const widget = try arena.create(Item);
    widget.* = .{ .item = item, .separator = false };
    const surface = try widget.widget().draw(context(arena, 30));

    // One padding row, the header, the result and one padding row.
    try testing.expectEqual(@as(u16, 4), surface.size.height);
    const block_surface = surface.children[0].surface;
    try testing.expectEqual(@as(u8, 2), block_surface.readCell(0, 0).style.bg.index);

    const tool_surface = block_surface.children[0].surface;
    const header = tool_surface.children[0].surface;
    try testing.expect(header.readCell(0, 0).style.bold);
    try testing.expectEqualStrings("b", header.readCell(0, 0).char.grapheme);

    // The interior is 28 cells wide and "1.23s" ends on its last column.
    const elapsed = tool_surface.children[1];
    try testing.expectEqual(@as(u16, 23), @as(u16, @intCast(elapsed.origin.col)));
    try testing.expectEqualStrings("1", elapsed.surface.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("s", elapsed.surface.readCell(4, 0).char.grapheme);
}

test "a notice stays on one line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const widget = try arena.create(Item);
    widget.* = .{
        .item = .{ .notice = .{ .level = .err, .text = "a long message\nsecond line" } },
        .separator = false,
    };
    const surface = try widget.widget().draw(context(arena, 10));

    try testing.expectEqual(@as(u16, 1), surface.size.height);
    const text = surface.children[0].surface;
    try testing.expectEqual(@as(u16, 1), text.size.height);
    try testing.expectEqual(@as(u8, 1), text.readCell(0, 0).style.fg.index);
}

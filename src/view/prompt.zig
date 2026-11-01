//! The prompt text area: the wrapped editor rows that fit between the prompt
//! borders, with the cursor placed on its row.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const editors = @import("../editor.zig");

const testing = std.testing;

const Prompt = @This();

editor: *editors.Editor,
rows: u16,

pub fn widget(self: *const Prompt) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *const Prompt = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

pub fn draw(self: *const Prompt, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    _ = ctx;
    return vxfw.Surface.empty(self.widget());
}

test "the prompt draws the visible rows and places the cursor" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var editor = editors.Editor.init(testing.allocator);
    defer editor.deinit();
    for (0..20) |line| {
        try editor.insert("l");
        try editor.insert(try std.fmt.allocPrint(arena, "{d}", .{line}));
        if (line < 19) try editor.newline();
    }

    const width: u16 = 20;
    const rows = try editor.height(arena, width);
    try testing.expectEqual(@as(usize, 8), rows);

    const prompt: Prompt = .{ .editor = &editor, .rows = @intCast(rows) };
    const surface = try prompt.widget().draw(.{
        .arena = arena,
        .min = .{ .width = width, .height = @intCast(rows) },
        .max = .{ .width = width, .height = @intCast(rows) },
        .cell_size = .{},
    });

    try testing.expectEqual(@as(u16, width), surface.size.width);
    try testing.expectEqual(@as(u16, 8), surface.size.height);
    try testing.expectEqualStrings("l", surface.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("2", surface.readCell(2, 0).char.grapheme);
    try testing.expectEqualStrings("9", surface.readCell(2, 7).char.grapheme);
    try testing.expectEqual(@as(u16, 7), surface.cursor.?.row);
    try testing.expectEqual(@as(u16, 3), surface.cursor.?.col);
}

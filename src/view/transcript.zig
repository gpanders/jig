//! Transcript items as vxfw widgets. One widget per model item, built on demand
//! for the rows the ListView draws.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const block = @import("block.zig");
const transcripts = @import("../transcript.zig");
const view_tool = @import("tool.zig");

const testing = std.testing;

const Styles = struct {
    const user: vaxis.Style = .{ .bg = .{ .index = 8 } };
    const assistant: vaxis.Style = .{};
    const thinking: vaxis.Style = .{ .italic = true };
    const err: vaxis.Style = .{ .fg = .{ .index = 1 } };
    const notice: vaxis.Style = .{ .fg = .{ .index = 3 } };
    const toolRunning: vaxis.Style = .{ .bg = .{ .index = 8 } };
    const toolSuccess: vaxis.Style = .{ .bg = .{ .index = 2 } };
    const toolError: vaxis.Style = .{ .bg = .{ .index = 1 } };
};

/// Builds one widget per transcript item for a ListView.
pub const Builder = struct {
    transcript: *transcripts.Transcript,
    arena: std.mem.Allocator,

    pub fn source(self: *const Builder) vxfw.ListView.Source {
        return .{ .builder = .{ .userdata = self, .buildFn = build } };
    }

    fn build(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
        const self: *const Builder = @ptrCast(@alignCast(ptr));
        if (index >= self.transcript.items.items.len) return null;
        const item = self.arena.create(Item) catch return null;
        item.* = .{ .transcript = self.transcript, .index = index, .separator = index > 0 };
        return item.widget();
    }
};

/// One item, with the blank row that separates it from the item above. It holds
/// its place in the transcript, not a copy, so a click can change the item.
const Item = struct {
    transcript: *transcripts.Transcript,
    index: usize,
    separator: bool,

    fn item(self: *const Item) transcripts.Transcript.Item {
        return self.transcript.items.items[self.index];
    }

    pub fn widget(self: *const Item) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
            .eventHandler = typeErasedEventHandler,
        };
    }

    fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Item = @ptrCast(@alignCast(ptr));
        switch (event) {
            .mouse => |mouse| {
                // Only a left press toggles, so a release, a drag or a side wheel
                // does not flip the block twice.
                if (mouse.type != .press or mouse.button != .left) return;
                self.transcript.toggleItem(self.index);
                ctx.consumeAndRedraw();
            },
            else => {},
        }
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Item = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Item, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const content = try contentWidget(self.item(), ctx.arena) orelse return vxfw.Surface.empty(self.widget());
        const surface = try content.draw(ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = null },
        ));
        // A hidden item adds no separator row of its own.
        const top: u16 = @intFromBool(self.separator and surface.size.height > 0);
        const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
        children[0] = .{ .origin = .{ .row = top, .col = 0 }, .surface = surface };
        return .{
            .size = .{ .width = width, .height = surface.size.height + top },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }
};

/// A tool call: the call line, and the result below it once the call has
/// finished. Both come from the tool's renderers, so the view knows nothing
/// about what a tool says.
const ToolCall = struct {
    style: vaxis.Style,
    call: ?vxfw.Widget,
    result: ?vxfw.Widget,

    pub fn widget(self: *const ToolCall) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const ToolCall = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const ToolCall, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        var height: u16 = 0;

        if (self.call) |call_widget| {
            const surface = try call_widget.draw(ctx.withConstraints(
                .{ .width = width, .height = 0 },
                .{ .width = width, .height = null },
            ));
            try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface });
            height += surface.size.height;
        }

        if (self.result) |result_widget| {
            const surface = try result_widget.draw(ctx.withConstraints(
                .{ .width = width, .height = 0 },
                .{ .width = width, .height = null },
            ));
            try children.append(ctx.arena, .{ .origin = .{ .row = height, .col = 0 }, .surface = surface });
            height += surface.size.height;
        }

        if (height == 0) return vxfw.Surface.empty(self.widget());
        return .{
            .size = .{ .width = width, .height = height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }
};

fn contentWidget(item: transcripts.Transcript.Item, arena: std.mem.Allocator) std.mem.Allocator.Error!?vxfw.Widget {
    switch (item) {
        .user => |text| {
            const padded = try arena.create(block.Block);
            padded.* = .{ .style = Styles.user, .child = try textWidget(arena, text, Styles.user, true) };
            return padded.widget();
        },
        .assistant => |text| return try textWidget(arena, text, Styles.assistant, true),
        .thinking => |text| return try textWidget(arena, text, Styles.thinking, true),
        .notice => |notice| {
            const style: vaxis.Style = if (notice.level == .err) Styles.err else Styles.notice;
            return try textWidget(arena, std.mem.sliceTo(notice.text, '\n'), style, false);
        },
        .tool => |tool| {
            const style = switch (tool.state) {
                .running => Styles.toolRunning,
                .ok => Styles.toolSuccess,
                .failed => Styles.toolError,
            };
            // A failed call keeps its own call line but shows the raw error text, so
            // a tool that renders only its success shape cannot hide a failure.
            const renderers = view_tool.lookup(tool.name);
            const result_renderer = if (tool.state == .failed) view_tool.defaults.result else renderers.result;
            const call = try view_tool.place(arena, try renderers.call(.{
                .arena = arena,
                .name = tool.name,
                .args_json = tool.args_json,
            }), style);
            const result = if (tool.state == .running) null else try view_tool.place(arena, try result_renderer(.{
                .arena = arena,
                .text = tool.text,
                .details_json = tool.details_json,
                .expanded = tool.expanded,
            }), style);
            if (call == null and result == null) return null;

            const widget = try arena.create(ToolCall);
            widget.* = .{ .style = style, .call = call, .result = result };
            const padded = try arena.create(block.Block);
            padded.* = .{ .style = style, .child = widget.widget() };
            return padded.widget();
        },
    }
}

fn textWidget(arena: std.mem.Allocator, text: []const u8, style: vaxis.Style, softwrap: bool) std.mem.Allocator.Error!vxfw.Widget {
    const widget = try arena.create(vxfw.Text);
    widget.* = .{
        .text = text,
        .style = style,
        .softwrap = softwrap,
        .width_basis = .parent,
    };
    return widget.widget();
}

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
    try transcript.items.append(testing.allocator, .{ .assistant = try testing.allocator.dupe(u8, "one") });
    try transcript.items.append(testing.allocator, .{ .assistant = try testing.allocator.dupe(u8, "two") });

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

test "a tool block pads its call line and its result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .args_json = try testing.allocator.dupe(u8, "{\"command\":\"echo hi\",\"cwd\":\".\"}"),
        .state = .ok,
        .text = try testing.allocator.dupe(u8, "hi\n[exit code 0, elapsed 1.23s]"),
    } });

    const widget = try arena.create(Item);
    widget.* = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try widget.widget().draw(context(arena, 40));

    // One padding row, the call line, the collapsed result and one padding row.
    try testing.expectEqual(@as(u16, 4), surface.size.height);
    const block_surface = surface.children[0].surface;
    try testing.expectEqual(@as(u8, 2), block_surface.readCell(0, 0).style.bg.index);

    const tool_surface = block_surface.children[0].surface;
    const call = tool_surface.children[0].surface;
    try testing.expect(call.readCell(0, 0).style.bold);
    try testing.expectEqualStrings("b", call.readCell(0, 0).char.grapheme);

    const result = tool_surface.children[1].surface;
    try testing.expectEqualStrings("[", result.readCell(0, 0).char.grapheme);
}

test "a tool with no call and no result draws nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const tool_call: ToolCall = .{ .style = .{}, .call = null, .result = null };
    try testing.expectEqual(@as(u16, 0), (try tool_call.draw(context(arena, 20))).size.height);
}

test "a notice stays on one line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{
        .notice = .{ .level = .err, .text = try testing.allocator.dupe(u8, "a long message\nsecond line") },
    });

    const widget = try arena.create(Item);
    widget.* = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try widget.widget().draw(context(arena, 10));

    try testing.expectEqual(@as(u16, 1), surface.size.height);
    const text = surface.children[0].surface;
    try testing.expectEqual(@as(u16, 1), text.size.height);
    try testing.expectEqual(@as(u8, 1), text.readCell(0, 0).style.fg.index);
}

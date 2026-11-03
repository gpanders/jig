//! Transcript items as vxfw widgets. One widget per model item, built on demand
//! for the rows the ListView draws.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const block = @import("block.zig");
const transcripts = @import("../transcript.zig");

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
    item: transcripts.Transcript.Item,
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
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const content = try contentWidget(self.item, ctx.arena);
        const surface = try content.draw(ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = null },
        ));
        const top: u16 = @intFromBool(self.separator);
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

/// A tool call: the name and parameters with the elapsed time on the right, and
/// the result below it once the call has finished.
const ToolCall = struct {
    tool: transcripts.ToolResult,
    style: vaxis.Style,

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

        const header_widget = try self.header(ctx.arena);
        const head = try header_widget.draw(ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = null },
        ));
        var height = head.size.height;

        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = head });

        if (self.tool.elapsed_ns) |nanos| {
            const elapsed = try elapsedText(ctx.arena, nanos);
            const span = ctx.stringWidth(elapsed);
            if (usedWidth(head) + span < width) {
                const text = try textWidget(ctx.arena, elapsed, self.style, false);
                const surface = try text.draw(ctx.withConstraints(
                    .{ .width = @intCast(span), .height = 1 },
                    .{ .width = @intCast(span), .height = 1 },
                ));
                try children.append(ctx.arena, .{
                    .origin = .{ .row = 0, .col = @intCast(@as(usize, width) - span) },
                    .surface = surface,
                });
            }
        }

        if (self.tool.state != .running and self.tool.display.len > 0) {
            const text = try textWidget(ctx.arena, firstLines(self.tool.display, 15), self.style, true);
            const surface = try text.draw(ctx.withConstraints(
                .{ .width = width, .height = 0 },
                .{ .width = width, .height = null },
            ));
            try children.append(ctx.arena, .{ .origin = .{ .row = height, .col = 0 }, .surface = surface });
            height += surface.size.height;
        }

        return .{
            .size = .{ .width = width, .height = height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    /// The name in bold, then the parameters, wrapped together at the width.
    fn header(self: ToolCall, arena: std.mem.Allocator) std.mem.Allocator.Error!vxfw.Widget {
        const spans = try arena.alloc(vaxis.Segment, 3);
        spans[0] = .{ .text = self.tool.name, .style = .{ .bg = self.style.bg, .bold = true } };
        spans[1] = .{ .text = " ", .style = self.style };
        spans[2] = .{ .text = try paramsText(arena, self.tool), .style = self.style };
        const rich = try arena.create(vxfw.RichText);
        rich.* = .{ .text = spans, .base_style = self.style, .width_basis = .parent };
        return rich.widget();
    }
};

fn contentWidget(item: transcripts.Transcript.Item, arena: std.mem.Allocator) std.mem.Allocator.Error!vxfw.Widget {
    switch (item) {
        .user => |text| {
            const padded = try arena.create(block.Block);
            padded.* = .{ .style = Styles.user, .child = try textWidget(arena, text, Styles.user, true) };
            return padded.widget();
        },
        .assistant => |text| return textWidget(arena, text, Styles.assistant, true),
        .thinking => |text| return textWidget(arena, text, Styles.thinking, true),
        .notice => |notice| {
            const style: vaxis.Style = if (notice.level == .err) Styles.err else Styles.notice;
            const line = notice.text[0 .. std.mem.indexOfScalar(u8, notice.text, '\n') orelse notice.text.len];
            return textWidget(arena, line, style, false);
        },
        .tool => |tool| {
            const style = switch (tool.state) {
                .running => Styles.toolRunning,
                .ok => Styles.toolSuccess,
                .failed => Styles.toolError,
            };
            const widget = try arena.create(ToolCall);
            widget.* = .{ .tool = tool, .style = style };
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

/// Columns used by the first row of a drawn surface.
fn usedWidth(surface: vxfw.Surface) usize {
    var col = surface.size.width;
    while (col > 0) : (col -= 1) {
        const cell = surface.readCell(col - 1, 0);
        if (!std.mem.eql(u8, cell.char.grapheme, " ")) return col;
    }
    return 0;
}

/// Seconds with two decimals.
fn elapsedText(arena: std.mem.Allocator, nanos: u64) std.mem.Allocator.Error![]const u8 {
    const centis = (nanos + 5_000_000) / 10_000_000;
    return std.fmt.allocPrint(arena, "{d}.{d:0>2}s", .{ centis / 100, centis % 100 });
}

/// First `max` lines of a text, so a long tool output cannot fill the transcript.
fn firstLines(text: []const u8, max: usize) []const u8 {
    var seen: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte == '\n') {
            seen += 1;
            if (seen == max) return text[0..index];
        }
    }
    return text;
}

/// Parameters shown on the first line of a tool block.
fn paramsText(arena: std.mem.Allocator, tool: transcripts.ToolResult) std.mem.Allocator.Error![]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, tool.args_json, .{}) catch return "";
    const object = switch (parsed.value) {
        .object => |map| map,
        else => return "",
    };

    if (std.mem.eql(u8, tool.name, "bash")) {
        const command = jsonString(object, "command") orelse "";
        const cwd = jsonString(object, "cwd") orelse "";
        return std.fmt.allocPrint(arena, "{s} ({s})", .{ command, cwd });
    }
    if (std.mem.eql(u8, tool.name, "write")) return jsonString(object, "path") orelse "";

    var names: std.ArrayList(u8) = .empty;
    var changes: usize = 0;
    if (object.get("files")) |files| switch (files) {
        .array => |list| for (list.items, 0..) |entry, index| {
            const file = switch (entry) {
                .object => |map| map,
                else => continue,
            };
            if (index > 0) try names.appendSlice(arena, ", ");
            try names.appendSlice(arena, jsonString(file, "path") orelse "");
            if (file.get("changes")) |change_list| switch (change_list) {
                .array => |array| changes += array.items.len,
                else => {},
            };
        },
        else => {},
    };
    if (changes > 0) return std.fmt.allocPrint(arena, "{s} ({d} change(s))", .{ names.items, changes });
    return names.items;
}

fn jsonString(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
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

test "a tool block pads its content and keeps the elapsed time on the first line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const item: transcripts.Transcript.Item = .{ .tool = .{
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

//! Transcript items as vxfw widgets. One widget per model item, built on demand
//! for the rows the ListView draws.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const transcripts = @import("../transcript.zig");
const Memo = @import("Memo.zig");
const trace = @import("../../trace.zig");
const view_tool = @import("tool.zig");
const view_text = @import("text.zig");
const gutters = @import("gutter.zig");
const view_markdown = @import("markdown.zig");
const markdown = @import("../markdown.zig");
const ui_content = @import("../../ui/content.zig");
const Theme = @import("theme.zig").Theme;
const theme: *const Theme = &@import("theme.zig").default;
const Look = @import("../options.zig").Look;

const testing = std.testing;
const cellAt = @import("testing.zig").cellAt;

/// Builds one widget per transcript item for a ListView.
pub const Builder = struct {
    transcript: *transcripts.Transcript,
    arena: std.mem.Allocator,
    memo: ?*Memo = null,
    /// The time of the frame, in Unix milliseconds, for running calls.
    now_ms: i64 = 0,
    look: *const Look = &Look.default,
    /// Where each item shows. An item past the end has the default place.
    places: []const transcripts.Place = &.{},
    /// Whether each open call shows all of its body.
    whole: bool = false,

    pub fn source(self: *const Builder) vxfw.ScrollView.Source {
        return .{ .builder = .{ .userdata = self, .buildFn = build } };
    }

    fn build(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
        const self: *const Builder = @ptrCast(@alignCast(ptr));
        if (index >= self.transcript.items.items.len) {
            return null;
        }
        const item = self.arena.create(Item) catch return null;
        const items = self.transcript.items.items;
        // Tool calls in a row stay together.
        const both_tools = index > 0 and items[index] == .tool and items[index - 1] == .tool;
        const place: transcripts.Place = if (index < self.places.len) self.places[index] else .{};
        item.* = .{
            .transcript = self.transcript,
            .index = index,
            .separator = index > 0 and !both_tools,
            .depth = place.depth,
            .hidden = place.hidden,
            .group = if (place.group) |group| if (group.head == index) group else null else null,
            .memo = self.memo,
            .now_ms = self.now_ms,
            .look = self.look,
            .whole = self.whole,
        };
        return item.widget();
    }
};

/// The inputs of the surface of `item`.
fn keyOf(
    item: transcripts.Transcript.Item,
    width: u16,
    width_method: vaxis.gwidth.Method,
    now_ms: i64,
) Memo.Key {
    var key: Memo.Key = .{ .width = width, .width_method = width_method };
    switch (item) {
        .user => |text| key.texts[0] = text,
        .assistant => |text| key.texts[0] = text.items,
        .thinking => |thinking| {
            key.texts[0] = thinking.text.items;
            key.open = thinking.open;
        },
        .notice => |notice| key.texts[0] = notice.text,
        .event => |event| key.texts = .{ event.source, event.text, "" },
        .tool => |tool| {
            key.texts = .{ tool.call.text, tool.summary.text, tool.expanded.text };
            key.open = tool.open;
            key.scroll = tool.scroll;
            key.full = tool.full;
            key.state = tool.state;
            if (tool.state == .running) {
                if (tool.started_ms) |started| {
                    key.seconds = @divFloor(now_ms - started, std.time.ms_per_s);
                }
            }
        },
    }
    return key;
}

/// The index of the transcript item that drew `surface`, if an item did.
pub fn indexOf(surface: vxfw.Surface) ?usize {
    if (surface.widget.drawFn != Item.typeErasedDrawFn) return null;
    const item: *const Item = @ptrCast(@alignCast(surface.widget.userdata));
    return item.index;
}

/// An estimate of the rows of the whole transcript, for the size of the
/// scrollbar's thumb. It changes only when the items or the width change,
/// so the thumb keeps its size while the view scrolls.
pub const Heights = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Estimate) = .empty,

    const Estimate = struct {
        width: u16,
        open: bool,
        /// The most rows of an open body. 0 counts all.
        limit: u16,
        bytes: usize,
        rows: u32,
    };

    pub fn init(gpa: std.mem.Allocator) Heights {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Heights) void {
        self.items.deinit(self.gpa);
    }

    /// The rows of the items at a text width of `width`, with `places` the
    /// place of each item, and the open body of a call at most `rows` rows.
    pub fn total(
        self: *Heights,
        transcript: *const transcripts.Transcript,
        places: []const transcripts.Place,
        width: u16,
        rows: u16,
    ) std.mem.Allocator.Error!u32 {
        const items = transcript.items.items;
        if (self.items.items.len > items.len) self.items.shrinkRetainingCapacity(items.len);
        try self.items.ensureTotalCapacity(self.gpa, items.len);
        var sum: u32 = 0;
        for (items, 0..) |item, index| {
            const text, const open = shown(item);
            const limit = if (item == .tool and !item.tool.full) rows else 0;
            const fresh: Estimate = .{
                .width = width,
                .open = open,
                .limit = limit,
                .bytes = text.len,
                .rows = undefined,
            };
            if (index == self.items.items.len) {
                self.items.appendAssumeCapacity(fresh);
                self.items.items[index].rows = estimate(item, width, limit);
            } else {
                const known = &self.items.items[index];
                if (known.width != width or known.open != open or known.limit != limit or known.bytes != text.len) {
                    known.* = fresh;
                    known.rows = estimate(item, width, limit);
                }
            }
            const place = places[index];
            const head = if (place.group) |group| group.head == index else false;
            if (place.hidden) continue;
            // A group adds its row above the call that starts it.
            sum +|= if (head and !place.group.?.open) 2 else self.items.items[index].rows + @intFromBool(head);
        }
        return sum;
    }

    /// The text that an item shows, and whether it is open.
    fn shown(item: transcripts.Transcript.Item) struct { []const u8, bool } {
        return switch (item) {
            .user => |text| .{ text, true },
            .assistant => |text| .{ text.items, true },
            .thinking => |thinking| .{ thinking.text.items, thinking.open },
            .notice => |notice| .{ notice.text, true },
            .event => |event| .{ event.text, true },
            .tool => |tool| .{ tool.expanded.text, tool.open },
        };
    }

    /// One row apart from the item above, then the item's lines, as if
    /// each wraps at `width`, and at most `limit` lines of an open call.
    fn estimate(item: transcripts.Transcript.Item, width: u16, limit: u16) u32 {
        const text, const open = shown(item);
        const lines: u32 = @intCast(std.mem.count(u8, text, "\n") + 1 + text.len / @max(width, 1));
        const rows: u32 = switch (item) {
            .thinking => if (open) lines else 1,
            .notice => 1,
            // A body taller than its limit shows in a box.
            .tool => if (!open) 1 else if (limit > 0 and lines > limit) 3 + limit else 1 + lines,
            else => lines,
        };
        return 1 + rows;
    }
};

/// Whether `item` is open. Null for an item that does not open and close.
pub fn openState(item: transcripts.Transcript.Item) ?bool {
    return switch (item) {
        .tool => |*tool| if (view_tool.expandable(tool)) tool.open else null,
        .thinking => |thinking| thinking.open,
        else => null,
    };
}

/// One item, with the blank row that separates it from the item above. It holds
/// its place in the transcript, not a copy, so a click can change the item.
const Item = struct {
    transcript: *transcripts.Transcript,
    index: usize,
    separator: bool,
    /// How many rows the call nests under.
    depth: u8 = 0,
    /// Whether a closed group hides the call.
    hidden: bool = false,
    /// The group that the call starts, which shows as a row above it.
    group: ?transcripts.Group = null,
    memo: ?*Memo = null,
    /// The time of the frame, in Unix milliseconds.
    now_ms: i64 = 0,
    look: *const Look = &Look.default,
    /// Whether an open call shows all of its body.
    whole: bool = false,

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

    fn typeErasedEventHandler(
        ptr: *anyopaque,
        ctx: *vxfw.EventContext,
        event: vxfw.Event,
    ) anyerror!void {
        const self: *Item = @ptrCast(@alignCast(ptr));
        // The row of the group and the call below it take their own clicks.
        if (self.group != null) return;
        switch (event) {
            .mouse => |mouse| {
                const toggles = self.opens();
                const on_button = toggles and mouse.row == @intFromBool(self.separator);
                // Not setMouseShape, which asks for a frame on each motion.
                try ctx.addCmd(.{ .set_mouse_shape = if (on_button) .pointer else .text });
                // The transcript keeps the release of a drag from the item, so
                // a release here ends a click.
                if (!on_button or mouse.type != .release or mouse.button != .left) {
                    return;
                }
                self.transcript.toggleItem(self.index);
                ctx.consumeAndRedraw();
            },
            else => {},
        }
    }

    fn typeErasedDrawFn(
        ptr: *anyopaque,
        ctx: vxfw.DrawContext,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Item = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    /// Whether a click on the item opens or closes it.
    fn opens(self: *const Item) bool {
        return openState(self.item()) != null;
    }

    pub fn draw(self: *const Item, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        // A scroll view leaves the width open for scrolling sideways, and gives it as the least width.
        const width = ctx.max.width orelse ctx.min.width;
        if (width == 0 or self.hidden) return vxfw.Surface.empty(self.widget());
        const group = self.group orelse return self.drawCall(ctx, width);
        const top: u16 = @intFromBool(self.separator);
        const row = try ctx.arena.create(GroupRow);
        row.* = .{
            .transcript = self.transcript,
            .group = group,
            .depth = self.depth - @intFromBool(group.open),
            .now_ms = self.now_ms,
            .look = self.look,
        };
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 2);
        children.appendAssumeCapacity(.{ .origin = .{ .row = top, .col = 0 }, .surface = try row.widget().draw(ctx) });
        var height = top + 1;
        if (group.open) {
            const call = try ctx.arena.create(Item);
            call.* = self.*;
            call.group = null;
            call.separator = false;
            const surface = try call.drawCall(ctx, width);
            children.appendAssumeCapacity(.{ .origin = .{ .row = height, .col = 0 }, .surface = surface });
            height += surface.size.height;
        }
        return .{ .size = .{ .width = width, .height = height }, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }

    fn drawCall(self: *const Item, ctx: vxfw.DrawContext, width: u16) std.mem.Allocator.Error!vxfw.Surface {
        const surface = if (self.memo) |memo| surface: {
            var key = keyOf(self.item(), width, memo.width_method, self.now_ms);
            key.separator = self.separator;
            key.depth = self.depth;
            break :surface try memo.memoize(.{ .item = self.index }, key, ctx, width, self);
        } else try self.layout(ctx, width, null);
        return self.withSpinner(ctx.arena, surface);
    }

    /// A running call with the frame of its spinner as its mark. It goes over
    /// the surface, so the call is not laid out again for each frame.
    fn withSpinner(self: *const Item, arena: std.mem.Allocator, surface: vxfw.Surface) std.mem.Allocator.Error!vxfw.Surface {
        const tool = switch (self.item()) {
            .tool => |tool| tool,
            else => return surface,
        };
        if (tool.state != .running or surface.size.height == 0) return surface;
        const cell = try vxfw.Surface.init(arena, self.widget(), .{ .width = 1, .height = 1 });
        const running = self.look.running;
        const frame = ui_content.frameAt(running.text, .{ .interval_ms = running.interval_ms }, self.now_ms);
        cell.writeCell(0, 0, .{ .char = .{ .grapheme = frame, .width = 1 }, .style = running.style });
        const children = try arena.alloc(vxfw.SubSurface, 2);
        children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface };
        children[1] = .{
            .origin = .{ .row = @intFromBool(self.separator), .col = @as(u16, self.depth) * gutters.width },
            .surface = cell,
        };
        return .{ .size = surface.size, .widget = self.widget(), .buffer = &.{}, .children = children };
    }

    pub fn layout(
        self: *const Item,
        ctx: vxfw.DrawContext,
        width: u16,
        scope: ?Memo.Scope,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const span = trace.begin("tui.layout");
        defer span.end();
        const content = try contentWidget(
            .{ .transcript = self.transcript, .index = self.index },
            ctx.arena,
            scope,
            self.now_ms,
            self.look,
            self.depth,
            self.whole,
        ) orelse return vxfw.Surface.empty(self.widget());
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

/// The widget of an item. It points into the item, so it is drawn while
/// the transcript does not change.
fn contentWidget(
    place: view_tool.Place,
    arena: std.mem.Allocator,
    scope: ?Memo.Scope,
    now_ms: i64,
    look: *const Look,
    depth: u8,
    whole: bool,
) std.mem.Allocator.Error!?vxfw.Widget {
    switch (place.transcript.items.items[place.index]) {
        .user => |text| return try gutters.gutter(
            arena,
            look.user,
            try markdownWidget(arena, text, null, theme.user, .keep),
        ),
        .assistant => |text| return try gutters.gutter(
            arena,
            look.assistant,
            try markdownWidget(arena, text.items, scope, .{}, .join),
        ),
        .thinking => |thinking| {
            const body = if (thinking.open)
                try markdownWidget(arena, thinking.text.items, scope, theme.thinking, .join)
            else
                try textWidget(arena, "Thinking...", theme.thinking, true);
            return try gutters.gutter(arena, null, body);
        },
        .notice => |notice| {
            const style: vaxis.Style = switch (notice.kind) {
                .err => theme.notice_error,
                .interrupted => theme.notice_interrupted,
                .info => theme.notice_info,
            };
            return try gutters.gutter(
                arena,
                null,
                try textWidget(arena, std.mem.sliceTo(notice.text, '\n'), style, false),
            );
        },
        .tool => |*tool| {
            return try nest(arena, try gutters.gutter(arena, view_tool.mark(tool, look), try view_tool.widget(arena, tool, theme, now_ms, .{ .rows = look.open_call_rows, .scope = scope, .place = place, .whole = whole })), depth);
        },
        .event => |event| {
            const segments = try arena.dupe(vaxis.Segment, &.{
                .{ .text = event.source, .style = theme.tool_name },
                .{ .text = "  " },
                .{ .text = event.text, .style = theme.role(.muted) },
            });
            return try gutters.gutter(arena, look.event, try view_text.text(arena, segments, .{}, true));
        },
    }
}

/// `child` right of `depth` empty gutters.
fn nest(arena: std.mem.Allocator, child: vxfw.Widget, depth: u8) std.mem.Allocator.Error!vxfw.Widget {
    var nested = child;
    for (0..depth) |_| nested = try gutters.gutter(arena, null, nested);
    return nested;
}

/// The row of a group of calls. A click opens or closes the group.
const GroupRow = struct {
    transcript: *transcripts.Transcript,
    group: transcripts.Group,
    depth: u8,
    now_ms: i64,
    look: *const Look,

    fn widget(self: *const GroupRow) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn, .eventHandler = typeErasedEventHandler };
    }

    fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *const GroupRow = @ptrCast(@alignCast(ptr));
        const mouse = switch (event) {
            .mouse => |mouse| mouse,
            else => return,
        };
        try ctx.addCmd(.{ .set_mouse_shape = .pointer });
        if (mouse.type != .release or mouse.button != .left) return;
        self.transcript.toggleGroup(self.group.head);
        ctx.consumeAndRedraw();
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const GroupRow = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse ctx.min.width;
        const calls = try self.transcript.groupCalls(ctx.arena, self.group);
        const running = self.look.running;
        const mark: gutters.Mark = switch (view_tool.groupState(calls)) {
            .running => .{ .glyph = ui_content.frameAt(running.text, .{ .interval_ms = running.interval_ms }, self.now_ms), .style = running.style },
            .ok => self.look.done,
            .failed => self.look.failed,
        };
        const row = try nest(ctx.arena, try gutters.gutter(ctx.arena, mark, try view_tool.groupWidget(ctx.arena, calls, self.group.open, theme)), self.depth);
        const surface = try row.draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{.{ .origin = .{ .row = 0, .col = 0 }, .surface = surface }});
        return .{ .size = surface.size, .widget = self.widget(), .buffer = &.{}, .children = children };
    }
};

fn markdownWidget(
    arena: std.mem.Allocator,
    text: []const u8,
    scope: ?Memo.Scope,
    base: vaxis.Style,
    breaks: view_markdown.Breaks,
) std.mem.Allocator.Error!vxfw.Widget {
    if (scope) |kept| return view_markdown.memoized(arena, kept, text, theme, base, breaks);
    return view_markdown.widget(arena, try markdown.parse(arena, text), theme, base, breaks);
}

fn textWidget(
    arena: std.mem.Allocator,
    text: []const u8,
    style: vaxis.Style,
    softwrap: bool,
) std.mem.Allocator.Error!vxfw.Widget {
    const segments = try arena.dupe(vaxis.Segment, &.{.{ .text = text, .style = style }});
    return view_text.text(arena, segments, style, softwrap);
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
    try transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, "one")) });
    try transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, "two")) });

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

test "a prompt is Markdown behind its mark that keeps its line breaks, and a reply is behind its own" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .user = try testing.allocator.dupe(u8, "hi\nthere") });
    try owned.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, "pong")) });

    const prompt: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const prompt_surface = try prompt.widget().draw(context(arena, 10));
    try testing.expectEqual(@as(u16, 2), prompt_surface.size.height);
    try testing.expectEqualStrings("\u{25b6}", cellAt(prompt_surface, 0, 0).?.char.grapheme);
    try testing.expectEqual(theme.user_mark.fg, cellAt(prompt_surface, 0, 0).?.style.fg);
    // The mark is at the start of the message only.
    try testing.expect(cellAt(prompt_surface, 0, 1) == null);
    try testing.expectEqualStrings("h", cellAt(prompt_surface, 2, 0).?.char.grapheme);
    try testing.expectEqualStrings("i", cellAt(prompt_surface, 3, 0).?.char.grapheme);
    try testing.expect(!cellAt(prompt_surface, 2, 0).?.style.bold);
    try testing.expectEqual(vaxis.Color.default, cellAt(prompt_surface, 2, 0).?.style.bg);
    try testing.expectEqualStrings("t", cellAt(prompt_surface, 2, 1).?.char.grapheme);
    try testing.expectEqualStrings("e", cellAt(prompt_surface, 6, 1).?.char.grapheme);

    try owned.items.append(testing.allocator, .{ .user = try testing.allocator.dupe(u8, "**a** `b`") });
    const styled: Item = .{ .transcript = &owned, .index = 2, .separator = false };
    const styled_surface = try styled.widget().draw(context(arena, 10));
    try testing.expectEqualStrings("a", cellAt(styled_surface, 2, 0).?.char.grapheme);
    try testing.expect(cellAt(styled_surface, 2, 0).?.style.bold);
    try testing.expectEqualStrings("b", cellAt(styled_surface, 4, 0).?.char.grapheme);
    try testing.expectEqual(theme.code.fg, cellAt(styled_surface, 4, 0).?.style.fg);

    const reply: Item = .{ .transcript = &owned, .index = 1, .separator = true };
    const reply_surface = try reply.widget().draw(context(arena, 10));
    // The separator, then the reply behind its mark.
    try testing.expectEqual(@as(u16, 2), reply_surface.size.height);
    try testing.expectEqual(theme.assistant_mark.fg, cellAt(reply_surface, 0, 1).?.style.fg);
    try testing.expectEqualStrings("p", cellAt(reply_surface, 2, 1).?.char.grapheme);
    try testing.expect(!cellAt(reply_surface, 2, 1).?.style.bold);
}

test "tool calls in a row have no blank row between them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript = transcripts.Transcript.init(testing.allocator);
    defer transcript.deinit();
    try transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, "one")) });
    for (0..2) |reply| try transcript.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .reply = @intCast(reply),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
    } });
    try transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, "two")) });

    const builder: Builder = .{ .transcript = &transcript, .arena = arena };
    const source = builder.source();
    var heights: [4]u16 = undefined;
    for (&heights, 0..) |*height, index| {
        height.* = (try source.builder.buildFn(source.builder.userdata, index, 0).?.draw(context(arena, 20))).size.height;
    }
    try testing.expectEqualSlices(u16, &.{ 1, 2, 1, 2 }, &heights);
}

test "a memoized item is laid out again only when it changes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, "one")) });
    try owned.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
        .summary = try .init(testing.allocator, &.{.{ .text = "exit 0" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "out" }}),
    } });

    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const reply: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };
    const tool: Item = .{ .transcript = &owned, .index = 1, .separator = true, .memo = &memo };

    const first = try reply.widget().draw(context(arena, 10));
    try testing.expectEqual(first.children.ptr, (try reply.widget().draw(context(arena, 10))).children.ptr);

    try owned.items.items[0].assistant.appendSlice(testing.allocator, " two");
    try testing.expectEqualStrings("t", cellAt(try reply.widget().draw(context(arena, 10)), 6, 0).?.char.grapheme);
    try testing.expectEqualStrings("t", cellAt(try reply.widget().draw(context(arena, 6)), 2, 1).?.char.grapheme);

    // Rows: the separator and the call, then the output once open.
    try testing.expectEqual(@as(u16, 2), (try tool.widget().draw(context(arena, 20))).size.height);
    owned.toggleItem(1);
    try testing.expectEqualStrings("o", cellAt(try tool.widget().draw(context(arena, 20)), 4, 2).?.char.grapheme);

    // The reply, the call and its body.
    memo.sweep();
    try testing.expectEqual(@as(usize, 3), memo.entries.count());
    memo.sweep();
    try testing.expectEqual(@as(usize, 0), memo.entries.count());
}

test "the estimate of an open call counts at most its limit, unless it shows all its rows" {
    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "seq 10" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10" }}),
        .open = true,
    } });
    var heights: Heights = .init(testing.allocator);
    defer heights.deinit();
    const places = [_]transcripts.Place{.{}};
    // The separator and the row of the call, then its body in a box.
    try testing.expectEqual(@as(u32, 8), try heights.total(&owned, &places, 20, 4));
    owned.items.items[0].tool.full = true;
    try testing.expect(try heights.total(&owned, &places, 20, 4) >= 12);
}

test "scrolling an open call lays out its row again and not its body" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "seq 10" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10" }}),
        .open = true,
    } });

    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    var look = Look.default;
    look.open_call_rows = 4;
    const tool: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo, .look = &look };
    try testing.expectEqualStrings("1", cellAt(try tool.widget().draw(context(arena, 20)), 4, 2).?.char.grapheme);
    const body = memo.entries.get(.{ .item = 0, .part = view_tool.body_part }).?.surface;

    owned.items.items[0].tool.scroll = 3;
    try testing.expectEqualStrings("4", cellAt(try tool.widget().draw(context(arena, 20)), 4, 2).?.char.grapheme);
    try testing.expectEqual(body.children.ptr, memo.entries.get(.{ .item = 0, .part = view_tool.body_part }).?.surface.children.ptr);
}

/// The text of row `row` of `surface`, without the spaces at its end.
fn rowOf(arena: std.mem.Allocator, surface: vxfw.Surface, row: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < surface.size.width) : (col += 1) {
        const cell = cellAt(surface, col, row);
        try text.appendSlice(arena, if (cell) |found| found.char.grapheme else " ");
    }
    return std.mem.trimEnd(u8, text.items, " ");
}

test "the finished blocks of a growing reply are memoized, and only its tail is laid out again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    const text = try testing.allocator.dupe(u8, "one\n\ntwo");
    try owned.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(text) });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const reply: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };

    const first: Memo.Id = .{ .item = 0, .part = 1 };
    _ = try reply.widget().draw(context(arena, 20));
    try owned.items.items[0].assistant.appendSlice(testing.allocator, " three");
    _ = try reply.widget().draw(context(arena, 20));
    const block = memo.entries.get(first).?.surface;
    try owned.items.items[0].assistant.appendSlice(testing.allocator, " four");
    const grown = try reply.widget().draw(context(arena, 20));
    try testing.expectEqual(block.buffer.ptr, memo.entries.get(first).?.surface.buffer.ptr);
    try testing.expectEqualStrings("\u{25b6} one", try rowOf(arena, grown, 0));
    try testing.expectEqualStrings("  two three four", try rowOf(arena, grown, 2));

    // Another width lays the block out again.
    _ = try reply.widget().draw(context(arena, 30));
    try testing.expectEqual(block.size.width + 10, memo.entries.get(first).?.surface.size.width);

    // Another text starts the parse over, so no block of the old text shows.
    owned.items.items[0].assistant.clearRetainingCapacity();
    try owned.items.items[0].assistant.appendSlice(testing.allocator, "uno\n\ndos");
    const other = try reply.widget().draw(context(arena, 30));
    try testing.expectEqualStrings("\u{25b6} uno", try rowOf(arena, other, 0));
    try testing.expectEqualStrings("  dos", try rowOf(arena, other, 2));
}

test "the blocks of a reply are memoized from its second layout, and stay while it does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    const text = try testing.allocator.dupe(u8, "one\n\ntwo\n\nthree");
    try owned.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(text) });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const reply: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };

    _ = try reply.widget().draw(context(arena, 20));
    try testing.expectEqual(1, memo.entries.count());
    try owned.items.items[0].assistant.appendSlice(testing.allocator, "!");
    _ = try reply.widget().draw(context(arena, 20));
    memo.sweep();
    // The reply is drawn as it was, so its blocks are not drawn, but its surface holds them.
    const again = try reply.widget().draw(context(arena, 20));
    memo.sweep();
    try testing.expectEqual(3, memo.entries.count());
    try testing.expectEqualStrings("  two", try rowOf(arena, again, 2));

    // A reply laid out again keeps only the blocks that it drew.
    owned.items.items[0].assistant.clearRetainingCapacity();
    try owned.items.items[0].assistant.appendSlice(testing.allocator, "uno\n\ndos");
    _ = try reply.widget().draw(context(arena, 20));
    memo.sweep();
    try testing.expectEqual(1, memo.entries.count());

    memo.sweep();
    try testing.expectEqual(0, memo.entries.count());
}

test "a running call is laid out again each second, and not between" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .running,
        .started_ms = 0,
        .call = try .init(testing.allocator, &.{.{ .text = "sleep 9" }}),
    } });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    var item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo, .now_ms = 10_000 };

    const first = try item.widget().draw(context(arena, 30));
    item.now_ms = 10_900;
    try testing.expectEqual(first.children[0].surface.children.ptr, (try item.widget().draw(context(arena, 30))).children[0].surface.children.ptr);
    item.now_ms = 11_000;
    const later = try item.widget().draw(context(arena, 30));
    try testing.expectEqualStrings("1", cellAt(later, 18, 0).?.char.grapheme);
}

test "a running call shows the frame of the spinner as its mark, and is not laid out again for it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .running,
        .call = try .init(testing.allocator, &.{.{ .text = "sleep 9" }}),
    } });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    var item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };
    const running = Look.default.running;
    const spin: ui_content.Spinner = .{ .interval_ms = running.interval_ms };

    const first = try item.widget().draw(context(arena, 30));
    try testing.expectEqualStrings(ui_content.frameAt(running.text, spin, 0), cellAt(first, 0, 0).?.char.grapheme);
    item.now_ms = spin.interval_ms;
    const next = try item.widget().draw(context(arena, 30));
    try testing.expectEqualStrings(ui_content.frameAt(running.text, spin, spin.interval_ms), cellAt(next, 0, 0).?.char.grapheme);
    try testing.expect(!std.mem.eql(u8, cellAt(first, 0, 0).?.char.grapheme, cellAt(next, 0, 0).?.char.grapheme));
    try testing.expectEqual(first.children[0].surface.children.ptr, next.children[0].surface.children.ptr);
}

test "an event is a row with its mark, its source and its text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .event = .{ .source = try testing.allocator.dupe(u8, "bash"), .text = try testing.allocator.dupe(u8, "job 1 ended") } });
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try item.widget().draw(context(arena, 30));
    var row: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < 30) : (col += 1) try row.appendSlice(arena, if (cellAt(surface, col, 0)) |cell| cell.char.grapheme else " ");
    try testing.expectEqualStrings("\u{25c6} bash  job 1 ended", std.mem.trimEnd(u8, row.items, " "));
    try testing.expectEqual(theme.event.fg, cellAt(surface, 0, 0).?.style.fg);
    try testing.expect(cellAt(surface, 2, 0).?.style.bold);
}

test "thinking is one italic label until it is shown" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    owned.apply(.{ .thinking_delta = try testing.allocator.dupe(u8, "first line\nsecond line") });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };

    const hidden = try item.widget().draw(context(arena, 20));
    try testing.expectEqual(@as(u16, 1), hidden.size.height);
    var label: std.ArrayList(u8) = .empty;
    for (2..2 + "Thinking...".len) |col| {
        const cell = cellAt(hidden, @intCast(col), 0).?;
        try testing.expect(cell.style.italic);
        try label.appendSlice(arena, cell.char.grapheme);
    }
    try testing.expectEqualStrings("Thinking...", label.items);

    owned.toggleThinking();
    const shown = try item.widget().draw(context(arena, 20));
    try testing.expectEqual(@as(u16, 2), shown.size.height);
    try testing.expectEqualStrings("f", cellAt(shown, 2, 0).?.char.grapheme);

    owned.toggleThinking();
    try testing.expectEqual(@as(u16, 1), (try item.widget().draw(context(arena, 20))).size.height);
}

test "a notice that only informs is dim" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{
        .notice = .{ .kind = .info, .text = try testing.allocator.dupe(u8, "kimi") },
    });
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const cell = cellAt(try item.widget().draw(context(arena, 10)), 2, 0).?;
    try testing.expect(cell.style.dim);
    try testing.expectEqual(vaxis.Color.default, cell.style.fg);
}

test "a notice stays on one line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{
        .notice = .{ .kind = .err, .text = try testing.allocator.dupe(u8, "a long message\nsecond line") },
    });

    const widget = try arena.create(Item);
    widget.* = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try widget.widget().draw(context(arena, 10));

    try testing.expectEqual(@as(u16, 1), surface.size.height);
    try testing.expectEqual(@as(u8, 1), cellAt(surface, 2, 0).?.style.fg.index);
}

test "a long reply and an expanded long tool result draw every line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    // Two spaces end a line in Markdown.
    var text: std.ArrayList(u8) = .empty;
    for (0..999) |_| try text.appendSlice(arena, "a  \n");
    try text.appendSlice(arena, "z");

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, text.items)) });
    try owned.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .open = true,
        .full = true,
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
        .expanded = try .init(testing.allocator, &.{ .{ .text = text.items[0..1000] }, .{ .text = text.items[1000..] } }),
    } });

    const reply = try arena.create(Item);
    reply.* = .{ .transcript = &owned, .index = 0, .separator = false };
    const reply_surface = try reply.widget().draw(context(arena, 300));
    try testing.expectEqual(@as(u16, 1000), reply_surface.size.height);
    try testing.expectEqualStrings("z", cellAt(reply_surface, 2, 999).?.char.grapheme);

    const tool = try arena.create(Item);
    tool.* = .{ .transcript = &owned, .index = 1, .separator = false };
    const tool_surface = try tool.widget().draw(context(arena, 300));
    // The call row, then the result behind the gutter.
    try testing.expectEqual(@as(u16, 1001), tool_surface.size.height);
    try testing.expectEqualStrings("z", cellAt(tool_surface, 4, 1000).?.char.grapheme);
}

test "a long line without newlines draws every character" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    for ([_][]const u8{ "x", "€" }) |char| {
        var text: std.ArrayList(u8) = .empty;
        for (0..100_000) |_| try text.appendSlice(arena, char);
        try owned.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, text.items)) });
    }

    for ([_][]const u8{ "x", "€" }, 0..) |char, index| {
        const reply = try arena.create(Item);
        reply.* = .{ .transcript = &owned, .index = index, .separator = false };
        const surface = try reply.widget().draw(context(arena, 300));
        var count: usize = 0;
        // The first two columns are the mark and its space.
        for (0..surface.size.height) |row| for (2..300) |col| {
            const grapheme = cellAt(surface, @intCast(col), @intCast(row)).?.char.grapheme;
            if (std.mem.eql(u8, grapheme, char)) {
                count += 1;
            } else {
                try testing.expectEqualStrings(" ", grapheme);
            }
        };
        try testing.expectEqual(@as(usize, 100_000), count);
    }
}

test "lines that cross a chunk boundary stay whole" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var text: std.ArrayList(u8) = .empty;
    for (0..100) |_| {
        try text.appendNTimes(arena, 'x', 297);
        try text.appendSlice(arena, "  \n");
    }
    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, text.items)) });

    const reply = try arena.create(Item);
    reply.* = .{ .transcript = &owned, .index = 0, .separator = false };
    try testing.expectEqual(@as(u16, 100), (try reply.widget().draw(context(arena, 300))).size.height);
}

test "an item taller than the row limit is cut at the limit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var text: std.ArrayList(u8) = .empty;
    for (0..70_000) |_| try text.appendSlice(arena, "a\n");
    var owned = transcripts.Transcript.init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, "one")) });
    try owned.items.append(testing.allocator, .{ .user = try testing.allocator.dupe(u8, text.items) });

    const prompt = try arena.create(Item);
    prompt.* = .{ .transcript = &owned, .index = 1, .separator = true };
    const surface = try prompt.widget().draw(context(arena, 4));
    try testing.expectEqual(@as(u16, std.math.maxInt(u16) - 2), surface.size.height);
}

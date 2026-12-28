//! The list of search matches beside the transcript.

const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const protocol = @import("../../protocol/protocol.zig");
const tui_icons = @import("../icons.zig");
const local_time = @import("../local_time.zig");
const searching = @import("../search.zig");
const clickable = @import("mouse.zig").clickable;
const row_view = @import("row.zig");
const themes = @import("theme.zig");

const SearchPane = @This();

split: vxfw.SplitView,
bars: vxfw.ScrollBars = .{
    .scroll_view = .{
        .children = .{ .slice = &.{} },
        .wheel_scroll = .{ .amount = 1, .max_multiplier = 3 },
    },
    .draw_horizontal_scrollbar = false,
},
cache: vxfw.ScrollView.RowCache,
/// The columns that a drag gave the pane, for a search of one agent and of every agent.
dragged: [2]?u16 = @splat(null),
/// The columns that `place` last set.
placed: u16 = 0,
/// Whether `place` last sized the pane for a search of every agent.
placed_wide: bool = false,
state: *const searching.State = undefined,
theme: *const themes.Theme = &themes.default,
palette: *const vaxis.Palette = &.{},
icons: ?*tui_icons.Icons = null,
agents: []const protocol.Agent = &.{},
rows: []const Row = &.{},
views: []RowView = &.{},
/// The row at the top of the list in the last frame.
anchor: ?Row.Key = null,
/// Whether the next frame scrolls to the selected match.
reveal: bool = false,
clicked: ?Click = null,

pub const Click = union(enum) {
    hit: usize,
    /// A hit of the agent.
    agent: usize,
    grouped: bool,
};

pub const Row = union(enum) {
    agent: Group,
    hit: usize,

    pub const Group = struct { hit: usize, count: usize, open: bool, first: bool };

    const Key = struct { hit: usize, header: bool };

    fn key(self: Row) Key {
        return switch (self) {
            .agent => |group| .{ .hit = group.hit, .header = true },
            .hit => |hit| .{ .hit = hit, .header = false },
        };
    }

    fn height(self: Row) u16 {
        return switch (self) {
            .agent => |group| if (group.first) 1 else 2,
            .hit => 2,
        };
    }
};

const min_columns = 30;
const min_main_columns = 40;

pub fn init(gpa: std.mem.Allocator) SearchPane {
    return .{
        .split = .{ .first = undefined, .second = undefined },
        .cache = .{ .gpa = gpa, .mode = .eager },
    };
}

pub fn deinit(self: *SearchPane) void {
    self.cache.deinit();
    self.* = undefined;
}

/// Sizes the pane for a screen of `width` columns. Returns the columns that remain beside it.
pub fn place(self: *SearchPane, state: *const searching.State, width: u16) u16 {
    if (self.placed > 0 and self.split.size == .second and self.split.size.second != self.placed) {
        self.dragged[@intFromBool(self.placed_wide)] = self.split.size.second;
    }
    if (!state.open or !state.listed() or width < min_columns + min_main_columns + 1) {
        self.placed = 0;
        return width;
    }
    const total = width - 1;
    const share: u16 = if (state.wide)
        @min(std.math.clamp(width * 45 / 100, 40, 90), width / 2)
    else
        @min(std.math.clamp(width * 35 / 100, 34, 64), width / 2);
    const wanted = self.dragged[@intFromBool(state.wide)] orelse share;
    self.placed = std.math.clamp(wanted, min_columns, total - min_main_columns);
    self.placed_wide = state.wide;
    self.split.size = .{ .second = self.placed };
    self.split.min_size = .{ .first = min_main_columns, .second = min_columns };
    return total - self.placed;
}

/// Readies a frame that lists the hits of `state`. `arena` must outlive the frame.
pub fn prepare(self: *SearchPane, arena: std.mem.Allocator, state: *const searching.State) !void {
    self.state = state;
    self.split.first = .{ .userdata = self, .drawFn = drawNothing };
    self.split.second = .{ .userdata = self, .drawFn = drawPane };
    self.split.style = self.theme.border;
    self.split.active_style = self.theme.scrollbar_drag;

    const rows = try state.rows(arena);
    const same = rows.len == self.cache.rows.items.len and for (rows, self.cache.rows.items) |row, height| {
        if (height != row.height()) break false;
    } else true;
    if (!same) self.cache.invalidateAll();
    const views = try arena.alloc(RowView, rows.len);
    for (views, rows) |*view, row| view.* = .{ .pane = self, .row = row };
    self.rows = rows;
    self.views = views;

    const list = &self.bars.scroll_view;
    list.row_cache = &self.cache;
    list.item_count = @intCast(rows.len);
    list.children = .{ .builder = .{ .userdata = self, .buildFn = buildRow } };
    if (self.anchor) |anchor| {
        for (rows, 0..) |row, index| {
            if (std.meta.eql(row.key(), anchor)) list.scroll.top = @intCast(index);
        }
    }
    if (list.scroll.top >= rows.len) {
        list.scroll.top = @intCast(rows.len -| 1);
        list.scroll.vertical_offset = 0;
    }
    if (self.reveal) for (rows, 0..) |row, index| {
        if (row != .hit or row.hit != state.selected) continue;
        const led = index > 0 and rows[index - 1] == .agent and index - 1 <= list.scroll.top;
        list.cursor = @intCast(if (led) index - 1 else index);
        list.ensureScroll();
    };
    self.reveal = false;
}

/// Whether the top of the list is near and the core has older hits.
pub fn needsMore(self: *const SearchPane) bool {
    if (self.placed == 0 or self.state.cursor == null or self.rows.len == 0) return false;
    if (self.rows[0] == .agent and !self.rows[0].agent.open) return false;
    return self.bars.scroll_view.scroll.top < 5;
}

fn drawNothing(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    return .{
        .size = ctx.max.size(),
        .widget = .{ .userdata = ptr, .drawFn = drawNothing },
        .buffer = &.{},
        .children = &.{},
    };
}

fn buildRow(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
    const self: *const SearchPane = @ptrCast(@alignCast(ptr));
    return if (index < self.views.len) self.views[index].widget() else null;
}

fn frame(self: *const SearchPane, style: vaxis.Style) row_view.Frame {
    return .{ .fill = " ", .pad = 1, .palette = self.palette, .icons = self.icons, .style = style };
}

fn drawPane(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *SearchPane = @ptrCast(@alignCast(ptr));
    const owner: vxfw.Widget = .{ .userdata = self, .drawFn = drawPane };
    const size = ctx.max.size();
    const state = self.state;
    var children: std.ArrayList(vxfw.SubSurface) = .empty;
    const muted = self.theme.role(.muted);
    const close: []const u8 = if (state.wide) "enter open  esc back" else "ctrl+l hide";
    try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = try row_view.row(
        ctx,
        owner,
        self.theme,
        size.width,
        &.{
            &.{.{ .text = try state.title(ctx.arena), .resolved = .{ .bold = true } }},
            &.{.{ .text = close, .resolved = muted }},
        },
        self.frame(.{}),
    ) });
    var top: u16 = 2;
    if (state.wide) {
        top = 3;
        var col: i17 = 1;
        for ([_][]const u8{ " By agent ", " By time " }, [_]bool{ true, false }) |label, grouped| {
            const button = try ctx.arena.create(SortButton);
            button.* = .{ .pane = self, .grouped = grouped };
            const width: u16 = @intCast(ctx.stringWidth(label));
            var look = self.frame(if (grouped == state.grouped) self.theme.selected else muted);
            look.pad = 0;
            try children.append(ctx.arena, .{ .origin = .{ .row = 1, .col = col }, .surface = try row_view.row(
                ctx,
                clickable(SortButton, button, .{ .click = SortButton.click }),
                self.theme,
                width,
                &.{&.{.{ .text = label }}},
                look,
            ) });
            col += @intCast(width + 1);
        }
    }
    if (size.height > top and self.rows.len > 0) {
        const list_size: vxfw.Size = .{ .width = size.width, .height = size.height - top };
        try children.append(ctx.arena, .{
            .origin = .{ .row = top, .col = 0 },
            .surface = try self.drawList(ctx.withConstraints(list_size, .fromSize(list_size))),
        });
    }
    return .{ .size = size, .widget = owner, .buffer = &.{}, .children = children.items };
}

fn drawList(self: *SearchPane, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const bars = &self.bars;
    bars.vertical_scrollbar_thumb.style = self.theme.scrollbar;
    bars.vertical_scrollbar_hover_thumb.style = self.theme.scrollbar;
    bars.vertical_scrollbar_drag_thumb.style = self.theme.scrollbar_drag;
    var drawn = try bars.draw(ctx);
    const top_row = @min(bars.scroll_view.scroll.top, self.rows.len - 1);
    self.anchor = self.rows[top_row].key();
    if (drawn.children.len > 1) if (self.icons) |cache| {
        _ = try tui_icons.paintScrollbar(
            ctx.arena,
            cache,
            self.palette,
            ctx.cell_size,
            &drawn.children[1].surface,
            0,
            bars.vertical_thumb_top_row,
            bars.vertical_thumb_bottom_row -| bars.vertical_thumb_top_row,
            if (bars.is_dragging_vertical_thumb) self.theme.scrollbar_drag else self.theme.scrollbar,
            bars.is_dragging_vertical_thumb or bars.is_hovering_vertical_thumb,
        );
    };
    return drawn;
}

const SortButton = struct {
    pane: *SearchPane,
    grouped: bool,

    fn click(self: *SortButton, _: *vxfw.EventContext) !void {
        self.pane.clicked = .{ .grouped = self.grouped };
    }
};

const RowView = struct {
    pane: *SearchPane,
    row: Row,

    fn widget(self: *const RowView) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw, .measureFn = measure };
    }

    fn button(self: *RowView) vxfw.Widget {
        return clickable(RowView, self, .{ .click = click });
    }

    fn click(self: *RowView, _: *vxfw.EventContext) !void {
        self.pane.clicked = switch (self.row) {
            .agent => |group| .{ .agent = group.hit },
            .hit => |hit| .{ .hit = hit },
        };
    }

    fn measure(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Size {
        const self: *RowView = @ptrCast(@alignCast(ptr));
        return .{ .width = ctx.max.width orelse ctx.min.width, .height = self.row.height() };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *RowView = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse ctx.min.width;
        const size: vxfw.Size = .{ .width = width, .height = self.row.height() };
        const children = try ctx.arena.alloc(vxfw.SubSurface, if (self.row == .agent) 1 else 2);
        switch (self.row) {
            .agent => |group| children[0] = .{
                .origin = .{ .row = @intCast(size.height - 1), .col = 0 },
                .surface = try self.drawAgent(ctx, width, group),
            },
            .hit => |hit| for (children, try self.drawHit(ctx, width, hit), 0..) |*child, line, row| {
                child.* = .{ .origin = .{ .row = @intCast(row), .col = 0 }, .surface = line };
            },
        }
        return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = children };
    }

    fn drawAgent(self: *RowView, ctx: vxfw.DrawContext, width: u16, group: Row.Group) !vxfw.Surface {
        const pane = self.pane;
        const muted = pane.theme.role(.muted);
        var strong = pane.theme.role(.accent);
        strong.bold = true;
        const chevron = if (group.open) "\u{25be}" else "\u{25b8}";
        return row_view.row(ctx, self.button(), pane.theme, width, &.{
            &.{
                .{ .text = pane.agentName(pane.state.hits.items[group.hit].agent), .resolved = strong },
                .{ .text = " " },
                .{ .text = chevron, .resolved = pane.theme.decoration },
            },
            &.{.{ .text = try ctx.arena.print("{d}", .{group.count}), .resolved = muted }},
        }, pane.frame(.{}));
    }

    fn drawHit(self: *RowView, ctx: vxfw.DrawContext, width: u16, index: usize) ![2]vxfw.Surface {
        const pane = self.pane;
        const hit = pane.state.hits.items[index];
        const selected = index == pane.state.selected;
        const look = pane.frame(if (selected) pane.theme.selected else .{});
        const muted: vaxis.Style = if (selected) .{} else pane.theme.role(.muted);
        const agent = if (pane.state.wide and !pane.state.grouped)
            try ctx.arena.print(" · {s}", .{pane.agentName(hit.agent)})
        else
            "";
        var before = hit.snippet.before;
        while (before.len > 0 and ctx.stringWidth(before) > width / 3) {
            var iter = vaxis.unicode.graphemeIterator(before);
            const first = iter.next() orelse break;
            before = before[first.bytes(before).len..];
        }
        const cut: []const u8 = if (before.len < hit.snippet.before.len) "…" else "";
        return .{
            try row_view.row(ctx, self.button(), pane.theme, width, &.{
                &.{
                    .{ .text = searching.label(hit.kind), .resolved = .{ .bold = true } },
                    .{ .text = agent, .resolved = muted },
                },
                &.{.{ .text = try when(ctx.arena, hit.time), .resolved = muted }},
            }, look),
            try row_view.row(ctx, self.button(), pane.theme, width, &.{&.{
                .{ .text = cut },
                .{ .text = before },
                .{ .text = hit.snippet.match, .resolved = pane.theme.search_match },
                .{ .text = hit.snippet.after },
            }}, look),
        };
    }
};

fn when(arena: std.mem.Allocator, ms: i64) ![]const u8 {
    const at = local_time.local(ms);
    const months = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    return arena.print("{s} {d} {d:0>2}:{d:0>2}", .{ months[at.month - 1], at.day, at.hour, at.minute });
}

fn agentName(self: *const SearchPane, id: []const u8) []const u8 {
    for (self.agents) |agent| {
        if (std.mem.eql(u8, agent.id, id)) return if (agent.title.len > 0) agent.title else agent.name;
    }
    return if (std.mem.findScalarLast(u8, id, '/')) |slash| id[slash..] else "main";
}

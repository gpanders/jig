//! Non-modal prompt reference completion popup built on `vxfw.ListView`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const actions = @import("../../protocol/actions.zig");
const completion = @import("../completion.zig");
const tui_icons = @import("../icons.zig");
const layout = @import("../layout.zig");
const border = @import("border.zig");
const view_testing = @import("testing.zig");
const view_text = @import("text.zig");
const themes = @import("theme.zig");
const Theme = themes.Theme;

pub const max_visible_rows: u16 = 8;
pub const max_width: u16 = 72;

pub const CompletionMenu = struct {
    list: vxfw.ListView = .{
        .children = .{ .slice = &.{} },
        .draw_cursor = false,
        .wheel_scroll = .{ .amount = 3 },
    },
    clicked: ?usize = null,
    hovered: ?usize = null,
    last_selected: usize = 0,
    last_count: usize = 0,

    pub fn reset(self: *CompletionMenu) void {
        self.list.scroll = .{};
        self.list.cursor = 0;
        self.list.item_count = 0;
        self.clicked = null;
        self.hovered = null;
        self.last_selected = 0;
        self.last_count = 0;
    }

    pub fn draw(
        self: *CompletionMenu,
        ctx: vxfw.DrawContext,
        owner: vxfw.Widget,
        session: *const completion.Session,
        theme: *const Theme,
        palette: *const vaxis.Palette,
        icons: ?*tui_icons.Icons,
        anchor_row: u16,
        pane_rect: layout.Rect,
    ) Allocator.Error!?vxfw.SubSurface {
        if (anchor_row == 0 or pane_rect.width < 4) return null;

        const bordered = anchor_row >= 3 and pane_rect.width >= 10;
        const frame_rows: u16 = if (bordered) 2 else 0;
        const frame_cols: u16 = if (bordered) 2 else 0;
        const available_rows = anchor_row - frame_rows;
        if (available_rows == 0) return null;

        const item_count = session.filtered.len;
        const content_rows: u16 = if (item_count == 0)
            1
        else
            @intCast(@min(item_count, @min(available_rows, max_visible_rows)));

        const box_w: u16 = @min(pane_rect.width, max_width);
        const inner_w: u16 = box_w - frame_cols;
        const box_h: u16 = content_rows + frame_rows;
        const origin_row: u16 = anchor_row - box_h;
        const origin_col: u16 = pane_rect.x;

        var box = try vxfw.Surface.init(ctx.arena, owner, .{ .width = box_w, .height = box_h });
        @memset(box.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{} });
        if (bordered) {
            try border.draw(ctx, &box, theme, palette, icons, &.{});
        }

        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        if (bordered and box_w > 6) {
            if (try drawTitle(ctx, owner, session, theme, box_w)) |title| {
                try children.append(ctx.arena, title);
            }
        }

        const inner_origin: vxfw.RelativePoint = .{
            .row = @intCast(@intFromBool(bordered)),
            .col = @intCast(@intFromBool(bordered)),
        };

        if (item_count == 0) {
            self.last_count = 0;
            self.last_selected = 0;
            const msg = if (session.loading) "Loading…" else "No matches";
            var empty = try vxfw.Surface.init(ctx.arena, owner, .{ .width = inner_w, .height = 1 });
            @memset(empty.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{} });
            view_text.writeClipped(&empty, ctx, 1, 0, inner_w, msg, theme.role(.muted));
            try children.append(ctx.arena, .{ .origin = inner_origin, .surface = empty });
        } else {
            const clamped_sel = @min(session.selected, item_count - 1);
            const changed = clamped_sel != self.last_selected or item_count != self.last_count;
            self.list.cursor = @intCast(clamped_sel);
            self.list.item_count = @intCast(item_count);
            if (item_count != self.last_count) {
                if (self.list.scroll.top >= item_count) self.list.scroll = .{};
            }
            if (changed) {
                self.list.ensureScroll();
                self.last_selected = clamped_sel;
                self.last_count = item_count;
            }
            const state = try ctx.arena.create(RowBuilder);
            state.* = .{
                .arena = ctx.arena,
                .menu = self,
                .session = session,
                .theme = theme,
                .palette = palette,
                .icons = icons,
                .selected = clamped_sel,
                .width = inner_w,
            };
            self.list.children = .{
                .builder = .{ .userdata = state, .buildFn = RowBuilder.build },
            };
            const list_surface = try self.list.draw(ctx.withConstraints(
                .{ .width = inner_w, .height = content_rows },
                .{ .width = inner_w, .height = content_rows },
            ));
            try children.append(ctx.arena, .{ .origin = inner_origin, .surface = list_surface });
        }

        box.children = children.items;
        border.fillBackground(box, theme, palette);
        return .{
            .origin = .{ .row = @intCast(origin_row), .col = @intCast(origin_col) },
            .surface = box,
            .z_index = 1,
        };
    }
};

fn drawTitle(
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    session: *const completion.Session,
    theme: *const Theme,
    box_w: u16,
) Allocator.Error!?vxfw.SubSurface {
    const suffix = if (session.loading)
        "loading…"
    else if (session.incomplete)
        "more…"
    else
        "";
    const text = if (suffix.len > 0)
        try ctx.arena.print(
            " {s}{s} ({d} · {s}) ",
            .{ session.prefix, session.provider, session.filtered.len, suffix },
        )
    else
        try ctx.arena.print(" {s}{s} ({d}) ", .{ session.prefix, session.provider, session.filtered.len });
    const max_title_w = box_w - 4;
    const width: u16 = @intCast(@min(ctx.stringWidth(text), max_title_w));
    if (width == 0) return null;
    var title = try vxfw.Surface.init(ctx.arena, owner, .{ .width = width, .height = 1 });
    @memset(title.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{} });
    view_text.writeClipped(&title, ctx, 0, 0, width, text, theme.role(.hint));
    return .{ .origin = .{ .row = 0, .col = 2 }, .surface = title };
}

const RowBuilder = struct {
    arena: Allocator,
    menu: *CompletionMenu,
    session: *const completion.Session,
    theme: *const Theme,
    palette: *const vaxis.Palette,
    icons: ?*tui_icons.Icons,
    selected: usize,
    width: u16,

    fn build(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
        const self: *const RowBuilder = @ptrCast(@alignCast(ptr));
        if (idx >= self.session.filtered.len) return null;
        const item = self.session.items[self.session.filtered[idx]];
        const row = self.arena.create(ItemRow) catch return null;
        row.* = .{
            .menu = self.menu,
            .filtered_idx = idx,
            .label = item.label orelse item.value,
            .description = item.description orelse "",
            .icon = item.icon,
            .theme = self.theme,
            .palette = self.palette,
            .icons = self.icons,
            .is_selected = idx == self.selected,
            .is_hovered = if (self.menu.hovered) |h| h == idx else false,
            .width = self.width,
        };
        return row.widget();
    }
};

const ItemRow = struct {
    menu: *CompletionMenu,
    filtered_idx: usize,
    label: []const u8,
    description: []const u8,
    icon: ?[]const u8,
    theme: *const Theme,
    palette: *const vaxis.Palette,
    icons: ?*tui_icons.Icons,
    is_selected: bool,
    is_hovered: bool,
    width: u16,

    fn widget(self: *ItemRow) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = draw,
            .eventHandler = handleEvent,
            .mouse_shape = .pointer,
        };
    }

    fn handleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *ItemRow = @ptrCast(@alignCast(ptr));
        const mouse = switch (event) {
            .mouse => |m| m,
            else => return,
        };
        if (mouse.button == .wheel_up or mouse.button == .wheel_down) {
            return;
        }
        self.menu.hovered = self.filtered_idx;
        if (mouse.button == .left and mouse.type == .release) {
            self.menu.clicked = self.filtered_idx;
            ctx.consumeAndRedraw();
        }
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *ItemRow = @ptrCast(@alignCast(ptr));
        const w = ctx.max.width orelse self.width;
        const base_style: vaxis.Style = if (self.is_selected)
            self.theme.selected
        else if (self.is_hovered)
            themes.merge(self.theme.role(.accent), .{ .bold = true })
        else
            .{};
        var surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = w, .height = 1 });
        @memset(surf.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = base_style });
        if (w == 0) return surf;

        var col: u16 = @intFromBool(w > 2);
        if (self.icon) |name| {
            const icon_style = if (self.is_selected) base_style else self.theme.role(.accent);
            if (self.icons) |cache| {
                const fg = tui_icons.styleForeground(icon_style, self.palette);
                if (try cache.resolveCols(name, 1, fg, self.palette, ctx.cell_size)) |placed| {
                    if (col + placed.cols < w) {
                        try surf.addImage(ctx.arena, placed.image(col, 0));
                        col += placed.cols + 1;
                    }
                }
            } else if (col + 2 < w) {
                const glyph: []const u8 = if (std.mem.eql(u8, name, "folder")) "▸" else "·";
                surf.writeCell(col, 0, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = icon_style });
                col += 2;
            }
        }

        const desc_w: usize = if (self.description.len > 0) ctx.stringWidth(self.description) else 0;
        const label_w: usize = ctx.stringWidth(self.label);
        const room: usize = w -| col;
        const show_desc = desc_w > 0 and room > label_w + 4;
        const label_limit: u16 = if (show_desc)
            @intCast(@min(w, col + label_w))
        else
            w;
        view_text.writeClipped(&surf, ctx, col, 0, label_limit, self.label, base_style);
        if (show_desc) {
            const desc_col: u16 = @intCast(@min(w, col + label_w + 2));
            const desc_style = if (self.is_selected) base_style else themes.merge(base_style, self.theme.role(.muted));
            view_text.writeClipped(&surf, ctx, desc_col, 0, w, self.description, desc_style);
        }
        return surf;
    }
};

fn testSurfaceText(arena: Allocator, surface: vxfw.Surface) ![]const u8 {
    return view_testing.surfaceText(arena, surface);
}

test "CompletionMenu scrolls ListView in a small terminal, reports clicks, and shows loading/empty states" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 30, .height = 7 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const palette: vaxis.Palette = .{};
    var tag: u8 = 0;
    const owner: vxfw.Widget = .{
        .userdata = &tag,
        .drawFn = struct {
            fn f(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
                return vxfw.Surface.empty(.{ .userdata = undefined, .drawFn = f });
            }
        }.f,
    };

    var items: [20]actions.CompleteItem = undefined;
    var filtered: [20]usize = undefined;
    for (0..20) |i| {
        items[i] = .{
            .value = try arena.print("item-{d}", .{i}),
            .icon = "file",
        };
        filtered[i] = i;
    }
    var sess: completion.Session = .{
        .provider = "file",
        .prefix = "@",
        .can_complete = true,
        .can_resolve = true,
        .range = .{ .start = 0, .end = 1 },
        .query = "",
        .base = "",
        .items = &items,
        .filtered = &filtered,
        .selected = 15,
    };
    var menu: CompletionMenu = .{};
    const sub = (try menu.draw(ctx, owner, &sess, &themes.default, &palette, null, 5, .{
        .x = 0,
        .y = 0,
        .width = 30,
        .height = 5,
    })).?;
    try testing.expectEqual(@as(i17, 1), sub.z_index);
    try testing.expectEqual(@as(i17, 0), sub.origin.row);
    try testing.expectEqual(@as(u16, 5), sub.surface.size.height);
    const rendered = try testSurfaceText(arena, sub.surface);
    try testing.expect(std.mem.find(u8, rendered, "item-15") != null);

    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(testing.allocator);
    try sub.surface.hitTest(testing.allocator, &hits, .{ .row = 3, .col = 5 });
    var found_pointer = false;
    for (hits.items) |hit| {
        if (hit.widget.mouse_shape == .pointer) found_pointer = true;
    }
    try testing.expect(found_pointer);
    var ev_ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = arena, .cmds = .empty, .redraw = false };
    try hits.items[hits.items.len - 1].widget.handleEvent(&ev_ctx, .{
        .mouse = .{ .row = 0, .col = 0, .button = .left, .mods = .{}, .type = .release },
    });
    try testing.expectEqual(@as(?usize, 15), menu.clicked);
    ev_ctx.consume_event = false;
    try vxfw.MouseHandler.dispatch(&ev_ctx, hits.items, .{
        .row = 3,
        .col = 5,
        .button = .wheel_up,
        .mods = .{},
        .type = .press,
    });
    try testing.expect(ev_ctx.consume_event);
    try testing.expect(menu.list.scroll.pending_lines < 0);

    sess.filtered = &.{};
    sess.loading = true;
    const loading_sub = (try menu.draw(ctx, owner, &sess, &themes.default, &palette, null, 2, .{
        .x = 0,
        .y = 0,
        .width = 30,
        .height = 2,
    })).?;
    try testing.expectEqual(@as(u16, 1), loading_sub.surface.size.height);
    try testing.expect(std.mem.find(u8, try testSurfaceText(arena, loading_sub.surface), "Loading…") != null);

    sess.loading = false;
    const empty_sub = (try menu.draw(ctx, owner, &sess, &themes.default, &palette, null, 5, .{
        .x = 0,
        .y = 0,
        .width = 30,
        .height = 5,
    })).?;
    try testing.expect(std.mem.find(u8, try testSurfaceText(arena, empty_sub.surface), "No matches") != null);
}

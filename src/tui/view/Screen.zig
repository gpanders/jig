//! The whole terminal: the tab bar, the panes and the footer below them.
//! The next-key popup and the dialogs draw above all of them.

const Screen = @This();

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const View = @import("root.zig").View;
const row_view = @import("row.zig");
const dialog_view = @import("dialog.zig");
const Info = @import("Info.zig");
const view_text = @import("text.zig");
const themes = @import("theme.zig");
const editors = @import("../editor.zig");
const transcripts = @import("../transcript.zig");
const tui_options = @import("../options.zig");
const ui_spinner = @import("../spinner.zig");
const ui_icons = @import("../icons.zig");
const keycaps = @import("keycaps.zig");
pub const tab_bar = @import("tab_bar.zig");
const Look = tui_options.Look;
const layout = @import("../layout.zig");

io: std.Io,
arena: std.heap.ArenaAllocator,
theme: themes.Theme = themes.default,
look: Look = .default,
palette: *const ui_spinner.Palette = &.{},
animation: Animation,
/// Footer rows of segments.
footer_rows: []const []const row_view.Segment = &.{},
/// The open dialogs.
dialogs: ?*dialog_view.Dialogs = null,
info: ?*Info = null,
/// The text of the toast that shows over the focused pane's transcript.
toast: ?[]const u8 = null,
icons: ?*ui_icons.Icons = null,
/// True when the terminal supports Unicode image placeholders with truecolor.
placeholders: bool = false,
/// True when the terminal supports OSC 66 scaled text.
scaled_text: bool = false,
/// Pending key prefix title and entries for the non-modal next-key popup.
key_hints_prefix: []const u8 = "",
key_hints: []const KeyHint = &.{},
/// The last frame.
last: ?vxfw.Surface = null,
/// The panes of the frame being drawn.
panes: []const Pane = &.{},
/// Vertical split dividers drawn between side-by-side panes.
dividers: []const Divider = &.{},
/// The tabs in the top bar. None shows for fewer than two.
tabs: []const Tab = &.{},
/// Tab bar geometry from the last drawn frame.
tab_layout: tab_bar.Layout = .{},
/// First visible tab index when tabs overflow horizontally.
tab_scroll: u16 = 0,
/// Active tab index on the previous frame, used to keep tab switches scrolled into view.
last_active_tab: u16 = 0,
/// Currently hovered tab-bar target, if any.
hovered_tab: ?TabHit = null,
/// Tab index currently being drag-reordered, if any.
dragging_tab: ?u16 = null,
/// The last drawn frame's width method.
width_method: vaxis.gwidth.Method = .wcwidth,
/// Clickable pane-bar buttons from the last draw.
pane_buttons: []const PaneButton = &.{},
/// Currently hovered pane-bar button, if any.
hovered_pane_button: ?PaneButtonKey = null,

pub const PaneAction = enum {
    split_vertical,
    split_horizontal,
    info,
    zoom,
    close,
};

pub const PaneButtonKey = struct {
    pane_index: usize,
    action: PaneAction,

    pub fn eql(a: PaneButtonKey, b: PaneButtonKey) bool {
        return a.pane_index == b.pane_index and a.action == b.action;
    }
};

pub const PaneButton = struct {
    pane_index: usize,
    action: PaneAction,
    row: u16,
    rows: u16 = 1,
    col: u16,
    width: u16,

    fn contains(self: PaneButton, row: u16, col: u16) bool {
        return row >= self.row and row - self.row < self.rows and col >= self.col and col - self.col < self.width;
    }
};

/// One next-key entry shown in the pending-sequence popup.
pub const KeyHint = struct {
    key: []const u8,
    label: []const u8,
    more: bool = false,
};

/// One vertical split divider drawn between adjacent panes.
pub const Divider = struct {
    rect: layout.Rect,
    active: bool = false,
};

pub const PaneBarState = enum {
    idle,
    done,
    running,
    jobs,
    waiting,
    failed,
    surface,
};

/// A pane to draw: its view, the transcript it shows and its prompt.
pub const Pane = struct {
    view: *View,
    transcript: *transcripts.Transcript,
    editor: *editors.Editor,
    /// Where the pane goes within `area`.
    rect: layout.Rect = .{ .x = 0, .y = 0, .width = std.math.maxInt(u16), .height = std.math.maxInt(u16) },
    /// The row above the pane. Null for none.
    bar: ?[]const row_view.Segment = null,
    /// Program status shown by the pane bar's leading indicator.
    bar_state: PaneBarState = .idle,
    /// Whether the pane hides its prompt editor (for example, a surface pane).
    hide_editor: bool = false,
    /// Whether the pane has the focus, the cursor and the highlighted bar.
    focused: bool = true,
    /// Whether the pane bar shows split-right and split-down buttons.
    can_split: bool = false,
    /// Whether the pane bar shows a session-info button.
    can_info: bool = false,
    /// Whether the pane bar shows a zoom/unzoom toggle and whether it is zoomed.
    can_zoom: bool = false,
    zoomed: bool = false,
    /// Whether the pane bar shows a close button.
    can_close: bool = false,
};

/// A tab in the tab bar.
pub const Tab = tab_bar.Tab;
pub const TabState = tab_bar.State;
pub const TabStates = tab_bar.States;
pub const TabHit = tab_bar.Hit;
pub const tab_bar_rows = tab_bar.rows;

/// Height of chrome bars (tab bar and split pane headers) for the current capabilities.
pub fn barRows(self: *const Screen) u16 {
    return tab_bar.rowCount(self.scaled_text);
}

/// Returns the interactive tab-bar target at screen cell `(row, col)`, or null.
pub fn tabBarHit(self: *const Screen, row: u16, col: u16) ?TabHit {
    return self.tab_layout.hitAt(row, col);
}

/// Returns the destination tab index when dragging tab `current` to `col`.
pub fn tabDragTarget(self: *const Screen, col: u16, current: u16) u16 {
    return self.tab_layout.dragTarget(col, current);
}

const frame_retain_bytes = 1 << 20;

pub fn init(gpa: std.mem.Allocator, io: std.Io) Screen {
    return .{ .io = io, .arena = .init(gpa), .animation = .{ .io = io } };
}

pub fn deinit(self: *Screen) void {
    self.arena.deinit();
    self.* = undefined;
}

/// Draws what follows with `look`.
pub fn setLook(self: *Screen, look: Look) void {
    self.look = look;
    self.theme = look.theme;
    self.last = null;
}

pub fn widget(self: *Screen) vxfw.Widget {
    return .{ .userdata = self, .drawFn = typeErasedDrawFn };
}

/// The part of a window of `width` by `height` cells that the panes share.
/// The footer takes the rest.
pub fn area(self: *const Screen, width: u16, height: u16) layout.Rect {
    const footer: u16 = @intCast(@min(self.footer_rows.len, height -| 4));
    return .{ .x = 0, .y = 0, .width = width, .height = height - footer };
}

/// Draws one frame of `panes` and the footer into the window.
pub fn render(self: *Screen, win: vaxis.Window, panes: []const Pane) !void {
    std.debug.assert(panes.len > 0);
    self.last = null;
    self.pane_buttons = &.{};
    self.tab_layout = .{};
    _ = self.arena.reset(.{ .retain_with_limit = frame_retain_bytes });
    const screen = win.screen;
    self.width_method = screen.width_method;
    vxfw.DrawContext.init(screen.width_method);
    const covered = self.overlaid();
    var focused = &panes[0];
    for (panes) |*pane| {
        const rect = clip(pane.rect, self.area(win.width, win.height));
        pane.view.builder.palette = self.palette;
        pane.view.builder.icons = self.icons;
        pane.view.builder.placeholders = self.placeholders;
        try pane.view.prepare(pane.transcript, pane.editor, rect.width, screen.width_method);
        pane.view.overlaid = covered;
        pane.view.toast = if (pane.focused) self.toast else null;
        pane.view.prompt.cursor = self.look.cursor;
        if (pane.focused) focused = pane;
    }
    self.panes = panes;
    defer self.panes = &.{};
    const surface = try self.widget().draw(.{
        .arena = self.arena.allocator(),
        .min = .{},
        .max = .{ .width = win.width, .height = win.height },
        .cell_size = .{
            .width = if (screen.width == 0) 0 else screen.width_pix / screen.width,
            .height = if (screen.height == 0) 0 else screen.height_pix / screen.height,
        },
    });
    const normal = self.theme.role(.normal);
    const canvas: vaxis.Style = .{ .fg = normal.fg, .bg = normal.bg };
    if (canvas.fg != .default or canvas.bg != .default) {
        win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = canvas });
    } else {
        win.clear();
    }
    win.hideCursor();
    // When a dialog is open, its topmost input owns the terminal cursor.
    const typing = if (self.dialogs) |set| set.isEmpty() else true;
    drawSurface(surface, win, if (typing) focused.view.prompt.widget() else self.widget(), canvas);
    self.last = surface;
    for (panes) |pane| {
        const placed = for (surface.children) |child| {
            if (child.surface.widget.eql(pane.view.widget())) break child;
        } else {
            try pane.view.finish(null, win);
            continue;
        };
        try pane.view.finish(placed.surface, win.child(.{
            .x_off = @intCast(placed.origin.col),
            .y_off = @intCast(placed.origin.row),
            .width = placed.surface.size.width,
            .height = placed.surface.size.height,
        }));
    }
}

fn clip(rect: layout.Rect, bounds: layout.Rect) layout.Rect {
    const x = @min(rect.x, bounds.width);
    const y = @min(rect.y, bounds.height);
    return .{
        .x = x,
        .y = y,
        .width = @min(rect.width, bounds.width - x),
        .height = @min(rect.height, bounds.height - y),
    };
}

/// Appends the widgets under a point from the last frame, innermost last.
pub fn hitTest(self: *Screen, gpa: std.mem.Allocator, point: vxfw.Point, hits: *std.ArrayList(vxfw.HitResult)) !void {
    const surface = self.last orelse return;
    if (point.row >= surface.size.height or point.col >= surface.size.width) {
        return;
    }
    try surface.hitTest(gpa, hits, point);
}

pub fn isAnimation(self: *const Screen, w: vxfw.Widget) bool {
    return @intFromPtr(w.userdata) == @intFromPtr(&self.animation);
}

/// Redraws every `interval_ms` while spinners show, or stops when null.
/// Returns the tick to arm when the redraws start.
pub fn animate(self: *Screen, interval_ms: ?u16) ?vxfw.Tick {
    self.animation.interval_ms = interval_ms;
    const ms = interval_ms orelse return null;
    if (self.animation.armed) return null;
    self.animation.armed = true;
    return vxfw.Tick.in(self.io, ms, self.animation.widget()).tick;
}

/// Whether a modal dialog, an info box or the next-key popup covers the panes.
fn overlaid(self: *const Screen) bool {
    const modal_open = if (self.dialogs) |set| set.hasModal() else false;
    const info_open = if (self.info) |info| info.isOpen() else false;
    return modal_open or info_open or self.key_hints.len > 0;
}

fn drawTabBar(self: *Screen, ctx: vxfw.DrawContext, width: u16, now_ms: i64) std.mem.Allocator.Error!vxfw.Surface {
    const active: u16 = for (self.tabs, 0..) |tab, idx| {
        if (tab.current) break @intCast(idx);
    } else 0;
    const active_changed = active != self.last_active_tab;
    if (active_changed) {
        self.last_active_tab = active;
        if (active < self.tab_scroll) self.tab_scroll = active;
    }
    var drawn = try tab_bar.draw(ctx, width, .{
        .tabs = self.tabs,
        .theme = &self.theme,
        .palette = self.palette,
        .icons = self.icons,
        .width_method = self.width_method,
        .now_ms = now_ms,
        .scroll = &self.tab_scroll,
        .hovered = self.hovered_tab,
        .dragging = self.dragging_tab,
        .scaled_text = self.scaled_text,
        .widget = self.widget(),
    });
    if (active_changed and drawn.layout.overflowing and drawn.layout.rects.len > 0) {
        const last_vis = drawn.layout.rects[drawn.layout.rects.len - 1].index;
        if (active > last_vis) {
            self.tab_scroll = active;
            drawn = try tab_bar.draw(ctx, width, .{
                .tabs = self.tabs,
                .theme = &self.theme,
                .palette = self.palette,
                .icons = self.icons,
                .width_method = self.width_method,
                .now_ms = now_ms,
                .scroll = &self.tab_scroll,
                .hovered = self.hovered_tab,
                .dragging = self.dragging_tab,
                .scaled_text = self.scaled_text,
                .widget = self.widget(),
            });
        }
    }
    self.tab_layout = drawn.layout;
    return drawn.surface;
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Screen = @ptrCast(@alignCast(ptr));
    return self.drawScreen(ctx);
}

/// The pane-bar button at screen cell `(row, col)`, or null.
pub fn paneButtonAt(self: *const Screen, row: u16, col: u16) ?PaneButton {
    for (self.pane_buttons) |button| {
        if (button.contains(row, col)) return button;
    }
    return null;
}

const PaneBarColors = struct {
    bg: vaxis.Color,
    hover_bg: vaxis.Color,
    fg: vaxis.Color,
    accent: vaxis.Color,
    dim: bool,
};

fn paneBarColors(self: *const Screen, focused: bool) PaneBarColors {
    const bg_rgb = self.palette.bg orelse self.palette.ansi[0];
    const fg_rgb = self.palette.fg orelse self.palette.ansi[7];
    var bg: vaxis.Color = .default;
    var hover_bg: vaxis.Color = .default;
    var blended = false;
    if (self.palette.rgb) if (bg_rgb) |b| if (fg_rgb) |f| {
        bg = .{ .rgb = ui_spinner.blend(b, f, if (focused) 0.085 else 0.035) };
        hover_bg = .{ .rgb = ui_spinner.blend(b, f, 0.16) };
        blended = true;
    };
    const accent = if (self.theme.tab_accent.fg != .default)
        self.theme.tab_accent.fg
    else
        self.theme.role(.accent).fg;
    return .{
        .bg = bg,
        .hover_bg = hover_bg,
        .fg = if (focused) .default else self.theme.role(.muted).fg,
        .accent = accent,
        .dim = !focused and !blended,
    };
}

fn drawPaneFocusPip(
    self: *Screen,
    surf: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    bar_rows: u16,
    colors: PaneBarColors,
) std.mem.Allocator.Error!void {
    const pip_style: vaxis.Style = .{ .fg = colors.accent, .bg = colors.bg };
    if (self.icons) |cache| {
        const fg = ui_icons.styleForeground(pip_style, self.palette);
        if (try cache.resolveBleedRows("pane-focus", 1, bar_rows, fg, self.palette, ctx.cell_size)) |placed| {
            surf.writeCell(0, 0, .{
                .char = .{ .grapheme = " ", .width = 1 },
                .style = pip_style,
                .image = .{
                    .img_id = placed.id,
                    .options = .{ .size = .{ .rows = placed.rows, .cols = placed.cols } },
                },
            });
            return;
        }
    }
    surf.writeCell(0, 0, .{ .char = .{ .grapheme = "\u{258e}", .width = 1 }, .style = pip_style });
}

fn drawPaneStatusMark(
    self: *Screen,
    surf: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    col: u16,
    bar_rows: u16,
    state: PaneBarState,
    now_ms: i64,
    colors: PaneBarColors,
) std.mem.Allocator.Error!void {
    const spin_fg = if (self.theme.spinner.fg != .default) self.theme.spinner.fg else colors.accent;
    const fg: vaxis.Color = switch (state) {
        .running => spin_fg,
        .waiting => self.theme.role(.warning).fg,
        .failed => self.theme.role(.removed).fg,
        .done => self.theme.role(.added).fg,
        .jobs, .idle => self.theme.decoration.fg,
        .surface => return,
    };
    const mark_style: vaxis.Style = .{
        .fg = fg,
        .bg = colors.bg,
        .dim = (state == .idle or state == .jobs) and self.theme.decoration.dim,
    };
    if (self.icons) |cache| {
        const color = ui_icons.styleForeground(mark_style, self.palette);
        const placed: ?ui_icons.Placement = switch (state) {
            .running => try cache.resolveSpinnerRows(
                ui_spinner.default.interval_ms,
                now_ms,
                bar_rows,
                color,
                self.palette,
                ctx.cell_size,
            ),
            .waiting => try cache.resolvePulseRows("dot-filled", 1400, bar_rows, color, self.palette, ctx.cell_size),
            .failed, .done, .jobs, .idle => try cache.resolveRows(
                "dot-filled",
                bar_rows,
                color,
                self.palette,
                ctx.cell_size,
            ),
            .surface => null,
        };
        if (placed) |icon| {
            surf.writeCell(col, 0, .{
                .char = .{ .grapheme = " ", .width = 1 },
                .style = mark_style,
                .image = .{
                    .img_id = icon.id,
                    .options = .{ .size = .{ .rows = icon.rows, .cols = icon.cols } },
                },
            });
            return;
        }
    }
    const glyph: []const u8 = switch (state) {
        .running => ui_spinner.frameAt(ui_spinner.default.frames, ui_spinner.default.interval_ms, now_ms),
        .waiting, .failed, .done => "\u{25cf}",
        .jobs, .idle => "\u{00b7}",
        .surface => return,
    };
    const styled = if (state == .waiting)
        ui_spinner.pulseStyle(mark_style, 1400, now_ms, self.palette)
    else
        mark_style;
    surf.writeCell(col, 0, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = styled });
}

/// The pane-bar surface, with focus accent, live status mark, and controls.
fn drawPaneBar(
    self: *Screen,
    ctx: vxfw.DrawContext,
    pane_index: usize,
    pane: Pane,
    rect: layout.Rect,
    bar_rows: u16,
    bar: []const row_view.Segment,
    buttons: *std.ArrayList(PaneButton),
) std.mem.Allocator.Error!vxfw.Surface {
    const colors = self.paneBarColors(pane.focused);
    const style: vaxis.Style = .{ .bg = colors.bg, .fg = colors.fg, .dim = colors.dim };
    const btn_w: u16 = ui_icons.icon_cols;
    const base_count: u16 = @as(u16, @intFromBool(pane.can_info)) +
        @as(u16, @intFromBool(pane.can_zoom)) +
        @as(u16, @intFromBool(pane.can_close));
    const show_mark = pane.bar_state != .surface and rect.width >= 10;
    const prefix_w: u16 = if (show_mark) 1 + ui_icons.icon_cols + 1 else if (rect.width >= 4) 2 else 0;
    const full_count: u16 = base_count + @as(u16, if (pane.can_split) 2 else 0);
    const full_controls_w: u16 = if (full_count > 0) full_count * btn_w + (full_count - 1) + 2 else 0;
    const show_splits = pane.can_split and rect.width >= prefix_w + full_controls_w + 12;
    const count: u16 = base_count + @as(u16, if (show_splits) 2 else 0);
    const controls_w: u16 = if (count > 0) count * btn_w + (count - 1) + 2 else 0;
    const show_controls = controls_w > 0 and rect.width >= prefix_w + controls_w + 6;
    const show_sep = show_controls and rect.width >= prefix_w + controls_w + 10;
    const right_reserve: u16 = if (show_controls) controls_w + @as(u16, if (show_sep) 2 else 0) else 0;
    const text_w: u16 = rect.width -| prefix_w -| right_reserve;

    var surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = rect.width, .height = 1 });
    @memset(surf.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    if (pane.focused and rect.width > 0) {
        try self.drawPaneFocusPip(&surf, ctx, bar_rows, colors);
    }
    if (show_mark) {
        try self.drawPaneStatusMark(&surf, ctx, 1, bar_rows, pane.bar_state, pane.view.builder.now_ms, colors);
    }

    var bar_children: std.ArrayList(vxfw.SubSurface) = .empty;
    if (text_w > 0) {
        const text_surf = try row_view.row(ctx, self.widget(), &self.theme, text_w, bar, .{
            .fill = " ",
            .pad = 0,
            .now_ms = pane.view.builder.now_ms,
            .palette = self.palette,
            .icons = self.icons,
            .style = style,
        });
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = prefix_w }, .surface = text_surf });
    }
    if (show_controls) {
        if (show_sep) {
            const sep_col = rect.width - controls_w - 1;
            const sep_style: vaxis.Style = .{
                .fg = self.theme.decoration.fg,
                .bg = colors.bg,
                .dim = self.theme.decoration.dim,
            };
            surf.writeCell(sep_col, 0, .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = sep_style });
        }
        try self.appendPaneControls(ctx, pane_index, pane, show_splits, rect, bar_rows, colors, &bar_children, buttons);
    }
    surf.children = bar_children.items;
    if (bar_rows == 2) {
        const flat = try view_text.flattenRow(ctx.arena, surf);
        return view_text.centerRowInTwoRows(ctx.arena, self.widget(), flat);
    }
    return surf;
}

fn appendPaneControls(
    self: *Screen,
    ctx: vxfw.DrawContext,
    pane_index: usize,
    pane: Pane,
    show_splits: bool,
    rect: layout.Rect,
    bar_rows: u16,
    colors: PaneBarColors,
    bar_children: *std.ArrayList(vxfw.SubSurface),
    buttons: *std.ArrayList(PaneButton),
) std.mem.Allocator.Error!void {
    const btn_w: u16 = ui_icons.icon_cols;
    var col: u16 = rect.width - 1;
    const has_left = show_splits or pane.can_info;
    if (pane.can_close) {
        col -= btn_w;
        const btn = try self.drawPaneControl(ctx, pane_index, .close, "close", "\u{00d7}", bar_rows, colors);
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = col }, .surface = btn });
        try buttons.append(ctx.arena, .{
            .pane_index = pane_index,
            .action = .close,
            .row = rect.y,
            .rows = bar_rows,
            .col = rect.x + col,
            .width = btn_w,
        });
        if (pane.can_zoom or has_left) col -= 1;
    }
    if (pane.can_zoom) {
        col -= btn_w;
        const icon_name: []const u8 = if (pane.zoomed) "minimize" else "maximize";
        const fallback = if (pane.zoomed) "\u{2921}" else "\u{2922}";
        const btn = try self.drawPaneControl(ctx, pane_index, .zoom, icon_name, fallback, bar_rows, colors);
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = col }, .surface = btn });
        try buttons.append(ctx.arena, .{
            .pane_index = pane_index,
            .action = .zoom,
            .row = rect.y,
            .rows = bar_rows,
            .col = rect.x + col,
            .width = btn_w,
        });
        if (has_left) col -= 1;
    }
    if (pane.can_info) {
        col -= btn_w;
        const btn = try self.drawPaneControl(ctx, pane_index, .info, "info", "i", bar_rows, colors);
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = col }, .surface = btn });
        try buttons.append(ctx.arena, .{
            .pane_index = pane_index,
            .action = .info,
            .row = rect.y,
            .rows = bar_rows,
            .col = rect.x + col,
            .width = btn_w,
        });
        if (show_splits) col -= 1;
    }
    if (show_splits) {
        col -= btn_w;
        const down_btn = try self.drawPaneControl(
            ctx,
            pane_index,
            .split_horizontal,
            "split-down",
            "\u{229f}",
            bar_rows,
            colors,
        );
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = col }, .surface = down_btn });
        try buttons.append(ctx.arena, .{
            .pane_index = pane_index,
            .action = .split_horizontal,
            .row = rect.y,
            .rows = bar_rows,
            .col = rect.x + col,
            .width = btn_w,
        });
        col -= 1 + btn_w;
        const right_btn = try self.drawPaneControl(
            ctx,
            pane_index,
            .split_vertical,
            "split-right",
            "\u{25eb}",
            bar_rows,
            colors,
        );
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = col }, .surface = right_btn });
        try buttons.append(ctx.arena, .{
            .pane_index = pane_index,
            .action = .split_vertical,
            .row = rect.y,
            .rows = bar_rows,
            .col = rect.x + col,
            .width = btn_w,
        });
    }
}

fn drawPaneControl(
    self: *Screen,
    ctx: vxfw.DrawContext,
    pane_index: usize,
    action: PaneAction,
    icon_name: []const u8,
    fallback: []const u8,
    bar_rows: u16,
    colors: PaneBarColors,
) std.mem.Allocator.Error!vxfw.Surface {
    const hovered = if (self.hovered_pane_button) |h|
        h.eql(.{ .pane_index = pane_index, .action = action })
    else
        false;
    const cell_style: vaxis.Style = if (hovered) .{
        .bg = colors.hover_bg,
        .fg = if (action == .close) self.theme.role(.removed).fg else .default,
    } else .{
        .bg = colors.bg,
        .fg = self.theme.role(.muted).fg,
        .dim = colors.dim,
    };
    if (self.icons) |cache| {
        const color = ui_icons.styleForeground(cell_style, self.palette);
        if (try cache.resolveRows(icon_name, bar_rows, color, self.palette, ctx.cell_size)) |placement| {
            return ui_icons.iconSurface(ctx.arena, self.widget(), placement, cell_style);
        }
    }
    var surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = ui_icons.icon_cols, .height = 1 });
    @memset(surf.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = cell_style });
    surf.writeCell(0, 0, .{ .char = .{ .grapheme = fallback, .width = 1 }, .style = cell_style });
    return surf;
}

fn drawScreen(self: *Screen, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const size = ctx.max.size();
    // The screen is cleared before each frame, so the root needs no buffer.
    var surface: vxfw.Surface = .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = &.{} };
    if (size.height < 5 or size.width < 2) {
        return surface;
    }
    const bounds = self.area(size.width, size.height);
    const pane_rows = bounds.height;
    const footer_height = size.height - pane_rows;

    var docked: ?vxfw.Surface = null;
    if (self.dialogs) |set| {
        set.icons = self.icons;
        set.palette = self.palette;
        const max_dock_h: u16 = @min(@max(bounds.height / 2, 8), bounds.height -| 2);
        docked = try set.drawDocked(ctx, self.widget(), &self.theme, self.look.cursor, bounds.width, max_dock_h);
    }
    const dock_height: u16 = if (docked) |d| d.size.height else 0;
    const pane_bounds: layout.Rect = .{
        .x = bounds.x,
        .y = bounds.y,
        .width = bounds.width,
        .height = bounds.height -| dock_height,
    };

    var now_ms: i64 = 0;
    for (self.panes) |pane| {
        if (pane.focused) {
            now_ms = pane.view.builder.now_ms;
            break;
        }
    }
    var children: std.ArrayList(vxfw.SubSurface) = .empty;
    if (self.tabs.len > 1) {
        const bar = try self.drawTabBar(ctx, size.width, now_ms);
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = bar });
    } else {
        self.tab_layout = .{};
        self.tab_scroll = 0;
        self.hovered_tab = null;
        self.dragging_tab = null;
    }
    var hints_bottom: u16 = 0;
    var toast: ?vxfw.SubSurface = null;
    var pane_buttons: std.ArrayList(PaneButton) = .empty;
    for (self.panes, 0..) |pane, pane_index| {
        const rect = clip(pane.rect, pane_bounds);
        const bar_rows: u16 = if (pane.bar != null and rect.height > 0) @min(rect.height, self.barRows()) else 0;
        if (pane.bar) |bar| if (bar_rows > 0) {
            try children.append(ctx.arena, .{
                .origin = .{ .row = rect.y, .col = rect.x },
                .surface = try self.drawPaneBar(ctx, pane_index, pane, rect, bar_rows, bar, &pane_buttons),
            });
        };
        const view = pane.view;
        view.pane_focused = pane.focused;
        view.hide_editor = pane.hide_editor or dock_height > 0;
        const view_h = rect.height -| bar_rows;
        if (view_h > 0 and rect.width > 0) {
            var pane_ctx = ctx.withConstraints(
                .{ .width = rect.width, .height = view_h },
                .{ .width = rect.width, .height = view_h },
            );
            pane_ctx.arena = view.arena.allocator();
            try children.append(ctx.arena, .{
                .origin = .{ .row = rect.y + bar_rows, .col = rect.x },
                .surface = try view.draw(pane_ctx),
            });
        }
        if (pane.focused) {
            hints_bottom = rect.y +| bar_rows +| view.hints_bottom;
            now_ms = view.builder.now_ms;
            if (view.toast_pill) |pill| toast = .{
                .origin = .{ .row = pill.origin.row + rect.y + bar_rows, .col = pill.origin.col + rect.x },
                .surface = pill.surface,
                .z_index = pill.z_index,
            };
        }
    }
    for (self.dividers) |divider| {
        const rect = clip(divider.rect, pane_bounds);
        if (rect.width == 0 or rect.height == 0) continue;
        var bar = try vxfw.Surface.init(
            ctx.arena,
            self.widget(),
            .{ .width = rect.width, .height = rect.height },
        );
        const style = if (divider.active) self.theme.scrollbar_drag else self.theme.border;
        for (0..rect.height) |row| {
            bar.writeCell(0, @intCast(row), .{
                .char = .{ .grapheme = "│", .width = 1 },
                .style = style,
            });
        }
        if (self.icons) |cache| {
            try ui_icons.paintBorders(cache, self.palette, ctx.cell_size, &bar);
        }
        try children.append(ctx.arena, .{
            .origin = .{ .row = rect.y, .col = rect.x },
            .surface = bar,
        });
    }
    if (docked) |d| if (dock_height > 0) {
        const dock_origin: vxfw.Point = .{
            .row = pane_bounds.height,
            .col = (size.width -| d.size.width) / 2,
        };
        if (self.dialogs) |set| set.setDockOrigin(dock_origin);
        try children.append(ctx.arena, .{
            .origin = .{ .row = @intCast(dock_origin.row), .col = @intCast(dock_origin.col) },
            .surface = d,
        });
    };
    for (0..footer_height) |index| {
        try children.append(ctx.arena, .{
            .origin = .{ .row = @intCast(pane_rows + index), .col = 0 },
            .surface = try row_view.row(
                ctx,
                self.widget(),
                &self.theme,
                size.width,
                self.footer_rows[index],
                .{ .now_ms = now_ms, .palette = self.palette, .icons = self.icons, .style = self.theme.footer },
            ),
        });
    }

    const dialog_open = if (self.dialogs) |set| !set.isEmpty() else false;
    const info_open = if (self.info) |info| info.isOpen() else false;
    if (self.key_hints.len > 0 and !dialog_open and !info_open) {
        if (try self.drawKeyHints(ctx, size.width, hints_bottom)) |popup| {
            try children.append(ctx.arena, popup);
        }
    }
    if (self.info) |info| {
        if (try info.draw(ctx, self.widget(), &self.theme, self.palette, self.icons, size)) |box| {
            try children.append(ctx.arena, box);
        }
    }
    if (self.dialogs) |set| {
        set.icons = self.icons;
        set.palette = self.palette;
        try children.appendSlice(
            ctx.arena,
            try set.drawModals(ctx, self.widget(), &self.theme, self.look.cursor, size),
        );
    }
    if (toast) |placed| try children.append(ctx.arena, placed);
    self.pane_buttons = pane_buttons.items;
    surface.children = children.items;
    return surface;
}

/// Draws a compact non-modal overlay that ends above row `max_rows` and
/// lists the next keys of a pending sequence or the bindings of the active
/// mode.
const KeyHintsLayout = struct {
    num_cols: usize,
    rows: usize,
    shown_count: usize,
    key_ws: [3]u16,
    col_ws: [3]u16,
    total_inner: u16,
};

fn layoutKeyHints(
    self: *const Screen,
    ctx: vxfw.DrawContext,
    rendered_keys: []const ?keycaps.Rendered,
    total_width: u16,
    max_col_rows: usize,
) KeyHintsLayout {
    const max_cols: usize = 3;
    var num_cols: usize = @min((self.key_hints.len + max_col_rows - 1) / max_col_rows, max_cols);
    var res: KeyHintsLayout = .{
        .num_cols = 0,
        .rows = 0,
        .shown_count = 0,
        .key_ws = .{ 0, 0, 0 },
        .col_ws = .{ 0, 0, 0 },
        .total_inner = 0,
    };
    while (num_cols > 0) : (num_cols -= 1) {
        res.num_cols = num_cols;
        res.rows = @min((self.key_hints.len + num_cols - 1) / num_cols, max_col_rows);
        res.shown_count = @min(self.key_hints.len, res.rows * num_cols);
        res.key_ws = .{ 0, 0, 0 };
        res.col_ws = .{ 0, 0, 0 };
        for (0..num_cols) |c| {
            const start = c * res.rows;
            const end = @min(start + res.rows, res.shown_count);
            var kw: u16 = 0;
            var lw: u16 = 0;
            for (self.key_hints[start..end], start..) |entry, idx| {
                const w: u16 = if (rendered_keys[idx]) |rk| rk.width else @intCast(ctx.stringWidth(entry.key));
                kw = @max(kw, w);
                lw = @max(lw, @as(u16, @intCast(ctx.stringWidth(entry.label))));
            }
            res.key_ws[c] = kw;
            res.col_ws[c] = kw + 2 + lw;
        }
        res.total_inner = 0;
        for (0..num_cols) |c| {
            if (c > 0) res.total_inner += 3;
            res.total_inner += res.col_ws[c];
        }
        if (num_cols == 1 or res.total_inner + 4 <= total_width) break;
    }
    return res;
}

fn drawKeyHints(
    self: *Screen,
    ctx: vxfw.DrawContext,
    total_width: u16,
    max_rows: u16,
) std.mem.Allocator.Error!?vxfw.SubSurface {
    if (total_width < 8 or max_rows < 3 or self.key_hints.len == 0) return null;
    const max_col_rows: usize = max_rows - 2;
    if (max_col_rows == 0) return null;
    const arena = ctx.arena;
    const rendered_keys = try arena.alloc(?keycaps.Rendered, self.key_hints.len);
    for (self.key_hints, 0..) |entry, idx| {
        rendered_keys[idx] = try keycaps.renderKey(
            arena,
            ctx,
            entry.key,
            self.icons,
            self.theme.focus,
            self.palette,
        );
    }
    const title_rendered = try keycaps.renderKey(
        arena,
        ctx,
        self.key_hints_prefix,
        self.icons,
        self.theme.role(.hint),
        self.palette,
    );
    const title_text = if (title_rendered) |tr| tr.text else self.key_hints_prefix;
    const grid = self.layoutKeyHints(ctx, rendered_keys, total_width, max_col_rows);
    const title_w: u16 = if (title_rendered) |tr| tr.width else @intCast(ctx.stringWidth(self.key_hints_prefix));
    const box_w = @min(total_width, @max(grid.total_inner, title_w + 2) + 4);
    const box_h: u16 = @intCast(grid.rows + 2);
    var box = try vxfw.Surface.init(arena, self.widget(), .{ .width = box_w, .height = box_h });
    @memset(box.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
    writePopupBorders(&box, ctx, title_text, self.theme.border, self.theme.role(.hint));
    if (title_rendered) |tr| {
        if (box_w > 4) keycaps.applySpans(&box, 2, 0, box_w - 2, tr.spans);
    }
    const inner_max = box_w - 2;
    var col_x: u16 = 2;
    for (0..grid.num_cols) |c| {
        const start = c * grid.rows;
        const end = @min(start + grid.rows, grid.shown_count);
        const col_limit = @min(col_x + grid.col_ws[c], inner_max);
        for (self.key_hints[start..end], 0.., start..) |entry, r_idx, idx| {
            const row: u16 = @intCast(r_idx + 1);
            if (rendered_keys[idx]) |rk| {
                view_text.writeClipped(&box, ctx, col_x, row, col_limit, rk.text, self.theme.focus);
                keycaps.applySpans(&box, col_x, row, col_limit, rk.spans);
            } else {
                view_text.writeClipped(&box, ctx, col_x, row, col_limit, entry.key, self.theme.focus);
            }
            const label_col: u16 = @min(col_x + grid.key_ws[c] + 2, col_limit);
            const label_style: vaxis.Style = if (entry.more) self.theme.role(.muted) else .{};
            view_text.writeClipped(&box, ctx, label_col, row, col_limit, entry.label, label_style);
        }
        col_x = @min(col_x + grid.col_ws[c] + 3, inner_max);
    }
    if (self.icons) |cache| {
        try ui_icons.paintBorders(cache, self.palette, ctx.cell_size, &box);
    }
    return .{
        .origin = .{ .row = @intCast(max_rows - box_h), .col = @intCast(total_width - box_w) },
        .surface = box,
        .z_index = 1,
    };
}

fn writePopupBorders(
    box: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    title: []const u8,
    style: vaxis.Style,
    title_style: vaxis.Style,
) void {
    const w = box.size.width;
    view_text.drawBorder(box, .{ "┌", "┐", "└", "┘" }, style);
    if (title.len > 0 and w > 4) {
        box.writeCell(1, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        var col: u16 = 2;
        var iter = ctx.graphemeIterator(title);
        while (iter.next()) |grapheme| {
            const bytes = grapheme.bytes(title);
            const gw: u16 = @intCast(@max(ctx.stringWidth(bytes), 1));
            if (col + gw + 1 >= w) break;
            box.writeCell(col, 0, .{
                .char = .{ .grapheme = bytes, .width = @intCast(gw) },
                .style = title_style,
            });
            col += gw;
        }
        if (col < w - 1) box.writeCell(col, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
}

const max_surface_depth: usize = 64;

const SurfaceFrame = struct {
    children: []const vxfw.SubSurface,
    win: vaxis.Window,
    next: usize = 0,
};

fn surfaceVisible(win: vaxis.Window) bool {
    const win_top: i32 = @max(0, -win.y_off, -win.parent_y_off);
    const win_left: i32 = @max(0, -win.x_off, -win.parent_x_off);
    return win_top < win.height and win_left < win.width;
}

fn imageCols(placement: vaxis.Image.Placement) u16 {
    if (placement.options.size) |size| {
        if (size.cols) |cols| return cols;
    }
    return 1;
}

fn sliceImage(
    placement: vaxis.Image.Placement,
    start_col: u32,
    slice_start: u32,
    slice_end: u32,
) ?vaxis.Image.Placement {
    const cols: u32 = imageCols(placement);
    if (cols == 0) return null;
    const end_col = start_col + cols;
    const clamped_start = @max(start_col, slice_start);
    const clamped_end = @min(end_col, slice_end);
    if (clamped_start >= clamped_end) return null;
    if (clamped_start == start_col and clamped_end == end_col) return placement;

    const region = placement.options.clip_region orelse {
        if (placement.options.scale != .fill) return null;
        var out = placement;
        const rows = if (out.options.size) |s| s.rows else null;
        out.options.size = .{
            .rows = rows,
            .cols = @intCast(clamped_end - clamped_start),
        };
        return out;
    };
    const pixel_width: u32 = region.width orelse return null;
    if (pixel_width == 0) return null;

    const pixel_x: u32 = region.x orelse 0;
    const new_x = pixel_x + ((clamped_start - start_col) * pixel_width) / cols;
    const new_end = pixel_x + ((clamped_end - start_col) * pixel_width) / cols;
    if (new_end <= new_x) return null;
    const cast_x = std.math.cast(u16, new_x) orelse return null;
    const cast_w = std.math.cast(u16, new_end - new_x) orelse return null;

    var out = placement;
    out.options.clip_region = .{
        .x = cast_x,
        .y = region.y,
        .width = cast_w,
        .height = region.height,
    };
    const rows = if (out.options.size) |s| s.rows else null;
    out.options.size = .{
        .rows = rows,
        .cols = @intCast(clamped_end - clamped_start),
    };
    return out;
}

fn occludeRowImages(screen: *vaxis.Screen, abs_row: u16, cover_left: u16, cover_right: u16) void {
    std.debug.assert(abs_row < screen.height);
    std.debug.assert(cover_left <= cover_right);
    std.debug.assert(cover_right <= screen.width);
    const row_start = @as(usize, abs_row) * screen.width;
    const row_cells = screen.buf[row_start..][0..screen.width];

    var col: u16 = 0;
    while (col < cover_right) : (col += 1) {
        const placement = row_cells[col].image orelse continue;
        if (placement.placeholder != null) continue;
        const start_col: u32 = col;
        const end_col: u32 = @min(start_col + imageCols(placement), screen.width);
        if (end_col <= cover_left) continue;

        row_cells[col].image = null;
        if (start_col < cover_left) {
            row_cells[col].image = sliceImage(placement, start_col, start_col, cover_left);
        }
        if (end_col > cover_right) {
            row_cells[cover_right].image = sliceImage(placement, start_col, cover_right, end_col);
        }
    }
}

fn clippedRowImage(cells: []const vaxis.Cell, left: usize, right: usize) ?vaxis.Image.Placement {
    var pre: usize = 0;
    while (pre < left) : (pre += 1) {
        const placement = cells[pre].image orelse continue;
        if (placement.placeholder != null) continue;
        if (sliceImage(placement, @intCast(pre), @intCast(left), @intCast(right))) |clipped| {
            return clipped;
        }
    }
    return null;
}

fn paintSurface(
    surface: vxfw.Surface,
    win: vaxis.Window,
    focused: vxfw.Widget,
    canvas: vaxis.Style,
    has_images: *bool,
) void {
    const win_top: i32 = @max(0, -win.y_off, -win.parent_y_off);
    const win_left: i32 = @max(0, -win.x_off, -win.parent_x_off);
    if (surface.buffer.len > 0) {
        const width = surface.size.width;
        const top: usize = @intCast(win_top);
        const left: usize = @intCast(win_left);
        const bottom = @min(surface.size.height, win.height);
        const right = @min(width, win.width);
        const raw_left = @as(i32, @intCast(left)) + win.x_off;
        if (top < bottom and left < right and raw_left < win.screen.width) {
            const abs_left: u16 = @intCast(raw_left);
            const abs_right: u16 = @intCast(@min(@as(i32, @intCast(right)) + win.x_off, win.screen.width));
            const visible_right = left + (abs_right - abs_left);
            const has_canvas = canvas.fg != .default or canvas.bg != .default;
            var row = top;
            while (row < bottom) : (row += 1) {
                const raw_row = @as(i32, @intCast(row)) + win.y_off;
                if (raw_row >= win.screen.height) break;
                const abs_row: u16 = @intCast(raw_row);
                if (has_images.*) occludeRowImages(win.screen, abs_row, abs_left, abs_right);

                const cells = surface.buffer[row * width ..][0..width];
                const carried = if (left > 0) clippedRowImage(cells, left, visible_right) else null;
                var col = left;
                while (col < visible_right) : (col += 1) {
                    var cell = cells[col];
                    if (col == left and cell.image == null) cell.image = carried;
                    if (cell.image) |placement| {
                        if (placement.placeholder == null) {
                            cell.image = sliceImage(placement, @intCast(col), @intCast(col), @intCast(visible_right));
                            if (cell.image != null) has_images.* = true;
                        }
                    }
                    if (has_canvas) {
                        if (cell.style.fg == .default) cell.style.fg = canvas.fg;
                        if (cell.style.bg == .default) cell.style.bg = canvas.bg;
                    }
                    win.writeCell(@intCast(col), @intCast(row), cell);
                }
            }
        }
    }
    if (surface.cursor) |cursor| {
        if (surface.widget.eql(focused)) {
            win.showCursor(cursor.col, cursor.row);
            win.setCursorShape(cursor.shape);
        }
    }
    if (surface.children.len > 1) {
        var needs_sort = false;
        for (surface.children[1..], surface.children[0 .. surface.children.len - 1]) |cur, prev| {
            if (vxfw.SubSurface.lessThan({}, cur, prev)) {
                needs_sort = true;
                break;
            }
        }
        if (needs_sort) std.sort.insertion(vxfw.SubSurface, surface.children, {}, vxfw.SubSurface.lessThan);
    }
}

/// Draws `root` and its children into `win`, as `vxfw.Surface.render`
/// does, but fills default colors from `canvas`, skips surfaces and rows
/// outside the window, and clips image placements covered by later surfaces.
fn drawSurface(root: vxfw.Surface, win: vaxis.Window, focused: vxfw.Widget, canvas: vaxis.Style) void {
    if (!surfaceVisible(win)) return;
    var has_images = false;
    paintSurface(root, win, focused, canvas, &has_images);
    if (root.children.len == 0) return;

    var stack: [max_surface_depth]SurfaceFrame = undefined;
    var depth: usize = 1;
    stack[0] = .{ .children = root.children, .win = win };
    while (depth > 0) {
        const frame = &stack[depth - 1];
        if (frame.next >= frame.children.len) {
            depth -= 1;
            continue;
        }
        const child = frame.children[frame.next];
        frame.next += 1;
        const child_win = frame.win.child(.{
            .x_off = @intCast(child.origin.col),
            .y_off = @intCast(child.origin.row),
            .width = @intCast(child.surface.size.width),
            .height = @intCast(child.surface.size.height),
        });
        if (!surfaceVisible(child_win)) continue;
        paintSurface(child.surface, child_win, focused, canvas, &has_images);
        if (child.surface.children.len > 0) {
            std.debug.assert(depth < max_surface_depth);
            stack[depth] = .{ .children = child.surface.children, .win = child_win };
            depth += 1;
        }
    }
}

/// Redraws while spinners show. Each spinner picks its frame from the time
/// of the frame, so one timer serves them all.
const Animation = struct {
    io: std.Io,
    /// How often to redraw, or null to stop.
    interval_ms: ?u16 = null,
    /// A tick waits.
    armed: bool = false,

    fn widget(self: *Animation) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = handle, .drawFn = draw };
    }

    fn handle(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Animation = @ptrCast(@alignCast(ptr));
        if (event != .tick) return;
        const ms = self.interval_ms orelse {
            self.armed = false;
            return;
        };
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const step: i64 = @max(ms, 1);
        const wait: u32 = @intCast(step - @mod(now_ms, step));
        try ctx.tick(@max(wait, 1), self.widget());
        ctx.redraw = true;
    }

    fn draw(ptr: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Animation = @ptrCast(@alignCast(ptr));
        return vxfw.Surface.empty(self.widget());
    }
};

const testing = std.testing;
const view_testing = @import("testing.zig");

fn dummyDraw(_: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    unreachable;
}

fn fillSurface(
    arena: std.mem.Allocator,
    widget_id: *u8,
    width: u16,
    height: u16,
    grapheme: []const u8,
) !vxfw.Surface {
    const w: vxfw.Widget = .{ .userdata = widget_id, .drawFn = dummyDraw };
    const surface = try vxfw.Surface.init(arena, w, .{ .width = width, .height = height });
    @memset(surface.buffer, .{ .char = .{ .grapheme = grapheme, .width = 1 } });
    return surface;
}

test "drawSurface preserves z-order, nested offsets, clipping, and focused cursor" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fix: view_testing.Fixture = undefined;
    try fix.init(4, 6);
    defer fix.deinit();

    var ids: [5]u8 = .{ 0, 1, 2, 3, 4 };
    var root = try fillSurface(arena, &ids[0], 6, 4, ".");

    // Put the higher z_index child first so sorting must move the lower one beneath it.
    var top = try fillSurface(arena, &ids[1], 2, 1, "T");
    var top_inner = try fillSurface(arena, &ids[2], 1, 1, "X");
    top_inner.cursor = .{ .row = 0, .col = 0, .shape = .beam };
    top.children = try arena.dupe(vxfw.SubSurface, &.{
        .{ .origin = .{ .row = 0, .col = 1 }, .surface = top_inner, .z_index = 0 },
    });

    var low = try fillSurface(arena, &ids[3], 4, 2, "L");
    low.cursor = .{ .row = 0, .col = 0, .shape = .block };

    // Partially clipped child with negative column offset.
    const clipped = try fillSurface(arena, &ids[4], 3, 1, "C");

    root.children = try arena.dupe(vxfw.SubSurface, &.{
        .{ .origin = .{ .row = 1, .col = 2 }, .surface = top, .z_index = 5 },
        .{ .origin = .{ .row = 1, .col = 1 }, .surface = low, .z_index = 1 },
        .{ .origin = .{ .row = 3, .col = -1 }, .surface = clipped, .z_index = 2 },
    });

    const focused: vxfw.Widget = .{ .userdata = &ids[2], .drawFn = dummyDraw };
    drawSurface(root, fix.win, focused, .{});

    try testing.expectEqualStrings("......", try fix.row(0, arena));
    try testing.expectEqualStrings(".LTXL.", try fix.row(1, arena));
    try testing.expectEqualStrings(".LLLL.", try fix.row(2, arena));
    try testing.expectEqualStrings("CC....", try fix.row(3, arena));
    try testing.expect(fix.screen.cursor_vis);
    try testing.expectEqual(@as(u16, 3), fix.screen.cursor.col);
    try testing.expectEqual(@as(u16, 1), fix.screen.cursor.row);
    try testing.expectEqual(vaxis.Cell.CursorShape.beam, fix.screen.cursor_shape);
}

test "drawSurface handles nested surfaces up to max_surface_depth" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fix: view_testing.Fixture = undefined;
    try fix.init(1, 2);
    defer fix.deinit();

    var id: u8 = 0;
    const w: vxfw.Widget = .{ .userdata = &id, .drawFn = dummyDraw };
    var current = try fillSurface(arena, &id, 1, 1, "Z");
    for (0..max_surface_depth) |_| {
        const children = try arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = current, .z_index = 0 },
        });
        current = .{ .size = .{ .width = 2, .height = 1 }, .widget = w, .buffer = &.{}, .children = children };
    }
    drawSurface(current, fix.win, w, .{});
    try testing.expectEqualStrings("Z", fix.screen.readCell(0, 0).?.char.grapheme);
}

fn pictureSurface(
    arena: std.mem.Allocator,
    widget_id: *u8,
    width: u16,
    height: u16,
    img_id: u32,
    pixel_width: u16,
    pixel_height: u16,
) !vxfw.Surface {
    const w: vxfw.Widget = .{ .userdata = widget_id, .drawFn = dummyDraw };
    const surface = try vxfw.Surface.init(arena, w, .{ .width = width, .height = height });
    for (0..height) |row| {
        const top: u16 = @intCast((row * pixel_height) / height);
        const bottom: u16 = @intCast(((row + 1) * pixel_height) / height);
        surface.buffer[row * width].image = .{
            .img_id = img_id,
            .options = .{
                .clip_region = .{ .x = 0, .y = top, .width = pixel_width, .height = bottom - top },
                .size = .{ .rows = 1, .cols = width },
            },
        };
    }
    return surface;
}

test "drawSurface splits and clips image placements covered by overlays" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fix: view_testing.Fixture = undefined;
    try fix.init(5, 12);
    defer fix.deinit();

    var ids: [6]u8 = .{ 0, 1, 2, 3, 4, 5 };
    var root = try fillSurface(arena, &ids[0], 12, 5, ".");
    const pic = try pictureSurface(arena, &ids[1], 10, 5, 7, 100, 100);
    const center = try fillSurface(arena, &ids[2], 4, 1, "M");
    const left_cover = try fillSurface(arena, &ids[3], 4, 1, "L");
    const right_cover = try fillSurface(arena, &ids[4], 5, 1, "R");
    const full_cover = try fillSurface(arena, &ids[5], 10, 1, "F");

    root.children = try arena.dupe(vxfw.SubSurface, &.{
        .{ .origin = .{ .row = 0, .col = 1 }, .surface = pic, .z_index = 0 },
        .{ .origin = .{ .row = 0, .col = 4 }, .surface = center, .z_index = 1 },
        .{ .origin = .{ .row = 1, .col = 0 }, .surface = left_cover, .z_index = 1 },
        .{ .origin = .{ .row = 2, .col = 7 }, .surface = right_cover, .z_index = 1 },
        .{ .origin = .{ .row = 3, .col = 1 }, .surface = full_cover, .z_index = 1 },
    });

    const focused: vxfw.Widget = .{ .userdata = &ids[0], .drawFn = dummyDraw };
    drawSurface(root, fix.win, focused, .{});

    const left_slice = fix.screen.readCell(1, 0).?.image.?;
    try testing.expectEqual(@as(u32, 7), left_slice.img_id);
    try testing.expectEqual(@as(?u16, 3), left_slice.options.size.?.cols);
    try testing.expectEqual(@as(?u16, 0), left_slice.options.clip_region.?.x);
    try testing.expectEqual(@as(?u16, 30), left_slice.options.clip_region.?.width);
    for (2..8) |col| try testing.expectEqual(null, fix.screen.readCell(@intCast(col), 0).?.image);
    const right_slice = fix.screen.readCell(8, 0).?.image.?;
    try testing.expectEqual(@as(?u16, 3), right_slice.options.size.?.cols);
    try testing.expectEqual(@as(?u16, 70), right_slice.options.clip_region.?.x);
    try testing.expectEqual(@as(?u16, 30), right_slice.options.clip_region.?.width);

    for (0..4) |col| try testing.expectEqual(null, fix.screen.readCell(@intCast(col), 1).?.image);
    const right_only = fix.screen.readCell(4, 1).?.image.?;
    try testing.expectEqual(@as(?u16, 7), right_only.options.size.?.cols);
    try testing.expectEqual(@as(?u16, 30), right_only.options.clip_region.?.x);
    try testing.expectEqual(@as(?u16, 70), right_only.options.clip_region.?.width);

    const left_only = fix.screen.readCell(1, 2).?.image.?;
    try testing.expectEqual(@as(?u16, 6), left_only.options.size.?.cols);
    try testing.expectEqual(@as(?u16, 0), left_only.options.clip_region.?.x);
    try testing.expectEqual(@as(?u16, 60), left_only.options.clip_region.?.width);
    for (2..12) |col| try testing.expectEqual(null, fix.screen.readCell(@intCast(col), 2).?.image);

    for (0..12) |col| try testing.expectEqual(null, fix.screen.readCell(@intCast(col), 3).?.image);

    const untouched = fix.screen.readCell(1, 4).?.image.?;
    try testing.expectEqual(@as(?u16, 10), untouched.options.size.?.cols);
    try testing.expectEqual(@as(?u16, 0), untouched.options.clip_region.?.x);
    try testing.expectEqual(@as(?u16, 100), untouched.options.clip_region.?.width);
}

test "drawSurface drops zero-pixel image slices and unclipped partial placements" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fix: view_testing.Fixture = undefined;
    try fix.init(2, 10);
    defer fix.deinit();

    var ids: [4]u8 = .{ 0, 1, 2, 3 };
    var root = try fillSurface(arena, &ids[0], 10, 2, ".");
    const tiny = try pictureSurface(arena, &ids[1], 10, 1, 8, 2, 20);
    const no_clip_widget: vxfw.Widget = .{ .userdata = &ids[2], .drawFn = dummyDraw };
    const no_clip = try vxfw.Surface.init(arena, no_clip_widget, .{ .width = 10, .height = 1 });
    no_clip.buffer[0].image = .{
        .img_id = 9,
        .options = .{ .size = .{ .rows = 1, .cols = 10 } },
    };
    const cover = try fillSurface(arena, &ids[3], 9, 2, "X");

    root.children = try arena.dupe(vxfw.SubSurface, &.{
        .{ .origin = .{ .row = 0, .col = 0 }, .surface = tiny, .z_index = 0 },
        .{ .origin = .{ .row = 1, .col = 0 }, .surface = no_clip, .z_index = 0 },
        .{ .origin = .{ .row = 0, .col = 1 }, .surface = cover, .z_index = 1 },
    });

    const focused: vxfw.Widget = .{ .userdata = &ids[0], .drawFn = dummyDraw };
    drawSurface(root, fix.win, focused, .{});

    for (0..10) |col| {
        try testing.expectEqual(null, fix.screen.readCell(@intCast(col), 0).?.image);
        try testing.expectEqual(null, fix.screen.readCell(@intCast(col), 1).?.image);
    }
}

test "drawSurface clips image placements at left and right window edges" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fix: view_testing.Fixture = undefined;
    try fix.init(2, 6);
    defer fix.deinit();

    var ids: [3]u8 = .{ 0, 1, 2 };
    var root = try fillSurface(arena, &ids[0], 6, 2, ".");
    const left_off = try pictureSurface(arena, &ids[1], 10, 1, 11, 100, 20);
    const right_off = try pictureSurface(arena, &ids[2], 10, 1, 12, 100, 20);

    root.children = try arena.dupe(vxfw.SubSurface, &.{
        .{ .origin = .{ .row = 0, .col = -2 }, .surface = left_off, .z_index = 0 },
        .{ .origin = .{ .row = 1, .col = 2 }, .surface = right_off, .z_index = 0 },
    });

    const focused: vxfw.Widget = .{ .userdata = &ids[0], .drawFn = dummyDraw };
    drawSurface(root, fix.win, focused, .{});

    const row0 = fix.screen.readCell(0, 0).?.image.?;
    try testing.expectEqual(@as(u32, 11), row0.img_id);
    try testing.expectEqual(@as(?u16, 6), row0.options.size.?.cols);
    try testing.expectEqual(@as(?u16, 20), row0.options.clip_region.?.x);
    try testing.expectEqual(@as(?u16, 60), row0.options.clip_region.?.width);

    const row1 = fix.screen.readCell(2, 1).?.image.?;
    try testing.expectEqual(@as(u32, 12), row1.img_id);
    try testing.expectEqual(@as(?u16, 4), row1.options.size.?.cols);
    try testing.expectEqual(@as(?u16, 0), row1.options.clip_region.?.x);
    try testing.expectEqual(@as(?u16, 40), row1.options.clip_region.?.width);
}

test "drawSurface slices fill-scaled horizontal placements around overlays and window edges" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fix: view_testing.Fixture = undefined;
    try fix.init(3, 10);
    defer fix.deinit();

    var ids: [5]u8 = .{ 0, 1, 2, 3, 4 };
    var root = try fillSurface(arena, &ids[0], 10, 3, ".");

    const makeFillRow = struct {
        fn call(alloc: std.mem.Allocator, id_ptr: *u8, img_id: u32) !vxfw.Surface {
            const w: vxfw.Widget = .{ .userdata = id_ptr, .drawFn = dummyDraw };
            const surf = try vxfw.Surface.init(alloc, w, .{ .width = 10, .height = 1 });
            @memset(surf.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
            surf.buffer[0].image = .{
                .img_id = img_id,
                .options = .{ .scale = .fill, .size = .{ .rows = 1, .cols = 10 } },
            };
            return surf;
        }
    }.call;

    const full_row = try makeFillRow(arena, &ids[1], 21);
    const left_off = try makeFillRow(arena, &ids[2], 22);
    const right_off = try makeFillRow(arena, &ids[3], 23);
    const cover = try fillSurface(arena, &ids[4], 4, 1, "X");

    root.children = try arena.dupe(vxfw.SubSurface, &.{
        .{ .origin = .{ .row = 0, .col = 0 }, .surface = full_row, .z_index = 0 },
        .{ .origin = .{ .row = 0, .col = 3 }, .surface = cover, .z_index = 1 },
        .{ .origin = .{ .row = 1, .col = -2 }, .surface = left_off, .z_index = 0 },
        .{ .origin = .{ .row = 2, .col = 4 }, .surface = right_off, .z_index = 0 },
    });

    const focused: vxfw.Widget = .{ .userdata = &ids[0], .drawFn = dummyDraw };
    drawSurface(root, fix.win, focused, .{});

    const left_slice = fix.screen.readCell(0, 0).?.image.?;
    try testing.expectEqual(@as(u32, 21), left_slice.img_id);
    try testing.expectEqual(@as(?u16, 3), left_slice.options.size.?.cols);
    try testing.expectEqual(.fill, left_slice.options.scale);
    for (1..7) |col| {
        try testing.expectEqual(@as(?vaxis.Image.Placement, null), fix.screen.readCell(@intCast(col), 0).?.image);
    }
    const right_slice = fix.screen.readCell(7, 0).?.image.?;
    try testing.expectEqual(@as(u32, 21), right_slice.img_id);
    try testing.expectEqual(@as(?u16, 3), right_slice.options.size.?.cols);
    try testing.expectEqual(.fill, right_slice.options.scale);

    const row1 = fix.screen.readCell(0, 1).?.image.?;
    try testing.expectEqual(@as(u32, 22), row1.img_id);
    try testing.expectEqual(@as(?u16, 8), row1.options.size.?.cols);

    const row2 = fix.screen.readCell(4, 2).?.image.?;
    try testing.expectEqual(@as(u32, 23), row2.img_id);
    try testing.expectEqual(@as(?u16, 6), row2.options.size.?.cols);
}

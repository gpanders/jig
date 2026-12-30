//! The whole terminal: the tab bar, the panes and the footer below them.
//! The next-key popup and the dialogs draw above all of them.

const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const completion = @import("../completion.zig");
const Conversions = @import("../Conversions.zig");
const editors = @import("../editor.zig");
const ui_icons = @import("../icons.zig");
const layout = @import("../layout.zig");
const mermaid_canvas = @import("../mermaid/canvas.zig");
const tui_options = @import("../options.zig");
const Look = tui_options.Look;
const ui_spinner = @import("../spinner.zig");
const transcripts = @import("../transcript.zig");
const border = @import("border.zig");
const view_completion = @import("completion.zig");
const dialog_view = @import("dialog.zig");
const Info = @import("Info.zig");
const keycaps = @import("keycaps.zig");
const View = @import("root.zig").View;
const row_view = @import("row.zig");
const view_sections = @import("sections.zig");
const view_text = @import("text.zig");
const themes = @import("theme.zig");

pub const tab_bar = @import("tab_bar.zig");

const Screen = @This();

io: std.Io,
arena: std.heap.ArenaAllocator,
theme: themes.Theme = themes.default,
look: Look = .default,
palette: *const vaxis.Palette = &.{},
/// Footer rows of segments.
footer_rows: []const []const row_view.Segment = &.{},
/// The open dialogs.
dialogs: ?*dialog_view.Dialogs = null,
info: ?*Info = null,
/// The toast that shows over the focused pane's transcript.
toast: ?View.Toast = null,
icons: ?*ui_icons.Icons = null,
diagrams: ?*mermaid_canvas.Cache = null,
conversions: ?*Conversions = null,
/// True when the terminal supports OSC 66 scaled text.
scaled_text: bool = false,
/// Pending key prefix title and entries for the non-modal next-key popup.
key_hints_prefix: []const u8 = "",
key_hints: []const KeyHint = &.{},
/// The last frame.
last: ?vxfw.Surface = null,
/// Placed panes and their memo and transcript generations for `last`.
last_panes: []const PlacedPane = &.{},
/// The panes of the frame being drawn.
panes: []const Pane = &.{},
/// The splits between the panes. Null for one pane.
splits: ?Splits = null,
/// A split of the whole window whose second side shows beside the panes. Null for none.
side: ?vxfw.Widget = null,
/// The columns of the panes and the footer. Null for the whole window.
main_width: ?u16 = null,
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
    switch_surface,
    remove_surface,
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

const PlacedPane = struct {
    view: *const View,
    transcript: *const transcripts.Transcript,
    memo_generation: u64,
    transcript_generation: u64,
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

/// Nested `SplitView`s that draw the separators and handle drags. The panes draw above them.
pub const Splits = struct {
    widget: vxfw.Widget,
    rect: layout.Rect,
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
    /// Whether the pane bar shows a button after its first segment that opens
    /// the surface picker.
    can_switch_surface: bool = false,
    /// Whether the pane bar shows a button that removes the pane's surface.
    can_remove_surface: bool = false,
    /// Whether the pane bar shows a zoom/unzoom toggle and whether it is zoomed.
    can_zoom: bool = false,
    zoomed: bool = false,
    /// Whether the pane bar shows a close button.
    can_close: bool = false,
    /// Active reference completion session for this pane, if open.
    completion_session: ?*const completion.Session = null,
    /// Completion popup list widget owned by this pane.
    completion_menu: ?*view_completion.CompletionMenu = null,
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
    return .{ .io = io, .arena = .init(gpa) };
}

pub fn deinit(self: *Screen) void {
    self.arena.deinit();
    self.* = undefined;
}

/// Drops the cached surface tree from the last frame.
pub fn dropFrame(self: *Screen) void {
    self.last = null;
    self.last_panes = &.{};
}

/// Draws what follows with `look`.
pub fn setLook(self: *Screen, look: Look) void {
    self.look = look;
    self.theme = look.theme;
    self.dropFrame();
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
    self.dropFrame();
    self.pane_buttons = &.{};
    self.tab_layout = .{};
    _ = self.arena.reset(.{ .retain_with_limit = frame_retain_bytes });
    const screen = win.screen;
    self.width_method = screen.width_method;
    vxfw.DrawContext.init(screen.width_method);
    const covered = self.overlaid();
    var focused = &panes[0];
    for (panes) |*pane| {
        const rect = clip(pane.rect, self.area(self.main_width orelse win.width, win.height));
        pane.view.builder.palette = self.palette;
        pane.view.builder.icons = self.icons;
        pane.view.builder.diagrams = self.diagrams;
        pane.view.builder.conversions = self.conversions;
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
        .now = .now(self.io, .awake),
        .palette = &screen.palette,
    });
    win.clear();
    win.hideCursor();
    const typing = if (self.dialogs) |set| set.isEmpty() else true;
    const focus = if (!typing)
        self.widget()
    else if (focused.transcript.hasFocusedPartInput())
        view_sections.focusedInputWidget(focused.transcript)
    else
        focused.view.prompt.widget();
    if (surface.children.len > 1) {
        std.sort.insertion(vxfw.SubSurface, surface.children, {}, vxfw.SubSurface.lessThan);
    }
    var placed_panes: std.ArrayList(PlacedPane) = .empty;
    for (surface.children) |child| {
        const child_win = win.child(.{
            .x_off = @intCast(child.origin.col),
            .y_off = @intCast(child.origin.row),
            .width = child.surface.size.width,
            .height = child.surface.size.height,
        });
        const matched = for (panes) |pane| {
            if (child.surface.widget.eql(pane.view.widget())) break pane;
        } else null;
        if (matched) |pane| {
            try pane.view.render(child.surface, child_win, focus);
            try placed_panes.append(self.arena.allocator(), .{
                .view = pane.view,
                .transcript = pane.transcript,
                .memo_generation = pane.view.memo.generation,
                .transcript_generation = pane.transcript.structure_generation,
            });
        } else {
            child.surface.render(child_win, focus);
        }
    }
    for (panes) |pane| {
        const placed = for (surface.children) |child| {
            if (child.surface.widget.eql(pane.view.widget())) break true;
        } else false;
        if (!placed) pane.view.sweep();
    }
    const normal = self.theme.role(.normal);
    win.replaceDefaultColors(
        if (normal.fg == .index) normal.fg else .default,
        if (normal.bg == .index) normal.bg else .default,
    );
    self.last_panes = placed_panes.items;
    self.last = surface;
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

fn lastSurface(self: *const Screen) ?vxfw.Surface {
    const surface = self.last orelse return null;
    for (self.last_panes) |placed| {
        if (placed.view.lastSurface() == null) return null;
        if (placed.view.memo.generation != placed.memo_generation) return null;
        if (placed.transcript.structure_generation != placed.transcript_generation) return null;
    }
    return surface;
}

/// The declared mouse shape at `point` in the last frame.
pub fn mouseShape(self: *const Screen, point: vxfw.Point) ?vaxis.Mouse.Shape {
    const surface = self.lastSurface() orelse return null;
    if (point.row >= surface.size.height or point.col >= surface.size.width) return null;
    return surface.mouseShape(point);
}

/// Appends the widgets under a point from the last frame, innermost last.
pub fn hitTest(self: *Screen, gpa: std.mem.Allocator, point: vxfw.Point, hits: *std.ArrayList(vxfw.HitResult)) !void {
    const surface = self.lastSurface() orelse return;
    if (point.row >= surface.size.height or point.col >= surface.size.width) {
        return;
    }
    try surface.hitTest(gpa, hits, point);
}

/// Milliseconds until the last frame changes without an event, or null.
pub fn nextRedraw(self: *const Screen) ?u32 {
    const surface = self.lastSurface() orelse return null;
    return @max(surface.nextRedraw() orelse return null, 1);
}

/// The timer that draws the next frame of an animation.
pub fn redrawTimer(self: *Screen) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = onRedraw, .drawFn = typeErasedDrawFn };
}

pub fn isRedrawTimer(self: *const Screen, w: vxfw.Widget) bool {
    return w.userdata == @as(*const anyopaque, self) and w.eventHandler == &onRedraw;
}

fn onRedraw(_: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    if (event == .tick) ctx.redraw = true;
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
    if (bg_rgb) |b| if (fg_rgb) |f| {
        bg = .{ .rgb = vaxis.Palette.blend(b, f, if (focused) 0.085 else 0.035) };
        hover_bg = .{ .rgb = vaxis.Palette.blend(b, f, 0.16) };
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
    surf: *vxfw.Surface,
    bar_rows: u16,
    colors: PaneBarColors,
) void {
    const pip_style: vaxis.Style = .{ .fg = colors.accent, .bg = colors.bg };
    for (0..bar_rows) |row| {
        surf.writeCell(0, @intCast(row), .{ .char = .{ .grapheme = "\u{258e}", .width = 1 }, .style = pip_style });
    }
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
            .failed, .done, .jobs, .idle => try cache.resolveGrid(
                "dot-filled",
                1,
                bar_rows,
                color,
                self.palette,
                ctx.cell_size,
            ),
            .surface => null,
        };
        if (placed) |icon| {
            if (state == .running and !cache.native_animation) surf.redraw_after_ms = ui_spinner.untilStep(
                ui_icons.spinnerStepMs(ui_spinner.default.interval_ms),
                now_ms,
            );
            surf.writeCell(col, 0, .{
                .char = .{ .grapheme = " ", .width = 1 },
                .style = mark_style,
            });
            try surf.addImage(ctx.arena, icon.image(col, 0));
            return;
        }
    }
    const glyph: []const u8 = switch (state) {
        .running => ui_spinner.frameAt(ui_spinner.default.frames, ui_spinner.default.interval_ms, now_ms),
        .waiting, .failed, .done => "\u{25cf}",
        .jobs, .idle => "\u{00b7}",
        .surface => return,
    };
    switch (state) {
        .running => surf.redraw_after_ms = ui_spinner.untilStep(ui_spinner.default.interval_ms, now_ms),
        .waiting => surf.redraw_after_ms = ui_spinner.untilStep(
            ui_spinner.pulseInterval(1400, self.palette, mark_style),
            now_ms,
        ),
        else => {},
    }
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
    const icon_w: u16 = ui_icons.icon_cols;
    const base_count: u16 = @as(u16, @intFromBool(pane.can_info)) +
        @as(u16, @intFromBool(pane.can_remove_surface)) +
        @as(u16, @intFromBool(pane.can_zoom)) +
        @as(u16, @intFromBool(pane.can_close));
    const show_mark = pane.bar_state != .surface and rect.width >= 10;
    const prefix_w: u16 = if (show_mark) 1 + icon_w + 1 else if (rect.width >= 4) 2 else 0;
    const full_count: u16 = base_count + @as(u16, if (pane.can_split) 2 else 0);
    const full_controls_w: u16 = if (full_count > 0) full_count * icon_w + (full_count - 1) + 2 else 0;
    const show_splits = pane.can_split and rect.width >= prefix_w + full_controls_w + 12;
    const count: u16 = base_count + @as(u16, if (show_splits) 2 else 0);
    const controls_w: u16 = if (count > 0) count * icon_w + (count - 1) + 2 else 0;
    const show_controls = controls_w > 0 and rect.width >= prefix_w + controls_w + 6;
    const show_sep = show_controls and rect.width >= prefix_w + controls_w + 10;
    const right_reserve: u16 = if (show_controls) controls_w + @as(u16, if (show_sep) 2 else 0) else 0;
    const text_w: u16 = rect.width -| prefix_w -| right_reserve;

    var surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = rect.width, .height = 1 });
    @memset(surf.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    if (pane.focused and rect.width > 0) {
        drawPaneFocusPip(&surf, bar_rows, colors);
    }
    if (show_mark) {
        try self.drawPaneStatusMark(&surf, ctx, 1, bar_rows, pane.bar_state, pane.view.builder.now_ms, colors);
    }

    var bar_children: std.ArrayList(vxfw.SubSurface) = .empty;
    const frame: row_view.Frame = .{
        .fill = " ",
        .pad = 0,
        .now_ms = pane.view.builder.now_ms,
        .palette = self.palette,
        .icons = self.icons,
        .style = style,
    };
    const switch_w: u16 = 1 + icon_w + 1;
    var text_col = prefix_w;
    var rest = bar;
    if (pane.can_switch_surface and bar.len > 0 and text_w > switch_w) {
        var name_w: usize = 0;
        for (bar[0]) |span| name_w += ctx.stringWidth(span.text);
        const shown_w: u16 = @intCast(@min(name_w, text_w - switch_w));
        if (shown_w > 0) {
            const name = try row_view.row(ctx, self.widget(), &self.theme, shown_w, bar[0..1], frame);
            try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = text_col }, .surface = name });
        }
        const col = text_col + shown_w + 1;
        const button = try self.drawPaneControl(
            ctx,
            pane_index,
            .switch_surface,
            "switch",
            "\u{25be}",
            bar_rows,
            colors,
        );
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = col }, .surface = button });
        try buttons.append(ctx.arena, .{
            .pane_index = pane_index,
            .action = .switch_surface,
            .row = rect.y,
            .rows = bar_rows,
            .col = rect.x + col,
            .width = icon_w,
        });
        text_col = col + icon_w + 1;
        const after = try ctx.arena.dupe(row_view.Segment, bar);
        after[0] = &.{};
        rest = after;
    }
    const rest_w = prefix_w + text_w - text_col;
    if (rest_w > 0) {
        const text_surf = try row_view.row(ctx, self.widget(), &self.theme, rest_w, rest, frame);
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = text_col }, .surface = text_surf });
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
    const has_left = show_splits or pane.can_info or pane.can_remove_surface;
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
    if (pane.can_remove_surface) {
        col -= btn_w;
        const btn = try self.drawPaneControl(ctx, pane_index, .remove_surface, "trash", "\u{1f5d1}", bar_rows, colors);
        try bar_children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = col }, .surface = btn });
        try buttons.append(ctx.arena, .{
            .pane_index = pane_index,
            .action = .remove_surface,
            .row = rect.y,
            .rows = bar_rows,
            .col = rect.x + col,
            .width = btn_w,
        });
        if (pane.can_info or show_splits) col -= 1;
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
        .fg = if (action == .close or action == .remove_surface) self.theme.role(.removed).fg else .default,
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
    const window = ctx.max.size();
    const size: vxfw.Size = .{ .width = self.main_width orelse window.width, .height = window.height };
    var surface: vxfw.Surface = .{ .size = window, .widget = self.widget(), .buffer = &.{}, .children = &.{} };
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
    if (self.side) |side| try children.append(ctx.arena, .{
        .origin = .{ .row = 0, .col = 0 },
        .surface = try side.draw(ctx.withConstraints(window, .fromSize(window))),
    });
    if (self.tabs.len > 1) {
        const bar = try self.drawTabBar(ctx, size.width, now_ms);
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = bar });
    } else {
        self.tab_layout = .{};
        self.tab_scroll = 0;
        self.hovered_tab = null;
        self.dragging_tab = null;
    }
    if (self.splits) |splits| {
        const rect = clip(splits.rect, bounds);
        const visible = clip(rect, pane_bounds);
        const split_size: vxfw.Size = .{ .width = rect.width, .height = rect.height };
        const placed = try ctx.arena.alloc(vxfw.SubSurface, 1);
        placed[0] = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = try splits.widget.draw(ctx.withConstraints(split_size, .fromSize(split_size))),
        };
        try children.append(ctx.arena, .{
            .origin = .{ .row = visible.y, .col = visible.x },
            .surface = .{
                .size = .{ .width = visible.width, .height = visible.height },
                .widget = self.widget(),
                .buffer = &.{},
                .children = placed,
            },
        });
    }
    var hints_bottom: u16 = 0;
    var completion_anchor: u16 = 0;
    var completion_rect: layout.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    var completion_session: ?*const completion.Session = null;
    var completion_menu: ?*view_completion.CompletionMenu = null;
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
            completion_anchor = rect.y +| bar_rows +| view.prompt_top_row;
            completion_rect = rect;
            completion_session = pane.completion_session;
            completion_menu = pane.completion_menu;
            now_ms = view.builder.now_ms;
            if (view.toast_pill) |pill| toast = .{
                .origin = .{ .row = pill.origin.row + rect.y + bar_rows, .col = pill.origin.col + rect.x },
                .surface = pill.surface,
                .z_index = pill.z_index,
            };
        }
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
    if (!dialog_open and !info_open) {
        if (completion_session) |sess| if (completion_menu) |menu| {
            if (try menu.draw(
                ctx,
                self.widget(),
                sess,
                &self.theme,
                self.palette,
                self.icons,
                completion_anchor,
                completion_rect,
            )) |popup| {
                try children.append(ctx.arena, popup);
            }
        };
    }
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

/// Draws a compact non-modal overlay that ends above row `max_rows` and
/// lists the next keys of a pending sequence or the bindings of the active
/// mode.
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
    try border.draw(ctx, &box, &self.theme, self.palette, self.icons, &.{});
    if (title_text.len > 0 and box_w > 6) {
        box.children = try self.drawKeyHintsTitle(ctx, title_text, title_rendered, title_w, box_w);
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
                try keycaps.applySpans(arena, &box, col_x, row, col_limit, rk.spans);
            } else {
                view_text.writeClipped(&box, ctx, col_x, row, col_limit, entry.key, self.theme.focus);
            }
            const label_col: u16 = @min(col_x + grid.key_ws[c] + 2, col_limit);
            const label_style: vaxis.Style = if (entry.more) self.theme.role(.muted) else .{};
            view_text.writeClipped(&box, ctx, label_col, row, col_limit, entry.label, label_style);
        }
        col_x = @min(col_x + grid.col_ws[c] + 3, inner_max);
    }
    border.fillBackground(box, &self.theme, self.palette);
    return .{
        .origin = .{ .row = @intCast(max_rows - box_h), .col = @intCast(total_width - box_w) },
        .surface = box,
        .z_index = 1,
    };
}

fn drawKeyHintsTitle(
    self: *Screen,
    ctx: vxfw.DrawContext,
    title_text: []const u8,
    title_rendered: ?keycaps.Rendered,
    title_w: u16,
    box_w: u16,
) std.mem.Allocator.Error![]vxfw.SubSurface {
    std.debug.assert(box_w > 6);
    const arena = ctx.arena;
    const width = @min(title_w + 2, box_w - 4);
    var title = try vxfw.Surface.init(arena, self.widget(), .{ .width = width, .height = 1 });
    @memset(title.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
    view_text.writeClipped(&title, ctx, 1, 0, width - 1, title_text, self.theme.role(.hint));
    if (title_rendered) |tr| try keycaps.applySpans(arena, &title, 1, 0, width - 1, tr.spans);
    return arena.dupe(vxfw.SubSurface, &.{.{ .origin = .{ .row = 0, .col = 2 }, .surface = title }});
}

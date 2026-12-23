//! Tab bar with shading, status indicators, close buttons, drag-reorder
//! highlights, overflow controls, SGR bottom underlines in 1-row mode, and
//! OSC 66 vertically centered 2-row layout when `scaled_text` is supported.

const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const ui_icons = @import("../icons.zig");
const ui_spinner = @import("../spinner.zig");
const keycaps = @import("keycaps.zig");
const view_text = @import("text.zig");
const themes = @import("theme.zig");

/// Default height of the tab bar in terminal rows without OSC 66 scaled text.
pub const rows: u16 = 1;

/// Height of the tab bar in terminal rows for the terminal's scaled-text capability.
pub fn rowCount(scaled_text: bool) u16 {
    return if (scaled_text) 2 else rows;
}

const min_tab_width: u16 = 16;
const preferred_tab_width: u16 = 48;
const icon_width: u16 = ui_icons.icon_cols;
const new_btn_width: u16 = icon_width + 2;
const scroll_btn_width: u16 = 2;
const pulse_period_ms: u16 = 1400;

/// Program status kind of a pane in a tab.
pub const State = enum(u8) {
    idle = 0,
    jobs = 1,
    done = 2,
    working = 3,
    @"error" = 4,
    blocked = 5,
};

/// Non-idle status flags bubbled up across all panes of a tab.
pub const States = struct {
    blocked: bool = false,
    @"error": bool = false,
    working: bool = false,
    done: bool = false,
    jobs: bool = false,

    pub fn has(self: States, state: State) bool {
        return switch (state) {
            .blocked => self.blocked,
            .@"error" => self.@"error",
            .working => self.working,
            .done => self.done,
            .jobs => self.jobs,
            .idle => false,
        };
    }

    pub fn any(self: States) bool {
        return self.blocked or self.@"error" or self.working or self.done or self.jobs;
    }

    pub fn primary(self: States) State {
        if (self.blocked) return .blocked;
        if (self.@"error") return .@"error";
        if (self.working) return .working;
        if (self.done) return .done;
        if (self.jobs) return .jobs;
        return .idle;
    }
};

/// One tab shown in the tab bar.
pub const Tab = struct {
    label: []const u8,
    states: States = .{},
    /// Whether this tab is currently shown.
    current: bool = false,
    pane_count: u16 = 1,
    zoomed: bool = false,
};

/// Interactive target under a cell in the tab bar.
pub const Hit = union(enum) {
    tab: u16,
    close: u16,
    new_tab,
    scroll_left,
    scroll_right,

    pub fn eql(a: Hit, b: Hit) bool {
        return std.meta.eql(a, b);
    }
};

/// Rendered horizontal bounds for one visible tab.
pub const Rect = struct {
    index: u16,
    col: u16,
    width: u16,
    close_col: u16,
    close_width: u16,
};

/// Rendered hit-test geometry from the last frame.
pub const Layout = struct {
    rects: []const Rect = &.{},
    rows: u16 = rows,
    new_btn_col: ?u16 = null,
    scroll_left_col: ?u16 = null,
    scroll_right_col: ?u16 = null,
    can_scroll_left: bool = false,
    can_scroll_right: bool = false,
    overflowing: bool = false,

    /// Returns the interactive target at screen cell `(row, col)`, or null.
    pub fn hitAt(self: Layout, row: u16, col: u16) ?Hit {
        if (row >= self.rows) return null;
        if (self.scroll_left_col) |left| {
            if (col >= left and col - left < scroll_btn_width) return .scroll_left;
        }
        if (self.scroll_right_col) |right| {
            if (col >= right and col - right < scroll_btn_width) return .scroll_right;
        }
        if (self.new_btn_col) |plus| {
            if (col >= plus and col - plus < new_btn_width) return .new_tab;
        }
        for (self.rects) |rect| {
            if (col < rect.col or col >= rect.col + rect.width) continue;
            if (rect.close_width > 0 and col >= rect.close_col and
                col < rect.close_col + rect.close_width)
            {
                return .{ .close = rect.index };
            }
            return .{ .tab = rect.index };
        }
        return null;
    }

    /// Returns the target tab index when dragging tab `current` to `col`.
    pub fn dragTarget(self: Layout, col: u16, current: u16) u16 {
        var target = current;
        for (self.rects) |rect| {
            if (rect.index == current) continue;
            const mid = rect.col + rect.width / 2;
            if (rect.index < current and col < mid) return rect.index;
            if (rect.index > current and col >= mid) target = rect.index;
        }
        return target;
    }
};

/// Inputs needed to draw the tab bar for one frame.
pub const DrawOptions = struct {
    tabs: []const Tab,
    theme: *const themes.Theme,
    palette: *const vaxis.Palette,
    icons: ?*ui_icons.Icons,
    width_method: vaxis.gwidth.Method,
    now_ms: i64,
    scroll: *u16,
    hovered: ?Hit,
    dragging: ?u16,
    scaled_text: bool = false,
    widget: vxfw.Widget,
};

pub const Drawn = struct {
    surface: vxfw.Surface,
    layout: Layout,
};

const Colors = struct {
    bar_bg: vaxis.Color,
    inactive_bg: vaxis.Color,
    hover_bg: vaxis.Color,
    active_bg: vaxis.Color,
    blocked_bg: vaxis.Color,
    drag_bg: vaxis.Color,
    inactive_fg: vaxis.Color,
    active_fg: vaxis.Color,
    active_ul: vaxis.Color,
    bar_ul: vaxis.Color,
};

/// Draws the tab bar and returns its surface plus hit-test geometry.
pub fn draw(ctx: vxfw.DrawContext, width: u16, opts: DrawOptions) std.mem.Allocator.Error!Drawn {
    const arena = ctx.arena;
    const colors = resolveColors(opts.theme, opts.palette);
    const ul_style: vaxis.Style.Underline = if (opts.scaled_text) .off else .single;
    var surf = try vxfw.Surface.init(arena, opts.widget, .{ .width = width, .height = 1 });
    const top_fill: vaxis.Cell = .{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = .{
            .bg = colors.bar_bg,
            .fg = colors.inactive_fg,
            .ul_style = ul_style,
            .ul = if (opts.scaled_text) .default else colors.bar_ul,
        },
    };
    for (0..width) |x| {
        surf.writeCell(@intCast(x), 0, top_fill);
    }

    var plan = try computeLayout(arena, opts.tabs, width, opts.scroll);
    plan.rows = rowCount(opts.scaled_text);
    var icon_spans: std.ArrayList(keycaps.Span) = .empty;

    if (plan.scroll_left_col) |left_col| {
        drawScrollButton(
            &surf,
            left_col,
            "\u{2039}",
            plan.can_scroll_left,
            isHovered(opts.hovered, .scroll_left),
            colors,
            opts,
        );
    }
    for (plan.rects, 0..) |rect, vis_idx| {
        const tab = opts.tabs[rect.index];
        const prev_flat = if (vis_idx > 0) isFlatInactive(opts, plan.rects[vis_idx - 1].index) else false;
        const curr_flat = isFlatInactive(opts, rect.index);
        try drawOneTab(
            &surf,
            ctx,
            rect,
            tab,
            prev_flat and curr_flat,
            colors,
            opts,
            &icon_spans,
        );
    }
    if (plan.new_btn_col) |plus_col| {
        try drawNewButton(&surf, ctx, plus_col, colors, opts, &icon_spans);
    }
    if (plan.scroll_right_col) |right_col| {
        drawScrollButton(
            &surf,
            right_col,
            "\u{203a}",
            plan.can_scroll_right,
            isHovered(opts.hovered, .scroll_right),
            colors,
            opts,
        );
    }
    if (icon_spans.items.len > 0) {
        try keycaps.applySpans(arena, &surf, 0, 0, width, icon_spans.items);
    }
    if (opts.scaled_text) {
        surf = try view_text.centerRowInTwoRows(arena, opts.widget, surf);
    }
    return .{ .surface = surf, .layout = plan };
}

fn isHovered(hovered: ?Hit, target: Hit) bool {
    const h = hovered orelse return false;
    return h.eql(target);
}

fn isFlatInactive(opts: DrawOptions, index: u16) bool {
    const tab = opts.tabs[index];
    if (tab.current or tab.states.blocked) return false;
    if (opts.dragging == index) return false;
    if (opts.hovered) |h| switch (h) {
        .tab, .close => |hi| if (hi == index) return false,
        else => {},
    };
    return true;
}

fn blendColor(
    base: ?[3]u8,
    target: ?[3]u8,
    t: f32,
    fallback: vaxis.Color,
) vaxis.Color {
    const bg = base orelse return fallback;
    const fg = target orelse return fallback;
    return .{ .rgb = vaxis.Palette.blend(bg, fg, t) };
}

fn resolveColors(theme: *const themes.Theme, palette: *const vaxis.Palette) Colors {
    const bg_rgb = palette.bg orelse palette.ansi[0];
    const fg_rgb = palette.fg orelse palette.ansi[7];
    const derived_bar = blendColor(bg_rgb, fg_rgb, 0.045, .default);
    const bar_bg = if (theme.tab_bar.bg != .default) theme.tab_bar.bg else derived_bar;
    const inactive_bg = if (theme.tab_inactive.bg != .default) theme.tab_inactive.bg else bar_bg;
    const hover_bg = blendColor(bg_rgb, fg_rgb, 0.095, inactive_bg);
    const active_bg = if (theme.tab_active.bg != .default) theme.tab_active.bg else .default;
    const accent_fg = if (theme.tab_accent.fg != .default) theme.tab_accent.fg else theme.role(.accent).fg;
    const blocked_bg = blendColor(bg_rgb, palette.resolve(theme.role(.warning).fg, .fg), 0.14, inactive_bg);
    const drag_bg = blendColor(bg_rgb, palette.resolve(accent_fg, .fg), 0.16, hover_bg);
    return .{
        .bar_bg = bar_bg,
        .inactive_bg = inactive_bg,
        .hover_bg = hover_bg,
        .active_bg = active_bg,
        .blocked_bg = blocked_bg,
        .drag_bg = drag_bg,
        .inactive_fg = if (theme.tab_inactive.fg != .default) theme.tab_inactive.fg else theme.role(.muted).fg,
        .active_fg = if (theme.tab_active.fg != .default) theme.tab_active.fg else .default,
        .active_ul = accent_fg,
        .bar_ul = theme.decoration.fg,
    };
}

fn computeLayout(
    arena: std.mem.Allocator,
    tabs: []const Tab,
    width: u16,
    scroll: *u16,
) std.mem.Allocator.Error!Layout {
    if (tabs.len == 0 or width == 0) return .{};

    const plus_reserve: u16 = if (width >= min_tab_width + new_btn_width) new_btn_width else 0;
    const avail: usize = width -| plus_reserve;
    const min_total: usize = tabs.len * min_tab_width;

    if (min_total <= avail) {
        scroll.* = 0;
        const used: u16 = @intCast(@min(avail, tabs.len * preferred_tab_width));
        const rects = try fillEqualRects(arena, 0, tabs.len, 0, used);
        return .{
            .rects = rects,
            .new_btn_col = if (plus_reserve > 0 and used + new_btn_width <= width) used else null,
        };
    }

    return computeOverflowLayout(arena, tabs, width, scroll);
}

fn fillEqualRects(
    arena: std.mem.Allocator,
    start_index: u16,
    count: usize,
    start_col: u16,
    track_w: u16,
) std.mem.Allocator.Error![]Rect {
    const rects = try arena.alloc(Rect, count);
    const base: u16 = @intCast(@as(usize, track_w) / count);
    const extra: usize = @as(usize, track_w) % count;
    var col = start_col;
    for (rects, 0..) |*rect, i| {
        const w: u16 = base + @intFromBool(i < extra);
        rect.* = makeRect(start_index + @as(u16, @intCast(i)), col, w);
        col += w;
    }
    return rects;
}

fn computeOverflowLayout(
    arena: std.mem.Allocator,
    tabs: []const Tab,
    width: u16,
    scroll: *u16,
) std.mem.Allocator.Error!Layout {
    const reserve = scroll_btn_width * 2 + new_btn_width;
    if (width <= reserve + min_tab_width) {
        return computeMinimalLayout(arena, tabs, width, scroll);
    }
    const track_w: u16 = width - reserve;
    const vis_count: usize = @max(@as(usize, 1), @min(tabs.len, @as(usize, track_w) / min_tab_width));
    const max_start: u16 = @intCast(tabs.len - vis_count);
    if (scroll.* > max_start) scroll.* = max_start;

    const rects = try fillEqualRects(arena, scroll.*, vis_count, scroll_btn_width, track_w);
    const last_vis = rects[rects.len - 1].index;
    return .{
        .rects = rects,
        .scroll_left_col = 0,
        .scroll_right_col = width - scroll_btn_width,
        .new_btn_col = width - scroll_btn_width - new_btn_width,
        .can_scroll_left = scroll.* > 0,
        .can_scroll_right = last_vis + 1 < tabs.len,
        .overflowing = true,
    };
}

fn computeMinimalLayout(
    arena: std.mem.Allocator,
    tabs: []const Tab,
    width: u16,
    scroll: *u16,
) std.mem.Allocator.Error!Layout {
    const active: u16 = for (tabs, 0..) |tab, idx| {
        if (tab.current) break @intCast(idx);
    } else 0;
    scroll.* = active;
    const rects = try arena.alloc(Rect, 1);
    rects[0] = makeRect(active, 0, width);
    return .{ .rects = rects, .overflowing = true };
}

fn makeRect(index: u16, col: u16, width: u16) Rect {
    const has_close = width >= icon_width + 6;
    return .{
        .index = index,
        .col = col,
        .width = width,
        .close_col = if (has_close) col + width - icon_width - 1 else col + width,
        .close_width = if (has_close) icon_width else 0,
    };
}

fn drawOneTab(
    surf: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    rect: Rect,
    tab: Tab,
    left_sep: bool,
    colors: Colors,
    opts: DrawOptions,
    icon_spans: *std.ArrayList(keycaps.Span),
) std.mem.Allocator.Error!void {
    const is_drag = opts.dragging == rect.index;
    const is_hover_tab = if (opts.hovered) |h| switch (h) {
        .tab, .close => |idx| idx == rect.index,
        else => false,
    } else false;
    const is_hover_close = if (opts.hovered) |h| h.eql(.{ .close = rect.index }) else false;

    const bg: vaxis.Color = if (is_drag)
        colors.drag_bg
    else if (tab.current)
        colors.active_bg
    else if (tab.states.blocked)
        colors.blocked_bg
    else if (is_hover_tab)
        colors.hover_bg
    else
        colors.inactive_bg;

    const ul_style: vaxis.Style.Underline = if (opts.scaled_text) .off else .single;
    const ul_color: vaxis.Color = if (opts.scaled_text)
        .default
    else if (is_drag or tab.current)
        colors.active_ul
    else if (tab.states.blocked)
        opts.theme.role(.warning).fg
    else
        colors.bar_ul;

    const base_top: vaxis.Style = .{
        .bg = bg,
        .fg = if (tab.current or is_drag or tab.states.blocked) colors.active_fg else colors.inactive_fg,
        .dim = !tab.current and !is_drag and !is_hover_tab and !tab.states.blocked and
            opts.theme.tab_inactive.fg == .default and opts.theme.role(.muted).dim,
        .ul_style = ul_style,
        .ul = ul_color,
    };

    for (0..rect.width) |dx| {
        const x: u16 = rect.col + @as(u16, @intCast(dx));
        surf.writeCell(x, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = base_top });
    }
    if (opts.scaled_text and rect.width > 0 and (tab.current or is_drag or tab.states.blocked)) {
        const pip_fg: vaxis.Color = if (tab.current or is_drag) colors.active_ul else opts.theme.role(.warning).fg;
        drawTabAccentPip(surf, rect.col, bg, pip_fg, opts);
    } else if (left_sep and rect.width > 0) {
        const sep_top: vaxis.Style = .{
            .fg = opts.theme.decoration.fg,
            .bg = bg,
            .dim = opts.theme.decoration.dim,
            .ul_style = ul_style,
            .ul = ul_color,
        };
        surf.writeCell(rect.col, 0, .{ .char = .{ .grapheme = "\u{258f}", .width = 1 }, .style = sep_top });
    }
    try drawTabContent(surf, ctx, rect, tab, bg, ul_color, base_top, is_hover_close, opts, icon_spans);
}

fn drawTabAccentPip(
    surf: *vxfw.Surface,
    col: u16,
    bg: vaxis.Color,
    fg: vaxis.Color,
    opts: DrawOptions,
) void {
    const pip_style: vaxis.Style = .{ .fg = fg, .bg = bg };
    for (0..rowCount(opts.scaled_text)) |row| {
        surf.writeCell(col, @intCast(row), .{ .char = .{ .grapheme = "\u{258e}", .width = 1 }, .style = pip_style });
    }
}

fn drawTabContent(
    surf: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    rect: Rect,
    tab: Tab,
    bg: vaxis.Color,
    ul_color: vaxis.Color,
    base_top: vaxis.Style,
    is_hover_close: bool,
    opts: DrawOptions,
    icon_spans: *std.ArrayList(keycaps.Span),
) std.mem.Allocator.Error!void {
    var cursor: u16 = rect.col + 1;
    const content_end: u16 = if (rect.close_width > 0) rect.close_col -| 1 else rect.col + rect.width -| 1;

    if (cursor < content_end) {
        const order = [_]State{ .blocked, .@"error", .working, .done, .jobs };
        var drawn_icons: u8 = 0;
        for (order) |state| {
            if (!tab.states.has(state)) continue;
            if (cursor >= content_end) break;
            const w = try drawStatusIndicator(surf, ctx, cursor, content_end, bg, ul_color, state, opts, icon_spans);
            if (w == 0) break;
            cursor = @min(cursor +| w, content_end);
            drawn_icons += 1;
        }
        if (drawn_icons > 0) cursor = @min(cursor +| 1, content_end);
    }

    const ul_style: vaxis.Style.Underline = if (opts.scaled_text) .off else .single;
    const num_text = try ctx.arena.print("{d} ", .{rect.index + 1});
    const num_style: vaxis.Style = .{
        .bg = bg,
        .fg = opts.theme.role(.muted).fg,
        .dim = opts.theme.role(.muted).dim or opts.theme.role(.muted).fg == .default,
        .ul_style = ul_style,
        .ul = ul_color,
    };
    const num_w: u16 = @intCast(ctx.stringWidth(num_text));
    if (cursor < content_end) {
        const num_end = @min(cursor +| num_w, content_end);
        view_text.writeClipped(surf, ctx, cursor, 0, num_end, num_text, num_style);
        cursor = num_end;
    }

    var label_end = content_end;
    if (tab.zoomed and label_end >= cursor + 3) {
        label_end -= 2;
        const zoom_style: vaxis.Style = .{
            .bg = bg,
            .fg = if (tab.current) opts.theme.role(.accent).fg else opts.theme.role(.muted).fg,
            .ul_style = ul_style,
            .ul = ul_color,
        };
        surf.writeCell(label_end + 1, 0, .{ .char = .{ .grapheme = "\u{2922}", .width = 1 }, .style = zoom_style });
    } else if (tab.pane_count > 1) {
        const badge = try ctx.arena.print(" \u{00b7}{d}", .{tab.pane_count});
        const badge_w: u16 = @intCast(ctx.stringWidth(badge));
        if (label_end >= cursor + badge_w + 2) {
            label_end -= badge_w;
            const badge_style: vaxis.Style = .{
                .bg = bg,
                .fg = opts.theme.role(.muted).fg,
                .dim = opts.theme.role(.muted).dim,
                .ul_style = ul_style,
                .ul = ul_color,
            };
            view_text.writeClipped(surf, ctx, label_end, 0, label_end + badge_w, badge, badge_style);
        }
    }

    if (label_end > cursor) {
        writeEllipsized(surf, ctx, cursor, 0, label_end, tab.label, base_top);
    }

    if (rect.close_width > 0) {
        try drawCloseButton(surf, ctx, rect.close_col, bg, ul_color, tab.current, is_hover_close, opts, icon_spans);
    }
}

fn writeEllipsized(
    surf: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    start_col: u16,
    row: u16,
    limit_col: u16,
    bytes: []const u8,
    style: vaxis.Style,
) void {
    if (start_col >= limit_col) return;
    const avail: usize = limit_col - start_col;
    if (ctx.stringWidth(bytes) <= avail) {
        view_text.writeClipped(surf, ctx, start_col, row, limit_col, bytes, style);
        return;
    }
    if (avail == 1) {
        surf.writeCell(start_col, row, .{ .char = .{ .grapheme = "\u{2026}", .width = 1 }, .style = style });
        return;
    }
    view_text.writeClipped(surf, ctx, start_col, row, limit_col - 1, bytes, style);
    surf.writeCell(limit_col - 1, row, .{ .char = .{ .grapheme = "\u{2026}", .width = 1 }, .style = style });
}

fn drawStatusIndicator(
    surf: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    col: u16,
    limit_col: u16,
    bg: vaxis.Color,
    ul_color: vaxis.Color,
    state: State,
    opts: DrawOptions,
    icon_spans: *std.ArrayList(keycaps.Span),
) std.mem.Allocator.Error!u16 {
    const accent_fg = if (opts.theme.tab_accent.fg != .default)
        opts.theme.tab_accent.fg
    else
        opts.theme.role(.accent).fg;
    const base_fg: vaxis.Color = switch (state) {
        .working => if (opts.theme.spinner.fg != .default) opts.theme.spinner.fg else accent_fg,
        .blocked => opts.theme.role(.warning).fg,
        .@"error" => opts.theme.role(.removed).fg,
        .done => opts.theme.role(.added).fg,
        .jobs => opts.theme.decoration.fg,
        .idle => return 0,
    };
    const icon_rows = rowCount(opts.scaled_text);
    const base_style: vaxis.Style = .{
        .fg = base_fg,
        .bg = bg,
        .dim = state == .jobs and opts.theme.decoration.dim,
        .ul_style = if (opts.scaled_text) .off else .single,
        .ul = ul_color,
    };
    if (state == .working) {
        if (opts.icons) |cache| if (col + icon_width <= limit_col) {
            const fg = ui_icons.styleForeground(base_style, opts.palette);
            const spinner_icon = try cache.resolveSpinnerRows(
                ui_spinner.default.interval_ms,
                opts.now_ms,
                icon_rows,
                fg,
                opts.palette,
                ctx.cell_size,
            );
            if (spinner_icon) |icon| {
                if (!cache.native_animation) redrawAt(surf, ui_spinner.untilStep(
                    ui_icons.spinnerStepMs(ui_spinner.default.interval_ms),
                    opts.now_ms,
                ));
                try icon_spans.append(ctx.arena, .{ .col = col, .placed = icon });
                for (0..icon.cols) |dx| {
                    surf.writeCell(col + @as(u16, @intCast(dx)), 0, .{
                        .char = .{ .grapheme = " ", .width = 1 },
                        .style = base_style,
                    });
                }
                return icon.cols;
            }
        };
        const frame = ui_spinner.frameAt(ui_spinner.default.frames, ui_spinner.default.interval_ms, opts.now_ms);
        redrawAt(surf, ui_spinner.untilStep(ui_spinner.default.interval_ms, opts.now_ms));
        surf.writeCell(col, 0, .{ .char = .{ .grapheme = frame, .width = 1 }, .style = base_style });
        return 1;
    }
    const pulsing = state == .blocked;
    if (opts.icons) |cache| if (col + 1 <= limit_col) {
        const fg = ui_icons.styleForeground(base_style, opts.palette);
        const placed = if (pulsing)
            try cache.resolvePulseRows("dot-filled", pulse_period_ms, icon_rows, fg, opts.palette, ctx.cell_size)
        else
            try cache.resolveGrid("dot-filled", 1, icon_rows, fg, opts.palette, ctx.cell_size);
        if (placed) |icon| {
            try icon_spans.append(ctx.arena, .{ .col = col, .placed = icon });
            for (0..icon.cols) |dx| {
                surf.writeCell(col + @as(u16, @intCast(dx)), 0, .{
                    .char = .{ .grapheme = " ", .width = 1 },
                    .style = base_style,
                });
            }
            return icon.cols;
        }
    };
    const glyph: []const u8 = if (state == .jobs) "\u{00b7}" else "\u{25cf}";
    if (pulsing) redrawAt(surf, ui_spinner.untilStep(
        ui_spinner.pulseInterval(pulse_period_ms, opts.palette, base_style),
        opts.now_ms,
    ));
    const dot_style = if (pulsing)
        ui_spinner.pulseStyle(base_style, pulse_period_ms, opts.now_ms, opts.palette)
    else
        base_style;
    surf.writeCell(col, 0, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = dot_style });
    return 1;
}

fn redrawAt(surf: *vxfw.Surface, delay_ms: u32) void {
    surf.redraw_after_ms = ui_spinner.earliest(surf.redraw_after_ms, delay_ms);
}

fn drawCloseButton(
    surf: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    col: u16,
    bg: vaxis.Color,
    ul_color: vaxis.Color,
    current: bool,
    hovered: bool,
    opts: DrawOptions,
    icon_spans: *std.ArrayList(keycaps.Span),
) std.mem.Allocator.Error!void {
    const ul_style: vaxis.Style.Underline = if (opts.scaled_text) .off else .single;
    const style: vaxis.Style = if (hovered)
        .{ .fg = opts.theme.role(.removed).fg, .bg = bg, .bold = true, .ul_style = ul_style, .ul = ul_color }
    else if (current)
        .{ .fg = opts.theme.role(.muted).fg, .bg = bg, .ul_style = ul_style, .ul = ul_color }
    else
        .{
            .fg = opts.theme.role(.muted).fg,
            .bg = bg,
            .dim = opts.theme.role(.muted).dim,
            .ul_style = ul_style,
            .ul = ul_color,
        };
    if (opts.icons) |cache| {
        const fg = ui_icons.styleForeground(style, opts.palette);
        if (try cache.resolveRows("close", rowCount(opts.scaled_text), fg, opts.palette, ctx.cell_size)) |placed| {
            try icon_spans.append(ctx.arena, .{ .col = col, .placed = placed });
            for (0..placed.cols) |dx| {
                surf.writeCell(col + @as(u16, @intCast(dx)), 0, .{
                    .char = .{ .grapheme = " ", .width = 1 },
                    .style = style,
                });
            }
            return;
        }
    }
    surf.writeCell(col, 0, .{ .char = .{ .grapheme = "\u{00d7}", .width = 1 }, .style = style });
}

fn drawNewButton(
    surf: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    col: u16,
    colors: Colors,
    opts: DrawOptions,
    icon_spans: *std.ArrayList(keycaps.Span),
) std.mem.Allocator.Error!void {
    const hovered = isHovered(opts.hovered, .new_tab);
    const bg = if (hovered) colors.hover_bg else colors.bar_bg;
    const fg = if (hovered) colors.active_fg else colors.inactive_fg;
    const top_style: vaxis.Style = .{
        .bg = bg,
        .fg = fg,
        .bold = hovered,
        .ul_style = if (opts.scaled_text) .off else .single,
        .ul = if (opts.scaled_text) .default else colors.bar_ul,
    };
    for (0..new_btn_width) |dx| {
        const x: u16 = col + @as(u16, @intCast(dx));
        surf.writeCell(x, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = top_style });
    }
    const icon_col = col + 1;
    if (opts.icons) |cache| {
        const color = ui_icons.styleForeground(top_style, opts.palette);
        if (try cache.resolveRows("plus", rowCount(opts.scaled_text), color, opts.palette, ctx.cell_size)) |placed| {
            try icon_spans.append(ctx.arena, .{ .col = icon_col, .placed = placed });
            return;
        }
    }
    surf.writeCell(icon_col, 0, .{ .char = .{ .grapheme = "+", .width = 1 }, .style = top_style });
}

fn drawScrollButton(
    surf: *vxfw.Surface,
    col: u16,
    glyph: []const u8,
    enabled: bool,
    hovered: bool,
    colors: Colors,
    opts: DrawOptions,
) void {
    const bg = if (hovered and enabled) colors.hover_bg else colors.bar_bg;
    const fg = if (!enabled) opts.theme.decoration.fg else if (hovered) colors.active_fg else colors.inactive_fg;
    const top_style: vaxis.Style = .{
        .bg = bg,
        .fg = fg,
        .dim = !enabled,
        .ul_style = if (opts.scaled_text) .off else .single,
        .ul = if (opts.scaled_text) .default else colors.bar_ul,
    };
    for (0..scroll_btn_width) |dx| {
        const x: u16 = col + @as(u16, @intCast(dx));
        surf.writeCell(x, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = top_style });
    }
    surf.writeCell(col, 0, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = top_style });
}

const testing = std.testing;

test "tab bar draws 2 rows with underline on active tab, shading on inactive tabs, and hit-tests close and +" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var palette: vaxis.Palette = .{
        .bg = .{ 46, 52, 64 },
        .fg = .{ 216, 222, 233 },
    };
    palette.ansi[4] = .{ 129, 161, 193 };
    palette.ansi[3] = .{ 235, 203, 139 };

    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 80, .height = rows },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const tabs = [_]Tab{
        .{ .label = "Orchestrator", .states = .{ .working = true }, .current = true },
        .{ .label = "Migration", .states = .{ .blocked = true }, .current = false },
    };
    var scroll: u16 = 0;
    const drawn = try draw(ctx, 80, .{
        .tabs = &tabs,
        .theme = &themes.default,
        .palette = &palette,
        .icons = null,
        .width_method = .wcwidth,
        .now_ms = 0,
        .scroll = &scroll,
        .hovered = null,
        .dragging = null,
        .widget = owner,
    });

    try testing.expectEqual(@as(u16, 1), drawn.surface.size.height);
    try testing.expectEqual(@as(usize, 2), drawn.layout.rects.len);
    const r0 = drawn.layout.rects[0];
    const r1 = drawn.layout.rects[1];
    try testing.expectEqual(@as(u16, 0), r0.col);
    try testing.expectEqual(r0.width, r1.col);
    try testing.expectEqual(@as(u16, 80 - new_btn_width), r0.width + r1.width);
    try testing.expectEqual(r0.width + r1.width, drawn.layout.new_btn_col.?);

    const wide_drawn = try draw(ctx, 140, .{
        .tabs = &tabs,
        .theme = &themes.default,
        .palette = &palette,
        .icons = null,
        .width_method = .wcwidth,
        .now_ms = 0,
        .scroll = &scroll,
        .hovered = null,
        .dragging = null,
        .widget = owner,
    });
    try testing.expectEqual(preferred_tab_width, wide_drawn.layout.rects[0].width);
    try testing.expectEqual(preferred_tab_width, wide_drawn.layout.rects[1].width);
    try testing.expectEqual(preferred_tab_width * 2, wide_drawn.layout.new_btn_col.?);

    try testing.expectEqual(vaxis.Style.Underline.single, drawn.surface.readCell(r0.col + 1, 0).style.ul_style);
    try testing.expectEqual(themes.default.tab_accent.fg, drawn.surface.readCell(r0.col + 1, 0).style.ul);
    try testing.expectEqual(vaxis.Style.Underline.single, drawn.surface.readCell(r1.col + 1, 0).style.ul_style);
    try testing.expectEqual(themes.default.role(.warning).fg, drawn.surface.readCell(r1.col + 1, 0).style.ul);
    try testing.expectEqual(vaxis.Color.default, drawn.surface.readCell(r0.col + 1, 0).style.bg);
    try testing.expect(drawn.surface.readCell(r1.col + 1, 0).style.bg != .default);

    try testing.expectEqual(Hit{ .tab = 0 }, drawn.layout.hitAt(0, r0.col + 2).?);
    try testing.expectEqual(@as(?Hit, null), drawn.layout.hitAt(1, r0.col + 2));
    try testing.expectEqual(Hit{ .close = 0 }, drawn.layout.hitAt(0, r0.close_col).?);
    try testing.expectEqual(Hit{ .tab = 1 }, drawn.layout.hitAt(0, r1.col + 2).?);
    try testing.expectEqual(Hit.new_tab, drawn.layout.hitAt(0, drawn.layout.new_btn_col.? + 1).?);
    try testing.expectEqual(@as(u16, 1), drawn.layout.dragTarget(r1.col + r1.width - 1, 0));

    try testing.expectEqualStrings("1", drawn.surface.readCell(r0.col + 3, 0).char.grapheme);
    try testing.expectEqualStrings("O", drawn.surface.readCell(r0.col + 5, 0).char.grapheme);
    try testing.expectEqualStrings("2", drawn.surface.readCell(r1.col + 3, 0).char.grapheme);
    try testing.expectEqualStrings("M", drawn.surface.readCell(r1.col + 5, 0).char.grapheme);

    const idle_tabs = [_]Tab{
        .{ .label = "Orchestrator", .states = .{}, .current = true },
        .{ .label = "Migration", .states = .{ .working = true, .done = true, .jobs = true }, .current = false },
    };
    const idle_drawn = try draw(ctx, 80, .{
        .tabs = &idle_tabs,
        .theme = &themes.default,
        .palette = &palette,
        .icons = null,
        .width_method = .wcwidth,
        .now_ms = 0,
        .scroll = &scroll,
        .hovered = null,
        .dragging = null,
        .widget = owner,
    });
    try testing.expectEqual(r0.width, idle_drawn.layout.rects[0].width);
    try testing.expectEqual(r1.col, idle_drawn.layout.rects[1].col);
    try testing.expectEqualStrings("1", idle_drawn.surface.readCell(r0.col + 1, 0).char.grapheme);
    try testing.expectEqualStrings("O", idle_drawn.surface.readCell(r0.col + 3, 0).char.grapheme);
    try testing.expectEqualStrings("\u{25cf}", idle_drawn.surface.readCell(r1.col + 2, 0).char.grapheme);
    try testing.expectEqualStrings("\u{00b7}", idle_drawn.surface.readCell(r1.col + 3, 0).char.grapheme);
    try testing.expectEqualStrings("2", idle_drawn.surface.readCell(r1.col + 5, 0).char.grapheme);
}

test "tab bar shrinks tabs proportionally and activates overflow controls when narrow" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 45, .height = rows },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const tabs = [_]Tab{
        .{ .label = "Very long tab one", .current = true },
        .{ .label = "Very long tab two" },
        .{ .label = "Very long tab three" },
        .{ .label = "Very long tab four" },
    };
    var scroll: u16 = 0;
    const drawn = try draw(ctx, 45, .{
        .tabs = &tabs,
        .theme = &themes.default,
        .palette = &.{},
        .icons = null,
        .width_method = .wcwidth,
        .now_ms = 0,
        .scroll = &scroll,
        .hovered = null,
        .dragging = null,
        .widget = owner,
    });
    try testing.expect(drawn.layout.overflowing);
    try testing.expect(drawn.layout.scroll_left_col != null);
    try testing.expect(drawn.layout.scroll_right_col != null);
    try testing.expect(drawn.layout.can_scroll_right);
    try testing.expectEqual(Hit.scroll_left, drawn.layout.hitAt(0, 0).?);
    try testing.expectEqual(Hit.scroll_right, drawn.layout.hitAt(0, 44).?);
}

test "tab bar expands to 2 centered OSC 66 rows with full-height hit-testing when scaled_text is true" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 80, .height = 2 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const tabs = [_]Tab{
        .{ .label = "Orchestrator", .states = .{}, .current = true },
        .{ .label = "Migration", .states = .{}, .current = false },
    };
    var scroll: u16 = 0;
    const drawn = try draw(ctx, 80, .{
        .tabs = &tabs,
        .theme = &themes.default,
        .palette = &.{},
        .icons = null,
        .width_method = .wcwidth,
        .now_ms = 0,
        .scroll = &scroll,
        .hovered = null,
        .dragging = null,
        .scaled_text = true,
        .widget = owner,
    });
    try testing.expectEqual(@as(u16, 2), drawn.surface.size.height);
    try testing.expectEqual(@as(u16, 2), drawn.layout.rows);

    const r0 = drawn.layout.rects[0];
    try testing.expectEqualStrings("\u{258e}", drawn.surface.readCell(r0.col, 0).char.grapheme);
    try testing.expectEqualStrings("\u{258e}", drawn.surface.readCell(r0.col, 1).char.grapheme);

    const num_cell = drawn.surface.readCell(r0.col + 1, 0);
    try testing.expectEqualStrings("1 ", num_cell.char.grapheme);
    try testing.expect(num_cell.scale.eql(view_text.center_two_row_scale));
    try testing.expectEqual(vaxis.Style.Underline.off, num_cell.style.ul_style);

    const title_cell = drawn.surface.readCell(r0.col + 3, 0);
    try testing.expectEqualStrings("Or", title_cell.char.grapheme);
    try testing.expect(title_cell.scale.eql(view_text.center_two_row_scale));

    try testing.expectEqual(Hit{ .tab = 0 }, drawn.layout.hitAt(0, r0.col + 2).?);
    try testing.expectEqual(Hit{ .tab = 0 }, drawn.layout.hitAt(1, r0.col + 2).?);
    try testing.expectEqual(@as(?Hit, null), drawn.layout.hitAt(2, r0.col + 2));
}

test "tab bar places status dots at 1-column width matching pulsing dots" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var cache: ui_icons.Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.native_animation = true;

    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 80, .height = 2 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const tabs = [_]Tab{
        .{ .label = "Jobs", .states = .{ .jobs = true }, .current = true },
        .{ .label = "Blocked", .states = .{ .blocked = true }, .current = false },
    };
    var scroll: u16 = 0;
    const drawn = try draw(ctx, 80, .{
        .tabs = &tabs,
        .theme = &themes.default,
        .palette = &.{},
        .icons = &cache,
        .width_method = .wcwidth,
        .now_ms = 0,
        .scroll = &scroll,
        .hovered = null,
        .dragging = null,
        .widget = owner,
    });
    const r0 = drawn.layout.rects[0];
    const r1 = drawn.layout.rects[1];
    const jobs_img = drawn.surface.imageAt(r0.col + 1, 0).?;
    const blocked_img = drawn.surface.imageAt(r1.col + 1, 0).?;
    try testing.expectEqual(@as(u16, 1), jobs_img.cols);
    try testing.expectEqual(@as(u16, 1), blocked_img.cols);
}

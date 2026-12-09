//! The whole terminal: the tab bar, the panes and the footer below them.
//! The next-key popup and the dialogs draw above all of them.

const Screen = @This();

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const View = @import("root.zig").View;
const row_view = @import("row.zig");
const dialog_view = @import("dialog.zig");
const view_text = @import("text.zig");
const themes = @import("theme.zig");
const editors = @import("../editor.zig");
const transcripts = @import("../transcript.zig");
const tui_options = @import("../options.zig");
const ui_spinner = @import("../spinner.zig");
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
/// Pending key prefix title and entries for the non-modal next-key popup.
key_hints_prefix: []const u8 = "",
key_hints: []const KeyHint = &.{},
/// The last frame.
last: ?vxfw.Surface = null,
/// The panes of the frame being drawn.
panes: []const Pane = &.{},
/// The tabs in the top row. None shows for fewer than two.
tabs: []const Tab = &.{},
/// The last drawn frame's width method.
width_method: vaxis.gwidth.Method = .wcwidth,

/// One next-key entry shown in the pending-sequence popup.
pub const KeyHint = struct {
    key: []const u8,
    label: []const u8,
    more: bool = false,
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
    /// Whether the pane has the focus, the cursor and the highlighted bar.
    focused: bool = true,
};

/// A tab in the tab bar.
pub const Tab = struct {
    label: []const u8,
    /// Whether an agent in the tab runs.
    running: bool = false,
    /// Whether the tab shows.
    current: bool = false,

    const mark = " \u{2022}";

    fn text(self: Tab, arena: std.mem.Allocator, number: usize) std.mem.Allocator.Error![]const u8 {
        return arena.print(" {d} {s}{s} ", .{ number, self.label, if (self.running) mark else "" });
    }

    fn width(self: Tab, number: usize, method: vaxis.gwidth.Method) usize {
        const marked: usize = if (self.running) 2 else 0;
        return std.fmt.count(" {d} ", .{number}) + vaxis.gwidth.gwidth(self.label, method) + marked + 1;
    }
};

/// The index of the tab at column `col` of the tab bar.
pub fn tabAt(tabs: []const Tab, col: u16, method: vaxis.gwidth.Method) ?usize {
    var end: usize = 0;
    for (tabs, 1..) |tab, number| {
        end += tab.width(number, method);
        if (col < end) return number - 1;
    }
    return null;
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
    _ = self.arena.reset(.{ .retain_with_limit = frame_retain_bytes });
    const screen = win.screen;
    self.width_method = screen.width_method;
    vxfw.DrawContext.init(screen.width_method);
    const covered = self.overlaid();
    var focused = &panes[0];
    for (panes) |*pane| {
        const rect = clip(pane.rect, self.area(win.width, win.height));
        pane.view.builder.palette = self.palette;
        try pane.view.prepare(pane.transcript, pane.editor, rect.width, screen.width_method);
        pane.view.overlaid = covered;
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

/// Whether a modal dialog or the next-key popup covers the panes.
fn overlaid(self: *const Screen) bool {
    const modal_open = if (self.dialogs) |set| set.hasModal() else false;
    return modal_open or self.key_hints.len > 0;
}

fn drawTabBar(self: *Screen, ctx: vxfw.DrawContext, width: u16) std.mem.Allocator.Error!vxfw.Surface {
    const arena = ctx.arena;
    const text = try arena.alloc(vaxis.Segment, self.tabs.len);
    for (self.tabs, text, 1..) |tab, *segment, number| {
        var style = self.theme.footer;
        style.reverse = tab.current;
        segment.* = .{ .text = try tab.text(arena, number), .style = style };
    }
    const rich = try arena.create(vxfw.RichText);
    rich.* = .{ .text = text, .softwrap = false, .overflow = .clip, .width_basis = .parent };
    return rich.widget().draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Screen = @ptrCast(@alignCast(ptr));
    return self.drawScreen(ctx);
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

    var children: std.ArrayList(vxfw.SubSurface) = .empty;
    if (self.tabs.len > 1) {
        const bar = try self.drawTabBar(ctx, size.width);
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = bar });
    }
    var hints_bottom: u16 = 0;
    var now_ms: i64 = 0;
    for (self.panes) |pane| {
        const rect = clip(pane.rect, pane_bounds);
        const bar_rows: u16 = @intFromBool(pane.bar != null and rect.height > 0);
        if (pane.bar) |bar| if (bar_rows > 0) {
            var style = self.theme.footer;
            style.reverse = pane.focused;
            try children.append(ctx.arena, .{
                .origin = .{ .row = rect.y, .col = rect.x },
                .surface = try row_view.row(ctx, self.widget(), &self.theme, rect.width, bar, .{
                    .fill = " ",
                    .pad = 1,
                    .now_ms = pane.view.builder.now_ms,
                    .palette = self.palette,
                    .style = style,
                }),
            });
        };
        const view = pane.view;
        view.hide_editor = dock_height > 0;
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
                .{ .now_ms = now_ms, .palette = self.palette, .style = self.theme.footer },
            ),
        });
    }

    const dialog_open = if (self.dialogs) |set| !set.isEmpty() else false;
    if (self.key_hints.len > 0 and !dialog_open) {
        if (try self.drawKeyHints(ctx, size.width, hints_bottom)) |popup| {
            try children.append(ctx.arena, popup);
        }
    }
    if (self.dialogs) |set| try children.appendSlice(
        ctx.arena,
        try set.drawModals(ctx, self.widget(), &self.theme, self.look.cursor, size),
    );
    surface.children = children.items;
    return surface;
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
    const max_cols: usize = 3;
    var num_cols: usize = @min((self.key_hints.len + max_col_rows - 1) / max_col_rows, max_cols);
    var key_ws: [max_cols]u16 = .{ 0, 0, 0 };
    var col_ws: [max_cols]u16 = .{ 0, 0, 0 };
    var rows: usize = 0;
    var shown_count: usize = 0;
    var total_inner: u16 = 0;
    while (num_cols > 0) : (num_cols -= 1) {
        rows = @min((self.key_hints.len + num_cols - 1) / num_cols, max_col_rows);
        shown_count = @min(self.key_hints.len, rows * num_cols);
        key_ws = .{ 0, 0, 0 };
        col_ws = .{ 0, 0, 0 };
        for (0..num_cols) |c| {
            const start = c * rows;
            const end = @min(start + rows, shown_count);
            var kw: u16 = 0;
            var lw: u16 = 0;
            for (self.key_hints[start..end]) |entry| {
                kw = @max(kw, @as(u16, @intCast(ctx.stringWidth(entry.key))));
                lw = @max(lw, @as(u16, @intCast(ctx.stringWidth(entry.label))));
            }
            key_ws[c] = kw;
            col_ws[c] = kw + 2 + lw;
        }
        total_inner = 0;
        for (0..num_cols) |c| {
            if (c > 0) total_inner += 3;
            total_inner += col_ws[c];
        }
        if (num_cols == 1 or total_inner + 4 <= total_width) break;
    }
    const title_w: u16 = @intCast(ctx.stringWidth(self.key_hints_prefix));
    const box_w = @min(total_width, @max(total_inner, title_w + 2) + 4);
    const box_h: u16 = @intCast(rows + 2);
    var box = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = box_w, .height = box_h });
    const border_style = self.theme.border;
    @memset(box.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
    writePopupBorders(&box, ctx, self.key_hints_prefix, border_style, self.theme.role(.hint));
    const inner_max = box_w - 2;
    var col_x: u16 = 2;
    for (0..num_cols) |c| {
        const start = c * rows;
        const end = @min(start + rows, shown_count);
        const col_limit = @min(col_x + col_ws[c], inner_max);
        for (self.key_hints[start..end], 0..) |entry, r_idx| {
            const row: u16 = @intCast(r_idx + 1);
            view_text.writeClipped(&box, ctx, col_x, row, col_limit, entry.key, self.theme.focus);
            const label_col: u16 = @min(col_x + key_ws[c] + 2, col_limit);
            const label_style: vaxis.Style = if (entry.more) self.theme.role(.muted) else .{};
            view_text.writeClipped(&box, ctx, label_col, row, col_limit, entry.label, label_style);
        }
        col_x = @min(col_x + col_ws[c] + 3, inner_max);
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

fn paintSurface(surface: vxfw.Surface, win: vaxis.Window, focused: vxfw.Widget, canvas: vaxis.Style) void {
    const win_top: i32 = @max(0, -win.y_off, -win.parent_y_off);
    const win_left: i32 = @max(0, -win.x_off, -win.parent_x_off);
    if (surface.buffer.len > 0) {
        // Only the cells inside the window are written, as `writeCell` drops the others.
        const width = surface.size.width;
        const top: usize = @intCast(win_top);
        const left: usize = @intCast(win_left);
        const bottom = @min(surface.size.height, win.height);
        const right = @min(width, win.width);
        const has_canvas = canvas.fg != .default or canvas.bg != .default;
        var row = top;
        while (row < bottom) : (row += 1) {
            const cells = surface.buffer[row * width ..][0..width];
            var col = left;
            while (col < right) : (col += 1) {
                var cell = cells[col];
                if (has_canvas) {
                    if (cell.style.fg == .default) cell.style.fg = canvas.fg;
                    if (cell.style.bg == .default) cell.style.bg = canvas.bg;
                }
                win.writeCell(@intCast(col), @intCast(row), cell);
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
/// does, but fills default colors from `canvas` and skips surfaces and rows
/// outside the window.
fn drawSurface(root: vxfw.Surface, win: vaxis.Window, focused: vxfw.Widget, canvas: vaxis.Style) void {
    if (!surfaceVisible(win)) return;
    paintSurface(root, win, focused, canvas);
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
        paintSurface(child.surface, child_win, focused, canvas);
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
        try ctx.tick(ms, self.widget());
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

//! The whole terminal: a pane, and the footer below it. The next-key popup
//! and the dialogs draw above both.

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
const Look = tui_options.Look;

io: std.Io,
arena: std.heap.ArenaAllocator,
theme: themes.Theme = themes.default,
look: Look = .default,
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
/// The pane of the frame being drawn.
pane: ?*View = null,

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
};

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

/// Draws one frame of `pane` and the footer into the window.
pub fn render(self: *Screen, win: vaxis.Window, pane: Pane) !void {
    self.last = null;
    _ = self.arena.reset(.{ .retain_with_limit = frame_retain_bytes });
    const screen = win.screen;
    vxfw.DrawContext.init(screen.width_method);
    try pane.view.prepare(pane.transcript, pane.editor, win.width, screen.width_method);
    pane.view.overlaid = self.overlaid();
    pane.view.prompt.cursor = self.look.cursor;
    self.pane = pane.view;
    defer self.pane = null;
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
    drawSurface(surface, win, if (typing) pane.view.prompt.widget() else self.widget(), canvas);
    self.last = surface;
    if (surface.children.len == 0) return pane.view.finish(null, win);
    const placed = surface.children[0];
    try pane.view.finish(placed.surface, win.child(.{
        .x_off = @intCast(placed.origin.col),
        .y_off = @intCast(placed.origin.row),
        .width = placed.surface.size.width,
        .height = placed.surface.size.height,
    }));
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

/// Whether a dialog or the next-key popup covers the panes.
fn overlaid(self: *const Screen) bool {
    const dialog_open = if (self.dialogs) |set| !set.isEmpty() else false;
    return dialog_open or self.key_hints.len > 0;
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Screen = @ptrCast(@alignCast(ptr));
    return self.drawScreen(ctx);
}

fn drawScreen(self: *Screen, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const size = ctx.max.size();
    // The screen is cleared before each frame, so the root needs no buffer; vxfw sizes buffers with u16.
    var surface: vxfw.Surface = .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = &.{} };
    if (size.height < 5 or size.width < 2) {
        return surface;
    }
    const footer_height: u16 = @intCast(@min(self.footer_rows.len, size.height - 4));
    const pane_rows = size.height - footer_height;

    var children: std.ArrayList(vxfw.SubSurface) = .empty;
    const pane = self.pane.?;
    var pane_ctx = ctx.withConstraints(
        .{ .width = size.width, .height = pane_rows },
        .{ .width = size.width, .height = pane_rows },
    );
    pane_ctx.arena = pane.arena.allocator();
    try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = try pane.draw(pane_ctx) });
    for (0..footer_height) |index| {
        try children.append(ctx.arena, .{
            .origin = .{ .row = @intCast(pane_rows + index), .col = 0 },
            .surface = try row_view.row(
                ctx,
                self.widget(),
                &self.theme,
                size.width,
                self.footer_rows[index],
                .{ .now_ms = pane.builder.now_ms, .style = self.theme.footer },
            ),
        });
    }

    const dialog_open = if (self.dialogs) |set| !set.isEmpty() else false;
    if (self.key_hints.len > 0 and !dialog_open) {
        if (try self.drawKeyHints(ctx, size.width, pane.hints_bottom)) |popup| {
            try children.append(ctx.arena, popup);
        }
    }
    if (self.dialogs) |set| try children.appendSlice(
        ctx.arena,
        try set.draw(ctx, self.widget(), &self.theme, self.look.cursor, size),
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
    const border_style = self.theme.editor_border;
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

/// Draws `surface` and its children into `win`, as `vxfw.Surface.render`
/// does. That one sorts the children with `std.mem.sort`, which in a safe
/// build fills a buffer for 512 children on each call, for every surface of
/// every frame.
fn drawSurface(surface: vxfw.Surface, win: vaxis.Window, focused: vxfw.Widget, canvas: vaxis.Style) void {
    const win_top: i32 = @max(0, -win.y_off, -win.parent_y_off);
    const win_left: i32 = @max(0, -win.x_off, -win.parent_x_off);
    if (win_top >= win.height or win_left >= win.width) return;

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
    for (surface.children) |child| {
        const child_win = win.child(.{
            .x_off = @intCast(child.origin.col),
            .y_off = @intCast(child.origin.row),
            .width = @intCast(child.surface.size.width),
            .height = @intCast(child.surface.size.height),
        });
        const child_top: i32 = @max(0, -child_win.y_off, -child_win.parent_y_off);
        const child_left: i32 = @max(0, -child_win.x_off, -child_win.parent_x_off);
        if (child_top >= child_win.height or child_left >= child_win.width) continue;
        drawSurface(child.surface, child_win, focused, canvas);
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

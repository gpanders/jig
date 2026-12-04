//! The root widget: transcript viewport, prompt, the borders of the prompt and
//! the footer. Also owns the scroll and spinner state that outlives a frame.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;
const Memo = @import("Memo.zig");

const editors = @import("../editor.zig");
const row_view = @import("row.zig");
const dialog_view = @import("dialog.zig");
const protocol = @import("../../protocol.zig");
const transcript_view = @import("transcript.zig");
const transcripts = @import("../transcript.zig");
const view_text = @import("text.zig");
const view_tool = @import("tool.zig");
const selections = @import("selection.zig");
const gutters = @import("gutter.zig");
const themes = @import("theme.zig");
const tui_options = @import("../options.zig");
const Look = tui_options.Look;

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

/// The prompt text area: the wrapped editor rows that fit between the prompt
/// borders, with the cursor placed on its row.
const Prompt = struct {
    editor: *editors.Editor,
    rows: u16,
    cursor: vaxis.Cell.CursorShape = .beam_blink,

    pub fn widget(self: *const Prompt) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
            .eventHandler = typeErasedEventHandler,
        };
    }

    fn typeErasedEventHandler(_: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        if (event == .mouse) try ctx.addCmd(.{ .set_mouse_shape = .text });
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Prompt = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *const Prompt, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        var surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = width, .height = self.rows });

        const rows = try self.editor.rows(ctx.arena, width);
        const text = self.editor.slice();
        var row: u16 = 0;
        while (row < self.rows) : (row += 1) {
            const index = self.editor.scroll + row;
            if (index >= rows.len) {
                break;
            }
            const line = text[rows[index].start..rows[index].end];
            var col: u16 = 0;
            var iter = ctx.graphemeIterator(line);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(line);
                const glyph_width: u8 = @intCast(ctx.stringWidth(bytes));
                surface.writeCell(col, row, .{ .char = .{ .grapheme = bytes, .width = glyph_width } });
                col += glyph_width;
            }
        }

        const cursor_row = editors.rowOf(rows, self.editor.cursor);
        if (cursor_row >= self.editor.scroll and cursor_row < self.editor.scroll + self.rows) {
            const line = rows[cursor_row];
            surface.cursor = .{
                .row = @intCast(cursor_row - self.editor.scroll),
                .col = @intCast(ctx.stringWidth(text[line.start..self.editor.cursor])),
                .shape = self.cursor,
            };
        }
        return surface;
    }
};

const testing = std.testing;

const scrollbar_thumb = "\u{2590}";
const scrollbar_hover = "\u{2588}";
/// How soon a press after another at the same place counts as a double or
/// triple click.
const double_click_ms = 500;

/// Position in the transcript: row offset within an item (counting full
/// expanded call heights) and screen column. Stays anchored across call scroll.
const Spot = struct {
    item: usize,
    row: i32,
    col: u16,
};

/// A transcript item as the last frame drew it.
const Shown = struct {
    index: usize,
    row: i32,
    col: i32,
    height: i32,
    width: u16,
    /// The box of an open call that scrolls.
    box: ?Box = null,
};

/// Visible bounds of a scrolled tool box: top row within the item and visible
/// body row range.
const Box = struct {
    top: i32,
    scroll: u32,
    max: u32,
    rows: u16,

    /// The row of the item with every body in full, from the row
    /// `local` of the item as it shows.
    fn wholeRow(self: Box, local: i32, col: u16) struct { i32, u16 } {
        if (local < self.top) return .{ local, col };
        const scroll: i32 = @intCast(self.scroll);
        if (local == self.top) return .{ self.top + 1 + scroll, 0 };
        if (local > self.top + self.rows) return .{ self.top + scroll + self.rows, std.math.maxInt(u16) };
        return .{ local + scroll, col };
    }

    /// The row of the item as it shows, from the row `whole` of the item
    /// with every body in full. A row that scrolled out of the box is at
    /// the edge of the box.
    fn shownRow(self: Box, whole: i32, col: u16) struct { i32, u16 } {
        if (whole <= self.top) return .{ whole, col };
        const body = whole - self.top - 1;
        if (body < self.scroll) return .{ self.top + 1, 0 };
        if (body >= self.scroll + self.rows) return .{ self.top + self.rows, std.math.maxInt(u16) };
        return .{ whole - @as(i32, @intCast(self.scroll)), col };
    }
};

fn firstShownColumn(surface: vxfw.Surface, col: i32) ?struct { width: u16, col: i32 } {
    if (transcript_view.indexOf(surface) != null) {
        if (surface.size.height == 0) return null;
        return .{ .width = surface.size.width, .col = col };
    }
    for (surface.children) |child| {
        if (firstShownColumn(child.surface, col + child.origin.col)) |found| return found;
    }
    return null;
}

fn shownItems(
    arena: std.mem.Allocator,
    surface: vxfw.Surface,
    transcript: *const transcripts.Transcript,
) ![]const Shown {
    var out: std.ArrayList(Shown) = .empty;
    try collectShown(arena, surface, 0, 0, transcript, &out);
    return out.items;
}

fn collectShown(
    arena: std.mem.Allocator,
    surface: vxfw.Surface,
    row: i32,
    col: i32,
    transcript: *const transcripts.Transcript,
    out: *std.ArrayList(Shown),
) !void {
    if (transcript_view.indexOf(surface)) |index| {
        if (surface.size.height == 0) return;
        const items = transcript.items.items;
        const open_call = index < items.len and items[index] == .tool and items[index].tool.open;
        try out.append(arena, .{
            .index = index,
            .row = row,
            .col = col,
            .height = surface.size.height,
            .width = surface.size.width,
            .box = if (open_call) boxOf(surface, 0) else null,
        });
        return;
    }
    for (surface.children) |child| {
        try collectShown(arena, child.surface, row + child.origin.row, col + child.origin.col, transcript, out);
    }
}

fn boxOf(surface: vxfw.Surface, row: i32) ?Box {
    if (view_tool.scrolledOf(surface)) |scrolled| {
        return .{ .top = row + scrolled.top, .scroll = scrolled.scroll, .max = scrolled.max, .rows = scrolled.rows };
    }
    for (surface.children) |child| if (boxOf(child.surface, row + child.origin.row)) |found| return found;
    return null;
}

/// Maps a screen coordinate to a transcript position, clamping above to the
/// start of the first item and below to the end of the last.
fn spotAt(shown: []const Shown, point: selections.Point) ?Spot {
    if (shown.len == 0) return null;
    if (point.row < shown[0].row) return .{ .item = shown[0].index, .row = 0, .col = 0 };
    for (shown) |item| {
        if (point.row >= item.row + item.height) continue;
        const local = point.row - item.row;
        const row, const col = if (item.box) |box| box.wholeRow(local, point.col) else .{ local, point.col };
        return .{ .item = item.index, .row = row, .col = col };
    }
    const last = shown[shown.len - 1];
    const row, const col = if (last.box) |box|
        box.wholeRow(last.height - 1, std.math.maxInt(u16))
    else
        .{ last.height - 1, std.math.maxInt(u16) };
    return .{ .item = last.index, .row = row, .col = col };
}

/// Where a place in the transcript is on the screen. A place in an item that
/// was not drawn is above or below every item that was.
fn pointOf(shown: []const Shown, spot: Spot) ?selections.Point {
    if (shown.len == 0) return null;
    for (shown) |item| {
        if (item.index != spot.item) continue;
        const row, const col = if (item.box) |box| box.shownRow(spot.row, spot.col) else .{ spot.row, spot.col };
        return .{ .row = item.row + row, .col = col };
    }
    if (spot.item < shown[0].index) return .{ .row = shown[0].row - 1, .col = 0 };
    const last = shown[shown.len - 1];
    return .{ .row = last.row + last.height, .col = std.math.maxInt(u16) };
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

pub const View = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    layout_arena: std.heap.ArenaAllocator,
    layout_cache: LayoutCache = .{},
    /// Transcript scroll view paired with its scrollbar.
    bars: vxfw.ScrollBars = .{
        .scroll_view = .{ .children = .{ .slice = &.{} } },
        .draw_horizontal_scrollbar = false,
        .vertical_scrollbar_thumb = .{
            .char = .{ .grapheme = scrollbar_thumb, .width = 1 },
            .style = themes.default.scrollbar,
        },
        .vertical_scrollbar_hover_thumb = .{
            .char = .{ .grapheme = scrollbar_hover, .width = 1 },
            .style = themes.default.scrollbar,
        },
        .vertical_scrollbar_drag_thumb = .{
            .char = .{ .grapheme = scrollbar_hover, .width = 1 },
            .style = themes.default.scrollbar_drag,
        },
    },
    /// Active TUI theme resolved from `look`.
    theme: themes.Theme = themes.default,
    builder: transcript_view.Builder,
    memo: Memo,
    look: Look = .default,
    heights: transcript_view.Heights,
    prompt: Prompt,
    animation: Animation,
    /// A run goes on.
    working: bool = false,
    /// True while the view follows new output, i.e. while it sits at the bottom.
    follow: bool = true,
    /// True when new transcript output arrived while not following the bottom.
    unseen_below: bool = false,
    /// Bounds of the overlaid not-tailing pill from the last frame, if shown.
    pill: ?PillRect = null,
    /// Whether prompts, replies and calls show their time.
    timestamps: bool = false,
    /// Transcript rows drawn last frame; a page is one viewport.
    viewport: u16 = 1,
    /// The surface drawn last frame, for hit testing. Valid until the next
    /// frame resets the arena.
    last: ?vxfw.Surface = null,
    /// Where the left button went down in the transcript, until it goes up.
    pressed: ?Spot = null,
    /// The text the mouse selected, which shows until the next click. It
    /// stays with its text while the view scrolls.
    selection: ?struct { anchor: Spot, head: Spot } = null,
    /// Per-view focused transcript row (for keyboard navigation in transcript mode).
    focus: ?transcript_view.Focus = null,
    /// The press that went down cleared a selection.
    dismissed: bool = false,
    /// The state that a drag with ctrl or alt held sets on each item it moves over.
    folding: ?bool = null,
    /// The last press of the left button, which a quick press at the same
    /// place counts on from.
    last_press: ?struct { at_ms: i64, row: i16, col: i16, count: u2 } = null,
    /// Prompts that wait to run, one dim row each below the transcript.
    queued: []const []const u8 = &.{},
    /// Active retry notice shown in warning style below the transcript.
    retry_text: ?[]const u8 = null,
    /// Running-jobs strip or `jobs` mode rows shown above the editor box.
    job_rows: []const []const row_view.Segment = &.{},
    /// True when `job_rows[0]` is a clickable summary header that toggles expansion.
    job_rows_collapsible: bool = false,
    /// Set by clicking `job_rows[0]` when `job_rows_collapsible` is true; consumed by the TUI.
    job_rows_toggled: bool = false,
    /// Footer rows of segments (defaults to one empty row).
    footer_rows: []const []const row_view.Segment = &.{},
    /// The open dialogs, drawn above the rest.
    dialogs: ?*dialog_view.Dialogs = null,
    /// Pending key prefix title and entries for the non-modal next-key popup.
    key_hints_prefix: []const u8 = "",
    key_hints: []const KeyHint = &.{},
    /// The segments of the top and the bottom border of the prompt.
    borders: [2][]const row_view.Segment = .{ &.{}, &.{} },

    /// One next-key entry shown in the pending-sequence popup.
    pub const KeyHint = struct {
        key: []const u8,
        label: []const u8,
        more: bool = false,
    };

    pub const PillRect = struct {
        row: u16,
        col: u16,
        width: u16,
    };

    const LayoutCache = struct {
        transcript: ?*const transcripts.Transcript = null,
        generation: u64 = 0,
        count: usize = 0,
        tools: transcripts.ToolsDisplay = .coalesced,
        thinking: transcripts.ThinkingDisplay = .hidden,
        divider_ms: i64 = 0,
        width: u16 = 0,
        open_call_rows: u16 = 0,
        places: []const transcripts.Place = &.{},
        dividers: []const ?transcript_view.Divider = &.{},
        estimated_height: u32 = 0,
    };

    /// A scroll large enough to run past the last item, so that a last item
    /// taller than the viewport shows its bottom instead of its top.
    const follow_rows = std.math.maxInt(i17);

    const frame_retain_bytes = 1 << 20;

    pub fn init(gpa: std.mem.Allocator, io: std.Io) View {
        return .{
            .io = io,
            .arena = .init(gpa),
            .layout_arena = .init(gpa),
            .builder = .{ .transcript = undefined, .arena = gpa },
            .memo = .init(gpa),
            .heights = .init(gpa),
            .prompt = .{ .editor = undefined, .rows = 1 },
            .animation = .{ .io = io },
        };
    }

    /// Drops cached transcript layout and Markdown memo entries so the next draw re-renders.
    pub fn clearMemo(self: *View) void {
        self.layout_cache.transcript = null;
        self.memo.clear();
    }

    /// Draws what follows with `look`.
    pub fn setLook(self: *View, look: Look) void {
        self.look = look;
        self.theme = look.theme;
        self.bars.vertical_scrollbar_thumb.style = self.theme.scrollbar;
        self.bars.vertical_scrollbar_hover_thumb.style = self.theme.scrollbar;
        self.bars.vertical_scrollbar_drag_thumb.style = self.theme.scrollbar_drag;
        self.last = null;
        self.layout_cache.transcript = null;
        self.memo.clear();
        self.unselect();
    }

    pub fn deinit(self: *View) void {
        self.memo.deinit();
        self.heights.deinit();
        self.layout_arena.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn widget(self: *View) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = typeErasedDrawFn,
            .captureHandler = typeErasedCaptureHandler,
        };
    }

    fn typeErasedCaptureHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *View = @ptrCast(@alignCast(ptr));
        if (event == .mouse) try self.select(ctx, event.mouse);
    }

    /// The part of the screen that a selection can take: the transcript,
    /// without the scrollbar.
    fn bounds(self: *const View) selections.Bounds {
        const width = if (self.last) |surface| surface.size.width else 0;
        return .{ .rows = self.viewport, .cols = width -| 1 };
    }

    /// Press starts a selection, drag extends it and release copies the selected
    /// text. Child widgets receive only click releases so drags never trigger
    /// clicks.
    fn select(self: *View, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) !void {
        if (mouse.button != .left) return;
        if (self.pressed == null and self.folding == null and !self.dismissed and
            self.inPill(mouse.row, mouse.col))
        {
            return;
        }
        const area = self.bounds();
        if (area.rows == 0 or area.cols == 0) return;
        const point: selections.Point = .{
            .row = std.math.clamp(mouse.row, 0, @as(i32, area.rows) - 1),
            .col = @intCast(std.math.clamp(mouse.col, 0, @as(i32, area.cols) - 1)),
        };
        const arena = self.arena.allocator();
        const shown = try shownItems(arena, self.last orelse return, self.builder.transcript);
        switch (mouse.type) {
            .press => {
                const inside = mouse.row >= 0 and mouse.row < area.rows and mouse.col >= 0 and mouse.col < area.cols;
                if (inside and (mouse.mods.ctrl or mouse.mods.alt)) if (spotAt(
                    shown,
                    point,
                )) |spot| if (self.fold(spot, null)) |open| {
                    self.folding = open;
                    self.selection = null;
                    self.pressed = null;
                    self.dismissed = false;
                    self.last_press = null;
                    return ctx.consumeAndRedraw();
                };
                if (inside and try self.selectClicked(arena, shown, point, self.countPress(mouse))) {
                    self.dismissed = false;
                    self.pressed = null;
                    return ctx.consumeAndRedraw();
                }
                self.dismissed = self.selection != null;
                if (self.dismissed) {
                    self.selection = null;
                    ctx.redraw = true;
                }
                self.pressed = if (inside) spotAt(shown, point) else null;
            },
            .drag => {
                if (self.folding) |open| {
                    if (spotAt(shown, point)) |spot| _ = self.fold(spot, open);
                    return ctx.consumeAndRedraw();
                }
                self.last_press = null;
                const anchor = self.pressed orelse return;
                self.selection = .{ .anchor = anchor, .head = spotAt(shown, point) orelse return };
                // The text under the selection stays where it is.
                self.follow = false;
                ctx.consumeAndRedraw();
            },
            .release => {
                if (self.folding != null) {
                    self.folding = null;
                    return ctx.consumeEvent();
                }
                self.pressed = null;
                // A click that clears a selection does nothing else.
                if (self.dismissed) {
                    self.dismissed = false;
                    return ctx.consumeEvent();
                }
                const selection = self.selection orelse return;
                const copied = if (shown.len == 0) "" else try self.copy(
                    arena,
                    shown[0].width,
                    shown[0].col,
                    selection.anchor,
                    selection.head,
                    .source,
                );
                if (copied.len > 0) try ctx.addCmd(.{ .copy_to_clipboard = copied });
                ctx.consumeEvent();
            },
            else => {},
        }
    }

    /// Opens or closes the item at `spot`: to `open`, or the other way when
    /// it is null. The row of a group opens or closes the group. Returns the
    /// new state, or null when the item does not open and close.
    fn fold(self: *View, spot: Spot, open: ?bool) ?bool {
        const transcript = self.builder.transcript;
        const index = spot.item;
        if (index >= transcript.items.items.len) return null;
        if (self.builder.placeOf(index).group) |group| {
            const summary = spot.row <= @intFromBool(self.builder.separates(index));
            if (summary or !group.open) {
                const want = open orelse !group.open;
                if (want != group.open) transcript.toggleGroup(index);
                return want;
            }
        }
        const now = transcript_view.openState(&transcript.items.items[index]) orelse return null;
        const want = open orelse !now;
        if (want != now) transcript.toggleItem(index);
        return want;
    }

    /// How many presses in a row `mouse` makes at one place: 1, 2 or 3.
    fn countPress(self: *View, mouse: vaxis.Mouse) u2 {
        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const count: u2 = if (self.last_press) |last|
            if (now - last.at_ms <= double_click_ms and
                last.row == mouse.row and last.col == mouse.col) last.count +| 1 else 1
        else
            1;
        self.last_press = .{ .at_ms = now, .row = mouse.row, .col = mouse.col, .count = count };
        return count;
    }

    /// Selects the word at `point` for a second press, or its whole region
    /// for a third. Returns whether it selected.
    fn selectClicked(
        self: *View,
        arena: std.mem.Allocator,
        shown: []const Shown,
        point: selections.Point,
        count: u2,
    ) !bool {
        if (count < 2) return false;
        const frame = try selections.Frame.init(arena, &.{.{ .surface = self.last orelse return false }});
        const chosen = (if (count == 2) try frame.word(arena, point) else frame.whole(point)) orelse return false;
        self.selection = .{
            .anchor = spotAt(shown, chosen.anchor) orelse return false,
            .head = spotAt(shown, chosen.head) orelse return false,
        };
        self.follow = false;
        return true;
    }

    /// Returns the selected text copied according to `how`, or null when
    /// nothing is selected. Valid until the next frame.
    pub fn selectedText(self: *View, how: selections.Copy) !?[]const u8 {
        const selection = self.selection orelse return null;
        const column = firstShownColumn(self.last orelse return null, 0) orelse return null;
        const copied = try self.copy(
            self.arena.allocator(),
            column.width,
            column.col,
            selection.anchor,
            selection.head,
            how,
        );
        return if (copied.len == 0) null else copied;
    }

    /// Copies text from `anchor` to `head`, including off-screen items.
    fn copy(
        self: *View,
        arena: std.mem.Allocator,
        width: u16,
        col: i32,
        anchor: Spot,
        head: Spot,
        how: selections.Copy,
    ) ![]const u8 {
        const low = @min(anchor.item, head.item);
        const high = @max(anchor.item, head.item);
        // Each open call shows all of its body, so the rows of the spots hold.
        var builder = self.builder;
        builder.memo = null;
        builder.whole = true;
        builder.places = try self.builder.transcript.places(arena);
        builder.sources = how == .source;
        builder.decorations = false;
        const source = builder.source().builder;
        const placed = try arena.alloc(selections.Placed, high - low + 1);
        var row: i32 = 0;
        for (placed, low..) |*out, index| {
            const item = source.buildFn(source.userdata, index, 0) orelse return "";
            const surface = try item.draw(.{
                .arena = arena,
                .min = .{ .width = width },
                .max = .{ .width = width, .height = null },
                .cell_size = .{},
            });
            out.* = .{ .surface = surface, .row = row, .col = col };
            row += surface.size.height;
        }
        const frame = try selections.Frame.init(arena, placed);
        return frame.text(arena, .{
            .anchor = .{ .row = placed[anchor.item - low].row + anchor.row, .col = anchor.col },
            .head = .{ .row = placed[head.item - low].row + head.row, .col = head.col },
        }, how);
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *View = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *View, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const size = ctx.max.size();
        // The screen is cleared before each frame, so the root needs no buffer; vxfw sizes buffers with u16.
        var surface: vxfw.Surface = .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = &.{} };
        if (size.height < 5 or size.width < 2) {
            return surface;
        }

        const footer_height: u16 = @intCast(@min(self.footer_rows.len, size.height - 4));
        const prompt_rows: u16 = @intCast(
            @min(try self.prompt.editor.height(ctx.arena, size.width), size.height - 3 - footer_height),
        );
        self.prompt.rows = prompt_rows;
        const bottom_row = size.height - 1 - footer_height;
        const prompt_row = bottom_row - prompt_rows;
        const top_row = prompt_row - 1;
        // One empty row separates the editor top border from the jobs slot or content above it.
        const above_editor = top_row - 1;
        const jobs_rows: u16 = @intCast(@min(self.job_rows.len, above_editor));
        const jobs_top = above_editor - jobs_rows;
        const above_jobs = if (jobs_rows > 0 and jobs_top > 0) jobs_top - 1 else jobs_top;
        const queued_rows: u16 = @intCast(@min(self.queued.len, above_jobs));
        const queued_top = above_jobs - queued_rows;
        const above_queued = if (queued_rows > 0 and queued_top > 0) queued_top - 1 else queued_top;
        var retry_surface: ?vxfw.Surface = null;
        var retry_rows: u16 = 0;
        if (self.retry_text) |text| if (above_queued > 0) {
            const segments = try ctx.arena.dupe(vaxis.Segment, &.{
                .{ .text = text, .style = self.theme.notice_warning },
            });
            const notice = try gutters.gutter(
                ctx.arena,
                null,
                try view_text.text(ctx.arena, segments, self.theme.notice_warning, true),
            );
            const drawn = try notice.draw(ctx.withConstraints(
                .{ .width = size.width, .height = 1 },
                .{ .width = size.width, .height = @min(@as(u16, 4), above_queued) },
            ));
            retry_surface = drawn;
            retry_rows = drawn.size.height;
        };
        const retry_top = above_queued - retry_rows;
        const list_rows = if (retry_rows > 0 and retry_top > 0) retry_top - 1 else retry_top;
        self.viewport = list_rows;

        // The scroll view always leaves the last column to the scrollbar, so text does not move when it shows.
        const bars = try self.bars.draw(ctx.withConstraints(
            .{ .width = size.width, .height = list_rows },
            .{ .width = size.width, .height = list_rows },
        ));
        const list = bars.children[0].surface;
        // New output does not move text that a selection or focus cursor holds.
        const at_bottom = self.atBottom(list, list_rows);
        self.follow = self.selection == null and self.focus == null and at_bottom;
        if (self.follow) self.unseen_below = false;
        self.pill = null;
        const border: row_view.Frame = .{
            .fill = "─",
            .pad = 1,
            .now_ms = self.builder.now_ms,
            .style = self.theme.editor_border,
        };

        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = bars });
        if ((!at_bottom or self.unseen_below) and list_rows > 0 and self.builder.transcript.items.items.len > 0 and
            (self.dialogs == null or self.dialogs.?.isEmpty()) and self.key_hints.len == 0)
        {
            if (try self.drawFollowPill(ctx, size.width, list_rows)) |pill| {
                try children.append(ctx.arena, pill);
            }
        }
        if (retry_surface) |drawn| {
            try children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(retry_top), .col = 0 },
                .surface = drawn,
            });
        }
        for (self.queued[self.queued.len - queued_rows ..], queued_top..) |prompt, row| {
            const segments = try ctx.arena.dupe(vaxis.Segment, &.{
                .{
                    .text = prompt[0 .. std.mem.findScalar(u8, prompt, '\n') orelse prompt.len],
                    .style = self.theme.queued,
                },
            });
            const text: *vxfw.RichText = try ctx.arena.create(vxfw.RichText);
            text.* = .{ .text = segments, .softwrap = false, .overflow = .clip, .width_basis = .parent };
            const marked = try gutters.gutter(
                ctx.arena,
                .{ .glyph = "\u{21b3}", .style = self.theme.queued },
                text.widget(),
            );
            try children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(row), .col = 0 },
                .surface = try marked.draw(rowContext(ctx, size.width, 1)),
            });
        }
        for (self.job_rows[0..jobs_rows], jobs_top.., 0..) |segments, row, idx| {
            const owner = if (idx == 0 and self.job_rows_collapsible)
                self.jobsToggleWidget()
            else
                self.widget();
            try children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(row), .col = 0 },
                .surface = try row_view.row(
                    ctx,
                    owner,
                    &self.theme,
                    size.width,
                    segments,
                    .{ .now_ms = self.builder.now_ms },
                ),
            });
        }
        try children.append(ctx.arena, .{
            .origin = .{ .row = top_row, .col = 0 },
            .surface = try row_view.row(ctx, self.widget(), &self.theme, size.width, self.borders[0], border),
        });
        try children.append(ctx.arena, .{
            .origin = .{ .row = prompt_row, .col = 0 },
            .surface = try self.prompt.draw(rowContext(ctx, size.width, prompt_rows)),
        });
        try children.append(ctx.arena, .{
            .origin = .{ .row = bottom_row, .col = 0 },
            .surface = try row_view.row(ctx, self.widget(), &self.theme, size.width, self.borders[1], border),
        });
        for (0..footer_height) |index| {
            try children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(bottom_row + 1 + index), .col = 0 },
                .surface = try row_view.row(
                    ctx,
                    self.widget(),
                    &self.theme,
                    size.width,
                    self.footer_rows[index],
                    .{ .now_ms = self.builder.now_ms, .style = self.theme.footer },
                ),
            });
        }

        if (self.key_hints.len > 0 and (self.dialogs == null or self.dialogs.?.isEmpty())) {
            if (try self.drawKeyHints(ctx, size.width, above_jobs)) |popup| {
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

    /// Draws a compact non-modal overlay above the editor listing the next
    /// keys of a pending sequence or the bindings of the active mode.
    fn drawKeyHints(
        self: *View,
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
                writeClipped(&box, ctx, col_x, row, col_limit, entry.key, self.theme.focus);
                const label_col: u16 = @min(col_x + key_ws[c] + 2, col_limit);
                const label_style: vaxis.Style = if (entry.more) self.theme.role(.muted) else .{};
                writeClipped(&box, ctx, label_col, row, col_limit, entry.label, label_style);
            }
            col_x = @min(col_x + col_ws[c] + 3, inner_max);
        }
        return .{
            .origin = .{ .row = @intCast(max_rows - box_h), .col = @intCast(total_width - box_w) },
            .surface = box,
            .z_index = 1,
        };
    }

    fn inPill(self: *const View, row: i32, col: i32) bool {
        const rect = self.pill orelse return false;
        return row == rect.row and col >= rect.col and col < @as(i32, rect.col) + rect.width;
    }

    fn jobsToggleWidget(self: *View) vxfw.Widget {
        return .{
            .userdata = self,
            .eventHandler = jobsToggleEvent,
            .drawFn = drawNothing,
        };
    }

    fn jobsToggleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *View = @ptrCast(@alignCast(ptr));
        if (event != .mouse) return;
        const mouse = event.mouse;
        // Not setMouseShape, which asks for a frame on each motion.
        try ctx.addCmd(.{ .set_mouse_shape = .pointer });
        if (mouse.button != .left) return ctx.consumeEvent();
        if (mouse.type == .press) return ctx.consumeEvent();
        if (mouse.type == .release) {
            self.job_rows_toggled = true;
            ctx.consumeAndRedraw();
        }
    }

    fn pillWidget(self: *View) vxfw.Widget {
        return .{
            .userdata = self,
            .eventHandler = pillEvent,
            .drawFn = drawNothing,
        };
    }

    fn drawNothing(ptr: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *View = @ptrCast(@alignCast(ptr));
        return vxfw.Surface.empty(self.pillWidget());
    }

    fn pillEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *View = @ptrCast(@alignCast(ptr));
        if (event != .mouse) return;
        const mouse = event.mouse;
        // Not setMouseShape, which asks for a frame on each motion.
        try ctx.addCmd(.{ .set_mouse_shape = .pointer });
        if (mouse.button != .left) return ctx.consumeEvent();
        if (mouse.type == .press) return ctx.consumeEvent();
        if (mouse.type == .release) {
            self.toBottom();
            ctx.consumeAndRedraw();
        }
    }

    fn drawFollowPill(
        self: *View,
        ctx: vxfw.DrawContext,
        total_width: u16,
        list_rows: u16,
    ) std.mem.Allocator.Error!?vxfw.SubSurface {
        const label = if (self.unseen_below) " \u{2193} New output " else " \u{2193} Jump to bottom ";
        const pill_w: u16 = @intCast(ctx.stringWidth(label));
        const text_width = total_width -| 1;
        if (text_width < pill_w or list_rows == 0) return null;
        const style: vaxis.Style = if (self.unseen_below)
            themes.merge(self.theme.selected, self.theme.match)
        else
            self.theme.selected;
        var box = try vxfw.Surface.init(ctx.arena, self.pillWidget(), .{ .width = pill_w, .height = 1 });
        @memset(box.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        writeClipped(&box, ctx, 0, 0, pill_w, label, style);
        const col = (text_width - pill_w) / 2;
        const row = list_rows - 1;
        self.pill = .{ .row = row, .col = col, .width = pill_w };
        return .{
            .origin = .{ .row = @intCast(row), .col = @intCast(col) },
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

    fn writeClipped(
        box: *vxfw.Surface,
        ctx: vxfw.DrawContext,
        start_col: u16,
        row: u16,
        limit_col: u16,
        text: []const u8,
        style: vaxis.Style,
    ) void {
        var col = start_col;
        var iter = ctx.graphemeIterator(text);
        while (iter.next()) |grapheme| {
            const bytes = grapheme.bytes(text);
            const gw: u8 = @intCast(ctx.stringWidth(bytes));
            if (gw == 0 or col + gw > limit_col) break;
            box.writeCell(col, row, .{ .char = .{ .grapheme = bytes, .width = gw }, .style = style });
            col += gw;
        }
    }

    /// Keeps the place that a drag of the scrollbar's thumb chose. The view
    /// follows new output again once it is back at the bottom.
    pub fn afterMouse(self: *View) void {
        if (!self.bars.is_dragging_vertical_thumb) return;
        self.follow = false;
        // The thumb picks the top item, which then shows from its first row.
        self.bars.scroll_view.scroll.vertical_offset = 0;
    }

    /// True when the last transcript row is on screen, so new output stays visible.
    fn atBottom(self: *View, list: vxfw.Surface, viewport: u16) bool {
        // A window this short draws no transcript; keep the position it had.
        if (viewport == 0) {
            return self.follow;
        }
        if (list.children.len == 0) {
            return true;
        }
        const last = list.children[list.children.len - 1];
        return !self.bars.scroll_view.scroll.has_more_vertical and
            last.origin.row + @as(i17, @intCast(last.surface.size.height)) <= viewport;
    }

    /// Draws one frame of `transcript` and `editor` into the window. A click
    /// on the frame can change the transcript.
    pub fn render(self: *View, win: vaxis.Window, transcript: *transcripts.Transcript, editor: *editors.Editor) !void {
        self.last = null;
        self.builder.transcript = transcript;
        self.prompt.editor = editor;
        _ = self.arena.reset(.{ .retain_with_limit = frame_retain_bytes });
        const arena = self.arena.allocator();
        self.builder.arena = arena;
        self.builder.memo = &self.memo;
        self.builder.look = &self.look;
        self.builder.theme = &self.theme;
        const text_width = win.width -| (gutters.width + 1);
        const cache = &self.layout_cache;
        const cache_hit = cache.transcript == transcript and
            cache.generation == transcript.generation and
            cache.count == transcript.items.items.len and
            cache.tools == transcript.tools and
            cache.thinking == transcript.thinking and
            cache.divider_ms == self.look.divider_ms and
            cache.width == text_width and
            cache.open_call_rows == self.look.open_call_rows;
        if (!cache_hit) {
            _ = self.layout_arena.reset(.{ .retain_with_limit = frame_retain_bytes });
            const layout_alloc = self.layout_arena.allocator();
            const places = try transcript.places(layout_alloc);
            const dividers = try transcript_view.dividers(
                layout_alloc,
                transcript,
                self.look.divider_ms,
                self.builder.zone,
            );
            const estimated = try self.heights.total(
                transcript,
                places,
                text_width,
                self.look.open_call_rows,
            );
            cache.* = .{
                .transcript = transcript,
                .generation = transcript.generation,
                .count = transcript.items.items.len,
                .tools = transcript.tools,
                .thinking = transcript.thinking,
                .divider_ms = self.look.divider_ms,
                .width = text_width,
                .open_call_rows = self.look.open_call_rows,
                .places = places,
                .dividers = dividers,
                .estimated_height = estimated,
            };
        }
        self.builder.places = cache.places;
        self.reconcileFocus(transcript, self.builder.places);
        self.builder.focused = self.focus;
        self.builder.timestamps = self.timestamps;
        self.builder.dividers = cache.dividers;
        self.prompt.cursor = self.look.cursor;
        self.builder.now_ms = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms));
        const count: u32 = @intCast(self.builder.transcript.items.items.len);
        const view = &self.bars.scroll_view;
        view.item_count = count;
        view.children = self.builder.source();
        // Text starts after the gutter and ends before the scrollbar.
        self.bars.estimated_content_height = cache.estimated_height;
        if (self.follow) {
            view.scroll = .{ .top = count -| 1, .pending_lines = follow_rows };
        }

        const screen = win.screen;
        vxfw.DrawContext.init(screen.width_method);
        self.prompt.editor.width_method = screen.width_method;
        self.memo.width_method = screen.width_method;
        const surface = try self.widget().draw(.{
            .arena = arena,
            .min = .{},
            .max = .{ .width = win.width, .height = win.height },
            .cell_size = .{
                .width = if (screen.width == 0) 0 else screen.width_pix / screen.width,
                .height = if (screen.height == 0) 0 else screen.height_pix / screen.height,
            },
        });
        self.memo.sweep();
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
        drawSurface(surface, win, if (typing) self.prompt.widget() else self.widget(), canvas);
        self.last = surface;
        if (self.selection) |selection| {
            const shown = try shownItems(arena, surface, self.builder.transcript);
            const anchor = pointOf(shown, selection.anchor) orelse return;
            const head = pointOf(shown, selection.head) orelse return;
            const frame = try selections.Frame.init(arena, &.{.{ .surface = surface }});
            try frame.highlight(
                arena,
                win,
                .{ .anchor = anchor, .head = head },
                self.bounds(),
                self.theme.selection,
            );
        }
    }

    /// Appends the widgets under a point from the last frame, innermost last.
    pub fn hitTest(self: *View, gpa: std.mem.Allocator, point: vxfw.Point, hits: *std.ArrayList(vxfw.HitResult)) !void {
        const surface = self.last orelse return;
        if (point.row >= surface.size.height or point.col >= surface.size.width) {
            return;
        }
        try surface.hitTest(gpa, hits, point);
    }

    /// Redraws every `interval_ms` while spinners show, or stops when null.
    /// Returns the tick to arm when the redraws start.
    pub fn isAnimation(self: *const View, w: vxfw.Widget) bool {
        return @intFromPtr(w.userdata) == @intFromPtr(&self.animation);
    }

    pub fn animate(self: *View, interval_ms: ?u16) ?vxfw.Tick {
        self.animation.interval_ms = interval_ms;
        const ms = interval_ms orelse return null;
        if (self.animation.armed) return null;
        self.animation.armed = true;
        return vxfw.Tick.in(self.io, ms, self.animation.widget()).tick;
    }

    pub fn scrollUp(self: *View, rows: u16) void {
        self.bars.scroll_view.scroll.pending_lines -|= @intCast(rows);
        self.follow = false;
    }

    pub fn scrollDown(self: *View, rows: u16) void {
        self.bars.scroll_view.scroll.pending_lines +|= @intCast(rows);
    }

    /// Clears the selection and any press in progress.
    pub fn unselect(self: *View) void {
        self.selection = null;
        self.pressed = null;
        self.dismissed = false;
    }

    /// Keeps the selection on its items when an item is inserted at `index`.
    pub fn inserted(self: *View, index: usize) void {
        if (self.selection) |*selection| {
            if (selection.anchor.item >= index) selection.anchor.item += 1;
            if (selection.head.item >= index) selection.head.item += 1;
        }
        if (self.pressed) |*spot| {
            if (spot.item >= index) spot.item += 1;
        }
        if (self.focus) |*focused| {
            if (focused.index >= index) focused.index += 1;
        }
    }

    /// Shifts transcript indices and scroll anchor when `count` earlier items are prepended.
    pub fn prepended(self: *View, count: usize) void {
        if (count == 0) return;
        self.last = null;
        self.memo.clear();
        self.heights.items.clearRetainingCapacity();
        if (!self.follow) {
            self.bars.scroll_view.scroll.top +|= std.math.cast(u32, count) orelse std.math.maxInt(u32);
        }
        if (self.selection) |*selection| {
            selection.anchor.item += count;
            selection.head.item += count;
        }
        if (self.pressed) |*spot| spot.item += count;
        if (self.focus) |*focused| focused.index += count;
    }

    pub fn clearFocus(self: *View) void {
        self.focus = null;
    }

    /// Collects every currently visible focusable row in display order.
    fn focusableRows(
        arena: std.mem.Allocator,
        transcript: *const transcripts.Transcript,
        places: []const transcripts.Place,
    ) std.mem.Allocator.Error![]const transcript_view.Focus {
        var out: std.ArrayList(transcript_view.Focus) = .empty;
        for (transcript.items.items, 0..) |*entry, idx| {
            const place = if (idx < places.len) places[idx] else transcripts.Place{};
            if (place.hidden or transcript.hides(entry)) continue;
            if (place.group) |group| {
                try out.append(arena, .{ .index = idx, .group = true });
                if (group.open) try out.append(arena, .{ .index = idx, .group = false });
            } else {
                try out.append(arena, .{ .index = idx, .group = false });
            }
        }
        return out.items;
    }

    /// Keeps `self.focus` pointing to a valid visible row after items hide or collapse.
    fn reconcileFocus(
        self: *View,
        transcript: *const transcripts.Transcript,
        places: []const transcripts.Place,
    ) void {
        const focused = self.focus orelse return;
        const items = transcript.items.items;
        if (items.len == 0) {
            self.focus = null;
            return;
        }
        if (focused.index >= items.len) {
            self.focus = .{ .index = items.len - 1, .group = false };
            return;
        }
        const place = if (focused.index < places.len) places[focused.index] else transcripts.Place{};
        if (focused.group) {
            if (place.group == null) self.focus = .{ .index = focused.index, .group = false };
            return;
        }
        if (place.group) |group| {
            if (!group.open) self.focus = .{ .index = focused.index, .group = true };
            return;
        }
        if (place.hidden) {
            // Find the enclosing closed group leader above this hidden call.
            var idx = focused.index;
            while (idx > 0) {
                idx -= 1;
                if (idx < places.len) if (places[idx].group) |group| {
                    if (focused.index <= group.last) {
                        self.focus = .{ .index = idx, .group = true };
                        return;
                    }
                };
            }
        }
    }

    fn scrollToFocus(self: *View, target: transcript_view.Focus) void {
        self.follow = false;
        const scroll = &self.bars.scroll_view.scroll;
        if (self.last) |surface| {
            var arena_state: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
            defer arena_state.deinit();
            if (shownItems(arena_state.allocator(), surface, self.builder.transcript)) |shown| {
                for (shown) |item| {
                    if (item.index != target.index) continue;
                    if (item.row < 0) break;
                    if (item.row >= self.viewport) {
                        scroll.pending_lines +|= @intCast(item.row - self.viewport + 1);
                    } else if (item.row + item.height > self.viewport and item.height <= self.viewport) {
                        scroll.pending_lines +|= @intCast(item.row + item.height - self.viewport);
                    }
                    return;
                }
            } else |_| {}
        }
        scroll.top = @intCast(target.index);
        scroll.vertical_offset = 0;
        scroll.pending_lines = 0;
    }

    /// Focuses and scrolls directly to transcript item `index`.
    pub fn focusItem(self: *View, index: usize) void {
        const target: transcript_view.Focus = .{ .index = index, .group = false };
        self.focus = target;
        self.scrollToFocus(target);
    }

    pub fn focusMove(
        self: *View,
        transcript: *const transcripts.Transcript,
        where: enum { next, prev, first, last },
    ) std.mem.Allocator.Error!bool {
        var arena_state: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const places = try transcript.places(arena);
        self.reconcileFocus(transcript, places);
        const rows = try focusableRows(arena, transcript, places);
        if (rows.len == 0) {
            self.focus = null;
            return false;
        }
        const next_focus: transcript_view.Focus = switch (where) {
            .first => rows[0],
            .last => rows[rows.len - 1],
            .next => blk: {
                const cur = self.focus orelse break :blk rows[rows.len - 1];
                for (rows, 0..) |row, i| {
                    if (row.eql(cur)) break :blk rows[@min(i + 1, rows.len - 1)];
                }
                break :blk rows[rows.len - 1];
            },
            .prev => blk: {
                const cur = self.focus orelse break :blk rows[rows.len - 1];
                for (rows, 0..) |row, i| {
                    if (row.eql(cur)) break :blk rows[i -| 1];
                }
                break :blk rows[0];
            },
        };
        self.focus = next_focus;
        self.scrollToFocus(next_focus);
        return true;
    }

    /// Toggles the focused item or coalesced group, matching click behavior.
    pub fn toggleFocused(self: *View, transcript: *transcripts.Transcript) bool {
        const focused = self.focus orelse return false;
        if (focused.index >= transcript.items.items.len) return false;
        if (focused.group) {
            transcript.toggleGroup(focused.index);
            return true;
        }
        switch (transcript.items.items[focused.index]) {
            .tool, .thinking => {
                transcript.toggleItem(focused.index);
                return true;
            },
            .event => |event| {
                if (!event.expandable()) return false;
                transcript.toggleItem(focused.index);
                return true;
            },
            else => return false,
        }
    }

    /// Extracts text from the focused transcript item (or group) in `how` mode.
    pub fn focusedText(
        self: *View,
        transcript: *transcripts.Transcript,
        width: u16,
        how: selections.Copy,
    ) !?[]const u8 {
        const focused = self.focus orelse return null;
        if (focused.index >= transcript.items.items.len) return null;
        const arena = self.arena.allocator();
        self.builder.transcript = transcript;
        const places = try transcript.places(arena);
        const end_idx = if (focused.group and focused.index < places.len)
            if (places[focused.index].group) |group| group.last else focused.index
        else
            focused.index;
        const effective_width: u16 = if (self.last) |surface|
            if (firstShownColumn(surface, 0)) |column| column.width else @max(width -| 1, 1)
        else
            @max(width -| 1, 1);
        const copied = try self.copy(
            arena,
            effective_width,
            0,
            .{ .item = focused.index, .row = 0, .col = 0 },
            .{ .item = end_idx, .row = std.math.maxInt(i32) / 2, .col = std.math.maxInt(u16) },
            how,
        );
        return if (copied.len == 0) null else copied;
    }

    /// Scrolls the focused open tool call's body by `delta` lines (positive = down).
    pub fn scrollFocused(self: *View, transcript: *transcripts.Transcript, delta: i32) bool {
        const focused = self.focus orelse return false;
        if (focused.group or focused.index >= transcript.items.items.len) return false;
        const tool = switch (transcript.items.items[focused.index]) {
            .tool => |*tool| if (tool.open) tool else return false,
            else => return false,
        };
        var max_scroll: ?u32 = null;
        if (self.last) |surface| {
            var arena_state: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
            defer arena_state.deinit();
            if (shownItems(arena_state.allocator(), surface, transcript)) |shown| {
                for (shown) |item| {
                    if (item.index == focused.index) {
                        if (item.box) |box| max_scroll = box.max;
                        break;
                    }
                }
            } else |_| {}
        }
        const now = if (max_scroll) |max| @min(tool.scroll, max) else tool.scroll;
        if (delta < 0) {
            const amount: u32 = @abs(delta);
            tool.scroll = now -| amount;
            return true;
        }
        const amount: u32 = @intCast(delta);
        if (max_scroll) |max| {
            const stepped = now +| amount;
            tool.scroll = if (stepped >= max and tool.state == .running)
                std.math.maxInt(u32)
            else
                @min(stepped, max);
        } else {
            tool.scroll = now +| amount;
        }
        return true;
    }

    pub fn pageUp(self: *View) void {
        self.scrollUp(self.viewport);
    }

    pub fn pageDown(self: *View) void {
        self.scrollDown(self.viewport);
    }

    /// Records that new transcript output arrived while not following the bottom.
    pub fn noteOutput(self: *View) void {
        if (!self.follow) self.unseen_below = true;
    }

    /// Jumps to the newest output and keeps following it.
    pub fn toBottom(self: *View) void {
        self.selection = null;
        self.pressed = null;
        self.dismissed = false;
        self.focus = null;
        self.follow = true;
        self.unseen_below = false;
    }
};

fn rowContext(ctx: vxfw.DrawContext, width: u16, height: u16) vxfw.DrawContext {
    return ctx.withConstraints(
        .{ .width = width, .height = height },
        .{ .width = width, .height = height },
    );
}

const Fixture = @import("testing.zig").Fixture;
const content = @import("../../ui/content.zig");
const dialogs_ui = @import("../../ui/dialog.zig");

const fake_footer: row_view.Segment = &.{.{ .text = "fake · /tmp" }};

const Draw = struct {
    view: View,
    fixture: Fixture,
    transcript: transcripts.Transcript,
    editor: editors.Editor,

    fn init(self: *Draw, rows: u16, cols: u16) !void {
        self.transcript = transcripts.Transcript.init(testing.allocator);
        self.editor = editors.Editor.init(testing.allocator);
        self.view = .init(testing.allocator, testing.io);
        self.view.footer_rows = &.{&.{fake_footer}};
        try self.fixture.init(rows, cols);
    }

    fn deinit(self: *Draw) void {
        self.view.deinit();
        self.transcript.deinit();
        self.editor.deinit();
        self.fixture.deinit();
        self.* = undefined;
    }

    fn redraw(self: *Draw) !void {
        try self.view.render(self.fixture.win, &self.transcript, &self.editor);
    }

    fn user(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .user = .{ .text = copy, .time = 0 } }) catch unreachable;
    }

    fn assistant(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(
            testing.allocator,
            .{ .assistant = .{ .text = .fromOwnedSlice(copy) } },
        ) catch unreachable;
    }

    fn thinking(self: *Draw, text: []const u8) void {
        self.transcript.thinking = .expanded;
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(
            testing.allocator,
            .{ .thinking = .{ .text = .fromOwnedSlice(copy), .open = true } },
        ) catch unreachable;
    }

    fn tool(
        self: *Draw,
        name: []const u8,
        params: []const u8,
        state: transcripts.State,
        summary: []const u8,
        expanded: []const u8,
        open: bool,
    ) void {
        const item: transcripts.ToolResult = .{
            .id = testing.allocator.dupe(u8, "call") catch unreachable,
            .name = testing.allocator.dupe(u8, name) catch unreachable,
            .state = state,
            .call = content.Block.init(testing.allocator, &.{.{ .text = params }}) catch unreachable,
            .summary = content.Block.init(testing.allocator, &.{.{ .text = summary }}) catch unreachable,
            .expanded = content.Block.init(testing.allocator, &.{.{ .text = expanded }}) catch unreachable,
            .open = open,
        };
        self.transcript.items.append(testing.allocator, .{ .tool = item }) catch unreachable;
    }

    fn notice(self: *Draw, kind: protocol.Notice.Kind, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(
            testing.allocator,
            .{ .notice = .{ .kind = kind, .text = copy } },
        ) catch unreachable;
    }
};

test "the marks of a new look replace those drawn before" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.user("hi");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "\u{2503} hi"));

    var options: tui_options.Options = .{};
    options.marks.user = .{ .span = .{ .text = ">", .style = .{ .role = .accent } } };
    draw_state.view.setLook(.of(options));
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "> hi"));
    try testing.expectEqual(themes.default.role(.accent).fg, draw_state.fixture.style(0, 0).fg);
}

test "a prompt is plain behind its bar and a reply has clean prose" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.user("hi");
    draw_state.assistant("pong");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "\u{2503} hi"));
    try testing.expectEqual(themes.default.user_mark.fg, draw_state.fixture.style(0, 0).fg);
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(2, 0).bg);
    try testing.expect(!draw_state.fixture.style(2, 0).bold);

    // The reply starts after a separator row.
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  pong"));
    try testing.expect(!draw_state.fixture.style(2, 2).bold);
}

test "assistant text is plain and thinking is italic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.assistant("pong");
    draw_state.thinking("hm");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  pong"));
    try testing.expect(!draw_state.fixture.style(2, 0).bold);
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(2, 0).bg);
    // the thinking item starts after a separator row
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  hm"));
    try testing.expect(draw_state.fixture.style(2, 2).italic);
}

test "the calls of an open group take one row each, dimming completed calls and keeping active ones bright" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(24, 34);
    defer draw_state.deinit();
    draw_state.tool("read", "a.txt", .running, "", "", false);
    draw_state.tool("read", "b.txt", .ok, "2 lines", "", false);
    draw_state.tool("bash", "false", .failed, "", "boom", false);
    draw_state.transcript.toggleGroup(0);

    try draw_state.redraw();

    // The group's row is indented one gutter, then each call another gutter to the right.
    try testing.expectEqual(themes.default.running.fg, draw_state.fixture.style(4, 1).fg);
    try testing.expectEqual(themes.default.done.fg, draw_state.fixture.style(4, 2).fg);
    try testing.expect(draw_state.fixture.style(4, 2).dim);
    try testing.expectEqual(themes.default.failed.fg, draw_state.fixture.style(4, 3).fg);
    try testing.expectEqual(themes.default.tool_running_name, draw_state.fixture.style(6, 1));
    try testing.expectEqual(themes.default.tool_running, draw_state.fixture.style(12, 1));
    try testing.expectEqual(themes.default.tool_done_name, draw_state.fixture.style(6, 2));
    try testing.expectEqual(themes.default.tool_done, draw_state.fixture.style(12, 2));
    try testing.expectEqual(themes.default.tool_failed_name, draw_state.fixture.style(6, 3));
    try testing.expectEqual(themes.default.tool_failed, draw_state.fixture.style(12, 3));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "    \u{2713} read  b.txt"));
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, try draw_state.fixture.row(2, arena), " "), "2 lines"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(4, arena), "      \u{2502} boom"));
}

test "a click on a group's row opens the group, and a click on a call opens only that call" {
    var draw_state: Draw = undefined;
    try draw_state.init(20, 40);
    defer draw_state.deinit();
    const output = "hi\n[exit code 0, elapsed 1.20s]";
    draw_state.tool("bash", "echo hi", .ok, "1.20s", output, false);
    draw_state.tool("bash", "echo hi", .ok, "1.20s", output, false);
    const items = draw_state.transcript.items.items;

    // Nothing was drawn yet, so there is nothing to hit.
    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(testing.allocator);
    try draw_state.view.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);

    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .phase = .at_target,
        .cmds = .empty,
    };
    defer ctx.cmds.deinit(testing.allocator);
    try draw_state.redraw();
    try draw_state.view.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try hits.items[hits.items.len - 1].widget.handleEvent(
        &ctx,
        .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = .release } },
    );
    try testing.expect(items[0].tool.group_open);
    try testing.expect(!items[0].tool.open);

    hits.clearRetainingCapacity();
    try draw_state.redraw();
    try draw_state.view.hitTest(testing.allocator, .{ .row = 1, .col = 4 }, &hits);
    try testing.expect(hits.items.len > 0);
    const target = hits.items[hits.items.len - 1];
    ctx.redraw = false;
    try target.widget.handleEvent(
        &ctx,
        .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = .release } },
    );

    try testing.expect(ctx.redraw);
    try testing.expect(items[0].tool.open);
    try testing.expect(!items[1].tool.open);

    // A press or a right button must not toggle.
    try target.widget.handleEvent(
        &ctx,
        .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = .press } },
    );
    try target.widget.handleEvent(
        &ctx,
        .{ .mouse = .{ .row = 0, .col = 2, .button = .right, .mods = .{}, .type = .release } },
    );
    try testing.expect(items[0].tool.open);
}

test "hitTest after setLook does not walk cleared memo surfaces" {
    var draw_state: Draw = undefined;
    try draw_state.init(20, 40);
    defer draw_state.deinit();
    draw_state.assistant("hello world");
    try draw_state.redraw();
    try testing.expect(draw_state.view.last != null);

    draw_state.view.setLook(draw_state.view.look);
    try testing.expect(draw_state.view.last == null);

    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(testing.allocator);
    try draw_state.view.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
}

test "a drawn item shows its changes in the next frame" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 40);
    defer draw_state.deinit();
    draw_state.tool("bash", "echo hi", .ok, "1.23s", "hi", false);
    draw_state.assistant("po");
    try draw_state.redraw();

    draw_state.transcript.toggleItem(0);
    try draw_state.transcript.items.items[1].assistant.text.appendSlice(testing.allocator, "ng");
    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "    \u{2502} hi "));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(5, arena), "  pong"));

    // A second result for the same call, with text of the same length.
    draw_state.transcript.apply(.{ .tool_result = .{
        .call_id = try testing.allocator.dupe(u8, "call"),
        .is_error = false,
        .summary = try .init(testing.allocator, &.{.{ .text = "4.56s" }}),
        .body = try protocol.ui_content.dupeBody(testing.allocator, &.{.{
            .bundle = .{ .entries = &.{
                .{ .mime = protocol.ui_content.mime_plain, .value = .{ .text = "ho" } },
            } },
        }}),
        .time = 0,
    } });
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "    \u{2502} ho "));
}

test "a collapsed call shows its summary and hides the output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 40);
    defer draw_state.deinit();
    draw_state.tool("bash", "echo hi", .ok, "1.23s", "hi\n[exit code 0, elapsed 1.23s]", false);

    try draw_state.redraw();

    const row = try draw_state.fixture.row(0, arena);
    try testing.expect(std.mem.startsWith(u8, row, "  \u{2713} bash  echo hi"));
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, row, " "), "1.23s"));
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(1, arena), "hi") == null);
}

test "notices are red for errors and yellow when interrupted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.notice(.err, "bad");
    draw_state.notice(.warning, "stop");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  bad"));
    try testing.expectEqual(@as(u8, 1), draw_state.fixture.style(2, 0).fg.index);
    try testing.expectEqual(@as(u8, 3), draw_state.fixture.style(2, 2).fg.index);
}

test "retry notice renders wrapped in warning style and clears when null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 24);
    defer draw_state.deinit();
    draw_state.view.retry_text = "Retrying (1/3) in 4s: HTTP 502: Bad gateway";

    try draw_state.redraw();

    var found_retry = false;
    var found_reason = false;
    var retry_row: u16 = 0;
    for (0..12) |row| {
        const line = try draw_state.fixture.row(@intCast(row), arena);
        if (std.mem.find(u8, line, "Retrying (1/3) in 4s:") != null) {
            found_retry = true;
            retry_row = @intCast(row);
        }
        if (std.mem.find(u8, line, "Bad gateway") != null) found_reason = true;
    }
    try testing.expect(found_retry);
    try testing.expect(found_reason);
    try testing.expectEqual(@as(u8, 3), draw_state.fixture.style(2, retry_row).fg.index);

    draw_state.view.retry_text = null;
    try draw_state.redraw();
    for (0..12) |row| {
        const line = try draw_state.fixture.row(@intCast(row), arena);
        try testing.expect(std.mem.find(u8, line, "Retrying") == null);
    }
}

test "text wraps by display width and wide characters take two cells" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 11);
    defer draw_state.deinit();
    draw_state.assistant("\u{4f60}\u{597d}\u{4e16}\u{754c}\u{4f60}\u{597d}");

    try draw_state.redraw();

    const first = try draw_state.fixture.row(0, arena);
    try testing.expect(std.mem.startsWith(u8, first, "  \u{4f60}"));
    try testing.expectEqual(@as(u8, 2), draw_state.fixture.win.readCell(2, 0).?.char.width);
    // four wide glyphs per eight column row, behind the mark and left of the scrollbar
    const second = try draw_state.fixture.row(1, arena);
    try testing.expect(std.mem.startsWith(u8, second, "  \u{4f60}"));
}

/// `count` cells of `─`.
fn rule(arena: std.mem.Allocator, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |_| try out.appendSlice(arena, "─");
    return out.items;
}

/// The rows of a footer, of plain segments, in `arena`.
fn footerRows(arena: std.mem.Allocator, rows: []const []const []const u8) ![]const []const row_view.Segment {
    const out = try arena.alloc([]const row_view.Segment, rows.len);
    for (rows, out) |row, *made| {
        const segments = try arena.alloc(row_view.Segment, row.len);
        for (row, segments) |text, *segment| segment.* = try arena.dupe(row_view.Span, &.{.{ .text = text }});
        made.* = segments;
    }
    return out;
}

test "a queued prompt shows its first line behind a mark in the gutter, in the queued style" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 40);
    defer draw_state.deinit();
    draw_state.view.queued = &.{ "first\nmore", "second" };

    try draw_state.redraw();

    var line: u16 = 0;
    while (line < 10 and !std.mem.startsWith(u8, try draw_state.fixture.row(line, arena), "\u{21b3} first ")) {
        line += 1;
    }
    try testing.expect(line + 1 < 10);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(line + 1, arena), "\u{21b3} second "));
    try testing.expectEqual(themes.default.queued.fg, draw_state.fixture.style(0, line + 1).fg);
    try testing.expectEqual(themes.default.queued.fg, draw_state.fixture.style(2, line + 1).fg);
}

test "the status rows show borders, the spinner and the footer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 40);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;

    try draw_state.redraw();

    // footer, prompt bottom border, prompt row, prompt top border
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(9, arena), "fake · /tmp"));
    try testing.expectEqualStrings(try rule(arena, 40), try draw_state.fixture.row(8, arena));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(7, arena), "hi"));
    try testing.expectEqualStrings(try rule(arena, 40), try draw_state.fixture.row(6, arena));
    try testing.expectEqual(themes.default.footer.fg, draw_state.fixture.style(0, 9).fg);
    try testing.expectEqual(themes.default.editor_border.fg, draw_state.fixture.style(0, 8).fg);
}

test "prompt borders render segments over a rule with spinner frames" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 40);
    defer draw_state.deinit();
    const working: row_view.Segment = &.{
        .{ .text = " " },
        .{ .text = "*", .spinner_ms = 100 },
        .{ .text = " Working " },
    };
    const hints: row_view.Segment = &.{.{ .text = " esc interrupt ", .style = .{ .role = .hint } }};
    const tight: row_view.Segment = &.{.{ .text = "[x]" }};
    draw_state.view.borders = .{
        try arena.dupe(row_view.Segment, &.{ working, hints }),
        try arena.dupe(row_view.Segment, &.{ &.{}, tight }),
    };

    try draw_state.redraw();
    try testing.expectEqualStrings(
        "─ * Working ──────────── esc interrupt ─",
        try draw_state.fixture.row(6, arena),
    );
    try testing.expectEqual(themes.default.editor_border.fg, draw_state.fixture.style(4, 6).fg);
    try testing.expectEqual(themes.default.role(.hint).fg, draw_state.fixture.style(26, 6).fg);
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ try rule(arena, 36), "[x]─" }),
        try draw_state.fixture.row(8, arena),
    );
}

test "an empty footer takes no rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 40);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;
    draw_state.view.footer_rows = &.{};

    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(9, arena), "────"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(8, arena), "hi"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(7, arena), "────"));
}

test "footer distributes one, two or three segments evenly across a row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 20);
    defer draw_state.deinit();

    draw_state.view.footer_rows = try footerRows(arena, &.{&.{"left"}});
    try draw_state.redraw();
    try testing.expectEqualStrings("left                ", try draw_state.fixture.row(9, arena));

    draw_state.view.footer_rows = try footerRows(arena, &.{&.{ "left", "right" }});
    try draw_state.redraw();
    try testing.expectEqualStrings("left           right", try draw_state.fixture.row(9, arena));

    // An empty segment keeps its place.
    draw_state.view.footer_rows = try footerRows(arena, &.{&.{ "", "right" }});
    try draw_state.redraw();
    try testing.expectEqualStrings("               right", try draw_state.fixture.row(9, arena));
    draw_state.view.footer_rows = try footerRows(arena, &.{&.{ "ab", "cd", "ef" }});
    try draw_state.redraw();
    try testing.expectEqualStrings("ab       cd       ef", try draw_state.fixture.row(9, arena));

    // Room that does not divide goes to the first gaps.
    draw_state.view.footer_rows = try footerRows(arena, &.{&.{ "abc", "cd", "ef" }});
    try draw_state.redraw();
    try testing.expectEqualStrings("abc       cd      ef", try draw_state.fixture.row(9, arena));
}

test "each row of the footer is a row of the screen below the prompt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 30);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;
    draw_state.view.footer_rows = try footerRows(arena, &.{ &.{ "one", "two" }, &.{"second"}, &.{} });

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(5, arena), "hi"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(6, arena), "────"));
    try testing.expectEqualStrings("one                        two", try draw_state.fixture.row(7, arena));
    try testing.expectEqualStrings("second", std.mem.trimEnd(u8, try draw_state.fixture.row(8, arena), " "));
    try testing.expectEqualStrings("", std.mem.trimEnd(u8, try draw_state.fixture.row(9, arena), " "));
}

test "a window too short for every row of the footer keeps the prompt and shows the first row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(5, 20);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;
    draw_state.view.footer_rows = try footerRows(arena, &.{ &.{"one"}, &.{"two"}, &.{"three"}, &.{"four"} });

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(1, arena), "────"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "hi"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(4, arena), "one"));
}

test "footer span uses its role style and segments show only their first line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 20);
    defer draw_state.deinit();
    const segments = try arena.alloc(row_view.Segment, 2);
    segments[0] = &.{.{ .text = "left\nbelow" }};
    segments[1] = &.{ .{ .text = "$1 " }, .{ .text = "95%", .style = .{ .role = .err, .bold = true } } };
    draw_state.view.footer_rows = &.{segments};

    try draw_state.redraw();

    try testing.expectEqualStrings("left          $1 95%", try draw_state.fixture.row(9, arena));
    try testing.expectEqual(themes.default.role(.err).fg, draw_state.fixture.style(19, 9).fg);
    try testing.expect(draw_state.fixture.style(19, 9).bold);
    try testing.expectEqual(themes.default.footer.fg, draw_state.fixture.style(15, 9).fg);
}

test "a footer too narrow for its segments leaves out the last ones and cuts the first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 30);
    defer draw_state.deinit();
    draw_state.view.footer_rows = try footerRows(arena, &.{&.{ "fake · /tmp", "↑12k ↓1.2k", "4.3%/1M" }});

    try draw_state.redraw();
    try testing.expectEqualStrings("fake · /tmp         ↑12k ↓1.2k", try draw_state.fixture.row(9, arena));

    draw_state.view.footer_rows = try footerRows(
        arena,
        &.{&.{ "a model with a long name · /tmp/and/more", "4.3%/1M" }},
    );
    try draw_state.redraw();
    try testing.expectEqualStrings("a model with a long name · /tm", try draw_state.fixture.row(9, arena));
}

test "an expanded tool shows every line of its output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(20, 20);
    defer draw_state.deinit();
    var output: std.ArrayList(u8) = .empty;
    for (0..5) |line| {
        try output.print(arena, "line {d}\n", .{line});
    }
    draw_state.tool("bash", "seq 5", .ok, "0.01s", output.items, true);

    try draw_state.redraw();

    var seen: usize = 0;
    var row: u16 = 0;
    while (row < 20) : (row += 1) {
        const text = try draw_state.fixture.row(row, arena);
        if (std.mem.find(u8, text, "line ") != null) {
            seen += 1;
        }
    }
    try testing.expectEqual(@as(usize, 5), seen);
}

test "an open call shows its expanded call above its output, also while it runs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]transcripts.State{ .running, .ok }) |state| {
        var draw_state: Draw = undefined;
        try draw_state.init(20, 40);
        defer draw_state.deinit();
        draw_state.tool("bash", "Count to two", state, "", "1\n2", true);
        const items = draw_state.transcript.items.items;
        items[items.len - 1].tool.call_expanded = try content.Block.init(testing.allocator, &.{.{ .text = "seq 2" }});

        try draw_state.redraw();

        var rows: std.ArrayList([]const u8) = .empty;
        var row: u16 = 0;
        while (row < 20) : (row += 1) {
            const line = std.mem.trim(u8, try draw_state.fixture.row(row, arena), " ");
            if (line.len > 0) try rows.append(arena, line);
        }
        const all = try std.mem.join(arena, "\n", rows.items);
        const command = std.mem.find(u8, all, "seq 2") orelse return error.TestExpectedCommand;
        const output = std.mem.find(u8, all, "\u{2502} 1") orelse return error.TestExpectedOutput;
        try testing.expect(command < output);
        try testing.expect(std.mem.find(u8, all, "Count to two") != null);
    }
}

test "a notice wraps across lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.notice(.err, "a very long error message that will not fit\nand a second line");

    try draw_state.redraw();

    var rows: std.ArrayList([]const u8) = .empty;
    for (0..6) |r| try rows.append(arena, try draw_state.fixture.row(@intCast(r), arena));
    const all = try std.mem.join(arena, "\n", rows.items);
    try testing.expect(std.mem.find(u8, all, "…") == null);
    try testing.expect(std.mem.find(u8, all, "not fit") != null);
    try testing.expect(std.mem.find(u8, all, "second line") != null);
}

test "the wheel and the page keys move the view and it follows the bottom again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);

    draw_state.view.scrollUp(3);
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  one"));

    draw_state.view.pageDown();
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  three"));
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("four");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  four"));
}

test "a scrollbar at the right shows where the view is once the transcript is taller than it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 20);
    defer draw_state.deinit();
    const thumb = scrollbar_thumb;
    draw_state.assistant("one");
    try draw_state.redraw();
    for (0..draw_state.view.viewport) |row| {
        try testing.expect(!std.mem.eql(u8, thumb, draw_state.fixture.win.readCell(19, @intCast(row)).?.char.grapheme));
    }

    for (0..20) |_| draw_state.assistant("more");
    try draw_state.redraw();
    const rows = draw_state.view.viewport;
    try testing.expectEqualStrings(thumb, draw_state.fixture.win.readCell(19, rows - 1).?.char.grapheme);
    try testing.expect(!std.mem.eql(u8, thumb, draw_state.fixture.win.readCell(19, 0).?.char.grapheme));
    try testing.expectEqual(themes.default.scrollbar.fg, draw_state.fixture.style(19, rows - 1).fg);

    draw_state.view.scrollUp(100);
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  one"));
    try testing.expectEqualStrings(thumb, draw_state.fixture.win.readCell(19, 0).?.char.grapheme);
    try testing.expect(!std.mem.eql(u8, thumb, draw_state.fixture.win.readCell(19, rows - 1).?.char.grapheme));
}

fn thumbRows(draw_state: *Draw) usize {
    var rows: usize = 0;
    for (0..draw_state.view.viewport) |row| {
        if (std.mem.eql(
            u8,
            scrollbar_thumb,
            draw_state.fixture.win.readCell(19, @intCast(row)).?.char.grapheme,
        )) rows += 1;
    }
    return rows;
}

test "the thumb of the scrollbar keeps its height over items of different heights" {
    var draw_state: Draw = undefined;
    try draw_state.init(30, 20);
    defer draw_state.deinit();
    for (0..20) |_| draw_state.assistant("a\nb\nc\nd\ne\nf");
    for (0..20) |_| draw_state.assistant("x");
    try draw_state.redraw();
    const bottom = thumbRows(&draw_state);

    draw_state.view.scrollUp(1000);
    try draw_state.redraw();
    try testing.expect(bottom > 0);
    try testing.expectEqual(bottom, thumbRows(&draw_state));
}

test "a drag over the transcript selects its text in reverse and copies it on release" {
    var draw_state: Draw = undefined;
    try draw_state.init(10, 30);
    defer draw_state.deinit();
    draw_state.assistant("hello world");
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    const root = draw_state.view.widget();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 6, .button = .left, .mods = .{}, .type = .drag } });
    try testing.expect(ctx.redraw);
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(2, 0).reverse and draw_state.fixture.style(6, 0).reverse);
    try testing.expect(!draw_state.fixture.style(0, 0).reverse and !draw_state.fixture.style(7, 0).reverse);

    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 6, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
    try testing.expectEqualStrings("hello", ctx.cmds.items[0].copy_to_clipboard);
    ctx.cmds.clearRetainingCapacity();

    // A click without a drag clears the selection and copies nothing.
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 3, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 3, .button = .left, .mods = .{}, .type = .release } });
    try draw_state.redraw();
    try testing.expect(!draw_state.fixture.style(2, 0).reverse);
    try testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
}

test "the text regions of a drawn transcript come in the order of their rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var draw_state: Draw = undefined;
    try draw_state.init(40, 60);
    defer draw_state.deinit();
    var look = draw_state.view.look;
    look.open_call_rows = 3;
    draw_state.view.setLook(look);
    draw_state.assistant(
        \\| name | value |
        \\|---|---|
        \\| a long cell that wraps over more than one row | b |
        \\
        \\```zig
        \\const x = 1;
        \\```
        \\
        \\- one
        \\- two
        \\
        \\> a quote
    );
    draw_state.tool("bash", "seq 9", .ok, "", "1\n2\n3\n4\n5\n6\n7\n8\n9", true);
    draw_state.transcript.items.items[1].tool.scroll = 5;
    draw_state.assistant("after");
    try draw_state.redraw();

    // Frame.init stops a debug build when the regions come out of order.
    const frame = try selections.Frame.init(arena, &.{.{ .surface = draw_state.view.last.? }});
    try testing.expect(frame.regions.len > 8);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    const root = draw_state.view.widget();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 30, .col = 9, .button = .left, .mods = .{}, .type = .drag } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 30, .col = 9, .button = .left, .mods = .{}, .type = .release } });
    try testing.expect(std.mem.find(u8, ctx.cmds.items[0].copy_to_clipboard, "after") != null);
}

test "a selection in a scrolled tool call stays with its text while the call scrolls" {
    var draw_state: Draw = undefined;
    try draw_state.init(14, 30);
    defer draw_state.deinit();
    var look = draw_state.view.look;
    look.open_call_rows = 3;
    draw_state.view.setLook(look);
    draw_state.tool("bash", "seq 6", .ok, "", "1\n2\n3\n4\n5\n6", true);
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    const root = draw_state.view.widget();
    // The row of the call, the top of the box, then "1", "2" and "3".
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 2, .col = 6, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 3, .col = 6, .button = .left, .mods = .{}, .type = .drag } });
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(6, 2).reverse and draw_state.fixture.style(6, 3).reverse);

    // "1" scrolls out of the box, and "2" moves to its first row.
    draw_state.transcript.items.items[0].tool.scroll = 1;
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(6, 2).reverse);
    try testing.expect(!draw_state.fixture.style(6, 3).reverse);

    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 3, .col = 6, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqualStrings("1\n2", ctx.cmds.items[0].copy_to_clipboard);

    // Dragging past the bottom of a scrolled last item maps through its box rather than raw height.
    draw_state.view.selection = null;
    draw_state.view.last_press = null;
    draw_state.transcript.items.items[0].tool.scroll = 3;
    try draw_state.redraw();
    ctx.cmds.clearRetainingCapacity();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 2, .col = 6, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 7, .col = 6, .button = .left, .mods = .{}, .type = .drag } });
    try draw_state.redraw();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 7, .col = 6, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqualStrings("4\n5\n6", ctx.cmds.items[0].copy_to_clipboard);
}

test "a selection from the call of a box into its result copies both" {
    var draw_state: Draw = undefined;
    try draw_state.init(14, 30);
    defer draw_state.deinit();
    var look = draw_state.view.look;
    look.open_call_rows = 4;
    draw_state.view.setLook(look);
    draw_state.tool("bash", "seq 6", .ok, "", "1\n2\n3\n4\n5\n6", true);
    const tool = &draw_state.transcript.items.items[0].tool;
    tool.call_expanded = try .init(testing.allocator, &.{.{ .text = "cd src\nseq 6" }});
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    const root = draw_state.view.widget();
    // The row of the call, the top of the box, "cd src", "seq 6", the line
    // between the parts, then "1" and "2".
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 2, .col = 6, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 6, .col = 6, .button = .left, .mods = .{}, .type = .drag } });
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(6, 2).reverse and draw_state.fixture.style(6, 6).reverse);
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 6, .col = 6, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqualStrings("cd src\nseq 6\n1\n2", ctx.cmds.items[0].copy_to_clipboard);
}

test "selection tracks text across scrolling and copies off-screen rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 30);
    defer draw_state.deinit();
    for (0..12) |index| draw_state.assistant(try arena.print("line {d}", .{index}));
    draw_state.view.scrollUp(100);
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  line 0"));

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    const root = draw_state.view.widget();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 7, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 8, .button = .left, .mods = .{}, .type = .drag } });
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(7, 0).reverse);

    // The selected text moves up with the view and still shows in reverse.
    draw_state.view.scrollDown(2);
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  line 1"));
    try testing.expect(!draw_state.fixture.style(7, 0).reverse);

    draw_state.view.scrollDown(100);
    try draw_state.redraw();
    const last: i16 = @intCast(draw_state.view.viewport - 1);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(@intCast(last), arena), "  line 11"));
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = last, .col = 4, .button = .left, .mods = .{}, .type = .drag } });
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(2, 0).reverse);
    try root.captureEvent(
        &ctx,
        .{ .mouse = .{ .row = last, .col = 4, .button = .left, .mods = .{}, .type = .release } },
    );
    try testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
    try testing.expectEqualStrings(
        "0\n\nline 1\n\nline 2\n\nline 3\n\nline 4\n\nline 5\n\nline 6\n\nline 7\n\nline 8\n\nline 9\n\nline 10\n\nlin",
        ctx.cmds.items[0].copy_to_clipboard,
    );

    // New output does not move the view while a selection exists.
    const top_before = try draw_state.fixture.row(0, arena);
    draw_state.assistant("line 12");
    try draw_state.redraw();
    try testing.expectEqualStrings(top_before, try draw_state.fixture.row(0, arena));
    try testing.expect(!draw_state.view.follow);
    try testing.expect(draw_state.view.pill != null);
}

test "double click copies word while triple click copies paragraph" {
    var draw_state: Draw = undefined;
    try draw_state.init(8, 30);
    defer draw_state.deinit();
    draw_state.assistant("alpha beta gamma");
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    const root = draw_state.view.widget();
    const press: vaxis.Mouse = .{ .row = 0, .col = 9, .button = .left, .mods = .{}, .type = .press };
    var release = press;
    release.type = .release;
    for (0..2) |_| {
        try root.captureEvent(&ctx, .{ .mouse = press });
        try root.captureEvent(&ctx, .{ .mouse = release });
    }
    try testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
    try testing.expectEqualStrings("beta", ctx.cmds.items[0].copy_to_clipboard);
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(8, 0).reverse);
    try testing.expect(!draw_state.fixture.style(12, 0).reverse);

    try root.captureEvent(&ctx, .{ .mouse = press });
    try root.captureEvent(&ctx, .{ .mouse = release });
    try testing.expectEqual(@as(usize, 2), ctx.cmds.items.len);
    try testing.expectEqualStrings("alpha beta gamma", ctx.cmds.items[1].copy_to_clipboard);

    try root.captureEvent(&ctx, .{ .mouse = press });
    try root.captureEvent(&ctx, .{ .mouse = release });
    try testing.expectEqual(@as(usize, 3), ctx.cmds.items.len);
    try testing.expectEqualStrings("alpha beta gamma", ctx.cmds.items[2].copy_to_clipboard);
}

test "submitting jumps to the newest output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();
    draw_state.view.scrollUp(3);
    try draw_state.redraw();

    draw_state.view.toBottom();
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  three"));
}

test "the view follows a reply taller than the viewport" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    // Two spaces end a line in Markdown.
    draw_state.assistant("a  \nb  \nc  \nd  \ne  \nf");

    try draw_state.redraw();

    // The bottom rows of the tall item are visible and the view keeps following.
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  f"));
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("last");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  last"));

    var tall: std.ArrayList(u8) = .empty;
    for (0..20_000) |_| try tall.appendSlice(arena, "a  \n");
    try tall.appendSlice(arena, "end");
    draw_state.assistant(tall.items);
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  end"));
}

test "a scrolled up view keeps its rows and follows again at the bottom" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();

    draw_state.view.scrollUp(2);
    try draw_state.redraw();
    try testing.expect(!draw_state.view.follow);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  one"));

    draw_state.assistant("four");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  one"));

    draw_state.view.scrollDown(4);
    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("five");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "  five"));
}

test "not-tailing pill appears when scrolled up, highlights on new output, and clears at bottom" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 36);
    defer draw_state.deinit();
    for (&[_][]const u8{ "one", "two", "three", "four", "five", "six" }) |msg| draw_state.assistant(msg);

    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);
    try testing.expectEqual(@as(?View.PillRect, null), draw_state.view.pill);

    draw_state.view.scrollUp(3);
    try draw_state.redraw();
    try testing.expect(!draw_state.view.follow);
    const paused_rect = draw_state.view.pill orelse return error.TestUnexpectedResult;
    try testing.expectEqual((35 - paused_rect.width) / 2, paused_rect.col);
    const paused_row = try draw_state.fixture.row(paused_rect.row, arena);
    try testing.expect(std.mem.find(u8, paused_row, "\u{2193} Jump to bottom") != null);
    const paused_style = draw_state.fixture.style(paused_rect.col, paused_rect.row);
    try testing.expect(paused_style.reverse);
    try testing.expectEqual(vaxis.Color.default, paused_style.fg);

    draw_state.assistant("seven");
    draw_state.view.noteOutput();
    try draw_state.redraw();
    const unseen_rect = draw_state.view.pill orelse return error.TestUnexpectedResult;
    try testing.expectEqual((35 - unseen_rect.width) / 2, unseen_rect.col);
    const unseen_row = try draw_state.fixture.row(unseen_rect.row, arena);
    try testing.expect(std.mem.find(u8, unseen_row, "\u{2193} New output") != null);
    const unseen_style = draw_state.fixture.style(unseen_rect.col, unseen_rect.row);
    try testing.expect(unseen_style.reverse);
    try testing.expect(unseen_style.bold);
    try testing.expectEqual(vaxis.Color.default, unseen_style.fg);

    draw_state.view.toBottom();
    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);
    try testing.expect(!draw_state.view.unseen_below);
    try testing.expectEqual(@as(?View.PillRect, null), draw_state.view.pill);

    // Selecting text while already at the bottom pauses tailing without showing the pill until new output arrives.
    draw_state.view.selection = .{
        .anchor = .{ .item = 0, .row = 0, .col = 0 },
        .head = .{ .item = 0, .row = 0, .col = 3 },
    };
    try draw_state.redraw();
    try testing.expect(!draw_state.view.follow);
    try testing.expectEqual(@as(?View.PillRect, null), draw_state.view.pill);

    draw_state.assistant("eight");
    draw_state.view.noteOutput();
    try draw_state.redraw();
    const after_select = draw_state.view.pill orelse return error.TestUnexpectedResult;
    const after_row = try draw_state.fixture.row(after_select.row, arena);
    try testing.expect(std.mem.find(u8, after_row, "\u{2193} New output") != null);
}

test "a twenty line prompt draws eight rows and keeps the transcript height" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(20, 20);
    defer draw_state.deinit();
    for (0..20) |line| {
        try draw_state.editor.insert("l");
        try draw_state.editor.insert(try arena.print("{d}", .{line}));
        if (line < 19) {
            try draw_state.editor.newline();
        }
    }

    try draw_state.redraw();

    // footer 19, bottom border 18, eight prompt rows 10-17, top border 9, padding 8, transcript 0-7
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(19, arena), "fake · /tmp"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(18, arena), "────"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(17, arena), "l19"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(10, arena), "l12"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(9, arena), "────"));
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(8, arena), "─") == null);
}

test "the prompt wraps by the width method of the screen" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 8);
    defer draw_state.deinit();
    draw_state.fixture.screen.width_method = .unicode;
    try draw_state.editor.insert("❤️👩‍🚀👩‍🚀a");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(6, arena), "────"));
    try testing.expectEqualStrings("a", draw_state.fixture.screen.readCell(6, 7).?.char.grapheme);
}

test "dialogs draw on a narrow screen" {
    var draw_state: Draw = undefined;
    try draw_state.init(12, 3);
    defer draw_state.deinit();
    var set: dialog_view.Dialogs = .init(testing.allocator);
    defer set.deinit();
    draw_state.view.dialogs = &set;
    const block: content.Block = try .init(testing.allocator, &.{.{ .text = "Really go on?" }});
    defer block.deinit(testing.allocator);
    const shown = [_]dialogs_ui.Dialog{
        .{ .id = 1, .questions = &.{.{ .text = block, .options = &.{ .{ .label = "Yes" }, .{ .label = "No" } } }} },
        .{ .id = 2, .questions = &.{.{ .header = "A long title", .options = &.{.{ .label = "x", .detail = "y" }} }} },
        .{ .id = 3, .questions = &.{.{ .options = &.{.{ .label = "", .input = .{ .placeholder = "type" } }} }} },
        .{ .id = 4, .questions = &.{
            .{ .header = "One", .text = block, .options = &.{.{ .label = "x" }}, .multiple = true },
            .{ .header = "Two", .options = &.{.{ .label = "Other", .input = .{} }} },
        } },
    };
    for (shown) |dialog| try set.show(try dialog.dupe(testing.allocator), .core);
    try draw_state.redraw();
}

test "a screen with more than 65535 cells draws" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(220, 300);
    defer draw_state.deinit();
    draw_state.assistant("hello");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "  hello"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(219, arena), "fake · /tmp"));
}

test "rows that the prompt gives back to the transcript are blank" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 20);
    defer draw_state.deinit();
    try draw_state.editor.insert("a");
    try draw_state.editor.newline();
    try draw_state.editor.insert("b");
    try draw_state.editor.newline();
    try draw_state.editor.insert("c");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(5, arena), "a"));

    draw_state.editor.clear();
    try draw_state.redraw();

    // prompt rows 5-7 shrink to row 7, so row 4 is a transcript row again and row 5 is the padding
    const blank: [20]u8 = @splat(' ');
    for ([_]u16{ 4, 5 }) |line| {
        try testing.expectEqualStrings(&blank, try draw_state.fixture.row(line, arena));
    }
}

test "the prompt draws the visible rows and places the cursor" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var editor = editors.Editor.init(testing.allocator);
    defer editor.deinit();
    for (0..20) |line| {
        try editor.insert("l");
        try editor.insert(try arena.print("{d}", .{line}));
        if (line < 19) {
            try editor.newline();
        }
    }

    const width: u16 = 20;
    const rows = try editor.height(arena, width);
    try testing.expectEqual(@as(usize, 8), rows);

    const prompt: Prompt = .{ .editor = &editor, .rows = @intCast(rows) };
    const surface = try prompt.widget().draw(.{
        .arena = arena,
        .min = .{ .width = width, .height = @intCast(rows) },
        .max = .{ .width = width, .height = @intCast(rows) },
        .cell_size = .{},
    });

    try testing.expectEqual(@as(u16, width), surface.size.width);
    try testing.expectEqual(@as(u16, 8), surface.size.height);
    try testing.expectEqualStrings("l", surface.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("2", surface.readCell(2, 0).char.grapheme);
    try testing.expectEqualStrings("9", surface.readCell(2, 7).char.grapheme);
    try testing.expectEqual(@as(u16, 7), surface.cursor.?.row);
    try testing.expectEqual(@as(u16, 3), surface.cursor.?.col);
    try testing.expectEqual(vaxis.Cell.CursorShape.beam_blink, surface.cursor.?.shape);

    const block: Prompt = .{ .editor = &editor, .rows = @intCast(rows), .cursor = .block };
    const blocked = try block.widget().draw(.{
        .arena = arena,
        .min = .{ .width = width, .height = @intCast(rows) },
        .max = .{ .width = width, .height = @intCast(rows) },
        .cell_size = .{},
    });
    try testing.expectEqual(vaxis.Cell.CursorShape.block, blocked.cursor.?.shape);
}

test "a row that fills the width at the end of the text moves the cursor to a new row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var editor = editors.Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.insert("abcd");

    const width: u16 = 4;
    try testing.expectEqual(@as(usize, 2), try editor.height(arena, width));
    const prompt: Prompt = .{ .editor = &editor, .rows = 2 };
    const surface = try prompt.widget().draw(.{
        .arena = arena,
        .min = .{ .width = width, .height = 2 },
        .max = .{ .width = width, .height = 2 },
        .cell_size = .{},
    });

    try testing.expectEqualStrings("d", surface.readCell(3, 0).char.grapheme);
    try testing.expectEqual(@as(u16, 1), surface.cursor.?.row);
    try testing.expectEqual(@as(u16, 0), surface.cursor.?.col);
}

test "toggleFocused toggles a multi-line event and ignores a single-line event" {
    var draw_state: Draw = undefined;
    try draw_state.init(10, 40);
    defer draw_state.deinit();

    draw_state.transcript.apply(.{ .event = .{
        .source = try testing.allocator.dupe(u8, "bash"),
        .text = try testing.allocator.dupe(u8, "job 1 ended"),
    } });
    draw_state.transcript.apply(.{ .event = .{
        .source = try testing.allocator.dupe(u8, "read"),
        .text = try testing.allocator.dupe(u8, "job 2 completed\n\nbody line"),
    } });
    try draw_state.redraw();

    draw_state.view.focus = .{ .index = 0 };
    try testing.expect(!draw_state.view.toggleFocused(&draw_state.transcript));
    try testing.expect(!draw_state.transcript.items.items[0].event.open);

    draw_state.view.focus = .{ .index = 1 };
    try testing.expect(draw_state.view.toggleFocused(&draw_state.transcript));
    try testing.expect(draw_state.transcript.items.items[1].event.open);
    try testing.expect(draw_state.view.toggleFocused(&draw_state.transcript));
    try testing.expect(!draw_state.transcript.items.items[1].event.open);
}

test "job rows sit above the editor with one empty row of padding and queued prompts have one row above" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(14, 40);
    defer draw_state.deinit();
    draw_state.assistant("hello");
    draw_state.view.job_rows = try footerRows(arena, &.{&.{ "#1  bash  build", "5s" }});
    draw_state.view.queued = &.{"queued follow up"};

    try draw_state.redraw();

    var job_row: ?u16 = null;
    var border_row: ?u16 = null;
    var queued_row: ?u16 = null;
    for (0..14) |idx| {
        const y: u16 = @intCast(idx);
        const line = std.mem.trim(u8, try draw_state.fixture.row(y, arena), " ");
        if (std.mem.find(u8, line, "#1  bash  build") != null) job_row = y;
        if (std.mem.find(u8, line, "queued follow up") != null) queued_row = y;
        if (border_row == null and std.mem.startsWith(u8, line, "───")) border_row = y;
    }
    try testing.expect(job_row != null and border_row != null and queued_row != null);
    // One blank row separates job rows from the editor top border.
    try testing.expectEqual(job_row.? + 2, border_row.?);
    try testing.expectEqualStrings("", std.mem.trim(u8, try draw_state.fixture.row(job_row.? + 1, arena), " "));
    // Job rows render with the terminal's normal foreground rather than dimmed footer styling.
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(0, job_row.?).fg);
    // One blank row sits above queued prompts.
    try testing.expectEqualStrings("", std.mem.trim(u8, try draw_state.fixture.row(queued_row.? - 1, arena), " "));
}

test "custom theme applies canvas bg/fg and colors chrome, transcript, selection, and dialogs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 40);
    defer draw_state.deinit();

    var problem: []const u8 = "";
    const parsed = try tui_options.read(
        arena,
        "{\"theme\":{\"roles\":{\"normal\":{\"fg\":\"#d8dee9\",\"bg\":\"#2e3440\"}," ++
            "\"muted\":\"#4c566a\",\"accent\":\"#88c0d0\",\"error\":\"#bf616a\"}," ++
            "\"ui\":{\"editor_border\":\"#5e81ac\",\"footer\":\"#81a1c1\"," ++
            "\"selection\":{\"bg\":\"#434c5e\"}}}}",
        &problem,
    );
    draw_state.view.setLook(.of(parsed));
    draw_state.assistant("hello world");
    draw_state.transcript.apply(.{ .notice = .{ .kind = .err, .text = try testing.allocator.dupe(u8, "boom") } });
    draw_state.view.footer_rows = try footerRows(arena, &.{&.{"foot"}});
    draw_state.view.selection = .{
        .anchor = .{ .item = 0, .row = 0, .col = 0 },
        .head = .{ .item = 0, .row = 0, .col = 4 },
    };
    try draw_state.redraw();

    const bg: vaxis.Color = .{ .rgb = .{ 0x2e, 0x34, 0x40 } };
    const fg: vaxis.Color = .{ .rgb = .{ 0xd8, 0xde, 0xe9 } };
    const border: vaxis.Color = .{ .rgb = .{ 0x5e, 0x81, 0xac } };
    const footer: vaxis.Color = .{ .rgb = .{ 0x81, 0xa1, 0xc1 } };
    const err_fg: vaxis.Color = .{ .rgb = .{ 0xbf, 0x61, 0x6a } };
    const sel_bg: vaxis.Color = .{ .rgb = .{ 0x43, 0x4c, 0x5e } };

    // Canvas background and foreground apply to empty cells and plain text.
    try testing.expectEqual(bg, draw_state.fixture.style(0, 5).bg);
    try testing.expectEqual(fg, draw_state.fixture.style(8, 0).fg);
    try testing.expectEqual(bg, draw_state.fixture.style(8, 0).bg);
    // Selection applies custom bg without forcing reverse video.
    try testing.expectEqual(sel_bg, draw_state.fixture.style(2, 0).bg);
    try testing.expect(!draw_state.fixture.style(2, 0).reverse);
    // Notice, editor border, and footer use the active theme, not themes.default.
    try testing.expectEqual(err_fg, draw_state.fixture.style(2, 2).fg);
    try testing.expectEqual(border, draw_state.fixture.style(0, 8).fg);
    try testing.expectEqual(footer, draw_state.fixture.style(0, 11).fg);
}

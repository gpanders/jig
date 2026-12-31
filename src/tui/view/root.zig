//! The root widget: transcript viewport, prompt, the borders of the prompt and
//! the footer. Also owns the scroll and spinner state that outlives a frame.

const std = @import("std");
const builtin = @import("builtin");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const attachments = @import("../../protocol/attachments.zig");
const content = @import("../../protocol/content.zig");
const protocol = @import("../../protocol/protocol.zig");
const clipboard = @import("../clipboard.zig");
const editors = @import("../editor.zig");
const folding = @import("../folds.zig");
const tui_icons = @import("../icons.zig");
const images = @import("../images.zig");
const tui_options = @import("../options.zig");
const Look = tui_options.Look;
const transcripts = @import("../transcript.zig");
const view_body = @import("body.zig");
const ScrollBox = @import("box.zig").ScrollBox;
const dialog_view = @import("dialog.zig");
const gutters = @import("gutter.zig");
const Info = @import("Info.zig");
const keycaps = @import("keycaps.zig");
const Memo = @import("Memo.zig");
const mouse_view = @import("mouse.zig");
const row_view = @import("row.zig");
const Screen = @import("Screen.zig");
const view_sections = @import("sections.zig");
const selections = @import("selection.zig");
const Fixture = @import("testing.zig").Fixture;
const view_text = @import("text.zig");
const themes = @import("theme.zig");
const transcript_view = @import("transcript.zig");

/// The prompt text area: the wrapped editor rows that fit between the prompt
/// borders, with the cursor placed on its row.
const Prompt = struct {
    editor: *editors.Editor,
    rows: u16,
    cursor: vaxis.Cell.CursorShape = .beam_blink,
    theme: *const themes.Theme = &themes.default,

    pub fn widget(self: *const Prompt) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
            .mouse_shape = .text,
        };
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
            const row_start = rows[index].start;
            const line = text[row_start..rows[index].end];
            var col: u16 = 0;
            var byte_offset = row_start;
            var iter = ctx.graphemeIterator(line);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(line);
                const glyph_width: u8 = @intCast(ctx.stringWidth(bytes));
                const style: vaxis.Style = if (self.editor.annotationAt(byte_offset)) |ann|
                    if (ann.available)
                        themes.merge(self.theme.reference, .{ .ul_style = .single })
                    else
                        self.theme.reference_unavailable
                else
                    .{};
                surface.writeCell(col, row, .{
                    .char = .{ .grapheme = bytes, .width = glyph_width },
                    .style = style,
                });
                col += glyph_width;
                byte_offset += bytes.len;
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

const compaction_mark = "\u{2500}";
const search_mark = "\u{2501}";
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
    surface: vxfw.Surface,
    index: usize,
    row: i32,
    col: i32,
    height: i32,
    width: u16,
    boxes: []const Box = &.{},

    fn wholeRow(self: Shown, local: i32, col: u16) struct { i32, u16 } {
        var offset: i32 = 0;
        for (self.boxes) |box| {
            if (local <= box.top + box.rows + 1) {
                const row, const column = box.wholeRow(local, col);
                return .{ row + offset, column };
            }
            offset += @intCast(box.max);
        }
        return .{ local + offset, col };
    }

    fn shownRow(self: Shown, whole: i32, col: u16) struct { i32, u16 } {
        var local = whole;
        for (self.boxes) |box| {
            if (local <= box.top + box.rows + 1 + @as(i32, @intCast(box.max))) {
                return box.shownRow(local, col);
            }
            local -= @intCast(box.max);
        }
        return .{ local, col };
    }
};

/// A section of an item's body and its row on the screen.
const Held = struct {
    index: usize,
    key: folding.Key,
    kind: view_body.Section.Kind,
    row: i32,
};

/// Position and visible rows of a tool or attachment box within an item.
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
        var boxes: std.ArrayList(Box) = .empty;
        if (index < items.len) switch (items[index]) {
            .tool => |tool| if (tool.open) try collectBoxes(arena, surface, 0, &boxes),
            .user => |user| if (user.attachments.len > 0) try collectBoxes(arena, surface, 0, &boxes),
            else => {},
        };
        try out.append(arena, .{
            .surface = surface,
            .index = index,
            .row = row,
            .col = col,
            .height = surface.size.height,
            .width = surface.size.width,
            .boxes = boxes.items,
        });
        return;
    }
    for (surface.children) |child| {
        try collectShown(arena, child.surface, row + child.origin.row, col + child.origin.col, transcript, out);
    }
}

fn collectBoxes(arena: std.mem.Allocator, surface: vxfw.Surface, row: i32, boxes: *std.ArrayList(Box)) !void {
    if (ScrollBox.from(surface.widget)) |box| {
        if (box.max > 0) try boxes.append(arena, .{
            .top = row + box.start - 1,
            .scroll = @min(box.scroll, box.max),
            .max = box.max,
            .rows = box.visible,
        });
        return;
    }
    for (surface.children) |child| try collectBoxes(arena, child.surface, row + child.origin.row, boxes);
}

/// Maps a screen coordinate to a transcript position, clamping above to the
/// start of the first item and below to the end of the last.
fn spotAt(shown: []const Shown, point: selections.Point) ?Spot {
    if (shown.len == 0) return null;
    if (point.row < shown[0].row) return .{ .item = shown[0].index, .row = 0, .col = 0 };
    for (shown) |item| {
        if (point.row >= item.row + item.height) continue;
        const local = point.row - item.row;
        const row, const col = item.wholeRow(local, point.col);
        return .{ .item = item.index, .row = row, .col = col };
    }
    const last = shown[shown.len - 1];
    const row, const col = last.wholeRow(last.height - 1, std.math.maxInt(u16));
    return .{ .item = last.index, .row = row, .col = col };
}

/// Where a place in the transcript is on the screen. A place in an item that
/// was not drawn is above or below every item that was.
fn pointOf(shown: []const Shown, spot: Spot) ?selections.Point {
    if (shown.len == 0) return null;
    for (shown) |item| {
        if (item.index != spot.item) continue;
        const row, const col = item.shownRow(spot.row, spot.col);
        return .{ .row = item.row + row, .col = col };
    }
    if (spot.item < shown[0].index) return .{ .row = shown[0].row - 1, .col = 0 };
    const last = shown[shown.len - 1];
    return .{ .row = last.row + last.height, .col = std.math.maxInt(u16) };
}

pub const View = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    layout_arena: std.heap.ArenaAllocator,
    layout_cache: LayoutCache = .{},
    /// Transcript scroll view paired with its scrollbar.
    bars: vxfw.ScrollBars = .{
        .scroll_view = .{
            .children = .{ .slice = &.{} },
            .wheel_scroll = mouse_view.wheel_scroll,
        },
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
    /// Whether this view's pane currently holds keyboard focus.
    pane_focused: bool = true,
    /// The `Icons.generation` that the memoized surfaces match, or null without icons.
    icons_generation: ?u32 = null,
    /// The cell size of the last frame, which sets the height of pictures.
    cell_size: @FieldType(vxfw.DrawContext, "cell_size") = .{},
    look: Look = .default,
    row_cache: vxfw.ScrollView.RowCache,
    /// Each item's layout as of the last frame, to find items whose rows may differ.
    item_layouts: std.ArrayList(ItemLayout) = .empty,
    /// The scrollbar's marks, one for each compaction.
    compaction_marks: std.ArrayList(vxfw.ScrollBars.Mark) = .empty,
    /// When true, `search_marks` replaces `compaction_marks` on the scrollbar.
    search_marks_active: bool = false,
    /// Scrollbar marks for the active transcript search.
    search_marks: std.ArrayList(vxfw.ScrollBars.Mark) = .empty,
    /// Search hit index corresponding to each entry in `search_marks`.
    search_mark_hits: std.ArrayList(usize) = .empty,
    /// Search hit index clicked on the scrollbar, consumed by the TUI after mouse routing.
    clicked_search_hit: ?usize = null,
    /// The scroll position after the last draw.
    drawn_place: Place = .{},
    /// The settings that the cached rows match.
    rows_match: RowsMatch = .{},
    /// The transcript generation that the cached rows match.
    rows_generation: u64 = 0,
    /// The gaps to load, as of the last `prepare`.
    gaps: []const GapSpot = &.{},
    prompt: Prompt,
    /// True while the view follows new output, i.e. while it sits at the bottom.
    follow: bool = true,
    /// True when new transcript output arrived while not following the bottom.
    unseen_below: bool = false,
    /// The direction of a jump to a prompt that waits for a gap to load.
    seeking_prompt: ?Direction = null,
    seeking_place: ?Place = null,
    /// Bounds of the overlaid not-tailing pill from the last frame, if shown.
    pill: ?PillRect = null,
    /// A toast that shows as a pill over the transcript.
    toast: ?Toast = null,
    /// The toast's pill from the last draw, placed in the view. The screen
    /// draws it above overlays. Valid until the next frame resets the arena.
    toast_pill: ?vxfw.SubSurface = null,
    /// Whether prompts, replies and calls show their time.
    timestamps: bool = false,
    /// Transcript rows drawn last frame; a page is one viewport.
    viewport: u16 = 1,
    /// The surface drawn last frame, for hit testing. Valid until the next
    /// frame resets the arena.
    last: ?vxfw.Surface = null,
    last_memo_generation: u64 = 0,
    last_transcript: ?*const transcripts.Transcript = null,
    last_transcript_generation: u64 = 0,
    /// Where the left button went down in the transcript, until it goes up.
    pressed: ?Spot = null,
    /// The text the mouse selected, which shows until the next click. It
    /// stays with its text while the view scrolls.
    selection: ?struct { anchor: Spot, head: Spot } = null,
    /// Per-view focused transcript row (for keyboard navigation in transcript mode).
    focus: ?transcript_view.Focus = null,
    /// The press that went down cleared a selection.
    dismissed: bool = false,
    /// The item pressed while ctrl or alt was held, toggled on release if no drag occurs.
    fold_press: ?Spot = null,
    /// The last press of the left button, which a quick press at the same
    /// place counts on from.
    last_press: ?struct { at_ms: i64, row: i16, col: i16, count: u2 } = null,
    queued: []const transcripts.Queued = &.{},
    queued_hints: []const QueuedHint = &.{},
    queued_hint_click: ?[]const u8 = null,
    queued_hint_hover: ?usize = null,
    retry_text: ?[]const u8 = null,
    job_rows: []const JobRow = &.{},
    job_click: ?JobClick = null,
    job_hover: ?JobHover = null,
    /// A modal dialog or the next-key popup covers the pane.
    overlaid: bool = false,
    /// A docked core dialog replaces the editor area at the bottom of the screen.
    hide_editor: bool = false,
    /// The section to keep on its row in the next frame.
    held: ?Held = null,
    /// The row above the jobs rows, where the next-key popup ends.
    hints_bottom: u16 = 0,
    /// The top border row of the prompt editor in view coordinates.
    prompt_top_row: u16 = 0,
    /// The segments of the top and the bottom border of the prompt.
    borders: [2][]const row_view.Segment = .{ &.{}, &.{} },
    /// The style of the prompt's borders. Null for the theme's own.
    border_style: ?vaxis.Style = null,
    /// The place of each visible item in the last frame.
    item_rows: []const ItemRows = &.{},

    pub const JobAction = enum { open, stop };

    pub const QueuedHint = struct {
        name: []const u8,
        label: []const u8,
        key: []const u8 = "",
    };

    pub const JobRow = struct {
        segments: []const row_view.Segment,
        kind: Kind = .none,

        pub const Kind = union(enum) {
            none,
            toggle,
            job: struct {
                id: []const u8,
                openable: bool = false,
                stoppable: bool = false,
            },
        };
    };

    pub const JobClick = union(enum) {
        toggle,
        open: []const u8,
        stop: []const u8,
    };

    pub const JobHover = struct {
        row: u16,
        action: JobAction,

        pub fn eql(self: JobHover, other: JobHover) bool {
            return self.row == other.row and self.action == other.action;
        }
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
    };

    /// What an item's rows depend on beyond the item itself.
    const ItemLayout = struct {
        depth: u8 = 0,
        hidden: bool = false,
        separator: bool = false,
        divider: bool = false,
        group_open: bool = false,
        children: u32 = 0,
        group_len: usize = 0,
    };

    const RowsMatch = struct {
        transcript: ?*const transcripts.Transcript = null,
        timestamps: bool = false,
        whole: bool = false,
        open_call_rows: u16 = 0,
        divider_ms: i64 = 0,
        icons_generation: ?u32 = null,
        conversions_generation: ?u32 = null,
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
            .row_cache = .{ .gpa = gpa, .mode = .eager },
            .prompt = .{ .editor = undefined, .rows = 1 },
        };
    }

    /// Drops the cached surface from the last frame.
    pub fn dropFrame(self: *View) void {
        self.last = null;
        self.last_transcript = null;
    }

    /// The last drawn surface, or null when its memo or transcript changed since drawing.
    pub fn lastSurface(self: *const View) ?vxfw.Surface {
        const surface = self.last orelse return null;
        if (self.memo.generation != self.last_memo_generation) return null;
        if (self.last_transcript) |transcript| {
            if (transcript.structure_generation != self.last_transcript_generation) return null;
        }
        return surface;
    }

    /// Drops cached transcript layout and Markdown memo entries so the next draw re-renders.
    pub fn clearMemo(self: *View) void {
        self.dropFrame();
        self.layout_cache.transcript = null;
        self.memo.clear();
    }

    /// Draws what follows with `look`.
    pub fn setLook(self: *View, look: Look) void {
        self.look = look;
        self.theme = look.theme;
        self.prompt.theme = &self.theme;
        self.bars.vertical_scrollbar_thumb.style = self.theme.scrollbar;
        self.bars.vertical_scrollbar_hover_thumb.style = self.theme.scrollbar;
        self.bars.vertical_scrollbar_drag_thumb.style = self.theme.scrollbar_drag;
        self.dropFrame();
        self.layout_cache.transcript = null;
        self.memo.clear();
        self.unselect();
    }

    pub fn deinit(self: *View) void {
        self.memo.deinit();
        self.checkRows();
        self.item_layouts.deinit(self.row_cache.gpa);
        self.compaction_marks.deinit(self.row_cache.gpa);
        self.search_marks.deinit(self.row_cache.gpa);
        self.search_mark_hits.deinit(self.row_cache.gpa);
        self.row_cache.deinit();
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
        const width = if (self.lastSurface()) |surface| surface.size.width else 0;
        return .{ .rows = self.viewport, .cols = width -| 1 };
    }

    /// Press starts a selection, drag extends it and release copies the selected
    /// text. Child widgets receive only click releases so drags never trigger
    /// clicks.
    fn select(self: *View, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) !void {
        if (mouse.button != .left) return;
        if (self.pressed == null and self.fold_press == null and !self.dismissed and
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
        const shown = try shownItems(arena, self.lastSurface() orelse return, self.builder.transcript);
        switch (mouse.type) {
            .press => {
                const inside = mouse.row >= 0 and mouse.row < area.rows and mouse.col >= 0 and mouse.col < area.cols;
                const mod_fold = inside and (mouse.mods.ctrl or mouse.mods.alt);
                if (!mod_fold and inside and try self.selectClicked(arena, shown, point, self.countPress(mouse))) {
                    self.dismissed = false;
                    self.pressed = null;
                    self.fold_press = null;
                    return ctx.consumeAndRedraw();
                }
                self.dismissed = self.selection != null;
                if (self.dismissed) {
                    self.selection = null;
                    ctx.redraw = true;
                }
                const spot = if (inside) spotAt(shown, point) else null;
                self.pressed = spot;
                self.fold_press = if (mod_fold) spot else null;
            },
            .drag => {
                self.fold_press = null;
                self.last_press = null;
                const anchor = self.pressed orelse return;
                self.selection = .{ .anchor = anchor, .head = spotAt(shown, point) orelse return };
                // The text under the selection stays where it is.
                self.follow = false;
                ctx.consumeAndRedraw();
            },
            .release => {
                const fold_spot = self.fold_press;
                self.fold_press = null;
                self.pressed = null;
                // A click that clears a selection does nothing else.
                if (self.dismissed) {
                    self.dismissed = false;
                    if (fold_spot) |spot| if (self.fold(spot)) return ctx.consumeAndRedraw();
                    return ctx.consumeEvent();
                }
                if (self.selection == null) {
                    if (fold_spot) |spot| if (self.fold(spot)) return ctx.consumeAndRedraw();
                    return;
                }
                const selection = self.selection orelse return;
                if (shown.len == 0) return ctx.consumeEvent();
                const copied = try self.copy(
                    arena,
                    shown[0].width,
                    shown[0].col,
                    selection.anchor,
                    selection.head,
                    .source,
                );
                if (copied.text.len > 0) try ctx.copyItems(try clipboard.items(arena, copied));
                ctx.consumeEvent();
            },
            else => {},
        }
    }

    /// Opens or closes the item at `spot`. The row of a group opens or closes
    /// the group. Returns whether the item toggled.
    fn fold(self: *View, spot: Spot) bool {
        const transcript = self.builder.transcript;
        const index = spot.item;
        if (index >= transcript.items.items.len) return false;
        if (self.builder.placeOf(index).group) |group| {
            const summary = spot.row <= @intFromBool(self.builder.separates(index));
            if (summary or !group.open) {
                transcript.toggleGroup(index);
                return true;
            }
        }
        const item = &transcript.items.items[index];
        if (item.* == .user and item.user.attachments.len == 0) return false;
        if (transcript_view.openState(item) == null) return false;
        transcript.toggleItem(index);
        return true;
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
        const frame: selections.Frame = try .init(arena, &.{.{ .surface = self.lastSurface() orelse return false }});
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
        const column = firstShownColumn(self.lastSurface() orelse return null, 0) orelse return null;
        const copied = try self.copy(
            self.arena.allocator(),
            column.width,
            column.col,
            selection.anchor,
            selection.head,
            how,
        );
        return if (copied.text.len == 0) null else copied.text;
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
    ) !selections.Copied {
        const low = @min(anchor.item, head.item);
        const high = @max(anchor.item, head.item);
        // Each open call shows all of its body, so the rows of the spots hold.
        var builder = self.builder;
        builder.memo = null;
        builder.whole = true;
        builder.places = try self.builder.transcript.places(arena);
        builder.sources = how == .source;
        builder.decorations = false;
        const paused = if (builder.conversions) |conversions| conversions.paused else false;
        if (builder.conversions) |conversions| conversions.paused = true;
        defer if (builder.conversions) |conversions| {
            conversions.paused = paused;
        };
        const source = builder.source().builder;
        const placed = try arena.alloc(selections.Placed, high - low + 1);
        var row: i32 = 0;
        for (placed, low..) |*out, index| {
            const item = source.buildFn(source.userdata, index, 0) orelse return .{ .text = "" };
            const surface = try item.draw(.{
                .arena = arena,
                .min = .{ .width = width },
                .max = .{ .width = width, .height = null },
                .now = .zero,
                .cell_size = self.cell_size,
            });
            out.* = .{ .surface = surface, .row = row, .col = col };
            row += surface.size.height;
        }
        const frame: selections.Frame = try .init(arena, placed);
        return frame.copy(arena, .{
            .anchor = .{ .row = placed[anchor.item - low].row + anchor.row, .col = anchor.col },
            .head = .{ .row = placed[head.item - low].row + head.row, .col = head.col },
        }, how);
    }

    /// The rows of one item in the viewport.
    pub const ItemRows = struct { index: usize, row: i17, col: i17, width: u16, height: u16 };

    /// Draws all of the item at `index` as the last frame did, `width` columns wide.
    pub fn drawItem(
        self: *const View,
        arena: std.mem.Allocator,
        index: usize,
        width: u16,
        cell_size: vxfw.Size,
    ) !?vxfw.Surface {
        var builder = self.builder;
        builder.arena = arena;
        builder.memo = null;
        builder.decorations = false;
        const paused = if (builder.conversions) |conversions| conversions.paused else false;
        if (builder.conversions) |conversions| conversions.paused = true;
        defer if (builder.conversions) |conversions| {
            conversions.paused = paused;
        };
        const source = builder.source().builder;
        const item = source.buildFn(source.userdata, index, 0) orelse return null;
        return try item.draw(.{
            .arena = arena,
            .min = .{ .width = width },
            .max = .{ .width = width, .height = null },
            .now = .zero,
            .cell_size = cell_size,
        });
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *View = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *View, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const size = ctx.max.size();
        // The screen is cleared before each frame, so the root needs no buffer.
        var surface: vxfw.Surface = .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = &.{} };
        if (size.width < 2 or (!self.hide_editor and size.height < 4) or size.height < 1) {
            return surface;
        }

        var prompt_rows: u16 = 0;
        var bottom_row: u16 = 0;
        var prompt_row: u16 = 0;
        var top_row: u16 = 0;
        var track_rows: u16 = size.height;
        if (!self.hide_editor) {
            prompt_rows = @intCast(
                @min(try self.prompt.editor.height(ctx.arena, size.width), size.height - 3),
            );
            self.prompt.rows = prompt_rows;
            bottom_row = size.height - 1;
            prompt_row = bottom_row - prompt_rows;
            top_row = prompt_row - 1;
            track_rows = top_row;
        } else {
            self.prompt.rows = 0;
        }
        const above_editor = track_rows -| 1;
        const jobs_rows: u16 = @intCast(@min(self.job_rows.len, above_editor));
        const jobs_top = above_editor - jobs_rows;
        const above_jobs = if (jobs_rows > 0 and jobs_top > 0) jobs_top - 1 else jobs_top;
        const content_w: u16 = if (size.width > 4) size.width - 2 else size.width;
        const queued_budget: u16 = if (self.builder.transcript.items.items.len > 0 and above_jobs > 4)
            @min(above_jobs - 2, @max(@as(u16, 4), above_jobs / 2))
        else
            above_jobs;
        const queued_surface = try self.drawQueuedSection(ctx, content_w, queued_budget);
        const queued_rows: u16 = if (queued_surface) |drawn| drawn.size.height else 0;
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
                .{ .width = content_w, .height = 1 },
                .{ .width = content_w, .height = @min(@as(u16, 4), above_queued) },
            ));
            retry_surface = drawn;
            retry_rows = drawn.size.height;
        };
        const retry_top = above_queued - retry_rows;
        const list_rows = if (retry_rows > 0 and retry_top > 0) retry_top - 1 else retry_top;
        self.viewport = list_rows;
        self.cell_size = ctx.cell_size;

        if (self.held) |held| {
            self.held = null;
            try self.restorePlace(ctx, size.width -| 1, held);
        }

        self.bars.userdata = self;
        self.bars.onMarkClick = onScrollbarMarkClick;
        self.bars.marks = if (self.search_marks_active)
            self.search_marks.items
        else if (self.compaction_marks.items.len <= track_rows / 2)
            self.compaction_marks.items
        else
            &.{};
        self.bars.inset = .{ .bottom = track_rows - list_rows };
        var bars = try self.bars.draw(ctx.withConstraints(
            .{ .width = size.width, .height = track_rows },
            .{ .width = size.width, .height = track_rows },
        ));
        if (bars.children.len > 1) if (self.builder.icons) |cache| {
            const top = self.bars.vertical_thumb_top_row;
            const bottom = self.bars.vertical_thumb_bottom_row;
            const wide = self.bars.is_dragging_vertical_thumb or self.bars.is_hovering_vertical_thumb;
            const sb_style = if (self.bars.is_dragging_vertical_thumb)
                self.theme.scrollbar_drag
            else
                self.theme.scrollbar;
            _ = try tui_icons.paintScrollbar(
                ctx.arena,
                cache,
                self.builder.palette,
                ctx.cell_size,
                &bars.children[1].surface,
                0,
                top,
                bottom -| top,
                sb_style,
                wide,
            );
        };
        self.drawn_place = self.scrollPlace();
        const list = bars.children[0].surface;
        var above: usize = 0;
        for (list.children, 0..) |child, index| {
            if (child.origin.row <= 0 and child.origin.row + child.surface.size.height > 0) above = index;
        }
        const item_rows = try ctx.arena.alloc(ItemRows, list.children.len);
        const first_item = @as(usize, @intCast(self.bars.scroll_view.scroll.top)) - above;
        for (list.children, item_rows, first_item..) |child, *item, index| item.* = .{
            .index = index,
            .row = child.origin.row,
            .col = child.origin.col,
            .width = child.surface.size.width,
            .height = child.surface.size.height,
        };
        self.item_rows = item_rows;
        // New output does not move text that a selection or focus cursor holds.
        const at_bottom = self.atBottom(list, list_rows);
        self.follow = self.selection == null and self.focus == null and at_bottom and
            !self.builder.transcript.document;
        if (self.follow) self.unseen_below = false;
        self.pill = null;
        self.toast_pill = null;
        const border: row_view.Frame = .{
            .fill = "─",
            .pad = 1,
            .now_ms = self.builder.now_ms,
            .palette = self.builder.palette,
            .icons = self.builder.icons,
            .style = self.border_style orelse if (self.pane_focused)
                self.theme.editor_border
            else
                self.theme.editor_border_unfocused,
        };

        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = bars });
        if ((!at_bottom or self.unseen_below) and list_rows > 0 and self.builder.transcript.items.items.len > 0 and
            !self.overlaid)
        {
            if (try self.drawFollowPill(ctx, size.width, list_rows)) |pill| {
                try children.append(ctx.arena, pill);
            }
        }
        if (self.toast) |toast| if (list_rows > 0) {
            const below: u16 = if (self.pill != null) 1 else 0;
            if (list_rows > below) {
                self.toast_pill = try self.drawToast(ctx, toast, size.width, list_rows - 1 - below);
            }
        };
        if (retry_surface) |drawn| {
            try children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(retry_top), .col = 0 },
                .surface = drawn,
            });
        }
        if (queued_surface) |drawn| {
            try children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(queued_top), .col = 0 },
                .surface = drawn,
            });
        }
        for (self.job_rows[0..jobs_rows], jobs_top.., 0..) |job_row, row, idx| {
            const owner = if (job_row.kind == .toggle)
                self.jobsToggleWidget()
            else
                self.widget();
            const open_btn = job_row.kind == .job and job_row.kind.job.openable;
            const stop_btn = job_row.kind == .job and job_row.kind.job.stoppable;
            const btn_count: u16 = @as(u16, @intFromBool(open_btn)) + @as(u16, @intFromBool(stop_btn));
            const actions_w: u16 = if (btn_count > 0 and content_w > btn_count * 3 + 8)
                btn_count * 3
            else
                0;
            const row_w = content_w - actions_w;
            var row_surface = try row_view.row(
                ctx,
                owner,
                &self.theme,
                row_w,
                job_row.segments,
                .{ .now_ms = self.builder.now_ms, .palette = self.builder.palette, .icons = self.builder.icons },
            );
            const row_hovered = if (self.job_hover) |hover| hover.row == idx else false;
            if (row_hovered) try self.highlightJobRow(ctx.arena, owner, &row_surface);
            try children.append(ctx.arena, .{
                .origin = .{ .row = @intCast(row), .col = 0 },
                .surface = row_surface,
            });
            if (actions_w > 0) {
                var col = row_w;
                if (open_btn) {
                    col += 1;
                    try children.append(ctx.arena, .{
                        .origin = .{ .row = @intCast(row), .col = @intCast(col) },
                        .surface = try self.drawJobButton(ctx, @intCast(idx), .open),
                    });
                    col += 2;
                }
                if (stop_btn) {
                    col += 1;
                    try children.append(ctx.arena, .{
                        .origin = .{ .row = @intCast(row), .col = @intCast(col) },
                        .surface = try self.drawJobButton(ctx, @intCast(idx), .stop),
                    });
                }
            }
        }
        if (!self.hide_editor) {
            self.prompt.theme = &self.theme;
            self.prompt_top_row = top_row;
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
        } else {
            self.prompt_top_row = size.height;
        }
        self.hints_bottom = above_jobs;
        surface.children = children.items;
        return surface;
    }

    fn inPill(self: *const View, row: i32, col: i32) bool {
        const rect = self.pill orelse return false;
        return row == rect.row and col >= rect.col and col < @as(i32, rect.col) + rect.width;
    }

    fn jobsToggleWidget(self: *View) vxfw.Widget {
        return mouse_view.clickable(View, self, .{ .click = clickJobsToggle });
    }

    fn clickJobsToggle(self: *View, _: *vxfw.EventContext) !void {
        self.job_click = .toggle;
    }

    const QueuedHintButton = struct {
        view: *View,
        index: usize,

        fn widget(self: *QueuedHintButton) vxfw.Widget {
            return mouse_view.clickable(QueuedHintButton, self, .{ .click = click, .hover = hover });
        }

        fn hover(self: *QueuedHintButton, _: *vxfw.EventContext) !void {
            self.view.queued_hint_hover = self.index;
        }

        fn click(self: *QueuedHintButton, _: *vxfw.EventContext) !void {
            if (self.index >= self.view.queued_hints.len) return;
            self.view.queued_hint_click = self.view.queued_hints[self.index].name;
        }
    };

    const JobButton = struct {
        view: *View,
        row: u16,
        action: JobAction,

        fn widget(self: *JobButton) vxfw.Widget {
            return mouse_view.clickable(JobButton, self, .{ .click = click, .hover = hover });
        }

        fn hover(self: *JobButton, _: *vxfw.EventContext) !void {
            self.view.job_hover = .{ .row = self.row, .action = self.action };
        }

        fn click(self: *JobButton, _: *vxfw.EventContext) !void {
            if (self.row >= self.view.job_rows.len) return;
            switch (self.view.job_rows[self.row].kind) {
                .job => |job| self.view.job_click = switch (self.action) {
                    .open => .{ .open = job.id },
                    .stop => .{ .stop = job.id },
                },
                else => {},
            }
        }
    };

    fn highlightJobRow(
        self: *const View,
        arena: std.mem.Allocator,
        owner: vxfw.Widget,
        surface: *vxfw.Surface,
    ) std.mem.Allocator.Error!void {
        for (surface.children) |child| {
            for (child.surface.buffer) |*cell| {
                cell.style.bold = true;
                cell.style.dim = false;
            }
        }
        if (surface.children.len < 2) return;
        const left = surface.children[0];
        const right = surface.children[surface.children.len - 1];
        const left_end: usize = @intCast(@max(left.origin.col, 0) + left.surface.size.width);
        const right_start: usize = @intCast(@max(right.origin.col, 0));
        if (right_start <= left_end + 2) return;
        const gap_start = left_end + 1;
        const gap_end = right_start - 1;
        const bg = try vxfw.Surface.init(arena, owner, surface.size);
        @memset(bg.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{} });
        for (bg.buffer[gap_start..gap_end]) |*cell| {
            cell.* = .{ .char = .{ .grapheme = "\u{00b7}", .width = 1 }, .style = self.theme.decoration };
        }
        surface.buffer = bg.buffer;
    }

    fn drawJobButton(
        self: *View,
        ctx: vxfw.DrawContext,
        row_index: u16,
        action: JobAction,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const btn = try ctx.arena.create(JobButton);
        btn.* = .{ .view = self, .row = row_index, .action = action };
        const hovered = if (self.job_hover) |hover|
            hover.row == row_index and hover.action == action
        else
            false;
        const style = if (hovered) switch (action) {
            .open => self.theme.focus,
            .stop => blk: {
                var err_style = self.theme.role(.err);
                err_style.bold = true;
                break :blk err_style;
            },
        } else self.theme.role(.hint);
        const icon_name: []const u8 = switch (action) {
            .open => "open",
            .stop => "stop",
        };
        if (self.builder.icons) |cache| {
            const color = tui_icons.styleForeground(style, self.builder.palette);
            if (try cache.resolve(icon_name, color, self.builder.palette, ctx.cell_size)) |placed| {
                return tui_icons.iconSurface(ctx.arena, btn.widget(), placed, style);
            }
        }
        const glyph: []const u8 = switch (action) {
            .open => "\u{2197}",
            .stop => "\u{25a0}",
        };
        var surface = try vxfw.Surface.init(ctx.arena, btn.widget(), .{ .width = 2, .height = 1 });
        surface.buffer[0] = .{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{} };
        surface.buffer[1] = .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = style };
        return surface;
    }

    fn pillWidget(self: *View) vxfw.Widget {
        return mouse_view.clickable(View, self, .{ .click = clickPill });
    }

    fn clickPill(self: *View, _: *vxfw.EventContext) !void {
        self.toBottom();
    }

    fn clickPrevPrompt(self: *View, _: *vxfw.EventContext) !void {
        self.prevPrompt(self.builder.transcript);
    }

    fn clickNextPrompt(self: *View, _: *vxfw.EventContext) !void {
        self.nextPrompt(self.builder.transcript);
    }

    fn toastStyle(self: *const View, toast: Toast) vaxis.Style {
        var style = self.theme.selected;
        switch (toast.kind) {
            .info => {},
            .warning => style.fg = self.theme.notice_warning.fg,
            .err => style.fg = self.theme.notice_error.fg,
        }
        return style;
    }

    const ToastPill = struct {
        view: *View,
        toast: Toast,
        width: u16,

        fn widget(self: *ToastPill) vxfw.Widget {
            return .{ .userdata = self, .drawFn = drawPillFn };
        }

        fn drawPillFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *ToastPill = @ptrCast(@alignCast(ptr));
            const placed = try self.view.drawPill(ctx, .{
                .owner = self.widget(),
                .total_width = self.width,
                .row = 0,
                .text = self.toast.text,
                .style = self.view.toastStyle(self.toast),
                .opacity = if (self.toast.fade) |fade| fade.opacity(ctx) else 1,
            }) orelse return vxfw.Surface.empty(self.widget());
            return placed.surface;
        }
    };

    fn drawToast(
        self: *View,
        ctx: vxfw.DrawContext,
        toast: Toast,
        width: u16,
        row: u16,
    ) std.mem.Allocator.Error!?vxfw.SubSurface {
        const pill = try ctx.arena.create(ToastPill);
        pill.* = .{ .view = self, .toast = toast, .width = width };
        const surface = if (toast.fade) |fade| faded: {
            fade.child = pill.widget();
            break :faded try fade.widget().draw(ctx);
        } else try pill.widget().draw(ctx);
        if (surface.size.width == 0) return null;
        return .{
            .origin = .{ .row = @intCast(row), .col = @intCast((width - 1 - surface.size.width) / 2) },
            .surface = surface,
            .z_index = 1,
        };
    }

    fn drawQueuedSection(
        self: *View,
        ctx: vxfw.DrawContext,
        width: u16,
        budget: u16,
    ) std.mem.Allocator.Error!?vxfw.Surface {
        if (self.queued.len == 0 or budget == 0 or width == 0) return null;
        const show_hint = self.queued_hints.len > 0 and budget > 2;
        const prompt_budget = budget - if (show_hint) @as(u16, 2) else 0;
        var subs: std.ArrayList(vxfw.SubSurface) = .empty;
        var used: u16 = 0;
        for (self.queued, 0..) |entry, idx| {
            if (used >= prompt_budget) break;
            if (idx > 0) {
                if (used + 1 >= prompt_budget) break;
                used += 1;
            }
            const remaining = prompt_budget - used;
            const item = try self.queuedPromptWidget(ctx.arena, entry);
            const drawn = try item.draw(ctx.withConstraints(
                .{ .width = width, .height = 1 },
                .{ .width = width, .height = remaining },
            ));
            const height = @min(drawn.size.height, remaining);
            const clipped = if (drawn.size.height > remaining) blk: {
                const inner = try ctx.arena.dupe(
                    vxfw.SubSurface,
                    &.{.{ .origin = .{ .row = 0, .col = 0 }, .surface = drawn }},
                );
                break :blk selections.clip(.{ .width = width, .height = remaining }, inner);
            } else drawn;
            try subs.append(ctx.arena, .{ .origin = .{ .row = @intCast(used), .col = 0 }, .surface = clipped });
            used += height;
        }
        if (used == 0) return null;
        if (show_hint and width > gutters.width) {
            const hint_surface = try self.drawQueuedHintsRow(ctx, width - gutters.width);
            used += 1;
            try subs.append(ctx.arena, .{
                .origin = .{ .row = @intCast(used), .col = gutters.width },
                .surface = hint_surface,
            });
            used += 1;
        }
        return .{
            .size = .{ .width = width, .height = used },
            .widget = self.widget(),
            .buffer = &.{},
            .children = subs.items,
        };
    }

    fn drawQueuedHintsRow(
        self: *View,
        ctx: vxfw.DrawContext,
        width: u16,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const Hit = struct {
            offset: usize,
            width: usize,
            index: usize,
            key_spans: []const keycaps.Span,
        };
        const arena = ctx.arena;
        var segments: std.ArrayList(vaxis.Segment) = .empty;
        var hits: std.ArrayList(Hit) = .empty;
        var col: usize = 0;
        const sep = " \u{b7} ";
        const sep_w = ctx.stringWidth(sep);
        for (self.queued_hints, 0..) |hint, idx| {
            if (idx > 0) {
                try segments.append(arena, .{ .text = sep, .style = self.theme.role(.muted) });
                col += sep_w;
            }
            const hovered = self.queued_hint_hover == idx;
            const style = if (hovered) self.theme.focus else self.theme.role(.hint);
            const rendered_key = if (hint.key.len > 0)
                try keycaps.renderKey(arena, ctx, hint.key, self.builder.icons, style, self.builder.palette)
            else
                null;
            const key_display = if (rendered_key) |rk| rk.text else hint.key;
            const key_spans: []const keycaps.Span = if (rendered_key) |rk| rk.spans else &.{};
            const chip_text: []const u8 = if (hint.key.len > 0)
                try arena.print("{s} {s}", .{ key_display, hint.label })
            else
                hint.label;
            const chip_width = ctx.stringWidth(chip_text);
            try segments.append(arena, .{ .text = chip_text, .style = style });
            try hits.append(arena, .{
                .offset = col,
                .width = chip_width,
                .index = idx,
                .key_spans = key_spans,
            });
            col += chip_width;
        }
        const text: vxfw.RichText = .{ .text = segments.items, .softwrap = false };
        var row = try text.draw(ctx.withConstraints(
            .{ .width = width, .height = 1 },
            .{ .width = width, .height = 1 },
        ));
        for (hits.items) |hit| {
            if (hit.key_spans.len > 0 and hit.offset < width) {
                try keycaps.applySpans(arena, &row, @intCast(hit.offset), 0, width, hit.key_spans);
            }
        }
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = row });
        for (hits.items) |hit| {
            if (hit.width == 0 or hit.offset >= width) continue;
            const hit_width: u16 = @intCast(@min(hit.width, width - hit.offset));
            const btn = try arena.create(QueuedHintButton);
            btn.* = .{ .view = self, .index = hit.index };
            try children.append(arena, .{
                .origin = .{ .row = 0, .col = @intCast(hit.offset) },
                .surface = .{
                    .size = .{ .width = hit_width, .height = 1 },
                    .widget = btn.widget(),
                    .buffer = &.{},
                    .children = &.{},
                },
            });
        }
        return .{
            .size = row.size,
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    fn queuedPromptWidget(
        self: *const View,
        arena: std.mem.Allocator,
        entry: transcripts.Queued,
    ) std.mem.Allocator.Error!vxfw.Widget {
        const prompt = switch (entry.message) {
            .prompt => |prompt| prompt,
            .post => |post| return self.queuedPostWidget(arena, post),
        };
        const base = themes.merge(self.theme.user, .{ .dim = true, .italic = true });
        const image_ranges = transcripts.Transcript.extractImageRanges(
            arena,
            prompt.occurrences,
            prompt.payloads,
        ) catch &.{};
        const md = try transcript_view.promptContentWidget(arena, .{
            .text = prompt.text,
            .image_count = prompt.imageCount(),
            .pictures = entry.pictures,
            .image_ranges = image_ranges,
            .theme = &self.theme,
            .languages = self.builder.transcript.languages,
            .base = base,
            .icons = self.builder.icons,
            .palette = self.builder.palette,
        });
        var mark = self.builder.look.user;
        mark.style = self.theme.queued;
        return if (gutters.isBar(mark.glyph) and mark.icon == null)
            try gutters.gutterBar(arena, mark, md)
        else
            try gutters.gutterStyled(arena, mark, md, self.builder.icons, self.builder.palette);
    }

    /// The sender and the first line of a post that waits for the agent.
    fn queuedPostWidget(
        self: *const View,
        arena: std.mem.Allocator,
        post: transcripts.Post,
    ) std.mem.Allocator.Error!vxfw.Widget {
        const dim: vaxis.Style = .{ .dim = true, .italic = true };
        const end = std.mem.findScalar(u8, post.text, '\n') orelse post.text.len;
        const segments = try arena.dupe(vaxis.Segment, &.{
            .{ .text = post.label(), .style = themes.merge(self.theme.aside, dim) },
            .{ .text = "  " },
            .{ .text = post.text[0..end], .style = themes.merge(self.theme.role(.muted), dim) },
        });
        var mark = self.builder.look.aside;
        mark.style = self.theme.queued;
        return gutters.gutter(arena, mark, try view_text.text(arena, segments, .{}, true));
    }

    const PillArrow = struct {
        target: vxfw.Widget,
        /// The arrow, or blanks under `icon`.
        text: []const u8,
        icon: ?tui_icons.Placement = null,
    };

    fn pillArrow(
        self: *View,
        ctx: vxfw.DrawContext,
        target: vxfw.Widget,
        name: []const u8,
        glyph: []const u8,
        style: vaxis.Style,
    ) std.mem.Allocator.Error!PillArrow {
        if (self.builder.icons) |cache| {
            const color = tui_icons.styleForeground(style, self.builder.palette);
            if (try cache.resolve(name, color, self.builder.palette, ctx.cell_size)) |placed| {
                const blank = try ctx.arena.alloc(u8, placed.cols);
                @memset(blank, ' ');
                return .{ .target = target, .text = blank, .icon = placed };
            }
        }
        return .{ .target = target, .text = glyph };
    }

    fn drawFollowPill(
        self: *View,
        ctx: vxfw.DrawContext,
        total_width: u16,
        list_rows: u16,
    ) std.mem.Allocator.Error!?vxfw.SubSurface {
        const style = if (self.unseen_below)
            themes.merge(self.theme.selected, self.theme.match)
        else
            self.theme.selected;
        const up = mouse_view.clickable(View, self, .{ .click = clickPrevPrompt });
        const down = mouse_view.clickable(View, self, .{ .click = clickNextPrompt });
        const placed = try self.drawPill(ctx, .{
            .owner = self.pillWidget(),
            .total_width = total_width,
            .row = list_rows - 1,
            .text = if (self.unseen_below) "New output" else "Jump to bottom",
            .arrows = if (self.builder.transcript.document) null else .{
                try self.pillArrow(ctx, up, "arrow-up", "\u{2191}", style),
                try self.pillArrow(ctx, down, "arrow-down", "\u{2193}", style),
            },
            .style = style,
        }) orelse return null;
        self.pill = .{
            .row = @intCast(placed.origin.row),
            .col = @intCast(placed.origin.col),
            .width = placed.surface.size.width,
        };
        return placed;
    }

    /// A short message that shows for a limited time.
    pub const Toast = struct {
        kind: protocol.Notice.Kind = .info,
        text: []const u8,
        /// Fades the pill. Null shows it in full.
        fade: ?*vxfw.Fade = null,
    };

    const Pill = struct {
        owner: vxfw.Widget,
        total_width: u16,
        row: u16,
        text: []const u8,
        /// Buttons at the left and right ends. Left out when they do not fit.
        arrows: ?[2]PillArrow = null,
        style: vaxis.Style,
        /// The opacity that the end caps imitate, because images don't fade.
        opacity: f32 = 1,
    };

    fn capColor(style: vaxis.Style, palette: *const vaxis.Palette, opacity: f32) vaxis.Color {
        const color = tui_icons.styleBackground(style, palette);
        if (opacity >= 1) return color;
        const base = palette.bg orelse return color;
        return .{ .rgb = vaxis.Palette.blend(base, tui_icons.colorToRgb(color, palette), opacity) };
    }

    /// A one-row pill centered over the transcript on `pill.row`. The label
    /// is clipped to the transcript's width. Null when the transcript is
    /// narrower than 4 columns.
    fn drawPill(self: *View, ctx: vxfw.DrawContext, pill: Pill) std.mem.Allocator.Error!?vxfw.SubSurface {
        const style = pill.style;
        const cap_bg = capColor(style, self.builder.palette, pill.opacity);
        const left_cap: ?tui_icons.Placement = if (self.builder.icons) |cache|
            try cache.resolveBleed("pill-left", 1, cap_bg, self.builder.palette, ctx.cell_size)
        else
            null;
        const right_cap: ?tui_icons.Placement = if (self.builder.icons) |cache|
            try cache.resolveBleed("pill-right", 1, cap_bg, self.builder.palette, ctx.cell_size)
        else
            null;
        const has_caps = left_cap != null and right_cap != null;
        const pad: []const u8 = if (has_caps) "  " else " ";
        const text_width = pill.total_width -| 1;
        var label = try std.mem.concat(ctx.arena, u8, &.{ pad, pill.text, pad });
        var arrows = pill.arrows;
        if (arrows) |ends| {
            const full = try ctx.arena.print(
                "{s}{s} \u{2502} {s} \u{2502} {s}{s}",
                .{ pad, ends[0].text, pill.text, ends[1].text, pad },
            );
            if (ctx.stringWidth(full) <= text_width) label = full else arrows = null;
        }
        const pill_w: u16 = @min(@as(u16, @intCast(ctx.stringWidth(label))), text_width);
        if (pill_w < 4) return null;
        var box = try vxfw.Surface.init(ctx.arena, pill.owner, .{ .width = pill_w, .height = 1 });
        @memset(box.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        view_text.writeClipped(&box, ctx, 0, 0, pill_w, label, style);
        if (arrows) |ends| {
            box.children = try ctx.arena.alloc(vxfw.SubSurface, ends.len);
            for (box.children, ends, 0..) |*child, end, index| {
                const width: u16 = @intCast(pad.len + ctx.stringWidth(end.text) + 1);
                const col = if (index == 0) 0 else pill_w - width;
                const icon_col = if (index == 0) pad.len else col + 1;
                if (end.icon) |placed| try box.addImage(ctx.arena, placed.image(@intCast(icon_col), 0));
                child.* = .{ .origin = .{ .row = 0, .col = @intCast(col) }, .surface = .{
                    .size = .{ .width = width, .height = 1 },
                    .widget = end.target,
                    .buffer = &.{},
                    .children = &.{},
                } };
            }
        }
        if (left_cap) |left| if (right_cap) |right| if (box.buffer.len >= 2) {
            box.transparent = true;
            for ([_]tui_icons.Placement{ left, right }, [_]u16{ 0, pill_w - 1 }) |cap, col| {
                box.buffer[col] = .{ .transparent = true };
                try box.addImage(ctx.arena, cap.image(col, 0));
            }
        };
        return .{
            .origin = .{ .row = @intCast(pill.row), .col = @intCast((text_width - pill_w) / 2) },
            .surface = box,
            .z_index = 1,
        };
    }

    const Place = struct { top: u32 = 0, offset: i17 = 0 };

    fn scrollPlace(self: *const View) Place {
        const scroll = &self.bars.scroll_view.scroll;
        return .{ .top = scroll.top, .offset = scroll.vertical_offset };
    }

    /// A place in the transcript that holds when its items load or unload.
    pub const EntryPlace = struct {
        /// The entry at the top of the view. Null when the view follows new output.
        id: ?u32 = null,
        offset: i17 = 0,
    };

    pub fn placeOf(self: *const View) EntryPlace {
        if (self.follow) return .{};
        const scroll = &self.bars.scroll_view.scroll;
        const items = self.builder.transcript.items.items;
        for (items[@min(scroll.top, items.len)..], 0..) |item, past| {
            const id = item.entryId() orelse continue;
            return .{ .id = id, .offset = if (past == 0) scroll.vertical_offset else 0 };
        }
        return .{};
    }

    /// Keeps the place that a scrollbar thumb drag, mark click, or upward track click chose.
    /// The view follows new output again once it is back at the bottom.
    pub fn afterMouse(self: *View) void {
        const moved = !std.meta.eql(self.scrollPlace(), self.drawn_place);
        if (moved or self.bars.is_dragging_vertical_thumb or self.bars.scroll_view.scroll.pending_lines < 0) {
            self.follow = false;
        }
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

    /// Readies a frame of `transcript` and `editor` in a pane `width` columns
    /// wide. A `draw` and then a `finish` follow it.
    pub fn prepare(
        self: *View,
        transcript: *transcripts.Transcript,
        editor: *editors.Editor,
        width: u16,
        width_method: vaxis.gwidth.Method,
    ) !void {
        self.dropFrame();
        self.builder.transcript = transcript;
        self.prompt.editor = editor;
        _ = self.arena.reset(.{ .retain_with_limit = frame_retain_bytes });
        const arena = self.arena.allocator();
        self.builder.arena = arena;
        self.builder.memo = &self.memo;
        self.builder.look = &self.look;
        self.builder.theme = &self.theme;
        const text_width = width -| (gutters.width + 1);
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
            self.gaps = &.{};
            _ = self.layout_arena.reset(.{ .retain_with_limit = frame_retain_bytes });
            const layout_alloc = self.layout_arena.allocator();
            const places = try transcript.places(layout_alloc);
            const dividers = try transcript_view.dividers(
                layout_alloc,
                transcript,
                self.look.divider_ms,
                self.builder.zone,
            );
            var gaps: std.ArrayList(GapSpot) = .empty;
            for (transcript.items.items, 0..) |item, index| if (item == .gap and !item.gap.failed) {
                try gaps.append(layout_alloc, .{ .index = @intCast(index), .gap = item.gap });
            };
            self.gaps = gaps.items;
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
            };
        }
        self.builder.places = cache.places;
        self.reconcileFocus(transcript, self.builder.places);
        self.builder.focused = self.focus;
        self.builder.timestamps = self.timestamps;
        self.builder.dividers = cache.dividers;
        self.builder.now_ms = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms));
        const count: u32 = @intCast(self.builder.transcript.items.items.len);
        const view = &self.bars.scroll_view;
        view.item_count = count;
        view.children = self.builder.source();
        view.heights = null;
        view.row_cache = &self.row_cache;
        self.checkRows();
        if (!cache_hit or !std.meta.eql(self.rowsMatch(), self.rows_match)) try self.invalidateRows();
        if (self.follow) {
            view.scroll = .{ .top = count -| 1, .pending_lines = follow_rows };
        }

        self.prompt.editor.width_method = width_method;
        self.memo.width_method = width_method;
        const icon_gen = self.iconsGeneration();
        if (icon_gen != self.icons_generation) {
            self.icons_generation = icon_gen;
            self.clearMemo();
        }
    }

    /// Sweeps unused memo entries when the view was not placed in this frame.
    pub fn sweep(self: *View) void {
        self.memo.sweep();
    }

    /// Renders `drawn` into `win`, highlighting any transcript selection before
    /// overlays render over it, and keeps `drawn` as the last frame.
    pub fn render(self: *View, drawn: vxfw.Surface, win: vaxis.Window, focused: vxfw.Widget) !void {
        self.memo.sweep();
        self.last = drawn;
        self.last_memo_generation = self.memo.generation;
        self.last_transcript = self.builder.transcript;
        self.last_transcript_generation = self.builder.transcript.structure_generation;
        const selection = self.selection orelse {
            drawn.render(win, focused);
            return;
        };
        if (drawn.children.len == 0) {
            drawn.render(win, focused);
            return;
        }
        if (drawn.children.len > 1) {
            std.sort.insertion(vxfw.SubSurface, drawn.children, {}, vxfw.SubSurface.lessThan);
        }
        const bars = drawn.children[0];
        bars.surface.render(win.child(.{
            .x_off = @intCast(bars.origin.col),
            .y_off = @intCast(bars.origin.row),
            .width = bars.surface.size.width,
            .height = bars.surface.size.height,
        }), focused);
        const arena = self.arena.allocator();
        const shown = try shownItems(arena, drawn, self.builder.transcript);
        if (pointOf(shown, selection.anchor)) |anchor| {
            if (pointOf(shown, selection.head)) |head| {
                const frame: selections.Frame = try .init(arena, &.{.{ .surface = drawn }});
                try frame.highlight(
                    arena,
                    win,
                    .{ .anchor = anchor, .head = head },
                    self.bounds(),
                    self.theme.selection,
                );
            }
        }
        for (drawn.children[1..]) |child| {
            child.surface.render(win.child(.{
                .x_off = @intCast(child.origin.col),
                .y_off = @intCast(child.origin.row),
                .width = child.surface.size.width,
                .height = child.surface.size.height,
            }), focused);
        }
    }

    /// Appends the widgets under a point from the last frame, innermost last.
    pub fn hitTest(self: *View, gpa: std.mem.Allocator, point: vxfw.Point, hits: *std.ArrayList(vxfw.HitResult)) !void {
        const surface = self.lastSurface() orelse return;
        if (point.row >= surface.size.height or point.col >= surface.size.width) {
            return;
        }
        try surface.hitTest(gpa, hits, point);
    }

    pub fn scrollUp(self: *View, rows: u16) void {
        self.bars.scroll_view.scroll.pending_lines -|= @intCast(rows);
        self.follow = false;
    }

    pub fn scrollDown(self: *View, rows: u16) void {
        self.bars.scroll_view.scroll.pending_lines +|= @intCast(rows);
    }

    /// Returns the vertical row offset of a single-item document view.
    pub fn documentScroll(self: *const View) u32 {
        const scroll = &self.bars.scroll_view.scroll;
        if (scroll.top != 0) return 0;
        const effective: i64 = @as(i64, scroll.vertical_offset) + scroll.pending_lines;
        return std.math.lossyCast(u32, @max(0, effective));
    }

    /// Sets the vertical row offset of a single-item document view.
    pub fn setDocumentScroll(self: *View, row: u32) void {
        const scroll = &self.bars.scroll_view.scroll;
        self.follow = false;
        self.held = null;
        scroll.top = 0;
        scroll.vertical_offset = std.math.lossyCast(@TypeOf(scroll.vertical_offset), row);
        scroll.pending_lines = 0;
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

    /// Fails a test when a drawn item's rows differed from its cached rows,
    /// which means a change to the item was not recorded.
    fn checkRows(self: *const View) void {
        if (builtin.is_test and self.row_cache.corrections != 0) {
            @panic("an item changed rows without a recorded change");
        }
    }

    fn iconsGeneration(self: *const View) ?u32 {
        return if (self.builder.icons) |icons| icons.generation else null;
    }

    fn rowsMatch(self: *const View) RowsMatch {
        return .{
            .transcript = self.builder.transcript,
            .timestamps = self.timestamps,
            .whole = self.builder.whole,
            .open_call_rows = self.look.open_call_rows,
            .divider_ms = self.look.divider_ms,
            .icons_generation = self.iconsGeneration(),
            .conversions_generation = if (self.builder.conversions) |conversions| conversions.generation else null,
        };
    }

    /// Clears the rows of each item that changed since the last frame, or
    /// whose layout changed. Updates the scrollbar's marks.
    fn invalidateRows(self: *View) !void {
        const transcript = self.builder.transcript;
        const seen = self.rows_generation;
        self.rows_generation = transcript.generation;
        const count = transcript.items.items.len;
        const generations = transcript.changed_generation.items;
        const match = self.rowsMatch();
        const all = !std.meta.eql(match, self.rows_match) or
            transcript.all_changed_generation > seen or
            generations.len != count;
        self.rows_match = match;
        if (all) self.row_cache.invalidateAll();

        const known = self.item_layouts.items.len;
        try self.item_layouts.resize(self.row_cache.gpa, count);
        self.bars.marks = &.{};
        self.compaction_marks.clearRetainingCapacity();
        const dividers = self.builder.dividers;
        var above_tool: ?bool = null;
        for (self.item_layouts.items, transcript.items.items, 0..) |*layout, *item, index| {
            const marked = switch (item.*) {
                .gap => |gap| transcript.startsWithCompaction(gap),
                .compaction => true,
                else => false,
            };
            if (marked) try self.compaction_marks.append(self.row_cache.gpa, .{
                .position = .{ .item = @intCast(index) },
                .cell = .{ .char = .{ .grapheme = compaction_mark, .width = 1 }, .style = self.theme.decoration },
            });
            const place = self.builder.placeOf(index);
            const is_tool = item.* == .tool;
            const new: ItemLayout = .{
                .depth = place.depth,
                .hidden = place.hidden,
                .separator = if (above_tool) |tool| !(is_tool and tool) else false,
                .divider = index < dividers.len and dividers[index] != null,
                .group_open = if (place.group) |group| group.open else false,
                .children = place.children,
                .group_len = if (place.group) |group| group.last - index + 1 else 0,
            };
            if (!self.builder.hides(index)) above_tool = is_tool;
            const changed = index >= known or !std.meta.eql(layout.*, new) or (!all and generations[index] > seen);
            layout.* = new;
            if (changed and !all) self.row_cache.invalidate(@intCast(index));
        }
    }

    /// Moves the view's item indexes after `splice` in `transcript`. The rows
    /// on screen keep their place.
    pub fn spliced(
        self: *View,
        transcript: *const transcripts.Transcript,
        splice: transcripts.Transcript.Splice,
    ) void {
        if (splice.removed == 0 and splice.inserted == 0) return;
        const seeking = self.seeking_prompt;
        const held = self.seeking_place != null and std.meta.eql(self.seeking_place, self.scrollPlace());
        const anchor = self.anchorFor(splice);
        self.dropFrame();
        self.memo.clear();
        self.spliceRows(splice);
        self.gaps = &.{};
        const shifted = transcripts.Transcript.shifted;
        const scroll = &self.bars.scroll_view.scroll;
        switch (anchor) {
            .item => |item| {
                scroll.top = @intCast(item.index);
                scroll.vertical_offset = item.offset;
                scroll.pending_lines -|= item.row;
            },
            .entry => |id| if (transcript.items.items.len > 0) {
                const at = @min(transcript.indexOfEntry(id) orelse splice.index, transcript.items.items.len -| 1);
                scroll.top = @intCast(at);
                scroll.vertical_offset = switch (transcript.items.items[at]) {
                    .gap => |gap| @intCast(@min(gap.rowOf(id), gap.rows - 1)),
                    else => 0,
                };
            },
        }
        self.bars.scroll_view.cursor = scroll.top;
        if (self.selection) |*selection| {
            const from = shifted(selection.anchor.item, splice);
            const to = shifted(selection.head.item, splice);
            if (from != null and to != null) {
                selection.anchor.item = from orelse unreachable;
                selection.head.item = to orelse unreachable;
            } else self.selection = null;
        }
        if (self.pressed) |*spot| {
            if (shifted(spot.item, splice)) |item| spot.item = item else self.pressed = null;
        }
        if (self.focus) |*focused| {
            if (shifted(focused.index, splice)) |index| focused.index = index else self.focus = null;
        }
        self.seeking_prompt = null;
        self.seeking_place = null;
        if (held and !self.follow) if (seeking) |direction| switch (direction) {
            .prev => self.prevPrompt(transcript),
            .next => self.nextPromptFrom(transcript, scroll.top),
        };
    }

    const Anchor = union(enum) {
        /// The item at `index`, `row` rows below the top of the view.
        item: struct { index: usize, offset: i17, row: i17 },
        /// The entry at the top of the view, when only gaps are in view.
        entry: u32,
    };

    /// Finds an item in view that `splice` keeps, by its index after `splice`.
    fn anchorFor(self: *const View, splice: transcripts.Transcript.Splice) Anchor {
        const scroll = &self.bars.scroll_view.scroll;
        const shifted = transcripts.Transcript.shifted;
        if (shifted(scroll.top, splice)) |index| {
            return .{ .item = .{ .index = index, .offset = scroll.vertical_offset, .row = 0 } };
        }
        const cache = &self.row_cache;
        if (scroll.vertical_offset == 0 and scroll.pending_lines == 0) for (self.gaps) |gap| {
            if (gap.index == scroll.top) return .{ .entry = gap.gap.from };
        };
        const top_row = @as(i64, cache.rowsBefore(scroll.top)) + scroll.vertical_offset;
        const after = splice.index + splice.removed;
        const row = @as(i64, cache.rowsBefore(@intCast(after))) - top_row;
        if (row < @max(self.viewport, 1) or self.gaps.len == 0) {
            return .{ .item = .{
                .index = splice.index + splice.inserted,
                .offset = 0,
                .row = std.math.lossyCast(i17, row),
            } };
        }
        for (self.gaps) |gap| if (gap.index == scroll.top) {
            return .{ .entry = gap.gap.entryAt(@intCast(@max(scroll.vertical_offset, 0))) };
        };
        return .{ .entry = self.gaps[0].gap.from };
    }

    /// Clears the cached rows of the items that `splice` removed, and makes
    /// room for the items that it inserted.
    fn spliceRows(self: *View, splice: transcripts.Transcript.Splice) void {
        const gpa = self.row_cache.gpa;
        const end = splice.index + splice.removed;
        const rows = &self.row_cache.rows;
        if (end <= rows.items.len) {
            for (splice.index..end) |index| self.row_cache.invalidate(@intCast(index));
            if (rows.addManyAt(gpa, end, splice.inserted)) |added| {
                @memset(added, std.math.maxInt(u32));
                rows.replaceRangeAssumeCapacity(splice.index, splice.removed, &.{});
                self.row_cache.dirty = true;
            } else |_| self.row_cache.invalidateAll();
        } else self.row_cache.invalidateAll();
        const layouts = &self.item_layouts;
        if (end <= layouts.items.len) {
            if (layouts.addManyAt(gpa, end, splice.inserted)) |added| {
                @memset(added, .{});
                layouts.replaceRangeAssumeCapacity(splice.index, splice.removed, &.{});
                return;
            } else |_| {}
        }
        layouts.clearRetainingCapacity();
    }

    const Direction = enum { prev, next };

    /// The items on screen and within two view heights of it.
    pub fn nearItems(self: *const View) transcripts.Transcript.Span {
        const rows = self.row_cache.rows.items;
        const top: usize = self.bars.scroll_view.scroll.top;
        const reach = 2 * @as(u64, @max(self.viewport, 1));
        var first = @min(top, rows.len);
        var above: u64 = 0;
        while (first > 0 and above < reach) {
            first -= 1;
            above +|= rows[first];
        }
        var last = top;
        var below: u64 = 0;
        while (last + 1 < rows.len and below < 2 * reach) : (last += 1) below +|= rows[last];
        return .{ .first = first, .last = last };
    }

    /// Adds the items that must stay loaded for this view to `spans`.
    pub fn neededItems(
        self: *const View,
        arena: std.mem.Allocator,
        spans: *std.ArrayList(transcripts.Transcript.Span),
    ) std.mem.Allocator.Error!void {
        try spans.append(arena, self.nearItems());
        if (self.focus) |focused| try spans.append(arena, .{ .first = focused.index, .last = focused.index });
        if (self.selection) |selection| try spans.append(arena, .{
            .first = @min(selection.anchor.item, selection.head.item),
            .last = @max(selection.anchor.item, selection.head.item),
        });
    }

    /// The rows of the items of `segment`, as of the last draw.
    pub fn rowsOf(self: *const View, segment: transcripts.Transcript.Segment) u16 {
        const end = self.row_cache.rowsBefore(@intCast(segment.index + segment.len));
        return std.math.lossyCast(u16, end -| self.row_cache.rowsBefore(@intCast(segment.index)));
    }

    /// A gap, with its item index as of the last `prepare`.
    const GapSpot = struct { index: u32, gap: transcripts.Transcript.Gap };

    /// The entries to load for a gap in view or, when not following the bottom,
    /// nearest to it within one view height. While following, only visible gaps
    /// qualify and the bottommost visible gap is chosen. Null when none qualify.
    pub fn wantedEntries(self: *const View) ?transcripts.Transcript.EntryRange {
        if (self.gaps.len == 0 or self.viewport == 0) return null;
        const scroll = &self.bars.scroll_view.scroll;
        const cache = &self.row_cache;
        const top = @as(i64, cache.rowsBefore(scroll.top)) + scroll.vertical_offset + scroll.pending_lines;
        const height: i64 = self.viewport;
        var nearest: ?transcripts.Transcript.EntryRange = null;
        var distance: i64 = if (self.follow) 0 else height;
        for (self.gaps) |gap| {
            const start: i64 = cache.rowsBefore(gap.index);
            const end: i64 = cache.rowsBefore(gap.index + 1);
            const away = @max(start - (top + height) + 1, top - end + 1, 0);
            if (away > distance or (away == distance and nearest != null and !self.follow)) continue;
            distance = away;
            nearest = if (end <= top + height)
                .{ .to = gap.gap.to }
            else if (start >= top)
                .{ .from = gap.gap.from, .to = gap.gap.to }
            else
                .{ .from = gap.gap.entryAt(@intCast(top - start)), .to = gap.gap.to };
        }
        return nearest;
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
                if (!group.open) continue;
            }
            try out.append(arena, .{ .index = idx, .group = false });
            for (transcript.sectionsOf(idx)) |sections| for (sections) |section| {
                if (section.fold != .none) try out.append(arena, .{ .index = idx, .part = section.key });
            };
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
        if (focused.part) |key| {
            if (!transcript.showsFold(focused.index, key)) self.focus = .{ .index = focused.index };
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

    /// Keeps the first visible part of an item's body on its row when the next
    /// frame draws a changed body.
    pub fn holdPlace(self: *View) void {
        const surface = self.lastSurface() orelse return;
        const scroll = &self.bars.scroll_view.scroll;
        if (self.follow or (scroll.top == 0 and scroll.vertical_offset == 0)) return;
        var arena_state: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const shown = shownItems(arena, surface, self.builder.transcript) catch return;
        if (shown.len == 0) return;
        const item = shown[0];
        var found: std.ArrayList(view_sections.Found) = .empty;
        view_sections.collect(arena, item.surface, item.row, null, &found) catch return;
        for (found.items, 0..) |section, index| {
            if (index > 0 and section.row > 0) break;
            self.held = .{ .index = item.index, .key = section.key, .kind = section.kind, .row = section.row };
        }
    }

    fn restorePlace(self: *View, ctx: vxfw.DrawContext, width: u16, held: Held) std.mem.Allocator.Error!void {
        const item = transcript_view.Builder.build(&self.builder, held.index, 0) orelse return;
        const surface = try item.draw(ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = null },
        ));
        var found: std.ArrayList(view_sections.Found) = .empty;
        try view_sections.collect(ctx.arena, surface, 0, null, &found);
        for (found.items) |section| {
            if (section.key != held.key or section.kind != held.kind) continue;
            const offset = std.math.clamp(section.row - held.row, 0, std.math.maxInt(i17));
            const scroll = &self.bars.scroll_view.scroll;
            scroll.top = @intCast(held.index);
            scroll.vertical_offset = @intCast(offset);
            scroll.pending_lines = 0;
            return;
        }
    }

    /// Scrolls the title of the part in `target` into view. Returns whether the
    /// last frame drew it.
    fn scrollToPart(self: *View, target: transcript_view.Focus, key: folding.Key) bool {
        const surface = self.lastSurface() orelse return false;
        var arena_state: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const shown = shownItems(arena, surface, self.builder.transcript) catch return false;
        for (shown) |item| {
            if (item.index != target.index) continue;
            const title = (view_sections.findTitle(arena, item.surface, key) catch null) orelse return false;
            var row = title.row;
            if (title.clip) |clip| if (!title.visible()) {
                const wanted = if (row < clip.top) clip.top else clip.bottom - 1;
                switch (self.builder.transcript.items.items[item.index]) {
                    .tool => |tool| {
                        const now = if (item.boxes.len > 0) item.boxes[0].scroll else tool.scroll;
                        tool.scroll = @intCast(@max(@as(i64, now) + row - wanted, 0));
                    },
                    else => {},
                }
                row = wanted;
            };
            const on_screen = item.row + row;
            const delta = if (on_screen < 0)
                on_screen
            else if (on_screen >= self.viewport)
                on_screen - self.viewport + 1
            else
                0;
            self.bars.scroll_view.scroll.pending_lines +|= std.math.lossyCast(i17, delta);
            return true;
        }
        return false;
    }

    fn scrollToFocus(self: *View, target: transcript_view.Focus) void {
        self.follow = false;
        if (target.part) |key| if (self.scrollToPart(target, key)) return;
        const scroll = &self.bars.scroll_view.scroll;
        if (self.lastSurface()) |surface| {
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
        self.scrollToItem(target.index);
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
        if (focused.part) |key| {
            transcript.toggleFold(focused.index, key);
            return true;
        }
        const item = &transcript.items.items[focused.index];
        if (item.* != .tool and transcript_view.openState(item) == null) return false;
        transcript.toggleItem(focused.index);
        return true;
    }

    pub fn focusedCall(self: *const View, transcript: *const transcripts.Transcript) ?[]const u8 {
        const focused = self.focus orelse return null;
        if (focused.group or focused.index >= transcript.items.items.len) return null;
        return switch (transcript.items.items[focused.index]) {
            .tool => |tool| tool.id,
            else => null,
        };
    }

    pub fn focusedText(
        self: *View,
        transcript: *transcripts.Transcript,
        width: u16,
        how: selections.Copy,
    ) !?[]const u8 {
        const focused = self.focus orelse return null;
        if (focused.index >= transcript.items.items.len) return null;
        const arena = self.arena.allocator();
        if (focused.part) |key| {
            const body = transcript.partOf(focused.index, key);
            const text = switch (how) {
                .source => try view_body.sourceText(arena, body),
                .rendered => (try view_body.render(arena, null, body)).block.text,
            };
            return if (text.len == 0) null else text;
        }
        self.builder.transcript = transcript;
        const places = try transcript.places(arena);
        const end_idx = if (focused.group and focused.index < places.len)
            if (places[focused.index].group) |group| group.last else focused.index
        else
            focused.index;
        const effective_width: u16 = if (self.lastSurface()) |surface|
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
        return if (copied.text.len == 0) null else copied.text;
    }

    /// Scrolls the focused open tool call's body by `delta` lines (positive = down).
    pub fn scrollFocused(self: *View, transcript: *transcripts.Transcript, delta: i32) bool {
        const focused = self.focus orelse return false;
        if (focused.group or focused.index >= transcript.items.items.len) return false;
        const tool = switch (transcript.items.items[focused.index]) {
            .tool => |tool| if (tool.open) tool else return false,
            else => return false,
        };
        var max_scroll: ?u32 = null;
        if (self.lastSurface()) |surface| {
            var arena_state: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
            defer arena_state.deinit();
            if (shownItems(arena_state.allocator(), surface, transcript)) |shown| {
                for (shown) |item| {
                    if (item.index == focused.index) {
                        if (item.boxes.len > 0) max_scroll = item.boxes[0].max;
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

    /// Scrolls to the user prompt above the top of the view, or above the focused item.
    pub fn prevPrompt(self: *View, transcript: *const transcripts.Transcript) void {
        const scroll = &self.bars.scroll_view.scroll;
        const top = if (self.focus) |focused|
            focused.index
        else
            @as(usize, scroll.top) + @intFromBool(scroll.vertical_offset > 0);
        const items = transcript.items.items;
        var index = @min(top, items.len);
        while (index > 0) {
            index -= 1;
            if (items[index].isUserPrompt()) return self.showPrompt(index);
            if (items[index] == .gap and !items[index].gap.failed) return self.seekPrompt(.prev, index + 1);
        }
        self.scrollToItem(0);
    }

    /// Scrolls to the item at `index`, next to a gap, and continues in
    /// `direction` once the gap's entries are loaded.
    fn seekPrompt(self: *View, direction: Direction, index: usize) void {
        self.scrollToItem(index);
        self.seeking_prompt = direction;
        self.seeking_place = self.scrollPlace();
    }

    /// Scrolls to the user prompt below the top of the view, or below the focused item.
    /// After the last prompt, jumps to the bottom.
    pub fn nextPrompt(self: *View, transcript: *const transcripts.Transcript) void {
        const top = if (self.focus) |focused| focused.index else self.bars.scroll_view.scroll.top;
        self.nextPromptFrom(transcript, top + 1);
    }

    fn nextPromptFrom(self: *View, transcript: *const transcripts.Transcript, first: usize) void {
        const items = transcript.items.items;
        for (items[@min(first, items.len)..], first..) |*item, index| {
            if (item.isUserPrompt()) return self.showPrompt(index);
            if (item.* == .gap and !item.gap.failed) return self.seekPrompt(.next, index);
        }
        self.toBottom();
    }

    fn showPrompt(self: *View, index: usize) void {
        if (self.focus != null) self.focus = .{ .index = index, .group = false };
        self.scrollToItem(index);
    }

    pub fn scrollToItem(self: *View, index: usize) void {
        const scroll = &self.bars.scroll_view.scroll;
        self.follow = false;
        self.held = null;
        self.seeking_prompt = null;
        scroll.top = @intCast(index);
        scroll.vertical_offset = 0;
        scroll.pending_lines = 0;
    }

    /// Records that new transcript output arrived while not following the bottom.
    pub fn noteOutput(self: *View) void {
        if (!self.follow) self.unseen_below = true;
    }

    /// Replaces the scrollbar's compaction marks with empty search marks.
    pub fn beginSearchMarks(self: *View) void {
        self.bars.marks = &.{};
        self.search_marks_active = true;
        self.search_marks.clearRetainingCapacity();
        self.search_mark_hits.clearRetainingCapacity();
    }

    /// Appends a scrollbar mark for search hit `hit_index` at transcript item `item_index`.
    pub fn addSearchMark(
        self: *View,
        item_index: usize,
        hit_index: usize,
        current: bool,
    ) std.mem.Allocator.Error!void {
        const base = if (current) self.theme.search_current else self.theme.search_match;
        const style: vaxis.Style = if (base.bg != .default) .{ .fg = base.bg } else .{ .fg = base.fg };
        try self.search_marks.append(self.row_cache.gpa, .{
            .position = .{ .item = @intCast(item_index) },
            .cell = .{ .char = .{ .grapheme = search_mark, .width = 1 }, .style = style },
        });
        try self.search_mark_hits.append(self.row_cache.gpa, hit_index);
    }

    /// Restores normal compaction marks on the scrollbar.
    pub fn clearSearchMarks(self: *View) void {
        if (!self.search_marks_active and self.clicked_search_hit == null) return;
        self.bars.marks = &.{};
        self.search_marks_active = false;
        self.clicked_search_hit = null;
        self.search_marks.clearRetainingCapacity();
        self.search_mark_hits.clearRetainingCapacity();
    }

    /// Returns and clears the search hit index clicked on the scrollbar, if any.
    pub fn takeClickedSearchHit(self: *View) ?usize {
        const hit = self.clicked_search_hit;
        self.clicked_search_hit = null;
        return hit;
    }

    fn onScrollbarMarkClick(ptr: ?*anyopaque, _: *vxfw.EventContext, index: usize) anyerror!void {
        const self: *View = @ptrCast(@alignCast(ptr orelse return));
        if (!self.search_marks_active) return;
        if (index < self.search_mark_hits.items.len) {
            self.clicked_search_hit = self.search_mark_hits.items[index];
        }
    }

    /// Jumps to the newest output and keeps following it.
    pub fn toBottom(self: *View) void {
        self.selection = null;
        self.pressed = null;
        self.dismissed = false;
        self.focus = null;
        self.seeking_prompt = null;
        self.drawn_place = self.scrollPlace();
        self.bars.scroll_view.scroll.pending_lines = 0;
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

/// The text of the copy command at `index`: its Markdown, or its plain text.
fn copiedText(ctx: *const vxfw.EventContext, index: usize) []const u8 {
    return switch (ctx.cmds.items[index].copy_to_clipboard) {
        .text => |text| text,
        .mime => |copy| copy.items[copy.items.len - 1].data,
    };
}

/// Frees the commands in `ctx`, including the items of its copies.
fn clearCommands(ctx: *vxfw.EventContext) void {
    for (ctx.cmds.items) |cmd| switch (cmd) {
        .copy_to_clipboard => |copy| vxfw.freeClipboardCopy(ctx.alloc, copy),
        else => {},
    };
    ctx.cmds.clearRetainingCapacity();
}

const fake_footer: row_view.Segment = &.{.{ .text = "fake · /tmp" }};

const Draw = struct {
    view: View,
    screen: Screen,
    fixture: Fixture,
    transcript: transcripts.Transcript,
    editor: editors.Editor,

    fn init(self: *Draw, io: std.Io, rows: u16, cols: u16) !void {
        self.transcript = .init(testing.allocator);
        self.editor = .init(testing.allocator);
        self.view = .init(testing.allocator, io);
        self.screen = .init(testing.allocator, io);
        self.screen.footer_rows = &.{&.{fake_footer}};
        try self.fixture.init(rows, cols);
    }

    fn deinit(self: *Draw) void {
        self.view.deinit();
        self.screen.deinit();
        self.transcript.deinit();
        self.editor.deinit();
        self.fixture.deinit();
        self.* = undefined;
    }

    fn redraw(self: *Draw) !void {
        try self.screen.render(self.fixture.win, &.{.{
            .view = &self.view,
            .transcript = &self.transcript,
            .editor = &self.editor,
        }});
    }

    fn setLook(self: *Draw, look: Look) void {
        self.view.setLook(look);
        self.screen.setLook(look);
    }

    fn user(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        const prompt: transcripts.User = .{ .text = copy, .time = 0 };
        self.transcript.appendItem(.{ .user = prompt }) catch unreachable;
    }

    fn assistant(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.appendItem(
            .{ .assistant = .{ .text = .fromOwnedSlice(copy) } },
        ) catch unreachable;
    }

    fn thinking(self: *Draw, text: []const u8) void {
        self.transcript.thinking = .expanded;
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.appendItem(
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
        self.transcript.appendTool(item) catch unreachable;
    }

    fn notice(self: *Draw, kind: protocol.Notice.Kind, text: []const u8) void {
        const item = protocol.Notice.initPlain(testing.allocator, kind, text) catch unreachable;
        self.transcript.appendItem(.{ .notice = item }) catch unreachable;
    }

    fn compaction(self: *Draw) void {
        self.transcript.appendItem(.{ .compaction = .{
            .tokens_before = 100_000,
            .tokens_after = 20_000,
        } }) catch unreachable;
    }
};

test "the marks of a new look replace those drawn before" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 20);
    defer draw_state.deinit();
    draw_state.user("hi");
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "\u{2503} hi");

    var options: tui_options.Options = .{};
    options.marks.user = .{ .span = .{ .text = ">", .style = .{ .role = .accent } } };
    draw_state.setLook(.of(options));
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "> hi");
    try testing.expectEqual(themes.default.role(.accent).fg, draw_state.fixture.style(0, 0).fg);
}

test "a prompt is plain behind its bar and a reply has clean prose" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 20);
    defer draw_state.deinit();
    draw_state.user("hi");
    draw_state.assistant("pong");

    try draw_state.redraw();

    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "\u{2503} hi");
    try testing.expectEqual(themes.default.user_mark.fg, draw_state.fixture.style(0, 0).fg);
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(2, 0).bg);
    try testing.expect(!draw_state.fixture.style(2, 0).bold);

    // The reply starts after a separator row.
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  pong");
    try testing.expect(!draw_state.fixture.style(2, 2).bold);
}

test "assistant text is plain and thinking is italic" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 20);
    defer draw_state.deinit();
    draw_state.assistant("pong");
    draw_state.thinking("hm");

    try draw_state.redraw();

    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  pong");
    try testing.expect(!draw_state.fixture.style(2, 0).bold);
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(2, 0).bg);
    // the thinking item starts after a separator row
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  hm");
    try testing.expect(draw_state.fixture.style(2, 2).italic);
}

test "open groups dim completed calls and retain background and failure styles" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 24, 34);
    defer draw_state.deinit();
    draw_state.tool("read", "a.txt", .ok, "1 line", "", false);
    draw_state.transcript.items.items[0].tool.job_running = true;
    draw_state.tool("read", "b.txt", .ok, "2 lines", "", false);
    draw_state.tool("read", "c.txt", .ok, "3 lines", "", false);
    draw_state.tool("bash", "false", .failed, "", "boom", false);
    draw_state.transcript.toggleGroup(0);

    try draw_state.redraw();

    try testing.expectEqual(
        Look.default.background.resolve(draw_state.view.builder.now_ms, &.{}).style.fg,
        draw_state.fixture.style(2, 1).fg,
    );
    try testing.expectEqual(themes.default.tool_running_name, draw_state.fixture.style(4, 1));
    try testing.expectEqual(themes.default.tool_running, draw_state.fixture.style(10, 1));
    try testing.expectEqual(themes.default.done.fg, draw_state.fixture.style(2, 2).fg);
    try testing.expect(draw_state.fixture.style(2, 2).dim);
    try testing.expectEqual(themes.default.tool_done_name, draw_state.fixture.style(4, 2));
    try testing.expectEqual(themes.default.tool_done, draw_state.fixture.style(10, 2));
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  \u{2713} read b.txt");
    try testing.expectStringEndsWith(std.mem.trimEnd(u8, try draw_state.fixture.row(2, arena), " "), "2 lines");
    try testing.expectEqual(themes.default.failed.fg, draw_state.fixture.style(2, 4).fg);
    try testing.expectEqual(themes.default.tool_failed_name, draw_state.fixture.style(4, 4));
    try testing.expectEqual(themes.default.tool_failed, draw_state.fixture.style(10, 4));
    try testing.expectEqualStrings("", std.mem.trimEnd(u8, try draw_state.fixture.row(5, arena), " "));
}

test "a click on a group's row opens the group, and a click on a call opens only that call" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 20, 40);
    defer draw_state.deinit();
    draw_state.transcript.setToolGroupMin(2);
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
    defer clearCommands(&ctx);
    try draw_state.redraw();
    try draw_state.view.hitTest(testing.allocator, .{ .row = 0, .col = 4 }, &hits);
    const group_hit = hits.items[hits.items.len - 1];
    try group_hit.widget.handleEvent(
        &ctx,
        .{ .mouse = .{
            .row = @intCast(group_hit.local.row),
            .col = @intCast(group_hit.local.col),
            .button = .left,
            .mods = .{},
            .type = .release,
        } },
    );
    try testing.expect(items[0].tool.group_open);
    try testing.expect(!items[0].tool.open);

    hits.clearRetainingCapacity();
    try draw_state.redraw();
    try draw_state.view.hitTest(testing.allocator, .{ .row = 1, .col = 6 }, &hits);
    try testing.expect(hits.items.len > 0);
    const target = hits.items[hits.items.len - 1];
    ctx.redraw = false;
    try target.widget.handleEvent(
        &ctx,
        .{ .mouse = .{
            .row = @intCast(target.local.row),
            .col = @intCast(target.local.col),
            .button = .left,
            .mods = .{},
            .type = .release,
        } },
    );

    try testing.expect(ctx.redraw);
    try testing.expect(items[0].tool.open);
    try testing.expect(!items[1].tool.open);

    // A press or a right button must not toggle.
    try target.widget.handleEvent(
        &ctx,
        .{ .mouse = .{
            .row = @intCast(target.local.row),
            .col = @intCast(target.local.col),
            .button = .left,
            .mods = .{},
            .type = .press,
        } },
    );
    try target.widget.handleEvent(
        &ctx,
        .{ .mouse = .{
            .row = @intCast(target.local.row),
            .col = @intCast(target.local.col),
            .button = .right,
            .mods = .{},
            .type = .release,
        } },
    );
    try testing.expect(items[0].tool.open);
}

test "hitTest after setLook does not walk cleared memo surfaces" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 20, 40);
    defer draw_state.deinit();
    draw_state.assistant("hello world");
    try draw_state.redraw();
    try testing.expect(draw_state.view.last != null);

    draw_state.setLook(draw_state.view.look);
    try testing.expect(draw_state.view.last == null);

    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(testing.allocator);
    try draw_state.view.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
}

test "screen hitTest skips stale frame after memo clear, prepend, or transcript change" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 20, 40);
    defer draw_state.deinit();
    draw_state.assistant("hello world");
    try draw_state.redraw();

    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(testing.allocator);
    try draw_state.screen.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expect(hits.items.len > 0);

    draw_state.view.clearMemo();
    hits.clearRetainingCapacity();
    try draw_state.view.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
    try draw_state.screen.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);

    try draw_state.redraw();
    draw_state.view.spliced(&draw_state.transcript, .{ .index = 0, .removed = 0, .inserted = 1 });
    hits.clearRetainingCapacity();
    try draw_state.screen.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);

    try draw_state.redraw();
    draw_state.assistant("more text");
    hits.clearRetainingCapacity();
    try draw_state.view.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
    try draw_state.screen.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
}

test "a drawn item shows its changes in the next frame" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 40);
    defer draw_state.deinit();
    draw_state.tool("bash", "echo hi", .ok, "1.23s", "hi", false);
    draw_state.assistant("po");
    try draw_state.redraw();

    draw_state.transcript.toggleItem(0);
    try draw_state.transcript.items.items[1].assistant.text.appendSlice(testing.allocator, "ng");
    try draw_state.redraw();

    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "    \u{2502} hi ");
    try testing.expectStringStartsWith(try draw_state.fixture.row(5, arena), "  pong");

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
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "    \u{2502} ho ");
}

test "a collapsed call shows its summary and hides the output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 40);
    defer draw_state.deinit();
    draw_state.tool("bash", "echo hi", .ok, "1.23s", "hi\n[exit code 0, elapsed 1.23s]", false);

    try draw_state.redraw();

    const row = try draw_state.fixture.row(0, arena);
    try testing.expectStringStartsWith(row, "  \u{2713} bash echo hi");
    try testing.expectStringEndsWith(std.mem.trimEnd(u8, row, " "), "1.23s ▸");
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(1, arena), "hi") == null);
}

test "notices are red for errors and yellow when interrupted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 20);
    defer draw_state.deinit();
    draw_state.notice(.err, "bad");
    draw_state.notice(.warning, "stop");

    try draw_state.redraw();

    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  bad");
    try testing.expectEqual(@as(u8, 1), draw_state.fixture.style(2, 0).fg.index);
    try testing.expectEqual(@as(u8, 3), draw_state.fixture.style(2, 2).fg.index);
}

test "retry notice renders wrapped in warning style and clears when null" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 26);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 11);
    defer draw_state.deinit();
    draw_state.assistant("\u{4f60}\u{597d}\u{4e16}\u{754c}\u{4f60}\u{597d}");

    try draw_state.redraw();

    const first = try draw_state.fixture.row(0, arena);
    try testing.expectStringStartsWith(first, "  \u{4f60}");
    try testing.expectEqual(@as(u8, 2), draw_state.fixture.win.readCell(2, 0).?.char.width);
    // four wide glyphs per eight column row, behind the mark and left of the scrollbar
    const second = try draw_state.fixture.row(1, arena);
    try testing.expectStringStartsWith(second, "  \u{4f60}");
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

test "queued prompts render in full with queued gutter bars, dim italic text, and hints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 16, 40);
    defer draw_state.deinit();
    draw_state.view.queued = &.{
        .{ .ref = 1, .message = .{ .prompt = .{ .text = "first\nmore" } } },
        .{
            .ref = 2,
            .message = .{ .prompt = .{
                .text = "[image #1 png 1 KB]\nsecond",
                .occurrences = &.{.{ .range = .{ .start = 0, .end = 19 }, .payload = 0 }},
                .payloads = &.{.{ .image = .{ .media_type = "image/png", .data = "" } }},
            } },
            .pictures = &.{.{ .id = 7, .width = 10, .height = 20 }},
        },
    };
    draw_state.view.queued_hints = &.{.{ .name = "recall", .label = "edit", .key = "alt+up" }};

    try draw_state.redraw();

    var line: u16 = 0;
    while (line < 16 and !std.mem.startsWith(u8, try draw_state.fixture.row(line, arena), "\u{2503} first ")) {
        line += 1;
    }
    try testing.expect(line + 6 < 16);
    try testing.expectStringStartsWith(try draw_state.fixture.row(line + 1, arena), "\u{2503} more ");
    try testing.expect(draw_state.fixture.imageAt(2, line + 3) != null);
    try testing.expectStringStartsWith(try draw_state.fixture.row(line + 4, arena), "\u{2503} second ");
    try testing.expectEqualStrings("", std.mem.trim(u8, try draw_state.fixture.row(line + 5, arena), " "));
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(line + 6, arena), "alt+up edit") != null);

    try testing.expectEqual(themes.default.queued.fg, draw_state.fixture.style(0, line).fg);
    try testing.expectEqual(themes.default.queued.fg, draw_state.fixture.style(0, line + 1).fg);
    try testing.expect(draw_state.fixture.style(2, line).dim);
    try testing.expect(draw_state.fixture.style(2, line).italic);
    try testing.expect(draw_state.fixture.style(2, line + 1).dim);
    try testing.expect(draw_state.fixture.style(2, line + 1).italic);
    try testing.expectEqual(themes.default.queued.fg, draw_state.fixture.style(0, line + 3).fg);
    try testing.expectEqual(themes.default.queued.fg, draw_state.fixture.style(0, line + 4).fg);
    try testing.expect(draw_state.fixture.style(2, line + 4).dim);
    try testing.expect(draw_state.fixture.style(2, line + 4).italic);
}

test "the status rows show borders, the spinner and the footer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 40);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;

    try draw_state.redraw();

    // footer, prompt bottom border, prompt row, prompt top border
    try testing.expectStringStartsWith(try draw_state.fixture.row(9, arena), "fake · /tmp");
    try testing.expectEqualStrings(try rule(arena, 40), try draw_state.fixture.row(8, arena));
    try testing.expectStringStartsWith(try draw_state.fixture.row(7, arena), "hi");
    try testing.expectEqualStrings(try rule(arena, 40), try draw_state.fixture.row(6, arena));
    try testing.expectEqual(themes.default.footer.fg, draw_state.fixture.style(0, 9).fg);
    try testing.expectEqual(themes.default.editor_border.fg, draw_state.fixture.style(0, 8).fg);
}

test "prompt borders render segments over a rule with spinner frames" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 40);
    defer draw_state.deinit();
    const working: row_view.Segment = &.{
        .{ .text = " " },
        .{ .text = "*", .animation = .{ .frames = 100 } },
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 40);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;
    draw_state.screen.footer_rows = &.{};

    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(9, arena), "────");
    try testing.expectStringStartsWith(try draw_state.fixture.row(8, arena), "hi");
    try testing.expectStringStartsWith(try draw_state.fixture.row(7, arena), "────");
}

test "footer distributes one, two or three segments evenly across a row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 20);
    defer draw_state.deinit();

    draw_state.screen.footer_rows = try footerRows(arena, &.{&.{"left"}});
    try draw_state.redraw();
    try testing.expectEqualStrings("left                ", try draw_state.fixture.row(9, arena));

    draw_state.screen.footer_rows = try footerRows(arena, &.{&.{ "left", "right" }});
    try draw_state.redraw();
    try testing.expectEqualStrings("left           right", try draw_state.fixture.row(9, arena));

    // An empty segment keeps its place.
    draw_state.screen.footer_rows = try footerRows(arena, &.{&.{ "", "right" }});
    try draw_state.redraw();
    try testing.expectEqualStrings("               right", try draw_state.fixture.row(9, arena));
    draw_state.screen.footer_rows = try footerRows(arena, &.{&.{ "ab", "cd", "ef" }});
    try draw_state.redraw();
    try testing.expectEqualStrings("ab       cd       ef", try draw_state.fixture.row(9, arena));

    // Room that does not divide goes to the first gaps.
    draw_state.screen.footer_rows = try footerRows(arena, &.{&.{ "abc", "cd", "ef" }});
    try draw_state.redraw();
    try testing.expectEqualStrings("abc       cd      ef", try draw_state.fixture.row(9, arena));
}

test "each row of the footer is a row of the screen below the prompt" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 30);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;
    draw_state.screen.footer_rows = try footerRows(arena, &.{ &.{ "one", "two" }, &.{"second"}, &.{} });

    try draw_state.redraw();

    try testing.expectStringStartsWith(try draw_state.fixture.row(5, arena), "hi");
    try testing.expectStringStartsWith(try draw_state.fixture.row(6, arena), "────");
    try testing.expectEqualStrings("one                        two", try draw_state.fixture.row(7, arena));
    try testing.expectEqualStrings("second", std.mem.trimEnd(u8, try draw_state.fixture.row(8, arena), " "));
    try testing.expectEqualStrings("", std.mem.trimEnd(u8, try draw_state.fixture.row(9, arena), " "));
}

test "a window too short for every row of the footer keeps the prompt and shows the first row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 5, 20);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;
    draw_state.screen.footer_rows = try footerRows(arena, &.{ &.{"one"}, &.{"two"}, &.{"three"}, &.{"four"} });

    try draw_state.redraw();

    try testing.expectStringStartsWith(try draw_state.fixture.row(1, arena), "────");
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "hi");
    try testing.expectStringStartsWith(try draw_state.fixture.row(4, arena), "one");
}

test "footer span uses its role style and segments show only their first line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 20);
    defer draw_state.deinit();
    const segments = try arena.alloc(row_view.Segment, 2);
    segments[0] = &.{.{ .text = "left\nbelow" }};
    segments[1] = &.{ .{ .text = "$1 " }, .{ .text = "95%", .style = .{ .role = .err, .bold = true } } };
    draw_state.screen.footer_rows = &.{segments};

    try draw_state.redraw();

    try testing.expectEqualStrings("left          $1 95%", try draw_state.fixture.row(9, arena));
    try testing.expectEqual(themes.default.role(.err).fg, draw_state.fixture.style(19, 9).fg);
    try testing.expect(draw_state.fixture.style(19, 9).bold);
    try testing.expectEqual(themes.default.footer.fg, draw_state.fixture.style(15, 9).fg);
}

test "a footer too narrow for its segments leaves out the last ones and cuts the first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 30);
    defer draw_state.deinit();
    draw_state.screen.footer_rows = try footerRows(arena, &.{&.{ "fake · /tmp", "↑12k ↓1.2k", "4.3%/1M" }});

    try draw_state.redraw();
    try testing.expectEqualStrings("fake · /tmp         ↑12k ↓1.2k", try draw_state.fixture.row(9, arena));

    draw_state.screen.footer_rows = try footerRows(
        arena,
        &.{&.{ "a model with a long name · /tmp/and/more", "4.3%/1M" }},
    );
    try draw_state.redraw();
    try testing.expectEqualStrings("a model with a long name · /tm", try draw_state.fixture.row(9, arena));
}

test "an expanded tool shows every line of its output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 20, 20);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]transcripts.State{ .running, .ok }) |state| {
        var draw_state: Draw = undefined;
        try draw_state.init(testing.io, 20, 40);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 20);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);

    draw_state.view.scrollUp(3);
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  one");

    draw_state.view.pageDown();
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  three");
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("four");
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  four");
}

test "a scrollbar at the right shows where the view is once the transcript is taller than it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 20);
    defer draw_state.deinit();
    const thumb = scrollbar_thumb;
    draw_state.assistant("one");
    try draw_state.redraw();
    for (0..draw_state.view.bars.last_frame_size.height) |row| {
        try testing.expect(!std.mem.eql(u8, thumb, draw_state.fixture.win.readCell(19, @intCast(row)).?.char.grapheme));
    }

    for (0..20) |_| draw_state.assistant("more");
    try draw_state.redraw();
    const track = draw_state.view.bars.last_frame_size.height;
    try testing.expectEqualStrings(thumb, draw_state.fixture.win.readCell(19, track - 1).?.char.grapheme);
    try testing.expect(!std.mem.eql(u8, thumb, draw_state.fixture.win.readCell(19, 0).?.char.grapheme));
    try testing.expectEqual(themes.default.scrollbar.fg, draw_state.fixture.style(19, track - 1).fg);

    draw_state.view.scrollUp(100);
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  one");
    try testing.expectEqualStrings(thumb, draw_state.fixture.win.readCell(19, 0).?.char.grapheme);
    try testing.expect(!std.mem.eql(u8, thumb, draw_state.fixture.win.readCell(19, track - 1).?.char.grapheme));
}

test "the scrollbar marks compactions outside the thumb and hides marks when dense" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 14, 20);
    defer draw_state.deinit();
    for (&[_][]const u8{ "one", "two", "three" }) |msg| {
        draw_state.user(msg);
        for (0..10) |_| draw_state.assistant("reply");
    }
    try draw_state.redraw();
    try testing.expectEqual(0, markRows(&draw_state).count());

    var compacted: Draw = undefined;
    try compacted.init(testing.io, 14, 20);
    defer compacted.deinit();
    for (0..3) |_| {
        compacted.compaction();
        for (0..10) |_| compacted.assistant("reply");
    }
    try compacted.redraw();
    const bottom = markRows(&compacted);
    try testing.expectEqual(3, bottom.count());
    try testing.expect(bottom.isSet(0));
    const row: u16 = @intCast(bottom.findFirstSet() orelse return error.TestUnexpectedResult);
    try testing.expectEqual(themes.default.decoration, compacted.fixture.style(19, row));

    compacted.view.scrollUp(1000);
    try compacted.redraw();
    const top = markRows(&compacted);
    try testing.expectEqual(2, top.count());
    try testing.expect(!top.isSet(0));

    compacted.compaction();
    try compacted.redraw();
    try testing.expectEqual(3, markRows(&compacted).count());

    const track = compacted.view.bars.last_frame_size.height;
    for (0..track) |_| {
        compacted.compaction();
        compacted.assistant("reply");
    }
    try compacted.redraw();
    try testing.expectEqual(0, markRows(&compacted).count());
}

/// The rows of the scrollbar's track that show a mark.
fn markRows(draw_state: *Draw) std.bit_set.Static(64) {
    var rows: std.bit_set.Static(64) = .empty;
    for (0..draw_state.view.bars.last_frame_size.height) |row| {
        const cell = draw_state.fixture.win.readCell(19, @intCast(row)) orelse continue;
        if (std.mem.eql(u8, "\u{2500}", cell.char.grapheme)) rows.set(row);
    }
    return rows;
}

fn thumbRows(draw_state: *Draw) usize {
    var rows: usize = 0;
    for (0..draw_state.view.bars.last_frame_size.height) |row| {
        if (std.mem.eql(
            u8,
            scrollbar_thumb,
            draw_state.fixture.win.readCell(19, @intCast(row)).?.char.grapheme,
        )) rows += 1;
    }
    return rows;
}

test "vector scrollbar paints rounded thumb cells when icons are enabled" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 20);
    defer draw_state.deinit();
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    draw_state.screen.icons = &icons;
    for (0..6) |_| draw_state.assistant("line");
    try draw_state.redraw();

    var image_cells: usize = 0;
    var first_id: ?u32 = null;
    var last_id: ?u32 = null;
    for (0..8) |r| {
        if (draw_state.fixture.imageAt(19, @intCast(r))) |img| {
            image_cells += 1;
            if (first_id == null) first_id = img.img_id;
            last_id = img.img_id;
        }
    }
    try testing.expect(image_cells >= 2);
    try testing.expect(first_id != last_id);
}

test "drawn items are laid out again when icons become available" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 40, 20);
    defer draw_state.deinit();
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    for ([_][]const u8{
        "- [ ] aaaa bbbbb",
        "- [ ] aaaa bbbbbb",
        "- [ ] aaaa bbbbbbb",
        "- [ ] aaaa bbbbbbbb",
        "- [ ] aaaa bbbbbbbbb",
        "- [ ] aaaa bbbbbbbbbb",
    }) |text| draw_state.assistant(text);
    try draw_state.redraw();
    try testing.expectEqual(0, draw_state.fixture.screen.images.entries.items.len);

    draw_state.screen.icons = &icons;
    try draw_state.redraw();
    try testing.expectEqual(0, draw_state.view.row_cache.corrections);
    var checkboxes: usize = 0;
    for (0..40) |row| {
        for (0..19) |col| {
            if (draw_state.fixture.imageAt(@intCast(col), @intCast(row)) != null) checkboxes += 1;
        }
    }
    try testing.expect(checkboxes >= 6);
}

test "the thumb of the scrollbar keeps its height over items of different heights" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 30, 20);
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

test "toBottom clears pending upward scroll so afterMouse keeps follow enabled" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 30);
    defer draw_state.deinit();
    for (0..30) |_| draw_state.assistant("line");
    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);

    draw_state.view.scrollUp(5);
    try testing.expect(draw_state.view.bars.scroll_view.scroll.pending_lines < 0);
    draw_state.view.toBottom();
    draw_state.view.afterMouse();
    try testing.expect(draw_state.view.follow);
    try testing.expectEqual(@as(i17, 0), draw_state.view.bars.scroll_view.scroll.pending_lines);
}

test "a drag over the transcript selects its text in reverse and copies it on release" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 30);
    defer draw_state.deinit();
    draw_state.assistant("hello world");
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer clearCommands(&ctx);
    const root = draw_state.view.widget();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 6, .button = .left, .mods = .{}, .type = .drag } });
    try testing.expect(ctx.redraw);
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(2, 0).reverse and draw_state.fixture.style(6, 0).reverse);
    try testing.expect(!draw_state.fixture.style(0, 0).reverse and !draw_state.fixture.style(7, 0).reverse);

    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 6, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
    const copied = ctx.cmds.items[0].copy_to_clipboard.mime.items;
    try testing.expectEqual(2, copied.len);
    try testing.expectEqualStrings("text/html", copied[0].mime);
    try testing.expectEqualStrings("text/markdown", copied[1].mime);
    try testing.expectEqualStrings("hello", copied[1].data);
    clearCommands(&ctx);

    // A click without a drag clears the selection and copies nothing.
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 3, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 3, .button = .left, .mods = .{}, .type = .release } });
    try draw_state.redraw();
    try testing.expect(!draw_state.fixture.style(2, 0).reverse);
    try testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
}

test "the text regions of a drawn transcript come in the order of their rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 40, 60);
    defer draw_state.deinit();
    var look = draw_state.view.look;
    look.open_call_rows = 3;
    draw_state.setLook(look);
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
    const frame: selections.Frame = try .init(arena, &.{.{ .surface = draw_state.view.last.? }});
    try testing.expect(frame.regions.len > 8);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer clearCommands(&ctx);
    const root = draw_state.view.widget();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 30, .col = 9, .button = .left, .mods = .{}, .type = .drag } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 30, .col = 9, .button = .left, .mods = .{}, .type = .release } });
    try testing.expect(std.mem.find(u8, copiedText(&ctx, 0), "after") != null);
}

test "selection accounts for hidden rows across two attachment boxes" {
    const item: Shown = .{
        .surface = undefined,
        .index = 0,
        .row = 0,
        .col = 0,
        .width = 40,
        .height = 18,
        .boxes = &.{
            .{ .top = 2, .rows = 3, .scroll = 1, .max = 4 },
            .{ .top = 9, .rows = 3, .scroll = 2, .max = 5 },
        },
    };
    for ([_]struct { i32, i32 }{ .{ 11, 17 }, .{ 15, 24 } }) |case| {
        const row, const col = item.wholeRow(case[0], 6);
        try testing.expectEqual(case[1], row);
        const local, const column = item.shownRow(row, col);
        try testing.expectEqual(case[0], local);
        try testing.expectEqual(6, column);
    }
}

test "selection copies the visible rows of a scrolled attachment" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 14, 40);
    defer draw_state.deinit();
    var look = draw_state.view.look;
    look.open_call_rows = 3;
    draw_state.setLook(look);
    const payloads = try testing.allocator.dupe(attachments.AttachmentPayload, &.{
        .{ .reference = .{
            .provider = try testing.allocator.dupe(u8, "file"),
            .value = try testing.allocator.dupe(u8, "notes.txt"),
            .display = try testing.allocator.dupe(u8, "@notes.txt"),
            .content = .{ .text = try testing.allocator.dupe(u8, "one\ntwo\nthree\nfour\nfive\nsix") },
            .mime = try testing.allocator.dupe(u8, "text/plain"),
            .summary = .{ .text = try testing.allocator.dupe(u8, "6 lines") },
        } },
    });
    try draw_state.transcript.addUser(.{
        .text = try testing.allocator.dupe(u8, "check @notes.txt"),
        .payloads = payloads,
    }, false);
    draw_state.transcript.toggleUserAttachment(0, 0);

    try testing.expect(draw_state.transcript.scrollUserAttachment(0, 0, 2));
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer clearCommands(&ctx);
    const root = draw_state.view.widget();
    var mouse: vaxis.Mouse = .{ .row = 4, .col = 2, .button = .left, .mods = .{ .ctrl = true }, .type = .press };
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    mouse.row = 5;
    mouse.col = 15;
    mouse.type = .drag;
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    mouse.type = .release;
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    try testing.expectEqualStrings("three\nfour", copiedText(&ctx, 0));
}

test "ctrl and alt drags select text in a scrolled tool call" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 14, 30);
    defer draw_state.deinit();
    var look = draw_state.view.look;
    look.open_call_rows = 3;
    draw_state.setLook(look);
    draw_state.tool("bash", "seq 6", .ok, "", "1\n2\n3\n4\n5\n6", true);
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer clearCommands(&ctx);
    const root = draw_state.view.widget();
    // The row of the call, the top of the box, then "1", "2" and "3".
    var mouse: vaxis.Mouse = .{ .row = 2, .col = 6, .button = .left, .mods = .{ .ctrl = true }, .type = .press };
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    mouse.row = 3;
    mouse.type = .drag;
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    try testing.expect(draw_state.transcript.items.items[0].tool.open);
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(6, 2).reverse and draw_state.fixture.style(6, 3).reverse);

    // "1" scrolls out of the box, and "2" moves to its first row.
    draw_state.transcript.items.items[0].tool.scroll = 1;
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(6, 2).reverse);
    try testing.expect(!draw_state.fixture.style(6, 3).reverse);

    mouse.type = .release;
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    try testing.expectEqualStrings("1\n2", copiedText(&ctx, 0));

    // Dragging past the bottom of a scrolled last item maps through its box rather than raw height.
    draw_state.view.selection = null;
    draw_state.view.last_press = null;
    draw_state.transcript.items.items[0].tool.scroll = 3;
    try draw_state.redraw();
    clearCommands(&ctx);
    mouse = .{ .row = 2, .col = 6, .button = .left, .mods = .{ .alt = true }, .type = .press };
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    mouse.row = 7;
    mouse.type = .drag;
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    try draw_state.redraw();
    mouse.type = .release;
    try root.captureEvent(&ctx, .{ .mouse = mouse });
    try testing.expect(draw_state.transcript.items.items[0].tool.open);
    try testing.expectEqualStrings("4\n5\n6", copiedText(&ctx, 0));
}

test "a selection from the call of a box into its result copies both" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 14, 30);
    defer draw_state.deinit();
    var look = draw_state.view.look;
    look.open_call_rows = 4;
    draw_state.setLook(look);
    draw_state.tool("bash", "seq 6", .ok, "", "1\n2\n3\n4\n5\n6", true);
    const tool = draw_state.transcript.items.items[0].tool;
    tool.call_expanded = try .init(testing.allocator, &.{.{ .text = "cd src\nseq 6" }});
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer clearCommands(&ctx);
    const root = draw_state.view.widget();
    // The row of the call, the top of the box, "cd src", "seq 6", the line
    // between the parts, then "1" and "2".
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 2, .col = 6, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 6, .col = 6, .button = .left, .mods = .{}, .type = .drag } });
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(6, 2).reverse and draw_state.fixture.style(6, 6).reverse);
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 6, .col = 6, .button = .left, .mods = .{}, .type = .release } });
    const copied = ctx.cmds.items[0].copy_to_clipboard.mime.items;
    try testing.expectEqual(1, copied.len);
    try testing.expectEqualStrings("text/plain", copied[0].mime);
    try testing.expectEqualStrings("cd src\nseq 6\n1\n2", copied[0].data);
}

test "selection tracks text across scrolling and copies off-screen rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 8, 30);
    defer draw_state.deinit();
    for (0..12) |index| draw_state.assistant(try arena.print("line {d}", .{index}));
    draw_state.view.scrollUp(100);
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  line 0");

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer clearCommands(&ctx);
    const root = draw_state.view.widget();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 7, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 8, .button = .left, .mods = .{}, .type = .drag } });
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(7, 0).reverse);

    // The selected text moves up with the view and still shows in reverse.
    draw_state.view.scrollDown(2);
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  line 1");
    try testing.expect(!draw_state.fixture.style(7, 0).reverse);

    draw_state.view.scrollDown(100);
    try draw_state.redraw();
    const last: i16 = @intCast(draw_state.view.viewport - 1);
    try testing.expectStringStartsWith(try draw_state.fixture.row(@intCast(last), arena), "  line 11");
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
        copiedText(&ctx, 0),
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
    try draw_state.init(testing.io, 8, 30);
    defer draw_state.deinit();
    draw_state.assistant("alpha beta gamma");
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer clearCommands(&ctx);
    const root = draw_state.view.widget();
    const press: vaxis.Mouse = .{ .row = 0, .col = 9, .button = .left, .mods = .{}, .type = .press };
    var release = press;
    release.type = .release;
    for (0..2) |_| {
        try root.captureEvent(&ctx, .{ .mouse = press });
        try root.captureEvent(&ctx, .{ .mouse = release });
    }
    try testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
    try testing.expectEqualStrings("beta", copiedText(&ctx, 0));
    try draw_state.redraw();
    try testing.expect(draw_state.fixture.style(8, 0).reverse);
    try testing.expect(!draw_state.fixture.style(12, 0).reverse);

    try root.captureEvent(&ctx, .{ .mouse = press });
    try root.captureEvent(&ctx, .{ .mouse = release });
    try testing.expectEqual(@as(usize, 2), ctx.cmds.items.len);
    try testing.expectEqualStrings("alpha beta gamma", copiedText(&ctx, 1));

    try root.captureEvent(&ctx, .{ .mouse = press });
    try root.captureEvent(&ctx, .{ .mouse = release });
    try testing.expectEqual(@as(usize, 3), ctx.cmds.items.len);
    try testing.expectEqualStrings("alpha beta gamma", copiedText(&ctx, 2));
}

test "submitting jumps to the newest output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();
    draw_state.view.scrollUp(3);
    try draw_state.redraw();

    draw_state.view.toBottom();
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  three");
}

test "the view follows a reply taller than the viewport" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    // Two spaces end a line in Markdown.
    draw_state.assistant("a  \nb  \nc  \nd  \ne  \nf");

    try draw_state.redraw();

    // The bottom rows of the tall item are visible and the view keeps following.
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  f");
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("last");
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  last");

    var tall: std.ArrayList(u8) = .empty;
    for (0..20_000) |_| try tall.appendSlice(arena, "a  \n");
    try tall.appendSlice(arena, "end");
    draw_state.assistant(tall.items);
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  end");
}

test "a reply that grows between frames has its rows measured again" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.transcript.apply(.{ .text_delta = try testing.allocator.dupe(u8, "two") });
    try draw_state.redraw();
    const rows = draw_state.view.row_cache.rowsBefore(std.math.maxInt(u32));

    draw_state.transcript.apply(.{ .text_delta = try testing.allocator.dupe(u8, "\n\nthree\n\nfour") });
    try draw_state.redraw();
    try draw_state.redraw();
    try testing.expectEqual(rows + 4, draw_state.view.row_cache.rowsBefore(std.math.maxInt(u32)));
    try testing.expectEqual(0, draw_state.view.row_cache.corrections);
}

test "a scrolled up view keeps its rows and follows again at the bottom" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();

    draw_state.view.scrollUp(2);
    try draw_state.redraw();
    try testing.expect(!draw_state.view.follow);
    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  one");

    draw_state.assistant("four");
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  one");

    draw_state.view.scrollDown(4);
    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("five");
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(2, arena), "  five");
}

test "not-tailing pill appears when scrolled up, highlights on new output, and clears at bottom" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 36);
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
    try testing.expect(std.mem.find(u8, paused_row, "\u{2191} \u{2502} Jump to bottom \u{2502} \u{2193}") != null);
    const paused_style = draw_state.fixture.style(paused_rect.col, paused_rect.row);
    try testing.expect(paused_style.reverse);
    try testing.expectEqual(vaxis.Color.default, paused_style.fg);

    draw_state.assistant("seven");
    draw_state.view.noteOutput();
    try draw_state.redraw();
    const unseen_rect = draw_state.view.pill orelse return error.TestUnexpectedResult;
    try testing.expectEqual((35 - unseen_rect.width) / 2, unseen_rect.col);
    const unseen_row = try draw_state.fixture.row(unseen_rect.row, arena);
    try testing.expect(std.mem.find(u8, unseen_row, "\u{2191} \u{2502} New output \u{2502} \u{2193}") != null);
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
    try testing.expect(std.mem.find(u8, after_row, "\u{2191} \u{2502} New output \u{2502} \u{2193}") != null);
}

test "prompt jumps move between user prompts and return to following output" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 36);
    defer draw_state.deinit();
    const view = &draw_state.view;
    for (&[_][]const u8{ "one", "two", "three" }) |msg| {
        draw_state.user(msg);
        for (0..6) |_| draw_state.assistant("reply");
        if (std.mem.eql(u8, msg, "two")) try draw_state.transcript.appendItem(.{ .user = .{
            .text = try testing.allocator.dupe(u8, "note"),
            .time = 0,
            .from = try testing.allocator.dupe(u8, "agent-2"),
        } });
    }
    try draw_state.redraw();
    try testing.expect(view.follow);

    const scroll = &view.bars.scroll_view.scroll;
    for ([_]u32{ 15, 7, 0, 0 }) |top| {
        view.prevPrompt(&draw_state.transcript);
        try draw_state.redraw();
        try testing.expect(!view.follow);
        try testing.expectEqual(top, scroll.top);
        try testing.expectEqual(0, scroll.vertical_offset);
    }

    view.nextPrompt(&draw_state.transcript);
    try draw_state.redraw();
    try testing.expectEqual(7, scroll.top);
    view.scrollDown(3);
    try draw_state.redraw();
    view.prevPrompt(&draw_state.transcript);
    try draw_state.redraw();
    try testing.expectEqual(7, scroll.top);

    view.nextPrompt(&draw_state.transcript);
    try draw_state.redraw();
    try testing.expectEqual(15, scroll.top);
    view.nextPrompt(&draw_state.transcript);
    try draw_state.redraw();
    try testing.expect(view.follow);
}

test "prompt jumps move the transcript focus" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 36);
    defer draw_state.deinit();
    const view = &draw_state.view;
    for (&[_][]const u8{ "one", "two" }) |msg| {
        draw_state.user(msg);
        for (0..6) |_| draw_state.assistant("reply");
    }
    try draw_state.redraw();
    view.focusItem(10);
    try draw_state.redraw();

    view.prevPrompt(&draw_state.transcript);
    try testing.expectEqual(7, view.focus.?.index);
    view.prevPrompt(&draw_state.transcript);
    try testing.expectEqual(0, view.focus.?.index);
    view.nextPrompt(&draw_state.transcript);
    try testing.expectEqual(7, view.focus.?.index);
}

test "a narrow transcript shows the follow pill without arrows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 20);
    defer draw_state.deinit();
    for (&[_][]const u8{ "one", "two", "three", "four", "five", "six" }) |msg| draw_state.assistant(msg);
    try draw_state.redraw();
    draw_state.view.scrollUp(3);
    try draw_state.redraw();
    const pill = draw_state.view.pill orelse return error.TestUnexpectedResult;
    const row = try draw_state.fixture.row(pill.row, arena_state.allocator());
    try testing.expect(std.mem.find(u8, row, " Jump to bottom ") != null);
    try testing.expect(std.mem.find(u8, row, "\u{2191}") == null);
}

test "a surface shows the follow pill without arrows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 36);
    defer draw_state.deinit();
    draw_state.transcript.document = true;
    for (&[_][]const u8{ "one", "two", "three", "four", "five", "six" }) |msg| draw_state.assistant(msg);
    try draw_state.redraw();
    draw_state.view.scrollUp(3);
    try draw_state.redraw();
    const pill = draw_state.view.pill orelse return error.TestUnexpectedResult;
    const row = try draw_state.fixture.row(pill.row, arena_state.allocator());
    try testing.expect(std.mem.find(u8, row, " Jump to bottom ") != null);
    try testing.expect(std.mem.find(u8, row, "\u{2191}") == null);
}

test "a toast shows as a pill above the follow pill, or in its place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 36);
    defer draw_state.deinit();
    for (&[_][]const u8{ "one", "two", "three", "four", "five", "six" }) |msg| draw_state.assistant(msg);
    draw_state.screen.toast = .{ .text = "Copied" };

    draw_state.view.scrollUp(3);
    try draw_state.redraw();
    const pill = draw_state.view.pill orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(pill.row, arena), "Jump to bottom") != null);
    const above = try draw_state.fixture.row(pill.row - 1, arena);
    try testing.expect(std.mem.find(u8, above, " Copied ") != null);
    const col: u16 = @intCast(std.mem.find(u8, above, "Copied").?);
    try testing.expect(draw_state.fixture.style(col, pill.row - 1).reverse);

    draw_state.view.toBottom();
    try draw_state.redraw();
    try testing.expectEqual(@as(?View.PillRect, null), draw_state.view.pill);
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(pill.row, arena), " Copied ") != null);

    var info: Info = .init(testing.allocator);
    defer info.deinit();
    const fields: [6]Info.Field = @splat(.{ .label = "Id:", .value = "s1" });
    try info.show("Info", &fields, &.{});
    draw_state.screen.info = &info;
    try draw_state.redraw();
    const covered = try draw_state.fixture.row(pill.row, arena);
    try testing.expect(std.mem.find(u8, covered, " Copied ") != null);
    info.close();

    draw_state.screen.toast = null;
    try draw_state.redraw();
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(pill.row, arena), "Copied") == null);
}

test "a toast has the color of its kind" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 36);
    defer draw_state.deinit();
    draw_state.assistant("hello");
    const theme = &draw_state.view.theme;
    for ([_]struct { protocol.Notice.Kind, vaxis.Color }{
        .{ .info, theme.selected.fg },
        .{ .warning, theme.notice_warning.fg },
        .{ .err, theme.notice_error.fg },
    }) |case| {
        const kind, const fg = case;
        draw_state.screen.toast = .{ .kind = kind, .text = "Text" };
        try draw_state.redraw();
        const toast = draw_state.view.toast_pill orelse return error.TestUnexpectedResult;
        const col: u16 = @intCast(toast.origin.col + 1);
        const style = draw_state.fixture.style(col, @intCast(toast.origin.row));
        try testing.expectEqual(fg, style.fg);
        try testing.expectEqual(theme.selected.reverse, style.reverse);
    }
}

test "a toast blends into the background while it fades" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 36);
    defer draw_state.deinit();
    draw_state.assistant("hello");
    const palette: vaxis.Palette = .{ .bg = .{ 0, 0, 0 }, .fg = .{ 200, 200, 200 } };
    draw_state.screen.palette = &palette;
    draw_state.fixture.screen.palette = .{ .bg = palette.bg, .fg = palette.fg };
    draw_state.view.theme.selected = .{ .fg = .{ .rgb = .{ 200, 100, 0 } }, .bg = .{ .rgb = .{ 40, 80, 120 } } };
    for ([_]struct { f32, [3]u8, [3]u8 }{
        .{ 0.5, .{ 100, 50, 0 }, .{ 20, 40, 60 } },
        .{ 1, .{ 200, 100, 0 }, .{ 40, 80, 120 } },
    }) |case| {
        const opacity, const fg, const bg = case;
        var fade: vxfw.Fade = .{
            .child = undefined,
            .current = .{ .duration_ms = 0, .from = opacity, .to = opacity },
        };
        draw_state.screen.toast = .{ .text = "Text", .fade = &fade };
        try draw_state.redraw();
        const toast = draw_state.view.toast_pill orelse return error.TestUnexpectedResult;
        const style = draw_state.fixture.style(@intCast(toast.origin.col + 1), @intCast(toast.origin.row));
        try testing.expectEqual(vaxis.Color{ .rgb = fg }, style.fg);
        try testing.expectEqual(vaxis.Color{ .rgb = bg }, style.bg);
    }
}

test "not-tailing pill renders rounded vector endcaps when icons are enabled" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 36);
    defer draw_state.deinit();
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    draw_state.screen.icons = &icons;
    for (&[_][]const u8{ "one", "two", "three", "four", "five", "six" }) |msg| draw_state.assistant(msg);

    try draw_state.redraw();
    draw_state.view.scrollUp(3);
    try draw_state.redraw();
    const rect = draw_state.view.pill orelse return error.TestUnexpectedResult;
    const left_cell = draw_state.fixture.screen.readCell(rect.col, rect.row).?;
    const arrow_cell = draw_state.fixture.screen.readCell(rect.col + 2, rect.row).?;
    const right_cell = draw_state.fixture.screen.readCell(rect.col + rect.width - 1, rect.row).?;
    try testing.expect(draw_state.fixture.imageAt(rect.col, rect.row) != null);
    try testing.expect(draw_state.fixture.imageAt(rect.col + 2, rect.row) != null);
    try testing.expect(draw_state.fixture.imageAt(rect.col + rect.width - 4, rect.row) != null);
    try testing.expect(draw_state.fixture.imageAt(rect.col + rect.width - 1, rect.row) != null);
    try testing.expect(!left_cell.style.reverse);
    try testing.expect(!right_cell.style.reverse);
    try testing.expect(arrow_cell.style.reverse);
    const left_image = draw_state.fixture.imageAt(rect.col, rect.row).?;
    const right_image = draw_state.fixture.imageAt(rect.col + rect.width - 1, rect.row).?;
    try testing.expect(left_image.img_id != right_image.img_id);
}

test "a twenty line prompt draws eight rows and keeps the transcript height" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 20, 20);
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
    try testing.expectStringStartsWith(try draw_state.fixture.row(19, arena), "fake · /tmp");
    try testing.expectStringStartsWith(try draw_state.fixture.row(18, arena), "────");
    try testing.expectStringStartsWith(try draw_state.fixture.row(17, arena), "l19");
    try testing.expectStringStartsWith(try draw_state.fixture.row(10, arena), "l12");
    try testing.expectStringStartsWith(try draw_state.fixture.row(9, arena), "────");
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(8, arena), "─") == null);
}

test "the prompt wraps by the width method of the screen" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 8);
    defer draw_state.deinit();
    draw_state.fixture.screen.width_method = .unicode;
    try draw_state.editor.insert("❤️👩‍🚀👩‍🚀a");

    try draw_state.redraw();

    try testing.expectStringStartsWith(try draw_state.fixture.row(6, arena), "────");
    try testing.expectEqualStrings("a", draw_state.fixture.screen.readCell(6, 7).?.char.grapheme);
}

test "dialogs draw on a narrow screen" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 3);
    defer draw_state.deinit();
    var set: dialog_view.Dialogs = .init(testing.allocator);
    defer set.deinit();
    draw_state.screen.dialogs = &set;
    const block: content.Block = try .init(testing.allocator, &.{.{ .text = "Really go on?" }});
    defer block.deinit(testing.allocator);
    const shown = [_]dialog_view.Dialog{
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

test "a docked core dialog sits above the footer, hides the editor, and leaves the transcript visible" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 24, 60);
    defer draw_state.deinit();
    draw_state.assistant("Important context above the question");
    draw_state.screen.footer_rows = try footerRows(arena, &.{&.{"footer bar"}});
    try draw_state.editor.insert("hidden draft");

    var set: dialog_view.Dialogs = .init(testing.allocator);
    defer set.deinit();
    draw_state.screen.dialogs = &set;
    const block: content.Block = try .init(testing.allocator, &.{.{ .text = "Choose an option:" }});
    defer block.deinit(testing.allocator);
    try set.show(try (dialog_view.Dialog{
        .id = 1,
        .questions = &.{.{
            .header = "Choice",
            .text = block,
            .options = &.{
                .{ .label = "Alpha", .detail = "First option with full wrapped detail text" },
                .{ .label = "Beta", .detail = "Second option" },
            },
        }},
    }).dupe(testing.allocator), .core);

    try draw_state.redraw();

    var context_row: ?u16 = null;
    var dialog_top: ?u16 = null;
    var footer_row: ?u16 = null;
    var saw_draft = false;
    var saw_detail_end = false;
    for (0..24) |idx| {
        const y: u16 = @intCast(idx);
        const line = try draw_state.fixture.row(y, arena);
        if (std.mem.find(u8, line, "Important context") != null) context_row = y;
        if (std.mem.find(u8, line, "? Choice") != null) dialog_top = y;
        if (std.mem.find(u8, line, "footer bar") != null) footer_row = y;
        if (std.mem.find(u8, line, "hidden draft") != null) saw_draft = true;
        if (std.mem.find(u8, line, "detail text") != null) saw_detail_end = true;
    }
    try testing.expect(context_row != null);
    try testing.expect(dialog_top != null);
    try testing.expect(footer_row != null);
    try testing.expect(context_row.? < dialog_top.?);
    try testing.expect(dialog_top.? < footer_row.?);
    try testing.expect(!saw_draft);
    try testing.expect(saw_detail_end);
}

test "a modal dialog clips an underlying displayed image around its bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 30, 120);
    defer draw_state.deinit();

    var header: [24]u8 = undefined;
    @memcpy(header[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, header[8..12], 13, .big);
    @memcpy(header[12..16], "IHDR");
    std.mem.writeInt(u32, header[16..20], 1000, .big);
    std.mem.writeInt(u32, header[20..24], 400, .big);
    var encoded: [32]u8 = undefined;
    const png_b64 = std.base64.standard.Encoder.encode(&encoded, &header);

    const img = try content.imagePart(arena, images.mime_png, png_b64, "Wide preview");
    const parts = try content.dupeBody(testing.allocator, &.{img});
    draw_state.transcript.apply(.{ .display = .{ .parts = parts, .time = 1 } });

    var set: dialog_view.Dialogs = .init(testing.allocator);
    defer set.deinit();
    draw_state.screen.dialogs = &set;
    try set.show(try (dialog_view.Dialog{
        .id = 2,
        .questions = &.{.{
            .placeholder = "Search commands\u{2026}",
            .options = &.{
                .{ .label = "Open web UI" },
                .{ .label = "Switch model" },
            },
        }},
    }).dupe(testing.allocator), .command_palette);

    try draw_state.redraw();

    const bounds = set.modal_bounds.?;
    var saw_left = false;
    var saw_right = false;
    const screen = &draw_state.fixture.screen;
    const frame = try screen.images.frame(screen.buf, screen.width, false);
    for (frame.pieces) |piece| {
        if (piece.row + piece.rows <= bounds.row_start or piece.row >= bounds.row_end) continue;
        const left = piece.col + piece.cols <= bounds.col_start;
        const right = piece.col >= bounds.col_end;
        try testing.expect(left or right);
        saw_left = saw_left or left;
        saw_right = saw_right or right;
    }
    try testing.expect(saw_left);
    try testing.expect(saw_right);
}

test "an image shows behind the rounded ends of a pill" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 14, 120);
    defer draw_state.deinit();
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    draw_state.screen.icons = &icons;

    var header: [24]u8 = undefined;
    @memcpy(header[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, header[8..12], 13, .big);
    @memcpy(header[12..16], "IHDR");
    std.mem.writeInt(u32, header[16..20], 1000, .big);
    std.mem.writeInt(u32, header[20..24], 800, .big);
    var encoded: [32]u8 = undefined;
    const png_b64 = std.base64.standard.Encoder.encode(&encoded, &header);
    const img = try content.imagePart(arena, images.mime_png, png_b64, "Tall preview");
    const parts = try content.dupeBody(testing.allocator, &.{img});
    draw_state.transcript.apply(.{ .display = .{ .parts = parts, .time = 1 } });
    draw_state.assistant("one");

    try draw_state.redraw();
    draw_state.view.scrollUp(8);
    try draw_state.redraw();

    const pill = draw_state.view.pill orelse return error.TestUnexpectedResult;
    const screen = &draw_state.fixture.screen;
    const frame = try screen.images.frame(screen.buf, screen.width, false);
    for ([_]usize{ pill.col, pill.col + pill.width - 1 }) |col| {
        var count: usize = 0;
        for (frame.pieces) |piece| count += @intFromBool(pieceCovers(piece, col, pill.row));
        try testing.expectEqual(2, count);
    }
}

fn pieceCovers(piece: vaxis.ImageList.Piece, col: usize, row: usize) bool {
    return row >= piece.row and row < piece.row + piece.rows and col >= piece.col and col < piece.col + piece.cols;
}

test "a picture shows behind a popup's border and not over its title" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 30, 120);
    defer draw_state.deinit();
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    draw_state.screen.icons = &icons;
    const palette: vaxis.Palette = .{ .bg = .{ 1, 2, 3 } };
    draw_state.screen.palette = &palette;

    var header: [24]u8 = undefined;
    @memcpy(header[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, header[8..12], 13, .big);
    @memcpy(header[12..16], "IHDR");
    std.mem.writeInt(u32, header[16..20], 1000, .big);
    std.mem.writeInt(u32, header[20..24], 400, .big);
    var encoded: [32]u8 = undefined;
    const png_b64 = std.base64.standard.Encoder.encode(&encoded, &header);
    const img = try content.imagePart(arena, images.mime_png, png_b64, "Wide preview");
    const parts = try content.dupeBody(testing.allocator, &.{img});
    draw_state.transcript.apply(.{ .display = .{ .parts = parts, .time = 1 } });

    var set: dialog_view.Dialogs = .init(testing.allocator);
    defer set.deinit();
    set.icons = &icons;
    set.palette = &palette;
    var info: Info = .init(testing.allocator);
    defer info.deinit();
    const Popup = enum { dialog, info, key_hints };
    for (std.enums.values(Popup)) |popup| {
        switch (popup) {
            .dialog => {
                draw_state.screen.dialogs = &set;
                try set.show(try (dialog_view.Dialog{
                    .id = 2,
                    .questions = &.{.{ .header = "Title", .options = &.{.{ .label = "One" }} }},
                }).dupe(testing.allocator), .command_palette);
            },
            .info => {
                draw_state.screen.dialogs = null;
                draw_state.screen.info = &info;
                try info.show("Title", &.{.{ .label = "Name:", .value = "One" }}, &.{});
            },
            .key_hints => {
                draw_state.screen.info = null;
                draw_state.screen.key_hints_prefix = "Title";
                draw_state.screen.key_hints = &.{
                    .{ .key = "a", .label = "The first long label" },
                    .{ .key = "b", .label = "The second long label" },
                    .{ .key = "c", .label = "The third long label" },
                };
            },
        }
        try draw_state.redraw();

        const screen = &draw_state.fixture.screen;
        const frame = try screen.images.frame(screen.buf, screen.width, false);
        var raised: usize = 0;
        for (frame.pieces) |piece| raised += @intFromBool(piece.z_index > 0);
        try testing.expect(raised > 0);
        const row, const col = for (0..30) |row| {
            const text = try draw_state.fixture.row(@intCast(row), arena);
            const at = std.mem.find(u8, text, "Title") orelse continue;
            break .{ row, try std.unicode.utf8CountCodepoints(text[0..at]) };
        } else return error.TestUnexpectedResult;
        for (frame.pieces) |piece| for (col..col + "Title".len) |c| {
            try testing.expect(!pieceCovers(piece, c, row));
        };
        for ([_]usize{ col - 3, col - 2 }) |border_col| {
            const segment = for (frame.pieces) |piece| {
                if (piece.cols == 1 and pieceCovers(piece, border_col, row)) break true;
            } else false;
            try testing.expect(segment);
        }
        if (popup != .key_hints) {
            for (frame.pieces) |piece| {
                if (piece.z_index != 0) continue;
                for (row + 1..row + 4) |inner_row| {
                    try testing.expect(!pieceCovers(piece, col, inner_row));
                }
            }
        }
    }
}

test "selection highlight does not paint over popups or pills" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 24, 90);
    defer draw_state.deinit();

    const canvas_bg: vaxis.Color = .{ .rgb = .{ 0x2e, 0x34, 0x40 } };
    const selection_bg: vaxis.Color = .{ .rgb = .{ 0x43, 0x4c, 0x5e } };
    var look: Look = .default;
    look.theme.roles.set(.normal, .{ .fg = .{ .rgb = .{ 0xd8, 0xde, 0xe9 } }, .bg = canvas_bg });
    look.theme.selection = .{ .bg = selection_bg };
    draw_state.screen.setLook(look);
    draw_state.view.setLook(look);

    var lines: std.ArrayList(u8) = .empty;
    for (0..26) |idx| {
        if (idx > 0) try lines.appendSlice(arena, "  \n");
        try lines.print(
            arena,
            "row {d:0>2} aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            .{idx},
        );
    }
    draw_state.assistant(lines.items);
    draw_state.view.scrollUp(100);
    try draw_state.redraw();

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .phase = .capturing, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer clearCommands(&ctx);
    const root = draw_state.view.widget();
    try root.captureEvent(&ctx, .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .mods = .{}, .type = .press } });
    try root.captureEvent(&ctx, .{ .mouse = .{
        .row = @intCast(draw_state.view.viewport - 1),
        .col = 75,
        .button = .left,
        .mods = .{},
        .type = .drag,
    } });
    try root.captureEvent(&ctx, .{ .mouse = .{
        .row = @intCast(draw_state.view.viewport - 1),
        .col = 75,
        .button = .left,
        .mods = .{},
        .type = .release,
    } });
    try draw_state.redraw();

    try testing.expectEqual(selection_bg, draw_state.fixture.style(10, 0).bg);
    try testing.expectEqual(selection_bg, draw_state.fixture.style(40, 10).bg);
    if (draw_state.view.pill) |pill| {
        try testing.expect(!std.meta.eql(draw_state.fixture.style(pill.col + 1, pill.row).bg, selection_bg));
    } else return error.TestUnexpectedResult;

    var info: Info = .init(testing.allocator);
    defer info.deinit();
    try info.show("Session info", &.{
        .{ .label = "Session:", .value = "20261223T150811-83ab13f7" },
        .{ .label = "Model:", .value = "claude-opus-5-6" },
    }, &.{});
    draw_state.screen.info = &info;
    try draw_state.redraw();

    const info_row, const info_col = for (0..24) |row| {
        const text = try draw_state.fixture.row(@intCast(row), arena);
        const at = std.mem.find(u8, text, "Session info") orelse continue;
        break .{ @as(u16, @intCast(row)), @as(u16, @intCast(try std.unicode.utf8CountCodepoints(text[0..at]))) };
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(selection_bg, draw_state.fixture.style(10, 0).bg);
    for (0..3) |dy| {
        try testing.expectEqual(canvas_bg, draw_state.fixture.style(info_col, info_row + @as(u16, @intCast(dy))).bg);
    }
    draw_state.screen.info = null;

    var set: dialog_view.Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try (dialog_view.Dialog{
        .id = 1,
        .questions = &.{.{ .header = "Pick one", .options = &.{ .{ .label = "Alpha" }, .{ .label = "Beta" } } }},
    }).dupe(testing.allocator), .command_palette);
    draw_state.screen.dialogs = &set;
    try draw_state.redraw();
    const dlg_row, const dlg_col = for (0..24) |row| {
        const text = try draw_state.fixture.row(@intCast(row), arena);
        const at = std.mem.find(u8, text, "Pick one") orelse continue;
        break .{ @as(u16, @intCast(row)), @as(u16, @intCast(try std.unicode.utf8CountCodepoints(text[0..at]))) };
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(canvas_bg, draw_state.fixture.style(dlg_col, dlg_row).bg);
    draw_state.screen.dialogs = null;

    draw_state.screen.key_hints_prefix = "Prefix";
    draw_state.screen.key_hints = &.{
        .{ .key = "a", .label = "Action alpha" },
        .{ .key = "b", .label = "Action beta" },
    };
    try draw_state.redraw();
    const hint_row, const hint_col = for (0..24) |row| {
        const text = try draw_state.fixture.row(@intCast(row), arena);
        const at = std.mem.find(u8, text, "Action alpha") orelse continue;
        break .{ @as(u16, @intCast(row)), @as(u16, @intCast(try std.unicode.utf8CountCodepoints(text[0..at]))) };
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(canvas_bg, draw_state.fixture.style(hint_col, hint_row).bg);
    draw_state.screen.key_hints = &.{};

    draw_state.screen.toast = .{ .text = "Copied" };
    try draw_state.redraw();
    const toast_row, const toast_col = for (0..24) |row| {
        const text = try draw_state.fixture.row(@intCast(row), arena);
        const at = std.mem.find(u8, text, "Copied") orelse continue;
        break .{ @as(u16, @intCast(row)), @as(u16, @intCast(try std.unicode.utf8CountCodepoints(text[0..at]))) };
    } else return error.TestUnexpectedResult;
    try testing.expect(!std.meta.eql(draw_state.fixture.style(toast_col, toast_row).bg, selection_bg));
    draw_state.screen.toast = null;
}

test "a screen with more than 65535 cells draws" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 220, 300);
    defer draw_state.deinit();
    draw_state.assistant("hello");

    try draw_state.redraw();

    try testing.expectStringStartsWith(try draw_state.fixture.row(0, arena), "  hello");
    try testing.expectStringStartsWith(try draw_state.fixture.row(219, arena), "fake · /tmp");
}

test "the terminal cursor is at the prompt's cursor" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 20);
    defer draw_state.deinit();
    try draw_state.editor.insert("a");
    try draw_state.editor.newline();
    try draw_state.editor.insert("bc");

    try draw_state.redraw();

    try testing.expect(draw_state.fixture.screen.cursor_vis);
    try testing.expectEqual(@as(u16, 7), draw_state.fixture.screen.cursor.row);
    try testing.expectEqual(@as(u16, 2), draw_state.fixture.screen.cursor.col);
}

test "rows that the prompt gives back to the transcript are blank" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 20);
    defer draw_state.deinit();
    try draw_state.editor.insert("a");
    try draw_state.editor.newline();
    try draw_state.editor.insert("b");
    try draw_state.editor.newline();
    try draw_state.editor.insert("c");
    try draw_state.redraw();
    try testing.expectStringStartsWith(try draw_state.fixture.row(5, arena), "a");

    draw_state.editor.clear();
    try draw_state.redraw();

    // prompt rows 5-7 shrink to row 7, so row 4 is a transcript row again and row 5 is the padding
    const blank: [20]u8 = @splat(' ');
    for ([_]u16{ 4, 5 }) |line| {
        try testing.expectEqualStrings(&blank, try draw_state.fixture.row(line, arena));
    }
}

test "the prompt draws the visible rows and places the cursor" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var editor: editors.Editor = .init(testing.allocator);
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
        .now = .zero,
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
        .now = .zero,
        .cell_size = .{},
    });
    try testing.expectEqual(vaxis.Cell.CursorShape.block, blocked.cursor.?.shape);
}

test "a row that fills the width at the end of the text moves the cursor to a new row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var editor: editors.Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("abcd");

    const width: u16 = 4;
    try testing.expectEqual(@as(usize, 2), try editor.height(arena, width));
    const prompt: Prompt = .{ .editor = &editor, .rows = 2 };
    const surface = try prompt.widget().draw(.{
        .arena = arena,
        .min = .{ .width = width, .height = 2 },
        .max = .{ .width = width, .height = 2 },
        .now = .zero,
        .cell_size = .{},
    });

    try testing.expectEqualStrings("d", surface.readCell(3, 0).char.grapheme);
    try testing.expectEqual(@as(u16, 1), surface.cursor.?.row);
    try testing.expectEqual(@as(u16, 0), surface.cursor.?.col);
}

test "toggleFocused toggles a multi-line event and ignores a single-line event" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 10, 40);
    defer draw_state.deinit();

    draw_state.transcript.apply(.{ .post = .{
        .name = try testing.allocator.dupe(u8, "bash"),
        .text = try testing.allocator.dupe(u8, "job 1 ended"),
        .origin = .jig,
        .time = 0,
    } });
    draw_state.transcript.apply(.{ .post = .{
        .name = try testing.allocator.dupe(u8, "read"),
        .text = try testing.allocator.dupe(u8, "job 2 completed\n\nbody line"),
        .origin = .jig,
        .time = 0,
    } });
    try draw_state.redraw();

    draw_state.view.focus = .{ .index = 0 };
    try testing.expect(!draw_state.view.toggleFocused(&draw_state.transcript));
    try testing.expect(!draw_state.transcript.items.items[0].aside.open);

    draw_state.view.focus = .{ .index = 1 };
    try testing.expect(draw_state.view.toggleFocused(&draw_state.transcript));
    try testing.expect(draw_state.transcript.items.items[1].aside.open);
    try testing.expect(draw_state.view.toggleFocused(&draw_state.transcript));
    try testing.expect(!draw_state.transcript.items.items[1].aside.open);
}

test "job rows sit above the editor with one empty row of padding and queued prompts have one row above" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 14, 40);
    defer draw_state.deinit();
    draw_state.assistant("hello");
    const raw_rows = try footerRows(arena, &.{&.{ "#1  bash  build", "5s" }});
    draw_state.view.job_rows = try arena.dupe(View.JobRow, &.{.{ .segments = raw_rows[0] }});
    draw_state.view.queued = &.{.{ .ref = 1, .message = .{ .prompt = .{ .text = "queued follow up" } } }};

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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 40);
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
    draw_state.setLook(.of(parsed));
    draw_state.assistant("hello world");
    draw_state.transcript.apply(.{ .notice = try protocol.Notice.initPlain(testing.allocator, .err, "boom") });
    draw_state.screen.footer_rows = try footerRows(arena, &.{&.{"foot"}});
    draw_state.view.selection = .{
        .anchor = .{ .item = 0, .row = 0, .col = 0 },
        .head = .{ .item = 0, .row = 0, .col = 4 },
    };
    try draw_state.redraw();

    const border: vaxis.Color = .{ .rgb = .{ 0x5e, 0x81, 0xac } };
    const footer: vaxis.Color = .{ .rgb = .{ 0x81, 0xa1, 0xc1 } };
    const err_fg: vaxis.Color = .{ .rgb = .{ 0xbf, 0x61, 0x6a } };
    const sel_bg: vaxis.Color = .{ .rgb = .{ 0x43, 0x4c, 0x5e } };

    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(0, 5).bg);
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(8, 0).fg);
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(8, 0).bg);
    try testing.expectEqual(sel_bg, draw_state.fixture.style(2, 0).bg);
    try testing.expect(!draw_state.fixture.style(2, 0).reverse);
    try testing.expectEqual(err_fg, draw_state.fixture.style(2, 2).fg);
    try testing.expectEqual(border, draw_state.fixture.style(0, 8).fg);
    try testing.expectEqual(footer, draw_state.fixture.style(0, 11).fg);

    const indexed = try tui_options.read(
        arena,
        "{\"theme\":{\"roles\":{\"normal\":{\"fg\":7,\"bg\":0}}}}",
        &problem,
    );
    draw_state.setLook(.of(indexed));
    try draw_state.redraw();
    try testing.expectEqual(vaxis.Color{ .index = 0 }, draw_state.fixture.style(0, 5).bg);
    try testing.expectEqual(vaxis.Color{ .index = 7 }, draw_state.fixture.style(8, 0).fg);
    try testing.expectEqual(vaxis.Color{ .index = 0 }, draw_state.fixture.style(8, 0).bg);
}

test "job strip buttons render SVG icons when enabled and fall back to glyphs when disabled" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 40);
    defer draw_state.deinit();

    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 2, .height = 1 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const fallback_open = try draw_state.view.drawJobButton(ctx, 0, .open);
    const fallback_stop = try draw_state.view.drawJobButton(ctx, 0, .stop);
    try testing.expectEqual(null, fallback_open.imageAt(0, 0));
    try testing.expectEqualStrings("\u{2197}", fallback_open.buffer[1].char.grapheme);
    try testing.expectEqual(null, fallback_stop.imageAt(0, 0));
    try testing.expectEqualStrings("\u{25a0}", fallback_stop.buffer[1].char.grapheme);

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    draw_state.view.builder.icons = &icons;

    const svg_open = try draw_state.view.drawJobButton(ctx, 0, .open);
    const svg_stop = try draw_state.view.drawJobButton(ctx, 0, .stop);
    try testing.expect(svg_open.imageAt(0, 0) != null);
    try testing.expect(svg_stop.imageAt(0, 0) != null);
    try testing.expect(svg_open.imageAt(0, 0).?.img_id != svg_stop.imageAt(0, 0).?.img_id);
}

fn foldBody() !content.Body {
    const gpa = testing.allocator;
    return content.dupeBody(gpa, &.{
        .{
            .title = .{ .text = "src" },
            .fold = .expanded,
            .id = "src",
            .parts = &.{
                .{
                    .title = .{ .text = "a.txt" },
                    .fold = .collapsed,
                    .id = "a",
                    .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "alpha" } }} },
                },
                .{
                    .title = .{ .text = "b.txt" },
                    .fold = .collapsed,
                    .id = "b",
                    .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "beta" } }} },
                },
            },
        },
    });
}

fn screenText(draw_state: *Draw, arena: std.mem.Allocator, rows: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..rows) |line| {
        try out.appendSlice(arena, std.mem.trimEnd(u8, try draw_state.fixture.row(@intCast(line), arena), " "));
        try out.append(arena, '\n');
    }
    return out.items;
}

fn expectShown(
    draw_state: *Draw,
    arena: std.mem.Allocator,
    rows: u16,
    shown: []const []const u8,
    hidden: []const []const u8,
) !void {
    try draw_state.redraw();
    const text = try screenText(draw_state, arena, rows);
    errdefer std.debug.print("{s}\n", .{text});
    for (shown) |needle| try testing.expect(std.mem.find(u8, text, needle) != null);
    for (hidden) |needle| try testing.expect(std.mem.find(u8, text, needle) == null);
}

test "focus stops at each foldable part of a surface and toggles it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 20, 40);
    defer draw_state.deinit();
    const body = try foldBody();
    defer content.deinitBody(testing.allocator, body);
    const transcript = &draw_state.transcript;
    const view = &draw_state.view;
    transcript.setSurface("Diff", body, null);

    try expectShown(
        &draw_state,
        arena,
        20,
        &.{ "\u{25be} src", "  \u{25b8} a.txt", "\u{25b8} b.txt" },
        &.{ "alpha", "beta" },
    );
    _ = try view.focusMove(transcript, .first);
    _ = try view.focusMove(transcript, .next);
    _ = try view.focusMove(transcript, .next);
    try testing.expect(view.toggleFocused(transcript));
    try expectShown(&draw_state, arena, 20, &.{ "\u{25be} a.txt", "alpha", "\u{25b8} b.txt" }, &.{"beta"});

    try testing.expectEqualStrings("a.txt\nalpha", (try view.focusedText(transcript, 40, .source)).?);
    _ = try view.focusMove(transcript, .prev);
    try testing.expectEqualStrings(
        "src\na.txt\nalpha\nb.txt\nbeta",
        (try view.focusedText(transcript, 40, .source)).?,
    );
    try testing.expect(view.toggleFocused(transcript));
    try expectShown(&draw_state, arena, 20, &.{"\u{25b8} src"}, &.{ "a.txt", "alpha", "b.txt" });
    try testing.expect(view.toggleFocused(transcript));
    try expectShown(&draw_state, arena, 20, &.{ "alpha", "\u{25b8} b.txt" }, &.{"beta"});
}

test "a surface update keeps open parts open and the first visible part in place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 14, 40);
    defer draw_state.deinit();
    const transcript = &draw_state.transcript;
    const view = &draw_state.view;

    var parts: std.ArrayList(content.Part) = .empty;
    for (0..30) |index| try parts.append(arena, .{
        .title = .{ .text = try arena.print("file {d}.", .{index}) },
        .fold = .collapsed,
        .id = try arena.print("{d}", .{index}),
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "body" } }} },
    });
    transcript.setSurface("Diff", parts.items[2..], null);
    view.follow = false;
    try draw_state.redraw();
    view.scrollDown(6);
    try draw_state.redraw();
    const before = try arena.dupe(u8, try draw_state.fixture.row(0, arena));
    try testing.expect(std.mem.find(u8, before, "file 7.") != null);

    view.holdPlace();
    transcript.setSurface("Diff", parts.items, null);
    try draw_state.redraw();
    try testing.expectEqualStrings(before, try draw_state.fixture.row(0, arena));
}

test "a surface shows the title of its only part unless it repeats the heading" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 40);
    defer draw_state.deinit();

    draw_state.transcript.setSurface("Diff", &.{.{ .title = .{ .text = "No changes" } }}, null);
    try draw_state.redraw();
    try expectShown(&draw_state, arena, 12, &.{ "Diff", "No changes" }, &.{});

    draw_state.transcript.setSurface("Diff", &.{.{
        .title = .{ .text = "Diff" },
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "body" } }} },
    }}, null);
    try draw_state.redraw();
    try testing.expect(std.mem.find(u8, try draw_state.fixture.row(0, arena), "Diff") != null);
    try testing.expectEqualStrings("body", std.mem.trim(u8, try draw_state.fixture.row(1, arena), " "));
}

test "a surface that grows stays at its top" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 12, 40);
    defer draw_state.deinit();
    const lines: [40][2]u8 = @splat("l\n".*);
    const body: content.Body = &.{.{
        .title = .{ .text = "log" },
        .fold = .collapsed,
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = std.mem.asBytes(&lines) } }} },
    }};
    draw_state.transcript.setSurface("Log surface", body, null);
    try draw_state.redraw();
    _ = try draw_state.view.focusMove(&draw_state.transcript, .last);
    try testing.expect(draw_state.view.toggleFocused(&draw_state.transcript));
    draw_state.view.clearFocus();
    try expectShown(&draw_state, arena, 12, &.{ "Log surface", "\u{25be} log" }, &.{});
}

test "focus stops at each foldable part of an open call's result" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 30, 40);
    defer draw_state.deinit();
    const gpa = testing.allocator;
    const transcript = &draw_state.transcript;
    const view = &draw_state.view;
    transcript.apply(.{ .tool_call = .{
        .call_id = try gpa.dupe(u8, "c"),
        .name = try gpa.dupe(u8, "test"),
        .summary = try .init(gpa, &.{.{ .text = "run" }}),
    } });
    transcript.apply(.{ .tool_result = .{
        .call_id = try gpa.dupe(u8, "c"),
        .is_error = false,
        .summary = .{},
        .time = 0,
        .body = try foldBody(),
    } });
    transcript.toggleItem(0);
    try expectShown(&draw_state, arena, 30, &.{ "\u{25be} src", "\u{25b8} a.txt" }, &.{"alpha"});
    _ = try view.focusMove(transcript, .first);
    _ = try view.focusMove(transcript, .next);
    _ = try view.focusMove(transcript, .next);
    try testing.expect(view.toggleFocused(transcript));
    try expectShown(&draw_state, arena, 30, &.{ "\u{25be} a.txt", "alpha" }, &.{"beta"});
}

test "docked job rows inset the scroll view without shortening the scrollbar track" {
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 16, 40);
    defer draw_state.deinit();
    for (0..25) |_| draw_state.user("message");
    try draw_state.redraw();
    try draw_state.redraw();
    const full_track = draw_state.view.bars.last_frame_size.height;
    const full_viewport = draw_state.view.viewport;
    try testing.expectEqual(full_viewport + 1, full_track);
    try testing.expectEqual(@as(u16, 1), draw_state.view.bars.inset.bottom);
    try testing.expectEqual(full_track, draw_state.view.bars.vertical_thumb_bottom_row);

    const job_seg: []const []const row_view.Span = &.{&.{.{ .text = "job running" }}};
    draw_state.view.job_rows = &.{
        .{ .segments = job_seg },
        .{ .segments = job_seg },
        .{ .segments = job_seg },
    };
    try draw_state.redraw();
    try testing.expectEqual(full_viewport - 4, draw_state.view.viewport);
    try testing.expectEqual(@as(u16, 5), draw_state.view.bars.inset.bottom);
    try testing.expectEqual(full_track, draw_state.view.bars.last_frame_size.height);
    try testing.expectEqual(full_track, draw_state.view.bars.vertical_thumb_bottom_row);
}

test "queued prompt hints highlight on hover and report their clicked action" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var draw_state: Draw = undefined;
    try draw_state.init(testing.io, 16, 60);
    defer draw_state.deinit();
    draw_state.view.queued = &.{.{ .ref = 1, .message = .{ .prompt = .{ .text = "queued task" } } }};
    draw_state.view.queued_hints = &.{
        .{ .name = "recall", .label = "Recall queued", .key = "alt+up" },
        .{ .name = "send_now", .label = "Send now", .key = "alt+enter" },
    };
    try draw_state.redraw();

    var hint_row: u16 = 0;
    var recall_col: ?usize = null;
    var send_col: ?usize = null;
    for (0..16) |row| {
        const text = try draw_state.fixture.row(@intCast(row), arena);
        if (std.mem.find(u8, text, "Recall queued")) |col| {
            hint_row = @intCast(row);
            recall_col = col;
            send_col = std.mem.find(u8, text, "Send now");
            break;
        }
    }
    try testing.expect(recall_col != null);
    try testing.expect(send_col != null);
    const send_x: u16 = @intCast(send_col.?);
    const recall_x: u16 = @intCast(recall_col.?);
    try testing.expectEqual(
        @as(?vaxis.Mouse.Shape, .pointer),
        draw_state.screen.mouseShape(.{ .row = hint_row, .col = send_x }),
    );
    try testing.expectEqual(themes.default.role(.hint).fg, draw_state.fixture.style(send_x, hint_row).fg);

    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(testing.allocator);
    try draw_state.screen.hitTest(testing.allocator, .{ .row = hint_row, .col = send_x }, &hits);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    try vxfw.MouseHandler.dispatch(&ctx, hits.items, .{
        .col = @intCast(send_x),
        .row = @intCast(hint_row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    });
    try testing.expectEqual(@as(?usize, 1), draw_state.view.queued_hint_hover);
    try draw_state.redraw();
    try testing.expectEqual(themes.default.focus.fg, draw_state.fixture.style(send_x, hint_row).fg);
    try testing.expectEqual(themes.default.role(.hint).fg, draw_state.fixture.style(recall_x, hint_row).fg);

    hits.clearRetainingCapacity();
    try draw_state.screen.hitTest(testing.allocator, .{ .row = hint_row, .col = send_x }, &hits);
    try vxfw.MouseHandler.dispatch(&ctx, hits.items, .{
        .col = @intCast(send_x),
        .row = @intCast(hint_row),
        .button = .left,
        .mods = .{},
        .type = .release,
    });
    try testing.expectEqualStrings("send_now", draw_state.view.queued_hint_click.?);
}

test "prompt reference annotations use theme reference and reference_unavailable styles" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var editor: editors.Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("hi ");
    try editor.replaceCompletionRange(.{ .start = 3, .end = 3 }, "@a.zig", .{
        .range = .{ .start = 3, .end = 9 },
        .provider = try testing.allocator.dupe(u8, "file"),
        .value = try testing.allocator.dupe(u8, "a.zig"),
        .available = true,
    });
    try editor.insert(" ");
    try editor.replaceCompletionRange(.{ .start = 10, .end = 10 }, "#bad", .{
        .range = .{ .start = 10, .end = 14 },
        .provider = try testing.allocator.dupe(u8, "task"),
        .value = try testing.allocator.dupe(u8, "bad"),
        .available = false,
    });

    var custom = themes.default;
    custom.reference = .{ .fg = .{ .rgb = .{ 0x11, 0x22, 0x33 } } };
    custom.reference_unavailable = .{ .fg = .{ .rgb = .{ 0x44, 0x55, 0x66 } }, .strikethrough = true };
    const prompt: Prompt = .{ .editor = &editor, .rows = 1, .theme = &custom };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{ .width = 20, .height = 1 },
        .max = .{ .width = 20, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
        .now = .zero,
    };
    const surf = try prompt.draw(ctx);
    try testing.expectEqual(custom.reference.fg, surf.buffer[3].style.fg);
    try testing.expectEqual(vaxis.Style.Underline.single, surf.buffer[3].style.ul_style);
    try testing.expectEqual(custom.reference_unavailable.fg, surf.buffer[10].style.fg);
    try testing.expect(surf.buffer[10].style.strikethrough);
}

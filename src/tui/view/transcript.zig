//! Transcript items as vxfw widgets. One widget per model item, built on demand
//! for the rows the ScrollView draws.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const owned_mod = @import("../../base/owned.zig");
const trace = @import("../../base/trace.zig");
const attachments = @import("../../protocol/attachments.zig");
const ui_content = @import("../../protocol/content.zig");
const protocol = @import("../../protocol/protocol.zig");
const wire = @import("../../protocol/wire.zig");
const helpers = @import("../../testing.zig");
const clipboard = @import("../clipboard.zig");
const Conversions = @import("../Conversions.zig");
const folding = @import("../folds.zig");
const tui_icons = @import("../icons.zig");
const tui_images = @import("../images.zig");
const local_time = @import("../local_time.zig");
const mermaid_canvas = @import("../mermaid/canvas.zig");
const tui_options = @import("../options.zig");
const Look = tui_options.Look;
const ui_spinner = @import("../spinner.zig");
const syntax = @import("../text/syntax.zig");
const transcripts = @import("../transcript.zig");
const CopyButton = @import("copy_button.zig");
const gutters = @import("gutter.zig");
const view_markdown = @import("markdown.zig");
const Memo = @import("Memo.zig");
const mouse_view = @import("mouse.zig");
const row_view = @import("row.zig");
const view_sections = @import("sections.zig");
const selections = @import("selection.zig");
const cellAt = @import("testing.zig").cellAt;
const imageAt = @import("testing.zig").imageAt;
const view_text = @import("text.zig");
const view_theme = @import("theme.zig");
const Theme = view_theme.Theme;
const view_tool = @import("tool.zig");

/// One focusable row in the transcript: either an item or the coalesced group
/// summary row above a group's first call.
pub const Focus = struct {
    index: usize,
    /// True when focusing the coalesced group header row at `index` rather
    /// than the first call rendered below it when the group is open.
    group: bool = false,
    /// The part of the item's body whose title has the focus.
    part: ?folding.Key = null,

    pub fn eql(a: Focus, b: Focus) bool {
        return a.index == b.index and a.group == b.group and a.part == b.part;
    }
};

/// Builds one widget per transcript item for a ScrollView.
pub const Builder = struct {
    transcript: *transcripts.Transcript,
    arena: std.mem.Allocator,
    memo: ?*Memo = null,
    /// The time of the frame, in Unix milliseconds, for running calls.
    now_ms: i64 = 0,
    palette: *const vaxis.Palette = &.{},
    icons: ?*tui_icons.Icons = null,
    diagrams: ?*mermaid_canvas.Cache = null,
    conversions: ?*Conversions = null,
    look: *const Look = &Look.default,
    theme: *const Theme = &view_theme.default,
    /// Where each item shows. An item past the end shows at no depth.
    places: []const transcripts.Place = &.{},
    /// Currently focused transcript row in this view, or null.
    focused: ?Focus = null,
    /// Whether each open call shows all of its body.
    whole: bool = false,
    /// Whether rendered text keeps its source, for a selection to copy.
    sources: bool = false,
    /// The rule above each item, by index. An item past the end has none.
    dividers: []const ?Divider = &.{},
    zone: local_time.Zone = local_time.local,
    /// Whether prompts, replies and calls show their time at the right
    /// edge of their first row.
    timestamps: bool = false,
    /// Whether rules and times draw. Text still wraps short of a time when
    /// they do not, so the rows stay the same.
    decorations: bool = true,

    pub fn source(self: *const Builder) vxfw.ScrollView.Source {
        return .{ .builder = .{ .userdata = self, .buildFn = build } };
    }

    pub fn build(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
        const self: *const Builder = @ptrCast(@alignCast(ptr));
        if (index >= self.transcript.items.items.len) {
            return null;
        }
        const item = self.arena.create(Item) catch return null;
        item.* = .{
            .transcript = self.transcript,
            .index = index,
            .separator = self.separates(index),
            .place = self.placeOf(index),
            .focused = self.focused,
            .memo = self.memo,
            .now_ms = self.now_ms,
            .palette = self.palette,
            .icons = self.icons,
            .diagrams = self.diagrams,
            .conversions = self.conversions,
            .look = self.look,
            .theme = self.theme,
            .whole = self.whole,
            .sources = self.sources,
            .divider = if (index < self.dividers.len) self.dividers[index] else null,
            .zone = self.zone,
            .timestamps = self.timestamps,
            .decorations = self.decorations,
        };
        return item.widget();
    }

    /// Whether a blank row separates the item at `index` from the shown
    /// item above it. Tool calls in a row stay together.
    pub fn separates(self: *const Builder, index: usize) bool {
        const items = self.transcript.items.items;
        var above = index;
        while (above > 0 and self.hides(above - 1)) above -= 1;
        return above > 0 and !(items[index] == .tool and items[above - 1] == .tool);
    }

    pub fn placeOf(self: *const Builder, index: usize) transcripts.Place {
        return if (index < self.places.len) self.places[index] else .{};
    }

    pub fn hides(self: *const Builder, index: usize) bool {
        return self.placeOf(index).hidden or self.transcript.hides(&self.transcript.items.items[index]);
    }
};

/// A rule above a prompt that came after a pause.
pub const Divider = struct {
    /// The prompt's time, in Unix milliseconds.
    time: i64,
    /// Whether the day changed since the latest time above the prompt.
    new_day: bool,
};

pub fn dividers(
    arena: std.mem.Allocator,
    transcript: *const transcripts.Transcript,
    gap_ms: i64,
    zone: local_time.Zone,
) std.mem.Allocator.Error![]const ?Divider {
    const items = transcript.items.items;
    const out = try arena.alloc(?Divider, items.len);
    @memset(out, null);
    if (gap_ms <= 0) return out;
    var latest: ?i64 = null;
    for (items, out) |*item, *divider| {
        const time = timeOf(item) orelse continue;
        if (item.* == .user) if (latest) |last| if (time - last > gap_ms) {
            divider.* = .{ .time = time, .new_day = !zone(last).sameDay(zone(time)) };
        };
        latest = @max(latest orelse time, time);
    }
    return out;
}

/// The latest time of `item`, in Unix milliseconds. Null when it has none.
fn timeOf(item: *const transcripts.Transcript.Item) ?i64 {
    const time = switch (item.*) {
        .user => |user| user.time,
        .assistant => |reply| reply.time,
        .thinking => |thinking| thinking.time,
        .tool => |tool| tool.ended_ms orelse tool.started_ms orelse 0,
        .display => |disp| disp.time,
        .aside => |aside| aside.time,
        .notice, .compaction, .gap => 0,
    };
    return if (time > 0) time else null;
}

/// The inputs of the surface of `item`.
fn keyOf(
    item: *const transcripts.Transcript.Item,
    width: u16,
    width_method: vaxis.gwidth.Method,
    now_ms: i64,
) Memo.Key {
    var key: Memo.Key = .{ .width = width, .width_method = width_method };
    switch (item.*) {
        .user => |user| {
            key.texts[0] = user.text;
            key.texts[1] = user.from;
            key.open = user.open;
            var hasher: std.hash.Wyhash = .init(user.attachment_revision);
            std.hash.autoHash(&hasher, user.attachments.len);
            for (user.attachments) |att| {
                std.hash.autoHash(&hasher, att.open);
                std.hash.autoHash(&hasher, att.show_raw);
                std.hash.autoHash(&hasher, att.scroll);
                std.hash.autoHash(&hasher, att.full);
                std.hash.autoHash(&hasher, att.highlight_gen);
            }
            key.revision = @truncate(hasher.final());
        },
        .assistant => |reply| key.texts[0] = reply.text.items,
        .thinking => |thinking| {
            key.texts[0] = thinking.text.items;
            key.open = thinking.open;
        },
        .notice => |notice| {
            key.texts[0] = notice.text();
            key.revision = if (notice.content.markdown() != null)
                1
            else if (notice.content.segments() != null)
                2
            else
                0;
        },
        .compaction => |done| {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, done.tokens_before);
            std.hash.autoHash(&hasher, done.tokens_after);
            std.hash.autoHash(&hasher, done.elapsed_ms != null);
            std.hash.autoHash(&hasher, done.elapsed_ms orelse 0);
            key.revision = @truncate(hasher.final());
        },
        .gap => {},
        .aside => |aside| {
            key.texts = .{ aside.label, aside.text, "" };
            key.open = aside.open;
        },
        .display => |disp| {
            key.texts = .{ disp.title.text, disp.expanded.text, "" };
            key.open = disp.open;
            var hasher: std.hash.Wyhash = .init(disp.revision);
            std.hash.autoHash(&hasher, disp.markdown);
            std.hash.autoHash(&hasher, disp.pictures.len);
            for (disp.pictures) |pic| {
                std.hash.autoHash(&hasher, pic.id);
                std.hash.autoHash(&hasher, pic.width);
                std.hash.autoHash(&hasher, pic.height);
                std.hash.autoHash(&hasher, pic.part);
                std.hash.autoHash(&hasher, pic.hidden);
            }
            key.revision = @truncate(hasher.final());
        },
        .tool => |tool| {
            key.texts = .{
                tool.call.text,
                if (tool.showsRunning()) "" else tool.summary.text,
                tool.shownOutput(),
            };
            key.revision = tool.revision;
            key.open = tool.open;
            key.scroll = tool.scroll;
            key.full = tool.full;
            key.state = tool.state;
            key.held = tool.held;
            if (tool.showsRunning() or tool.job_running) {
                if (tool.runningStartedMs()) |started| {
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

/// Whether `item` is open. Null for an item that does not open and close.
pub fn openState(item: *const transcripts.Transcript.Item) ?bool {
    return switch (item.*) {
        .tool => |tool| if (view_tool.expandable(tool)) tool.open else null,
        .user => |user| if (user.from.len > 0)
            user.open
        else if (user.attachments.len > 0) blk: {
            for (user.attachments) |att| {
                if (att.open) break :blk true;
            }
            break :blk false;
        } else null,
        .thinking => |*thinking| thinking.open,
        .aside => |*aside| if (aside.expandable()) aside.open else null,
        .display => |*disp| if (disp.expandable()) disp.open else null,
        else => null,
    };
}

/// Borderless stack for an open display item: header, centered pictures with
/// one blank row above and below, optional caption or body text, and trailing padding.
const DisplayStack = struct {
    header: vxfw.Widget,
    pictures: []const vxfw.Widget,
    body: ?vxfw.Widget,

    fn widget(self: *const DisplayStack) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const DisplayStack = @ptrCast(@alignCast(ptr));
        const head = try self.header.draw(ctx);
        const width = ctx.max.width orelse head.size.width;
        const inner_ctx = ctx.withConstraints(
            .{ .width = 0, .height = 0 },
            .{ .width = width, .height = null },
        );
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 2 + self.pictures.len);
        children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = 0 }, .surface = head });
        var row: u16 = head.size.height;
        var drawn_pictures = false;
        for (self.pictures) |pic| {
            const surface = try pic.draw(inner_ctx);
            if (surface.size.height == 0) continue;
            row += 1;
            const col: i17 = @intCast((width -| surface.size.width) / 2);
            children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = col }, .surface = surface });
            row += surface.size.height;
            drawn_pictures = true;
        }
        if (self.body) |body| {
            const surface = try body.draw(inner_ctx);
            if (surface.size.height > 0) {
                if (drawn_pictures) row += 1;
                children.appendAssumeCapacity(.{ .origin = .{ .row = row, .col = 0 }, .surface = surface });
                row += surface.size.height;
            }
        }
        if (drawn_pictures) row += 1;
        return .{
            .size = .{ .width = width, .height = row },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }
};

/// A full-width horizontal rule with a centered label.
const Rule = struct {
    text: []const u8,
    theme: *const Theme = &view_theme.default,

    fn widget(self: *const Rule) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Rule = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse 0;
        const label = try ctx.arena.print(" {s} ", .{self.text});
        return drawRule(ctx, self.widget(), self.theme, width, label);
    }
};

fn drawRule(
    ctx: vxfw.DrawContext,
    widget: vxfw.Widget,
    active_theme: *const Theme,
    width: u16,
    label: []const u8,
) std.mem.Allocator.Error!vxfw.Surface {
    const rule = try vxfw.Surface.init(ctx.arena, widget, .{ .width = width, .height = 1 });
    const style = active_theme.role(.muted);
    const label_chars = std.unicode.utf8CountCodepoints(label) catch label.len;
    const start_col: u16 = @intCast((width -| label_chars) / 2);
    for (0..width) |col| {
        rule.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = style });
    }
    var col: u16 = start_col;
    var offset: usize = 0;
    while (offset < label.len and col < width) {
        const step = std.unicode.utf8ByteSequenceLength(label[offset]) catch 1;
        const end = @min(offset + step, label.len);
        rule.writeCell(col, 0, .{ .char = .{ .grapheme = label[offset..end], .width = 1 }, .style = style });
        offset = end;
        col += 1;
    }
    return rule;
}

fn formatCompaction(arena: std.mem.Allocator, done: protocol.Compaction) std.mem.Allocator.Error![]const u8 {
    const before = (done.tokens_before + 500) / 1000;
    const after = (done.tokens_after + 500) / 1000;
    const ms = done.elapsed_ms orelse return arena.print("Compacted from {d}k to {d}k tokens", .{ before, after });
    const seconds = ms / std.time.ms_per_s;
    if (seconds < 60) {
        return arena.print("Compacted from {d}k to {d}k tokens in {d}s", .{ before, after, seconds });
    }
    if (seconds < 3600) {
        return arena.print(
            "Compacted from {d}k to {d}k tokens in {d}m {d:0>2}s",
            .{ before, after, seconds / 60, seconds % 60 },
        );
    }
    return arena.print(
        "Compacted from {d}k to {d}k tokens in {d}h {d:0>2}m",
        .{ before, after, seconds / 3600, seconds % 3600 / 60 },
    );
}

const HeaderHit = struct {
    transcript: *transcripts.Transcript,
    index: usize,
    action: Action,

    const Action = enum { toggle_group, open_sender, toggle_item };

    fn widget(self: *HeaderHit) vxfw.Widget {
        return mouse_view.clickable(HeaderHit, self, .{ .click = click });
    }

    fn click(self: *HeaderHit, _: *vxfw.EventContext) !void {
        if (self.index >= self.transcript.items.items.len) return;
        switch (self.action) {
            .toggle_group => self.transcript.toggleGroup(self.index),
            .open_sender => self.transcript.opened = self.index,
            .toggle_item => self.transcript.toggleItem(self.index),
        }
    }
};

/// One item, with the blank row that separates it from the item above. It holds
/// its place in the transcript, not a copy, so a click can change the item.
const Item = struct {
    transcript: *transcripts.Transcript,
    index: usize,
    separator: bool,
    place: transcripts.Place = .{},
    focused: ?Focus = null,
    memo: ?*Memo = null,
    /// The time of the frame, in Unix milliseconds.
    now_ms: i64 = 0,
    palette: *const vaxis.Palette = &.{},
    icons: ?*tui_icons.Icons = null,
    diagrams: ?*mermaid_canvas.Cache = null,
    conversions: ?*Conversions = null,
    look: *const Look = &Look.default,
    theme: *const Theme = &view_theme.default,
    /// Whether an open call shows all of its body.
    whole: bool = false,
    sources: bool = false,
    divider: ?Divider = null,
    zone: local_time.Zone = local_time.local,
    timestamps: bool = false,
    decorations: bool = true,
    /// Whether code is highlighted.
    highlight: bool = true,

    /// The cells of a time at the right edge: a space and `HH:MM`.
    const stamp_width = 6;

    /// The languages that highlight code, or null when highlighting is off.
    fn languages(self: *const Item) ?*syntax.Languages {
        return if (self.highlight) self.transcript.languages else null;
    }

    fn item(self: *const Item) *const transcripts.Transcript.Item {
        return &self.transcript.items.items[self.index];
    }

    pub fn widget(self: *const Item) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
            .measureFn = typeErasedMeasureFn,
            .mouse_shape = .text,
        };
    }

    fn typeErasedDrawFn(
        ptr: *anyopaque,
        ctx: vxfw.DrawContext,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Item = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn typeErasedMeasureFn(
        ptr: *anyopaque,
        ctx: vxfw.DrawContext,
    ) std.mem.Allocator.Error!vxfw.Size {
        const self: *const Item = @ptrCast(@alignCast(ptr));
        return self.measure(ctx);
    }

    fn headerHit(
        self: *const Item,
        arena: std.mem.Allocator,
        start_col: u16,
        end_col: u16,
        top: u16,
        action: HeaderHit.Action,
    ) std.mem.Allocator.Error!?vxfw.SubSurface {
        if (end_col <= start_col) return null;
        const hit = try arena.create(HeaderHit);
        hit.* = .{
            .transcript = self.transcript,
            .index = self.index,
            .action = action,
        };
        return .{
            .origin = .{ .row = top, .col = start_col },
            .surface = .{
                .size = .{ .width = end_col - start_col, .height = 1 },
                .widget = hit.widget(),
                .buffer = &.{},
                .children = &.{},
            },
        };
    }

    fn senderStyle(self: *const Item, from: []const u8) vaxis.Style {
        const number = std.fmt.parseInt(usize, protocol.agentNumber(from), 10) catch 0;
        return self.theme.agent_marks.forAgent(number, self.look.user.style);
    }

    fn senderMark(self: *const Item, from: []const u8) gutters.Mark {
        if (from.len == 0) return self.look.user;
        return .{ .glyph = self.look.user.glyph, .style = self.senderStyle(from) };
    }

    fn agentMessage(
        self: *const Item,
        arena: std.mem.Allocator,
        user: *const transcripts.User,
        mark_style: vaxis.Style,
        width: u16,
        cell_size: vxfw.Size,
    ) std.mem.Allocator.Error!vxfw.Widget {
        const full_label = try arena.print("From agent {s}", .{protocol.agentNumber(user.from)});
        const room = width -| gutters.width;
        const chevron_icon: ?tui_icons.Placement = if (self.icons) |cache|
            try cache.resolveCols(
                if (user.open) "chevron-down" else "chevron-right",
                1,
                tui_icons.styleForeground(self.theme.decoration, self.palette),
                self.palette,
                cell_size,
            )
        else
            null;
        const open_style = self.theme.role(.muted);
        const open_icon: ?tui_icons.Placement = if (self.icons) |cache|
            try cache.resolve(
                "open",
                tui_icons.styleForeground(open_style, self.palette),
                self.palette,
                cell_size,
            )
        else
            null;
        const open_cols: u16 = if (open_icon) |placed| placed.cols else 1;
        const label_room = room -| (3 + open_cols);
        const label = if (full_label.len <= label_room)
            full_label
        else if (label_room > 0)
            try arena.print("{s}…", .{full_label[0 .. label_room - 1]})
        else
            "";
        const label_cols: usize = if (full_label.len <= label_room) full_label.len else label_room;
        var style = mark_style;
        style.ul_style = .off;
        var col: usize = label_cols;
        var icon_spans: std.ArrayList(IconSpan) = try .initCapacity(arena, 2);
        if (label_room > 0) col += 1;
        if (chevron_icon) |placed| icon_spans.appendAssumeCapacity(.{ .col = col, .placed = placed });
        col += 1;
        const has_open_gap = room >= open_cols + 2;
        if (has_open_gap) col += 1;
        const has_open = room >= open_cols + 1;
        if (has_open) if (open_icon) |placed| {
            icon_spans.appendAssumeCapacity(.{ .col = col, .placed = placed });
        };
        const open_text: []const u8 = if (!has_open)
            ""
        else if (open_icon) |placed|
            if (placed.cols == 2) "  " else " "
        else
            "↗";
        const segments = try arena.dupe(vaxis.Segment, &.{
            .{ .text = label, .style = style },
            .{ .text = if (label_room > 0) " " else "" },
            .{
                .text = if (chevron_icon != null) " " else if (user.open) "▾" else "▸",
                .style = self.theme.decoration,
            },
            .{ .text = if (has_open_gap) " " else "" },
            .{ .text = open_text, .style = open_style },
        });
        const header: vxfw.Widget = if (icon_spans.items.len > 0) blk: {
            const icon_row = try arena.create(IconRow);
            icon_row.* = .{ .segments = segments, .icons = icon_spans.items };
            break :blk icon_row.widget();
        } else blk: {
            const line = try arena.create(vxfw.RichText);
            line.* = .{ .text = segments, .softwrap = false, .overflow = .clip, .width_basis = .parent };
            break :blk line.widget();
        };
        if (!user.open) return header;

        const stacked = try arena.create(Stacked);
        stacked.* = .{ .top = header, .bottom = try self.userPromptWidget(arena, user), .gap = 1 };
        return stacked.widget();
    }

    /// Whether a click on the item opens or closes it.
    fn opens(self: *const Item) bool {
        return openState(self.item()) != null or self.place.children > 0;
    }

    fn hidden(self: *const Item) bool {
        return self.place.hidden or self.transcript.hides(self.item());
    }

    const IconSpan = struct {
        col: usize,
        placed: tui_icons.Placement,
    };

    const IconRow = struct {
        segments: []const vaxis.Segment,
        icons: []const IconSpan,

        fn widget(self: *const IconRow) vxfw.Widget {
            return .{ .userdata = @constCast(self), .drawFn = drawRow };
        }

        fn drawRow(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *const IconRow = @ptrCast(@alignCast(ptr));
            const rich = try ctx.arena.create(vxfw.RichText);
            rich.* = .{ .text = self.segments, .softwrap = false, .width_basis = .parent };
            var row = try rich.widget().draw(ctx);
            for (self.icons) |span| {
                if (span.col + span.placed.cols <= row.buffer.len) {
                    try row.addImage(ctx.arena, span.placed.image(@intCast(span.col), 0));
                }
            }
            return row;
        }
    };

    /// The group's row and, below it, the first call while the group is open.
    fn drawGroup(
        self: *const Item,
        ctx: vxfw.DrawContext,
        width: u16,
        group: transcripts.Group,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const arena = ctx.arena;
        const summary = try self.summaryWidget(ctx, group);
        const row = try summary.draw(ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = null },
        ));
        var below: vxfw.Surface = .{ .size = .{}, .widget = self.widget(), .buffer = &.{}, .children = &.{} };
        if (group.open) {
            const call = try arena.create(Item);
            call.* = self.*;
            call.index = self.index;
            call.separator = false;
            call.place = .{
                .depth = self.place.depth,
                .children = self.place.children,
            };
            below = try call.draw(ctx);
        }
        const top: u16 = @intFromBool(self.separator);
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(arena, 3);
        const start = (@as(u16, self.visualDepth()) + 1) * gutters.width;
        if (try self.headerHit(arena, start, rowEndCol(row, 0), top, .toggle_group)) |hit| {
            children.appendAssumeCapacity(hit);
        }
        children.appendAssumeCapacity(.{ .origin = .{ .row = top, .col = 0 }, .surface = row });
        children.appendAssumeCapacity(.{ .origin = .{ .row = top + row.size.height, .col = 0 }, .surface = below });
        return .{
            .size = .{ .width = @max(width, below.size.width), .height = top + row.size.height + below.size.height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    /// The size `drawGroup` returns.
    fn measureGroup(
        self: *const Item,
        ctx: vxfw.DrawContext,
        width: u16,
        group: transcripts.Group,
    ) std.mem.Allocator.Error!vxfw.Size {
        const summary = try self.summaryWidget(ctx, group);
        const row = try summary.measure(ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = null },
        ));
        var below: vxfw.Size = .{};
        if (group.open) {
            var call = self.*;
            call.separator = false;
            call.place = .{ .depth = self.place.depth, .children = self.place.children };
            below = try call.measure(ctx);
        }
        const top: u16 = @intFromBool(self.separator);
        return .{ .width = @max(width, below.width), .height = top + row.height + below.height };
    }

    fn visualDepth(self: *const Item) u8 {
        return switch (self.item().*) {
            .tool, .aside => self.place.depth +| 1,
            else => self.place.depth,
        };
    }

    fn summaryWidget(
        self: *const Item,
        ctx: vxfw.DrawContext,
        group: transcripts.Group,
    ) std.mem.Allocator.Error!vxfw.Widget {
        const arena = ctx.arena;
        var count: usize = 0;
        var failed: usize = 0;
        var background: usize = 0;
        for (self.transcript.items.items[self.index .. group.last + 1]) |entry| {
            if (entry != .tool or entry.tool.parent != null) continue;
            count += 1;
            switch (entry.tool.visualState()) {
                .failed => failed += 1,
                .background => background += 1,
                else => {},
            }
        }
        var segments: std.ArrayList(vaxis.Segment) = .empty;
        var icon_spans: std.ArrayList(IconSpan) = .empty;
        const label = try arena.print("{d} tool calls", .{count});
        try segments.append(arena, .{ .text = label, .style = self.theme.tool_group });
        var col = ctx.stringWidth(label);
        if (background != 0) {
            const suffix = try arena.print(" · {d} running in background", .{background});
            try segments.append(arena, .{ .text = suffix, .style = self.theme.tool_group_running });
            col += ctx.stringWidth(suffix);
        }
        if (failed != 0) {
            const suffix = try arena.print(" · {d} failed", .{failed});
            try segments.append(arena, .{ .text = suffix, .style = self.theme.tool_group_failed });
            col += ctx.stringWidth(suffix);
        }
        const chevron_icon: ?tui_icons.Placement = if (self.icons) |cache|
            try cache.resolveCols(
                if (group.open) "chevron-down" else "chevron-right",
                1,
                tui_icons.styleForeground(self.theme.decoration, self.palette),
                self.palette,
                ctx.cell_size,
            )
        else
            null;
        if (chevron_icon) |placed| {
            try icon_spans.append(arena, .{ .col = col + 1, .placed = placed });
            try segments.append(arena, .{ .text = "  ", .style = self.theme.decoration });
        } else {
            try segments.append(arena, .{
                .text = if (group.open) " \u{25be}" else " \u{25b8}",
                .style = self.theme.decoration,
            });
        }
        const content_widget = if (icon_spans.items.len > 0) blk: {
            const icon_row = try arena.create(IconRow);
            icon_row.* = .{ .segments = segments.items, .icons = icon_spans.items };
            break :blk icon_row.widget();
        } else try view_text.text(arena, segments.items, .{}, false);
        return nest(arena, content_widget, self.visualDepth());
    }

    pub fn draw(self: *const Item, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        // A scroll view leaves the width open for scrolling sideways, and sets it as the least width.
        const width = ctx.max.width orelse ctx.min.width;
        if (width == 0 or self.hidden()) return vxfw.Surface.empty(self.widget());
        if (self.item().* == .gap) return self.drawGap(ctx, width, self.item().gap);
        if (self.item().* == .tool and self.item().tool.open) self.transcript.highlight(self.index);
        if (self.item().* == .user) self.transcript.highlightUserAttachments(self.index);
        const stamp = self.stampTime(width);
        const text_width = if (stamp != null) width - stamp_width else width;
        const surface = if (self.place.group) |group|
            try self.drawGroup(ctx, text_width, group)
        else if (self.memo) |memo| surface: {
            var key = keyOf(self.item(), text_width, memo.width_method, self.now_ms);
            key.growing = self.transcript.grows(self.index);
            key.separator = self.separator;
            key.depth = self.place.depth;
            key.children = self.place.children;
            break :surface try self.withSpinner(
                ctx,
                try memo.memoize(.{ .item = self.index }, key, ctx, text_width, self),
            );
        } else try self.withSpinner(ctx, try self.layout(ctx, text_width, null));
        const marked = try self.withFocus(ctx.arena, surface);
        return self.withDivider(ctx, try self.withStamp(ctx.arena, marked, width, stamp));
    }

    /// The size `draw` returns.
    pub fn measure(self: *const Item, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Size {
        const width = ctx.max.width orelse ctx.min.width;
        if (width == 0 or self.hidden()) return .{};
        if (self.item().* == .gap) return .{ .width = width, .height = self.item().gap.rows };
        const paused = if (self.conversions) |conversions| conversions.paused else false;
        if (self.conversions) |conversions| conversions.paused = true;
        defer if (self.conversions) |conversions| {
            conversions.paused = paused;
        };
        const stamp = self.stampTime(width);
        const text_width = if (stamp != null) width - stamp_width else width;
        if (self.place.group) |group| {
            var size = try self.measureGroup(ctx, text_width, group);
            if (size.height == 0) return size;
            if (stamp != null) size.width = width;
            if (self.divider != null and self.separator) size.height += 2;
            return size;
        }
        var plain = self.*;
        plain.highlight = false;
        const content = try plain.contentWidget(ctx.arena, text_width, null, ctx.cell_size) orelse return .{};
        const inner = try content.measure(ctx.withConstraints(
            .{ .width = text_width, .height = 0 },
            .{ .width = text_width, .height = null },
        ));
        if (inner.height == 0) return .{ .width = text_width, .height = 0 };
        const divided = self.divider != null and self.separator;
        return .{
            .width = if (stamp != null) width else text_width,
            .height = inner.height + @intFromBool(self.separator) + @as(u16, if (divided) 2 else 0),
        };
    }

    /// The rows between two labels in a gap, so that a label is always near.
    const gap_label_rows = 8;

    /// Draws a gap without cells, since it can be many times as tall as the view.
    fn drawGap(
        self: *const Item,
        ctx: vxfw.DrawContext,
        width: u16,
        gap: transcripts.Transcript.Gap,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const text = if (gap.failed) "This part of the transcript did not load" else "Loading...";
        const label = try textWidget(ctx.arena, text, self.theme.thinking, false);
        const surface = try label.draw(ctx.withConstraints(
            .{ .width = 0, .height = 0 },
            .{ .width = width -| gutters.width, .height = 1 },
        ));
        const count = (gap.rows + gap_label_rows - 1) / gap_label_rows;
        const labels = try ctx.arena.alloc(vxfw.SubSurface, count);
        for (labels, 0..) |*child, index| child.* = .{
            .origin = .{ .row = @intCast(index * gap_label_rows), .col = gutters.width },
            .surface = surface,
        };
        return .{
            .size = .{ .width = width, .height = gap.rows },
            .widget = self.widget(),
            .buffer = &.{},
            .children = labels,
        };
    }

    fn withFocus(
        self: *const Item,
        arena: std.mem.Allocator,
        surface: vxfw.Surface,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const target = self.focused orelse return surface;
        if (!self.decorations or surface.size.height == 0 or surface.size.width < 2) return surface;
        const matches = if (self.place.group != null)
            target.index == self.index and target.group
        else
            target.index == self.index and !target.group;
        if (!matches) return surface;
        const focus_row: u16 = if (target.part) |key| row: {
            const title = try view_sections.findTitle(arena, surface, key) orelse return surface;
            if (!title.visible()) return surface;
            break :row std.math.cast(u16, title.row) orelse return surface;
        } else @intFromBool(self.separator);
        const focus_depth: u8 = if (self.place.group != null) self.visualDepth() -| 1 else self.visualDepth();
        const focus_col: u16 = @min(@as(u16, focus_depth) * gutters.width + 1, surface.size.width - 1);
        if (focus_row >= surface.size.height) return surface;
        const marker = try vxfw.Surface.init(arena, self.widget(), .{ .width = 1, .height = 1 });
        marker.writeCell(0, 0, .{
            .char = .{ .grapheme = self.look.focus.glyph, .width = 1 },
            .style = self.look.focus.style,
        });
        const children = try arena.alloc(vxfw.SubSurface, 2);
        children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface };
        children[1] = .{ .origin = .{ .row = focus_row, .col = focus_col }, .surface = marker, .z_index = 1 };
        return .{
            .size = surface.size,
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    /// The time that the first row shows at its right edge, in Unix
    /// milliseconds. Null when timestamps are off, the item has no time,
    /// or the row is too narrow.
    fn stampTime(self: *const Item, width: u16) ?i64 {
        if (!self.timestamps or width < 2 * stamp_width + gutters.width) return null;
        const time = switch (self.item().*) {
            .user => |user| user.time,
            .assistant => |reply| reply.time,
            .tool => |tool| tool.started_ms orelse tool.ended_ms orelse 0,
            .display => |disp| disp.time,
            .thinking, .notice, .compaction, .aside, .gap => 0,
        };
        return if (time > 0) time else null;
    }

    /// The surface at `width`, with the time of `stamp` at the right edge of
    /// its first row.
    fn withStamp(
        self: *const Item,
        arena: std.mem.Allocator,
        surface: vxfw.Surface,
        width: u16,
        stamp: ?i64,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const ms = stamp orelse return surface;
        if (surface.size.height == 0) return surface;
        const children = try arena.alloc(vxfw.SubSurface, if (self.decorations) 2 else 1);
        children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface };
        if (self.decorations) {
            const time = self.zone(ms);
            // The cells point into the label until the frame ends.
            const label = try arena.print(" {d:0>2}:{d:0>2}", .{ time.hour, time.minute });
            assert(label.len == stamp_width);
            const cells = try vxfw.Surface.init(arena, self.widget(), .{ .width = stamp_width, .height = 1 });
            const style = self.theme.role(.muted);
            for (label, 0..) |_, col| {
                const char: vaxis.Cell.Character = .{ .grapheme = label[col..][0..1], .width = 1 };
                cells.writeCell(@intCast(col), 0, .{ .char = char, .style = style });
            }
            children[1] = .{
                .origin = .{ .row = @intFromBool(self.separator), .col = width - stamp_width },
                .surface = cells,
            };
        }
        return .{
            .size = .{ .width = width, .height = surface.size.height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    /// The surface with a centered `divider` rule and one blank row above and
    /// below it. When `decorations` is false, the rule is omitted while the
    /// vertical offset stays the same for selection mapping.
    fn withDivider(
        self: *const Item,
        ctx: vxfw.DrawContext,
        surface: vxfw.Surface,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const arena = ctx.arena;
        const divider = self.divider orelse return surface;
        if (!self.separator or surface.size.height == 0) return surface;
        const width = surface.size.width;
        const children = try arena.alloc(vxfw.SubSurface, if (self.decorations) 2 else 1);
        children[0] = .{ .origin = .{ .row = 2, .col = 0 }, .surface = surface };
        if (self.decorations) {
            const time = self.zone(divider.time);
            const label = if (divider.new_day)
                try arena.print(" {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} ", .{
                    time.year, time.month, time.day, time.hour, time.minute,
                })
            else
                try arena.print(" {d:0>2}:{d:0>2} ", .{ time.hour, time.minute });
            const rule = try drawRule(ctx, self.widget(), self.theme, width, label);
            children[1] = .{ .origin = .{ .row = 1, .col = 0 }, .surface = rule };
        }
        return .{
            .size = .{ .width = width, .height = surface.size.height + 2 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    /// Overlays a pending, running, or background call's animated mark on its
    /// cached surface so the call body is not laid out again for each frame.
    fn withSpinner(
        self: *const Item,
        ctx: vxfw.DrawContext,
        surface: vxfw.Surface,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const tool = switch (self.item().*) {
            .tool => |tool| tool,
            else => return surface,
        };
        if (surface.size.height == 0) return surface;
        var timed = surface;
        if (tool.showsRunning()) if (tool.started_ms) |started_ms| {
            timed.redraw_after_ms = ui_spinner.untilStep(std.time.ms_per_s, self.now_ms - started_ms);
        };
        const anim = switch (tool.visualState()) {
            .pending => self.look.pending,
            .running => self.look.running,
            .background => self.look.background,
            .ok, .failed => return surface,
        };
        if (!anim.animated()) return timed;
        const mark_surf = try self.animatedMarkSurface(ctx, anim);
        const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
        children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = timed };
        children[1] = .{
            .origin = .{ .row = @intFromBool(self.separator), .col = @as(u16, self.visualDepth()) * gutters.width },
            .surface = mark_surf,
        };
        return .{ .size = surface.size, .widget = self.widget(), .buffer = &.{}, .children = children };
    }

    fn animatedMarkSurface(
        self: *const Item,
        ctx: vxfw.DrawContext,
        anim: tui_options.AnimMark,
    ) std.mem.Allocator.Error!vxfw.Surface {
        if (self.icons) |cache| {
            const fg = tui_icons.styleForeground(anim.style, self.palette);
            const placed: ?tui_icons.Placement = switch (anim.animation) {
                .pulse => |period_ms| if (tui_icons.pulseIconName(anim.text)) |dot_name|
                    try cache.resolvePulse(dot_name, period_ms, fg, self.palette, ctx.cell_size)
                else
                    null,
                .rotate => |period_ms| if (tui_icons.rotateIconName(anim.text)) |dot_name|
                    try cache.resolveRotate(dot_name, period_ms, self.now_ms, fg, self.palette, ctx.cell_size)
                else
                    null,
                .frames => |interval_ms| if (std.mem.eql(u8, anim.text, ui_spinner.default.frames))
                    try cache.resolveSpinner(interval_ms, self.now_ms, fg, self.palette, ctx.cell_size)
                else
                    null,
                .none => null,
            };
            if (placed) |icon| {
                var surface = try tui_icons.iconSurface(ctx.arena, self.widget(), icon, anim.style);
                if (!cache.native_animation) surface.redraw_after_ms = switch (anim.animation) {
                    .rotate => |period_ms| ui_spinner.untilStep(
                        tui_icons.rotateGapMs(tui_icons.rotateIconName(anim.text) orelse unreachable, period_ms),
                        self.now_ms,
                    ),
                    .frames => |interval_ms| ui_spinner.untilStep(
                        tui_icons.spinnerStepMs(interval_ms),
                        self.now_ms,
                    ),
                    .none, .pulse => null,
                };
                return surface;
            }
        }
        const resolved = anim.resolve(self.now_ms, self.palette);
        var cell = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = 1, .height = 1 });
        if (anim.redrawInterval(self.palette)) |ms| cell.redraw_after_ms = ui_spinner.untilStep(ms, self.now_ms);
        cell.writeCell(0, 0, .{ .char = .{ .grapheme = resolved.glyph, .width = 1 }, .style = resolved.style });
        return cell;
    }

    pub fn layout(
        self: *const Item,
        ctx: vxfw.DrawContext,
        width: u16,
        scope: ?Memo.Scope,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const span = trace.begin("tui.layout");
        defer span.end();
        const content = try self.contentWidget(ctx.arena, width, scope, ctx.cell_size) orelse
            return vxfw.Surface.empty(self.widget());
        const surface = try content.draw(ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = null },
        ));
        const top: u16 = @intFromBool(self.separator and surface.size.height > 0);
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 3);
        if (self.opens()) {
            const item_now = self.item();
            const agent_message = item_now.* == .user and item_now.user.from.len > 0;
            const start = if (agent_message) gutters.width else (@as(u16, self.visualDepth()) + 1) * gutters.width;
            const end = rowEndCol(surface, 0);
            const room = width -| start;
            const open_cols: u16 = if (agent_message) blk: {
                if (self.icons) |cache| {
                    if (try cache.resolve(
                        "open",
                        tui_icons.styleForeground(self.theme.role(.muted), self.palette),
                        self.palette,
                        ctx.cell_size,
                    )) |placed| break :blk placed.cols;
                }
                break :blk 1;
            } else 1;
            const has_sender = agent_message and room >= open_cols + 1 and end >= start + open_cols;
            const toggle_end = if (has_sender)
                end -| (if (room >= open_cols + 2) open_cols + 1 else open_cols)
            else
                end;
            if (try self.headerHit(ctx.arena, start, toggle_end, top, .toggle_item)) |hit| {
                children.appendAssumeCapacity(hit);
            }
            if (has_sender) {
                if (try self.headerHit(ctx.arena, end - open_cols, end, top, .open_sender)) |hit| {
                    children.appendAssumeCapacity(hit);
                }
            }
        }
        children.appendAssumeCapacity(.{ .origin = .{ .row = top, .col = 0 }, .surface = surface });
        return .{
            .size = .{ .width = width, .height = surface.size.height + top },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    /// The widget of a markdown text that the item holds.
    fn markdownBody(
        self: *const Item,
        arena: std.mem.Allocator,
        text: []const u8,
        scope: ?Memo.Scope,
        base: vaxis.Style,
    ) std.mem.Allocator.Error!vxfw.Widget {
        const visuals: view_markdown.Visuals = .{
            .complete = !self.transcript.grows(self.index),
            .icons = self.icons,
            .diagrams = self.diagrams,
            .conversions = self.conversions,
            .palette = self.palette,
        };
        return markdownWidget(arena, text, scope, self.theme, self.languages(), base, .join, self.sources, visuals);
    }

    /// Builds this item's widget. Returned slices point into the transcript, so
    /// draw before the transcript changes.
    fn contentWidget(
        self: *const Item,
        arena: std.mem.Allocator,
        width: u16,
        scope: ?Memo.Scope,
        cell_size: vxfw.Size,
    ) std.mem.Allocator.Error!?vxfw.Widget {
        const place: view_tool.Place = .{ .transcript = self.transcript, .index = self.index };
        switch (self.transcript.items.items[self.index]) {
            .user => |*user| {
                const mark = self.senderMark(user.from);
                const body = if (user.from.len > 0)
                    try self.agentMessage(arena, user, mark.style, width, cell_size)
                else
                    try self.userPromptWidget(arena, user);
                const prompt = if (gutters.isBar(mark.glyph) and mark.icon == null)
                    try gutters.gutterBar(arena, mark, body)
                else
                    try gutters.gutterStyled(arena, mark, body, self.icons, self.palette);
                if (user.from.len > 0 or user.attachments.len == 0) return prompt;
                return try self.withUserAttachments(arena, prompt, user, scope);
            },
            .assistant => |reply| {
                const body = try self.markdownBody(arena, reply.text.items, scope, .{});
                return if (gutters.isBar(self.look.assistant.glyph) and self.look.assistant.icon == null)
                    try gutters.gutterBar(arena, self.look.assistant, body)
                else
                    try gutters.gutterStyled(arena, self.look.assistant, body, self.icons, self.palette);
            },
            .thinking => |thinking| {
                const body = if (thinking.open)
                    try self.markdownBody(arena, thinking.text.items, scope, self.theme.thinking)
                else
                    try textWidget(arena, "Thinking...", self.theme.thinking, true);
                return try gutters.gutter(arena, null, body);
            },
            .gap => return null,
            .compaction => |done| {
                const rule = try arena.create(Rule);
                rule.* = .{
                    .text = try formatCompaction(arena, done),
                    .theme = self.theme,
                };
                return rule.widget();
            },
            .notice => |notice| {
                const style: vaxis.Style = switch (notice.kind) {
                    .err => self.theme.notice_error,
                    .warning => self.theme.notice_warning,
                    .info => self.theme.notice_info,
                };
                if (notice.content.markdown()) |md| {
                    return try gutters.gutter(
                        arena,
                        null,
                        try view_markdown.widgetWithVisuals(
                            arena,
                            md,
                            self.theme,
                            self.languages(),
                            style,
                            .keep,
                            self.sources,
                            .{
                                .icons = self.icons,
                                .diagrams = self.diagrams,
                                .conversions = self.conversions,
                                .palette = self.palette,
                            },
                        ),
                    );
                }
                const segments = if (notice.content.segments()) |block|
                    try view_text.segmentsOfBase(arena, block, self.theme, style)
                else
                    try view_text.linkSegments(
                        arena,
                        notice.text(),
                        style,
                        view_theme.merge(style, self.theme.link),
                    );
                return try gutters.gutter(
                    arena,
                    null,
                    try view_text.text(arena, segments, style, true),
                );
            },
            .tool => |tool| {
                return try nest(
                    arena,
                    try gutters.gutterStyled(
                        arena,
                        view_tool.mark(tool, self.look),
                        try view_tool.widget(
                            arena,
                            tool,
                            self.theme,
                            self.now_ms,
                            .{
                                .rows = self.look.open_call_rows,
                                .presentation = self.look.tool_presentation,
                                .scope = scope,
                                .place = place,
                                .whole = self.whole,
                                .children = self.place.children,
                                .languages = self.languages(),
                                .sources = self.sources,
                                .icons = self.icons,
                                .diagrams = self.diagrams,
                                .conversions = self.conversions,
                                .palette = self.palette,
                            },
                        ),
                        self.icons,
                        self.palette,
                    ),
                    self.visualDepth(),
                );
            },
            .aside => |aside| {
                const parts = aside.parts();
                const expandable = parts.body.len > 0;
                var segments: std.ArrayList(vaxis.Segment) = .empty;
                try segments.append(arena, .{ .text = aside.label, .style = self.theme.aside });
                try segments.append(arena, .{ .text = "  " });
                try segments.append(arena, .{ .text = parts.header, .style = self.theme.role(.muted) });
                if (expandable) {
                    try segments.append(arena, .{
                        .text = if (aside.open) " \u{25be}" else " \u{25b8}",
                        .style = self.theme.decoration,
                    });
                }
                if (aside.open and expandable) {
                    try segments.append(arena, .{ .text = "\n\n" });
                    try segments.append(arena, .{ .text = parts.body, .style = self.theme.role(.muted) });
                }
                return try nest(
                    arena,
                    try gutters.gutter(arena, self.look.aside, try view_text.text(arena, segments.items, .{}, true)),
                    self.visualDepth(),
                );
            },
            .display => |disp| {
                const expandable = disp.expandable();
                const muted = self.theme.role(.muted);
                var segments: std.ArrayList(vaxis.Segment) = .empty;
                if (disp.title.runs.len > 0) {
                    try segments.appendSlice(
                        arena,
                        try view_text.segmentsOfBase(arena, disp.title, self.theme, muted),
                    );
                } else {
                    const heading = if (disp.title.text.len > 0) disp.title.text else "Display";
                    try segments.append(arena, .{ .text = heading, .style = muted });
                }
                if (expandable) try segments.append(arena, .{
                    .text = if (disp.open) " \u{25be}" else " \u{25b8}",
                    .style = self.theme.decoration,
                });
                const header = try view_text.text(arena, segments.items, .{}, true);
                if (!disp.open or !expandable) {
                    return try gutters.gutter(arena, null, header);
                }
                var pic_widgets: std.ArrayList(vxfw.Widget) = .empty;
                if (disp.sections.len == 0) {
                    try pic_widgets.ensureTotalCapacity(arena, disp.pictures.len);
                    for (disp.pictures) |pic| {
                        if (pic.hidden) continue;
                        pic_widgets.appendAssumeCapacity(try pic.widget(arena));
                    }
                }
                const body_widget: ?vxfw.Widget = if (disp.expanded.text.len > 0 or disp.sections.len > 0) blk: {
                    if (disp.sections.len > 0) break :blk try view_sections.widget(
                        arena,
                        disp.expanded,
                        disp.tokens,
                        disp.sections,
                        .{
                            .theme = self.theme,
                            .languages = self.languages(),
                            .sources = self.sources,
                            .diff_bg = view_tool.diffBg(self.theme, self.palette),
                            .place = place,
                            .pictures = disp.pictures,
                            .visuals = .{
                                .icons = self.icons,
                                .diagrams = self.diagrams,
                                .conversions = self.conversions,
                                .palette = self.palette,
                            },
                        },
                    );
                    if (pic_widgets.items.len > 0) {
                        const caption = try arena.create(vxfw.Text);
                        caption.* = .{
                            .text = disp.expanded.text,
                            .style = self.theme.caption,
                            .text_align = .center,
                            .width_basis = .parent,
                        };
                        break :blk caption.widget();
                    }
                    break :blk if (disp.markdown)
                        try view_markdown.widgetWithVisuals(
                            arena,
                            disp.expanded.text,
                            self.theme,
                            self.languages(),
                            .{},
                            .join,
                            self.sources,
                            .{
                                .icons = self.icons,
                                .diagrams = self.diagrams,
                                .conversions = self.conversions,
                                .palette = self.palette,
                            },
                        )
                    else
                        try view_text.layoutStyled(arena, disp.expanded, disp.tokens, self.theme);
                } else null;
                if (pic_widgets.items.len == 0 and body_widget == null) {
                    return try gutters.gutter(arena, null, header);
                }
                const stack = try arena.create(DisplayStack);
                stack.* = .{
                    .header = header,
                    .pictures = pic_widgets.items,
                    .body = body_widget,
                };
                return try gutters.gutter(arena, null, stack.widget());
            },
        }
    }

    fn userPromptWidget(
        self: *const Item,
        arena: std.mem.Allocator,
        user: *const transcripts.User,
    ) std.mem.Allocator.Error!vxfw.Widget {
        return promptContentWidget(arena, .{
            .text = user.text,
            .image_count = user.image_count,
            .pictures = user.pictures,
            .image_ranges = user.image_ranges,
            .theme = self.theme,
            .languages = self.languages(),
            .base = self.theme.user,
            .sources = self.sources,
            .icons = self.icons,
            .diagrams = self.diagrams,
            .conversions = self.conversions,
            .palette = self.palette,
        });
    }

    fn withUserAttachments(
        self: *const Item,
        arena: std.mem.Allocator,
        prompt: vxfw.Widget,
        user: *const transcripts.User,
        scope: ?Memo.Scope,
    ) std.mem.Allocator.Error!vxfw.Widget {
        var children: std.ArrayList(vxfw.Widget) = try .initCapacity(arena, 2 + user.attachments.len);
        children.appendAssumeCapacity(prompt);
        children.appendAssumeCapacity(try textWidget(arena, " ", .{}, false));
        const rows = if (self.look.open_call_rows == 0)
            0
        else
            @min(self.look.open_call_rows, view_tool.max_box_height);
        for (user.attachments, 0..) |*att, att_index| {
            const row = try arena.create(UserAttachmentRow);
            row.* = .{
                .transcript = self.transcript,
                .place = .{ .index = self.index, .att_index = att_index },
                .att = att,
                .rows = rows,
                .whole = self.whole,
                .scope = scope,
                .theme = self.theme,
                .languages = self.languages(),
                .sources = self.sources,
                .icons = self.icons,
                .diagrams = self.diagrams,
                .conversions = self.conversions,
                .palette = self.palette,
            };
            children.appendAssumeCapacity(try gutters.gutter(arena, null, row.widget()));
        }
        const column = try arena.create(view_text.Column);
        column.* = .{ .children = children.items };
        return column.widget();
    }
};

/// Identifies a user prompt attachment row inside a transcript.
pub const AttachmentPlace = struct {
    index: usize,
    att_index: usize,

    pub fn eql(a: AttachmentPlace, b: AttachmentPlace) bool {
        return a.index == b.index and a.att_index == b.att_index;
    }
};

/// Returns the attachment place when `widget_in` is an open user attachment box
/// that the mouse wheel scrolls.
pub fn attachmentBoxOf(widget_in: vxfw.Widget, rows: u8) ?AttachmentPlace {
    if (widget_in.drawFn != UserAttachmentBox.typeErasedDrawFn) return null;
    const box: *UserAttachmentBox = @ptrCast(@alignCast(widget_in.userdata));
    box.wheel_rows = rows;
    return box.place;
}

const UserAttachmentRow = struct {
    transcript: *transcripts.Transcript,
    place: AttachmentPlace,
    att: *const transcripts.UserAttachment,
    rows: u16,
    whole: bool,
    scope: ?Memo.Scope,
    theme: *const Theme,
    languages: ?*syntax.Languages,
    sources: bool,
    icons: ?*tui_icons.Icons,
    diagrams: ?*mermaid_canvas.Cache,
    conversions: ?*Conversions,
    palette: *const vaxis.Palette,

    fn widget(self: *const UserAttachmentRow) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = draw,
            .measureFn = measure,
        };
    }

    fn toggleClick(self: *UserAttachmentRow, _: *vxfw.EventContext) !void {
        self.transcript.toggleUserAttachment(self.place.index, self.place.att_index);
    }

    fn toggleFullClick(self: *UserAttachmentRow, _: *vxfw.EventContext) !void {
        self.transcript.toggleUserAttachmentFull(self.place.index, self.place.att_index);
    }

    fn measure(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Size {
        const surf = try draw(ptr, ctx);
        return surf.size;
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *UserAttachmentRow = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse ctx.min.width;
        if (!self.att.open) return self.drawHeader(ctx, width, false);

        const box = try ctx.arena.create(UserAttachmentBox);
        box.* = .{
            .transcript = self.transcript,
            .place = self.place,
            .att = self.att,
            .rows = self.rows,
            .full = self.att.full or self.whole or self.rows == 0,
            .scope = self.scope,
            .theme = self.theme,
            .languages = self.languages,
            .sources = self.sources,
            .icons = self.icons,
            .diagrams = self.diagrams,
            .conversions = self.conversions,
            .palette = self.palette,
        };
        const box_surf = try box.draw(ctx);
        const header = try self.drawHeader(ctx, width, box.taller and box.full);
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = header },
            .{ .origin = .{ .row = header.size.height, .col = 0 }, .surface = box_surf },
        });
        return .{
            .size = .{ .width = width, .height = header.size.height + box_surf.size.height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    fn buildSummary(
        self: *const UserAttachmentRow,
        arena: std.mem.Allocator,
    ) std.mem.Allocator.Error![]const vaxis.Segment {
        var segs: std.ArrayList(vaxis.Segment) = .empty;
        if (self.att.path_only) {
            try segs.append(arena, .{ .text = "Path only", .style = self.theme.role(.warning) });
        }
        if (self.att.summary.text.len > 0) {
            if (segs.items.len > 0) {
                try segs.append(arena, .{ .text = " \u{b7} ", .style = self.theme.decoration });
            }
            const muted = self.theme.role(.muted);
            const one = try view_tool.oneLineBlock(arena, self.att.summary);
            if (one.runs.len > 0) {
                try segs.appendSlice(arena, try view_text.segmentsOfBase(arena, one, self.theme, muted));
            } else {
                try segs.append(arena, .{ .text = one.text, .style = muted });
            }
        }
        return segs.items;
    }

    fn drawHeader(
        self: *UserAttachmentRow,
        ctx: vxfw.DrawContext,
        width: u16,
        collapse: bool,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const arena = ctx.arena;
        const att_icon = if (self.att.icon) |icon_name|
            if (self.icons) |cache|
                try cache.resolve(
                    icon_name,
                    tui_icons.styleForeground(self.theme.tool_done_icon, self.palette),
                    self.palette,
                    ctx.cell_size,
                )
            else
                null
        else
            null;
        const chevron_icon = if (self.icons) |cache|
            try cache.resolveCols(
                if (self.att.open) "chevron-down" else "chevron-right",
                1,
                tui_icons.styleForeground(self.theme.decoration, self.palette),
                self.palette,
                ctx.cell_size,
            )
        else
            null;
        var segs: std.ArrayList(vaxis.Segment) = .empty;
        if (att_icon != null) try segs.append(arena, .{ .text = "   ", .style = self.theme.tool_done });
        const summary = try self.buildSummary(arena);
        var summary_w: usize = 0;
        for (summary) |seg| summary_w += ctx.stringWidth(seg.text);
        const expander: vaxis.Segment = .{
            .text = if (chevron_icon != null)
                "  "
            else if (self.att.open)
                " \u{25be}"
            else
                " \u{25b8}",
            .style = self.theme.decoration,
        };
        const collapse_seg: vaxis.Segment = if (collapse)
            .{ .text = " \u{2195}", .style = self.theme.role(.accent) }
        else
            .{ .text = "" };
        var used: usize = if (att_icon != null) 3 else 0;
        used += ctx.stringWidth(expander.text) + ctx.stringWidth(collapse_seg.text);
        const room = @as(usize, width) -| used -| if (summary_w > 0) summary_w + 2 else 0;
        var fitted = view_tool.fitText(ctx, self.att.display, room);
        const cut = fitted.len < self.att.display.len;
        if (cut and room > 0) fitted = view_tool.fitText(ctx, self.att.display, room -| 1);
        try segs.append(arena, .{ .text = fitted, .style = self.theme.reference });
        if (cut and room > 0) try segs.append(arena, .{ .text = "…", .style = self.theme.decoration });
        var title_end: usize = if (att_icon != null) 3 else 0;
        title_end += ctx.stringWidth(fitted) + @intFromBool(cut and room > 0);
        const drew_summary = summary_w > 0 and title_end + 2 + summary_w + ctx.stringWidth(expander.text) +
            ctx.stringWidth(collapse_seg.text) <= width;
        if (drew_summary) {
            try segs.append(arena, .{ .text = "  " });
            try segs.appendSlice(arena, summary);
        }
        const chevron_col = if (drew_summary) title_end + 2 + summary_w else title_end;
        try segs.append(arena, expander);
        try segs.append(arena, collapse_seg);
        const collapse_col = chevron_col + ctx.stringWidth(expander.text) + 1;
        const rich = try arena.create(vxfw.RichText);
        rich.* = .{ .text = segs.items, .softwrap = false, .width_basis = .parent };
        var row = try rich.widget().draw(ctx.withConstraints(
            .{ .width = width, .height = 1 },
            .{ .width = width, .height = 1 },
        ));
        if (att_icon) |placed| {
            if (row.buffer.len >= placed.cols) try row.addImage(arena, placed.image(0, 0));
        }
        if (chevron_icon) |placed| {
            if (chevron_col + 1 < row.buffer.len) {
                try row.addImage(arena, placed.image(@intCast(chevron_col + 1), 0));
            }
        }
        return self.wrapHeaderHits(arena, row, width, collapse, collapse_col);
    }

    fn wrapHeaderHits(
        self: *UserAttachmentRow,
        arena: std.mem.Allocator,
        row: vxfw.Surface,
        width: u16,
        collapse: bool,
        collapse_col: usize,
    ) std.mem.Allocator.Error!vxfw.Surface {
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = row });
        const has_collapse = collapse and collapse_col < width;
        const toggle_w: u16 = if (has_collapse) @intCast(collapse_col) else width;
        if (toggle_w > 0) {
            try children.append(arena, .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = .{
                    .size = .{ .width = toggle_w, .height = 1 },
                    .widget = mouse_view.clickable(UserAttachmentRow, self, .{ .click = toggleClick }),
                    .buffer = &.{},
                    .children = &.{},
                },
            });
        }
        if (has_collapse) {
            try children.append(arena, .{
                .origin = .{ .row = 0, .col = @intCast(collapse_col) },
                .surface = .{
                    .size = .{ .width = 1, .height = 1 },
                    .widget = mouse_view.clickable(UserAttachmentRow, self, .{ .click = toggleFullClick }),
                    .buffer = &.{},
                    .children = &.{},
                },
            });
        }
        return .{ .size = row.size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }
};

const UserAttachmentBox = struct {
    transcript: *transcripts.Transcript,
    place: AttachmentPlace,
    att: *const transcripts.UserAttachment,
    rows: u16,
    full: bool,
    scope: ?Memo.Scope,
    theme: *const Theme,
    languages: ?*syntax.Languages,
    sources: bool,
    icons: ?*tui_icons.Icons,
    diagrams: ?*mermaid_canvas.Cache,
    conversions: ?*Conversions,
    palette: *const vaxis.Palette,
    max: u32 = 0,
    wheel_rows: u8 = mouse_view.wheel_scroll.amount,
    taller: bool = false,
    visible: u16 = 0,
    start: u16 = 1,

    fn widget(self: *const UserAttachmentBox) vxfw.Widget {
        return .{
            .userdata = @constCast(self),
            .drawFn = typeErasedDrawFn,
            .eventHandler = typeErasedEventHandler,
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *UserAttachmentBox = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *const UserAttachmentBox = @ptrCast(@alignCast(ptr));
        const mouse = switch (event) {
            .mouse => |m| m,
            else => return,
        };
        if (self.max == 0) return;
        const items = self.transcript.items.items;
        if (self.place.index >= items.len or items[self.place.index] != .user) return;
        const user = &items[self.place.index].user;
        if (self.place.att_index >= user.attachments.len) return;
        const now = @min(user.attachments[self.place.att_index].scroll, self.max);
        const next: u32 = switch (mouse.button) {
            .wheel_up => now -| self.wheel_rows,
            .wheel_down => @min(now +| self.wheel_rows, self.max),
            else => return,
        };
        if (next == now) return;
        _ = self.transcript.scrollUserAttachment(self.place.index, self.place.att_index, next);
        ctx.consumeAndRedraw();
    }

    fn rawClick(self: *UserAttachmentBox, _: *vxfw.EventContext) !void {
        self.transcript.toggleUserAttachmentRaw(self.place.index, self.place.att_index);
    }

    fn toggleFullClick(self: *UserAttachmentBox, _: *vxfw.EventContext) !void {
        self.transcript.toggleUserAttachmentFull(self.place.index, self.place.att_index);
    }

    fn copyClick(self: *UserAttachmentBox, ctx: *vxfw.EventContext) !void {
        if (self.att.raw_text.len == 0) return;
        var arena_state: std.heap.ArenaAllocator = .init(ctx.alloc);
        defer arena_state.deinit();
        const copied: selections.Copied = .{ .text = self.att.raw_text };
        try ctx.copyItems(try clipboard.items(arena_state.allocator(), copied));
        self.transcript.markUserAttachmentCopied(self.place.index, self.place.att_index);
    }

    fn draw(self: *UserAttachmentBox, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse ctx.min.width;
        if (width <= view_tool.box_columns) return vxfw.Surface.empty(self.widget());
        const inner = width - view_tool.box_columns;
        const body = try self.layoutBody(ctx, inner);
        const cap: u16 = if (self.rows == 0) view_tool.max_box_height else self.rows;
        self.taller = self.rows > 0 and body.size.height > cap;
        const requested = if (self.full) body.size.height else @min(body.size.height, cap);
        const visible = @min(requested, view_tool.max_box_height -| 2);
        const height = body.size.height;
        self.visible = visible;
        self.max = height -| visible;
        self.start = 1;
        const scroll: u16 = @intCast(@min(self.att.scroll, self.max));
        const style = self.theme.decoration;
        var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 10);
        children.appendAssumeCapacity(.{
            .origin = .{ .row = 0, .col = 0 },
            .surface = try view_tool.drawBoxLine(ctx.arena, width, .{ "\u{256d}", "\u{2500}", "\u{256e}" }, style),
        });
        if (visible > 0) {
            children.appendAssumeCapacity(.{
                .origin = .{ .row = 1, .col = 0 },
                .surface = try view_tool.drawLeftBorder(ctx.arena, visible, style),
            });
        }
        const clipped = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = -@as(i17, scroll), .col = 1 }, .surface = body },
        });
        children.appendAssumeCapacity(.{
            .origin = .{ .row = 1, .col = 1 },
            .surface = selections.clip(.{ .width = width - 2, .height = visible }, clipped),
        });
        const strip_col = width - 1 - view_tool.box_strip_columns;
        const strip = try vxfw.Surface.init(
            ctx.arena,
            view_tool.boxDecoration(),
            .{ .width = view_tool.box_strip_columns, .height = visible },
        );
        children.appendAssumeCapacity(.{ .origin = .{ .row = 1, .col = strip_col }, .surface = strip });
        children.appendAssumeCapacity(.{
            .origin = .{ .row = 1, .col = width - 1 },
            .surface = try view_tool.drawRightBorder(
                ctx,
                visible,
                height,
                scroll,
                self.max,
                self.theme,
                self.icons,
                self.palette,
                style,
            ),
        });
        if (visible > 0 and self.att.raw_text.len > 0) {
            children.appendAssumeCapacity(try self.drawCopyButton(ctx, strip_col));
        }
        const bot_line = try view_tool.drawBoxLine(ctx.arena, width, .{ "\u{2570}", "\u{2500}", "\u{256f}" }, style);
        children.appendAssumeCapacity(.{ .origin = .{ .row = 1 + visible, .col = 0 }, .surface = bot_line });
        try self.drawFooter(ctx, &children, bot_line, 1 + visible);
        return .{
            .size = .{ .width = width, .height = visible + 2 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    const AttachmentBody = struct {
        box: *const UserAttachmentBox,

        pub fn layout(
            body_self: *const AttachmentBody,
            draw_ctx: vxfw.DrawContext,
            width: u16,
            _: ?Memo.Scope,
        ) std.mem.Allocator.Error!vxfw.Surface {
            const w = try body_self.box.buildBodyWidget(draw_ctx.arena);
            return w.draw(draw_ctx.withConstraints(
                .{ .width = width, .height = 0 },
                .{ .width = width, .height = null },
            ));
        }
    };

    fn layoutBody(
        self: *const UserAttachmentBox,
        ctx: vxfw.DrawContext,
        inner: u16,
    ) std.mem.Allocator.Error!vxfw.Surface {
        const body_widget: AttachmentBody = .{ .box = self };
        const scope = self.scope orelse return body_widget.layout(ctx, inner, null);
        var hasher: std.hash.Wyhash = .init(0);
        std.hash.autoHash(&hasher, self.att.show_raw);
        std.hash.autoHash(&hasher, self.att.has_rendered);
        std.hash.autoHash(&hasher, self.att.highlight_gen);
        std.hash.autoHash(&hasher, self.att.is_image);
        return scope.memo.memoize(
            .{ .item = scope.id.item, .part = @intCast(self.place.att_index + 1) },
            .{
                .width = inner,
                .width_method = scope.memo.width_method,
                .texts = .{ self.att.raw_text, self.att.rendered.block.text, self.att.display },
                .revision = @truncate(hasher.final()),
            },
            ctx,
            inner,
            &body_widget,
        );
    }

    fn buildBodyWidget(self: *const UserAttachmentBox, arena: std.mem.Allocator) std.mem.Allocator.Error!vxfw.Widget {
        if (self.att.show_raw) {
            return textWidget(arena, self.att.raw_text, self.theme.role(.normal), true);
        }
        if (self.att.is_image) {
            if (self.att.picture) |pic| return pic.widget(arena);
            return textWidget(arena, self.att.raw_text, self.theme.role(.muted), true);
        }
        if (self.att.rendered.sections.len > 0) {
            return view_sections.widget(
                arena,
                self.att.rendered.block,
                self.att.rendered.tokens,
                self.att.rendered.sections,
                .{
                    .theme = self.theme,
                    .languages = self.languages,
                    .sources = self.sources,
                    .diff_bg = view_tool.diffBg(self.theme, self.palette),
                    .visuals = .{
                        .icons = self.icons,
                        .diagrams = self.diagrams,
                        .conversions = self.conversions,
                        .palette = self.palette,
                    },
                },
            );
        }
        if (self.att.rendered.markdown) {
            return view_markdown.widgetWithVisuals(
                arena,
                self.att.rendered.block.text,
                self.theme,
                self.languages,
                .{},
                .join,
                self.sources,
                .{
                    .icons = self.icons,
                    .diagrams = self.diagrams,
                    .conversions = self.conversions,
                    .palette = self.palette,
                },
            );
        }
        if (self.att.rendered.block.text.len > 0) {
            if (try view_text.layoutStyledWithDiffBg(
                arena,
                self.att.rendered.block,
                self.att.rendered.tokens,
                self.theme,
                view_tool.diffBg(self.theme, self.palette),
            )) |styled| return styled;
        }
        return textWidget(arena, self.att.raw_text, self.theme.role(.normal), true);
    }

    fn drawCopyButton(
        self: *UserAttachmentBox,
        ctx: vxfw.DrawContext,
        col: u16,
    ) std.mem.Allocator.Error!vxfw.SubSurface {
        const placed = try CopyButton.resolve(self.icons, self.theme, self.palette, ctx.cell_size, .{
            .idle_color = tui_icons.styleForeground(self.theme.decoration, self.palette),
            .feedback = self.att.copied,
        });
        const cols = CopyButton.icon_cols;
        const cells = try ctx.arena.alloc(vaxis.Cell, cols);
        @memset(cells, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = self.theme.decoration });
        var surf: vxfw.Surface = .{
            .size = .{ .width = cols, .height = 1 },
            .widget = mouse_view.clickable(UserAttachmentBox, self, .{ .click = copyClick }),
            .buffer = cells,
            .children = &.{},
        };
        if (placed) |icon| {
            try surf.addImage(ctx.arena, icon.image(0, 0));
        } else {
            cells[cells.len - 1].char.grapheme = "\u{29c9}";
        }
        return .{ .origin = .{ .row = 1, .col = col }, .surface = surf };
    }

    fn drawFooter(
        self: *UserAttachmentBox,
        ctx: vxfw.DrawContext,
        children: *std.ArrayList(vxfw.SubSurface),
        border: vxfw.Surface,
        row: u16,
    ) std.mem.Allocator.Error!void {
        const room = border.size.width -| 4;
        if (room == 0) return;
        const muted = self.theme.role(.muted);
        var right_end: u16 = border.size.width - 2;
        if (self.taller) {
            const long = if (self.full) " show less \u{2195} " else " show all \u{2195} ";
            const labels = [_][]const u8{ long, " \u{2195} " };
            if (for (labels) |label| {
                if (ctx.stringWidth(label) <= room) break label;
            } else null) |toggle| {
                const tw: u16 = @intCast(ctx.stringWidth(toggle));
                const col = right_end - tw;
                view_tool.writeBorderLabel(border, col, toggle, muted);
                try children.append(ctx.arena, .{
                    .origin = .{ .row = row, .col = col },
                    .surface = .{
                        .size = .{ .width = tw, .height = 1 },
                        .widget = mouse_view.clickable(UserAttachmentBox, self, .{ .click = toggleFullClick }),
                        .buffer = &.{},
                        .children = &.{},
                    },
                });
                right_end = col;
            }
        }
        const raw_label = if (self.att.show_raw) " [Formatted] " else " [Raw] ";
        const raw_w: u16 = @intCast(ctx.stringWidth(raw_label));
        const remaining = right_end -| 2;
        if (raw_w <= remaining) {
            const col = right_end - raw_w;
            view_tool.writeBorderLabel(border, col, raw_label, self.theme.role(.hint));
            try children.append(ctx.arena, .{
                .origin = .{ .row = row, .col = col },
                .surface = .{
                    .size = .{ .width = raw_w, .height = 1 },
                    .widget = mouse_view.clickable(UserAttachmentBox, self, .{ .click = rawClick }),
                    .buffer = &.{},
                    .children = &.{},
                },
            });
            right_end = col;
        }
        if (!self.att.is_image) {
            const trimmed = std.mem.trimEnd(u8, self.att.raw_text, "\n");
            if (trimmed.len > 0) {
                const lines = std.mem.countScalar(u8, trimmed, '\n') + 1;
                const count = try ctx.arena.print(" {d} {s} ", .{ lines, if (lines == 1) "line" else "lines" });
                if (count.len < right_end -| 2) view_tool.writeBorderLabel(border, 2, count, muted);
            }
        }
    }
};

pub const PromptContent = struct {
    text: []const u8,
    image_count: usize = 0,
    pictures: @FieldType(transcripts.User, "pictures") = &.{},
    image_ranges: []const ?attachments.ByteRange = &.{},
    theme: *const Theme,
    languages: ?*syntax.Languages = null,
    base: vaxis.Style = .{},
    sources: bool = false,
    icons: ?*tui_icons.Icons = null,
    diagrams: ?*mermaid_canvas.Cache = null,
    conversions: ?*Conversions = null,
    palette: *const vaxis.Palette = &.{},
};

/// Renders a user prompt's Markdown text and expands `[image #N ...]` markers
/// inline when decoded `pictures` are present.
pub fn promptContentWidget(
    arena: std.mem.Allocator,
    opts: PromptContent,
) std.mem.Allocator.Error!vxfw.Widget {
    if (opts.pictures.len == 0) {
        const empty_with_images = opts.text.len == 0 and opts.image_count > 0;
        const display_text = if (empty_with_images)
            if (opts.image_count == 1)
                "[image]"
            else
                try arena.print("[{d} images]", .{opts.image_count})
        else
            opts.text;
        const style = if (empty_with_images)
            view_theme.merge(opts.base, opts.theme.roles.get(.muted))
        else
            opts.base;
        return markdownWidget(
            arena,
            display_text,
            null,
            opts.theme,
            opts.languages,
            style,
            .keep,
            opts.sources,
            .{
                .icons = opts.icons,
                .diagrams = opts.diagrams,
                .conversions = opts.conversions,
                .palette = opts.palette,
            },
        );
    }

    var children: std.ArrayList(vxfw.Widget) = .empty;
    const prompt_text = opts.text;
    var chunk_start: usize = 0;
    var img_index: usize = 0;
    while (img_index < opts.pictures.len) : (img_index += 1) {
        const maybe_range: ?attachments.ByteRange = if (img_index < opts.image_ranges.len)
            opts.image_ranges[img_index]
        else
            null;
        const range = maybe_range orelse continue;
        if (!attachments.validateByteRange(prompt_text, range)) continue;
        if (range.start < chunk_start) continue;
        const picture = opts.pictures[img_index] orelse continue;
        const raw_before = prompt_text[chunk_start..range.start];
        const before = trimAroundMarker(raw_before, chunk_start > 0, true);
        if (before.len > 0) {
            if (chunk_start > 0 and hasLeadingBlankLine(raw_before)) {
                try children.append(arena, try textWidget(arena, " ", opts.base, false));
            }
            try children.append(arena, try markdownWidget(
                arena,
                before,
                null,
                opts.theme,
                opts.languages,
                opts.base,
                .keep,
                opts.sources,
                .{
                    .icons = opts.icons,
                    .diagrams = opts.diagrams,
                    .conversions = opts.conversions,
                    .palette = opts.palette,
                },
            ));
            if (hasTrailingBlankLine(raw_before)) {
                try children.append(arena, try textWidget(arena, " ", opts.base, false));
            }
        } else if (children.items.len > 0 and hasBlankLine(raw_before)) {
            try children.append(arena, try textWidget(arena, " ", opts.base, false));
        }
        try children.append(arena, try picture.widget(arena));
        chunk_start = range.end;
    }
    const raw_tail = prompt_text[chunk_start..];
    const tail = trimAroundMarker(raw_tail, chunk_start > 0, false);
    if (tail.len > 0) {
        if (chunk_start > 0 and hasLeadingBlankLine(raw_tail)) {
            try children.append(arena, try textWidget(arena, " ", opts.base, false));
        }
        try children.append(arena, try markdownWidget(
            arena,
            tail,
            null,
            opts.theme,
            opts.languages,
            opts.base,
            .keep,
            opts.sources,
            .{
                .icons = opts.icons,
                .diagrams = opts.diagrams,
                .conversions = opts.conversions,
                .palette = opts.palette,
            },
        ));
    }
    for (opts.pictures, 0..) |maybe_pic, i| {
        const pic = maybe_pic orelse continue;
        const has_valid_range = if (i < opts.image_ranges.len)
            if (opts.image_ranges[i]) |r| attachments.validateByteRange(prompt_text, r) else false
        else
            false;
        if (has_valid_range) continue;
        try children.append(arena, try pic.widget(arena));
    }
    if (children.items.len == 0) {
        return markdownWidget(
            arena,
            "",
            null,
            opts.theme,
            opts.languages,
            opts.base,
            .keep,
            opts.sources,
            .{
                .icons = opts.icons,
                .diagrams = opts.diagrams,
                .conversions = opts.conversions,
                .palette = opts.palette,
            },
        );
    }
    if (children.items.len == 1) return children.items[0];
    const column = try arena.create(view_text.Column);
    column.* = .{ .children = children.items };
    return column.widget();
}

fn trimAroundMarker(chunk: []const u8, after_marker: bool, before_marker: bool) []const u8 {
    var out = chunk;
    if (after_marker) out = std.mem.trimStart(u8, out, " \t\r\n");
    if (before_marker) out = std.mem.trimEnd(u8, out, " \t\r\n");
    return out;
}

fn hasLeadingBlankLine(chunk: []const u8) bool {
    var newlines: usize = 0;
    for (chunk) |ch| switch (ch) {
        ' ', '\t', '\r' => {},
        '\n' => {
            newlines += 1;
            if (newlines >= 2) return true;
        },
        else => return false,
    };
    return false;
}

fn hasTrailingBlankLine(chunk: []const u8) bool {
    var newlines: usize = 0;
    var idx = chunk.len;
    while (idx > 0) {
        idx -= 1;
        switch (chunk[idx]) {
            ' ', '\t', '\r' => {},
            '\n' => {
                newlines += 1;
                if (newlines >= 2) return true;
            },
            else => return false,
        }
    }
    return false;
}

fn hasBlankLine(chunk: []const u8) bool {
    var newlines: usize = 0;
    for (chunk) |ch| {
        if (ch == '\n') {
            newlines += 1;
            if (newlines >= 2) return true;
        }
    }
    return false;
}

fn rowEndCol(surface: vxfw.Surface, row: u16) u16 {
    if (row >= surface.size.height) return 0;
    var end: u16 = 0;
    if (surface.buffer.len > 0) {
        var col: u16 = 0;
        while (col < surface.size.width) : (col += 1) {
            const cell = surface.readCell(col, row);
            if (cell.char.grapheme.len > 0 and !std.mem.eql(u8, cell.char.grapheme, " ")) {
                const width: u16 = @max(cell.char.width, 1);
                end = @max(end, @min(col +| width, surface.size.width));
            }
        }
    }
    for (surface.images.items) |image| {
        if (row < image.row or row >= image.row + image.rows) continue;
        end = @max(end, @as(u16, @intCast(std.math.clamp(image.col + image.cols, 0, surface.size.width))));
    }
    for (surface.children) |child| {
        const rel_row = @as(i32, row) - child.origin.row;
        if (rel_row < 0 or rel_row >= child.surface.size.height) continue;
        const child_end = rowEndCol(child.surface, @intCast(rel_row));
        if (child_end == 0) continue;
        const mapped = @as(i32, child.origin.col) + child_end;
        if (mapped > 0) {
            end = @max(end, @min(@as(u16, @intCast(mapped)), surface.size.width));
        }
    }
    return end;
}

/// `child` right of `depth` empty gutters.
fn nest(arena: std.mem.Allocator, child: vxfw.Widget, depth: u8) std.mem.Allocator.Error!vxfw.Widget {
    var nested = child;
    for (0..depth) |_| nested = try gutters.gutter(arena, null, nested);
    return nested;
}

fn markdownWidget(
    arena: std.mem.Allocator,
    text: []const u8,
    scope: ?Memo.Scope,
    active_theme: *const Theme,
    languages: ?*syntax.Languages,
    base: vaxis.Style,
    breaks: view_markdown.Breaks,
    sources: bool,
    visuals: view_markdown.Visuals,
) std.mem.Allocator.Error!vxfw.Widget {
    if (scope) |kept| {
        assert(!sources);
        return view_markdown.memoizedWithVisuals(arena, kept, text, active_theme, languages, base, breaks, visuals);
    }
    return view_markdown.widgetWithVisuals(arena, text, active_theme, languages, base, breaks, sources, visuals);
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

const default_theme: *const Theme = &view_theme.default;

fn context(arena: std.mem.Allocator, width: u16) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = width, .height = null },
        .now = .zero,
        .cell_size = .{},
    };
}

/// One widget above another, with an optional blank-row gap when the bottom widget is non-empty.
const Stacked = struct {
    top: vxfw.Widget,
    bottom: vxfw.Widget,
    gap: u16 = 0,

    fn widget(self: *const Stacked) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *const Stacked = @ptrCast(@alignCast(ptr));
        const top = try self.top.draw(ctx);
        const bottom = try self.bottom.draw(ctx);
        const gap: u16 = if (bottom.size.height > 0) self.gap else 0;
        const bottom_row = top.size.height +| gap;
        return .{
            .size = .{
                .width = @max(top.size.width, bottom.size.width),
                .height = bottom_row +| bottom.size.height,
            },
            .widget = self.widget(),
            .buffer = &.{},
            .children = try ctx.arena.dupe(vxfw.SubSurface, &.{
                .{ .origin = .{ .row = 0, .col = 0 }, .surface = top },
                .{ .origin = .{ .row = bottom_row, .col = 0 }, .surface = bottom },
            }),
        };
    }
};

test "rowEndCol finds the exclusive end column of non-blank cells across child surfaces" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .state = .ok,
        .name = try testing.allocator.dupe(u8, "bash"),
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
        .summary = try .init(testing.allocator, &.{.{ .text = "0.01s" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "out" }}),
    });
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try item.widget().draw(context(arena, 40));
    try testing.expectEqual(@as(u16, 20), rowEndCol(surface, 0));
}

test "items after the first start with a blank separator row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    try transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "one")) } },
    );
    try transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "two")) } },
    );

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

test "a prompt draws its pictures below its text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    const payloads = try testing.allocator.alloc(attachments.AttachmentPayload, 1);
    payloads[0] = .{ .image = .{
        .media_type = try testing.allocator.dupe(u8, "image/png"),
        .data = try testing.allocator.dupe(u8, tui_images.test_png),
    } };
    try owned.addUser(.{ .text = try testing.allocator.dupe(u8, "hi"), .payloads = payloads, .time = 0 }, true);

    const prompt: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try prompt.widget().draw(context(arena, 10));
    try testing.expectEqual(@as(u16, 2), surface.size.height);
    try testing.expectEqualStrings("h", cellAt(surface, 2, 0).?.char.grapheme);
    const placed = imageAt(surface, 2, 1) orelse return error.TestExpectedImage;
    try testing.expectEqual(owned.items.items[0].user.pictures[0].?.id, placed.img_id);
}

test "user prompt replaces image markers inline with rendered PNG pictures" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    const payloads = try testing.allocator.alloc(attachments.AttachmentPayload, 1);
    payloads[0] = .{ .image = .{
        .media_type = try testing.allocator.dupe(u8, tui_images.mime_png),
        .data = try testing.allocator.dupe(u8, tui_images.test_png),
    } };
    const occs = try testing.allocator.alloc(attachments.AttachmentOccurrence, 1);
    occs[0] = .{ .range = .{ .start = 0, .end = 19 }, .payload = 0 };
    try owned.addUser(.{
        .text = try testing.allocator.dupe(u8, "[image #1 png 1 KB]\ncheck this"),
        .occurrences = occs,
        .payloads = payloads,
        .time = 0,
    }, true);

    const prompt: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try prompt.widget().draw(context(arena, 40));
    try testing.expectEqual(@as(u16, 2), surface.size.height);
    const placed = imageAt(surface, 2, 0) orelse return error.TestExpectedImage;
    try testing.expectEqual(owned.items.items[0].user.pictures[0].?.id, placed.img_id);
    try testing.expectEqualStrings("c", cellAt(surface, 2, 1).?.char.grapheme);
}

test "user prompt preserves blank lines around replaced image markers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    const payloads = try testing.allocator.alloc(attachments.AttachmentPayload, 1);
    payloads[0] = .{ .image = .{
        .media_type = try testing.allocator.dupe(u8, tui_images.mime_png),
        .data = try testing.allocator.dupe(u8, tui_images.test_png),
    } };
    const occs = try testing.allocator.alloc(attachments.AttachmentOccurrence, 1);
    occs[0] = .{ .range = .{ .start = 8, .end = 27 }, .payload = 0 };
    try owned.addUser(.{
        .text = try testing.allocator.dupe(u8, "before\n\n[image #1 png 1 KB]\n\nafter"),
        .occurrences = occs,
        .payloads = payloads,
        .time = 0,
    }, true);

    const prompt: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try prompt.widget().draw(context(arena, 40));
    try testing.expectEqual(@as(u16, 5), surface.size.height);
    try testing.expectEqualStrings("b", cellAt(surface, 2, 0).?.char.grapheme);
    try testing.expectEqualStrings(" ", cellAt(surface, 2, 1).?.char.grapheme);
    const placed = imageAt(surface, 2, 2) orelse return error.TestExpectedImage;
    try testing.expectEqual(owned.items.items[0].user.pictures[0].?.id, placed.img_id);
    try testing.expectEqualStrings(" ", cellAt(surface, 2, 3).?.char.grapheme);
    try testing.expectEqualStrings("a", cellAt(surface, 2, 4).?.char.grapheme);
}

test "user prompt keeps undecoded non-PNG image marker while replacing PNG marker" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    const payloads = try testing.allocator.alloc(attachments.AttachmentPayload, 2);
    payloads[0] = .{ .image = .{
        .media_type = try testing.allocator.dupe(u8, "image/jpeg"),
        .data = try testing.allocator.dupe(u8, "eA=="),
    } };
    payloads[1] = .{ .image = .{
        .media_type = try testing.allocator.dupe(u8, tui_images.mime_png),
        .data = try testing.allocator.dupe(u8, tui_images.test_png),
    } };
    const occs = try testing.allocator.alloc(attachments.AttachmentOccurrence, 2);
    occs[0] = .{ .range = .{ .start = 0, .end = 20 }, .payload = 0 };
    occs[1] = .{ .range = .{ .start = 21, .end = 40 }, .payload = 1 };
    try owned.addUser(.{
        .text = try testing.allocator.dupe(u8, "[image #1 jpeg 1 KB]\n[image #2 png 1 KB]"),
        .occurrences = occs,
        .payloads = payloads,
        .time = 0,
    }, true);

    const prompt: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try prompt.widget().draw(context(arena, 40));
    try testing.expectEqual(@as(u16, 2), surface.size.height);
    try testing.expectEqualStrings("[", cellAt(surface, 2, 0).?.char.grapheme);
    const placed = imageAt(surface, 2, 1) orelse return error.TestExpectedImage;
    try testing.expectEqual(owned.items.items[0].user.pictures[1].?.id, placed.img_id);
}

test "prompts draw a vertical bar on every line while replies have no visible gutter mark" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(
        testing.allocator,
        .{ .user = .{ .text = try testing.allocator.dupe(u8, "hi\nthere"), .time = 0 } },
    );
    try owned.items.append(
        testing.allocator,
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "pong")) } },
    );

    const prompt: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const prompt_surface = try prompt.widget().draw(context(arena, 10));
    try testing.expectEqual(@as(u16, 2), prompt_surface.size.height);
    try testing.expectEqualStrings("\u{2503}", cellAt(prompt_surface, 0, 0).?.char.grapheme);
    try testing.expectEqual(default_theme.user_mark.fg, cellAt(prompt_surface, 0, 0).?.style.fg);
    try testing.expectEqualStrings("\u{2503}", cellAt(prompt_surface, 0, 1).?.char.grapheme);
    try testing.expectEqual(default_theme.user_mark.fg, cellAt(prompt_surface, 0, 1).?.style.fg);
    try testing.expectEqualStrings("h", cellAt(prompt_surface, 2, 0).?.char.grapheme);
    try testing.expectEqualStrings("i", cellAt(prompt_surface, 3, 0).?.char.grapheme);
    try testing.expect(!cellAt(prompt_surface, 2, 0).?.style.bold);
    try testing.expectEqual(vaxis.Color.default, cellAt(prompt_surface, 2, 0).?.style.bg);
    try testing.expectEqualStrings("t", cellAt(prompt_surface, 2, 1).?.char.grapheme);
    try testing.expectEqualStrings("e", cellAt(prompt_surface, 6, 1).?.char.grapheme);

    // Non-bar custom user mark draws only on the first row.
    var custom = Look.default;
    custom.user = .{ .glyph = ">", .style = default_theme.user_mark };
    const custom_prompt: Item = .{ .transcript = &owned, .index = 0, .separator = false, .look = &custom };
    const custom_surface = try custom_prompt.widget().draw(context(arena, 10));
    try testing.expectEqualStrings(">", cellAt(custom_surface, 0, 0).?.char.grapheme);
    try testing.expect(cellAt(custom_surface, 0, 1) == null);

    try owned.items.append(
        testing.allocator,
        .{ .user = .{ .text = try testing.allocator.dupe(u8, "**a** `b`"), .time = 0 } },
    );
    const styled: Item = .{ .transcript = &owned, .index = 2, .separator = false };
    const styled_surface = try styled.widget().draw(context(arena, 10));
    try testing.expectEqualStrings("a", cellAt(styled_surface, 2, 0).?.char.grapheme);
    try testing.expect(cellAt(styled_surface, 2, 0).?.style.bold);
    try testing.expectEqualStrings("b", cellAt(styled_surface, 4, 0).?.char.grapheme);
    try testing.expectEqual(default_theme.code.fg, cellAt(styled_surface, 4, 0).?.style.fg);

    const reply: Item = .{ .transcript = &owned, .index = 1, .separator = true };
    const reply_surface = try reply.widget().draw(context(arena, 10));
    // The separator, then the reply with blank gutter and plain prose.
    try testing.expectEqual(@as(u16, 2), reply_surface.size.height);
    try testing.expectEqualStrings(" ", cellAt(reply_surface, 0, 1).?.char.grapheme);
    try testing.expectEqualStrings("p", cellAt(reply_surface, 2, 1).?.char.grapheme);
    try testing.expect(!cellAt(reply_surface, 2, 1).?.style.bold);
}

test "agent_marks styles agent-sent gutter and sender header by sender number" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    const senders = [_][]const u8{ "", "s", "s/1", "s/2", "s/3" };
    for (senders) |from| {
        try owned.items.append(testing.allocator, .{
            .user = .{
                .text = try testing.allocator.dupe(u8, "hello"),
                .time = 0,
                .from = try testing.allocator.dupe(u8, from),
            },
        });
    }

    var look = Look.default;
    var theme = default_theme.*;
    const c0: vaxis.Color = .{ .rgb = .{ 0x10, 0x20, 0x30 } };
    const c1: vaxis.Color = .{ .rgb = .{ 0x40, 0x50, 0x60 } };
    const c2: vaxis.Color = .{ .rgb = .{ 0x70, 0x80, 0x90 } };
    theme.agent_marks = .fromSlice(&.{ .{ .fg = c0 }, .{ .fg = c1 }, .{ .fg = c2 } });
    look.theme = theme;

    const expected_colors = [_]vaxis.Color{ default_theme.user_mark.fg, c0, c1, c2, c0 };
    for (expected_colors, 0..) |expected_fg, idx| {
        const item: Item = .{
            .transcript = &owned,
            .index = idx,
            .separator = false,
            .theme = &theme,
            .look = &look,
        };
        const surface = try item.widget().draw(context(arena, 24));
        try testing.expectEqual(expected_fg, cellAt(surface, 0, 0).?.style.fg);
        if (idx > 0) {
            try testing.expectEqual(1, surface.size.height);
            try testing.expectEqual(expected_fg, cellAt(surface, 2, 0).?.style.fg);
            try testing.expectEqual(vaxis.Style.Underline.off, cellAt(surface, 2, 0).?.style.ul_style);
            const header = try rowOf(arena, surface, 0);
            try testing.expectStringEndsWith(header, " ▸ ↗");
        } else {
            try testing.expectStringEndsWith(try rowOf(arena, surface, 0), "hello");
        }
    }
}

test "agent message disclosure and sender have separate hit targets" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    owned.apply(.{ .post = .{
        .text = try testing.allocator.dupe(u8, "**first** words wrap\n\nlast line"),
        .origin = .agent,
        .from_agent = try testing.allocator.dupe(u8, "s/12"),
        .time = 1,
    } });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };
    const width = 14;
    const collapsed = try item.widget().draw(context(arena, width));
    try testing.expectEqual(1, collapsed.size.height);
    try testing.expectStringEndsWith(try rowOf(arena, collapsed, 0), "From ag… ▸ ↗");

    const toggle = collapsed.children[0];
    const sender = collapsed.children[1];
    try testing.expectEqual(2, toggle.origin.col);
    try testing.expect(toggle.origin.col + toggle.surface.size.width <= sender.origin.col);
    try testing.expectEqual(width - 1, sender.origin.col);
    const toggle_hit: *HeaderHit = @ptrCast(@alignCast(toggle.surface.widget.userdata));
    var event: vxfw.EventContext = undefined;
    try toggle_hit.click(&event);
    try testing.expectEqual(@as(?usize, null), owned.opened);
    const expanded = try item.widget().draw(context(arena, width));
    try testing.expect(expanded.size.height > 3);
    try testing.expectStringEndsWith(try rowOf(arena, expanded, 0), "▾ ↗");
    try testing.expect(cellAt(expanded, 2, 2).?.style.bold);
    try testing.expectStringEndsWith(try rowOf(arena, expanded, expanded.size.height - 1), "last line");
    const sender_hit: *HeaderHit = @ptrCast(@alignCast(expanded.children[1].surface.widget.userdata));
    try sender_hit.click(&event);
    try testing.expectEqual(@as(?usize, 0), owned.opened);
    try testing.expectEqual(@as(?bool, true), openState(&owned.items.items[0]));
}

test "agent message header renders vector chevron and open icons with matching hit targets" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    owned.apply(.{ .post = .{
        .text = try testing.allocator.dupe(u8, "hello"),
        .origin = .agent,
        .from_agent = try testing.allocator.dupe(u8, "s"),
        .time = 1,
    } });
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .icons = &icons };
    const ctx = context(arena, 40);

    const collapsed = try item.widget().draw(ctx);
    const chevron_right = (try icons.resolveCols(
        "chevron-right",
        1,
        tui_icons.styleForeground(item.theme.decoration, item.palette),
        item.palette,
        ctx.cell_size,
    )).?;
    const open_icon = (try icons.resolve(
        "open",
        tui_icons.styleForeground(item.theme.role(.muted), item.palette),
        item.palette,
        ctx.cell_size,
    )).?;
    const row = try rowOf(arena, collapsed, 0);
    try testing.expect(std.mem.find(u8, row, "▸") == null);
    try testing.expect(std.mem.find(u8, row, "↗") == null);
    try testing.expectEqual(chevron_right.id, imageAt(collapsed, 15, 0).?.img_id);
    try testing.expectEqual(open_icon.id, imageAt(collapsed, 17, 0).?.img_id);
    const toggle = collapsed.children[0];
    const sender = collapsed.children[1];
    try testing.expectEqual(@as(i17, 2), toggle.origin.col);
    try testing.expectEqual(@as(u16, 14), toggle.surface.size.width);
    try testing.expectEqual(@as(i17, 17), sender.origin.col);
    try testing.expectEqual(open_icon.cols, sender.surface.size.width);

    owned.items.items[0].user.open = true;
    const expanded = try item.widget().draw(ctx);
    const chevron_down = (try icons.resolveCols(
        "chevron-down",
        1,
        tui_icons.styleForeground(item.theme.decoration, item.palette),
        item.palette,
        ctx.cell_size,
    )).?;
    try testing.expectEqual(chevron_down.id, imageAt(expanded, 15, 0).?.img_id);
    try testing.expectEqual(open_icon.id, imageAt(expanded, 17, 0).?.img_id);
}

test "tool calls in a row have no blank row between them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    try transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "one")) } },
    );
    for (0..2) |_| try transcript.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
    });
    try transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "two")) } },
    );

    const builder: Builder = .{ .transcript = &transcript, .arena = arena };
    const source = builder.source();
    var heights: [4]u16 = undefined;
    for (&heights, 0..) |*height, index| {
        height.* = (try source.builder.buildFn(
            source.builder.userdata,
            index,
            0,
        ).?.draw(context(arena, 20))).size.height;
    }
    try testing.expectEqualSlices(u16, &.{ 1, 2, 1, 2 }, &heights);
}

fn namedCall(
    gpa: std.mem.Allocator,
    transcript: *transcripts.Transcript,
    id: []const u8,
    name: []const u8,
    state: transcripts.State,
) !void {
    try transcript.appendTool(.{
        .id = try gpa.dupe(u8, id),
        .name = try gpa.dupe(u8, name),
        .state = state,
        .started_ms = if (state == .running) 0 else null,
        .call = try .init(gpa, &.{.{ .text = id }}),
        .expanded = try .init(gpa, &.{.{ .text = "out" }}),
    });
}

/// The heights of the items' surfaces at a width of 40.
fn heightsOf(arena: std.mem.Allocator, transcript: *transcripts.Transcript) ![]const u16 {
    const builder: Builder = .{ .transcript = transcript, .arena = arena, .places = try transcript.places(arena) };
    const source = builder.source();
    const heights = try arena.alloc(u16, transcript.items.items.len);
    for (heights, 0..) |*height, index| {
        const widget = source.builder.buildFn(source.builder.userdata, index, 0).?;
        try widget.expectMeasureMatchesDraw(context(arena, 40));
        height.* = (try widget.draw(context(arena, 40))).size.height;
    }
    return heights;
}

fn surfaceOf(arena: std.mem.Allocator, transcript: *transcripts.Transcript, index: usize) !vxfw.Surface {
    return surfaceOfAt(arena, transcript, index, 0);
}

fn surfaceOfAt(arena: std.mem.Allocator, transcript: *transcripts.Transcript, index: usize, now_ms: i64) !vxfw.Surface {
    const builder: Builder = .{
        .transcript = transcript,
        .arena = arena,
        .places = try transcript.places(arena),
        .now_ms = now_ms,
    };
    const source = builder.source();
    const widget = source.builder.buildFn(source.builder.userdata, index, 0).?;
    try widget.expectMeasureMatchesDraw(context(arena, 40));
    return widget.draw(context(arena, 40));
}

test "active and settled groups coalesce failed calls past the tail and count failed calls and jobs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const gpa = testing.allocator;

    var transcript: transcripts.Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    try namedCall(gpa, &transcript, "1", "read", .ok);
    try namedCall(gpa, &transcript, "2", "edit", .ok);
    try namedCall(gpa, &transcript, "3", "read", .failed);
    try namedCall(gpa, &transcript, "4", "bash", .ok);
    try namedCall(gpa, &transcript, "5", "edit", .failed);
    try namedCall(gpa, &transcript, "6", "read", .ok);
    try namedCall(gpa, &transcript, "7", "read", .ok);

    transcript.setRunning(true);
    try testing.expectEqualSlices(u16, &.{ 1, 0, 0, 0, 1, 1, 1 }, try heightsOf(arena, &transcript));
    const group_row = try surfaceOf(arena, &transcript, 0);
    try testing.expectEqualStrings("  4 tool calls · 1 failed \u{25b8}", try rowOf(arena, group_row, 0));
    const tail_failed = try surfaceOf(arena, &transcript, 4);
    try testing.expect(std.mem.find(u8, try rowOf(arena, tail_failed, 0), "\u{2717} edit") != null);
    transcript.setRunning(false);
    const settled = try surfaceOf(arena, &transcript, 0);
    try testing.expectEqualStrings("  7 tool calls · 2 failed ▸", try rowOf(arena, settled, 0));

    var done: transcripts.Transcript = .init(gpa);
    defer done.deinit();
    done.setToolGroupMin(2);
    try namedCall(gpa, &done, "1", "read", .ok);
    try namedCall(gpa, &done, "2", "read", .ok);
    const done_row = try surfaceOf(arena, &done, 0);
    try testing.expectEqualStrings("  2 tool calls \u{25b8}", try rowOf(arena, done_row, 0));
    try testing.expect(cellAt(done_row, 2, 0).?.style.dim);
    try testing.expect(!cellAt(done_row, 2, 0).?.style.bold);
    try testing.expect(cellAt(done_row, 7, 0).?.style.dim);

    var group_theme = default_theme.*;
    const group_fg: vaxis.Color = .{ .rgb = .{ 0x8f, 0xbc, 0xbb } };
    group_theme.tool_group = .{ .fg = group_fg };
    const themed_builder: Builder = .{
        .transcript = &done,
        .arena = arena,
        .places = try done.places(arena),
        .theme = &group_theme,
    };
    const themed_source = themed_builder.source();
    const themed_widget = themed_source.builder.buildFn(themed_source.builder.userdata, 0, 0).?;
    const themed_group = try themed_widget.draw(context(arena, 40));
    try testing.expectEqual(group_fg, cellAt(themed_group, 2, 0).?.style.fg);

    done.items.items[1].tool.job_running = true;
    try testing.expectEqualSlices(u16, &.{ 1, 0 }, try heightsOf(arena, &done));
    const bg_builder: Builder = .{
        .transcript = &done,
        .arena = arena,
        .places = try done.places(arena),
    };
    const bg_source = bg_builder.source();
    const bg_group = try bg_source.builder.buildFn(bg_source.builder.userdata, 0, 0).?.draw(context(arena, 60));
    try testing.expectEqualStrings("  2 tool calls · 1 running in background \u{25b8}", try rowOf(arena, bg_group, 0));
    done.setTools(.collapsed);
    try testing.expectEqualSlices(u16, &.{ 1, 1 }, try heightsOf(arena, &done));
    const ok_row = try surfaceOf(arena, &done, 0);
    try testing.expect(std.mem.find(u8, try rowOf(arena, ok_row, 0), "\u{2713} read") != null);
    const bg_row = try surfaceOf(arena, &done, 1);
    try testing.expect(std.mem.find(u8, try rowOf(arena, bg_row, 0), "\u{25d4} read") != null);
    try testing.expectEqual(Look.default.background.resolve(0, &.{}).style, cellAt(bg_row, 2, 0).?.style);

    done.setTools(.coalesced);
    done.items.items[1].tool.job_running = false;
    done.items.items[1].tool.job_status = .completed;
    try testing.expectEqualSlices(u16, &.{ 1, 0 }, try heightsOf(arena, &done));
    const rejoined = try surfaceOf(arena, &done, 0);
    try testing.expectEqualStrings("  2 tool calls \u{25b8}", try rowOf(arena, rejoined, 0));

    done.items.items[1].tool.job_status = .failed;
    try testing.expectEqualSlices(u16, &.{ 1, 0 }, try heightsOf(arena, &done));
    const job_failed = try surfaceOf(arena, &done, 0);
    try testing.expectEqualStrings("  2 tool calls · 1 failed \u{25b8}", try rowOf(arena, job_failed, 0));
    done.setTools(.collapsed);
    try testing.expectEqualSlices(u16, &.{ 1, 1 }, try heightsOf(arena, &done));
    const bg_fail_row = try surfaceOf(arena, &done, 1);
    try testing.expect(std.mem.find(u8, try rowOf(arena, bg_fail_row, 0), "\u{2717} read") != null);
    try testing.expectEqual(default_theme.failed, cellAt(bg_fail_row, 2, 0).?.style);
}

test "a running call stays standalone outside a completed group and folds in once it finishes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const gpa = testing.allocator;

    var transcript: transcripts.Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    try namedCall(gpa, &transcript, "1", "read", .ok);
    try namedCall(gpa, &transcript, "2", "read", .ok);
    try namedCall(gpa, &transcript, "3", "bash", .running);

    try testing.expectEqualSlices(u16, &.{ 1, 0, 1 }, try heightsOf(arena, &transcript));
    const group_row = try surfaceOfAt(arena, &transcript, 0, 5_000);
    try testing.expectEqualStrings("  2 tool calls \u{25b8}", try rowOf(arena, group_row, 0));
    const running_row = try surfaceOfAt(arena, &transcript, 2, 5_000);
    try testing.expectEqualStrings(Look.default.running.text, cellAt(running_row, 2, 0).?.char.grapheme);
    try testing.expect(std.mem.find(u8, try rowOf(arena, running_row, 0), "bash 3") != null);

    transcript.items.items[2].tool.state = .ok;
    try testing.expectEqualSlices(u16, &.{ 1, 0, 0 }, try heightsOf(arena, &transcript));
    const folded = try rowOf(arena, try surfaceOf(arena, &transcript, 0), 0);
    try testing.expectEqualStrings("  3 tool calls \u{25b8}", folded);
}

test "a running call separates completed calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const gpa = testing.allocator;

    var transcript: transcripts.Transcript = .init(gpa);
    defer transcript.deinit();
    try namedCall(gpa, &transcript, "1", "read", .ok);
    try namedCall(gpa, &transcript, "2", "bash", .running);
    try namedCall(gpa, &transcript, "3", "read", .ok);
    try testing.expectEqualSlices(u16, &.{ 1, 1, 1 }, try heightsOf(arena, &transcript));
}

test "keyOf tracks running seconds while a finished call is held as running" {
    const gpa = testing.allocator;
    var transcript: transcripts.Transcript = .init(gpa);
    defer transcript.deinit();
    try namedCall(gpa, &transcript, "1", "bash", .ok);
    const tool = transcript.items.items[0].tool;
    tool.started_ms = 1000;
    tool.held = .running;

    const first = keyOf(&transcript.items.items[0], 40, .wcwidth, 2000);
    const second = keyOf(&transcript.items.items[0], 40, .wcwidth, 3000);
    try testing.expectEqual(@as(?i64, 1), first.seconds);
    try testing.expectEqual(@as(?i64, 2), second.seconds);
}

test "an open group shows each call's row, and an open call shows its body" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const gpa = testing.allocator;

    var transcript: transcripts.Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    try namedCall(gpa, &transcript, "1", "read", .ok);
    try namedCall(gpa, &transcript, "2", "bash", .ok);

    transcript.toggleGroup(0);
    try testing.expectEqualSlices(u16, &.{ 2, 1 }, try heightsOf(arena, &transcript));
    const head = try surfaceOf(arena, &transcript, 0);
    try testing.expectEqualStrings("  2 tool calls \u{25be}", try rowOf(arena, head, 0));
    try testing.expectStringStartsWith(try rowOf(arena, head, 1), "  \u{2713} read 1");

    transcript.toggleItem(1);
    try testing.expect((try heightsOf(arena, &transcript))[1] > 1);
    transcript.toggleGroup(0);
    try testing.expectEqualSlices(u16, &.{ 1, 0 }, try heightsOf(arena, &transcript));
}

/// 2026-11-30T14:00:00Z.
const two_pm: i64 = 1_796_047_200_000;

/// A reply at `two_pm` and a prompt `after` milliseconds later.
fn pause(gpa: std.mem.Allocator, transcript: *transcripts.Transcript, after: i64) !void {
    try transcript.appendItem(.{
        .assistant = .{ .text = .fromOwnedSlice(try gpa.dupe(u8, "one")), .time = two_pm },
    });
    const two: transcripts.User = .{ .text = try gpa.dupe(u8, "two"), .time = two_pm + after };
    try transcript.appendItem(.{ .user = two });
}

/// The surface of the item at `index` at width 20, with a rule after a pause
/// longer than `gap_ms`.
fn dividerSurfaceOf(
    arena: std.mem.Allocator,
    transcript: *transcripts.Transcript,
    index: usize,
    gap_ms: i64,
    decorations: bool,
) !vxfw.Surface {
    const builder: Builder = .{
        .transcript = transcript,
        .arena = arena,
        .places = try transcript.places(arena),
        .dividers = try dividers(arena, transcript, gap_ms, local_time.utc),
        .zone = local_time.utc,
        .decorations = decorations,
    };
    const source = builder.source();
    return source.builder.buildFn(source.builder.userdata, index, 0).?.draw(context(arena, 20));
}

fn ruleOf(arena: std.mem.Allocator, transcript: *transcripts.Transcript, index: usize, gap_ms: i64) ![]const u8 {
    const surface = try dividerSurfaceOf(arena, transcript, index, gap_ms, true);
    const row: u16 = if (surface.size.height >= 4) 1 else 0;
    return std.mem.trimEnd(u8, try rowOf(arena, surface, row), " ");
}

test "a prompt long after the item above it has a centered rule padded by blank rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    try pause(testing.allocator, &transcript, 20 * std.time.ms_per_min);

    const surface = try dividerSurfaceOf(arena, &transcript, 1, 15 * std.time.ms_per_min, true);
    try testing.expectEqual(4, surface.size.height);
    try testing.expectEqualStrings("", std.mem.trimEnd(u8, try rowOf(arena, surface, 0), " "));
    try testing.expectEqualStrings(
        "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500} 14:20 " ++
            "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}",
        std.mem.trimEnd(u8, try rowOf(arena, surface, 1), " "),
    );
    try testing.expectEqualStrings("", std.mem.trimEnd(u8, try rowOf(arena, surface, 2), " "));
    try testing.expectEqualStrings("\u{2503} two", std.mem.trimEnd(u8, try rowOf(arena, surface, 3), " "));

    // Without decorations (for selection mapping), the prompt stays at the same row.
    const plain = try dividerSurfaceOf(arena, &transcript, 1, 15 * std.time.ms_per_min, false);
    try testing.expectEqual(4, plain.size.height);
    try testing.expectEqualStrings("", std.mem.trimEnd(u8, try rowOf(arena, plain, 1), " "));
    try testing.expectEqualStrings("\u{2503} two", std.mem.trimEnd(u8, try rowOf(arena, plain, 3), " "));

    try testing.expectEqualStrings("", try ruleOf(arena, &transcript, 1, 0));
    try testing.expectEqualStrings("  one", try ruleOf(arena, &transcript, 0, 15 * std.time.ms_per_min));
}

test "a prompt soon after the latest time above it has no rule" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    try pause(testing.allocator, &transcript, 5 * std.time.ms_per_min);
    try testing.expectEqualStrings("", try ruleOf(arena, &transcript, 1, 15 * std.time.ms_per_min));

    // A call that ended 5 minutes before the prompt is the latest time.
    transcript.items.items[1].user.time = two_pm + 20 * std.time.ms_per_min;
    const prompt = transcript.items.pop().?;
    try namedCall(testing.allocator, &transcript, "a", "read", .ok);
    transcript.items.items[1].tool.ended_ms = two_pm + 15 * std.time.ms_per_min;
    try transcript.appendItem(prompt);
    try testing.expectEqualStrings("", try ruleOf(arena, &transcript, 2, 15 * std.time.ms_per_min));
}

test "a rule after a day changed shows the date" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    try pause(testing.allocator, &transcript, 10 * std.time.ms_per_hour + 30 * std.time.ms_per_min);

    try testing.expectEqualStrings(
        "\u{2500} 2026-12-01 00:30 \u{2500}",
        try ruleOf(arena, &transcript, 1, 15 * std.time.ms_per_min),
    );
}

/// The surface of the item at `index`, at a width of 30, with timestamps.
fn stampedOf(arena: std.mem.Allocator, transcript: *transcripts.Transcript, index: usize) !vxfw.Surface {
    const builder: Builder = .{
        .transcript = transcript,
        .arena = arena,
        .places = try transcript.places(arena),
        .timestamps = true,
        .zone = local_time.utc,
    };
    const source = builder.source();
    return source.builder.buildFn(source.builder.userdata, index, 0).?.draw(context(arena, 30));
}

test "with timestamps, the first row of a prompt, a reply, a call and a group shows its time at the right edge" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    const gpa = testing.allocator;
    try transcript.appendItem(.{ .user = .{ .text = try gpa.dupe(u8, "go"), .time = two_pm } });
    try transcript.appendItem(.{
        .assistant = .{ .text = .fromOwnedSlice(try gpa.dupe(u8, "ok")), .time = two_pm + std.time.ms_per_min },
    });
    try namedCall(gpa, &transcript, "a", "read", .ok);
    transcript.items.items[2].tool.started_ms = two_pm + 2 * std.time.ms_per_min;
    try transcript.appendItem(.{
        .assistant = .{ .text = .fromOwnedSlice(try gpa.dupe(u8, "next")), .time = two_pm + 3 * std.time.ms_per_min },
    });
    try namedCall(gpa, &transcript, "b", "read", .ok);
    transcript.items.items[4].tool.started_ms = two_pm + 4 * std.time.ms_per_min;
    try namedCall(gpa, &transcript, "c", "edit", .ok);
    transcript.items.items[5].tool.started_ms = two_pm + 5 * std.time.ms_per_min;

    const prompt = try stampedOf(arena, &transcript, 0);
    try testing.expectStringStartsWith(try rowOf(arena, prompt, 0), "\u{2503} go");
    try testing.expectStringEndsWith(try rowOf(arena, prompt, 0), " 14:00");
    try testing.expectEqual(default_theme.role(.muted), cellAt(prompt, 29, 0).?.style);
    try testing.expectStringEndsWith(try rowOf(arena, try stampedOf(arena, &transcript, 1), 1), " 14:01");
    try testing.expectStringEndsWith(try rowOf(arena, try stampedOf(arena, &transcript, 2), 1), " 14:02");
    // The group's row shows the time of its first call.
    const group = try stampedOf(arena, &transcript, 4);
    try testing.expectStringStartsWith(try rowOf(arena, group, 1), "  2 tool calls");
    try testing.expectStringEndsWith(try rowOf(arena, group, 1), " 14:04");
}

test "the text of an item with a timestamp wraps short of the time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    // 26 cells fill a row of 30 after the gutter, and not a row of 24.
    const text = "aaaaaaaaaaaaa bbbbbbbbbbbb";
    try transcript.appendItem(.{
        .user = .{ .text = try testing.allocator.dupe(u8, text), .time = two_pm },
    });

    const builder: Builder = .{ .transcript = &transcript, .arena = arena, .zone = local_time.utc };
    const source = builder.source();
    const plain = try source.builder.buildFn(source.builder.userdata, 0, 0).?.draw(context(arena, 30));
    try testing.expectEqual(1, plain.size.height);
    const stamped = try stampedOf(arena, &transcript, 0);
    try testing.expectEqual(2, stamped.size.height);
    try testing.expectEqualStrings("\u{2503} aaaaaaaaaaaaa          14:00", try rowOf(arena, stamped, 0));
    try testing.expectEqualStrings("\u{2503} bbbbbbbbbbbb", try rowOf(arena, stamped, 1));
}

test "a memoized item is laid out again only when it changes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(
        testing.allocator,
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "one")) } },
    );
    try owned.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
        .summary = try .init(testing.allocator, &.{.{ .text = "exit 0" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "out" }}),
    });

    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const reply: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };
    const tool: Item = .{ .transcript = &owned, .index = 1, .separator = true, .memo = &memo };

    const first = try reply.widget().draw(context(arena, 10));
    try testing.expectEqual(first.children.ptr, (try reply.widget().draw(context(arena, 10))).children.ptr);

    try owned.items.items[0].assistant.text.appendSlice(testing.allocator, " two");
    try testing.expectEqualStrings("t", cellAt(try reply.widget().draw(context(arena, 10)), 6, 0).?.char.grapheme);
    try testing.expectEqualStrings("t", cellAt(try reply.widget().draw(context(arena, 6)), 2, 1).?.char.grapheme);

    // Rows: the separator and the call, then the box of the output once open.
    try testing.expectEqual(@as(u16, 2), (try tool.widget().draw(context(arena, 20))).size.height);
    owned.toggleItem(1);
    try testing.expectEqualStrings("o", cellAt(try tool.widget().draw(context(arena, 20)), 6, 3).?.char.grapheme);

    // The reply, the call and its body.
    memo.sweep();
    try testing.expectEqual(@as(usize, 3), memo.entries.count());
    memo.sweep();
    try testing.expectEqual(@as(usize, 0), memo.entries.count());
}

test "scrolling an open call lays out its row again and not its body" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "seq 10" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10" }}),
        .open = true,
    });

    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    var look = Look.default;
    look.open_call_rows = 4;
    const tool: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo, .look = &look };
    try testing.expectEqualStrings("1", cellAt(try tool.widget().draw(context(arena, 20)), 6, 2).?.char.grapheme);
    const body = memo.entries.get(.{ .item = 0, .part = view_tool.body_part }).?.surface;

    owned.items.items[0].tool.scroll = 3;
    try testing.expectEqualStrings("4", cellAt(try tool.widget().draw(context(arena, 20)), 6, 2).?.char.grapheme);
    try testing.expectEqual(
        body.children.ptr,
        memo.entries.get(.{ .item = 0, .part = view_tool.body_part }).?.surface.children.ptr,
    );
}

test "a memoized parent call redraws when nested calls arrive and keeps its count inside a group" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const gpa = testing.allocator;
    var owned: transcripts.Transcript = .init(gpa);
    defer owned.deinit();
    owned.setToolGroupMin(2);
    owned.setTools(.collapsed);
    try owned.appendTool(.{
        .id = try gpa.dupe(u8, "p"),
        .name = try gpa.dupe(u8, "lua"),
        .state = .ok,
        .call = try .init(gpa, &.{.{ .text = "run()" }}),
    });
    try owned.appendTool(.{
        .id = try gpa.dupe(u8, "p/1"),
        .parent = try gpa.dupe(u8, "p"),
        .name = try gpa.dupe(u8, "read"),
        .state = .ok,
        .call = try .init(gpa, &.{.{ .text = "a.txt" }}),
    });

    var memo: Memo = .init(gpa);
    defer memo.deinit();
    const first_places = try owned.places(arena);
    const parent_one: Item = .{
        .transcript = &owned,
        .index = 0,
        .separator = false,
        .memo = &memo,
        .place = first_places[0],
    };
    try testing.expect(parent_one.opens());
    try testing.expectEqualStrings(
        "  \u{2713} lua run()  1 call \u{25b8}",
        std.mem.trimEnd(u8, try rowOf(arena, try parent_one.widget().draw(context(arena, 40)), 0), " "),
    );

    try owned.appendTool(.{
        .id = try gpa.dupe(u8, "p/2"),
        .parent = try gpa.dupe(u8, "p"),
        .name = try gpa.dupe(u8, "read"),
        .state = .ok,
        .call = try .init(gpa, &.{.{ .text = "b.txt" }}),
    });
    const second_places = try owned.places(arena);
    const parent_two: Item = .{
        .transcript = &owned,
        .index = 0,
        .separator = false,
        .memo = &memo,
        .place = second_places[0],
    };
    try testing.expectEqualStrings(
        "  \u{2713} lua run()  2 calls \u{25b8}",
        std.mem.trimEnd(u8, try rowOf(arena, try parent_two.widget().draw(context(arena, 40)), 0), " "),
    );

    // Inside an open coalesced group, the head parent call keeps its nested call count.
    try owned.appendTool(.{
        .id = try gpa.dupe(u8, "q"),
        .name = try gpa.dupe(u8, "read"),
        .state = .ok,
        .call = try .init(gpa, &.{.{ .text = "c.txt" }}),
    });
    owned.setTools(.coalesced);
    owned.toggleGroup(0);
    const group_places = try owned.places(arena);
    const grouped: Item = .{
        .transcript = &owned,
        .index = 0,
        .separator = false,
        .place = group_places[0],
    };
    const surface = try grouped.widget().draw(context(arena, 40));
    try testing.expectEqualStrings(
        "  \u{2713} lua run()  2 calls \u{25b8}",
        std.mem.trimEnd(u8, try rowOf(arena, surface, 1), " "),
    );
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

test "growing reply memoizes finished blocks and relays only its tail" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    const text = try testing.allocator.dupe(u8, "one\n\ntwo");
    try owned.items.append(testing.allocator, .{ .assistant = .{ .text = .fromOwnedSlice(text) } });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const reply: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };

    const first: Memo.Id = .{ .item = 0, .part = 1 };
    _ = try reply.widget().draw(context(arena, 20));
    try owned.items.items[0].assistant.text.appendSlice(testing.allocator, " three");
    _ = try reply.widget().draw(context(arena, 20));
    const block = memo.entries.get(first).?.surface;
    try owned.items.items[0].assistant.text.appendSlice(testing.allocator, " four");
    const grown = try reply.widget().draw(context(arena, 20));
    try testing.expectEqual(block.buffer.ptr, memo.entries.get(first).?.surface.buffer.ptr);
    try testing.expectEqualStrings("  one", try rowOf(arena, grown, 0));
    try testing.expectEqualStrings("  two three four", try rowOf(arena, grown, 2));

    // Another width lays the block out again.
    _ = try reply.widget().draw(context(arena, 30));
    try testing.expectEqual(block.size.width + 10, memo.entries.get(first).?.surface.size.width);

    // Another text starts the parse over, so no block of the old text shows.
    owned.items.items[0].assistant.text.clearRetainingCapacity();
    try owned.items.items[0].assistant.text.appendSlice(testing.allocator, "uno\n\ndos");
    const other = try reply.widget().draw(context(arena, 30));
    try testing.expectEqualStrings("  uno", try rowOf(arena, other, 0));
    try testing.expectEqualStrings("  dos", try rowOf(arena, other, 2));
}

test "reply blocks memoize on second layout and persist while unchanged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    const text = try testing.allocator.dupe(u8, "one\n\ntwo\n\nthree");
    try owned.items.append(testing.allocator, .{ .assistant = .{ .text = .fromOwnedSlice(text) } });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const reply: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };

    _ = try reply.widget().draw(context(arena, 20));
    try testing.expectEqual(1, memo.entries.count());
    try owned.items.items[0].assistant.text.appendSlice(testing.allocator, "!");
    _ = try reply.widget().draw(context(arena, 20));
    memo.sweep();
    // The reply is drawn as it was, so its blocks are not drawn, but its surface holds them.
    const again = try reply.widget().draw(context(arena, 20));
    memo.sweep();
    try testing.expectEqual(3, memo.entries.count());
    try testing.expectEqualStrings("  two", try rowOf(arena, again, 2));

    // A reply laid out again keeps only the blocks that it drew.
    owned.items.items[0].assistant.text.clearRetainingCapacity();
    try owned.items.items[0].assistant.text.appendSlice(testing.allocator, "uno\n\ndos");
    _ = try reply.widget().draw(context(arena, 20));
    memo.sweep();
    try testing.expectEqual(1, memo.entries.count());

    memo.sweep();
    try testing.expectEqual(0, memo.entries.count());
}

test "running tool call relays once per second without extra work between" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .running,
        .started_ms = 0,
        .call = try .init(testing.allocator, &.{.{ .text = "sleep 9" }}),
    });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    var item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo, .now_ms = 10_000 };

    const first = try item.widget().draw(context(arena, 30));
    item.now_ms = 10_900;
    try testing.expectEqual(
        first.children[0].surface.children.ptr,
        (try item.widget().draw(context(arena, 30))).children[0].surface.children.ptr,
    );
    item.now_ms = 11_000;
    const later = try item.widget().draw(context(arena, 30));
    try testing.expectEqualStrings("1", cellAt(later, 19, 0).?.char.grapheme);

    const tool = owned.items.items[0].tool;
    tool.state = .ok;
    tool.started_ms = null;
    tool.job_running = true;
    tool.job_started_ms = 5_000;
    const bg_first = try item.widget().draw(context(arena, 40));
    try testing.expect(std.mem.find(u8, try rowOf(arena, bg_first, 0), "background \u{b7} 6s") != null);
    item.now_ms = 11_900;
    try testing.expectEqual(
        bg_first.children[0].surface.children.ptr,
        (try item.widget().draw(context(arena, 40))).children[0].surface.children.ptr,
    );
    item.now_ms = 12_000;
    const bg_later = try item.widget().draw(context(arena, 40));
    try testing.expect(std.mem.find(u8, try rowOf(arena, bg_later, 0), "background \u{b7} 7s") != null);
}

test "running call updates animated mark without re-laying out its body" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .running,
        .started_ms = 0,
        .call = try .init(testing.allocator, &.{.{ .text = "sleep 9" }}),
    });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    var palette: vaxis.Palette = .{};
    palette.record(.{ .kind = .bg, .value = .{ 0, 0, 0 } });
    palette.record(.{ .kind = .{ .index = 4 }, .value = .{ 100, 150, 200 } });
    var look = Look.default;
    look.running.animation = .{ .pulse = 1400 };
    const running = look.running;
    var item: Item = .{
        .transcript = &owned,
        .index = 0,
        .separator = false,
        .memo = &memo,
        .palette = &palette,
        .look = &look,
    };

    const first = try item.widget().draw(context(arena, 30));
    try testing.expectEqualStrings(running.text, cellAt(first, 2, 0).?.char.grapheme);
    try testing.expectEqual(running.resolve(0, &palette).style, cellAt(first, 2, 0).?.style);
    item.now_ms = running.animation.pulse / 2;
    const next = try item.widget().draw(context(arena, 30));
    try testing.expectEqualStrings(running.text, cellAt(next, 2, 0).?.char.grapheme);
    try testing.expectEqual(running.resolve(item.now_ms, &palette).style, cellAt(next, 2, 0).?.style);
    try testing.expect(!cellAt(first, 2, 0).?.style.eql(cellAt(next, 2, 0).?.style));
    try testing.expectEqual(first.children[0].surface.children.ptr, next.children[0].surface.children.ptr);
}

test "the mark of a running tool shares the native kitty animation with job rows and falls back to unicode" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .running,
        .started_ms = 0,
        .call = try .init(testing.allocator, &.{.{ .text = "sleep 9" }}),
    });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    var palette: vaxis.Palette = .{};
    palette.record(.{ .kind = .bg, .value = .{ 0, 0, 0 } });
    palette.record(.{ .kind = .{ .index = 4 }, .value = .{ 100, 150, 200 } });

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    var item: Item = .{
        .transcript = &owned,
        .index = 0,
        .separator = false,
        .memo = &memo,
        .palette = &palette,
        .icons = &icons,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{ .width = 30, .height = 0 },
        .max = .{ .width = 30, .height = null },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    icons.enabled = false;
    const fallback = try item.widget().draw(ctx);
    const fallback_cell = cellAt(fallback, 2, 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(null, imageAt(fallback, 2, 0));
    try testing.expectEqualStrings(Look.default.running.text, fallback_cell.char.grapheme);

    icons.enabled = true;
    icons.native_animation = true;
    const n0 = try item.widget().draw(ctx);
    item.now_ms = 700;
    const n1 = try item.widget().draw(ctx);
    const tool_img0 = imageAt(n0, 2, 0) orelse return error.TestUnexpectedResult;
    const tool_img1 = imageAt(n1, 2, 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(tool_img0.img_id, tool_img1.img_id);

    owned.items.items[0].tool.state = .ok;
    owned.items.items[0].tool.job_running = true;
    const bg0 = try item.widget().draw(ctx);
    const bg_img = imageAt(bg0, 2, 0) orelse return error.TestUnexpectedResult;
    try testing.expect(bg_img.img_id != tool_img0.img_id);
    try testing.expectEqual(@as(u16, 1), bg_img.cols);
    owned.items.items[0].tool.state = .running;
    owned.items.items[0].tool.job_running = false;

    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const job_seg: row_view.Segment = &.{
        .{
            .text = Look.default.background.text,
            .resolved = Look.default.background.style,
            .animation = Look.default.background.animation,
        },
        .{ .text = " #1" },
    };
    const job_surf = try row_view.row(ctx, owner, &view_theme.default, 20, &.{job_seg}, .{
        .now_ms = 0,
        .palette = &palette,
        .icons = &icons,
    });
    const job_img = job_surf.children[0].surface.imageAt(0, 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(bg_img.img_id, job_img.img_id);
}

test "an event is a row with its mark, its source and its text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(
        testing.allocator,
        .{
            .aside = .{
                .label = try testing.allocator.dupe(u8, "bash"),
                .text = try testing.allocator.dupe(u8, "job 1 ended"),
            },
        },
    );
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try item.widget().draw(context(arena, 30));
    var row: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < 30) : (col += 1) try row.appendSlice(
        arena,
        if (cellAt(surface, col, 0)) |cell| cell.char.grapheme else " ",
    );
    try testing.expectEqualStrings("  \u{25c6} bash  job 1 ended", std.mem.trimEnd(u8, row.items, " "));
    try testing.expectEqual(default_theme.aside.fg, cellAt(surface, 2, 0).?.style.fg);
    try testing.expectEqual(default_theme.aside.fg, cellAt(surface, 4, 0).?.style.fg);
    try testing.expect(!cellAt(surface, 4, 0).?.style.bold);
    try testing.expect(!cellAt(surface, 4, 0).?.style.dim);
    try testing.expectEqual(@as(?bool, null), openState(&owned.items.items[0]));
}

test "a multi-line event starts collapsed with a muted triangle and opens to show its body" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    owned.apply(.{ .post = .{
        .name = try testing.allocator.dupe(u8, "read"),
        .text = try testing.allocator.dupe(u8, "job 2 (read) completed after 0.0s\n\nfirst line\nsecond line"),
        .origin = .jig,
        .time = 0,
    } });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };

    try testing.expectEqual(@as(?bool, false), openState(&owned.items.items[0]));
    try testing.expect(item.opens());
    const closed = try item.widget().draw(context(arena, 60));
    try testing.expectEqual(@as(u16, 1), closed.size.height);
    try testing.expectEqualStrings(
        "  \u{25c6} read  job 2 (read) completed after 0.0s \u{25b8}",
        try rowOf(arena, closed, 0),
    );
    try testing.expectEqual(default_theme.decoration.fg, cellAt(closed, 44, 0).?.style.fg);

    owned.toggleItem(0);
    try testing.expectEqual(@as(?bool, true), openState(&owned.items.items[0]));
    const open = try item.widget().draw(context(arena, 60));
    try testing.expectEqual(@as(u16, 4), open.size.height);
    try testing.expectEqualStrings(
        "  \u{25c6} read  job 2 (read) completed after 0.0s \u{25be}",
        try rowOf(arena, open, 0),
    );
    try testing.expectEqualStrings("    first line", try rowOf(arena, open, 2));
    try testing.expectEqualStrings("    second line", try rowOf(arena, open, 3));
}

test "thinking takes no rows while hidden, one label row while collapsed, and its text while expanded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    owned.apply(.{ .thinking_delta = try testing.allocator.dupe(u8, "first line\nsecond line") });
    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };

    try testing.expectEqual(@as(u16, 0), (try item.widget().draw(context(arena, 20))).size.height);

    owned.cycleThinking();
    const collapsed = try item.widget().draw(context(arena, 20));
    try testing.expectEqual(@as(u16, 1), collapsed.size.height);
    var label: std.ArrayList(u8) = .empty;
    for (2..2 + "Thinking...".len) |col| {
        const cell = cellAt(collapsed, @intCast(col), 0).?;
        try testing.expect(cell.style.italic);
        try label.appendSlice(arena, cell.char.grapheme);
    }
    try testing.expectEqualStrings("Thinking...", label.items);

    owned.cycleThinking();
    const expanded = try item.widget().draw(context(arena, 20));
    try testing.expectEqual(@as(u16, 2), expanded.size.height);
    try testing.expectEqualStrings("f", cellAt(expanded, 2, 0).?.char.grapheme);

    owned.cycleThinking();
    try testing.expectEqual(@as(u16, 0), (try item.widget().draw(context(arena, 20))).size.height);
}

test "a hidden thinking block adds no rows and no separator" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var transcript: transcripts.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    transcript.apply(.{ .thinking_delta = try testing.allocator.dupe(u8, "hm") });
    transcript.apply(.{ .text_delta = try testing.allocator.dupe(u8, "one") });
    transcript.apply(.{ .thinking_delta = try testing.allocator.dupe(u8, "hm") });
    transcript.apply(.{ .text_delta = try testing.allocator.dupe(u8, "two") });

    const builder: Builder = .{ .transcript = &transcript, .arena = arena };
    const source = builder.source();
    var heights: [4]u16 = undefined;
    for (&heights, 0..) |*height, index| {
        const widget = source.builder.buildFn(source.builder.userdata, index, 0).?;
        height.* = (try widget.draw(context(arena, 10))).size.height;
    }
    try testing.expectEqualSlices(u16, &.{ 0, 1, 0, 2 }, &heights);
}

test "a notice that only informs is dim" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{
        .notice = try protocol.Notice.initPlain(testing.allocator, .info, "kimi"),
    });
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const cell = cellAt(try item.widget().draw(context(arena, 10)), 2, 0).?;
    try testing.expect(cell.style.dim);
    try testing.expectEqual(vaxis.Color.default, cell.style.fg);
}

test "a compaction item renders as a centered horizontal rule with elapsed time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(testing.allocator, .{
        .compaction = .{
            .tokens_before = 384_000,
            .tokens_after = 180_000,
            .elapsed_ms = (3 * 60 + 14) * std.time.ms_per_s,
        },
    });
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    const surface = try item.widget().draw(context(arena, 52));
    try testing.expectEqual(1, surface.size.height);
    try testing.expectEqualStrings(
        "\u{2500}\u{2500}\u{2500} Compacted from 384k to 180k tokens in 3m 14s \u{2500}\u{2500}\u{2500}",
        std.mem.trimEnd(u8, try rowOf(arena, surface, 0), " "),
    );
    try testing.expectEqualStrings(
        "Compacted from 182k to 9k tokens in 8s",
        try formatCompaction(arena, .{ .tokens_before = 182_000, .tokens_after = 9_000, .elapsed_ms = 8_400 }),
    );
    try testing.expectEqualStrings(
        "Compacted from 182k to 9k tokens in 1h 05m",
        try formatCompaction(arena, .{
            .tokens_before = 182_000,
            .tokens_after = 9_000,
            .elapsed_ms = (3600 + 5 * 60) * std.time.ms_per_s,
        }),
    );
    try testing.expectEqualStrings(
        "Compacted from 384k to 180k tokens",
        try formatCompaction(arena, .{ .tokens_before = 384_000, .tokens_after = 180_000, .elapsed_ms = null }),
    );
}

test "a notice wraps across lines and links URLs with OSC 8" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    const url = "https://example.com/oauth/authorize?client_id=abc&redirect_uri=http%3A%2F%2F127.0.0.1%3A9999%2Fcall" ++
        "back";
    try owned.items.append(testing.allocator, .{
        .notice = try protocol.Notice.initPlain(testing.allocator, .err, "a long message\nsecond line"),
    });
    const login_plain = try testing.allocator.print("MCP server work requires login: {s}.", .{url});
    defer testing.allocator.free(login_plain);
    try owned.items.append(testing.allocator, .{
        .notice = try protocol.Notice.initPlain(testing.allocator, .info, login_plain),
    });

    const first = try arena.create(Item);
    first.* = .{ .transcript = &owned, .index = 0, .separator = false };
    const first_surface = try first.widget().draw(context(arena, 10));
    try testing.expect(first_surface.size.height >= 3);
    try testing.expectEqual(@as(u8, 1), cellAt(first_surface, 2, 0).?.style.fg.index);

    const second = try arena.create(Item);
    second.* = .{ .transcript = &owned, .index = 1, .separator = false };
    const surface = try second.widget().draw(context(arena, 30));
    try testing.expect(surface.size.height >= 4);

    const prefix_cell = cellAt(surface, 2, 0).?;
    try testing.expectEqualStrings("", prefix_cell.link.uri);
    try testing.expect(prefix_cell.style.dim);

    var linked: std.ArrayList(u8) = .empty;
    var link_params: ?[]const u8 = null;
    for (0..surface.size.height) |row| {
        for (0..surface.size.width) |col| {
            const cell = cellAt(surface, @intCast(col), @intCast(row)) orelse continue;
            if (cell.link.uri.len == 0) continue;
            try testing.expectEqualStrings(url, cell.link.uri);
            try testing.expectEqual(default_theme.link.fg, cell.style.fg);
            try testing.expectEqual(vaxis.Style.Underline.single, cell.style.ul_style);
            try testing.expectStringStartsWith(cell.link.params, "id=");
            if (link_params) |prev| {
                try testing.expectEqualStrings(prev, cell.link.params);
            } else {
                link_params = cell.link.params;
            }
            try linked.appendSlice(arena, cell.char.grapheme);
        }
    }
    try testing.expectEqualStrings(url, linked.items);

    const md_text = try arena.print("MCP server work requires login: [Sign in]({s})", .{url});
    const md_bundle: protocol.Bundle = .{ .entries = &.{
        .{ .mime = "text/markdown", .value = .{ .text = md_text } },
    } };
    try owned.items.append(testing.allocator, .{
        .notice = .{ .kind = .info, .content = try md_bundle.dupe(testing.allocator) },
    });
    const third = try arena.create(Item);
    third.* = .{ .transcript = &owned, .index = 2, .separator = false };
    const third_surface = try third.widget().draw(context(arena, 60));
    var md_linked: std.ArrayList(u8) = .empty;
    for (0..third_surface.size.height) |row| {
        for (0..third_surface.size.width) |col| {
            const cell = cellAt(third_surface, @intCast(col), @intCast(row)) orelse continue;
            if (cell.link.uri.len == 0) continue;
            try testing.expectEqualStrings(url, cell.link.uri);
            try md_linked.appendSlice(arena, cell.char.grapheme);
        }
    }
    try testing.expectEqualStrings("Sign in", md_linked.items);
}

test "a long reply and an expanded long tool result draw every line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    // Two spaces end a line in Markdown.
    var text: std.ArrayList(u8) = .empty;
    for (0..999) |_| try text.appendSlice(arena, "a  \n");
    try text.appendSlice(arena, "z");

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(
        testing.allocator,
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, text.items)) } },
    );
    try owned.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .open = true,
        .full = true,
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
        .expanded = try .init(
            testing.allocator,
            &.{ .{ .text = text.items[0..1000] }, .{ .text = text.items[1000..] } },
        ),
    });

    const reply = try arena.create(Item);
    reply.* = .{ .transcript = &owned, .index = 0, .separator = false };
    const reply_surface = try reply.widget().draw(context(arena, 300));
    try testing.expectEqual(@as(u16, 1000), reply_surface.size.height);
    try testing.expectEqualStrings("z", cellAt(reply_surface, 2, 999).?.char.grapheme);

    const tool = try arena.create(Item);
    tool.* = .{ .transcript = &owned, .index = 1, .separator = false };
    const tool_surface = try tool.widget().draw(context(arena, 300));
    // The call row, then the result behind the gutter.
    try testing.expectEqual(@as(u16, 1003), tool_surface.size.height);
    try testing.expectEqualStrings("z", cellAt(tool_surface, 6, 1001).?.char.grapheme);
}

test "a long line without newlines draws every character" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    for ([_][]const u8{ "x", "€" }) |char| {
        var text: std.ArrayList(u8) = .empty;
        for (0..20_000) |_| try text.appendSlice(arena, char);
        try owned.items.append(
            testing.allocator,
            .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, text.items)) } },
        );
    }

    for ([_][]const u8{ "x", "€" }, 0..) |char, index| {
        const reply = try arena.create(Item);
        reply.* = .{ .transcript = &owned, .index = index, .separator = false };
        const surface = try reply.widget().draw(context(arena, 300));
        var count: usize = 0;
        for (0..surface.size.height) |row| for (2..300) |col| {
            const grapheme = cellAt(surface, @intCast(col), @intCast(row)).?.char.grapheme;
            if (std.mem.eql(u8, grapheme, char)) {
                count += 1;
            } else {
                try testing.expectEqualStrings(" ", grapheme);
            }
        };
        try testing.expectEqual(@as(usize, 20_000), count);
    }
}

test "display items draw open with pictures and collapse to one header row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();

    var img = try ui_content.imagePart(arena, tui_images.mime_png, tui_images.test_png, "Chart caption");
    img.title = .{ .text = "Chart" };
    owned.apply(.{ .display = .{
        .parts = try ui_content.dupeBody(testing.allocator, &.{img}),
        .time = 100,
    } });
    owned.apply(.{ .display = .{
        .parts = try ui_content.dupeBody(testing.allocator, &.{.{ .title = .{ .text = "Empty" } }}),
        .time = 101,
    } });

    const item = try arena.create(Item);
    item.* = .{ .transcript = &owned, .index = 0, .separator = false };
    const open_surface = try item.widget().draw(context(arena, 40));
    try testing.expect(open_surface.size.height > 1);
    try testing.expectEqual(@as(?bool, true), openState(&owned.items.items[0]));
    const open_row0 = try rowOf(arena, open_surface, 0);
    try testing.expect(std.mem.find(u8, open_row0, "Chart \u{25be}") != null);
    var pic_row: ?u16 = null;
    var pic_col: ?u16 = null;
    var caption_row: ?u16 = null;
    var caption_col: ?usize = null;
    for (0..open_surface.size.height) |row| {
        const text = try rowOf(arena, open_surface, @intCast(row));
        try testing.expect(std.mem.find(u8, text, "\u{256d}") == null);
        try testing.expect(std.mem.find(u8, text, "\u{251c}") == null);
        try testing.expect(std.mem.find(u8, text, "\u{2570}") == null);
        if (std.mem.find(u8, text, "Chart caption")) |col| {
            caption_row = @intCast(row);
            caption_col = col;
        }
    }
    var caption_italic = false;
    var stack: std.ArrayList(struct { surf: vxfw.Surface, row: u16, col: u16 }) = .empty;
    try stack.append(arena, .{ .surf = open_surface, .row = 0, .col = 0 });
    while (stack.pop()) |node| {
        for (node.surf.buffer, 0..) |cell, idx| {
            const w: usize = @max(node.surf.size.width, 1);
            const r = node.row + @as(u16, @intCast(idx / w));
            if (caption_row != null and r == caption_row.? and std.mem.eql(u8, cell.char.grapheme, "C")) {
                caption_italic = cell.style.italic;
            }
        }
        for (node.surf.images.items) |image| {
            pic_row = node.row + @as(u16, @intCast(image.row));
            pic_col = node.col + @as(u16, @intCast(image.col));
        }
        for (node.surf.children) |child| {
            try stack.append(arena, .{
                .surf = child.surface,
                .row = node.row + @as(u16, @intCast(child.origin.row)),
                .col = node.col + @as(u16, @intCast(child.origin.col)),
            });
        }
    }
    try testing.expect(pic_row != null);
    try testing.expect(pic_col.? > 10);
    try testing.expect(caption_row != null);
    try testing.expect(caption_col.? > 5);
    try testing.expect(caption_italic);
    try testing.expectEqual(pic_row.? + 2, caption_row.?);
    try testing.expectEqualStrings("", std.mem.trim(u8, try rowOf(arena, open_surface, pic_row.? + 1), " "));
    try testing.expectEqual(caption_row.? + 2, open_surface.size.height);
    try testing.expectEqualStrings("", std.mem.trim(u8, try rowOf(arena, open_surface, caption_row.? + 1), " "));

    var custom_theme = view_theme.default;
    custom_theme.caption = .{ .bold = true };
    const themed_item = try arena.create(Item);
    themed_item.* = .{ .transcript = &owned, .index = 0, .separator = false, .theme = &custom_theme };
    const themed_surface = try themed_item.widget().draw(context(arena, 40));
    var themed_bold = false;
    var themed_italic = false;
    stack.clearRetainingCapacity();
    try stack.append(arena, .{ .surf = themed_surface, .row = 0, .col = 0 });
    while (stack.pop()) |node| {
        for (node.surf.buffer, 0..) |cell, idx| {
            const w: usize = @max(node.surf.size.width, 1);
            const r = node.row + @as(u16, @intCast(idx / w));
            if (r == caption_row.? and std.mem.eql(u8, cell.char.grapheme, "C")) {
                themed_bold = cell.style.bold;
                themed_italic = cell.style.italic;
            }
        }
        for (node.surf.children) |child| {
            try stack.append(arena, .{
                .surf = child.surface,
                .row = node.row + @as(u16, @intCast(child.origin.row)),
                .col = node.col + @as(u16, @intCast(child.origin.col)),
            });
        }
    }
    try testing.expect(themed_bold);
    try testing.expect(!themed_italic);

    owned.toggleItem(0);
    const closed_surface = try item.widget().draw(context(arena, 40));
    try testing.expectEqual(@as(u16, 1), closed_surface.size.height);
    try testing.expectEqual(@as(?bool, false), openState(&owned.items.items[0]));
    const closed_row0 = try rowOf(arena, closed_surface, 0);
    try testing.expect(std.mem.find(u8, closed_row0, "Chart \u{25b8}") != null);

    try testing.expectEqual(@as(?bool, null), openState(&owned.items.items[1]));
    owned.toggleItem(1);
    try testing.expect(owned.items.items[1].display.open);
    const empty_item = try arena.create(Item);
    empty_item.* = .{ .transcript = &owned, .index = 1, .separator = false };
    const empty_surface = try empty_item.widget().draw(context(arena, 40));
    try testing.expectEqual(@as(u16, 1), empty_surface.size.height);
    const empty_row0 = try rowOf(arena, empty_surface, 0);
    try testing.expect(std.mem.find(u8, empty_row0, "Empty") != null);
    try testing.expect(std.mem.find(u8, empty_row0, "\u{25be}") == null);
}

test "long lines that end in spaces stay whole" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var text: std.ArrayList(u8) = .empty;
    for (0..100) |_| {
        try text.appendNTimes(arena, 'x', 297);
        try text.appendSlice(arena, "  \n");
    }
    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(
        testing.allocator,
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, text.items)) } },
    );

    const reply = try arena.create(Item);
    reply.* = .{ .transcript = &owned, .index = 0, .separator = false };
    try testing.expectEqual(@as(u16, 100), (try reply.widget().draw(context(arena, 300))).size.height);
}

test "an item taller than the row limit is cut at the limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var text: std.ArrayList(u8) = .empty;
    for (0..70_000) |_| try text.appendSlice(arena, "a\n");
    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    try owned.items.append(
        testing.allocator,
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "one")) } },
    );
    try owned.items.append(
        testing.allocator,
        .{ .user = .{ .text = try testing.allocator.dupe(u8, text.items), .time = 0 } },
    );

    const prompt = try arena.create(Item);
    prompt.* = .{ .transcript = &owned, .index = 1, .separator = true };
    const surface = try prompt.widget().draw(context(arena, 4));
    try testing.expectEqual(@as(u16, std.math.maxInt(u16) - 2), surface.size.height);
}

test "a call highlights its body the first time it shows open" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();
    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    owned.languages = &languages;
    const source = "local x = 1";
    const body = [_]ui_content.Part{try ui_content.textPart(arena, "text/x-lua", source)};
    owned.apply(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), testing.allocator, .{
        .call_id = "call",
        .name = "lua",
        .summary = .{ .text = "lua" },
        .body = &body,
    }) });
    const call = owned.items.items[0].tool;

    var memo: Memo = .init(testing.allocator);
    defer memo.deinit();
    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo };
    _ = try item.widget().draw(context(arena, 40));
    try testing.expectEqual(0, call.call_tokens.len);

    call.open = true;
    _ = try item.widget().draw(context(arena, 40));
    try testing.expectEqualStrings(source, call.call_expanded.text);
    try testing.expect(std.mem.findScalar(?syntax.Kind, call.call_tokens, .keyword) != null);
}

test "drawing an open call twice while a grammar loads keeps first surface cells valid" {
    if (helpers.grammars_dir.len == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();
    const Signaler = struct {
        const Self = @This();
        io: std.Io,
        event: std.Io.Event = .unset,

        fn onReady(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.event.set(self.io);
        }
    };
    var signaler: Signaler = .{ .io = testing.io };
    languages.enableAsync(.{ .ctx = &signaler, .call = Signaler.onReady });

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    owned.languages = &languages;
    const call_src = "local alpha = 1";
    const result_src = "return alpha + 2";
    const call_body = [_]ui_content.Part{try ui_content.textPart(arena, "text/x-lua", call_src)};
    const result_body = [_]ui_content.Part{try ui_content.textPart(arena, "text/x-lua", result_src)};
    owned.apply(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), testing.allocator, .{
        .call_id = "call",
        .name = "lua",
        .summary = .{ .text = "lua" },
        .body = &call_body,
    }) });
    owned.apply(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), testing.allocator, .{
        .call_id = "call",
        .summary = .{ .text = "ok" },
        .body = &result_body,
        .is_error = false,
        .time = 1,
    }) });
    const call = owned.items.items[0].tool;
    call.open = true;

    var memo_a: Memo = .init(testing.allocator);
    defer memo_a.deinit();
    var memo_b: Memo = .init(testing.allocator);
    defer memo_b.deinit();

    const item_a: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo_a };
    const item_b: Item = .{ .transcript = &owned, .index = 0, .separator = false, .memo = &memo_b };

    const surface_a = try item_a.widget().draw(context(arena, 40));
    try testing.expect(languages.hasLoading());
    const call_ptr = call.call_expanded.text.ptr;
    const result_ptr = call.expanded.text.ptr;

    _ = try item_b.widget().draw(context(arena, 40));
    try testing.expectEqual(call_ptr, call.call_expanded.text.ptr);
    try testing.expectEqual(result_ptr, call.expanded.text.ptr);

    var drawn_a: std.ArrayList(u8) = .empty;
    for (0..surface_a.size.height) |row| {
        try drawn_a.appendSlice(arena, try rowOf(arena, surface_a, @intCast(row)));
        try drawn_a.append(arena, '\n');
    }
    try testing.expect(std.mem.find(u8, drawn_a.items, call_src) != null);
    try testing.expect(std.mem.find(u8, drawn_a.items, result_src) != null);

    try signaler.event.wait(testing.io);
    try testing.expect(languages.drainReady());

    _ = try item_a.widget().draw(context(arena, 40));
    try testing.expect(std.mem.findScalar(?syntax.Kind, call.call_tokens, .keyword) != null);
    try testing.expect(std.mem.findScalar(?syntax.Kind, call.tokens, .keyword) != null);
    try testing.expectEqual(@as(usize, 0), call.call_source.len);
    try testing.expectEqual(@as(usize, 0), call.source.len);
}

test "tool_result arriving after call highlight still renders result body" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();
    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    owned.languages = &languages;
    const call_body = [_]ui_content.Part{try ui_content.textPart(arena, "text/plain", "call body")};
    owned.apply(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), testing.allocator, .{
        .call_id = "call",
        .name = "bash",
        .summary = .{ .text = "echo hi" },
        .body = &call_body,
    }) });
    const call = owned.items.items[0].tool;
    call.open = true;

    const item: Item = .{ .transcript = &owned, .index = 0, .separator = false };
    _ = try item.widget().draw(context(arena, 40));
    try testing.expectEqualStrings("call body", call.call_expanded.text);

    const result_body = [_]ui_content.Part{try ui_content.textPart(arena, "text/plain", "result body")};
    owned.apply(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), testing.allocator, .{
        .call_id = "call",
        .summary = .{ .text = "ok" },
        .body = &result_body,
        .is_error = false,
        .time = 1,
    }) });
    _ = try item.widget().draw(context(arena, 40));
    try testing.expectEqualStrings("result body", call.expanded.text);
}

test "a group renders only the chevron icon" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();
    owned.setToolGroupMin(2);
    for ([_]struct { id: []const u8, name: []const u8, icon: []const u8 }{
        .{ .id = "c1", .name = "read", .icon = "file" },
        .{ .id = "c2", .name = "read", .icon = "file" },
        .{ .id = "c3", .name = "edit", .icon = "pencil" },
    }) |entry| {
        owned.apply(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), testing.allocator, .{
            .call_id = entry.id,
            .name = entry.name,
            .icon = entry.icon,
            .summary = .{ .text = "a.zig" },
        }) });
        owned.apply(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), testing.allocator, .{
            .call_id = entry.id,
            .summary = .{ .text = "ok" },
            .is_error = false,
            .time = 1,
        }) });
    }
    const places = try owned.places(arena);
    try testing.expect(places[0].group != null);

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const item: Item = .{
        .transcript = &owned,
        .index = 0,
        .separator = false,
        .place = places[0],
        .icons = &icons,
    };
    const surface = try item.widget().draw(context(arena, 60));
    var image_cols: usize = 0;
    for (0..surface.size.width) |col| {
        if (imageAt(surface, @intCast(col), 0) != null) image_cols += 1;
    }
    try testing.expectEqual(@as(usize, 1), image_cols);
}

test "surface with nested foldable image/png part renders Picture inline under its section" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var owned: transcripts.Transcript = .init(testing.allocator);
    defer owned.deinit();

    const nested_img = try ui_content.imagePart(arena, tui_images.mime_png, tui_images.test_png, "Nested diagram");
    const parts = [_]ui_content.Part{
        .{
            .title = .{ .text = "Overview" },
            .bundle = .{ .entries = &.{.{ .mime = ui_content.mime_plain, .value = .{ .text = "Intro paragraph" } }} },
        },
        .{
            .title = .{ .text = "Architecture" },
            .fold = .expanded,
            .id = "arch",
            .parts = &.{nested_img},
        },
    };
    owned.setSurface("Design", &parts, null);
    try testing.expectEqual(@as(usize, 1), owned.items.items.len);
    const disp = &owned.items.items[0].display;
    try testing.expectEqual(@as(usize, 1), disp.pictures.len);
    try testing.expect(!disp.pictures[0].hidden);

    const item = try arena.create(Item);
    item.* = .{ .transcript = &owned, .index = 0, .separator = false };
    const expanded = try item.widget().draw(context(arena, 50));

    var overview_row: ?u16 = null;
    var arch_row: ?u16 = null;
    var caption_row: ?u16 = null;
    for (0..expanded.size.height) |row| {
        const line = try rowOf(arena, expanded, @intCast(row));
        if (std.mem.find(u8, line, "Overview") != null) overview_row = @intCast(row);
        if (std.mem.find(u8, line, "Architecture") != null) arch_row = @intCast(row);
        if (std.mem.find(u8, line, "Nested diagram") != null) caption_row = @intCast(row);
    }
    var pic_row: ?u16 = null;
    var pic_col: ?u16 = null;
    var stack: std.ArrayList(struct { surf: vxfw.Surface, row: u16, col: u16 }) = .empty;
    try stack.append(arena, .{ .surf = expanded, .row = 0, .col = 0 });
    while (stack.pop()) |node| {
        for (node.surf.images.items) |image| {
            pic_row = node.row + @as(u16, @intCast(image.row));
            pic_col = node.col + @as(u16, @intCast(image.col));
        }
        for (node.surf.children) |child| {
            try stack.append(arena, .{
                .surf = child.surface,
                .row = node.row + @as(u16, @intCast(child.origin.row)),
                .col = node.col + @as(u16, @intCast(child.origin.col)),
            });
        }
    }
    try testing.expect(overview_row != null);
    try testing.expect(arch_row != null);
    try testing.expect(pic_row != null);
    try testing.expect(caption_row != null);
    try testing.expect(overview_row.? < arch_row.?);
    try testing.expect(arch_row.? < pic_row.?);
    try testing.expect(pic_row.? < caption_row.?);
    try testing.expect(pic_col.? >= 2);

    const arch_key = disp.sections[2].key;
    owned.toggleFold(0, arch_key);
    try testing.expect(disp.pictures[0].hidden);

    const collapsed = try item.widget().draw(context(arena, 50));
    var collapsed_pics: usize = 0;
    stack.clearRetainingCapacity();
    try stack.append(arena, .{ .surf = collapsed, .row = 0, .col = 0 });
    while (stack.pop()) |node| {
        collapsed_pics += node.surf.images.items.len;
        for (node.surf.children) |child| {
            try stack.append(arena, .{
                .surf = child.surface,
                .row = node.row + @as(u16, @intCast(child.origin.row)),
                .col = node.col + @as(u16, @intCast(child.origin.col)),
            });
        }
    }
    try testing.expectEqual(@as(usize, 0), collapsed_pics);

    owned.toggleFold(0, arch_key);
    try testing.expect(!disp.pictures[0].hidden);
    const reopened = try item.widget().draw(context(arena, 50));
    var reopened_pics: usize = 0;
    stack.clearRetainingCapacity();
    try stack.append(arena, .{ .surf = reopened, .row = 0, .col = 0 });
    while (stack.pop()) |node| {
        reopened_pics += node.surf.images.items.len;
        for (node.surf.children) |child| {
            try stack.append(arena, .{
                .surf = child.surface,
                .row = node.row + @as(u16, @intCast(child.origin.row)),
                .col = node.col + @as(u16, @intCast(child.origin.col)),
            });
        }
    }
    try testing.expectEqual(@as(usize, 1), reopened_pics);

    var captionless = try ui_content.imagePart(arena, tui_images.mime_png, tui_images.test_png, null);
    captionless.title = .{ .text = "Only PNG" };
    const top_part: ui_content.Part = .{
        .title = .{ .text = "Top" },
        .bundle = .{ .entries = &.{.{ .mime = ui_content.mime_plain, .value = .{ .text = "Hi" } }} },
    };
    owned.setSurface("Design", &.{ top_part, captionless }, null);
    const captionless_surf = try item.widget().draw(context(arena, 50));
    var png_pics: usize = 0;
    stack.clearRetainingCapacity();
    try stack.append(arena, .{ .surf = captionless_surf, .row = 0, .col = 0 });
    while (stack.pop()) |node| {
        png_pics += node.surf.images.items.len;
        for (node.surf.children) |child| {
            try stack.append(arena, .{
                .surf = child.surface,
                .row = node.row + @as(u16, @intCast(child.origin.row)),
                .col = node.col + @as(u16, @intCast(child.origin.col)),
            });
        }
    }
    try testing.expectEqual(@as(usize, 1), png_pics);
    for (0..captionless_surf.size.height) |row| {
        const line = try rowOf(arena, captionless_surf, @intCast(row));
        try testing.expect(std.mem.find(u8, line, "[image: png]") == null);
    }
}

test "user attachment rows show identity, summary, Path only, custom body, raw toggle, and copy raw content" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const gpa = testing.allocator;

    var transcript: transcripts.Transcript = .init(gpa);
    defer transcript.deinit();

    const body_entries = [_]ui_content.Bundle.Entry{.{
        .mime = ui_content.mime_plain,
        .value = .{ .text = "Custom Body" },
    }};
    const body_parts = [_]ui_content.Part{.{ .bundle = .{ .entries = &body_entries } }};
    const payloads = [_]attachments.AttachmentPayload{
        .{ .reference = .{
            .provider = try gpa.dupe(u8, "task"),
            .value = try gpa.dupe(u8, "jig-ui/T-210"),
            .display = try gpa.dupe(u8, "#jig-ui/T-210"),
            .content = .{ .text = try gpa.dupe(u8, "RAW MODEL CONTENT") },
            .mime = try gpa.dupe(u8, "text/markdown"),
            .summary = try .init(gpa, &.{.{ .text = "Spec summary" }}),
            .body = try owned_mod.dupe(gpa, @as(ui_content.Body, &body_parts)),
            .path_only = true,
        } },
    };
    const owned_payloads = try gpa.dupe(attachments.AttachmentPayload, &payloads);
    try transcript.addUser(.{
        .text = try gpa.dupe(u8, "check #jig-ui/T-210"),
        .payloads = owned_payloads,
    }, false);

    const builder: Builder = .{
        .transcript = &transcript,
        .arena = arena,
        .places = try transcript.places(arena),
    };
    const draw_source = builder.source();
    const k0 = keyOf(&transcript.items.items[0], 60, .wcwidth, 0);
    const collapsed = try draw_source.builder.buildFn(draw_source.builder.userdata, 0, 0).?.draw(context(arena, 60));
    try testing.expectEqual(@as(u16, 3), collapsed.size.height);
    const spacer_text = try rowOf(arena, collapsed, 1);
    try testing.expectEqualStrings("", std.mem.trim(u8, spacer_text, " "));
    const collapsed_text = try rowOf(arena, collapsed, 2);
    const name_pos = std.mem.find(u8, collapsed_text, "#jig-ui/T-210").?;
    const po_pos = std.mem.find(u8, collapsed_text, "Path only").?;
    const sum_pos = std.mem.find(u8, collapsed_text, "Spec summary").?;
    const chev_pos = std.mem.find(u8, collapsed_text, "\u{25b8}").?;
    try testing.expect(name_pos < po_pos and po_pos < sum_pos and sum_pos < chev_pos);
    try testing.expectEqual(view_theme.default.user_mark.fg, cellAt(collapsed, 0, 0).?.style.fg);
    if (cellAt(collapsed, 0, 1)) |cell| try testing.expect(cell.style.fg == .default);
    if (cellAt(collapsed, 0, 2)) |cell| try testing.expect(cell.style.fg == .default);
    try testing.expectEqual(view_theme.default.reference.fg, cellAt(collapsed, @intCast(name_pos), 2).?.style.fg);
    try testing.expectEqual(@as(?bool, false), openState(&transcript.items.items[0]));

    transcript.toggleUserAttachment(0, 0);
    const k1 = keyOf(&transcript.items.items[0], 60, .wcwidth, 0);
    try testing.expect(k0.revision != k1.revision);
    try testing.expectEqual(@as(?bool, true), openState(&transcript.items.items[0]));
    const expanded = try draw_source.builder.buildFn(draw_source.builder.userdata, 0, 0).?.draw(context(arena, 60));
    var expanded_buf: std.ArrayList(u8) = .empty;
    for (0..expanded.size.height) |r| {
        try expanded_buf.appendSlice(arena, try rowOf(arena, expanded, @intCast(r)));
        try expanded_buf.append(arena, '\n');
    }
    try testing.expect(std.mem.find(u8, expanded_buf.items, "\u{25be}") != null);
    try testing.expect(std.mem.find(u8, expanded_buf.items, "\u{256d}") != null);
    try testing.expect(std.mem.find(u8, expanded_buf.items, "\u{2570}") != null);
    try testing.expect(std.mem.find(u8, expanded_buf.items, "Custom Body") != null);
    try testing.expect(std.mem.find(u8, expanded_buf.items, "[Raw]") != null);
    try testing.expect(std.mem.find(u8, expanded_buf.items, "\u{29c9}") != null);

    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(gpa);
    try expanded.hitTest(gpa, &hits, .{ .row = 4, .col = 57 });
    var copy_ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = arena, .cmds = .empty, .redraw = false };
    try hits.items[hits.items.len - 1].widget.handleEvent(&copy_ctx, .{
        .mouse = .{ .row = 0, .col = 0, .button = .left, .mods = .{}, .type = .release },
    });
    try testing.expect(copy_ctx.cmds.items.len == 1);
    try testing.expectEqualStrings(
        "RAW MODEL CONTENT",
        copy_ctx.cmds.items[0].copy_to_clipboard.mime.items[0].data,
    );

    transcript.toggleUserAttachmentRaw(0, 0);
    const raw_surf = try draw_source.builder.buildFn(draw_source.builder.userdata, 0, 0).?.draw(context(arena, 60));
    var raw_buf: std.ArrayList(u8) = .empty;
    for (0..raw_surf.size.height) |r| {
        try raw_buf.appendSlice(arena, try rowOf(arena, raw_surf, @intCast(r)));
        try raw_buf.append(arena, '\n');
    }
    try testing.expect(std.mem.find(u8, raw_buf.items, "RAW MODEL CONTENT") != null);
    try testing.expect(std.mem.find(u8, raw_buf.items, "[Formatted]") != null);

    var path_only_tx: transcripts.Transcript = .init(gpa);
    defer path_only_tx.deinit();
    const po_payloads = try gpa.dupe(attachments.AttachmentPayload, &.{
        .{ .reference = .{
            .provider = try gpa.dupe(u8, "file"),
            .value = try gpa.dupe(u8, "big.txt"),
            .display = try gpa.dupe(u8, "@big.txt"),
            .content = .{ .text = try gpa.dupe(u8, "[Path only: /work/big.txt]") },
            .mime = try gpa.dupe(u8, "text/plain"),
            .summary = .{ .text = try gpa.dupe(u8, "2005 lines · 8 KB") },
            .file = .{ .path = try gpa.dupe(u8, "/work/big.txt"), .start = 1 },
            .path_only = true,
        } },
    });
    try path_only_tx.addUser(.{
        .text = try gpa.dupe(u8, "@big.txt"),
        .payloads = po_payloads,
    }, false);
    const po_builder: Builder = .{
        .transcript = &path_only_tx,
        .arena = arena,
        .places = try path_only_tx.places(arena),
    };
    const po_widget = po_builder.source().builder.buildFn(po_builder.source().builder.userdata, 0, 0).?;
    const po_surf = try po_widget.draw(context(arena, 60));
    const po_row = try rowOf(arena, po_surf, 2);
    const first_po = std.mem.find(u8, po_row, "Path only").?;
    try testing.expect(std.mem.find(u8, po_row[first_po + "Path only".len ..], "Path only") == null);
    try testing.expect(std.mem.find(u8, po_row, "2005 lines · 8 KB") != null);

    path_only_tx.toggleUserAttachment(0, 0);
    const po_open_w = po_builder.source().builder.buildFn(po_builder.source().builder.userdata, 0, 0).?;
    const po_open_surf = try po_open_w.draw(context(arena, 60));
    const po_body_row = try rowOf(arena, po_open_surf, 4);
    try testing.expect(std.mem.find(u8, po_body_row, "1  [Path only") == null);
    try testing.expect(std.mem.find(u8, po_body_row, "[Path only: /work/big.txt]") != null);
}

test "expanded user file attachment uses bounded scroll box, full toggle, and re-highlights on grammar load" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const gpa = testing.allocator;

    var transcript: transcripts.Transcript = .init(gpa);
    defer transcript.deinit();

    var source_buf: std.ArrayList(u8) = .empty;
    for (1..25) |line_no| {
        try source_buf.print(arena, "local v{d} = {d}\n", .{ line_no, line_no });
    }
    const payloads = try gpa.dupe(attachments.AttachmentPayload, &.{
        .{ .reference = .{
            .provider = try gpa.dupe(u8, "file"),
            .value = try gpa.dupe(u8, "demo.lua"),
            .display = try gpa.dupe(u8, "@demo.lua"),
            .content = .{ .text = try gpa.dupe(u8, source_buf.items) },
            .mime = try gpa.dupe(u8, "text/plain"),
            .icon = try gpa.dupe(u8, "file"),
            .summary = .{ .text = try gpa.dupe(u8, "24 lines · 312 B") },
            .file = .{ .path = try gpa.dupe(u8, "/work/demo.lua"), .start = 1 },
        } },
    });
    try transcript.addUser(.{
        .text = try gpa.dupe(u8, "review @demo.lua"),
        .payloads = payloads,
    }, false);
    transcript.toggleUserAttachment(0, 0);

    var look: Look = .of(.{});
    look.open_call_rows = 4;
    const builder: Builder = .{
        .transcript = &transcript,
        .arena = arena,
        .places = try transcript.places(arena),
        .look = &look,
    };
    const draw_source = builder.source();
    const clamped = try draw_source.builder.buildFn(draw_source.builder.userdata, 0, 0).?.draw(context(arena, 60));
    try testing.expectEqual(@as(u16, 9), clamped.size.height);
    try testing.expect(std.mem.find(u8, try rowOf(arena, clamped, 4), "local v1 = 1") != null);
    try testing.expect(std.mem.find(u8, try rowOf(arena, clamped, 7), "local v4 = 4") != null);
    try testing.expect(std.mem.find(u8, try rowOf(arena, clamped, 8), "24 lines") != null);
    try testing.expect(std.mem.find(u8, try rowOf(arena, clamped, 8), "[Raw]") != null);
    try testing.expect(std.mem.find(u8, try rowOf(arena, clamped, 8), "show all \u{2195}") != null);
    try testing.expectEqualStrings("\u{2503}", cellAt(clamped, 59, 4).?.char.grapheme);

    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(gpa);
    try clamped.hitTest(gpa, &hits, .{ .row = 5, .col = 10 });
    var found_place: ?AttachmentPlace = null;
    for (hits.items) |hit| {
        if (attachmentBoxOf(hit.widget, 2)) |place| {
            found_place = place;
            var wheel_ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = arena, .cmds = .empty, .redraw = false };
            try hit.widget.handleEvent(&wheel_ctx, .{
                .mouse = .{ .row = 0, .col = 0, .button = .wheel_down, .mods = .{}, .type = .press },
            });
            try testing.expect(wheel_ctx.consume_event);
            break;
        }
    }
    try testing.expectEqualDeep(@as(?AttachmentPlace, .{ .index = 0, .att_index = 0 }), found_place);
    const scrolled = try draw_source.builder.buildFn(draw_source.builder.userdata, 0, 0).?.draw(context(arena, 60));
    try testing.expect(std.mem.find(u8, try rowOf(arena, scrolled, 4), "local v3 = 3") != null);

    transcript.toggleUserAttachmentFull(0, 0);
    const full_surf = try draw_source.builder.buildFn(draw_source.builder.userdata, 0, 0).?.draw(context(arena, 60));
    try testing.expect(full_surf.size.height > clamped.size.height);
    try testing.expect(std.mem.find(u8, try rowOf(arena, full_surf, 2), "\u{2195}") != null);
    try testing.expect(
        std.mem.find(u8, try rowOf(arena, full_surf, full_surf.size.height - 1), "show less \u{2195}") != null,
    );

    if (helpers.grammars_dir.len > 0) {
        var languages: syntax.Languages = try .init(gpa, testing.io, &.{helpers.grammars_dir});
        defer languages.deinit();
        transcript.languages = &languages;
        languages.generation +%= 1;
        const highlighted = try draw_source.builder.buildFn(
            draw_source.builder.userdata,
            0,
            0,
        ).?.draw(context(arena, 60));
        const kw_cell = cellAt(highlighted, 8, 4).?;
        try testing.expectEqualStrings("l", kw_cell.char.grapheme);
        try testing.expectEqual(view_theme.default.syntaxStyle(.keyword).fg, kw_cell.style.fg);
    }
}

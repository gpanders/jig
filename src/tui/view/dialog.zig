//! Dialogs shown above the workspace: confirms, selects and inputs from the
//! core, and pickers of the TUI itself.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const editors = @import("../editor.zig");
const dialogs = @import("../../ui/dialog.zig");
const content = @import("../../ui/content.zig");
const themes = @import("theme.zig");
const Theme = themes.Theme;
const styleOf = @import("text.zig").styleOf;

const Allocator = std.mem.Allocator;
const Dialog = dialogs.Dialog;
const Item = dialogs.Item;

/// The most items that a list shows at once.
const list_rows = 10;
/// The widest that a dialog draws.
const max_width = 80;

const confirm_items = [_]Item{ .{ .label = "Yes" }, .{ .label = "No" } };

/// Who answers a dialog.
pub const Source = enum {
    core,
    model_picker,
    thinking_picker,
    command_palette,
    session_picker,
    compact_input,
    rename_session,
    agent_picker,
};

const List = struct {
    /// An index into the items.
    selected: u32,
    filter: editors.Editor,
    /// The first of the matching items that is shown.
    top: u32 = 0,
};

const State = union(enum) {
    list: List,
    field: editors.Editor,

    fn deinit(self: *State) void {
        switch (self.*) {
            .list => |*list| list.filter.deinit(),
            .field => |*field| field.deinit(),
        }
        self.* = undefined;
    }
};

pub const Open = struct {
    /// Owned.
    dialog: Dialog,
    source: Source,
    state: State,

    fn items(self: *const Open) []const Item {
        return switch (self.dialog.body) {
            .confirm => &confirm_items,
            .select => |select| select.items,
            .input => &.{},
        };
    }

    fn answered(self: *const Open, answer: dialogs.Answer) Outcome {
        return .{ .answered = .{ .source = self.source, .reply = .{ .id = self.dialog.id, .answer = answer } } };
    }

    fn deinit(self: *Open, gpa: Allocator) void {
        self.state.deinit();
        self.dialog.deinit(gpa);
        self.* = undefined;
    }
};

/// A reply of the user to the dialog on top. Its text lives until the next key.
pub const Answered = struct {
    source: Source,
    reply: dialogs.Reply,
};

/// Result of handling a key in the topmost dialog.
pub const Outcome = union(enum) {
    /// No dialog is open.
    none,
    /// The dialog had no use for the key.
    ignored,
    handled,
    answered: Answered,
    /// The user toggled cwd vs all directories in the session picker.
    toggle_sessions_scope,
};

pub const Dialogs = struct {
    gpa: Allocator,
    /// The newest last.
    open: std.ArrayList(Open) = .empty,

    pub fn init(gpa: Allocator) Dialogs {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Dialogs) void {
        for (self.open.items) |*open| open.deinit(self.gpa);
        self.open.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn isEmpty(self: *const Dialogs) bool {
        return self.open.items.len == 0;
    }

    /// Shows `dialog` on top, taking ownership of it. Ignores `dialog` when
    /// `source` already shows one with its id.
    pub fn show(self: *Dialogs, dialog: Dialog, source: Source) !void {
        errdefer dialog.deinit(self.gpa);
        for (self.open.items) |open| if (open.source == source and open.dialog.id == dialog.id) {
            return dialog.deinit(self.gpa);
        };
        var state: State = switch (dialog.body) {
            .confirm => .{ .list = .{ .selected = 1, .filter = .init(self.gpa) } },
            .select => |select| .{ .list = .{
                .selected = @min(select.selected, @as(u32, @intCast(select.items.len)) -| 1),
                .filter = .init(self.gpa),
            } },
            .input => |input| field: {
                var editor: editors.Editor = .init(self.gpa);
                errdefer editor.deinit();
                const value = try self.gpa.print("{f}", .{std.unicode.fmtUtf8(input.value)});
                defer self.gpa.free(value);
                try editor.insert(value);
                break :field .{ .field = editor };
            },
        };
        errdefer state.deinit();
        try self.open.append(self.gpa, .{ .dialog = dialog, .source = source, .state = state });
    }

    /// Closes the dialog `id` from `source`, when it is open.
    pub fn close(self: *Dialogs, source: Source, id: u32) void {
        for (self.open.items, 0..) |*open, index| {
            if (open.source != source or open.dialog.id != id) continue;
            open.deinit(self.gpa);
            _ = self.open.orderedRemove(index);
            return;
        }
    }

    /// Closes the dialog on top.
    pub fn pop(self: *Dialogs) void {
        var open = self.open.pop() orelse return;
        open.deinit(self.gpa);
    }

    pub fn clear(self: *Dialogs) void {
        for (self.open.items) |*open| open.deinit(self.gpa);
        self.open.clearRetainingCapacity();
    }

    /// The dialog on top.
    pub fn top(self: *const Dialogs) ?*Open {
        if (self.open.items.len == 0) return null;
        return &self.open.items[self.open.items.len - 1];
    }

    /// Gives `key` to the dialog on top.
    pub fn handleKey(self: *Dialogs, key: vaxis.Key) !Outcome {
        const open = self.top() orelse return .none;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
            return open.answered(.cancel);
        }
        if (open.source == .session_picker and key.matches('a', .{ .alt = true })) {
            return .toggle_sessions_scope;
        }
        switch (open.state) {
            .list => |*list| {
                const items = open.items();
                const filterable = open.dialog.body == .select;
                const filter = if (filterable) list.filter.slice() else "";
                if (key.matches(vaxis.Key.enter, .{})) {
                    if (!matches(items, filter, list.selected)) return .handled;
                    return switch (open.dialog.body) {
                        .confirm => open.answered(.{ .confirm = list.selected == 0 }),
                        else => open.answered(.{ .select = list.selected }),
                    };
                }
                if (key.matches(vaxis.Key.down, .{}) or
                    key.matches('n', .{ .ctrl = true }) or
                    key.matches(vaxis.Key.tab, .{}))
                {
                    list.selected = step(items, filter, list.selected, true);
                    return .handled;
                }
                if (key.matches(vaxis.Key.up, .{}) or
                    key.matches('p', .{ .ctrl = true }) or
                    key.matches(vaxis.Key.tab, .{ .shift = true }))
                {
                    list.selected = step(items, filter, list.selected, false);
                    return .handled;
                }
                if (!filterable) {
                    if (open.dialog.body == .confirm) {
                        if (key.matches('y', .{})) return open.answered(.{ .confirm = true });
                        if (key.matches('n', .{})) return open.answered(.{ .confirm = false });
                    }
                    return .ignored;
                }
                const before_len = list.filter.text.items.len;
                if (!try list.filter.handleKey(key, std.math.maxInt(u16))) return .ignored;
                if (list.filter.text.items.len != before_len) {
                    list.selected = firstMatch(items, list.filter.slice()) orelse list.selected;
                    list.top = 0;
                }
                return .handled;
            },
            .field => |*field| {
                if (key.matches(vaxis.Key.enter, .{})) return open.answered(.{ .input = field.slice() });
                if (key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{})) return .ignored;
                if (!try field.handleKey(key, std.math.maxInt(u16))) return .ignored;
                return .handled;
            },
        }
    }

    /// The dialog that has the focus.
    pub const Focus = struct { source: Source, id: u32 };

    pub fn focused(self: *const Dialogs) ?Focus {
        const open = self.top() orelse return null;
        return .{ .source = open.source, .id = open.dialog.id };
    }

    /// Gives the first line of pasted `text` to the dialog `to`, as if it
    /// was typed, when that dialog is still on top.
    pub fn paste(self: *Dialogs, to: Focus, text: []const u8) !void {
        if (!std.meta.eql(self.focused(), to)) return;
        const open = self.top().?;
        const raw = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
        if (raw.len == 0) return;
        const line = try self.gpa.print("{f}", .{std.unicode.fmtUtf8(raw)});
        defer self.gpa.free(line);
        switch (open.state) {
            .list => |*list| {
                if (open.dialog.body != .select) return;
                try list.filter.insert(line);
                list.selected = firstMatch(open.items(), list.filter.slice()) orelse list.selected;
                list.top = 0;
            },
            .field => |*field| try field.insert(line),
        }
    }

    /// The surfaces of the dialogs over a screen of `size`, oldest first.
    pub fn draw(
        self: *Dialogs,
        ctx: vxfw.DrawContext,
        owner: vxfw.Widget,
        theme: *const Theme,
        cursor_shape: vaxis.Cell.CursorShape,
        size: vxfw.Size,
    ) Allocator.Error![]vxfw.SubSurface {
        if (size.width < 2 or size.height == 0) return &.{};
        const children = try ctx.arena.alloc(vxfw.SubSurface, self.open.items.len);
        for (self.open.items, children, 0..) |*open, *child, index| {
            const width: u16 = @max(@min(size.width -| 2, max_width), @min(size.width, 10));
            const most: u16 = @max(size.height -| 2, 1);
            var drawer: Drawer = .{
                .ctx = ctx,
                .owner = owner,
                .theme = theme,
                .open = open,
                .cursor = if (index + 1 == self.open.items.len) cursor_shape else null,
            };
            const surface = try drawer.dialog(width, most);
            child.* = .{
                .origin = .{ .row = (size.height -| surface.size.height) / 2, .col = (size.width -| width) / 2 },
                .surface = surface,
            };
        }
        return children;
    }
};

/// Whether item `index` matches `filter`: it holds it, whatever the case.
fn matches(items: []const Item, filter: []const u8, index: u32) bool {
    if (index >= items.len) return false;
    if (filter.len == 0) return true;
    const item = items[index];
    return std.ascii.findIgnoreCase(item.label, filter) != null or
        std.ascii.findIgnoreCase(item.detail, filter) != null;
}

fn firstMatch(items: []const Item, filter: []const u8) ?u32 {
    for (0..items.len) |index| {
        if (matches(items, filter, @intCast(index))) return @intCast(index);
    }
    return null;
}

/// The next matching item after or before `from`, wrapping around.
fn step(items: []const Item, filter: []const u8, from: u32, forward: bool) u32 {
    const count = items.len;
    if (count == 0) return from;
    var index = from;
    for (0..count) |_| {
        index = if (forward) @intCast((index + 1) % count) else @intCast((index + count - 1) % count);
        if (matches(items, filter, index)) return index;
    }
    return from;
}

const Drawer = struct {
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    open: *Open,
    cursor: ?vaxis.Cell.CursorShape = null,

    fn dialog(self: *Drawer, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const inner = width -| 4;
        const room = height -| 2;
        const arena = self.ctx.arena;
        const body = if (inner == 0) vxfw.Surface.empty(self.owner) else switch (self.open.dialog.body) {
            .confirm => |confirm| confirm: {
                const question = try self.paragraph(confirm.text, inner, room -| 2);
                const choices = try self.list(inner, room -| question.size.height);
                var surface = try self.blank(inner, question.size.height + choices.size.height);
                surface.children = try arena.dupe(vxfw.SubSurface, &.{
                    .{ .origin = .{ .row = 0, .col = 0 }, .surface = question },
                    .{ .origin = .{ .row = question.size.height, .col = 0 }, .surface = choices },
                });
                break :confirm surface;
            },
            .select => try self.list(inner, room),
            .input => |input| try self.field(&self.open.state.field, input.placeholder, inner),
        };
        const title = switch (self.open.dialog.body) {
            .confirm => "",
            .select => |select| select.title,
            .input => |input| input.prompt,
        };
        return self.box(title, body, width);
    }

    fn blank(self: *Drawer, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const surface = try vxfw.Surface.init(self.ctx.arena, self.owner, .{ .width = width, .height = height });
        @memset(surface.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
        return surface;
    }

    fn line(self: *Drawer, segments: []const vaxis.Segment, width: u16) Allocator.Error!vxfw.Surface {
        const rich = try self.ctx.arena.create(vxfw.RichText);
        rich.* = .{
            .text = try self.clip(segments, width),
            .softwrap = false,
            .overflow = .clip,
            .width_basis = .parent,
        };
        const drawn = try rich.widget().draw(self.ctx.withConstraints(
            .{ .width = width, .height = 1 },
            .{ .width = width, .height = 1 },
        ));
        var background = try self.blank(width, 1);
        background.children = try self.ctx.arena.dupe(
            vxfw.SubSurface,
            &.{.{ .origin = .{ .row = 0, .col = 0 }, .surface = drawn }},
        );
        return background;
    }

    /// Truncates `segments` to `width` cells (expanding tabs to 8 cells) so
    /// very wide lines cannot overflow RichText column counters.
    fn clip(self: *Drawer, segments: []const vaxis.Segment, width: u16) Allocator.Error![]const vaxis.Segment {
        var left: usize = width;
        for (segments, 0..) |segment, index| {
            var iter = self.ctx.graphemeIterator(segment.text);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(segment.text);
                const cells = if (std.mem.eql(u8, bytes, "\t")) 8 else self.ctx.stringWidth(bytes);
                if (cells > left) {
                    const kept = try self.ctx.arena.dupe(vaxis.Segment, segments[0 .. index + 1]);
                    kept[index].text = segment.text[0..grapheme.start];
                    return kept;
                }
                left -= cells;
            }
        }
        return segments;
    }

    fn paragraph(self: *Drawer, block: content.Block, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const segments = try arena.alloc(vaxis.Segment, block.runs.len);
        for (block.runs, segments) |run, *segment| {
            segment.* = .{ .text = block.slice(run), .style = styleOf(self.theme, run.style) };
        }
        const rich = try arena.create(vxfw.RichText);
        rich.* = .{ .text = segments, .softwrap = true, .width_basis = .parent };
        const min: vxfw.Size = .{ .width = width, .height = 0 };
        const max: vxfw.MaxSize = .{ .width = width, .height = @max(height, 1) };
        const drawn = try rich.widget().draw(self.ctx.withConstraints(min, max));
        var surface = try self.blank(width, @max(drawn.size.height, 1));
        surface.children = try arena.dupe(
            vxfw.SubSurface,
            &.{.{ .origin = .{ .row = 0, .col = 0 }, .surface = drawn }},
        );
        return surface;
    }

    fn box(self: *Drawer, title: []const u8, child: vxfw.Surface, width: u16) Allocator.Error!vxfw.Surface {
        std.debug.assert(width >= 2);
        const arena = self.ctx.arena;
        const rows = child.size.height + 2;
        var surface = try self.blank(width, rows);
        const border = self.theme.decoration;
        for (0..width) |col| {
            surface.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border });
            surface.writeCell(
                @intCast(col),
                rows - 1,
                .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border },
            );
        }
        for (1..rows - 1) |row| {
            surface.writeCell(0, @intCast(row), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border });
            surface.writeCell(
                width - 1,
                @intCast(row),
                .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border },
            );
        }
        surface.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = border });
        surface.writeCell(width - 1, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = border });
        surface.writeCell(0, rows - 1, .{ .char = .{ .grapheme = "╰", .width = 1 }, .style = border });
        surface.writeCell(width - 1, rows - 1, .{ .char = .{ .grapheme = "╯", .width = 1 }, .style = border });
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 1, .col = 2 }, .surface = child });
        if (title.len > 0 and width > 6) {
            const label = try arena.print(" {s} ", .{title});
            const room: u16 = @intCast(@min(self.ctx.stringWidth(label), width - 4));
            const title_seg = try arena.dupe(vaxis.Segment, &.{.{ .text = label, .style = .{ .bold = true } }});
            const drawn = try self.line(title_seg, room);
            try children.append(arena, .{ .origin = .{ .row = 0, .col = 2 }, .surface = drawn });
        }
        surface.children = children.items;
        return surface;
    }

    fn cursorCol(self: *Drawer, text: []const u8, max_col: u16) u16 {
        var col: usize = 0;
        var iter = self.ctx.graphemeIterator(text);
        while (iter.next()) |grapheme| {
            const bytes = grapheme.bytes(text);
            col += if (std.mem.eql(u8, bytes, "\t")) 8 else self.ctx.stringWidth(bytes);
            if (col >= max_col) return max_col;
        }
        return @intCast(col);
    }

    fn field(
        self: *Drawer,
        editor: *const editors.Editor,
        placeholder: []const u8,
        width: u16,
    ) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const value = editor.slice();
        const segments = if (value.len == 0 and placeholder.len > 0)
            try arena.dupe(vaxis.Segment, &.{.{ .text = placeholder, .style = self.theme.role(.muted) }})
        else
            try arena.dupe(vaxis.Segment, &.{.{ .text = value }});
        var surface = try self.line(segments, width);
        if (self.cursor) |shape| {
            surface.cursor = .{
                .row = 0,
                .col = if (value.len == 0) 0 else self.cursorCol(value[0..editor.cursor], width -| 1),
                .shape = shape,
            };
        }
        return surface;
    }

    fn appendHighlighted(
        arena: Allocator,
        segments: *std.ArrayList(vaxis.Segment),
        text: []const u8,
        filter: []const u8,
        base: vaxis.Style,
        match_style: vaxis.Style,
    ) Allocator.Error!void {
        if (text.len == 0) return;
        if (filter.len == 0) {
            try segments.append(arena, .{ .text = text, .style = base });
            return;
        }
        var pos: usize = 0;
        while (std.ascii.findIgnoreCase(text[pos..], filter)) |rel| {
            const hit = pos + rel;
            if (hit > pos) try segments.append(arena, .{ .text = text[pos..hit], .style = base });
            try segments.append(arena, .{ .text = text[hit .. hit + filter.len], .style = match_style });
            pos = hit + filter.len;
        }
        if (pos < text.len) try segments.append(arena, .{ .text = text[pos..], .style = base });
    }

    fn list(self: *Drawer, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const items = self.open.items();
        const state = &self.open.state.list;
        const filterable = self.open.dialog.body == .select;
        const filter = if (filterable) state.filter.slice() else "";
        var rows: std.ArrayList(vxfw.SubSurface) = .empty;
        var row: u16 = 0;
        if (filterable) {
            try rows.append(arena, .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = try self.field(&state.filter, "type to filter", width),
            });
            row = 2;
        }
        var shown: std.ArrayList(u32) = .empty;
        for (0..items.len) |item| {
            if (matches(items, filter, @intCast(item))) try shown.append(arena, @intCast(item));
        }
        const room: usize = @max(@min(@as(usize, list_rows), @as(usize, height -| row)), 1);
        const at = std.mem.findScalar(u32, shown.items, state.selected) orelse 0;
        var first: usize = @min(state.top, shown.items.len);
        if (at < first) first = at;
        if (at >= first + room) first = at + 1 - room;
        state.top = @intCast(first);
        if (shown.items.len == 0) {
            const none = try arena.dupe(vaxis.Segment, &.{.{
                .text = "no match",
                .style = self.theme.role(.muted),
            }});
            try rows.append(arena, .{
                .origin = .{ .row = row, .col = 0 },
                .surface = try self.line(none, width),
            });
            row += 1;
        }
        for (shown.items[first..@min(shown.items.len, first + room)]) |item| {
            const selected = item == state.selected;
            const mark: vaxis.Style = if (selected) self.theme.selected else .{};
            const label_match: vaxis.Style = themes.merge(mark, self.theme.match);
            const entry = items[item];
            var segments: std.ArrayList(vaxis.Segment) = .empty;
            try segments.append(arena, .{ .text = if (selected) "› " else "  ", .style = self.theme.role(.accent) });
            try appendHighlighted(arena, &segments, entry.label, filter, mark, label_match);
            if (entry.detail.len > 0) {
                try segments.append(arena, .{ .text = "  " });
                try appendHighlighted(
                    arena,
                    &segments,
                    entry.detail,
                    filter,
                    self.theme.role(.muted),
                    themes.merge(self.theme.role(.muted), self.theme.match),
                );
            }
            try rows.append(arena, .{
                .origin = .{ .row = row, .col = 0 },
                .surface = try self.line(segments.items, width),
            });
            row += 1;
        }
        var surface = try self.blank(width, row);
        surface.children = rows.items;
        return surface;
    }
};

const testing = std.testing;

fn owned(dialog: Dialog) !Dialog {
    return dialog.dupe(testing.allocator);
}

fn press(set: *Dialogs, key: vaxis.Key) !Outcome {
    return set.handleKey(key);
}

fn typed(text: []const u8) vaxis.Key {
    return .{ .codepoint = text[0], .text = text };
}

fn drawAll(set: *Dialogs, width: u16, height: u16) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = width, .height = height },
        .cell_size = .{},
    };
    _ = try set.draw(ctx, owner, &themes.default, .beam_blink, .{ .width = width, .height = height });
}

const fruit: Dialog = .{ .id = 7, .body = .{ .select = .{
    .title = "Fruit",
    .items = &.{ .{ .label = "apple" }, .{ .label = "banana", .detail = "yellow" }, .{ .label = "cherry" } },
    .selected = 1,
} } };

test "a pasted line wider than the screen draws clipped and keeps its whole text" {
    const wide = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(wide);

    // RichText draws a tab as eight cells.
    for ("a\t") |byte| {
        @memset(wide, byte);
        var set: Dialogs = .init(testing.allocator);
        defer set.deinit();
        try set.show(try owned(fruit), .core);
        try set.paste(set.focused().?, wide);
        try drawAll(&set, 20, 8);
        try testing.expectEqualStrings(wide, set.open.items[0].state.list.filter.slice());

        try set.show(try owned(.{ .id = 8, .body = .{ .input = .{} } }), .core);
        try set.paste(set.focused().?, wide);
        try drawAll(&set, 20, 8);
        const entered = try press(&set, .{ .codepoint = vaxis.Key.enter });
        try testing.expectEqualStrings(wide, entered.answered.reply.answer.input);
    }
}

test "a select moves its selection, filters on typing and answers on enter" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try testing.expectEqual(Outcome.none, try press(&set, typed("a")));
    try set.show(try owned(fruit), .model_picker);

    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = vaxis.Key.down }));
    var outcome = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqual(Source.model_picker, outcome.answered.source);
    try testing.expectEqual(@as(u32, 7), outcome.answered.reply.id);
    try testing.expectEqual(@as(u32, 2), outcome.answered.reply.answer.select);

    // Typing filters: "an" matches only banana, and the arrows stay on the matches.
    _ = try press(&set, typed("a"));
    _ = try press(&set, typed("n"));
    _ = try press(&set, .{ .codepoint = vaxis.Key.down });
    outcome = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqual(@as(u32, 1), outcome.answered.reply.answer.select);
    _ = try press(&set, typed("x"));
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = vaxis.Key.enter }));
    _ = try press(&set, .{ .codepoint = vaxis.Key.backspace });
    outcome = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqual(@as(u32, 1), outcome.answered.reply.answer.select);
    try drawAll(&set, 40, 12);
    const escaped = try press(&set, .{ .codepoint = vaxis.Key.escape });
    try testing.expectEqual(dialogs.Answer.cancel, escaped.answered.reply.answer);
}

test "a confirm defaults to no and answers yes or no" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    const block: content.Block = try .init(testing.allocator, &.{.{ .text = "Run it?" }});
    defer block.deinit(testing.allocator);
    try set.show(try owned(.{ .id = 3, .body = .{ .confirm = .{ .text = block } } }), .core);
    try drawAll(&set, 30, 10);

    try testing.expect(!(try press(&set, .{ .codepoint = vaxis.Key.enter })).answered.reply.answer.confirm);
    _ = try press(&set, .{ .codepoint = vaxis.Key.up });
    try testing.expect((try press(&set, .{ .codepoint = vaxis.Key.enter })).answered.reply.answer.confirm);
    try testing.expect((try press(&set, typed("y"))).answered.reply.answer.confirm);
    try testing.expectEqual(Outcome.ignored, try press(&set, typed("z")));
}

test "an input edits its value and answers its text, also when it is not UTF-8" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(.{
        .id = 4,
        .body = .{ .input = .{ .prompt = "Name", .value = "a\xe2", .placeholder = "who" } },
    }), .core);
    const first = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqualStrings("a\u{FFFD}", first.answered.reply.answer.input);
    try set.paste(set.focused().?, "b\xff\nc");
    _ = try press(&set, typed("!"));
    try testing.expectEqual(Outcome.ignored, try press(&set, .{ .codepoint = 'o', .mods = .{ .ctrl = true } }));
    const edited = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}!", edited.answered.reply.answer.input);

    try set.open.items[0].state.field.insert("\xe2");
    _ = try press(&set, .{ .codepoint = vaxis.Key.left });
    try drawAll(&set, 20, 5);
}

test "drawing dialogs on a tiny screen does not underflow" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(fruit), .core);
    for ([_]struct { u16, u16 }{ .{ 0, 0 }, .{ 1, 1 }, .{ 1, 5 }, .{ 2, 2 } }) |dims| {
        try drawAll(&set, dims[0], dims[1]);
    }
}

test "close removes only the dialog of its source" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(fruit), .core);
    try set.show(try owned(fruit), .model_picker);
    set.close(.core, 8);
    set.close(.core, 7);
    try testing.expectEqual(Source.model_picker, set.focused().?.source);
    set.pop();
    try testing.expect(set.isEmpty());
}

test "a dialog that is already open from its source stays as it is" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(fruit), .core);
    try set.open.items[0].state.list.filter.insert("b");
    try set.show(try owned(fruit), .core);
    try set.show(try owned(fruit), .model_picker);
    try testing.expectEqual(2, set.open.items.len);
    try testing.expectEqualStrings("b", set.open.items[0].state.list.filter.slice());
}

test "select filter supports readline editing, cursor placement, padding and bold match highlights" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(fruit), .session_picker);
    try testing.expectEqual(
        Outcome.toggle_sessions_scope,
        try press(&set, .{ .codepoint = 'a', .mods = .{ .alt = true } }),
    );

    // Type "foo yellow", delete word with ctrl+w, clear with ctrl+u.
    for ("foo yellow") |ch| {
        const buf = [_]u8{ch};
        try testing.expectEqual(Outcome.handled, try press(&set, typed(&buf)));
    }
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'w', .mods = .{ .ctrl = true } }));
    try testing.expectEqualStrings("foo ", set.open.items[0].state.list.filter.slice());
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'u', .mods = .{ .ctrl = true } }));
    try testing.expectEqualStrings("", set.open.items[0].state.list.filter.slice());

    for ("ELL") |ch| {
        const buf = [_]u8{ch};
        try testing.expectEqual(Outcome.handled, try press(&set, typed(&buf)));
    }
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'a', .mods = .{ .ctrl = true } }));
    try testing.expectEqual(@as(usize, 0), set.open.items[0].state.list.filter.cursor);
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'e', .mods = .{ .ctrl = true } }));
    try testing.expectEqual(@as(usize, 3), set.open.items[0].state.list.filter.cursor);

    // Draw and verify cursor, 1-row padding below filter, and bold match highlight on detail.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 12 },
        .cell_size = .{},
    };
    const drawn = try set.draw(ctx, owner, &themes.default, .beam_blink, .{ .width = 40, .height = 12 });
    const body = drawn[0].surface.children[0].surface;
    const filter_row = body.children[0];
    const item_row = body.children[1];
    try testing.expectEqual(@as(i17, 0), filter_row.origin.row);
    try testing.expectEqual(@as(i17, 2), item_row.origin.row);
    try testing.expectEqual(@as(u16, 3), filter_row.surface.cursor.?.col);
    try testing.expectEqual(vaxis.Cell.CursorShape.beam_blink, filter_row.surface.cursor.?.shape);

    // The matched "ell" inside "yellow" is bold.
    const item_rich = item_row.surface.children[0].surface;
    var found_bold_e = false;
    for (0..item_rich.size.width) |col| {
        const cell = item_rich.readCell(@intCast(col), 0);
        if (std.mem.eql(u8, cell.char.grapheme, "e") and cell.style.bold) found_bold_e = true;
    }
    try testing.expect(found_bold_e);

    const answer = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqual(@as(u32, 1), answer.answered.reply.answer.select);
}

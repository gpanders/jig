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
};

const List = struct {
    /// An index into the items.
    selected: u32,
    filter: std.ArrayList(u8) = .empty,
    /// The first of the matching items that is shown.
    top: u32 = 0,
};

const State = union(enum) {
    list: List,
    field: editors.Editor,

    fn deinit(self: *State, gpa: Allocator) void {
        switch (self.*) {
            .list => |*list| list.filter.deinit(gpa),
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
        self.state.deinit(gpa);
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

    /// Shows `dialog` on top, taking ownership of it.
    pub fn show(self: *Dialogs, dialog: Dialog, source: Source) !void {
        errdefer dialog.deinit(self.gpa);
        var state: State = switch (dialog.body) {
            .confirm => .{ .list = .{ .selected = 1 } },
            .select => |select| .{ .list = .{
                .selected = @min(select.selected, @as(u32, @intCast(select.items.len)) -| 1),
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
        errdefer state.deinit(self.gpa);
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
    pub fn handleKey(self: *Dialogs, key: vaxis.Key, width: u16) !Outcome {
        const open = self.top() orelse return .none;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
            return open.answered(.cancel);
        }
        switch (open.state) {
            .list => |*list| {
                const items = open.items();
                const filterable = open.dialog.body == .select;
                const filter = if (filterable) list.filter.items else "";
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
                if (key.matches(vaxis.Key.backspace, .{})) {
                    if (list.filter.items.len == 0) return .handled;
                    var end = list.filter.items.len - 1;
                    while (end > 0 and list.filter.items[end] & 0xc0 == 0x80) end -= 1;
                    list.filter.shrinkRetainingCapacity(end);
                } else if (key.text) |text| {
                    if (key.mods.ctrl or key.mods.alt) return .ignored;
                    try list.filter.appendSlice(self.gpa, text);
                } else return .ignored;
                list.selected = firstMatch(items, list.filter.items) orelse list.selected;
                list.top = 0;
                return .handled;
            },
            .field => |*field| {
                if (key.matches(vaxis.Key.enter, .{})) return open.answered(.{ .input = field.slice() });
                if (key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{})) return .ignored;
                const before = field.text.items.len;
                const cursor = field.cursor;
                try field.handleKey(key, width);
                if (field.text.items.len == before and field.cursor == cursor and key.text == null) return .ignored;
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
                try list.filter.appendSlice(self.gpa, line);
                list.selected = firstMatch(open.items(), list.filter.items) orelse list.selected;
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
        size: vxfw.Size,
    ) Allocator.Error![]vxfw.SubSurface {
        if (size.width < 2 or size.height == 0) return &.{};
        const children = try ctx.arena.alloc(vxfw.SubSurface, self.open.items.len);
        for (self.open.items, children) |*open, *child| {
            const width: u16 = @max(@min(size.width -| 2, max_width), @min(size.width, 10));
            const most: u16 = @max(size.height -| 2, 1);
            var drawer: Drawer = .{ .ctx = ctx, .owner = owner, .theme = theme, .open = open };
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
    return std.ascii.findIgnoreCase(items[index].label, filter) != null;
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
            .input => |input| try self.field(input.placeholder, inner),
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

    fn field(self: *Drawer, placeholder: []const u8, width: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const editor = &self.open.state.field;
        const value = editor.slice();
        const cursor_style: vaxis.Style = .{ .reverse = true };
        var segments: std.ArrayList(vaxis.Segment) = .empty;
        if (value.len == 0 and placeholder.len > 0) {
            try segments.append(arena, .{ .text = " ", .style = cursor_style });
            try segments.append(arena, .{ .text = placeholder, .style = self.theme.role(.muted) });
        } else {
            try segments.append(arena, .{ .text = value[0..editor.cursor] });
            const rest = value[editor.cursor..];
            const len = if (rest.len == 0)
                0
            else
                @min(rest.len, std.unicode.utf8ByteSequenceLength(rest[0]) catch 1);
            try segments.append(arena, .{ .text = if (len == 0) " " else rest[0..len], .style = cursor_style });
            try segments.append(arena, .{ .text = rest[len..] });
        }
        return self.line(segments.items, width);
    }

    fn list(self: *Drawer, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const items = self.open.items();
        const state = &self.open.state.list;
        const filterable = self.open.dialog.body == .select;
        const filter = if (filterable) state.filter.items else "";
        var rows: std.ArrayList(vxfw.SubSurface) = .empty;
        var row: u16 = 0;
        if (filterable) {
            const segments = if (filter.len == 0)
                try arena.dupe(vaxis.Segment, &.{.{
                    .text = "type to filter",
                    .style = self.theme.role(.muted),
                }})
            else
                try arena.dupe(vaxis.Segment, &.{
                    .{ .text = "/ ", .style = self.theme.role(.muted) },
                    .{ .text = filter },
                });
            try rows.append(arena, .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = try self.line(segments, width),
            });
            row = 1;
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
            const mark: vaxis.Style = if (selected) .{ .reverse = true } else .{};
            const entry = items[item];
            const segments = try arena.dupe(vaxis.Segment, &.{
                .{ .text = if (selected) "› " else "  ", .style = self.theme.role(.accent) },
                .{ .text = entry.label, .style = mark },
                .{ .text = if (entry.detail.len > 0) "  " else "" },
                .{ .text = entry.detail, .style = self.theme.role(.muted) },
            });
            try rows.append(arena, .{
                .origin = .{ .row = row, .col = 0 },
                .surface = try self.line(segments, width),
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
    return set.handleKey(key, 40);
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
    _ = try set.draw(ctx, owner, &themes.default, .{ .width = width, .height = height });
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
        try testing.expectEqualStrings(wide, set.open.items[0].state.list.filter.items);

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

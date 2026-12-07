//! Dialogs shown above the workspace: questions from the core, and pickers
//! of the TUI itself.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const editors = @import("../editor.zig");
const dialogs = @import("../../protocol/dialog.zig");
const content = @import("../../protocol/content.zig");
const themes = @import("theme.zig");
const Theme = themes.Theme;
const view_text = @import("text.zig");
const styleOf = view_text.styleOf;

const Allocator = std.mem.Allocator;
const Dialog = dialogs.Dialog;
const Option = dialogs.Option;
const Question = dialogs.Question;

/// The most options that a list shows at once.
const list_rows = 10;
/// The widest that a dialog draws.
const max_width = 80;

/// Who answers a dialog.
pub const Source = enum {
    core,
    model_picker,
    thinking_picker,
    command_palette,
    session_picker,
    compact_input,
    rename_session,
    session_info,
    agent_picker,
};

/// Whether `question` is a single text field.
fn isField(question: *const Question) bool {
    return question.options.len == 1 and question.options[0].input != null;
}

/// Whether typing filters the options of `question`: it is a list to pick
/// from, without text that asks something and without options that take
/// text.
fn isFilterable(question: *const Question) bool {
    if (question.text.text.len > 0) return false;
    for (question.options) |option| if (option.input != null) return false;
    return true;
}

/// The state of one question.
const Asked = struct {
    /// The option under the cursor.
    selected: u32 = 0,
    filter: editors.Editor,
    /// The first of the matching options that is shown.
    top: u32 = 0,
    /// Whether the user chose each option.
    chosen: []bool,
    /// The text of each option. Only options with `input` use theirs.
    texts: []editors.Editor,
    /// Whether the user answered the question.
    done: bool = false,

    fn init(gpa: Allocator, question: *const Question) !Asked {
        const count = question.options.len;
        const chosen = try gpa.alloc(bool, count);
        errdefer gpa.free(chosen);
        @memset(chosen, false);
        const texts = try gpa.alloc(editors.Editor, count);
        for (texts) |*text| text.* = .init(gpa);
        errdefer {
            for (texts) |*text| text.deinit();
            gpa.free(texts);
        }
        for (question.options, texts) |option, *text| {
            const input = option.input orelse continue;
            const value = try gpa.print("{f}", .{std.unicode.fmtUtf8(input.value)});
            defer gpa.free(value);
            try text.insert(value);
        }
        var asked: Asked = .{ .filter = .init(gpa), .chosen = chosen, .texts = texts };
        for (question.selected) |index| {
            if (index >= count) continue;
            if (question.multiple) chosen[index] = true;
            asked.selected = index;
        }
        return asked;
    }

    fn deinit(self: *Asked, gpa: Allocator) void {
        self.filter.deinit();
        for (self.texts) |*text| text.deinit();
        gpa.free(self.texts);
        gpa.free(self.chosen);
        self.* = undefined;
    }

    /// Chooses only the option under the cursor.
    fn chooseSelected(self: *Asked) void {
        @memset(self.chosen, false);
        self.chosen[self.selected] = true;
    }
};

pub const Open = struct {
    /// Owned.
    dialog: Dialog,
    source: Source,
    asked: []Asked,
    /// The question that shows.
    current: u32 = 0,
    /// Shows before the header in the title. Owned.
    label: []const u8 = "",

    fn question(self: *const Open) *const Question {
        return &self.dialog.questions[self.current];
    }

    fn state(self: *const Open) *Asked {
        return &self.asked[self.current];
    }

    fn answered(self: *const Open, answer: dialogs.Answer) Outcome {
        return .{ .answered = .{ .source = self.source, .reply = .{ .id = self.dialog.id, .answer = answer } } };
    }

    fn deinit(self: *Open, gpa: Allocator) void {
        for (self.asked) |*asked| asked.deinit(gpa);
        gpa.free(self.asked);
        gpa.free(self.label);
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
    /// Holds the reply of the last answer.
    replies: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) Dialogs {
        return .{ .gpa = gpa, .replies = .init(gpa) };
    }

    pub fn deinit(self: *Dialogs) void {
        for (self.open.items) |*open| open.deinit(self.gpa);
        self.open.deinit(self.gpa);
        self.replies.deinit();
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
        const asked = try self.gpa.alloc(Asked, dialog.questions.len);
        var made: usize = 0;
        errdefer {
            for (asked[0..made]) |*item| item.deinit(self.gpa);
            self.gpa.free(asked);
        }
        for (dialog.questions, asked) |*question, *item| {
            item.* = try .init(self.gpa, question);
            made += 1;
        }
        try self.open.append(self.gpa, .{ .dialog = dialog, .source = source, .asked = asked });
    }

    /// Sets the label of the dialog `id` from `source`, when it is open.
    pub fn setLabel(self: *Dialogs, source: Source, id: u32, text: []const u8) Allocator.Error!void {
        for (self.open.items) |*open| {
            if (open.source != source or open.dialog.id != id) continue;
            const copy = try self.gpa.dupe(u8, text);
            self.gpa.free(open.label);
            open.label = copy;
            return;
        }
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
        _ = self.replies.reset(.retain_capacity);
        self.open.lockPointers();
        defer self.open.unlockPointers();
        const open = self.top() orelse return .none;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
            return open.answered(.cancel);
        }
        if (open.source == .session_picker and key.matches('a', .{ .alt = true })) {
            return .toggle_sessions_scope;
        }
        const question = open.question();
        const asked = open.state();
        if (question.options.len == 0) {
            if (key.matches(vaxis.Key.enter, .{})) return self.advance(open);
            return .ignored;
        }
        if (isField(question)) {
            const text = &asked.texts[0];
            if (key.matches(vaxis.Key.enter, .{})) {
                asked.chosen[0] = true;
                return self.advance(open);
            }
            if (key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{})) return .ignored;
            if (!try text.handleKey(key, std.math.maxInt(u16))) return .ignored;
            return .handled;
        }

        const options = question.options;
        const filter = if (isFilterable(question)) asked.filter.slice() else "";
        const typing = options[asked.selected].input != null;
        if (key.matches(vaxis.Key.enter, .{})) {
            if (!matches(options, filter, asked.selected)) return .handled;
            if (!question.multiple) {
                if (typing and asked.texts[asked.selected].slice().len == 0) return .handled;
                asked.chooseSelected();
            }
            return self.advance(open);
        }
        if (key.matches(vaxis.Key.down, .{}) or
            key.matches('n', .{ .ctrl = true }) or
            key.matches(vaxis.Key.tab, .{}))
        {
            asked.selected = step(options, filter, asked.selected, true);
            return .handled;
        }
        if (key.matches(vaxis.Key.up, .{}) or
            key.matches('p', .{ .ctrl = true }) or
            key.matches(vaxis.Key.tab, .{ .shift = true }))
        {
            asked.selected = step(options, filter, asked.selected, false);
            return .handled;
        }
        if (open.asked.len > 1 and !typing) {
            if (key.matches(vaxis.Key.right, .{})) {
                open.current = @intCast((open.current + 1) % open.asked.len);
                return .handled;
            }
            if (key.matches(vaxis.Key.left, .{})) {
                open.current = @intCast((open.current + open.asked.len - 1) % open.asked.len);
                return .handled;
            }
        }
        if (typing) {
            const text = &asked.texts[asked.selected];
            if (!try text.handleKey(key, std.math.maxInt(u16))) return .ignored;
            if (question.multiple) asked.chosen[asked.selected] = text.slice().len > 0;
            return .handled;
        }
        if (question.multiple and key.matches(vaxis.Key.space, .{})) {
            asked.chosen[asked.selected] = !asked.chosen[asked.selected];
            return .handled;
        }
        if (isFilterable(question)) {
            const before_len = asked.filter.text.items.len;
            if (!try asked.filter.handleKey(key, std.math.maxInt(u16))) return .ignored;
            if (asked.filter.text.items.len != before_len) {
                asked.selected = firstMatch(options, asked.filter.slice()) orelse asked.selected;
                asked.top = 0;
            }
            return .handled;
        }
        const index = shortcut(options, key) orelse return .ignored;
        asked.selected = index;
        if (options[index].input != null) return .handled;
        if (question.multiple) {
            asked.chosen[index] = !asked.chosen[index];
            return .handled;
        }
        asked.chooseSelected();
        return self.advance(open);
    }

    /// Marks the question that shows as answered. Shows the next question
    /// that has no answer, or answers the dialog when none is left.
    fn advance(self: *Dialogs, open: *Open) !Outcome {
        open.state().done = true;
        const count = open.asked.len;
        for (1..count) |offset| {
            const next: u32 = @intCast((open.current + offset) % count);
            if (open.asked[next].done) continue;
            open.current = next;
            return .handled;
        }
        const arena = self.replies.allocator();
        const all = try arena.alloc([]const dialogs.Choice, count);
        for (open.asked, open.dialog.questions, all) |*asked, question, *out| {
            var choices: std.ArrayList(dialogs.Choice) = .empty;
            for (question.options, asked.chosen, asked.texts, 0..) |option, chosen, text, index| {
                if (!chosen) continue;
                try choices.append(arena, .{
                    .index = @intCast(index),
                    .text = if (option.input != null) try arena.dupe(u8, text.slice()) else null,
                });
            }
            out.* = choices.items;
        }
        return open.answered(.{ .chosen = all });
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
        self.open.lockPointers();
        defer self.open.unlockPointers();
        const open = self.top().?;
        const raw = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
        if (raw.len == 0) return;
        const question = open.question();
        if (question.options.len == 0) return;
        const asked = open.state();
        const line = try self.gpa.print("{f}", .{std.unicode.fmtUtf8(raw)});
        defer self.gpa.free(line);
        if (question.options[asked.selected].input != null) {
            try asked.texts[asked.selected].insert(line);
            if (question.multiple) asked.chosen[asked.selected] = true;
        } else if (isFilterable(question)) {
            try asked.filter.insert(line);
            asked.selected = firstMatch(question.options, asked.filter.slice()) orelse asked.selected;
            asked.top = 0;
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
        self.open.lockPointers();
        defer self.open.unlockPointers();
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

/// Whether option `index` matches `filter`: it holds it, whatever the case.
fn matches(options: []const Option, filter: []const u8, index: u32) bool {
    if (index >= options.len) return false;
    if (filter.len == 0) return true;
    const option = options[index];
    return std.ascii.findIgnoreCase(option.label, filter) != null or
        std.ascii.findIgnoreCase(option.detail, filter) != null;
}

fn firstMatch(options: []const Option, filter: []const u8) ?u32 {
    for (0..options.len) |index| {
        if (matches(options, filter, @intCast(index))) return @intCast(index);
    }
    return null;
}

/// The next matching option after or before `from`, wrapping around.
fn step(options: []const Option, filter: []const u8, from: u32, forward: bool) u32 {
    const count = options.len;
    if (count == 0) return from;
    var index = from;
    for (0..count) |_| {
        index = if (forward) @intCast((index + 1) % count) else @intCast((index + count - 1) % count);
        if (matches(options, filter, index)) return index;
    }
    return from;
}

/// The option that `key` picks: the digit of its place, or the first
/// letter of its label when no other label starts with it.
fn shortcut(options: []const Option, key: vaxis.Key) ?u32 {
    if (key.mods.ctrl or key.mods.alt or key.mods.super) return null;
    if (key.codepoint >= '1' and key.codepoint <= '9') {
        const index = key.codepoint - '1';
        return if (index < options.len) @intCast(index) else null;
    }
    if (key.codepoint > 0x7f) return null;
    const letter = std.ascii.toLower(@intCast(key.codepoint));
    if (!std.ascii.isAlphabetic(letter)) return null;
    var found: ?u32 = null;
    for (options, 0..) |option, index| {
        if (option.label.len == 0 or std.ascii.toLower(option.label[0]) != letter) continue;
        if (found != null) return null;
        found = @intCast(index);
    }
    return found;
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
        const open = self.open;
        const question = open.question();
        const header = if (open.asked.len == 1) question.header else "";
        const title = if (open.label.len == 0)
            header
        else if (header.len == 0)
            open.label
        else
            try self.ctx.arena.print("{s} · {s}", .{ open.label, header });
        if (inner == 0) return self.box(title, vxfw.Surface.empty(self.owner), width);
        var parts: std.ArrayList(vxfw.Surface) = .empty;
        var used: u16 = 0;
        if (open.asked.len > 1) {
            const headers = try self.tabs(inner);
            try parts.append(self.ctx.arena, headers);
            used += headers.size.height + 1;
        }
        if (question.text.text.len > 0) {
            const text = try self.paragraph(question.text, inner, room -| used -| 2);
            try parts.append(self.ctx.arena, text);
            used += text.size.height + 1;
        }
        if (isField(question)) {
            const option = question.options[0];
            const input = option.input.?;
            try parts.append(self.ctx.arena, try self.field(&open.state().texts[0], input.placeholder, inner));
        } else if (question.options.len > 0) {
            try parts.append(self.ctx.arena, try self.list(inner, room -| used));
        }
        return self.box(title, try self.stack(parts.items, inner), width);
    }

    /// `parts` from top to bottom, with a blank row between each.
    fn stack(self: *Drawer, parts: []const vxfw.Surface, width: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const children = try arena.alloc(vxfw.SubSurface, parts.len);
        var row: u16 = 0;
        for (parts, children, 0..) |part, *child, index| {
            if (index > 0) row += 1;
            child.* = .{ .origin = .{ .row = row, .col = 0 }, .surface = part };
            row += part.size.height;
        }
        var surface = try self.blank(width, @max(row, 1));
        surface.children = children;
        return surface;
    }

    /// A row with the header of each question, its mark when answered,
    /// and the one that shows in bold.
    fn tabs(self: *Drawer, width: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        var segments: std.ArrayList(vaxis.Segment) = .empty;
        for (self.open.dialog.questions, self.open.asked, 0..) |question, asked, index| {
            if (index > 0) try segments.append(arena, .{ .text = "  " });
            const name = if (question.header.len > 0) question.header else try arena.print("{d}", .{index + 1});
            const style: vaxis.Style = if (index == self.open.current) self.theme.selected else .{};
            const mark = if (asked.done) "✓ " else "";
            try segments.append(arena, .{ .text = try arena.print("{s}{s}", .{ mark, name }), .style = style });
        }
        return self.line(segments.items, width);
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
        view_text.drawBorder(&surface, .{ "╭", "╮", "╰", "╯" }, self.theme.decoration);
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 1, .col = 2 }, .surface = child });
        if (title.len > 0 and width > 6) {
            const label = try arena.print(" {s} ", .{title});
            const room: u16 = @intCast(@min(self.ctx.stringWidth(label), width - 4));
            const title_seg = try arena.dupe(vaxis.Segment, &.{.{ .text = label, .style = self.theme.strong }});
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
        const question = self.open.question();
        const options = question.options;
        const state = self.open.state();
        const filterable = isFilterable(question);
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
        for (0..options.len) |index| {
            if (matches(options, filter, @intCast(index))) try shown.append(arena, @intCast(index));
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
        for (shown.items[first..@min(shown.items.len, first + room)]) |index| {
            try rows.append(arena, .{
                .origin = .{ .row = row, .col = 0 },
                .surface = try self.optionRow(index, filter, width),
            });
            row += 1;
        }
        var surface = try self.blank(width, row);
        surface.children = rows.items;
        return surface;
    }

    fn optionRow(self: *Drawer, index: u32, filter: []const u8, width: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const question = self.open.question();
        const state = self.open.state();
        const option = question.options[index];
        const selected = index == state.selected;
        const mark: vaxis.Style = if (selected) self.theme.selected else .{};
        const label_match: vaxis.Style = themes.merge(mark, self.theme.match);
        var segments: std.ArrayList(vaxis.Segment) = .empty;
        try segments.append(arena, .{ .text = if (selected) "› " else "  ", .style = self.theme.role(.accent) });
        if (question.multiple) {
            try segments.append(arena, .{ .text = if (state.chosen[index]) "[x] " else "[ ] ", .style = mark });
        }
        try appendHighlighted(arena, &segments, option.label, filter, mark, label_match);
        var cursor_col: ?u16 = null;
        if (option.input) |input| {
            const text = &state.texts[index];
            try segments.append(arena, .{ .text = ": ", .style = mark });
            if (selected) cursor_col = self.segmentsWidth(segments.items);
            const value = text.slice();
            if (value.len == 0) {
                if (input.placeholder.len > 0) {
                    try segments.append(arena, .{ .text = input.placeholder, .style = self.theme.role(.muted) });
                }
            } else {
                if (cursor_col) |col| cursor_col = col + self.cursorCol(value[0..text.cursor], width);
                try segments.append(arena, .{ .text = value });
            }
        }
        if (option.detail.len > 0) {
            try segments.append(arena, .{ .text = "  " });
            try appendHighlighted(
                arena,
                &segments,
                option.detail,
                filter,
                self.theme.role(.muted),
                themes.merge(self.theme.role(.muted), self.theme.match),
            );
        }
        var surface = try self.line(segments.items, width);
        if (self.cursor) |shape| if (cursor_col) |col| {
            surface.cursor = .{ .row = 0, .col = @min(col, width -| 1), .shape = shape };
        };
        return surface;
    }

    fn segmentsWidth(self: *Drawer, segments: []const vaxis.Segment) u16 {
        var total: usize = 0;
        for (segments) |segment| total += self.ctx.stringWidth(segment.text);
        return @intCast(@min(total, std.math.maxInt(u16)));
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

const fruit: Dialog = .{ .id = 7, .questions = &.{.{
    .header = "Fruit",
    .options = &.{
        .{ .label = "apple" },
        .{ .label = "banana", .detail = "yellow" },
        .{ .label = "cherry" },
        .{ .label = "date" },
    },
    .selected = &.{1},
}} };

fn ownedField(id: u32, input: dialogs.Input) !Dialog {
    return owned(.{
        .id = id,
        .questions = &.{.{ .header = "Name", .options = &.{.{ .label = "", .input = input }} }},
    });
}

fn picked(outcome: Outcome) u32 {
    return outcome.answered.reply.answer.first().?.index;
}

fn enteredText(outcome: Outcome) []const u8 {
    return outcome.answered.reply.answer.first().?.text.?;
}

const enter: vaxis.Key = .{ .codepoint = vaxis.Key.enter };

test "a dialog's label shows before its header in the title" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(fruit), .core);
    try set.setLabel(.core, fruit.id, "look");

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
    const title = drawn[0].surface.children[1].surface.children[0].surface;
    var text: std.ArrayList(u8) = .empty;
    for (0..title.size.width) |col| {
        try text.appendSlice(ctx.arena, title.readCell(@intCast(col), 0).char.grapheme);
    }
    try testing.expectEqualStrings(" look · Fruit ", text.items);
}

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
        try testing.expectEqualStrings(wide, set.open.items[0].asked[0].filter.slice());

        try set.show(try ownedField(8, .{}), .core);
        try set.paste(set.focused().?, wide);
        try drawAll(&set, 20, 8);
        try testing.expectEqualStrings(wide, enteredText(try press(&set, enter)));
    }
}

test "a long list moves its selection, filters on typing and answers on enter" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try testing.expectEqual(Outcome.none, try press(&set, typed("a")));
    try set.show(try owned(fruit), .model_picker);

    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = vaxis.Key.down }));
    const outcome = try press(&set, enter);
    try testing.expectEqual(Source.model_picker, outcome.answered.source);
    try testing.expectEqual(@as(u32, 7), outcome.answered.reply.id);
    try testing.expectEqual(@as(u32, 2), picked(outcome));

    // Typing filters: "an" matches only banana, and the arrows stay on the matches.
    _ = try press(&set, typed("a"));
    _ = try press(&set, typed("n"));
    _ = try press(&set, .{ .codepoint = vaxis.Key.down });
    try testing.expectEqual(@as(u32, 1), picked(try press(&set, enter)));
    _ = try press(&set, typed("x"));
    try testing.expectEqual(Outcome.handled, try press(&set, enter));
    _ = try press(&set, .{ .codepoint = vaxis.Key.backspace });
    try testing.expectEqual(@as(u32, 1), picked(try press(&set, enter)));
    try drawAll(&set, 40, 12);
    const escaped = try press(&set, .{ .codepoint = vaxis.Key.escape });
    try testing.expectEqual(dialogs.Answer.cancel, escaped.answered.reply.answer);
}

test "a short list picks an option by its digit or the first letter of its label" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    const block: content.Block = try .init(testing.allocator, &.{.{ .text = "Run it?" }});
    defer block.deinit(testing.allocator);
    try set.show(try owned(.{ .id = 3, .questions = &.{.{
        .text = block,
        .options = &.{ .{ .label = "Yes" }, .{ .label = "No" } },
        .selected = &.{1},
    }} }), .core);
    try drawAll(&set, 30, 10);

    try testing.expectEqual(@as(u32, 1), picked(try press(&set, enter)));
    _ = try press(&set, .{ .codepoint = vaxis.Key.up });
    try testing.expectEqual(@as(u32, 0), picked(try press(&set, enter)));
    try testing.expectEqual(@as(u32, 0), picked(try press(&set, typed("y"))));
    try testing.expectEqual(@as(u32, 1), picked(try press(&set, typed("2"))));
    try testing.expectEqual(Outcome.ignored, try press(&set, typed("z")));
    try testing.expectEqual(Outcome.ignored, try press(&set, typed("3")));
}

test "a text field edits its value and answers its text, also when it is not UTF-8" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try ownedField(4, .{ .value = "a\xe2", .placeholder = "who" }), .core);
    try testing.expectEqualStrings("a\u{FFFD}", enteredText(try press(&set, enter)));
    try set.paste(set.focused().?, "b\xff\nc");
    _ = try press(&set, typed("!"));
    try testing.expectEqual(Outcome.ignored, try press(&set, .{ .codepoint = 'o', .mods = .{ .ctrl = true } }));
    try testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}!", enteredText(try press(&set, enter)));

    try set.open.items[0].asked[0].texts[0].insert("\xe2");
    _ = try press(&set, .{ .codepoint = vaxis.Key.left });
    try drawAll(&set, 20, 5);
}

test "a multiple choice toggles options and answers every chosen one" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(.{ .id = 5, .questions = &.{.{
        .options = &.{
            .{ .label = "a" },
            .{ .label = "b" },
            .{ .label = "Other", .input = .{ .placeholder = "say" } },
        },
        .multiple = true,
        .selected = &.{0},
    }} }), .core);
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = vaxis.Key.space }));
    try testing.expectEqual(Outcome.handled, try press(&set, typed("2")));
    _ = try press(&set, .{ .codepoint = vaxis.Key.down });
    _ = try press(&set, typed("x"));
    _ = try press(&set, typed("y"));
    try drawAll(&set, 30, 10);
    const outcome = try press(&set, enter);
    try testing.expectEqualDeep(
        @as([]const []const dialogs.Choice, &.{&.{ .{ .index = 1 }, .{ .index = 2, .text = "xy" } }}),
        outcome.answered.reply.answer.chosen,
    );
}

test "an option that takes text gets the keys and needs text before enter chooses it" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(.{ .id = 6, .questions = &.{.{
        .options = &.{ .{ .label = "Yes" }, .{ .label = "Other", .input = .{} } },
    }} }), .core);
    _ = try press(&set, .{ .codepoint = vaxis.Key.down });
    try testing.expectEqual(Outcome.handled, try press(&set, enter));
    _ = try press(&set, typed("y"));
    _ = try press(&set, typed("o"));
    try drawAll(&set, 30, 10);
    const outcome = try press(&set, enter);
    try testing.expectEqual(@as(u32, 1), picked(outcome));
    try testing.expectEqualStrings("yo", enteredText(outcome));
}

test "the questions of a dialog show one at a time and answer together" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(.{ .id = 9, .questions = &.{
        .{ .header = "Color", .options = &.{ .{ .label = "red" }, .{ .label = "blue" } } },
        .{ .header = "Size", .options = &.{ .{ .label = "S" }, .{ .label = "M" } }, .multiple = true },
    } }), .core);
    try testing.expectEqual(Outcome.handled, try press(&set, enter));
    try testing.expectEqual(@as(u32, 1), set.open.items[0].current);
    _ = try press(&set, .{ .codepoint = vaxis.Key.space });
    try drawAll(&set, 40, 12);
    _ = try press(&set, .{ .codepoint = vaxis.Key.left });
    _ = try press(&set, .{ .codepoint = vaxis.Key.down });
    try testing.expectEqual(Outcome.handled, try press(&set, enter));
    const outcome = try press(&set, enter);
    try testing.expectEqualDeep(
        @as([]const []const dialogs.Choice, &.{ &.{.{ .index = 1 }}, &.{.{ .index = 0 }} }),
        outcome.answered.reply.answer.chosen,
    );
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
    try set.open.items[0].asked[0].filter.insert("b");
    try set.show(try owned(fruit), .core);
    try set.show(try owned(fruit), .model_picker);
    try testing.expectEqual(2, set.open.items.len);
    try testing.expectEqualStrings("b", set.open.items[0].asked[0].filter.slice());
}

test "select filter supports readline editing, cursor placement, padding and bold match highlights" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(fruit), .session_picker);
    try testing.expectEqual(
        Outcome.toggle_sessions_scope,
        try press(&set, .{ .codepoint = 'a', .mods = .{ .alt = true } }),
    );
    const filter = &set.open.items[0].asked[0].filter;

    // Type "foo yellow", delete word with ctrl+w, clear with ctrl+u.
    for ("foo yellow") |ch| {
        const buf = [_]u8{ch};
        try testing.expectEqual(Outcome.handled, try press(&set, typed(&buf)));
    }
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'w', .mods = .{ .ctrl = true } }));
    try testing.expectEqualStrings("foo ", filter.slice());
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'u', .mods = .{ .ctrl = true } }));
    try testing.expectEqualStrings("", filter.slice());

    for ("ELL") |ch| {
        const buf = [_]u8{ch};
        try testing.expectEqual(Outcome.handled, try press(&set, typed(&buf)));
    }
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'a', .mods = .{ .ctrl = true } }));
    try testing.expectEqual(@as(usize, 0), filter.cursor);
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'e', .mods = .{ .ctrl = true } }));
    try testing.expectEqual(@as(usize, 3), filter.cursor);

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
    const body = drawn[0].surface.children[0].surface.children[0].surface;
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

    // Dialog title follows theme.strong.
    var custom = themes.default;
    const title_fg: vaxis.Color = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } };
    custom.strong = .{ .fg = title_fg };
    const styled = try set.draw(ctx, owner, &custom, .beam_blink, .{ .width = 40, .height = 12 });
    const title_surface = styled[0].surface.children[1].surface.children[0].surface;
    try testing.expectEqual(title_fg, title_surface.readCell(1, 0).style.fg);
    try testing.expect(!title_surface.readCell(1, 0).style.bold);

    try testing.expectEqual(@as(u32, 1), picked(try press(&set, enter)));
}

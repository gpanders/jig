//! Dialogs shown above the workspace: questions from the core, and pickers
//! of the TUI itself.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const deep = @import("../../base/owned.zig");
const content = @import("../../protocol/content.zig");
const dialogs = @import("../../protocol/dialog.zig");
const editors = @import("../editor.zig");
const tui_icons = @import("../icons.zig");
const ui_spinner = @import("../spinner.zig");
const keycaps = @import("keycaps.zig");
const surfaceText = @import("testing.zig").surfaceText;
const view_text = @import("text.zig");
const styleOf = view_text.styleOf;
const themes = @import("theme.zig");
const Theme = themes.Theme;

pub const Option = struct {
    label: []const u8,
    detail: []const u8 = "",
    hint: []const u8 = "",
    input: ?dialogs.Input = null,
};

const Question = struct {
    header: []const u8 = "",
    /// The placeholder of the filter. When this is empty, the filter shows a generic one.
    placeholder: []const u8 = "",
    text: content.Block = .{},
    options: []const Option = &.{},
    multiple: bool = false,
    selected: []const u32 = &.{},
};

pub const Dialog = struct {
    id: u32,
    agent: []const u8 = "",
    activity: []const u8 = "",
    questions: []const Question,

    pub fn dupe(self: Dialog, gpa: Allocator) !Dialog {
        return deep.dupe(gpa, self);
    }

    fn deinit(self: Dialog, gpa: Allocator) void {
        deep.deinit(gpa, self);
    }

    pub fn take(gpa: Allocator, source: dialogs.Dialog) !Dialog {
        errdefer source.deinit(gpa);
        const questions = try gpa.alloc(Question, source.questions.len);
        var made: usize = 0;
        errdefer {
            for (questions[0..made]) |q| gpa.free(q.options);
            gpa.free(questions);
        }
        for (source.questions, questions) |q, *dest| {
            const options = try gpa.alloc(Option, q.options.len);
            for (q.options, options) |opt, *out| out.* = .{
                .label = opt.label,
                .detail = opt.detail,
                .input = opt.input,
            };
            dest.* = .{
                .header = q.header,
                .text = q.text,
                .options = options,
                .multiple = q.multiple,
                .selected = q.selected,
            };
            made += 1;
        }
        for (source.questions) |q| gpa.free(q.options);
        gpa.free(source.questions);
        return .{ .id = source.id, .agent = source.agent, .activity = source.activity, .questions = questions };
    }
};

/// The most options that a single-row modal list shows at once.
const list_rows = 12;
/// The most options that a two-row modal list shows at once.
const card_rows = 8;
/// The widest that a modal dialog draws.
const max_width = 96;
/// The widest that a bottom-docked core dialog draws.
const max_dock_width = 120;

/// Who answers a dialog.
pub const Source = enum {
    core,
    action_param,
    command_palette,
    session_picker,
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
    dock_origin: vxfw.Point = .{ .row = 0, .col = 0 },
    dock_size: vxfw.Size = .{ .width = 0, .height = 0 },
    tab_hits: std.ArrayList(Hit) = .empty,
    option_hits: std.ArrayList(Hit) = .empty,
    modal_bounds: ?Hit = null,
    modal_option_hits: std.ArrayList(Hit) = .empty,
    icons: ?*tui_icons.Icons = null,
    palette: *const ui_spinner.Palette = &.{},

    /// Interactive hit region recorded in coordinates local to the last drawn
    /// docked dialog surface.
    pub const Hit = struct {
        row_start: u16,
        row_end: u16,
        col_start: u16,
        col_end: u16,
        index: u32,

        fn contains(self: Hit, row: u16, col: u16) bool {
            return row >= self.row_start and row < self.row_end and col >= self.col_start and col < self.col_end;
        }
    };

    pub fn init(gpa: Allocator) Dialogs {
        return .{ .gpa = gpa, .replies = .init(gpa) };
    }

    pub fn deinit(self: *Dialogs) void {
        for (self.open.items) |*open| open.deinit(self.gpa);
        self.open.deinit(self.gpa);
        self.tab_hits.deinit(self.gpa);
        self.option_hits.deinit(self.gpa);
        self.modal_option_hits.deinit(self.gpa);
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

    /// Whether any non-core modal picker dialog is open.
    pub fn hasModal(self: *const Dialogs) bool {
        for (self.open.items) |open| if (open.source != .core) return true;
        return false;
    }

    /// The topmost core dialog that docks at the bottom of the screen.
    pub fn topDocked(self: *const Dialogs) ?*Open {
        var index = self.open.items.len;
        while (index > 0) {
            index -= 1;
            if (self.open.items[index].source == .core) return &self.open.items[index];
        }
        return null;
    }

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

    pub fn paste(self: *Dialogs, text: []const u8) !void {
        self.open.lockPointers();
        defer self.open.unlockPointers();
        const open = self.top() orelse return;
        const raw = text[0 .. std.mem.findAny(u8, text, "\r\n") orelse text.len];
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

    /// Records the screen origin where the last docked surface was placed.
    pub fn setDockOrigin(self: *Dialogs, origin: vxfw.Point) void {
        self.dock_origin = origin;
    }

    /// Whether screen coordinates `(row, col)` lie over a clickable tab or
    /// option row in the docked core dialog.
    pub fn hoverDocked(self: *const Dialogs, row: u16, col: u16) bool {
        if (self.hasModal() or self.dock_size.height == 0) return false;
        if (row < self.dock_origin.row or row >= self.dock_origin.row +| self.dock_size.height) return false;
        if (col < self.dock_origin.col or col >= self.dock_origin.col +| self.dock_size.width) return false;
        const local_row = row - self.dock_origin.row;
        const local_col = col - self.dock_origin.col;
        for (self.tab_hits.items) |hit| if (hit.contains(local_row, local_col)) return true;
        for (self.option_hits.items) |hit| if (hit.contains(local_row, local_col)) return true;
        return false;
    }

    /// Handles a left-click at screen coordinates `(row, col)` against the
    /// docked core dialog's tabs and option rows.
    pub fn handleClick(self: *Dialogs, row: u16, col: u16) !Outcome {
        _ = self.replies.reset(.retain_capacity);
        if (self.hasModal() or self.dock_size.height == 0) return .none;
        self.open.lockPointers();
        defer self.open.unlockPointers();
        const open = self.topDocked() orelse return .none;
        if (row < self.dock_origin.row or row >= self.dock_origin.row +| self.dock_size.height) return .none;
        if (col < self.dock_origin.col or col >= self.dock_origin.col +| self.dock_size.width) return .none;
        const local_row = row - self.dock_origin.row;
        const local_col = col - self.dock_origin.col;

        for (self.tab_hits.items) |hit| {
            if (!hit.contains(local_row, local_col)) continue;
            if (hit.index < open.asked.len) open.current = hit.index;
            return .handled;
        }
        const question = open.question();
        const asked = open.state();
        for (self.option_hits.items) |hit| {
            if (!hit.contains(local_row, local_col)) continue;
            if (hit.index >= question.options.len) continue;
            asked.selected = hit.index;
            if (question.options[hit.index].input != null) return .handled;
            if (question.multiple) {
                asked.chosen[hit.index] = !asked.chosen[hit.index];
                return .handled;
            }
            asked.chooseSelected();
            return self.advance(open);
        }
        return .handled;
    }

    /// Whether screen coordinates `(row, col)` lie over a clickable option row
    /// in the topmost modal dialog.
    pub fn hoverModal(self: *const Dialogs, row: u16, col: u16) bool {
        if (!self.hasModal()) return false;
        for (self.modal_option_hits.items) |hit| if (hit.contains(row, col)) return true;
        return false;
    }

    /// Steps selection in the topmost modal dialog when scrolled with the mouse wheel.
    pub fn handleModalWheel(self: *Dialogs, up: bool) bool {
        if (!self.hasModal()) return false;
        self.open.lockPointers();
        defer self.open.unlockPointers();
        const open = self.top() orelse return false;
        if (open.source == .core) return false;
        const question = open.question();
        if (question.options.len == 0 or isField(question)) return false;
        const asked = open.state();
        const filter = if (isFilterable(question)) asked.filter.slice() else "";
        const next = step(question.options, filter, asked.selected, !up);
        if (next == asked.selected) return false;
        asked.selected = next;
        return true;
    }

    /// Handles a left-click at screen coordinates `(row, col)` against the
    /// topmost modal dialog. Clicking outside the modal box cancels it.
    pub fn handleModalClick(self: *Dialogs, row: u16, col: u16) !Outcome {
        _ = self.replies.reset(.retain_capacity);
        if (!self.hasModal()) return .none;
        self.open.lockPointers();
        defer self.open.unlockPointers();
        const open = self.top() orelse return .none;
        if (open.source == .core) return .none;
        const question = open.question();
        const asked = open.state();
        for (self.modal_option_hits.items) |hit| {
            if (!hit.contains(row, col)) continue;
            if (hit.index >= question.options.len) continue;
            asked.selected = hit.index;
            if (question.options[hit.index].input != null) return .handled;
            if (question.multiple) {
                asked.chosen[hit.index] = !asked.chosen[hit.index];
                return .handled;
            }
            asked.chooseSelected();
            return self.advance(open);
        }
        if (self.modal_bounds) |bounds| {
            if (!bounds.contains(row, col)) return open.answered(.cancel);
        }
        return .handled;
    }

    /// Draws the topmost docked core dialog for a region of `width` by
    /// `max_height` cells, or null when no core dialog is open.
    pub fn drawDocked(
        self: *Dialogs,
        ctx: vxfw.DrawContext,
        owner: vxfw.Widget,
        theme: *const Theme,
        cursor_shape: vaxis.Cell.CursorShape,
        width: u16,
        max_height: u16,
    ) Allocator.Error!?vxfw.Surface {
        self.tab_hits.clearRetainingCapacity();
        self.option_hits.clearRetainingCapacity();
        self.dock_size = .{ .width = 0, .height = 0 };
        if (width < 2 or max_height < 3) return null;
        self.open.lockPointers();
        defer self.open.unlockPointers();
        const open = self.topDocked() orelse return null;
        const is_top = &self.open.items[self.open.items.len - 1] == open;
        var drawer: Drawer = .{
            .ctx = ctx,
            .owner = owner,
            .theme = theme,
            .open = open,
            .cursor = if (is_top) cursor_shape else null,
            .dialogs = self,
        };
        const surface = try drawer.dockedDialog(width, max_height);
        self.dock_size = surface.size;
        return surface;
    }

    /// The surfaces of modal (non-core) dialogs over a screen of `size`, oldest first.
    pub fn drawModals(
        self: *Dialogs,
        ctx: vxfw.DrawContext,
        owner: vxfw.Widget,
        theme: *const Theme,
        cursor_shape: vaxis.Cell.CursorShape,
        size: vxfw.Size,
    ) Allocator.Error![]vxfw.SubSurface {
        self.modal_bounds = null;
        self.modal_option_hits.clearRetainingCapacity();
        if (size.width < 2 or size.height == 0) return &.{};
        self.open.lockPointers();
        defer self.open.unlockPointers();
        var top_modal_idx: ?usize = null;
        for (self.open.items, 0..) |*open, idx| {
            if (open.source != .core) top_modal_idx = idx;
        }
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        for (self.open.items, 0..) |*open, index| {
            if (open.source == .core) continue;
            const is_top_modal = top_modal_idx != null and top_modal_idx.? == index;
            const width: u16 = @max(@min(size.width -| 2, max_width), @min(size.width, 10));
            const most: u16 = @max(size.height -| 2, 1);
            const filterable = isFilterable(open.question());
            var drawer: Drawer = .{
                .ctx = ctx,
                .owner = owner,
                .theme = theme,
                .open = open,
                .cursor = if (index + 1 == self.open.items.len) cursor_shape else null,
                .dialogs = if (is_top_modal) self else null,
                .record_modal = is_top_modal,
            };
            const surface = try drawer.dialog(width, most);
            const row: u16 = if (filterable)
                @min(size.height / 6, size.height -| surface.size.height)
            else
                (size.height -| surface.size.height) / 2;
            const col: u16 = (size.width -| width) / 2;
            if (is_top_modal) {
                self.modal_bounds = .{
                    .row_start = row,
                    .row_end = row +| surface.size.height,
                    .col_start = col,
                    .col_end = col +| surface.size.width,
                    .index = 0,
                };
                for (self.modal_option_hits.items) |*hit| {
                    hit.row_start +|= row;
                    hit.row_end +|= row;
                    hit.col_start +|= col;
                    hit.col_end +|= col;
                }
            }
            try children.append(ctx.arena, .{
                .origin = .{ .row = row, .col = col },
                .surface = surface,
            });
        }
        return children.items;
    }
};

/// Whether option `index` matches `filter`: every whitespace-separated token in
/// `filter` appears case-insensitively in `label`, `detail`, or `hint`.
fn matches(options: []const Option, filter: []const u8, index: u32) bool {
    if (index >= options.len) return false;
    if (filter.len == 0) return true;
    const option = options[index];
    var tokens = std.mem.tokenizeAny(u8, filter, " \t");
    var any_token = false;
    while (tokens.next()) |token| {
        any_token = true;
        const hit = std.ascii.findIgnoreCase(option.label, token) != null or
            std.ascii.findIgnoreCase(option.detail, token) != null or
            std.ascii.findIgnoreCase(option.hint, token) != null;
        if (!hit) return false;
    }
    return any_token or true;
}

fn matchRank(option: Option, trimmed: []const u8) u8 {
    if (std.ascii.eqlIgnoreCase(option.label, trimmed)) return 0;
    if (std.ascii.startsWithIgnoreCase(option.label, trimmed)) return 1;
    if (std.ascii.findIgnoreCase(option.label, trimmed) != null) return 2;
    return 3;
}

fn firstMatch(options: []const Option, filter: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, filter, " \t");
    var best: ?u32 = null;
    var best_rank: u8 = 4;
    for (0..options.len) |index| {
        const idx: u32 = @intCast(index);
        if (!matches(options, filter, idx)) continue;
        if (trimmed.len == 0) return idx;
        const rank = matchRank(options[index], trimmed);
        if (rank < best_rank) {
            best = idx;
            best_rank = rank;
            if (rank == 0) return idx;
        }
    }
    return best;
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
    dialogs: ?*Dialogs = null,
    record_modal: bool = false,

    fn dialog(self: *Drawer, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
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
            try arena.print("{s} · {s}", .{ open.label, header });
        if (inner == 0) return self.box(title, vxfw.Surface.empty(self.owner), width);

        if (isFilterable(question) and question.options.len > 0) {
            return self.modalFilterBox(title, width, room);
        }

        var parts: std.ArrayList(vxfw.Surface) = .empty;
        var used: u16 = 0;
        const footer_reserve: u16 = if (room >= 5) 2 else 0;
        const body_room = room -| footer_reserve;
        if (open.asked.len > 1) {
            const headers = try self.tabs(inner);
            try parts.append(arena, headers);
            used += headers.size.height + 1;
        }
        if (question.text.text.len > 0) {
            const text = try self.paragraph(question.text, inner, body_room -| used -| 2);
            try parts.append(arena, text);
            used += text.size.height + 1;
        }
        if (isField(question)) {
            const option = question.options[0];
            const input = option.input.?;
            try parts.append(arena, try self.field(&open.state().texts[0], input.placeholder, inner));
        } else if (question.options.len > 0) {
            try parts.append(arena, try self.listAt(inner, body_room -| used, 1 + used, 2));
        }
        const body = try self.stack(parts.items, inner);
        if (footer_reserve > 0) {
            const footer = try self.modalHintLine(inner);
            return self.boxSections(title, &.{ body, footer }, width);
        }
        return self.box(title, body, width);
    }

    fn modalFilterBox(self: *Drawer, title: []const u8, width: u16, room: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const inner = width -| 4;
        const question = self.open.question();
        const options = question.options;
        const state = self.open.state();
        const filter = state.filter.slice();

        var shown: std.ArrayList(u32) = .empty;
        for (0..options.len) |index| {
            if (matches(options, filter, @intCast(index))) try shown.append(arena, @intCast(index));
        }

        const search_surface = try self.modalSearchRow(&state.filter, shown.items.len, options.len, inner);
        const two_row = hasDetails(options);
        const item_h: u16 = if (two_row) 2 else 1;
        const show_footer = room >= 6;
        const overhead: u16 = 1 + 1 + if (show_footer) @as(u16, 2) else 0;
        const cap: usize = if (two_row) card_rows else list_rows;
        const max_items: usize = @max(@min(cap, @as(usize, (room -| overhead) / item_h)), 1);
        const stable_items: usize = @min(options.len, max_items);

        const at = std.mem.findScalar(u32, shown.items, state.selected) orelse 0;
        var first: usize = @min(state.top, shown.items.len);
        if (at < first) first = at;
        if (at >= first + max_items) first = at + 1 - max_items;
        if (shown.items.len > max_items and first + max_items > shown.items.len) {
            first = shown.items.len - max_items;
        }
        state.top = @intCast(first);

        const has_scrollbar = shown.items.len > max_items and inner > 12;
        const content_w: u16 = if (has_scrollbar) inner - 2 else inner;
        const hint_col_w = self.modalHintWidth(options, content_w);

        var rows: std.ArrayList(vxfw.SubSurface) = .empty;
        const list_top_in_box: u16 = 3;
        if (shown.items.len == 0) {
            const none = try arena.dupe(vaxis.Segment, &.{.{
                .text = "  No matching items",
                .style = self.theme.role(.muted),
            }});
            try rows.append(arena, .{
                .origin = .{ .row = 0, .col = 1 },
                .surface = try self.line(none, content_w),
            });
        } else {
            const end = @min(shown.items.len, first + max_items);
            for (shown.items[first..end], 0..) |index, item_idx| {
                const row_u16: u16 = @intCast(item_idx * item_h);
                if (self.record_modal) if (self.dialogs) |d| {
                    try d.modal_option_hits.append(d.gpa, .{
                        .row_start = list_top_in_box + row_u16,
                        .row_end = list_top_in_box + row_u16 + item_h,
                        .col_start = 1,
                        .col_end = 3 + content_w,
                        .index = index,
                    });
                };
                try rows.append(arena, .{
                    .origin = .{ .row = row_u16, .col = 1 },
                    .surface = try self.modalOptionRow(index, filter, content_w, hint_col_w, two_row),
                });
            }
        }
        const list_h: u16 = @intCast(@max(stable_items, 1) * item_h);
        var list_surface = try self.blank(inner + 2, list_h);
        if (shown.items.len > 0 and shown.items[at] == state.selected) {
            try self.drawSelectionEnds(&list_surface, @intCast((at - first) * item_h), item_h, content_w + 1);
        }
        if (has_scrollbar) {
            const thumb_h: usize = @max(1, (@as(usize, list_h) * max_items) / shown.items.len);
            const max_scroll = shown.items.len - max_items;
            const thumb_top: usize = if (max_scroll == 0)
                0
            else
                (first * (list_h - thumb_h)) / max_scroll;
            const sb_col = inner;
            const cache = if (self.dialogs) |set| set.icons else null;
            const palette: *const ui_spinner.Palette = if (self.dialogs) |set| set.palette else &.{};
            for (0..list_h) |r| {
                const in_thumb = r >= thumb_top and r < thumb_top + thumb_h;
                if (in_thumb) {
                    list_surface.writeCell(sb_col, @intCast(r), .{
                        .char = .{ .grapheme = "\u{2590}", .width = 1 },
                        .style = self.theme.scrollbar,
                    });
                } else {
                    list_surface.writeCell(sb_col, @intCast(r), .{
                        .char = .{ .grapheme = "\u{2502}", .width = 1 },
                        .style = self.theme.border,
                    });
                }
            }
            if (cache) |icons| {
                _ = try tui_icons.paintScrollbar(
                    icons,
                    palette,
                    self.ctx.cell_size,
                    &list_surface,
                    sb_col,
                    thumb_top,
                    thumb_h,
                    self.theme.scrollbar,
                    false,
                );
            }
        }
        list_surface.children = rows.items;

        if (show_footer) {
            const footer = try self.modalHintLine(inner);
            return self.boxSections(title, &.{ search_surface, list_surface, footer }, width);
        }
        return self.boxSections(title, &.{ search_surface, list_surface }, width);
    }

    /// Draws rounded ends in the first column and the `right` column of the selected option at `row`.
    /// Draws nothing without icons.
    fn drawSelectionEnds(
        self: *Drawer,
        surface: *vxfw.Surface,
        row: u16,
        rows: u16,
        right: u16,
    ) Allocator.Error!void {
        const set = self.dialogs orelse return;
        const icons = set.icons orelse return;
        const style: vaxis.Style = if (self.theme.selected.bg != .default)
            self.theme.selected
        else
            .{ .reverse = true };
        const color = tui_icons.styleBackground(style, set.palette);
        const names: []const [2][]const u8 = if (rows == 1)
            &.{.{ "pill-left", "pill-right" }}
        else
            &.{ .{ "corner-top-left", "corner-top-right" }, .{ "corner-bottom-left", "corner-bottom-right" } };
        std.debug.assert(names.len == rows);
        for (names, row..) |ends, at| for (ends, [_]u16{ 0, right }) |name, col| {
            const placed = try icons.resolveBleed(name, 1, color, set.palette, self.ctx.cell_size) orelse return;
            surface.writeCell(col, @intCast(at), .{
                .char = .{ .grapheme = " ", .width = 1 },
                .image = .{ .img_id = placed.id, .options = .{ .size = .{ .rows = 1, .cols = 1 } } },
            });
        };
    }

    fn modalSearchRow(
        self: *Drawer,
        editor: *const editors.Editor,
        shown: usize,
        total: usize,
        width: u16,
    ) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const value = editor.slice();
        const count_text = try arena.print("{d} / {d}", .{ shown, total });
        const count_w: u16 = @intCast(self.ctx.stringWidth(count_text));
        const show_count = width > count_w + 8;
        const input_w: u16 = if (show_count) width - count_w - 2 else width;

        const search_icon: ?tui_icons.Placement = if (self.dialogs) |set|
            if (set.icons) |cache|
                try cache.resolve(
                    "search",
                    tui_icons.styleForeground(self.theme.role(.muted), set.palette),
                    set.palette,
                    self.ctx.cell_size,
                )
            else
                null
        else
            null;
        var segs: std.ArrayList(vaxis.Segment) = .empty;
        try segs.append(arena, .{
            .text = if (search_icon != null) "  " else "\u{203a} ",
            .style = self.theme.role(.accent),
        });
        if (value.len == 0) {
            const placeholder = self.open.question().placeholder;
            try segs.append(arena, .{
                .text = if (placeholder.len > 0) placeholder else "Type to filter\u{2026}",
                .style = self.theme.role(.muted),
            });
        } else {
            try segs.append(arena, .{ .text = value });
        }
        const left_surface = try self.line(segs.items, input_w);
        if (search_icon) |placed| {
            keycaps.applySpans(&left_surface.children[0].surface, 0, 0, input_w, &.{.{ .col = 0, .placed = placed }});
        }
        var surface = try self.blank(width, 1);
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = left_surface });
        if (show_count) {
            const count_seg = try arena.dupe(vaxis.Segment, &.{.{
                .text = count_text,
                .style = self.theme.role(.muted),
            }});
            const right_surface = try self.line(count_seg, count_w);
            try children.append(arena, .{
                .origin = .{ .row = 0, .col = width - count_w },
                .surface = right_surface,
            });
        }
        surface.children = children.items;
        if (self.cursor) |shape| {
            const prefix_w: u16 = 2;
            const raw_col = if (value.len == 0)
                prefix_w
            else
                prefix_w +| self.cursorCol(value[0..editor.cursor], input_w -| prefix_w -| 1);
            surface.cursor = .{
                .row = 0,
                .col = @min(raw_col, input_w -| 1),
                .shape = shape,
            };
        }
        return surface;
    }

    fn hasDetails(options: []const Option) bool {
        for (options) |opt| {
            if (opt.detail.len > 0) return true;
        }
        return false;
    }

    fn modalHintWidth(self: *Drawer, options: []const Option, content_w: u16) u16 {
        var max_hint: usize = 0;
        for (options) |opt| {
            max_hint = @max(max_hint, self.ctx.stringWidth(opt.hint));
        }
        if (max_hint == 0 or content_w <= max_hint + 12) return 0;
        return @intCast(@min(max_hint, content_w / 3));
    }

    fn modalOptionRow(
        self: *Drawer,
        index: u32,
        filter: []const u8,
        width: u16,
        hint_col_w: u16,
        two_row: bool,
    ) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const question = self.open.question();
        const state = self.open.state();
        const option = question.options[index];
        const selected = index == state.selected;
        const item_h: u16 = if (two_row) 2 else 1;

        const has_bg = self.theme.selected.bg != .default;
        const row_fill: vaxis.Style = if (!selected)
            .{}
        else if (has_bg)
            .{ .bg = self.theme.selected.bg }
        else
            .{ .reverse = true };
        const label_base: vaxis.Style = if (selected)
            self.theme.selected
        else
            .{};
        const accent_style: vaxis.Style = if (selected)
            themes.merge(self.theme.role(.accent), row_fill)
        else
            self.theme.role(.accent);
        const detail_base: vaxis.Style = if (selected)
            themes.merge(self.theme.role(.muted), row_fill)
        else
            self.theme.role(.muted);
        const hint_base: vaxis.Style = if (selected)
            themes.merge(self.theme.role(.hint), row_fill)
        else
            self.theme.role(.hint);
        const label_match: vaxis.Style = themes.merge(label_base, self.theme.match);
        const detail_match: vaxis.Style = themes.merge(detail_base, self.theme.match);
        const hint_match: vaxis.Style = themes.merge(hint_base, self.theme.match);

        const show_hint = option.hint.len > 0 and hint_col_w > 0;
        const hint_icons = if (self.dialogs) |set| set.icons else null;
        const hint_palette: *const ui_spinner.Palette = if (self.dialogs) |set| set.palette else &.{};
        const rendered_hint: ?keycaps.Rendered = if (show_hint and filter.len == 0)
            try keycaps.renderKey(arena, self.ctx, option.hint, hint_icons, hint_base, hint_palette)
        else
            null;
        const hint_w: u16 = if (show_hint) blk: {
            const raw_w = if (rendered_hint) |rh| rh.width else self.ctx.stringWidth(option.hint);
            break :blk @intCast(@min(raw_w, hint_col_w));
        } else 0;
        const left_w: u16 = if (hint_col_w > 0) width - hint_col_w - 2 else width;

        var left_segs: std.ArrayList(vaxis.Segment) = .empty;
        try left_segs.append(arena, .{ .text = if (selected) "\u{203a} " else "  ", .style = accent_style });
        if (question.multiple) {
            try left_segs.append(arena, .{
                .text = if (state.chosen[index]) "[x] " else "[ ] ",
                .style = label_base,
            });
        }
        try appendHighlighted(arena, &left_segs, option.label, filter, label_base, label_match);

        var surface = try vxfw.Surface.init(arena, self.owner, .{ .width = width, .height = item_h });
        @memset(surface.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_fill });

        const left_rich = try arena.create(vxfw.RichText);
        left_rich.* = .{
            .text = try self.clipEllipsis(left_segs.items, left_w, label_base),
            .softwrap = false,
            .overflow = .clip,
            .width_basis = .parent,
        };
        const left_drawn = try left_rich.widget().draw(self.ctx.withConstraints(
            .{ .width = left_w, .height = 1 },
            .{ .width = left_w, .height = 1 },
        ));
        if (selected) {
            for (left_drawn.buffer) |*cell| {
                if (has_bg) cell.style.bg = self.theme.selected.bg else cell.style.reverse = true;
            }
        }
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = left_drawn });

        if (show_hint) {
            var hint_segs: std.ArrayList(vaxis.Segment) = .empty;
            if (rendered_hint) |rh| {
                try hint_segs.append(arena, .{ .text = rh.text, .style = hint_base });
            } else {
                try appendHighlighted(arena, &hint_segs, option.hint, filter, hint_base, hint_match);
            }
            const right_rich = try arena.create(vxfw.RichText);
            right_rich.* = .{
                .text = try self.clip(hint_segs.items, hint_w),
                .softwrap = false,
                .overflow = .clip,
                .width_basis = .parent,
            };
            var right_drawn = try right_rich.widget().draw(self.ctx.withConstraints(
                .{ .width = hint_w, .height = 1 },
                .{ .width = hint_w, .height = 1 },
            ));
            if (rendered_hint) |rh| keycaps.applySpans(&right_drawn, 0, 0, hint_w, rh.spans);
            if (selected) {
                for (right_drawn.buffer) |*cell| {
                    if (has_bg) cell.style.bg = self.theme.selected.bg else cell.style.reverse = true;
                }
            }
            try children.append(arena, .{
                .origin = .{ .row = 0, .col = width - hint_w },
                .surface = right_drawn,
            });
        }

        if (two_row and option.detail.len > 0) {
            var detail_segs: std.ArrayList(vaxis.Segment) = .empty;
            try detail_segs.append(arena, .{
                .text = if (question.multiple) "      " else "  ",
                .style = row_fill,
            });
            try appendHighlighted(arena, &detail_segs, option.detail, filter, detail_base, detail_match);
            const detail_rich = try arena.create(vxfw.RichText);
            detail_rich.* = .{
                .text = try self.clipEllipsis(detail_segs.items, width, detail_base),
                .softwrap = false,
                .overflow = .clip,
                .width_basis = .parent,
            };
            const detail_drawn = try detail_rich.widget().draw(self.ctx.withConstraints(
                .{ .width = width, .height = 1 },
                .{ .width = width, .height = 1 },
            ));
            if (selected) {
                for (detail_drawn.buffer) |*cell| {
                    if (has_bg) cell.style.bg = self.theme.selected.bg else cell.style.reverse = true;
                }
            }
            try children.append(arena, .{ .origin = .{ .row = 1, .col = 0 }, .surface = detail_drawn });
        }

        surface.children = children.items;
        return surface;
    }

    fn modalHintLine(self: *Drawer, width: u16) Allocator.Error!vxfw.Surface {
        const question = self.open.question();
        const text = if (question.options.len == 0)
            "Enter continue \u{00b7} Esc close"
        else if (isField(question))
            "Enter confirm \u{00b7} Esc cancel"
        else if (question.multiple)
            "\u{2191}/\u{2193} move \u{00b7} Space toggle \u{00b7} Enter confirm \u{00b7} Esc close"
        else
            "\u{2191}/\u{2193} move \u{00b7} Enter select \u{00b7} Esc close";
        return self.renderHintText(text, width);
    }

    fn renderHintText(self: *Drawer, text: []const u8, width: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const hint_style = self.theme.role(.hint);
        const hint_icons = if (self.dialogs) |set| set.icons else null;
        const hint_palette: *const ui_spinner.Palette = if (self.dialogs) |set| set.palette else &.{};
        if (try keycaps.renderHintLine(arena, self.ctx, text, hint_icons, hint_style, hint_palette)) |rendered| {
            const seg = try arena.dupe(vaxis.Segment, &.{.{ .text = rendered.text, .style = hint_style }});
            const drawn = try self.line(seg, width);
            keycaps.applySpans(&drawn.children[0].surface, 0, 0, width, rendered.spans);
            return drawn;
        }
        const seg = try arena.dupe(vaxis.Segment, &.{.{ .text = text, .style = hint_style }});
        return self.line(seg, width);
    }

    fn boxSections(
        self: *Drawer,
        title: []const u8,
        sections: []const vxfw.Surface,
        width: u16,
    ) Allocator.Error!vxfw.Surface {
        std.debug.assert(width >= 2);
        const arena = self.ctx.arena;
        var inner_rows: u16 = 0;
        for (sections, 0..) |section, idx| {
            if (idx > 0) inner_rows += 1;
            inner_rows += section.size.height;
        }
        const total_rows = inner_rows + 2;
        var surface = try self.blank(width, total_rows);
        view_text.drawBorder(&surface, .{ "╭", "╮", "╰", "╯" }, self.theme.border);

        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        var row: u16 = 1;
        for (sections, 0..) |section, idx| {
            if (idx > 0) {
                surface.writeCell(0, row, .{
                    .char = .{ .grapheme = "\u{251c}", .width = 1 },
                    .style = self.theme.border,
                });
                for (1..width - 1) |c| {
                    surface.writeCell(@intCast(c), row, .{
                        .char = .{ .grapheme = "\u{2500}", .width = 1 },
                        .style = self.theme.border,
                    });
                }
                surface.writeCell(width - 1, row, .{
                    .char = .{ .grapheme = "\u{2524}", .width = 1 },
                    .style = self.theme.border,
                });
                row += 1;
            }
            const col = (width - section.size.width) / 2;
            try children.append(arena, .{ .origin = .{ .row = row, .col = col }, .surface = section });
            row += section.size.height;
        }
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

    fn dockedDialog(self: *Drawer, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const content_w: u16 = @max(@min(width, max_dock_width), @min(width, 10));
        const content_col: u16 = (width -| content_w) / 2;
        const pad_col: u16 = if (content_w > 4) content_col + 2 else content_col;
        const inner: u16 = if (content_w > 4) content_w - 4 else content_w;
        const open = self.open;
        const question = open.question();
        const base_title = if (open.asked.len > 1)
            try arena.print("? Question {d}/{d}", .{ open.current + 1, open.asked.len })
        else if (question.header.len > 0)
            try arena.print("? {s}", .{question.header})
        else
            "? Question";
        const title = if (open.label.len == 0)
            base_title
        else
            try arena.print("{s} \u{00b7} {s}", .{ open.label, base_title });

        const top_rule = try self.topRule(title, width, pad_col);
        const room = height -| 2;
        if (inner == 0 or room == 0) {
            var surface = try self.blank(width, @min(height, 2));
            surface.children = try arena.dupe(vxfw.SubSurface, &.{
                .{ .origin = .{ .row = 0, .col = 0 }, .surface = top_rule },
            });
            return surface;
        }

        const show_hint = room >= 3;
        const hint_reserve: u16 = if (show_hint) 2 else 0;
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = top_rule });
        var row: u16 = 2;
        var used: u16 = 0;

        if (open.asked.len > 1 and room > used + hint_reserve + 1) {
            const headers = try self.dockedTabs(inner, row, pad_col);
            try children.append(arena, .{ .origin = .{ .row = row, .col = pad_col }, .surface = headers });
            row += headers.size.height + 1;
            used += headers.size.height + 1;
        }
        if (question.text.text.len > 0 and room > used + hint_reserve) {
            const avail = room -| used -| hint_reserve;
            const q_max: u16 = if (question.options.len == 0) avail else @max(avail / 2, @min(avail, 3));
            const text = try self.paragraph(question.text, inner, q_max);
            try children.append(arena, .{ .origin = .{ .row = row, .col = pad_col }, .surface = text });
            row += text.size.height + 1;
            used += text.size.height + 1;
        }
        const opt_room = room -| used -| hint_reserve;
        if (isField(question)) {
            if (opt_room > 0) {
                const input = question.options[0].input.?;
                const field_surf = try self.wrappedField(
                    &open.state().texts[0],
                    input.placeholder,
                    inner,
                    @min(opt_room, 6),
                );
                try children.append(arena, .{ .origin = .{ .row = row, .col = pad_col }, .surface = field_surf });
                row += field_surf.size.height + 1;
            }
        } else if (question.options.len > 0 and opt_room > 0) {
            const list_surface = if (isFilterable(question))
                try self.listAt(inner, opt_room, row, pad_col)
            else
                try self.dockedList(inner, opt_room, row, pad_col);
            try children.append(arena, .{ .origin = .{ .row = row, .col = pad_col }, .surface = list_surface });
            row += list_surface.size.height + 1;
        }
        if (show_hint) {
            const hint = try self.hintLine(inner);
            try children.append(arena, .{ .origin = .{ .row = row, .col = pad_col }, .surface = hint });
            row += hint.size.height;
        }
        const total_h: u16 = @min(row + 1, height);
        var surface = try self.blank(width, @max(total_h, 2));
        surface.children = children.items;
        return surface;
    }

    fn topRule(self: *Drawer, title: []const u8, width: u16, title_col: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        var surface = try vxfw.Surface.init(arena, self.owner, .{ .width = width, .height = 1 });
        for (0..width) |col| {
            surface.writeCell(@intCast(col), 0, .{
                .char = .{ .grapheme = "\u{2500}", .width = 1 },
                .style = self.theme.border,
            });
        }
        if (title.len > 0 and width > title_col + 4) {
            const label = try arena.print(" {s} ", .{title});
            const room: u16 = @intCast(@min(self.ctx.stringWidth(label), width - title_col - 2));
            const seg = try arena.dupe(vaxis.Segment, &.{.{ .text = label, .style = self.theme.strong }});
            const drawn = try self.line(seg, room);
            surface.children = try arena.dupe(vxfw.SubSurface, &.{
                .{ .origin = .{ .row = 0, .col = title_col }, .surface = drawn },
            });
        }
        return surface;
    }

    fn dockedTabs(self: *Drawer, width: u16, row_origin: u16, col_origin: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        var segments: std.ArrayList(vaxis.Segment) = .empty;
        var col: u16 = 0;
        for (self.open.dialog.questions, self.open.asked, 0..) |question, asked, index| {
            if (index > 0) {
                try segments.append(arena, .{ .text = "  " });
                col += 2;
            }
            const name = if (question.header.len > 0) question.header else try arena.print("{d}", .{index + 1});
            const active = index == self.open.current;
            const style: vaxis.Style = if (active) self.theme.selected else .{};
            const check_style: vaxis.Style = if (active)
                themes.merge(self.theme.selected, .{ .fg = self.theme.done.fg })
            else
                self.theme.done;
            const mark = if (asked.done) "\u{2713} " else "";
            const full_label = try arena.print(" {s}{s} ", .{ mark, name });
            const label_w: u16 = @intCast(@min(self.ctx.stringWidth(full_label), width -| col));
            if (self.dialogs) |d| if (label_w > 0) {
                try d.tab_hits.append(d.gpa, .{
                    .row_start = row_origin,
                    .row_end = row_origin + 1,
                    .col_start = col_origin + col,
                    .col_end = col_origin + col + label_w,
                    .index = @intCast(index),
                });
            };
            if (asked.done) {
                try segments.append(arena, .{ .text = " ", .style = style });
                try segments.append(arena, .{ .text = "\u{2713} ", .style = check_style });
                try segments.append(arena, .{ .text = try arena.print("{s} ", .{name}), .style = style });
            } else {
                try segments.append(arena, .{ .text = full_label, .style = style });
            }
            col +|= label_w;
        }
        return self.line(segments.items, width);
    }

    fn hintLine(self: *Drawer, width: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const open = self.open;
        const question = open.question();
        const state = open.state();
        const tabs_hint = if (open.asked.len > 1) " \u{00b7} \u{2190}/\u{2192} tabs" else "";
        const text = if (question.options.len == 0)
            "Enter continue \u{00b7} Esc cancel"
        else if (isField(question))
            "Enter confirm \u{00b7} Esc cancel"
        else if (question.options[state.selected].input != null)
            "Type answer \u{00b7} \u{2191}/\u{2193} move \u{00b7} Enter confirm \u{00b7} Esc cancel"
        else if (question.multiple)
            try arena.print(
                "\u{2191}/\u{2193} move \u{00b7} Space toggle{s} \u{00b7} Enter confirm \u{00b7} Esc cancel",
                .{tabs_hint},
            )
        else blk: {
            const max_num = @min(question.options.len, 9);
            if (max_num > 1) {
                break :blk try arena.print(
                    "\u{2191}/\u{2193} move \u{00b7} 1-{d} pick{s} \u{00b7} Enter confirm \u{00b7} Esc cancel",
                    .{ max_num, tabs_hint },
                );
            }
            break :blk try arena.print(
                "\u{2191}/\u{2193} move{s} \u{00b7} Enter confirm \u{00b7} Esc cancel",
                .{tabs_hint},
            );
        };
        return self.renderHintText(text, width);
    }

    fn dockedList(
        self: *Drawer,
        width: u16,
        height: u16,
        row_origin: u16,
        col_origin: u16,
    ) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const question = self.open.question();
        const options = question.options;
        const state = self.open.state();
        const items = try arena.alloc(vxfw.Surface, options.len);
        var total_height: usize = 0;
        for (0..options.len) |index| {
            items[index] = try self.dockedOptionRow(@intCast(index), width, height);
            total_height += items[index].size.height;
        }
        const gap: u16 = if (options.len > 1 and total_height + options.len - 1 <= height) 1 else 0;

        var first: usize = @min(state.top, options.len -| 1);
        if (state.selected < first) first = state.selected;
        while (first < state.selected) {
            var span: usize = 0;
            for (first..state.selected + 1) |idx| {
                if (idx > first) span += gap;
                span += items[idx].size.height;
            }
            if (span <= height) break;
            first += 1;
        }
        state.top = @intCast(first);

        var rows: std.ArrayList(vxfw.SubSurface) = .empty;
        var row: u16 = 0;
        for (first..options.len) |idx| {
            const extra: u16 = if (idx > first) gap else 0;
            const item = items[idx];
            if (idx > first and row + extra + item.size.height > height) break;
            row += extra;
            const item_h: u16 = @min(item.size.height, height -| row);
            if (self.dialogs) |d| if (item_h > 0) {
                try d.option_hits.append(d.gpa, .{
                    .row_start = row_origin + row,
                    .row_end = row_origin + row + item_h,
                    .col_start = col_origin,
                    .col_end = col_origin + width,
                    .index = @intCast(idx),
                });
            };
            try rows.append(arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = item });
            row = @min(row + item.size.height, height);
            if (row >= height) break;
        }
        var surface = try self.blank(width, @max(row, 1));
        surface.children = rows.items;
        return surface;
    }

    fn dockedOptionRow(self: *Drawer, index: u32, width: u16, max_height: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const question = self.open.question();
        const state = self.open.state();
        const option = question.options[index];
        const selected = index == state.selected;
        const mark: vaxis.Style = if (selected) self.theme.selected else .{};
        const num_style: vaxis.Style = if (selected) self.theme.role(.accent) else self.theme.role(.muted);

        var prefix_segs: std.ArrayList(vaxis.Segment) = .empty;
        try prefix_segs.append(arena, .{
            .text = if (selected) "\u{203a} " else "  ",
            .style = self.theme.role(.accent),
        });
        if (index < 9) {
            try prefix_segs.append(arena, .{ .text = try arena.print("{d}. ", .{index + 1}), .style = num_style });
        }
        if (question.multiple) {
            try prefix_segs.append(arena, .{ .text = if (state.chosen[index]) "[x] " else "[ ] ", .style = mark });
        }
        const prefix_w = self.segmentsWidth(prefix_segs.items);

        var head_surface: vxfw.Surface = undefined;
        if (option.input) |input| {
            var lead_segs: std.ArrayList(vaxis.Segment) = .empty;
            try lead_segs.appendSlice(arena, prefix_segs.items);
            try lead_segs.append(arena, .{ .text = option.label, .style = mark });
            try lead_segs.append(arena, .{ .text = ":", .style = mark });
            try lead_segs.append(arena, .{ .text = " " });
            const lead_w = self.segmentsWidth(lead_segs.items);
            const editor = &state.texts[index];
            const input_rows_max: u16 = @min(@max(max_height, 1), 6);
            if (width > lead_w + 10) {
                const editor_w = width - lead_w;
                const lead_surf = try self.line(lead_segs.items, lead_w);
                const field_surf = try self.wrappedFieldCursor(
                    editor,
                    input.placeholder,
                    editor_w,
                    input_rows_max,
                    selected,
                );
                var combined = try self.blank(width, field_surf.size.height);
                combined.children = try arena.dupe(vxfw.SubSurface, &.{
                    .{ .origin = .{ .row = 0, .col = 0 }, .surface = lead_surf },
                    .{ .origin = .{ .row = 0, .col = @intCast(lead_w) }, .surface = field_surf },
                });
                head_surface = combined;
            } else {
                const lead_surf = try self.line(lead_segs.items, width);
                const field_w = if (width > prefix_w + 4) width - prefix_w else width;
                const field_col = width - field_w;
                const field_surf = try self.wrappedFieldCursor(
                    editor,
                    input.placeholder,
                    field_w,
                    @max(input_rows_max -| 1, 1),
                    selected,
                );
                var combined = try self.blank(width, 1 + field_surf.size.height);
                combined.children = try arena.dupe(vxfw.SubSurface, &.{
                    .{ .origin = .{ .row = 0, .col = 0 }, .surface = lead_surf },
                    .{ .origin = .{ .row = 1, .col = @intCast(field_col) }, .surface = field_surf },
                });
                head_surface = combined;
            }
        } else if (width <= prefix_w + 4) {
            var segs: std.ArrayList(vaxis.Segment) = .empty;
            try segs.appendSlice(arena, prefix_segs.items);
            try segs.append(arena, .{ .text = option.label, .style = mark });
            head_surface = try self.line(segs.items, width);
        } else {
            const label_w = width - prefix_w;
            const label_surf = try self.wrappedText(option.label, mark, label_w, @max(max_height, 1));
            const prefix_surf = try self.line(prefix_segs.items, prefix_w);
            var combined = try self.blank(width, label_surf.size.height);
            combined.children = try arena.dupe(vxfw.SubSurface, &.{
                .{ .origin = .{ .row = 0, .col = 0 }, .surface = prefix_surf },
                .{ .origin = .{ .row = 0, .col = @intCast(prefix_w) }, .surface = label_surf },
            });
            head_surface = combined;
        }

        if (option.detail.len == 0 or head_surface.size.height >= max_height) {
            return head_surface;
        }
        const detail_col: u16 = if (width > prefix_w + 6) prefix_w else 0;
        const detail_w = width - detail_col;
        const detail_max = @max(max_height -| head_surface.size.height, 1);
        const detail_surf = try self.wrappedText(option.detail, self.theme.role(.muted), detail_w, detail_max);
        const total_h = head_surface.size.height + detail_surf.size.height;
        var out = try self.blank(width, total_h);
        out.children = try arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = head_surface },
            .{
                .origin = .{ .row = @intCast(head_surface.size.height), .col = @intCast(detail_col) },
                .surface = detail_surf,
            },
        });
        out.cursor = head_surface.cursor;
        return out;
    }

    fn wrappedField(
        self: *Drawer,
        editor: *editors.Editor,
        placeholder: []const u8,
        width: u16,
        max_rows: u16,
    ) Allocator.Error!vxfw.Surface {
        return self.wrappedFieldCursor(editor, placeholder, width, max_rows, true);
    }

    fn wrappedFieldCursor(
        self: *Drawer,
        editor: *editors.Editor,
        placeholder: []const u8,
        width: u16,
        max_rows: u16,
        show_cursor: bool,
    ) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const value = editor.slice();
        if (value.len == 0) {
            const segs = if (placeholder.len > 0)
                try arena.dupe(vaxis.Segment, &.{.{ .text = placeholder, .style = self.theme.role(.muted) }})
            else
                &.{};
            var surface = try self.line(segs, width);
            if (show_cursor) if (self.cursor) |shape| {
                surface.cursor = .{ .row = 0, .col = 0, .shape = shape };
            };
            return surface;
        }
        const rows = try editor.rows(arena, @max(width, 1));
        const limit: usize = @max(max_rows, 1);
        const cursor_row = editors.rowOf(rows, editor.cursor);
        if (cursor_row < editor.scroll) editor.scroll = cursor_row;
        if (cursor_row >= editor.scroll + limit) editor.scroll = cursor_row + 1 - limit;
        const visible = @min(rows.len, limit);
        if (editor.scroll > rows.len -| visible) editor.scroll = rows.len -| visible;

        var surface = try self.blank(width, @intCast(@max(visible, 1)));
        for (0..visible) |r| {
            const idx = editor.scroll + r;
            const line_text = value[rows[idx].start..rows[idx].end];
            var col: u16 = 0;
            var iter = self.ctx.graphemeIterator(line_text);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(line_text);
                const cell_w: u16 = @intCast(self.ctx.stringWidth(bytes));
                if (col + cell_w > width) break;
                surface.writeCell(col, @intCast(r), .{
                    .char = .{ .grapheme = bytes, .width = @intCast(cell_w) },
                });
                col += cell_w;
            }
        }
        if (show_cursor) if (self.cursor) |shape| {
            if (cursor_row >= editor.scroll and cursor_row < editor.scroll + visible) {
                const line_row = rows[cursor_row];
                const col = self.cursorCol(value[line_row.start..editor.cursor], width -| 1);
                surface.cursor = .{ .row = @intCast(cursor_row - editor.scroll), .col = col, .shape = shape };
            }
        };
        return surface;
    }

    fn wrappedText(
        self: *Drawer,
        text: []const u8,
        style: vaxis.Style,
        width: u16,
        max_height: u16,
    ) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const segments = try arena.dupe(vaxis.Segment, &.{.{ .text = text, .style = style }});
        const rich = try arena.create(vxfw.RichText);
        rich.* = .{ .text = segments, .softwrap = true, .width_basis = .parent };
        const drawn = try rich.widget().draw(self.ctx.withConstraints(
            .{ .width = width, .height = 0 },
            .{ .width = width, .height = @max(max_height, 1) },
        ));
        var surface = try self.blank(width, @max(drawn.size.height, 1));
        surface.children = try arena.dupe(
            vxfw.SubSurface,
            &.{.{ .origin = .{ .row = 0, .col = 0 }, .surface = drawn }},
        );
        return surface;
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

    fn clipEllipsis(
        self: *Drawer,
        segments: []const vaxis.Segment,
        width: u16,
        ellipsis_style: vaxis.Style,
    ) Allocator.Error![]const vaxis.Segment {
        var total: usize = 0;
        for (segments) |seg| {
            total += self.ctx.stringWidth(seg.text);
        }
        if (total <= width) return segments;
        if (width == 0) return &.{};
        const prefix = try self.clip(segments, width - 1);
        const out = try self.ctx.arena.alloc(vaxis.Segment, prefix.len + 1);
        @memcpy(out[0..prefix.len], prefix);
        out[prefix.len] = .{ .text = "\u{2026}", .style = ellipsis_style };
        return out;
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
        view_text.drawBorder(&surface, .{ "╭", "╮", "╰", "╯" }, self.theme.border);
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
        const marks = try arena.alloc(bool, text.len);
        @memset(marks, false);
        var any = false;
        var tokens = std.mem.tokenizeAny(u8, filter, " \t");
        while (tokens.next()) |token| {
            var pos: usize = 0;
            while (std.ascii.findIgnoreCase(text[pos..], token)) |rel| {
                const hit = pos + rel;
                @memset(marks[hit .. hit + token.len], true);
                any = true;
                pos = hit + token.len;
            }
        }
        if (!any) {
            try segments.append(arena, .{ .text = text, .style = base });
            return;
        }
        var run_start: usize = 0;
        while (run_start < text.len) {
            const is_match = marks[run_start];
            var run_end = run_start + 1;
            while (run_end < text.len and marks[run_end] == is_match) : (run_end += 1) {}
            try segments.append(arena, .{
                .text = text[run_start..run_end],
                .style = if (is_match) match_style else base,
            });
            run_start = run_end;
        }
    }

    fn listAt(
        self: *Drawer,
        width: u16,
        height: u16,
        row_origin: u16,
        col_origin: u16,
    ) Allocator.Error!vxfw.Surface {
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
            if (self.dialogs) |d| {
                const target = if (self.record_modal) &d.modal_option_hits else &d.option_hits;
                try target.append(d.gpa, .{
                    .row_start = row_origin + row,
                    .row_end = row_origin + row + 1,
                    .col_start = col_origin,
                    .col_end = col_origin + width,
                    .index = index,
                });
            }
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = width, .height = height },
        .cell_size = .{},
    };
    _ = try set.drawDocked(ctx, owner, &themes.default, .beam_blink, width, @max(height / 2, @min(height, 8)));
    _ = try set.drawModals(ctx, owner, &themes.default, .beam_blink, .{ .width = width, .height = height });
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

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 12 },
        .cell_size = .{},
    };
    const drawn = (try set.drawDocked(ctx, owner, &themes.default, .beam_blink, 40, 12)).?;
    const title = drawn.children[0].surface.children[0].surface.children[0].surface;
    var text: std.ArrayList(u8) = .empty;
    for (0..title.size.width) |col| {
        try text.appendSlice(ctx.arena, title.readCell(@intCast(col), 0).char.grapheme);
    }
    try testing.expectEqualStrings(" look \u{00b7} ? Fruit ", text.items);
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
        try set.paste(wide);
        try drawAll(&set, 20, 8);
        try testing.expectEqualStrings(wide, set.open.items[0].asked[0].filter.slice());

        try set.show(try ownedField(8, .{}), .core);
        try set.paste(wide);
        try drawAll(&set, 20, 8);
        try testing.expectEqualStrings(wide, enteredText(try press(&set, enter)));
    }
}

test "a long list moves its selection, filters on typing and answers on enter" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try testing.expectEqual(Outcome.none, try press(&set, typed("a")));
    try set.show(try owned(fruit), .action_param);

    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = vaxis.Key.down }));
    const outcome = try press(&set, enter);
    try testing.expectEqual(Source.action_param, outcome.answered.source);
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
    try set.paste("b\xff\nc");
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
    try set.show(try owned(fruit), .action_param);
    try testing.expect(set.hasModal());
    try testing.expect(set.topDocked() != null);
    set.close(.core, 8);
    set.close(.core, 7);
    try testing.expectEqual(Source.action_param, set.focused().?.source);
    try testing.expect(set.topDocked() == null);
    set.pop();
    try testing.expect(set.isEmpty());
    try testing.expect(!set.hasModal());
}

test "docked core dialogs wrap option descriptions, show shortcuts and hints, and use dialog theme slots" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    const block: content.Block = try .init(
        testing.allocator,
        &.{.{ .text = "Which layout should core questions use?" }},
    );
    defer block.deinit(testing.allocator);
    try set.show(try owned(.{ .id = 11, .questions = &.{.{
        .header = "Layout",
        .text = block,
        .options = &.{
            .{
                .label = "Docked panel",
                .detail = "Keeps the full transcript visible and scrollable above while you read context and decide.",
            },
            .{
                .label = "Other",
                .input = .{ .placeholder = "Type an answer" },
            },
        },
    }} }), .core);

    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 60, .height = 20 },
        .cell_size = .{},
    };
    var custom = themes.default;
    const border_fg: vaxis.Color = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } };
    custom.border = .{ .fg = border_fg };

    const docked = (try set.drawDocked(ctx, owner, &custom, .beam_blink, 60, 18)).?;
    const modals = try set.drawModals(ctx, owner, &custom, .beam_blink, .{ .width = 60, .height = 20 });
    try testing.expectEqual(@as(usize, 0), modals.len);
    try testing.expectEqual(border_fg, docked.children[0].surface.buffer[0].style.fg);

    const text = try surfaceText(arena, docked);
    try testing.expect(std.mem.find(u8, text, "\u{256d}") == null);
    try testing.expect(std.mem.find(u8, text, "\u{2570}") == null);
    try testing.expect(std.mem.find(u8, text, "\u{2502}") == null);
    try testing.expect(std.mem.find(u8, text, "? Layout") != null);
    try testing.expect(std.mem.find(u8, text, "1. Docked panel") != null);
    try testing.expect(std.mem.find(u8, text, "scrollable") != null);
    try testing.expect(std.mem.find(u8, text, "above while") != null);
    try testing.expect(std.mem.find(u8, text, "context and decide.") != null);
    try testing.expect(std.mem.find(u8, text, "1-2 pick") != null);
    try testing.expect(std.mem.find(u8, text, "Esc cancel") != null);

    set.setDockOrigin(.{ .row = 10, .col = 0 });
    const opt2 = set.option_hits.items[1];
    try testing.expect(set.hoverDocked(10 + opt2.row_start, opt2.col_start + 1));
    try testing.expect(!set.hoverDocked(1, 2));
    try testing.expectEqual(
        Outcome.handled,
        try set.handleClick(10 + opt2.row_start, opt2.col_start + 1),
    );
    try testing.expectEqual(@as(u32, 1), set.open.items[0].state().selected);
    const long_note =
        "This is a long custom answer that must wrap cleanly across multiple lines " ++
        "so every word stays visible.";
    for (long_note) |ch| {
        const buf = [_]u8{ch};
        _ = try press(&set, typed(&buf));
    }
    const after_type = (try set.drawDocked(ctx, owner, &custom, .beam_blink, 60, 18)).?;
    const typed_text = try surfaceText(arena, after_type);
    try testing.expect(std.mem.find(u8, typed_text, "every word") != null);
    try testing.expect(std.mem.find(u8, typed_text, "stays visible.") != null);

    const opt1 = set.option_hits.items[0];
    const clicked = try set.handleClick(10 + opt1.row_start, opt1.col_start + 1);
    try testing.expectEqual(@as(u32, 0), picked(clicked));
}

test "clicking docked tabs switches questions and clicking multi-select options toggles them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(.{ .id = 12, .questions = &.{
        .{ .header = "One", .options = &.{ .{ .label = "A" }, .{ .label = "B" } } },
        .{ .header = "Two", .options = &.{ .{ .label = "X" }, .{ .label = "Y" } }, .multiple = true },
    } }), .core);

    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 60, .height = 20 },
        .cell_size = .{},
    };
    _ = try set.drawDocked(ctx, owner, &themes.default, .beam_blink, 60, 16);
    set.setDockOrigin(.{ .row = 5, .col = 0 });
    try testing.expectEqual(@as(usize, 2), set.tab_hits.items.len);

    const tab2 = set.tab_hits.items[1];
    try testing.expect(set.hoverDocked(5 + tab2.row_start, tab2.col_start + 1));
    try testing.expectEqual(Outcome.handled, try set.handleClick(5 + tab2.row_start, tab2.col_start + 1));
    try testing.expectEqual(@as(u32, 1), set.open.items[0].current);

    set.open.items[0].asked[0].done = true;
    var custom = themes.default;
    const done_fg: vaxis.Color = .{ .rgb = .{ 0xa3, 0xbe, 0x8c } };
    custom.done = .{ .fg = done_fg };
    const redrawn = (try set.drawDocked(ctx, owner, &custom, .beam_blink, 60, 16)).?;
    var saw_green_check = false;
    const tab1 = set.tab_hits.items[0];
    const tabs_surf = redrawn.children[1].surface.children[0].surface;
    for (0..tabs_surf.size.width) |c| {
        const cell = tabs_surf.readCell(@intCast(c), 0);
        if (std.mem.eql(u8, cell.char.grapheme, "\u{2713}") and cell.style.fg.eql(done_fg)) {
            saw_green_check = true;
        }
    }
    try testing.expect(tab1.col_end > tab1.col_start);
    try testing.expect(saw_green_check);

    const opt_y = set.option_hits.items[1];
    try testing.expectEqual(Outcome.handled, try set.handleClick(5 + opt_y.row_start, opt_y.col_start + 1));
    try testing.expect(set.open.items[0].state().chosen[1]);
    try testing.expectEqual(Outcome.none, try set.handleClick(1, 2));
}

test "a dialog that is already open from its source stays as it is" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(fruit), .core);
    try set.open.items[0].asked[0].filter.insert("b");
    try set.show(try owned(fruit), .core);
    try set.show(try owned(fruit), .action_param);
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 12 },
        .cell_size = .{},
    };
    const drawn = try set.drawModals(ctx, owner, &themes.default, .beam_blink, .{ .width = 40, .height = 12 });
    const flat = try flattenSurface(ctx.arena, drawn[0].surface);
    const search_child = drawn[0].surface.children[0];
    try testing.expectEqual(@as(i17, 1), search_child.origin.row);
    try testing.expectEqual(@as(u16, 5), search_child.surface.cursor.?.col);
    try testing.expectEqual(vaxis.Cell.CursorShape.beam_blink, search_child.surface.cursor.?.shape);

    var found_bold_e = false;
    for (0..flat.size.width) |col| {
        const cell = flat.readCell(@intCast(col), 4);
        if (std.mem.eql(u8, cell.char.grapheme, "e") and cell.style.bold) found_bold_e = true;
    }
    try testing.expect(found_bold_e);

    var custom = themes.default;
    const title_fg: vaxis.Color = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } };
    custom.strong = .{ .fg = title_fg };
    const styled = try set.drawModals(ctx, owner, &custom, .beam_blink, .{ .width = 40, .height = 12 });
    const styled_flat = try flattenSurface(ctx.arena, styled[0].surface);
    try testing.expectEqual(title_fg, styled_flat.readCell(3, 0).style.fg);
    try testing.expect(!styled_flat.readCell(3, 0).style.bold);

    try testing.expectEqual(@as(u32, 1), picked(try press(&set, enter)));
}

test "modal picker uses top-anchored Option A layout, multi-token filter, right-aligned hints, and mouse actions" {
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    try set.show(try owned(.{
        .id = 0,
        .questions = &.{.{
            .placeholder = "Search commands\u{2026}",
            .options = &.{
                .{ .label = "Switch model", .detail = "Choose the active model", .hint = "ctrl+m" },
                .{ .label = "Cycle model", .detail = "Next configured model", .hint = "alt+m" },
                .{ .label = "Thinking level", .detail = "Set reasoning effort", .hint = "ctrl+t" },
                .{ .label = "Compact", .detail = "Summarize earlier conversation", .hint = "ctrl+k" },
            },
        }},
    }), .command_palette);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 100, .height = 30 },
        .cell_size = .{},
    };

    var nord = themes.default;
    nord.selected = .{ .fg = .{ .rgb = .{ 0xec, 0xef, 0xf4 } }, .bg = .{ .rgb = .{ 0x43, 0x4c, 0x5e } } };
    nord.match = .{ .fg = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } }, .bold = true };

    const before = try set.drawModals(ctx, owner, &nord, .beam_blink, .{ .width = 100, .height = 30 });
    const top_before = before[0].origin.row;
    const height_before = before[0].surface.size.height;
    try testing.expect(top_before <= 6);
    const empty_row = try surfaceRowText(ctx.arena, try flattenSurface(ctx.arena, before[0].surface), 1);
    try testing.expect(std.mem.find(u8, empty_row, "\u{203a} Search commands\u{2026}") != null);

    for ("sw mod") |ch| {
        const buf = [_]u8{ch};
        try testing.expectEqual(Outcome.handled, try press(&set, typed(&buf)));
    }
    const after = try set.drawModals(ctx, owner, &nord, .beam_blink, .{ .width = 100, .height = 30 });
    try testing.expectEqual(top_before, after[0].origin.row);
    try testing.expectEqual(height_before, after[0].surface.size.height);

    const flat = try flattenSurface(ctx.arena, after[0].surface);
    const search_row = try surfaceRowText(ctx.arena, flat, 1);
    try testing.expect(std.mem.find(u8, search_row, "\u{203a} sw mod") != null);
    try testing.expect(std.mem.find(u8, search_row, "1 / 4") != null);

    const divider_row = try surfaceRowText(ctx.arena, flat, 2);
    try testing.expectStringStartsWith(divider_row, "\u{251c}");
    try testing.expectStringEndsWith(divider_row, "\u{2524}");

    const opt_row = try surfaceRowText(ctx.arena, flat, 3);
    try testing.expect(std.mem.find(u8, opt_row, "Switch model") != null);
    try testing.expect(std.mem.find(u8, opt_row, "ctrl+m") != null);
    const detail_row = try surfaceRowText(ctx.arena, flat, 4);
    try testing.expect(std.mem.find(u8, detail_row, "Choose the active model") != null);

    for (2..flat.size.width - 2) |col| {
        try testing.expectEqual(nord.selected.bg, flat.readCell(@intCast(col), 3).style.bg);
        try testing.expectEqual(nord.selected.bg, flat.readCell(@intCast(col), 4).style.bg);
    }

    const footer_row = try surfaceRowText(ctx.arena, flat, flat.size.height - 2);
    try testing.expect(std.mem.find(u8, footer_row, "Enter") != null);
    try testing.expect(std.mem.find(u8, footer_row, "Esc") != null);

    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = 'u', .mods = .{ .ctrl = true } }));
    const reset = try set.drawModals(ctx, owner, &nord, .beam_blink, .{ .width = 100, .height = 30 });
    const box_top: u16 = @intCast(reset[0].origin.row);
    const box_left: u16 = @intCast(reset[0].origin.col);
    try testing.expect(set.hoverModal(box_top + 4, box_left + 4));
    try testing.expect(set.hoverModal(box_top + 5, box_left + 4));
    try testing.expect(!set.hoverModal(0, 0));

    try testing.expect(set.handleModalWheel(false));
    try testing.expectEqual(@as(u32, 1), set.open.items[0].asked[0].selected);
    try testing.expect(set.handleModalWheel(true));
    try testing.expectEqual(@as(u32, 0), set.open.items[0].asked[0].selected);

    const clicked_detail = try set.handleModalClick(box_top + 6, box_left + 4);
    try testing.expectEqual(@as(u32, 1), picked(clicked_detail));

    try set.show(try owned(fruit), .action_param);
    _ = try set.drawModals(ctx, owner, &nord, .beam_blink, .{ .width = 100, .height = 30 });
    const outside = try set.handleModalClick(0, 0);
    try testing.expectEqual(dialogs.Answer.cancel, outside.answered.reply.answer);
}

test "a filter shows a search icon and lines up with the options" {
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    set.icons = &icons;
    try set.show(try owned(fruit), .command_palette);
    try testing.expectEqual(Outcome.handled, try press(&set, typed("e")));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 100, .height = 30 },
        .cell_size = .{ .width = 16, .height = 32 },
    };
    const drawn = try set.drawModals(ctx, owner, &themes.default, .beam_blink, .{ .width = 100, .height = 30 });
    const flat = try flattenSurface(ctx.arena, drawn[0].surface);

    try testing.expect(flat.readCell(2, 1).image != null);
    try testing.expectEqualStrings("e", flat.readCell(4, 1).char.grapheme);
    try testing.expect(!std.mem.eql(u8, " ", flat.readCell(4, 3).char.grapheme));
}

test "the selected option has rounded ends outside its text" {
    const cases = [_]struct { detail: []const u8, rows: u16 }{
        .{ .detail = "", .rows = 1 },
        .{ .detail = "Detail", .rows = 2 },
    };
    for (cases) |case| {
        var icons: tui_icons.Icons = .init(testing.allocator);
        defer icons.deinit();
        var set: Dialogs = .init(testing.allocator);
        defer set.deinit();
        set.icons = &icons;
        var options: [20]Option = @splat(.{ .label = "Option", .detail = case.detail });
        try set.show(try owned(.{ .id = 1, .questions = &.{.{ .options = &options }} }), .command_palette);
        _ = try press(&set, .{ .codepoint = vaxis.Key.down });

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        vxfw.DrawContext.init(.wcwidth);
        const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
        const ctx: vxfw.DrawContext = .{
            .arena = arena_state.allocator(),
            .min = .{},
            .max = .{ .width = 60, .height = 40 },
            .cell_size = .{ .width = 16, .height = 32 },
        };
        const drawn = try set.drawModals(ctx, owner, &themes.default, .beam_blink, .{ .width = 60, .height = 40 });
        const flat = try flattenSurface(ctx.arena, drawn[0].surface);

        const first_row = 3 + case.rows;
        const right = flat.size.width - 4;
        for (3..3 + 3 * case.rows) |row| {
            const selected = row >= first_row and row < first_row + case.rows;
            try testing.expectEqual(selected, flat.readCell(1, @intCast(row)).image != null);
            try testing.expectEqual(selected, flat.readCell(right, @intCast(row)).image != null);
            try testing.expect(flat.readCell(right + 1, @intCast(row)).char.width > 0);
        }
        try testing.expectEqualStrings("\u{203a}", flat.readCell(2, first_row).char.grapheme);
    }
}

test "a modal picker's footer shows icons for its keys" {
    if (!keycaps.native_macos) return error.SkipZigTest;

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    var set: Dialogs = .init(testing.allocator);
    defer set.deinit();
    set.icons = &icons;
    try set.show(try owned(fruit), .command_palette);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 100, .height = 30 },
        .cell_size = .{ .width = 16, .height = 32 },
    };
    const drawn = try set.drawModals(ctx, owner, &themes.default, .beam_blink, .{ .width = 100, .height = 30 });
    const flat = try flattenSurface(ctx.arena, drawn[0].surface);

    const footer = flat.size.height - 2;
    var count: usize = 0;
    for (0..flat.size.width) |col| {
        if (flat.readCell(@intCast(col), footer).image != null) count += 1;
    }
    try testing.expectEqual(@as(usize, 2), count);
}

fn flattenSurface(arena: Allocator, root: vxfw.Surface) !vxfw.Surface {
    var out = try vxfw.Surface.init(arena, root.widget, root.size);
    @memset(out.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
    blitSurface(&out, root, 0, 0);
    return out;
}

fn blitSurface(dst: *vxfw.Surface, src: vxfw.Surface, row_off: i32, col_off: i32) void {
    if (src.buffer.len > 0) {
        for (0..src.size.height) |r| {
            const dr = row_off + @as(i32, @intCast(r));
            if (dr < 0 or dr >= dst.size.height) continue;
            for (0..src.size.width) |c| {
                const dc = col_off + @as(i32, @intCast(c));
                if (dc < 0 or dc >= dst.size.width) continue;
                dst.writeCell(@intCast(dc), @intCast(dr), src.readCell(@intCast(c), @intCast(r)));
            }
        }
    }
    for (src.children) |child| {
        blitSurface(dst, child.surface, row_off + child.origin.row, col_off + child.origin.col);
    }
}

fn surfaceRowText(arena: Allocator, surface: vxfw.Surface, row: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..surface.size.width) |col| {
        const cell = surface.readCell(@intCast(col), row);
        try out.appendSlice(arena, if (cell.char.grapheme.len > 0) cell.char.grapheme else " ");
    }
    return out.items;
}

test "Dialog.take transfers ownership and frees cleanly on allocation failure" {
    const Run = struct {
        fn call(gpa: Allocator) !void {
            const source = try deep.dupe(gpa, dialogs.Dialog{
                .id = 7,
                .agent = "s/1",
                .activity = "waiting",
                .questions = &.{
                    .{
                        .header = "First",
                        .text = .{ .text = "Choose" },
                        .options = &.{
                            .{ .label = "Yes", .detail = "go" },
                            .{ .label = "Custom", .input = .{ .placeholder = "type" } },
                        },
                        .selected = &.{0},
                    },
                    .{
                        .header = "Second",
                        .options = &.{.{ .label = "Only" }},
                        .multiple = true,
                    },
                },
            });
            const taken: Dialog = try .take(gpa, source);
            defer taken.deinit(gpa);
            try testing.expectEqual(@as(u32, 7), taken.id);
            try testing.expectEqualStrings("s/1", taken.agent);
            try testing.expectEqualStrings("waiting", taken.activity);
            try testing.expectEqual(@as(usize, 2), taken.questions.len);
            try testing.expectEqualStrings("Yes", taken.questions[0].options[0].label);
            try testing.expectEqualStrings("type", taken.questions[0].options[1].input.?.placeholder);
            try testing.expect(taken.questions[1].multiple);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.call, .{});
}

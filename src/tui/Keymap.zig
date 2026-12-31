//! Key bindings, mode stack, pending key sequences, and next-key hint lookup.

const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");

const protocol = @import("../protocol/protocol.zig");
const editors = @import("editor.zig");
const keys = @import("keys.zig");
const tui_options = @import("options.zig");
const Screen = @import("view/Screen.zig");

const Keymap = @This();

/// Active key bindings, oldest first. Binding strings are borrowed from the caller's arena or static defaults.
bindings: std.ArrayList(Bound) = .empty,
/// Keys already typed toward a multi-key binding sequence.
pending_keys: [keys.max_sequence]keys.Key = undefined,
pending_keys_len: u8 = 0,
/// Whether the pending-key popup is currently visible.
hints_visible: bool = false,
/// Earliest Unix millisecond timestamp when the pending-key popup may open.
hints_due_ms: ?i64 = null,
/// Active key modes, bottom to top (`mode_stack[mode_depth - 1]` is top).
mode_stack: [max_mode_depth]ActiveMode = undefined,
mode_depth: u8 = 0,

pub const max_mode_depth: u8 = 16;

/// One key step in a compiled binding sequence.
pub const BoundStep = struct {
    key: keys.Key,
    codepoint: u21,
    mods: vaxis.Key.Modifiers,

    pub fn of(key: keys.Key) BoundStep {
        return .{
            .key = key,
            .codepoint = switch (key.base) {
                .char => |char| char,
                .named => |named| codepointOf(named),
            },
            .mods = .{
                .ctrl = key.mods.ctrl,
                .alt = key.mods.alt,
                .shift = key.mods.shift,
                .super = key.mods.super,
            },
        };
    }

    pub fn matches(self: BoundStep, pressed: vaxis.Key) bool {
        return pressed.matches(self.codepoint, self.mods);
    }

    fn codepointOf(named: keys.Named) u21 {
        const Key = vaxis.Key;
        return switch (named) {
            .esc => Key.escape,
            .enter => Key.enter,
            .tab => Key.tab,
            .space => Key.space,
            .backspace => Key.backspace,
            .delete => Key.delete,
            .insert => Key.insert,
            .left => Key.left,
            .right => Key.right,
            .up => Key.up,
            .down => Key.down,
            .home => Key.home,
            .end => Key.end,
            .pageup => Key.page_up,
            .pagedown => Key.page_down,
            inline .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => |f| @field(Key, @tagName(f)),
        };
    }
};

/// A key binding as the TUI matches it.
pub const Bound = struct {
    /// Canonical key sequence spelling shown in hints and the command palette.
    key_text: []const u8,
    /// Optional mode scope (`mode/key`), or null for global bindings.
    mode: ?[]const u8 = null,
    steps: [keys.max_sequence]BoundStep = undefined,
    len: u8 = 0,
    /// Action name, or null to block the key.
    action: ?[]const u8,
    /// Action arguments as JSON, or empty.
    args: []const u8,

    pub fn of(arena: std.mem.Allocator, binding: tui_options.KeyBinding) error{ InvalidKey, OutOfMemory }!Bound {
        const seq = try keys.parseSequence(binding.key);
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        seq.format(&w) catch return error.InvalidKey;
        var out: Bound = .{
            .key_text = try arena.dupe(u8, w.buffered()),
            .mode = seq.mode,
            .len = seq.len,
            .action = binding.action,
            .args = binding.args,
        };
        for (seq.slice(), 0..) |step, i| out.steps[i] = BoundStep.of(step);
        return out;
    }
};

pub const ActiveMode = struct {
    name: []const u8,
    exclusive: bool,
    once: bool,
};

pub const UiAction = enum {
    quit,
    detach,
    clear_prompt,
    submit,
    submit_now,
    newline,
    cursor_home,
    cursor_end,
    cursor_left,
    cursor_right,
    word_left,
    word_right,
    delete_word_back,
    delete_word_forward,
    delete_to_start,
    delete_to_end,
    delete_forward,
    page_up,
    page_down,
    scroll_bottom,
    prev_prompt,
    next_prompt,
    new_session,
    resume_session,
    rename_session,
    session_info,
    open_pane,
    pick_agent,
    pick_surface,
    remove_surface,
    close_pane,
    close_other_panes,
    focus_pane,
    zoom_pane,
    close_tab,
    focus_tab,
    pick_model,
    pick_thinking,
    cycle_tools,
    toggle_timestamps,
    set_view,
    cycle_thinking,
    cycle_model,
    cycle_level,
    command_palette,
    search,
    restart,
    cancel_restart,
    @"suspend",
    open_editor,
    paste_image,
    copy_to_prompt,
    enter_mode,
    exit_mode,
    exit_all_modes,
    show_keys,
    focus_next,
    focus_prev,
    focus_first,
    focus_last,
    toggle_focused,
    copy_focused,
    open_agent,
    scroll_focused_down,
    scroll_focused_up,
    job_next,
    job_prev,
    job_open,
    job_stop,
    search_open,
    search_older,
    search_newer,
    search_filter,
    search_scope,
    search_list,
    search_group,
};

pub const TuiActionSpec = struct {
    action: UiAction,
    label: []const u8 = "",
    hint: []const u8 = "",
    description: []const u8 = "",
    when: When = .always,

    pub const When = enum {
        always,
        has_models,
        multi_models,
        has_levels,
        multi_levels,
        has_agents,
        has_surfaces,
        /// More than one pane in all the tabs.
        multi_panes,
        /// More than one pane in the current tab.
        split_tab,
        multi_tabs,
        restart_pending,
    };

    pub fn name(self: TuiActionSpec) []const u8 {
        return @tagName(self.action);
    }
};

/// The actions that the TUI runs itself, with optional command palette metadata.
pub const tui_actions = [_]TuiActionSpec{
    .{ .action = .quit, .label = "Quit", .description = "Exit jig" },
    .{ .action = .clear_prompt, .hint = "Clear prompt" },
    .{ .action = .submit, .hint = "Submit prompt" },
    .{ .action = .submit_now, .hint = "Send now" },
    .{ .action = .newline, .hint = "Insert newline" },
    .{ .action = .cursor_home, .hint = "Line start" },
    .{ .action = .cursor_end, .hint = "Line end" },
    .{ .action = .cursor_left, .hint = "Cursor left" },
    .{ .action = .cursor_right, .hint = "Cursor right" },
    .{ .action = .word_left, .hint = "Word left" },
    .{ .action = .word_right, .hint = "Word right" },
    .{ .action = .delete_word_back, .hint = "Delete word back" },
    .{ .action = .delete_word_forward, .hint = "Delete word forward" },
    .{ .action = .delete_to_start, .hint = "Delete to start" },
    .{ .action = .delete_to_end, .hint = "Delete to end" },
    .{ .action = .delete_forward, .hint = "Delete char" },
    .{ .action = .page_up, .hint = "Page up" },
    .{ .action = .page_down, .hint = "Page down" },
    .{
        .action = .scroll_bottom,
        .label = "Jump to bottom",
        .description = "Scroll to bottom and follow output",
    },
    .{
        .action = .prev_prompt,
        .label = "Previous prompt",
        .hint = "Previous prompt",
        .description = "Scroll up to your previous prompt",
    },
    .{
        .action = .next_prompt,
        .label = "Next prompt",
        .hint = "Next prompt",
        .description = "Scroll down to your next prompt",
    },
    .{ .action = .new_session, .label = "New session", .description = "Start a fresh conversation" },
    .{ .action = .resume_session, .label = "Resume session", .description = "Switch to a saved session" },
    .{ .action = .rename_session, .label = "Rename", .description = "Set or clear agent title" },
    .{ .action = .session_info, .label = "Session info", .description = "Show session ID, paths, and usage" },
    .{ .action = .open_pane, .label = "Open pane", .description = "Split the focused pane" },
    .{
        .action = .pick_agent,
        .label = "Switch agent",
        .description = "Show another agent in this pane",
        .when = .has_agents,
    },
    .{
        .action = .pick_surface,
        .label = "Switch surface",
        .description = "Show another surface",
        .when = .has_surfaces,
    },
    .{
        .action = .remove_surface,
        .label = "Remove surface",
        .description = "Remove a surface and close its panes",
        .when = .has_surfaces,
    },
    .{
        .action = .close_pane,
        .label = "Close pane",
        .description = "Close the focused pane",
        .when = .multi_panes,
    },
    .{
        .action = .close_other_panes,
        .label = "Close other panes",
        .description = "Close all other panes in this tab",
        .when = .split_tab,
    },
    .{
        .action = .zoom_pane,
        .label = "Zoom pane",
        .description = "Toggle focused pane zoom",
        .when = .split_tab,
    },
    .{ .action = .focus_pane, .hint = "Focus pane", .when = .split_tab },
    .{ .action = .close_tab, .label = "Close tab", .description = "Close the tab and its panes", .when = .multi_tabs },
    .{ .action = .focus_tab, .hint = "Focus tab", .when = .multi_tabs },
    .{
        .action = .pick_model,
        .label = "Change model",
        .description = "Select active model",
        .when = .has_models,
    },
    .{
        .action = .pick_thinking,
        .label = "Change thinking level",
        .description = "Select reasoning effort",
        .when = .has_levels,
    },
    .{
        .action = .cycle_tools,
        .label = "Cycle tools display",
        .description = "Cycle coalesced, summary, or open tools",
    },
    .{
        .action = .toggle_timestamps,
        .label = "Toggle timestamps",
        .description = "Show or hide item timestamps",
    },
    .{
        .action = .set_view,
        .label = "Set view",
        .description = "Set the thinking and tools display",
    },
    .{
        .action = .cycle_thinking,
        .label = "Cycle thinking display",
        .description = "Cycle hidden, brief, or full thinking",
    },
    .{
        .action = .cycle_model,
        .label = "Cycle model",
        .description = "Switch to next model",
        .when = .multi_models,
    },
    .{
        .action = .cycle_level,
        .label = "Cycle thinking level",
        .description = "Switch to next reasoning level",
        .when = .multi_levels,
    },
    .{ .action = .command_palette, .hint = "Command palette" },
    .{
        .action = .search,
        .label = "Search transcript",
        .hint = "Search transcript",
        .description = "Find text in the transcript",
    },
    .{ .action = .restart, .label = "Restart", .description = "Restart the core process" },
    .{
        .action = .cancel_restart,
        .label = "Cancel restart",
        .hint = "Cancel restart",
        .description = "Cancel a pending core restart",
        .when = .restart_pending,
    },
    .{
        .action = .detach,
        .label = "Detach",
        .hint = "Detach",
        .description = "Close the TUI and leave the session to other UIs",
    },
    .{ .action = .@"suspend", .label = "Suspend", .description = "Background jig" },
    .{
        .action = .open_editor,
        .label = "Edit prompt in editor",
        .hint = "Open in editor",
        .description = "Open prompt in $VISUAL / $EDITOR",
    },
    .{
        .action = .paste_image,
        .label = "Paste image",
        .hint = "Paste image",
        .description = "Insert clipboard image into prompt",
    },
    .{ .action = .copy_to_prompt, .hint = "Copy selection" },
    .{ .action = .enter_mode, .hint = "Enter mode" },
    .{ .action = .exit_mode, .hint = "Exit mode" },
    .{ .action = .exit_all_modes, .hint = "Exit all modes" },
    .{ .action = .show_keys, .label = "Show key bindings", .description = "Show active key bindings" },
    .{ .action = .focus_next, .hint = "Next item" },
    .{ .action = .focus_prev, .hint = "Previous item" },
    .{ .action = .focus_first, .hint = "First item" },
    .{ .action = .focus_last, .hint = "Last item" },
    .{ .action = .toggle_focused, .hint = "Toggle item" },
    .{ .action = .copy_focused, .hint = "Copy to prompt" },
    .{ .action = .open_agent, .hint = "Open agent" },
    .{ .action = .scroll_focused_down, .hint = "Scroll call down" },
    .{ .action = .scroll_focused_up, .hint = "Scroll call up" },
    .{ .action = .job_next, .hint = "Next job" },
    .{ .action = .job_prev, .hint = "Previous job" },
    .{ .action = .job_open, .hint = "Open job" },
    .{ .action = .job_stop, .hint = "Stop job" },
    .{ .action = .search_open, .hint = "Older match / go to match" },
    .{ .action = .search_older, .hint = "Older match" },
    .{ .action = .search_newer, .hint = "Newer match" },
    .{ .action = .search_filter, .hint = "Next filter" },
    .{ .action = .search_scope, .hint = "This agent / all agents" },
    .{ .action = .search_list, .hint = "Show / hide list" },
    .{ .action = .search_group, .hint = "Group by agent / time" },
};

pub const own_actions = blk: {
    var out: [tui_actions.len][]const u8 = undefined;
    for (tui_actions, &out) |spec, *dst| {
        dst.* = spec.name();
    }
    break :blk out;
};

/// A validation error reported while installing key bindings.
pub const Problem = union(enum) {
    invalid_mode: []const u8,
    invalid_key: []const u8,
    unknown_mode: []const u8,
    unknown_action: []const u8,
};

/// One candidate match produced by `ScopeIter.next`.
pub const StepMatch = union(enum) {
    prefix: keys.Key,
    blocked,
    action: struct {
        name: []const u8,
        args: []const u8,
    },
};

/// Iterates matching bindings in one mode scope (or global), newest first.
pub const ScopeIter = struct {
    bindings: []const Bound,
    pending: [keys.max_sequence]keys.Key,
    pending_len: u8,
    key: vaxis.Key,
    mode: ?[]const u8,
    dialog_open: bool,
    index: usize,

    pub fn next(self: *ScopeIter) ?StepMatch {
        const next_len: u8 = self.pending_len + 1;
        while (self.index > 0) {
            self.index -= 1;
            const bound = self.bindings[self.index];
            if (!sameMode(bound.mode, self.mode)) continue;
            if (!prefixMatches(bound, self.pending[0..self.pending_len])) continue;
            if (!bound.steps[self.pending_len].matches(self.key)) continue;
            if (bound.len > next_len) {
                if (self.dialog_open) continue;
                return .{ .prefix = bound.steps[self.pending_len].key };
            }
            const action_name = bound.action orelse return .blocked;
            return .{ .action = .{ .name = action_name, .args = bound.args } };
        }
        return null;
    }
};

/// Context passed when filtering and labeling key hints.
pub const HintContext = struct {
    /// Whether the active modes apply.
    modes: bool = true,
    has_models: bool = false,
    multi_models: bool = false,
    has_levels: bool = false,
    multi_levels: bool = false,
    has_agents: bool = false,
    has_surfaces: bool = false,
    multi_panes: bool = false,
    split_tab: bool = false,
    multi_tabs: bool = false,
    restart_pending: bool = false,
    available: []const protocol.Available = &.{},

    pub fn applies(self: HintContext, when: TuiActionSpec.When) bool {
        return switch (when) {
            .always => true,
            .has_models => self.has_models,
            .multi_models => self.multi_models,
            .has_levels => self.has_levels,
            .multi_levels => self.multi_levels,
            .has_agents => self.has_agents,
            .has_surfaces => self.has_surfaces,
            .multi_panes => self.multi_panes,
            .split_tab => self.split_tab,
            .multi_tabs => self.multi_tabs,
            .restart_pending => self.restart_pending,
        };
    }
};

/// Keymap fields tracked for chrome refresh detection across a keypress.
pub const Snapshot = struct {
    pending_len: u8,
    mode_depth: u8,
    hints_visible: bool,
    top_mode: []const u8,

    pub fn eql(self: Snapshot, other: Snapshot) bool {
        return self.pending_len == other.pending_len and
            self.mode_depth == other.mode_depth and
            self.hints_visible == other.hints_visible and
            std.mem.eql(u8, self.top_mode, other.top_mode);
    }
};

pub fn deinit(self: *Keymap, gpa: std.mem.Allocator) void {
    self.bindings.deinit(gpa);
    self.* = undefined;
}

/// Strips the `"tui."` prefix from `action`, or returns null.
pub fn ownAction(action: []const u8) ?[]const u8 {
    const prefix = tui_options.name ++ ".";
    return if (std.mem.startsWith(u8, action, prefix)) action[prefix.len..] else null;
}

pub fn isKnownUiAction(name: []const u8) bool {
    return std.meta.stringToEnum(UiAction, name) != null;
}

pub fn findMode(modes: tui_options.Modes, mode_name: []const u8) ?tui_options.Mode {
    if (!keys.isValidMode(mode_name)) return null;
    for (modes.items) |mode| {
        if (std.mem.eql(u8, mode.name, mode_name)) return mode;
    }
    return null;
}

pub fn sameMode(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

pub fn hasActiveMode(self: *const Keymap, mode_name: []const u8) bool {
    for (self.mode_stack[0..self.mode_depth]) |active| {
        if (std.mem.eql(u8, active.name, mode_name)) return true;
    }
    return false;
}

pub fn topModeName(self: *const Keymap) []const u8 {
    return if (self.mode_depth > 0) self.mode_stack[self.mode_depth - 1].name else "";
}

pub fn pushMode(self: *Keymap, mode: ActiveMode) bool {
    if (self.mode_depth >= max_mode_depth) return false;
    self.mode_stack[self.mode_depth] = mode;
    self.mode_depth += 1;
    return true;
}

pub fn popMode(self: *Keymap) bool {
    if (self.mode_depth == 0) return false;
    self.mode_depth -= 1;
    return true;
}

pub fn clearModes(self: *Keymap) bool {
    if (self.mode_depth == 0) return false;
    self.mode_depth = 0;
    return true;
}

pub fn removeModeAt(self: *Keymap, idx: u8) void {
    std.debug.assert(idx < self.mode_depth);
    var i = idx;
    while (i + 1 < self.mode_depth) : (i += 1) {
        self.mode_stack[i] = self.mode_stack[i + 1];
    }
    self.mode_depth -= 1;
}

pub fn popModeNamed(self: *Keymap, name: []const u8) bool {
    var i = self.mode_depth;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, self.mode_stack[i].name, name)) {
            self.removeModeAt(i);
            return true;
        }
    }
    return false;
}

/// Drops active modes no longer present in `modes` and refreshes `exclusive` flags.
pub fn reconcileModes(self: *Keymap, modes: tui_options.Modes) void {
    var kept: u8 = 0;
    for (0..self.mode_depth) |i| {
        const active = self.mode_stack[i];
        const found = findMode(modes, active.name) orelse continue;
        self.mode_stack[kept] = .{ .name = found.name, .exclusive = found.exclusive, .once = active.once };
        kept += 1;
    }
    self.mode_depth = kept;
}

pub fn cancelPending(self: *Keymap) void {
    self.pending_keys_len = 0;
    self.hints_visible = false;
    self.hints_due_ms = null;
}

pub fn pushPending(self: *Keymap, step: keys.Key) void {
    std.debug.assert(self.pending_keys_len < keys.max_sequence);
    self.pending_keys[self.pending_keys_len] = step;
    self.pending_keys_len += 1;
}

pub fn toggleHints(self: *Keymap) void {
    self.hints_due_ms = null;
    self.hints_visible = !self.hints_visible;
}

/// Schedules the next-key popup after `delay_ms`. Returns whether a timer should be armed.
pub fn armHints(self: *Keymap, now_ms: i64, delay_ms: u16) bool {
    if (delay_ms == 0 or self.hints_visible) return false;
    self.hints_due_ms = now_ms + delay_ms;
    return true;
}

/// Handles the key-hints timer firing at `now_ms`. Returns whether hints became visible.
pub fn onHintsTick(self: *Keymap, now_ms: i64, dialog_open: bool) bool {
    const due = self.hints_due_ms orelse return false;
    if (now_ms < due) return false;
    self.hints_due_ms = null;
    if (self.pending_keys_len == 0 or dialog_open) return false;
    self.hints_visible = true;
    return true;
}

/// Whether `key` runs `action` when no mode is active.
pub fn runsGlobally(self: *const Keymap, key: vaxis.Key, action: []const u8) bool {
    var iter = self.matchScope(key, null, false);
    return switch (iter.next() orelse return false) {
        .action => |bound| std.mem.eql(u8, bound.name, action),
        .prefix, .blocked => false,
    };
}

/// The edit that a single `key` runs in a text field outside the panes, where
/// extension and core actions do not run. Null if a newer binding blocks the
/// key or runs another TUI action.
pub fn editOf(self: *const Keymap, key: vaxis.Key) ?editors.Edit {
    if (self.pending_keys_len > 0) return null;
    var iter = self.matchScope(key, null, true);
    while (iter.next()) |hit| switch (hit) {
        .action => |bound| if (ownAction(bound.name)) |name| return std.meta.stringToEnum(editors.Edit, name),
        .prefix, .blocked => return null,
    };
    return null;
}

pub fn formatPending(self: *const Keymap, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
    if (self.pending_keys_len == 0) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    for (self.pending_keys[0..self.pending_keys_len], 0..) |step, i| {
        if (i > 0) out.writer.writeByte('>') catch return error.OutOfMemory;
        step.format(&out.writer) catch return error.OutOfMemory;
    }
    return out.written();
}

pub fn formatModes(self: *const Keymap, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
    if (self.mode_depth == 0) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    for (self.mode_stack[0..self.mode_depth], 0..) |active, i| {
        if (i > 0) out.writer.writeByte(' ') catch return error.OutOfMemory;
        out.writer.writeAll(active.name) catch return error.OutOfMemory;
    }
    return out.written();
}

pub fn snapshot(self: *const Keymap) Snapshot {
    return .{
        .pending_len = self.pending_keys_len,
        .mode_depth = self.mode_depth,
        .hints_visible = self.hints_visible,
        .top_mode = self.topModeName(),
    };
}

pub fn pendingMatches(self: *const Keymap, bound: Bound) bool {
    return prefixMatches(bound, self.pending_keys[0..self.pending_keys_len]);
}

fn prefixMatches(bound: Bound, pending: []const keys.Key) bool {
    if (bound.len <= pending.len) return false;
    for (pending, 0..) |step, i| {
        if (!bound.steps[i].key.eql(step)) return false;
    }
    return true;
}

/// Parses and installs `list` as the active key bindings. Appends validation
/// errors to `problems` when non-null.
pub fn apply(
    self: *Keymap,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    modes: tui_options.Modes,
    list: []const tui_options.KeyBinding,
    problems: ?*std.ArrayList(Problem),
) std.mem.Allocator.Error!void {
    self.cancelPending();
    self.bindings.clearRetainingCapacity();
    if (problems) |out| {
        for (modes.items) |mode| {
            if (!keys.isValidMode(mode.name)) try out.append(gpa, .{ .invalid_mode = mode.name });
        }
    }
    try self.bindings.ensureTotalCapacity(gpa, list.len);
    for (list) |binding| {
        const bound = Bound.of(arena, binding) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidKey => {
                if (problems) |out| try out.append(gpa, .{ .invalid_key = binding.key });
                continue;
            },
        };
        if (bound.mode) |mode_name| {
            if (findMode(modes, mode_name) == null) {
                if (problems) |out| try out.append(gpa, .{ .unknown_mode = mode_name });
                continue;
            }
        }
        if (bound.action) |action_name| if (ownAction(action_name)) |wanted| {
            if (!isKnownUiAction(wanted)) {
                if (problems) |out| try out.append(gpa, .{ .unknown_action = wanted });
                continue;
            }
        };
        self.bindings.appendAssumeCapacity(bound);
    }
}

/// Returns an iterator over bindings matching `[pending_keys..., key]` in
/// `mode` (or global when null), newest first.
pub fn matchScope(self: *const Keymap, key: vaxis.Key, mode: ?[]const u8, dialog_open: bool) ScopeIter {
    return .{
        .bindings = self.bindings.items,
        .pending = self.pending_keys,
        .pending_len = self.pending_keys_len,
        .key = key,
        .mode = mode,
        .dialog_open = dialog_open,
        .index = self.bindings.items.len,
    };
}

pub fn keyForAction(self: *const Keymap, action_name: []const u8) ?[]const u8 {
    return self.keyForActionInMode(null, action_name);
}

pub fn keyForActionInMode(self: *const Keymap, mode_name: ?[]const u8, action_name: []const u8) ?[]const u8 {
    var index = self.bindings.items.len;
    while (index > 0) {
        index -= 1;
        const binding = self.bindings.items[index];
        if (!sameMode(binding.mode, mode_name)) continue;
        const name = binding.action orelse continue;
        if (!std.mem.eql(u8, name, action_name)) continue;
        if (mode_name != null) {
            if (std.mem.findScalar(u8, binding.key_text, '/')) |slash| return binding.key_text[slash + 1 ..];
        }
        return binding.key_text;
    }
    return null;
}

/// Collects the deduplicated next keys available after `self.pending_keys`
/// in active mode and global scopes.
pub fn collectHints(
    self: *const Keymap,
    arena: std.mem.Allocator,
    ctx: HintContext,
) std.mem.Allocator.Error![]const Screen.KeyHint {
    var out: std.ArrayList(Screen.KeyHint) = .empty;
    var exclusive = false;
    var mode_idx = if (ctx.modes) self.mode_depth else 0;
    while (mode_idx > 0) {
        mode_idx -= 1;
        const active = self.mode_stack[mode_idx];
        try self.collectScopeHints(arena, active.name, ctx, &out);
        if (active.exclusive) exclusive = true;
    }
    if (!exclusive) try self.collectScopeHints(arena, null, ctx, &out);
    return out.items;
}

fn collectScopeHints(
    self: *const Keymap,
    arena: std.mem.Allocator,
    mode: ?[]const u8,
    ctx: HintContext,
    out: *std.ArrayList(Screen.KeyHint),
) std.mem.Allocator.Error!void {
    var index = self.bindings.items.len;
    while (index > 0) {
        index -= 1;
        const bound = self.bindings.items[index];
        if (!sameMode(bound.mode, mode)) continue;
        if (!self.pendingMatches(bound)) continue;
        var key_buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&key_buf);
        bound.steps[self.pending_keys_len].key.format(&w) catch continue;
        const step_text = w.buffered();
        const seen = for (out.items) |existing| {
            if (std.mem.eql(u8, existing.key, step_text)) break true;
        } else false;
        if (seen) continue;
        if (bound.len > self.pending_keys_len + 1) {
            try out.append(arena, .{
                .key = try arena.dupe(u8, step_text),
                .label = "more",
                .more = true,
            });
            continue;
        }
        const action_name = bound.action orelse continue;
        const label = try hintLabel(arena, action_name, bound.args, ctx) orelse continue;
        try out.append(arena, .{
            .key = try arena.dupe(u8, step_text),
            .label = label,
        });
    }
}

fn hintLabel(
    arena: std.mem.Allocator,
    action_name: []const u8,
    args: []const u8,
    ctx: HintContext,
) std.mem.Allocator.Error!?[]const u8 {
    if (ownAction(action_name)) |name| {
        const Split = enum { vertical, horizontal, tab };
        const Args = struct { name: ?[]const u8 = null, to: ?std.json.Value = null, split: ?Split = null };
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const json = if (args.len == 0) "{}" else args;
        const parsed = std.json.parseFromSliceLeaky(Args, arena, json, options) catch Args{};
        const action = std.meta.stringToEnum(UiAction, name) orelse return name;
        for (tui_actions) |spec| {
            if (spec.action == action and !ctx.applies(spec.when)) return null;
        }
        switch (action) {
            .search_filter => if (parsed.to) |to| if (to == .string) return try arena.print("{s} filter", .{
                if (std.mem.eql(u8, to.string, "previous")) "Previous" else "Next",
            }),
            .enter_mode => if (parsed.name) |mode_name| return try arena.print("{s} mode", .{mode_name}),
            .focus_pane => if (parsed.to) |to| if (to == .string) return try arena.print("Focus {s}", .{to.string}),
            .focus_tab => if (parsed.to) |to| switch (to) {
                .string => |text| return if (std.mem.eql(u8, text, "previous")) "Previous tab" else "Next tab",
                .integer => |number| return try arena.print("Tab {d}", .{number}),
                else => {},
            },
            .open_pane => if (parsed.split) |split| return switch (split) {
                .vertical => "Split right",
                .horizontal => "Split below",
                .tab => "New tab",
            },
            else => {},
        }
        for (tui_actions) |spec| {
            if (spec.action != action) continue;
            if (spec.label.len > 0) return spec.label;
            if (spec.hint.len > 0) return spec.hint;
        }
        return try arena.dupe(u8, name);
    }
    for (ctx.available) |action| {
        if (action.hidden) continue;
        if (std.mem.eql(u8, action.name, action_name)) {
            return try arena.dupe(u8, if (action.label.len > 0) action.label else action.name);
        }
    }
    return null;
}

test "apply validates modes, keys, and UI actions and reports problems" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var km: Keymap = .{};
    defer km.deinit(testing.allocator);

    const modes: tui_options.Modes = .{ .items = &.{
        .{ .name = "nav", .exclusive = true },
        .{ .name = "Bad Mode", .exclusive = false },
    } };
    var problems: std.ArrayList(Problem) = .empty;
    defer problems.deinit(testing.allocator);

    try km.apply(testing.allocator, arena, modes, &.{
        .{ .key = "ctrl+s>q", .action = "tui.quit" },
        .{ .key = "nav/j", .action = "tui.focus_next" },
        .{ .key = "bogus+key", .action = "tui.quit" },
        .{ .key = "missing/x", .action = "tui.quit" },
        .{ .key = "ctrl+z", .action = "tui.no_such_action" },
    }, &problems);

    try testing.expectEqual(@as(usize, 2), km.bindings.items.len);
    try testing.expectEqual(@as(usize, 4), problems.items.len);
    try testing.expectEqualStrings("Bad Mode", problems.items[0].invalid_mode);
    try testing.expectEqualStrings("bogus+key", problems.items[1].invalid_key);
    try testing.expectEqualStrings("missing", problems.items[2].unknown_mode);
    try testing.expectEqualStrings("no_such_action", problems.items[3].unknown_action);
    try testing.expectEqualStrings("ctrl+s>q", km.keyForAction("tui.quit").?);
    try testing.expectEqual(@as(?[]const u8, null), km.keyForAction("tui.focus_next"));
    try testing.expectEqual(@as(?[]const u8, null), km.keyForActionInMode("nav", "tui.quit"));
    try testing.expectEqualStrings("j", km.keyForActionInMode("nav", "tui.focus_next").?);
}

test "mode stack pushes, reconciles, pops by name, and formats" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var km: Keymap = .{};
    defer km.deinit(testing.allocator);

    try testing.expect(km.pushMode(.{ .name = "nav", .exclusive = false, .once = false }));
    try testing.expect(km.pushMode(.{ .name = "jobs", .exclusive = true, .once = true }));
    try testing.expectEqualStrings("nav jobs", try km.formatModes(arena));
    try testing.expectEqualStrings("jobs", km.topModeName());
    try testing.expect(km.hasActiveMode("nav"));

    km.reconcileModes(.{ .items = &.{.{ .name = "nav", .exclusive = true }} });
    try testing.expectEqual(@as(u8, 1), km.mode_depth);
    try testing.expect(km.mode_stack[0].exclusive);
    try testing.expect(!km.hasActiveMode("jobs"));
    try testing.expect(km.popModeNamed("nav"));
    try testing.expectEqual(@as(u8, 0), km.mode_depth);
}

test "ScopeIter matches newest first and collectHints deduplicates prefixes and scopes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var km: Keymap = .{};
    defer km.deinit(testing.allocator);

    try km.apply(testing.allocator, arena, .{}, &.{
        .{ .key = "ctrl+s>q", .action = "tui.quit" },
        .{ .key = "ctrl+s>a>b", .action = "tui.restart" },
        .{ .key = "ctrl+s>v", .action = "tui.open_pane", .args = "{\"split\":\"vertical\"}" },
    }, null);

    var iter = km.matchScope(.{ .codepoint = 's', .mods = .{ .ctrl = true } }, null, false);
    const first = iter.next().?;
    try testing.expect(first == .prefix);
    km.pushPending(first.prefix);
    try testing.expectEqualStrings("ctrl+s", try km.formatPending(arena));

    const hints = try km.collectHints(arena, .{});
    try testing.expectEqual(@as(usize, 3), hints.len);
    try testing.expectEqualStrings("v", hints[0].key);
    try testing.expectEqualStrings("Split right", hints[0].label);
    try testing.expectEqualStrings("a", hints[1].key);
    try testing.expect(hints[1].more);
    try testing.expectEqualStrings("q", hints[2].key);
    try testing.expectEqualStrings("Quit", hints[2].label);
}

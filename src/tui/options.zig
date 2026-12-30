//! TUI appearance options customized by Lua `ui_attach` hooks.

const std = @import("std");

const vaxis = @import("vaxis");

const content = @import("../protocol/content.zig");
const tui_icons = @import("icons.zig");
const ui_spinner = @import("spinner.zig");
const syntax = @import("text/syntax.zig");
const transcripts = @import("transcript.zig");
const gutters = @import("view/gutter.zig");
const themes = @import("view/theme.zig");

/// UI identifier exposed as `ui.name` in Lua.
pub const name = "tui";

/// Default footer template rows.
pub const default_footer: []const Row = &.{};

/// Default editor border templates: activity and spinner on top, empty bottom.
pub const default_editor: Editor = .{
    .top = .{ .segments = &.{
        &.{.{ .span = .{ .text = "( $spinner $activity.text( \\($activity.progress%\\)) )" } }},
    } },
    .bottom = .{},
};

pub const Options = struct {
    marks: Marks = .{},
    cursor: Cursor = .{},
    /// The most rows that the open body of a tool call shows. 0 shows all.
    open_call_rows: u16 = 20,
    tool_presentation: transcripts.ToolPresentation = .icon,
    /// How thinking blocks show when the UI attaches.
    thinking: transcripts.ThinkingDisplay = .hidden,
    /// How tool calls show when the UI attaches.
    tools: transcripts.ToolsDisplay = .coalesced,
    /// Minimum consecutive completed tool calls collapsed into a group when
    /// `tools` is `.coalesced`. Must be at least 2.
    tool_group_min: u16 = transcripts.default_tool_group_min,
    /// A prompt that comes more than this many seconds after the latest
    /// time above it has a rule with its time. 0 shows no rules.
    divider: u32 = 900,
    /// Whether prompts, replies and calls show their time when the UI
    /// attaches.
    timestamps: bool = false,
    /// Running-jobs strip configuration.
    jobs: Jobs = .{},
    /// Rows below the editor. Null falls back to `default_footer`.
    footer: ?[]const Row = default_footer,
    /// Editor borders. Null falls back to `default_editor`.
    editor: ?Editor = default_editor,
    /// Terminal window title template (OSC 2). Empty disables title updates.
    window_title: []const u8 = "$title",
    /// Syntax highlighting grammar search paths.
    syntax: Syntax = .{},
    /// Colors and styles for roles, syntax tokens, markdown, and UI chrome.
    theme: Theme = .{},
    /// Named vector icon overrides and disable flags (`false` disables all icons).
    icons: Icons = .{},
    /// Key bindings, oldest first (newer bindings take precedence).
    keys: []const KeyBinding = &default_keys,
    /// Named key modes keyed by mode name.
    modes: Modes = .{ .items = &default_modes },
    /// Milliseconds before a pending key sequence opens a popup listing the
    /// next keys. 0 turns the popup off.
    key_hints: u16 = 500,
};

/// Vector icon configuration from `ui.options.icons`.
pub const Icons = struct {
    enabled: bool = true,
    entries: []const tui_icons.Override = &.{},

    pub fn jsonStringify(self: Icons, jws: anytype) !void {
        if (!self.enabled) return jws.write(false);
        try jws.beginObject();
        for (self.entries) |entry| {
            try jws.objectField(entry.name);
            if (entry.source) |src| {
                try jws.write(src);
            } else {
                try jws.write(false);
            }
        }
        try jws.endObject();
    }
};

/// One key binding entry in `options.keys`.
pub const KeyBinding = struct {
    /// Key or key sequence spelling, optionally prefixed with `mode/`.
    key: []const u8 = "",
    /// Action name (such as `"tui.quit"` or `"interrupt"`), or null to block the key.
    action: ?[]const u8 = null,
    /// Optional action arguments encoded as JSON (empty when absent).
    args: []const u8 = "",

    pub fn jsonStringify(self: KeyBinding, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("key");
        try jws.write(self.key);
        if (self.action) |action| {
            try jws.objectField("action");
            try jws.write(action);
        }
        if (self.args.len > 0) {
            try jws.objectField("args");
            try jws.beginWriteRaw();
            try jws.writer.writeAll(self.args);
            jws.endWriteRaw();
        }
        try jws.endObject();
    }
};

/// Configuration for one named key mode.
pub const Mode = struct {
    name: []const u8,
    exclusive: bool = false,
};

/// Map of mode names to mode settings, serialized as a JSON object.
pub const Modes = struct {
    items: []const Mode = &.{},

    pub fn jsonStringify(self: Modes, jws: anytype) !void {
        try jws.beginObject();
        for (self.items) |mode| {
            try jws.objectField(mode.name);
            try jws.write(.{ .exclusive = mode.exclusive });
        }
        try jws.endObject();
    }
};

/// Default named key modes shipped by the TUI.
pub const default_modes = [_]Mode{
    .{ .name = "transcript", .exclusive = true },
    .{ .name = "jobs", .exclusive = true },
    .{ .name = "search", .exclusive = true },
};

/// Default TUI key bindings, oldest first (newer bindings take precedence).
pub const default_keys = [_]KeyBinding{
    .{ .key = "ctrl+c", .action = "tui.quit" },
    .{ .key = "ctrl+c", .action = "tui.clear_prompt" },
    .{ .key = "enter", .action = "tui.submit" },
    .{ .key = "shift+enter", .action = "tui.newline" },
    .{ .key = "ctrl+j", .action = "tui.newline" },
    .{ .key = "ctrl+a", .action = "tui.cursor_home" },
    .{ .key = "ctrl+e", .action = "tui.cursor_end" },
    .{ .key = "ctrl+b", .action = "tui.cursor_left" },
    .{ .key = "ctrl+f", .action = "tui.cursor_right" },
    .{ .key = "alt+b", .action = "tui.word_left" },
    .{ .key = "alt+f", .action = "tui.word_right" },
    .{ .key = "ctrl+w", .action = "tui.delete_word_back" },
    .{ .key = "alt+d", .action = "tui.delete_word_forward" },
    .{ .key = "ctrl+u", .action = "tui.delete_to_start" },
    .{ .key = "ctrl+k", .action = "tui.delete_to_end" },
    .{ .key = "ctrl+d", .action = "tui.delete_forward" },
    .{ .key = "pageup", .action = "tui.page_up" },
    .{ .key = "pagedown", .action = "tui.page_down" },
    .{ .key = "shift+up", .action = "tui.prev_prompt" },
    .{ .key = "shift+down", .action = "tui.next_prompt" },
    .{ .key = "ctrl+l", .action = "tui.pick_model" },
    .{ .key = "ctrl+o", .action = "tui.cycle_tools" },
    .{ .key = "shift+tab", .action = "tui.cycle_thinking" },
    .{ .key = "ctrl+p", .action = "tui.cycle_model" },
    .{ .key = "ctrl+t", .action = "tui.cycle_level" },
    .{ .key = "ctrl+shift+p", .action = "tui.command_palette" },
    .{ .key = "ctrl+/", .action = "tui.show_keys" },
    .{ .key = "ctrl+shift+f", .action = "tui.search" },
    .{ .key = "ctrl+shift+r", .action = "tui.restart" },
    .{ .key = "ctrl+z", .action = "tui.suspend" },
    .{ .key = "ctrl+s>d", .action = "tui.detach" },
    .{ .key = "ctrl+s>e", .action = "tui.open_editor" },
    .{ .key = "ctrl+v", .action = "tui.paste_image" },
    .{ .key = "ctrl+y", .action = "tui.copy_to_prompt" },
    .{ .key = "ctrl+s>t", .action = "tui.enter_mode", .args = "{\"name\":\"transcript\"}" },
    .{ .key = "transcript/j", .action = "tui.focus_next" },
    .{ .key = "transcript/k", .action = "tui.focus_prev" },
    .{ .key = "transcript/down", .action = "tui.focus_next" },
    .{ .key = "transcript/up", .action = "tui.focus_prev" },
    .{ .key = "transcript/g", .action = "tui.focus_first" },
    .{ .key = "transcript/G", .action = "tui.focus_last" },
    .{ .key = "transcript/enter", .action = "tui.toggle_focused" },
    .{ .key = "transcript/space", .action = "tui.toggle_focused" },
    .{ .key = "transcript/y", .action = "tui.copy_focused" },
    .{ .key = "transcript/o", .action = "tui.open_agent" },
    .{ .key = "transcript/ctrl+d", .action = "tui.scroll_focused_down", .args = "{\"lines\":5}" },
    .{ .key = "transcript/ctrl+u", .action = "tui.scroll_focused_up", .args = "{\"lines\":5}" },
    .{ .key = "transcript/pagedown", .action = "tui.page_down" },
    .{ .key = "transcript/pageup", .action = "tui.page_up" },
    .{ .key = "transcript/[", .action = "tui.prev_prompt" },
    .{ .key = "transcript/]", .action = "tui.next_prompt" },
    .{ .key = "transcript/shift+up", .action = "tui.prev_prompt" },
    .{ .key = "transcript/shift+down", .action = "tui.next_prompt" },
    .{ .key = "transcript/esc", .action = "tui.exit_mode" },
    .{ .key = "ctrl+s>b", .action = "tui.enter_mode", .args = "{\"name\":\"jobs\"}" },
    .{ .key = "ctrl+s>a", .action = "tui.pick_agent" },
    .{ .key = "ctrl+s>S", .action = "tui.pick_surface" },
    .{ .key = "ctrl+s>v", .action = "tui.open_pane", .args = "{\"split\":\"vertical\"}" },
    .{ .key = "ctrl+s>s", .action = "tui.open_pane", .args = "{\"split\":\"horizontal\"}" },
    .{ .key = "ctrl+s>h", .action = "tui.focus_pane", .args = "{\"to\":\"left\"}" },
    .{ .key = "ctrl+s>j", .action = "tui.focus_pane", .args = "{\"to\":\"down\"}" },
    .{ .key = "ctrl+s>k", .action = "tui.focus_pane", .args = "{\"to\":\"up\"}" },
    .{ .key = "ctrl+s>l", .action = "tui.focus_pane", .args = "{\"to\":\"right\"}" },
    .{ .key = "alt+h", .action = "tui.focus_pane", .args = "{\"to\":\"left\"}" },
    .{ .key = "alt+j", .action = "tui.focus_pane", .args = "{\"to\":\"down\"}" },
    .{ .key = "alt+k", .action = "tui.focus_pane", .args = "{\"to\":\"up\"}" },
    .{ .key = "alt+l", .action = "tui.focus_pane", .args = "{\"to\":\"right\"}" },
    .{ .key = "ctrl+s>left", .action = "tui.focus_pane", .args = "{\"to\":\"left\"}" },
    .{ .key = "ctrl+s>down", .action = "tui.focus_pane", .args = "{\"to\":\"down\"}" },
    .{ .key = "ctrl+s>up", .action = "tui.focus_pane", .args = "{\"to\":\"up\"}" },
    .{ .key = "ctrl+s>right", .action = "tui.focus_pane", .args = "{\"to\":\"right\"}" },
    .{ .key = "ctrl+s>w", .action = "tui.focus_pane", .args = "{\"to\":\"next\"}" },
    .{ .key = "ctrl+s>q", .action = "tui.close_pane" },
    .{ .key = "ctrl+s>o", .action = "tui.close_other_panes" },
    .{ .key = "ctrl+s>z", .action = "tui.zoom_pane" },
    .{ .key = "ctrl+s>c", .action = "tui.open_pane", .args = "{\"split\":\"tab\"}" },
    .{ .key = "ctrl+s>n", .action = "tui.focus_tab", .args = "{\"to\":\"next\"}" },
    .{ .key = "alt+tab", .action = "tui.focus_tab", .args = "{\"to\":\"next\"}" },
    .{ .key = "ctrl+s>p", .action = "tui.focus_tab", .args = "{\"to\":\"previous\"}" },
    .{ .key = "ctrl+s>1", .action = "tui.focus_tab", .args = "{\"to\":1}" },
    .{ .key = "ctrl+s>2", .action = "tui.focus_tab", .args = "{\"to\":2}" },
    .{ .key = "ctrl+s>3", .action = "tui.focus_tab", .args = "{\"to\":3}" },
    .{ .key = "ctrl+s>4", .action = "tui.focus_tab", .args = "{\"to\":4}" },
    .{ .key = "ctrl+s>5", .action = "tui.focus_tab", .args = "{\"to\":5}" },
    .{ .key = "ctrl+s>6", .action = "tui.focus_tab", .args = "{\"to\":6}" },
    .{ .key = "ctrl+s>7", .action = "tui.focus_tab", .args = "{\"to\":7}" },
    .{ .key = "ctrl+s>8", .action = "tui.focus_tab", .args = "{\"to\":8}" },
    .{ .key = "ctrl+s>9", .action = "tui.focus_tab", .args = "{\"to\":9}" },
    .{ .key = "alt+1", .action = "tui.focus_tab", .args = "{\"to\":1}" },
    .{ .key = "alt+2", .action = "tui.focus_tab", .args = "{\"to\":2}" },
    .{ .key = "alt+3", .action = "tui.focus_tab", .args = "{\"to\":3}" },
    .{ .key = "alt+4", .action = "tui.focus_tab", .args = "{\"to\":4}" },
    .{ .key = "alt+5", .action = "tui.focus_tab", .args = "{\"to\":5}" },
    .{ .key = "alt+6", .action = "tui.focus_tab", .args = "{\"to\":6}" },
    .{ .key = "alt+7", .action = "tui.focus_tab", .args = "{\"to\":7}" },
    .{ .key = "alt+8", .action = "tui.focus_tab", .args = "{\"to\":8}" },
    .{ .key = "alt+9", .action = "tui.focus_tab", .args = "{\"to\":9}" },
    .{ .key = "ctrl+s>x", .action = "tui.close_tab" },
    .{ .key = "jobs/j", .action = "tui.job_next" },
    .{ .key = "jobs/k", .action = "tui.job_prev" },
    .{ .key = "jobs/down", .action = "tui.job_next" },
    .{ .key = "jobs/up", .action = "tui.job_prev" },
    .{ .key = "jobs/enter", .action = "tui.job_open" },
    .{ .key = "jobs/x", .action = "tui.job_stop" },
    .{ .key = "jobs/esc", .action = "tui.exit_mode" },
    .{ .key = "search/ctrl+c", .action = "tui.exit_mode" },
    .{ .key = "search/esc", .action = "tui.exit_mode" },
    .{ .key = "search/ctrl+l", .action = "tui.search_list" },
    .{ .key = "search/ctrl+g", .action = "tui.search_group" },
    .{ .key = "search/ctrl+shift+f", .action = "tui.search_scope" },
    .{ .key = "search/shift+tab", .action = "tui.search_filter", .args = "{\"to\":\"previous\"}" },
    .{ .key = "search/tab", .action = "tui.search_filter", .args = "{\"to\":\"next\"}" },
    .{ .key = "search/up", .action = "tui.search_older" },
    .{ .key = "search/down", .action = "tui.search_newer" },
    .{ .key = "search/shift+enter", .action = "tui.search_newer" },
    .{ .key = "search/enter", .action = "tui.search_open" },
    .{ .key = "ctrl+c", .action = "interrupt" },
    .{ .key = "esc", .action = "interrupt" },
    .{ .key = "esc", .action = "tui.cancel_restart" },
    .{ .key = "alt+up", .action = "recall" },
    .{ .key = "alt+enter", .action = "send_now" },
    .{ .key = "alt+enter", .action = "tui.submit_now" },
    .{ .key = "alt+x", .action = "tool_stop" },
    .{ .key = "alt+b", .action = "tool_background" },
};

/// Terminal color: `"default"`, a 0-255 palette index, or an RGB hex `#rrggbb`.
pub const Color = union(enum) {
    default,
    index: u8,
    rgb: [3]u8,

    pub fn toVaxis(self: Color) vaxis.Color {
        return switch (self) {
            .default => .default,
            .index => |idx| .{ .index = idx },
            .rgb => |c| .{ .rgb = c },
        };
    }

    pub fn jsonStringify(self: Color, jws: anytype) !void {
        switch (self) {
            .default => try jws.write("default"),
            .index => |idx| try jws.write(idx),
            .rgb => |c| {
                var buf: [7]u8 = undefined;
                const hex = std.mem.print(&buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ c[0], c[1], c[2] }) catch unreachable;
                try jws.write(hex);
            },
        }
    }
};

/// Terminal style for one theme slot. Accepts a shorthand `Color` (setting `fg`)
/// or a table of style attributes in Lua and JSON.
pub const Style = struct {
    fg: ?Color = null,
    bg: ?Color = null,
    bold: bool = false,
    italic: bool = false,
    dim: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
    reverse: bool = false,

    pub fn toVaxis(self: Style) vaxis.Style {
        return .{
            .fg = if (self.fg) |c| c.toVaxis() else .default,
            .bg = if (self.bg) |c| c.toVaxis() else .default,
            .ul_style = if (self.underline) .single else .off,
            .bold = self.bold,
            .italic = self.italic,
            .dim = self.dim,
            .strikethrough = self.strikethrough,
            .reverse = self.reverse,
        };
    }

    pub fn jsonStringify(self: Style, jws: anytype) !void {
        try jws.beginObject();
        if (self.fg) |fg| {
            try jws.objectField("fg");
            try jws.write(fg);
        }
        if (self.bg) |bg| {
            try jws.objectField("bg");
            try jws.write(bg);
        }
        inline for (.{ "bold", "italic", "dim", "underline", "strikethrough", "reverse" }) |field| {
            if (@field(self, field)) {
                try jws.objectField(field);
                try jws.write(true);
            }
        }
        try jws.endObject();
    }
};

/// Style overrides for core semantic roles.
pub const ThemeRoles = struct {
    normal: ?Style = null,
    muted: ?Style = null,
    accent: ?Style = null,
    added: ?Style = null,
    removed: ?Style = null,
    warning: ?Style = null,
    @"error": ?Style = null,
    hint: ?Style = null,
};

/// Style overrides for syntax highlighting token categories.
pub const ThemeSyntax = struct {
    keyword: ?Style = null,
    string: ?Style = null,
    comment: ?Style = null,
    number: ?Style = null,
    type: ?Style = null,
    function: ?Style = null,
    operator: ?Style = null,
    punctuation: ?Style = null,
};

/// Style overrides for rendered Markdown elements.
pub const ThemeMarkdown = struct {
    heading: ?Style = null,
    code: ?Style = null,
    code_block: ?Style = null,
    link: ?Style = null,
    emphasis: ?Style = null,
    strong: ?Style = null,
    strike: ?Style = null,
};

/// Style overrides for TUI transcript and chrome elements.
pub const ThemeUi = struct {
    user: ?Style = null,
    user_mark: ?Style = null,
    reference: ?Style = null,
    reference_unavailable: ?Style = null,
    agent_marks: ?[]const Style = null,
    assistant_mark: ?Style = null,
    thinking: ?Style = null,
    caption: ?Style = null,
    queued: ?Style = null,
    decoration: ?Style = null,
    running: ?Style = null,
    done: ?Style = null,
    failed: ?Style = null,
    tool_running: ?Style = null,
    tool_running_name: ?Style = null,
    tool_running_icon: ?Style = null,
    tool_done: ?Style = null,
    tool_done_name: ?Style = null,
    tool_done_icon: ?Style = null,
    tool_failed: ?Style = null,
    tool_failed_name: ?Style = null,
    tool_failed_icon: ?Style = null,
    tool_group: ?Style = null,
    tool_group_running: ?Style = null,
    tool_group_failed: ?Style = null,
    aside: ?Style = null,
    notice_error: ?Style = null,
    notice_warning: ?Style = null,
    notice_info: ?Style = null,
    border: ?Style = null,
    editor_border: ?Style = null,
    editor_border_unfocused: ?Style = null,
    spinner: ?Style = null,
    footer: ?Style = null,
    tab_bar: ?Style = null,
    tab_active: ?Style = null,
    tab_inactive: ?Style = null,
    tab_accent: ?Style = null,
    scrollbar: ?Style = null,
    scrollbar_drag: ?Style = null,
    focus: ?Style = null,
    selection: ?Style = null,
    selected: ?Style = null,
    match: ?Style = null,
    search_match: ?Style = null,
    search_current: ?Style = null,
};

/// Map of mode names to styles, serialized as a JSON object.
pub const ThemeModes = struct {
    items: []const Item = &.{},

    pub const Item = struct { name: []const u8, style: Style };

    pub fn get(self: ThemeModes, name_wanted: []const u8) ?Style {
        for (self.items) |item| {
            if (std.mem.eql(u8, item.name, name_wanted)) return item.style;
        }
        return null;
    }

    pub fn jsonStringify(self: ThemeModes, jws: anytype) !void {
        try jws.beginObject();
        for (self.items) |item| {
            try jws.objectField(item.name);
            try jws.write(item.style);
        }
        try jws.endObject();
    }
};

/// Grouped theme configuration. Omitted `markdown` and `ui` slots derive from `roles`.
pub const Theme = struct {
    roles: ThemeRoles = .{},
    syntax: ThemeSyntax = .{},
    markdown: ThemeMarkdown = .{},
    ui: ThemeUi = .{},
    /// The prompt's border while a key mode is active, by mode name.
    modes: ThemeModes = .{},

    pub fn resolve(self: Theme) themes.Theme {
        const base = themes.default;
        var roles = base.roles;
        inline for (.{
            .{ "normal", content.Role.normal },
            .{ "muted", content.Role.muted },
            .{ "accent", content.Role.accent },
            .{ "added", content.Role.added },
            .{ "removed", content.Role.removed },
            .{ "warning", content.Role.warning },
            .{ "error", content.Role.err },
            .{ "hint", content.Role.hint },
        }) |entry| {
            if (@field(self.roles, entry[0])) |s| roles.set(entry[1], s.toVaxis());
        }

        var syn = base.syntax;
        inline for (@typeInfo(ThemeSyntax).@"struct".field_names) |field| {
            if (@field(self.syntax, field)) |s| syn.set(@field(syntax.Kind, field), s.toVaxis());
        }

        const accent = roles.get(.accent);
        const muted = roles.get(.muted);
        const custom_accent = self.roles.accent != null;
        const md = self.markdown;
        const ui = self.ui;
        const running = optStyle(ui.running, accent);
        const failed = optStyle(ui.failed, roles.get(.err));
        const tool_running = optStyle(ui.tool_running, base.tool_running);
        const tool_running_name = optStyle(
            ui.tool_running_name,
            if (ui.tool_running) |s| s.toVaxis() else base.tool_running_name,
        );
        const tool_done = optStyle(ui.tool_done, muted);
        const tool_done_name = optStyle(ui.tool_done_name, tool_done);
        const tool_failed = optStyle(ui.tool_failed, base.tool_failed);
        const tool_failed_name = optStyle(
            ui.tool_failed_name,
            if (ui.tool_failed) |s| s.toVaxis() else base.tool_failed_name,
        );

        const user_mark = optStyle(ui.user_mark, roles.get(.warning));

        return .{
            .roles = roles,
            .syntax = syn,
            .heading = optStyle(md.heading, themes.merge(accent, .{ .bold = true })),
            .code = optStyle(md.code, if (custom_accent) accent else base.code),
            .code_block = optStyle(md.code_block, base.code_block),
            .link = optStyle(md.link, themes.merge(accent, .{ .ul_style = .single })),
            .emphasis = optStyle(md.emphasis, base.emphasis),
            .strong = optStyle(md.strong, base.strong),
            .strike = optStyle(md.strike, base.strike),
            .user = optStyle(ui.user, base.user),
            .user_mark = user_mark,
            .reference = optStyle(ui.reference, accent),
            .reference_unavailable = optStyle(
                ui.reference_unavailable,
                themes.merge(roles.get(.warning), .{ .strikethrough = true }),
            ),
            .agent_marks = self.resolveAgentMarks(user_mark, base.agent_marks),
            .assistant_mark = optStyle(ui.assistant_mark, accent),
            .thinking = optStyle(ui.thinking, themes.merge(muted, .{ .italic = true })),
            .caption = optStyle(ui.caption, themes.merge(muted, .{ .italic = true })),
            .queued = optStyle(ui.queued, accent),
            .decoration = optStyle(ui.decoration, muted),
            .running = running,
            .done = optStyle(ui.done, if (self.roles.added != null) roles.get(.added) else base.done),
            .failed = failed,
            .tool_running = tool_running,
            .tool_running_name = tool_running_name,
            .tool_running_icon = optStyle(ui.tool_running_icon, tool_running_name),
            .tool_done = tool_done,
            .tool_done_name = tool_done_name,
            .tool_done_icon = optStyle(ui.tool_done_icon, tool_done_name),
            .tool_failed = tool_failed,
            .tool_failed_name = tool_failed_name,
            .tool_failed_icon = optStyle(ui.tool_failed_icon, tool_failed_name),
            .tool_group = optStyle(ui.tool_group, tool_done),
            .tool_group_running = optStyle(ui.tool_group_running, running),
            .tool_group_failed = optStyle(ui.tool_group_failed, failed),
            .aside = optStyle(ui.aside, if (custom_accent) accent else base.aside),
            .notice_error = optStyle(ui.notice_error, roles.get(.err)),
            .notice_warning = optStyle(ui.notice_warning, roles.get(.warning)),
            .notice_info = optStyle(ui.notice_info, muted),
            .border = optStyle(ui.border, muted),
            .editor_border = optStyle(ui.editor_border, if (custom_accent) accent else base.editor_border),
            .editor_border_unfocused = optStyle(ui.editor_border_unfocused, muted),
            .spinner = optStyle(ui.spinner, base.spinner),
            .footer = optStyle(ui.footer, accent),
            .tab_bar = optStyle(ui.tab_bar, base.tab_bar),
            .tab_active = optStyle(ui.tab_active, base.tab_active),
            .tab_inactive = optStyle(ui.tab_inactive, base.tab_inactive),
            .tab_accent = optStyle(ui.tab_accent, accent),
            .scrollbar = optStyle(ui.scrollbar, muted),
            .scrollbar_drag = optStyle(ui.scrollbar_drag, accent),
            .focus = optStyle(ui.focus, themes.merge(accent, .{ .bold = true })),
            .selection = optStyle(ui.selection, base.selection),
            .selected = optStyle(ui.selected, base.selected),
            .match = optStyle(ui.match, base.match),
            .search_match = optStyle(ui.search_match, base.search_match),
            .search_current = optStyle(ui.search_current, if (custom_accent)
                .{ .fg = base.search_current.fg, .bg = accent.fg, .bold = true }
            else
                base.search_current),
        };
    }

    fn optStyle(given: ?Style, fallback: vaxis.Style) vaxis.Style {
        return if (given) |s| s.toVaxis() else fallback;
    }

    fn resolveAgentMarks(self: Theme, user_mark: vaxis.Style, base: themes.AgentMarks) themes.AgentMarks {
        if (self.ui.agent_marks) |list| {
            var out: themes.AgentMarks = .{};
            const count = @min(list.len, themes.max_agent_marks);
            for (list[0..count], 0..) |style, idx| out.items[idx] = style.toVaxis();
            out.len = @intCast(count);
            return out;
        }
        const candidates = [_]?Style{
            self.roles.accent,
            self.syntax.keyword,
            self.roles.added,
            self.syntax.number,
            self.syntax.function,
            self.syntax.string,
            self.roles.hint,
            self.syntax.type,
            self.roles.removed,
        };
        var out: themes.AgentMarks = .{};
        for (candidates) |candidate| {
            const raw = candidate orelse continue;
            const style = raw.toVaxis();
            if (std.meta.eql(style.fg, user_mark.fg)) continue;
            if (hasMarkStyle(out.slice(), style)) continue;
            out.items[out.len] = style;
            out.len += 1;
        }
        if (out.len > 0) return out;
        return base;
    }

    fn hasMarkStyle(styles: []const vaxis.Style, target: vaxis.Style) bool {
        for (styles) |style| {
            if (style.eql(target)) return true;
        }
        return false;
    }
};

/// Syntax highlighting options.
pub const Syntax = struct {
    /// Additional grammar directories searched before installed defaults.
    /// Empty uses `$XDG_DATA_HOME/jig/grammars` (or `~/.local/share/jig/grammars`).
    grammars: []const []const u8 = &.{},
};

/// Styled span with an optional `$var` role template resolved at render time.
pub const Span = struct {
    span: content.Span,
    role_template: ?[]const u8 = null,
    /// Optional frame-sequence or color-pulse animation.
    animation: ui_spinner.Animation = .none,
};

pub const Segment = []const Span;

/// Segments laid out across a row. Accepts a string, span, or list of spans
/// from Lua.
pub const Row = struct {
    segments: []const Segment = &.{},

    pub fn jsonStringify(self: Row, jws: anytype) !void {
        try jws.beginArray();
        for (self.segments) |segment| {
            if (segment.len == 0) {
                try jws.write("");
            } else if (segment.len == 1) {
                try writeTemplateSpan(jws, segment[0]);
            } else {
                try jws.beginArray();
                for (segment) |span| try writeTemplateSpan(jws, span);
                try jws.endArray();
            }
        }
        try jws.endArray();
    }
};

pub const Jobs = struct {
    /// Maximum running jobs shown directly in the strip above the editor before
    /// collapsing into one expandable summary row. 0 hides the automatic strip
    /// while keeping `$jobs` and `jobs` mode.
    max_rows: u16 = 1,
};

pub const Editor = struct {
    top: Row = default_editor.top,
    bottom: Row = default_editor.bottom,
};

/// The marks in the gutter, each one cell wide.
pub const Marks = struct {
    user: Mark = .{ .span = .{ .text = "\u{2503}" } },
    assistant: Mark = .{ .span = .{ .text = " " } },
    /// A posted aside outside the user/assistant conversation.
    aside: Mark = .{ .span = .{ .text = "\u{25c6}" } },
    /// A tool call waiting to start or streaming arguments. Defaults to a hollow ring.
    pending: Mark = .{ .span = .{ .text = "\u{25cb}" } },
    /// A tool call that runs. Defaults to a ring that fills and empties.
    running: Mark = .{ .span = .{ .text = "\u{25d4}" }, .animation = .{ .rotate = 2000 } },
    /// A running background job in the transcript or jobs strip. Defaults to a muted ring that fills and empties.
    background: Mark = .{ .span = .{ .text = "\u{25d4}" }, .animation = .{ .rotate = 2000 } },
    done: Mark = .{ .span = .{ .text = "\u{2713}" } },
    failed: Mark = .{ .span = .{ .text = "\u{2717}" } },
    /// Focus indicator shown next to the focused transcript row.
    focus: Mark = .{ .span = .{ .text = "\u{258e}" } },
};

pub const Cursor = struct {
    style: enum { block, beam, underline } = .beam,
    blink: bool = true,

    fn shape(self: Cursor) vaxis.Cell.CursorShape {
        return switch (self.style) {
            .block => if (self.blink) .block_blink else .block,
            .beam => if (self.blink) .beam_blink else .beam,
            .underline => if (self.blink) .underline_blink else .underline,
        };
    }
};

/// A span as Lua code writes it: a string, or `[text, attrs]` with `role`,
/// `bold`, `italic`, `spinner` seconds, or `pulse` seconds.
pub const Mark = struct {
    span: content.Span,
    /// Optional frame-sequence or color-pulse animation.
    animation: ui_spinner.Animation = .none,
    /// Optional named vector icon overriding `span.text` when supported.
    icon: ?[]const u8 = null,

    pub fn jsonStringify(self: Mark, jws: anytype) !void {
        if (self.icon) |icon_name| {
            try jws.beginObject();
            try jws.objectField("text");
            try jws.write(self.span.text);
            try jws.objectField("icon");
            try jws.write(icon_name);
            if (self.span.style.role != .normal) {
                try jws.objectField("role");
                try jws.write(self.span.style.role.name());
            }
            inline for (.{ "bold", "italic" }) |field| if (@field(self.span.style, field)) {
                try jws.objectField(field);
                try jws.write(true);
            };
            try jws.endObject();
            return;
        }
        return writeTemplateSpan(jws, .{
            .span = self.span,
            .animation = self.animation,
        });
    }
};

fn writeTemplateSpan(jws: anytype, item: Span) !void {
    const style = item.span.style;
    if (item.role_template == null and
        item.animation == .none and
        std.meta.eql(style, content.Style{}))
    {
        return jws.write(item.span.text);
    }
    try jws.beginArray();
    try jws.write(item.span.text);
    try jws.beginObject();
    if (item.role_template) |role_tmpl| {
        try jws.objectField("role");
        try jws.write(role_tmpl);
    } else if (style.role != .normal) {
        try jws.objectField("role");
        try jws.write(style.role.name());
    }
    inline for (.{ "bold", "italic" }) |field| if (@field(style, field)) {
        try jws.objectField(field);
        try jws.write(true);
    };
    switch (item.animation) {
        .none => {},
        .frames => |ms| {
            try jws.objectField("spinner");
            try jws.write(@as(f64, @floatFromInt(ms)) / std.time.ms_per_s);
        },
        .pulse => |ms| {
            try jws.objectField("pulse");
            try jws.write(@as(f64, @floatFromInt(ms)) / std.time.ms_per_s);
        },
        .rotate => |ms| {
            try jws.objectField("rotate");
            try jws.write(@as(f64, @floatFromInt(ms)) / std.time.ms_per_s);
        },
    }
    try jws.endObject();
    try jws.endArray();
}

/// Decodes TUI options from JSON into `arena`. Omitted options keep defaults;
/// unknown options are ignored. Writes an error description to `problem` on
/// failure.
pub fn read(arena: std.mem.Allocator, json: []const u8, problem: *[]const u8) error{ Invalid, OutOfMemory }!Options {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        json,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            problem.* = "the options are not JSON";
            return error.Invalid;
        },
    };
    var options: Options = .{};
    try readInto(Options, arena, &options, value, "", problem);
    if (options.tool_group_min < 2) {
        return badAt(arena, problem, "tool_group_min", "a whole number at least 2");
    }
    if (options.theme.ui.agent_marks) |list| {
        if (list.len > themes.max_agent_marks) {
            return badAt(
                arena,
                problem,
                "theme.ui.agent_marks",
                std.fmt.comptimePrint("at most {d} styles", .{themes.max_agent_marks}),
            );
        }
    }
    return options;
}

fn fieldPath(arena: std.mem.Allocator, path: []const u8, field: []const u8) error{OutOfMemory}![]const u8 {
    return if (path.len == 0) field else arena.print("{s}.{s}", .{ path, field });
}

fn badAt(
    gpa: std.mem.Allocator,
    slot: *[]const u8,
    where: []const u8,
    comptime what: []const u8, // ziglint-ignore: Z023
) error{ Invalid, OutOfMemory } {
    slot.* = try gpa.print("{s} must be {s}", .{ if (where.len == 0) "the options" else where, what });
    return error.Invalid;
}

fn readInto(
    comptime T: type,
    arena: std.mem.Allocator,
    out: *T,
    value: std.json.Value,
    path: []const u8,
    problem: *[]const u8,
) error{ Invalid, OutOfMemory }!void {
    const bad = struct {
        const at = badAt;
    };
    switch (T) {
        Mark => {
            out.* = try readMark(arena, value, out.*, path, problem);
        },
        Icons => out.* = try readIcons(arena, value, path, problem),
        Row => {
            const items = if (value == .array) value.array.items else return bad.at(arena, problem, path, row_shape);
            const segments = try arena.alloc(Segment, items.len);
            for (items, segments) |item, *segment| {
                segment.* = try readSegment(arena, item) orelse return bad.at(arena, problem, path, row_shape);
            }
            out.* = .{ .segments = segments };
        },
        KeyBinding => out.* = try readKeyBinding(arena, value, problem, path),
        Modes => out.* = try readModes(arena, value, problem, path),
        ThemeModes => out.* = try readThemeModes(arena, value, problem, path),
        Color => out.* = parseColor(value) orelse return bad.at(arena, problem, path, color_err),
        Style => out.* = try readStyle(arena, value, problem, path),
        []const u8 => {
            out.* = switch (value) {
                .string => |text| try arena.dupe(u8, text),
                else => return bad.at(arena, problem, path, "a string"),
            };
        },
        bool => out.* = switch (value) {
            .bool => |flag| flag,
            else => return bad.at(arena, problem, path, "true or false"),
        },
        else => switch (@typeInfo(T)) {
            .int => {
                const number = if (value == .integer) std.math.cast(T, value.integer) else null;
                out.* = number orelse return bad.at(arena, problem, path, std.fmt.comptimePrint(
                    "a whole number from {d} to {d}",
                    .{ std.math.minInt(T), std.math.maxInt(T) },
                ));
            },
            .@"enum" => |info| {
                const text = if (value == .string) value.string else "";
                out.* = std.meta.stringToEnum(T, text) orelse
                    return bad.at(arena, problem, path, comptime choices(info.field_names));
            },
            .optional => |info| out.* = if (value == .null) null else inner: {
                var inner: info.child = initial(info.child);
                try readInto(info.child, arena, &inner, value, path, problem);
                break :inner inner;
            },
            .pointer => |info| {
                const items = if (value == .array) value.array.items else return bad.at(arena, problem, path, "a list");
                const list = try arena.alloc(info.child, items.len);
                for (items, list, 1..) |item, *slot, position| {
                    slot.* = initial(info.child);
                    const at = try arena.print("{s}[{d}]", .{ path, position });
                    try readInto(info.child, arena, slot, item, at, problem);
                }
                out.* = list;
            },
            .@"struct" => |info| {
                const obj = switch (value) {
                    .object => |obj| obj,
                    // Lua encodes an empty table `{}` as `[]` in JSON.
                    .array => |arr| if (arr.items.len == 0) return else return bad.at(arena, problem, path, "a table"),
                    else => return bad.at(arena, problem, path, "a table"),
                };
                inline for (info.field_names, info.field_types) |field, Field| if (obj.get(field)) |inner| {
                    const at = if (path.len == 0) field else try arena.print("{s}.{s}", .{ path, field });
                    try readInto(Field, arena, &@field(out, field), inner, at, problem);
                };
            },
            else => comptime unreachable,
        },
    }
}

fn readMark(
    arena: std.mem.Allocator,
    value: std.json.Value,
    default_mark: Mark,
    path: []const u8,
    problem: *[]const u8,
) error{ Invalid, OutOfMemory }!Mark {
    const out: Mark = switch (value) {
        .object => |obj| try readMarkObject(arena, obj, default_mark, path, problem),
        else => blk: {
            const parsed = try readSpan(value, false) orelse return badAt(
                arena,
                problem,
                path,
                "a string, a span, or { icon = \"check\", text = \"✓\" }",
            );
            break :blk .{ .span = parsed.span, .animation = parsed.animation };
        },
    };
    for (try frames(arena, out)) |frame| {
        if (vaxis.gwidth.gwidth(frame, .unicode) != 1) return badAt(arena, problem, path, "one cell wide");
    }
    return out;
}

fn readMarkObject(
    arena: std.mem.Allocator,
    obj: std.json.ObjectMap,
    default_mark: Mark,
    path: []const u8,
    problem: *[]const u8,
) error{ Invalid, OutOfMemory }!Mark {
    var out: Mark = .{ .span = .{ .text = default_mark.span.text } };
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const inner = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "text")) {
            if (inner != .string) return badAt(arena, problem, path, "text must be a string");
            out.span.text = try arena.dupe(u8, inner.string);
        } else if (std.mem.eql(u8, key, "icon")) {
            if (inner == .bool and !inner.bool) {
                out.icon = null;
            } else if (inner == .string) {
                out.icon = if (inner.string.len > 0) try arena.dupe(u8, inner.string) else null;
            } else {
                return badAt(arena, problem, path, "icon must be a string or false");
            }
        } else if (std.mem.eql(u8, key, "role")) {
            const role_str = if (inner == .string)
                inner.string
            else
                return badAt(arena, problem, path, "invalid role");
            out.span.style.role = content.Role.parse(role_str) orelse
                return badAt(arena, problem, path, "invalid role");
        } else if (std.mem.eql(u8, key, "bold") or std.mem.eql(u8, key, "italic")) {
            if (inner != .bool) return badAt(arena, problem, path, "bold/italic must be true or false");
            if (key[0] == 'b') out.span.style.bold = inner.bool else out.span.style.italic = inner.bool;
        } else {
            return badAt(arena, problem, path, "unknown mark field");
        }
    }
    return out;
}

fn readIcons(
    arena: std.mem.Allocator,
    value: std.json.Value,
    path: []const u8,
    problem: *[]const u8,
) error{ Invalid, OutOfMemory }!Icons {
    switch (value) {
        .bool => |flag| return .{ .enabled = flag, .entries = &.{} },
        .array => |arr| {
            if (arr.items.len == 0) return .{ .enabled = true, .entries = &.{} };
            return badAt(arena, problem, path, "false or a table of icon names to SVG strings or false");
        },
        .object => |obj| {
            const entries = try arena.alloc(tui_icons.Override, obj.count());
            var i: usize = 0;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const icon_name = try arena.dupe(u8, entry.key_ptr.*);
                const src: ?[]const u8 = switch (entry.value_ptr.*) {
                    .string => |text| try arena.dupe(u8, text),
                    .bool => |flag| if (!flag)
                        null
                    else
                        return badAt(arena, problem, path, "icon entry must be an SVG string or false"),
                    else => return badAt(arena, problem, path, "icon entry must be an SVG string or false"),
                };
                entries[i] = .{ .name = icon_name, .source = src };
                i += 1;
            }
            return .{ .enabled = true, .entries = entries };
        },
        else => return badAt(arena, problem, path, "false or a table of icon names to SVG strings or false"),
    }
}

fn readKeyBinding(
    arena: std.mem.Allocator,
    value: std.json.Value,
    problem: *[]const u8,
    path: []const u8,
) error{ Invalid, OutOfMemory }!KeyBinding {
    const obj = switch (value) {
        .object => |obj| obj,
        else => return badAt(arena, problem, path, "a table { key, action?, args? }"),
    };
    const key_val = obj.get("key") orelse
        return badAt(arena, problem, path, "a table with a string key field");
    const key_text = switch (key_val) {
        .string => |s| try arena.dupe(u8, s),
        else => return badAt(arena, problem, try fieldPath(arena, path, "key"), "a string"),
    };
    const action: ?[]const u8 = if (obj.get("action")) |act| switch (act) {
        .null => null,
        .string => |s| if (s.len > 0) try arena.dupe(u8, s) else null,
        else => return badAt(arena, problem, try fieldPath(arena, path, "action"), "a string or nil"),
    } else null;
    const args: []const u8 = if (obj.get("args")) |raw| switch (raw) {
        .null => "",
        .object => try std.json.Stringify.valueAlloc(arena, raw, .{}),
        else => return badAt(arena, problem, try fieldPath(arena, path, "args"), "a table"),
    } else "";
    return .{ .key = key_text, .action = action, .args = args };
}

fn readThemeModes(
    arena: std.mem.Allocator,
    value: std.json.Value,
    problem: *[]const u8,
    path: []const u8,
) error{ Invalid, OutOfMemory }!ThemeModes {
    const obj = switch (value) {
        .object => |obj| obj,
        .array => |arr| if (arr.items.len == 0) return .{} else return badAt(arena, problem, path, "a table"),
        else => return badAt(arena, problem, path, "a table"),
    };
    const items = try arena.alloc(ThemeModes.Item, obj.count());
    var it = obj.iterator();
    for (items) |*item| {
        const kv = it.next() orelse unreachable;
        item.* = .{
            .name = try arena.dupe(u8, kv.key_ptr.*),
            .style = try readStyle(arena, kv.value_ptr.*, problem, try fieldPath(arena, path, kv.key_ptr.*)),
        };
    }
    return .{ .items = items };
}

fn readModes(
    arena: std.mem.Allocator,
    value: std.json.Value,
    problem: *[]const u8,
    path: []const u8,
) error{ Invalid, OutOfMemory }!Modes {
    const obj = switch (value) {
        .object => |obj| obj,
        // Lua serializes an empty table `{}` as `[]` in JSON.
        .array => |arr| if (arr.items.len == 0) return .{} else return badAt(arena, problem, path, "a table"),
        else => return badAt(arena, problem, path, "a table"),
    };
    const items = try arena.alloc(Mode, obj.count());
    var idx: usize = 0;
    var it = obj.iterator();
    while (it.next()) |kv| {
        const cfg = switch (kv.value_ptr.*) {
            .object => |m| m,
            .array => |arr| if (arr.items.len == 0) {
                items[idx] = .{ .name = try arena.dupe(u8, kv.key_ptr.*), .exclusive = false };
                idx += 1;
                continue;
            } else return badAt(arena, problem, try fieldPath(arena, path, kv.key_ptr.*), "a table"),
            else => return badAt(arena, problem, try fieldPath(arena, path, kv.key_ptr.*), "a table"),
        };
        const exclusive = if (cfg.get("exclusive")) |v| switch (v) {
            .bool => |b| b,
            else => return badAt(
                arena,
                problem,
                try fieldPath(arena, try fieldPath(arena, path, kv.key_ptr.*), "exclusive"),
                "a boolean",
            ),
        } else false;
        items[idx] = .{ .name = try arena.dupe(u8, kv.key_ptr.*), .exclusive = exclusive };
        idx += 1;
    }
    return .{ .items = items };
}

fn parseColor(value: std.json.Value) ?Color {
    return switch (value) {
        .integer => |n| .{ .index = std.math.cast(u8, n) orelse return null },
        .string => |s| blk: {
            if (std.mem.eql(u8, s, "default")) break :blk .default;
            if (s.len != 7 or s[0] != '#') break :blk null;
            const r = std.fmt.parseInt(u8, s[1..3], 16) catch break :blk null;
            const g = std.fmt.parseInt(u8, s[3..5], 16) catch break :blk null;
            const b = std.fmt.parseInt(u8, s[5..7], 16) catch break :blk null;
            break :blk .{ .rgb = .{ r, g, b } };
        },
        else => null,
    };
}

const color_err = "\"default\", a color index from 0 to 255, or a hex color such as \"#ff00aa\"";

fn readStyle(
    arena: std.mem.Allocator,
    value: std.json.Value,
    problem: *[]const u8,
    path: []const u8,
) error{ Invalid, OutOfMemory }!Style {
    switch (value) {
        .integer, .string => {
            const c = parseColor(value) orelse return badAt(arena, problem, path, color_err);
            return .{ .fg = c };
        },
        .array => |arr| {
            if (arr.items.len == 0) return .{};
            return badAt(arena, problem, path, "a color or a style table");
        },
        .object => |obj| {
            var style: Style = .{};
            const info = @typeInfo(Style).@"struct";
            inline for (info.field_names, info.field_types) |field, Field| {
                if (obj.get(field)) |inner| {
                    const at = try fieldPath(arena, path, field);
                    try readInto(Field, arena, &@field(style, field), inner, at, problem);
                }
            }
            return style;
        },
        else => return badAt(arena, problem, path, "a color or a style table"),
    }
}

const row_shape = "a list of segments, each a string, a span or a list of spans";

fn initial(comptime T: type) T {
    return if (@typeInfo(T) == .@"struct") .{} else undefined;
}

/// A segment from `value`, a span or a list of spans, without role
/// templates. Null when `value` is neither.
pub fn readValue(arena: std.mem.Allocator, value: std.json.Value) error{OutOfMemory}!?Segment {
    return readSegmentKind(arena, value, false);
}

fn readSegment(arena: std.mem.Allocator, value: std.json.Value) error{OutOfMemory}!?Segment {
    return readSegmentKind(arena, value, true);
}

fn readSegmentKind(
    arena: std.mem.Allocator,
    value: std.json.Value,
    allow_role_template: bool,
) error{OutOfMemory}!?Segment {
    if (try readSpan(value, allow_role_template)) |span| return try arena.dupe(Span, &.{span});
    const items = if (value == .array) value.array.items else return null;
    const spans = try arena.alloc(Span, items.len);
    for (items, spans) |item, *span| span.* = try readSpan(item, allow_role_template) orelse return null;
    return spans;
}

fn choices(comptime names: []const [:0]const u8) []const u8 {
    var text: []const u8 = "";
    for (names, 0..) |field, index| {
        const join = if (index == 0) "" else if (index == names.len - 1) " or " else ", ";
        text = text ++ join ++ "\"" ++ field ++ "\"";
    }
    return text;
}

fn readSpan(value: std.json.Value, allow_role_template: bool) error{OutOfMemory}!?Span {
    switch (value) {
        .string => |text| return .{ .span = .{ .text = text } },
        .array => |array| {
            if (array.items.len == 0 or array.items.len > 2 or array.items[0] != .string) return null;
            var out: Span = .{ .span = .{ .text = array.items[0].string } };
            if (array.items.len == 1) return out;
            const attrs = switch (array.items[1]) {
                .object => |object| object,
                else => return null,
            };
            var fields = attrs.iterator();
            while (fields.next()) |field| {
                const key = field.key_ptr.*;
                const inner = field.value_ptr.*;
                if (std.mem.eql(u8, key, "role")) {
                    const role_str = if (inner == .string) inner.string else return null;
                    if (content.Role.parse(role_str)) |role| {
                        out.span.style.role = role;
                    } else if (allow_role_template and role_str.len > 1 and role_str[0] == '$') {
                        out.role_template = role_str;
                    } else return null;
                } else if (std.mem.eql(u8, key, "bold") or std.mem.eql(u8, key, "italic")) {
                    if (inner != .bool) return null;
                    if (key[0] == 'b') out.span.style.bold = inner.bool else out.span.style.italic = inner.bool;
                } else if (std.mem.eql(u8, key, "spinner")) {
                    if (out.animation != .none) return null;
                    const seconds: f64 = switch (inner) {
                        .float => |number| number,
                        .integer => |number| @floatFromInt(number),
                        else => return null,
                    };
                    if (!(seconds >= 0.05 and seconds <= 60)) return null;
                    out.animation = .{ .frames = @intFromFloat(@round(seconds * std.time.ms_per_s)) };
                } else if (std.mem.eql(u8, key, "pulse")) {
                    if (out.animation != .none) return null;
                    const seconds: f64 = switch (inner) {
                        .float => |number| number,
                        .integer => |number| @floatFromInt(number),
                        else => return null,
                    };
                    if (!(seconds >= 0.2 and seconds <= 60)) return null;
                    out.animation = .{ .pulse = @intFromFloat(@round(seconds * std.time.ms_per_s)) };
                } else if (std.mem.eql(u8, key, "rotate")) {
                    if (out.animation != .none) return null;
                    const seconds: f64 = switch (inner) {
                        .float => |number| number,
                        .integer => |number| @floatFromInt(number),
                        else => return null,
                    };
                    if (!(seconds >= 0.5 and seconds <= 60)) return null;
                    out.animation = .{ .rotate = @intFromFloat(@round(seconds * std.time.ms_per_s)) };
                } else return null;
            }
            return out;
        },
        else => return null,
    }
}

/// The frames of a mark: its lines when it spins, else its text.
fn frames(arena: std.mem.Allocator, given: Mark) error{OutOfMemory}![]const []const u8 {
    if (given.animation != .frames) return arena.dupe([]const u8, &.{given.span.text});
    var list: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, given.span.text, '\n');
    while (lines.next()) |line| try list.append(arena, line);
    return list.items;
}

/// A gutter or job mark with an optional frame-sequence or color-pulse animation.
pub const AnimMark = struct {
    text: []const u8,
    animation: ui_spinner.Animation = .none,
    style: vaxis.Style,

    pub fn animated(self: AnimMark) bool {
        return self.animation != .none;
    }

    pub fn redrawInterval(self: AnimMark, palette: *const vaxis.Palette) ?u16 {
        return switch (self.animation) {
            .none, .rotate => null,
            .frames => |ms| ms,
            .pulse => |ms| ui_spinner.pulseInterval(ms, palette, self.style),
        };
    }

    pub fn resolve(self: AnimMark, now_ms: i64, palette: *const vaxis.Palette) gutters.Mark {
        return switch (self.animation) {
            .none => .{
                .glyph = self.text,
                .style = self.style,
                .icon = tui_icons.pulseIconName(self.text),
                .icon_cols = 1,
            },
            .rotate => .{ .glyph = self.text, .style = self.style },
            .frames => |ms| .{
                .glyph = ui_spinner.frameAt(self.text, ms, now_ms),
                .style = self.style,
                .spinner = if (std.mem.eql(u8, self.text, ui_spinner.default.frames))
                    .{ .interval_ms = ms, .now_ms = now_ms }
                else
                    null,
            },
            .pulse => |ms| .{
                .glyph = self.text,
                .style = ui_spinner.pulseStyle(self.style, ms, now_ms, palette),
            },
        };
    }

    pub fn eql(a: AnimMark, b: AnimMark) bool {
        return std.mem.eql(u8, a.text, b.text) and
            a.animation.eql(b.animation) and
            a.style.eql(b.style);
    }

    pub fn clone(self: AnimMark, arena: std.mem.Allocator) std.mem.Allocator.Error!AnimMark {
        return .{
            .text = try arena.dupe(u8, self.text),
            .animation = self.animation,
            .style = self.style,
        };
    }
};

/// Resolved visual styling derived from `Options`.
pub const Look = struct {
    user: gutters.Mark,
    assistant: gutters.Mark,
    aside: gutters.Mark,
    done: gutters.Mark,
    failed: gutters.Mark,
    focus: gutters.Mark,
    /// Mark for a tool call waiting to start or streaming arguments.
    pending: AnimMark,
    /// Mark for a running tool call.
    running: AnimMark,
    /// Mark for a running background job in the transcript or jobs strip.
    background: AnimMark,
    cursor: vaxis.Cell.CursorShape,
    open_call_rows: u16,
    tool_presentation: transcripts.ToolPresentation,
    /// The pause before a prompt that shows a rule, in milliseconds. 0
    /// shows none.
    divider_ms: i64,
    /// Resolved TUI theme for roles, syntax highlighting, markdown, and chrome.
    theme: themes.Theme,

    pub const default: Look = of(.{});

    fn animMark(given: Mark, base: vaxis.Style, theme: *const themes.Theme) AnimMark {
        return .{
            .text = if (given.animation == .frames) given.span.text else firstLine(given.span.text),
            .animation = given.animation,
            .style = styleOf(given.span.style, base, theme),
        };
    }

    /// Resolves marks, cursor, limits, and theme from `options`.
    pub fn of(options: Options) Look {
        const resolved = options.theme.resolve();
        const marks = options.marks;
        return .{
            .user = mark(marks.user, resolved.user_mark, &resolved),
            .assistant = mark(marks.assistant, resolved.assistant_mark, &resolved),
            .aside = mark(marks.aside, resolved.aside, &resolved),
            .done = mark(marks.done, resolved.done, &resolved),
            .failed = mark(marks.failed, resolved.failed, &resolved),
            .focus = mark(marks.focus, resolved.focus, &resolved),
            .pending = animMark(marks.pending, resolved.roles.get(.muted), &resolved),
            .running = animMark(marks.running, resolved.running, &resolved),
            .background = animMark(marks.background, resolved.roles.get(.muted), &resolved),
            .cursor = options.cursor.shape(),
            .open_call_rows = options.open_call_rows,
            .tool_presentation = options.tool_presentation,
            .divider_ms = @as(i64, options.divider) * std.time.ms_per_s,
            .theme = resolved,
        };
    }

    pub fn eql(a: Look, b: Look) bool {
        return markEql(a.user, b.user) and
            markEql(a.assistant, b.assistant) and
            markEql(a.aside, b.aside) and
            markEql(a.done, b.done) and
            markEql(a.failed, b.failed) and
            markEql(a.focus, b.focus) and
            a.pending.eql(b.pending) and
            a.running.eql(b.running) and
            a.background.eql(b.background) and
            a.cursor == b.cursor and
            a.open_call_rows == b.open_call_rows and
            a.tool_presentation == b.tool_presentation and
            a.divider_ms == b.divider_ms and
            a.theme.eql(b.theme);
    }

    pub fn clone(self: Look, arena: std.mem.Allocator) std.mem.Allocator.Error!Look {
        return .{
            .user = try cloneMark(arena, self.user),
            .assistant = try cloneMark(arena, self.assistant),
            .aside = try cloneMark(arena, self.aside),
            .done = try cloneMark(arena, self.done),
            .failed = try cloneMark(arena, self.failed),
            .focus = try cloneMark(arena, self.focus),
            .pending = try self.pending.clone(arena),
            .running = try self.running.clone(arena),
            .background = try self.background.clone(arena),
            .cursor = self.cursor,
            .open_call_rows = self.open_call_rows,
            .tool_presentation = self.tool_presentation,
            .divider_ms = self.divider_ms,
            .theme = self.theme,
        };
    }

    fn cloneMark(arena: std.mem.Allocator, m: gutters.Mark) std.mem.Allocator.Error!gutters.Mark {
        return .{
            .glyph = try arena.dupe(u8, m.glyph),
            .style = m.style,
            .icon = if (m.icon) |icon_name| try arena.dupe(u8, icon_name) else null,
        };
    }

    fn markEql(a: gutters.Mark, b: gutters.Mark) bool {
        const icon_eql = if (a.icon == null and b.icon == null)
            true
        else if (a.icon != null and b.icon != null)
            std.mem.eql(u8, a.icon orelse "", b.icon orelse "")
        else
            false;
        return std.mem.eql(u8, a.glyph, b.glyph) and a.style.eql(b.style) and icon_eql;
    }

    fn mark(given: Mark, base: vaxis.Style, theme: *const themes.Theme) gutters.Mark {
        return .{
            .glyph = firstLine(given.span.text),
            .style = styleOf(given.span.style, base, theme),
            .icon = given.icon,
        };
    }

    fn styleOf(given: content.Style, base: vaxis.Style, theme: *const themes.Theme) vaxis.Style {
        var over = if (given.role == .normal) vaxis.Style{} else theme.role(given.role);
        over.bold = over.bold or given.bold;
        over.italic = over.italic or given.italic;
        return themes.merge(base, over);
    }

    fn firstLine(text: []const u8) []const u8 {
        return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    }
};

const testing = std.testing;

test "the Lua annotations name each option" {
    const annotations = @embedFile("options.lua");
    inline for (.{
        .{ Options, "jig.ui.TuiOptions" },
        .{ Marks, "jig.ui.TuiMarks" },
        .{ Cursor, "jig.ui.TuiCursor" },
        .{ Editor, "jig.ui.TuiEditor" },
        .{ Syntax, "jig.ui.TuiSyntax" },
        .{ Theme, "jig.ui.TuiTheme" },
        .{ ThemeRoles, "jig.ui.TuiThemeRoles" },
        .{ ThemeSyntax, "jig.ui.TuiThemeSyntax" },
        .{ ThemeMarkdown, "jig.ui.TuiThemeMarkdown" },
        .{ ThemeUi, "jig.ui.TuiThemeUi" },
        .{ Style, "jig.ui.TuiStyleTable" },
        .{ KeyBinding, "jig.ui.TuiKeyBinding" },
        .{ Jobs, "jig.ui.TuiJobs" },
    }) |pair| {
        const start = std.mem.find(u8, annotations, "---@class " ++ pair[1] ++ " ") orelse
            std.mem.find(u8, annotations, "---@class " ++ pair[1] ++ "\n") orelse
            return error.TestUnexpectedResult;
        const rest = annotations[start..];
        const block = rest[0 .. std.mem.find(u8, rest, "\n\n") orelse rest.len];
        const names = @typeInfo(pair[0]).@"struct".field_names;
        inline for (names) |field| {
            try testing.expect(std.mem.find(u8, block, "\n---@field " ++ field ++ " ") != null);
        }
        try testing.expectEqual(names.len, std.mem.count(u8, block, "\n---@field "));
    }
    const styles = comptime blk: {
        var text: []const u8 = "";
        for (@typeInfo(@FieldType(Cursor, "style")).@"enum".field_names, 0..) |style, index| {
            text = text ++ (if (index == 0) "" else "|") ++ "\"" ++ style ++ "\"";
        }
        break :blk text;
    };
    try testing.expect(std.mem.find(u8, annotations, "---@field style " ++ styles ++ "\n") != null);
}

test "the defaults written as JSON read back as the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const defaults: Options = .{};
    const json = try std.json.Stringify.valueAlloc(arena, defaults, .{});
    var problem: []const u8 = "";
    try testing.expectEqualDeep(Options{}, try read(arena, json, &problem));
}

test "mark parses string or span while omitted options keep defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const options = try read(arena,
        \\{"marks":{"user":">","done":["+",{"role":"added","bold":true}],"failed":["!",{"role":"error"}],
        \\ "running":["a\nb",{"spinner":0.2}],"background":["c\nd",{"spinner":0.25}]},
        \\ "cursor":{"style":"block","blink":false},"unknown":1,"open_call_rows":8,"tool_presentation":"both"}
    , &problem);
    try testing.expectEqual(@as(u16, 8), options.open_call_rows);
    try testing.expectEqualStrings(">", options.marks.user.span.text);
    try testing.expectEqual(content.Role.added, options.marks.done.span.style.role);
    try testing.expect(options.marks.done.span.style.bold);
    try testing.expectEqual(content.Role.err, options.marks.failed.span.style.role);
    try testing.expectEqualStrings("\u{25c6}", options.marks.aside.span.text);
    try testing.expectEqual(ui_spinner.Animation{ .frames = 200 }, options.marks.running.animation);
    try testing.expectEqual(ui_spinner.Animation{ .frames = 250 }, options.marks.background.animation);
    const written = try std.json.Stringify.valueAlloc(arena, options, .{});
    try testing.expect(std.mem.find(u8, written, "\"role\":\"error\"") != null);
    try testing.expectEqualDeep(options, try read(arena, written, &problem));

    try testing.expectEqualStrings("\u{25cb}", Look.default.pending.text);
    try testing.expect(!Look.default.pending.animated());
    try testing.expectEqual(themes.default.roles.get(.muted), Look.default.pending.style);
    for ([_]AnimMark{ Look.default.background, Look.default.running }) |mark| {
        try testing.expectEqualStrings("\u{25d4}", mark.text);
        try testing.expectEqual(ui_spinner.Animation{ .rotate = 2000 }, mark.animation);
    }
    try testing.expectEqual(themes.default.running, Look.default.running.style);
    try testing.expectEqual(themes.default.roles.get(.muted), Look.default.background.style);

    const look: Look = .of(options);
    try testing.expectEqualStrings("+", look.done.glyph);
    try testing.expectEqual(themes.default.role(.added).fg, look.done.style.fg);
    try testing.expect(look.done.style.bold);
    // Without a role, a mark keeps the style of its kind.
    try testing.expectEqual(themes.default.user_mark.fg, look.user.style.fg);
    try testing.expectEqualStrings("a\nb", look.running.text);
    try testing.expectEqual(ui_spinner.Animation{ .frames = 200 }, look.running.animation);
    try testing.expectEqualStrings("c\nd", look.background.text);
    try testing.expectEqual(ui_spinner.Animation{ .frames = 250 }, look.background.animation);
    try testing.expectEqual(vaxis.Cell.CursorShape.block, look.cursor);
    try testing.expectEqual(@as(u16, 8), look.open_call_rows);
    try testing.expectEqual(transcripts.ToolPresentation.both, look.tool_presentation);
}

test "the footer and the borders of the editor read as rows of segments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const options = try read(arena,
        \\{"footer":[["~/work"],["",["fake",{"role":"muted"}],[["a",{"bold":true}],"b"]]],
        \\ "editor":{"top":[[" ",["|\n/",{"spinner":0.1}]]]}}
    , &problem);
    const footer = options.footer.?;
    try testing.expectEqual(2, footer.len);
    try testing.expectEqualStrings("~/work", footer[0].segments[0][0].span.text);
    const second = footer[1].segments;
    try testing.expectEqual(3, second.len);
    try testing.expectEqual(0, second[0][0].span.text.len);
    try testing.expectEqual(content.Role.muted, second[1][0].span.style.role);
    try testing.expectEqual(2, second[2].len);
    try testing.expect(second[2][0].span.style.bold);
    try testing.expectEqualStrings("b", second[2][1].span.text);
    const top = options.editor.?.top.segments;
    try testing.expectEqual(1, top.len);
    try testing.expectEqual(ui_spinner.Animation{ .frames = 100 }, top[0][1].animation);
    try testing.expectEqual(0, options.editor.?.bottom.segments.len);

    const written = try std.json.Stringify.valueAlloc(arena, options, .{});
    try testing.expectEqualDeep(options, try read(arena, written, &problem));
    try testing.expectEqual(null, (try read(arena, "{\"footer\":null}", &problem)).footer);
    const dynamic = try read(arena, "{\"footer\":[[[\"$model\",{\"role\":\"$usage.context.role\"}]]]}", &problem);
    try testing.expectEqualStrings("$usage.context.role", dynamic.footer.?[0].segments[0][0].role_template.?);
}

test "the interval of a spinner reads back as the milliseconds it was written from" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    var options: Options = .{};
    options.marks.running.animation = .{ .frames = 1001 };
    const written = try std.json.Stringify.valueAlloc(arena, options, .{});
    const back = try read(arena, written, &problem);
    try testing.expectEqual(ui_spinner.Animation{ .frames = 1001 }, back.marks.running.animation);
    try testing.expectEqual(ui_spinner.Animation{ .rotate = 2000 }, back.marks.background.animation);
}

test "an option of the wrong kind or a mark that is not one cell wide names the option" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{\"cursor\":{\"style\":\"square\"}}", "cursor.style must be \"block\", \"beam\" or \"underline\"" },
        .{ "{\"cursor\":{\"blink\":1}}", "cursor.blink must be true or false" },
        .{ "{\"marks\":{\"done\":\"ok\"}}", "marks.done must be one cell wide" },
        .{ "{\"marks\":{\"running\":[\"a\\nbc\",{\"spinner\":0.1}]}}", "marks.running must be one cell wide" },
        .{
            "{\"marks\":{\"failed\":[\"x\",{\"role\":\"loud\"}]}}",
            "marks.failed must be a string, a span, or { icon = \"check\", text = \"✓\" }",
        },
        .{
            "{\"marks\":{\"failed\":[\"x\",{\"role\":\"err\"}]}}",
            "marks.failed must be a string, a span, or { icon = \"check\", text = \"✓\" }",
        },
        .{
            "{\"marks\":{\"failed\":[\"x\",{\"role\":\"$usage.context.role\"}]}}",
            "marks.failed must be a string, a span, or { icon = \"check\", text = \"✓\" }",
        },
        .{ "{\"marks\":3}", "marks must be a table" },
        .{ "{\"footer\":[[1]]}", "footer[1] must be a list of segments, each a string, a span or a list of spans" },
        .{ "{\"footer\":[[[\"x\",{\"role\":\"loud\"}]]]}", "footer[1] must be " ++ row_shape },
        .{ "{\"footer\":{}}", "footer must be a list" },
        .{ "{\"editor\":{\"top\":\"x\"}}", "editor.top must be " ++ row_shape },
        .{ "{\"open_call_rows\":-1}", "open_call_rows must be a whole number from 0 to 65535" },
        .{ "{\"open_call_rows\":2.5}", "open_call_rows must be a whole number from 0 to 65535" },
        .{ "[", "the options are not JSON" },
    };
    for (cases) |case| {
        var problem: []const u8 = "";
        try testing.expectError(error.Invalid, read(arena, case[0], &problem));
        try testing.expectEqualStrings(case[1], problem);
    }
}

test "syntax option parses grammar directories" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var problem: []const u8 = "";
    const parsed = try read(
        arena,
        "{\"syntax\":{\"grammars\":[\"/opt/grammars\",\"~/grammars\"]}," ++
            "\"theme\":{\"syntax\":{\"keyword\":{\"fg\":\"#ff8800\",\"bold\":true}," ++
            "\"comment\":{\"fg\":8,\"italic\":true,\"dim\":false}}}}",
        &problem,
    );
    try testing.expectEqual(@as(usize, 2), parsed.syntax.grammars.len);
    try testing.expectEqualStrings("/opt/grammars", parsed.syntax.grammars[0]);
    try testing.expectEqualStrings("~/grammars", parsed.syntax.grammars[1]);

    const look: Look = .of(parsed);
    const kw = look.theme.syntaxStyle(.keyword);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0xff, 0x88, 0x00 } }, kw.fg);
    try testing.expect(kw.bold);
    const cm = look.theme.syntaxStyle(.comment);
    try testing.expectEqual(vaxis.Color{ .index = 8 }, cm.fg);
    try testing.expect(cm.italic);
    try testing.expect(!cm.dim);
    // Unspecified categories keep defaults.
    try testing.expectEqual(vaxis.Color{ .index = 2 }, look.theme.syntaxStyle(.string).fg);
}

test "theme option parses grouped roles, syntax, markdown, and ui with shorthand colors and role-derived defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Default empty theme resolves to the exact 16-color terminal default.
    const default_look: Look = .of(.{});
    try testing.expect(default_look.theme.eql(themes.default));

    // Role-only theme cascades roles to omitted markdown/ui slots without leaking ANSI defaults.
    var problem: []const u8 = "";
    const role_only = try read(
        arena,
        "{\"theme\":{\"roles\":{\"normal\":{\"fg\":\"#d8dee9\",\"bg\":\"#2e3440\"}," ++
            "\"muted\":\"#4c566a\",\"accent\":\"#88c0d0\",\"added\":\"#a3be8c\"," ++
            "\"removed\":\"#bf616a\",\"warning\":\"#ebcb8b\",\"error\":\"#bf616a\"," ++
            "\"hint\":\"#81a1c1\"},\"syntax\":[],\"markdown\":[],\"ui\":[]}}",
        &problem,
    );
    const derived = Look.of(role_only).theme;
    const nord0: vaxis.Color = .{ .rgb = .{ 0x2e, 0x34, 0x40 } };
    const nord3: vaxis.Color = .{ .rgb = .{ 0x4c, 0x56, 0x6a } };
    const nord4: vaxis.Color = .{ .rgb = .{ 0xd8, 0xde, 0xe9 } };
    const nord8: vaxis.Color = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } };
    const nord11: vaxis.Color = .{ .rgb = .{ 0xbf, 0x61, 0x6a } };
    const nord13: vaxis.Color = .{ .rgb = .{ 0xeb, 0xcb, 0x8b } };
    const nord14: vaxis.Color = .{ .rgb = .{ 0xa3, 0xbe, 0x8c } };
    try testing.expectEqual(nord4, derived.role(.normal).fg);
    try testing.expectEqual(nord0, derived.role(.normal).bg);
    try testing.expectEqual(nord8, derived.heading.fg);
    try testing.expect(derived.heading.bold);
    try testing.expectEqual(nord8, derived.link.fg);
    try testing.expectEqual(vaxis.Style.Underline.single, derived.link.ul_style);
    try testing.expectEqual(nord8, derived.code.fg);
    try testing.expectEqual(nord8, derived.editor_border.fg);
    try testing.expectEqual(nord8, derived.aside.fg);
    try testing.expectEqual(nord8, derived.footer.fg);
    try testing.expectEqual(nord8, derived.focus.fg);
    try testing.expect(derived.focus.bold);
    try testing.expectEqual(nord14, derived.done.fg);
    try testing.expect(!derived.done.dim);
    try testing.expectEqual(nord11, derived.failed.fg);
    try testing.expectEqual(nord3, derived.tool_done.fg);
    try testing.expectEqual(nord3, derived.tool_done_name.fg);
    try testing.expectEqual(nord3, derived.tool_done_icon.fg);
    try testing.expectEqual(nord3, derived.tool_group.fg);
    try testing.expect(!derived.tool_done_name.bold);
    try testing.expect(derived.tool_running.eql(.{}));
    try testing.expect(derived.tool_running_name.eql(.{ .bold = true }));
    try testing.expect(derived.tool_running_icon.eql(.{ .bold = true }));
    try testing.expect(derived.tool_failed.eql(.{}));
    try testing.expect(derived.tool_failed_name.eql(.{ .bold = true }));
    try testing.expect(derived.tool_failed_icon.eql(.{ .bold = true }));
    try testing.expectEqual(nord11, derived.notice_error.fg);
    try testing.expectEqual(nord13, derived.notice_warning.fg);
    try testing.expectEqual(nord13, derived.user_mark.fg);
    try testing.expectEqual(nord8, derived.reference.fg);
    try testing.expectEqual(nord13, derived.reference_unavailable.fg);
    try testing.expect(derived.reference_unavailable.strikethrough);
    try testing.expectEqual(nord3, derived.notice_info.fg);
    try testing.expectEqual(nord3, derived.decoration.fg);
    try testing.expectEqual(nord3, derived.scrollbar.fg);
    try testing.expectEqual(nord3, derived.thinking.fg);
    try testing.expect(derived.thinking.italic);
    try testing.expect(derived.agent_marks.len > 0);
    for (derived.agent_marks.slice()) |style| {
        try testing.expect(style.fg == .rgb);
        try testing.expect(!std.meta.eql(style.fg, derived.user_mark.fg));
    }

    // Explicit syntax, markdown, and ui overrides win over role-derived defaults.
    const full = try read(
        arena,
        "{\"marks\":{\"focus\":\">\"}" ++
            ",\"theme\":{\"roles\":{\"accent\":\"#88c0d0\"}," ++
            "\"syntax\":{\"keyword\":{\"fg\":\"#81a1c1\",\"bold\":true},\"comment\":8}," ++
            "\"markdown\":{\"code\":\"#8fbcbb\",\"link\":{\"fg\":\"#81a1c1\",\"underline\":false}}," ++
            "\"ui\":{\"editor_border\":\"#5e81ac\",\"tool_running\":\"#e5e9f0\",\"tool_failed\":\"#d8dee9\"," ++
            "\"tool_done_icon\":\"#81a1c1\",\"tool_group\":\"#8fbcbb\"," ++
            "\"reference\":\"#88c0d0\",\"reference_unavailable\":{\"fg\":\"#bf616a\",\"strikethrough\":true}," ++
            "\"selection\":{\"bg\":\"#434c5e\"}," ++
            "\"selected\":{\"fg\":\"#eceff4\",\"bg\":\"#434c5e\"},\"match\":{\"fg\":\"#88c0d0\",\"bold\":true}}}}",
        &problem,
    );
    const full_look: Look = .of(full);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0xe5, 0xe9, 0xf0 } }, full_look.theme.tool_running_name.fg);
    try testing.expect(!full_look.theme.tool_running_name.bold);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0xe5, 0xe9, 0xf0 } }, full_look.theme.tool_running_icon.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x81, 0xa1, 0xc1 } }, full_look.theme.tool_done_icon.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x8f, 0xbc, 0xbb } }, full_look.theme.tool_group.fg);
    try testing.expectEqual(nord4, full_look.theme.tool_failed_name.fg);
    try testing.expect(!full_look.theme.tool_failed_name.bold);
    try testing.expectEqual(nord4, full_look.theme.tool_failed_icon.fg);
    try testing.expectEqualStrings(">", full_look.focus.glyph);
    try testing.expectEqual(nord8, full_look.focus.style.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x81, 0xa1, 0xc1 } }, full_look.theme.syntaxStyle(.keyword).fg);
    try testing.expect(full_look.theme.syntaxStyle(.keyword).bold);
    try testing.expectEqual(vaxis.Color{ .index = 8 }, full_look.theme.syntaxStyle(.comment).fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x8f, 0xbc, 0xbb } }, full_look.theme.code.fg);
    try testing.expectEqual(vaxis.Style.Underline.off, full_look.theme.link.ul_style);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x5e, 0x81, 0xac } }, full_look.theme.editor_border.fg);
    try testing.expectEqual(nord8, full_look.theme.reference.fg);
    try testing.expectEqual(nord11, full_look.theme.reference_unavailable.fg);
    try testing.expect(full_look.theme.reference_unavailable.strikethrough);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x43, 0x4c, 0x5e } }, full_look.theme.selection.bg);
    try testing.expect(!full_look.theme.selection.reverse);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0xec, 0xef, 0xf4 } }, full_look.theme.selected.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x43, 0x4c, 0x5e } }, full_look.theme.selected.bg);
    try testing.expectEqual(nord8, full_look.theme.match.fg);
    try testing.expect(full_look.theme.match.bold);
}

test "theme modes read as a style for each mode name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const options = try read(arena,
        \\{"theme":{"modes":{"transcript":"#88c0d0","nav":{"fg":3,"bold":true}}}}
    , &problem);
    const modes = options.theme.modes;
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 0x88, 0xc0, 0xd0 } }, modes.get("transcript").?.toVaxis().fg);
    try testing.expect(modes.get("nav").?.toVaxis().bold);
    try testing.expectEqual(null, modes.get("jobs"));

    const written = try std.json.Stringify.valueAlloc(arena, options, .{});
    try testing.expectEqualDeep(options, try read(arena, written, &problem));
    try testing.expectError(error.Invalid, read(arena, "{\"theme\":{\"modes\":{\"nav\":\"blue\"}}}", &problem));
    try testing.expect(std.mem.find(u8, problem, "modes.nav") != null);
}

test "theme ui.agent_marks parses custom palettes, rotates, and enforces limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(u8, 9), themes.default.agent_marks.len);
    for (themes.default.agent_marks.slice(), 0..) |style, idx| {
        try testing.expect(!std.meta.eql(style.fg, themes.default.user_mark.fg));
        for (themes.default.agent_marks.slice()[idx + 1 ..]) |other| {
            try testing.expect(!std.meta.eql(style.fg, other.fg));
        }
    }

    var problem: []const u8 = "";
    const custom = try read(
        arena,
        "{\"theme\":{\"ui\":{\"agent_marks\":[\"#112233\",{\"fg\":\"#445566\",\"bold\":true},6]}}}",
        &problem,
    );
    const look: Look = .of(custom);
    try testing.expectEqual(@as(u8, 3), look.theme.agent_marks.len);
    const c0: vaxis.Color = .{ .rgb = .{ 0x11, 0x22, 0x33 } };
    const c1: vaxis.Color = .{ .rgb = .{ 0x44, 0x55, 0x66 } };
    const c2: vaxis.Color = .{ .index = 6 };
    try testing.expectEqual(c0, look.theme.agent_marks.forAgent(0, look.user.style).fg);
    try testing.expectEqual(c1, look.theme.agent_marks.forAgent(1, look.user.style).fg);
    try testing.expect(look.theme.agent_marks.forAgent(1, look.user.style).bold);
    try testing.expectEqual(c2, look.theme.agent_marks.forAgent(2, look.user.style).fg);
    try testing.expectEqual(c0, look.theme.agent_marks.forAgent(3, look.user.style).fg);
    try testing.expectEqual(c1, look.theme.agent_marks.forAgent(4, look.user.style).fg);

    const empty = try read(arena, "{\"theme\":{\"ui\":{\"agent_marks\":[]}}}", &problem);
    const empty_look: Look = .of(empty);
    try testing.expectEqual(@as(u8, 0), empty_look.theme.agent_marks.len);
    const fallback_mark = empty_look.theme.agent_marks.forAgent(2, empty_look.user.style);
    try testing.expectEqual(empty_look.user.style.fg, fallback_mark.fg);

    const too_many = "{\"theme\":{\"ui\":{\"agent_marks\":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17]}}}";
    try testing.expectError(error.Invalid, read(arena, too_many, &problem));
    try testing.expect(problem.len > 0);
}

test "theme option rejects invalid colors and style attributes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_][]const u8{
        "{\"theme\":{\"roles\":{\"accent\":256}}}",
        "{\"theme\":{\"roles\":{\"accent\":\"#12345\"}}}",
        "{\"theme\":{\"ui\":{\"editor_border\":{\"fg\":\"not-a-color\"}}}}",
        "{\"theme\":{\"ui\":{\"selection\":{\"reverse\":\"yes\"}}}}",
    };
    for (cases) |raw| {
        var problem: []const u8 = "";
        try testing.expectError(error.Invalid, read(arena, raw, &problem));
        try testing.expect(problem.len > 0);
    }
}

test "icons option and mark icon parse overrides and disables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";

    const off = try read(arena, "{\"icons\":false}", &problem);
    try testing.expect(!off.icons.enabled);
    try testing.expectEqual(@as(usize, 0), off.icons.entries.len);

    const raw =
        \\{"icons":{"custom":"M4 4L20 20","copy":false},
        \\"marks":{"done":{"icon":"check","text":"✓","role":"added"}}}
    ;
    const parsed = try read(arena, raw, &problem);
    try testing.expect(parsed.icons.enabled);
    try testing.expectEqual(@as(usize, 2), parsed.icons.entries.len);
    const look: Look = .of(parsed);
    try testing.expectEqualStrings("check", look.done.icon.?);
    try testing.expectEqualStrings("✓", look.done.glyph);
}

test "tool_group_min defaults to 4 and rejects values below 2" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";

    const defaults = try read(arena, "{}", &problem);
    try testing.expectEqual(@as(u16, 4), defaults.tool_group_min);

    const two = try read(arena, "{\"tool_group_min\":2}", &problem);
    try testing.expectEqual(@as(u16, 2), two.tool_group_min);

    for ([_][]const u8{
        "{\"tool_group_min\":0}",
        "{\"tool_group_min\":1}",
        "{\"tool_group_min\":-1}",
    }) |raw| {
        problem = "";
        try testing.expectError(error.Invalid, read(arena, raw, &problem));
        try testing.expect(problem.len > 0);
    }
}

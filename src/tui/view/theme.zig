//! How the view looks: one style for each role of content and for each part
//! of the transcript.

const std = @import("std");

const vaxis = @import("vaxis");

const Role = @import("../../protocol/content.zig").Role;
const syntax = @import("../text/syntax.zig");

pub const max_agent_marks = 16;

/// Ordered styles applied to agent-sent message marks, rotating by agent number.
pub const AgentMarks = struct {
    items: [max_agent_marks]vaxis.Style = @splat(.{}),
    len: u8 = 0,

    pub fn fromSlice(styles: []const vaxis.Style) AgentMarks {
        std.debug.assert(styles.len <= max_agent_marks);
        var out: AgentMarks = .{ .len = @intCast(styles.len) };
        @memcpy(out.items[0..styles.len], styles);
        return out;
    }

    pub fn slice(self: *const AgentMarks) []const vaxis.Style {
        return self.items[0..self.len];
    }

    pub fn forAgent(self: *const AgentMarks, agent_num: usize, fallback: vaxis.Style) vaxis.Style {
        if (self.len == 0) return fallback;
        return self.items[agent_num % self.len];
    }

    pub fn eql(a: AgentMarks, b: AgentMarks) bool {
        if (a.len != b.len) return false;
        for (a.slice(), b.slice()) |sa, sb| {
            if (!sa.eql(sb)) return false;
        }
        return true;
    }
};

pub const Theme = struct {
    /// The style of each role that content can have.
    roles: std.EnumArray(Role, vaxis.Style),
    /// The style of each syntax highlight token kind.
    syntax: std.EnumArray(syntax.Kind, vaxis.Style),
    /// The text of a prompt of the user.
    user: vaxis.Style,
    /// The dot that marks a prompt of the user.
    user_mark: vaxis.Style,
    /// Prompt reference token in the editor and attachment rows.
    reference: vaxis.Style,
    /// Prompt reference token whose provider is unavailable.
    reference_unavailable: vaxis.Style,
    /// Rotating gutter and sender styles for messages sent by other agents.
    agent_marks: AgentMarks,
    /// The dot that marks a reply of the model.
    assistant_mark: vaxis.Style,
    /// Text that the model wrote while it reasoned.
    thinking: vaxis.Style,
    /// Caption beneath an inline display picture.
    caption: vaxis.Style,
    /// Queued prompt text and its gutter mark.
    queued: vaxis.Style,
    heading: vaxis.Style,
    /// Code inside a line of text.
    code: vaxis.Style,
    /// The lines of a fenced or indented code block.
    code_block: vaxis.Style,
    link: vaxis.Style,
    emphasis: vaxis.Style,
    strong: vaxis.Style,
    strike: vaxis.Style,
    /// Marks at the left that are not text: a gutter, a bullet, a rule.
    decoration: vaxis.Style,
    /// The mark of a tool call that runs, ended well, or failed.
    running: vaxis.Style,
    done: vaxis.Style,
    failed: vaxis.Style,
    /// The row text, tool name, and icon of a tool call that runs, ended well, or failed,
    /// and the label of a collapsed tool group.
    tool_running: vaxis.Style,
    tool_running_name: vaxis.Style,
    tool_running_icon: vaxis.Style,
    tool_done: vaxis.Style,
    tool_done_name: vaxis.Style,
    tool_done_icon: vaxis.Style,
    tool_failed: vaxis.Style,
    tool_failed_name: vaxis.Style,
    tool_failed_icon: vaxis.Style,
    tool_group: vaxis.Style,
    tool_group_running: vaxis.Style,
    tool_group_failed: vaxis.Style,
    /// The mark and label of an aside outside the user/assistant conversation.
    aside: vaxis.Style,
    notice_error: vaxis.Style,
    notice_warning: vaxis.Style,
    notice_info: vaxis.Style,
    /// The border of chrome regions: dialogs, popups, and pane splits.
    border: vaxis.Style,
    /// The border of the prompt in the focused pane and in unfocused panes.
    editor_border: vaxis.Style,
    editor_border_unfocused: vaxis.Style,
    /// The spinner of an activity, over the style around it.
    spinner: vaxis.Style,
    /// The footer under the prompt.
    footer: vaxis.Style,
    /// Optional tab bar background, active tab, inactive tab, and accent overrides.
    tab_bar: vaxis.Style,
    tab_active: vaxis.Style,
    tab_inactive: vaxis.Style,
    tab_accent: vaxis.Style,
    /// Transcript scrollbar thumb in resting and dragged states.
    scrollbar: vaxis.Style,
    scrollbar_drag: vaxis.Style,
    /// Style shown on the focused transcript item and key-hint keys.
    focus: vaxis.Style,
    /// Style merged onto selected transcript cells.
    selection: vaxis.Style,
    /// Style applied to the selected row in a dialog list.
    selected: vaxis.Style,
    /// Style merged onto filter matches in a dialog list.
    match: vaxis.Style,
    /// A match of a transcript search, and the match that the search is on.
    search_match: vaxis.Style,
    search_current: vaxis.Style,

    pub fn role(self: *const Theme, which: Role) vaxis.Style {
        return self.roles.get(which);
    }

    pub fn syntaxStyle(self: *const Theme, kind: syntax.Kind) vaxis.Style {
        return self.syntax.get(kind);
    }

    pub fn eql(a: Theme, b: Theme) bool {
        const info = @typeInfo(Theme).@"struct";
        @setEvalBranchQuota(10_000);
        inline for (info.field_names, info.field_types) |name, Field| {
            const va = @field(a, name);
            const vb = @field(b, name);
            if (Field == vaxis.Style or Field == AgentMarks) {
                if (!va.eql(vb)) return false;
            } else {
                for (va.values, vb.values) |sa, sb| {
                    if (!sa.eql(sb)) return false;
                }
            }
        }
        return true;
    }
};

fn color(index: u8) vaxis.Color {
    return .{ .index = index };
}

/// Layers `over` onto `base`, overriding colors when set and merging attributes.
pub fn merge(base: vaxis.Style, over: vaxis.Style) vaxis.Style {
    var out = base;
    if (over.fg != .default) out.fg = over.fg;
    if (over.bg != .default) out.bg = over.bg;
    if (over.ul_style != .off) out.ul_style = over.ul_style;
    out.bold = base.bold or over.bold;
    out.italic = base.italic or over.italic;
    out.dim = base.dim or over.dim;
    out.strikethrough = base.strikethrough or over.strikethrough;
    out.reverse = base.reverse or over.reverse;
    return out;
}

/// Uses only the first 16 colors of the terminal's palette, so it follows the
/// terminal's own color scheme.
pub const default: Theme = .{
    .roles = .init(.{
        .normal = .{},
        .muted = .{ .dim = true },
        .accent = .{ .fg = color(4) },
        .added = .{ .fg = color(2) },
        .removed = .{ .fg = color(1) },
        .warning = .{ .fg = color(3) },
        .err = .{ .fg = color(1) },
        .hint = .{ .fg = color(8) },
    }),
    .syntax = .init(.{
        .keyword = .{ .fg = color(5) },
        .string = .{ .fg = color(2) },
        .comment = .{ .dim = true },
        .number = .{ .fg = color(6) },
        .type = .{ .fg = color(3) },
        .function = .{ .fg = color(4) },
        .operator = .{},
        .punctuation = .{},
    }),
    .user = .{},
    .user_mark = .{ .fg = color(3) },
    .reference = .{ .fg = color(4) },
    .reference_unavailable = .{ .fg = color(3), .strikethrough = true },
    .agent_marks = .fromSlice(&.{
        .{ .fg = color(6) },
        .{ .fg = color(5) },
        .{ .fg = color(2) },
        .{ .fg = color(4) },
        .{ .fg = color(14) },
        .{ .fg = color(13) },
        .{ .fg = color(10) },
        .{ .fg = color(12) },
        .{ .fg = color(9) },
    }),
    .assistant_mark = .{ .fg = color(4) },
    .thinking = .{ .dim = true, .italic = true },
    .caption = .{ .dim = true, .italic = true },
    .queued = .{ .fg = color(4) },
    .heading = .{ .bold = true, .fg = color(4) },
    .code = .{ .fg = color(6) },
    .code_block = .{},
    .link = .{ .fg = color(4), .ul_style = .single },
    .emphasis = .{ .italic = true },
    .strong = .{ .bold = true },
    .strike = .{ .strikethrough = true },
    .decoration = .{ .dim = true },
    .running = .{ .fg = color(4) },
    .done = .{ .fg = color(2), .dim = true },
    .failed = .{ .fg = color(1) },
    .tool_running = .{},
    .tool_running_name = .{ .bold = true },
    .tool_running_icon = .{ .bold = true },
    .tool_done = .{ .dim = true },
    .tool_done_name = .{ .dim = true },
    .tool_done_icon = .{ .dim = true },
    .tool_failed = .{},
    .tool_failed_name = .{ .bold = true },
    .tool_failed_icon = .{ .bold = true },
    .tool_group = .{ .dim = true },
    .tool_group_running = .{ .fg = color(4) },
    .tool_group_failed = .{ .fg = color(1) },
    .aside = .{ .fg = color(5) },
    .notice_error = .{ .fg = color(1) },
    .notice_warning = .{ .fg = color(3) },
    .notice_info = .{ .dim = true },
    .border = .{ .dim = true },
    .editor_border = .{ .fg = color(5) },
    .editor_border_unfocused = .{ .dim = true },
    .spinner = .{},
    .footer = .{ .fg = color(4) },
    .tab_bar = .{},
    .tab_active = .{},
    .tab_inactive = .{},
    .tab_accent = .{ .fg = color(4) },
    .scrollbar = .{ .dim = true },
    .scrollbar_drag = .{ .fg = color(4) },
    .focus = .{ .fg = color(4), .bold = true },
    .selection = .{ .reverse = true },
    .selected = .{ .reverse = true },
    .match = .{ .bold = true },
    .search_match = .{ .fg = color(0), .bg = color(3) },
    .search_current = .{ .fg = color(0), .bg = color(6), .bold = true },
};

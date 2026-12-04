//! One agent's transcript and prompt box, and the state of its replay.

const Pane = @This();

const std = @import("std");
const protocol = @import("../protocol.zig");
const actions = @import("../ui/actions.zig");
const ui_status = @import("../ui/status.zig");
const editors = @import("editor.zig");
const transcripts = @import("transcript.zig");
const syntax = @import("syntax.zig");
const View = @import("view/root.zig").View;

/// The id of the agent. Empty until the TUI knows the session. Owned.
agent: []const u8 = "",
transcript: transcripts.Transcript,
editor: editors.Editor,
/// Prompts that wait to run, in queue order.
queued: std.ArrayList([]const u8) = .empty,
view: View,
/// The agent's status, as the core sent it last.
status: protocol.Status = .{},
/// The activity that shows. A short activity never shows, and one that
/// shows stays long enough to read.
activity: ui_status.ActivityDisplay = .{},
/// True when the summary row of the agent's running jobs shows each job.
jobs_expanded: bool = false,
/// The first line of the error that ended the agent's last run.
failure: ?[]u8 = null,
/// The actions of the core that the agent can run now, as the core sent
/// them last.
available: ?protocol.Message = null,
/// The actions of the core that show as hints. Owned.
hints: []const protocol.Available = &.{},
hints_timing: ui_status.Debounce = .{},
/// True between the start and the end of a replay, which draws no frames.
replaying: bool = false,
/// Cursor for the next earlier replay page, or null when history start is loaded.
replay_cursor: ?u64 = null,
/// Request id of an in-flight earlier replay page, or null when idle.
loading_replay_id: ?protocol.RequestId = null,
/// True while staging messages for a prepended replay page.
prepending: bool = false,
/// Existing transcript items saved while staging a prepended page.
prepend_tail: std.ArrayList(transcripts.Transcript.Item) = .empty,
/// Existing held asides saved while staging a prepended page.
prepend_held: std.ArrayList(transcripts.Transcript.Item) = .empty,

/// Allocates a pane with `gpa`. `deinit` frees it.
pub fn create(gpa: std.mem.Allocator, io: std.Io, languages: *syntax.Languages) std.mem.Allocator.Error!*Pane {
    const self = try gpa.create(Pane);
    self.* = .{
        .transcript = .init(gpa),
        .editor = .init(gpa),
        .view = .init(gpa, io),
    };
    self.transcript.languages = languages;
    return self;
}

pub fn destroy(self: *Pane, gpa: std.mem.Allocator) void {
    self.discardPrepend(gpa);
    if (self.agent.len > 0) gpa.free(self.agent);
    self.transcript.deinit();
    self.editor.deinit();
    for (self.queued.items) |prompt| gpa.free(prompt);
    self.queued.deinit(gpa);
    self.view.deinit();
    self.status.deinit(gpa);
    if (self.failure) |text| gpa.free(text);
    if (self.available) |message| message.deinit(gpa);
    actions.freeList(gpa, self.hints);
    gpa.destroy(self);
}

/// Prepends returned prompt text to the editor separated by blank lines,
/// skipping whitespace-only entries.
pub fn restore(self: *Pane, text: []const u8) !void {
    if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) {
        return;
    }
    if (std.mem.trim(u8, self.editor.slice(), &std.ascii.whitespace).len == 0) {
        self.editor.clear();
    } else {
        self.editor.cursor = 0;
        try self.editor.insert("\n\n");
        self.editor.cursor = 0;
    }
    try self.editor.insert(text);
    self.editor.cursor = self.editor.text.items.len;
}

/// Drops the items saved for a prepended replay page.
pub fn discardPrepend(self: *Pane, gpa: std.mem.Allocator) void {
    for (self.prepend_tail.items) |*item| item.deinit(gpa);
    self.prepend_tail.deinit(gpa);
    self.prepend_tail = .empty;
    for (self.prepend_held.items) |*item| item.deinit(gpa);
    self.prepend_held.deinit(gpa);
    self.prepend_held = .empty;
    self.prepending = false;
}

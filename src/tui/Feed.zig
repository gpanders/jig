//! One agent's transcript, queue and status, as its subscription brings
//! them. Every pane on the agent shows the same feed.

const Feed = @This();

const std = @import("std");
const protocol = @import("../protocol.zig");
const actions = @import("../ui/actions.zig");
const ui_status = @import("../ui/status.zig");
const images = @import("images.zig");
const transcripts = @import("transcript.zig");
const syntax = @import("syntax.zig");

/// The id of the agent. Empty for the feed that follows the session's root. Owned.
agent: []const u8 = "",
transcript: transcripts.Transcript,
/// The transcript's images that the terminal holds.
uploads: images.Uploads = .{},
/// Prompts that wait to run, in queue order.
queued: std.ArrayList(protocol.QueuedPrompt) = .empty,
/// The agent's status, as the core sent it last.
status: protocol.Status = .{},
/// The activity that shows. A short activity never shows, and one that
/// shows stays long enough to read.
activity: ui_status.ActivityDisplay = .{},
/// The first line of the error that ended the agent's last run.
failure: ?[]u8 = null,
/// The agent's usage, as the core sent it last.
usage: ?protocol.Message = null,
/// The actions of the core that the agent can run now, as the core sent
/// them last.
available: ?protocol.Message = null,
/// The actions of the core that show as hints. Owned.
hints: []const protocol.Available = &.{},
hints_timing: ui_status.Debounce = .{},
/// True between the start and the end of a replay, which draws no frames.
replaying: bool = false,
/// Whether the core ended the subscription when the agent ended.
ended: bool = false,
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

/// Allocates a feed with `gpa`. `destroy` frees it.
pub fn create(gpa: std.mem.Allocator, languages: *syntax.Languages) std.mem.Allocator.Error!*Feed {
    const self = try gpa.create(Feed);
    self.* = .{ .transcript = .init(gpa) };
    self.transcript.languages = languages;
    return self;
}

pub fn destroy(self: *Feed, gpa: std.mem.Allocator) void {
    self.discardPrepend(gpa);
    if (self.agent.len > 0) gpa.free(self.agent);
    self.transcript.deinit();
    self.uploads.deinit(gpa);
    for (self.queued.items) |prompt| freeQueued(gpa, prompt);
    self.queued.deinit(gpa);
    self.status.deinit(gpa);
    if (self.failure) |text| gpa.free(text);
    if (self.usage) |message| message.deinit(gpa);
    if (self.available) |message| message.deinit(gpa);
    actions.freeList(gpa, self.hints);
    gpa.destroy(self);
}

/// Drops the items saved for a prepended replay page.
pub fn discardPrepend(self: *Feed, gpa: std.mem.Allocator) void {
    for (self.prepend_tail.items) |*item| item.deinit(gpa);
    self.prepend_tail.deinit(gpa);
    self.prepend_tail = .empty;
    for (self.prepend_held.items) |*item| item.deinit(gpa);
    self.prepend_held.deinit(gpa);
    self.prepend_held = .empty;
    self.prepending = false;
}

pub fn freeQueued(gpa: std.mem.Allocator, prompt: protocol.QueuedPrompt) void {
    gpa.free(prompt.text);
    gpa.free(prompt.from);
}

//! One agent's transcript, queue and activity, as its subscription brings
//! them. Every pane on the agent shows the same feed.

const std = @import("std");

const owned = @import("../base/owned.zig");
const protocol = @import("../protocol/protocol.zig");
const ui_status = @import("../protocol/status.zig");
const syntax = @import("text/syntax.zig");
const transcripts = @import("transcript.zig");

const Feed = @This();

/// The JSON text of values that the core published, by name. Both are owned.
pub const Vars = std.array_hash_map.String([]const u8);

/// The id of the agent. Empty for the feed that follows the session's root. Owned.
agent: []const u8 = "",
/// Non-null when this feed displays a persistent session surface instead of an agent transcript. Owned.
surface: ?[]const u8 = null,
transcript: transcripts.Transcript,
/// Prompts that wait to run, in queue order.
queued: std.ArrayList(transcripts.Queued) = .empty,
/// The activity that shows. A short activity never shows, and one that
/// shows stays long enough to read.
activity: ui_status.ActivityDisplay = .{},
/// The first line of the error that ended the agent's last turn.
failure: ?[]u8 = null,
/// The agent's usage, as the core sent it last.
usage: ?protocol.Message = null,
/// Values published by the core for this agent.
vars: Vars = .empty,
/// The actions of the core that the agent can run now, as the core sent
/// them last.
available: ?protocol.Message = null,
/// The actions of the core that show as hints. Owned.
hints: []const protocol.Available = &.{},
hints_timing: ui_status.Debounce = .{},
/// True between the start and the end of a replay, which draws no frames.
replaying: bool = false,
/// How many items the transcript had when its size was last checked.
checked_items: usize = 0,
/// The request for a page of entries that are not loaded, or null when idle.
loading: ?Loading = null,
/// The request that finds the compactions in the gaps.
finding_compactions: ?protocol.RequestId = null,
/// Whether a search for compactions waits for room in the core's queue.
compactions_wanted: bool = false,
/// Tool call id waiting to open once earlier replay pages load it. Owned.
pending_open_call: ?[]u8 = null,
/// True when a turn ended while this feed was not shown in the active tab or the terminal was unfocused.
unseen: bool = false,

pub const Loading = struct {
    id: protocol.RequestId,
    range: transcripts.Transcript.EntryRange,

    /// The entries that `page` settles: those it holds, and requested ones
    /// next to them that do not exist.
    pub fn settled(self: Loading, page: protocol.ReplayPage) protocol.ReplayPage {
        const first = page.from orelse {
            return .{ .from = self.range.from orelse 0, .to = self.range.to, .last = page.last };
        };
        const last = page.to orelse first;
        return if (self.range.from) |from|
            .{ .from = @min(first, from), .to = last, .last = page.last }
        else
            .{ .from = first, .to = @max(last, self.range.to), .last = page.last };
    }
};

/// Whether entries that are not loaded can be requested.
pub fn hasGaps(self: *const Feed) bool {
    return self.transcript.lastGap() != null;
}

/// Allocates a feed with `gpa`. `destroy` frees it.
pub fn create(gpa: std.mem.Allocator, languages: *syntax.Languages) std.mem.Allocator.Error!*Feed {
    const self = try gpa.create(Feed);
    self.* = .{ .transcript = .init(gpa) };
    self.transcript.languages = languages;
    return self;
}

pub fn setPendingOpenCall(self: *Feed, gpa: std.mem.Allocator, call_id: []const u8) std.mem.Allocator.Error!void {
    const copy = try gpa.dupe(u8, call_id);
    self.clearPendingOpenCall(gpa);
    self.pending_open_call = copy;
}

pub fn clearPendingOpenCall(self: *Feed, gpa: std.mem.Allocator) void {
    if (self.pending_open_call) |call_id| {
        gpa.free(call_id);
        self.pending_open_call = null;
    }
}

pub fn destroy(self: *Feed, gpa: std.mem.Allocator) void {
    if (self.agent.len > 0) gpa.free(self.agent);
    if (self.surface) |sid| gpa.free(sid);
    self.clearPendingOpenCall(gpa);
    self.transcript.deinit();
    for (self.queued.items) |prompt| freeQueued(gpa, prompt);
    self.queued.deinit(gpa);
    if (self.failure) |text| gpa.free(text);
    if (self.usage) |message| message.deinit(gpa);
    clearVars(gpa, &self.vars);
    self.vars.deinit(gpa);
    if (self.available) |message| message.deinit(gpa);
    owned.deinit(gpa, self.hints);
    gpa.destroy(self);
}

pub fn clearVars(gpa: std.mem.Allocator, vars: *Vars) void {
    for (vars.keys(), vars.values()) |name, text| {
        gpa.free(name);
        gpa.free(text);
    }
    vars.clearRetainingCapacity();
}

/// Removes the message `ref` from the queue and returns it.
pub fn takeQueued(self: *Feed, ref: u32) ?transcripts.Queued {
    for (self.queued.items, 0..) |entry, index| {
        if (entry.ref == ref) return self.queued.orderedRemove(index);
    }
    return null;
}

pub fn freeQueued(gpa: std.mem.Allocator, item: transcripts.Queued) void {
    if (item.pictures.len > 0) gpa.free(item.pictures);
    owned.deinit(gpa, item.message);
}

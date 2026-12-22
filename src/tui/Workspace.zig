//! Tabs, panes, feeds, saved session layouts, and layout placement for the TUI.

const Workspace = @This();

const std = @import("std");
const testing = std.testing;
const vaxis = @import("vaxis");
const protocol = @import("../protocol/protocol.zig");
const tripwire = @import("../base/tripwire.zig");
const Feed = @import("Feed.zig");
const Pane = @import("Pane.zig");
const layout = @import("layout.zig");
const syntax = @import("text/syntax.zig");
const transcripts = @import("transcript.zig");
const tui_options = @import("options.zig");

/// The feeds of the agents that the panes show.
feeds: std.ArrayList(*Feed) = .empty,
/// The panes, in the order they opened.
panes: std.ArrayList(*Pane) = .empty,
/// The pane with the focus, in the current tab.
pane: *Pane = undefined,
tabs: std.ArrayList(Tab) = .empty,
/// The index of the tab that shows.
tab: u16 = 0,
/// The tabs of the sessions that showed before, oldest first.
saved: std.ArrayList(Saved) = .empty,
/// Connected vaxis instance used to reserve kitty graphics image IDs.
vx: ?*vaxis.Vaxis = null,
/// True when OSC 66 scaled text expands the tab bar to 2 rows.
scaled_text: bool = false,

pub const saved_max = 8;
pub const min_pane_width = 20;
/// A bar, four transcript rows and a prompt box of one line.
pub const min_pane_height = 1 + 4 + 3;

/// Where `tui.open_pane` puts the pane it opens.
pub const Split = enum { vertical, horizontal, tab };

/// Direction or cycle target when moving focus between panes.
pub const FocusTarget = enum { left, right, up, down, next };

/// Panes that show together, with their split layout.
pub const Tab = struct {
    layout: layout.Tree(*Pane),
    /// The pane with the focus while the tab shows.
    pane: *Pane,
    /// Whether the focused pane shows alone.
    zoomed: bool = false,
};

/// The tabs of a session that does not show.
pub const Saved = struct {
    session: []const u8,
    feeds: std.ArrayList(*Feed),
    panes: std.ArrayList(*Pane),
    tabs: std.ArrayList(Tab),
    tab: u16,

    pub fn deinit(self: *Saved, gpa: std.mem.Allocator) void {
        for (self.tabs.items) |*tab| tab.layout.deinit(gpa);
        self.tabs.deinit(gpa);
        for (self.panes.items) |pane| pane.destroy(gpa);
        self.panes.deinit(gpa);
        for (self.feeds.items) |feed| feed.destroy(gpa);
        self.feeds.deinit(gpa);
        gpa.free(self.session);
        self.* = undefined;
    }
};

/// Display and transcript defaults applied to newly created feeds and panes.
pub const Defaults = struct {
    languages: *syntax.Languages,
    look: tui_options.Look,
    thinking: transcripts.ThinkingDisplay,
    tools: transcripts.ToolsDisplay,
    tool_group_min: u16 = transcripts.default_tool_group_min,
    timestamps: bool,
};

/// Result of opening a pane in the workspace.
pub const OpenedPane = struct {
    pane: *Pane,
    /// New feed that the caller should subscribe to, or null when shared.
    subscribe: ?*Feed,
};

/// Result of switching a pane to another agent.
pub const ShowAgentResult = struct {
    /// New feed that the caller should subscribe to, or null when shared.
    subscribe: ?*Feed,
    /// Previous feed left with no remaining panes, or null when still shown.
    orphan: ?*Feed,
};

/// Result of detaching a pane from the current tab.
pub const ClosedPane = union(enum) {
    /// Only one pane remains in the workspace. Nothing changed.
    keep,
    /// The pane was the last in its tab. Caller should close the tab.
    close_tab,
    /// The pane was removed from the tab layout. Caller should focus then release it.
    removed: struct {
        next_focus: ?*Pane,
    },
};

/// Result of detaching a pane from whichever tab holds it.
pub const ClosedAnyPane = union(enum) {
    keep,
    removed: struct {
        next_focus: ?*Pane,
    },
};

/// Panes detached by closing a tab.
pub const ClosedTab = struct {
    /// Panes that belonged to the closed tab. Caller frees the slice and releases each pane.
    panes: []*Pane,
    /// Tab index to focus next when the closed tab was active, or null when another tab stayed active.
    next_tab: ?u16,
};

pub const place_tw = tripwire.Module(enum {
    fits,
}, error{OutOfMemory});

/// Creates the initial root feed, pane, and tab.
pub fn initRoot(self: *Workspace, gpa: std.mem.Allocator, io: std.Io, languages: *syntax.Languages) !void {
    const feed = try Feed.create(gpa, languages);
    feed.transcript.images.ids.vx = self.vx;
    self.feeds.append(gpa, feed) catch |err| {
        feed.destroy(gpa);
        return err;
    };
    const pane = try Pane.create(gpa, io, feed);
    self.panes.append(gpa, pane) catch |err| {
        pane.destroy(gpa);
        return err;
    };
    self.pane = pane;
    var tree: layout.Tree(*Pane) = try .init(gpa, pane);
    errdefer tree.deinit(gpa);
    try self.tabs.append(gpa, .{ .layout = tree, .pane = pane });
}

pub fn deinit(self: *Workspace, gpa: std.mem.Allocator) void {
    for (self.tabs.items) |*tab| tab.layout.deinit(gpa);
    self.tabs.deinit(gpa);
    for (self.panes.items) |pane| pane.destroy(gpa);
    self.panes.deinit(gpa);
    for (self.feeds.items) |feed| feed.destroy(gpa);
    self.feeds.deinit(gpa);
    for (self.saved.items) |*saved| saved.deinit(gpa);
    self.saved.deinit(gpa);
    self.* = undefined;
}

pub fn currentTab(self: *const Workspace) *Tab {
    return &self.tabs.items[self.tab];
}

/// The id of the agent of `feed`. A feed without an agent follows the root.
pub fn agentOf(feed: *const Feed, root_id: []const u8) []const u8 {
    return if (feed.agent.len > 0) feed.agent else root_id;
}

/// The feed of the agent with id `agent`, if a pane shows it.
pub fn feedOf(self: *const Workspace, agent: []const u8, root_id: []const u8) ?*Feed {
    const id = protocol.bareId(agent);
    for (self.feeds.items) |feed| {
        if (feed.surface != null) continue;
        if (std.mem.eql(u8, agentOf(feed, root_id), id)) return feed;
    }
    return null;
}

/// The feed displaying persistent surface `surface_id`, if any pane shows it.
pub fn surfaceFeed(self: *const Workspace, surface_id: []const u8) ?*Feed {
    for (self.feeds.items) |feed| {
        if (feed.surface) |sid| if (std.mem.eql(u8, sid, surface_id)) return feed;
    }
    return null;
}

/// The first pane showing persistent surface `surface_id`, if any.
pub fn firstPaneOnSurface(self: *const Workspace, surface_id: []const u8) ?*Pane {
    for (self.panes.items) |pane| {
        if (pane.feed.surface) |sid| if (std.mem.eql(u8, sid, surface_id)) return pane;
    }
    return null;
}

/// An existing surface pane in the current tab, if any.
pub fn currentTabSurfacePane(self: *const Workspace) ?*Pane {
    const tab = self.currentTab();
    for (self.panes.items) |pane| {
        if (pane.feed.surface != null and tab.layout.contains(pane)) return pane;
    }
    return null;
}

/// The first pane that shows `feed`.
pub fn firstPaneOn(self: *const Workspace, feed: *const Feed) ?*Pane {
    for (self.panes.items) |pane| if (pane.feed == feed) return pane;
    return null;
}

/// The pane that a prompt for `feed` goes back to: the focused pane if it
/// shows `feed`, or else the first pane that does.
pub fn promptPane(self: *const Workspace, feed: *const Feed) *Pane {
    if (self.pane.feed == feed) return self.pane;
    return self.firstPaneOn(feed).?;
}

/// Whether `pane` is visible in the current tab.
pub fn shows(self: *const Workspace, pane: *Pane) bool {
    const tab = self.currentTab();
    return if (tab.zoomed) pane == self.pane else tab.layout.contains(pane);
}

pub fn noteOutput(self: *Workspace, feed: *const Feed) void {
    for (self.panes.items) |pane| {
        if (pane.feed == feed) pane.view.noteOutput();
    }
}

pub fn toBottom(self: *Workspace, feed: *const Feed) void {
    for (self.panes.items) |pane| {
        if (pane.feed == feed) pane.view.toBottom();
    }
}

pub fn dropFrames(self: *Workspace, feed: *const Feed) void {
    for (self.panes.items) |pane| {
        if (pane.feed == feed) pane.view.last = null;
    }
}

pub fn clearMemos(self: *Workspace) void {
    for (self.panes.items) |pane| pane.view.clearMemo();
    for (self.saved.items) |saved| {
        for (saved.panes.items) |pane| pane.view.clearMemo();
    }
}

pub fn setLook(self: *Workspace, look: tui_options.Look) void {
    for (self.panes.items) |pane| pane.view.setLook(look);
    for (self.saved.items) |saved| {
        for (saved.panes.items) |pane| pane.view.setLook(look);
    }
}

pub fn setThinking(self: *Workspace, thinking: transcripts.ThinkingDisplay) void {
    for (self.feeds.items) |feed| feed.transcript.setThinking(thinking);
    for (self.saved.items) |saved| {
        for (saved.feeds.items) |feed| feed.transcript.setThinking(thinking);
    }
}

pub fn setTools(self: *Workspace, tools: transcripts.ToolsDisplay) void {
    for (self.feeds.items) |feed| feed.transcript.setTools(tools);
    for (self.saved.items) |saved| {
        for (saved.feeds.items) |feed| feed.transcript.setTools(tools);
    }
}

pub fn setToolGroupMin(self: *Workspace, min: u16) void {
    for (self.feeds.items) |feed| feed.transcript.setToolGroupMin(min);
    for (self.saved.items) |saved| {
        for (saved.feeds.items) |feed| feed.transcript.setToolGroupMin(min);
    }
}

pub fn setTimestamps(self: *Workspace, timestamps: bool) void {
    for (self.panes.items) |pane| pane.view.timestamps = timestamps;
    for (self.saved.items) |saved| {
        for (saved.panes.items) |pane| pane.view.timestamps = timestamps;
    }
}

pub fn setLanguages(self: *Workspace, languages: *syntax.Languages) void {
    for (self.feeds.items) |feed| feed.transcript.languages = languages;
    for (self.saved.items) |saved| {
        for (saved.feeds.items) |feed| feed.transcript.languages = languages;
    }
}

pub fn setVaxis(self: *Workspace, vx: ?*vaxis.Vaxis) void {
    self.vx = vx;
    for (self.feeds.items) |feed| feed.transcript.images.ids.vx = vx;
    for (self.saved.items) |saved| {
        for (saved.feeds.items) |feed| feed.transcript.images.ids.vx = vx;
    }
}

/// Default rows reserved at the top of the screen for the tab bar without scaled text.
pub const tab_bar_rows: u16 = 1;

/// Rows reserved at the top of the screen for the tab bar when 2+ tabs exist.
pub fn tabBarRows(self: *const Workspace) u16 {
    return if (self.scaled_text) 2 else tab_bar_rows;
}

/// The part of `screen_area` that the panes of a tab share, reserving top rows
/// for the tab bar when more than one tab exists.
pub fn paneArea(self: *const Workspace, screen_area: layout.Rect) layout.Rect {
    var area = screen_area;
    if (self.tabs.items.len > 1) {
        const rows = self.tabBarRows();
        area.y += rows;
        area.height -|= rows;
    }
    return area;
}

/// Whether every pane of every tab has room, on a screen of known size.
pub fn fits(
    self: *const Workspace,
    gpa: std.mem.Allocator,
    screen_area: layout.Rect,
    width: u16,
    height: u16,
) !bool {
    if (width == 0 or height == 0) return true;
    const area = self.paneArea(screen_area);
    for (self.tabs.items) |tab| {
        const placed = try tab.layout.place(gpa, area);
        defer gpa.free(placed);
        for (placed) |entry| {
            if (entry.rect.width < min_pane_width or entry.rect.height < min_pane_height) return false;
        }
    }
    return true;
}

/// Where each pane of the current tab shows within `screen_area`, in layout
/// order. With a zoom, only the focused pane shows.
pub fn placement(
    self: *const Workspace,
    gpa: std.mem.Allocator,
    screen_area: layout.Rect,
) ![]layout.Tree(*Pane).Placed {
    const area = self.paneArea(screen_area);
    const tab = self.currentTab();
    if (tab.zoomed) {
        const one = try gpa.alloc(layout.Tree(*Pane).Placed, 1);
        one[0] = .{ .leaf = self.pane, .rect = area };
        return one;
    }
    return tab.layout.place(gpa, area);
}

/// The divider under `(col, row)` within `screen_area`, or null when zoomed
/// or outside all split boundaries.
pub fn dividerAt(
    self: *const Workspace,
    screen_area: layout.Rect,
    col: i32,
    row: i32,
) ?layout.Tree(*Pane).Divider {
    const tab = self.currentTab();
    if (tab.zoomed or tab.layout.count() < 2 or col < 0 or row < 0) return null;
    const area = self.paneArea(screen_area);
    return tab.layout.dividerAt(area, @intCast(col), @intCast(row), min_pane_width, min_pane_height);
}

/// Writes vertical split divider rects of the current tab within `screen_area`
/// into `out` and returns the filled slice.
pub fn verticalDividers(
    self: *const Workspace,
    screen_area: layout.Rect,
    out: []layout.Rect,
) []layout.Rect {
    const tab = self.currentTab();
    if (tab.zoomed or tab.layout.count() < 2) return out[0..0];
    return tab.layout.verticalDividers(self.paneArea(screen_area), out);
}

/// The pane under `(col, row)` while several panes show.
pub fn paneAt(
    self: *const Workspace,
    gpa: std.mem.Allocator,
    screen_area: layout.Rect,
    col: i32,
    row: i32,
) !?*Pane {
    if (self.currentTab().layout.count() < 2 or row < 0 or col < 0) return null;
    const placed = try self.placement(gpa, screen_area);
    defer gpa.free(placed);
    for (placed) |entry| {
        if (entry.rect.contains(@intCast(col), @intCast(row))) return entry.leaf;
    }
    return null;
}

/// Finds the pane in `to` direction from the focused pane, or the next pane in
/// layout order. Clears zoom when a target exists.
pub fn neighborPane(
    self: *Workspace,
    gpa: std.mem.Allocator,
    screen_area: layout.Rect,
    to: FocusTarget,
) !?*Pane {
    const tab = self.currentTab();
    const placed = try tab.layout.place(gpa, self.paneArea(screen_area));
    defer gpa.free(placed);
    const from = for (placed, 0..) |entry, index| {
        if (entry.leaf == self.pane) break index;
    } else return null;
    const target = switch (to) {
        .next => (from + 1) % placed.len,
        inline else => |tag| target: {
            const rects = try gpa.alloc(layout.Rect, placed.len);
            defer gpa.free(rects);
            for (placed, rects) |entry, *rect| rect.* = entry.rect;
            break :target layout.neighbor(rects, from, @field(layout.Direction, @tagName(tag))) orelse return null;
        },
    };
    tab.zoomed = false;
    return placed[target].leaf;
}

pub fn addFeed(
    self: *Workspace,
    gpa: std.mem.Allocator,
    agent: []const u8,
    root_id: []const u8,
    defaults: Defaults,
) !*Feed {
    const bare = protocol.bareId(agent);
    const stored = if (std.mem.eql(u8, bare, root_id)) "" else bare;
    const feed = try Feed.create(gpa, defaults.languages);
    errdefer feed.destroy(gpa);
    if (stored.len > 0) feed.agent = try gpa.dupe(u8, stored);
    feed.transcript.images.ids.vx = self.vx;
    feed.transcript.setThinking(defaults.thinking);
    feed.transcript.setTools(defaults.tools);
    feed.transcript.setToolGroupMin(defaults.tool_group_min);
    feed.activity.timing = .{ .delay_ms = self.pane.feed.activity.timing.delay_ms };
    feed.hints_timing = .{ .delay_ms = self.pane.feed.hints_timing.delay_ms };
    try self.feeds.append(gpa, feed);
    return feed;
}

pub fn dropFeed(self: *Workspace, gpa: std.mem.Allocator, feed: *Feed) void {
    const index = std.mem.findScalar(*Feed, self.feeds.items, feed).?;
    _ = self.feeds.orderedRemove(index);
    feed.destroy(gpa);
}

/// Switches `pane` to show `agent`. Returns null when `pane` already shows
/// `agent`. Caller handles unsubscribing/dropping `orphan` and subscribing to `subscribe`.
pub fn showAgent(
    self: *Workspace,
    gpa: std.mem.Allocator,
    pane: *Pane,
    agent: []const u8,
    root_id: []const u8,
    defaults: Defaults,
) !?ShowAgentResult {
    const shared = self.feedOf(agent, root_id);
    if (shared == pane.feed) return null;
    const next_feed = shared orelse try self.addFeed(gpa, agent, root_id, defaults);
    const old_feed = pane.feed;
    pane.feed = next_feed;
    pane.jobs_expanded = false;
    pane.view.unselect();
    pane.view.clearFocus();
    pane.view.toBottom();
    pane.view.last = null;
    return .{
        .subscribe = if (shared == null) next_feed else null,
        .orphan = if (self.firstPaneOn(old_feed) == null) old_feed else null,
    };
}

/// Opens a new pane on `agent` placed by `split`. Returns null, with the
/// layout and feeds unchanged, when it leaves a pane too small.
pub fn openPane(
    self: *Workspace,
    gpa: std.mem.Allocator,
    io: std.Io,
    agent: []const u8,
    root_id: []const u8,
    split: Split,
    defaults: Defaults,
    screen_area: layout.Rect,
    width: u16,
    height: u16,
) !?OpenedPane {
    try self.panes.ensureUnusedCapacity(gpa, 1);
    try self.tabs.ensureUnusedCapacity(gpa, 1);
    const shared = self.feedOf(agent, root_id);
    const feed = shared orelse try self.addFeed(gpa, agent, root_id, defaults);
    const placed = self.placePane(gpa, io, feed, split, defaults, screen_area, width, height) catch |err| {
        if (shared == null) self.dropFeed(gpa, feed);
        return err;
    };
    const pane = placed orelse {
        if (shared == null) self.dropFeed(gpa, feed);
        return null;
    };
    self.panes.appendAssumeCapacity(pane);
    if (split == .tab) self.tab += 1 else self.currentTab().zoomed = false;
    return .{
        .pane = pane,
        .subscribe = if (shared == null) feed else null,
    };
}

/// Switches `pane` to display persistent surface `surface_id`.
/// Returns an orphan feed if no pane still uses the old feed.
pub fn switchPaneSurface(
    self: *Workspace,
    gpa: std.mem.Allocator,
    pane: *Pane,
    surface_id: []const u8,
    defaults: Defaults,
) !?*Feed {
    const shared = self.surfaceFeed(surface_id);
    if (shared == pane.feed) return null;
    const next_feed = shared orelse try self.addSurfaceFeed(gpa, surface_id, defaults);
    const old_feed = pane.feed;
    pane.feed = next_feed;
    pane.jobs_expanded = false;
    pane.view.unselect();
    pane.view.clearFocus();
    pane.view.bars.scroll_view.scroll = .{};
    pane.view.follow = false;
    pane.view.last = null;
    return if (self.firstPaneOn(old_feed) == null) old_feed else null;
}

/// Opens a new pane displaying persistent surface `surface_id` placed by `split`.
/// Returns null, leaving the layout unchanged, when it would make a pane too small.
pub fn openSurfacePane(
    self: *Workspace,
    gpa: std.mem.Allocator,
    io: std.Io,
    surface_id: []const u8,
    split: Split,
    defaults: Defaults,
    screen_area: layout.Rect,
    width: u16,
    height: u16,
) !?*Pane {
    try self.panes.ensureUnusedCapacity(gpa, 1);
    try self.tabs.ensureUnusedCapacity(gpa, 1);
    const shared = self.surfaceFeed(surface_id);
    const feed = shared orelse try self.addSurfaceFeed(gpa, surface_id, defaults);
    const placed = self.placePane(gpa, io, feed, split, defaults, screen_area, width, height) catch |err| {
        if (shared == null) self.dropFeed(gpa, feed);
        return err;
    };
    const pane = placed orelse {
        if (shared == null) self.dropFeed(gpa, feed);
        return null;
    };
    pane.view.bars.scroll_view.scroll = .{};
    pane.view.follow = false;
    self.panes.appendAssumeCapacity(pane);
    if (split == .tab) self.tab += 1 else self.currentTab().zoomed = false;
    return pane;
}

fn addSurfaceFeed(
    self: *Workspace,
    gpa: std.mem.Allocator,
    surface_id: []const u8,
    defaults: Defaults,
) std.mem.Allocator.Error!*Feed {
    const feed = try Feed.create(gpa, defaults.languages);
    errdefer feed.destroy(gpa);
    feed.surface = try gpa.dupe(u8, surface_id);
    feed.transcript.images.ids.vx = self.vx;
    feed.transcript.setThinking(defaults.thinking);
    feed.transcript.setTools(defaults.tools);
    feed.transcript.setToolGroupMin(defaults.tool_group_min);
    try self.feeds.append(gpa, feed);
    return feed;
}

fn placePane(
    self: *Workspace,
    gpa: std.mem.Allocator,
    io: std.Io,
    feed: *Feed,
    split: Split,
    defaults: Defaults,
    screen_area: layout.Rect,
    width: u16,
    height: u16,
) !?*Pane {
    const pane = try Pane.create(gpa, io, feed);
    errdefer pane.destroy(gpa);
    pane.view.setLook(defaults.look);
    pane.view.timestamps = defaults.timestamps;
    if (self.firstPaneOn(feed)) |other| pane.view.follow = other.view.follow;
    switch (split) {
        .tab => self.tabs.insertAssumeCapacity(self.tab + 1, .{
            .layout = try .init(gpa, pane),
            .pane = pane,
        }),
        .vertical => try self.currentTab().layout.split(gpa, self.pane, pane, .vertical),
        .horizontal => try self.currentTab().layout.split(gpa, self.pane, pane, .horizontal),
    }
    errdefer self.unplacePane(gpa, pane, split);
    try place_tw.check(.fits);
    if (try self.fits(gpa, screen_area, width, height)) return pane;
    self.unplacePane(gpa, pane, split);
    pane.destroy(gpa);
    return null;
}

fn unplacePane(self: *Workspace, gpa: std.mem.Allocator, pane: *Pane, split: Split) void {
    switch (split) {
        .tab => {
            var removed = self.tabs.orderedRemove(self.tab + 1);
            removed.layout.deinit(gpa);
        },
        .vertical, .horizontal => self.currentTab().layout.remove(gpa, pane),
    }
}

/// Removes `pane` from the current tab's layout, returning the next pane to
/// focus if `pane` had focus. Caller must focus the returned pane and call `releasePane`.
pub fn closePane(self: *Workspace, gpa: std.mem.Allocator, pane: *Pane) !ClosedPane {
    if (self.panes.items.len == 1) return .keep;
    const tab = self.currentTab();
    if (tab.layout.count() == 1) return .close_tab;
    const order = try tab.layout.leaves(gpa);
    defer gpa.free(order);
    const at = std.mem.findScalar(*Pane, order, pane).?;
    tab.layout.remove(gpa, pane);
    if (tab.layout.count() == 1) tab.zoomed = false;
    const next_focus: ?*Pane = if (self.pane == pane) order[if (at > 0) at - 1 else 1] else null;
    return .{ .removed = .{ .next_focus = next_focus } };
}

/// Removes `pane` from whichever tab holds it, closing that tab if `pane` was
/// its only pane. Returns `.keep` when `pane` is the only pane in the workspace.
pub fn closeAnyPane(self: *Workspace, gpa: std.mem.Allocator, pane: *Pane) !ClosedAnyPane {
    if (self.panes.items.len == 1) return .keep;
    const tab_idx = for (self.tabs.items, 0..) |tab, i| {
        if (tab.layout.contains(pane)) break i;
    } else return .keep;
    const tab = &self.tabs.items[tab_idx];
    if (tab.layout.count() == 1) {
        var closed = self.tabs.orderedRemove(tab_idx);
        closed.layout.deinit(gpa);
        if (tab_idx < self.tab) {
            self.tab -= 1;
            return .{ .removed = .{ .next_focus = null } };
        }
        if (tab_idx == self.tab) {
            self.tab = self.tab -| 1;
            if (self.tab >= self.tabs.items.len) self.tab = @intCast(self.tabs.items.len - 1);
            return .{ .removed = .{ .next_focus = self.currentTab().pane } };
        }
        return .{ .removed = .{ .next_focus = null } };
    }
    const order = try tab.layout.leaves(gpa);
    defer gpa.free(order);
    const at = std.mem.findScalar(*Pane, order, pane).?;
    const fallback = order[if (at > 0) at - 1 else 1];
    tab.layout.remove(gpa, pane);
    if (tab.layout.count() == 1) tab.zoomed = false;
    if (tab.pane == pane) tab.pane = fallback;
    const next_focus: ?*Pane = if (self.pane == pane) fallback else null;
    return .{ .removed = .{ .next_focus = next_focus } };
}

/// Detaches the current tab and returns its panes and the next tab index, or
/// null when only one tab remains.
pub fn closeTab(self: *Workspace, gpa: std.mem.Allocator) !?ClosedTab {
    return self.closeTabAt(gpa, self.tab);
}

/// Detaches tab `index` and returns its panes and optional next active tab, or
/// null when only one tab remains or `index` is out of range.
pub fn closeTabAt(self: *Workspace, gpa: std.mem.Allocator, index: u16) !?ClosedTab {
    if (self.tabs.items.len <= 1 or index >= self.tabs.items.len) return null;
    const panes = try self.tabs.items[index].layout.leaves(gpa);
    var closed = self.tabs.orderedRemove(index);
    closed.layout.deinit(gpa);
    if (index < self.tab) {
        self.tab -= 1;
        return .{ .panes = panes, .next_tab = null };
    }
    if (index == self.tab) {
        const next: u16 = @min(self.tab -| 1, @as(u16, @intCast(self.tabs.items.len - 1)));
        return .{ .panes = panes, .next_tab = next };
    }
    return .{ .panes = panes, .next_tab = null };
}

/// Moves tab at `from` to `to`, keeping the active tab index pointing to the
/// same tab. Returns whether the order changed.
pub fn moveTab(self: *Workspace, from: u16, to: u16) bool {
    const count = self.tabs.items.len;
    if (from == to or from >= count or to >= count) return false;
    const moved = self.tabs.orderedRemove(from);
    self.tabs.insertAssumeCapacity(to, moved);
    if (self.tab == from) {
        self.tab = to;
    } else if (from < self.tab and to >= self.tab) {
        self.tab -= 1;
    } else if (from > self.tab and to <= self.tab) {
        self.tab += 1;
    }
    return true;
}

/// Frees `pane`, which no tab holds, and returns its feed if no other pane
/// references it anymore.
pub fn releasePane(self: *Workspace, gpa: std.mem.Allocator, pane: *Pane) ?*Feed {
    const index = std.mem.findScalar(*Pane, self.panes.items, pane).?;
    _ = self.panes.orderedRemove(index);
    const feed = pane.feed;
    pane.destroy(gpa);
    return if (self.firstPaneOn(feed) == null) feed else null;
}

/// Sets the focused pane of the current tab.
pub fn focusPane(self: *Workspace, pane: *Pane) void {
    self.pane = pane;
    self.currentTab().pane = pane;
}

/// Switches to tab `index` and returns its focused pane.
pub fn showTab(self: *Workspace, index: u16) *Pane {
    std.debug.assert(index < self.tabs.items.len);
    self.tab = index;
    self.pane = self.currentTab().pane;
    return self.pane;
}

/// Keeps the tabs of `previous` and restores the tabs `current` had when it
/// last showed, or one pane on its root. Returns the tab index to show, or
/// null when the session id did not change.
pub fn showSession(
    self: *Workspace,
    gpa: std.mem.Allocator,
    io: std.Io,
    previous: []const u8,
    current: []const u8,
    defaults: Defaults,
) !?u16 {
    if (std.mem.eql(u8, previous, current)) return null;
    try self.saved.ensureUnusedCapacity(gpa, 1);
    const kept = try gpa.dupe(u8, previous);
    const shown: Saved = shown: {
        errdefer gpa.free(kept);
        break :shown for (self.saved.items, 0..) |saved, index| {
            if (std.mem.eql(u8, saved.session, current)) break self.saved.orderedRemove(index);
        } else try self.rootLayout(gpa, io, defaults);
    };
    gpa.free(shown.session);
    if (self.saved.items.len == saved_max) {
        var oldest = self.saved.orderedRemove(0);
        oldest.deinit(gpa);
    }
    self.saved.appendAssumeCapacity(.{
        .session = kept,
        .feeds = self.feeds,
        .panes = self.panes,
        .tabs = self.tabs,
        .tab = self.tab,
    });
    self.feeds = shown.feeds;
    self.panes = shown.panes;
    self.tabs = shown.tabs;
    self.tab = shown.tab;
    self.pane = self.tabs.items[shown.tab].pane;
    return shown.tab;
}

/// One tab with one pane on the root agent.
fn rootLayout(self: *Workspace, gpa: std.mem.Allocator, io: std.Io, defaults: Defaults) !Saved {
    var shown: Saved = .{ .session = "", .feeds = .empty, .panes = .empty, .tabs = .empty, .tab = 0 };
    errdefer shown.deinit(gpa);
    shown.session = try gpa.dupe(u8, "");
    try shown.feeds.ensureTotalCapacity(gpa, 1);
    try shown.panes.ensureTotalCapacity(gpa, 1);
    try shown.tabs.ensureTotalCapacity(gpa, 1);
    const feed = try Feed.create(gpa, defaults.languages);
    shown.feeds.appendAssumeCapacity(feed);
    feed.transcript.images.ids.vx = self.vx;
    feed.transcript.setThinking(defaults.thinking);
    feed.transcript.setTools(defaults.tools);
    feed.transcript.setToolGroupMin(defaults.tool_group_min);
    feed.activity.timing = self.pane.feed.activity.timing;
    feed.hints_timing = self.pane.feed.hints_timing;
    const pane = try Pane.create(gpa, io, feed);
    pane.view.setLook(defaults.look);
    pane.view.timestamps = defaults.timestamps;
    shown.panes.appendAssumeCapacity(pane);
    shown.tabs.appendAssumeCapacity(.{ .layout = try .init(gpa, pane), .pane = pane });
    return shown;
}

/// The index of the tab that a `focus_tab` target names: "next",
/// "previous" or a tab number from 1. Null for anything else.
pub fn tabIndex(to: std.json.Value, at: u16, count: usize) ?u16 {
    const len: u16 = @intCast(count);
    return switch (to) {
        .string => |name| if (std.mem.eql(u8, name, "next"))
            (at + 1) % len
        else if (std.mem.eql(u8, name, "previous"))
            (at + len - 1) % len
        else
            null,
        .integer => |number| if (number >= 1 and number <= std.math.maxInt(u16)) @intCast(number - 1) else null,
        else => null,
    };
}

test "Workspace opens, shares feeds, switches sessions, and avoids image base collisions" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{});
    defer languages.deinit();

    var ws: Workspace = .{};
    try ws.initRoot(testing.allocator, testing.io, &languages);
    defer ws.deinit(testing.allocator);

    const defaults: Defaults = .{
        .languages = &languages,
        .look = .default,
        .thinking = .collapsed,
        .tools = .coalesced,
        .timestamps = false,
    };
    const area: layout.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 40 };

    const first = (try ws.openPane(testing.allocator, testing.io, "s/1", "s", .vertical, defaults, area, 100, 40)).?;
    try testing.expect(first.subscribe != null);
    ws.focusPane(first.pane);
    try testing.expectEqual(@as(usize, 2), ws.panes.items.len);
    try testing.expectEqual(@as(usize, 2), ws.feeds.items.len);

    const second = (try ws.openPane(testing.allocator, testing.io, "s/1", "s", .tab, defaults, area, 100, 40)).?;
    try testing.expect(second.subscribe == null);
    try testing.expectEqual(first.pane.feed, second.pane.feed);
    try testing.expectEqual(@as(usize, 2), ws.tabs.items.len);

    const next_tab = (try ws.showSession(testing.allocator, testing.io, "s", "s2", defaults)).?;
    try testing.expectEqual(@as(u16, 0), next_tab);
    try testing.expectEqual(@as(usize, 1), ws.saved.items.len);
    try testing.expectEqual(@as(usize, 1), ws.panes.items.len);

    const restored_tab = (try ws.showSession(testing.allocator, testing.io, "s2", "s", defaults)).?;
    try testing.expectEqual(@as(u16, 1), restored_tab);
    try testing.expectEqual(@as(usize, 2), ws.tabs.items.len);
    try testing.expectEqual(@as(usize, 3), ws.panes.items.len);
}

test "Workspace place_tw error leaves panes, feeds, and tabs unchanged" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{});
    defer languages.deinit();

    var ws: Workspace = .{};
    try ws.initRoot(testing.allocator, testing.io, &languages);
    defer ws.deinit(testing.allocator);

    const defaults: Defaults = .{
        .languages = &languages,
        .look = .default,
        .thinking = .collapsed,
        .tools = .coalesced,
        .timestamps = false,
    };
    const area: layout.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 40 };

    for ([_]Split{ .vertical, .tab }) |split| {
        defer place_tw.reset();
        place_tw.errorAlways(.fits, error.OutOfMemory);
        try testing.expectError(
            error.OutOfMemory,
            ws.openPane(testing.allocator, testing.io, "s/1", "s", split, defaults, area, 100, 40),
        );
        try place_tw.end(.reset);
        try testing.expectEqual(@as(usize, 1), ws.panes.items.len);
        try testing.expectEqual(@as(usize, 1), ws.feeds.items.len);
        try testing.expectEqual(@as(usize, 1), ws.tabs.items.len);
        try testing.expectEqual(@as(u16, 1), ws.currentTab().layout.count());
    }
}

test "Workspace moveTab and closeTabAt keep active tab tracking consistent" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{});
    defer languages.deinit();

    var ws: Workspace = .{};
    try ws.initRoot(testing.allocator, testing.io, &languages);
    defer ws.deinit(testing.allocator);

    const defaults: Defaults = .{
        .languages = &languages,
        .look = .default,
        .thinking = .collapsed,
        .tools = .coalesced,
        .timestamps = false,
    };
    const area: layout.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 40 };

    const t1 = (try ws.openPane(testing.allocator, testing.io, "s/1", "s", .tab, defaults, area, 100, 40)).?;
    ws.focusPane(t1.pane);
    const t2 = (try ws.openPane(testing.allocator, testing.io, "s/2", "s", .tab, defaults, area, 100, 40)).?;
    ws.focusPane(t2.pane);
    try testing.expectEqual(@as(usize, 3), ws.tabs.items.len);
    try testing.expectEqual(@as(u16, 2), ws.tab);

    try testing.expect(ws.moveTab(2, 0));
    try testing.expectEqual(@as(u16, 0), ws.tab);
    try testing.expectEqual(t2.pane, ws.tabs.items[0].pane);

    try testing.expect(ws.moveTab(2, 0));
    try testing.expectEqual(@as(u16, 1), ws.tab);
    try testing.expectEqual(t1.pane, ws.tabs.items[0].pane);

    const closed_inactive = (try ws.closeTabAt(testing.allocator, 0)).?;
    defer testing.allocator.free(closed_inactive.panes);
    try testing.expectEqual(@as(?u16, null), closed_inactive.next_tab);
    try testing.expectEqual(@as(u16, 0), ws.tab);
    for (closed_inactive.panes) |pane| {
        if (ws.releasePane(testing.allocator, pane)) |orphan| ws.dropFeed(testing.allocator, orphan);
    }

    const closed_active = (try ws.closeTabAt(testing.allocator, 0)).?;
    defer testing.allocator.free(closed_active.panes);
    try testing.expectEqual(@as(?u16, 0), closed_active.next_tab);
    _ = ws.showTab(closed_active.next_tab.?);
    for (closed_active.panes) |pane| {
        if (ws.releasePane(testing.allocator, pane)) |orphan| ws.dropFeed(testing.allocator, orphan);
    }
    try testing.expectEqual(@as(usize, 1), ws.tabs.items.len);
}

//! A search of the transcript: its text, filter, hits, and selected hit.

const std = @import("std");

const vaxis = @import("vaxis");

const owned = @import("../base/owned.zig");
const protocol = @import("../protocol/protocol.zig");
const Kind = protocol.SearchRequest.Kind;
const editors = @import("editor.zig");
const layout = @import("layout.zig");
const transcripts = @import("transcript.zig");
const View = @import("view/root.zig").View;
const row_view = @import("view/row.zig");
const SearchPane = @import("view/SearchPane.zig");

pub const Hit = protocol.SearchResult.Hit;

const Filter = struct { label: []const u8, kinds: []const Kind };

pub const filters = [_]Filter{
    .{ .label = "All", .kinds = std.enums.values(Kind) },
    .{ .label = "Prompts", .kinds = &.{.user_message} },
    .{ .label = "Replies", .kinds = &.{ .reply, .thinking } },
    .{ .label = "Tools", .kinds = &.{ .tool_call, .tool_result } },
};

pub fn label(kind: Kind) []const u8 {
    return switch (kind) {
        .user_message => "You",
        .reply => "Reply",
        .thinking => "Thinking",
        .tool_call => "Call",
        .tool_result => "Output",
        .post => "Post",
        .compaction => "Compaction",
    };
}

pub const State = struct {
    gpa: std.mem.Allocator,
    editor: editors.Editor,
    /// Text that the terminal shows until the next frame.
    frame_arena: std.heap.ArenaAllocator,
    pane: SearchPane,
    /// Whether a search of one agent shows the list of hits.
    expanded: bool = false,
    /// Whether the search field shows.
    open: bool = false,
    wide: bool = false,
    /// Whether a hit was chosen since the search changed.
    chosen: bool = false,
    /// Whether to stay at the hit when the search closes.
    accepted: bool = false,
    /// What the pane showed when the search opened.
    origin: ?Origin = null,
    /// Whether the pane goes back to `origin`.
    returning: bool = false,
    filter: usize = 0,
    /// The hits that the core returned, latest first.
    hits: std.ArrayList(Hit) = .empty,
    /// The text and the filter that the hits match. The search field can already have others.
    matched: std.ArrayList(u8) = .empty,
    matched_filter: usize = 0,
    /// The indexes of the hits in the order of the list, which is the order of the transcript.
    order: std.ArrayList(usize) = .empty,
    cursor: ?[]const u8 = null,
    /// The index of the selected hit.
    selected: usize = 0,
    /// The request that the core has not answered.
    request: ?protocol.RequestId = null,
    /// Whether the request asks for more hits.
    paging: bool = false,
    /// Whether the search changed after the request.
    stale: bool = false,
    failed: bool = false,
    /// The index of the hit to show once its entry loads.
    target: ?usize = null,
    /// Whether a search of every agent lists the hits by agent.
    grouped: bool = true,
    /// The agents whose hits the list hides.
    collapsed: std.ArrayList([]const u8) = .empty,
    /// The cells of the selected match.
    found: ?Found = null,
    found_arena: std.heap.ArenaAllocator,

    pub const Origin = struct { agent: []const u8, place: View.EntryPlace };

    pub const Found = struct { hit: usize, size: vaxis.vxfw.Size, cells: []const Spot };

    pub fn init(gpa: std.mem.Allocator) State {
        return .{
            .gpa = gpa,
            .editor = .init(gpa),
            .frame_arena = .init(gpa),
            .found_arena = .init(gpa),
            .pane = .init(gpa),
        };
    }

    pub fn deinit(self: *State) void {
        self.clearHits();
        self.hits.deinit(self.gpa);
        self.matched.deinit(self.gpa);
        self.order.deinit(self.gpa);
        for (self.collapsed.items) |agent| self.gpa.free(agent);
        self.collapsed.deinit(self.gpa);
        self.editor.deinit();
        if (self.origin) |origin| self.gpa.free(origin.agent);
        self.pane.deinit();
        self.frame_arena.deinit();
        self.found_arena.deinit();
        self.* = undefined;
    }

    pub fn setOrigin(self: *State, agent: []const u8, place: View.EntryPlace) !void {
        const copy = try self.gpa.dupe(u8, agent);
        if (self.origin) |old| self.gpa.free(old.agent);
        self.origin = .{ .agent = copy, .place = place };
        self.returning = false;
    }

    /// Closes the search and drops the request that waits for an answer. Keeps the text.
    pub fn reset(self: *State) void {
        self.clearHits();
        self.open = false;
        self.returning = false;
        self.request = null;
        self.stale = false;
        self.failed = false;
    }

    pub fn clearHits(self: *State) void {
        for (self.hits.items) |hit| owned.deinit(self.gpa, hit);
        self.hits.clearRetainingCapacity();
        self.matched.clearRetainingCapacity();
        self.order.clearRetainingCapacity();
        if (self.cursor) |cursor| self.gpa.free(cursor);
        self.cursor = null;
        self.selected = 0;
        self.target = null;
        self.found = null;
        self.pane.anchor = null;
        self.pane.reveal = true;
    }

    pub fn take(self: *State, page: protocol.SearchResult) !void {
        if (!self.paging) {
            self.clearHits();
            try self.matched.appendSlice(self.gpa, self.editor.slice());
            self.matched_filter = self.filter;
        }
        for (page.hits) |hit| {
            const copy = try owned.dupe(self.gpa, hit);
            errdefer owned.deinit(self.gpa, copy);
            try self.hits.append(self.gpa, copy);
        }
        const next: ?[]const u8 = if (page.cursor) |cursor| try self.gpa.dupe(u8, cursor) else null;
        if (self.cursor) |old| self.gpa.free(old);
        self.cursor = next;
        try self.arrange();
    }

    pub fn groups(self: *const State) bool {
        return self.wide and self.grouped;
    }

    pub fn setGrouped(self: *State, grouped: bool) !void {
        if (self.grouped == grouped) return;
        self.grouped = grouped;
        self.pane.anchor = null;
        self.pane.reveal = true;
        try self.arrange();
    }

    fn sameAgent(self: *const State, a: usize, b: usize) bool {
        return std.mem.eql(u8, self.hits.items[a].agent, self.hits.items[b].agent);
    }

    /// Orders the hits as the transcript does, latest last. With groups, the agent with the
    /// latest hit is last.
    fn arrange(self: *State) !void {
        const total = self.hits.items.len;
        try self.order.resize(self.gpa, total);
        const order = self.order.items;
        var at = total;
        for (0..total) |lead| {
            if (!self.groups()) {
                at -= 1;
                order[at] = lead;
                continue;
            }
            const seen = for (0..lead) |earlier| {
                if (self.sameAgent(earlier, lead)) break true;
            } else false;
            if (seen) continue;
            for (lead..total) |hit| if (self.sameAgent(lead, hit)) {
                at -= 1;
                order[at] = hit;
            };
        }
        std.debug.assert(at == 0);
    }

    pub fn isCollapsed(self: *const State, hit: usize) bool {
        if (!self.groups()) return false;
        for (self.collapsed.items) |agent| {
            if (std.mem.eql(u8, agent, self.hits.items[hit].agent)) return true;
        }
        return false;
    }

    /// Hides or shows the hits of the agent that has `hit`.
    pub fn toggleAgent(self: *State, hit: usize) !void {
        const agent = self.hits.items[hit].agent;
        for (self.collapsed.items, 0..) |other, index| if (std.mem.eql(u8, other, agent)) {
            self.gpa.free(self.collapsed.swapRemove(index));
            return;
        };
        const copy = try self.gpa.dupe(u8, agent);
        errdefer self.gpa.free(copy);
        try self.collapsed.append(self.gpa, copy);
    }

    fn position(self: *const State) ?usize {
        return std.mem.findScalar(usize, self.order.items, self.selected);
    }

    /// The shown hit after the selected one in the list, or before it. Null at the end.
    pub fn neighbor(self: *const State, down: bool) ?usize {
        var at = self.position() orelse return null;
        while (if (down) at + 1 < self.order.items.len else at > 0) {
            at = if (down) at + 1 else at - 1;
            if (!self.isCollapsed(self.order.items[at])) return self.order.items[at];
        }
        return null;
    }

    /// Whether few loaded hits come before the selected one.
    pub fn nearOldest(self: *const State) bool {
        const at = self.position() orelse return false;
        if (at < 5) return true;
        return self.groups() and !self.sameAgent(self.order.items[at - 5], self.selected);
    }

    pub fn rows(self: *const State, arena: std.mem.Allocator) ![]const SearchPane.Row {
        const order = self.order.items;
        var out: std.ArrayList(SearchPane.Row) = try .initCapacity(arena, order.len * 2);
        var at: usize = 0;
        while (at < order.len) {
            if (!self.groups()) {
                out.appendAssumeCapacity(.{ .hit = order[at] });
                at += 1;
                continue;
            }
            var end = at + 1;
            while (end < order.len and self.sameAgent(order[at], order[end])) end += 1;
            const open = !self.isCollapsed(order[at]);
            out.appendAssumeCapacity(.{ .agent = .{
                .hit = order[end - 1],
                .count = end - at,
                .open = open,
                .first = at == 0,
            } });
            if (open) for (order[at..end]) |hit| out.appendAssumeCapacity(.{ .hit = hit });
            at = end;
        }
        return out.items;
    }

    pub fn title(self: *const State, arena: std.mem.Allocator) ![]const u8 {
        if (self.hits.items.len == 0) return if (self.request != null) "Searching..." else "No matches";
        if (self.editor.isEmpty() and self.filter == 0) return "Recent prompts";
        return arena.print("{d}{s} matches", .{ self.hits.items.len, if (self.cursor != null) "+" else "" });
    }

    fn count(self: *const State, arena: std.mem.Allocator) ![]const u8 {
        if (self.failed) return "search failed";
        if (self.hits.items.len == 0) {
            if (self.request != null) return "...";
            return if (self.editor.isEmpty()) "" else "no matches";
        }
        const more: []const u8 = if (self.cursor != null) "+" else "";
        const total = self.hits.items.len;
        if (self.wide and !self.chosen) return arena.print("{d}{s} matches", .{ total, more });
        const at = self.position() orelse return "";
        return arena.print("{d} of {d}{s}", .{ total - at, total, more });
    }

    /// The top and the bottom border of the prompt while it holds the search text.
    pub fn borders(
        self: *const State,
        arena: std.mem.Allocator,
        below: []const row_view.Segment,
    ) ![2][]const row_view.Segment {
        const scope = if (self.wide) "all agents" else "this agent";
        const heading = if (self.filter != 0)
            try arena.print(" Search {s} in {s} ", .{
                try std.ascii.allocLowerString(arena, filters[self.filter].label),
                scope,
            })
        else
            try arena.print(" Search {s} ", .{scope});
        const counted = try self.count(arena);
        const top = try arena.alloc(row_view.Segment, 2);
        top[0] = try arena.dupe(row_view.Span, &.{.{ .text = heading, .resolved = .{ .bold = true } }});
        top[1] = if (counted.len == 0) &.{} else try arena.dupe(row_view.Span, &.{
            .{ .text = try arena.print(" {s} ", .{counted}) },
        });
        return .{ top, below[0..@min(below.len, 1)] };
    }

    /// Whether the hits can be in the text of `item`.
    pub fn covers(self: *const State, item: transcripts.Transcript.Item) bool {
        const kind: Kind = switch (item) {
            .user => |user| if (user.from.len > 0) .post else .user_message,
            .assistant => .reply,
            .thinking => .thinking,
            .tool => .tool_call,
            .aside => .post,
            .notice, .compaction, .display, .gap => return false,
        };
        return std.mem.findScalar(Kind, filters[self.matched_filter].kinds, kind) != null;
    }

    /// Whether the list of hits shows. A search of every agent always shows it.
    pub fn listed(self: *const State) bool {
        return self.wide or self.expanded;
    }

    /// The cells of the selected match in `surface`, which shows its entry.
    pub fn locate(self: *State, surface: vaxis.vxfw.Surface) ![]const Spot {
        const arena = self.frame_arena.allocator();
        const hit = self.hits.items[self.selected];
        const before = try squeeze(arena, hit.snippet.before);
        const after = try squeeze(arena, hit.snippet.after);
        var later: usize = 0;
        for (self.hits.items[0..self.selected]) |other| {
            if (other.id != hit.id or other.kind != hit.kind) continue;
            if (!std.mem.eql(u8, other.agent, hit.agent) or !std.mem.eql(u8, other.call_id, hit.call_id)) continue;
            if (!std.mem.eql(u8, other.snippet.before, hit.snippet.before)) continue;
            later += @intFromBool(std.mem.eql(u8, other.snippet.after, hit.snippet.after));
        }
        const spots = try spotsOf(arena, surface, .{
            .before = before,
            .match = try squeeze(arena, hit.snippet.match),
            .after = after,
        }, later);
        const match = hit.snippet.match;
        const leading = match.len - std.mem.trimStart(u8, match, &std.ascii.whitespace).len;
        const trailing = match.len - std.mem.trimEnd(u8, match, &std.ascii.whitespace).len;
        const cells = try padded(arena, spots, leading, trailing, surface.size.width);
        _ = self.found_arena.reset(.retain_capacity);
        const kept = try self.found_arena.allocator().dupe(Spot, cells);
        self.found = .{ .hit = self.selected, .size = surface.size, .cells = kept };
        return kept;
    }
};

/// A cell of a drawn entry.
pub const Spot = struct { row: u16, col: u16 };

/// `text` in lowercase without whitespace and `…`.
fn squeeze(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        if (skipped(bytes)) continue;
        for (bytes) |byte| out.appendAssumeCapacity(std.ascii.toLower(byte));
    }
    return out.items;
}

/// Whether `grapheme` is whitespace, `…`, or part of a box.
fn skipped(grapheme: []const u8) bool {
    if (grapheme.len == 0 or std.ascii.isWhitespace(grapheme[0])) return true;
    if (std.mem.eql(u8, grapheme, "…")) return true;
    return grapheme.len == 3 and grapheme[0] == 0xe2 and (grapheme[1] == 0x94 or grapheme[1] == 0x95);
}

const Context = struct { before: []const u8, match: []const u8, after: []const u8 };

/// The cells of the match in `surface` whose surroundings are most like `context`. When several
/// are equally like it, `later` of them come after the result.
fn spotsOf(
    arena: std.mem.Allocator,
    surface: vaxis.vxfw.Surface,
    context: Context,
    later: usize,
) ![]const Spot {
    if (context.match.len == 0 or surface.size.width == 0) return &.{};
    var text: std.ArrayList(u8) = .empty;
    var spots: std.ArrayList(Spot) = .empty;
    try readCells(arena, surface, &text, &spots);

    var best: std.ArrayList(usize) = .empty;
    var best_score: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, text.items, from, context.match)) |start| {
        const end = start + context.match.len;
        const score = commonEnd(text.items[0..start], context.before) + commonStart(text.items[end..], context.after);
        if (score > best_score) best.clearRetainingCapacity();
        if (score >= best_score) try best.append(arena, start);
        best_score = @max(score, best_score);
        from = end;
    }
    if (best.items.len == 0) return &.{};
    const start = best.items[best.items.len - 1 -| later];
    return joined(arena, spots.items[start..][0..context.match.len]);
}

/// `spots` with up to `leading` cells before them and `trailing` cells after them, in rows of
/// `width` cells.
fn padded(
    arena: std.mem.Allocator,
    spots: []const Spot,
    leading: usize,
    trailing: usize,
    width: u16,
) ![]const Spot {
    if (spots.len == 0) return spots;
    var out: std.ArrayList(Spot) = .empty;
    const first = spots[0];
    for (first.col -| leading..first.col) |col| try out.append(arena, .{ .row = first.row, .col = @intCast(col) });
    try out.appendSlice(arena, spots);
    const last = spots[spots.len - 1];
    const end = @min(last.col + 1 + trailing, width);
    for (last.col + 1..@max(end, last.col + 1)) |col| try out.append(arena, .{ .row = last.row, .col = @intCast(col) });
    return out.items;
}

/// `spots` with the cells between two of them on the same row.
fn joined(arena: std.mem.Allocator, spots: []const Spot) ![]const Spot {
    var out: std.ArrayList(Spot) = .empty;
    for (spots) |spot| {
        if (out.getLastOrNull()) |last| if (last.row == spot.row) {
            for (last.col + 1..@max(spot.col, last.col + 1)) |col| {
                try out.append(arena, .{ .row = spot.row, .col = @intCast(col) });
            }
        };
        try out.append(arena, spot);
    }
    return out.items;
}

fn commonStart(a: []const u8, b: []const u8) usize {
    return std.mem.findDiff(u8, a, b) orelse a.len;
}

fn commonEnd(a: []const u8, b: []const u8) usize {
    var same: usize = 0;
    while (same < @min(a.len, b.len) and a[a.len - 1 - same] == b[b.len - 1 - same]) same += 1;
    return same;
}

/// Reads the text of `surface` as `squeeze` returns it, with the cell of each byte.
fn readCells(
    arena: std.mem.Allocator,
    surface: vaxis.vxfw.Surface,
    text: *std.ArrayList(u8),
    spots: *std.ArrayList(Spot),
) !void {
    const chunk = 128;
    var screen: vaxis.Screen = try .init(arena, .{
        .rows = chunk,
        .cols = surface.size.width,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    const win: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = surface.size.width,
        .height = chunk,
        .screen = &screen,
    };
    var top: u16 = 0;
    while (top < surface.size.height) : (top +|= chunk) {
        win.clear();
        var placed = [_]vaxis.vxfw.SubSurface{.{ .origin = .{ .row = -@as(i17, top), .col = 0 }, .surface = surface }};
        const root: vaxis.vxfw.Surface = .{
            .size = .{ .width = surface.size.width, .height = chunk },
            .widget = surface.widget,
            .buffer = &.{},
            .children = &placed,
        };
        root.render(win, surface.widget);
        for (0..@min(chunk, surface.size.height - top)) |row| {
            var col: u16 = 0;
            while (col < surface.size.width) {
                const cell = win.readCell(col, @intCast(row)) orelse break;
                if (!skipped(cell.char.grapheme)) for (cell.char.grapheme) |byte| {
                    try text.append(arena, std.ascii.toLower(byte));
                    try spots.append(arena, .{ .row = @intCast(top + row), .col = col });
                };
                col += @max(cell.char.width, 1);
            }
        }
    }
}

pub const Match = struct { row: u16, col: u16, width: u16 };

/// Finds `text` in one row of `area`, from column `from`. ASCII letters match in either case.
fn findIn(
    win: vaxis.Window,
    arena: std.mem.Allocator,
    area: layout.Rect,
    row: u16,
    from: u16,
    text: []const u8,
) !?Match {
    var line: std.ArrayList(u8) = .empty;
    var cols: std.ArrayList(u16) = .empty;
    var col = from;
    while (col < area.x + area.width) {
        const cell = win.readCell(col, row) orelse break;
        const bytes = if (cell.char.grapheme.len == 0) " " else cell.char.grapheme;
        try line.appendSlice(arena, bytes);
        try cols.appendNTimes(arena, col, bytes.len);
        col += @max(cell.char.width, 1);
    }
    const at = std.ascii.findIgnoreCase(line.items, text) orelse return null;
    const last = cols.items[at + text.len - 1];
    return .{ .row = row, .col = cols.items[at], .width = last - cols.items[at] + 1 };
}

pub fn paint(win: vaxis.Window, match: Match, style: vaxis.Style) void {
    for (match.col..match.col + match.width) |col| {
        var cell = win.readCell(@intCast(col), match.row) orelse continue;
        cell.style = style;
        win.writeCell(@intCast(col), match.row, cell);
    }
}

/// Whether `item` shows the entry of `hit`.
pub fn shows(item: transcripts.Transcript.Item, hit: Hit) bool {
    if (item == .tool) return hit.call_id.len > 0 and std.mem.eql(u8, item.tool.id, hit.call_id);
    if (item.entryId() != hit.id) return false;
    return switch (hit.kind) {
        .user_message => item == .user,
        .reply => item == .assistant,
        .thinking => item == .thinking,
        .compaction => item == .compaction,
        .tool_call, .tool_result => false,
        .post => true,
    };
}

/// The rows of `area` that hold `height` rows from `row` of its top.
pub fn rowsOf(area: layout.Rect, row: i17, height: u16) layout.Rect {
    const top = @min(@max(row, 0), area.height);
    const bottom = @min(@max(@as(i32, row) + height, 0), area.height);
    var out = area;
    out.y = area.y + @as(u16, @intCast(top));
    out.height = @intCast(@max(bottom - top, 0));
    return out;
}

/// Marks every match in the rows of `area`.
pub fn paintAll(
    win: vaxis.Window,
    arena: std.mem.Allocator,
    area: layout.Rect,
    text: []const u8,
    style: vaxis.Style,
) !void {
    if (text.len == 0) return;
    for (area.y..area.y + area.height) |row| {
        var from = area.x;
        while (try findIn(win, arena, area, @intCast(row), from, text)) |match| {
            paint(win, match, style);
            from = match.col + match.width;
        }
    }
}

const testing = std.testing;

fn testHit(agent: []const u8, id: u32) Hit {
    return .{ .agent = agent, .kind = .reply, .time = 1, .id = id };
}

test "hits are in transcript order, and the agent with the latest hit is last" {
    var state: State = .init(testing.allocator);
    defer state.deinit();
    state.wide = true;
    try state.take(.{ .hits = &.{ testHit("a", 9), testHit("b", 8), testHit("a", 7), testHit("b", 6) } });
    try testing.expectEqualSlices(usize, &.{ 3, 1, 2, 0 }, state.order.items);
    try state.setGrouped(false);
    try testing.expectEqualSlices(usize, &.{ 3, 2, 1, 0 }, state.order.items);
}

test "a step passes over the hits of a collapsed agent and stops at the ends" {
    var state: State = .init(testing.allocator);
    defer state.deinit();
    state.wide = true;
    try state.take(.{ .hits = &.{ testHit("a", 9), testHit("b", 8), testHit("a", 7), testHit("c", 6) } });
    try testing.expectEqual(null, state.neighbor(true));
    state.selected = 2;
    try testing.expectEqual(1, state.neighbor(false));
    try state.toggleAgent(1);
    try testing.expectEqual(3, state.neighbor(false));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const rows = try state.rows(arena_state.allocator());
    try testing.expectEqual(6, rows.len);
    try testing.expect(!rows[2].agent.open);
    try testing.expectEqual(1, rows[2].agent.count);
    try state.toggleAgent(1);
    try testing.expectEqual(1, state.neighbor(false));
}

test "a further page keeps the selected hit" {
    var state: State = .init(testing.allocator);
    defer state.deinit();
    try state.take(.{ .hits = &.{ testHit("a", 9), testHit("a", 8) }, .cursor = "next" });
    state.selected = 1;
    state.paging = true;
    try state.take(.{ .hits = &.{testHit("a", 7)} });
    try testing.expectEqual(1, state.selected);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, state.order.items);
    try testing.expectEqual(null, state.cursor);
}

test "the selected match is the one whose surroundings its snippet has" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = [_][]const u8{ "a decltest", "two tests ", "| test x |", "| test x |" };
    var surface: vaxis.vxfw.Surface = try .init(arena, undefined, .{ .width = 10, .height = lines.len });
    for (lines, 0..) |line, row| for (0..line.len) |col| {
        surface.writeCell(@intCast(col), @intCast(row), .{ .char = .{ .grapheme = line[col..][0..1], .width = 1 } });
    };
    const cases = [_]struct { Context, usize, Spot }{
        .{ .{ .before = "adecl", .match = "test", .after = "twotests" }, 0, .{ .row = 0, .col = 6 } },
        .{ .{ .before = "decltesttwo", .match = "test", .after = "s" }, 0, .{ .row = 1, .col = 4 } },
        .{ .{ .before = "|", .match = "test", .after = "x|" }, 0, .{ .row = 3, .col = 2 } },
        .{ .{ .before = "|", .match = "test", .after = "x|" }, 1, .{ .row = 2, .col = 2 } },
    };
    for (cases) |case| {
        const spots = try spotsOf(arena, surface, case[0], case[1]);
        try testing.expectEqual(4, spots.len);
        try testing.expectEqual(case[2], spots[0]);
    }

    const phrase = try spotsOf(arena, surface, .{ .before = "", .match = "twotests", .after = "" }, 0);
    try testing.expectEqual("two tests".len, phrase.len);
    for (phrase, 0..) |spot, col| try testing.expectEqual(Spot{ .row = 1, .col = @intCast(col) }, spot);
    const wrapped = try spotsOf(arena, surface, .{ .before = "", .match = "decltesttwo", .after = "" }, 0);
    try testing.expectEqual("decltesttwo".len, wrapped.len);
}

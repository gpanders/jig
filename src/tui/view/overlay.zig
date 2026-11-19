//! The overlays that the core opened: what the user does in their widgets,
//! and how they look above the rest of the screen.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const editors = @import("../editor.zig");
const overlays = @import("../../ui/overlay.zig");
const protocol = @import("../../protocol.zig");
const Theme = @import("theme.zig").Theme;
const styleOf = @import("text.zig").styleOf;

const Allocator = std.mem.Allocator;
const Node = overlays.Node;

/// The most items that a list shows at once.
const list_rows = 10;

/// What the user does in a widget, which the UI keeps.
const State = union(enum) {
    none,
    list: struct {
        /// An index into the items of the list.
        selected: u32,
        filter: std.ArrayList(u8) = .empty,
        /// The first of the matching items that is shown.
        top: u32 = 0,
    },
    field: editors.Editor,

    fn deinit(self: *State, gpa: Allocator) void {
        switch (self.*) {
            .none => {},
            .list => |*list| list.filter.deinit(gpa),
            .field => |*field| field.deinit(),
        }
    }
};

const Open = struct {
    /// Owns the nodes.
    message: protocol.core.Message,
    states: []State,
    /// The index of the node that has the focus, a list or a field.
    focus: ?u32,

    fn overlay(self: *const Open) *const overlays.Overlay {
        return switch (self.message) {
            .overlay_open, .overlay_update => |*value| value,
            else => unreachable,
        };
    }

    fn deinit(self: *Open, gpa: Allocator) void {
        for (self.states) |*state| state.deinit(gpa);
        gpa.free(self.states);
        self.message.deinit(gpa);
    }
};

/// What a key did in the overlay on top.
pub const Outcome = union(enum) {
    /// No overlay is open.
    none,
    /// The overlay had no use for the key.
    ignored,
    handled,
    /// The user submitted or cancelled. The text lives until the next key.
    event: overlays.Event,
};

pub const Overlays = struct {
    gpa: Allocator,
    /// The newest last.
    open: std.ArrayList(Open) = .empty,

    pub fn init(gpa: Allocator) Overlays {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Overlays) void {
        for (self.open.items) |*open| open.deinit(self.gpa);
        self.open.deinit(self.gpa);
    }

    pub fn isEmpty(self: *const Overlays) bool {
        return self.open.items.len == 0;
    }

    /// Opens the overlay of an `overlay_open` message, and takes ownership of
    /// the message.
    pub fn show(self: *Overlays, message: protocol.core.Message) !void {
        errdefer message.deinit(self.gpa);
        const nodes = message.overlay_open.nodes;
        const states = try self.statesFor(nodes, null);
        errdefer self.gpa.free(states);
        try self.open.append(self.gpa, .{ .message = message, .states = states, .focus = firstFocus(nodes) });
    }

    /// Gives an open overlay the widgets of an `overlay_update` message, and
    /// takes ownership of the message. A widget of the same kind at the same
    /// place keeps what the user did in it.
    pub fn update(self: *Overlays, message: protocol.core.Message) !void {
        const open = self.find(message.overlay_update.id) orelse return message.deinit(self.gpa);
        errdefer message.deinit(self.gpa);
        const nodes = message.overlay_update.nodes;
        const states = try self.statesFor(nodes, open);
        for (open.states) |*state| state.deinit(self.gpa);
        self.gpa.free(open.states);
        open.message.deinit(self.gpa);
        open.* = .{ .message = message, .states = states, .focus = if (open.focus) |focus| keptFocus(nodes, focus) else firstFocus(nodes) };
    }

    /// Closes the overlay `id`, when it is open.
    pub fn close(self: *Overlays, id: u32) void {
        for (self.open.items, 0..) |*open, index| {
            if (open.overlay().id != id) continue;
            open.deinit(self.gpa);
            _ = self.open.orderedRemove(index);
            return;
        }
    }

    pub fn clear(self: *Overlays) void {
        for (self.open.items) |*open| open.deinit(self.gpa);
        self.open.clearRetainingCapacity();
    }

    fn find(self: *Overlays, id: u32) ?*Open {
        for (self.open.items) |*open| {
            if (open.overlay().id == id) return open;
        }
        return null;
    }

    fn statesFor(self: *Overlays, nodes: []const Node, old: ?*Open) ![]State {
        const states = try self.gpa.alloc(State, nodes.len);
        var made: usize = 0;
        errdefer {
            for (states[0..made]) |*state| state.deinit(self.gpa);
            self.gpa.free(states);
        }
        for (nodes, states, 0..) |node, *state, index| {
            if (old) |previous| if (index < previous.states.len) {
                const kept = &previous.states[index];
                const same = switch (kept.*) {
                    .list => node.kind == .list,
                    .field => node.kind == .field,
                    .none => false,
                };
                if (same) {
                    state.* = kept.*;
                    kept.* = .none;
                    if (state.* == .list and state.list.selected >= node.items.len) state.list.selected = 0;
                    made += 1;
                    continue;
                }
            };
            state.* = switch (node.kind) {
                .list => .{ .list = .{ .selected = @min(node.selected, @as(u32, @intCast(node.items.len)) -| 1) } },
                .field => field: {
                    var editor: editors.Editor = .init(self.gpa);
                    errdefer editor.deinit();
                    const value = try std.fmt.allocPrint(self.gpa, "{f}", .{std.unicode.fmtUtf8(node.value)});
                    defer self.gpa.free(value);
                    try editor.insert(value);
                    break :field .{ .field = editor };
                },
                else => .none,
            };
            made += 1;
        }
        return states;
    }

    /// Gives `key` to the widget that has the focus in the overlay on top.
    pub fn handleKey(self: *Overlays, key: vaxis.Key, width: u16) !Outcome {
        if (self.open.items.len == 0) return .none;
        const open = &self.open.items[self.open.items.len - 1];
        const id = open.overlay().id;
        const nodes = open.overlay().nodes;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
            return .{ .event = .{ .id = id, .kind = .cancel } };
        }
        const focus = open.focus orelse return .ignored;
        if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.tab, .{ .shift = true })) {
            open.focus = nextFocus(nodes, focus, !key.mods.shift);
            return .handled;
        }
        switch (open.states[focus]) {
            .none => return .ignored,
            .list => |*list| {
                const node = nodes[focus];
                if (key.matches(vaxis.Key.enter, .{})) {
                    if (!matches(node, list.filter.items, list.selected)) return .handled;
                    return .{ .event = .{ .id = id, .kind = .submit, .widget = focus, .index = list.selected } };
                }
                if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) {
                    list.selected = step(node, list.filter.items, list.selected, true);
                    return .handled;
                }
                if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) {
                    list.selected = step(node, list.filter.items, list.selected, false);
                    return .handled;
                }
                if (!node.filter) return .ignored;
                if (key.matches(vaxis.Key.backspace, .{})) {
                    if (list.filter.items.len == 0) return .handled;
                    var end = list.filter.items.len - 1;
                    while (end > 0 and list.filter.items[end] & 0xc0 == 0x80) end -= 1;
                    list.filter.shrinkRetainingCapacity(end);
                } else if (key.text) |text| {
                    if (key.mods.ctrl or key.mods.alt) return .ignored;
                    try list.filter.appendSlice(self.gpa, text);
                } else return .ignored;
                list.selected = firstMatch(node, list.filter.items) orelse list.selected;
                list.top = 0;
                return .handled;
            },
            .field => |*field| {
                if (key.matches(vaxis.Key.enter, .{})) {
                    return .{ .event = .{ .id = id, .kind = .submit, .widget = focus, .text = field.slice() } };
                }
                if (key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{})) return .ignored;
                const before = field.text.items.len;
                const cursor = field.cursor;
                try field.handleKey(key, width);
                if (field.text.items.len == before and field.cursor == cursor and key.text == null) return .ignored;
                return .handled;
            },
        }
    }

    /// The widget that has the focus in an overlay.
    pub const Focus = struct { id: u32, widget: ?u32, kind: ?overlays.Kind };

    /// The widget that has the focus in the overlay on top.
    pub fn focused(self: *const Overlays) ?Focus {
        const open = self.top() orelse return null;
        const widget = open.focus orelse return .{ .id = open.overlay().id, .widget = null, .kind = null };
        return .{ .id = open.overlay().id, .widget = widget, .kind = open.overlay().nodes[widget].kind };
    }

    fn top(self: *const Overlays) ?*Open {
        if (self.open.items.len == 0) return null;
        return &self.open.items[self.open.items.len - 1];
    }

    /// Gives the first line of pasted `text` to the widget `to`, as if it was
    /// typed, when that widget still has the focus.
    pub fn paste(self: *Overlays, to: Focus, text: []const u8) !void {
        if (!std.meta.eql(self.focused(), to)) return;
        const open = self.top().?;
        const widget = to.widget orelse return;
        const raw = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        if (raw.len == 0) return;
        const line = try std.fmt.allocPrint(self.gpa, "{f}", .{std.unicode.fmtUtf8(raw)});
        defer self.gpa.free(line);
        switch (open.states[widget]) {
            .none => {},
            .list => |*list| {
                const node = open.overlay().nodes[widget];
                if (!node.filter) return;
                try list.filter.appendSlice(self.gpa, line);
                list.selected = firstMatch(node, list.filter.items) orelse list.selected;
                list.top = 0;
            },
            .field => |*field| try field.insert(line),
        }
    }

    /// The surfaces of the overlays over a screen of `size`, oldest first.
    pub fn draw(self: *Overlays, ctx: vxfw.DrawContext, owner: vxfw.Widget, theme: *const Theme, size: vxfw.Size) Allocator.Error![]vxfw.SubSurface {
        const children = try ctx.arena.alloc(vxfw.SubSurface, self.open.items.len);
        for (self.open.items, children) |*open, *child| {
            const overlay = open.overlay();
            const width: u16 = @max(@min(sized(overlay.width, size.width) orelse size.width, size.width -| 2), @min(size.width, 10));
            const most: u16 = @max(size.height -| 2, 1);
            const height = sized(overlay.height, size.height);
            var drawer: Drawer = .{ .ctx = ctx, .owner = owner, .theme = theme, .open = open };
            const drawn = try drawer.node(0, width, @min(height orelse most, most));
            var surface = drawn.surface;
            if (height) |rows| surface = try drawer.pad(surface, width, @min(rows, most));
            const row: u16 = switch (overlay.place) {
                .top => 1,
                .center => (size.height -| surface.size.height) / 2,
                .bottom => size.height -| surface.size.height -| 1,
            };
            child.* = .{ .origin = .{ .row = row, .col = (size.width -| width) / 2 }, .surface = surface };
        }
        return children;
    }
};

fn sized(size: overlays.Size, whole: u16) ?u16 {
    if (size.cells > 0) return size.cells;
    if (size.percent > 0) return @intCast(@as(u32, whole) * @min(size.percent, 100) / 100);
    return null;
}

fn interactive(node: Node) bool {
    return node.kind == .list or node.kind == .field;
}

fn firstFocus(nodes: []const Node) ?u32 {
    for (nodes, 0..) |node, index| {
        if (interactive(node)) return @intCast(index);
    }
    return null;
}

fn keptFocus(nodes: []const Node, focus: u32) ?u32 {
    if (focus < nodes.len and interactive(nodes[focus])) return focus;
    return firstFocus(nodes);
}

fn nextFocus(nodes: []const Node, focus: u32, forward: bool) u32 {
    var index = focus;
    for (0..nodes.len) |_| {
        index = if (forward) @intCast((index + 1) % nodes.len) else @intCast((index + nodes.len - 1) % nodes.len);
        if (interactive(nodes[index])) return index;
    }
    return focus;
}

/// Whether item `index` matches `filter`: it holds it, whatever the case.
fn matches(node: Node, filter: []const u8, index: u32) bool {
    if (index >= node.items.len) return false;
    if (filter.len == 0) return true;
    return std.ascii.findIgnoreCase(node.items[index].label, filter) != null;
}

fn firstMatch(node: Node, filter: []const u8) ?u32 {
    for (0..node.items.len) |index| {
        if (matches(node, filter, @intCast(index))) return @intCast(index);
    }
    return null;
}

/// The next matching item after or before `from`, wrapping around.
fn step(node: Node, filter: []const u8, from: u32, forward: bool) u32 {
    const count = node.items.len;
    if (count == 0) return from;
    var index = from;
    for (0..count) |_| {
        index = if (forward) @intCast((index + 1) % count) else @intCast((index + count - 1) % count);
        if (matches(node, filter, index)) return index;
    }
    return from;
}

const Drawn = struct { surface: vxfw.Surface, next: usize };

const Drawer = struct {
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    open: *const Open,

    fn blank(self: *Drawer, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const surface = try vxfw.Surface.init(self.ctx.arena, self.owner, .{ .width = width, .height = height });
        @memset(surface.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
        return surface;
    }

    /// `surface` on a blank of `height` rows, so the screen below stays hidden.
    fn pad(self: *Drawer, surface: vxfw.Surface, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        if (surface.size.height >= height) return surface;
        var padded = try self.blank(width, height);
        padded.children = try self.ctx.arena.dupe(vxfw.SubSurface, &.{.{ .origin = .{ .row = 0, .col = 0 }, .surface = surface }});
        return padded;
    }

    fn line(self: *Drawer, segments: []const vaxis.Segment, width: u16) Allocator.Error!vxfw.Surface {
        const rich = try self.ctx.arena.create(vxfw.RichText);
        rich.* = .{ .text = try self.clip(segments, width), .softwrap = false, .overflow = .clip, .width_basis = .parent };
        const drawn = try rich.widget().draw(self.ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
        var background = try self.blank(width, 1);
        background.children = try self.ctx.arena.dupe(vxfw.SubSurface, &.{.{ .origin = .{ .row = 0, .col = 0 }, .surface = drawn }});
        return background;
    }

    /// The start of `segments` that fits in `width` cells. RichText counts
    /// columns past the edge too, and a very wide line would overflow them.
    /// It draws a tab as eight cells.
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

    /// The node at `index` and its children, at most `height` rows tall.
    fn node(self: *Drawer, index: usize, width: u16, height: u16) Allocator.Error!Drawn {
        const arena = self.ctx.arena;
        const nodes = self.open.overlay().nodes;
        if (width == 0) return .{ .surface = .empty(self.owner), .next = overlays.subtree(nodes, index).? };
        const this = nodes[index];
        switch (this.kind) {
            .text => {
                const segments = try arena.alloc(vaxis.Segment, this.text.runs.len);
                for (this.text.runs, segments) |run, *segment| segment.* = .{ .text = this.text.slice(run), .style = styleOf(self.theme, run.style) };
                const rich = try arena.create(vxfw.RichText);
                rich.* = .{ .text = segments, .softwrap = true, .width_basis = .parent };
                const drawn = try rich.widget().draw(self.ctx.withConstraints(.{ .width = width, .height = 0 }, .{ .width = width, .height = height }));
                return .{ .surface = try self.pad(drawn, width, @max(drawn.size.height, 1)), .next = index + 1 };
            },
            .field => {
                const editor = &self.open.states[index].field;
                const focused = self.open.focus == @as(u32, @intCast(index));
                const text = editor.slice();
                const cursor_style: vaxis.Style = .{ .reverse = true };
                var segments: std.ArrayList(vaxis.Segment) = .empty;
                if (text.len == 0 and this.placeholder.len > 0) {
                    if (focused) try segments.append(arena, .{ .text = " ", .style = cursor_style });
                    try segments.append(arena, .{ .text = this.placeholder, .style = self.theme.role(.muted) });
                } else {
                    try segments.append(arena, .{ .text = text[0..editor.cursor] });
                    if (focused) {
                        const rest = text[editor.cursor..];
                        const len = if (rest.len == 0) 0 else @min(rest.len, std.unicode.utf8ByteSequenceLength(rest[0]) catch 1);
                        try segments.append(arena, .{ .text = if (len == 0) " " else rest[0..len], .style = cursor_style });
                        try segments.append(arena, .{ .text = rest[len..] });
                    } else {
                        try segments.append(arena, .{ .text = text[editor.cursor..] });
                    }
                }
                return .{ .surface = try self.line(segments.items, width), .next = index + 1 };
            },
            .list => return .{ .surface = try self.list(index, width, height), .next = index + 1 },
            .box => {
                const inner = width -| 4;
                const child = try self.node(index + 1, inner, height -| 2);
                const rows = child.surface.size.height + 2;
                var surface = try self.blank(width, rows);
                const border = self.theme.decoration;
                for (0..width) |col| {
                    surface.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border });
                    surface.writeCell(@intCast(col), rows - 1, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border });
                }
                for (1..rows - 1) |row| {
                    surface.writeCell(0, @intCast(row), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border });
                    surface.writeCell(width - 1, @intCast(row), .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border });
                }
                surface.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = border });
                surface.writeCell(width - 1, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = border });
                surface.writeCell(0, rows - 1, .{ .char = .{ .grapheme = "╰", .width = 1 }, .style = border });
                surface.writeCell(width - 1, rows - 1, .{ .char = .{ .grapheme = "╯", .width = 1 }, .style = border });
                var children: std.ArrayList(vxfw.SubSurface) = .empty;
                try children.append(arena, .{ .origin = .{ .row = 1, .col = 2 }, .surface = child.surface });
                if (this.title.len > 0 and width > 6) {
                    const title = try std.fmt.allocPrint(arena, " {s} ", .{this.title});
                    const label = try self.line(try arena.dupe(vaxis.Segment, &.{.{ .text = title, .style = .{ .bold = true } }}), @min(width - 4, @as(u16, @intCast(@min(self.ctx.stringWidth(title), width - 4)))));
                    try children.append(arena, .{ .origin = .{ .row = 0, .col = 2 }, .surface = label });
                }
                surface.children = children.items;
                return .{ .surface = surface, .next = child.next };
            },
            .column, .row => {
                var children: std.ArrayList(vxfw.SubSurface) = .empty;
                var next = index + 1;
                var used: u16 = 0;
                const count: u16 = @intCast(this.children);
                for (0..this.children) |position| {
                    if (this.kind == .column) {
                        const drawn = try self.node(next, width, height -| used);
                        if (used < height) try children.append(arena, .{ .origin = .{ .row = used, .col = 0 }, .surface = drawn.surface });
                        used +|= drawn.surface.size.height;
                        next = drawn.next;
                    } else {
                        const share = width / @max(count, 1);
                        const col: u16 = @intCast(position * share);
                        const room = if (position + 1 == count) width - col else share;
                        const drawn = try self.node(next, room, height);
                        try children.append(arena, .{ .origin = .{ .row = 0, .col = col }, .surface = drawn.surface });
                        used = @max(used, drawn.surface.size.height);
                        next = drawn.next;
                    }
                }
                var surface = try self.blank(width, @max(@min(used, height), 1));
                surface.children = children.items;
                return .{ .surface = surface, .next = next };
            },
        }
    }

    fn list(self: *Drawer, index: usize, width: u16, height: u16) Allocator.Error!vxfw.Surface {
        const arena = self.ctx.arena;
        const this = self.open.overlay().nodes[index];
        const state = &self.open.states[index].list;
        var rows: std.ArrayList(vxfw.SubSurface) = .empty;
        var row: u16 = 0;
        if (this.filter) {
            const filter = state.filter.items;
            const segments = if (filter.len == 0)
                try arena.dupe(vaxis.Segment, &.{.{ .text = "type to filter", .style = self.theme.role(.muted) }})
            else
                try arena.dupe(vaxis.Segment, &.{ .{ .text = "/ ", .style = self.theme.role(.muted) }, .{ .text = filter } });
            try rows.append(arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = try self.line(segments, width) });
            row = 1;
        }
        var shown: std.ArrayList(u32) = .empty;
        for (0..this.items.len) |item| {
            if (matches(this, state.filter.items, @intCast(item))) try shown.append(arena, @intCast(item));
        }
        const room: usize = @max(@min(@as(usize, list_rows), @as(usize, height -| row)), 1);
        const at = std.mem.indexOfScalar(u32, shown.items, state.selected) orelse 0;
        var top: usize = @min(state.top, shown.items.len);
        if (at < top) top = at;
        if (at >= top + room) top = at + 1 - room;
        @constCast(state).top = @intCast(top);
        if (shown.items.len == 0) {
            try rows.append(arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = try self.line(try arena.dupe(vaxis.Segment, &.{.{ .text = "no match", .style = self.theme.role(.muted) }}), width) });
            row += 1;
        }
        for (shown.items[top..@min(shown.items.len, top + room)]) |item| {
            const selected = item == state.selected;
            const mark: vaxis.Style = if (selected) .{ .reverse = true } else .{};
            const entry = this.items[item];
            const segments = try arena.dupe(vaxis.Segment, &.{
                .{ .text = if (selected) "› " else "  ", .style = self.theme.role(.accent) },
                .{ .text = entry.label, .style = mark },
                .{ .text = if (entry.detail.len > 0) "  " else "" },
                .{ .text = entry.detail, .style = self.theme.role(.muted) },
            });
            try rows.append(arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = try self.line(segments, width) });
            row += 1;
        }
        var surface = try self.blank(width, row);
        surface.children = rows.items;
        return surface;
    }
};

const testing = std.testing;

fn openMessage(gpa: Allocator, id: u32, nodes: []const Node) !protocol.core.Message {
    return .{ .overlay_open = try (overlays.Overlay{ .id = id, .nodes = nodes }).dupe(gpa) };
}

fn press(set: *Overlays, key: vaxis.Key) !Outcome {
    return set.handleKey(key, 40);
}

fn typed(text: []const u8) vaxis.Key {
    return .{ .codepoint = text[0], .text = text };
}

test "a pasted line wider than the screen draws clipped and keeps its whole text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const wide = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(wide);
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{ .arena = arena_state.allocator(), .min = .{}, .max = .{ .width = 20, .height = 8 }, .cell_size = .{} };

    // RichText draws a tab as eight cells.
    for ("a\t") |byte| {
        @memset(wide, byte);
        var set: Overlays = .init(testing.allocator);
        defer set.deinit();
        try set.show(try openMessage(testing.allocator, 7, &.{.{ .kind = .list, .items = &.{.{ .label = "a" }}, .filter = true }}));
        try set.paste(set.focused().?, wide);
        _ = try set.draw(ctx, owner, &@import("theme.zig").default, .{ .width = 20, .height = 8 });
        try testing.expectEqualStrings(wide, set.open.items[0].states[0].list.filter.items);

        try set.show(try openMessage(testing.allocator, 8, &.{.{ .kind = .field }}));
        try set.paste(set.focused().?, wide);
        _ = try set.draw(ctx, owner, &@import("theme.zig").default, .{ .width = 20, .height = 8 });
        try testing.expectEqualStrings(wide, (try press(&set, .{ .codepoint = vaxis.Key.enter })).event.text);
    }
}

const fruit = [_]Node{
    .{ .kind = .box, .children = 1, .title = "Fruit" },
    .{ .kind = .column, .children = 2 },
    .{ .kind = .list, .items = &.{ .{ .label = "apple" }, .{ .label = "banana" }, .{ .label = "cherry" } }, .filter = true, .selected = 1 },
    .{ .kind = .field, .value = "hi", .placeholder = "note" },
};

test "a list moves its selection, typing filters it, and enter submits the item that matches" {
    var set: Overlays = .init(testing.allocator);
    defer set.deinit();
    try testing.expectEqual(Outcome.none, try press(&set, typed("a")));
    try set.show(try openMessage(testing.allocator, 7, &fruit));

    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = vaxis.Key.down }));
    var outcome = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqual(@as(?u32, 2), outcome.event.index);
    try testing.expectEqual(@as(u32, 2), outcome.event.widget);
    try testing.expectEqual(@as(u32, 7), outcome.event.id);

    // Typing filters: "an" matches only banana, and the arrows stay on the matches.
    _ = try press(&set, typed("a"));
    _ = try press(&set, typed("n"));
    _ = try press(&set, .{ .codepoint = vaxis.Key.down });
    outcome = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqual(@as(?u32, 1), outcome.event.index);
    _ = try press(&set, typed("x"));
    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = vaxis.Key.enter }));
    _ = try press(&set, .{ .codepoint = vaxis.Key.backspace });
    outcome = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqual(@as(?u32, 1), outcome.event.index);
}

test "tab moves the focus to the field, which edits locally and submits its text, and esc cancels" {
    var set: Overlays = .init(testing.allocator);
    defer set.deinit();
    try set.show(try openMessage(testing.allocator, 7, &fruit));

    try testing.expectEqual(Outcome.handled, try press(&set, .{ .codepoint = vaxis.Key.tab }));
    _ = try press(&set, typed("!"));
    try testing.expectEqual(Outcome.ignored, try press(&set, .{ .codepoint = 'o', .mods = .{ .ctrl = true } }));
    const outcome = try press(&set, .{ .codepoint = vaxis.Key.enter });
    try testing.expectEqualStrings("hi!", outcome.event.text);
    try testing.expectEqual(@as(u32, 3), outcome.event.widget);
    try testing.expectEqual(.cancel, (try press(&set, .{ .codepoint = vaxis.Key.escape })).event.kind);
}

test "a field shows and submits text that is not UTF-8 as text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    var set: Overlays = .init(testing.allocator);
    defer set.deinit();
    try set.show(try openMessage(testing.allocator, 7, &.{.{ .kind = .field, .value = "a\xe2" }}));
    try testing.expectEqualStrings("a\u{FFFD}", (try press(&set, .{ .codepoint = vaxis.Key.enter })).event.text);
    try set.paste(set.focused().?, "b\xff\nc");
    try testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}", (try press(&set, .{ .codepoint = vaxis.Key.enter })).event.text);

    try set.open.items[0].states[0].field.insert("\xe2");
    _ = try press(&set, .{ .codepoint = vaxis.Key.left });
    const owner: vxfw.Widget = .{ .userdata = &set, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{ .arena = arena_state.allocator(), .min = .{}, .max = .{ .width = 20, .height = 5 }, .cell_size = .{} };
    _ = try set.draw(ctx, owner, &@import("theme.zig").default, .{ .width = 20, .height = 5 });
}

test "an update keeps what the user did in a widget of the same kind at the same place, and close takes the overlay away" {
    var set: Overlays = .init(testing.allocator);
    defer set.deinit();
    try set.show(try openMessage(testing.allocator, 7, &fruit));
    try set.show(try openMessage(testing.allocator, 8, &.{.{ .kind = .list, .items = &.{.{ .label = "top" }} }}));
    set.close(8);
    _ = try press(&set, .{ .codepoint = vaxis.Key.down });

    var changed = fruit;
    changed[0].title = "Fruits";
    try set.update(.{ .overlay_update = try (overlays.Overlay{ .id = 7, .nodes = &changed }).dupe(testing.allocator) });
    try testing.expectEqual(@as(?u32, 2), (try press(&set, .{ .codepoint = vaxis.Key.enter })).event.index);
    try set.update(.{ .overlay_update = try (overlays.Overlay{ .id = 99, .nodes = &changed }).dupe(testing.allocator) });

    set.close(7);
    try testing.expect(set.isEmpty());
}

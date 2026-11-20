//! Transcript model owned by the UI thread.

const std = @import("std");
const protocol = @import("../protocol.zig");

pub const State = enum { running, ok, failed };

pub const ToolResult = struct {
    id: []const u8,
    /// The call of the subagent that made this call. Null for a call of
    /// the conversation with the user.
    parent: ?[]const u8 = null,
    /// The reply of the model that made the call. The calls of one reply share it.
    reply: u32 = 0,
    /// The name of the tool.
    name: []const u8,
    state: State = .running,
    /// The arguments, as the tool shows them in one line.
    call: protocol.core.Block,
    /// The arguments as the open call shows them. When it is empty, the open
    /// call shows the whole of `call`.
    call_expanded: protocol.core.Block = .{},
    summary: protocol.core.Block = .{},
    /// When the call started to run, in Unix milliseconds. Null until it starts.
    started_ms: ?i64 = null,
    /// What the user can ask the call to do while it runs. Empty once it ended.
    actions: []const protocol.core.Action = &.{},
    expanded: protocol.core.Block = .{},
    /// Whether the user opened the call to see its expanded result.
    open: bool = false,
    /// The rows of the open body above the rows it shows.
    scroll: u32 = 0,
    /// Whether the open body shows all its rows, past the limit of the UI.
    full: bool = false,
    /// Whether the group that the call starts shows each of its calls.
    group_open: bool = false,
};

/// Calls of one reply that follow each other, which show as one row.
pub const Group = struct {
    /// The index of the first call.
    head: usize,
    /// The index after the last call and the calls that its subagent made.
    end: usize,
    open: bool,
};

/// Where a call shows.
pub const Place = struct {
    /// Null when the call is alone in its reply.
    group: ?Group = null,
    /// How many rows the call nests under.
    depth: u8 = 0,
    /// Whether a closed group hides the call.
    hidden: bool = false,
};

fn sameParent(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

pub const Transcript = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,
    /// Whether tool calls start expanded. Toggling every call flips this, so
    /// later calls follow the same choice.
    expanded_all: bool = false,
    /// Whether a new thinking block starts shown in full or as one short label.
    show_thinking: bool = false,
    /// Whether the calls of one reply that follow each other share a row.
    group_calls: bool = true,
    /// Whether the agent runs, so the text at the end may still grow.
    running: bool = false,
    /// Events and notices that came while the text at the end grew. They
    /// show when the next item starts or the run ends, so a reply is not cut.
    held: std.ArrayList(Item) = .empty,

    pub fn init(gpa: std.mem.Allocator) Transcript {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Transcript) void {
        for (self.items.items) |item| item.deinit(self.gpa);
        self.items.deinit(self.gpa);
        for (self.held.items) |item| item.deinit(self.gpa);
        self.held.deinit(self.gpa);
    }

    /// Removes every item.
    pub fn clear(self: *Transcript) void {
        for (self.items.items) |item| item.deinit(self.gpa);
        self.items.clearRetainingCapacity();
        for (self.held.items) |item| item.deinit(self.gpa);
        self.held.clearRetainingCapacity();
        self.running = false;
    }

    /// Shows the events and notices held back by text that grew.
    pub fn release(self: *Transcript) void {
        defer self.held.clearRetainingCapacity();
        self.items.appendSlice(self.gpa, self.held.items) catch {
            for (self.held.items) |item| item.deinit(self.gpa);
        };
    }

    /// Adds an event or a notice, after the text at the end when it grows.
    fn addAside(self: *Transcript, item: Item) void {
        const items = self.items.items;
        const growing = self.running and items.len > 0 and switch (items[items.len - 1]) {
            .assistant, .thinking => true,
            else => false,
        };
        (if (growing) &self.held else &self.items).append(self.gpa, item) catch item.deinit(self.gpa);
    }

    pub fn apply(self: *Transcript, event: protocol.core.Message) void {
        switch (event) {
            .text_delta => |text| self.appendText(.assistant, text),
            .thinking_delta => |text| self.appendThinking(text),
            .tool_call => |call| {
                self.release();
                self.items.insert(self.gpa, self.placeOf(call.parent), .{ .tool = .{
                    .id = call.id,
                    .parent = call.parent,
                    .name = call.name,
                    .call = call.summary,
                    .call_expanded = call.expanded,
                    .reply = call.reply,
                    .open = self.expanded_all,
                    .group_open = self.expanded_all,
                } }) catch event.deinit(self.gpa);
            },
            .tool_start => |start| {
                const tool = self.findToolResult(start.call_id) orelse return event.deinit(self.gpa);
                self.gpa.free(start.call_id);
                freeActions(self.gpa, tool.actions);
                tool.started_ms = start.started_ms;
                tool.actions = start.actions;
            },
            .tool_result => |result| {
                const tool = self.findToolResult(result.call_id) orelse return event.deinit(self.gpa);
                freeActions(self.gpa, tool.actions);
                tool.actions = &.{};
                self.gpa.free(result.call_id);
                tool.summary.deinit(self.gpa);
                tool.expanded.deinit(self.gpa);
                tool.state = if (result.is_error) .failed else .ok;
                tool.summary = result.summary;
                tool.expanded = result.expanded;
            },
            .event => |happened| self.addAside(.{ .event = .{ .source = happened.source, .text = happened.text } }),
            .notice => |notice| self.addAside(.{ .notice = notice }),
            .agent_start => self.running = true,
            .agent_end => {
                self.running = false;
                self.release();
            },
            .response, .selection, .models, .usage, .widget, .activity, .bindings, .actions, .overlay_open, .overlay_update, .overlay_close, .replay_start, .replay_end, .user_message, .queued_prompt, .prompt_start, .prompts_returned => event.deinit(self.gpa),
        }
    }

    /// Where a call goes: after the calls that its parent made so far, or
    /// at the end.
    fn placeOf(self: *const Transcript, parent: ?[]const u8) usize {
        const items = self.items.items;
        const id = parent orelse return items.len;
        var index = items.len;
        while (index > 0) {
            index -= 1;
            switch (items[index]) {
                .tool => |tool| if (std.mem.eql(u8, tool.id, id)) break,
                else => {},
            }
        } else return items.len;
        index += 1;
        while (index < items.len) : (index += 1) switch (items[index]) {
            .tool => |tool| if (tool.parent == null or !std.mem.eql(u8, tool.parent.?, id)) break,
            else => break,
        };
        return index;
    }

    fn appendText(self: *Transcript, comptime tag: std.meta.Tag(Item), text: []const u8) void {
        defer self.gpa.free(text);
        const items = self.items.items;
        if (items.len == 0 or std.meta.activeTag(items[items.len - 1]) != tag) {
            self.release();
            self.items.append(self.gpa, @unionInit(Item, @tagName(tag), .empty)) catch return;
        }
        const last = &self.items.items[self.items.items.len - 1];
        @field(last, @tagName(tag)).appendSlice(self.gpa, text) catch {};
    }

    fn appendThinking(self: *Transcript, text: []const u8) void {
        defer self.gpa.free(text);
        const items = self.items.items;
        if (items.len == 0 or items[items.len - 1] != .thinking) {
            self.release();
            self.items.append(self.gpa, .{ .thinking = .{ .open = self.show_thinking } }) catch return;
        }
        const last = &self.items.items[self.items.items.len - 1];
        last.thinking.text.appendSlice(self.gpa, text) catch {};
    }

    /// Shows or hides every thinking block, and makes later blocks follow.
    pub fn toggleThinking(self: *Transcript) void {
        self.show_thinking = !self.show_thinking;
        for (self.items.items) |*item| switch (item.*) {
            .thinking => |*thinking| thinking.open = self.show_thinking,
            else => {},
        };
    }

    /// Expands or collapses every tool call, and makes later calls follow.
    pub fn toggleExpanded(self: *Transcript) void {
        self.expanded_all = !self.expanded_all;
        for (self.items.items) |*item| switch (item.*) {
            .tool => |*tool| {
                tool.open = self.expanded_all;
                tool.group_open = self.expanded_all;
            },
            else => {},
        };
    }

    /// Opens or closes the group that the call at `head` starts.
    pub fn toggleGroup(self: *Transcript, head: usize) void {
        if (head >= self.items.items.len) return;
        switch (self.items.items[head]) {
            .tool => |*tool| tool.group_open = !tool.group_open,
            else => {},
        }
    }

    /// Where each item shows, by index. An item that is not a call has the
    /// default place.
    pub fn places(self: *const Transcript, arena: std.mem.Allocator) std.mem.Allocator.Error![]const Place {
        const items = self.items.items;
        const out = try arena.alloc(Place, items.len);
        @memset(out, .{});
        const nested = for (items) |item| switch (item) {
            .tool => |tool| if (tool.parent != null) break true,
            else => {},
        } else false;
        if (self.group_calls) {
            self.markGroups(out, true);
            if (nested) {
                self.markGroups(out, false);
            }
        }
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        for (items, out, 0..) |*item, *place, index| {
            const tool = switch (item.*) {
                .tool => |*tool| tool,
                else => continue,
            };
            if (tool.parent) |parent| if (seen.get(parent)) |at| {
                const above = out[at];
                place.depth = above.depth +| 1;
                place.hidden = above.hidden or if (above.group) |group| !group.open else false;
            };
            if (place.group) |group| {
                if (group.open) {
                    place.depth +|= 1;
                } else if (group.head != index) {
                    place.hidden = true;
                }
            }
            if (nested) {
                try seen.put(arena, tool.id, index);
            }
        }
        return out;
    }

    /// Gives the calls of each group their group, for the calls of the
    /// conversation when `top`, else for the calls of subagents.
    fn markGroups(self: *const Transcript, out: []Place, top: bool) void {
        const items = self.items.items;
        var head: usize = 0;
        while (head < items.len) {
            const first = switch (items[head]) {
                .tool => |*tool| if ((tool.parent == null) == top) tool else null,
                else => null,
            } orelse {
                head += 1;
                continue;
            };
            var calls: usize = 1;
            var end = head + 1;
            while (end < items.len) : (end += 1) switch (memberOf(first, items[end])) {
                .member => calls += 1,
                .nested => {},
                .other => break,
            };
            if (calls >= 2) {
                const group: Group = .{ .head = head, .end = end, .open = first.group_open };
                for (out[head..end], items[head..end]) |*place, item| switch (item) {
                    .tool => |tool| if (sameParent(tool.parent, first.parent)) {
                        place.group = group;
                    },
                    else => {},
                };
            }
            head = end;
        }
    }

    /// The calls of `group`, without the calls of subagents among them.
    pub fn groupCalls(self: *const Transcript, arena: std.mem.Allocator, group: Group) std.mem.Allocator.Error![]const *const ToolResult {
        const items = self.items.items;
        const head = &items[group.head].tool;
        var calls: std.ArrayList(*const ToolResult) = .empty;
        for (items[group.head..group.end]) |*item| switch (item.*) {
            .tool => |*tool| if (sameParent(tool.parent, head.parent)) try calls.append(arena, tool),
            else => {},
        };
        return calls.items;
    }

    /// Whether `item` is a call in the group of `tool`, or a call of a
    /// subagent among them.
    fn memberOf(tool: *const ToolResult, item: Item) enum { member, nested, other } {
        const other = switch (item) {
            .tool => |*other| other,
            else => return .other,
        };
        if (sameParent(other.parent, tool.parent)) return if (other.reply == tool.reply) .member else .other;
        // Only the calls of subagents lie between the calls of the conversation.
        return if (tool.parent == null) .nested else .other;
    }

    /// Expands or collapses one tool call.
    pub fn toggleItem(self: *Transcript, index: usize) void {
        if (index >= self.items.items.len) {
            return;
        }
        switch (self.items.items[index]) {
            .tool => |*tool| tool.open = !tool.open,
            .thinking => |*thinking| thinking.open = !thinking.open,
            else => {},
        }
    }

    fn findToolResult(self: *Transcript, call_id: []const u8) ?*ToolResult {
        var index = self.items.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.items.items[index]) {
                .tool => |*tool| if (std.mem.eql(u8, tool.id, call_id)) {
                    return tool;
                },
                else => {},
            }
        }
        return null;
    }

    pub const Thinking = struct {
        text: std.ArrayList(u8) = .empty,
        /// Whether it shows in full or as one short label.
        open: bool,
    };

    pub const Item = union(enum) {
        user: []const u8,
        assistant: std.ArrayList(u8),
        thinking: Thinking,
        tool: ToolResult,
        notice: protocol.core.Notice,
        /// Something that happened, which the model hears as an event.
        event: struct { source: []const u8, text: []const u8 },

        fn deinit(self: Item, gpa: std.mem.Allocator) void {
            switch (self) {
                .user => |text| gpa.free(text),
                .assistant => |text| gpa.free(text.allocatedSlice()),
                .thinking => |thinking| gpa.free(thinking.text.allocatedSlice()),
                .tool => |tool| {
                    gpa.free(tool.id);
                    if (tool.parent) |parent| gpa.free(parent);
                    gpa.free(tool.name);
                    freeActions(gpa, tool.actions);
                    tool.call.deinit(gpa);
                    tool.call_expanded.deinit(gpa);
                    tool.summary.deinit(gpa);
                    tool.expanded.deinit(gpa);
                },
                .notice => |notice| gpa.free(notice.text),
                .event => |event| {
                    gpa.free(event.source);
                    gpa.free(event.text);
                },
            }
        }
    };
};

fn freeActions(gpa: std.mem.Allocator, actions: []const protocol.core.Action) void {
    for (actions) |action| {
        gpa.free(action.name);
        gpa.free(action.label);
    }
    gpa.free(actions);
}

const testing = std.testing;

fn makeCall(gpa: std.mem.Allocator, id: []const u8) !protocol.core.Message {
    return .{ .tool_call = .{ .id = try gpa.dupe(u8, id), .name = try gpa.dupe(u8, "bash"), .summary = try .init(gpa, &.{.{ .text = id }}) } };
}

fn makeResult(gpa: std.mem.Allocator, id: []const u8, summary: []const u8, expanded: []const u8, is_error: bool) !protocol.core.Message {
    return .{ .tool_result = .{
        .call_id = try gpa.dupe(u8, id),
        .is_error = is_error,
        .summary = try .init(gpa, &.{.{ .text = summary }}),
        .expanded = try .init(gpa, &.{.{ .text = expanded }}),
    } };
}

test "text deltas join one assistant item" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "po") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "ng") });

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    try testing.expectEqualStrings("pong", transcript.items.items[0].assistant.items);
}

test "the calls of a subagent go after its call and the calls it made before, and other items go at the end" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "a"));
    transcript.apply(try makeCall(gpa, "b"));
    var first = try makeCall(gpa, "a/1");
    first.tool_call.parent = try gpa.dupe(u8, "a");
    transcript.apply(first);
    var second = try makeCall(gpa, "a/2");
    second.tool_call.parent = try gpa.dupe(u8, "a");
    transcript.apply(second);
    var lost = try makeCall(gpa, "x/1");
    lost.tool_call.parent = try gpa.dupe(u8, "x");
    transcript.apply(lost);
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "done") });

    const items = transcript.items.items;
    try testing.expectEqual(6, items.len);
    try testing.expectEqualStrings("a", items[0].tool.id);
    try testing.expectEqualStrings("a/1", items[1].tool.id);
    try testing.expectEqualStrings("a", items[1].tool.parent.?);
    try testing.expectEqualStrings("a/2", items[2].tool.id);
    try testing.expectEqualStrings("b", items[3].tool.id);
    try testing.expectEqualStrings("x/1", items[4].tool.id);
    try testing.expectEqualStrings("done", items[5].assistant.items);
}

fn replyCall(gpa: std.mem.Allocator, id: []const u8, parent: ?[]const u8, reply: u32) !protocol.core.Message {
    var call = try makeCall(gpa, id);
    call.tool_call.parent = if (parent) |name| try gpa.dupe(u8, name) else null;
    call.tool_call.reply = reply;
    return call;
}

test "the calls of one reply form a group that shows its first call until it opens" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    transcript.apply(try replyCall(gpa, "a", null, 1));
    transcript.apply(try replyCall(gpa, "b", null, 1));
    transcript.apply(try replyCall(gpa, "a/1", "a", 1));
    transcript.apply(try replyCall(gpa, "a/2", "a", 1));
    transcript.apply(try replyCall(gpa, "c", null, 2));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "and") });
    transcript.apply(try replyCall(gpa, "d", null, 2));

    // a, a/1, a/2, b, c, and, d
    const closed: Group = .{ .head = 0, .end = 4, .open = false };
    try testing.expectEqualDeep(Place{ .group = closed }, (try transcript.places(arena))[0]);
    try testing.expectEqualDeep(Place{ .group = .{ .head = 1, .end = 3, .open = false }, .depth = 1, .hidden = true }, (try transcript.places(arena))[1]);
    try testing.expectEqualDeep(Place{ .group = .{ .head = 1, .end = 3, .open = false }, .depth = 1, .hidden = true }, (try transcript.places(arena))[2]);
    try testing.expectEqualDeep(Place{ .group = closed, .hidden = true }, (try transcript.places(arena))[3]);
    // A call alone in its reply, or apart from the others by text, has no group.
    try testing.expectEqualDeep(Place{}, (try transcript.places(arena))[4]);
    try testing.expectEqualDeep(Place{}, (try transcript.places(arena))[5]);
    try testing.expectEqualDeep(Place{}, (try transcript.places(arena))[6]);

    transcript.toggleGroup(0);
    const open: Group = .{ .head = 0, .end = 4, .open = true };
    try testing.expectEqualDeep(Place{ .group = open, .depth = 1 }, (try transcript.places(arena))[0]);
    try testing.expectEqualDeep(Place{ .group = .{ .head = 1, .end = 3, .open = false }, .depth = 2 }, (try transcript.places(arena))[1]);
    try testing.expectEqualDeep(Place{ .group = .{ .head = 1, .end = 3, .open = false }, .depth = 2, .hidden = true }, (try transcript.places(arena))[2]);
    try testing.expectEqualDeep(Place{ .group = open, .depth = 1 }, (try transcript.places(arena))[3]);

    transcript.toggleExpanded();
    try testing.expect((try transcript.places(arena))[1].group.?.open);
    try testing.expect((try transcript.places(arena))[0].group.?.open);
    transcript.toggleExpanded();
    try testing.expect(!(try transcript.places(arena))[0].group.?.open);

    transcript.group_calls = false;
    try testing.expectEqualDeep(Place{}, (try transcript.places(arena))[0]);
    try testing.expectEqualDeep(Place{ .depth = 1 }, (try transcript.places(arena))[1]);
    try testing.expectEqualDeep(Place{}, (try transcript.places(arena))[3]);
}

test "the calls of a subagent nest under its call, and hide while a closed group above hides it" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    transcript.apply(try replyCall(gpa, "a", null, 1));
    transcript.apply(try replyCall(gpa, "b", null, 1));
    transcript.apply(try replyCall(gpa, "a/1", "a", 1));
    transcript.apply(try replyCall(gpa, "a/1/x", "a/1", 1));
    transcript.apply(try replyCall(gpa, "a/1/y", "a/1", 1));

    // a, a/1, a/1/x, a/1/y, b
    const outer: Group = .{ .head = 0, .end = 5, .open = false };
    const inner: Group = .{ .head = 2, .end = 4, .open = false };
    try testing.expectEqualDeep(Place{ .group = outer }, (try transcript.places(arena))[0]);
    try testing.expectEqualDeep(Place{ .depth = 1, .hidden = true }, (try transcript.places(arena))[1]);
    try testing.expectEqualDeep(Place{ .group = inner, .depth = 2, .hidden = true }, (try transcript.places(arena))[2]);
    try testing.expectEqualDeep(Place{ .group = inner, .depth = 2, .hidden = true }, (try transcript.places(arena))[3]);
    try testing.expectEqualDeep(Place{ .group = outer, .hidden = true }, (try transcript.places(arena))[4]);

    transcript.toggleGroup(0);
    const open_outer: Group = .{ .head = 0, .end = 5, .open = true };
    try testing.expectEqualDeep(Place{ .group = open_outer, .depth = 1 }, (try transcript.places(arena))[0]);
    try testing.expectEqualDeep(Place{ .depth = 2 }, (try transcript.places(arena))[1]);
    try testing.expectEqualDeep(Place{ .group = inner, .depth = 3 }, (try transcript.places(arena))[2]);
    try testing.expectEqualDeep(Place{ .group = inner, .depth = 3, .hidden = true }, (try transcript.places(arena))[3]);
    try testing.expectEqualDeep(Place{ .group = open_outer, .depth = 1 }, (try transcript.places(arena))[4]);

    transcript.toggleGroup(2);
    const open_inner: Group = .{ .head = 2, .end = 4, .open = true };
    try testing.expectEqualDeep(Place{ .group = open_inner, .depth = 4 }, (try transcript.places(arena))[2]);
    try testing.expectEqualDeep(Place{ .group = open_inner, .depth = 4 }, (try transcript.places(arena))[3]);
}

test "thinking deltas join their own item" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "th") });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "ink") });
    try testing.expectEqualStrings("think", transcript.items.items[0].thinking.text.items);

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "answer") });
    try testing.expectEqual(@as(usize, 2), transcript.items.items.len);
    try testing.expectEqualStrings("answer", transcript.items.items[1].assistant.items);
}

test "thinking starts folded, a click opens one block, and the key opens every block and those that follow" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "one") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "answer") });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "two") });
    const items = transcript.items.items;
    try testing.expect(!items[0].thinking.open and !items[2].thinking.open);

    transcript.toggleItem(0);
    try testing.expect(items[0].thinking.open and !items[2].thinking.open);

    transcript.toggleThinking();
    try testing.expect(items[0].thinking.open and items[2].thinking.open);
    transcript.toggleItem(2);
    try testing.expect(!items[2].thinking.open);

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "more") });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "three") });
    try testing.expect(transcript.items.items[4].thinking.open);
}

test "a tool result finds its call and sets the state" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    transcript.apply(try makeResult(gpa, "call-1", "exit 0", "output", false));

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(State.ok, tool.state);
    try testing.expectEqualStrings("call-1", tool.call.text);
    try testing.expectEqualStrings("bash", tool.name);
    try testing.expectEqualStrings("exit 0", tool.summary.text);
    try testing.expectEqualStrings("output", tool.expanded.text);
    try testing.expect(!tool.open);
}

test "a started call keeps its start time and its actions until its result, and a start with no call frees its strings" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    try testing.expectEqual(null, transcript.items.items[0].tool.started_ms);
    const actions = try gpa.alloc(protocol.core.Action, 1);
    actions[0] = .{ .name = try gpa.dupe(u8, "stop"), .label = try gpa.dupe(u8, "Stop") };
    transcript.apply(.{ .tool_start = .{ .call_id = try gpa.dupe(u8, "call-1"), .started_ms = 1000, .actions = actions } });
    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(@as(?i64, 1000), tool.started_ms);
    try testing.expectEqualStrings("stop", tool.actions[0].name);

    transcript.apply(try makeResult(gpa, "call-1", "done", "out", false));
    try testing.expectEqual(0, transcript.items.items[0].tool.actions.len);

    transcript.apply(.{ .tool_start = .{ .call_id = try gpa.dupe(u8, "gone"), .started_ms = 1, .actions = try gpa.alloc(protocol.core.Action, 0) } });
}

test "an event is an item of its own, with where it came from" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "working") });
    transcript.apply(.{ .event = .{ .source = try gpa.dupe(u8, "bash"), .text = try gpa.dupe(u8, "job 1 ended") } });
    try testing.expectEqual(2, transcript.items.items.len);
    try testing.expectEqualStrings("bash", transcript.items.items[1].event.source);
    try testing.expectEqualStrings("job 1 ended", transcript.items.items[1].event.text);
}

test "an event or a notice during a reply shows after it, so the reply stays whole" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.agent_start);
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "- one\n") });
    transcript.apply(.{ .event = .{ .source = try gpa.dupe(u8, "bash"), .text = try gpa.dupe(u8, "job 1 ended") } });
    transcript.apply(.{ .notice = .{ .kind = .info, .text = try gpa.dupe(u8, "retrying") } });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "- two") });
    try testing.expectEqual(1, transcript.items.items.len);
    try testing.expectEqualStrings("- one\n- two", transcript.items.items[0].assistant.items);

    transcript.apply(.agent_end);
    try testing.expectEqual(3, transcript.items.items.len);
    try testing.expectEqualStrings("job 1 ended", transcript.items.items[1].event.text);
    try testing.expectEqualStrings("retrying", transcript.items.items[2].notice.text);
}

test "a failed result marks the tool failed and notices are kept" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    transcript.apply(try makeResult(gpa, "call-1", "bad", "bad", true));
    transcript.apply(.{ .notice = .{ .kind = .interrupted, .text = try gpa.dupe(u8, "interrupted") } });

    try testing.expectEqual(State.failed, transcript.items.items[0].tool.state);
    try testing.expectEqual(@as(usize, 2), transcript.items.items.len);
    try testing.expectEqual(protocol.core.Notice.Kind.interrupted, transcript.items.items[1].notice.kind);
}

test "toggling every tool call flips each block and later calls follow" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    transcript.apply(try makeCall(gpa, "call-2"));
    try testing.expect(!transcript.items.items[0].tool.open);
    try testing.expect(!transcript.items.items[1].tool.open);

    transcript.toggleExpanded();
    try testing.expect(transcript.items.items[0].tool.open);
    try testing.expect(transcript.items.items[1].tool.open);

    transcript.apply(try makeCall(gpa, "call-3"));
    try testing.expect(transcript.items.items[2].tool.open);

    transcript.toggleExpanded();
    try testing.expect(!transcript.items.items[0].tool.open);
    try testing.expect(!transcript.items.items[2].tool.open);
}

test "toggling one item leaves the others alone" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "text") });
    transcript.apply(try makeCall(gpa, "call-2"));

    transcript.toggleItem(0);
    try testing.expect(transcript.items.items[0].tool.open);
    try testing.expect(!transcript.items.items[2].tool.open);

    transcript.toggleItem(1);
    try testing.expectEqualStrings("text", transcript.items.items[1].assistant.items);
    transcript.toggleItem(9);
}

test "a result with no call and a repeated result free their strings" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeResult(gpa, "gone", "orphan", "orphan", false));

    transcript.apply(try makeCall(gpa, "call-1"));
    for ([_][]const u8{ "first", "second" }) |text| {
        transcript.apply(try makeResult(gpa, "call-1", text, text, false));
    }

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    try testing.expectEqualStrings("second", transcript.items.items[0].tool.expanded.text);
}

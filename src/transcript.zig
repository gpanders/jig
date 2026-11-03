//! Transcript model owned by the UI thread.

const std = @import("std");
const agent = @import("agent.zig");

pub const State = enum { running, ok, failed };

pub const ToolResult = struct {
    id: []const u8,
    name: []const u8,
    args_json: []const u8,
    state: State = .running,
    /// The text the model sees.
    text: []const u8 = "",
    /// The tool's details, as JSON. Empty when the tool has none.
    details_json: []const u8 = "",
    expanded: bool = false,
};

pub const Notice = struct {
    level: agent.NoticeLevel,
    text: []const u8,
};

pub const Transcript = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,

    pub fn init(gpa: std.mem.Allocator) Transcript {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Transcript) void {
        for (self.items.items) |item| item.deinit(self.gpa);
        self.items.deinit(self.gpa);
    }

    pub fn apply(self: *Transcript, event: agent.Event) void {
        switch (event) {
            .text_delta => |text| self.appendText(.assistant, text),
            .thinking_delta => |text| self.appendText(.thinking, text),
            .tool_call => |call| self.items.append(self.gpa, .{ .tool = .{
                .id = call.id,
                .name = call.name,
                .args_json = call.args_json,
            } }) catch call.deinit(self.gpa),
            .tool_result => |result| {
                const item = self.findToolResult(result.call_id);
                defer self.gpa.free(result.call_id);
                if (item) |tool| {
                    self.gpa.free(tool.text);
                    self.gpa.free(tool.details_json);
                    tool.state = if (result.is_error) .failed else .ok;
                    tool.text = result.text;
                    tool.details_json = result.details_json;
                } else {
                    self.gpa.free(result.text);
                    self.gpa.free(result.details_json);
                }
            },
            .notice => |notice| {
                self.items.append(self.gpa, .{
                    .notice = .{ .level = notice.level, .text = notice.text },
                }) catch self.gpa.free(notice.text);
            },
            .run_start, .run_end => {},
        }
    }

    fn appendText(self: *Transcript, comptime tag: std.meta.Tag(Item), text: []const u8) void {
        const last_index = self.items.items.len;
        if (last_index > 0) {
            const last = &self.items.items[last_index - 1];
            if (std.meta.activeTag(last.*) == tag) {
                const previous = @field(last.*, @tagName(tag));
                const joined = std.mem.concat(self.gpa, u8, &.{ previous, text }) catch {
                    self.gpa.free(text);
                    return;
                };
                self.gpa.free(previous);
                self.gpa.free(text);
                @field(last.*, @tagName(tag)) = joined;
                return;
            }
        }
        self.items.append(self.gpa, @unionInit(Item, @tagName(tag), text)) catch self.gpa.free(text);
    }

    fn findToolResult(self: *Transcript, call_id: []const u8) ?*ToolResult {
        var index = self.items.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.items.items[index]) {
                .tool => |*tool| if (std.mem.eql(u8, tool.id, call_id)) return tool,
                else => {},
            }
        }
        return null;
    }

    pub const Item = union(enum) {
        user: []const u8,
        assistant: []const u8,
        thinking: []const u8,
        tool: ToolResult,
        notice: Notice,

        fn deinit(self: Item, gpa: std.mem.Allocator) void {
            switch (self) {
                .user => |text| gpa.free(text),
                .assistant => |text| gpa.free(text),
                .thinking => |text| gpa.free(text),
                .tool => |tool| {
                    gpa.free(tool.id);
                    gpa.free(tool.name);
                    gpa.free(tool.args_json);
                    gpa.free(tool.text);
                    gpa.free(tool.details_json);
                },
                .notice => |notice| gpa.free(notice.text),
            }
        }
    };
};

const testing = std.testing;

fn makeCall(gpa: std.mem.Allocator, id: []const u8, name: []const u8) !agent.ToolCall {
    return .{
        .id = try gpa.dupe(u8, id),
        .name = try gpa.dupe(u8, name),
        .args_json = try gpa.dupe(u8, "{}"),
    };
}

test "text deltas join one assistant item" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "po") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "ng") });

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    try testing.expectEqualStrings("pong", transcript.items.items[0].assistant);
}

test "thinking deltas join their own item" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "th") });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "ink") });
    try testing.expectEqualStrings("think", transcript.items.items[0].thinking);

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "answer") });
    try testing.expectEqual(@as(usize, 2), transcript.items.items.len);
    try testing.expectEqualStrings("answer", transcript.items.items[1].assistant);
}

test "a tool result finds its call and sets the state" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .tool_call = try makeCall(gpa, "call-1", "bash") });
    transcript.apply(.{ .tool_result = .{
        .call_id = try gpa.dupe(u8, "call-1"),
        .text = try gpa.dupe(u8, "shown"),
        .details_json = try gpa.dupe(u8, "{\"exit\":0}"),
        .is_error = false,
    } });

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(State.ok, tool.state);
    try testing.expectEqualStrings("shown", tool.text);
    try testing.expectEqualStrings("{\"exit\":0}", tool.details_json);
    try testing.expect(!tool.expanded);
}

test "a failed result marks the tool failed and notices are kept" {
    const gpa = testing.allocator;
    var transcript = Transcript.init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .tool_call = try makeCall(gpa, "call-1", "read") });
    transcript.apply(.{ .tool_result = .{
        .call_id = try gpa.dupe(u8, "call-1"),
        .text = try gpa.dupe(u8, "bad"),
        .details_json = try gpa.dupe(u8, ""),
        .is_error = true,
    } });
    transcript.apply(.{ .notice = .{ .level = .interrupted, .text = try gpa.dupe(u8, "interrupted") } });

    try testing.expectEqual(State.failed, transcript.items.items[0].tool.state);
    try testing.expectEqual(@as(usize, 2), transcript.items.items.len);
    try testing.expectEqual(agent.NoticeLevel.interrupted, transcript.items.items[1].notice.level);
}

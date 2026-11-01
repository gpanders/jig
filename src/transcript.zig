//! Transcript model owned by the UI thread.

const std = @import("std");
const agent = @import("agent.zig");

pub const State = enum { running, ok, failed };

pub const Tool = struct {
    id: []const u8,
    name: []const u8,
    args_json: []const u8,
    state: State = .running,
    display: []const u8 = "",
    elapsed_ns: ?u64 = null,
};

pub const Notice = struct {
    level: agent.NoticeLevel,
    text: []const u8,
};

pub const Item = union(enum) {
    user: []const u8,
    assistant_text: []const u8,
    thinking: []const u8,
    tool: Tool,
    notice: Notice,
};

/// Takes ownership of every string in an applied event.
pub const Transcript = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,

    pub fn init(gpa: std.mem.Allocator) Transcript {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Transcript) void {
        for (self.items.items) |item| self.freeItem(item);
        self.items.deinit(self.gpa);
    }

    pub fn apply(self: *Transcript, event: agent.Event) void {
        switch (event) {
            .text_delta => |text| self.appendText(.assistant_text, text),
            .thinking_delta => |text| self.appendText(.thinking, text),
            .tool_call => |call| self.items.append(self.gpa, .{ .tool = .{
                .id = call.id,
                .name = call.name,
                .args_json = call.args_json,
            } }) catch self.freeCall(call),
            .tool_result => |result| {
                self.gpa.free(result.output.text);
                const item = self.findTool(result.call_id);
                if (item) |tool| {
                    self.gpa.free(tool.display);
                    tool.state = if (result.output.is_error) .failed else .ok;
                    tool.display = result.output.display;
                    tool.elapsed_ns = result.output.elapsed_ns;
                } else {
                    self.gpa.free(result.output.display);
                }
                self.gpa.free(result.call_id);
            },
            .notice => |notice| self.items.append(self.gpa, .{ .notice = .{ .level = notice.level, .text = notice.text } }) catch self.gpa.free(notice.text),
            .run_end => {},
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

    fn findTool(self: *Transcript, call_id: []const u8) ?*Tool {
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

    fn freeItem(self: *Transcript, item: Item) void {
        switch (item) {
            .user => |text| self.gpa.free(text),
            .assistant_text => |text| self.gpa.free(text),
            .thinking => |text| self.gpa.free(text),
            .tool => |tool| {
                self.gpa.free(tool.id);
                self.gpa.free(tool.name);
                self.gpa.free(tool.args_json);
                self.gpa.free(tool.display);
            },
            .notice => |notice| self.gpa.free(notice.text),
        }
    }

    fn freeCall(self: *Transcript, tool_call: agent.ToolCall) void {
        self.gpa.free(tool_call.id);
        self.gpa.free(tool_call.name);
        self.gpa.free(tool_call.args_json);
    }
};

const testing = std.testing;

fn dupe(gpa: std.mem.Allocator, text: []const u8) []const u8 {
    return gpa.dupe(u8, text) catch unreachable;
}

fn makeCall(gpa: std.mem.Allocator, id: []const u8, name: []const u8) agent.ToolCall {
    return .{ .id = dupe(gpa, id), .name = dupe(gpa, name), .args_json = dupe(gpa, "{}") };
}

test "text deltas join one assistant item" {
    var transcript = Transcript.init(testing.allocator);
    defer transcript.deinit();

    transcript.apply(.{ .text_delta = dupe(testing.allocator, "po") });
    transcript.apply(.{ .text_delta = dupe(testing.allocator, "ng") });

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    try testing.expectEqualStrings("pong", transcript.items.items[0].assistant_text);
}

test "thinking deltas join their own item" {
    var transcript = Transcript.init(testing.allocator);
    defer transcript.deinit();

    transcript.apply(.{ .thinking_delta = dupe(testing.allocator, "th") });
    transcript.apply(.{ .thinking_delta = dupe(testing.allocator, "ink") });
    try testing.expectEqualStrings("think", transcript.items.items[0].thinking);

    transcript.apply(.{ .text_delta = dupe(testing.allocator, "answer") });
    try testing.expectEqual(@as(usize, 2), transcript.items.items.len);
    try testing.expectEqualStrings("answer", transcript.items.items[1].assistant_text);
}

test "a tool result finds its call and sets the state" {
    var transcript = Transcript.init(testing.allocator);
    defer transcript.deinit();

    transcript.apply(.{ .tool_call = makeCall(testing.allocator, "call-1", "bash") });
    transcript.apply(.{ .tool_result = .{
        .call_id = dupe(testing.allocator, "call-1"),
        .output = .{
            .text = dupe(testing.allocator, "out"),
            .display = dupe(testing.allocator, "shown"),
            .is_error = false,
            .elapsed_ns = 42,
        },
    } });

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(State.ok, tool.state);
    try testing.expectEqualStrings("shown", tool.display);
    try testing.expectEqual(@as(u64, 42), tool.elapsed_ns.?);
}

test "a failed result marks the tool failed and notices are kept" {
    var transcript = Transcript.init(testing.allocator);
    defer transcript.deinit();

    transcript.apply(.{ .tool_call = makeCall(testing.allocator, "call-1", "read") });
    transcript.apply(.{ .tool_result = .{
        .call_id = dupe(testing.allocator, "call-1"),
        .output = .{ .text = dupe(testing.allocator, "bad"), .display = dupe(testing.allocator, "bad"), .is_error = true },
    } });
    transcript.apply(.{ .notice = .{ .level = .interrupted, .text = dupe(testing.allocator, "interrupted") } });

    try testing.expectEqual(State.failed, transcript.items.items[0].tool.state);
    try testing.expectEqual(@as(usize, 2), transcript.items.items.len);
    try testing.expectEqual(agent.NoticeLevel.interrupted, transcript.items.items[1].notice.level);
}

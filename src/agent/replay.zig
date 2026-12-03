//! The messages that replay a session to a UI.

const std = @import("std");

const protocol = @import("../protocol.zig");
const wire = @import("../wire.zig");
const Journal = @import("../Journal.zig");

const Allocator = std.mem.Allocator;

/// Turns the records of `file` into the messages that show them to a UI, in
/// order, and passes each to `sink.send`. The messages own their memory.
pub fn messages(gpa: Allocator, arena: Allocator, file: Journal.File, sink: anytype) !void {
    _ = try messagesSlice(gpa, arena, file, null, null, sink);
}

/// Turns a slice of `file.path` ending before `before` (or the end when null)
/// into UI messages, keeping at most `limit` display records (extended back to
/// the enclosing turn boundary so tool results stay paired with their calls).
/// Returns the next `before` cursor when earlier display records remain, or
/// null when the replay reached the beginning of the history.
pub fn messagesSlice(
    gpa: Allocator,
    arena: Allocator,
    file: Journal.File,
    before: ?u64,
    limit: ?u32,
    sink: anytype,
) !?u64 {
    const end: usize = if (before) |b| @intCast(@min(b, file.path.len)) else file.path.len;
    const start: usize = computeStart(file.path, end, limit);

    var hidden: std.ArrayList([]const u8) = .empty;
    for (file.path[0..end]) |record| {
        if (record != .assistant) continue;
        for (record.assistant.calls) |call| {
            if (call.shown) |shown| {
                if (shown == .nothing) try hidden.append(arena, call.id);
            }
        }
    }

    for (file.path[start..end]) |record| switch (record) {
        .user => |user| sink.send(.{ .user_message = .{ .text = try gpa.dupe(u8, user.text), .time = user.time } }),
        .assistant => |assistant| {
            sink.send(.{ .reply_start = .{ .time = assistant.time } });
            if (assistant.thinking.len > 0) sink.send(.{ .thinking_delta = try gpa.dupe(u8, assistant.thinking) });
            if (assistant.text.len > 0) sink.send(.{ .text_delta = try gpa.dupe(u8, assistant.text) });
            for (assistant.calls) |call| {
                const raw: Journal.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
                const shown = switch (call.shown orelse raw) {
                    .view => |view| view,
                    .nothing => continue,
                };
                sink.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = call.id,
                    .name = shown.name orelse call.name,
                    .summary = shown.summary,
                    .body = shown.body,
                }) });
            }
        },
        .tool_result => |result| {
            for (hidden.items) |id| {
                if (std.mem.eql(u8, id, result.call_id)) break;
            } else sink.send(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), gpa, .{
                .call_id = result.call_id,
                .is_error = result.is_error,
                .summary = result.summary,
                .body = result.body,
                .time = result.time,
            }) });
        },
        .nested_call => |nested| switch (nested.shown) {
            .nothing => {},
            .view => |view| {
                sink.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = nested.call_id,
                    .parent = nested.parent_call_id,
                    .name = view.name orelse nested.name,
                    .summary = view.summary,
                    .body = view.body,
                }) });
                sink.send(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), gpa, .{
                    .call_id = nested.call_id,
                    .is_error = nested.is_error,
                    .summary = nested.summary,
                    .body = nested.body,
                    .time = nested.time,
                    .elapsed_ms = nested.elapsed_ms,
                }) });
            },
        },
        .event => |event| sink.send(.{ .event = try wire.own(@FieldType(protocol.Message, "event"), gpa, .{
            .source = event.source,
            .text = event.text,
            .body = event.body,
        }) }),
        .compaction => |done| sink.send(.{ .compaction = .{
            .tokens_before = done.tokens_before,
            .tokens_after = done.tokens_after,
            .elapsed_ms = done.elapsed_ms,
        } }),
        .selection, .usage, .cwd, .title, .restart => {},
    };

    return if (start > 0) @as(u64, @intCast(start)) else null;
}

fn isDisplayRecord(record: Journal.Record) bool {
    return switch (record) {
        .user, .assistant, .tool_result, .nested_call, .event, .compaction => true,
        .selection, .usage, .cwd, .title, .restart => false,
    };
}

fn isTurnBoundary(record: Journal.Record) bool {
    return switch (record) {
        .user, .assistant, .event, .compaction => true,
        .tool_result, .nested_call, .selection, .usage, .cwd, .title, .restart => false,
    };
}

fn computeStart(path: []const Journal.Record, end: usize, limit: ?u32) usize {
    const max_records = limit orelse return 0;
    if (max_records == 0 or end == 0) return end;

    var idx = end;
    var count: u32 = 0;
    while (idx > 0 and count < max_records) {
        idx -= 1;
        if (isDisplayRecord(path[idx])) count += 1;
    }
    // Extend back to the enclosing turn boundary so tool_result and nested_call
    // records always follow the assistant turn that issued their tool_call.
    while (idx > 0 and !isTurnBoundary(path[idx])) {
        idx -= 1;
    }
    // If only metadata records precede `idx`, start at 0 so the caller gets a null cursor.
    var has_earlier_display = false;
    for (path[0..idx]) |rec| {
        if (isDisplayRecord(rec)) {
            has_earlier_display = true;
            break;
        }
    }
    return if (has_earlier_display) idx else 0;
}

const testing = std.testing;

test "messagesSlice paginates on turn boundaries without orphaning tool results" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = [_]Journal.Record{
        .{ .cwd = .{ .id = 1, .parent = null, .time = 0, .cwd = "/tmp" } },
        .{ .user = .{ .id = 2, .parent = 1, .text = "u1", .time = 1 } },
        .{ .assistant = .{ .id = 3, .parent = 2, .model = "m", .text = "a1", .time = 2 } },
        .{ .user = .{ .id = 4, .parent = 3, .text = "u2", .time = 3 } },
        .{ .assistant = .{
            .id = 5,
            .parent = 4,
            .model = "m",
            .text = "",
            .time = 4,
            .calls = &.{.{ .id = "c1", .name = "read", .args = "{}" }},
        } },
        .{ .tool_result = .{ .id = 6, .parent = 5, .call_id = "c1", .is_error = false, .text = "ok", .time = 5 } },
        .{ .assistant = .{ .id = 7, .parent = 6, .model = "m", .text = "a2", .time = 6 } },
    };
    const file: Journal.File = .{
        .id = "s",
        .path = &path,
        .used = .{},
        .last_request = null,
        .leaf = 7,
        .valid_len = 0,
    };

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try messagesSlice(testing.allocator, arena, file, null, 2, &page1);
    try testing.expectEqual(@as(?u64, 4), cursor1);
    try testing.expectEqual(@as(usize, 5), page1.items.items.len);
    try testing.expectEqual(.reply_start, std.meta.activeTag(page1.items.items[0]));
    try testing.expectEqual(.tool_call, std.meta.activeTag(page1.items.items[1]));
    try testing.expectEqual(.tool_result, std.meta.activeTag(page1.items.items[2]));
    try testing.expectEqual(.reply_start, std.meta.activeTag(page1.items.items[3]));
    try testing.expectEqual(.text_delta, std.meta.activeTag(page1.items.items[4]));

    var page2: Collector = .{ .gpa = testing.allocator };
    defer page2.deinit();
    const cursor2 = try messagesSlice(testing.allocator, arena, file, cursor1, 3, &page2);
    try testing.expectEqual(@as(?u64, null), cursor2);
    try testing.expectEqual(@as(usize, 4), page2.items.items.len);
    try testing.expectEqualStrings("u1", page2.items.items[0].user_message.text);
    try testing.expectEqualStrings("a1", page2.items.items[2].text_delta);
    try testing.expectEqualStrings("u2", page2.items.items[3].user_message.text);
}

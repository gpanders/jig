//! The messages that replay a session to a UI.

const std = @import("std");

const protocol = @import("../protocol.zig");
const wire = @import("../wire.zig");
const Journal = @import("../Journal.zig");

const Allocator = std.mem.Allocator;

/// Turns the records of `file` into the messages that show them to a UI, in
/// order, and passes each to `sink.send`. The messages own their memory.
pub fn messages(gpa: Allocator, arena: Allocator, file: Journal.File, sink: anytype) !void {
    var hidden: std.ArrayList([]const u8) = .empty;
    for (file.path) |record| switch (record) {
        .user => |user| sink.send(.{ .user_message = .{ .text = try gpa.dupe(u8, user.text), .time = user.time } }),
        .assistant => |assistant| {
            sink.send(.{ .reply_start = .{ .time = assistant.time } });
            if (assistant.thinking.len > 0) sink.send(.{ .thinking_delta = try gpa.dupe(u8, assistant.thinking) });
            if (assistant.text.len > 0) sink.send(.{ .text_delta = try gpa.dupe(u8, assistant.text) });
            for (assistant.calls) |call| {
                const raw: Journal.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
                const shown = switch (call.shown orelse raw) {
                    .view => |view| view,
                    .nothing => {
                        try hidden.append(arena, call.id);
                        continue;
                    },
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
}

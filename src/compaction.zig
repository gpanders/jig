//! Compaction: a summary takes the place of the older part of a
//! conversation, so that it goes on when the context is nearly full.

const std = @import("std");
const models = @import("models.zig");
const provider = @import("provider.zig");

const Message = provider.Message;

/// `jig.compaction`.
pub const Settings = struct {
    /// Compact by itself when the context is above the limit.
    auto: bool = true,
    /// The tokens kept free below the context window.
    reserve: u32 = 16384,
    /// The tokens at the end of the conversation that stay word for word.
    keep_recent: u32 = 20000,
    /// The model that writes the summary. Null for the model of the session.
    model: ?[]const u8 = null,
    /// The level of `model`. Null for the level of the session.
    thinking: ?models.Level = null,
    /// Replaces the instructions that ask for the summary.
    prompt: ?[]const u8 = null,
};

/// The limits of `model`: its own fields, else those of `settings`.
pub fn limits(settings: Settings, model: *const models.Entry) struct { reserve: u32, keep_recent: u32 } {
    return .{
        .reserve = model.compaction.reserve orelse settings.reserve,
        .keep_recent = model.compaction.keep_recent orelse settings.keep_recent,
    };
}

/// Whether a context of `tokens` is too full for `model`. Never for a model
/// whose context window is unknown.
pub fn overLimit(settings: Settings, model: *const models.Entry, tokens: u64) bool {
    if (model.context_window == 0) return false;
    const reserve = limits(settings, model).reserve;
    if (reserve >= model.context_window) return true;
    return tokens > model.context_window - reserve;
}

/// A guess at the tokens of a message: four bytes each.
pub fn estimate(message: Message) u64 {
    const bytes: usize = switch (message) {
        .user, .summary => |text| text.len,
        .assistant => |assistant| bytes: {
            var sum = assistant.text.len + assistant.thinking.len;
            for (assistant.tool_calls) |call| sum += call.name.len + call.args_json.len;
            break :bytes sum;
        },
        .tool_result => |result| result.text.len,
        .event => |event| event.source.len + event.text.len,
    };
    return bytes / 4;
}

pub fn estimateAll(messages: []const Message) u64 {
    var sum: u64 = 0;
    for (messages) |message| sum += estimate(message);
    return sum;
}

/// Where to cut `history`: the summary takes the place of the messages before
/// the index, and the messages from it on stay. They hold at least
/// `keep_recent` tokens, and start with a message that is not a tool result,
/// so that each result stays with its call. Null when nothing is before the
/// cut but an earlier summary.
pub fn cut(history: []const Message, keep_recent: u64) ?usize {
    var kept: u64 = 0;
    var index = history.len;
    while (index > 0 and kept < keep_recent) {
        index -= 1;
        kept += estimate(history[index]);
    }
    if (kept < keep_recent) return null;
    while (index > 0 and history[index] == .tool_result) index -= 1;
    if (index == 0) return null;
    if (index == 1 and history[0] == .summary) return null;
    return index;
}

/// What a summary request asks after the conversation.
pub const default_prompt =
    \\Write a summary of the conversation above, so that the work can go on from the summary alone. Do not call a tool; reply with the summary only.
    \\
    \\Use these sections:
    \\
    \\## Goal
    \\## Constraints and preferences
    \\## Done
    \\## In progress
    \\## Decisions
    \\## Next steps
    \\## Files
    \\The paths of the files that were read, and of those that were changed.
    \\
    \\Keep paths, names, commands and error messages exactly as they were. When the conversation starts with an earlier summary, keep what it holds that still matters.
;

/// The text of the request that asks for the summary. `extra` is what the
/// user asked for this time, and may be empty. `arena` owns the result.
pub fn request(arena: std.mem.Allocator, settings: Settings, extra: []const u8) std.mem.Allocator.Error![]const u8 {
    const prompt = settings.prompt orelse default_prompt;
    if (extra.len == 0) return prompt;
    return std.fmt.allocPrint(arena, "{s}\n\nAlso: {s}", .{ prompt, extra });
}

/// The line that tells the user that a conversation was compacted, such as
/// `compacted 182k to 9k tokens`.
pub fn describe(buffer: []u8, before: u64, after: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "compacted {d}k to {d}k tokens", .{ thousands(before), thousands(after) }) catch "compacted";
}

fn thousands(tokens: u64) u64 {
    return (tokens + 500) / 1000;
}

/// What the model reads before a summary.
pub const summary_intro = "The conversation before this point was compacted. This is its summary:\n\n";

const testing = std.testing;

const filler: [400]u8 = @splat('x');

fn sized(comptime tag: std.meta.Tag(Message), bytes: usize) Message {
    const text = filler[0..bytes];
    return switch (tag) {
        .user => .{ .user = text },
        .summary => .{ .summary = text },
        .tool_result => .{ .tool_result = .{ .call_id = "c", .text = text } },
        .assistant => .{ .assistant = .{ .text = text, .tool_calls = &.{} } },
        .event => .{ .event = .{ .source = "", .text = text } },
    };
}

test "a cut keeps at least the recent tokens and starts at a message that is not a tool result" {
    const history = [_]Message{
        sized(.user, 400),
        sized(.assistant, 400),
        sized(.tool_result, 400),
        sized(.assistant, 40),
        sized(.tool_result, 400),
        sized(.tool_result, 400),
    };
    // 200 tokens reach back into the second result, so the cut moves back to its call.
    try testing.expectEqual(@as(?usize, 3), cut(&history, 200));
    try testing.expectEqual(@as(?usize, 3), cut(&history, 210));
    // The first prompt is never kept alone: something must be before the cut.
    try testing.expectEqual(@as(?usize, 1), cut(&history, 400));
    try testing.expectEqual(@as(?usize, null), cut(&history, 600));
}

test "a cut needs more than an earlier summary before it" {
    const history = [_]Message{ sized(.summary, 400), sized(.user, 400), sized(.assistant, 400) };
    try testing.expectEqual(@as(?usize, 2), cut(&history, 100));
    try testing.expectEqual(@as(?usize, null), cut(&history, 200));
}

test "per-model compaction limits override defaults while unknown window skips compaction" {
    const settings: Settings = .{ .reserve = 100 };
    var model: models.Entry = .{ .name = "m", .id = "m", .provider = "p", .max_output = 0, .context_window = 1000 };
    try testing.expect(!overLimit(settings, &model, 900));
    try testing.expect(overLimit(settings, &model, 901));
    model.compaction.reserve = 500;
    try testing.expect(overLimit(settings, &model, 501));
    model.context_window = 0;
    try testing.expect(!overLimit(settings, &model, 1 << 40));
}

test "a request adds what the user asked to the instructions" {
    try testing.expectEqualStrings(default_prompt, try request(testing.allocator, .{}, ""));
    const text = try request(testing.allocator, .{ .prompt = "Sum up." }, "Keep the test names.");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Sum up.\n\nAlso: Keep the test names.", text);
}

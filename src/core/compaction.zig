//! Compaction: a summary takes the place of the older part of a
//! conversation, so that it goes on when the context is nearly full.

const std = @import("std");

const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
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
    thinking: ?protocol.Level = null,
    /// Replaces the instructions that ask for the summary.
    prompt: ?[]const u8 = null,
};

/// The limits of `model`: its own fields, else those of `settings`. For a known
/// context window, `reserve` is at most half of the window, and `keep_recent`
/// at most half of the rest.
pub fn limits(settings: Settings, model: *const models.Entry) struct { reserve: u32, keep_recent: u32 } {
    const reserve = model.compaction.reserve orelse settings.reserve;
    const keep_recent = model.compaction.keep_recent orelse settings.keep_recent;
    const window = model.context_window;
    if (window == 0) return .{ .reserve = reserve, .keep_recent = keep_recent };
    const reserve_capped = @min(reserve, window / 2);
    return .{
        .reserve = reserve_capped,
        .keep_recent = @min(keep_recent, (window - reserve_capped) / 2),
    };
}

/// Whether a context of `tokens` is too full for `model`. Never for a model
/// whose context window is unknown.
pub fn overLimit(settings: Settings, model: *const models.Entry, tokens: u64) bool {
    if (model.context_window == 0) return false;
    return tokens > model.context_window - limits(settings, model).reserve;
}

/// Rough token estimate per attached image when computing context size.
const tokens_per_image: u64 = 1200;

/// A guess at the tokens of a message: four bytes each, plus a flat estimate per image.
pub fn estimate(message: Message) u64 {
    const bytes: usize, const image_count: usize = switch (message) {
        .user => |prompt| blk: {
            var sum = prompt.text.len;
            for (prompt.occurrences) |occ| {
                if (occ.payload >= prompt.payloads.len) continue;
                switch (prompt.payloads[occ.payload]) {
                    .paste => |text| {
                        sum += text.len;
                        if (occ.range) |range| sum -|= (range.end - range.start);
                    },
                    .reference, .image => {},
                }
            }
            for (prompt.payloads) |payload| switch (payload) {
                .reference => |ref| sum += ref.content.textBytes(),
                .image, .paste => {},
            };
            break :blk .{ sum, prompt.imageCount() };
        },
        .summary => |text| .{ text.len, 0 },
        .assistant => |assistant| blk: {
            var sum = assistant.text.len + assistant.thinking.len;
            for (assistant.tool_calls) |call| sum += call.name.len + call.args_json.len;
            break :blk .{ sum, 0 };
        },
        .tool_result => |result| .{ result.text.len, result.images.len },
        .post => |post| blk: {
            var sum: usize = 0;
            for (post.parts()) |part| sum += part.len;
            if (post.content) |value| {
                break :blk .{ sum - post.text.len + value.textBytes(), value.imageCount() };
            }
            break :blk .{ sum, 0 };
        },
    };
    return bytes / 4 + @as(u64, image_count) * tokens_per_image;
}

pub fn estimateAll(messages: []const Message) u64 {
    var sum: u64 = 0;
    for (messages) |message| sum += estimate(message);
    return sum;
}

/// Returns the split index in `history` for compaction: messages before it are
/// summarized while messages from it onward stay intact (keeping at least one
/// message and `keep_recent` tokens, and starting on a non-tool-result message). Returns
/// null if only a prior summary precedes the cut.
pub fn cut(history: []const Message, keep_recent: u64) ?usize {
    var kept: u64 = 0;
    var index = history.len;
    while (index > 0 and (kept < keep_recent or index == history.len)) {
        index -= 1;
        kept += estimate(history[index]);
    }
    if (kept < keep_recent or index == history.len) return null;
    while (index > 0 and history[index] == .tool_result) index -= 1;
    if (index == 0) return null;
    if (index == 1 and history[0] == .summary) return null;
    return index;
}

/// Default prompt appended after the conversation to request a summary.
pub const default_prompt =
    \\Write a summary of the conversation above, so that the work can go on from the summary alone.
    \\Do not call a tool; reply with the summary only.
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
    \\Keep paths, names, commands and error messages exactly as they were. When the conversation
    \\starts with an earlier summary, keep what it holds that still matters.
;

/// Builds the compaction prompt text in `arena`, appending optional user
/// `extra` instructions.
pub fn request(arena: std.mem.Allocator, settings: Settings, extra: []const u8) std.mem.Allocator.Error![]const u8 {
    const prompt = settings.prompt orelse default_prompt;
    if (extra.len == 0) return prompt;
    return arena.print("{s}\n\nAlso: {s}", .{ prompt, extra });
}

const testing = std.testing;

const filler: [400]u8 = @splat('x');

fn sized(comptime tag: std.meta.Tag(Message), bytes: usize) Message {
    const text = filler[0..bytes];
    return switch (tag) {
        .user => .{ .user = .{ .text = text } },
        .summary => .{ .summary = text },
        .tool_result => .{ .tool_result = .{ .call_id = "c", .text = text } },
        .assistant => .{ .assistant = .{ .text = text, .tool_calls = &.{} } },
        .post => .{ .post = .{ .text = text } },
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
    try testing.expectEqual(3, cut(&history, 0));
    try testing.expectEqual(null, cut(&.{}, 0));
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

test "compaction leaves a context below the limit for every window size" {
    for ([_]u32{ 1, 1000, 8192, 16384, 32768, 200_000 }) |window| {
        const model: models.Entry = .{
            .name = "m",
            .id = "m",
            .provider = "p",
            .max_output = 0,
            .context_window = window,
            .compaction = .{ .reserve = 1 << 20, .keep_recent = 1 << 20 },
        };
        for ([_]models.Entry{ model, blk: {
            var defaults = model;
            defaults.compaction = .{};
            break :blk defaults;
        } }) |entry| {
            try testing.expect(!overLimit(.{}, &entry, window / 2));
            try testing.expect(!overLimit(.{}, &entry, limits(.{}, &entry).keep_recent));
        }
    }
    const large: models.Entry = .{
        .name = "m",
        .id = "m",
        .provider = "p",
        .max_output = 0,
        .context_window = 200_000,
    };
    try testing.expectEqual(16384, limits(.{}, &large).reserve);
    try testing.expectEqual(20000, limits(.{}, &large).keep_recent);
}

test "a request adds what the user asked to the instructions" {
    try testing.expectEqualStrings(default_prompt, try request(testing.allocator, .{}, ""));
    const text = try request(testing.allocator, .{ .prompt = "Sum up." }, "Keep the test names.");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Sum up.\n\nAlso: Keep the test names.", text);
}

test "estimate counts post content once" {
    const text = "12345678";
    const plain = estimate(.{ .post = .{ .text = text } });
    try testing.expectEqual(plain, estimate(.{ .post = .{ .text = text, .content = .{ .text = text } } }));
}

test "estimate counts deduplicated reference text, paste delta, and mixed images" {
    const img: content.Image = .{ .media_type = "image/png", .data = "aGk=" };
    const msg: Message = .{ .user = .{
        .text = "12345678",
        .occurrences = &.{
            .{ .range = .{ .start = 0, .end = 4 }, .payload = 0 },
            .{ .range = .{ .start = 4, .end = 6 }, .payload = 1 },
            .{ .range = .{ .start = 6, .end = 8 }, .payload = 1 },
            .{ .range = null, .payload = 2 },
        },
        .payloads = &.{
            .{ .paste = "123456789012" },
            .{ .reference = .{
                .provider = "task",
                .value = "a",
                .display = "#a",
                .content = .{ .text = "1234567890123456" },
            } },
            .{ .image = img },
            .{ .reference = .{
                .provider = "file",
                .value = "b.png",
                .display = "@b.png",
                .content = .{ .image = img },
            } },
        },
    } };
    try testing.expectEqual(@as(u64, (8 + 8 + 16) / 4 + 2 * tokens_per_image), estimate(msg));
}

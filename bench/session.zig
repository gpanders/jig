//! Writes synthetic sessions shaped like real ones: many short turns of
//! thinking and tool calls, mostly bash, with some Markdown replies.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../src/protocol/content.zig");
const Journal = @import("../src/session/Journal.zig");

/// A session id of the shape jig writes.
pub const id = "20260102T030405-0123abcd";
const model = "bench/model";
const start_ms: i64 = 1_790_000_000_000;

/// Real source text, cut into the files that read calls return.
const source = @embedFile("../src/tui/transcript.zig");

const words = [_][]const u8{
    "the",   "call",    "result",  "agent", "loop",   "session", "check", "test",   "file",   "value",
    "first", "returns", "because", "after", "before", "change",  "error", "buffer", "screen", "row",
};

pub const Options = struct {
    /// Compacts the session each time this many turns pass.
    compact_every_turns: ?u32 = null,
};

/// Writes a session of about `bytes` bytes into `dir`.
pub fn write(gpa: Allocator, io: std.Io, dir: std.Io.Dir, bytes: usize, options: Options) !void {
    var journal: Journal = undefined;
    try journal.create(io, dir, id, "/work");
    defer journal.close();
    var prng: std.Random.DefaultPrng = .init(0x6a1a);
    const random = prng.random();

    var turn: u32 = 0;
    while (turn % 64 != 0 or (try dir.statFile(io, id ++ Journal.extension, .{})).size < bytes) : (turn += 1) {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const time = start_ms + @as(i64, turn) * 20_000;

        if (options.compact_every_turns) |every| if (turn > 0 and turn % every == 0) {
            _ = try journal.compaction(try prose(arena, random, 200), 4, 100_000, 2_000, model, null);
        };
        if (turn % 40 == 0) {
            const text = try prose(arena, random, 20 + random.uintLessThan(usize, 60));
            _ = try journal.user(.{ .text = text }, time);
        }

        const call_id = try arena.print("call-{d}", .{turn});
        const call = try toolCall(arena, random);
        const thinking = try prose(arena, random, 30 + random.uintLessThan(usize, 120));
        const reply = if (random.uintLessThan(u8, 6) == 0) try markdown(arena, random) else "";
        _ = try journal.assistant(model, .{
            .text = reply,
            .thinking = thinking,
            .tool_calls = &.{.{ .id = call_id, .name = call.name, .args_json = call.args }},
        }, &.{.{ .view = call.shown }}, time);
        try journal.usage(model, .{ .input = 40_000, .output = 300, .cache_read = 38_000 });
        const parts = try content.splitForModel(arena, call.result, &.{}, call.body);
        _ = try journal.toolResult(call_id, false, call.summary, parts, time + 1_000);
    }
}

const Call = struct {
    name: []const u8,
    args: []const u8,
    shown: Journal.Assistant.View,
    result: []const u8,
    summary: content.Block,
    body: content.Body,
};

fn toolCall(arena: Allocator, random: std.Random) !Call {
    const kind = random.uintLessThan(u8, 20);
    if (kind < 14) {
        const command = try arena.print("cd /work && zig build test -Dtest-filter=\"{s}\" 2>&1 | tail -{d}", .{
            try prose(arena, random, 4),
            10 + random.uintLessThan(u8, 40),
        });
        const output = try lines(arena, random, 10 + random.uintLessThan(usize, 50));
        const args = try std.json.Stringify.valueAlloc(arena, .{ .command = command }, .{});
        return .{
            .name = "bash",
            .args = args,
            .shown = .{
                .summary = try .init(arena, &.{.{ .text = command }}),
                .body = try arena.dupe(content.Part, &.{try content.textPart(arena, "text/x-shellscript", command)}),
            },
            .result = output,
            .summary = try .init(arena, &.{.{ .text = "0.81s", .style = .{ .role = .muted } }}),
            .body = try content.plainBody(arena, output),
        };
    }
    if (kind < 17) {
        const start = random.uintLessThan(usize, source.len - 8_000);
        const line_start = (std.mem.findScalarPos(u8, source, start, '\n') orelse 0) + 1;
        const end = std.mem.findScalarPos(u8, source, line_start + 4_000, '\n') orelse source.len;
        const text = source[line_start..end];
        var numbered: std.ArrayList(u8) = .empty;
        var source_lines = std.mem.splitScalar(u8, text, '\n');
        var number: usize = 1;
        while (source_lines.next()) |line| : (number += 1) try numbered.print(arena, "{d}│ {s}\n", .{ number, line });
        const args = try std.json.Stringify.valueAlloc(arena, .{ .path = "src/tui/transcript.zig" }, .{});
        return .{
            .name = "read",
            .args = args,
            .shown = .{ .summary = try .init(arena, &.{.{ .text = "src/tui/transcript.zig" }}) },
            .result = numbered.items,
            .summary = try .init(arena, &.{.{ .text = "120 lines", .style = .{ .role = .muted } }}),
            .body = try arena.dupe(content.Part, &.{try content.filePart(
                arena,
                .{ .path = "/work/src/tui/transcript.zig", .start = 1 },
                text,
            )}),
        };
    }
    const old = try lines(arena, random, 4);
    const new = try lines(arena, random, 5);
    const args = try std.json.Stringify.valueAlloc(arena, .{
        .path = "src/tui/transcript.zig",
        .edits = &.{.{ .old = old, .new = new }},
    }, .{});
    var diff: std.ArrayList(u8) = .empty;
    try diff.appendSlice(arena, "@@ -10,4 +10,5 @@\n");
    var old_lines = std.mem.splitScalar(u8, old, '\n');
    while (old_lines.next()) |line| try diff.print(arena, "-{s}\n", .{line});
    var new_lines = std.mem.splitScalar(u8, new, '\n');
    while (new_lines.next()) |line| try diff.print(arena, "+{s}\n", .{line});
    var part = try content.diffPart(arena, diff.items);
    part.file = .{ .path = "/work/src/tui/transcript.zig" };
    return .{
        .name = "edit",
        .args = args,
        .shown = .{ .summary = try .init(arena, &.{.{ .text = "src/tui/transcript.zig" }}) },
        .result = "edited src/tui/transcript.zig",
        .summary = try .init(arena, &.{.{ .text = "+5 -4", .style = .{ .role = .muted } }}),
        .body = try arena.dupe(content.Part, &.{part}),
    };
}

fn prose(arena: Allocator, random: std.Random, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |index| {
        if (index > 0) try out.append(arena, if (random.uintLessThan(u8, 12) == 0) '.' else ' ');
        try out.appendSlice(arena, words[random.uintLessThan(usize, words.len)]);
    }
    return out.items;
}

fn lines(arena: Allocator, random: std.Random, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |index| {
        if (index > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, try prose(arena, random, 3 + random.uintLessThan(usize, 10)));
    }
    return out.items;
}

fn markdown(arena: Allocator, random: std.Random) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "## {s}\n\n{s}.\n\n", .{ try prose(arena, random, 3), try prose(arena, random, 40) });
    for (0..3 + random.uintLessThan(usize, 4)) |_| try out.print(arena, "- `{s}`: {s}\n", .{
        words[random.uintLessThan(usize, words.len)],
        try prose(arena, random, 12),
    });
    try out.print(arena, "\n```zig\n{s}\n```\n\n{s}.\n", .{ source[0..400], try prose(arena, random, 30) });
    return out.items;
}

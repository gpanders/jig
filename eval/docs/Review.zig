//! A model's review of the transcript of one trial.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Session = @import("../Session.zig");
const Str = Session.Str;

const Review = @This();

test "a review must answer each question and cite steps of the transcript" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const text =
        \\```json
        \\{"found":{"yes":true,"why":"w","steps":[1]},"one_reading":{"yes":true,"why":"w","steps":[1]},
        \\"first_version":{"yes":true,"why":"w","steps":[2]},"tested":{"yes":true,"why":"w","steps":[2]},
        \\"tests_passed":{"yes":false,"why":"w","steps":[2]},
        \\"wrong_guesses":[{"guess":"g","actual":"a","steps":[3]}],"summary":"s"}
        \\```
    ;
    const review = try parse(a, text, 3);
    try std.testing.expect(!review.tests_passed.yes);
    try std.testing.expectEqualStrings("g", review.wrong_guesses[0].guess);
    try std.testing.expectError(error.UnknownStep, parse(a, text, 2));
    const uncited = try std.mem.replaceOwned(u8, a, text, "[1]", "[]");
    try std.testing.expectError(error.NoCitation, parse(a, uncited, 3));
    try std.testing.expectError(error.BadReview, parse(a, "The agent did well.", 3));
    try std.testing.expectError(error.BadReview, parse(a, "{\"summary\":\"s\"}", 3));
}

test "a transcript numbers the steps and cuts long results" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const long = try std.mem.replaceOwned(u8, a, &@as([5000]u8, @splat('x')), "x", "é");
    const session: Session = .{
        .steps = &.{
            .{ .id = 1, .model = "m", .time = 1000, .thinking = "look first" },
            .{ .id = 2, .model = "m", .time = 4000, .text = "finished" },
        },
        .calls = &.{.{ .id = "c", .name = "bash", .step = 0, .args = "{}", .text = long, .failed = true }},
    };
    const text = try transcript(a, &session);
    try std.testing.expect(std.mem.find(u8, text, "## Step 1 (0 s)") != null);
    try std.testing.expect(std.mem.find(u8, text, "look first") != null);
    try std.testing.expect(std.mem.find(u8, text, "bytes cut") != null);
    try std.testing.expect(std.mem.find(u8, text, "failed") != null);
    try std.testing.expect(std.mem.find(u8, text, "## Step 2 (3 s)") != null);
    try std.testing.expect(text.len < 8000);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
}

pub const Answer = struct { yes: bool, why: Str, steps: []const u32 };
pub const Guess = struct { guess: Str, actual: Str, steps: []const u32 };

found: Answer,
one_reading: Answer,
first_version: Answer,
tested: Answer,
tests_passed: Answer,
wrong_guesses: []const Guess,
summary: Str,

/// Reads the review in a model's reply about a transcript with `steps` steps.
pub fn parse(a: Allocator, reply: Str, steps: usize) error{ OutOfMemory, BadReview, NoCitation, UnknownStep }!Review {
    const start = std.mem.findScalar(u8, reply, '{') orelse return error.BadReview;
    const end = std.mem.findScalarLast(u8, reply, '}') orelse return error.BadReview;
    if (end < start) return error.BadReview;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const review = std.json.parseFromSliceLeaky(Review, a, reply[start .. end + 1], options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadReview,
    };
    inline for (@typeInfo(Review).@"struct".field_names) |field| {
        if (@FieldType(Review, field) == Answer) try checkSteps(@field(review, field).steps, steps);
    }
    for (review.wrong_guesses) |guess| try checkSteps(guess.steps, steps);
    return review;
}

fn checkSteps(cited: []const u32, steps: usize) error{ NoCitation, UnknownStep }!void {
    if (cited.len == 0) return error.NoCitation;
    for (cited) |step| if (step == 0 or step > steps) return error.UnknownStep;
}

/// The session as text, with steps numbered from 1.
pub fn transcript(a: Allocator, session: *const Session) !Str {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    for (session.steps, 0..) |step, i| {
        const seconds = @divFloor(step.time - session.steps[0].time, std.time.ms_per_s);
        try w.print("\n## Step {d} ({d} s)\n", .{ i + 1, seconds });
        if (step.thinking.len > 0) try section(w, "Thinking", step.thinking, 3000);
        if (step.text.len > 0) try section(w, "Text", step.text, 3000);
        for (session.calls) |call| {
            if (call.step != i) continue;
            try section(w, call.name, call.args, 6000);
            try section(w, if (call.failed == true) "Result (failed)" else "Result", call.text, 3000);
        }
    }
    return out.written();
}

fn section(w: *std.Io.Writer, name: Str, text: Str, limit: usize) !void {
    try w.print("\n### {s}\n", .{name});
    if (text.len <= limit) return w.print("{s}\n", .{text});
    var head = limit / 2;
    while (isContinuation(text[head])) head -= 1;
    var tail = text.len - limit / 2;
    while (tail < text.len and isContinuation(text[tail])) tail += 1;
    try w.print("{s}\n[... {d} bytes cut ...]\n{s}\n", .{ text[0..head], tail - head, text[tail..] });
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

//! Request encoding and response parsing for APIs that answer typed questions
//! about an input with probabilities.

const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const models = @import("models.zig");
const provider = @import("provider.zig");

pub const ParseError = error{ InvalidResponse, OutOfMemory };

/// Writes the JSON body of `request` in its model's shape.
pub fn writeBody(
    writer: *std.Io.Writer,
    request: provider.ClassifyApiRequest,
) std.Io.Writer.Error!void {
    std.debug.assert(request.input.len > 0);
    std.debug.assert(request.model.shape.kind() == .classifier);
    const gemini = request.model.shape == .gemini_decisions;
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("model");
    try json.write(request.model.id[if (std.mem.findScalarLast(u8, request.model.id, '/')) |at| at + 1 else 0..]);
    try json.objectField(if (gemini) "input" else "state");
    if (gemini and request.input[0] != '"') {
        try json.write(request.input);
    } else {
        try json.print("{s}", .{request.input});
    }
    try json.objectField("questions");
    try json.beginObject();
    for (request.questions) |question| {
        try json.objectField(question.name);
        try writeQuestion(&json, question, gemini);
    }
    try json.endObject();
    try json.endObject();
}

fn writeQuestion(json: *std.json.Stringify, question: provider.Question, gemini: bool) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("type");
    try json.write(switch (question.kind) {
        .yesno => "noul",
        .choice => "choice",
        .rating => "score",
    });
    try json.objectField("instructions");
    try json.write(question.prompt);
    switch (question.kind) {
        .yesno => |criteria| if (criteria.yes != null or criteria.no != null) {
            try json.objectField("criteria");
            try json.beginObject();
            if (criteria.yes) |text| {
                try json.objectField(if (gemini) "true_description" else "true");
                try json.write(text);
            }
            if (criteria.no) |text| {
                try json.objectField(if (gemini) "false_description" else "false");
                try json.write(text);
            }
            try json.endObject();
        },
        .choice => |options| {
            try json.objectField("criteria");
            try json.beginObject();
            for (options) |option| {
                try json.objectField(option.name);
                if (option.description == null and gemini) try json.write("") else try json.write(option.description);
            }
            try json.endObject();
        },
        .rating => |levels| {
            try json.objectField("criteria");
            try json.write(levels);
        },
    }
    try json.endObject();
}

/// Parses the answers to `questions`, in the same order, into `arena`. Accepts
/// the response itself or the `result` field of Cloudflare's API.
pub fn parseResponse(
    arena: Allocator,
    questions: []const provider.Question,
    raw: []const u8,
) ParseError!provider.Classification {
    const root = std.json.parseFromSliceLeaky(Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    const body = if (field(root, "answers") != null) root else field(root, "result") orelse
        return error.InvalidResponse;
    const given = field(body, "answers") orelse return error.InvalidResponse;
    const answers = try arena.alloc(provider.Answer, questions.len);
    for (questions, answers) |question, *answer| {
        const value = field(given, question.name) orelse return error.InvalidResponse;
        answer.* = .{ .name = question.name, .value = try parseAnswer(arena, question, value) };
    }
    const usage = field(body, "usage") orelse .null;
    return .{ .answers = answers, .usage = .{
        .input = count(usage, "input_tokens") orelse count(usage, "total_input_tokens") orelse 0,
        .output = count(usage, "output_tokens") orelse count(usage, "total_output_tokens") orelse 0,
    } };
}

fn parseAnswer(arena: Allocator, question: provider.Question, value: Value) ParseError!provider.Answer.Value {
    switch (question.kind) {
        .yesno => return .{ .yesno = try number(value, "noul") },
        .choice => |options| {
            const chosen = field(value, "choice") orelse return error.InvalidResponse;
            if (chosen != .string) return error.InvalidResponse;
            const given = field(value, "probabilities") orelse return error.InvalidResponse;
            const probabilities = try arena.alloc(provider.Answer.Probability, options.len);
            var found: ?[]const u8 = null;
            for (options, probabilities) |option, *probability| {
                probability.* = .{ .name = option.name, .value = try number(given, option.name) };
                if (std.mem.eql(u8, option.name, chosen.string)) found = option.name;
            }
            return .{ .choice = .{
                .name = found orelse return error.InvalidResponse,
                .probabilities = probabilities,
                .confidence = try number(value, "confidence"),
            } };
        },
        .rating => |levels| {
            const given = field(value, "probabilities") orelse return error.InvalidResponse;
            const probabilities = try arena.alloc(f64, levels.len);
            for (probabilities, 0..) |*probability, index| {
                var buffer: [20]u8 = undefined;
                const key = std.mem.print(&buffer, "{d}", .{index}) catch unreachable;
                probability.* = try number(given, key);
            }
            return .{ .rating = .{
                .score = try number(value, "score") + 1,
                .probabilities = probabilities,
                .confidence = try number(value, "confidence"),
            } };
        },
    }
}

fn field(value: Value, name: []const u8) ?Value {
    return if (value == .object) value.object.get(name) else null;
}

fn number(value: Value, name: []const u8) error{InvalidResponse}!f64 {
    return switch (field(value, name) orelse return error.InvalidResponse) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        else => error.InvalidResponse,
    };
}

fn count(value: Value, name: []const u8) ?u64 {
    const found = field(value, name) orelse return null;
    return if (found == .integer) std.math.cast(u64, found.integer) else null;
}

const testing = std.testing;

const test_questions = [_]provider.Question{
    .{ .name = "impact", .prompt = "How severe?", .kind = .{ .rating = &.{ "None", "Major" } } },
    .{ .name = "route", .prompt = "Where?", .kind = .{ .choice = &.{
        .{ .name = "drop" },
        .{ .name = "wake", .description = "Act now" },
    } } },
    .{ .name = "sure", .prompt = "Sure?", .kind = .{ .yesno = .{} } },
    .{ .name = "urgent", .prompt = "Urgent?", .kind = .{ .yesno = .{ .yes = "Today", .no = "Later" } } },
};

fn expectBody(expected: []const u8, shape: models.Shape, id: []const u8, input: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const model: models.Entry = .{ .name = "m", .id = id, .provider = "p", .shape = shape, .max_output = 0 };
    try writeBody(&out.writer, .{ .model = &model, .input = input, .questions = &test_questions });
    try testing.expectEqualStrings(expected, out.written());
}

test "a system_one body holds the state and one typed question for each question" {
    try expectBody(
        "{\"model\":\"clef-2\",\"state\":{\"a\":1},\"questions\":{" ++
            "\"impact\":{\"type\":\"score\",\"instructions\":\"How severe?\",\"criteria\":[\"None\",\"Major\"]}," ++
            "\"route\":{\"type\":\"choice\",\"instructions\":\"Where?\"," ++
            "\"criteria\":{\"drop\":null,\"wake\":\"Act now\"}}," ++
            "\"sure\":{\"type\":\"noul\",\"instructions\":\"Sure?\"}," ++
            "\"urgent\":{\"type\":\"noul\",\"instructions\":\"Urgent?\"," ++
            "\"criteria\":{\"true\":\"Today\",\"false\":\"Later\"}}}}",
        .system_one,
        "@cf/cloudflare/clef-2",
        "{\"a\":1}",
    );
}

test "a gemini_decisions body holds the input as text" {
    try expectBody(
        "{\"model\":\"gemini-decision-2\",\"input\":\"{\\\"a\\\":1}\",\"questions\":{" ++
            "\"impact\":{\"type\":\"score\",\"instructions\":\"How severe?\",\"criteria\":[\"None\",\"Major\"]}," ++
            "\"route\":{\"type\":\"choice\",\"instructions\":\"Where?\"," ++
            "\"criteria\":{\"drop\":\"\",\"wake\":\"Act now\"}}," ++
            "\"sure\":{\"type\":\"noul\",\"instructions\":\"Sure?\"}," ++
            "\"urgent\":{\"type\":\"noul\",\"instructions\":\"Urgent?\"," ++
            "\"criteria\":{\"true_description\":\"Today\",\"false_description\":\"Later\"}}}}",
        .gemini_decisions,
        "gemini-decision-2",
        "{\"a\":1}",
    );
}

const test_answers =
    \\{"answers":{"urgent":{"type":"noul","noul":0.9},"sure":{"type":"noul","noul":1},
    \\"route":{"type":"choice","choice":"wake","probabilities":{"wake":0.75,"drop":0.25},"confidence":0.5},
    \\"impact":{"type":"score","score":0.8,"probabilities":{"0":0.2,"1":0.8},"confidence":0.6}},
;

test "answers follow the order of the questions and scores start at 1" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        test_answers ++ "\"usage\":{\"input_tokens\":30,\"output_tokens\":2}}",
        test_answers ++ "\"usage\":{\"total_input_tokens\":30,\"total_output_tokens\":2}}",
        "{\"success\":true,\"result\":" ++ test_answers ++ "\"usage\":{\"input_tokens\":30,\"output_tokens\":2}}}",
    }) |raw| {
        const parsed = try parseResponse(arena, &test_questions, raw);
        try testing.expectEqual(30, parsed.usage.input);
        try testing.expectEqual(2, parsed.usage.output);
        const rating = parsed.answers[0].value.rating;
        try testing.expectEqual(1.8, rating.score);
        try testing.expectEqualSlices(f64, &.{ 0.2, 0.8 }, rating.probabilities);
        const choice = parsed.answers[1].value.choice;
        try testing.expectEqualStrings("wake", choice.name);
        try testing.expectEqual(0.25, choice.probabilities[0].value);
        try testing.expectEqual(0.5, choice.confidence);
        try testing.expectEqual(1, parsed.answers[2].value.yesno);
        try testing.expectEqualStrings("urgent", parsed.answers[3].name);
    }
}

test "a response without a valid answer to each question is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "x",
        "[]",
        "{}",
        "{\"answers\":{}}",
        "{\"answers\":{\"route\":{\"choice\":\"other\",\"probabilities\":{\"drop\":0,\"wake\":1},\"confidence\":1}}}",
        "{\"answers\":{\"route\":{\"choice\":\"wake\",\"probabilities\":{\"wake\":1},\"confidence\":1}}}",
    }) |raw| {
        try testing.expectError(error.InvalidResponse, parseResponse(arena, test_questions[1..2], raw));
    }
}

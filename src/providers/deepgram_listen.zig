//! Request query and response parsing for Deepgram's recorded audio API.

const std = @import("std");
const Allocator = std.mem.Allocator;

const models = @import("models.zig");
const provider = @import("provider.zig");

pub const credential_header = models.defaultCredentialHeader(.deepgram_listen);

/// Maximum number of distinct `keyterm` query parameters appended per request.
pub const max_keyterms = 100;

pub const ParseError = error{
    InvalidResponse,
    OutOfMemory,
};

/// Adds the model, language, and keyterms of `request` to the query of `base`.
/// Keeps the parameters that `base` already sets. `arena` owns the new query.
pub fn requestUri(
    arena: Allocator,
    base: std.Uri,
    request: provider.TranscribeApiRequest,
) Allocator.Error!std.Uri {
    const existing: []const u8 = if (base.query) |query| switch (query) {
        .raw, .percent_encoded => |text| text,
    } else "";
    var query: std.ArrayList(u8) = .empty;
    try query.appendSlice(arena, existing);
    if (!hasParameter(existing, "model")) try appendParameter(&query, arena, "model", request.model.id);
    if (request.language) |language| if (language.len > 0 and !hasParameter(existing, "language")) {
        try appendParameter(&query, arena, "language", language);
    };
    var emitted: [max_keyterms][]const u8 = undefined;
    var count: usize = 0;
    for (request.terms) |raw| {
        const term = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (term.len == 0) continue;
        var seen = false;
        for (emitted[0..count]) |prev| {
            if (std.mem.eql(u8, prev, term)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        if (count == max_keyterms) break;
        emitted[count] = term;
        count += 1;
        try appendParameter(&query, arena, "keyterm", term);
    }
    var uri = base;
    uri.query = .{ .percent_encoded = query.items };
    return uri;
}

fn hasParameter(query: []const u8, name: []const u8) bool {
    var parameters = std.mem.splitScalar(u8, query, '&');
    while (parameters.next()) |parameter| {
        const end = std.mem.findScalar(u8, parameter, '=') orelse parameter.len;
        if (std.mem.eql(u8, parameter[0..end], name)) return true;
    }
    return false;
}

fn appendParameter(
    query: *std.ArrayList(u8),
    arena: Allocator,
    name: []const u8,
    value: []const u8,
) Allocator.Error!void {
    if (query.items.len > 0) try query.append(arena, '&');
    try query.print(arena, "{s}=", .{name});
    for (value) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try query.append(arena, byte),
        else => try query.print(arena, "%{X:0>2}", .{byte}),
    };
}

/// Parses the transcript of the first channel into `arena`. Accepts Deepgram's
/// response and the same response in the `result` field of Cloudflare's API.
pub fn parseResponse(arena: Allocator, raw: []const u8) ParseError![]const u8 {
    const Results = struct {
        channels: []const struct {
            alternatives: []const struct { transcript: []const u8 },
        },
    };
    const Response = struct {
        results: ?Results = null,
        result: ?struct { results: Results } = null,
    };
    const parsed = std.json.parseFromSliceLeaky(Response, arena, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    const results = parsed.results orelse
        if (parsed.result) |result| result.results else return error.InvalidResponse;
    const channels = results.channels;
    if (channels.len == 0 or channels[0].alternatives.len == 0) return error.InvalidResponse;
    return arena.dupe(u8, channels[0].alternatives[0].transcript);
}

const testing = std.testing;

fn expectUrl(expected: []const u8, base: []const u8, id: []const u8, language: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model: models.Entry = .{
        .name = "m",
        .id = id,
        .provider = "deepgram",
        .shape = .deepgram_listen,
        .max_output = 0,
    };
    const uri = try requestUri(arena, try .parse(base), .{
        .model = &model,
        .data = "x",
        .media_type = "audio/webm",
        .language = language,
    });
    try testing.expectEqualStrings(expected, try arena.print("{f}", .{uri.fmt(.all)}));
}

test "requestUri adds the model and language and keeps parameters that the url sets" {
    try expectUrl("https://d.test/v1/listen?model=nova-3", "https://d.test/v1/listen", "nova-3", null);
    try expectUrl(
        "https://d.test/v1/listen?smart_format=true&model=nova-3&language=pt-BR",
        "https://d.test/v1/listen?smart_format=true",
        "nova-3",
        "pt-BR",
    );
    try expectUrl(
        "https://d.test/v1/listen?model=custom&language=en",
        "https://d.test/v1/listen?model=custom&language=en",
        "nova-3",
        "de",
    );
    try expectUrl("https://d.test/v1/listen?model=a%26b%3Dc", "https://d.test/v1/listen", "a&b=c", "");
}

test "requestUri appends trimmed, deduplicated, bounded keyterm query parameters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model: models.Entry = .{
        .name = "nova-3",
        .id = "nova-3",
        .provider = "deepgram",
        .shape = .deepgram_listen,
        .max_output = 0,
    };
    const uri = try requestUri(arena, try .parse("https://d.test/v1/listen?smart_format=true"), .{
        .model = &model,
        .data = "x",
        .media_type = "audio/webm",
        .language = "en",
        .terms = &.{ "  Jig ", "", "   ", "libvaxis", "Jig", "zig build" },
    });
    try testing.expectEqualStrings(
        "https://d.test/v1/listen?smart_format=true&model=nova-3&language=en" ++
            "&keyterm=Jig&keyterm=libvaxis&keyterm=zig%20build",
        try arena.print("{f}", .{uri.fmt(.all)}),
    );

    var many: [max_keyterms + 5][]const u8 = undefined;
    var bufs: [max_keyterms + 5][8]u8 = undefined;
    for (&many, &bufs, 0..) |*slot, *buf, idx| {
        slot.* = std.mem.print(buf, "t{d}", .{idx}) catch unreachable;
    }
    const capped = try requestUri(arena, try .parse("https://d.test/v1/listen"), .{
        .model = &model,
        .data = "x",
        .media_type = "audio/webm",
        .terms = &many,
    });
    const rendered = try arena.print("{f}", .{capped.fmt(.all)});
    try testing.expect(std.mem.find(u8, rendered, "keyterm=t99") != null);
    try testing.expect(std.mem.find(u8, rendered, "keyterm=t100") == null);
}

test "parseResponse returns the first channel's transcript" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("hello there", try parseResponse(arena,
        \\{"metadata":{"request_id":"r"},"results":{"channels":[{"alternatives":
        \\[{"transcript":"hello there","confidence":0.9,"words":[]}]}]}}
    ));
    try testing.expectEqualStrings("wrapped", try parseResponse(arena,
        \\{"result":{"results":{"channels":[{"alternatives":[{"transcript":"wrapped"}]}]}},"success":true}
    ));
    try testing.expectEqualStrings("", try parseResponse(arena,
        \\{"results":{"channels":[{"alternatives":[{"transcript":""}]}]}}
    ));
    for ([_][]const u8{
        "not json",
        "{}",
        "{\"results\":{\"channels\":[]}}",
        "{\"results\":{\"channels\":[{\"alternatives\":[]}]}}",
    }) |raw| try testing.expectError(error.InvalidResponse, parseResponse(arena, raw));
}

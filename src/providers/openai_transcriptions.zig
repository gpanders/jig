//! Request encoding and response parsing for the OpenAI Audio Transcriptions API.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../protocol/content.zig");
const models = @import("models.zig");
const provider = @import("provider.zig");

pub const credential_header = models.defaultCredentialHeader(.openai_transcriptions);

pub const BuildError = error{
    InvalidMediaType,
    InvalidField,
    OutOfMemory,
};

pub const ParseError = error{
    InvalidResponse,
    OutOfMemory,
};

pub const BuiltBody = struct {
    content_type: []u8,
    body: []u8,

    pub fn deinit(self: BuiltBody, gpa: Allocator) void {
        gpa.free(self.content_type);
        gpa.free(self.body);
    }
};

/// Base MIME type (without parameters) and filename extension for a supported audio format.
pub const AudioFormat = content.AudioFormat;

/// Resolves a supported audio MIME type (ignoring parameters such as `;codecs=opus`)
/// to its normalized base type and filename extension.
pub const audioFormat = content.audioFormat;

/// Encodes `request` as a `multipart/form-data` payload with a random boundary.
pub fn buildBody(
    gpa: Allocator,
    io: std.Io,
    request: provider.TranscribeApiRequest,
) BuildError!BuiltBody {
    var rand_bytes: [16]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var boundary_buf: [40]u8 = undefined;
    const boundary = std.mem.print(&boundary_buf, "----jig-{s}", .{hex}) catch unreachable;
    return buildBodyWithBoundary(gpa, request, boundary);
}

/// Encodes `request` as a `multipart/form-data` payload using an explicit `boundary`.
pub fn buildBodyWithBoundary(
    gpa: Allocator,
    request: provider.TranscribeApiRequest,
    boundary: []const u8,
) BuildError!BuiltBody {
    const format = audioFormat(request.media_type) orelse return error.InvalidMediaType;
    if (request.model.id.len == 0 or hasControlChars(request.model.id)) return error.InvalidField;
    if (request.language) |lang| if (hasControlChars(lang)) return error.InvalidField;
    if (request.prompt) |prompt| if (hasNul(prompt)) return error.InvalidField;
    for (request.terms) |term| if (hasNul(term)) return error.InvalidField;
    if (boundary.len == 0 or hasControlChars(boundary)) return error.InvalidField;

    const content_type = try gpa.print("multipart/form-data; boundary={s}", .{boundary});
    errdefer gpa.free(content_type);

    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;

    writeTextField(w, boundary, "model", request.model.id) catch return error.OutOfMemory;
    writeTextField(w, boundary, "response_format", "json") catch return error.OutOfMemory;
    if (request.language) |lang| if (lang.len > 0) {
        writeTextField(w, boundary, "language", lang) catch return error.OutOfMemory;
    };
    try writeEffectivePrompt(gpa, w, boundary, request.prompt, request.terms);
    writeFileField(w, boundary, format, request.data) catch return error.OutOfMemory;
    w.print("--{s}--\r\n", .{boundary}) catch return error.OutOfMemory;

    const body = try out.toOwnedSlice();
    return .{ .content_type = content_type, .body = body };
}

/// Parses a JSON transcription response `{ "text": "..." }` into `arena`.
pub fn parseResponse(arena: Allocator, raw: []const u8) ParseError![]const u8 {
    const Response = struct {
        text: []const u8,
    };
    const parsed = std.json.parseFromSliceLeaky(Response, arena, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    return arena.dupe(u8, parsed.text);
}

fn writeEffectivePrompt(
    gpa: Allocator,
    w: *std.Io.Writer,
    boundary: []const u8,
    prompt: ?[]const u8,
    terms: []const []const u8,
) BuildError!void {
    const base = if (prompt) |text| if (text.len > 0) text else null else null;
    var unique: std.ArrayList([]const u8) = .empty;
    defer unique.deinit(gpa);
    for (terms) |raw| {
        const term = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (term.len == 0) continue;
        var seen = false;
        for (unique.items) |prev| {
            if (std.mem.eql(u8, prev, term)) {
                seen = true;
                break;
            }
        }
        if (!seen) try unique.append(gpa, term);
    }
    if (base == null and unique.items.len == 0) return;
    w.print("--{s}\r\nContent-Disposition: form-data; name=\"prompt\"\r\n\r\n", .{boundary}) catch {
        return error.OutOfMemory;
    };
    if (base) |text| {
        w.writeAll(text) catch return error.OutOfMemory;
        if (unique.items.len > 0) w.writeAll("\n") catch return error.OutOfMemory;
    }
    for (unique.items, 0..) |term, idx| {
        if (idx > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeAll(term) catch return error.OutOfMemory;
    }
    w.writeAll("\r\n") catch return error.OutOfMemory;
}

fn writeTextField(
    w: *std.Io.Writer,
    boundary: []const u8,
    name: []const u8,
    value: []const u8,
) std.Io.Writer.Error!void {
    try w.print(
        "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n",
        .{ boundary, name, value },
    );
}

fn writeFileField(
    w: *std.Io.Writer,
    boundary: []const u8,
    format: AudioFormat,
    data: []const u8,
) std.Io.Writer.Error!void {
    try w.print(
        "--{s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.{s}\"\r\n" ++
            "Content-Type: {s}\r\n\r\n",
        .{ boundary, format.ext, format.mime },
    );
    try w.writeAll(data);
    try w.writeAll("\r\n");
}

fn hasControlChars(text: []const u8) bool {
    for (text) |byte| {
        if (byte == '\r' or byte == '\n' or byte == 0) return true;
    }
    return false;
}

fn hasNul(text: []const u8) bool {
    return std.mem.findScalar(u8, text, 0) != null;
}

const testing = std.testing;

test "audioFormat maps supported MIME types and strips codec parameters" {
    const cases = [_]struct { input: []const u8, mime: []const u8, ext: []const u8 }{
        .{ .input = "audio/wav", .mime = "audio/wav", .ext = "wav" },
        .{ .input = "AUDIO/X-WAV", .mime = "audio/wav", .ext = "wav" },
        .{ .input = "audio/webm; codecs=opus", .mime = "audio/webm", .ext = "webm" },
        .{ .input = "audio/mp4", .mime = "audio/mp4", .ext = "m4a" },
        .{ .input = "audio/m4a", .mime = "audio/mp4", .ext = "m4a" },
        .{ .input = "audio/x-m4a", .mime = "audio/mp4", .ext = "m4a" },
        .{ .input = "audio/ogg;codecs=opus", .mime = "audio/ogg", .ext = "ogg" },
        .{ .input = "audio/mpeg", .mime = "audio/mpeg", .ext = "mp3" },
        .{ .input = "audio/mp3", .mime = "audio/mpeg", .ext = "mp3" },
        .{ .input = "audio/flac", .mime = "audio/flac", .ext = "flac" },
        .{ .input = "audio/x-flac", .mime = "audio/flac", .ext = "flac" },
    };
    for (cases) |case| {
        const format = audioFormat(case.input).?;
        try testing.expectEqualStrings(case.mime, format.mime);
        try testing.expectEqualStrings(case.ext, format.ext);
    }
    try testing.expectEqual(null, audioFormat("image/png"));
    try testing.expectEqual(null, audioFormat("audio/wav\r\nX-Inject: 1"));
    try testing.expectEqual(null, audioFormat(""));
}

test "buildBodyWithBoundary encodes multipart form fields and raw audio bytes" {
    const model: models.Entry = .{
        .name = "gpt-4o-transcribe",
        .id = "gpt-4o-transcribe",
        .provider = "openai",
        .shape = .openai_transcriptions,
        .max_output = 0,
    };
    const built = try buildBodyWithBoundary(testing.allocator, .{
        .model = &model,
        .data = "\x00\x01RIFF",
        .media_type = "audio/webm;codecs=opus",
        .language = "en",
        .prompt = "Jig, Zig",
    }, "test-boundary");
    defer built.deinit(testing.allocator);

    try testing.expectEqualStrings("multipart/form-data; boundary=test-boundary", built.content_type);
    const expected =
        "--test-boundary\r\n" ++
        "Content-Disposition: form-data; name=\"model\"\r\n\r\n" ++
        "gpt-4o-transcribe\r\n" ++
        "--test-boundary\r\n" ++
        "Content-Disposition: form-data; name=\"response_format\"\r\n\r\n" ++
        "json\r\n" ++
        "--test-boundary\r\n" ++
        "Content-Disposition: form-data; name=\"language\"\r\n\r\n" ++
        "en\r\n" ++
        "--test-boundary\r\n" ++
        "Content-Disposition: form-data; name=\"prompt\"\r\n\r\n" ++
        "Jig, Zig\r\n" ++
        "--test-boundary\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"audio.webm\"\r\n" ++
        "Content-Type: audio/webm\r\n\r\n" ++
        "\x00\x01RIFF\r\n" ++
        "--test-boundary--\r\n";
    try testing.expectEqualStrings(expected, built.body);
}

test "buildBodyWithBoundary rejects header injection and unsupported media types" {
    const good: models.Entry = .{
        .name = "w",
        .id = "whisper-1",
        .provider = "openai",
        .shape = .openai_transcriptions,
        .max_output = 0,
    };
    try testing.expectError(error.InvalidMediaType, buildBodyWithBoundary(testing.allocator, .{
        .model = &good,
        .data = "abc",
        .media_type = "application/octet-stream",
    }, "b"));
    try testing.expectError(error.InvalidField, buildBodyWithBoundary(testing.allocator, .{
        .model = &good,
        .data = "abc",
        .media_type = "audio/wav",
        .language = "en\r\nX-Evil: 1",
    }, "b"));
    var bad_model = good;
    bad_model.id = "whisper-1\nX-Evil: 1";
    try testing.expectError(error.InvalidField, buildBodyWithBoundary(testing.allocator, .{
        .model = &bad_model,
        .data = "abc",
        .media_type = "audio/wav",
    }, "b"));
    try testing.expectError(error.InvalidField, buildBodyWithBoundary(testing.allocator, .{
        .model = &good,
        .data = "abc",
        .media_type = "audio/wav",
        .terms = &.{"ok\x00bad"},
    }, "b"));
}

test "buildBodyWithBoundary formats terms into prompt alone or after an explicit prompt" {
    const model: models.Entry = .{
        .name = "gpt-4o-transcribe",
        .id = "gpt-4o-transcribe",
        .provider = "openai",
        .shape = .openai_transcriptions,
        .max_output = 0,
    };
    const terms_only = try buildBodyWithBoundary(testing.allocator, .{
        .model = &model,
        .data = "abc",
        .media_type = "audio/wav",
        .terms = &.{ "  Jig ", "", "libvaxis", "Jig", "ziglint" },
    }, "b");
    defer terms_only.deinit(testing.allocator);
    try testing.expect(std.mem.find(
        u8,
        terms_only.body,
        "name=\"prompt\"\r\n\r\nJig, libvaxis, ziglint\r\n",
    ) != null);

    const both = try buildBodyWithBoundary(testing.allocator, .{
        .model = &model,
        .data = "abc",
        .media_type = "audio/wav",
        .prompt = "Coding notes.",
        .terms = &.{ "Jig", "libvaxis" },
    }, "b");
    defer both.deinit(testing.allocator);
    try testing.expect(std.mem.find(
        u8,
        both.body,
        "name=\"prompt\"\r\n\r\nCoding notes.\nJig, libvaxis\r\n",
    ) != null);
}

test "parseResponse extracts text and ignores extra fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try parseResponse(arena, "{\"text\":\"hello world\",\"usage\":{\"seconds\":1.5}}");
    try testing.expectEqualStrings("hello world", text);

    try testing.expectError(error.InvalidResponse, parseResponse(arena, "{}"));
    try testing.expectError(error.InvalidResponse, parseResponse(arena, "not json"));
}

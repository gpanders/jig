//! Displays visual or rich content inline to the user without adding it to model history.

const std = @import("std");
const tools = @import("tools.zig");
const schema = @import("schema.zig");

const max_bytes = tools.content.max_image_bytes;

pub const definition = .{
    .name = "display",
    .description = std.fmt.comptimePrint(
        \\Show visual or rich content directly to the user inline in the transcript
        \\(such as interactive HTML visualizations, SVG diagrams, charts, or image
        \\snapshots). Pass `path` for an existing file on disk or `content` with `mime`
        \\for self-contained markup. Maximum payload size is {d} MB. Displayed content
        \\is shown only to the user and does not enter model history.
    , .{max_bytes / (1024 * 1024)}),
    .prompt = &.{
        "Use display to show charts, diagrams, interactive HTML visualizations, or image snapshots inline to the user.",
        "Pass path for existing files on disk (screenshots or images) or content with mime for inline HTML or SVG.",
        "Displayed content is visible only to the user; use read when you need to inspect an image yourself.",
    },
    .background = .never,
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    title: ?schema.String(.{ .description = "Optional heading shown above the displayed item." }) = null,
    path: ?schema.String(.{
        .description = "Path to an existing file on disk (PNG, JPEG, GIF, WebP, SVG, HTML, or text).",
    }) = null,
    content: ?schema.String(.{
        .description = "Inline payload to display (for example self-contained HTML or SVG). Requires `mime`.",
    }) = null,
    mime: ?schema.String(.{
        .description = "MIME type (e.g. `text/html`, `image/svg+xml`). Required with `content`; optional with `path`.",
    }) = null,
    caption: ?schema.String(.{
        .description = "Short plain-text summary shown as fallback when a UI cannot render the rich format.",
    }) = null,
};

pub const Output = struct {
    text: []const u8,
    title: ?[]const u8 = null,
    mime: []const u8,
    bytes: usize,
};

pub const Data = struct {
    title: ?[]const u8 = null,
    mime: []const u8,
    bytes: usize,
};

pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    return .{
        .title = output.title,
        .mime = output.mime,
        .bytes = output.bytes,
    };
}

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const sink = ctx.display orelse return fail("display is not available here", ctx, arena, .{});
    const has_path = args.path != null and args.path.?.value.len > 0;
    const has_content = args.content != null and args.content.?.value.len > 0;
    if (has_path == has_content) {
        return fail("provide either path or content, not both", ctx, arena, .{});
    }

    const title: ?[]const u8 = if (args.title) |t| (if (t.value.len > 0) t.value else null) else null;
    var mime: []const u8 = "";
    var data: []const u8 = "";
    var default_caption: ?[]const u8 = title;

    if (has_path) {
        const raw_path = args.path.?.value;
        const path = try ctx.resolve(arena, raw_path);
        try tools.permit(ctx, arena, .read, path);
        const cwd = std.Io.Dir.cwd();
        const stat = cwd.statFile(ctx.io, path, .{}) catch |err| return tools.pathError(ctx, arena, path, err);
        if (stat.kind != .file) return fail("{s}: not a regular file", ctx, arena, .{path});
        if (stat.size > max_bytes) {
            const megabytes = @as(f64, @floatFromInt(stat.size)) / (1024 * 1024);
            return fail(
                "{s}: file is {d:.1} MB, exceeding the {d} MB display limit",
                ctx,
                arena,
                .{ path, megabytes, max_bytes / (1024 * 1024) },
            );
        }
        const file = cwd.openFile(ctx.io, path, .{}) catch |err| return tools.pathError(ctx, arena, path, err);
        defer file.close(ctx.io);
        var reader = file.reader(ctx.io, try arena.alloc(u8, 16384));
        data = reader.interface.allocRemaining(arena, .limited(max_bytes + 1)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return fail(
                "{s}: file grew past the {d} MB display limit",
                ctx,
                arena,
                .{ path, max_bytes / (1024 * 1024) },
            ),
            error.ReadFailed => return tools.pathError(ctx, arena, path, reader.err orelse error.ReadFailed),
        };
        if (data.len > max_bytes) {
            return fail("{s}: file exceeds the {d} MB display limit", ctx, arena, .{ path, max_bytes / (1024 * 1024) });
        }
        mime = if (args.mime) |m|
            (if (m.value.len > 0) m.value else detectMime(path, data) orelse "")
        else
            detectMime(path, data) orelse "";
        if (mime.len == 0) {
            return fail("{s}: could not determine MIME type; specify mime", ctx, arena, .{path});
        }
        if (!isValidMime(mime)) return fail("invalid MIME type: {s}", ctx, arena, .{mime});
        if (!isBinaryImageMime(mime) and !isValidTextPayload(data)) {
            return fail("{s}: binary content requires an image MIME type", ctx, arena, .{path});
        }
        if (default_caption == null) default_caption = std.Io.Dir.path.basename(path);
    } else {
        data = args.content.?.value;
        if (data.len > max_bytes) {
            return fail("content exceeds the {d} MB display limit", ctx, arena, .{max_bytes / (1024 * 1024)});
        }
        mime = if (args.mime) |m| m.value else "";
        if (mime.len == 0) return fail("mime is required when displaying inline content", ctx, arena, .{});
        if (!isValidMime(mime)) return fail("invalid MIME type: {s}", ctx, arena, .{mime});
        if (isBinaryImageMime(mime)) {
            return fail("binary image MIME types require path instead of inline content", ctx, arena, .{});
        }
        if (!isValidTextPayload(data)) {
            return fail("inline content must be valid UTF-8 without NUL bytes", ctx, arena, .{});
        }
    }

    const caption: ?[]const u8 = if (args.caption) |c|
        (if (c.value.len > 0) c.value else default_caption)
    else
        default_caption;

    sink.emit(sink.ctx, .{
        .title = title,
        .mime = mime,
        .data = data,
        .caption = caption,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("display failed: {s}", ctx, arena, .{@errorName(err)}),
    };

    const size = try tools.sizeText(arena, data.len);
    const label = title orelse caption orelse mime;
    return .{
        .text = try arena.print("Displayed {s} ({s}, {s}).", .{ label, mime, size }),
        .title = title,
        .mime = mime,
        .bytes = data.len,
    };
}

pub fn renderCall(
    arena: std.mem.Allocator,
    ctx: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.RenderedCall {
    if (args.title) |t| if (t.value.len > 0) return .{ .summary = try tools.content.text(arena, t.value) };
    if (args.path) |p| if (p.value.len > 0) return .{ .summary = try tools.content.text(arena, ctx.path(p.value)) };
    if (args.mime) |m| if (m.value.len > 0) return .{ .summary = try tools.content.text(arena, m.value) };
    return .{ .summary = &.{} };
}

pub fn renderResult(
    arena: std.mem.Allocator,
    _: []const u8,
    data: Data,
) std.mem.Allocator.Error!tools.RenderedResult {
    const size = try tools.sizeText(arena, data.bytes);
    return .{ .summary = try tools.content.role(arena, try arena.print("{s}, {s}", .{ data.mime, size }), .muted) };
}

/// Returns true when `mime` is a syntactically valid `type/subtype` token.
pub fn isValidMime(mime: []const u8) bool {
    const slash = std.mem.findScalar(u8, mime, '/') orelse return false;
    if (slash == 0 or slash + 1 >= mime.len) return false;
    const major = mime[0..slash];
    const minor = mime[slash + 1 ..];
    if (std.mem.findScalar(u8, minor, '/') != null) return false;
    for (major) |c| if (!isMimeTokenChar(c)) return false;
    for (minor) |c| if (!isMimeTokenChar(c)) return false;
    return true;
}

fn isMimeTokenChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
        c == '-' or c == '+' or c == '.' or c == '_';
}

fn isBinaryImageMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "image/png") or
        std.mem.eql(u8, mime, "image/jpeg") or
        std.mem.eql(u8, mime, "image/gif") or
        std.mem.eql(u8, mime, "image/webp");
}

fn isValidTextPayload(data: []const u8) bool {
    return std.unicode.utf8ValidateSlice(data) and std.mem.findScalar(u8, data, 0) == null;
}

fn detectMime(path: []const u8, bytes: []const u8) ?[]const u8 {
    if (tools.content.imageType(bytes)) |img| return img;
    const ext = std.Io.Dir.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return tools.content.mime_svg;
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) return tools.content.mime_html;
    if (std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown")) {
        return tools.content.mime_markdown;
    }
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return tools.content.mime_plain;
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json";
    if (std.ascii.eqlIgnoreCase(ext, ".diff") or std.ascii.eqlIgnoreCase(ext, ".patch")) {
        return tools.content.mime_diff;
    }
    return null;
}

fn fail(
    comptime fmt: []const u8,
    ctx: tools.Context,
    arena: std.mem.Allocator,
    fmt_args: anytype,
) error{ OutOfMemory, InvalidDisplay } {
    if (ctx.detail) |slot| slot.* = try arena.print(fmt, fmt_args);
    return error.InvalidDisplay;
}

const testing = std.testing;
const Latch = @import("../base/Latch.zig");

const Recorder = struct {
    gpa: std.mem.Allocator,
    title: ?[]u8 = null,
    mime: ?[]u8 = null,
    data: ?[]u8 = null,
    caption: ?[]u8 = null,
    calls: usize = 0,

    fn reset(self: *Recorder) void {
        if (self.title) |v| self.gpa.free(v);
        if (self.mime) |v| self.gpa.free(v);
        if (self.data) |v| self.gpa.free(v);
        if (self.caption) |v| self.gpa.free(v);
        self.title = null;
        self.mime = null;
        self.data = null;
        self.caption = null;
    }

    fn deinit(self: *Recorder) void {
        self.reset();
        self.* = undefined;
    }

    fn emit(raw: *anyopaque, item: tools.Display.Item) anyerror!void {
        const self: *Recorder = @ptrCast(@alignCast(raw));
        self.reset();
        self.title = if (item.title) |v| try self.gpa.dupe(u8, v) else null;
        self.mime = try self.gpa.dupe(u8, item.mime);
        self.data = try self.gpa.dupe(u8, item.data);
        self.caption = if (item.caption) |v| try self.gpa.dupe(u8, v) else null;
        self.calls += 1;
    }
};

test "display emits inline HTML and detects PNG from disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const png_bytes = "\x89PNG\r\n\x1a\nfake-png";
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.bin", .data = png_bytes });

    var latch: Latch = .{};
    var rec: Recorder = .{ .gpa = testing.allocator };
    defer rec.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ctx: tools.Context = .{
        .io = io,
        .environ = .empty,
        .abort = &latch,
        .display = .{ .ctx = &rec, .emit = Recorder.emit },
        .metadata = .{ .cwd = root },
    };

    const html_out = try execute(ctx, arena, .{
        .title = .{ .value = "Call Graph" },
        .content = .{ .value = "<h1>Graph</h1>" },
        .mime = .{ .value = "text/html" },
    });
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqualStrings("Call Graph", rec.title.?);
    try testing.expectEqualStrings("text/html", rec.mime.?);
    try testing.expectEqualStrings("<h1>Graph</h1>", rec.data.?);
    try testing.expectEqualStrings("Call Graph", rec.caption.?);
    try testing.expect(std.mem.find(u8, html_out.text, "Call Graph") != null);

    const png_out = try execute(ctx, arena, .{
        .path = .{ .value = "shot.bin" },
    });
    try testing.expectEqual(@as(usize, 2), rec.calls);
    try testing.expectEqualStrings("image/png", rec.mime.?);
    try testing.expectEqualStrings(png_bytes, rec.data.?);
    try testing.expectEqualStrings("shot.bin", rec.caption.?);
    try testing.expectEqual(png_bytes.len, png_out.bytes);
}

test "display rejects missing or conflicting inputs" {
    var latch: Latch = .{};
    var rec: Recorder = .{ .gpa = testing.allocator };
    defer rec.deinit();
    var detail: ?[]const u8 = null;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ctx: tools.Context = .{
        .io = testing.io,
        .environ = .empty,
        .abort = &latch,
        .detail = &detail,
        .display = .{ .ctx = &rec, .emit = Recorder.emit },
    };

    try testing.expectError(error.InvalidDisplay, execute(ctx, arena, .{}));
    try testing.expectError(error.InvalidDisplay, execute(ctx, arena, .{
        .path = .{ .value = "a.png" },
        .content = .{ .value = "<svg/>" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(ctx, arena, .{
        .content = .{ .value = "<h1>Hi</h1>" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(ctx, arena, .{
        .content = .{ .value = "<h1>Hi</h1>" },
        .mime = .{ .value = "not a mime" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(ctx, arena, .{
        .content = .{ .value = "fake-png" },
        .mime = .{ .value = "image/png" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(ctx, arena, .{
        .content = .{ .value = "bad\x00nul" },
        .mime = .{ .value = "text/plain" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(ctx, arena, .{
        .content = .{ .value = "\xff\xfe" },
        .mime = .{ .value = "text/plain" },
    }));
    try testing.expectEqual(@as(usize, 0), rec.calls);
}

//! Displays visual or rich content inline to the user without adding it to model history.

const std = @import("std");
const tools = @import("tools.zig");
const schema = @import("schema.zig");

const max_bytes = tools.content.max_image_bytes;
const max_surface_id_bytes = 128;
const max_surface_actions = 64;
const max_action_name_bytes = 128;

pub const definition = .{
    .name = "display",
    .description = std.fmt.comptimePrint(
        \\Show visual or rich content directly to the user, either inline in the
        \\transcript or on a persistent named `surface` (such as a code walkthrough,
        \\working document, interactive HTML visualization, SVG diagram, or image).
        \\Pass `path` for a file on disk (optionally with `start_line`, `end_line`,
        \\and `annotations` for source code) or `content` with `mime` for inline
        \\markup. Named surfaces may also attach a JSON `data` payload (delivered
        \\incrementally to interactive HTML/SVG views via `window.jig.onUpdate`
        \\without reloading the iframe) and an explicit `actions` allowlist for
        \\`window.jig.action`. Maximum payload size is {d} MB. Displayed content is
        \\shown only to the user and does not enter model history.
    , .{max_bytes / (1024 * 1024)}),
    .prompt = &.{
        "Use display to show charts, diagrams, HTML visualizations, documents, code walkthroughs, or images.",
        "Omit surface for inline transcript display. Pass surface (e.g. \"walkthrough\") for a persistent side view.",
        "Pass path for files on disk (with optional start_line, end_line, and annotations) or content with mime.",
        "For live HTML/SVG surfaces, pass a stable content shell with changing JSON data and optional actions.",
        "Displayed content is visible only to the user; use read when you need to inspect a file or image yourself.",
    },
    .background = .never,
    .Args = Args,
    .execute = execute,
};

const SurfaceArg = schema.String(.{
    .description = "Optional stable id for a persistent, updatable surface (e.g. \"walkthrough\"). Omit for inline.",
});

const StartLineArg = schema.Integer(.{
    .description = "First 1-based line to show when displaying a text or source file from `path`.",
    .min = 1,
});

const EndLineArg = schema.Integer(.{
    .description = "Last 1-based inclusive line to show when displaying a text or source file from `path`.",
    .min = 1,
});

const AnnotationsArg = schema.Array(Annotation, .{
    .description = "Highlighted line ranges and optional notes when displaying a text or source file from `path`.",
});

const DataArg = schema.Json(.{
    .description = "Optional JSON data payload for incremental surface updates via `window.jig.onUpdate`.",
});

const ActionArg = schema.String(.{
    .description = "Session action name allowed to be invoked from this surface.",
    .min_length = 1,
});

const ActionsArg = schema.Array(ActionArg, .{
    .description = "Optional allowlist of session actions callable from a surface via `window.jig.action`.",
});

pub const Annotation = struct {
    start_line: schema.Integer(.{ .description = "1-based starting line number.", .min = 1 }),
    end_line: ?schema.Integer(.{ .description = "Optional 1-based inclusive ending line number.", .min = 1 }) = null,
    note: ?schema.String(.{ .description = "Optional callout note for this line range." }) = null,
};

pub const Args = struct {
    surface: ?SurfaceArg = null,
    title: ?schema.String(.{ .description = "Optional heading shown above the displayed item or surface." }) = null,
    path: ?schema.String(.{
        .description = "Path to a file on disk (code, Markdown, diff, HTML, SVG, PNG, JPEG, GIF, WebP, or text).",
    }) = null,
    start_line: ?StartLineArg = null,
    end_line: ?EndLineArg = null,
    annotations: ?AnnotationsArg = null,
    content: ?schema.String(.{
        .description = "Inline payload to display (for example HTML, SVG, or Markdown). Requires `mime`.",
    }) = null,
    mime: ?schema.String(.{
        .description = "MIME type (e.g. `text/html`, `image/svg+xml`, `text/markdown`). Required with `content`.",
    }) = null,
    data: ?DataArg = null,
    actions: ?ActionsArg = null,
    caption: ?schema.String(.{
        .description = "Short plain-text summary shown as fallback when a UI cannot render the rich format.",
    }) = null,
};

pub const Output = struct {
    text: []const u8,
    surface: ?[]const u8 = null,
    title: ?[]const u8 = null,
    mime: []const u8,
    bytes: usize,
};

pub const Data = struct {
    surface: ?[]const u8 = null,
    title: ?[]const u8 = null,
    mime: []const u8,
    bytes: usize,
};

pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    return .{
        .surface = output.surface,
        .title = output.title,
        .mime = output.mime,
        .bytes = output.bytes,
    };
}

const ResolvedPayload = struct {
    mime: []const u8,
    data: []const u8,
    file: ?tools.content.File = null,
    default_title: ?[]const u8 = null,
    default_caption: ?[]const u8 = null,
};

pub fn execute(
    env: tools.Env,
    call: tools.Call,
    rt: tools.Runtime,
    detail: tools.Detail,
    arena: std.mem.Allocator,
    args: Args,
) !Output {
    const surface = try parseSurfaceId(detail, arena, args.surface);
    const has_path = args.path != null and args.path.?.value.len > 0;
    const has_content = args.content != null and args.content.?.value.len > 0;
    if (has_path == has_content) {
        return fail("provide either path or content, not both", detail, arena, .{});
    }
    const has_slice_args = args.start_line != null or args.end_line != null or args.annotations != null;
    if (has_slice_args and !has_path) {
        return fail("start_line, end_line, and annotations require path", detail, arena, .{});
    }
    const json_data = try parseJsonData(detail, arena, surface, args.data);
    const surface_actions = try parseActions(detail, arena, surface, args.actions);

    const payload = if (has_path)
        try loadPathPayload(env, detail, arena, args)
    else
        try loadInlinePayload(detail, arena, args);

    const explicit_title: ?[]const u8 = if (args.title) |t| (if (t.value.len > 0) t.value else null) else null;
    const title: ?[]const u8 = explicit_title orelse payload.default_title;
    const default_caption: ?[]const u8 = title orelse payload.default_caption;
    const caption: ?[]const u8 = if (args.caption) |c|
        (if (c.value.len > 0) c.value else default_caption)
    else
        default_caption;

    rt.display(env.metadata, call.abort, .{
        .surface = surface,
        .title = title,
        .mime = payload.mime,
        .data = payload.data,
        .json_data = json_data,
        .actions = surface_actions,
        .caption = caption,
        .file = payload.file,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("display failed: {s}", detail, arena, .{@errorName(err)}),
    };

    const size = try tools.sizeText(arena, payload.data.len);
    const label = title orelse caption orelse payload.mime;
    const text = if (surface) |id|
        try arena.print("Displayed {s} on surface {s} ({s}, {s}).", .{ label, id, payload.mime, size })
    else
        try arena.print("Displayed {s} ({s}, {s}).", .{ label, payload.mime, size });
    return .{
        .text = text,
        .surface = surface,
        .title = title,
        .mime = payload.mime,
        .bytes = payload.data.len,
    };
}

fn parseSurfaceId(
    detail: tools.Detail,
    arena: std.mem.Allocator,
    raw: ?SurfaceArg,
) !?[]const u8 {
    const field = raw orelse return null;
    const trimmed = std.mem.trim(u8, field.value, &std.ascii.whitespace);
    if (trimmed.len == 0) return fail("surface id must not be empty", detail, arena, .{});
    if (trimmed.len > max_surface_id_bytes) {
        return fail("surface id exceeds {d} bytes", detail, arena, .{max_surface_id_bytes});
    }
    for (trimmed) |c| {
        if (c < 0x20 or c == 0x7f) return fail("surface id must not contain control characters", detail, arena, .{});
    }
    return trimmed;
}

fn parseJsonData(
    detail: tools.Detail,
    arena: std.mem.Allocator,
    surface: ?[]const u8,
    raw: ?DataArg,
) !?[]const u8 {
    const field = raw orelse return null;
    if (surface == null) return fail("data requires surface", detail, arena, .{});
    if (field.text.len == 0) return null;
    if (field.text.len > max_bytes) {
        return fail("data exceeds the {d} MB display limit", detail, arena, .{max_bytes / (1024 * 1024)});
    }
    if (!isValidTextPayload(field.text)) {
        return fail("data must be valid UTF-8 without NUL bytes", detail, arena, .{});
    }
    return field.text;
}

fn parseActions(
    detail: tools.Detail,
    arena: std.mem.Allocator,
    surface: ?[]const u8,
    raw: ?ActionsArg,
) ![]const []const u8 {
    const field = raw orelse return &.{};
    if (surface == null) return fail("actions requires surface", detail, arena, .{});
    if (field.items.len == 0) return &.{};
    if (field.items.len > max_surface_actions) {
        return fail("actions exceeds maximum of {d} entries", detail, arena, .{max_surface_actions});
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (field.items) |entry| {
        const name = std.mem.trim(u8, entry.value, &std.ascii.whitespace);
        if (name.len == 0) return fail("action name must not be empty", detail, arena, .{});
        if (name.len > max_action_name_bytes) {
            return fail("action name exceeds {d} bytes", detail, arena, .{max_action_name_bytes});
        }
        for (name) |c| {
            if (c <= 0x20 or c == 0x7f) {
                return fail("action name must not contain whitespace or control characters", detail, arena, .{});
            }
        }
        const dup = for (out.items) |existing| {
            if (std.mem.eql(u8, existing, name)) break true;
        } else false;
        if (!dup) try out.append(arena, name);
    }
    return out.items;
}

fn loadPathPayload(
    env: tools.Env,
    detail: tools.Detail,
    arena: std.mem.Allocator,
    args: Args,
) !ResolvedPayload {
    const raw_path = args.path.?.value;
    const path = try env.resolve(arena, raw_path);
    try tools.permit(env, detail, arena, .read, path);
    const raw_bytes = try readFileBytes(env, detail, arena, path);

    const explicit_mime: []const u8 = if (args.mime) |m| m.value else "";
    const has_slice_args = args.start_line != null or args.end_line != null or args.annotations != null;
    if (has_slice_args) {
        if (explicit_mime.len > 0) {
            return fail("start_line, end_line, and annotations show the file as text; omit mime", detail, arena, .{});
        }
        return try buildCodePayload(detail, arena, raw_path, path, raw_bytes, args);
    }

    const detected = detectMime(path, raw_bytes);
    if (explicit_mime.len == 0 and detected == null) {
        if (detectCodeLanguage(path) != null) {
            return try buildCodePayload(detail, arena, raw_path, path, raw_bytes, args);
        }
        return fail("{s}: could not determine MIME type; specify mime", detail, arena, .{path});
    }

    const mime = if (explicit_mime.len > 0) explicit_mime else detected.?;
    if (!isValidMime(mime)) return fail("invalid MIME type: {s}", detail, arena, .{mime});
    if (!isBinaryImageMime(mime) and !isValidTextPayload(raw_bytes)) {
        return fail("{s}: binary content requires an image MIME type", detail, arena, .{path});
    }
    return .{
        .mime = mime,
        .data = raw_bytes,
        .default_caption = std.Io.Dir.path.basename(path),
    };
}

fn readFileBytes(env: tools.Env, detail: tools.Detail, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(env.io, path, .{}) catch |err| return tools.pathError(detail, arena, path, err);
    if (stat.kind != .file) return fail("{s}: not a regular file", detail, arena, .{path});
    if (stat.size > max_bytes) {
        const megabytes = @as(f64, @floatFromInt(stat.size)) / (1024 * 1024);
        return fail(
            "{s}: file is {d:.1} MB, exceeding the {d} MB display limit",
            detail,
            arena,
            .{ path, megabytes, max_bytes / (1024 * 1024) },
        );
    }
    const file = cwd.openFile(env.io, path, .{}) catch |err| return tools.pathError(detail, arena, path, err);
    defer file.close(env.io);
    var reader = file.reader(env.io, try arena.alloc(u8, 16384));
    const data = reader.interface.allocRemaining(arena, .limited(max_bytes + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return fail(
            "{s}: file grew past the {d} MB display limit",
            detail,
            arena,
            .{ path, max_bytes / (1024 * 1024) },
        ),
        error.ReadFailed => return tools.pathError(detail, arena, path, reader.err orelse error.ReadFailed),
    };
    if (data.len > max_bytes) {
        return fail("{s}: file exceeds the {d} MB display limit", detail, arena, .{ path, max_bytes / (1024 * 1024) });
    }
    return data;
}

fn buildCodePayload(
    detail: tools.Detail,
    arena: std.mem.Allocator,
    raw_path: []const u8,
    resolved_path: []const u8,
    raw_bytes: []const u8,
    args: Args,
) !ResolvedPayload {
    if (!isValidTextPayload(raw_bytes)) {
        return fail("{s}: binary files cannot be displayed as text", detail, arena, .{resolved_path});
    }
    const sliced = try sliceLines(detail, arena, resolved_path, raw_bytes, args.start_line, args.end_line);
    const highlights = try buildHighlights(detail, arena, args.annotations);
    const label = if (args.start_line != null or args.end_line != null)
        try arena.print("{s}:{d}-{d}", .{ raw_path, sliced.start_line, sliced.end_line })
    else
        raw_path;
    return .{
        .mime = tools.content.mime_plain,
        .data = sliced.text,
        .file = .{ .path = resolved_path, .start = sliced.start_line, .highlights = highlights },
        .default_title = label,
        .default_caption = label,
    };
}

const LineSlice = struct {
    start_line: u32,
    end_line: u32,
    text: []const u8,
};

fn sliceLines(
    detail: tools.Detail,
    arena: std.mem.Allocator,
    path: []const u8,
    raw_bytes: []const u8,
    start_opt: ?StartLineArg,
    end_opt: ?EndLineArg,
) !LineSlice {
    const start_raw: i64 = if (start_opt) |s| s.value else 1;
    if (start_raw < 1 or start_raw > std.math.maxInt(u32)) {
        return fail("start_line must be a positive integer", detail, arena, .{});
    }
    const start_line: u32 = @intCast(start_raw);
    const end_limit: ?u32 = if (end_opt) |e| blk: {
        if (e.value < start_raw or e.value > std.math.maxInt(u32)) {
            return fail("end_line must be >= start_line", detail, arena, .{});
        }
        break :blk @intCast(e.value);
    } else null;

    var out: std.ArrayList(u8) = .empty;
    var line_no: u32 = 0;
    var matched_end: u32 = 0;
    var pos: usize = 0;
    while (pos < raw_bytes.len) {
        line_no += 1;
        const nl = std.mem.findScalarPos(u8, raw_bytes, pos, '\n');
        const line_end = nl orelse raw_bytes.len;
        var line = raw_bytes[pos..line_end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line_no >= start_line and (end_limit == null or line_no <= end_limit.?)) {
            try out.appendSlice(arena, line);
            try out.append(arena, '\n');
            matched_end = line_no;
        }
        if (end_limit != null and line_no >= end_limit.?) break;
        pos = if (nl) |idx| idx + 1 else raw_bytes.len;
    }

    if (line_no == 0) {
        if (start_line > 1) {
            return fail("{s}: start_line {d} exceeds file length (0 lines)", detail, arena, .{ path, start_line });
        }
        return .{ .start_line = 1, .end_line = 1, .text = "" };
    }
    if (matched_end == 0) {
        return fail(
            "{s}: start_line {d} exceeds file length ({d} lines)",
            detail,
            arena,
            .{ path, start_line, line_no },
        );
    }
    return .{ .start_line = start_line, .end_line = matched_end, .text = out.items };
}

fn buildHighlights(
    detail: tools.Detail,
    arena: std.mem.Allocator,
    raw: ?AnnotationsArg,
) ![]const tools.content.File.Highlight {
    const field = raw orelse return &.{};
    if (field.items.len == 0) return &.{};
    const list = try arena.alloc(tools.content.File.Highlight, field.items.len);
    for (field.items, 0..) |ann, idx| {
        if (ann.start_line.value < 1 or ann.start_line.value > std.math.maxInt(u32)) {
            return fail("annotation start_line must be a positive integer", detail, arena, .{});
        }
        const start_l: u32 = @intCast(ann.start_line.value);
        const end_l: ?u32 = if (ann.end_line) |e| blk: {
            if (e.value < ann.start_line.value or e.value > std.math.maxInt(u32)) {
                return fail("annotation end_line must be >= start_line", detail, arena, .{});
            }
            break :blk @intCast(e.value);
        } else null;
        const note: ?[]const u8 = if (ann.note) |n| (if (n.value.len > 0) n.value else null) else null;
        list[idx] = .{ .start = start_l, .end = end_l, .note = note };
    }
    return list;
}

fn loadInlinePayload(detail: tools.Detail, arena: std.mem.Allocator, args: Args) !ResolvedPayload {
    const data = args.content.?.value;
    if (data.len > max_bytes) {
        return fail("content exceeds the {d} MB display limit", detail, arena, .{max_bytes / (1024 * 1024)});
    }
    const mime = if (args.mime) |m| m.value else "";
    if (mime.len == 0) return fail("mime is required when displaying inline content", detail, arena, .{});
    if (!isValidMime(mime)) return fail("invalid MIME type: {s}", detail, arena, .{mime});
    if (isBinaryImageMime(mime)) {
        return fail("binary image MIME types require path instead of inline content", detail, arena, .{});
    }
    if (!isValidTextPayload(data)) {
        return fail("inline content must be valid UTF-8 without NUL bytes", detail, arena, .{});
    }
    return .{ .mime = mime, .data = data };
}

pub fn renderCall(
    arena: std.mem.Allocator,
    ctx: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.RenderedCall {
    const surface: ?[]const u8 = if (args.surface) |s| (if (s.value.len > 0) s.value else null) else null;
    const label: ?[]const u8 = if (args.title) |t|
        (if (t.value.len > 0) t.value else null)
    else if (args.path) |p|
        (if (p.value.len > 0) ctx.path(p.value) else null)
    else if (args.mime) |m|
        (if (m.value.len > 0) m.value else null)
    else
        null;
    if (surface) |id| {
        const text = if (label) |l| try arena.print("{s}: {s}", .{ id, l }) else id;
        return .{ .summary = try tools.content.text(arena, text) };
    }
    if (label) |l| return .{ .summary = try tools.content.text(arena, l) };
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

fn detectCodeLanguage(path: []const u8) ?[]const u8 {
    const base = std.Io.Dir.path.basename(path);
    if (std.ascii.eqlIgnoreCase(base, "Makefile") or std.ascii.eqlIgnoreCase(base, "GNUmakefile")) return "makefile";
    if (std.ascii.eqlIgnoreCase(base, "Dockerfile")) return "dockerfile";
    const ext = std.Io.Dir.path.extension(base);
    if (ext.len <= 1) return null;
    const raw = ext[1..];
    const table = [_]struct { ext: []const u8, lang: []const u8 }{
        .{ .ext = "zig", .lang = "zig" },
        .{ .ext = "ts", .lang = "typescript" },
        .{ .ext = "tsx", .lang = "tsx" },
        .{ .ext = "js", .lang = "javascript" },
        .{ .ext = "jsx", .lang = "jsx" },
        .{ .ext = "mjs", .lang = "javascript" },
        .{ .ext = "cjs", .lang = "javascript" },
        .{ .ext = "svelte", .lang = "svelte" },
        .{ .ext = "lua", .lang = "lua" },
        .{ .ext = "py", .lang = "python" },
        .{ .ext = "rs", .lang = "rust" },
        .{ .ext = "go", .lang = "go" },
        .{ .ext = "c", .lang = "c" },
        .{ .ext = "h", .lang = "c" },
        .{ .ext = "cpp", .lang = "cpp" },
        .{ .ext = "cc", .lang = "cpp" },
        .{ .ext = "hpp", .lang = "cpp" },
        .{ .ext = "sh", .lang = "bash" },
        .{ .ext = "bash", .lang = "bash" },
        .{ .ext = "zsh", .lang = "bash" },
        .{ .ext = "css", .lang = "css" },
        .{ .ext = "sql", .lang = "sql" },
        .{ .ext = "yaml", .lang = "yaml" },
        .{ .ext = "yml", .lang = "yaml" },
        .{ .ext = "toml", .lang = "toml" },
        .{ .ext = "zon", .lang = "zig" },
        .{ .ext = "rb", .lang = "ruby" },
        .{ .ext = "java", .lang = "java" },
        .{ .ext = "xml", .lang = "xml" },
    };
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(raw, entry.ext)) return entry.lang;
    }
    return null;
}

fn fail(
    comptime fmt: []const u8,
    detail: tools.Detail,
    arena: std.mem.Allocator,
    fmt_args: anytype,
) error{ OutOfMemory, InvalidDisplay } {
    try detail.print(fmt, arena, fmt_args);
    return error.InvalidDisplay;
}

const testing = std.testing;
const Latch = @import("../base/Latch.zig");

const Recorder = struct {
    gpa: std.mem.Allocator,
    surface: ?[]u8 = null,
    title: ?[]u8 = null,
    mime: ?[]u8 = null,
    data: ?[]u8 = null,
    json_data: ?[]u8 = null,
    actions: std.ArrayList([]u8) = .empty,
    caption: ?[]u8 = null,
    file: ?[]u8 = null,
    calls: usize = 0,

    fn reset(self: *Recorder) void {
        if (self.surface) |v| self.gpa.free(v);
        if (self.title) |v| self.gpa.free(v);
        if (self.mime) |v| self.gpa.free(v);
        if (self.data) |v| self.gpa.free(v);
        if (self.json_data) |v| self.gpa.free(v);
        for (self.actions.items) |v| self.gpa.free(v);
        self.actions.clearRetainingCapacity();
        if (self.caption) |v| self.gpa.free(v);
        if (self.file) |v| self.gpa.free(v);
        self.file = null;
        self.surface = null;
        self.title = null;
        self.mime = null;
        self.data = null;
        self.json_data = null;
        self.caption = null;
    }

    fn deinit(self: *Recorder) void {
        self.reset();
        self.actions.deinit(self.gpa);
        self.* = undefined;
    }

    fn runtime(self: *Recorder) tools.Runtime {
        return .{ .ptr = self, .vtable = &.{ .display = Recorder.emit } };
    }

    fn emit(
        raw: *anyopaque,
        _: []const u8,
        _: tools.Context.Metadata,
        _: *const Latch,
        item: tools.Display.Item,
    ) anyerror!void {
        const self: *Recorder = @ptrCast(@alignCast(raw));
        self.reset();
        self.surface = if (item.surface) |v| try self.gpa.dupe(u8, v) else null;
        self.title = if (item.title) |v| try self.gpa.dupe(u8, v) else null;
        self.mime = try self.gpa.dupe(u8, item.mime);
        self.data = try self.gpa.dupe(u8, item.data);
        self.json_data = if (item.json_data) |v| try self.gpa.dupe(u8, v) else null;
        for (item.actions) |act| try self.actions.append(self.gpa, try self.gpa.dupe(u8, act));
        self.caption = if (item.caption) |v| try self.gpa.dupe(u8, v) else null;
        self.file = if (item.file) |v| try std.json.Stringify.valueAlloc(self.gpa, v, .{}) else null;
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

    const env: tools.Env = .{
        .io = io,
        .environ = .empty,
        .metadata = .{ .cwd = root },
    };
    const call: tools.Call = .{ .abort = &latch };
    const rt = rec.runtime();

    const html_out = try execute(env, call, rt, .{}, arena, .{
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

    const png_out = try execute(env, call, rt, .{}, arena, .{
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

    const env: tools.Env = .{ .io = testing.io, .environ = .empty };
    const call: tools.Call = .{ .abort = &latch };
    const rt = rec.runtime();
    const det: tools.Detail = .{ .slot = &detail };

    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{}));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .path = .{ .value = "a.png" },
        .content = .{ .value = "<svg/>" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .content = .{ .value = "<h1>Hi</h1>" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .content = .{ .value = "<h1>Hi</h1>" },
        .mime = .{ .value = "not a mime" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .content = .{ .value = "fake-png" },
        .mime = .{ .value = "image/png" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .content = .{ .value = "bad\x00nul" },
        .mime = .{ .value = "text/plain" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .content = .{ .value = "\xff\xfe" },
        .mime = .{ .value = "text/plain" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .surface = .{ .value = "   " },
        .content = .{ .value = "hi" },
        .mime = .{ .value = "text/plain" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .content = .{ .value = "hi" },
        .mime = .{ .value = "text/plain" },
        .start_line = .{ .value = 1 },
    }));
    try testing.expectEqual(@as(usize, 0), rec.calls);
}

test "display emits code slices with annotations on a named surface" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.writeFile(io, .{
        .sub_path = "demo.zig",
        .data = "const a = 1;\nconst b = 2;\nconst c = 3;\nconst d = 4;\n",
    });

    var latch: Latch = .{};
    var rec: Recorder = .{ .gpa = testing.allocator };
    defer rec.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const env: tools.Env = .{
        .io = io,
        .environ = .empty,
        .metadata = .{ .cwd = root },
    };
    const call: tools.Call = .{ .abort = &latch };

    const anns = [_]Annotation{
        .{
            .start_line = .{ .value = 2 },
            .end_line = .{ .value = 3 },
            .note = .{ .value = "Core values" },
        },
    };
    const out = try execute(env, call, rec.runtime(), .{}, arena, .{
        .surface = .{ .value = "walkthrough" },
        .path = .{ .value = "demo.zig" },
        .start_line = .{ .value = 2 },
        .end_line = .{ .value = 3 },
        .annotations = .{ .items = &anns },
    });
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqualStrings("walkthrough", rec.surface.?);
    try testing.expectEqualStrings("demo.zig:2-3", rec.title.?);
    try testing.expectEqualStrings(tools.content.mime_plain, rec.mime.?);
    try testing.expectEqualStrings("walkthrough", out.surface.?);
    try testing.expect(std.mem.find(u8, out.text, "surface walkthrough") != null);
    try testing.expectEqualStrings("const b = 2;\nconst c = 3;\n", rec.data.?);
    try testing.expectEqualStrings(
        try arena.print(
            "{{\"path\":\"{s}/demo.zig\",\"start\":2," ++
                "\"highlights\":[{{\"start\":2,\"end\":3,\"note\":\"Core values\"}}]}}",
            .{root},
        ),
        rec.file.?,
    );
}

test "display emits json data and deduplicated actions allowlist on a named surface" {
    var latch: Latch = .{};
    var rec: Recorder = .{ .gpa = testing.allocator };
    defer rec.deinit();
    var detail: ?[]const u8 = null;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const env: tools.Env = .{ .io = testing.io, .environ = .empty };
    const call: tools.Call = .{ .abort = &latch };
    const rt = rec.runtime();
    const det: tools.Detail = .{ .slot = &detail };

    const raw_actions = [_]ActionArg{
        .{ .value = "  dash.refresh " },
        .{ .value = "dash.reset" },
        .{ .value = "dash.refresh" },
    };
    const out = try execute(env, call, rt, det, arena, .{
        .surface = .{ .value = "dash" },
        .title = .{ .value = "Dashboard" },
        .mime = .{ .value = "text/html" },
        .content = .{ .value = "<div id='app'></div>" },
        .data = .{ .text = "{\"count\":3,\"items\":[\"a\"]}" },
        .actions = .{ .items = &raw_actions },
    });
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqualStrings("dash", out.surface.?);
    try testing.expectEqualStrings("{\"count\":3,\"items\":[\"a\"]}", rec.json_data.?);
    try testing.expectEqual(@as(usize, 2), rec.actions.items.len);
    try testing.expectEqualStrings("dash.refresh", rec.actions.items[0]);
    try testing.expectEqualStrings("dash.reset", rec.actions.items[1]);

    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .mime = .{ .value = "text/html" },
        .content = .{ .value = "<div/>" },
        .data = .{ .text = "{\"ok\":true}" },
    }));
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .mime = .{ .value = "text/html" },
        .content = .{ .value = "<div/>" },
        .actions = .{ .items = raw_actions[0..1] },
    }));
    const blank_action = [_]ActionArg{.{ .value = "   " }};
    try testing.expectError(error.InvalidDisplay, execute(env, call, rt, det, arena, .{
        .surface = .{ .value = "dash" },
        .mime = .{ .value = "text/html" },
        .content = .{ .value = "<div/>" },
        .actions = .{ .items = &blank_action },
    }));
    try testing.expectEqual(@as(usize, 1), rec.calls);

    const parsed_obj = try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"surface\":\"dash\",\"mime\":\"text/html\",\"content\":\"<div/>\",\"data\":{\"count\":2}}",
        .{},
    );
    try testing.expectEqualStrings("{\"count\":2}", parsed_obj.data.?.text);

    const parsed_str = try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"surface\":\"dash\",\"mime\":\"text/html\",\"content\":\"<div/>\",\"data\":\"{\\\"count\\\": 2}\"}",
        .{},
    );
    try testing.expectEqualStrings("{\"count\":2}", parsed_str.data.?.text);

    try testing.expectError(
        error.UnexpectedToken,
        std.json.parseFromSliceLeaky(
            Args,
            arena,
            "{\"surface\":\"dash\",\"mime\":\"text/html\",\"content\":\"<div/>\",\"data\":\"not-json\"}",
            .{},
        ),
    );
}

//! Clipboard contents for the TUI: image encoding and dropped file paths for
//! paste, and the items for a copy.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");

const ui_content = @import("../protocol/content.zig");
const jig_testing = @import("../testing.zig");
const markdown = @import("text/markdown.zig");
const selections = @import("view/selection.zig");

/// An image with its bytes in base64. The caller owns both strings.
pub const Image = ui_content.Image;

/// The image in the file that `text` names, or null when `text` is not the
/// path of one regular image file of at most `ui_content.max_image_bytes`.
/// Takes the forms that terminals paste for a dropped file: a plain or quoted
/// path, a path with backslash escapes, or a `file://` URL.
pub fn imageAtPath(gpa: Allocator, io: Io, text: []const u8) Allocator.Error!?Image {
    var raw = std.mem.trim(u8, text, " \t\r\n");
    var single_quoted = false;
    if (raw.len >= 2 and (raw[0] == '\'' or raw[0] == '"') and raw[raw.len - 1] == raw[0]) {
        single_quoted = raw[0] == '\'';
        raw = raw[1 .. raw.len - 1];
    }
    if (raw.len == 0 or std.mem.findAny(u8, raw, "\r\n") != null) return null;
    const buffer = try gpa.alloc(u8, raw.len);
    defer gpa.free(buffer);
    const path = if (std.mem.startsWith(u8, raw, "file://localhost/"))
        std.Uri.percentDecodeBackwards(buffer, raw["file://localhost".len..])
    else if (std.mem.startsWith(u8, raw, "file://"))
        std.Uri.percentDecodeBackwards(buffer, raw["file://".len..])
    else if (single_quoted)
        raw
    else
        unescape(buffer, raw);
    if (!Io.Dir.path.isAbsolute(path)) return null;

    // Stat before reading so FIFOs do not hang and large non-images are skipped immediately.
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (stat.kind != .file or stat.size == 0 or stat.size > ui_content.max_image_bytes) return null;

    const file = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return null;
    defer file.close(io);

    // Sniff magic bytes before allocating up to max_image_bytes.
    var header_buf: [16]u8 = undefined;
    const head_len = file.readPositionalAll(io, &header_buf, 0) catch return null;
    if (ui_content.imageType(header_buf[0..head_len]) == null) return null;

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    const bytes = reader.interface.allocRemaining(
        gpa,
        .limited(ui_content.max_image_bytes + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(bytes);
    return encode(gpa, bytes);
}

/// `raw` without the backslashes that escape its characters, in `buffer`.
fn unescape(buffer: []u8, raw: []const u8) []u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        if (raw[index] == '\\' and index + 1 < raw.len) index += 1;
        buffer[len] = raw[index];
        len += 1;
    }
    return buffer[0..len];
}

/// `bytes` in base64 with its media type, or null when they are not an
/// image of at most `ui_content.max_image_bytes`.
pub fn encode(gpa: Allocator, bytes: []const u8) Allocator.Error!?Image {
    if (bytes.len > ui_content.max_image_bytes) return null;
    const media_type = ui_content.imageType(bytes) orelse return null;
    const encoder = std.base64.standard.Encoder;
    const data = try gpa.alloc(u8, encoder.calcSize(bytes.len));
    errdefer gpa.free(data);
    _ = encoder.encode(data, bytes);
    return .{ .media_type = try gpa.dupe(u8, media_type), .data = data };
}

const testing = std.testing;
const test_png = "\x89PNG\r\n\x1a\nrest";

/// The clipboard items for `copied`: HTML and Markdown, also offered as plain
/// text, when it has Markdown parts, and plain text otherwise.
pub fn items(arena: Allocator, copied: selections.Copied) Allocator.Error![]const vaxis.clipboard.Item {
    if (copied.markdown.len == 0) {
        return arena.dupe(vaxis.clipboard.Item, &.{.{ .mime = "text/plain", .data = copied.text }});
    }
    return arena.dupe(vaxis.clipboard.Item, &.{
        .{ .mime = "text/html", .data = try html(arena, copied) },
        .{ .mime = "text/markdown", .data = copied.text, .aliases = &.{"text/plain"} },
    });
}

/// The HTML for `copied`: its Markdown parts rendered, and each other part
/// as an escaped code block.
pub fn html(arena: Allocator, copied: selections.Copied) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (copied.markdown) |span| {
        try appendCode(arena, &out, copied.text[at..span.start]);
        const document = try markdown.parse(arena, copied.text[span.start..span.end], .{ .sources = false });
        try out.appendSlice(arena, try markdown.toHtml(arena, document.blocks));
        at = span.end;
    }
    try appendCode(arena, &out, copied.text[at..]);
    return out.items;
}

fn appendCode(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    const code = std.mem.trim(u8, text, "\n");
    if (code.len == 0) return;
    const block: markdown.Block = .{ .code = .{
        .text = .{ .text = try std.mem.concat(arena, u8, &.{ code, "\n" }), .pieces = &.{} },
    } };
    try out.appendSlice(arena, try markdown.toHtml(arena, &.{block}));
}

fn freeImage(image: Image) void {
    testing.allocator.free(image.media_type);
    testing.allocator.free(image.data);
}

test "a pasted path of an image file gives the image" {
    var tmp: jig_testing.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a shot.png", .data = test_png });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a\\b.png", .data = test_png });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "text" });

    var buffer: [768]u8 = undefined;
    const forms = [_][]const u8{
        try std.mem.print(&buffer, "{s}/a shot.png", .{tmp.path()}),
        try std.mem.print(buffer[128..], "'{s}/a shot.png' ", .{tmp.path()}),
        try std.mem.print(buffer[256..], "{s}/a\\ shot.png", .{tmp.path()}),
        try std.mem.print(buffer[384..], "file://{s}/a%20shot.png", .{tmp.path()}),
        try std.mem.print(buffer[512..], "file://localhost{s}/a%20shot.png", .{tmp.path()}),
        try std.mem.print(buffer[640..], "'{s}/a\\b.png'", .{tmp.path()}),
    };
    for (forms) |form| {
        const image = (try imageAtPath(testing.allocator, testing.io, form)) orelse return error.TestExpectedImage;
        defer freeImage(image);
        try testing.expectEqualStrings("image/png", image.media_type);
        var decoded: [test_png.len]u8 = undefined;
        try std.base64.standard.Decoder.decode(&decoded, image.data);
        try testing.expectEqualStrings(test_png, &decoded);
    }

    var other: [256]u8 = undefined;
    const text = try std.mem.print(&other, "{s}/notes.txt", .{tmp.path()});
    try testing.expectEqual(null, try imageAtPath(testing.allocator, testing.io, text));
    try testing.expectEqual(null, try imageAtPath(testing.allocator, testing.io, tmp.path()));
    try testing.expectEqual(null, try imageAtPath(testing.allocator, testing.io, "a few words"));
    try testing.expectEqual(null, try imageAtPath(testing.allocator, testing.io, "/no/such/file.png"));
}

test "a copy's HTML renders its Markdown parts and escapes other parts as code" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "<p><strong>a</strong></p>\n<pre><code>&lt;plain&gt; &amp; more\n</code></pre>\n<p><em>b</em></p>\n",
        try html(arena, .{
            .text = "**a**\n\n<plain> & more\n\n*b*",
            .markdown = &.{ .{ .start = 0, .end = 5 }, .{ .start = 23, .end = 26 } },
        }),
    );
    try std.testing.expectEqualStrings(
        "<p><em>b</em></p>\n<p><code>c</code></p>\n",
        try html(arena, .{
            .text = "*b*\n\n`c`",
            .markdown = &.{ .{ .start = 0, .end = 3 }, .{ .start = 5, .end = 8 } },
        }),
    );
    try std.testing.expectEqualStrings(
        "<p><em>b</em></p>\n<pre><code>out\n</code></pre>\n",
        try html(arena, .{ .text = "*b*\n\nout", .markdown = &.{.{ .start = 0, .end = 3 }} }),
    );
}

test "a copy with Markdown offers HTML and Markdown, and plain text otherwise" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rich = try items(arena, .{ .text = "**hi**", .markdown = &.{.{ .start = 0, .end = 6 }} });
    try std.testing.expectEqual(2, rich.len);
    try std.testing.expectEqualStrings("text/html", rich[0].mime);
    try std.testing.expectEqualStrings("<p><strong>hi</strong></p>\n", rich[0].data);
    try std.testing.expectEqualStrings("text/markdown", rich[1].mime);
    try std.testing.expectEqualStrings("**hi**", rich[1].data);
    try std.testing.expectEqualStrings("text/plain", rich[1].aliases[0]);

    const plain = try items(arena, .{ .text = "out" });
    try std.testing.expectEqual(1, plain.len);
    try std.testing.expectEqualStrings("text/plain", plain[0].mime);
    try std.testing.expectEqualStrings("out", plain[0].data);
}

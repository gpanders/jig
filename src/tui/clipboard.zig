//! Images from the system clipboard and from pasted file paths.

const std = @import("std");
const builtin = @import("builtin");
const ui_content = @import("../ui/content.zig");
const jig_testing = @import("../testing.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// An image with its bytes in base64. The caller owns both strings.
pub const Image = ui_content.Image;

/// The image in the system clipboard, or null when it holds none or the
/// platform has no tool to read it.
pub fn readImage(gpa: Allocator, io: Io, env: ?*const std.process.Environ.Map) Allocator.Error!?Image {
    const wayland = if (env) |map| map.get("WAYLAND_DISPLAY") != null else false;
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "osascript", "-e", "the clipboard as «class PNGf»" },
        .linux, .freebsd, .netbsd, .openbsd => if (wayland)
            &.{ "wl-paste", "--no-newline", "--type", "image/png" }
        else
            &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" },
        else => return null,
    };
    // osascript prints two hex digits for each byte.
    const limit = 2 * ui_content.max_image_bytes + 64;
    const result = std.process.run(gpa, io, .{
        .argv = argv,
        .environ_map = env,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(4096),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    if (builtin.os.tag != .macos) return encode(gpa, result.stdout);
    const bytes = try decodeAppleData(gpa, result.stdout) orelse return null;
    defer gpa.free(bytes);
    return encode(gpa, bytes);
}

/// The image in the file that `text` names, or null when `text` is not the
/// path of one image file of at most `ui_content.max_image_bytes`. Takes the
/// forms that terminals paste for a dropped file: a plain or quoted path,
/// a path with backslash escapes, or a `file://` URL.
pub fn imageAtPath(gpa: Allocator, io: Io, text: []const u8) Allocator.Error!?Image {
    var raw = std.mem.trim(u8, text, " \t\r\n");
    if (raw.len >= 2 and (raw[0] == '\'' or raw[0] == '"') and raw[raw.len - 1] == raw[0]) {
        raw = raw[1 .. raw.len - 1];
    }
    if (raw.len == 0 or std.mem.findScalar(u8, raw, '\n') != null) return null;
    const buffer = try gpa.alloc(u8, raw.len);
    defer gpa.free(buffer);
    const path = if (std.mem.startsWith(u8, raw, "file://"))
        std.Uri.percentDecodeBackwards(buffer, raw["file://".len..])
    else
        unescape(buffer, raw);
    if (!Io.Dir.path.isAbsolute(path)) return null;
    const bytes = Io.Dir.cwd().readFileAlloc(
        io,
        path,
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
fn encode(gpa: Allocator, bytes: []const u8) Allocator.Error!?Image {
    if (bytes.len > ui_content.max_image_bytes) return null;
    const media_type = ui_content.imageType(bytes) orelse return null;
    const encoder = std.base64.standard.Encoder;
    const data = try gpa.alloc(u8, encoder.calcSize(bytes.len));
    errdefer gpa.free(data);
    _ = encoder.encode(data, bytes);
    return .{ .media_type = try gpa.dupe(u8, media_type), .data = data };
}

/// The bytes in osascript's `«data PNGf<hex>»`, or null for other output.
fn decodeAppleData(gpa: Allocator, out: []const u8) Allocator.Error!?[]u8 {
    const prefix = "«data PNGf";
    const suffix = "»";
    const trimmed = std.mem.trimEnd(u8, out, "\r\n");
    if (!std.mem.startsWith(u8, trimmed, prefix) or !std.mem.endsWith(u8, trimmed, suffix)) return null;
    const hex = trimmed[prefix.len .. trimmed.len - suffix.len];
    if (hex.len % 2 != 0) return null;
    const bytes = try gpa.alloc(u8, hex.len / 2);
    _ = std.fmt.hexToBytes(bytes, hex) catch {
        gpa.free(bytes);
        return null;
    };
    return bytes;
}

const testing = std.testing;
const test_png = "\x89PNG\r\n\x1a\nrest";

fn freeImage(image: Image) void {
    testing.allocator.free(image.media_type);
    testing.allocator.free(image.data);
}

test "a pasted path of an image file gives the image" {
    var tmp = try jig_testing.TempDir.init();
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a shot.png", .data = test_png });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "text" });

    var buffer: [512]u8 = undefined;
    const forms = [_][]const u8{
        try std.mem.print(&buffer, "{s}/a shot.png", .{tmp.path()}),
        try std.mem.print(buffer[128..], "'{s}/a shot.png' ", .{tmp.path()}),
        try std.mem.print(buffer[256..], "{s}/a\\ shot.png", .{tmp.path()}),
        try std.mem.print(buffer[384..], "file://{s}/a%20shot.png", .{tmp.path()}),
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
    try testing.expectEqual(null, try imageAtPath(testing.allocator, testing.io, "a few words"));
    try testing.expectEqual(null, try imageAtPath(testing.allocator, testing.io, "/no/such/file.png"));
}

test "the clipboard data that osascript prints decodes to its bytes" {
    const printed = "«data PNGf89504E47»\n";
    const bytes = (try decodeAppleData(testing.allocator, printed)) orelse return error.TestExpectedImage;
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("\x89PNG", bytes);
    try testing.expectEqual(null, try decodeAppleData(testing.allocator, "some text\n"));
}

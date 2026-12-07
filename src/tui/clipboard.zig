//! Images from the system clipboard and from pasted file paths.
//!
//! Platform-specific clipboard readers live under `clipboard/` and are
//! temporary until libvaxis supports the Kitty clipboard protocol (OSC 5522 /
//! mode 5522, tracked in squawkbox jig-ui/T-134).

const std = @import("std");
const builtin = @import("builtin");
const ui_content = @import("../protocol/content.zig");
const jig_testing = @import("../testing.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const macos = @import("clipboard/macos.zig");
const unix = @import("clipboard/unix.zig");

const backend = switch (builtin.os.tag) {
    .macos => macos,
    .linux, .freebsd, .netbsd, .openbsd => unix,
    else => struct {
        pub fn readImageBytes(
            _: Allocator,
            _: Io,
            _: ?*const std.process.Environ.Map,
        ) Allocator.Error!?[]u8 {
            return null;
        }
    },
};

/// An image with its bytes in base64. The caller owns both strings.
pub const Image = ui_content.Image;

/// The image in the system clipboard, or null when it holds none or the
/// platform has no backend to read it.
pub fn readImage(gpa: Allocator, io: Io, env: ?*const std.process.Environ.Map) Allocator.Error!?Image {
    const bytes = try backend.readImageBytes(gpa, io, env) orelse return null;
    defer gpa.free(bytes);
    return encode(gpa, bytes);
}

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
    if (raw.len == 0 or std.mem.findScalar(u8, raw, '\n') != null) return null;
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
fn encode(gpa: Allocator, bytes: []const u8) Allocator.Error!?Image {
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

fn freeImage(image: Image) void {
    testing.allocator.free(image.media_type);
    testing.allocator.free(image.data);
}

test "a pasted path of an image file gives the image" {
    var tmp = try jig_testing.TempDir.init();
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

test {
    _ = backend;
}

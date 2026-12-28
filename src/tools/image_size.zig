//! Reads the size of an image from its header.

const std = @import("std");

const content = @import("../protocol/content.zig");
const helpers = @import("../testing.zig");

/// The size at which a viewer shows the image that starts with `bytes`. For a
/// JPEG, this is the size after the rotation in its Exif data. Null when the header has no
/// valid size or the format is not PNG, JPEG, GIF, or WebP.
pub fn read(bytes: []const u8) ?content.ImageSize {
    const mime = content.imageType(bytes) orelse return null;
    const size = if (std.mem.eql(u8, mime, "image/png"))
        readPng(bytes)
    else if (std.mem.eql(u8, mime, "image/jpeg"))
        readJpeg(bytes)
    else if (std.mem.eql(u8, mime, "image/gif"))
        readGif(bytes)
    else
        readWebp(bytes);
    const found = size orelse return null;
    return if (found.width == 0 or found.height == 0) null else found;
}

fn int(comptime T: type, bytes: []const u8, at: usize, endian: std.lang.Endian) ?T {
    const size = @divExact(@typeInfo(T).int.bits, 8);
    if (at > bytes.len or bytes.len - at < size) return null;
    return std.mem.readInt(T, bytes[at..][0..size], endian);
}

fn readPng(bytes: []const u8) ?content.ImageSize {
    if (bytes.len < 24) return null;
    if (int(u32, bytes, 8, .big) != 13 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    return .{
        .width = int(u32, bytes, 16, .big) orelse return null,
        .height = int(u32, bytes, 20, .big) orelse return null,
    };
}

fn readGif(bytes: []const u8) ?content.ImageSize {
    return .{
        .width = int(u16, bytes, 6, .little) orelse return null,
        .height = int(u16, bytes, 8, .little) orelse return null,
    };
}

fn readWebp(bytes: []const u8) ?content.ImageSize {
    if (bytes.len < 20) return null;
    const chunk = bytes[12..16];
    const data = bytes[20..];
    if (std.mem.eql(u8, chunk, "VP8X")) return .{
        .width = @as(u32, int(u24, data, 4, .little) orelse return null) + 1,
        .height = @as(u32, int(u24, data, 7, .little) orelse return null) + 1,
    };
    if (std.mem.eql(u8, chunk, "VP8L")) {
        if (data.len < 5 or data[0] != 0x2f) return null;
        const bits = int(u32, data, 1, .little) orelse return null;
        return .{ .width = (bits & 0x3fff) + 1, .height = (bits >> 14 & 0x3fff) + 1 };
    }
    if (!std.mem.eql(u8, chunk, "VP8 ")) return null;
    if (data.len < 10 or (data[0] & 1) != 0 or !std.mem.eql(u8, data[3..6], "\x9d\x01\x2a")) return null;
    return .{
        .width = (int(u16, data, 6, .little) orelse return null) & 0x3fff,
        .height = (int(u16, data, 8, .little) orelse return null) & 0x3fff,
    };
}

fn readJpeg(bytes: []const u8) ?content.ImageSize {
    var at: usize = 2;
    var sideways = false;
    while (at < bytes.len) {
        if (int(u8, bytes, at, .big) != 0xff) return null;
        const marker = int(u8, bytes, at + 1, .big) orelse return null;
        if (marker == 0xff) {
            at += 1;
            continue;
        }
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd8)) {
            at += 2;
            continue;
        }
        if (marker == 0xd9 or marker == 0xda) return null;
        const len = int(u16, bytes, at + 2, .big) orelse return null;
        if (len < 2) return null;
        switch (marker) {
            0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => {
                const height = int(u16, bytes, at + 5, .big) orelse return null;
                const width = int(u16, bytes, at + 7, .big) orelse return null;
                return if (sideways) .{ .width = height, .height = width } else .{ .width = width, .height = height };
            },
            0xe1 => {
                const end = @min(bytes.len, at + 2 + len);
                if (orientation(bytes[at + 4 .. @max(end, at + 4)])) |value| sideways = value >= 5 and value <= 8;
            },
            else => {},
        }
        at += 2 + @as(usize, len);
    }
    return null;
}

/// The Exif orientation in a JPEG's APP1 segment.
fn orientation(segment: []const u8) ?u16 {
    const tiff = std.mem.cutPrefix(u8, segment, "Exif\x00\x00") orelse return null;
    const endian: std.lang.Endian = if (std.mem.startsWith(u8, tiff, "MM"))
        .big
    else if (std.mem.startsWith(u8, tiff, "II"))
        .little
    else
        return null;
    if (int(u16, tiff, 2, endian) != 0x002a) return null;
    const directory: usize = int(u32, tiff, 4, endian) orelse return null;
    const count = int(u16, tiff, directory, endian) orelse return null;
    for (0..count) |index| {
        const entry = directory + 2 + index * 12;
        const tag = int(u16, tiff, entry, endian) orelse return null;
        if (tag != 0x0112) continue;
        if (int(u16, tiff, entry + 2, endian) != 3) return null;
        if (int(u32, tiff, entry + 4, endian) != 1) return null;
        return int(u16, tiff, entry + 8, endian);
    }
    return null;
}

const testing = std.testing;

fn expectSize(width: u32, height: u32, bytes: []const u8) !void {
    const want: content.ImageSize = .{ .width = width, .height = height };
    try testing.expectEqual(want, read(bytes));
    for (0..bytes.len) |len| if (read(bytes[0..len])) |found| try testing.expectEqual(want, found);
}

const jpeg_frame = "\xff\xc2\x00\x0b\x08\x00\x64\x00\xc8\x01\x01\x11\x00";

fn jpegWithOrientation(comptime value: u8) []const u8 {
    return "\xff\xd8\xff\xe1\x00\x22Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x01" ++
        "\x01\x12\x00\x03\x00\x00\x00\x01\x00" ++ .{value} ++ "\x00\x00\x00\x00\x00\x00" ++ jpeg_frame;
}

test "the size of an image is read from its header" {
    try expectSize(200, 100, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\xc8\x00\x00\x00\x64");
    try expectSize(200, 100, "GIF89a\xc8\x00\x64\x00");
    try expectSize(200, 100, "RIFF\x00\x00\x00\x00WEBPVP8 \x00\x00\x00\x00\x00\x00\x00\x9d\x01\x2a\xc8\x00\x64\x00");
    try expectSize(200, 100, "RIFF\x00\x00\x00\x00WEBPVP8L\x00\x00\x00\x00\x2f\xc7\xc0\x18\x00");
    try expectSize(200, 100, "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\xc7\x00\x00\x63\x00\x00");
    try expectSize(200, 100, "\xff\xd8\xff\xe0\x00\x04ab\xff" ++ jpeg_frame);
}

test "the size of a JPEG accounts for its Exif rotation" {
    try expectSize(200, 100, comptime jpegWithOrientation(3));
    try testing.expectEqual(content.ImageSize{ .width = 100, .height = 200 }, read(comptime jpegWithOrientation(6)));
}

test "an image without a valid size in its header has no size" {
    try testing.expectEqual(null, read(""));
    try testing.expectEqual(null, read("<svg width=\"200\" height=\"100\"></svg>"));
    try testing.expectEqual(null, read("GIF89a\x00\x00\x64\x00"));
    try testing.expectEqual(null, read("\x89PNG\r\n\x1a\n\x00\x00\x00\x0cIHDR\x00\x00\x00\xc8\x00\x00\x00\x64"));
    try testing.expectEqual(null, read("RIFF\x00\x00\x00\x00WEBPVP8L\x00\x00\x00\x00\x00\xc7\xc0\x18\x00"));
    const vp8_nonkey = "RIFF\x00\x00\x00\x00WEBPVP8 \x00\x00\x00\x00\x01\x00\x00\x9d\x01\x2a\xc8\x00\x64\x00";
    const vp8_bad_code = "RIFF\x00\x00\x00\x00WEBPVP8 \x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xc8\x00\x64\x00";
    try testing.expectEqual(null, read(vp8_nonkey));
    try testing.expectEqual(null, read(vp8_bad_code));
    try testing.expectEqual(null, read("\xff\xd8\xff\xda\x00\x02" ++ jpeg_frame));
    try testing.expectEqual(null, read("\xff\xd8\xff\xe0\x00\x00" ++ jpeg_frame));
    try expectSize(200, 100, "\xff\xd8\xff\x01\xff\xd0" ++ jpeg_frame);
    const bad_exif = "\xff\xd8\xff\xe1\x00\x22Exif\x00\x00XX\x00\x2a\x08\x00\x00\x00\x01\x00" ++
        "\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00" ++ jpeg_frame;
    try expectSize(200, 100, bad_exif);
}

fn readAny(bytes: []const u8) anyerror!void {
    const size = read(bytes) orelse return;
    try testing.expect(size.width > 0 and size.height > 0);
}

test "fuzz the size of an image" {
    try helpers.fuzzBytes(256, readAny, &.{
        "\xff\xd8\xff" ++ jpeg_frame,
        jpegWithOrientation(6),
        "RIFF\x00\x00\x00\x00WEBPVP8L\x00\x00\x00\x00\x2f\xc7\xc0\x18\x00",
    });
}

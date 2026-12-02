//! PNG images in the transcript and their copies in a terminal with the
//! kitty graphics protocol.

const std = @import("std");
const vaxis = @import("vaxis");

const Allocator = std.mem.Allocator;
const base64 = std.base64.standard;

pub const mime_png = "image/png";

/// An image in the store, with its size in pixels.
pub const Picture = struct {
    id: u32,
    width: u16,
    height: u16,
};

/// The images of a transcript, as base64 PNG data. An image's id is its
/// index plus one, so ids start again after `clear`.
pub const Images = struct {
    data: std.ArrayList([]const u8) = .empty,
    /// Counts the times the store emptied, so a terminal can drop its copies.
    epoch: u32 = 0,

    pub fn deinit(self: *Images, gpa: Allocator) void {
        for (self.data.items) |item| gpa.free(item);
        self.data.deinit(gpa);
        self.* = undefined;
    }

    /// Stores a copy of `png` (base64). Returns null when `png` is not a PNG.
    pub fn add(self: *Images, gpa: Allocator, png: []const u8) Allocator.Error!?Picture {
        const size = pngSize(png) orelse return null;
        try self.data.ensureUnusedCapacity(gpa, 1);
        self.data.appendAssumeCapacity(try gpa.dupe(u8, png));
        return .{ .id = @intCast(self.data.items.len), .width = size.width, .height = size.height };
    }

    pub fn get(self: *const Images, id: u32) ?[]const u8 {
        if (id == 0 or id > self.data.items.len) return null;
        return self.data.items[id - 1];
    }

    pub fn clear(self: *Images, gpa: Allocator) void {
        for (self.data.items) |item| gpa.free(item);
        self.data.clearRetainingCapacity();
        self.epoch +%= 1;
    }
};

/// The width and height of a base64 PNG, from its header.
pub fn pngSize(png: []const u8) ?struct { width: u16, height: u16 } {
    // The signature and the start of the IHDR chunk, which holds the size.
    const encoded_header = 32;
    if (png.len < encoded_header) return null;
    var header: [24]u8 = undefined;
    base64.Decoder.decode(&header, png[0..encoded_header]) catch return null;
    if (!std.mem.eql(u8, header[0..8], "\x89PNG\r\n\x1a\n")) return null;
    if (!std.mem.eql(u8, header[12..16], "IHDR")) return null;
    const width = std.mem.readInt(u32, header[16..20], .big);
    const height = std.mem.readInt(u32, header[20..24], .big);
    if (width == 0 or height == 0) return null;
    if (width > std.math.maxInt(u16) or height > std.math.maxInt(u16)) return null;
    return .{ .width = @intCast(width), .height = @intCast(height) };
}

/// The most base64 bytes in one escape sequence.
const chunk_bytes = 4096;

/// Sends `png` (base64) to the terminal as image `id` without showing it.
/// The terminal sends no reply.
pub fn transmit(writer: *std.Io.Writer, id: u32, png: []const u8) std.Io.Writer.Error!void {
    var rest = png;
    var first = true;
    while (first or rest.len > 0) {
        const chunk = rest[0..@min(rest.len, chunk_bytes)];
        rest = rest[chunk.len..];
        const more: u1 = @intFromBool(rest.len > 0);
        if (first) {
            try writer.print("\x1b_Ga=t,f=100,q=2,i={d},m={d};{s}\x1b\\", .{ id, more, chunk });
        } else {
            try writer.print("\x1b_Gq=2,m={d};{s}\x1b\\", .{ more, chunk });
        }
        first = false;
    }
}

/// Deletes every image in the terminal and frees its data.
pub const delete_all = "\x1b_Ga=D,d=A,q=2\x1b\\";

/// Which images the terminal holds.
pub const Uploads = struct {
    sent: std.DynamicBitSetUnmanaged = .{},
    epoch: u32 = 0,

    pub fn deinit(self: *Uploads, gpa: Allocator) void {
        self.sent.deinit(gpa);
        self.* = undefined;
    }

    /// Marks every image as missing from the terminal.
    pub fn forget(self: *Uploads) void {
        self.sent.unsetAll();
    }

    /// Sends each image that `cells` place and the terminal lacks. When the
    /// store emptied since the last call, first deletes the terminal's images.
    pub fn send(
        self: *Uploads,
        gpa: Allocator,
        writer: *std.Io.Writer,
        images: *const Images,
        cells: []const vaxis.Cell,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        if (self.epoch != images.epoch) {
            self.epoch = images.epoch;
            self.sent.unsetAll();
            try writer.writeAll(delete_all);
        }
        for (cells) |cell| {
            const placement = cell.image orelse continue;
            const id = placement.img_id;
            const png = images.get(id) orelse continue;
            if (id >= self.sent.bit_length) try self.sent.resize(gpa, @max(id + 1, self.sent.bit_length * 2), false);
            if (self.sent.isSet(id)) continue;
            try transmit(writer, id, png);
            self.sent.set(id);
        }
    }
};

const testing = std.testing;

/// A 2 by 3 PNG, in base64.
pub const test_png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAYAAAC56t6BAAAAEUlEQVR4nGP4vkj6Pwgz" ++
    "YDAA3AsQM9Rz9gUAAAAASUVORK5CYII=";

test "the size of a PNG comes from its header" {
    const size = pngSize(test_png).?;
    try testing.expectEqual(2, size.width);
    try testing.expectEqual(3, size.height);
    try testing.expectEqual(null, pngSize("R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="));
    try testing.expectEqual(null, pngSize("iVBORw0K"));
}

test "the store keeps a copy of each PNG and numbers them from one" {
    var images: Images = .{};
    defer images.deinit(testing.allocator);
    const first = (try images.add(testing.allocator, test_png)).?;
    const second = (try images.add(testing.allocator, test_png)).?;
    try testing.expectEqual(1, first.id);
    try testing.expectEqual(2, second.id);
    try testing.expectEqual(2, first.width);
    try testing.expectEqual(null, try images.add(testing.allocator, "not a png at all, not even close"));
    try testing.expectEqualStrings(test_png, images.get(2).?);
    try testing.expectEqual(null, images.get(3));

    images.clear(testing.allocator);
    try testing.expectEqual(null, images.get(1));
    try testing.expectEqual(1, (try images.add(testing.allocator, test_png)).?.id);
}

test "a long image goes to the terminal in chunks" {
    const full: [chunk_bytes]u8 = @splat('A');
    const png = full ++ "AAAA";
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try transmit(&out.writer, 7, png[0..]);
    try testing.expectEqualStrings(
        "\x1b_Ga=t,f=100,q=2,i=7,m=1;" ++ full ++ "\x1b\\" ++ "\x1b_Gq=2,m=0;AAAA\x1b\\",
        out.written(),
    );
}

test "each placed image goes to the terminal once, and again after the store empties" {
    var images: Images = .{};
    defer images.deinit(testing.allocator);
    const picture = (try images.add(testing.allocator, test_png)).?;
    var uploads: Uploads = .{};
    defer uploads.deinit(testing.allocator);
    const placed: vaxis.Cell = .{ .image = .{ .img_id = picture.id, .options = .{} } };
    const cells = [_]vaxis.Cell{ .{}, placed, placed, .{ .image = .{ .img_id = 9, .options = .{} } } };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try uploads.send(testing.allocator, &out.writer, &images, &cells);
    try testing.expectEqualStrings("\x1b_Ga=t,f=100,q=2,i=1,m=0;" ++ test_png ++ "\x1b\\", out.written());

    out.clearRetainingCapacity();
    try uploads.send(testing.allocator, &out.writer, &images, &cells);
    try testing.expectEqualStrings("", out.written());

    images.clear(testing.allocator);
    _ = try images.add(testing.allocator, test_png);
    try uploads.send(testing.allocator, &out.writer, &images, &cells);
    try testing.expectEqualStrings(
        delete_all ++ "\x1b_Ga=t,f=100,q=2,i=1,m=0;" ++ test_png ++ "\x1b\\",
        out.written(),
    );

    out.clearRetainingCapacity();
    uploads.forget();
    try uploads.send(testing.allocator, &out.writer, &images, &cells);
    try testing.expectEqualStrings("\x1b_Ga=t,f=100,q=2,i=1,m=0;" ++ test_png ++ "\x1b\\", out.written());
}

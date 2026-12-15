//! PNG images in the transcript and their copies in a terminal with the
//! kitty graphics protocol.

const std = @import("std");
const vaxis = @import("vaxis");

const Allocator = std.mem.Allocator;
const base64 = std.base64.standard;
const kitty = vaxis.graphics.kitty;

pub const mime_png = "image/png";

/// Image ID base reserved for TUI chrome icons, disjoint from transcript stores
/// and valid for Unicode placeholders (nonzero top and middle bytes).
pub const ui_base: u32 = 0x4010_0000;

/// First placeholder-safe image ID base assigned to transcript stores.
pub const first_base: u32 = 0x0110_0000;

/// An image in the store, with its size in pixels.
pub const Picture = struct {
    id: u32,
    width: u16,
    height: u16,
};

/// The images of a transcript, as base64 PNG data. An image's id is
/// `base` plus its index plus one, so ids start again after `clear`.
pub const Images = struct {
    data: std.ArrayList([]const u8) = .empty,
    /// Stores that show at the same time need bases at least `span` apart.
    base: u32 = 0,
    /// Counts the times the store emptied, so a terminal can drop its copies.
    epoch: u32 = 0,

    pub fn deinit(self: *Images, gpa: Allocator) void {
        for (self.data.items) |item| gpa.free(item);
        self.data.deinit(gpa);
        self.* = undefined;
    }

    /// The most images that a store holds.
    pub const span: u32 = 1 << 20;

    /// Stores a copy of `png` (base64). Returns null when `png` is not a PNG
    /// or the store is full.
    pub fn add(self: *Images, gpa: Allocator, png: []const u8) Allocator.Error!?Picture {
        const size = pngSize(png) orelse return null;
        if (self.data.items.len >= span or self.base > std.math.maxInt(u32) - span) return null;
        try self.data.ensureUnusedCapacity(gpa, 1);
        self.data.appendAssumeCapacity(try gpa.dupe(u8, png));
        const index: u32 = @intCast(self.data.items.len);
        return .{ .id = self.base + index, .width = size.width, .height = size.height };
    }

    pub fn get(self: *const Images, id: u32) ?[]const u8 {
        if (id <= self.base or id - self.base > self.data.items.len) return null;
        return self.data.items[id - self.base - 1];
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

/// Sends `png` (base64) to the terminal as image `id` without showing it.
/// The terminal sends no reply.
pub fn transmit(writer: *std.Io.Writer, id: u32, png: []const u8) std.Io.Writer.Error!void {
    const cmd: kitty.Command = .{
        .op = .{ .transmit = .{ .format = .png } },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.writeChunked(writer, png);
}

/// Sends straight RGBA pixels (base64) of `width` by `height` pixels to the
/// terminal as image `id` without showing it. The terminal sends no reply.
pub fn transmitRgba(
    writer: *std.Io.Writer,
    id: u32,
    width: u16,
    height: u16,
    rgba_b64: []const u8,
) std.Io.Writer.Error!void {
    std.debug.assert(width > 0);
    std.debug.assert(height > 0);
    std.debug.assert(rgba_b64.len == base64.Encoder.calcSize(@as(usize, width) * height * 4));
    const cmd: kitty.Command = .{
        .op = .{ .transmit = .{ .format = .rgba, .width = width, .height = height } },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.writeChunked(writer, rgba_b64);
}

/// Appends one straight RGBA animation frame (base64) of `width` by `height`
/// pixels to existing image `id` with `gap_ms` display duration (`a=f`).
pub fn transmitFrame(
    vx: ?*vaxis.Vaxis,
    gpa: Allocator,
    writer: *std.Io.Writer,
    id: u32,
    width: u16,
    height: u16,
    rgba_b64: []const u8,
    gap_ms: u16,
) (Allocator.Error || std.Io.Writer.Error)!void {
    std.debug.assert(width > 0);
    std.debug.assert(height > 0);
    std.debug.assert(rgba_b64.len == base64.Encoder.calcSize(@as(usize, width) * height * 4));
    const gap: i32 = @intCast(@max(gap_ms, 1));
    if (vx) |v| {
        v.addFrame(gpa, writer, vaxis.Image.init(id, width, height), .{ .base64 = rgba_b64 }, .{
            .format = .rgba,
            .width = width,
            .height = height,
            .gap = gap,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            else => return,
        };
        return;
    }
    const cmd: kitty.Command = .{
        .op = .{ .frame = .{
            .transmission = .{ .format = .rgba, .width = width, .height = height },
            .gap = gap,
        } },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.writeChunked(writer, rgba_b64);
}

/// Starts infinite animation playback on image `id` and sets frame 1's gap to
/// `gap_ms` (`a=a,s=3,v=1`).
pub fn animateLoop(vx: ?*vaxis.Vaxis, writer: *std.Io.Writer, id: u32, gap_ms: u16) std.Io.Writer.Error!void {
    const anim: kitty.Animation = .{
        .state = .loop,
        .loops = 1,
        .frame = 1,
        .gap = @intCast(@max(gap_ms, 1)),
    };
    if (vx) |v| {
        v.animate(writer, vaxis.Image.init(id, 1, 1), anim) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => return,
        };
        return;
    }
    const cmd: kitty.Command = .{
        .op = .{ .animate = anim },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.write(writer, null);
}

/// Which images of one store the terminal holds.
pub const Uploads = struct {
    sent: std.DynamicBitSetUnmanaged = .{},
    epoch: u32 = 0,

    pub fn deinit(self: *Uploads, gpa: Allocator) void {
        self.sent.deinit(gpa);
        self.* = undefined;
    }

    pub fn markMissing(self: *Uploads) void {
        self.sent.unsetAll();
    }

    /// Deletes every image in the terminal belonging to a store at `base`.
    /// When `vx` is provided, also marks matching placements stale in vaxis's
    /// incremental placement cache.
    pub fn deleteRange(vx: ?*vaxis.Vaxis, writer: *std.Io.Writer, base: u32) std.Io.Writer.Error!void {
        const first = base +| 1;
        const last = base +| Images.span;
        if (vx) |v| {
            try v.deleteImages(writer, .{ .id_range = .{ .first = first, .last = last } }, .{ .free = true });
            return;
        }
        const cmd: kitty.Command = .{
            .op = .{ .delete = .{
                .target = .{ .id_range = .{ .first = first, .last = last } },
                .free = true,
            } },
            .quiet = .all,
        };
        try cmd.write(writer, null);
    }

    /// Sends each image of `images` that `cells` place and the terminal
    /// lacks. When the store emptied since the last call, first deletes the
    /// terminal's images in the store's ids.
    pub fn send(
        self: *Uploads,
        gpa: Allocator,
        vx: ?*vaxis.Vaxis,
        writer: *std.Io.Writer,
        images: *const Images,
        cells: []const vaxis.Cell,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        if (self.epoch != images.epoch) {
            self.epoch = images.epoch;
            self.sent.unsetAll();
            try deleteRange(vx, writer, images.base);
        }
        for (cells) |cell| {
            const placement = cell.image orelse continue;
            const id = placement.img_id;
            const png = images.get(id) orelse continue;
            const index = id - images.base;
            if (index >= self.sent.bit_length) {
                try self.sent.resize(gpa, @max(index + 1, self.sent.bit_length * 2), false);
            }
            if (self.sent.isSet(index)) continue;
            try transmit(writer, id, png);
            self.sent.set(index);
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

test "stores with different bases number their images apart" {
    var first: Images = .{};
    defer first.deinit(testing.allocator);
    var second: Images = .{ .base = Images.span };
    defer second.deinit(testing.allocator);
    try testing.expectEqual(1, (try first.add(testing.allocator, test_png)).?.id);
    const picture = (try second.add(testing.allocator, test_png)).?;
    try testing.expectEqual(Images.span + 1, picture.id);
    try testing.expectEqualStrings(test_png, second.get(picture.id).?);
    try testing.expectEqual(null, second.get(1));
    try testing.expectEqual(null, first.get(picture.id));
}

test "a long image goes to the terminal in chunks" {
    const full: [kitty.max_chunk_len]u8 = @splat('A');
    const png = full ++ "AAAA";
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try transmit(&out.writer, 7, png[0..]);
    try testing.expectEqualStrings(
        "\x1b_Gf=100,i=7,q=2,m=1;" ++ full ++ "\x1b\\" ++ "\x1b_Gq=2,m=0;AAAA\x1b\\",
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
    try uploads.send(testing.allocator, null, &out.writer, &images, &cells);
    try testing.expectEqualStrings("\x1b_Gf=100,i=1,q=2;" ++ test_png ++ "\x1b\\", out.written());

    out.clearRetainingCapacity();
    try uploads.send(testing.allocator, null, &out.writer, &images, &cells);
    try testing.expectEqualStrings("", out.written());

    images.clear(testing.allocator);
    _ = try images.add(testing.allocator, test_png);
    try uploads.send(testing.allocator, null, &out.writer, &images, &cells);
    try testing.expectEqualStrings(
        "\x1b_Ga=d,d=R,x=1,y=1048576,q=2\x1b\\" ++ "\x1b_Gf=100,i=1,q=2;" ++ test_png ++ "\x1b\\",
        out.written(),
    );

    out.clearRetainingCapacity();
    uploads.markMissing();
    try uploads.send(testing.allocator, null, &out.writer, &images, &cells);
    try testing.expectEqualStrings("\x1b_Gf=100,i=1,q=2;" ++ test_png ++ "\x1b\\", out.written());
}

test "transmitRgba emits a kitty graphics f=32 header with pixel dimensions" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try transmitRgba(&out.writer, ui_base + 1, 1, 1, "AAAAAA==");
    const expected = try testing.allocator.print(
        "\x1b_Gf=32,s=1,v=1,i={d},q=2;AAAAAA==\x1b\\",
        .{ui_base + 1},
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, out.written());
}

test "transmitFrame and animateLoop emit kitty animation commands" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try transmitFrame(null, testing.allocator, &out.writer, ui_base + 1, 1, 1, "AAAAAA==", 83);
    try animateLoop(null, &out.writer, ui_base + 1, 83);
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "z=83") != null);
    try testing.expect(std.mem.find(u8, out.written(), "a=a,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "s=3,v=1") != null);
}

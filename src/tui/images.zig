//! PNG images in the transcript and their copies in a terminal with the
//! kitty graphics protocol.

const std = @import("std");
const vaxis = @import("vaxis");

const Allocator = std.mem.Allocator;
const base64 = std.base64.standard;
const kitty = vaxis.graphics.kitty;

pub const mime_png = "image/png";

/// Source of terminal-unique kitty image IDs. Backed by `Vaxis.reserveImageId`
/// when a terminal is open, and a process-wide counter in headless tests.
pub const IdAllocator = struct {
    vx: ?*vaxis.Vaxis = null,

    var fallback: std.atomic.Value(u32) = .init(0x0100_0100);

    pub fn next(self: IdAllocator) u32 {
        if (self.vx) |vx| return vx.reserveImageId();
        return fallback.fetchAdd(1, .monotonic);
    }
};

/// An image in the store, with its size in pixels.
pub const Picture = struct {
    id: u32,
    width: u16,
    height: u16,
};

/// The images of a transcript, as base64 PNG data keyed by their reserved
/// kitty image ID.
pub const Images = struct {
    ids: IdAllocator = .{},
    entries: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    /// Counts the times the store emptied, so a terminal can drop its copies.
    epoch: u32 = 0,

    pub fn deinit(self: *Images, gpa: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |item| gpa.free(item.*);
        self.entries.deinit(gpa);
        self.* = undefined;
    }

    pub fn count(self: *const Images) usize {
        return self.entries.count();
    }

    /// Stores a copy of `png` (base64) under a fresh reserved image ID.
    /// Returns null when `png` is not a valid PNG.
    pub fn add(self: *Images, gpa: Allocator, png: []const u8) Allocator.Error!?Picture {
        const size = pngSize(png) orelse return null;
        const copy = try gpa.dupe(u8, png);
        errdefer gpa.free(copy);
        const id = self.ids.next();
        try self.entries.put(gpa, id, copy);
        return .{ .id = id, .width = size.width, .height = size.height };
    }

    pub fn get(self: *const Images, id: u32) ?[]const u8 {
        return self.entries.get(id);
    }

    pub fn clear(self: *Images, gpa: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |item| gpa.free(item.*);
        self.entries.clearRetainingCapacity();
        self.epoch +%= 1;
    }
};

/// The width and height of a base64 PNG, from its header.
pub fn pngSize(png: []const u8) ?struct { width: u16, height: u16 } {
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

/// Sends `png` (base64) to the terminal under reserved image `id` without
/// showing it. The terminal sends no reply.
pub fn transmit(
    vx: ?*vaxis.Vaxis,
    gpa: Allocator,
    writer: *std.Io.Writer,
    id: u32,
    png: []const u8,
) (Allocator.Error || std.Io.Writer.Error)!void {
    if (vx) |v| {
        _ = v.transmit(gpa, writer, .{ .base64 = png }, .{
            .format = .png,
            .width = 1,
            .height = 1,
            .quiet = .all,
            .id = id,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            else => return,
        };
        return;
    }
    const cmd: kitty.Command = .{
        .op = .{ .transmit = .{ .format = .png } },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.writeChunked(writer, png);
}

/// Sends straight RGBA pixels (base64) of `width` by `height` pixels to the
/// terminal under reserved image `id` without showing it.
pub fn transmitRgba(
    vx: ?*vaxis.Vaxis,
    gpa: Allocator,
    writer: *std.Io.Writer,
    id: u32,
    width: u16,
    height: u16,
    rgba_b64: []const u8,
) (Allocator.Error || std.Io.Writer.Error)!void {
    std.debug.assert(width > 0);
    std.debug.assert(height > 0);
    std.debug.assert(rgba_b64.len == base64.Encoder.calcSize(@as(usize, width) * height * 4));
    if (vx) |v| {
        _ = v.transmit(gpa, writer, .{ .base64 = rgba_b64 }, .{
            .format = .rgba,
            .width = width,
            .height = height,
            .quiet = .all,
            .id = id,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            else => return,
        };
        return;
    }
    const cmd: kitty.Command = .{
        .op = .{ .transmit = .{ .format = .rgba, .width = width, .height = height } },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.writeChunked(writer, rgba_b64);
}

/// Deletes image `id` and its placements from the terminal.
pub fn freeImage(vx: ?*vaxis.Vaxis, writer: *std.Io.Writer, id: u32) std.Io.Writer.Error!void {
    if (vx) |v| {
        try v.deleteImages(writer, .{ .image = .{ .id = id } }, .{ .free = true });
        return;
    }
    const cmd: kitty.Command = .{
        .op = .{ .delete = .{
            .target = .image,
            .free = true,
        } },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.write(writer, null);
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
    sent: std.AutoHashMapUnmanaged(u32, void) = .empty,
    epoch: u32 = 0,

    pub fn deinit(self: *Uploads, gpa: Allocator) void {
        self.sent.deinit(gpa);
        self.* = undefined;
    }

    pub fn markMissing(self: *Uploads) void {
        self.sent.clearRetainingCapacity();
    }

    /// Deletes every uploaded image tracked for this store from the terminal.
    pub fn deleteAll(self: *Uploads, vx: ?*vaxis.Vaxis, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var it = self.sent.keyIterator();
        while (it.next()) |id| {
            try freeImage(vx, writer, id.*);
        }
        self.sent.clearRetainingCapacity();
    }

    /// Sends each image of `images` that `cells` place and the terminal
    /// lacks. When the store emptied since the last call, first deletes the
    /// terminal's previously uploaded copies.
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
            try self.deleteAll(vx, writer);
        }
        for (cells) |cell| {
            const placement = cell.image orelse continue;
            const id = placement.img_id;
            const png = images.get(id) orelse continue;
            if (self.sent.contains(id)) continue;
            try transmit(vx, gpa, writer, id, png);
            try self.sent.put(gpa, id, {});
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

test "the store keeps a copy of each PNG under unique ids" {
    var store: Images = .{};
    defer store.deinit(testing.allocator);
    const first = (try store.add(testing.allocator, test_png)).?;
    const second = (try store.add(testing.allocator, test_png)).?;
    try testing.expect(first.id != second.id);
    try testing.expectEqual(2, first.width);
    try testing.expectEqual(null, try store.add(testing.allocator, "not a png at all, not even close"));
    try testing.expectEqualStrings(test_png, store.get(second.id).?);
    try testing.expectEqual(null, store.get(1));

    store.clear(testing.allocator);
    try testing.expectEqual(null, store.get(first.id));
    const third = (try store.add(testing.allocator, test_png)).?;
    try testing.expect(third.id != first.id);
    try testing.expect(third.id != second.id);
}

test "two stores reserve distinct ids from vaxis" {
    var env_map = try std.testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    var vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer writer.deinit();
    defer vx.deinit(testing.allocator, &writer.writer);
    vx.caps.kitty_graphics = true;

    var first: Images = .{ .ids = .{ .vx = &vx } };
    defer first.deinit(testing.allocator);
    var second: Images = .{ .ids = .{ .vx = &vx } };
    defer second.deinit(testing.allocator);

    const a = (try first.add(testing.allocator, test_png)).?;
    const b = (try second.add(testing.allocator, test_png)).?;
    try testing.expect(a.id != b.id);
    try testing.expectEqualStrings(test_png, second.get(b.id).?);
    try testing.expectEqual(null, second.get(a.id));
    try testing.expectEqual(null, first.get(b.id));

    var uploads: Uploads = .{};
    defer uploads.deinit(testing.allocator);
    const cells = [_]vaxis.Cell{.{ .image = .{ .img_id = a.id, .options = .{} } }};
    try uploads.send(testing.allocator, &vx, &writer.writer, &first, &cells);
    const want_tx = try testing.allocator.print("\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\", .{a.id});
    defer testing.allocator.free(want_tx);
    try testing.expectEqualStrings(want_tx, writer.written());

    writer.clearRetainingCapacity();
    first.clear(testing.allocator);
    try uploads.send(testing.allocator, &vx, &writer.writer, &first, &.{});
    const want_del = try testing.allocator.print("\x1b_Ga=d,d=I,i={d},q=1\x1b\\", .{a.id});
    defer testing.allocator.free(want_del);
    try testing.expectEqualStrings(want_del, writer.written());
}

test "a long image goes to the terminal in chunks" {
    const full: [kitty.max_chunk_len]u8 = @splat('A');
    const png = full ++ "AAAA";
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try transmit(null, testing.allocator, &out.writer, 7, png[0..]);
    try testing.expectEqualStrings(
        "\x1b_Gf=100,i=7,q=2,m=1;" ++ full ++ "\x1b\\" ++ "\x1b_Gq=2,m=0;AAAA\x1b\\",
        out.written(),
    );
}

test "each placed image goes to the terminal once, and again after the store empties" {
    var store: Images = .{};
    defer store.deinit(testing.allocator);
    const picture = (try store.add(testing.allocator, test_png)).?;
    var uploads: Uploads = .{};
    defer uploads.deinit(testing.allocator);
    const placed: vaxis.Cell = .{ .image = .{ .img_id = picture.id, .options = .{} } };
    const cells = [_]vaxis.Cell{ .{}, placed, placed, .{ .image = .{ .img_id = 9, .options = .{} } } };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try uploads.send(testing.allocator, null, &out.writer, &store, &cells);
    const want_first = try testing.allocator.print("\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\", .{picture.id});
    defer testing.allocator.free(want_first);
    try testing.expectEqualStrings(want_first, out.written());

    out.clearRetainingCapacity();
    try uploads.send(testing.allocator, null, &out.writer, &store, &cells);
    try testing.expectEqualStrings("", out.written());

    store.clear(testing.allocator);
    const next_picture = (try store.add(testing.allocator, test_png)).?;
    const next_cells = [_]vaxis.Cell{.{ .image = .{ .img_id = next_picture.id, .options = .{} } }};
    try uploads.send(testing.allocator, null, &out.writer, &store, &next_cells);
    const want_reload = try testing.allocator.print(
        "\x1b_Ga=d,d=I,i={d},q=2\x1b\\\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\",
        .{ picture.id, next_picture.id },
    );
    defer testing.allocator.free(want_reload);
    try testing.expectEqualStrings(want_reload, out.written());

    out.clearRetainingCapacity();
    uploads.markMissing();
    try uploads.send(testing.allocator, null, &out.writer, &store, &next_cells);
    const want_reupload = try testing.allocator.print(
        "\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\",
        .{next_picture.id},
    );
    defer testing.allocator.free(want_reupload);
    try testing.expectEqualStrings(want_reupload, out.written());
}

test "transmitRgba emits a kitty graphics f=32 header with pixel dimensions" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try transmitRgba(null, testing.allocator, &out.writer, 0x0100_0101, 1, 1, "AAAAAA==");
    const expected = try testing.allocator.print(
        "\x1b_Gf=32,s=1,v=1,i={d},q=2;AAAAAA==\x1b\\",
        .{@as(u32, 0x0100_0101)},
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, out.written());
}

test "transmitFrame and animateLoop emit kitty animation commands" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try transmitFrame(null, testing.allocator, &out.writer, 0x0100_0101, 1, 1, "AAAAAA==", 83);
    try animateLoop(null, &out.writer, 0x0100_0101, 83);
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "z=83") != null);
    try testing.expect(std.mem.find(u8, out.written(), "a=a,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "s=3,v=1") != null);
}

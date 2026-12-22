//! PNG images in the transcript and their copies in a terminal with the
//! kitty graphics protocol.

const std = @import("std");
const vaxis = @import("vaxis");
const png_codec = @import("png.zig");

const Allocator = std.mem.Allocator;
const base64 = std.base64.standard;
const kitty = vaxis.graphics.kitty;

pub const mime_png = "image/png";
pub const max_display_pixels: u64 = png_codec.max_display_pixels;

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
/// kitty image ID. Oversized PNGs are lazily downscaled on first upload to fit
/// within `max_pixels`.
pub const Images = struct {
    pub const Entry = struct {
        data: []const u8,
        bytes: u64,
        orig_bytes: u64,
        downscaled: bool = false,
    };

    ids: IdAllocator = .{},
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    max_pixels: u64 = max_display_pixels,
    /// Counts the times the store emptied, so a terminal can drop its copies.
    epoch: u32 = 0,

    pub fn deinit(self: *Images, gpa: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |item| gpa.free(item.data);
        self.entries.deinit(gpa);
        self.* = undefined;
    }

    pub fn count(self: *const Images) usize {
        return self.entries.count();
    }

    /// Stores a copy of `png` (base64) under a fresh reserved image ID.
    /// Returns null when `png` is not a valid PNG.
    pub fn add(self: *Images, gpa: Allocator, png: []const u8) Allocator.Error!?Picture {
        const hdr = png_codec.parseHeaderBase64(png) orelse return null;
        const copy = try gpa.dupe(u8, png);
        errdefer gpa.free(copy);
        const id = self.ids.next();
        const display = if (hdr.supportsDownscale())
            png_codec.targetSize(hdr.width, hdr.height, self.max_pixels)
        else
            png_codec.Size{ .width = hdr.width, .height = hdr.height };
        const orig_bytes: u64 = @as(u64, hdr.width) * hdr.height * 4;
        const display_bytes: u64 = @as(u64, display.width) * display.height * 4;
        const already_fits = display.width == hdr.width and display.height == hdr.height;
        try self.entries.put(gpa, id, .{
            .data = copy,
            .bytes = display_bytes,
            .orig_bytes = orig_bytes,
            .downscaled = already_fits or !hdr.supportsDownscale(),
        });
        return .{ .id = id, .width = display.width, .height = display.height };
    }

    pub fn get(self: *const Images, id: u32) ?[]const u8 {
        const entry = self.entries.get(id) orelse return null;
        return entry.data;
    }

    pub fn getEntry(self: *const Images, id: u32) ?Entry {
        return self.entries.get(id);
    }

    /// Downscales an oversized image in place before its first upload, freeing
    /// the original payload once replaced.
    pub fn prepareForUpload(self: *Images, gpa: Allocator, id: u32) Allocator.Error!?Entry {
        const entry = self.entries.getPtr(id) orelse return null;
        if (!entry.downscaled) {
            entry.downscaled = true;
            if (try png_codec.downscaleBase64(gpa, entry.data, self.max_pixels)) |scaled| {
                gpa.free(entry.data);
                entry.data = scaled.data;
                entry.bytes = @as(u64, scaled.width) * scaled.height * 4;
            } else {
                entry.bytes = entry.orig_bytes;
            }
        }
        return entry.*;
    }

    pub fn clear(self: *Images, gpa: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |item| gpa.free(item.data);
        self.entries.clearRetainingCapacity();
        self.epoch +%= 1;
    }
};

/// The width and height of a base64 PNG, from its header.
pub fn pngSize(png: []const u8) ?struct { width: u16, height: u16 } {
    const hdr = png_codec.parseHeaderBase64(png) orelse return null;
    return .{ .width = hdr.width, .height = hdr.height };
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
            .transient = v.caps.kitty_graphics_features.transient_hint,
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

/// Sends straight RGBA pixels of `width` by `height` pixels to the terminal
/// under reserved image `id` without showing it. Uses zlib compression when
/// supported by `vx`.
pub fn transmitRgba(
    vx: ?*vaxis.Vaxis,
    gpa: Allocator,
    writer: *std.Io.Writer,
    id: u32,
    width: u16,
    height: u16,
    rgba: []const u8,
) (Allocator.Error || std.Io.Writer.Error)!void {
    std.debug.assert(width > 0);
    std.debug.assert(height > 0);
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    if (vx) |v| {
        _ = v.transmit(gpa, writer, .{ .bytes = rgba }, .{
            .format = .rgba,
            .width = width,
            .height = height,
            .compress = v.caps.kitty_graphics_features.compression,
            .quiet = .all,
            .id = id,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            else => return,
        };
        return;
    }
    const encoded = try gpa.alloc(u8, base64.Encoder.calcSize(rgba.len));
    defer gpa.free(encoded);
    _ = base64.Encoder.encode(encoded, rgba);
    const cmd: kitty.Command = .{
        .op = .{ .transmit = .{ .format = .rgba, .width = width, .height = height } },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.writeChunked(writer, encoded);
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

/// Appends one straight RGBA animation frame of `width` by `height` pixels to
/// existing image `id` with `gap_ms` display duration (`a=f`). Uses zlib
/// compression when supported by `vx`.
pub fn transmitFrame(
    vx: ?*vaxis.Vaxis,
    gpa: Allocator,
    writer: *std.Io.Writer,
    id: u32,
    width: u16,
    height: u16,
    rgba: []const u8,
    gap_ms: u16,
) (Allocator.Error || std.Io.Writer.Error)!void {
    std.debug.assert(width > 0);
    std.debug.assert(height > 0);
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    const gap: i32 = @intCast(@max(gap_ms, 1));
    if (vx) |v| {
        v.addFrame(gpa, writer, vaxis.Image.init(id, width, height), .{ .bytes = rgba }, .{
            .format = .rgba,
            .width = width,
            .height = height,
            .gap = gap,
            .compress = v.caps.kitty_graphics_features.compression,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            else => return,
        };
        return;
    }
    const encoded = try gpa.alloc(u8, base64.Encoder.calcSize(rgba.len));
    defer gpa.free(encoded);
    _ = base64.Encoder.encode(encoded, rgba);
    const cmd: kitty.Command = .{
        .op = .{ .frame = .{
            .transmission = .{ .format = .rgba, .width = width, .height = height },
            .gap = gap,
        } },
        .image_id = id,
        .quiet = .all,
    };
    try cmd.writeChunked(writer, encoded);
}

/// Starts animation playback on image `id`, setting frame 1's gap to `gap_ms`.
/// `loops` follows Kitty's `v` key (1 loops forever; 2 plays once). When
/// `restart` is true, resets the active frame to frame 1 (`c=1`).
pub fn animate(
    vx: ?*vaxis.Vaxis,
    writer: *std.Io.Writer,
    id: u32,
    gap_ms: u16,
    loops: u32,
    restart: bool,
) std.Io.Writer.Error!void {
    const anim: kitty.Animation = .{
        .state = .loop,
        .loops = loops,
        .current_frame = if (restart) 1 else null,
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

/// Starts infinite animation playback on image `id` and sets frame 1's gap to
/// `gap_ms` (`a=a,s=3,v=1`).
pub fn animateLoop(vx: ?*vaxis.Vaxis, writer: *std.Io.Writer, id: u32, gap_ms: u16) std.Io.Writer.Error!void {
    return animate(vx, writer, id, gap_ms, 1, false);
}

/// Limits how often an image is sent again while it stays on screen. The
/// terminal can reject an image or lack the storage for every visible one.
pub const Resends = struct {
    pub const max: u8 = 3;

    const Count = struct {
        sends: u8 = 0,
        shown: bool = true,
    };

    counts: std.array_hash_map.Auto(u32, Count) = .empty,

    pub fn deinit(self: *Resends, gpa: Allocator) void {
        self.counts.deinit(gpa);
        self.* = undefined;
    }

    /// Counts one more send of image `id`. Returns false when the image
    /// reached the limit.
    pub fn allow(self: *Resends, gpa: Allocator, id: u32) Allocator.Error!bool {
        const entry = try self.counts.getOrPutValue(gpa, id, .{});
        if (entry.value_ptr.sends == max) return false;
        entry.value_ptr.sends += 1;
        return true;
    }

    /// Resets the count of each image that `cells` do not place.
    pub fn retainShown(self: *Resends, cells: []const vaxis.Cell) void {
        if (self.counts.count() == 0) return;
        for (self.counts.values()) |*count| count.shown = false;
        for (cells) |cell| {
            const placement = cell.image orelse continue;
            if (self.counts.getPtr(placement.img_id)) |count| count.shown = true;
        }

        var i = self.counts.count();
        while (i > 0) {
            i -= 1;
            if (!self.counts.values()[i].shown) self.counts.swapRemoveAt(i);
        }
    }

    pub fn clear(self: *Resends) void {
        self.counts.clearRetainingCapacity();
    }
};

/// Which images of one store the terminal holds, bounded by an uncompressed
/// RGBA byte budget for off-screen images so large transcript screenshots do
/// not exhaust the terminal's image storage quota and evict UI icons.
pub const Uploads = struct {
    pub const default_max_bytes: u64 = 8 * 1024 * 1024;
    pub const default_defer_bytes: u64 = 512 * 1024;

    pub const SendOptions = struct {
        /// When non-null, uncached images whose decoded RGBA size exceeds this
        /// limit are deferred instead of transmitted on this frame, and their
        /// cells are cleared so a later settle frame places them cleanly.
        defer_above_bytes: ?u64 = null,
    };

    const Sent = struct {
        bytes: u64,
        last_frame: u64,
    };

    sent: std.AutoHashMapUnmanaged(u32, Sent) = .empty,
    total_bytes: u64 = 0,
    max_bytes: u64 = default_max_bytes,
    frame: u64 = 0,
    epoch: u32 = 0,

    pub fn deinit(self: *Uploads, gpa: Allocator) void {
        self.sent.deinit(gpa);
        self.* = undefined;
    }

    pub fn markMissing(self: *Uploads) void {
        self.sent.clearRetainingCapacity();
        self.total_bytes = 0;
    }

    /// Records that the terminal evicted image `id`, so that the next frame
    /// that places it sends it again. Returns false when this store did not
    /// send the image or `resends` reached its limit.
    pub fn markEvicted(self: *Uploads, gpa: Allocator, id: u32, resends: *Resends) Allocator.Error!bool {
        const entry = self.sent.get(id) orelse return false;
        if (!try resends.allow(gpa, id)) return false;
        _ = self.sent.remove(id);
        self.total_bytes -= entry.bytes;
        return true;
    }

    /// Deletes every uploaded image tracked for this store from the terminal.
    pub fn deleteAll(self: *Uploads, vx: ?*vaxis.Vaxis, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var it = self.sent.keyIterator();
        while (it.next()) |id| {
            try freeImage(vx, writer, id.*);
        }
        self.sent.clearRetainingCapacity();
        self.total_bytes = 0;
    }

    fn advanceFrame(self: *Uploads) void {
        self.frame +%= 1;
        if (self.frame == 0) {
            var it = self.sent.valueIterator();
            while (it.next()) |entry| entry.last_frame = 0;
            self.frame = 1;
        }
    }

    fn evictOffscreen(
        self: *Uploads,
        vx: ?*vaxis.Vaxis,
        writer: *std.Io.Writer,
        incoming_bytes: u64,
    ) std.Io.Writer.Error!void {
        while (self.total_bytes +| incoming_bytes > self.max_bytes) {
            var victim_id: ?u32 = null;
            var victim_frame: u64 = std.math.maxInt(u64);
            var victim_bytes: u64 = 0;
            var it = self.sent.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.last_frame == self.frame) continue;
                if (victim_id == null or kv.value_ptr.last_frame < victim_frame) {
                    victim_id = kv.key_ptr.*;
                    victim_frame = kv.value_ptr.last_frame;
                    victim_bytes = kv.value_ptr.bytes;
                }
            }
            const id = victim_id orelse break;
            try freeImage(vx, writer, id);
            _ = self.sent.remove(id);
            std.debug.assert(self.total_bytes >= victim_bytes);
            self.total_bytes -= victim_bytes;
        }
    }

    fn clearDeferredCell(cell: *vaxis.Cell, is_placeholder: bool) void {
        cell.image = null;
        if (is_placeholder) {
            cell.char = .{ .grapheme = " ", .width = 1 };
            cell.style.fg = .default;
            cell.style.ul = .default;
        }
    }

    /// Sends each image of `images` that `cells` place and the terminal lacks.
    /// Evicts oldest off-screen images before transmitting new ones when the
    /// byte budget would be exceeded. Returns true when at least one uncached
    /// image was deferred by `opts.defer_above_bytes`.
    pub fn send(
        self: *Uploads,
        gpa: Allocator,
        vx: ?*vaxis.Vaxis,
        writer: *std.Io.Writer,
        images: *Images,
        cells: []vaxis.Cell,
        opts: SendOptions,
    ) (Allocator.Error || std.Io.Writer.Error)!bool {
        if (self.epoch != images.epoch) {
            self.epoch = images.epoch;
            try self.deleteAll(vx, writer);
        }
        if (images.count() == 0 and self.sent.count() == 0) return false;
        self.advanceFrame();

        var missing: std.ArrayList(u32) = .empty;
        defer missing.deinit(gpa);
        var incoming_bytes: u64 = 0;
        var deferred = false;

        for (cells) |*cell| {
            const placement = cell.image orelse continue;
            const id = placement.img_id;
            if (self.sent.getPtr(id)) |entry| {
                entry.last_frame = self.frame;
                continue;
            }
            const entry = images.getEntry(id) orelse continue;
            if (opts.defer_above_bytes) |limit| if (entry.bytes > limit) {
                clearDeferredCell(cell, placement.placeholder != null);
                deferred = true;
                continue;
            };
            if (std.mem.findScalar(u32, missing.items, id) != null) continue;
            try missing.append(gpa, id);
            incoming_bytes +|= entry.bytes;
        }

        if (self.total_bytes +| incoming_bytes > self.max_bytes) {
            try self.evictOffscreen(vx, writer, incoming_bytes);
        }

        for (missing.items) |id| {
            const entry = (try images.prepareForUpload(gpa, id)) orelse continue;
            try transmit(vx, gpa, writer, id, entry.data);
            try self.sent.put(gpa, id, .{ .bytes = entry.bytes, .last_frame = self.frame });
            self.total_bytes += entry.bytes;
        }
        return deferred;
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
    var cells = [_]vaxis.Cell{.{ .image = .{ .img_id = a.id, .options = .{} } }};
    _ = try uploads.send(testing.allocator, &vx, &writer.writer, &first, &cells, .{});
    const want_tx = try testing.allocator.print("\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\", .{a.id});
    defer testing.allocator.free(want_tx);
    try testing.expectEqualStrings(want_tx, writer.written());

    writer.clearRetainingCapacity();
    first.clear(testing.allocator);
    _ = try uploads.send(testing.allocator, &vx, &writer.writer, &first, &.{}, .{});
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
    var cells = [_]vaxis.Cell{ .{}, placed, placed, .{ .image = .{ .img_id = 9, .options = .{} } } };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &cells, .{});
    const want_first = try testing.allocator.print("\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\", .{picture.id});
    defer testing.allocator.free(want_first);
    try testing.expectEqualStrings(want_first, out.written());

    out.clearRetainingCapacity();
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &cells, .{});
    try testing.expectEqualStrings("", out.written());

    store.clear(testing.allocator);
    const next_picture = (try store.add(testing.allocator, test_png)).?;
    var next_cells = [_]vaxis.Cell{.{ .image = .{ .img_id = next_picture.id, .options = .{} } }};
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &next_cells, .{});
    const want_reload = try testing.allocator.print(
        "\x1b_Ga=d,d=I,i={d},q=2\x1b\\\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\",
        .{ picture.id, next_picture.id },
    );
    defer testing.allocator.free(want_reload);
    try testing.expectEqualStrings(want_reload, out.written());

    out.clearRetainingCapacity();
    uploads.markMissing();
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &next_cells, .{});
    const want_reupload = try testing.allocator.print(
        "\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\",
        .{next_picture.id},
    );
    defer testing.allocator.free(want_reupload);
    try testing.expectEqualStrings(want_reupload, out.written());
}

test "transmitRgba emits a kitty graphics f=32 header with pixel dimensions and zlib when supported" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const pixel = [_]u8{ 0, 0, 0, 0 };
    try transmitRgba(null, testing.allocator, &out.writer, 0x0100_0101, 1, 1, &pixel);
    const expected = try testing.allocator.print(
        "\x1b_Gf=32,s=1,v=1,i={d},q=2;AAAAAA==\x1b\\",
        .{@as(u32, 0x0100_0101)},
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, out.written());

    var env_map = try std.testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    var vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    var vx_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer vx_out.deinit();
    defer vx.deinit(testing.allocator, &vx_out.writer);
    vx.caps.kitty_graphics = true;
    vx.caps.kitty_graphics_features.compression = true;

    const id = vx.reserveImageId();
    try transmitRgba(&vx, testing.allocator, &vx_out.writer, id, 1, 1, &pixel);
    try testing.expect(std.mem.find(u8, vx_out.written(), "o=z") != null);
}

test "transmitFrame and animateLoop emit kitty animation commands" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const pixel = [_]u8{ 0, 0, 0, 0 };
    try transmitFrame(null, testing.allocator, &out.writer, 0x0100_0101, 1, 1, &pixel, 83);
    try animateLoop(null, &out.writer, 0x0100_0101, 83);
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "z=83") != null);
    try testing.expect(std.mem.find(u8, out.written(), "a=a,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "s=3,v=1") != null);

    out.clearRetainingCapacity();
    try animate(null, &out.writer, 0x0100_0101, 40, 2, true);
    try testing.expect(std.mem.find(u8, out.written(), "s=3,v=2") != null);
    try testing.expect(std.mem.find(u8, out.written(), "c=1") != null);
    try testing.expect(std.mem.find(u8, out.written(), "z=40") != null);
}

test "uploads evicts oldest off-screen images before transmitting new ones within its byte budget" {
    var store: Images = .{};
    defer store.deinit(testing.allocator);
    const a = (try store.add(testing.allocator, test_png)).?;
    const b = (try store.add(testing.allocator, test_png)).?;
    const c = (try store.add(testing.allocator, test_png)).?;

    var uploads: Uploads = .{ .max_bytes = 48 };
    defer uploads.deinit(testing.allocator);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    var cell_a = [_]vaxis.Cell{.{ .image = .{ .img_id = a.id, .options = .{} } }};
    var cell_b = [_]vaxis.Cell{.{ .image = .{ .img_id = b.id, .options = .{} } }};
    var cell_c = [_]vaxis.Cell{.{ .image = .{ .img_id = c.id, .options = .{} } }};
    var cells_ac = [_]vaxis.Cell{
        .{ .image = .{ .img_id = a.id, .options = .{} } },
        .{ .image = .{ .img_id = c.id, .options = .{} } },
    };

    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &cell_a, .{});
    try testing.expectEqual(@as(u64, 24), uploads.total_bytes);

    out.clearRetainingCapacity();
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &cell_b, .{});
    try testing.expectEqual(@as(u64, 48), uploads.total_bytes);

    out.clearRetainingCapacity();
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &cell_a, .{});
    try testing.expectEqualStrings("", out.written());

    out.clearRetainingCapacity();
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &cell_c, .{});
    const want_evict_then_tx = try testing.allocator.print(
        "\x1b_Ga=d,d=I,i={d},q=2\x1b\\\x1b_Gf=100,i={d},q=2;" ++ test_png ++ "\x1b\\",
        .{ b.id, c.id },
    );
    defer testing.allocator.free(want_evict_then_tx);
    try testing.expectEqualStrings(want_evict_then_tx, out.written());
    try testing.expectEqual(@as(u64, 48), uploads.total_bytes);

    out.clearRetainingCapacity();
    uploads.max_bytes = 24;
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &cells_ac, .{});
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqual(@as(u64, 48), uploads.total_bytes);

    out.clearRetainingCapacity();
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &.{}, .{});
    try testing.expectEqual(@as(u64, 24), uploads.total_bytes);

    out.clearRetainingCapacity();
    _ = try uploads.send(testing.allocator, null, &out.writer, &store, &cell_b, .{});
    try testing.expect(std.mem.find(u8, out.written(), "a=d,d=I") != null);
    try testing.expect(std.mem.find(u8, out.written(), "f=100,") != null);
    try testing.expectEqual(@as(u64, 24), uploads.total_bytes);

    uploads.markMissing();
    try testing.expectEqual(@as(u64, 0), uploads.total_bytes);
}

test "uploads defers large uncached images and clears their cells while keeping cached images" {
    var store: Images = .{};
    defer store.deinit(testing.allocator);
    const cached = (try store.add(testing.allocator, test_png)).?;
    const uncached = (try store.add(testing.allocator, test_png)).?;

    var uploads: Uploads = .{};
    defer uploads.deinit(testing.allocator);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    var prime = [_]vaxis.Cell{.{ .image = .{ .img_id = cached.id, .options = .{} } }};
    try testing.expect(!try uploads.send(testing.allocator, null, &out.writer, &store, &prime, .{}));

    out.clearRetainingCapacity();
    var cells = [_]vaxis.Cell{
        .{
            .char = .{ .grapheme = "X", .width = 1 },
            .style = .{ .fg = .{ .rgb = .{ 1, 2, 3 } }, .ul = .{ .rgb = .{ 4, 5, 6 } } },
            .image = .{ .img_id = cached.id, .options = .{}, .placeholder = .{ .row = 0, .col = 0 } },
        },
        .{
            .char = .{ .grapheme = "X", .width = 1 },
            .style = .{ .fg = .{ .rgb = .{ 1, 2, 3 } }, .ul = .{ .rgb = .{ 4, 5, 6 } } },
            .image = .{ .img_id = uncached.id, .options = .{}, .placeholder = .{ .row = 0, .col = 0 } },
        },
        .{
            .image = .{ .img_id = uncached.id, .options = .{} },
        },
    };
    const deferred = try uploads.send(
        testing.allocator,
        null,
        &out.writer,
        &store,
        &cells,
        .{ .defer_above_bytes = 16 },
    );
    try testing.expect(deferred);
    try testing.expectEqualStrings("", out.written());
    try testing.expect(cells[0].image != null);
    try testing.expectEqualStrings("X", cells[0].char.grapheme);
    try testing.expectEqual(@as(?vaxis.Image.Placement, null), cells[1].image);
    try testing.expectEqualStrings(" ", cells[1].char.grapheme);
    try testing.expectEqual(vaxis.Color.default, cells[1].style.fg);
    try testing.expectEqual(vaxis.Color.default, cells[1].style.ul);
    try testing.expectEqual(@as(?vaxis.Image.Placement, null), cells[2].image);

    var settle = [_]vaxis.Cell{.{ .image = .{ .img_id = uncached.id, .options = .{} } }};
    try testing.expect(!try uploads.send(testing.allocator, null, &out.writer, &store, &settle, .{}));
    try testing.expect(std.mem.find(u8, out.written(), "f=100,") != null);
    try testing.expect(settle[0].image != null);
}

test "oversized PNGs are lazily downscaled on first upload" {
    const rgba: [4 * 4 * 4]u8 = @splat(180);
    const big = (try png_codec.encodeRgbaPngBase64(testing.allocator, 4, 4, &rgba)).?;
    defer testing.allocator.free(big);

    var store: Images = .{ .max_pixels = 4 };
    defer store.deinit(testing.allocator);
    const pic = (try store.add(testing.allocator, big)).?;
    try testing.expectEqual(@as(u16, 2), pic.width);
    try testing.expectEqual(@as(u16, 2), pic.height);
    try testing.expectEqualStrings(big, store.get(pic.id).?);

    var uploads: Uploads = .{};
    defer uploads.deinit(testing.allocator);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var cells = [_]vaxis.Cell{.{ .image = .{ .img_id = pic.id, .options = .{} } }};
    try testing.expect(!try uploads.send(testing.allocator, null, &out.writer, &store, &cells, .{}));
    try testing.expectEqual(@as(u64, 16), uploads.total_bytes);

    const stored = store.get(pic.id).?;
    const stored_size = pngSize(stored).?;
    try testing.expectEqual(@as(u16, 2), stored_size.width);
    try testing.expectEqual(@as(u16, 2), stored_size.height);
}

test {
    _ = png_codec;
}

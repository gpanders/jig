//! Streaming PNG downscaler for oversized transcript screenshots.

const std = @import("std");

const Allocator = std.mem.Allocator;
const base64 = std.base64.standard;
const flate = std.compress.flate;

/// Maximum decoded pixel count for a terminal-displayed PNG (~6 MiB RGBA).
pub const max_display_pixels: u64 = 1_500_000;

const png_signature = "\x89PNG\r\n\x1a\n";

/// Parsed fields of a PNG `IHDR` chunk.
pub const Header = struct {
    width: u16,
    height: u16,
    bit_depth: u8,
    color_type: u8,
    compression: u8,
    filter: u8,
    interlace: u8,

    /// True when the PNG uses an 8-bit non-interlaced layout supported by the
    /// streaming downscaler.
    pub fn supportsDownscale(self: Header) bool {
        if (self.bit_depth != 8 or self.compression != 0 or self.filter != 0 or self.interlace != 0) {
            return false;
        }
        return switch (self.color_type) {
            0, 2, 3, 4, 6 => true,
            else => false,
        };
    }

    fn channels(self: Header) usize {
        return switch (self.color_type) {
            0, 3 => 1,
            2 => 3,
            4 => 2,
            6 => 4,
            else => 0,
        };
    }
};

pub const Size = struct {
    width: u16,
    height: u16,
};

pub const Downscaled = struct {
    data: []u8,
    width: u16,
    height: u16,
};

/// Parses the `IHDR` header of a base64-encoded PNG, returning null for invalid
/// or unsupported dimensions.
pub fn parseHeaderBase64(png_b64: []const u8) ?Header {
    if (png_b64.len < 32) return null;
    var prefix: [30]u8 = @splat(0);
    const encoded_len: usize = if (png_b64.len >= 40) 40 else 32;
    const raw_len: usize = if (encoded_len == 40) 30 else 24;
    base64.Decoder.decode(prefix[0..raw_len], png_b64[0..encoded_len]) catch return null;
    return parseHeaderBytes(prefix[0..raw_len]);
}

fn parseHeaderBytes(raw: []const u8) ?Header {
    if (raw.len < 24) return null;
    if (!std.mem.eql(u8, raw[0..8], png_signature)) return null;
    if (!std.mem.eql(u8, raw[12..16], "IHDR")) return null;
    const width = std.mem.readInt(u32, raw[16..20], .big);
    const height = std.mem.readInt(u32, raw[20..24], .big);
    if (width == 0 or height == 0) return null;
    if (width > std.math.maxInt(u16) or height > std.math.maxInt(u16)) return null;
    if (raw.len < 29) {
        return .{
            .width = @intCast(width),
            .height = @intCast(height),
            .bit_depth = 0,
            .color_type = 0,
            .compression = 0,
            .filter = 0,
            .interlace = 0,
        };
    }
    const ihdr_len = std.mem.readInt(u32, raw[8..12], .big);
    if (ihdr_len != 13) return null;
    return .{
        .width = @intCast(width),
        .height = @intCast(height),
        .bit_depth = raw[24],
        .color_type = raw[25],
        .compression = raw[26],
        .filter = raw[27],
        .interlace = raw[28],
    };
}

/// Computes the aspect-preserving target dimensions capped to `max_pixels`.
pub fn targetSize(width: u16, height: u16, max_pixels: u64) Size {
    const pixels = @as(u64, width) * height;
    if (pixels <= max_pixels or max_pixels == 0) {
        return .{ .width = width, .height = height };
    }
    const scale = @sqrt(@as(f64, @floatFromInt(max_pixels)) / @as(f64, @floatFromInt(pixels)));
    const scaled_w: u16 = @intFromFloat(@max(1.0, @floor(@as(f64, @floatFromInt(width)) * scale)));
    const scaled_h: u16 = @intFromFloat(@max(1.0, @floor(@as(f64, @floatFromInt(height)) * scale)));
    return .{
        .width = @min(width, scaled_w),
        .height = @min(height, scaled_h),
    };
}

/// Decodes and box-downscales an oversized base64 PNG to fit within `max_pixels`,
/// returning a fresh base64-encoded PNG owned by `gpa`. Returns null when the
/// image is already within budget, uses an unsupported format, or fails to decode.
pub fn downscaleBase64(gpa: Allocator, png_b64: []const u8, max_pixels: u64) Allocator.Error!?Downscaled {
    const hdr = parseHeaderBase64(png_b64) orelse return null;
    if (!hdr.supportsDownscale()) return null;
    const dst = targetSize(hdr.width, hdr.height, max_pixels);
    if (dst.width == hdr.width and dst.height == hdr.height) return null;

    const raw_len = base64.Decoder.calcSizeForSlice(png_b64) catch return null;
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);
    base64.Decoder.decode(raw, png_b64) catch return null;

    var chunks = (try parseChunks(gpa, raw)) orelse return null;
    defer chunks.deinit(gpa);
    if (hdr.color_type == 3 and chunks.palette.len < 3) return null;

    const rgba = (try downsampleToRgba(gpa, hdr, chunks, dst)) orelse return null;
    defer gpa.free(rgba);

    const encoded = (try encodeRgbaPngBase64(gpa, dst.width, dst.height, rgba)) orelse return null;
    return .{ .data = encoded, .width = dst.width, .height = dst.height };
}

const Chunks = struct {
    idat: std.ArrayList(u8) = .empty,
    palette: []const u8 = &.{},
    trns: []const u8 = &.{},

    fn deinit(self: *Chunks, gpa: Allocator) void {
        self.idat.deinit(gpa);
        self.* = undefined;
    }
};

fn parseChunks(gpa: Allocator, raw: []const u8) Allocator.Error!?Chunks {
    if (raw.len < 8 or !std.mem.eql(u8, raw[0..8], png_signature)) return null;
    var out: Chunks = .{};
    errdefer out.deinit(gpa);
    var pos: usize = 8;
    while (pos + 12 <= raw.len) {
        const len: usize = std.mem.readInt(u32, raw[pos..][0..4], .big);
        const kind = raw[pos + 4 ..][0..4];
        const data_start = pos + 8;
        if (len > raw.len - data_start - 4) {
            out.deinit(gpa);
            return null;
        }
        const data = raw[data_start .. data_start + len];
        if (std.mem.eql(u8, kind, "IDAT")) {
            try out.idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            out.palette = data;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            out.trns = data;
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }
        pos = data_start + len + 4;
    }
    if (out.idat.items.len == 0) {
        out.deinit(gpa);
        return null;
    }
    return out;
}

fn downsampleToRgba(
    gpa: Allocator,
    hdr: Header,
    chunks: Chunks,
    dst: Size,
) Allocator.Error!?[]u8 {
    const bpp = hdr.channels();
    const stride = @as(usize, hdr.width) * bpp;
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const prev_row = try gpa.alloc(u8, stride);
    defer gpa.free(prev_row);
    @memset(prev_row, 0);
    const curr_row = try gpa.alloc(u8, stride);
    defer gpa.free(curr_row);
    const accum = try gpa.alloc([4]u32, dst.width);
    defer gpa.free(accum);

    const out_rgba = try gpa.alloc(u8, @as(usize, dst.width) * dst.height * 4);
    errdefer gpa.free(out_rgba);

    var idat_reader: std.Io.Reader = .fixed(chunks.idat.items);
    var decompress: flate.Decompress = .init(&idat_reader, .zlib, window);
    var prev = prev_row;
    var curr = curr_row;

    for (0..dst.height) |dy| {
        const y0 = dy * hdr.height / dst.height;
        const y1 = @max(y0 + 1, (dy + 1) * hdr.height / dst.height);
        @memset(accum, .{ 0, 0, 0, 0 });
        for (y0..y1) |_| {
            const filter_byte = decompress.reader.takeByte() catch {
                gpa.free(out_rgba);
                return null;
            };
            decompress.reader.readSliceAll(curr) catch {
                gpa.free(out_rgba);
                return null;
            };
            if (!unfilterRow(filter_byte, curr, prev, bpp)) {
                gpa.free(out_rgba);
                return null;
            }
            accumulateRow(hdr, chunks, curr, dst.width, accum);
            std.mem.swap([]u8, &prev, &curr);
        }
        writeDownsampledRow(hdr.width, dst.width, @intCast(y1 - y0), accum, out_rgba[dy * dst.width * 4 ..]);
    }
    return out_rgba;
}

fn unfilterRow(filter: u8, curr: []u8, prev: []const u8, bpp: usize) bool {
    switch (filter) {
        0 => return true,
        1 => {
            for (bpp..curr.len) |i| curr[i] +%= curr[i - bpp];
            return true;
        },
        2 => {
            for (0..curr.len) |i| curr[i] +%= prev[i];
            return true;
        },
        3 => {
            for (0..curr.len) |i| {
                const a: u16 = if (i >= bpp) curr[i - bpp] else 0;
                const b: u16 = prev[i];
                curr[i] +%= @truncate((a + b) >> 1);
            }
            return true;
        },
        4 => {
            for (0..curr.len) |i| {
                const a: u8 = if (i >= bpp) curr[i - bpp] else 0;
                const b: u8 = prev[i];
                const c: u8 = if (i >= bpp) prev[i - bpp] else 0;
                curr[i] +%= paeth(a, b, c);
            }
            return true;
        },
        else => return false,
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const p = ai + bi - ci;
    const pa = @abs(p - ai);
    const pb = @abs(p - bi);
    const pc = @abs(p - ci);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn accumulateRow(
    hdr: Header,
    chunks: Chunks,
    row: []const u8,
    dst_w: u16,
    accum: [][4]u32,
) void {
    const src_w: usize = hdr.width;
    for (0..dst_w) |dx| {
        const x0 = dx * src_w / dst_w;
        const x1 = @max(x0 + 1, (dx + 1) * src_w / dst_w);
        var sum = accum[dx];
        for (x0..x1) |sx| {
            const px = decodePixel(hdr.color_type, chunks, row, sx);
            sum[0] += px[0];
            sum[1] += px[1];
            sum[2] += px[2];
            sum[3] += px[3];
        }
        accum[dx] = sum;
    }
}

fn decodePixel(color_type: u8, chunks: Chunks, row: []const u8, x: usize) [4]u8 {
    return switch (color_type) {
        0 => blk: {
            const g = row[x];
            const a: u8 = if (chunks.trns.len >= 2 and chunks.trns[1] == g) 0 else 255;
            break :blk .{ g, g, g, a };
        },
        2 => blk: {
            const o = x * 3;
            const r = row[o];
            const g = row[o + 1];
            const b = row[o + 2];
            const transparent = chunks.trns.len >= 6 and
                chunks.trns[1] == r and chunks.trns[3] == g and chunks.trns[5] == b;
            break :blk .{ r, g, b, if (transparent) 0 else 255 };
        },
        3 => blk: {
            const idx: usize = row[x];
            const po = idx * 3;
            if (po + 3 > chunks.palette.len) break :blk .{ 0, 0, 0, 255 };
            const a: u8 = if (idx < chunks.trns.len) chunks.trns[idx] else 255;
            break :blk .{ chunks.palette[po], chunks.palette[po + 1], chunks.palette[po + 2], a };
        },
        4 => .{ row[x * 2], row[x * 2], row[x * 2], row[x * 2 + 1] },
        6 => row[x * 4 ..][0..4].*,
        else => .{ 0, 0, 0, 255 },
    };
}

fn writeDownsampledRow(
    src_w: u16,
    dst_w: u16,
    row_span: u32,
    accum: []const [4]u32,
    dst_row: []u8,
) void {
    const sw: usize = src_w;
    for (0..dst_w) |dx| {
        const x0 = dx * sw / dst_w;
        const x1 = @max(x0 + 1, (dx + 1) * sw / dst_w);
        const count = row_span * @as(u32, @intCast(x1 - x0));
        const half = count / 2;
        const sum = accum[dx];
        const o = dx * 4;
        dst_row[o] = @truncate((sum[0] + half) / count);
        dst_row[o + 1] = @truncate((sum[1] + half) / count);
        dst_row[o + 2] = @truncate((sum[2] + half) / count);
        dst_row[o + 3] = @truncate((sum[3] + half) / count);
    }
}

/// Encodes straight RGBA pixels of `width` by `height` into a base64-encoded
/// PNG using Sub scanline filtering and fast zlib compression.
pub fn encodeRgbaPngBase64(gpa: Allocator, width: u16, height: u16, rgba: []const u8) Allocator.Error!?[]u8 {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    const idat = (try compressRgbaIdat(gpa, width, height, rgba)) orelse return null;
    defer gpa.free(idat);

    var png_buf: std.Io.Writer.Allocating = .init(gpa);
    defer png_buf.deinit();
    png_buf.writer.writeAll(png_signature) catch return error.OutOfMemory;
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = 6;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    writeChunk(&png_buf.writer, "IHDR", &ihdr) catch return error.OutOfMemory;
    writeChunk(&png_buf.writer, "IDAT", idat) catch return error.OutOfMemory;
    writeChunk(&png_buf.writer, "IEND", &.{}) catch return error.OutOfMemory;

    const raw = png_buf.written();
    const b64 = try gpa.alloc(u8, base64.Encoder.calcSize(raw.len));
    _ = base64.Encoder.encode(b64, raw);
    return b64;
}

fn compressRgbaIdat(gpa: Allocator, width: u16, height: u16, rgba: []const u8) Allocator.Error!?[]u8 {
    const stride = @as(usize, width) * 4;
    var compressed: std.Io.Writer.Allocating = .init(gpa);
    errdefer compressed.deinit();
    try compressed.ensureUnusedCapacity(64);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const filtered = try gpa.alloc(u8, 1 + stride);
    defer gpa.free(filtered);
    const comp = try gpa.create(flate.Compress);
    defer gpa.destroy(comp);
    comp.* = flate.Compress.init(&compressed.writer, window, .zlib, .fastest) catch return error.OutOfMemory;

    filtered[0] = 1;
    for (0..height) |y| {
        const row = rgba[y * stride ..][0..stride];
        @memcpy(filtered[1..5], row[0..4]);
        for (4..stride) |i| filtered[1 + i] = row[i] -% row[i - 4];
        comp.writer.writeAll(filtered) catch return error.OutOfMemory;
    }
    comp.finish() catch return error.OutOfMemory;
    return try compressed.toOwnedSlice();
}

fn writeChunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) std.Io.Writer.Error!void {
    const len: u32 = @intCast(data.len);
    try writer.writeInt(u32, len, .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, crc.final(), .big);
}

const testing = std.testing;

fn encodeFilteredPngBase64(
    gpa: Allocator,
    width: u16,
    height: u16,
    color_type: u8,
    filter_type: u8,
    pixels: []const u8,
    palette: ?[]const u8,
    trns: ?[]const u8,
) ![]u8 {
    const bpp: usize = switch (color_type) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => unreachable,
    };
    const stride = @as(usize, width) * bpp;
    var compressed: std.Io.Writer.Allocating = .init(gpa);
    defer compressed.deinit();
    try compressed.ensureUnusedCapacity(64);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const prev = try gpa.alloc(u8, stride);
    defer gpa.free(prev);
    @memset(prev, 0);
    const out_row = try gpa.alloc(u8, 1 + stride);
    defer gpa.free(out_row);
    const comp = try gpa.create(flate.Compress);
    defer gpa.destroy(comp);
    comp.* = try flate.Compress.init(&compressed.writer, window, .zlib, .fastest);

    for (0..height) |y| {
        const row = pixels[y * stride ..][0..stride];
        out_row[0] = filter_type;
        for (0..stride) |i| {
            const a: u8 = if (i >= bpp) row[i - bpp] else 0;
            const b: u8 = prev[i];
            const c: u8 = if (i >= bpp) prev[i - bpp] else 0;
            const pred: u8 = switch (filter_type) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @truncate((@as(u16, a) + b) >> 1),
                4 => paeth(a, b, c),
                else => unreachable,
            };
            out_row[1 + i] = row[i] -% pred;
        }
        try comp.writer.writeAll(out_row);
        @memcpy(prev, row);
    }
    try comp.finish();

    var png_buf: std.Io.Writer.Allocating = .init(gpa);
    defer png_buf.deinit();
    try png_buf.writer.writeAll(png_signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try writeChunk(&png_buf.writer, "IHDR", &ihdr);
    if (palette) |p| try writeChunk(&png_buf.writer, "PLTE", p);
    if (trns) |t| try writeChunk(&png_buf.writer, "tRNS", t);
    try writeChunk(&png_buf.writer, "IDAT", compressed.written());
    try writeChunk(&png_buf.writer, "IEND", &.{});

    const raw = png_buf.written();
    const b64 = try gpa.alloc(u8, base64.Encoder.calcSize(raw.len));
    _ = base64.Encoder.encode(b64, raw);
    return b64;
}

test "targetSize leaves small images unchanged and caps large ones preserving aspect ratio" {
    try testing.expectEqual(Size{ .width = 800, .height = 600 }, targetSize(800, 600, max_display_pixels));
    const shrunk = targetSize(5344, 2910, max_display_pixels);
    try testing.expect(@as(u64, shrunk.width) * shrunk.height <= max_display_pixels);
    try testing.expectEqual(@as(u16, 1659), shrunk.width);
    try testing.expectEqual(@as(u16, 903), shrunk.height);
}

test "downscaleBase64 decodes all PNG filter types and box-averages pixels accurately" {
    const rgba = [_]u8{
        200, 0, 0,   255, 200, 0, 0,   255, 0,   200, 0,   255, 0,   200, 0,   255,
        200, 0, 0,   255, 200, 0, 0,   255, 0,   200, 0,   255, 0,   200, 0,   255,
        0,   0, 200, 255, 0,   0, 200, 255, 100, 100, 100, 128, 100, 100, 100, 128,
        0,   0, 200, 255, 0,   0, 200, 255, 100, 100, 100, 128, 100, 100, 100, 128,
    };
    for ([_]u8{ 0, 1, 2, 3, 4 }) |filter_type| {
        const src = try encodeFilteredPngBase64(testing.allocator, 4, 4, 6, filter_type, &rgba, null, null);
        defer testing.allocator.free(src);

        const scaled = (try downscaleBase64(testing.allocator, src, 4)).?;
        defer testing.allocator.free(scaled.data);
        try testing.expectEqual(@as(u16, 2), scaled.width);
        try testing.expectEqual(@as(u16, 2), scaled.height);

        const hdr = parseHeaderBase64(scaled.data).?;
        try testing.expectEqual(@as(u16, 2), hdr.width);
        try testing.expectEqual(@as(u16, 2), hdr.height);

        const raw_len = try base64.Decoder.calcSizeForSlice(scaled.data);
        const raw = try testing.allocator.alloc(u8, raw_len);
        defer testing.allocator.free(raw);
        try base64.Decoder.decode(raw, scaled.data);
        var chunks = (try parseChunks(testing.allocator, raw)).?;
        defer chunks.deinit(testing.allocator);
        const decoded = (try downsampleToRgba(testing.allocator, hdr, chunks, .{ .width = 2, .height = 2 })).?;
        defer testing.allocator.free(decoded);
        try testing.expectEqualSlices(u8, &.{
            200, 0, 0,   255, 0,   200, 0,   255,
            0,   0, 200, 255, 100, 100, 100, 128,
        }, decoded);
    }
}

test "downscaleBase64 supports RGB, grayscale, and indexed PNGs with transparency" {
    const palette = [_]u8{ 10, 20, 30, 40, 50, 60 };
    const trns = [_]u8{ 255, 100 };
    const indexed = [_]u8{
        0, 0, 1, 1,
        0, 0, 1, 1,
    };
    const idx_png = try encodeFilteredPngBase64(testing.allocator, 4, 2, 3, 0, &indexed, &palette, &trns);
    defer testing.allocator.free(idx_png);
    const idx_scaled = (try downscaleBase64(testing.allocator, idx_png, 2)).?;
    defer testing.allocator.free(idx_scaled.data);
    try testing.expectEqual(@as(u16, 2), idx_scaled.width);
    try testing.expectEqual(@as(u16, 1), idx_scaled.height);

    const rgb = [_]u8{
        90, 80, 70, 90, 80, 70,
        90, 80, 70, 90, 80, 70,
    };
    const rgb_png = try encodeFilteredPngBase64(testing.allocator, 2, 2, 2, 1, &rgb, null, null);
    defer testing.allocator.free(rgb_png);
    const rgb_scaled = (try downscaleBase64(testing.allocator, rgb_png, 1)).?;
    defer testing.allocator.free(rgb_scaled.data);
    try testing.expectEqual(@as(u16, 1), rgb_scaled.width);
    try testing.expectEqual(@as(u16, 1), rgb_scaled.height);

    const gray = [_]u8{ 12, 12, 12, 12 };
    const gray_png = try encodeFilteredPngBase64(testing.allocator, 2, 2, 0, 2, &gray, null, null);
    defer testing.allocator.free(gray_png);
    const gray_scaled = (try downscaleBase64(testing.allocator, gray_png, 1)).?;
    defer testing.allocator.free(gray_scaled.data);
    try testing.expectEqual(@as(u16, 1), gray_scaled.width);
    try testing.expectEqual(@as(u16, 1), gray_scaled.height);
}

test "downscaleBase64 returns null on already small or malformed PNGs" {
    const rgba = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 10, 11, 12, 255 };
    const small = (try encodeRgbaPngBase64(testing.allocator, 2, 2, &rgba)).?;
    defer testing.allocator.free(small);
    try testing.expectEqual(@as(?Downscaled, null), try downscaleBase64(testing.allocator, small, 4));
    try testing.expectEqual(@as(?Downscaled, null), try downscaleBase64(testing.allocator, "not-a-png", 4));
}

test "fuzz downscaleBase64 handles arbitrary bytes without crashing or leaking" {
    const runner = struct {
        fn testOne(_: void, smith: *testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            if (try downscaleBase64(testing.allocator, input, 64)) |scaled| {
                testing.allocator.free(scaled.data);
            }
        }
    }.testOne;
    try testing.fuzz({}, runner, .{});
}

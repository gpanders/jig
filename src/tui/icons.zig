//! Vector UI icons rasterized with z2d and uploaded via the kitty graphics
//! protocol as straight-alpha RGBA images.

const std = @import("std");
const vaxis = @import("vaxis");
const z2d = @import("z2d");

const images = @import("images.zig");
const ui_spinner = @import("spinner.zig");

const Allocator = std.mem.Allocator;
const vxfw = vaxis.vxfw;
const base64 = std.base64.standard;

/// Number of terminal columns occupied by one UI icon.
pub const icon_cols: u16 = 2;

const default_cell: vxfw.Size = .{ .width = 10, .height = 20 };
const min_cell_w: u16 = 4;
const min_cell_h: u16 = 8;
const max_canvas_px: u16 = 128;
const max_entries: usize = 64;
const viewbox: f64 = 24.0;
const bezier_kappa: f64 = 0.5522847498;

/// Built-in vector icons rendered in a 24x24 viewBox.
pub const Kind = enum {
    copy,
    check,
    close,
    maximize,
    minimize,
};

/// A cached icon ready to place into a cell grid.
pub const Placement = struct {
    id: u32,
    cols: u16,
    rows: u16,
};

const Key = struct {
    kind: Kind,
    rgb: [3]u8,
    width: u16,
    height: u16,

    fn eql(a: Key, b: Key) bool {
        return a.kind == b.kind and
            std.mem.eql(u8, &a.rgb, &b.rgb) and
            a.width == b.width and
            a.height == b.height;
    }
};

const Entry = struct {
    id: u32,
    key: Key,
    rgba_b64: []u8,
    uploaded: bool = false,
};

/// Cache of rasterized UI icons and their kitty graphics upload state.
pub const Icons = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    cell_size: vxfw.Size = .{},
    needs_delete: bool = false,
    pending_uploads: usize = 0,

    pub fn init(gpa: Allocator) Icons {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Icons) void {
        self.clearEntries();
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    fn clearEntries(self: *Icons) void {
        for (self.entries.items) |entry| self.gpa.free(entry.rgba_b64);
        self.entries.clearRetainingCapacity();
        self.pending_uploads = 0;
    }

    /// Marks every cached icon as absent from the terminal so the next frame
    /// re-transmits visible icons.
    pub fn markMissing(self: *Icons) void {
        for (self.entries.items) |*entry| entry.uploaded = false;
        self.pending_uploads = self.entries.items.len;
    }

    /// Returns a cached or freshly rasterized icon placement tinted with
    /// `color` (resolved through `palette`) sized to `cell_size`.
    pub fn resolve(
        self: *Icons,
        kind: Kind,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        const cell = effectiveCell(cell_size);
        if (self.entries.items.len > 0 and
            (self.cell_size.width != cell.width or self.cell_size.height != cell.height))
        {
            self.clearEntries();
            self.needs_delete = true;
        }
        self.cell_size = cell;

        const px_w = @min(cell.width *| icon_cols, max_canvas_px);
        const px_h = @min(cell.height, max_canvas_px);
        const key: Key = .{
            .kind = kind,
            .rgb = colorToRgb(color, palette),
            .width = px_w,
            .height = px_h,
        };
        for (self.entries.items) |entry| {
            if (entry.key.eql(key)) {
                return .{ .id = entry.id, .cols = icon_cols, .rows = 1 };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
            self.needs_delete = true;
        }

        const rgba_b64 = (try rasterizeBase64(self.gpa, kind, key.rgb, px_w, px_h)) orelse return null;
        errdefer self.gpa.free(rgba_b64);
        const id = images.ui_base + @as(u32, @intCast(self.entries.items.len)) + 1;
        try self.entries.append(self.gpa, .{ .id = id, .key = key, .rgba_b64 = rgba_b64 });
        self.pending_uploads += 1;
        return .{ .id = id, .cols = icon_cols, .rows = 1 };
    }

    /// Transmits any cached icons placed in `cells` that the terminal lacks.
    pub fn send(
        self: *Icons,
        writer: *std.Io.Writer,
        cells: []const vaxis.Cell,
    ) std.Io.Writer.Error!void {
        if (!self.needs_delete and self.pending_uploads == 0) return;
        if (self.needs_delete) {
            self.needs_delete = false;
            try images.Uploads.deleteRange(writer, images.ui_base);
        }
        if (self.pending_uploads == 0) return;
        for (cells) |cell| {
            const placement = cell.image orelse continue;
            if (placement.img_id <= images.ui_base) continue;
            const index = placement.img_id - images.ui_base - 1;
            if (index >= self.entries.items.len) continue;
            const entry = &self.entries.items[index];
            if (entry.uploaded) continue;
            try images.transmitRgba(writer, entry.id, entry.key.width, entry.key.height, entry.rgba_b64);
            entry.uploaded = true;
            self.pending_uploads -= 1;
            if (self.pending_uploads == 0) break;
        }
    }
};

/// Builds a 1-row surface placing `placement` over background cells styled
/// with `style`.
pub fn iconSurface(
    arena: Allocator,
    owner: vxfw.Widget,
    placement: Placement,
    style: vaxis.Style,
) Allocator.Error!vxfw.Surface {
    var surf = try vxfw.Surface.init(arena, owner, .{ .width = placement.cols, .height = placement.rows });
    @memset(surf.buffer, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    surf.buffer[0].image = .{
        .img_id = placement.id,
        .options = .{ .size = .{ .rows = placement.rows, .cols = placement.cols } },
    };
    return surf;
}

/// Resolves the visible foreground color of `style` for icon tinting,
/// swapping foreground and background when `style.reverse` is set.
pub fn styleForeground(style: vaxis.Style, palette: *const ui_spinner.Palette) vaxis.Color {
    if (style.reverse) {
        if (style.bg != .default) return style.bg;
        if (palette.bg) |bg| return .{ .rgb = bg };
        return .{ .rgb = .{ 30, 34, 42 } };
    }
    return style.fg;
}

fn effectiveCell(cell: vxfw.Size) vxfw.Size {
    if (cell.width == 0 or cell.height == 0) return default_cell;
    return .{
        .width = @max(cell.width, min_cell_w),
        .height = @max(cell.height, min_cell_h),
    };
}

fn colorToRgb(color: vaxis.Color, palette: *const ui_spinner.Palette) [3]u8 {
    if (palette.resolve(color)) |rgb| return rgb;
    return switch (color) {
        .rgb => |rgb| rgb,
        .default => .{ 200, 208, 220 },
        .index => |idx| if (idx < ansi_fallback.len) ansi_fallback[idx] else .{ 200, 208, 220 },
    };
}

const ansi_fallback = [16][3]u8{
    .{ 40, 44, 52 },
    .{ 224, 108, 117 },
    .{ 152, 195, 121 },
    .{ 229, 192, 123 },
    .{ 97, 175, 239 },
    .{ 198, 120, 221 },
    .{ 86, 182, 194 },
    .{ 171, 178, 191 },
    .{ 120, 130, 148 },
    .{ 224, 108, 117 },
    .{ 152, 195, 121 },
    .{ 229, 192, 123 },
    .{ 97, 175, 239 },
    .{ 198, 120, 221 },
    .{ 86, 182, 194 },
    .{ 235, 240, 248 },
};

fn rasterizeBase64(
    gpa: Allocator,
    kind: Kind,
    rgb: [3]u8,
    width: u16,
    height: u16,
) Allocator.Error!?[]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const alpha_sfc = z2d.surface.ImageSurface(z2d.pixel.Alpha8).init(
        arena,
        width,
        height,
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var sfc: z2d.Surface = .{ .image_surface_alpha8 = alpha_sfc };

    const fw: f64 = @floatFromInt(width);
    const fh: f64 = @floatFromInt(height);
    const icon_px = @min(fw * 0.84, fh * 0.72);
    const scale = icon_px / viewbox;
    const tx = (fw - icon_px) * 0.5;
    const ty = (fh - icon_px) * 0.5;

    var path: z2d.Path = .empty;
    buildIconPath(arena, &path, kind, scale, tx, ty) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    const stroke_width: f64 = switch (kind) {
        .copy, .maximize, .minimize => @max(1.2, 1.9 * scale),
        .check, .close => @max(1.4, 2.2 * scale),
    };
    const pattern: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = 255 } } } };
    z2d.painter.stroke(arena, &sfc, &pattern, path.nodes.items, .{
        .line_width = stroke_width,
        .line_cap_mode = .round,
        .line_join_mode = .round,
        .anti_aliasing_mode = .supersample_4x,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    const pixel_count = @as(usize, width) * @as(usize, height);
    const rgba = try arena.alloc(u8, pixel_count * 4);
    const alpha_buf = sfc.image_surface_alpha8.buf;
    const pitch: usize = @intCast(sfc.getPitch() catch return null);
    for (0..height) |y| {
        const row_src = alpha_buf[y * pitch ..][0..width];
        const row_dst = rgba[y * width * 4 ..][0 .. width * 4];
        for (0..width) |x| {
            const a = row_src[x];
            row_dst[x * 4 + 0] = if (a == 0) 0 else rgb[0];
            row_dst[x * 4 + 1] = if (a == 0) 0 else rgb[1];
            row_dst[x * 4 + 2] = if (a == 0) 0 else rgb[2];
            row_dst[x * 4 + 3] = a;
        }
    }

    const encoded = try gpa.alloc(u8, base64.Encoder.calcSize(rgba.len));
    _ = base64.Encoder.encode(encoded, rgba);
    return encoded;
}

const Transform = struct {
    scale: f64,
    tx: f64,
    ty: f64,

    fn x(self: Transform, vx: f64) f64 {
        return self.tx + vx * self.scale;
    }

    fn y(self: Transform, vy: f64) f64 {
        return self.ty + vy * self.scale;
    }
};

const PathError = Allocator.Error || z2d.Path.Error;

fn buildIconPath(
    arena: Allocator,
    path: *z2d.Path,
    kind: Kind,
    scale: f64,
    tx: f64,
    ty: f64,
) PathError!void {
    const t: Transform = .{ .scale = scale, .tx = tx, .ty = ty };
    switch (kind) {
        .copy => {
            try addRoundedRect(arena, path, t, 8.5, 8.5, 12.5, 12.5, 2.2);
            try addCopyBack(arena, path, t);
        },
        .check => {
            try path.moveTo(arena, t.x(4.5), t.y(12.75));
            try path.lineTo(arena, t.x(9.5), t.y(17.75));
            try path.lineTo(arena, t.x(19.5), t.y(6.75));
        },
        .close => {
            try path.moveTo(arena, t.x(6.0), t.y(6.0));
            try path.lineTo(arena, t.x(18.0), t.y(18.0));
            try path.moveTo(arena, t.x(18.0), t.y(6.0));
            try path.lineTo(arena, t.x(6.0), t.y(18.0));
        },
        .maximize => {
            try path.moveTo(arena, t.x(15.0), t.y(3.5));
            try path.lineTo(arena, t.x(20.5), t.y(3.5));
            try path.lineTo(arena, t.x(20.5), t.y(9.0));
            try path.moveTo(arena, t.x(20.5), t.y(3.5));
            try path.lineTo(arena, t.x(13.8), t.y(10.2));
            try path.moveTo(arena, t.x(9.0), t.y(20.5));
            try path.lineTo(arena, t.x(3.5), t.y(20.5));
            try path.lineTo(arena, t.x(3.5), t.y(15.0));
            try path.moveTo(arena, t.x(3.5), t.y(20.5));
            try path.lineTo(arena, t.x(10.2), t.y(13.8));
        },
        .minimize => {
            try path.moveTo(arena, t.x(4.0), t.y(14.0));
            try path.lineTo(arena, t.x(10.0), t.y(14.0));
            try path.lineTo(arena, t.x(10.0), t.y(20.0));
            try path.moveTo(arena, t.x(3.5), t.y(20.5));
            try path.lineTo(arena, t.x(10.0), t.y(14.0));
            try path.moveTo(arena, t.x(20.0), t.y(10.0));
            try path.lineTo(arena, t.x(14.0), t.y(10.0));
            try path.lineTo(arena, t.x(14.0), t.y(4.0));
            try path.moveTo(arena, t.x(20.5), t.y(3.5));
            try path.lineTo(arena, t.x(14.0), t.y(10.0));
        },
    }
}

fn addRoundedRect(
    arena: Allocator,
    path: *z2d.Path,
    t: Transform,
    x0: f64,
    y0: f64,
    w: f64,
    h: f64,
    r: f64,
) PathError!void {
    const x1 = x0 + w;
    const y1 = y0 + h;
    const k = r * bezier_kappa;
    try path.moveTo(arena, t.x(x0 + r), t.y(y0));
    try path.lineTo(arena, t.x(x1 - r), t.y(y0));
    try path.curveTo(arena, t.x(x1 - r + k), t.y(y0), t.x(x1), t.y(y0 + r - k), t.x(x1), t.y(y0 + r));
    try path.lineTo(arena, t.x(x1), t.y(y1 - r));
    try path.curveTo(arena, t.x(x1), t.y(y1 - r + k), t.x(x1 - r + k), t.y(y1), t.x(x1 - r), t.y(y1));
    try path.lineTo(arena, t.x(x0 + r), t.y(y1));
    try path.curveTo(arena, t.x(x0 + r - k), t.y(y1), t.x(x0), t.y(y1 - r + k), t.x(x0), t.y(y1 - r));
    try path.lineTo(arena, t.x(x0), t.y(y0 + r));
    try path.curveTo(arena, t.x(x0), t.y(y0 + r - k), t.x(x0 + r - k), t.y(y0), t.x(x0 + r), t.y(y0));
    try path.close(arena);
}

fn addCopyBack(arena: Allocator, path: *z2d.Path, t: Transform) PathError!void {
    const r: f64 = 2.2;
    const k = r * bezier_kappa;
    try path.moveTo(arena, t.x(5.2), t.y(15.5));
    try path.curveTo(arena, t.x(5.2 - k), t.y(15.5), t.x(3.0), t.y(15.5 - r + k), t.x(3.0), t.y(15.5 - r));
    try path.lineTo(arena, t.x(3.0), t.y(3.0 + r));
    try path.curveTo(arena, t.x(3.0), t.y(3.0 + r - k), t.x(3.0 + r - k), t.y(3.0), t.x(3.0 + r), t.y(3.0));
    try path.lineTo(arena, t.x(15.5 - r), t.y(3.0));
    try path.curveTo(arena, t.x(15.5 - r + k), t.y(3.0), t.x(15.5), t.y(3.0 + r - k), t.x(15.5), t.y(5.2));
}

const testing = std.testing;

test "icons rasterize copy and check with theme tint and transparent corners" {
    var icons: Icons = .init(testing.allocator);
    defer icons.deinit();
    const palette: ui_spinner.Palette = .{};
    const tint: [3]u8 = .{ 110, 190, 230 };
    const cell: vxfw.Size = .{ .width = 16, .height = 32 };

    const copy = (try icons.resolve(.copy, .{ .rgb = tint }, &palette, cell)).?;
    const copy_again = (try icons.resolve(.copy, .{ .rgb = tint }, &palette, cell)).?;
    const check = (try icons.resolve(.check, .{ .rgb = .{ 120, 210, 140 } }, &palette, cell)).?;
    const close = (try icons.resolve(.close, .{ .rgb = .{ 220, 100, 110 } }, &palette, cell)).?;
    const max = (try icons.resolve(.maximize, .{ .rgb = tint }, &palette, cell)).?;
    const min = (try icons.resolve(.minimize, .{ .rgb = tint }, &palette, cell)).?;
    try testing.expectEqual(copy.id, copy_again.id);
    try testing.expect(copy.id != check.id);
    try testing.expect(close.id != max.id and max.id != min.id);
    try testing.expectEqual(icon_cols, copy.cols);
    try testing.expectEqual(1, copy.rows);

    const rev_pal: ui_spinner.Palette = .{ .bg = .{ 25, 30, 40 } };
    try testing.expectEqual(
        vaxis.Color{ .rgb = .{ 25, 30, 40 } },
        styleForeground(.{ .fg = .{ .rgb = .{ 200, 200, 200 } }, .reverse = true }, &rev_pal),
    );

    const entry = icons.entries.items[0];
    const raw_len = try base64.Decoder.calcSizeForSlice(entry.rgba_b64);
    try testing.expectEqual(@as(usize, 32) * 32 * 4, raw_len);
    const raw = try testing.allocator.alloc(u8, raw_len);
    defer testing.allocator.free(raw);
    try base64.Decoder.decode(raw, entry.rgba_b64);

    try testing.expectEqual(@as(u8, 0), raw[3]);
    var lit: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 4) {
        if (raw[i + 3] > 0) {
            try testing.expectEqual(tint[0], raw[i + 0]);
            try testing.expectEqual(tint[1], raw[i + 1]);
            try testing.expectEqual(tint[2], raw[i + 2]);
            lit += 1;
        }
    }
    try testing.expect(lit > 30);
}

test "icons upload placed entries once, re-upload after markMissing, and clear on cell resize" {
    var icons: Icons = .init(testing.allocator);
    defer icons.deinit();
    const palette: ui_spinner.Palette = .{};

    const placed_icon = (try icons.resolve(.copy, .{ .rgb = .{ 90, 170, 220 } }, &palette, .{
        .width = 10,
        .height = 20,
    })).?;
    const cells = [_]vaxis.Cell{
        .{},
        .{ .image = .{ .img_id = placed_icon.id, .options = .{} } },
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try icons.send(&out.writer, &cells);
    try testing.expectStringStartsWith(out.written(), "\x1b_Ga=t,f=32,s=20,v=20,q=2,i=1073741825,");

    out.clearRetainingCapacity();
    try icons.send(&out.writer, &cells);
    try testing.expectEqualStrings("", out.written());

    icons.markMissing();
    try icons.send(&out.writer, &cells);
    try testing.expectStringStartsWith(out.written(), "\x1b_Ga=t,f=32,s=20,v=20,q=2,i=1073741825,");

    const resized = (try icons.resolve(.copy, .{ .rgb = .{ 90, 170, 220 } }, &palette, .{
        .width = 18,
        .height = 36,
    })).?;
    out.clearRetainingCapacity();
    try icons.send(&out.writer, &.{.{ .image = .{ .img_id = resized.id, .options = .{} } }});
    try testing.expectStringStartsWith(out.written(), "\x1b_Ga=d,d=R,x=1073741825,");
    try testing.expect(std.mem.find(u8, out.written(), "a=t,f=32,s=36,v=36,q=2,i=1073741825,") != null);
}

//! Renders Mermaid drawings into transparent 1:1 RGBA underlays with z2d and
//! manages bounded Kitty graphics uploads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const z2d = @import("z2d");

const mermaid = @import("../../mermaid/mermaid.zig");
const Role = @import("../../protocol/content.zig").Role;
const tui_icons = @import("../icons.zig");
const images = @import("../images.zig");
const themes = @import("../view/theme.zig");
const Theme = themes.Theme;

pub const max_entries: usize = 16;
pub const max_canvas_pixels: u64 = 2_000_000;

/// Resolved Kitty graphics placement returned by `Cache.resolve`.
pub const Placement = struct {
    id: u32,
    px_w: u16,
    px_h: u16,
    cols: u16,
    rows: u16,
};

/// Resolved RGB colors derived from the active `Theme` and `vaxis.Palette`.
pub const Colors = struct {
    bg: [3]u8,
    card_bg: [3]u8,
    border: [3]u8,
    edge: [3]u8,
    roles: std.EnumArray(Role, [3]u8),

    pub fn fromTheme(theme: *const Theme, palette: *const vaxis.Palette) Colors {
        const bg = palette.bg orelse palette.ansi[0] orelse [3]u8{ 30, 34, 42 };
        const fg = tui_icons.colorToRgb(tui_icons.styleForeground(theme.roles.get(.normal), palette), palette);
        const card_bg: [3]u8 = .{
            mixChannel(bg[0], fg[0], 24),
            mixChannel(bg[1], fg[1], 24),
            mixChannel(bg[2], fg[2], 24),
        };
        const border = tui_icons.colorToRgb(tui_icons.styleForeground(theme.border, palette), palette);
        const edge = tui_icons.colorToRgb(tui_icons.styleForeground(theme.decoration, palette), palette);
        var roles: std.EnumArray(Role, [3]u8) = .initUndefined();
        inline for (std.enums.values(Role)) |role| {
            const style = theme.roles.get(role);
            roles.set(role, tui_icons.colorToRgb(tui_icons.styleForeground(style, palette), palette));
        }
        return .{
            .bg = bg,
            .card_bg = card_bg,
            .border = border,
            .edge = edge,
            .roles = roles,
        };
    }

    pub fn hash(self: Colors) u64 {
        var hasher: std.hash.Wyhash = .init(0x4d45524d);
        hasher.update(&self.bg);
        hasher.update(&self.card_bg);
        hasher.update(&self.border);
        hasher.update(&self.edge);
        inline for (std.enums.values(Role)) |role| {
            hasher.update(&self.roles.get(role));
        }
        return hasher.final();
    }
};

const Key = struct {
    source_hash: u64,
    cols: u16,
    rows: u16,
    cell_w: u16,
    cell_h: u16,
    colors_hash: u64,
};

const Entry = struct {
    key: Key,
    id: u32,
    px_w: u16,
    px_h: u16,
    colors: Colors,
    /// The factor from the default stroke width to the entry's stroke width.
    scale: f64,
    paths: []const mermaid.scene.Path,
    /// Holds `paths`.
    arena: std.heap.ArenaAllocator,
    stamp: u64,
};

/// Bounded LRU cache of Mermaid diagram underlays. It holds vector paths and
/// rasterizes them for each upload.
pub const Cache = struct {
    gpa: Allocator,
    ids: images.IdAllocator = .{},
    entries: std.ArrayList(Entry) = .empty,
    retired: std.ArrayList(u32) = .empty,
    clock: u64 = 0,

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn detach(self: *Cache) void {
        self.ids.vx = null;
    }

    pub fn deinit(self: *Cache) void {
        for (self.entries.items) |entry| {
            entry.arena.deinit();
            self.ids.release(entry.id);
        }
        self.entries.deinit(self.gpa);
        for (self.retired.items) |id| self.ids.release(id);
        self.retired.deinit(self.gpa);
        self.* = undefined;
    }

    /// Returns the placement of the underlay of `drawn`, which belongs to
    /// `source`.
    pub fn resolve(
        self: *Cache,
        source: []const u8,
        drawn: *const mermaid.Drawing,
        colors: Colors,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        if (drawn.cols == 0 or drawn.rows == 0 or cell_size.width == 0 or cell_size.height == 0) return null;
        const key: Key = .{
            .source_hash = std.hash.Wyhash.hash(0, source),
            .cols = drawn.cols,
            .rows = drawn.rows,
            .cell_w = cell_size.width,
            .cell_h = cell_size.height,
            .colors_hash = colors.hash(),
        };

        self.clock +|= 1;
        for (self.entries.items) |*entry| {
            if (std.meta.eql(entry.key, key)) {
                entry.stamp = self.clock;
                return .{
                    .id = entry.id,
                    .px_w = entry.px_w,
                    .px_h = entry.px_h,
                    .cols = drawn.cols,
                    .rows = drawn.rows,
                };
            }
        }

        const dims = fitCanvasPixels(drawn.cols, drawn.rows, cell_size);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer arena.deinit();
        const cell: mermaid.scene.Cell = .{ .width = @floatCast(dims.cw), .height = @floatCast(dims.ch) };
        const paths = try mermaid.scene.build(arena.allocator(), drawn, cell);

        try self.evictIfFull();
        const id = try self.ids.next(self.gpa);
        errdefer self.ids.release(id);

        try self.entries.append(self.gpa, .{
            .key = key,
            .id = id,
            .px_w = dims.px_w,
            .px_h = dims.px_h,
            .colors = colors,
            .scale = @max(1, dims.ch / 18),
            .paths = paths,
            .arena = arena,
            .stamp = self.clock,
        });

        return .{
            .id = id,
            .px_w = dims.px_w,
            .px_h = dims.px_h,
            .cols = drawn.cols,
            .rows = drawn.rows,
        };
    }

    /// Uploads missing diagram bitmaps to the terminal and deletes retired IDs.
    pub fn send(
        self: *Cache,
        vx: *vaxis.Vaxis,
        writer: *std.Io.Writer,
        missing: []const u32,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        for (self.retired.items) |id| {
            if (vx.hasImage(id)) {
                images.freeImage(vx, writer, id, .next_render) catch |err| switch (err) {
                    error.WriteFailed => return error.WriteFailed,
                };
            }
            self.ids.release(id);
        }
        self.retired.clearRetainingCapacity();

        for (missing) |id| {
            for (self.entries.items) |*entry| {
                if (entry.id != id) continue;
                const rgba = try rasterize(self.gpa, entry);
                defer self.gpa.free(rgba);
                try images.transmitRgba(vx, self.gpa, writer, entry.id, entry.px_w, entry.px_h, rgba);
                break;
            }
        }
    }

    /// Deletes every diagram image currently stored in the terminal.
    pub fn deleteAll(self: *Cache, vx: *vaxis.Vaxis, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var failed: ?std.Io.Writer.Error = null;
        for (self.entries.items) |entry| {
            if (!vx.hasImage(entry.id)) continue;
            images.freeImage(vx, writer, entry.id, .now) catch |err| {
                if (failed == null) failed = err;
            };
        }
        if (failed) |err| return err;
    }

    fn evictIfFull(self: *Cache) Allocator.Error!void {
        if (self.entries.items.len < max_entries) return;
        var oldest_idx: usize = 0;
        var oldest_stamp: u64 = self.entries.items[0].stamp;
        for (self.entries.items[1..], 1..) |entry, i| {
            if (entry.stamp < oldest_stamp) {
                oldest_stamp = entry.stamp;
                oldest_idx = i;
            }
        }
        try self.retired.append(self.gpa, self.entries.items[oldest_idx].id);
        const victim = self.entries.swapRemove(oldest_idx);
        victim.arena.deinit();
    }
};

const CanvasDims = struct {
    px_w: u16,
    px_h: u16,
    cw: f64,
    ch: f64,
};

fn fitCanvasPixels(cols: u16, rows: u16, cell_size: vxfw.Size) CanvasDims {
    const raw_w: u64 = @as(u64, cols) * cell_size.width;
    const raw_h: u64 = @as(u64, rows) * cell_size.height;
    const pixels = raw_w * raw_h;
    var scale: f64 = 1.0;
    if (pixels > max_canvas_pixels) {
        scale = @sqrt(@as(f64, @floatFromInt(max_canvas_pixels)) / @as(f64, @floatFromInt(pixels)));
    }
    const max_side: f64 = @floatFromInt(std.math.maxInt(u16));
    const fw = std.math.clamp(@round(@as(f64, @floatFromInt(raw_w)) * scale), 1.0, max_side);
    const fh = std.math.clamp(@round(@as(f64, @floatFromInt(raw_h)) * scale), 1.0, max_side);
    const px_w: u16 = @intFromFloat(fw);
    const px_h: u16 = @intFromFloat(fh);
    return .{
        .px_w = px_w,
        .px_h = px_h,
        .cw = fw / @as(f64, @floatFromInt(cols)),
        .ch = fh / @as(f64, @floatFromInt(rows)),
    };
}

/// Returns the straight-alpha RGBA pixels of `entry`.
fn rasterize(gpa: Allocator, entry: *const Entry) Allocator.Error![]u8 {
    const total = @as(usize, entry.px_w) * entry.px_h;
    var img = z2d.surface.ImageSurface(z2d.pixel.RGBA).init(
        gpa,
        entry.px_w,
        entry.px_h,
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const blank = try gpa.alloc(u8, total * 4);
            @memset(blank, 0);
            return blank;
        },
    };
    defer img.deinit(gpa);
    var surface: z2d.Surface = .{ .image_surface_rgba = img };
    for (entry.paths) |path| try drawPath(gpa, &surface, path, entry.colors, entry.scale);

    const out = try gpa.alloc(u8, total * 4);
    const src_buf = surface.image_surface_rgba.buf;
    for (0..total) |i| {
        const off = i * 4;
        const pix: z2d.pixel.RGBA = .{
            .r = src_buf[off + 0],
            .g = src_buf[off + 1],
            .b = src_buf[off + 2],
            .a = src_buf[off + 3],
        };
        const straight = pix.demultiply();
        out[off + 0] = straight.r;
        out[off + 1] = straight.g;
        out[off + 2] = straight.b;
        out[off + 3] = straight.a;
    }
    return out;
}

fn drawPath(
    gpa: Allocator,
    surface: *z2d.Surface,
    path: mermaid.scene.Path,
    colors: Colors,
    scale: f64,
) Allocator.Error!void {
    var traced: z2d.Path = .{};
    defer traced.deinit(gpa);
    for (path.steps) |step| switch (step) {
        .move => |to| try traced.moveTo(gpa, to.x, to.y),
        .line => |to| try traced.lineTo(gpa, to.x, to.y),
        .curve => |points| try curveTo(
            gpa,
            &traced,
            points[0].x,
            points[0].y,
            points[1].x,
            points[1].y,
            points[2].x,
            points[2].y,
        ),
        .close => try traced.close(gpa),
    };
    if (path.fill) |fill| try fillPath(gpa, surface, &traced, pattern(colors, fill));
    if (path.stroke) |stroke| {
        const dashes = [_]f64{ 5 * scale, 3.5 * scale };
        try strokePath(
            gpa,
            surface,
            &traced,
            pattern(colors, stroke.paint),
            stroke.width,
            if (stroke.dashed) &dashes else &.{},
        );
    }
}

fn pattern(colors: Colors, paint: mermaid.scene.Paint) z2d.Pattern {
    return rgbaPattern(switch (paint.ink) {
        .background => colors.bg,
        .surface => colors.card_bg,
        .border => colors.border,
        .edge => colors.edge,
        .role => |role| colors.roles.get(role),
    }, paint.alpha);
}

fn curveTo(
    gpa: Allocator,
    path: *z2d.Path,
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
    x3: f64,
    y3: f64,
) Allocator.Error!void {
    path.curveTo(gpa, x1, y1, x2, y2, x3, y3) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidMatrix, error.NoCurrentPoint => {},
    };
}

fn fillPath(
    gpa: Allocator,
    surface: *z2d.Surface,
    path: *const z2d.Path,
    paint: z2d.Pattern,
) Allocator.Error!void {
    if (path.nodes.items.len == 0) return;
    z2d.painter.fill(gpa, surface, &paint, path.nodes.items, .{
        .anti_aliasing_mode = .supersample_4x,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

fn strokePath(
    gpa: Allocator,
    surface: *z2d.Surface,
    path: *const z2d.Path,
    paint: z2d.Pattern,
    line_width: f64,
    dashes: []const f64,
) Allocator.Error!void {
    if (path.nodes.items.len == 0) return;
    z2d.painter.stroke(gpa, surface, &paint, path.nodes.items, .{
        .line_width = line_width,
        .line_cap_mode = .round,
        .line_join_mode = .round,
        .dashes = dashes,
        .anti_aliasing_mode = .supersample_4x,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

fn rgbaPattern(rgb: [3]u8, alpha: f32) z2d.Pattern {
    const r = @as(f32, @floatFromInt(rgb[0])) / 255.0;
    const g = @as(f32, @floatFromInt(rgb[1])) / 255.0;
    const b = @as(f32, @floatFromInt(rgb[2])) / 255.0;
    return .{ .opaque_pattern = .{ .pixel = .{ .rgba = .fromClamped(r, g, b, alpha) } } };
}

fn mixChannel(base: u8, target: u8, weight_256: u16) u8 {
    const a: u16 = @as(u16, base) * (256 - weight_256);
    const b: u16 = @as(u16, target) * weight_256;
    return @intCast((a + b) / 256);
}

fn measureBytes(text: []const u8) u16 {
    return @intCast(text.len);
}

test "a diagram has one cached underlay with opaque and transparent pixels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const src =
        \\flowchart LR
        \\  subgraph core["Core"]
        \\    A[Parse]:::accent -->|ok| B(Layout):::added
        \\  end
    ;
    const diagram = (try mermaid.parse(arena.allocator(), src, .{})).?;
    const drawn = try diagram.layout(arena.allocator(), 80, &measureBytes);
    const colors: Colors = .fromTheme(&themes.default, &.{});

    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();

    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const first = (try cache.resolve(src, &drawn, colors, cell)).?;
    const second = (try cache.resolve(src, &drawn, colors, cell)).?;
    try testing.expectEqual(first.id, second.id);
    try testing.expectEqual(@as(usize, 1), cache.entries.items.len);

    var non_zero_alpha: usize = 0;
    var transparent_px: usize = 0;
    const rgba = try rasterize(testing.allocator, &cache.entries.items[0]);
    defer testing.allocator.free(rgba);
    try testing.expectEqual(@as(usize, first.px_w) * first.px_h * 4, rgba.len);
    var i: usize = 3;
    while (i < rgba.len) : (i += 4) {
        if (rgba[i] == 0) transparent_px += 1 else non_zero_alpha += 1;
    }
    try testing.expect(non_zero_alpha > 0);
    try testing.expect(transparent_px > 0);
}

test "a diagram that the terminal lost is sent again" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "flowchart LR\nA --> B";
    const diagram = (try mermaid.parse(arena.allocator(), source, .{})).?;
    const drawn = try diagram.layout(arena.allocator(), 80, &measureBytes);

    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &fixture.vx;
    const colors: Colors = .fromTheme(&themes.default, &.{});
    const id = (try cache.resolve(source, &drawn, colors, .{ .width = 10, .height = 20 })).?.id;

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&.{id}));
    const command = std.mem.find(u8, out.written(), "\x1b_G").?;
    const first = try arena.allocator().dupe(u8, out.written()[command..]);

    out.clearRetainingCapacity();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&.{id}));
    try testing.expectEqual(0, out.written().len);

    try cache.deleteAll(&fixture.vx, &out.writer);
    fixture.vx.markImagesMissing();
    out.clearRetainingCapacity();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&.{id}));
    try testing.expectStringEndsWith(out.written(), first);
}

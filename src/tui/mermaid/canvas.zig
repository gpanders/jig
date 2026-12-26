//! Renders Mermaid cell-grid layouts into transparent 1:1 RGBA underlays with
//! z2d and manages bounded Kitty graphics uploads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const z2d = @import("z2d");

const Role = @import("../../protocol/content.zig").Role;
const tui_icons = @import("../icons.zig");
const images = @import("../images.zig");
const themes = @import("../view/theme.zig");
const Theme = themes.Theme;
const layout_mod = @import("layout.zig");
const parser = @import("parser.zig");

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
    rgba: []u8 = &.{},
    stamp: u64 = 0,
};

/// Bounded LRU cache of Kitty-uploaded Mermaid diagram underlays.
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
            if (entry.rgba.len > 0) self.gpa.free(entry.rgba);
            self.ids.release(entry.id);
        }
        self.entries.deinit(self.gpa);
        for (self.retired.items) |id| self.ids.release(id);
        self.retired.deinit(self.gpa);
        self.* = undefined;
    }

    /// Resolves or rasterizes the Glass Layer RGBA underlay for `laid`.
    pub fn resolve(
        self: *Cache,
        source: []const u8,
        laid: *const layout_mod.Layout,
        colors: Colors,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        if (laid.cols == 0 or laid.rows == 0 or cell_size.width == 0 or cell_size.height == 0) return null;
        const key: Key = .{
            .source_hash = std.hash.Wyhash.hash(0, source),
            .cols = laid.cols,
            .rows = laid.rows,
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
                    .cols = laid.cols,
                    .rows = laid.rows,
                };
            }
        }

        const dims = fitCanvasPixels(laid.cols, laid.rows, cell_size);
        const rgba = try rasterize(self.gpa, laid, colors, dims.px_w, dims.px_h, dims.cw, dims.ch);
        errdefer self.gpa.free(rgba);

        try self.evictIfFull();
        const id = try self.ids.next(self.gpa);
        errdefer self.ids.release(id);

        try self.entries.append(self.gpa, .{
            .key = key,
            .id = id,
            .px_w = dims.px_w,
            .px_h = dims.px_h,
            .rgba = rgba,
            .stamp = self.clock,
        });

        return .{
            .id = id,
            .px_w = dims.px_w,
            .px_h = dims.px_h,
            .cols = laid.cols,
            .rows = laid.rows,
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
                if (entry.rgba.len == 0) break;
                defer {
                    self.gpa.free(entry.rgba);
                    entry.rgba = &.{};
                }
                try images.transmitRgba(vx, self.gpa, writer, entry.id, entry.px_w, entry.px_h, entry.rgba);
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
        const victim = self.entries.swapRemove(oldest_idx);
        if (victim.rgba.len > 0) self.gpa.free(victim.rgba);
        try self.retired.append(self.gpa, victim.id);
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

/// Rasterizes the diagram geometry into a straight-alpha RGBA buffer of size
/// `px_w * px_h * 4`.
pub fn rasterize(
    gpa: Allocator,
    laid: *const layout_mod.Layout,
    colors: Colors,
    px_w: u16,
    px_h: u16,
    cw: f64,
    ch: f64,
) Allocator.Error![]u8 {
    var img = z2d.surface.ImageSurface(z2d.pixel.RGBA).init(
        gpa,
        @intCast(px_w),
        @intCast(px_h),
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try gpa.alloc(u8, @as(usize, px_w) * px_h * 4),
    };
    defer img.deinit(gpa);
    var surface: z2d.Surface = .{ .image_surface_rgba = img };
    const dpi_scale = @max(1.0, ch / 18.0);

    for (laid.groups) |grp| {
        try drawGroup(gpa, &surface, grp, colors, cw, ch, dpi_scale);
    }
    for (laid.edges) |edge| {
        try drawEdge(gpa, &surface, laid.nodes, edge, colors, cw, ch, dpi_scale);
    }
    for (laid.nodes) |node| {
        try drawNode(gpa, &surface, node, colors, cw, ch, dpi_scale);
    }

    const total = @as(usize, px_w) * px_h;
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

fn drawGroup(
    gpa: Allocator,
    surface: *z2d.Surface,
    grp: layout_mod.GroupBox,
    colors: Colors,
    cw: f64,
    ch: f64,
    scale: f64,
) Allocator.Error!void {
    const neutral = grp.role == .muted or grp.role == .normal;
    const stroke_rgb = if (neutral) colors.border else colors.roles.get(grp.role);
    const fill_rgb = if (neutral) colors.card_bg else stroke_rgb;
    const hdr_rgb = if (neutral) colors.roles.get(.accent) else stroke_rgb;
    const box_fill_alpha: f32 = if (neutral) 0.16 else 0.06;
    const hdr_fill_alpha: f32 = if (neutral) 0.08 else 0.10;
    const x = @as(f64, @floatFromInt(grp.col)) * cw + cw * 0.2;
    const y = @as(f64, @floatFromInt(grp.row)) * ch + ch * 0.64;
    const w = @as(f64, @floatFromInt(grp.width)) * cw - cw * 0.4;
    const h = @as(f64, @floatFromInt(grp.height)) * ch - ch * 0.98;
    if (w <= 2 or h <= 2) return;
    const r = @min(8.0 * scale, @min(w, h) * 0.25);

    var box: z2d.Path = .{};
    defer box.deinit(gpa);
    try appendRoundedRect(gpa, &box, x, y, w, h, r);
    try fillPath(gpa, surface, &box, rgbaPattern(fill_rgb, box_fill_alpha));
    try strokePath(gpa, surface, &box, rgbaPattern(stroke_rgb, 0.50), 1.2 * scale, &.{});

    const hdr_h = @min(h * 0.45, ch * 1.70);
    var hdr: z2d.Path = .{};
    defer hdr.deinit(gpa);
    try appendTopRoundedRect(gpa, &hdr, x, y, w, hdr_h, r);
    try fillPath(gpa, surface, &hdr, rgbaPattern(hdr_rgb, hdr_fill_alpha));

    var divider: z2d.Path = .{};
    defer divider.deinit(gpa);
    try divider.moveTo(gpa, x, y + hdr_h);
    try divider.lineTo(gpa, x + w, y + hdr_h);
    try strokePath(gpa, surface, &divider, rgbaPattern(stroke_rgb, 0.28), 1.0 * scale, &.{});
}

fn drawNode(
    gpa: Allocator,
    surface: *z2d.Surface,
    node: layout_mod.NodeBox,
    colors: Colors,
    cw: f64,
    ch: f64,
    scale: f64,
) Allocator.Error!void {
    const x = @as(f64, @floatFromInt(node.col)) * cw + cw * 0.28;
    const y = @as(f64, @floatFromInt(node.row)) * ch + ch * 0.42;
    const w = @as(f64, @floatFromInt(node.width)) * cw - cw * 0.56;
    const h = @as(f64, @floatFromInt(node.height)) * ch - ch * 0.84;
    if (w <= 2 or h <= 2) return;

    const stroke_rgb = if (node.role == .normal) colors.border else colors.roles.get(node.role);
    const fill_rgb = if (node.role == .normal) colors.card_bg else stroke_rgb;
    const fill_alpha: f32 = if (node.role == .normal) 0.42 else 0.12;

    var path: z2d.Path = .{};
    defer path.deinit(gpa);
    switch (node.shape) {
        .diamond => {
            const cx = x + w * 0.5;
            const cy = y + h * 0.5;
            try path.moveTo(gpa, cx, y);
            try path.lineTo(gpa, x + w, cy);
            try path.lineTo(gpa, cx, y + h);
            try path.lineTo(gpa, x, cy);
            try path.close(gpa);
        },
        .stadium, .circle => {
            try appendRoundedRect(gpa, &path, x, y, w, h, h * 0.48);
        },
        .rounded => {
            try appendRoundedRect(gpa, &path, x, y, w, h, @min(9.0 * scale, @min(w, h) * 0.35));
        },
        .rect, .cylinder, .subroutine => {
            try appendRoundedRect(gpa, &path, x, y, w, h, @min(6.0 * scale, @min(w, h) * 0.28));
        },
    }

    try fillPath(gpa, surface, &path, rgbaPattern(fill_rgb, fill_alpha));
    try strokePath(gpa, surface, &path, rgbaPattern(stroke_rgb, 0.86), 1.4 * scale, &.{});

    if (node.has_link and node.shape != .diamond) {
        var accent_bar: z2d.Path = .{};
        defer accent_bar.deinit(gpa);
        const bar_w = 2.2 * scale;
        const inset = @min(h * 0.2, 5.0 * scale);
        const bar_h = @max(2.0, h - inset * 2.0);
        try appendRoundedRect(gpa, &accent_bar, x + 1.0 * scale, y + inset, bar_w, bar_h, bar_w * 0.5);
        try fillPath(gpa, surface, &accent_bar, rgbaPattern(stroke_rgb, 0.92));
    }
}

fn drawEdge(
    gpa: Allocator,
    surface: *z2d.Surface,
    nodes: []const layout_mod.NodeBox,
    edge: layout_mod.EdgeRoute,
    colors: Colors,
    cw: f64,
    ch: f64,
    scale: f64,
) Allocator.Error!void {
    const src = nodes[edge.source];
    const dst = nodes[edge.target];
    const anchors = computeAnchors(src, dst, edge.orientation, cw, ch);

    var curve: z2d.Path = .{};
    defer curve.deinit(gpa);
    try curve.moveTo(gpa, anchors.x1, anchors.y1);
    if (edge.orientation == .horizontal) {
        const cx = (anchors.x1 + anchors.x2) * 0.5;
        try curveTo(gpa, &curve, cx, anchors.y1, cx, anchors.y2, anchors.x2, anchors.y2);
    } else {
        const cy = (anchors.y1 + anchors.y2) * 0.5;
        try curveTo(gpa, &curve, anchors.x1, cy, anchors.x2, cy, anchors.x2, anchors.y2);
    }

    const line_w: f64 = switch (edge.style) {
        .thick => 2.2 * scale,
        .solid, .dashed => 1.45 * scale,
    };
    const dash_pair = [_]f64{ 5.0 * scale, 3.5 * scale };
    const dashes: []const f64 = if (edge.style == .dashed) &dash_pair else &.{};
    const stroke_pat = rgbaPattern(colors.edge, 0.86);
    try strokePath(gpa, surface, &curve, stroke_pat, line_w, dashes);

    const arrow_len = 6.5 * scale;
    const tip_dx = if (edge.orientation == .horizontal) anchors.x2 - anchors.x1 else 0.0;
    const tip_dy = if (edge.orientation == .vertical) anchors.y2 - anchors.y1 else 0.0;
    try drawArrowHead(gpa, surface, anchors.x2, anchors.y2, tip_dx, tip_dy, arrow_len, stroke_pat);
    if (edge.bidirectional) {
        try drawArrowHead(gpa, surface, anchors.x1, anchors.y1, -tip_dx, -tip_dy, arrow_len, stroke_pat);
    }

    if (edge.has_label and edge.label.len > 0) {
        const label_cy = (@as(f64, @floatFromInt(edge.label_row)) + 0.5) * ch;
        const edge_mid_y = (anchors.y1 + anchors.y2) * 0.5;
        if (edge.orientation == .vertical or @abs(edge_mid_y - label_cy) < ch * 0.45) {
            const lw = @as(f64, @floatFromInt(edge.label.len)) * cw;
            const px = (@as(f64, @floatFromInt(edge.label_col)) - 0.45) * cw;
            const py = @as(f64, @floatFromInt(edge.label_row)) * ch + ch * 0.08;
            const pw = lw + cw * 0.9;
            const ph = ch * 0.84;
            var pill: z2d.Path = .{};
            defer pill.deinit(gpa);
            try appendRoundedRect(gpa, &pill, px, py, pw, ph, 4.0 * scale);
            try fillPath(gpa, surface, &pill, rgbaPattern(colors.bg, 0.92));
            try strokePath(gpa, surface, &pill, rgbaPattern(colors.edge, 0.60), 1.0 * scale, &.{});
        }
    }
}

const Anchors = struct {
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
};

fn computeAnchors(
    src: layout_mod.NodeBox,
    dst: layout_mod.NodeBox,
    orient: layout_mod.Orientation,
    cw: f64,
    ch: f64,
) Anchors {
    const sx = (@as(f64, @floatFromInt(src.col)) + @as(f64, @floatFromInt(src.width)) * 0.5) * cw;
    const sy = (@as(f64, @floatFromInt(src.row)) + @as(f64, @floatFromInt(src.height)) * 0.5) * ch;
    const dx = (@as(f64, @floatFromInt(dst.col)) + @as(f64, @floatFromInt(dst.width)) * 0.5) * cw;
    const dy = (@as(f64, @floatFromInt(dst.row)) + @as(f64, @floatFromInt(dst.height)) * 0.5) * ch;

    if (orient == .horizontal) {
        if (dst.col >= src.col) {
            return .{
                .x1 = @as(f64, @floatFromInt(src.col + src.width)) * cw - cw * 0.28,
                .y1 = sy,
                .x2 = @as(f64, @floatFromInt(dst.col)) * cw + cw * 0.28,
                .y2 = dy,
            };
        }
        return .{
            .x1 = @as(f64, @floatFromInt(src.col)) * cw + cw * 0.28,
            .y1 = sy,
            .x2 = @as(f64, @floatFromInt(dst.col + dst.width)) * cw - cw * 0.28,
            .y2 = dy,
        };
    }

    if (dst.row >= src.row) {
        return .{
            .x1 = sx,
            .y1 = @as(f64, @floatFromInt(src.row + src.height)) * ch - ch * 0.42,
            .x2 = dx,
            .y2 = @as(f64, @floatFromInt(dst.row)) * ch + ch * 0.42,
        };
    }
    return .{
        .x1 = sx,
        .y1 = @as(f64, @floatFromInt(src.row)) * ch + ch * 0.42,
        .x2 = dx,
        .y2 = @as(f64, @floatFromInt(dst.row + dst.height)) * ch - ch * 0.42,
    };
}

fn drawArrowHead(
    gpa: Allocator,
    surface: *z2d.Surface,
    tip_x: f64,
    tip_y: f64,
    dir_x: f64,
    dir_y: f64,
    size: f64,
    pattern: z2d.Pattern,
) Allocator.Error!void {
    const len = @sqrt(dir_x * dir_x + dir_y * dir_y);
    if (len < 0.001) return;
    const ux = dir_x / len;
    const uy = dir_y / len;
    const px = -uy;
    const py = ux;
    const bx = tip_x - ux * size;
    const by = tip_y - uy * size;
    const half_w = size * 0.45;

    var tri: z2d.Path = .{};
    defer tri.deinit(gpa);
    try tri.moveTo(gpa, tip_x, tip_y);
    try tri.lineTo(gpa, bx + px * half_w, by + py * half_w);
    try tri.lineTo(gpa, bx - px * half_w, by - py * half_w);
    try tri.close(gpa);
    try fillPath(gpa, surface, &tri, pattern);
}

fn appendRoundedRect(
    gpa: Allocator,
    path: *z2d.Path,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    r: f64,
) Allocator.Error!void {
    const k = 0.5522847498307936;
    const rx = @min(r, w * 0.5);
    const ry = @min(r, h * 0.5);
    const x1 = x + w;
    const y1 = y + h;

    try path.moveTo(gpa, x + rx, y);
    try path.lineTo(gpa, x1 - rx, y);
    try curveTo(gpa, path, x1 - rx * (1.0 - k), y, x1, y + ry * (1.0 - k), x1, y + ry);
    try path.lineTo(gpa, x1, y1 - ry);
    try curveTo(gpa, path, x1, y1 - ry * (1.0 - k), x1 - rx * (1.0 - k), y1, x1 - rx, y1);
    try path.lineTo(gpa, x + rx, y1);
    try curveTo(gpa, path, x + rx * (1.0 - k), y1, x, y1 - ry * (1.0 - k), x, y1 - ry);
    try path.lineTo(gpa, x, y + ry);
    try curveTo(gpa, path, x, y + ry * (1.0 - k), x + rx * (1.0 - k), y, x + rx, y);
    try path.close(gpa);
}

fn appendTopRoundedRect(
    gpa: Allocator,
    path: *z2d.Path,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    r: f64,
) Allocator.Error!void {
    const k = 0.5522847498307936;
    const rx = @min(r, w * 0.5);
    const ry = @min(r, h);
    const x1 = x + w;
    const y1 = y + h;

    try path.moveTo(gpa, x + rx, y);
    try path.lineTo(gpa, x1 - rx, y);
    try curveTo(gpa, path, x1 - rx * (1.0 - k), y, x1, y + ry * (1.0 - k), x1, y + ry);
    try path.lineTo(gpa, x1, y1);
    try path.lineTo(gpa, x, y1);
    try path.lineTo(gpa, x, y + ry);
    try curveTo(gpa, path, x, y + ry * (1.0 - k), x + rx * (1.0 - k), y, x + rx, y);
    try path.close(gpa);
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
    pattern: z2d.Pattern,
) Allocator.Error!void {
    if (path.nodes.items.len == 0) return;
    z2d.painter.fill(gpa, surface, &pattern, path.nodes.items, .{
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
    pattern: z2d.Pattern,
    line_width: f64,
    dashes: []const f64,
) Allocator.Error!void {
    if (path.nodes.items.len == 0) return;
    z2d.painter.stroke(gpa, surface, &pattern, path.nodes.items, .{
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

test "Cache.resolve rasterizes non-empty transparent RGBA and caches by key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const src =
        \\flowchart LR
        \\  subgraph core["Core"]
        \\    A[Parse]:::accent -->|ok| B(Layout):::added
        \\  end
    ;
    const graph = (try parser.parse(arena.allocator(), src)).?;
    const laid = try layout_mod.compute(arena.allocator(), &graph, 80, .unicode);
    const colors: Colors = .fromTheme(&themes.default, &.{});

    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();

    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const first = (try cache.resolve(src, &laid, colors, cell)).?;
    const second = (try cache.resolve(src, &laid, colors, cell)).?;
    try testing.expectEqual(first.id, second.id);
    try testing.expectEqual(@as(usize, 1), cache.entries.items.len);

    var non_zero_alpha: usize = 0;
    var transparent_px: usize = 0;
    const rgba = cache.entries.items[0].rgba;
    try testing.expectEqual(@as(usize, first.px_w) * first.px_h * 4, rgba.len);
    var i: usize = 3;
    while (i < rgba.len) : (i += 4) {
        if (rgba[i] == 0) transparent_px += 1 else non_zero_alpha += 1;
    }
    try testing.expect(non_zero_alpha > 0);
    try testing.expect(transparent_px > 0);
}

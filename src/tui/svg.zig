//! Minimal bounded SVG subset and path parser rasterized with z2d into
//! straight-alpha RGBA images for UI icons.

const std = @import("std");
const Allocator = std.mem.Allocator;

const z2d = @import("z2d");

const max_source_bytes: usize = 16 * 1024;
const max_elements: usize = 64;
const max_commands: usize = 256;
const max_group_depth: usize = 16;
const default_viewbox: f64 = 24.0;
const bezier_kappa: f64 = 0.5522847498;

const ViewBox = struct {
    min_x: f64 = 0,
    min_y: f64 = 0,
    width: f64 = default_viewbox,
    height: f64 = default_viewbox,
};

const PaintStyle = struct {
    fill: bool = true,
    fill_rule: z2d.options.FillRule = .non_zero,
    stroke: bool = false,
    stroke_width: f64 = 1.0,
    line_cap: z2d.options.CapMode = .butt,
    line_join: z2d.options.JoinMode = .miter,
    opacity: f64 = 1.0,
    fill_opacity: f64 = 1.0,
    stroke_opacity: f64 = 1.0,

    const bare_path: PaintStyle = .{
        .fill = false,
        .stroke = true,
        .stroke_width = 2.0,
        .line_cap = .round,
        .line_join = .round,
    };
};

/// How an SVG viewBox fits into the target pixel canvas.
pub const Fit = enum {
    /// Uniform scale inside padded margins (standard UI icons).
    padded,
    /// Uniform scale filling the full canvas while preserving aspect ratio (1-cell glyphs).
    contain,
    /// Non-uniform edge-to-edge fill (scrollbar segments and pill endcaps).
    stretch,
};

const Transform = struct {
    min_x: f64,
    min_y: f64,
    sx: f64,
    sy: f64,
    scale: f64,
    ox: f64,
    oy: f64,

    fn init(vb: ViewBox, px_w: u16, px_h: u16, fit: Fit) Transform {
        const fw: f64 = @floatFromInt(px_w);
        const fh: f64 = @floatFromInt(px_h);
        switch (fit) {
            .padded => {
                const pad_x = @min(fw, fh) * 0.08;
                const target_w = fw - 2.0 * pad_x;
                const target_h = fh * 0.76;
                const scale = @min(target_w / vb.width, target_h / vb.height);
                return .{
                    .min_x = vb.min_x,
                    .min_y = vb.min_y,
                    .sx = scale,
                    .sy = scale,
                    .scale = scale,
                    .ox = (fw - vb.width * scale) * 0.5,
                    .oy = (fh - vb.height * scale) * 0.5,
                };
            },
            .contain => {
                const scale = @min(fw / vb.width, fh / vb.height);
                return .{
                    .min_x = vb.min_x,
                    .min_y = vb.min_y,
                    .sx = scale,
                    .sy = scale,
                    .scale = scale,
                    .ox = (fw - vb.width * scale) * 0.5,
                    .oy = (fh - vb.height * scale) * 0.5,
                };
            },
            .stretch => {
                const sx = fw / vb.width;
                const sy = fh / vb.height;
                return .{
                    .min_x = vb.min_x,
                    .min_y = vb.min_y,
                    .sx = sx,
                    .sy = sy,
                    .scale = @min(sx, sy),
                    .ox = 0,
                    .oy = 0,
                };
            },
        }
    }

    fn x(self: Transform, vx: f64) f64 {
        return self.ox + (vx - self.min_x) * self.sx;
    }

    fn y(self: Transform, vy: f64) f64 {
        return self.oy + (vy - self.min_y) * self.sy;
    }
};

/// Rasterized straight-alpha RGBA image and its pixel dimensions.
pub const Raster = struct {
    width: u16,
    height: u16,
    pixels: []u8,
};

/// Rasterizes an SVG icon or bare SVG path `d` string tinted with `rgb` into a
/// straight-alpha RGBA buffer of `px_w` by `px_h` pixels.
/// Returns `null` when `source` is empty or malformed.
pub fn rasterizeRgba(
    gpa: Allocator,
    source: []const u8,
    rgb: [3]u8,
    px_w: u16,
    px_h: u16,
) Allocator.Error!?Raster {
    return rasterizeFitRgba(gpa, source, rgb, px_w, px_h, .padded);
}

/// Like `rasterizeRgba`, mapping the SVG viewBox edge-to-edge without icon
/// margin padding and collapsing uniform columns or rows to 1-pixel strips.
pub fn rasterizeFullBleedRgba(
    gpa: Allocator,
    source: []const u8,
    rgb: [3]u8,
    px_w: u16,
    px_h: u16,
) Allocator.Error!?Raster {
    return rasterizeFitRgba(gpa, source, rgb, px_w, px_h, .stretch);
}

/// Like `rasterizeRgba`, fitting the SVG viewBox according to `fit`.
pub fn rasterizeFitRgba(
    gpa: Allocator,
    source: []const u8,
    rgb: [3]u8,
    px_w: u16,
    px_h: u16,
    fit: Fit,
) Allocator.Error!?Raster {
    const trimmed = std.mem.trim(u8, source, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_source_bytes or px_w == 0 or px_h == 0) return null;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const alpha_surface = z2d.surface.ImageSurface(z2d.pixel.Alpha8).init(
        arena,
        px_w,
        px_h,
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    var surface: z2d.Surface = .{ .image_surface_alpha8 = alpha_surface };
    if (!try renderToSurface(arena, &surface, trimmed, px_w, px_h, fit)) return null;

    const dims = if (fit == .stretch)
        collapsedDimensions(&surface.image_surface_alpha8)
    else
        CollapsedSize{ .width = px_w, .height = px_h };
    const pixels = try tintRgbaRect(gpa, &surface.image_surface_alpha8, rgb, dims.width, dims.height);
    std.debug.assert(pixels.len == @as(usize, dims.width) * dims.height * 4);
    return .{
        .width = dims.width,
        .height = dims.height,
        .pixels = pixels,
    };
}

/// Straight-alpha RGBA frames sharing one rasterized mask.
pub const PixelSeries = struct {
    first: []u8,
    extras: [][]u8,
};

/// Rasterizes `source` once and returns straight-alpha RGBA frames tinted with
/// `rgb`, multiplying each pixel's alpha by the matching entry of `factors`.
/// Returns null when `source` cannot be parsed.
pub fn rasterizeAlphaSeriesRgba(
    gpa: Allocator,
    source: []const u8,
    rgb: [3]u8,
    px_w: u16,
    px_h: u16,
    factors: []const f64,
    fit: Fit,
) Allocator.Error!?PixelSeries {
    std.debug.assert(factors.len >= 2);
    const trimmed = std.mem.trim(u8, source, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_source_bytes or px_w == 0 or px_h == 0) return null;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const alpha_surface = z2d.surface.ImageSurface(z2d.pixel.Alpha8).init(
        arena,
        px_w,
        px_h,
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    var surface: z2d.Surface = .{ .image_surface_alpha8 = alpha_surface };
    if (!try renderToSurface(arena, &surface, trimmed, px_w, px_h, fit)) return null;

    const rgba_len = @as(usize, px_w) * px_h * 4;
    const first = try gpa.alloc(u8, rgba_len);
    errdefer gpa.free(first);
    tintRgbaInto(first, &surface.image_surface_alpha8, rgb, factors[0]);

    const extras = try gpa.alloc([]u8, factors.len - 1);
    var built: usize = 0;
    errdefer {
        for (extras[0..built]) |frame| gpa.free(frame);
        gpa.free(extras);
    }
    for (factors[1..], 0..) |factor, i| {
        const frame = try gpa.alloc(u8, rgba_len);
        tintRgbaInto(frame, &surface.image_surface_alpha8, rgb, factor);
        extras[i] = frame;
        built += 1;
    }
    return .{ .first = first, .extras = extras };
}

/// Rasterizes `from_source` (tinted `from_rgb`) and `to_source` (tinted `to_rgb`)
/// once each and returns straight-alpha RGBA frames blended according to each
/// `{ from_alpha, to_alpha }` entry in `weights`. Returns null when either
/// source cannot be parsed.
pub fn rasterizeTransitionRgba(
    gpa: Allocator,
    from_source: []const u8,
    from_rgb: [3]u8,
    to_source: []const u8,
    to_rgb: [3]u8,
    px_w: u16,
    px_h: u16,
    weights: []const [2]f64,
) Allocator.Error!?PixelSeries {
    std.debug.assert(weights.len >= 2);
    const from_trimmed = std.mem.trim(u8, from_source, " \t\r\n");
    const to_trimmed = std.mem.trim(u8, to_source, " \t\r\n");
    if (from_trimmed.len == 0 or from_trimmed.len > max_source_bytes or
        to_trimmed.len == 0 or to_trimmed.len > max_source_bytes or
        px_w == 0 or px_h == 0)
    {
        return null;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const from_alpha = z2d.surface.ImageSurface(z2d.pixel.Alpha8).init(
        arena,
        px_w,
        px_h,
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var from_surface: z2d.Surface = .{ .image_surface_alpha8 = from_alpha };
    if (!try renderToSurface(arena, &from_surface, from_trimmed, px_w, px_h, .padded)) return null;

    const to_alpha = z2d.surface.ImageSurface(z2d.pixel.Alpha8).init(
        arena,
        px_w,
        px_h,
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var to_surface: z2d.Surface = .{ .image_surface_alpha8 = to_alpha };
    if (!try renderToSurface(arena, &to_surface, to_trimmed, px_w, px_h, .padded)) return null;

    const rgba_len = @as(usize, px_w) * px_h * 4;
    const first = try gpa.alloc(u8, rgba_len);
    errdefer gpa.free(first);
    blendRgbaInto(
        first,
        &from_surface.image_surface_alpha8,
        from_rgb,
        weights[0][0],
        &to_surface.image_surface_alpha8,
        to_rgb,
        weights[0][1],
    );

    const extras = try gpa.alloc([]u8, weights.len - 1);
    var built: usize = 0;
    errdefer {
        for (extras[0..built]) |frame| gpa.free(frame);
        gpa.free(extras);
    }
    for (weights[1..], 0..) |weight, i| {
        const frame = try gpa.alloc(u8, rgba_len);
        blendRgbaInto(
            frame,
            &from_surface.image_surface_alpha8,
            from_rgb,
            weight[0],
            &to_surface.image_surface_alpha8,
            to_rgb,
            weight[1],
        );
        extras[i] = frame;
        built += 1;
    }
    return .{ .first = first, .extras = extras };
}

fn blendRgbaInto(
    rgba: []u8,
    from_surface: *const z2d.surface.ImageSurface(z2d.pixel.Alpha8),
    from_rgb: [3]u8,
    from_weight: f64,
    to_surface: *const z2d.surface.ImageSurface(z2d.pixel.Alpha8),
    to_rgb: [3]u8,
    to_weight: f64,
) void {
    std.debug.assert(from_surface.width == to_surface.width);
    std.debug.assert(from_surface.height == to_surface.height);
    const width: usize = @intCast(from_surface.width);
    const height: usize = @intCast(from_surface.height);
    const from_pitch: usize = @intCast(from_surface.pitch);
    const to_pitch: usize = @intCast(to_surface.pitch);
    std.debug.assert(rgba.len == width * height * 4);

    var dst: usize = 0;
    for (0..height) |row| {
        const from_row = from_surface.buf[row * from_pitch ..][0..width];
        const to_row = to_surface.buf[row * to_pitch ..][0..width];
        for (from_row, to_row) |fa_byte, ta_byte| {
            const a1 = (@as(f64, @floatFromInt(fa_byte)) / 255.0) * from_weight;
            const a2 = (@as(f64, @floatFromInt(ta_byte)) / 255.0) * to_weight;
            const sum = a1 + a2;
            if (sum <= 0.0) {
                rgba[dst + 0] = 0;
                rgba[dst + 1] = 0;
                rgba[dst + 2] = 0;
                rgba[dst + 3] = 0;
            } else {
                const out_a = std.math.clamp(a1 + a2 - a1 * a2, 0.0, 1.0);
                inline for (0..3) |ch| {
                    const c = (@as(f64, @floatFromInt(from_rgb[ch])) * a1 +
                        @as(f64, @floatFromInt(to_rgb[ch])) * a2) / sum;
                    rgba[dst + ch] = @intFromFloat(@round(std.math.clamp(c, 0.0, 255.0)));
                }
                rgba[dst + 3] = @intFromFloat(@round(out_a * 255.0));
            }
            dst += 4;
        }
    }
}

fn tintRgbaInto(
    rgba: []u8,
    alpha_surface: *const z2d.surface.ImageSurface(z2d.pixel.Alpha8),
    rgb: [3]u8,
    alpha_scale: f64,
) void {
    std.debug.assert(alpha_surface.width > 0);
    std.debug.assert(alpha_surface.height > 0);
    const width: usize = @intCast(alpha_surface.width);
    const height: usize = @intCast(alpha_surface.height);
    const pitch: usize = @intCast(alpha_surface.pitch);
    std.debug.assert(pitch >= width);
    std.debug.assert(alpha_surface.buf.len >= height * pitch);
    std.debug.assert(rgba.len == width * height * 4);

    var dst: usize = 0;
    for (0..height) |row| {
        const src = alpha_surface.buf[row * pitch ..][0..width];
        for (src) |alpha| {
            const scaled: u8 = if (alpha == 0)
                0
            else
                @intFromFloat(@round(std.math.clamp(@as(f64, @floatFromInt(alpha)) * alpha_scale, 0.0, 255.0)));
            rgba[dst + 0] = if (scaled == 0) 0 else rgb[0];
            rgba[dst + 1] = if (scaled == 0) 0 else rgb[1];
            rgba[dst + 2] = if (scaled == 0) 0 else rgb[2];
            rgba[dst + 3] = scaled;
            dst += 4;
        }
    }
}

const CollapsedSize = struct {
    width: u16,
    height: u16,
};

fn collapsedDimensions(alpha_surface: *const z2d.surface.ImageSurface(z2d.pixel.Alpha8)) CollapsedSize {
    std.debug.assert(alpha_surface.width > 0);
    std.debug.assert(alpha_surface.height > 0);
    const width: usize = @intCast(alpha_surface.width);
    const height: usize = @intCast(alpha_surface.height);
    const pitch: usize = @intCast(alpha_surface.pitch);
    std.debug.assert(pitch >= width);
    std.debug.assert(alpha_surface.buf.len >= height * pitch);

    var cols_uniform = width > 1;
    var rows_uniform = height > 1;
    const first_row = alpha_surface.buf[0..width];
    for (0..height) |row| {
        const line = alpha_surface.buf[row * pitch ..][0..width];
        if (cols_uniform) {
            const first = line[0];
            for (line[1..]) |a| {
                if (a != first) {
                    cols_uniform = false;
                    break;
                }
            }
        }
        if (rows_uniform and row > 0 and !std.mem.eql(u8, line, first_row)) {
            rows_uniform = false;
        }
        if (!cols_uniform and !rows_uniform) break;
    }
    return .{
        .width = if (cols_uniform) 1 else @intCast(width),
        .height = if (rows_uniform) 1 else @intCast(height),
    };
}

fn tintRgbaRect(
    gpa: Allocator,
    alpha_surface: *const z2d.surface.ImageSurface(z2d.pixel.Alpha8),
    rgb: [3]u8,
    out_w: u16,
    out_h: u16,
) Allocator.Error![]u8 {
    std.debug.assert(out_w > 0);
    std.debug.assert(out_w <= alpha_surface.width);
    std.debug.assert(out_h > 0);
    std.debug.assert(out_h <= alpha_surface.height);
    const width: usize = out_w;
    const height: usize = out_h;
    const pitch: usize = @intCast(alpha_surface.pitch);
    const rgba = try gpa.alloc(u8, width * height * 4);
    var dst: usize = 0;
    for (0..height) |row| {
        const src = alpha_surface.buf[row * pitch ..][0..width];
        for (src) |alpha| {
            rgba[dst + 0] = if (alpha == 0) 0 else rgb[0];
            rgba[dst + 1] = if (alpha == 0) 0 else rgb[1];
            rgba[dst + 2] = if (alpha == 0) 0 else rgb[2];
            rgba[dst + 3] = alpha;
            dst += 4;
        }
    }
    return rgba;
}

fn renderToSurface(
    gpa: Allocator,
    surface: *z2d.Surface,
    source: []const u8,
    hi_w: u16,
    hi_h: u16,
    fit: Fit,
) Allocator.Error!bool {
    if (source[0] != '<') {
        const tf: Transform = .init(.{}, hi_w, hi_h, fit);
        var path: z2d.Path = .{};
        defer path.deinit(gpa);
        if (!try parsePathData(gpa, &path, source, tf)) return false;
        return paintPath(gpa, surface, &path, PaintStyle.bare_path, tf.scale);
    }

    var parser: XmlParser = .{ .src = source };
    var style_stack: [max_group_depth]PaintStyle = undefined;
    var depth: usize = 0;
    var tf: Transform = .init(.{}, hi_w, hi_h, fit);
    var saw_svg = false;
    var elements: usize = 0;
    var painted = false;

    while (parser.nextTag()) |tag| {
        if (tag.is_closing) {
            if (std.mem.eql(u8, tag.name, "g") or std.mem.eql(u8, tag.name, "svg")) {
                if (depth > 0) depth -= 1;
            }
            continue;
        }
        if (std.mem.eql(u8, tag.name, "svg")) {
            saw_svg = true;
            const vb = parseSvgViewBox(tag.attrs) orelse return false;
            tf = .init(vb, hi_w, hi_h, fit);
            var root: PaintStyle = .{};
            applyStyleAttrs(&root, tag.attrs);
            style_stack[0] = root;
            depth = 1;
            continue;
        }
        if (!saw_svg) return false;
        const parent_style = if (depth > 0) style_stack[depth - 1] else PaintStyle{};
        if (std.mem.eql(u8, tag.name, "g")) {
            if (!tag.self_closing) {
                if (depth >= max_group_depth) return false;
                var next = parent_style;
                applyStyleAttrs(&next, tag.attrs);
                style_stack[depth] = next;
                depth += 1;
            }
            continue;
        }
        elements += 1;
        if (elements > max_elements) return false;

        var elem_style = parent_style;
        applyStyleAttrs(&elem_style, tag.attrs);
        var path: z2d.Path = .{};
        defer path.deinit(gpa);
        const ok = try buildShapePath(gpa, &path, tag.name, tag.attrs, tf);
        if (ok) {
            if (try paintPath(gpa, surface, &path, elem_style, tf.scale)) painted = true;
        }
    }
    return saw_svg and painted;
}

fn alphaByte(opacity: f64) u8 {
    return @intFromFloat(@round(std.math.clamp(opacity, 0.0, 1.0) * 255.0));
}

fn paintPath(
    gpa: Allocator,
    surface: *z2d.Surface,
    path: *const z2d.Path,
    style: PaintStyle,
    scale: f64,
) Allocator.Error!bool {
    if (path.nodes.items.len == 0) return false;
    var did = false;
    const fill_alpha = alphaByte(style.opacity * style.fill_opacity);
    if (style.fill and fill_alpha > 0) {
        const fill_nodes = try closedNodesForFill(gpa, path);
        defer if (fill_nodes.ptr != path.nodes.items.ptr) gpa.free(fill_nodes);
        const solid: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = fill_alpha } } } };
        z2d.painter.fill(gpa, surface, &solid, fill_nodes, .{
            .fill_rule = style.fill_rule,
            .anti_aliasing_mode = .supersample_4x,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        did = true;
    }
    const stroke_alpha = alphaByte(style.opacity * style.stroke_opacity);
    if (style.stroke and style.stroke_width > 0 and stroke_alpha > 0) {
        const widest: f64 = @floatFromInt(8 * @max(surface.getWidth(), surface.getHeight(), 1));
        const solid: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = stroke_alpha } } } };
        z2d.painter.stroke(gpa, surface, &solid, path.nodes.items, .{
            .line_width = std.math.clamp(style.stroke_width * scale, 1.2, widest),
            .line_cap_mode = style.line_cap,
            .line_join_mode = style.line_join,
            .anti_aliasing_mode = .supersample_4x,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        did = true;
    }
    return did;
}

const PathNode = std.meta.Elem(@FieldType(@FieldType(z2d.Path, "nodes"), "items"));

fn closedNodesForFill(
    gpa: Allocator,
    path: *const z2d.Path,
) Allocator.Error![]const PathNode {
    const nodes = path.nodes.items;
    if (path.isClosed()) return nodes;
    var out: std.ArrayList(PathNode) = try .initCapacity(gpa, nodes.len + 4);
    var start: ?@FieldType(@FieldType(PathNode, "move_to"), "point") = null;
    var closed = true;
    var has_draw = false;
    for (nodes) |node| {
        switch (node) {
            .move_to => |m| {
                if (!closed and has_draw) {
                    try out.append(gpa, .{ .close_path = .{} });
                    if (start) |pt| try out.append(gpa, .{ .move_to = .{ .point = pt } });
                }
                try out.append(gpa, node);
                start = m.point;
                closed = true;
                has_draw = false;
            },
            .close_path => {
                if (has_draw) try out.append(gpa, node);
                closed = true;
                has_draw = false;
            },
            else => {
                try out.append(gpa, node);
                closed = false;
                has_draw = true;
            },
        }
    }
    if (!closed and has_draw) {
        try out.append(gpa, .{ .close_path = .{} });
        if (start) |pt| try out.append(gpa, .{ .move_to = .{ .point = pt } });
    }
    return out.toOwnedSlice(gpa);
}

fn parseSvgViewBox(attrs: []const u8) ?ViewBox {
    if (findAttr(attrs, "viewBox")) |raw| {
        var nums: NumScanner = .{ .src = raw };
        const min_x = nums.next() orelse return null;
        const min_y = nums.next() orelse return null;
        const w = nums.next() orelse return null;
        const h = nums.next() orelse return null;
        if (w <= 0 or h <= 0) return null;
        return .{ .min_x = min_x, .min_y = min_y, .width = w, .height = h };
    }
    const w = parseLengthAttr(attrs, "width") orelse default_viewbox;
    const h = parseLengthAttr(attrs, "height") orelse default_viewbox;
    if (w <= 0 or h <= 0) return null;
    return .{ .width = w, .height = h };
}

fn applyStyleAttrs(style: *PaintStyle, attrs: []const u8) void {
    if (findAttr(attrs, "fill")) |val| {
        style.fill = !std.ascii.eqlIgnoreCase(std.mem.trim(u8, val, " \t\r\n"), "none");
    }
    if (findAttr(attrs, "fill-rule")) |val| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, val, " \t\r\n"), "evenodd")) {
            style.fill_rule = .even_odd;
        } else if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, val, " \t\r\n"), "nonzero")) {
            style.fill_rule = .non_zero;
        }
    }
    if (findAttr(attrs, "stroke")) |val| {
        style.stroke = !std.ascii.eqlIgnoreCase(std.mem.trim(u8, val, " \t\r\n"), "none");
    }
    if (parseLengthAttr(attrs, "stroke-width")) |w| {
        if (w >= 0) style.stroke_width = w;
    }
    if (findAttr(attrs, "stroke-linecap")) |val| {
        const t = std.mem.trim(u8, val, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(t, "round")) {
            style.line_cap = .round;
        } else if (std.ascii.eqlIgnoreCase(t, "square")) {
            style.line_cap = .square;
        } else if (std.ascii.eqlIgnoreCase(t, "butt")) {
            style.line_cap = .butt;
        }
    }
    if (findAttr(attrs, "stroke-linejoin")) |val| {
        const t = std.mem.trim(u8, val, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(t, "round")) {
            style.line_join = .round;
        } else if (std.ascii.eqlIgnoreCase(t, "bevel")) {
            style.line_join = .bevel;
        } else if (std.ascii.eqlIgnoreCase(t, "miter")) {
            style.line_join = .miter;
        }
    }
    if (parseLengthAttr(attrs, "opacity")) |v| {
        style.opacity *= std.math.clamp(v, 0.0, 1.0);
    }
    if (parseLengthAttr(attrs, "fill-opacity")) |v| {
        style.fill_opacity = std.math.clamp(v, 0.0, 1.0);
    }
    if (parseLengthAttr(attrs, "stroke-opacity")) |v| {
        style.stroke_opacity = std.math.clamp(v, 0.0, 1.0);
    }
}

fn buildShapePath(
    gpa: Allocator,
    path: *z2d.Path,
    name: []const u8,
    attrs: []const u8,
    tf: Transform,
) Allocator.Error!bool {
    if (std.mem.eql(u8, name, "path")) {
        const d = findAttr(attrs, "d") orelse return false;
        return parsePathData(gpa, path, d, tf);
    }
    if (std.mem.eql(u8, name, "rect")) return buildRect(gpa, path, attrs, tf);
    if (std.mem.eql(u8, name, "circle")) return buildCircle(gpa, path, attrs, tf);
    if (std.mem.eql(u8, name, "ellipse")) return buildEllipse(gpa, path, attrs, tf);
    if (std.mem.eql(u8, name, "line")) return buildLine(gpa, path, attrs, tf);
    if (std.mem.eql(u8, name, "polyline")) return buildPoly(gpa, path, attrs, tf, false);
    if (std.mem.eql(u8, name, "polygon")) return buildPoly(gpa, path, attrs, tf, true);
    return false;
}

fn addCurve(
    gpa: Allocator,
    path: *z2d.Path,
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
    x3: f64,
    y3: f64,
) Allocator.Error!bool {
    path.curveTo(gpa, x1, y1, x2, y2, x3, y3) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoCurrentPoint, error.InvalidMatrix => return false,
    };
    return true;
}

fn buildRect(gpa: Allocator, path: *z2d.Path, attrs: []const u8, tf: Transform) Allocator.Error!bool {
    const x0 = parseLengthAttr(attrs, "x") orelse 0;
    const y0 = parseLengthAttr(attrs, "y") orelse 0;
    const w = parseLengthAttr(attrs, "width") orelse return false;
    const h = parseLengthAttr(attrs, "height") orelse return false;
    if (w <= 0 or h <= 0) return false;
    const rx_opt = parseLengthAttr(attrs, "rx");
    const ry_opt = parseLengthAttr(attrs, "ry");
    var rx = rx_opt orelse (ry_opt orelse 0);
    var ry = ry_opt orelse (rx_opt orelse 0);
    rx = @min(@max(rx, 0), w * 0.5);
    ry = @min(@max(ry, 0), h * 0.5);

    if (rx == 0 or ry == 0) {
        try path.moveTo(gpa, tf.x(x0), tf.y(y0));
        try path.lineTo(gpa, tf.x(x0 + w), tf.y(y0));
        try path.lineTo(gpa, tf.x(x0 + w), tf.y(y0 + h));
        try path.lineTo(gpa, tf.x(x0), tf.y(y0 + h));
        try path.close(gpa);
        return true;
    }
    const kx = rx * bezier_kappa;
    const ky = ry * bezier_kappa;
    const x1 = x0 + w;
    const y1 = y0 + h;
    try path.moveTo(gpa, tf.x(x0 + rx), tf.y(y0));
    try path.lineTo(gpa, tf.x(x1 - rx), tf.y(y0));
    if (!try addCurve(gpa, path, tf.x(x1 - rx + kx), tf.y(y0), tf.x(x1), tf.y(y0 + ry - ky), tf.x(x1), tf.y(y0 + ry))) {
        return false;
    }
    try path.lineTo(gpa, tf.x(x1), tf.y(y1 - ry));
    if (!try addCurve(gpa, path, tf.x(x1), tf.y(y1 - ry + ky), tf.x(x1 - rx + kx), tf.y(y1), tf.x(x1 - rx), tf.y(y1))) {
        return false;
    }
    try path.lineTo(gpa, tf.x(x0 + rx), tf.y(y1));
    if (!try addCurve(gpa, path, tf.x(x0 + rx - kx), tf.y(y1), tf.x(x0), tf.y(y1 - ry + ky), tf.x(x0), tf.y(y1 - ry))) {
        return false;
    }
    try path.lineTo(gpa, tf.x(x0), tf.y(y0 + ry));
    if (!try addCurve(gpa, path, tf.x(x0), tf.y(y0 + ry - ky), tf.x(x0 + rx - kx), tf.y(y0), tf.x(x0 + rx), tf.y(y0))) {
        return false;
    }
    try path.close(gpa);
    return true;
}

fn buildCircle(gpa: Allocator, path: *z2d.Path, attrs: []const u8, tf: Transform) Allocator.Error!bool {
    const cx = parseLengthAttr(attrs, "cx") orelse 0;
    const cy = parseLengthAttr(attrs, "cy") orelse 0;
    const r = parseLengthAttr(attrs, "r") orelse return false;
    if (r <= 0) return false;
    return addEllipse(gpa, path, cx, cy, r, r, tf);
}

fn buildEllipse(gpa: Allocator, path: *z2d.Path, attrs: []const u8, tf: Transform) Allocator.Error!bool {
    const cx = parseLengthAttr(attrs, "cx") orelse 0;
    const cy = parseLengthAttr(attrs, "cy") orelse 0;
    const rx = parseLengthAttr(attrs, "rx") orelse return false;
    const ry = parseLengthAttr(attrs, "ry") orelse return false;
    if (rx <= 0 or ry <= 0) return false;
    return addEllipse(gpa, path, cx, cy, rx, ry, tf);
}

fn addEllipse(
    gpa: Allocator,
    path: *z2d.Path,
    cx: f64,
    cy: f64,
    rx: f64,
    ry: f64,
    tf: Transform,
) Allocator.Error!bool {
    const kx = rx * bezier_kappa;
    const ky = ry * bezier_kappa;
    try path.moveTo(gpa, tf.x(cx), tf.y(cy - ry));
    if (!try addCurve(gpa, path, tf.x(cx + kx), tf.y(cy - ry), tf.x(cx + rx), tf.y(cy - ky), tf.x(cx + rx), tf.y(cy))) {
        return false;
    }
    if (!try addCurve(gpa, path, tf.x(cx + rx), tf.y(cy + ky), tf.x(cx + kx), tf.y(cy + ry), tf.x(cx), tf.y(cy + ry))) {
        return false;
    }
    if (!try addCurve(gpa, path, tf.x(cx - kx), tf.y(cy + ry), tf.x(cx - rx), tf.y(cy + ky), tf.x(cx - rx), tf.y(cy))) {
        return false;
    }
    if (!try addCurve(gpa, path, tf.x(cx - rx), tf.y(cy - ky), tf.x(cx - kx), tf.y(cy - ry), tf.x(cx), tf.y(cy - ry))) {
        return false;
    }
    try path.close(gpa);
    return true;
}

fn buildLine(gpa: Allocator, path: *z2d.Path, attrs: []const u8, tf: Transform) Allocator.Error!bool {
    const x1 = parseLengthAttr(attrs, "x1") orelse 0;
    const y1 = parseLengthAttr(attrs, "y1") orelse 0;
    const x2 = parseLengthAttr(attrs, "x2") orelse 0;
    const y2 = parseLengthAttr(attrs, "y2") orelse 0;
    try path.moveTo(gpa, tf.x(x1), tf.y(y1));
    try path.lineTo(gpa, tf.x(x2), tf.y(y2));
    return true;
}

fn buildPoly(
    gpa: Allocator,
    path: *z2d.Path,
    attrs: []const u8,
    tf: Transform,
    closed: bool,
) Allocator.Error!bool {
    const raw = findAttr(attrs, "points") orelse return false;
    var nums: NumScanner = .{ .src = raw };
    const x0 = nums.next() orelse return false;
    const y0 = nums.next() orelse return false;
    try path.moveTo(gpa, tf.x(x0), tf.y(y0));
    var count: usize = 1;
    while (nums.next()) |px| {
        const py = nums.next() orelse return false;
        count += 1;
        if (count > max_commands) return false;
        try path.lineTo(gpa, tf.x(px), tf.y(py));
    }
    if (closed) try path.close(gpa);
    return true;
}

const PathState = struct {
    cx: f64 = 0,
    cy: f64 = 0,
    sx: f64 = 0,
    sy: f64 = 0,
    c2x: f64 = 0,
    c2y: f64 = 0,
    qx: f64 = 0,
    qy: f64 = 0,
    prev_cmd: u8 = 0,
};

fn parsePathData(gpa: Allocator, path: *z2d.Path, d: []const u8, tf: Transform) Allocator.Error!bool {
    var nums: NumScanner = .{ .src = d };
    var st: PathState = .{};
    var cmd: u8 = 0;
    var commands: usize = 0;

    while (true) {
        nums.skipSep();
        if (nums.eof()) break;
        const ch = nums.src[nums.pos];
        if (std.ascii.isAlphabetic(ch)) {
            cmd = ch;
            nums.pos += 1;
        } else if (cmd == 0) {
            return false;
        }
        commands += 1;
        if (commands > max_commands) return false;
        if (!try stepPathCommand(gpa, path, &nums, &st, &cmd, tf)) return false;
    }
    return commands > 0;
}

fn stepPathCommand(
    gpa: Allocator,
    path: *z2d.Path,
    nums: *NumScanner,
    st: *PathState,
    cmd: *u8,
    tf: Transform,
) Allocator.Error!bool {
    const rel = std.ascii.isLower(cmd.*);
    switch (std.ascii.toUpper(cmd.*)) {
        'M' => {
            const dx = nums.next() orelse return false;
            const dy = nums.next() orelse return false;
            const nx = if (rel) st.cx + dx else dx;
            const ny = if (rel) st.cy + dy else dy;
            try path.moveTo(gpa, tf.x(nx), tf.y(ny));
            st.cx = nx;
            st.cy = ny;
            st.sx = nx;
            st.sy = ny;
            st.prev_cmd = cmd.*;
            cmd.* = if (rel) 'l' else 'L';
            return true;
        },
        'L' => {
            const dx = nums.next() orelse return false;
            const dy = nums.next() orelse return false;
            const nx = if (rel) st.cx + dx else dx;
            const ny = if (rel) st.cy + dy else dy;
            try path.lineTo(gpa, tf.x(nx), tf.y(ny));
            st.cx = nx;
            st.cy = ny;
            st.prev_cmd = cmd.*;
            return true;
        },
        'H' => {
            const dx = nums.next() orelse return false;
            const nx = if (rel) st.cx + dx else dx;
            try path.lineTo(gpa, tf.x(nx), tf.y(st.cy));
            st.cx = nx;
            st.prev_cmd = cmd.*;
            return true;
        },
        'V' => {
            const dy = nums.next() orelse return false;
            const ny = if (rel) st.cy + dy else dy;
            try path.lineTo(gpa, tf.x(st.cx), tf.y(ny));
            st.cy = ny;
            st.prev_cmd = cmd.*;
            return true;
        },
        'C', 'S' => return stepCubic(gpa, path, nums, st, cmd.*, rel, tf),
        'Q', 'T' => return stepQuad(gpa, path, nums, st, cmd.*, rel, tf),
        'A' => return stepArc(gpa, path, nums, st, cmd.*, rel, tf),
        'Z' => {
            try path.close(gpa);
            st.cx = st.sx;
            st.cy = st.sy;
            st.prev_cmd = cmd.*;
            cmd.* = 0;
            return true;
        },
        else => return false,
    }
}

fn stepCubic(
    gpa: Allocator,
    path: *z2d.Path,
    nums: *NumScanner,
    st: *PathState,
    cmd: u8,
    rel: bool,
    tf: Transform,
) Allocator.Error!bool {
    const smooth = std.ascii.toUpper(cmd) == 'S';
    const x1, const y1 = if (smooth) blk: {
        const prev = std.ascii.toUpper(st.prev_cmd);
        if (prev == 'C' or prev == 'S') {
            break :blk .{ 2.0 * st.cx - st.c2x, 2.0 * st.cy - st.c2y };
        }
        break :blk .{ st.cx, st.cy };
    } else blk: {
        const a = nums.next() orelse return false;
        const b = nums.next() orelse return false;
        break :blk .{ if (rel) st.cx + a else a, if (rel) st.cy + b else b };
    };
    const rx2 = nums.next() orelse return false;
    const ry2 = nums.next() orelse return false;
    const rx = nums.next() orelse return false;
    const ry = nums.next() orelse return false;
    const x2 = if (rel) st.cx + rx2 else rx2;
    const y2 = if (rel) st.cy + ry2 else ry2;
    const nx = if (rel) st.cx + rx else rx;
    const ny = if (rel) st.cy + ry else ry;
    if (!try addCurve(gpa, path, tf.x(x1), tf.y(y1), tf.x(x2), tf.y(y2), tf.x(nx), tf.y(ny))) return false;
    st.c2x = x2;
    st.c2y = y2;
    st.cx = nx;
    st.cy = ny;
    st.prev_cmd = cmd;
    return true;
}

fn stepQuad(
    gpa: Allocator,
    path: *z2d.Path,
    nums: *NumScanner,
    st: *PathState,
    cmd: u8,
    rel: bool,
    tf: Transform,
) Allocator.Error!bool {
    const smooth = std.ascii.toUpper(cmd) == 'T';
    const qx, const qy = if (smooth) blk: {
        const prev = std.ascii.toUpper(st.prev_cmd);
        if (prev == 'Q' or prev == 'T') {
            break :blk .{ 2.0 * st.cx - st.qx, 2.0 * st.cy - st.qy };
        }
        break :blk .{ st.cx, st.cy };
    } else blk: {
        const a = nums.next() orelse return false;
        const b = nums.next() orelse return false;
        break :blk .{ if (rel) st.cx + a else a, if (rel) st.cy + b else b };
    };
    const rx = nums.next() orelse return false;
    const ry = nums.next() orelse return false;
    const nx = if (rel) st.cx + rx else rx;
    const ny = if (rel) st.cy + ry else ry;
    const c1x = st.cx + (2.0 / 3.0) * (qx - st.cx);
    const c1y = st.cy + (2.0 / 3.0) * (qy - st.cy);
    const c2x = nx + (2.0 / 3.0) * (qx - nx);
    const c2y = ny + (2.0 / 3.0) * (qy - ny);
    if (!try addCurve(gpa, path, tf.x(c1x), tf.y(c1y), tf.x(c2x), tf.y(c2y), tf.x(nx), tf.y(ny))) return false;
    st.qx = qx;
    st.qy = qy;
    st.cx = nx;
    st.cy = ny;
    st.prev_cmd = cmd;
    return true;
}

fn stepArc(
    gpa: Allocator,
    path: *z2d.Path,
    nums: *NumScanner,
    st: *PathState,
    cmd: u8,
    rel: bool,
    tf: Transform,
) Allocator.Error!bool {
    const raw_rx = nums.next() orelse return false;
    const raw_ry = nums.next() orelse return false;
    const rot_deg = nums.next() orelse return false;
    const large_arc = nums.nextFlag() orelse return false;
    const sweep = nums.nextFlag() orelse return false;
    const dx = nums.next() orelse return false;
    const dy = nums.next() orelse return false;
    const nx = if (rel) st.cx + dx else dx;
    const ny = if (rel) st.cy + dy else dy;

    if (!try addSvgArc(gpa, path, st.cx, st.cy, raw_rx, raw_ry, rot_deg, large_arc, sweep, nx, ny, tf)) return false;
    st.cx = nx;
    st.cy = ny;
    st.prev_cmd = cmd;
    return true;
}

fn addSvgArc(
    gpa: Allocator,
    path: *z2d.Path,
    x1: f64,
    y1: f64,
    raw_rx: f64,
    raw_ry: f64,
    rot_deg: f64,
    large_arc: bool,
    sweep: bool,
    x2: f64,
    y2: f64,
    tf: Transform,
) Allocator.Error!bool {
    if (x1 == x2 and y1 == y2) return true;
    var rx = @abs(raw_rx);
    var ry = @abs(raw_ry);
    if (rx < 1e-9 or ry < 1e-9) {
        try path.lineTo(gpa, tf.x(x2), tf.y(y2));
        return true;
    }

    const phi = rot_deg * std.math.pi / 180.0;
    const cos_p = @cos(phi);
    const sin_p = @sin(phi);
    const mx = (x1 - x2) * 0.5;
    const my = (y1 - y2) * 0.5;
    const x1p = cos_p * mx + sin_p * my;
    const y1p = -sin_p * mx + cos_p * my;

    const lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
    if (lam > 1.0) {
        const root = @sqrt(lam);
        rx *= root;
        ry *= root;
    }

    const rx2 = rx * rx;
    const ry2 = ry * ry;
    const x1p2 = x1p * x1p;
    const y1p2 = y1p * y1p;
    const num = @max(0.0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2);
    const den = rx2 * y1p2 + ry2 * x1p2;
    const sign: f64 = if (large_arc == sweep) -1.0 else 1.0;
    const coef = if (den > 1e-12) sign * @sqrt(num / den) else 0.0;
    const cxp = coef * (rx * y1p / ry);
    const cyp = coef * (-ry * x1p / rx);
    const cx = cos_p * cxp - sin_p * cyp + (x1 + x2) * 0.5;
    const cy = sin_p * cxp + cos_p * cyp + (y1 + y2) * 0.5;

    const ux = (x1p - cxp) / rx;
    const uy = (y1p - cyp) / ry;
    const vx = (-x1p - cxp) / rx;
    const vy = (-y1p - cyp) / ry;
    const theta1 = vecAngle(1.0, 0.0, ux, uy);
    var dtheta = vecAngle(ux, uy, vx, vy);
    if (!sweep and dtheta > 0) dtheta -= 2.0 * std.math.pi;
    if (sweep and dtheta < 0) dtheta += 2.0 * std.math.pi;

    const segs: usize = @max(1, @as(usize, @intFromFloat(@ceil(@abs(dtheta) / (std.math.pi * 0.5)))));
    const step = dtheta / @as(f64, @floatFromInt(segs));
    const alpha = (4.0 / 3.0) * @tan(step * 0.25);

    for (0..segs) |i| {
        const a0 = theta1 + step * @as(f64, @floatFromInt(i));
        const a1 = a0 + step;
        const p0x = @cos(a0);
        const p0y = @sin(a0);
        const p1x = @cos(a1);
        const p1y = @sin(a1);
        const c1 = mapArcPoint(p0x - alpha * p0y, p0y + alpha * p0x, rx, ry, cos_p, sin_p, cx, cy);
        const c2 = mapArcPoint(p1x + alpha * p1y, p1y - alpha * p1x, rx, ry, cos_p, sin_p, cx, cy);
        const pe = mapArcPoint(p1x, p1y, rx, ry, cos_p, sin_p, cx, cy);
        if (!try addCurve(gpa, path, tf.x(c1[0]), tf.y(c1[1]), tf.x(c2[0]), tf.y(c2[1]), tf.x(pe[0]), tf.y(pe[1]))) {
            return false;
        }
    }
    return true;
}

fn mapArcPoint(px: f64, py: f64, rx: f64, ry: f64, cos_p: f64, sin_p: f64, cx: f64, cy: f64) [2]f64 {
    const sx = rx * px;
    const sy = ry * py;
    return .{ cos_p * sx - sin_p * sy + cx, sin_p * sx + cos_p * sy + cy };
}

fn vecAngle(ux: f64, uy: f64, vx: f64, vy: f64) f64 {
    const dot = ux * vx + uy * vy;
    const mag = @sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy));
    const ratio = if (mag > 1e-12) std.math.clamp(dot / mag, -1.0, 1.0) else 1.0;
    const ang = std.math.acos(ratio);
    return if (ux * vy - uy * vx < 0) -ang else ang;
}

const XmlTag = struct {
    name: []const u8,
    attrs: []const u8,
    is_closing: bool,
    self_closing: bool,
};

const XmlParser = struct {
    src: []const u8,
    pos: usize = 0,

    fn nextTag(self: *XmlParser) ?XmlTag {
        while (self.pos < self.src.len) {
            const lt = std.mem.findScalarPos(u8, self.src, self.pos, '<') orelse return null;
            self.pos = lt + 1;
            if (self.pos >= self.src.len) return null;
            if (self.src[self.pos] == '!' or self.src[self.pos] == '?') {
                if (std.mem.startsWith(u8, self.src[self.pos..], "!--")) {
                    const end = std.mem.findPos(u8, self.src, self.pos + 3, "-->") orelse return null;
                    self.pos = end + 3;
                } else {
                    const gt = std.mem.findScalarPos(u8, self.src, self.pos, '>') orelse return null;
                    self.pos = gt + 1;
                }
                continue;
            }
            const gt = findTagEnd(self.src, self.pos) orelse return null;
            const inner = std.mem.trim(u8, self.src[self.pos..gt], " \t\r\n");
            self.pos = gt + 1;
            if (inner.len == 0) continue;

            var body = inner;
            var is_closing = false;
            var self_closing = false;
            if (body[0] == '/') {
                is_closing = true;
                body = std.mem.trimStart(u8, body[1..], " \t\r\n");
            } else if (body[body.len - 1] == '/') {
                self_closing = true;
                body = std.mem.trimEnd(u8, body[0 .. body.len - 1], " \t\r\n");
            }
            var split: usize = 0;
            while (split < body.len and !isSpace(body[split])) : (split += 1) {}
            if (split == 0) continue;
            return .{
                .name = body[0..split],
                .attrs = std.mem.trimStart(u8, body[split..], " \t\r\n"),
                .is_closing = is_closing,
                .self_closing = self_closing,
            };
        }
        return null;
    }
};

fn findTagEnd(src: []const u8, start: usize) ?usize {
    var quote: u8 = 0;
    var i = start;
    while (i < src.len) : (i += 1) {
        const ch = src[i];
        if (quote != 0) {
            if (ch == quote) quote = 0;
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '>') {
            return i;
        }
    }
    return null;
}

fn findAttr(attrs: []const u8, wanted: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and isSpace(attrs[i])) : (i += 1) {}
        const name_start = i;
        while (i < attrs.len and !isSpace(attrs[i]) and attrs[i] != '=') : (i += 1) {}
        const attr_name = attrs[name_start..i];
        while (i < attrs.len and isSpace(attrs[i])) : (i += 1) {}
        if (i >= attrs.len or attrs[i] != '=') break;
        i += 1;
        while (i < attrs.len and isSpace(attrs[i])) : (i += 1) {}
        if (i >= attrs.len) break;
        const q = attrs[i];
        if (q != '"' and q != '\'') break;
        i += 1;
        const val_start = i;
        while (i < attrs.len and attrs[i] != q) : (i += 1) {}
        if (i >= attrs.len) break;
        const val = attrs[val_start..i];
        i += 1;
        if (std.mem.eql(u8, attr_name, wanted)) return val;
    }
    return null;
}

fn parseLengthAttr(attrs: []const u8, wanted: []const u8) ?f64 {
    const raw = findAttr(attrs, wanted) orelse return null;
    var nums: NumScanner = .{ .src = raw };
    return nums.next();
}

const NumScanner = struct {
    src: []const u8,
    pos: usize = 0,

    fn eof(self: *const NumScanner) bool {
        return self.pos >= self.src.len;
    }

    fn skipSep(self: *NumScanner) void {
        while (self.pos < self.src.len) : (self.pos += 1) {
            const ch = self.src[self.pos];
            if (!isSpace(ch) and ch != ',') break;
        }
    }

    fn nextFlag(self: *NumScanner) ?bool {
        self.skipSep();
        if (self.pos >= self.src.len) return null;
        const ch = self.src[self.pos];
        if (ch == '0' or ch == '1') {
            self.pos += 1;
            return ch == '1';
        }
        return null;
    }

    fn next(self: *NumScanner) ?f64 {
        self.skipSep();
        const start = self.pos;
        if (self.pos >= self.src.len) return null;
        if (self.src[self.pos] == '+' or self.src[self.pos] == '-') self.pos += 1;
        var has_digit = false;
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {
            has_digit = true;
        }
        if (self.pos < self.src.len and self.src[self.pos] == '.') {
            self.pos += 1;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {
                has_digit = true;
            }
        }
        if (!has_digit) {
            self.pos = start;
            return null;
        }
        if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
            const exp_start = self.pos;
            self.pos += 1;
            if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) {
                self.pos += 1;
            }
            var exp_digits = false;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {
                exp_digits = true;
            }
            if (!exp_digits) self.pos = exp_start;
        }
        const value = std.fmt.parseFloat(f64, self.src[start..self.pos]) catch return null;
        return if (std.math.isFinite(value)) value else null;
    }
};

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

const testing = std.testing;

fn countCoverage(rgba: []const u8) usize {
    var covered: usize = 0;
    var i: usize = 0;
    while (i + 3 < rgba.len) : (i += 4) {
        if (rgba[i + 3] > 0) covered += 1;
    }
    return covered;
}

test "rasterizeRgba renders bare path d strings and full svg markup" {
    const bare = (try rasterizeRgba(testing.allocator, "M4 17l6-6-6-6M12 19h8", .{ 0x80, 0xc0, 0xff }, 20, 20)).?;
    defer testing.allocator.free(bare.pixels);
    try testing.expectEqual(@as(u16, 20), bare.width);
    try testing.expectEqual(@as(u16, 20), bare.height);
    try testing.expect(countCoverage(bare.pixels) > 20);

    const svg_doc =
        \\<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"
        \\     stroke-linecap="round" stroke-linejoin="round">
        \\  <rect x="3" y="3" width="18" height="18" rx="3"/>
        \\  <circle cx="12" cy="12" r="4"/>
        \\  <line x1="4" y1="20" x2="20" y2="4"/>
        \\</svg>
    ;
    const full = (try rasterizeRgba(testing.allocator, svg_doc, .{ 0xff, 0xaa, 0x33 }, 20, 20)).?;
    defer testing.allocator.free(full.pixels);
    try testing.expect(countCoverage(full.pixels) > 50);
}

test "rasterizeRgba supports arcs, curves, polygons, and fill" {
    const arc_svg =
        \\<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
        \\  <path d="M12 2a10 10 0 1 0 10 10A10 10 0 0 0 12 2Z"/>
        \\  <polygon points="12,6 16,14 8,14" fill="currentColor" stroke="none"/>
        \\</svg>
    ;
    const out = (try rasterizeRgba(testing.allocator, arc_svg, .{ 0x22, 0xee, 0x88 }, 24, 24)).?;
    defer testing.allocator.free(out.pixels);
    try testing.expect(countCoverage(out.pixels) > 80);
}

test "rasterizeRgba packs tight RGBA rows when width is not a multiple of 4" {
    const cases = [_]struct { w: u16, h: u16 }{
        .{ .w = 19, .h = 36 },
        .{ .w = 38, .h = 36 },
        .{ .w = 37, .h = 21 },
    };
    for (cases) |c| {
        const out = (try rasterizeRgba(
            testing.allocator,
            "M4 17l6-6-6-6M12 19h8",
            .{ 0x80, 0xc0, 0xff },
            c.w,
            c.h,
        )).?;
        defer testing.allocator.free(out.pixels);
        try testing.expectEqual(@as(usize, c.w) * c.h * 4, out.pixels.len);
        try testing.expect(countCoverage(out.pixels) > 20);
    }
}

test "rasterizeFullBleedRgba collapses uniform strips to 1D while preserving 2D corners" {
    const horiz_svg =
        "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\">" ++
        "<path d=\"M0 12H12\"/></svg>";
    const horiz = (try rasterizeFullBleedRgba(testing.allocator, horiz_svg, .{ 0x80, 0x90, 0xa0 }, 19, 36)).?;
    defer testing.allocator.free(horiz.pixels);
    try testing.expectEqual(@as(u16, 1), horiz.width);
    try testing.expectEqual(@as(u16, 36), horiz.height);
    try testing.expect(countCoverage(horiz.pixels) > 0);

    const vert_svg =
        "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\">" ++
        "<path d=\"M6 0V24\"/></svg>";
    const vert = (try rasterizeFullBleedRgba(testing.allocator, vert_svg, .{ 0x80, 0x90, 0xa0 }, 19, 36)).?;
    defer testing.allocator.free(vert.pixels);
    try testing.expectEqual(@as(u16, 19), vert.width);
    try testing.expectEqual(@as(u16, 1), vert.height);
    try testing.expect(countCoverage(vert.pixels) > 0);

    const solid = (try rasterizeFullBleedRgba(
        testing.allocator,
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\"><rect x=\"0\" y=\"0\" width=\"12\" height=\"24\"/></svg>",
        .{ 0x80, 0x90, 0xa0 },
        19,
        36,
    )).?;
    defer testing.allocator.free(solid.pixels);
    try testing.expectEqual(@as(u16, 1), solid.width);
    try testing.expectEqual(@as(u16, 1), solid.height);
    try testing.expectEqual(@as(usize, 4), solid.pixels.len);

    const corner_svg =
        "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\">" ++
        "<path d=\"M6 24V18A6 6 0 0 1 12 12\"/></svg>";
    const corner = (try rasterizeFullBleedRgba(testing.allocator, corner_svg, .{ 0x80, 0x90, 0xa0 }, 19, 36)).?;
    defer testing.allocator.free(corner.pixels);
    try testing.expectEqual(@as(u16, 19), corner.width);
    try testing.expectEqual(@as(u16, 36), corner.height);
}

test "rasterizeRgba rejects empty and malformed inputs" {
    for ([_][]const u8{ "", "   ", "<not-svg/>", "123 invalid" }) |bad| {
        try testing.expectEqual(
            @as(?Raster, null),
            try rasterizeRgba(testing.allocator, bad, .{ 1, 2, 3 }, 16, 16),
        );
    }
}

test "a stroke that is much wider than the icon covers it" {
    for ([_][]const u8{ "1e4", "1e300" }) |width| {
        const source = try testing.allocator.print(
            "<svg viewBox=\"0 0 24 24\"><path stroke=\"red\" stroke-width=\"{s}\" d=\"M-40 -40L60 60\"/></svg>",
            .{width},
        );
        defer testing.allocator.free(source);
        const raster = (try rasterizeRgba(testing.allocator, source, .{ 1, 2, 3 }, 16, 16)).?;
        defer testing.allocator.free(raster.pixels);
        try testing.expectEqual(16 * 16, countCoverage(raster.pixels));
    }
}

test "rasterizeRgba scales alpha with opacity, fill-opacity, and stroke-opacity" {
    const dim_svg =
        \\<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="4">
        \\  <circle cx="10" cy="10" r="6" stroke-opacity="0.25"/>
        \\</svg>
    ;
    const solid_svg =
        \\<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="4">
        \\  <circle cx="10" cy="10" r="6"/>
        \\</svg>
    ;
    const dim = (try rasterizeRgba(testing.allocator, dim_svg, .{ 0x88, 0xc0, 0xd0 }, 24, 24)).?;
    defer testing.allocator.free(dim.pixels);
    const solid = (try rasterizeRgba(testing.allocator, solid_svg, .{ 0x88, 0xc0, 0xd0 }, 24, 24)).?;
    defer testing.allocator.free(solid.pixels);

    const maxAlpha = struct {
        fn of(rgba: []const u8) u8 {
            var peak: u8 = 0;
            var i: usize = 3;
            while (i < rgba.len) : (i += 4) peak = @max(peak, rgba[i]);
            return peak;
        }
    }.of;

    const dim_peak = maxAlpha(dim.pixels);
    const solid_peak = maxAlpha(solid.pixels);
    try testing.expect(solid_peak >= 240);
    try testing.expect(dim_peak >= 40 and dim_peak <= 90);
}

test "rasterizeTransitionRgba blends two icons across transition weights" {
    const weights = [_][2]f64{
        .{ 1.0, 0.0 },
        .{ 0.5, 0.5 },
        .{ 0.0, 1.0 },
    };
    const series = (try rasterizeTransitionRgba(
        testing.allocator,
        "M4 4H20V20H4Z",
        .{ 0x40, 0x80, 0xc0 },
        "M4 12L10 18L20 6",
        .{ 0x20, 0xe0, 0x40 },
        20,
        20,
        &weights,
    )).?;
    defer {
        testing.allocator.free(series.first);
        for (series.extras) |frame| testing.allocator.free(frame);
        testing.allocator.free(series.extras);
    }
    try testing.expectEqual(@as(usize, 2), series.extras.len);
    try testing.expect(!std.mem.eql(u8, series.first, series.extras[0]));
    try testing.expect(!std.mem.eql(u8, series.extras[0], series.extras[1]));
    try testing.expect(countCoverage(series.first) > 20);
    try testing.expect(countCoverage(series.extras[1]) > 10);
}

test "rasterizeRgba fills open and multi-subpath SVG paths without trailing close" {
    const open_multi =
        "<svg viewBox=\"0 0 24 24\" fill=\"currentColor\" stroke=\"none\">" ++
        "<path d=\"M3 16c0-4 3-7 7-7 3 0 6 2 7 5l-1 2z" ++
        "m16-4c-1 0-2 1-2 2l2 2h4a4 4 0 0 0 0-4c0-2-2-4-4-4\"/></svg>";
    const sizes = [_][2]u16{ .{ 20, 20 }, .{ 32, 36 }, .{ 40, 42 } };
    for (sizes) |sz| {
        const out = (try rasterizeRgba(testing.allocator, open_multi, .{ 0xff, 0xaa, 0x33 }, sz[0], sz[1])).?;
        defer testing.allocator.free(out.pixels);
        try testing.expect(countCoverage(out.pixels) > 30);
    }

    const open_both =
        "<svg viewBox=\"0 0 24 24\" fill=\"currentColor\" stroke=\"currentColor\" stroke-width=\"2\">" ++
        "<path d=\"M4 4h16v10M4 18h10v4\"/></svg>";
    const both = (try rasterizeRgba(testing.allocator, open_both, .{ 0x88, 0xc0, 0xd0 }, 24, 24)).?;
    defer testing.allocator.free(both.pixels);
    try testing.expect(countCoverage(both.pixels) > 40);
}

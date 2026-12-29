//! Named vector UI icons rasterized from SVG with z2d and uploaded via the
//! kitty graphics protocol as straight-alpha RGBA images.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const images = @import("images.zig");
const ui_spinner = @import("spinner.zig");
const svg = @import("svg.zig");

/// Default number of terminal columns occupied by one UI icon.
pub const icon_cols: u16 = 2;

/// Number of terminal columns occupied by the horizontal context usage pill.
pub const pill_cols: u16 = 4;

const default_cell: vxfw.Size = .{ .width = 10, .height = 20 };
const min_cell_w: u16 = 4;
const min_cell_h: u16 = 8;
const max_canvas_px: u16 = 128;
const max_entries: usize = 1024;

/// One user-configured icon override from `ui.options.icons`.
/// A null `source` disables the named icon.
pub const Override = struct {
    name: []const u8,
    source: ?[]const u8 = null,
};

/// A cached icon ready to place into a cell grid.
pub const Placement = struct {
    id: u32,
    cols: u16,
    rows: u16,
    /// Size of the uploaded image in pixels.
    px_w: u16,
    px_h: u16,

    /// Builds a vaxis image-list entry at `(col, row)` using this placement's size.
    pub fn image(self: Placement, col: u16, row: u16) vaxis.ImageList.Entry {
        return vaxis.Image.init(self.id, self.px_w, self.px_h).entry(col, row, self.cols, self.rows);
    }
};

const Key = struct {
    name: []u8 = &.{},
    rgb: [3]u8,
    to_name: []u8 = &.{},
    to_rgb: [3]u8 = .{ 0, 0, 0 },
    border_part: ?BorderPart = null,
    width: u16,
    height: u16,
    fit: svg.Fit = .padded,

    fn matches(self: Key, name: []const u8, rgb: [3]u8, width: u16, height: u16, fit: svg.Fit) bool {
        return self.to_name.len == 0 and
            self.border_part == null and
            self.width == width and
            self.height == height and
            self.fit == fit and
            std.mem.eql(u8, &self.rgb, &rgb) and
            std.mem.eql(u8, self.name, name);
    }

    fn matchesBorder(self: Key, part: BorderPart, line: [3]u8, fill: [3]u8, width: u16, height: u16) bool {
        return self.border_part == part and
            self.width == width and
            self.height == height and
            std.mem.eql(u8, &self.rgb, &line) and
            std.mem.eql(u8, &self.to_rgb, &fill);
    }

    fn matchesTransition(
        self: Key,
        from_name: []const u8,
        from_rgb: [3]u8,
        to_name: []const u8,
        to_rgb: [3]u8,
        width: u16,
        height: u16,
    ) bool {
        return self.to_name.len > 0 and
            self.width == width and
            self.height == height and
            self.fit == .padded and
            std.mem.eql(u8, &self.rgb, &from_rgb) and
            std.mem.eql(u8, &self.to_rgb, &to_rgb) and
            std.mem.eql(u8, self.name, from_name) and
            std.mem.eql(u8, self.to_name, to_name);
    }
};

/// One cell piece of a popup box border.
pub const BorderPart = enum {
    top_left,
    top_right,
    bottom_left,
    bottom_right,
    top,
    bottom,
    left,
    right,
    divider,
    divider_left,
    divider_right,
};

fn borderPixels(
    gpa: Allocator,
    part: BorderPart,
    line: [3]u8,
    fill: [3]u8,
    cell: vxfw.Size,
) Allocator.Error![]u8 {
    std.debug.assert(cell.width >= min_cell_w);
    std.debug.assert(cell.height >= min_cell_h);
    std.debug.assert(cell.width <= max_canvas_px);
    std.debug.assert(cell.height <= max_canvas_px);
    const pixels = try gpa.alloc(u8, @as(usize, cell.width) * cell.height * 4);
    const w: f32 = @floatFromInt(cell.width);
    const h: f32 = @floatFromInt(cell.height);
    const thickness = @max(1, @round(h / 16));
    const mid_x = @floor((w - thickness) / 2) + thickness / 2;
    const mid_y = @floor((h - thickness) / 2) + thickness / 2;
    const flip_x = part == .top_right or part == .bottom_right or part == .right or part == .divider_right;
    const flip_y = part == .bottom_left or part == .bottom_right or part == .bottom;
    const radius = @min(@min(mid_x, w - mid_x), @min(mid_y, h - mid_y));
    for (0..cell.height) |row| for (0..cell.width) |col| {
        const px = @as(f32, @floatFromInt(col)) + 0.5;
        const py = @as(f32, @floatFromInt(row)) + 0.5;
        const x = if (flip_x) mid_x - px else px - mid_x;
        const y = if (flip_y) mid_y - py else py - mid_y;
        const inside = switch (part) {
            .top_left, .top_right, .bottom_left, .bottom_right => if (x < radius and y < radius)
                radius - std.math.hypot(radius - x, radius - y)
            else
                @min(x, y),
            .top, .bottom => y,
            .left, .right, .divider_left, .divider_right => x,
            .divider => std.math.floatMax(f32),
        };
        const fill_alpha = std.math.clamp(inside + 0.5, 0, 1);
        const line_distance = switch (part) {
            .divider => @abs(y),
            .divider_left, .divider_right => if (x > 0) @min(@abs(x), @abs(y)) else @abs(x),
            else => @abs(inside),
        };
        const line_alpha = std.math.clamp(thickness / 2 - line_distance + 0.5, 0, 1);
        const alpha = line_alpha + fill_alpha * (1 - line_alpha);
        const out = pixels[(row * cell.width + col) * 4 ..][0..4];
        for (out[0..3], line, fill) |*channel, l, f| {
            const mixed = @as(f32, @floatFromInt(l)) * line_alpha +
                @as(f32, @floatFromInt(f)) * fill_alpha * (1 - line_alpha);
            channel.* = if (alpha > 0) @intFromFloat(@round(mixed / alpha)) else 0;
        }
        out[3] = @intFromFloat(@round(alpha * 255));
    };
    return pixels;
}

const EntryKind = enum {
    static,
    border,
    spinner,
    pulse,
    rotate,
    transition,

    fn isAnimated(self: EntryKind) bool {
        return self != .static and self != .border;
    }
};

const Entry = struct {
    id: u32,
    kind: EntryKind = .static,
    key: Key,
    px_w: u16,
    px_h: u16,
    rgba: []u8 = &.{},
    extra_frames: [][]u8 = &.{},
    gap_ms: u16 = 0,
    /// Null for a still icon, and without a terminal.
    playback: ?vaxis.AnimatedImage = null,
    replay_seq: u32 = 0,
    replay_pending: bool = false,
};

const OwnedOverride = struct {
    name: []u8,
    source: ?[]u8,
};

/// Cache of rasterized UI icons, user overrides, and kitty graphics upload state.
pub const Icons = struct {
    gpa: Allocator,
    ids: images.IdAllocator = .{},
    enabled: bool = true,
    native_animation: bool = false,
    overrides: std.ArrayList(OwnedOverride) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    by_id: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    cell_size: vxfw.Size = .{},
    generation: u32 = 0,
    pending_replays: usize = 0,

    pub fn init(gpa: Allocator) Icons {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Icons) void {
        self.clearEntries();
        self.entries.deinit(self.gpa);
        self.by_id.deinit(self.gpa);
        self.clearOverrides();
        self.overrides.deinit(self.gpa);
        self.* = undefined;
    }

    /// Drops the icons and the terminal. Call it before the terminal closes.
    pub fn detach(self: *Icons) void {
        self.clearEntries();
        self.ids.vx = null;
    }

    fn freeEntryPixels(self: *Icons, entry: *Entry) void {
        if (entry.rgba.len > 0) {
            self.gpa.free(entry.rgba);
            entry.rgba = &.{};
        }
        for (entry.extra_frames) |frame| self.gpa.free(frame);
        if (entry.extra_frames.len > 0) {
            self.gpa.free(entry.extra_frames);
            entry.extra_frames = &.{};
        }
    }

    fn freeEntry(self: *Icons, entry: *Entry) void {
        if (entry.key.name.len > 0) self.gpa.free(entry.key.name);
        if (entry.key.to_name.len > 0) self.gpa.free(entry.key.to_name);
        self.freeEntryPixels(entry);
    }

    fn releaseImage(self: *Icons, entry: *Entry) void {
        if (entry.playback) |*playback| {
            if (self.ids.vx) |vx| return playback.deinit(vx, self.gpa);
        }
        self.ids.release(entry.id);
    }

    const Animation = struct { id: u32, playback: ?vaxis.AnimatedImage };

    /// Reserves an animated image. `plays` is null to loop forever.
    fn animation(self: *Icons, gaps: []const u32, plays: ?u32, px_w: u16, px_h: u16) Allocator.Error!Animation {
        const vx = self.ids.vx orelse return .{ .id = try self.ids.next(self.gpa), .playback = null };
        const playback = vaxis.AnimatedImage.init(vx, self.gpa, gaps, .{
            .format = .rgba,
            .width = px_w,
            .height = px_h,
            .plays = plays,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoGraphicsCapability => return .{ .id = try self.ids.next(self.gpa), .playback = null },
            error.NoFrames => unreachable,
        };
        return .{ .id = playback.imageAt(.zero).id, .playback = playback };
    }

    fn clearEntries(self: *Icons) void {
        const dropped = self.entries.items.len;
        for (self.entries.items) |*entry| {
            self.releaseImage(entry);
            self.freeEntry(entry);
        }
        self.entries.clearRetainingCapacity();
        self.by_id.clearRetainingCapacity();
        self.pending_replays = 0;
        if (dropped > 0) self.generation +%= 1;
    }

    /// Returns total pixel buffer bytes currently held in heap memory by cached entries.
    pub fn retainedPixelBytes(self: *const Icons) usize {
        var total: usize = 0;
        for (self.entries.items) |entry| {
            total += entry.rgba.len;
            for (entry.extra_frames) |frame| total += frame.len;
        }
        return total;
    }

    /// Reports whether `id` belongs to a cached native animated icon.
    pub fn isAnimatedImage(self: *const Icons, id: u32) bool {
        const index = self.by_id.get(id) orelse return false;
        return self.entries.items[index].kind.isAnimated();
    }

    fn syncCell(self: *Icons, cell_size: vxfw.Size) vxfw.Size {
        const cell = effectiveCell(cell_size);
        if (self.entries.items.len > 0 and
            (self.cell_size.width != cell.width or self.cell_size.height != cell.height))
        {
            self.clearEntries();
        }
        self.cell_size = cell;
        return cell;
    }

    fn appendEntry(self: *Icons, new: Entry) Allocator.Error!void {
        var entry = new;
        errdefer self.releaseImage(&entry);
        const index = self.entries.items.len;
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        try self.by_id.ensureUnusedCapacity(self.gpa, 1);
        self.entries.appendAssumeCapacity(entry);
        self.by_id.putAssumeCapacityNoClobber(entry.id, index);
    }

    fn clearOverrides(self: *Icons) void {
        for (self.overrides.items) |item| {
            self.gpa.free(item.name);
            if (item.source) |src| self.gpa.free(src);
        }
        self.overrides.clearRetainingCapacity();
    }

    /// Replaces the active icon configuration from `ui.options.icons`.
    /// Flushes cached uploads and returns true when the configuration changes.
    pub fn configure(self: *Icons, enabled: bool, items: []const Override) Allocator.Error!bool {
        if (self.sameConfig(enabled, items)) return false;
        var next: std.ArrayList(OwnedOverride) = try .initCapacity(self.gpa, items.len);
        errdefer {
            for (next.items) |item| {
                self.gpa.free(item.name);
                if (item.source) |src| self.gpa.free(src);
            }
            next.deinit(self.gpa);
        }
        for (items) |item| {
            const name_copy = try self.gpa.dupe(u8, item.name);
            errdefer self.gpa.free(name_copy);
            const src_copy = if (item.source) |src| try self.gpa.dupe(u8, src) else null;
            next.appendAssumeCapacity(.{ .name = name_copy, .source = src_copy });
        }
        self.clearOverrides();
        self.overrides.deinit(self.gpa);
        self.overrides = next;
        self.enabled = enabled;
        if (self.entries.items.len > 0) {
            self.clearEntries();
        }
        return true;
    }

    fn sameConfig(self: *const Icons, enabled: bool, items: []const Override) bool {
        if (self.enabled != enabled or self.overrides.items.len != items.len) return false;
        for (self.overrides.items, items) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name)) return false;
            if (a.source == null and b.source == null) continue;
            if (a.source == null or b.source == null) return false;
            const as = a.source orelse unreachable;
            const bs = b.source orelse unreachable;
            if (!std.mem.eql(u8, as, bs)) return false;
        }
        return true;
    }

    /// Looks up the SVG or path source for `name`, applying overrides before
    /// built-ins. Returns `null` when icons are disabled or `name` is unknown.
    pub fn sourceFor(self: *const Icons, name: []const u8) ?[]const u8 {
        if (!self.enabled or name.len == 0) return null;
        for (self.overrides.items) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.source;
        }
        return builtinSource(name);
    }

    /// Returns a cached or freshly rasterized icon placement sized to
    /// `defaultCols(name)` columns, tinted with `color`.
    pub fn resolve(
        self: *Icons,
        name: []const u8,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveCols(name, defaultCols(name), color, palette, cell_size);
    }

    /// Returns a cached or freshly rasterized icon placement sized to `cols`
    /// terminal columns and 1 row, tinted with `color`.
    pub fn resolveCols(
        self: *Icons,
        name: []const u8,
        cols: u16,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveInner(name, cols, 1, color, palette, cell_size, false);
    }

    /// Returns a cached or freshly rasterized icon placement sized to `icon_cols`
    /// by `rows` terminal cells, tinted with `color`.
    pub fn resolveRows(
        self: *Icons,
        name: []const u8,
        rows: u16,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveGrid(name, icon_cols, rows, color, palette, cell_size);
    }

    /// Returns a cached or freshly rasterized icon placement sized to `cols`
    /// by `rows` terminal cells, tinted with `color`.
    pub fn resolveGrid(
        self: *Icons,
        name: []const u8,
        cols: u16,
        rows: u16,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveInner(name, cols, rows, color, palette, cell_size, false);
    }

    /// Like `resolveCols`, but renders the SVG edge-to-edge without icon margin
    /// padding for continuous scrollbar segments and pill endcaps.
    pub fn resolveBleed(
        self: *Icons,
        name: []const u8,
        cols: u16,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveInner(name, cols, 1, color, palette, cell_size, true);
    }

    fn resolveInner(
        self: *Icons,
        name: []const u8,
        cols: u16,
        rows: u16,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
        bleed: bool,
    ) Allocator.Error!?Placement {
        if (cols == 0 or rows == 0) return null;
        const source = self.sourceFor(name) orelse return null;
        const cell = self.syncCell(cell_size);

        const px_w = @min(cell.width *| cols, max_canvas_px);
        const px_h = @min(cell.height *| rows, max_canvas_px);
        const rgb = colorToRgb(color, palette);
        const fit = iconFit(name, bleed);
        for (self.entries.items) |entry| {
            if (entry.kind == .static and entry.key.matches(name, rgb, px_w, px_h, fit)) {
                return .{ .id = entry.id, .cols = cols, .rows = rows, .px_w = entry.px_w, .px_h = entry.px_h };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }

        const raster = (try svg.rasterizeFitRgba(self.gpa, source, rgb, px_w, px_h, fit)) orelse return null;
        errdefer self.gpa.free(raster.pixels);
        const name_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_copy);

        const id = try self.ids.next(self.gpa);
        try self.appendEntry(.{
            .id = id,
            .kind = .static,
            .key = .{ .name = name_copy, .rgb = rgb, .width = px_w, .height = px_h, .fit = fit },
            .px_w = raster.width,
            .px_h = raster.height,
            .rgba = raster.pixels,
        });
        return .{ .id = id, .cols = cols, .rows = rows, .px_w = raster.width, .px_h = raster.height };
    }

    /// Returns one cell of a box border, or null when icons are disabled. The line uses `line`.
    /// The box interior uses `fill`. The exterior is transparent.
    pub fn resolveBorder(
        self: *Icons,
        part: BorderPart,
        line: [3]u8,
        fill: [3]u8,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        if (!self.enabled) return null;
        const cell = self.syncCell(cell_size);
        const px_w = @min(cell.width, max_canvas_px);
        const px_h = @min(cell.height, max_canvas_px);
        for (self.entries.items) |entry| {
            if (entry.kind == .border and entry.key.matchesBorder(part, line, fill, px_w, px_h)) {
                return .{ .id = entry.id, .cols = 1, .rows = 1, .px_w = entry.px_w, .px_h = entry.px_h };
            }
        }
        if (self.entries.items.len >= max_entries) self.clearEntries();

        const pixels = try borderPixels(self.gpa, part, line, fill, .{ .width = px_w, .height = px_h });
        errdefer self.gpa.free(pixels);
        const id = try self.ids.next(self.gpa);
        try self.appendEntry(.{
            .id = id,
            .kind = .border,
            .key = .{
                .rgb = line,
                .to_rgb = fill,
                .border_part = part,
                .width = px_w,
                .height = px_h,
            },
            .px_w = px_w,
            .px_h = px_h,
            .rgba = pixels,
        });
        return .{ .id = id, .cols = 1, .rows = 1, .px_w = px_w, .px_h = px_h };
    }

    fn rasterizeFrameSeries(
        self: *const Icons,
        names: []const []const u8,
        rgb: [3]u8,
        px_w: u16,
        px_h: u16,
        fit: svg.Fit,
    ) Allocator.Error!?svg.PixelSeries {
        std.debug.assert(names.len >= 2);
        const first_src = self.sourceFor(names[0]) orelse return null;
        const first = (try svg.rasterizeFitRgba(self.gpa, first_src, rgb, px_w, px_h, fit)) orelse return null;
        var done = false;
        defer if (!done) self.gpa.free(first.pixels);
        const extras = try self.gpa.alloc([]u8, names.len - 1);
        var built: usize = 0;
        defer if (!done) {
            for (extras[0..built]) |frame| self.gpa.free(frame);
            self.gpa.free(extras);
        };
        for (names[1..], extras) |name, *frame| {
            const src = self.sourceFor(name) orelse return null;
            const raster = (try svg.rasterizeFitRgba(self.gpa, src, rgb, px_w, px_h, fit)) orelse return null;
            frame.* = raster.pixels;
            built += 1;
        }
        done = true;
        return .{ .first = first.pixels, .extras = extras };
    }

    const SpinnerSize = enum { regular, compact };

    fn rasterizeSpinnerFrames(
        self: *const Icons,
        size: SpinnerSize,
        rgb: [3]u8,
        px_w: u16,
        px_h: u16,
    ) Allocator.Error!?svg.PixelSeries {
        const names = switch (size) {
            .regular => &spinner_frame_names,
            .compact => &spinner_compact_frame_names,
        };
        return self.rasterizeFrameSeries(names, rgb, px_w, px_h, .padded);
    }

    fn rasterizeRotateFrames(
        self: *const Icons,
        name: []const u8,
        rgb: [3]u8,
        px_w: u16,
        px_h: u16,
    ) Allocator.Error!?svg.PixelSeries {
        return self.rasterizeFrameSeries(rotateFrameNames(name), rgb, px_w, px_h, .contain);
    }

    /// Resolves a 2-column rotating vector spinner tinted with `color`.
    /// Uses one native kitty animated image when `native_animation` is true,
    /// and cycles cached static frames otherwise.
    pub fn resolveSpinner(
        self: *Icons,
        interval_ms: u16,
        now_ms: i64,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveSpinnerSized(interval_ms, now_ms, 1, .regular, color, palette, cell_size);
    }

    /// Resolves a compact rotating vector spinner sized to `rows` terminal rows
    /// for tab and pane title bars.
    pub fn resolveSpinnerRows(
        self: *Icons,
        interval_ms: u16,
        now_ms: i64,
        rows: u16,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveSpinnerSized(interval_ms, now_ms, rows, .compact, color, palette, cell_size);
    }

    fn resolveSpinnerSized(
        self: *Icons,
        interval_ms: u16,
        now_ms: i64,
        rows: u16,
        size: SpinnerSize,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        if (!self.enabled or rows == 0) return null;
        const effective_ms = spinnerStepMs(interval_ms);
        if (!self.native_animation) {
            return self.resolveRows(spinnerFrameNameFor(size, effective_ms, now_ms), rows, color, palette, cell_size);
        }
        const cell = self.syncCell(cell_size);
        const px_w = @min(cell.width *| icon_cols, max_canvas_px);
        const px_h = @min(cell.height *| rows, max_canvas_px);
        const rgb = colorToRgb(color, palette);
        const anim_key = switch (size) {
            .regular => "spinner-anim",
            .compact => "spinner-compact-anim",
        };
        for (self.entries.items) |entry| {
            if (entry.kind == .spinner and
                entry.gap_ms == effective_ms and
                entry.key.matches(anim_key, rgb, px_w, px_h, .padded))
            {
                return .{ .id = entry.id, .cols = icon_cols, .rows = rows, .px_w = entry.px_w, .px_h = entry.px_h };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }
        const series = (try self.rasterizeSpinnerFrames(size, rgb, px_w, px_h)) orelse return null;
        errdefer {
            self.gpa.free(series.first);
            for (series.extras) |frame| self.gpa.free(frame);
            self.gpa.free(series.extras);
        }
        const name_copy = try self.gpa.dupe(u8, anim_key);
        errdefer self.gpa.free(name_copy);
        const gaps: [spinner_frame_count]u32 = @splat(effective_ms);
        const animated = try self.animation(&gaps, null, px_w, px_h);
        try self.appendEntry(.{
            .id = animated.id,
            .playback = animated.playback,
            .kind = .spinner,
            .key = .{ .name = name_copy, .rgb = rgb, .width = px_w, .height = px_h, .fit = .padded },
            .px_w = px_w,
            .px_h = px_h,
            .rgba = series.first,
            .extra_frames = series.extras,
            .gap_ms = effective_ms,
        });
        return .{ .id = animated.id, .cols = icon_cols, .rows = rows, .px_w = px_w, .px_h = px_h };
    }

    fn pulseFactors() [pulse_frame_count]f64 {
        var factors: [pulse_frame_count]f64 = undefined;
        for (0..pulse_frame_count) |i| {
            const phase = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(pulse_frame_count));
            const wave = 0.5 + 0.5 * @cos(2.0 * std.math.pi * phase);
            factors[i] = 0.25 + 0.75 * wave;
        }
        return factors;
    }

    /// Resolves a 1-column native kitty animated pulsing vector icon tinted with
    /// `color`. Returns null when icons or native kitty animations are disabled,
    /// or when `name` has no source.
    pub fn resolvePulse(
        self: *Icons,
        name: []const u8,
        period_ms: u16,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolvePulseRows(name, period_ms, 1, color, palette, cell_size);
    }

    /// Like `resolvePulse`, sized to `rows` terminal rows.
    pub fn resolvePulseRows(
        self: *Icons,
        name: []const u8,
        period_ms: u16,
        rows: u16,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        if (!self.enabled or !self.native_animation or rows == 0) return null;
        const source = self.sourceFor(name) orelse return null;
        const cell = self.syncCell(cell_size);
        const px_w = @min(cell.width, max_canvas_px);
        const px_h = @min(cell.height *| rows, max_canvas_px);
        const rgb = colorToRgb(color, palette);
        const gap_ms = pulseGapMs(period_ms);
        const fit = iconFit(name, false);
        for (self.entries.items) |entry| {
            if (entry.kind == .pulse and entry.gap_ms == gap_ms and entry.key.matches(name, rgb, px_w, px_h, fit)) {
                return .{ .id = entry.id, .cols = 1, .rows = rows, .px_w = entry.px_w, .px_h = entry.px_h };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }
        const factors = pulseFactors();
        const series = (try svg.rasterizeAlphaSeriesRgba(
            self.gpa,
            source,
            rgb,
            px_w,
            px_h,
            &factors,
            fit,
        )) orelse return null;
        errdefer {
            self.gpa.free(series.first);
            for (series.extras) |frame| self.gpa.free(frame);
            self.gpa.free(series.extras);
        }
        const name_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_copy);
        const gaps: [pulse_frame_count]u32 = @splat(gap_ms);
        const animated = try self.animation(&gaps, null, px_w, px_h);
        try self.appendEntry(.{
            .id = animated.id,
            .playback = animated.playback,
            .kind = .pulse,
            .key = .{ .name = name_copy, .rgb = rgb, .width = px_w, .height = px_h, .fit = fit },
            .px_w = px_w,
            .px_h = px_h,
            .rgba = series.first,
            .extra_frames = series.extras,
            .gap_ms = gap_ms,
        });
        return .{ .id = animated.id, .cols = 1, .rows = rows, .px_w = px_w, .px_h = px_h };
    }

    /// Resolves a 1-column ring icon from `rotateIconName` that turns or fills
    /// once in each `period_ms`, tinted with `color`.
    /// Uses one native kitty animated image when `native_animation` is true,
    /// and cycles cached static frames otherwise.
    pub fn resolveRotate(
        self: *Icons,
        name: []const u8,
        period_ms: u16,
        now_ms: i64,
        color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        if (!self.enabled) return null;
        const gap_ms = rotateGapMs(name, period_ms);
        if (!self.native_animation) {
            return self.resolveCols(rotateFrameName(name, gap_ms, now_ms), 1, color, palette, cell_size);
        }
        const cell = self.syncCell(cell_size);
        const px_w = @min(cell.width, max_canvas_px);
        const px_h = @min(cell.height, max_canvas_px);
        const rgb = colorToRgb(color, palette);
        const fit = iconFit(name, false);
        for (self.entries.items) |entry| {
            if (entry.kind == .rotate and entry.gap_ms == gap_ms and entry.key.matches(name, rgb, px_w, px_h, fit)) {
                return .{ .id = entry.id, .cols = 1, .rows = 1, .px_w = entry.px_w, .px_h = entry.px_h };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }
        const series = (try self.rasterizeRotateFrames(name, rgb, px_w, px_h)) orelse return null;
        errdefer {
            self.gpa.free(series.first);
            for (series.extras) |frame| self.gpa.free(frame);
            self.gpa.free(series.extras);
        }
        const name_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_copy);
        const frames = rotateFrameNames(name);
        var gap_buf: [ring_anim_frame_count]u32 = undefined;
        const gaps = gap_buf[0..frames.len];
        @memset(gaps, gap_ms);
        const animated = try self.animation(gaps, null, px_w, px_h);
        try self.appendEntry(.{
            .id = animated.id,
            .playback = animated.playback,
            .kind = .rotate,
            .key = .{ .name = name_copy, .rgb = rgb, .width = px_w, .height = px_h, .fit = fit },
            .px_w = px_w,
            .px_h = px_h,
            .rgba = series.first,
            .extra_frames = series.extras,
            .gap_ms = gap_ms,
        });
        return .{ .id = animated.id, .cols = 1, .rows = 1, .px_w = px_w, .px_h = px_h };
    }

    const transition_weights = [_][2]f64{
        .{ 1.0, 0.0 },
        .{ 0.6, 0.4 },
        .{ 0.2, 0.8 },
        .{ 0.0, 1.0 },
        .{ 0.3, 0.7 },
        .{ 0.7, 0.3 },
        .{ 1.0, 0.0 },
    };

    const transition_gaps = [_]u32{ 1, 40, 40, 1200, 50, 50, 40 };

    /// Resolves a 2-column native Kitty one-shot transition that crossfades from
    /// `from_name` (`from_color`) to `to_name` (`to_color`), holds, and fades
    /// back to `from_name`. Passing a new `trigger_seq` replays the cached
    /// animation from frame 1 without re-uploading frames. Returns null when
    /// icons or native animations are disabled, or when either source is missing.
    pub fn resolveTransition(
        self: *Icons,
        from_name: []const u8,
        to_name: []const u8,
        from_color: vaxis.Color,
        to_color: vaxis.Color,
        palette: *const vaxis.Palette,
        cell_size: vxfw.Size,
        trigger_seq: u32,
    ) Allocator.Error!?Placement {
        if (!self.enabled or !self.native_animation) return null;
        const from_src = self.sourceFor(from_name) orelse return null;
        const to_src = self.sourceFor(to_name) orelse return null;
        const cell = self.syncCell(cell_size);
        const px_w = @min(cell.width *| icon_cols, max_canvas_px);
        const px_h = @min(cell.height, max_canvas_px);
        const from_rgb = colorToRgb(from_color, palette);
        const to_rgb = colorToRgb(to_color, palette);
        for (self.entries.items) |*entry| {
            if (entry.kind == .transition and
                entry.key.matchesTransition(from_name, from_rgb, to_name, to_rgb, px_w, px_h))
            {
                if (trigger_seq != 0 and entry.replay_seq != trigger_seq) {
                    entry.replay_seq = trigger_seq;
                    if (!entry.replay_pending) {
                        entry.replay_pending = true;
                        self.pending_replays += 1;
                    }
                }
                return .{ .id = entry.id, .cols = icon_cols, .rows = 1, .px_w = entry.px_w, .px_h = entry.px_h };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }
        const series = (try svg.rasterizeTransitionRgba(
            self.gpa,
            from_src,
            from_rgb,
            to_src,
            to_rgb,
            px_w,
            px_h,
            &transition_weights,
        )) orelse return null;
        errdefer {
            self.gpa.free(series.first);
            for (series.extras) |frame| self.gpa.free(frame);
            self.gpa.free(series.extras);
        }
        const from_copy = try self.gpa.dupe(u8, from_name);
        errdefer self.gpa.free(from_copy);
        const to_copy = try self.gpa.dupe(u8, to_name);
        errdefer self.gpa.free(to_copy);
        const animated = try self.animation(&transition_gaps, 1, px_w, px_h);
        try self.appendEntry(.{
            .id = animated.id,
            .playback = animated.playback,
            .kind = .transition,
            .key = .{
                .name = from_copy,
                .rgb = from_rgb,
                .to_name = to_copy,
                .to_rgb = to_rgb,
                .width = px_w,
                .height = px_h,
                .fit = .padded,
            },
            .px_w = px_w,
            .px_h = px_h,
            .rgba = series.first,
            .extra_frames = series.extras,
            .replay_seq = trigger_seq,
        });
        return .{ .id = animated.id, .cols = icon_cols, .rows = 1, .px_w = px_w, .px_h = px_h };
    }

    fn ensureEntryPixels(self: *Icons, entry: *Entry) Allocator.Error!bool {
        if (entry.rgba.len > 0) return true;
        switch (entry.kind) {
            .static => {
                const source = self.sourceFor(entry.key.name) orelse return false;
                const raster = (try svg.rasterizeFitRgba(
                    self.gpa,
                    source,
                    entry.key.rgb,
                    entry.key.width,
                    entry.key.height,
                    entry.key.fit,
                )) orelse return false;
                entry.px_w = raster.width;
                entry.px_h = raster.height;
                entry.rgba = raster.pixels;
                return true;
            },
            .border => {
                const part = entry.key.border_part orelse return false;
                entry.rgba = try borderPixels(
                    self.gpa,
                    part,
                    entry.key.rgb,
                    entry.key.to_rgb,
                    .{ .width = entry.key.width, .height = entry.key.height },
                );
                entry.px_w = entry.key.width;
                entry.px_h = entry.key.height;
                return true;
            },
            .spinner => {
                const size: SpinnerSize = if (std.mem.eql(u8, entry.key.name, "spinner-compact-anim"))
                    .compact
                else
                    .regular;
                const series = (try self.rasterizeSpinnerFrames(
                    size,
                    entry.key.rgb,
                    entry.key.width,
                    entry.key.height,
                )) orelse return false;
                entry.rgba = series.first;
                entry.extra_frames = series.extras;
                return true;
            },
            .pulse => {
                const source = self.sourceFor(entry.key.name) orelse return false;
                const factors = pulseFactors();
                const series = (try svg.rasterizeAlphaSeriesRgba(
                    self.gpa,
                    source,
                    entry.key.rgb,
                    entry.key.width,
                    entry.key.height,
                    &factors,
                    entry.key.fit,
                )) orelse return false;
                entry.rgba = series.first;
                entry.extra_frames = series.extras;
                return true;
            },
            .rotate => {
                const series = (try self.rasterizeRotateFrames(
                    entry.key.name,
                    entry.key.rgb,
                    entry.key.width,
                    entry.key.height,
                )) orelse return false;
                entry.rgba = series.first;
                entry.extra_frames = series.extras;
                return true;
            },
            .transition => {
                const from_src = self.sourceFor(entry.key.name) orelse return false;
                const to_src = self.sourceFor(entry.key.to_name) orelse return false;
                const series = (try svg.rasterizeTransitionRgba(
                    self.gpa,
                    from_src,
                    entry.key.rgb,
                    to_src,
                    entry.key.to_rgb,
                    entry.key.width,
                    entry.key.height,
                    &transition_weights,
                )) orelse return false;
                entry.rgba = series.first;
                entry.extra_frames = series.extras;
                return true;
            },
        }
    }

    /// Sends the icons listed in `missing` and the pending replays on screen,
    /// and releases heap pixel buffers once uploaded.
    /// A render must follow.
    pub fn send(
        self: *Icons,
        vx: *vaxis.Vaxis,
        writer: *std.Io.Writer,
        missing: []const u32,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        for (missing) |id| {
            const index = self.by_id.get(id) orelse continue;
            try self.upload(vx, writer, &self.entries.items[index]);
        }
        const screen = &vx.screen;
        if (self.pending_replays > 0) for (screen.images.entries.items, 0..) |shown, i| {
            const index = self.by_id.get(shown.img_id) orelse continue;
            if (!screen.images.isVisible(i, screen.buf, screen.width)) continue;
            const entry = &self.entries.items[index];
            if (!entry.replay_pending) continue;
            if (entry.playback) |*playback| playback.restart(vx, writer, .{ .batch = true }) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                else => {},
            };
            entry.replay_pending = false;
            self.pending_replays -= 1;
        };

        for (self.entries.items) |*entry| {
            if (entry.rgba.len > 0) self.freeEntryPixels(entry);
        }
    }

    /// Deletes every icon that the terminal has.
    pub fn deleteAll(self: *Icons, vx: *vaxis.Vaxis, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var failed: ?std.Io.Writer.Error = null;
        for (self.entries.items) |entry| {
            if (!vx.hasImage(entry.id)) continue;
            images.freeImage(vx, writer, entry.id, .now) catch |err| {
                if (failed == null) failed = err;
            };
        }
        if (failed) |err| return err;
    }

    fn upload(
        self: *Icons,
        vx: *vaxis.Vaxis,
        writer: *std.Io.Writer,
        entry: *Entry,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        if (!try self.ensureEntryPixels(entry)) return;
        defer self.freeEntryPixels(entry);

        const playback = if (entry.playback) |*playback| playback else {
            return images.transmitRgba(vx, self.gpa, writer, entry.id, entry.px_w, entry.px_h, entry.rgba);
        };
        const frames = try self.gpa.alloc(vaxis.AnimatedImage.Frame, playback.gaps.len);
        defer self.gpa.free(frames);
        frames[0] = .{ .bytes = entry.rgba, .gap_ms = playback.gaps[0] };
        for (frames[1..], entry.extra_frames, playback.gaps[1..]) |*frame, pixels, gap| {
            frame.* = .{ .bytes = pixels, .gap_ms = gap };
        }
        playback.send(vx, self.gpa, writer, frames, .{
            .compress = vx.caps.kitty_graphics_features.compression,
            .batch = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            else => return,
        };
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
    try surf.addImage(arena, placement.image(0, 0));
    return surf;
}

/// Resolves the visible foreground color of `style` for icon tinting,
/// swapping foreground and background when `style.reverse` is set and dimming
/// toward the terminal background when `style.dim` is set.
pub fn styleForeground(style: vaxis.Style, palette: *const vaxis.Palette) vaxis.Color {
    if (style.reverse) {
        if (style.bg != .default) return style.bg;
        if (palette.bg) |bg| return .{ .rgb = bg };
        return .{ .rgb = .{ 30, 34, 42 } };
    }
    if (style.dim) {
        const fg = colorToRgb(style.fg, palette);
        const bg = palette.bg orelse palette.ansi[0] orelse [3]u8{ 30, 34, 42 };
        return .{ .rgb = .{
            @intCast((@as(u16, fg[0]) + bg[0]) / 2),
            @intCast((@as(u16, fg[1]) + bg[1]) / 2),
            @intCast((@as(u16, fg[2]) + bg[2]) / 2),
        } };
    }
    return style.fg;
}

/// Paints a vertical rounded vector scrollbar thumb into column `col` of `surface`
/// for rows `top..top + len`. Returns true when vector placements were written.
pub fn paintScrollbar(
    arena: Allocator,
    cache: *Icons,
    palette: *const vaxis.Palette,
    cell_size: vxfw.Size,
    surface: *vxfw.Surface,
    col: u16,
    top: usize,
    len: usize,
    style: vaxis.Style,
    wide: bool,
) Allocator.Error!bool {
    if (len == 0 or col >= surface.size.width or top >= surface.size.height) return false;
    const fg = styleForeground(style, palette);
    const single_name: []const u8 = if (wide) "scroll-wide-single" else "scroll-single";
    const top_name: []const u8 = if (wide) "scroll-wide-top" else "scroll-top";
    const mid_name: []const u8 = if (wide) "scroll-wide-mid" else "scroll-mid";
    const bot_name: []const u8 = if (wide) "scroll-wide-bottom" else "scroll-bottom";
    const first: u16 = @intCast(top);
    const visible_len: u16 = @intCast(@min(len, surface.size.height - top));
    const end: u16 = first + visible_len;
    var parts_buf: [3]vaxis.ImageList.Entry = undefined;
    var parts_len: usize = 0;
    if (visible_len == 1) {
        const placed = try cache.resolveBleed(single_name, 1, fg, palette, cell_size) orelse return false;
        parts_buf[0] = placed.image(col, first);
        parts_len = 1;
    } else {
        const p_top = try cache.resolveBleed(top_name, 1, fg, palette, cell_size) orelse return false;
        const p_mid = try cache.resolveBleed(mid_name, 1, fg, palette, cell_size) orelse return false;
        const p_bot = try cache.resolveBleed(bot_name, 1, fg, palette, cell_size) orelse return false;
        parts_buf[0] = p_top.image(col, first);
        parts_len = 1;
        const mid_rows = visible_len - 2;
        if (mid_rows > 0) {
            var middle = p_mid.image(col, first + 1);
            middle.rows = mid_rows;
            parts_buf[parts_len] = middle;
            parts_len += 1;
        }
        parts_buf[parts_len] = p_bot.image(col, end - 1);
        parts_len += 1;
    }
    for (first..end) |row| {
        surface.writeCell(col, @intCast(row), .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
    for (parts_buf[0..parts_len]) |part| try surface.addImage(arena, part);
    return true;
}

/// Resolves the visible background color of `style` for capsule endcaps,
/// swapping foreground and background when `style.reverse` is set.
pub fn styleBackground(style: vaxis.Style, palette: *const vaxis.Palette) vaxis.Color {
    if (style.reverse) {
        if (style.fg != .default) return style.fg;
        if (palette.fg) |fg| return .{ .rgb = fg };
        return .{ .rgb = .{ 200, 208, 220 } };
    }
    if (style.bg != .default) return style.bg;
    if (palette.bg) |bg| return .{ .rgb = bg };
    return .{ .rgb = .{ 30, 34, 42 } };
}

/// Number of dashes around `dot-dashed`.
pub const dot_dashed_dashes: usize = 6;

/// Number of sub-step frames spanning one dash pitch of `dot-dashed`.
pub const dot_dashed_frame_count: usize = 12;

/// Returns the built-in vector icon name for a rotatable glyph, or null.
pub fn rotateIconName(text: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, text, "\u{25cc}")) return "dot-dashed";
    if (std.mem.eql(u8, text, "\u{25d4}")) return "ring";
    return null;
}

fn rotateFrameNames(name: []const u8) []const []const u8 {
    if (std.mem.eql(u8, name, "ring")) return &ring_anim_frame_names;
    std.debug.assert(std.mem.eql(u8, name, "dot-dashed"));
    return &dot_dashed_frame_names;
}

/// Frame delay in milliseconds for one step of the `rotateIconName` icon `name`
/// whose full cycle takes `period_ms`.
pub fn rotateGapMs(name: []const u8, period_ms: u16) u16 {
    const steps: u32 = if (std.mem.eql(u8, name, "ring"))
        ring_anim_frame_count
    else
        dot_dashed_dashes * dot_dashed_frame_count;
    return @intCast(@max(16, @divFloor(@as(u32, period_ms) + steps / 2, steps)));
}

fn rotateFrameName(name: []const u8, gap_ms: u16, now_ms: i64) []const u8 {
    const frames = rotateFrameNames(name);
    const step: i64 = @max(gap_ms, 1);
    const index: usize = @intCast(@mod(@divFloor(now_ms, step), @as(i64, @intCast(frames.len))));
    return frames[index];
}

/// Number of frames in a native kitty pulse animation cycle.
pub const pulse_frame_count: usize = 24;

/// Returns the built-in vector icon name for a pulsing dot glyph, or null.
pub fn pulseIconName(text: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, text, "\u{25cf}")) return "dot-filled";
    if (std.mem.eql(u8, text, "\u{25cb}")) return "dot-hollow";
    if (std.mem.eql(u8, text, "\u{25c9}")) return "dot-ring";
    if (std.mem.eql(u8, text, "\u{25cc}")) return "dot-dashed";
    return null;
}

fn pulseGapMs(period_ms: u16) u16 {
    const count: u32 = pulse_frame_count;
    const rounded: u32 = (@as(u32, period_ms) + count / 2) / count;
    return @max(@as(u16, @intCast(@min(rounded, std.math.maxInt(u16)))), 16);
}

/// Number of frames in the built-in vector spinner cycle.
pub const spinner_frame_count: usize = 24;

/// Per-frame interval in milliseconds for the default 24-frame vector spinner.
pub const spinner_interval_ms: u16 = 35;

/// Returns the effective per-frame interval for a vector spinner configured with `interval_ms`.
pub fn spinnerStepMs(interval_ms: u16) u16 {
    if (interval_ms == ui_spinner.default.interval_ms) return spinner_interval_ms;
    return @max(interval_ms, 1);
}

fn buildSpinnerNames(comptime prefix: []const u8) [spinner_frame_count][]const u8 {
    var names: [spinner_frame_count][]const u8 = undefined;
    for (0..spinner_frame_count) |i| {
        names[i] = std.fmt.comptimePrint("{s}{d}", .{ prefix, i });
    }
    return names;
}

const spinner_frame_names = buildSpinnerNames("spinner-");
const spinner_compact_frame_names = buildSpinnerNames("spinner-compact-");

fn buildSpinnerSvgs(comptime r: f64, comptime stroke_width: f64) [spinner_frame_count][]const u8 {
    @setEvalBranchQuota(20_000);
    var svgs: [spinner_frame_count][]const u8 = undefined;
    const cx: f64 = 12.0;
    const cy: f64 = 12.0;
    const span: f64 = std.math.tau * 2.0 / 3.0;
    for (0..spinner_frame_count) |i| {
        const start = std.math.tau * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(spinner_frame_count));
        const end = start + span;
        const sx = cx + r * @cos(start);
        const sy = cy + r * @sin(start);
        const ex = cx + r * @cos(end);
        const ey = cy + r * @sin(end);
        svgs[i] = std.fmt.comptimePrint(
            "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" " ++
                "stroke-width=\"{d:.1}\" stroke-linecap=\"round\">" ++
                "<path d=\"M{d:.3} {d:.3}A{d:.1} {d:.1} 0 1 1 {d:.3} {d:.3}\"/></svg>",
            .{ stroke_width, sx, sy, r, r, ex, ey },
        );
    }
    return svgs;
}

const spinner_frame_svgs = buildSpinnerSvgs(10.0, 2.8);
const spinner_compact_frame_svgs = buildSpinnerSvgs(8.4, 2.5);

fn spinnerFrameNameFor(size: Icons.SpinnerSize, interval_ms: u16, now_ms: i64) []const u8 {
    const step: i64 = @max(interval_ms, 1);
    const index: usize = @intCast(@mod(@divFloor(now_ms, step), @as(i64, spinner_frame_count)));
    return switch (size) {
        .regular => spinner_frame_names[index],
        .compact => spinner_compact_frame_names[index],
    };
}

/// Returns the built-in vector spinner icon name for `now_ms` at `interval_ms`.
pub fn spinnerFrameName(interval_ms: u16, now_ms: i64) []const u8 {
    return spinnerFrameNameFor(.regular, interval_ms, now_ms);
}

/// Number of steps in the built-in horizontal progress pill (`pill-0`..`pill-20`).
pub const pill_steps: usize = 20;

const pill_names: [pill_steps + 1][]const u8 = blk: {
    var names: [pill_steps + 1][]const u8 = undefined;
    for (0..pill_steps + 1) |i| {
        names[i] = std.fmt.comptimePrint("pill-{d}", .{i});
    }
    break :blk names;
};

const pill_fallbacks = [pill_cols + 1][]const u8{
    "\u{2500}\u{2500}\u{2500}\u{2500}",
    "\u{2501}\u{2500}\u{2500}\u{2500}",
    "\u{2501}\u{2501}\u{2500}\u{2500}",
    "\u{2501}\u{2501}\u{2501}\u{2500}",
    "\u{2501}\u{2501}\u{2501}\u{2501}",
};

/// Returns the built-in horizontal progress pill icon name for `percent` in `0..100`.
pub fn pillName(percent: f64) []const u8 {
    if (percent <= 0 or std.math.isNan(percent)) return pill_names[0];
    if (percent >= 100) return pill_names[pill_steps];
    const scaled = @ceil(percent * @as(f64, @floatFromInt(pill_steps)) / 100.0);
    const index: usize = @intFromFloat(std.math.clamp(scaled, 1.0, @as(f64, @floatFromInt(pill_steps))));
    return pill_names[index];
}

/// Returns the 4-column plain-text bar for `percent` when vector icons are unavailable.
pub fn pillFallback(percent: f64) []const u8 {
    if (percent <= 0 or std.math.isNan(percent)) return pill_fallbacks[0];
    if (percent >= 100) return pill_fallbacks[pill_cols];
    const scaled = @ceil(percent * @as(f64, @floatFromInt(pill_cols)) / 100.0);
    const index: usize = @intFromFloat(std.math.clamp(scaled, 1.0, @as(f64, @floatFromInt(pill_cols))));
    return pill_fallbacks[index];
}

fn pillIndex(name: []const u8) ?usize {
    if (!std.mem.startsWith(u8, name, "pill-")) return null;
    const idx = std.fmt.parseInt(usize, name["pill-".len..], 10) catch return null;
    if (idx > pill_steps) return null;
    return idx;
}

/// Default terminal column width for the named icon.
pub fn defaultCols(name: []const u8) u16 {
    if (pillIndex(name) != null) return pill_cols;
    return icon_cols;
}

const pill_svgs: [pill_steps + 1][]const u8 = blk: {
    @setEvalBranchQuota(40_000);
    var svgs: [pill_steps + 1][]const u8 = undefined;
    const x0: f64 = 0.0;
    const y0: f64 = 5.4;
    const w: f64 = 38.0;
    const h: f64 = 6.2;
    const r: f64 = h / 2.0;
    const cy: f64 = y0 + r;
    const y1: f64 = y0 + h;
    const left_cx: f64 = x0 + r;
    const right_cx: f64 = x0 + w - r;
    const track = "<svg viewBox=\"0 0 38 15\" fill=\"currentColor\">" ++
        "<rect x=\"0\" y=\"5.4\" width=\"38\" height=\"6.2\" rx=\"3.1\" fill-opacity=\"0.24\"/>";

    svgs[0] = track ++ "</svg>";
    const steps: f64 = @floatFromInt(pill_steps);
    for (1..pill_steps) |i| {
        const x_cut = x0 + w * @as(f64, @floatFromInt(i)) / steps;
        if (x_cut <= left_cx) {
            const dx = r - (x_cut - x0);
            const dy = @sqrt(@max(0.0, r * r - dx * dx));
            svgs[i] = std.fmt.comptimePrint(
                track ++ "<path d=\"M{d:.3} {d:.3}A{d:.1} {d:.1} 0 0 0 {d:.3} {d:.3}Z\"/></svg>",
                .{ x_cut, cy - dy, r, r, x_cut, cy + dy },
            );
        } else if (x_cut < right_cx) {
            svgs[i] = std.fmt.comptimePrint(
                track ++ "<path d=\"M{d:.1} {d:.1}H{d:.3}V{d:.1}H{d:.1}A{d:.1} {d:.1} 0 0 1 {d:.1} {d:.1}Z\"/></svg>",
                .{ left_cx, y0, x_cut, y1, left_cx, r, r, left_cx, y0 },
            );
        } else {
            const dx = r - ((x0 + w) - x_cut);
            const dy = @sqrt(@max(0.0, r * r - dx * dx));
            svgs[i] = std.fmt.comptimePrint(
                track ++
                    "<path d=\"M{d:.1} {d:.1}H{d:.1}A{d:.1} {d:.1} 0 0 1 {d:.3} {d:.3}" ++
                    "V{d:.3}A{d:.1} {d:.1} 0 0 1 {d:.1} {d:.1}" ++
                    "H{d:.1}A{d:.1} {d:.1} 0 0 1 {d:.1} {d:.1}Z\"/></svg>",
                .{
                    left_cx, y0,      right_cx, r,        r,  x_cut,   cy - dy,
                    cy + dy, r,       r,        right_cx, y1, left_cx, r,
                    r,       left_cx, y0,
                },
            );
        }
    }
    svgs[pill_steps] = track ++
        "<rect x=\"0\" y=\"5.4\" width=\"38\" height=\"6.2\" rx=\"3.1\"/></svg>";
    break :blk svgs;
};

/// Number of steps in the built-in radial progress ring (`ring-0`..`ring-12`).
pub const ring_steps: usize = 12;

const ring_names: [ring_steps + 1][]const u8 = blk: {
    var names: [ring_steps + 1][]const u8 = undefined;
    for (0..ring_steps + 1) |i| {
        names[i] = std.fmt.comptimePrint("ring-{d}", .{i});
    }
    break :blk names;
};

/// Returns the built-in radial progress ring icon name for `percent` in `0..100`.
pub fn ringName(percent: f64) []const u8 {
    if (percent <= 0 or std.math.isNan(percent)) return ring_names[0];
    if (percent >= 100) return ring_names[ring_steps];
    const scaled = @ceil(percent * @as(f64, @floatFromInt(ring_steps)) / 100.0);
    const index: usize = @intFromFloat(std.math.clamp(scaled, 1.0, @as(f64, @floatFromInt(ring_steps))));
    return ring_names[index];
}

const ring_svgs: [ring_steps + 1][]const u8 = blk: {
    @setEvalBranchQuota(20_000);
    var svgs: [ring_steps + 1][]const u8 = undefined;
    svgs[0] = "<svg viewBox=\"0 0 20 20\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.6\">" ++
        "<circle cx=\"10\" cy=\"10\" r=\"7\" stroke-opacity=\"0.28\"/></svg>";
    const cx: f64 = 10.0;
    const cy: f64 = 10.0;
    const r: f64 = 7.0;
    const steps: f64 = @floatFromInt(ring_steps);
    for (1..ring_steps) |i| {
        const angle = -std.math.pi / 2.0 + std.math.tau * @as(f64, @floatFromInt(i)) / steps;
        const ex = cx + r * @cos(angle);
        const ey = cy + r * @sin(angle);
        const large: u8 = if (i * 2 > ring_steps) 1 else 0;
        svgs[i] = std.fmt.comptimePrint(
            "<svg viewBox=\"0 0 20 20\" fill=\"none\" stroke=\"currentColor\" " ++
                "stroke-width=\"2.6\" stroke-linecap=\"round\">" ++
                "<circle cx=\"10\" cy=\"10\" r=\"7\" stroke-opacity=\"0.28\"/>" ++
                "<path d=\"M10 3A7 7 0 {d} 1 {d:.3} {d:.3}\"/></svg>",
            .{ large, ex, ey },
        );
    }
    svgs[ring_steps] = "<svg viewBox=\"0 0 20 20\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.6\">" ++
        "<circle cx=\"10\" cy=\"10\" r=\"7\"/></svg>";
    break :blk svgs;
};

/// Number of half-cycle steps in the animated filling/emptying ring.
pub const ring_anim_half_steps: usize = 24;

/// Total frames in one fill-and-drain cycle of the animated ring.
pub const ring_anim_frame_count: usize = ring_anim_half_steps * 2;

const ring_anim_frame_names: [ring_anim_frame_count][]const u8 = blk: {
    var names: [ring_anim_frame_count][]const u8 = undefined;
    for (0..ring_anim_frame_count) |i| {
        names[i] = std.fmt.comptimePrint("ring-anim-{d}", .{i});
    }
    break :blk names;
};

const ring_anim_svgs: [ring_anim_frame_count][]const u8 = blk: {
    @setEvalBranchQuota(120_000);
    var svgs: [ring_anim_frame_count][]const u8 = undefined;
    svgs[0] = "<svg viewBox=\"0 0 20 20\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.6\">" ++
        "<circle cx=\"10\" cy=\"10\" r=\"7\" stroke-opacity=\"0.28\"/></svg>";
    const cx: f64 = 10.0;
    const cy: f64 = 10.0;
    const r: f64 = 7.0;
    const steps: f64 = @floatFromInt(ring_anim_half_steps);
    for (1..ring_anim_half_steps) |i| {
        const t = @as(f64, @floatFromInt(i)) / steps;
        const frac = 0.5 * (1.0 - @cos(std.math.pi * t));
        const angle = -std.math.pi / 2.0 + std.math.tau * frac;
        const ex = cx + r * @cos(angle);
        const ey = cy + r * @sin(angle);
        const large: u8 = if (frac > 0.5) 1 else 0;
        svgs[i] = std.fmt.comptimePrint(
            "<svg viewBox=\"0 0 20 20\" fill=\"none\" stroke=\"currentColor\" " ++
                "stroke-width=\"2.6\" stroke-linecap=\"round\">" ++
                "<circle cx=\"10\" cy=\"10\" r=\"7\" stroke-opacity=\"0.28\"/>" ++
                "<path d=\"M10 3A7 7 0 {d} 1 {d:.3} {d:.3}\"/></svg>",
            .{ large, ex, ey },
        );
    }
    svgs[ring_anim_half_steps] = "<svg viewBox=\"0 0 20 20\" fill=\"none\" stroke=\"currentColor\" " ++
        "stroke-width=\"2.6\"><circle cx=\"10\" cy=\"10\" r=\"7\"/></svg>";
    for (1..ring_anim_half_steps) |i| {
        const t = @as(f64, @floatFromInt(i)) / steps;
        const frac = 0.5 * (1.0 - @cos(std.math.pi * t));
        const angle = -std.math.pi / 2.0 + std.math.tau * frac;
        const sx = cx + r * @cos(angle);
        const sy = cy + r * @sin(angle);
        const large: u8 = if (frac < 0.5) 1 else 0;
        svgs[ring_anim_half_steps + i] = std.fmt.comptimePrint(
            "<svg viewBox=\"0 0 20 20\" fill=\"none\" stroke=\"currentColor\" " ++
                "stroke-width=\"2.6\" stroke-linecap=\"round\">" ++
                "<circle cx=\"10\" cy=\"10\" r=\"7\" stroke-opacity=\"0.28\"/>" ++
                "<path d=\"M{d:.3} {d:.3}A7 7 0 {d} 1 10 3\"/></svg>",
            .{ sx, sy, large },
        );
    }
    break :blk svgs;
};

/// Returns the built-in monochrome SVG source for `name`, or `null` when unknown.
pub fn builtinSource(name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, name, "spinner-compact-")) {
        const idx = std.fmt.parseInt(usize, name["spinner-compact-".len..], 10) catch return null;
        if (idx < spinner_frame_count) return spinner_compact_frame_svgs[idx];
        return null;
    }
    if (std.mem.startsWith(u8, name, "spinner-")) {
        const idx = std.fmt.parseInt(usize, name["spinner-".len..], 10) catch return null;
        if (idx < spinner_frame_count) return spinner_frame_svgs[idx];
        return null;
    }
    if (std.mem.startsWith(u8, name, "ring-anim-")) {
        const idx = std.fmt.parseInt(usize, name["ring-anim-".len..], 10) catch return null;
        if (idx < ring_anim_frame_count) return ring_anim_svgs[idx];
        return null;
    }
    if (std.mem.startsWith(u8, name, "ring-")) {
        const idx = std.fmt.parseInt(usize, name["ring-".len..], 10) catch return null;
        if (idx <= ring_steps) return ring_svgs[idx];
        return null;
    }
    if (pillIndex(name)) |idx| return pill_svgs[idx];
    return builtins.get(name);
}

fn svg24(comptime body: []const u8) []const u8 {
    return svg24At(0, body);
}

/// `svg24` with the drawing moved left by `left` units.
fn svg24At(comptime left: comptime_int, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("<svg viewBox=\"{d} 0 24 24\" fill=\"none\" stroke=\"currentColor\" ", .{left}) ++
        "stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++
        body ++ "</svg>";
}

fn iconFit(name: []const u8, bleed: bool) svg.Fit {
    if (bleed) return .stretch;
    if (std.mem.eql(u8, name, "dot-filled") or
        std.mem.eql(u8, name, "dot-hollow") or
        std.mem.eql(u8, name, "dot-ring") or
        std.mem.eql(u8, name, "dot-dashed") or
        std.mem.eql(u8, name, "ring") or
        std.mem.startsWith(u8, name, "ring-anim-") or
        std.mem.startsWith(u8, name, "dot-dashed-"))
    {
        return .contain;
    }
    return .padded;
}

const dot_dashed_frame_names = [dot_dashed_frame_count][]const u8{
    "dot-dashed-0",
    "dot-dashed-1",
    "dot-dashed-2",
    "dot-dashed-3",
    "dot-dashed-4",
    "dot-dashed-5",
    "dot-dashed-6",
    "dot-dashed-7",
    "dot-dashed-8",
    "dot-dashed-9",
    "dot-dashed-10",
    "dot-dashed-11",
};

const dot_dashed_frames: [dot_dashed_frame_count][]const u8 = blk: {
    @setEvalBranchQuota(500_000);
    var out: [dot_dashed_frame_count][]const u8 = undefined;
    for (0..dot_dashed_frame_count) |frame| out[frame] = dotDashedSvg(frame);
    break :blk out;
};

fn dotDashedSvg(comptime frame: usize) []const u8 {
    const cx: f64 = 6.0;
    const cy: f64 = 6.0;
    const r: f64 = 4.8;
    const pitch = std.math.tau / @as(f64, @floatFromInt(dot_dashed_dashes));
    const half_sweep = 7.5 * std.math.pi / 180.0;
    const offset = pitch * @as(f64, @floatFromInt(frame)) / @as(f64, @floatFromInt(dot_dashed_frame_count));
    var body: []const u8 = "";
    for (0..dot_dashed_dashes) |k| {
        const center = std.math.pi / 12.0 + pitch * @as(f64, @floatFromInt(k)) + offset;
        const start = center - half_sweep;
        const end = center + half_sweep;
        const x1 = cx + r * @cos(start);
        const y1 = cy + r * @sin(start);
        const x2 = cx + r * @cos(end);
        const y2 = cy + r * @sin(end);
        body = body ++ std.fmt.comptimePrint(
            "<path d=\"M{d:.3} {d:.3}A{d:.2} {d:.2} 0 0 1 {d:.3} {d:.3}\"/>",
            .{ x1, y1, r, r, x2, y2 },
        );
    }
    return "<svg viewBox=\"0 0 12 12\" fill=\"none\" stroke=\"currentColor\" " ++
        "stroke-width=\"1.6\" stroke-linecap=\"round\">" ++ body ++ "</svg>";
}

const dot_dashed_svg: []const u8 = dot_dashed_frames[0];

const builtins: std.StaticStringMap([]const u8) = .initComptime(.{
    .{
        "copy",
        svg24(
            "<rect x=\"8.5\" y=\"8.5\" width=\"11.5\" height=\"11.5\" rx=\"2.2\"/>" ++
                "<path d=\"M5.8 15.5H5.5A1.5 1.5 0 0 1 4 14V5.5A1.5 1.5 0 0 1 5.5 4H14" ++
                "A1.5 1.5 0 0 1 15.5 5.5V5.8\"/>",
        ),
    },
    .{ "check", "M4.5 12.5L9.5 17.5L19.5 6.5" },
    .{ "close", "M6 6L18 18M18 6L6 18" },
    .{ "plus", "M12 5V19M5 12H19" },
    .{ "trash", "M4 7H20M9 7V4H15V7M6 7L7 20H17L18 7M10 11V16M14 11V16" },
    .{ "switch", "M7 15L12 20L17 15M7 9L12 4L17 9" },
    .{ "maximize", "M14 4H20V10M20 4L13.5 10.5M10 20H4V14M4 20L10.5 13.5" },
    .{ "minimize", "M4 14H10V20M10 14L4 20M20 10H14V4M14 10L20 4" },
    .{
        "stop",
        "<svg viewBox=\"0 0 24 24\" fill=\"currentColor\">" ++
            "<rect x=\"4.5\" y=\"4.5\" width=\"15\" height=\"15\" rx=\"2.5\"/></svg>",
    },
    .{ "background", "M9 6L15 12L9 18L3 12ZM15 6L21 12L15 18" },
    .{ "open", "M14 4H20V10M10 14L20 4M19 14v5a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h5" },
    .{ "terminal", "M4 17L10 11L4 5M12 19H20" },
    .{
        "file",
        svg24(
            "<path d=\"M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z\"/>" ++
                "<path d=\"M14 2v6h6\"/>",
        ),
    },
    .{
        "file-plus",
        svg24(
            "<path d=\"M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z\"/>" ++
                "<path d=\"M14 2v6h6M12 18v-6M9 15h6\"/>",
        ),
    },
    .{ "pencil", "M17 3a2.83 2.83 0 1 1 4 4L7.5 20.5L2 22l1.5-5.5Z" },
    .{ "code", "M16 18l6-6-6-6M8 6l-6 6 6 6" },
    .{
        "folder",
        "M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9" ++
            "A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z",
    },
    .{
        "eye",
        svg24(
            "<path d=\"M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7-10-7-10-7Z\"/>" ++
                "<circle cx=\"12\" cy=\"12\" r=\"3\"/>",
        ),
    },
    .{ "book", "M4 19.5v-15A2.5 2.5 0 0 1 6.5 2H20v20H6.5a2.5 2.5 0 0 1 0-5H20" },
    .{
        "bot",
        svg24(
            "<path d=\"M12 8V4H8\"/><rect x=\"4\" y=\"8\" width=\"16\" height=\"12\" rx=\"2\"/>" ++
                "<path d=\"M2 14h2M20 14h2M9 13v2M15 13v2\"/>",
        ),
    },
    .{ "clock", svg24("<circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M12 7v5l3 2\"/>") },
    .{ "search", svg24At(6, "<circle cx=\"11\" cy=\"11\" r=\"7\"/><path d=\"M20 20l-4.2-4.2\"/>") },
    .{
        "globe",
        svg24(
            "<circle cx=\"12\" cy=\"12\" r=\"9\"/>" ++
                "<path d=\"M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18\"/>",
        ),
    },
    .{
        "database",
        svg24(
            "<ellipse cx=\"12\" cy=\"5\" rx=\"8\" ry=\"3\"/>" ++
                "<path d=\"M4 5v14a8 3 0 0 0 16 0V5M4 12a8 3 0 0 0 16 0\"/>",
        ),
    },
    .{ "cloud", "M17.5 19H9a5 5 0 0 1-.5-9.97A7 7 0 0 1 21 12a4 4 0 0 1-3.5 7Z" },
    .{
        "git",
        svg24(
            "<circle cx=\"6\" cy=\"6\" r=\"3\"/><circle cx=\"18\" cy=\"6\" r=\"3\"/>" ++
                "<circle cx=\"6\" cy=\"18\" r=\"3\"/><path d=\"M6 9v6M18 9a6 6 0 0 1-6 6H9\"/>",
        ),
    },
    .{
        "wrench",
        "M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.77-3.77" ++
            "a6 6 0 0 1-7.94 7.94l-6.91 6.91a2.12 2.12 0 0 1-3-3l6.91-6.91a6 6 0 0 1 7.94-7.94Z",
    },
    .{ "play", "M6 4l14 8-14 8Z" },
    .{ "spark", "M12 2l2.4 7.6L22 12l-7.6 2.4L12 22l-2.4-7.6L2 12l7.6-2.4Z" },
    .{ "bell", "M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9M13.73 21a2 2 0 0 1-3.46 0" },
    .{ "info", svg24("<circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M12 16v-4M12 8h.01\"/>") },
    .{
        "warning",
        svg24(
            "<path d=\"M10.3 3.9L1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0Z\"/>" ++
                "<path d=\"M12 9v4M12 17h.01\"/>",
        ),
    },
    .{ "error", svg24("<circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M15 9l-6 6M9 9l6 6\"/>") },
    .{ "arrow-up", "M12 19V5M5 12l7-7 7 7" },
    .{ "arrow-down", "M12 5v14M19 12l-7 7-7-7" },
    .{
        "dot-filled",
        "<svg viewBox=\"0 0 12 12\" fill=\"currentColor\">" ++
            "<circle cx=\"6\" cy=\"6\" r=\"5.5\"/></svg>",
    },
    .{
        "dot-hollow",
        "<svg viewBox=\"0 0 12 12\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.3\">" ++
            "<circle cx=\"6\" cy=\"6\" r=\"4.85\"/></svg>",
    },
    .{
        "dot-ring",
        "<svg viewBox=\"0 0 12 12\">" ++
            "<circle cx=\"6\" cy=\"6\" r=\"4.85\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.3\"/>" ++
            "<circle cx=\"6\" cy=\"6\" r=\"2.4\" fill=\"currentColor\"/></svg>",
    },
    .{ "dot-dashed", dot_dashed_svg },
    .{ "dot-dashed-0", dot_dashed_frames[0] },
    .{ "dot-dashed-1", dot_dashed_frames[1] },
    .{ "dot-dashed-2", dot_dashed_frames[2] },
    .{ "dot-dashed-3", dot_dashed_frames[3] },
    .{ "dot-dashed-4", dot_dashed_frames[4] },
    .{ "dot-dashed-5", dot_dashed_frames[5] },
    .{ "dot-dashed-6", dot_dashed_frames[6] },
    .{ "dot-dashed-7", dot_dashed_frames[7] },
    .{ "dot-dashed-8", dot_dashed_frames[8] },
    .{ "dot-dashed-9", dot_dashed_frames[9] },
    .{ "dot-dashed-10", dot_dashed_frames[10] },
    .{ "dot-dashed-11", dot_dashed_frames[11] },
    .{
        "chevron-right",
        "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" " ++
            "stroke-width=\"2.2\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++
            "<path d=\"M2.5 5.5L9.5 12L2.5 18.5\"/></svg>",
    },
    .{
        "chevron-down",
        "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" " ++
            "stroke-width=\"2.2\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++
            "<path d=\"M1 8.5L6 14.5L11 8.5\"/></svg>",
    },
    .{ "checkbox-empty", svg24("<rect x=\"4\" y=\"4\" width=\"16\" height=\"16\" rx=\"3\"/>") },
    .{
        "checkbox-checked",
        svg24(
            "<rect x=\"4\" y=\"4\" width=\"16\" height=\"16\" rx=\"3\"/>" ++
                "<path d=\"M8 12.5L11 15.5L16.5 9\"/>",
        ),
    },
    .{
        "pill-left",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M12 0A12 12 0 0 0 12 24Z\"/></svg>",
    },
    .{
        "pill-right",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M0 0A12 12 0 0 1 0 24Z\"/></svg>",
    },
    .{
        "split-right",
        "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" " ++
            "stroke-width=\"1.8\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++
            "<rect x=\"3\" y=\"4\" width=\"18\" height=\"16\" rx=\"2\"/>" ++
            "<path d=\"M12 4v16\"/></svg>",
    },
    .{
        "split-down",
        "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" " ++
            "stroke-width=\"1.8\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++
            "<rect x=\"3\" y=\"4\" width=\"18\" height=\"16\" rx=\"2\"/>" ++
            "<path d=\"M3 12h18\"/></svg>",
    },
    .{
        "corner-top-left",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M12 0A12 12 0 0 0 0 12V24H12Z\"/></svg>",
    },
    .{
        "corner-top-right",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M0 0A12 12 0 0 1 12 12V24H0Z\"/></svg>",
    },
    .{
        "corner-bottom-left",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M12 24A12 12 0 0 1 0 12V0H12Z\"/></svg>",
    },
    .{
        "corner-bottom-right",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M0 24A12 12 0 0 0 12 12V0H0Z\"/></svg>",
    },
    .{
        "scroll-single",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"4\" y=\"2\" width=\"4\" height=\"20\" rx=\"2\"/></svg>",
    },
    .{
        "scroll-top",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M4 24V4A2 2 0 0 1 8 4V24Z\"/></svg>",
    },
    .{
        "scroll-mid",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"4\" y=\"0\" width=\"4\" height=\"24\"/></svg>",
    },
    .{
        "scroll-bottom",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M4 0V20A2 2 0 0 0 8 20V0Z\"/></svg>",
    },
    .{
        "scroll-wide-single",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"2.5\" y=\"2\" width=\"7\" height=\"20\" rx=\"3.5\"/></svg>",
    },
    .{
        "scroll-wide-top",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M2.5 24V5.5A3.5 3.5 0 0 1 9.5 5.5V24Z\"/></svg>",
    },
    .{
        "scroll-wide-mid",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"2.5\" y=\"0\" width=\"7\" height=\"24\"/></svg>",
    },
    .{
        "scroll-wide-bottom",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<path d=\"M2.5 0V18.5A3.5 3.5 0 0 0 9.5 18.5V0Z\"/></svg>",
    },
    .{ "key-ctrl", "M5 14.5L12 7.5L19 14.5" },
    .{ "key-alt", "M3.5 7H8.5L15.5 17H20.5M14 7H20.5" },
    .{ "key-shift", "M12 4L4.5 12H9V19.5H15V12H19.5Z" },
    .{ "key-cmd", "M15 6v12a3 3 0 1 0 3-3H6a3 3 0 1 0 3 3V6a3 3 0 1 0-3 3h12a3 3 0 1 0-3-3" },
    .{ "key-enter", "M19 6v5a4 4 0 0 1-4 4H5M9.5 10.5L5 15L9.5 19.5" },
    .{
        "key-esc",
        svg24(
            "<path d=\"M12 4a8 8 0 1 1-8 8\"/>" ++
                "<path d=\"M4.5 4.5L11.5 11.5M4.5 9.5V4.5H9.5\"/>",
        ),
    },
    .{ "key-tab", "M4 12H16M11.5 7.5L16 12L11.5 16.5M20 6V18" },
    .{
        "key-backspace",
        svg24(
            "<path d=\"M21 6H9.5L4 12L9.5 18H21Z\"/>" ++
                "<path d=\"M12.5 9.5L17.5 14.5M17.5 9.5L12.5 14.5\"/>",
        ),
    },
    .{
        "key-delete",
        svg24(
            "<path d=\"M3 6H14.5L20 12L14.5 18H3Z\"/>" ++
                "<path d=\"M6.5 9.5L11.5 14.5M11.5 9.5L6.5 14.5\"/>",
        ),
    },
    .{ "key-up", "M12 19V5M6.5 10.5L12 5L17.5 10.5" },
    .{ "key-down", "M12 5V19M6.5 13.5L12 19L17.5 13.5" },
    .{ "key-left", "M19 12H5M10.5 6.5L5 12L10.5 17.5" },
    .{ "key-right", "M5 12H19M13.5 6.5L19 12L13.5 17.5" },
    .{ "key-pageup", "M12 19V5M6.5 10.5L12 5L17.5 10.5M8 14.5H16M8 18.5H16" },
    .{ "key-pagedown", "M12 5V19M6.5 13.5L12 19L17.5 13.5M8 5.5H16M8 9.5H16" },
    .{ "key-home", "M18 18L6 6M6 15V6H15" },
    .{ "key-end", "M6 6L18 18M18 9V18H9" },
    .{ "key-space", "M4 13V17H20V13" },
});

fn effectiveCell(cell: vxfw.Size) vxfw.Size {
    if (cell.width == 0 or cell.height == 0) return default_cell;
    return .{
        .width = @max(cell.width, min_cell_w),
        .height = @max(cell.height, min_cell_h),
    };
}

pub fn colorToRgb(color: vaxis.Color, palette: *const vaxis.Palette) [3]u8 {
    if (palette.resolve(color, .fg)) |rgb| return rgb;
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

const testing = std.testing;

test "resolve caches named built-ins, supports overrides, and transmits on send" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &fixture.vx;

    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };

    const term = (try cache.resolve("terminal", .{ .rgb = .{ 0x80, 0xc0, 0xff } }, &palette, cell)).?;
    const same = (try cache.resolve("terminal", .{ .rgb = .{ 0x80, 0xc0, 0xff } }, &palette, cell)).?;
    try testing.expectEqual(term.id, same.id);
    try testing.expectEqual(icon_cols, term.cols);
    try testing.expectEqual(@as(?Placement, null), try cache.resolve("unknown-icon", .default, &palette, cell));

    const cells = [_]u32{term.id};
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expect(std.mem.find(u8, out.written(), "f=32,s=20,v=20") != null);

    out.clearRetainingCapacity();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expectEqual(@as(usize, 0), out.written().len);

    try testing.expect(try cache.configure(true, &.{
        .{ .name = "terminal", .source = null },
        .{ .name = "custom", .source = "M4 4L20 20" },
    }));
    try testing.expectEqual(@as(?Placement, null), try cache.resolve("terminal", .default, &palette, cell));
    const custom = (try cache.resolve("custom", .default, &palette, cell)).?;
    try testing.expect(custom.id != term.id);

    try testing.expect(try cache.configure(false, &.{}));
    try testing.expectEqual(@as(?Placement, null), try cache.resolve("copy", .default, &palette, cell));
}

test "clearing the icon cache reserves fresh ids from vaxis and frees retired uploads" {
    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    var vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    defer vx.deinit(testing.allocator, &out.writer);
    vx.caps.kitty_graphics = true;

    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &vx;
    try vx.resize(testing.allocator, &out.writer, .{ .rows = 1, .cols = 1, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(&out.writer);
    const palette: vaxis.Palette = .{};
    const cell1: vxfw.Size = .{ .width = 10, .height = 20 };
    const cell2: vxfw.Size = .{ .width = 12, .height = 24 };

    const dot = (try cache.resolveCols("dot-filled", 1, .default, &palette, cell1)).?;
    const dot_cells = [_]u32{dot.id};
    try vx.screen.addImage(.{ .img_id = dot_cells[0] });
    try cache.send(&vx, &out.writer, vx.missingImages());
    try testing.expect(std.mem.find(u8, out.written(), "f=32") != null);

    out.clearRetainingCapacity();
    const gen0 = cache.generation;
    const pill = (try cache.resolveBleed("pill-right", 1, .default, &palette, cell2)).?;
    try testing.expect(cache.generation != gen0);
    try testing.expect(pill.id != dot.id);

    try cache.send(&vx, &out.writer, vx.missingImages());
    vx.screen.clear();
    try vx.render(&out.writer);
    const want_del = try testing.allocator.print("\x1b_Ga=d,d=I,i={d},q=1\x1b\\", .{dot.id});
    defer testing.allocator.free(want_del);
    try testing.expectEqual(1, std.mem.count(u8, out.written(), want_del));
}

test "all built-in icon definitions rasterize without error" {
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    for (builtins.keys()) |name| {
        const placed = try cache.resolve(name, .{ .rgb = .{ 0xe0, 0xe0, 0xe0 } }, &palette, cell);
        try testing.expect(placed != null);
    }
}

test "resolvePulse caches one native animated dot distinct from static dots" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &fixture.vx;
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const color: vaxis.Color = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } };

    try testing.expectEqual(@as(?Placement, null), try cache.resolvePulse("dot-filled", 1400, color, &palette, cell));

    cache.native_animation = true;
    const static_dot = (try cache.resolveCols("dot-filled", 1, color, &palette, cell)).?;
    const first = (try cache.resolvePulse("dot-filled", 1400, color, &palette, cell)).?;
    const again = (try cache.resolvePulse("dot-filled", 1400, color, &palette, cell)).?;
    try testing.expectEqual(@as(u16, 1), first.cols);
    try testing.expectEqual(@as(u16, 1), first.rows);
    try testing.expectEqual(first.id, again.id);
    try testing.expect(first.id != static_dot.id);
    try testing.expectEqual(static_dot.id, (try cache.resolveCols("dot-filled", 1, color, &palette, cell)).?.id);

    const cells = [_]u32{first.id};
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "a=a,") != null);

    try testing.expect(try cache.configure(false, &.{}));
    try testing.expectEqual(@as(?Placement, null), try cache.resolvePulse("dot-filled", 1400, color, &palette, cell));
}

test "resolveRotate caches a native rotating dashed ring and cycles static frames without native animation" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &fixture.vx;
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const color: vaxis.Color = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } };

    try testing.expectEqualStrings("dot-dashed", rotateIconName("\u{25cc}") orelse "");
    try testing.expectEqual(@as(?[]const u8, null), rotateIconName("\u{25cf}"));
    try testing.expectEqual(@as(u16, 33), rotateGapMs("dot-dashed", 2400));

    const f0 = (try cache.resolveRotate("dot-dashed", 2400, 0, color, &palette, cell)).?;
    const f1 = (try cache.resolveRotate("dot-dashed", 2400, 33, color, &palette, cell)).?;
    const f12 = (try cache.resolveRotate("dot-dashed", 2400, 33 * 12, color, &palette, cell)).?;
    try testing.expectEqual(@as(u16, 1), f0.cols);
    try testing.expect(f0.id != f1.id);
    try testing.expectEqual(f0.id, f12.id);

    cache.native_animation = true;
    const static_dot = (try cache.resolveCols("dot-dashed", 1, color, &palette, cell)).?;
    const anim = (try cache.resolveRotate("dot-dashed", 2400, 0, color, &palette, cell)).?;
    const again = (try cache.resolveRotate("dot-dashed", 2400, 200, color, &palette, cell)).?;
    try testing.expectEqual(anim.id, again.id);
    try testing.expect(anim.id != static_dot.id);
    try testing.expect(cache.isAnimatedImage(anim.id));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const cells = [_]u32{anim.id};
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expectEqual(dot_dashed_frame_count - 1, std.mem.count(u8, out.written(), "a=f,"));
    try testing.expect(std.mem.find(u8, out.written(), "a=a,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "z=33") != null);
}

test "the terminal animates a ring that fills and empties once in each period" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &fixture.vx;
    cache.native_animation = true;
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const color: vaxis.Color = .{ .rgb = .{ 0x88, 0xc0, 0xd0 } };

    const name = rotateIconName("\u{25d4}").?;
    const first = (try cache.resolveRotate(name, 2000, 0, color, &palette, cell)).?;
    const later = (try cache.resolveRotate(name, 2000, 1000, color, &palette, cell)).?;
    try testing.expectEqual(first.id, later.id);
    const dashed = (try cache.resolveRotate("dot-dashed", 2000, 0, color, &palette, cell)).?;
    try testing.expect(dashed.id != first.id);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const cells = [_]u32{first.id};
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expectEqual(ring_anim_frame_count - 1, std.mem.count(u8, out.written(), "a=f,"));
    try testing.expect(std.mem.find(u8, out.written(), "z=42") != null);
}

test "resolveTransition uploads a one-shot variable-gap animation and replays on new trigger" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &fixture.vx;
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const idle_color: vaxis.Color = .{ .rgb = .{ 0x80, 0x90, 0xa0 } };
    const check_color: vaxis.Color = .{ .rgb = .{ 0x40, 0xd0, 0x70 } };

    try testing.expectEqual(
        @as(?Placement, null),
        try cache.resolveTransition("copy", "check", idle_color, check_color, &palette, cell, 1),
    );

    cache.native_animation = true;
    const first = (try cache.resolveTransition("copy", "check", idle_color, check_color, &palette, cell, 1)).?;
    try testing.expectEqual(icon_cols, first.cols);
    try testing.expectEqual(@as(u16, 1), first.rows);
    try testing.expect(cache.isAnimatedImage(first.id));

    const cells = [_]u32{first.id};
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "z=1200") != null);
    try testing.expect(std.mem.find(u8, out.written(), "s=3,v=2") != null);

    out.clearRetainingCapacity();
    const same = (try cache.resolveTransition("copy", "check", idle_color, check_color, &palette, cell, 1)).?;
    try testing.expectEqual(first.id, same.id);
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expectEqualStrings("", out.written());

    const replay = (try cache.resolveTransition("copy", "check", idle_color, check_color, &palette, cell, 2)).?;
    try testing.expectEqual(first.id, replay.id);
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") == null);
    try testing.expect(std.mem.find(u8, out.written(), "s=3,v=2,c=1") != null);
}

test "full-bleed uniform tiles collapse to 1D pixel strips on transmit" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &fixture.vx;
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };

    const vert = (try cache.resolveBleed("scroll-mid", 1, .default, &palette, cell)).?;
    const cap = (try cache.resolveBleed("scroll-top", 1, .default, &palette, cell)).?;
    const cells = [_]u32{ vert.id, cap.id };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expect(std.mem.find(u8, out.written(), "f=32,s=10,v=1,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "f=32,s=10,v=20,") != null);
}

test "icons free heap pixel buffers after upload and lazily re-rasterize after markImagesMissing" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &fixture.vx;
    cache.native_animation = true;
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const color: vaxis.Color = .{ .rgb = .{ 0x80, 0xc0, 0xff } };

    const spin = (try cache.resolveSpinner(80, 0, color, &palette, cell)).?;
    try testing.expect(cache.isAnimatedImage(spin.id));

    const cells = [_]u32{spin.id};
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expect(out.written().len > 0);
    try testing.expectEqual(@as(usize, 0), cache.retainedPixelBytes());
    try testing.expect(cache.isAnimatedImage(spin.id));

    out.clearRetainingCapacity();
    fixture.vx.markImagesMissing();
    try cache.send(&fixture.vx, &out.writer, try fixture.show(&cells));
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "a=a,") != null);
    try testing.expectEqual(@as(usize, 0), cache.retainedPixelBytes());
}

test "resolveSpinner keeps regular size while resolveSpinnerRows uses compact bar size" {
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 12, .height = 24 };
    const color: vaxis.Color = .{ .rgb = .{ 0x80, 0xc0, 0xff } };

    const regular_src = builtinSource("spinner-0") orelse return error.TestUnexpectedResult;
    const compact_src = builtinSource("spinner-compact-0") orelse return error.TestUnexpectedResult;
    const rgb: [3]u8 = .{ 0x80, 0xc0, 0xff };
    const regular_px = (try svg.rasterizeFitRgba(
        testing.allocator,
        regular_src,
        rgb,
        cell.width * 2,
        cell.height,
        .padded,
    )) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(regular_px.pixels);
    const compact_px = (try svg.rasterizeFitRgba(
        testing.allocator,
        compact_src,
        rgb,
        cell.width * 2,
        cell.height,
        .padded,
    )) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(compact_px.pixels);
    const rb = alphaBounds(regular_px);
    const cb = alphaBounds(compact_px);
    try testing.expect(rb.width > cb.width);
    try testing.expect(rb.height > cb.height);

    const cycled_regular = (try cache.resolveSpinner(80, 0, color, &palette, cell)).?;
    const cycled_compact = (try cache.resolveSpinnerRows(80, 0, 1, color, &palette, cell)).?;
    try testing.expect(cycled_regular.id != cycled_compact.id);

    cache.native_animation = true;
    const native_regular = (try cache.resolveSpinner(80, 0, color, &palette, cell)).?;
    const native_compact = (try cache.resolveSpinnerRows(80, 0, 1, color, &palette, cell)).?;
    try testing.expect(native_regular.id != native_compact.id);
}

test "a spinner with an unusable frame has no animation" {
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 12, .height = 24 };
    for ([_]?[]const u8{ null, "<not-svg/>" }) |source| {
        var cache: Icons = .init(testing.allocator);
        defer cache.deinit();
        cache.native_animation = true;
        _ = try cache.configure(true, &.{.{ .name = "spinner-3", .source = source }});
        try testing.expectEqual(null, try cache.resolveSpinner(80, 0, .{ .rgb = .{ 1, 2, 3 } }, &palette, cell));
    }
}

test "horizontal context pill icons rasterize monotonically from left to right without colliding with pill endcaps" {
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    const palette: vaxis.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };

    try testing.expectEqualStrings("pill-0", pillName(0));
    try testing.expectEqualStrings("pill-0", pillName(-5));
    try testing.expectEqualStrings("pill-0", pillName(std.math.nan(f64)));
    try testing.expectEqualStrings("pill-1", pillName(0.5));
    try testing.expectEqualStrings("pill-10", pillName(50));
    try testing.expectEqualStrings("pill-20", pillName(100));
    try testing.expectEqualStrings("pill-20", pillName(150));

    try testing.expectEqualStrings("dot-hollow", pulseIconName("\u{25cb}") orelse "");
    try testing.expectEqualStrings("dot-ring", pulseIconName("\u{25c9}") orelse "");
    try testing.expectEqualStrings("dot-dashed", pulseIconName("\u{25cc}") orelse "");
    const filled_src = builtinSource("dot-filled") orelse return error.TestUnexpectedResult;
    const dot_rgb: [3]u8 = .{ 0x88, 0xc0, 0xd0 };
    for ([_]vxfw.Size{ .{ .width = 10, .height = 20 }, .{ .width = 20, .height = 40 } }) |sz| {
        const filled = (try svg.rasterizeFitRgba(
            testing.allocator,
            filled_src,
            dot_rgb,
            sz.width,
            sz.height,
            .contain,
        )) orelse return error.TestUnexpectedResult;
        defer testing.allocator.free(filled.pixels);
        const fb = alphaBounds(filled);
        for ([_][]const u8{ "dot-hollow", "dot-ring", "dot-dashed" }) |other_name| {
            const other_src = builtinSource(other_name) orelse return error.TestUnexpectedResult;
            const other = (try svg.rasterizeFitRgba(
                testing.allocator,
                other_src,
                dot_rgb,
                sz.width,
                sz.height,
                .contain,
            )) orelse return error.TestUnexpectedResult;
            defer testing.allocator.free(other.pixels);
            const ob = alphaBounds(other);
            try testing.expect(@abs(@as(isize, @intCast(fb.width)) - @as(isize, @intCast(ob.width))) <= 1);
            try testing.expect(@abs(@as(isize, @intCast(fb.height)) - @as(isize, @intCast(ob.height))) <= 1);
        }
    }

    try testing.expectEqualStrings("\u{2500}\u{2500}\u{2500}\u{2500}", pillFallback(0));
    try testing.expectEqualStrings("\u{2501}\u{2500}\u{2500}\u{2500}", pillFallback(10));
    try testing.expectEqualStrings("\u{2501}\u{2501}\u{2500}\u{2500}", pillFallback(50));
    try testing.expectEqualStrings("\u{2501}\u{2501}\u{2501}\u{2501}", pillFallback(100));

    try testing.expectEqualStrings("ring-0", ringName(0));
    try testing.expectEqualStrings("ring-6", ringName(50));
    try testing.expectEqualStrings("ring-12", ringName(100));
    try testing.expectEqual(icon_cols, defaultCols("ring-6"));
    try testing.expect(builtinSource("ring-6") != null);

    try testing.expectEqual(pill_cols, defaultCols("pill-0"));
    try testing.expectEqual(pill_cols, defaultCols("pill-20"));
    try testing.expectEqual(icon_cols, defaultCols("pill-left"));
    try testing.expectEqual(icon_cols, defaultCols("pill-right"));
    try testing.expect(builtinSource("pill-left") != null);
    try testing.expect(builtinSource("pill-right") != null);
    try testing.expectEqual(@as(?[]const u8, null), builtinSource("pill-21"));

    const rgb: [3]u8 = .{ 0xe0, 0xe0, 0xe0 };
    const px_w = cell.width * pill_cols;
    const px_h = cell.height;
    var prev_sum: u64 = 0;
    for (0..pill_steps + 1) |step| {
        const name = try testing.allocator.print("pill-{d}", .{step});
        defer testing.allocator.free(name);
        const placed = (try cache.resolve(name, .{ .rgb = rgb }, &palette, cell)) orelse
            return error.TestUnexpectedResult;
        try testing.expectEqual(pill_cols, placed.cols);
        const src = builtinSource(name) orelse return error.TestUnexpectedResult;
        const raster = (try svg.rasterizeRgba(testing.allocator, src, rgb, px_w, px_h)) orelse
            return error.TestUnexpectedResult;
        defer testing.allocator.free(raster.pixels);

        var sum: u64 = 0;
        var left_half: u64 = 0;
        var right_half: u64 = 0;
        for (0..raster.height) |y| {
            for (0..raster.width) |x| {
                const alpha = raster.pixels[(y * raster.width + x) * 4 + 3];
                sum += alpha;
                if (x < raster.width / 2) left_half += alpha else right_half += alpha;
            }
        }
        try testing.expect(sum > 0);
        if (step > 0) try testing.expect(sum > prev_sum);
        if (step > 0 and step < pill_steps) try testing.expect(left_half > right_half);
        prev_sum = sum;
    }
}

fn alphaBounds(raster: svg.Raster) struct { width: u16, height: u16 } {
    var min_x: u16 = raster.width;
    var max_x: u16 = 0;
    var min_y: u16 = raster.height;
    var max_y: u16 = 0;
    for (0..raster.height) |y| {
        for (0..raster.width) |x| {
            if (raster.pixels[(y * raster.width + x) * 4 + 3] == 0) continue;
            min_x = @min(min_x, @as(u16, @intCast(x)));
            max_x = @max(max_x, @as(u16, @intCast(x)));
            min_y = @min(min_y, @as(u16, @intCast(y)));
            max_y = @max(max_y, @as(u16, @intCast(y)));
        }
    }
    return .{ .width = max_x - min_x + 1, .height = max_y - min_y + 1 };
}

test "Icons.deinit releases active and retired image ids in vaxis" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();

    var id: u32 = 0;
    {
        var cache: Icons = .init(testing.allocator);
        defer cache.deinit();
        cache.ids.vx = &fixture.vx;
        const palette: vaxis.Palette = .{};
        const placed = (try cache.resolve("check", .default, &palette, .{ .width = 10, .height = 20 })).?;
        id = placed.id;
        const cells = [_]u32{id};
        try testing.expectEqual(@as(usize, 1), (try fixture.show(&cells)).len);
    }
    const cells = [_]u32{id};
    try testing.expectEqual(@as(usize, 0), (try fixture.show(&cells)).len);
}

test "a border cell is transparent outside the box and has the fill color inside" {
    var icons: Icons = .init(testing.allocator);
    defer icons.deinit();
    const line = [3]u8{ 200, 100, 50 };
    const fill = [3]u8{ 10, 20, 30 };
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const last = cell.width - 1;
    for ([_]struct { BorderPart, u16, u16 }{
        .{ .left, 0, last },
        .{ .right, last, 0 },
        .{ .divider_left, 0, last },
        .{ .divider_right, last, 0 },
    }) |case| {
        const part, const outside, const inside = case;
        const placed = (try icons.resolveBorder(part, line, fill, cell)).?;
        const pixels = for (icons.entries.items) |entry| {
            if (entry.id == placed.id) break entry.rgba;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u8, 0), pixels[outside * 4 + 3]);
        try testing.expectEqualSlices(u8, &(fill ++ [1]u8{255}), pixels[inside * 4 ..][0..4]);
        const middle = 4 * 4;
        try testing.expectEqualSlices(u8, &(line ++ [1]u8{255}), pixels[middle..][0..4]);
        const again = (try icons.resolveBorder(part, line, fill, cell)).?;
        try testing.expectEqual(placed.id, again.id);
    }

    const tr = (try icons.resolveBorder(.top_right, line, fill, cell)).?;
    const tr_pixels = for (icons.entries.items) |entry| {
        if (entry.id == tr.id) break entry.rgba;
    } else return error.TestUnexpectedResult;
    const mid_row = 9;
    try testing.expect(tr_pixels[(mid_row * cell.width) * 4 + 3] >= 250);
    try testing.expectEqual(@as(u8, 0), tr_pixels[(cell.width - 1) * 4 + 3]);

    const huge = (try icons.resolveBorder(.top, line, fill, .{ .width = 500, .height = 500 })).?;
    const huge_entry = for (icons.entries.items) |entry| {
        if (entry.id == huge.id) break entry;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(max_canvas_px, huge_entry.px_w);
    try testing.expectEqual(max_canvas_px, huge_entry.px_h);

    icons.enabled = false;
    try testing.expectEqual(@as(?Placement, null), try icons.resolveBorder(.left, line, fill, cell));
}

test "a border cell re-rasterizes and uploads after its pixel buffer is released" {
    var fixture: images.TestTerminal = undefined;
    try fixture.init(testing.io);
    defer fixture.deinit();
    var icons: Icons = .init(testing.allocator);
    defer icons.deinit();
    icons.ids.vx = &fixture.vx;

    const line = [3]u8{ 200, 100, 50 };
    const fill = [3]u8{ 10, 20, 30 };
    const placed = (try icons.resolveBorder(.top_left, line, fill, .{ .width = 10, .height = 20 })).?;
    try testing.expect(!icons.isAnimatedImage(placed.id));

    var drop_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer drop_buf.deinit();
    try icons.send(&fixture.vx, &drop_buf.writer, &.{});
    try testing.expectEqual(@as(usize, 0), icons.retainedPixelBytes());
    try testing.expect(!fixture.vx.hasImage(placed.id));

    var upload_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer upload_buf.deinit();
    try icons.send(&fixture.vx, &upload_buf.writer, &.{placed.id});
    try testing.expect(fixture.vx.hasImage(placed.id));
    try testing.expect(upload_buf.written().len > 0);
}

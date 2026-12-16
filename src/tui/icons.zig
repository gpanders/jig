//! Named vector UI icons rasterized from SVG with z2d and uploaded via the
//! kitty graphics protocol as straight-alpha RGBA images.

const std = @import("std");
const vaxis = @import("vaxis");

const images = @import("images.zig");
const ui_spinner = @import("spinner.zig");
const svg = @import("svg.zig");

const Allocator = std.mem.Allocator;
const vxfw = vaxis.vxfw;

/// Default number of terminal columns occupied by one UI icon.
pub const icon_cols: u16 = 2;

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
};

const Key = struct {
    name: []u8,
    rgb: [3]u8,
    to_name: []u8 = &.{},
    to_rgb: [3]u8 = .{ 0, 0, 0 },
    width: u16,
    height: u16,
    bleed: bool = false,

    fn matches(self: Key, name: []const u8, rgb: [3]u8, width: u16, height: u16, bleed: bool) bool {
        return self.to_name.len == 0 and
            self.width == width and
            self.height == height and
            self.bleed == bleed and
            std.mem.eql(u8, &self.rgb, &rgb) and
            std.mem.eql(u8, self.name, name);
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
            !self.bleed and
            std.mem.eql(u8, &self.rgb, &from_rgb) and
            std.mem.eql(u8, &self.to_rgb, &to_rgb) and
            std.mem.eql(u8, self.name, from_name) and
            std.mem.eql(u8, self.to_name, to_name);
    }
};

const Entry = struct {
    id: u32,
    key: Key,
    rgba_b64: []u8,
    extra_frames: [][]u8 = &.{},
    extra_gaps: []u16 = &.{},
    gap_ms: u16 = 0,
    loops: u32 = 1,
    replay_seq: u32 = 0,
    replay_pending: bool = false,
    uploaded: bool = false,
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
    retired_ids: std.ArrayList(u32) = .empty,
    cell_size: vxfw.Size = .{},
    generation: u32 = 0,
    pending_uploads: usize = 0,
    pending_replays: usize = 0,

    pub fn init(gpa: Allocator) Icons {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Icons) void {
        self.clearEntries();
        self.entries.deinit(self.gpa);
        self.by_id.deinit(self.gpa);
        self.retired_ids.deinit(self.gpa);
        self.clearOverrides();
        self.overrides.deinit(self.gpa);
        self.* = undefined;
    }

    fn freeEntry(self: *Icons, entry: Entry) void {
        self.gpa.free(entry.key.name);
        if (entry.key.to_name.len > 0) self.gpa.free(entry.key.to_name);
        self.gpa.free(entry.rgba_b64);
        for (entry.extra_frames) |frame| self.gpa.free(frame);
        if (entry.extra_frames.len > 0) self.gpa.free(entry.extra_frames);
        if (entry.extra_gaps.len > 0) self.gpa.free(entry.extra_gaps);
    }

    fn clearEntries(self: *Icons) void {
        const dropped = self.entries.items.len;
        for (self.entries.items) |entry| {
            if (entry.uploaded) self.retired_ids.appendAssumeCapacity(entry.id);
            self.freeEntry(entry);
        }
        self.entries.clearRetainingCapacity();
        self.by_id.clearRetainingCapacity();
        self.pending_uploads = 0;
        self.pending_replays = 0;
        if (dropped > 0) self.generation +%= 1;
    }

    /// Reports whether `id` belongs to a cached native animated icon.
    pub fn isAnimatedImage(self: *const Icons, id: u32) bool {
        const index = self.by_id.get(id) orelse return false;
        return self.entries.items[index].extra_frames.len > 0;
    }

    /// Removes cached native animated icons and schedules uploaded ones for
    /// terminal deletion on the next `send`.
    pub fn retireAnimated(self: *Icons) void {
        var keep: usize = 0;
        var dropped: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.extra_frames.len > 0) {
                if (entry.uploaded) {
                    self.retired_ids.appendAssumeCapacity(entry.id);
                } else if (self.pending_uploads > 0) {
                    self.pending_uploads -= 1;
                }
                if (entry.replay_pending and self.pending_replays > 0) {
                    self.pending_replays -= 1;
                }
                self.freeEntry(entry);
                dropped += 1;
            } else {
                self.entries.items[keep] = entry;
                keep += 1;
            }
        }
        if (dropped == 0) return;
        self.entries.shrinkRetainingCapacity(keep);
        self.by_id.clearRetainingCapacity();
        for (self.entries.items, 0..) |entry, idx| {
            self.by_id.putAssumeCapacityNoClobber(entry.id, idx);
        }
        self.generation +%= 1;
    }

    fn appendEntry(self: *Icons, entry: Entry) Allocator.Error!void {
        const index = self.entries.items.len;
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        try self.by_id.ensureUnusedCapacity(self.gpa, 1);
        try self.retired_ids.ensureTotalCapacity(self.gpa, self.retired_ids.items.len + self.entries.items.len + 1);
        self.entries.appendAssumeCapacity(entry);
        self.by_id.putAssumeCapacityNoClobber(entry.id, index);
        self.pending_uploads += 1;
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

    /// Marks every cached icon as absent from the terminal so the next frame
    /// re-transmits visible icons.
    pub fn markMissing(self: *Icons) void {
        for (self.entries.items) |*entry| {
            entry.uploaded = false;
            entry.replay_pending = false;
        }
        self.pending_uploads = self.entries.items.len;
        self.pending_replays = 0;
    }

    /// Returns a cached or freshly rasterized icon placement sized to
    /// `icon_cols` columns, tinted with `color`.
    pub fn resolve(
        self: *Icons,
        name: []const u8,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveCols(name, icon_cols, color, palette, cell_size);
    }

    /// Returns a cached or freshly rasterized icon placement sized to `cols`
    /// terminal columns and 1 row, tinted with `color`.
    pub fn resolveCols(
        self: *Icons,
        name: []const u8,
        cols: u16,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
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
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveInner(name, icon_cols, rows, color, palette, cell_size, false);
    }

    /// Like `resolveCols`, but renders the SVG edge-to-edge without icon margin
    /// padding for continuous vertical accent bars and horizontal hairlines.
    pub fn resolveBleed(
        self: *Icons,
        name: []const u8,
        cols: u16,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveInner(name, cols, 1, color, palette, cell_size, true);
    }

    /// Like `resolveBleed`, sized to `cols` by `rows` terminal cells.
    pub fn resolveBleedRows(
        self: *Icons,
        name: []const u8,
        cols: u16,
        rows: u16,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveInner(name, cols, rows, color, palette, cell_size, true);
    }

    fn resolveInner(
        self: *Icons,
        name: []const u8,
        cols: u16,
        rows: u16,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
        bleed: bool,
    ) Allocator.Error!?Placement {
        if (cols == 0 or rows == 0) return null;
        const source = self.sourceFor(name) orelse return null;
        const cell = effectiveCell(cell_size);
        if (self.entries.items.len > 0 and
            (self.cell_size.width != cell.width or self.cell_size.height != cell.height))
        {
            self.clearEntries();
        }
        self.cell_size = cell;

        const px_w = @min(cell.width *| cols, max_canvas_px);
        const px_h = @min(cell.height *| rows, max_canvas_px);
        const rgb = colorToRgb(color, palette);
        for (self.entries.items) |entry| {
            if (entry.gap_ms == 0 and entry.key.matches(name, rgb, px_w, px_h, bleed)) {
                return .{ .id = entry.id, .cols = cols, .rows = rows };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }

        const rgba_b64 = (if (bleed)
            try svg.rasterizeFullBleedBase64(self.gpa, source, rgb, px_w, px_h)
        else
            try svg.rasterizeBase64(self.gpa, source, rgb, px_w, px_h)) orelse return null;
        errdefer self.gpa.free(rgba_b64);
        const name_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_copy);

        const id = self.ids.next();
        try self.appendEntry(.{
            .id = id,
            .key = .{ .name = name_copy, .rgb = rgb, .width = px_w, .height = px_h, .bleed = bleed },
            .rgba_b64 = rgba_b64,
        });
        return .{ .id = id, .cols = cols, .rows = rows };
    }

    /// Resolves a 2-column rotating vector spinner tinted with `color`.
    /// Uses one native kitty animated image when `native_animation` is true,
    /// and cycles cached static frames otherwise.
    pub fn resolveSpinner(
        self: *Icons,
        interval_ms: u16,
        now_ms: i64,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        return self.resolveSpinnerRows(interval_ms, now_ms, 1, color, palette, cell_size);
    }

    /// Like `resolveSpinner`, sized to `rows` terminal rows.
    pub fn resolveSpinnerRows(
        self: *Icons,
        interval_ms: u16,
        now_ms: i64,
        rows: u16,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        if (!self.enabled or rows == 0) return null;
        const effective_ms = spinnerStepMs(interval_ms);
        if (!self.native_animation) {
            return self.resolveRows(spinnerFrameName(effective_ms, now_ms), rows, color, palette, cell_size);
        }
        const cell = effectiveCell(cell_size);
        if (self.entries.items.len > 0 and
            (self.cell_size.width != cell.width or self.cell_size.height != cell.height))
        {
            self.clearEntries();
        }
        self.cell_size = cell;
        const px_w = @min(cell.width *| icon_cols, max_canvas_px);
        const px_h = @min(cell.height *| rows, max_canvas_px);
        const rgb = colorToRgb(color, palette);
        const anim_key = "spinner-anim";
        for (self.entries.items) |entry| {
            if (entry.gap_ms == effective_ms and entry.key.matches(anim_key, rgb, px_w, px_h, false)) {
                return .{ .id = entry.id, .cols = icon_cols, .rows = rows };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }
        const first_src = self.sourceFor(spinner_frame_names[0]) orelse return null;
        const first_b64 = (try svg.rasterizeBase64(self.gpa, first_src, rgb, px_w, px_h)) orelse return null;
        errdefer self.gpa.free(first_b64);
        const extras = try self.gpa.alloc([]u8, spinner_frame_count - 1);
        var built: usize = 0;
        errdefer {
            for (extras[0..built]) |frame| self.gpa.free(frame);
            self.gpa.free(extras);
        }
        for (spinner_frame_names[1..], 0..) |fname, i| {
            const src = self.sourceFor(fname) orelse return null;
            extras[i] = (try svg.rasterizeBase64(self.gpa, src, rgb, px_w, px_h)) orelse return null;
            built += 1;
        }
        const name_copy = try self.gpa.dupe(u8, anim_key);
        errdefer self.gpa.free(name_copy);
        const id = self.ids.next();
        try self.appendEntry(.{
            .id = id,
            .key = .{ .name = name_copy, .rgb = rgb, .width = px_w, .height = px_h, .bleed = false },
            .rgba_b64 = first_b64,
            .extra_frames = extras,
            .gap_ms = effective_ms,
        });
        return .{ .id = id, .cols = icon_cols, .rows = rows };
    }

    /// Resolves a 1-column native kitty animated pulsing vector icon tinted with
    /// `color`. Returns null when icons or native kitty animations are disabled,
    /// or when `name` has no source.
    pub fn resolvePulse(
        self: *Icons,
        name: []const u8,
        period_ms: u16,
        color: vaxis.Color,
        palette: *const ui_spinner.Palette,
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
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
    ) Allocator.Error!?Placement {
        if (!self.enabled or !self.native_animation or rows == 0) return null;
        const source = self.sourceFor(name) orelse return null;
        const cell = effectiveCell(cell_size);
        if (self.entries.items.len > 0 and
            (self.cell_size.width != cell.width or self.cell_size.height != cell.height))
        {
            self.clearEntries();
        }
        self.cell_size = cell;
        const px_w = @min(cell.width, max_canvas_px);
        const px_h = @min(cell.height *| rows, max_canvas_px);
        const rgb = colorToRgb(color, palette);
        const gap_ms = pulseGapMs(period_ms);
        for (self.entries.items) |entry| {
            if (entry.gap_ms == gap_ms and entry.key.matches(name, rgb, px_w, px_h, false)) {
                return .{ .id = entry.id, .cols = 1, .rows = rows };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }
        var factors: [pulse_frame_count]f64 = undefined;
        for (0..pulse_frame_count) |i| {
            const phase = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(pulse_frame_count));
            const wave = 0.5 + 0.5 * @cos(2.0 * std.math.pi * phase);
            factors[i] = 0.25 + 0.75 * wave;
        }
        const series = (try svg.rasterizeAlphaSeriesBase64(
            self.gpa,
            source,
            rgb,
            px_w,
            px_h,
            &factors,
        )) orelse return null;
        errdefer {
            self.gpa.free(series.first);
            for (series.extras) |frame| self.gpa.free(frame);
            self.gpa.free(series.extras);
        }
        const name_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_copy);
        const id = self.ids.next();
        try self.appendEntry(.{
            .id = id,
            .key = .{ .name = name_copy, .rgb = rgb, .width = px_w, .height = px_h, .bleed = false },
            .rgba_b64 = series.first,
            .extra_frames = series.extras,
            .gap_ms = gap_ms,
        });
        return .{ .id = id, .cols = 1, .rows = rows };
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

    const transition_gaps = [_]u16{ 1, 40, 40, 1200, 50, 50, 40 };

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
        palette: *const ui_spinner.Palette,
        cell_size: vxfw.Size,
        trigger_seq: u32,
    ) Allocator.Error!?Placement {
        if (!self.enabled or !self.native_animation) return null;
        const from_src = self.sourceFor(from_name) orelse return null;
        const to_src = self.sourceFor(to_name) orelse return null;
        const cell = effectiveCell(cell_size);
        if (self.entries.items.len > 0 and
            (self.cell_size.width != cell.width or self.cell_size.height != cell.height))
        {
            self.clearEntries();
        }
        self.cell_size = cell;
        const px_w = @min(cell.width *| icon_cols, max_canvas_px);
        const px_h = @min(cell.height, max_canvas_px);
        const from_rgb = colorToRgb(from_color, palette);
        const to_rgb = colorToRgb(to_color, palette);
        for (self.entries.items) |*entry| {
            if (entry.key.matchesTransition(from_name, from_rgb, to_name, to_rgb, px_w, px_h)) {
                if (trigger_seq != 0 and entry.replay_seq != trigger_seq) {
                    entry.replay_seq = trigger_seq;
                    if (entry.uploaded and !entry.replay_pending) {
                        entry.replay_pending = true;
                        self.pending_replays += 1;
                    }
                }
                return .{ .id = entry.id, .cols = icon_cols, .rows = 1 };
            }
        }
        if (self.entries.items.len >= max_entries) {
            self.clearEntries();
        }
        const series = (try svg.rasterizeTransitionBase64(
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
        const gaps_copy = try self.gpa.dupe(u16, transition_gaps[1..]);
        errdefer self.gpa.free(gaps_copy);
        const id = self.ids.next();
        try self.appendEntry(.{
            .id = id,
            .key = .{
                .name = from_copy,
                .rgb = from_rgb,
                .to_name = to_copy,
                .to_rgb = to_rgb,
                .width = px_w,
                .height = px_h,
                .bleed = false,
            },
            .rgba_b64 = series.first,
            .extra_frames = series.extras,
            .extra_gaps = gaps_copy,
            .gap_ms = transition_gaps[0],
            .loops = 2,
            .replay_seq = trigger_seq,
        });
        return .{ .id = id, .cols = icon_cols, .rows = 1 };
    }

    /// Transmits any cached icons placed in `cells` that the terminal lacks,
    /// and deletes previously uploaded icons evicted since the last frame.
    pub fn send(
        self: *Icons,
        vx: ?*vaxis.Vaxis,
        writer: *std.Io.Writer,
        cells: []const vaxis.Cell,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        if (self.retired_ids.items.len == 0 and self.pending_uploads == 0 and self.pending_replays == 0) return;
        if (self.retired_ids.items.len > 0) {
            for (self.retired_ids.items) |id| {
                try images.freeImage(vx, writer, id);
            }
            self.retired_ids.clearRetainingCapacity();
        }
        if (self.pending_uploads == 0 and self.pending_replays == 0) return;
        for (cells) |cell| {
            const placement = cell.image orelse continue;
            const index = self.by_id.get(placement.img_id) orelse continue;
            const entry = &self.entries.items[index];
            if (!entry.uploaded) {
                try images.transmitRgba(
                    vx,
                    self.gpa,
                    writer,
                    entry.id,
                    entry.key.width,
                    entry.key.height,
                    entry.rgba_b64,
                );
                if (entry.extra_frames.len > 0) {
                    for (entry.extra_frames, 0..) |frame_b64, i| {
                        const frame_gap = if (i < entry.extra_gaps.len) entry.extra_gaps[i] else entry.gap_ms;
                        try images.transmitFrame(
                            vx,
                            self.gpa,
                            writer,
                            entry.id,
                            entry.key.width,
                            entry.key.height,
                            frame_b64,
                            frame_gap,
                        );
                    }
                    try images.animate(vx, writer, entry.id, entry.gap_ms, entry.loops, false);
                }
                entry.uploaded = true;
                self.pending_uploads -= 1;
                if (entry.replay_pending) {
                    entry.replay_pending = false;
                    self.pending_replays -= 1;
                }
            } else if (entry.replay_pending) {
                if (entry.extra_frames.len > 0) {
                    try images.animate(vx, writer, entry.id, entry.gap_ms, entry.loops, true);
                }
                entry.replay_pending = false;
                self.pending_replays -= 1;
            }
            if (self.pending_uploads == 0 and self.pending_replays == 0) break;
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
/// swapping foreground and background when `style.reverse` is set and dimming
/// toward the terminal background when `style.dim` is set.
pub fn styleForeground(style: vaxis.Style, palette: *const ui_spinner.Palette) vaxis.Color {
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
    cache: *Icons,
    palette: *const ui_spinner.Palette,
    cell_size: vxfw.Size,
    surface: *vxfw.Surface,
    col: u16,
    top: usize,
    len: usize,
    style: vaxis.Style,
    wide: bool,
) Allocator.Error!bool {
    if (len == 0 or col >= surface.size.width) return false;
    const fg = styleForeground(style, palette);
    const single_name: []const u8 = if (wide) "scroll-wide-single" else "scroll-single";
    const top_name: []const u8 = if (wide) "scroll-wide-top" else "scroll-top";
    const mid_name: []const u8 = if (wide) "scroll-wide-mid" else "scroll-mid";
    const bot_name: []const u8 = if (wide) "scroll-wide-bottom" else "scroll-bottom";
    if (len == 1) {
        const placed = try cache.resolveBleed(single_name, 1, fg, palette, cell_size) orelse return false;
        if (top < surface.size.height) {
            surface.writeCell(col, @intCast(top), .{
                .char = .{ .grapheme = " ", .width = 1 },
                .style = style,
                .image = .{ .img_id = placed.id, .options = .{ .size = .{ .rows = 1, .cols = 1 } } },
            });
        }
        return true;
    }
    const p_top = try cache.resolveBleed(top_name, 1, fg, palette, cell_size) orelse return false;
    const p_mid = try cache.resolveBleed(mid_name, 1, fg, palette, cell_size) orelse return false;
    const p_bot = try cache.resolveBleed(bot_name, 1, fg, palette, cell_size) orelse return false;
    for (0..len) |offset| {
        const row = top + offset;
        if (row >= surface.size.height) break;
        const id = if (offset == 0) p_top.id else if (offset + 1 == len) p_bot.id else p_mid.id;
        surface.writeCell(col, @intCast(row), .{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = style,
            .image = .{ .img_id = id, .options = .{ .size = .{ .rows = 1, .cols = 1 } } },
        });
    }
    return true;
}

/// Resolves the visible background color of `style` for capsule endcaps,
/// swapping foreground and background when `style.reverse` is set.
pub fn styleBackground(style: vaxis.Style, palette: *const ui_spinner.Palette) vaxis.Color {
    if (style.reverse) {
        if (style.fg != .default) return style.fg;
        if (palette.fg) |fg| return .{ .rgb = fg };
        return .{ .rgb = .{ 200, 208, 220 } };
    }
    if (style.bg != .default) return style.bg;
    if (palette.bg) |bg| return .{ .rgb = bg };
    return .{ .rgb = .{ 30, 34, 42 } };
}

/// Replaces box-drawing border cells (`╭╮╰╯┌┐└┘─│├┤`) in `surface` with
/// seamless full-bleed vector hairline tiles.
pub fn paintBorders(
    cache: *Icons,
    palette: *const ui_spinner.Palette,
    cell_size: vxfw.Size,
    surface: *vxfw.Surface,
) Allocator.Error!void {
    if (!cache.enabled or surface.buffer.len == 0) return;
    const width: usize = surface.size.width;
    const height: usize = surface.size.height;
    if (width == 0 or height == 0) return;
    std.debug.assert(surface.buffer.len >= width * height);

    const Cached = struct { rgb: [3]u8, id: u32 };
    var seen: [border_names.len]?Cached = @splat(null);
    for (0..height) |row| {
        const row_cells = surface.buffer[row * width ..][0..width];
        var col: usize = 0;
        while (col < width) {
            const cell = &row_cells[col];
            if (cell.image != null) {
                col += 1;
                continue;
            }
            const idx = borderIconIndex(cell.char.grapheme) orelse {
                col += 1;
                continue;
            };
            const fg = styleForeground(cell.style, palette);
            const rgb = colorToRgb(fg, palette);
            const img_id = if (seen[idx]) |hit| blk: {
                if (std.mem.eql(u8, &hit.rgb, &rgb)) break :blk hit.id;
                const placed = try cache.resolveBleed(border_names[idx], 1, fg, palette, cell_size) orelse {
                    col += 1;
                    continue;
                };
                seen[idx] = .{ .rgb = rgb, .id = placed.id };
                break :blk placed.id;
            } else blk: {
                const placed = try cache.resolveBleed(border_names[idx], 1, fg, palette, cell_size) orelse {
                    col += 1;
                    continue;
                };
                seen[idx] = .{ .rgb = rgb, .id = placed.id };
                break :blk placed.id;
            };
            if (idx == 0) {
                var end = col + 1;
                while (end < width) : (end += 1) {
                    const next = &row_cells[end];
                    if (next.image != null) break;
                    if (borderIconIndex(next.char.grapheme) != 0) break;
                    const next_rgb = colorToRgb(styleForeground(next.style, palette), palette);
                    if (!std.mem.eql(u8, &next_rgb, &rgb)) break;
                }
                for (row_cells[col..end]) |*run_cell| {
                    run_cell.char = .{ .grapheme = " ", .width = 1 };
                }
                cell.image = .{
                    .img_id = img_id,
                    .options = .{
                        .scale = .fill,
                        .size = .{ .rows = 1, .cols = @intCast(end - col) },
                    },
                };
                col = end;
            } else {
                cell.char = .{ .grapheme = " ", .width = 1 };
                cell.image = .{ .img_id = img_id, .options = .{ .size = .{ .rows = 1, .cols = 1 } } };
                col += 1;
            }
        }
    }
}

const border_names = [_][]const u8{
    "border-h",
    "border-v",
    "border-tl",
    "border-tr",
    "border-bl",
    "border-br",
    "border-t-right",
    "border-t-left",
    "border-tl-sq",
    "border-tr-sq",
    "border-bl-sq",
    "border-br-sq",
};

fn borderIconIndex(grapheme: []const u8) ?usize {
    if (grapheme.len != 3 or grapheme[0] != 0xe2) return null;
    return switch (grapheme[1]) {
        0x94 => switch (grapheme[2]) {
            0x80 => 0,
            0x82 => 1,
            0x8c => 8,
            0x90 => 9,
            0x94 => 10,
            0x98 => 11,
            0x9c => 6,
            0xa4 => 7,
            else => null,
        },
        0x95 => switch (grapheme[2]) {
            0xad => 2,
            0xae => 3,
            0xb0 => 4,
            0xaf => 5,
            else => null,
        },
        else => null,
    };
}

/// Number of frames in a native kitty pulse animation cycle.
pub const pulse_frame_count: usize = 24;

/// Returns the built-in vector icon name for a pulsing dot glyph, or null.
pub fn pulseIconName(text: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, text, "\u{25cf}")) return "dot-filled";
    if (std.mem.eql(u8, text, "\u{25cb}")) return "dot-hollow";
    return null;
}

fn pulseGapMs(period_ms: u16) u16 {
    const count: u32 = pulse_frame_count;
    const rounded: u32 = (@as(u32, period_ms) + count / 2) / count;
    return @max(@as(u16, @intCast(@min(rounded, std.math.maxInt(u16)))), 16);
}

/// Number of frames in the built-in vector spinner cycle.
pub const spinner_frame_count: usize = 24;

/// Per-frame interval in milliseconds for the default 24-frame vector spinner (~29 fps).
pub const spinner_interval_ms: u16 = 35;

/// Returns the effective per-frame interval for a vector spinner configured with `interval_ms`.
pub fn spinnerStepMs(interval_ms: u16) u16 {
    if (interval_ms == ui_spinner.default.interval_ms) return spinner_interval_ms;
    return @max(interval_ms, 1);
}

const spinner_frame_names: [spinner_frame_count][]const u8 = blk: {
    var names: [spinner_frame_count][]const u8 = undefined;
    for (0..spinner_frame_count) |i| {
        names[i] = std.fmt.comptimePrint("spinner-{d}", .{i});
    }
    break :blk names;
};

const spinner_frame_svgs: [spinner_frame_count][]const u8 = blk: {
    @setEvalBranchQuota(20_000);
    var svgs: [spinner_frame_count][]const u8 = undefined;
    const cx: f64 = 12.0;
    const cy: f64 = 12.0;
    const r: f64 = 10.0;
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
                "stroke-width=\"2.8\" stroke-linecap=\"round\">" ++
                "<path d=\"M{d:.3} {d:.3}A10.0 10.0 0 1 1 {d:.3} {d:.3}\"/></svg>",
            .{ sx, sy, ex, ey },
        );
    }
    break :blk svgs;
};

/// Returns the built-in vector spinner icon name for `now_ms` at `interval_ms`.
pub fn spinnerFrameName(interval_ms: u16, now_ms: i64) []const u8 {
    const step: i64 = @max(interval_ms, 1);
    const index: usize = @intCast(@mod(@divFloor(now_ms, step), @as(i64, spinner_frame_count)));
    return spinner_frame_names[index];
}

/// Number of steps in the built-in radial progress ring (`ring-0`..`ring-12`).
pub const ring_steps: usize = 12;

const ring_names = [ring_steps + 1][]const u8{
    "ring-0",
    "ring-1",
    "ring-2",
    "ring-3",
    "ring-4",
    "ring-5",
    "ring-6",
    "ring-7",
    "ring-8",
    "ring-9",
    "ring-10",
    "ring-11",
    "ring-12",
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

/// Returns the built-in monochrome SVG source for `name`, or `null` when unknown.
pub fn builtinSource(name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, name, "spinner-")) {
        const idx = std.fmt.parseInt(usize, name["spinner-".len..], 10) catch return null;
        if (idx < spinner_frame_count) return spinner_frame_svgs[idx];
        return null;
    }
    if (std.mem.startsWith(u8, name, "ring-")) {
        const idx = std.fmt.parseInt(usize, name["ring-".len..], 10) catch return null;
        if (idx <= ring_steps) return ring_svgs[idx];
        return null;
    }
    return builtins.get(name);
}

fn svg24(comptime body: []const u8) []const u8 {
    return "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" " ++
        "stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++
        body ++ "</svg>";
}

fn borderSvg(comptime d: []const u8) []const u8 {
    return "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\">" ++
        "<path d=\"" ++ d ++ "\"/></svg>";
}

const builtins = std.StaticStringMap([]const u8).initComptime(.{
    .{
        "rule-wave-up",
        "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" " ++
            "stroke-width=\"1.2\" stroke-linecap=\"butt\">" ++
            "<path d=\"M0 12C3 10.2 9 10.2 12 12\"/></svg>",
    },
    .{
        "rule-wave-down",
        "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" " ++
            "stroke-width=\"1.2\" stroke-linecap=\"butt\">" ++
            "<path d=\"M0 12C3 13.8 9 13.8 12 12\"/></svg>",
    },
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
    .{ "maximize", "M14 4H20V10M20 4L13.5 10.5M10 20H4V14M4 20L10.5 13.5" },
    .{ "minimize", "M4 14H10V20M10 14L4 20M20 10H14V4M14 10L20 4" },
    .{
        "stop",
        "<svg viewBox=\"0 0 24 24\" fill=\"currentColor\">" ++
            "<rect x=\"4.5\" y=\"4.5\" width=\"15\" height=\"15\" rx=\"2.5\"/></svg>",
    },
    .{ "background", "M7 7L17 17M17 7V17H7" },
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
    .{ "search", svg24("<circle cx=\"11\" cy=\"11\" r=\"7\"/><path d=\"M20 20l-4.2-4.2\"/>") },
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
    .{ "arrow-down", "M12 5v14M19 12l-7 7-7-7" },
    .{ "border-h", borderSvg("M0 12H12") },
    .{ "border-v", borderSvg("M6 0V24") },
    .{ "border-tl", borderSvg("M6 24V18A6 6 0 0 1 12 12") },
    .{ "border-tr", borderSvg("M0 12A6 6 0 0 1 6 18V24") },
    .{ "border-bl", borderSvg("M6 0V6A6 6 0 0 0 12 12") },
    .{ "border-br", borderSvg("M0 12A6 6 0 0 0 6 6V0") },
    .{ "border-t-right", borderSvg("M6 0V24M6 12H12") },
    .{ "border-t-left", borderSvg("M6 0V24M0 12H6") },
    .{ "border-tl-sq", borderSvg("M6 24V12H12") },
    .{ "border-tr-sq", borderSvg("M0 12H6V24") },
    .{ "border-bl-sq", borderSvg("M6 0V12H12") },
    .{ "border-br-sq", borderSvg("M0 12H6V0") },
    .{
        "dot-filled",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<circle cx=\"6\" cy=\"12\" r=\"5.8\"/></svg>",
    },
    .{
        "dot-hollow",
        "<svg viewBox=\"0 0 12 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\">" ++
            "<circle cx=\"6\" cy=\"12\" r=\"4.9\"/></svg>",
    },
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
    .{
        "bullet-solid",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<circle cx=\"6\" cy=\"12\" r=\"4.2\"/></svg>",
    },
    .{
        "bullet-dash",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"1.5\" y=\"10.4\" width=\"9\" height=\"3.2\" rx=\"1.6\"/></svg>",
    },
    .{
        "bullet-square",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"2.2\" y=\"8.2\" width=\"7.6\" height=\"7.6\" rx=\"1.4\"/></svg>",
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
        "pane-focus",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"0\" y=\"0\" width=\"3.5\" height=\"24\"/></svg>",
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
    .{
        "scroll-track",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"5.4\" y=\"0\" width=\"1.2\" height=\"24\"/></svg>",
    },
    .{
        "quote-bar",
        "<svg viewBox=\"0 0 12 24\" fill=\"currentColor\">" ++
            "<rect x=\"2\" y=\"0\" width=\"3\" height=\"24\"/></svg>",
    },
    .{
        "rule-line",
        "<svg viewBox=\"0 0 24 24\" fill=\"currentColor\">" ++
            "<rect x=\"0\" y=\"11\" width=\"24\" height=\"1.8\"/></svg>",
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

pub fn colorToRgb(color: vaxis.Color, palette: *const ui_spinner.Palette) [3]u8 {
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

const testing = std.testing;

test "resolve caches named built-ins, supports overrides, and transmits on send" {
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();

    const palette: ui_spinner.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };

    const term = (try cache.resolve("terminal", .{ .rgb = .{ 0x80, 0xc0, 0xff } }, &palette, cell)).?;
    const same = (try cache.resolve("terminal", .{ .rgb = .{ 0x80, 0xc0, 0xff } }, &palette, cell)).?;
    try testing.expectEqual(term.id, same.id);
    try testing.expectEqual(icon_cols, term.cols);
    try testing.expectEqual(@as(?Placement, null), try cache.resolve("unknown-icon", .default, &palette, cell));

    var cells = [_]vaxis.Cell{.{
        .image = .{ .img_id = term.id, .options = .{ .size = .{ .rows = 1, .cols = 2 } } },
    }};
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(null, &out.writer, &cells);
    try testing.expect(std.mem.find(u8, out.written(), "f=32,s=20,v=20") != null);

    out.clearRetainingCapacity();
    try cache.send(null, &out.writer, &cells);
    try testing.expectEqual(@as(usize, 0), out.written().len);

    try testing.expect(try cache.configure(true, &.{
        .{ .name = "terminal", .source = null },
        .{ .name = "custom", .source = "M4 4L20 20" },
    }));
    try testing.expectEqual(@as(usize, 1), cache.retired_ids.items.len);
    try testing.expectEqual(@as(?Placement, null), try cache.resolve("terminal", .default, &palette, cell));
    const custom = (try cache.resolve("custom", .default, &palette, cell)).?;
    try testing.expect(custom.id != term.id);

    try testing.expect(try cache.configure(false, &.{}));
    try testing.expectEqual(@as(?Placement, null), try cache.resolve("copy", .default, &palette, cell));
}

test "clearing the icon cache reserves fresh ids from vaxis and frees retired uploads" {
    var env_map = try std.testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    var vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    defer vx.deinit(testing.allocator, &out.writer);
    vx.caps.kitty_graphics = true;

    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.ids.vx = &vx;
    const palette: ui_spinner.Palette = .{};
    const cell1: vxfw.Size = .{ .width = 10, .height = 20 };
    const cell2: vxfw.Size = .{ .width = 12, .height = 24 };

    const bullet = (try cache.resolveCols("bullet-solid", 1, .default, &palette, cell1)).?;
    const bullet_cells = [_]vaxis.Cell{.{
        .char = .{ .grapheme = " ", .width = 1 },
        .image = .{ .img_id = bullet.id, .options = .{} },
    }};
    try cache.send(&vx, &out.writer, &bullet_cells);
    try testing.expect(std.mem.find(u8, out.written(), "f=32") != null);

    out.clearRetainingCapacity();
    const gen0 = cache.generation;
    const pill = (try cache.resolveBleed("pill-right", 1, .default, &palette, cell2)).?;
    try testing.expect(cache.generation != gen0);
    try testing.expect(pill.id != bullet.id);

    try cache.send(&vx, &out.writer, &bullet_cells);
    const want_del = try testing.allocator.print("\x1b_Ga=d,d=I,i={d},q=1\x1b\\", .{bullet.id});
    defer testing.allocator.free(want_del);
    try testing.expectEqualStrings(want_del, out.written());
}

test "paintBorders replaces rounded corners, hairlines, and tees with vector tiles" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    var palette: ui_spinner.Palette = .{};
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    var surface = try vxfw.Surface.init(arena_state.allocator(), owner, .{ .width = 3, .height = 3 });
    surface.writeCell(0, 0, .{ .char = .{ .grapheme = "\u{256d}", .width = 1 } });
    surface.writeCell(1, 0, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 } });
    surface.writeCell(2, 0, .{ .char = .{ .grapheme = "\u{256e}", .width = 1 } });
    surface.writeCell(0, 1, .{ .char = .{ .grapheme = "\u{251c}", .width = 1 } });
    surface.writeCell(1, 1, .{ .char = .{ .grapheme = "x", .width = 1 } });
    surface.writeCell(2, 1, .{ .char = .{ .grapheme = "\u{2524}", .width = 1 } });
    surface.writeCell(0, 2, .{ .char = .{ .grapheme = "\u{2570}", .width = 1 } });
    surface.writeCell(1, 2, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 } });
    surface.writeCell(2, 2, .{ .char = .{ .grapheme = "\u{256f}", .width = 1 } });

    try paintBorders(&cache, &palette, .{ .width = 10, .height = 20 }, &surface);
    try testing.expect(surface.readCell(0, 0).image != null);
    try testing.expect(surface.readCell(1, 0).image != null);
    try testing.expect(surface.readCell(2, 0).image != null);
    try testing.expect(surface.readCell(0, 1).image != null);
    try testing.expectEqual(@as(?vaxis.Image.Placement, null), surface.readCell(1, 1).image);
    try testing.expectEqualStrings("x", surface.readCell(1, 1).char.grapheme);
    try testing.expectEqual(surface.readCell(1, 0).image.?.img_id, surface.readCell(1, 2).image.?.img_id);
    try testing.expect(surface.readCell(0, 0).image.?.img_id != surface.readCell(2, 0).image.?.img_id);
}

test "paintBorders coalesces contiguous same-color horizontal runs into spanning placements" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    const palette: ui_spinner.Palette = .{};
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    var surface = try vxfw.Surface.init(arena_state.allocator(), owner, .{ .width = 8, .height = 3 });

    const color_a: vaxis.Style = .{ .fg = .{ .rgb = .{ 0x80, 0x90, 0xa0 } } };
    const color_b: vaxis.Style = .{ .fg = .{ .rgb = .{ 0xc0, 0x60, 0x70 } } };

    surface.writeCell(0, 0, .{ .char = .{ .grapheme = "\u{256d}", .width = 1 }, .style = color_a });
    for (1..7) |col| {
        surface.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = color_a });
    }
    surface.writeCell(7, 0, .{ .char = .{ .grapheme = "\u{256e}", .width = 1 }, .style = color_a });

    surface.writeCell(0, 1, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = color_a });
    surface.writeCell(1, 1, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = color_a });
    surface.writeCell(2, 1, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = color_b });
    surface.writeCell(3, 1, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = color_b });
    surface.writeCell(4, 1, .{ .char = .{ .grapheme = "x", .width = 1 }, .style = color_a });
    for (5..8) |col| {
        surface.writeCell(@intCast(col), 1, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = color_a });
    }

    for (0..8) |col| {
        surface.writeCell(@intCast(col), 2, .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = color_a });
    }

    try paintBorders(&cache, &palette, .{ .width = 10, .height = 20 }, &surface);

    const row0_run = surface.readCell(1, 0).image.?;
    try testing.expectEqual(@as(?u16, 1), row0_run.options.size.?.rows);
    try testing.expectEqual(@as(?u16, 6), row0_run.options.size.?.cols);
    try testing.expectEqual(.fill, row0_run.options.scale);
    for (2..7) |col| {
        try testing.expectEqual(@as(?vaxis.Image.Placement, null), surface.readCell(@intCast(col), 0).image);
        try testing.expectEqualStrings(" ", surface.readCell(@intCast(col), 0).char.grapheme);
    }

    const r1_a = surface.readCell(0, 1).image.?;
    try testing.expectEqual(@as(?u16, 2), r1_a.options.size.?.cols);
    try testing.expectEqual(row0_run.img_id, r1_a.img_id);
    try testing.expectEqual(@as(?vaxis.Image.Placement, null), surface.readCell(1, 1).image);

    const r1_b = surface.readCell(2, 1).image.?;
    try testing.expectEqual(@as(?u16, 2), r1_b.options.size.?.cols);
    try testing.expect(r1_b.img_id != r1_a.img_id);
    try testing.expectEqual(@as(?vaxis.Image.Placement, null), surface.readCell(3, 1).image);

    try testing.expectEqual(@as(?vaxis.Image.Placement, null), surface.readCell(4, 1).image);
    try testing.expectEqualStrings("x", surface.readCell(4, 1).char.grapheme);

    const r1_tail = surface.readCell(5, 1).image.?;
    try testing.expectEqual(@as(?u16, 3), r1_tail.options.size.?.cols);
    try testing.expectEqual(r1_a.img_id, r1_tail.img_id);
    try testing.expectEqual(@as(?vaxis.Image.Placement, null), surface.readCell(6, 1).image);
    try testing.expectEqual(@as(?vaxis.Image.Placement, null), surface.readCell(7, 1).image);

    const row2_run = surface.readCell(0, 2).image.?;
    try testing.expectEqual(@as(?u16, 8), row2_run.options.size.?.cols);
    try testing.expectEqual(row0_run.img_id, row2_run.img_id);
    for (1..8) |col| {
        try testing.expectEqual(@as(?vaxis.Image.Placement, null), surface.readCell(@intCast(col), 2).image);
    }
}

test "all built-in icon definitions rasterize without error" {
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    const palette: ui_spinner.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    for (builtins.keys()) |name| {
        const placed = try cache.resolve(name, .{ .rgb = .{ 0xe0, 0xe0, 0xe0 } }, &palette, cell);
        try testing.expect(placed != null);
    }
}

test "resolvePulse caches one native animated dot distinct from static dots" {
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    const palette: ui_spinner.Palette = .{};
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

    const cells = [_]vaxis.Cell{.{
        .image = .{ .img_id = first.id, .options = .{ .size = .{ .rows = 1, .cols = 1 } } },
    }};
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(null, &out.writer, &cells);
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "a=a,") != null);

    try testing.expect(try cache.configure(false, &.{}));
    try testing.expectEqual(@as(?Placement, null), try cache.resolvePulse("dot-filled", 1400, color, &palette, cell));
}

test "retireAnimated removes only native animated entries and schedules their deletion" {
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    cache.native_animation = true;
    const palette: ui_spinner.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };

    const color: vaxis.Color = .{ .rgb = .{ 0x80, 0xc0, 0xff } };
    const static_icon = (try cache.resolveCols("dot-filled", 1, color, &palette, cell)).?;
    const pulse_icon = (try cache.resolvePulse("dot-filled", 1400, color, &palette, cell)).?;
    try testing.expect(!cache.isAnimatedImage(static_icon.id));
    try testing.expect(cache.isAnimatedImage(pulse_icon.id));

    const cells = [_]vaxis.Cell{
        .{ .image = .{ .img_id = static_icon.id, .options = .{ .size = .{ .rows = 1, .cols = 1 } } } },
        .{ .image = .{ .img_id = pulse_icon.id, .options = .{ .size = .{ .rows = 1, .cols = 1 } } } },
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(null, &out.writer, &cells);

    cache.retireAnimated();
    try testing.expect(!cache.isAnimatedImage(pulse_icon.id));
    try testing.expect(cache.by_id.get(static_icon.id) != null);
    try testing.expectEqual(@as(?usize, null), cache.by_id.get(pulse_icon.id));

    out.clearRetainingCapacity();
    try cache.send(null, &out.writer, &.{});
    const want_free = try testing.allocator.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{pulse_icon.id});
    defer testing.allocator.free(want_free);
    try testing.expectEqualStrings(want_free, out.written());
}

test "resolveTransition uploads a one-shot variable-gap animation and replays on new trigger" {
    var cache: Icons = .init(testing.allocator);
    defer cache.deinit();
    const palette: ui_spinner.Palette = .{};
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

    const cells = [_]vaxis.Cell{.{
        .image = .{ .img_id = first.id, .options = .{ .size = .{ .rows = 1, .cols = icon_cols } } },
    }};
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cache.send(null, &out.writer, &cells);
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "z=1200") != null);
    try testing.expect(std.mem.find(u8, out.written(), "s=3,v=2") != null);
    try testing.expect(std.mem.find(u8, out.written(), "c=1") == null);

    out.clearRetainingCapacity();
    const same = (try cache.resolveTransition("copy", "check", idle_color, check_color, &palette, cell, 1)).?;
    try testing.expectEqual(first.id, same.id);
    try cache.send(null, &out.writer, &cells);
    try testing.expectEqualStrings("", out.written());

    const replay = (try cache.resolveTransition("copy", "check", idle_color, check_color, &palette, cell, 2)).?;
    try testing.expectEqual(first.id, replay.id);
    try cache.send(null, &out.writer, &cells);
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") == null);
    try testing.expect(std.mem.find(u8, out.written(), "s=3,v=2,c=1") != null);
}

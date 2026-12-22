//! Spinners and color-pulse animations shown while work runs.

const std = @import("std");

const vaxis = @import("vaxis");

/// How a span or mark animates over time.
pub const Animation = union(enum) {
    none,
    /// `text` holds newline-separated frames cycled every `u16` milliseconds.
    frames: u16,
    /// `text` is literal text whose foreground color pulses over a `u16` ms cycle.
    pulse: u16,
    /// `text` is a rotatable vector mark completing one full turn every `u16` ms.
    rotate: u16,

    pub fn eql(a: Animation, b: Animation) bool {
        return std.meta.eql(a, b);
    }
};

/// Frames that show in turn, one to a line, each for `interval_ms`.
pub const Spinner = struct {
    frames: []const u8,
    interval_ms: u16,
};

/// The spinner that shows unless one is chosen.
pub const default: Spinner = .{
    .frames = "\u{28f6}\n\u{28e7}\n\u{28cf}\n\u{285f}\n\u{283f}\n\u{28bb}\n\u{28f9}\n\u{28fc}",
    .interval_ms = 83,
};

/// Redraw interval in milliseconds for smooth RGB color pulsing (~20 fps).
pub const pulse_redraw_ms: u16 = 50;

/// Terminal RGB palette discovered via OSC 4/10/11 color reports.
pub const Palette = struct {
    rgb: bool = false,
    bg: ?[3]u8 = null,
    fg: ?[3]u8 = null,
    ansi: [16]?[3]u8 = @splat(null),

    /// Applies a terminal color report to the cached palette.
    pub fn record(self: *Palette, report: vaxis.Color.Report) void {
        switch (report.kind) {
            .bg => self.bg = report.value,
            .fg => self.fg = report.value,
            .index => |idx| if (idx < self.ansi.len) {
                self.ansi[idx] = report.value;
            },
            .cursor => {},
        }
    }

    /// Resolves `color` to an RGB triple when known, or null.
    pub fn resolve(self: *const Palette, color: vaxis.Color) ?[3]u8 {
        return switch (color) {
            .rgb => |value| value,
            .default => self.fg,
            .index => |idx| if (idx < self.ansi.len) self.ansi[idx] else xterm256Rgb(idx),
        };
    }
};

/// The frame of `frames` that shows at `now_ms`, so that spinners alike
/// turn together.
pub fn frameAt(frames: []const u8, interval_ms: u16, now_ms: i64) []const u8 {
    const count = std.mem.countScalar(u8, frames, '\n') + 1;
    var index: usize = @intCast(@mod(@divFloor(now_ms, @max(interval_ms, 1)), @as(i64, @intCast(count))));
    var lines = std.mem.splitScalar(u8, frames, '\n');
    while (index > 0) : (index -= 1) _ = lines.next();
    return lines.next().?;
}

/// Returns the redraw interval in milliseconds for a pulsing span of `period_ms`.
pub fn pulseInterval(period_ms: u16, palette: *const Palette, color: vaxis.Color) u16 {
    if (palette.rgb and palette.resolve(color) != null) {
        return pulse_redraw_ms;
    }
    return @max(pulse_redraw_ms, @divFloor(period_ms, 4));
}

/// Returns `base` modulated at `now_ms` along a breathing cycle of `period_ms`.
/// Blends smoothly between terminal background (falling back to ANSI 0 or
/// black) and foreground when RGB colors are known; otherwise falls back to a
/// 4-step ANSI dim/normal/bright cycle.
pub fn pulseStyle(base: vaxis.Style, period_ms: u16, now_ms: i64, palette: *const Palette) vaxis.Style {
    const period: i64 = @max(period_ms, 1);
    if (palette.rgb) {
        if (palette.resolve(base.fg)) |fg| {
            const bg = palette.bg orelse palette.ansi[0] orelse [3]u8{ 0, 0, 0 };
            const target = if (base.dim) blend(bg, fg, 0.5) else fg;
            const pos: f64 = @floatFromInt(@mod(now_ms, period));
            const phase = pos / @as(f64, @floatFromInt(period));
            const wave = 0.5 - 0.5 * @cos(2.0 * std.math.pi * phase);
            const t = 0.25 + 0.75 * wave;
            var out = base;
            out.fg = .{ .rgb = blend(bg, target, t) };
            out.dim = false;
            return out;
        }
    }
    const step = @mod(@divFloor(now_ms * 4, period), 4);
    var out = base;
    if (base.dim) {
        out.bold = false;
        out.dim = step != 2;
        return out;
    }
    switch (step) {
        0 => {
            out.dim = true;
            out.bold = false;
        },
        2 => {
            out.dim = false;
            switch (out.fg) {
                .index => |idx| if (idx < 8) {
                    out.fg = .{ .index = idx + 8 };
                } else {
                    out.bold = true;
                },
                else => out.bold = true,
            }
        },
        else => {
            out.dim = false;
            out.bold = false;
        },
    }
    return out;
}

pub fn blend(bg: [3]u8, fg: [3]u8, t: f64) [3]u8 {
    var out: [3]u8 = undefined;
    for (0..3) |i| {
        const a: f64 = @floatFromInt(bg[i]);
        const b: f64 = @floatFromInt(fg[i]);
        out[i] = @intFromFloat(@round(std.math.clamp(a + (b - a) * t, 0.0, 255.0)));
    }
    return out;
}

fn xterm256Rgb(idx: u8) [3]u8 {
    std.debug.assert(idx >= 16);
    if (idx >= 232) {
        const v: u8 = 8 + (idx - 232) * 10;
        return .{ v, v, v };
    }
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    const n = idx - 16;
    return .{ levels[n / 36], levels[(n / 6) % 6], levels[n % 6] };
}

const testing = std.testing;

test "a spinner shows its frames in turn, each for its interval" {
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 0));
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 99));
    try testing.expectEqualStrings("b", frameAt("a\nb\nc", 100, 100));
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 300));
    try testing.expectEqualStrings("", frameAt("", 100, 300));
}

test "pulseStyle blends RGB smoothly when terminal colors are known and falls back to ANSI steps" {
    var palette: Palette = .{ .rgb = true };
    palette.record(.{ .kind = .bg, .value = .{ 0, 0, 0 } });
    palette.record(.{ .kind = .{ .index = 4 }, .value = .{ 100, 150, 200 } });

    const base: vaxis.Style = .{ .fg = .{ .index = 4 } };
    const low = pulseStyle(base, 1000, 0, &palette);
    const peak = pulseStyle(base, 1000, 500, &palette);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 25, 38, 50 } }, low.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 100, 150, 200 } }, peak.fg);
    try testing.expectEqual(pulse_redraw_ms, pulseInterval(1400, &palette, base.fg));

    var no_bg: Palette = .{ .rgb = true };
    no_bg.record(.{ .kind = .{ .index = 4 }, .value = .{ 100, 150, 200 } });
    try testing.expectEqual(pulse_redraw_ms, pulseInterval(1400, &no_bg, base.fg));
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 25, 38, 50 } }, pulseStyle(base, 1000, 0, &no_bg).fg);

    const empty: Palette = .{};
    try testing.expect(pulseStyle(base, 1000, 0, &empty).dim);
    try testing.expectEqual(vaxis.Color{ .index = 4 }, pulseStyle(base, 1000, 250, &empty).fg);
    try testing.expectEqual(vaxis.Color{ .index = 12 }, pulseStyle(base, 1000, 500, &empty).fg);
    try testing.expectEqual(@as(u16, 350), pulseInterval(1400, &empty, base.fg));

    const dim_low = pulseStyle(.{ .dim = true }, 1000, 0, &empty);
    const dim_peak = pulseStyle(.{ .dim = true }, 1000, 500, &empty);
    try testing.expect(dim_low.dim and !dim_low.bold);
    try testing.expect(!dim_peak.dim and !dim_peak.bold);

    var fg_palette: Palette = .{ .rgb = true };
    fg_palette.record(.{ .kind = .bg, .value = .{ 0, 0, 0 } });
    fg_palette.record(.{ .kind = .fg, .value = .{ 200, 200, 200 } });
    const full_rgb = pulseStyle(.{}, 1000, 500, &fg_palette).fg.rgb;
    const dim_rgb = pulseStyle(.{ .dim = true }, 1000, 500, &fg_palette).fg.rgb;
    try testing.expect(dim_rgb[0] < full_rgb[0]);
}

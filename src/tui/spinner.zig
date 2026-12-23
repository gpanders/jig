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

/// The frame of `frames` that shows at `now_ms`, so that spinners alike
/// turn together.
pub fn frameAt(frames: []const u8, interval_ms: u16, now_ms: i64) []const u8 {
    const timing: vaxis.animation.Frames = .{
        .count = std.mem.countScalar(u8, frames, '\n') + 1,
        .interval_ms = interval_ms,
    };
    var lines = std.mem.splitScalar(u8, frames, '\n');
    for (0..timing.index(elapsed(now_ms))) |_| _ = lines.next();
    return lines.next() orelse "";
}

fn elapsed(now_ms: i64) u64 {
    return @intCast(@max(now_ms, 0));
}

/// Milliseconds until the next multiple of `interval_ms` after `now_ms`.
pub fn untilStep(interval_ms: u16, now_ms: i64) u32 {
    const step: i64 = @max(interval_ms, 1);
    return @intCast(step - @mod(now_ms, step));
}

/// The smaller of two delays, where null is none.
pub fn earliest(a: ?u32, b: ?u32) ?u32 {
    const left = a orelse return b;
    return @min(left, b orelse left);
}

/// Returns the redraw interval in milliseconds for a pulsing span of `period_ms`.
pub fn pulseInterval(period_ms: u16, palette: *const vaxis.Palette, base: vaxis.Style) u16 {
    if (fadeText(palette, base, 1) != null) return pulse_redraw_ms;
    return @max(pulse_redraw_ms, @divFloor(period_ms, 4));
}

/// The opacity of a pulse, from 0.25 to 1 and back over `period_ms`.
pub fn pulseOpacity(period_ms: u16, elapsed_ms: u64) f32 {
    const timing: vaxis.animation.Timing = .{
        .duration_ms = @max(period_ms / 2, 1),
        .repeat = .alternate,
        .easing = .ease_in_out,
    };
    return 0.25 + 0.75 * timing.progress(elapsed_ms);
}

/// The style with its text blended over its background, or null if a color is unknown.
fn fadeText(palette: *const vaxis.Palette, base: vaxis.Style, opacity: f32) ?vaxis.Style {
    const flat = palette.flatten(base) orelse return null;
    var out = palette.fade(flat, flat.bg, opacity) orelse return null;
    out.ul = base.ul;
    return out;
}

/// Returns `base` with its text faded in and out over `period_ms`. Without
/// known colors, it steps through dim, normal and bright instead.
pub fn pulseStyle(base: vaxis.Style, period_ms: u16, now_ms: i64, palette: *const vaxis.Palette) vaxis.Style {
    if (fadeText(palette, base, pulseOpacity(period_ms, elapsed(now_ms)))) |faded| return faded;
    const steps: vaxis.animation.Frames = .{ .count = 4, .interval_ms = period_ms / 4 };
    const step = steps.index(elapsed(now_ms));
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

const testing = std.testing;

test "untilStep counts to the next step" {
    try testing.expectEqual(100, untilStep(100, 0));
    try testing.expectEqual(1, untilStep(100, 299));
    try testing.expectEqual(1, untilStep(0, 5));
    try testing.expectEqual(null, earliest(null, null));
    try testing.expectEqual(5, earliest(null, 5));
    try testing.expectEqual(3, earliest(3, 5));
}

test "a spinner shows its frames in turn, each for its interval" {
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 0));
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 99));
    try testing.expectEqualStrings("b", frameAt("a\nb\nc", 100, 100));
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", 100, 300));
    try testing.expectEqualStrings("", frameAt("", 100, 300));
}

test "pulseStyle blends RGB smoothly when terminal colors are known and falls back to ANSI steps" {
    var palette: vaxis.Palette = .{};
    palette.record(.{ .kind = .bg, .value = .{ 0, 0, 0 } });
    palette.record(.{ .kind = .{ .index = 4 }, .value = .{ 100, 150, 200 } });

    const base: vaxis.Style = .{ .fg = .{ .index = 4 } };
    const low = pulseStyle(base, 1000, 0, &palette);
    const peak = pulseStyle(base, 1000, 500, &palette);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 25, 38, 50 } }, low.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 100, 150, 200 } }, peak.fg);
    try testing.expectEqual(pulse_redraw_ms, pulseInterval(1400, &palette, base));

    const empty: vaxis.Palette = .{};
    try testing.expect(pulseStyle(base, 1000, 0, &empty).dim);
    try testing.expectEqual(vaxis.Color{ .index = 4 }, pulseStyle(base, 1000, 250, &empty).fg);
    try testing.expectEqual(vaxis.Color{ .index = 12 }, pulseStyle(base, 1000, 500, &empty).fg);
    try testing.expectEqual(@as(u16, 350), pulseInterval(1400, &empty, base));

    const dim_low = pulseStyle(.{ .dim = true }, 1000, 0, &empty);
    const dim_peak = pulseStyle(.{ .dim = true }, 1000, 500, &empty);
    try testing.expect(dim_low.dim and !dim_low.bold);
    try testing.expect(!dim_peak.dim and !dim_peak.bold);

    var fg_palette: vaxis.Palette = .{};
    fg_palette.record(.{ .kind = .bg, .value = .{ 0, 0, 0 } });
    fg_palette.record(.{ .kind = .fg, .value = .{ 200, 200, 200 } });
    const full_rgb = pulseStyle(.{}, 1000, 500, &fg_palette).fg.rgb;
    const dim_rgb = pulseStyle(.{ .dim = true }, 1000, 500, &fg_palette).fg.rgb;
    try testing.expect(dim_rgb[0] < full_rgb[0]);
}

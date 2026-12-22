//! Reusable copy-to-clipboard button with a native Kitty confirmation animation.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const ui_icons = @import("../icons.zig");
const ui_spinner = @import("../spinner.zig");
const themes = @import("theme.zig");
const Theme = themes.Theme;

pub const icon_cols: u16 = ui_icons.icon_cols;

/// Trigger state for one copy button's native confirmation animation.
pub const Feedback = struct {
    active: bool = false,
    seq: u32 = 0,

    pub fn trigger(self: *Feedback) void {
        self.active = true;
        self.seq +%= 1;
        if (self.seq == 0) self.seq = 1;
    }

    pub fn clear(self: *Feedback) bool {
        if (!self.active) return false;
        self.active = false;
        return true;
    }
};

pub const Options = struct {
    /// Resting icon foreground color (used both at rest and as the animation's
    /// start and end color).
    idle_color: vaxis.Color,
    /// Optional hover color used when the button is hovered at rest.
    hover_color: ?vaxis.Color = null,
    /// Confirmation icon color (defaults to `theme.role(.added).fg`).
    confirm_color: ?vaxis.Color = null,
    hovered: bool = false,
    feedback: Feedback = .{},
    /// Text rendered when vector icons are disabled.
    fallback_text: []const u8 = "Copy",
    fallback_style: vaxis.Style = .{},
    bg_style: vaxis.Style = .{},
    fallback_width: ?u16 = null,
};

/// Returns the rendered column width of a copy button with `icons` and text
/// fallback width `fallback_width`.
pub fn width(icons: ?*const ui_icons.Icons, fallback_width: u16) u16 {
    if (icons) |cache| if (cache.enabled) return icon_cols;
    return fallback_width;
}

/// Resolves the 2-column vector icon placement for a copy button, returning
/// the native one-shot copy-to-checkmark transition when `feedback.active` is
/// set and native animations are supported, or the static copy icon otherwise.
pub fn resolve(
    icons: ?*ui_icons.Icons,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    cell_size: vxfw.Size,
    opts: Options,
) Allocator.Error!?ui_icons.Placement {
    const cache = icons orelse return null;
    if (!cache.enabled) return null;
    if (opts.feedback.active and cache.native_animation) {
        const confirm = opts.confirm_color orelse theme.role(.added).fg;
        if (try cache.resolveTransition(
            "copy",
            "check",
            opts.idle_color,
            confirm,
            palette,
            cell_size,
            opts.feedback.seq,
        )) |placed| {
            return placed;
        }
    }
    const color = if (opts.hovered) (opts.hover_color orelse opts.idle_color) else opts.idle_color;
    return cache.resolve("copy", color, palette, cell_size);
}

/// Draws a standalone 1-row copy button surface using a 2-column vector icon
/// when enabled, or `opts.fallback_text` otherwise.
pub fn draw(
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    icons: ?*ui_icons.Icons,
    opts: Options,
) Allocator.Error!vxfw.Surface {
    if (try resolve(icons, theme, palette, ctx.cell_size, opts)) |placement| {
        return ui_icons.iconSurface(ctx.arena, owner, placement, opts.bg_style);
    }
    const w = opts.fallback_width orelse @as(u16, @intCast(ctx.stringWidth(opts.fallback_text)));
    const rich = try ctx.arena.create(vxfw.RichText);
    const segs = try ctx.arena.dupe(vaxis.Segment, &.{.{ .text = opts.fallback_text, .style = opts.fallback_style }});
    rich.* = .{ .text = segs, .softwrap = false };
    return rich.widget().draw(ctx.withConstraints(.{ .width = w, .height = 1 }, .{ .width = w, .height = 1 }));
}

const testing = std.testing;

test "CopyButton resolves a 2-column static icon without native animation and animates with it" {
    var cache: ui_icons.Icons = .init(testing.allocator);
    defer cache.deinit();
    const palette: ui_spinner.Palette = .{};
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const idle_color = themes.default.role(.accent).fg;

    var fb: Feedback = .{};
    const idle = (try resolve(&cache, &themes.default, &palette, cell, .{
        .idle_color = idle_color,
        .feedback = fb,
    })).?;
    try testing.expectEqual(icon_cols, idle.cols);
    try testing.expect(!cache.isAnimatedImage(idle.id));

    fb.trigger();
    const no_anim = (try resolve(&cache, &themes.default, &palette, cell, .{
        .idle_color = idle_color,
        .feedback = fb,
    })).?;
    try testing.expectEqual(idle.id, no_anim.id);

    cache.native_animation = true;
    const anim = (try resolve(&cache, &themes.default, &palette, cell, .{
        .idle_color = idle_color,
        .feedback = fb,
    })).?;
    try testing.expectEqual(icon_cols, anim.cols);
    try testing.expect(anim.id != idle.id);
    try testing.expect(cache.isAnimatedImage(anim.id));

    try testing.expect(fb.clear());
    try testing.expect(!fb.clear());
    const after = (try resolve(&cache, &themes.default, &palette, cell, .{
        .idle_color = idle_color,
        .feedback = fb,
    })).?;
    try testing.expectEqual(idle.id, after.id);
}

test "CopyButton.draw falls back to text when icons are unavailable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    const palette: ui_spinner.Palette = .{};
    var tag: u8 = 0;
    const owner: vxfw.Widget = .{ .userdata = &tag, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surf = try draw(ctx, owner, &themes.default, &palette, null, .{
        .idle_color = themes.default.role(.accent).fg,
        .fallback_text = "Copy",
        .fallback_style = themes.default.role(.accent),
    });
    try testing.expectEqual(@as(u16, 4), surf.size.width);
    try testing.expectEqualStrings("C", surf.readCell(0, 0).char.grapheme);
    try testing.expectEqual(@as(?vaxis.Image.Placement, null), surf.readCell(0, 0).image);
}

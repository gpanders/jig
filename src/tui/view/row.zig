//! One row of a widget: segments spread evenly over the width.

const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const content = @import("../../protocol/content.zig");
const tui_icons = @import("../icons.zig");
const images = @import("../images.zig");
const ui_spinner = @import("../spinner.zig");
const keycaps = @import("keycaps.zig");
const styleOf = @import("text.zig").styleOf;
const themes = @import("theme.zig");
const merge = @import("theme.zig").merge;
const Theme = @import("theme.zig").Theme;

const spaces: [16]u8 = @splat(' ');

/// The least room between two segments.
const gap = 2;

/// Text in a segment. A newline inside it ends what the row shows.
pub const Span = struct {
    text: []const u8,
    style: content.Style = .{},
    /// Resolved theme style, overriding `style` when set.
    resolved: ?vaxis.Style = null,
    /// Optional frame-sequence or color-pulse animation.
    animation: ui_spinner.Animation = .none,
    /// Optional vector icon placed before `text` when icons are enabled.
    icon: ?[]const u8 = null,
    /// Optional plain-text replacement rendered when `icon` is set and cannot be displayed.
    fallback: []const u8 = "",

    /// The static display text of this span, or null when `text` is a
    /// multi-frame animation table rather than literal text.
    pub fn plainText(self: Span) ?[]const u8 {
        return switch (self.animation) {
            .frames => null,
            .none, .pulse, .rotate => self.text,
        };
    }
};

/// Spans that a row lays out as one piece.
pub const Segment = []const Span;

/// The static display text of `segment`, omitting multi-frame animations.
pub fn plain(arena: std.mem.Allocator, segment: Segment) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (segment) |span| if (span.plainText()) |text| try out.appendSlice(arena, text);
    return out.items;
}

/// How a row looks around its segments.
pub const Frame = struct {
    /// What fills the cells that no segment takes, one cell wide. Null for
    /// nothing.
    fill: ?[]const u8 = null,
    /// Cells of fill at each end that no segment takes.
    pad: u16 = 0,
    /// The time, in Unix milliseconds, that picks the frame of a spinner.
    now_ms: i64 = 0,
    /// Terminal RGB palette for smooth color pulsing.
    palette: *const vaxis.Palette = &.{},
    /// Optional icon cache for macOS vector key glyphs in `.hint` spans.
    icons: ?*tui_icons.Icons = null,
    /// The look of the fill and of the segments that bring no color.
    style: vaxis.Style = .{},
};

const Piece = struct {
    text: []const vaxis.Segment,
    width: u16,
    spans: []const keycaps.Span = &.{},
    redraw_after_ms: ?u32 = null,
};

/// Lays out `segments` across `width` cells: 1 segment left-aligned, 2 at the
/// edges, 3+ evenly spaced. Empty segments reserve their slot. Overflowing
/// segments drop from the right; an overflowing first segment truncates. Shows
/// only each segment's first line.
pub fn row(
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    full: u16,
    segments: []const Segment,
    frame: Frame,
) std.mem.Allocator.Error!vxfw.Surface {
    const arena = ctx.arena;
    const pad = @min(frame.pad, full / 2);
    const width = full - 2 * pad;
    var pieces: std.ArrayList(Piece) = try .initCapacity(arena, segments.len);
    var total: usize = 0;
    for (segments) |segment| {
        const piece = try pieceOf(ctx, theme, segment, frame);
        pieces.appendAssumeCapacity(piece);
        total += piece.width;
    }
    while (pieces.items.len > 1 and total + gap * (pieces.items.len - 1) > width) {
        total -= pieces.pop().?.width;
    }

    var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(arena, pieces.items.len);
    const count = pieces.items.len;
    const free: usize = width -| total;
    var col: usize = pad;
    for (pieces.items, 0..) |piece, index| {
        const shown: u16 = @min(piece.width, width);
        if (shown > 0) {
            var drawn = try draw(ctx, piece.text, shown);
            drawn.redraw_after_ms = piece.redraw_after_ms;
            try keycaps.applySpans(arena, &drawn, 0, 0, shown, piece.spans);
            children.appendAssumeCapacity(.{
                .origin = .{ .row = 0, .col = @intCast(col) },
                .surface = drawn,
            });
        }
        // The room that is left goes between the segments, and what does not divide goes to the first ones.
        const between = count - 1;
        const share = if (between == 0) 0 else free / between + @intFromBool(index < free % between);
        col += shown + share;
    }
    var surface: vxfw.Surface = .{
        .size = .{ .width = full, .height = 1 },
        .widget = owner,
        .buffer = &.{},
        .children = children.items,
    };
    if (frame.fill) |fill| {
        surface.buffer = (try vxfw.Surface.init(arena, owner, surface.size)).buffer;
        @memset(surface.buffer, .{ .char = .{ .grapheme = fill, .width = 1 }, .style = frame.style });
    }
    return surface;
}

fn draw(ctx: vxfw.DrawContext, text: []const vaxis.Segment, width: u16) std.mem.Allocator.Error!vxfw.Surface {
    const rich = try ctx.arena.create(vxfw.RichText);
    rich.* = .{ .text = text, .softwrap = false, .overflow = .clip, .width_basis = .parent };
    return rich.widget().draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
}

fn blank(arena: std.mem.Allocator, width: usize) std.mem.Allocator.Error![]const u8 {
    if (width <= spaces.len) return spaces[0..width];
    const room = try arena.alloc(u8, width);
    @memset(room, ' ');
    return room;
}

fn pieceOf(
    ctx: vxfw.DrawContext,
    theme: *const Theme,
    segment: Segment,
    frame: Frame,
) std.mem.Allocator.Error!Piece {
    var text: std.ArrayList(vaxis.Segment) = try .initCapacity(ctx.arena, 3 * segment.len);
    var key_spans: std.ArrayList(keycaps.Span) = .empty;
    var width: usize = 0;
    var redraw_after_ms: ?u32 = null;
    for (segment) |span| {
        const over: vaxis.Style = if (span.resolved) |direct|
            direct
        else if (span.style.role == .normal) .{
            .bold = span.style.bold,
            .italic = span.style.italic,
        } else styleOf(theme, span.style);
        const style = merge(frame.style, over);
        switch (span.animation) {
            .frames => |interval_ms| {
                const frames = span.text;
                const spin_style = merge(style, theme.spinner);
                if (std.mem.eql(u8, frames, ui_spinner.default.frames)) if (frame.icons) |cache| {
                    const fg = tui_icons.styleForeground(spin_style, frame.palette);
                    const placed = try cache.resolveSpinner(
                        interval_ms,
                        frame.now_ms,
                        fg,
                        frame.palette,
                        ctx.cell_size,
                    );
                    if (placed) |icon| {
                        if (!cache.native_animation) redraw_after_ms = ui_spinner.earliest(
                            redraw_after_ms,
                            ui_spinner.untilStep(tui_icons.spinnerStepMs(interval_ms), frame.now_ms),
                        );
                        try key_spans.append(ctx.arena, .{
                            .col = @intCast(@min(width, std.math.maxInt(u16))),
                            .placed = icon,
                        });
                        text.appendAssumeCapacity(.{ .text = "  ", .style = spin_style });
                        width += 2;
                        continue;
                    }
                };
                const shown = ui_spinner.frameAt(frames, interval_ms, frame.now_ms);
                redraw_after_ms = ui_spinner.earliest(
                    redraw_after_ms,
                    ui_spinner.untilStep(interval_ms, frame.now_ms),
                );
                var widest: usize = 0;
                var each = std.mem.splitScalar(u8, frames, '\n');
                while (each.next()) |one| widest = @max(widest, ctx.stringWidth(one));
                text.appendAssumeCapacity(.{ .text = shown, .style = spin_style });
                const pad = widest - ctx.stringWidth(shown);
                if (pad > 0) text.appendAssumeCapacity(.{ .text = try blank(ctx.arena, pad), .style = style });
                width += widest;
                continue;
            },
            .pulse => |period_ms| {
                const whole = span.text;
                const line = whole[0 .. std.mem.findScalar(u8, whole, '\n') orelse whole.len];
                if (span.icon == null) if (tui_icons.pulseIconName(line)) |dot_name| if (frame.icons) |cache| {
                    const fg = tui_icons.styleForeground(style, frame.palette);
                    if (try cache.resolvePulse(dot_name, period_ms, fg, frame.palette, ctx.cell_size)) |placed| {
                        try key_spans.append(ctx.arena, .{
                            .col = @intCast(@min(width, std.math.maxInt(u16))),
                            .placed = placed,
                        });
                        text.appendAssumeCapacity(.{ .text = " ", .style = style });
                        width += 1;
                        continue;
                    }
                };
            },
            .rotate => |period_ms| {
                const whole = span.text;
                const line = whole[0 .. std.mem.findScalar(u8, whole, '\n') orelse whole.len];
                if (span.icon == null) if (tui_icons.rotateIconName(line)) |dot_name| if (frame.icons) |cache| {
                    const fg = tui_icons.styleForeground(style, frame.palette);
                    if (try cache.resolveRotate(
                        dot_name,
                        period_ms,
                        frame.now_ms,
                        fg,
                        frame.palette,
                        ctx.cell_size,
                    )) |placed| {
                        if (!cache.native_animation) redraw_after_ms = ui_spinner.earliest(
                            redraw_after_ms,
                            ui_spinner.untilStep(tui_icons.rotateGapMs(dot_name, period_ms), frame.now_ms),
                        );
                        try key_spans.append(ctx.arena, .{
                            .col = @intCast(@min(width, std.math.maxInt(u16))),
                            .placed = placed,
                        });
                        text.appendAssumeCapacity(.{ .text = " ", .style = style });
                        width += 1;
                        continue;
                    }
                };
            },
            .none => {},
        }
        const rendered_style = switch (span.animation) {
            .pulse => |period_ms| pulsing: {
                const interval_ms = ui_spinner.pulseInterval(period_ms, frame.palette, style);
                redraw_after_ms = ui_spinner.earliest(
                    redraw_after_ms,
                    ui_spinner.untilStep(interval_ms, frame.now_ms),
                );
                break :pulsing ui_spinner.pulseStyle(style, period_ms, frame.now_ms, frame.palette);
            },
            .none, .frames, .rotate => style,
        };
        const whole = span.text;
        const line = whole[0 .. std.mem.findScalar(u8, whole, '\n') orelse whole.len];
        if (span.icon) |icon_name| {
            var placed_icon = false;
            if (frame.icons) |cache| {
                const fg = tui_icons.styleForeground(rendered_style, frame.palette);
                if (try cache.resolve(icon_name, fg, frame.palette, ctx.cell_size)) |placed| {
                    try key_spans.append(ctx.arena, .{
                        .col = @intCast(@min(width, std.math.maxInt(u16))),
                        .placed = placed,
                    });
                    const pad_cols: usize = placed.cols + @intFromBool(line.len > 0);
                    text.appendAssumeCapacity(.{ .text = try blank(ctx.arena, pad_cols), .style = rendered_style });
                    width += pad_cols;
                    placed_icon = true;
                }
            }
            if (!placed_icon and span.fallback.len > 0) {
                text.appendAssumeCapacity(.{ .text = span.fallback, .style = rendered_style });
                width += ctx.stringWidth(span.fallback);
                if (line.len > 0) {
                    text.appendAssumeCapacity(.{ .text = " ", .style = rendered_style });
                    width += 1;
                }
            }
        }
        if (line.len > 0) {
            if (span.icon == null and span.animation == .none) if (glyphIconName(line)) |icon_name| {
                if (frame.icons) |cache| {
                    const fg = tui_icons.styleForeground(rendered_style, frame.palette);
                    if (try cache.resolveCols(icon_name, 1, fg, frame.palette, ctx.cell_size)) |placed| {
                        try key_spans.append(ctx.arena, .{
                            .col = @intCast(@min(width, std.math.maxInt(u16))),
                            .placed = placed,
                        });
                        text.appendAssumeCapacity(.{ .text = " ", .style = rendered_style });
                        width += 1;
                        if (line.len < whole.len) break;
                        continue;
                    }
                }
            };
            if (span.style.role == .hint and span.animation == .none) {
                if (try keycaps.renderHintLine(
                    ctx.arena,
                    ctx,
                    line,
                    frame.icons,
                    rendered_style,
                    frame.palette,
                )) |rendered| {
                    const base: u16 = @intCast(@min(width, std.math.maxInt(u16)));
                    for (rendered.spans) |item| {
                        try key_spans.append(ctx.arena, .{ .col = base +| item.col, .placed = item.placed });
                    }
                    text.appendAssumeCapacity(.{ .text = rendered.text, .style = rendered_style });
                    width += rendered.width;
                    if (line.len < whole.len) break;
                    continue;
                }
            }
            text.appendAssumeCapacity(.{ .text = line, .style = rendered_style });
            width += ctx.stringWidth(line);
        }
        if (line.len < whole.len) break;
    }
    return .{
        .text = text.items,
        .width = @intCast(@min(width, std.math.maxInt(u16))),
        .spans = key_spans.items,
        .redraw_after_ms = redraw_after_ms,
    };
}

fn glyphIconName(line: []const u8) ?[]const u8 {
    if (tui_icons.pulseIconName(line)) |name| return name;
    if (std.mem.eql(u8, line, "\u{25b8}")) return "chevron-right";
    if (std.mem.eql(u8, line, "\u{25be}")) return "chevron-down";
    return null;
}

const testing = std.testing;

test "status dot spans and context pill icons render via vector cache and fall back to text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 30, .height = 1 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const seg: Segment = &.{
        .{ .text = "\u{25cf}" },
        .{ .text = " " },
        .{ .text = "50.0%", .icon = tui_icons.pillName(50.0), .fallback = tui_icons.pillFallback(50.0) },
        .{ .text = " " },
        .{ .text = "", .icon = tui_icons.ringName(50.0) },
        .{ .text = "\u{25b8}" },
        .{ .text = "\u{25be}" },
    };
    const surface = try row(ctx, owner, &themes.default, 30, &.{seg}, .{ .icons = &icons });
    const drawn = surface.children[0].surface;
    const dot = drawn.imageAt(0, 0) orelse return error.TestUnexpectedResult;
    const pill = drawn.imageAt(2, 0) orelse return error.TestUnexpectedResult;
    const ring = drawn.imageAt(13, 0) orelse return error.TestUnexpectedResult;
    const right = drawn.imageAt(15, 0) orelse return error.TestUnexpectedResult;
    const down = drawn.imageAt(16, 0) orelse return error.TestUnexpectedResult;
    try testing.expect(dot.img_id != pill.img_id);
    try testing.expect(pill.img_id != ring.img_id);
    try testing.expect(right.img_id != down.img_id);
    try testing.expectEqual(@as(u16, tui_icons.pill_cols), pill.cols);
    try testing.expectEqual(@as(u16, tui_icons.icon_cols), ring.cols);
    try testing.expectEqual(@as(u16, 1), right.cols);
    try testing.expectEqual(@as(u16, 1), down.cols);

    const plain_surface = try row(ctx, owner, &themes.default, 30, &.{seg}, .{});
    const plain_buf = plain_surface.children[0].surface.buffer;
    try testing.expect(plain_surface.children[0].surface.imageAt(2, 0) == null);
    try testing.expectEqualStrings("\u{2501}", plain_buf[2].char.grapheme);
    try testing.expectEqualStrings("\u{2501}", plain_buf[3].char.grapheme);
    try testing.expectEqualStrings("\u{2500}", plain_buf[4].char.grapheme);
    try testing.expectEqualStrings("\u{2500}", plain_buf[5].char.grapheme);
}

test "default spinner span renders rotating and native-animated vector frames when icons are enabled" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const working: Segment = &.{
        .{ .text = ui_spinner.default.frames, .animation = .{ .frames = ui_spinner.default.interval_ms } },
        .{ .text = " Working" },
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    var cycled: tui_icons.Icons = .init(testing.allocator);
    defer cycled.deinit();
    const first = try row(ctx, owner, &themes.default, 20, &.{working}, .{ .now_ms = 0, .icons = &cycled });
    const next = try row(ctx, owner, &themes.default, 20, &.{working}, .{ .now_ms = 83, .icons = &cycled });
    const id0 = first.children[0].surface.imageAt(0, 0) orelse return error.TestUnexpectedResult;
    const id1 = next.children[0].surface.imageAt(0, 0) orelse return error.TestUnexpectedResult;
    try testing.expect(id0.img_id != id1.img_id);

    var term: images.TestTerminal = undefined;
    try term.init(testing.io);
    defer term.deinit();
    var native: tui_icons.Icons = .init(testing.allocator);
    defer native.deinit();
    native.ids.vx = &term.vx;
    native.native_animation = true;
    const n0 = try row(ctx, owner, &themes.default, 20, &.{working}, .{ .now_ms = 0, .icons = &native });
    const n1 = try row(ctx, owner, &themes.default, 20, &.{working}, .{ .now_ms = 83, .icons = &native });
    const nid0 = n0.children[0].surface.imageAt(0, 0) orelse return error.TestUnexpectedResult;
    const nid1 = n1.children[0].surface.imageAt(0, 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(nid0.img_id, nid1.img_id);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try native.send(&term.vx, &out.writer, try term.show(&.{nid0.img_id}));
    try testing.expect(std.mem.find(u8, out.written(), "a=f,") != null);
    try testing.expect(std.mem.find(u8, out.written(), "a=a,") != null);
}

test "pulsing dot uses native kitty animation when supported and unicode fallback otherwise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const job: Segment = &.{
        .{ .text = "\u{25cf}", .resolved = themes.default.running, .animation = .{ .pulse = 1400 } },
        .{ .text = " #1" },
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };
    var palette: vaxis.Palette = .{};
    palette.record(.{ .kind = .bg, .value = .{ 0, 0, 0 } });
    palette.record(.{ .kind = .{ .index = 4 }, .value = .{ 100, 150, 200 } });

    var fallback: tui_icons.Icons = .init(testing.allocator);
    defer fallback.deinit();
    const f0 = try row(ctx, owner, &themes.default, 20, &.{job}, .{
        .now_ms = 0,
        .palette = &palette,
        .icons = &fallback,
    });
    const f1 = try row(ctx, owner, &themes.default, 20, &.{job}, .{
        .now_ms = 700,
        .palette = &palette,
        .icons = &fallback,
    });
    try testing.expectEqual(@as(usize, 0), fallback.entries.items.len);
    try testing.expectEqual(null, f0.children[0].surface.imageAt(0, 0));
    try testing.expectEqualStrings("\u{25cf}", f0.children[0].surface.buffer[0].char.grapheme);
    try testing.expect(!f0.children[0].surface.buffer[0].style.eql(f1.children[0].surface.buffer[0].style));

    var native: tui_icons.Icons = .init(testing.allocator);
    defer native.deinit();
    native.native_animation = true;
    const n0 = try row(ctx, owner, &themes.default, 20, &.{job}, .{
        .now_ms = 0,
        .palette = &palette,
        .icons = &native,
    });
    const n1 = try row(ctx, owner, &themes.default, 20, &.{job}, .{
        .now_ms = 700,
        .palette = &palette,
        .icons = &native,
    });
    const nid0 = n0.children[0].surface.imageAt(0, 0) orelse return error.TestUnexpectedResult;
    const nid1 = n1.children[0].surface.imageAt(0, 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(nid0.img_id, nid1.img_id);
    try testing.expectEqual(@as(usize, 1), native.entries.items.len);
}

test "spinner span renders current frame in widest-frame width" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    var theme = themes.default;
    theme.spinner = .{ .fg = .{ .index = 2 } };
    const working: Segment = &.{ .{ .text = "x\nyy", .animation = .{ .frames = 100 } }, .{ .text = " Working" } };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .now = .zero,
        .cell_size = .{},
    };
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };

    const surface = try row(
        ctx,
        owner,
        &theme,
        20,
        &.{working},
        .{ .now_ms = 1_000, .style = .{ .fg = .{ .index = 5 } } },
    );
    const drawn = surface.children[0].surface;

    try testing.expectEqualStrings("x", drawn.readCell(0, 0).char.grapheme);
    try testing.expectEqual(vaxis.Color{ .index = 2 }, drawn.readCell(0, 0).style.fg);
    try testing.expectEqualStrings("W", drawn.readCell(3, 0).char.grapheme);
    try testing.expectEqual(vaxis.Color{ .index = 5 }, drawn.readCell(3, 0).style.fg);

    const later = (try row(ctx, owner, &theme, 20, &.{working}, .{ .now_ms = 1_100 })).children[0].surface;
    try testing.expectEqualStrings("y", later.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("W", later.readCell(3, 0).char.grapheme);
}

test "a spinner whose frames differ widely in width keeps the text after it in place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const theme = themes.default;
    const working: Segment = &.{
        .{ .text = "x\nyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy", .animation = .{ .frames = 100 } },
        .{ .text = " Working" },
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 60, .height = 1 },
        .now = .zero,
        .cell_size = .{},
    };
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };

    const surface = try row(ctx, owner, &theme, 60, &.{working}, .{ .now_ms = 1_000 });
    const drawn = surface.children[0].surface;
    try testing.expectEqualStrings("x", drawn.readCell(0, 0).char.grapheme);
    try testing.expectEqualStrings("W", drawn.readCell(31, 0).char.grapheme);
}

test "span icon places vector image before text when icons are enabled" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const theme = themes.default;
    const seg: Segment = &.{
        .{ .text = "#4 " },
        .{ .text = "lua", .icon = "code" },
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 40, .height = 1 },
        .now = .zero,
        .cell_size = .{ .width = 16, .height = 32 },
    };
    const owner: vxfw.Widget = .{ .userdata = undefined, .drawFn = undefined };

    const plain_surf = (try row(ctx, owner, &theme, 40, &.{seg}, .{})).children[0].surface;
    try testing.expectEqualStrings("l", plain_surf.readCell(3, 0).char.grapheme);
    try testing.expect(plain_surf.imageAt(3, 0) == null);

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const icon_surf = (try row(ctx, owner, &theme, 40, &.{seg}, .{ .icons = &icons })).children[0].surface;
    try testing.expect(icon_surf.imageAt(3, 0) != null);
    try testing.expectEqualStrings("l", icon_surf.readCell(6, 0).char.grapheme);
}

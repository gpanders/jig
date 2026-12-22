//! macOS vector modifier and special-key glyph layout for keyboard hints.

const std = @import("std");
const builtin = @import("builtin");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_icons = @import("../icons.zig");
const keys = @import("../keys.zig");
const ui_spinner = @import("../spinner.zig");

/// Whether the host platform defaults to macOS keycap glyphs.
pub const native_macos: bool = builtin.os.tag == .macos;

/// One vector key glyph positioned within a rendered hint string.
pub const Span = struct {
    col: u16,
    placed: tui_icons.Placement,
};

/// A rendered key or hint line with placeholder spaces and overlaid vector spans.
pub const Rendered = struct {
    text: []const u8,
    width: u16,
    spans: []const Span,
};

/// Resolves a canonical key or key sequence (such as `alt+up` or `ctrl+s>v`)
/// into macOS vector modifier and special-key glyphs on macOS. Returns null
/// when disabled, on non-macOS hosts, when `raw` is not a key sequence, or
/// when no vector glyphs apply.
pub fn renderKey(
    arena: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    raw: []const u8,
    icons: ?*tui_icons.Icons,
    style: vaxis.Style,
    palette: *const ui_spinner.Palette,
) std.mem.Allocator.Error!?Rendered {
    if (!native_macos) return null;
    return renderKeyExplicit(arena, ctx, raw, icons, style, palette);
}

/// Same as `renderKey`, independent of host OS for deterministic testing.
pub fn renderKeyExplicit(
    arena: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    raw: []const u8,
    icons: ?*tui_icons.Icons,
    style: vaxis.Style,
    palette: *const ui_spinner.Palette,
) std.mem.Allocator.Error!?Rendered {
    const cache = icons orelse return null;
    if (!cache.enabled or raw.len == 0) return null;
    const seq = keys.parseSequence(raw) catch return null;
    if (seq.mode != null or seq.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(Span) = .empty;
    var col: u16 = 0;
    const fg = tui_icons.styleForeground(style, palette);

    for (seq.slice(), 0..) |key, i| {
        if (i > 0) {
            try out.appendSlice(arena, " \u{203a} ");
            col +|= 3;
        }
        try appendKey(arena, ctx, &out, &spans, &col, key, cache, fg, palette);
    }
    if (spans.items.len == 0) return null;
    return .{ .text = out.items, .width = col, .spans = spans.items };
}

/// Replaces leading key tokens in ` · `-separated hint clauses (such as
/// `"alt+up Recall queued · alt+enter Send now"` or `"esc interrupt"`) with
/// macOS vector key glyphs. Returns null when nothing was vectorized.
pub fn renderHintLine(
    arena: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    line: []const u8,
    icons: ?*tui_icons.Icons,
    style: vaxis.Style,
    palette: *const ui_spinner.Palette,
) std.mem.Allocator.Error!?Rendered {
    if (!native_macos) return null;
    return renderHintLineExplicit(arena, ctx, line, icons, style, palette);
}

/// Same as `renderHintLine`, independent of host OS for deterministic testing.
pub fn renderHintLineExplicit(
    arena: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    line: []const u8,
    icons: ?*tui_icons.Icons,
    style: vaxis.Style,
    palette: *const ui_spinner.Palette,
) std.mem.Allocator.Error!?Rendered {
    const cache = icons orelse return null;
    if (!cache.enabled or line.len == 0) return null;

    const sep = " \u{b7} ";
    var out: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(Span) = .empty;
    var col: u16 = 0;
    var clauses = std.mem.splitSequence(u8, line, sep);
    var first = true;
    while (clauses.next()) |clause| {
        if (!first) {
            try out.appendSlice(arena, sep);
            col +|= @intCast(ctx.stringWidth(sep));
        }
        first = false;
        try appendClause(arena, ctx, &out, &spans, &col, clause, cache, style, palette);
    }
    if (spans.items.len == 0) return null;
    return .{ .text = out.items, .width = col, .spans = spans.items };
}

/// Writes `spans` onto `surface` at `(base_col, row)` within `limit_col`.
pub fn applySpans(
    surface: *vxfw.Surface,
    base_col: u16,
    row: u16,
    limit_col: u16,
    spans: []const Span,
) void {
    if (row >= surface.size.height) return;
    const max_col = @min(limit_col, surface.size.width);
    const row_start = @as(usize, row) * @as(usize, surface.size.width);
    for (spans) |span| {
        const col = base_col +| span.col;
        if (col +| span.placed.cols > max_col) continue;
        surface.buffer[row_start + col].image = .{
            .img_id = span.placed.id,
            .options = .{ .size = .{ .rows = span.placed.rows, .cols = span.placed.cols } },
        };
    }
}

fn appendClause(
    arena: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    out: *std.ArrayList(u8),
    spans: *std.ArrayList(Span),
    col: *u16,
    clause: []const u8,
    cache: *tui_icons.Icons,
    style: vaxis.Style,
    palette: *const ui_spinner.Palette,
) std.mem.Allocator.Error!void {
    const lead_spaces = countLeadingSpaces(clause);
    if (lead_spaces > 0) {
        try out.appendSlice(arena, clause[0..lead_spaces]);
        col.* +|= @intCast(lead_spaces);
    }
    const trimmed = clause[lead_spaces..];
    const space_idx = std.mem.findScalar(u8, trimmed, ' ') orelse trimmed.len;
    const token = trimmed[0..space_idx];
    const suffix = trimmed[space_idx..];

    if (try renderKeyExplicit(arena, ctx, token, cache, style, palette)) |rendered| {
        for (rendered.spans) |span| {
            try spans.append(arena, .{ .col = col.* +| span.col, .placed = span.placed });
        }
        try out.appendSlice(arena, rendered.text);
        col.* +|= rendered.width;
    } else {
        try out.appendSlice(arena, token);
        col.* +|= @intCast(ctx.stringWidth(token));
    }
    if (suffix.len > 0) {
        try out.appendSlice(arena, suffix);
        col.* +|= @intCast(ctx.stringWidth(suffix));
    }
}

fn countLeadingSpaces(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len and text[i] == ' ') : (i += 1) {}
    return i;
}

fn appendKey(
    arena: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    out: *std.ArrayList(u8),
    spans: *std.ArrayList(Span),
    col: *u16,
    key: keys.Key,
    cache: *tui_icons.Icons,
    fg: vaxis.Color,
    palette: *const ui_spinner.Palette,
) std.mem.Allocator.Error!void {
    const mods = [_]struct { active: bool, icon: []const u8, fallback: []const u8 }{
        .{ .active = key.mods.ctrl, .icon = "key-ctrl", .fallback = "ctrl+" },
        .{ .active = key.mods.alt, .icon = "key-alt", .fallback = "alt+" },
        .{ .active = key.mods.shift, .icon = "key-shift", .fallback = "shift+" },
        .{ .active = key.mods.super, .icon = "key-cmd", .fallback = "super+" },
    };
    const has_mods = key.mods.ctrl or key.mods.alt or key.mods.shift or key.mods.super;
    for (mods) |entry| {
        if (!entry.active) continue;
        try appendIconOrText(arena, ctx, out, spans, col, cache, entry.icon, entry.fallback, fg, palette);
    }
    switch (key.base) {
        .named => |named| {
            if (namedIcon(named)) |icon_name| {
                try appendIconOrText(
                    arena,
                    ctx,
                    out,
                    spans,
                    col,
                    cache,
                    icon_name,
                    @tagName(named),
                    fg,
                    palette,
                );
            } else {
                const label = namedFallback(named);
                try out.appendSlice(arena, label);
                col.* +|= @intCast(ctx.stringWidth(label));
            }
        },
        .char => |cp| {
            const shown: u21 = if (has_mods and cp >= 'a' and cp <= 'z') cp - 32 else cp;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(shown, &buf) catch return;
            try out.appendSlice(arena, buf[0..n]);
            col.* +|= @intCast(ctx.stringWidth(buf[0..n]));
        },
    }
}

fn appendIconOrText(
    arena: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    out: *std.ArrayList(u8),
    spans: *std.ArrayList(Span),
    col: *u16,
    cache: *tui_icons.Icons,
    icon_name: []const u8,
    fallback: []const u8,
    fg: vaxis.Color,
    palette: *const ui_spinner.Palette,
) std.mem.Allocator.Error!void {
    if (try cache.resolve(icon_name, fg, palette, ctx.cell_size)) |placed| {
        try spans.append(arena, .{ .col = col.*, .placed = placed });
        for (0..placed.cols) |_| try out.append(arena, ' ');
        col.* +|= placed.cols;
        return;
    }
    try out.appendSlice(arena, fallback);
    col.* +|= @intCast(ctx.stringWidth(fallback));
}

fn namedIcon(named: keys.Named) ?[]const u8 {
    return switch (named) {
        .esc => "key-esc",
        .enter => "key-enter",
        .tab => "key-tab",
        .space => "key-space",
        .backspace => "key-backspace",
        .delete => "key-delete",
        .up => "key-up",
        .down => "key-down",
        .left => "key-left",
        .right => "key-right",
        .pageup => "key-pageup",
        .pagedown => "key-pagedown",
        .home => "key-home",
        .end => "key-end",
        else => null,
    };
}

fn namedFallback(named: keys.Named) []const u8 {
    return switch (named) {
        .insert => "Ins",
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .f12 => "F12",
        else => @tagName(named),
    };
}

const testing = std.testing;

test "renderKeyExplicit converts modifiers, uppercase letters, sequences, and named keys" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 80, .height = 1 },
        .cell_size = .{ .width = 16, .height = 32 },
    };

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const palette: ui_spinner.Palette = .{};

    const up = (try renderKeyExplicit(arena, ctx, "alt+up", &icons, .{}, &palette)).?;
    try testing.expectEqual(@as(usize, 2), up.spans.len);
    try testing.expectEqual(@as(u16, 0), up.spans[0].col);
    try testing.expectEqual(@as(u16, 2), up.spans[1].col);
    try testing.expectEqual(@as(u16, 4), up.width);

    const seq = (try renderKeyExplicit(arena, ctx, "ctrl+s>shift+s", &icons, .{}, &palette)).?;
    try testing.expectEqual(@as(usize, 2), seq.spans.len);
    try testing.expectEqualStrings("  S \u{203a}   S", seq.text);

    try testing.expectEqual(@as(?Rendered, null), try renderKeyExplicit(arena, ctx, "current", &icons, .{}, &palette));
    try testing.expectEqual(@as(?Rendered, null), try renderKeyExplicit(arena, ctx, "j", &icons, .{}, &palette));
}

test "renderHintLineExplicit vectorizes leading keys in dot-separated hint clauses" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 80, .height = 1 },
        .cell_size = .{ .width = 16, .height = 32 },
    };

    var icons: tui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const palette: ui_spinner.Palette = .{};

    const line = (try renderHintLineExplicit(
        arena,
        ctx,
        "alt+up Recall queued \u{b7} alt+enter Send now",
        &icons,
        .{},
        &palette,
    )).?;
    try testing.expectEqual(@as(usize, 4), line.spans.len);
    try testing.expectEqual(@as(u16, 0), line.spans[0].col);
    try testing.expectEqual(@as(u16, 2), line.spans[1].col);
    try testing.expect(std.mem.find(u8, line.text, "Recall queued") != null);
    try testing.expect(std.mem.find(u8, line.text, "Send now") != null);
    try testing.expect(std.mem.find(u8, line.text, "alt+") == null);

    try testing.expectEqual(
        @as(?Rendered, null),
        try renderHintLineExplicit(arena, ctx, "Press enter to continue", &icons, .{}, &palette),
    );
}

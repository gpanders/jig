//! A modal box of labeled fields and tables. A field can have a button that
//! copies a value.

const Info = @This();

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Allocator = std.mem.Allocator;
const themes = @import("theme.zig");
const Theme = themes.Theme;
const view_text = @import("text.zig");
const ui_icons = @import("../icons.zig");
const ui_spinner = @import("../spinner.zig");

const max_width = 96;
const button = "Copy";
const hint_copy = "Click Copy \u{00b7} Esc close";
const hint_copy_icon = "Click icon to copy \u{00b7} Esc close";
const hint_close = "Esc close";
pub const copied_feedback_ms: i64 = 1500;

gpa: Allocator,
/// Holds the shown title, fields and tables.
content: std.heap.ArenaAllocator,
open: bool = false,
title: []const u8 = "",
fields: []const Field = &.{},
tables: []const Table = &.{},
/// The box on the screen after the last draw.
bounds: ?Rect = null,
/// The copy buttons on the screen after the last draw.
buttons: std.ArrayList(Button) = .empty,
hovered_field: ?u32 = null,
copied_field: ?u32 = null,
copied_until_ms: ?i64 = null,

pub const Field = struct {
    label: []const u8,
    value: []const u8,
    copy: ?Copy = null,
};

/// A value that a button copies.
pub const Copy = struct {
    /// Label shown in the copy confirmation notice, such as "session ID".
    name: []const u8,
    value: []const u8,
};

/// A table under the fields. The first row is the header. The first column
/// aligns left and the others align right.
pub const Table = struct {
    title: []const u8,
    rows: []const []const []const u8,
};

pub const Click = union(enum) {
    /// The click was in the box and not on a button.
    none,
    copy: Copy,
    /// The click was outside the box.
    close,
};

const Rect = struct {
    row: u16,
    col: u16,
    height: u16,
    width: u16,

    fn contains(self: Rect, row: u16, col: u16) bool {
        return row >= self.row and row - self.row < self.height and
            col >= self.col and col - self.col < self.width;
    }
};

const Button = struct {
    rect: Rect,
    field: u32,
};

pub fn init(gpa: Allocator) Info {
    return .{ .gpa = gpa, .content = .init(gpa) };
}

pub fn deinit(self: *Info) void {
    self.content.deinit();
    self.buttons.deinit(self.gpa);
    self.* = undefined;
}

/// Replaces the displayed content with copies of `fields` and `tables` under
/// `title`.
pub fn show(self: *Info, title: []const u8, fields: []const Field, tables: []const Table) Allocator.Error!void {
    self.close();
    errdefer self.close();
    const arena = self.content.allocator();
    self.title = try arena.dupe(u8, title);
    const fields_copy = try arena.alloc(Field, fields.len);
    for (fields, fields_copy) |field, *copy| {
        copy.* = .{
            .label = try arena.dupe(u8, field.label),
            .value = try arena.dupe(u8, field.value),
            .copy = if (field.copy) |c| .{
                .name = try arena.dupe(u8, c.name),
                .value = try arena.dupe(u8, c.value),
            } else null,
        };
    }
    const tables_copy = try arena.alloc(Table, tables.len);
    for (tables, tables_copy) |table, *copy| {
        const columns = if (table.rows.len > 0) table.rows[0].len else 0;
        const rows = try arena.alloc([]const []const u8, table.rows.len);
        for (table.rows, rows) |row, *row_copy| {
            std.debug.assert(row.len == columns);
            const cells = try arena.alloc([]const u8, row.len);
            for (row, cells) |cell, *cell_copy| cell_copy.* = try arena.dupe(u8, cell);
            row_copy.* = cells;
        }
        copy.* = .{ .title = try arena.dupe(u8, table.title), .rows = rows };
    }
    self.fields = fields_copy;
    self.tables = tables_copy;
    self.open = true;
}

pub fn close(self: *Info) void {
    _ = self.content.reset(.retain_capacity);
    self.open = false;
    self.title = "";
    self.fields = &.{};
    self.tables = &.{};
    self.bounds = null;
    self.buttons.clearRetainingCapacity();
    self.hovered_field = null;
    self.copied_field = null;
    self.copied_until_ms = null;
}

pub fn isOpen(self: *const Info) bool {
    return self.open;
}

/// Whether screen cell `(row, col)` is on a copy button.
pub fn hover(self: *const Info, row: u16, col: u16) bool {
    for (self.buttons.items) |item| if (item.rect.contains(row, col)) return true;
    return false;
}

/// Updates the hovered copy button from screen cell `(row, col)`.
pub fn setHover(self: *Info, row: u16, col: u16) struct { hovered: bool, changed: bool } {
    var next: ?u32 = null;
    for (self.buttons.items) |item| {
        if (item.rect.contains(row, col)) {
            next = item.field;
            break;
        }
    }
    const changed = next != self.hovered_field;
    self.hovered_field = next;
    return .{ .hovered = next != null, .changed = changed };
}

/// Sets when the copied checkmark feedback expires, in monotonic milliseconds.
pub fn setCopiedUntil(self: *Info, until_ms: i64) void {
    self.copied_until_ms = until_ms;
}

/// Clears copied checkmark feedback once `now_ms` reaches its deadline.
pub fn expireCopied(self: *Info, now_ms: i64) bool {
    const until = self.copied_until_ms orelse return false;
    if (now_ms < until) return false;
    self.copied_field = null;
    self.copied_until_ms = null;
    return true;
}

/// The result of a left click at screen cell `(row, col)`.
pub fn click(self: *Info, row: u16, col: u16) Click {
    for (self.buttons.items) |item| {
        if (item.rect.contains(row, col)) {
            self.copied_field = item.field;
            // lint-ignore: J011 -- buttons are only appended for fields with non-null copy
            return .{ .copy = self.fields[item.field].copy.? };
        }
    }
    const bounds = self.bounds orelse return .none;
    return if (bounds.contains(row, col)) .none else .close;
}

/// Draws the box in the middle of a screen of `size`, or returns null when
/// it is closed or the screen is too small.
pub fn draw(
    self: *Info,
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    icons: ?*ui_icons.Icons,
    size: vxfw.Size,
) Allocator.Error!?vxfw.SubSurface {
    self.bounds = null;
    self.buttons.clearRetainingCapacity();
    if (!self.open or size.width < 16 or size.height < 6) return null;
    const width: u16 = @min(size.width -| 2, max_width);
    const inner = width - 4;
    const body_max = size.height -| 4;

    var body: std.ArrayList(vxfw.SubSurface) = .empty;
    var hits: std.ArrayList(Button) = .empty;
    const copies = self.hasCopies();
    const use_icons = icons != null;
    var row = try self.drawFields(ctx, owner, theme, palette, icons, inner, body_max, copies, &body, &hits);
    row = try self.drawTables(ctx, theme, inner, body_max, row, &body);

    const body_height = @min(row, body_max);
    const height = body_height + 4;
    const surface = try self.drawFrame(
        ctx,
        owner,
        theme,
        palette,
        icons,
        width,
        height,
        body_height,
        copies,
        use_icons,
        body.items,
    );

    const top: u16 = (size.height - height) / 2;
    const left: u16 = (size.width - width) / 2;
    errdefer self.buttons.clearRetainingCapacity();
    for (hits.items) |hit| {
        if (hit.rect.row >= body_height) continue;
        var moved = hit;
        moved.rect.row += top + 1;
        moved.rect.col += left + 2;
        try self.buttons.append(self.gpa, moved);
    }
    self.bounds = .{ .row = top, .col = left, .height = height, .width = width };
    return .{ .origin = .{ .row = top, .col = left }, .surface = surface };
}

fn hasCopies(self: *const Info) bool {
    for (self.fields) |field| if (field.copy != null) return true;
    return false;
}

fn drawFields(
    self: *const Info,
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    icons: ?*ui_icons.Icons,
    inner: u16,
    body_max: u16,
    copies: bool,
    body: *std.ArrayList(vxfw.SubSurface),
    hits: *std.ArrayList(Button),
) Allocator.Error!u16 {
    const arena = ctx.arena;
    const button_width: u16 = if (icons != null) ui_icons.icon_cols else @intCast(ctx.stringWidth(button));
    const button_room: u16 = if (copies) button_width + 2 else 0;
    const max_label: u16 = inner -| button_room -| 1;
    var label_width: u16 = 0;
    for (self.fields) |field| {
        const w: u16 = @intCast(@min(ctx.stringWidth(field.label) + 1, max_label));
        label_width = @max(label_width, w);
    }
    const value_width: u16 = @max(inner -| label_width -| button_room, 1);
    std.debug.assert(label_width + value_width + button_room <= inner);

    var row: u16 = 0;
    for (self.fields, 0..) |field, index| {
        if (row >= body_max) break;
        const label = try line(ctx, &.{.{ .text = field.label, .style = theme.role(.muted) }}, label_width);
        try body.append(arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = label });
        const value = try wrapped(ctx, &.{.{ .text = field.value }}, value_width, body_max - row);
        try body.append(arena, .{ .origin = .{ .row = row, .col = label_width }, .surface = value });
        if (field.copy != null) {
            const field_idx: u32 = @intCast(index);
            const col = inner - button_width;
            const drawn = try self.drawCopyButton(ctx, owner, theme, palette, icons, field_idx, button_width);
            try body.append(arena, .{ .origin = .{ .row = row, .col = col }, .surface = drawn });
            try hits.append(arena, .{
                .rect = .{ .row = row, .col = col, .height = 1, .width = button_width },
                .field = field_idx,
            });
        }
        row += @max(value.size.height, 1);
    }
    return row;
}

fn drawCopyButton(
    self: *const Info,
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    icons: ?*ui_icons.Icons,
    field_idx: u32,
    button_width: u16,
) Allocator.Error!vxfw.Surface {
    const is_copied = self.copied_field == field_idx;
    const is_hovered = self.hovered_field == field_idx;
    if (icons) |cache| {
        const icon_name: []const u8 = if (is_copied) "check" else "copy";
        const color = if (is_copied)
            theme.role(.added).fg
        else if (is_hovered)
            theme.strong.fg
        else
            theme.role(.accent).fg;
        if (try cache.resolve(icon_name, color, palette, ctx.cell_size)) |placement| {
            return ui_icons.iconSurface(ctx.arena, owner, placement, .{});
        }
    }
    const style = if (is_copied)
        theme.role(.added)
    else if (is_hovered)
        theme.strong
    else
        theme.role(.accent);
    return line(ctx, &.{.{ .text = button, .style = style }}, button_width);
}

fn drawTables(
    self: *const Info,
    ctx: vxfw.DrawContext,
    theme: *const Theme,
    inner: u16,
    body_max: u16,
    start_row: u16,
    body: *std.ArrayList(vxfw.SubSurface),
) Allocator.Error!u16 {
    const arena = ctx.arena;
    var row = start_row;
    for (self.tables) |table| {
        if (row > 0) row += 1;
        if (row >= body_max) break;
        const heading = try line(ctx, &.{.{ .text = table.title, .style = theme.strong }}, inner);
        try body.append(arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = heading });
        row += 1;
        const columns = if (table.rows.len > 0) table.rows[0].len else 0;
        const widths = try arena.alloc(usize, columns);
        @memset(widths, 0);
        for (table.rows) |cells| {
            std.debug.assert(cells.len == columns);
            for (cells, widths) |cell, *most| most.* = @max(most.*, ctx.stringWidth(cell));
        }
        for (table.rows, 0..) |cells, index| {
            if (row >= body_max) break;
            var text: std.ArrayList(u8) = .empty;
            for (cells, widths, 0..) |cell, most, column| {
                const pad = most - ctx.stringWidth(cell);
                if (column > 0) try text.appendNTimes(arena, ' ', 2 + pad);
                try text.appendSlice(arena, cell);
                if (column == 0) try text.appendNTimes(arena, ' ', pad);
            }
            const style = if (index == 0) theme.role(.muted) else vaxis.Style{};
            const drawn = try line(ctx, &.{.{ .text = text.items, .style = style }}, inner);
            try body.append(arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = drawn });
            row += 1;
        }
    }
    return row;
}

fn drawFrame(
    self: *const Info,
    ctx: vxfw.DrawContext,
    owner: vxfw.Widget,
    theme: *const Theme,
    palette: *const ui_spinner.Palette,
    icons: ?*ui_icons.Icons,
    width: u16,
    height: u16,
    body_height: u16,
    copies: bool,
    use_icons: bool,
    body: []const vxfw.SubSurface,
) Allocator.Error!vxfw.Surface {
    const arena = ctx.arena;
    const inner = width - 4;
    var surface = try vxfw.Surface.init(arena, owner, .{ .width = width, .height = height });
    @memset(surface.buffer, .{ .char = .{ .grapheme = " ", .width = 1 } });
    view_text.drawBorder(&surface, .{ "╭", "╮", "╰", "╯" }, theme.border);
    const rule = body_height + 1;
    surface.writeCell(0, rule, .{ .char = .{ .grapheme = "\u{251c}", .width = 1 }, .style = theme.border });
    for (1..width - 1) |col| {
        surface.writeCell(@intCast(col), rule, .{
            .char = .{ .grapheme = "\u{2500}", .width = 1 },
            .style = theme.border,
        });
    }
    surface.writeCell(width - 1, rule, .{ .char = .{ .grapheme = "\u{2524}", .width = 1 }, .style = theme.border });

    if (icons) |cache| {
        try ui_icons.paintBorders(cache, palette, ctx.cell_size, &surface);
    }
    var children: std.ArrayList(vxfw.SubSurface) = .empty;
    for (body) |child| {
        if (child.origin.row >= body_height) continue;
        try children.append(arena, .{
            .origin = .{ .row = child.origin.row + 1, .col = child.origin.col + 2 },
            .surface = child.surface,
        });
    }
    const footer_text = if (copies) (if (use_icons) hint_copy_icon else hint_copy) else hint_close;
    const footer = try line(ctx, &.{.{ .text = footer_text, .style = theme.role(.hint) }}, inner);
    try children.append(arena, .{ .origin = .{ .row = rule + 1, .col = 2 }, .surface = footer });
    if (self.title.len > 0) {
        const label = try arena.print(" {s} ", .{self.title});
        const room: u16 = @intCast(@min(ctx.stringWidth(label), inner));
        const drawn = try line(ctx, &.{.{ .text = label, .style = theme.strong }}, room);
        try children.append(arena, .{ .origin = .{ .row = 0, .col = 2 }, .surface = drawn });
    }
    surface.children = children.items;
    return surface;
}

fn line(ctx: vxfw.DrawContext, segments: []const vaxis.Segment, width: u16) Allocator.Error!vxfw.Surface {
    const rich = try ctx.arena.create(vxfw.RichText);
    rich.* = .{
        .text = try ctx.arena.dupe(vaxis.Segment, segments),
        .softwrap = false,
        .overflow = .clip,
        .width_basis = .parent,
    };
    return rich.widget().draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
}

fn wrapped(ctx: vxfw.DrawContext, segments: []const vaxis.Segment, width: u16, most: u16) Allocator.Error!vxfw.Surface {
    const rich = try ctx.arena.create(vxfw.RichText);
    rich.* = .{
        .text = try ctx.arena.dupe(vaxis.Segment, segments),
        .softwrap = true,
        .width_basis = .parent,
    };
    return rich.widget().draw(ctx.withConstraints(
        .{ .width = width, .height = 0 },
        .{ .width = width, .height = most },
    ));
}

const testing = std.testing;
const surfaceText = @import("testing.zig").surfaceText;

fn drawInfo(info: *Info, arena: Allocator, size: vxfw.Size) !struct { sub: vxfw.SubSurface, rows: []const []const u8 } {
    vxfw.DrawContext.init(.wcwidth);
    const owner: vxfw.Widget = .{ .userdata = info, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = size.width, .height = size.height },
        .cell_size = .{},
    };
    const palette: ui_spinner.Palette = .{};
    const sub = (try info.draw(ctx, owner, &themes.default, &palette, null, size)).?;
    var rows: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, try surfaceText(arena, sub.surface), '\n');
    while (lines.next()) |text| try rows.append(arena, text);
    return .{ .sub = sub, .rows = rows.items };
}

fn columnOf(text: []const u8, wanted: []const u8) !u16 {
    const at = std.mem.find(u8, text, wanted) orelse return error.TestUnexpectedResult;
    return @intCast(try std.unicode.utf8CountCodepoints(text[0..at]));
}

test "a field with a copy button copies its value on click and the box stays open" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var info: Info = .init(testing.allocator);
    defer info.deinit();
    try info.show("Info", &.{
        .{ .label = "Id:", .value = "s1", .copy = .{ .name = "ID", .value = "s1" } },
        .{ .label = "Title:", .value = "demo" },
    }, &.{});

    const result = try drawInfo(&info, arena, .{ .width = 40, .height = 12 });
    const id_row = result.rows[1];
    const title_row = result.rows[2];
    try testing.expect(std.mem.find(u8, id_row, "Id:    s1") != null);
    try testing.expect(std.mem.find(u8, id_row, "Copy") != null);
    try testing.expect(std.mem.find(u8, title_row, "Copy") == null);
    try testing.expect(std.mem.find(u8, result.rows[result.rows.len - 2], "Esc close") != null);

    const top: u16 = @intCast(result.sub.origin.row);
    const left: u16 = @intCast(result.sub.origin.col);
    const row = top + 1;
    const col = left + try columnOf(id_row, "Copy");
    try testing.expect(info.hover(row, col));
    try testing.expect(!info.hover(row, left + 2));
    const clicked = info.click(row, col);
    try testing.expectEqualStrings("ID", clicked.copy.name);
    try testing.expectEqualStrings("s1", clicked.copy.value);
    try testing.expectEqual(Click.none, info.click(row, left + 2));
    try testing.expectEqual(Click.close, info.click(0, 0));
    try testing.expect(info.isOpen());
}

test "a long value wraps under itself, not under its label" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var info: Info = .init(testing.allocator);
    defer info.deinit();
    const path = "/a/very/long/path/that/does/not/fit/in/one/row";
    try info.show("Info", &.{.{ .label = "Path:", .value = path, .copy = .{ .name = "path", .value = path } }}, &.{});

    const result = try drawInfo(&info, arena, .{ .width = 40, .height = 12 });
    const first = result.rows[1];
    const second = result.rows[2];
    const value_col = try columnOf(first, "/a/");
    const rest = std.mem.trimStart(u8, second, " \u{2502}");
    try testing.expect(rest.len > 0);
    try testing.expectEqual(value_col, try std.unicode.utf8CountCodepoints(second[0 .. second.len - rest.len]));
    try testing.expect(std.mem.find(u8, second, "Copy") == null);
}

test "a table aligns its first column left and the others right" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var info: Info = .init(testing.allocator);
    defer info.deinit();
    try info.show("Info", &.{}, &.{.{ .title = "By model", .rows = &.{
        &.{ "Model", "In" },
        &.{ "a/long", "5" },
        &.{ "b", "1000" },
    } }});

    const result = try drawInfo(&info, arena, .{ .width = 40, .height = 12 });
    try testing.expect(std.mem.find(u8, result.rows[1], "By model") != null);
    try testing.expect(std.mem.find(u8, result.rows[2], "Model     In") != null);
    try testing.expect(std.mem.find(u8, result.rows[3], "a/long     5") != null);
    try testing.expect(std.mem.find(u8, result.rows[4], "b       1000") != null);
}

test "a closed box draws nothing and a tiny screen does not underflow" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    vxfw.DrawContext.init(.wcwidth);
    var info: Info = .init(testing.allocator);
    defer info.deinit();
    const owner: vxfw.Widget = .{ .userdata = &info, .drawFn = undefined };
    const ctx: vxfw.DrawContext = .{
        .arena = arena_state.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 12 },
        .cell_size = .{},
    };
    const palette: ui_spinner.Palette = .{};
    const box_size: vxfw.Size = .{ .width = 40, .height = 12 };
    try testing.expectEqual(null, try info.draw(ctx, owner, &themes.default, &palette, null, box_size));

    try info.show("Info", &.{.{ .label = "Id:", .value = "s1" }}, &.{});
    const sizes = [_]vxfw.Size{
        .{ .width = 0, .height = 0 },
        .{ .width = 16, .height = 6 },
        .{ .width = 100, .height = 1 },
    };
    for (sizes) |size| {
        _ = try info.draw(ctx, owner, &themes.default, &palette, null, size);
    }
    info.close();
    try testing.expect(!info.isOpen());
}

test "a short screen clips wrapped fields above the footer divider and border" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var info: Info = .init(testing.allocator);
    defer info.deinit();
    try info.show("Info", &.{
        .{ .label = "Path:", .value = "/a/very/long/path/that/wraps/across/many/many/lines/beyond/the/box/height" },
    }, &.{});

    const result = try drawInfo(&info, arena, .{ .width = 24, .height = 6 });
    try testing.expectEqual(@as(usize, 6), result.rows.len);
    try testing.expectStringStartsWith(result.rows[3], "\u{251c}\u{2500}");
    try testing.expect(std.mem.find(u8, result.rows[4], "Esc close") != null);
    try testing.expect(std.mem.find(u8, result.rows[4], "Click Copy") == null);
    try testing.expectStringStartsWith(result.rows[5], "\u{2570}\u{2500}");
}

test "a narrow screen keeps long labels and copy buttons inside the box without overlap" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var info: Info = .init(testing.allocator);
    defer info.deinit();
    try info.show("Info", &.{
        .{ .label = "Directory:", .value = "/tmp/work", .copy = .{ .name = "directory", .value = "/tmp/work" } },
    }, &.{});

    for ([_]u16{ 16, 18, 20 }) |w| {
        const result = try drawInfo(&info, arena, .{ .width = w, .height = 10 });
        for (result.rows[1 .. result.rows.len - 1]) |row| {
            const trimmed = std.mem.trimEnd(u8, row, " ");
            try testing.expect(std.mem.endsWith(u8, trimmed, "\u{2502}") or std.mem.endsWith(u8, trimmed, "\u{2524}"));
        }
        try testing.expect(std.mem.find(u8, result.rows[1], "Copy") != null);
    }
}

fn placedImageId(surf: vxfw.Surface) ?u32 {
    for (surf.children) |child| {
        if (placedImageId(child.surface)) |id| return id;
    }
    for (surf.buffer) |cell| {
        if (cell.image) |img| return img.img_id;
    }
    return null;
}

test "copy buttons render vector icons with hover and copied checkmark states when icons are enabled" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    var info: Info = .init(testing.allocator);
    defer info.deinit();
    var icons: ui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    const palette: ui_spinner.Palette = .{};
    const owner: vxfw.Widget = .{ .userdata = &info, .drawFn = undefined };
    const size: vxfw.Size = .{ .width = 50, .height = 12 };
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = size.width, .height = size.height },
        .cell_size = .{ .width = 16, .height = 32 },
    };

    try info.show("Info", &.{
        .{ .label = "Id:", .value = "s1", .copy = .{ .name = "ID", .value = "s1" } },
    }, &.{});

    const idle_sub = (try info.draw(ctx, owner, &themes.default, &palette, &icons, size)).?;
    const idle_id = placedImageId(idle_sub.surface).?;
    try testing.expectEqual(@as(usize, 1), info.buttons.items.len);
    const hit = info.buttons.items[0].rect;
    try testing.expectEqual(ui_icons.icon_cols, hit.width);

    const entered = info.setHover(hit.row, hit.col);
    try testing.expect(entered.hovered and entered.changed);
    const hover_sub = (try info.draw(ctx, owner, &themes.default, &palette, &icons, size)).?;
    const hover_id = placedImageId(hover_sub.surface).?;
    try testing.expect(hover_id != idle_id);

    const clicked = info.click(hit.row, hit.col);
    try testing.expectEqualStrings("s1", clicked.copy.value);
    info.setCopiedUntil(1500);
    const copied_sub = (try info.draw(ctx, owner, &themes.default, &palette, &icons, size)).?;
    const copied_id = placedImageId(copied_sub.surface).?;
    try testing.expect(copied_id != idle_id and copied_id != hover_id);

    try testing.expect(!info.expireCopied(1000));
    try testing.expect(info.expireCopied(1500));
    _ = info.setHover(0, 0);
    const reverted_sub = (try info.draw(ctx, owner, &themes.default, &palette, &icons, size)).?;
    try testing.expectEqual(idle_id, placedImageId(reverted_sub.surface).?);
}

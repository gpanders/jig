//! Writes a drawing as SVG. The colors are CSS variables of the page.

const std = @import("std");
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

const Role = @import("../protocol/content.zig").Role;
const drawing = @import("drawing.zig");
const scene = @import("scene.zig");

/// Writes `drawn` as one `<svg>` element. `cell` is the size of a character
/// of the page's monospace font. Escapes all text of the diagram.
pub fn write(
    arena: Allocator,
    out: *Writer,
    drawn: *const drawing.Drawing,
    cell: scene.Cell,
) (Allocator.Error || Writer.Error)!void {
    const width = number(@as(f32, @floatFromInt(drawn.cols)) * cell.width);
    const height = number(@as(f32, @floatFromInt(drawn.rows)) * cell.height);
    try out.print(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{f}\" height=\"{f}\" viewBox=\"0 0 {f} {f}\">",
        .{ width, height, width, height },
    );
    for (try scene.build(arena, drawn, cell)) |path| try writePath(out, path);
    for (drawn.texts) |text| {
        if (text.link) |link| try writeLinkStart(out, link, cell);
        try out.writeAll("<text>");
        for (text.lines, 0..) |line, i| {
            const x = (@as(f32, @floatFromInt(text.rect.col)) + text.offset) * cell.width;
            const y = (@as(f32, @floatFromInt(text.rect.row + i)) + 0.72) * cell.height;
            const tone = if (i == 0) text.first else text.rest;
            const role: Role = switch (tone) {
                .heading => .normal,
                .strong, .plain => |role| role,
            };
            try out.print("<tspan x=\"{f}\" y=\"{f}\" fill=\"{s}\"{s}>", .{
                number(x), number(y), roleColor(role), if (tone == .plain) "" else " font-weight=\"600\"",
            });
            try writeEscaped(out, line);
            try out.writeAll(if (i + 1 < text.lines.len) "\n</tspan>" else "</tspan>");
        }
        try out.writeAll("</text>");
        if (text.link != null) try out.writeAll("</a>");
    }
    try out.writeAll("</svg>");
}

/// Opens an `<a>` element that covers the box of `link`.
fn writeLinkStart(out: *Writer, link: drawing.Text.Link, cell: scene.Cell) Writer.Error!void {
    try out.writeAll("<a href=\"");
    try writeEscaped(out, link.url);
    try out.print(
        "\" target=\"_blank\" rel=\"noopener noreferrer\">" ++
            "<rect x=\"{f}\" y=\"{f}\" width=\"{f}\" height=\"{f}\" fill=\"transparent\"/>",
        .{
            number(@as(f32, @floatFromInt(link.rect.col)) * cell.width),
            number(@as(f32, @floatFromInt(link.rect.row)) * cell.height),
            number(@as(f32, @floatFromInt(link.rect.width)) * cell.width),
            number(@as(f32, @floatFromInt(link.rect.height)) * cell.height),
        },
    );
}

fn writePath(out: *Writer, path: scene.Path) Writer.Error!void {
    try out.writeAll("<path d=\"");
    for (path.steps) |step| switch (step) {
        .move => |to| try out.print("M{f} {f}", .{ number(to.x), number(to.y) }),
        .line => |to| try out.print("L{f} {f}", .{ number(to.x), number(to.y) }),
        .curve => |points| {
            try out.writeByte('C');
            for (points) |point| try out.print("{f} {f} ", .{ number(point.x), number(point.y) });
        },
        .close => try out.writeByte('Z'),
    };
    try out.writeByte('"');
    if (path.fill) |fill| {
        try out.print(" fill=\"{s}\" fill-opacity=\"{f}\"", .{ inkColor(fill.ink), number(fill.alpha) });
    } else {
        try out.writeAll(" fill=\"none\"");
    }
    if (path.stroke) |stroke| {
        try out.print(
            " stroke=\"{s}\" stroke-opacity=\"{f}\" stroke-width=\"{f}\"" ++
                " stroke-linecap=\"round\" stroke-linejoin=\"round\"",
            .{ inkColor(stroke.paint.ink), number(stroke.paint.alpha), number(stroke.width) },
        );
        if (stroke.dashed) try out.writeAll(" stroke-dasharray=\"5 3.5\"");
    }
    try out.writeAll("/>");
}

fn inkColor(ink: scene.Ink) []const u8 {
    return switch (ink) {
        .background => "var(--diagram-bg)",
        .surface => "var(--soft)",
        .border => "var(--faint)",
        .edge => "var(--muted)",
        .role => |role| roleColor(role),
    };
}

fn roleColor(role: Role) []const u8 {
    return switch (role) {
        .normal => "var(--fg)",
        .muted => "var(--muted)",
        .accent => "var(--accent)",
        .added => "var(--added)",
        .removed => "var(--removed)",
        .warning => "var(--warning)",
        .err => "var(--error)",
        .hint => "var(--hint)",
    };
}

/// Writes text without the characters that XML does not allow.
fn writeEscaped(out: *Writer, text: []const u8) Writer.Error!void {
    for (text) |byte| switch (byte) {
        '<' => try out.writeAll("&lt;"),
        '>' => try out.writeAll("&gt;"),
        '&' => try out.writeAll("&amp;"),
        '"' => try out.writeAll("&quot;"),
        '\t' => try out.writeByte(' '),
        0...8, 10...31, 127 => {},
        else => try out.writeByte(byte),
    };
}

/// A number with at most two decimals, which needs no float formatting code.
const Number = struct {
    hundredths: i64,

    pub fn format(self: Number, out: *Writer) Writer.Error!void {
        const size = @abs(self.hundredths);
        if (self.hundredths < 0) try out.writeByte('-');
        try out.print("{d}", .{size / 100});
        const rest = size % 100;
        if (rest == 0) return;
        try out.print(".{d}", .{rest / 10});
        if (rest % 10 != 0) try out.print("{d}", .{rest % 10});
    }
};

fn number(value: f32) Number {
    return .{ .hundredths = @intFromFloat(@round(value * 100)) };
}

const testing = std.testing;

test "numbers have at most two decimals" {
    try testing.expectFmt("0 1.5 -0.25 12.05", "{f} {f} {f} {f}", .{
        number(0), number(1.5), number(-0.25), number(12.049),
    });
}

test "an SVG has the escaped text and theme colors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drawn: drawing.Drawing = .{
        .cols = 10,
        .rows = 3,
        .boxes = &.{.{ .rect = .{ .width = 10, .height = 3 }, .kind = .{ .node = .rect }, .role = .added }},
        .texts = &.{.{
            .rect = .{ .col = 2, .row = 1, .width = 6, .height = 1 },
            .lines = &.{"</svg><script>"},
            .source = "",
            .first = .{ .strong = .added },
        }},
    };
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(arena.allocator(), &out.writer, &drawn, .{ .width = 8, .height = 18 });
    const written = out.written();
    try testing.expectStringStartsWith(
        written,
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"80\" height=\"54\"",
    );
    try testing.expect(std.mem.find(u8, written, "&lt;/svg&gt;&lt;script&gt;") != null);
    try testing.expect(std.mem.find(u8, written, "<script>") == null);
    try testing.expect(std.mem.find(u8, written, "var(--added)") != null);
}

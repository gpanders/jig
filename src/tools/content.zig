//! Content a tool renderer produces.

const std = @import("std");

/// Styled spans. A newline inside a span starts a new line.
pub const Content = []const Span;

pub const Span = struct {
    text: []const u8,
    style: Style = .{},
};

/// Styling a tool may set on its own words. The view owns the background, the
/// width, the wrapping and the placement.
pub const Style = struct {
    bold: bool = false,
    italic: bool = false,
    /// Palette index for the text, or null for the terminal default.
    color: ?u8 = null,
};

/// One plain span.
pub fn text(arena: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!Content {
    return spans(arena, &.{.{ .text = value }});
}

/// A call line: the tool name in bold, then its parameters.
pub fn callLine(arena: std.mem.Allocator, name: []const u8, params: []const u8) std.mem.Allocator.Error!Content {
    return spans(arena, &.{
        .{ .text = name, .style = .{ .bold = true } },
        .{ .text = " " },
        .{ .text = params },
    });
}

pub fn spans(arena: std.mem.Allocator, items: []const Span) std.mem.Allocator.Error!Content {
    return arena.dupe(Span, items);
}

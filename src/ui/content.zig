//! Content a tool renderer produces, and the owned form the core sends to a UI.

const std = @import("std");

/// Styled spans. A newline inside a span starts a new line.
pub const Content = []const Span;

pub const Span = struct {
    text: []const u8,
    style: Style = .{},
};

/// What a span is. A UI's theme gives each role its look, so content never
/// names a color. `hint` is a key the user can press and what it does.
pub const Role = enum { normal, muted, accent, added, removed, warning, err, hint };

/// Styling a tool may set on its own words. The UI owns the colors, the
/// background, the width, the wrapping and the placement.
pub const Style = struct {
    bold: bool = false,
    italic: bool = false,
    role: Role = .normal,
    /// The UI draws a spinner that it animates, in place of the text.
    spinner: bool = false,
    /// Text at the start of a line that is not part of it, such as a line
    /// number. The rows of the line that wrap start after it, and a selection
    /// leaves it out.
    gutter: bool = false,
};

/// One plain span.
pub fn text(arena: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!Content {
    return spans(arena, &.{.{ .text = value }});
}

/// One span in a role.
pub fn role(arena: std.mem.Allocator, value: []const u8, which: Role) std.mem.Allocator.Error!Content {
    return spans(arena, &.{.{ .text = value, .style = .{ .role = which } }});
}

pub fn spans(arena: std.mem.Allocator, items: []const Span) std.mem.Allocator.Error!Content {
    return arena.dupe(Span, items);
}

/// The text of every span, joined.
pub fn plain(arena: std.mem.Allocator, content: Content) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (content) |span| try out.appendSlice(arena, span.text);
    return out.items;
}

/// The length of the start of a UTF-8 character at the end of `bytes`
/// that needs more bytes, or 0.
pub fn partialEnd(bytes: []const u8) usize {
    var start = bytes.len;
    while (start > 0 and bytes.len - start < 3) {
        start -= 1;
        if (bytes[start] & 0xC0 == 0x80) continue;
        const len = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return 0;
        return if (len > bytes.len - start) bytes.len - start else 0;
    }
    return 0;
}

/// `limit`, or less so that `bytes[0..limit]` does not end inside a UTF-8
/// character that goes on after it.
pub fn cut(bytes: []const u8, limit: usize) usize {
    if (limit >= bytes.len) return bytes.len;
    if (bytes[limit] & 0xC0 != 0x80) return limit;
    return limit - partialEnd(bytes[0..limit]);
}

/// Content in one owned text buffer, so it can cross threads and free in one
/// step. The text is valid UTF-8 and breaks lines with `\n` only. An empty
/// block draws nothing.
pub const Block = struct {
    text: []const u8 = "",
    runs: []const Run = &.{},

    pub const Run = struct {
        start: u32,
        len: u32,
        style: Style,
    };

    /// Copies `content`. Invalid UTF-8 becomes U+FFFD, and a CR or a CRLF
    /// becomes a line break.
    pub fn init(gpa: std.mem.Allocator, content: Content) std.mem.Allocator.Error!Block {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var runs: std.ArrayList(Run) = try .initCapacity(gpa, content.len);
        defer runs.deinit(gpa);
        for (content) |span| {
            const start = out.items.len;
            try out.print(gpa, "{f}", .{std.unicode.fmtUtf8(span.text)});
            var write = start;
            var read = start;
            while (read < out.items.len) : (read += 1) {
                var byte = out.items[read];
                if (byte == '\r') {
                    if (read + 1 < out.items.len and out.items[read + 1] == '\n') {
                        read += 1;
                    }
                    byte = '\n';
                }
                out.items[write] = byte;
                write += 1;
            }
            out.shrinkRetainingCapacity(write);
            if (write > start or span.style.spinner) {
                runs.appendAssumeCapacity(.{ .start = @intCast(start), .len = @intCast(write - start), .style = span.style });
            }
        }
        const owned = try out.toOwnedSlice(gpa);
        errdefer gpa.free(owned);
        return .{ .text = owned, .runs = try runs.toOwnedSlice(gpa) };
    }

    /// A copy that `gpa` owns.
    pub fn dupe(self: Block, gpa: std.mem.Allocator) std.mem.Allocator.Error!Block {
        const copy = try gpa.dupe(u8, self.text);
        errdefer gpa.free(copy);
        return .{ .text = copy, .runs = try gpa.dupe(Run, self.runs) };
    }

    pub fn deinit(self: Block, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.runs);
    }

    pub fn slice(self: Block, run: Run) []const u8 {
        return self.text[run.start..][0..run.len];
    }
};

const testing = std.testing;

test "a block keeps each span's text and style in order and drops empty spans" {
    const block: Block = try .init(testing.allocator, &.{
        .{ .text = "bash", .style = .{ .bold = true } },
        .{ .text = "" },
        .{ .text = " ls", .style = .{ .role = .accent } },
    });
    defer block.deinit(testing.allocator);

    try testing.expectEqualStrings("bash ls", block.text);
    try testing.expectEqual(@as(usize, 2), block.runs.len);
    try testing.expectEqualStrings("bash", block.slice(block.runs[0]));
    try testing.expect(block.runs[0].style.bold);
    try testing.expectEqualStrings(" ls", block.slice(block.runs[1]));
    try testing.expectEqual(Role.accent, block.runs[1].style.role);
}

test "a spinner is a run of its own, also without text" {
    const block: Block = try .init(testing.allocator, &.{
        .{ .text = " " },
        .{ .text = "", .style = .{ .spinner = true } },
        .{ .text = " Working" },
    });
    defer block.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), block.runs.len);
    try testing.expect(block.runs[1].style.spinner);
    try testing.expectEqual(@as(u32, 0), block.runs[1].len);
}

test "a block breaks lines at a CR or a CRLF and replaces invalid UTF-8" {
    const block: Block = try .init(testing.allocator, &.{
        .{ .text = "one\rtwo\r\nthree" },
        .{ .text = "a\xffb" },
    });
    defer block.deinit(testing.allocator);

    try testing.expectEqualStrings("one\ntwo\nthree" ++ "a\u{FFFD}b", block.text);
    try testing.expectEqualStrings("a\u{FFFD}b", block.slice(block.runs[1]));
}

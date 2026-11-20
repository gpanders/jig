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
pub const Role = enum {
    normal,
    muted,
    accent,
    added,
    removed,
    warning,
    err,
    hint,

    /// Parses a role name used in Lua and JSON options. `"error"` maps to `.err`.
    pub fn parse(raw: []const u8) ?Role {
        if (std.mem.eql(u8, raw, "error")) return .err;
        const known = std.meta.stringToEnum(Role, raw) orelse return null;
        return if (known == .err) null else known;
    }

    /// Returns the role name used in Lua and JSON options.
    pub fn name(self: Role) []const u8 {
        return if (self == .err) "error" else @tagName(self);
    }
};

/// Styling a tool may set on its own words. The UI owns the colors, the
/// background, the width, the wrapping and the placement.
pub const Style = struct {
    bold: bool = false,
    italic: bool = false,
    role: Role = .normal,
    /// The UI shows a spinner in place of the text. Each line of the text
    /// is a frame, and they take turns as often as the spinner says.
    spinner: ?Spinner = null,
    /// Text at the start of a line that is not part of it, such as a line
    /// number. The rows of the line that wrap start after it, and a selection
    /// leaves it out.
    gutter: bool = false,

    /// Leaves out each field that has its default value.
    pub fn jsonStringify(self: Style, json: anytype) !void {
        try writeChanged(Style, self, json);
    }
};

/// Writes `value` as an object without the fields that have their default
/// value.
fn writeChanged(comptime T: type, value: T, json: anytype) !void {
    try json.beginObject();
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        const item = @field(value, name);
        const default = attrs.defaultValue(Field);
        if (default == null or !std.meta.eql(item, default.?)) {
            try json.objectField(name);
            try json.write(item);
        }
    }
    try json.endObject();
}

pub const Spinner = struct {
    /// How long each frame shows.
    interval_ms: u16,
};

/// A spinner of `frames`, one to a line.
pub fn spinner(frames: []const u8, interval_ms: u16) Span {
    return .{ .text = frames, .style = .{ .spinner = .{ .interval_ms = interval_ms } } };
}

/// The spinner that shows unless one is chosen.
pub const default_spinner = spinner("\u{28f6}\n\u{28e7}\n\u{28cf}\n\u{285f}\n\u{283f}\n\u{28bb}\n\u{28f9}\n\u{28fc}", 83);

/// The frame of a spinner that shows at `now_ms`, so that spinners alike
/// turn together.
pub fn frameAt(frames: []const u8, spin: Spinner, now_ms: i64) []const u8 {
    const count = std.mem.countScalar(u8, frames, '\n') + 1;
    var index: usize = @intCast(@mod(@divFloor(now_ms, @max(spin.interval_ms, 1)), @as(i64, @intCast(count))));
    var lines = std.mem.splitScalar(u8, frames, '\n');
    while (index > 0) : (index -= 1) _ = lines.next();
    return lines.next().?;
}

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

/// The text of every span, joined. A spinner has none.
pub fn plain(arena: std.mem.Allocator, content: Content) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (content) |span| if (span.style.spinner == null) try out.appendSlice(arena, span.text);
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
        style: Style = .{},

        /// Leaves out a style that has no field set.
        pub fn jsonStringify(self: Run, json: anytype) !void {
            try writeChanged(Run, self, json);
        }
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
            if (write > start or span.style.spinner != null) {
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
        .{ .text = "", .style = .{ .spinner = .{ .interval_ms = 100 } } },
        .{ .text = " Working" },
    });
    defer block.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), block.runs.len);
    try testing.expect(block.runs[1].style.spinner != null);
    try testing.expectEqual(@as(u32, 0), block.runs[1].len);
}

test "a spinner shows its frames in turn, each for its interval" {
    const spin: Spinner = .{ .interval_ms = 100 };
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", spin, 0));
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", spin, 99));
    try testing.expectEqualStrings("b", frameAt("a\nb\nc", spin, 100));
    try testing.expectEqualStrings("a", frameAt("a\nb\nc", spin, 300));
    try testing.expectEqualStrings("", frameAt("", spin, 300));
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

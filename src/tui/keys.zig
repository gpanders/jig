//! Keys as people write them: modifiers and one key joined by `+`, such as
//! `ctrl+shift+r`, `alt+b` or `esc`.

const std = @import("std");

pub const Mods = packed struct(u4) {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    super: bool = false,
};

/// A key that has a name instead of a character.
pub const Named = enum {
    esc,
    enter,
    tab,
    space,
    backspace,
    delete,
    insert,
    left,
    right,
    up,
    down,
    home,
    end,
    pageup,
    pagedown,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
};

pub const Key = struct {
    mods: Mods = .{},
    base: Base,

    pub const Base = union(enum) {
        /// Lower case for a letter. With shift, the key without shift.
        char: u21,
        named: Named,
    };

    pub fn eql(self: Key, other: Key) bool {
        return self.mods == other.mods and std.meta.eql(self.base, other.base);
    }

    /// Writes the key in its one spelling: the modifiers in the order ctrl,
    /// alt, shift, super, then the key, all in lower case.
    pub fn format(self: Key, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        inline for (.{ "ctrl", "alt", "shift", "super" }) |name| {
            if (@field(self.mods, name)) try writer.writeAll(name ++ "+");
        }
        switch (self.base) {
            .char => |char| try writer.printUnicodeCodepoint(char),
            .named => |named| try writer.writeAll(@tagName(named)),
        }
    }
};

const modifiers = [_]struct { []const u8, []const u8 }{
    .{ "ctrl", "ctrl" },     .{ "control", "ctrl" }, .{ "alt", "alt" },     .{ "opt", "alt" },
    .{ "option", "alt" },    .{ "shift", "shift" },  .{ "super", "super" }, .{ "cmd", "super" },
    .{ "command", "super" }, .{ "meta", "super" },   .{ "win", "super" },
};

const aliases = [_]struct { []const u8, Named }{
    .{ "escape", .esc },
    .{ "return", .enter },
};

pub const ParseError = error{InvalidKey};

/// Parses a key string (case- and modifier-order-insensitive). Supports aliases
/// `cmd`/`super`, `control`/`ctrl`, `option`/`alt` and `escape`/`esc`.
pub fn parse(text: []const u8) ParseError!Key {
    var key: Key = .{ .base = .{ .char = 0 } };
    var buffer: [16]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '+');
    var part = parts.next().?;
    while (parts.peek()) |_| : (part = parts.next().?) {
        const name = lower(&buffer, part) orelse return error.InvalidKey;
        const mod = for (modifiers) |entry| {
            if (std.mem.eql(u8, entry[0], name)) break entry[1];
        } else return error.InvalidKey;
        inline for (.{ "ctrl", "alt", "shift", "super" }) |field| {
            if (std.mem.eql(u8, mod, field)) {
                if (@field(key.mods, field)) return error.InvalidKey;
                @field(key.mods, field) = true;
            }
        }
    }
    key.base = try base(part);
    return key;
}

fn base(part: []const u8) ParseError!Key.Base {
    const len = std.unicode.utf8ByteSequenceLength(
        if (part.len == 0) return error.InvalidKey else part[0],
    ) catch return error.InvalidKey;
    if (len == part.len) {
        const view = std.unicode.Utf8View.init(part) catch return error.InvalidKey;
        var chars = view.iterator();
        const char = chars.nextCodepoint().?;
        if (char < ' ' or char == 0x7f) return error.InvalidKey;
        if (char == ' ') return .{ .named = .space };
        return .{ .char = if (char < 0x80) std.ascii.toLower(@intCast(char)) else char };
    }
    var buffer: [16]u8 = undefined;
    const name = lower(&buffer, part) orelse return error.InvalidKey;
    for (aliases) |alias| {
        if (std.mem.eql(u8, alias[0], name)) return .{ .named = alias[1] };
    }
    return .{ .named = std.meta.stringToEnum(Named, name) orelse return error.InvalidKey };
}

fn lower(buffer: *[16]u8, text: []const u8) ?[]const u8 {
    if (text.len == 0 or text.len > buffer.len) return null;
    return std.ascii.lowerString(buffer, text);
}

const testing = std.testing;

fn expectSpelling(expected: []const u8, text: []const u8) !void {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try (try parse(text)).format(&writer);
    try testing.expectEqualStrings(expected, writer.buffered());
}

test "a key has one spelling, whatever the case, the order and the names of its modifiers" {
    try expectSpelling("ctrl+shift+r", "ctrl+shift+r");
    try expectSpelling("ctrl+shift+r", "Shift+Ctrl+R");
    try expectSpelling("ctrl+alt+shift+super+x", "cmd+shift+option+control+x");
    try expectSpelling("super+d", "win+d");
    try expectSpelling("esc", "escape");
    try expectSpelling("esc", "ESC");
    try expectSpelling("enter", "return");
    try expectSpelling("shift+tab", "shift+tab");
    try expectSpelling("pageup", "PageUp");
    try expectSpelling("f12", "f12");
    try expectSpelling("space", " ");
    try expectSpelling("ctrl+=", "ctrl+=");
    try expectSpelling("alt+é", "alt+é");
}

test "two spellings of one key are the same key" {
    try testing.expect((try parse("Alt+B")).eql(try parse("opt+b")));
    try testing.expect(!(try parse("alt+b")).eql(try parse("ctrl+b")));
    try testing.expectEqual(Key{ .mods = .{ .ctrl = true }, .base = .{ .char = 'c' } }, try parse("ctrl+c"));
}

test "a key that cannot be read is an error" {
    for ([_][]const u8{
        "",
        "ctrl+",
        "+",
        "ctrl++",
        "ctrl+ctrl+a",
        "hyper+a",
        "ab",
        "ctrl+b>c",
        "[KeyA]",
        "\x01",
        "f13",
    }) |text| {
        try testing.expectError(error.InvalidKey, parse(text));
    }
}

//! Keys and key sequences as people write them: modifiers and one key joined
//! by `+` (such as `ctrl+shift+r`, `alt+b`, or `esc`), sequences joined by `>`
//! (such as `ctrl+s>t`), and optional mode prefixes (`mode/key`).

const std = @import("std");

const helpers = @import("../testing.zig");

/// Maximum keys in one binding sequence.
pub const max_sequence = 8;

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

/// A parsed key sequence with an optional mode name (`[mode/]k1>k2>...`).
pub const Sequence = struct {
    mode: ?[]const u8 = null,
    keys: [max_sequence]Key = undefined,
    len: u8 = 0,

    pub fn slice(self: *const Sequence) []const Key {
        return self.keys[0..self.len];
    }

    pub fn eql(self: Sequence, other: Sequence) bool {
        if (self.len != other.len) return false;
        if (self.mode) |a| {
            const b = other.mode orelse return false;
            if (!std.mem.eql(u8, a, b)) return false;
        } else if (other.mode != null) return false;
        for (self.keys[0..self.len], other.keys[0..other.len]) |a, b| {
            if (!a.eql(b)) return false;
        }
        return true;
    }

    /// Formats the sequence in canonical spelling (`[mode/]k1>k2>...`).
    pub fn format(self: Sequence, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.mode) |mode_name| {
            try writer.writeAll(mode_name);
            try writer.writeByte('/');
        }
        for (self.keys[0..self.len], 0..) |item, i| {
            if (i > 0) try writer.writeByte('>');
            try item.format(writer);
        }
    }
};

/// Whether `name` is a valid mode name: non-empty ASCII lowercase letters,
/// digits, `_`, or `-`.
pub fn isValidMode(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        const ok = (byte >= 'a' and byte <= 'z') or
            (byte >= '0' and byte <= '9') or
            byte == '_' or byte == '-';
        if (!ok) return false;
    }
    return true;
}

const ModField = std.meta.FieldEnum(Mods);
const modifiers = [_]struct { []const u8, ModField }{
    .{ "ctrl", .ctrl },     .{ "control", .ctrl }, .{ "alt", .alt },     .{ "opt", .alt },
    .{ "option", .alt },    .{ "shift", .shift },  .{ "super", .super }, .{ "cmd", .super },
    .{ "command", .super }, .{ "meta", .super },   .{ "win", .super },
};

const aliases = [_]struct { []const u8, Named }{
    .{ "escape", .esc },
    .{ "return", .enter },
};

pub const ParseError = error{InvalidKey};

/// Parses a single key string (case- and modifier-order-insensitive). Supports
/// aliases `cmd`/`super`, `control`/`ctrl`, `option`/`alt`, and `escape`/`esc`.
/// A bare uppercase ASCII letter such as `G` parses as `shift+g`.
pub fn parse(text: []const u8) ParseError!Key {
    var key: Key = .{ .base = .{ .char = 0 } };
    var has_mods = false;
    var buffer: [16]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '+');
    var part = parts.next().?;
    while (parts.peek()) |_| : (part = parts.next().?) {
        has_mods = true;
        const name = lower(&buffer, part) orelse return error.InvalidKey;
        const mod = for (modifiers) |entry| {
            if (std.mem.eql(u8, entry[0], name)) break entry[1];
        } else return error.InvalidKey;
        switch (mod) {
            inline else => |field| {
                const slot = &@field(key.mods, @tagName(field));
                if (slot.*) return error.InvalidKey;
                slot.* = true;
            },
        }
    }
    if (!has_mods and part.len == 1 and part[0] >= 'A' and part[0] <= 'Z') {
        key.mods.shift = true;
        key.base = .{ .char = std.ascii.toLower(part[0]) };
        return key;
    }
    key.base = try base(part);
    return key;
}

/// Parses a key sequence with an optional `mode/` prefix (`[mode/]k1>k2>...`).
pub fn parseSequence(text: []const u8) ParseError!Sequence {
    if (text.len == 0) return error.InvalidKey;
    var seq: Sequence = .{};
    var rest = text;
    if (std.mem.findScalar(u8, text, '/')) |slash| {
        if (text.len > 1 and std.mem.findAny(u8, text[0..slash], "+>") == null) {
            const mode_name = text[0..slash];
            if (!isValidMode(mode_name)) return error.InvalidKey;
            seq.mode = mode_name;
            rest = text[slash + 1 ..];
            if (rest.len == 0) return error.InvalidKey;
        }
    }
    var parts = std.mem.splitScalar(u8, rest, '>');
    while (parts.next()) |step| {
        if (seq.len >= max_sequence) return error.InvalidKey;
        seq.keys[seq.len] = try parse(step);
        seq.len += 1;
    }
    if (seq.len == 0) return error.InvalidKey;
    return seq;
}

fn base(part: []const u8) ParseError!Key.Base {
    const len = std.unicode.utf8ByteSequenceLength(
        if (part.len == 0) return error.InvalidKey else part[0],
    ) catch return error.InvalidKey;
    if (len == part.len) {
        const view = std.unicode.Utf8View.init(part) catch return error.InvalidKey;
        var chars = view.iterator();
        const char = chars.nextCodepoint().?;
        if (char < ' ' or char == 0x7f or char == '>') return error.InvalidKey;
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

fn expectSequence(expected: []const u8, text: []const u8) !void {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try (try parseSequence(text)).format(&writer);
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
    try expectSpelling("shift+g", "G");
    try expectSpelling("shift+g", "shift+g");
    try expectSpelling("pageup", "PageUp");
    try expectSpelling("f12", "f12");
    try expectSpelling("space", " ");
    try expectSpelling("ctrl+=", "ctrl+=");
    try expectSpelling("alt+é", "alt+é");
}

test "two spellings of one key are the same key" {
    try testing.expect((try parse("Alt+B")).eql(try parse("opt+b")));
    try testing.expect((try parse("G")).eql(try parse("shift+g")));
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
        ">",
        "ctrl+b>c",
        "[KeyA]",
        "\x01",
        "f13",
    }) |text| {
        try testing.expectError(error.InvalidKey, parse(text));
    }
}

test "sequences and mode prefixes round-trip in canonical spelling" {
    try expectSequence("ctrl+s>t", "ctrl+s>t");
    try expectSequence("ctrl+s>a>b", "Control+S>a>b");
    try expectSequence("ctrl+b>c", "ctrl+b>c");
    try expectSequence("transcript/j", "transcript/j");
    try expectSequence("transcript/shift+g", "transcript/G");
    try expectSequence("transcript//", "transcript//");
    try expectSequence("my_mode-1/ctrl+s>esc", "my_mode-1/Ctrl+S>Escape");
    try expectSequence("/", "/");
    try expectSequence("ctrl+/", "ctrl+/");
    try expectSequence("ctrl+s>/", "ctrl+s>/");
    try testing.expect((try parseSequence("Control+S>Return")).eql(try parseSequence("ctrl+s>enter")));
    try testing.expect(!(try parseSequence("transcript/j")).eql(try parseSequence("j")));
}

test "invalid sequences and mode names fail" {
    for ([_][]const u8{
        "",
        "ctrl+s>",
        ">a",
        "a>>b",
        "Mode/a",
        "/a",
        "a/",
        "bad mode/a",
        "a/b/c",
        "a>b>c>d>e>f>g>h>i",
    }) |text| {
        try testing.expectError(error.InvalidKey, parseSequence(text));
    }
}

test "a parsed key sequence formats to text that parses to the same sequence" {
    try helpers.fuzzBytes(256, parseAnySequence, &.{ "ctrl+x>ctrl+s", "normal/g>g", "shift+alt+F12", "G" });
}

fn parseAnySequence(text: []const u8) anyerror!void {
    const sequence = parseSequence(text) catch |err| switch (err) {
        error.InvalidKey => return,
    };
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try sequence.format(&writer);
    const again = try parseSequence(writer.buffered());
    try testing.expect(sequence.eql(again));
}

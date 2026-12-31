//! The colors that a Mermaid diagram sets for its parts.

const std = @import("std");

const lex = @import("lex.zig");

pub const Color = [3]u8;

/// The colors of a node, a group, or an edge. Null means the color of the theme.
pub const Style = struct {
    fill: ?Color = null,
    stroke: ?Color = null,
    text: ?Color = null,

    /// Reads CSS declarations, separated by commas or semicolons. Skips the
    /// properties and values that it does not support.
    pub fn parse(declarations: []const u8) Style {
        var style: Style = .{};
        var rest = std.mem.tokenizeAny(u8, declarations, ",;");
        while (rest.next()) |declaration| {
            const name, const value = std.mem.cutScalar(u8, declaration, ':') orelse continue;
            const color = parseColor(firstValue(value)) orelse continue;
            const property = lastWord(name);
            if (std.ascii.eqlIgnoreCase(property, "fill")) style.fill = color;
            if (std.ascii.eqlIgnoreCase(property, "stroke")) style.stroke = color;
            if (std.ascii.eqlIgnoreCase(property, "color")) style.text = color;
        }
        return style;
    }

    /// Replaces the colors that `over` sets.
    pub fn apply(self: *Style, over: Style) void {
        if (over.fill) |color| self.fill = color;
        if (over.stroke) |color| self.stroke = color;
        if (over.text) |color| self.text = color;
    }

    pub fn isEmpty(self: Style) bool {
        return self.fill == null and self.stroke == null and self.text == null;
    }

    /// Returns the color of text on the fill. A fill without a text color has
    /// black or white text, whichever has more contrast.
    pub fn textColor(self: Style) ?Color {
        if (self.text) |color| return color;
        return contrasting(self.fill orelse return null);
    }
};

/// Returns black or white, whichever has more contrast with `color`.
pub fn contrasting(color: Color) Color {
    const luminance = relativeLuminance(color);
    const with_black = (luminance + 0.05) / 0.05;
    const with_white = 1.05 / (luminance + 0.05);
    return if (with_black >= with_white) .{ 0, 0, 0 } else .{ 255, 255, 255 };
}

fn firstValue(text: []const u8) []const u8 {
    return lex.firstWord(lex.trimSpace(text));
}

fn lastWord(text: []const u8) []const u8 {
    const trimmed = lex.trimSpace(text);
    const space = std.mem.findLastAny(u8, trimmed, " \t") orelse return trimmed;
    return trimmed[space + 1 ..];
}

/// Computes the relative luminance that WCAG defines.
fn relativeLuminance(color: Color) f32 {
    var linear: [3]f32 = undefined;
    for (color, &linear) |channel, *out| {
        const value = @as(f32, @floatFromInt(channel)) / 255;
        out.* = if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
    }
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
}

/// Parses a hex color or a CSS color name. Ignores the opacity of a hex color.
fn parseColor(text: []const u8) ?Color {
    const digits = std.mem.cutPrefix(u8, text, "#") orelse return names.get(text);
    for (digits) |digit| if (!std.ascii.isHex(digit)) return null;
    const value = std.fmt.parseInt(u32, digits, 16) catch return null;
    return switch (digits.len) {
        3 => expand(value),
        4 => expand(value >> 4),
        6 => split(value),
        8 => split(value >> 8),
        else => null,
    };
}

fn expand(value: u32) Color {
    return .{ nibble(value >> 8), nibble(value >> 4), nibble(value) };
}

fn nibble(value: u32) u8 {
    return @as(u8, @as(u4, @truncate(value))) * 17;
}

fn split(value: u32) Color {
    return .{ @truncate(value >> 16), @truncate(value >> 8), @truncate(value) };
}

const names: std.StaticStringMapWithEql(Color, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{ "aliceblue", split(0xf0f8ff) },
    .{ "antiquewhite", split(0xfaebd7) },
    .{ "aqua", split(0x00ffff) },
    .{ "aquamarine", split(0x7fffd4) },
    .{ "azure", split(0xf0ffff) },
    .{ "beige", split(0xf5f5dc) },
    .{ "bisque", split(0xffe4c4) },
    .{ "black", split(0x000000) },
    .{ "blanchedalmond", split(0xffebcd) },
    .{ "blue", split(0x0000ff) },
    .{ "blueviolet", split(0x8a2be2) },
    .{ "brown", split(0xa52a2a) },
    .{ "burlywood", split(0xdeb887) },
    .{ "cadetblue", split(0x5f9ea0) },
    .{ "chartreuse", split(0x7fff00) },
    .{ "chocolate", split(0xd2691e) },
    .{ "coral", split(0xff7f50) },
    .{ "cornflowerblue", split(0x6495ed) },
    .{ "cornsilk", split(0xfff8dc) },
    .{ "crimson", split(0xdc143c) },
    .{ "cyan", split(0x00ffff) },
    .{ "darkblue", split(0x00008b) },
    .{ "darkcyan", split(0x008b8b) },
    .{ "darkgoldenrod", split(0xb8860b) },
    .{ "darkgray", split(0xa9a9a9) },
    .{ "darkgreen", split(0x006400) },
    .{ "darkgrey", split(0xa9a9a9) },
    .{ "darkkhaki", split(0xbdb76b) },
    .{ "darkmagenta", split(0x8b008b) },
    .{ "darkolivegreen", split(0x556b2f) },
    .{ "darkorange", split(0xff8c00) },
    .{ "darkorchid", split(0x9932cc) },
    .{ "darkred", split(0x8b0000) },
    .{ "darksalmon", split(0xe9967a) },
    .{ "darkseagreen", split(0x8fbc8f) },
    .{ "darkslateblue", split(0x483d8b) },
    .{ "darkslategray", split(0x2f4f4f) },
    .{ "darkslategrey", split(0x2f4f4f) },
    .{ "darkturquoise", split(0x00ced1) },
    .{ "darkviolet", split(0x9400d3) },
    .{ "deeppink", split(0xff1493) },
    .{ "deepskyblue", split(0x00bfff) },
    .{ "dimgray", split(0x696969) },
    .{ "dimgrey", split(0x696969) },
    .{ "dodgerblue", split(0x1e90ff) },
    .{ "firebrick", split(0xb22222) },
    .{ "floralwhite", split(0xfffaf0) },
    .{ "forestgreen", split(0x228b22) },
    .{ "fuchsia", split(0xff00ff) },
    .{ "gainsboro", split(0xdcdcdc) },
    .{ "ghostwhite", split(0xf8f8ff) },
    .{ "gold", split(0xffd700) },
    .{ "goldenrod", split(0xdaa520) },
    .{ "gray", split(0x808080) },
    .{ "green", split(0x008000) },
    .{ "greenyellow", split(0xadff2f) },
    .{ "grey", split(0x808080) },
    .{ "honeydew", split(0xf0fff0) },
    .{ "hotpink", split(0xff69b4) },
    .{ "indianred", split(0xcd5c5c) },
    .{ "indigo", split(0x4b0082) },
    .{ "ivory", split(0xfffff0) },
    .{ "khaki", split(0xf0e68c) },
    .{ "lavender", split(0xe6e6fa) },
    .{ "lavenderblush", split(0xfff0f5) },
    .{ "lawngreen", split(0x7cfc00) },
    .{ "lemonchiffon", split(0xfffacd) },
    .{ "lightblue", split(0xadd8e6) },
    .{ "lightcoral", split(0xf08080) },
    .{ "lightcyan", split(0xe0ffff) },
    .{ "lightgoldenrodyellow", split(0xfafad2) },
    .{ "lightgray", split(0xd3d3d3) },
    .{ "lightgreen", split(0x90ee90) },
    .{ "lightgrey", split(0xd3d3d3) },
    .{ "lightpink", split(0xffb6c1) },
    .{ "lightsalmon", split(0xffa07a) },
    .{ "lightseagreen", split(0x20b2aa) },
    .{ "lightskyblue", split(0x87cefa) },
    .{ "lightslategray", split(0x778899) },
    .{ "lightslategrey", split(0x778899) },
    .{ "lightsteelblue", split(0xb0c4de) },
    .{ "lightyellow", split(0xffffe0) },
    .{ "lime", split(0x00ff00) },
    .{ "limegreen", split(0x32cd32) },
    .{ "linen", split(0xfaf0e6) },
    .{ "magenta", split(0xff00ff) },
    .{ "maroon", split(0x800000) },
    .{ "mediumaquamarine", split(0x66cdaa) },
    .{ "mediumblue", split(0x0000cd) },
    .{ "mediumorchid", split(0xba55d3) },
    .{ "mediumpurple", split(0x9370db) },
    .{ "mediumseagreen", split(0x3cb371) },
    .{ "mediumslateblue", split(0x7b68ee) },
    .{ "mediumspringgreen", split(0x00fa9a) },
    .{ "mediumturquoise", split(0x48d1cc) },
    .{ "mediumvioletred", split(0xc71585) },
    .{ "midnightblue", split(0x191970) },
    .{ "mintcream", split(0xf5fffa) },
    .{ "mistyrose", split(0xffe4e1) },
    .{ "moccasin", split(0xffe4b5) },
    .{ "navajowhite", split(0xffdead) },
    .{ "navy", split(0x000080) },
    .{ "oldlace", split(0xfdf5e6) },
    .{ "olive", split(0x808000) },
    .{ "olivedrab", split(0x6b8e23) },
    .{ "orange", split(0xffa500) },
    .{ "orangered", split(0xff4500) },
    .{ "orchid", split(0xda70d6) },
    .{ "palegoldenrod", split(0xeee8aa) },
    .{ "palegreen", split(0x98fb98) },
    .{ "paleturquoise", split(0xafeeee) },
    .{ "palevioletred", split(0xdb7093) },
    .{ "papayawhip", split(0xffefd5) },
    .{ "peachpuff", split(0xffdab9) },
    .{ "peru", split(0xcd853f) },
    .{ "pink", split(0xffc0cb) },
    .{ "plum", split(0xdda0dd) },
    .{ "powderblue", split(0xb0e0e6) },
    .{ "purple", split(0x800080) },
    .{ "rebeccapurple", split(0x663399) },
    .{ "red", split(0xff0000) },
    .{ "rosybrown", split(0xbc8f8f) },
    .{ "royalblue", split(0x4169e1) },
    .{ "saddlebrown", split(0x8b4513) },
    .{ "salmon", split(0xfa8072) },
    .{ "sandybrown", split(0xf4a460) },
    .{ "seagreen", split(0x2e8b57) },
    .{ "seashell", split(0xfff5ee) },
    .{ "sienna", split(0xa0522d) },
    .{ "silver", split(0xc0c0c0) },
    .{ "skyblue", split(0x87ceeb) },
    .{ "slateblue", split(0x6a5acd) },
    .{ "slategray", split(0x708090) },
    .{ "slategrey", split(0x708090) },
    .{ "snow", split(0xfffafa) },
    .{ "springgreen", split(0x00ff7f) },
    .{ "steelblue", split(0x4682b4) },
    .{ "tan", split(0xd2b48c) },
    .{ "teal", split(0x008080) },
    .{ "thistle", split(0xd8bfd8) },
    .{ "tomato", split(0xff6347) },
    .{ "turquoise", split(0x40e0d0) },
    .{ "violet", split(0xee82ee) },
    .{ "wheat", split(0xf5deb3) },
    .{ "white", split(0xffffff) },
    .{ "whitesmoke", split(0xf5f5f5) },
    .{ "yellow", split(0xffff00) },
    .{ "yellowgreen", split(0x9acd32) },
});

const testing = std.testing;

test "a style has the colors of its supported declarations" {
    const Case = struct { []const u8, Style };
    for ([_]Case{
        .{ "", .{} },
        .{ "fill:#f96", .{ .fill = .{ 255, 153, 102 } } },
        .{ "fill:#f968;stroke:#FF996680", .{ .fill = .{ 255, 153, 102 }, .stroke = .{ 255, 153, 102 } } },
        .{ " fill : Red , color:rebeccapurple !important", .{ .fill = .{ 255, 0, 0 }, .text = .{ 102, 51, 153 } } },
        .{ "stroke-width:2px,stroke-dasharray:5 5,font-weight:bold", .{} },
        .{ "fill:none,stroke:transparent,color:#12", .{} },
        .{ "fill:#+12345,fill:#12_456,fill:var(--x),fill", .{} },
    }) |case| {
        const text, const expected = case;
        try testing.expectEqualDeep(expected, Style.parse(text));
    }
}

test "text on a fill is black or white, whichever has more contrast" {
    try testing.expectEqual(null, (Style{ .stroke = .{ 1, 2, 3 } }).textColor());
    try testing.expectEqual(Color{ 1, 2, 3 }, (Style{ .fill = .{ 0, 0, 0 }, .text = .{ 1, 2, 3 } }).textColor());
    try testing.expectEqual(Color{ 0, 0, 0 }, (Style{ .fill = .{ 0xfd, 0xe6, 0x8a } }).textColor());
    try testing.expectEqual(Color{ 255, 255, 255 }, (Style{ .fill = .{ 0x25, 0x63, 0xeb } }).textColor());
}

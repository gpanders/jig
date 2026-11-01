//! Argument field types that carry their JSON schema options.

const std = @import("std");

pub const Options = struct {
    description: ?[]const u8 = null,
    min: ?i64 = null,
    max: ?i64 = null,
    min_items: ?usize = null,
};

pub fn String(comptime options: Options) type {
    return struct {
        value: []const u8 = "",

        pub const json_schema = "{\"type\":\"string\"" ++ descriptionJson(options) ++ "}";

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, parse_options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            return .{ .value = try std.json.innerParse([]const u8, allocator, source, parse_options) };
        }
    };
}

pub fn Integer(comptime options: Options) type {
    return struct {
        value: i64 = 0,

        pub const json_schema = "{\"type\":\"integer\"" ++ descriptionJson(options) ++ rangeJson(options) ++ "}";

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, parse_options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            const value = try std.json.innerParse(i64, allocator, source, parse_options);
            // Overflow is the only parse error the JSON layer offers for a number out of range.
            if (options.min) |min| if (value < min) return error.Overflow;
            if (options.max) |max| if (value > max) return error.Overflow;
            return .{ .value = value };
        }
    };
}

pub fn Array(comptime Item: type, comptime options: Options) type {
    return struct {
        items: []const Item = &.{},

        pub const json_schema = "{\"type\":\"array\"" ++ descriptionJson(options) ++
            ",\"items\":" ++ schemaJson(Item) ++ minItemsJson(options) ++ "}";

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, parse_options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            const items = try std.json.innerParse([]const Item, allocator, source, parse_options);
            if (options.min_items) |min| if (items.len < min) return error.LengthMismatch;
            return .{ .items = items };
        }
    };
}

/// JSON schema for a type, built at comptime.
pub fn schemaJson(comptime T: type) []const u8 {
    return comptime schemaText(T);
}

fn schemaText(comptime T: type) []const u8 {
    switch (@typeInfo(T)) {
        .optional => |info| return schemaText(info.child),
        .@"struct" => {
            if (@hasDecl(T, "json_schema")) return T.json_schema;
            return objectJson(T);
        },
        else => @compileError("unsupported tool argument type: " ++ @typeName(T)),
    }
}

fn objectJson(comptime T: type) []const u8 {
    const info = @typeInfo(T).@"struct";
    var properties: []const u8 = "";
    var required: []const u8 = "";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
        if (properties.len != 0) properties = properties ++ ",";
        properties = properties ++ "\"" ++ name ++ "\":" ++ schemaText(FieldType);
        if (attrs.defaultValue(FieldType) == null) {
            if (required.len != 0) required = required ++ ",";
            required = required ++ "\"" ++ name ++ "\"";
        }
    }
    const description = if (@hasDecl(T, "description")) ",\"description\":\"" ++ escape(T.description) ++ "\"" else "";
    return "{\"type\":\"object\"" ++ description ++ ",\"properties\":{" ++ properties ++ "},\"required\":[" ++ required ++ "]}";
}

fn descriptionJson(comptime options: Options) []const u8 {
    return if (options.description) |text| ",\"description\":\"" ++ escape(text) ++ "\"" else "";
}

fn rangeJson(comptime options: Options) []const u8 {
    var out: []const u8 = "";
    if (options.min) |min| out = out ++ ",\"minimum\":" ++ std.fmt.comptimePrint("{d}", .{min})[0..];
    if (options.max) |max| out = out ++ ",\"maximum\":" ++ std.fmt.comptimePrint("{d}", .{max})[0..];
    return out;
}

fn minItemsJson(comptime options: Options) []const u8 {
    return if (options.min_items) |count| ",\"minItems\":" ++ std.fmt.comptimePrint("{d}", .{count})[0..] else "";
}

fn escape(comptime text: []const u8) []const u8 {
    const hex = "0123456789abcdef";
    var out: []const u8 = "";
    for (text, 0..) |byte, index| {
        out = out ++ switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => if (byte < 0x20)
                "\\u00" ++ hex[byte >> 4 ..][0..1] ++ hex[byte & 0xf ..][0..1]
            else
                text[index..][0..1],
        };
    }
    return out;
}

test "schema descriptions are JSON escaped" {
    const Escaped = struct {
        value: String(.{ .description = "a \"quoted\"\nline" }),
    };
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\",\"description\":\"a \\\"quoted\\\"\\nline\"}},\"required\":[\"value\"]}",
        schemaJson(Escaped),
    );
}

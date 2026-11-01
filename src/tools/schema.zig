//! Argument field types that carry their JSON schema options.

const std = @import("std");

pub const Options = struct {
    description: ?[]const u8 = null,
    min: ?i64 = null,
    max: ?i64 = null,
    min_items: ?usize = null,
};

pub fn String(comptime options: Options) type {
    _ = options;
    return struct {
        value: []const u8 = "",
    };
}

pub fn Integer(comptime options: Options) type {
    _ = options;
    return struct {
        value: i64 = 0,
    };
}

pub fn Array(comptime Item: type, comptime options: Options) type {
    _ = options;
    return struct {
        items: []const Item = &.{},
    };
}

/// JSON schema for a type, built at comptime.
pub fn schemaJson(comptime T: type) []const u8 {
    _ = T;
    return "";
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

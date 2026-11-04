//! Argument field types that carry their JSON schema options.

const std = @import("std");

const Stringify = std.json.Stringify;
const WriterError = std.Io.Writer.Error;

pub const StringOptions = struct {
    description: []const u8,
    min_length: ?i64 = null,
    max_length: ?i64 = null,
};

pub const IntegerOptions = struct {
    description: []const u8,
    min: ?i64 = null,
    max: ?i64 = null,
};

pub const ArrayOptions = struct {
    description: []const u8,
    min_items: ?i64 = null,
    max_items: ?i64 = null,
};

pub fn String(comptime options: StringOptions) type {
    return struct {
        value: []const u8 = "",

        pub const expected = "a string";

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, parse_options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            return .{ .value = try std.json.innerParse([]const u8, allocator, source, parse_options) };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try writeScalar(jw, "string", options);
        }
    };
}

pub fn Integer(comptime options: IntegerOptions) type {
    return struct {
        value: i64 = 0,

        pub const expected = "an integer" ++ if (options.min != null and options.max != null)
            std.fmt.comptimePrint(" from {d} to {d}", .{ options.min.?, options.max.? })
        else if (options.min) |min|
            std.fmt.comptimePrint(" of at least {d}", .{min})
        else if (options.max) |max|
            std.fmt.comptimePrint(" of at most {d}", .{max})
        else
            "";

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, parse_options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            const value = try std.json.innerParse(i64, allocator, source, parse_options);
            // Overflow is the only parse error the JSON layer offers for a number out of range.
            if (options.min) |min| if (value < min) return error.Overflow;
            if (options.max) |max| if (value > max) return error.Overflow;
            return .{ .value = value };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try writeScalar(jw, "integer", options);
        }
    };
}

pub fn Array(comptime Item: type, comptime options: ArrayOptions) type {
    return struct {
        items: []const Item = &.{},

        pub const Element = Item;
        pub const expected = "an array" ++ if (options.min_items) |min| std.fmt.comptimePrint(" of at least {d} item(s)", .{min}) else "";

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, parse_options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            const items = try std.json.innerParse([]const Item, allocator, source, parse_options);
            if (options.min_items) |min| if (items.len < min) return error.LengthMismatch;
            if (options.max_items) |max| if (items.len > max) return error.LengthMismatch;
            return .{ .items = items };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("array");
            try writeDescription(jw, options);
            try jw.objectField("items");
            try writeJson(jw, Item);
            try writeConstraints(jw, options);
            try jw.endObject();
        }
    };
}

/// JSON schema for a type, built at comptime.
pub fn schemaJson(comptime T: type) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(200_000);
        var buffer: [16 * 1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var jw: Stringify = .{ .writer = &writer };
        writeJson(&jw, T) catch unreachable;
        const text: [writer.end]u8 = buffer[0..writer.end].*;
        break :blk &text;
    };
}

fn writeJson(jw: *Stringify, comptime T: type) WriterError!void {
    switch (@typeInfo(T)) {
        .optional => |info| try writeJson(jw, info.child),
        .@"struct" => |info| {
            if (@hasDecl(T, "writeSchema")) return T.writeSchema(jw);

            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("object");
            if (@hasDecl(T, "description")) {
                try jw.objectField("description");
                try jw.write(T.description);
            }
            try jw.objectField("properties");
            try jw.beginObject();
            inline for (info.field_names, info.field_types) |name, FieldType| {
                try jw.objectField(name);
                try writeJson(jw, FieldType);
            }
            try jw.endObject();
            try jw.objectField("required");
            try jw.beginArray();
            inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
                if (attrs.defaultValue(FieldType) != null) continue;
                try jw.write(name);
            }
            try jw.endArray();
            try jw.endObject();
        },
        else => @compileError("unsupported tool argument type: " ++ @typeName(T)),
    }
}

fn writeScalar(jw: *Stringify, comptime type_name: []const u8, comptime options: anytype) WriterError!void {
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write(type_name);
    try writeDescription(jw, options);
    try writeConstraints(jw, options);
    try jw.endObject();
}

fn writeDescription(jw: *Stringify, comptime options: anytype) WriterError!void {
    try jw.objectField("description");
    try jw.write(options.description);
}

fn writeConstraints(jw: *Stringify, comptime options: anytype) WriterError!void {
    try writeOption(jw, options, "min", "minimum");
    try writeOption(jw, options, "max", "maximum");
    try writeOption(jw, options, "min_length", "minLength");
    try writeOption(jw, options, "max_length", "maxLength");
    try writeOption(jw, options, "min_items", "minItems");
    try writeOption(jw, options, "max_items", "maxItems");
}

fn writeOption(jw: *Stringify, comptime options: anytype, comptime field: []const u8, comptime key: []const u8) WriterError!void {
    if (!@hasField(@TypeOf(options), field)) return;
    if (@field(options, field)) |value| {
        try jw.objectField(key);
        try jw.write(value);
    }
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

//! Argument field types that carry their JSON schema options.

const std = @import("std");
const WriterError = std.Io.Writer.Error;
const Stringify = std.json.Stringify;

pub const StringOptions = struct {
    description: []const u8,
    min_length: ?i64 = null,
};

pub const IntegerOptions = struct {
    description: []const u8,
    min: ?i64 = null,
    max: ?i64 = null,
};

pub const NumberOptions = struct {
    description: []const u8,
    min: ?f64 = null,
    max: ?f64 = null,
};

pub const BooleanOptions = struct {
    description: []const u8,
};

pub const ArrayOptions = struct {
    description: []const u8,
    min_items: ?i64 = null,
};

pub fn String(comptime options: StringOptions) type {
    return struct {
        value: []const u8 = "",

        const Self = @This();

        pub const expected = "a string" ++ if (options.min_length) |min|
            std.fmt.comptimePrint(" of at least {d} character(s)", .{min})
        else
            "";

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            parse_options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            const value = try std.json.innerParse([]const u8, allocator, source, parse_options);
            if (options.min_length) |min| {
                // The JSON scanner rejects invalid UTF-8 and unpaired surrogates.
                const length = std.unicode.utf8CountCodepoints(value) catch unreachable;
                if (length < min) return error.LengthMismatch;
            }
            return .{ .value = value };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try writeScalar(jw, "string", options);
        }
    };
}

pub fn Boolean(comptime options: BooleanOptions) type {
    return struct {
        value: bool = false,

        const Self = @This();

        pub const expected = "true or false";

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            parse_options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            return .{ .value = try std.json.innerParse(bool, allocator, source, parse_options) };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try writeScalar(jw, "boolean", options);
        }
    };
}

pub fn Integer(comptime options: IntegerOptions) type {
    return struct {
        value: i64 = 0,

        const Self = @This();

        pub const expected = "an integer" ++ if (options.min != null and options.max != null)
            std.fmt.comptimePrint(" from {d} to {d}", .{ options.min.?, options.max.? })
        else if (options.min) |min|
            std.fmt.comptimePrint(" of at least {d}", .{min})
        else if (options.max) |max|
            std.fmt.comptimePrint(" of at most {d}", .{max})
        else
            "";

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            parse_options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            const value = try std.json.innerParse(i64, allocator, source, parse_options);
            // Overflow is the only parse error the JSON layer offers for a number out of range.
            if (options.min) |min| {
                if (value < min) {
                    return error.Overflow;
                }
            }
            if (options.max) |max| {
                if (value > max) {
                    return error.Overflow;
                }
            }
            return .{ .value = value };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try writeScalar(jw, "integer", options);
        }
    };
}

pub fn Number(comptime options: NumberOptions) type {
    return struct {
        value: f64 = 0,

        const Self = @This();

        pub const expected = "a number" ++ if (options.min != null and options.max != null)
            std.fmt.comptimePrint(" from {d} to {d}", .{ options.min.?, options.max.? })
        else if (options.min) |min|
            std.fmt.comptimePrint(" of at least {d}", .{min})
        else if (options.max) |max|
            std.fmt.comptimePrint(" of at most {d}", .{max})
        else
            "";

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            parse_options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            const value = try std.json.innerParse(f64, allocator, source, parse_options);
            if (!std.math.isFinite(value)) return error.Overflow;
            if (options.min) |min| {
                if (value < min) return error.Overflow;
            }
            if (options.max) |max| {
                if (value > max) return error.Overflow;
            }
            return .{ .value = value };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try writeScalar(jw, "number", options);
        }
    };
}

pub fn Array(comptime Item: type, comptime options: ArrayOptions) type {
    return struct {
        items: []const Item = &.{},

        const Self = @This();

        pub const Element = Item;
        pub const expected = "an array" ++ if (options.min_items) |min| std.fmt.comptimePrint(
            " of at least {d} item(s)",
            .{min},
        ) else "";

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            parse_options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            const items = try std.json.innerParse([]const Item, allocator, source, parse_options);
            if (options.min_items) |min| {
                if (items.len < min) {
                    return error.LengthMismatch;
                }
            }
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

pub const Options = struct {
    description: []const u8,
};

/// A JSON-encoded string or raw JSON value, captured as its serialized JSON text.
pub fn Json(comptime options: Options) type {
    return struct {
        text: []const u8 = "",

        const Self = @This();

        pub const expected = "a JSON value or JSON-encoded string";

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            parse_options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            const value = try std.json.innerParse(std.json.Value, allocator, source, parse_options);
            if (value == .string) {
                const raw = std.mem.trim(u8, value.string, " \t\r\n");
                if (raw.len == 0) return error.UnexpectedToken;
                const parsed = std.json.parseFromSliceLeaky(
                    std.json.Value,
                    allocator,
                    raw,
                    .{},
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.UnexpectedToken,
                };
                return .{ .text = try Stringify.valueAlloc(allocator, parsed, .{}) };
            }
            return .{ .text = try Stringify.valueAlloc(allocator, value, .{}) };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("string");
            try writeDescription(jw, options);
            try jw.endObject();
        }
    };
}

/// One of the tags of `E`, as a string.
pub fn Enum(comptime E: type, comptime options: Options) type {
    const names = @typeInfo(E).@"enum".field_names;
    return struct {
        value: E = @fromBackingInt(@intCast(0)),

        const Self = @This();

        pub const expected = "one of " ++ blk: {
            var text: []const u8 = "";
            for (names, 0..) |name, index| text = text ++ (if (index > 0) ", " else "") ++ name;
            break :blk text;
        };

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            parse_options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            return .{ .value = try std.json.innerParse(E, allocator, source, parse_options) };
        }

        pub fn writeSchema(jw: *Stringify) WriterError!void {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("string");
            try writeDescription(jw, options);
            try jw.objectField("enum");
            try jw.beginArray();
            inline for (names) |name| try jw.write(name);
            try jw.endArray();
            try jw.endObject();
        }
    };
}

/// JSON schema for a type, built at comptime.
pub fn schemaJson(comptime T: type) []const u8 {
    return buildSchemaJson(T, false);
}

/// JSON schema for a struct type with an optional `background` boolean property
/// added at comptime, or null when `T` already declares a `background` field.
pub fn schemaJsonWithBackground(comptime T: type) ?[]const u8 {
    if (@typeInfo(T) != .@"struct") return null;
    if (@hasDecl(T, "writeSchema") or @hasDecl(T, "jsonStringify")) return null;
    if (@hasField(T, "background")) return null;
    return buildSchemaJson(T, true);
}

fn buildSchemaJson(comptime T: type, comptime add_background: bool) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(200_000);
        var buffer: [16 * 1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var jw: Stringify = .{ .writer = &writer };
        writeJsonOptions(&jw, T, add_background) catch unreachable;
        const text: [writer.end]u8 = buffer[0..writer.end].*;
        break :blk &text;
    };
}

fn writeJson(jw: *Stringify, comptime T: type) WriterError!void {
    return writeJsonOptions(jw, T, false);
}

fn writeJsonOptions(jw: *Stringify, comptime T: type, comptime add_background: bool) WriterError!void {
    if (T == std.json.Value) {
        try jw.beginObject();
        return jw.endObject();
    }
    switch (@typeInfo(T)) {
        .optional => |info| try writeJson(jw, info.child),
        .@"struct" => |info| {
            if (@hasDecl(T, "writeSchema")) {
                return T.writeSchema(jw);
            }
            if (@hasDecl(T, "jsonStringify")) {
                try jw.beginObject();
                return jw.endObject();
            }

            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("object");
            try jw.objectField("properties");
            try jw.beginObject();
            inline for (info.field_names, info.field_types) |name, FieldType| {
                try jw.objectField(name);
                try writeJson(jw, FieldType);
            }
            if (add_background) {
                try jw.objectField("background");
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("boolean");
                try jw.objectField("description");
                try jw.write(background_description);
                try jw.endObject();
            }
            try jw.endObject();
            try jw.objectField("required");
            try jw.beginArray();
            inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
                if (attrs.defaultValue(FieldType) != null) {
                    continue;
                }
                try jw.write(name);
            }
            try jw.endArray();
            try jw.endObject();
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("unsupported schema type: " ++ @typeName(T));
            if (info.child == u8) return writeType(jw, "string");
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("array");
            try jw.objectField("items");
            try writeJson(jw, info.child);
            try jw.endObject();
        },
        .int => try writeType(jw, "integer"),
        .float => try writeType(jw, "number"),
        .bool => try writeType(jw, "boolean"),
        .@"enum" => |info| {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("string");
            try jw.objectField("enum");
            try jw.beginArray();
            inline for (info.field_names) |name| try jw.write(name);
            try jw.endArray();
            try jw.endObject();
        },
        else => @compileError("unsupported schema type: " ++ @typeName(T)),
    }
}

fn writeType(jw: *Stringify, comptime type_name: []const u8) WriterError!void {
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write(type_name);
    try jw.endObject();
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
    try writeOption(jw, options, "min_items", "minItems");
    try writeOption(jw, options, "min_length", "minLength");
}

fn writeOption(
    jw: *Stringify,
    comptime options: anytype,
    comptime field: []const u8,
    comptime key: []const u8,
) WriterError!void {
    if (!@hasField(@TypeOf(options), field)) {
        return;
    }
    if (@field(options, field)) |value| {
        try jw.objectField(key);
        try jw.write(value);
    }
}

pub const background_description =
    "Run in the background as a job and return immediately with its job number.";

pub const BackgroundSchema = struct {
    declared: bool = false,
    is_boolean: bool = false,
    default: bool = false,
    can_add: bool = false,
};

/// Whether `json` may contain a `background` key, literal or unicode-escaped.
pub fn mayHaveBackground(json: []const u8) bool {
    return std.mem.find(u8, json, "\"background\"") != null or std.mem.find(u8, json, "\\u") != null;
}

/// The `background` property of `parameters_json`, or null when it declares
/// none.
fn backgroundProperty(root: std.json.Value) ?std.json.Value {
    if (root != .object) return null;
    const props = root.object.get("properties") orelse return null;
    if (props != .object) return null;
    return props.object.get("background");
}

/// Whether parsed schema `root` declares a `background` property.
pub fn declaresBackgroundValue(root: std.json.Value) bool {
    return backgroundProperty(root) != null;
}

/// Inspects the `background` property of `parameters_json` in a single parse.
pub fn backgroundSchema(
    arena: std.mem.Allocator,
    parameters_json: []const u8,
) std.mem.Allocator.Error!BackgroundSchema {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, parameters_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    if (root != .object) return .{};
    const props = root.object.get("properties") orelse return .{ .can_add = true };
    if (props != .object) return .{};
    const property = props.object.get("background") orelse return .{ .can_add = true };
    if (property != .object) return .{ .declared = true };
    const kind = property.object.get("type") orelse return .{ .declared = true };
    const is_boolean = kind == .string and std.mem.eql(u8, kind.string, "boolean");
    const default_val = property.object.get("default");
    const default = is_boolean and default_val != null and default_val.? == .bool and default_val.?.bool;
    return .{
        .declared = true,
        .is_boolean = is_boolean,
        .default = default,
        .can_add = false,
    };
}

/// The `default` of the `background` property of `parameters_json`, or false
/// when it sets none.
pub fn backgroundDefault(arena: std.mem.Allocator, parameters_json: []const u8) std.mem.Allocator.Error!bool {
    if (!mayHaveBackground(parameters_json)) return false;
    return (try backgroundSchema(arena, parameters_json)).default;
}

const max_order_depth: usize = 32;

/// Reorders every object schema's `properties` map in `parameters_json` so
/// keys listed in `required` come first in their declared order, followed by
/// remaining keys in ascending lexicographical order. Leaves non-object or
/// invalid JSON unchanged.
pub fn orderProperties(
    arena: std.mem.Allocator,
    parameters_json: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (std.mem.find(u8, parameters_json, "\"properties\"") == null) return parameters_json;
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, parameters_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return parameters_json,
    };
    if (!try orderValueProperties(arena, &root, 0)) return parameters_json;
    return Stringify.valueAlloc(arena, root, .{});
}

fn orderValueProperties(
    arena: std.mem.Allocator,
    value: *std.json.Value,
    depth: usize,
) std.mem.Allocator.Error!bool {
    if (depth >= max_order_depth) return false;
    switch (value.*) {
        .object => |*obj| {
            var changed = false;
            if (obj.getPtr("properties")) |props| {
                if (props.* == .object and props.object.count() > 1) {
                    if (try reorderPropertiesMap(arena, &props.object, obj.get("required"))) {
                        changed = true;
                    }
                }
            }
            for (obj.values()) |*child| {
                if (try orderValueProperties(arena, child, depth + 1)) changed = true;
            }
            return changed;
        },
        .array => |*arr| {
            var changed = false;
            for (arr.items) |*item| {
                if (try orderValueProperties(arena, item, depth + 1)) changed = true;
            }
            return changed;
        },
        else => return false,
    }
}

fn reorderPropertiesMap(
    arena: std.mem.Allocator,
    props: *std.json.ObjectMap,
    required_opt: ?std.json.Value,
) std.mem.Allocator.Error!bool {
    var ordered: std.json.ObjectMap = .empty;
    try ordered.ensureTotalCapacity(arena, props.count());
    if (required_opt) |required| {
        if (required == .array) {
            for (required.array.items) |item| {
                if (item != .string) continue;
                const val = props.get(item.string) orelse continue;
                if (!ordered.contains(item.string)) ordered.putAssumeCapacity(item.string, val);
            }
        }
    }
    const rest = try arena.alloc([]const u8, props.count() - ordered.count());
    var count: usize = 0;
    for (props.keys()) |key| {
        if (!ordered.contains(key)) {
            rest[count] = key;
            count += 1;
        }
    }
    std.debug.assert(count == rest.len);
    std.mem.sort([]const u8, rest, {}, lessThanKey);
    for (rest) |key| {
        if (props.get(key)) |val| ordered.putAssumeCapacity(key, val);
    }
    std.debug.assert(ordered.count() == props.count());
    var changed = false;
    for (props.keys(), ordered.keys()) |old_key, new_key| {
        if (!std.mem.eql(u8, old_key, new_key)) {
            changed = true;
            break;
        }
    }
    if (!changed) return false;
    props.* = ordered;
    return true;
}

fn lessThanKey(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The schema of `parameters_json` sent to the model: without the
/// properties whose `visibility` is `"lua"` and without the `visibility`
/// keyword.
pub fn forModel(arena: std.mem.Allocator, parameters_json: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.find(u8, parameters_json, "\"visibility\"") == null) return parameters_json;
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, parameters_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return parameters_json,
    };
    if (root != .object) return parameters_json;
    const props = root.object.getPtr("properties") orelse return parameters_json;
    if (props.* != .object) return parameters_json;
    var hidden: std.ArrayList([]const u8) = .empty;
    var changed = false;
    var index: usize = 0;
    while (index < props.object.count()) {
        const name = props.object.keys()[index];
        const property = &props.object.values()[index];
        if (property.* == .object) if (property.object.fetchOrderedRemove("visibility")) |removed| {
            changed = true;
            if (removed.value == .string and std.mem.eql(u8, removed.value.string, "lua")) {
                try hidden.append(arena, name);
                props.object.orderedRemoveAt(index);
                continue;
            }
        };
        index += 1;
    }
    if (!changed) return parameters_json;
    if (root.object.getPtr("required")) |required| if (required.* == .array) {
        var kept: usize = 0;
        for (required.array.items) |item| {
            const drop = item == .string and for (hidden.items) |name| {
                if (std.mem.eql(u8, name, item.string)) break true;
            } else false;
            if (drop) continue;
            required.array.items[kept] = item;
            kept += 1;
        }
        required.array.shrinkRetainingCapacity(kept);
    };
    return Stringify.valueAlloc(arena, root, .{});
}

/// The first problem with the `visibility` of a property in
/// `parameters_json`, or null. A property's `visibility` is `"both"` or
/// `"lua"`.
pub fn visibilityProblem(arena: std.mem.Allocator, parameters_json: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (std.mem.find(u8, parameters_json, "\"visibility\"") == null) return null;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, parameters_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (root != .object) return null;
    const props = root.object.get("properties") orelse return null;
    if (props != .object) return null;
    for (props.object.keys(), props.object.values()) |name, property| {
        if (property != .object) continue;
        const visibility = property.object.get("visibility") orelse continue;
        const valid = visibility == .string and
            (std.mem.eql(u8, visibility.string, "both") or std.mem.eql(u8, visibility.string, "lua"));
        if (!valid) return try arena.print("the visibility of {s} must be both or lua", .{name});
    }
    return null;
}

/// `json`, a schema object with a `properties` object, with the property
/// `name` set to `property_json` at comptime.
pub fn withPropertyJson(
    comptime json: []const u8,
    comptime name: []const u8,
    comptime property_json: []const u8,
) []const u8 {
    if (std.mem.find(u8, json, "\"" ++ name ++ "\":") != null) {
        @compileError("schema already declares property " ++ name);
    }
    const key = "\"properties\":{";
    const at = (std.mem.find(u8, json, key) orelse @compileError("schema has no properties")) + key.len;
    const separator = if (json[at] == '}') "" else ",";
    return json[0..at] ++ "\"" ++ name ++ "\":" ++ property_json ++ separator ++ json[at..];
}

fn canAddBackgroundValue(root: std.json.Value) bool {
    if (root != .object) return false;
    if (root.object.get("properties")) |props| {
        if (props != .object) return false;
        if (props.object.contains("background")) return false;
    }
    return true;
}

/// Adds an optional `background` boolean property to a JSON Schema object if
/// one is not already present. Leaves non-object or malformed schemas unchanged.
pub fn withBackground(arena: std.mem.Allocator, parameters_json: []const u8) std.mem.Allocator.Error![]const u8 {
    return addBackground(arena, parameters_json, null);
}

/// Adds the property as `withBackground` does, with the default `true`.
pub fn withBackgroundByDefault(
    arena: std.mem.Allocator,
    parameters_json: []const u8,
) std.mem.Allocator.Error![]const u8 {
    return addBackground(arena, parameters_json, true);
}

fn addBackground(
    arena: std.mem.Allocator,
    parameters_json: []const u8,
    default: ?bool,
) std.mem.Allocator.Error![]const u8 {
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, parameters_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return parameters_json,
    };
    if (!canAddBackgroundValue(root)) return parameters_json;
    const props_entry = try root.object.getOrPut(arena, "properties");
    if (!props_entry.found_existing) {
        props_entry.value_ptr.* = .{ .object = .empty };
    }

    var bg: std.json.ObjectMap = .empty;
    try bg.put(arena, "type", .{ .string = "boolean" });
    try bg.put(arena, "description", .{ .string = background_description });
    if (default) |value| try bg.put(arena, "default", .{ .bool = value });
    try props_entry.value_ptr.object.put(arena, "background", .{ .object = bg });
    return Stringify.valueAlloc(arena, root, .{});
}

pub const BackgroundArgs = struct {
    /// The value of `background`, or null when the arguments leave it out.
    background: ?bool,
    args_json: []const u8,
};

/// Extracts and removes a top-level `background` boolean from `args_json`.
/// Returns `error.InvalidBackground` when `background` is present with a
/// non-boolean value.
pub fn stripBackground(
    arena: std.mem.Allocator,
    args_json: []const u8,
) (std.mem.Allocator.Error || error{InvalidBackground})!BackgroundArgs {
    if (!mayHaveBackground(args_json)) {
        return .{ .background = null, .args_json = args_json };
    }
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .background = null, .args_json = args_json },
    };
    if (root != .object) return .{ .background = null, .args_json = args_json };
    const removed = root.object.fetchSwapRemove("background") orelse {
        return .{ .background = null, .args_json = args_json };
    };
    const flag: ?bool = switch (removed.value) {
        .bool => |b| b,
        .null => null,
        else => return error.InvalidBackground,
    };
    return .{
        .background = flag,
        .args_json = try Stringify.valueAlloc(arena, root, .{}),
    };
}

const Limited = struct {
    value: String(.{ .description = "d", .min_length = 2 }),
};

test "the model's schema leaves out lua-only properties and the visibility keyword" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const declared =
        \\{"type":"object","properties":{"to":{"type":"integer","visibility":"both"},
        \\"background":{"type":"boolean","default":true,"visibility":"lua"}},"required":["to","background"]}
    ;
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"to\":{\"type\":\"integer\"}},\"required\":[\"to\"]}",
        try forModel(arena, declared),
    );
    const plain = "{\"type\":\"object\",\"properties\":{\"to\":{\"type\":\"integer\"}}}";
    try std.testing.expectEqual(plain.ptr, (try forModel(arena, plain)).ptr);
    const named_visibility = "{\"type\":\"object\",\"properties\":{\"visibility\":{\"type\":\"string\"}}}";
    try std.testing.expectEqual(named_visibility.ptr, (try forModel(arena, named_visibility)).ptr);
}

test "the background flag of a schema has a default and a boolean type" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const flag = "{\"type\":\"object\",\"properties\":{\"background\":{\"type\":\"boolean\",\"default\":true}}}";
    try std.testing.expect(try backgroundDefault(arena, flag));
    try std.testing.expectEqual(
        BackgroundSchema{ .declared = true, .is_boolean = true, .default = true, .can_add = false },
        try backgroundSchema(arena, flag),
    );
    const fill = "{\"type\":\"object\",\"properties\":{\"background\":{\"type\":\"string\",\"default\":\"red\"}}}";
    try std.testing.expect(!try backgroundDefault(arena, fill));
    try std.testing.expectEqual(
        BackgroundSchema{ .declared = true, .is_boolean = false, .default = false, .can_add = false },
        try backgroundSchema(arena, fill),
    );
    const untyped = "{\"type\":\"object\",\"properties\":{\"background\":{\"default\":true}}}";
    try std.testing.expect(!try backgroundDefault(arena, untyped));
    try std.testing.expectEqual(
        BackgroundSchema{ .declared = true, .is_boolean = false, .default = false, .can_add = false },
        try backgroundSchema(arena, untyped),
    );
    try std.testing.expect(!try backgroundDefault(arena, "{\"type\":\"object\"}"));
    try std.testing.expectEqual(
        BackgroundSchema{ .declared = false, .is_boolean = false, .default = false, .can_add = true },
        try backgroundSchema(arena, "{\"type\":\"object\"}"),
    );
    try std.testing.expectEqual(BackgroundSchema{}, try backgroundSchema(arena, "not json"));
}

test "stripBackground handles unicode-escaped background keys" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const enabled = try stripBackground(arena, "{\"\\u0062ackground\":true,\"a\":1}");
    try std.testing.expectEqual(@as(?bool, true), enabled.background);
    try std.testing.expectEqualStrings("{\"a\":1}", enabled.args_json);
    const disabled = try stripBackground(arena, "{\"\\u0062ackground\":false,\"a\":1}");
    try std.testing.expectEqual(@as(?bool, false), disabled.background);
    try std.testing.expectEqualStrings("{\"a\":1}", disabled.args_json);
}

test "a property's visibility must be both or lua" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const valid = "{\"properties\":{\"a\":{\"visibility\":\"both\"},\"b\":{\"visibility\":\"lua\"}}}";
    try std.testing.expectEqual(null, try visibilityProblem(arena, valid));
    try std.testing.expectEqualStrings(
        "the visibility of b must be both or lua",
        (try visibilityProblem(arena, "{\"properties\":{\"b\":{\"visibility\":\"direct\"}}}")).?,
    );
}

test "withPropertyJson adds a property at comptime" {
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"b\":{},\"a\":{}}}",
        comptime withPropertyJson("{\"type\":\"object\",\"properties\":{\"a\":{}}}", "b", "{}"),
    );
    try std.testing.expectEqualStrings(
        "{\"properties\":{\"b\":{}}}",
        comptime withPropertyJson("{\"properties\":{}}", "b", "{}"),
    );
}

test "string length limits appear in the schema and the expected text" {
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\",\"description\":\"d\"," ++
            "\"minLength\":2}},\"required\":[\"value\"]}",
        schemaJson(Limited),
    );
    try std.testing.expectEqualStrings("a string of at least 2 character(s)", @FieldType(Limited, "value").expected);
}

test "string length limits count characters, not bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "\u{e9}\u{e9}", "\u{e9}\u{e9}\u{e9}" }) |value| {
        const json = try arena.print("{{\"value\":\"{s}\"}}", .{value});
        try std.testing.expectEqualStrings(
            value,
            (try std.json.parseFromSliceLeaky(Limited, arena, json, .{})).value.value,
        );
    }
    const short = try arena.print("{{\"value\":\"{s}\"}}", .{"\u{e9}"});
    try std.testing.expectError(error.LengthMismatch, std.json.parseFromSliceLeaky(Limited, arena, short, .{}));
}

test "a boolean field appears as a boolean in the schema and parses true and false" {
    const Flagged = struct {
        flag: Boolean(.{ .description = "d" }),
    };
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"flag\":{\"type\":\"boolean\",\"description\":\"d\"}}," ++
            "\"required\":[\"flag\"]}",
        schemaJson(Flagged),
    );
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect((try std.json.parseFromSliceLeaky(Flagged, arena, "{\"flag\":true}", .{})).flag.value);
    try std.testing.expect(!(try std.json.parseFromSliceLeaky(Flagged, arena, "{\"flag\":false}", .{})).flag.value);
}

test "schema descriptions are JSON escaped" {
    const Escaped = struct {
        value: String(.{ .description = "a \"quoted\"\nline" }),
    };
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\",\"description\":\"a " ++
            "\\\"quoted\\\"\\nline\"}},\"required\":[\"value\"]}",
        schemaJson(Escaped),
    );
}

test "a result schema describes plain field types" {
    const Line = struct { text: []const u8, number: u32 };
    const Result = struct {
        path: []const u8,
        code: ?i32 = null,
        elapsed: ?f64 = null,
        running: ?bool = null,
        killed: ?enum { timeout, interrupt } = null,
        lines: []const Line = &.{},
        denied: ?[]const []const u8 = null,
    };
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{" ++
            "\"path\":{\"type\":\"string\"}," ++
            "\"code\":{\"type\":\"integer\"}," ++
            "\"elapsed\":{\"type\":\"number\"}," ++
            "\"running\":{\"type\":\"boolean\"}," ++
            "\"killed\":{\"type\":\"string\",\"enum\":[\"timeout\",\"interrupt\"]}," ++
            "\"lines\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{" ++
            "\"text\":{\"type\":\"string\"},\"number\":{\"type\":\"integer\"}}," ++
            "\"required\":[\"text\",\"number\"]}}," ++
            "\"denied\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}," ++
            "\"required\":[\"path\"]}",
        schemaJson(Result),
    );
}

test "schema enum lists values, parses valid entries and rejects others" {
    const Mode = enum { run, output, stop };
    const Args = struct {
        action: ?Enum(Mode, .{ .description = "What to do." }) = null,
    };
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"description\":\"What to do.\"," ++
            "\"enum\":[\"run\",\"output\",\"stop\"]}},\"required\":[]}",
        schemaJson(Args),
    );
    try std.testing.expectEqualStrings(
        "one of run, output, stop",
        @typeInfo(@FieldType(Args, "action")).optional.child.expected,
    );

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(Args, arena, "{\"action\":\"output\"}", .{});
    try std.testing.expectEqual(Mode.output, parsed.action.?.value);
    try std.testing.expectError(
        error.InvalidEnumTag,
        std.json.parseFromSliceLeaky(Args, arena, "{\"action\":\"fly\"}", .{}),
    );
}

test "orderProperties places required keys first then remaining keys alphabetically" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const input =
        "{\"type\":\"object\",\"properties\":{" ++
        "\"timeout\":{\"type\":\"number\"}," ++
        "\"script\":{\"type\":\"string\"}," ++
        "\"background\":{\"type\":\"boolean\"}," ++
        "\"description\":{\"type\":\"string\"}," ++
        "\"items\":{\"type\":\"array\",\"items\":{\"type\":\"object\"," ++
        "\"properties\":{\"b\":{\"type\":\"string\"},\"a\":{\"type\":\"string\"},\"c\":{\"type\":\"string\"}}," ++
        "\"required\":[\"c\",\"c\",\"missing\"]}}" ++
        "},\"required\":[\"description\",\"script\",\"description\",\"unknown\"]}";
    const ordered = try orderProperties(arena, input);
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{" ++
            "\"description\":{\"type\":\"string\"}," ++
            "\"script\":{\"type\":\"string\"}," ++
            "\"background\":{\"type\":\"boolean\"}," ++
            "\"items\":{\"type\":\"array\",\"items\":{\"type\":\"object\"," ++
            "\"properties\":{\"c\":{\"type\":\"string\"},\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"string\"}}," ++
            "\"required\":[\"c\",\"c\",\"missing\"]}}," ++
            "\"timeout\":{\"type\":\"number\"}" ++
            "},\"required\":[\"description\",\"script\",\"description\",\"unknown\"]}",
        ordered,
    );

    const already = try orderProperties(arena, ordered);
    try std.testing.expectEqual(ordered.ptr, already.ptr);

    const no_required =
        "{\"type\":\"object\",\"properties\":{\"z\":{\"type\":\"string\"},\"a\":{\"type\":\"string\"}}}";
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"},\"z\":{\"type\":\"string\"}}}",
        try orderProperties(arena, no_required),
    );

    const invalid = "{not json";
    try std.testing.expectEqual(invalid.ptr, (try orderProperties(arena, invalid)).ptr);
}

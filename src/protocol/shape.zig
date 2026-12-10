//! A hash of the shape of types: what their JSON encoding depends on.

const std = @import("std");

/// 16 lowercase hex digits that identify the shape of the types in `roots`
/// and every type they reach: field names, field types, optional fields,
/// default values, enum tags and union variants. Declarations and doc
/// comments are not part of the shape.
pub fn hashOf(comptime roots: anytype) *const [16]u8 {
    const digits = comptime digitsOf(roots);
    return digits;
}

fn digitsOf(comptime roots: anytype) *const [16]u8 {
    @setEvalBranchQuota(10_000_000);
    var text: []const u8 = "";
    var seen: []const type = &.{};
    for (@typeInfo(@TypeOf(roots)).@"struct".field_names) |name| {
        const each = signature(@field(roots, name), seen);
        text = text ++ each.text ++ "|";
        seen = each.seen;
    }
    const value = std.hash.Wyhash.hash(0, text);
    return std.fmt.comptimePrint("{x:0>16}", .{value})[0..16];
}

const Walk = struct { text: []const u8, seen: []const type };

fn signature(comptime T: type, comptime seen: []const type) Walk {
    for (seen, 0..) |earlier, index| {
        if (earlier == T) return .{ .text = std.fmt.comptimePrint("#{d}", .{index}), .seen = seen };
    }
    return switch (@typeInfo(T)) {
        .void => .{ .text = "void", .seen = seen },
        .bool, .int, .float, .comptime_int => .{ .text = @typeName(T), .seen = seen },
        .optional => |info| prefixed(info.child, "?", seen),
        .array => |info| prefixed(info.child, std.fmt.comptimePrint("[{d}]", .{info.len}), seen),
        .pointer => |info| if (info.child == u8 and info.size == .slice)
            .{ .text = "string", .seen = seen }
        else
            prefixed(info.child, if (info.size == .one) "*" else "[]", seen),
        .@"enum" => |info| enumSignature(T, info, seen),
        .@"struct" => |info| if (mapValue(T)) |Value|
            prefixed(Value, "map:", seen)
        else
            structSignature(T, info, seen),
        .@"union" => |info| unionSignature(T, info, seen),
        else => @compileError("no shape for " ++ @typeName(T)),
    };
}

/// The value type of a `std.json.ArrayHashMap`, which the wire carries as a
/// JSON object.
fn mapValue(comptime T: type) ?type {
    if (!@hasField(T, "map")) return null;
    const Map = @FieldType(T, "map");
    if (!@hasDecl(Map, "get")) return null;
    const Value = @typeInfo(@typeInfo(@TypeOf(Map.get)).@"fn".return_type.?).optional.child;
    return if (T == std.json.ArrayHashMap(Value)) Value else null;
}

fn prefixed(comptime Child: type, comptime prefix: []const u8, comptime seen: []const type) Walk {
    const child = signature(Child, seen);
    return .{ .text = prefix ++ child.text, .seen = child.seen };
}

fn enumSignature(comptime T: type, comptime info: std.builtin.Type.Enum, comptime seen: []const type) Walk {
    var text: []const u8 = "e{";
    for (info.field_names) |name| text = text ++ name ++ ",";
    return .{ .text = text ++ "}", .seen = seen ++ .{T} };
}

fn structSignature(comptime T: type, comptime info: std.builtin.Type.Struct, comptime seen: []const type) Walk {
    var walk: Walk = .{ .text = if (custom(T)) "cs{" else "s{", .seen = seen ++ .{T} };
    for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        if (attrs.@"comptime") continue;
        const field = signature(Field, walk.seen);
        walk.text = walk.text ++ name ++ ":" ++ field.text;
        if (attrs.default_value_ptr == null) {} else if (holdsArray(Field) or mapField(Field)) {
            walk.text = walk.text ++ "=?";
        } else {
            walk.text = walk.text ++ "=" ++ valueText(Field, attrs.defaultValue(Field).?);
        }
        walk.text = walk.text ++ ";";
        walk.seen = field.seen;
    }
    walk.text = walk.text ++ "}";
    return walk;
}

fn unionSignature(comptime T: type, comptime info: std.builtin.Type.Union, comptime seen: []const type) Walk {
    var walk: Walk = .{ .text = if (custom(T)) "cu{" else "u{", .seen = seen ++ .{T} };
    for (info.field_names, info.field_types) |name, Field| {
        const field = signature(Field, walk.seen);
        walk.text = walk.text ++ name ++ ":" ++ field.text ++ ";";
        walk.seen = field.seen;
    }
    walk.text = walk.text ++ "}";
    return walk;
}

fn custom(comptime T: type) bool {
    return @hasDecl(T, "jsonStringify") or @hasDecl(T, "jsonParse");
}

/// Whether a value of `T` holds an array in place. Arrays are fixed buffers
/// whose default may be undefined, so only the presence of such a default
/// counts.
fn holdsArray(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => true,
        .optional => |info| holdsArray(info.child),
        .@"struct" => |info| for (info.field_types) |Field| {
            if (holdsArray(Field)) break true;
        } else false,
        .@"union" => |info| for (info.field_types) |Field| {
            if (holdsArray(Field)) break true;
        } else false,
        else => false,
    };
}

fn mapField(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => mapValue(T) != null,
        .optional => |info| mapField(info.child),
        else => false,
    };
}

fn valueText(comptime T: type, comptime value: T) []const u8 {
    return switch (@typeInfo(T)) {
        .void => "",
        .bool, .int, .float, .comptime_int => std.fmt.comptimePrint("{}", .{value}),
        .@"enum" => @tagName(value),
        .optional => |info| if (value) |child| valueText(info.child, child) else "null",
        .pointer => |info| if (info.child == u8 and info.size == .slice)
            std.fmt.comptimePrint("\"{s}\"", .{value})
        else if (info.size == .slice)
            arrayText(info.child, value)
        else
            valueText(info.child, value.*),
        .@"struct" => |info| text: {
            var text: []const u8 = "{";
            for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (attrs.@"comptime") continue;
                text = text ++ name ++ "=" ++ valueText(Field, @field(value, name)) ++ ";";
            }
            break :text text ++ "}";
        },
        .@"union" => |info| text: {
            for (info.field_names, info.field_types) |name, Field| {
                if (std.mem.eql(u8, name, @tagName(value))) {
                    break :text name ++ "(" ++ valueText(Field, @field(value, name)) ++ ")";
                }
            }
            unreachable;
        },
        else => @compileError("no value text for " ++ @typeName(T)),
    };
}

fn arrayText(comptime Child: type, comptime items: []const Child) []const u8 {
    var text: []const u8 = "[";
    for (items) |item| text = text ++ valueText(Child, item) ++ ",";
    return text ++ "]";
}

const testing = std.testing;

test "a type's hash changes with its fields, field types, defaults and enum tags" {
    const Base = struct { a: u32, b: []const u8 = "x", c: enum { one, two } = .one };
    const Added = struct { a: u32, b: []const u8 = "x", c: enum { one, two } = .one, d: bool = false };
    const Renamed = struct { a: u32, bb: []const u8 = "x", c: enum { one, two } = .one };
    const Retyped = struct { a: i64, b: []const u8 = "x", c: enum { one, two } = .one };
    const Defaulted = struct { a: u32, b: []const u8 = "y", c: enum { one, two } = .one };
    const Tagged = struct { a: u32, b: []const u8 = "x", c: enum { one, two, three } = .one };
    const base = hashOf(.{Base});
    try testing.expect(!std.mem.eql(u8, base, hashOf(.{Added})));
    try testing.expect(!std.mem.eql(u8, base, hashOf(.{Renamed})));
    try testing.expect(!std.mem.eql(u8, base, hashOf(.{Retyped})));
    try testing.expect(!std.mem.eql(u8, base, hashOf(.{Defaulted})));
    try testing.expect(!std.mem.eql(u8, base, hashOf(.{Tagged})));
}

test "a type's hash ignores its declarations and its name" {
    const Plain = struct { a: u32, b: ?[]const u8 = null };
    const WithDecls = struct {
        a: u32,
        /// A comment.
        b: ?[]const u8 = null,

        const Self = @This();
        pub const limit = 3;
        pub fn twice(self: Self) u32 {
            return self.a * 2;
        }
    };
    try testing.expectEqualStrings(hashOf(.{Plain}), hashOf(.{WithDecls}));
}

test "a hash covers types reached through unions, slices and recursion" {
    const Leaf = struct { a: u32 };
    const Tree = struct {
        const Self = @This();
        leaves: []const Leaf,
        children: []const Self = &.{},
    };
    const Message = union(enum) { tree: Tree, none };
    const OtherLeaf = struct { a: u64 };
    const OtherTree = struct {
        const Self = @This();
        leaves: []const OtherLeaf,
        children: []const Self = &.{},
    };
    const OtherMessage = union(enum) { tree: OtherTree, none };
    try testing.expectEqual(16, hashOf(.{Message}).len);
    try testing.expect(!std.mem.eql(u8, hashOf(.{Message}), hashOf(.{OtherMessage})));
}

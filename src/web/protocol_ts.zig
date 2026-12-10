//! TypeScript declarations of the protocol for the web UI, derived from the
//! Zig types so that the two cannot drift apart.

const std = @import("std");

const protocol = @import("../protocol/protocol.zig");
const content = @import("../protocol/content.zig");
const Cores = @import("Cores.zig");

const Writer = std.Io.Writer;

/// The file that holds the declarations in the web UI's source.
pub const path = "src/web/src/protocol.ts";

const header =
    \\// Generated from the Zig protocol types by src/web/protocol_ts.zig.
    \\// Run `mise run web-types` after changing them.
    \\
    \\
;

/// Types with a custom JSON encoding, and how the wire carries them.
const custom = .{
    .{ protocol.Json, "unknown" },
    .{ content.Bundle, "Record<string, unknown>" },
    .{ content.Audience, "(\"model\" | \"ui\")[]" },
};

/// Types whose custom JSON encoding only leaves out fields that hold their
/// default value. Their fields with defaults are optional anyway.
const omit_defaults = .{ content.Style, content.Block.Run, content.Code, content.Part };

/// Types whose custom JSON encoding joins the fields of their fields into
/// one object.
const flattened = .{protocol.AgentSnapshot};

/// Every container type that the core sends to a UI.
const incoming = reachable(.{ protocol.Message, protocol.Response.Result }) ++ proxied;

/// The types that get a TypeScript declaration.
const declared = declarations(
    reachable(.{ protocol.Message, protocol.Request.Method, protocol.Response.Result }) ++ proxied,
);

/// What `jig web` itself serves, with the names the web UI uses for them.
const renamed = .{
    .{ Cores.SessionJson, "SessionEntry" },
    .{ Cores.Live, "LiveStatus" },
    .{ Cores.Live.State, "LiveState" },
};

/// What `jig web` itself serves, and what the wire carries inside a `Bundle`.
const proxied = fields(&.{ Cores.SessionJson, Cores.Live, content.Code }, &.{});

pub fn write(w: *Writer) Writer.Error!void {
    try w.writeAll(header);
    try w.print("export const protocolHash = \"{s}\";\n\n", .{protocol.hash});
    inline for (declared) |T| try declare(w, T);
    try envelope(w, protocol.Message, "Notifications", "response");
    try w.writeAll("\n");
    try envelope(w, protocol.Request.Method, "Requests", "");
    try w.writeAll("\n");
    try envelope(w, protocol.Response.Result, "Results", "");
}

/// An interface that maps each tag of `Union` to the type of its payload.
fn envelope(
    w: *Writer,
    comptime Union: type,
    comptime name: []const u8,
    comptime skip: []const u8,
) Writer.Error!void {
    const info = @typeInfo(Union).@"union";
    try w.print("export interface {s} {{\n", .{name});
    inline for (info.field_names, info.field_types) |field, Field| {
        if (comptime std.mem.eql(u8, field, skip)) continue;
        try w.print("  {s}: ", .{field});
        if (Field == void) try w.writeAll("null") else try expression(w, Field);
        try w.writeAll(";\n");
    }
    try w.writeAll("}\n");
}

fn declare(w: *Writer, comptime T: type) Writer.Error!void {
    const name = comptime typeName(T);
    if (comptime customType(T)) |text| {
        return w.print("export type {s} = {s};\n\n", .{ name, text });
    }
    if (comptime isFlattened(T)) {
        try w.print("export type {s} = ", .{name});
        inline for (@typeInfo(T).@"struct".field_types, 0..) |Field, index| {
            if (index > 0) try w.writeAll(" & ");
            try expression(w, Field);
        }
        return w.writeAll(";\n\n");
    }
    switch (@typeInfo(T)) {
        .@"struct" => {
            try w.print("export interface {s} ", .{name});
            try object(w, T);
            try w.writeAll("\n\n");
        },
        else => {
            try w.print("export type {s} = ", .{name});
            try shape(w, T);
            try w.writeAll(";\n\n");
        },
    }
}

/// The name of a named type, or its shape inline.
fn expression(w: *Writer, comptime T: type) Writer.Error!void {
    if (comptime isNamed(T)) return w.writeAll(comptime typeName(T));
    if (comptime customType(T)) |text| return w.writeAll(text);
    return shape(w, T);
}

fn shape(w: *Writer, comptime T: type) Writer.Error!void {
    switch (@typeInfo(T)) {
        .bool => try w.writeAll("boolean"),
        .int, .float, .comptime_int, .comptime_float => try w.writeAll("number"),
        .optional => |info| {
            try expression(w, info.child);
            try w.writeAll(" | null");
        },
        .pointer => |info| {
            if (info.child == u8) return w.writeAll("string");
            try w.writeAll("Array<");
            try expression(w, info.child);
            try w.writeAll(">");
        },
        .@"enum" => |info| inline for (info.field_names, 0..) |field, index| {
            if (index > 0) try w.writeAll(" | ");
            try w.print("\"{s}\"", .{field});
        },
        .@"union" => |info| inline for (info.field_names, info.field_types, 0..) |field, Field, index| {
            if (index > 0) try w.writeAll(" | ");
            try w.print("{{ {s}: ", .{field});
            if (Field == void) try w.writeAll("Record<string, never>") else try expression(w, Field);
            try w.writeAll(" }");
        },
        .@"struct" => if (comptime mapValue(T)) |Value| {
            try w.writeAll("Record<string, ");
            try expression(w, Value);
            try w.writeAll(">");
        } else try object(w, T),
        else => @compileError("no TypeScript type for " ++ @typeName(T)),
    }
}

/// The core sends every field. A UI may leave out a field with a default.
fn object(w: *Writer, comptime T: type) Writer.Error!void {
    const info = @typeInfo(T).@"struct";
    try w.writeAll("{");
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |field, Field, attrs, index| {
        if (index > 0) try w.writeAll(";");
        const omitted = comptime attrs.defaultValue(Field) != null and (omitsDefaults(T) or !contains(T, incoming));
        const optional = if (omitted) "?" else "";
        try w.print(" {s}{s}: ", .{ field, optional });
        try expression(w, Field);
    }
    try w.writeAll(" }");
}

fn customType(comptime T: type) ?[]const u8 {
    inline for (custom) |entry| {
        if (entry[0] == T) return entry[1];
    }
    if (omitsDefaults(T)) return null;
    if (isFlattened(T)) return null;
    if (mapValue(T) != null) return null;
    if (std.meta.hasFn(T, "jsonStringify")) {
        @compileError(@typeName(T) ++ " has a custom JSON encoding: add it to `custom` in protocol_ts.zig");
    }
    return null;
}

/// Containers with a declared name get a TypeScript declaration. Anonymous
/// ones show inline where they are used.
fn isNamed(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => std.mem.find(u8, @typeName(T), "__") == null and
            std.mem.findScalar(u8, @typeName(T), '(') == null and
            !(T == protocol.Json),
        else => false,
    };
}

/// `ui.content.Block.Run` becomes `BlockRun`: the namespaces of files drop,
/// and the containers join.
fn typeName(comptime T: type) []const u8 {
    inline for (renamed) |entry| {
        if (entry[0] == T) return entry[1];
    }
    var name: []const u8 = "";
    var parts = std.mem.splitScalar(u8, @typeName(T), '.');
    while (parts.next()) |part| {
        if (std.ascii.isUpper(part[0])) name = name ++ part;
    }
    return name;
}

fn isFlattened(comptime T: type) bool {
    inline for (flattened) |Flat| {
        if (Flat == T) return true;
    }
    return false;
}

fn omitsDefaults(comptime T: type) bool {
    inline for (omit_defaults) |Omits| {
        if (Omits == T) return true;
    }
    return false;
}

fn contains(comptime T: type, comptime types: []const type) bool {
    @setEvalBranchQuota(10_000);
    for (types) |known| {
        if (known == T) return true;
    }
    return false;
}

/// The container types in the payloads of `unions`. The wire carries a
/// response's result as its own envelope, so `response` is left out.
fn reachable(comptime unions: anytype) []const type {
    @setEvalBranchQuota(200_000);
    var found: []const type = &.{};
    for (@typeInfo(@TypeOf(unions)).@"struct".field_names) |root| {
        const info = @typeInfo(@field(unions, root)).@"union";
        for (info.field_names, info.field_types) |field, Field| {
            if (!std.mem.eql(u8, field, "response")) found = visit(Field, found);
        }
    }
    return found;
}

fn declarations(comptime types: []const type) []const type {
    @setEvalBranchQuota(500_000);
    var named: []const type = &.{};
    for (types) |T| {
        if (!isNamed(T) and customType(T) == null) continue;
        for (named) |earlier| {
            if (std.mem.eql(u8, typeName(T), typeName(earlier))) {
                @compileError("two protocol types are named " ++ typeName(T));
            }
        }
        named = named ++ .{T};
    }
    return named;
}

fn visit(comptime T: type, comptime found: []const type) []const type {
    if (contains(T, found) or T == protocol.Json) return found;
    if (customType(T) != null) return found ++ .{T};
    return switch (@typeInfo(T)) {
        .optional => |info| visit(info.child, found),
        .pointer => |info| if (info.child == u8) found else visit(info.child, found),
        .@"struct" => |info| if (mapValue(T)) |Value|
            visit(Value, found)
        else
            fields(info.field_types, found ++ .{T}),
        .@"union" => |info| fields(info.field_types, found ++ .{T}),
        .@"enum" => found ++ .{T},
        else => found,
    };
}

/// The value type of a `std.json.ArrayHashMap`, which the wire carries as an
/// object with arbitrary keys.
fn mapValue(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct" or !@hasField(T, "map")) return null;
    const Map = @FieldType(T, "map");
    if (!@hasDecl(Map, "get")) return null;
    const Value = @typeInfo(@typeInfo(@TypeOf(Map.get)).@"fn".return_type.?).optional.child;
    return if (T == std.json.ArrayHashMap(Value)) Value else null;
}

fn fields(comptime types: []const type, comptime found: []const type) []const type {
    var next = found;
    for (types) |Field| next = visit(Field, next);
    return next;
}

const testing = std.testing;

test "the web UI's protocol types match the Zig protocol" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer);

    const cwd = std.Io.Dir.cwd();
    if (testing.environ.containsUnemptyConstant("JIG_WRITE_PROTOCOL_TS")) {
        try cwd.writeFile(testing.io, .{ .sub_path = path, .data = out.written() });
        return;
    }
    const saved = try cwd.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(saved);
    testing.expectEqualStrings(out.written(), saved) catch |err| {
        std.debug.print("{s} is out of date. Run `mise run web-types`.\n", .{path});
        return err;
    };
}

test "a UI may leave out a field with a default, and the core sends every field" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer);
    const choice = "export interface Choice { index: number; text?: string | null }";
    try testing.expect(std.mem.find(u8, out.written(), choice) != null);
    try testing.expect(std.mem.find(u8, out.written(), "  dialog_open: Dialog;\n") != null);
    const option = "export interface Option { label: string; detail: string; hint: string; input: Input | null }";
    try testing.expect(std.mem.find(u8, out.written(), option) != null);
}

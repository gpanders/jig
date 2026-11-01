const std = @import("std");

const Allocator = std.mem.Allocator;

pub const read = @import("tools/read.zig");
pub const write = @import("tools/write.zig");
pub const edit = @import("tools/edit.zig");
pub const bash = @import("tools/bash.zig");

/// Limits shared by the tools that return large amounts of text.
pub const max_output_lines = 2000;
pub const max_output_bytes = 50 * 1024;
pub const max_file_bytes = 64 * 1024 * 1024;

pub const Context = struct {
    io: std.Io,
    abort: *const std.atomic.Value(bool),
    /// Receives the detail of a failed call; the shared layer prefers it over the error name.
    message: ?*?[]const u8 = null,
};

pub const Output = struct {
    text: []const u8,
    display: []const u8,
    elapsed_ns: ?u64 = null,
};

pub const Result = struct {
    text: []const u8,
    display: []const u8,
    is_error: bool,
    elapsed_ns: ?u64 = null,
};

pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};

const tool_list = .{ read.definition, write.definition, edit.definition, bash.definition };

pub const definitions = blk: {
    var list: [tool_list.len]Definition = undefined;
    for (tool_list, 0..) |tool, index| {
        list[index] = .{
            .name = tool.name,
            .description = tool.description,
            .parameters_json = schemaJson(tool.Args),
        };
    }
    break :blk list;
};

pub fn run(ctx: Context, arena: Allocator, name: []const u8, args_json: []const u8) Result {
    inline for (tool_list) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return runTool(tool, ctx, arena, args_json);
    }
    return errorResult(arena, "unknown tool: {s}", .{name});
}

fn runTool(comptime tool: anytype, ctx: Context, arena: Allocator, args_json: []const u8) Result {
    var detail: ?[]const u8 = null;
    var inner = ctx;
    inner.message = &detail;

    const args = std.json.parseFromSliceLeaky(tool.Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch |err| {
        return errorResult(arena, "invalid arguments for {s}: {s}", .{ tool.name, @errorName(err) });
    };

    const output = tool.run(inner, arena, args) catch |err| {
        const text = detail orelse
            std.fmt.allocPrint(arena, "{s}: {s}", .{ tool.name, message(err) }) catch "out of memory";
        return .{ .text = text, .display = text, .is_error = true };
    };

    return .{
        .text = output.text,
        .display = output.display,
        .is_error = false,
        .elapsed_ns = output.elapsed_ns,
    };
}

fn errorResult(arena: Allocator, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(arena, fmt, args) catch "out of memory";
    return .{ .text = text, .display = text, .is_error = true };
}

/// JSON schema for the arguments of a tool, built from the Zig type at comptime.
pub fn schemaJson(comptime T: type) []const u8 {
    return typeJson(T, null);
}

fn typeJson(comptime T: type, comptime doc: ?[]const u8) []const u8 {
    return switch (@typeInfo(T)) {
        .optional => |info| typeJson(info.child, doc),
        .int => wrapJson("integer", doc, ""),
        .bool => wrapJson("boolean", doc, ""),
        .pointer => |info| blk: {
            if (info.size != .slice) @compileError("unsupported tool argument type: " ++ @typeName(T));
            if (info.child == u8) break :blk wrapJson("string", doc, "");
            break :blk wrapJson("array", doc, ",\"items\":" ++ typeJson(info.child, null));
        },
        .@"struct" => wrapJson("object", doc, ",\"properties\":{" ++ fieldsJson(T) ++ "},\"required\":[" ++ requiredJson(T) ++ "]"),
        else => @compileError("unsupported tool argument type: " ++ @typeName(T)),
    };
}

fn wrapJson(comptime kind: []const u8, comptime doc: ?[]const u8, comptime rest: []const u8) []const u8 {
    const description = if (doc) |text| ",\"description\":\"" ++ text ++ "\"" else "";
    return "{\"type\":\"" ++ kind ++ "\"" ++ description ++ rest ++ "}";
}

fn fieldsJson(comptime T: type) []const u8 {
    const info = @typeInfo(T).@"struct";
    var out: []const u8 = "";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        if (out.len != 0) out = out ++ ",";
        out = out ++ "\"" ++ name ++ "\":" ++ typeJson(FieldType, docOf(T, name));
    }
    return out;
}

fn requiredJson(comptime T: type) []const u8 {
    const info = @typeInfo(T).@"struct";
    var out: []const u8 = "";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
        if (attrs.defaultValue(FieldType) != null) continue;
        if (out.len != 0) out = out ++ ",";
        out = out ++ "\"" ++ name ++ "\"";
    }
    return out;
}

fn docOf(comptime T: type, comptime name: []const u8) ?[]const u8 {
    if (!@hasDecl(T, "field_docs")) return null;
    const docs = T.field_docs;
    if (!@hasField(@TypeOf(docs), name)) return null;
    return @field(docs, name);
}

/// Model-visible text for an error returned by a tool.
pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file or directory",
        error.AccessDenied => "permission denied",
        error.IsDir => "is a directory",
        error.NotDir => "not a directory",
        error.StreamTooLong => "file too large",
        else => @errorName(err),
    };
}

const testing = std.testing;
const support = @import("tools/test_support.zig");

test "the schema of each tool matches its expected JSON" {
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"files\":{\"type\":\"array\",\"description\":\"Files to read.\",\"items\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"start\":{\"type\":\"integer\",\"description\":\"First line, 1-based and inclusive.\"},\"end\":{\"type\":\"integer\",\"description\":\"Last line, 1-based and inclusive.\"}},\"required\":[\"path\"]}}},\"required\":[\"files\"]}",
        definitions[0].parameters_json,
    );
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"content\":{\"type\":\"string\",\"description\":\"Full file content.\"}},\"required\":[\"path\",\"content\"]}",
        definitions[1].parameters_json,
    );
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"files\":{\"type\":\"array\",\"description\":\"Files to edit.\",\"items\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path, relative to the working directory or absolute.\"},\"changes\":{\"type\":\"array\",\"description\":\"Changes to apply, in any order.\",\"items\":{\"type\":\"object\",\"properties\":{\"pos\":{\"type\":\"integer\",\"description\":\"0-based byte offset in the file.\"},\"old\":{\"type\":\"string\",\"description\":\"Text expected at pos; empty inserts.\"},\"new\":{\"type\":\"string\",\"description\":\"Replacement text.\"}},\"required\":[\"pos\",\"old\",\"new\"]}}},\"required\":[\"path\",\"changes\"]}}},\"required\":[\"files\"]}",
        definitions[2].parameters_json,
    );
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Command to run with bash -c.\"},\"timeout\":{\"type\":\"integer\",\"description\":\"Seconds before the process group is killed, 1 to 600.\"},\"cwd\":{\"type\":\"string\",\"description\":\"Working directory for the command.\"}},\"required\":[\"command\",\"timeout\",\"cwd\"]}",
        definitions[3].parameters_json,
    );
}

test "the definitions name the tools" {
    try testing.expectEqual(@as(usize, 4), definitions.len);
    const names = [_][]const u8{ "read", "write", "edit", "bash" };
    for (definitions, names) |definition, name| {
        try testing.expectEqualStrings(name, definition.name);
        try testing.expect(definition.description.len > 0);
    }
}

test "bad calls are error results" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const unknown = dir.call(arena, "nope", "{}");
    try testing.expect(unknown.is_error);
    try testing.expect(std.mem.indexOf(u8, unknown.text, "unknown tool") != null);

    try testing.expect(dir.call(arena, "read", "{").is_error);
    try testing.expect(dir.call(arena, "read", "{}").is_error);
    try testing.expect(dir.call(arena, "read", "{\"files\":\"x\"}").is_error);
    try testing.expect(dir.call(arena, "write", "{\"path\":\"a.txt\"}").is_error);
    try testing.expect(dir.call(arena, "write", "{\"path\":5,\"content\":\"x\"}").is_error);
    try testing.expect(dir.call(arena, "bash", "{\"command\":\"true\",\"timeout\":10,\"cwd\":5}").is_error);
}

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
    _ = ctx;
    _ = args_json;
    return errorResult(arena, "{s}: not implemented", .{tool.name});
}

fn errorResult(arena: Allocator, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(arena, fmt, args) catch "out of memory";
    return .{ .text = text, .display = text, .is_error = true };
}

/// JSON schema for the arguments of a tool, built from the Zig type at comptime.
pub fn schemaJson(comptime T: type) []const u8 {
    _ = T;
    return "";
}

/// Model-visible text for an error returned by a tool.
pub fn message(err: anyerror) []const u8 {
    return @errorName(err);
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
    try testing.expect(dir.call(arena, "bash", "{\"command\":\"true\",\"timeout\":\"10\",\"cwd\":\".\"}").is_error);
}
